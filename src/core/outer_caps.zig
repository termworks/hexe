const std = @import("std");

/// Extended OSC capabilities discovered from the outer host terminal (`term`).
pub const OuterExtOscCaps = struct {
    has_44103: bool = false,
    has_44104: bool = false,
    has_44200: bool = false,
    has_44205: bool = false,
    has_44300: bool = false,
    has_44401: bool = false,
    has_44500: bool = false,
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

    pub fn isDisabledValue(val: ?[]const u8) bool {
        const raw = val orelse return false;
        const s = std.mem.trim(u8, raw, " \t\r\n");
        if (s.len == 0) return false;
        if (std.ascii.eqlIgnoreCase(s, "0") or std.ascii.eqlIgnoreCase(s, "false") or
            std.ascii.eqlIgnoreCase(s, "no") or std.ascii.eqlIgnoreCase(s, "off"))
        {
            return false;
        }
        return true;
    }

    pub fn isDisabled() bool {
        const raw = std.c.getenv("NO_OSC44XXX") orelse return false;
        return isDisabledValue(std.mem.span(raw));
    }

    pub fn fromEnv() OuterExtOscCaps {
        if (isDisabled()) return .{};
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
            } else if (std.mem.eql(u8, code, "44401")) {
                caps.has_44401 = true;
            } else if (std.mem.eql(u8, code, "44500") or std.mem.eql(u8, code, "44501") or std.mem.eql(u8, code, "44502") or std.mem.eql(u8, code, "44503")) {
                caps.has_44500 = true;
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
        if (isDisabled()) return false;
        if (std.mem.startsWith(u8, body, "44000;have;")) {
            const parsed = parseTermExtOsc(body["44000;have;".len..]);
            self.has_44103 = self.has_44103 or parsed.has_44103;
            self.has_44104 = self.has_44104 or parsed.has_44104;
            self.has_44200 = self.has_44200 or parsed.has_44200;
            self.has_44205 = self.has_44205 or parsed.has_44205;
            self.has_44300 = self.has_44300 or parsed.has_44300;
            self.has_44401 = self.has_44401 or parsed.has_44401;
            self.has_44500 = self.has_44500 or parsed.has_44500;
            self.has_44600 = self.has_44600 or parsed.has_44600;
            self.has_44700 = self.has_44700 or parsed.has_44700;
            return true;
        }
        if (std.mem.startsWith(u8, body, "44104;have;")) {
            self.has_44104 = true;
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

    /// Build the `TERM_EXT_OSC` capability list representing only outer terminal support.
    pub fn outerExtOscSpec(self: OuterExtOscCaps, buf: []u8) []const u8 {
        var w = std.Io.Writer.fixed(buf);
        var first = true;
        const append = struct {
            fn f(wr: *std.Io.Writer, is_first: *bool, tok: []const u8) void {
                if (!is_first.*) wr.writeByte(',') catch return;
                wr.writeAll(tok) catch return;
                is_first.* = false;
            }
        }.f;
        if (self.has_44103) append(&w, &first, "44103:1");
        if (self.has_44104) append(&w, &first, "44104:1");
        if (self.has_44200) append(&w, &first, "44200:1,44201:1,44202:1,44203:1");
        if (self.has_44205) append(&w, &first, "44205:1");
        if (self.has_44300) append(&w, &first, "44300:1");
        if (self.has_44401) append(&w, &first, "44401:1");
        if (self.has_44500) append(&w, &first, "44500:1,44501:1,44502:1,44503:1");
        if (self.has_44600) append(&w, &first, "44600:1");
        if (self.has_44700) append(&w, &first, "44700:1");
        return w.buffered();
    }

    /// Build the `TERM_EXT_OSC` capability list advertised to inner hexe panes.
    pub fn childExtOscSpec(self: OuterExtOscCaps, buf: []u8) []const u8 {
        const base = "44000:1,44100:1,44101:1,44102:1,44400:1,44401:1";
        var w = std.Io.Writer.fixed(buf);
        w.writeAll(base) catch return base;
        if (self.has_44104) w.writeAll(",44104:1") catch {};
        if (self.has_44200) {
            w.writeAll(",44200:1,44201:1,44202:1,44203:1") catch {};
            if (self.has_44205) w.writeAll(",44205:1") catch {};
            if (self.has_44300) w.writeAll(",44300:1") catch {};
            if (self.has_44600) w.writeAll(",44600:1") catch {};
        }
        if (self.has_44500) w.writeAll(",44500:1,44501:1,44502:1,44503:1") catch {};
        return w.buffered();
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

    var buf: [256]u8 = undefined;
    const child = caps.childExtOscSpec(&buf);
    try std.testing.expect(std.mem.indexOf(u8, child, "44104:1") != null);
    try std.testing.expect(std.mem.indexOf(u8, child, "44200:1") != null);
    try std.testing.expect(std.mem.indexOf(u8, child, "44205:1") != null);
    try std.testing.expect(std.mem.indexOf(u8, child, "44300:1") != null);
    try std.testing.expect(std.mem.indexOf(u8, child, "44700:1") == null);

    var obuf: [256]u8 = undefined;
    const empty_outer = (OuterExtOscCaps{}).outerExtOscSpec(&obuf);
    try std.testing.expectEqual(@as(usize, 0), empty_outer.len);
    const no_44401_outer = caps.outerExtOscSpec(&obuf);
    try std.testing.expect(std.mem.indexOf(u8, no_44401_outer, "44401:1") == null);
    try std.testing.expect(std.mem.indexOf(u8, no_44401_outer, "44200:1") != null);

    try std.testing.expect(OuterExtOscCaps.isDisabledValue("1"));
    try std.testing.expect(OuterExtOscCaps.isDisabledValue("true"));
    try std.testing.expect(!OuterExtOscCaps.isDisabledValue(null));
    try std.testing.expect(!OuterExtOscCaps.isDisabledValue(""));
    try std.testing.expect(!OuterExtOscCaps.isDisabledValue("0"));
    try std.testing.expect(!OuterExtOscCaps.isDisabledValue("false"));
    try std.testing.expect(!OuterExtOscCaps.isDisabledValue("off"));
}
