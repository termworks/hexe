const std = @import("std");
const core = @import("core");

const State = @import("state.zig").State;
const CursorInfo = @import("render_core.zig").CursorInfo;
const Renderer = @import("render_core.zig").Renderer;
const ghostty = @import("ghostty-vt");

const statusbar = @import("statusbar.zig");
const popup_render = @import("popup_render.zig");
const borders = @import("borders.zig");
const mouse_selection = @import("mouse_selection.zig");
const float_title = @import("float_title.zig");
const float_slots = @import("float_slots.zig");
const overlay_render = @import("overlay_render.zig");
const overlay_engine_mod = @import("overlay_engine.zig");
const notification = @import("notification.zig");
const render_vx = @import("render_vx.zig");
const vaxis = @import("vaxis");
const pane_search = @import("pane_search.zig");
const vt_bridge = @import("vt_bridge.zig");
const region_render = @import("region_render.zig");
const decor = @import("decor.zig");
const float_util = @import("float_util.zig");
const loop_mouse = @import("loop_mouse.zig");
const sanitizeLabelUtf8 = @import("text_width.zig").sanitizeLabelUtf8;
const Pane = @import("pane.zig").Pane;

/// Draw the scrollback-search prompt on the bottom terminal row:
/// `/<query>` while typing, `/<query>  [i/N]` (or `[no matches]`) after running.
fn renderSearchPrompt(state: *State, renderer: *Renderer) void {
    const start_x = state.statusBarX();
    const w = state.statusBarWidth();
    if (w == 0 or state.term_height == 0) return;
    const row: u16 = state.statusBarRow();
    const sm = &state.search_mode;

    var buf: [576]u8 = undefined;
    const text: []const u8 = switch (sm.phase) {
        .typing => std.fmt.bufPrint(&buf, "/{s}", .{sm.query.items}) catch "/",
        .results => if (sm.match_count == 0)
            std.fmt.bufPrint(&buf, "/{s}  [no matches]", .{sm.query.items}) catch "/"
        else
            std.fmt.bufPrint(&buf, "/{s}  [{d}/{d}]", .{ sm.query.items, sm.current, sm.match_count }) catch "/",
    };

    const bar_style: vaxis.Style = .{ .bg = .{ .index = 4 }, .fg = .{ .index = 15 } };
    var x: u16 = 0;
    while (x < w) : (x += 1) {
        renderer.setVaxisCell(start_x + x, row, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = bar_style });
    }
    x = 0;
    if (std.unicode.Utf8View.init(text)) |view| {
        var it = view.iterator();
        while (it.nextCodepointSlice()) |cp_bytes| {
            if (x >= w) break;
            renderer.setVaxisCell(start_x + x, row, .{ .char = .{ .grapheme = cp_bytes, .width = 1 }, .style = bar_style });
            x += 1;
        }
    } else |_| {
        for (text) |b| {
            if (x >= w) break;
            renderer.setVaxisCell(start_x + x, row, .{ .char = .{ .grapheme = &[_]u8{b}, .width = 1 }, .style = bar_style });
            x += 1;
        }
    }
}

/// Highlight a search match's cells (inclusive viewport range, pane-local) over
/// the already-drawn focused pane. `current` matches reverse-video; others get
/// a yellow tint.
/// The stretch layout of viewport row `y`, or null for an ordinary row.
fn stretchRow(pane: *Pane, y: u16) ?struct { raw: []const ghostty.page.Cell, info: vt_bridge.StretchInfo } {
    if (pane.vt.stretch.count == 0) return null;
    const rs = pane.getRenderState() catch return null;
    const rows = rs.row_data.slice();
    if (y >= rows.len) return null;
    const raw = rows.items(.cells)[y].slice().items(.raw);
    const info = vt_bridge.stretchInfo(raw, @min(@as(usize, pane.width), rs.cols)) orelse return null;
    return .{ .raw = raw, .info = info };
}

/// A cursor on an OSC 44102 stretch row sits where the row is drawn, not where
/// its cells are stored.
fn stretchedCursorX(pane: *Pane, abs_x: u16, abs_y: u16) u16 {
    const row = stretchRow(pane, abs_y -| pane.y) orelse return abs_x;
    const drawn = vt_bridge.stretchColumn(row.raw, row.info, abs_x -| pane.x);
    return pane.x + @as(u16, @intCast(@min(drawn, pane.width -| 1)));
}

fn highlightSearchMatch(renderer: *Renderer, pane: *Pane, m: pane_search.PaneSearch.MatchViewport, current: bool) void {
    if (pane.width == 0 or pane.height == 0) return;
    var y = m.sy;
    while (y <= m.ey and y < pane.height) : (y += 1) {
        var row_start: u16 = if (y == m.sy) m.sx else 0;
        var row_end: u16 = if (y == m.ey) m.ex else pane.width - 1;
        if (stretchRow(pane, y)) |row| {
            row_start = @intCast(@min(vt_bridge.stretchColumn(row.raw, row.info, row_start), pane.width - 1));
            row_end = @intCast(@min(vt_bridge.stretchColumn(row.raw, row.info, @as(usize, row_end) + 1) -| 1, pane.width - 1));
        }
        var x = row_start;
        while (x <= row_end and x < pane.width) : (x += 1) {
            const cx = pane.x + x;
            const cy = pane.y + y;
            if (renderer.getVaxisCell(cx, cy)) |cell| {
                var c = cell;
                if (current) {
                    c.style.reverse = true;
                } else {
                    c.style.bg = .{ .index = 3 };
                    c.style.fg = .{ .index = 0 };
                }
                renderer.setVaxisCell(cx, cy, c);
            }
        }
    }
}

/// Position name the painter understands, from the pokemon widget config.
fn spritePositionName(pos: anytype) []const u8 {
    return switch (pos) {
        .topleft => "topleft",
        .topright => "topright",
        .bottomleft => "bottomleft",
        .bottomright => "bottomright",
        .center => "center",
    };
}

/// Composite every live drawing.
///
/// A drawing is bytes and a rectangle, and nothing else. It borrows no config
/// from anywhere: an earlier version could also name a painter view, which
/// meant reaching into the STATUS BAR's painter and refresh interval to render
/// something that has nothing to do with the bar. A caller that wants a painter
/// can run one and send what it draws.
///
/// Last, so a caller putting something on the screen puts it ON the screen --
/// over panes, over chrome, over the bar. A drawing that has timed out is
/// dropped here rather than on a timer: one nobody is drawing does not need
/// collecting on schedule.
fn drawDrawings(state: *State, renderer: *Renderer, stdout: std.Io.File) void {
    if (state.drawings.count() == 0) return;
    state.drawings.sweep(core.compat.milliTimestamp());

    var it = state.drawings.iterator();
    while (it.next()) |d| {
        if (d.width == 0 or d.height == 0) continue;
        const at = d.origin(state.term_width, state.term_height, state.status_height);

        if (d.image_path != null or d.image_b64 != null) {
            if (!renderer.vx.caps.kitty_graphics) continue;
            const vfmt: vaxis.Image.TransmitFormat = switch (d.image_format) {
                .png => .png,
                .rgb => .rgb,
                .rgba => .rgba,
            };
            const img_id = d.vaxis_image_id orelse blk: {
                var tty_buf: [4096]u8 = undefined;
                var writer = stdout.writerStreaming(core.compat.io(), &tty_buf);
                const uploaded = if (d.image_path) |path|
                    renderer.vx.transmitLocalImagePath(
                        renderer.frame_arena.allocator(),
                        &writer.interface,
                        path,
                        d.image_px_w,
                        d.image_px_h,
                        .file,
                        vfmt,
                    )
                else
                    renderer.vx.transmitPreEncodedImage(
                        &writer.interface,
                        d.image_b64.?,
                        d.image_px_w,
                        d.image_px_h,
                        vfmt,
                    );
                const img = uploaded catch |err| {
                    core.logging.logError("terminal", "failed to transmit direct drawing image", err);
                    continue;
                };
                d.vaxis_image_id = img.id;
                break :blk img.id;
            };
            const win = renderer.vx.window().child(.{
                .x_off = @intCast(at.x),
                .y_off = @intCast(at.y),
                .width = d.width,
                .height = d.height,
            });
            const vimg: vaxis.Image = .{ .id = img_id, .width = d.image_px_w, .height = d.image_px_h };
            vimg.draw(win, .{ .scale = .fit }) catch {};
            continue;
        }

        if (d.content.len == 0) continue;
        const cache = region_render.active orelse continue;
        _ = region_render.drawSurface(renderer, cache, d.name, d.content, at.x, at.y, d.width, d.height, stdout);
    }
}

fn drawPaneSprite(state: *State, renderer: *Renderer, pane: *Pane, stdout: std.Io.File) void {
    const cache = region_render.active orelse return;
    const name = pane.pokemon_state.sprite_name orelse state.paneName(pane.uuid) orelse return;
    region_render.drawPaneSprite(
        renderer,
        cache,
        &state.config.tabs.status,
        name,
        pane.pokemon_state.is_shiny,
        spritePositionName(state.pop_config.widgets.pokemon.position),
        pane.x,
        pane.y,
        pane.width,
        pane.height,
        stdout,
    );
}

fn drawPaneRenderState(
    renderer: *Renderer,
    host_colors: *@import("host_colors.zig").HostColors,
    pane: *Pane,
    state: *const ghostty.RenderState,
    x: u16,
    y: u16,
    width: u16,
    height: u16,
    stdout: std.Io.File,
    occluders: []const vt_bridge.Rect,
    left_margin: u16,
    right_margin: u16,
    glass_blocks: bool,
    blocks_cfg: *const core.config.Config.BlocksConfig,
) void {
    const root = renderer.vx.window();
    const win = root.child(.{
        .x_off = @intCast(x),
        .y_off = @intCast(y),
        .width = width,
        .height = height,
    });
    const has_side_pad = glass_blocks or left_margin > 0 or right_margin > 0;
    pane.vt.blocks.respect_fold_hint = blocks_cfg.fold.respect_hint;
    pane.vt.blocks.auto_fold_lines = blocks_cfg.fold.auto_fold_lines;
    pane.vt.blocks.gap = blocks_cfg.gap;
    vt_bridge.drawRenderState(win, state, width, height, renderer.frame_arena.allocator(), &pane.vt, host_colors, &renderer.vx, stdout, occluders, glass_blocks, has_side_pad, blocks_cfg, pane.knot_sessions.active());
    {
        const dview = pane.getDisplayView(core.compat.milliTimestamp(), blocks_cfg.gap) catch return;
        const want_top = !pane.vt.inAltScreen() and (if (dview.blocks_enabled or dview.projected) dview.has_above else paneHasScrollbackAbove(pane));
        const want_bot = !pane.vt.inAltScreen() and pane.isScrolled();
        if (!glass_blocks and (left_margin > 0 or right_margin > 0)) {
            @import("block_render.zig").drawBlockFrameVaxis(root, x, y, width, height, left_margin, right_margin, dview, &pane.vt.blocks, blocks_cfg, want_top, want_bot, occluders);
        }
        if (want_top or want_bot) {
            const rule_x = x -| left_margin;
            const rule_w = width +| left_margin +| right_margin;
            @import("block_render.zig").drawContinuationRulesVaxis(root, rule_x, y, rule_w, height, want_top, want_bot, occluders);
        }
    }
}

/// Every visible float's outer rectangle, in the order they are drawn.
///
/// Cells are composited by whoever writes them last, but an image is not: the
/// terminal draws it from one anchor cell across as many cells as the placement
/// claims. So a pane's images have to be trimmed against whatever will be drawn
/// on top of them, and that means knowing the floats before the panes are
/// drawn rather than after.
///
/// The border is part of it -- a picture drawn over a float's frame is the same
/// bug as one drawn over its contents.
fn collectFloatRects(state: *State, out: *[MAX_TRACKED_FLOATS]vt_bridge.Rect) []const vt_bridge.Rect {
    var n: usize = 0;
    const active = state.activeFloatingIndex();
    const glass_pad_x: u16 = if (state.outer_ext_caps.has_44200 and state.config.tabs.status.layer != .off) 1 else 0;

    for (state.view.float_views.items, 0..) |pane, i| {
        if (n >= out.len) break;
        if (active == i) continue; // drawn last, appended below
        if (!state.paneVisibleOnTab(pane, state.activeTabIndex())) continue;
        if (!state.isCurrentFamilyMember(pane)) continue;
        if (state.paneParentTab(pane)) |parent| {
            if (parent != state.activeTabIndex()) continue;
        }
        out[n] = .{
            .x = state.paneBorderX(pane) -| glass_pad_x,
            .y = state.paneBorderY(pane),
            .w = state.paneBorderW(pane) +| (glass_pad_x * 2),
            .h = state.paneBorderH(pane),
        };
        n += 1;
    }

    if (active) |idx| {
        if (n < out.len and idx < state.view.float_views.items.len) {
            const pane = state.view.float_views.items[idx];
            const on_tab = if (state.paneParentTab(pane)) |parent|
                parent == state.activeTabIndex()
            else
                true;
            if (on_tab and state.paneVisibleOnTab(pane, state.activeTabIndex()) and
                state.isCurrentFamilyMember(pane))
            {
                out[n] = .{
                    .x = state.paneBorderX(pane) -| glass_pad_x,
                    .y = state.paneBorderY(pane),
                    .w = state.paneBorderW(pane) +| (glass_pad_x * 2),
                    .h = state.paneBorderH(pane),
                };
                n += 1;
            }
        }
    }

    return out[0..n];
}

/// Enough for any plausible number of floats on one screen. Past this the
/// extras simply do not occlude, which is the pre-existing behaviour.
const MAX_TRACKED_FLOATS = 32;

const FloatBorderHeader = struct {
    title: []const u8,
    family: borders.FloatFamilyChips = .{},
};

fn composeFloatBorderHeader(state: *State, pane: *const Pane) FloatBorderHeader {
    var family: borders.FloatFamilyChips = .{};
    var title_pane: *const Pane = pane;

    if (state.familyRootOf(pane)) |root| {
        var members_buf: [16]State.FamilyMember = undefined;
        const members = state.familyMembers(root, &members_buf);
        for (members) |m| {
            // The family's title always belongs to its initial/root float
            // (chip 0), so stepping through sub-floats never rewrites it.
            if (std.mem.eql(u8, &m.uuid, &root)) {
                title_pane = m.pane;
            }
            if (family.len < family.indices.len) {
                family.indices[family.len] = m.index;
                family.len += 1;
            }
        }
        family.active_index = if (state.paneFloatState(pane)) |fs| fs.family_index else 0;
    }

    const title = blk: {
        if (state.paneFloatTitle(title_pane)) |t| break :blk t;
        const float_key = state.paneFloatKey(title_pane);
        if (float_key != 0) {
            if (state.getLayoutFloatByKey(float_key)) |fd| {
                if (fd.title) |t| break :blk t;
            }
        }
        break :blk "";
    };
    const pokemon = state.paneName(title_pane.uuid) orelse "";
    const base = if (title.len > 0) title else pokemon;
    return .{ .title = base, .family = family };
}

/// Push a namespace's cursor colour to the host terminal, or take it back.
///
/// The cursor is the terminal's own, not a cell hexe paints, so OSC 12 is the
/// only way to colour it — and OSC 12 is global, which is why this is strictly
/// change-driven. Moving the cursor within one zone emits nothing; crossing
/// into a zone with a different colour emits once. `OSC 112` restores the
/// terminal's own colour when the cursor leaves a namespace that set one.
fn applyCursorColor(state: *State, want: ?core.palette.RGB) void {
    const same = blk: {
        if (want == null and state.cursor_color == null) break :blk true;
        const a_rgb = want orelse break :blk false;
        const b_rgb = state.cursor_color orelse break :blk false;
        break :blk a_rgb.r == b_rgb.r and a_rgb.g == b_rgb.g and a_rgb.b == b_rgb.b;
    };
    if (same) return;

    var buf: [32]u8 = undefined;
    const seq = if (want) |c|
        std.fmt.bufPrint(&buf, "\x1b]12;#{x:0>2}{x:0>2}{x:0>2}\x07", .{ c.r, c.g, c.b }) catch return
    else
        // Nothing to undo if we never set one: a bare reset would clobber a
        // colour the user's own terminal config chose.
        if (!state.cursor_color_set) {
            state.cursor_color = null;
            return;
        } else "\x1b]112\x07";

    core.compat.stdoutWriteAll(seq) catch |err| {
        core.logging.logError("terminal", "failed to set cursor colour", err);
        return;
    };
    state.cursor_color = want;
    if (want != null) state.cursor_color_set = true;
}

pub fn renderTo(state: *State, stdout: std.Io.File) !void {
    const renderer = &state.renderer;

    // Begin a new frame.
    state.status_layers.beginFrame();
    state.status_layers.stack_ctx = state.outer_ext_caps.has_stack_ctx;
    state.status_layers.painter_exec = state.config.tabs.status.exec;
    state.pane_layer_proxy.beginFrame();

    // Tab-less frame: the bare-`hexe` startup chooser is asking whether to
    // attach / load .hexe.lua before any pane exists. Everything below indexes
    // the active tab, so draw the MUX popup on an empty screen and stop.
    if (state.view.tab_views.items.len == 0) {
        state.host_colors.beginFrame();
        renderer.vx.screen.clear();
        state.last_z0_valid = false;
        // Same order as the full path: notifications first, MUX popup on top.
        notification.renderFull(&state.notifications, renderer, state.term_width, state.term_height);
        if (state.popups.getActivePopup()) |popup| {
            popup_render.draw(renderer, popup, &state.pop_config.carrier, state.term_width, state.term_height);
        }
        try render_vx.renderFrameWithLayers(
            &renderer.vx,
            stdout,
            CursorInfo{},
            state.force_full_render,
            &.{},
            0,
            &state.status_layers,
            &state.pane_layer_proxy,
            state.outer_ext_caps,
        );
        state.force_full_render = false;
        return;
    }

    const use_glass_floats = state.outer_ext_caps.has_44200 and state.config.tabs.status.layer != .off;
    const status_on_layer = !state.config.tabs.status.enabled or
        (use_glass_floats and (state.config.tabs.status.floating or state.config.tabs.status.layer == .on or state.status_layers.hasActiveStatusSlot()));
    const active_tab_idx = state.activeTabIndex();
    state.status_layers.noteActiveTab(active_tab_idx);
    const cur_tab_check = &state.view.tab_views.items[active_tab_idx];

    var z0_cacheable = use_glass_floats and status_on_layer and
        !state.copy_mode.active and !state.search_mode.active and
        !state.overlays.hasContent() and !state.overlays.shouldDim() and
        !state.overlay_engine.hasLayers() and state.drawings.count() == 0 and
        state.popups.getActivePopup() == null and cur_tab_check.popups.getActivePopup() == null and
        !state.notifications.hasActive() and !cur_tab_check.notifications.hasActive();

    var z0_h = std.hash.Wyhash.init(0x20cafe);
    z0_h.update(std.mem.asBytes(&state.term_width));
    z0_h.update(std.mem.asBytes(&state.term_height));
    z0_h.update(std.mem.asBytes(&active_tab_idx));
    z0_h.update(std.mem.asBytes(&state.host_colors.generation));
    const sc = state.currentLayout().splitCount();
    z0_h.update(std.mem.asBytes(&sc));
    if (state.zoomed_pane_uuid) |zu| {
        z0_h.update(&zu);
    }
    if (z0_cacheable) {
        var sig_it = state.currentLayout().splitIterator();
        while (sig_it.next()) |pane_ptr| {
            const p = pane_ptr.*;
            if (state.zoomed_pane_uuid) |zu| {
                if (!std.mem.eql(u8, &p.uuid, &zu)) continue;
            }
            if (p.popups.getActivePopup() != null or
                p.hasActiveNotification() or
                (p.pokemon_initialized and p.pokemon_state.show_sprite) or
                state.mouse_selection.rangeForPane(active_tab_idx, p) != null)
            {
                z0_cacheable = false;
                break;
            }
            z0_h.update(&p.uuid);
            z0_h.update(std.mem.asBytes(&p.x));
            z0_h.update(std.mem.asBytes(&p.y));
            z0_h.update(std.mem.asBytes(&p.width));
            z0_h.update(std.mem.asBytes(&p.height));
            z0_h.update(std.mem.asBytes(&p.vt_gen));
            const kgen = p.vt.kittyStorageGen();
            z0_h.update(std.mem.asBytes(&kgen));
            z0_h.update(std.mem.asBytes(&p.vt.blocks.fold_gen));
            z0_h.update(std.mem.asBytes(&p.vt.visual_scroll_offset));
            z0_h.update(std.mem.asBytes(&p.vt.blocks.hover_block_seq));
            z0_h.update(std.mem.asBytes(&p.vt.blocks.hover_seq));
            const hbtn_b: u8 = @intFromEnum(p.vt.blocks.hover_btn);
            const cact_b: u8 = if (core.compat.milliTimestamp() < p.vt.blocks.copied_until_ms) @intFromEnum(p.vt.blocks.copied_btn) else 0;
            z0_h.update(&[_]u8{ hbtn_b, cact_b });
            const scr_b: u8 = (@as(u8, if (p.isScrolled()) 1 else 0)) | (@as(u8, if (paneHasScrollbackAbove(p)) 2 else 0));
            z0_h.update(&[_]u8{scr_b});
        }
    }
    const z0_sig = z0_h.final();
    const z0_unchanged = z0_cacheable and state.last_z0_valid and !state.force_full_render and z0_sig == state.last_z0_sig;

    var float_rect_buf: [MAX_TRACKED_FLOATS]vt_bridge.Rect = undefined;
    const float_rects = collectFloatRects(state, &float_rect_buf);
    const split_occluders = if (use_glass_floats) float_rects[0..0] else float_rects;

    if (!z0_unchanged) {
        state.host_colors.beginFrame();
        renderer.vx.screen.clear();
    }

    // Draw splits into the cell buffer (skipped when Layer 0 splits are unchanged under glass floats).
    var pane_it = state.currentLayout().splitIterator();
    while (pane_it.next()) |pane| {
        // When a pane is zoomed, render only it (at full tab bounds) and skip
        // the rest of the tiled layout.
        if (state.zoomed_pane_uuid) |zu| {
            if (!std.mem.eql(u8, &pane.*.uuid, &zu)) continue;
        }
        if (z0_unchanged) {
            if (use_glass_floats) {
                state.status_layers.keepPaneBlockSlotsAlive(pane.*.uuid);
            }
            syncPaneLayers(state, pane.*, split_occluders, true, "", null, null);
            continue;
        }
        const render_state = pane.*.getRenderState() catch |err| {
            core.logging.logError("terminal", "failed to get split pane render state", err);
            continue;
        };
        const split_left_m: u16 = if (pane.*.x == state.layout_x) @min(pane.*.x, 2) else 0;
        const split_right_m: u16 = if (pane.*.x + pane.*.width == state.layout_x + state.layout_width)
            @min(state.term_width -| (pane.*.x + pane.*.width), 2)
        else
            0;
        drawPaneRenderState(renderer, &state.host_colors, pane.*, render_state, pane.*.x, pane.*.y, pane.*.width, pane.*.height, stdout, split_occluders, split_left_m, split_right_m, use_glass_floats, &state.config.blocks);
        if (use_glass_floats) {
            const card_pad_x: u8 = if (pane.*.width == state.layout_width) 16 else 4;
            @import("block_render.zig").stagePaneBlockLayers(&state.status_layers, state.allocator, pane.*, &state.config.blocks, "", -12, 16, card_pad_x, paneHasScrollbackAbove(pane.*));
        }

        if (!pane.*.vt.inAltScreen() and (pane.*.vt.blocks.hasAnyFolded() or pane.*.vt.visual_scroll_offset > 0)) {
            if (state.mouse_selection.bufRangeForPane(state.activeTabIndex(), pane.*)) |br| {
                if (pane.*.getDisplayView(core.compat.milliTimestamp(), state.config.blocks.gap)) |dv| {
                    mouse_selection.applyOverlayDisplayView(renderer, pane.*, dv, br, state.config.selection_color);
                } else |_| {}
            }
        } else if (state.mouse_selection.rangeForPane(state.activeTabIndex(), pane.*)) |range| {
            mouse_selection.applyOverlayTrimmed(renderer, render_state, pane.*.x, pane.*.y, pane.*.width, pane.*.height, range, state.config.selection_color);
        }

        const is_scrolled = pane.*.isScrolled();

        // Draw scroll indicator if pane is scrolled.
        if (is_scrolled) {
            borders.drawScrollIndicator(renderer, pane.*.x, pane.*.y, pane.*.width);
        }

        // Draw pane-local notification (PANE realm - bottom of pane).
        if (pane.*.hasActiveNotification()) {
            if (state.outer_ext_caps.has_44200 and state.config.tabs.status.layer != .off) {
                var nbuf: [28]u8 = undefined;
                const nname = std.fmt.bufPrint(&nbuf, "hexe.pnotif.{s}", .{pane.*.uuid[0..6]}) catch "hexe.pnotif";
                notification.renderInBoundsGlass(&pane.*.notifications, pane.*.x, pane.*.y, pane.*.width, pane.*.height, false, &state.status_layers, nname);
            } else {
                notification.renderInBounds(&pane.*.notifications, renderer, pane.*.x, pane.*.y, pane.*.width, pane.*.height, false);
            }
        }

        // Draw sprite overlay if enabled
        if (pane.*.pokemon_initialized and pane.*.pokemon_state.show_sprite) {
            drawPaneSprite(state, renderer, pane.*, stdout);
        }

        decor.draw(state, renderer, pane.*, stdout);
        syncPaneLayers(state, pane.*, split_occluders, true, "", null, null);
        // Last, so the meter is never painted over by chrome: it is the one
        // thing on screen that says a microphone is open.
        @import("capture.zig").draw(state, renderer, pane.*);
    }

    // Draw split borders when there are multiple splits (never while zoomed —
    // only the zoomed pane is visible).
    if (!z0_unchanged and state.zoomed_pane_uuid == null and state.currentLayout().splitCount() > 1) {
        borders.drawSplitBorders(renderer, state.currentLayout(), &state.config.splits, state.layout_x + state.layout_width, state.layout_y + state.layout_height);
    }

    // Copy-mode cursor: reverse-video the cell under the keyboard cursor.
    if (state.copy_mode.active) {
        if (state.currentLayout().getFocusedPane()) |fp| {
            const max_x: u16 = if (fp.width > 0) fp.width - 1 else 0;
            const max_y: u16 = if (fp.height > 0) fp.height - 1 else 0;
            const cx = fp.x + @min(state.copy_mode.x, max_x);
            const cy = fp.y + @min(state.copy_mode.y, max_y);
            if (renderer.getVaxisCell(cx, cy)) |cell| {
                var c = cell;
                c.style.reverse = true;
                renderer.setVaxisCell(cx, cy, c);
            }
        }
    }

    // Scrollback search (PLAN 3.3): reverse-video the current match in the
    // focused pane (drawn above), then a vim-style `/query [i/N]` bar on the
    // bottom row.
    if (state.search_mode.active) {
        if (state.currentLayout().getFocusedPane()) |fp| {
            // All on-screen matches get a yellow tint; the current one is drawn
            // last with reverse-video so it stands out.
            for (state.search_mode.visible.items) |m| {
                highlightSearchMatch(renderer, fp, m, false);
            }
            if (state.search_mode.currentMatchViewport(fp)) |m| {
                highlightSearchMatch(renderer, fp, m, true);
            }
        }
        renderSearchPrompt(state, renderer);
    }

    // Draw visible floats (on top of splits).
    // Draw inactive floats first, then active one last so it's on top.
    var drawn_floats: usize = 0;
    var float_stack_idx: i32 = 0;
    for (state.view.float_views.items, 0..) |pane, i| {
        if (!state.paneVisibleOnTab(pane, state.activeTabIndex())) continue;
        if (!state.isCurrentFamilyMember(pane)) continue;
        if (state.activeFloatingIndex() == i) continue; // Skip active, draw it last.
        // Skip tab-bound floats on wrong tab.
        if (state.paneParentTab(pane)) |parent| {
            if (parent != state.activeTabIndex()) continue;
        }

        const fm_inact_now = core.compat.milliTimestamp();
        const fm_inact_shadow: u16 = if (state.paneFloatHasShadow(pane)) 1 else 0;
        const fm_inact_rect: overlay_engine_mod.FloatMatrixRect = .{
            .x = state.paneBorderX(pane),
            .y = state.paneBorderY(pane),
            .w = state.paneBorderW(pane) +| fm_inact_shadow,
            .h = state.paneBorderH(pane) +| fm_inact_shadow,
        };
        const float_glass = state.outer_ext_caps.has_44200 and state.config.tabs.status.layer != .off;
        const fm_inact_showing = !float_glass and state.overlay_engine.float_matrix.isShowingUuid(pane.uuid, fm_inact_now);
        if (fm_inact_showing) {
            state.overlay_engine.float_matrix.captureBackground(renderer, fm_inact_rect);
        }

        const header = composeFloatBorderHeader(state, pane);
        var float_label_buf: [128]u8 = undefined;
        const float_label = sanitizeLabelUtf8(header.title, &float_label_buf);
        drawn_floats += 1;
        const above = if (drawn_floats <= float_rects.len) float_rects[drawn_floats..] else float_rects[0..0];
        if (float_glass) {
            const float_z: ?i32 = if (state.outer_ext_caps.has_stack_ctx) @min(@as(i32, 37), 20 + float_stack_idx) else null;
            float_stack_idx += 1;
            stageGlassFloatOverlay(state, renderer, pane, stdout, float_label, header.family, false, float_z);
            if (pane.hasActiveNotification()) {
                var nbuf: [28]u8 = undefined;
                const nname = std.fmt.bufPrint(&nbuf, "hexe.pnotif.{s}", .{pane.uuid[0..6]}) catch "hexe.pnotif";
                notification.renderInBoundsGlass(&pane.notifications, pane.x, pane.y, pane.width, pane.height, false, &state.status_layers, nname);
            }
            if (state.outer_ext_caps.has_stack_ctx) {
                var fcbuf: [32]u8 = undefined;
                const fcname = std.fmt.bufPrint(&fcbuf, "hexe.fcells.{s}", .{pane.uuid[0..6]}) catch "hexe.fcells";
                syncPaneLayers(state, pane, &.{}, false, fcname, null, null);
            } else {
                syncPaneLayers(state, pane, &.{}, false, "", 21, 23);
            }
        } else {
            const render_state = pane.getRenderState() catch |err| {
                core.logging.logError("terminal", "failed to get floating pane render state", err);
                continue;
            };
            borders.drawFloatingBorder(renderer, state.paneBorderX(pane), state.paneBorderY(pane), state.paneBorderW(pane), state.paneBorderH(pane), false, float_label, header.family, state.paneBorderColor(pane), state.paneFloatStyle(pane), pane, state);
            if (state.float_rename_uuid) |uuid| {
                if (std.mem.eql(u8, &uuid, &pane.uuid)) {
                    float_title.drawTitleEditor(state, renderer, pane, state.float_rename_buf.items);
                }
            }

            const fl_left_m: u16 = @min(pane.x -| (state.paneBorderX(pane) + 1), 2);
            const fl_right_m: u16 = @min((state.paneBorderX(pane) + state.paneBorderW(pane) -| 1) -| (pane.x + pane.width), 2);
            drawPaneRenderState(renderer, &state.host_colors, pane, render_state, pane.x, pane.y, pane.width, pane.height, stdout, above, fl_left_m, fl_right_m, false, &state.config.blocks);

            if (!pane.vt.inAltScreen() and (pane.vt.blocks.hasAnyFolded() or pane.vt.visual_scroll_offset > 0)) {
                if (state.mouse_selection.bufRangeForPane(state.activeTabIndex(), pane)) |br| {
                    if (pane.getDisplayView(core.compat.milliTimestamp(), state.config.blocks.gap)) |dv| {
                        mouse_selection.applyOverlayDisplayView(renderer, pane, dv, br, state.config.selection_color);
                    } else |_| {}
                }
            } else if (state.mouse_selection.rangeForPane(state.activeTabIndex(), pane)) |range| {
                mouse_selection.applyOverlayTrimmed(renderer, render_state, pane.x, pane.y, pane.width, pane.height, range, state.config.selection_color);
            }

            if (pane.isScrolled()) {
                borders.drawScrollIndicator(renderer, pane.x, pane.y, pane.width);
            }

            if (pane.hasActiveNotification()) {
                notification.renderInBounds(&pane.notifications, renderer, pane.x, pane.y, pane.width, pane.height, false);
            }

            if (pane.pokemon_initialized and pane.pokemon_state.show_sprite) {
                drawPaneSprite(state, renderer, pane, stdout);
            }

            decor.draw(state, renderer, pane, stdout);
            syncPaneLayers(state, pane, above, false, "", null, null);

            state.overlay_engine.float_matrix.captureFloat(renderer, pane.uuid, fm_inact_rect);
            if (fm_inact_showing) {
                state.overlay_engine.float_matrix.applyShow(renderer, &state.host_colors, fm_inact_now);
            }
        }
    }

    // Draw active float last so it's on top.
    if (state.activeFloatingIndex()) |idx| {
        const pane = state.view.float_views.items[idx];
        // Check tab ownership for tab-bound floats.
        const can_render = if (state.paneParentTab(pane)) |parent|
            parent == state.activeTabIndex()
        else
            true;
        if (state.paneVisibleOnTab(pane, state.activeTabIndex()) and can_render and
            state.isCurrentFamilyMember(pane))
        {
            const fm_now = core.compat.milliTimestamp();
            const fm_shadow: u16 = if (state.paneFloatHasShadow(pane)) 1 else 0;
            const fm_rect: overlay_engine_mod.FloatMatrixRect = .{
                .x = state.paneBorderX(pane),
                .y = state.paneBorderY(pane),
                .w = state.paneBorderW(pane) +| fm_shadow,
                .h = state.paneBorderH(pane) +| fm_shadow,
            };
            const active_float_glass = use_glass_floats;
            const fm_showing = !active_float_glass and state.overlay_engine.float_matrix.isShowingUuid(pane.uuid, fm_now);
            if (fm_showing) {
                state.overlay_engine.float_matrix.captureBackground(renderer, fm_rect);
            }

            const active_header = composeFloatBorderHeader(state, pane);
            var active_float_label_buf: [128]u8 = undefined;
            const active_float_label = sanitizeLabelUtf8(active_header.title, &active_float_label_buf);

            if (active_float_glass) {
                const active_float_z: ?i32 = if (state.outer_ext_caps.has_stack_ctx) @min(@as(i32, 37), 20 + float_stack_idx) else null;
                stageGlassFloatOverlay(state, renderer, pane, stdout, active_float_label, active_header.family, true, active_float_z);
                if (pane.hasActiveNotification()) {
                    var nbuf: [28]u8 = undefined;
                    const nname = std.fmt.bufPrint(&nbuf, "hexe.pnotif.{s}", .{pane.uuid[0..6]}) catch "hexe.pnotif";
                    notification.renderInBoundsGlass(&pane.notifications, pane.x, pane.y, pane.width, pane.height, false, &state.status_layers, nname);
                }
                if (state.outer_ext_caps.has_stack_ctx) {
                    var fcbuf: [32]u8 = undefined;
                    const fcname = std.fmt.bufPrint(&fcbuf, "hexe.fcells.{s}", .{pane.uuid[0..6]}) catch "hexe.fcells";
                    syncPaneLayers(state, pane, &.{}, false, fcname, null, null);
                } else {
                    syncPaneLayers(state, pane, &.{}, false, "", 29, 31);
                }
            } else {
                borders.drawFloatingBorder(renderer, state.paneBorderX(pane), state.paneBorderY(pane), state.paneBorderW(pane), state.paneBorderH(pane), true, active_float_label, active_header.family, state.paneBorderColor(pane), state.paneFloatStyle(pane), pane, state);
                if (state.float_rename_uuid) |uuid| {
                    if (std.mem.eql(u8, &uuid, &pane.uuid)) {
                        float_title.drawTitleEditor(state, renderer, pane, state.float_rename_buf.items);
                    }
                }

                if (pane.getRenderState()) |render_state| {
                    const afl_left_m: u16 = @min(pane.x -| (state.paneBorderX(pane) + 1), 2);
                    const afl_right_m: u16 = @min((state.paneBorderX(pane) + state.paneBorderW(pane) -| 1) -| (pane.x + pane.width), 2);
                    drawPaneRenderState(renderer, &state.host_colors, pane, render_state, pane.x, pane.y, pane.width, pane.height, stdout, &.{}, afl_left_m, afl_right_m, false, &state.config.blocks);

                    if (!pane.vt.inAltScreen() and (pane.vt.blocks.hasAnyFolded() or pane.vt.visual_scroll_offset > 0)) {
                        if (state.mouse_selection.bufRangeForPane(state.activeTabIndex(), pane)) |br| {
                            if (pane.getDisplayView(core.compat.milliTimestamp(), state.config.blocks.gap)) |dv| {
                                mouse_selection.applyOverlayDisplayView(renderer, pane, dv, br, state.config.selection_color);
                            } else |_| {}
                        }
                    } else if (state.mouse_selection.rangeForPane(state.activeTabIndex(), pane)) |range| {
                        mouse_selection.applyOverlayTrimmed(renderer, render_state, pane.x, pane.y, pane.width, pane.height, range, state.config.selection_color);
                    }
                } else |_| {}

                if (pane.isScrolled()) {
                    borders.drawScrollIndicator(renderer, pane.x, pane.y, pane.width);
                }

                if (pane.hasActiveNotification()) {
                    notification.renderInBounds(&pane.notifications, renderer, pane.x, pane.y, pane.width, pane.height, false);
                }

                if (pane.pokemon_initialized and pane.pokemon_state.show_sprite) {
                    drawPaneSprite(state, renderer, pane, stdout);
                }

                decor.draw(state, renderer, pane, stdout);
                syncPaneLayers(state, pane, &.{}, false, "", null, null);

                state.overlay_engine.float_matrix.captureFloat(renderer, pane.uuid, fm_rect);
                if (fm_showing) {
                    state.overlay_engine.float_matrix.applyShow(renderer, &state.host_colors, fm_now);
                }
            }
        }
    }

    const fm_hide_now = core.compat.milliTimestamp();
    if (!use_glass_floats and state.overlay_engine.float_matrix.isHiding(fm_hide_now)) {
        state.overlay_engine.float_matrix.applyHide(renderer, &state.host_colors, fm_hide_now);
    }

    // Draw status bar if enabled.
    if (state.config.tabs.status.enabled) {
        statusbar.draw(renderer, state, state.allocator, &state.config, state.term_width, state.term_height, state.view.tab_views, state.activeTabIndex(), state.runtime.sessionName());
    }

    // Draw overlays (pane labels, resize info)
    if (state.overlays.hasContent() or state.overlays.shouldDim()) {
        // Get focused pane bounds to exclude from dimming
        // For floats: use border dimensions + shadow (1 cell right/bottom) if shadow enabled
        const focused_bounds: ?overlay_render.Bounds = blk: {
            if (state.activeFloatingIndex()) |idx| {
                if (idx < state.view.float_views.items.len) {
                    const fp = state.view.float_views.items[idx];
                    if (float_util.isFloatRenderableOnTab(state, fp, state.activeTabIndex())) {
                        const has_shadow = state.paneFloatHasShadow(fp);
                        const shadow_offset: u16 = if (has_shadow) 1 else 0;
                        break :blk .{
                            .x = state.paneBorderX(fp),
                            .y = state.paneBorderY(fp),
                            .w = state.paneBorderW(fp) + shadow_offset,
                            .h = state.paneBorderH(fp) + shadow_offset,
                        };
                    }
                }
            }
            if (state.currentLayout().getFocusedPane()) |p| {
                break :blk .{ .x = p.x, .y = p.y, .w = p.width, .h = p.height };
            }
            break :blk null;
        };

        overlay_render.renderOverlays(renderer, &state.overlays, state.term_width, state.term_height, state.status_height, focused_bounds);
    }

    // Draw TAB realm notifications (center of screen, below MUX).
    const current_tab = &state.view.tab_views.items[state.activeTabIndex()];
    const use_glass_ui = state.outer_ext_caps.has_44200 and state.config.tabs.status.layer != .off;
    var popup_slot: usize = 0;
    var notif_slot: usize = 0;

    // Draw PANE-level blocking popups (for visible panes with active popups).
    // Check visible splits in current tab.
    var split_iter = current_tab.layout.splits.valueIterator();
    while (split_iter.next()) |pane| {
        if (state.zoomed_pane_uuid) |zu| {
            if (!std.mem.eql(u8, &pane.*.uuid, &zu)) continue;
        }
        if (pane.*.popups.getActivePopup()) |popup| {
            if (use_glass_ui and popup_slot < 4) {
                var nbuf: [24]u8 = undefined;
                const pname = std.fmt.bufPrint(&nbuf, "hexe.pop.{d}", .{popup_slot}) catch "hexe.pop";
                popup_render.drawInBoundsGlass(renderer, popup, &state.pop_config.pane, pane.*.x, pane.*.y, pane.*.width, pane.*.height, &state.status_layers, pname);
                popup_slot += 1;
            } else {
                popup_render.drawInBounds(renderer, popup, &state.pop_config.pane, pane.*.x, pane.*.y, pane.*.width, pane.*.height);
            }
        }
    }
    // Check renderable floats on this tab.
    const active_tab_for_pop = state.activeTabIndex();
    for (state.view.float_views.items) |fpane| {
        if (!float_util.isFloatRenderableOnTab(state, fpane, active_tab_for_pop)) continue;
        if (fpane.popups.getActivePopup()) |popup| {
            if (use_glass_ui and popup_slot < 4) {
                var nbuf: [24]u8 = undefined;
                const pname = std.fmt.bufPrint(&nbuf, "hexe.pop.{d}", .{popup_slot}) catch "hexe.pop";
                popup_render.drawInBoundsGlass(renderer, popup, &state.pop_config.pane, fpane.x, fpane.y, fpane.width, fpane.height, &state.status_layers, pname);
                popup_slot += 1;
            } else {
                popup_render.drawInBounds(renderer, popup, &state.pop_config.pane, fpane.x, fpane.y, fpane.width, fpane.height);
            }
        }
    }
    if (current_tab.notifications.hasActive()) {
        if (use_glass_ui and notif_slot < 3) {
            var nbuf: [24]u8 = undefined;
            const nname = std.fmt.bufPrint(&nbuf, "hexe.notif.{d}", .{notif_slot}) catch "hexe.notif";
            notification.renderInBoundsGlass(&current_tab.notifications, state.layout_x, state.layout_y, state.layout_width, state.layout_height, true, &state.status_layers, nname);
            notif_slot += 1;
        } else {
            notification.renderInBounds(&current_tab.notifications, renderer, state.layout_x, state.layout_y, state.layout_width, state.layout_height, true);
        }
    }

    // Draw TAB-level blocking popup (below MUX popup).
    if (current_tab.popups.getActivePopup()) |popup| {
        if (use_glass_ui and popup_slot < 4) {
            var nbuf: [24]u8 = undefined;
            const pname = std.fmt.bufPrint(&nbuf, "hexe.pop.{d}", .{popup_slot}) catch "hexe.pop";
            popup_render.drawInBoundsGlass(renderer, popup, &state.pop_config.carrier, 0, 0, state.term_width, state.term_height, &state.status_layers, pname);
            popup_slot += 1;
        } else {
            popup_render.draw(renderer, popup, &state.pop_config.carrier, state.term_width, state.term_height);
        }
    }

    // Draw MUX realm notifications overlay (top of screen).
    if (state.notifications.hasActive()) {
        if (use_glass_ui and notif_slot < 3) {
            var nbuf: [24]u8 = undefined;
            const nname = std.fmt.bufPrint(&nbuf, "hexe.notif.{d}", .{notif_slot}) catch "hexe.notif";
            notification.renderInBoundsGlass(&state.notifications, 0, 0, state.term_width, state.term_height, true, &state.status_layers, nname);
            notif_slot += 1;
        } else {
            notification.renderFull(&state.notifications, renderer, state.term_width, state.term_height);
        }
    }

    // Sparse transparent overlays (e.g. pixy spark) over panes, below modals.
    overlay_engine_mod.composite(state, renderer);

    // Above the panes and the bar, below a blocking popup: a drawing is
    // something a caller put on the screen, and a modal is something the user
    // has to answer.
    drawDrawings(state, renderer, stdout);

    // Draw MUX-level blocking popup overlay (on top of everything).
    if (state.popups.getActivePopup()) |popup| {
        if (use_glass_ui and popup_slot < 4) {
            var nbuf: [24]u8 = undefined;
            const pname = std.fmt.bufPrint(&nbuf, "hexe.pop.{d}", .{popup_slot}) catch "hexe.pop";
            popup_render.drawInBoundsGlass(renderer, popup, &state.pop_config.carrier, 0, 0, state.term_width, state.term_height, &state.status_layers, pname);
            popup_slot += 1;
        } else {
            popup_render.draw(renderer, popup, &state.pop_config.carrier, state.term_width, state.term_height);
        }
    }

    // Gather cursor info.
    var cursor = CursorInfo{};
    var cursor_palette: ?core.palette.RGB = null;

    var cursor_in_glass_float = false;
    const cursor_pane: ?*Pane = blk: {
        if (state.activeFloatingIndex()) |idx| {
            if (idx < state.view.float_views.items.len) {
                const fp = state.view.float_views.items[idx];
                if (float_util.isFloatRenderableOnTab(state, fp, state.activeTabIndex())) {
                    if (use_glass_floats) cursor_in_glass_float = true;
                    break :blk fp;
                }
            }
        }
        break :blk state.currentLayout().getFocusedPane();
    };
    if (cursor_pane) |pane| {
        const pos = pane.getCursorPos();
        cursor.x = stretchedCursorX(pane, pos.x, pos.y);
        cursor.y = pos.y;
        cursor.style = pane.getCursorStyle();
        cursor.visible = !cursor_in_glass_float and pane.isCursorVisible() and !state.overlay_engine.float_matrix.isActive(fm_hide_now);
        cursor_palette = pane.vt.ns_table.cursorFor(pane.vt.cursorNamespace()) orelse blk: {
            const osc12 = pane.vt.terminal.colors.cursor.get() orelse break :blk null;
            break :blk .{ .r = osc12.r, .g = osc12.g, .b = osc12.b };
        };
        syncOuterCwd(state, stdout, pane);
    }
    applyCursorColor(state, cursor_palette);
    var sec_buf: [64]render_vx.SecondaryCursor = undefined;
    const sec_cursors = collectSecondaryCursors(state, renderer, cursor_pane, &sec_buf);
    loop_mouse.syncHoveredMouseShape(state);

    // One-shot cursor sync after a transient CLI float closes: keep the focused
    // pane's live VT cursor position and style authoritative and force vaxis to
    // re-emit DECSCUSR to the outer terminal.
    var force_cursor_sync = false;
    if (state.cursor_restore_snapshot) |saved| {
        if (state.findPaneByUuid(saved.source_uuid)) |pane| {
            const focused_uuid = state.getCurrentFocusedUuid();
            if (focused_uuid) |focused| {
                if (std.mem.eql(u8, &focused, &saved.source_uuid)) {
                    if (!cursor_in_glass_float and !cursor.visible and saved.visible) {
                        cursor.visible = true;
                    }
                    renderer.vx.screen_last.cursor_shape = .default;
                    force_cursor_sync = true;
                    state.cursor_restore_snapshot = null;
                    state.cursor_needs_restore = false;
                }
            }
            _ = pane;
        } else {
            state.cursor_restore_snapshot = null;
            state.cursor_needs_restore = true;
        }
    } else if (state.cursor_needs_restore) {
        if (!cursor_in_glass_float) cursor.visible = true;
        renderer.vx.screen_last.cursor_shape = .default;
        force_cursor_sync = true;
        state.cursor_needs_restore = false;
    }

    var cur_h = std.hash.Wyhash.init(0xc012);
    const cur_vis_b: u8 = if (cursor.visible) 1 else 0;
    cur_h.update(&[_]u8{ cur_vis_b, cursor.style });
    if (cursor.visible) {
        cur_h.update(std.mem.asBytes(&cursor.x));
        cur_h.update(std.mem.asBytes(&cursor.y));
    }
    const cursor_sig = cur_h.final();
    const skip_vx_render = z0_unchanged and !force_cursor_sync and cursor_sig == state.last_z0_cursor_sig;

    // End frame: render current vaxis screen + differential OSC 44200 layers.
    try render_vx.renderFrameWithLayersEx(
        &renderer.vx,
        stdout,
        cursor,
        state.force_full_render,
        skip_vx_render,
        sec_cursors,
        state.config.splits.color.passive,
        &state.status_layers,
        &state.pane_layer_proxy,
        state.outer_ext_caps,
    );
    state.last_z0_sig = z0_sig;
    state.last_z0_cursor_sig = cursor_sig;
    state.last_z0_valid = z0_cacheable;
    state.force_full_render = false;

    // The frame arena backs grapheme slices stored INSIDE vx.screen cells,
    // and cells persist across frames until rewritten. Resetting the arena
    // every frame left every not-redrawn cell pointing at reused memory; the
    // next diff/gwidth pass then ran the grapheme iterator over garbage —
    // the intermittent segfault in utf8.Iterator after reattach. Reset ONLY
    // together with a full screen clear, so no cell can outlive its bytes;
    // the threshold keeps memory bounded by forcing a periodic repaint.
    const frame_arena_compact_bytes: usize = 8 * 1024 * 1024;
    if (renderer.frame_arena.queryCapacity() > frame_arena_compact_bytes) {
        renderer.invalidate();
        _ = renderer.frame_arena.reset(.{ .retain_with_limit = 512 * 1024 });
        state.last_z0_valid = false;
        state.force_full_render = true;
        state.needs_render = true;
    }
}

fn mapLayerCursorShape(style: u8) u8 {
    return switch (style) {
        1, 2 => 1,
        3, 4 => 2,
        5, 6 => 3,
        else => 0,
    };
}

fn stageGlassFloatOverlay(
    state: *State,
    renderer: *Renderer,
    pane: *Pane,
    stdout: std.Io.File,
    label: []const u8,
    family: borders.FloatFamilyChips,
    focused: bool,
    float_z: ?i32,
) void {
    stageGlassFloatChrome(state, pane, label, family, focused, float_z);
    {
        var fpbuf: [32]u8 = undefined;
        const fpname = std.fmt.bufPrint(&fpbuf, "hexe.float.{s}", .{pane.uuid[0..6]}) catch "hexe.float";
        const card_z: i32 = if (state.outer_ext_caps.has_stack_ctx) 1 else if (focused) 29 else 21;
        const sticky_z: i32 = if (state.outer_ext_caps.has_stack_ctx) 3 else if (focused) 31 else 23;
        @import("block_render.zig").stagePaneBlockLayers(
            &state.status_layers,
            state.allocator,
            pane,
            &state.config.blocks,
            fpname,
            card_z,
            sticky_z,
            8,
            paneHasScrollbackAbove(pane),
        );
    }

    const sel_opt: ?vt_bridge.LayerSelection = if (state.mouse_selection.rangeForPane(state.activeTabIndex(), pane)) |r| .{
        .ax = r.a.x,
        .ay = r.a.y,
        .bx = r.b.x,
        .by = r.b.y,
        .rectangle = r.rectangle,
        .bg_index = state.config.selection_color,
    } else null;

    const prep = state.status_layers.prepareFloatCells(
        pane.uuid,
        pane.x,
        pane.y,
        pane.width,
        pane.height,
    ) orelse return;

    const is_scrolled = pane.isScrolled();
    const has_above_fb = !pane.vt.inAltScreen() and paneHasScrollbackAbove(pane);
    const has_sel = sel_opt != null;
    const hc_gen = state.host_colors.generation;
    const kitty_gen = pane.vt.kittyStorageGen();
    const kitty_caps = renderer.vx.caps.kitty_graphics;
    const need_encode = prep.full_repaint or
        prep.slot.last_vt_gen != pane.vt_gen or
        prep.slot.last_hc_gen != hc_gen or
        prep.slot.last_kitty_gen != kitty_gen or
        prep.slot.last_kitty_caps != kitty_caps or
        has_sel or prep.slot.had_selection or
        is_scrolled != prep.slot.was_scrolled or
        has_above_fb != prep.slot.was_overflow_top;

    var diff_res: vt_bridge.FloatDiffResult = .{ .has_kitty = prep.slot.pending_kitty };
    if (need_encode) {
        pane.vt.applyCellPixels();
        vt_bridge.syncKittyImages(&pane.vt, &renderer.vx, stdout, renderer.frame_arena.allocator());
        pane.vt.blocks.respect_fold_hint = state.config.blocks.fold.respect_hint;
        pane.vt.blocks.auto_fold_lines = state.config.blocks.fold.auto_fold_lines;
        pane.vt.blocks.gap = state.config.blocks.gap;
        if (pane.getRenderState()) |render_state| {
            diff_res = vt_bridge.encodeRenderStateDiffToLayerAnsi(
                &state.status_layers.float_ansi_scratch,
                &state.status_layers.float_row_scratch,
                state.allocator,
                renderer.frame_arena.allocator(),
                &prep.slot.row_hashes,
                &prep.slot.last_kitty_hash,
                kitty_caps,
                prep.full_repaint,
                render_state,
                pane.width,
                pane.height,
                &pane.vt,
                &state.host_colors,
                sel_opt,
                is_scrolled,
                has_above_fb,
                &state.config.blocks,
                pane.knot_sessions.active(),
            );
            prep.slot.last_vt_gen = pane.vt_gen;
            prep.slot.last_hc_gen = hc_gen;
            prep.slot.last_kitty_gen = kitty_gen;
            prep.slot.last_kitty_caps = kitty_caps;
            prep.slot.pending_kitty = diff_res.has_kitty;
            prep.slot.had_selection = has_sel;
            prep.slot.was_scrolled = is_scrolled;
            prep.slot.was_overflow_top = has_above_fb;
        } else |_| {}
    } else {
        state.status_layers.float_ansi_scratch.clearRetainingCapacity();
    }

    const active_tab = state.activeTabIndex();
    const has_modal = state.popups.getActivePopup() != null or
        (active_tab < state.view.tab_views.items.len and state.view.tab_views.items[active_tab].popups.getActivePopup() != null) or
        pane.popups.getActivePopup() != null;

    var cur_vis = false;
    var cur_x: u16 = 0;
    var cur_y: u16 = 0;
    var cur_shape: u8 = 0;
    if (focused and !has_modal and pane.isCursorVisible() and pane.width > 0 and pane.height > 0) {
        const pos = pane.getCursorPos();
        const abs_x = stretchedCursorX(pane, pos.x, pos.y);
        cur_x = @min(abs_x -| pane.x, pane.width - 1);
        cur_y = @min(pos.y -| pane.y, pane.height - 1);
        cur_shape = mapLayerCursorShape(pane.getCursorStyle());
        cur_vis = true;
    }

    state.status_layers.commitFloatCellsEx(
        prep,
        pane.x,
        pane.y,
        pane.width,
        pane.height,
        focused,
        state.status_layers.float_ansi_scratch.items,
        diff_res.changed,
        diff_res.scroll_dy,
        diff_res.full_clear,
        cur_vis,
        cur_x,
        cur_y,
        cur_shape,
    );
}

fn writeJsonStrVal(w: anytype, s: []const u8) void {
    w.writeByte('"') catch return;
    for (s) |ch| {
        switch (ch) {
            '"' => w.writeAll("\\\"") catch return,
            '\\' => w.writeAll("\\\\") catch return,
            '\n' => w.writeAll("\\n") catch return,
            '\r' => w.writeAll("\\r") catch return,
            '\t' => w.writeAll("\\t") catch return,
            else => if (ch >= 0x20) w.writeByte(ch) catch return,
        }
    }
    w.writeByte('"') catch return;
}

fn stageGlassFloatChrome(
    state: *State,
    pane: *const Pane,
    label: []const u8,
    family: borders.FloatFamilyChips,
    focused: bool,
    float_z: ?i32,
) void {
    const title = if (label.len > 0) label else "float";
    const painter_exec = state.config.tabs.status.exec;
    state.status_layers.painter_exec = painter_exec;

    var card_chrome: ?core.regions.LayerChrome = null;
    if (core.regions.active) |registry| {
        var cextra_buf: [256]u8 = undefined;
        var cw = std.Io.Writer.fixed(&cextra_buf);
        cw.writeAll("\"title\":") catch {};
        writeJsonStrVal(&cw, title);
        cw.print(",\"focused\":{s}", .{if (focused) "true" else "false"}) catch {};
        const csnap = registry.snapshot(.{
            .selector = "hexe.float.card",
            .mode = .run,
            .width = pane.width,
            .height = 1,
            .key_suffix = pane.uuid[0..8],
            .exec = painter_exec,
            .layer = true,
        }, .{
            .now_ms = @intCast(core.compat.milliTimestamp()),
            .active = focused,
            .extra_json = cw.buffered(),
        });
        if (csnap.done) card_chrome = csnap.layer_chrome;
    }

    state.status_layers.float_pad_px = state.outer_ext_caps.window_pad;
    state.status_layers.stageFloatCardWithZ(
        pane.uuid,
        pane.x,
        pane.y,
        pane.width,
        pane.height,
        focused,
        float_z,
        card_chrome,
    );

    const style = state.paneFloatStyle(pane);
    const title_pos: ?core.FloatStylePosition = if (style) |s| s.position else .bottomright;
    const has_slots = if (style) |s| s.hasAnySlots() else false;
    if (title_pos == null and !has_slots) return;

    const bw = state.paneBorderW(pane);
    const inner_w = borders.floatTitleInnerWidth(bw);
    if (inner_w == 0) return;

    const float_pad_y: i16 = blk: {
        if (card_chrome) |cc| {
            if (state.outer_ext_caps.has_44600) {
                if (cc.uikit.pad_y) |py| break :blk @intCast(py);
            } else {
                if (cc.pad_y) |py| break :blk @intCast(py);
            }
        }
        if (state.outer_ext_caps.window_pad > 0) break :blk @intCast(state.outer_ext_caps.window_pad);
        break :blk if (state.outer_ext_caps.has_44600) 6 else 10;
    };

    var title_x: u16 = pane.x;
    var title_w: u16 = 0;

    if (title_pos) |pos| {
        const title_y: u16 = if (pos.isTop()) pane.y else pane.y + pane.height;
        const title_y_px: i16 = if (pos.isTop()) -float_pad_y else float_pad_y;

        var title_chrome: ?core.regions.LayerChrome = null;
        var painted_title = false;
        if (core.regions.active) |registry| {
            var textra_buf: [1024]u8 = undefined;
            const tctx = float_slots.buildFloatRequestContext(state, pane, title, family, focused, "", &textra_buf);
            var tkey_buf: [96]u8 = undefined;
            var tkw = std.Io.Writer.fixed(&tkey_buf);
            tkw.print("{s}#f{d}:", .{ pane.uuid[0..8], family.active_index }) catch {};
            for (family.slice(), 0..) |idx, fi| {
                if (fi > 0) tkw.writeByte(',') catch break;
                tkw.print("{d}", .{idx}) catch break;
            }
            const tsnap = registry.snapshot(.{
                .selector = "hexe.float.title",
                .mode = .run,
                .width = inner_w,
                .height = 1,
                .refresh_ms = @intCast(state.config.tabs.status.refresh_ms),
                .stale_ms = @intCast(state.config.tabs.status.stale_ms),
                .key_suffix = tkw.buffered(),
                .exec = painter_exec,
                .layer = true,
            }, tctx);
            if (tsnap.done) {
                title_chrome = tsnap.layer_chrome;
                const rw = statusbar.runsWidth(tsnap.runs);
                if (rw > 0) {
                    const pill_w = @min(rw, inner_w);
                    const pill_x: u16 = switch (pos) {
                        .topleft, .bottomleft => pane.x,
                        .topcenter, .bottomcenter => pane.x + (pane.width -| pill_w) / 2,
                        .topright, .bottomright => pane.x + pane.width -| pill_w,
                    };
                    state.status_layers.stageFloatTitleRuns(
                        pane.uuid,
                        pill_x,
                        title_y,
                        pill_x -| pane.x,
                        title_y -| pane.y,
                        title_y_px,
                        -50,
                        pill_w,
                        focused,
                        tsnap.runs,
                        tsnap.stale,
                        tsnap.pills,
                        tsnap.layer_chrome,
                    );
                    title_x = pill_x;
                    title_w = pill_w;
                    painted_title = true;
                }
            }
        }

        if (!painted_title) {
            var ansi_buf: [512]u8 = undefined;
            var w = std.Io.Writer.fixed(&ansi_buf);
            var pills: [core.regions.MAX_PILLS]core.regions.PillChrome = undefined;
            var pill_count: usize = 0;
            var vis_w: u16 = 0;

            w.writeAll("\x1b[1;1H") catch {};
            if (focused) {
                w.writeAll("\x1b[38;5;1m● \x1b[1;39m") catch {};
            } else {
                w.writeAll("\x1b[38;5;8m○ \x1b[38;5;7m") catch {};
            }
            vis_w += 2;

            var chips_w: u16 = 0;
            if (family.len >= 2) {
                chips_w += 3;
                for (family.slice(), 0..) |chip_idx, ci| {
                    if (ci > 0) chips_w += 1;
                    chips_w += if (chip_idx >= 10) 4 else 3;
                }
            }
            const max_title = inner_w -| (vis_w + chips_w);
            const shown_len = @min(title.len, max_title);
            w.writeAll(title[0..shown_len]) catch {};
            vis_w += @intCast(shown_len);

            if (family.len >= 2) {
                w.writeAll("\x1b[0m \x1b[38;5;8m│\x1b[0m ") catch {};
                vis_w += 3;
                for (family.slice(), 0..) |chip_idx, ci| {
                    if (ci > 0) {
                        w.writeAll(" ") catch {};
                        vis_w += 1;
                    }
                    const cw: u16 = if (chip_idx >= 10) 4 else 3;
                    if (vis_w + cw > inner_w) break;
                    const is_active_chip = chip_idx == family.active_index;
                    if (is_active_chip) {
                        if (pill_count < core.regions.MAX_PILLS) {
                            pills[pill_count] = .{
                                .x = vis_w,
                                .y = 0,
                                .width = cw,
                                .height = 1,
                                .fill = core.regions.FixedStr.fromSlice(if (focused) "p1" else "bg+18"),
                                .a = 92,
                                .r = 5,
                            };
                            pill_count += 1;
                        }
                        w.print("\x1b[1;38;5;{d}m {d} \x1b[0m", .{ @as(u8, if (focused) 0 else 15), chip_idx }) catch {};
                    } else {
                        w.print("\x1b[38;5;7m {d} \x1b[0m", .{chip_idx}) catch {};
                    }
                    vis_w += cw;
                }
            }
            w.writeAll("\x1b[0m") catch {};
            const pill_w = @min(@max(vis_w, 1), inner_w);
            const pill_x: u16 = switch (pos) {
                .topleft, .bottomleft => pane.x,
                .topcenter, .bottomcenter => pane.x + (pane.width -| pill_w) / 2,
                .topright, .bottomright => pane.x + pane.width -| pill_w,
            };
            state.status_layers.stageFloatTitlePillLocal(
                pane.uuid,
                pill_x,
                title_y,
                pill_x -| pane.x,
                title_y -| pane.y,
                title_y_px,
                -50,
                pill_w,
                focused,
                w.buffered(),
                pills[0..pill_count],
                title_chrome,
            );
            title_x = pill_x;
            title_w = pill_w;
        }
    }

    if (style) |st| {
        if (st.hasAnySlots()) {
            const all_pos = [_]core.FloatStylePosition{
                .topleft, .topcenter, .topright, .bottomleft, .bottomcenter, .bottomright,
            };
            for (all_pos) |spos| {
                const slot = &(st.slots[@intFromEnum(spos)] orelse continue);
                const max_slot_w = if (float_slots.computeSlotPlacement(pane.x, pane.width, spos, inner_w, title_pos, title_x, title_w)) |pl|
                    pl.w
                else
                    continue;
                var text_buf: [256]u8 = undefined;
                const resolved = float_slots.resolveSlot(state, pane, spos, slot, title, family, focused, max_slot_w, "", true, &text_buf) orelse continue;
                const slot_y: u16 = if (spos.isTop()) pane.y else pane.y + pane.height;
                const slot_y_px: i16 = if (spos.isTop()) -float_pad_y else float_pad_y;

                switch (resolved) {
                    .runs => |r| {
                        const rw = statusbar.runsWidth(r.runs);
                        const pl = float_slots.computeSlotPlacement(pane.x, pane.width, spos, rw, title_pos, title_x, title_w) orelse continue;
                        state.status_layers.stageFloatSlotRuns(
                            pane.uuid,
                            spos.shortName(),
                            pl.x,
                            slot_y,
                            pl.x -| pane.x,
                            slot_y -| pane.y,
                            slot_y_px,
                            -50,
                            pl.w,
                            focused,
                            r.runs,
                            r.stale,
                            r.pills,
                            r.layer_chrome,
                        );
                    },
                    .text => |t| {
                        var padded_buf: [260]u8 = undefined;
                        const label_txt = std.fmt.bufPrint(&padded_buf, " {s} ", .{t.text}) catch t.text;
                        const tw = statusbar.measureText(label_txt);
                        const pl = float_slots.computeSlotPlacement(pane.x, pane.width, spos, tw, title_pos, title_x, title_w) orelse continue;
                        var eff_st = t.style;
                        if (eff_st.fg == .none) eff_st.fg = .{ .palette = if (focused) 15 else 7 };
                        state.status_layers.stageFloatSlotText(
                            pane.uuid,
                            spos.shortName(),
                            pl.x,
                            slot_y,
                            pl.x -| pane.x,
                            slot_y -| pane.y,
                            slot_y_px,
                            -50,
                            pl.w,
                            focused,
                            label_txt,
                            eff_st,
                        );
                    },
                }
            }
        }
    }
}

fn paneHasScrollbackAbove(pane: *const Pane) bool {
    const screen = pane.vt.terminal.screens.active;
    const total: i64 = @intCast(screen.pages.total_rows);
    const active: i64 = @intCast(screen.pages.rows);
    const sb_rows: i64 = @max(@as(i64, 0), total - active);
    if (sb_rows == 0) return false;
    const vp_top: i64 = if (screen.pages.pointFromPin(.screen, screen.pages.getTopLeft(.viewport))) |pt|
        @intCast(pt.screen.y)
    else
        sb_rows;
    return vp_top > 0;
}

fn syncPaneLayers(
    state: *State,
    pane: *Pane,
    occluders: []const vt_bridge.Rect,
    is_split: bool,
    parent_layer: []const u8,
    z_underlay_override: ?i16,
    z_overlay_override: ?i16,
) void {
    if (!state.outer_ext_caps.has_44200 and !state.outer_ext_caps.has_44104) return;
    const screen = pane.vt.terminal.screens.active;
    const total: i64 = @intCast(screen.pages.total_rows);
    const active: i64 = @intCast(screen.pages.rows);
    const sb_rows: i64 = @max(@as(i64, 0), total - active);
    const vp_top: i64 = if (screen.pages.pointFromPin(.screen, screen.pages.getTopLeft(.viewport))) |pt|
        @intCast(pt.screen.y)
    else
        sb_rows;
    const multi_split = is_split and state.zoomed_pane_uuid == null and state.currentLayout().splitCount() > 1;
    var projected_dy: i32 = 0;
    var hide_cursor_layers = false;
    if (!pane.vt.inAltScreen() and (pane.vt.blocks.hasAnyFolded() or pane.vt.visual_scroll_offset > 0)) {
        if (pane.getDisplayView(core.compat.milliTimestamp(), state.config.blocks.gap)) |dv| {
            if (dv.projected) {
                if (dv.cursor_display_y) |dy| {
                    projected_dy = @as(i32, dy) - @as(i32, screen.cursor.y);
                } else {
                    hide_cursor_layers = true;
                }
            }
        } else |_| {}
    }
    var vp = core.pane_layers.PaneViewport{
        .uuid = pane.uuid,
        .x = pane.x,
        .y = pane.y,
        .w = pane.width,
        .h = pane.height,
        .sb_rows = sb_rows,
        .viewport_top = vp_top,
        .in_alt = pane.vt.inAltScreen(),
        .has_left_split = multi_split and pane.x > state.layout_x,
        .has_right_split = multi_split and (pane.x + pane.width) < (state.layout_x + state.layout_width),
        .has_top_split = multi_split and pane.y > state.layout_y,
        .has_bottom_split = multi_split and (pane.y + pane.height) < (state.layout_y + state.layout_height),
        .z_underlay_override = z_underlay_override,
        .z_overlay_override = z_overlay_override,
        .projected_dy = projected_dy,
        .hide_cursor_layers = hide_cursor_layers,
        .vt_gen = pane.vt_gen,
    };
    vp.parent_layer.set(parent_layer);
    var occ_buf: [MAX_TRACKED_FLOATS]core.pane_layers.Rect = undefined;
    const n = @min(occluders.len, occ_buf.len);
    for (occluders[0..n], 0..) |r, i| {
        occ_buf[i] = .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h };
    }
    state.pane_layer_proxy.syncPane(
        state.allocator,
        &pane.pane_layers,
        vp,
        occ_buf[0..n],
        state.outer_ext_caps,
    ) catch {};
}

fn extractAbsPath(raw: []const u8) ?[]const u8 {
    if (raw.len == 0) return null;
    if (raw[0] == '/') return raw;
    if (std.mem.startsWith(u8, raw, "file://")) {
        const after_scheme = raw[7..];
        const slash = std.mem.indexOfScalar(u8, after_scheme, '/') orelse return null;
        return after_scheme[slash..];
    }
    return null;
}

fn syncOuterCwd(state: *State, stdout: std.Io.File, pane: *Pane) void {
    const raw = blk: {
        if (pane.vt.getPwd()) |vt_pwd| {
            if (vt_pwd.len > 0) break :blk vt_pwd;
        }
        break :blk state.paneRealCwd(pane) orelse return;
    };
    const path = extractAbsPath(raw) orelse return;
    if (path.len > state.outer_cwd.len) return;
    if (state.outer_cwd_len == path.len and std.mem.eql(u8, state.outer_cwd[0..state.outer_cwd_len], path)) return;

    const hostname = core.compat.getenv("HOSTNAME") orelse "localhost";
    const uri: std.Uri = .{
        .scheme = "file",
        .host = .{ .raw = hostname },
        .path = .{ .raw = path },
    };
    var buf: [512]u8 = undefined;
    var writer = stdout.writerStreaming(core.compat.io(), &buf);
    writer.interface.print("\x1b]7;{f}\x1b\\", .{uri.fmt(.{ .scheme = true, .authority = true, .path = true })}) catch return;
    writer.interface.flush() catch return;
    @memcpy(state.outer_cwd[0..path.len], path);
    state.outer_cwd_len = path.len;
}

fn pointOccludedByFloats(state: *State, x: u16, y: u16) bool {
    const active_tab = state.activeTabIndex();
    for (state.view.float_views.items) |fp| {
        if (!float_util.isFloatRenderableOnTab(state, fp, active_tab)) continue;
        const bx = state.paneBorderX(fp);
        const by = state.paneBorderY(fp);
        const bw = state.paneBorderW(fp);
        const bh = state.paneBorderH(fp);
        if (x >= bx and x < bx + bw and y >= by and y < by + bh) return true;
    }
    return false;
}

fn collectSecondaryCursors(
    state: *State,
    renderer: *Renderer,
    primary_pane: ?*Pane,
    out: []render_vx.SecondaryCursor,
) []const render_vx.SecondaryCursor {
    if (!renderer.vx.caps.multi_cursor) return &.{};
    renderer.vx.resetAllTerminalSecondaryCursors(state.allocator) catch {};
    const active_tab = state.activeTabIndex();
    if (state.popups.getActivePopup() != null or
        (active_tab < state.view.tab_views.items.len and state.view.tab_views.items[active_tab].popups.getActivePopup() != null)) return &.{};

    var count: usize = 0;
    var it = state.currentLayout().splitIterator();
    while (it.next()) |pane_ptr| {
        if (count >= out.len) break;
        const pane = pane_ptr.*;
        if (primary_pane != null and pane == primary_pane.?) continue;
        if (state.zoomed_pane_uuid) |zu| {
            if (!std.mem.eql(u8, &pane.uuid, &zu)) continue;
        }
        if (pane.isScrolled()) continue;
        if (!pane.isCursorVisible()) continue;
        const pos = pane.getCursorPos();
        const cx = stretchedCursorX(pane, pos.x, pos.y);
        const cy = pos.y;
        if (cx >= state.term_width or cy >= state.term_height) continue;
        if (pointOccludedByFloats(state, cx, cy)) continue;
        out[count] = .{ .row = cy, .col = cx };
        count += 1;
    }
    return out[0..count];
}
