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

// Three 3-cell chips (` 󰆍 ` + gap + ` 󰆏 ` + gap + ` ▾ `) = 11 cells total.
pub const WIDGET_WIDTH: usize = 11;
const ICON_CMD = "\u{f018d}"; // nf-md-console
const ICON_OUT = "\u{f018f}"; // nf-md-content_copy
const ICON_FOLD = "▾";
const ICON_UNFOLD = "▸";
const ICON_OK = "✓";
const DIM_BRACKET: vaxis.Color = .{ .index = 246 };
const MUTED_CHIP: vaxis.Color = .{ .index = 250 };
const MORE_RULE_FG: vaxis.Color = .{ .index = 240 };

pub const HitButton = struct {
    kind: CopyButtonKind,
    block_seq: u32,
    row_y: u16,
};

pub fn isNoBgTint(tint: ResolvedCardTint) bool {
    return tint.panel_a == 0 or std.mem.eql(u8, tint.bg, "none");
}

fn ansiCardBgForTint(tint: ResolvedCardTint) vaxis.Color {
    if (std.mem.eql(u8, tint.bg, "p1")) return .{ .index = 238 };
    if (std.mem.eql(u8, tint.bg, "p3")) return .{ .index = 236 };
    return .{ .index = 237 };
}

pub fn cardBgForInfo(
    info: RowBlockInfo,
    blocks: *const core.blocks.BlockTracker,
    blocks_cfg: *const core.config.Config.BlocksConfig,
) ?vaxis.Color {
    if (info.kind != .ok and info.kind != .failed and info.kind != .running) return null;
    const rec = blocks.findBySeq(info.block_seq);
    const tint = resolveBlockCardTint(rec, info.kind, blocks_cfg);
    if (isNoBgTint(tint)) return null;
    return ansiCardBgForTint(tint);
}

fn liftRgb(c: vaxis.Color, delta: u8) vaxis.Color {
    return switch (c) {
        .rgb => |rgb| .{ .rgb = .{
            rgb[0] +| delta,
            rgb[1] +| delta,
            rgb[2] +| delta,
        } },
        .index => |idx| if (idx >= 232 and idx < 255) .{ .index = idx + 1 } else c,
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
    return cardBgForInfo(info, blocks, blocks_cfg);
}

fn borderColor(kind: RowKind) ?vaxis.Color {
    return switch (kind) {
        .ok => .{ .index = 238 },
        .failed => .{ .index = 1 },
        .running => .{ .index = 3 },
        .none, .active_prompt => null,
    };
}

fn borderColorForInfo(info: RowBlockInfo) ?vaxis.Color {
    if (info.kind == .active_prompt and info.prompt_framed) {
        return .{ .index = 1 };
    }
    return borderColor(info.kind);
}

fn headerBadgeColor(
    rec: ?*const core.blocks.BlockRecord,
    kind: RowKind,
    blocks_cfg: *const core.config.Config.BlocksConfig,
) vaxis.Color {
    const tint = resolveBlockCardTint(rec, kind, blocks_cfg);
    if (std.mem.eql(u8, tint.bg, "p1")) return .{ .rgb = .{ 243, 139, 168 } };
    if (std.mem.eql(u8, tint.bg, "p3")) return .{ .rgb = .{ 249, 200, 118 } };
    if (std.mem.eql(u8, tint.bg, "p4")) return .{ .rgb = .{ 137, 180, 250 } };
    if (std.mem.eql(u8, tint.bg, "p5")) return .{ .rgb = .{ 203, 166, 247 } };
    if (std.mem.eql(u8, tint.bg, "p6")) return .{ .rgb = .{ 116, 199, 236 } };
    if (tint.bg.len == 7 and tint.bg[0] == '#') {
        const r = std.fmt.parseInt(u8, tint.bg[1..3], 16) catch 166;
        const g = std.fmt.parseInt(u8, tint.bg[3..5], 16) catch 227;
        const b = std.fmt.parseInt(u8, tint.bg[5..7], 16) catch 161;
        return .{ .rgb = .{ r, g, b } };
    }
    return switch (kind) {
        .failed => .{ .rgb = .{ 243, 139, 168 } },
        .running => .{ .rgb = .{ 249, 226, 175 } },
        else => .{ .rgb = .{ 166, 227, 161 } },
    };
}

fn chipStyle(hovered: bool, copied: bool, bg: vaxis.Color) vaxis.Style {
    if (copied) {
        return .{
            .fg = .{ .rgb = .{ 166, 227, 161 } },
            .bg = bg,
            .bold = true,
        };
    }
    if (hovered) {
        return .{
            .fg = MUTED_CHIP,
            .bg = bg,
            .reverse = true,
        };
    }
    return .{
        .fg = MUTED_CHIP,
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

fn formatFoldBadge(buf: *[24]u8, lines: u32) []const u8 {
    if (lines == 0) return "▸";
    return std.fmt.bufPrint(buf, "▸ {d}L", .{lines}) catch "▸";
}

/// Normalize transcript header (`---[ cmd ]---`) into a clean left-aligned colored `[ cmd ]` badge.
fn normalizeTranscriptRuleVaxis(
    win: vaxis.Window,
    y: u16,
    raw_cells: []const pagepkg.Cell,
    scan_limit: usize,
    draw_limit: usize,
    has_side_pad: bool,
    badge_fg: vaxis.Color,
    row_bg: vaxis.Color,
    folded: bool,
    folded_lines: u32,
    arena: std.mem.Allocator,
) void {
    const slim = @min(@min(scan_limit, raw_cells.len), win.width);
    const dlim = @min(@max(slim, draw_limit), win.width);
    const dim_st: vaxis.Style = .{ .fg = DIM_BRACKET, .bg = row_bg };
    const cmd_st: vaxis.Style = .{ .fg = badge_fg, .bg = row_bg, .bold = true };
    const fold_st: vaxis.Style = .{ .fg = MUTED_CHIP, .bg = row_bg };

    var i: usize = 0;
    while (i < slim and (raw_cells[i].codepoint() == '-' or raw_cells[i].codepoint() == 0x2500 or raw_cells[i].codepoint() == ' ')) : (i += 1) {}
    if (i >= slim or raw_cells[i].codepoint() != '[') {
        if (folded) {
            var fbuf: [24]u8 = undefined;
            const badge = formatFoldBadge(&fbuf, folded_lines);
            const used = usedRowCols(raw_cells, slim);
            const fx = used + 2;
            if (fx + displayCols(badge) <= dlim) {
                writeUtf8Vaxis(win, fx, y, dlim, badge, fold_st, arena);
            }
        }
        return;
    }

    var close_idx: ?usize = null;
    var k: usize = slim;
    while (k > i + 1) {
        k -= 1;
        const cp = raw_cells[k].codepoint();
        if (cp == '-' or cp == 0x2500 or cp == ' ') continue;
        if (cp == ']') {
            close_idx = k;
        }
        break;
    }
    const cidx = close_idx orelse {
        if (folded) {
            var fbuf: [24]u8 = undefined;
            const badge = formatFoldBadge(&fbuf, folded_lines);
            const used = usedRowCols(raw_cells, slim);
            const fx = used + 2;
            if (fx + displayCols(badge) <= dlim) {
                writeUtf8Vaxis(win, fx, y, dlim, badge, fold_st, arena);
            }
        }
        return;
    };

    var txt_start = i + 1;
    while (txt_start < cidx and raw_cells[txt_start].codepoint() == ' ') : (txt_start += 1) {}
    var txt_end = cidx;
    while (txt_end > txt_start and raw_cells[txt_end - 1].codepoint() == ' ') : (txt_end -= 1) {}

    var cmd_buf: [256]u8 = undefined;
    var cmd_len: usize = 0;
    for (txt_start..txt_end) |ci| {
        const cp = raw_cells[ci].codepoint();
        const eff: u21 = if (cp == 0) ' ' else cp;
        var enc: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(eff, &enc) catch continue;
        if (cmd_len + n > cmd_buf.len) break;
        @memcpy(cmd_buf[cmd_len .. cmd_len + n], enc[0..n]);
        cmd_len += n;
    }

    var fbuf: [24]u8 = undefined;
    const badge = if (folded) formatFoldBadge(&fbuf, folded_lines) else "";
    const badge_reserve: usize = if (folded) displayCols(badge) + 3 else 0;

    const start_x: usize = if (has_side_pad) 0 else 1;
    fillBlankVaxis(win, 0, dlim, y, row_bg);
    if (start_x + 4 >= dlim) return;
    writeCellGlyph(win, start_x, y, "[", dim_st);
    writeCellGlyph(win, start_x + 1, y, " ", dim_st);
    const max_cmd_end = dlim -| (2 + badge_reserve);
    const cmd_slice = cmd_buf[0..cmd_len];
    writeUtf8Vaxis(win, start_x + 2, y, max_cmd_end, cmd_slice, cmd_st, arena);
    const drawn_cols = @min(displayCols(cmd_slice), max_cmd_end -| (start_x + 2));
    const close_x = start_x + 2 + drawn_cols;
    if (close_x + 1 < dlim) {
        writeCellGlyph(win, close_x, y, " ", dim_st);
        writeCellGlyph(win, close_x + 1, y, "]", dim_st);
    }
    if (folded and close_x + 4 < dlim) {
        writeUtf8Vaxis(win, close_x + 4, y, dlim, badge, fold_st, arena);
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
    _: RowKind,
    block_seq: u32,
    folded: bool,
    fold_enabled: bool,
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
    const fold_hov = blocks.isHovered(block_seq, .fold);

    const cmd_st = chipStyle(cmd_hov, cmd_cop, row_bg);
    const out_st = chipStyle(out_hov, out_cop, row_bg);
    const fold_st = chipStyle(fold_hov, false, row_bg);

    writeCellGlyph(win, group_x + 0, y, " ", cmd_st);
    writeCellGlyph(win, group_x + 1, y, if (cmd_cop) ICON_OK else ICON_CMD, cmd_st);
    writeCellGlyph(win, group_x + 2, y, " ", cmd_st);
    writeCellGlyph(win, group_x + 3, y, " ", blank);
    writeCellGlyph(win, group_x + 4, y, " ", out_st);
    writeCellGlyph(win, group_x + 5, y, if (out_cop) ICON_OK else ICON_OUT, out_st);
    writeCellGlyph(win, group_x + 6, y, " ", out_st);
    writeCellGlyph(win, group_x + 7, y, " ", blank);
    if (fold_enabled) {
        writeCellGlyph(win, group_x + 8, y, " ", fold_st);
        writeCellGlyph(win, group_x + 9, y, if (folded) ICON_UNFOLD else ICON_FOLD, fold_st);
        writeCellGlyph(win, group_x + 10, y, " ", fold_st);
    } else {
        fillBlankVaxis(win, group_x + 8, group_x + WIDGET_WIDTH, y, row_bg);
    }
}

/// Draw half-block card caps, clean header (hover-only right icons), and punched divider (vaxis).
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
    arena: std.mem.Allocator,
) void {
    const bfg = borderColorForInfo(info) orelse return;

    if (info.is_top_border or info.is_bottom_border) {
        if (!glass_blocks) {
            if (info.kind == .active_prompt) {
                fillRuleVaxis(win, 0, cols, y, bfg);
            } else if (cardBgForInfo(info, blocks, blocks_cfg)) |cbg| {
                fillHalfCapVaxis(win, cols, y, if (info.is_top_border) "▄" else "▀", cbg);
            }
        }
        return;
    }

    if (info.is_header_divider) {
        const end = @min(cols, win.width);
        const rec = blocks.findBySeq(info.block_seq);
        const tint = resolveBlockCardTint(rec, info.kind, blocks_cfg);
        if (isNoBgTint(tint)) {
            const muted: vaxis.Style = .{ .fg = .{ .index = 238 }, .bg = .default };
            for (0..end) |x| writeCellGlyph(win, x, y, "─", muted);
            return;
        }
        if (glass_blocks) return;
        const cbg = ansiCardBgForTint(tint);
        const punched: vaxis.Style = .{ .fg = cbg, .bg = .default, .reverse = true };
        for (0..end) |x| writeCellGlyph(win, x, y, "─", punched);
        return;
    }

    if (info.is_start) {
        const row_bg: vaxis.Color = if (glass_blocks)
            .default
        else
            cardBgForInfo(info, blocks, blocks_cfg) orelse .default;
        const rec_opt = blocks.findBySeq(info.block_seq);
        const badge_fg = headerBadgeColor(rec_opt, info.kind, blocks_cfg);
        const show_fold = blocks_cfg.fold.enabled and (if (rec_opt) |r| r.canFold() else false);

        if (computeHeaderLayout(raw_cells, cols, y, is_scrolled, info)) |lay| {
            const adj_group_x = if (!has_side_pad and lay.group_x > lay.fill_from) lay.group_x - 1 else lay.group_x;
            fillBlankVaxis(win, lay.fill_from, adj_group_x, y, row_bg);
            normalizeTranscriptRuleVaxis(win, y, raw_cells, lay.fill_from, adj_group_x, has_side_pad, badge_fg, row_bg, info.folded, info.folded_lines, arena);
            drawCopyGroupVaxis(win, y, adj_group_x, info.kind, info.block_seq, info.folded, show_fold, blocks, now_ms, row_bg);
            if (adj_group_x + WIDGET_WIDTH < cols) {
                fillBlankVaxis(win, adj_group_x + WIDGET_WIDTH, cols, y, row_bg);
            }
        } else {
            normalizeTranscriptRuleVaxis(win, y, raw_cells, cols, cols, has_side_pad, badge_fg, row_bg, info.folded, info.folded_lines, arena);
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
    pane_h: u16,
    left_margin: u16,
    right_margin: u16,
    dview: *const core.display_map.DisplayView,
    blocks: *const core.blocks.BlockTracker,
    blocks_cfg: *const core.config.Config.BlocksConfig,
    want_top_rule: bool,
    want_bot_rule: bool,
    occluders: anytype,
) void {
    if (!dview.blocks_enabled) return;
    if (left_margin == 0 and right_margin == 0) return;

    for (0..dview.row_count) |yi| {
        if (want_top_rule and yi == 0) continue;
        if (want_bot_rule and pane_h > 0 and yi == pane_h - 1) continue;
        const sy = pane_y +| @as(u16, @intCast(yi));
        if (sy >= root.height) break;

        if (yi == 0) {
            if (dview.sticky) |sticky| {
                const sinfo: RowBlockInfo = .{ .kind = sticky.kind, .block_seq = sticky.block_seq };
                if (cardBgForInfo(sinfo, blocks, blocks_cfg)) |base| {
                    fillMarginCells(root, pane_x, pane_w, sy, left_margin, right_margin, " ", .{ .bg = liftRgb(base, 7) }, occluders);
                }
                continue;
            }
        }

        const info: RowBlockInfo = dview.rows[yi].block;
        if (info.kind == .ok or info.kind == .failed or info.kind == .running) {
            if (info.is_top_border or info.is_bottom_border) {
                if (cardBgForInfo(info, blocks, blocks_cfg)) |cbg| {
                    fillMarginCells(root, pane_x, pane_w, sy, left_margin, right_margin, if (info.is_top_border) "▄" else "▀", .{ .fg = cbg, .bg = .default }, occluders);
                }
            } else if (info.is_header_divider) {
                if (cardBgForInfo(info, blocks, blocks_cfg)) |cbg| {
                    fillMarginCells(root, pane_x, pane_w, sy, left_margin, right_margin, "─", .{ .fg = cbg, .bg = .default, .reverse = true }, occluders);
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

/// Draw magi-style `─ ─ ─ ─` dashed continuation rules above/below a pane when content overflows.
pub fn drawContinuationRulesVaxis(
    root: vaxis.Window,
    pane_x: u16,
    pane_y: u16,
    pane_w: u16,
    pane_h: u16,
    has_above: bool,
    has_below: bool,
    occluders: anytype,
) void {
    const drawEdge = struct {
        fn run(r: vaxis.Window, x0: u16, y: u16, w: u16, occs: anytype) void {
            if (y >= r.height) return;
            var dx: u16 = 0;
            while (dx < w) : (dx += 1) {
                const glyph: []const u8 = if ((dx & 1) == 0) "─" else " ";
                writeRootCell(r, x0 +| dx, y, glyph, MORE_RULE_FG, occs);
            }
        }
    }.run;

    if (has_above and pane_h > 0) {
        drawEdge(root, pane_x, pane_y, pane_w, occluders);
    }
    if (has_below and pane_h > 0) {
        drawEdge(root, pane_x, pane_y +| (pane_h - 1), pane_w, occluders);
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
    drawCopyGroupVaxis(win, 0, lay.group_x, sticky.kind, sticky.block_seq, false, blocks_cfg.fold.enabled, blocks, now_ms, row_bg);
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
    if (st.reverse) out.appendSlice(alloc, ";7") catch return;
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
    _: RowKind,
    block_seq: u32,
    folded: bool,
    fold_enabled: bool,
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
    const fold_hov = blocks.isHovered(block_seq, .fold);

    const cmd_st = chipStyle(cmd_hov, cmd_cop, .default);
    const out_st = chipStyle(out_hov, out_cop, .default);
    const fold_st = chipStyle(fold_hov, false, .default);

    appendAnsiStyledText(out, alloc, yi, group_x + 0, cmd_st, " ");
    appendAnsiStyledText(out, alloc, yi, group_x + 1, cmd_st, if (cmd_cop) ICON_OK else ICON_CMD);
    appendAnsiStyledText(out, alloc, yi, group_x + 2, cmd_st, " ");
    appendAnsiBlanks(out, alloc, yi, group_x + 3, group_x + 4);
    appendAnsiStyledText(out, alloc, yi, group_x + 4, out_st, " ");
    appendAnsiStyledText(out, alloc, yi, group_x + 5, out_st, if (out_cop) ICON_OK else ICON_OUT);
    appendAnsiStyledText(out, alloc, yi, group_x + 6, out_st, " ");
    appendAnsiBlanks(out, alloc, yi, group_x + 7, group_x + 8);
    if (fold_enabled) {
        appendAnsiStyledText(out, alloc, yi, group_x + 8, fold_st, " ");
        appendAnsiStyledText(out, alloc, yi, group_x + 9, fold_st, if (folded) ICON_UNFOLD else ICON_FOLD);
        appendAnsiStyledText(out, alloc, yi, group_x + 10, fold_st, " ");
    } else {
        appendAnsiBlanks(out, alloc, yi, group_x + 8, group_x + WIDGET_WIDTH);
    }
}

fn appendAnsiBlanks(out: *std.ArrayList(u8), alloc: std.mem.Allocator, yi: usize, x0: usize, x1: usize) void {
    if (x0 >= x1) return;
    var pos: [32]u8 = undefined;
    const p = std.fmt.bufPrint(&pos, "\x1b[{d};{d}H\x1b[0m", .{ yi + 1, x0 + 1 }) catch return;
    out.appendSlice(alloc, p) catch return;
    for (x0..x1) |_| out.append(alloc, ' ') catch return;
}

fn appendNormalizedHeaderAnsi(
    out: *std.ArrayList(u8),
    alloc: std.mem.Allocator,
    yi: usize,
    raw_cells: []const pagepkg.Cell,
    scan_limit: usize,
    draw_limit: usize,
    badge_fg: vaxis.Color,
    folded: bool,
    folded_lines: u32,
) void {
    const slim = @min(scan_limit, raw_cells.len);
    const dlim = @max(slim, draw_limit);
    const fold_st: vaxis.Style = .{ .fg = MUTED_CHIP };
    var fbuf: [24]u8 = undefined;
    const badge = if (folded) formatFoldBadge(&fbuf, folded_lines) else "";
    const badge_reserve: usize = if (folded) displayCols(badge) + 3 else 0;

    var i: usize = 0;
    while (i < slim and (raw_cells[i].codepoint() == '-' or raw_cells[i].codepoint() == 0x2500 or raw_cells[i].codepoint() == ' ')) : (i += 1) {}
    if (i >= slim or raw_cells[i].codepoint() != '[') {
        if (folded) {
            const used = usedRowCols(raw_cells, slim);
            if (used + 2 + displayCols(badge) <= dlim) {
                appendAnsiStyledText(out, alloc, yi, used + 2, fold_st, badge);
            }
        }
        return;
    }

    var close_idx: ?usize = null;
    var k: usize = slim;
    while (k > i + 1) {
        k -= 1;
        const cp = raw_cells[k].codepoint();
        if (cp == '-' or cp == 0x2500 or cp == ' ') continue;
        if (cp == ']') close_idx = k;
        break;
    }
    const cidx = close_idx orelse {
        if (folded) {
            const used = usedRowCols(raw_cells, slim);
            if (used + 2 + displayCols(badge) <= dlim) {
                appendAnsiStyledText(out, alloc, yi, used + 2, fold_st, badge);
            }
        }
        return;
    };

    var txt_start = i + 1;
    while (txt_start < cidx and raw_cells[txt_start].codepoint() == ' ') : (txt_start += 1) {}
    var txt_end = cidx;
    while (txt_end > txt_start and raw_cells[txt_end - 1].codepoint() == ' ') : (txt_end -= 1) {}

    var cmd_buf: [256]u8 = undefined;
    var cmd_len: usize = 0;
    for (txt_start..txt_end) |ci| {
        const cp = raw_cells[ci].codepoint();
        const eff: u21 = if (cp == 0) ' ' else cp;
        var enc: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(eff, &enc) catch continue;
        if (cmd_len + n > cmd_buf.len) break;
        @memcpy(cmd_buf[cmd_len .. cmd_len + n], enc[0..n]);
        cmd_len += n;
    }

    appendAnsiBlanks(out, alloc, yi, 0, dlim);
    if (dlim <= 4) return;
    const dim_st: vaxis.Style = .{ .fg = DIM_BRACKET };
    const cmd_st: vaxis.Style = .{ .fg = badge_fg, .bold = true };
    appendAnsiStyledText(out, alloc, yi, 0, dim_st, "[ ");
    const max_cols = dlim -| (4 + badge_reserve);
    const cmd_slice = cmd_buf[0..cmd_len];
    var shown_len: usize = 0;
    var shown_cols: usize = 0;
    var it = std.unicode.Utf8Iterator{ .bytes = cmd_slice, .i = 0 };
    while (it.nextCodepointSlice()) |sl| {
        if (shown_cols >= max_cols) break;
        shown_len += sl.len;
        shown_cols += 1;
    }
    if (shown_len > 0) {
        appendAnsiStyledText(out, alloc, yi, 2, cmd_st, cmd_slice[0..shown_len]);
    }
    if (2 + shown_cols + 1 < dlim) {
        appendAnsiStyledText(out, alloc, yi, 2 + shown_cols, dim_st, " ]");
    }
    if (folded and 2 + shown_cols + 4 < dlim) {
        appendAnsiStyledText(out, alloc, yi, 2 + shown_cols + 4, fold_st, badge);
    }
}

/// Append a full-row `─ ─ ─ ─` continuation rule in ANSI for glass float overlays.
pub fn appendContinuationRuleAnsi(out: *std.ArrayList(u8), alloc: std.mem.Allocator, yi: usize, cols: usize) void {
    if (cols == 0) return;
    var pos: [32]u8 = undefined;
    const p = std.fmt.bufPrint(&pos, "\x1b[{d};1H\x1b[0;38;5;240m", .{yi + 1}) catch return;
    out.appendSlice(alloc, p) catch return;
    for (0..cols) |dx| {
        out.appendSlice(alloc, if ((dx & 1) == 0) "─" else " ") catch return;
    }
    out.appendSlice(alloc, "\x1b[0m") catch {};
}

/// Append colored `[ cmd ]` header + aligned hover chips in ANSI (glass float overlays).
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
    blocks_cfg: *const core.config.Config.BlocksConfig,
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

    if (info.is_header_divider) {
        const rec = blocks.findBySeq(info.block_seq);
        const tint = resolveBlockCardTint(rec, info.kind, blocks_cfg);
        if (isNoBgTint(tint)) {
            appendAnsiRule(out, alloc, yi, 0, cols, .{ .index = 238 });
        }
        return;
    }

    if (info.is_start) {
        const rec_opt = blocks.findBySeq(info.block_seq);
        const badge_fg = headerBadgeColor(rec_opt, info.kind, blocks_cfg);
        const show_fold = blocks_cfg.fold.enabled and (if (rec_opt) |r| r.canFold() else false);
        if (computeHeaderLayout(raw_cells, cols, yi, is_scrolled, info)) |lay| {
            if (glass_blocks) {
                appendAnsiBlanks(out, alloc, yi, lay.fill_from, lay.group_x);
            } else {
                appendAnsiRule(out, alloc, yi, lay.fill_from, lay.group_x, bfg);
            }
            appendNormalizedHeaderAnsi(out, alloc, yi, raw_cells, lay.fill_from, lay.group_x, badge_fg, info.folded, info.folded_lines);
            appendCopyGroupAnsi(out, alloc, yi, lay.group_x, info.kind, info.block_seq, info.folded, show_fold, blocks, now_ms, glass_blocks);
            if (lay.target_end < cols and glass_blocks) {
                appendAnsiBlanks(out, alloc, yi, lay.target_end, cols);
            }
        } else {
            appendNormalizedHeaderAnsi(out, alloc, yi, raw_cells, cols, cols, badge_fg, info.folded, info.folded_lines);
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
    appendCopyGroupAnsi(out, alloc, 0, lay.group_x, sticky.kind, sticky.block_seq, false, false, blocks, now_ms, false);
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

    for (cfg.no_bg) |*entry| {
        const pat = entry.slice();
        if (pat.len > 0 and matchRuleCommand(pat, cmd_str, toks)) {
            return .{ .bg = "none", .panel_a = 0 };
        }
    }

    if (cfg.defaults and toks.exec.len > 0 and tokenInList(toks.exec, &.{
        "agy", "gemini", "aider", "goose", "amp", "pi",
        "psql", "sqlite3", "duckdb", "mysql", "redis-cli", "mongosh",
        "gdb", "lldb", "dlv",
    })) {
        return .{ .bg = "none", .panel_a = 0 };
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

fn isFreeCapRow(info: RowBlockInfo) bool {
    return info.kind == .none or info.is_top_border or info.is_bottom_border;
}

fn isFreeCapRowAt(dview: *const core.display_map.DisplayView, idx: usize, min_row: usize, max_row_excl: usize) bool {
    if (idx < min_row or idx >= max_row_excl) return false;
    return isFreeCapRow(dview.rows[idx].block);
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
    has_above_fallback: bool,
) void {
    if (pane.vt.inAltScreen() or pane.vt.blocks.count == 0 or pane.width == 0 or pane.height == 0) return;
    const now_ms = core.compat.milliTimestamp();
    const dview = pane.getDisplayView(now_ms, blocks_cfg.gap) catch return;
    if (!dview.blocks_enabled or dview.row_count == 0) return;

    const want_top = if (dview.blocks_enabled or dview.projected) dview.has_above else has_above_fallback;
    const want_bot = pane.isScrolled();
    const min_row: usize = if (want_top) 1 else 0;
    const max_row_excl: usize = if (want_bot and dview.row_count > 0) dview.row_count - 1 else dview.row_count;

    var card_idx: usize = 0;
    var r: usize = 0;
    while (r < dview.row_count and card_idx < 24) {
        const info = dview.rows[r].block;
        if ((info.kind != .ok and info.kind != .failed and info.kind != .running) or info.is_top_border or info.is_bottom_border) {
            r += 1;
            continue;
        }
        const orig_bstart = r;
        const bseq = info.block_seq;
        const bkind = info.kind;
        var orig_bend = r;
        if (!info.folded) {
            while (orig_bend + 1 < dview.row_count) {
                const nxt = dview.rows[orig_bend + 1].block;
                if ((nxt.kind != .ok and nxt.kind != .failed and nxt.kind != .running) or
                    nxt.is_start or nxt.is_top_border or nxt.is_bottom_border or nxt.block_seq != bseq)
                {
                    break;
                }
                orig_bend += 1;
            }
        }

        if (max_row_excl == 0 or orig_bend < min_row or orig_bstart >= max_row_excl) {
            r = orig_bend + 1;
            continue;
        }

        const bstart = @max(orig_bstart, min_row);
        const bend = @min(orig_bend, max_row_excl - 1);
        const rec = pane.vt.blocks.findBySeq(bseq);
        const tint = resolveBlockCardTint(rec, bkind, blocks_cfg);
        if (isNoBgTint(tint)) {
            r = orig_bend + 1;
            continue;
        }
        const header_visible = (bstart == orig_bstart) and dview.rows[bstart].block.is_start;
        const has_divider = !info.folded and header_visible and bend > bstart and dview.rows[bstart].block.has_output;
        const has_divider_row = has_divider and dview.rows[bstart].block.has_divider_row;

        var above_free: u8 = 0;
        if (bstart > min_row and isFreeCapRowAt(dview, bstart - 1, min_row, max_row_excl)) {
            above_free = if (bstart == min_row + 1 or isFreeCapRowAt(dview, bstart - 2, min_row, max_row_excl)) 2 else 1;
        }
        var below_free: u8 = 0;
        if (bend + 1 < max_row_excl and isFreeCapRowAt(dview, bend + 1, min_row, max_row_excl)) {
            below_free = if (bend + 2 >= max_row_excl or isFreeCapRowAt(dview, bend + 2, min_row, max_row_excl)) 2 else 1;
        }
        const top_pct: i16 = if (bstart == 0)
            (if (!dview.rows[0].block.is_start) 0 else -50)
        else if (above_free >= 2)
            -50
        else if (above_free == 1)
            -20
        else
            0;
        const bot_pct: i16 = if (bend + 1 >= dview.row_count)
            (if (!dview.rows[bend].block.is_end) 0 else 50)
        else if (below_free >= 2)
            50
        else if (below_free == 1)
            20
        else
            0;
        const h_pct_off: i16 = bot_pct - top_pct;
        var nbuf: [32]u8 = undefined;
        const lname = std.fmt.bufPrint(&nbuf, "hexe.blk.{s}.{d}", .{ pane.uuid[0..6], bseq }) catch "hexe.blk";
        status_layers.stageBlockCard(
            lname,
            parent_slice,
            card_z,
            pane.x,
            pane.y +| @as(u16, @intCast(bstart)),
            @intCast(bstart),
            top_pct,
            h_pct_off,
            pane.width,
            @intCast(bend - bstart + 1),
            card_pad_x,
            tint.bg,
            tint.panel_a,
            has_divider,
            has_divider_row,
        );
        card_idx += 1;
        r = orig_bend + 1;
    }

    // Stage a frosted glass popover (`role=popover`) behind any active `modern` prompt (`OSC 133;A;frame=1`).
    var pstart: ?usize = null;
    var pend: usize = 0;
    for (min_row..max_row_excl) |pr| {
        const info = dview.rows[pr].block;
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

    _ = sticky_z;
    _ = allocator;
}

fn hitTestGroup(local_x: u16, group_x: usize, block_seq: u32, row_y: u16, fold_enabled: bool) ?HitButton {
    if (local_x >= group_x and local_x < group_x + 3) {
        return .{ .kind = .cmd, .block_seq = block_seq, .row_y = row_y };
    }
    if (local_x >= group_x + 4 and local_x < group_x + 7) {
        return .{ .kind = .out, .block_seq = block_seq, .row_y = row_y };
    }
    if (fold_enabled and local_x >= group_x + 8 and local_x < group_x + WIDGET_WIDTH) {
        return .{ .kind = .fold, .block_seq = block_seq, .row_y = row_y };
    }
    return null;
}

pub const BlockHoverHit = struct {
    block_seq: u32 = 0,
    button: ?HitButton = null,
};

/// Hit-test both the command block and its copy/fold buttons via DisplayView.
pub fn hitTestBlockAndButton(
    pane: *Pane,
    local_x: u16,
    local_y: u16,
    now_ms: i64,
    blocks_cfg: *const core.config.Config.BlocksConfig,
) BlockHoverHit {
    if (pane.vt.inAltScreen() or pane.vt.blocks.count == 0) return .{};
    if (local_x >= pane.width or local_y >= pane.height) return .{};
    const rs = pane.getRenderState() catch return .{};
    const dview = pane.getDisplayView(now_ms, blocks_cfg.gap) catch return .{};
    if (!dview.blocks_enabled or local_y >= dview.row_count) return .{};

    const cols = @min(@as(usize, pane.width), @as(usize, rs.cols));
    const is_scrolled = pane.isScrolled();
    var out: BlockHoverHit = .{};

    if (local_y == 0) {
        if (dview.sticky) |sticky| {
            out.block_seq = sticky.block_seq;
            const sticky_fold = blocks_cfg.fold.enabled and (if (pane.vt.blocks.findBySeq(sticky.block_seq)) |r| r.canFold() else false);
            if (computeStickyLayout(cols, is_scrolled)) |lay| {
                out.button = hitTestGroup(local_x, lay.group_x, sticky.block_seq, 0, sticky_fold);
            }
            return out;
        }
    }

    const yi: usize = local_y;
    const drow = dview.rows[yi];
    const info = drow.block;
    if (!info.is_top_border and !info.is_bottom_border and
        (info.kind == .ok or info.kind == .failed or info.kind == .running))
    {
        out.block_seq = info.block_seq;
    }
    if (info.is_start and drow.kind == .buffer) {
        const raw_cells: []const pagepkg.Cell = if (drow.rs_row_idx) |ri| blk: {
            const rs_rows = rs.row_data.slice();
            break :blk if (ri < rs_rows.len) rs_rows.items(.cells)[ri].slice().items(.raw) else &.{};
        } else if (drow.pin) |p| p.cells(.all) else &.{};
        const can_fold = blocks_cfg.fold.enabled and (if (pane.vt.blocks.findBySeq(info.block_seq)) |r| r.canFold() else false);

        if (computeHeaderLayout(raw_cells, cols, yi, is_scrolled, info)) |lay| {
            out.button = hitTestGroup(local_x, lay.group_x, info.block_seq, local_y, can_fold);
            if (out.button) |hb| {
                if (out.block_seq == 0) out.block_seq = hb.block_seq;
            }
        }
        if (out.button == null and can_fold and blocks_cfg.fold.click_header and info.block_seq != 0) {
            out.button = .{ .kind = .fold, .block_seq = info.block_seq, .row_y = local_y };
        }
    }
    return out;
}

/// Return the `block_seq` of any visible command block row (header or output) under `(local_x, local_y)`.
pub fn hitTestBlock(pane: *Pane, local_x: u16, local_y: u16, now_ms: i64, blocks_cfg: *const core.config.Config.BlocksConfig) u32 {
    return hitTestBlockAndButton(pane, local_x, local_y, now_ms, blocks_cfg).block_seq;
}

/// Hit-test pane-local coordinates `(local_x, local_y)` against visible `[ 󰆍 | 󰆏 | ▾ ]` buttons.
pub fn hitTestButton(pane: *Pane, local_x: u16, local_y: u16, now_ms: i64, blocks_cfg: *const core.config.Config.BlocksConfig) ?HitButton {
    return hitTestBlockAndButton(pane, local_x, local_y, now_ms, blocks_cfg).button;
}

/// Extract the command text for a clicked command-copy button.
pub fn extractBlockCommand(allocator: std.mem.Allocator, pane: *Pane, hit: HitButton) ![]u8 {
    if (pane.vt.blocks.findBySeq(hit.block_seq)) |rec| {
        const c = rec.cmd();
        if (c.len > 0) return allocator.dupe(u8, c);
    }
    const screen = pane.vt.terminal.screens.active;
    const pin = blk: {
        if (pane.vt.blocks.findBySeq(hit.block_seq)) |rec| {
            if (rec.validPromptPin()) |pp| break :blk pp;
        }
        break :blk screen.pages.pin(.{ .viewport = .{ .x = 0, .y = hit.row_y } }) orelse return allocator.dupe(u8, "");
    };
    const sel = screen.selectLine(.{ .pin = pin }) orelse return allocator.dupe(u8, "");
    const text_z = try screen.selectionString(allocator, .{ .sel = sel, .trim = true });
    defer allocator.free(text_z);
    const trimmed = std.mem.trim(u8, std.mem.sliceTo(text_z, 0), " \t\r\n");
    return allocator.dupe(u8, trimmed);
}

/// Extract the full output text (including scrollback and hidden folded output) for a block.
pub fn extractBlockOutput(allocator: std.mem.Allocator, pane: *Pane, hit: HitButton) ![]u8 {
    const screen = pane.vt.terminal.screens.active;
    const click_pin = blk: {
        if (pane.vt.blocks.findBySeq(hit.block_seq)) |rec| {
            if (rec.validPromptPin()) |pp| break :blk pp;
        }
        if (pane.getDisplayView(core.compat.milliTimestamp(), pane.vt.blocks.gap)) |dv| {
            if (dv.pinAt(hit.row_y)) |dp| break :blk dp;
        } else |_| {}
        break :blk screen.pages.pin(.{ .viewport = .{ .x = 0, .y = hit.row_y } }) orelse return allocator.dupe(u8, "");
    };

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

    setCmd(&rec, "agy --help", null);
    try std.testing.expect(isNoBgTint(resolveBlockCardTint(&rec, .running, &cfg)));
    setCmd(&rec, "psql mydb", 130);
    try std.testing.expect(isNoBgTint(resolveBlockCardTint(&rec, .failed, &cfg)));
    setCmd(&rec, "gdb ./app", 0);
    try std.testing.expect(isNoBgTint(resolveBlockCardTint(&rec, .ok, &cfg)));

    const no_bg_list = [_]core.config.Config.BlockText{
        core.config.Config.BlockText.fromSlice("mycli"),
    };
    var nobg_cfg = cfg;
    nobg_cfg.no_bg = &no_bg_list;
    setCmd(&rec, "mycli run", 0);
    try std.testing.expect(isNoBgTint(resolveBlockCardTint(&rec, .ok, &nobg_cfg)));
}
