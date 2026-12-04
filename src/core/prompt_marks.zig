const std = @import("std");
const vt_mod = @import("vt.zig");
const stretch_mod = @import("stretch.zig");
const ghostty = @import("ghostty-vt");

pub const Direction = enum { previous, next };

pub fn jump(vt: *vt_mod.VT, direction: Direction) bool {
    const screen = vt.terminal.screens.active;
    const start = screen.pages.getTopLeft(.viewport);
    var iterator = start.rowIterator(switch (direction) {
        .previous => .left_up,
        .next => .right_down,
    }, null);
    _ = iterator.next();

    while (iterator.next()) |pin| {
        if (pin.rowAndCell().row.semantic_prompt != .prompt) continue;
        screen.scroll(.{ .pin = pin });
        vt.invalidateRenderState();
        return true;
    }
    return false;
}

/// Whether this screen carries OSC 133 prompt marks at all.
///
/// Without shell integration every row is `.unknown`, and then "the last
/// command" is not a question the screen can answer. Asked separately so a
/// caller can say that, rather than hand back a plausible-looking screenful and
/// let it pass for a command's output.
pub fn hasMarks(vt: *vt_mod.VT) bool {
    const screen = vt.terminal.screens.active;
    if (screen.semantic_prompt.seen) return true;
    const bottom = screen.pages.getBottomRight(.screen) orelse return false;
    var iterator = bottom.rowIterator(.left_up, null);
    while (iterator.next()) |pin| {
        if (pin.rowAndCell().row.semantic_prompt != .none) return true;
    }
    return false;
}

/// Whether a row has any non-space text on it.
fn rowIsBlank(pin: ghostty.PageList.Pin) bool {
    const cells = pin.cells(.all);
    if (!ghostty.Cell.hasTextAny(cells)) return true;
    for (cells) |cell| {
        if (!cell.hasText()) continue;
        if (cell.content_tag == .codepoint and cell.codepoint() == ' ') continue;
        return false;
    }
    return true;
}

fn formatSelectionAlloc(
    allocator: std.mem.Allocator,
    vt: *vt_mod.VT,
    sel: ghostty.Selection,
    emit: ghostty.formatter.Format,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();

    var fmt: ghostty.formatter.TerminalFormatter = .init(&vt.terminal, .{
        .emit = emit,
        .trim = true,
    });
    fmt.content = .{ .selection = sel };
    fmt.extra = switch (emit) {
        .plain => .none,
        .vt => .{
            .palette = false,
            .modes = false,
            .scrolling_region = false,
            .tabstops = false,
            .pwd = false,
            .keyboard = false,
            .screen = .styles,
        },
        .html => .styles,
    };
    try fmt.format(&out.writer);
    const raw = try out.toOwnedSlice();
    if (emit == .html and vt.stretch.count > 0) {
        defer allocator.free(raw);
        return stretch_mod.expandHtml(allocator, raw, &vt.stretch, vt.terminal.cols);
    }
    return raw;
}

pub fn formatScreenHtmlAlloc(
    allocator: std.mem.Allocator,
    vt: *vt_mod.VT,
    full_scrollback: bool,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();

    var fmt: ghostty.formatter.TerminalFormatter = .init(&vt.terminal, .{
        .emit = .html,
        .trim = full_scrollback,
    });
    if (full_scrollback) {
        fmt.content = .{ .selection = null };
    } else {
        const screen = vt.terminal.screens.active;
        const top = screen.pages.getTopLeft(.viewport);
        const bottom = screen.pages.getBottomRight(.viewport) orelse top;
        fmt.content = .{ .selection = ghostty.Selection.init(top, bottom, false) };
    }
    fmt.extra = .styles;
    try fmt.format(&out.writer);
    const raw = try out.toOwnedSlice();
    if (vt.stretch.count > 0) {
        defer allocator.free(raw);
        return stretch_mod.expandHtml(allocator, raw, &vt.stretch, vt.terminal.cols);
    }
    return raw;
}

pub const ScreenMeta = struct {
    cols: u16,
    rows: u16,
    total_rows: u32,
    cursor_x: u16,
    cursor_y: u16,
    alt_screen: bool,
    command_running: bool,
    last_exit_code: ?i32,
    prompt_seq: u32,
    command_end_seq: u32,
    has_marks: bool,
};

pub fn collectMeta(vt: *vt_mod.VT) ScreenMeta {
    const screen = vt.terminal.screens.active;
    const cursor = vt.getCursor();
    return .{
        .cols = vt.terminal.cols,
        .rows = vt.terminal.rows,
        .total_rows = @intCast(screen.pages.total_rows),
        .cursor_x = @intCast(cursor.x),
        .cursor_y = @intCast(cursor.y),
        .alt_screen = vt.inAltScreen(),
        .command_running = vt.command_running,
        .last_exit_code = vt.last_exit_code,
        .prompt_seq = vt.prompt_seq,
        .command_end_seq = vt.command_end_seq,
        .has_marks = hasMarks(vt),
    };
}

fn selectionFormattedAlloc(
    allocator: std.mem.Allocator,
    vt: *vt_mod.VT,
    sel: ghostty.Selection,
    emit: ghostty.formatter.Format,
) ![]u8 {
    if (emit == .plain) {
        const z = try vt.terminal.screens.active.selectionString(allocator, .{ .sel = sel, .trim = true });
        defer allocator.free(z);
        const plain = std.mem.sliceTo(z, 0);
        if (vt.stretch.count > 0) {
            return stretch_mod.expandText(allocator, plain, &vt.stretch, vt.terminal.cols);
        }
        return try allocator.dupe(u8, plain);
    }
    return try formatSelectionAlloc(allocator, vt, sel, emit);
}

fn lastLinesOffsetSelection(vt: *vt_mod.VT, n: usize, offset: usize) ?ghostty.Selection {
    const screen = vt.terminal.screens.active;
    const screen_bottom = screen.pages.getBottomRight(.screen) orelse return null;

    var bottom = screen_bottom;
    var down = screen_bottom.rowIterator(.left_up, null);
    while (down.next()) |pin| {
        if (!rowIsBlank(pin)) {
            bottom = pin;
            break;
        }
    }

    if (offset > 0) {
        var skip_it = bottom.rowIterator(.left_up, null);
        var skipped: usize = 0;
        var moved = false;
        while (skip_it.next()) |pin| {
            if (skipped == offset) {
                bottom = pin;
                moved = true;
                break;
            }
            skipped += 1;
        }
        if (!moved) return null;
    }

    var top = bottom;
    var iterator = bottom.rowIterator(.left_up, null);
    var seen: usize = 0;
    while (iterator.next()) |pin| {
        top = pin;
        seen += 1;
        if (seen >= n) break;
    }

    var end = bottom;
    if (vt.terminal.cols > 0) end.x = @intCast(vt.terminal.cols - 1);
    return ghostty.Selection.init(top, end, false);
}

fn lastLinesSelection(vt: *vt_mod.VT, n: usize) ?ghostty.Selection {
    return lastLinesOffsetSelection(vt, n, 0);
}

/// The last `n` rows that have something on them, as plain text.
pub fn lastLinesAlloc(allocator: std.mem.Allocator, vt: *vt_mod.VT, n: usize) !?[:0]const u8 {
    if (n == 0) return try allocator.dupeSentinel(u8, "", 0);
    const sel = lastLinesSelection(vt, n) orelse return null;
    return try vt.terminal.screens.active.selectionString(allocator, .{ .sel = sel, .trim = true });
}

/// The last `n` rows formatted as `.plain`, `.vt`, or `.html`.
pub fn lastLinesFormattedAlloc(
    allocator: std.mem.Allocator,
    vt: *vt_mod.VT,
    n: usize,
    emit: ghostty.formatter.Format,
) !?[]u8 {
    return lastLinesOffsetFormattedAlloc(allocator, vt, n, 0, emit);
}

/// The last `n` rows, skipping `offset` rows from the bottom, formatted as `.plain`, `.vt`, or `.html`.
pub fn lastLinesOffsetFormattedAlloc(
    allocator: std.mem.Allocator,
    vt: *vt_mod.VT,
    n: usize,
    offset: usize,
    emit: ghostty.formatter.Format,
) !?[]u8 {
    if (n == 0) return try allocator.alloc(u8, 0);
    const sel = lastLinesOffsetSelection(vt, n, offset) orelse return try allocator.alloc(u8, 0);
    return try selectionFormattedAlloc(allocator, vt, sel, emit);
}

/// Visible viewport rows formatted as `.plain`, `.vt`, or `.html`.
pub fn viewportFormattedAlloc(
    allocator: std.mem.Allocator,
    vt: *vt_mod.VT,
    emit: ghostty.formatter.Format,
) ![]u8 {
    const screen = vt.terminal.screens.active;
    const top = screen.pages.getTopLeft(.viewport);
    const bottom = screen.pages.getBottomRight(.viewport) orelse top;
    return try selectionFormattedAlloc(allocator, vt, ghostty.Selection.init(top, bottom, false), emit);
}

/// Entire retained scrollback and active screen formatted as `.plain`, `.vt`, or `.html`.
pub fn allFormattedAlloc(
    allocator: std.mem.Allocator,
    vt: *vt_mod.VT,
    emit: ghostty.formatter.Format,
) ![]u8 {
    const screen = vt.terminal.screens.active;
    const top = screen.pages.getTopLeft(.screen);
    const bottom = screen.pages.getBottomRight(.screen) orelse top;
    return try selectionFormattedAlloc(allocator, vt, ghostty.Selection.init(top, bottom, false), emit);
}

/// Inclusive screen-row slice `[range_start, range_end]`. Negative indices count from the end (`-1` = last row).
pub fn rowRangeFormattedAlloc(
    allocator: std.mem.Allocator,
    vt: *vt_mod.VT,
    range_start: i32,
    range_end: i32,
    emit: ghostty.formatter.Format,
) ![]u8 {
    const screen = vt.terminal.screens.active;
    const total: i64 = @intCast(screen.pages.total_rows);
    if (total <= 0) return try allocator.alloc(u8, 0);

    var s: i64 = if (range_start < 0) total + range_start else range_start;
    var e: i64 = if (range_end < 0) total + range_end else range_end;
    if (s < 0) s = 0;
    if (e >= total) e = total - 1;
    if (s > e or s >= total) return try allocator.alloc(u8, 0);

    const start_pin = screen.pages.pin(.{ .screen = .{ .x = 0, .y = @intCast(s) } }) orelse return try allocator.alloc(u8, 0);
    const last_x: u16 = if (vt.terminal.cols > 0) vt.terminal.cols - 1 else 0;
    const end_pin = screen.pages.pin(.{ .screen = .{ .x = last_x, .y = @intCast(e) } }) orelse start_pin;
    return try selectionFormattedAlloc(allocator, vt, ghostty.Selection.init(start_pin, end_pin, false), emit);
}

pub const CommandBlock = struct {
    prompt: []u8,
    command: []u8,
    output: []u8,
    exit_code: ?i32,
    row_start: u32,
    row_end: u32,

    pub fn deinit(self: *CommandBlock, allocator: std.mem.Allocator) void {
        allocator.free(self.prompt);
        allocator.free(self.command);
        allocator.free(self.output);
    }
};

pub fn freeCommandBlocks(allocator: std.mem.Allocator, blocks: []CommandBlock) void {
    for (blocks) |*b| b.deinit(allocator);
    allocator.free(blocks);
}

fn extractHighlightPlainAlloc(
    allocator: std.mem.Allocator,
    vt: *vt_mod.VT,
    sel: ghostty.Selection,
) ![]u8 {
    const z = try vt.terminal.screens.active.selectionString(allocator, .{ .sel = sel, .trim = true });
    defer allocator.free(z);
    const plain = std.mem.sliceTo(z, 0);
    if (vt.stretch.count > 0) {
        return stretch_mod.expandText(allocator, plain, &vt.stretch, vt.terminal.cols);
    }
    return try allocator.dupe(u8, plain);
}

fn extractPromptOnlyPlainAlloc(
    allocator: std.mem.Allocator,
    vt: *vt_mod.VT,
    prm_hl: ?ghostty.highlight.Untracked,
    inp_hl: ?ghostty.highlight.Untracked,
) ![]u8 {
    const prm = prm_hl orelse return try allocator.alloc(u8, 0);
    if (inp_hl) |inp| {
        const screen = vt.terminal.screens.active;
        const ps = screen.pages.pointFromPin(.screen, prm.start) orelse return try allocator.alloc(u8, 0);
        const is = screen.pages.pointFromPin(.screen, inp.start) orelse return try allocator.alloc(u8, 0);
        if (is.screen.y < ps.screen.y or (is.screen.y == ps.screen.y and is.screen.x <= ps.screen.x)) {
            return try allocator.alloc(u8, 0);
        }
        var end = inp.start;
        if (end.x > 0) {
            end.x -= 1;
        } else if (end.up(1)) |prev_row| {
            end = prev_row;
            if (vt.terminal.cols > 0) end.x = @intCast(vt.terminal.cols - 1);
        } else {
            return try allocator.alloc(u8, 0);
        }
        return extractHighlightPlainAlloc(allocator, vt, ghostty.Selection.init(prm.start, end, false));
    }
    return extractHighlightPlainAlloc(allocator, vt, ghostty.Selection.init(prm.start, prm.end, false));
}
pub fn lastCommandBlocksAlloc(allocator: std.mem.Allocator, vt: *vt_mod.VT, n: usize) !?[]CommandBlock {
    if (!hasMarks(vt)) return null;
    if (n == 0) return try allocator.alloc(CommandBlock, 0);

    const screen = vt.terminal.screens.active;
    const bottom = screen.pages.getBottomRight(.screen) orelse return null;

    var rev: std.ArrayList(CommandBlock) = .empty;
    errdefer {
        for (rev.items) |*b| b.deinit(allocator);
        rev.deinit(allocator);
    }

    var it = bottom.promptIterator(.left_up, null);
    var finished_idx: usize = 0;
    var first_pin = true;
    const active_prompt_unfinished = vt.prompt_seq > vt.command_end_seq;
    while (it.next()) |prompt_pin| {
        const is_first = first_pin;
        first_pin = false;
        const out_sel = promptOutputSelection(screen, prompt_pin);
        const inp_hl = screen.pages.highlightSemanticContent(prompt_pin, .input);
        const prm_hl = screen.pages.highlightSemanticContent(prompt_pin, .prompt);

        if (is_first and out_sel == null and (active_prompt_unfinished or inp_hl == null)) continue;

        const prompt_txt = try extractPromptOnlyPlainAlloc(allocator, vt, prm_hl, inp_hl);
        errdefer allocator.free(prompt_txt);

        const cmd_txt = if (inp_hl) |hl|
            try extractHighlightPlainAlloc(allocator, vt, ghostty.Selection.init(hl.start, hl.end, false))
        else
            try allocator.alloc(u8, 0);
        errdefer allocator.free(cmd_txt);

        const out_txt = if (out_sel) |sel|
            try extractHighlightPlainAlloc(allocator, vt, sel)
        else
            try allocator.alloc(u8, 0);
        errdefer allocator.free(out_txt);

        const row_start: u32 = if (screen.pages.pointFromPin(.screen, prompt_pin)) |pt| pt.screen.y else 0;
        const end_pin = if (out_sel) |sel|
            sel.end()
        else if (inp_hl) |hl|
            hl.end
        else if (prm_hl) |hl|
            hl.end
        else
            prompt_pin;
        const row_end: u32 = if (screen.pages.pointFromPin(.screen, end_pin)) |pt| pt.screen.y else row_start;

        const exit_code: ?i32 = if (is_first and vt.command_running)
            null
        else blk: {
            const c = vt.recentExitCode(finished_idx);
            finished_idx += 1;
            break :blk c;
        };

        try rev.append(allocator, .{
            .prompt = prompt_txt,
            .command = cmd_txt,
            .output = out_txt,
            .exit_code = exit_code,
            .row_start = row_start,
            .row_end = row_end,
        });
        if (rev.items.len >= n) break;
    }

    std.mem.reverse(CommandBlock, rev.items);
    return try rev.toOwnedSlice(allocator);
}

pub const CurrentPrompt = struct {
    prompt: []u8,
    input: []u8,
    row: u32,
    command_running: bool,

    pub fn deinit(self: *CurrentPrompt, allocator: std.mem.Allocator) void {
        allocator.free(self.prompt);
        allocator.free(self.input);
    }
};

/// Extract the newest OSC 133 prompt and currently typed input line.
pub fn currentPromptAlloc(allocator: std.mem.Allocator, vt: *vt_mod.VT) !?CurrentPrompt {
    if (!hasMarks(vt)) return null;
    const screen = vt.terminal.screens.active;
    const bottom = screen.pages.getBottomRight(.screen) orelse return null;
    var it = bottom.promptIterator(.left_up, null);
    const prompt_pin = it.next() orelse return null;

    const prm_hl = screen.pages.highlightSemanticContent(prompt_pin, .prompt);
    const inp_hl = screen.pages.highlightSemanticContent(prompt_pin, .input);

    const prompt_txt = try extractPromptOnlyPlainAlloc(allocator, vt, prm_hl, inp_hl);
    errdefer allocator.free(prompt_txt);

    const input_txt = if (inp_hl) |hl|
        try extractHighlightPlainAlloc(allocator, vt, ghostty.Selection.init(hl.start, hl.end, false))
    else
        try allocator.alloc(u8, 0);
    errdefer allocator.free(input_txt);

    const row: u32 = if (screen.pages.pointFromPin(.screen, prompt_pin)) |pt| pt.screen.y else 0;
    return .{
        .prompt = prompt_txt,
        .input = input_txt,
        .row = row,
        .command_running = vt.command_running,
    };
}

pub fn appendJsonString(allocator: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    try out.append(allocator, '"');
    for (text) |b| {
        switch (b) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f => {
                var buf: [6]u8 = undefined;
                const esc = std.fmt.bufPrint(&buf, "\\u{x:0>4}", .{b}) catch continue;
                try out.appendSlice(allocator, esc);
            },
            else => try out.append(allocator, b),
        }
    }
    try out.append(allocator, '"');
}

pub fn formatCommandBlocksJsonAlloc(allocator: std.mem.Allocator, blocks: []const CommandBlock) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, '[');
    for (blocks, 0..) |b, i| {
        if (i > 0) try out.append(allocator, ',');
        try out.appendSlice(allocator, "{\"prompt\":");
        try appendJsonString(allocator, &out, b.prompt);
        try out.appendSlice(allocator, ",\"command\":");
        try appendJsonString(allocator, &out, b.command);
        try out.appendSlice(allocator, ",\"output\":");
        try appendJsonString(allocator, &out, b.output);
        if (b.exit_code) |code| {
            var num_buf: [24]u8 = undefined;
            const s = std.fmt.bufPrint(&num_buf, ",\"exit_code\":{d}", .{code}) catch ",\"exit_code\":null";
            try out.appendSlice(allocator, s);
        } else {
            try out.appendSlice(allocator, ",\"exit_code\":null");
        }
        var row_buf: [64]u8 = undefined;
        const rows = std.fmt.bufPrint(&row_buf, ",\"row_start\":{d},\"row_end\":{d}}}", .{ b.row_start, b.row_end }) catch "}";
        try out.appendSlice(allocator, rows);
    }
    try out.append(allocator, ']');
    return out.toOwnedSlice(allocator);
}

pub fn formatCurrentPromptJsonAlloc(allocator: std.mem.Allocator, cur: CurrentPrompt) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"prompt\":");
    try appendJsonString(allocator, &out, cur.prompt);
    try out.appendSlice(allocator, ",\"input\":");
    try appendJsonString(allocator, &out, cur.input);
    var tail_buf: [64]u8 = undefined;
    const tail = std.fmt.bufPrint(&tail_buf, ",\"row\":{d},\"command_running\":{s}}}", .{
        cur.row,
        if (cur.command_running) "true" else "false",
    }) catch "}";
    try out.appendSlice(allocator, tail);
    return out.toOwnedSlice(allocator);
}

/// The output of the last `n` commands, oldest first.
///
/// `n == 1` is `lastOutputAlloc`. Beyond that the walk keeps going up, counting
/// a command boundary each time it crosses from one block into the one above,
/// and the selection runs from the oldest kept block's output to the newest.
/// One selection rather than n of them: consecutive blocks are contiguous rows,
/// so joining their text separately would only risk losing what sat between.
fn promptOutputSelection(screen: anytype, prompt_pin: ghostty.PageList.Pin) ?ghostty.Selection {
    const hl = screen.pages.highlightSemanticContent(prompt_pin, .output) orelse return null;
    return screen.selectOutput(hl.start);
}

fn promptHasInput(screen: anytype, prompt_pin: ghostty.PageList.Pin) bool {
    return screen.pages.highlightSemanticContent(prompt_pin, .input) != null;
}

const CommandSelection = union(enum) {
    none,
    empty,
    selection: ghostty.Selection,
};

fn lastCommandsSelection(vt: *vt_mod.VT, n: usize) CommandSelection {
    const screen = vt.terminal.screens.active;
    const bottom = screen.pages.getBottomRight(.screen) orelse return .none;
    const active_prompt_unfinished = vt.prompt_seq > vt.command_end_seq;
    if (n <= 1) {
        var it = bottom.promptIterator(.left_up, null);
        var first_pin = true;
        while (it.next()) |prompt_pin| {
            const is_first = first_pin;
            first_pin = false;
            if (promptOutputSelection(screen, prompt_pin)) |sel| return .{ .selection = sel };
            if (is_first and active_prompt_unfinished) continue;
            if (promptHasInput(screen, prompt_pin)) return .empty;
        }
        return .none;
    }
    if (!hasMarks(vt)) return .none;

    var it = bottom.promptIterator(.left_up, null);
    var newest_sel: ?ghostty.Selection = null;
    var oldest_sel: ?ghostty.Selection = null;
    var blocks: usize = 0;
    var first_pin = true;

    while (it.next()) |prompt_pin| {
        const is_first = first_pin;
        first_pin = false;
        const out_sel = promptOutputSelection(screen, prompt_pin);
        if (out_sel == null and ((is_first and active_prompt_unfinished) or !promptHasInput(screen, prompt_pin))) continue;
        if (out_sel) |s| {
            if (newest_sel == null) newest_sel = s;
            oldest_sel = s;
        }
        blocks += 1;
        if (blocks >= n) break;
    }

    const newest = newest_sel orelse return .empty;
    const oldest = oldest_sel orelse newest;
    return .{ .selection = ghostty.Selection.init(oldest.start(), newest.end(), false) };
}

pub fn lastCommandsAlloc(allocator: std.mem.Allocator, vt: *vt_mod.VT, n: usize) !?[:0]const u8 {
    return switch (lastCommandsSelection(vt, n)) {
        .none => null,
        .empty => try allocator.dupeSentinel(u8, "", 0),
        .selection => |sel| try vt.terminal.screens.active.selectionString(allocator, .{ .sel = sel, .trim = true }),
    };
}

pub fn lastCommandsFormattedAlloc(
    allocator: std.mem.Allocator,
    vt: *vt_mod.VT,
    n: usize,
    emit: ghostty.formatter.Format,
) !?[]u8 {
    return switch (lastCommandsSelection(vt, n)) {
        .none => null,
        .empty => try allocator.alloc(u8, 0),
        .selection => |sel| if (emit == .plain) blk: {
            const z = try vt.terminal.screens.active.selectionString(allocator, .{ .sel = sel, .trim = true });
            defer allocator.free(z);
            break :blk try allocator.dupe(u8, std.mem.sliceTo(z, 0));
        } else try formatSelectionAlloc(allocator, vt, sel, emit),
    };
}

pub fn lastOutputAlloc(allocator: std.mem.Allocator, vt: *vt_mod.VT) !?[:0]const u8 {
    return lastCommandsAlloc(allocator, vt, 1);
}

/// How many rows above the cursor this pane's prompt block begins, `+ 1`.
///
/// **The answer a shell cannot work out for itself.** A shell redraws its prompt by going back up
/// to the block's first row and writing it again, and the only thing it has to go on is a count it
/// kept while drawing. That count is a guess the moment anything else moves the cursor — a float
/// opening over the pane, a program that scrolled, a prompt with rows added above or below it — and
/// a guess that is one out deletes somebody else's line or leaves a stale copy of its own.
///
/// The mux is the one party that does not have to guess: `OSC 133;A` already stamped the row, and
/// it is still stamped however much has happened since. So it answers, and the shell asks.
///
/// Offset by one so that `0` is a real answer meaning *no prompt is marked* — a shell that gets it
/// falls back to its own count instead of waiting out a timeout for silence.
///
/// # The walk stops at output, and that is the whole safety of it
///
/// **A prompt mark further up the screen is not this prompt's.** Searching until *some* `.prompt`
/// turned up looked right, and was the worst answer possible when it was wrong: the shell was told
/// its block began where the *previous* command's block began, went back that far, and erased from
/// there — taking that command's frame and the whole of its output with it.
///
/// It is wrong more often than it looks, because a shell may legitimately un-mark its own prompt.
/// `OSC 133;C` stamps the row the cursor is on as output, and a key bound with `erase` — a key that
/// *is* a command — deliberately parks the cursor back at the top of its block before the command
/// starts. That row is the one `133;A` marked, so the block still on screen has no mark left by the
/// time anybody asks about it.
///
/// So what the walk goes back through is the block's own: `.input` and continuation rows are its,
/// and unmarked rows may be. A row marked as output is not, and reaching one means this block has
/// no mark of its own — which is a `0`, and a shell that counts for itself.
fn rowHasOutputText(pin: ghostty.PageList.Pin) bool {
    const cells = pin.cells(.all);
    for (cells) |cell| {
        if (cell.hasText() and cell.semantic_content == .output) return true;
    }
    return false;
}

pub fn rowsAboveCursor(vt: *vt_mod.VT) u32 {
    const screen = vt.terminal.screens.active;
    const cursor_y = vt.getCursor().y;
    var y: u32 = cursor_y;
    while (true) : (y -= 1) {
        const pin = screen.pages.pin(.{ .active = .{ .x = 0, .y = y } }) orelse return 0;
        switch (pin.rowAndCell().row.semantic_prompt) {
            .prompt => return cursor_y - y + 1,
            .prompt_continuation => {},
            .none => {
                if (rowHasOutputText(pin)) return 0;
            },
        }
        if (y == 0) return 0;
    }
}

fn setSemantic(vt: *vt_mod.VT, y: u32, semantic: anytype) !void {
    const pin = vt.terminal.screens.active.pages.pin(.{ .screen = .{ .x = 0, .y = y } }) orelse return error.UnknownPoint;
    pin.rowAndCell().row.semantic_prompt = semantic;
}

fn viewportY(vt: *vt_mod.VT) u32 {
    const screen = vt.terminal.screens.active;
    const point = screen.pages.pointFromPin(.screen, screen.pages.getTopLeft(.viewport)).?;
    return point.screen.y;
}

test "prompt jump is a no-op without marks" {
    var vt: vt_mod.VT = .{};
    try vt.init(std.testing.allocator, 8, 3);
    defer vt.deinit();
    try vt.feed("one\r\ntwo\r\nthree\r\nfour\r\n");

    const before = viewportY(&vt);
    try std.testing.expect(!jump(&vt, .previous));
    try std.testing.expectEqual(before, viewportY(&vt));
    try std.testing.expect((try lastOutputAlloc(std.testing.allocator, &vt)) == null);
}

test "prompt jump crosses scrollback and skips continuation marks" {
    var vt: vt_mod.VT = .{};
    try vt.init(std.testing.allocator, 8, 3);
    defer vt.deinit();
    try vt.feed("0\r\n1\r\n2\r\n3\r\n4\r\n5\r\n");
    try setSemantic(&vt, 1, .prompt);
    try setSemantic(&vt, 2, .prompt_continuation);
    try setSemantic(&vt, 4, .prompt);

    try std.testing.expect(jump(&vt, .previous));
    try std.testing.expectEqual(@as(u32, 1), viewportY(&vt));
    try std.testing.expect(!jump(&vt, .previous));
    try std.testing.expectEqual(@as(u32, 1), viewportY(&vt));
    try std.testing.expect(jump(&vt, .next));
    try std.testing.expectEqual(@as(u32, 4), viewportY(&vt));
}

test "copy last output follows OSC 133 lifecycle and handles empty output" {
    var vt: vt_mod.VT = .{};
    try vt.init(std.testing.allocator, 20, 6);
    defer vt.deinit();

    try vt.feed("\x1b]133;A\x07$ \x1b]133;B\x07echo one\r\n\x1b]133;C\x07one\r\n\x1b]133;D;0\x07\x1b]133;A\x07$ ");
    const first = (try lastOutputAlloc(std.testing.allocator, &vt)).?;
    defer std.testing.allocator.free(first);
    try std.testing.expectEqualStrings("one", first);

    try vt.feed("\x1b]133;B\x07true\r\n\x1b]133;C\x07\x1b]133;D;0\x07\x1b]133;A\x07$ ");
    const empty = (try lastOutputAlloc(std.testing.allocator, &vt)).?;
    defer std.testing.allocator.free(empty);
    try std.testing.expectEqualStrings("", empty);
}

test "OSC 133 marks and output survive resize reflow" {
    var vt: vt_mod.VT = .{};
    try vt.init(std.testing.allocator, 16, 5);
    defer vt.deinit();
    try vt.feed("\x1b]133;A\x07$ \x1b]133;B\x07printf\r\n\x1b]133;C\x07abcdefghijklmno\r\n\x1b]133;D;0\x07\x1b]133;A\x07$ ");

    try vt.resize(7, 5);
    const output = (try lastOutputAlloc(std.testing.allocator, &vt)).?;
    defer std.testing.allocator.free(output);
    try std.testing.expectEqualStrings("abcdefghijklmno", output);
}

test "hasMarks tells shell integration from a bare screen" {
    var vt: vt_mod.VT = .{};
    try vt.init(std.testing.allocator, 20, 6);
    defer vt.deinit();
    try vt.feed("plain output\r\nno marks here\r\n");
    try std.testing.expect(!hasMarks(&vt));

    try vt.feed("\x1b]133;A\x07$ ");
    try std.testing.expect(hasMarks(&vt));
}

test "lastLinesAlloc takes rows from the bottom, and clamps to what exists" {
    var vt: vt_mod.VT = .{};
    try vt.init(std.testing.allocator, 20, 4);
    defer vt.deinit();
    try vt.feed("one\r\ntwo\r\nthree\r\nfour\r\nfive\r\n");

    const two = (try lastLinesAlloc(std.testing.allocator, &vt, 2)).?;
    defer std.testing.allocator.free(two);
    try std.testing.expectEqualStrings("four\nfive", two);

    const one = (try lastLinesAlloc(std.testing.allocator, &vt, 1)).?;
    defer std.testing.allocator.free(one);
    try std.testing.expectEqualStrings("five", one);

    // More rows than exist is the whole history, not an error: a caller asking
    // for 500 lines of a 5-line pane wants the 5.
    const all = (try lastLinesAlloc(std.testing.allocator, &vt, 500)).?;
    defer std.testing.allocator.free(all);
    try std.testing.expect(std.mem.endsWith(u8, all, "five"));
    try std.testing.expect(std.mem.indexOf(u8, all, "one") != null);

    // Zero is a request for nothing, which is an answer, not a null.
    const none = (try lastLinesAlloc(std.testing.allocator, &vt, 0)).?;
    defer std.testing.allocator.free(none);
    try std.testing.expectEqualStrings("", none);
}

test "lastCommandsAlloc spans n command blocks, newest last" {
    var vt: vt_mod.VT = .{};
    try vt.init(std.testing.allocator, 20, 12);
    defer vt.deinit();

    // Three complete commands, each a full OSC 133 lifecycle.
    try vt.feed("\x1b]133;A\x07$ \x1b]133;B\x07echo a\r\n\x1b]133;C\x07aaa\r\n\x1b]133;D;0\x07");
    try vt.feed("\x1b]133;A\x07$ \x1b]133;B\x07echo b\r\n\x1b]133;C\x07bbb\r\n\x1b]133;D;0\x07");
    try vt.feed("\x1b]133;A\x07$ \x1b]133;B\x07echo c\r\n\x1b]133;C\x07ccc\r\n\x1b]133;D;0\x07\x1b]133;A\x07$ ");

    // One command is the last one only -- same answer as lastOutputAlloc.
    const one = (try lastCommandsAlloc(std.testing.allocator, &vt, 1)).?;
    defer std.testing.allocator.free(one);
    try std.testing.expectEqualStrings("ccc", one);

    // Two reaches back over the previous block and keeps both, in order.
    const two = (try lastCommandsAlloc(std.testing.allocator, &vt, 2)).?;
    defer std.testing.allocator.free(two);
    try std.testing.expect(std.mem.indexOf(u8, two, "bbb") != null);
    try std.testing.expect(std.mem.indexOf(u8, two, "ccc") != null);
    try std.testing.expect(std.mem.indexOf(u8, two, "bbb").? < std.mem.indexOf(u8, two, "ccc").?);
    // Not the one before that.
    try std.testing.expect(std.mem.indexOf(u8, two, "aaa") == null);

    // Asking for more blocks than the screen holds returns what there is.
    const many = (try lastCommandsAlloc(std.testing.allocator, &vt, 99)).?;
    defer std.testing.allocator.free(many);
    try std.testing.expect(std.mem.indexOf(u8, many, "aaa") != null);
    try std.testing.expect(std.mem.indexOf(u8, many, "ccc") != null);
}

test "lastCommandsAlloc is null on a screen with no marks" {
    var vt: vt_mod.VT = .{};
    try vt.init(std.testing.allocator, 20, 4);
    defer vt.deinit();
    try vt.feed("just output\r\nnothing marked\r\n");
    try std.testing.expect((try lastCommandsAlloc(std.testing.allocator, &vt, 3)) == null);
}

test "lastLinesFormattedAlloc emits plain, styled VT, and self-contained HTML" {
    var vt: vt_mod.VT = .{};
    try vt.init(std.testing.allocator, 24, 6);
    defer vt.deinit();
    try vt.feed("\x1b[1;31mRED_BOLD\x1b[0m\r\nplain\r\n");

    const plain = (try lastLinesFormattedAlloc(std.testing.allocator, &vt, 2, .plain)).?;
    defer std.testing.allocator.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "RED_BOLD") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "\x1b[") == null);

    const vt_out = (try lastLinesFormattedAlloc(std.testing.allocator, &vt, 2, .vt)).?;
    defer std.testing.allocator.free(vt_out);
    try std.testing.expect(std.mem.indexOf(u8, vt_out, "RED_BOLD") != null);
    try std.testing.expect(std.mem.indexOf(u8, vt_out, "\x1b[") != null);

    const html = (try lastLinesFormattedAlloc(std.testing.allocator, &vt, 2, .html)).?;
    defer std.testing.allocator.free(html);
    try std.testing.expect(std.mem.indexOf(u8, html, "<style>:root{") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "RED_BOLD") != null);
}

test "structured OSC 133 command blocks, current prompt, row range, and meta" {
    const alloc = std.testing.allocator;
    var vt: vt_mod.VT = .{};
    try vt.init(alloc, 30, 6);
    defer vt.deinit();
    vt.enableSemanticTracking();

    try vt.feed("\x1b]133;A\x07$ \x1b]133;B\x07echo ok\r\n\x1b]133;C\x07ok\r\n\x1b]133;D;0\x07");
    try vt.feed("\x1b]133;A\x07$ \x1b]133;B\x07false\r\n\x1b]133;C\x07err\r\n\x1b]133;D;7\x07");
    try vt.feed("\x1b]133;A\x07$ \x1b]133;B\x07typing now");

    const meta = collectMeta(&vt);
    try std.testing.expectEqual(@as(u16, 30), meta.cols);
    try std.testing.expectEqual(@as(u16, 6), meta.rows);
    try std.testing.expect(!meta.command_running);
    try std.testing.expectEqual(@as(?i32, 7), meta.last_exit_code);
    try std.testing.expectEqual(@as(u32, 3), meta.prompt_seq);
    try std.testing.expectEqual(@as(u32, 2), meta.command_end_seq);
    try std.testing.expect(meta.has_marks);

    const blocks = (try lastCommandBlocksAlloc(alloc, &vt, 2)).?;
    defer freeCommandBlocks(alloc, blocks);
    try std.testing.expectEqual(@as(usize, 2), blocks.len);
    try std.testing.expectEqualStrings("echo ok", blocks[0].command);
    try std.testing.expectEqualStrings("ok", blocks[0].output);
    try std.testing.expectEqual(@as(?i32, 0), blocks[0].exit_code);
    try std.testing.expectEqualStrings("false", blocks[1].command);
    try std.testing.expectEqualStrings("err", blocks[1].output);
    try std.testing.expectEqual(@as(?i32, 7), blocks[1].exit_code);

    var cur = (try currentPromptAlloc(alloc, &vt)).?;
    defer cur.deinit(alloc);
    try std.testing.expectEqualStrings("$", std.mem.trim(u8, cur.prompt, " "));
    try std.testing.expectEqualStrings("typing now", cur.input);

    const range = try rowRangeFormattedAlloc(alloc, &vt, 0, 1, .plain);
    defer alloc.free(range);
    try std.testing.expect(std.mem.indexOf(u8, range, "echo ok") != null);
    try std.testing.expect(std.mem.indexOf(u8, range, "ok") != null);

    const vp = try viewportFormattedAlloc(alloc, &vt, .plain);
    defer alloc.free(vp);
    try std.testing.expect(std.mem.indexOf(u8, vp, "typing now") != null);
}
