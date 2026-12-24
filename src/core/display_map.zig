const std = @import("std");
const ghostty = @import("ghostty-vt");
const blocks_mod = @import("blocks.zig");
const vt_mod = @import("vt.zig");

pub const MAX_DISPLAY_ROWS: usize = 256;

pub const DisplayRowKind = enum(u8) {
    buffer,
    virtual_divider,
    virtual_spacer,
};

pub const DisplayRow = struct {
    kind: DisplayRowKind = .buffer,
    pin: ?ghostty.PageList.Pin = null,
    block: blocks_mod.RowBlockInfo = .{},
    rs_row_idx: ?usize = null,
};

pub const DisplayView = struct {
    projected: bool = false,
    blocks_enabled: bool = false,
    rows: [MAX_DISPLAY_ROWS]DisplayRow = @splat(.{}),
    row_count: usize = 0,
    has_above: bool = false,
    has_below: bool = false,
    max_scroll_offset: usize = 0,
    cursor_display_y: ?u16 = null,
    cursor_x: u16 = 0,
    sticky: ?blocks_mod.StickyHeader = null,
    sig: u64 = 0,

    pub fn pinAt(self: *const DisplayView, local_y: usize) ?ghostty.PageList.Pin {
        if (local_y >= self.row_count) return null;
        return self.rows[local_y].pin;
    }

    pub fn displayYForPin(self: *const DisplayView, target: ghostty.PageList.Pin) ?u16 {
        for (0..self.row_count) |i| {
            if (self.rows[i].kind != .buffer) continue;
            if (self.rows[i].pin) |p| {
                if (p.node == target.node and p.y == target.y) return @intCast(i);
            }
        }
        return null;
    }
};

pub const RowCells = struct {
    raw: []const ghostty.page.Cell = &.{},
    styles: []const ghostty.Style = &.{},
    graphemes: []const []const u21 = &.{},
};

/// Extract raw cells, styles, and graphemes for one DisplayRow.
/// Uses zero-copy RenderState slices on the fast path, and decompressing PageList
/// pin accessors when the row was pulled from scrollback above RenderState.
pub fn snapshotRow(
    arena: std.mem.Allocator,
    row: DisplayRow,
    rs: *const ghostty.RenderState,
    cols: usize,
) RowCells {
    if (row.kind != .buffer) return .{};
    if (row.rs_row_idx) |ri| {
        const rs_rows = rs.row_data.slice();
        if (ri < rs_rows.len) {
            const cs = rs_rows.items(.cells)[ri].slice();
            return .{
                .raw = cs.items(.raw),
                .styles = cs.items(.style),
                .graphemes = cs.items(.grapheme),
            };
        }
    }
    const pin = row.pin orelse return .{};
    const raw_all = pin.cells(.all);
    const n = @min(cols, raw_all.len);
    if (n == 0) return .{};

    const styles = arena.alloc(ghostty.Style, n) catch return .{};
    const graphemes = arena.alloc([]const u21, n) catch return .{};
    for (0..n) |i| {
        const cell = &raw_all[i];
        styles[i] = if (cell.style_id != 0) pin.style(cell) else .{};
        graphemes[i] = if (cell.hasGrapheme()) (pin.grapheme(cell) orelse &.{}) else &.{};
    }
    return .{
        .raw = raw_all[0..n],
        .styles = styles,
        .graphemes = graphemes,
    };
}

fn pinEq(a: ghostty.PageList.Pin, b: ghostty.PageList.Pin) bool {
    return a.node == b.node and a.y == b.y;
}

fn isBlockKind(kind: blocks_mod.RowKind) bool {
    return kind == .ok or kind == .failed or kind == .running;
}

fn recordKind(rec: *const blocks_mod.BlockRecord) blocks_mod.RowKind {
    if (rec.running) return .running;
    if (!rec.finished) return .active_prompt;
    if (rec.exit_code) |code| {
        if (code != 0) return .failed;
    }
    return .ok;
}

fn findRenderStateRow(row_pins: []const ghostty.PageList.Pin, pin: ghostty.PageList.Pin) ?usize {
    for (row_pins, 0..) |rp, idx| {
        if (pinEq(rp, pin)) return idx;
    }
    return null;
}

fn isRowBlankDisplay(drow: DisplayRow) bool {
    if (drow.kind != .buffer) return true;
    const p = drow.pin orelse return true;
    return blocks_mod.rowIsBlank(p);
}

/// Build the canonical visual row projection for `vt`.
/// Fast-paths 1:1 to RenderState when alt-screen is active or no blocks are folded
/// and visual scroll is at 0.
pub fn buildDisplayView(
    vt: *vt_mod.VT,
    row_pins: []const ghostty.PageList.Pin,
    available_rows: usize,
    now_ms: i64,
    block_gap: u8,
) DisplayView {
    var out: DisplayView = .{};
    const height = @min(available_rows, MAX_DISPLAY_ROWS);
    if (height == 0) return out;

    const screen = vt.terminal.screens.active;
    const cur_x: u16 = screen.cursor.x;
    out.cursor_x = cur_x;

    // Alt-screen or no OSC 133 blocks: 1:1 fast pass-through.
    if (vt.inAltScreen() or vt.blocks.count == 0 or !screen.semantic_prompt.seen) {
        const n = @min(height, row_pins.len);
        for (0..n) |i| {
            out.rows[i] = .{
                .kind = .buffer,
                .pin = row_pins[i],
                .rs_row_idx = i,
            };
        }
        out.row_count = n;
        out.has_below = !screen.viewportIsBottom();
        if (screen.viewportIsBottom() and screen.cursor.y < n) {
            out.cursor_display_y = screen.cursor.y;
        }
        return out;
    }

    const want_projected = vt.blocks.hasAnyFolded() or vt.visual_scroll_offset > 0;
    if (!want_projected) {
        const vblocks = vt.getViewportBlocks(row_pins, height, now_ms);
        const n = @min(height, row_pins.len);
        for (0..n) |i| {
            out.rows[i] = .{
                .kind = .buffer,
                .pin = row_pins[i],
                .block = if (vblocks.enabled and i < vblocks.row_count) vblocks.rows[i] else .{},
                .rs_row_idx = i,
            };
        }
        out.blocks_enabled = vblocks.enabled;
        out.row_count = n;
        out.has_above = vblocks.has_above;
        out.has_below = !screen.viewportIsBottom();
        out.sticky = vblocks.sticky;
        out.sig = vblocks.sig;
        if (screen.viewportIsBottom() and screen.cursor.y < n) {
            out.cursor_display_y = screen.cursor.y;
        }
        return out;
    }

    // Projected path: walk Ghostty PageList upward from live bottom, skipping
    // hidden body rows of folded blocks and inserting clean inter-block gaps.
    vt.blocks.refreshRunningOutputLines(screen);

    const active_rows: usize = screen.pages.rows;
    if (active_rows == 0) return out;
    const cur_y: usize = @min(@as(usize, screen.cursor.y), active_rows - 1);

    const clear_floor_y: ?u32 = blk: {
        const fp = vt.blocks.validClearFloorPin() orelse break :blk null;
        const pt = screen.pages.pointFromPin(.screen, fp) orelse break :blk null;
        break :blk pt.screen.y;
    };
    const active_top_y: u32 = blk: {
        const tp = screen.pages.pin(.{ .active = .{ .x = 0, .y = 0 } }) orelse break :blk 0;
        const pt = screen.pages.pointFromPin(.screen, tp) orelse break :blk 0;
        break :blk pt.screen.y;
    };
    const has_live_scrollback = active_top_y > 0 and (clear_floor_y == null or clear_floor_y.? < active_top_y);

    // Match Ghostty's exact viewport bottom on full screens (zero vertical shift
    // on fold/unfold); on partial/cleared screens stop at the lowest live row.
    var bottom_y: usize = if (has_live_scrollback) active_rows - 1 else cur_y;
    if (bottom_y + 1 < active_rows) {
        if (vt.blocks.fromNewest(0)) |newest| {
            if (!newest.running and !newest.finished and newest.framed) {
                bottom_y = @min(active_rows - 1, cur_y + 1);
            }
        }
        var scan_y: usize = active_rows;
        while (scan_y > bottom_y + 1) {
            scan_y -= 1;
            if (screen.pages.pin(.{ .active = .{ .x = 0, .y = @intCast(scan_y) } })) |p| {
                if (!blocks_mod.rowIsBlank(p)) {
                    bottom_y = scan_y;
                    break;
                }
            }
        }
    }

    const start_pin = screen.pages.pin(.{ .active = .{ .x = 0, .y = @intCast(bottom_y) } }) orelse return out;
    const cursor_pin = screen.pages.pin(.{ .active = .{ .x = 0, .y = screen.cursor.y } });

    var prompts_below: usize = 0;
    {
        var down = start_pin.rowIterator(.right_down, null);
        _ = down.next();
        while (down.next()) |p| {
            if (p.rowAndCell().row.semantic_prompt == .prompt) prompts_below += 1;
        }
    }

    const gap_rows: usize = @min(@as(usize, block_gap), 2);
    // 1 visual row of separation between cards requires 2 blank buffer rows:
    // 1 for the upper card's bottom half-cap (+50% / ▀▀▀) and 1 for the lower
    // card's top half-cap (-50% / ▄▄▄), matching unfolded OSC 133 blocks 1:1.
    const spacer_rows: usize = if (gap_rows == 0) 0 else gap_rows + 1;

    var skip_count: usize = vt.visual_scroll_offset;
    var collected: [MAX_DISPLAY_ROWS]DisplayRow = @splat(.{});
    var collected_len: usize = 0;
    var emitted_total: usize = 0;
    var saw_content_above = false;

    const emitRow = struct {
        fn push(
            drow: DisplayRow,
            skip: usize,
            want: usize,
            emitted: *usize,
            buf: *[MAX_DISPLAY_ROWS]DisplayRow,
            len: *usize,
            above: *bool,
        ) void {
            const idx = emitted.*;
            emitted.* += 1;
            if (idx < skip) return;
            const slot = idx - skip;
            if (slot < want) {
                buf[slot] = drow;
                len.* = slot + 1;
            } else if (!isRowBlankDisplay(drow)) {
                above.* = true;
            }
        }
    }.push;

    var pass: u8 = 0;
    while (pass < 2) : (pass += 1) {
        collected_len = 0;
        emitted_total = 0;
        saw_content_above = false;

        var cur_pin: ?ghostty.PageList.Pin = start_pin;
        var idx_from_newest: usize = prompts_below;
        var last_emitted_seq: u32 = 0;
        var trailing_blanks: usize = 0;
        var guard_steps: usize = 0;
        const max_steps: usize = 100_000;

        while (cur_pin) |pin| {
            guard_steps += 1;
            if (guard_steps > max_steps) break;

            // At live bottom (`skip_count == 0`), never pull pre-`clear` scrollback onto a cleared screen.
            if (skip_count == 0) {
                if (clear_floor_y) |cfy| {
                    if (screen.pages.pointFromPin(.screen, pin)) |pt| {
                        if (pt.screen.y < cfy) {
                            saw_content_above = true;
                            break;
                        }
                    }
                }
            }

            // Once we have filled the viewport and confirmed overflow above, stop walking
            // unless we also need an accurate max_scroll_offset while scrolled.
            if (collected_len >= height and saw_content_above and skip_count == 0) break;

            const is_prompt = pin.rowAndCell().row.semantic_prompt == .prompt;
            var rec_opt: ?*const blocks_mod.BlockRecord = null;
            if (is_prompt) {
                if (vt.blocks.findByPromptPin(pin)) |matched| {
                    rec_opt = matched;
                    const limit = @min(vt.blocks.count, blocks_mod.MAX_BLOCKS);
                    for (0..limit) |bi| {
                        if (vt.blocks.fromNewest(bi)) |cand| {
                            if (cand.seq == matched.seq) {
                                idx_from_newest = bi;
                                break;
                            }
                        }
                    }
                } else {
                    rec_opt = vt.blocks.fromNewest(idx_from_newest);
                }
            } else {
                rec_opt = vt.blocks.fromNewest(idx_from_newest);
            }

            // If this non-prompt row belongs to a folded block, jump straight to its prompt header!
            if (!is_prompt) {
                if (rec_opt) |rec| {
                    if (rec.folded and rec.canFold()) {
                        if (rec.validPromptPin()) |pp| {
                            const pp_above = blk: {
                                if (pinEq(pp, pin)) break :blk false;
                                const pt_pp = screen.pages.pointFromPin(.screen, pp) orelse break :blk false;
                                const pt_cur = screen.pages.pointFromPin(.screen, pin) orelse break :blk false;
                                break :blk pt_pp.screen.y < pt_cur.screen.y;
                            };
                            if (pp_above) {
                                if (spacer_rows > trailing_blanks and last_emitted_seq != 0 and last_emitted_seq != rec.seq) {
                                    const need = spacer_rows - trailing_blanks;
                                    for (0..need) |_| {
                                        emitRow(.{ .kind = .virtual_spacer }, skip_count, height, &emitted_total, &collected, &collected_len, &saw_content_above);
                                    }
                                    trailing_blanks = spacer_rows;
                                }
                                cur_pin = pp;
                                continue;
                            }
                        }
                        cur_pin = pin.up(1);
                        continue;
                    }
                }
            }

            // Build RowBlockInfo for this buffer row.
            var info: blocks_mod.RowBlockInfo = .{};
            if (rec_opt) |rec| {
                const kind = recordKind(rec);
                const dur = rec.durationMs(now_ms);
                const parity: u1 = @truncate(vt.blocks.count -| 1 -| idx_from_newest);
                const framed = kind == .active_prompt and rec.framed;
                const is_folded_hdr = is_prompt and rec.folded and rec.canFold();
                info = .{
                    .kind = kind,
                    .parity = parity,
                    .block_seq = rec.seq,
                    .is_start = is_prompt,
                    .prompt_framed = framed,
                    .folded = is_folded_hdr,
                    .folded_lines = if (is_folded_hdr) rec.output_lines else 0,
                    .exit_code = rec.exit_code,
                    .duration_ms = dur,
                };

                if (is_folded_hdr and spacer_rows > trailing_blanks and last_emitted_seq != 0 and last_emitted_seq != rec.seq) {
                    const need = spacer_rows - trailing_blanks;
                    for (0..need) |_| {
                        emitRow(.{ .kind = .virtual_spacer }, skip_count, height, &emitted_total, &collected, &collected_len, &saw_content_above);
                    }
                    trailing_blanks = spacer_rows;
                }
            }

            const blank_row = blocks_mod.rowIsBlank(pin);
            emitRow(.{
                .kind = .buffer,
                .pin = pin,
                .block = info,
                .rs_row_idx = findRenderStateRow(row_pins, pin),
            }, skip_count, height, &emitted_total, &collected, &collected_len, &saw_content_above);
            if (blank_row and !is_prompt and info.kind != .active_prompt) {
                trailing_blanks += 1;
            } else {
                trailing_blanks = 0;
            }
            if (info.block_seq != 0) last_emitted_seq = info.block_seq;

            if (is_prompt) {
                idx_from_newest += 1;
            }
            cur_pin = pin.up(1);
        }

        const clamped_max = emitted_total -| height;
        if (skip_count > clamped_max) {
            skip_count = clamped_max;
            vt.visual_scroll_offset = clamped_max;
            continue;
        }
        break;
    }

    // Reverse bottom-up collected rows into top-down visual order `out.rows[0..n]`.
    const n = collected_len;
    for (0..n) |i| {
        out.rows[i] = collected[n - 1 - i];
    }
    out.row_count = n;
    out.projected = true;
    out.has_below = skip_count > 0;
    out.has_above = saw_content_above;
    out.max_scroll_offset = emitted_total -| height;

    // Trim trailing completely blank rows at the bottom of unfolded blocks (matching analyzeViewport).
    var j: usize = n;
    while (j > 0) {
        j -= 1;
        if (out.rows[j].kind != .buffer) continue;
        const k = out.rows[j].block.kind;
        const is_framed_prompt = k == .active_prompt and out.rows[j].block.prompt_framed;
        if (!isBlockKind(k) and !is_framed_prompt) continue;
        if (out.rows[j].block.folded) continue;
        if (is_framed_prompt and prompts_below == 0) {
            if (cursor_pin) |cp| {
                if (out.rows[j].pin) |rp| {
                    if (pinEq(rp, cp)) continue;
                }
            }
        }
        const next_is_different = (j + 1 >= n) or
            out.rows[j + 1].kind != .buffer or
            out.rows[j + 1].block.kind == .active_prompt or
            out.rows[j + 1].block.kind == .none or
            out.rows[j + 1].block.is_start;
        if (next_is_different and !out.rows[j].block.is_start and isRowBlankDisplay(out.rows[j])) {
            out.rows[j].block = .{};
        }
    }

    // Annotate block ends, first outputs, dividers, top/bottom border rows, and hash.
    var any_block = false;
    var h = std.hash.Wyhash.init(0xd15b10c);
    var r: usize = 0;
    while (r < n) {
        const bi = out.rows[r].block;
        if (bi.prompt_framed) any_block = true;
        if (!isBlockKind(bi.kind) or bi.is_bottom_border) {
            r += 1;
            continue;
        }
        any_block = true;
        const bstart = r;
        const bseq = bi.block_seq;
        const bkind = bi.kind;

        // Folded block: single header row, no divider, no output rows.
        if (bi.folded) {
            out.rows[bstart].block.is_end = true;
            out.rows[bstart].block.has_output = false;
            out.rows[bstart].block.has_divider_row = false;
            if (bstart > 0 and out.rows[bstart - 1].block.kind == .none and isRowBlankDisplay(out.rows[bstart - 1])) {
                out.rows[bstart - 1].block = .{
                    .kind = bkind,
                    .block_seq = bseq,
                    .is_top_border = true,
                    .folded = true,
                };
                out.rows[bstart].block.has_top_row = true;
            }
            if (bstart + 1 < n and out.rows[bstart + 1].block.kind == .none and isRowBlankDisplay(out.rows[bstart + 1])) {
                out.rows[bstart + 1].block = .{
                    .kind = bkind,
                    .block_seq = bseq,
                    .is_bottom_border = true,
                    .folded = true,
                };
                out.rows[bstart].block.has_bottom_row = true;
                r = bstart + 2;
            } else {
                r = bstart + 1;
            }
            continue;
        }

        var bend = r;
        while (bend + 1 < n and
            isBlockKind(out.rows[bend + 1].block.kind) and
            !out.rows[bend + 1].block.is_start and
            !out.rows[bend + 1].block.is_bottom_border and
            out.rows[bend + 1].block.block_seq == bseq)
        {
            bend += 1;
        }

        out.rows[bend].block.is_end = true;

        const out_begin = if (out.rows[bstart].block.is_start) bstart + 1 else bstart;
        var first_out: ?usize = null;
        if (out_begin <= bend) {
            for (out_begin..bend + 1) |oy| {
                if (!isRowBlankDisplay(out.rows[oy])) {
                    first_out = oy;
                    break;
                }
            }
        }
        if (first_out) |fo| {
            out.rows[fo].block.is_first_output = true;
            for (bstart..bend + 1) |by| out.rows[by].block.has_output = true;
            if (out.rows[bstart].block.is_start and fo > bstart + 1 and isRowBlankDisplay(out.rows[bstart + 1])) {
                out.rows[bstart + 1].block.is_header_divider = true;
                out.rows[bstart].block.has_divider_row = true;
            }
        }

        if (bstart > 0 and out.rows[bstart - 1].block.kind == .none and isRowBlankDisplay(out.rows[bstart - 1])) {
            out.rows[bstart - 1].block = .{
                .kind = bkind,
                .block_seq = bseq,
                .is_top_border = true,
                .has_output = (first_out != null),
                .has_divider_row = out.rows[bstart].block.has_divider_row,
            };
            for (bstart..bend + 1) |by| out.rows[by].block.has_top_row = true;
        }
        if (bend + 1 < n and out.rows[bend + 1].block.kind == .none and isRowBlankDisplay(out.rows[bend + 1])) {
            out.rows[bend + 1].block = .{
                .kind = bkind,
                .block_seq = bseq,
                .is_bottom_border = true,
            };
            for (bstart..bend + 1) |by| out.rows[by].block.has_bottom_row = true;
            r = bend + 2;
        } else {
            r = bend + 1;
        }
    }

    // Frame active `modern` prompt when visible.
    for (0..n) |pr| {
        if (out.rows[pr].block.kind == .active_prompt and out.rows[pr].block.prompt_framed) {
            const pseq = out.rows[pr].block.block_seq;
            var pend = pr;
            while (pend + 1 < n and
                out.rows[pend + 1].block.kind == .active_prompt and
                out.rows[pend + 1].block.prompt_framed and
                out.rows[pend + 1].block.block_seq == pseq)
            {
                pend += 1;
            }
            out.rows[pr].block.is_start = true;
            out.rows[pend].block.is_end = true;
            if (pr > 0 and out.rows[pr - 1].block.kind == .none and isRowBlankDisplay(out.rows[pr - 1])) {
                out.rows[pr - 1].block = .{
                    .kind = .active_prompt,
                    .block_seq = pseq,
                    .prompt_framed = true,
                    .is_top_border = true,
                };
                for (pr..pend + 1) |py| out.rows[py].block.has_top_row = true;
            }
            if (pend + 1 < n and out.rows[pend + 1].block.kind == .none and isRowBlankDisplay(out.rows[pend + 1])) {
                out.rows[pend + 1].block = .{
                    .kind = .active_prompt,
                    .block_seq = pseq,
                    .prompt_framed = true,
                    .is_bottom_border = true,
                };
                for (pr..pend + 1) |py| out.rows[py].block.has_bottom_row = true;
            }
            break;
        }
    }

    // Map cursor pin to its visual row (hidden if inside a folded running block or scrolled off-screen).
    if (cursor_pin) |cp| {
        out.cursor_display_y = out.displayYForPin(cp);
    }

    // Build stable cache signature.
    h.update(std.mem.asBytes(&vt.blocks.fold_gen));
    h.update(std.mem.asBytes(&vt.visual_scroll_offset));
    for (0..n) |i| {
        const b = out.rows[i].block;
        h.update(&[_]u8{
            @intFromEnum(out.rows[i].kind),
            @intFromEnum(b.kind),
            @intFromBool(b.is_start),
            @intFromBool(b.folded),
        });
        h.update(std.mem.asBytes(&b.block_seq));
        h.update(std.mem.asBytes(&b.folded_lines));
    }
    if (out.has_above) h.update(&[_]u8{0x58});
    if (out.has_below) h.update(&[_]u8{0x59});

    out.blocks_enabled = any_block;
    out.sig = h.final();
    return out;
}

fn testRowText(arena: std.mem.Allocator, row: DisplayRow, rs: *const ghostty.RenderState, cols: usize) ![]const u8 {
    const rc = snapshotRow(arena, row, rs, cols);
    var out: std.ArrayList(u8) = .empty;
    for (rc.raw) |cell| {
        const cp = cell.codepoint();
        if (cp == 0) {
            try out.append(arena, ' ');
        } else {
            var enc: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &enc) catch continue;
            try out.appendSlice(arena, enc[0..n]);
        }
    }
    return std.mem.trimEnd(u8, out.items, " ");
}

fn testEmitBlock(vt: *vt_mod.VT, cmd: []const u8, lines: usize, prefix: []const u8, a_opts: []const u8, c_opts: []const u8, exit_code: i32) !void {
    var buf: [256]u8 = undefined;
    const hdr = try std.fmt.bufPrint(&buf, "\x1b]133;A{s}\x1b\\[ {s} ]\x1b]133;B\x1b\\\x1b]133;C{s}\x1b\\\r\n", .{ a_opts, cmd, c_opts });
    try vt.feed(hdr);
    for (1..lines + 1) |i| {
        const line = try std.fmt.bufPrint(&buf, "{s} {d}\r\n", .{ prefix, i });
        try vt.feed(line);
    }
    const end = try std.fmt.bufPrint(&buf, "\x1b]133;D;{d}\x1b\\", .{exit_code});
    try vt.feed(end);
}

test "DisplayView: folding large block pulls earlier scrollback down and shifts cursor" {
    const alloc = std.testing.allocator;
    var vt: vt_mod.VT = undefined;
    try vt.init(alloc, 80, 12);
    defer vt.deinit();
    vt.enableSemanticTracking();

    try testEmitBlock(&vt, "echo early", 2, "EARLY_ROW", "", "", 0);
    try testEmitBlock(&vt, "seq 1 30", 30, "BIG_ROW", "", "", 0);
    try vt.feed("\x1b]133;A\x1b\\prompt> \x1b]133;B\x1b\\");

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    // Unfolded: 1:1 fast pass-through; EARLY_ROW is off-screen in scrollback.
    const rs1 = try vt.getRenderState();
    const dv1 = vt.getDisplayView(rs1.row_data.slice().items(.pin), 12, 1000, 1);
    try std.testing.expect(!dv1.projected);
    try std.testing.expect(dv1.cursor_display_y != null);
    var found_early_unfolded = false;
    for (0..dv1.row_count) |i| {
        const txt = try testRowText(arena.allocator(), dv1.rows[i], rs1, 80);
        if (std.mem.indexOf(u8, txt, "EARLY_ROW") != null) found_early_unfolded = true;
    }
    try std.testing.expect(!found_early_unfolded);

    // Fold the 30-line block: EARLY_ROW pulls down into the viewport and big block collapses to 1 row.
    const big_rec = vt.blocks.fromNewest(1).?;
    try std.testing.expectEqual(@as(u32, 30), big_rec.output_lines);
    try std.testing.expect(vt.blocks.toggleFold(big_rec.seq));
    vt.invalidateDisplayView();

    const rs2 = try vt.getRenderState();
    const dv2 = vt.getDisplayView(rs2.row_data.slice().items(.pin), 12, 1000, 1);
    try std.testing.expect(dv2.projected);
    try std.testing.expect(dv2.cursor_display_y != null);

    var found_early_folded = false;
    var found_big_body = false;
    var found_folded_hdr = false;
    for (0..dv2.row_count) |i| {
        const drow = dv2.rows[i];
        if (drow.block.folded and drow.block.is_start and drow.block.block_seq == big_rec.seq) {
            found_folded_hdr = true;
            try std.testing.expectEqual(@as(u32, 30), drow.block.folded_lines);
        }
        const txt = try testRowText(arena.allocator(), drow, rs2, 80);
        if (std.mem.indexOf(u8, txt, "EARLY_ROW") != null) found_early_folded = true;
        if (std.mem.indexOf(u8, txt, "BIG_ROW") != null) found_big_body = true;
    }
    try std.testing.expect(found_folded_hdr);
    try std.testing.expect(found_early_folded);
    try std.testing.expect(!found_big_body);

    // Cursor maps onto the prompt row.
    const cur_txt = try testRowText(arena.allocator(), dv2.rows[dv2.cursor_display_y.?], rs2, 80);
    try std.testing.expect(std.mem.indexOf(u8, cur_txt, "prompt>") != null);
}

test "DisplayView: TrackedPin lifecycle across 320 blocks, RIS reset, and reinit has zero leaks" {
    const alloc = std.testing.allocator;
    var vt: vt_mod.VT = undefined;
    try vt.init(alloc, 80, 16);
    defer vt.deinit();
    vt.enableSemanticTracking();

    for (0..320) |i| {
        var cmd_buf: [32]u8 = undefined;
        const cmd = try std.fmt.bufPrint(&cmd_buf, "cmd_{d}", .{i});
        try testEmitBlock(&vt, cmd, 2, "out", "", "", 0);
    }
    const pri = vt.terminal.screens.get(.primary).?;
    try std.testing.expect(pri.pages.tracked_pins.count() <= blocks_mod.MAX_BLOCKS + 4);

    // RIS resets terminal and clears tracked pins cleanly.
    try vt.feed("\x1bc");
    try std.testing.expectEqual(@as(usize, 0), vt.blocks.count);

    // Emit more blocks, fold one, then reinit.
    try testEmitBlock(&vt, "after_ris", 5, "row", "", "", 0);
    try std.testing.expect(vt.blocks.foldAll());
    try vt.reinit(80, 16);
    try std.testing.expectEqual(@as(usize, 0), vt.blocks.count);
}

test "DisplayView: LZ4 scrollback compression + fold pull-down decompresses cleanly" {
    const alloc = std.testing.allocator;
    var vt: vt_mod.VT = undefined;
    try vt.init(alloc, 80, 12);
    defer vt.deinit();
    vt.enableSemanticTracking();

    // Push enough lines to span multiple Ghostty pages so compress(.full) actually compresses scrollback.
    try testEmitBlock(&vt, "seed_ancient", 180, "ANCIENT", "", "", 0);
    try testEmitBlock(&vt, "early_mark", 3, "LZ4_SURVIVOR", "", "", 0);
    try testEmitBlock(&vt, "huge_latest", 80, "HIDDEN_HUGE", "", "", 0);
    try vt.feed("\x1b]133;A\x1b\\ok> \x1b]133;B\x1b\\");

    const screen = vt.terminal.screens.active;
    _ = screen.pages.compress(.full);

    // Fold huge_latest -> pulls LZ4_SURVIVOR (potentially from a compressed page) into viewport.
    const huge = vt.blocks.fromNewest(1).?;
    try std.testing.expect(vt.blocks.toggleFold(huge.seq));
    vt.invalidateDisplayView();

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    const rs = try vt.getRenderState();
    const dv = vt.getDisplayView(rs.row_data.slice().items(.pin), 12, 1000, 1);
    var saw_survivor = false;
    for (0..dv.row_count) |i| {
        const txt = try testRowText(arena.allocator(), dv.rows[i], rs, 80);
        if (std.mem.indexOf(u8, txt, "LZ4_SURVIVOR") != null) saw_survivor = true;
    }
    try std.testing.expect(saw_survivor);
}

test "DisplayView: resize reflow including tiny 1x1 and 5x3 panes with folded blocks" {
    const alloc = std.testing.allocator;
    var vt: vt_mod.VT = undefined;
    try vt.init(alloc, 80, 16);
    defer vt.deinit();
    vt.enableSemanticTracking();

    try testEmitBlock(&vt, "wide_cmd", 12, "abcdefghijklmnopqrstuvwxyz0123456789", "", "", 0);
    try testEmitBlock(&vt, "second_cmd", 6, "short", "", "", 0);
    try vt.feed("\x1b]133;A\x1b\\$ \x1b]133;B\x1b\\");

    try std.testing.expect(vt.blocks.foldAll());
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    const sizes = [_][2]u16{ .{ 20, 8 }, .{ 5, 3 }, .{ 1, 1 }, .{ 10, 5 }, .{ 80, 20 } };
    for (sizes) |sz| {
        try vt.resize(sz[0], sz[1]);
        vt.invalidateDisplayView();
        const rs = try vt.getRenderState();
        const dv = vt.getDisplayView(rs.row_data.slice().items(.pin), sz[1], 1000, 1);
        for (0..dv.row_count) |i| {
            _ = try testRowText(arena.allocator(), dv.rows[i], rs, sz[0]);
        }
    }
}

test "DisplayView: folded running block hides cursor and increments line count while streaming" {
    const alloc = std.testing.allocator;
    var vt: vt_mod.VT = undefined;
    try vt.init(alloc, 80, 12);
    defer vt.deinit();
    vt.enableSemanticTracking();

    try vt.feed("\x1b]133;A\x1b\\[ stream ]\x1b]133;B\x1b\\\x1b]133;C\x1b\\\r\nline 1\r\nline 2\r\n");
    const rec = vt.blocks.fromNewest(0).?;
    try std.testing.expect(rec.running);
    try std.testing.expect(vt.blocks.toggleFold(rec.seq));
    vt.invalidateDisplayView();

    const rs1 = try vt.getRenderState();
    const dv1 = vt.getDisplayView(rs1.row_data.slice().items(.pin), 12, 1000, 1);
    try std.testing.expectEqual(@as(?u16, null), dv1.cursor_display_y);
    try std.testing.expect(rec.output_lines >= 2);

    try vt.feed("line 3\r\nline 4\r\nline 5\r\nline 6\r\n");
    vt.invalidateDisplayView();
    const rs2 = try vt.getRenderState();
    const dv2 = vt.getDisplayView(rs2.row_data.slice().items(.pin), 12, 2000, 1);
    try std.testing.expectEqual(@as(?u16, null), dv2.cursor_display_y);
    try std.testing.expect(rec.output_lines >= 6);

    try vt.feed("\x1b]133;D;0\x1b\\\x1b]133;A\x1b\\next> \x1b]133;B\x1b\\");
    vt.invalidateDisplayView();
    const rs3 = try vt.getRenderState();
    const dv3 = vt.getDisplayView(rs3.row_data.slice().items(.pin), 12, 3000, 1);
    try std.testing.expect(dv3.cursor_display_y != null);
}

test "DisplayView: OSC 133 A/C fold=1 burst and auto_fold_lines" {
    const alloc = std.testing.allocator;
    var vt: vt_mod.VT = undefined;
    try vt.init(alloc, 80, 20);
    defer vt.deinit();
    vt.enableSemanticTracking();

    // Multi-block single-feed burst: normal, A;fold=1, C;fold=1, normal.
    try vt.feed(
        "\x1b]133;A\x1b\\[ b1 ]\x1b]133;B\x1b\\\x1b]133;C\x1b\\\r\nplain1\r\n\x1b]133;D;0\x1b\\" ++
            "\x1b]133;A;fold=1\x1b\\[ b2 ]\x1b]133;B\x1b\\\x1b]133;C\x1b\\\r\nhintA1\r\nhintA2\r\n\x1b]133;D;0\x1b\\" ++
            "\x1b]133;A\x1b\\[ b3 ]\x1b]133;B\x1b\\\x1b]133;C;fold=1\x1b\\\r\nhintC1\r\nhintC2\r\n\x1b]133;D;0\x1b\\" ++
            "\x1b]133;A\x1b\\[ b4 ]\x1b]133;B\x1b\\\x1b]133;C\x1b\\\r\nplain4\r\n\x1b]133;D;0\x1b\\",
    );
    try std.testing.expect(!vt.blocks.fromNewest(3).?.folded);
    try std.testing.expect(vt.blocks.fromNewest(2).?.folded);
    try std.testing.expect(vt.blocks.fromNewest(1).?.folded);
    try std.testing.expect(!vt.blocks.fromNewest(0).?.folded);

    // auto_fold_lines = 5 folds 8-line block but not 2-line block.
    vt.blocks.auto_fold_lines = 5;
    try testEmitBlock(&vt, "small", 2, "s", "", "", 0);
    try std.testing.expect(!vt.blocks.fromNewest(0).?.folded);
    try testEmitBlock(&vt, "large", 8, "l", "", "", 0);
    try std.testing.expect(vt.blocks.fromNewest(0).?.folded);

    // respect_fold_hint = false ignores fold=1.
    vt.blocks.respect_fold_hint = false;
    vt.blocks.auto_fold_lines = 0;
    try testEmitBlock(&vt, "ignored_hint", 3, "h", "", ";fold=1", 0);
    try std.testing.expect(!vt.blocks.fromNewest(0).?.folded);
}

test "DisplayView: visual scrolling across multiple folded blocks clamps cleanly" {
    const alloc = std.testing.allocator;
    var vt: vt_mod.VT = undefined;
    try vt.init(alloc, 80, 10);
    defer vt.deinit();
    vt.enableSemanticTracking();

    for (0..8) |i| {
        var cmd_buf: [24]u8 = undefined;
        const cmd = try std.fmt.bufPrint(&cmd_buf, "blk_{d}", .{i});
        try testEmitBlock(&vt, cmd, 15, "body", "", "", 0);
    }
    try vt.feed("\x1b]133;A\x1b\\$ \x1b]133;B\x1b\\");
    try std.testing.expect(vt.blocks.foldAll());

    const rs = try vt.getRenderState();
    const dv0 = vt.getDisplayView(rs.row_data.slice().items(.pin), 10, 1000, 1);
    try std.testing.expect(!dv0.has_below);
    try std.testing.expect(dv0.has_above);

    // Step visual_scroll_offset up past max and verify stable clamping & no hang.
    vt.visual_scroll_offset = 1000;
    vt.invalidateDisplayView();
    const dv_top = vt.getDisplayView(rs.row_data.slice().items(.pin), 10, 1000, 1);
    const max_off = dv_top.max_scroll_offset;
    try std.testing.expect(max_off > 0);
    try std.testing.expect(dv_top.has_below);

    vt.visual_scroll_offset = max_off;
    vt.invalidateDisplayView();
    const dv_clamped = vt.getDisplayView(rs.row_data.slice().items(.pin), 10, 1000, 1);
    try std.testing.expect(dv_clamped.row_count > 0);
    try std.testing.expect(dv_clamped.has_below);
}

test "DisplayView: clear (ED 2) prevents older folded scrollback from leaking at bottom" {
    const alloc = std.testing.allocator;
    var vt: vt_mod.VT = undefined;
    try vt.init(alloc, 80, 12);
    defer vt.deinit();
    vt.enableSemanticTracking();

    try testEmitBlock(&vt, "pre_clear_big", 20, "PRE_CLEAR_ROW", "", "", 0);
    const old_rec = vt.blocks.fromNewest(0).?;
    try std.testing.expect(vt.blocks.toggleFold(old_rec.seq));

    // User runs `clear` (ED 2 + CUP 1;1) and gets a fresh prompt at row 0.
    try vt.feed("\x1b[2J\x1b[H\x1b]133;A\x1b\\fresh> \x1b]133;B\x1b\\");
    vt.invalidateDisplayView();

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    const rs = try vt.getRenderState();
    const dv = vt.getDisplayView(rs.row_data.slice().items(.pin), 12, 1000, 1);
    var saw_pre_clear = false;
    var saw_fresh = false;
    for (0..dv.row_count) |i| {
        const txt = try testRowText(arena.allocator(), dv.rows[i], rs, 80);
        if (std.mem.indexOf(u8, txt, "pre_clear_big") != null or std.mem.indexOf(u8, txt, "PRE_CLEAR_ROW") != null) {
            saw_pre_clear = true;
        }
        if (std.mem.indexOf(u8, txt, "fresh>") != null) saw_fresh = true;
    }
    try std.testing.expect(saw_fresh);
    try std.testing.expect(!saw_pre_clear);
}

test "DisplayView: overshot visual_scroll_offset after folding clamps cleanly (never blank)" {
    const alloc = std.testing.allocator;
    var vt: vt_mod.VT = undefined;
    try vt.init(alloc, 80, 10);
    defer vt.deinit();
    vt.enableSemanticTracking();

    try testEmitBlock(&vt, "b1", 25, "ROW_A", "", "", 0);
    try testEmitBlock(&vt, "b2", 25, "ROW_B", "", "", 0);
    try vt.feed("\x1b]133;A\x1b\\$ \x1b]133;B\x1b\\");

    // Simulate user scrolled 30 rows up, then folding all blocks so total visual height < 10.
    vt.visual_scroll_offset = 30;
    try std.testing.expect(vt.blocks.foldAll());
    vt.invalidateDisplayView();

    const rs = try vt.getRenderState();
    const dv = vt.getDisplayView(rs.row_data.slice().items(.pin), 10, 1000, 1);
    try std.testing.expect(dv.row_count > 0);
    try std.testing.expectEqual(@as(usize, 0), vt.visual_scroll_offset);
    try std.testing.expect(!dv.has_below);
}

test "DisplayView: alt-screen OSC 133 never corrupts primary-screen BlockTracker" {
    const alloc = std.testing.allocator;
    var vt: vt_mod.VT = undefined;
    try vt.init(alloc, 80, 12);
    defer vt.deinit();
    vt.enableSemanticTracking();

    try testEmitBlock(&vt, "primary_cmd", 5, "PRI", "", "", 0);
    const before_count = vt.blocks.count;
    const before_seq = vt.blocks.fromNewest(0).?.seq;
    try std.testing.expect(vt.blocks.toggleFold(before_seq));

    // Enter alt screen and emit hostile OSC 133 marks.
    try vt.feed("\x1b[?1049h\x1b]133;A\x1b\\[ alt_junk ]\x1b]133;B\x1b\\\x1b]133;C;fold=1\x1b\\\r\nalt\r\n\x1b]133;D;1\x1b\\\x1b[?1049l");

    try std.testing.expectEqual(before_count, vt.blocks.count);
    try std.testing.expectEqual(before_seq, vt.blocks.fromNewest(0).?.seq);
    try std.testing.expect(vt.blocks.fromNewest(0).?.folded);
}

test "DisplayView: 0-output finished blocks cannot fold and gap 0..2 controls spacers" {
    const alloc = std.testing.allocator;
    var vt: vt_mod.VT = undefined;
    try vt.init(alloc, 80, 16);
    defer vt.deinit();
    vt.enableSemanticTracking();

    try testEmitBlock(&vt, "with_out_1", 6, "L1", "", "", 0);
    try testEmitBlock(&vt, "with_out_2", 6, "L2", "", "", 0);
    try testEmitBlock(&vt, "zero_out", 0, "", "", "", 1);

    const zero_rec = vt.blocks.fromNewest(0).?;
    const out2_rec = vt.blocks.fromNewest(1).?;
    try std.testing.expect(!zero_rec.canFold());
    try std.testing.expect(!vt.blocks.toggleFold(zero_rec.seq));
    try std.testing.expectEqual(out2_rec.seq, vt.blocks.newestFoldableSeq());

    try std.testing.expect(vt.blocks.foldAll());
    try std.testing.expect(!zero_rec.folded);

    const rs = try vt.getRenderState();
    const dv_gap0 = vt.getDisplayView(rs.row_data.slice().items(.pin), 16, 1000, 0);
    var spacers0: usize = 0;
    for (0..dv_gap0.row_count) |i| {
        if (dv_gap0.rows[i].kind == .virtual_spacer) spacers0 += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), spacers0);

    vt.invalidateDisplayView();
    const dv_gap2 = vt.getDisplayView(rs.row_data.slice().items(.pin), 16, 1000, 2);
    var spacers2: usize = 0;
    for (0..dv_gap2.row_count) |i| {
        if (dv_gap2.rows[i].kind == .virtual_spacer) spacers2 += 1;
    }
    try std.testing.expect(spacers2 >= 2);
}

test "DisplayView: folded blocks keep symmetric top+bottom caps and zero 1-row shift" {
    const alloc = std.testing.allocator;
    var vt: vt_mod.VT = undefined;
    try vt.init(alloc, 80, 30);
    defer vt.deinit();
    vt.enableSemanticTracking();

    // Two leading blank rows before first block (matching fresh oslo pane).
    try vt.feed("\r\n\r\n");
    try testEmitBlock(&vt, "first_blk", 3, "A", "", "", 0);
    try vt.feed("\r\n\r\n");
    try testEmitBlock(&vt, "second_blk", 3, "B", "", "", 0);
    try vt.feed("\r\n\r\n\x1b]133;A\x1b\\prompt> \x1b]133;B\x1b\\");

    const rs1 = try vt.getRenderState();
    const dv1 = vt.getDisplayView(rs1.row_data.slice().items(.pin), 30, 1000, 1);
    const first_seq = vt.blocks.fromNewest(2).?.seq;
    const second_seq = vt.blocks.fromNewest(1).?.seq;

    var y_first_unfolded: ?usize = null;
    for (0..dv1.row_count) |i| {
        if (dv1.rows[i].block.is_start and dv1.rows[i].block.block_seq == first_seq) {
            y_first_unfolded = i;
            break;
        }
    }
    try std.testing.expectEqual(@as(?usize, 2), y_first_unfolded);

    // Fold second_blk: first_blk must remain at exact same row (zero 1-row shift),
    // and folded second_blk must have symmetric top + bottom cap rows!
    try std.testing.expect(vt.blocks.toggleFold(second_seq));
    vt.invalidateDisplayView();

    const rs2 = try vt.getRenderState();
    const dv2 = vt.getDisplayView(rs2.row_data.slice().items(.pin), 30, 1000, 1);
    var y_first_folded: ?usize = null;
    var second_hdr_info: ?blocks_mod.RowBlockInfo = null;
    for (0..dv2.row_count) |i| {
        const b = dv2.rows[i].block;
        if (b.is_start and b.block_seq == first_seq) y_first_folded = i;
        if (b.is_start and b.block_seq == second_seq) second_hdr_info = b;
    }
    try std.testing.expectEqual(y_first_unfolded, y_first_folded);
    try std.testing.expect(second_hdr_info != null);
    try std.testing.expect(second_hdr_info.?.folded);
    try std.testing.expect(second_hdr_info.?.has_top_row);
    try std.testing.expect(second_hdr_info.?.has_bottom_row);

    // Fold all: BOTH first_blk and second_blk must have symmetric top + bottom caps!
    try std.testing.expect(vt.blocks.foldAll());
    vt.invalidateDisplayView();
    const rs3 = try vt.getRenderState();
    const dv3 = vt.getDisplayView(rs3.row_data.slice().items(.pin), 30, 1000, 1);
    var first_all: ?blocks_mod.RowBlockInfo = null;
    var second_all: ?blocks_mod.RowBlockInfo = null;
    for (0..dv3.row_count) |i| {
        const b = dv3.rows[i].block;
        if (b.is_start and b.block_seq == first_seq) first_all = b;
        if (b.is_start and b.block_seq == second_seq) second_all = b;
    }
    try std.testing.expect(first_all.?.has_top_row and first_all.?.has_bottom_row);
    try std.testing.expect(second_all.?.has_top_row and second_all.?.has_bottom_row);
}

test "DisplayView: deterministic chaos fuzz across folds, resizes, compress, clear, and RIS" {
    const alloc = std.testing.allocator;
    var vt: vt_mod.VT = undefined;
    try vt.init(alloc, 60, 14);
    defer vt.deinit();
    vt.enableSemanticTracking();

    var prng = std.Random.DefaultPrng.init(0xF01D_B10C_CAFE_1337);
    const rng = prng.random();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    for (0..120) |step| {
        _ = arena.reset(.retain_capacity);
        const op = rng.uintLessThan(u8, 10);
        switch (op) {
            0, 1, 2 => {
                var cbuf: [24]u8 = undefined;
                const cmd = try std.fmt.bufPrint(&cbuf, "fuzz_{d}", .{step});
                const lines = rng.uintLessThan(usize, 18);
                const c_opt: []const u8 = if (rng.boolean()) ";fold=1" else "";
                try testEmitBlock(&vt, cmd, lines, "fuzz_line", "", c_opt, if (rng.boolean()) 0 else 1);
            },
            3 => {
                const seq = vt.blocks.newestFoldableSeq();
                if (seq != 0) _ = vt.blocks.toggleFold(seq);
            },
            4 => _ = vt.blocks.foldAll(),
            5 => _ = vt.blocks.unfoldAll(),
            6 => {
                const w: u16 = switch (rng.uintLessThan(u8, 5)) {
                    0 => 1,
                    1 => 5,
                    2 => 20,
                    3 => 60,
                    else => 100,
                };
                const h: u16 = switch (rng.uintLessThan(u8, 5)) {
                    0 => 1,
                    1 => 3,
                    2 => 8,
                    3 => 16,
                    else => 30,
                };
                try vt.resize(w, h);
            },
            7 => {
                vt.visual_scroll_offset = rng.uintLessThan(usize, 64);
            },
            8 => {
                _ = vt.terminal.screens.active.pages.compress(.full);
            },
            else => {
                if (rng.boolean()) {
                    try vt.feed("\x1b[2J\x1b[H\x1b]133;A\x1b\\p> \x1b]133;B\x1b\\");
                } else {
                    try vt.feed("\x1bc");
                }
            },
        }
        vt.invalidateDisplayView();
        const rs = try vt.getRenderState();
        const avail = @min(@as(usize, vt.height), rs.row_data.slice().len);
        const gap: u8 = rng.uintLessThan(u8, 3);
        const dv = vt.getDisplayView(rs.row_data.slice().items(.pin), avail, @intCast(1000 + step * 50), gap);
        for (0..dv.row_count) |i| {
            _ = try testRowText(arena.allocator(), dv.rows[i], rs, vt.width);
        }
    }
}
