const std = @import("std");
const posix = std.posix;
const core = @import("core");

const State = @import("state.zig").State;
const keybinds = @import("keybinds.zig");
const keybinds_actions = @import("keybinds_actions.zig");

const GestureBind = core.Config.GestureBind;
const GestureLayer = core.Config.GestureLayer;
const LayerPushArgs = core.Config.LayerPushArgs;

pub const ParsedEvent = struct {
    id: []const u8 = "",
    kind: []const u8 = "",
    key: []const u8 = "",
    subkey: []const u8 = "",
    layer: []const u8 = "",
    label: []const u8 = "",
    reason: []const u8 = "",
    taps: u8 = 0,
    held_ms: u32 = 0,
    stage: i32 = -1,
};

pub const GestureSyncState = struct {
    allocator: std.mem.Allocator,
    needs_full_sync: bool = true,
    enabled_cache: std.ArrayList(bool) = .empty,
    last_when_check_ms: i64 = 0,
    last_focus_sig: u64 = 0,
    active_layer_buf: [64]u8 = undefined,
    active_layer_len: u8 = 0,
    partial_osc: std.ArrayList(u8) = .empty,

    pub fn init(allocator: std.mem.Allocator) GestureSyncState {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *GestureSyncState) void {
        self.enabled_cache.deinit(self.allocator);
        self.partial_osc.deinit(self.allocator);
    }

    pub fn markDirty(self: *GestureSyncState) void {
        self.needs_full_sync = true;
    }

    pub fn activeLayer(self: *const GestureSyncState) []const u8 {
        return self.active_layer_buf[0..self.active_layer_len];
    }

    fn setActiveLayer(self: *GestureSyncState, name: []const u8) void {
        const n = @min(name.len, self.active_layer_buf.len);
        if (n > 0) @memcpy(self.active_layer_buf[0..n], name[0..n]);
        self.active_layer_len = @intCast(n);
    }

    pub fn clearAll(self: *GestureSyncState, writer: anytype, has_44700: bool) void {
        self.setActiveLayer("");
        self.needs_full_sync = true;
        if (!has_44700) return;
        writer.writeAll("\x1b]44700;clear;prefix=hexe.\x1b\\") catch {};
    }

    pub fn syncTick(self: *GestureSyncState, state: *State, now_ms: i64) void {
        if (!state.outer_ext_caps.has_44700) return;
        const cfg = &state.config.input;
        if (cfg.gestures.len == 0 and cfg.layers.len == 0) {
            if (self.needs_full_sync) {
                self.needs_full_sync = false;
                writeStdout("\x1b]44700;clear;prefix=hexe.\x1b\\");
            }
            return;
        }

        if (self.needs_full_sync) {
            self.syncAll(state, now_ms);
            return;
        }

        var has_cond = false;
        for (cfg.gestures) |g| {
            if (g.when != null) {
                has_cond = true;
                break;
            }
        }
        if (!has_cond) return;

        const sig = computeFocusSig(state);
        if (sig == self.last_focus_sig and (now_ms - self.last_when_check_ms) < 150) return;
        self.last_focus_sig = sig;
        self.last_when_check_ms = now_ms;
        self.syncWhenDiffs(state);
    }

    fn syncAll(self: *GestureSyncState, state: *State, now_ms: i64) void {
        const cfg = &state.config.input;
        self.needs_full_sync = false;
        self.last_when_check_ms = now_ms;
        self.last_focus_sig = computeFocusSig(state);

        self.enabled_cache.clearRetainingCapacity();
        self.enabled_cache.ensureTotalCapacity(self.allocator, cfg.gestures.len) catch {};

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.allocator);

        out.appendSlice(self.allocator, "\x1b]44700;clear;prefix=hexe.\x1b\\") catch return;

        for (cfg.layers) |ly| {
            appendLayerOsc(&out, self.allocator, ly) catch continue;
        }
        for (cfg.gestures) |g| {
            const en = if (g.when != null) keybinds.evalWhen(state, g.when) else true;
            self.enabled_cache.append(self.allocator, en) catch {};
            appendBindOsc(&out, self.allocator, g, en) catch continue;
        }

        if (out.items.len > 0) writeStdout(out.items);
    }

    fn syncWhenDiffs(self: *GestureSyncState, state: *State) void {
        const cfg = &state.config.input;
        if (self.enabled_cache.items.len != cfg.gestures.len) {
            self.needs_full_sync = true;
            return;
        }

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.allocator);

        for (cfg.gestures, 0..) |g, i| {
            if (g.when == null) continue;
            const en = keybinds.evalWhen(state, g.when);
            if (en != self.enabled_cache.items[i]) {
                self.enabled_cache.items[i] = en;
                out.appendSlice(self.allocator, "\x1b]44700;enable;id=") catch continue;
                appendEscaped(&out, self.allocator, g.id) catch continue;
                out.appendSlice(self.allocator, if (en) ";val=1\x1b\\" else ";val=0\x1b\\") catch continue;
            }
        }

        if (out.items.len > 0) writeStdout(out.items);
    }

    pub fn handleEvent(self: *GestureSyncState, state: *State, body: []const u8) void {
        const ev = parseEventBody(body) orelse return;
        const cfg = &state.config.input;

        if (std.mem.eql(u8, ev.kind, "layer_enter")) {
            self.setActiveLayer(ev.layer);
            for (cfg.layers) |ly| {
                if (std.mem.eql(u8, ly.name, ev.layer)) {
                    if (ly.on_enter) |cb| _ = keybinds_actions.dispatchAction(state, .{ .lua = cb });
                    break;
                }
            }
            state.needs_render = true;
            return;
        }
        if (std.mem.eql(u8, ev.kind, "layer_exit")) {
            if (std.mem.eql(u8, self.activeLayer(), ev.layer)) self.setActiveLayer("");
            for (cfg.layers) |ly| {
                if (std.mem.eql(u8, ly.name, ev.layer)) {
                    if (ly.on_exit) |cb| _ = keybinds_actions.dispatchAction(state, .{ .lua = cb });
                    break;
                }
            }
            state.needs_render = true;
            return;
        }
        if (std.mem.eql(u8, ev.kind, "layer_key")) {
            for (cfg.layers) |ly| {
                if (!std.mem.eql(u8, ly.name, ev.layer)) continue;
                for (ly.keys) |lk| {
                    if (std.ascii.eqlIgnoreCase(lk.key, ev.key)) {
                        if (lk.action) |act| _ = keybinds_actions.dispatchAction(state, act);
                        return;
                    }
                }
                return;
            }
            return;
        }

        for (cfg.gestures) |g| {
            if (!std.mem.eql(u8, g.id, ev.id)) continue;
            if (g.when != null and !keybinds.evalWhen(state, g.when)) return;

            if (std.mem.eql(u8, ev.kind, "arm")) {
                if (g.on_arm) |cb| _ = keybinds_actions.dispatchAction(state, .{ .lua = cb });
                return;
            }
            if (std.mem.eql(u8, ev.kind, "progress")) {
                if (g.on_progress) |cb| _ = keybinds_actions.dispatchAction(state, .{ .lua = cb });
                return;
            }
            if (std.mem.eql(u8, ev.kind, "cancel")) {
                if (g.on_cancel) |cb| _ = keybinds_actions.dispatchAction(state, .{ .lua = cb });
                return;
            }
            if (std.mem.eql(u8, ev.kind, "subkey")) {
                for (g.subkeys) |sk| {
                    if (std.ascii.eqlIgnoreCase(sk.key, ev.subkey)) {
                        _ = keybinds_actions.dispatchAction(state, sk.action);
                        return;
                    }
                }
                if (g.action) |act| _ = keybinds_actions.dispatchAction(state, act);
                return;
            }
            if (std.mem.eql(u8, ev.kind, "stage")) {
                if (ev.stage >= 0 and @as(usize, @intCast(ev.stage)) < g.stages.len) {
                    if (g.stages[@intCast(ev.stage)].action) |act| {
                        _ = keybinds_actions.dispatchAction(state, act);
                        return;
                    }
                }
                if (g.action) |act| _ = keybinds_actions.dispatchAction(state, act);
                return;
            }
            if (std.mem.eql(u8, ev.kind, "hold")) {
                const tc: u8 = if (ev.taps > 0) ev.taps else 1;
                for (g.taps) |ts| {
                    if (ts.tap_count == tc) {
                        if (ts.hold_action) |act| {
                            _ = keybinds_actions.dispatchAction(state, act);
                            return;
                        }
                    }
                }
                if (g.action) |act| _ = keybinds_actions.dispatchAction(state, act);
                return;
            }
            // tap | combo | sequence
            const tc: u8 = if (ev.taps > 0) ev.taps else 1;
            for (g.taps) |ts| {
                if (ts.tap_count == tc) {
                    if (ts.tap_action) |act| {
                        _ = keybinds_actions.dispatchAction(state, act);
                        return;
                    }
                }
            }
            if (g.action) |act| _ = keybinds_actions.dispatchAction(state, act);
            return;
        }
    }
};

pub fn sendLayerPush(state: *State, args: LayerPushArgs) void {
    if (!state.outer_ext_caps.has_44700) return;
    var buf: [256]u8 = undefined;
    const msg = if (args.timeout_ms > 0)
        std.fmt.bufPrint(&buf, "\x1b]44700;push;layer={s};mode={s};timeout={d}\x1b\\", .{ args.name, args.mode, args.timeout_ms }) catch return
    else
        std.fmt.bufPrint(&buf, "\x1b]44700;push;layer={s};mode={s}\x1b\\", .{ args.name, args.mode }) catch return;
    writeStdout(msg);
}

pub fn sendLayerPop(state: *State) void {
    if (!state.outer_ext_caps.has_44700) return;
    writeStdout("\x1b]44700;pop\x1b\\");
}

pub fn sendLayerClear(state: *State) void {
    if (!state.outer_ext_caps.has_44700) return;
    writeStdout("\x1b]44700;clear_layers\x1b\\");
}

fn writeStdout(bytes: []const u8) void {
    var wrote: usize = 0;
    while (wrote < bytes.len) {
        const n = core.compat.writeFd(posix.STDOUT_FILENO, bytes[wrote..]) catch return;
        if (n == 0) return;
        wrote += n;
    }
}

fn computeFocusSig(state: *State) u64 {
    var h = std.hash.Wyhash.init(0);
    const tab_idx = state.activeTabIndex();
    h.update(std.mem.asBytes(&tab_idx));
    const fl_idx = state.activeFloatingIndex() orelse std.math.maxInt(usize);
    h.update(std.mem.asBytes(&fl_idx));
    if (keybinds.keyTargetPane(state)) |pane| {
        h.update(&pane.uuid);
        const alt: u8 = if (pane.vt.inAltScreen()) 1 else 0;
        h.update(&[_]u8{alt});
        const blk: u8 = if (pane.popups.isBlocked()) 1 else 0;
        h.update(&[_]u8{blk});
    }
    return h.final();
}

pub fn appendEscaped(out: *std.ArrayList(u8), alloc: std.mem.Allocator, raw: []const u8) !void {
    for (raw) |c| {
        if (c == ';') {
            try out.appendSlice(alloc, "%3B");
        } else if (c == '%') {
            try out.appendSlice(alloc, "%25");
        } else {
            try out.append(alloc, c);
        }
    }
}

pub fn appendLayerOsc(out: *std.ArrayList(u8), alloc: std.mem.Allocator, ly: GestureLayer) !void {
    try out.appendSlice(alloc, "\x1b]44700;layer;name=");
    try appendEscaped(out, alloc, ly.name);
    try out.appendSlice(alloc, if (ly.transparent) ";transparent=1" else ";transparent=0");
    if (ly.timeout_ms > 0) {
        var nb: [32]u8 = undefined;
        const s = std.fmt.bufPrint(&nb, ";timeout={d}", .{ly.timeout_ms}) catch "";
        try out.appendSlice(alloc, s);
    }
    if (ly.keys.len > 0) {
        try out.appendSlice(alloc, ";keys=");
        for (ly.keys, 0..) |lk, i| {
            if (i > 0) try out.append(alloc, ',');
            try appendEscaped(out, alloc, lk.key);
            if (lk.exit_layer) try out.appendSlice(alloc, ":exit");
        }
    }
    try out.appendSlice(alloc, "\x1b\\");
}

pub fn appendBindOsc(out: *std.ArrayList(u8), alloc: std.mem.Allocator, g: GestureBind, enabled: bool) !void {
    try out.appendSlice(alloc, "\x1b]44700;bind;id=");
    try appendEscaped(out, alloc, g.id);
    if (g.dsl) |d| {
        try out.appendSlice(alloc, ";dsl=");
        try appendEscaped(out, alloc, d);
    } else if (g.key) |k| {
        try out.appendSlice(alloc, ";key=");
        try appendEscaped(out, alloc, k);
    }
    if (g.layer) |l| {
        try out.appendSlice(alloc, ";layer=");
        try appendEscaped(out, alloc, l);
    }
    if (g.flavor) |f| {
        try out.appendSlice(alloc, ";flavor=");
        try appendEscaped(out, alloc, f);
    }
    var nb: [48]u8 = undefined;
    if (g.tap_window_ms) |v| try out.appendSlice(alloc, std.fmt.bufPrint(&nb, ";tap_window={d}", .{v}) catch "");
    if (g.combo_window_ms) |v| try out.appendSlice(alloc, std.fmt.bufPrint(&nb, ";combo_window={d}", .{v}) catch "");
    if (g.quick_tap_ms) |v| try out.appendSlice(alloc, std.fmt.bufPrint(&nb, ";quick_tap={d}", .{v}) catch "");
    if (g.prior_idle_ms) |v| try out.appendSlice(alloc, std.fmt.bufPrint(&nb, ";prior_idle={d}", .{v}) catch "");
    if (g.seq_timeout_ms) |v| try out.appendSlice(alloc, std.fmt.bufPrint(&nb, ";seq_timeout={d}", .{v}) catch "");
    if (g.progress_interval_ms) |v| try out.appendSlice(alloc, std.fmt.bufPrint(&nb, ";progress={d}", .{v}) catch "");
    if (g.defer_key) |v| try out.appendSlice(alloc, if (v) ";defer=1" else ";defer=0");
    if (g.physical) |v| try out.appendSlice(alloc, if (v) ";physical=1" else ";physical=0");
    if (g.multi_subkey) |v| try out.appendSlice(alloc, if (v) ";multi_subkey=1" else ";multi_subkey=0");
    if (g.stage_highest_on_release) |v| try out.appendSlice(alloc, if (v) ";stage_highest=1" else ";stage_highest=0");
    if (g.fallback_swallow) |v| try out.appendSlice(alloc, if (v) ";fallback_swallow=1" else ";fallback_swallow=0");

    if (g.taps.len > 0) {
        try out.appendSlice(alloc, ";taps=");
        var first = true;
        for (g.taps) |ts| {
            if (ts.tap_passthrough or ts.tap_action != null or ts.tap_layer != null) {
                if (!first) try out.append(alloc, ',');
                first = false;
                try out.appendSlice(alloc, std.fmt.bufPrint(&nb, "{d}:", .{ts.tap_count}) catch "");
                if (ts.tap_layer) |tl| {
                    try out.appendSlice(alloc, "layer=");
                    try appendEscaped(out, alloc, tl);
                    if (ts.tap_layer_mode) |lm| {
                        try out.append(alloc, ':');
                        try appendEscaped(out, alloc, lm);
                    }
                } else if (ts.tap_passthrough) {
                    try out.appendSlice(alloc, "pass");
                } else {
                    try out.appendSlice(alloc, "ev");
                }
            }
            if (ts.hold_ms > 0) {
                if (!first) try out.append(alloc, ',');
                first = false;
                try out.appendSlice(alloc, std.fmt.bufPrint(&nb, "{d}+hold({d}ms)", .{ ts.tap_count, ts.hold_ms }) catch "");
                if (ts.hold_on_release) try out.appendSlice(alloc, "+release");
                if (ts.hold_arm) try out.appendSlice(alloc, "+arm");
                if (ts.hold_layer) |hl| {
                    try out.appendSlice(alloc, "+layer=");
                    try appendEscaped(out, alloc, hl);
                }
                if (ts.hold_mod) |hm| {
                    try out.appendSlice(alloc, "+mod=");
                    try appendEscaped(out, alloc, hm);
                }
            }
        }
    }

    if (g.stages.len > 0) {
        try out.appendSlice(alloc, ";stages=");
        for (g.stages, 0..) |st, i| {
            if (i > 0) try out.append(alloc, ',');
            try out.appendSlice(alloc, std.fmt.bufPrint(&nb, "{d}ms", .{st.ms}) catch "");
            if (st.arm) try out.appendSlice(alloc, ":arm");
            if (st.label) |lbl| {
                try out.append(alloc, ':');
                try appendEscaped(out, alloc, lbl);
            }
        }
    }

    if (g.subkeys.len > 0) {
        try out.appendSlice(alloc, ";subkeys=");
        for (g.subkeys, 0..) |sk, i| {
            if (i > 0) try out.append(alloc, ',');
            try appendEscaped(out, alloc, sk.key);
        }
    }

    try out.appendSlice(alloc, if (enabled) ";scope=alt;enabled=1\x1b\\" else ";scope=alt;enabled=0\x1b\\");
}

pub fn parseEventBody(body: []const u8) ?ParsedEvent {
    const pfx = "44700;ev;";
    if (!std.mem.startsWith(u8, body, pfx)) return null;
    var ev: ParsedEvent = .{};
    var it = std.mem.splitScalar(u8, body[pfx.len..], ';');
    while (it.next()) |tok| {
        const eq = std.mem.indexOfScalar(u8, tok, '=') orelse continue;
        const k = tok[0..eq];
        const v = tok[eq + 1 ..];
        if (std.mem.eql(u8, k, "id")) {
            ev.id = v;
        } else if (std.mem.eql(u8, k, "kind")) {
            ev.kind = v;
        } else if (std.mem.eql(u8, k, "key")) {
            ev.key = v;
        } else if (std.mem.eql(u8, k, "subkey")) {
            ev.subkey = v;
        } else if (std.mem.eql(u8, k, "layer")) {
            ev.layer = v;
        } else if (std.mem.eql(u8, k, "label")) {
            ev.label = v;
        } else if (std.mem.eql(u8, k, "reason")) {
            ev.reason = v;
        } else if (std.mem.eql(u8, k, "taps")) {
            ev.taps = std.fmt.parseInt(u8, v, 10) catch 0;
        } else if (std.mem.eql(u8, k, "held")) {
            ev.held_ms = std.fmt.parseInt(u32, v, 10) catch 0;
        } else if (std.mem.eql(u8, k, "stage")) {
            ev.stage = std.fmt.parseInt(i32, v, 10) catch -1;
        }
    }
    if (ev.id.len == 0 or ev.kind.len == 0) return null;
    return ev;
}

test "appendBindOsc encodes DSL and structured multi-tap/stage/subkey gestures" {
    const alloc = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    const g1: GestureBind = .{
        .id = "hexe.bs",
        .dsl = "2x:\\",
        .tap_window_ms = 180,
        .prior_idle_ms = 120,
        .defer_key = true,
    };
    try appendBindOsc(&out, alloc, g1, true);
    try std.testing.expectEqualStrings(
        "\x1b]44700;bind;id=hexe.bs;dsl=2x:\\;tap_window=180;prior_idle=120;defer=1;scope=alt;enabled=1\x1b\\",
        out.items,
    );

    out.clearRetainingCapacity();
    const g2: GestureBind = .{
        .id = "hexe.space",
        .key = "space",
        .taps = &.{
            .{ .tap_count = 1, .tap_passthrough = true, .hold_ms = 250, .hold_arm = true },
            .{ .tap_count = 2, .tap_action = .pane_zoom, .hold_ms = 400, .hold_action = .tab_new },
        },
        .stages = &.{.{ .ms = 200, .label = "preview" }, .{ .ms = 500, .arm = true, .label = "ready" }},
        .subkeys = &.{ .{ .key = "h", .action = .{ .focus_move = .left } }, .{ .key = "wheel_up", .action = .tab_prev } },
    };
    try appendBindOsc(&out, alloc, g2, false);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "taps=1:pass,1+hold(250ms)+arm,2:ev,2+hold(400ms)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "stages=200ms:preview,500ms:arm:ready") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "subkeys=h,wheel_up") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, ";scope=alt;enabled=0\x1b\\") != null);
}

test "parseEventBody parses tap, subkey, stage, and layer events" {
    const e1 = parseEventBody("44700;ev;id=hexe.bs;kind=tap;key=backslash;taps=2").?;
    try std.testing.expectEqualStrings("hexe.bs", e1.id);
    try std.testing.expectEqualStrings("tap", e1.kind);
    try std.testing.expectEqual(@as(u8, 2), e1.taps);

    const e2 = parseEventBody("44700;ev;id=hexe.space;kind=subkey;key=space;subkey=wheel_up;held=310").?;
    try std.testing.expectEqualStrings("subkey", e2.kind);
    try std.testing.expectEqualStrings("wheel_up", e2.subkey);
    try std.testing.expectEqual(@as(u32, 310), e2.held_ms);

    const e3 = parseEventBody("44700;ev;id=resize;kind=layer_key;layer=resize;key=h").?;
    try std.testing.expectEqualStrings("layer_key", e3.kind);
    try std.testing.expectEqualStrings("resize", e3.layer);
    try std.testing.expectEqualStrings("h", e3.key);
}
