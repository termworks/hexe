const std = @import("std");
const vaxis = @import("vaxis");
const ghostty = @import("ghostty-vt");

const core = @import("core");

const layout_mod = @import("layout.zig");
const focus_nav = @import("focus_nav.zig");
const float_title = @import("float_title.zig");
const float_util = @import("float_util.zig");
const mouse_selection = @import("mouse_selection.zig");
const block_render = @import("block_render.zig");
const statusbar = @import("statusbar.zig");
const terminal_main = @import("main.zig");

const Pane = @import("pane.zig").Pane;
const State = @import("state.zig").State;

const FocusTarget = focus_nav.FocusTarget;

fn focusedPaneCwd(state: *State) ?[]const u8 {
    if (state.activeFloatingIndex()) |idx| {
        if (idx < state.view.float_views.items.len) {
            if (state.paneRealCwd(state.view.float_views.items[idx])) |c| if (c.len > 0) return c;
        }
    } else if (state.currentLayout().getFocusedPane()) |pane| {
        if (state.paneRealCwd(pane)) |c| if (c.len > 0) return c;
    }
    if (state.getCurrentFocusedUuid()) |uuid| {
        if (state.getPaneShell(uuid)) |info| {
            if (info.cwd) |c| if (c.len > 0) return c;
        }
    }
    return null;
}

fn copyStatusbarText(state: *State, bytes: []const u8) void {
    if (!copyTextToSystemClipboard(state, bytes)) {
        state.needs_render = true;
        return;
    }
    var msg_buf: [160]u8 = undefined;
    const msg = std.fmt.bufPrint(&msg_buf, "Copied {s}", .{bytes}) catch "Copied path";
    state.notifications.showFor(msg, 1200);
    state.needs_render = true;
}

fn runStatusbarAction(state: *State, command: []const u8) void {
    if (command.len == 0) return;

    if (std.mem.eql(u8, command, "clipboard.copy.cwd")) {
        const cwd = focusedPaneCwd(state) orelse {
            state.notifications.showFor("No path to copy", 1200);
            state.needs_render = true;
            return;
        };
        copyStatusbarText(state, cwd);
        return;
    }
    if (std.mem.startsWith(u8, command, "clipboard.copy:")) {
        const text = command["clipboard.copy:".len..];
        if (text.len > 0) copyStatusbarText(state, text);
        return;
    }

    const wrapped = std.fmt.allocPrint(state.allocator, "({s}) >/dev/null 2>&1 &", .{command}) catch {
        state.notifications.showFor("status action alloc failed", 1400);
        state.needs_render = true;
        return;
    };
    defer state.allocator.free(wrapped);

    var env_map_opt = core.compat.getEnvMap(state.allocator) catch |err| blk: {
        core.logging.logError("terminal", "failed to copy environment for status action", err);
        break :blk null;
    };
    defer if (env_map_opt) |*m| m.deinit();

    if (env_map_opt) |*env_map| {
        if (state.getCurrentFocusedUuid()) |uuid| {
            env_map.put("HEXE_PANE_UUID", uuid[0..]) catch |err| {
                core.logging.logError("terminal", "failed to set HEXE_PANE_UUID for status action", err);
                state.notifications.showFor("status action env failed", 1400);
                state.needs_render = true;
                return;
            };
            env_map.put("HEXE_FOCUSED_PANE_UUID", uuid[0..]) catch |err| {
                core.logging.logError("terminal", "failed to set HEXE_FOCUSED_PANE_UUID for status action", err);
                state.notifications.showFor("status action env failed", 1400);
                state.needs_render = true;
                return;
            };
            env_map.put("HEXE_STATUS_FOCUSED_PANE_UUID", uuid[0..]) catch |err| {
                core.logging.logError("terminal", "failed to set HEXE_STATUS_FOCUSED_PANE_UUID for status action", err);
                state.notifications.showFor("status action env failed", 1400);
                state.needs_render = true;
                return;
            };
        }
    }

    // Fire and forget. The loop must not wait here: a click on a statusbar
    // segment would otherwise freeze the UI while the shell starts, and
    // forever if it hangs. Use `/bin/sh -c` (not `/bin/bash`, which does not
    // exist on minimal/NixOS systems).
    const argv = [_][]const u8{ "/bin/sh", "-c", wrapped };
    const env: ?*const std.process.Environ.Map = if (env_map_opt) |*m| m else null;
    if (!state.async_cmds.spawnDetached(&argv, env)) {
        state.notifications.showFor("status action spawn failed", 1400);
    }
    state.needs_render = true;
}

fn mouseModsMask(btn: u16) u8 {
    // SGR mouse modifier bits:
    // - shift: 4
    // - alt: 8
    // - ctrl: 16
    // Map to hexe mod mask:
    // - alt: 1
    // - ctrl: 2
    // - shift: 4
    var mods: u8 = 0;
    if ((btn & 8) != 0) mods |= 1;
    if ((btn & 16) != 0) mods |= 2;
    if ((btn & 4) != 0) mods |= 4;
    return mods;
}

fn absDiffU16(a: u16, b: u16) u16 {
    return if (a >= b) a - b else b - a;
}

fn toLocalClamped(pane: *Pane, abs_x: u16, abs_y: u16) mouse_selection.Pos {
    const lx = if (abs_x > pane.x) abs_x - pane.x else 0;
    const ly = if (abs_y > pane.y) abs_y - pane.y else 0;
    return mouse_selection.clampLocalToPane(lx, ly, pane.width, pane.height);
}

/// Forward a mouse event to a pane with translated coordinates.
/// The app expects pane-local coordinates, not absolute screen coordinates.
const MouseEvent = struct {
    btn: u16,
    x: u16,
    y: u16,
    is_release: bool,
    raw: vaxis.Mouse,
};

fn encodeMouseEvent(mouse: vaxis.Mouse) MouseEvent {
    var btn: u16 = switch (mouse.button) {
        .left => 0,
        .middle => 1,
        .right => 2,
        .none => 3,
        .wheel_up => 64,
        .wheel_down => 65,
        .wheel_right => 66,
        .wheel_left => 67,
        .button_8 => 128,
        .button_9 => 129,
        .button_10 => 130,
        .button_11 => 131,
    };

    if (mouse.mods.shift) btn |= 4;
    if (mouse.mods.alt) btn |= 8;
    if (mouse.mods.ctrl) btn |= 16;
    if (mouse.type == .motion or mouse.type == .drag) btn |= 32;

    return .{
        .btn = btn,
        .x = if (mouse.col <= 0) 0 else @intCast(mouse.col),
        .y = if (mouse.row <= 0) 0 else @intCast(mouse.row),
        .is_release = mouse.type == .release,
        .raw = mouse,
    };
}

fn vaxisMouseButtonToGhostty(button: vaxis.Mouse.Button) ?ghostty.input.MouseButton {
    return switch (button) {
        .left => .left,
        .middle => .middle,
        .right => .right,
        .none => null,
        .wheel_up => .four,
        .wheel_down => .five,
        .wheel_right => .six,
        .wheel_left => .seven,
        .button_8 => .eight,
        .button_9 => .nine,
        .button_10 => .ten,
        .button_11 => .eleven,
    };
}

fn forwardMouseToPane(pane: *Pane, ev: MouseEvent) void {
    const cell_w: u32 = @max(@as(u32, core.vt.cell_px.w), 1);
    const cell_h: u32 = @max(@as(u32, core.vt.cell_px.h), 1);
    const local_x: u32 = if (ev.x >= pane.x) ev.x - pane.x else 0;
    const local_y: u32 = if (ev.y >= pane.y) ev.y - pane.y else 0;

    var opts = ghostty.input.MouseEncodeOptions.fromTerminal(&pane.vt.terminal, .{
        .screen = .{
            .width = @as(u32, pane.width) * cell_w,
            .height = @as(u32, pane.height) * cell_h,
        },
        .cell = .{ .width = cell_w, .height = cell_h },
        .padding = .{},
    });
    opts.any_button_pressed = ev.raw.type == .press or ev.raw.type == .drag;

    const action: ghostty.input.MouseAction = switch (ev.raw.type) {
        .press => .press,
        .release => .release,
        .motion, .drag => .motion,
    };
    const g_ev: ghostty.input.MouseEncodeEvent = .{
        .action = action,
        .button = vaxisMouseButtonToGhostty(ev.raw.button),
        .mods = .{
            .shift = ev.raw.mods.shift,
            .alt = ev.raw.mods.alt,
            .ctrl = ev.raw.mods.ctrl,
        },
        .pos = .{
            .x = (@as(f32, @floatFromInt(local_x)) + 0.5) * @as(f32, @floatFromInt(cell_w)),
            .y = (@as(f32, @floatFromInt(local_y)) + 0.5) * @as(f32, @floatFromInt(cell_h)),
        },
    };

    var buf: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    ghostty.input.encodeMouse(&writer, g_ev, opts) catch |err| {
        terminal_main.debugLogUuid(&pane.uuid, "mouse forwarding encode failed: {s}", .{@errorName(err)});
        return;
    };
    const encoded = writer.buffered();
    if (encoded.len == 0) return;
    pane.write(encoded) catch |err| {
        terminal_main.debugLogUuid(&pane.uuid, "mouse forwarding write failed: {s}", .{@errorName(err)});
    };
}

fn shouldForwardToPane(pane: *const Pane, ev: MouseEvent, override_active: bool) bool {
    if (override_active) return false;
    const mode = pane.vt.terminal.flags.mouse_event;
    if (mode == .none) return false;
    const is_motion = ev.raw.type == .motion or ev.raw.type == .drag;
    if (!is_motion) return true;
    return switch (mode) {
        .any => true,
        .button => ev.raw.button != .none,
        else => false,
    };
}

fn dismissFloatsForActiveTabClick(state: *State) void {
    const tab = state.activeTabIndex();
    const old_uuid = state.getCurrentFocusedUuid();
    var changed = false;

    if (state.activeFloatingIndex()) |afi| {
        if (afi < state.view.float_views.items.len) {
            state.syncPaneUnfocus(state.view.float_views.items[afi]);
        }
        state.setActiveFloatingIndex(null);
        state.cursor_needs_restore = true;
        changed = true;
    }

    for (state.view.float_views.items) |fp| {
        if (!isFloatRenderableOnTab(state, fp, tab)) continue;
        // Hide toggleable named floats on this tab so the tab's tiled panes
        // are revealed immediately; leave keyless adhoc, blocking CLI, or
        // destroy-on-hide floats alive (just unfocused above).
        if (state.paneCaptureOutput(fp)) continue;
        const fkey = state.paneFloatKey(fp);
        if (fkey == 0) continue;
        if (!state.paneIsPwd(fp)) {
            if (state.getLayoutFloatByKey(fkey)) |def| {
                if (def.attributes.destroy) continue;
            }
        }
        const was_visible = state.paneVisibleOnTab(fp, tab);
        state.setPaneVisibleOnTab(fp, tab, false);
        if (!state.syncFamilyFloats(fp, false)) {
            if (!state.paneSticky(fp) and !state.paneIsPwd(fp)) {
                state.setPaneVisibleOnTab(fp, tab, was_visible);
                continue;
            }
        }
        changed = true;
    }

    if (!changed) return;

    if (state.isSearchActive()) state.exitSearchMode();
    if (state.isCopyModeActive()) state.exitCopyMode();
    state.mouse_selection.clear();
    state.clearFloatRename();
    state.mouse_drag = .none;
    state.overlays.hideResizeInfo();
    if (state.currentLayout().getFocusedPane()) |tiled| {
        state.syncPaneFocus(tiled, old_uuid);
    }
    state.renderer.invalidate();
    state.force_full_render = true;
    state.needs_render = true;
}

pub fn focusTarget(state: *State, target: FocusTarget) void {
    const old_uuid = state.getCurrentFocusedUuid();
    const changed = if (old_uuid) |ou| !std.mem.eql(u8, &ou, &target.pane.uuid) else true;
    if (changed) {
        if (state.isSearchActive()) state.exitSearchMode();
        if (state.isCopyModeActive()) state.exitCopyMode();
    }
    if (target.kind == .float) {
        state.setActiveFloatingIndex(target.float_index);
        state.syncPaneFocus(target.pane, old_uuid);
    } else {
        state.setActiveFloatingIndex(null);
        state.syncPaneFocus(target.pane, old_uuid);
    }
    state.renderer.invalidate();
    state.force_full_render = true;
    state.needs_render = true;
}

const isFloatRenderableOnTab = float_util.isFloatRenderableOnTab;

pub fn findFocusableAt(state: *State, x: u16, y: u16) ?FocusTarget {
    // Floats are topmost - check active first, then others in reverse.
    if (state.activeFloatingIndex()) |afi| {
        if (afi < state.view.float_views.items.len) {
            const fp = state.view.float_views.items[afi];
            if (isFloatRenderableOnTab(state, fp, state.activeTabIndex())) {
                if (x >= state.paneBorderX(fp) and x < state.paneBorderX(fp) + state.paneBorderW(fp) and y >= state.paneBorderY(fp) and y < state.paneBorderY(fp) + state.paneBorderH(fp)) {
                    return .{ .kind = .float, .pane = fp, .float_index = afi };
                }
            }
        }
    }

    var fi: usize = state.view.float_views.items.len;
    while (fi > 0) {
        fi -= 1;
        const fp = state.view.float_views.items[fi];
        if (!isFloatRenderableOnTab(state, fp, state.activeTabIndex())) continue;
        if (x >= state.paneBorderX(fp) and x < state.paneBorderX(fp) + state.paneBorderW(fp) and y >= state.paneBorderY(fp) and y < state.paneBorderY(fp) + state.paneBorderH(fp)) {
            return .{ .kind = .float, .pane = fp, .float_index = fi };
        }
    }

    var it = state.currentLayout().splits.valueIterator();
    while (it.next()) |pane_ptr| {
        const p = pane_ptr.*;
        if (state.zoomed_pane_uuid) |zu| {
            if (!std.mem.eql(u8, &p.uuid, &zu)) continue;
        }
        if (x >= p.x and x < p.x + p.width and y >= p.y and y < p.y + p.height) {
            return .{ .kind = .split, .pane = p, .float_index = null };
        }
    }
    return null;
}

fn isSplitJunction(state: *State, x: u16, y: u16) bool {
    // Matches the border draw logic: a junction is where a vertical divider and
    // a horizontal divider cross.
    var v_lines: [64]u16 = undefined;
    var v_count: usize = 0;
    var h_lines: [64]u16 = undefined;
    var h_count: usize = 0;

    const layout = state.currentLayout();
    const max_x = layout.x + layout.width;
    const max_y = layout.y + layout.height;
    var pit = layout.splitIterator();
    while (pit.next()) |pane| {
        const right_edge = pane.*.x + pane.*.width;
        const bottom_edge = pane.*.y + pane.*.height;
        if (right_edge < max_x and v_count < v_lines.len) {
            var seen = false;
            for (v_lines[0..v_count]) |vx| {
                if (vx == right_edge) {
                    seen = true;
                    break;
                }
            }
            if (!seen) {
                v_lines[v_count] = right_edge;
                v_count += 1;
            }
        }
        if (bottom_edge < max_y and h_count < h_lines.len) {
            var seen2 = false;
            for (h_lines[0..h_count]) |hy| {
                if (hy == bottom_edge) {
                    seen2 = true;
                    break;
                }
            }
            if (!seen2) {
                h_lines[h_count] = bottom_edge;
                h_count += 1;
            }
        }
    }

    var is_v = false;
    for (v_lines[0..v_count]) |vx| {
        if (vx == x) {
            is_v = true;
            break;
        }
    }
    if (!is_v) return false;
    for (h_lines[0..h_count]) |hy| {
        if (hy == y) return true;
    }
    return false;
}

const DividerHit = State.MouseDragSplitResize;

fn hitTestDivider(layout: *layout_mod.Layout, x: u16, y: u16) ?DividerHit {
    if (layout.root == null) return null;

    const Rec = struct {
        fn rec(layout_ptr: *layout_mod.Layout, node: *layout_mod.LayoutNode, rx: u16, ry: u16, rw: u16, rh: u16, mx: u16, my: u16) ?DividerHit {
            return switch (node.*) {
                .pane => null,
                .split => |*sp| blk: {
                    switch (sp.dir) {
                        .horizontal => {
                            const first_w: u16 = @as(u16, @intFromFloat(@as(f32, @floatFromInt(rw)) * sp.ratio)) -| 1;
                            const div_x = rx + first_w;
                            if (mx == div_x and my >= ry and my < ry + rh) {
                                const sync = layout_ptr.splitRatioSyncForSplit(sp) orelse return null;
                                break :blk .{
                                    .split = sp,
                                    .first_anchor_uuid = sync.first_anchor_uuid,
                                    .second_anchor_uuid = sync.second_anchor_uuid,
                                    .dir = .horizontal,
                                    .x = rx,
                                    .y = ry,
                                    .w = rw,
                                    .h = rh,
                                };
                            }
                            if (mx < div_x) {
                                break :blk rec(layout_ptr, sp.first, rx, ry, first_w, rh, mx, my);
                            }
                            if (mx > div_x) {
                                const second_w = rw -| first_w -| 1;
                                break :blk rec(layout_ptr, sp.second, rx + first_w + 1, ry, second_w, rh, mx, my);
                            }
                            break :blk null;
                        },
                        .vertical => {
                            const first_h: u16 = @as(u16, @intFromFloat(@as(f32, @floatFromInt(rh)) * sp.ratio)) -| 1;
                            const div_y = ry + first_h;
                            if (my == div_y and mx >= rx and mx < rx + rw) {
                                const sync = layout_ptr.splitRatioSyncForSplit(sp) orelse return null;
                                break :blk .{
                                    .split = sp,
                                    .first_anchor_uuid = sync.first_anchor_uuid,
                                    .second_anchor_uuid = sync.second_anchor_uuid,
                                    .dir = .vertical,
                                    .x = rx,
                                    .y = ry,
                                    .w = rw,
                                    .h = rh,
                                };
                            }
                            if (my < div_y) {
                                break :blk rec(layout_ptr, sp.first, rx, ry, rw, first_h, mx, my);
                            }
                            if (my > div_y) {
                                const second_h = rh -| first_h -| 1;
                                break :blk rec(layout_ptr, sp.second, rx, ry + first_h + 1, rw, second_h, mx, my);
                            }
                            break :blk null;
                        },
                    }
                },
            };
        }
    };

    return Rec.rec(layout, layout.root.?, layout.x, layout.y, layout.width, layout.height, x, y);
}

fn beginFloatMove(state: *State, pane: *Pane, start_x: u16, start_y: u16) void {
    // Only movable if it has a title widget.
    if (float_title.getTitleRect(state, pane) == null) return;
    state.mouse_drag = .{ .float_move = .{ .uuid = pane.uuid, .start_x = start_x, .start_y = start_y, .orig_x = state.paneBorderX(pane), .orig_y = state.paneBorderY(pane) } };
}

fn beginFloatResize(state: *State, pane: *Pane, edge_mask: u8, start_x: u16, start_y: u16) void {
    state.mouse_drag = .{ .float_resize = .{ .uuid = pane.uuid, .edge_mask = edge_mask, .start_x = start_x, .start_y = start_y, .orig_x = state.paneBorderX(pane), .orig_y = state.paneBorderY(pane), .orig_w = state.paneBorderW(pane), .orig_h = state.paneBorderH(pane) } };
    // Show resize info overlay
    state.overlays.showResizeInfo(pane.uuid, pane.width, pane.height, state.paneBorderX(pane), state.paneBorderY(pane));
}

fn updateFloatMove(state: *State, pane: *Pane, mx: u16, my: u16, drag: *const State.MouseDragFloatMove) void {
    const dx: i32 = @as(i32, @intCast(mx)) - @as(i32, @intCast(drag.start_x));
    const dy: i32 = @as(i32, @intCast(my)) - @as(i32, @intCast(drag.start_y));

    const frame = state.floatFrameForPane(pane);
    const max_x: u16 = frame.max_x;
    const max_y: u16 = frame.max_y;

    var outer_x: i32 = @as(i32, @intCast(drag.orig_x)) - @as(i32, @intCast(state.layout_x));
    var outer_y: i32 = @as(i32, @intCast(drag.orig_y)) - @as(i32, @intCast(state.layout_y));
    outer_x += dx;
    outer_y += dy;
    if (outer_x < 0) outer_x = 0;
    if (outer_y < 0) outer_y = 0;
    if (outer_x > @as(i32, @intCast(max_x))) outer_x = @as(i32, @intCast(max_x));
    if (outer_y > @as(i32, @intCast(max_y))) outer_y = @as(i32, @intCast(max_y));

    const pos_x_pct: u8 = if (max_x > 0)
        @intCast(@min(100, (@as(u32, @intCast(outer_x)) * 100) / @as(u32, max_x)))
    else
        0;
    const pos_y_pct: u8 = if (max_y > 0)
        @intCast(@min(100, (@as(u32, @intCast(outer_y)) * 100) / @as(u32, max_y)))
    else
        0;

    state.setPaneFloatGeometry(
        pane,
        state.paneFloatWidthPct(pane),
        state.paneFloatHeightPct(pane),
        pos_x_pct,
        pos_y_pct,
        state.paneFloatPadX(pane),
        state.paneFloatPadY(pane),
    );

    state.resizeFloatingPanes();
    state.renderer.invalidate();
    state.force_full_render = true;
    state.needs_render = true;
}

fn updateFloatResize(state: *State, pane: *Pane, mx: u16, my: u16, drag: *const State.MouseDragFloatResize) void {
    const dx: i32 = @as(i32, @intCast(mx)) - @as(i32, @intCast(drag.start_x));
    const dy: i32 = @as(i32, @intCast(my)) - @as(i32, @intCast(drag.start_y));

    var x0: i32 = @as(i32, @intCast(drag.orig_x)) - @as(i32, @intCast(state.layout_x));
    var y0: i32 = @as(i32, @intCast(drag.orig_y)) - @as(i32, @intCast(state.layout_y));
    var w0: i32 = @intCast(drag.orig_w);
    var h0: i32 = @intCast(drag.orig_h);

    // Edge mask bits: 1=left 2=right 4=top 8=bottom
    if ((drag.edge_mask & 1) != 0) {
        x0 += dx;
        w0 -= dx;
    }
    if ((drag.edge_mask & 2) != 0) {
        w0 += dx;
    }
    if ((drag.edge_mask & 4) != 0) {
        y0 += dy;
        h0 -= dy;
    }
    if ((drag.edge_mask & 8) != 0) {
        h0 += dy;
    }

    const usable = state.floatUsableArea(state.paneFloatHasShadow(pane));

    const min_outer_w: i32 = @intCast((@as(u16, 1) + state.paneFloatPadX(pane)) * 2 + 1);
    const min_outer_h: i32 = @intCast((@as(u16, 1) + state.paneFloatPadY(pane)) * 2 + 1);

    if (w0 < min_outer_w) w0 = min_outer_w;
    if (h0 < min_outer_h) h0 = min_outer_h;
    if (w0 > @as(i32, @intCast(usable.w))) w0 = @as(i32, @intCast(usable.w));
    if (h0 > @as(i32, @intCast(usable.h))) h0 = @as(i32, @intCast(usable.h));

    if (x0 < 0) x0 = 0;
    if (y0 < 0) y0 = 0;

    const max_x: i32 = @as(i32, @intCast(usable.w)) - w0;
    const max_y: i32 = @as(i32, @intCast(usable.h)) - h0;
    if (x0 > max_x) x0 = max_x;
    if (y0 > max_y) y0 = max_y;

    // Convert to percentage fields.
    const usable_w_i: i32 = @intCast(@max(usable.w, 1));
    const usable_h_i: i32 = @intCast(@max(usable.h, 1));
    const width_pct: u8 = @intCast(@max(@as(i32, 1), @divTrunc(100 * w0, usable_w_i)));
    const height_pct: u8 = @intCast(@max(@as(i32, 1), @divTrunc(100 * h0, usable_h_i)));

    const max_x_u: u16 = @intCast(@max(@as(i32, 0), max_x));
    const max_y_u: u16 = @intCast(@max(@as(i32, 0), max_y));
    const pos_x_pct: u8 = if (max_x_u > 0)
        @intCast(@min(100, (@as(u32, @intCast(x0)) * 100) / @as(u32, max_x_u)))
    else
        0;
    const pos_y_pct: u8 = if (max_y_u > 0)
        @intCast(@min(100, (@as(u32, @intCast(y0)) * 100) / @as(u32, max_y_u)))
    else
        0;

    state.setPaneFloatGeometry(
        pane,
        width_pct,
        height_pct,
        pos_x_pct,
        pos_y_pct,
        state.paneFloatPadX(pane),
        state.paneFloatPadY(pane),
    );

    state.resizeFloatingPanes();
    state.renderer.invalidate();
    state.force_full_render = true;
    state.needs_render = true;

    // Update resize info overlay with new dimensions
    state.overlays.showResizeInfo(pane.uuid, pane.width, pane.height, state.paneBorderX(pane), state.paneBorderY(pane));
}

/// Synthesize cursor movement or SGR click events when clicking inside an
/// OSC 133 prompt input region (`cl=...` or `click_events=1|2`).
fn tryPromptClickMove(pane: *Pane, local_x: u16, local_y: u16) bool {
    const screen = pane.vt.terminal.screens.active;
    const click_pin = screen.pages.pin(.{ .viewport = .{ .x = @intCast(local_x), .y = local_y } }) orelse return false;

    switch (screen.semantic_prompt.click) {
        .none => return false,
        .cl => {
            const move = screen.promptClickMove(click_pin);
            if (move.left == 0 and move.right == 0) return false;
            const app_cursor = pane.vt.terminal.modes.get(.cursor_keys);
            const seq: []const u8 = if (move.left > 0)
                (if (app_cursor) "\x1bOD" else "\x1b[D")
            else
                (if (app_cursor) "\x1bOC" else "\x1b[C");
            const count = @min(@max(move.left, move.right), 512);
            var out: [512 * 3]u8 = undefined;
            var off: usize = 0;
            for (0..count) |_| {
                @memcpy(out[off .. off + seq.len], seq);
                off += seq.len;
            }
            pane.write(out[0..off]) catch return false;
            return true;
        },
        .click_events => |ce| {
            if (pane.vt.command_running) return false;
            var prompt_start_y: ?u16 = null;
            if (screen.pages.getBottomRight(.screen)) |bottom| {
                var it = bottom.promptIterator(.left_up, null);
                if (it.next()) |ppin| {
                    if (screen.pages.pointFromPin(.viewport, ppin)) |pt| {
                        prompt_start_y = @intCast(@min(pt.viewport.y, std.math.maxInt(u16)));
                    }
                }
            }
            const start_y = prompt_start_y orelse {
                if (screen.cursor.semantic_content != .input and
                    screen.cursor.page_cell.semantic_content != .input and
                    click_pin.rowAndCell().cell.semantic_content != .input) return false;
                return false;
            };
            if (local_y < start_y) return false;
            var buf: [64]u8 = undefined;
            const sgr: []const u8 = switch (ce) {
                .absolute => std.fmt.bufPrint(&buf, "\x1b[<0;{d};{d}M\x1b[<0;{d};{d}m", .{
                    @as(u32, local_x) + 1,
                    @as(u32, local_y) + 1,
                    @as(u32, local_x) + 1,
                    @as(u32, local_y) + 1,
                }) catch return false,
                .relative => blk: {
                    const rel_col: u32 = @as(u32, local_x) + 1;
                    const rel_row: u32 = @as(u32, local_y - start_y) + 1;
                    break :blk std.fmt.bufPrint(&buf, "\x1b[<0;{d};{d}M\x1b[<0;{d};{d}m", .{
                        rel_col, rel_row, rel_col, rel_row,
                    }) catch return false;
                },
            };
            pane.write(sgr) catch return false;
            return true;
        },
    }
}

fn copySelectionRange(state: *State, pane: *Pane, range: anytype) bool {
    state.mouse_selection.setRange(state.activeTabIndex(), pane.uuid, pane, range);
    const bytes = mouse_selection.extractText(state.allocator, pane, range) catch {
        state.notifications.showFor("Copy failed", 1200);
        state.needs_render = true;
        return true;
    };
    defer state.allocator.free(bytes);

    if (bytes.len == 0) {
        state.notifications.showFor("No text selected", 1200);
    } else {
        if (!copyTextToSystemClipboard(state, bytes)) {
            state.notifications.showFor("Clipboard copy failed", 1200);
            state.needs_render = true;
            return true;
        }
        state.notifications.showFor("Copied selection", 1200);
        state.overlay_engine.noteYank(state, pane, bytes.len, core.compat.milliTimestamp());
    }
    state.needs_render = true;
    return true;
}

fn copyTextToSystemClipboard(state: *State, bytes: []const u8) bool {
    core.vt.setHostClipboard(bytes);
    const stdout = std.Io.File.stdout();
    var buf: [256]u8 = undefined;
    var writer = stdout.writerStreaming(core.compat.io(), &buf);
    state.renderer.vx.copyToSystemClipboard(&writer.interface, bytes, state.allocator) catch |err| {
        core.logging.logError("terminal", "failed to copy mouse selection to system clipboard", err);
        state.notifications.showFor("Clipboard copy failed", 1400);
        return false;
    };
    writer.interface.flush() catch {};
    return true;
}

fn shapeForResizeEdge(mask: u8) vaxis.Mouse.Shape {
    const has_h = (mask & 1) != 0 or (mask & 2) != 0;
    const has_v = (mask & 4) != 0 or (mask & 8) != 0;
    if (has_h and !has_v) return .@"ew-resize";
    if (has_v and !has_h) return .@"ns-resize";
    return .@"ew-resize";
}

fn applyMouseShape(state: *State, shape: vaxis.Mouse.Shape) void {
    if (state.renderer.vx.screen.mouse_shape == shape) return;
    state.renderer.vx.setMouseShape(shape);
    state.needs_render = true;
}

pub fn resetShape(state: *State) void {
    applyMouseShape(state, .default);
}

fn mapGhosttyMouseShape(shape: ghostty.MouseShape) ?vaxis.Mouse.Shape {
    return switch (shape) {
        .default => null,
        .text, .vertical_text => .text,
        .pointer, .grab, .grabbing, .alias, .copy, .move, .context_menu, .all_scroll, .zoom_in, .zoom_out => .pointer,
        .help => .help,
        .progress => .progress,
        .wait => .wait,
        .cell, .crosshair => .cell,
        .ew_resize, .e_resize, .w_resize, .col_resize, .nesw_resize, .nwse_resize, .ne_resize, .nw_resize, .se_resize, .sw_resize => .@"ew-resize",
        .ns_resize, .n_resize, .s_resize, .row_resize => .@"ns-resize",
        .no_drop, .not_allowed => .default,
    };
}

pub fn syncHoveredMouseShape(state: *State) void {
    const mx = state.last_mouse_x orelse return;
    const my = state.last_mouse_y orelse return;
    const ev = MouseEvent{
        .btn = 32,
        .x = mx,
        .y = my,
        .is_release = false,
        .raw = .{ .col = @intCast(mx), .row = @intCast(my), .button = .none, .mods = .{}, .type = .motion },
    };
    applyMouseShape(state, desiredMouseShape(state, ev, false));
}

fn desiredMouseShape(state: *State, ev: MouseEvent, override_active: bool) vaxis.Mouse.Shape {
    if (state.mouse_drag != .none) {
        return switch (state.mouse_drag) {
            .split_resize => |d| if (d.dir == .horizontal) .@"ew-resize" else .@"ns-resize",
            .float_resize => |d| shapeForResizeEdge(d.edge_mask),
            .float_move => .pointer,
            .none => .default,
        };
    }

    if (state.config.tabs.status.enabled and ev.y == state.statusBarRow() and ev.x >= state.statusBarX() and ev.x < state.statusBarX() +| state.statusBarWidth()) {
        return .pointer;
    }

    const target = findFocusableAt(state, ev.x, ev.y) orelse {
        if (isSplitJunction(state, ev.x, ev.y)) return .pointer;
        if (hitTestDivider(state.currentLayout(), ev.x, ev.y)) |d| {
            return if (d.dir == .horizontal) .@"ew-resize" else .@"ns-resize";
        }
        return .default;
    };

    if (target.kind == .float) {
        const fp = target.pane;
        if (float_title.hitTestTitle(state, fp, ev.x, ev.y)) return .pointer;

        const in_content = ev.x >= fp.x and ev.x < fp.x + fp.width and ev.y >= fp.y and ev.y < fp.y + fp.height;
        if (!in_content) {
            var mask: u8 = 0;
            if (ev.x == state.paneBorderX(fp)) mask |= 1;
            if (ev.x == state.paneBorderX(fp) + state.paneBorderW(fp) -| 1) mask |= 2;
            if (ev.y == state.paneBorderY(fp)) mask |= 4;
            if (ev.y == state.paneBorderY(fp) + state.paneBorderH(fp) -| 1) mask |= 8;
            if (mask != 0) return shapeForResizeEdge(mask);
            return .pointer;
        }
    }

    const in_content = ev.x >= target.pane.x and ev.x < target.pane.x + target.pane.width and ev.y >= target.pane.y and ev.y < target.pane.y + target.pane.height;
    if (in_content and !override_active) {
        const local = toLocalClamped(target.pane, ev.x, ev.y);
        if (block_render.hitTestButton(target.pane, local.x, local.y, core.compat.milliTimestamp(), &state.config.blocks) != null) {
            return .pointer;
        }
        if (mapGhosttyMouseShape(target.pane.vt.terminal.mouse_shape)) |pane_shape| {
            return pane_shape;
        }
    }
    const tracking = target.pane.vt.terminal.flags.mouse_event != .none;
    if (in_content and (override_active or !tracking)) return .text;
    return .default;
}

pub fn handle(state: *State, mouse: vaxis.Mouse) bool {
    const ev = encodeMouseEvent(mouse);
    state.last_mouse_x = ev.x;
    state.last_mouse_y = ev.y;
    const mouse_mods = mouseModsMask(ev.btn);
    const sel_override = state.config.mouse.selection_override_mods;
    const override_active = sel_override != 0 and (mouse_mods & sel_override) == sel_override;

    applyMouseShape(state, desiredMouseShape(state, ev, override_active));

    // Resolve which painter region the pointer is over, and drop the pressed
    // region on release: without this the painter is told a button is held
    // down forever and keeps drawing it pressed.
    if (statusbar.noteHover(state, &state.config, state.term_width, state.term_height, state.view.tab_views, state.activeTabIndex(), state.runtime.sessionName(), ev.x, ev.y)) {
        state.needs_render = true;
    }
    if (ev.is_release) {
        statusbar.clearPress();
        state.needs_render = true;
    }

    const is_motion = (ev.btn & 32) != 0;
    const is_wheel = (!ev.is_release) and (ev.btn & 64) != 0;
    const is_left_btn = (ev.btn & 3) == 0;

    // Cancel title rename if user clicks elsewhere.
    if (!ev.is_release and !is_motion and is_left_btn and state.float_rename_uuid != null) {
        const uuid = state.float_rename_uuid.?;
        const pane = state.findPaneByUuid(uuid);
        if (pane == null or !float_title.hitTestTitle(state, pane.?, ev.x, ev.y)) {
            state.clearFloatRename();
        }
    }

    // While renaming a float title, consume clicks on the title itself so
    // release events are not forwarded into the pane as raw mouse sequences.
    if (state.float_rename_uuid) |uuid| {
        if (is_left_btn) {
            if (state.findPaneByUuid(uuid)) |pane| {
                if (float_title.hitTestTitle(state, pane, ev.x, ev.y)) {
                    return true;
                }
            }
        }
    }

    // Handle active drag modes.
    switch (state.mouse_drag) {
        .none => {},
        .split_resize => |d| {
            if (is_wheel) return true;
            if (ev.is_release) {
                state.mouse_drag = .none;
                state.syncSessionSplitRatio(d.first_anchor_uuid, d.second_anchor_uuid, d.split.ratio);
                return true;
            }
            if (!is_motion) return true;

            const rel_x: u16 = if (ev.x > d.x) ev.x - d.x else 0;
            const rel_y: u16 = if (ev.y > d.y) ev.y - d.y else 0;
            var ratio: f32 = d.split.ratio;
            if (d.dir == .horizontal and d.w > 0) {
                const off = @min(rel_x, d.w - 1);
                ratio = (@as(f32, @floatFromInt(off + 1))) / @as(f32, @floatFromInt(d.w));
            } else if (d.dir == .vertical and d.h > 0) {
                const off = @min(rel_y, d.h - 1);
                ratio = (@as(f32, @floatFromInt(off + 1))) / @as(f32, @floatFromInt(d.h));
            }
            if (ratio < 0.1) ratio = 0.1;
            if (ratio > 0.9) ratio = 0.9;
            d.split.ratio = ratio;
            state.currentLayout().recalculateLayout();
            state.renderer.invalidate();
            state.force_full_render = true;
            state.needs_render = true;
            return true;
        },
        .float_move => |d| {
            if (is_wheel) return true;
            if (ev.is_release) {
                state.mouse_drag = .none;
                if (state.findPaneByUuid(d.uuid)) |pane| {
                    if (!state.syncFamilyFloats(pane, state.activeFloatingIndex() != null and state.view.float_views.items[state.activeFloatingIndex().?] == pane)) {
                        if (state.paneSticky(pane) or state.paneIsPwd(pane)) {
                            terminal_main.debugLogUuid(
                                &pane.uuid,
                                "float move: session sync rejected for shared sticky/per-CWD float; kept local geometry",
                                .{},
                            );
                            return true;
                        }
                        state.notifications.show("Move float failed: session sync rejected update");
                    }
                }
                return true;
            }
            if (!is_motion) return true;
            if (state.findPaneByUuid(d.uuid)) |p| {
                updateFloatMove(state, p, ev.x, ev.y, &d);
            }
            return true;
        },
        .float_resize => |d| {
            if (is_wheel) return true;
            if (ev.is_release) {
                state.mouse_drag = .none;
                state.overlays.hideResizeInfo();
                state.needs_render = true;
                if (state.findPaneByUuid(d.uuid)) |pane| {
                    if (!state.syncFamilyFloats(pane, state.activeFloatingIndex() != null and state.view.float_views.items[state.activeFloatingIndex().?] == pane)) {
                        if (state.paneSticky(pane) or state.paneIsPwd(pane)) {
                            terminal_main.debugLogUuid(
                                &pane.uuid,
                                "float resize: session sync rejected for shared sticky/per-CWD float; kept local geometry",
                                .{},
                            );
                            return true;
                        }
                        state.notifications.show("Resize float failed: session sync rejected update");
                    }
                }
                return true;
            }
            if (!is_motion) return true;
            if (state.findPaneByUuid(d.uuid)) |p| {
                updateFloatResize(state, p, ev.x, ev.y, &d);
            }
            return true;
        },
    }

    // Selection: if a mux selection is currently active, consume drag/release
    // regardless of where the pointer is.
    if (state.mouse_selection.active) {
        if (state.mouse_selection.pane_uuid) |uuid| {
            if (state.mouse_selection.tab) |tab_idx| {
                if (tab_idx == state.activeTabIndex()) {
                    if (state.findPaneByUuid(uuid)) |sel_pane| {
                        const local = toLocalClamped(sel_pane, ev.x, ev.y);

                        if (!ev.is_release and is_motion and is_left_btn and !is_wheel) {
                            state.mouse_selection.update(sel_pane, local.x, local.y);
                            state.needs_render = true;
                            return true;
                        }

                        if (ev.is_release) {
                            state.mouse_selection.update(sel_pane, local.x, local.y);
                            const dragged = state.mouse_selection.releaseGesture(sel_pane, local.x, local.y);
                            state.mouse_selection.finish();
                            if (state.mouse_selection.bufRangeForPane(state.activeTabIndex(), sel_pane)) |range| {
                                const bytes = mouse_selection.extractText(state.allocator, sel_pane, range) catch {
                                    state.notifications.showFor("Copy failed", 1200);
                                    state.needs_render = true;
                                    return true;
                                };
                                defer state.allocator.free(bytes);
                                if (bytes.len == 0) {
                                    state.notifications.showFor("No text selected", 1200);
                                } else {
                                    if (!copyTextToSystemClipboard(state, bytes)) {
                                        state.notifications.showFor("Clipboard copy failed", 1200);
                                        state.needs_render = true;
                                        return true;
                                    }
                                    state.notifications.showFor("Copied selection", 1200);
                                    state.overlay_engine.noteYank(state, sel_pane, bytes.len, core.compat.milliTimestamp());
                                }
                            } else if (!dragged and state.mouse_click_count == 1) {
                                _ = tryPromptClickMove(sel_pane, local.x, local.y);
                            }
                            state.needs_render = true;
                            return true;
                        }
                    } else {
                        state.mouse_selection.clear();
                    }
                } else {
                    state.mouse_selection.clear();
                }
            }
        }
    }

    // Status bar tab switching and actions should only fire on actual button
    // presses, not hover/motion or wheel events.
    if (!ev.is_release and !is_motion and !is_wheel and state.config.tabs.status.enabled and ev.y == state.statusBarRow() and ev.x >= state.statusBarX() and ev.x < state.statusBarX() +| state.statusBarWidth()) {
        if (is_left_btn) {
            if (statusbar.hitTestTab(state, state.allocator, &state.config, state.term_width, state.term_height, state.view.tab_views, state.activeTabIndex(), state.runtime.sessionName(), ev.x, ev.y)) |ti| {
                state.overlay_engine.noteBarClick(state, ev.x, ev.y, core.compat.milliTimestamp());
                if (ti != state.activeTabIndex()) {
                    @import("tab_switch.zig").switchToTab(state, ti);
                } else {
                    dismissFloatsForActiveTabClick(state);
                }
                return true;
            }
        }

        if (statusbar.hitTestAction(
            state,
            state.allocator,
            &state.config,
            state.term_width,
            state.term_height,
            state.view.tab_views,
            state.activeTabIndex(),
            state.runtime.sessionName(),
            ev.x,
            ev.y,
            @intCast(ev.btn & 3),
        )) |cmd| {
            state.overlay_engine.noteBarClick(state, ev.x, ev.y, core.compat.milliTimestamp());
            runStatusbarAction(state, cmd);
            return true;
        }
    }

    // Panels sit outside their pane, so this is checked before the pane search
    // below -- which by construction cannot match a point outside every pane.
    if (!ev.is_release and !is_motion) {
        if (@import("decor.zig").hitTestVisible(state, ev.x, ev.y, @intCast(ev.btn & 3))) |cmd| {
            runStatusbarAction(state, cmd);
            return true;
        }
    }

    const target = findFocusableAt(state, ev.x, ev.y);
    // Update block copy-button hover highlight across panes.
    {
        const now_ms = core.compat.milliTimestamp();
        const hit_pane: ?*Pane = if (target) |t| blk: {
            if (!override_active and ev.x >= t.pane.x and ev.x < t.pane.x + t.pane.width and ev.y >= t.pane.y and ev.y < t.pane.y + t.pane.height) {
                break :blk t.pane;
            }
            break :blk null;
        } else null;
        var hover_block_seq: u32 = 0;
        var hover_seq: u32 = 0;
        var hover_btn: core.blocks.CopyButtonKind = .none;
        if (hit_pane) |hp| {
            const local = toLocalClamped(hp, ev.x, ev.y);
            const hit = block_render.hitTestBlockAndButton(hp, local.x, local.y, now_ms, &state.config.blocks);
            hover_block_seq = hit.block_seq;
            if (hit.button) |hb| {
                hover_seq = hb.block_seq;
                hover_btn = hb.kind;
                if (hover_block_seq == 0) hover_block_seq = hb.block_seq;
            }
        }
        var sp_it = state.currentLayout().splitIterator();
        while (sp_it.next()) |pp| {
            const p = pp.*;
            const nbs: u32 = if (hit_pane == p) hover_block_seq else 0;
            const ns: u32 = if (hit_pane == p) hover_seq else 0;
            const nb: core.blocks.CopyButtonKind = if (hit_pane == p) hover_btn else .none;
            if (p.vt.blocks.hover_block_seq != nbs or p.vt.blocks.hover_seq != ns or p.vt.blocks.hover_btn != nb) {
                p.vt.blocks.hover_block_seq = nbs;
                p.vt.blocks.hover_seq = ns;
                p.vt.blocks.hover_btn = nb;
                p.vt_gen +%= 1;
                state.needs_render = true;
            }
        }
        for (state.view.float_views.items) |fp| {
            const nbs: u32 = if (hit_pane == fp) hover_block_seq else 0;
            const ns: u32 = if (hit_pane == fp) hover_seq else 0;
            const nb: core.blocks.CopyButtonKind = if (hit_pane == fp) hover_btn else .none;
            if (fp.vt.blocks.hover_block_seq != nbs or fp.vt.blocks.hover_seq != ns or fp.vt.blocks.hover_btn != nb) {
                fp.vt.blocks.hover_block_seq = nbs;
                fp.vt.blocks.hover_seq = ns;
                fp.vt.blocks.hover_btn = nb;
                fp.vt_gen +%= 1;
                state.needs_render = true;
            }
        }
    }

    const forward_to_app = if (target) |t|
        ev.x >= t.pane.x and ev.x < t.pane.x + t.pane.width and
            ev.y >= t.pane.y and ev.y < t.pane.y + t.pane.height and
            shouldForwardToPane(t.pane, ev, override_active)
    else
        false;

    // Wheel scroll.
    if (is_wheel) {
        const wheel_dir = ev.btn & 3;
        if (target) |t| {
            const selection_owns = (state.mouse_selection.pane_uuid != null and std.mem.eql(u8, &state.mouse_selection.pane_uuid.?, &t.pane.uuid)) and (state.mouse_selection.active or state.mouse_selection.has_range);
            const use_mux_scroll = !forward_to_app or override_active or selection_owns;
            if (!use_mux_scroll) {
                forwardMouseToPane(t.pane, ev);
            } else {
                if (wheel_dir == 0) {
                    t.pane.scrollUp(3);
                } else if (wheel_dir == 1) {
                    t.pane.scrollDown(3);
                }

                if (state.mouse_selection.active and state.mouse_selection.pane_uuid != null and std.mem.eql(u8, &state.mouse_selection.pane_uuid.?, &t.pane.uuid)) {
                    state.mouse_selection.update(t.pane, state.mouse_selection.last_local.x, state.mouse_selection.last_local.y);
                }
                state.needs_render = true;
            }
        }
        return true;
    }

    // Left button press: split-divider resize, float move/resize/title rename, focus, selection.
    if (!ev.is_release and !is_motion and is_left_btn) {
        // Split divider drag starts only when click isn't inside a pane.
        if (target == null and !isSplitJunction(state, ev.x, ev.y)) {
            if (hitTestDivider(state.currentLayout(), ev.x, ev.y)) |hit| {
                state.mouse_drag = .{ .split_resize = hit };
                return true;
            }
        }

        if (target) |t| {
            focusTarget(state, t);

            // Float border interactions.
            if (t.kind == .float) {
                const fp = t.pane;
                const in_content = ev.x >= fp.x and ev.x < fp.x + fp.width and ev.y >= fp.y and ev.y < fp.y + fp.height;

                // Title move/rename (only if title exists and click is on it).
                if (float_title.hitTestTitle(state, fp, ev.x, ev.y)) {
                    // Double-click title: begin rename in-place.
                    const now_ms = core.compat.milliTimestamp();
                    const same = state.mouse_title_last_uuid != null and std.mem.eql(u8, &state.mouse_title_last_uuid.?, &fp.uuid);
                    const within_time = now_ms - state.mouse_title_last_ms <= 400;
                    const within_dist = absDiffU16(ev.x, state.mouse_title_last_x) <= 1 and absDiffU16(ev.y, state.mouse_title_last_y) <= 1;
                    var count: u8 = 1;
                    if (same and within_time and within_dist) {
                        count = @min(@as(u8, 2), state.mouse_title_click_count + 1);
                    }
                    state.mouse_title_last_ms = now_ms;
                    state.mouse_title_click_count = count;
                    state.mouse_title_last_uuid = fp.uuid;
                    state.mouse_title_last_x = ev.x;
                    state.mouse_title_last_y = ev.y;

                    if (count == 2) {
                        state.beginFloatRename(fp);
                        return true;
                    }

                    beginFloatMove(state, fp, ev.x, ev.y);
                    return true;
                }

                // Border resize drag.
                if (!in_content) {
                    // Identify which edge/corner.
                    var mask: u8 = 0;
                    if (ev.x == state.paneBorderX(fp)) mask |= 1;
                    if (ev.x == state.paneBorderX(fp) + state.paneBorderW(fp) -| 1) mask |= 2;
                    if (ev.y == state.paneBorderY(fp)) mask |= 4;
                    if (ev.y == state.paneBorderY(fp) + state.paneBorderH(fp) -| 1) mask |= 8;

                    if (mask != 0) {
                        beginFloatResize(state, fp, mask, ev.x, ev.y);
                        return true;
                    }
                }
            }

            const in_content = ev.x >= t.pane.x and ev.x < t.pane.x + t.pane.width and ev.y >= t.pane.y and ev.y < t.pane.y + t.pane.height;
            if (in_content and !override_active) {
                const local = toLocalClamped(t.pane, ev.x, ev.y);
                const now_ms = core.compat.milliTimestamp();
                if (block_render.hitTestButton(t.pane, local.x, local.y, now_ms, &state.config.blocks)) |hit| {
                    if (hit.kind == .fold) {
                        if (t.pane.toggleBlockFold(hit.block_seq)) {
                            state.renderer.invalidate();
                            state.force_full_render = true;
                            state.needs_render = true;
                        }
                        return true;
                    }
                    const bytes = switch (hit.kind) {
                        .cmd => block_render.extractBlockCommand(state.allocator, t.pane, hit) catch null,
                        .out => block_render.extractBlockOutput(state.allocator, t.pane, hit) catch null,
                        .fold, .none => null,
                    };
                    if (bytes) |b| {
                        defer state.allocator.free(b);
                        if (b.len > 0) {
                            if (copyTextToSystemClipboard(state, b)) {
                                state.notifications.showFor(if (hit.kind == .cmd) "Copied command" else "Copied output", 1200);
                                state.overlay_engine.noteYank(state, t.pane, b.len, now_ms);
                                t.pane.vt.blocks.copied_seq = hit.block_seq;
                                t.pane.vt.blocks.copied_btn = hit.kind;
                                t.pane.vt.blocks.copied_until_ms = now_ms + 1200;
                                t.pane.vt_gen +%= 1;
                                state.renderer.invalidate();
                                state.force_full_render = true;
                                state.needs_render = true;
                            }
                        } else {
                            state.notifications.showFor(if (hit.kind == .cmd) "No command to copy" else "No output to copy", 1200);
                            state.needs_render = true;
                        }
                    }
                    return true;
                }
            }
            const use_mux_selection = in_content and !forward_to_app;

            if (!use_mux_selection and (state.mouse_selection.has_range or state.mouse_selection.active)) {
                state.mouse_selection.clear();
                state.needs_render = true;
            }

            if (use_mux_selection) {
                const local = toLocalClamped(t.pane, ev.x, ev.y);

                const now_ms = core.compat.milliTimestamp();
                const same_pane = state.mouse_click_last_pane_uuid != null and std.mem.eql(u8, &state.mouse_click_last_pane_uuid.?, &t.pane.uuid);
                const within_time = now_ms - state.mouse_click_last_ms <= 400;
                const within_dist = absDiffU16(local.x, state.mouse_click_last_x) <= 1 and absDiffU16(local.y, state.mouse_click_last_y) <= 1;

                var click_count: u8 = 1;
                if (same_pane and within_time and within_dist) {
                    click_count = @min(@as(u8, 4), state.mouse_click_count + 1);
                }
                state.mouse_click_last_ms = now_ms;
                state.mouse_click_count = click_count;
                state.mouse_click_last_pane_uuid = t.pane.uuid;
                state.mouse_click_last_x = local.x;
                state.mouse_click_last_y = local.y;

                if (ev.raw.mods.ctrl) {
                    if (mouse_selection.selectOutputRange(t.pane, local.x, local.y)) |range| {
                        return copySelectionRange(state, t.pane, range);
                    }
                }

                if (click_count == 2) {
                    if (state.mouse_selection.pressGesture(state.activeTabIndex(), t.pane.uuid, t.pane, local.x, local.y, false, false)) |range| {
                        return copySelectionRange(state, t.pane, range);
                    }
                    if (mouse_selection.selectWordRange(t.pane, local.x, local.y)) |range| {
                        return copySelectionRange(state, t.pane, range);
                    }
                } else if (click_count == 3) {
                    if (state.mouse_selection.pressGesture(state.activeTabIndex(), t.pane.uuid, t.pane, local.x, local.y, false, false)) |range| {
                        return copySelectionRange(state, t.pane, range);
                    }
                    if (mouse_selection.selectLineRange(t.pane, local.x, local.y)) |range| {
                        return copySelectionRange(state, t.pane, range);
                    }
                } else if (click_count == 4) {
                    if (mouse_selection.selectOutputRange(t.pane, local.x, local.y)) |range| {
                        return copySelectionRange(state, t.pane, range);
                    }
                    if (mouse_selection.selectLineRange(t.pane, local.x, local.y)) |range| {
                        return copySelectionRange(state, t.pane, range);
                    }
                }

                _ = state.mouse_selection.pressGesture(state.activeTabIndex(), t.pane.uuid, t.pane, local.x, local.y, ev.raw.mods.alt, false);
                state.needs_render = true;
            } else if (forward_to_app) {
                forwardMouseToPane(t.pane, ev);
            }
        } else {
            if (state.mouse_selection.has_range or state.mouse_selection.active) {
                state.mouse_selection.clear();
                state.needs_render = true;
            }
        }

        return true;
    }

    // Other mouse events include release and tracking-mode motion.
    if (target) |t| {
        if (forward_to_app) {
            forwardMouseToPane(t.pane, ev);
            return true;
        }
    }

    return true;
}
