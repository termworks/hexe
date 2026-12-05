const std = @import("std");

/// Strips non-visual terminal capability queries from a byte stream across chunk boundaries.
pub const QueryStripper = struct {
    state: State = .ground,
    buf: [512]u8 = undefined,
    len: usize = 0,
    prev_esc: bool = false,
    dropping_st: bool = false,

    const State = enum {
        ground,
        esc,
        csi,
        osc,
        apc,
    };

    pub fn feed(self: *QueryStripper, allocator: std.mem.Allocator, input: []const u8, out: *std.ArrayList(u8)) !void {
        var i: usize = 0;
        while (i < input.len) : (i += 1) {
            const b = input[i];
            switch (self.state) {
                .ground => {
                    if (b == 0x1b) {
                        self.state = .esc;
                        self.buf[0] = b;
                        self.len = 1;
                    } else {
                        const start = i;
                        while (i + 1 < input.len and input[i + 1] != 0x1b) : (i += 1) {}
                        try out.appendSlice(allocator, input[start .. i + 1]);
                    }
                },
                .esc => {
                    if (b == '[') {
                        self.state = .csi;
                        self.pushByte(b);
                    } else if (b == ']') {
                        self.state = .osc;
                        self.prev_esc = false;
                        self.dropping_st = false;
                        self.pushByte(b);
                    } else if (b == '_') {
                        self.state = .apc;
                        self.prev_esc = false;
                        self.dropping_st = false;
                        self.pushByte(b);
                    } else {
                        try out.append(allocator, 0x1b);
                        self.len = 0;
                        self.state = .ground;
                        if (b == 0x1b) {
                            self.state = .esc;
                            self.buf[0] = b;
                            self.len = 1;
                        } else {
                            try out.append(allocator, b);
                        }
                    }
                },
                .csi => {
                    if (self.len < self.buf.len) {
                        self.pushByte(b);
                    } else {
                        try out.appendSlice(allocator, self.buf[0..self.len]);
                        try out.append(allocator, b);
                        self.len = 0;
                        self.state = .ground;
                        continue;
                    }
                    if (b >= 0x40 and b <= 0x7e) {
                        const seq = self.buf[0..self.len];
                        if (!isCsiQuery(seq)) {
                            try out.appendSlice(allocator, seq);
                        }
                        self.len = 0;
                        self.state = .ground;
                    }
                },
                .osc => {
                    if (self.dropping_st) {
                        if (b == 0x07 or (self.prev_esc and b == '\\')) {
                            self.dropping_st = false;
                            self.prev_esc = false;
                            self.state = .ground;
                        } else {
                            self.prev_esc = (b == 0x1b);
                        }
                        continue;
                    }
                    if (self.len < self.buf.len) {
                        self.pushByte(b);
                    } else {
                        try out.appendSlice(allocator, self.buf[0..self.len]);
                        try out.append(allocator, b);
                        self.len = 0;
                        self.prev_esc = false;
                        self.state = .ground;
                        continue;
                    }
                    const terminated = (b == 0x07) or (self.prev_esc and b == '\\');
                    self.prev_esc = (b == 0x1b);
                    if (terminated) {
                        const seq = self.buf[0..self.len];
                        if (!isOscQuery(seq)) {
                            try out.appendSlice(allocator, seq);
                        }
                        self.len = 0;
                        self.prev_esc = false;
                        self.state = .ground;
                    }
                },
                .apc => {
                    if (self.dropping_st) {
                        if (self.prev_esc and b == '\\') {
                            self.dropping_st = false;
                            self.prev_esc = false;
                            self.state = .ground;
                        } else {
                            self.prev_esc = (b == 0x1b);
                        }
                        continue;
                    }
                    if (self.len < self.buf.len) {
                        self.pushByte(b);
                    } else {
                        // Long APC payloads are real graphics transfers, not capability probes.
                        try out.appendSlice(allocator, self.buf[0..self.len]);
                        try out.append(allocator, b);
                        self.len = 0;
                        self.prev_esc = false;
                        self.state = .ground;
                        continue;
                    }
                    const terminated = self.prev_esc and b == '\\';
                    self.prev_esc = (b == 0x1b);
                    if (terminated) {
                        const seq = self.buf[0..self.len];
                        if (!isApcQuery(seq)) {
                            try out.appendSlice(allocator, seq);
                        }
                        self.len = 0;
                        self.prev_esc = false;
                        self.state = .ground;
                    }
                },
            }
        }
    }

    pub fn flush(self: *QueryStripper, allocator: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        if (self.len > 0) {
            try out.appendSlice(allocator, self.buf[0..self.len]);
            self.len = 0;
        }
        self.state = .ground;
        self.prev_esc = false;
        self.dropping_st = false;
    }

    fn pushByte(self: *QueryStripper, b: u8) void {
        self.buf[self.len] = b;
        self.len += 1;
    }
};

fn isCsiQuery(seq: []const u8) bool {
    if (seq.len < 3 or seq[0] != 0x1b or seq[1] != '[') return false;
    const body = seq[2..];
    const final = body[body.len - 1];
    const params = body[0 .. body.len - 1];

    // DA1 / DA2: CSI [0] c, CSI > [0] c
    if (final == 'c') {
        return params.len == 0 or
            std.mem.eql(u8, params, "0") or
            std.mem.eql(u8, params, ">") or
            std.mem.eql(u8, params, ">0");
    }
    // DSR: CSI 5 n, CSI 6 n
    if (final == 'n') {
        return std.mem.eql(u8, params, "5") or std.mem.eql(u8, params, "6");
    }
    // DECRQM: CSI ? <digits> $ p
    if (final == 'p' and params.len >= 3 and params[0] == '?' and params[params.len - 1] == '$') {
        for (params[1 .. params.len - 1]) |ch| {
            if (!std.ascii.isDigit(ch)) return false;
        }
        return true;
    }
    // Kitty keyboard query: CSI ? u
    if (final == 'u' and std.mem.eql(u8, params, "?")) {
        return true;
    }
    // XTVERSION / cursor probe: CSI > 0 q, CSI > q, CSI > SP q
    if (final == 'q') {
        return std.mem.eql(u8, params, ">0") or
            std.mem.eql(u8, params, ">") or
            std.mem.eql(u8, params, "> ");
    }
    // XTWINOPS size queries: CSI 14 t, CSI 16 t, CSI 18 t
    if (final == 't') {
        return std.mem.eql(u8, params, "14") or
            std.mem.eql(u8, params, "16") or
            std.mem.eql(u8, params, "18");
    }
    return false;
}

fn isOscQuery(seq: []const u8) bool {
    if (seq.len < 5 or seq[0] != 0x1b or seq[1] != ']') return false;
    const end_idx: usize = if (seq[seq.len - 1] == 0x07)
        seq.len - 1
    else if (seq.len >= 2 and seq[seq.len - 2] == 0x1b and seq[seq.len - 1] == '\\')
        seq.len - 2
    else
        return false;
    const body = seq[2..end_idx];

    // OSC 66 (kitty text sizing probe)
    if (std.mem.startsWith(u8, body, "66;")) return true;
    // OSC 7501;? (capability probe)
    if (std.mem.eql(u8, body, "7501;?")) return true;
    // OSC 10/11/12;? (fg/bg/cursor color query)
    if (std.mem.eql(u8, body, "10;?") or std.mem.eql(u8, body, "11;?") or std.mem.eql(u8, body, "12;?")) {
        return true;
    }
    // OSC 4;<index>;? (palette color query)
    if (std.mem.startsWith(u8, body, "4;") and std.mem.endsWith(u8, body, ";?")) {
        const mid = body[2 .. body.len - 2];
        if (mid.len == 0) return false;
        for (mid) |ch| {
            if (!std.ascii.isDigit(ch)) return false;
        }
        return true;
    }
    return false;
}

fn isApcQuery(seq: []const u8) bool {
    if (seq.len < 6 or seq[0] != 0x1b or seq[1] != '_' or seq[2] != 'G') return false;
    // Kitty graphics query: APC G ... a=q ... ST
    return std.mem.indexOf(u8, seq, "a=q") != null;
}

pub const BSU = "\x1b[?2026h";
pub const ESU = "\x1b[?2026l";
pub const MAX_SYNC_FRAME_BYTES: usize = 512 * 1024;

/// Coalesces synchronized-output blocks (`CSI ? 2026 h` .. `CSI ? 2026 l`) into complete frames.
pub const SyncFrameCoalescer = struct {
    in_sync: bool = false,
    buf: std.ArrayList(u8) = .empty,

    pub fn deinit(self: *SyncFrameCoalescer, allocator: std.mem.Allocator) void {
        self.buf.deinit(allocator);
        self.* = .{};
    }

    pub fn hasPending(self: *const SyncFrameCoalescer) bool {
        return self.buf.items.len > 0;
    }

    /// Feeds bytes and invokes `emit(ctx, chunk)` for each ready atomic chunk.
    pub fn feed(
        self: *SyncFrameCoalescer,
        allocator: std.mem.Allocator,
        input: []const u8,
        ctx: anytype,
        emit: fn (@TypeOf(ctx), []const u8) anyerror!void,
    ) !void {
        var rest = input;
        while (rest.len > 0) {
            if (!self.in_sync) {
                if (std.mem.indexOf(u8, rest, BSU)) |pos| {
                    if (pos > 0) {
                        try emit(ctx, rest[0..pos]);
                    }
                    self.in_sync = true;
                    try self.buf.appendSlice(allocator, BSU);
                    rest = rest[pos + BSU.len ..];
                } else {
                    try emit(ctx, rest);
                    return;
                }
            } else {
                const search_start = if (self.buf.items.len >= ESU.len) self.buf.items.len - (ESU.len - 1) else 0;
                const old_len = self.buf.items.len;
                try self.buf.appendSlice(allocator, rest);

                if (std.mem.indexOfPos(u8, self.buf.items, search_start, ESU)) |esu_pos| {
                    const frame_end = esu_pos + ESU.len;
                    try emit(ctx, self.buf.items[0..frame_end]);
                    const consumed_from_rest = frame_end - old_len;
                    self.buf.clearRetainingCapacity();
                    self.in_sync = false;
                    rest = rest[consumed_from_rest..];
                } else {
                    if (self.buf.items.len >= MAX_SYNC_FRAME_BYTES) {
                        try emit(ctx, self.buf.items);
                        self.buf.clearRetainingCapacity();
                        self.in_sync = false;
                    }
                    return;
                }
            }
        }
    }

    pub fn flush(
        self: *SyncFrameCoalescer,
        ctx: anytype,
        emit: fn (@TypeOf(ctx), []const u8) anyerror!void,
    ) !void {
        if (self.buf.items.len > 0) {
            try emit(ctx, self.buf.items);
            self.buf.clearRetainingCapacity();
        }
        self.in_sync = false;
    }
};

test "QueryStripper removes startup probes and preserves visible ANSI output" {
    const allocator = std.testing.allocator;
    var stripper = QueryStripper{};
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);

    const stream =
        "\x1b[?1049h\x1b[?1016$p\x1b[?2027$p\x1b]66;w=1; \x1b\\\x1b[6n" ++
        "\x1b[>0q\x1b[?u\x1b_Gi=1,a=q\x1b\\\x1b]7501;?\x1b\\\x1b[c" ++
        "\x1b]10;?\x1b\\\x1b]4;42;?\x1b\\\x1b[32mhello\x1b[0m";

    // Feed in tiny 3-byte slices to verify split-sequence handling.
    var i: usize = 0;
    while (i < stream.len) : (i += 3) {
        const end = @min(i + 3, stream.len);
        try stripper.feed(allocator, stream[i..end], &out);
    }
    try stripper.flush(allocator, &out);

    try std.testing.expectEqualStrings("\x1b[?1049h\x1b[32mhello\x1b[0m", out.items);
}

test "SyncFrameCoalescer merges split 2026h..2026l frames into one emission" {
    const allocator = std.testing.allocator;
    var coal = SyncFrameCoalescer{};
    defer coal.deinit(allocator);

    const Collector = struct {
        chunks: std.ArrayList([]u8) = .empty,
        alloc: std.mem.Allocator,

        fn emit(self: *@This(), data: []const u8) anyerror!void {
            try self.chunks.append(self.alloc, try self.alloc.dupe(u8, data));
        }

        fn deinit(self: *@This()) void {
            for (self.chunks.items) |c| self.alloc.free(c);
            self.chunks.deinit(self.alloc);
        }
    };

    var col = Collector{ .alloc = allocator };
    defer col.deinit();

    try coal.feed(allocator, "pre\x1b[?2026hrow1", &col, Collector.emit);
    try coal.feed(allocator, "row2\x1b[?20", &col, Collector.emit);
    try coal.feed(allocator, "26lpost", &col, Collector.emit);
    try coal.flush(&col, Collector.emit);

    try std.testing.expectEqual(@as(usize, 3), col.chunks.items.len);
    try std.testing.expectEqualStrings("pre", col.chunks.items[0]);
    try std.testing.expectEqualStrings("\x1b[?2026hrow1row2\x1b[?2026l", col.chunks.items[1]);
    try std.testing.expectEqualStrings("post", col.chunks.items[2]);
}
