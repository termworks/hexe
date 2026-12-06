const std = @import("std");
const frontend_core = @import("frontend_core");
const core = @import("core");
const pop = @import("pop");
const vaxis = @import("vaxis");
const log = std.log.scoped(.terminal_focus);

const State = @import("state.zig").State;
const Pane = @import("pane.zig").Pane;
const tab_switch = @import("tab_switch.zig");

/// Enter pane select mode - displays numbered labels on all panes.
/// If swap is true, selecting a pane will swap it with the focused pane.
/// If swap is false, selecting a pane will just focus it.
pub fn enterPaneSelectMode(state: *State, swap: bool) void {
    state.overlays.enterPaneSelectMode(swap);

    var label_idx: usize = 0;

    const layout = state.currentLayout();
    var pane_iter = layout.splits.valueIterator();
    while (pane_iter.next()) |pane_ptr| {
        const pane = pane_ptr.*;
        if (pop.overlay.labelForIndex(label_idx)) |label| {
            state.overlays.addPaneLabel(
                pane.uuid,
                label,
                pane.x,
                pane.y,
                pane.width,
                pane.height,
            );
            label_idx += 1;
        } else break;
    }

    for (state.view.float_views.items) |pane| {
        if (!state.paneVisibleOnTab(pane, state.activeTabIndex())) continue;
        if (!state.isCurrentFamilyMember(pane)) continue;
        if (state.paneParentTab(pane)) |parent| {
            if (parent != state.activeTabIndex()) continue;
        }

        if (pop.overlay.labelForIndex(label_idx)) |label| {
            state.overlays.addPaneLabel(
                pane.uuid,
                label,
                pane.x,
                pane.y,
                pane.width,
                pane.height,
            );
            label_idx += 1;
        } else break;
    }

    state.needs_render = true;
}

/// Focus a pane by UUID. Works for both split panes and floats.
pub fn focusPaneByUuid(state: *State, uuid: [32]u8) void {
    for (state.view.float_views.items, 0..) |pane, i| {
        if (std.mem.eql(u8, &pane.uuid, &uuid)) {
            if (!state.paneVisibleOnTab(pane, state.activeTabIndex())) continue;
            if (state.paneParentTab(pane)) |parent| {
                if (parent != state.activeTabIndex()) continue;
            }
            if (!state.isCurrentFamilyMember(pane)) {
                _ = state.showFamilyMember(pane.uuid, true);
                return;
            }

            state.unfocusAllPanes();
            state.setActiveFloatingIndex(i);
            pane.focused = true;
            state.syncPaneFocus(pane, null);
            state.needs_render = true;
            return;
        }
    }

    const layout = state.currentLayout();
    var it = layout.splits.iterator();
    while (it.next()) |entry| {
        const pane = entry.value_ptr.*;
        if (std.mem.eql(u8, &pane.uuid, &uuid)) {
            state.clearZoom();
            state.unfocusAllPanes();
            state.setActiveFloatingIndex(null);
            layout.focused_pane_uuid = entry.key_ptr.*;
            pane.focused = true;
            state.syncPaneFocus(pane, null);
            state.needs_render = true;
            return;
        }
    }
}

const PaneSelectChoice = struct {
    label: u8,
    is_swap: bool,
};

fn paneSelectChoiceFromKey(key: vaxis.Key) ?PaneSelectChoice {
    if (key.text) |txt| {
        var view = std.unicode.Utf8View.init(txt) catch |err| {
            log.debug("failed to parse pane-select key text as UTF-8: {}", .{err});
            return null;
        };
        var it = view.iterator();
        const cp = it.nextCodepoint() orelse return null;
        if (it.nextCodepoint() != null) return null;
        if (cp >= 'a' and cp <= 'z') return .{ .label = @intCast(cp), .is_swap = false };
        if (cp >= 'A' and cp <= 'Z') return .{ .label = @intCast(cp + 32), .is_swap = true };
    }

    const cp = key.base_layout_codepoint orelse key.codepoint;
    if (cp >= 'A' and cp <= 'Z') return .{ .label = @intCast(cp + 32), .is_swap = true };
    if (cp >= 'a' and cp <= 'z') {
        return .{ .label = @intCast(cp), .is_swap = key.mods.shift };
    }
    return null;
}

/// Handle parser events when pane select mode is active.
/// Returns true if input was consumed.
/// - letter: focus pane by label
/// - Shift+letter / uppercase: swap focused pane with target label
/// - Escape: cancel
pub fn handlePaneSelectEvent(state: *State, parsed_event: ?vaxis.Event) bool {
    if (!state.overlays.isPaneSelectActive()) return false;

    const ev = parsed_event orelse return true;
    const key = switch (ev) {
        .key_press => |k| k,
        else => return true,
    };

    if (key.codepoint == vaxis.Key.escape) {
        state.overlays.exitPaneSelectMode();
        state.needs_render = true;
        return true;
    }

    const choice = paneSelectChoiceFromKey(key) orelse return true;

    if (state.overlays.findPaneByLabel(choice.label)) |target_uuid| {
        if (choice.is_swap) {
            const focused = getCurrentFocusedPane(state);
            const target = state.findPaneByUuid(target_uuid);
            if (focused != null and target != null and focused.? != target.?) {
                swapPanePositions(state, focused.?, target.?);
            }
        } else {
            focusPaneByUuid(state, target_uuid);
        }
        state.overlays.exitPaneSelectMode();
        state.needs_render = true;
        return true;
    }

    return true;
}

/// Switch to the next tab, wrapping to the first when `tabs.wrap` is enabled.
pub fn switchToNextTab(state: *State) void {
    const wrap = state.config.tabs.wrap;
    const target_tab = blk: {
        if (state.frontend_view) |*view| {
            const outcome = frontend_core.applyViewActionWithContext(view, .tab_next, .{ .tab_wrap = wrap }) catch frontend_core.ViewActionOutcome{ .result = .ignored };
            switch (outcome.result) {
                .applied => break :blk view.active_tab,
                .ignored => return,
                .unsupported => {},
            }
        }
        const n = state.view.tab_views.items.len;
        if (n <= 1) return;
        const cur = state.activeTabIndex();
        if (cur >= n - 1) {
            if (!wrap) return;
            break :blk 0;
        }
        break :blk cur + 1;
    };

    tab_switch.switchToTab(state, target_tab);
}

/// Switch to the previous tab, wrapping to the last when `tabs.wrap` is enabled.
pub fn switchToPrevTab(state: *State) void {
    const wrap = state.config.tabs.wrap;
    const target_tab = blk: {
        if (state.frontend_view) |*view| {
            const outcome = frontend_core.applyViewActionWithContext(view, .tab_prev, .{ .tab_wrap = wrap }) catch frontend_core.ViewActionOutcome{ .result = .ignored };
            switch (outcome.result) {
                .applied => break :blk view.active_tab,
                .ignored => return,
                .unsupported => {},
            }
        }
        const n = state.view.tab_views.items.len;
        if (n <= 1) return;
        const cur = state.activeTabIndex();
        if (cur == 0) {
            if (!wrap) return;
            break :blk n - 1;
        }
        break :blk cur - 1;
    };

    tab_switch.switchToTab(state, target_tab);
}

/// Move the active tab one slot left.
pub fn moveTabLeft(state: *State) void {
    const n = state.view.tab_views.items.len;
    if (n <= 1) return;
    const cur = state.activeTabIndex();
    if (cur == 0) return;
    if (state.moveTab(cur, cur - 1)) {
        state.overlay_engine.noteTabMove(state, -1, core.compat.milliTimestamp());
    }
}

/// Move the active tab one slot right.
pub fn moveTabRight(state: *State) void {
    const n = state.view.tab_views.items.len;
    if (n <= 1) return;
    const cur = state.activeTabIndex();
    if (cur + 1 >= n) return;
    if (state.moveTab(cur, cur + 1)) {
        state.overlay_engine.noteTabMove(state, 1, core.compat.milliTimestamp());
    }
}

fn getCurrentFocusedPane(state: *State) ?*Pane {
    if (state.activeFloatingIndex()) |idx| {
        if (idx < state.view.float_views.items.len) return state.view.float_views.items[idx];
    }
    return state.currentLayout().getFocusedPane();
}

fn swapPanePositions(state: *State, pane_a: *Pane, pane_b: *Pane) void {
    if (pane_a == pane_b) return;

    const a_float = state.paneIsFloating(pane_a);
    const b_float = state.paneIsFloating(pane_b);

    if (!a_float and !b_float) {
        const layout = state.currentLayout();
        if (!layout.swapPaneNodes(pane_a.uuid, pane_b.uuid)) return;
    } else if (a_float and b_float) {
        swapFloatPositions(state, pane_a, pane_b);
    } else {
        state.notifications.show("Cannot swap split with float");
        return;
    }

    state.renderer.invalidate();
    state.force_full_render = true;
    state.needs_render = true;
}

fn swapFloatPositions(state: *State, a: *Pane, b: *Pane) void {
    state.swapPaneFloatUi(a.uuid, b.uuid);
    // Sync swapped geometry into both families' projection records and resize
    // every member of both families (not just `a` and `b`).
    for ([_]*Pane{ a, b }) |p| {
        state.setPaneFloatGeometry(
            p,
            state.paneFloatWidthPct(p),
            state.paneFloatHeightPct(p),
            state.paneFloatPosXPct(p),
            state.paneFloatPosYPct(p),
            state.paneFloatPadX(p),
            state.paneFloatPadY(p),
        );
    }
    state.resizeFloatingPanes();
    a.syncBackendSize();
    b.syncBackendSize();

    // Push both families' rects to SES, the way float_nudge does. Without this
    // the swap was frontend-only and a detach/reattach restored the pre-swap positions.
    const active_pane: ?*Pane = if (state.activeFloatingIndex()) |idx|
        if (idx < state.view.float_views.items.len) state.view.float_views.items[idx] else null
    else
        null;
    for ([_]*Pane{ a, b }) |p| {
        const is_active = active_pane == p;
        if (!state.syncFamilyFloats(p, is_active)) {
            core.logging.warn("terminal", "float swap: session sync rejected update", .{});
        }
    }
}
