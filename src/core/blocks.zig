const std = @import("std");
const ghostty = @import("ghostty-vt");
const vt_mod = @import("vt.zig");

pub const MAX_BLOCKS: usize = 256;
pub const MAX_CMD_BYTES: usize = 1024;

pub const CopyButtonKind = enum(u8) {
    none,
    cmd,
    out,
};

/// Metadata for one OSC 133 command block.
pub const BlockRecord = struct {
    seq: u32 = 0,
    started_ms: i64 = 0,
    ended_ms: i64 = 0,
    exit_code: ?i32 = null,
    running: bool = false,
    finished: bool = false,
    framed: bool = false,
    cmd_buf: [MAX_CMD_BYTES]u8 = undefined,
    cmd_len: u16 = 0,

    pub fn cmd(self: *const BlockRecord) []const u8 {
        return self.cmd_buf[0..self.cmd_len];
    }

    pub fn durationMs(self: *const BlockRecord, now_ms: i64) i64 {
        if (self.started_ms <= 0) return 0;
        const end = if (self.finished and self.ended_ms >= self.started_ms) self.ended_ms else now_ms;
        return @max(0, end - self.started_ms);
    }
};

const Osc133ScanState = enum(u8) {
    ground,
    esc,
    osc,
    osc_esc,
};

/// Fixed-capacity ring of recent OSC 133 command blocks on one VT.
pub const BlockTracker = struct {
    ring: [MAX_BLOCKS]BlockRecord = @splat(.{}),
    count: usize = 0,
    hover_block_seq: u32 = 0,
    hover_seq: u32 = 0,
    hover_btn: CopyButtonKind = .none,
    copied_seq: u32 = 0,
    copied_btn: CopyButtonKind = .none,
    copied_until_ms: i64 = 0,
    pending_prompt_frame: bool = false,
    osc_state: Osc133ScanState = .ground,
    osc_buf: [128]u8 = undefined,
    osc_len: u8 = 0,
    osc_overflow: bool = false,

    pub fn reset(self: *BlockTracker) void {
        self.count = 0;
        self.hover_block_seq = 0;
        self.hover_seq = 0;
        self.hover_btn = .none;
        self.copied_seq = 0;
        self.copied_btn = .none;
        self.copied_until_ms = 0;
        self.pending_prompt_frame = false;
        self.osc_state = .ground;
        self.osc_len = 0;
        self.osc_overflow = false;
    }

    /// Scan raw PTY bytes for `OSC 133;A` `frame=1` prompt-framing hints.
    pub fn scanOsc133A(self: *BlockTracker, data: []const u8) void {
        for (data) |b| {
            switch (self.osc_state) {
                .ground => {
                    if (b == 0x1b) self.osc_state = .esc;
                },
                .esc => {
                    if (b == ']') {
                        self.osc_state = .osc;
                        self.osc_len = 0;
                        self.osc_overflow = false;
                    } else if (b != 0x1b) {
                        self.osc_state = .ground;
                    }
                },
                .osc => {
                    if (b == 0x07) {
                        self.finishOsc133Scan();
                        self.osc_state = .ground;
                    } else if (b == 0x1b) {
                        self.osc_state = .osc_esc;
                    } else if (!self.osc_overflow) {
                        if (self.osc_len < self.osc_buf.len) {
                            self.osc_buf[self.osc_len] = b;
                            self.osc_len += 1;
                        } else {
                            self.osc_overflow = true;
                        }
                    }
                },
                .osc_esc => {
                    if (b == '\\') {
                        self.finishOsc133Scan();
                        self.osc_state = .ground;
                    } else if (b == ']') {
                        self.osc_state = .osc;
                        self.osc_len = 0;
                        self.osc_overflow = false;
                    } else {
                        self.osc_state = .ground;
                    }
                },
            }
        }
    }

    fn finishOsc133Scan(self: *BlockTracker) void {
        const body = self.osc_buf[0..self.osc_len];
        if (!std.mem.startsWith(u8, body, "133;A")) return;
        if (body.len > 5 and body[5] != ';') return;
        var has_frame = false;
        var is_secondary = false;
        if (body.len > 6) {
            var it = std.mem.splitScalar(u8, body[6..], ';');
            while (it.next()) |tok| {
                if (std.mem.eql(u8, tok, "frame=1")) has_frame = true;
                if (std.mem.eql(u8, tok, "k=s")) is_secondary = true;
            }
        }
        if (!is_secondary) {
            self.pending_prompt_frame = has_frame;
        }
    }

    pub fn onPromptStart(self: *BlockTracker, seq: u32) void {
        if (self.count > 0) {
            const prev = self.newestMut().?;
            if (!prev.running and !prev.finished) {
                prev.seq = seq;
                prev.framed = self.pending_prompt_frame;
                return;
            }
        }
        const slot = &self.ring[self.count % MAX_BLOCKS];
        slot.* = .{ .seq = seq, .framed = self.pending_prompt_frame };
        self.count += 1;
    }

    pub fn onOutputStart(self: *BlockTracker, command: []const u8, now_ms: i64) void {
        if (self.count == 0) {
            const slot = &self.ring[0];
            slot.* = .{};
            self.count = 1;
        }
        const cur = self.newestMut().?;
        if (cur.finished) {
            const slot = &self.ring[self.count % MAX_BLOCKS];
            slot.* = .{};
            self.count += 1;
        }
        const active = self.newestMut().?;
        active.running = true;
        active.finished = false;
        active.started_ms = now_ms;
        const n = @min(command.len, active.cmd_buf.len);
        if (n > 0) @memcpy(active.cmd_buf[0..n], command[0..n]);
        active.cmd_len = @intCast(n);
    }

    pub fn onCommandEnd(self: *BlockTracker, exit_code: ?i32, now_ms: i64) void {
        if (self.count == 0) return;
        const cur = self.newestMut().?;
        cur.running = false;
        cur.finished = true;
        cur.ended_ms = now_ms;
        cur.exit_code = exit_code;
    }

    fn newestMut(self: *BlockTracker) ?*BlockRecord {
        if (self.count == 0) return null;
        return &self.ring[(self.count - 1) % MAX_BLOCKS];
    }

    /// Return the `idx_from_newest`-th block (`0` = newest), or null if evicted/absent.
    pub fn fromNewest(self: *const BlockTracker, idx_from_newest: usize) ?*const BlockRecord {
        if (idx_from_newest >= self.count or idx_from_newest >= MAX_BLOCKS) return null;
        const pos = (self.count - 1 - idx_from_newest) % MAX_BLOCKS;
        return &self.ring[pos];
    }

    /// Look up a recorded block by its monotonic `seq` id.
    pub fn findBySeq(self: *const BlockTracker, seq: u32) ?*const BlockRecord {
        if (seq == 0) return null;
        const limit = @min(self.count, MAX_BLOCKS);
        for (0..limit) |i| {
            if (self.fromNewest(i)) |rec| {
                if (rec.seq == seq) return rec;
            }
        }
        return null;
    }

    pub fn isBlockHovered(self: *const BlockTracker, seq: u32) bool {
        return seq != 0 and self.hover_block_seq == seq;
    }

    pub fn isHovered(self: *const BlockTracker, seq: u32, btn: CopyButtonKind) bool {
        return seq != 0 and self.hover_seq == seq and self.hover_btn == btn;
    }

    pub fn isCopiedActive(self: *const BlockTracker, seq: u32, btn: CopyButtonKind, now_ms: i64) bool {
        return seq != 0 and self.copied_seq == seq and self.copied_btn == btn and now_ms < self.copied_until_ms;
    }

    pub fn isAnyCopiedActive(self: *const BlockTracker, seq: u32, now_ms: i64) bool {
        return seq != 0 and self.copied_seq == seq and now_ms < self.copied_until_ms;
    }
};

fn unwrapTranscriptBrackets(raw: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t");
    var i: usize = 0;
    var rule_count: usize = 0;
    while (i < trimmed.len) {
        if (trimmed[i] == '-') {
            i += 1;
            rule_count += 1;
        } else if (i + 3 <= trimmed.len and std.mem.eql(u8, trimmed[i .. i + 3], "─")) {
            i += 3;
            rule_count += 1;
        } else {
            break;
        }
    }
    if (rule_count < 2) return trimmed;
    const after = trimmed[i..];
    if (!std.mem.startsWith(u8, after, "[ ")) return trimmed;
    const body = after[2..];
    const close = std.mem.indexOf(u8, body, " ]") orelse return trimmed;
    return std.mem.trim(u8, body[0..close], " \t");
}

/// Extract the command text typed between the newest `.prompt` row and the cursor.
pub fn extractCommandFromScreen(vt: *vt_mod.VT, out_buf: *[MAX_CMD_BYTES]u8) []const u8 {
    const screen = vt.terminal.screens.active;
    const cur_pin = screen.pages.pin(.{ .active = .{
        .x = screen.cursor.x,
        .y = screen.cursor.y,
    } }) orelse return "";

    var rows: [16]ghostty.PageList.Pin = undefined;
    var rcount: usize = 0;
    var it = cur_pin.rowIterator(.left_up, null);
    while (it.next()) |pin| {
        if (rcount >= rows.len) break;
        rows[rcount] = pin;
        rcount += 1;
        if (pin.rowAndCell().row.semantic_prompt == .prompt) break;
    }
    if (rcount == 0) return "";

    var len: usize = 0;
    var need_space = false;
    var i: usize = rcount;
    while (i > 0) {
        i -= 1;
        const cells = rows[i].cells(.all);
        var row_has_input = false;
        var row_start = len;
        var last_nonspace = len;
        for (cells) |cell| {
            if (cell.semantic_content != .input) continue;
            const cp = cell.codepoint();
            if (cp == 0) continue;
            if (!row_has_input) {
                if (cp == ' ') continue;
                row_has_input = true;
                if (need_space and len < out_buf.len) {
                    out_buf[len] = ' ';
                    len += 1;
                }
                row_start = len;
            }
            var enc: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &enc) catch continue;
            if (len + n > out_buf.len) break;
            @memcpy(out_buf[len .. len + n], enc[0..n]);
            len += n;
            if (cp != ' ') last_nonspace = len;
        }
        if (row_has_input) {
            len = last_nonspace;
            if (len > row_start) need_space = true;
        }
    }
    return unwrapTranscriptBrackets(out_buf[0..len]);
}

pub const RowKind = enum(u8) {
    none,
    active_prompt,
    running,
    ok,
    failed,
};

pub const RowBlockInfo = struct {
    kind: RowKind = .none,
    parity: u1 = 0,
    block_seq: u32 = 0,
    is_start: bool = false,
    is_end: bool = false,
    is_first_output: bool = false,
    has_output: bool = false,
    is_header_divider: bool = false,
    has_divider_row: bool = false,
    has_top_row: bool = false,
    is_top_border: bool = false,
    has_bottom_row: bool = false,
    is_bottom_border: bool = false,
    prompt_framed: bool = false,
    exit_code: ?i32 = null,
    duration_ms: i64 = 0,
};

pub const StickyHeader = struct {
    kind: RowKind = .none,
    block_seq: u32 = 0,
    exit_code: ?i32 = null,
    duration_ms: i64 = 0,
    cmd_buf: [160]u8 = undefined,
    cmd_len: u8 = 0,

    pub fn cmd(self: *const StickyHeader) []const u8 {
        return self.cmd_buf[0..self.cmd_len];
    }
};

pub const ViewportBlocks = struct {
    enabled: bool = false,
    rows: [256]RowBlockInfo = @splat(.{}),
    row_count: usize = 0,
    sticky: ?StickyHeader = null,
    sig: u64 = 0,
};

pub fn rowIsBlank(pin: ghostty.PageList.Pin) bool {
    const cells = pin.cells(.all);
    if (!ghostty.Cell.hasTextAny(cells)) return true;
    for (cells) |cell| {
        if (!cell.hasText()) continue;
        if (cell.content_tag == .codepoint and cell.codepoint() == ' ') continue;
        return false;
    }
    return true;
}

fn isBlockKind(kind: RowKind) bool {
    return kind == .ok or kind == .failed or kind == .running;
}

fn recordKind(rec: *const BlockRecord) RowKind {
    if (rec.running) return .running;
    if (!rec.finished) return .active_prompt;
    if (rec.exit_code) |code| {
        if (code != 0) return .failed;
    }
    return .ok;
}

/// Map visible viewport rows to their owning OSC 133 command blocks.
pub fn analyzeViewport(
    vt: *vt_mod.VT,
    row_pins: []const ghostty.PageList.Pin,
    available_rows: usize,
    now_ms: i64,
) ViewportBlocks {
    var out: ViewportBlocks = .{};
    if (vt.inAltScreen() or vt.blocks.count == 0 or available_rows == 0) return out;
    const n = @min(available_rows, @min(row_pins.len, out.rows.len));
    if (n == 0) return out;

    const screen = vt.terminal.screens.active;
    if (!screen.semantic_prompt.seen) return out;

    var prompts_below: usize = 0;
    {
        var down = row_pins[n - 1].rowIterator(.right_down, null);
        _ = down.next();
        while (down.next()) |pin| {
            if (pin.rowAndCell().row.semantic_prompt == .prompt) {
                prompts_below += 1;
            }
        }
    }

    var has_prompt_above = false;
    {
        var up = row_pins[0].rowIterator(.left_up, null);
        _ = up.next();
        while (up.next()) |pin| {
            if (pin.rowAndCell().row.semantic_prompt == .prompt) {
                has_prompt_above = true;
                break;
            }
        }
    }

    var idx_from_newest: usize = prompts_below;
    var any_block = false;
    var h = std.hash.Wyhash.init(0xb10c);

    var i: usize = n;
    while (i > 0) {
        i -= 1;
        const pin = row_pins[i];
        const is_prompt = pin.rowAndCell().row.semantic_prompt == .prompt;
        if (vt.blocks.fromNewest(idx_from_newest)) |rec| {
            const kind = recordKind(rec);
            const dur = rec.durationMs(now_ms);
            const parity: u1 = @truncate(vt.blocks.count - 1 - idx_from_newest);
            const framed = kind == .active_prompt and rec.framed;
            out.rows[i] = .{
                .kind = kind,
                .parity = parity,
                .block_seq = rec.seq,
                .is_start = is_prompt,
                .prompt_framed = framed,
                .exit_code = rec.exit_code,
                .duration_ms = dur,
            };
            if (isBlockKind(kind) or framed) {
                any_block = true;
            }
            h.update(&[_]u8{ @intFromEnum(kind), parity, @intFromBool(is_prompt), @intFromBool(framed) });
            if (is_prompt) {
                const ec: i32 = rec.exit_code orelse -1;
                h.update(std.mem.asBytes(&ec));
                const dur_bucket: i64 = @divTrunc(dur, 100);
                h.update(std.mem.asBytes(&dur_bucket));
            }
        }
        if (is_prompt) {
            idx_from_newest += 1;
        }
    }

    // Trim trailing completely-blank rows at the bottom of each block (finished, running, or framed prompt).
    var j: usize = n;
    while (j > 0) {
        j -= 1;
        const k = out.rows[j].kind;
        const is_framed_prompt = k == .active_prompt and out.rows[j].prompt_framed;
        if (!isBlockKind(k) and !is_framed_prompt) continue;
        if (is_framed_prompt and prompts_below == 0 and j <= screen.cursor.y) continue;
        const next_is_different = (j + 1 >= n) or
            out.rows[j + 1].kind == .active_prompt or
            out.rows[j + 1].kind == .none or
            out.rows[j + 1].is_start;
        if (next_is_different and !out.rows[j].is_start and rowIsBlank(row_pins[j])) {
            out.rows[j] = .{};
        }
    }

    // Keep open floating menus above bottom-pinned prompts from pulling previous block borders.
    var active_start: ?usize = null;
    for (0..n) |r| {
        if (out.rows[r].kind == .active_prompt) {
            active_start = r;
            break;
        }
    }
    if (active_start) |ap| {
        var menu_end = ap;
        while (menu_end > 0 and out.rows[menu_end - 1].kind == .none and ap - menu_end < 2) {
            menu_end -= 1;
        }
        if (menu_end > 3 and (out.rows[menu_end - 1].kind == .ok or out.rows[menu_end - 1].kind == .failed)) {
            var r = menu_end;
            var blank_run: usize = 0;
            var gap_start: ?usize = null;
            while (r > 0) {
                r -= 1;
                const rk = out.rows[r].kind;
                if (rk != .ok and rk != .failed) break;
                if (out.rows[r].is_start) break;
                if (rowIsBlank(row_pins[r])) {
                    blank_run += 1;
                    if (blank_run >= 3) gap_start = r;
                } else if (gap_start != null) {
                    break;
                } else {
                    blank_run = 0;
                }
            }
            if (gap_start) |gs| {
                for (gs..menu_end) |clr| out.rows[clr] = .{};
            }
        }
    }

    // Sticky header on row 0 when scrolled mid-block.
    if (has_prompt_above and !out.rows[0].is_start and isBlockKind(out.rows[0].kind)) {
        if (vt.blocks.fromNewest(idx_from_newest)) |rec| {
            var sh: StickyHeader = .{
                .kind = recordKind(rec),
                .block_seq = rec.seq,
                .exit_code = rec.exit_code,
                .duration_ms = rec.durationMs(now_ms),
            };
            const shown = @min(rec.cmd_len, sh.cmd_buf.len);
            if (shown > 0) @memcpy(sh.cmd_buf[0..shown], rec.cmd_buf[0..shown]);
            sh.cmd_len = @intCast(shown);
            out.sticky = sh;
            h.update(&[_]u8{ 0x57, @intFromEnum(sh.kind) });
            h.update(sh.cmd());
        }
    }

    // Annotate each visible block's end row, first non-blank output row, and dedicated bottom border row.
    var r: usize = 0;
    while (r < n) {
        if (!isBlockKind(out.rows[r].kind) or out.rows[r].is_bottom_border) {
            r += 1;
            continue;
        }
        const bstart = r;
        const bseq = out.rows[r].block_seq;
        const bkind = out.rows[r].kind;
        var bend = r;
        while (bend + 1 < n and
            isBlockKind(out.rows[bend + 1].kind) and
            !out.rows[bend + 1].is_start and
            !out.rows[bend + 1].is_bottom_border and
            out.rows[bend + 1].block_seq == bseq)
        {
            bend += 1;
        }

        out.rows[bend].is_end = true;

        const out_begin = if (out.rows[bstart].is_start or (bstart == 0 and out.sticky != null))
            bstart + 1
        else
            bstart;
        var first_out: ?usize = null;
        if (out_begin <= bend) {
            for (out_begin..bend + 1) |oy| {
                if (!rowIsBlank(row_pins[oy])) {
                    first_out = oy;
                    break;
                }
            }
        }
        if (first_out) |fo| {
            out.rows[fo].is_first_output = true;
            for (bstart..bend + 1) |by| out.rows[by].has_output = true;
            if (out.rows[bstart].is_start and fo > bstart + 1 and rowIsBlank(row_pins[bstart + 1])) {
                out.rows[bstart + 1].is_header_divider = true;
                out.rows[bstart].has_divider_row = true;
            }
        }

        if (isBlockKind(bkind) and bstart > 0 and
            out.rows[bstart - 1].kind == .none and rowIsBlank(row_pins[bstart - 1]))
        {
            out.rows[bstart - 1] = .{
                .kind = bkind,
                .block_seq = bseq,
                .is_top_border = true,
                .has_output = (first_out != null),
                .has_divider_row = out.rows[bstart].has_divider_row,
            };
            for (bstart..bend + 1) |by| out.rows[by].has_top_row = true;
        }

        if (isBlockKind(bkind) and bend + 1 < n and
            out.rows[bend + 1].kind == .none and rowIsBlank(row_pins[bend + 1]))
        {
            out.rows[bend + 1] = .{
                .kind = bkind,
                .block_seq = bseq,
                .is_bottom_border = true,
            };
            for (bstart..bend + 1) |by| out.rows[by].has_bottom_row = true;
            r = bend + 2;
        } else {
            r = bend + 1;
        }
    }

    // Frame active `modern` prompt (explicit `OSC 133;A;frame=1`) with top/bottom border rows.
    if (active_start) |pstart| {
        if (out.rows[pstart].prompt_framed) {
            const pseq = out.rows[pstart].block_seq;
            var pend = pstart;
            while (pend + 1 < n and
                out.rows[pend + 1].kind == .active_prompt and
                out.rows[pend + 1].prompt_framed and
                out.rows[pend + 1].block_seq == pseq)
            {
                pend += 1;
            }
            out.rows[pstart].is_start = true;
            out.rows[pend].is_end = true;

            if (pstart > 0 and out.rows[pstart - 1].kind == .none and rowIsBlank(row_pins[pstart - 1])) {
                out.rows[pstart - 1] = .{
                    .kind = .active_prompt,
                    .block_seq = pseq,
                    .prompt_framed = true,
                    .is_top_border = true,
                };
                for (pstart..pend + 1) |py| out.rows[py].has_top_row = true;
                h.update(&[_]u8{ 0x71, @truncate(pstart - 1) });
            }
            if (pend + 1 < n and out.rows[pend + 1].kind == .none and rowIsBlank(row_pins[pend + 1])) {
                out.rows[pend + 1] = .{
                    .kind = .active_prompt,
                    .block_seq = pseq,
                    .prompt_framed = true,
                    .is_bottom_border = true,
                };
                for (pstart..pend + 1) |py| out.rows[py].has_bottom_row = true;
                h.update(&[_]u8{ 0x72, @truncate(pend + 1) });
            }
        }
    }

    out.enabled = any_block;
    out.row_count = n;
    out.sig = h.final();
    return out;
}

/// Format a compact right-aligned block status + duration badge (` ✓ 14ms `, ` ✗ 127 · 1.2s `).
pub fn formatBadge(buf: *[48]u8, kind: RowKind, exit_code: ?i32, duration_ms: i64) []const u8 {
    var dur_buf: [16]u8 = undefined;
    const dur_str: []const u8 = if (duration_ms >= 60_000) blk: {
        const secs = @divTrunc(duration_ms, 1000);
        const mins = @divTrunc(secs, 60);
        const rem = @mod(secs, 60);
        break :blk std.fmt.bufPrint(&dur_buf, "{d}m{d}s", .{ mins, rem }) catch "";
    } else if (duration_ms >= 1000) blk: {
        const tenths = @divTrunc(duration_ms, 100);
        break :blk std.fmt.bufPrint(&dur_buf, "{d}.{d}s", .{ @divTrunc(tenths, 10), @mod(tenths, 10) }) catch "";
    } else if (duration_ms > 0) blk: {
        break :blk std.fmt.bufPrint(&dur_buf, "{d}ms", .{duration_ms}) catch "";
    } else "";

    return switch (kind) {
        .ok => if (dur_str.len > 0)
            std.fmt.bufPrint(buf, " ✓ {s} ", .{dur_str}) catch ""
        else
            std.fmt.bufPrint(buf, " ✓ ", .{}) catch "",
        .failed => blk: {
            const code = exit_code orelse 1;
            break :blk if (dur_str.len > 0)
                std.fmt.bufPrint(buf, " ✗ {d} · {s} ", .{ code, dur_str }) catch ""
            else
                std.fmt.bufPrint(buf, " ✗ {d} ", .{code}) catch "";
        },
        .running => if (dur_str.len > 0)
            std.fmt.bufPrint(buf, " ● {s} ", .{dur_str}) catch ""
        else
            std.fmt.bufPrint(buf, " ● ", .{}) catch "",
        else => "",
    };
}

test "block tracker records OSC 133 lifecycle and badges" {
    var tracker: BlockTracker = .{};
    tracker.onPromptStart(1);
    tracker.onOutputStart("echo hi", 1000);
    tracker.onCommandEnd(0, 1042);
    tracker.onPromptStart(2);
    tracker.onOutputStart("false", 2000);
    tracker.onCommandEnd(1, 2005);
    tracker.onPromptStart(3);

    const active = tracker.fromNewest(0).?;
    try std.testing.expect(!active.running and !active.finished);
    const failed = tracker.fromNewest(1).?;
    try std.testing.expectEqual(@as(?i32, 1), failed.exit_code);
    try std.testing.expectEqualStrings("false", failed.cmd());
    const ok_blk = tracker.fromNewest(2).?;
    try std.testing.expectEqual(@as(?i32, 0), ok_blk.exit_code);
    try std.testing.expectEqual(@as(i64, 42), ok_blk.durationMs(3000));
    try std.testing.expect(tracker.findBySeq(1) != null);
    try std.testing.expectEqualStrings("echo hi", unwrapTranscriptBrackets("---[ echo hi ]---[ 12:00:00 ]---"));

    var buf: [48]u8 = undefined;
    try std.testing.expectEqualStrings(" ✓ 42ms ", formatBadge(&buf, .ok, 0, 42));
    try std.testing.expectEqualStrings(" ✗ 1 · 5ms ", formatBadge(&buf, .failed, 1, 5));
}
