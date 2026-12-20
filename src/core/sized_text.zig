//! OSC 66 — Kitty text sizing protocol cell placeholders.
//!
//! Stores scaled text spans directly in the VT cell grid via SPUA-B anchor and
//! continuation placeholders so scrolling, erases, alt-screen switches, and row
//! diffing preserve them automatically.

const std = @import("std");

pub const OSC: u32 = 66;
pub const ANCHOR_BASE: u21 = 0x10F100;
pub const MAX_ENTRIES: usize = 256;
pub const CONT_CP: u21 = 0x10F200;
pub const MAX_TEXT_BYTES: usize = 64;

pub const Entry = struct {
    scale: u8 = 1,
    frac_n: u8 = 0,
    frac_d: u8 = 0,
    valign: u8 = 0,
    halign: u8 = 0,
    width: u8 = 0,
    span_cols: u8 = 1,
    span_rows: u8 = 1,
    text: [MAX_TEXT_BYTES]u8 = undefined,
    text_len: u8 = 0,

    pub fn slice(self: *const Entry) []const u8 {
        return self.text[0..self.text_len];
    }

    pub fn eql(a: *const Entry, b: *const Entry) bool {
        return a.scale == b.scale and
            a.frac_n == b.frac_n and
            a.frac_d == b.frac_d and
            a.valign == b.valign and
            a.halign == b.halign and
            a.width == b.width and
            a.span_cols == b.span_cols and
            a.span_rows == b.span_rows and
            std.mem.eql(u8, a.slice(), b.slice());
    }

    /// Format as `\x1b]66;<meta>;<text>\x1b\\` into `buf`.
    pub fn formatOsc66(self: *const Entry, buf: []u8) ?[]const u8 {
        var pos: usize = 0;
        const prefix = "\x1b]66;";
        if (buf.len < prefix.len + self.text_len + 48) return null;
        @memcpy(buf[pos .. pos + prefix.len], prefix);
        pos += prefix.len;

        var need_colon = false;
        if (self.scale != 1) {
            const s = std.fmt.bufPrint(buf[pos..], "s={d}", .{self.scale}) catch return null;
            pos += s.len;
            need_colon = true;
        }
        if (self.width > 0) {
            const s = std.fmt.bufPrint(buf[pos..], "{s}w={d}", .{ if (need_colon) ":" else "", self.width }) catch return null;
            pos += s.len;
            need_colon = true;
        }
        if (self.frac_n > 0 and self.frac_d > 0) {
            const s = std.fmt.bufPrint(buf[pos..], "{s}n={d}:d={d}", .{ if (need_colon) ":" else "", self.frac_n, self.frac_d }) catch return null;
            pos += s.len;
            need_colon = true;
        }
        if (self.valign > 0) {
            const s = std.fmt.bufPrint(buf[pos..], "{s}v={d}", .{ if (need_colon) ":" else "", self.valign }) catch return null;
            pos += s.len;
            need_colon = true;
        }
        if (self.halign > 0) {
            const s = std.fmt.bufPrint(buf[pos..], "{s}h={d}", .{ if (need_colon) ":" else "", self.halign }) catch return null;
            pos += s.len;
        }

        if (pos + 1 + self.text_len + 2 > buf.len) return null;
        buf[pos] = ';';
        pos += 1;
        @memcpy(buf[pos .. pos + self.text_len], self.slice());
        pos += self.text_len;
        buf[pos] = 0x1b;
        buf[pos + 1] = '\\';
        pos += 2;
        return buf[0..pos];
    }
};

pub const State = struct {
    entries: [MAX_ENTRIES]Entry = undefined,
    count: u16 = 0,
    next_evict: u8 = 0,

    pub fn intern(self: *State, wanted: Entry) u8 {
        const limit: usize = @min(@as(usize, self.count), MAX_ENTRIES);
        for (self.entries[0..limit], 0..) |*e, i| {
            if (e.eql(&wanted)) return @intCast(i);
        }
        if (self.count < MAX_ENTRIES) {
            const id: u8 = @intCast(self.count);
            self.entries[id] = wanted;
            self.count += 1;
            return id;
        }
        const id = self.next_evict;
        self.entries[id] = wanted;
        self.next_evict +%= 1;
        return id;
    }

    pub fn entry(self: *const State, id: u8) ?*const Entry {
        if (id >= self.count) return null;
        return &self.entries[id];
    }
};

pub fn entryId(cp: u21) ?u8 {
    if (cp < ANCHOR_BASE or cp >= ANCHOR_BASE + MAX_ENTRIES) return null;
    return @intCast(cp - ANCHOR_BASE);
}

pub fn isCont(cp: u21) bool {
    return cp == CONT_CP;
}

pub fn anchorCp(id: u8) u21 {
    return ANCHOR_BASE + @as(u21, id);
}

fn isWideCp(cp: u21) bool {
    if (cp >= 0x1100 and cp <= 0x115F) return true;
    if (cp >= 0x2E80 and cp <= 0xA4CF and cp != 0x303F) return true;
    if (cp >= 0xAC00 and cp <= 0xD7A3) return true;
    if (cp >= 0xF900 and cp <= 0xFAFF) return true;
    if (cp >= 0xFE10 and cp <= 0xFE6F) return true;
    if (cp >= 0xFF01 and cp <= 0xFF60) return true;
    if (cp >= 0x1F300 and cp <= 0x1FAFF) return true;
    return false;
}

/// Parse OSC 66 parameter body (`<meta>;<text>`) into a sizing entry.
pub fn parse(params: []const u8) ?Entry {
    const sep = std.mem.indexOfScalar(u8, params, ';') orelse return null;
    const meta = params[0..sep];
    const text = params[sep + 1 ..];
    if (text.len == 0 or text.len > MAX_TEXT_BYTES) return null;

    var out: Entry = .{};
    var it = std.mem.splitScalar(u8, meta, ':');
    while (it.next()) |kv| {
        if (kv.len < 3 or kv[1] != '=') continue;
        const val = std.fmt.parseUnsigned(u8, kv[2..], 10) catch continue;
        switch (kv[0]) {
            's' => if (val >= 1 and val <= 7) {
                out.scale = val;
            },
            'w' => if (val <= 7) {
                out.width = val;
            },
            'n' => if (val <= 15) {
                out.frac_n = val;
            },
            'd' => if (val <= 15) {
                out.frac_d = val;
            },
            'v' => if (val <= 2) {
                out.valign = val;
            },
            'h' => if (val <= 2) {
                out.halign = val;
            },
            else => {},
        }
    }

    var base_cols: usize = 0;
    if (out.width > 0) {
        base_cols = out.width;
    } else {
        const view = std.unicode.Utf8View.init(text) catch return null;
        var cp_it = view.iterator();
        while (cp_it.nextCodepoint()) |cp| {
            base_cols += if (isWideCp(cp)) 2 else 1;
        }
    }
    if (base_cols == 0) return null;

    const total_cols = @min(base_cols * @as(usize, out.scale), 64);
    out.span_cols = @intCast(total_cols);
    out.span_rows = out.scale;
    @memcpy(out.text[0..text.len], text);
    out.text_len = @intCast(text.len);
    return out;
}

test "parse and format OSC 66 s=2 single icon" {
    const e = parse("s=2;\xef\x81\xbb").?;
    try std.testing.expectEqual(@as(u8, 2), e.scale);
    try std.testing.expectEqual(@as(u8, 2), e.span_cols);
    try std.testing.expectEqual(@as(u8, 2), e.span_rows);
    var buf: [128]u8 = undefined;
    const enc = e.formatOsc66(&buf).?;
    try std.testing.expectEqualStrings("\x1b]66;s=2;\xef\x81\xbb\x1b\\", enc);
}

test "intern deduplicates identical entries" {
    var st: State = .{};
    const e1 = parse("s=2;A").?;
    const e2 = parse("s=2;A").?;
    const e3 = parse("s=2;B").?;
    const id1 = st.intern(e1);
    const id2 = st.intern(e2);
    const id3 = st.intern(e3);
    try std.testing.expectEqual(id1, id2);
    try std.testing.expect(id1 != id3);
    try std.testing.expectEqual(@as(u16, 2), st.count);
}
