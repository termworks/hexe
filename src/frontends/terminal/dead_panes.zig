const std = @import("std");
const lua_events = @import("lua_events.zig");
const core = @import("core");

const State = @import("state.zig").State;
const terminal_main = @import("main.zig");
const float_completion = @import("float_completion.zig");
const loop_actions = @import("loop_actions.zig");
const state_tabs = @import("state_tabs.zig");

pub fn cleanupDeadFloat(state: *State, index: usize) void {
    if (index >= state.view.float_views.items.len) return;

    const pane = state.view.float_views.items[index];
    const was_active = if (state.activeFloatingIndex()) |af| af == index else false;
    const exit_code = state.paneExitCode(pane.uuid);
    const pane_uuid = pane.uuid;

    // The family a dying child belonged to, read while its record is still
    // there. A dying parent takes the family with it, so it has no survivor.
    const family_root: ?[32]u8 = blk: {
        const root = state.familyRootOf(pane) orelse break :blk null;
        if (std.mem.eql(u8, &root, &pane_uuid)) break :blk null;
        break :blk root;
    };

    _ = state.view.float_views.orderedRemove(index);

    terminal_main.debugLog("float pane died: uuid={s} exit_code={d} focused={}", .{ pane_uuid[0..8], exit_code, was_active });

    if (!was_active and exit_code != 0) {
        const msg = std.fmt.allocPrint(
            state.allocator,
            "Background float exited with code {d}",
            .{exit_code},
        ) catch "Background float exited unexpectedly";
        defer if (!std.mem.eql(u8, msg, "Background float exited unexpectedly")) state.allocator.free(msg);
        state.notifications.showFor(msg, 3000);
    }

    float_completion.handleBlockingFloatCompletion(state, pane);

    // Float is already dead (detected via isAlive/pane_exited), so avoid
    // sending another synchronous kill request on the shared control channel.

    state.clearTransientPaneState(pane);
    state.clearFloatUi(pane_uuid);
    pane.deinit();
    state.allocator.destroy(pane);
    state.needs_render = true;
    state.force_full_render = true;
    state.renderer.invalidate();
    state.clearLocalFloatState(pane_uuid);
    if (family_root == null) {
        // Parent float died: SES cascades the kill to all sub-floats, so drop
        // their local views immediately instead of leaving zombie chips behind.
        loop_actions.cleanupLocalSubFloats(state, pane_uuid);
    }

    if (state.config._lua_runtime) |rt| {
        lua_events.emit(state, rt, "pane_exited", &.{
            .{ .name = "pane_uuid", .value = .{ .uuid = pane_uuid } },
            .{ .name = "exit_status", .value = .{ .int = @intCast(exit_code) } },
            .{ .name = "was_focused", .value = .{ .boolean = was_active } },
            .{ .name = "is_float", .value = .{ .boolean = true } },
            .{ .name = "closes_tab", .value = .{ .boolean = false } },
        });
    }

    if (was_active) {
        // Back to the family, lowest chip first, rather than out to the tiled
        // pane behind it.
        if (family_root) |root| {
            var members_buf: [16]State.FamilyMember = undefined;
            const members = state.familyMembers(root, &members_buf);
            if (members.len > 0) {
                if (state.findPaneByUuid(members[0].uuid)) |survivor| {
                    const tab = state.activeTabIndex();
                    const visible_here = state.paneVisibleOnTab(survivor, tab) and
                        (state.paneParentTab(survivor) orelse tab) == tab;
                    if (visible_here and state.showFamilyMember(members[0].uuid, true)) return;
                }
            }
        }
        state.setActiveFloatingIndex(null);
        state.cursor_needs_restore = true;
        if (state.currentLayout().getFocusedPane()) |tiled| {
            state.syncPaneFocus(tiled, null);
        }
    } else if (family_root) |root| {
        // A background/hidden child died while selected as `family_shown`:
        // point the family back to its lowest surviving chip so revealing the
        // family later never tries to show a dead index.
        var members_buf: [16]State.FamilyMember = undefined;
        const members = state.familyMembers(root, &members_buf);
        if (members.len > 0) {
            const shown = state.family_shown.get(root) orelse 0;
            var still_present = false;
            for (members) |m| {
                if (m.index == shown) {
                    still_present = true;
                    break;
                }
            }
            if (!still_present) {
                state.family_shown.put(root, members[0].index) catch {};
            }
        }
    }
}

pub fn cleanupDeadFloats(state: *State) void {
    if (state.view.float_views.items.len > 0) {
        var fi: usize = state.view.float_views.items.len;
        while (fi > 0) {
            if (fi > state.view.float_views.items.len) {
                fi = state.view.float_views.items.len;
                if (fi == 0) break;
            }
            fi -= 1;
            if (!state.view.float_views.items[fi].isAlive()) {
                cleanupDeadFloat(state, fi);
                // When iterating in reverse, removals don't affect unprocessed indices.
            }
        }
    }

    // Ensure active_floating is valid.
    if (state.activeFloatingIndex()) |af| {
        if (af >= state.view.float_views.items.len) {
            state.setActiveFloatingIndex(null);
        }
    }
}

pub fn handleDeferredRespawn(state: *State) void {
    if (!state.needs_respawn) return;

    state.needs_respawn = false;
    _ = state.respawnFocusedPaneAfterShellDeath();
}

pub fn cleanupDeadSplits(state: *State, dead_splits: *std.ArrayList([32]u8)) void {
    const allocator = state.allocator;

    // Ensure active_floating is still valid.
    if (state.activeFloatingIndex()) |af| {
        if (af >= state.view.float_views.items.len) {
            state.setActiveFloatingIndex(null);
        }
    }

    // Remove dead splits (skip if just respawned a shell).
    if (state.skip_dead_check) return;

    // Sweep background tabs first (in reverse so closing a dead background tab
    // does not shift unprocessed indices) so dead shells in unfocused tabs do
    // not linger until switched to.
    var bg_ti: usize = state.view.tab_views.items.len;
    while (bg_ti > 0) {
        bg_ti -= 1;
        if (bg_ti >= state.view.tab_views.items.len) continue;
        if (bg_ti == state.activeTabIndex()) continue;

        dead_splits.clearRetainingCapacity();
        {
            var pane_it = state.view.tab_views.items[bg_ti].layout.splitIterator();
            while (pane_it.next()) |pane| {
                if (!pane.*.isAlive()) {
                    dead_splits.append(allocator, pane.*.uuid) catch |err| {
                        terminal_main.debugLogUuid(&pane.*.uuid, "main loop: failed to queue background dead split cleanup: {s}", .{@errorName(err)});
                    };
                }
            }
        }

        for (dead_splits.items) |dead_uuid| {
            if (bg_ti >= state.view.tab_views.items.len or bg_ti == state.activeTabIndex()) break;
            const bg_layout = &state.view.tab_views.items[bg_ti].layout;
            const dead_pane = bg_layout.splits.get(dead_uuid) orelse continue;
            if (dead_pane.isAlive()) continue;

            const exit_code = state.paneExitCode(dead_pane.uuid);
            const closes_tab = bg_layout.splitCount() <= 1;
            if (state.config._lua_runtime) |rt| {
                lua_events.emit(state, rt, "pane_exited", &.{
                    .{ .name = "pane_uuid", .value = .{ .uuid = dead_uuid } },
                    .{ .name = "exit_status", .value = .{ .int = @intCast(exit_code) } },
                    .{ .name = "was_focused", .value = .{ .boolean = false } },
                    .{ .name = "is_float", .value = .{ .boolean = false } },
                    .{ .name = "closes_tab", .value = .{ .boolean = closes_tab } },
                });
            }
            if (bg_ti >= state.view.tab_views.items.len or bg_ti == state.activeTabIndex()) break;

            if (state.view.tab_views.items[bg_ti].layout.splitCount() > 1) {
                const rechecked = state.view.tab_views.items[bg_ti].layout.splits.get(dead_uuid) orelse continue;
                state.clearTransientPaneState(rechecked);
                _ = state.view.tab_views.items[bg_ti].layout.closePane(dead_uuid);
                state.revalidateZoom();
                if (exit_code != 0) {
                    const msg = std.fmt.allocPrint(allocator, "Background pane exited with code {d}", .{exit_code}) catch "Background pane exited unexpectedly";
                    defer if (!std.mem.eql(u8, msg, "Background pane exited unexpectedly")) allocator.free(msg);
                    state.notifications.showFor(msg, 3000);
                }
                state.needs_render = true;
            } else if (state.view.tab_views.items.len > 1) {
                _ = state_tabs.closeTabAt(state, bg_ti);
                state.needs_render = true;
                break;
            }
        }
    }

    dead_splits.clearRetainingCapacity();
    if (state.view.tab_views.items.len == 0) return;
    {
        var pane_it = state.currentLayout().splitIterator();
        while (pane_it.next()) |pane| {
            if (!pane.*.isAlive()) {
                dead_splits.append(allocator, pane.*.uuid) catch |err| {
                    terminal_main.debugLogUuid(&pane.*.uuid, "main loop: failed to queue dead split cleanup: {s}", .{@errorName(err)});
                };
            }
        }
    }

    var dead_idx: usize = 0;
    while (dead_idx < dead_splits.items.len) : (dead_idx += 1) {
        const dead_uuid = dead_splits.items[dead_idx];
        // Find the dead pane to get exit status and determine if notification is needed.
        const dead_pane = state.currentLayout().splits.get(dead_uuid);
        // Dead-pane snapshots can become stale after tab/layout mutations.
        // Ignore UUIDs that no longer exist in the active layout.
        if (dead_pane == null) continue;
        // Only handle panes that are actually dead.
        if (dead_pane.?.isAlive()) continue;

        const was_focused = if (state.currentLayout().getFocusedPane()) |fp| std.mem.eql(u8, &fp.uuid, &dead_uuid) else false;
        const exit_code = if (dead_pane) |p| state.paneExitCode(p.uuid) else 0;

        if (state.config._lua_runtime) |rt| {
            lua_events.emit(state, rt, "pane_exited", &.{
                .{ .name = "pane_uuid", .value = .{ .uuid = dead_uuid } },
                .{ .name = "exit_status", .value = .{ .int = @intCast(exit_code) } },
                .{ .name = "was_focused", .value = .{ .boolean = was_focused } },
                .{ .name = "is_float", .value = .{ .boolean = false } },
                .{ .name = "closes_tab", .value = .{ .boolean = state.currentLayout().splitCount() <= 1 } },
            });
        }

        if (state.currentLayout().splitCount() > 1) {
            const dead_view_id = dead_pane.?.id;
            state.clearTransientPaneState(dead_pane.?);
            // Multiple splits in tab - close the specific dead pane.
            _ = state.currentLayout().closePane(dead_uuid);
            // If the dead pane was the zoomed one, its uuid now matches nothing
            // and the render loop draws an empty tab.
            state.revalidateZoom();

            // Log pane death.
            terminal_main.debugLog("pane died: view_id={d} exit_code={d} focused={}", .{ dead_view_id, exit_code, was_focused });

            // Show notification if pane died with non-zero exit or was unfocused (unexpected).
            if (!was_focused and exit_code != 0) {
                const msg = std.fmt.allocPrint(
                    allocator,
                    "Background pane exited with code {d}",
                    .{exit_code},
                ) catch "Background pane exited unexpectedly";
                defer if (!std.mem.eql(u8, msg, "Background pane exited unexpectedly")) allocator.free(msg);
                state.notifications.showFor(msg, 3000);
            }

            if (state.activeFloatingIndex() == null) {
                if (state.currentLayout().getFocusedPane()) |new_pane| {
                    state.syncPaneFocus(new_pane, null);
                }
            }
            state.needs_render = true;
        } else if (state.view.tab_views.items.len > 1) {
            _ = state.closeCurrentTab();
            state.needs_render = true;
            // Active tab changed; remaining dead UUIDs were collected from
            // the old tab context and must be discarded this iteration.
            break;
        } else {
            // If the shell asked permission to exit and we confirmed,
            // don't ask again when it actually dies.
            const now_ms = core.compat.milliTimestamp();
            if (state.exit_intent_deadline_ms > now_ms) {
                state.exit_intent_deadline_ms = 0;
                state.running = false;
            } else if (state.config.confirm_on_exit and state.pending_action == null) {
                @import("pane_output.zig").clearOuterRemoteSession();
                state.exit_from_shell_death = true;
                if (!state.showConfirmOrNotify(.exit, "Shell exited. Close terminal session?")) {
                    state.exit_from_shell_death = false;
                    state.running = false;
                }
            } else if (state.pending_action != .exit or !state.exit_from_shell_death) {
                state.running = false;
            }
        }
    }
}
