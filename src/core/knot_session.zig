//! Per-pane remote session stack (OSC 44401 `remote.session` / `knot.session`) and cross-host DnD URI routing.

const std = @import("std");

pub const MAX_DEPTH: usize = 8;

pub const Route = enum {
    local,
    same_remote,
    local_to_remote,
    remote_to_local,
    remote_to_remote,
};

pub const KnotSession = struct {
    scheme: []u8,
    peer: []u8,
    did: []u8,
    home: []u8,

    pub fn deinit(self: *KnotSession, allocator: std.mem.Allocator) void {
        allocator.free(self.scheme);
        allocator.free(self.peer);
        allocator.free(self.did);
        allocator.free(self.home);
    }
};

pub const KnotUri = struct {
    scheme: []u8,
    did: []u8,
    path: []u8,

    pub fn deinit(self: *KnotUri, allocator: std.mem.Allocator) void {
        allocator.free(self.scheme);
        allocator.free(self.did);
        allocator.free(self.path);
    }
};

pub fn isValidScheme(s: []const u8) bool {
    if (s.len == 0 or s.len > 32) return false;
    const c0 = s[0];
    if (!((c0 >= 'a' and c0 <= 'z') or (c0 >= 'A' and c0 <= 'Z'))) return false;
    for (s[1..]) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or
            (c >= '0' and c <= '9') or c == '+' or c == '-' or c == '.';
        if (!ok) return false;
    }
    return true;
}

pub fn isValidHost(scheme: []const u8, host: []const u8) bool {
    if (host.len == 0 or host.len > 256) return false;
    if (host[0] == '-') return false;
    if (std.ascii.eqlIgnoreCase(scheme, "knot") and !std.mem.startsWith(u8, host, "did:key:")) return false;
    for (host) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or
            (c >= '0' and c <= '9') or c == ':' or c == '.' or c == '_' or c == '-' or c == '@' or c == '+';
        if (!ok) return false;
    }
    return true;
}

pub const KnotSessionStack = struct {
    items: std.ArrayList(KnotSession) = .empty,

    pub fn deinit(self: *KnotSessionStack, allocator: std.mem.Allocator) void {
        for (self.items.items) |*s| s.deinit(allocator);
        self.items.deinit(allocator);
    }

    pub fn clear(self: *KnotSessionStack, allocator: std.mem.Allocator) void {
        for (self.items.items) |*s| s.deinit(allocator);
        self.items.clearRetainingCapacity();
    }

    pub fn active(self: *const KnotSessionStack) ?*const KnotSession {
        if (self.items.items.len == 0) return null;
        return &self.items.items[self.items.items.len - 1];
    }

    pub fn applyEvent(self: *KnotSessionStack, allocator: std.mem.Allocator, payload: []const u8) bool {
        return self.applyEventFallible(allocator, payload) catch false;
    }

    fn applyEventFallible(self: *KnotSessionStack, allocator: std.mem.Allocator, payload: []const u8) !bool {
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, payload, .{}) catch return false;
        defer parsed.deinit();
        if (parsed.value != .object) return false;
        const act_v = parsed.value.object.get("active") orelse return false;
        if (act_v != .bool) return false;

        const replace = if (parsed.value.object.get("replace")) |rv| (rv == .bool and rv.bool) else false;
        const clear_all = if (parsed.value.object.get("clear")) |cv| (cv == .bool and cv.bool) else false;

        if (!act_v.bool) {
            if (replace or clear_all) {
                if (self.items.items.len == 0) return false;
                self.clear(allocator);
                return true;
            }
            if (self.items.items.len > 0) {
                var popped = self.items.pop().?;
                popped.deinit(allocator);
                return true;
            }
            return false;
        }

        const scheme_raw = if (parsed.value.object.get("scheme")) |v| (if (v == .string and v.string.len > 0) v.string else "knot") else "knot";
        if (!isValidScheme(scheme_raw)) return false;

        const host_raw = blk: {
            if (parsed.value.object.get("host")) |v| if (v == .string and v.string.len > 0) break :blk v.string;
            if (parsed.value.object.get("did")) |v| if (v == .string and v.string.len > 0) break :blk v.string;
            return false;
        };
        if (!isValidHost(scheme_raw, host_raw)) return false;

        const label_raw = blk: {
            if (parsed.value.object.get("label")) |v| if (v == .string and v.string.len > 0) break :blk v.string;
            if (parsed.value.object.get("peer")) |v| if (v == .string and v.string.len > 0) break :blk v.string;
            break :blk "";
        };
        const home_raw = if (parsed.value.object.get("home")) |v| (if (v == .string) v.string else "") else "";

        const scheme = try sanitizeLowerDup(allocator, scheme_raw, 32);
        errdefer allocator.free(scheme);
        const peer = try sanitizeDup(allocator, label_raw, 128);
        errdefer allocator.free(peer);
        const did = try sanitizeDup(allocator, host_raw, 256);
        errdefer allocator.free(did);
        const home = try sanitizeDup(allocator, home_raw, 512);
        errdefer allocator.free(home);

        if (replace) {
            self.clear(allocator);
        } else if (self.items.items.len > 0) {
            const top = &self.items.items[self.items.items.len - 1];
            if (std.mem.eql(u8, top.scheme, scheme) and std.mem.eql(u8, top.did, did)) {
                top.deinit(allocator);
                top.* = .{ .scheme = scheme, .peer = peer, .did = did, .home = home };
                return true;
            }
        }
        if (self.items.items.len >= MAX_DEPTH) {
            var oldest = self.items.orderedRemove(0);
            oldest.deinit(allocator);
        }
        try self.items.append(allocator, .{ .scheme = scheme, .peer = peer, .did = did, .home = home });
        return true;
    }

    pub fn formatOsc(self: *const KnotSessionStack, allocator: std.mem.Allocator) ![]u8 {
        return self.formatOscMode(allocator, false);
    }

    pub fn formatOscReplace(self: *const KnotSessionStack, allocator: std.mem.Allocator) ![]u8 {
        return self.formatOscMode(allocator, true);
    }

    fn formatOscMode(self: *const KnotSessionStack, allocator: std.mem.Allocator, replace: bool) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        const cur = self.active() orelse {
            if (replace) {
                try out.appendSlice(allocator, "\x1b]44401;event;remote.session;{\"active\":false,\"replace\":true}\x1b\\");
            } else {
                try out.appendSlice(allocator, "\x1b]44401;event;remote.session;{\"active\":false}\x1b\\");
            }
            return out.toOwnedSlice(allocator);
        };
        try out.appendSlice(allocator, "\x1b]44401;event;remote.session;{\"active\":true");
        if (replace) try out.appendSlice(allocator, ",\"replace\":true");
        try out.appendSlice(allocator, ",\"scheme\":");
        try appendJsonString(allocator, &out, cur.scheme);
        try out.appendSlice(allocator, ",\"host\":");
        try appendJsonString(allocator, &out, cur.did);
        try out.appendSlice(allocator, ",\"label\":");
        try appendJsonString(allocator, &out, cur.peer);
        try out.appendSlice(allocator, ",\"did\":");
        try appendJsonString(allocator, &out, cur.did);
        try out.appendSlice(allocator, ",\"peer\":");
        try appendJsonString(allocator, &out, cur.peer);
        try out.appendSlice(allocator, ",\"home\":");
        try appendJsonString(allocator, &out, cur.home);
        try out.appendSlice(allocator, "}\x1b\\");
        return out.toOwnedSlice(allocator);
    }
};

pub fn classifyRoute(src_did: ?[]const u8, dst_did: ?[]const u8) Route {
    if (src_did == null and dst_did == null) return .local;
    if (src_did != null and dst_did != null) {
        if (std.mem.eql(u8, src_did.?, dst_did.?)) return .same_remote;
        return .remote_to_remote;
    }
    if (dst_did != null) return .local_to_remote;
    return .remote_to_local;
}

pub fn parseKnotUri(allocator: std.mem.Allocator, raw: []const u8) !?KnotUri {
    const sep = std.mem.indexOf(u8, raw, "://") orelse return null;
    const scheme_raw = raw[0..sep];
    if (!isValidScheme(scheme_raw)) return null;
    if (std.ascii.eqlIgnoreCase(scheme_raw, "file") or
        std.ascii.eqlIgnoreCase(scheme_raw, "http") or
        std.ascii.eqlIgnoreCase(scheme_raw, "https")) return null;
    const rest = raw[sep + 3 ..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
    if (slash == 0) return null;
    const scheme = try sanitizeLowerDup(allocator, scheme_raw, 32);
    errdefer allocator.free(scheme);
    const did = (try percentDecodeStrict(allocator, rest[0..slash])) orelse {
        allocator.free(scheme);
        return null;
    };
    errdefer allocator.free(did);
    if (!isValidHost(scheme, did)) {
        allocator.free(scheme);
        allocator.free(did);
        return null;
    }
    const path = (try percentDecodeStrict(allocator, rest[slash..])) orelse {
        allocator.free(scheme);
        allocator.free(did);
        return null;
    };
    errdefer allocator.free(path);
    if (path.len == 0 or path[0] != '/') {
        allocator.free(scheme);
        allocator.free(did);
        allocator.free(path);
        return null;
    }
    return .{ .scheme = scheme, .did = did, .path = path };
}

pub fn sanitizeStagingName(path: []const u8) []const u8 {
    var trimmed = path;
    while (trimmed.len > 0 and trimmed[trimmed.len - 1] == '/') {
        trimmed = trimmed[0 .. trimmed.len - 1];
    }
    const base = if (std.mem.lastIndexOfScalar(u8, trimmed, '/')) |idx| trimmed[idx + 1 ..] else trimmed;
    if (base.len == 0 or std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, "..")) return "dropped_file";
    for (base) |c| {
        if (c < 0x20 or c == 0x7f or c == '/' or c == '\\') return "dropped_file";
    }
    return base;
}

fn sanitizeDup(allocator: std.mem.Allocator, raw: []const u8, max_len: usize) ![]u8 {
    const n = @min(raw.len, max_len);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (raw[0..n]) |c| {
        if (c >= 0x20 and c != 0x7f) try out.append(allocator, c);
    }
    return out.toOwnedSlice(allocator);
}

fn sanitizeLowerDup(allocator: std.mem.Allocator, raw: []const u8, max_len: usize) ![]u8 {
    const n = @min(raw.len, max_len);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (raw[0..n]) |c| {
        if (c >= 0x20 and c != 0x7f) try out.append(allocator, std.ascii.toLower(c));
    }
    return out.toOwnedSlice(allocator);
}

fn appendJsonString(allocator: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(allocator, '"');
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            else => if (c >= 0x20 and c != 0x7f) try out.append(allocator, c),
        }
    }
    try out.append(allocator, '"');
}

fn hexVal(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

// Percent-decode rejecting null bytes and ASCII control characters (< 0x20, 0x7f).
pub fn percentDecodeStrict(allocator: std.mem.Allocator, raw: []const u8) !?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < raw.len) {
        var b: u8 = raw[i];
        if (b == '%' and i + 2 < raw.len) {
            if (hexVal(raw[i + 1])) |hi| {
                if (hexVal(raw[i + 2])) |lo| {
                    b = (hi << 4) | lo;
                    i += 3;
                } else {
                    i += 1;
                }
            } else {
                i += 1;
            }
        } else {
            i += 1;
        }
        if (b < 0x20 or b == 0x7f) {
            out.deinit(allocator);
            return null;
        }
        try out.append(allocator, b);
    }
    return try out.toOwnedSlice(allocator);
}

test "KnotSessionStack push, replace, pop, and formatOsc" {
    const alloc = std.testing.allocator;
    var stack: KnotSessionStack = .{};
    defer stack.deinit(alloc);

    try std.testing.expect(stack.active() == null);
    try std.testing.expect(stack.applyEvent(alloc, "{\"active\":true,\"peer\":\"nova\",\"did\":\"did:key:z6MkNova\",\"home\":\"/home/nova\"}"));
    try std.testing.expectEqualStrings("knot", stack.active().?.scheme);
    try std.testing.expectEqualStrings("nova", stack.active().?.peer);
    try std.testing.expect(stack.applyEvent(alloc, "{\"active\":true,\"scheme\":\"ssh\",\"host\":\"user@box\",\"label\":\"box\",\"home\":\"/home/user\"}"));
    try std.testing.expectEqualStrings("ssh", stack.active().?.scheme);
    try std.testing.expectEqualStrings("user@box", stack.active().?.did);

    const osc_rep = try stack.formatOscReplace(alloc);
    defer alloc.free(osc_rep);
    try std.testing.expect(std.mem.indexOf(u8, osc_rep, "\"replace\":true") != null);

    try std.testing.expect(stack.applyEvent(alloc, "{\"active\":false}"));
    try std.testing.expectEqualStrings("nova", stack.active().?.peer);
    try std.testing.expect(stack.applyEvent(alloc, "{\"active\":false,\"replace\":true}"));
    try std.testing.expect(stack.active() == null);

    // Reject spoofed/flag-injection hosts.
    try std.testing.expect(!stack.applyEvent(alloc, "{\"active\":true,\"did\":\"--config=/tmp/evil.lua\"}"));
    try std.testing.expect(!stack.applyEvent(alloc, "{\"active\":true,\"scheme\":\"ssh\",\"host\":\"-oProxyCommand=id\"}"));
}

test "parseKnotUri and classifyRoute cover cross-host and security cases" {
    const alloc = std.testing.allocator;
    var u = (try parseKnotUri(alloc, "knot://did%3Akey%3Az6MkNova/home/nova/my%20pic.png")).?;
    defer u.deinit(alloc);
    try std.testing.expectEqualStrings("knot", u.scheme);
    try std.testing.expectEqualStrings("did:key:z6MkNova", u.did);
    try std.testing.expectEqualStrings("/home/nova/my pic.png", u.path);

    var s = (try parseKnotUri(alloc, "ssh://alice@host1/tmp/a.txt")).?;
    defer s.deinit(alloc);
    try std.testing.expectEqualStrings("ssh", s.scheme);
    try std.testing.expectEqualStrings("alice@host1", s.did);

    // Reject control-byte injection and flag-like hosts.
    try std.testing.expect((try parseKnotUri(alloc, "knot://did%3Akey%3Az6MkNova/tmp/a%0dcmd%0d")) == null);
    try std.testing.expect((try parseKnotUri(alloc, "knot://--config=evil/tmp/a")) == null);
    try std.testing.expect((try parseKnotUri(alloc, "file:///tmp/local.txt")) == null);

    try std.testing.expectEqual(Route.local, classifyRoute(null, null));
    try std.testing.expectEqual(Route.local_to_remote, classifyRoute(null, "did:key:B"));
    try std.testing.expectEqual(Route.remote_to_local, classifyRoute("did:key:A", null));
    try std.testing.expectEqual(Route.same_remote, classifyRoute("did:key:A", "did:key:A"));
    try std.testing.expectEqual(Route.remote_to_remote, classifyRoute("did:key:A", "did:key:B"));
}
