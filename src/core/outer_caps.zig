const std = @import("std");

/// Extended OSC capabilities discovered from the outer host terminal (`term`).
pub const OuterExtOscCaps = struct {
    has_44103: bool = false,
    has_44104: bool = false,
    has_44200: bool = false,
    has_44205: bool = false,
    has_44300: bool = false,
    has_44600: bool = false,
    has_44700: bool = false,
    has_cur_anchor: bool = false,
    has_panel_grad: bool = false,
    has_stack_ctx: bool = false,
    window_pad: u8 = 0,
    uikit_have_buf: [96]u8 = undefined,
    uikit_have_len: u8 = 0,

    pub fn uikitHaveBody(self: *const OuterExtOscCaps) []const u8 {
        if (self.uikit_have_len == 0) return "44600;have;1";
        return self.uikit_have_buf[0..self.uikit_have_len];
    }

    pub fn fromEnv() OuterExtOscCaps {
        const spec = std.c.getenv("TERM_EXT_OSC") orelse return .{};
        return parseTermExtOsc(std.mem.span(spec));
    }

    pub fn parseTermExtOsc(spec: []const u8) OuterExtOscCaps {
        var caps: OuterExtOscCaps = .{};
        var it = std.mem.splitScalar(u8, spec, ',');
        while (it.next()) |raw| {
            const tok = std.mem.trim(u8, raw, " \t");
            const colon = std.mem.indexOfScalar(u8, tok, ':') orelse continue;
            const code = tok[0..colon];
            const ver = tok[colon + 1 ..];
            if (ver.len == 0) continue;
            if (std.mem.eql(u8, code, "44103")) {
                caps.has_44103 = true;
            } else if (std.mem.eql(u8, code, "44104")) {
                caps.has_44104 = true;
            } else if (std.mem.eql(u8, code, "44200")) {
                caps.has_44200 = true;
            } else if (std.mem.eql(u8, code, "44205")) {
                caps.has_44205 = true;
            } else if (std.mem.eql(u8, code, "44300")) {
                caps.has_44300 = true;
            } else if (std.mem.eql(u8, code, "44600")) {
                caps.has_44600 = true;
            } else if (std.mem.eql(u8, code, "44700")) {
                caps.has_44700 = true;
            }
        }
        return caps;
    }

    /// Parse an outer terminal OSC reply body such as `44000;have;44000:1,...`
    /// or `44200;have;1;max=63,...,cur,panel-grad`.
    pub fn applyOscReply(self: *OuterExtOscCaps, body: []const u8) bool {
        if (std.mem.startsWith(u8, body, "44000;have;")) {
            const parsed = parseTermExtOsc(body["44000;have;".len..]);
            self.has_44103 = self.has_44103 or parsed.has_44103;
            self.has_44104 = self.has_44104 or parsed.has_44104;
            self.has_44200 = self.has_44200 or parsed.has_44200;
            self.has_44205 = self.has_44205 or parsed.has_44205;
            self.has_44300 = self.has_44300 or parsed.has_44300;
            self.has_44600 = self.has_44600 or parsed.has_44600;
            self.has_44700 = self.has_44700 or parsed.has_44700;
            return true;
        }
        if (std.mem.startsWith(u8, body, "44700;have;")) {
            self.has_44700 = true;
            return true;
        }
        if (std.mem.startsWith(u8, body, "44600;have;")) {
            self.has_44600 = true;
            const n = @min(body.len, self.uikit_have_buf.len);
            @memcpy(self.uikit_have_buf[0..n], body[0..n]);
            self.uikit_have_len = @intCast(n);
            if (parseUikitPad(body["44600;have;".len..])) |px| {
                self.window_pad = px;
            }
            return true;
        }
        if (std.mem.startsWith(u8, body, "44600;ev;id=_theme;")) {
            if (parseUikitPad(body["44600;ev;id=_theme;".len..])) |px| {
                self.window_pad = px;
            }
            return true;
        }
        if (std.mem.startsWith(u8, body, "44200;have;")) {
            self.has_44200 = true;
            const rest = body["44200;have;".len..];
            if (std.mem.indexOfScalar(u8, rest, ';')) |semi| {
                var it = std.mem.splitScalar(u8, rest[semi + 1 ..], ',');
                while (it.next()) |feat| {
                    if (std.mem.eql(u8, feat, "cur")) self.has_cur_anchor = true;
                    if (std.mem.eql(u8, feat, "panel-grad")) self.has_panel_grad = true;
                    if (std.mem.eql(u8, feat, "iso-stack")) self.has_stack_ctx = true;
                }
            }
            return true;
        }
        return false;
    }

    /// Build the `TERM_EXT_OSC` capability list advertised to inner hexe panes.
    pub fn childExtOscSpec(self: OuterExtOscCaps, buf: []u8) []const u8 {
        const base = "44000:1,44100:1,44101:1,44102:1,44400:1,44401:1";
        if (!self.has_44200) {
            return std.fmt.bufPrint(buf, "{s}", .{base}) catch base;
        }
        const tail_44600 = if (self.has_44600) ",44600:1" else "";
        if (self.has_44205 and self.has_44300) {
            return std.fmt.bufPrint(buf, "{s},44200:1,44201:1,44202:1,44203:1,44205:1,44300:1{s}", .{ base, tail_44600 }) catch base;
        }
        if (self.has_44300) {
            return std.fmt.bufPrint(buf, "{s},44200:1,44201:1,44202:1,44203:1,44300:1{s}", .{ base, tail_44600 }) catch base;
        }
        return std.fmt.bufPrint(buf, "{s},44200:1,44201:1,44202:1,44203:1{s}", .{ base, tail_44600 }) catch base;
    }
};

fn parseUikitPad(rest: []const u8) ?u8 {
    var it = std.mem.splitScalar(u8, rest, ';');
    while (it.next()) |tok| {
        if (std.mem.startsWith(u8, tok, "pad=")) {
            const n = std.fmt.parseInt(u16, tok["pad=".len..], 10) catch continue;
            return @intCast(@min(n, 128));
        }
    }
    return null;
}

test "OuterExtOscCaps parses TERM_EXT_OSC and OSC replies" {
    var caps = OuterExtOscCaps.parseTermExtOsc("44000:1,44102:1,44104:1,44200:1,44300:1");
    try std.testing.expect(caps.has_44104);
    try std.testing.expect(caps.has_44200);
    try std.testing.expect(caps.has_44300);
    try std.testing.expect(!caps.has_44205);

    try std.testing.expect(caps.applyOscReply("44000;have;44000:1,44205:1"));
    try std.testing.expect(caps.has_44205);

    try std.testing.expect(caps.applyOscReply("44200;have;1;max=63,z,cur,panel-grad"));
    try std.testing.expect(caps.has_cur_anchor);
    try std.testing.expect(caps.has_panel_grad);

    try std.testing.expect(caps.applyOscReply("44600;have;1;theme=tsugumori;glass=1;motion=full;pad=36"));
    try std.testing.expect(caps.has_44600);
    try std.testing.expectEqual(@as(u8, 36), caps.window_pad);

    try std.testing.expect(caps.applyOscReply("44700;have;1;hold,tap-dance,combo,sequence,layer,wheel,stages,prior-idle"));
    try std.testing.expect(caps.has_44700);

    var buf: [160]u8 = undefined;
    const child = caps.childExtOscSpec(&buf);
    try std.testing.expect(std.mem.indexOf(u8, child, "44200:1") != null);
    try std.testing.expect(std.mem.indexOf(u8, child, "44205:1") != null);
    try std.testing.expect(std.mem.indexOf(u8, child, "44300:1") != null);
    try std.testing.expect(std.mem.indexOf(u8, child, "44700:1") == null);
}
