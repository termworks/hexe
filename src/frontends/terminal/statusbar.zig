//! The status bar, painted by an external program.
//!
//! hexe does not evaluate segments. It collects the state a painter needs,
//! asks it for the `status` view at the bar's full width, and composites the
//! styled runs that come back. Layout, colors, tabs, spinners and every other
//! decision about what the bar looks like belong to the painter.
//!
//! The fetch is asynchronous (see `core.regions`): drawing reads whatever
//! landed last and never waits, so a slow or dead painter costs a stale bar
//! rather than a frozen frame.

const std = @import("std");
const core = @import("core");
const vaxis = @import("vaxis");
const log = std.log.scoped(.terminal_statusbar);

const State = @import("state.zig").State;
const Renderer = @import("render_core.zig").Renderer;
const lua_events = @import("lua_events.zig");
const Color = core.style.Color;
const vaxis_style = @import("vaxis_style.zig");
const Style = core.style.Style;
const regions = core.regions;
const layout = @import("statusbar_layout.zig");
const sanitizeLabelUtf8 = @import("text_width.zig").sanitizeLabelUtf8;
const clipTextToWidth = @import("text_width.zig").clipTextToWidth;

/// Action prefix the painter uses to ask for a tab switch: `tab.select.<n>`,
/// one-based to match how tabs are named everywhere else.
const TAB_SELECT_PREFIX = "tab.select.";

threadlocal var statusbar_redraw_last_emit_ms: ?u64 = null;

/// Which interactive region the pointer is over, and which is held down.
/// Forwarded to the painter so it can style them; hexe does not restyle.
threadlocal var hover_buf: [96]u8 = undefined;
threadlocal var hover_len: usize = 0;
threadlocal var press_buf: [96]u8 = undefined;
threadlocal var press_len: usize = 0;
threadlocal var press_button: u8 = 0;

fn hoveredId() []const u8 {
    return hover_buf[0..hover_len];
}

fn pressedId() []const u8 {
    return press_buf[0..press_len];
}

fn setSlot(buf: []u8, len: *usize, value: []const u8) bool {
    const n = @min(value.len, buf.len);
    if (len.* == n and std.mem.eql(u8, buf[0..n], value[0..n])) return false;
    @memcpy(buf[0..n], value[0..n]);
    len.* = n;
    return true;
}

/// Where each zone was drawn on the frame the user is looking at. Hit-testing
/// must offset by these, not by freshly computed origins: a zone that changed
/// width between draw and click would otherwise send the click to the wrong
/// segment.
threadlocal var drawn_slots: [3]layout.Slot = @splat(layout.Slot{});

/// Latches the "every zone refused" diagnostic to once per outage.
threadlocal var zones_all_silent_logged: bool = false;

pub fn deinitThreadlocals() void {
    statusbar_redraw_last_emit_ms = null;
    hover_len = 0;
    press_len = 0;
    drawn_slots = @splat(layout.Slot{});
    zones_all_silent_logged = false;
}

fn tabTitleForDisplay(state: *State, tab_idx: usize, tab: anytype, use_basename: bool, buf: []u8) []const u8 {
    const raw: []const u8 = blk: {
        if (use_basename) {
            if (tab.layout.getFocusedPane()) |pane| {
                if (state.paneRealCwd(pane)) |p| {
                    const base = std.fs.path.basename(p);
                    break :blk if (base.len == 0) "/" else base;
                }
            }
        }
        break :blk state.runtime.tabName(tab_idx) orelse "tab";
    };
    const sanitized = sanitizeLabelUtf8(raw, buf);
    return if (sanitized.len > 0) sanitized else "tab";
}

/// The painter request for a named view at a given size.
pub fn specFor(cfg: *const core.config.StatusBarConfig, view: []const u8, width: u16, height: u16) regions.Spec {
    return .{
        .selector = view,
        .mode = .run,
        .width = width,
        .height = height,
        .refresh_ms = @intCast(cfg.refresh_ms),
        .stale_ms = @intCast(cfg.stale_ms),
        .exec = cfg.exec,
    };
}

/// Hand the focused pane's OSC 9;4 progress to the painter.
fn applyProgress(ctx: *regions.RequestContext, pane: anytype) void {
    const p = pane.osc_progress;
    ctx.progress_state = switch (p.state) {
        .inactive => "inactive",
        .in_progress => "in_progress",
        .error_state => "error",
        .indeterminate => "indeterminate",
        .paused => "paused",
    };
    ctx.progress_pct = p.percentage;
}

/// Everything the painter is told about the session. Built once per draw and
/// reused for hit-testing so the two always agree on what was rendered.
pub fn buildContext(
    state: *State,
    tabs: anytype,
    active_tab: usize,
    session_name: []const u8,
    tab_names: *[16][]const u8,
    tab_name_bufs: *[16][96]u8,
) regions.RequestContext {
    var ctx = regions.RequestContext{
        .now_ms = @intCast(core.compat.milliTimestamp()),
        .home = core.compat.getenv("HOME"),
        .session_name = session_name,
        .hover_region = hoveredId(),
        .press_region = pressedId(),
        .press_button = press_button,
    };

    if (state.getCurrentFocusedUuid()) |uuid| {
        if (state.activeFloatingIndex() != null) {
            const info_opt = state.getPaneShell(uuid);
            const needs_start = if (info_opt) |info| info.started_at_ms == null else true;
            if (needs_start) state.setPaneShellRunning(uuid, false, ctx.now_ms, null, null, null);
        }
        if (state.getPaneShell(uuid)) |info| {
            if (info.cmd) |c| ctx.last_command = c;
            if (info.cwd) |c| ctx.cwd = c;
            if (info.status) |st| ctx.exit_status = st;
            if (info.duration_ms) |d| ctx.duration_ms = d;
            if (info.jobs) |j| ctx.jobs = j;
            ctx.shell_running = info.running;
            ctx.started_at_ms = info.started_at_ms;
        }
    }

    ctx.attention_count = @import("attention.zig").countAttention(state);
    if (state.activeFloatingIndex()) |idx| {
        if (idx < state.view.float_views.items.len) {
            const fp = state.view.float_views.items[idx];
            if (state.paneRealCwd(fp)) |live_cwd| {
                if (live_cwd.len > 0) ctx.cwd = live_cwd;
            }
            ctx.alt_screen = fp.vt.inAltScreen();
            ctx.title = state.paneFloatTitle(fp) orelse state.paneName(fp.uuid);
            ctx.adhoc_float = state.paneFloatKey(fp) == 0;
            ctx.pane_status = fp.status_state.status.toString();
            ctx.pane_status_note = fp.status_state.note();
            applyProgress(&ctx, fp);
        }
    } else if (state.currentLayout().getFocusedPane()) |pane| {
        if (state.paneRealCwd(pane)) |live_cwd| {
            if (live_cwd.len > 0) ctx.cwd = live_cwd;
        }
        ctx.alt_screen = pane.vt.inAltScreen();
        ctx.title = state.paneName(pane.uuid);
        ctx.pane_status = pane.status_state.status.toString();
        ctx.pane_status_note = pane.status_state.note();
        applyProgress(&ctx, pane);
    }

    var count: usize = 0;
    var active_display: ?usize = null;
    for (tabs.items, 0..) |*tab, ti| {
        if (count < tab_names.len) {
            tab_names[count] = tabTitleForDisplay(state, ti, tab, true, &tab_name_bufs[count]);
            if (ti == active_tab) active_display = count;
            count += 1;
        } else if (ti == active_tab) {
            tab_names[tab_names.len - 1] = tabTitleForDisplay(state, ti, tab, true, &tab_name_bufs[tab_names.len - 1]);
            active_display = tab_names.len - 1;
        }
    }
    ctx.tabs = tab_names[0..count];
    ctx.active_tab = active_display orelse 0;
    return ctx;
}

fn emitStatusbarRedrawEventIfDue(state: *State, ctx: *const regions.RequestContext, term_width: u16, term_height: u16, active_tab: usize) void {
    const rt = state.config._lua_runtime orelse return;
    if (!lua_events.hasHandlers(rt, "statusbar_redraw")) return;
    const raw = core.compat.getenv("HEXE_STATUSBAR_REDRAW_EVENT_MS") orelse "120";
    const interval_ms = std.fmt.parseInt(u64, raw, 10) catch 120;
    if (statusbar_redraw_last_emit_ms) |last| {
        if (ctx.now_ms >= last and (ctx.now_ms - last) < interval_ms) return;
    }
    statusbar_redraw_last_emit_ms = ctx.now_ms;

    rt.lua.createTable(0, 9);
    _ = rt.lua.pushString("statusbar_redraw");
    rt.lua.setField(-2, "event");
    rt.lua.pushInteger(@intCast(ctx.now_ms));
    rt.lua.setField(-2, "now_ms");
    rt.lua.pushInteger(term_width);
    rt.lua.setField(-2, "term_width");
    rt.lua.pushInteger(term_height);
    rt.lua.setField(-2, "term_height");
    rt.lua.pushInteger(@intCast(active_tab + 1));
    rt.lua.setField(-2, "active_tab");
    rt.lua.pushInteger(@intCast(ctx.tabs.len));
    rt.lua.setField(-2, "tab_count");
    rt.lua.pushBoolean(ctx.shell_running);
    rt.lua.setField(-2, "shell_running");
    rt.lua.pushInteger(@intCast(interval_ms));
    rt.lua.setField(-2, "interval_ms");

    lua_events.emitWithState(state, rt, "statusbar_redraw");
}

fn statusLayersPossible(state: *const State, cfg: *const core.config.StatusBarConfig) bool {
    return state.outer_ext_caps.has_44200 and cfg.layer != .off;
}

pub fn draw(
    renderer: *Renderer,
    state: *State,
    allocator: std.mem.Allocator,
    config: *const core.Config,
    term_width: u16,
    term_height: u16,
    tabs: anytype,
    active_tab: usize,
    session_name: []const u8,
) void {
    _ = allocator;
    _ = term_width;
    if (term_height == 0) return;
    const cfg = &config.tabs.status;
    const bar_x = state.statusBarX();
    const bar_w = state.statusBarWidth();
    const y = state.statusBarRow();
    if (bar_w == 0) return;

    const layers_possible = statusLayersPossible(state, cfg);
    const modal_dim = state.popups.getActivePopup() != null;

    if (!(layers_possible and cfg.floating)) {
        for (bar_x..bar_x + bar_w) |xi| {
            renderer.setVaxisCell(@intCast(xi), y, .{
                .char = .{ .grapheme = " ", .width = 1 },
                .style = .{},
            });
        }
    }

    var tab_names: [16][]const u8 = undefined;
    var tab_name_bufs: [16][96]u8 = undefined;
    const ctx = buildContext(state, tabs, active_tab, session_name, &tab_names, &tab_name_bufs);
    emitStatusbarRedrawEventIfDue(state, &ctx, bar_w, term_height, active_tab);

    const registry = regions.active orelse return;

    if (cfg.zonesEnabled()) {
        drawZones(renderer, state, registry, cfg, ctx, bar_x, bar_w, y, layers_possible, modal_dim);
        return;
    }

    drawn_slots = .{ .{ .x = bar_x, .width = bar_w, .drawn = true }, .{}, .{} };
    var spec = specFor(cfg, cfg.view, bar_w, 1);
    spec.layer = layers_possible;
    const snap = registry.snapshot(spec, ctx);
    if (!snap.done) return;

    const use_layer = layers_possible and (cfg.layer == .on or snap.layer_chrome != null);
    if (use_layer) {
        state.status_layers.stageSlot("hexe.status", bar_x, y, bar_w, snap.runs, snap.layer_chrome, snap.pills, snap.stale, modal_dim);
        return;
    }
    _ = drawRunsDimmed(renderer, bar_x, y, snap.runs, bar_w, snap.stale);
}

/// Zones pointed at selectors the painter does not implement leave the bar
/// blank, which looks like hexe is broken. Name the selectors that were asked
/// for: the fix is always either the painter or those names.
fn warnIfEveryZoneSilent(cfg: *const core.config.StatusBarConfig, snaps: [3]regions.Snapshot) void {
    for (snaps) |s| {
        if (s.done) {
            zones_all_silent_logged = false;
            return;
        }
    }
    if (zones_all_silent_logged) return;
    zones_all_silent_logged = true;
    log.warn("no status zone answered; asked for {s} / {s} / {s}", .{
        cfg.zone_left orelse "(unset)",
        cfg.zone_center orelse "(unset)",
        cfg.zone_right orelse "(unset)",
    });
}

/// The zone view configured for a slot, or null when that zone is unused.
fn zoneView(cfg: *const core.config.StatusBarConfig, zone: layout.Zone) ?[]const u8 {
    return switch (zone) {
        .left => cfg.zone_left,
        .center => cfg.zone_center,
        .right => cfg.zone_right,
    };
}

/// One spec per zone, distinguished by `key_suffix` so the three share no cache
/// entry. Asked at the full bar width: the painter composes freely and hexe
/// places what comes back.
fn zoneSpec(cfg: *const core.config.StatusBarConfig, zone: layout.Zone, view: []const u8, term_width: u16) regions.Spec {
    var spec = specFor(cfg, view, term_width, 1);
    spec.key_suffix = @tagName(zone);
    return spec;
}

fn drawZones(
    renderer: *Renderer,
    state: *State,
    registry: *regions.Registry,
    cfg: *const core.config.StatusBarConfig,
    ctx: regions.RequestContext,
    bar_x: u16,
    bar_w: u16,
    y: u16,
    layers_possible: bool,
    modal_dim: bool,
) void {
    var snaps: [3]regions.Snapshot = @splat(regions.Snapshot{});
    var widths: [3]u16 = .{ 0, 0, 0 };
    var any_chrome = false;

    for (0..3) |i| {
        const zone: layout.Zone = @enumFromInt(i);
        const view = zoneView(cfg, zone) orelse continue;
        var spec = zoneSpec(cfg, zone, view, bar_w);
        spec.layer = layers_possible;
        snaps[i] = registry.snapshot(spec, ctx);
        if (snaps[i].done) {
            widths[i] = runsWidth(snaps[i].runs);
            if (snaps[i].layer_chrome != null) any_chrome = true;
        }
    }

    warnIfEveryZoneSilent(cfg, snaps);

    var shrink: [3]layout.Zone = undefined;
    for (cfg.shrink, 0..) |idx, i| shrink[i] = @enumFromInt(@min(idx, 2));

    var placement = layout.place(bar_w, widths, shrink);
    for (&placement.slots) |*slot| {
        if (slot.drawn) slot.x +|= bar_x;
    }
    drawn_slots = placement.slots;

    const use_layers = layers_possible and (cfg.layer == .on or any_chrome);
    if (use_layers and cfg.islands) {
        for (placement.slots) |slot| {
            if (slot.drawn) {
                state.status_layers.stageStatusBarBg(bar_x, y, bar_w, modal_dim);
                break;
            }
        }
    }
    const default_names = [_][]const u8{ "hexe.status.left", "hexe.status.center", "hexe.status.right" };
    for (placement.slots, 0..) |slot, i| {
        if (!slot.drawn) continue;
        if (use_layers and (cfg.islands or i == 0)) {
            const slot_w = if (cfg.islands) slot.width else bar_w;
            const slot_x = if (cfg.islands) slot.x else bar_x;
            const dname = if (cfg.islands) default_names[i] else "hexe.status";
            state.status_layers.stageSlot(dname, slot_x, y, slot_w, snaps[i].runs, snaps[i].layer_chrome, snaps[i].pills, snaps[i].stale, modal_dim);
        } else if (!use_layers) {
            _ = drawRunsDimmed(renderer, slot.x, y, snaps[i].runs, slot.width, snaps[i].stale);
        }
    }
}

/// Walks every zone's hit rectangles, translated from zone-local coordinates
/// into bar coordinates. Yielding translated copies keeps callers written
/// against plain `hit.contains(x, 0)`.
const HitIter = struct {
    zones: [3]Zone = @splat(Zone{}),
    zi: usize = 0,
    hi: usize = 0,

    const Zone = struct {
        hits: []const regions.Interactive = &.{},
        origin: u16 = 0,
        width: u16 = 0,
    };

    fn next(self: *HitIter) ?regions.Interactive {
        while (self.zi < self.zones.len) {
            const zone = self.zones[self.zi];
            if (self.hi < zone.hits.len) {
                var hit = zone.hits[self.hi];
                self.hi += 1;
                // A painter reports rectangles against the width it was given,
                // which is the whole bar, not the slot it ended up in. Left
                // unclamped, a zone's rectangle answers for columns another
                // zone is drawn on.
                if (hit.x >= zone.width) continue;
                hit.width = @min(hit.width, zone.width - hit.x);
                hit.x = hit.x +| zone.origin;
                return hit;
            }
            self.zi += 1;
            self.hi = 0;
        }
        return null;
    }
};

/// Re-read the painter's last reported hit rectangles. Cheap: no fetch is
/// started, this is the same completed frame the bar was drawn from.
fn currentHits(state: *State, config: *const core.Config, term_width: u16, tabs: anytype, active_tab: usize, session_name: []const u8) HitIter {
    const registry = regions.active orelse return .{};
    const cfg = &config.tabs.status;
    var tab_names: [16][]const u8 = undefined;
    var tab_name_bufs: [16][96]u8 = undefined;
    const ctx = buildContext(state, tabs, active_tab, session_name, &tab_names, &tab_name_bufs);

    const layers_possible = statusLayersPossible(state, cfg);
    const bar_x = state.statusBarX();
    const bar_w = state.statusBarWidth();
    var iter: HitIter = .{};
    if (!cfg.zonesEnabled()) {
        var spec = specFor(cfg, cfg.view, bar_w, 1);
        spec.layer = layers_possible;
        const snap = registry.snapshot(spec, ctx);
        iter.zones[0] = .{ .hits = snap.hits, .origin = bar_x, .width = bar_w };
        return iter;
    }

    // Origins come from the drawn frame, never from a fresh placement.
    for (0..3) |i| {
        const slot = drawn_slots[i];
        if (!slot.drawn) continue;
        const zone: layout.Zone = @enumFromInt(i);
        const view = zoneView(cfg, zone) orelse continue;
        var spec = zoneSpec(cfg, zone, view, bar_w);
        spec.layer = layers_possible;
        const snap = registry.snapshot(spec, ctx);
        iter.zones[i] = .{ .hits = snap.hits, .origin = slot.x, .width = slot.width };
    }
    _ = term_width;
    return iter;
}

pub const TabSpan = struct {
    x: u16 = 0,
    w: u16 = 0,
};

fn matchTabRunSpans(
    runs: []const regions.Run,
    slot_origin: u16,
    slot_width: u16,
    tab_names: []const []const u8,
    spans_out: []TabSpan,
) bool {
    if (tab_names.len == 0 or tab_names.len > spans_out.len) return false;
    var rx: u16 = 0;
    var matched: usize = 0;
    for (runs) |run| {
        const run_w = countDisplayWidth(run.text);
        if (rx < slot_width and matched < tab_names.len) {
            const trimmed = std.mem.trim(u8, run.text, " \t");
            if (trimmed.len > 0 and std.mem.eql(u8, trimmed, tab_names[matched])) {
                const clamped_w = @min(run_w, slot_width - rx);
                spans_out[matched] = .{ .x = slot_origin +| rx, .w = clamped_w };
                matched += 1;
            }
        }
        rx +|= run_w;
    }
    return matched == tab_names.len;
}

/// Resolve the screen column span of `target_tab` in the drawn status bar.
pub fn tabSpan(
    state: *State,
    config: *const core.Config,
    tabs: anytype,
    active_tab: usize,
    session_name: []const u8,
    target_tab: usize,
) ?TabSpan {
    if (!config.tabs.status.enabled or target_tab >= tabs.items.len) return null;

    var hits = currentHits(state, config, state.term_width, tabs, active_tab, session_name);
    while (hits.next()) |hit| {
        const action = hit.actionFor(0);
        if (!std.mem.startsWith(u8, action, TAB_SELECT_PREFIX)) continue;
        const n = std.fmt.parseInt(usize, action[TAB_SELECT_PREFIX.len..], 10) catch continue;
        if (n == target_tab + 1 and hit.width > 0) {
            return .{ .x = hit.x, .w = hit.width };
        }
    }

    const registry = regions.active orelse return fallbackTabSpan(state, tabs.items.len, target_tab);
    const cfg = &config.tabs.status;
    var tab_names: [16][]const u8 = undefined;
    var tab_name_bufs: [16][96]u8 = undefined;
    var tab_indices: [16]usize = undefined;
    var count: usize = 0;
    for (tabs.items, 0..) |*tab, ti| {
        if (count < tab_names.len) {
            tab_names[count] = tabTitleForDisplay(state, ti, tab, true, &tab_name_bufs[count]);
            tab_indices[count] = ti;
            count += 1;
        } else if (ti == active_tab) {
            tab_names[tab_names.len - 1] = tabTitleForDisplay(state, ti, tab, true, &tab_name_bufs[tab_names.len - 1]);
            tab_indices[tab_indices.len - 1] = ti;
        }
    }
    if (count == 0) return null;

    var ctx_tabs: [16][]const u8 = undefined;
    var ctx_tab_bufs: [16][96]u8 = undefined;
    const ctx = buildContext(state, tabs, active_tab, session_name, &ctx_tabs, &ctx_tab_bufs);

    const layers_possible = statusLayersPossible(state, cfg);
    const bar_x = state.statusBarX();
    const bar_w = state.statusBarWidth();
    var spans: [16]TabSpan = undefined;
    if (!cfg.zonesEnabled()) {
        var spec = specFor(cfg, cfg.view, bar_w, 1);
        spec.layer = layers_possible;
        const snap = registry.snapshot(spec, ctx);
        if (snap.done and snap.runs.len > 0 and matchTabRunSpans(snap.runs, bar_x, bar_w, tab_names[0..count], spans[0..count])) {
            for (0..count) |k| {
                if (tab_indices[k] == target_tab) return spans[k];
            }
        }
        return fallbackTabSpan(state, tabs.items.len, target_tab);
    }

    const order = [_]usize{ 1, 0, 2 };
    for (order) |zi| {
        const slot = drawn_slots[zi];
        if (!slot.drawn or slot.width == 0) continue;
        const zone: layout.Zone = @enumFromInt(zi);
        const view = zoneView(cfg, zone) orelse continue;
        var spec = zoneSpec(cfg, zone, view, bar_w);
        spec.layer = layers_possible;
        const snap = registry.snapshot(spec, ctx);
        if (!snap.done or snap.runs.len == 0) continue;
        if (!matchTabRunSpans(snap.runs, slot.x, slot.width, tab_names[0..count], spans[0..count])) continue;
        for (0..count) |k| {
            if (tab_indices[k] == target_tab) return spans[k];
        }
        break;
    }
    return fallbackTabSpan(state, tabs.items.len, target_tab);
}

fn fallbackTabSpan(state: *const State, tab_count: usize, target_tab: usize) TabSpan {
    const slot = drawn_slots[1];
    const origin: u16 = if (slot.drawn and slot.width > 0) slot.x else state.statusBarX();
    const width: u16 = if (slot.drawn and slot.width > 0) slot.width else state.statusBarWidth();
    const n: u16 = @intCast(@max(tab_count, 1));
    const pill_w: u16 = @max(@min(width / n, 12), 4);
    const total_w: u16 = @min(pill_w *| n, width);
    const start_x: u16 = origin +| ((width -| total_w) / 2);
    const idx: u16 = @intCast(@min(target_tab, tab_count -| 1));
    return .{ .x = start_x +| (idx *| pill_w), .w = pill_w };
}

fn hitTestTabByRuns(
    state: *State,
    config: *const core.Config,
    term_width: u16,
    tabs: anytype,
    active_tab: usize,
    session_name: []const u8,
    x: u16,
) ?usize {
    const registry = regions.active orelse return null;
    const cfg = &config.tabs.status;
    var tab_names: [16][]const u8 = undefined;
    var tab_name_bufs: [16][96]u8 = undefined;
    var tab_indices: [16]usize = undefined;
    var count: usize = 0;
    for (tabs.items, 0..) |*tab, ti| {
        if (count < tab_names.len) {
            tab_names[count] = tabTitleForDisplay(state, ti, tab, true, &tab_name_bufs[count]);
            tab_indices[count] = ti;
            count += 1;
        } else if (ti == active_tab) {
            tab_names[tab_names.len - 1] = tabTitleForDisplay(state, ti, tab, true, &tab_name_bufs[tab_names.len - 1]);
            tab_indices[tab_indices.len - 1] = ti;
        }
    }
    if (count == 0) return null;

    var ctx_tabs: [16][]const u8 = undefined;
    var ctx_tab_bufs: [16][96]u8 = undefined;
    const ctx = buildContext(state, tabs, active_tab, session_name, &ctx_tabs, &ctx_tab_bufs);

    const layers_possible = statusLayersPossible(state, cfg);
    const bar_x = state.statusBarX();
    const bar_w = state.statusBarWidth();
    _ = term_width;
    var spans: [16]TabSpan = undefined;
    if (!cfg.zonesEnabled()) {
        var spec = specFor(cfg, cfg.view, bar_w, 1);
        spec.layer = layers_possible;
        const snap = registry.snapshot(spec, ctx);
        if (!snap.done or snap.runs.len == 0) return null;
        if (!matchTabRunSpans(snap.runs, bar_x, bar_w, tab_names[0..count], spans[0..count])) return null;
        for (0..count) |k| {
            if (x >= spans[k].x and x < spans[k].x +| spans[k].w) return tab_indices[k];
        }
        return null;
    }

    // Check center first (where tabs conventionally live), then left and right.
    const order = [_]usize{ 1, 0, 2 };
    for (order) |zi| {
        const slot = drawn_slots[zi];
        if (!slot.drawn or slot.width == 0) continue;
        const zone: layout.Zone = @enumFromInt(zi);
        const view = zoneView(cfg, zone) orelse continue;
        var spec = zoneSpec(cfg, zone, view, bar_w);
        spec.layer = layers_possible;
        const snap = registry.snapshot(spec, ctx);
        if (!snap.done or snap.runs.len == 0) continue;
        if (!matchTabRunSpans(snap.runs, slot.x, slot.width, tab_names[0..count], spans[0..count])) continue;
        for (0..count) |k| {
            if (x >= spans[k].x and x < spans[k].x +| spans[k].w) return tab_indices[k];
        }
        return null;
    }
    return null;
}

/// A click on a region whose action is `tab.select.<n>` selects that tab.
/// When a painter renders the tab list without explicit interactive regions,
/// falls back to matching the rendered tab-title runs in the drawn bar.
pub fn hitTestTab(
    state: *State,
    allocator: std.mem.Allocator,
    config: *const core.Config,
    term_width: u16,
    term_height: u16,
    tabs: anytype,
    active_tab: usize,
    session_name: []const u8,
    x: u16,
    y: u16,
) ?usize {
    _ = allocator;
    if (!config.tabs.status.enabled or term_height == 0) return null;
    const bar_x = state.statusBarX();
    const bar_w = state.statusBarWidth();
    if (y != state.statusBarRow() or x < bar_x or x >= bar_x +| bar_w) return null;

    var hits = currentHits(state, config, term_width, tabs, active_tab, session_name);
    while (hits.next()) |hit| {
        if (!hit.contains(x, 0)) continue;
        const action = hit.actionFor(0);
        if (std.mem.startsWith(u8, action, TAB_SELECT_PREFIX)) {
            const n = std.fmt.parseInt(usize, action[TAB_SELECT_PREFIX.len..], 10) catch continue;
            if (n == 0 or n > tabs.items.len) continue;
            return n - 1;
        }
        // An explicit non-tab button claimed this column; let hitTestAction run it.
        if (action.len > 0) return null;
    }

    return hitTestTabByRuns(state, config, term_width, tabs, active_tab, session_name, x);
}

/// Any other action name is handed back for the caller to run.
pub fn hitTestAction(
    state: *State,
    allocator: std.mem.Allocator,
    config: *const core.Config,
    term_width: u16,
    term_height: u16,
    tabs: anytype,
    active_tab: usize,
    session_name: []const u8,
    x: u16,
    y: u16,
    button: u8,
) ?[]const u8 {
    _ = allocator;
    if (!config.tabs.status.enabled or term_height == 0) return null;
    const bar_x = state.statusBarX();
    const bar_w = state.statusBarWidth();
    if (y != state.statusBarRow() or x < bar_x or x >= bar_x +| bar_w) return null;

    var hits = currentHits(state, config, term_width, tabs, active_tab, session_name);
    while (hits.next()) |hit| {
        if (!hit.contains(x, 0)) continue;
        const action = hit.actionFor(button);
        if (action.len == 0) continue;
        if (std.mem.startsWith(u8, action, TAB_SELECT_PREFIX)) continue;
        _ = setSlot(&press_buf, &press_len, hit.id);
        press_button = button;
        return action;
    }
    return null;
}

/// Resolve and record the hovered region for a pointer position.
pub fn noteHover(state: *State, config: *const core.Config, term_width: u16, term_height: u16, tabs: anytype, active_tab: usize, session_name: []const u8, x: u16, y: u16) bool {
    if (term_height == 0) return setSlot(&hover_buf, &hover_len, "");
    const bar_x = state.statusBarX();
    const bar_w = state.statusBarWidth();
    if (y != state.statusBarRow() or x < bar_x or x >= bar_x +| bar_w) return setSlot(&hover_buf, &hover_len, "");
    var hits = currentHits(state, config, term_width, tabs, active_tab, session_name);
    while (hits.next()) |hit| {
        if (hit.contains(x, 0)) return setSlot(&hover_buf, &hover_len, hit.id);
    }
    return setSlot(&hover_buf, &hover_len, "");
}

/// Ask the painter for a pane or float title. Empty until the first response.
pub fn titleRuns(state: *const State, title: []const u8, width: u16, is_float: bool, active: bool) []const regions.Run {
    return titleRunsWithFamily(state, title, width, is_float, active, .{}, "");
}

pub fn titleRunsForFloat(
    state: *const State,
    pane: *const @import("pane.zig").Pane,
    title: []const u8,
    width: u16,
    active: bool,
    family: @import("borders.zig").FloatFamilyChips,
    border_horizontal: []const u8,
) []const regions.Run {
    const registry = regions.active orelse return &.{};
    const cfg = &state.config.tabs.status;
    var key_buf: [128]u8 = undefined;
    var kw = std.Io.Writer.fixed(&key_buf);
    kw.print("{s}#f{d}:", .{ pane.uuid[0..8], family.active_index }) catch {};
    for (family.slice(), 0..) |idx, i| {
        if (i > 0) kw.writeByte(',') catch break;
        kw.print("{d}", .{idx}) catch break;
    }
    var extra_buf: [1024]u8 = undefined;
    const ctx = @import("float_slots.zig").buildFloatRequestContext(state, pane, title, family, active, border_horizontal, &extra_buf);
    var spec = specFor(cfg, cfg.float_title_view, width, 1);
    spec.key_suffix = kw.buffered();
    return registry.snapshot(spec, ctx).runs;
}

/// Ask the painter for a float/pane title, optionally carrying float family
/// chip metadata (`family`, `family_index`, `border_horizontal`) so the
/// painter can draw the constant float title alongside highlighted chip pills.
pub fn titleRunsWithFamily(
    state: *const State,
    title: []const u8,
    width: u16,
    is_float: bool,
    active: bool,
    family: @import("borders.zig").FloatFamilyChips,
    border_horizontal: []const u8,
) []const regions.Run {
    const registry = regions.active orelse return &.{};
    const cfg = &state.config.tabs.status;
    const view = if (is_float) cfg.float_title_view else cfg.container_title_view;

    var key_buf: [256]u8 = undefined;
    var extra_buf: [256]u8 = undefined;
    var key_suffix: []const u8 = title;
    var extra_json: []const u8 = "";

    if (is_float and family.len >= 2) {
        var kw = std.Io.Writer.fixed(&key_buf);
        kw.print("{s}#f{d}:", .{ title, family.active_index }) catch {};
        for (family.slice(), 0..) |idx, i| {
            if (i > 0) kw.writeByte(',') catch break;
            kw.print("{d}", .{idx}) catch break;
        }
        key_suffix = kw.buffered();

        var ew = std.Io.Writer.fixed(&extra_buf);
        ew.writeAll("\"family\":[") catch {};
        for (family.slice(), 0..) |idx, i| {
            if (i > 0) ew.writeByte(',') catch break;
            ew.print("{d}", .{idx}) catch break;
        }
        ew.print("],\"family_index\":{d}", .{family.active_index}) catch {};
        if (border_horizontal.len > 0) {
            ew.writeAll(",\"border_horizontal\":") catch {};
            regions.writeJsonString(&ew, border_horizontal) catch {};
        }
        extra_json = ew.buffered();
    }

    // Keyed by the title + family state: every float and chip selection gets
    // its own entry so stepping between sub-floats repaints immediately.
    var spec = specFor(cfg, view, width, 1);
    spec.key_suffix = key_suffix;
    const snap = registry.snapshot(spec, .{
        .now_ms = @intCast(core.compat.milliTimestamp()),
        .home = core.compat.getenv("HOME"),
        .title = title,
        // The focused float and a background one must be distinguishable by the
        // painter; this used to report is_float, i.e. always true for floats.
        .active = active,
        .extra_json = extra_json,
    });
    return snap.runs;
}

pub fn clearPress() void {
    press_len = 0;
    press_button = 0;
}

pub fn countDisplayWidth(text: []const u8) u16 {
    return @intCast(@min(vaxis.gwidth.gwidth(text, .unicode), std.math.maxInt(u16)));
}

pub fn measureText(text: []const u8) u16 {
    return countDisplayWidth(text);
}

fn styleToVaxis(style: Style) vaxis.Style {
    return vaxis_style.styleToVaxis(style);
}

pub fn drawStyledText(renderer: *Renderer, start_x: u16, y: u16, text: []const u8, style: Style) u16 {
    const screen_w = renderer.screenWidth();
    const screen_h = renderer.vx.screen.height;
    if (start_x >= screen_w or y >= screen_h) return start_x;

    // Status text often comes from short-lived buffers. Keep the printed text
    // in the frame arena so vaxis never sees dangling slices.
    const owned_text = renderer.frame_arena.allocator().dupe(u8, text) catch text;

    const row = renderer.vx.window().child(.{
        .x_off = @intCast(start_x),
        .y_off = @intCast(y),
        .width = screen_w - start_x,
        .height = 1,
    });

    const seg = vaxis.Segment{ .text = owned_text, .style = styleToVaxis(style) };
    const res = row.print(&.{seg}, .{ .row_offset = 0, .col_offset = 0, .wrap = .none, .commit = true });
    return start_x + @min(res.col, row.width);
}

/// Draw a painter's runs into a bounded span, clipping to `max_width`. Text is
/// sanitized here, so nothing a painter emits can address cells outside it.
pub fn drawRuns(renderer: *Renderer, start_x: u16, y: u16, runs: []const regions.Run, max_width: u16) u16 {
    return drawRunsDimmed(renderer, start_x, y, runs, max_width, false);
}

pub fn drawRunsDimmed(renderer: *Renderer, start_x: u16, y: u16, runs: []const regions.Run, max_width: u16, dim: bool) u16 {
    const limit = start_x +| max_width;
    var x = start_x;
    var scratch: [512]u8 = undefined;
    for (runs) |run| {
        if (x >= limit) break;
        const text = sanitizeLabelUtf8(run.text, &scratch);
        if (text.len == 0) continue;
        const clipped = clipTextToWidth(text, limit -| x);
        if (clipped.len == 0) break;
        var style = run.style;
        if (dim) {
            style.dim = true;
            style.bold = false;
        }
        x = drawStyledText(renderer, x, y, clipped, style);
    }
    return x;
}

pub fn runsWidth(runs: []const regions.Run) u16 {
    var width: usize = 0;
    for (runs) |run| width += vaxis.gwidth.gwidth(run.text, .unicode);
    return @intCast(@min(width, std.math.maxInt(u16)));
}

test "matchTabRunSpans resolves tab pills with zone offset and duplicates" {
    const runs = [_]regions.Run{
        .{ .text = " hexe ", .style = .{} },
        .{ .text = "|", .style = .{} },
        .{ .text = " docs ", .style = .{} },
        .{ .text = "|", .style = .{} },
        .{ .text = " hexe ", .style = .{} },
    };
    const names = [_][]const u8{ "hexe", "docs", "hexe" };
    var spans: [3]TabSpan = undefined;

    try std.testing.expect(matchTabRunSpans(&runs, 40, 20, &names, &spans));
    try std.testing.expectEqual(@as(u16, 40), spans[0].x);
    try std.testing.expectEqual(@as(u16, 6), spans[0].w);
    try std.testing.expectEqual(@as(u16, 47), spans[1].x);
    try std.testing.expectEqual(@as(u16, 6), spans[1].w);
    try std.testing.expectEqual(@as(u16, 54), spans[2].x);
    try std.testing.expectEqual(@as(u16, 6), spans[2].w);
}

test "matchTabRunSpans rejects zones without full tab sequence" {
    const runs = [_]regions.Run{
        .{ .text = "| main |", .style = .{} },
        .{ .text = " ~d/c/t/hexe ", .style = .{} },
    };
    const names = [_][]const u8{"hexe"};
    var spans: [1]TabSpan = undefined;
    try std.testing.expect(!matchTabRunSpans(&runs, 0, 80, &names, &spans));
}
