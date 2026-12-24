const std = @import("std");
const ghostty = @import("ghostty-vt");
const vt_mod = @import("vt.zig");

pub const MAX_BLOCKS: usize = 256;
pub const MAX_CMD_BYTES: usize = 1024;

pub const CopyButtonKind = enum(u8) {
    none,
    cmd,
    out,
    fold,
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
    folded: bool = false,
    fold_hint: bool = false,
    prompt_pin: ?*ghostty.PageList.Pin = null,
    output_lines: u32 = 0,
    cmd_buf: [MAX_CMD_BYTES]u8 = undefined,
    cmd_len: u16 = 0,

    pub fn cmd(self: *const BlockRecord) []const u8 {
        return self.cmd_buf[0..self.cmd_len];
    }

    pub fn validPromptPin(self: *const BlockRecord) ?ghostty.PageList.Pin {
        const tp = self.prompt_pin orelse return null;
        if (tp.garbage) return null;
        return tp.*;
    }

    pub fn canFold(self: *const BlockRecord) bool {
        return self.running or (self.finished and self.output_lines > 0);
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
    pending_fold_hint: bool = false,
    respect_fold_hint: bool = true,
    auto_fold_lines: u32 = 0,
    gap: u8 = 1,
    fold_gen: u64 = 0,
    clear_floor_pin: ?*ghostty.PageList.Pin = null,
    osc_state: Osc133ScanState = .ground,
    osc_buf: [128]u8 = undefined,
    osc_len: u8 = 0,
    osc_overflow: bool = false,

    pub fn untrackAllPins(self: *BlockTracker, screen: ?*ghostty.Screen) void {
        const limit = @min(self.count, MAX_BLOCKS);
        for (0..limit) |i| {
            untrackSlotPin(&self.ring[i], screen);
        }
        if (self.clear_floor_pin) |cp| {
            if (screen) |sc| sc.pages.untrackPin(cp);
            self.clear_floor_pin = null;
        }
    }

    pub fn markClearFloor(self: *BlockTracker, screen: ?*ghostty.Screen) void {
        const sc = screen orelse return;
        if (self.clear_floor_pin) |old| {
            sc.pages.untrackPin(old);
            self.clear_floor_pin = null;
        }
        const p = sc.pages.pin(.{ .active = .{ .x = 0, .y = 0 } }) orelse return;
        self.clear_floor_pin = sc.pages.trackPin(p) catch null;
        self.fold_gen +%= 1;
    }

    pub fn validClearFloorPin(self: *const BlockTracker) ?ghostty.PageList.Pin {
        const tp = self.clear_floor_pin orelse return null;
        if (tp.garbage) return null;
        return tp.*;
    }

    pub fn resetWithScreen(self: *BlockTracker, screen: ?*ghostty.Screen) void {
        self.untrackAllPins(screen);
        self.reset();
    }

    pub fn reset(self: *BlockTracker) void {
        for (&self.ring) |*slot| slot.prompt_pin = null;
        self.clear_floor_pin = null;
        self.count = 0;
        self.hover_block_seq = 0;
        self.hover_seq = 0;
        self.hover_btn = .none;
        self.copied_seq = 0;
        self.copied_btn = .none;
        self.copied_until_ms = 0;
        self.pending_prompt_frame = false;
        self.pending_fold_hint = false;
        self.fold_gen +%= 1;
        self.osc_state = .ground;
        self.osc_len = 0;
        self.osc_overflow = false;
    }

    fn untrackSlotPin(slot: *BlockRecord, screen: ?*ghostty.Screen) void {
        if (slot.prompt_pin) |tp| {
            if (screen) |sc| sc.pages.untrackPin(tp);
            slot.prompt_pin = null;
        }
    }

    fn trackCursorRowPin(screen: ?*ghostty.Screen) ?*ghostty.PageList.Pin {
        const sc = screen orelse return null;
        const p = sc.pages.pin(.{ .active = .{ .x = 0, .y = sc.cursor.y } }) orelse return null;
        return sc.pages.trackPin(p) catch null;
    }

    /// Scan raw PTY bytes for `OSC 133;A` / `OSC 133;C` `frame=1` and `fold=1` hints.
    pub fn scanOsc133(self: *BlockTracker, data: []const u8) void {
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

    pub fn scanOsc133A(self: *BlockTracker, data: []const u8) void {
        self.scanOsc133(data);
    }

    fn finishOsc133Scan(self: *BlockTracker) void {
        const body = self.osc_buf[0..self.osc_len];
        if (std.mem.startsWith(u8, body, "133;A") and (body.len == 5 or body[5] == ';')) {
            var has_frame = false;
            var has_fold = false;
            var is_secondary = false;
            if (body.len > 6) {
                var it = std.mem.splitScalar(u8, body[6..], ';');
                while (it.next()) |tok| {
                    if (std.mem.eql(u8, tok, "frame=1")) has_frame = true;
                    if (std.mem.eql(u8, tok, "fold=1")) has_fold = true;
                    if (std.mem.eql(u8, tok, "k=s")) is_secondary = true;
                }
            }
            if (!is_secondary) {
                self.pending_prompt_frame = has_frame;
                self.pending_fold_hint = has_fold;
            }
            return;
        }
        if (std.mem.startsWith(u8, body, "133;C") and (body.len == 5 or body[5] == ';')) {
            if (body.len > 6) {
                var it = std.mem.splitScalar(u8, body[6..], ';');
                while (it.next()) |tok| {
                    if (std.mem.eql(u8, tok, "fold=1")) {
                        self.pending_fold_hint = true;
                        break;
                    }
                }
            }
        }
    }

    pub fn onPromptStart(self: *BlockTracker, seq: u32, primary_screen: ?*ghostty.Screen) void {
        if (self.count > 0) {
            const prev = self.newestMut().?;
            if (!prev.running and !prev.finished) {
                prev.seq = seq;
                prev.framed = self.pending_prompt_frame;
                prev.fold_hint = self.pending_fold_hint;
                self.pending_fold_hint = false;
                untrackSlotPin(prev, primary_screen);
                prev.prompt_pin = trackCursorRowPin(primary_screen);
                return;
            }
            if (prev.running) {
                prev.running = false;
                prev.finished = true;
                if (primary_screen) |sc| {
                    const next_pin = sc.pages.pin(.{ .active = .{ .x = 0, .y = sc.cursor.y } });
                    prev.output_lines = countOutputLines(prev, next_pin, sc);
                }
            }
        }
        const slot = &self.ring[self.count % MAX_BLOCKS];
        untrackSlotPin(slot, primary_screen);
        slot.* = .{
            .seq = seq,
            .framed = self.pending_prompt_frame,
            .fold_hint = self.pending_fold_hint,
            .prompt_pin = trackCursorRowPin(primary_screen),
        };
        self.pending_fold_hint = false;
        self.count += 1;
    }

    pub fn onOutputStart(self: *BlockTracker, command: []const u8, now_ms: i64, primary_screen: ?*ghostty.Screen) void {
        if (self.count == 0) {
            const slot = &self.ring[0];
            untrackSlotPin(slot, primary_screen);
            slot.* = .{
                .seq = 1,
                .prompt_pin = trackCursorRowPin(primary_screen),
            };
            self.count = 1;
        }
        const cur = self.newestMut().?;
        if (cur.finished) {
            const next_seq = cur.seq +% 1;
            const slot = &self.ring[self.count % MAX_BLOCKS];
            untrackSlotPin(slot, primary_screen);
            slot.* = .{
                .seq = if (next_seq == 0) 1 else next_seq,
                .prompt_pin = trackCursorRowPin(primary_screen),
            };
            self.count += 1;
        }
        const active = self.newestMut().?;
        if (active.prompt_pin == null) {
            active.prompt_pin = trackCursorRowPin(primary_screen);
        }
        if (self.pending_fold_hint) {
            active.fold_hint = true;
            self.pending_fold_hint = false;
        }
        if (active.fold_hint and self.respect_fold_hint and !active.folded) {
            active.folded = true;
            self.fold_gen +%= 1;
        }
        active.running = true;
        active.finished = false;
        active.started_ms = now_ms;
        active.output_lines = 0;
        const n = @min(command.len, active.cmd_buf.len);
        if (n > 0) @memcpy(active.cmd_buf[0..n], command[0..n]);
        active.cmd_len = @intCast(n);
    }

    pub fn onCommandEnd(self: *BlockTracker, exit_code: ?i32, now_ms: i64, primary_screen: ?*ghostty.Screen) void {
        if (self.count == 0) return;
        const cur = self.newestMut().?;
        cur.running = false;
        cur.finished = true;
        cur.ended_ms = now_ms;
        cur.exit_code = exit_code;
        if (primary_screen) |sc| {
            cur.output_lines = countOutputLines(cur, null, sc);
        }
        if (self.auto_fold_lines > 0 and cur.output_lines >= self.auto_fold_lines and !cur.folded) {
            cur.folded = true;
            self.fold_gen +%= 1;
        }
    }

    pub fn recomputeOutputLines(self: *BlockTracker, primary_screen: *ghostty.Screen) void {
        const limit = @min(self.count, MAX_BLOCKS);
        var next_prompt: ?ghostty.PageList.Pin = null;
        for (0..limit) |i| {
            const pos = (self.count - 1 - i) % MAX_BLOCKS;
            const rec = &self.ring[pos];
            if (rec.running or rec.finished) {
                rec.output_lines = countOutputLines(rec, next_prompt, primary_screen);
            }
            if (rec.validPromptPin()) |pp| {
                next_prompt = pp;
            }
        }
    }

    pub fn refreshRunningOutputLines(self: *BlockTracker, primary_screen: *ghostty.Screen) void {
        const cur = self.newestMut() orelse return;
        if (!cur.running) return;
        const new_lines = countOutputLines(cur, null, primary_screen);
        if (new_lines != cur.output_lines) {
            cur.output_lines = new_lines;
        }
    }

    pub fn toggleFold(self: *BlockTracker, seq: u32) bool {
        const rec = self.findMutBySeq(seq) orelse return false;
        if (!rec.canFold()) return false;
        rec.folded = !rec.folded;
        self.fold_gen +%= 1;
        return true;
    }

    pub fn setFold(self: *BlockTracker, seq: u32, folded: bool) bool {
        const rec = self.findMutBySeq(seq) orelse return false;
        if (!rec.canFold()) return false;
        if (rec.folded == folded) return false;
        rec.folded = folded;
        self.fold_gen +%= 1;
        return true;
    }

    pub fn foldAll(self: *BlockTracker) bool {
        const limit = @min(self.count, MAX_BLOCKS);
        var changed = false;
        for (0..limit) |i| {
            const pos = (self.count - 1 - i) % MAX_BLOCKS;
            const rec = &self.ring[pos];
            if (!rec.canFold()) continue;
            if (rec.output_lines == 0) continue;
            if (!rec.folded) {
                rec.folded = true;
                changed = true;
            }
        }
        if (changed) self.fold_gen +%= 1;
        return changed;
    }

    pub fn unfoldAll(self: *BlockTracker) bool {
        const limit = @min(self.count, MAX_BLOCKS);
        var changed = false;
        for (0..limit) |i| {
            const pos = (self.count - 1 - i) % MAX_BLOCKS;
            const rec = &self.ring[pos];
            if (rec.folded) {
                rec.folded = false;
                changed = true;
            }
        }
        if (changed) self.fold_gen +%= 1;
        return changed;
    }

    pub fn hasAnyFolded(self: *const BlockTracker) bool {
        const limit = @min(self.count, MAX_BLOCKS);
        for (0..limit) |i| {
            if (self.fromNewest(i)) |rec| {
                if (rec.folded) return true;
            }
        }
        return false;
    }

    pub fn newestFoldableSeq(self: *const BlockTracker) u32 {
        const limit = @min(self.count, MAX_BLOCKS);
        for (0..limit) |i| {
            if (self.fromNewest(i)) |rec| {
                if (rec.canFold()) return rec.seq;
            }
        }
        return 0;
    }

    pub fn findByPromptPin(self: *const BlockTracker, pin: ghostty.PageList.Pin) ?*const BlockRecord {
        const limit = @min(self.count, MAX_BLOCKS);
        for (0..limit) |i| {
            if (self.fromNewest(i)) |rec| {
                if (rec.validPromptPin()) |pp| {
                    if (pp.node == pin.node and pp.y == pin.y) return rec;
                }
            }
        }
        return null;
    }

    fn newestMut(self: *BlockTracker) ?*BlockRecord {
        if (self.count == 0) return null;
        return &self.ring[(self.count - 1) % MAX_BLOCKS];
    }

    pub fn findMutBySeq(self: *BlockTracker, seq: u32) ?*BlockRecord {
        if (seq == 0) return null;
        const limit = @min(self.count, MAX_BLOCKS);
        for (0..limit) |i| {
            const pos = (self.count - 1 - i) % MAX_BLOCKS;
            if (self.ring[pos].seq == seq) return &self.ring[pos];
        }
        return null;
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
    folded: bool = false,
    folded_lines: u32 = 0,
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
    has_above: bool = false,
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

/// Count non-trailing-blank output rows strictly below `rec`'s prompt header.
pub fn countOutputLines(
    rec: *const BlockRecord,
    stop_prompt: ?ghostty.PageList.Pin,
    primary: *ghostty.Screen,
) u32 {
    const start_pin = rec.validPromptPin() orelse return rec.output_lines;
    const cursor_pin = primary.pages.pin(.{ .active = .{ .x = 0, .y = primary.cursor.y } });
    var it = start_pin.rowIterator(.right_down, null);
    _ = it.next(); // skip header row itself

    var seen_rows: u32 = 0;
    var last_nonblank: u32 = 0;
    var first_nonblank: u32 = 0;
    var steps: u32 = 0;
    while (it.next()) |pin| {
        if (stop_prompt) |sp| {
            if (pin.node == sp.node and pin.y == sp.y) break;
        }
        if (pin.rowAndCell().row.semantic_prompt == .prompt) break;
        seen_rows += 1;
        if (!rowIsBlank(pin)) {
            if (first_nonblank == 0) first_nonblank = seen_rows;
            last_nonblank = seen_rows;
        }
        if (stop_prompt == null and !rec.finished) {
            if (cursor_pin) |cp| {
                if (pin.node == cp.node and pin.y == cp.y) break;
            }
        }
        steps += 1;
        if (steps >= 100_000) break;
    }
    if (last_nonblank == 0) return 0;
    return last_nonblank - first_nonblank + 1;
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

    var has_above = false;
    var has_prompt_above = false;
    {
        var up = row_pins[0].rowIterator(.left_up, null);
        _ = up.next();
        while (up.next()) |pin| {
            if (!has_above and !rowIsBlank(pin)) has_above = true;
            if (pin.rowAndCell().row.semantic_prompt == .prompt) {
                has_prompt_above = true;
                has_above = true;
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

    // Mark overflow above viewport for dashed continuation rules (no sticky row covering row 0).
    out.has_above = has_above or has_prompt_above;
    if (out.has_above) h.update(&[_]u8{0x58});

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
    tracker.onPromptStart(1, null);
    tracker.onOutputStart("echo hi", 1000, null);
    tracker.onCommandEnd(0, 1042, null);
    tracker.onPromptStart(2, null);
    tracker.onOutputStart("false", 2000, null);
    tracker.onCommandEnd(1, 2005, null);
    tracker.onPromptStart(3, null);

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

    try std.testing.expect(!tracker.toggleFold(3)); // active prompt cannot fold
    try std.testing.expect(!tracker.toggleFold(2)); // 0-output finished block cannot fold
    tracker.findMutBySeq(1).?.output_lines = 4;
    try std.testing.expect(tracker.toggleFold(1));
    try std.testing.expect(tracker.hasAnyFolded());
    try std.testing.expect(tracker.unfoldAll());
    try std.testing.expect(!tracker.hasAnyFolded());

    // OSC 133;C;fold=1 starts block folded.
    tracker.scanOsc133("\x1b]133;C;fold=1\x07");
    tracker.onOutputStart("magi tool", 3000, null);
    try std.testing.expect(tracker.fromNewest(0).?.folded);
    try std.testing.expect(tracker.fromNewest(0).?.fold_hint);

    var buf: [48]u8 = undefined;
    try std.testing.expectEqualStrings(" ✓ 42ms ", formatBadge(&buf, .ok, 0, 42));
    try std.testing.expectEqualStrings(" ✗ 1 · 5ms ", formatBadge(&buf, .failed, 1, 5));
}
