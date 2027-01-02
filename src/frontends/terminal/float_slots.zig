//! Float border slot evaluation, rich painter context assembly, and edge placement.

const std = @import("std");
const core = @import("core");
const State = @import("state.zig").State;
const Pane = @import("pane.zig").Pane;
const borders = @import("borders.zig");
const statusbar = @import("statusbar.zig");
const lua_api = @import("lua_api.zig");

pub const ResolvedSlot = union(enum) {
    runs: struct {
        runs: []const core.regions.Run,
        stale: bool,
        pills: []const core.regions.PillChrome,
        layer_chrome: ?core.regions.LayerChrome,
    },
    text: struct {
        text: []const u8,
        style: core.style.Style,
    },
};

pub const SlotPlacement = struct {
    x: u16,
    w: u16,
};

fn writeJsonStr(w: anytype, s: []const u8) void {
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

/// Build full live RequestContext for float title and border slot painter views.
pub fn buildFloatRequestContext(
    state: *const State,
    pane: *const Pane,
    title: []const u8,
    family: borders.FloatFamilyChips,
    focused: bool,
    border_horizontal: []const u8,
    extra_buf: *[1024]u8,
) core.regions.RequestContext {
    const mut_pane: *Pane = @constCast(pane);
    var ctx = core.regions.RequestContext{
        .now_ms = @intCast(core.compat.milliTimestamp()),
        .home = core.compat.getenv("HOME"),
        .cwd = state.paneRealCwd(mut_pane),
        .title = title,
        .active = focused,
        .alt_screen = mut_pane.vt.inAltScreen(),
        .adhoc_float = state.paneFloatKey(pane) == 0,
        .pane_status = pane.status_state.status.toString(),
        .pane_status_note = pane.status_state.note(),
        .progress_state = switch (pane.osc_progress.state) {
            .inactive => "inactive",
            .in_progress => "in_progress",
            .error_state => "error",
            .indeterminate => "indeterminate",
            .paused => "paused",
        },
        .progress_pct = pane.osc_progress.percentage,
    };

    if (state.getPaneShell(pane.uuid)) |sh| {
        if (sh.cmd) |c| ctx.last_command = c;
        if (ctx.cwd == null) {
            if (sh.cwd) |c| ctx.cwd = c;
        }
        if (sh.status) |st| ctx.exit_status = st;
        if (sh.duration_ms) |d| ctx.duration_ms = d;
        if (sh.jobs) |j| ctx.jobs = j;
        ctx.shell_running = sh.running;
        ctx.started_at_ms = sh.started_at_ms;
    }
    if (!ctx.shell_running and pane.vt.command_running) {
        ctx.shell_running = true;
    }
    if (ctx.exit_status == null) {
        if (pane.vt.last_exit_code) |code| ctx.exit_status = code;
    }

    var ew = std.Io.Writer.fixed(extra_buf);
    ew.print("\"focused\":{s},\"uuid\":\"{s}\"", .{
        if (focused) "true" else "false",
        pane.uuid[0..],
    }) catch {};
    ew.print(",\"chip_index\":{d},\"chip_count\":{d},\"family_index\":{d},\"is_subfloat\":{s}", .{
        family.active_index,
        family.len,
        family.active_index,
        if (family.active_index > 0) "true" else "false",
    }) catch {};
    if (family.len >= 2) {
        ew.writeAll(",\"family\":[") catch {};
        for (family.slice(), 0..) |idx, i| {
            if (i > 0) ew.writeByte(',') catch break;
            ew.print("{d}", .{idx}) catch break;
        }
        ew.writeByte(']') catch {};
    }
    if (border_horizontal.len > 0) {
        ew.writeAll(",\"border_horizontal\":") catch {};
        writeJsonStr(&ew, border_horizontal);
    }
    const fkey = state.paneFloatKey(pane);
    const is_isolated = if (fkey != 0) (if (state.getLayoutFloatByKey(fkey)) |fd| fd.attributes.isolated else false) else false;
    ew.print(",\"command_running\":{s},\"scrolled\":{s},\"isolated\":{s}", .{
        if (pane.vt.command_running or ctx.shell_running) "true" else "false",
        if (mut_pane.isScrolled()) "true" else "false",
        if (is_isolated) "true" else "false",
    }) catch {};
    const proc_opt = state.getPaneProc(pane.uuid);
    const proc_name: ?[]const u8 = blk: {
        if (proc_opt) |proc| {
            if (proc.name) |pname| {
                if (pname.len > 0) break :blk pname;
            }
        }
        if (mut_pane.getFgProcess()) |pname| {
            if (pname.len > 0) break :blk pname;
        }
        break :blk null;
    };
    if (proc_name) |pname| {
        ew.writeAll(",\"process\":") catch {};
        writeJsonStr(&ew, pname);
    }
    if (proc_opt) |proc| {
        if (proc.observers > 0) {
            ew.print(",\"observers\":{d}", .{proc.observers}) catch {};
        }
    }
    if (pane.knot_sessions.active()) |ks| {
        ew.writeAll(",\"remote_scheme\":") catch {};
        writeJsonStr(&ew, ks.scheme);
        ew.writeAll(",\"remote_host\":") catch {};
        writeJsonStr(&ew, ks.did);
        if (ks.peer.len > 0) {
            ew.writeAll(",\"remote_label\":") catch {};
            writeJsonStr(&ew, ks.peer);
        }
    }
    ctx.extra_json = ew.buffered();
    return ctx;
}

pub fn shouldEvalForChip(subfloat: core.FloatSlotSubfloat, family_index: u8) bool {
    return switch (subfloat) {
        .inherit, .own => true,
        .only => family_index > 0,
        .index => |want| family_index == want,
    };
}

/// Evaluate a single float border slot's condition and content (pixy view or Lua text).
pub fn resolveSlot(
    state: *State,
    pane: *const Pane,
    pos: core.FloatStylePosition,
    slot: *const core.FloatBorderSlot,
    title: []const u8,
    family: borders.FloatFamilyChips,
    focused: bool,
    max_width: u16,
    border_horizontal: []const u8,
    layer_mode: bool,
    text_buf: *[256]u8,
) ?ResolvedSlot {
    if (max_width == 0) return null;
    const chip_index: u8 = if (state.paneFloatState(pane)) |fs| fs.family_index else family.active_index;
    if (!shouldEvalForChip(slot.subfloat, chip_index)) return null;
    const target_pane: *const Pane = if (slot.subfloat == .inherit) state.mainFloatPane(pane) else pane;
    if (slot.when != null and !lua_api.evalPaneWhen(state, target_pane, slot.when)) return null;

    if (slot.view) |view_name| {
        if (core.regions.active) |registry| {
            const cfg = &state.config.tabs.status;
            var key_buf: [64]u8 = undefined;
            const key_suffix = std.fmt.bufPrint(&key_buf, "{s}:{s}", .{ target_pane.uuid[0..8], pos.shortName() }) catch target_pane.uuid[0..8];
            var extra_buf: [1024]u8 = undefined;
            const ctx = buildFloatRequestContext(state, target_pane, title, family, focused, border_horizontal, &extra_buf);
            const snap = registry.snapshot(.{
                .selector = view_name,
                .mode = .run,
                .width = max_width,
                .height = 1,
                .refresh_ms = @intCast(cfg.refresh_ms),
                .stale_ms = @intCast(cfg.stale_ms),
                .key_suffix = key_suffix,
                .exec = cfg.exec,
                .layer = layer_mode,
            }, ctx);
            if (snap.done and statusbar.runsWidth(snap.runs) > 0) {
                return .{ .runs = .{
                    .runs = snap.runs,
                    .stale = snap.stale,
                    .pills = snap.pills,
                    .layer_chrome = snap.layer_chrome,
                } };
            }
        }
        if (slot.text_cb == null and slot.text == null) return null;
    }

    var st = core.style.Style{
        .fg = slot.fg,
        .bg = slot.bg,
        .bold = slot.bold,
        .italic = slot.italic,
        .dim = slot.dim,
    };

    if (slot.text_cb) |cb| {
        const eval = lua_api.evalPaneSlotText(state, target_pane, cb, text_buf) orelse return null;
        if (eval.fg) |c| st.fg = c;
        if (eval.bg) |c| st.bg = c;
        if (eval.bold) |b| st.bold = b;
        if (eval.italic) |it| st.italic = it;
        if (eval.dim) |d| st.dim = d;
        return .{ .text = .{ .text = eval.text, .style = st } };
    }

    if (slot.text) |t| {
        if (t.len == 0) return null;
        return .{ .text = .{ .text = t, .style = st } };
    }
    return null;
}

/// Place a slot on an edge span `[edge_x, edge_x + edge_w)` without overlapping the title span.
pub fn computeSlotPlacement(
    edge_x: u16,
    edge_w: u16,
    pos: core.FloatStylePosition,
    want_w: u16,
    title_pos: ?core.FloatStylePosition,
    title_x: u16,
    title_w: u16,
) ?SlotPlacement {
    if (edge_w == 0 or want_w == 0) return null;
    const edge_end = edge_x + edge_w;
    const same_edge = if (title_pos) |tp| (tp.isTop() == pos.isTop() and title_w > 0) else false;
    const title_end = title_x +| title_w;

    var min_x = edge_x;
    var max_end = edge_end;

    if (same_edge) {
        const tp = title_pos.?;
        if (tp == pos) {
            switch (pos) {
                .topleft, .bottomleft => {
                    min_x = title_end +| 1;
                },
                .topright, .bottomright => {
                    max_end = title_x -| 1;
                },
                .topcenter, .bottomcenter => {
                    min_x = title_end +| 1;
                },
            }
        } else {
            switch (pos) {
                .topleft, .bottomleft => {
                    max_end = @min(max_end, title_x -| 1);
                },
                .topright, .bottomright => {
                    min_x = @max(min_x, title_end +| 1);
                },
                .topcenter, .bottomcenter => {
                    if (tp == .topleft or tp == .bottomleft) {
                        min_x = @max(min_x, title_end +| 1);
                    } else if (tp == .topright or tp == .bottomright) {
                        max_end = @min(max_end, title_x -| 1);
                    }
                },
            }
        }
    }

    if (max_end <= min_x) return null;
    const avail = max_end - min_x;
    const w = @min(want_w, avail);
    if (w == 0) return null;

    const x: u16 = switch (pos) {
        .topleft, .bottomleft => min_x,
        .topright, .bottomright => max_end - w,
        .topcenter, .bottomcenter => blk: {
            const ideal = edge_x + (edge_w -| w) / 2;
            const clamped_lo = @max(ideal, min_x);
            break :blk @min(clamped_lo, max_end - w);
        },
    };
    return .{ .x = x, .w = w };
}

test "computeSlotPlacement anchors opposite corner and avoids title overlap" {
    const p1 = computeSlotPlacement(10, 60, .bottomleft, 18, .bottomright, 55, 15).?;
    try std.testing.expectEqual(@as(u16, 10), p1.x);
    try std.testing.expectEqual(@as(u16, 18), p1.w);

    // Opposite corner clamps when float is narrow so it never touches title pill.
    const p2 = computeSlotPlacement(10, 24, .bottomleft, 20, .bottomright, 24, 10).?;
    try std.testing.expectEqual(@as(u16, 10), p2.x);
    try std.testing.expectEqual(@as(u16, 13), p2.w);

    // Same corner places adjacent to the title pill with a 1-cell gap.
    const p3 = computeSlotPlacement(10, 60, .bottomright, 12, .bottomright, 55, 15).?;
    try std.testing.expectEqual(@as(u16, 42), p3.x);
    try std.testing.expectEqual(@as(u16, 12), p3.w);

    // Top edge is completely independent of bottom title.
    const p4 = computeSlotPlacement(10, 60, .topright, 20, .bottomright, 55, 15).?;
    try std.testing.expectEqual(@as(u16, 50), p4.x);
    try std.testing.expectEqual(@as(u16, 20), p4.w);
}

test "shouldEvalForChip filters subfloat modes" {
    try std.testing.expect(shouldEvalForChip(.inherit, 0));
    try std.testing.expect(shouldEvalForChip(.inherit, 2));
    try std.testing.expect(shouldEvalForChip(.own, 0));
    try std.testing.expect(shouldEvalForChip(.own, 1));
    try std.testing.expect(!shouldEvalForChip(.only, 0));
    try std.testing.expect(shouldEvalForChip(.only, 1));
    try std.testing.expect(!shouldEvalForChip(.{ .index = 1 }, 0));
    try std.testing.expect(shouldEvalForChip(.{ .index = 1 }, 1));
    try std.testing.expect(!shouldEvalForChip(.{ .index = 1 }, 2));
    try std.testing.expect(shouldEvalForChip(.{ .index = 0 }, 0));
    try std.testing.expect(!shouldEvalForChip(.{ .index = 0 }, 1));
}
