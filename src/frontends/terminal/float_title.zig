const std = @import("std");
const text_width = @import("text_width.zig");
const vaxis = @import("vaxis");

const vaxis_style = @import("vaxis_style.zig");
const core = @import("core");

const State = @import("state.zig").State;
const Pane = @import("pane.zig").Pane;
const Renderer = @import("render_core.zig").Renderer;
const Color = core.style.Color;
const statusbar = @import("statusbar.zig");
const borders = @import("borders.zig");

fn putChar(renderer: *Renderer, x: u16, y: u16, cp: u21, fg: ?Color, bg: ?Color, bold: bool) void {
    var buf: [4]u8 = undefined;
    const grapheme: []const u8 = if (cp < 128)
        buf[0..blk: {
            buf[0] = @intCast(cp);
            break :blk 1;
        }]
    else blk: {
        const n = std.unicode.utf8Encode(cp, &buf) catch |err| {
            core.logging.logError("terminal", "float title glyph encode failed", err);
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

pub const TitleRect = struct {
    x: u16,
    y: u16,
    w: u16,
};

pub fn getTitleRect(state: *const State, pane: *const Pane) ?TitleRect {
    var family: borders.FloatFamilyChips = .{};
    var title_pane: *const Pane = pane;
    if (state.familyRootOf(pane)) |root| {
        var members_buf: [16]State.FamilyMember = undefined;
        const members = state.familyMembers(root, &members_buf);
        for (members) |m| {
            if (std.mem.eql(u8, &m.uuid, &root)) title_pane = m.pane;
            if (family.len < family.indices.len) {
                family.indices[family.len] = m.index;
                family.len += 1;
            }
        }
        family.active_index = if (state.paneFloatState(pane)) |fs| fs.family_index else 0;
    }

    const title = state.paneFloatTitle(title_pane) orelse return null;
    if (title.len == 0) return null;

    const style = state.paneFloatStyle(pane) orelse return null;
    const pos = style.position orelse return null;

    const outer_x = state.paneBorderX(pane);
    const outer_y = state.paneBorderY(pane);
    const outer_w = state.paneBorderW(pane);
    const outer_h = state.paneBorderH(pane);
    if (outer_w < 3 or outer_h < 3) return null;

    const inner_w = borders.floatTitleInnerWidth(outer_w);
    if (inner_w == 0) return null;

    // The clickable rect must NOT depend on the painter. titleRuns() is empty
    // whenever no painter is configured (the default: `status.exec` is unset),
    // which made total_len 0 -- so dragging a float and double-clicking to
    // rename it were dead out of the box, on a float whose title is drawn.
    const is_active = blk: {
        const active_uuid = state.runtime.activeFloatUuid() orelse break :blk false;
        break :blk std.mem.eql(u8, &active_uuid, &pane.uuid);
    };
    var horiz_buf: [4]u8 = undefined;
    const horiz_n = std.unicode.utf8Encode(style.horizontal, &horiz_buf) catch 0;
    const runs = statusbar.titleRunsWithFamily(state, title, inner_w, true, is_active, family, horiz_buf[0..horiz_n]);
    const painted: usize = statusbar.runsWidth(runs);
    const fallback_w: usize = blk: {
        var w_acc: usize = text_width.displayWidth(title) + 2;
        if (family.len >= 2) {
            w_acc += 2;
            for (family.slice(), 0..) |idx, i| {
                if (i > 0) w_acc += 1;
                w_acc += if (idx >= 10) 4 else 3;
            }
        }
        break :blk w_acc;
    };
    const measured: usize = if (painted > 0) painted else fallback_w;
    const total_len: u16 = @intCast(@min(@as(usize, inner_w), measured));
    if (total_len == 0) return null;

    const place = borders.floatTitlePlacement(outer_x, outer_y, outer_w, outer_h, pos, total_len);

    return .{ .x = place.x, .y = place.y, .w = total_len };
}

pub fn hitTestTitle(state: *const State, pane: *const Pane, x: u16, y: u16) bool {
    const r = getTitleRect(state, pane) orelse return false;
    if (y != r.y) return false;
    return x >= r.x and x < r.x + r.w;
}

/// Draw an in-place title editor overlay.
///
/// This draws a 1-line highlighted box at the same border position as the float
/// title widget. The box width follows the current buffer length.
pub fn drawTitleEditor(state: *const State, renderer: *Renderer, pane: *const Pane, buf: []const u8) void {
    const style = state.paneFloatStyle(pane) orelse return;
    const pos = style.position orelse return;

    const outer_x = state.paneBorderX(pane);
    const outer_y = state.paneBorderY(pane);
    const outer_w = state.paneBorderW(pane);
    const outer_h = state.paneBorderH(pane);
    if (outer_w < 3 or outer_h < 3) return;

    // Cap edit box to fit inside the border.
    const max_w: u16 = borders.floatTitleInnerWidth(outer_w);
    if (max_w == 0) return;

    const want_w: u16 = @min(max_w, @max(@as(u16, 1), statusbar.measureText(buf) + 1));

    const place = borders.floatTitlePlacement(outer_x, outer_y, outer_w, outer_h, pos, want_w);

    const border_color = state.paneBorderColor(pane);
    const bg: Color = .{ .palette = border_color.active };
    const fg: Color = .{ .palette = 0 };
    const text_style = core.style.Style{ .fg = .{ .palette = 0 }, .bg = .{ .palette = border_color.active }, .bold = true };

    // Background box.
    var i: u16 = 0;
    while (i < want_w) : (i += 1) {
        putChar(renderer, place.x + i, place.y, ' ', fg, bg, false);
    }

    // Text + cursor.
    const clipped = text_width.clipTextToWidth(buf, want_w - 1);
    const cursor_x = statusbar.drawStyledText(renderer, place.x, place.y, clipped, text_style);
    // Cursor marker at end (ASCII for portability).
    putChar(renderer, cursor_x, place.y, '|', fg, bg, true);
}
