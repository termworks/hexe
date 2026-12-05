const std = @import("std");
const core = @import("core");
const frontend_core = @import("frontend_core");
const ghostty = @import("ghostty-vt");

pub const SessionController = frontend_core.SessionController;
pub const PaneRuntime = frontend_core.PaneRuntime;

pub const GuiHost = struct {
    pub fn capabilities() frontend_core.HostCapabilities {
        return .{
            .cell_render = true,
            .pixel_render = true,
            .mouse = true,
            .clipboard = true,
            .reconnect = true,
            .remote_transport = true,
        };
    }

    /// Serialize `ChromeSnapshot` and per-pane sizing/status into a single JSON line.
    pub fn chromeJsonAlloc(allocator: std.mem.Allocator, ctrl: *const SessionController) ![]u8 {
        var snap = try ctrl.snapshotChrome(allocator);
        defer snap.deinit();

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);

        try out.appendSlice(allocator, "{\"session_name\":");
        try core.prompt_marks.appendJsonString(allocator, &out, snap.session_name);
        var buf: [64]u8 = undefined;
        try out.appendSlice(allocator, try std.fmt.bufPrint(&buf, ",\"active_tab\":{d}", .{snap.active_tab}));

        try out.appendSlice(allocator, ",\"focused_pane_uuid\":");
        if (snap.focused_pane_uuid) |u| {
            try core.prompt_marks.appendJsonString(allocator, &out, &u);
        } else {
            try out.appendSlice(allocator, "null");
        }

        try out.appendSlice(allocator, ",\"zoomed_pane_uuid\":");
        if (snap.zoomed_pane_uuid) |u| {
            try core.prompt_marks.appendJsonString(allocator, &out, &u);
        } else {
            try out.appendSlice(allocator, "null");
        }

        try out.appendSlice(allocator, ",\"tabs\":[");
        for (snap.tabs, 0..) |t, i| {
            if (i > 0) try out.append(allocator, ',');
            try out.appendSlice(allocator, "{\"idx\":");
            try out.appendSlice(allocator, try std.fmt.bufPrint(&buf, "{d}", .{t.idx}));
            try out.appendSlice(allocator, ",\"uuid\":\"");
            try out.appendSlice(allocator, &t.uuid);
            try out.appendSlice(allocator, "\",\"name\":");
            try core.prompt_marks.appendJsonString(allocator, &out, t.name);
            try out.appendSlice(allocator, try std.fmt.bufPrint(&buf, ",\"active\":{s},\"has_attention\":{s},\"pane_count\":{d}}}", .{
                if (t.active) "true" else "false",
                if (t.has_attention) "true" else "false",
                t.pane_count,
            }));
        }
        try out.appendSlice(allocator, "],\"floats\":[");
        for (snap.floats, 0..) |fl, i| {
            if (i > 0) try out.append(allocator, ',');
            try out.appendSlice(allocator, "{\"uuid\":\"");
            try out.appendSlice(allocator, &fl.uuid);
            try out.appendSlice(allocator, try std.fmt.bufPrint(&buf, "\",\"visible\":{s},\"focused\":{s},\"width_pct\":{d},\"height_pct\":{d}}}", .{
                if (fl.visible) "true" else "false",
                if (fl.focused) "true" else "false",
                fl.width_pct,
                fl.height_pct,
            }));
        }

        try out.appendSlice(allocator, "],\"panes\":[");
        var p_idx: usize = 0;
        var it = ctrl.panes.iterator();
        while (it.next()) |entry| {
            const pr = entry.value_ptr.*;
            if (p_idx > 0) try out.append(allocator, ',');
            p_idx += 1;
            try out.appendSlice(allocator, "{\"uuid\":\"");
            try out.appendSlice(allocator, &pr.uuid);
            try out.appendSlice(allocator, try std.fmt.bufPrint(
                &buf,
                "\",\"pane_id\":{d},\"cols\":{d},\"rows\":{d},\"cell_px_w\":{d},\"cell_px_h\":{d}",
                .{ pr.pane_id, pr.cols, pr.rows, pr.cell_px_w, pr.cell_px_h },
            ));
            try out.appendSlice(allocator, try std.fmt.bufPrint(&buf, ",\"alive\":{s},\"dirty\":{s},\"status\":\"{s}\"}}", .{
                if (pr.alive) "true" else "false",
                if (pr.dirty) "true" else "false",
                pr.status_state.status.toString(),
            }));
        }
        try out.appendSlice(allocator, "]}\n");
        return out.toOwnedSlice(allocator);
    }

    /// Extract visible rows directly from `ghostty.RenderState` as a JSON line.
    pub fn renderPaneJsonAlloc(allocator: std.mem.Allocator, pane: *PaneRuntime) ![]u8 {
        const rs = try pane.updateRenderState();
        const meta = pane.meta();
        const row_slice = rs.row_data.slice();
        const row_cells = row_slice.items(.cells);
        const avail_rows = @min(@as(usize, rs.rows), row_slice.len);

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        var buf: [160]u8 = undefined;

        try out.appendSlice(allocator, "{\"uuid\":\"");
        try out.appendSlice(allocator, &pane.uuid);
        try out.appendSlice(allocator, try std.fmt.bufPrint(
            &buf,
            "\",\"cols\":{d},\"rows\":{d},\"cell_px_w\":{d},\"cell_px_h\":{d},\"cursor_x\":{d},\"cursor_y\":{d},\"dirty\":{s}",
            .{ rs.cols, rs.rows, pane.cell_px_w, pane.cell_px_h, meta.cursor_x, meta.cursor_y, if (pane.dirty) "true" else "false" },
        ));
        try out.appendSlice(allocator, ",\"pwd\":");
        if (pane.cwd orelse pane.vt.getPwd()) |pwd| {
            try core.prompt_marks.appendJsonString(allocator, &out, pwd);
        } else {
            try out.appendSlice(allocator, "null");
        }
        try out.appendSlice(allocator, ",\"lines\":[");

        var line_buf: std.ArrayList(u8) = .empty;
        defer line_buf.deinit(allocator);

        for (0..avail_rows) |yi| {
            if (yi > 0) try out.append(allocator, ',');
            line_buf.clearRetainingCapacity();
            const cells_slice = row_cells[yi].slice();
            const raw_cells = cells_slice.items(.raw);
            const cols = @min(@as(usize, rs.cols), raw_cells.len);
            for (0..cols) |xi| {
                const raw = raw_cells[xi];
                if (raw.wide == .spacer_tail) continue;
                const cp = raw.codepoint();
                if (cp == 0) {
                    try line_buf.append(allocator, ' ');
                } else {
                    var utf8: [4]u8 = undefined;
                    const len = std.unicode.utf8Encode(cp, &utf8) catch 0;
                    if (len > 0) {
                        try line_buf.appendSlice(allocator, utf8[0..len]);
                    } else {
                        try line_buf.append(allocator, ' ');
                    }
                }
            }
            const trimmed = std.mem.trimEnd(u8, line_buf.items, " ");
            try core.prompt_marks.appendJsonString(allocator, &out, trimmed);
        }

        try out.appendSlice(allocator, "]}\n");
        pane.markClean();
        return out.toOwnedSlice(allocator);
    }
};

pub const ServeOptions = struct {
    session_name: []const u8 = "gui",
    attach_target: []const u8 = "",
    connect_options: core.FrontendConnectOptions = .{},
    cols: u16 = 80,
    rows: u16 = 24,
    cell_px_w: u16 = 9,
    cell_px_h: u16 = 18,
};

pub fn runServe(allocator: std.mem.Allocator, opts: ServeOptions) !void {
    const transport = core.FrontendTransportHelpers.resolveTransport(opts.connect_options);
    var ctrl = try SessionController.create(
        allocator,
        core.ipc.generateUuid(),
        if (opts.session_name.len > 0) opts.session_name else "gui",
        .desktop,
        transport,
    );
    defer ctrl.deinit();

    var startup = try ctrl.attach();
    defer startup.deinit(allocator);

    if (opts.attach_target.len > 0) {
        const ok = try ctrl.reattachSession(opts.attach_target);
        if (!ok) return error.SessionNotFound;
    } else {
        _ = try ctrl.openPane("main", null, null, opts.cols, opts.rows, opts.cell_px_w, opts.cell_px_h);
    }

    var api_srv_opt: ?frontend_core.ControllerApiServer = frontend_core.ControllerApiServer.init(
        allocator,
        ctrl.runtime.sessionName(),
    ) catch null;
    defer if (api_srv_opt) |*srv| srv.deinit();

    const ready_json = try GuiHost.chromeJsonAlloc(allocator, &ctrl);
    defer allocator.free(ready_json);
    try core.compat.stdoutWriteAll(ready_json);

    var line_buf: std.ArrayList(u8) = .empty;
    defer line_buf.deinit(allocator);
    while (true) {
        const raw_line = readStdinLineWhileServing(allocator, &line_buf, &ctrl, if (api_srv_opt) |*s| s else null) orelse break;
        const line = std.mem.trim(u8, raw_line, " \t\r\n");
        if (line.len == 0) continue;

        var it = std.mem.tokenizeScalar(u8, line, ' ');
        const cmd = it.next() orelse continue;

        if (std.mem.eql(u8, cmd, "exit")) {
            ctrl.runtime.shutdown(false) catch {};
            try core.compat.stdoutWriteAll("{\"ok\":true,\"exited\":true}\n");
            break;
        }
        if (std.mem.eql(u8, cmd, "detach")) {
            ctrl.runtime.detachCurrentSession() catch {};
            try core.compat.stdoutWriteAll("{\"ok\":true,\"detached\":true}\n");
            break;
        }
        if (std.mem.eql(u8, cmd, "chrome")) {
            _ = ctrl.tick() catch {};
            const j = try GuiHost.chromeJsonAlloc(allocator, &ctrl);
            defer allocator.free(j);
            try core.compat.stdoutWriteAll(j);
            continue;
        }
        if (std.mem.eql(u8, cmd, "poll")) {
            const ms_str = it.next() orelse "50";
            const ms = std.fmt.parseInt(i32, ms_str, 10) catch 50;
            const io_res = try ctrl.pollIo(ms);
            const tick_res = try ctrl.tick();
            var buf: [128]u8 = undefined;
            const msg = try std.fmt.bufPrint(&buf, "{{\"vt_frames\":{d},\"ctl_frames\":{d},\"dirty_panes\":{d}}}\n", .{
                io_res.vt_frames, io_res.ctl_frames, tick_res.dirty_panes,
            });
            try core.compat.stdoutWriteAll(msg);
            continue;
        }
        if (std.mem.eql(u8, cmd, "open")) {
            const cols = if (it.next()) |s| (std.fmt.parseInt(u16, s, 10) catch opts.cols) else opts.cols;
            const rows = if (it.next()) |s| (std.fmt.parseInt(u16, s, 10) catch opts.rows) else opts.rows;
            const tname = it.next() orelse "tab";
            const pr = try ctrl.openPane(tname, null, null, cols, rows, opts.cell_px_w, opts.cell_px_h);
            var buf: [128]u8 = undefined;
            const msg = try std.fmt.bufPrint(&buf, "{{\"ok\":true,\"uuid\":\"{s}\",\"pane_id\":{d}}}\n", .{
                &pr.uuid, pr.pane_id,
            });
            try core.compat.stdoutWriteAll(msg);
            continue;
        }
        if (std.mem.eql(u8, cmd, "split")) {
            const u_str = it.next() orelse "";
            const uuid = parseUuid32(u_str) orelse {
                try core.compat.stdoutWriteAll("{\"ok\":false,\"error\":\"bad_uuid\"}\n");
                continue;
            };
            const dir_str = it.next() orelse "v";
            const dir: core.session_model.SessionSplitDir = if (std.mem.eql(u8, dir_str, "h")) .horizontal else .vertical;
            const cols = if (it.next()) |s| (std.fmt.parseInt(u16, s, 10) catch opts.cols) else opts.cols;
            const rows = if (it.next()) |s| (std.fmt.parseInt(u16, s, 10) catch opts.rows) else opts.rows;
            const pr = try ctrl.splitPane(uuid, dir, null, null, cols, rows, opts.cell_px_w, opts.cell_px_h);
            var buf: [128]u8 = undefined;
            const msg = try std.fmt.bufPrint(&buf, "{{\"ok\":true,\"uuid\":\"{s}\",\"pane_id\":{d}}}\n", .{
                &pr.uuid, pr.pane_id,
            });
            try core.compat.stdoutWriteAll(msg);
            continue;
        }
        if (std.mem.eql(u8, cmd, "float")) {
            const cols = if (it.next()) |s| (std.fmt.parseInt(u16, s, 10) catch 70) else 70;
            const rows = if (it.next()) |s| (std.fmt.parseInt(u16, s, 10) catch 20) else 20;
            const wpct = if (it.next()) |s| (std.fmt.parseInt(u8, s, 10) catch 70) else 70;
            const hpct = if (it.next()) |s| (std.fmt.parseInt(u8, s, 10) catch 60) else 60;
            const pr = try ctrl.openFloat(null, 0, wpct, hpct, 50, 50, null, null, cols, rows, opts.cell_px_w, opts.cell_px_h);
            var buf: [128]u8 = undefined;
            const msg = try std.fmt.bufPrint(&buf, "{{\"ok\":true,\"uuid\":\"{s}\",\"pane_id\":{d}}}\n", .{
                &pr.uuid, pr.pane_id,
            });
            try core.compat.stdoutWriteAll(msg);
            continue;
        }
        if (std.mem.eql(u8, cmd, "rename")) {
            const idx_str = it.next() orelse "0";
            const idx = std.fmt.parseInt(usize, idx_str, 10) catch 0;
            const new_name = std.mem.trimStart(u8, it.rest(), " ");
            ctrl.renameTab(idx, new_name) catch {
                try core.compat.stdoutWriteAll("{\"ok\":false,\"error\":\"rename_failed\"}\n");
                continue;
            };
            try core.compat.stdoutWriteAll("{\"ok\":true}\n");
            continue;
        }
        if (std.mem.eql(u8, cmd, "resize")) {
            const u_str = it.next() orelse "";
            const uuid = parseUuid32(u_str) orelse {
                try core.compat.stdoutWriteAll("{\"ok\":false,\"error\":\"bad_uuid\"}\n");
                continue;
            };
            const cols = std.fmt.parseInt(u16, it.next() orelse "80", 10) catch 80;
            const rows = std.fmt.parseInt(u16, it.next() orelse "24", 10) catch 24;
            const px_w = std.fmt.parseInt(u16, it.next() orelse "9", 10) catch 9;
            const px_h = std.fmt.parseInt(u16, it.next() orelse "18", 10) catch 18;
            const sent = ctrl.resizePane(uuid, cols, rows, px_w, px_h) catch false;
            var buf: [96]u8 = undefined;
            const msg = try std.fmt.bufPrint(&buf, "{{\"ok\":{s},\"cols\":{d},\"rows\":{d},\"cell_px_w\":{d},\"cell_px_h\":{d}}}\n", .{
                if (sent) "true" else "false", cols, rows, px_w, px_h,
            });
            try core.compat.stdoutWriteAll(msg);
            continue;
        }
        if (std.mem.eql(u8, cmd, "input")) {
            const u_str = it.next() orelse "";
            const uuid = parseUuid32(u_str) orelse {
                try core.compat.stdoutWriteAll("{\"ok\":false,\"error\":\"bad_uuid\"}\n");
                continue;
            };
            const rest = std.mem.trimStart(u8, it.rest(), " ");
            var payload = try allocator.alloc(u8, rest.len + 1);
            defer allocator.free(payload);
            @memcpy(payload[0..rest.len], rest);
            payload[rest.len] = '\r';
            const ok = ctrl.writePaneInput(uuid, payload);
            try core.compat.stdoutWriteAll(if (ok) "{\"ok\":true}\n" else "{\"ok\":false}\n");
            continue;
        }
        if (std.mem.eql(u8, cmd, "render")) {
            const u_str = it.next() orelse "";
            const uuid = parseUuid32(u_str) orelse {
                try core.compat.stdoutWriteAll("{\"ok\":false,\"error\":\"bad_uuid\"}\n");
                continue;
            };
            const pr = ctrl.findPane(uuid) orelse {
                try core.compat.stdoutWriteAll("{\"ok\":false,\"error\":\"pane_not_found\"}\n");
                continue;
            };
            const j = try GuiHost.renderPaneJsonAlloc(allocator, pr);
            defer allocator.free(j);
            try core.compat.stdoutWriteAll(j);
            continue;
        }
        if (std.mem.eql(u8, cmd, "action")) {
            const act = it.next() orelse "";
            const req: ?frontend_core.ActionRequest = if (std.mem.eql(u8, act, "tab_next"))
                .tab_next
            else if (std.mem.eql(u8, act, "tab_prev"))
                .tab_prev
            else if (std.mem.eql(u8, act, "tab_move_left"))
                .tab_move_left
            else if (std.mem.eql(u8, act, "tab_move_right"))
                .tab_move_right
            else if (std.mem.eql(u8, act, "pane_zoom"))
                .{ .host_surface = .pane_zoom }
            else if (std.mem.eql(u8, act, "detach"))
                .mux_detach
            else
                null;
            if (req) |r| {
                const outcome = try ctrl.dispatchAction(r, .{});
                var buf: [64]u8 = undefined;
                const msg = try std.fmt.bufPrint(&buf, "{{\"result\":\"{s}\"}}\n", .{@tagName(outcome.result)});
                try core.compat.stdoutWriteAll(msg);
            } else {
                try core.compat.stdoutWriteAll("{\"ok\":false,\"error\":\"unknown_action\"}\n");
            }
            continue;
        }

        try core.compat.stdoutWriteAll("{\"ok\":false,\"error\":\"unknown_command\"}\n");
    }
}

fn readStdinLineWhileServing(
    allocator: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    ctrl: *SessionController,
    api_srv: ?*frontend_core.ControllerApiServer,
) ?[]const u8 {
    const posix = std.posix;
    buf.clearRetainingCapacity();
    var ch: [1]u8 = undefined;
    while (true) {
        var pfds: [16]posix.pollfd = undefined;
        var nfds: usize = 0;
        pfds[nfds] = .{ .fd = posix.STDIN_FILENO, .events = posix.POLL.IN, .revents = 0 };
        nfds += 1;
        if (ctrl.runtime.getCtlFd()) |fd| {
            pfds[nfds] = .{ .fd = fd, .events = posix.POLL.IN, .revents = 0 };
            nfds += 1;
        }
        if (ctrl.runtime.currentVtFd()) |fd| {
            pfds[nfds] = .{ .fd = fd, .events = posix.POLL.IN, .revents = 0 };
            nfds += 1;
        }
        if (api_srv) |srv| {
            nfds += srv.collectPollFds(pfds[nfds..]);
        }

        _ = posix.poll(pfds[0..nfds], 100) catch 0;

        _ = ctrl.pollCtlEvents(32) catch 0;
        _ = ctrl.pollVtFrames(128) catch 0;
        _ = ctrl.flushVtWriteQueue();
        if (api_srv) |srv| srv.tick(ctrl);

        if ((pfds[0].revents & (posix.POLL.IN | posix.POLL.HUP | posix.POLL.ERR)) != 0) {
            const n = posix.read(posix.STDIN_FILENO, &ch) catch return null;
            if (n == 0) {
                return if (buf.items.len > 0) buf.items else null;
            }
            if (ch[0] == '\n') return buf.items;
            buf.append(allocator, ch[0]) catch return null;
            if (buf.items.len >= 64 * 1024) return buf.items;
        }
    }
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

test "GuiHost serializes chrome and ghostty RenderState with zero vaxis dependency" {
    const alloc = std.testing.allocator;
    const p1 = "11111111111111111111111111111111".*;
    var ctrl = try SessionController.create(
        alloc,
        @splat('a'),
        "gui-test",
        .desktop,
        .{ .local_ipc = .{ .autostart_ses = false } },
    );
    defer ctrl.deinit();

    const pr = try ctrl.registerPane(p1, 1, 40, 6);
    _ = try pr.resize(40, 6, 10, 20);
    try pr.feedOutput("\x1b]7;file://host/srv/app\x07hello native gui\r\n");

    const rendered = try GuiHost.renderPaneJsonAlloc(alloc, pr);
    defer alloc.free(rendered);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "hello native gui") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "\"/srv/app\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "\"cell_px_w\":10") != null);

    const chrome = try GuiHost.chromeJsonAlloc(alloc, &ctrl);
    defer alloc.free(chrome);
    try std.testing.expect(std.mem.indexOf(u8, chrome, "\"session_name\":\"gui-test\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, chrome, &p1) != null);
}
