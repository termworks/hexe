//! CLI-facing session/layout CTL handlers (kill/clear sessions, clear orphaned
//! panes, get/apply layout, get session state) + the layout-export helper,
//! extracted from server.zig (PLAN.md 2.3 god-object split). Pure move.
//!
//! I/O CONTRACT — this file is the ODD ONE OUT. Every handler here is reached
//! ONLY from `handleCliRequest`, the short-lived accept path, and so reads its
//! payload from `fd` with bounded blocking reads. The `handleBinary*` handlers
//! in the sibling `server_*_handlers.zig` files are the opposite: they are
//! reached only from `handleBinaryCtlMessage`, which has already buffered the
//! whole payload, so they read it via `self.readPayload*` and must NEVER read
//! from `fd` (PLAN.md 1.2). Do not "unify" the two — a cursor read here gets an
//! empty cursor, and an fd read there reads the NEXT message's bytes.
const std = @import("std");
const posix = std.posix;
const core = @import("core");
const compat = core.compat;
const wire = core.wire;
const pane_spawn_names = @import("pane_spawn.zig");
const ses = @import("main.zig");
const state = @import("state.zig");
const server = @import("server.zig");
const store_mod = @import("store.zig");
const Server = server.Server;

/// Handle kill_session CLI request.
pub fn handleKillSession(self: *Server, fd: posix.fd_t, payload_len: u32, buf: []u8) void {
    // Note-then-close: a failed reply also queues this fd for close, and the
    // pending-close processor only skips NOTED fds. An unnoted direct close
    // here lets the queued entry fire later against whatever new connection
    // reused the fd number (the double-close family).
    defer {
        self.ses_state.store.noteClosedFd(fd);
        compat.closeFd(fd);
    }

    if (payload_len < @sizeOf(wire.KillSession)) {
        self.skipBinaryPayload(fd, payload_len, buf);
        const result = wire.KillSessionResult{ .success = 0, .killed_panes = 0, .error_len = 15 };
        self.replyOrCloseWithTrail(fd, .kill_session, std.mem.asBytes(&result), "invalid payload");
        return;
    }

    const ks = wire.readStructTimeout(wire.KillSession, fd, server.HANDLER_IO_TIMEOUT_MS) catch |err| {
        self.ctlStreamDesynced(fd, "mid-message read failed");
        core.logging.logError("ses", "kill_session request read failed", err);
        const result = wire.KillSessionResult{ .success = 0, .killed_panes = 0, .error_len = 11 };
        self.replyOrCloseWithTrail(fd, .kill_session, std.mem.asBytes(&result), "read failed");
        return;
    };

    if (ks.id_len == 0 or ks.id_len > buf.len) {
        const result = wire.KillSessionResult{ .success = 0, .killed_panes = 0, .error_len = 10 };
        self.replyOrCloseWithTrail(fd, .kill_session, std.mem.asBytes(&result), "invalid id");
        return;
    }

    wire.readExactTimeout(fd, buf[0..ks.id_len], server.HANDLER_IO_TIMEOUT_MS) catch |err| {
        self.ctlStreamDesynced(fd, "mid-message read failed");
        core.logging.logError("ses", "kill_session id read failed", err);
        const result = wire.KillSessionResult{ .success = 0, .killed_panes = 0, .error_len = 11 };
        self.replyOrCloseWithTrail(fd, .kill_session, std.mem.asBytes(&result), "read failed");
        return;
    };
    const session_id_str = buf[0..ks.id_len];

    ses.debugLog("kill_session: id={s}", .{session_id_str});

    // Find session by name or UUID prefix.
    const session_id = self.ses_state.findDetachedSessionByNameOrPrefix(session_id_str) orelse {
        const result = wire.KillSessionResult{ .success = 0, .killed_panes = 0, .error_len = 17 };
        self.replyOrCloseWithTrail(fd, .kill_session, std.mem.asBytes(&result), "session not found");
        return;
    };

    // Kill the session.
    const killed_panes = self.ses_state.killDetachedSession(session_id) orelse {
        const result = wire.KillSessionResult{ .success = 0, .killed_panes = 0, .error_len = 11 };
        self.replyOrCloseWithTrail(fd, .kill_session, std.mem.asBytes(&result), "kill failed");
        return;
    };

    ses.debugLog("kill_session: killed {d} panes", .{killed_panes});
    const result = wire.KillSessionResult{ .success = 1, .killed_panes = @intCast(killed_panes), .error_len = 0 };
    self.replyOrClose(fd, .kill_session, std.mem.asBytes(&result));
}

/// Handle clear_sessions CLI request.
pub fn handleClearSessions(self: *Server, fd: posix.fd_t) void {
    // Note-then-close: a failed reply also queues this fd for close, and the
    // pending-close processor only skips NOTED fds. An unnoted direct close
    // here lets the queued entry fire later against whatever new connection
    // reused the fd number (the double-close family).
    defer {
        self.ses_state.store.noteClosedFd(fd);
        compat.closeFd(fd);
    }

    ses.debugLog("clear_sessions: starting", .{});
    const counts = self.ses_state.killAllDetachedSessions();
    ses.debugLog("clear_sessions: killed {d} sessions, {d} panes", .{ counts.sessions, counts.panes });

    const result = wire.ClearSessionsResult{
        .killed_sessions = @intCast(counts.sessions),
        .killed_panes = @intCast(counts.panes),
    };
    self.replyOrClose(fd, .clear_sessions, std.mem.asBytes(&result));
}

/// Handle clear_orphaned_panes CLI request.
pub fn handleClearOrphanedPanes(self: *Server, fd: posix.fd_t) void {
    // Note-then-close: a failed reply also queues this fd for close, and the
    // pending-close processor only skips NOTED fds. An unnoted direct close
    // here lets the queued entry fire later against whatever new connection
    // reused the fd number (the double-close family).
    defer {
        self.ses_state.store.noteClosedFd(fd);
        compat.closeFd(fd);
    }

    ses.debugLog("clear_orphaned_panes: starting", .{});
    const killed = self.ses_state.killAllOrphanedPanes();
    ses.debugLog("clear_orphaned_panes: killed {d} panes", .{killed});

    const result = wire.ClearOrphanedPanesResult{
        .killed_panes = @intCast(killed),
    };
    self.replyOrClose(fd, .clear_orphaned_panes, std.mem.asBytes(&result));
}

const LayoutExportTabCtx = struct {
    allocator: std.mem.Allocator,
    ids: std.AutoHashMap([32]u8, u16),
    ordered: std.ArrayList([32]u8),
    next_id: u16 = 0,

    fn init(allocator: std.mem.Allocator) LayoutExportTabCtx {
        return .{
            .allocator = allocator,
            .ids = std.AutoHashMap([32]u8, u16).init(allocator),
            .ordered = .empty,
        };
    }

    fn deinit(self: *LayoutExportTabCtx) void {
        self.ids.deinit();
        self.ordered.deinit(self.allocator);
    }

    fn assign(self: *LayoutExportTabCtx, uuid: [32]u8) !void {
        if (self.ids.contains(uuid)) return;
        try self.ids.put(uuid, self.next_id);
        try self.ordered.append(self.allocator, uuid);
        self.next_id +%= 1;
    }
};

fn collectLayoutPaneIds(ctx: *LayoutExportTabCtx, node: ?*const core.session_model.SessionLayoutNode) !void {
    const root = node orelse return;
    switch (root.*) {
        .pane => |uuid| try ctx.assign(uuid),
        .split => |split| {
            try collectLayoutPaneIds(ctx, split.first);
            try collectLayoutPaneIds(ctx, split.second);
        },
    }
}

fn writeLayoutExportNode(
    writer: anytype,
    node: ?*const core.session_model.SessionLayoutNode,
    ids: *const std.AutoHashMap([32]u8, u16),
) !void {
    const root = node orelse {
        try writer.writeAll("null");
        return;
    };

    switch (root.*) {
        .pane => |uuid| {
            const pane_id = ids.get(uuid) orelse 0;
            try writer.print("{{\"type\":\"pane\",\"id\":{d}}}", .{pane_id});
        },
        .split => |split| {
            try writer.writeAll("{\"type\":\"split\",\"dir\":");
            try writer.print("{f}", .{std.json.fmt(@tagName(split.dir), .{})});
            try writer.print(",\"ratio\":{d},\"first\":", .{split.ratio});
            try writeLayoutExportNode(writer, split.first, ids);
            try writer.writeAll(",\"second\":");
            try writeLayoutExportNode(writer, split.second, ids);
            try writer.writeAll("}");
        },
    }
}

pub fn buildLayoutExportJson(self: *Server, snapshot: *const state.SessionSnapshot) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(self.allocator);
    errdefer out.deinit();
    const writer = &out.writer;
    const active_float_index = blk: {
        if (snapshot.active_float_uuid) |active_uuid| {
            for (snapshot.floats.items, 0..) |float_state, idx| {
                if (std.mem.eql(u8, &float_state.pane_uuid, &active_uuid)) {
                    break :blk idx;
                }
            }
        }
        break :blk null;
    };

    try writer.writeAll("{\"active_tab\":");
    try writer.print("{d}", .{snapshot.active_tab});
    try writer.writeAll(",\"active_floating\":");
    if (active_float_index) |idx| {
        try writer.print("{d}", .{idx});
    } else {
        try writer.writeAll("null");
    }
    try writer.writeAll(",\"tabs\":[");

    for (snapshot.tabs.items, 0..) |tab, ti| {
        if (ti > 0) try writer.writeAll(",");

        var ctx = LayoutExportTabCtx.init(self.allocator);
        defer ctx.deinit();
        try collectLayoutPaneIds(&ctx, tab.root);

        try writer.writeAll("{\"name\":");
        try writer.print("{f}", .{std.json.fmt(tab.name, .{})});
        try writer.writeAll(",\"tree\":");
        try writeLayoutExportNode(writer, tab.root, &ctx.ids);
        try writer.writeAll(",\"splits\":[");
        for (ctx.ordered.items, 0..) |uuid, pi| {
            if (pi > 0) try writer.writeAll(",");
            const pane_id = ctx.ids.get(uuid) orelse 0;
            try writer.print("{{\"id\":{d},\"uuid\":", .{pane_id});
            try writer.print("{f}", .{std.json.fmt(uuid[0..], .{})});
            if (self.ses_state.getPane(uuid)) |pane| {
                if (pane.cwd) |cwd| {
                    try writer.writeAll(",\"pwd_dir\":");
                    try writer.print("{f}", .{std.json.fmt(cwd, .{})});
                }
            }
            try writer.writeAll("}");
        }
        try writer.writeAll("]}");
    }

    try writer.writeAll("],\"floats\":[");
    for (snapshot.floats.items, 0..) |float_state, fi| {
        if (fi > 0) try writer.writeAll(",");
        try writer.writeAll("{\"uuid\":");
        try writer.print("{f}", .{std.json.fmt(float_state.pane_uuid[0..], .{})});
        try writer.print(",\"visible\":{}", .{float_state.visible});
        try writer.print(",\"tab_visible\":{d}", .{float_state.tab_visible});
        try writer.print(",\"float_key\":{d}", .{float_state.float_key});
        try writer.print(",\"float_width_pct\":{d}", .{float_state.width_pct});
        try writer.print(",\"float_height_pct\":{d}", .{float_state.height_pct});
        try writer.print(",\"float_pos_x_pct\":{d}", .{float_state.pos_x_pct});
        try writer.print(",\"float_pos_y_pct\":{d}", .{float_state.pos_y_pct});
        try writer.print(",\"float_pad_x\":{d}", .{float_state.pad_x});
        try writer.print(",\"float_pad_y\":{d}", .{float_state.pad_y});
        try writer.print(",\"is_pwd\":{}", .{float_state.is_pwd});
        try writer.print(",\"sticky\":{}", .{float_state.sticky});
        if (float_state.parent_tab) |parent_tab| {
            try writer.print(",\"parent_tab\":{d}", .{parent_tab});
        }
        if (float_state.parent_float) |parent_float| {
            try writer.writeAll(",\"parent_float\":");
            try writer.print("{f}", .{std.json.fmt(parent_float[0..], .{})});
        }
        if (float_state.family_index != 0) {
            try writer.print(",\"family_index\":{d}", .{float_state.family_index});
        }
        if (self.ses_state.getPane(float_state.pane_uuid)) |pane| {
            if (pane.cwd) |cwd| {
                try writer.writeAll(",\"pwd_dir\":");
                try writer.print("{f}", .{std.json.fmt(cwd, .{})});
            }
        }
        try writer.writeAll("}");
    }
    try writer.writeAll("]}");
    var list = out.toArrayList();
    return list.toOwnedSlice(self.allocator);
}

/// Handle get_layout CLI request — derive layout export JSON from the
/// canonical session snapshot owned by SES.
pub fn handleGetLayout(self: *Server, fd: posix.fd_t, payload_len: u32, buf: []u8) void {
    // Note-then-close: a failed reply also queues this fd for close, and the
    // pending-close processor only skips NOTED fds. An unnoted direct close
    // here lets the queued entry fire later against whatever new connection
    // reused the fd number (the double-close family).
    defer {
        self.ses_state.store.noteClosedFd(fd);
        compat.closeFd(fd);
    }

    if (payload_len < @sizeOf(wire.PaneUuid)) {
        self.skipBinaryPayload(fd, payload_len, buf);
        self.sendBinaryError(fd, "invalid payload");
        return;
    }
    const pu = wire.readStructTimeout(wire.PaneUuid, fd, server.HANDLER_IO_TIMEOUT_MS) catch |err| {
        self.ctlStreamDesynced(fd, "mid-message read failed");
        core.logging.logError("ses", "get_layout pane uuid read failed", err);
        self.sendBinaryError(fd, "read failed");
        return;
    };

    // Find the client that owns this pane UUID.
    const client = self.findClientForPaneUuid(pu.uuid) orelse {
        self.sendBinaryError(fd, "pane not found");
        return;
    };

    const snapshot = client.session_snapshot orelse {
        self.sendBinaryError(fd, "no session snapshot");
        return;
    };
    const layout_json = buildLayoutExportJson(self, &snapshot) catch |err| {
        core.logging.logError("ses", "failed to build layout export json", err);
        self.sendBinaryError(fd, "layout_export_failed");
        return;
    };
    defer self.allocator.free(layout_json);

    self.replyOrClose(fd, .get_layout, layout_json);
}

/// Handle get_session_state CLI request — return JSON state for detached session.
pub fn handleGetSessionState(self: *Server, fd: posix.fd_t, payload_len: u32, buf: []u8) void {
    // Note-then-close: a failed reply also queues this fd for close, and the
    // pending-close processor only skips NOTED fds. An unnoted direct close
    // here lets the queued entry fire later against whatever new connection
    // reused the fd number (the double-close family).
    defer {
        self.ses_state.store.noteClosedFd(fd);
        compat.closeFd(fd);
    }

    // Expect exactly 32 bytes (hex UUID)
    if (payload_len != 32) {
        self.skipBinaryPayload(fd, payload_len, buf);
        self.sendBinaryError(fd, "invalid payload (expected 32-byte hex UUID)");
        return;
    }

    var hex_uuid: [32]u8 = undefined;
    wire.readExactTimeout(fd, &hex_uuid, server.HANDLER_IO_TIMEOUT_MS) catch |err| {
        self.ctlStreamDesynced(fd, "mid-message read failed");
        core.logging.logError("ses", "get_session_state uuid read failed", err);
        self.sendBinaryError(fd, "read failed");
        return;
    };

    // Convert hex UUID to binary
    const session_id = core.uuid.hexToBin(hex_uuid) orelse {
        self.sendBinaryError(fd, "invalid hex UUID");
        return;
    };

    // Look up detached session
    const detached_state = self.ses_state.store.detached_sessions.get(session_id) orelse {
        self.sendBinaryError(fd, "session not found");
        return;
    };

    const session_json = detached_state.session_snapshot.toJson(self.allocator) catch |err| {
        core.logging.logError("ses", "failed to serialize detached session state", err);
        self.sendBinaryError(fd, "session_snapshot_failed");
        return;
    };
    defer self.allocator.free(session_json);

    self.replyOrClose(fd, .session_state, session_json);
}

/// Handle apply_layout CLI request — mutate canonical SES state, then push
/// the updated snapshot to the attached frontend.
pub fn handleApplyLayout(self: *Server, fd: posix.fd_t, payload_len: u32, buf: []u8) void {
    // Note-then-close: a failed reply also queues this fd for close, and the
    // pending-close processor only skips NOTED fds. An unnoted direct close
    // here lets the queued entry fire later against whatever new connection
    // reused the fd number (the double-close family).
    defer {
        self.ses_state.store.noteClosedFd(fd);
        compat.closeFd(fd);
    }

    if (payload_len < @sizeOf(wire.ApplyLayout)) {
        self.skipBinaryPayload(fd, payload_len, buf);
        self.sendBinaryError(fd, "invalid payload");
        return;
    }

    const al = wire.readStructTimeout(wire.ApplyLayout, fd, server.HANDLER_IO_TIMEOUT_MS) catch |err| {
        self.ctlStreamDesynced(fd, "mid-message read failed");
        core.logging.logError("ses", "apply_layout request read failed", err);
        self.sendBinaryError(fd, "read failed");
        return;
    };

    // Read tree JSON.
    if (al.tree_json_len == 0 or al.tree_json_len > wire.MAX_PAYLOAD_LEN) {
        self.sendBinaryError(fd, "invalid json len");
        return;
    }

    const json_buf = self.allocator.alloc(u8, al.tree_json_len) catch |err| {
        core.logging.logError("ses", "apply_layout json allocation failed", err);
        self.sendBinaryError(fd, "alloc failed");
        return;
    };
    defer self.allocator.free(json_buf);

    wire.readExactTimeout(fd, json_buf, server.HANDLER_IO_TIMEOUT_MS) catch |err| {
        self.ctlStreamDesynced(fd, "mid-message read failed");
        core.logging.logError("ses", "apply_layout json read failed", err);
        self.sendBinaryError(fd, "read json failed");
        return;
    };

    const pane = self.ses_state.getPane(al.uuid) orelse {
        self.sendBinaryError(fd, "pane not found");
        return;
    };
    const client_id = pane.attached_to orelse {
        self.sendBinaryError(fd, "pane not attached");
        return;
    };

    self.ses_state.applyClientSessionLayoutTemplate(client_id, al.uuid, json_buf) catch |err| {
        core.logging.logError("ses", "apply_layout template application failed", err);
        self.sendBinaryError(fd, "apply layout failed");
        return;
    };
    self.pushClientSessionSnapshot(client_id);
    self.replyOrClose(fd, .ok, &.{});
}

/// Handle kill_target CLI request: kill a whole session (detached OR
/// attached) or a single pane/float, resolved by name / uuid prefix.
/// Resolution order: detached session, attached session, pane. Ambiguous
/// uuid prefixes are refused rather than killing an arbitrary victim.
pub fn handleKillTarget(self: *Server, fd: posix.fd_t, payload_len: u32, buf: []u8) void {
    defer {
        self.ses_state.store.noteClosedFd(fd);
        compat.closeFd(fd);
    }

    if (payload_len < @sizeOf(wire.KillTarget)) {
        self.skipBinaryPayload(fd, payload_len, buf);
        replyKillTarget(self, fd, .{ .success = 0, .kind = 0, .killed_panes = 0, .error_len = 0 }, "invalid payload");
        return;
    }
    const kt = wire.readStructTimeout(wire.KillTarget, fd, server.HANDLER_IO_TIMEOUT_MS) catch {
        self.ctlStreamDesynced(fd, "mid-message read failed");
        return;
    };
    if (kt.id_len == 0 or kt.id_len > buf.len) {
        replyKillTarget(self, fd, .{ .success = 0, .kind = 0, .killed_panes = 0, .error_len = 0 }, "invalid id");
        return;
    }
    wire.readExactTimeout(fd, buf[0..kt.id_len], server.HANDLER_IO_TIMEOUT_MS) catch {
        self.ctlStreamDesynced(fd, "mid-message read failed");
        return;
    };
    const id = buf[0..kt.id_len];
    ses.debugLog("kill_target: id={s}", .{id});

    // 1) Detached session by name or unique uuid prefix.
    if (self.ses_state.findDetachedSessionByNameOrPrefix(id)) |session_id| {
        const killed = self.ses_state.killDetachedSession(session_id) orelse 0;
        replyKillTarget(self, fd, .{ .success = 1, .kind = @intFromEnum(wire.KillTargetKind.detached_session), .killed_panes = @intCast(killed), .error_len = 0 }, "");
        return;
    }

    // 2) Attached session by exact name or unique session-uuid prefix.
    if (findAttachedSessionTarget(self, id)) |resolution| switch (resolution) {
        .ambiguous => {
            replyKillTarget(self, fd, .{ .success = 0, .kind = 0, .killed_panes = 0, .error_len = 0 }, "ambiguous id: multiple attached sessions match");
            return;
        },
        .client_index => |idx| {
            const killed = killAttachedSessionAt(self, idx);
            replyKillTarget(self, fd, .{ .success = 1, .kind = @intFromEnum(wire.KillTargetKind.attached_session), .killed_panes = @intCast(killed), .error_len = 0 }, "");
            return;
        },
    };

    // 3) Single pane/float by unique uuid prefix, else by name (any state).
    //
    // The name step is what the help has always advertised ("by name or uuid
    // prefix"); only the uuid half was implemented, so a pane name silently
    // matched nothing. Names are unique per session, so one name across two
    // sessions is ambiguous here and refused rather than picked.
    var pane_match: ?[32]u8 = null;
    switch (pane_spawn_names.findPaneInScope(&self.ses_state.store, id, true, null, false)) {
        .ambiguous => {
            replyKillTarget(self, fd, .{ .success = 0, .kind = 0, .killed_panes = 0, .error_len = 0 }, "ambiguous id: multiple panes match");
            return;
        },
        .one => |u| pane_match = u,
        .none => switch (pane_spawn_names.findPaneInScope(&self.ses_state.store, id, false, null, false)) {
            .ambiguous => {
                replyKillTarget(self, fd, .{ .success = 0, .kind = 0, .killed_panes = 0, .error_len = 0 }, "ambiguous name: panes in several sessions are called that");
                return;
            },
            .one => |u| pane_match = u,
            .none => {},
        },
    }
    if (pane_match) |uuid| {
        const owner_client_id: ?usize = if (self.ses_state.store.panes.getPtr(uuid)) |pane| pane.attached_to else null;
        if (owner_client_id) |cid| {
            if (self.ses_state.getClient(cid)) |client| {
                if (client.mux_ctl_fd) |ctl_fd| {
                    var msg = wire.PaneUuid{ .uuid = uuid };
                    self.notifyOrClose(ctl_fd, .pane_exited, std.mem.asBytes(&msg));
                }
            }
        }
        self.ses_state.killPane(uuid) catch {
            replyKillTarget(self, fd, .{ .success = 0, .kind = 0, .killed_panes = 0, .error_len = 0 }, "kill failed");
            return;
        };
        if (owner_client_id) |cid| {
            self.pushClientSessionSnapshot(cid);
        }
        replyKillTarget(self, fd, .{ .success = 1, .kind = @intFromEnum(wire.KillTargetKind.pane), .killed_panes = 1, .error_len = 0 }, "");
        return;
    }

    replyKillTarget(self, fd, .{ .success = 0, .kind = 0, .killed_panes = 0, .error_len = 0 }, "no session or pane matches");
}

/// `(session?, pane name | uuid prefix)` → exactly one pane uuid.
///
/// On the daemon because only the daemon sees every session: a session's control
/// socket exists only while a frontend is attached, but its panes keep running,
/// so resolving through the frontend could never reach a detached session.
///
/// Ambiguity is always an error, never a pick. Addressing the wrong pane writes
/// into somebody's shell, which is worse than refusing to write at all.
/// Closes the fd, like `handleKillTarget` above and unlike
/// `handleBinaryPaneInfo`. The dividing line is not query versus mutation, it
/// is who consumed the payload: a handler that reads the trail straight off the
/// descriptor owns the connection and has to close it, while one whose
/// arguments arrive pre-read through the dispatcher leaves the loop to it.
///
/// Measured, not assumed. Without this close the daemon's open descriptors grew
/// by exactly one per resolve -- 8 after one call, 207 after two hundred --
/// while memory stayed flat, so nothing would have shown until a long-lived
/// daemon ran out of them.
pub fn handleResolvePaneTarget(self: *Server, fd: posix.fd_t, payload_len: u32, buf: []u8) void {
    defer {
        self.ses_state.store.noteClosedFd(fd);
        compat.closeFd(fd);
    }

    if (payload_len < @sizeOf(wire.ResolvePaneTarget)) {
        self.skipBinaryPayload(fd, payload_len, buf);
        replyResolve(self, fd, .no_such_pane, null, false, "invalid payload");
        return;
    }
    const req = wire.readStructTimeout(wire.ResolvePaneTarget, fd, server.HANDLER_IO_TIMEOUT_MS) catch {
        self.ctlStreamDesynced(fd, "mid-message read failed");
        return;
    };
    const total = @as(usize, req.session_len) + @as(usize, req.pane_len);
    if (total > buf.len) {
        replyResolve(self, fd, .no_such_pane, null, false, "selector too long");
        return;
    }
    if (total > 0) {
        wire.readExactTimeout(fd, buf[0..total], server.HANDLER_IO_TIMEOUT_MS) catch {
            self.ctlStreamDesynced(fd, "mid-message read failed");
            return;
        };
    }
    const session_sel = buf[0..req.session_len];
    const pane_sel = buf[req.session_len..total];
    ses.debugLog("resolve_pane_target: session='{s}' pane='{s}' is_uuid={d}", .{
        session_sel, pane_sel, req.pane_is_uuid,
    });

    // The session, if one was named. Unresolvable is distinct from "no pane":
    // a typo in the session must not read as a missing pane.
    var scope: ?[16]u8 = null;
    var scope_given = false;
    if (session_sel.len > 0) {
        if (self.ses_state.findDetachedSessionByNameOrPrefix(session_sel)) |sid| {
            scope = sid;
            scope_given = true;
        } else if (findAttachedSessionTarget(self, session_sel)) |resolution| switch (resolution) {
            .ambiguous => {
                replyResolve(self, fd, .ambiguous_session, null, false, "several sessions match that name");
                return;
            },
            .client_index => |idx| {
                scope = self.ses_state.store.clients.items[idx].session_id;
                scope_given = true;
            },
        } else {
            replyResolve(self, fd, .no_such_session, null, false, "no session matches");
            return;
        }
    }

    if (pane_sel.len == 0) {
        replyResolve(self, fd, .no_such_pane, null, false, "no pane selector given");
        return;
    }

    switch (pane_spawn_names.findPaneInScope(
        &self.ses_state.store,
        pane_sel,
        req.pane_is_uuid == 1,
        scope,
        scope_given,
    )) {
        .ambiguous => replyResolve(self, fd, .ambiguous_pane, null, false, if (req.pane_is_uuid == 1)
            "several panes share that uuid prefix; give more of it"
        else
            "several panes answer to that name; name the session with --session"),
        .none => replyResolve(self, fd, .no_such_pane, null, false, "no pane matches"),
        .one => |uuid| replyResolve(self, fd, .ok, uuid, paneHasFrontend(self, uuid), ""),
    }
}

/// Whether a live frontend is attached to the session owning `uuid`.
fn paneHasFrontend(self: *Server, uuid: [32]u8) bool {
    const pane = self.ses_state.store.panes.getPtr(uuid) orelse return false;
    const client_id = pane.attached_to orelse return false;
    for (self.ses_state.store.clients.items) |*client| {
        if (client.id == client_id) return client.mux_ctl_fd != null;
    }
    return false;
}

fn replyResolve(
    self: *Server,
    fd: posix.fd_t,
    outcome: wire.ResolvePaneOutcome,
    uuid: ?[32]u8,
    attached: bool,
    err_msg: []const u8,
) void {
    var r: wire.ResolvePaneTargetResult = .{
        .outcome = @intFromEnum(outcome),
        .uuid = uuid orelse @splat('0'),
        .attached = @intFromBool(attached),
        .error_len = @intCast(err_msg.len),
    };
    if (err_msg.len > 0) {
        self.replyOrCloseWithTrail(fd, .resolve_pane_target, std.mem.asBytes(&r), err_msg);
    } else {
        self.replyOrClose(fd, .resolve_pane_target, std.mem.asBytes(&r));
    }
}

const AttachedResolution = union(enum) {
    ambiguous: void,
    client_index: usize,
};

fn findAttachedSessionTarget(self: *Server, id: []const u8) ?AttachedResolution {
    var match_index: ?usize = null;
    var count: usize = 0;
    for (self.ses_state.store.clients.items, 0..) |client, i| {
        const sid = client.session_id orelse continue;
        if (client.session_name) |name| {
            if (std.ascii.eqlIgnoreCase(name, id)) return .{ .client_index = i };
        }
        const hex: [32]u8 = std.fmt.bytesToHex(&sid, .lower);
        if (id.len <= hex.len and std.mem.startsWith(u8, &hex, id)) {
            match_index = i;
            count += 1;
        }
    }
    if (count > 1) return .ambiguous;
    if (match_index) |i| return .{ .client_index = i };
    return null;
}

/// Kill every pane of an attached session, tell its frontend the session is
/// gone (session_stolen makes the mux exit cleanly), and remove the client.
fn killAttachedSessionAt(self: *Server, idx: usize) usize {
    // Copy pane uuids first: killPane mutates the client's pane list.
    var uuids: std.ArrayList([32]u8) = .empty;
    defer uuids.deinit(self.allocator);
    {
        const client = &self.ses_state.store.clients.items[idx];
        for (client.pane_uuids.items) |uuid| {
            uuids.append(self.allocator, uuid) catch break;
        }
        if (client.mux_ctl_fd) |mfd| {
            wire.writeControlTimeout(mfd, .session_stolen, &.{}, server.HANDLER_IO_TIMEOUT_MS) catch {};
        }
        self.purgeClientFdState(client.id);
    }

    var killed: usize = 0;
    for (uuids.items) |uuid| {
        self.ses_state.killPane(uuid) catch continue;
        killed += 1;
    }

    // Re-find by index validity: killPane does not mutate the clients list.
    const client = &self.ses_state.store.clients.items[idx];
    self.ses_state.releaseClientLocks(client.id);
    store_mod.closeClientFds(&self.ses_state.store, client);
    client.deinit();
    _ = self.ses_state.store.clients.orderedRemove(idx);
    self.ses_state.store.dirty = true;
    return killed;
}

fn replyKillTarget(self: *Server, fd: posix.fd_t, result: wire.KillTargetResult, err_msg: []const u8) void {
    var r = result;
    r.error_len = @intCast(err_msg.len);
    if (err_msg.len > 0) {
        self.replyOrCloseWithTrail(fd, .kill_target, std.mem.asBytes(&r), err_msg);
    } else {
        self.replyOrClose(fd, .kill_target, std.mem.asBytes(&r));
    }
}

fn replyDetachSession(
    self: *Server,
    fd: posix.fd_t,
    result: wire.DetachSessionResult,
    name: []const u8,
    err_msg: []const u8,
) void {
    var r = result;
    r.name_len = @intCast(name.len);
    r.error_len = @intCast(err_msg.len);
    if (name.len > 0 or err_msg.len > 0) {
        var trail_buf: [512]u8 = undefined;
        const n_len = @min(name.len, trail_buf.len);
        @memcpy(trail_buf[0..n_len], name[0..n_len]);
        const e_len = @min(err_msg.len, trail_buf.len - n_len);
        @memcpy(trail_buf[n_len .. n_len + e_len], err_msg[0..e_len]);
        r.name_len = @intCast(n_len);
        r.error_len = @intCast(e_len);
        self.replyOrCloseWithTrail(fd, .detach_session, std.mem.asBytes(&r), trail_buf[0 .. n_len + e_len]);
    } else {
        self.replyOrClose(fd, .detach_session, std.mem.asBytes(&r));
    }
}

/// Handle `detach_session` CLI request: cleanly detach an attached session
/// (by exact name, unique name/UUID prefix, or the sole attached session when
/// id is empty) and notify its frontend with `.session_detached` so it exits
/// with a clean detach banner rather than "session stolen".
pub fn handleDetachSession(self: *Server, fd: posix.fd_t, payload_len: u32, buf: []u8) void {
    defer {
        self.ses_state.store.noteClosedFd(fd);
        compat.closeFd(fd);
    }

    if (payload_len < @sizeOf(wire.DetachSession)) {
        self.skipBinaryPayload(fd, payload_len, buf);
        replyDetachSession(self, fd, .{ .success = 0 }, "", "invalid payload");
        return;
    }
    const req = wire.readStructTimeout(wire.DetachSession, fd, server.HANDLER_IO_TIMEOUT_MS) catch {
        self.ctlStreamDesynced(fd, "mid-message read failed");
        return;
    };
    if (req.id_len > buf.len) {
        self.skipBinaryPayload(fd, payload_len - @sizeOf(wire.DetachSession), buf);
        replyDetachSession(self, fd, .{ .success = 0 }, "", "session target too long");
        return;
    }
    if (req.id_len > 0) {
        wire.readExactTimeout(fd, buf[0..req.id_len], server.HANDLER_IO_TIMEOUT_MS) catch {
            self.ctlStreamDesynced(fd, "mid-message read failed");
            return;
        };
    }
    const id = buf[0..req.id_len];

    var matched_idx: ?usize = null;
    if (id.len == 0) {
        var attached_count: usize = 0;
        for (self.ses_state.store.clients.items, 0..) |client, i| {
            if (!client.keepalive or client.session_id == null) continue;
            matched_idx = i;
            attached_count += 1;
        }
        if (attached_count == 0) {
            replyDetachSession(self, fd, .{ .success = 0 }, "", "no attached sessions");
            return;
        }
        if (attached_count > 1) {
            replyDetachSession(self, fd, .{ .success = 0 }, "", "multiple attached sessions; specify a session name or UUID prefix");
            return;
        }
    } else {
        // 1) Exact name or UUID prefix via existing helper
        if (findAttachedSessionTarget(self, id)) |res| switch (res) {
            .ambiguous => {
                replyDetachSession(self, fd, .{ .success = 0 }, "", "ambiguous target: multiple attached sessions match");
                return;
            },
            .client_index => |i| matched_idx = i,
        } else {
            // 2) Case-insensitive name prefix among attached keepalive clients
            var count: usize = 0;
            for (self.ses_state.store.clients.items, 0..) |client, i| {
                if (!client.keepalive or client.session_id == null) continue;
                const sname = client.session_name orelse continue;
                if (sname.len >= id.len and std.ascii.eqlIgnoreCase(sname[0..id.len], id)) {
                    matched_idx = i;
                    count += 1;
                }
            }
            if (count > 1) {
                replyDetachSession(self, fd, .{ .success = 0 }, "", "ambiguous target: multiple attached sessions match");
                return;
            }
        }
    }

    const idx = matched_idx orelse {
        replyDetachSession(self, fd, .{ .success = 0 }, "", "no attached session matches");
        return;
    };

    const client = &self.ses_state.store.clients.items[idx];
    const sid = client.session_id orelse {
        replyDetachSession(self, fd, .{ .success = 0 }, "", "session has no id");
        return;
    };
    const hex_id: [32]u8 = std.fmt.bytesToHex(&sid, .lower);
    const pane_count: u16 = @intCast(@min(client.pane_uuids.items.len, std.math.maxInt(u16)));
    var name_copy_buf: [128]u8 = undefined;
    const raw_name = client.session_name orelse "";
    const name_len = @min(raw_name.len, name_copy_buf.len);
    @memcpy(name_copy_buf[0..name_len], raw_name[0..name_len]);
    const name_copy = name_copy_buf[0..name_len];

    if (self.ses_state.isSessionLocked(sid)) {
        replyDetachSession(self, fd, .{ .success = 0 }, "", "session is busy (another client is attaching)");
        return;
    }

    self.purgeClientFdState(client.id);
    if (!self.ses_state.forceDetachAttachedSessionWithNotify(sid, .session_detached)) {
        replyDetachSession(self, fd, .{ .success = 0 }, "", "failed to detach session");
        return;
    }
    self.ses_state.markDirty();
    self.persistNow();

    replyDetachSession(self, fd, .{
        .success = 1,
        .session_id = hex_id,
        .pane_count = pane_count,
    }, name_copy, "");
}

/// CLI → SES → POD: proxy `POD_HANDSHAKE_AUX_READ_V2` to a pane's local pod socket.
pub fn handlePaneReadProxy(self: *Server, fd: posix.fd_t, payload_len: u32) void {
    if (payload_len < @sizeOf(wire.PaneReadProxy)) {
        self.sendBinaryError(fd, "pane_read: payload too small");
        return;
    }
    const req = wire.readStructTimeout(wire.PaneReadProxy, fd, server.HANDLER_IO_TIMEOUT_MS) catch {
        self.ctlStreamDesynced(fd, "mid-message read failed");
        return;
    };
    const pane = self.ses_state.store.panes.getPtr(req.uuid) orelse {
        self.sendBinaryError(fd, "pane_read: pane not found");
        return;
    };

    var client = core.ipc.Client.connectTimeout(pane.pod_socket_path, 2000) catch {
        self.sendBinaryError(fd, "pane_read: pod not running");
        return;
    };
    defer client.close();

    const hello = [_]u8{ wire.POD_HANDSHAKE_AUX_READ_V2, wire.PROTOCOL_VERSION };
    wire.writeAllTimeout(client.fd, &hello, 2000) catch {
        self.sendBinaryError(fd, "pane_read: pod handshake failed");
        return;
    };
    wire.writeAllTimeout(client.fd, std.mem.asBytes(&req.req), 2000) catch {
        self.sendBinaryError(fd, "pane_read: pod request write failed");
        return;
    };

    var reply: wire.PodReadReplyV2 = undefined;
    wire.readExactTimeout(client.fd, std.mem.asBytes(&reply), 5000) catch {
        self.sendBinaryError(fd, "pane_read: pod reply read failed");
        return;
    };
    if (reply.text_len > wire.MAX_PAYLOAD_LEN) {
        self.sendBinaryError(fd, "pane_read: pod reply too large");
        return;
    }
    const text = if (reply.text_len > 0) blk: {
        const b = self.allocator.alloc(u8, reply.text_len) catch {
            self.sendBinaryError(fd, "pane_read: out of memory");
            return;
        };
        wire.readExactTimeout(client.fd, b, 5000) catch {
            self.allocator.free(b);
            self.sendBinaryError(fd, "pane_read: pod body read failed");
            return;
        };
        break :blk b;
    } else &[_]u8{};
    defer if (reply.text_len > 0) self.allocator.free(text);

    if (text.len > 0) {
        self.replyOrCloseWithTrail(fd, .pane_read, std.mem.asBytes(&reply), text);
    } else {
        self.replyOrClose(fd, .pane_read, std.mem.asBytes(&reply));
    }
}

/// CLI → SES → POD: proxy `POD_HANDSHAKE_AUX_INPUT` to a pane's local pod socket.
pub fn handlePaneSendProxy(self: *Server, fd: posix.fd_t, payload_len: u32) void {
    if (payload_len < @sizeOf(wire.PaneSendProxy)) {
        self.sendBinaryError(fd, "pane_send: payload too small");
        return;
    }
    const req = wire.readStructTimeout(wire.PaneSendProxy, fd, server.HANDLER_IO_TIMEOUT_MS) catch {
        self.ctlStreamDesynced(fd, "mid-message read failed");
        return;
    };
    if (req.data_len > wire.MAX_PAYLOAD_LEN or payload_len != @sizeOf(wire.PaneSendProxy) + req.data_len) {
        self.sendBinaryError(fd, "pane_send: invalid payload length");
        return;
    }
    const data = if (req.data_len > 0) blk: {
        const b = self.allocator.alloc(u8, req.data_len) catch {
            self.sendBinaryError(fd, "pane_send: out of memory");
            return;
        };
        wire.readExactTimeout(fd, b, server.HANDLER_IO_TIMEOUT_MS) catch {
            self.allocator.free(b);
            self.ctlStreamDesynced(fd, "mid-message read failed");
            return;
        };
        break :blk b;
    } else &[_]u8{};
    defer if (req.data_len > 0) self.allocator.free(data);

    const pane = self.ses_state.store.panes.getPtr(req.uuid) orelse {
        self.sendBinaryError(fd, "pane_send: pane not found");
        return;
    };

    var client = core.ipc.Client.connectTimeout(pane.pod_socket_path, 2000) catch {
        self.sendBinaryError(fd, "pane_send: pod not running");
        return;
    };
    defer client.close();

    wire.sendHandshake(client.fd, wire.POD_HANDSHAKE_AUX_INPUT) catch {
        self.sendBinaryError(fd, "pane_send: pod handshake failed");
        return;
    };
    var conn = client.toConnection();
    const CHUNK: usize = 32 * 1024;
    var off: usize = 0;
    while (off < data.len) {
        const end = @min(off + CHUNK, data.len);
        core.pod_protocol.writeFrame(&conn, .input, data[off..end]) catch {
            self.sendBinaryError(fd, "pane_send: pod write failed");
            return;
        };
        off = end;
    }
    self.replyOrClose(fd, .ok, &.{});
}

var active_observe_proxies: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);
const MAX_OBSERVE_PROXIES: u32 = 16;

fn observeProxyThread(cli_fd: posix.fd_t, pod_fd: posix.fd_t) void {
    defer {
        core.compat.closeFd(pod_fd);
        core.compat.closeFd(cli_fd);
        _ = active_observe_proxies.fetchSub(1, .monotonic);
    }
    var buf: [16384]u8 = undefined;
    var pfds = [_]posix.pollfd{
        .{ .fd = pod_fd, .events = posix.POLL.IN, .revents = 0 },
        .{ .fd = cli_fd, .events = posix.POLL.IN, .revents = 0 },
    };
    while (true) {
        pfds[0].revents = 0;
        pfds[1].revents = 0;
        const rc = posix.poll(&pfds, 5000) catch break;
        if (rc == 0) continue;
        if ((pfds[1].revents & (posix.POLL.HUP | posix.POLL.ERR | posix.POLL.NVAL)) != 0) break;
        if ((pfds[1].revents & posix.POLL.IN) != 0) {
            var drain: [64]u8 = undefined;
            const cn = core.compat.readFd(cli_fd, &drain) catch break;
            if (cn == 0) break;
        }
        if ((pfds[0].revents & posix.POLL.IN) != 0) {
            const n = core.compat.readFd(pod_fd, &buf) catch break;
            if (n == 0) break;
            wire.writeAllTimeout(cli_fd, buf[0..n], 5000) catch break;
        }
        if ((pfds[0].revents & (posix.POLL.HUP | posix.POLL.ERR | posix.POLL.NVAL)) != 0) break;
    }
}

/// CLI → SES → POD: bridge `POD_HANDSHAKE_AUX_OBSERVER` raw pod_protocol frames over `ses.sock`.
pub fn handleCliObserveProxy(self: *Server, cli_fd: posix.fd_t) void {
    var uuid: [32]u8 = undefined;
    wire.readExactTimeout(cli_fd, &uuid, server.HANDLER_IO_TIMEOUT_MS) catch {
        core.compat.closeFd(cli_fd);
        return;
    };

    const prev = active_observe_proxies.fetchAdd(1, .monotonic);
    if (prev >= MAX_OBSERVE_PROXIES) {
        _ = active_observe_proxies.fetchSub(1, .monotonic);
        core.compat.closeFd(cli_fd);
        return;
    }

    const pane = self.ses_state.store.panes.getPtr(uuid) orelse {
        _ = active_observe_proxies.fetchSub(1, .monotonic);
        core.compat.closeFd(cli_fd);
        return;
    };

    var pod_client = core.ipc.Client.connectTimeout(pane.pod_socket_path, 2000) catch {
        _ = active_observe_proxies.fetchSub(1, .monotonic);
        core.compat.closeFd(cli_fd);
        return;
    };

    wire.sendHandshake(pod_client.fd, wire.POD_HANDSHAKE_AUX_OBSERVER) catch {
        pod_client.close();
        _ = active_observe_proxies.fetchSub(1, .monotonic);
        core.compat.closeFd(cli_fd);
        return;
    };

    const pod_fd = pod_client.fd;
    const thread = std.Thread.spawn(.{}, observeProxyThread, .{ cli_fd, pod_fd }) catch {
        core.compat.closeFd(pod_fd);
        _ = active_observe_proxies.fetchSub(1, .monotonic);
        core.compat.closeFd(cli_fd);
        return;
    };
    thread.detach();
}
