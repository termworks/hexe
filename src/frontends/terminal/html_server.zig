const std = @import("std");
const posix = std.posix;
const core = @import("core");

fn floatVisibleOnTab(state: anytype, pane: anytype, tab_idx: usize) bool {
    if (!state.paneVisibleOnTab(pane, tab_idx)) return false;
    if (!state.isCurrentFamilyMember(pane)) return false;
    if (state.paneParentTab(pane)) |parent| return parent == tab_idx;
    return true;
}

pub const DEFAULT_IP: [4]u8 = .{ 0, 0, 0, 0 };
pub const DEFAULT_PORT: u16 = 43983;

const MAX_CONNS = 8;
const MAX_REQ_BYTES = 16 * 1024;
const CONN_TIMEOUT_MS: i64 = 5_000;
const ACCEPTS_PER_TICK = 4;

pub const BindSpec = struct {
    ip: [4]u8 = DEFAULT_IP,
    port: u16 = DEFAULT_PORT,
    fallback_ephemeral: bool = false,
};

pub const ServeTarget = union(enum) {
    pane: [32]u8,
    tab: usize,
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
    replying: bool = false,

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
        self.replying = false;
    }
};

pub const HtmlServer = struct {
    fd: posix.socket_t = -1,
    bind_ip: [4]u8 = DEFAULT_IP,
    bind_port: u16 = 0,
    target: ?ServeTarget = null,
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

    pub fn formatUrl(self: *const HtmlServer, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "http://{d}.{d}.{d}.{d}:{d}", .{
            self.bind_ip[0],
            self.bind_ip[1],
            self.bind_ip[2],
            self.bind_ip[3],
            self.bind_port,
        }) catch "http://0.0.0.0";
    }

    pub fn setTarget(self: *HtmlServer, target: ServeTarget) void {
        self.target = target;
    }

    pub fn start(self: *HtmlServer, allocator: std.mem.Allocator, spec: BindSpec, target: ServeTarget) !void {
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
    }

    pub fn deinit(self: *HtmlServer, allocator: std.mem.Allocator) void {
        self.stop(allocator);
    }

    pub fn service(self: *HtmlServer, state: anytype) void {
        if (self.fd < 0) return;

        var title_buf: [128]u8 = undefined;
        var title: []const u8 = "hexe";
        var sources_buf: [32]RenderSource = undefined;
        var label_storage: [32][96]u8 = undefined;
        var count: usize = 0;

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
                            sources_buf[count] = .{ .uuid = p.uuid, .label = lbl, .vt = &p.vt };
                            count += 1;
                        }
                        for (state.view.float_views.items) |fp| {
                            if (count >= sources_buf.len) break;
                            if (!floatVisibleOnTab(state, fp, tab_idx)) continue;
                            const lbl = paneLabelBuf(state, fp, &label_storage[count]);
                            sources_buf[count] = .{ .uuid = fp.uuid, .label = lbl, .vt = &fp.vt };
                            count += 1;
                        }
                    } else {
                        title = "closed tab";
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

        self.serviceWithSources(state.allocator, title, sources_buf[0..count], sink);
    }

    pub fn serviceWithSources(
        self: *HtmlServer,
        allocator: std.mem.Allocator,
        title: []const u8,
        sources: []const RenderSource,
        sink: InputSink,
    ) void {
        if (self.fd < 0) return;

        const now = core.compat.milliTimestamp();
        self.acceptPending(now);

        for (&self.conns) |*c| {
            if (!c.active()) continue;
            if (now - c.started_ms > CONN_TIMEOUT_MS) {
                c.close(allocator);
                continue;
            }
            if (c.replying) {
                self.flushConn(allocator, c);
            } else {
                self.readConn(allocator, c, title, sources, sink);
            }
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
            slot.* = .{ .fd = cfd, .started_ms = now };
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
        sink: InputSink,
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

        self.buildResponse(allocator, c, title, sources, sink) catch {
            c.close(allocator);
            return;
        };
        c.replying = true;
        self.flushConn(allocator, c);
    }

    fn flushConn(_: *HtmlServer, allocator: std.mem.Allocator, c: *Conn) void {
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
        }
        if (c.out_sent >= c.out.items.len) {
            c.close(allocator);
        }
    }

    fn buildResponse(
        self: *HtmlServer,
        allocator: std.mem.Allocator,
        c: *Conn,
        title: []const u8,
        sources: []const RenderSource,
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

        if (std.mem.eql(u8, method, "POST") and std.mem.eql(u8, path, "/input")) {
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

        if (!std.mem.eql(u8, method, "GET") and !std.mem.eql(u8, method, "HEAD")) {
            try appendHttpResponse(allocator, &c.out, "405 Method Not Allowed", "text/plain; charset=utf-8", null, "Method Not Allowed\n", false);
            return;
        }
        const head_only = std.mem.eql(u8, method, "HEAD");
        const full_scrollback = std.mem.indexOf(u8, query, "scope=all") != null;

        if (std.mem.eql(u8, path, "/health")) {
            var url_buf: [64]u8 = undefined;
            const url = self.formatUrl(&url_buf);
            const scope_str: []const u8 = if (self.target) |t| switch (t) {
                .pane => "pane",
                .tab => "tab",
            } else "none";
            var pane_str: []const u8 = "";
            if (self.target) |t| {
                if (t == .pane) pane_str = &t.pane;
            }
            const resp_body = try std.fmt.allocPrint(
                allocator,
                "{{\"running\":true,\"scope\":\"{s}\",\"pane\":\"{s}\",\"panes\":{d},\"alive\":{s},\"url\":\"{s}\"}}\n",
                .{ scope_str, pane_str, sources.len, if (sources.len > 0) "true" else "false", url },
            );
            defer allocator.free(resp_body);
            try appendHttpResponse(allocator, &c.out, "200 OK", "application/json; charset=utf-8", null, resp_body, head_only);
            return;
        }

        if (std.mem.eql(u8, path, "/")) {
            const page = try buildViewerPage(allocator, title);
            defer allocator.free(page);
            try appendHttpResponse(allocator, &c.out, "200 OK", "text/html; charset=utf-8", null, page, head_only);
            return;
        }

        if (std.mem.eql(u8, path, "/fragment") or std.mem.eql(u8, path, "/raw")) {
            if (sources.len == 0) {
                try appendHttpResponse(allocator, &c.out, "410 Gone", "text/html; charset=utf-8", null, "<span style=\"color:#f66\">Target closed</span>", head_only);
                return;
            }
            const frag = try formatSourcesHtmlAlloc(allocator, sources, full_scrollback);
            defer allocator.free(frag);

            if (std.mem.eql(u8, path, "/fragment")) {
                var etag_buf: [24]u8 = undefined;
                const etag = formatEtag(&etag_buf, frag);
                if (headerMatchesEtag(headers, etag)) {
                    try appendNotModified(allocator, &c.out, etag);
                    return;
                }
                const cols: u16 = if (sources.len == 1) sources[0].vt.terminal.cols else 0;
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

fn formatSourcesHtmlAlloc(allocator: std.mem.Allocator, sources: []const RenderSource, full_scrollback: bool) ![]u8 {
    if (sources.len == 1) {
        return core.prompt_marks.formatScreenHtmlAlloc(allocator, sources[0].vt, full_scrollback);
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "<div class=\"tab-grid\">");
    for (sources) |src| {
        const frag = try core.prompt_marks.formatScreenHtmlAlloc(allocator, src.vt, full_scrollback);
        defer allocator.free(frag);
        var style_buf: [48]u8 = undefined;
        const card_style = std.fmt.bufPrint(&style_buf, "--pane-cols:{d}", .{src.vt.terminal.cols}) catch "";
        try out.appendSlice(allocator, "<section class=\"pane-card\" data-pane=\"");
        try out.appendSlice(allocator, &src.uuid);
        try out.appendSlice(allocator, "\" style=\"");
        try out.appendSlice(allocator, card_style);
        try out.appendSlice(allocator, "\"><div class=\"pane-hdr\">");
        try appendHtmlEscaped(allocator, &out, src.label);
        try out.appendSlice(allocator, "</div><div class=\"term-wrap\"><pre class=\"pane-body\">");
        try out.appendSlice(allocator, frag);
        try out.appendSlice(allocator, "</pre></div></section>");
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
            ".pane-card{border:1px solid #2b303b;border-radius:6px;background:#14171f;overflow:hidden}" ++
            ".pane-hdr{padding:6px 12px;background:#1b202b;border-bottom:1px solid #2b303b;font-size:12px;color:#9aa4b2}" ++
            "</style></head><body><pre>",
    );
    try out.appendSlice(allocator, frag);
    try out.appendSlice(allocator, "</pre></body></html>\n");
    return out.toOwnedSlice(allocator);
}

fn buildViewerPage(allocator: std.mem.Allocator, title: []const u8) ![]u8 {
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
        \\main{padding:20px 16px;overflow-x:auto;min-height:calc(100vh - 44px);outline:none;cursor:text;display:flex;flex-direction:column;align-items:center}
        \\#frame{margin:0 auto;width:fit-content;background:#0f1115;border:1px solid #2b303b;border-radius:8px;padding:12px 14px;box-shadow:0 12px 32px rgba(0,0,0,.45)}
        \\#frame.tab-mode{background:transparent;border:none;padding:0;box-shadow:none}
        \\pre#screen,.pane-body{margin:0;white-space:pre;line-height:1;font-size:var(--term-size);font-family:var(--term-font);letter-spacing:0;font-kerning:none;font-variant-ligatures:none;font-feature-settings:"liga" 0,"calt" 0;text-rendering:optimizeSpeed}
        \\pre#screen.sized{min-width:calc(var(--cols) * 1ch)}
        \\.tab-grid{display:flex;flex-direction:column;align-items:center;gap:16px;white-space:normal}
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
    try out.appendSlice(allocator,
        \\</span><button id="inputBtn" class="on">Input: ON</button><button id="zoomOut">A-</button><button id="zoomIn">A+</button><button id="scope">Scope: Screen</button><button id="pause">Pause</button><a id="raw" class="btn" href="/raw" target="_blank">Static HTML</a></header>
        \\<main id="stage" tabindex="0"><div id="frame"><pre id="screen">Connecting…</pre></div></main>
        \\<textarea id="sink" autocapitalize="off" autocomplete="off" autocorrect="off" spellcheck="false"></textarea>
        \\<script>
        \\const stage=document.getElementById('stage'),frame=document.getElementById('frame'),screen=document.getElementById('screen'),dot=document.getElementById('dot'),inputBtn=document.getElementById('inputBtn'),zoomOut=document.getElementById('zoomOut'),zoomIn=document.getElementById('zoomIn'),scopeBtn=document.getElementById('scope'),pauseBtn=document.getElementById('pause'),rawLink=document.getElementById('raw'),sink=document.getElementById('sink');
        \\let scope='screen',paused=false,inputOn=true,fontSize=14,etag='',activePane='',sending=false,queue=[];
        \\function setFontSize(px){fontSize=Math.max(9,Math.min(28,px));document.documentElement.style.setProperty('--term-size',fontSize+'px');}
        \\zoomOut.onclick=()=>setFontSize(fontSize-1);
        \\zoomIn.onclick=()=>setFontSize(fontSize+1);
        \\function highlightActive(){
        \\  const cards=screen.querySelectorAll('.pane-card');
        \\  if(!cards.length)return;
        \\  if(!activePane||!screen.querySelector(`.pane-card[data-pane="${activePane}"]`))activePane=cards[0].dataset.pane||'';
        \\  cards.forEach(c=>c.classList.toggle('active',c.dataset.pane===activePane));
        \\}
        \\inputBtn.onclick=()=>{inputOn=!inputOn;inputBtn.textContent=inputOn?'Input: ON':'Input: OFF';inputBtn.classList.toggle('on',inputOn);if(inputOn)stage.focus();};
        \\scopeBtn.onclick=()=>{scope=scope==='screen'?'all':'screen';etag='';scopeBtn.textContent=scope==='all'?'Scope: Scrollback':'Scope: Screen';rawLink.href=scope==='all'?'/raw?scope=all':'/raw';poll();};
        \\pauseBtn.onclick=()=>{paused=!paused;pauseBtn.textContent=paused?'Resume':'Pause';dot.className=paused?'dot paused':'dot';if(!paused)poll();};
        \\stage.addEventListener('click',e=>{
        \\  const card=e.target.closest('.pane-card');
        \\  if(card&&card.dataset.pane){activePane=card.dataset.pane;highlightActive();}
        \\  if(inputOn&&!window.getSelection().toString()){if('ontouchstart' in window)sink.focus();else stage.focus();}
        \\});
        \\function sendBytes(str){
        \\  if(!inputOn||!str)return;
        \\  queue.push(str);
        \\  flushQueue();
        \\}
        \\async function flushQueue(){
        \\  if(sending||!queue.length)return;
        \\  sending=true;
        \\  const batch=queue.splice(0,queue.length).join('');
        \\  try{
        \\    const url=activePane?('/input?pane='+encodeURIComponent(activePane)):'/input';
        \\    await fetch(url,{method:'POST',body:batch,cache:'no-store'});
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
        \\    const url=scope==='all'?'/fragment?scope=all':'/fragment';
        \\    const headers=etag?{'If-None-Match':etag}:{};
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
        \\    dot.className=res.status===410?'dot dead':'dot';
        \\    if(atBottom)window.scrollTo(0,document.body.scrollHeight);
        \\  }catch(e){dot.className='dot dead';}
        \\}
        \\stage.focus();
        \\poll();
        \\setInterval(poll,250);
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

    var pbuf: [96]u8 = undefined;
    const plbl = paneLabelBuf(state, pane, &pbuf);
    const kind: []const u8 = if (isFloatPane(state, pane)) "float" else "split";

    if (!state.html_server.isRunning()) {
        state.html_serve_target = .{ .pane = pane.uuid };
        var opt0_buf: [128]u8 = undefined;
        var opt1_buf: [128]u8 = undefined;
        const opt0 = std.fmt.bufPrint(&opt0_buf, "Focused {s}: {s}", .{ kind, plbl }) catch "Focused pane";
        const opt1 = std.fmt.bufPrint(&opt1_buf, "Whole tab: {s} ({d} panes)", .{ tab_name, tab_panes }) catch "Whole active tab";
        const items = [_][]const u8{ opt0, opt1 };
        _ = state.showPickerWithOptions(.html_serve_scope, &items, .{
            .title = "Serve HTML — choose target",
            .hint = "↑↓ move · Enter confirm · Esc cancel",
        });
        return;
    }

    state.html_serve_target = .{ .pane = pane.uuid };
    var url_buf: [64]u8 = undefined;
    const url = state.html_server.formatUrl(&url_buf);
    var title_buf: [128]u8 = undefined;
    const title = std.fmt.bufPrint(&title_buf, "HTML server ({s})", .{url}) catch "HTML preview server";

    var sw_pane_buf: [128]u8 = undefined;
    var sw_tab_buf: [128]u8 = undefined;
    const sw_pane = std.fmt.bufPrint(&sw_pane_buf, "Serve focused {s}: {s}", .{ kind, plbl }) catch "Serve focused pane";
    const sw_tab = std.fmt.bufPrint(&sw_tab_buf, "Serve whole tab: {s} ({d} panes)", .{ tab_name, tab_panes }) catch "Serve whole tab";
    const items = [_][]const u8{
        "Stop HTML server",
        sw_pane,
        sw_tab,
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
        else => {
            state.html_serve_target = null;
            return;
        },
    };
    openServePrompt(state, target);
}

pub fn startFromInput(state: anytype, target: ServeTarget, raw_addr: []const u8) bool {
    const spec = parseBindAddress(raw_addr) catch {
        state.notifications.showFor("Invalid address (use ip:port, port, or empty)", 3000);
        state.needs_render = true;
        return false;
    };

    state.html_server.start(state.allocator, spec, target) catch |err| {
        var err_buf: [96]u8 = undefined;
        const msg = std.fmt.bufPrint(&err_buf, "HTML server bind failed: {s}", .{@errorName(err)}) catch "HTML server bind failed";
        state.notifications.showFor(msg, 3500);
        state.needs_render = true;
        return false;
    };

    var url_buf: [64]u8 = undefined;
    var msg_buf: [128]u8 = undefined;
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
                var url_buf: [64]u8 = undefined;
                var msg_buf: [128]u8 = undefined;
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
            var url_buf: [64]u8 = undefined;
            var msg_buf: [128]u8 = undefined;
            const url = state.html_server.formatUrl(&url_buf);
            const msg = std.fmt.bufPrint(&msg_buf, "Serving whole tab at {s}", .{url}) catch url;
            state.notifications.showFor(msg, 4000);
            state.needs_render = true;
            state.html_serve_target = null;
        },
        3 => {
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
    const root = try fetch(&srv, "demo", &one, sink, "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n");
    defer alloc.free(root);
    try std.testing.expect(std.mem.indexOf(u8, root, "200 OK") != null);
    try std.testing.expect(std.mem.indexOf(u8, root, "Input: ON") != null);

    const frag = try fetch(&srv, "demo", &one, sink, "GET /fragment HTTP/1.1\r\nHost: localhost\r\n\r\n");
    defer alloc.free(frag);
    try std.testing.expect(std.mem.indexOf(u8, frag, "hello") != null);

    const etag_start = std.mem.indexOf(u8, frag, "ETag: ").? + "ETag: ".len;
    const etag_end = std.mem.indexOfPos(u8, frag, etag_start, "\r\n").?;
    const etag = frag[etag_start..etag_end];
    const cond_req = try std.fmt.allocPrint(alloc, "GET /fragment HTTP/1.1\r\nHost: localhost\r\nIf-None-Match: {s}\r\n\r\n", .{etag});
    defer alloc.free(cond_req);
    const not_mod = try fetch(&srv, "demo", &one, sink, cond_req);
    defer alloc.free(not_mod);
    try std.testing.expect(std.mem.indexOf(u8, not_mod, "304 Not Modified") != null);

    const post_ok = try fetch(&srv, "demo", &one, sink, "POST /input HTTP/1.1\r\nHost: localhost\r\nContent-Length: 4\r\n\r\nls\r\n");
    defer alloc.free(post_ok);
    try std.testing.expect(std.mem.indexOf(u8, post_ok, "204 No Content") != null);
    try std.testing.expectEqualStrings("ls\r\n", cap.buf.items);
    try std.testing.expectEqualSlices(u8, &uuid1, &cap.last_uuid);

    const post_bad = try fetch(&srv, "demo", &one, sink, "POST /input?pane=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa HTTP/1.1\r\nHost: localhost\r\nContent-Length: 1\r\n\r\nx");
    defer alloc.free(post_bad);
    try std.testing.expect(std.mem.indexOf(u8, post_bad, "404 Not Found") != null);

    const two = [_]RenderSource{
        .{ .uuid = uuid1, .label = "left", .vt = &vt1 },
        .{ .uuid = uuid2, .label = "right", .vt = &vt2 },
    };
    srv.setTarget(.{ .tab = 0 });
    const post_p2 = try fetch(
        &srv,
        "tab: main",
        &two,
        sink,
        "POST /input?pane=fedcba9876543210fedcba9876543210 HTTP/1.1\r\nHost: localhost\r\nContent-Length: 2\r\n\r\nhi",
    );
    defer alloc.free(post_p2);
    try std.testing.expect(std.mem.indexOf(u8, post_p2, "204 No Content") != null);
    try std.testing.expectEqualSlices(u8, &uuid2, &cap.last_uuid);
    try std.testing.expectEqualStrings("ls\r\nhi", cap.buf.items);
}
