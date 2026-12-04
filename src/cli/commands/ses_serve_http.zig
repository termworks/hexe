const std = @import("std");
const posix = std.posix;
const core = @import("core");
const com = @import("com.zig");
const shared = @import("shared.zig");
const cli_ui = core.cli_ui;

const MAX_CONNS = 16;
const MAX_REQ_BYTES = 16 * 1024;
const MAX_SSE_BUF_BYTES = 64 * 1024;
const CONN_TIMEOUT_MS: i64 = 5_000;
const SSE_POLL_INTERVAL_MS: i64 = 400;
const SSE_KEEPALIVE_MS: i64 = 15_000;

pub const DEFAULT_IP: [4]u8 = .{ 127, 0, 0, 1 };
pub const DEFAULT_PORT: u16 = 43983;

pub const ServeHttpArgs = struct {
    bind: []const u8 = "",
    session_filter: []const u8 = "",
    read_only: bool = false,
    no_auth: bool = false,
};

pub const BindSpec = struct {
    ip: [4]u8 = DEFAULT_IP,
    port: u16 = DEFAULT_PORT,
    fallback_ephemeral: bool = false,
};

var stop_requested = std.atomic.Value(bool).init(false);

fn handleStopSignal(_: posix.SIG) callconv(.c) void {
    stop_requested.store(true, .release);
}

pub fn parseBindAddress(raw: []const u8) !BindSpec {
    var s = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.startsWith(u8, s, "http://")) s = s["http://".len..];
    if (std.mem.indexOfScalar(u8, s, '/')) |slash| s = s[0..slash];
    if (s.len == 0) {
        return .{ .ip = DEFAULT_IP, .port = DEFAULT_PORT, .fallback_ephemeral = true };
    }
    if (s[0] == ':') {
        const port = std.fmt.parseInt(u16, s[1..], 10) catch return error.InvalidAddress;
        return .{ .ip = .{ 0, 0, 0, 0 }, .port = port, .fallback_ephemeral = false };
    }
    if (std.mem.indexOfScalar(u8, s, ':')) |colon| {
        const host = s[0..colon];
        const port = std.fmt.parseInt(u16, s[colon + 1 ..], 10) catch return error.InvalidAddress;
        const ip = try parseIpv4Host(host);
        return .{ .ip = ip, .port = port, .fallback_ephemeral = false };
    }
    if (std.fmt.parseInt(u16, s, 10)) |port| {
        return .{ .ip = DEFAULT_IP, .port = port, .fallback_ephemeral = false };
    } else |_| {}
    const ip = try parseIpv4Host(s);
    return .{ .ip = ip, .port = DEFAULT_PORT, .fallback_ephemeral = true };
}

fn parseIpv4Host(host: []const u8) ![4]u8 {
    if (host.len == 0 or std.mem.eql(u8, host, "*")) return .{ 0, 0, 0, 0 };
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

const PaneInfo = struct {
    uuid: [32]u8,
    label: []u8,
    session_name: []u8,
    attached: bool,

    fn deinit(self: *PaneInfo, allocator: std.mem.Allocator) void {
        allocator.free(self.label);
        allocator.free(self.session_name);
    }
};

fn freePaneList(allocator: std.mem.Allocator, list: *std.ArrayList(PaneInfo)) void {
    for (list.items) |*item| item.deinit(allocator);
    list.deinit(allocator);
}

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

const Server = struct {
    allocator: std.mem.Allocator,
    fd: posix.socket_t = -1,
    bind_ip: [4]u8 = DEFAULT_IP,
    bind_port: u16 = 0,
    token: [32]u8 = @splat('0'),
    auth_enabled: bool = true,
    read_only: bool = false,
    session_filter: []const u8 = "",
    last_sse_hash: u64 = 0,
    sse_seq: u64 = 0,
    last_sse_check_ms: i64 = 0,
    conns: [MAX_CONNS]Conn = @splat(.{}),

    fn deinit(self: *Server) void {
        for (&self.conns) |*c| c.close(self.allocator);
        if (self.fd >= 0) {
            core.compat.closeFd(self.fd);
            self.fd = -1;
        }
    }

    fn formatBaseUrl(self: *const Server, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "http://{d}.{d}.{d}.{d}:{d}", .{
            self.bind_ip[0], self.bind_ip[1], self.bind_ip[2], self.bind_ip[3], self.bind_port,
        }) catch "http://127.0.0.1";
    }

    fn formatUrl(self: *const Server, buf: []u8) []const u8 {
        if (self.auth_enabled) {
            return std.fmt.bufPrint(buf, "http://{d}.{d}.{d}.{d}:{d}/?token={s}", .{
                self.bind_ip[0], self.bind_ip[1], self.bind_ip[2], self.bind_ip[3], self.bind_port, &self.token,
            }) catch self.formatBaseUrl(buf);
        }
        return self.formatBaseUrl(buf);
    }

    fn hasSseConns(self: *const Server) bool {
        for (&self.conns) |*c| {
            if (c.active() and c.sse) return true;
        }
        return false;
    }

    fn isAuthorized(self: *const Server, headers: []const u8, query: []const u8) bool {
        if (!self.auth_enabled) return true;
        if (queryParam(query, "token")) |tok| {
            if (tokensEqual(&self.token, tok)) return true;
        }
        if (headerValue(headers, "x-hexe-token")) |tok| {
            if (tokensEqual(&self.token, tok)) return true;
        }
        if (headerValue(headers, "authorization")) |auth| {
            if (auth.len > 7 and std.ascii.eqlIgnoreCase(auth[0..7], "Bearer ")) {
                const tok = std.mem.trim(u8, auth[7..], " \t");
                if (tokensEqual(&self.token, tok)) return true;
            }
        }
        return false;
    }

    fn acceptPending(self: *Server, now: i64) void {
        var i: usize = 0;
        while (i < 8) : (i += 1) {
            const client_fd = core.compat.acceptFd(
                self.fd,
                null,
                null,
                posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC,
            ) catch |err| switch (err) {
                error.WouldBlock => break,
                else => break,
            };
            var placed = false;
            for (&self.conns) |*c| {
                if (!c.active()) {
                    c.* = .{
                        .fd = client_fd,
                        .started_ms = now,
                        .last_activity_ms = now,
                    };
                    placed = true;
                    break;
                }
            }
            if (!placed) core.compat.closeFd(client_fd);
        }
    }

    fn serviceConns(self: *Server, now: i64) void {
        for (&self.conns) |*c| {
            if (!c.active()) continue;
            if (!c.sse and now - c.started_ms > CONN_TIMEOUT_MS) {
                c.close(self.allocator);
                continue;
            }
            if (c.sse) {
                var probe: [64]u8 = undefined;
                const rn = posix.read(c.fd, &probe) catch |err| switch (err) {
                    error.WouldBlock => null,
                    else => {
                        c.close(self.allocator);
                        continue;
                    },
                };
                if (rn) |n| {
                    if (n == 0) {
                        c.close(self.allocator);
                        continue;
                    }
                }
                if (now - c.last_activity_ms >= SSE_KEEPALIVE_MS and c.out.items.len < MAX_SSE_BUF_BYTES) {
                    c.out.appendSlice(self.allocator, ": keepalive\n\n") catch {};
                    c.last_activity_ms = now;
                }
                self.flushOut(c);
                continue;
            }

            if (!c.replying) {
                var buf: [4096]u8 = undefined;
                var closed = false;
                while (true) {
                    const n = posix.read(c.fd, &buf) catch |err| switch (err) {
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
                    if (c.req.items.len + n > MAX_REQ_BYTES) {
                        closed = true;
                        break;
                    }
                    c.req.appendSlice(self.allocator, buf[0..n]) catch {
                        closed = true;
                        break;
                    };
                }
                if (closed and c.req.items.len == 0) {
                    c.close(self.allocator);
                    continue;
                }
                if (requestComplete(c.req.items)) |split| {
                    self.buildResponse(c, split) catch {
                        c.close(self.allocator);
                        continue;
                    };
                    c.replying = true;
                } else if (closed) {
                    c.close(self.allocator);
                    continue;
                }
            }

            if (c.replying) {
                self.flushOut(c);
            }
        }
    }

    fn flushOut(self: *Server, c: *Conn) void {
        while (c.out_sent < c.out.items.len) {
            const wrote = core.compat.writeFd(c.fd, c.out.items[c.out_sent..]) catch |err| switch (err) {
                error.WouldBlock => return,
                else => {
                    c.close(self.allocator);
                    return;
                },
            };
            if (wrote == 0) {
                c.close(self.allocator);
                return;
            }
            c.out_sent += wrote;
        }
        if (c.sse) {
            c.out.clearRetainingCapacity();
            c.out_sent = 0;
        } else {
            c.close(self.allocator);
        }
    }

    fn tickSse(self: *Server, now: i64) void {
        if (!self.hasSseConns()) return;
        if (now - self.last_sse_check_ms < SSE_POLL_INTERVAL_MS) return;
        self.last_sse_check_ms = now;

        var panes = discoverPanes(self.allocator, self.session_filter) catch return;
        defer freePaneList(self.allocator, &panes);

        const hash = computePanesHash(self.allocator, panes.items);
        if (self.last_sse_hash == 0) {
            self.last_sse_hash = hash;
            return;
        }
        if (hash == self.last_sse_hash) return;
        self.last_sse_hash = hash;
        self.sse_seq += 1;

        var ev_buf: [128]u8 = undefined;
        const ev = std.fmt.bufPrint(&ev_buf, "id: {d}\nevent: update\ndata: {{\"seq\":{d}}}\n\n", .{
            self.sse_seq, self.sse_seq,
        }) catch return;

        for (&self.conns) |*c| {
            if (!c.active() or !c.sse) continue;
            if (c.out.items.len + ev.len > MAX_SSE_BUF_BYTES) {
                c.close(self.allocator);
                continue;
            }
            c.out.appendSlice(self.allocator, ev) catch {
                c.close(self.allocator);
                continue;
            };
            c.last_activity_ms = now;
            self.flushOut(c);
        }
    }

    fn buildResponse(self: *Server, c: *Conn, split: RequestSplit) !void {
        const headers = c.req.items[0..split.header_end];
        const body = c.req.items[split.body_start .. split.body_start + split.content_length];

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
            var panes = discoverPanes(self.allocator, self.session_filter) catch std.ArrayList(PaneInfo).empty;
            defer freePaneList(self.allocator, &panes);
            var url_buf: [64]u8 = undefined;
            const url = self.formatBaseUrl(&url_buf);
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(self.allocator);
            try out.appendSlice(self.allocator, "{\"running\":true,\"mode\":\"session\",\"session\":");
            try core.prompt_marks.appendJsonString(self.allocator, &out, self.session_filter);
            var tail_buf: [256]u8 = undefined;
            const tail = std.fmt.bufPrint(&tail_buf, ",\"panes\":{d},\"alive\":{s},\"auth_required\":{s},\"read_only\":{s},\"url\":\"{s}\"}}\n", .{
                panes.items.len,
                if (panes.items.len > 0) "true" else "false",
                if (self.auth_enabled) "true" else "false",
                if (self.read_only) "true" else "false",
                url,
            }) catch "}\n";
            try out.appendSlice(self.allocator, tail);
            try appendHttpResponse(self.allocator, &c.out, "200 OK", "application/json; charset=utf-8", null, out.items, head_only);
            return;
        }

        if (!self.isAuthorized(headers, query)) {
            try appendHttpResponse(self.allocator, &c.out, "401 Unauthorized", "text/plain; charset=utf-8", null, "Unauthorized\n", head_only);
            return;
        }

        if (std.mem.eql(u8, method, "POST") and std.mem.eql(u8, path, "/input")) {
            if (self.read_only) {
                try appendHttpResponse(self.allocator, &c.out, "403 Forbidden", "text/plain; charset=utf-8", null, "Read-only mode\n", false);
                return;
            }
            var panes = discoverPanes(self.allocator, self.session_filter) catch std.ArrayList(PaneInfo).empty;
            defer freePaneList(self.allocator, &panes);
            const target_uuid = resolveInputUuid(panes.items, query) orelse {
                try appendHttpResponse(self.allocator, &c.out, "404 Not Found", "text/plain; charset=utf-8", null, "Unknown pane\n", false);
                return;
            };
            if (body.len > 0) {
                com.sesSendPane(self.allocator, target_uuid, body) catch {
                    try appendHttpResponse(self.allocator, &c.out, "410 Gone", "text/plain; charset=utf-8", null, "Pane unavailable\n", false);
                    return;
                };
            }
            try appendHttpResponse(self.allocator, &c.out, "204 No Content", "text/plain; charset=utf-8", null, "", true);
            return;
        }

        if (std.mem.eql(u8, method, "POST") and std.mem.startsWith(u8, path, "/api/pane/") and std.mem.endsWith(u8, path, "/input")) {
            if (self.read_only) {
                try appendHttpResponse(self.allocator, &c.out, "403 Forbidden", "application/json; charset=utf-8", null, "{\"error\":\"read_only\"}\n", false);
                return;
            }
            const uuid_str = path["/api/pane/".len .. path.len - "/input".len];
            var panes = discoverPanes(self.allocator, self.session_filter) catch std.ArrayList(PaneInfo).empty;
            defer freePaneList(self.allocator, &panes);
            const target_uuid = findPaneUuid(panes.items, uuid_str) orelse {
                try appendHttpResponse(self.allocator, &c.out, "404 Not Found", "application/json; charset=utf-8", null, "{\"error\":\"pane_not_found\"}\n", false);
                return;
            };
            if (body.len > 0) {
                com.sesSendPane(self.allocator, target_uuid, body) catch {
                    try appendHttpResponse(self.allocator, &c.out, "410 Gone", "application/json; charset=utf-8", null, "{\"error\":\"pane_closed\"}\n", false);
                    return;
                };
            }
            try appendHttpResponse(self.allocator, &c.out, "204 No Content", "text/plain; charset=utf-8", null, "", true);
            return;
        }

        if (!std.mem.eql(u8, method, "GET") and !head_only) {
            try appendHttpResponse(self.allocator, &c.out, "405 Method Not Allowed", "text/plain; charset=utf-8", null, "Method Not Allowed\n", false);
            return;
        }

        if (std.mem.eql(u8, path, "/events")) {
            c.sse = true;
            if (self.last_sse_hash == 0) {
                var panes = discoverPanes(self.allocator, self.session_filter) catch std.ArrayList(PaneInfo).empty;
                defer freePaneList(self.allocator, &panes);
                self.last_sse_hash = computePanesHash(self.allocator, panes.items);
            }
            try c.out.appendSlice(
                self.allocator,
                "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: keep-alive\r\nX-Accel-Buffering: no\r\n\r\nretry: 1500\n\n",
            );
            return;
        }

        if (std.mem.eql(u8, path, "/api/panes")) {
            var panes = discoverPanes(self.allocator, self.session_filter) catch std.ArrayList(PaneInfo).empty;
            defer freePaneList(self.allocator, &panes);
            const json = try buildApiPanesJsonAlloc(self.allocator, panes.items);
            defer self.allocator.free(json);
            try appendHttpResponse(self.allocator, &c.out, "200 OK", "application/json; charset=utf-8", null, json, head_only);
            return;
        }

        if (std.mem.startsWith(u8, path, "/api/pane/") and std.mem.endsWith(u8, path, "/read")) {
            const uuid_str = path["/api/pane/".len .. path.len - "/read".len];
            var panes = discoverPanes(self.allocator, self.session_filter) catch std.ArrayList(PaneInfo).empty;
            defer freePaneList(self.allocator, &panes);
            const target_uuid = findPaneUuid(panes.items, uuid_str) orelse {
                try appendHttpResponse(self.allocator, &c.out, "404 Not Found", "application/json; charset=utf-8", null, "{\"error\":\"pane_not_found\"}\n", head_only);
                return;
            };
            const json = buildApiPaneReadJsonAlloc(self.allocator, target_uuid, query) catch {
                try appendHttpResponse(self.allocator, &c.out, "410 Gone", "application/json; charset=utf-8", null, "{\"error\":\"pane_closed\"}\n", head_only);
                return;
            };
            defer self.allocator.free(json);
            try appendHttpResponse(self.allocator, &c.out, "200 OK", "application/json; charset=utf-8", null, json, head_only);
            return;
        }

        if (std.mem.eql(u8, path, "/")) {
            const title = if (self.session_filter.len > 0) self.session_filter else "hexe session";
            const page = try buildViewerPage(self.allocator, title, self.read_only);
            defer self.allocator.free(page);
            try appendHttpResponse(self.allocator, &c.out, "200 OK", "text/html; charset=utf-8", null, page, head_only);
            return;
        }

        if (std.mem.eql(u8, path, "/fragment") or std.mem.eql(u8, path, "/raw")) {
            var panes = discoverPanes(self.allocator, self.session_filter) catch std.ArrayList(PaneInfo).empty;
            defer freePaneList(self.allocator, &panes);
            if (panes.items.len == 0) {
                try appendHttpResponse(self.allocator, &c.out, "200 OK", "text/html; charset=utf-8", null, "<div class=\"empty\">No active panes</div>", head_only);
                return;
            }
            const full_scrollback = std.mem.indexOf(u8, query, "scope=all") != null;
            const frag = try formatPanesHtmlAlloc(self.allocator, panes.items, full_scrollback);
            defer self.allocator.free(frag);

            if (std.mem.eql(u8, path, "/fragment")) {
                var etag_buf: [24]u8 = undefined;
                const etag = formatEtag(&etag_buf, frag);
                if (headerMatchesEtag(headers, etag)) {
                    try appendNotModified(self.allocator, &c.out, etag);
                    return;
                }
                try appendHttpResponse(self.allocator, &c.out, "200 OK", "text/html; charset=utf-8", etag, frag, head_only);
                return;
            }

            const title = if (self.session_filter.len > 0) self.session_filter else "hexe session";
            const doc = try buildRawDocument(self.allocator, title, frag);
            defer self.allocator.free(doc);
            try appendHttpResponse(self.allocator, &c.out, "200 OK", "text/html; charset=utf-8", null, doc, head_only);
            return;
        }

        try appendHttpResponse(self.allocator, &c.out, "404 Not Found", "text/plain; charset=utf-8", null, "Not Found\n", head_only);
    }
};

pub fn run(allocator: std.mem.Allocator, args: ServeHttpArgs) !void {
    const spec = parseBindAddress(args.bind) catch {
        cli_ui.printErr("invalid --bind address '{s}' (use ip:port, :port, or port)", .{args.bind});
        return error.InvalidArgument;
    };

    const fd = try core.compat.socketFd(
        posix.AF.INET,
        posix.SOCK.STREAM | posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC,
        0,
    );
    errdefer core.compat.closeFd(fd);

    const one: i32 = 1;
    posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.REUSEADDR, std.mem.asBytes(&one)) catch {};

    var addr = makeSockAddr(spec.ip, spec.port);
    core.compat.bindFd(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.in)) catch |err| {
        if (err == error.AddressInUse and spec.fallback_ephemeral and spec.port != 0) {
            addr = makeSockAddr(spec.ip, 0);
            try core.compat.bindFd(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.in));
        } else {
            return err;
        }
    };
    try core.compat.listenFd(fd, 16);

    var bound: posix.sockaddr.in = undefined;
    var bound_len: posix.socklen_t = @sizeOf(posix.sockaddr.in);
    try core.compat.getsocknameFd(fd, @ptrCast(&bound), &bound_len);

    var server = Server{
        .allocator = allocator,
        .fd = fd,
        .bind_ip = spec.ip,
        .bind_port = std.mem.bigToNative(u16, bound.port),
        .token = core.ipc.generateUuid(),
        .auth_enabled = !args.no_auth,
        .read_only = args.read_only,
        .session_filter = args.session_filter,
    };
    defer server.deinit();

    stop_requested.store(false, .release);
    const sig_act: posix.Sigaction = .{
        .handler = .{ .handler = handleStopSignal },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(posix.SIG.INT, &sig_act, null);
    posix.sigaction(posix.SIG.TERM, &sig_act, null);
    const ign_act: posix.Sigaction = .{
        .handler = .{ .handler = posix.SIG.IGN },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(posix.SIG.PIPE, &ign_act, null);

    var url_buf: [128]u8 = undefined;
    const url = server.formatUrl(&url_buf);
    var line_buf: [160]u8 = undefined;
    const line = std.fmt.bufPrint(&line_buf, "{s}\n", .{url}) catch "\n";
    try core.compat.stdoutWriteAll(line);

    while (!stop_requested.load(.acquire)) {
        var pfds: [1 + MAX_CONNS]posix.pollfd = undefined;
        var nfds: usize = 0;
        pfds[nfds] = .{ .fd = server.fd, .events = posix.POLL.IN, .revents = 0 };
        nfds += 1;
        for (&server.conns) |*c| {
            if (!c.active()) continue;
            var ev: i16 = posix.POLL.IN;
            if (c.out_sent < c.out.items.len) ev |= posix.POLL.OUT;
            pfds[nfds] = .{ .fd = c.fd, .events = ev, .revents = 0 };
            nfds += 1;
        }
        const timeout_ms: i32 = if (server.hasSseConns()) 200 else 500;
        _ = posix.poll(pfds[0..nfds], timeout_ms) catch {};

        const now = core.compat.milliTimestamp();
        server.acceptPending(now);
        server.serviceConns(now);
        server.tickSse(now);
    }
}

fn makeSockAddr(ip: [4]u8, port: u16) posix.sockaddr.in {
    return .{
        .family = posix.AF.INET,
        .port = std.mem.nativeToBig(u16, port),
        .addr = @bitCast(ip),
        .zero = .{ 0, 0, 0, 0, 0, 0, 0, 0 },
    };
}

fn sessionMatchesFilter(filter: []const u8, name: []const u8, session_id: []const u8) bool {
    if (filter.len == 0) return true;
    if (std.mem.eql(u8, name, filter)) return true;
    if (session_id.len >= filter.len and std.mem.startsWith(u8, session_id, filter)) return true;
    return false;
}

fn appendUniquePane(
    allocator: std.mem.Allocator,
    list: *std.ArrayList(PaneInfo),
    uuid: [32]u8,
    label: []const u8,
    session_name: []const u8,
    attached: bool,
) !void {
    for (list.items) |existing| {
        if (std.mem.eql(u8, &existing.uuid, &uuid)) return;
    }
    const lbl = try allocator.dupe(u8, if (label.len > 0) label else uuid[0..8]);
    errdefer allocator.free(lbl);
    const sname = try allocator.dupe(u8, session_name);
    errdefer allocator.free(sname);
    try list.append(allocator, .{
        .uuid = uuid,
        .label = lbl,
        .session_name = sname,
        .attached = attached,
    });
}

fn appendPanesFromSessionStateJson(
    allocator: std.mem.Allocator,
    list: *std.ArrayList(PaneInfo),
    state_json: []const u8,
    session_name: []const u8,
    attached: bool,
) void {
    if (state_json.len == 0) return;
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, state_json, .{}) catch return;
    defer parsed.deinit();
    const root = switch (parsed.value) {
        .object => |obj| obj,
        else => return,
    };
    const panes_val = root.get("panes") orelse return;
    const panes_arr = switch (panes_val) {
        .array => |arr| arr,
        else => return,
    };
    for (panes_arr.items) |item| {
        const obj = switch (item) {
            .object => |o| o,
            else => continue,
        };
        const uuid_val = obj.get("uuid") orelse continue;
        const uuid_str = switch (uuid_val) {
            .string => |s| s,
            else => continue,
        };
        const uuid = com.parseUuid32Hex(uuid_str) orelse continue;
        const name_str = if (obj.get("name")) |nv| switch (nv) {
            .string => |s| s,
            else => "",
        } else "";
        appendUniquePane(allocator, list, uuid, name_str, session_name, attached) catch {};
    }
}

fn discoverPanes(allocator: std.mem.Allocator, session_filter: []const u8) !std.ArrayList(PaneInfo) {
    var list: std.ArrayList(PaneInfo) = .empty;
    errdefer freePaneList(allocator, &list);

    const wire = core.wire;
    const fd = com.connectSesCliChannel(allocator) orelse return list;
    defer core.compat.closeFd(fd);

    const full_flag: [1]u8 = .{1};
    wire.writeControl(fd, .status, &full_flag) catch return list;
    const hdr = wire.readControlHeader(fd) catch return list;
    const msg_type: wire.MsgType = @enumFromInt(hdr.msg_type);
    if (msg_type != .status or hdr.payload_len < @sizeOf(wire.StatusResp)) return list;

    const payload = try allocator.alloc(u8, hdr.payload_len);
    defer allocator.free(payload);
    wire.readExact(fd, payload) catch return list;

    const status_hdr = std.mem.bytesToValue(wire.StatusResp, payload[0..@sizeOf(wire.StatusResp)]);
    var off: usize = @sizeOf(wire.StatusResp);

    var ci: u16 = 0;
    while (ci < status_hdr.client_count) : (ci += 1) {
        if (off + @sizeOf(wire.StatusClient) > payload.len) break;
        const sc = std.mem.bytesToValue(wire.StatusClient, payload[off..][0..@sizeOf(wire.StatusClient)]);
        off += @sizeOf(wire.StatusClient);
        if (off + sc.name_len > payload.len) break;
        const sname = payload[off .. off + sc.name_len];
        off += sc.name_len;
        if (off + sc.session_state_len > payload.len) break;
        const state_json = payload[off .. off + sc.session_state_len];
        off += sc.session_state_len;

        const sid: []const u8 = if (sc.has_session_id != 0) &sc.session_id else "";
        const matched = sessionMatchesFilter(session_filter, sname, sid);

        var pi: u16 = 0;
        while (pi < sc.pane_count) : (pi += 1) {
            if (off + @sizeOf(wire.StatusPaneEntry) > payload.len) break;
            const pe = std.mem.bytesToValue(wire.StatusPaneEntry, payload[off..][0..@sizeOf(wire.StatusPaneEntry)]);
            off += @sizeOf(wire.StatusPaneEntry);
            if (off + pe.name_len > payload.len) break;
            const pname = payload[off .. off + pe.name_len];
            off += pe.name_len;
            if (off + pe.sticky_pwd_len > payload.len) break;
            off += pe.sticky_pwd_len;
            if (matched) {
                try appendUniquePane(allocator, &list, pe.uuid, pname, sname, true);
            }
        }
        if (matched) appendPanesFromSessionStateJson(allocator, &list, state_json, sname, true);
    }

    var di: u16 = 0;
    while (di < status_hdr.detached_count) : (di += 1) {
        if (off + @sizeOf(wire.DetachedSessionEntry) > payload.len) break;
        const de = std.mem.bytesToValue(wire.DetachedSessionEntry, payload[off..][0..@sizeOf(wire.DetachedSessionEntry)]);
        off += @sizeOf(wire.DetachedSessionEntry);
        if (off + de.name_len > payload.len) break;
        const sname = payload[off .. off + de.name_len];
        off += de.name_len;
        if (off + de.session_state_len > payload.len) break;
        const state_json = payload[off .. off + de.session_state_len];
        off += de.session_state_len;

        if (sessionMatchesFilter(session_filter, sname, &de.session_id)) {
            appendPanesFromSessionStateJson(allocator, &list, state_json, sname, false);
        }
    }

    if (session_filter.len == 0) {
        var oi: u16 = 0;
        while (oi < status_hdr.orphaned_count) : (oi += 1) {
            if (off + @sizeOf(wire.StatusPaneEntry) > payload.len) break;
            const pe = std.mem.bytesToValue(wire.StatusPaneEntry, payload[off..][0..@sizeOf(wire.StatusPaneEntry)]);
            off += @sizeOf(wire.StatusPaneEntry);
            if (off + pe.name_len > payload.len) break;
            const pname = payload[off .. off + pe.name_len];
            off += pe.name_len;
            if (off + pe.sticky_pwd_len > payload.len) break;
            off += pe.sticky_pwd_len;
            try appendUniquePane(allocator, &list, pe.uuid, pname, "", false);
        }
        var si: u16 = 0;
        while (si < status_hdr.sticky_count) : (si += 1) {
            if (off + @sizeOf(wire.StickyPaneEntry) > payload.len) break;
            const se = std.mem.bytesToValue(wire.StickyPaneEntry, payload[off..][0..@sizeOf(wire.StickyPaneEntry)]);
            off += @sizeOf(wire.StickyPaneEntry);
            if (off + se.name_len > payload.len) break;
            const pname = payload[off .. off + se.name_len];
            off += se.name_len;
            if (off + se.pwd_len > payload.len) break;
            off += se.pwd_len;
            try appendUniquePane(allocator, &list, se.uuid, pname, "", false);
        }
    }

    return list;
}

fn findPaneUuid(panes: []const PaneInfo, want: []const u8) ?[32]u8 {
    if (want.len == 0) return null;
    for (panes) |p| {
        if (std.mem.eql(u8, &p.uuid, want)) return p.uuid;
    }
    return null;
}

fn resolveInputUuid(panes: []const PaneInfo, query: []const u8) ?[32]u8 {
    if (queryParam(query, "pane")) |p| return findPaneUuid(panes, p);
    if (panes.len == 0) return null;
    return panes[0].uuid;
}

fn computePanesHash(allocator: std.mem.Allocator, panes: []const PaneInfo) u64 {
    var h: u64 = 14695981039346656037;
    const mix = struct {
        fn u(acc: *u64, v: u64) void {
            acc.* ^= v;
            acc.* *%= 1099511628211;
        }
    }.u;
    mix(&h, panes.len);
    for (panes) |p| {
        for (p.uuid) |b| mix(&h, b);
        var res = com.sesReadPaneV2(allocator, p.uuid, .{
            .mode = @intFromEnum(core.wire.PodReadModeV2.viewport),
            .format = @intFromEnum(core.wire.PodReadFormat.plain),
        }) catch continue;
        defer res.deinit(allocator);
        mix(&h, res.reply.cols);
        mix(&h, res.reply.rows);
        mix(&h, res.reply.cursor_x);
        mix(&h, res.reply.cursor_y);
        mix(&h, res.reply.prompt_seq);
        mix(&h, res.reply.command_end_seq);
        mix(&h, res.reply.flags);
        for (res.text) |b| mix(&h, b);
    }
    return if (h == 0) 1 else h;
}

fn appendReplyMetaJson(allocator: std.mem.Allocator, out: *std.ArrayList(u8), r: core.wire.PodReadReplyV2) !void {
    const st: core.pane_status.Status = std.enums.fromInt(core.pane_status.Status, r.status) orelse .idle;
    var buf: [320]u8 = undefined;
    const prefix = std.fmt.bufPrint(
        &buf,
        "{{\"cols\":{d},\"rows\":{d},\"total_rows\":{d},\"cursor_x\":{d},\"cursor_y\":{d},\"alt_screen\":{s},\"command_running\":{s},\"has_marks\":{s},\"truncated\":{s},\"prompt_seq\":{d},\"command_end_seq\":{d},\"status\":\"{s}\",\"last_exit_code\":",
        .{
            r.cols,
            r.rows,
            r.total_rows,
            r.cursor_x,
            r.cursor_y,
            if (r.hasFlag(core.wire.PodReadFlag.alt_screen)) "true" else "false",
            if (r.hasFlag(core.wire.PodReadFlag.command_running)) "true" else "false",
            if (r.hasFlag(core.wire.PodReadFlag.has_marks)) "true" else "false",
            if (r.hasFlag(core.wire.PodReadFlag.truncated)) "true" else "false",
            r.prompt_seq,
            r.command_end_seq,
            st.toString(),
        },
    ) catch "{";
    try out.appendSlice(allocator, prefix);
    if (r.hasFlag(core.wire.PodReadFlag.has_exit_code)) {
        var ec_buf: [24]u8 = undefined;
        try out.appendSlice(allocator, std.fmt.bufPrint(&ec_buf, "{d}", .{r.last_exit_code}) catch "null");
    } else {
        try out.appendSlice(allocator, "null");
    }
    try out.append(allocator, '}');
}

fn buildApiPanesJsonAlloc(allocator: std.mem.Allocator, panes: []const PaneInfo) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"panes\":[");
    for (panes, 0..) |p, idx| {
        if (idx > 0) try out.append(allocator, ',');
        var meta_res = com.sesReadPaneV2(allocator, p.uuid, .{
            .mode = @intFromEnum(core.wire.PodReadModeV2.meta),
        }) catch null;
        defer if (meta_res) |*m| m.deinit(allocator);

        const pwd_mode = if (meta_res) |m| m.reply.hasFlag(core.wire.PodReadFlag.password_mode) else false;
        try out.appendSlice(allocator, "{\"uuid\":\"");
        try out.appendSlice(allocator, &p.uuid);
        try out.appendSlice(allocator, "\",\"label\":");
        try core.prompt_marks.appendJsonString(allocator, &out, p.label);
        try out.appendSlice(allocator, ",\"session\":");
        try core.prompt_marks.appendJsonString(allocator, &out, p.session_name);
        try out.appendSlice(allocator, if (p.attached) ",\"attached\":true" else ",\"attached\":false");
        try out.appendSlice(allocator, if (pwd_mode) ",\"password_mode\":true,\"meta\":" else ",\"password_mode\":false,\"meta\":");
        if (meta_res) |m| {
            try appendReplyMetaJson(allocator, &out, m.reply);
        } else {
            try out.appendSlice(allocator, "null");
        }
        try out.append(allocator, '}');
    }
    try out.appendSlice(allocator, "]}\n");
    return out.toOwnedSlice(allocator);
}

fn buildApiPaneReadJsonAlloc(allocator: std.mem.Allocator, uuid: [32]u8, query: []const u8) ![]u8 {
    const mode_str = queryParam(query, "mode") orelse "lines";
    const fmt_str = queryParam(query, "format") orelse "plain";
    const fmt: core.wire.PodReadFormat = if (std.mem.eql(u8, fmt_str, "vt"))
        .vt
    else if (std.mem.eql(u8, fmt_str, "html"))
        .html
    else
        .plain;

    var req: core.wire.PodReadRequestV2 = .{
        .mode = @intFromEnum(core.wire.PodReadModeV2.lines),
        .format = @intFromEnum(fmt),
        .count = 80,
    };
    if (std.mem.eql(u8, mode_str, "meta")) {
        req.mode = @intFromEnum(core.wire.PodReadModeV2.meta);
    } else if (std.mem.eql(u8, mode_str, "prompts")) {
        req.mode = @intFromEnum(core.wire.PodReadModeV2.prompts);
        req.count = @max(parseU32Param(query, "n", 1), 1);
    } else if (std.mem.eql(u8, mode_str, "prompt")) {
        req.mode = @intFromEnum(core.wire.PodReadModeV2.current_prompt);
    } else if (std.mem.eql(u8, mode_str, "commands")) {
        req.mode = @intFromEnum(core.wire.PodReadModeV2.commands);
        req.count = @max(parseU32Param(query, "n", 1), 1);
    } else if (std.mem.eql(u8, mode_str, "viewport")) {
        req.mode = @intFromEnum(core.wire.PodReadModeV2.viewport);
    } else if (std.mem.eql(u8, mode_str, "all")) {
        req.mode = @intFromEnum(core.wire.PodReadModeV2.all);
    } else if (std.mem.eql(u8, mode_str, "range")) {
        req.mode = @intFromEnum(core.wire.PodReadModeV2.range);
        const r = shared.parseRowRange(queryParam(query, "rows") orelse "0:-1") catch shared.RowRange{ .start = 0, .end = -1 };
        req.range_start = r.start;
        req.range_end = r.end;
    } else {
        req.mode = @intFromEnum(core.wire.PodReadModeV2.lines);
        req.count = @max(parseU32Param(query, "n", 80), 1);
        req.offset = parseU32Param(query, "offset", 0);
    }

    var res = try com.sesReadPaneV2(allocator, uuid, req);
    defer res.deinit(allocator);

    const pwd_mode = res.reply.hasFlag(core.wire.PodReadFlag.password_mode);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, "{\"uuid\":\"");
    try out.appendSlice(allocator, &uuid);
    try out.appendSlice(allocator, "\",\"mode\":");
    try core.prompt_marks.appendJsonString(allocator, &out, mode_str);
    try out.appendSlice(allocator, ",\"format\":");
    try core.prompt_marks.appendJsonString(allocator, &out, fmt_str);
    try out.appendSlice(allocator, if (pwd_mode) ",\"password_mode\":true,\"meta\":" else ",\"password_mode\":false,\"meta\":");
    try appendReplyMetaJson(allocator, &out, res.reply);

    if (pwd_mode) {
        try out.appendSlice(allocator, ",\"text\":\"[hidden: password input]\"}\n");
        return out.toOwnedSlice(allocator);
    }
    if (std.mem.eql(u8, mode_str, "meta")) {
        try out.appendSlice(allocator, "}\n");
        return out.toOwnedSlice(allocator);
    }
    if (std.mem.eql(u8, mode_str, "prompts")) {
        try out.appendSlice(allocator, ",\"blocks\":");
        try out.appendSlice(allocator, if (res.text.len > 0) res.text else "[]");
        try out.appendSlice(allocator, "}\n");
        return out.toOwnedSlice(allocator);
    }
    if (std.mem.eql(u8, mode_str, "prompt")) {
        try out.appendSlice(allocator, ",\"current\":");
        try out.appendSlice(allocator, if (res.text.len > 0) res.text else "null");
        try out.appendSlice(allocator, "}\n");
        return out.toOwnedSlice(allocator);
    }
    try out.appendSlice(allocator, ",\"text\":");
    try core.prompt_marks.appendJsonString(allocator, &out, res.text);
    try out.appendSlice(allocator, "}\n");
    return out.toOwnedSlice(allocator);
}

fn formatPanesHtmlAlloc(allocator: std.mem.Allocator, panes: []const PaneInfo, full_scrollback: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const mode: core.wire.PodReadModeV2 = if (full_scrollback) .all else .viewport;

    for (panes) |p| {
        try out.appendSlice(allocator, "<section class=\"pane\" data-pane=\"");
        try out.appendSlice(allocator, &p.uuid);
        try out.appendSlice(allocator, "\"><header>");
        if (p.session_name.len > 0) {
            try appendHtmlEscaped(allocator, &out, p.session_name);
            try out.appendSlice(allocator, " / ");
        }
        try appendHtmlEscaped(allocator, &out, p.label);
        try out.appendSlice(allocator, "</header><pre>");

        var res = com.sesReadPaneV2(allocator, p.uuid, .{
            .mode = @intFromEnum(mode),
            .format = @intFromEnum(core.wire.PodReadFormat.html),
        }) catch null;
        if (res) |*r| {
            defer r.deinit(allocator);
            if (r.reply.hasFlag(core.wire.PodReadFlag.password_mode)) {
                try out.appendSlice(allocator, "<span style=\"color:#888\">[hidden: password input]</span>");
            } else {
                try out.appendSlice(allocator, r.text);
            }
        } else {
            try out.appendSlice(allocator, "<span style=\"color:#f66\">[pane unavailable]</span>");
        }
        try out.appendSlice(allocator, "</pre></section>");
    }
    return out.toOwnedSlice(allocator);
}

fn buildViewerPage(allocator: std.mem.Allocator, title: []const u8, read_only: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator,
        \\<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
        \\<title>
    );
    try appendHtmlEscaped(allocator, &out, title);
    try out.appendSlice(allocator,
        \\</title>
        \\<style>
        \\body{margin:0;padding:12px;background:#0d0f12;color:#e6e8eb;font-family:ui-monospace,SFMono-Regular,Menlo,monospace}
        \\#bar{display:flex;gap:12px;align-items:center;margin-bottom:10px;font-size:12px;color:#9aa4b2}
        \\.pane{border:1px solid #262b33;border-radius:6px;margin-bottom:12px;overflow:hidden;background:#11141a}
        \\.pane.sel{border-color:#5b9cf6}
        \\.pane>header{padding:6px 10px;background:#171b22;font-size:12px;color:#b8c0cc}
        \\.pane>pre{margin:0;padding:10px;overflow:auto;line-height:1.25;white-space:pre}
        \\</style>
        \\<div id="bar"><strong>hexe session</strong><span id="st">connecting...</span></div>
        \\<main id="root"></main>
        \\<script>
        \\const RO=
    );
    try out.appendSlice(allocator, if (read_only) "true" else "false");
    try out.appendSlice(allocator,
        \\;
        \\const tok=new URLSearchParams(location.search).get('token')||'';
        \\const qs=tok?('?token='+encodeURIComponent(tok)):'';
        \\let etag='',sel='';
        \\const root=document.getElementById('root'),st=document.getElementById('st');
        \\async function pull(){
        \\  const h=etag?{'If-None-Match':etag}:{};
        \\  const r=await fetch('/fragment'+qs,{headers:h});
        \\  if(r.status===304)return;
        \\  if(!r.ok){st.textContent='status '+r.status;return;}
        \\  etag=r.headers.get('etag')||'';
        \\  root.innerHTML=await r.text();
        \\  const ps=[...root.querySelectorAll('.pane')];
        \\  if(!sel&&ps[0])sel=ps[0].dataset.pane;
        \\  ps.forEach(p=>{p.classList.toggle('sel',p.dataset.pane===sel);p.onclick=()=>{sel=p.dataset.pane;ps.forEach(x=>x.classList.toggle('sel',x.dataset.pane===sel));};});
        \\  st.textContent=(RO?'read-only · ':'')+ps.length+' pane(s)';
        \\}
        \\pull();
        \\const es=new EventSource('/events'+qs);
        \\es.addEventListener('update',()=>pull());
        \\es.onerror=()=>{st.textContent='reconnecting...';};
        \\setInterval(pull,5000);
        \\if(!RO){
        \\  window.addEventListener('keydown',e=>{
        \\    if(!sel||e.metaKey)return;
        \\    let d='';
        \\    if(e.ctrlKey&&e.key.length===1){const c=e.key.toUpperCase().charCodeAt(0)-64;if(c>=1&&c<=26)d=String.fromCharCode(c);}
        \\    else if(e.key==='Enter')d='\r';
        \\    else if(e.key==='Backspace')d='\x7f';
        \\    else if(e.key==='Tab')d='\t';
        \\    else if(e.key==='Escape')d='\x1b';
        \\    else if(e.key.length===1)d=e.key;
        \\    if(!d)return;
        \\    e.preventDefault();
        \\    fetch('/input?pane='+encodeURIComponent(sel)+(tok?'&token='+encodeURIComponent(tok):''),{method:'POST',body:d});
        \\  });
        \\}
        \\</script>
    );
    return out.toOwnedSlice(allocator);
}

fn buildRawDocument(allocator: std.mem.Allocator, title: []const u8, body_html: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "<!doctype html><meta charset=\"utf-8\"><title>");
    try appendHtmlEscaped(allocator, &out, title);
    try out.appendSlice(allocator, "</title><body style=\"margin:0;padding:12px;background:#111;color:#eee;font-family:monospace\">");
    try out.appendSlice(allocator, body_html);
    try out.appendSlice(allocator, "</body>");
    return out.toOwnedSlice(allocator);
}

const RequestSplit = struct {
    header_end: usize,
    body_start: usize,
    content_length: usize,
};

fn requestComplete(buf: []const u8) ?RequestSplit {
    const header_end = std.mem.indexOf(u8, buf, "\r\n\r\n") orelse return null;
    const body_start = header_end + 4;
    const cl = parseContentLength(buf[0..header_end]);
    if (buf.len < body_start + cl) return null;
    return .{ .header_end = header_end, .body_start = body_start, .content_length = cl };
}

fn parseContentLength(headers: []const u8) usize {
    const v = headerValue(headers, "content-length") orelse return 0;
    return std.fmt.parseInt(usize, v, 10) catch 0;
}

fn headerValue(headers: []const u8, want: []const u8) ?[]const u8 {
    var it = std.mem.splitSequence(u8, headers, "\r\n");
    _ = it.next();
    while (it.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        if (std.ascii.eqlIgnoreCase(name, want)) {
            return std.mem.trim(u8, line[colon + 1 ..], " \t");
        }
    }
    return null;
}

fn queryParam(query: []const u8, key: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (std.mem.eql(u8, pair[0..eq], key)) return pair[eq + 1 ..];
    }
    return null;
}

fn parseU32Param(query: []const u8, key: []const u8, fallback: u32) u32 {
    const raw = queryParam(query, key) orelse return fallback;
    return std.fmt.parseInt(u32, raw, 10) catch fallback;
}

fn tokensEqual(expected: *const [32]u8, got: []const u8) bool {
    if (got.len != 32) return false;
    var cand: [32]u8 = undefined;
    @memcpy(&cand, got);
    return std.crypto.timing_safe.eql([32]u8, expected.*, cand);
}

fn formatEtag(buf: *[24]u8, body: []const u8) []const u8 {
    const h = std.hash.Wyhash.hash(0, body);
    return std.fmt.bufPrint(buf, "\"{x:0>16}\"", .{h}) catch "\"0\"";
}

fn headerMatchesEtag(headers: []const u8, etag: []const u8) bool {
    const inm = headerValue(headers, "if-none-match") orelse return false;
    return std.mem.indexOf(u8, inm, etag) != null;
}

fn appendNotModified(allocator: std.mem.Allocator, out: *std.ArrayList(u8), etag: []const u8) !void {
    try out.appendSlice(allocator, "HTTP/1.1 304 Not Modified\r\nETag: ");
    try out.appendSlice(allocator, etag);
    try out.appendSlice(allocator, "\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n");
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
    try out.appendSlice(allocator, "HTTP/1.1 ");
    try out.appendSlice(allocator, status);
    try out.appendSlice(allocator, "\r\nContent-Type: ");
    try out.appendSlice(allocator, content_type);
    if (etag) |et| {
        try out.appendSlice(allocator, "\r\nETag: ");
        try out.appendSlice(allocator, et);
    }
    var len_buf: [64]u8 = undefined;
    const len_hdr = std.fmt.bufPrint(&len_buf, "\r\nContent-Length: {d}\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n", .{body.len}) catch "\r\n\r\n";
    try out.appendSlice(allocator, len_hdr);
    if (!head_only and body.len > 0) {
        try out.appendSlice(allocator, body);
    }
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

test "parseBindAddress handles ip, port, and defaults" {
    const a = try parseBindAddress("");
    try std.testing.expectEqual(DEFAULT_IP, a.ip);
    try std.testing.expectEqual(DEFAULT_PORT, a.port);
    try std.testing.expect(a.fallback_ephemeral);

    const b = try parseBindAddress("127.0.0.1:0");
    try std.testing.expectEqual([4]u8{ 127, 0, 0, 1 }, b.ip);
    try std.testing.expectEqual(@as(u16, 0), b.port);
    try std.testing.expect(!b.fallback_ephemeral);

    const c = try parseBindAddress(":8080");
    try std.testing.expectEqual([4]u8{ 0, 0, 0, 0 }, c.ip);
    try std.testing.expectEqual(@as(u16, 8080), c.port);
}
