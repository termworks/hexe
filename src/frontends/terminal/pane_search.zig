//! Scrollback text search (PLAN.md 3.3) — a modal query over a pane's full
//! ghostty scrollback using `ghostty.search.Screen` (ScreenSearch), with match
//! navigation. Built as a self-contained state machine so its lifetime surface
//! (it holds a `*Screen` + tracked pins while active) stays isolated and is
//! torn down explicitly on every pane-lifecycle change by the owner.
//!
//! Flow: `enter` → type into `query` (phase `.typing`) → `run` builds the search
//! and jumps to the first match (phase `.results`) → `next`/`prev` navigate,
//! each scrolling the viewport to the match → `exit` frees the search.

const std = @import("std");
const ghostty = @import("ghostty-vt");
const core = @import("core");
const Pane = @import("pane.zig").Pane;

const ScreenSearch = ghostty.search.Screen;

pub const MAX_QUERY_LEN: usize = 256;

pub const PaneSearch = struct {
    active: bool = false,
    phase: enum { typing, results } = .typing,
    query: std.ArrayList(u8) = .empty,
    search: ?ScreenSearch = null,
    /// True once ScreenSearch.tick() has reached SearchComplete.
    complete: bool = true,
    /// Total matches found so far.
    match_count: usize = 0,
    /// 1-based position of the current match (0 = none selected).
    current: usize = 0,
    /// Viewport ranges of matches currently on screen (uncapped), refreshed on
    /// incremental progress or navigation.
    visible: std.ArrayList(MatchViewport) = .empty,

    pub fn deinit(self: *PaneSearch, allocator: std.mem.Allocator) void {
        self.clearSearch();
        self.visible.deinit(allocator);
        self.query.deinit(allocator);
        self.* = .{};
    }

    fn clearSearch(self: *PaneSearch) void {
        if (self.search) |*s| s.deinit();
        self.search = null;
        self.complete = true;
        self.match_count = 0;
        self.current = 0;
        self.visible.clearRetainingCapacity();
    }

    /// Begin a new search: activate, reset to the typing phase, clear the query.
    pub fn enter(self: *PaneSearch) void {
        self.clearSearch();
        self.query.clearRetainingCapacity();
        self.active = true;
        self.phase = .typing;
    }

    /// Tear down the search and deactivate. Safe to call when inactive. MUST be
    /// called before the searched pane is resized away, closed, or replaced —
    /// the search holds a `*Screen` and tracked pins into its pagelist.
    pub fn exit(self: *PaneSearch) void {
        self.clearSearch();
        self.active = false;
        self.phase = .typing;
    }

    pub fn appendText(self: *PaneSearch, allocator: std.mem.Allocator, text: []const u8) void {
        if (self.phase != .typing) return;
        if (self.query.items.len >= MAX_QUERY_LEN) return;
        const room = MAX_QUERY_LEN - self.query.items.len;
        const n = @min(room, text.len);
        self.query.appendSlice(allocator, text[0..n]) catch |err| {
            core.logging.logError("terminal", "failed to append search text", err);
        };
    }

    pub fn backspace(self: *PaneSearch) void {
        if (self.phase != .typing) return;
        if (self.query.items.len == 0) return;
        // Drop a whole trailing UTF-8 codepoint, not a single continuation byte.
        var i: usize = self.query.items.len;
        while (i > 0) {
            i -= 1;
            if (self.query.items[i] & 0xC0 != 0x80) break;
        }
        self.query.shrinkRetainingCapacity(i);
    }

    /// Run the search for the current query against the pane's active screen.
    /// Executes an initial bounded burst so typical scrollbacks complete immediately,
    /// while 16 MiB scrollbacks yield and continue incrementally via `step`.
    pub fn run(self: *PaneSearch, allocator: std.mem.Allocator, pane: *Pane) usize {
        self.clearSearch();
        self.phase = .results;
        if (self.query.items.len == 0) return 0;

        const screen = pane.vt.terminal.screens.active;
        const s = ScreenSearch.init(allocator, screen, self.query.items) catch |err| {
            core.logging.logError("terminal", "failed to init scrollback search", err);
            return 0;
        };
        self.search = s;
        self.complete = false;
        _ = self.step(allocator, pane, 4);
        return self.match_count;
    }

    /// Advance incremental scrollback search within `budget_ms`.
    /// Returns true if match count or visible highlights changed.
    pub fn step(self: *PaneSearch, allocator: std.mem.Allocator, pane: *Pane, budget_ms: i64) bool {
        const s = &(self.search orelse return false);
        if (self.complete) return false;

        const deadline = core.compat.milliTimestamp() + @max(budget_ms, 1);
        const before_count = self.match_count;
        var iterations: usize = 0;
        while (iterations < 64) : (iterations += 1) {
            s.tick() catch |err| switch (err) {
                error.FeedRequired => {
                    s.feed() catch |feed_err| {
                        core.logging.logError("terminal", "scrollback search feed failed", feed_err);
                        self.complete = true;
                        break;
                    };
                },
                error.SearchComplete => {
                    self.complete = true;
                    break;
                },
                else => {
                    core.logging.logError("terminal", "scrollback search tick failed", err);
                    self.complete = true;
                    break;
                },
            };
            if (iterations >= 4 and core.compat.milliTimestamp() >= deadline) break;
        }

        const new_count = s.matchesLen();
        self.match_count = new_count;
        if (self.current == 0 and new_count > 0 and (s.select(.next) catch false)) {
            self.current = 1;
            self.scrollToCurrent(pane);
        }
        if (new_count != before_count or self.complete) {
            self.refreshVisible(allocator, pane);
            return true;
        }
        return false;
    }

    /// Advance to the next (older) match, if any.
    pub fn next(self: *PaneSearch, allocator: std.mem.Allocator, pane: *Pane) void {
        if (self.search == null or self.current >= self.match_count) return;
        if (self.search.?.select(.next) catch false) {
            self.current += 1;
            self.scrollToCurrent(pane);
            self.refreshVisible(allocator, pane);
        }
    }

    /// Move to the previous (newer) match, if any.
    pub fn prev(self: *PaneSearch, allocator: std.mem.Allocator, pane: *Pane) void {
        if (self.search == null or self.current <= 1) return;
        if (self.search.?.select(.prev) catch false) {
            self.current -= 1;
            self.scrollToCurrent(pane);
            self.refreshVisible(allocator, pane);
        }
    }

    /// Recompute all on-screen match ranges after incremental progress or viewport movement.
    fn refreshVisible(self: *PaneSearch, allocator: std.mem.Allocator, pane: *Pane) void {
        self.visible.clearRetainingCapacity();
        if (self.search == null) return;
        const all = self.search.?.matches(allocator) catch return;
        defer allocator.free(all);
        const pages = &pane.vt.terminal.screens.active.pages;
        for (all) |hl| {
            const sp = pages.pointFromPin(.viewport, hl.startPin()) orelse continue;
            const ep = pages.pointFromPin(.viewport, hl.endPin()) orelse continue;
            self.visible.append(allocator, .{
                .sx = @intCast(sp.viewport.x),
                .sy = @intCast(sp.viewport.y),
                .ex = @intCast(ep.viewport.x),
                .ey = @intCast(ep.viewport.y),
            }) catch break;
        }
    }

    fn scrollToCurrent(self: *PaneSearch, pane: *Pane) void {
        const s = &(self.search orelse return);
        const hl = s.selectedMatch() orelse return;
        // Bring the match into the viewport. The pin is tracked into the
        // screen's pagelist so it stays valid across incidental scrollback
        // growth while the search is open.
        pane.vt.terminal.screens.active.scroll(.{ .pin = hl.startPin() });
    }

    /// Inclusive viewport-local cell bounds of the current match, or null if it
    /// is not currently in the pane's viewport. Coordinates are pane-local
    /// (0-based); the caller offsets by the pane's on-screen origin.
    pub const MatchViewport = struct { sx: u16, sy: u16, ex: u16, ey: u16 };

    pub fn currentMatchViewport(self: *PaneSearch, pane: *Pane) ?MatchViewport {
        if (self.search) |*s| {
            const hl = s.selectedMatch() orelse return null;
            const pages = &pane.vt.terminal.screens.active.pages;
            const sp = pages.pointFromPin(.viewport, hl.startPin()) orelse return null;
            const ep = pages.pointFromPin(.viewport, hl.endPin()) orelse return null;
            return .{
                .sx = @intCast(sp.viewport.x),
                .sy = @intCast(sp.viewport.y),
                .ex = @intCast(ep.viewport.x),
                .ey = @intCast(ep.viewport.y),
            };
        }
        return null;
    }
};

test "PaneSearch finds and counts matches in scrollback" {
    const testing = std.testing;
    var vt: core.VT = .{};
    try vt.init(testing.allocator, 80, 24);
    defer vt.deinit();

    try vt.feed("hello world\r\nfoo hello bar\r\nnothing here\r\n");

    var search: PaneSearch = .{};
    defer search.deinit(testing.allocator);
    search.enter();
    search.appendText(testing.allocator, "hello");
    try testing.expectEqualStrings("hello", search.query.items);

    var pane: Pane = .{ .x = 0, .y = 0, .width = 80, .height = 24 };
    pane.vt = vt;
    const count = search.run(testing.allocator, &pane);
    try testing.expectEqual(@as(usize, 2), count);
    try testing.expectEqual(@as(usize, 1), search.current);
    // Both matches sit in the 24-row viewport, so both are highlightable.
    try testing.expectEqual(@as(usize, 2), search.visible.items.len);

    // Navigation is bounded and moves the selection.
    search.next(testing.allocator, &pane);
    try testing.expectEqual(@as(usize, 2), search.current);
    search.next(testing.allocator, &pane); // already at last → no-op
    try testing.expectEqual(@as(usize, 2), search.current);
    search.prev(testing.allocator, &pane);
    try testing.expectEqual(@as(usize, 1), search.current);

    // The current match resolves to an inclusive viewport range spanning the
    // 5-cell "hello" needle on a single row.
    const mv = search.currentMatchViewport(&pane).?;
    try testing.expectEqual(mv.sy, mv.ey);
    try testing.expectEqual(@as(u16, 4), mv.ex - mv.sx);

    // Tear down the search while its borrowed screen is still alive (mirrors the
    // production lifecycle: exit before the pane's screen is freed). Then clear
    // the borrowed VT so the later `vt.deinit` is the sole owner that frees it.
    search.exit();
    pane.vt = .{};
}

test "PaneSearch query editing: append cap and utf8 backspace" {
    const testing = std.testing;
    var search: PaneSearch = .{};
    defer search.deinit(testing.allocator);
    search.enter();

    search.appendText(testing.allocator, "café");
    try testing.expectEqualStrings("café", search.query.items);
    search.backspace(); // drops 'é' (2 bytes) whole
    try testing.expectEqualStrings("caf", search.query.items);
}
