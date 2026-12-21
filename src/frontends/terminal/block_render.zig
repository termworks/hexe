const std = @import("std");
const vaxis = @import("vaxis");
const ghostty = @import("ghostty-vt");
const core = @import("core");
const Pane = @import("pane.zig").Pane;
const mouse_selection = @import("mouse_selection.zig");

const pagepkg = ghostty.page;
const RowBlockInfo = core.blocks.RowBlockInfo;
const RowKind = core.blocks.RowKind;
const StickyHeader = core.blocks.StickyHeader;
const CopyButtonKind = core.blocks.CopyButtonKind;

// ` 󰆍  󰆏 ` = 6 cells total (hover-revealed on the right of the header):
//  0:' ' 1:cmd_icon 2:' ' 3:' ' 4:out_icon 5:' '
pub const WIDGET_WIDTH: usize = 6;
const ICON_CMD = "\u{f018d}"; // nf-md-console
const ICON_OUT = "\u{f018f}"; // nf-md-content_copy
const ICON_OK = "✓";

pub const HitButton = struct {
    kind: CopyButtonKind,
    block_seq: u32,
    row_y: u16,
};

fn ansiCardBgForTint(tint: ResolvedCardTint) vaxis.Color {
    if (std.mem.eql(u8, tint.bg, "p1")) return .{ .rgb = .{ 44, 27, 33 } };
    if (std.mem.eql(u8, tint.bg, "p3")) return .{ .rgb = .{ 42, 36, 27 } };
    if (std.mem.eql(u8, tint.bg, "p4")) return .{ .rgb = .{ 27, 33, 46 } };
    if (std.mem.eql(u8, tint.bg, "p5")) return .{ .rgb = .{ 36, 29, 46 } };
    if (std.mem.eql(u8, tint.bg, "p6")) return .{ .rgb = .{ 25, 37, 42 } };
    if (tint.bg.len == 7 and tint.bg[0] == '#') {
        const r = std.fmt.parseInt(u8, tint.bg[1..3], 16) catch 29;
        const g = std.fmt.parseInt(u8, tint.bg[3..5], 16) catch 31;
        const b = std.fmt.parseInt(u8, tint.bg[5..7], 16) catch 39;
        return .{ .rgb = .{
            @intCast((@as(u16, r) * 2 + 24 * 8) / 10),
            @intCast((@as(u16, g) * 2 + 26 * 8) / 10),
            @intCast((@as(u16, b) * 2 + 32 * 8) / 10),
        } };
    }
    return .{ .rgb = .{ 29, 31, 39 } };
}

pub fn cardBgForInfo(
    info: RowBlockInfo,
    blocks: *const core.blocks.BlockTracker,
    blocks_cfg: *const core.config.Config.BlocksConfig,
) ?vaxis.Color {
    if (info.kind != .ok and info.kind != .failed and info.kind != .running) return null;
    const rec = blocks.findBySeq(info.block_seq);
    const tint = resolveBlockCardTint(rec, info.kind, blocks_cfg);
    return ansiCardBgForTint(tint);
}

fn liftRgb(c: vaxis.Color, delta: u8) vaxis.Color {
    return switch (c) {
        .rgb => |rgb| .{ .rgb = .{
            rgb[0] +| delta,
            rgb[1] +| delta,
            rgb[2] +| delta,
        } },
        else => c,
    };
}

pub fn bgForRow(
    info: RowBlockInfo,
    blocks: *const core.blocks.BlockTracker,
    blocks_cfg: *const core.config.Config.BlocksConfig,
    glass_blocks: bool,
) ?vaxis.Color {
    if (glass_blocks) return null;
    if (info.is_top_border or info.is_bottom_border) return null;
    const base = cardBgForInfo(info, blocks, blocks_cfg) orelse return null;
    if (info.is_start and info.has_output and !info.has_divider_row) return liftRgb(base, 7);
    return base;
}

fn borderColor(kind: RowKind) ?vaxis.Color {
    return switch (kind) {
        .ok => .{ .index = 238 },
        .failed => .{ .rgb = .{ 148, 68, 86 } },
        .running => .{ .rgb = .{ 160, 142, 98 } },
        .none, .active_prompt => null,
    };
}

fn borderColorForInfo(info: RowBlockInfo) ?vaxis.Color {
    if (info.kind == .active_prompt and info.prompt_framed) {
        return .{ .index = 1 };
    }
    return borderColor(info.kind);
}

fn fadedIconStyle(kind: RowKind, hovered: bool, copied: bool, bg: vaxis.Color) vaxis.Style {
    if (copied) {
        return .{
            .fg = .{ .index = 1 },
            .bg = bg,
            .bold = true,
        };
    }
    if (hovered) {
        return .{
            .fg = if (kind == .failed) .{ .rgb = .{ 243, 139, 168 } } else .{ .index = 1 },
            .bg = bg,
            .bold = true,
        };
    }
    return .{
        .fg = .{ .index = 248 },
        .bg = bg,
    };
}

/// Last non-blank column + 1 on a Ghostty row.
pub fn usedRowCols(raw_cells: []const pagepkg.Cell, cols: usize) usize {
    const limit = @min(cols, raw_cells.len);
    var end: usize = 0;
    for (0..limit) |i| {
        const cp = raw_cells[i].codepoint();
        if (cp != 0 and cp != ' ') end = i + 1;
    }
    return end;
}

fn isRuleFillCp(cp: u21) bool {
    return cp == 0 or cp == ' ' or cp == '-' or cp == 0x2500 or core.stretch.fillId(cp) != null;
}

/// Find the column where the solid top rule + `[ 󰆍 | 󰆏 ]──` group may start without clipping the command.
fn rightHeaderFillStart(raw_cells: []const pagepkg.Cell, cols: usize, widgets_w: usize) ?usize {
    const limit = @min(cols, raw_cells.len);
    if (cols <= widgets_w + 3) return null;

    // Stretch-fill transcript rows (e.g. `---[ cmd ]<stretch>[ clock ]---`): start rule right after `]`.
    for (0..limit) |i| {
        if (core.stretch.fillId(raw_cells[i].codepoint()) != null) {
            if (i + 1 + widgets_w <= cols) return i;
            return null;
        }
    }

    const used = usedRowCols(raw_cells, cols);
    if (used + widgets_w + 2 <= cols) {
        return if (used > 0) used + 1 else 0;
    }

    // Look for a >= 4-cell gap of spaces or horizontal rules (stale right prompt or transcript rule).
    var run_start: usize = 0;
    var run_len: usize = 0;
    var best_start: usize = 0;
    var best_len: usize = 0;
    for (0..limit) |i| {
        if (isRuleFillCp(raw_cells[i].codepoint())) {
            if (run_len == 0) run_start = i;
            run_len += 1;
            if (run_len > best_len) {
                best_len = run_len;
                best_start = run_start;
            }
        } else {
            run_len = 0;
        }
    }
    if (best_len >= 4 and best_start + 1 + widgets_w <= cols) {
        return best_start;
    }
    return null;
}

fn displayCols(s: []const u8) usize {
    var cols: usize = 0;
    var it = std.unicode.Utf8Iterator{ .bytes = s, .i = 0 };
    while (it.nextCodepoint()) |_| cols += 1;
    return cols;
}

pub const HeaderLayout = struct {
    fill_from: usize,
    group_x: usize,
    target_end: usize,
};

pub fn computeHeaderLayout(
    raw_cells: []const pagepkg.Cell,
    cols: usize,
    yi: usize,
    is_scrolled: bool,
    info: RowBlockInfo,
) ?HeaderLayout {
    if (!info.is_start) return null;
    if (info.kind != .ok and info.kind != .failed and info.kind != .running) return null;
    const right_margin: usize = if (yi == 0 and is_scrolled and cols > WIDGET_WIDTH + 6) 2 else 0;
    const target_end = cols -| right_margin;
    if (target_end <= WIDGET_WIDTH + 2) return null;
    const fill_from = rightHeaderFillStart(raw_cells, cols, WIDGET_WIDTH + right_margin) orelse return null;
    const group_x = target_end -| WIDGET_WIDTH;
    if (group_x < fill_from) return null;
    return .{
        .fill_from = fill_from,
        .group_x = group_x,
        .target_end = target_end,
    };
}

pub fn computeStickyLayout(cols: usize, is_scrolled: bool) ?struct {
    group_x: usize,
    target_end: usize,
} {
    if (cols < 16) return null;
    const right_margin: usize = if (is_scrolled and cols > WIDGET_WIDTH + 8) 2 else 0;
    const target_end = cols -| right_margin;
    if (target_end <= WIDGET_WIDTH + 4) return null;
    return .{
        .group_x = target_end -| WIDGET_WIDTH,
        .target_end = target_end,
    };
}

fn writeCellGlyph(win: vaxis.Window, x: usize, y: u16, glyph: []const u8, style: vaxis.Style) void {
    if (x >= win.width) return;
    win.writeCell(@intCast(x), y, .{
        .char = .{ .grapheme = glyph, .width = 1 },
        .style = style,
    });
}

fn writeUtf8Vaxis(win: vaxis.Window, x0: usize, y: u16, max_cols: usize, s: []const u8, style: vaxis.Style, arena: std.mem.Allocator) void {
    var x = x0;
    var it = std.unicode.Utf8Iterator{ .bytes = s, .i = 0 };
    while (it.nextCodepointSlice()) |slice| {
        if (x >= max_cols or x >= win.width) break;
        const dup = arena.dupe(u8, slice) catch break;
        win.writeCell(@intCast(x), y, .{
            .char = .{ .grapheme = dup, .width = 1 },
            .style = style,
        });
        x += 1;
    }
}

fn fillRuleVaxis(win: vaxis.Window, x0: usize, x1: usize, y: u16, fg: vaxis.Color) void {
    const end = @min(x1, win.width);
    if (x0 >= end) return;
    const st: vaxis.Style = .{ .fg = fg, .bg = .default };
    for (x0..end) |x| {
        win.writeCell(@intCast(x), y, .{
            .char = .{ .grapheme = "─", .width = 1 },
            .style = st,
        });
    }
}

fn fillHalfCapVaxis(win: vaxis.Window, cols: usize, y: u16, glyph: []const u8, fg: vaxis.Color) void {
    const end = @min(cols, win.width);
    const st: vaxis.Style = .{ .fg = fg, .bg = .default };
    for (0..end) |x| {
        win.writeCell(@intCast(x), y, .{
            .char = .{ .grapheme = glyph, .width = 1 },
            .style = st,
        });
    }
}

/// Clear leading/trailing transcript hyphens (`---[ cmd ]---`) to clean spaces on the header bg.
fn normalizeTranscriptRuleVaxis(
    win: vaxis.Window,
    y: u16,
    raw_cells: []const pagepkg.Cell,
    fill_from: usize,
    bfg: vaxis.Color,
    row_bg: vaxis.Color,
) void {
    const limit = @min(@min(fill_from, raw_cells.len), win.width);
    const st: vaxis.Style = .{ .fg = bfg, .bg = row_bg };
    const blank: vaxis.Style = .{ .bg = row_bg };

    var i: usize = 0;
    while (i < limit and (raw_cells[i].codepoint() == '-' or raw_cells[i].codepoint() == 0x2500)) : (i += 1) {
        writeCellGlyph(win, i, y, " ", blank);
    }
    if (i > 0 and i < limit and raw_cells[i].codepoint() == '[') {
        writeCellGlyph(win, i, y, "[", st);
        var k: usize = limit;
        while (k > i + 1) {
            k -= 1;
            const cp = raw_cells[k].codepoint();
            if (cp == '-' or cp == 0x2500) {
                writeCellGlyph(win, k, y, " ", blank);
            } else if (cp == ']') {
                writeCellGlyph(win, k, y, "]", st);
                break;
            } else {
                break;
            }
        }
    }
}

fn fillBlankVaxis(win: vaxis.Window, x0: usize, x1: usize, y: u16, bg: vaxis.Color) void {
    const end = @min(x1, win.width);
    if (x0 >= end) return;
    const blank: vaxis.Style = .{ .bg = bg };
    for (x0..end) |x| {
        win.writeCell(@intCast(x), y, .{
            .char = .{ .grapheme = " ", .width = 1 },
            .style = blank,
        });
    }
}

fn drawCopyGroupVaxis(
    win: vaxis.Window,
    y: u16,
    group_x: usize,
    kind: RowKind,
    block_seq: u32,
    blocks: *const core.blocks.BlockTracker,
    now_ms: i64,
    row_bg: vaxis.Color,
) void {
    const blank: vaxis.Style = .{ .bg = row_bg };
    const show = blocks.isBlockHovered(block_seq) or blocks.isAnyCopiedActive(block_seq, now_ms);
    if (!show) {
        fillBlankVaxis(win, group_x, group_x + WIDGET_WIDTH, y, row_bg);
        return;
    }

    const cmd_hov = blocks.isHovered(block_seq, .cmd);
    const cmd_cop = blocks.isCopiedActive(block_seq, .cmd, now_ms);
    const out_hov = blocks.isHovered(block_seq, .out);
    const out_cop = blocks.isCopiedActive(block_seq, .out, now_ms);

    writeCellGlyph(win, group_x + 0, y, " ", blank);
    writeCellGlyph(win, group_x + 1, y, if (cmd_cop) ICON_OK else ICON_CMD, fadedIconStyle(kind, cmd_hov, cmd_cop, row_bg));
    writeCellGlyph(win, group_x + 2, y, " ", blank);
    writeCellGlyph(win, group_x + 3, y, " ", blank);
    writeCellGlyph(win, group_x + 4, y, if (out_cop) ICON_OK else ICON_OUT, fadedIconStyle(kind, out_hov, out_cop, row_bg));
    writeCellGlyph(win, group_x + 5, y, " ", blank);
}

/// Draw half-block card caps, clean header (hover-only right icons), and header divider (vaxis).
pub fn drawBlockRowVaxis(
    win: vaxis.Window,
    y: u16,
    cols: usize,
    is_scrolled: bool,
    glass_blocks: bool,
    has_side_pad: bool,
    raw_cells: []const pagepkg.Cell,
    info: RowBlockInfo,
    blocks: *const core.blocks.BlockTracker,
    blocks_cfg: *const core.config.Config.BlocksConfig,
    now_ms: i64,
    _: std.mem.Allocator,
) void {
    const bfg = borderColorForInfo(info) orelse return;

    if (info.is_top_border or info.is_bottom_border) {
        if (!glass_blocks) {
            if (info.kind == .active_prompt) {
                fillRuleVaxis(win, 0, cols, y, bfg);
            } else if (cardBgForInfo(info, blocks, blocks_cfg)) |cbg| {
                const cap_fg = if (info.is_top_border and info.has_output and !info.has_divider_row) liftRgb(cbg, 7) else cbg;
                fillHalfCapVaxis(win, cols, y, if (info.is_top_border) "▄" else "▀", cap_fg);
            }
        }
        return;
    }

    if (info.is_header_divider) {
        const end = @min(cols, win.width);
        const d0: usize = if (has_side_pad) 0 else 1;
        const d1: usize = if (has_side_pad) end else end -| 1;
        if (glass_blocks) {
            const div_st: vaxis.Style = .{ .fg = .{ .index = 238 }, .bg = .default };
            const blank_st: vaxis.Style = .{ .bg = .default };
            if (!has_side_pad and end > 0) writeCellGlyph(win, 0, y, " ", blank_st);
            if (d1 > d0) {
                for (d0..d1) |x| writeCellGlyph(win, x, y, "─", div_st);
            }
            if (!has_side_pad and end > 1) writeCellGlyph(win, end - 1, y, " ", blank_st);
        } else if (cardBgForInfo(info, blocks, blocks_cfg)) |cbg| {
            const div_st: vaxis.Style = .{ .fg = liftRgb(cbg, 28), .bg = cbg };
            const blank_st: vaxis.Style = .{ .bg = cbg };
            if (!has_side_pad and end > 0) writeCellGlyph(win, 0, y, " ", blank_st);
            if (d1 > d0) {
                for (d0..d1) |x| writeCellGlyph(win, x, y, "─", div_st);
            }
            if (!has_side_pad and end > 1) writeCellGlyph(win, end - 1, y, " ", blank_st);
        }
        return;
    }

    if (info.is_start) {
        const row_bg: vaxis.Color = if (glass_blocks)
            .default
        else blk: {
            const base = cardBgForInfo(info, blocks, blocks_cfg) orelse break :blk .default;
            break :blk if (info.has_output and !info.has_divider_row) liftRgb(base, 7) else base;
        };

        if (computeHeaderLayout(raw_cells, cols, y, is_scrolled, info)) |lay| {
            normalizeTranscriptRuleVaxis(win, y, raw_cells, lay.fill_from, bfg, row_bg);
            fillBlankVaxis(win, lay.fill_from, lay.group_x, y, row_bg);
            drawCopyGroupVaxis(win, y, lay.group_x, info.kind, info.block_seq, blocks, now_ms, row_bg);
            if (lay.target_end < cols) {
                fillBlankVaxis(win, lay.target_end, cols, y, row_bg);
            }
        } else {
            normalizeTranscriptRuleVaxis(win, y, raw_cells, cols, bfg, row_bg);
        }
    }
}

fn cellOccluded(x: u16, y: u16, occluders: anytype) bool {
    for (occluders) |occ| {
        if (x >= occ.x and x < occ.x +| occ.w and y >= occ.y and y < occ.y +| occ.h) return true;
    }
    return false;
}

fn writeRootCell(root: vaxis.Window, x: u16, y: u16, glyph: []const u8, fg: vaxis.Color, occluders: anytype) void {
    if (x >= root.width or y >= root.height) return;
    if (cellOccluded(x, y, occluders)) return;
    root.writeCell(x, y, .{
        .char = .{ .grapheme = glyph, .width = 1 },
        .style = .{ .fg = fg, .bg = .default },
    });
}

fn writeRootStyledCell(root: vaxis.Window, x: u16, y: u16, glyph: []const u8, style: vaxis.Style, occluders: anytype) void {
    if (x >= root.width or y >= root.height) return;
    if (cellOccluded(x, y, occluders)) return;
    root.writeCell(x, y, .{
        .char = .{ .grapheme = glyph, .width = 1 },
        .style = style,
    });
}

fn fillMarginCells(
    root: vaxis.Window,
    pane_x: u16,
    pane_w: u16,
    sy: u16,
    left_margin: u16,
    right_margin: u16,
    glyph: []const u8,
    style: vaxis.Style,
    occluders: anytype,
) void {
    const lm = @min(left_margin, pane_x);
    var li: u16 = 0;
    while (li < lm) : (li += 1) {
        writeRootStyledCell(root, pane_x - lm + li, sy, glyph, style, occluders);
    }
    const rx = pane_x +| pane_w;
    var ri: u16 = 0;
    while (ri < right_margin and rx +| ri < root.width) : (ri += 1) {
        writeRootStyledCell(root, rx + ri, sy, glyph, style, occluders);
    }
}

/// Extend ANSI block cards (padding + half-block caps) and framed prompt walls into exterior margin gutters.
pub fn drawBlockFrameVaxis(
    root: vaxis.Window,
    pane_x: u16,
    pane_y: u16,
    pane_w: u16,
    left_margin: u16,
    right_margin: u16,
    vblocks: core.blocks.ViewportBlocks,
    blocks: *const core.blocks.BlockTracker,
    blocks_cfg: *const core.config.Config.BlocksConfig,
    occluders: anytype,
) void {
    if (!vblocks.enabled) return;
    if (left_margin == 0 and right_margin == 0) return;

    for (0..vblocks.row_count) |yi| {
        const sy = pane_y +| @as(u16, @intCast(yi));
        if (sy >= root.height) break;

        if (yi == 0) {
            if (vblocks.sticky) |sticky| {
                const sinfo: RowBlockInfo = .{ .kind = sticky.kind, .block_seq = sticky.block_seq };
                if (cardBgForInfo(sinfo, blocks, blocks_cfg)) |base| {
                    fillMarginCells(root, pane_x, pane_w, sy, left_margin, right_margin, " ", .{ .bg = liftRgb(base, 7) }, occluders);
                }
                continue;
            }
        }

        const info: RowBlockInfo = vblocks.rows[yi];
        if (info.kind == .ok or info.kind == .failed or info.kind == .running) {
            if (info.is_top_border or info.is_bottom_border) {
                if (cardBgForInfo(info, blocks, blocks_cfg)) |cbg| {
                    const cap_fg = if (info.is_top_border and info.has_output and !info.has_divider_row) liftRgb(cbg, 7) else cbg;
                    fillMarginCells(root, pane_x, pane_w, sy, left_margin, right_margin, if (info.is_top_border) "▄" else "▀", .{ .fg = cap_fg, .bg = .default }, occluders);
                }
            } else if (bgForRow(info, blocks, blocks_cfg, false)) |row_bg| {
                fillMarginCells(root, pane_x, pane_w, sy, left_margin, right_margin, " ", .{ .bg = row_bg }, occluders);
            }
            continue;
        }

        if (!(info.kind == .active_prompt and info.prompt_framed)) continue;

        const fg = borderColorForInfo(info) orelse continue;
        const is_top = info.is_top_border or (info.is_start and !info.has_top_row);
        const is_bottom = info.is_bottom_border or (info.is_end and !info.has_bottom_row and !is_top);

        const left_glyph: []const u8 = if (is_top)
            "╭"
        else if (is_bottom)
            "╰"
        else
            "│";
        const right_glyph: []const u8 = if (is_top)
            "╮"
        else if (is_bottom)
            "╯"
        else
            "│";
        const horiz_link = is_top or info.is_bottom_border;

        if (left_margin >= 2 and pane_x >= 2) {
            writeRootCell(root, pane_x - 2, sy, left_glyph, fg, occluders);
            if (horiz_link) {
                writeRootCell(root, pane_x - 1, sy, "─", fg, occluders);
            }
        } else if (left_margin >= 1 and pane_x >= 1) {
            writeRootCell(root, pane_x - 1, sy, left_glyph, fg, occluders);
        }

        const rx = pane_x +| pane_w;
        if (right_margin >= 2 and rx + 1 < root.width) {
            if (horiz_link) {
                writeRootCell(root, rx, sy, "─", fg, occluders);
            }
            writeRootCell(root, rx + 1, sy, right_glyph, fg, occluders);
        } else if (right_margin >= 1 and rx < root.width) {
            writeRootCell(root, rx, sy, right_glyph, fg, occluders);
        }
    }
}

/// Draw a clean 1-row sticky block header on row 0 when scrolled mid-block (vaxis).
pub fn drawStickyHeaderVaxis(
    win: vaxis.Window,
    cols: usize,
    is_scrolled: bool,
    sticky: StickyHeader,
    blocks: *const core.blocks.BlockTracker,
    blocks_cfg: *const core.config.Config.BlocksConfig,
    now_ms: i64,
    arena: std.mem.Allocator,
) void {
    const bfg = borderColor(sticky.kind) orelse return;
    const lay = computeStickyLayout(cols, is_scrolled) orelse return;
    if (win.height == 0) return;

    const sinfo: RowBlockInfo = .{ .kind = sticky.kind, .block_seq = sticky.block_seq };
    const row_bg = if (cardBgForInfo(sinfo, blocks, blocks_cfg)) |base| liftRgb(base, 7) else vaxis.Color.default;
    fillBlankVaxis(win, 0, cols, 0, row_bg);

    const bstyle: vaxis.Style = .{ .fg = bfg, .bg = row_bg };
    const cmd_style: vaxis.Style = .{ .fg = .{ .index = 15 }, .bg = row_bg, .bold = true };

    writeCellGlyph(win, 1, 0, "▴", bstyle);
    const cmd_limit = if (lay.group_x > 4) lay.group_x - 1 else lay.group_x;
    const cmd = sticky.cmd();
    if (cmd.len > 0 and cmd_limit > 3) {
        writeUtf8Vaxis(win, 3, 0, cmd_limit, cmd, cmd_style, arena);
    }
    drawCopyGroupVaxis(win, 0, lay.group_x, sticky.kind, sticky.block_seq, blocks, now_ms, row_bg);
}

fn appendAnsiColor(out: *std.ArrayList(u8), alloc: std.mem.Allocator, color: vaxis.Color, is_bg: bool) void {
    var buf: [32]u8 = undefined;
    const code: u8 = if (is_bg) 48 else 38;
    const s = switch (color) {
        .rgb => |rgb| std.fmt.bufPrint(&buf, ";{d};2;{d};{d};{d}", .{ code, rgb[0], rgb[1], rgb[2] }) catch return,
        .index => |idx| std.fmt.bufPrint(&buf, ";{d};5;{d}", .{ code, idx }) catch return,
        .default => return,
    };
    out.appendSlice(alloc, s) catch {};
}

fn appendAnsiStyledText(out: *std.ArrayList(u8), alloc: std.mem.Allocator, yi: usize, x: usize, st: vaxis.Style, text: []const u8) void {
    var pos: [32]u8 = undefined;
    const p = std.fmt.bufPrint(&pos, "\x1b[{d};{d}H\x1b[0", .{ yi + 1, x + 1 }) catch return;
    out.appendSlice(alloc, p) catch return;
    if (st.bold) out.appendSlice(alloc, ";1") catch return;
    appendAnsiColor(out, alloc, st.fg, false);
    appendAnsiColor(out, alloc, st.bg, true);
    out.append(alloc, 'm') catch return;
    out.appendSlice(alloc, text) catch return;
    out.appendSlice(alloc, "\x1b[0m") catch {};
}

fn appendAnsiRule(out: *std.ArrayList(u8), alloc: std.mem.Allocator, yi: usize, x0: usize, x1: usize, fg: vaxis.Color) void {
    if (x0 >= x1) return;
    var pos: [32]u8 = undefined;
    const p = std.fmt.bufPrint(&pos, "\x1b[{d};{d}H\x1b[0", .{ yi + 1, x0 + 1 }) catch return;
    out.appendSlice(alloc, p) catch return;
    appendAnsiColor(out, alloc, fg, false);
    out.append(alloc, 'm') catch return;
    for (x0..x1) |_| out.appendSlice(alloc, "─") catch return;
    out.appendSlice(alloc, "\x1b[0m") catch {};
}

fn appendCopyGroupAnsi(
    out: *std.ArrayList(u8),
    alloc: std.mem.Allocator,
    yi: usize,
    group_x: usize,
    kind: RowKind,
    block_seq: u32,
    blocks: *const core.blocks.BlockTracker,
    now_ms: i64,
    _: bool,
) void {
    const show = blocks.isBlockHovered(block_seq) or blocks.isAnyCopiedActive(block_seq, now_ms);
    if (!show) {
        appendAnsiBlanks(out, alloc, yi, group_x, group_x + WIDGET_WIDTH);
        return;
    }

    const cmd_hov = blocks.isHovered(block_seq, .cmd);
    const cmd_cop = blocks.isCopiedActive(block_seq, .cmd, now_ms);
    const out_hov = blocks.isHovered(block_seq, .out);
    const out_cop = blocks.isCopiedActive(block_seq, .out, now_ms);

    appendAnsiBlanks(out, alloc, yi, group_x, group_x + 1);
    appendAnsiStyledText(out, alloc, yi, group_x + 1, fadedIconStyle(kind, cmd_hov, cmd_cop, .default), if (cmd_cop) ICON_OK else ICON_CMD);
    appendAnsiBlanks(out, alloc, yi, group_x + 2, group_x + 4);
    appendAnsiStyledText(out, alloc, yi, group_x + 4, fadedIconStyle(kind, out_hov, out_cop, .default), if (out_cop) ICON_OK else ICON_OUT);
    appendAnsiBlanks(out, alloc, yi, group_x + 5, group_x + 6);
}

fn appendAnsiBlanks(out: *std.ArrayList(u8), alloc: std.mem.Allocator, yi: usize, x0: usize, x1: usize) void {
    if (x0 >= x1) return;
    var pos: [32]u8 = undefined;
    const p = std.fmt.bufPrint(&pos, "\x1b[{d};{d}H\x1b[0m", .{ yi + 1, x0 + 1 }) catch return;
    out.appendSlice(alloc, p) catch return;
    for (x0..x1) |_| out.append(alloc, ' ') catch return;
}

/// Append box header rule + faded `[ 󰆍 | 󰆏 ]` buttons or bottom border in ANSI (glass float overlays).
pub fn appendBlockRowAnsi(
    out: *std.ArrayList(u8),
    alloc: std.mem.Allocator,
    yi: usize,
    cols: usize,
    is_scrolled: bool,
    glass_blocks: bool,
    raw_cells: []const pagepkg.Cell,
    info: RowBlockInfo,
    blocks: *const core.blocks.BlockTracker,
    now_ms: i64,
) void {
    const bfg = borderColorForInfo(info) orelse return;

    if (info.is_top_border) {
        if (!glass_blocks) {
            if (cols >= 2) {
                appendAnsiStyledText(out, alloc, yi, 0, .{ .fg = bfg }, "╭");
                appendAnsiRule(out, alloc, yi, 1, cols - 1, bfg);
                appendAnsiStyledText(out, alloc, yi, cols - 1, .{ .fg = bfg }, "╮");
            } else {
                appendAnsiRule(out, alloc, yi, 0, cols, bfg);
            }
        }
        return;
    }

    if (info.is_bottom_border) {
        if (!glass_blocks) {
            if (cols >= 2) {
                appendAnsiStyledText(out, alloc, yi, 0, .{ .fg = bfg }, "╰");
                appendAnsiRule(out, alloc, yi, 1, cols - 1, bfg);
                appendAnsiStyledText(out, alloc, yi, cols - 1, .{ .fg = bfg }, "╯");
            } else {
                appendAnsiRule(out, alloc, yi, 0, cols, bfg);
            }
        }
        return;
    }

    if (info.is_start) {
        if (computeHeaderLayout(raw_cells, cols, yi, is_scrolled, info)) |lay| {
            const limit = @min(lay.fill_from, raw_cells.len);
            var i: usize = 0;
            while (i < limit and (raw_cells[i].codepoint() == '-' or raw_cells[i].codepoint() == 0x2500)) : (i += 1) {}
            if (i > 0) {
                if (glass_blocks) {
                    appendAnsiBlanks(out, alloc, yi, 0, i);
                } else {
                    appendAnsiRule(out, alloc, yi, 0, i, bfg);
                }
                if (i < limit and raw_cells[i].codepoint() == '[') {
                    appendAnsiStyledText(out, alloc, yi, i, .{ .fg = bfg }, "[");
                }
                var k: usize = limit;
                while (k > i + 1) {
                    k -= 1;
                    const cp = raw_cells[k].codepoint();
                    if (cp == '-' or cp == 0x2500) {
                        if (glass_blocks) appendAnsiBlanks(out, alloc, yi, k, k + 1) else appendAnsiRule(out, alloc, yi, k, k + 1, bfg);
                    } else if (cp == ']') {
                        appendAnsiStyledText(out, alloc, yi, k, .{ .fg = bfg }, "]");
                        break;
                    } else {
                        break;
                    }
                }
            }
            if (glass_blocks) {
                appendAnsiBlanks(out, alloc, yi, lay.fill_from, lay.group_x);
            } else {
                appendAnsiRule(out, alloc, yi, lay.fill_from, lay.group_x, bfg);
            }
            appendCopyGroupAnsi(out, alloc, yi, lay.group_x, info.kind, info.block_seq, blocks, now_ms, glass_blocks);
            if (lay.target_end < cols and glass_blocks) {
                appendAnsiBlanks(out, alloc, yi, lay.target_end, cols);
            }
        } else {
            const limit = @min(cols, raw_cells.len);
            var i: usize = 0;
            while (i < limit and (raw_cells[i].codepoint() == '-' or raw_cells[i].codepoint() == 0x2500)) : (i += 1) {}
            if (i > 0) {
                if (glass_blocks) {
                    appendAnsiBlanks(out, alloc, yi, 0, i);
                } else {
                    appendAnsiRule(out, alloc, yi, 0, i, bfg);
                }
                if (i < limit and raw_cells[i].codepoint() == '[') {
                    appendAnsiStyledText(out, alloc, yi, i, .{ .fg = bfg }, "[");
                }
            }
        }
    }
}

/// Append a bordered 1-row sticky block header on row 0 in ANSI for glass float overlays.
pub fn appendStickyHeaderAnsi(
    out: *std.ArrayList(u8),
    alloc: std.mem.Allocator,
    cols: usize,
    is_scrolled: bool,
    sticky: StickyHeader,
    blocks: *const core.blocks.BlockTracker,
    now_ms: i64,
) void {
    const bfg = borderColor(sticky.kind) orelse return;
    const lay = computeStickyLayout(cols, is_scrolled) orelse return;

    out.appendSlice(alloc, "\x1b[1;1H\x1b[0m\x1b[2K") catch return;
    appendAnsiRule(out, alloc, 0, 0, 3, bfg);
    appendAnsiStyledText(out, alloc, 0, 3, .{ .fg = bfg }, "[ ▴ ");

    const cmd = sticky.cmd();
    const cmd_limit = if (lay.group_x > 9) lay.group_x - 2 else lay.group_x;
    const max_cmd = cmd_limit -| 7;
    const shown = cmd[0..@min(cmd.len, max_cmd)];
    if (shown.len > 0) {
        appendAnsiStyledText(out, alloc, 0, 7, .{ .fg = .{ .index = 15 }, .bold = true }, shown);
    }
    var after_cmd = 7 + displayCols(shown);
    if (after_cmd + 2 <= lay.group_x) {
        appendAnsiStyledText(out, alloc, 0, after_cmd, .{ .fg = bfg }, " ]");
        after_cmd += 2;
    }
    if (after_cmd < lay.group_x) {
        appendAnsiRule(out, alloc, 0, after_cmd, lay.group_x, bfg);
    }
    appendCopyGroupAnsi(out, alloc, 0, lay.group_x, sticky.kind, sticky.block_seq, blocks, now_ms, false);
}

pub const ResolvedCardTint = struct {
    bg: []const u8,
    panel_a: u8,
};

const CmdTokens = struct {
    raw_first: []const u8 = "",
    exec: []const u8 = "",
    second: []const u8 = "",
};

fn baseExecName(tok: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, tok, "\"'");
    if (std.mem.lastIndexOfScalar(u8, trimmed, '/')) |slash| {
        if (slash + 1 < trimmed.len) return trimmed[slash + 1 ..];
    }
    return trimmed;
}

fn isEnvAssignment(tok: []const u8) bool {
    const eq = std.mem.indexOfScalar(u8, tok, '=') orelse return false;
    if (eq == 0) return false;
    for (tok[0..eq]) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    }
    return true;
}

fn isTransparentWrapper(name: []const u8) bool {
    const wrappers = [_][]const u8{
        "env", "time", "command", "builtin", "exec", "nohup", "nice", "ionice", "timeout", "watch",
    };
    for (wrappers) |w| {
        if (std.mem.eql(u8, name, w)) return true;
    }
    return false;
}

fn isPrivilegedCmd(name: []const u8) bool {
    const list = [_][]const u8{ "sudo", "doas", "pkexec", "su" };
    for (list) |w| {
        if (std.mem.eql(u8, name, w)) return true;
    }
    return false;
}

fn parseCmdTokens(cmd_raw: []const u8) CmdTokens {
    var out: CmdTokens = .{};
    const trimmed = std.mem.trim(u8, cmd_raw, " \t\r\n");
    if (trimmed.len == 0) return out;
    var it = std.mem.tokenizeAny(u8, trimmed, " \t");
    while (it.next()) |tok| {
        if (isEnvAssignment(tok)) continue;
        const base = baseExecName(tok);
        if (out.raw_first.len == 0) out.raw_first = base;
        if (isTransparentWrapper(base)) {
            if (std.mem.eql(u8, base, "timeout")) _ = it.next();
            continue;
        }
        if (std.mem.startsWith(u8, tok, "-")) continue;
        out.exec = base;
        while (it.next()) |arg| {
            if (std.mem.startsWith(u8, arg, "-")) continue;
            out.second = baseExecName(arg);
            break;
        }
        break;
    }
    return out;
}

fn tokenInList(name: []const u8, list: []const []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, name, item)) return true;
    }
    return false;
}

fn matchRuleCommand(rule_cmd: []const u8, cmd_trimmed: []const u8, toks: CmdTokens) bool {
    var it = std.mem.splitScalar(u8, rule_cmd, ',');
    while (it.next()) |entry_raw| {
        const entry = std.mem.trim(u8, entry_raw, " \t");
        if (entry.len == 0) continue;
        if (std.mem.indexOfScalar(u8, entry, ' ') != null) {
            if (std.mem.startsWith(u8, cmd_trimmed, entry) and
                (cmd_trimmed.len == entry.len or cmd_trimmed[entry.len] == ' ' or cmd_trimmed[entry.len] == '\t'))
            {
                return true;
            }
        } else if (std.mem.eql(u8, toks.exec, entry) or std.mem.eql(u8, toks.raw_first, entry)) {
            return true;
        }
    }
    return false;
}

/// Resolve the OSC 44xxx glass card background token and alpha for one command block.
pub fn resolveBlockCardTint(
    rec: ?*const core.blocks.BlockRecord,
    kind: RowKind,
    cfg: *const core.config.Config.BlocksConfig,
) ResolvedCardTint {
    const cmd_str = if (rec) |r| std.mem.trim(u8, r.cmd(), " \t\r\n") else "";
    const exit_opt: ?i32 = if (rec) |r| r.exit_code else null;
    const toks = parseCmdTokens(cmd_str);

    for (cfg.rules) |*rule| {
        const rcmd = rule.command.slice();
        const rpfx = rule.prefix.slice();
        const rcnt = rule.contains.slice();
        if (rcmd.len == 0 and rpfx.len == 0 and rcnt.len == 0 and rule.exit_code == null) continue;
        if (rcmd.len > 0 and !matchRuleCommand(rcmd, cmd_str, toks)) continue;
        if (rpfx.len > 0 and !std.mem.startsWith(u8, cmd_str, rpfx)) continue;
        if (rcnt.len > 0 and std.mem.indexOf(u8, cmd_str, rcnt) == null) continue;
        if (rule.exit_code) |want_exit| {
            if (exit_opt == null or exit_opt.? != want_exit) continue;
        }
        return .{ .bg = rule.bg.slice(), .panel_a = rule.alpha };
    }

    if (kind == .running) {
        return .{ .bg = cfg.running.bg.slice(), .panel_a = cfg.running.alpha };
    }

    if (kind == .failed or (exit_opt != null and exit_opt.? != 0)) {
        if (exit_opt) |code| {
            if (code == 130 or code == 143) {
                return .{ .bg = cfg.cancelled.bg.slice(), .panel_a = cfg.cancelled.alpha };
            }
            if (code == 126 or code == 127) {
                return .{ .bg = cfg.not_found.bg.slice(), .panel_a = cfg.not_found.alpha };
            }
        }
        return .{ .bg = cfg.failed.bg.slice(), .panel_a = cfg.failed.alpha };
    }

    if (cfg.defaults and toks.exec.len > 0) {
        if (isPrivilegedCmd(toks.raw_first) or tokenInList(toks.exec, &.{
            "rm", "rmdir", "shred", "dd", "mkfs", "fdisk", "parted",
            "chmod", "chown", "kill", "killall", "pkill", "reboot", "shutdown", "systemctl",
        })) {
            return .{ .bg = "p3", .panel_a = 9 };
        }
        if (tokenInList(toks.exec, &.{
            "git", "gh", "glab", "jj", "hg", "tig", "lazygit", "git-cliff", "git-rel",
        })) {
            return .{ .bg = "p5", .panel_a = 8 };
        }
        if ((std.mem.eql(u8, toks.exec, "oslo") and std.mem.eql(u8, toks.second, "make")) or
            tokenInList(toks.exec, &.{
                "cargo", "rustc", "zig", "nix", "nixos-rebuild", "make", "cmake", "ninja",
                "meson", "xmake", "fol", "go", "npm", "pnpm", "yarn", "bun", "deno",
                "uv", "pip", "pytest", "python", "python3", "gradle", "mvn", "bazel", "just",
            }))
        {
            return .{ .bg = "p4", .panel_a = 8 };
        }
        if (tokenInList(toks.exec, &.{
            "ssh", "scp", "sftp", "rsync", "mosh", "docker", "podman", "kubectl", "k9s",
            "helm", "terraform", "tofu", "ansible", "vagrant", "curl", "wget", "http",
            "ping", "dig", "nmap", "tailscale", "wg",
        })) {
            return .{ .bg = "p6", .panel_a = 8 };
        }
    }

    return .{ .bg = cfg.normal.bg.slice(), .panel_a = cfg.normal.alpha };
}

/// Stage OSC 44200/44600 glass cards (`role=card`) and sticky glass header (`role=header`) for a pane's visible blocks.
pub fn stagePaneBlockLayers(
    status_layers: *@import("status_layers.zig").StatusLayerState,
    allocator: std.mem.Allocator,
    pane: *Pane,
    blocks_cfg: *const core.config.Config.BlocksConfig,
    parent_slice: []const u8,
    card_z: i32,
    sticky_z: i32,
    card_pad_x: u8,
) void {
    if (pane.vt.inAltScreen() or pane.vt.blocks.count == 0 or pane.width == 0 or pane.height == 0) return;
    const rs = pane.getRenderState() catch return;
    const row_slice = rs.row_data.slice();
    const available_rows = @min(@as(usize, pane.height), row_slice.len);
    if (available_rows == 0) return;

    const now_ms = core.compat.milliTimestamp();
    const vblocks = pane.vt.getViewportBlocks(row_slice.items(.pin), available_rows, now_ms);
    if (!vblocks.enabled) return;

    var card_idx: usize = 0;
    var r: usize = 0;
    while (r < vblocks.row_count and card_idx < 12) {
        const info = vblocks.rows[r];
        if ((info.kind != .ok and info.kind != .failed and info.kind != .running) or info.is_top_border or info.is_bottom_border) {
            r += 1;
            continue;
        }
        const bstart = r;
        const bseq = info.block_seq;
        const bkind = info.kind;
        var bend = r;
        while (bend + 1 < vblocks.row_count) {
            const nxt = vblocks.rows[bend + 1];
            if ((nxt.kind != .ok and nxt.kind != .failed and nxt.kind != .running) or
                nxt.is_start or nxt.is_top_border or nxt.is_bottom_border or nxt.block_seq != bseq)
            {
                break;
            }
            bend += 1;
        }

        const rec = pane.vt.blocks.findBySeq(bseq);
        const tint = resolveBlockCardTint(rec, bkind, blocks_cfg);
        const has_divider = bend > bstart and vblocks.rows[bstart].has_output and !vblocks.rows[bstart].has_divider_row;
        const above_is_free = (bstart == 0) or
            vblocks.rows[bstart - 1].kind == .none or
            vblocks.rows[bstart - 1].is_top_border or
            vblocks.rows[bstart - 1].is_bottom_border;
        const below_is_free = (bend + 1 >= vblocks.row_count) or
            vblocks.rows[bend + 1].kind == .none or
            vblocks.rows[bend + 1].is_top_border or
            vblocks.rows[bend + 1].is_bottom_border;
        const top_px: i16 = if (above_is_free) -3 else 3;
        const bot_px: i16 = if (below_is_free) 3 else -3;
        const h_px_off: i16 = bot_px - top_px;
        var nbuf: [32]u8 = undefined;
        const lname = std.fmt.bufPrint(&nbuf, "hexe.blk.{s}.{d}", .{ pane.uuid[0..6], bseq }) catch "hexe.blk";
        status_layers.stageBlockCard(
            lname,
            parent_slice,
            card_z,
            pane.x,
            pane.y +| @as(u16, @intCast(bstart)),
            @intCast(bstart),
            top_px,
            h_px_off,
            pane.width,
            @intCast(bend - bstart + 1),
            card_pad_x,
            tint.bg,
            tint.panel_a,
            has_divider,
        );
        card_idx += 1;
        r = bend + 1;
    }

    // Stage a frosted glass popover (`role=popover`) behind any active `modern` prompt (`OSC 133;A;frame=1`).
    var pstart: ?usize = null;
    var pend: usize = 0;
    for (0..vblocks.row_count) |pr| {
        const info = vblocks.rows[pr];
        if (info.kind == .active_prompt and info.prompt_framed and !info.is_top_border and !info.is_bottom_border) {
            if (pstart == null) pstart = pr;
            pend = pr;
        }
    }
    if (pstart) |ps| {
        var pnbuf: [32]u8 = undefined;
        const pname = std.fmt.bufPrint(&pnbuf, "hexe.prompt.{s}", .{pane.uuid[0..6]}) catch "hexe.prompt";
        status_layers.stageModernPromptPopover(
            pname,
            parent_slice,
            card_z,
            pane.x,
            pane.y +| @as(u16, @intCast(ps)),
            @intCast(ps),
            pane.width,
            @intCast(pend - ps + 1),
            card_pad_x,
        );
    }

    if (vblocks.sticky) |sticky| {
        const cols: usize = pane.width;
        const is_scrolled = pane.isScrolled();
        if (computeStickyLayout(cols, is_scrolled)) |lay| {
            var ansi: std.ArrayList(u8) = .empty;
            defer ansi.deinit(allocator);
            const icon_fg: vaxis.Color = if (sticky.kind == .failed) .{ .rgb = .{ 243, 139, 168 } } else .{ .index = 1 };
            appendAnsiStyledText(&ansi, allocator, 0, 0, .{ .fg = icon_fg, .bold = true }, " ▴ ");
            const cmd = sticky.cmd();
            const max_cmd = lay.group_x -| 5;
            const shown = cmd[0..@min(cmd.len, max_cmd)];
            if (shown.len > 0) {
                appendAnsiStyledText(&ansi, allocator, 0, 3, .{ .fg = .{ .index = 15 }, .bold = true }, shown);
            }
            appendCopyGroupAnsi(&ansi, allocator, 0, lay.group_x, sticky.kind, sticky.block_seq, &pane.vt.blocks, now_ms, true);

            const sborder: []const u8 = if (sticky.kind == .failed) "p1" else "p1";
            const sborder_a: u8 = if (sticky.kind == .failed) 32 else 26;
            var snbuf: [32]u8 = undefined;
            const sname = std.fmt.bufPrint(&snbuf, "hexe.sticky.{s}", .{pane.uuid[0..6]}) catch "hexe.sticky";
            status_layers.stageStickyGlassHeader(
                sname,
                parent_slice,
                sticky_z,
                pane.x,
                pane.y,
                pane.width,
                card_pad_x,
                sborder,
                sborder_a,
                ansi.items,
            );
        }
    }
}

fn hitTestGroup(local_x: u16, group_x: usize, block_seq: u32, row_y: u16) ?HitButton {
    if (local_x >= group_x and local_x < group_x + 3) {
        return .{ .kind = .cmd, .block_seq = block_seq, .row_y = row_y };
    }
    if (local_x >= group_x + 3 and local_x < group_x + WIDGET_WIDTH) {
        return .{ .kind = .out, .block_seq = block_seq, .row_y = row_y };
    }
    return null;
}

pub const BlockHoverHit = struct {
    block_seq: u32 = 0,
    button: ?HitButton = null,
};

/// Hit-test both the command block and its copy buttons in a single viewport lookup.
pub fn hitTestBlockAndButton(pane: *Pane, local_x: u16, local_y: u16, now_ms: i64) BlockHoverHit {
    if (pane.vt.inAltScreen() or pane.vt.blocks.count == 0) return .{};
    if (local_x >= pane.width or local_y >= pane.height) return .{};
    const rs = pane.getRenderState() catch return .{};
    const row_slice = rs.row_data.slice();
    const available_rows = @min(@as(usize, pane.height), row_slice.len);
    if (local_y >= available_rows) return .{};

    const vblocks = pane.vt.getViewportBlocks(row_slice.items(.pin), available_rows, now_ms);
    if (!vblocks.enabled) return .{};

    const cols = @min(@as(usize, pane.width), @as(usize, rs.cols));
    const is_scrolled = pane.isScrolled();
    var out: BlockHoverHit = .{};

    if (local_y == 0) {
        if (vblocks.sticky) |sticky| {
            out.block_seq = sticky.block_seq;
            if (computeStickyLayout(cols, is_scrolled)) |lay| {
                out.button = hitTestGroup(local_x, lay.group_x, sticky.block_seq, 0);
            }
            return out;
        }
    }

    const yi: usize = local_y;
    const info = vblocks.rows[yi];
    if (!info.is_top_border and !info.is_bottom_border and
        (info.kind == .ok or info.kind == .failed or info.kind == .running))
    {
        out.block_seq = info.block_seq;
    }
    if (info.is_start) {
        const raw_cells = row_slice.items(.cells)[yi].slice().items(.raw);
        if (computeHeaderLayout(raw_cells, cols, yi, is_scrolled, info)) |lay| {
            out.button = hitTestGroup(local_x, lay.group_x, info.block_seq, local_y);
            if (out.button) |hb| {
                if (out.block_seq == 0) out.block_seq = hb.block_seq;
            }
        }
    }
    return out;
}

/// Return the `block_seq` of any visible command block row (header or output) under `(local_x, local_y)`.
pub fn hitTestBlock(pane: *Pane, local_x: u16, local_y: u16, now_ms: i64) u32 {
    return hitTestBlockAndButton(pane, local_x, local_y, now_ms).block_seq;
}

/// Hit-test pane-local coordinates `(local_x, local_y)` against visible `[ 󰆍 | 󰆏 ]` copy buttons.
pub fn hitTestButton(pane: *Pane, local_x: u16, local_y: u16, now_ms: i64) ?HitButton {
    return hitTestBlockAndButton(pane, local_x, local_y, now_ms).button;
}

/// Extract the command text for a clicked command-copy button.
pub fn extractBlockCommand(allocator: std.mem.Allocator, pane: *Pane, hit: HitButton) ![]u8 {
    if (pane.vt.blocks.findBySeq(hit.block_seq)) |rec| {
        const c = rec.cmd();
        if (c.len > 0) return allocator.dupe(u8, c);
    }
    const screen = pane.vt.terminal.screens.active;
    const pin = screen.pages.pin(.{ .viewport = .{ .x = 0, .y = hit.row_y } }) orelse return allocator.dupe(u8, "");
    const sel = screen.selectLine(.{ .pin = pin }) orelse return allocator.dupe(u8, "");
    const text_z = try screen.selectionString(allocator, .{ .sel = sel, .trim = true });
    defer allocator.free(text_z);
    const trimmed = std.mem.trim(u8, std.mem.sliceTo(text_z, 0), " \t\r\n");
    return allocator.dupe(u8, trimmed);
}

/// Extract the full output text (including scrollback) for a clicked output-copy button.
pub fn extractBlockOutput(allocator: std.mem.Allocator, pane: *Pane, hit: HitButton) ![]u8 {
    const screen = pane.vt.terminal.screens.active;
    const click_pin = screen.pages.pin(.{ .viewport = .{ .x = 0, .y = hit.row_y } }) orelse return allocator.dupe(u8, "");

    // Locate the first output row: if clicked on the command `.prompt` header, step down below it.
    var probe_pin = click_pin;
    if (click_pin.rowAndCell().row.semantic_prompt == .prompt) {
        var down = click_pin.rowIterator(.right_down, null);
        _ = down.next(); // skip the prompt row itself
        var found: ?ghostty.PageList.Pin = null;
        while (down.next()) |p| {
            const sp = p.rowAndCell().row.semantic_prompt;
            if (sp == .prompt) break;
            if (sp == .prompt_continuation) continue;
            if (!core.blocks.rowIsBlank(p)) {
                found = p;
                break;
            }
        }
        probe_pin = found orelse return allocator.dupe(u8, "");
    }

    if (screen.selectOutput(probe_pin)) |sel| {
        const text_z = try screen.selectionString(allocator, .{ .sel = sel, .trim = true });
        defer allocator.free(text_z);
        const slice = std.mem.trim(u8, std.mem.sliceTo(text_z, 0), "\r\n");
        if (slice.len > 0) return allocator.dupe(u8, slice);
    }

    // Fallback: walk from first non-blank output row to last non-blank row before the next `.prompt`.
    var top_pin = probe_pin;
    if (click_pin.rowAndCell().row.semantic_prompt != .prompt) {
        var up = probe_pin.rowIterator(.left_up, null);
        _ = up.next();
        while (up.next()) |p| {
            if (p.rowAndCell().row.semantic_prompt == .prompt) break;
            if (!core.blocks.rowIsBlank(p)) top_pin = p;
        }
    }

    var bottom_pin = probe_pin;
    {
        var down = probe_pin.rowIterator(.right_down, null);
        while (down.next()) |p| {
            if (p.rowAndCell().row.semantic_prompt == .prompt) break;
            if (!core.blocks.rowIsBlank(p)) bottom_pin = p;
        }
    }

    const cols = @max(pane.width, 1);
    const end_pin = bottom_pin.right(cols - 1);
    const sel = ghostty.Selection.init(top_pin, end_pin, false);
    const text_z = try screen.selectionString(allocator, .{ .sel = sel, .trim = true });
    defer allocator.free(text_z);
    const slice = std.mem.trim(u8, std.mem.sliceTo(text_z, 0), "\r\n");
    return allocator.dupe(u8, slice);
}

test "resolveBlockCardTint classifies categories, exit codes, and custom rules" {
    const cfg = core.config.Config.BlocksConfig{};
    var rec: core.blocks.BlockRecord = .{};

    const setCmd = struct {
        fn f(r: *core.blocks.BlockRecord, s: []const u8, exit: ?i32) void {
            @memcpy(r.cmd_buf[0..s.len], s);
            r.cmd_len = @intCast(s.len);
            r.exit_code = exit;
        }
    }.f;

    setCmd(&rec, "git status -sb", 0);
    const git_t = resolveBlockCardTint(&rec, .ok, &cfg);
    try std.testing.expectEqualStrings("p5", git_t.bg);
    try std.testing.expectEqual(@as(u8, 8), git_t.panel_a);

    setCmd(&rec, "RUST_LOG=debug cargo test", 0);
    const build_t = resolveBlockCardTint(&rec, .ok, &cfg);
    try std.testing.expectEqualStrings("p4", build_t.bg);

    setCmd(&rec, "oslo make build", 0);
    const oslo_t = resolveBlockCardTint(&rec, .ok, &cfg);
    try std.testing.expectEqualStrings("p4", oslo_t.bg);

    setCmd(&rec, "ssh prod-box", 0);
    const net_t = resolveBlockCardTint(&rec, .ok, &cfg);
    try std.testing.expectEqualStrings("p6", net_t.bg);

    setCmd(&rec, "sudo systemctl restart nginx", 0);
    const priv_t = resolveBlockCardTint(&rec, .ok, &cfg);
    try std.testing.expectEqualStrings("p3", priv_t.bg);
    try std.testing.expectEqual(@as(u8, 9), priv_t.panel_a);

    setCmd(&rec, "ls -la", 0);
    const norm_t = resolveBlockCardTint(&rec, .ok, &cfg);
    try std.testing.expectEqualStrings("", norm_t.bg);
    try std.testing.expectEqual(@as(u8, 46), norm_t.panel_a);

    setCmd(&rec, "ls /missing", 2);
    const fail_t = resolveBlockCardTint(&rec, .failed, &cfg);
    try std.testing.expectEqualStrings("p1", fail_t.bg);
    try std.testing.expectEqual(@as(u8, 8), fail_t.panel_a);

    setCmd(&rec, "sleep 10", 130);
    const cancel_t = resolveBlockCardTint(&rec, .failed, &cfg);
    try std.testing.expectEqualStrings("p3", cancel_t.bg);
    try std.testing.expectEqual(@as(u8, 8), cancel_t.panel_a);

    setCmd(&rec, "nope", 127);
    const nf_t = resolveBlockCardTint(&rec, .failed, &cfg);
    try std.testing.expectEqualStrings("p3", nf_t.bg);
    try std.testing.expectEqual(@as(u8, 10), nf_t.panel_a);

    const rules = [_]core.config.Config.BlockTintRule{.{
        .command = core.config.Config.BlockText.fromSlice("git"),
        .bg = core.config.Config.BlockText.fromSlice("#2288aa"),
        .alpha = 11,
    }};
    var custom_cfg = cfg;
    custom_cfg.rules = &rules;
    setCmd(&rec, "git log", 0);
    const rule_t = resolveBlockCardTint(&rec, .ok, &custom_cfg);
    try std.testing.expectEqualStrings("#2288aa", rule_t.bg);
    try std.testing.expectEqual(@as(u8, 11), rule_t.panel_a);
}
