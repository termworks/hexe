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

// `[ 󰆍 | 󰆏 ]──` = 11 cells total:
//  0:'[' 1:' ' 2:cmd_icon 3:' ' 4:'|' 5:' ' 6:out_icon 7:' ' 8:']' 9:'─' 10:'─'
pub const WIDGET_WIDTH: usize = 11;
const ICON_CMD = "\u{f018d}"; // nf-md-console
const ICON_OUT = "\u{f018f}"; // nf-md-content_copy
const ICON_OK = "✓";

pub const HitButton = struct {
    kind: CopyButtonKind,
    block_seq: u32,
    row_y: u16,
};

pub fn bgForRow(_: RowBlockInfo) ?vaxis.Color {
    return null;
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

fn fadedIconStyle(kind: RowKind, hovered: bool, copied: bool) vaxis.Style {
    if (copied) {
        return .{
            .fg = .{ .index = 1 },
            .bg = .default,
            .bold = true,
        };
    }
    if (hovered) {
        return .{
            .fg = if (kind == .failed) .{ .rgb = .{ 243, 139, 168 } } else .{ .index = 1 },
            .bg = .default,
        };
    }
    return .{
        .fg = borderColor(kind) orelse .{ .index = 238 },
        .bg = .default,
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

/// Normalize leading/bracket transcript hyphens (`---[ cmd ]---`):
/// in plain ANSI mode turns them into solid `─`, in glass mode clears them to clean spaces.
fn normalizeTranscriptRuleVaxis(
    win: vaxis.Window,
    y: u16,
    raw_cells: []const pagepkg.Cell,
    fill_from: usize,
    bfg: vaxis.Color,
    glass_blocks: bool,
) void {
    const limit = @min(@min(fill_from, raw_cells.len), win.width);
    const st: vaxis.Style = .{ .fg = bfg, .bg = .default };
    const blank: vaxis.Style = .{ .bg = .default };
    const lead_glyph: []const u8 = if (glass_blocks) " " else "─";
    const lead_style: vaxis.Style = if (glass_blocks) blank else st;

    var i: usize = 0;
    while (i < limit and (raw_cells[i].codepoint() == '-' or raw_cells[i].codepoint() == 0x2500)) : (i += 1) {
        writeCellGlyph(win, i, y, lead_glyph, lead_style);
    }
    if (i > 0 and i < limit and raw_cells[i].codepoint() == '[') {
        writeCellGlyph(win, i, y, "[", st);
        var k: usize = limit;
        while (k > i + 1) {
            k -= 1;
            const cp = raw_cells[k].codepoint();
            if (cp == '-' or cp == 0x2500) {
                writeCellGlyph(win, k, y, lead_glyph, lead_style);
            } else if (cp == ']') {
                writeCellGlyph(win, k, y, "]", st);
                break;
            } else {
                break;
            }
        }
    }
}

fn fillBlankVaxis(win: vaxis.Window, x0: usize, x1: usize, y: u16) void {
    const end = @min(x1, win.width);
    if (x0 >= end) return;
    const blank: vaxis.Style = .{ .bg = .default };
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
    glass_blocks: bool,
) void {
    const bfg = borderColor(kind) orelse return;
    const bstyle: vaxis.Style = .{ .fg = bfg, .bg = .default };
    const blank: vaxis.Style = .{ .bg = .default };

    const cmd_hov = blocks.isHovered(block_seq, .cmd);
    const cmd_cop = blocks.isCopiedActive(block_seq, .cmd, now_ms);
    const out_hov = blocks.isHovered(block_seq, .out);
    const out_cop = blocks.isCopiedActive(block_seq, .out, now_ms);

    writeCellGlyph(win, group_x + 0, y, "[", bstyle);
    writeCellGlyph(win, group_x + 1, y, " ", blank);
    writeCellGlyph(win, group_x + 2, y, if (cmd_cop) ICON_OK else ICON_CMD, fadedIconStyle(kind, cmd_hov, cmd_cop));
    writeCellGlyph(win, group_x + 3, y, " ", blank);
    writeCellGlyph(win, group_x + 4, y, "|", bstyle);
    writeCellGlyph(win, group_x + 5, y, " ", blank);
    writeCellGlyph(win, group_x + 6, y, if (out_cop) ICON_OK else ICON_OUT, fadedIconStyle(kind, out_hov, out_cop));
    writeCellGlyph(win, group_x + 7, y, " ", blank);
    writeCellGlyph(win, group_x + 8, y, "]", bstyle);
    if (glass_blocks) {
        writeCellGlyph(win, group_x + 9, y, " ", blank);
        writeCellGlyph(win, group_x + 10, y, " ", blank);
    } else {
        writeCellGlyph(win, group_x + 9, y, "─", bstyle);
        writeCellGlyph(win, group_x + 10, y, "─", bstyle);
    }
}

/// Draw consistent solid box header rule + faded `[ 󰆍 | 󰆏 ]──` buttons or bottom border (vaxis).
pub fn drawBlockRowVaxis(
    win: vaxis.Window,
    y: u16,
    cols: usize,
    is_scrolled: bool,
    glass_blocks: bool,
    raw_cells: []const pagepkg.Cell,
    info: RowBlockInfo,
    blocks: *const core.blocks.BlockTracker,
    now_ms: i64,
    _: std.mem.Allocator,
) void {
    const bfg = borderColorForInfo(info) orelse return;

    if (info.is_top_border or info.is_bottom_border) {
        if (!glass_blocks) fillRuleVaxis(win, 0, cols, y, bfg);
        return;
    }

    if (info.is_start) {
        if (computeHeaderLayout(raw_cells, cols, y, is_scrolled, info)) |lay| {
            normalizeTranscriptRuleVaxis(win, y, raw_cells, lay.fill_from, bfg, glass_blocks);
            if (glass_blocks) {
                fillBlankVaxis(win, lay.fill_from, lay.group_x, y);
            } else {
                fillRuleVaxis(win, lay.fill_from, lay.group_x, y, bfg);
            }
            drawCopyGroupVaxis(win, y, lay.group_x, info.kind, info.block_seq, blocks, now_ms, glass_blocks);
            if (lay.target_end < cols) {
                if (glass_blocks) {
                    fillBlankVaxis(win, lay.target_end, cols, y);
                } else {
                    fillRuleVaxis(win, lay.target_end, cols, y, bfg);
                }
            }
        } else {
            normalizeTranscriptRuleVaxis(win, y, raw_cells, cols, bfg, glass_blocks);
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

/// Draw the left and right rounded box walls (`╭ │ ╰`, `╮ │ ╯`) in the pane's exterior margin gutters.
pub fn drawBlockFrameVaxis(
    root: vaxis.Window,
    pane_x: u16,
    pane_y: u16,
    pane_w: u16,
    left_margin: u16,
    right_margin: u16,
    vblocks: core.blocks.ViewportBlocks,
    occluders: anytype,
) void {
    if (!vblocks.enabled) return;
    if (left_margin == 0 and right_margin == 0) return;

    for (0..vblocks.row_count) |yi| {
        const sy = pane_y +| @as(u16, @intCast(yi));
        if (sy >= root.height) break;

        const info: RowBlockInfo = if (yi == 0 and vblocks.sticky != null)
            .{
                .kind = vblocks.sticky.?.kind,
                .block_seq = vblocks.sticky.?.block_seq,
                .is_start = true,
                .has_output = true,
            }
        else
            vblocks.rows[yi];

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

/// Draw a bordered 1-row sticky block header on row 0 when scrolled mid-block (vaxis).
pub fn drawStickyHeaderVaxis(
    win: vaxis.Window,
    cols: usize,
    is_scrolled: bool,
    sticky: StickyHeader,
    blocks: *const core.blocks.BlockTracker,
    now_ms: i64,
    arena: std.mem.Allocator,
) void {
    const bfg = borderColor(sticky.kind) orelse return;
    const lay = computeStickyLayout(cols, is_scrolled) orelse return;
    if (win.height == 0) return;

    for (0..@min(cols, win.width)) |x| {
        win.writeCell(@intCast(x), 0, .{
            .char = .{ .grapheme = " ", .width = 1 },
            .style = .{ .bg = .default },
        });
    }

    const bstyle: vaxis.Style = .{ .fg = bfg, .bg = .default };
    const cmd_style: vaxis.Style = .{ .fg = .{ .index = 15 }, .bg = .default, .bold = true };

    // Format consistently as `───[ ▴ <cmd> ]─────────[ 󰆍 | 󰆏 ]──`
    fillRuleVaxis(win, 0, 3, 0, bfg);
    writeCellGlyph(win, 3, 0, "[", bstyle);
    writeCellGlyph(win, 4, 0, " ", .{ .bg = .default });
    writeCellGlyph(win, 5, 0, "▴", bstyle);
    writeCellGlyph(win, 6, 0, " ", .{ .bg = .default });

    const cmd_limit = if (lay.group_x > 9) lay.group_x - 2 else lay.group_x;
    const cmd = sticky.cmd();
    var after_cmd: usize = 7;
    if (cmd.len > 0 and cmd_limit > 7) {
        const shown_cols = @min(displayCols(cmd), cmd_limit - 7);
        writeUtf8Vaxis(win, 7, 0, cmd_limit, cmd, cmd_style, arena);
        after_cmd = 7 + shown_cols;
    }
    if (after_cmd + 2 <= lay.group_x) {
        writeCellGlyph(win, after_cmd, 0, " ", .{ .bg = .default });
        writeCellGlyph(win, after_cmd + 1, 0, "]", bstyle);
        after_cmd += 2;
    }

    if (after_cmd < lay.group_x) {
        fillRuleVaxis(win, after_cmd, lay.group_x, 0, bfg);
    }
    drawCopyGroupVaxis(win, 0, lay.group_x, sticky.kind, sticky.block_seq, blocks, now_ms, false);
    if (lay.target_end < cols) {
        fillRuleVaxis(win, lay.target_end, cols, 0, bfg);
    }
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
    glass_blocks: bool,
) void {
    const bfg = borderColor(kind) orelse return;
    const bstyle: vaxis.Style = .{ .fg = bfg };
    const cmd_hov = blocks.isHovered(block_seq, .cmd);
    const cmd_cop = blocks.isCopiedActive(block_seq, .cmd, now_ms);
    const out_hov = blocks.isHovered(block_seq, .out);
    const out_cop = blocks.isCopiedActive(block_seq, .out, now_ms);

    appendAnsiStyledText(out, alloc, yi, group_x + 0, bstyle, "[ ");
    appendAnsiStyledText(out, alloc, yi, group_x + 2, fadedIconStyle(kind, cmd_hov, cmd_cop), if (cmd_cop) ICON_OK else ICON_CMD);
    appendAnsiStyledText(out, alloc, yi, group_x + 3, bstyle, " | ");
    appendAnsiStyledText(out, alloc, yi, group_x + 6, fadedIconStyle(kind, out_hov, out_cop), if (out_cop) ICON_OK else ICON_OUT);
    appendAnsiStyledText(out, alloc, yi, group_x + 7, bstyle, if (glass_blocks) " ]  " else " ]──");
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

/// Stage OSC 44200/44600 glass cards (`role=card`) and sticky glass header (`role=header`) for a pane's visible blocks.
pub fn stagePaneBlockLayers(
    status_layers: *@import("status_layers.zig").StatusLayerState,
    allocator: std.mem.Allocator,
    pane: *Pane,
    parent_slice: []const u8,
    card_z: i32,
    sticky_z: i32,
) void {
    if (pane.vt.inAltScreen() or pane.vt.blocks.count == 0 or pane.width == 0 or pane.height == 0) return;
    const rs = pane.getRenderState() catch return;
    const row_slice = rs.row_data.slice();
    const available_rows = @min(@as(usize, pane.height), row_slice.len);
    if (available_rows == 0) return;

    const now_ms = core.compat.milliTimestamp();
    const vblocks = core.blocks.analyzeViewport(&pane.vt, row_slice.items(.pin), available_rows, now_ms);
    if (!vblocks.enabled) return;

    var card_idx: usize = 0;
    var r: usize = 0;
    while (r < vblocks.row_count and card_idx < 12) {
        const info = vblocks.rows[r];
        if ((info.kind != .ok and info.kind != .failed and info.kind != .running) or info.is_bottom_border) {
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
                nxt.is_start or nxt.is_bottom_border or nxt.block_seq != bseq)
            {
                break;
            }
            bend += 1;
        }

        const bg_tok: []const u8 = switch (bkind) {
            .failed => "#d4465c",
            else => "",
        };
        const panel_a: u8 = switch (bkind) {
            .failed => 14,
            .running => 36,
            else => 46,
        };
        var nbuf: [32]u8 = undefined;
        const lname = std.fmt.bufPrint(&nbuf, "hexe.blk.{s}.{d}", .{ pane.uuid[0..6], card_idx }) catch "hexe.blk";
        status_layers.stageBlockCard(
            lname,
            parent_slice,
            card_z,
            pane.x,
            pane.y +| @as(u16, @intCast(bstart)),
            pane.width,
            @intCast(bend - bstart + 1),
            bg_tok,
            panel_a,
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
            pane.width,
            @intCast(pend - ps + 1),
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

            const sborder: []const u8 = if (sticky.kind == .failed) "#e05568" else "p1";
            const sborder_a: u8 = if (sticky.kind == .failed) 48 else 26;
            var snbuf: [32]u8 = undefined;
            const sname = std.fmt.bufPrint(&snbuf, "hexe.sticky.{s}", .{pane.uuid[0..6]}) catch "hexe.sticky";
            status_layers.stageStickyGlassHeader(
                sname,
                parent_slice,
                sticky_z,
                pane.x,
                pane.y,
                pane.width,
                sborder,
                sborder_a,
                ansi.items,
            );
        }
    }
}

fn hitTestGroup(local_x: u16, group_x: usize, block_seq: u32, row_y: u16) ?HitButton {
    if (local_x >= group_x + 1 and local_x < group_x + 4) {
        return .{ .kind = .cmd, .block_seq = block_seq, .row_y = row_y };
    }
    if (local_x >= group_x + 5 and local_x < group_x + 8) {
        return .{ .kind = .out, .block_seq = block_seq, .row_y = row_y };
    }
    return null;
}

/// Hit-test pane-local coordinates `(local_x, local_y)` against visible `[ 󰆍 | 󰆏 ]` copy buttons.
pub fn hitTestButton(pane: *Pane, local_x: u16, local_y: u16, now_ms: i64) ?HitButton {
    if (pane.vt.inAltScreen() or pane.vt.blocks.count == 0) return null;
    if (local_x >= pane.width or local_y >= pane.height) return null;
    const rs = pane.getRenderState() catch return null;
    const row_slice = rs.row_data.slice();
    const available_rows = @min(@as(usize, pane.height), row_slice.len);
    if (local_y >= available_rows) return null;

    const cols = @min(@as(usize, pane.width), @as(usize, rs.cols));
    const is_scrolled = pane.isScrolled();
    const vblocks = core.blocks.analyzeViewport(&pane.vt, row_slice.items(.pin), available_rows, now_ms);
    if (!vblocks.enabled) return null;

    if (local_y == 0) {
        if (vblocks.sticky) |sticky| {
            if (computeStickyLayout(cols, is_scrolled)) |lay| {
                return hitTestGroup(local_x, lay.group_x, sticky.block_seq, 0);
            }
            return null;
        }
    }

    const yi: usize = local_y;
    const info = vblocks.rows[yi];
    if (!info.is_start) return null;
    const raw_cells = row_slice.items(.cells)[yi].slice().items(.raw);
    if (computeHeaderLayout(raw_cells, cols, yi, is_scrolled, info)) |lay| {
        return hitTestGroup(local_x, lay.group_x, info.block_seq, local_y);
    }
    return null;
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
