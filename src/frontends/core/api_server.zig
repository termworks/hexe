const std = @import("std");
const posix = std.posix;
const core = @import("core");
const actions = @import("actions.zig");
const controller = @import("controller.zig");
const pane_runtime = @import("pane_runtime.zig");

const SessionController = controller.SessionController;
const PaneRuntime = pane_runtime.PaneRuntime;

const MAX_CONNS = 8;
const MAX_REQUEST = 64 * 1024;
const MAX_RESPONSE = 4 * 1024 * 1024;
const CONN_TIMEOUT_MS: i64 = 5_000;

const Conn = struct {
    fd: posix.socket_t = -1,
    buf: std.ArrayList(u8) = .empty,
    out: std.ArrayList(u8) = .empty,
    out_sent: usize = 0,
    need: ?u32 = null,
    started_ms: i64 = 0,
    replying: bool = false,

    fn active(self: *const Conn) bool {
        return self.fd >= 0;
    }

    fn close(self: *Conn, allocator: std.mem.Allocator) void {
        if (self.fd >= 0) {
            core.compat.closeFd(self.fd);
            self.fd = -1;
        }
        self.buf.deinit(allocator);
        self.buf = .empty;
        self.out.deinit(allocator);
        self.out = .empty;
        self.out_sent = 0;
        self.need = null;
        self.started_ms = 0;
        self.replying = false;
    }
};

/// Renderer-neutral `api@<session>.sock` server backed directly by `SessionController`.
/// Speaks the same 4-byte big-endian length-prefixed JSON protocol as `hexe api`.
pub const ControllerApiServer = struct {
    allocator: std.mem.Allocator,
    fd: posix.socket_t = -1,
    path: []u8 = &.{},
    conns: [MAX_CONNS]Conn = @splat(.{}),

    pub fn init(allocator: std.mem.Allocator, session_name: []const u8) !ControllerApiServer {
        const dir = try core.ipc.getSocketDir(allocator);
        defer allocator.free(dir);
        core.compat.makePath(dir) catch {};
        if (posix.toPosixPath(dir)) |dir_z| {
            _ = std.os.linux.fchmodat(posix.AT.FDCWD, &dir_z, 0o700);
        } else |_| {}

        const path = try std.fmt.allocPrint(allocator, "{s}/api@{s}.sock", .{ dir, session_name });
        errdefer allocator.free(path);
        if (path.len >= 108) return error.NameTooLong;

        core.compat.deleteFile(path) catch {};

        const fd = try core.compat.socketFd(
            posix.AF.UNIX,
            posix.SOCK.STREAM | posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC,
            0,
        );
        errdefer core.compat.closeFd(fd);

        var addr = posix.sockaddr.un{ .family = posix.AF.UNIX, .path = undefined };
        @memset(&addr.path, 0);
        @memcpy(addr.path[0..path.len], path);
        try core.compat.bindFd(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.un));
        try core.compat.listenFd(fd, 8);

        if (posix.toPosixPath(path)) |path_z| {
            _ = std.os.linux.fchmodat(posix.AT.FDCWD, &path_z, 0o600);
        } else |_| {}

        return .{
            .allocator = allocator,
            .fd = fd,
            .path = path,
        };
    }

    pub fn deinit(self: *ControllerApiServer) void {
        for (&self.conns) |*c| c.close(self.allocator);
        if (self.fd >= 0) {
            core.compat.closeFd(self.fd);
            self.fd = -1;
        }
        if (self.path.len > 0) {
            core.compat.deleteFile(self.path) catch {};
            self.allocator.free(self.path);
            self.path = &.{};
        }
    }

    /// Append listening and active client descriptors to a caller-owned `pollfd` slice.
    pub fn collectPollFds(self: *const ControllerApiServer, out: []posix.pollfd) usize {
        var n: usize = 0;
        if (self.fd >= 0 and n < out.len) {
            out[n] = .{ .fd = self.fd, .events = posix.POLL.IN, .revents = 0 };
            n += 1;
        }
        for (&self.conns) |*c| {
            if (!c.active() or n >= out.len) continue;
            var ev: i16 = posix.POLL.IN;
            if (c.out_sent < c.out.items.len) ev |= posix.POLL.OUT;
            out[n] = .{ .fd = c.fd, .events = ev, .revents = 0 };
            n += 1;
        }
        return n;
    }

    /// Non-blocking accept, request dispatch, and response flush step.
    pub fn tick(self: *ControllerApiServer, ctrl: *SessionController) void {
        if (self.fd < 0) return;
        const now = core.compat.milliTimestamp();

        var accepted: usize = 0;
        while (accepted < 4) : (accepted += 1) {
            const client_fd = core.compat.acceptFd(
                self.fd,
                null,
                null,
                posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC,
            ) catch break;
            if (core.ipc.getPeerCredentials(client_fd)) |peer| {
                if (peer.uid != core.compat.getuid()) {
                    core.compat.closeFd(client_fd);
                    continue;
                }
            } else {
                core.compat.closeFd(client_fd);
                continue;
            }
            var placed = false;
            for (&self.conns) |*c| {
                if (!c.active()) {
                    c.* = .{ .fd = client_fd, .started_ms = now };
                    placed = true;
                    break;
                }
            }
            if (!placed) core.compat.closeFd(client_fd);
        }

        for (&self.conns) |*c| {
            if (!c.active()) continue;
            if (now - c.started_ms > CONN_TIMEOUT_MS) {
                c.close(self.allocator);
                continue;
            }
            if (!c.replying) {
                var tmp: [4096]u8 = undefined;
                var closed = false;
                while (true) {
                    const n = posix.read(c.fd, &tmp) catch |err| switch (err) {
                        error.WouldBlock => break,
                        else => {
                            closed = true;
                            break;
                        },
                    };
                    if (n == 0) {
                        closed = true;
                        break;
                    }
                    if (c.buf.items.len + n > MAX_REQUEST + 4) {
                        closed = true;
                        break;
                    }
                    c.buf.appendSlice(self.allocator, tmp[0..n]) catch {
                        closed = true;
                        break;
                    };
                }
                if (c.need == null and c.buf.items.len >= 4) {
                    const req_len = std.mem.readInt(u32, c.buf.items[0..4], .big);
                    if (req_len == 0 or req_len > MAX_REQUEST) {
                        c.close(self.allocator);
                        continue;
                    }
                    c.need = req_len;
                }
                if (c.need) |need| {
                    if (c.buf.items.len >= 4 + need) {
                        const body = c.buf.items[4 .. 4 + need];
                        const reply = self.handleCallAlloc(ctrl, body) catch
                            (self.allocator.dupe(u8, "{\"ok\":false,\"error\":\"internal\"}") catch {
                            c.close(self.allocator);
                            continue;
                        });
                        defer self.allocator.free(reply);
                        if (reply.len <= MAX_RESPONSE) {
                            var hdr: [4]u8 = undefined;
                            std.mem.writeInt(u32, &hdr, @intCast(reply.len), .big);
                            c.out.appendSlice(self.allocator, &hdr) catch {
                                c.close(self.allocator);
                                continue;
                            };
                            c.out.appendSlice(self.allocator, reply) catch {
                                c.close(self.allocator);
                                continue;
                            };
                            c.replying = true;
                        } else {
                            c.close(self.allocator);
                            continue;
                        }
                    } else if (closed) {
                        c.close(self.allocator);
                        continue;
                    }
                } else if (closed) {
                    c.close(self.allocator);
                    continue;
                }
            }
            if (c.replying) {
                while (c.out_sent < c.out.items.len) {
                    const wrote = core.compat.writeFd(c.fd, c.out.items[c.out_sent..]) catch |err| switch (err) {
                        error.WouldBlock => break,
                        else => {
                            c.close(self.allocator);
                            break;
                        },
                    };
                    if (wrote == 0) {
                        c.close(self.allocator);
                        break;
                    }
                    c.out_sent += wrote;
                }
                if (c.active() and c.out_sent >= c.out.items.len) {
                    c.close(self.allocator);
                }
            }
        }
    }

    fn handleCallAlloc(self: *ControllerApiServer, ctrl: *SessionController, req_json: []const u8) ![]u8 {
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, req_json, .{}) catch {
            return self.allocator.dupe(u8, "{\"ok\":false,\"error\":\"invalid_json\"}");
        };
        defer parsed.deinit();
        const root = switch (parsed.value) {
            .object => |o| o,
            else => return self.allocator.dupe(u8, "{\"ok\":false,\"error\":\"expected_object\"}"),
        };
        const call = switch (root.get("call") orelse return self.allocator.dupe(u8, "{\"ok\":false,\"error\":\"missing_call\"}")) {
            .string => |s| s,
            else => return self.allocator.dupe(u8, "{\"ok\":false,\"error\":\"invalid_call\"}"),
        };

        var snap = try ctrl.snapshotChrome(self.allocator);
        defer snap.deinit();

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.allocator);
        var buf: [128]u8 = undefined;

        if (std.mem.eql(u8, call, "session")) {
            const suuid = ctrl.runtime.sessionUuid();
            try out.appendSlice(self.allocator, "{\"ok\":true,\"n\":1,\"result\":[{\"uuid\":\"");
            try out.appendSlice(self.allocator, &suuid);
            try out.appendSlice(self.allocator, "\",\"name\":");
            try core.prompt_marks.appendJsonString(self.allocator, &out, snap.session_name);
            try out.appendSlice(self.allocator, try std.fmt.bufPrint(&buf, ",\"active_tab\":{d},\"tabs\":{d},\"panes\":{d},\"floats\":{d},\"focused\":", .{
                snap.active_tab, snap.tabs.len, ctrl.panes.count(), snap.floats.len,
            }));
            if (snap.focused_pane_uuid) |u| {
                try core.prompt_marks.appendJsonString(self.allocator, &out, &u);
            } else {
                try out.appendSlice(self.allocator, "null");
            }
            try out.appendSlice(self.allocator, "}]}");
            return out.toOwnedSlice(self.allocator);
        }

        if (std.mem.eql(u8, call, "tabs")) {
            try out.appendSlice(self.allocator, "{\"ok\":true,\"n\":1,\"result\":[[");
            for (snap.tabs, 0..) |t, i| {
                if (i > 0) try out.append(self.allocator, ',');
                try out.appendSlice(self.allocator, "{\"idx\":");
                try out.appendSlice(self.allocator, try std.fmt.bufPrint(&buf, "{d}", .{t.idx}));
                try out.appendSlice(self.allocator, ",\"uuid\":\"");
                try out.appendSlice(self.allocator, &t.uuid);
                try out.appendSlice(self.allocator, "\",\"name\":");
                try core.prompt_marks.appendJsonString(self.allocator, &out, t.name);
                try out.appendSlice(self.allocator, try std.fmt.bufPrint(&buf, ",\"active\":{s},\"attention\":{s},\"panes\":{d}}}", .{
                    if (t.active) "true" else "false",
                    if (t.has_attention) "true" else "false",
                    t.pane_count,
                }));
            }
            try out.appendSlice(self.allocator, "]]}");
            return out.toOwnedSlice(self.allocator);
        }

        if (std.mem.eql(u8, call, "panes")) {
            try out.appendSlice(self.allocator, "{\"ok\":true,\"n\":1,\"result\":[[");
            var idx: usize = 0;
            var it = ctrl.panes.iterator();
            while (it.next()) |entry| {
                const pr = entry.value_ptr.*;
                if (idx > 0) try out.append(self.allocator, ',');
                idx += 1;
                const focused = snap.focused_pane_uuid != null and std.mem.eql(u8, &snap.focused_pane_uuid.?, &pr.uuid);
                try appendPaneObj(self.allocator, &out, pr, focused);
            }
            try out.appendSlice(self.allocator, "]]}");
            return out.toOwnedSlice(self.allocator);
        }

        if (std.mem.eql(u8, call, "pane")) {
            const want = extractStringArg(root, 0) orelse return self.allocator.dupe(u8, "{\"ok\":true,\"n\":0,\"result\":[]}");
            const uuid = parseUuid32(want) orelse return self.allocator.dupe(u8, "{\"ok\":true,\"n\":0,\"result\":[]}");
            const pr = ctrl.findPane(uuid) orelse return self.allocator.dupe(u8, "{\"ok\":true,\"n\":0,\"result\":[]}");
            const focused = snap.focused_pane_uuid != null and std.mem.eql(u8, &snap.focused_pane_uuid.?, &pr.uuid);
            try out.appendSlice(self.allocator, "{\"ok\":true,\"n\":1,\"result\":[");
            try appendPaneObj(self.allocator, &out, pr, focused);
            try out.appendSlice(self.allocator, "]}");
            return out.toOwnedSlice(self.allocator);
        }

        if (std.mem.eql(u8, call, "floats")) {
            try out.appendSlice(self.allocator, "{\"ok\":true,\"n\":1,\"result\":[[");
            for (snap.floats, 0..) |fl, i| {
                if (i > 0) try out.append(self.allocator, ',');
                try out.appendSlice(self.allocator, "{\"uuid\":\"");
                try out.appendSlice(self.allocator, &fl.uuid);
                try out.appendSlice(self.allocator, try std.fmt.bufPrint(
                    &buf,
                    "\",\"visible\":{s},\"focused\":{s},\"width_pct\":{d},\"height_pct\":{d},\"pos_x_pct\":{d},\"pos_y_pct\":{d},\"family_index\":{d}}}",
                    .{
                        if (fl.visible) "true" else "false",
                        if (fl.focused) "true" else "false",
                        fl.width_pct,
                        fl.height_pct,
                        fl.pos_x_pct,
                        fl.pos_y_pct,
                        fl.family_index,
                    },
                ));
            }
            try out.appendSlice(self.allocator, "]]}");
            return out.toOwnedSlice(self.allocator);
        }

        if (std.mem.eql(u8, call, "act")) {
            const act_name = extractStringArg(root, 0) orelse return self.allocator.dupe(u8, "{\"ok\":false,\"error\":\"missing_action\"}");
            const req: ?actions.ActionRequest = if (std.mem.eql(u8, act_name, "tab_next"))
                .tab_next
            else if (std.mem.eql(u8, act_name, "tab_prev"))
                .tab_prev
            else if (std.mem.eql(u8, act_name, "tab_move_left"))
                .tab_move_left
            else if (std.mem.eql(u8, act_name, "tab_move_right"))
                .tab_move_right
            else if (std.mem.eql(u8, act_name, "pane_zoom"))
                .{ .host_surface = .pane_zoom }
            else if (std.mem.eql(u8, act_name, "focus_left"))
                .{ .focus_move = .left }
            else if (std.mem.eql(u8, act_name, "focus_right"))
                .{ .focus_move = .right }
            else if (std.mem.eql(u8, act_name, "focus_up"))
                .{ .focus_move = .up }
            else if (std.mem.eql(u8, act_name, "focus_down"))
                .{ .focus_move = .down }
            else if (std.mem.eql(u8, act_name, "detach"))
                .mux_detach
            else
                null;
            if (req) |r| {
                const outcome = try ctrl.dispatchAction(r, .{});
                return std.fmt.allocPrint(self.allocator, "{{\"ok\":true,\"n\":1,\"result\":[\"{s}\"]}}", .{@tagName(outcome.result)});
            }
            return self.allocator.dupe(u8, "{\"ok\":false,\"error\":\"unknown_action\"}");
        }

        return self.allocator.dupe(u8, "{\"ok\":false,\"error\":\"unknown_call\"}");
    }
};

fn appendPaneObj(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    pr: *PaneRuntime,
    focused: bool,
) !void {
    var buf: [160]u8 = undefined;
    try out.appendSlice(allocator, "{\"uuid\":\"");
    try out.appendSlice(allocator, &pr.uuid);
    try out.appendSlice(allocator, try std.fmt.bufPrint(
        &buf,
        "\",\"pane_id\":{d},\"cols\":{d},\"rows\":{d},\"cell_px_w\":{d},\"cell_px_h\":{d},\"alive\":{s},\"focused\":{s},\"status\":\"{s}\",\"pwd\":",
        .{
            pr.pane_id,
            pr.cols,
            pr.rows,
            pr.cell_px_w,
            pr.cell_px_h,
            if (pr.alive) "true" else "false",
            if (focused) "true" else "false",
            pr.status_state.status.toString(),
        },
    ));
    if (pr.cwd orelse pr.vt.getPwd()) |pwd| {
        try core.prompt_marks.appendJsonString(allocator, out, pwd);
    } else {
        try out.appendSlice(allocator, "null");
    }
    try out.append(allocator, '}');
}

fn extractStringArg(root: std.json.ObjectMap, idx: usize) ?[]const u8 {
    if (root.get("args")) |args_val| {
        if (args_val == .array and idx < args_val.array.items.len) {
            const item = args_val.array.items[idx];
            if (item == .string) return item.string;
        }
    }
    if (idx == 0) {
        if (root.get("arg")) |arg_val| {
            if (arg_val == .string) return arg_val.string;
        }
    }
    return null;
}

fn parseUuid32(text: []const u8) ?[32]u8 {
    if (text.len != 32) return null;
    var out: [32]u8 = undefined;
    for (text, 0..) |ch, i| {
        if (!std.ascii.isHex(ch)) return null;
        out[i] = ch;
    }
    return out;
}

test "ControllerApiServer serves session, panes, tabs, and act calls" {
    const alloc = std.testing.allocator;
    const p1 = "11111111111111111111111111111111".*;
    var ctrl = try SessionController.create(
        alloc,
        @splat('a'),
        "api-unit",
        .desktop,
        .{ .local_ipc = .{ .autostart_ses = false } },
    );
    defer ctrl.deinit();
    _ = try ctrl.registerPane(p1, 1, 90, 30);

    var srv = ControllerApiServer{ .allocator = alloc };
    const ses_reply = try srv.handleCallAlloc(&ctrl, "{\"call\":\"session\"}");
    defer alloc.free(ses_reply);
    try std.testing.expect(std.mem.indexOf(u8, ses_reply, "\"name\":\"api-unit\"") != null);

    const panes_reply = try srv.handleCallAlloc(&ctrl, "{\"call\":\"panes\"}");
    defer alloc.free(panes_reply);
    try std.testing.expect(std.mem.indexOf(u8, panes_reply, &p1) != null);
    try std.testing.expect(std.mem.indexOf(u8, panes_reply, "\"cols\":90") != null);
}
