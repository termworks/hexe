const core = @import("core");
const vaxis = @import("vaxis");

pub fn colorToVaxis(c: core.style.Color) vaxis.Color {
    return switch (c) {
        .none => .default,
        .palette => |idx| .{ .index = idx },
        .rgb => |rgb| .{ .rgb = .{ rgb.r, rgb.g, rgb.b } },
    };
}

pub fn styleToVaxis(s: core.style.Style) vaxis.Style {
    return .{
        .fg = colorToVaxis(s.fg),
        .bg = colorToVaxis(s.bg),
        .bold = s.bold,
        .italic = s.italic,
        .dim = s.dim,
        .ul_style = if (s.underline) .single else .off,
    };
}
