const std = @import("std");
const vaxis = @import("vaxis");
const ghostty = @import("ghostty-vt");
const core = @import("core");

const pagepkg = ghostty.page;
const Style = ghostty.Style;
const RenderState = ghostty.RenderState;
const NamespaceTable = core.palette.NamespaceTable;
const image_fallback = @import("image_fallback.zig");
const block_render = @import("block_render.zig");
const HostColors = @import("host_colors.zig").HostColors;

/// Static ASCII lookup table -- avoids arena allocation for 95%+ of cells.
/// Each byte position i contains the byte value i, so ascii_lut[ch..][0..1]
/// is a valid single-byte slice for any ASCII codepoint.
const ascii_lut: [128]u8 = initAsciiLut();

fn initAsciiLut() [128]u8 {
    var table: [128]u8 = undefined;
    for (0..128) |i| table[i] = @intCast(i);
    return table;
}

/// A rectangle in screen cells.
pub const Rect = struct {
    x: u16,
    y: u16,
    w: u16,
    h: u16,

    fn right(self: Rect) u32 {
        return @as(u32, self.x) + self.w;
    }

    fn bottom(self: Rect) u32 {
        return @as(u32, self.y) + self.h;
    }

    fn area(self: Rect) u32 {
        return @as(u32, self.w) * @as(u32, self.h);
    }

    fn intersects(self: Rect, o: Rect) bool {
        return self.x < o.right() and o.x < self.right() and
            self.y < o.bottom() and o.y < self.bottom();
    }
};

/// The largest part of `rect` that no occluder covers.
///
/// An image is not made of cells. hexe writes ONE placement onto the image's
/// top-left cell and the terminal draws the whole picture from there, spanning
/// as many cells as the placement claims -- compositing it against the text on
/// its own terms, not hexe's. So a float drawn over the middle of an image never
/// touches the cell the placement lives on, and the terminal draws the picture
/// straight over the float. The float is the thing the user is looking at.
///
/// Trimming to a visible rectangle is what the cell grid can express. For each
/// occluder in turn, the covered band is removed by keeping whichever of the
/// four remaining strips is largest; a picture is worth more whole than
/// pixel-exact, and this keeps the biggest piece of it. When nothing survives,
/// the caller draws no image at all -- which is right, because a picture painted
/// across a float is worse than a missing one.
pub fn visiblePart(rect: Rect, occluders: []const Rect) ?Rect {
    var cur = rect;
    for (occluders) |o| {
        if (cur.w == 0 or cur.h == 0) return null;
        if (!cur.intersects(o)) continue;

        // The four strips of `cur` left uncovered by `o`, any of which may be
        // empty. Cast through u32 so a clip past the edge cannot wrap.
        const left: Rect = .{ .x = cur.x, .y = cur.y, .w = if (o.x > cur.x) o.x - cur.x else 0, .h = cur.h };
        const right_x = @min(@as(u32, std.math.maxInt(u16)), o.right());
        const right: Rect = .{
            .x = @intCast(right_x),
            .y = cur.y,
            .w = if (cur.right() > right_x) @intCast(cur.right() - right_x) else 0,
            .h = cur.h,
        };
        const top: Rect = .{ .x = cur.x, .y = cur.y, .w = cur.w, .h = if (o.y > cur.y) o.y - cur.y else 0 };
        const bottom_y = @min(@as(u32, std.math.maxInt(u16)), o.bottom());
        const bottom: Rect = .{
            .x = cur.x,
            .y = @intCast(bottom_y),
            .w = cur.w,
            .h = if (cur.bottom() > bottom_y) @intCast(cur.bottom() - bottom_y) else 0,
        };

        var best = left;
        for ([_]Rect{ right, top, bottom }) |cand| {
            if (cand.area() > best.area()) best = cand;
        }
        if (best.area() == 0) return null;
        cur = best;
    }
    if (cur.w == 0 or cur.h == 0) return null;
    return cur;
}

/// Map a trimmed destination rectangle back onto the source pixels.
///
/// The placement scales the source rect across the destination cells, so
/// keeping a part of the destination means keeping the matching part of the
/// source -- otherwise the visible strip would show the whole picture squashed
/// into it rather than the piece that belongs there.
fn clipSource(full: Rect, part: Rect, sx: u32, sy: u32, sw: u32, sh: u32) struct {
    x: u32,
    y: u32,
    w: u32,
    h: u32,
} {
    if (full.w == 0 or full.h == 0) return .{ .x = sx, .y = sy, .w = sw, .h = sh };
    const dx = part.x - full.x;
    const dy = part.y - full.y;
    return .{
        .x = sx + @as(u32, @intCast(@as(u64, dx) * sw / full.w)),
        .y = sy + @as(u32, @intCast(@as(u64, dy) * sh / full.h)),
        .w = @max(1, @as(u32, @intCast(@as(u64, part.w) * sw / full.w))),
        .h = @max(1, @as(u32, @intCast(@as(u64, part.h) * sh / full.h))),
    };
}

/// Blit ghostty RenderState into a vaxis Window.
///
/// Follows prise's server.zig pattern for content_tag dispatch,
/// grapheme encoding, and wide-character spacer handling.
///
/// `arena` is a frame-scoped allocator for temporary grapheme UTF-8 strings.
/// It must remain valid until after `vx.render()` completes for this frame.
pub fn drawRenderState(
    win: vaxis.Window,
    state: *const RenderState,
    width: u16,
    height: u16,
    arena: std.mem.Allocator,
    vt: *core.VT,
    host_colors: ?*HostColors,
    vx: *vaxis.Vaxis,
    stdout: std.Io.File,
    /// Rectangles that will be drawn OVER this window later in the frame, in
    /// screen cells. Images are trimmed to what they leave visible.
    occluders: []const Rect,
    glass_blocks: bool,
    has_side_pad: bool,
    blocks_cfg: *const core.config.Config.BlocksConfig,
    knot_session: ?*const core.knot_session.KnotSession,
) void {
    const MAX_REASONABLE_ROWS: usize = 10_000;
    const MAX_REASONABLE_COLS: usize = 1_000;

    const safe_rows = @min(@as(usize, state.rows), MAX_REASONABLE_ROWS);
    const safe_cols = @min(@as(usize, state.cols), MAX_REASONABLE_COLS);
    const rows = @min(@as(usize, height), safe_rows);
    const cols = @min(@as(usize, width), safe_cols);

    const row_slice = state.row_data.slice();
    const available_rows = @min(rows, row_slice.len);
    if (available_rows == 0) return;

    const row_pins = row_slice.items(.pin);

    vt.applyCellPixels();
    syncKittyImages(vt, vx, stdout, arena);

    const ns_table = &vt.ns_table;
    const may_stretch = vt.stretch.count > 0;
    const reverse_screen = vt.terminal.modes.get(.reverse_colors);
    const is_scrolled = vt.visual_scroll_offset > 0 or !vt.terminal.screens.active.viewportIsBottom();
    const now_ms = core.compat.milliTimestamp();
    const dview = vt.getDisplayView(row_pins, available_rows, now_ms, blocks_cfg.gap);

    for (0..dview.row_count) |yi| {
        const y: u16 = @intCast(yi);
        if (y >= win.height) break;

        const drow = dview.rows[yi];
        const binfo: core.blocks.RowBlockInfo = if (dview.blocks_enabled) drow.block else .{};
        const block_bg = block_render.bgForRow(binfo, &vt.blocks, blocks_cfg, glass_blocks);

        if (drow.kind == .buffer) {
            const rc = core.display_map.snapshotRow(arena, drow, state, cols);
            const row: RowCtx = .{
                .win = win,
                .y = y,
                .cols = @min(cols, win.width),
                .raw_cells = rc.raw,
                .graphemes = rc.graphemes,
                .styles = rc.styles,
                .pin = drow.pin.?,
                .arena = arena,
                .ns_table = ns_table,
                .host_colors = host_colors,
                .reverse_screen = reverse_screen,
                .vt = vt,
                .occluders = occluders,
                .block_bg = block_bg,
                .knot_session = knot_session,
            };

            if (may_stretch and rc.raw.len > 0) {
                if (stretchInfo(row.raw_cells, row.cols)) |info| {
                    drawStretchRow(row, &vt.stretch, info);
                    block_render.drawBlockRowVaxis(win, y, row.cols, is_scrolled, glass_blocks, has_side_pad, row.raw_cells, binfo, &vt.blocks, blocks_cfg, now_ms, arena);
                    continue;
                }
            }

            var col: usize = 0;
            const limit_c = @min(row.cols, rc.raw.len);
            while (col < limit_c) col += drawCell(row, col, col);
            block_render.drawBlockRowVaxis(win, y, row.cols, is_scrolled, glass_blocks, has_side_pad, row.raw_cells, binfo, &vt.blocks, blocks_cfg, now_ms, arena);
        } else {
            block_render.drawBlockRowVaxis(win, y, @min(cols, win.width), is_scrolled, glass_blocks, has_side_pad, &.{}, binfo, &vt.blocks, blocks_cfg, now_ms, arena);
        }
    }

    if (!glass_blocks) {
        if (dview.sticky) |sticky| {
            block_render.drawStickyHeaderVaxis(win, @min(cols, win.width), is_scrolled, sticky, &vt.blocks, blocks_cfg, now_ms, arena);
        }
    }

    drawKittyPlacements(win, state, vt, vx.caps.kitty_graphics, occluders, dview, row_pins);
}

pub const LayerSelection = struct {
    ax: u16,
    ay: u16,
    bx: u16,
    by: u16,
    rectangle: bool = false,
    bg_index: u8 = 0,
};

fn cellInSelection(col: usize, row: u16, sel: LayerSelection) bool {
    const x: u16 = @intCast(@min(col, std.math.maxInt(u16)));
    var sx = sel.ax;
    var sy = sel.ay;
    var ex = sel.bx;
    var ey = sel.by;
    if (sy > ey or (sy == ey and sx > ex)) {
        std.mem.swap(u16, &sx, &ex);
        std.mem.swap(u16, &sy, &ey);
    }
    if (row < sy or row > ey) return false;
    if (sel.rectangle) {
        const min_x = @min(sel.ax, sel.bx);
        const max_x = @max(sel.ax, sel.bx);
        return x >= min_x and x <= max_x;
    }
    if (sy == ey) return x >= sx and x <= ex;
    if (row == sy) return x >= sx;
    if (row == ey) return x <= ex;
    return true;
}

fn appendVaxisColorSgr(out: *std.ArrayList(u8), alloc: std.mem.Allocator, prefix: u8, c: vaxis.Color) void {
    var buf: [32]u8 = undefined;
    const s: []const u8 = switch (c) {
        .default => return,
        .index => |idx| std.fmt.bufPrint(&buf, ";{d};5;{d}", .{ prefix, idx }) catch return,
        .rgb => |rgb| std.fmt.bufPrint(&buf, ";{d};2;{d};{d};{d}", .{ prefix, rgb[0], rgb[1], rgb[2] }) catch return,
    };
    out.appendSlice(alloc, s) catch {};
}

fn appendVaxisStyleSgr(out: *std.ArrayList(u8), alloc: std.mem.Allocator, style: vaxis.Style) void {
    out.appendSlice(alloc, "\x1b[0") catch return;
    appendVaxisColorSgr(out, alloc, 38, style.fg);
    appendVaxisColorSgr(out, alloc, 48, style.bg);
    if (style.bold) out.appendSlice(alloc, ";1") catch return;
    if (style.dim) out.appendSlice(alloc, ";2") catch return;
    if (style.italic) out.appendSlice(alloc, ";3") catch return;
    switch (style.ul_style) {
        .off => {},
        .single => out.appendSlice(alloc, ";4") catch return,
        .double => out.appendSlice(alloc, ";4:2") catch return,
        .curly => out.appendSlice(alloc, ";4:3") catch return,
        .dotted => out.appendSlice(alloc, ";4:4") catch return,
        .dashed => out.appendSlice(alloc, ";4:5") catch return,
    }
    if (style.blink) out.appendSlice(alloc, ";5") catch return;
    if (style.reverse) out.appendSlice(alloc, ";7") catch return;
    if (style.strikethrough) out.appendSlice(alloc, ";9") catch return;
    switch (style.ul) {
        .default => {},
        .index => |idx| {
            var buf: [24]u8 = undefined;
            const s = std.fmt.bufPrint(&buf, ";58;5;{d}", .{idx}) catch return;
            out.appendSlice(alloc, s) catch {};
        },
        .rgb => |rgb| {
            var buf: [32]u8 = undefined;
            const s = std.fmt.bufPrint(&buf, ";58;2;{d};{d};{d}", .{ rgb[0], rgb[1], rgb[2] }) catch return;
            out.appendSlice(alloc, s) catch {};
        },
    }
    out.appendSlice(alloc, "m") catch return;
}

/// Encode a pane's Ghostty RenderState into sparse local ANSI for an OSC 44200 overlay layer.
pub fn encodeRenderStateToLayerAnsi(
    out: *std.ArrayList(u8),
    alloc: std.mem.Allocator,
    arena: std.mem.Allocator,
    state: *const RenderState,
    width: u16,
    height: u16,
    vt: *core.VT,
    host_colors: ?*HostColors,
    selection: ?LayerSelection,
) void {
    const MAX_REASONABLE_ROWS: usize = 10_000;
    const MAX_REASONABLE_COLS: usize = 1_000;

    const safe_rows = @min(@as(usize, state.rows), MAX_REASONABLE_ROWS);
    const safe_cols = @min(@as(usize, state.cols), MAX_REASONABLE_COLS);
    const rows = @min(@as(usize, height), safe_rows);
    const cols = @min(@as(usize, width), safe_cols);

    const row_slice = state.row_data.slice();
    const available_rows = @min(rows, row_slice.len);
    if (available_rows == 0 or cols == 0) return;

    const row_cells = row_slice.items(.cells);
    const ns_table = &vt.ns_table;
    const may_stretch = vt.stretch.count > 0;
    const reverse_screen = vt.terminal.modes.get(.reverse_colors);

    var cur_x: usize = std.math.maxInt(usize);
    var cur_y: usize = std.math.maxInt(usize);
    var has_style = false;
    var last_style: vaxis.Style = .{};

    for (0..available_rows) |yi| {
        const y: u16 = @intCast(yi);
        const cells_slice = row_cells[yi].slice();
        const raw_cells = cells_slice.items(.raw);
        const graphemes = cells_slice.items(.grapheme);
        const styles = cells_slice.items(.style);
        const row_cols = @min(cols, raw_cells.len);

        const stretch_info = if (may_stretch) stretchInfo(raw_cells, row_cols) else null;

        var src: usize = 0;
        var dst: usize = 0;
        var nth_fill: usize = 0;
        const src_limit = if (stretch_info) |si| si.end else row_cols;

        while (src < src_limit and dst < row_cols) {
            if (stretch_info) |si| {
                if (core.stretch.fillId(raw_cells[src].codepoint())) |fid| {
                    const fw = core.stretch.fillWidth(si.free, si.fills, nth_fill);
                    nth_fill += 1;
                    if (vt.stretch.pattern(fid)) |pattern| {
                        const raw = raw_cells[src];
                        const cell_ns: u8 = if (raw.style_id != 0) styles[src].flags.ns else 0;
                        const cell_defaults = ns_table.defaultsFor(cell_ns);
                        var fstyle = if (raw.style_id != 0)
                            convertStyle(styles[src], raw, false, ns_table, cell_ns, cell_defaults, host_colors)
                        else
                            convertDefaultStyle(raw, false, cell_defaults);
                        if (reverse_screen) fstyle.reverse = !fstyle.reverse;
                        var fi: usize = 0;
                        while (fi < fw and dst + fi < row_cols) : (fi += 1) {
                            const tx = dst + fi;
                            var st = fstyle;
                            if (selection) |sel| {
                                if (cellInSelection(tx, y, sel)) {
                                    if (sel.bg_index > 0) st.bg = .{ .index = sel.bg_index } else st.reverse = !st.reverse;
                                }
                            }
                            if (cur_y != yi or cur_x != tx) {
                                var pos_buf: [24]u8 = undefined;
                                const ps = std.fmt.bufPrint(&pos_buf, "\x1b[{d};{d}H", .{ yi + 1, tx + 1 }) catch break;
                                out.appendSlice(alloc, ps) catch return;
                                cur_y = yi;
                                cur_x = tx;
                            }
                            if (!has_style or !st.eql(last_style)) {
                                appendVaxisStyleSgr(out, alloc, st);
                                last_style = st;
                                has_style = true;
                            }
                            out.appendSlice(alloc, glyphText(arena, pattern.at(fi))) catch return;
                            cur_x += 1;
                        }
                    }
                    dst += fw;
                    src += 1;
                    continue;
                }
            }

            const raw = raw_cells[src];
            if (raw.wide == .spacer_tail) {
                src += 1;
                dst += 1;
                continue;
            }
            const cell_width: usize = if (raw.wide == .wide) 2 else 1;
            const cell_ns: u8 = if (raw.style_id != 0) styles[src].flags.ns else 0;
            const cell_defaults = ns_table.defaultsFor(cell_ns);
            const is_direct_color = (raw.content_tag == .bg_color_rgb or raw.content_tag == .bg_color_palette);
            const cp = raw.codepoint();
            if (core.sized_text.isCont(cp)) {
                src += 1;
                dst += 1;
                continue;
            }
            const is_sel = if (selection) |sel| cellInSelection(dst, y, sel) else false;

            if (core.sized_text.entryId(cp)) |sid| {
                if (vt.sized_text.entry(sid)) |entry| {
                    var style = if (raw.style_id != 0)
                        convertStyle(styles[src], raw, is_direct_color, ns_table, cell_ns, cell_defaults, host_colors)
                    else
                        convertDefaultStyle(raw, is_direct_color, cell_defaults);
                    if (reverse_screen) style.reverse = !style.reverse;
                    if (is_sel) {
                        if (selection.?.bg_index > 0) {
                            style.bg = .{ .index = selection.?.bg_index };
                        } else {
                            style.reverse = !style.reverse;
                        }
                    }
                    if (cur_y != yi or cur_x != dst) {
                        var pos_buf: [24]u8 = undefined;
                        const ps = std.fmt.bufPrint(&pos_buf, "\x1b[{d};{d}H", .{ yi + 1, dst + 1 }) catch break;
                        out.appendSlice(alloc, ps) catch return;
                        cur_y = yi;
                        cur_x = dst;
                    }
                    if (!has_style or !style.eql(last_style)) {
                        appendVaxisStyleSgr(out, alloc, style);
                        last_style = style;
                        has_style = true;
                    }
                    var osc_buf: [128]u8 = undefined;
                    if (entry.formatOsc66(&osc_buf)) |seq| {
                        out.appendSlice(alloc, seq) catch return;
                        cur_x = dst + entry.span_cols;
                    }
                }
                src += 1;
                dst += 1;
                continue;
            }

            if (!is_sel and !is_direct_color and raw.style_id == 0 and
                (cp == 0 or cp == ' ') and cell_defaults.bg == null and !reverse_screen)
            {
                src += cell_width;
                dst += cell_width;
                continue;
            }

            var style = if (raw.style_id != 0)
                convertStyle(styles[src], raw, is_direct_color, ns_table, cell_ns, cell_defaults, host_colors)
            else
                convertDefaultStyle(raw, is_direct_color, cell_defaults);
            if (reverse_screen) style.reverse = !style.reverse;
            if (is_sel) {
                if (selection.?.bg_index > 0) {
                    style.bg = .{ .index = selection.?.bg_index };
                } else {
                    style.reverse = !style.reverse;
                }
            }

            const grapheme_tail: []const u21 = if (raw.content_tag == .codepoint_grapheme)
                graphemes[src]
            else
                &.{};
            const text = resolveCellText(arena, raw, grapheme_tail, is_direct_color) catch " ";

            if (!is_sel and text.len == 1 and text[0] == ' ' and
                style.bg == .default and !style.reverse and
                style.ul_style == .off and !style.strikethrough)
            {
                src += cell_width;
                dst += cell_width;
                continue;
            }

            if (cur_y != yi or cur_x != dst) {
                var pos_buf: [24]u8 = undefined;
                const ps = std.fmt.bufPrint(&pos_buf, "\x1b[{d};{d}H", .{ yi + 1, dst + 1 }) catch break;
                out.appendSlice(alloc, ps) catch return;
                cur_y = yi;
                cur_x = dst;
            }
            if (!has_style or !style.eql(last_style)) {
                appendVaxisStyleSgr(out, alloc, style);
                last_style = style;
                has_style = true;
            }
            out.appendSlice(alloc, text) catch return;
            cur_x += cell_width;
            src += cell_width;
            dst += cell_width;
        }
    }

    if (has_style) {
        out.appendSlice(alloc, "\x1b[0m") catch {};
    }
}

/// Encode a single row of a RenderState into local ANSI (relative to row `yi`, 1-based `\x1b[row;colH`).
fn encodeRowToLayerAnsi(
    out: *std.ArrayList(u8),
    alloc: std.mem.Allocator,
    arena: std.mem.Allocator,
    yi: usize,
    raw_cells: []const pagepkg.Cell,
    graphemes: []const []const u21,
    styles: []const Style,
    cols: usize,
    vt: *core.VT,
    host_colors: ?*HostColors,
    selection: ?LayerSelection,
    may_stretch: bool,
    reverse_screen: bool,
    block_bg: ?vaxis.Color,
    pin: ?ghostty.PageList.Pin,
    knot_session: ?*const core.knot_session.KnotSession,
) void {
    const y: u16 = @intCast(yi);
    const ns_table = &vt.ns_table;
    const row_cols = @min(cols, raw_cells.len);
    const stretch_info = if (may_stretch) stretchInfo(raw_cells, row_cols) else null;

    var cur_x: usize = std.math.maxInt(usize);
    var has_style = false;
    var last_style: vaxis.Style = .{};
    var active_link_uri: []const u8 = "";
    var active_link_params: []const u8 = "";

    var src: usize = 0;
    var dst: usize = 0;
    var nth_fill: usize = 0;
    const src_limit = if (stretch_info) |si| si.end else row_cols;

    while (src < src_limit and dst < row_cols) {
        if (stretch_info) |si| {
            if (core.stretch.fillId(raw_cells[src].codepoint())) |fid| {
                const fw = core.stretch.fillWidth(si.free, si.fills, nth_fill);
                nth_fill += 1;
                if (vt.stretch.pattern(fid)) |pattern| {
                    const raw = raw_cells[src];
                    const cell_ns: u8 = if (raw.style_id != 0) styles[src].flags.ns else 0;
                    const cell_defaults = ns_table.defaultsFor(cell_ns);
                    var fstyle = if (raw.style_id != 0)
                        convertStyle(styles[src], raw, false, ns_table, cell_ns, cell_defaults, host_colors)
                    else
                        convertDefaultStyle(raw, false, cell_defaults);
                    if (reverse_screen) fstyle.reverse = !fstyle.reverse;
                    var fi: usize = 0;
                    while (fi < fw and dst + fi < row_cols) : (fi += 1) {
                        const tx = dst + fi;
                        var st = fstyle;
                        if (selection) |sel| {
                            if (cellInSelection(tx, y, sel)) {
                                if (sel.bg_index > 0) st.bg = .{ .index = sel.bg_index } else st.reverse = !st.reverse;
                            }
                        }
                        if (cur_x != tx) {
                            var pos_buf: [24]u8 = undefined;
                            const ps = std.fmt.bufPrint(&pos_buf, "\x1b[{d};{d}H", .{ yi + 1, tx + 1 }) catch break;
                            out.appendSlice(alloc, ps) catch return;
                            cur_x = tx;
                        }
                        if (!has_style or !st.eql(last_style)) {
                            appendVaxisStyleSgr(out, alloc, st);
                            last_style = st;
                            has_style = true;
                        }
                        out.appendSlice(alloc, glyphText(arena, pattern.at(fi))) catch return;
                        cur_x += 1;
                    }
                }
                dst += fw;
                src += 1;
                continue;
            }
        }

        const raw = raw_cells[src];
        if (raw.wide == .spacer_tail) {
            src += 1;
            dst += 1;
            continue;
        }
        const cell_width: usize = if (raw.wide == .wide) 2 else 1;
        const cell_ns: u8 = if (raw.style_id != 0) styles[src].flags.ns else 0;
        const cell_defaults = ns_table.defaultsFor(cell_ns);
        const is_direct_color = (raw.content_tag == .bg_color_rgb or raw.content_tag == .bg_color_palette);
        const cp = raw.codepoint();
        if (core.sized_text.isCont(cp)) {
            src += 1;
            dst += 1;
            continue;
        }
        const is_sel = if (selection) |sel| cellInSelection(dst, y, sel) else false;

        if (core.sized_text.entryId(cp)) |sid| {
            if (vt.sized_text.entry(sid)) |entry| {
                var style = if (raw.style_id != 0)
                    convertStyle(styles[src], raw, is_direct_color, ns_table, cell_ns, cell_defaults, host_colors)
                else
                    convertDefaultStyle(raw, is_direct_color, cell_defaults);
                if (reverse_screen) style.reverse = !style.reverse;
                if (is_sel) {
                    if (selection.?.bg_index > 0) {
                        style.bg = .{ .index = selection.?.bg_index };
                    } else {
                        style.reverse = !style.reverse;
                    }
                }
                if (cur_x != dst) {
                    var pos_buf: [24]u8 = undefined;
                    const ps = std.fmt.bufPrint(&pos_buf, "\x1b[{d};{d}H", .{ yi + 1, dst + 1 }) catch break;
                    out.appendSlice(alloc, ps) catch return;
                    cur_x = dst;
                }
                if (!has_style or !style.eql(last_style)) {
                    appendVaxisStyleSgr(out, alloc, style);
                    last_style = style;
                    has_style = true;
                }
                var osc_buf: [128]u8 = undefined;
                if (entry.formatOsc66(&osc_buf)) |seq| {
                    out.appendSlice(alloc, seq) catch return;
                    cur_x = dst + entry.span_cols;
                }
            }
            src += 1;
            dst += 1;
            continue;
        }

        if (!is_sel and !is_direct_color and raw.style_id == 0 and !raw.hyperlink and
            (cp == 0 or cp == ' ') and cell_defaults.bg == null and !reverse_screen and block_bg == null)
        {
            if (active_link_uri.len > 0 or active_link_params.len > 0) {
                out.appendSlice(alloc, "\x1b]8;;\x1b\\") catch return;
                active_link_uri = "";
                active_link_params = "";
            }
            src += cell_width;
            dst += cell_width;
            continue;
        }

        var style = if (raw.style_id != 0)
            convertStyle(styles[src], raw, is_direct_color, ns_table, cell_ns, cell_defaults, host_colors)
        else
            convertDefaultStyle(raw, is_direct_color, cell_defaults);
        if (block_bg) |bbg| {
            if (style.bg == .default) style.bg = bbg;
        }
        if (reverse_screen) style.reverse = !style.reverse;
        if (is_sel) {
            if (selection.?.bg_index > 0) {
                style.bg = .{ .index = selection.?.bg_index };
            } else {
                style.reverse = !style.reverse;
            }
        }

        const grapheme_tail: []const u21 = if (raw.content_tag == .codepoint_grapheme)
            graphemes[src]
        else
            &.{};
        const text = resolveCellText(arena, raw, grapheme_tail, is_direct_color) catch " ";

        if (!is_sel and !raw.hyperlink and text.len == 1 and text[0] == ' ' and
            style.bg == .default and !style.reverse and
            style.ul_style == .off and !style.strikethrough)
        {
            if (active_link_uri.len > 0 or active_link_params.len > 0) {
                out.appendSlice(alloc, "\x1b]8;;\x1b\\") catch return;
                active_link_uri = "";
                active_link_params = "";
            }
            src += cell_width;
            dst += cell_width;
            continue;
        }

        if (cur_x != dst) {
            var pos_buf: [24]u8 = undefined;
            const ps = std.fmt.bufPrint(&pos_buf, "\x1b[{d};{d}H", .{ yi + 1, dst + 1 }) catch break;
            out.appendSlice(alloc, ps) catch return;
            cur_x = dst;
        }
        if (!has_style or !style.eql(last_style)) {
            appendVaxisStyleSgr(out, alloc, style);
            last_style = style;
            has_style = true;
        }
        const cell_link: vaxis.Cell.Hyperlink = if (raw.hyperlink)
            (if (pin) |p| resolveCellLink(arena, p, @intCast(src), raw, knot_session) else .{})
        else
            .{};
        if (!std.mem.eql(u8, active_link_uri, cell_link.uri) or !std.mem.eql(u8, active_link_params, cell_link.params)) {
            out.appendSlice(alloc, "\x1b]8;") catch return;
            if (cell_link.uri.len > 0) {
                if (cell_link.params.len > 0) out.appendSlice(alloc, cell_link.params) catch return;
                out.append(alloc, ';') catch return;
                out.appendSlice(alloc, cell_link.uri) catch return;
            } else {
                out.append(alloc, ';') catch return;
            }
            out.appendSlice(alloc, "\x1b\\") catch return;
            active_link_uri = cell_link.uri;
            active_link_params = cell_link.params;
        }
        out.appendSlice(alloc, text) catch return;
        cur_x += cell_width;
        src += cell_width;
        dst += cell_width;
    }
    if (active_link_uri.len > 0 or active_link_params.len > 0) {
        out.appendSlice(alloc, "\x1b]8;;\x1b\\") catch {};
    }
    if (has_style) {
        out.appendSlice(alloc, "\x1b[0m") catch {};
    }
}

inline fn hashStyleColor(h: *std.hash.Wyhash, c: anytype) void {
    switch (c.value()) {
        .none => h.update(&[_]u8{0}),
        .palette => |idx| h.update(&[_]u8{ 1, @intCast(idx) }),
        .rgb => |rgb| h.update(&[_]u8{ 2, rgb.r, rgb.g, rgb.b }),
    }
}

inline fn hashStyle(h: *std.hash.Wyhash, s: Style) void {
    hashStyleColor(h, s.fg_color);
    hashStyleColor(h, s.bg_color);
    hashStyleColor(h, s.underline_color);
    const fbits: u16 =
        (@as(u16, if (s.flags.bold) 1 else 0)) |
        (@as(u16, if (s.flags.italic) 2 else 0)) |
        (@as(u16, if (s.flags.faint) 4 else 0)) |
        (@as(u16, if (s.flags.blink) 8 else 0)) |
        (@as(u16, if (s.flags.inverse) 16 else 0)) |
        (@as(u16, if (s.flags.invisible) 32 else 0)) |
        (@as(u16, if (s.flags.strikethrough) 64 else 0)) |
        (@as(u16, if (s.flags.overline) 128 else 0)) |
        (@as(u16, @intFromEnum(s.flags.underline)) << 8);
    const mix: u8 = s.fgMixPercent();
    h.update(std.mem.asBytes(&fbits));
    h.update(&[_]u8{mix});
}

pub const FloatDiffResult = struct {
    changed: bool = false,
    scroll_dy: i16 = 0,
    full_clear: bool = false,
    has_kitty: bool = false,
};

const LayerKittyPlacement = struct {
    host_id: u32,
    col: u16,
    row: u16,
    cols: u16,
    rows: u16,
    src_x: u32,
    src_y: u32,
    src_w: u32,
    src_h: u32,
    off_x: u16,
    off_y: u16,
    z: i32,
};

const LayerKittyCollection = struct {
    count: usize = 0,
    hash: u64 = 0,
};

fn collectLayerKittyPlacements(
    buf: []LayerKittyPlacement,
    state: *const RenderState,
    vt: *core.VT,
    width: u16,
    height: u16,
    dview: *const core.display_map.DisplayView,
    row_pins: []const ghostty.PageList.Pin,
) LayerKittyCollection {
    const Storage = @TypeOf(vt.terminal.screens.active.kitty_images);
    if (comptime !@hasDecl(Storage, "imageById")) return .{ .count = 0, .hash = 0 };

    const storage = &vt.terminal.screens.active.kitty_images;
    var count: usize = 0;
    var h = std.hash.Wyhash.init(0x617710);

    var it = state.imagePlacementIterator();
    while (it.next()) |placement| {
        if (placement.cols == 0 or placement.rows == 0) continue;
        var draw_y: i32 = placement.y;
        if (dview.projected) {
            if (placement.y < 0 or @as(usize, @intCast(placement.y)) >= row_pins.len) continue;
            const mapped = dview.displayYForPin(row_pins[@intCast(placement.y)]) orelse continue;
            draw_y = @intCast(mapped);
        }
        if (placement.x >= @as(i32, width) or draw_y >= @as(i32, height)) continue;

        const hidden_left: u32 = if (placement.x < 0) @intCast(-placement.x) else 0;
        const hidden_top: u32 = if (draw_y < 0) @intCast(-draw_y) else 0;
        if (hidden_left >= placement.cols or hidden_top >= placement.rows) continue;

        const col: u16 = if (placement.x < 0) 0 else @intCast(placement.x);
        const row: u16 = if (draw_y < 0) 0 else @intCast(draw_y);
        const avail_cols: u32 = @as(u32, width) - col;
        const avail_rows: u32 = @as(u32, height) - row;
        const raw_cols: u32 = placement.cols - hidden_left;
        const raw_rows: u32 = placement.rows - hidden_top;
        const vis_cols: u16 = @intCast(@min(@min(raw_cols, avail_cols), std.math.maxInt(u16)));
        const vis_rows: u16 = @intCast(@min(@min(raw_rows, avail_rows), std.math.maxInt(u16)));
        if (vis_cols == 0 or vis_rows == 0) continue;

        const image = storage.imageById(placement.image_id);
        const full_w: u32 = if (placement.source_width != 0)
            placement.source_width
        else if (image) |img|
            img.width
        else
            continue;
        const full_h: u32 = if (placement.source_height != 0)
            placement.source_height
        else if (image) |img|
            img.height
        else
            continue;
        if (full_w == 0 or full_h == 0) continue;

        const cached = vt.kitty_image_cache.get(placement.image_id) orelse continue;
        const skip_x: u32 = @intCast(@as(u64, full_w) * hidden_left / placement.cols);
        const skip_y: u32 = @intCast(@as(u64, full_h) * hidden_top / placement.rows);
        const src_x = placement.source_x + skip_x;
        const src_y = placement.source_y + skip_y;
        const remain_w = @max(1, full_w -| skip_x);
        const remain_h = @max(1, full_h -| skip_y);
        const src_w: u32 = if (vis_cols < raw_cols)
            @max(1, @as(u32, @intCast(@as(u64, remain_w) * vis_cols / raw_cols)))
        else
            remain_w;
        const src_h: u32 = if (vis_rows < raw_rows)
            @max(1, @as(u32, @intCast(@as(u64, remain_h) * vis_rows / raw_rows)))
        else
            remain_h;
        const off_x: u16 = if (hidden_left == 0) @intCast(@min(placement.offset_x, std.math.maxInt(u16))) else 0;
        const off_y: u16 = if (hidden_top == 0) @intCast(@min(placement.offset_y, std.math.maxInt(u16))) else 0;

        const item: LayerKittyPlacement = .{
            .host_id = cached.host_id,
            .col = col,
            .row = row,
            .cols = vis_cols,
            .rows = vis_rows,
            .src_x = src_x,
            .src_y = src_y,
            .src_w = src_w,
            .src_h = src_h,
            .off_x = off_x,
            .off_y = off_y,
            .z = placement.z,
        };
        if (count < buf.len) {
            buf[count] = item;
            count += 1;
        }
        h.update(std.mem.asBytes(&item.host_id));
        h.update(std.mem.asBytes(&item.col));
        h.update(std.mem.asBytes(&item.row));
        h.update(std.mem.asBytes(&item.cols));
        h.update(std.mem.asBytes(&item.rows));
        h.update(std.mem.asBytes(&item.src_x));
        h.update(std.mem.asBytes(&item.src_y));
        h.update(std.mem.asBytes(&item.src_w));
        h.update(std.mem.asBytes(&item.src_h));
        h.update(std.mem.asBytes(&item.off_x));
        h.update(std.mem.asBytes(&item.off_y));
        h.update(std.mem.asBytes(&item.z));
    }

    if (count == 0) return .{ .count = 0, .hash = 0 };
    const sig = h.final();
    return .{ .count = count, .hash = if (sig == 0) 1 else sig };
}

fn appendLayerKittyAnsi(
    out: *std.ArrayList(u8),
    alloc: std.mem.Allocator,
    items: []const LayerKittyPlacement,
    clear_existing: bool,
) void {
    if (clear_existing) {
        out.appendSlice(alloc, "\x1b_Ga=d,d=a,q=2;\x1b\\") catch return;
    }
    for (items) |p| {
        var buf: [192]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        w.print("\x1b[{d};{d}H\x1b_Ga=p,i={d},c={d},r={d},x={d},y={d},w={d},h={d}", .{
            p.row + 1,
            p.col + 1,
            p.host_id,
            p.cols,
            p.rows,
            p.src_x,
            p.src_y,
            p.src_w,
            p.src_h,
        }) catch continue;
        if (p.off_x > 0) w.print(",X={d}", .{p.off_x}) catch continue;
        if (p.off_y > 0) w.print(",Y={d}", .{p.off_y}) catch continue;
        if (p.z != 0) w.print(",z={d}", .{p.z}) catch continue;
        w.writeAll(",C=1,q=2;\x1b\\") catch continue;
        out.appendSlice(alloc, w.buffered()) catch return;
    }
}

/// Row-differential encoder for OSC 44200 overlay float layers with scroll-delta and bulk-clear fast paths.
pub fn encodeRenderStateDiffToLayerAnsi(
    out: *std.ArrayList(u8),
    row_scratch: *std.ArrayList(u8),
    alloc: std.mem.Allocator,
    arena: std.mem.Allocator,
    prev_row_hashes: []u64,
    prev_kitty_hash: *u64,
    kitty_graphics: bool,
    full_repaint: bool,
    state: *const RenderState,
    width: u16,
    height: u16,
    vt: *core.VT,
    host_colors: ?*HostColors,
    selection: ?LayerSelection,
    scrolled: bool,
    has_above_fallback: bool,
    blocks_cfg: *const core.config.Config.BlocksConfig,
    knot_session: ?*const core.knot_session.KnotSession,
) FloatDiffResult {
    out.clearRetainingCapacity();
    const MAX_REASONABLE_ROWS: usize = 10_000;
    const MAX_REASONABLE_COLS: usize = 1_000;

    const safe_rows = @min(@as(usize, state.rows), MAX_REASONABLE_ROWS);
    const safe_cols = @min(@as(usize, state.cols), MAX_REASONABLE_COLS);
    const rows = @min(@as(usize, height), safe_rows);
    const cols = @min(@as(usize, width), safe_cols);

    const row_slice = state.row_data.slice();
    const available_rows = @min(rows, row_slice.len);
    if (cols == 0 or height == 0) return .{ .changed = full_repaint, .full_clear = full_repaint };

    const row_pins = row_slice.items(.pin);
    const may_stretch = vt.stretch.count > 0;
    const reverse_screen = vt.terminal.modes.get(.reverse_colors);
    const now_ms = core.compat.milliTimestamp();
    const dview = vt.getDisplayView(row_pins, available_rows, now_ms, blocks_cfg.gap);
    var kitty_buf: [64]LayerKittyPlacement = undefined;
    const kitty_res: LayerKittyCollection = if (kitty_graphics)
        collectLayerKittyPlacements(&kitty_buf, state, vt, width, height, dview, row_pins)
    else
        .{};
    const had_kitty = prev_kitty_hash.* != 0;
    const has_kitty = kitty_res.count > 0;
    const kitty_changed = kitty_res.hash != prev_kitty_hash.*;
    const want_top = !vt.inAltScreen() and (if (dview.blocks_enabled or dview.projected) dview.has_above else has_above_fallback);
    const want_bot = !vt.inAltScreen() and scrolled;
    const hc_gen: u64 = if (host_colors) |hc| hc.generation else 0;
    const ks_hash: u64 = if (knot_session) |ks| blk_ks: {
        var kh = std.hash.Wyhash.init(0x4b4e4f54);
        kh.update(ks.scheme);
        kh.update(ks.did);
        break :blk_ks kh.final();
    } else 0;
    const total_rows: usize = @intCast(height);
    const can_fast_hash = !may_stretch and !dview.blocks_enabled and !dview.projected and selection == null and total_rows <= prev_row_hashes.len and total_rows <= 256;

    if (can_fast_hash) {
        const row_cells = row_slice.items(.cells);
        var new_hashes: [256]u64 = undefined;
        for (0..total_rows) |yi| {
            var rh = std.hash.Wyhash.init(0x70c510 ^ hc_gen ^ ks_hash);
            const is_top_rule = yi == 0 and want_top;
            const is_bot_rule = total_rows > 0 and yi == total_rows - 1 and want_bot;
            const flags_b: u8 = (@as(u8, if (reverse_screen) 1 else 0)) |
                (@as(u8, if (yi == 0 and scrolled) 2 else 0)) |
                (@as(u8, if (is_top_rule) 4 else 0)) |
                (@as(u8, if (is_bot_rule) 8 else 0));
            rh.update(&[_]u8{flags_b});
            if (!is_top_rule and !is_bot_rule and yi < available_rows) {
                const cs = row_cells[yi].slice();
                const raw_items = cs.items(.raw);
                const sty_items = cs.items(.style);
                const gr_items = cs.items(.grapheme);
                const n = @min(cols, raw_items.len);
                if (n > 0) {
                    rh.update(std.mem.sliceAsBytes(raw_items[0..n]));
                    var last_sid: u16 = 0;
                    for (0..n) |xi| {
                        const raw = raw_items[xi];
                        if (raw.style_id != 0 and raw.style_id != last_sid) {
                            last_sid = raw.style_id;
                            rh.update(std.mem.asBytes(&xi));
                            hashStyle(&rh, sty_items[xi]);
                        } else if (raw.style_id == 0) {
                            last_sid = 0;
                        }
                        if (raw.hasGrapheme() and xi < gr_items.len) {
                            rh.update(std.mem.asBytes(&xi));
                            rh.update(std.mem.sliceAsBytes(gr_items[xi]));
                        }
                        if (raw.hyperlink) {
                            const page = row_pins[yi].node.page();
                            const rac = page.getRowAndCell(@intCast(xi), row_pins[yi].y);
                            if (rac.cell.hyperlink) {
                                if (page.lookupHyperlink(rac.cell)) |hid| {
                                    const hentry = page.hyperlink_set.get(page.memory, hid);
                                    rh.update(std.mem.asBytes(&xi));
                                    rh.update(hentry.uri.slice(page.memory));
                                    switch (hentry.id) {
                                        .implicit => {},
                                        .explicit => |ids| rh.update(ids.slice(page.memory)),
                                    }
                                }
                            }
                        }
                    }
                }
            }
            new_hashes[yi] = rh.final();
        }

        var direct_matches: usize = 0;
        if (!full_repaint) {
            for (0..total_rows) |yi| {
                if (new_hashes[yi] == prev_row_hashes[yi]) direct_matches += 1;
            }
            if (direct_matches == total_rows and !kitty_changed) {
                return .{ .changed = false, .has_kitty = has_kitty };
            }
        }

        var scroll_up: usize = 0;
        if (!full_repaint and total_rows >= 4 and direct_matches < (total_rows * 3) / 4) {
            const max_k = @min(@as(usize, 4), total_rows - 1);
            var best_k: usize = 0;
            var best_matches: usize = direct_matches + 2;
            for (1..max_k + 1) |k| {
                var m: usize = 0;
                for (0..total_rows - k) |yi| {
                    if (new_hashes[yi] == prev_row_hashes[yi + k]) m += 1;
                }
                if (m > best_matches and m * 4 >= (total_rows - k) * 3) {
                    best_matches = m;
                    best_k = k;
                }
            }
            if (best_k > 0) {
                scroll_up = best_k;
                for (0..total_rows - best_k) |yi| {
                    prev_row_hashes[yi] = prev_row_hashes[yi + best_k];
                }
                for (total_rows - best_k..total_rows) |yi| {
                    prev_row_hashes[yi] = 0;
                }
            }
        }

        const changed_rows = total_rows - direct_matches;
        const use_bulk_clear = full_repaint or (scroll_up == 0 and changed_rows * 2 > total_rows);

        var dirty_rows: [256]bool = @splat(false);
        var any_changed = use_bulk_clear or scroll_up > 0 or kitty_changed;
        for (0..total_rows) |yi| {
            const same = !use_bulk_clear and prev_row_hashes[yi] == new_hashes[yi];
            if (!same) {
                dirty_rows[yi] = true;
                prev_row_hashes[yi] = new_hashes[yi];
                any_changed = true;
            }
        }

        if (vt.sized_text.count > 0 and !use_bulk_clear) {
            var r_up: usize = total_rows;
            while (r_up > 1) {
                r_up -= 1;
                if (!dirty_rows[r_up] or r_up >= available_rows) continue;
                const ritems = row_cells[r_up].slice().items(.raw);
                for (ritems[0..@min(cols, ritems.len)]) |raw| {
                    if (core.sized_text.isCont(raw.codepoint())) {
                        dirty_rows[r_up - 1] = true;
                        break;
                    }
                }
            }
            for (0..total_rows) |r_dn| {
                if (!dirty_rows[r_dn] or r_dn >= available_rows) continue;
                const ritems = row_cells[r_dn].slice().items(.raw);
                for (ritems[0..@min(cols, ritems.len)]) |raw| {
                    if (core.sized_text.entryId(raw.codepoint())) |sid| {
                        if (vt.sized_text.entry(sid)) |entry| {
                            const end_r = @min(total_rows, r_dn + entry.span_rows);
                            for (r_dn + 1..end_r) |sr| dirty_rows[sr] = true;
                        }
                    }
                }
            }
        }

        if (!use_bulk_clear) {
            for (0..total_rows) |yi| {
                if (!dirty_rows[yi]) continue;
                const already_cleared_by_scroll = scroll_up > 0 and yi >= total_rows - scroll_up;
                if (!already_cleared_by_scroll) {
                    var ebuf: [24]u8 = undefined;
                    if (std.fmt.bufPrint(&ebuf, "\x1b[{d};1H\x1b[2K", .{yi + 1})) |es| {
                        out.appendSlice(alloc, es) catch return .{ .changed = true, .scroll_dy = -@as(i16, @intCast(scroll_up)), .has_kitty = has_kitty };
                    } else |_| {}
                }
            }
        }

        for (0..total_rows) |yi| {
            if (!dirty_rows[yi]) continue;

            row_scratch.clearRetainingCapacity();
            if (yi == 0 and want_top) {
                block_render.appendContinuationRuleAnsi(row_scratch, alloc, yi, cols);
            } else if (total_rows > 0 and yi == total_rows - 1 and want_bot) {
                block_render.appendContinuationRuleAnsi(row_scratch, alloc, yi, cols);
            } else if (yi < available_rows) {
                const cells_slice = row_cells[yi].slice();
                encodeRowToLayerAnsi(
                    row_scratch,
                    alloc,
                    arena,
                    yi,
                    cells_slice.items(.raw),
                    cells_slice.items(.grapheme),
                    cells_slice.items(.style),
                    cols,
                    vt,
                    host_colors,
                    selection,
                    may_stretch,
                    reverse_screen,
                    null,
                    row_pins[yi],
                    knot_session,
                );
            }
            if (yi == 0 and scrolled and width >= 10) {
                var sbuf: [64]u8 = undefined;
                const sc_x = width -| 9;
                if (std.fmt.bufPrint(&sbuf, "\x1b[1;{d}H\x1b[1;38;5;0;48;5;3m SCROLLED \x1b[0m", .{sc_x + 1})) |s| {
                    row_scratch.appendSlice(alloc, s) catch {};
                } else |_| {}
            }
            if (row_scratch.items.len > 0) {
                out.appendSlice(alloc, row_scratch.items) catch return .{
                    .changed = true,
                    .scroll_dy = -@as(i16, @intCast(scroll_up)),
                    .full_clear = use_bulk_clear,
                    .has_kitty = has_kitty,
                };
            }
        }
        const need_kitty_emit = (use_bulk_clear and has_kitty) or
            (!use_bulk_clear and (kitty_changed or (scroll_up > 0 and (had_kitty or has_kitty))));
        if (need_kitty_emit) {
            appendLayerKittyAnsi(out, alloc, kitty_buf[0..kitty_res.count], !use_bulk_clear and had_kitty);
        }
        prev_kitty_hash.* = kitty_res.hash;
        return .{
            .changed = any_changed,
            .scroll_dy = -@as(i16, @intCast(scroll_up)),
            .full_clear = use_bulk_clear,
            .has_kitty = has_kitty,
        };
    }

    var any_changed = full_repaint or kitty_changed;
    for (0..total_rows) |yi| {
        row_scratch.clearRetainingCapacity();
        if (yi == 0 and want_top) {
            block_render.appendContinuationRuleAnsi(row_scratch, alloc, yi, cols);
        } else if (total_rows > 0 and yi == total_rows - 1 and want_bot) {
            block_render.appendContinuationRuleAnsi(row_scratch, alloc, yi, cols);
        } else if (yi == 0 and dview.sticky != null) {
            // Frosted glass sticky header (`hexe.sticky.*`) owns row 0 in glass floats.
        } else if (yi < dview.row_count) {
            const drow = dview.rows[yi];
            const binfo: core.blocks.RowBlockInfo = if (dview.blocks_enabled) drow.block else .{};
            const rc = core.display_map.snapshotRow(arena, drow, state, cols);
            if (drow.kind == .buffer and rc.raw.len > 0) {
                encodeRowToLayerAnsi(
                    row_scratch,
                    alloc,
                    arena,
                    yi,
                    rc.raw,
                    rc.graphemes,
                    rc.styles,
                    cols,
                    vt,
                    host_colors,
                    selection,
                    may_stretch,
                    reverse_screen,
                    null,
                    drow.pin,
                    knot_session,
                );
            }
            block_render.appendBlockRowAnsi(row_scratch, alloc, yi, cols, scrolled, true, rc.raw, binfo, &vt.blocks, blocks_cfg, now_ms);
        }
        if (yi == 0 and scrolled and width >= 10) {
            var sbuf: [64]u8 = undefined;
            const sc_x = width -| 9;
            if (std.fmt.bufPrint(&sbuf, "\x1b[1;{d}H\x1b[1;38;5;0;48;5;3m SCROLLED \x1b[0m", .{sc_x + 1})) |s| {
                row_scratch.appendSlice(alloc, s) catch {};
            } else |_| {}
        }

        const row_hash = std.hash.Wyhash.hash(0x70c510 + yi, row_scratch.items);
        if (full_repaint) {
            if (yi < prev_row_hashes.len) prev_row_hashes[yi] = row_hash;
            if (row_scratch.items.len > 0) {
                out.appendSlice(alloc, row_scratch.items) catch return .{ .changed = true, .full_clear = true, .has_kitty = has_kitty };
            }
        } else {
            const same = (yi < prev_row_hashes.len and prev_row_hashes[yi] == row_hash);
            if (!same) {
                if (yi < prev_row_hashes.len) prev_row_hashes[yi] = row_hash;
                var ebuf: [24]u8 = undefined;
                if (std.fmt.bufPrint(&ebuf, "\x1b[{d};1H\x1b[2K", .{yi + 1})) |es| {
                    out.appendSlice(alloc, es) catch return .{ .changed = true, .has_kitty = has_kitty };
                } else |_| {}
                if (row_scratch.items.len > 0) {
                    out.appendSlice(alloc, row_scratch.items) catch return .{ .changed = true, .has_kitty = has_kitty };
                }
                any_changed = true;
            }
        }
    }

    if ((full_repaint and has_kitty) or (!full_repaint and kitty_changed)) {
        appendLayerKittyAnsi(out, alloc, kitty_buf[0..kitty_res.count], !full_repaint and had_kitty);
    }
    prev_kitty_hash.* = kitty_res.hash;

    return .{ .changed = any_changed, .full_clear = full_repaint, .has_kitty = has_kitty };
}

const PendingSizedDraw = struct {
    row: u16,
    col: u16,
    style: vaxis.Style,
    entry: core.sized_text.Entry,
};

threadlocal var tl_sized_draws: [128]PendingSizedDraw = undefined;
threadlocal var tl_sized_draw_len: usize = 0;
threadlocal var tl_last_sized_hash: u64 = 0;
threadlocal var tl_had_sized_draws: bool = false;

fn cellOccluded(x: u16, y: u16, occluders: []const Rect) bool {
    for (occluders) |occ| {
        if (x >= occ.x and x < occ.x + occ.w and y >= occ.y and y < occ.y + occ.h) return true;
    }
    return false;
}

/// Emit queued Layer 0 OSC 66 sized text draws collected during tiled pane rendering.
pub fn flushSizedDraws(writer: anytype, force_emit: bool) !void {
    const items = tl_sized_draws[0..tl_sized_draw_len];
    defer tl_sized_draw_len = 0;
    if (items.len == 0) {
        tl_had_sized_draws = false;
        tl_last_sized_hash = 0;
        return;
    }

    var sh = std.hash.Wyhash.init(0x6651);
    for (items) |d| {
        sh.update(std.mem.asBytes(&d.row));
        sh.update(std.mem.asBytes(&d.col));
        sh.update(std.mem.asBytes(&d.entry.scale));
        sh.update(d.entry.slice());
    }
    const sig = sh.final();
    if (!force_emit and tl_had_sized_draws and sig == tl_last_sized_hash) return;
    tl_had_sized_draws = true;
    tl_last_sized_hash = sig;

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.heap.c_allocator);
    for (items) |d| {
        var pos_buf: [24]u8 = undefined;
        if (std.fmt.bufPrint(&pos_buf, "\x1b[{d};{d}H", .{ d.row + 1, d.col + 1 })) |ps| {
            buf.appendSlice(std.heap.c_allocator, ps) catch continue;
        } else |_| continue;
        appendVaxisStyleSgr(&buf, std.heap.c_allocator, d.style);
        var osc_buf: [128]u8 = undefined;
        if (d.entry.formatOsc66(&osc_buf)) |seq| {
            buf.appendSlice(std.heap.c_allocator, seq) catch continue;
        }
    }
    if (buf.items.len > 0) {
        buf.appendSlice(std.heap.c_allocator, "\x1b[0m") catch {};
        try writer.writeAll(buf.items);
    }
}

/// One row being drawn, and everything a cell of it needs.
const RowCtx = struct {
    win: vaxis.Window,
    y: u16,
    /// Columns that may be drawn: the row's width, clipped to the window.
    cols: usize,
    raw_cells: []const pagepkg.Cell,
    graphemes: []const []const u21,
    styles: []const Style,
    pin: ghostty.PageList.Pin,
    arena: std.mem.Allocator,
    ns_table: *NamespaceTable,
    host_colors: ?*HostColors,
    reverse_screen: bool = false,
    vt: *core.VT,
    occluders: []const Rect = &.{},
    block_bg: ?vaxis.Color = null,
    knot_session: ?*const core.knot_session.KnotSession = null,
};

/// Draw source cell `src` at column `dst`. Returns the source columns it spans.
fn drawCell(row: RowCtx, src: usize, dst: usize) usize {
    const raw = row.raw_cells[src];

    // The namespace is carried by the cell itself, stamped when it was
    // written. hexe never infers it from what is on screen: a program
    // selects a namespace, and the cells it writes remember it.
    const cell_ns: u8 = if (raw.style_id != 0) row.styles[src].flags.ns else 0;
    const cell_defaults = row.ns_table.defaultsFor(cell_ns);

    // Skip spacer tails (prise: server.zig:930-933)
    if (raw.wide == .spacer_tail) return 1;

    const is_direct_color = (raw.content_tag == .bg_color_rgb or
        raw.content_tag == .bg_color_palette);
    const cp = raw.codepoint();
    if (core.sized_text.isCont(cp) or core.sized_text.entryId(cp) != null) {
        var style = if (raw.style_id != 0)
            convertStyle(row.styles[src], raw, is_direct_color, row.ns_table, cell_ns, cell_defaults, row.host_colors)
        else
            convertDefaultStyle(raw, is_direct_color, cell_defaults);
        if (row.reverse_screen) style.reverse = !style.reverse;
        row.win.writeCell(@intCast(dst), row.y, .{
            .char = .{ .grapheme = " ", .width = 1 },
            .style = style,
        });
        if (core.sized_text.entryId(cp)) |sid| {
            if (row.vt.sized_text.entry(sid)) |entry| {
                if (row.win.x_off >= 0 and row.win.y_off >= 0) {
                    const abs_x: u16 = @intCast(row.win.x_off + @as(i17, @intCast(dst)));
                    const abs_y: u16 = @intCast(row.win.y_off + @as(i17, @intCast(row.y)));
                    if (!cellOccluded(abs_x, abs_y, row.occluders) and tl_sized_draw_len < tl_sized_draws.len) {
                        tl_sized_draws[tl_sized_draw_len] = .{
                            .row = abs_y,
                            .col = abs_x,
                            .style = style,
                            .entry = entry.*,
                        };
                        tl_sized_draw_len += 1;
                    }
                }
            }
        }
        return 1;
    }
    if (!is_direct_color and raw.style_id == 0 and !raw.hyperlink and
        (cp == 0 or cp == ' ') and cell_defaults.bg == null and !row.reverse_screen and row.block_bg == null)
    {
        return 1;
    }

    const cell_width: u8 = if (raw.wide == .wide) 2 else 1;

    const grapheme_tail: []const u21 = if (raw.content_tag == .codepoint_grapheme)
        row.graphemes[src]
    else
        &.{};

    const text = resolveCellText(row.arena, raw, grapheme_tail, is_direct_color) catch " ";

    var style = if (raw.style_id != 0)
        convertStyle(row.styles[src], raw, is_direct_color, row.ns_table, cell_ns, cell_defaults, row.host_colors)
    else
        convertDefaultStyle(raw, is_direct_color, cell_defaults);
    if (row.block_bg) |bbg| {
        if (style.bg == .default) style.bg = bbg;
    }
    if (row.reverse_screen) style.reverse = !style.reverse;

    const link = resolveCellLink(row.arena, row.pin, @intCast(src), raw, row.knot_session);

    row.win.writeCell(@intCast(dst), row.y, .{
        .char = .{ .grapheme = text, .width = cell_width },
        .style = style,
        .link = link,
    });

    // Write explicit spacer cells for wide characters
    // (prise: Surface.zig:264-270)
    if (cell_width == 2 and dst + 1 < row.cols) {
        row.win.writeCell(@intCast(dst + 1), row.y, .{
            .char = .{ .grapheme = "", .width = 0 },
            .style = style,
            .link = link,
        });
    }

    return cell_width;
}

/// Layout of an OSC 44102 stretch row.
pub const StretchInfo = struct {
    /// Fill cells on the row.
    fills: usize,
    /// One past the last cell the program wrote.
    end: usize,
    /// Columns the fills share.
    free: usize,
};

/// The row's stretch layout at `cols` columns, or null when it has no fill.
pub fn stretchInfo(raw_cells: []const pagepkg.Cell, cols: usize) ?StretchInfo {
    var fills: usize = 0;
    var end: usize = 0;
    for (raw_cells[0..@min(cols, raw_cells.len)], 0..) |raw, c| {
        const cp = raw.codepoint();
        if (core.stretch.fillId(cp) != null) fills += 1;
        if (cp != 0 or raw.style_id != 0 or raw.content_tag != .codepoint) end = c + 1;
    }
    if (fills == 0) return null;
    return .{ .fills = fills, .end = end, .free = cols -| (end - fills) };
}

/// The drawn column of source column `src` on a stretch row.
pub fn stretchColumn(raw_cells: []const pagepkg.Cell, info: StretchInfo, src: usize) usize {
    var dst: usize = 0;
    var nth: usize = 0;
    for (raw_cells[0..@min(src, info.end)]) |raw| {
        if (core.stretch.fillId(raw.codepoint()) != null) {
            dst += core.stretch.fillWidth(info.free, info.fills, nth);
            nth += 1;
        } else dst += 1;
    }
    return dst + (src -| info.end);
}

/// The source column drawn at column `dst` on a stretch row.
pub fn stretchSource(raw_cells: []const pagepkg.Cell, info: StretchInfo, dst: usize) usize {
    var at: usize = 0;
    var nth: usize = 0;
    for (raw_cells[0..info.end], 0..) |raw, src| {
        var w: usize = 1;
        if (core.stretch.fillId(raw.codepoint()) != null) {
            w = core.stretch.fillWidth(info.free, info.fills, nth);
            nth += 1;
        }
        if (dst < at + w) return src;
        at += w;
    }
    return info.end + (dst -| at);
}

/// Draw a stretch row: content shifted right past the fills before it, each
/// fill its pattern repeated across its share of the free width. Content past
/// the pane's edge is cut.
fn drawStretchRow(row: RowCtx, stretch: *const core.stretch.State, info: StretchInfo) void {
    var src: usize = 0;
    var dst: usize = 0;
    var nth: usize = 0;
    while (src < info.end and dst < row.cols) {
        if (core.stretch.fillId(row.raw_cells[src].codepoint())) |id| {
            const w = core.stretch.fillWidth(info.free, info.fills, nth);
            nth += 1;
            if (stretch.pattern(id)) |pattern| drawFill(row, src, dst, w, pattern);
            dst += w;
            src += 1;
            continue;
        }
        const span = drawCell(row, src, dst);
        src += span;
        dst += span;
    }
}

fn drawFill(row: RowCtx, src: usize, dst: usize, width: usize, pattern: *const core.stretch.Pattern) void {
    const raw = row.raw_cells[src];
    const cell_ns: u8 = if (raw.style_id != 0) row.styles[src].flags.ns else 0;
    const cell_defaults = row.ns_table.defaultsFor(cell_ns);
    const style = if (raw.style_id != 0)
        convertStyle(row.styles[src], raw, false, row.ns_table, cell_ns, cell_defaults, row.host_colors)
    else
        convertDefaultStyle(raw, false, cell_defaults);

    var i: usize = 0;
    while (i < width and dst + i < row.cols) : (i += 1) {
        row.win.writeCell(@intCast(dst + i), row.y, .{
            .char = .{ .grapheme = glyphText(row.arena, pattern.at(i)), .width = 1 },
            .style = style,
        });
    }
}

fn glyphText(arena: std.mem.Allocator, cp: u21) []const u8 {
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &buf) catch return " ";
    return arena.dupe(u8, buf[0..n]) catch " ";
}

/// Convert ghostty cell content to a UTF-8 string.
/// Handles single codepoints AND multi-codepoint grapheme clusters.
/// (prise: server.zig:844-871)
fn resolveCellText(
    alloc: std.mem.Allocator,
    raw: pagepkg.Cell,
    grapheme_tail: []const u21,
    is_direct_color: bool,
) ![]const u8 {
    if (is_direct_color) return " ";

    const cp = raw.codepoint();
    if (isKittyGraphicsPlaceholder(cp)) return " ";
    if (cp == 0 or cp < 32 or cp == 127) return " ";

    // Spacer head (end-of-line wide char wrap) -> blank
    if (raw.wide == .spacer_head) return " ";

    // Fast path: single ASCII codepoint (95%+ of terminal content)
    if (cp < 128 and grapheme_tail.len == 0) return ascii_lut[cp..][0..1];

    // Multi-codepoint grapheme cluster (primary codepoint + tail)
    if (grapheme_tail.len > 0) {
        const max_len = (1 + grapheme_tail.len) * 4;
        var out = try alloc.alloc(u8, max_len);
        errdefer alloc.free(out);
        var n: usize = 0;
        n += std.unicode.utf8Encode(cp, out[n..][0..4]) catch |err| {
            core.logging.logError("terminal", "failed to encode grapheme primary codepoint", err);
            return " ";
        };
        for (grapheme_tail) |tail_cp| {
            n += std.unicode.utf8Encode(tail_cp, out[n..][0..4]) catch |err| {
                core.logging.logError("terminal", "failed to encode grapheme tail codepoint", err);
                return " ";
            };
        }
        return out[0..n];
    }

    // Non-ASCII: encode to UTF-8 via arena
    var utf8_buf: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(cp, &utf8_buf) catch |err| {
        core.logging.logError("terminal", "failed to encode cell codepoint", err);
        return " ";
    };
    return try alloc.dupe(u8, utf8_buf[0..len]);
}

fn isKittyGraphicsPlaceholder(cp: u21) bool {
    if (@hasDecl(ghostty, "kitty") and
        @hasDecl(ghostty.kitty, "graphics") and
        @hasDecl(ghostty.kitty.graphics, "unicode") and
        @hasDecl(ghostty.kitty.graphics.unicode, "placeholder"))
    {
        return cp == ghostty.kitty.graphics.unicode.placeholder;
    }
    return false;
}

const ImageFormat = @FieldType(ghostty.kitty.graphics.Image, "format");

fn imageFormatToVaxis(format: ImageFormat) ?vaxis.Image.TransmitFormat {
    return switch (format) {
        .rgb => .rgb,
        // Kitty carries no greyscale format, so these travel as their
        // colour equivalents after expandGrey.
        .gray_alpha, .rgba => .rgba,
        .gray => .rgb,
        .png => .png,
    };
}

/// Widen a greyscale payload to the RGB/RGBA the Kitty protocol can carry.
///
/// ghostty only produces these by decoding a PNG, and the vendored revision
/// always decodes to RGBA — so nothing hits this today. It exists because the
/// alternative when it does is an image that silently fails to appear, and
/// `scripts/vendor-ghostty.sh` follows upstream.
fn expandGrey(arena: std.mem.Allocator, format: ImageFormat, data: []const u8) ?[]const u8 {
    const src_bpp: usize = switch (format) {
        .gray => 1,
        .gray_alpha => 2,
        else => return data,
    };
    const px = data.len / src_bpp;
    const out = arena.alloc(u8, px * (src_bpp + 2)) catch |err| {
        core.logging.logError("terminal", "failed to allocate greyscale image expansion", err);
        return null;
    };
    for (0..px) |i| {
        const v = data[i * src_bpp];
        const o = i * (src_bpp + 2);
        out[o] = v;
        out[o + 1] = v;
        out[o + 2] = v;
        if (src_bpp == 2) out[o + 3] = data[i * 2 + 1];
    }
    return out;
}

var deferred_kitty_frees: [256]u32 = undefined;
var deferred_kitty_free_count: usize = 0;

fn deferFreeKittyImage(vx: *vaxis.Vaxis, writer: *std.Io.Writer, host_id: u32) void {
    if (deferred_kitty_free_count < deferred_kitty_frees.len) {
        deferred_kitty_frees[deferred_kitty_free_count] = host_id;
        deferred_kitty_free_count += 1;
    } else {
        vx.freeImage(writer, host_id);
    }
}

/// Free Kitty images retired during this frame after `vx.render()` swaps the
/// terminal to their replacements inside DEC 2026 synchronized output.
pub fn flushDeferredKittyFrees(vx: *vaxis.Vaxis, writer: *std.Io.Writer) void {
    if (deferred_kitty_free_count == 0) return;
    if (vx.caps.kitty_graphics) {
        for (deferred_kitty_frees[0..deferred_kitty_free_count]) |id| {
            writer.print("\x1b_Ga=d,d=I,i={d},q=2;\x1b\\", .{id}) catch {};
        }
    }
    deferred_kitty_free_count = 0;
}

pub fn syncKittyImages(vt: *core.VT, vx: *vaxis.Vaxis, stdout: std.Io.File, arena: std.mem.Allocator) void {
    const Storage = @TypeOf(vt.terminal.screens.active.kitty_images);
    if (comptime !@hasField(Storage, "images")) return;

    if (!vx.caps.kitty_graphics) return;

    const storage = &vt.terminal.screens.active.kitty_images;

    var tty_buf: [4096]u8 = undefined;
    var writer = stdout.writerStreaming(core.compat.io(), &tty_buf);

    var stale: std.ArrayList(u32) = .empty;
    defer stale.deinit(arena);

    var cache_it = vt.kitty_image_cache.iterator();
    while (cache_it.next()) |entry| {
        if (!storage.images.contains(entry.key_ptr.*)) {
            stale.append(arena, entry.key_ptr.*) catch |err| {
                core.logging.logError("terminal", "failed to collect stale Kitty image cache entry", err);
            };
        }
    }

    for (stale.items) |ghost_id| {
        if (vt.kitty_image_cache.get(ghost_id)) |cached| {
            deferFreeKittyImage(vx, &writer.interface, cached.host_id);
        }
        _ = vt.kitty_image_cache.remove(ghost_id);
    }

    var it = storage.images.iterator();
    while (it.next()) |entry| {
        const ghost_id = entry.key_ptr.*;
        const img = entry.value_ptr.*;
        const img_bytes = img.renderData().bytes() orelse continue;
        const fmt = imageFormatToVaxis(img.format) orelse continue;

        if (vt.kitty_image_cache.get(ghost_id)) |cached| {
            if (cached.generation == img.generation) continue;
            deferFreeKittyImage(vx, &writer.interface, cached.host_id);
            _ = vt.kitty_image_cache.remove(ghost_id);
        }

        const w: u16 = @intCast(@min(img.width, std.math.maxInt(u16)));
        const h: u16 = @intCast(@min(img.height, std.math.maxInt(u16)));
        if (w == 0 or h == 0) continue;

        const payload = expandGrey(arena, img.format, img_bytes) orelse continue;
        const vimg = vx.transmitImage(arena, &writer.interface, payload, w, h, fmt) catch |err| {
            core.logging.logError("terminal", "failed to transmit Kitty image", err);
            continue;
        };
        vt.kitty_image_cache.put(ghost_id, .{
            .host_id = vimg.id,
            .generation = img.generation,
        }) catch |err| {
            core.logging.logError("terminal", "failed to cache Kitty image metadata", err);
        };
    }
}

pub fn freeCachedKittyImages(vt: *core.VT, vx: *vaxis.Vaxis, tty: anytype) void {
    flushDeferredKittyFrees(vx, tty);
    var it = vt.kitty_image_cache.iterator();
    while (it.next()) |entry| {
        vx.freeImage(tty, entry.value_ptr.host_id);
    }
    vt.kitty_image_cache.clearRetainingCapacity();
}

/// Draw all Kitty placements (pin, virtual, and relative) from RenderState.
fn drawKittyPlacements(
    win: vaxis.Window,
    state: *const RenderState,
    vt: *core.VT,
    graphics: bool,
    occluders: []const Rect,
    dview: *const core.display_map.DisplayView,
    row_pins: []const ghostty.PageList.Pin,
) void {
    const Storage = @TypeOf(vt.terminal.screens.active.kitty_images);
    if (comptime !@hasDecl(Storage, "imageById")) return;

    const storage = &vt.terminal.screens.active.kitty_images;

    var it = state.imagePlacementIterator();
    while (it.next()) |placement| {
        if (placement.cols == 0 or placement.rows == 0) continue;
        var draw_y: i32 = placement.y;
        if (dview.projected) {
            if (placement.y < 0 or @as(usize, @intCast(placement.y)) >= row_pins.len) continue;
            const mapped = dview.displayYForPin(row_pins[@intCast(placement.y)]) orelse continue;
            draw_y = @intCast(mapped);
        }
        if (placement.x >= @as(i32, win.width) or draw_y >= @as(i32, win.height)) continue;

        const hidden_left: u32 = if (placement.x < 0) @intCast(-placement.x) else 0;
        const hidden_top: u32 = if (draw_y < 0) @intCast(-draw_y) else 0;
        if (hidden_left >= placement.cols or hidden_top >= placement.rows) continue;

        const col: u16 = if (placement.x < 0) 0 else @intCast(placement.x);
        const row: u16 = if (draw_y < 0) 0 else @intCast(draw_y);
        const size_cols: u16 = @intCast(@min(placement.cols - hidden_left, std.math.maxInt(u16)));
        const size_rows: u16 = @intCast(@min(placement.rows - hidden_top, std.math.maxInt(u16)));
        if (size_cols == 0 or size_rows == 0) continue;

        const image = storage.imageById(placement.image_id);
        const full_w: u32 = if (placement.source_width != 0)
            placement.source_width
        else if (image) |img|
            img.width
        else
            continue;
        const full_h: u32 = if (placement.source_height != 0)
            placement.source_height
        else if (image) |img|
            img.height
        else
            continue;
        if (full_w == 0 or full_h == 0) continue;

        const skip_x: u32 = @intCast(@as(u64, full_w) * hidden_left / placement.cols);
        const skip_y: u32 = @intCast(@as(u64, full_h) * hidden_top / placement.rows);
        const src_x = placement.source_x + skip_x;
        const src_y = placement.source_y + skip_y;
        const src_w = @max(1, full_w -| skip_x);
        const src_h = @max(1, full_h -| skip_y);

        if (!graphics) {
            const img = image orelse continue;
            const src = image_fallback.Source.from(img) orelse continue;
            image_fallback.paint(win, src, .{
                .col = col,
                .row = row,
                .cols = size_cols,
                .rows = size_rows,
                .src_x = src_x,
                .src_y = src_y,
                .src_w = src_w,
                .src_h = src_h,
            });
            continue;
        }

        const cached = vt.kitty_image_cache.get(placement.image_id) orelse continue;
        const vis = visibleFor(win, col, row, size_cols, size_rows, occluders) orelse continue;
        const clip = clipSource(vis.full, vis.part, src_x, src_y, src_w, src_h);
        writeImageCellPreserve(win, vis.col, vis.row, .{
            .img_id = cached.host_id,
            .options = .{
                .pixel_offset = .{
                    .x = if (hidden_left == 0) @intCast(@min(placement.offset_x, std.math.maxInt(u16))) else 0,
                    .y = if (hidden_top == 0) @intCast(@min(placement.offset_y, std.math.maxInt(u16))) else 0,
                },
                .size = .{ .rows = vis.part.h, .cols = vis.part.w },
                .clip_region = .{
                    .x = @intCast(@min(clip.x, std.math.maxInt(u16))),
                    .y = @intCast(@min(clip.y, std.math.maxInt(u16))),
                    .width = @intCast(@min(clip.w, std.math.maxInt(u16))),
                    .height = @intCast(@min(clip.h, std.math.maxInt(u16))),
                },
                .z_index = placement.z,
            },
        });
    }
}

/// Trim an image's cell rectangle to the part no occluder covers.
///
/// Occluders are in SCREEN cells and the placement is in window cells, so the
/// rectangle is lifted into screen space to be compared and the answer brought
/// back. Returns null when the image is entirely hidden.
fn visibleFor(
    win: vaxis.Window,
    col: u16,
    row: u16,
    cols: u16,
    rows: u16,
    occluders: []const Rect,
) ?struct { col: u16, row: u16, full: Rect, part: Rect } {
    const full: Rect = .{ .x = col, .y = row, .w = cols, .h = rows };
    if (occluders.len == 0) return .{ .col = col, .row = row, .full = full, .part = full };

    const screen: Rect = .{
        .x = @intCast(@min(@as(i32, std.math.maxInt(u16)), win.x_off + @as(i32, col))),
        .y = @intCast(@min(@as(i32, std.math.maxInt(u16)), win.y_off + @as(i32, row))),
        .w = cols,
        .h = rows,
    };
    const vis = visiblePart(screen, occluders) orelse return null;
    const local: Rect = .{
        .x = @intCast(@as(i32, vis.x) - win.x_off),
        .y = @intCast(@as(i32, vis.y) - win.y_off),
        .w = vis.w,
        .h = vis.h,
    };
    return .{ .col = local.x, .row = local.y, .full = full, .part = local };
}

fn writeImageCellPreserve(win: vaxis.Window, col: u16, row: u16, placement: vaxis.Image.Placement) void {
    if (win.readCell(col, row)) |existing| {
        var cell = existing;
        cell.image = placement;
        win.writeCell(col, row, cell);
        return;
    }
    win.writeCell(col, row, .{ .image = placement });
}

/// The OSC 133 zone a row carries a mark for, or null when it carries none.
fn rowZone(pin: ghostty.PageList.Pin) ?core.palette.Zone {
    return switch (pin.rowAndCell().row.semantic_prompt) {
        .none => null,
        .prompt => .prompt,
        .prompt_continuation => .prompt_continuation,
    };
}

/// Indexed colour → vaxis colour, through the namespace table.
///
/// Slot 0 answers `passthrough`, so the index stays in the output and the host
/// terminal resolves it against the user's theme, exactly as before namespaces
/// existed. Only a real namespace bakes RGB into the stream.
inline fn resolveColor(ns_table: *const NamespaceTable, ns: u8, idx: u8) vaxis.Color {
    return switch (ns_table.resolveIndex(ns, idx)) {
        .passthrough => |i| .{ .index = i },
        .rgb => |c| .{ .rgb = .{ c.r, c.g, c.b } },
    };
}

/// Convert ghostty Style to vaxis Style.
/// (prise: server.zig:686-743)
fn convertStyle(
    gs: Style,
    raw: pagepkg.Cell,
    is_direct_color: bool,
    ns_table: *const NamespaceTable,
    ns: u8,
    defaults: core.palette.Defaults,
    host_colors: ?*HostColors,
) vaxis.Style {
    var style = vaxis.Style{};

    // Foreground. `.none` means the cell named no colour, so it takes the
    // namespace's default when there is one and the terminal's otherwise.
    switch (gs.fg_color.value()) {
        .none => if (defaults.fg) |c| {
            style.fg = .{ .rgb = .{ c.r, c.g, c.b } };
        },
        .palette => |idx| style.fg = resolveColor(ns_table, ns, @intCast(idx)),
        .rgb => |rgb| style.fg = .{ .rgb = .{ rgb.r, rgb.g, rgb.b } },
    }

    // Background
    switch (gs.bg_color.value()) {
        .none => if (defaults.bg) |c| {
            style.bg = .{ .rgb = .{ c.r, c.g, c.b } };
        },
        .palette => |idx| style.bg = resolveColor(ns_table, ns, @intCast(idx)),
        .rgb => |rgb| style.bg = .{ .rgb = .{ rgb.r, rgb.g, rgb.b } },
    }

    // Direct color cells override bg (prise: server.zig:938-946)
    if (is_direct_color) {
        applyDirectColor(&style, raw);
    }

    // Underline color
    switch (gs.underline_color.value()) {
        .none => {},
        .palette => {},
        .rgb => |rgb| style.ul = .{ .rgb = .{ rgb.r, rgb.g, rgb.b } },
    }

    // Flags (prise: server.zig:725-740)
    style.bold = gs.flags.bold;
    style.dim = gs.flags.faint;
    style.italic = gs.flags.italic;
    style.reverse = gs.flags.inverse;
    style.blink = gs.flags.blink;
    style.strikethrough = gs.flags.strikethrough;

    style.ul_style = switch (gs.flags.underline) {
        .none => .off,
        .single => .single,
        .double => .double,
        .curly => .curly,
        .dotted => .dotted,
        .dashed => .dashed,
    };

    const fg_mix = gs.fgMixPercent();
    if (fg_mix < core.blend.OPAQUE_PERCENT) {
        applyForegroundMix(&style, fg_mix, host_colors);
    }

    return style;
}

const DefaultKind = enum { foreground, background };

fn applyForegroundMix(style: *vaxis.Style, percent: u8, maybe_colors: ?*HostColors) void {
    const colors = maybe_colors orelse return;
    var displayed_fg = style.fg;
    var displayed_bg = style.bg;
    var fg_default: DefaultKind = .foreground;
    var bg_default: DefaultKind = .background;
    if (style.reverse) {
        std.mem.swap(vaxis.Color, &displayed_fg, &displayed_bg);
        std.mem.swap(DefaultKind, &fg_default, &bg_default);
    }

    const foreground = resolveHostRgb(colors, displayed_fg, fg_default) orelse return;
    const background = resolveHostRgb(colors, displayed_bg, bg_default) orelse return;
    const mixed = core.blend.mixRgb(foreground, background, percent);
    style.fg = .{ .rgb = .{ mixed.r, mixed.g, mixed.b } };
    style.bg = displayed_bg;
    style.reverse = false;
}

pub fn benchmarkMixedViewport() !u64 {
    var colors: HostColors = .{};
    colors.palette[1] = .{ .r = 255, .g = 0, .b = 0 };
    colors.background = .{ .r = 0, .g = 0, .b = 0 };
    var timer = try core.compat.Timer.start();
    for (0..50 * 200) |_| {
        var style: vaxis.Style = .{ .fg = .{ .index = 1 } };
        applyForegroundMix(&style, 30, &colors);
        std.mem.doNotOptimizeAway(style);
    }
    return timer.read();
}

fn resolveHostRgb(colors: *HostColors, color: vaxis.Color, default_kind: DefaultKind) ?core.palette.RGB {
    return switch (color) {
        .rgb => |rgb| .{ .r = rgb[0], .g = rgb[1], .b = rgb[2] },
        .index => |index| colors.resolvePalette(index),
        .default => switch (default_kind) {
            .foreground => colors.resolveForeground(),
            .background => colors.resolveBackground(),
        },
    };
}

/// Style for a cell carrying no style of its own. It still belongs to the row's
/// namespace, so the namespace's defaults apply — these are the majority of
/// cells, and skipping them here would leave a background painted only under
/// text that happened to be styled.
fn convertDefaultStyle(raw: pagepkg.Cell, is_direct_color: bool, defaults: core.palette.Defaults) vaxis.Style {
    var style = vaxis.Style{};
    if (defaults.fg) |c| style.fg = .{ .rgb = .{ c.r, c.g, c.b } };
    if (defaults.bg) |c| style.bg = .{ .rgb = .{ c.r, c.g, c.b } };
    if (is_direct_color) applyDirectColor(&style, raw);
    return style;
}

fn applyDirectColor(style: *vaxis.Style, raw: pagepkg.Cell) void {
    if (raw.content_tag == .bg_color_rgb) {
        const c = raw.content.color_rgb;
        style.bg = .{ .rgb = .{ c.r, c.g, c.b } };
    } else if (raw.content_tag == .bg_color_palette) {
        style.bg = .{ .index = raw.content.color_palette.data };
    }
}

/// Rewrite `file://[host]/path` OSC 8 URIs to `<scheme>://<did>/path` for remote panes.
pub fn rewriteRemoteHyperlink(
    arena: std.mem.Allocator,
    uri_src: []const u8,
    knot_session: ?*const core.knot_session.KnotSession,
) ?[]u8 {
    const ks = knot_session orelse return null;
    if (!std.mem.startsWith(u8, uri_src, "file://")) return null;
    const after = uri_src["file://".len..];
    const slash = std.mem.indexOfScalar(u8, after, '/') orelse return null;
    const path = after[slash..];
    if (path.len == 0 or path[0] != '/') return null;
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(arena, ks.scheme) catch return null;
    out.appendSlice(arena, "://") catch return null;
    for (ks.did) |c| {
        if (c == ':') {
            out.appendSlice(arena, "%3A") catch return null;
        } else if (c == '%') {
            out.appendSlice(arena, "%25") catch return null;
        } else {
            out.append(arena, c) catch return null;
        }
    }
    out.appendSlice(arena, path) catch return null;
    return out.toOwnedSlice(arena) catch null;
}

fn resolveCellLink(
    arena: std.mem.Allocator,
    pin: ghostty.PageList.Pin,
    x: u16,
    raw: pagepkg.Cell,
    knot_session: ?*const core.knot_session.KnotSession,
) vaxis.Cell.Hyperlink {
    if (!raw.hyperlink) return .{};

    const page = pin.node.page();
    const rac = page.getRowAndCell(x, pin.y);
    if (!rac.cell.hyperlink) return .{};

    const id = page.lookupHyperlink(rac.cell) orelse return .{};
    const entry = page.hyperlink_set.get(page.memory, id);
    const uri_src = entry.uri.slice(page.memory);
    if (uri_src.len == 0) return .{};

    const uri = rewriteRemoteHyperlink(arena, uri_src, knot_session) orelse
        (arena.dupe(u8, uri_src) catch |err| {
            core.logging.logError("terminal", "failed to allocate hyperlink URI", err);
            return .{};
        });
    var params: []const u8 = "";

    switch (entry.id) {
        .implicit => {},
        .explicit => |id_slice| {
            const id_src = id_slice.slice(page.memory);
            if (id_src.len > 0) {
                const out = arena.alloc(u8, 3 + id_src.len) catch |err| {
                    core.logging.logError("terminal", "failed to allocate hyperlink id params", err);
                    return .{ .uri = uri };
                };
                std.mem.copyForwards(u8, out[0..3], "id=");
                std.mem.copyForwards(u8, out[3..], id_src);
                params = out;
            }
        },
    }

    return .{ .uri = uri, .params = params };
}

const testing = std.testing;

test "foreground mix resolves indexed source over default background" {
    var colors: HostColors = .{};
    colors.palette[1] = .{ .r = 255, .g = 0, .b = 0 };
    colors.background = .{ .r = 0, .g = 0, .b = 0 };
    var style: vaxis.Style = .{ .fg = .{ .index = 1 } };

    applyForegroundMix(&style, 30, &colors);

    try testing.expectEqual(vaxis.Color{ .rgb = .{ 77, 0, 0 } }, style.fg);
    try testing.expectEqual(vaxis.Color.default, style.bg);
    try testing.expect(!style.reverse);
}

test "foreground mix normalizes reverse exactly once" {
    var colors: HostColors = .{};
    var style: vaxis.Style = .{
        .fg = .{ .rgb = .{ 255, 0, 0 } },
        .bg = .{ .rgb = .{ 0, 0, 255 } },
        .reverse = true,
    };

    applyForegroundMix(&style, 30, &colors);

    try testing.expectEqual(vaxis.Color{ .rgb = .{ 179, 0, 77 } }, style.fg);
    try testing.expectEqual(vaxis.Color{ .rgb = .{ 255, 0, 0 } }, style.bg);
    try testing.expect(!style.reverse);
}

test "foreground mix leaves unresolved colours opaque" {
    var colors: HostColors = .{};
    const original: vaxis.Style = .{ .fg = .{ .index = 1 }, .bg = .default, .reverse = true };
    var style = original;

    applyForegroundMix(&style, 30, &colors);

    try testing.expect(style.eql(original));
}

test "visiblePart keeps the largest strip a float leaves" {
    const img: Rect = .{ .x = 0, .y = 0, .w = 60, .h = 24 };

    // A float across the bottom half: the top strip survives, full width.
    const bottom: Rect = .{ .x = 0, .y = 12, .w = 60, .h = 12 };
    const top = visiblePart(img, &.{bottom}).?;
    try testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 60, .h = 12 }, top);

    // A float down the right: the left strip survives, full height.
    const right: Rect = .{ .x = 40, .y = 0, .w = 20, .h = 24 };
    const left = visiblePart(img, &.{right}).?;
    try testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 40, .h = 24 }, left);

    // A float in the middle: whichever of the four strips is biggest, and it
    // must not overlap the float.
    const middle: Rect = .{ .x = 20, .y = 8, .w = 20, .h = 8 };
    const part = visiblePart(img, &.{middle}).?;
    try testing.expect(part.area() > 0);
    try testing.expect(!part.intersects(middle));
}

test "visiblePart gives up when nothing is left" {
    const img: Rect = .{ .x = 5, .y = 5, .w = 10, .h = 10 };

    // Covered outright.
    try testing.expect(visiblePart(img, &.{.{ .x = 0, .y = 0, .w = 40, .h = 40 }}) == null);
    // Covered exactly.
    try testing.expect(visiblePart(img, &.{img}) == null);

    // Two floats that between them leave nothing.
    const halves = [_]Rect{
        .{ .x = 0, .y = 0, .w = 40, .h = 10 },
        .{ .x = 0, .y = 10, .w = 40, .h = 40 },
    };
    try testing.expect(visiblePart(img, &halves) == null);
}

test "visiblePart leaves an untouched image alone" {
    const img: Rect = .{ .x = 4, .y = 2, .w = 20, .h = 10 };
    try testing.expectEqual(img, visiblePart(img, &.{}).?);
    // A float elsewhere on the screen changes nothing.
    try testing.expectEqual(img, visiblePart(img, &.{.{ .x = 40, .y = 20, .w = 10, .h = 5 }}).?);
    // Nor does one that merely touches an edge without covering a cell.
    try testing.expectEqual(img, visiblePart(img, &.{.{ .x = 24, .y = 2, .w = 6, .h = 10 }}).?);
}

test "clipSource keeps the piece of the picture that belongs in the strip" {
    const full: Rect = .{ .x = 0, .y = 0, .w = 60, .h = 24 };

    // The top half of the destination shows the top half of the source.
    const top = clipSource(full, .{ .x = 0, .y = 0, .w = 60, .h = 12 }, 0, 0, 600, 240);
    try testing.expectEqual(@as(u32, 0), top.y);
    try testing.expectEqual(@as(u32, 120), top.h);
    try testing.expectEqual(@as(u32, 600), top.w);

    // The bottom half starts halfway down it.
    const bottom = clipSource(full, .{ .x = 0, .y = 12, .w = 60, .h = 12 }, 0, 0, 600, 240);
    try testing.expectEqual(@as(u32, 120), bottom.y);
    try testing.expectEqual(@as(u32, 120), bottom.h);

    // An existing source offset is kept rather than replaced.
    const offset = clipSource(full, .{ .x = 30, .y = 0, .w = 30, .h = 24 }, 100, 50, 600, 240);
    try testing.expectEqual(@as(u32, 400), offset.x);
    try testing.expectEqual(@as(u32, 50), offset.y);
    try testing.expectEqual(@as(u32, 300), offset.w);
}

test "deferred Kitty frees flush in order after render" {
    deferred_kitty_free_count = 0;
    var vx: vaxis.Vaxis = undefined;
    vx.caps = .{ .kitty_graphics = true };

    var buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);

    deferFreeKittyImage(&vx, &w, 11);
    deferFreeKittyImage(&vx, &w, 22);
    try testing.expectEqual(@as(usize, 0), w.buffered().len);
    try testing.expectEqual(@as(usize, 2), deferred_kitty_free_count);

    flushDeferredKittyFrees(&vx, &w);
    try testing.expectEqual(@as(usize, 0), deferred_kitty_free_count);
    try testing.expectEqualStrings(
        "\x1b_Ga=d,d=I,i=11,q=2;\x1b\\\x1b_Ga=d,d=I,i=22,q=2;\x1b\\",
        w.buffered(),
    );
}

test "encodeRenderStateDiffToLayerAnsi emits, diffs, and clears layer Kitty placements" {
    const alloc = testing.allocator;
    var vt: core.VT = undefined;
    try vt.init(alloc, 40, 12);
    defer vt.deinit();

    // Feed a 2x2 RGBA Kitty image (id=7, placed at col=2, row=1, 6x3 cells).
    try vt.feed("\x1b[2;3H\x1b_Ga=T,f=32,s=2,v=2,i=7,c=6,r=3,m=0;/////////////////////w==\x1b\\");
    try vt.kitty_image_cache.put(7, .{ .host_id = 42, .generation = 1 });

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(alloc);
    var row_hashes: [32]u64 = @splat(0);
    var kitty_hash: u64 = 0;
    const blocks_cfg: core.config.Config.BlocksConfig = .{};

    const rs1 = try vt.getRenderState();
    const r1 = encodeRenderStateDiffToLayerAnsi(
        &out,
        &scratch,
        alloc,
        arena_state.allocator(),
        &row_hashes,
        &kitty_hash,
        true,
        true,
        rs1,
        40,
        12,
        &vt,
        null,
        null,
        false,
        false,
        &blocks_cfg,
        null,
    );
    try testing.expect(r1.changed);
    try testing.expect(r1.has_kitty);
    try testing.expect(kitty_hash != 0);
    try testing.expect(std.mem.indexOf(u8, out.items, "\x1b[2;3H\x1b_Ga=p,i=42,c=6,r=3,x=0,y=0,w=2,h=2,C=1,q=2;\x1b\\") != null);

    // Identical frame emits nothing.
    const r2 = encodeRenderStateDiffToLayerAnsi(
        &out,
        &scratch,
        alloc,
        arena_state.allocator(),
        &row_hashes,
        &kitty_hash,
        true,
        false,
        rs1,
        40,
        12,
        &vt,
        null,
        null,
        false,
        false,
        &blocks_cfg,
        null,
    );
    try testing.expect(!r2.changed);
    try testing.expect(r2.has_kitty);
    try testing.expectEqual(@as(usize, 0), out.items.len);

    // Deleting the placement emits layer-scoped d=a on delta update without cell changes.
    try vt.feed("\x1b_Ga=d,d=a;\x1b\\");
    const rs3 = try vt.getRenderState();
    const r3 = encodeRenderStateDiffToLayerAnsi(
        &out,
        &scratch,
        alloc,
        arena_state.allocator(),
        &row_hashes,
        &kitty_hash,
        true,
        false,
        rs3,
        40,
        12,
        &vt,
        null,
        null,
        false,
        false,
        &blocks_cfg,
        null,
    );
    try testing.expect(r3.changed);
    try testing.expect(!r3.has_kitty);
    try testing.expectEqual(@as(u64, 0), kitty_hash);
    try testing.expect(std.mem.indexOf(u8, out.items, "\x1b_Ga=d,d=a,q=2;\x1b\\") != null);
    try testing.expect(std.mem.indexOf(u8, out.items, "a=p") == null);
}

test "rewriteRemoteHyperlink rewrites file URIs and preserves nested knot URIs" {
    const alloc = testing.allocator;
    const ks: core.knot_session.KnotSession = .{
        .scheme = @constCast("knot"),
        .peer = @constCast("tron"),
        .did = @constCast("did:key:z6MkTron"),
        .home = @constCast("/home/bresilla"),
    };
    const r1 = rewriteRemoteHyperlink(alloc, "file://tron/home/bresilla/a.txt", &ks).?;
    defer alloc.free(r1);
    try testing.expectEqualStrings("knot://did%3Akey%3Az6MkTron/home/bresilla/a.txt", r1);
    var p1 = (try core.knot_session.parseKnotUri(alloc, r1)).?;
    defer p1.deinit(alloc);
    try testing.expectEqualStrings("did:key:z6MkTron", p1.did);
    try testing.expectEqualStrings("/home/bresilla/a.txt", p1.path);

    const r2 = rewriteRemoteHyperlink(alloc, "file:///tmp/b%20c.txt", &ks).?;
    defer alloc.free(r2);
    try testing.expectEqualStrings("knot://did%3Akey%3Az6MkTron/tmp/b%20c.txt", r2);

    try testing.expect(rewriteRemoteHyperlink(alloc, "knot://did:key:z6MkGate/etc/hosts", &ks) == null);
    try testing.expect(rewriteRemoteHyperlink(alloc, "https://example.com", &ks) == null);
    try testing.expect(rewriteRemoteHyperlink(alloc, "file:///tmp/x", null) == null);
}
