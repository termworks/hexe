const std = @import("std");
const pop = @import("pop");
const vaxis_style = @import("vaxis_style.zig");
const core = @import("core");
const vaxis = @import("vaxis");
const Renderer = @import("render_core.zig").Renderer;
const Color = core.style.Color;
const status_layers_mod = @import("status_layers.zig");
const statusbar = @import("statusbar.zig");
const text_width = @import("text_width.zig");

fn writeJsonStrVal(w: anytype, s: []const u8) void {
    w.writeByte('"') catch return;
    for (s) |ch| {
        switch (ch) {
            '"' => w.writeAll("\\\"") catch return,
            '\\' => w.writeAll("\\\\") catch return,
            '\n' => w.writeAll("\\n") catch return,
            '\r' => w.writeAll("\\r") catch return,
            '\t' => w.writeAll("\\t") catch return,
            else => if (ch >= 0x20) w.writeByte(ch) catch return,
        }
    }
    w.writeByte('"') catch return;
}

fn putChar(renderer: *Renderer, x: u16, y: u16, cp: u21, fg: ?Color, bg: ?Color, bold: bool) void {
    var buf: [4]u8 = undefined;
    const grapheme: []const u8 = if (cp < 128)
        buf[0..blk: {
            buf[0] = @intCast(cp);
            break :blk 1;
        }]
    else blk: {
        const n = std.unicode.utf8Encode(cp, &buf) catch |err| {
            core.logging.logError("terminal", "notification glyph encode failed", err);
            return;
        };
        break :blk buf[0..n];
    };

    var style: vaxis.Style = .{ .bold = bold };
    if (fg) |c| style.fg = vaxis_style.colorToVaxis(c);
    if (bg) |c| style.bg = vaxis_style.colorToVaxis(c);

    renderer.setVaxisCell(x, y, .{
        .char = .{ .grapheme = grapheme, .width = 1 },
        .style = style,
    });
}

pub fn renderFull(self: *pop.notification.NotificationManager, renderer: *Renderer, screen_width: u16, screen_height: u16) void {
    renderInBounds(self, renderer, 0, 0, screen_width, screen_height, true);
}

/// Render a notification onto a frosted rounded glass overlay layer (`z = 55`).
pub fn renderInBoundsGlass(
    self: *pop.notification.NotificationManager,
    bounds_x: u16,
    bounds_y: u16,
    bounds_width: u16,
    bounds_height: u16,
    is_mux_realm: bool,
    layers: *status_layers_mod.StatusLayerState,
    layer_name: []const u8,
) void {
    const notif = self.current orelse return;
    const style = notif.style;
    const max_msg_width = bounds_width -| 4;
    if (max_msg_width == 0) return;

    const clipped = text_width.clipTextToWidth(notif.message, max_msg_width);
    const msg_width: u16 = @intCast(vaxis.gwidth.gwidth(clipped, .unicode));
    if (msg_width == 0) return;

    const box_width = @min(msg_width + 4, bounds_width);
    const x: u16 = switch (style.alignment) {
        .left => bounds_x,
        .center => bounds_x + (bounds_width -| box_width) / 2,
        .right => bounds_x + bounds_width -| box_width,
    };
    const y: u16 = if (is_mux_realm)
        bounds_y + style.offset
    else
        bounds_y + bounds_height -| 1 -| style.offset;

    var notif_chrome: ?core.regions.LayerChrome = null;
    if (core.regions.active) |registry| {
        var extra_buf: [512]u8 = undefined;
        var ew = std.Io.Writer.fixed(&extra_buf);
        ew.writeAll("\"message\":") catch {};
        writeJsonStrVal(&ew, clipped);
        ew.print(",\"realm\":\"{s}\"", .{if (is_mux_realm) "mux" else "pane"}) catch {};
        const snap = registry.snapshot(.{
            .selector = "hexe.notif",
            .mode = .run,
            .width = bounds_width,
            .height = 1,
            .key_suffix = layer_name,
            .exec = layers.painter_exec,
            .layer = true,
        }, .{
            .now_ms = @intCast(core.compat.milliTimestamp()),
            .extra_json = ew.buffered(),
        });
        if (snap.done) {
            notif_chrome = snap.layer_chrome;
            const rw = statusbar.runsWidth(snap.runs);
            if (rw > 0) {
                const pbox_w = @min(rw, bounds_width);
                const px: u16 = switch (style.alignment) {
                    .left => bounds_x,
                    .center => bounds_x + (bounds_width -| pbox_w) / 2,
                    .right => bounds_x + bounds_width -| pbox_w,
                };
                layers.stageOverlayRunsWithChrome(
                    layer_name,
                    "",
                    55,
                    px,
                    y,
                    pbox_w,
                    "p1",
                    55,
                    "bg+10",
                    "bg+4",
                    88,
                    18,
                    10,
                    16,
                    6,
                    false,
                    snap.runs,
                    snap.stale,
                    snap.pills,
                    snap.layer_chrome,
                );
                return;
            }
        }
    }

    var buf: [512]u8 = undefined;
    const ansi = std.fmt.bufPrint(&buf, "\x1b[1;1H\x1b[38;5;1m● \x1b[1;39m{s} \x1b[0m", .{clipped}) catch return;
    layers.stageOverlayCardWithChrome(
        layer_name,
        "",
        55,
        x,
        y,
        box_width,
        1,
        "p1",
        55,
        "bg+10",
        "bg+4",
        88,
        18,
        10,
        16,
        6,
        false,
        ansi,
        &.{},
        notif_chrome,
    );
}

pub fn renderInBounds(
    self: *pop.notification.NotificationManager,
    renderer: *Renderer,
    bounds_x: u16,
    bounds_y: u16,
    bounds_width: u16,
    bounds_height: u16,
    is_mux_realm: bool,
) void {
    const notif = self.current orelse return;
    const style = notif.style;

    const max_msg_width = bounds_width -| style.padding_x * 2;
    if (max_msg_width == 0) return;

    const clipped = text_width.clipTextToWidth(notif.message, max_msg_width);
    const msg_width = vaxis.gwidth.gwidth(clipped, .unicode);
    if (msg_width == 0) return;

    const box_width = msg_width + style.padding_x * 2;
    const box_height: u16 = 1 + style.padding_y * 2;

    const x: u16 = switch (style.alignment) {
        .left => bounds_x,
        .center => bounds_x + (bounds_width -| box_width) / 2,
        .right => bounds_x + bounds_width -| box_width,
    };

    const y: u16 = if (is_mux_realm)
        bounds_y + style.offset
    else
        bounds_y + bounds_height -| box_height -| style.offset;

    var yi: u16 = 0;
    while (yi < box_height) : (yi += 1) {
        var xi: u16 = 0;
        while (xi < box_width) : (xi += 1) {
            putChar(renderer, x + xi, y + yi, ' ', toRenderColor(style.fg), toRenderColor(style.bg), false);
        }
    }

    const text_y = y + style.padding_y;
    const text_x = x + style.padding_x;
    renderTextWithVaxis(renderer, text_x, text_y, clipped, style);
}

fn toVaxisStyle(style: pop.notification.Style) vaxis.Style {
    return .{
        .fg = switch (style.fg) {
            .none => .default,
            .palette => |idx| .{ .index = idx },
            .rgb => |rgb| .{ .rgb = .{ rgb.r, rgb.g, rgb.b } },
        },
        .bg = switch (style.bg) {
            .none => .default,
            .palette => |idx| .{ .index = idx },
            .rgb => |rgb| .{ .rgb = .{ rgb.r, rgb.g, rgb.b } },
        },
        .bold = style.bold,
    };
}

fn renderTextWithVaxis(renderer: *Renderer, start_x: u16, y: u16, text: []const u8, style: pop.notification.Style) void {
    const width = vaxis.gwidth.gwidth(text, .unicode);
    if (width == 0) return;

    const screen_w = renderer.screenWidth();
    if (start_x >= screen_w) return;
    const owned_text = renderer.frame_arena.allocator().dupe(u8, text) catch text;
    const row = renderer.vx.window().child(.{
        .x_off = @intCast(start_x),
        .y_off = @intCast(y),
        .width = screen_w - start_x,
        .height = 1,
    });
    const seg = vaxis.Segment{ .text = owned_text, .style = toVaxisStyle(style) };
    _ = row.print(&.{seg}, .{ .row_offset = 0, .col_offset = 0, .wrap = .none, .commit = true });
}

fn toRenderColor(c: pop.notification.Color) Color {
    return switch (c) {
        .none => .none,
        .palette => |idx| .{ .palette = idx },
        .rgb => |rgb| .{ .rgb = .{ .r = rgb.r, .g = rgb.g, .b = rgb.b } },
    };
}
