const std = @import("std");
const vaxis = @import("vaxis");
const ghostty = @import("ghostty-vt");
const log = std.log.scoped(.style);

/// Color representation - compatible with mux/render_types.zig Color
pub const Color = union(enum) {
    none,
    palette: u8, // 0-255
    rgb: RGB,

    pub const RGB = struct {
        r: u8,
        g: u8,
        b: u8,
    };

    /// Parse a color from string.
    /// Supports ANSI names ("red"), palette indices ("237"), "#RGB"/"#RRGGBB",
    /// "rgb(r,g,b)", "rgb:r/g/b", "rgbi:...", and X11 color names.
    pub fn parse(str: []const u8) ?Color {
        const trimmed = std.mem.trim(u8, str, " \t");
        if (trimmed.len == 0) return null;

        if (fromName(trimmed)) |c| return c;

        if (std.fmt.parseInt(u8, trimmed, 10)) |num| {
            return .{ .palette = num };
        } else |_| {}

        if (parseCssRgb(trimmed)) |rgb| return .{ .rgb = rgb };

        if (ghostty.color.RGB.parse(trimmed)) |rgb| {
            return .{ .rgb = .{ .r = rgb.r, .g = rgb.g, .b = rgb.b } };
        } else |err| {
            log.debug("failed to parse color '{s}': {}", .{ trimmed, err });
            return null;
        }
    }

    fn parseCssRgb(str: []const u8) ?RGB {
        if (!std.mem.startsWith(u8, str, "rgb(") or str[str.len - 1] != ')') return null;
        var it = std.mem.splitScalar(u8, str[4 .. str.len - 1], ',');
        const r = std.fmt.parseInt(u8, std.mem.trim(u8, it.next() orelse return null, " \t"), 10) catch return null;
        const g = std.fmt.parseInt(u8, std.mem.trim(u8, it.next() orelse return null, " \t"), 10) catch return null;
        const b = std.fmt.parseInt(u8, std.mem.trim(u8, it.next() orelse return null, " \t"), 10) catch return null;
        if (it.next() != null) return null;
        return .{ .r = r, .g = g, .b = b };
    }

    /// Named color lookup
    pub fn fromName(name: []const u8) ?Color {
        const names = std.StaticStringMap(u8).initComptime(.{
            .{ "black", 0 },
            .{ "red", 1 },
            .{ "green", 2 },
            .{ "yellow", 3 },
            .{ "blue", 4 },
            .{ "magenta", 5 },
            .{ "purple", 5 },
            .{ "cyan", 6 },
            .{ "white", 7 },
            .{ "bright_black", 8 },
            .{ "bright_red", 9 },
            .{ "bright_green", 10 },
            .{ "bright_yellow", 11 },
            .{ "bright_blue", 12 },
            .{ "bright_magenta", 13 },
            .{ "bright_cyan", 14 },
            .{ "bright_white", 15 },
        });

        if (names.get(name)) |idx| {
            return .{ .palette = idx };
        }
        return null;
    }

    /// Convert to libvaxis color representation.
    pub fn toVaxis(self: Color) vaxis.Color {
        return switch (self) {
            .none => .default,
            .palette => |idx| .{ .index = idx },
            .rgb => |rgb| .{ .rgb = .{ rgb.r, rgb.g, rgb.b } },
        };
    }
};

/// Style with foreground, background, and attributes
pub const Style = struct {
    fg: Color = .none,
    bg: Color = .none,
    bold: bool = false,
    italic: bool = false,
    underline: bool = false,
    dim: bool = false,

    /// Parse a style string like "bold bg:237 fg:15" or "bg:1 fg:0"
    pub fn parse(str: []const u8) Style {
        var result = Style{};
        var iter = std.mem.tokenizeAny(u8, str, " \t");

        while (iter.next()) |token| {
            // Check for fg:COLOR or bg:COLOR
            if (std.mem.startsWith(u8, token, "fg:")) {
                if (Color.parse(token[3..])) |c| {
                    result.fg = c;
                }
            } else if (std.mem.startsWith(u8, token, "bg:")) {
                if (Color.parse(token[3..])) |c| {
                    result.bg = c;
                }
            } else if (std.mem.eql(u8, token, "bold")) {
                result.bold = true;
            } else if (std.mem.eql(u8, token, "italic")) {
                result.italic = true;
            } else if (std.mem.eql(u8, token, "underline")) {
                result.underline = true;
            } else if (std.mem.eql(u8, token, "dim")) {
                result.dim = true;
            } else {
                // Try as a color name or number (defaults to foreground)
                if (Color.parse(token)) |c| {
                    result.fg = c;
                }
            }
        }

        return result;
    }

    /// Check if style has any attributes set
    pub fn isEmpty(self: Style) bool {
        return self.fg == .none and self.bg == .none and
            !self.bold and !self.italic and !self.underline and !self.dim;
    }

    /// Convert to libvaxis style representation.
    pub fn toVaxis(self: Style) vaxis.Style {
        return .{
            .fg = self.fg.toVaxis(),
            .bg = self.bg.toVaxis(),
            .bold = self.bold,
            .italic = self.italic,
            .dim = self.dim,
            .ul_style = if (self.underline) .single else .off,
        };
    }
};

test "Color.parse supports ANSI, palette, hex, rgb(), and X11 names" {
    const testing = std.testing;
    try testing.expectEqual(Color{ .palette = 1 }, Color.parse("red").?);
    try testing.expectEqual(Color{ .palette = 237 }, Color.parse("237").?);
    try testing.expectEqual(Color{ .rgb = .{ .r = 0xff, .g = 0x55, .b = 0x00 } }, Color.parse("#ff5500").?);
    try testing.expectEqual(Color{ .rgb = .{ .r = 0xff, .g = 0x55, .b = 0x00 } }, Color.parse("rgb(255, 85, 0)").?);
    try testing.expectEqual(Color{ .rgb = .{ .r = 0xff, .g = 0x55, .b = 0x00 } }, Color.parse("rgb:ff/55/00").?);
    try testing.expectEqual(Color{ .rgb = .{ .r = 0x64, .g = 0x95, .b = 0xed } }, Color.parse("cornflowerblue").?);
}
