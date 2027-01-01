const std = @import("std");
const core = @import("core");
const ghostty = @import("ghostty-vt");
const vaxis = @import("vaxis");
const log = std.log.scoped(.terminal_input);

const State = @import("state.zig").State;
const Pane = @import("pane.zig").Pane;
const input = @import("input.zig");
const key_translate = @import("key_translate.zig");
const terminal_main = @import("main.zig");

const actions = @import("loop_actions.zig");
const loop_ipc = @import("loop_ipc.zig");
const keybinds = @import("keybinds.zig");
const keypad = @import("keypad.zig");
const loop_input_keys = @import("loop_input_keys.zig");
const loop_mouse = @import("loop_mouse.zig");
const dnd_drop = @import("dnd_drop.zig");
const popup_render = @import("popup_render.zig");

const tab_switch = @import("tab_switch.zig");
const startup_chooser = @import("startup_chooser.zig");
const state_sync = @import("state_sync.zig");

// Mouse helpers moved to loop_mouse.zig.

// libvaxis parser for structured input events.
var vaxis_parser: vaxis.Parser = .{};

const ParsedEventHead = struct {
    n: usize,
    event: ?vaxis.Event,
};

fn parseEventHead(state: *State, bytes: []const u8) ?ParsedEventHead {
    vaxis_parser.cursor_position_requests = &state.renderer.vx.cursor_position_requests;
    const parsed = input.parseEvent(&vaxis_parser, bytes, state.allocator) catch |err| {
        log.debug("failed to parse input event head: {}", .{err});
        return null;
    };
    if (parsed.n == 0) return null;
    return .{ .n = parsed.n, .event = parsed.event };
}

fn applyInputFlagsForEvent(state: *State, event: vaxis.Event) void {
    switch (event) {
        .paste_start => state.in_bracketed_paste = true,
        .paste_end => state.in_bracketed_paste = false,
        .cap_kitty_keyboard => state.renderer.vx.caps.kitty_keyboard = true,
        .cap_kitty_graphics => state.renderer.vx.caps.kitty_graphics = true,
        .cap_rgb => state.renderer.vx.caps.rgb = true,
        .cap_unicode => {
            state.renderer.vx.caps.unicode = .unicode;
            state.renderer.vx.screen.width_method = .unicode;
        },
        .cap_sgr_pixels => state.renderer.vx.caps.sgr_pixels = true,
        .cap_color_scheme_updates => state.renderer.vx.caps.color_scheme_updates = true,
        .cap_multi_cursor => state.renderer.vx.caps.multi_cursor = true,
        .cap_program_status => state.renderer.vx.caps.program_status = true,
        .terminal_version => |id| state.renderer.vx.setTerminalVersion(id),
        .cap_da1 => {
            state.renderer.vx.finishQueries();
        },
        else => {},
    }
}

fn isPopupBypassProtocolEvent(event: vaxis.Event, query_in_flight: bool) bool {
    return switch (event) {
        .paste_start,
        .paste_end,
        .cursor_position,
        .terminal_version,
        .cap_kitty_keyboard,
        .cap_kitty_graphics,
        .cap_rgb,
        .cap_unicode,
        .cap_sgr_pixels,
        .cap_color_scheme_updates,
        .cap_multi_cursor,
        .cap_program_status,
        .cap_da1,
        => true,
        .key_press => |k| query_in_flight and k.codepoint == vaxis.Key.f3,
        else => false,
    };
}

fn isModifierOnlyKey(cp: u21) bool {
    return cp == vaxis.Key.left_shift or cp == vaxis.Key.left_control or cp == vaxis.Key.left_alt or cp == vaxis.Key.left_super or
        cp == vaxis.Key.right_shift or cp == vaxis.Key.right_control or cp == vaxis.Key.right_alt or cp == vaxis.Key.right_super or
        cp == vaxis.Key.iso_level_3_shift or cp == vaxis.Key.iso_level_5_shift;
}

fn forwardSanitizedToFocusedPane(state: *State, bytes: []const u8, parsed_event: ?vaxis.Event) void {
    keybinds.forwardInputToFocusedPaneWithEvent(state, bytes, parsed_event);
}

fn mergeStdinTail(state: *State, input_bytes: []const u8) struct { merged: []const u8, owned: ?[]u8 } {
    if (state.stdin_tail.items.len == 0) return .{ .merged = input_bytes, .owned = null };

    // The continuation arrived, so the hold is over however this merge turns out.
    state.held_escape_deadline_ms = 0;

    const tl = state.stdin_tail.items.len;
    const total = tl + input_bytes.len;
    var tmp = state.allocator.alloc(u8, total) catch {
        state.stdin_tail.clearRetainingCapacity();
        return .{ .merged = input_bytes, .owned = null };
    };
    @memcpy(tmp[0..tl], state.stdin_tail.items);
    @memcpy(tmp[tl..total], input_bytes);
    state.stdin_tail.clearRetainingCapacity();
    return .{ .merged = tmp, .owned = tmp };
}

fn discardOversizedOscPrefix(state: *State, input_bytes: []const u8) []const u8 {
    if (!state.stdin_discard_osc) return input_bytes;

    for (input_bytes, 0..) |b, i| {
        const done = b == 0x07 or b == 0x9c or (state.stdin_discard_prev_esc and b == '\\');
        state.stdin_discard_prev_esc = b == 0x1b;
        if (done) {
            state.stdin_discard_osc = false;
            state.stdin_discard_prev_esc = false;
            return input_bytes[i + 1 ..];
        }
    }
    return &[_]u8{};
}

fn firstControlTrafficIndex(bytes: []const u8) ?usize {
    var first: ?usize = null;
    if (std.mem.indexOfScalar(u8, bytes, 0x1b)) |i| first = i;
    if (std.mem.indexOfScalar(u8, bytes, 0x9b)) |i| {
        if (first == null or i < first.?) first = i;
    }
    if (std.mem.indexOfScalar(u8, bytes, 0x9d)) |i| {
        if (first == null or i < first.?) first = i;
    }
    return first;
}

/// How long a lone trailing escape is held before it counts as a key press.
const HELD_ESCAPE_MS: i64 = 30;

/// Whether a lone escape ending a read may be the first byte of a terminal reply.
///
/// The parser reports a single escape as the escape KEY, so without this the rest of a reply
/// split across reads arrives as text and is typed into the focused pane -- which is how
/// `]4;155;rgb:9b9b/7575/8282` reaches a command line during a palette sweep.
///
/// Held whatever hexe is waiting for: the answers that arrive latest are the ones whose query has
/// already been retired, so "a reply is owed" is false in exactly the window that matters.
fn heldEscapeEndsRead(state: *State, inp: []const u8, at: usize) bool {
    if (state.delivering_held_escape) return false;
    return at + 1 == inp.len and inp[at] == 0x1b;
}

fn stashIncompleteParserTail(state: *State, inp: []const u8) []const u8 {
    var i: usize = 0;
    while (i < inp.len) {
        if (heldEscapeEndsRead(state, inp, i)) {
            state.held_escape_deadline_ms = core.compat.milliTimestamp() + HELD_ESCAPE_MS;
            return stashFromIndex(state, inp, i);
        }

        const res = input.parseEvent(&vaxis_parser, inp[i..], state.allocator) catch {
            i += 1;
            continue;
        };

        if (res.n == 0) {
            return stashFromIndex(state, inp, i);
        }
        freeParsedEventPayload(state, res.event);
        i += res.n;
    }

    return inp;
}

fn stashFromIndex(state: *State, inp: []const u8, start: usize) []const u8 {
    const tail = inp[start..];
    if (tail.len == 0) return inp;
    if (tail.len > core.constants.Sizes.max_clipboard_osc_bytes) {
        const starts_osc = (tail.len >= 2 and tail[0] == 0x1b and tail[1] == ']') or tail[0] == 0x9d;
        if (starts_osc) {
            state.stdin_discard_osc = true;
            state.stdin_discard_prev_esc = tail[tail.len - 1] == 0x1b;
        }
        state.stdin_tail.clearRetainingCapacity();
        return inp[0..start];
    }
    state.stdin_tail.clearRetainingCapacity();
    state.stdin_tail.appendSlice(state.allocator, tail) catch |err| {
        core.logging.logError("terminal", "failed to retain partial terminal input", err);
        state.stdin_tail.clearRetainingCapacity();
    };
    return inp[0..start];
}

fn handleParsedScrollAction(state: *State, action: input.ScrollAction) bool {
    const pane: ?*Pane = if (state.activeFloatingIndex()) |idx|
        state.view.float_views.items[idx]
    else
        state.currentLayout().getFocusedPane();
    if (pane == null) return false;

    const p = pane.?;
    if (p.vt.inAltScreen()) return false;

    const now = core.compat.milliTimestamp();
    const acceleration_timeout_ms: i64 = core.constants.Timing.mouse_acceleration_timeout;

    switch (action) {
        .page_up => {
            if (state.last_scroll_key == 5 and (now - state.last_scroll_time_ms) < acceleration_timeout_ms) {
                state.scroll_repeat_count = @min(state.scroll_repeat_count + 1, 20);
            } else {
                state.scroll_repeat_count = 0;
            }
            state.last_scroll_key = 5;
            state.last_scroll_time_ms = now;
            const scroll_amount: u32 = @min(5 + (@as(u32, state.scroll_repeat_count) * 3), 65);
            p.scrollUp(scroll_amount);
        },
        .page_down => {
            if (state.last_scroll_key == 6 and (now - state.last_scroll_time_ms) < acceleration_timeout_ms) {
                state.scroll_repeat_count = @min(state.scroll_repeat_count + 1, 20);
            } else {
                state.scroll_repeat_count = 0;
            }
            state.last_scroll_key = 6;
            state.last_scroll_time_ms = now;
            const scroll_amount: u32 = @min(5 + (@as(u32, state.scroll_repeat_count) * 3), 65);
            p.scrollDown(scroll_amount);
        },
        .home => p.scrollToTop(),
        .end => p.scrollToBottom(),
        .shift_up => p.scrollUp(1),
        .shift_down => p.scrollDown(1),
    }

    state.needs_render = true;
    return true;
}

fn forwardPasteToFocusedPane(state: *State, txt: []const u8) void {
    if (txt.len == 0) return;

    if (resolveFocusedPaneForInput(state)) |pane| {
        if (pane.popups.isBlocked()) return;
        if (state.sync_input and !state.paneIsFloating(pane)) {
            var it = state.currentLayout().splitIterator();
            while (it.next()) |p| {
                if (p.*.popups.isBlocked()) continue;
                if (p.*.isScrolled()) {
                    p.*.scrollToBottom();
                    state.needs_render = true;
                }
                sendEncodedPasteToPane(state, p.*, txt);
            }
            return;
        }
        if (pane.isScrolled()) {
            pane.scrollToBottom();
            state.needs_render = true;
        }
        sendEncodedPasteToPane(state, pane, txt);
    }
}

pub fn requestHostClipboard(state: *State) bool {
    const stdout = std.Io.File.stdout();
    var buf: [64]u8 = undefined;
    var writer = stdout.writerStreaming(core.compat.io(), &buf);
    state.pending_clipboard_refresh = true;
    state.renderer.vx.requestSystemClipboard(&writer.interface) catch {
        state.pending_clipboard_refresh = false;
        return false;
    };
    writer.interface.flush() catch {
        state.pending_clipboard_refresh = false;
        return false;
    };
    return true;
}

fn sendEncodedPasteToPane(state: *State, pane: *Pane, txt: []const u8) void {
    if (txt.len == 0) return;
    core.vt.setHostClipboard(txt);

    if (pane.vt.pasteViaMode5522(txt)) {
        const replies = pane.vt.takePtyResponses();
        if (replies.len > 0) {
            defer pane.vt.allocator.free(replies);
            state.writePaneInput(pane, replies);
        }
        return;
    }

    const opts = ghostty.input.PasteOptions.fromTerminal(&pane.vt.terminal);
    if (!ghostty.input.isSafePasteWith(txt, opts)) {
        if (std.mem.indexOf(u8, txt, "\x1b[201~") != null) {
            log.warn("paste contained bracketed-paste terminator; sanitizing via encodePaste", .{});
            state.notifications.show("Sanitized unsafe escape sequence in paste");
            state.needs_render = true;
        }
    }
    const vecs = ghostty.input.encodePaste(txt, opts) catch |err| switch (err) {
        error.MutableRequired => {
            const copy = state.allocator.dupe(u8, txt) catch |alloc_err| {
                core.logging.logError("terminal", "failed to allocate mutable paste buffer", alloc_err);
                state.notifications.show("Paste failed");
                state.needs_render = true;
                return;
            };
            defer state.allocator.free(copy);
            const parts = ghostty.input.encodePaste(copy, opts);
            for (parts) |part| {
                if (part.len == 0) continue;
                state.writePaneInput(pane, part);
            }
            return;
        },
    };

    for (vecs) |part| {
        if (part.len == 0) continue;
        state.writePaneInput(pane, part);
    }
}

fn beginBracketedPaste(state: *State) void {
    state.in_bracketed_paste = true;
    state.bracketed_paste_target_uuid = if (resolveFocusedPaneForInput(state)) |pane| pane.uuid else null;
    state.bracketed_paste_buf.clearRetainingCapacity();
}

fn appendBracketedPasteBytes(state: *State, bytes: []const u8) void {
    if (!state.in_bracketed_paste) return;
    if (bytes.len == 0) return;
    state.bracketed_paste_buf.appendSlice(state.allocator, bytes) catch |err| {
        core.logging.logError("terminal", "failed to buffer bracketed paste bytes", err);
        state.bracketed_paste_buf.clearRetainingCapacity();
        state.bracketed_paste_target_uuid = null;
        state.in_bracketed_paste = false;
        state.notifications.show("Paste aborted: out of memory");
        state.needs_render = true;
    };
}

fn finishBracketedPaste(state: *State) void {
    defer {
        state.in_bracketed_paste = false;
        state.bracketed_paste_target_uuid = null;
        state.bracketed_paste_buf.clearRetainingCapacity();
    }

    const uuid = state.bracketed_paste_target_uuid orelse return;
    const pane = state.findPaneByUuid(uuid) orelse return;
    if (pane.popups.isBlocked()) return;
    if (state.sync_input and !state.paneIsFloating(pane)) {
        var it = state.currentLayout().splitIterator();
        while (it.next()) |p| {
            if (p.*.popups.isBlocked()) continue;
            if (p.*.isScrolled()) {
                p.*.scrollToBottom();
                state.needs_render = true;
            }
            sendEncodedPasteToPane(state, p.*, state.bracketed_paste_buf.items);
        }
        return;
    }
    if (pane.isScrolled()) {
        pane.scrollToBottom();
        state.needs_render = true;
    }
    sendEncodedPasteToPane(state, pane, state.bracketed_paste_buf.items);
}

fn applyInBandWinsize(state: *State, ws: vaxis.Winsize) void {
    const cols = ws.cols;
    const rows = ws.rows;
    // A resize is also the moment the host's cell size can change under us: a
    // font size change moves the pixels without moving the rows and columns.
    const cell_changed = cols > 0 and rows > 0 and
        core.vt.setCellPixels(ws.x_pixel / cols, ws.y_pixel / rows);

    state.applyTerminalResize(cols, rows);

    // Every pane's pty reports a pixel geometry derived from that cell size, so
    // when only the cell size moved there is no cell-dimension change to carry
    // the news and the panes have to be told outright.
    if (cell_changed) syncPaneBackendSizes(state);
}

/// Re-send every pane's size to its pod. Splits of every tab, then floats --
/// the same set the Lua accessors call "all panes".
fn syncPaneBackendSizes(state: *State) void {
    for (state.view.tab_views.items) |*tab| {
        var it = tab.layout.splitIterator();
        while (it.next()) |p| {
            if (p.*.isAlive()) p.*.syncBackendSize();
        }
    }
    for (state.view.float_views.items) |p| {
        if (p.isAlive()) p.syncBackendSize();
    }
}

fn handleBlockedPopupInput(popups: anytype, parsed_event: ?vaxis.Event) bool {
    if (parsed_event) |ev| {
        return input.handlePopupEvent(popups, ev);
    }
    return false;
}

fn handleBlockedPopupInputInBounds(
    popups: anytype,
    parsed_event: ?vaxis.Event,
    cfg: anytype,
    bounds_x: u16,
    bounds_y: u16,
    bounds_w: u16,
    bounds_h: u16,
) bool {
    const ev = parsed_event orelse return false;
    if (ev == .mouse) {
        const m = ev.mouse;
        const active = popups.getActivePopup() orelse return false;
        if (active == .confirm) {
            const confirm = active.confirm;
            const col: u16 = if (m.col > 0) @intCast(m.col) else 0;
            const row: u16 = if (m.row > 0) @intCast(m.row) else 0;
            const hit = popup_render.confirmHitTest(confirm, cfg.confirm, bounds_x, bounds_y, bounds_w, bounds_h, col, row);
            switch (m.type) {
                .motion, .drag => {
                    if (hit == .yes) confirm.selected = .yes;
                    if (hit == .no) confirm.selected = .no;
                    return false;
                },
                .press => {
                    if (m.button == .left) {
                        if (hit == .yes) return popups.handleKey(.{ .char = 'y' }) == .dismissed;
                        if (hit == .no or hit == .outside) return popups.handleKey(.escape) == .dismissed;
                    }
                    return false;
                },
                else => return false,
            }
        }
        return false;
    }
    return input.handlePopupEvent(popups, ev);
}

fn freeParsedEventPayload(state: *State, parsed_event: ?vaxis.Event) void {
    const ev = parsed_event orelse return;
    switch (ev) {
        .paste => |txt| state.allocator.free(txt),
        else => {},
    }
}

fn resolveFocusedPaneForInput(state: *State) ?*Pane {
    if (state.activeFloatingIndex()) |idx| {
        const fpane = state.view.float_views.items[idx];
        const can_interact = if (state.paneParentTab(fpane)) |parent|
            parent == state.activeTabIndex()
        else
            true;
        if (state.paneVisibleOnTab(fpane, state.activeTabIndex()) and can_interact and state.isCurrentFamilyMember(fpane)) return fpane;
    }
    return state.currentLayout().getFocusedPane();
}

fn isTerminatedOscBytes(bytes: []const u8) bool {
    const header_len: usize = if (bytes.len >= 1 and bytes[0] == 0x9d)
        1
    else if (bytes.len >= 2 and bytes[0] == 0x1b and bytes[1] == ']')
        2
    else
        return false;
    const body = bytes[header_len..];
    if (body.len == 0) return false;
    if (body[body.len - 1] == 0x07 or body[body.len - 1] == 0x9c) return true;
    return body.len >= 2 and body[body.len - 2] == 0x1b and body[body.len - 1] == '\\';
}

fn isPaneFeedbackOscEvent(parsed_event: ?vaxis.Event, raw: []const u8) bool {
    if (!isTerminatedOscBytes(raw)) return false;
    const ev = parsed_event orelse return true;
    return std.meta.activeTag(ev) == .color_report;
}

/// Hand `raw` to the pane whose turn it is in the reply queue.
fn routeOscReplyToQueuedPane(state: *State, raw: []const u8) bool {
    if (state.terminal_query_in_flight) return false;

    harvestPendingOscReplies(state);
    const uuid = dequeueLiveOscReplyTarget(state) orelse return false;
    const pane = state.findPaneByUuid(uuid) orelse return false;
    state.writePaneInput(pane, raw);
    terminal_main.debugLogUuid(&uuid, "OSC feedback routed from terminal input len={d}", .{raw.len});
    return true;
}

fn routePaneFeedbackOscBytes(state: *State, raw: []const u8) bool {
    if (state.terminal_query_in_flight) return false;
    return routeOscReplyToQueuedPane(state, raw);
}

fn handleHostColorReport(state: *State, report: vaxis.Color.Report, raw: []const u8) bool {
    const key: @import("host_colors.zig").QueryKey = switch (report.kind) {
        .fg => .foreground,
        .bg => .background,
        .cursor => .cursor,
        .index => |index| .{ .palette = index },
    };
    switch (state.host_colors.handleReport(.{ .key = key, .value = report.value }, core.compat.milliTimestamp())) {
        .unowned => return false,
        .cached => |changed| {
            if (changed) {
                state.renderer.invalidate();
                state.needs_render = true;
            }
            return true;
        },
        .pane => |uuid| {
            if (state.findPaneByUuid(uuid)) |pane| state.writePaneInput(pane, raw);
            return true;
        },
    }
}

fn refreshAllHostColors(state: *State) void {
    const stdout = std.Io.File.stdout();
    var buffer: [1024]u8 = undefined;
    var writer = stdout.writerStreaming(core.compat.io(), &buffer);
    state.host_colors.queryAll(&writer.interface, core.compat.milliTimestamp()) catch |err| {
        core.logging.logError("terminal", "failed to refresh host colours", err);
    };
    writer.interface.flush() catch |err| {
        core.logging.logError("terminal", "failed to flush host colour refresh", err);
    };
}

fn replaceFromLocalLayout(state: *State) void {
    // Single-execution parse: the old canonical-then-legacy fallback ran the
    // .hexe.lua file twice, so its Lua side effects fired twice.
    //
    // This is the one path that grants what a file declared, because it is the
    // one reached by a person answering a prompt that named the request. Every
    // other caller parses the same file with nothing granted.
    const parsed = core.session_config.parseSessionLuaOnceApproving(
        state.allocator,
        ".hexe.lua",
        .{ .tools = true },
    ) catch {
        state.notifications.showFor("failed to parse .hexe.lua", 1500);
        return;
    };
    switch (parsed) {
        .layout => |layout_value| {
            var layout = layout_value;
            defer layout.deinit(state.allocator);
            applyLocalCanonicalLayout(state, &layout);
        },
        .legacy => |cfg_value| {
            var cfg = cfg_value;
            defer cfg.deinit(state.allocator);
            applyLocalLegacyConfig(state, &cfg);
        },
    }
}

fn applyLocalCanonicalLayout(state: *State, layout: *core.LayoutDef) void {
    if (state.runtime.setSessionName(layout.name)) {
        const identity_change = state.runtime.syncSessionIdentity() catch |err| blk: {
            core.logging.logError("terminal", "replaceFromLocalLayout: failed to sync session identity", err);
            break :blk null;
        };
        if (identity_change) |change| {
            var owned_change = change;
            defer owned_change.deinit(state.allocator);
        }
    }

    state.replaceWithLayoutDef(layout) catch {
        state.notifications.showFor("failed to apply local layout", 1500);
        return;
    };

    state.notifications.showFor("local layout loaded", 1200);
    state.needs_render = true;
    state.force_full_render = true;
}

fn applyLocalLegacyConfig(state: *State, cfg: *core.SessionConfig) void {
    if (cfg.name) |desired_name| {
        if (state.runtime.setSessionName(desired_name)) {
            const identity_change = state.runtime.syncSessionIdentity() catch |err| blk: {
                core.logging.logError("terminal", "replaceFromLocalLayout: failed to sync session identity", err);
                break :blk null;
            };
            if (identity_change) |change| {
                var owned_change = change;
                defer owned_change.deinit(state.allocator);
            }
        }
    }

    state.replaceWithSessionConfig(cfg.*, null) catch {
        state.notifications.showFor("failed to apply local layout", 1500);
        return;
    };

    state.notifications.showFor("local layout loaded", 1200);
    state.needs_render = true;
    state.force_full_render = true;
}

fn handleMuxLevelPopup(state: *State, parsed_event: ?vaxis.Event) bool {
    if (!state.popups.isBlocked()) return false;
    defer freeParsedEventPayload(state, parsed_event);

    if (handleBlockedPopupInputInBounds(&state.popups, parsed_event, &state.pop_config.carrier, 0, 0, state.term_width, state.term_height)) {
        // Check if this was a confirm/picker dialog for pending action
        if (state.pending_action) |action| {
            switch (action) {
                .adopt_choose => {
                    // Handle picker result for selecting orphaned pane
                    if (state.popups.getPickerResult()) |selected| {
                        if (state.runtime.orphanedPaneInfo(selected)) |orphan| {
                            state.runtime.setSelectedOrphanedPaneUuid(orphan.uuid);
                            // Now show confirm dialog
                            state.popups.clearResults();
                            if (!state.showConfirmOrNotify(.adopt_confirm, "Destroy current pane?")) {
                                state.runtime.setSelectedOrphanedPaneUuid(null);
                            }
                        } else {
                            state.pending_action = null;
                        }
                    } else if (state.popups.wasPickerCancelled()) {
                        state.pending_action = null;
                        state.popups.clearResults();
                    }
                },
                .adopt_confirm => {
                    // Handle confirm result for adopt action
                    if (state.popups.getConfirmResult()) |destroy_current| {
                        if (state.runtime.selectedOrphanedPaneUuid()) |uuid| {
                            actions.performAdopt(state, uuid, destroy_current);
                        }
                    }
                    state.pending_action = null;
                    state.runtime.setSelectedOrphanedPaneUuid(null);
                    state.popups.clearResults();
                },
                .layout_save_choose => {
                    if (state.popups.getPickerResult()) |selected| {
                        const scope: core.session_freeze.SaveScope = switch (selected) {
                            0 => .both,
                            1 => .global,
                            2 => .local,
                            else => .both,
                        };
                        @import("layout_picker.zig").saveCurrentSession(state, scope);
                    }
                    state.pending_action = null;
                    state.popups.clearResults();
                },
                .layout_load_picker => {
                    const selected = state.popups.getPickerResult();
                    const act = state.popups.getPickerAction();
                    state.pending_action = null;
                    state.popups.clearResults();
                    @import("layout_picker.zig").handleInMuxPicker(state, selected, act);
                },
                .layout_load_choose => {
                    const selected = state.popups.getPickerResult();
                    state.pending_action = null;
                    state.popups.clearResults();
                    if (selected) |choice| {
                        @import("layout_picker.zig").executeInMuxLoadChoice(state, choice);
                    }
                },
                .layout_delete_confirm => {
                    const confirmed = state.popups.getConfirmResult() orelse false;
                    state.pending_action = null;
                    state.popups.clearResults();
                    @import("layout_picker.zig").confirmDelete(state, confirmed, false);
                },
                .attention_choose => {
                    const selected = state.popups.getPickerResult();
                    const act = state.popups.getPickerAction();
                    state.pending_action = null;
                    state.popups.clearResults();
                    @import("attention.zig").handlePickerResult(state, selected, act);
                },
                .html_serve_scope => {
                    const selected = state.popups.getPickerResult();
                    state.pending_action = null;
                    state.popups.clearResults();
                    @import("html_server.zig").handleScopeResult(state, selected);
                },
                .html_serve_input => {
                    const raw_copy = if (state.popups.getInputResult()) |r| state.allocator.dupe(u8, r) catch null else null;
                    defer if (raw_copy) |r| state.allocator.free(r);
                    const cancelled = state.popups.wasInputCancelled();
                    state.pending_action = null;
                    state.popups.clearResults();
                    @import("html_server.zig").handleInputResult(state, raw_copy, cancelled);
                },
                .html_serve_menu => {
                    const selected = state.popups.getPickerResult();
                    state.pending_action = null;
                    state.popups.clearResults();
                    @import("html_server.zig").handleMenuResult(state, selected);
                },
                .startup_attach_confirm => {
                    // Bare `hexe`, level 1 with a single same-cwd session.
                    const attach = state.popups.getConfirmResult() orelse false;
                    const cancelled = state.popups.wasConfirmCancelled();
                    state.pending_action = null;
                    state.popups.clearResults();
                    if (attach) {
                        startup_chooser.attachSelected(state, 0);
                    } else if (cancelled) {
                        startup_chooser.abortChooser(state);
                    } else {
                        startup_chooser.levelTwo(state);
                    }
                },
                .startup_attach_choose => {
                    // Bare `hexe`, level 1 with several sessions.
                    const selected = state.popups.getPickerResult();
                    const act = state.popups.getPickerAction();
                    state.pending_action = null;
                    state.popups.clearResults();
                    if (selected) |idx| {
                        startup_chooser.attachSelected(state, idx);
                    } else if (act) |picker_act| {
                        startup_chooser.handlePickerAction(state, picker_act);
                    } else {
                        startup_chooser.levelTwo(state);
                    }
                },
                .attach_choose => {
                    // Interactive `hexe attach` (no args, `attach .`, or ambiguous prefix).
                    const selected = state.popups.getPickerResult();
                    const act = state.popups.getPickerAction();
                    state.pending_action = null;
                    state.popups.clearResults();
                    if (selected) |idx| {
                        startup_chooser.attachSelected(state, idx);
                    } else if (act) |picker_act| {
                        startup_chooser.handlePickerAction(state, picker_act);
                    } else {
                        startup_chooser.abortChooser(state);
                    }
                },
                .chooser_kill_confirm => {
                    const confirmed = state.popups.getConfirmResult() orelse false;
                    state.pending_action = null;
                    state.popups.clearResults();
                    startup_chooser.confirmKillSelected(state, confirmed);
                },
                .startup_saved_layouts_choose => {
                    const selected = state.popups.getPickerResult();
                    const act = state.popups.getPickerAction();
                    state.pending_action = null;
                    state.popups.clearResults();
                    @import("layout_picker.zig").handleStartupPicker(state, selected, act);
                },
                .startup_layout_delete_confirm => {
                    const confirmed = state.popups.getConfirmResult() orelse false;
                    state.pending_action = null;
                    state.popups.clearResults();
                    @import("layout_picker.zig").confirmDelete(state, confirmed, true);
                },
                .startup_layout_confirm => {
                    // Bare `hexe`, level 2: local .hexe.lua.
                    const load = state.popups.getConfirmResult() orelse false;
                    const cancelled = state.popups.wasConfirmCancelled();
                    state.pending_action = null;
                    state.popups.clearResults();
                    if (load) {
                        replaceFromLocalLayout(state);
                        startup_chooser.finishLayout(state, true);
                    } else if (cancelled) {
                        startup_chooser.abortChooser(state);
                    } else {
                        startup_chooser.finishPlain(state);
                    }
                },
                else => {
                    // Handle other confirm dialogs (exit/detach/disown/close)
                    if (state.popups.getConfirmResult()) |confirmed| {
                        if (confirmed) {
                            switch (action) {
                                .exit => state.running = false,
                                .exit_intent => {
                                    // Shell will exit itself; we only approve.
                                    // Arm a short window to skip the later "Shell exited" confirm.
                                    state.exit_intent_deadline_ms = core.compat.milliTimestamp() + 5000;
                                },
                                .detach => actions.performDetach(state),
                                .disown => actions.performDisown(state),
                                .close => actions.performClose(state),
                                .pane_close => {
                                    // Close split pane only (not tab).
                                    const layout = state.currentLayout();
                                    if (layout.splitCount() > 1) {
                                        const closing_pane = layout.getFocusedPane().?;
                                        const closing_uuid = closing_pane.uuid;
                                        var killed = true;
                                        state.runtime.killPane(closing_uuid) catch |err| {
                                            core.logging.logError("terminal", "killPane failed before split close", err);
                                            state.notifications.show("Close pane failed: session rejected pane kill");
                                            state.needs_render = true;
                                            killed = false;
                                        };
                                        if (killed) {
                                            state.clearTransientPaneState(closing_pane);
                                            _ = layout.closePaneLocal(closing_uuid);
                                            if (layout.getFocusedPane()) |new_pane| {
                                                state.applyFrontendPaneRemoved(closing_uuid, new_pane.uuid);
                                                state.syncPaneFocus(new_pane, null);
                                            } else {
                                                state.applyFrontendPaneRemoved(closing_uuid, null);
                                            }
                                        }
                                    }
                                },
                                else => {},
                            }
                        } else {
                            // User cancelled a shell-death exit; keep the session alive.
                            if (action == .exit and state.exit_from_shell_death) {
                                state.needs_respawn = true;
                            }
                        }

                        // Reply to a pending exit_intent request via SES.
                        if (action == .exit_intent) {
                            loop_ipc.sendExitIntentResultPub(state, confirmed, state.pending_exit_intent_request_id);
                            state.pending_exit_intent = false;
                            state.pending_exit_intent_request_id = 0;
                        }
                    }
                    state.pending_action = null;
                    state.exit_from_shell_death = false;
                    state.popups.clearResults();
                },
            }
        } else {
            loop_ipc.sendPopResponse(state);
        }
    }
    state.needs_render = true;
    return true;
}

fn handleTabLevelPopup(state: *State, parsed_event: ?vaxis.Event) bool {
    if (state.view.tab_views.items.len == 0) return false;
    const current_tab = &state.view.tab_views.items[state.activeTabIndex()];
    if (!current_tab.popups.isBlocked()) return false;
    defer freeParsedEventPayload(state, parsed_event);

    // Allow only tab switching while a tab popup is open.
    if (parsed_event) |ev_raw| {
        if (input.keyEventFromVaxisEvent(ev_raw)) |ev| {
            if (keybinds.handleKeyEvent(state, ev.mods, ev.key, ev.when, true)) {
                return true;
            }
        }
    }

    // Block everything else - handle popup input.
    if (handleBlockedPopupInputInBounds(&current_tab.popups, parsed_event, &state.pop_config.carrier, 0, 0, state.term_width, state.term_height)) {
        loop_ipc.sendPopResponse(state);
    }
    state.needs_render = true;
    return true;
}

/// Pane-scope popups, checked alongside the mux and tab levels. The only other
/// place a blocked pane popup gets input is LEVEL 3, which sits *after*
/// `dispatchParsedEvent` — and dispatch consumes any bound key and every
/// decoded-but-unmapped event, so a bound 'y'/Escape ran its binding instead of
/// answering the dialog and the popup waited out its timeout.
fn handlePaneLevelPopup(state: *State, parsed_event: ?vaxis.Event) bool {
    const pane = resolveFocusedPaneForInput(state) orelse return false;
    if (!pane.popups.isBlocked()) return false;
    defer freeParsedEventPayload(state, parsed_event);

    // Same escape hatch the tab level allows: tab switching still works.
    if (parsed_event) |ev_raw| {
        if (input.keyEventFromVaxisEvent(ev_raw)) |ev| {
            if (keybinds.handleKeyEvent(state, ev.mods, ev.key, ev.when, true)) {
                return true;
            }
        }
    }

    if (handleBlockedPopupInputInBounds(&pane.popups, parsed_event, &state.pop_config.pane, pane.x, pane.y, pane.width, pane.height)) {
        if (!dnd_drop.handlePendingConfirmResult(state, pane)) {
            loop_ipc.sendPopResponse(state);
        }
    }
    state.needs_render = true;
    return true;
}

fn appendFloatRenameText(state: *State, text: []const u8) void {
    if (text.len == 0) return;
    const max_len: usize = 64;
    if (state.float_rename_buf.items.len >= max_len) return;
    const remaining = max_len - state.float_rename_buf.items.len;
    const n = @min(text.len, remaining);
    state.float_rename_buf.appendSlice(state.allocator, text[0..n]) catch |err| {
        core.logging.logError("terminal", "failed to append float rename text", err);
        state.notifications.show("Rename failed");
        state.needs_render = true;
        return;
    };
    state.needs_render = true;
}

fn handleCopyModeParsedEvent(state: *State, parsed: ParsedEventHead) bool {
    if (!state.isCopyModeActive()) return false;
    const event = parsed.event orelse return true;
    return switch (event) {
        .mouse => false,
        // Copy mode ignores pasted text, but the payload is heap-allocated and
        // the caller only frees what it dispatches -- swallowing it here
        // without the free leaks the whole paste.
        .paste => |txt| blk: {
            state.allocator.free(txt);
            break :blk true;
        },
        .key_release => true,
        .key_press => |k| blk: {
            switch (k.codepoint) {
                vaxis.Key.escape, 'q' => state.exitCopyMode(),
                vaxis.Key.enter, 'y' => state.copyYank(),
                vaxis.Key.left, 'h' => state.copyMove(-1, 0),
                vaxis.Key.right, 'l' => state.copyMove(1, 0),
                vaxis.Key.up, 'k' => state.copyMove(0, -1),
                vaxis.Key.down, 'j' => state.copyMove(0, 1),
                'v', ' ' => state.copyToggleSelect(),
                else => {},
            }
            // Swallow every key while copy-mode is active.
            break :blk true;
        },
        else => true,
    };
}

fn handleTabRenameParsedEvent(state: *State, parsed: ParsedEventHead) bool {
    if (!state.isTabRenameActive()) return false;

    const event = parsed.event orelse return true;
    return switch (event) {
        .mouse => false,
        .paste => |txt| blk: {
            defer state.allocator.free(txt);
            state.appendTabRenameText(txt);
            break :blk true;
        },
        .key_release => true,
        .key_press => |k| blk: {
            switch (k.codepoint) {
                vaxis.Key.escape => {
                    state.cancelTabRename();
                    break :blk true;
                },
                vaxis.Key.enter => {
                    state.commitTabRename();
                    break :blk true;
                },
                vaxis.Key.backspace => {
                    state.backspaceTabRename();
                    break :blk true;
                },
                else => {},
            }

            if (k.text) |txt| {
                state.appendTabRenameText(txt);
                break :blk true;
            }

            const cp = k.base_layout_codepoint orelse k.codepoint;
            if (cp >= 32 and cp < 127) {
                const b: u8 = @intCast(cp);
                state.appendTabRenameText(&.{b});
            }
            break :blk true;
        },
        else => true,
    };
}

fn handleSearchModeParsedEvent(state: *State, parsed: ParsedEventHead) bool {
    if (!state.isSearchActive()) return false;

    const event = parsed.event orelse return true;
    return switch (event) {
        .mouse => false,
        .paste => |txt| blk: {
            defer state.allocator.free(txt);
            if (state.search_mode.phase == .typing) state.searchAppend(txt);
            break :blk true;
        },
        .key_release => true,
        .key_press => |k| blk: {
            // After the query is run, keys navigate matches instead of editing.
            if (state.search_mode.phase == .results) {
                switch (k.codepoint) {
                    vaxis.Key.escape, 'q' => state.exitSearchMode(),
                    'n', vaxis.Key.enter => state.searchNext(),
                    'N', 'p' => state.searchPrev(),
                    else => {},
                }
                break :blk true;
            }

            // Typing phase: edit the query.
            switch (k.codepoint) {
                vaxis.Key.escape => {
                    state.exitSearchMode();
                    break :blk true;
                },
                vaxis.Key.enter => {
                    state.searchRun();
                    break :blk true;
                },
                vaxis.Key.backspace => {
                    state.searchBackspace();
                    break :blk true;
                },
                else => {},
            }

            if (k.text) |txt| {
                state.searchAppend(txt);
                break :blk true;
            }

            const cp = k.base_layout_codepoint orelse k.codepoint;
            if (cp >= 32 and cp < 127) {
                const b: u8 = @intCast(cp);
                state.searchAppend(&.{b});
            }
            break :blk true;
        },
        else => true,
    };
}

fn handleFloatRenameParsedEvent(state: *State, parsed: ParsedEventHead) bool {
    if (state.float_rename_uuid == null) return false;

    const event = parsed.event orelse return true;
    return switch (event) {
        .mouse => false,
        .paste => |txt| blk: {
            defer state.allocator.free(txt);
            appendFloatRenameText(state, txt);
            break :blk true;
        },
        .key_release => true,
        .key_press => |k| blk: {
            switch (k.codepoint) {
                vaxis.Key.escape => {
                    state.clearFloatRename();
                    break :blk true;
                },
                vaxis.Key.enter => {
                    state.commitFloatRename();
                    break :blk true;
                },
                vaxis.Key.backspace => {
                    if (state.float_rename_buf.items.len > 0) {
                        _ = state.float_rename_buf.pop();
                        state.needs_render = true;
                    }
                    break :blk true;
                },
                else => {},
            }

            if (k.text) |txt| {
                appendFloatRenameText(state, txt);
                break :blk true;
            }

            const cp = k.base_layout_codepoint orelse k.codepoint;
            if (cp >= 32 and cp < 127) {
                const b: u8 = @intCast(cp);
                appendFloatRenameText(state, &.{b});
            }
            break :blk true;
        },
        else => true,
    };
}

const KeyDispatchResult = enum {
    consumed,
    quit,
    unhandled,
};

const ParsedDispatchResult = struct {
    consumed: bool,
    quit: bool,
    parsed_event: ?vaxis.Event,
    consumed_bytes: usize,
};

fn handleParsedNonKeyEvent(state: *State, ev: vaxis.Event) bool {
    switch (ev) {
        .mouse => |m| {
            _ = loop_mouse.handle(state, m);
            return true;
        },
        .mouse_leave => {
            loop_mouse.resetShape(state);
            return true;
        },
        .paste => |txt| {
            defer state.allocator.free(txt);
            core.vt.setHostClipboard(txt);
            if (state.pending_clipboard_refresh) {
                state.pending_clipboard_refresh = false;
                return true;
            }
            forwardPasteToFocusedPane(state, txt);
            return true;
        },
        .paste_start,
        .paste_end,
        => return true,
        .winsize => |ws| {
            applyInBandWinsize(state, ws);
            return true;
        },
        .color_scheme => |scheme| {
            const gs: ghostty.device_status.ColorScheme = switch (scheme) {
                .dark => .dark,
                .light => .light,
            };
            const changed = core.vt.setHostColorScheme(gs);
            if (changed) {
                const seq: []const u8 = switch (gs) {
                    .dark => "\x1b[?997;1n",
                    .light => "\x1b[?997;2n",
                };
                for (state.view.tab_views.items) |*tab| {
                    var it = tab.layout.splitIterator();
                    while (it.next()) |pane| {
                        if (pane.*.vt.terminal.modes.get(.report_color_scheme)) {
                            pane.*.write(seq) catch {};
                        }
                    }
                }
                for (state.view.float_views.items) |fpane| {
                    if (fpane.vt.terminal.modes.get(.report_color_scheme)) {
                        fpane.write(seq) catch {};
                    }
                }
            }
            refreshAllHostColors(state);
            state.renderer.invalidate();
            state.needs_render = true;
            return true;
        },
        .key_press => |k| return isModifierOnlyKey(k.codepoint),
        .key_release => |k| return isModifierOnlyKey(k.codepoint),
        .focus_in => {
            state.host_focused = true;
            if (resolveFocusedPaneForInput(state)) |pane| {
                state_sync.sendFocusEventToPane(state, pane, .gained);
            }
            return true;
        },
        .focus_out => {
            state.host_focused = false;
            if (resolveFocusedPaneForInput(state)) |pane| {
                state_sync.sendFocusEventToPane(state, pane, .lost);
            }
            return true;
        },
        .color_report,
        .cursor_position,
        .terminal_version,
        .cap_kitty_keyboard,
        .cap_kitty_graphics,
        .cap_rgb,
        .cap_unicode,
        .cap_sgr_pixels,
        .cap_color_scheme_updates,
        .cap_multi_cursor,
        .cap_program_status,
        .cap_da1,
        => return true,
    }
}

fn dispatchParsedEvent(state: *State, parsed: anytype) ParsedDispatchResult {
    if (parsed.n == 0) return .{ .consumed = false, .quit = false, .parsed_event = null, .consumed_bytes = 0 };
    if (parsed.event == null) return .{ .consumed = true, .quit = false, .parsed_event = null, .consumed_bytes = parsed.n };

    const ev = parsed.event.?;
    applyInputFlagsForEvent(state, ev);

    if (input.scrollActionFromVaxisEvent(ev)) |action| {
        if (handleParsedScrollAction(state, action)) {
            return .{ .consumed = true, .quit = false, .parsed_event = ev, .consumed_bytes = parsed.n };
        }
    }

    if (input.keyEventFromVaxisEvent(ev)) |key_ev| {
        switch (handleParsedKeyEvent(state, key_ev)) {
            .quit => return .{ .consumed = true, .quit = true, .parsed_event = ev, .consumed_bytes = parsed.n },
            .consumed => return .{ .consumed = true, .quit = false, .parsed_event = ev, .consumed_bytes = parsed.n },
            .unhandled => {
                // Never forward parser key-release bytes to panes.
                if (key_ev.when == .release) {
                    return .{ .consumed = true, .quit = false, .parsed_event = ev, .consumed_bytes = parsed.n };
                }
            },
        }
    }

    if (handleParsedNonKeyEvent(state, ev)) {
        return .{ .consumed = true, .quit = false, .parsed_event = ev, .consumed_bytes = parsed.n };
    }

    // If libvaxis decoded a key press that doesn't map to local BindKey
    // (for example PageUp/PageDown/Home/End/function keys), forward the
    // original bytes to the focused pane unchanged.
    switch (ev) {
        .key_press => |k| {
            // Never leak internal probe keys or bare modifier keys to panes.
            if ((state.terminal_query_in_flight and k.codepoint == vaxis.Key.f3) or isModifierOnlyKey(k.codepoint)) {
                return .{ .consumed = true, .quit = false, .parsed_event = ev, .consumed_bytes = parsed.n };
            }
            if (keybinds.keyTargetPane(state)) |pane| {
                var out: [64]u8 = undefined;
                if (key_translate.encodeVaxisKey(&out, k, .press, &pane.vt.terminal)) |encoded| {
                    keybinds.forwardInputToFocusedPaneWithEvent(state, encoded, null);
                    return .{ .consumed = true, .quit = false, .parsed_event = ev, .consumed_bytes = parsed.n };
                }
            }
            return .{ .consumed = false, .quit = false, .parsed_event = ev, .consumed_bytes = parsed.n };
        },
        .key_release => return .{ .consumed = true, .quit = false, .parsed_event = ev, .consumed_bytes = parsed.n },
        else => {},
    }

    // Parser-first policy: never forward decoded-but-unmapped events as raw bytes.
    return .{ .consumed = true, .quit = false, .parsed_event = ev, .consumed_bytes = parsed.n };
}

fn handleParsedKeyEvent(state: *State, ev: input.KeyEvent) KeyDispatchResult {
    if (loop_input_keys.checkExitKeyEvent(state, ev.mods, ev.key, ev.when)) {
        return .consumed;
    }

    if (ev.when == .press and ev.mods == 2 and @as(core.Config.BindKeyKind, ev.key) == .char and ev.key.char == 'q') {
        return .quit;
    }

    if (keybinds.handleKeyEvent(state, ev.mods, ev.key, ev.when, false)) {
        return .consumed;
    }

    // Require exact modifier matches for keybindings.
    // This prevents Alt+key from accidentally triggering Ctrl+Alt+key bindings.

    switch (ev.when) {
        .press => {
            keybinds.forwardKeyToPaneWithText(state, ev.mods, ev.key, ev.text_codepoint, .press);
            return .consumed;
        },
        // A release goes on only to a pane the protocol says may hear it.
        // `releaseAllowedForKey` consumes the press record either way, so a key
        // held down never leaves one behind to authorise a later release.
        .release => {
            if (keybinds.releaseAllowedForKey(state, ev.mods, ev.key)) {
                keybinds.forwardKeyToPaneWithText(state, ev.mods, ev.key, ev.text_codepoint, .release);
                return .consumed;
            }
            return .unhandled;
        },
        // Neither reaches here today. `keyEventFromVaxisEvent` produces only
        // press and release, because vaxis reads the Kitty event type solely to
        // ask "is it a 3?" -- a repeat arrives indistinguishable from a press.
        // hexe's own binds synthesise these from its key timers; panes do not
        // see them.
        .repeat, .hold => return .unhandled,
    }
}

fn firstOrParseAt(state: *State, inp: []const u8, offset: usize, first: ?ParsedEventHead) ?ParsedEventHead {
    if (offset == 0) return first;
    return parseEventHead(state, inp[offset..]);
}

fn handlePaneSelectLoop(state: *State, inp: []const u8, first_parsed: ?ParsedEventHead) void {
    var i: usize = 0;
    while (i < inp.len) {
        const parsed = firstOrParseAt(state, inp, i, first_parsed);
        if (parsed) |res| {
            i += res.n;
            if (res.event) |ev| applyInputFlagsForEvent(state, ev);
            _ = actions.handlePaneSelectEvent(state, res.event);
            freeParsedEventPayload(state, res.event);
            continue;
        }

        // Keep pane-select mode isolated on parser failures.
        i += 1;
    }
}

fn handleFocusedInputLoop(state: *State, inp: []const u8, first_parsed: ?ParsedEventHead) void {
    var i: usize = 0;
    while (i < inp.len) {
        var parsed_event_for_popup: ?vaxis.Event = null;
        var forward_bytes: ?[]const u8 = null;
        // Bytes consumed by the event that reaches the forwarding tail below.
        // Needed outside the `if (parsed)` block so the loop can advance past it.
        var forward_advance: usize = 0;

        // Parse once through libvaxis and dispatch key/scroll/mouse/control.
        const parsed = firstOrParseAt(state, inp, i, first_parsed);
        if (parsed) |res| {
            if (handleFloatRenameParsedEvent(state, res)) {
                i += res.n;
                continue;
            }

            if (handleTabRenameParsedEvent(state, res)) {
                i += res.n;
                continue;
            }

            if (handleCopyModeParsedEvent(state, res)) {
                i += res.n;
                continue;
            }

            if (handleSearchModeParsedEvent(state, res)) {
                i += res.n;
                continue;
            }

            if (state.in_bracketed_paste) {
                if (res.event) |ev| {
                    switch (ev) {
                        .paste_end => {
                            freeParsedEventPayload(state, res.event);
                            finishBracketedPaste(state);
                            i += res.n;
                            continue;
                        },
                        .paste_start => {
                            freeParsedEventPayload(state, res.event);
                            i += res.n;
                            continue;
                        },
                        else => {},
                    }
                }

                appendBracketedPasteBytes(state, inp[i .. i + res.n]);
                freeParsedEventPayload(state, res.event);
                i += res.n;
                continue;
            }

            if (res.event) |ev| {
                switch (ev) {
                    .paste_start => {
                        freeParsedEventPayload(state, res.event);
                        beginBracketedPaste(state);
                        i += res.n;
                        continue;
                    },
                    .paste_end => {
                        freeParsedEventPayload(state, res.event);
                        finishBracketedPaste(state);
                        i += res.n;
                        continue;
                    },
                    else => {},
                }
            }

            const raw_event = inp[i .. i + res.n];
            if (res.event) |event| {
                if (event == .color_report) {
                    // Hexe's own, or the pane that asked. An answer later than
                    // `host_colors.QUERY_TIMEOUT_MS` is nobody's, and handing one to the focused
                    // pane is how `rgb:` text reached a command line after a palette change.
                    if (!handleHostColorReport(state, event.color_report, raw_event)) {
                        _ = routeOscReplyToQueuedPane(state, raw_event);
                    }
                    freeParsedEventPayload(state, res.event);
                    i += res.n;
                    continue;
                }
            }
            if (isPaneFeedbackOscEvent(res.event, raw_event) and routePaneFeedbackOscBytes(state, raw_event)) {
                freeParsedEventPayload(state, res.event);
                i += res.n;
                continue;
            }

            const dispatch = dispatchParsedEvent(state, res);
            parsed_event_for_popup = dispatch.parsed_event;
            if (dispatch.quit) {
                state.running = false;
                return;
            }
            if (dispatch.consumed) {
                i += dispatch.consumed_bytes;
                continue;
            }

            forward_bytes = inp[i .. i + res.n];
            forward_advance = res.n;
        } else {
            // Fallback for terminals that may not decode a key into a parser
            // event: keep adhoc float exit keys responsive on raw bytes.
            if (loop_input_keys.checkExitKeyRawByte(state, inp[i])) {
                i += 1;
                continue;
            }
            // Parser-first policy: never forward undecoded bytes.
            // Keep rename mode isolated and drop unknown bytes in normal mode.
            i += 1;
            continue;
        }

        // ======================================================================
        // LEVEL 3: Focused pane (float or split) popup + input forwarding
        // ======================================================================
        if (resolveFocusedPaneForInput(state)) |pane| {
            if (pane.popups.isBlocked()) {
                if (handleBlockedPopupInputInBounds(&pane.popups, parsed_event_for_popup, &state.pop_config.pane, pane.x, pane.y, pane.width, pane.height)) {
                    if (!dnd_drop.handlePendingConfirmResult(state, pane)) {
                        loop_ipc.sendPopResponse(state);
                    }
                }
                state.needs_render = true;
                return;
            }
            if (pane.isScrolled()) {
                pane.scrollToBottom();
                state.needs_render = true;
            }
            if (forward_bytes) |bytes| {
                forwardSanitizedToFocusedPane(state, bytes, parsed_event_for_popup);
            }
        }
        // Advance and keep draining. This used to `return`, abandoning
        // inp[i + res.n ..] — so whenever one read() carried several events and
        // the first was an unmapped key (any codepoint > 0xFF that is not one of
        // the eight specials; see input.vaxisKeyToBindKey), every later event in
        // that batch was silently dropped. Holding Delete in a fullscreen app
        // delivers `\x1b[3~\x1b[3~\x1b[3~` in a single read and only the first
        // reached the pane. The 64KB pumpStdin buffer makes multi-event reads
        // routine under fast typing.
        i += forward_advance;
        // Defensive: a zero advance would spin forever. Unreachable today
        // (forward_advance is only set from a non-zero res.n) but the loop must
        // never be able to hang the UI.
        if (forward_advance == 0) i += 1;
    }
}

fn clearOscReplyCapture(state: *State) void {
    state.osc_reply_in_progress = false;
    state.osc_reply_prev_esc = false;
    state.osc_reply_target_uuid = null;
    state.osc_reply_buf.clearRetainingCapacity();
}

fn dequeueLiveOscReplyTarget(state: *State) ?[32]u8 {
    while (state.dequeueOscReplyTarget()) |uuid| {
        if (state.findPaneByUuid(uuid) != null) return uuid;
    }
    return null;
}

fn routeCapturedOscReply(state: *State) void {
    if (state.osc_reply_target_uuid) |uuid| {
        if (state.findPaneByUuid(uuid)) |pane| {
            state.writePaneInput(pane, state.osc_reply_buf.items);
        }
    }
}

fn clearCsiReplyCapture(state: *State) void {
    state.csi_reply_in_progress = false;
    state.csi_reply_target_uuid = null;
    state.csi_reply_buf.clearRetainingCapacity();
}

fn dequeueLiveCsiReplyTarget(state: *State) ?[32]u8 {
    while (state.dequeueCsiReplyTarget()) |uuid| {
        if (state.findPaneByUuid(uuid) != null) return uuid;
    }
    return null;
}

fn routeCapturedCsiReply(state: *State) void {
    if (state.csi_reply_target_uuid) |uuid| {
        if (state.findPaneByUuid(uuid)) |pane| {
            state.writePaneInput(pane, state.csi_reply_buf.items);
        }
    }
}

fn queuePaneCsiExpected(state: *State, pane: *Pane) bool {
    const n = pane.takeCsiExpectedResponses();
    if (n == 0) return false;
    var j: u16 = 0;
    while (j < n) : (j += 1) {
        state.enqueueCsiReplyTarget(pane.uuid);
    }
    return true;
}

fn queuePaneOscExpected(state: *State, pane: *Pane) bool {
    const n = pane.takeOscExpectedResponses();
    if (n == 0) return false;
    var j: u16 = 0;
    while (j < n) : (j += 1) {
        state.enqueueOscReplyTarget(pane.uuid);
    }
    return true;
}

fn harvestPendingCsiReplies(state: *State) void {
    // Drain pending CSI reply expectations from all panes.
    for (state.view.tab_views.items) |*tab| {
        var pane_it = tab.layout.splitIterator();
        while (pane_it.next()) |p| {
            const n = p.*.takeCsiExpectedResponses();
            if (n > 0) {
                var j: u16 = 0;
                while (j < n) : (j += 1) {
                    state.enqueueCsiReplyTarget(p.*.uuid);
                }
            }
        }
    }
    for (state.view.float_views.items) |fp| {
        const n = fp.takeCsiExpectedResponses();
        if (n > 0) {
            var j: u16 = 0;
            while (j < n) : (j += 1) {
                state.enqueueCsiReplyTarget(fp.uuid);
            }
        }
    }
}

fn harvestPendingOscReplies(state: *State) void {
    // Drain pending OSC reply expectations from all panes.
    for (state.view.tab_views.items) |*tab| {
        var pane_it = tab.layout.splitIterator();
        while (pane_it.next()) |p| {
            const n = p.*.takeOscExpectedResponses();
            if (n > 0) {
                var j: u16 = 0;
                while (j < n) : (j += 1) {
                    state.enqueueOscReplyTarget(p.*.uuid);
                }
            }
        }
    }
    for (state.view.float_views.items) |fp| {
        const n = fp.takeOscExpectedResponses();
        if (n > 0) {
            var j: u16 = 0;
            while (j < n) : (j += 1) {
                state.enqueueOscReplyTarget(fp.uuid);
            }
        }
    }
}

/// Device attributes are the only CSI query `pane_respond` forwards to the host;
/// every other shape it answers itself, so one arriving here is hexe's own.
fn parseForwardedPaneCsiReplyLen(inp: []const u8, start: usize) usize {
    const n = parseLikelyTerminalCsiReplyLen(inp, start);
    if (n == 0) return 0;
    return if (inp[start + n - 1] == 'c') n else 0;
}

fn parseLikelyTerminalCsiReplyLen(inp: []const u8, start: usize) usize {
    if (start >= inp.len) return 0;

    var i = start;
    const CSI_C1: u8 = 0x9b;
    if (inp[i] == 0x1b) {
        if (i + 1 >= inp.len or inp[i + 1] != '[') return 0;
        i += 2;
    } else if (inp[i] == CSI_C1) {
        i += 1;
    } else {
        return 0;
    }

    while (i < inp.len and inp[i] >= 0x30 and inp[i] <= 0x3f) : (i += 1) {}
    while (i < inp.len and inp[i] >= 0x20 and inp[i] <= 0x2f) : (i += 1) {}
    if (i >= inp.len) return 0;

    const final = inp[i];
    const seq = inp[start .. i + 1];

    if (final == 'c') {
        if (std.mem.indexOf(u8, seq, "[?") != null) return seq.len;
        if (std.mem.indexOf(u8, seq, "[>") != null) return seq.len;
        return 0;
    }
    if (final == 'n') {
        if (std.mem.endsWith(u8, seq, "0n") or std.mem.endsWith(u8, seq, "3n")) return seq.len;
        return 0;
    }
    if (final == 'R') {
        if (std.mem.indexOfScalar(u8, seq, ';') != null) return seq.len;
        return 0;
    }
    if (final == 'y') {
        if (std.mem.indexOf(u8, seq, "$y") != null) return seq.len;
        return 0;
    }
    if (final == 'u') {
        if (std.mem.indexOf(u8, seq, "[?") != null) return seq.len;
        return 0;
    }

    return 0;
}

/// Deliver a held escape once nothing has followed it.
///
/// Called from the loop body so the hold cannot outlive its window: the continuation it waits for
/// either arrives in the next read or never does, and an escape the user pressed must still reach
/// the pane.
pub fn flushHeldEscape(state: *State) void {
    if (state.held_escape_deadline_ms == 0) return;
    if (core.compat.milliTimestamp() < state.held_escape_deadline_ms) return;
    state.held_escape_deadline_ms = 0;
    if (state.stdin_tail.items.len == 0) return;

    const held = state.allocator.dupe(u8, state.stdin_tail.items) catch |err| {
        core.logging.logError("terminal", "failed to copy a held escape", err);
        state.stdin_tail.clearRetainingCapacity();
        return;
    };
    defer state.allocator.free(held);
    state.stdin_tail.clearRetainingCapacity();

    state.delivering_held_escape = true;
    defer state.delivering_held_escape = false;
    handleInput(state, held);
}

pub fn handleInput(state: *State, input_bytes: []const u8) void {
    if (input_bytes.len == 0) return;

    const available_input = discardOversizedOscPrefix(state, input_bytes);
    if (available_input.len == 0) return;
    var effective_input = available_input;

    if (state.drop_input_until_ms != 0 and core.compat.milliTimestamp() >= state.drop_input_until_ms) {
        // The float's trigger-key window closed without any input arriving, so
        // this batch is genuine user input — deliver it. Without this expiry the
        // arm sat pending forever and ate whatever was typed next.
        state.drop_input_until_ms = 0;
    }

    if (state.drop_input_until_ms != 0) {
        var keep_all = false;
        if (state.stdin_tail.items.len > 0) {
            keep_all = firstControlTrafficIndex(state.stdin_tail.items) != null;
        }

        if (!keep_all) {
            if (firstControlTrafficIndex(available_input)) |idx| {
                if (idx > 0) {
                    effective_input = available_input[idx..];
                }
            } else {
                // Plain trigger-key batch: drop it entirely.
                state.drop_input_until_ms = 0;
                state.stdin_tail.clearRetainingCapacity();
                vaxis_parser = .{};
                return;
            }
        }

        // Control/reply traffic is preserved (with optional plain-key prefix trimmed).
        if (effective_input.len == 0) {
            state.drop_input_until_ms = 0;
            state.stdin_tail.clearRetainingCapacity();
            vaxis_parser = .{};
            return;
        }
        state.drop_input_until_ms = 0;
    }

    // Stdin reads can split escape sequences. Merge with any pending tail first.
    const merged_res = mergeStdinTail(state, effective_input);
    defer if (merged_res.owned) |m| state.allocator.free(m);

    const ext_osc_res = consumeOuterExtOscReplies(state, merged_res.merged);
    defer if (ext_osc_res.owned) |m| state.allocator.free(m);
    const dnd_osc_res = dnd_drop.consumeOuterOsc72(state, ext_osc_res.bytes);
    defer if (dnd_osc_res.owned) |m| state.allocator.free(m);
    const osc_res = consumeOscReplyFromTerminal(state, dnd_osc_res.bytes);
    defer if (osc_res.owned) |m| state.allocator.free(m);
    const csi_res = consumeCsiReplyFromTerminal(state, osc_res.bytes);
    defer if (csi_res.owned) |m| state.allocator.free(m);
    const slice = csi_res.bytes;
    if (slice.len == 0) return;

    // Don't process (or forward) partial parser events.
    const stable = stashIncompleteParserTail(state, slice);
    if (stable.len == 0) return;

    const cpr_res = consumeCprRepliesFromTerminal(state, stable);
    defer if (cpr_res.owned) |m| state.allocator.free(m);
    const kp_res = normalizeKeypad(state, cpr_res.bytes);
    defer if (kp_res.owned) |m| state.allocator.free(m);
    const inp = kp_res.bytes;
    if (inp.len == 0) return;

    // Announce the chord before anything acts on it, so a subscriber sees what
    // was pressed even when a binding consumes it.
    loop_input_keys.emitKeyPresses(state, inp);

    // If any popup level is blocked, dispatch every parsed event in this read
    // batch through the active popup until either the batch is exhausted or the
    // popup dismisses. Dispatching only the first event dropped fast/batched
    // keystrokes (e.g., `/query` typed into a filterable picker).
    const any_popup_blocked = state.popups.isBlocked() or
        (state.view.tab_views.items.len > 0 and state.view.tab_views.items[state.activeTabIndex()].popups.isBlocked()) or
        (if (resolveFocusedPaneForInput(state)) |p| p.popups.isBlocked() else false);
    if (any_popup_blocked) {
        var pos: usize = 0;
        while (pos < inp.len) {
            const parsed = parseEventHead(state, inp[pos..]) orelse break;
            const raw_ev = inp[pos .. pos + parsed.n];
            pos += parsed.n;
            const ev = parsed.event orelse continue;
            switch (ev) {
                .winsize => |ws| {
                    applyInBandWinsize(state, ws);
                    continue;
                },
                .color_report => |report| {
                    _ = handleHostColorReport(state, report, raw_ev);
                    continue;
                },
                else => {
                    if (isPopupBypassProtocolEvent(ev, state.terminal_query_in_flight)) {
                        applyInputFlagsForEvent(state, ev);
                        continue;
                    }
                },
            }
            if (handleMuxLevelPopup(state, ev)) {
                if (!state.popups.isBlocked()) break;
                continue;
            }
            if (handleTabLevelPopup(state, ev)) {
                if (state.view.tab_views.items.len == 0 or
                    !state.view.tab_views.items[state.activeTabIndex()].popups.isBlocked()) break;
                continue;
            }
            if (handlePaneLevelPopup(state, ev)) {
                if (resolveFocusedPaneForInput(state)) |p| {
                    if (!p.popups.isBlocked()) break;
                } else break;
                continue;
            }
            freeParsedEventPayload(state, ev);
            break;
        }
        return;
    }

    const first_parsed = parseEventHead(state, inp);

    // A message overlay -- a link, a QR, whatever a plugin put up -- is
    // dismissed by the next keypress, which is then swallowed. Ignore mouse
    // motion, key releases, and winsize events so hover never dismisses it.
    if (state.overlays.hasMessage()) {
        if (first_parsed) |fp| {
            if (fp.event) |ev| {
                switch (ev) {
                    .key_press => {
                        _ = state.overlays.dismissMessages();
                        state.needs_render = true;
                        return;
                    },
                    .paste => {
                        freeParsedEventPayload(state, ev);
                        return;
                    },
                    else => {},
                }
            }
        }
    }

    // ==========================================================================
    // LEVEL 2.5: Pane select mode - captures all input
    // ==========================================================================
    if (state.overlays.isPaneSelectActive()) {
        handlePaneSelectLoop(state, inp, first_parsed);
        return;
    }

    handleFocusedInputLoop(state, inp, first_parsed);
}

pub fn switchToTab(state: *State, new_tab: usize) void {
    tab_switch.switchToTab(state, new_tab);
}

const OscConsumeResult = struct {
    bytes: []const u8,
    owned: ?[]u8 = null,
};

/// Consume outer terminal `OSC 44000/44200/44600/44700` replies and `OSC 44700;ev;` gesture events.
fn consumeOuterExtOscReplies(state: *State, raw_inp: []const u8) OscConsumeResult {
    const p44000 = "\x1b]44000;have;";
    const p44200 = "\x1b]44200;have;";
    const p44600 = "\x1b]44600;have;";
    const p44700_have = "\x1b]44700;have;";
    const p44700_ev = "\x1b]44700;ev;";

    var combined: ?[]u8 = null;
    defer if (combined) |c| state.allocator.free(c);
    var inp: []const u8 = raw_inp;
    if (state.gesture_sync.partial_osc.items.len > 0) {
        const plen = state.gesture_sync.partial_osc.items.len;
        const buf = state.allocator.alloc(u8, plen + raw_inp.len) catch return .{ .bytes = raw_inp };
        @memcpy(buf[0..plen], state.gesture_sync.partial_osc.items);
        @memcpy(buf[plen..], raw_inp);
        state.gesture_sync.partial_osc.clearRetainingCapacity();
        combined = buf;
        inp = buf;
    }

    if (std.mem.indexOf(u8, inp, "\x1b]44") == null) {
        if (combined) |c| {
            combined = null;
            return .{ .bytes = c, .owned = c };
        }
        return .{ .bytes = inp };
    }

    const out = state.allocator.alloc(u8, inp.len) catch return .{ .bytes = raw_inp };
    var out_i: usize = 0;
    var consumed_any = false;
    var i: usize = 0;
    while (i < inp.len) {
        const rest = inp[i..];
        const is_44000 = std.mem.startsWith(u8, rest, p44000);
        const is_44200 = !is_44000 and std.mem.startsWith(u8, rest, p44200);
        const is_44600 = !is_44000 and !is_44200 and std.mem.startsWith(u8, rest, p44600);
        const is_44700_have = !is_44000 and !is_44200 and !is_44600 and std.mem.startsWith(u8, rest, p44700_have);
        const is_44700_ev = !is_44000 and !is_44200 and !is_44600 and !is_44700_have and std.mem.startsWith(u8, rest, p44700_ev);
        if (is_44000 or is_44200 or is_44600 or is_44700_have or is_44700_ev) {
            var j: usize = 2;
            var term_len: usize = 0;
            while (j < rest.len) : (j += 1) {
                if (rest[j] == 0x07) {
                    term_len = 1;
                    break;
                }
                if (rest[j] == 0x1b and j + 1 < rest.len and rest[j + 1] == '\\') {
                    term_len = 2;
                    break;
                }
            }
            if (term_len > 0) {
                const body = rest[2..j];
                if (core.outer_caps.OuterExtOscCaps.isDisabled()) {
                    // Ignore outer OSC 44xxx replies/events when NO_OSC44XXX is active.
                } else if (is_44700_ev) {
                    state.gesture_sync.handleEvent(state, body);
                } else {
                    const prev = state.outer_ext_caps;
                    if (state.outer_ext_caps.applyOscReply(body)) {
                        const changed = prev.has_44104 != state.outer_ext_caps.has_44104 or
                            prev.has_44200 != state.outer_ext_caps.has_44200 or
                            prev.has_44300 != state.outer_ext_caps.has_44300 or
                            prev.has_44205 != state.outer_ext_caps.has_44205 or
                            prev.has_44600 != state.outer_ext_caps.has_44600 or
                            prev.has_44700 != state.outer_ext_caps.has_44700 or
                            prev.has_stack_ctx != state.outer_ext_caps.has_stack_ctx or
                            prev.window_pad != state.outer_ext_caps.window_pad;
                        if (prev.has_44700 != state.outer_ext_caps.has_44700 and state.outer_ext_caps.has_44700) {
                            state.gesture_sync.markDirty();
                        }
                        if (changed) {
                            @import("pane_output.zig").setOuterExtCaps(state.outer_ext_caps);
                            if (state.outer_ext_caps.has_44200 or state.outer_ext_caps.has_44104 or state.outer_ext_caps.has_44500) {
                                var spec_buf: [256]u8 = undefined;
                                core.compat.setEnvVar("TERM_EXT_OSC", state.outer_ext_caps.childExtOscSpec(&spec_buf));
                            }
                            state.last_z0_valid = false;
                            state.force_full_render = true;
                            state.needs_render = true;
                        }
                    }
                }
                consumed_any = true;
                i += j + term_len;
                continue;
            } else if (rest.len < 512) {
                // Split read across chunks: hold incomplete OSC 44xxx tail until next read.
                state.gesture_sync.partial_osc.appendSlice(state.allocator, rest) catch {};
                consumed_any = true;
                break;
            }
        }
        out[out_i] = inp[i];
        out_i += 1;
        i += 1;
    }

    if (!consumed_any) {
        if (combined) |c| {
            state.allocator.free(out);
            combined = null;
            return .{ .bytes = c, .owned = c };
        }
        state.allocator.free(out);
        return .{ .bytes = raw_inp };
    }
    if (out_i == 0) {
        state.allocator.free(out);
        return .{ .bytes = &[_]u8{} };
    }
    return .{ .bytes = out[0..out_i], .owned = out };
}

fn consumeOscReplyFromTerminal(state: *State, inp: []const u8) OscConsumeResult {
    harvestPendingOscReplies(state);

    if (inp.len == 0) return .{ .bytes = inp };
    if (!state.osc_reply_in_progress and state.osc_reply_targets.items.len == 0) {
        return .{ .bytes = inp };
    }

    const ESC: u8 = 0x1b;
    const BEL: u8 = 0x07;

    const out = state.allocator.alloc(u8, inp.len) catch |err| {
        core.logging.logError("terminal", "failed to allocate OSC reply filter buffer", err);
        return .{ .bytes = inp };
    };
    var out_i: usize = 0;
    var consumed_any = false;

    var i: usize = 0;
    while (i < inp.len) {
        if (!state.osc_reply_in_progress and state.osc_reply_targets.items.len == 0) {
            const starts_esc_osc = i + 1 < inp.len and inp[i] == ESC and inp[i + 1] == ']';
            if (starts_esc_osc) {
                harvestPendingOscReplies(state);
            }
        }

        if (!state.osc_reply_in_progress and state.osc_reply_targets.items.len > 0) {
            const starts_esc_osc = i + 1 < inp.len and inp[i] == ESC and inp[i + 1] == ']';
            if (!starts_esc_osc) {
                out[out_i] = inp[i];
                out_i += 1;
                i += 1;
                continue;
            }

            state.osc_reply_target_uuid = dequeueLiveOscReplyTarget(state);
            if (state.osc_reply_target_uuid == null) {
                out[out_i] = inp[i];
                out_i += 1;
                i += 1;
                continue;
            }
            state.osc_reply_in_progress = true;
            state.osc_reply_prev_esc = false;
            state.osc_reply_buf.clearRetainingCapacity();

            state.osc_reply_buf.append(state.allocator, ESC) catch {
                clearOscReplyCapture(state);
                out[out_i] = inp[i];
                out_i += 1;
                i += 1;
                continue;
            };
            state.osc_reply_buf.append(state.allocator, ']') catch {
                clearOscReplyCapture(state);
                out[out_i] = inp[i];
                out_i += 1;
                i += 1;
                continue;
            };
            i += 2;
            consumed_any = true;
            continue;
        }

        if (!state.osc_reply_in_progress) {
            out[out_i] = inp[i];
            out_i += 1;
            i += 1;
            continue;
        }

        const b = inp[i];
        if (state.osc_reply_prev_esc and b != '\\') {
            clearOscReplyCapture(state);
            if (out_i < i) {
                out[out_i] = ESC;
                out_i += 1;
            }
            continue;
        }
        if (b == 0x03 or b == 0x18 or b == 0x1a or b == 0x0a or b == 0x0d) {
            clearOscReplyCapture(state);
            out[out_i] = b;
            out_i += 1;
            i += 1;
            continue;
        }
        state.osc_reply_buf.append(state.allocator, b) catch {
            clearOscReplyCapture(state);
            i += 1;
            continue;
        };
        consumed_any = true;

        var done = false;
        if (b == BEL) {
            done = true;
        } else if (state.osc_reply_prev_esc and b == '\\') {
            done = true;
        }
        state.osc_reply_prev_esc = (b == ESC);

        if (state.osc_reply_buf.items.len > core.constants.Sizes.max_clipboard_osc_bytes) {
            clearOscReplyCapture(state);
            i += 1;
            continue;
        }

        if (done) {
            routeCapturedOscReply(state);
            clearOscReplyCapture(state);
        }

        i += 1;
    }

    if (!consumed_any) {
        state.allocator.free(out);
        return .{ .bytes = inp };
    }
    if (out_i == 0) {
        state.allocator.free(out);
        return .{ .bytes = &[_]u8{} };
    }
    if (out_i == inp.len) {
        state.allocator.free(out);
        return .{ .bytes = inp };
    }

    const trimmed = state.allocator.alloc(u8, out_i) catch |err| {
        core.logging.logError("terminal", "failed to allocate trimmed OSC reply filter buffer", err);
        state.allocator.free(out);
        return .{ .bytes = inp };
    };
    @memcpy(trimmed, out[0..out_i]);
    state.allocator.free(out);
    return .{ .bytes = trimmed, .owned = trimmed };
}

fn consumeCsiReplyFromTerminal(state: *State, inp: []const u8) OscConsumeResult {
    harvestPendingCsiReplies(state);

    if (inp.len == 0) return .{ .bytes = inp };

    const ESC: u8 = 0x1b;
    const CSI_C1: u8 = 0x9b;

    const out = state.allocator.alloc(u8, inp.len) catch |err| {
        core.logging.logError("terminal", "failed to allocate CSI reply filter buffer", err);
        return .{ .bytes = inp };
    };
    var out_i: usize = 0;
    var consumed_any = false;

    var i: usize = 0;
    while (i < inp.len) {
        if (!state.csi_reply_in_progress and state.csi_reply_targets.items.len == 0 and
            !state.terminal_query_in_flight)
        {
            if (state.activeFloatingIndex()) |idx| {
                if (idx < state.view.float_views.items.len) {
                    const fp = state.view.float_views.items[idx];
                    const can_interact = if (state.paneParentTab(fp)) |parent| parent == state.activeTabIndex() else true;
                    if (state.paneVisibleOnTab(fp, state.activeTabIndex()) and can_interact and state.isCurrentFamilyMember(fp)) {
                        const n = parseForwardedPaneCsiReplyLen(inp, i);
                        if (n > 0) {
                            fp.write(inp[i .. i + n]) catch |err| {
                                terminal_main.debugLogUuid(&fp.uuid, "CSI reply forwarding write failed: {s}", .{@errorName(err)});
                            };
                            consumed_any = true;
                            i += n;
                            continue;
                        }
                    }
                }
            }
        }

        if (!state.csi_reply_in_progress and state.csi_reply_targets.items.len == 0) {
            const starts_esc_csi = i + 1 < inp.len and inp[i] == ESC and inp[i + 1] == '[';
            const starts_c1_csi = inp[i] == CSI_C1;
            if (starts_esc_csi or starts_c1_csi) {
                // Reply can race ahead of bookkeeping in the same loop tick.
                harvestPendingCsiReplies(state);
            }
        }

        if (!state.csi_reply_in_progress and state.csi_reply_targets.items.len > 0) {
            const starts_esc_csi = i + 1 < inp.len and inp[i] == ESC and inp[i + 1] == '[';
            const starts_c1_csi = inp[i] == CSI_C1;
            if (!starts_esc_csi and !starts_c1_csi) {
                out[out_i] = inp[i];
                out_i += 1;
                i += 1;
                continue;
            }

            state.csi_reply_target_uuid = dequeueLiveCsiReplyTarget(state);
            if (state.csi_reply_target_uuid == null) {
                out[out_i] = inp[i];
                out_i += 1;
                i += 1;
                continue;
            }
            state.csi_reply_in_progress = true;
            state.csi_reply_buf.clearRetainingCapacity();

            if (starts_esc_csi) {
                state.csi_reply_buf.append(state.allocator, ESC) catch {
                    clearCsiReplyCapture(state);
                    out[out_i] = inp[i];
                    out_i += 1;
                    i += 1;
                    continue;
                };
                state.csi_reply_buf.append(state.allocator, '[') catch {
                    clearCsiReplyCapture(state);
                    out[out_i] = inp[i];
                    out_i += 1;
                    i += 1;
                    continue;
                };
                consumed_any = true;
                i += 2;
                continue;
            }

            state.csi_reply_buf.append(state.allocator, CSI_C1) catch {
                clearCsiReplyCapture(state);
                out[out_i] = inp[i];
                out_i += 1;
                i += 1;
                continue;
            };
            consumed_any = true;
            i += 1;
            continue;
        }

        if (!state.csi_reply_in_progress) {
            out[out_i] = inp[i];
            out_i += 1;
            i += 1;
            continue;
        }

        const b = inp[i];
        state.csi_reply_buf.append(state.allocator, b) catch {
            clearCsiReplyCapture(state);
            i += 1;
            continue;
        };
        consumed_any = true;

        if (b >= 0x40 and b <= 0x7e) {
            routeCapturedCsiReply(state);
            clearCsiReplyCapture(state);
        } else if (state.csi_reply_buf.items.len > 512) {
            clearCsiReplyCapture(state);
        }

        i += 1;
    }

    if (!consumed_any) {
        state.allocator.free(out);
        return .{ .bytes = inp };
    }
    if (out_i == 0) {
        state.allocator.free(out);
        return .{ .bytes = &[_]u8{} };
    }
    if (out_i == inp.len) {
        state.allocator.free(out);
        return .{ .bytes = inp };
    }

    const trimmed = state.allocator.alloc(u8, out_i) catch |err| {
        core.logging.logError("terminal", "failed to allocate trimmed CSI reply filter buffer", err);
        state.allocator.free(out);
        return .{ .bytes = inp };
    };
    @memcpy(trimmed, out[0..out_i]);
    state.allocator.free(out);
    return .{ .bytes = trimmed, .owned = trimmed };
}

fn parseCprReportLen(inp: []const u8, start: usize) usize {
    var i = start;
    const CSI_C1: u8 = 0x9b;

    if (inp[i] == 0x1b) {
        if (i + 1 >= inp.len or inp[i + 1] != '[') return 0;
        i += 2;
    } else if (inp[i] == CSI_C1) {
        i += 1;
    } else {
        return 0;
    }

    if (i < inp.len and inp[i] == '?') i += 1;

    const row_start = i;
    while (i < inp.len and inp[i] >= '0' and inp[i] <= '9') : (i += 1) {}
    if (i == row_start) return 0;
    if (i >= inp.len or inp[i] != ';') return 0;
    i += 1;

    const col_start = i;
    while (i < inp.len and inp[i] >= '0' and inp[i] <= '9') : (i += 1) {}
    if (i == col_start) return 0;
    if (i >= inp.len or inp[i] != 'R') return 0;

    return (i + 1) - start;
}

fn consumeCprRepliesFromTerminal(state: *State, inp: []const u8) OscConsumeResult {
    if (!state.terminal_query_in_flight) return .{ .bytes = inp };
    if (inp.len == 0) return .{ .bytes = inp };

    const out = state.allocator.alloc(u8, inp.len) catch |err| {
        core.logging.logError("terminal", "failed to allocate CPR reply filter buffer", err);
        return .{ .bytes = inp };
    };
    var out_i: usize = 0;
    var consumed_any = false;

    var i: usize = 0;
    while (i < inp.len) {
        const n = parseCprReportLen(inp, i);
        if (n > 0) {
            consumed_any = true;
            i += n;
            continue;
        }
        out[out_i] = inp[i];
        out_i += 1;
        i += 1;
    }

    if (!consumed_any) {
        state.allocator.free(out);
        return .{ .bytes = inp };
    }
    if (out_i == 0) {
        state.allocator.free(out);
        return .{ .bytes = &[_]u8{} };
    }

    const trimmed = state.allocator.alloc(u8, out_i) catch |err| {
        core.logging.logError("terminal", "failed to allocate trimmed CPR reply filter buffer", err);
        state.allocator.free(out);
        return .{ .bytes = inp };
    };
    @memcpy(trimmed, out[0..out_i]);
    state.allocator.free(out);
    return .{ .bytes = trimmed, .owned = trimmed };
}

/// Rewrite keypad sequences into the conventional form panes understand.
///
/// Runs before parsing: the parser does not decode application-keypad SS3 at
/// all, and Kitty keypad codes decode to a key the bind type cannot express, so
/// both used to reach a pane as raw bytes it could not interpret (or not at
/// all). See keypad.zig.
fn normalizeKeypad(state: *State, inp: []const u8) OscConsumeResult {
    if (inp.len < 3) return .{ .bytes = inp };
    if (std.mem.indexOfScalar(u8, inp, 0x1b) == null) return .{ .bytes = inp };

    const out = state.allocator.alloc(u8, inp.len) catch |err| {
        core.logging.logError("terminal", "failed to allocate keypad rewrite buffer", err);
        return .{ .bytes = inp };
    };
    const n = keypad.rewrite(out, inp) orelse {
        state.allocator.free(out);
        return .{ .bytes = inp };
    };
    return .{ .bytes = out[0..n], .owned = out };
}

test "isTerminatedOscBytes accepts terminated OSC and rejects unterminated prefixes" {
    try std.testing.expect(isTerminatedOscBytes("\x1b]11;rgb:1/2/3\x07"));
    try std.testing.expect(isTerminatedOscBytes("\x1b]11;rgb:1/2/3\x1b\\"));
    try std.testing.expect(isTerminatedOscBytes("\x9d11;rgb:1/2/3\x9c"));
    try std.testing.expect(!isTerminatedOscBytes("\x1b]"));
    try std.testing.expect(!isTerminatedOscBytes("\x1b]4;1;rgb:12"));
    try std.testing.expect(!isTerminatedOscBytes("\x1b]4;1;rgb:12\x1b"));
    try std.testing.expect(!isTerminatedOscBytes("\x9d4;1;rgb:12"));
    try std.testing.expect(!isPaneFeedbackOscEvent(null, "\x1b]4;1;rgb:12"));
    try std.testing.expect(isPaneFeedbackOscEvent(null, "\x1b]52;c;YQ==\x1b\\"));
}

test "isPopupBypassProtocolEvent passes capability replies through blocked popups" {
    try std.testing.expect(isPopupBypassProtocolEvent(.cap_kitty_graphics, true));
    try std.testing.expect(isPopupBypassProtocolEvent(.cap_kitty_graphics, false));
    try std.testing.expect(isPopupBypassProtocolEvent(.cap_da1, true));
    try std.testing.expect(isPopupBypassProtocolEvent(.{ .terminal_version = "term 0.11.0" }, true));
    try std.testing.expect(isPopupBypassProtocolEvent(.{ .key_press = .{ .codepoint = vaxis.Key.f3 } }, true));
    try std.testing.expect(!isPopupBypassProtocolEvent(.{ .key_press = .{ .codepoint = vaxis.Key.f3 } }, false));
    try std.testing.expect(!isPopupBypassProtocolEvent(.{ .key_press = .{ .codepoint = 'j' } }, true));
}
