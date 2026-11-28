const std = @import("std");

pub const RingBuffer = struct {
    buf: []u8,
    start: usize = 0,
    len: usize = 0,

    pub fn available(self: *const RingBuffer) usize {
        return self.buf.len - self.len;
    }

    pub fn isFull(self: *const RingBuffer) bool {
        return self.len == self.buf.len;
    }

    pub fn init(allocator: std.mem.Allocator, cap_bytes: usize) !RingBuffer {
        return .{ .buf = try allocator.alloc(u8, cap_bytes) };
    }

    pub fn deinit(self: *RingBuffer, allocator: std.mem.Allocator) void {
        allocator.free(self.buf);
        self.* = undefined;
    }

    pub fn clear(self: *RingBuffer) void {
        self.start = 0;
        self.len = 0;
    }

    pub fn append(self: *RingBuffer, data: []const u8) void {
        if (self.buf.len == 0) return;
        if (data.len >= self.buf.len) {
            const tail = data[data.len - self.buf.len ..];
            @memcpy(self.buf, tail);
            self.start = 0;
            self.len = self.buf.len;
            return;
        }

        const cap = self.buf.len;
        var drop: usize = 0;
        if (self.len + data.len > cap) {
            drop = self.len + data.len - cap;
        }
        if (drop > 0) {
            self.start = (self.start + drop) % cap;
            self.len -= drop;
        }

        const end = (self.start + self.len) % cap;
        const first = @min(cap - end, data.len);
        @memcpy(self.buf[end .. end + first], data[0..first]);
        if (first < data.len) {
            @memcpy(self.buf[0 .. data.len - first], data[first..]);
        }
        self.len += data.len;
    }

    pub fn appendNoDrop(self: *RingBuffer, data: []const u8) bool {
        if (self.buf.len == 0) return false;
        if (data.len > self.available()) return false;

        const cap = self.buf.len;
        const end = (self.start + self.len) % cap;
        const first = @min(cap - end, data.len);
        @memcpy(self.buf[end .. end + first], data[0..first]);
        if (first < data.len) {
            @memcpy(self.buf[0 .. data.len - first], data[first..]);
        }
        self.len += data.len;
        return true;
    }

    /// Copy the NEWEST `min(out.len, len)` bytes into `out`.
    ///
    /// This used to copy from `self.start` forward, i.e. the OLDEST bytes,
    /// whenever the destination was smaller than the ring. It was invisible
    /// only because every caller passed a buffer exactly as large as the ring;
    /// the moment those are sized independently, a reattach would replay
    /// ancient scrollback and omit the current screen — and `replaySkipBytes`
    /// would then compute its skip against a `ring_len` that no longer
    /// corresponds to the ring's tail.
    pub fn copyOut(self: *const RingBuffer, out: []u8) usize {
        const n = @min(out.len, self.len);
        if (n == 0) return 0;

        const cap = self.buf.len;
        // Start of the newest `n` bytes.
        const begin = (self.start + (self.len - n)) % cap;
        const first = @min(cap - begin, n);
        @memcpy(out[0..first], self.buf[begin .. begin + first]);
        if (first < n) {
            @memcpy(out[first..n], self.buf[0 .. n - first]);
        }
        return n;
    }
};

pub const Osc7Scanner = struct {
    state: State = .normal,
    buf: [4096]u8 = undefined,
    len: usize = 0,
    // Owned storage for the last extracted path. extractPath copies into this
    // rather than handing back a slice into `buf`, which a second OSC7 in the
    // same feed() overwrites before the caller reads it.
    cwd_buf: [4096]u8 = undefined,
    cwd_len: usize = 0,

    const State = enum {
        normal,
        esc,
        osc,
        osc7,
        osc7_content,
        osc7_esc,
    };

    pub fn isIdle(self: *const Osc7Scanner) bool {
        return self.state == .normal;
    }

    pub fn feed(self: *Osc7Scanner, data: []const u8, out_cwd: *?[]const u8) void {
        for (data) |byte| {
            switch (self.state) {
                .normal => {
                    if (byte == 0x1b) self.state = .esc;
                },
                .esc => {
                    if (byte == ']') {
                        self.state = .osc;
                    } else {
                        self.state = .normal;
                    }
                },
                .osc => {
                    if (byte == '7') {
                        self.state = .osc7;
                    } else {
                        self.state = .normal;
                    }
                },
                .osc7 => {
                    if (byte == ';') {
                        self.state = .osc7_content;
                        self.len = 0;
                    } else {
                        self.state = .normal;
                    }
                },
                .osc7_content => {
                    if (byte == 0x07) {
                        self.extractPath(out_cwd);
                        self.state = .normal;
                    } else if (byte == 0x1b) {
                        self.state = .osc7_esc;
                    } else if (self.len < self.buf.len) {
                        self.buf[self.len] = byte;
                        self.len += 1;
                    }
                },
                .osc7_esc => {
                    if (byte == '\\') {
                        self.extractPath(out_cwd);
                    }
                    self.state = .normal;
                },
            }
        }
    }

    fn extractPath(self: *Osc7Scanner, out_cwd: *?[]const u8) void {
        const content = self.buf[0..self.len];
        if (std.mem.startsWith(u8, content, "file://")) {
            const after_scheme = content[7..];
            if (std.mem.indexOfScalar(u8, after_scheme, '/')) |slash_idx| {
                const path = after_scheme[slash_idx..];
                // Copy into owned storage so the returned slice stays valid
                // even if a later OSC7 in this same feed() rewrites `buf`.
                const n = @min(path.len, self.cwd_buf.len);
                @memcpy(self.cwd_buf[0..n], path[0..n]);
                self.cwd_len = n;
                out_cwd.* = self.cwd_buf[0..n];
            }
        }
    }
};

pub fn containsClearSeq(data: []const u8) bool {
    if (std.mem.indexOfScalar(u8, data, 0x0c) != null) return true;
    return std.mem.indexOf(u8, data, "\x1b[3J") != null;
}

const testing = std.testing;

test "RingBuffer: append and copyOut round-trip" {
    var rb = try RingBuffer.init(testing.allocator, 8);
    defer rb.deinit(testing.allocator);

    rb.append("abc");
    try testing.expectEqual(@as(usize, 3), rb.len);
    var out: [8]u8 = undefined;
    try testing.expectEqual(@as(usize, 3), rb.copyOut(&out));
    try testing.expectEqualStrings("abc", out[0..3]);
}

test "RingBuffer: append drops oldest bytes when over capacity" {
    var rb = try RingBuffer.init(testing.allocator, 4);
    defer rb.deinit(testing.allocator);

    rb.append("abcd"); // full: abcd
    rb.append("ef"); // drops ab -> cdef
    try testing.expectEqual(@as(usize, 4), rb.len);
    var out: [4]u8 = undefined;
    _ = rb.copyOut(&out);
    try testing.expectEqualStrings("cdef", &out);
}

test "RingBuffer: oversized append keeps only the trailing capacity bytes" {
    var rb = try RingBuffer.init(testing.allocator, 4);
    defer rb.deinit(testing.allocator);

    rb.append("abcdefgh"); // keeps last 4: efgh
    try testing.expectEqual(@as(usize, 4), rb.len);
    var out: [4]u8 = undefined;
    _ = rb.copyOut(&out);
    try testing.expectEqualStrings("efgh", &out);
}

test "RingBuffer: append wraps around the physical buffer correctly" {
    var rb = try RingBuffer.init(testing.allocator, 4);
    defer rb.deinit(testing.allocator);

    rb.append("abc"); // start=0 len=3
    rb.append("de"); // total 5 > 4 -> drop 1 (a), wrap: bcde
    try testing.expectEqual(@as(usize, 4), rb.len);
    var out: [4]u8 = undefined;
    _ = rb.copyOut(&out);
    try testing.expectEqualStrings("bcde", &out);
}

test "RingBuffer: appendNoDrop refuses when it would overflow" {
    var rb = try RingBuffer.init(testing.allocator, 4);
    defer rb.deinit(testing.allocator);

    try testing.expect(rb.appendNoDrop("abc"));
    try testing.expect(!rb.appendNoDrop("de")); // 3+2 > 4 -> refused, unchanged
    try testing.expectEqual(@as(usize, 3), rb.len);
    try testing.expect(rb.appendNoDrop("d")); // exactly fills
    try testing.expect(rb.isFull());
}

test "RingBuffer: clear resets state" {
    var rb = try RingBuffer.init(testing.allocator, 4);
    defer rb.deinit(testing.allocator);
    rb.append("abcd");
    rb.clear();
    try testing.expectEqual(@as(usize, 0), rb.len);
    try testing.expect(!rb.isFull());
}

fn scanOnce(data: []const u8) ?[]const u8 {
    var scanner = Osc7Scanner{};
    var out: ?[]const u8 = null;
    scanner.feed(data, &out);
    return out;
}

test "Osc7Scanner: extracts cwd from a BEL-terminated OSC7" {
    const cwd = scanOnce("\x1b]7;file://host/home/user\x07") orelse return error.NoCwd;
    try testing.expectEqualStrings("/home/user", cwd);
}

test "Osc7Scanner: extracts cwd from an ST-terminated OSC7" {
    const cwd = scanOnce("\x1b]7;file://host/tmp/x\x1b\\") orelse return error.NoCwd;
    try testing.expectEqualStrings("/tmp/x", cwd);
}

test "Osc7Scanner: ignores non-file URIs" {
    try testing.expect(scanOnce("\x1b]7;http://host/nope\x07") == null);
}

test "Osc7Scanner: two OSC7s in one feed yield the LAST path intact (dangling-slice regression)" {
    // Before the fix, extractPath returned a slice into the reused scan buffer;
    // the second sequence overwrote it, so the returned cwd was garbage. Now
    // the scanner copies into owned storage and the last completed path wins.
    const cwd = scanOnce("\x1b]7;file://h/first/aaa\x07\x1b]7;file://h/second/bbb\x07") orelse return error.NoCwd;
    try testing.expectEqualStrings("/second/bbb", cwd);
}

test "Osc7Scanner: sequence split across two feeds still parses" {
    var scanner = Osc7Scanner{};
    var out: ?[]const u8 = null;
    scanner.feed("\x1b]7;file://host/ho", &out);
    try testing.expect(out == null);
    scanner.feed("me/user\x07", &out);
    try testing.expectEqualStrings("/home/user", out.?);
}

test "containsClearSeq detects FF and CSI 3J" {
    try testing.expect(containsClearSeq("abc\x0cdef"));
    try testing.expect(containsClearSeq("x\x1b[3Jy"));
    try testing.expect(!containsClearSeq("plain text"));
}

/// Tracks whether the child is on the alternate screen and where (in absolute
/// stream offset) the current alt-screen session began. Reattach replay uses
/// this to skip the invisible main-screen history behind a fullscreen app and
/// start from the enter sequence — which is immediately followed by the app's
/// full initial paint — instead of replaying megabytes of dead scrollback.
pub const AltScreenTracker = struct {
    state: State = .normal,
    in_alt: bool = false,
    /// Absolute stream offset of the ESC that started the current alt enter.
    alt_enter_offset: ?u64 = null,
    seq_start: u64 = 0,
    cur_param: u32 = 0,
    matched_param: bool = false,

    const State = enum { normal, esc, csi, private };

    fn isAltParam(p: u32) bool {
        return p == 47 or p == 1047 or p == 1049;
    }

    /// Feed a chunk that begins at absolute stream offset `base`.
    pub fn feed(self: *AltScreenTracker, data: []const u8, base: u64) void {
        for (data, 0..) |byte, i| {
            switch (self.state) {
                .normal => if (byte == 0x1b) {
                    self.state = .esc;
                    self.seq_start = base + i;
                },
                .esc => self.state = if (byte == '[') .csi else .normal,
                .csi => {
                    if (byte == '?') {
                        self.state = .private;
                        self.cur_param = 0;
                        self.matched_param = false;
                    } else {
                        self.state = .normal;
                    }
                },
                .private => switch (byte) {
                    '0'...'9' => self.cur_param = self.cur_param *% 10 +% (byte - '0'),
                    ';' => {
                        if (isAltParam(self.cur_param)) self.matched_param = true;
                        self.cur_param = 0;
                    },
                    'h' => {
                        if (isAltParam(self.cur_param) or self.matched_param) {
                            self.in_alt = true;
                            self.alt_enter_offset = self.seq_start;
                        }
                        self.state = .normal;
                    },
                    'l' => {
                        if (isAltParam(self.cur_param) or self.matched_param) {
                            self.in_alt = false;
                            self.alt_enter_offset = null;
                        }
                        self.state = .normal;
                    },
                    else => self.state = .normal,
                },
            }
        }
    }

    pub fn isIdle(self: *const AltScreenTracker) bool {
        return self.state == .normal;
    }
};

/// How many leading ring bytes to SKIP when replaying a backlog of `ring_len`
/// bytes whose first byte sits at absolute offset `ring_start_abs`.
/// On the alt screen with the enter still in the ring, start at the enter (the
/// full initial paint follows it). Otherwise replay at most `tail_cap` bytes —
/// a torn head is the same status quo as a wrapped ring, and fullscreen apps
/// repaint over it while the tail covers screen + recent scrollback.
pub fn replaySkipBytes(
    in_alt: bool,
    alt_enter_offset: ?u64,
    ring_start_abs: u64,
    ring_len: usize,
    tail_cap: usize,
) usize {
    const cap_skip = if (ring_len > tail_cap) ring_len - tail_cap else 0;
    if (in_alt) {
        if (alt_enter_offset) |enter| {
            if (enter >= ring_start_abs) {
                const alt_skip: usize = @intCast(enter - ring_start_abs);
                if (alt_skip < ring_len) return @max(alt_skip, cap_skip);
            }
        }
    }
    return cap_skip;
}

test "AltScreenTracker: enter/leave with 1049, offsets tracked" {
    var t = AltScreenTracker{};
    t.feed("hello\x1b[?1049h<paint>", 100);
    try testing.expect(t.in_alt);
    try testing.expectEqual(@as(?u64, 105), t.alt_enter_offset);
    t.feed("\x1b[?1049l", 200);
    try testing.expect(!t.in_alt);
    try testing.expect(t.alt_enter_offset == null);
}

test "AltScreenTracker: sequence split across feeds; multi-param; non-alt ignored" {
    var t = AltScreenTracker{};
    t.feed("\x1b[?10", 0);
    t.feed("49h", 5);
    try testing.expect(t.in_alt);
    try testing.expectEqual(@as(?u64, 0), t.alt_enter_offset);

    // Cursor-visibility private mode must not toggle alt state.
    t.feed("\x1b[?25l\x1b[?25h", 10);
    try testing.expect(t.in_alt);

    // Multi-param form with an alt param in the list.
    var t2 = AltScreenTracker{};
    t2.feed("\x1b[?1049;25h", 50);
    try testing.expect(t2.in_alt);
    try testing.expectEqual(@as(?u64, 50), t2.alt_enter_offset);
}

/// Nudge a replay start offset forward to the next line boundary.
///
/// `replaySkipBytes` picks a byte offset arithmetically (`ring_len - tail_cap`),
/// which lands wherever it lands — including the MIDDLE of an escape sequence.
/// The frontend then starts parsing at, say, the `[` of a `\x1b[38;5;250m` and
/// its VT desyncs: colours smear, the screen garbles, and scrollback is wrong
/// until something happens to resynchronise it. Only panes with more than
/// `tail_cap` of output ever skip at all, which is why this shows up on a busy
/// TUI and never on a quiet shell.
///
/// A newline can never appear inside an ANSI escape sequence, so the first LF
/// at or after the cut is always a safe place to begin. The scan is bounded:
/// if no newline turns up within `max_scan`, keep the original offset rather
/// than discard a large amount of history (a garbled first line beats losing
/// the screen).
pub fn alignReplayToLine(data: []const u8, skip: usize, max_scan: usize) usize {
    if (skip == 0 or skip >= data.len) return skip;
    const limit = @min(data.len, skip +| max_scan);
    if (std.mem.indexOfScalarPos(u8, data[0..limit], skip, '\n')) |nl| {
        // Start just AFTER the newline: the line it terminates was cut off.
        return @min(nl + 1, data.len);
    }
    return skip;
}

/// The host's cell size carried by a resize frame, if the sender knew it.
///
/// A resize payload is `cols`,`rows` as big-endian u16, optionally followed by
/// the cell's width and height in pixels. Those two are an extension: a
/// frontend built before them, and `hexe pod attach` on a terminal that reports
/// no pixel size, send four bytes and the pty's pixel fields stay zero -- which
/// is what every pane reported until the pane's own geometry started to matter.
pub fn cellSizeFromResize(payload: []const u8) struct { w: u16, h: u16 } {
    if (payload.len < 8) return .{ .w = 0, .h = 0 };
    return .{
        .w = std.mem.readInt(u16, payload[4..6], .big),
        .h = std.mem.readInt(u16, payload[6..8], .big),
    };
}

/// Where a replay may begin without handing the frontend the middle of a
/// string sequence, and what to prepend when it cannot begin outside one.
pub const ReplayStart = struct {
    skip: usize,
    /// Introducer to write before the replayed bytes. Non-empty only when the
    /// cut is inside a sequence whose terminator is not in the ring: the
    /// frontend then parses the torn remainder as that sequence and discards
    /// it, instead of printing the payload.
    prefix: []const u8 = "",
};

/// Move a replay start out of the middle of a string sequence (APC, DCS, OSC,
/// SOS, PM).
///
/// `alignReplayToLine` resynchronises on the first LF, which covers CSI and
/// every sequence a text program emits. It does not cover a Kitty image: the
/// APC payload is base64, so it contains no LF at all, and it is routinely
/// larger than both the 64 KiB align scan and the 1 MiB replay tail. The cut
/// therefore lands inside the payload, the frontend's parser starts in ground
/// state, and a screenful of base64 prints into the pane on reattach.
///
/// The scan runs from the start of the replay data rather than from the cut,
/// because only the bytes before it say whether the cut is inside a sequence.
/// It is O(ring) once per attach, off the output hot path. A ring whose own
/// head is torn can begin mid-payload; the machine stays in ground until an
/// introducer, so it resynchronises at the payload's own terminator.
pub fn alignReplayOutOfStringSeq(data: []const u8, skip: usize) ReplayStart {
    if (skip == 0 or skip >= data.len) return .{ .skip = skip };

    const State = enum { ground, esc, string, string_esc };
    var state: State = .ground;
    // OSC alone accepts BEL as a terminator; inside an APC or DCS a BEL is
    // payload, and consuming it there would end the sequence early.
    var osc = false;

    for (data[0..skip]) |byte| {
        switch (state) {
            .ground => if (byte == 0x1b) {
                state = .esc;
            },
            .esc => switch (byte) {
                'P', 'X', '^', '_' => {
                    state = .string;
                    osc = false;
                },
                ']' => {
                    state = .string;
                    osc = true;
                },
                0x1b => {},
                else => state = .ground,
            },
            .string => switch (byte) {
                0x1b => state = .string_esc,
                0x07 => if (osc) {
                    state = .ground;
                },
                else => {},
            },
            .string_esc => switch (byte) {
                '\\' => state = .ground,
                0x1b => {},
                else => state = .string,
            },
        }
    }

    switch (state) {
        .ground => return .{ .skip = skip },
        // The cut fell between an ESC and its introducer. Restoring the ESC is
        // enough: the introducer is the next byte replayed.
        .esc => return .{ .skip = skip, .prefix = "\x1b" },
        .string, .string_esc => {},
    }

    if (findStringTerminator(data, skip, osc)) |end| return .{ .skip = end };

    return .{ .skip = skip, .prefix = if (osc) "\x1b]" else "\x1b_" };
}

/// Offset just past the terminator of a string sequence still open at `from`.
fn findStringTerminator(data: []const u8, from: usize, osc: bool) ?usize {
    var i = from;
    while (i < data.len) : (i += 1) {
        if (osc and data[i] == 0x07) return i + 1;
        if (data[i] != 0x1b) continue;
        if (i + 1 >= data.len) return null;
        if (data[i + 1] == '\\') return i + 2;
    }
    return null;
}

/// Whether a replay starting at `skip` omits the alt-screen entry the app is
/// currently inside.
///
/// `replaySkipBytes` returns `@max(alt_skip, cap_skip)`, so an app that has
/// written more than `tail_cap` since entering the alt screen has its
/// `\x1b[?1049h` skipped over — and the enter can also have been evicted from
/// the ring entirely. Either way the frontend replays a full-screen app's paint
/// while its VT is still on the MAIN screen: the alt content lands in
/// scrollback, and scrolling misbehaves because every redraw overwrites it.
/// The caller re-sends the enter sequence when this returns true.
pub fn replayNeedsAltEnter(
    in_alt: bool,
    alt_enter_offset: ?u64,
    ring_start_abs: u64,
    skip: usize,
) bool {
    if (!in_alt) return false;
    const enter = alt_enter_offset orelse return true; // in alt, enter unknown
    if (enter < ring_start_abs) return true; // enter evicted from the ring
    return @as(usize, @intCast(enter - ring_start_abs)) < skip; // skipped past it
}

/// What to prepend so the frontend's VT enters the alt screen before the
/// replayed paint arrives. Matches what the app itself sent.
pub const ALT_ENTER_SEQ = "\x1b[?1049h";

test "cellSizeFromResize treats the cell size as optional" {
    // Four bytes is the payload every sender produced before the cell size
    // existed, and it must still resize the pane rather than being refused.
    const short = [_]u8{ 0, 80, 0, 24 };
    try testing.expectEqual(@as(u16, 0), cellSizeFromResize(&short).w);
    try testing.expectEqual(@as(u16, 0), cellSizeFromResize(&short).h);

    const full = [_]u8{ 0, 80, 0, 24, 0, 9, 0, 19 };
    try testing.expectEqual(@as(u16, 9), cellSizeFromResize(&full).w);
    try testing.expectEqual(@as(u16, 19), cellSizeFromResize(&full).h);

    // A truncated extension is not half a cell size.
    const partial = [_]u8{ 0, 80, 0, 24, 0, 9 };
    try testing.expectEqual(@as(u16, 0), cellSizeFromResize(&partial).w);
}

test "alignReplayOutOfStringSeq clears a cut inside a Kitty image payload" {
    // A Kitty image: APC introducer, base64 body with no LF anywhere, ST.
    const img = "\x1b_Gf=32,s=4,v=4,i=1;" ++ "QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVo=" ++ "\x1b\\";
    const data = "before\n" ++ img ++ "after\n";
    const cut = 7 + 25; // inside the base64 body

    const start = alignReplayOutOfStringSeq(data, cut);
    try testing.expectEqualStrings("", start.prefix);
    try testing.expectEqualStrings("after\n", data[start.skip..]);

    // A cut outside any sequence is left alone.
    try testing.expectEqual(@as(usize, 3), alignReplayOutOfStringSeq(data, 3).skip);
    const past = alignReplayOutOfStringSeq(data, 7 + img.len);
    try testing.expectEqual(@as(usize, 7 + img.len), past.skip);
    try testing.expectEqualStrings("", past.prefix);
}

test "alignReplayOutOfStringSeq re-opens a sequence the ring never terminates" {
    // The image is still being transmitted, so no ST is in the ring: the
    // remainder has to be swallowed as an APC rather than printed.
    const data = "x\x1b_Gf=32,i=1;QUJDREVGR0hJSkt";
    const start = alignReplayOutOfStringSeq(data, 20);
    try testing.expectEqual(@as(usize, 20), start.skip);
    try testing.expectEqualStrings("\x1b_", start.prefix);

    // An unterminated OSC is re-opened as an OSC, which also accepts BEL.
    const osc = "\x1b]0;a very long title that runs past the cut";
    const osc_start = alignReplayOutOfStringSeq(osc, 20);
    try testing.expectEqualStrings("\x1b]", osc_start.prefix);
}

test "alignReplayOutOfStringSeq handles BEL, split ESC and back-to-back chunks" {
    // BEL ends an OSC...
    const bel = "\x1b]0;title\x07rest";
    try testing.expectEqualStrings("rest", bel[alignReplayOutOfStringSeq(bel, 5).skip..]);

    // ...but inside an APC it is payload, not a terminator.
    const apc = "\x1b_G;aa\x07bb\x1b\\tail";
    const apc_start = alignReplayOutOfStringSeq(apc, 5);
    try testing.expectEqualStrings("tail", apc[apc_start.skip..]);

    // A cut between the ESC and its introducer only needs the ESC back.
    const split = "ab\x1b_G;xx\x1b\\";
    const split_start = alignReplayOutOfStringSeq(split, 3);
    try testing.expectEqual(@as(usize, 3), split_start.skip);
    try testing.expectEqualStrings("\x1b", split_start.prefix);

    // Chunked transmission: landing in chunk one resumes at chunk two, which
    // ghostty ignores as a continuation with no loading image. No garbage.
    const chunked = "\x1b_Gm=1;AAAA\x1b\\\x1b_Gm=0;BBBB\x1b\\ok";
    const chunk_start = alignReplayOutOfStringSeq(chunked, 8);
    try testing.expectEqualStrings("\x1b_Gm=0;BBBB\x1b\\ok", chunked[chunk_start.skip..]);
}

test "alignReplayToLine never starts inside an escape sequence" {
    const data = "aaaa\x1b[38;5;250mBBBB\nCCCC\n";
    // A cut landing inside the CSI (offset 5 is the '[') must move to after the
    // next newline rather than feed a half-sequence to the parser.
    const aligned = alignReplayToLine(data, 5, 1024);
    try testing.expect(aligned > 5);
    try testing.expectEqualStrings("CCCC\n", data[aligned..]);

    // Offset 0 is already a clean start.
    try testing.expectEqual(@as(usize, 0), alignReplayToLine(data, 0, 1024));

    // No newline within the budget: keep the original offset rather than
    // throwing away history.
    const no_nl = "abcdefghij";
    try testing.expectEqual(@as(usize, 4), alignReplayToLine(no_nl, 4, 1024));

    // Bounded scan: a newline beyond max_scan must not be chased.
    const xs: [100]u8 = @splat('x');
    const far = "ab" ++ xs ++ "\n";
    try testing.expectEqual(@as(usize, 2), alignReplayToLine(far, 2, 10));
}

test "replayNeedsAltEnter spots a window that skipped the alt entry" {
    // Ring holds [1000..5000). Entered alt at 3000 -> skip 2000 includes it.
    try testing.expect(!replayNeedsAltEnter(true, 3000, 1000, 2000));
    // Same enter, but the tail cap pushed the window past it: must re-send.
    try testing.expect(replayNeedsAltEnter(true, 3000, 1000, 2500));
    // Enter fell off the ring entirely.
    try testing.expect(replayNeedsAltEnter(true, 500, 1000, 3000));
    // In alt but we never saw the enter.
    try testing.expect(replayNeedsAltEnter(true, null, 1000, 0));
    // Main screen: never.
    try testing.expect(!replayNeedsAltEnter(false, null, 1000, 3000));
    try testing.expect(!replayNeedsAltEnter(false, 3000, 1000, 3500));
}

test "replaySkipBytes: alt enter inside ring wins; tail cap otherwise" {
    // Ring holds [1000..5000); alt entered at 3000 -> skip 2000.
    try testing.expectEqual(@as(usize, 2000), replaySkipBytes(true, 3000, 1000, 4000, 1_000_000));
    // Alt enter fell off the ring -> tail cap applies.
    try testing.expectEqual(@as(usize, 3000), replaySkipBytes(true, 500, 1000, 4000, 1000));
    // Main screen: tail cap only.
    try testing.expectEqual(@as(usize, 3000), replaySkipBytes(false, null, 1000, 4000, 1000));
    try testing.expectEqual(@as(usize, 0), replaySkipBytes(false, null, 0, 500, 1000));
    // Alt enter within ring but older than the cap: cap still wins.
    try testing.expectEqual(@as(usize, 3000), replaySkipBytes(true, 1500, 1000, 4000, 1000));
}

test "RingBuffer.copyOut returns the NEWEST bytes when out is smaller than the ring" {
    var backing: [8]u8 = undefined;
    var ring = RingBuffer{ .buf = &backing };
    _ = ring.append("abcdef");

    // Full-size destination: everything, in order.
    var all: [8]u8 = undefined;
    try testing.expectEqual(@as(usize, 6), ring.copyOut(&all));
    try testing.expectEqualStrings("abcdef", all[0..6]);

    // Smaller destination must yield the TAIL, not the head. Copying from the
    // head here is what would replay ancient scrollback on reattach and drop
    // the current screen.
    var tail: [3]u8 = undefined;
    try testing.expectEqual(@as(usize, 3), ring.copyOut(&tail));
    try testing.expectEqualStrings("def", &tail);
}

test "RingBuffer.copyOut returns the newest bytes across a wrap" {
    var backing: [8]u8 = undefined;
    var ring = RingBuffer{ .buf = &backing };
    // Overfill so the ring wraps and drops the oldest bytes.
    _ = ring.append("abcdefgh");
    _ = ring.append("ijk");

    var all: [8]u8 = undefined;
    const n = ring.copyOut(&all);
    try testing.expectEqual(@as(usize, 8), n);
    try testing.expectEqualStrings("defghijk", all[0..n]);

    var tail: [4]u8 = undefined;
    try testing.expectEqual(@as(usize, 4), ring.copyOut(&tail));
    try testing.expectEqualStrings("hijk", &tail);
}
