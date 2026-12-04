const std = @import("std");
const posix = std.posix;
const core = @import("core");
const ghostty = @import("ghostty-vt");

fn floatVisibleOnTab(state: anytype, pane: anytype, tab_idx: usize) bool {
    if (!state.paneVisibleOnTab(pane, tab_idx)) return false;
    if (!state.isCurrentFamilyMember(pane)) return false;
    if (state.paneParentTab(pane)) |parent| return parent == tab_idx;
    return true;
}

pub const DEFAULT_IP: [4]u8 = .{ 0, 0, 0, 0 };
pub const DEFAULT_PORT: u16 = 43983;

const MAX_CONNS = 16;
const MAX_REQ_BYTES = 16 * 1024;
const MAX_SSE_BUF_BYTES = 64 * 1024;
const CONN_TIMEOUT_MS: i64 = 5_000;
const SSE_KEEPALIVE_MS: i64 = 15_000;
const ACCEPTS_PER_TICK = 4;

pub const BindSpec = struct {
    ip: [4]u8 = DEFAULT_IP,
    port: u16 = DEFAULT_PORT,
    fallback_ephemeral: bool = false,
};

pub const ServeTarget = union(enum) {
    pane: [32]u8,
    tab: usize,
    session,
};

pub const ParseError = error{InvalidAddress};

pub fn parseBindAddress(raw: []const u8) ParseError!BindSpec {
    var s = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.startsWith(u8, s, "http://")) s = s["http://".len..];
    if (std.mem.indexOfScalar(u8, s, '/')) |slash| s = s[0..slash];
    if (s.len == 0) {
        return .{ .ip = DEFAULT_IP, .port = DEFAULT_PORT, .fallback_ephemeral = true };
    }

    if (s[0] == ':') {
        const port = std.fmt.parseInt(u16, s[1..], 10) catch return error.InvalidAddress;
        return .{ .ip = DEFAULT_IP, .port = port, .fallback_ephemeral = false };
    }

    if (std.mem.indexOfScalar(u8, s, ':')) |colon| {
        const host = s[0..colon];
        const port_str = s[colon + 1 ..];
        const port = std.fmt.parseInt(u16, port_str, 10) catch return error.InvalidAddress;
        const ip = try parseIpv4Host(host);
        return .{ .ip = ip, .port = port, .fallback_ephemeral = false };
    }

    if (std.fmt.parseInt(u16, s, 10)) |port| {
        return .{ .ip = DEFAULT_IP, .port = port, .fallback_ephemeral = false };
    } else |_| {}

    const ip = try parseIpv4Host(s);
    return .{ .ip = ip, .port = DEFAULT_PORT, .fallback_ephemeral = true };
}

fn parseIpv4Host(host: []const u8) ParseError![4]u8 {
    if (host.len == 0 or std.mem.eql(u8, host, "*")) return DEFAULT_IP;
    if (std.ascii.eqlIgnoreCase(host, "localhost")) return .{ 127, 0, 0, 1 };

    var ip: [4]u8 = undefined;
    var it = std.mem.splitScalar(u8, host, '.');
    for (0..4) |i| {
        const part = it.next() orelse return error.InvalidAddress;
        if (part.len == 0) return error.InvalidAddress;
        ip[i] = std.fmt.parseInt(u8, part, 10) catch return error.InvalidAddress;
    }
    if (it.next() != null) return error.InvalidAddress;
    return ip;
}

pub const RenderSource = struct {
    uuid: [32]u8,
    label: []const u8,
    vt: *core.vt.VT,
    tab_idx: ?usize = null,
    password_mode: bool = false,
};

fn isPasswordProtected(src: RenderSource) bool {
    return src.password_mode or src.vt.terminal.flags.password_input;
}

pub const TabMeta = struct {
    idx: usize,
    name: []const u8,
    active: bool = false,
};

pub const InputSink = struct {
    ctx: ?*anyopaque = null,
    write_fn: ?*const fn (ctx: ?*anyopaque, pane_uuid: [32]u8, data: []const u8) bool = null,

    fn send(self: InputSink, pane_uuid: [32]u8, data: []const u8) bool {
        const f = self.write_fn orelse return false;
        return f(self.ctx, pane_uuid, data);
    }
};

const Conn = struct {
    fd: posix.socket_t = -1,
    req: std.ArrayList(u8) = .empty,
    out: std.ArrayList(u8) = .empty,
    out_sent: usize = 0,
    started_ms: i64 = 0,
    last_activity_ms: i64 = 0,
    replying: bool = false,
    sse: bool = false,

    fn active(self: *const Conn) bool {
        return self.fd >= 0;
    }

    fn close(self: *Conn, allocator: std.mem.Allocator) void {
        if (self.fd >= 0) {
            core.compat.closeFd(self.fd);
            self.fd = -1;
        }
        self.req.deinit(allocator);
        self.req = .empty;
        self.out.deinit(allocator);
        self.out = .empty;
        self.out_sent = 0;
        self.started_ms = 0;
        self.last_activity_ms = 0;
        self.replying = false;
        self.sse = false;
    }
};

pub const StartOptions = struct {
    auth_enabled: bool = true,
    read_only: bool = false,
};

pub const HtmlServer = struct {
    fd: posix.socket_t = -1,
    bind_ip: [4]u8 = DEFAULT_IP,
    bind_port: u16 = 0,
    target: ?ServeTarget = null,
    token: [32]u8 = @splat('0'),
    auth_enabled: bool = true,
    read_only: bool = false,
    last_sse_hash: u64 = 0,
    sse_seq: u64 = 0,
    conns: [MAX_CONNS]Conn = @splat(.{}),

    pub fn isRunning(self: *const HtmlServer) bool {
        return self.fd >= 0;
    }

    pub fn hasActiveConns(self: *const HtmlServer) bool {
        for (&self.conns) |*c| {
            if (c.active()) return true;
        }
        return false;
    }

    pub fn hasSseConns(self: *const HtmlServer) bool {
        for (&self.conns) |*c| {
            if (c.active() and c.sse) return true;
        }
        return false;
    }

    pub fn formatBaseUrl(self: *const HtmlServer, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "http://{d}.{d}.{d}.{d}:{d}", .{
            self.bind_ip[0],
            self.bind_ip[1],
            self.bind_ip[2],
            self.bind_ip[3],
            self.bind_port,
        }) catch "http://0.0.0.0";
    }

    pub fn formatUrl(self: *const HtmlServer, buf: []u8) []const u8 {
        if (self.auth_enabled) {
            return std.fmt.bufPrint(buf, "http://{d}.{d}.{d}.{d}:{d}/?token={s}", .{
                self.bind_ip[0],
                self.bind_ip[1],
                self.bind_ip[2],
                self.bind_ip[3],
                self.bind_port,
                &self.token,
            }) catch self.formatBaseUrl(buf);
        }
        return self.formatBaseUrl(buf);
    }

    pub fn setTarget(self: *HtmlServer, target: ServeTarget) void {
        self.target = target;
    }

    pub fn start(self: *HtmlServer, allocator: std.mem.Allocator, spec: BindSpec, target: ServeTarget) !void {
        try self.startWithOptions(allocator, spec, target, .{});
    }

    pub fn startWithOptions(
        self: *HtmlServer,
        allocator: std.mem.Allocator,
        spec: BindSpec,
        target: ServeTarget,
        opts: StartOptions,
    ) !void {
        self.stop(allocator);

        const fd = try core.compat.socketFd(
            posix.AF.INET,
            posix.SOCK.STREAM | posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC,
            0,
        );
        errdefer core.compat.closeFd(fd);

        const one: c_int = 1;
        posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.REUSEADDR, std.mem.asBytes(&one)) catch {};

        var addr = makeSockaddrIn(spec.ip, spec.port);
        core.compat.bindFd(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.in)) catch |err| {
            if (err == error.AddressInUse and spec.fallback_ephemeral and spec.port != 0) {
                addr = makeSockaddrIn(spec.ip, 0);
                try core.compat.bindFd(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.in));
            } else {
                return err;
            }
        };

        try core.compat.listenFd(fd, 16);

        var actual: posix.sockaddr.in = undefined;
        var actual_len: posix.socklen_t = @sizeOf(posix.sockaddr.in);
        try core.compat.getsocknameFd(fd, @ptrCast(&actual), &actual_len);

        self.fd = fd;
        self.bind_ip = spec.ip;
        self.bind_port = std.mem.bigToNative(u16, actual.port);
        self.target = target;
        self.token = core.ipc.generateUuid();
        self.auth_enabled = opts.auth_enabled;
        self.read_only = opts.read_only;
        self.last_sse_hash = 0;
        self.sse_seq = 0;
    }

    pub fn stop(self: *HtmlServer, allocator: std.mem.Allocator) void {
        for (&self.conns) |*c| {
            if (c.active()) c.close(allocator);
        }
        if (self.fd >= 0) {
            core.compat.closeFd(self.fd);
            self.fd = -1;
        }
        self.bind_port = 0;
        self.target = null;
        self.last_sse_hash = 0;
        self.sse_seq = 0;
    }

    pub fn deinit(self: *HtmlServer, allocator: std.mem.Allocator) void {
        self.stop(allocator);
    }

    pub fn service(self: *HtmlServer, state: anytype) void {
        if (self.fd < 0) return;

        var title_buf: [128]u8 = undefined;
        var title: []const u8 = "hexe";
        var sources_buf: [64]RenderSource = undefined;
        var label_storage: [64][96]u8 = undefined;
        var count: usize = 0;
        var tabs_buf: [32]TabMeta = undefined;
        var tab_count: usize = 0;

        if (self.target) |tgt| {
            switch (tgt) {
                .pane => |uuid| {
                    title = uuid[0..8];
                    if (state.findPaneByUuid(uuid)) |pane| {
                        const lbl = paneLabelBuf(state, pane, &label_storage[0]);
                        title = lbl;
                        sources_buf[0] = .{ .uuid = pane.uuid, .label = lbl, .vt = &pane.vt };
                        count = 1;
                    }
                },
                .tab => |tab_idx| {
                    if (tab_idx < state.view.tab_views.items.len) {
                        const tab_name = state.runtime.tabName(tab_idx) orelse "tab";
                        title = std.fmt.bufPrint(&title_buf, "tab: {s}", .{tab_name}) catch tab_name;
                        var it = state.view.tab_views.items[tab_idx].layout.splitIterator();
                        while (it.next()) |pane_ptr| {
                            if (count >= sources_buf.len) break;
                            const p = pane_ptr.*;
                            const lbl = paneLabelBuf(state, p, &label_storage[count]);
                            sources_buf[count] = .{ .uuid = p.uuid, .label = lbl, .vt = &p.vt, .tab_idx = tab_idx };
                            count += 1;
                        }
                        for (state.view.float_views.items) |fp| {
                            if (count >= sources_buf.len) break;
                            if (!floatVisibleOnTab(state, fp, tab_idx)) continue;
                            const lbl = paneLabelBuf(state, fp, &label_storage[count]);
                            sources_buf[count] = .{ .uuid = fp.uuid, .label = lbl, .vt = &fp.vt, .tab_idx = tab_idx };
                            count += 1;
                        }
                    } else {
                        title = "closed tab";
                    }
                },
                .session => {
                    const sname = state.runtime.sessionName();
                    title = std.fmt.bufPrint(&title_buf, "session: {s}", .{sname}) catch sname;
                    const active_tab = state.activeTabIndex();
                    for (state.view.tab_views.items, 0..) |*tv, t_idx| {
                        if (tab_count < tabs_buf.len) {
                            tabs_buf[tab_count] = .{
                                .idx = t_idx,
                                .name = state.runtime.tabName(t_idx) orelse "tab",
                                .active = t_idx == active_tab,
                            };
                            tab_count += 1;
                        }
                        var it = tv.layout.splitIterator();
                        while (it.next()) |pane_ptr| {
                            if (count >= sources_buf.len) break;
                            const p = pane_ptr.*;
                            const lbl = paneLabelBuf(state, p, &label_storage[count]);
                            sources_buf[count] = .{ .uuid = p.uuid, .label = lbl, .vt = &p.vt, .tab_idx = t_idx };
                            count += 1;
                        }
                        for (state.view.float_views.items) |fp| {
                            if (count >= sources_buf.len) break;
                            if (state.paneParentTab(fp) != t_idx) continue;
                            const lbl = paneLabelBuf(state, fp, &label_storage[count]);
                            sources_buf[count] = .{ .uuid = fp.uuid, .label = lbl, .vt = &fp.vt, .tab_idx = t_idx };
                            count += 1;
                        }
                    }
                    for (state.view.float_views.items) |fp| {
                        if (count >= sources_buf.len) break;
                        if (state.paneParentTab(fp) != null) continue;
                        const lbl = paneLabelBuf(state, fp, &label_storage[count]);
                        sources_buf[count] = .{ .uuid = fp.uuid, .label = lbl, .vt = &fp.vt, .tab_idx = null };
                        count += 1;
                    }
                },
            }
        }

        const StatePtr = @TypeOf(state);
        const sink: InputSink = .{
            .ctx = @ptrCast(state),
            .write_fn = struct {
                fn write(raw_ctx: ?*anyopaque, pane_uuid: [32]u8, data: []const u8) bool {
                    const st: StatePtr = @ptrCast(@alignCast(raw_ctx orelse return false));
                    const pane = st.findPaneByUuid(pane_uuid) orelse return false;
                    if (!pane.isAlive()) return false;
                    if (pane.isScrolled()) {
                        pane.scrollToBottom();
                        st.needs_render = true;
                    }
                    st.writePaneInput(pane, data);
                    return true;
                }
            }.write,
        };

        self.serviceWithTabs(state.allocator, title, sources_buf[0..count], tabs_buf[0..tab_count], sink);
    }

    pub fn serviceWithSources(
        self: *HtmlServer,
        allocator: std.mem.Allocator,
        title: []const u8,
        sources: []const RenderSource,
        sink: InputSink,
    ) void {
        self.serviceWithTabs(allocator, title, sources, &.{}, sink);
    }

    pub fn serviceWithTabs(
        self: *HtmlServer,
        allocator: std.mem.Allocator,
        title: []const u8,
        sources: []const RenderSource,
        tabs: []const TabMeta,
        sink: InputSink,
    ) void {
        if (self.fd < 0) return;

        const now = core.compat.milliTimestamp();
        self.acceptPending(now);

        for (&self.conns) |*c| {
            if (!c.active()) continue;
            if (c.sse) {
                var probe: [16]u8 = undefined;
                const r = core.compat.readFd(c.fd, &probe) catch |err| switch (err) {
                    error.WouldBlock => @as(?usize, null),
                    else => {
                        c.close(allocator);
                        continue;
                    },
                };
                if (r) |n| {
                    if (n == 0) {
                        c.close(allocator);
                        continue;
                    }
                }
                if (c.out_sent < c.out.items.len) {
                    self.flushConn(allocator, c, now);
                } else if (now - c.last_activity_ms >= SSE_KEEPALIVE_MS) {
                    c.out.appendSlice(allocator, ": keepalive\n\n") catch {
                        c.close(allocator);
                        continue;
                    };
                    self.flushConn(allocator, c, now);
                }
                continue;
            }
            if (now - c.started_ms > CONN_TIMEOUT_MS) {
                c.close(allocator);
                continue;
            }
            if (c.replying) {
                self.flushConn(allocator, c, now);
            } else {
                self.readConn(allocator, c, title, sources, tabs, sink, now);
            }
        }

        if (self.hasSseConns()) {
            const hash = computeSourcesHash(sources, tabs);
            if (hash != self.last_sse_hash) {
                const first_hash = self.last_sse_hash == 0;
                self.last_sse_hash = hash;
                if (!first_hash) {
                    self.sse_seq +%= 1;
                    self.broadcastSseUpdate(allocator, now);
                }
            }
        }
    }

    fn broadcastSseUpdate(self: *HtmlServer, allocator: std.mem.Allocator, now: i64) void {
        var msg_buf: [96]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "event: update\ndata: {{\"seq\":{d}}}\n\n", .{self.sse_seq}) catch return;
        for (&self.conns) |*c| {
            if (!c.active() or !c.sse) continue;
            if (c.out.items.len + msg.len > MAX_SSE_BUF_BYTES) {
                c.close(allocator);
                continue;
            }
            c.out.appendSlice(allocator, msg) catch {
                c.close(allocator);
                continue;
            };
            self.flushConn(allocator, c, now);
        }
    }

    fn acceptPending(self: *HtmlServer, now: i64) void {
        var accepted: usize = 0;
        while (accepted < ACCEPTS_PER_TICK) : (accepted += 1) {
            const slot = self.freeSlot() orelse return;
            const cfd = core.compat.acceptFd(
                self.fd,
                null,
                null,
                posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC,
            ) catch |err| switch (err) {
                error.WouldBlock => return,
                else => return,
            };
            slot.* = .{ .fd = cfd, .started_ms = now, .last_activity_ms = now };
        }
    }

    fn freeSlot(self: *HtmlServer) ?*Conn {
        for (&self.conns) |*c| {
            if (!c.active()) return c;
        }
        return null;
    }

    fn readConn(
        self: *HtmlServer,
        allocator: std.mem.Allocator,
        c: *Conn,
        title: []const u8,
        sources: []const RenderSource,
        tabs: []const TabMeta,
        sink: InputSink,
        now: i64,
    ) void {
        var tmp: [2048]u8 = undefined;
        while (c.req.items.len < MAX_REQ_BYTES) {
            const n = core.compat.readFd(c.fd, &tmp) catch |err| switch (err) {
                error.WouldBlock => break,
                else => {
                    c.close(allocator);
                    return;
                },
            };
            if (n == 0) {
                c.close(allocator);
                return;
            }
            const cap_left = MAX_REQ_BYTES - c.req.items.len;
            c.req.appendSlice(allocator, tmp[0..@min(n, cap_left)]) catch {
                c.close(allocator);
                return;
            };
            if (requestComplete(c.req.items)) break;
        }

        if (!requestComplete(c.req.items) and c.req.items.len < MAX_REQ_BYTES) {
            return;
        }

        self.buildResponse(allocator, c, title, sources, tabs, sink) catch {
            c.close(allocator);
            return;
        };
        c.replying = true;
        self.flushConn(allocator, c, now);
    }

    fn flushConn(_: *HtmlServer, allocator: std.mem.Allocator, c: *Conn, now: i64) void {
        while (c.out_sent < c.out.items.len) {
            const n = core.compat.writeFd(c.fd, c.out.items[c.out_sent..]) catch |err| switch (err) {
                error.WouldBlock => return,
                else => {
                    c.close(allocator);
                    return;
                },
            };
            if (n == 0) break;
            c.out_sent += n;
            c.last_activity_ms = now;
        }
        if (c.out_sent >= c.out.items.len) {
            if (c.sse) {
                c.out.clearRetainingCapacity();
                c.out_sent = 0;
            } else {
                c.close(allocator);
            }
        }
    }

    fn isAuthorized(self: *const HtmlServer, headers: []const u8, query: []const u8) bool {
        if (!self.auth_enabled) return true;
        if (queryParam(query, "token")) |tok| {
            if (tokensEqual(&self.token, tok)) return true;
        }
        var lines = std.mem.splitSequence(u8, headers, "\r\n");
        _ = lines.next();
        while (lines.next()) |line| {
            if (line.len == 0) break;
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            const name = std.mem.trim(u8, line[0..colon], " \t");
            const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
            if (std.ascii.eqlIgnoreCase(name, "X-Hexe-Token")) {
                if (tokensEqual(&self.token, val)) return true;
            } else if (std.ascii.eqlIgnoreCase(name, "Authorization")) {
                if (val.len > 7 and std.ascii.eqlIgnoreCase(val[0..7], "Bearer ")) {
                    const tok = std.mem.trim(u8, val[7..], " \t");
                    if (tokensEqual(&self.token, tok)) return true;
                }
            }
        }
        return false;
    }

    fn buildResponse(
        self: *HtmlServer,
        allocator: std.mem.Allocator,
        c: *Conn,
        title: []const u8,
        sources: []const RenderSource,
        tabs: []const TabMeta,
        sink: InputSink,
    ) !void {
        const hdr_end = std.mem.indexOf(u8, c.req.items, "\r\n\r\n") orelse c.req.items.len;
        const headers = c.req.items[0..hdr_end];
        const body_start = if (hdr_end + 4 <= c.req.items.len) hdr_end + 4 else c.req.items.len;
        const body_all = c.req.items[body_start..];
        const content_len = parseContentLength(headers);
        const body = body_all[0..@min(body_all.len, content_len)];

        const line_end = std.mem.indexOf(u8, headers, "\r\n") orelse headers.len;
        const req_line = headers[0..line_end];
        var parts = std.mem.splitScalar(u8, req_line, ' ');
        const method = parts.next() orelse "";
        const target_url = parts.next() orelse "/";

        var path = target_url;
        var query: []const u8 = "";
        if (std.mem.indexOfScalar(u8, target_url, '?')) |q| {
            path = target_url[0..q];
            query = target_url[q + 1 ..];
        }

        const head_only = std.mem.eql(u8, method, "HEAD");

        if ((std.mem.eql(u8, method, "GET") or head_only) and std.mem.eql(u8, path, "/health")) {
            var url_buf: [64]u8 = undefined;
            const url = self.formatBaseUrl(&url_buf);
            const scope_str: []const u8 = if (self.target) |t| switch (t) {
                .pane => "pane",
                .tab => "tab",
                .session => "session",
            } else "none";
            var pane_str: []const u8 = "";
            if (self.target) |t| {
                if (t == .pane) pane_str = &t.pane;
            }
            const resp_body = try std.fmt.allocPrint(
                allocator,
                "{{\"running\":true,\"scope\":\"{s}\",\"pane\":\"{s}\",\"tabs\":{d},\"panes\":{d},\"alive\":{s},\"auth_required\":{s},\"read_only\":{s},\"url\":\"{s}\"}}\n",
                .{
                    scope_str,
                    pane_str,
                    tabs.len,
                    sources.len,
                    if (sources.len > 0) "true" else "false",
                    if (self.auth_enabled) "true" else "false",
                    if (self.read_only) "true" else "false",
                    url,
                },
            );
            defer allocator.free(resp_body);
            try appendHttpResponse(allocator, &c.out, "200 OK", "application/json; charset=utf-8", null, resp_body, head_only);
            return;
        }

        if (!self.isAuthorized(headers, query)) {
            try appendHttpResponse(allocator, &c.out, "401 Unauthorized", "text/plain; charset=utf-8", null, "Unauthorized\n", head_only);
            return;
        }

        if (std.mem.eql(u8, method, "POST") and std.mem.eql(u8, path, "/input")) {
            if (self.read_only) {
                try appendHttpResponse(allocator, &c.out, "403 Forbidden", "text/plain; charset=utf-8", null, "Read-only mode\n", false);
                return;
            }
            if (sources.len == 0) {
                try appendHttpResponse(allocator, &c.out, "410 Gone", "text/plain; charset=utf-8", null, "Target closed\n", false);
                return;
            }
            const target_uuid = resolveInputTarget(sources, query) orelse {
                try appendHttpResponse(allocator, &c.out, "404 Not Found", "text/plain; charset=utf-8", null, "Unknown pane\n", false);
                return;
            };
            if (body.len > 0) {
                if (!sink.send(target_uuid, body)) {
                    try appendHttpResponse(allocator, &c.out, "410 Gone", "text/plain; charset=utf-8", null, "Pane not accepting input\n", false);
                    return;
                }
            }
            try appendHttpResponse(allocator, &c.out, "204 No Content", "text/plain; charset=utf-8", null, "", true);
            return;
        }

        if (std.mem.eql(u8, method, "POST") and std.mem.startsWith(u8, path, "/api/pane/") and std.mem.endsWith(u8, path, "/input")) {
            if (self.read_only) {
                try appendHttpResponse(allocator, &c.out, "403 Forbidden", "application/json; charset=utf-8", null, "{\"error\":\"read_only\"}\n", false);
                return;
            }
            const uuid_str = path["/api/pane/".len .. path.len - "/input".len];
            const src = findSourceByUuid(sources, uuid_str) orelse {
                try appendHttpResponse(allocator, &c.out, "404 Not Found", "application/json; charset=utf-8", null, "{\"error\":\"pane_not_found\"}\n", false);
                return;
            };
            if (body.len > 0) {
                if (!sink.send(src.uuid, body)) {
                    try appendHttpResponse(allocator, &c.out, "410 Gone", "application/json; charset=utf-8", null, "{\"error\":\"pane_closed\"}\n", false);
                    return;
                }
            }
            try appendHttpResponse(allocator, &c.out, "204 No Content", "text/plain; charset=utf-8", null, "", true);
            return;
        }

        if (!std.mem.eql(u8, method, "GET") and !head_only) {
            try appendHttpResponse(allocator, &c.out, "405 Method Not Allowed", "text/plain; charset=utf-8", null, "Method Not Allowed\n", false);
            return;
        }

        if (std.mem.eql(u8, path, "/events")) {
            c.sse = true;
            if (self.last_sse_hash == 0) {
                self.last_sse_hash = computeSourcesHash(sources, tabs);
            }
            try c.out.appendSlice(
                allocator,
                "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: keep-alive\r\nX-Accel-Buffering: no\r\n\r\nretry: 1500\n\n",
            );
            return;
        }

        if (std.mem.eql(u8, path, "/api/panes")) {
            const json = try buildApiPanesJsonAlloc(allocator, sources);
            defer allocator.free(json);
            try appendHttpResponse(allocator, &c.out, "200 OK", "application/json; charset=utf-8", null, json, head_only);
            return;
        }

        if (std.mem.startsWith(u8, path, "/api/pane/") and std.mem.endsWith(u8, path, "/read")) {
            const uuid_str = path["/api/pane/".len .. path.len - "/read".len];
            const src = findSourceByUuid(sources, uuid_str) orelse {
                try appendHttpResponse(allocator, &c.out, "404 Not Found", "application/json; charset=utf-8", null, "{\"error\":\"pane_not_found\"}\n", head_only);
                return;
            };
            const json = try buildApiPaneReadJsonAlloc(allocator, src, query);
            defer allocator.free(json);
            try appendHttpResponse(allocator, &c.out, "200 OK", "application/json; charset=utf-8", null, json, head_only);
            return;
        }

        const full_scrollback = std.mem.indexOf(u8, query, "scope=all") != null;

        if (std.mem.eql(u8, path, "/")) {
            const page = try buildViewerPage(allocator, title, self.read_only);
            defer allocator.free(page);
            try appendHttpResponse(allocator, &c.out, "200 OK", "text/html; charset=utf-8", null, page, head_only);
            return;
        }

        if (std.mem.eql(u8, path, "/fragment") or std.mem.eql(u8, path, "/raw")) {
            if (sources.len == 0) {
                try appendHttpResponse(allocator, &c.out, "410 Gone", "text/html; charset=utf-8", null, "<span style=\"color:#f66\">Target closed</span>", head_only);
                return;
            }
            const is_raw = std.mem.eql(u8, path, "/raw");
            const tab_filter = parseTabFilter(query, is_raw);
            const frag = if (tabs.len > 0)
                try formatSessionHtmlAlloc(allocator, sources, tabs, tab_filter, full_scrollback, !is_raw)
            else
                try formatSourcesHtmlAlloc(allocator, sources, full_scrollback);
            defer allocator.free(frag);

            if (!is_raw) {
                var etag_buf: [24]u8 = undefined;
                const etag = formatEtag(&etag_buf, frag);
                if (headerMatchesEtag(headers, etag)) {
                    try appendNotModified(allocator, &c.out, etag);
                    return;
                }
                const cols: u16 = if (tabs.len == 0 and sources.len == 1) sources[0].vt.terminal.cols else 0;
                try appendFragmentResponse(allocator, &c.out, etag, cols, frag, head_only);
                return;
            }

            const doc = try buildRawDocument(allocator, title, frag);
            defer allocator.free(doc);
            try appendHttpResponse(allocator, &c.out, "200 OK", "text/html; charset=utf-8", null, doc, head_only);
            return;
        }

        try appendHttpResponse(allocator, &c.out, "404 Not Found", "text/plain; charset=utf-8", null, "Not Found\n", head_only);
    }
};

fn tokensEqual(expected: *const [32]u8, got: []const u8) bool {
    if (got.len != 32) return false;
    var candidate: [32]u8 = undefined;
    @memcpy(&candidate, got);
    return std.crypto.timing_safe.eql([32]u8, expected.*, candidate);
}

fn queryParam(query: []const u8, key: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (std.mem.eql(u8, pair[0..eq], key)) return pair[eq + 1 ..];
    }
    return null;
}

fn findSourceByUuid(sources: []const RenderSource, want: []const u8) ?RenderSource {
    if (want.len == 0) return null;
    for (sources) |src| {
        if (std.mem.eql(u8, &src.uuid, want)) return src;
    }
    return null;
}

fn computeSourcesHash(sources: []const RenderSource, tabs: []const TabMeta) u64 {
    var h: u64 = 14695981039346656037;
    const mix = struct {
        fn u(acc: *u64, v: u64) void {
            acc.* ^= v;
            acc.* *%= 1099511628211;
        }
    }.u;
    mix(&h, sources.len);
    for (tabs) |t| {
        mix(&h, t.idx);
        mix(&h, @intFromBool(t.active));
    }
    for (sources) |src| {
        for (src.uuid) |b| mix(&h, b);
        const meta = core.prompt_marks.collectMeta(src.vt);
        mix(&h, meta.cols);
        mix(&h, meta.rows);
        mix(&h, meta.total_rows);
        mix(&h, meta.cursor_x);
        mix(&h, meta.cursor_y);
        mix(&h, meta.prompt_seq);
        mix(&h, meta.command_end_seq);
        mix(&h, @intFromBool(meta.alt_screen));
        mix(&h, @intFromBool(isPasswordProtected(src)));
        if (!isPasswordProtected(src)) {
            const screen = src.vt.terminal.screens.active;
            var y: u16 = 0;
            while (y < src.vt.terminal.rows) : (y += 1) {
                const pin = screen.pages.pin(.{ .viewport = .{ .x = 0, .y = y } }) orelse break;
                for (pin.cells(.all)) |cell| {
                    if (cell.hasText()) mix(&h, cell.codepoint());
                }
            }
        }
    }
    return if (h == 0) 1 else h;
}

fn appendMetaJson(allocator: std.mem.Allocator, out: *std.ArrayList(u8), meta: core.prompt_marks.ScreenMeta) !void {
    var buf: [256]u8 = undefined;
    const prefix = std.fmt.bufPrint(&buf, "{{\"cols\":{d},\"rows\":{d},\"total_rows\":{d},\"cursor_x\":{d},\"cursor_y\":{d},\"alt_screen\":{s},\"command_running\":{s},\"last_exit_code\":", .{
        meta.cols,
        meta.rows,
        meta.total_rows,
        meta.cursor_x,
        meta.cursor_y,
        if (meta.alt_screen) "true" else "false",
        if (meta.command_running) "true" else "false",
    }) catch "{";
    try out.appendSlice(allocator, prefix);
    if (meta.last_exit_code) |code| {
        var ec: [32]u8 = undefined;
        try out.appendSlice(allocator, std.fmt.bufPrint(&ec, "{d}", .{code}) catch "null");
    } else {
        try out.appendSlice(allocator, "null");
    }
    const suffix = std.fmt.bufPrint(&buf, ",\"prompt_seq\":{d},\"command_end_seq\":{d},\"has_marks\":{s}}}", .{
        meta.prompt_seq,
        meta.command_end_seq,
        if (meta.has_marks) "true" else "false",
    }) catch "}";
    try out.appendSlice(allocator, suffix);
}

fn buildApiPanesJsonAlloc(allocator: std.mem.Allocator, sources: []const RenderSource) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"panes\":[");
    for (sources, 0..) |src, idx| {
        if (idx > 0) try out.append(allocator, ',');
        try out.appendSlice(allocator, "{\"uuid\":\"");
        try out.appendSlice(allocator, &src.uuid);
        try out.appendSlice(allocator, "\",\"label\":");
        try core.prompt_marks.appendJsonString(allocator, &out, src.label);
        try out.appendSlice(allocator, ",\"tab_idx\":");
        if (src.tab_idx) |ti| {
            var tb: [24]u8 = undefined;
            try out.appendSlice(allocator, std.fmt.bufPrint(&tb, "{d}", .{ti}) catch "null");
        } else {
            try out.appendSlice(allocator, "null");
        }
        try out.appendSlice(allocator, if (isPasswordProtected(src)) ",\"password_mode\":true,\"meta\":" else ",\"password_mode\":false,\"meta\":");
        try appendMetaJson(allocator, &out, core.prompt_marks.collectMeta(src.vt));
        try out.append(allocator, '}');
    }
    try out.appendSlice(allocator, "]}\n");
    return out.toOwnedSlice(allocator);
}

fn parseRangeParam(raw: []const u8) struct { start: i32, end: i32 } {
    if (std.mem.indexOfScalar(u8, raw, ':')) |colon| {
        const s = std.fmt.parseInt(i32, raw[0..colon], 10) catch 0;
        const e = std.fmt.parseInt(i32, raw[colon + 1 ..], 10) catch -1;
        return .{ .start = s, .end = e };
    }
    const single = std.fmt.parseInt(i32, raw, 10) catch 0;
    return .{ .start = single, .end = single };
}

fn buildApiPaneReadJsonAlloc(allocator: std.mem.Allocator, src: RenderSource, query: []const u8) ![]u8 {
    const mode = queryParam(query, "mode") orelse "lines";
    const fmt_str = queryParam(query, "format") orelse "plain";
    const emit: ghostty.formatter.Format = if (std.mem.eql(u8, fmt_str, "vt"))
        .vt
    else if (std.mem.eql(u8, fmt_str, "html"))
        .html
    else
        .plain;

    const meta = core.prompt_marks.collectMeta(src.vt);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, "{\"uuid\":\"");
    try out.appendSlice(allocator, &src.uuid);
    try out.appendSlice(allocator, "\",\"mode\":");
    try core.prompt_marks.appendJsonString(allocator, &out, mode);
    try out.appendSlice(allocator, ",\"format\":");
    try core.prompt_marks.appendJsonString(allocator, &out, fmt_str);
    try out.appendSlice(allocator, if (isPasswordProtected(src)) ",\"password_mode\":true,\"meta\":" else ",\"password_mode\":false,\"meta\":");
    try appendMetaJson(allocator, &out, meta);

    if (isPasswordProtected(src)) {
        try out.appendSlice(allocator, ",\"text\":\"[hidden: password input]\"}\n");
        return out.toOwnedSlice(allocator);
    }

    if (std.mem.eql(u8, mode, "meta")) {
        try out.appendSlice(allocator, "}\n");
        return out.toOwnedSlice(allocator);
    }

    if (std.mem.eql(u8, mode, "prompts")) {
        const n = if (queryParam(query, "n")) |raw| (std.fmt.parseInt(usize, raw, 10) catch 1) else 1;
        const blocks_opt = try core.prompt_marks.lastCommandBlocksAlloc(allocator, src.vt, @max(n, 1));
        try out.appendSlice(allocator, ",\"blocks\":");
        if (blocks_opt) |blocks| {
            defer core.prompt_marks.freeCommandBlocks(allocator, blocks);
            const blocks_json = try core.prompt_marks.formatCommandBlocksJsonAlloc(allocator, blocks);
            defer allocator.free(blocks_json);
            try out.appendSlice(allocator, blocks_json);
        } else {
            try out.appendSlice(allocator, "[]");
        }
        try out.appendSlice(allocator, "}\n");
        return out.toOwnedSlice(allocator);
    }

    if (std.mem.eql(u8, mode, "prompt")) {
        const cur_opt = try core.prompt_marks.currentPromptAlloc(allocator, src.vt);
        try out.appendSlice(allocator, ",\"current\":");
        if (cur_opt) |cur_val| {
            var cur = cur_val;
            defer cur.deinit(allocator);
            const cur_json = try core.prompt_marks.formatCurrentPromptJsonAlloc(allocator, cur);
            defer allocator.free(cur_json);
            try out.appendSlice(allocator, cur_json);
        } else {
            try out.appendSlice(allocator, "null");
        }
        try out.appendSlice(allocator, "}\n");
        return out.toOwnedSlice(allocator);
    }

    const text_opt: ?[]u8 = if (std.mem.eql(u8, mode, "viewport"))
        try core.prompt_marks.viewportFormattedAlloc(allocator, src.vt, emit)
    else if (std.mem.eql(u8, mode, "all"))
        try core.prompt_marks.allFormattedAlloc(allocator, src.vt, emit)
    else if (std.mem.eql(u8, mode, "range")) blk: {
        const r = parseRangeParam(queryParam(query, "rows") orelse "0:-1");
        break :blk try core.prompt_marks.rowRangeFormattedAlloc(allocator, src.vt, r.start, r.end, emit);
    } else if (std.mem.eql(u8, mode, "commands")) blk: {
        const n = if (queryParam(query, "n")) |raw| (std.fmt.parseInt(usize, raw, 10) catch 1) else 1;
        break :blk try core.prompt_marks.lastCommandsFormattedAlloc(allocator, src.vt, @max(n, 1), emit);
    } else blk: {
        const n = if (queryParam(query, "n")) |raw| (std.fmt.parseInt(usize, raw, 10) catch 40) else 40;
        const offset = if (queryParam(query, "offset")) |raw| (std.fmt.parseInt(usize, raw, 10) catch 0) else 0;
        break :blk try core.prompt_marks.lastLinesOffsetFormattedAlloc(allocator, src.vt, @max(n, 1), offset, emit);
    };
    defer if (text_opt) |t| allocator.free(t);

    try out.appendSlice(allocator, ",\"text\":");
    try core.prompt_marks.appendJsonString(allocator, &out, text_opt orelse "");
    try out.appendSlice(allocator, "}\n");
    return out.toOwnedSlice(allocator);
}

fn requestComplete(req: []const u8) bool {
    const hdr_end = std.mem.indexOf(u8, req, "\r\n\r\n") orelse return false;
    const cl = parseContentLength(req[0..hdr_end]);
    return req.len >= hdr_end + 4 + cl;
}

fn parseContentLength(headers: []const u8) usize {
    var lines = std.mem.splitSequence(u8, headers, "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        if (!std.ascii.eqlIgnoreCase(name, "Content-Length")) continue;
        const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
        return std.fmt.parseInt(usize, val, 10) catch 0;
    }
    return 0;
}

fn resolveInputTarget(sources: []const RenderSource, query: []const u8) ?[32]u8 {
    if (sources.len == 0) return null;
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |pair| {
        if (std.mem.startsWith(u8, pair, "pane=")) {
            const want = pair["pane=".len..];
            for (sources) |src| {
                if (std.mem.eql(u8, &src.uuid, want)) return src.uuid;
            }
            return null;
        }
    }
    return sources[0].uuid;
}

const TabFilter = union(enum) {
    follow,
    all,
    floats,
    index: usize,
};

fn parseTabFilter(query: []const u8, is_raw: bool) TabFilter {
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |pair| {
        if (!std.mem.startsWith(u8, pair, "tab=")) continue;
        const val = pair["tab=".len..];
        if (std.mem.eql(u8, val, "all")) return .all;
        if (std.mem.eql(u8, val, "floats")) return .floats;
        if (std.mem.eql(u8, val, "follow")) return .follow;
        if (std.fmt.parseInt(usize, val, 10)) |idx| return .{ .index = idx } else |_| {}
    }
    return if (is_raw) .all else .follow;
}

fn appendPaneCard(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    src: RenderSource,
    full_scrollback: bool,
) !void {
    const masked = isPasswordProtected(src);
    const frag = if (masked)
        try allocator.dupe(u8, "<span style=\"color:#d29922\">[hidden: password input]</span>")
    else
        try core.prompt_marks.formatScreenHtmlAlloc(allocator, src.vt, full_scrollback);
    defer allocator.free(frag);
    var style_buf: [48]u8 = undefined;
    const card_style = std.fmt.bufPrint(&style_buf, "--pane-cols:{d}", .{src.vt.terminal.cols}) catch "";
    try out.appendSlice(allocator, "<section class=\"pane-card\" data-pane=\"");
    try out.appendSlice(allocator, &src.uuid);
    try out.appendSlice(allocator, "\" style=\"");
    try out.appendSlice(allocator, card_style);
    try out.appendSlice(allocator, "\"><div class=\"pane-hdr\">");
    try appendHtmlEscaped(allocator, out, src.label);
    try out.appendSlice(allocator, "</div><div class=\"term-wrap\"><pre class=\"pane-body\">");
    try out.appendSlice(allocator, frag);
    try out.appendSlice(allocator, "</pre></div></section>");
}

fn formatSourcesHtmlAlloc(allocator: std.mem.Allocator, sources: []const RenderSource, full_scrollback: bool) ![]u8 {
    if (sources.len == 1) {
        if (isPasswordProtected(sources[0])) {
            return allocator.dupe(u8, "<span style=\"color:#d29922\">[hidden: password input]</span>");
        }
        return core.prompt_marks.formatScreenHtmlAlloc(allocator, sources[0].vt, full_scrollback);
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "<div class=\"tab-grid\">");
    for (sources) |src| {
        try appendPaneCard(allocator, &out, src, full_scrollback);
    }
    try out.appendSlice(allocator, "</div>");
    return out.toOwnedSlice(allocator);
}

fn formatSessionHtmlAlloc(
    allocator: std.mem.Allocator,
    sources: []const RenderSource,
    tabs: []const TabMeta,
    filter: TabFilter,
    full_scrollback: bool,
    include_nav: bool,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var active_idx: usize = if (tabs.len > 0) tabs[0].idx else 0;
    for (tabs) |t| {
        if (t.active) {
            active_idx = t.idx;
            break;
        }
    }

    var has_global_floats = false;
    for (sources) |src| {
        if (src.tab_idx == null) {
            has_global_floats = true;
            break;
        }
    }

    const effective_tab: ?usize = switch (filter) {
        .follow => active_idx,
        .index => |idx| blk: {
            for (tabs) |t| {
                if (t.idx == idx) break :blk idx;
            }
            break :blk active_idx;
        },
        .all, .floats => null,
    };

    try out.appendSlice(allocator, "<div class=\"tab-grid\">");
    if (include_nav) {
        try out.appendSlice(allocator, "<nav class=\"session-tabs\">");
        try out.appendSlice(allocator, if (filter == .follow)
            "<button class=\"tab-pill selected\" data-tab=\"follow\">Follow</button>"
        else
            "<button class=\"tab-pill\" data-tab=\"follow\">Follow</button>");
        for (tabs) |t| {
            const is_selected = switch (filter) {
                .index => |idx| idx == t.idx,
                .follow => t.idx == active_idx,
                else => false,
            };
            var idx_buf: [24]u8 = undefined;
            const idx_str = std.fmt.bufPrint(&idx_buf, "{d}", .{t.idx}) catch "0";
            var num_buf: [24]u8 = undefined;
            const num_str = std.fmt.bufPrint(&num_buf, "{d}: ", .{t.idx + 1}) catch "";
            try out.appendSlice(allocator, "<button class=\"tab-pill");
            if (is_selected) try out.appendSlice(allocator, " selected");
            if (t.active) try out.appendSlice(allocator, " live");
            try out.appendSlice(allocator, "\" data-tab=\"");
            try out.appendSlice(allocator, idx_str);
            try out.appendSlice(allocator, "\">");
            try out.appendSlice(allocator, num_str);
            try appendHtmlEscaped(allocator, &out, t.name);
            try out.appendSlice(allocator, "</button>");
        }
        if (has_global_floats) {
            try out.appendSlice(allocator, if (filter == .floats)
                "<button class=\"tab-pill selected\" data-tab=\"floats\">Floats</button>"
            else
                "<button class=\"tab-pill\" data-tab=\"floats\">Floats</button>");
        }
        try out.appendSlice(allocator, if (filter == .all)
            "<button class=\"tab-pill selected\" data-tab=\"all\">All</button>"
        else
            "<button class=\"tab-pill\" data-tab=\"all\">All</button>");
        try out.appendSlice(allocator, "</nav>");
    }

    if (filter == .all) {
        for (tabs) |t| {
            var count_in_tab: usize = 0;
            for (sources) |src| {
                if (src.tab_idx == t.idx) count_in_tab += 1;
            }
            if (count_in_tab == 0) continue;
            var num_buf: [24]u8 = undefined;
            const num_str = std.fmt.bufPrint(&num_buf, "Tab {d}: ", .{t.idx + 1}) catch "Tab: ";
            try out.appendSlice(allocator, "<div class=\"tab-sec-hdr\">");
            try out.appendSlice(allocator, num_str);
            try appendHtmlEscaped(allocator, &out, t.name);
            try out.appendSlice(allocator, "</div>");
            for (sources) |src| {
                if (src.tab_idx == t.idx) try appendPaneCard(allocator, &out, src, full_scrollback);
            }
        }
        if (has_global_floats) {
            try out.appendSlice(allocator, "<div class=\"tab-sec-hdr\">Floats</div>");
            for (sources) |src| {
                if (src.tab_idx == null) try appendPaneCard(allocator, &out, src, full_scrollback);
            }
        }
    } else if (filter == .floats) {
        for (sources) |src| {
            if (src.tab_idx == null) try appendPaneCard(allocator, &out, src, full_scrollback);
        }
    } else if (effective_tab) |want_tab| {
        for (sources) |src| {
            if (src.tab_idx == want_tab) try appendPaneCard(allocator, &out, src, full_scrollback);
        }
    }

    try out.appendSlice(allocator, "</div>");
    return out.toOwnedSlice(allocator);
}

fn makeSockaddrIn(ip: [4]u8, port: u16) posix.sockaddr.in {
    return .{
        .family = posix.AF.INET,
        .port = std.mem.nativeToBig(u16, port),
        .addr = @bitCast(ip),
        .zero = @splat(0),
    };
}

fn formatEtag(buf: []u8, body: []const u8) []const u8 {
    var h: u64 = 14695981039346656037;
    for (body) |b| {
        h ^= b;
        h *%= 1099511628211;
    }
    return std.fmt.bufPrint(buf, "\"{x:0>16}\"", .{h}) catch "\"0\"";
}

fn headerMatchesEtag(headers: []const u8, etag: []const u8) bool {
    var lines = std.mem.splitSequence(u8, headers, "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        if (!std.ascii.eqlIgnoreCase(name, "If-None-Match")) continue;
        const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.mem.eql(u8, val, etag)) return true;
    }
    return false;
}

fn appendNotModified(allocator: std.mem.Allocator, out: *std.ArrayList(u8), etag: []const u8) !void {
    const hdr = try std.fmt.allocPrint(
        allocator,
        "HTTP/1.1 304 Not Modified\r\nETag: {s}\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n",
        .{etag},
    );
    defer allocator.free(hdr);
    try out.appendSlice(allocator, hdr);
}

fn appendFragmentResponse(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    etag: []const u8,
    cols: u16,
    body: []const u8,
    head_only: bool,
) !void {
    const hdr = if (cols > 0)
        try std.fmt.allocPrint(
            allocator,
            "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {d}\r\nETag: {s}\r\nX-Hexe-Cols: {d}\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n",
            .{ body.len, etag, cols },
        )
    else
        try std.fmt.allocPrint(
            allocator,
            "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {d}\r\nETag: {s}\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n",
            .{ body.len, etag },
        );
    defer allocator.free(hdr);
    try out.appendSlice(allocator, hdr);
    if (!head_only) try out.appendSlice(allocator, body);
}

fn appendHttpResponse(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    status: []const u8,
    content_type: []const u8,
    etag: ?[]const u8,
    body: []const u8,
    head_only: bool,
) !void {
    const hdr = if (etag) |tag|
        try std.fmt.allocPrint(
            allocator,
            "HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nETag: {s}\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n",
            .{ status, content_type, body.len, tag },
        )
    else
        try std.fmt.allocPrint(
            allocator,
            "HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n",
            .{ status, content_type, body.len },
        );
    defer allocator.free(hdr);
    try out.appendSlice(allocator, hdr);
    if (!head_only) try out.appendSlice(allocator, body);
}

fn appendHtmlEscaped(allocator: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    for (text) |ch| {
        switch (ch) {
            '&' => try out.appendSlice(allocator, "&amp;"),
            '<' => try out.appendSlice(allocator, "&lt;"),
            '>' => try out.appendSlice(allocator, "&gt;"),
            '"' => try out.appendSlice(allocator, "&quot;"),
            else => try out.append(allocator, ch),
        }
    }
}

fn buildRawDocument(allocator: std.mem.Allocator, title: []const u8, frag: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "<!doctype html><html><head><meta charset=\"utf-8\"><title>hexe: ");
    try appendHtmlEscaped(allocator, &out, title);
    try out.appendSlice(allocator,
        "</title><style>body{margin:0;background:#111;color:#eee;font-family:\"JetBrainsMono Nerd Font\",\"JetBrains Mono\",\"Iosevka\",\"Fira Code\",\"DejaVu Sans Mono\",ui-monospace,SFMono-Regular,Menlo,Consolas,monospace}" ++
            "pre{margin:0;padding:12px;white-space:pre;line-height:1;letter-spacing:0;font-kerning:none;font-variant-ligatures:none;font-feature-settings:\"liga\" 0,\"calt\" 0}" ++
            ".tab-grid{display:flex;flex-direction:column;gap:14px;padding:12px}" ++
            ".tab-sec-hdr{font-size:12px;font-weight:600;color:#8b949e;text-transform:uppercase;letter-spacing:.06em;padding:4px 2px}" ++
            ".pane-card{border:1px solid #2b303b;border-radius:6px;background:#14171f;overflow:hidden}" ++
            ".pane-hdr{padding:6px 12px;background:#1b202b;border-bottom:1px solid #2b303b;font-size:12px;color:#9aa4b2}" ++
            "</style></head><body><pre>",
    );
    try out.appendSlice(allocator, frag);
    try out.appendSlice(allocator, "</pre></body></html>\n");
    return out.toOwnedSlice(allocator);
}

fn buildViewerPage(allocator: std.mem.Allocator, title: []const u8, read_only: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "<!doctype html><html><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"><title>hexe: ");
    try appendHtmlEscaped(allocator, &out, title);
    try out.appendSlice(allocator,
        \\</title><style>
        \\:root{--term-font:"JetBrainsMono Nerd Font","JetBrains Mono","Iosevka Nerd Font","Iosevka","FiraCode Nerd Font","Fira Code","Cascadia Mono","DejaVu Sans Mono","Liberation Mono",ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;--term-size:14px}
        \\*{box-sizing:border-box}
        \\body{margin:0;background:#0a0c10;color:#e6e6e6;font-family:var(--term-font)}
        \\header{position:sticky;top:0;z-index:10;display:flex;align-items:center;gap:8px;padding:8px 14px;background:#14171f;border-bottom:1px solid #2b303b;font-size:13px;flex-wrap:wrap}
        \\.dot{width:8px;height:8px;border-radius:50%;background:#3fb950;display:inline-block}
        \\.dot.paused{background:#d29922}
        \\.dot.dead{background:#f85149}
        \\.title{font-weight:600;margin-right:auto}
        \\button,a.btn{background:#232834;color:#e6e6e6;border:1px solid #383f4f;border-radius:4px;padding:4px 9px;font:inherit;cursor:pointer;text-decoration:none}
        \\button:hover,a.btn:hover{background:#2f3646}
        \\button.on{border-color:#3fb950;color:#8ce99a}
        \\button.ro{border-color:#d29922;color:#f2cc60}
        \\main{padding:20px 16px;overflow-x:auto;min-height:calc(100vh - 44px);outline:none;cursor:text;display:flex;flex-direction:column;align-items:center}
        \\#frame{margin:0 auto;width:fit-content;background:#0f1115;border:1px solid #2b303b;border-radius:8px;padding:12px 14px;box-shadow:0 12px 32px rgba(0,0,0,.45)}
        \\#frame.tab-mode{background:transparent;border:none;padding:0;box-shadow:none}
        \\pre#screen,.pane-body{margin:0;white-space:pre;line-height:1;font-size:var(--term-size);font-family:var(--term-font);letter-spacing:0;font-kerning:none;font-variant-ligatures:none;font-feature-settings:"liga" 0,"calt" 0;text-rendering:optimizeSpeed}
        \\pre#screen.sized{min-width:calc(var(--cols) * 1ch)}
        \\.tab-grid{display:flex;flex-direction:column;align-items:center;gap:16px;white-space:normal}
        \\.session-tabs{display:flex;flex-wrap:wrap;justify-content:center;gap:6px;padding:2px 0 4px}
        \\.tab-pill{background:#181b22;color:#9aa4b2;border:1px solid #2b303b;border-radius:999px;padding:4px 12px;font-size:12px}
        \\.tab-pill.live{border-color:#388bfd}
        \\.tab-pill.selected{background:#232834;color:#8ce99a;border-color:#3fb950}
        \\.tab-sec-hdr{font-size:12px;font-weight:600;color:#8b949e;text-transform:uppercase;letter-spacing:.06em;padding-top:4px}
        \\.pane-card{width:fit-content;border:1px solid #2b303b;border-radius:8px;background:#0f1115;overflow:hidden;cursor:text;box-shadow:0 10px 28px rgba(0,0,0,.4)}
        \\.pane-card.active{border-color:#3fb950}
        \\.pane-hdr{padding:6px 12px;background:#181b22;border-bottom:1px solid #2b303b;font-size:12px;color:#9aa4b2;font-weight:600}
        \\.pane-card.active .pane-hdr{color:#8ce99a}
        \\.pane-body{padding:12px 14px;overflow-x:auto;min-width:calc(var(--pane-cols, 80) * 1ch)}
        \\#sink{position:fixed;opacity:0;pointer-events:none;width:1px;height:1px;left:0;top:0}
        \\</style></head><body>
        \\<header><span id="dot" class="dot"></span><span class="title">hexe · 
    );
    try appendHtmlEscaped(allocator, &out, title);
    try out.appendSlice(allocator, if (read_only)
        "</span><button id=\"inputBtn\" class=\"ro\">Read-only</button>"
    else
        "</span><button id=\"inputBtn\" class=\"on\">Input: ON</button>");
    try out.appendSlice(allocator,
        \\<button id="zoomOut">A-</button><button id="zoomIn">A+</button><button id="scope">Scope: Screen</button><button id="pause">Pause</button><a id="raw" class="btn" href="/raw" target="_blank">Static HTML</a></header>
        \\<main id="stage" tabindex="0"><div id="frame"><pre id="screen">Connecting…</pre></div></main>
        \\<textarea id="sink" autocapitalize="off" autocomplete="off" autocorrect="off" spellcheck="false"></textarea>
        \\<script>
        \\const stage=document.getElementById('stage'),frame=document.getElementById('frame'),screen=document.getElementById('screen'),dot=document.getElementById('dot'),inputBtn=document.getElementById('inputBtn'),zoomOut=document.getElementById('zoomOut'),zoomIn=document.getElementById('zoomIn'),scopeBtn=document.getElementById('scope'),pauseBtn=document.getElementById('pause'),rawLink=document.getElementById('raw'),sink=document.getElementById('sink');
        \\const authToken=new URLSearchParams(location.search).get('token')||'';
        \\let serverReadOnly=
    );
    try out.appendSlice(allocator, if (read_only) "true" else "false");
    try out.appendSlice(allocator,
        \\,scope='screen',viewTab='follow',paused=false,inputOn=!serverReadOnly,fontSize=14,etag='',activePane='',sending=false,queue=[],es=null;
        \\function authHeaders(extra){const h=Object.assign({},extra||{});if(authToken)h['X-Hexe-Token']=authToken;return h;}
        \\function setFontSize(px){fontSize=Math.max(9,Math.min(28,px));document.documentElement.style.setProperty('--term-size',fontSize+'px');}
        \\function buildQuery(isRaw){
        \\  const q=[];
        \\  if(authToken)q.push('token='+encodeURIComponent(authToken));
        \\  if(scope==='all')q.push('scope=all');
        \\  if(viewTab&&viewTab!=='follow')q.push('tab='+encodeURIComponent(viewTab));
        \\  else if(isRaw)q.push('tab=all');
        \\  return q.length?('?'+q.join('&')):'';
        \\}
        \\function updateRawLink(){rawLink.href='/raw'+buildQuery(true);}
        \\function markReadOnly(){serverReadOnly=true;inputOn=false;inputBtn.textContent='Read-only';inputBtn.className='ro';}
        \\zoomOut.onclick=()=>setFontSize(fontSize-1);
        \\zoomIn.onclick=()=>setFontSize(fontSize+1);
        \\function highlightActive(){
        \\  const cards=screen.querySelectorAll('.pane-card');
        \\  if(!cards.length)return;
        \\  if(!activePane||!screen.querySelector(`.pane-card[data-pane="${activePane}"]`))activePane=cards[0].dataset.pane||'';
        \\  cards.forEach(c=>c.classList.toggle('active',c.dataset.pane===activePane));
        \\}
        \\inputBtn.onclick=()=>{if(serverReadOnly)return;inputOn=!inputOn;inputBtn.textContent=inputOn?'Input: ON':'Input: OFF';inputBtn.classList.toggle('on',inputOn);if(inputOn)stage.focus();};
        \\scopeBtn.onclick=()=>{scope=scope==='screen'?'all':'screen';etag='';scopeBtn.textContent=scope==='all'?'Scope: Scrollback':'Scope: Screen';updateRawLink();poll();};
        \\pauseBtn.onclick=()=>{paused=!paused;pauseBtn.textContent=paused?'Resume':'Pause';dot.className=paused?'dot paused':'dot';if(!paused)poll();};
        \\stage.addEventListener('click',e=>{
        \\  const pill=e.target.closest('.tab-pill');
        \\  if(pill&&pill.dataset.tab){viewTab=pill.dataset.tab;etag='';updateRawLink();poll();if(inputOn)stage.focus();return;}
        \\  const card=e.target.closest('.pane-card');
        \\  if(card&&card.dataset.pane){activePane=card.dataset.pane;highlightActive();}
        \\  if(inputOn&&!window.getSelection().toString()){if('ontouchstart' in window)sink.focus();else stage.focus();}
        \\});
        \\function sendBytes(str){
        \\  if(!inputOn||serverReadOnly||!str)return;
        \\  queue.push(str);
        \\  flushQueue();
        \\}
        \\async function flushQueue(){
        \\  if(sending||!queue.length)return;
        \\  sending=true;
        \\  const batch=queue.splice(0,queue.length).join('');
        \\  try{
        \\    const url=activePane?('/input?pane='+encodeURIComponent(activePane)):'/input';
        \\    const res=await fetch(url,{method:'POST',headers:authHeaders(),body:batch,cache:'no-store'});
        \\    if(res.status===403)markReadOnly();
        \\    setTimeout(poll,45);
        \\  }catch(e){dot.className='dot dead';}
        \\  sending=false;
        \\  if(queue.length)flushQueue();
        \\}
        \\function mapKey(e){
        \\  if(e.metaKey)return null;
        \\  if(e.ctrlKey&&!e.altKey){
        \\    const k=e.key.toLowerCase();
        \\    if(k==='c'&&window.getSelection().toString().length>0)return null;
        \\    if(k==='v')return null;
        \\    if(k.length===1&&k>='a'&&k<='z')return String.fromCharCode(k.charCodeAt(0)-96);
        \\    if(e.key==='[')return '\x1b';
        \\    if(e.key==='\\')return '\x1c';
        \\    if(e.key===']')return '\x1d';
        \\    if(e.key===' ')return '\x00';
        \\    return null;
        \\  }
        \\  const specials={Enter:'\r',Backspace:'\x7f',Tab:'\t',Escape:'\x1b',ArrowUp:'\x1b[A',ArrowDown:'\x1b[B',ArrowRight:'\x1b[C',ArrowLeft:'\x1b[D',Home:'\x1b[H',End:'\x1b[F',Delete:'\x1b[3~',PageUp:'\x1b[5~',PageDown:'\x1b[6~'};
        \\  if(specials[e.key])return specials[e.key];
        \\  if(e.key.length===1)return e.altKey?('\x1b'+e.key):e.key;
        \\  return null;
        \\}
        \\document.addEventListener('keydown',e=>{
        \\  if(!inputOn||e.target.tagName==='BUTTON'||e.target.tagName==='A')return;
        \\  const seq=mapKey(e);
        \\  if(seq===null)return;
        \\  e.preventDefault();
        \\  sendBytes(seq);
        \\});
        \\document.addEventListener('paste',e=>{
        \\  if(!inputOn)return;
        \\  const txt=(e.clipboardData||window.clipboardData).getData('text');
        \\  if(!txt)return;
        \\  e.preventDefault();
        \\  sendBytes(txt);
        \\});
        \\sink.addEventListener('input',()=>{
        \\  if(sink.value){sendBytes(sink.value);sink.value='';}
        \\});
        \\async function poll(){
        \\  if(paused)return;
        \\  if(window.getSelection().toString().length>0)return;
        \\  try{
        \\    const url='/fragment'+buildQuery(false);
        \\    const headers=authHeaders(etag?{'If-None-Match':etag}:{});
        \\    const res=await fetch(url,{headers,cache:'no-store'});
        \\    if(res.status===304)return;
        \\    const atBottom=(window.innerHeight+window.scrollY)>=(document.body.offsetHeight-40);
        \\    const html=await res.text();
        \\    etag=res.headers.get('ETag')||'';
        \\    const cols=parseInt(res.headers.get('X-Hexe-Cols')||'0',10);
        \\    if(cols>0){screen.style.setProperty('--cols',cols);screen.classList.add('sized');frame.classList.remove('tab-mode');}
        \\    else{screen.classList.remove('sized');frame.classList.add('tab-mode');}
        \\    screen.innerHTML=html;
        \\    highlightActive();
        \\    dot.className=(res.status===410||res.status===401)?'dot dead':'dot';
        \\    if(atBottom)window.scrollTo(0,document.body.scrollHeight);
        \\  }catch(e){dot.className='dot dead';}
        \\}
        \\function connectSse(){
        \\  if(typeof EventSource==='undefined')return;
        \\  const evUrl='/events'+(authToken?('?token='+encodeURIComponent(authToken)):'');
        \\  es=new EventSource(evUrl);
        \\  es.addEventListener('update',()=>{if(!paused)poll();});
        \\}
        \\updateRawLink();
        \\stage.focus();
        \\poll();
        \\connectSse();
        \\setInterval(poll,2000);
        \\</script></body></html>
        \\
    );
    return out.toOwnedSlice(allocator);
}

fn paneLabelBuf(state: anytype, pane: anytype, buf: []u8) []const u8 {
    if (state.paneName(pane.uuid)) |name| {
        if (name.len > 0) {
            return std.fmt.bufPrint(buf, "{s} ({s})", .{ name, pane.uuid[0..8] }) catch pane.uuid[0..8];
        }
    }
    return pane.uuid[0..8];
}

fn activeTabPaneCount(state: anytype, tab_idx: usize) usize {
    if (tab_idx >= state.view.tab_views.items.len) return 0;
    var count: usize = state.view.tab_views.items[tab_idx].layout.splitCount();
    for (state.view.float_views.items) |fp| {
        if (floatVisibleOnTab(state, fp, tab_idx)) count += 1;
    }
    return count;
}

fn isFloatPane(state: anytype, pane: anytype) bool {
    for (state.view.float_views.items) |fp| {
        if (fp == pane) return true;
    }
    return false;
}

fn sessionPaneCount(state: anytype) usize {
    var count: usize = 0;
    for (state.view.tab_views.items) |*tv| {
        count += tv.layout.splitCount();
    }
    count += state.view.float_views.items.len;
    return count;
}

fn targetLabelBuf(state: anytype, target: ServeTarget, buf: []u8) []const u8 {
    return switch (target) {
        .pane => |uuid| blk: {
            if (state.findPaneByUuid(uuid)) |pane| {
                var pbuf: [96]u8 = undefined;
                const kind: []const u8 = if (isFloatPane(state, pane)) "float" else "pane";
                const lbl = paneLabelBuf(state, pane, &pbuf);
                break :blk std.fmt.bufPrint(buf, "{s} {s}", .{ kind, lbl }) catch lbl;
            }
            break :blk uuid[0..8];
        },
        .tab => |tab_idx| blk: {
            const tab_name = state.runtime.tabName(tab_idx) orelse "tab";
            const n = activeTabPaneCount(state, tab_idx);
            break :blk std.fmt.bufPrint(buf, "tab {s} ({d} panes)", .{ tab_name, n }) catch tab_name;
        },
        .session => blk: {
            const sname = state.runtime.sessionName();
            const t = state.view.tab_views.items.len;
            const p = sessionPaneCount(state);
            break :blk std.fmt.bufPrint(buf, "session {s} ({d} tabs, {d} panes)", .{ sname, t, p }) catch sname;
        },
    };
}

pub fn openServePrompt(state: anytype, target: ServeTarget) void {
    state.html_serve_target = target;
    var label_buf: [112]u8 = undefined;
    var sub_buf: [160]u8 = undefined;
    const label = targetLabelBuf(state, target, &label_buf);
    const sub = std.fmt.bufPrint(&sub_buf, "Target: {s}  ·  Empty = 0.0.0.0:{d}", .{ label, DEFAULT_PORT }) catch label;
    var placeholder_buf: [32]u8 = undefined;
    const placeholder = std.fmt.bufPrint(&placeholder_buf, "0.0.0.0:{d}", .{DEFAULT_PORT}) catch "0.0.0.0:43983";
    _ = state.showInputWithOptions(.html_serve_input, "Serve HTML — IP & port", .{
        .subtitle = sub,
        .placeholder = placeholder,
        .hint = "Enter start (empty = default) · Ctrl+U clear · Esc cancel",
    });
}

pub fn openServeMenuOrPrompt(state: anytype, pane: anytype) void {
    const tab_idx = state.activeTabIndex();
    const tab_name = state.runtime.tabName(tab_idx) orelse "tab";
    const tab_panes = activeTabPaneCount(state, tab_idx);
    const sname = state.runtime.sessionName();
    const stabs = state.view.tab_views.items.len;
    const spanes = sessionPaneCount(state);

    var pbuf: [96]u8 = undefined;
    const plbl = paneLabelBuf(state, pane, &pbuf);
    const kind: []const u8 = if (isFloatPane(state, pane)) "float" else "split";

    if (!state.html_server.isRunning()) {
        state.html_serve_target = .{ .pane = pane.uuid };
        var opt0_buf: [128]u8 = undefined;
        var opt1_buf: [128]u8 = undefined;
        var opt2_buf: [128]u8 = undefined;
        const opt0 = std.fmt.bufPrint(&opt0_buf, "Focused {s}: {s}", .{ kind, plbl }) catch "Focused pane";
        const opt1 = std.fmt.bufPrint(&opt1_buf, "Whole tab: {s} ({d} panes)", .{ tab_name, tab_panes }) catch "Whole active tab";
        const opt2 = std.fmt.bufPrint(&opt2_buf, "Whole session: {s} ({d} tabs, {d} panes)", .{ sname, stabs, spanes }) catch "Whole session";
        const items = [_][]const u8{ opt0, opt1, opt2 };
        _ = state.showPickerWithOptions(.html_serve_scope, &items, .{
            .title = "Serve HTML — choose target",
            .hint = "↑↓ move · Enter confirm · Esc cancel",
        });
        return;
    }

    state.html_serve_target = .{ .pane = pane.uuid };
    var url_buf: [128]u8 = undefined;
    const url = state.html_server.formatUrl(&url_buf);
    var title_buf: [192]u8 = undefined;
    const title = std.fmt.bufPrint(&title_buf, "HTML server ({s})", .{url}) catch "HTML preview server";

    var sw_pane_buf: [128]u8 = undefined;
    var sw_tab_buf: [128]u8 = undefined;
    var sw_sess_buf: [128]u8 = undefined;
    const sw_pane = std.fmt.bufPrint(&sw_pane_buf, "Serve focused {s}: {s}", .{ kind, plbl }) catch "Serve focused pane";
    const sw_tab = std.fmt.bufPrint(&sw_tab_buf, "Serve whole tab: {s} ({d} panes)", .{ tab_name, tab_panes }) catch "Serve whole tab";
    const sw_sess = std.fmt.bufPrint(&sw_sess_buf, "Serve whole session: {s} ({d} tabs, {d} panes)", .{ sname, stabs, spanes }) catch "Serve whole session";
    const ro_label: []const u8 = if (state.html_server.read_only)
        "Read-only: ON (switch to interactive)"
    else
        "Read-only: OFF (block remote input)";
    const items = [_][]const u8{
        "Stop HTML server",
        sw_pane,
        sw_tab,
        sw_sess,
        ro_label,
        "Change IP / port...",
    };
    _ = state.showPickerWithOptions(.html_serve_menu, &items, .{
        .title = title,
        .hint = "↑↓ move · Enter select · Esc cancel",
    });
}

pub fn handleScopeResult(state: anytype, selected: ?usize) void {
    const choice = selected orelse {
        state.html_serve_target = null;
        return;
    };
    const pane_target = state.html_serve_target orelse {
        return;
    };
    const target: ServeTarget = switch (choice) {
        0 => pane_target,
        1 => .{ .tab = state.activeTabIndex() },
        2 => .session,
        else => {
            state.html_serve_target = null;
            return;
        },
    };
    openServePrompt(state, target);
}

pub fn startFromInput(state: anytype, target: ServeTarget, raw_addr: []const u8) bool {
    return startFromInputWithOptions(state, target, raw_addr, .{});
}

pub fn startFromInputWithOptions(state: anytype, target: ServeTarget, raw_addr: []const u8, opts: StartOptions) bool {
    const spec = parseBindAddress(raw_addr) catch {
        state.notifications.showFor("Invalid address (use ip:port, port, or empty)", 3000);
        state.needs_render = true;
        return false;
    };

    state.html_server.startWithOptions(state.allocator, spec, target, opts) catch |err| {
        var err_buf: [96]u8 = undefined;
        const msg = std.fmt.bufPrint(&err_buf, "HTML server bind failed: {s}", .{@errorName(err)}) catch "HTML server bind failed";
        state.notifications.showFor(msg, 3500);
        state.needs_render = true;
        return false;
    };

    var url_buf: [128]u8 = undefined;
    var msg_buf: [192]u8 = undefined;
    const url = state.html_server.formatUrl(&url_buf);
    const msg = std.fmt.bufPrint(&msg_buf, "Serving HTML at {s}", .{url}) catch url;
    state.notifications.showFor(msg, 5000);
    state.needs_render = true;
    return true;
}

pub fn handleInputResult(state: anytype, raw_opt: ?[]const u8, cancelled: bool) void {
    const target = state.html_serve_target;
    state.html_serve_target = null;
    if (cancelled) return;
    const raw = raw_opt orelse return;
    const tgt = target orelse return;
    _ = startFromInput(state, tgt, raw);
}

pub fn handleMenuResult(state: anytype, selected: ?usize) void {
    const choice = selected orelse {
        state.html_serve_target = null;
        return;
    };
    const pane_target = state.html_serve_target;

    switch (choice) {
        0 => {
            state.html_server.stop(state.allocator);
            state.html_serve_target = null;
            state.notifications.showFor("HTML server stopped", 2000);
            state.needs_render = true;
        },
        1 => {
            if (pane_target) |tgt| {
                state.html_server.setTarget(tgt);
                var url_buf: [128]u8 = undefined;
                var msg_buf: [192]u8 = undefined;
                const url = state.html_server.formatUrl(&url_buf);
                const msg = std.fmt.bufPrint(&msg_buf, "Serving focused pane at {s}", .{url}) catch url;
                state.notifications.showFor(msg, 4000);
                state.needs_render = true;
            }
            state.html_serve_target = null;
        },
        2 => {
            const tab_tgt: ServeTarget = .{ .tab = state.activeTabIndex() };
            state.html_server.setTarget(tab_tgt);
            var url_buf: [128]u8 = undefined;
            var msg_buf: [192]u8 = undefined;
            const url = state.html_server.formatUrl(&url_buf);
            const msg = std.fmt.bufPrint(&msg_buf, "Serving whole tab at {s}", .{url}) catch url;
            state.notifications.showFor(msg, 4000);
            state.needs_render = true;
            state.html_serve_target = null;
        },
        3 => {
            state.html_server.setTarget(.session);
            var url_buf: [128]u8 = undefined;
            var msg_buf: [192]u8 = undefined;
            const url = state.html_server.formatUrl(&url_buf);
            const msg = std.fmt.bufPrint(&msg_buf, "Serving whole session at {s}", .{url}) catch url;
            state.notifications.showFor(msg, 4000);
            state.needs_render = true;
            state.html_serve_target = null;
        },
        4 => {
            state.html_server.read_only = !state.html_server.read_only;
            state.notifications.showFor(
                if (state.html_server.read_only) "HTML server is now read-only" else "HTML server input enabled",
                2500,
            );
            state.needs_render = true;
            state.html_serve_target = null;
        },
        5 => {
            const current = state.html_server.target orelse pane_target orelse return;
            openServePrompt(state, current);
        },
        else => state.html_serve_target = null,
    }
}

test "parseBindAddress handles defaults, ports, hosts, and invalid values" {
    const empty = try parseBindAddress("");
    try std.testing.expectEqual(DEFAULT_IP, empty.ip);
    try std.testing.expectEqual(DEFAULT_PORT, empty.port);
    try std.testing.expect(empty.fallback_ephemeral);

    const port_only = try parseBindAddress("8080");
    try std.testing.expectEqual(DEFAULT_IP, port_only.ip);
    try std.testing.expectEqual(@as(u16, 8080), port_only.port);
    try std.testing.expect(!port_only.fallback_ephemeral);

    const colon_port = try parseBindAddress(":9090");
    try std.testing.expectEqual(DEFAULT_IP, colon_port.ip);
    try std.testing.expectEqual(@as(u16, 9090), colon_port.port);

    const host_only = try parseBindAddress("127.0.0.1");
    try std.testing.expectEqual([4]u8{ 127, 0, 0, 1 }, host_only.ip);
    try std.testing.expectEqual(DEFAULT_PORT, host_only.port);
    try std.testing.expect(host_only.fallback_ephemeral);

    const localhost = try parseBindAddress("http://localhost:4000/");
    try std.testing.expectEqual([4]u8{ 127, 0, 0, 1 }, localhost.ip);
    try std.testing.expectEqual(@as(u16, 4000), localhost.port);
    try std.testing.expect(!localhost.fallback_ephemeral);

    try std.testing.expectError(error.InvalidAddress, parseBindAddress("999.0.0.1:80"));
    try std.testing.expectError(error.InvalidAddress, parseBindAddress("127.0.0.1:99999"));
}

test "HtmlServer serves pane, multi-pane tab, ETag 304, POST input, and health" {
    const alloc = std.testing.allocator;
    const uuid1 = "0123456789abcdef0123456789abcdef".*;
    const uuid2 = "fedcba9876543210fedcba9876543210".*;

    var vt1: core.vt.VT = .{};
    try vt1.init(alloc, 40, 6);
    defer vt1.deinit();
    try vt1.feed("\x1b[32mhello\x1b[0m world\r\n");

    var vt2: core.vt.VT = .{};
    try vt2.init(alloc, 40, 6);
    defer vt2.deinit();
    try vt2.feed("second pane\r\n");

    const Capture = struct {
        last_uuid: [32]u8 = @splat(0),
        buf: std.ArrayList(u8) = .empty,
        alloc: std.mem.Allocator,

        fn write(raw: ?*anyopaque, uuid: [32]u8, data: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(raw orelse return false));
            self.last_uuid = uuid;
            self.buf.appendSlice(self.alloc, data) catch return false;
            return true;
        }
    };
    var cap: Capture = .{ .alloc = alloc };
    defer cap.buf.deinit(alloc);
    const sink: InputSink = .{ .ctx = &cap, .write_fn = Capture.write };

    var srv: HtmlServer = .{};
    defer srv.deinit(alloc);
    try srv.start(alloc, .{ .ip = .{ 127, 0, 0, 1 }, .port = 0 }, .{ .pane = uuid1 });
    try std.testing.expect(srv.bind_port > 0);

    const fetch = struct {
        fn run(s: *HtmlServer, title: []const u8, srcs: []const RenderSource, sk: InputSink, req: []const u8) ![]u8 {
            const cfd = try core.compat.socketFd(posix.AF.INET, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0);
            defer core.compat.closeFd(cfd);
            const addr = makeSockaddrIn(.{ 127, 0, 0, 1 }, s.bind_port);
            try core.compat.connectFd(cfd, @ptrCast(&addr), @sizeOf(posix.sockaddr.in));
            _ = try core.compat.writeFd(cfd, req);

            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(alloc);
            var buf: [4096]u8 = undefined;
            var attempts: usize = 0;
            while (attempts < 40) : (attempts += 1) {
                s.serviceWithSources(alloc, title, srcs, sk);
                var pfd = [1]posix.pollfd{.{ .fd = cfd, .events = posix.POLL.IN, .revents = 0 }};
                const ready = posix.poll(&pfd, 10) catch 0;
                if (ready > 0) {
                    const n = core.compat.readFd(cfd, &buf) catch break;
                    if (n == 0) break;
                    try out.appendSlice(alloc, buf[0..n]);
                }
            }
            return out.toOwnedSlice(alloc);
        }
    }.run;

    const one = [_]RenderSource{.{ .uuid = uuid1, .label = "demo", .vt = &vt1 }};
    const tok = &srv.token;

    // Unauthenticated request must be rejected with 401; /health stays open without leaking token.
    const unauth = try fetch(&srv, "demo", &one, sink, "GET /fragment HTTP/1.1\r\nHost: localhost\r\n\r\n");
    defer alloc.free(unauth);
    try std.testing.expect(std.mem.indexOf(u8, unauth, "401 Unauthorized") != null);

    const health = try fetch(&srv, "demo", &one, sink, "GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n");
    defer alloc.free(health);
    try std.testing.expect(std.mem.indexOf(u8, health, "200 OK") != null);
    try std.testing.expect(std.mem.indexOf(u8, health, "\"auth_required\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, health, tok) == null);

    const root_req = try std.fmt.allocPrint(alloc, "GET /?token={s} HTTP/1.1\r\nHost: localhost\r\n\r\n", .{tok});
    defer alloc.free(root_req);
    const root = try fetch(&srv, "demo", &one, sink, root_req);
    defer alloc.free(root);
    try std.testing.expect(std.mem.indexOf(u8, root, "200 OK") != null);
    try std.testing.expect(std.mem.indexOf(u8, root, "Input: ON") != null);

    const frag_req = try std.fmt.allocPrint(alloc, "GET /fragment HTTP/1.1\r\nHost: localhost\r\nX-Hexe-Token: {s}\r\n\r\n", .{tok});
    defer alloc.free(frag_req);
    const frag = try fetch(&srv, "demo", &one, sink, frag_req);
    defer alloc.free(frag);
    try std.testing.expect(std.mem.indexOf(u8, frag, "hello") != null);

    const etag_start = std.mem.indexOf(u8, frag, "ETag: ").? + "ETag: ".len;
    const etag_end = std.mem.indexOfPos(u8, frag, etag_start, "\r\n").?;
    const etag = frag[etag_start..etag_end];
    const cond_req = try std.fmt.allocPrint(alloc, "GET /fragment HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer {s}\r\nIf-None-Match: {s}\r\n\r\n", .{ tok, etag });
    defer alloc.free(cond_req);
    const not_mod = try fetch(&srv, "demo", &one, sink, cond_req);
    defer alloc.free(not_mod);
    try std.testing.expect(std.mem.indexOf(u8, not_mod, "304 Not Modified") != null);

    const post_ok_req = try std.fmt.allocPrint(alloc, "POST /input HTTP/1.1\r\nHost: localhost\r\nX-Hexe-Token: {s}\r\nContent-Length: 4\r\n\r\nls\r\n", .{tok});
    defer alloc.free(post_ok_req);
    const post_ok = try fetch(&srv, "demo", &one, sink, post_ok_req);
    defer alloc.free(post_ok);
    try std.testing.expect(std.mem.indexOf(u8, post_ok, "204 No Content") != null);
    try std.testing.expectEqualStrings("ls\r\n", cap.buf.items);
    try std.testing.expectEqualSlices(u8, &uuid1, &cap.last_uuid);

    // Server-side read_only blocks both /input and /api/pane/<uuid>/input with 403.
    srv.read_only = true;
    const post_ro = try fetch(&srv, "demo", &one, sink, post_ok_req);
    defer alloc.free(post_ro);
    try std.testing.expect(std.mem.indexOf(u8, post_ro, "403 Forbidden") != null);
    srv.read_only = false;

    // Structured JSON API: /api/panes, /api/pane/<uuid>/read, /api/pane/<uuid>/input.
    const api_panes_req = try std.fmt.allocPrint(alloc, "GET /api/panes HTTP/1.1\r\nHost: localhost\r\nX-Hexe-Token: {s}\r\n\r\n", .{tok});
    defer alloc.free(api_panes_req);
    const api_panes = try fetch(&srv, "demo", &one, sink, api_panes_req);
    defer alloc.free(api_panes);
    try std.testing.expect(std.mem.indexOf(u8, api_panes, &uuid1) != null);
    try std.testing.expect(std.mem.indexOf(u8, api_panes, "\"cols\":40") != null);

    const api_read_req = try std.fmt.allocPrint(alloc, "GET /api/pane/{s}/read?mode=lines&n=5 HTTP/1.1\r\nHost: localhost\r\nX-Hexe-Token: {s}\r\n\r\n", .{ &uuid1, tok });
    defer alloc.free(api_read_req);
    const api_read = try fetch(&srv, "demo", &one, sink, api_read_req);
    defer alloc.free(api_read);
    try std.testing.expect(std.mem.indexOf(u8, api_read, "hello world") != null);

    // password_mode masks both HTML and JSON read output.
    vt1.terminal.flags.password_input = true;
    const masked_frag = try fetch(&srv, "demo", &one, sink, frag_req);
    defer alloc.free(masked_frag);
    try std.testing.expect(std.mem.indexOf(u8, masked_frag, "[hidden: password input]") != null);
    try std.testing.expect(std.mem.indexOf(u8, masked_frag, "hello") == null);
    const masked_api = try fetch(&srv, "demo", &one, sink, api_read_req);
    defer alloc.free(masked_api);
    try std.testing.expect(std.mem.indexOf(u8, masked_api, "[hidden: password input]") != null);
    try std.testing.expect(std.mem.indexOf(u8, masked_api, "hello") == null);
    vt1.terminal.flags.password_input = false;

    // SSE /events pushes event: update when pane output changes.
    {
        const sse_fd = try core.compat.socketFd(posix.AF.INET, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0);
        defer core.compat.closeFd(sse_fd);
        const addr = makeSockaddrIn(.{ 127, 0, 0, 1 }, srv.bind_port);
        try core.compat.connectFd(sse_fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.in));
        const sse_req = try std.fmt.allocPrint(alloc, "GET /events?token={s} HTTP/1.1\r\nHost: localhost\r\n\r\n", .{tok});
        defer alloc.free(sse_req);
        _ = try core.compat.writeFd(sse_fd, sse_req);

        var sse_buf: std.ArrayList(u8) = .empty;
        defer sse_buf.deinit(alloc);
        var tmp: [1024]u8 = undefined;
        for (0..10) |_| {
            srv.serviceWithSources(alloc, "demo", &one, sink);
            var pfd = [1]posix.pollfd{.{ .fd = sse_fd, .events = posix.POLL.IN, .revents = 0 }};
            if ((posix.poll(&pfd, 10) catch 0) > 0) {
                const n = core.compat.readFd(sse_fd, &tmp) catch break;
                if (n > 0) try sse_buf.appendSlice(alloc, tmp[0..n]);
            }
            if (std.mem.indexOf(u8, sse_buf.items, "retry:") != null) break;
        }
        try std.testing.expect(std.mem.indexOf(u8, sse_buf.items, "text/event-stream") != null);

        try vt1.feed("sse_tick\r\n");
        for (0..10) |_| {
            srv.serviceWithSources(alloc, "demo", &one, sink);
            var pfd = [1]posix.pollfd{.{ .fd = sse_fd, .events = posix.POLL.IN, .revents = 0 }};
            if ((posix.poll(&pfd, 10) catch 0) > 0) {
                const n = core.compat.readFd(sse_fd, &tmp) catch break;
                if (n > 0) try sse_buf.appendSlice(alloc, tmp[0..n]);
            }
            if (std.mem.indexOf(u8, sse_buf.items, "event: update") != null) break;
        }
        try std.testing.expect(std.mem.indexOf(u8, sse_buf.items, "event: update") != null);
    }

    const post_bad_req = try std.fmt.allocPrint(alloc, "POST /input?pane=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa HTTP/1.1\r\nHost: localhost\r\nX-Hexe-Token: {s}\r\nContent-Length: 1\r\n\r\nx", .{tok});
    defer alloc.free(post_bad_req);
    const post_bad = try fetch(&srv, "demo", &one, sink, post_bad_req);
    defer alloc.free(post_bad);
    try std.testing.expect(std.mem.indexOf(u8, post_bad, "404 Not Found") != null);

    const two = [_]RenderSource{
        .{ .uuid = uuid1, .label = "left", .vt = &vt1, .tab_idx = 0 },
        .{ .uuid = uuid2, .label = "right", .vt = &vt2, .tab_idx = 1 },
    };
    srv.setTarget(.{ .tab = 0 });
    const post_p2_req = try std.fmt.allocPrint(alloc, "POST /api/pane/{s}/input HTTP/1.1\r\nHost: localhost\r\nX-Hexe-Token: {s}\r\nContent-Length: 2\r\n\r\nhi", .{ &uuid2, tok });
    defer alloc.free(post_p2_req);
    const post_p2 = try fetch(&srv, "tab: main", &two, sink, post_p2_req);
    defer alloc.free(post_p2);
    try std.testing.expect(std.mem.indexOf(u8, post_p2, "204 No Content") != null);
    try std.testing.expectEqualSlices(u8, &uuid2, &cap.last_uuid);
    try std.testing.expectEqualStrings("ls\r\nhi", cap.buf.items);

    const tabs = [_]TabMeta{
        .{ .idx = 0, .name = "code", .active = true },
        .{ .idx = 1, .name = "logs", .active = false },
    };
    srv.setTarget(.session);
    const sess_frag = try formatSessionHtmlAlloc(alloc, &two, &tabs, .follow, false, true);
    defer alloc.free(sess_frag);
    try std.testing.expect(std.mem.indexOf(u8, sess_frag, "session-tabs") != null);
    try std.testing.expect(std.mem.indexOf(u8, sess_frag, "1: code") != null);
    try std.testing.expect(std.mem.indexOf(u8, sess_frag, "2: logs") != null);
    try std.testing.expect(std.mem.indexOf(u8, sess_frag, "hello") != null);
    try std.testing.expect(std.mem.indexOf(u8, sess_frag, "second pane") == null);

    const sess_tab1 = try formatSessionHtmlAlloc(alloc, &two, &tabs, .{ .index = 1 }, false, true);
    defer alloc.free(sess_tab1);
    try std.testing.expect(std.mem.indexOf(u8, sess_tab1, "second pane") != null);
    try std.testing.expect(std.mem.indexOf(u8, sess_tab1, "hello") == null);

    const sess_all = try formatSessionHtmlAlloc(alloc, &two, &tabs, .all, false, false);
    defer alloc.free(sess_all);
    try std.testing.expect(std.mem.indexOf(u8, sess_all, "hello") != null);
    try std.testing.expect(std.mem.indexOf(u8, sess_all, "second pane") != null);
}
