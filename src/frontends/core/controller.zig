const std = @import("std");
const core = @import("core");
const pop = @import("pop");

const actions = @import("actions.zig");
const ctl_events = @import("ctl_events.zig");
const events = @import("events.zig");
const pane_runtime = @import("pane_runtime.zig");
const ses_events = @import("ses_events.zig");
const view_model = @import("view_model.zig");
const vt_events = @import("vt_events.zig");
const vt_write_queue = @import("vt_write_queue.zig");

const PaneRuntime = pane_runtime.PaneRuntime;
const SessionView = view_model.SessionView;
const wire = core.wire;
const pod_protocol = core.pod_protocol;

const MAX_PENDING_VT_BYTES: usize = 8 * 1024 * 1024;

/// Outbound VT frame sink. Defaults to writing directly to `runtime.currentVtFd()`
/// with the pod's 16-byte `(epoch, seq)` prefix on `.input` frames; GUI hosts or
/// headless tests may install a custom callback.
pub const TransportSink = struct {
    ctx: ?*anyopaque = null,
    send_vt_fn: ?*const fn (ctx: ?*anyopaque, pane_id: u16, frame_type: u8, payload: []const u8) bool = null,
};

pub const TabSummary = struct {
    idx: usize,
    uuid: [32]u8,
    name: []const u8,
    active: bool,
    has_attention: bool,
    pane_count: usize,
};

pub const FloatWindowSummary = struct {
    uuid: [32]u8,
    parent_tab: ?usize,
    parent_float: ?[32]u8,
    family_index: u8,
    float_key: u8,
    visible: bool,
    focused: bool,
    width_pct: u8,
    height_pct: u8,
    pos_x_pct: u8,
    pos_y_pct: u8,
    pad_x: u8,
    pad_y: u8,
    status: core.pane_status.Status,
    attention: bool,
    password_mode: bool,
};

pub const PopupSnapshot = union(enum) {
    none,
    confirm: struct {
        message: []const u8,
        subtitle: ?[]const u8,
        selected: pop.Selection,
    },
    picker: struct {
        title: ?[]const u8,
        items: []const []const u8,
        selected: usize,
    },
    input: struct {
        message: []const u8,
        subtitle: ?[]const u8,
        placeholder: ?[]const u8,
        text: []const u8,
        cursor: usize,
    },
};

/// Pure-data UI chrome snapshot for native GUI or TUI renderers.
/// Slices borrow from the controller's live state; `deinit` frees only the
/// summary arrays allocated for this frame.
pub const ChromeSnapshot = struct {
    allocator: std.mem.Allocator,
    session_name: []const u8,
    active_tab: usize,
    focused_pane_uuid: ?[32]u8,
    zoomed_pane_uuid: ?[32]u8,
    tabs: []TabSummary,
    active_layout: ?*const core.session_model.SessionLayoutNode,
    floats: []FloatWindowSummary,
    popup: PopupSnapshot,
    notification: ?[]const u8,

    pub fn deinit(self: *ChromeSnapshot) void {
        self.allocator.free(self.tabs);
        self.allocator.free(self.floats);
        self.* = undefined;
    }
};

pub const TickResult = struct {
    view_changed: bool = false,
    dirty_panes: usize = 0,
    stop: ?events.StopRequest = null,
};

/// Renderer-agnostic session controller for GUI, web, syslink, and TUI hosts.
///
/// Owns `FrontendRuntime`, `SessionView`, per-pane `PaneRuntime` instances with
/// independent `(cols, rows, cell_px)` sizing, pure-data `pop.PopupManager`, and
/// semantic action dispatch with zero `vaxis` dependency.
pub const SessionController = struct {
    allocator: std.mem.Allocator,
    runtime: *core.FrontendRuntime,
    owns_runtime: bool = false,
    view: ?SessionView = null,

    panes: std.AutoHashMap([32]u8, *PaneRuntime),
    pane_ids: std.AutoHashMap(u16, [32]u8),
    popups: pop.PopupManager,

    tab_wrap: bool = true,
    zoomed_pane_uuid: ?[32]u8 = null,

    vt_reader: vt_events.MuxVtReader = .{},
    vt_write_queue: vt_write_queue.Queue = .{},
    vt_buf: ?[]u8 = null,
    transport_sink: TransportSink = .{},

    pub fn initExisting(allocator: std.mem.Allocator, runtime: *core.FrontendRuntime) SessionController {
        var epoch_bytes: [8]u8 = undefined;
        core.compat.randomBytes(&epoch_bytes);
        const epoch = std.mem.readInt(u64, &epoch_bytes, .little);
        return .{
            .allocator = allocator,
            .runtime = runtime,
            .owns_runtime = false,
            .panes = std.AutoHashMap([32]u8, *PaneRuntime).init(allocator),
            .pane_ids = std.AutoHashMap(u16, [32]u8).init(allocator),
            .popups = pop.PopupManager.init(allocator),
            .vt_write_queue = .{ .epoch = if (epoch == 0) 1 else epoch },
        };
    }

    pub fn create(
        allocator: std.mem.Allocator,
        session_id: [32]u8,
        session_name: []const u8,
        frontend_kind: core.FrontendKind,
        transport: core.FrontendTransport,
    ) !SessionController {
        const runtime = try core.FrontendRuntime.create(
            allocator,
            session_id,
            session_name,
            false,
            null,
            null,
            frontend_kind,
            transport,
        );
        var ctrl = initExisting(allocator, runtime);
        ctrl.owns_runtime = true;
        return ctrl;
    }

    pub fn deinit(self: *SessionController) void {
        var it = self.panes.valueIterator();
        while (it.next()) |pane_ptr| {
            pane_ptr.*.deinit();
            self.allocator.destroy(pane_ptr.*);
        }
        self.panes.deinit();
        self.pane_ids.deinit();
        self.popups.deinit();
        self.vt_write_queue.deinit(self.allocator);
        if (self.vt_buf) |buf| self.allocator.free(buf);
        self.vt_buf = null;
        if (self.view) |*view| view.deinit();
        self.view = null;
        if (self.owns_runtime) {
            self.runtime.destroy();
            self.owns_runtime = false;
        }
        self.* = undefined;
    }

    pub fn setTransportSink(self: *SessionController, sink: TransportSink) void {
        self.transport_sink = sink;
    }

    pub fn attach(self: *SessionController) !core.FrontendRuntime.StartupAttachResult {
        const result = try self.runtime.attachFrontend();
        self.refreshViewFromRuntime() catch |err| switch (err) {
            error.NoAttachedSnapshot => {},
            else => return err,
        };
        return result;
    }

    pub fn loadSessionViewJson(self: *SessionController, json: []const u8) !void {
        var next = try SessionView.fromJson(self.allocator, json);
        errdefer next.deinit();
        if (self.view) |*old| old.deinit();
        self.view = next;
        try self.syncPanesFromView();
    }

    pub fn refreshViewFromRuntime(self: *SessionController) !void {
        var next = try SessionView.fromRuntime(self.allocator, self.runtime);
        errdefer next.deinit();
        if (self.view) |*old| old.deinit();
        self.view = next;
        try self.syncPanesFromView();
    }

    /// Ensure every pane present in `self.view` has a live `PaneRuntime` and
    /// drop runtimes for panes removed from the view.
    pub fn syncPanesFromView(self: *SessionController) !void {
        const view = if (self.view) |*v| v else return;
        for (view.panes.items) |pv| {
            if (self.panes.get(pv.uuid) == null) {
                const pr = try self.allocator.create(PaneRuntime);
                errdefer self.allocator.destroy(pr);
                try pr.initInPlace(self.allocator, pv.uuid, 0, 80, 24);
                try self.panes.put(pv.uuid, pr);
            }
        }

        var stale: std.ArrayList([32]u8) = .empty;
        defer stale.deinit(self.allocator);
        var it = self.panes.keyIterator();
        while (it.next()) |uuid| {
            if (view.findPane(uuid.*) == null) {
                try stale.append(self.allocator, uuid.*);
            }
        }
        for (stale.items) |uuid| {
            self.removePane(uuid);
        }
    }

    /// Register or update a pane runtime with its SES mux `pane_id`.
    pub fn registerPane(
        self: *SessionController,
        uuid: [32]u8,
        pane_id: u16,
        cols: u16,
        rows: u16,
    ) !*PaneRuntime {
        if (self.panes.get(uuid)) |existing| {
            if (existing.pane_id != 0 and existing.pane_id != pane_id) {
                _ = self.pane_ids.remove(existing.pane_id);
            }
            existing.pane_id = pane_id;
            if (pane_id != 0) try self.pane_ids.put(pane_id, uuid);
            return existing;
        }
        const pr = try self.allocator.create(PaneRuntime);
        errdefer self.allocator.destroy(pr);
        try pr.initInPlace(self.allocator, uuid, pane_id, cols, rows);
        errdefer pr.deinit();
        try self.panes.put(uuid, pr);
        if (pane_id != 0) try self.pane_ids.put(pane_id, uuid);
        return pr;
    }

    /// Create a live pod pane on SES, bind a new tab for it, and send its initial size.
    pub fn openPane(
        self: *SessionController,
        tab_name: []const u8,
        shell: ?[]const u8,
        cwd: ?[]const u8,
        cols: u16,
        rows: u16,
        cell_px_w: u16,
        cell_px_h: u16,
    ) !*PaneRuntime {
        const created = try self.runtime.createPane(shell, cwd, null, null, null, null, null);
        const tab_idx: usize = if (self.view) |*v| v.tabs.items.len else 0;
        const tab_uuid = core.ipc.generateUuid();
        const name = if (tab_name.len > 0) tab_name else "main";
        try self.runtime.sessionAddTab(tab_uuid, created.uuid, tab_idx, name);
        _ = self.runtime.applyPendingSessionSnapshot();
        _ = self.pollCtlEvents(8) catch 0;
        _ = self.runtime.applyPendingSessionSnapshot();
        self.refreshViewFromRuntime() catch |err| switch (err) {
            error.NoAttachedSnapshot => {},
            else => return err,
        };
        const pr = try self.registerPane(created.uuid, created.pane_id, cols, rows);
        _ = try self.resizePane(created.uuid, cols, rows, cell_px_w, cell_px_h);
        return pr;
    }

    /// Split an existing pane on SES and register the new pane runtime.
    pub fn splitPane(
        self: *SessionController,
        source_uuid: [32]u8,
        dir: core.session_model.SessionSplitDir,
        shell: ?[]const u8,
        cwd: ?[]const u8,
        cols: u16,
        rows: u16,
        cell_px_w: u16,
        cell_px_h: u16,
    ) !*PaneRuntime {
        const view = if (self.view) |*v| v else return error.NoAttachedSnapshot;
        const owner_tab: usize = if (view.findPane(source_uuid)) |pv|
            (pv.parent_tab orelse view.active_tab)
        else
            view.active_tab;
        if (owner_tab >= view.tabs.items.len) return error.InvalidTab;
        const tab_uuid = view.tabs.items[owner_tab].uuid;

        const created = try self.runtime.createPane(shell, cwd, null, null, null, null, source_uuid);
        try self.runtime.sessionSplitPane(tab_uuid, source_uuid, created.uuid, owner_tab, created.uuid, dir);
        _ = self.runtime.applyPendingSessionSnapshot();
        _ = self.pollCtlEvents(8) catch 0;
        _ = self.runtime.applyPendingSessionSnapshot();
        self.refreshViewFromRuntime() catch |err| switch (err) {
            error.NoAttachedSnapshot => {},
            else => return err,
        };
        const pr = try self.registerPane(created.uuid, created.pane_id, cols, rows);
        _ = try self.resizePane(created.uuid, cols, rows, cell_px_w, cell_px_h);
        return pr;
    }

    /// Open a floating pane on SES and register its independent pane runtime.
    pub fn openFloat(
        self: *SessionController,
        parent_tab: ?usize,
        float_key: u8,
        width_pct: u8,
        height_pct: u8,
        pos_x_pct: u8,
        pos_y_pct: u8,
        shell: ?[]const u8,
        cwd: ?[]const u8,
        cols: u16,
        rows: u16,
        cell_px_w: u16,
        cell_px_h: u16,
    ) !*PaneRuntime {
        const active_tab: ?usize = if (self.view) |*v| v.active_tab else null;
        const created = try self.runtime.createPane(shell, cwd, null, null, null, null, null);
        const tab_vis: u64 = if (parent_tab) |pt|
            (if (pt < 64) (@as(u64, 1) << @intCast(pt)) else 0)
        else if (active_tab) |at|
            (if (at < 64) (@as(u64, 1) << @intCast(at)) else 1)
        else
            1;
        try self.runtime.sessionSyncFloat(
            created.uuid,
            active_tab,
            parent_tab,
            true,
            tab_vis,
            false,
            false,
            float_key,
            width_pct,
            height_pct,
            pos_x_pct,
            pos_y_pct,
            1,
            0,
            true,
            null,
            0,
        );
        _ = self.runtime.applyPendingSessionSnapshot();
        _ = self.pollCtlEvents(8) catch 0;
        _ = self.runtime.applyPendingSessionSnapshot();
        self.refreshViewFromRuntime() catch |err| switch (err) {
            error.NoAttachedSnapshot => {},
            else => return err,
        };
        const pr = try self.registerPane(created.uuid, created.pane_id, cols, rows);
        _ = try self.resizePane(created.uuid, cols, rows, cell_px_w, cell_px_h);
        return pr;
    }

    /// Rename a tab in the canonical SES session snapshot.
    pub fn renameTab(self: *SessionController, tab_idx: usize, name: []const u8) !void {
        const view = if (self.view) |*v| v else return error.NoAttachedSnapshot;
        if (tab_idx >= view.tabs.items.len) return error.InvalidTab;
        try self.runtime.sessionRenameTab(view.tabs.items[tab_idx].uuid, name);
        _ = self.runtime.setTabName(tab_idx, name);
        _ = self.runtime.applyPendingSessionSnapshot();
        _ = self.pollCtlEvents(8) catch 0;
        _ = self.runtime.applyPendingSessionSnapshot();
        self.refreshViewFromRuntime() catch {};
    }

    /// Close a pane on SES and remove its local runtime.
    pub fn closePane(self: *SessionController, uuid: [32]u8) !void {
        if (self.view) |*v| {
            if (v.findFloat(uuid) != null) {
                self.runtime.sessionRemoveFloat(uuid) catch {};
            }
        }
        try self.runtime.killPane(uuid);
        self.removePane(uuid);
        _ = self.pollCtlEvents(8) catch 0;
        _ = self.runtime.applyPendingSessionSnapshot();
        self.refreshViewFromRuntime() catch {};
    }

    /// Reattach to an existing detached session, adopt its panes, and trigger backlog replay.
    pub fn reattachSession(self: *SessionController, target: []const u8) !bool {
        self.runtime.beginReattach();
        defer self.runtime.endReattach();

        var reattach = (try self.runtime.reattachSessionProjection(target)) orelse return false;
        defer reattach.deinit();

        if (try self.runtime.completeReattach()) |nc| {
            var owned_nc = nc;
            owned_nc.deinit(self.allocator);
        }
        try self.refreshViewFromRuntime();

        for (reattach.pane_uuids) |uuid| {
            const adopted = self.runtime.adoptPane(uuid) catch continue;
            const pr = try self.registerPane(adopted.uuid, adopted.pane_id, 80, 24);
            pr.beginBacklogReplay();
        }
        try self.runtime.requestBacklogReplay();
        return true;
    }

    pub fn removePane(self: *SessionController, uuid: [32]u8) void {
        if (self.panes.fetchRemove(uuid)) |entry| {
            if (entry.value.pane_id != 0) {
                _ = self.pane_ids.remove(entry.value.pane_id);
            }
            entry.value.deinit();
            self.allocator.destroy(entry.value);
        }
        if (self.zoomed_pane_uuid) |z| {
            if (std.mem.eql(u8, &z, &uuid)) self.zoomed_pane_uuid = null;
        }
    }

    pub fn findPane(self: *const SessionController, uuid: [32]u8) ?*PaneRuntime {
        return self.panes.get(uuid);
    }

    pub fn findPaneById(self: *const SessionController, pane_id: u16) ?*PaneRuntime {
        const uuid = self.pane_ids.get(pane_id) orelse return null;
        return self.panes.get(uuid);
    }

    pub fn focusedPane(self: *const SessionController) ?*PaneRuntime {
        const view = if (self.view) |*v| v else return null;
        const uuid = view.focused_pane_uuid orelse return null;
        return self.panes.get(uuid);
    }

    /// Resize a single pane independently (for native GUI windows, splits, or DPI changes)
    /// and transmit the 8-byte pod resize frame over the VT transport.
    pub fn resizePane(
        self: *SessionController,
        uuid: [32]u8,
        cols: u16,
        rows: u16,
        cell_px_w: u16,
        cell_px_h: u16,
    ) !bool {
        const pane = self.panes.get(uuid) orelse return error.PaneNotFound;
        const payload = try pane.resize(cols, rows, cell_px_w, cell_px_h);
        if (pane.pane_id == 0) return false;
        return self.sendVtFrame(pane.pane_id, @intFromEnum(pod_protocol.FrameType.resize), &payload);
    }

    /// Write raw keyboard/paste bytes to a specific pane.
    pub fn writePaneInput(self: *SessionController, uuid: [32]u8, data: []const u8) bool {
        if (data.len == 0) return true;
        const pane = self.panes.get(uuid) orelse return false;
        if (!pane.alive or pane.pane_id == 0) return false;
        return self.sendVtFrame(pane.pane_id, @intFromEnum(pod_protocol.FrameType.input), data);
    }

    /// Feed an incoming multiplexed VT frame into the matching `PaneRuntime`.
    pub fn feedVtFrame(self: *SessionController, frame: vt_events.VtFrameEvent, payload: []const u8) !bool {
        const pane = self.findPaneById(frame.pane_id) orelse return false;
        switch (frame.kind) {
            .output => {
                try pane.feedOutput(payload);
                const replies = pane.takePendingReplies();
                if (replies.len > 0) {
                    defer pane.vt.allocator.free(replies);
                    _ = self.sendVtFrame(pane.pane_id, @intFromEnum(pod_protocol.FrameType.input), replies);
                }
                return true;
            },
            .snapshot => {
                pane.appendSnapshotChunk(payload);
                return false;
            },
            .layers => return false,
            .backlog_end => {
                _ = pane.applyPendingSnapshot();
                return true;
            },
            .password_mode => {
                if (payload.len >= 1) pane.setPasswordMode(payload[0] != 0);
                return true;
            },
            .ignored => return false,
        }
    }

    /// Drain available non-blocking SES control-channel events and update local state.
    pub fn pollCtlEvents(self: *SessionController, max_frames: usize) !usize {
        const posix = std.posix;
        const fd = self.runtime.getCtlFd() orelse return 0;
        var count: usize = 0;
        while (count < max_frames) : (count += 1) {
            var pfd = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
            const ready = posix.poll(&pfd, 0) catch 0;
            if (ready == 0 or (pfd[0].revents & posix.POLL.IN) == 0) break;

            const ev = switch (try ctl_events.readCtlFrameHeader(fd)) {
                .would_block => break,
                .frame => |f| f,
            };
            const payload = if (ev.payload_len > 0 and ev.payload_len <= wire.MAX_PAYLOAD_LEN) blk: {
                const buf = try self.allocator.alloc(u8, ev.payload_len);
                errdefer self.allocator.free(buf);
                wire.readExact(fd, buf) catch {
                    self.allocator.free(buf);
                    return count;
                };
                break :blk buf;
            } else &[_]u8{};
            defer if (payload.len > 0) self.allocator.free(payload);

            switch (ev.kind) {
                .pane_exited => {
                    if (payload.len >= @sizeOf(wire.PaneUuid)) {
                        const pu = std.mem.bytesToValue(wire.PaneUuid, payload[0..@sizeOf(wire.PaneUuid)]);
                        if (self.panes.get(pu.uuid)) |pr| {
                            pr.alive = false;
                            pr.dirty = true;
                        }
                    }
                },
                .session_stolen => self.runtime.markSessionStolen(),
                .session_detached => self.runtime.requestExplicitDetachStop(),
                .session_state => {
                    if (payload.len > 0) {
                        if (self.runtime.applySessionStateJson(payload)) {
                            self.refreshViewFromRuntime() catch {};
                        }
                    }
                },
                .notify => {
                    if (payload.len >= @sizeOf(wire.Notify)) {
                        const n = std.mem.bytesToValue(wire.Notify, payload[0..@sizeOf(wire.Notify)]);
                        const start = @sizeOf(wire.Notify);
                        if (start + n.msg_len <= payload.len) {
                            self.popups.notify(payload[start .. start + n.msg_len]);
                        }
                    }
                },
                .cwd_changed => {
                    if (payload.len >= @sizeOf(wire.PaneCwd)) {
                        const pc = std.mem.bytesToValue(wire.PaneCwd, payload[0..@sizeOf(wire.PaneCwd)]);
                        const start = @sizeOf(wire.PaneCwd);
                        if (start + pc.cwd_len <= payload.len) {
                            if (self.panes.get(pc.uuid)) |pr| {
                                const duped = self.allocator.dupe(u8, payload[start .. start + pc.cwd_len]) catch null;
                                if (duped) |d| {
                                    if (pr.cwd) |old| self.allocator.free(old);
                                    pr.cwd = d;
                                    pr.dirty = true;
                                }
                            }
                        }
                    }
                },
                else => {},
            }
        }
        return count;
    }

    pub const IoPollResult = struct {
        vt_frames: usize = 0,
        ctl_frames: usize = 0,
    };

    /// Poll both CTL and VT descriptors up to `timeout_ms` and drain ready frames.
    pub fn pollIo(self: *SessionController, timeout_ms: i32) !IoPollResult {
        const posix = std.posix;
        var pfds: [2]posix.pollfd = undefined;
        var nfds: usize = 0;
        const ctl_fd = self.runtime.getCtlFd();
        const vt_fd = self.runtime.currentVtFd();
        if (ctl_fd) |fd| {
            pfds[nfds] = .{ .fd = fd, .events = posix.POLL.IN, .revents = 0 };
            nfds += 1;
        }
        if (vt_fd) |fd| {
            pfds[nfds] = .{ .fd = fd, .events = posix.POLL.IN, .revents = 0 };
            nfds += 1;
        }
        if (nfds == 0) return .{};
        _ = posix.poll(pfds[0..nfds], timeout_ms) catch 0;
        var res: IoPollResult = .{};
        res.ctl_frames = self.pollCtlEvents(64) catch 0;
        res.vt_frames = self.pollVtFrames(256) catch 0;
        return res;
    }

    /// Drain available non-blocking VT frames from `runtime.currentVtFd()`.
    pub fn pollVtFrames(self: *SessionController, max_frames: usize) !usize {
        const posix = std.posix;
        const fd = self.runtime.currentVtFd() orelse return 0;
        if (core.compat.fcntl(fd, posix.F.GETFL, 0)) |fl| {
            const nb: usize = @as(u32, @bitCast(posix.O{ .NONBLOCK = true }));
            if ((fl & nb) == 0) {
                _ = core.compat.fcntl(fd, posix.F.SETFL, fl | nb) catch {};
            }
        } else |_| {}
        const buf = self.vt_buf orelse blk: {
            const b = try self.allocator.alloc(u8, 65536);
            self.vt_buf = b;
            break :blk b;
        };
        var count: usize = 0;
        const Ctx = struct {
            ctrl: *SessionController,
            processed: *usize,
        };
        var ctx: Ctx = .{ .ctrl = self, .processed = &count };
        try self.vt_reader.drain(
            fd,
            buf,
            max_frames,
            &ctx,
            struct {
                fn onFrame(c: *Ctx, frame: vt_events.VtFrameEvent, payload: []const u8) bool {
                    _ = c.ctrl.feedVtFrame(frame, payload) catch {};
                    c.processed.* += 1;
                    return true;
                }
            }.onFrame,
            struct {
                fn onOversized(_: *Ctx, _: vt_events.VtFrameEvent) bool {
                    return true;
                }
            }.onOversized,
        );
        return count;
    }

    pub fn dispatchAction(
        self: *SessionController,
        request: actions.ActionRequest,
        context: actions.ViewActionContext,
    ) !actions.ViewActionOutcome {
        switch (request) {
            .mux_detach => {
                self.runtime.requestExplicitDetachStop();
                return .{ .result = .applied };
            },
            .mux_quit => {
                self.runtime.requestExplicitDetachStop();
                return .{ .result = .applied };
            },
            .host_surface => |surf| {
                if (surf == .pane_zoom) {
                    const view = if (self.view) |*v| v else return .{ .result = .ignored };
                    const cur = view.focused_pane_uuid orelse return .{ .result = .ignored };
                    if (self.zoomed_pane_uuid) |z| {
                        self.zoomed_pane_uuid = if (std.mem.eql(u8, &z, &cur)) null else cur;
                    } else {
                        self.zoomed_pane_uuid = cur;
                    }
                    return .{ .result = .applied };
                }
                return .{ .result = .unsupported };
            },
            else => {},
        }

        const view = if (self.view) |*v| v else return .{ .result = .ignored };
        var ctx = context;
        ctx.tab_wrap = self.tab_wrap;
        return actions.applyViewActionWithContext(view, request, ctx);
    }

    pub fn handlePopupKey(self: *SessionController, key: pop.PopupKey) ?pop.InputResult {
        return self.popups.handleKey(key);
    }

    pub fn tick(self: *SessionController) !TickResult {
        var res: TickResult = .{};
        if (self.view) |*view| {
            const ev = ses_events.applyPendingRuntimeEvents(view, self.runtime);
            res.view_changed = ev.changed();
            if (res.view_changed) try self.syncPanesFromView();
        }
        _ = self.popups.update();
        res.dirty_panes = self.countDirtyPanes();
        res.stop = self.takeStopRequest();
        return res;
    }

    pub fn takeStopRequest(self: *SessionController) ?events.StopRequest {
        const reason = self.runtime.takeStopReason() orelse return null;
        return events.stopRequestFromRuntime(reason);
    }

    pub fn countDirtyPanes(self: *const SessionController) usize {
        var n: usize = 0;
        var it = self.panes.valueIterator();
        while (it.next()) |pane_ptr| {
            if (pane_ptr.*.dirty) n += 1;
        }
        return n;
    }

    /// Return UUIDs of all panes marked dirty since the last render.
    pub fn dirtyPanesAlloc(self: *const SessionController, allocator: std.mem.Allocator) ![][32]u8 {
        var out: std.ArrayList([32]u8) = .empty;
        errdefer out.deinit(allocator);
        var it = self.panes.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.*.dirty) try out.append(allocator, entry.key_ptr.*);
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn clearDirtyFlags(self: *SessionController) void {
        var it = self.panes.valueIterator();
        while (it.next()) |pane_ptr| pane_ptr.*.markClean();
    }

    /// Build a pure-data chrome snapshot for native GUI or TUI rendering.
    pub fn snapshotChrome(self: *const SessionController, allocator: std.mem.Allocator) !ChromeSnapshot {
        var tabs_list: std.ArrayList(TabSummary) = .empty;
        errdefer tabs_list.deinit(allocator);
        var floats_list: std.ArrayList(FloatWindowSummary) = .empty;
        errdefer floats_list.deinit(allocator);

        var active_tab: usize = 0;
        var focused_uuid: ?[32]u8 = null;
        var active_layout: ?*const core.session_model.SessionLayoutNode = null;
        var session_name: []const u8 = self.runtime.sessionName();

        if (self.view) |*view| {
            session_name = view.session_name;
            active_tab = view.active_tab;
            focused_uuid = view.focused_pane_uuid;
            if (view.active_tab < view.tabs.items.len) {
                active_layout = view.tabs.items[view.active_tab].root;
            }

            for (view.tabs.items, 0..) |tab, t_idx| {
                var pcount: usize = 0;
                var has_attn = false;
                for (view.panes.items) |pv| {
                    if (pv.parent_tab == t_idx) {
                        pcount += 1;
                        if (self.panes.get(pv.uuid)) |pr| {
                            const is_foc = focused_uuid != null and std.mem.eql(u8, &focused_uuid.?, &pv.uuid);
                            if (pr.status_state.needsAttentionNow(is_foc)) has_attn = true;
                        }
                    }
                }
                try tabs_list.append(allocator, .{
                    .idx = t_idx,
                    .uuid = tab.uuid,
                    .name = tab.name,
                    .active = t_idx == view.active_tab,
                    .has_attention = has_attn,
                    .pane_count = pcount,
                });
            }

            for (view.floats.items) |fl| {
                const is_foc = focused_uuid != null and std.mem.eql(u8, &focused_uuid.?, &fl.pane_uuid);
                const pr = self.panes.get(fl.pane_uuid);
                const status = if (pr) |p| p.status_state.status else .idle;
                const attn = if (pr) |p| p.status_state.needsAttentionNow(is_foc) else false;
                const pwd = if (pr) |p| p.isPasswordMode() else false;
                const vis = if (fl.parent_tab) |pt|
                    (fl.visible and pt == view.active_tab)
                else
                    (view.active_tab < 64 and (fl.tab_visible & (@as(u64, 1) << @intCast(view.active_tab))) != 0);
                try floats_list.append(allocator, .{
                    .uuid = fl.pane_uuid,
                    .parent_tab = fl.parent_tab,
                    .parent_float = fl.parent_float,
                    .family_index = fl.family_index,
                    .float_key = fl.float_key,
                    .visible = vis,
                    .focused = is_foc,
                    .width_pct = fl.width_pct,
                    .height_pct = fl.height_pct,
                    .pos_x_pct = fl.pos_x_pct,
                    .pos_y_pct = fl.pos_y_pct,
                    .pad_x = fl.pad_x,
                    .pad_y = fl.pad_y,
                    .status = status,
                    .attention = attn,
                    .password_mode = pwd,
                });
            }
        }

        const popup_snap: PopupSnapshot = if (self.popups.active) |active| switch (active) {
            .confirm => |c| .{ .confirm = .{
                .message = c.message,
                .subtitle = c.subtitle,
                .selected = c.selected,
            } },
            .picker => |p| .{ .picker = .{
                .title = p.title,
                .items = p.items,
                .selected = p.selected,
            } },
            .input => |inp| .{ .input = .{
                .message = inp.message,
                .subtitle = inp.subtitle,
                .placeholder = inp.placeholder,
                .text = inp.buf[0..inp.len],
                .cursor = inp.cursor,
            } },
        } else .none;

        const notif: ?[]const u8 = if (self.popups.notifications.current) |n| n.message else null;

        return .{
            .allocator = allocator,
            .session_name = session_name,
            .active_tab = active_tab,
            .focused_pane_uuid = focused_uuid,
            .zoomed_pane_uuid = self.zoomed_pane_uuid,
            .tabs = try tabs_list.toOwnedSlice(allocator),
            .active_layout = active_layout,
            .floats = try floats_list.toOwnedSlice(allocator),
            .popup = popup_snap,
            .notification = notif,
        };
    }

    pub fn flushVtWriteQueue(self: *SessionController) bool {
        const fd = self.runtime.currentVtFd() orelse return false;
        if (self.vt_write_queue.queuedBytes() == 0) return true;
        self.vt_write_queue.flushToFd(fd) catch return false;
        return true;
    }

    pub fn reconnectVtChannel(self: *SessionController) bool {
        if (!self.runtime.reconnectVtOnly()) return false;
        self.vt_reader.reset();
        self.vt_write_queue.rebuildForReconnect(self.allocator);
        _ = self.flushVtWriteQueue();
        self.runtime.requestBacklogReplay() catch {};
        return true;
    }

    fn sendVtFrame(self: *SessionController, pane_id: u16, frame_type: u8, payload: []const u8) bool {
        if (self.transport_sink.send_vt_fn) |send_fn| {
            return send_fn(self.transport_sink.ctx, pane_id, frame_type, payload);
        }
        const fd = self.runtime.currentVtFd() orelse return false;
        const ok = self.vt_write_queue.enqueueFrame(
            self.allocator,
            pane_id,
            frame_type,
            payload,
            MAX_PENDING_VT_BYTES,
        ) catch return false;
        if (!ok) return false;
        self.vt_write_queue.flushToFd(fd) catch return false;
        return true;
    }
};

test "SessionController headless GUI host: independent per-pane resize, VT frames, actions, and chrome snapshot" {
    const alloc = std.testing.allocator;
    const p1 = "11111111111111111111111111111111".*;
    const p2 = "22222222222222222222222222222222".*;
    const fl = "33333333333333333333333333333333".*;

    const snap_json =
        \\{
        \\  "uuid": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        \\  "session_name": "gui-demo",
        \\  "active_tab": 0,
        \\  "focused_pane_uuid": "11111111111111111111111111111111",
        \\  "tabs": [
        \\    {
        \\      "uuid": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
        \\      "name": "code",
        \\      "focused_pane_uuid": "11111111111111111111111111111111",
        \\      "layout": {
        \\        "type": "split", "dir": "v", "ratio": 0.6,
        \\        "first": {"type": "pane", "uuid": "11111111111111111111111111111111"},
        \\        "second": {"type": "pane", "uuid": "22222222222222222222222222222222"}
        \\      }
        \\    },
        \\    {
        \\      "uuid": "cccccccccccccccccccccccccccccccc",
        \\      "name": "logs",
        \\      "focused_pane_uuid": null,
        \\      "layout": null
        \\    }
        \\  ],
        \\  "panes": [
        \\    {"uuid": "11111111111111111111111111111111", "kind": "split", "parent_tab": 0},
        \\    {"uuid": "22222222222222222222222222222222", "kind": "split", "parent_tab": 0},
        \\    {"uuid": "33333333333333333333333333333333", "kind": "float", "parent_tab": 0, "float_key": 103}
        \\  ],
        \\  "floats": [
        \\    {"pane_uuid": "33333333333333333333333333333333", "parent_tab": 0, "visible": true, "float_key": 103, "width_pct": 70, "height_pct": 55}
        \\  ]
        \\}
    ;

    var ctrl = try SessionController.create(
        alloc,
        @splat('a'),
        "gui-demo",
        .desktop,
        .{ .local_ipc = .{ .autostart_ses = false } },
    );
    defer ctrl.deinit();

    const Recorded = struct {
        pane_id: u16,
        frame_type: u8,
        payload: []u8,
    };
    const MockSink = struct {
        alloc: std.mem.Allocator,
        frames: std.ArrayList(Recorded) = .empty,

        fn deinit(self: *@This()) void {
            for (self.frames.items) |f| self.alloc.free(f.payload);
            self.frames.deinit(self.alloc);
        }

        fn send(raw: ?*anyopaque, pane_id: u16, frame_type: u8, payload: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(raw orelse return false));
            const copy = self.alloc.dupe(u8, payload) catch return false;
            self.frames.append(self.alloc, .{
                .pane_id = pane_id,
                .frame_type = frame_type,
                .payload = copy,
            }) catch {
                self.alloc.free(copy);
                return false;
            };
            return true;
        }
    };
    var mock: MockSink = .{ .alloc = alloc };
    defer mock.deinit();
    ctrl.setTransportSink(.{ .ctx = &mock, .send_vt_fn = MockSink.send });

    try ctrl.loadSessionViewJson(snap_json);
    _ = try ctrl.registerPane(p1, 1, 80, 24);
    _ = try ctrl.registerPane(p2, 2, 80, 24);
    _ = try ctrl.registerPane(fl, 3, 80, 24);

    // GUI resizes each pane independently with different window/font cell pixel sizes.
    try std.testing.expect(try ctrl.resizePane(p1, 120, 40, 10, 20));
    try std.testing.expect(try ctrl.resizePane(p2, 60, 40, 10, 20));
    try std.testing.expect(try ctrl.resizePane(fl, 90, 28, 12, 24));
    try std.testing.expectEqual(@as(usize, 3), mock.frames.items.len);
    try std.testing.expectEqual(@as(u16, 90), std.mem.readInt(u16, mock.frames.items[2].payload[0..2], .big));
    try std.testing.expectEqual(@as(u16, 12), std.mem.readInt(u16, mock.frames.items[2].payload[4..6], .big));
    try std.testing.expectEqual(@as(u16, 24), std.mem.readInt(u16, mock.frames.items[2].payload[6..8], .big));

    ctrl.clearDirtyFlags();
    try std.testing.expectEqual(@as(usize, 0), ctrl.countDirtyPanes());

    // Feed VT output + OSC 44400 blocked status into floating window pane.
    _ = try ctrl.feedVtFrame(.{
        .pane_id = 3,
        .raw_frame_type = @intFromEnum(pod_protocol.FrameType.output),
        .kind = .output,
        .payload_len = 0,
    }, "\x1b]44400;blocked;needs input\x07GUI float ready\r\n");

    const dirty = try ctrl.dirtyPanesAlloc(alloc);
    defer alloc.free(dirty);
    try std.testing.expectEqual(@as(usize, 1), dirty.len);
    try std.testing.expectEqualSlices(u8, &fl, &dirty[0]);

    // Pure-data popup and chrome snapshot projection.
    try ctrl.popups.showConfirm("Deploy?", .{});
    var chrome = try ctrl.snapshotChrome(alloc);
    defer chrome.deinit();
    try std.testing.expectEqualStrings("gui-demo", chrome.session_name);
    try std.testing.expectEqual(@as(usize, 2), chrome.tabs.len);
    try std.testing.expect(chrome.tabs[0].active);
    try std.testing.expect(chrome.tabs[0].has_attention);
    try std.testing.expectEqual(@as(usize, 1), chrome.floats.len);
    try std.testing.expectEqual(@as(u8, 70), chrome.floats[0].width_pct);
    try std.testing.expect(chrome.floats[0].attention);
    try std.testing.expect(chrome.popup == .confirm);

    // Dismiss popup via neutral PopupKey.
    _ = ctrl.handlePopupKey(.enter);
    try std.testing.expect(!ctrl.popups.isBlocked());

    // Rolling tab switch + pane zoom + detach actions.
    try std.testing.expectEqual(actions.ActionApplyResult.applied, (try ctrl.dispatchAction(.tab_next, .{})).result);
    try std.testing.expectEqual(@as(usize, 1), ctrl.view.?.active_tab);
    try std.testing.expectEqual(actions.ActionApplyResult.applied, (try ctrl.dispatchAction(.tab_next, .{})).result);
    try std.testing.expectEqual(@as(usize, 0), ctrl.view.?.active_tab);

    try std.testing.expectEqual(actions.ActionApplyResult.applied, (try ctrl.dispatchAction(.{ .host_surface = .pane_zoom }, .{})).result);
    try std.testing.expectEqualSlices(u8, &p1, &ctrl.zoomed_pane_uuid.?);

    try std.testing.expect(ctrl.writePaneInput(fl, "yes\r"));
    try std.testing.expectEqual(@as(usize, 4), mock.frames.items.len);
    try std.testing.expectEqualStrings("yes\r", mock.frames.items[3].payload);
}
