const std = @import("std");

pub const Osc7Scanner = struct {
    state: State = .normal,
    buf: [4096]u8 = undefined,
    len: usize = 0,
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
                const n = @min(path.len, self.cwd_buf.len);
                @memcpy(self.cwd_buf[0..n], path[0..n]);
                self.cwd_len = n;
                out_cwd.* = self.cwd_buf[0..n];
            }
        }
    }
};

/// Parse optional host cell pixel dimensions from a resize payload
/// (`cols:u16, rows:u16 [, cell_w:u16, cell_h:u16]` big-endian).
pub fn cellSizeFromResize(payload: []const u8) struct { w: u16, h: u16 } {
    if (payload.len < 8) return .{ .w = 0, .h = 0 };
    return .{
        .w = std.mem.readInt(u16, payload[4..6], .big),
        .h = std.mem.readInt(u16, payload[6..8], .big),
    };
}

const testing = std.testing;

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

test "Osc7Scanner: two OSC7s in one feed yield the LAST path intact" {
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

test "cellSizeFromResize treats the cell size as optional" {
    const short = [_]u8{ 0, 80, 0, 24 };
    try testing.expectEqual(@as(u16, 0), cellSizeFromResize(&short).w);
    try testing.expectEqual(@as(u16, 0), cellSizeFromResize(&short).h);

    const full = [_]u8{ 0, 80, 0, 24, 0, 9, 0, 19 };
    try testing.expectEqual(@as(u16, 9), cellSizeFromResize(&full).w);
    try testing.expectEqual(@as(u16, 19), cellSizeFromResize(&full).h);

    const partial = [_]u8{ 0, 80, 0, 24, 0, 9 };
    try testing.expectEqual(@as(u16, 0), cellSizeFromResize(&partial).w);
}
