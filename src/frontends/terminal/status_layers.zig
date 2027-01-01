const std = @import("std");
const core = @import("core");
const regions = core.regions;
const style_mod = core.style;

inline fn hashFixedStr(h: *std.hash.Wyhash, s: *const regions.FixedStr) void {
    h.update(&[_]u8{s.len});
    h.update(s.slice());
}

inline fn hashOptU8(h: *std.hash.Wyhash, v: ?u8) void {
    h.update(&[_]u8{ if (v != null) 1 else 0, v orelse 0 });
}

inline fn hashOptI8(h: *std.hash.Wyhash, v: ?i8) void {
    h.update(&[_]u8{ if (v != null) 1 else 0, @bitCast(v orelse 0) });
}

inline fn hashOptU16(h: *std.hash.Wyhash, v: ?u16) void {
    h.update(&[_]u8{if (v != null) 1 else 0});
    const val: u16 = v orelse 0;
    h.update(std.mem.asBytes(&val));
}

fn hashUikitOverrides(h: *std.hash.Wyhash, u: *const regions.UikitOverrides) void {
    hashFixedStr(h, &u.role);
    hashFixedStr(h, &u.decor);
    hashFixedStr(h, &u.bg);
    hashOptU8(h, u.panel_a);
    hashOptU8(h, u.blur);
    hashFixedStr(h, &u.border);
    hashOptU8(h, u.border_a);
    hashOptU8(h, u.border_w);
    hashOptU16(h, u.radius);
    hashOptU8(h, u.pad_x);
    hashOptU8(h, u.pad_y);
    hashOptU8(h, u.shadow);
    hashOptU8(h, u.shadow_a);
}

fn hashLayerChrome(h: *std.hash.Wyhash, c: *const regions.LayerChrome) void {
    hashFixedStr(h, &c.name);
    h.update(std.mem.asBytes(&c.z));
    h.update(&[_]u8{ if (c.pin) 1 else 0, if (c.shader_animate) 1 else 0 });
    hashOptU8(h, c.panel_a);
    hashOptU8(h, c.backdrop_blur);
    hashOptU8(h, c.border_a);
    hashOptU8(h, c.border_w);
    hashOptU8(h, c.pad_x);
    hashOptU8(h, c.pad_y);
    hashOptU8(h, c.shadow);
    hashOptI8(h, c.shadow_dx);
    hashOptI8(h, c.shadow_dy);
    hashOptU8(h, c.shadow_a);
    hashOptU16(h, c.radius);
    h.update(std.mem.asBytes(&c.anim_dur_ms));
    hashFixedStr(h, &c.panel_bg);
    hashFixedStr(h, &c.panel_bg2);
    hashFixedStr(h, &c.panel_grad);
    hashFixedStr(h, &c.border);
    hashFixedStr(h, &c.shadow_rgb);
    hashFixedStr(h, &c.blend);
    hashFixedStr(h, &c.shader_path);
    hashFixedStr(h, &c.anim_ease);
    hashUikitOverrides(h, &c.uikit);
}

fn mergeFallbackChrome(explicit: regions.LayerChrome, fallback: regions.LayerChrome) regions.LayerChrome {
    var out = fallback;
    if (explicit.name.len > 0) out.name = explicit.name;
    if (explicit.z != 40) out.z = explicit.z;
    out.pin = explicit.pin;
    if (explicit.panel_bg.len > 0) out.panel_bg = explicit.panel_bg;
    if (explicit.panel_bg2.len > 0) out.panel_bg2 = explicit.panel_bg2;
    if (explicit.panel_grad.len > 0) out.panel_grad = explicit.panel_grad;
    if (explicit.panel_a != null) out.panel_a = explicit.panel_a;
    if (explicit.backdrop_blur != null) out.backdrop_blur = explicit.backdrop_blur;
    if (explicit.border.len > 0) out.border = explicit.border;
    if (explicit.border_a != null) out.border_a = explicit.border_a;
    if (explicit.border_w != null) out.border_w = explicit.border_w;
    if (explicit.radius != null) out.radius = explicit.radius;
    if (explicit.pad_x != null) out.pad_x = explicit.pad_x;
    if (explicit.pad_y != null) out.pad_y = explicit.pad_y;
    if (explicit.shadow != null) out.shadow = explicit.shadow;
    if (explicit.shadow_dx != null) out.shadow_dx = explicit.shadow_dx;
    if (explicit.shadow_dy != null) out.shadow_dy = explicit.shadow_dy;
    if (explicit.shadow_rgb.len > 0) out.shadow_rgb = explicit.shadow_rgb;
    if (explicit.shadow_a != null) out.shadow_a = explicit.shadow_a;
    if (explicit.blend.len > 0) out.blend = explicit.blend;
    if (explicit.shader_path.len > 0) out.shader_path = explicit.shader_path;
    out.shader_animate = explicit.shader_animate;
    if (explicit.anim_dur_ms > 0) out.anim_dur_ms = explicit.anim_dur_ms;
    if (explicit.anim_ease.len > 0) out.anim_ease = explicit.anim_ease;
    out.uikit = explicit.uikit;
    return out;
}

fn writeUikitOverrides(writer: anytype, u: *const regions.UikitOverrides) !void {
    if (u.bg.len > 0) try writer.print(";bg={s}", .{u.bg.slice()});
    if (u.panel_a) |a| try writer.print(";panel_a={d}", .{a});
    if (u.blur) |b| try writer.print(";blur={d}", .{b});
    if (u.border.len > 0) try writer.print(";border={s}", .{u.border.slice()});
    if (u.border_a) |ba| try writer.print(";border_a={d}", .{ba});
    if (u.border_w) |bw| try writer.print(";border_w={d}", .{bw});
    if (u.radius) |r| try writer.print(";radius={d}", .{r});
    if (u.pad_x) |px| try writer.print(";pad_x={d}", .{px});
    if (u.pad_y) |py| try writer.print(";pad_y={d}", .{py});
    if (u.shadow) |sh| try writer.print(";shadow={d}", .{sh});
    if (u.shadow_a) |sa| try writer.print(";shadow_a={d}", .{sa});
    if (u.decor.len > 0) try writer.print(";decor={s}", .{u.decor.slice()});
}

fn hashPillChrome(h: *std.hash.Wyhash, p: *const regions.PillChrome) void {
    h.update(std.mem.asBytes(&p.x));
    h.update(std.mem.asBytes(&p.y));
    h.update(std.mem.asBytes(&p.width));
    h.update(std.mem.asBytes(&p.height));
    h.update(std.mem.asBytes(&p.r));
    h.update(&[_]u8{ p.a, p.sw, p.stroke_a });
    hashFixedStr(h, &p.fill);
    hashFixedStr(h, &p.fill2);
    hashFixedStr(h, &p.grad);
    hashFixedStr(h, &p.stroke);
}

/// Differential OSC 44200-44205 / 44300 emitter for hexe's frosted status bar,
/// floating pane cards/title pills, popups, and notifications.
pub const StatusLayerState = struct {
    allocator: std.mem.Allocator,
    painter_exec: ?[]const u8 = null,
    slots: [MAX_SLOTS]SlotState = @splat(.{}),
    float_ansi_scratch: std.ArrayList(u8) = .empty,
    float_row_scratch: std.ArrayList(u8) = .empty,
    last_tab: ?usize = null,
    suppress_anim: bool = false,
    float_pad_px: u8 = 0,
    stack_ctx: bool = false,

    pub const MAX_SLOTS: usize = 64;
    pub const MAX_DIFF_ROWS: usize = 256;

    pub const SlotState = struct {
        active: bool = false,
        pending: bool = false,
        dirty: bool = false,
        cfg_dirty: bool = true,
        cells_dirty: bool = true,
        delta_cells: bool = false,
        scroll_dy: i16 = 0,
        has_cells: bool = true,
        has_divider: bool = false,
        has_divider_row: bool = false,
        ba_auto: bool = false,
        cursor_vis: bool = false,
        cursor_x: u16 = 0,
        cursor_y: u16 = 0,
        cursor_shape: u8 = 0,
        last_hash: u64 = 0,
        last_vt_gen: u64 = 0,
        last_hc_gen: u64 = 0,
        last_kitty_gen: u64 = 0,
        last_kitty_hash: u64 = 0,
        last_kitty_caps: bool = false,
        has_kitty_on_layer: bool = false,
        pending_kitty: bool = false,
        had_selection: bool = false,
        was_scrolled: bool = false,
        was_overflow_top: bool = false,
        name: regions.FixedStr = .{},
        parent_name: regions.FixedStr = .{},
        parent_44200: bool = false,
        prev_parent_44200: bool = false,
        isolate: bool = false,
        prev_isolate: bool = false,
        parent_local_x: u16 = 0,
        parent_local_y: u16 = 0,
        x: u16 = 0,
        y: u16 = 0,
        y_px_off: i16 = 0,
        h_px_off: i16 = 0,
        y_off_is_pct: bool = false,
        ty_pct: i16 = 0,
        width: u16 = 0,
        height: u16 = 1,
        dimmed: bool = false,
        unfocused: bool = false,
        chrome: regions.LayerChrome = .{},
        uikit_chrome: regions.LayerChrome = .{},
        pills: [regions.MAX_PILLS]regions.PillChrome = undefined,
        pill_count: usize = 0,
        prev_pill_count: usize = 0,
        row_hashes: [MAX_DIFF_ROWS]u64 = @splat(0),
        ansi: std.ArrayList(u8) = .empty,
    };

    pub const PreparedFloatSlot = struct {
        slot: *SlotState,
        full_repaint: bool,
    };

    pub fn init(allocator: std.mem.Allocator) StatusLayerState {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *StatusLayerState) void {
        for (&self.slots) |*slot| {
            slot.ansi.deinit(self.allocator);
        }
        self.float_ansi_scratch.deinit(self.allocator);
        self.float_row_scratch.deinit(self.allocator);
    }

    /// Default glass chrome when `status.layer = "on"` and pixy did not attach a `layer` table.
    pub fn defaultChrome(name: []const u8) regions.LayerChrome {
        return .{
            .name = regions.FixedStr.fromSlice(name),
            .z = 40,
            .pin = true,
            .panel_bg = regions.FixedStr.fromSlice("bg+8"),
            .panel_bg2 = regions.FixedStr.fromSlice("bg+3"),
            .panel_grad = regions.FixedStr.fromSlice("v"),
            .panel_a = 76,
            .backdrop_blur = 14,
            .border = regions.FixedStr.fromSlice("fg"),
            .border_a = 18,
            .border_w = 1,
            .radius = 10,
            .pad_x = 4,
            .pad_y = 2,
            .shadow = 12,
            .shadow_dy = 3,
            .shadow_rgb = regions.FixedStr.fromSlice("#000000"),
            .shadow_a = 38,
        };
    }

    pub fn beginFrame(self: *StatusLayerState) void {
        self.suppress_anim = false;
        for (&self.slots) |*slot| {
            slot.pending = false;
        }
    }

    pub fn noteActiveTab(self: *StatusLayerState, active_tab: usize) void {
        if (self.last_tab) |prev| {
            if (prev != active_tab) self.suppress_anim = true;
        } else {
            self.suppress_anim = true;
        }
        self.last_tab = active_tab;
    }

    fn findOrAllocSlot(self: *StatusLayerState, name: []const u8) ?*SlotState {
        if (name.len == 0) return null;
        for (&self.slots) |*slot| {
            if (slot.active and std.mem.eql(u8, slot.name.slice(), name)) return slot;
        }
        for (&self.slots) |*slot| {
            if (slot.pending and std.mem.eql(u8, slot.name.slice(), name)) return slot;
        }
        for (&self.slots) |*slot| {
            if (!slot.active and !slot.pending) {
                slot.name = regions.FixedStr.fromSlice(name);
                slot.parent_name = .{};
                slot.parent_44200 = false;
                slot.prev_parent_44200 = false;
                slot.isolate = false;
                slot.prev_isolate = false;
                slot.parent_local_x = 0;
                slot.parent_local_y = 0;
                slot.y_px_off = 0;
                slot.h_px_off = 0;
                slot.y_off_is_pct = false;
                slot.ty_pct = 0;
                slot.has_divider = false;
                slot.has_divider_row = false;
                slot.was_overflow_top = false;
                slot.last_hash = 0;
                slot.last_kitty_gen = 0;
                slot.last_kitty_hash = 0;
                slot.last_kitty_caps = false;
                slot.has_kitty_on_layer = false;
                slot.pending_kitty = false;
                slot.prev_pill_count = 0;
                return slot;
            }
        }
        return null;
    }

    /// Stage the full-width status bar container underneath zone islands (`z = 38`).
    pub fn stageStatusBarBg(
        self: *StatusLayerState,
        x: u16,
        y: u16,
        width: u16,
        modal_dim: bool,
    ) void {
        if (width == 0) return;

        const name = regions.FixedStr.fromSlice("hexe.status");
        const slot = self.findOrAllocSlot("hexe.status") orelse return;
        var chrome = defaultChrome("hexe.status");
        chrome.z = 38;
        chrome.pad_x = 4;
        chrome.pad_y = 2;

        slot.name = name;
        slot.parent_name = .{};
        slot.parent_44200 = false;
        slot.isolate = false;
        slot.x = x;
        slot.y = y;
        slot.y_px_off = 0;
        slot.h_px_off = 0;
        slot.y_off_is_pct = false;
        slot.width = width;
        slot.height = 1;
        slot.has_cells = false;
        slot.has_divider = false;
        slot.ba_auto = false;
        slot.cursor_vis = false;
        slot.dimmed = modal_dim;
        slot.unfocused = false;
        slot.chrome = chrome;
        slot.uikit_chrome = .{};
        slot.pill_count = 0;
        slot.ansi.clearRetainingCapacity();

        var h = std.hash.Wyhash.init(0x51a7b9);
        h.update(slot.name.slice());
        h.update(std.mem.asBytes(&slot.x));
        h.update(std.mem.asBytes(&slot.y));
        h.update(std.mem.asBytes(&slot.width));
        h.update(std.mem.asBytes(&slot.height));
        h.update(std.mem.asBytes(&slot.has_cells));
        h.update(std.mem.asBytes(&slot.dimmed));
        hashLayerChrome(&h, &slot.chrome);
        const digest = h.final();

        slot.pending = true;
        if (!slot.active or digest != slot.last_hash) {
            slot.last_hash = digest;
            slot.cfg_dirty = true;
            slot.cells_dirty = false;
            slot.delta_cells = false;
            slot.dirty = true;
        }
    }

    pub fn stageSlot(
        self: *StatusLayerState,
        default_name: []const u8,
        x: u16,
        y: u16,
        width: u16,
        runs: []const regions.Run,
        chrome_opt: ?regions.LayerChrome,
        pills: []const regions.PillChrome,
        stale: bool,
        modal_dim: bool,
    ) void {
        if (width == 0) return;

        const fb = defaultChrome(default_name);
        var chrome = if (chrome_opt) |co| mergeFallbackChrome(co, fb) else fb;
        if (chrome.name.len == 0) chrome.name = regions.FixedStr.fromSlice(default_name);
        if (chrome.z < 30 or chrome.z > 49) chrome.z = 40;
        if (std.mem.startsWith(u8, chrome.name.slice(), "hexe.status.")) {
            chrome.z = 40;
            chrome.backdrop_blur = 0;
            chrome.shadow = 0;
            chrome.shadow_a = 0;
        }

        const slot = self.findOrAllocSlot(chrome.name.slice()) orelse return;
        slot.name = chrome.name;
        slot.parent_name = .{};
        slot.parent_44200 = false;
        slot.isolate = false;
        slot.x = x;
        slot.y = y;
        slot.y_px_off = 0;
        slot.h_px_off = 0;
        slot.y_off_is_pct = false;
        slot.width = width;
        slot.height = 1;
        slot.has_cells = true;
        slot.ba_auto = true;
        slot.cursor_vis = false;
        slot.dimmed = modal_dim;
        slot.unfocused = false;
        slot.chrome = chrome;
        slot.uikit_chrome = chrome_opt orelse .{};
        slot.pill_count = @min(pills.len, regions.MAX_PILLS);
        for (0..slot.pill_count) |pi| slot.pills[pi] = pills[pi];

        slot.ansi.clearRetainingCapacity();
        encodeRunsAnsi(self.allocator, &slot.ansi, runs, width, stale);

        var h = std.hash.Wyhash.init(0x51a705);
        h.update(slot.name.slice());
        h.update(std.mem.asBytes(&slot.x));
        h.update(std.mem.asBytes(&slot.y));
        h.update(std.mem.asBytes(&slot.width));
        h.update(std.mem.asBytes(&slot.height));
        h.update(std.mem.asBytes(&slot.has_cells));
        h.update(std.mem.asBytes(&slot.dimmed));
        hashLayerChrome(&h, &slot.chrome);
        hashLayerChrome(&h, &slot.uikit_chrome);
        for (slot.pills[0..slot.pill_count]) |*p| hashPillChrome(&h, p);
        h.update(slot.ansi.items);
        const digest = h.final();

        slot.pending = true;
        if (!slot.active or digest != slot.last_hash) {
            slot.last_hash = digest;
            slot.cfg_dirty = true;
            slot.cells_dirty = true;
            slot.delta_cells = false;
            slot.dirty = true;
        }
    }

    /// Stage a frosted rounded glass overlay card (`z = 28` active / `20` inactive) behind float text and above splits.
    pub fn stageFloatCard(
        self: *StatusLayerState,
        uuid: [32]u8,
        x: u16,
        y: u16,
        width: u16,
        height: u16,
        focused: bool,
    ) void {
        self.stageFloatCardEx(uuid, x, y, width, height, focused, null);
    }

    pub fn stageFloatCardEx(
        self: *StatusLayerState,
        uuid: [32]u8,
        x: u16,
        y: u16,
        width: u16,
        height: u16,
        focused: bool,
        chrome_opt: ?regions.LayerChrome,
    ) void {
        self.stageFloatCardWithZ(uuid, x, y, width, height, focused, null, chrome_opt);
    }

    pub fn stageFloatCardWithZ(
        self: *StatusLayerState,
        uuid: [32]u8,
        x: u16,
        y: u16,
        width: u16,
        height: u16,
        focused: bool,
        z_override: ?i32,
        chrome_opt: ?regions.LayerChrome,
    ) void {
        if (width == 0 or height == 0) return;

        var name_buf: [32]u8 = undefined;
        const lname = std.fmt.bufPrint(&name_buf, "hexe.float.{s}", .{uuid[0..6]}) catch "hexe.float";
        const slot = self.findOrAllocSlot(lname) orelse return;
        const name = regions.FixedStr.fromSlice(lname);

        const pad_x_def: u8 = if (self.float_pad_px > 0) self.float_pad_px else 16;
        const pad_y_def: u8 = if (self.float_pad_px > 0) self.float_pad_px else 10;
        const fb = regions.LayerChrome{
            .name = name,
            .z = z_override orelse if (focused) @as(i32, 28) else @as(i32, 20),
            .pin = true,
            .panel_bg = regions.FixedStr.fromSlice("bg"),
            .panel_bg2 = regions.FixedStr.fromSlice("bg"),
            .panel_grad = regions.FixedStr.fromSlice(""),
            .panel_a = if (focused) 70 else 58,
            .backdrop_blur = 16,
            .border = regions.FixedStr.fromSlice(if (focused) "p1" else "fg"),
            .border_a = if (focused) 60 else 20,
            .border_w = 1,
            .radius = 12,
            .pad_x = pad_x_def,
            .pad_y = pad_y_def,
            .shadow = 22,
            .shadow_dy = 6,
            .shadow_rgb = regions.FixedStr.fromSlice("#000000"),
            .shadow_a = if (focused) 52 else 34,
        };
        var chrome = if (chrome_opt) |co| mergeFallbackChrome(co, fb) else fb;
        if (z_override) |zo| chrome.z = zo;
        var uikit_chrome = chrome_opt orelse regions.LayerChrome{};
        if (self.float_pad_px > 0) {
            if (uikit_chrome.uikit.pad_x == null) uikit_chrome.uikit.pad_x = self.float_pad_px;
            if (uikit_chrome.uikit.pad_y == null) uikit_chrome.uikit.pad_y = self.float_pad_px;
        }

        slot.name = name;
        slot.parent_name = .{};
        slot.parent_44200 = false;
        slot.isolate = self.stack_ctx;
        slot.parent_local_x = 0;
        slot.parent_local_y = 0;
        slot.x = x;
        slot.y = y;
        slot.y_px_off = 0;
        slot.h_px_off = 0;
        slot.y_off_is_pct = false;
        slot.width = width;
        slot.height = height;
        slot.has_cells = false;
        slot.has_divider = false;
        slot.ba_auto = false;
        slot.cursor_vis = false;
        slot.dimmed = false;
        slot.unfocused = !focused;
        slot.chrome = chrome;
        slot.uikit_chrome = uikit_chrome;
        slot.pill_count = 0;
        slot.ansi.clearRetainingCapacity();

        var h = std.hash.Wyhash.init(0xf10a7);
        h.update(slot.name.slice());
        h.update(&[_]u8{if (slot.isolate) 1 else 0});
        h.update(std.mem.asBytes(&slot.x));
        h.update(std.mem.asBytes(&slot.y));
        h.update(std.mem.asBytes(&slot.width));
        h.update(std.mem.asBytes(&slot.height));
        h.update(std.mem.asBytes(&slot.has_cells));
        h.update(std.mem.asBytes(&slot.unfocused));
        hashLayerChrome(&h, &slot.chrome);
        hashLayerChrome(&h, &slot.uikit_chrome);
        const digest = h.final();

        slot.pending = true;
        if (!slot.active or digest != slot.last_hash) {
            slot.last_hash = digest;
            slot.dirty = true;
        }
    }

    /// Prepare a float cell overlay slot (`z = 30` active / `22` inactive) for row-differential encoding.
    pub fn prepareFloatCells(
        self: *StatusLayerState,
        uuid: [32]u8,
        x: u16,
        y: u16,
        width: u16,
        height: u16,
    ) ?PreparedFloatSlot {
        if (width == 0 or height == 0) return null;
        var name_buf: [32]u8 = undefined;
        const lname = std.fmt.bufPrint(&name_buf, "hexe.fcells.{s}", .{uuid[0..6]}) catch "hexe.fcells";
        const slot = self.findOrAllocSlot(lname) orelse return null;
        var pbuf: [32]u8 = undefined;
        const pname = std.fmt.bufPrint(&pbuf, "hexe.float.{s}", .{uuid[0..6]}) catch "hexe.float";
        slot.parent_name = regions.FixedStr.fromSlice(pname);
        slot.parent_44200 = true;
        slot.parent_local_x = 0;
        slot.parent_local_y = 0;
        const geom_changed = !slot.active or slot.x != x or slot.y != y or slot.width != width or slot.height != height;
        const full_repaint = geom_changed or height > MAX_DIFF_ROWS;
        return .{ .slot = slot, .full_repaint = full_repaint };
    }

    /// Commit row-differential ANSI and cursor state for a prepared float cell slot.
    pub fn commitFloatCells(
        self: *StatusLayerState,
        prep: PreparedFloatSlot,
        x: u16,
        y: u16,
        width: u16,
        height: u16,
        focused: bool,
        ansi_bytes: []const u8,
        cells_changed: bool,
        cursor_vis: bool,
        cursor_x: u16,
        cursor_y: u16,
        cursor_shape: u8,
    ) void {
        self.commitFloatCellsEx(
            prep,
            x,
            y,
            width,
            height,
            focused,
            ansi_bytes,
            cells_changed,
            0,
            prep.full_repaint,
            cursor_vis,
            cursor_x,
            cursor_y,
            cursor_shape,
        );
    }

    /// Commit row-differential ANSI, optional scroll shift (`OSC 44202`), and cursor state.
    pub fn commitFloatCellsEx(
        self: *StatusLayerState,
        prep: PreparedFloatSlot,
        x: u16,
        y: u16,
        width: u16,
        height: u16,
        focused: bool,
        ansi_bytes: []const u8,
        cells_changed: bool,
        scroll_dy: i16,
        full_clear: bool,
        cursor_vis: bool,
        cursor_x: u16,
        cursor_y: u16,
        cursor_shape: u8,
    ) void {
        const slot = prep.slot;
        const want_z: i32 = if (self.stack_ctx) 2 else if (focused) 30 else 22;
        const cfg_changed = !slot.active or prep.full_repaint or
            slot.isolate != self.stack_ctx or
            slot.chrome.z != want_z or
            slot.cursor_vis != cursor_vis or
            (cursor_vis and (slot.cursor_x != cursor_x or slot.cursor_y != cursor_y or slot.cursor_shape != cursor_shape));

        slot.isolate = self.stack_ctx;
        slot.x = x;
        slot.y = y;
        slot.y_px_off = 0;
        slot.h_px_off = 0;
        slot.y_off_is_pct = false;
        slot.width = width;
        slot.height = height;
        slot.has_cells = true;
        slot.ba_auto = true;
        slot.cursor_vis = cursor_vis;
        slot.cursor_x = cursor_x;
        slot.cursor_y = cursor_y;
        slot.cursor_shape = cursor_shape;
        slot.dimmed = false;
        slot.unfocused = false;
        slot.pill_count = 0;
        slot.uikit_chrome = .{};
        slot.chrome = .{
            .name = slot.name,
            .z = want_z,
            .pin = true,
            .panel_a = 0,
            .backdrop_blur = 0,
            .border_a = 0,
            .border_w = 0,
            .radius = 0,
            .pad_x = 0,
            .pad_y = 0,
            .shadow = 0,
            .shadow_a = 0,
        };
        slot.pending = true;

        if (!cfg_changed and !cells_changed and scroll_dy == 0) {
            return;
        }
        slot.cfg_dirty = cfg_changed;
        slot.cells_dirty = prep.full_repaint or cells_changed or scroll_dy != 0;
        slot.delta_cells = !prep.full_repaint and !full_clear and (cells_changed or scroll_dy != 0);
        slot.scroll_dy = if (slot.delta_cells) scroll_dy else 0;
        if (slot.cells_dirty) {
            slot.ansi.clearRetainingCapacity();
            slot.ansi.appendSlice(self.allocator, ansi_bytes) catch return;
        }
        slot.dirty = true;
    }

    /// Stage a transparent cell overlay (`z = 30` active / `22` inactive) carrying a float pane's cells and cursor.
    pub fn stageFloatCells(
        self: *StatusLayerState,
        uuid: [32]u8,
        x: u16,
        y: u16,
        width: u16,
        height: u16,
        focused: bool,
        ansi_bytes: []const u8,
        cursor_vis: bool,
        cursor_x: u16,
        cursor_y: u16,
        cursor_shape: u8,
    ) void {
        if (width == 0 or height == 0) return;

        var name_buf: [32]u8 = undefined;
        const lname = std.fmt.bufPrint(&name_buf, "hexe.fcells.{s}", .{uuid[0..6]}) catch "hexe.fcells";
        const slot = self.findOrAllocSlot(lname) orelse return;
        const name = regions.FixedStr.fromSlice(lname);

        const chrome = regions.LayerChrome{
            .name = name,
            .z = if (self.stack_ctx) 2 else if (focused) 30 else 22,
            .pin = true,
            .panel_a = 0,
            .backdrop_blur = 0,
            .border_a = 0,
            .border_w = 0,
            .radius = 0,
            .pad_x = 0,
            .pad_y = 0,
            .shadow = 0,
            .shadow_a = 0,
        };

        var pbuf: [32]u8 = undefined;
        const pname = std.fmt.bufPrint(&pbuf, "hexe.float.{s}", .{uuid[0..6]}) catch "hexe.float";
        slot.name = name;
        slot.parent_name = regions.FixedStr.fromSlice(pname);
        slot.parent_44200 = true;
        slot.isolate = self.stack_ctx;
        slot.parent_local_x = 0;
        slot.parent_local_y = 0;
        slot.x = x;
        slot.y = y;
        slot.y_px_off = 0;
        slot.h_px_off = 0;
        slot.y_off_is_pct = false;
        slot.width = width;
        slot.height = height;
        slot.has_cells = true;
        slot.ba_auto = true;
        slot.cursor_vis = cursor_vis;
        slot.cursor_x = cursor_x;
        slot.cursor_y = cursor_y;
        slot.cursor_shape = cursor_shape;
        slot.dimmed = false;
        slot.unfocused = false;
        slot.chrome = chrome;
        slot.uikit_chrome = .{};
        slot.pill_count = 0;
        slot.ansi.clearRetainingCapacity();
        slot.ansi.appendSlice(self.allocator, ansi_bytes) catch return;

        var h = std.hash.Wyhash.init(0xfce115);
        h.update(slot.name.slice());
        h.update(&[_]u8{if (slot.isolate) 1 else 0});
        h.update(std.mem.asBytes(&slot.x));
        h.update(std.mem.asBytes(&slot.y));
        h.update(std.mem.asBytes(&slot.width));
        h.update(std.mem.asBytes(&slot.height));
        h.update(std.mem.asBytes(&slot.cursor_vis));
        h.update(std.mem.asBytes(&slot.cursor_x));
        h.update(std.mem.asBytes(&slot.cursor_y));
        h.update(std.mem.asBytes(&slot.cursor_shape));
        hashLayerChrome(&h, &slot.chrome);
        h.update(slot.ansi.items);
        const digest = h.final();

        slot.pending = true;
        if (!slot.active or digest != slot.last_hash) {
            slot.last_hash = digest;
            slot.cfg_dirty = true;
            slot.cells_dirty = true;
            slot.delta_cells = false;
            slot.dirty = true;
        }
    }

    /// Stage a frosted rounded glass overlay (`z = 34..35` float titles, `z = 50` popups, `z = 55` notifications)
    /// with pre-encoded local ANSI content (`local=1;clip=1;pin=1`) and optional OSC 44300 pills.
    pub fn stageOverlayCard(
        self: *StatusLayerState,
        name_slice: []const u8,
        z: i32,
        x: u16,
        y: u16,
        width: u16,
        height: u16,
        border_tok: []const u8,
        border_a: u8,
        panel_bg: []const u8,
        panel_bg2: []const u8,
        panel_a: u8,
        blur: u8,
        radius: u8,
        pad_x: u8,
        pad_y: u8,
        ansi_bytes: []const u8,
        pills: []const regions.PillChrome,
    ) void {
        self.stageOverlayCardEx(name_slice, z, x, y, width, height, border_tok, border_a, panel_bg, panel_bg2, panel_a, blur, radius, pad_x, pad_y, false, ansi_bytes, pills);
    }

    pub fn stageOverlayCardWithChrome(
        self: *StatusLayerState,
        name_slice: []const u8,
        parent_slice: []const u8,
        z: i32,
        x: u16,
        y: u16,
        width: u16,
        height: u16,
        border_tok: []const u8,
        border_a: u8,
        panel_bg: []const u8,
        panel_bg2: []const u8,
        panel_a: u8,
        blur: u8,
        radius: u8,
        pad_x: u8,
        pad_y: u8,
        unfocused: bool,
        ansi_bytes: []const u8,
        pills: []const regions.PillChrome,
        chrome_opt: ?regions.LayerChrome,
    ) void {
        self.stageOverlayCardAligned(name_slice, parent_slice, false, 0, 0, z, x, y, 0, 0, width, height, border_tok, border_a, panel_bg, panel_bg2, panel_a, blur, radius, pad_x, pad_y, unfocused, ansi_bytes, pills, chrome_opt);
    }

    fn stageOverlayCardAligned(
        self: *StatusLayerState,
        name_slice: []const u8,
        parent_slice: []const u8,
        parent_44200: bool,
        local_x: u16,
        local_y: u16,
        z: i32,
        x: u16,
        y: u16,
        y_px_off: i16,
        ty_pct: i16,
        width: u16,
        height: u16,
        border_tok: []const u8,
        border_a: u8,
        panel_bg: []const u8,
        panel_bg2: []const u8,
        panel_a: u8,
        blur: u8,
        radius: u8,
        pad_x: u8,
        pad_y: u8,
        unfocused: bool,
        ansi_bytes: []const u8,
        pills: []const regions.PillChrome,
        chrome_opt: ?regions.LayerChrome,
    ) void {
        if (width == 0 or height == 0) return;
        const slot = self.findOrAllocSlot(name_slice) orelse return;
        const name = regions.FixedStr.fromSlice(name_slice);

        const fb = regions.LayerChrome{
            .name = name,
            .z = z,
            .pin = true,
            .panel_bg = regions.FixedStr.fromSlice(panel_bg),
            .panel_bg2 = regions.FixedStr.fromSlice(panel_bg2),
            .panel_grad = regions.FixedStr.fromSlice("v"),
            .panel_a = panel_a,
            .backdrop_blur = blur,
            .border = regions.FixedStr.fromSlice(border_tok),
            .border_a = border_a,
            .border_w = 1,
            .radius = radius,
            .pad_x = pad_x,
            .pad_y = pad_y,
            .shadow = 18,
            .shadow_dy = 4,
            .shadow_rgb = regions.FixedStr.fromSlice("#000000"),
            .shadow_a = 44,
        };
        var chrome = if (chrome_opt) |co| mergeFallbackChrome(co, fb) else fb;
        if (parent_44200) chrome.z = z;

        slot.name = name;
        slot.parent_name = regions.FixedStr.fromSlice(parent_slice);
        slot.parent_44200 = parent_44200 and parent_slice.len > 0;
        slot.isolate = false;
        slot.parent_local_x = local_x;
        slot.parent_local_y = local_y;
        slot.x = x;
        slot.y = y;
        slot.y_px_off = y_px_off;
        slot.ty_pct = ty_pct;
        slot.width = width;
        slot.height = height;
        slot.has_cells = true;
        slot.ba_auto = true;
        slot.cursor_vis = false;
        slot.dimmed = false;
        slot.unfocused = unfocused;
        slot.chrome = chrome;
        slot.uikit_chrome = chrome_opt orelse .{};
        slot.pill_count = @min(pills.len, regions.MAX_PILLS);
        for (0..slot.pill_count) |pi| slot.pills[pi] = pills[pi];
        slot.ansi.clearRetainingCapacity();
        slot.ansi.appendSlice(self.allocator, ansi_bytes) catch return;

        var h = std.hash.Wyhash.init(0x90909);
        h.update(slot.name.slice());
        h.update(slot.parent_name.slice());
        h.update(&[_]u8{if (slot.parent_44200) 1 else 0});
        h.update(std.mem.asBytes(&slot.parent_local_x));
        h.update(std.mem.asBytes(&slot.parent_local_y));
        h.update(std.mem.asBytes(&slot.x));
        h.update(std.mem.asBytes(&slot.y));
        h.update(std.mem.asBytes(&slot.y_px_off));
        h.update(std.mem.asBytes(&slot.ty_pct));
        h.update(std.mem.asBytes(&slot.width));
        h.update(std.mem.asBytes(&slot.height));
        h.update(std.mem.asBytes(&slot.unfocused));
        hashLayerChrome(&h, &slot.chrome);
        hashLayerChrome(&h, &slot.uikit_chrome);
        for (slot.pills[0..slot.pill_count]) |*p| hashPillChrome(&h, p);
        h.update(slot.ansi.items);
        const digest = h.final();

        slot.pending = true;
        if (!slot.active or digest != slot.last_hash) {
            slot.last_hash = digest;
            slot.cfg_dirty = true;
            slot.cells_dirty = true;
            slot.delta_cells = false;
            slot.dirty = true;
        }
    }

    pub fn stageOverlayCardEx(
        self: *StatusLayerState,
        name_slice: []const u8,
        z: i32,
        x: u16,
        y: u16,
        width: u16,
        height: u16,
        border_tok: []const u8,
        border_a: u8,
        panel_bg: []const u8,
        panel_bg2: []const u8,
        panel_a: u8,
        blur: u8,
        radius: u8,
        pad_x: u8,
        pad_y: u8,
        unfocused: bool,
        ansi_bytes: []const u8,
        pills: []const regions.PillChrome,
    ) void {
        self.stageOverlayCardWithChrome(name_slice, "", z, x, y, width, height, border_tok, border_a, panel_bg, panel_bg2, panel_a, blur, radius, pad_x, pad_y, unfocused, ansi_bytes, pills, null);
    }

    /// Stage a frosted floating status/title pill on a visible hexe float (`z = 35` active / `27` inactive).
    pub fn stageFloatTitlePill(
        self: *StatusLayerState,
        uuid: [32]u8,
        x: u16,
        y: u16,
        width: u16,
        focused: bool,
        ansi_bytes: []const u8,
        pills: []const regions.PillChrome,
    ) void {
        self.stageFloatTitlePillEx(uuid, x, y, 0, 0, width, focused, ansi_bytes, pills, null);
    }

    pub fn stageOverlayRunsWithChrome(
        self: *StatusLayerState,
        name_slice: []const u8,
        parent_slice: []const u8,
        z: i32,
        x: u16,
        y: u16,
        width: u16,
        border_tok: []const u8,
        border_a: u8,
        panel_bg: []const u8,
        panel_bg2: []const u8,
        panel_a: u8,
        blur: u8,
        radius: u8,
        pad_x: u8,
        pad_y: u8,
        unfocused: bool,
        runs: []const regions.Run,
        stale: bool,
        pills: []const regions.PillChrome,
        chrome_opt: ?regions.LayerChrome,
    ) void {
        if (width == 0) return;
        self.float_row_scratch.clearRetainingCapacity();
        self.float_row_scratch.appendSlice(self.allocator, "\x1b[1;1H") catch return;
        encodeRunsAnsi(self.allocator, &self.float_row_scratch, runs, width, stale);
        self.stageOverlayCardWithChrome(
            name_slice,
            parent_slice,
            z,
            x,
            y,
            width,
            1,
            border_tok,
            border_a,
            panel_bg,
            panel_bg2,
            panel_a,
            blur,
            radius,
            pad_x,
            pad_y,
            unfocused,
            self.float_row_scratch.items,
            pills,
            chrome_opt,
        );
    }

    pub fn stageFloatSlotRuns(
        self: *StatusLayerState,
        uuid: [32]u8,
        pos_short: []const u8,
        x: u16,
        y: u16,
        local_x: u16,
        local_y: u16,
        y_px_off: i16,
        ty_pct: i16,
        width: u16,
        focused: bool,
        runs: []const regions.Run,
        stale: bool,
        pills: []const regions.PillChrome,
        chrome_opt: ?regions.LayerChrome,
    ) void {
        if (width == 0 or runs.len == 0) return;
        var name_buf: [32]u8 = undefined;
        const lname = std.fmt.bufPrint(&name_buf, "hexe.fslot.{s}.{s}", .{ uuid[0..6], pos_short }) catch "hexe.fslot";
        var pbuf: [32]u8 = undefined;
        const pname = std.fmt.bufPrint(&pbuf, "hexe.float.{s}", .{uuid[0..6]}) catch "hexe.float";
        self.float_row_scratch.clearRetainingCapacity();
        self.float_row_scratch.appendSlice(self.allocator, "\x1b[1;1H") catch return;
        encodeRunsAnsi(self.allocator, &self.float_row_scratch, runs, width, stale);
        self.stageOverlayCardAligned(
            lname,
            pname,
            self.stack_ctx,
            local_x,
            local_y,
            if (self.stack_ctx) 10 else if (focused) 35 else 27,
            x,
            y,
            y_px_off,
            ty_pct,
            width,
            1,
            if (focused) "p1" else "fg",
            if (focused) 58 else 18,
            if (focused) "bg+10" else "bg+6",
            if (focused) "bg+4" else "bg+2",
            if (focused) 88 else 72,
            16,
            8,
            8,
            2,
            !focused,
            self.float_row_scratch.items,
            pills,
            chrome_opt,
        );
    }

    pub fn stageFloatSlotText(
        self: *StatusLayerState,
        uuid: [32]u8,
        pos_short: []const u8,
        x: u16,
        y: u16,
        local_x: u16,
        local_y: u16,
        y_px_off: i16,
        ty_pct: i16,
        width: u16,
        focused: bool,
        text: []const u8,
        st: style_mod.Style,
    ) void {
        if (width == 0 or text.len == 0) return;
        const runs = [_]regions.Run{.{ .text = text, .style = st }};
        self.stageFloatSlotRuns(uuid, pos_short, x, y, local_x, local_y, y_px_off, ty_pct, width, focused, &runs, false, &.{}, null);
    }

    pub fn stageFloatTitleRuns(
        self: *StatusLayerState,
        uuid: [32]u8,
        x: u16,
        y: u16,
        local_x: u16,
        local_y: u16,
        y_px_off: i16,
        ty_pct: i16,
        width: u16,
        focused: bool,
        runs: []const regions.Run,
        stale: bool,
        pills: []const regions.PillChrome,
        chrome_opt: ?regions.LayerChrome,
    ) void {
        if (width == 0 or runs.len == 0) return;
        var name_buf: [32]u8 = undefined;
        const lname = std.fmt.bufPrint(&name_buf, "hexe.ftitle.{s}", .{uuid[0..6]}) catch "hexe.ftitle";
        var pbuf: [32]u8 = undefined;
        const pname = std.fmt.bufPrint(&pbuf, "hexe.float.{s}", .{uuid[0..6]}) catch "hexe.float";
        self.float_row_scratch.clearRetainingCapacity();
        self.float_row_scratch.appendSlice(self.allocator, "\x1b[1;1H") catch return;
        encodeRunsAnsi(self.allocator, &self.float_row_scratch, runs, width, stale);
        self.stageOverlayCardAligned(
            lname,
            pname,
            self.stack_ctx,
            local_x,
            local_y,
            if (self.stack_ctx) 10 else if (focused) 35 else 27,
            x,
            y,
            y_px_off,
            ty_pct,
            width,
            1,
            if (focused) "p1" else "fg",
            if (focused) 58 else 18,
            if (focused) "bg+10" else "bg+6",
            if (focused) "bg+4" else "bg+2",
            if (focused) 88 else 72,
            16,
            8,
            8,
            2,
            !focused,
            self.float_row_scratch.items,
            pills,
            chrome_opt,
        );
    }

    pub fn stageFloatTitlePillEx(
        self: *StatusLayerState,
        uuid: [32]u8,
        x: u16,
        y: u16,
        y_px_off: i16,
        ty_pct: i16,
        width: u16,
        focused: bool,
        ansi_bytes: []const u8,
        pills: []const regions.PillChrome,
        chrome_opt: ?regions.LayerChrome,
    ) void {
        self.stageFloatTitlePillLocal(uuid, x, y, 0, 0, y_px_off, ty_pct, width, focused, ansi_bytes, pills, chrome_opt);
    }

    pub fn stageFloatTitlePillLocal(
        self: *StatusLayerState,
        uuid: [32]u8,
        x: u16,
        y: u16,
        local_x: u16,
        local_y: u16,
        y_px_off: i16,
        ty_pct: i16,
        width: u16,
        focused: bool,
        ansi_bytes: []const u8,
        pills: []const regions.PillChrome,
        chrome_opt: ?regions.LayerChrome,
    ) void {
        if (width == 0 or ansi_bytes.len == 0) return;
        var name_buf: [32]u8 = undefined;
        const lname = std.fmt.bufPrint(&name_buf, "hexe.ftitle.{s}", .{uuid[0..6]}) catch "hexe.ftitle";
        var pbuf: [32]u8 = undefined;
        const pname = std.fmt.bufPrint(&pbuf, "hexe.float.{s}", .{uuid[0..6]}) catch "hexe.float";
        self.stageOverlayCardAligned(
            lname,
            pname,
            self.stack_ctx,
            local_x,
            local_y,
            if (self.stack_ctx) 10 else if (focused) 35 else 27,
            x,
            y,
            y_px_off,
            ty_pct,
            width,
            1,
            if (focused) "p1" else "fg",
            if (focused) 58 else 18,
            if (focused) "bg+10" else "bg+6",
            if (focused) "bg+4" else "bg+2",
            if (focused) 88 else 72,
            16,
            8,
            8,
            2,
            !focused,
            ansi_bytes,
            pills,
            chrome_opt,
        );
    }

    /// Stage a borderless OSC 44200/44600 tinted glass command block surface behind a command block's rows.
    pub fn stageBlockCard(
        self: *StatusLayerState,
        name_slice: []const u8,
        parent_slice: []const u8,
        z: i32,
        x: u16,
        y: u16,
        local_y: u16,
        y_px_off: i16,
        h_px_off: i16,
        width: u16,
        height: u16,
        pad_x: u8,
        bg_tok: []const u8,
        panel_a: u8,
        has_divider: bool,
        has_divider_row: bool,
    ) void {
        if (width == 0 or height == 0) return;
        const slot = self.findOrAllocSlot(name_slice) orelse return;
        const name = regions.FixedStr.fromSlice(name_slice);
        const raw_bg = if (bg_tok.len > 0) bg_tok else "bg+5";

        var chrome = regions.LayerChrome{
            .name = name,
            .z = z,
            .pin = true,
            .panel_bg = regions.FixedStr.fromSlice(raw_bg),
            .panel_bg2 = regions.FixedStr.fromSlice(raw_bg),
            .panel_grad = regions.FixedStr.fromSlice(""),
            .panel_a = panel_a,
            .backdrop_blur = 0,
            .border = regions.FixedStr.fromSlice(""),
            .border_a = 0,
            .border_w = 0,
            .radius = 0,
            .pad_x = pad_x,
            .pad_y = 0,
            .shadow = 0,
            .shadow_dy = 0,
            .shadow_a = 0,
        };
        chrome.uikit = .{
            .role = regions.FixedStr.fromSlice("prompt"),
            .decor = regions.FixedStr.fromSlice("none"),
            .bg = regions.FixedStr.fromSlice(if (bg_tok.len > 0) bg_tok else "default"),
            .panel_a = panel_a,
            .blur = 0,
            .border_a = 0,
            .border_w = 0,
            .pad_x = pad_x,
            .pad_y = 0,
            .shadow = 0,
            .shadow_a = 0,
        };

        slot.name = name;
        slot.parent_name = regions.FixedStr.fromSlice(parent_slice);
        slot.parent_44200 = self.stack_ctx and parent_slice.len > 0;
        slot.isolate = false;
        slot.parent_local_x = 0;
        slot.parent_local_y = local_y;
        slot.x = x;
        slot.y = y;
        slot.y_px_off = y_px_off;
        slot.h_px_off = h_px_off;
        slot.y_off_is_pct = true;
        slot.ty_pct = 0;
        slot.width = width;
        slot.height = height;
        slot.has_cells = false;
        slot.has_divider = has_divider;
        slot.has_divider_row = has_divider_row;
        slot.ba_auto = false;
        slot.cursor_vis = false;
        slot.dimmed = false;
        slot.unfocused = false;
        slot.chrome = chrome;
        slot.uikit_chrome = chrome;
        slot.pill_count = 0;
        slot.ansi.clearRetainingCapacity();

        var h = std.hash.Wyhash.init(0xb10c44);
        h.update(slot.name.slice());
        h.update(slot.parent_name.slice());
        h.update(&[_]u8{if (slot.parent_44200) 1 else 0});
        h.update(std.mem.asBytes(&slot.parent_local_y));
        h.update(std.mem.asBytes(&slot.x));
        h.update(std.mem.asBytes(&slot.y));
        h.update(std.mem.asBytes(&slot.y_px_off));
        h.update(std.mem.asBytes(&slot.h_px_off));
        h.update(&[_]u8{if (slot.y_off_is_pct) 1 else 0});
        h.update(std.mem.asBytes(&slot.width));
        h.update(std.mem.asBytes(&slot.height));
        h.update(std.mem.asBytes(&slot.has_divider));
        h.update(&[_]u8{if (slot.has_divider_row) 1 else 0});
        hashLayerChrome(&h, &slot.chrome);
        const digest = h.final();

        slot.pending = true;
        if (!slot.active or digest != slot.last_hash) {
            slot.last_hash = digest;
            slot.cfg_dirty = true;
            slot.cells_dirty = false;
            slot.delta_cells = false;
            slot.dirty = true;
        }
    }

    /// Stage a frosted prompt glass box (`role=prompt`, matching status bar/prompt with no float corners)
    /// behind an active `modern` prompt composer.
    pub fn stageModernPromptPopover(
        self: *StatusLayerState,
        name_slice: []const u8,
        parent_slice: []const u8,
        z: i32,
        x: u16,
        y: u16,
        local_y: u16,
        width: u16,
        height: u16,
        pad_x: u8,
    ) void {
        if (width == 0 or height == 0) return;
        const slot = self.findOrAllocSlot(name_slice) orelse return;
        const name = regions.FixedStr.fromSlice(name_slice);

        var chrome = regions.LayerChrome{
            .name = name,
            .z = z,
            .pin = true,
            .panel_bg = regions.FixedStr.fromSlice("bg+7"),
            .panel_bg2 = regions.FixedStr.fromSlice("bg+3"),
            .panel_grad = regions.FixedStr.fromSlice("v"),
            .panel_a = 88,
            .backdrop_blur = 14,
            .border = regions.FixedStr.fromSlice("p1"),
            .border_a = 14,
            .border_w = 1,
            .radius = 0,
            .pad_x = pad_x,
            .pad_y = 5,
            .shadow = 12,
            .shadow_dy = 3,
            .shadow_a = 30,
        };
        chrome.uikit = .{
            .role = regions.FixedStr.fromSlice("prompt"),
            .decor = regions.FixedStr.fromSlice("none"),
            .pad_x = pad_x,
            .pad_y = 5,
        };

        slot.name = name;
        slot.parent_name = regions.FixedStr.fromSlice(parent_slice);
        slot.parent_44200 = self.stack_ctx and parent_slice.len > 0;
        slot.isolate = false;
        slot.parent_local_x = 0;
        slot.parent_local_y = local_y;
        slot.x = x;
        slot.y = y;
        slot.y_px_off = 0;
        slot.h_px_off = 0;
        slot.y_off_is_pct = false;
        slot.width = width;
        slot.height = height;
        slot.has_cells = false;
        slot.has_divider = false;
        slot.ba_auto = false;
        slot.cursor_vis = false;
        slot.dimmed = false;
        slot.unfocused = false;
        slot.chrome = chrome;
        slot.uikit_chrome = chrome;
        slot.pill_count = 0;
        slot.ansi.clearRetainingCapacity();

        var h = std.hash.Wyhash.init(0x9090e7);
        h.update(slot.name.slice());
        h.update(slot.parent_name.slice());
        h.update(&[_]u8{if (slot.parent_44200) 1 else 0});
        h.update(std.mem.asBytes(&slot.parent_local_y));
        h.update(std.mem.asBytes(&slot.x));
        h.update(std.mem.asBytes(&slot.y));
        h.update(std.mem.asBytes(&slot.width));
        h.update(std.mem.asBytes(&slot.height));
        h.update(std.mem.asBytes(&slot.has_divider));
        h.update(&[_]u8{if (slot.has_divider_row) 1 else 0});
        hashLayerChrome(&h, &slot.chrome);
        const digest = h.final();

        slot.pending = true;
        if (!slot.active or digest != slot.last_hash) {
            slot.last_hash = digest;
            slot.cfg_dirty = true;
            slot.cells_dirty = false;
            slot.delta_cells = false;
            slot.dirty = true;
        }
    }

    /// Stage a frosted glass sticky command header (`role=header`) over row 0 when scrolled mid-block.
    pub fn stageStickyGlassHeader(
        self: *StatusLayerState,
        name_slice: []const u8,
        parent_slice: []const u8,
        z: i32,
        x: u16,
        y: u16,
        width: u16,
        pad_x: u8,
        border_tok: []const u8,
        border_a: u8,
        ansi_bytes: []const u8,
    ) void {
        var chrome = regions.LayerChrome{};
        chrome.uikit = .{
            .role = regions.FixedStr.fromSlice("header"),
            .border = regions.FixedStr.fromSlice(border_tok),
            .border_a = border_a,
            .pad_x = pad_x,
            .pad_y = 2,
        };
        self.stageOverlayCardAligned(
            name_slice,
            parent_slice,
            self.stack_ctx and parent_slice.len > 0,
            0,
            0,
            z,
            x,
            y,
            0,
            0,
            width,
            1,
            border_tok,
            border_a,
            "bg+8",
            "bg+3",
            88,
            16,
            8,
            pad_x,
            2,
            false,
            ansi_bytes,
            &.{},
            chrome,
        );
    }

    /// Keep existing block, prompt, and sticky slots alive for an unchanged pane without re-staging.
    pub fn keepPaneBlockSlotsAlive(self: *StatusLayerState, uuid: [32]u8) void {
        var b_pre: [16]u8 = undefined;
        const blk_pre = std.fmt.bufPrint(&b_pre, "hexe.blk.{s}.", .{uuid[0..6]}) catch return;
        var p_pre: [19]u8 = undefined;
        const prm_name = std.fmt.bufPrint(&p_pre, "hexe.prompt.{s}", .{uuid[0..6]}) catch return;
        var s_pre: [19]u8 = undefined;
        const stk_name = std.fmt.bufPrint(&s_pre, "hexe.sticky.{s}", .{uuid[0..6]}) catch return;
        for (&self.slots) |*slot| {
            if (!slot.active) continue;
            const name = slot.name.slice();
            if (std.mem.startsWith(u8, name, blk_pre) or
                std.mem.eql(u8, name, prm_name) or
                std.mem.eql(u8, name, stk_name))
            {
                slot.pending = true;
            }
        }
    }

    pub fn hasPendingWork(self: *const StatusLayerState) bool {
        for (self.slots) |slot| {
            if ((slot.active and !slot.pending) or (slot.pending and slot.dirty)) return true;
        }
        return false;
    }

    pub fn hasActiveStatusSlot(self: *const StatusLayerState) bool {
        for (self.slots) |slot| {
            if (slot.active and std.mem.startsWith(u8, slot.name.slice(), "hexe.status")) return true;
        }
        return false;
    }

    /// Emit differential OSC 44200-44205 / 44300 commands: frees removed layers first, then allocs/updates.
    pub fn flush(self: *StatusLayerState, writer: anytype, caps: core.outer_caps.OuterExtOscCaps) !void {
        if (!self.hasPendingWork()) return;

        // Pass 1: free removed child layers before root layers so parent metadata remains valid during teardown.
        for (0..2) |phase| {
            const want_child = phase == 0;
            for (&self.slots) |*slot| {
                if (!(slot.active and !slot.pending)) continue;
                const is_child = slot.parent_44200 and slot.parent_name.len > 0;
                if (is_child != want_child) continue;
                if (caps.has_44600 and uikitRoleForLayer(slot.name.slice()) != null) {
                    const del_anim: []const u8 = if (self.suppress_anim or isScrollTransientLayer(slot.name.slice())) ";anim=0" else "";
                    try writer.print("\x1b]44600;del;id={s}{s}\x1b\\", .{ slot.name.slice(), del_anim });
                }
                if (slot.has_divider and (caps.has_44103 or caps.has_44600)) {
                    try writer.print("\x1b]44103;clear;layer={s}\x1b\\", .{slot.name.slice()});
                }
                if (slot.has_divider and slot.has_divider_row and caps.has_44104) {
                    try writer.print("\x1b]44104;clear;layer={s}\x1b\\", .{slot.name.slice()});
                }
                if (slot.has_kitty_on_layer) {
                    try writer.print("\x1b]44201;use;layer={s}\x1b\\\x1b_Ga=d,d=a,q=2;\x1b\\\x1b]44201;end\x1b\\", .{slot.name.slice()});
                }
                if (caps.has_44300 and slot.prev_pill_count > 0) {
                    for (0..slot.prev_pill_count) |pi| {
                        try writer.print("\x1b]44300;del;id={s}_p{d}\x1b\\", .{ slot.name.slice(), pi });
                    }
                }
                try writer.print("\x1b]44200;free;layer={s}\x1b\\", .{slot.name.slice()});
                slot.active = false;
                slot.has_divider = false;
                slot.has_divider_row = false;
                slot.dirty = false;
                slot.last_hash = 0;
                slot.last_vt_gen = 0;
                slot.last_hc_gen = 0;
                slot.last_kitty_gen = 0;
                slot.last_kitty_hash = 0;
                slot.last_kitty_caps = false;
                slot.has_kitty_on_layer = false;
                slot.pending_kitty = false;
                slot.had_selection = false;
                slot.was_scrolled = false;
                slot.was_overflow_top = false;
                slot.prev_parent_44200 = false;
                slot.prev_isolate = false;
                slot.pill_count = 0;
                slot.prev_pill_count = 0;
                slot.name = .{};
            }
        }

        // Pass 2a/2b: alloc, configure, and paint root layers before parented child layers.
        for (0..2) |phase| {
            const want_child = phase == 1;
            for (&self.slots) |*slot| {
                if (!slot.pending or !slot.dirty) continue;
                const is_child = slot.parent_44200 and slot.parent_name.len > 0;
                if (is_child != want_child) continue;
                try self.flushSlot(writer, caps, slot);
            }
        }
    }

    fn flushSlot(self: *StatusLayerState, writer: anytype, caps: core.outer_caps.OuterExtOscCaps, slot: *SlotState) !void {
        const name = slot.name.slice();
        const c = slot.chrome;
        if (!slot.active) {
            const iso: []const u8 = if (slot.isolate) ";isolate=1" else "";
            try writer.print("\x1b]44200;alloc;name={s};z={d};pin=1{s};quiet=1\x1b\\", .{ name, c.z, iso });
            slot.active = true;
        }

        const use_parent_geom = slot.parent_44200 and slot.parent_name.len > 0;
        const clear_parent = slot.prev_parent_44200 and !use_parent_geom;
        const clear_isolate = slot.prev_isolate and !slot.isolate;
        const gx: u16 = if (use_parent_geom) slot.parent_local_x else slot.x;
        const gy: u16 = if (use_parent_geom) slot.parent_local_y else slot.y;

        if (slot.has_cells) {
            if (slot.cells_dirty and !slot.delta_cells) {
                if (slot.has_kitty_on_layer) {
                    try writer.print("\x1b]44201;use;layer={s}\x1b\\\x1b_Ga=d,d=a,q=2;\x1b\\\x1b]44201;end\x1b\\", .{name});
                    slot.has_kitty_on_layer = false;
                }
                try writer.print("\x1b]44200;clear;layer={s}\x1b\\", .{name});
            }
            if (slot.cfg_dirty) {
                try writer.print("\x1b]44200;cfg;layer={s};z={d};pin=1", .{ name, c.z });
                if (use_parent_geom) {
                    try writer.print(";parent={s}", .{slot.parent_name.slice()});
                } else if (clear_parent) {
                    try writer.writeAll(";parent=0");
                }
                if (slot.isolate) {
                    try writer.writeAll(";isolate=1");
                } else if (clear_isolate) {
                    try writer.writeAll(";isolate=0");
                }
                slot.prev_parent_44200 = use_parent_geom;
                slot.prev_isolate = slot.isolate;
                try writer.print(";rx={d}c", .{gx});
                if (slot.y_px_off > 0) {
                    try writer.print(";ry={d}c+{d}px", .{ gy, slot.y_px_off });
                } else if (slot.y_px_off < 0) {
                    try writer.print(";ry={d}c-{d}px", .{ gy, -slot.y_px_off });
                } else {
                    try writer.print(";ry={d}c", .{gy});
                }
                try writer.print(";rw={d}c;rh={d}c;local=1;clip=1;vis=1;a={d}", .{
                    slot.width, slot.height, @as(u8, if (slot.dimmed) 35 else 100),
                });
                if (slot.ty_pct != 0) {
                    try writer.print(";ty={d}%", .{slot.ty_pct});
                }
                if (slot.cursor_vis) {
                    const shape_str: []const u8 = switch (slot.cursor_shape) {
                        1 => "block",
                        2 => "underline",
                        3 => "bar",
                        else => "inherit",
                    };
                    try writer.print(";cursor_vis=1;cursor_shape={s};cursor_x={d};cursor_y={d}", .{
                        shape_str, slot.cursor_x, slot.cursor_y,
                    });
                } else {
                    try writer.writeAll(";cursor_vis=0");
                }
                if (caps.has_44600) {
                    try writer.writeAll(";panel_a=0;backdrop_blur=0;radius=0;pad_x=0;pad_y=0\x1b\\");
                    if (uikitRoleForLayer(name)) |def_role| {
                        const ui_role = if (slot.uikit_chrome.uikit.role.len > 0) slot.uikit_chrome.uikit.role.slice() else def_role;
                        const ui_state: []const u8 = if (slot.dimmed or slot.unfocused) "unfocused" else "focused";
                        try writer.print(
                            "\x1b]44600;set;id={s};role={s};layer={s}",
                            .{ name, ui_role, name },
                        );
                        if (slot.parent_name.len > 0) {
                            try writer.print(";parent={s}", .{slot.parent_name.slice()});
                        }
                        const set_anim: []const u8 = if (self.suppress_anim or isScrollTransientLayer(name)) ";anim=0" else "";
                        try writer.print(";z={d};state={s}{s}", .{ c.z, ui_state, set_anim });
                        try writeUikitOverrides(writer, &slot.uikit_chrome.uikit);
                        try writer.writeAll("\x1b\\");
                    }
                } else {
                    if (c.panel_bg.len > 0) try writer.print(";panel_bg={s}", .{c.panel_bg.slice()});
                    if (c.panel_bg2.len > 0) try writer.print(";panel_bg2={s}", .{c.panel_bg2.slice()});
                    if (c.panel_grad.len > 0) try writer.print(";panel_grad={s}", .{c.panel_grad.slice()});
                    try writer.print(";panel_a={d};backdrop_blur={d};radius={d};pad_x={d};pad_y={d}", .{
                        c.panel_a orelse 76,
                        c.backdrop_blur orelse 14,
                        c.radius orelse 10,
                        c.pad_x orelse 4,
                        c.pad_y orelse 2,
                    });
                    if (c.border.len > 0 and (c.border_w orelse 0) > 0) {
                        try writer.print(";border={s};border_a={d};border_w={d}", .{
                            c.border.slice(), c.border_a orelse 45, c.border_w orelse 1,
                        });
                    }
                    if ((c.shadow orelse 0) > 0 and (c.shadow_a orelse 0) > 0) {
                        try writer.print(";shadow={d};shadow_dx={d};shadow_dy={d};shadow_a={d}", .{
                            c.shadow orelse 12, c.shadow_dx orelse 0, c.shadow_dy orelse 3, c.shadow_a orelse 38,
                        });
                        if (c.shadow_rgb.len > 0) try writer.print(";shadow_rgb={s}", .{c.shadow_rgb.slice()});
                    }
                    if (c.blend.len > 0) try writer.print(";blend={s}", .{c.blend.slice()});
                    if (c.anim_dur_ms > 0) {
                        try writer.print(";dur={d}ms", .{c.anim_dur_ms});
                        if (c.anim_ease.len > 0) try writer.print(";ease={s}", .{c.anim_ease.slice()});
                    }
                    try writer.writeAll("\x1b\\");
                }
            }
        } else {
            try writer.print("\x1b]44200;cfg;layer={s};z={d};pin=1", .{ name, c.z });
            if (use_parent_geom) {
                try writer.print(";parent={s}", .{slot.parent_name.slice()});
            } else if (clear_parent) {
                try writer.writeAll(";parent=0");
            }
            if (slot.isolate) {
                try writer.writeAll(";isolate=1");
            } else if (clear_isolate) {
                try writer.writeAll(";isolate=0");
            }
            slot.prev_parent_44200 = use_parent_geom;
            slot.prev_isolate = slot.isolate;
            const y_unit: []const u8 = if (slot.y_off_is_pct) "%" else "px";
            try writer.print(";rx={d}c", .{gx});
            if (slot.y_px_off > 0) {
                try writer.print(";ry={d}c+{d}{s}", .{ gy, slot.y_px_off, y_unit });
            } else if (slot.y_px_off < 0) {
                try writer.print(";ry={d}c-{d}{s}", .{ gy, -slot.y_px_off, y_unit });
            } else {
                try writer.print(";ry={d}c", .{gy});
            }
            try writer.print(";rw={d}c", .{slot.width});
            if (slot.h_px_off > 0) {
                try writer.print(";rh={d}c+{d}{s}", .{ slot.height, slot.h_px_off, y_unit });
            } else if (slot.h_px_off < 0) {
                try writer.print(";rh={d}c-{d}{s}", .{ slot.height, -slot.h_px_off, y_unit });
            } else {
                try writer.print(";rh={d}c", .{slot.height});
            }
            try writer.writeAll(";vis=1;a=100");
            if (caps.has_44600) {
                try writer.writeAll(";panel_a=0;backdrop_blur=0;radius=0;pad_x=0;pad_y=0\x1b\\");
                if (uikitRoleForLayer(name)) |def_role| {
                    const ui_role = if (slot.uikit_chrome.uikit.role.len > 0) slot.uikit_chrome.uikit.role.slice() else def_role;
                    const ui_state: []const u8 = if (slot.dimmed or slot.unfocused) "unfocused" else "focused";
                    try writer.print(
                        "\x1b]44600;set;id={s};role={s};layer={s}",
                        .{ name, ui_role, name },
                    );
                    if (slot.parent_name.len > 0) {
                        try writer.print(";parent={s}", .{slot.parent_name.slice()});
                    }
                    const set_anim: []const u8 = if (self.suppress_anim or isScrollTransientLayer(name)) ";anim=0" else "";
                    try writer.print(";z={d};state={s}{s}", .{ c.z, ui_state, set_anim });
                    try writeUikitOverrides(writer, &slot.uikit_chrome.uikit);
                    try writer.writeAll("\x1b\\");
                }
                if ((caps.has_44103 or caps.has_44104 or caps.has_44600) and std.mem.startsWith(u8, name, "hexe.blk.")) {
                    if (caps.has_44103 or caps.has_44600) {
                        try writer.print("\x1b]44103;clear;layer={s}\x1b\\", .{name});
                    }
                    if (caps.has_44104) {
                        try writer.print("\x1b]44104;clear;layer={s}\x1b\\", .{name});
                    }
                    if (slot.has_divider) {
                        if (caps.has_44104 and slot.has_divider_row) {
                            try writer.print(
                                "\x1b]44104;span;layer={s};x={d};y={d};len={d};pos=mid;h=12;bg=bg;a=100\x1b\\",
                                .{ name, gx, gy + 1, slot.width },
                            );
                        } else if (caps.has_44103 or caps.has_44600) {
                            try writer.print(
                                "\x1b]44103;hline;layer={s};x={d};y={d};len={d};edge=b;color=bg;alpha=100;px=2\x1b\\",
                                .{ name, gx, gy, slot.width },
                            );
                        }
                    }
                }
            } else {
                if (c.panel_bg.len > 0) try writer.print(";panel_bg={s}", .{c.panel_bg.slice()});
                if (c.panel_bg2.len > 0) try writer.print(";panel_bg2={s}", .{c.panel_bg2.slice()});
                if (c.panel_grad.len > 0) try writer.print(";panel_grad={s}", .{c.panel_grad.slice()});
                try writer.print(";panel_a={d};backdrop_blur={d};radius={d};pad_x={d};pad_y={d}", .{
                    c.panel_a orelse 76,
                    c.backdrop_blur orelse 14,
                    c.radius orelse 10,
                    c.pad_x orelse 4,
                    c.pad_y orelse 2,
                });
                if (c.border.len > 0 and (c.border_w orelse 0) > 0) {
                    try writer.print(";border={s};border_a={d};border_w={d}", .{
                        c.border.slice(), c.border_a orelse 45, c.border_w orelse 1,
                    });
                }
                if ((c.shadow orelse 0) > 0 and (c.shadow_a orelse 0) > 0) {
                    try writer.print(";shadow={d};shadow_dx={d};shadow_dy={d};shadow_a={d}", .{
                        c.shadow orelse 12, c.shadow_dx orelse 0, c.shadow_dy orelse 3, c.shadow_a orelse 38,
                    });
                    if (c.shadow_rgb.len > 0) try writer.print(";shadow_rgb={s}", .{c.shadow_rgb.slice()});
                }
                if (c.blend.len > 0) try writer.print(";blend={s}", .{c.blend.slice()});
                if (c.anim_dur_ms > 0) {
                    try writer.print(";dur={d}ms", .{c.anim_dur_ms});
                    if (c.anim_ease.len > 0) try writer.print(";ease={s}", .{c.anim_ease.slice()});
                }
                try writer.writeAll("\x1b\\");
            }
        }

        if (caps.has_44300) {
            if (slot.prev_pill_count > slot.pill_count) {
                for (slot.pill_count..slot.prev_pill_count) |pi| {
                    try writer.print("\x1b]44300;del;id={s}_p{d}\x1b\\", .{ name, pi });
                }
            }
            for (slot.pills[0..slot.pill_count], 0..) |p, pi| {
                try writer.print(
                    "\x1b]44300;rect;id={s}_p{d};layer={s};z=-1;pin=1;x={d};y={d};w={d};h={d};r={d};fa={d}",
                    .{ name, pi, name, p.x, p.y, p.width, p.height, p.r, p.a },
                );
                if (p.fill.len > 0) try writer.print(";fill={s}", .{p.fill.slice()});
                if (p.fill2.len > 0) try writer.print(";fill2={s}", .{p.fill2.slice()});
                if (p.grad.len > 0) try writer.print(";grad={s}", .{p.grad.slice()});
                if (p.stroke.len > 0 and p.sw > 0) {
                    try writer.print(";stroke={s};sw={d};sa={d}", .{ p.stroke.slice(), p.sw, p.stroke_a });
                }
                try writer.writeAll("\x1b\\");
            }
            slot.prev_pill_count = slot.pill_count;
        }

        if (slot.has_cells and slot.cells_dirty) {
            if (slot.scroll_dy != 0) {
                try writer.print("\x1b]44202;scroll;layer={s};dy={d}\x1b\\", .{ name, slot.scroll_dy });
            }
            if (slot.ansi.items.len > 0 or slot.scroll_dy == 0) {
                if (slot.ba_auto) {
                    try writer.print("\x1b]44201;use;layer={s};own_cursor=1;ba=auto\x1b\\\x1b[1;1H", .{name});
                } else {
                    try writer.print("\x1b]44201;use;layer={s};own_cursor=1\x1b\\\x1b[1;1H", .{name});
                }
                try writer.writeAll(slot.ansi.items);
                if (slot.cursor_vis) {
                    try writer.print("\x1b[{d};{d}H", .{ slot.cursor_y + 1, slot.cursor_x + 1 });
                }
                try writer.writeAll("\x1b[0m\x1b]44201;end\x1b\\");
            }
            slot.has_kitty_on_layer = slot.pending_kitty;
        }

        if (caps.has_44205 and c.shader_path.len > 0) {
            try writer.print("\x1b]44205;set;layer={s};path={s};animate={d}\x1b\\", .{
                name, c.shader_path.slice(), @as(u8, if (c.shader_animate) 1 else 0),
            });
        }
        slot.dirty = false;
        slot.cfg_dirty = false;
        slot.cells_dirty = false;
        slot.delta_cells = false;
        slot.scroll_dy = 0;
    }

    /// Release all active layers cleanly on detach/exit/reload.
    pub fn freeAll(self: *StatusLayerState, writer: anytype) void {
        var had_any = false;
        for (&self.slots) |*slot| {
            if (slot.active) {
                had_any = true;
                const lname = slot.name.slice();
                if (slot.has_divider) {
                    writer.print("\x1b]44103;clear;layer={s}\x1b\\", .{lname}) catch {};
                    if (slot.has_divider_row) {
                        writer.print("\x1b]44104;clear;layer={s}\x1b\\", .{lname}) catch {};
                    }
                }
                if (slot.has_kitty_on_layer) {
                    writer.print("\x1b]44201;use;layer={s}\x1b\\\x1b_Ga=d,d=a,q=2;\x1b\\\x1b]44201;end\x1b\\", .{lname}) catch {};
                }
                if (slot.prev_pill_count > 0) {
                    for (0..slot.prev_pill_count) |pi| {
                        writer.print("\x1b]44300;del;id={s}_p{d}\x1b\\", .{ lname, pi }) catch {};
                    }
                }
                writer.print("\x1b]44200;free;layer={s}\x1b\\", .{lname}) catch {};
                slot.active = false;
                slot.pending = false;
                slot.dirty = false;
                slot.has_divider = false;
                slot.has_divider_row = false;
                slot.has_kitty_on_layer = false;
                slot.pending_kitty = false;
                slot.prev_parent_44200 = false;
                slot.prev_isolate = false;
                slot.pill_count = 0;
                slot.prev_pill_count = 0;
                slot.last_hash = 0;
                slot.last_vt_gen = 0;
                slot.last_hc_gen = 0;
                slot.last_kitty_gen = 0;
                slot.last_kitty_hash = 0;
                slot.last_kitty_caps = false;
                slot.name = .{};
            }
        }
        if (had_any) {
            writer.writeAll("\x1b]44600;clear;prefix=hexe.\x1b\\") catch {};
        }
    }
};

fn isScrollTransientLayer(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "hexe.blk.") or
        std.mem.startsWith(u8, name, "hexe.sticky.") or
        std.mem.startsWith(u8, name, "hexe.prompt.");
}

fn uikitRoleForLayer(name: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, name, "hexe.fcells")) return null;
    if (std.mem.startsWith(u8, name, "hexe.blk.")) return "prompt";
    if (std.mem.startsWith(u8, name, "hexe.prompt.")) return "prompt";
    if (std.mem.startsWith(u8, name, "hexe.sticky.")) return "header";
    if (std.mem.eql(u8, name, "hexe.status")) return "bar";
    if (std.mem.startsWith(u8, name, "hexe.status.")) return "bar_island";
    if (std.mem.startsWith(u8, name, "hexe.ftitle") or std.mem.startsWith(u8, name, "hexe.fslot.") or std.mem.startsWith(u8, name, "hexe.float.tab")) return "pill";
    if (std.mem.startsWith(u8, name, "hexe.float")) return "float";
    if (std.mem.startsWith(u8, name, "hexe.popup") or std.mem.startsWith(u8, name, "hexe.pop.")) return "modal";
    if (std.mem.startsWith(u8, name, "hexe.notif") or std.mem.startsWith(u8, name, "hexe.pnotif")) return "toast";
    return "panel";
}

fn writeSgrColor(out: *std.ArrayList(u8), alloc: std.mem.Allocator, prefix: u8, c: style_mod.Color, first: *bool) void {
    switch (c) {
        .none => return,
        .palette => |idx| {
            const sep: []const u8 = if (first.*) "" else ";";
            first.* = false;
            var buf: [24]u8 = undefined;
            const s = std.fmt.bufPrint(&buf, "{s}{d};5;{d}", .{ sep, prefix, idx }) catch return;
            out.appendSlice(alloc, s) catch {};
        },
        .rgb => |rgb| {
            const sep: []const u8 = if (first.*) "" else ";";
            first.* = false;
            var buf: [32]u8 = undefined;
            const s = std.fmt.bufPrint(&buf, "{s}{d};2;{d};{d};{d}", .{ sep, prefix, rgb.r, rgb.g, rgb.b }) catch return;
            out.appendSlice(alloc, s) catch {};
        },
    }
}

fn encodeRunsAnsi(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(u8),
    runs: []const regions.Run,
    max_width: u16,
    stale: bool,
) void {
    var col: u16 = 0;
    for (runs) |run| {
        if (col >= max_width) break;
        const st = run.style;
        out.appendSlice(alloc, "\x1b[0") catch return;
        var first = false;
        writeSgrColor(out, alloc, 38, st.fg, &first);
        writeSgrColor(out, alloc, 48, st.bg, &first);
        if (st.bold) out.appendSlice(alloc, ";1") catch return;
        if (st.dim or stale) out.appendSlice(alloc, ";2") catch return;
        if (st.italic) out.appendSlice(alloc, ";3") catch return;
        if (st.underline) out.appendSlice(alloc, ";4") catch return;
        out.appendSlice(alloc, "m") catch return;

        var it = std.unicode.Utf8View.initUnchecked(run.text).iterator();
        while (it.nextCodepointSlice()) |cp_slice| {
            if (col >= max_width) break;
            out.appendSlice(alloc, cp_slice) catch return;
            col += 1;
        }
    }
}

test "StatusLayerState emits differential OSC 44200/44201/44300 and frees cleanly" {
    const alloc = std.testing.allocator;
    var st = StatusLayerState.init(alloc);
    defer st.deinit();

    const runs = [_]regions.Run{.{ .text = " main ", .style = .{ .fg = .{ .rgb = .{ .r = 205, .g = 214, .b = 244 } }, .bold = true } }};
    const pills = [_]regions.PillChrome{.{ .x = 0, .y = 0, .width = 6, .height = 1, .fill = regions.FixedStr.fromSlice("#89b4fa"), .r = 6, .a = 90 }};
    const caps: core.outer_caps.OuterExtOscCaps = .{ .has_44200 = true, .has_44300 = true, .has_44205 = true };

    st.beginFrame();
    st.stageStatusBarBg(0, 23, 80, false);
    st.stageSlot("hexe.status.left", 1, 23, 6, &runs, null, &pills, false, false);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try st.flush(&out.writer, caps);
    const first_bytes = out.written();
    try std.testing.expect(std.mem.indexOf(u8, first_bytes, "\x1b]44200;alloc;name=hexe.status;z=38;pin=1;quiet=1\x1b\\") != null);
    try std.testing.expect(std.mem.indexOf(u8, first_bytes, "backdrop_blur=14;radius=10;pad_x=4;pad_y=2") != null);
    try std.testing.expect(std.mem.indexOf(u8, first_bytes, "\x1b]44200;alloc;name=hexe.status.left;z=40;pin=1;quiet=1\x1b\\") != null);
    try std.testing.expect(std.mem.indexOf(u8, first_bytes, "backdrop_blur=0;radius=10;pad_x=4;pad_y=2") != null);
    try std.testing.expect(std.mem.indexOf(u8, first_bytes, "\x1b]44300;rect;id=hexe.status.left_p0;layer=hexe.status.left;z=-1") != null);
    try std.testing.expect(std.mem.indexOf(u8, first_bytes, "\x1b]44201;use;layer=hexe.status.left;own_cursor=1;ba=auto\x1b\\") != null);

    // Identical next frame emits nothing.
    st.beginFrame();
    st.stageStatusBarBg(0, 23, 80, false);
    st.stageSlot("hexe.status.left", 1, 23, 6, &runs, null, &pills, false, false);
    var out2: std.Io.Writer.Allocating = .init(alloc);
    defer out2.deinit();
    try st.flush(&out2.writer, caps);
    try std.testing.expectEqual(@as(usize, 0), out2.written().len);

    // Dropping slot emits free and deletes stale 44300 pills.
    st.beginFrame();
    var out3: std.Io.Writer.Allocating = .init(alloc);
    defer out3.deinit();
    try st.flush(&out3.writer, caps);
    try std.testing.expect(std.mem.indexOf(u8, out3.written(), "\x1b]44300;del;id=hexe.status.left_p0\x1b\\") != null);
    try std.testing.expect(std.mem.indexOf(u8, out3.written(), "\x1b]44200;free;layer=hexe.status\x1b\\") != null);
    try std.testing.expect(std.mem.indexOf(u8, out3.written(), "\x1b]44200;free;layer=hexe.status.left\x1b\\") != null);
}

test "StatusLayerState tracks floats by name across focus swaps and closes without ghost leaks" {
    const alloc = std.testing.allocator;
    var st = StatusLayerState.init(alloc);
    defer st.deinit();
    const caps: core.outer_caps.OuterExtOscCaps = .{ .has_44200 = true };

    const uuid_a = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa".*;
    const uuid_b = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb".*;

    // Frame 1: open Float A.
    st.beginFrame();
    st.stageFloatCard(uuid_a, 10, 5, 40, 12, true);
    st.stageFloatCells(uuid_a, 10, 5, 40, 12, true, "hello", true, 5, 0, 1);
    st.stageFloatTitlePill(uuid_a, 10, 4, 8, true, "float A", &.{});
    var f1: std.Io.Writer.Allocating = .init(alloc);
    defer f1.deinit();
    try st.flush(&f1.writer, caps);
    try std.testing.expect(std.mem.indexOf(u8, f1.written(), "alloc;name=hexe.float.aaaaaa;z=28") != null);
    try std.testing.expect(std.mem.indexOf(u8, f1.written(), "alloc;name=hexe.fcells.aaaaaa;z=30") != null);
    try std.testing.expect(std.mem.indexOf(u8, f1.written(), "ba=auto") != null);
    try std.testing.expect(std.mem.indexOf(u8, f1.written(), "cursor_vis=1;cursor_shape=block;cursor_x=5;cursor_y=0") != null);
    try std.testing.expect(std.mem.indexOf(u8, f1.written(), "alloc;name=hexe.ftitle.aaaaaa;z=35") != null);

    // Frame 2: open Float B (now A is inactive, B is active).
    st.beginFrame();
    st.stageFloatCard(uuid_a, 10, 5, 40, 12, false);
    st.stageFloatCells(uuid_a, 10, 5, 40, 12, false, "hello", false, 0, 0, 0);
    st.stageFloatTitlePill(uuid_a, 10, 4, 8, false, "float A", &.{});
    st.stageFloatCard(uuid_b, 20, 8, 40, 12, true);
    st.stageFloatCells(uuid_b, 20, 8, 40, 12, true, "world", true, 5, 0, 3);
    st.stageFloatTitlePill(uuid_b, 20, 7, 8, true, "float B", &.{});
    var f2: std.Io.Writer.Allocating = .init(alloc);
    defer f2.deinit();
    try st.flush(&f2.writer, caps);
    try std.testing.expect(std.mem.indexOf(u8, f2.written(), "alloc;name=hexe.float.bbbbbb") != null);
    try std.testing.expect(std.mem.indexOf(u8, f2.written(), "alloc;name=hexe.fcells.bbbbbb") != null);
    try std.testing.expect(std.mem.indexOf(u8, f2.written(), "alloc;name=hexe.ftitle.bbbbbb") != null);
    try std.testing.expect(std.mem.indexOf(u8, f2.written(), "alloc;name=hexe.float.aaaaaa") == null);

    // Frame 3: close Float A while Float B remains open — A must be freed, B stays active without re-alloc.
    st.beginFrame();
    st.stageFloatCard(uuid_b, 20, 8, 40, 12, true);
    st.stageFloatCells(uuid_b, 20, 8, 40, 12, true, "world", true, 5, 0, 3);
    st.stageFloatTitlePill(uuid_b, 20, 7, 8, true, "float B", &.{});
    var f3: std.Io.Writer.Allocating = .init(alloc);
    defer f3.deinit();
    try st.flush(&f3.writer, caps);
    try std.testing.expect(std.mem.indexOf(u8, f3.written(), "free;layer=hexe.float.aaaaaa") != null);
    try std.testing.expect(std.mem.indexOf(u8, f3.written(), "free;layer=hexe.fcells.aaaaaa") != null);
    try std.testing.expect(std.mem.indexOf(u8, f3.written(), "free;layer=hexe.ftitle.aaaaaa") != null);
    try std.testing.expect(std.mem.indexOf(u8, f3.written(), "free;layer=hexe.float.bbbbbb") == null);
    try std.testing.expect(std.mem.indexOf(u8, f3.written(), "alloc;name=hexe.float.bbbbbb") == null);

    // Frame 4: close Float B — B must be freed cleanly.
    st.beginFrame();
    var f4: std.Io.Writer.Allocating = .init(alloc);
    defer f4.deinit();
    try st.flush(&f4.writer, caps);
    try std.testing.expect(std.mem.indexOf(u8, f4.written(), "free;layer=hexe.float.bbbbbb") != null);
    try std.testing.expect(std.mem.indexOf(u8, f4.written(), "free;layer=hexe.fcells.bbbbbb") != null);
    try std.testing.expect(std.mem.indexOf(u8, f4.written(), "free;layer=hexe.ftitle.bbbbbb") != null);
}

test "StatusLayerState float cells emit row-delta and cursor-only fast paths" {
    const alloc = std.testing.allocator;
    var st = StatusLayerState.init(alloc);
    defer st.deinit();
    const caps: core.outer_caps.OuterExtOscCaps = .{ .has_44200 = true };
    const uuid = "cccccccccccccccccccccccccccccccc".*;

    // Frame 1: initial full paint emits clear + cfg + use.
    st.beginFrame();
    const p1 = st.prepareFloatCells(uuid, 10, 5, 40, 12).?;
    try std.testing.expect(p1.full_repaint);
    st.commitFloatCells(p1, 10, 5, 40, 12, true, "\x1b[1;1Hhello", true, true, 5, 0, 1);
    var out1: std.Io.Writer.Allocating = .init(alloc);
    defer out1.deinit();
    try st.flush(&out1.writer, caps);
    try std.testing.expect(std.mem.indexOf(u8, out1.written(), "44200;clear;layer=hexe.fcells.cccccc") != null);
    try std.testing.expect(std.mem.indexOf(u8, out1.written(), "44201;use;layer=hexe.fcells.cccccc;own_cursor=1;ba=auto") != null);

    // Frame 2: identical frame emits zero bytes.
    st.beginFrame();
    const p2 = st.prepareFloatCells(uuid, 10, 5, 40, 12).?;
    try std.testing.expect(!p2.full_repaint);
    st.commitFloatCells(p2, 10, 5, 40, 12, true, "", false, true, 5, 0, 1);
    var out2: std.Io.Writer.Allocating = .init(alloc);
    defer out2.deinit();
    try st.flush(&out2.writer, caps);
    try std.testing.expectEqual(@as(usize, 0), out2.written().len);

    // Frame 3: cursor-only move emits cfg without clear or use.
    st.beginFrame();
    const p3 = st.prepareFloatCells(uuid, 10, 5, 40, 12).?;
    st.commitFloatCells(p3, 10, 5, 40, 12, true, "", false, true, 6, 0, 1);
    var out3: std.Io.Writer.Allocating = .init(alloc);
    defer out3.deinit();
    try st.flush(&out3.writer, caps);
    try std.testing.expect(std.mem.indexOf(u8, out3.written(), "44200;cfg;layer=hexe.fcells.cccccc") != null);
    try std.testing.expect(std.mem.indexOf(u8, out3.written(), "cursor_x=6;cursor_y=0") != null);
    try std.testing.expect(std.mem.indexOf(u8, out3.written(), "44200;clear") == null);
    try std.testing.expect(std.mem.indexOf(u8, out3.written(), "44201;use") == null);

    // Frame 4: single-row delta emits use without full layer clear.
    st.beginFrame();
    const p4 = st.prepareFloatCells(uuid, 10, 5, 40, 12).?;
    st.commitFloatCells(p4, 10, 5, 40, 12, true, "\x1b[2;1H\x1b[2Krow2", true, true, 6, 0, 1);
    var out4: std.Io.Writer.Allocating = .init(alloc);
    defer out4.deinit();
    try st.flush(&out4.writer, caps);
    try std.testing.expect(std.mem.indexOf(u8, out4.written(), "44200;clear") == null);
    try std.testing.expect(std.mem.indexOf(u8, out4.written(), "44201;use;layer=hexe.fcells.cccccc;own_cursor=1;ba=auto") != null);
    try std.testing.expect(std.mem.indexOf(u8, out4.written(), "\x1b[2;1H\x1b[2Krow2") != null);

    // Frame 5: scroll-up delta emits OSC 44202;scroll;dy=-1 before writing only the new row.
    st.beginFrame();
    const p5 = st.prepareFloatCells(uuid, 10, 5, 40, 12).?;
    st.commitFloatCellsEx(p5, 10, 5, 40, 12, true, "\x1b[12;1Hnew_bottom", true, -1, false, true, 6, 11, 1);
    var out5: std.Io.Writer.Allocating = .init(alloc);
    defer out5.deinit();
    try st.flush(&out5.writer, caps);
    try std.testing.expect(std.mem.indexOf(u8, out5.written(), "44200;clear") == null);
    try std.testing.expect(std.mem.indexOf(u8, out5.written(), "44202;scroll;layer=hexe.fcells.cccccc;dy=-1") != null);
    try std.testing.expect(std.mem.indexOf(u8, out5.written(), "\x1b[12;1Hnew_bottom") != null);
}

test "StatusLayerState OSC 44600 maps float card, skips fcells, and tags roles/focus" {
    const alloc = std.testing.allocator;
    var st = StatusLayerState.init(alloc);
    defer st.deinit();
    const caps: core.outer_caps.OuterExtOscCaps = .{ .has_44200 = true, .has_44600 = true };
    const uuid = "dddddddddddddddddddddddddddddddd".*;

    st.beginFrame();
    st.stageStatusBarBg(0, 23, 80, false);
    const sruns = [_]regions.Run{.{ .text = " tab ", .style = .{} }};
    st.stageSlot("hexe.status.left", 1, 23, 5, &sruns, null, &.{}, false, false);
    st.stageFloatCard(uuid, 10, 5, 40, 12, true);
    st.stageFloatCells(uuid, 10, 5, 40, 12, true, "hello", true, 5, 0, 1);
    st.stageFloatTitlePill(uuid, 10, 17, 10, false, "float D", &.{});
    st.stageOverlayCard("hexe.pnotif.dddddd", 55, 12, 16, 16, 1, "p1", 55, "bg+10", "bg+4", 88, 18, 10, 16, 6, "hi", &.{});
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try st.flush(&out.writer, caps);
    const w = out.written();
    try std.testing.expect(std.mem.indexOf(u8, w, "44600;set;id=hexe.status;role=bar;layer=hexe.status;z=38;state=focused") != null);
    try std.testing.expect(std.mem.indexOf(u8, w, "44600;set;id=hexe.status.left;role=bar_island;layer=hexe.status.left;z=40;state=focused") != null);
    try std.testing.expect(std.mem.indexOf(u8, w, "44600;set;id=hexe.float.dddddd;role=float;layer=hexe.float.dddddd;z=28;state=focused\x1b\\") != null);
    try std.testing.expect(std.mem.indexOf(u8, w, "parent=hexe.float.dddddd;rx=0c;ry=0c") != null);
    try std.testing.expect(std.mem.indexOf(u8, w, ";panel_a=0;backdrop_blur=0;radius=0;pad_x=0;pad_y=0\x1b\\") != null);
    try std.testing.expect(std.mem.indexOf(u8, w, "pad_x=16;pad_y=10") == null);
    try std.testing.expect(std.mem.indexOf(u8, w, "44600;set;id=hexe.fcells.dddddd") == null);
    try std.testing.expect(std.mem.indexOf(u8, w, "44600;set;id=hexe.ftitle.dddddd;role=pill;layer=hexe.ftitle.dddddd;parent=hexe.float.dddddd;z=27;state=unfocused\x1b\\") != null);
    try std.testing.expect(std.mem.indexOf(u8, w, "44600;set;id=hexe.pnotif.dddddd;role=toast;layer=hexe.pnotif.dddddd;z=55;state=focused\x1b\\") != null);

    // Plain 44200 layer chrome does not clobber 44600; only explicit layer.uikit opt-in overrides flow into 44600;set.
    st.beginFrame();
    const custom = regions.LayerChrome{
        .radius = 10,
        .pad_x = 8,
        .pad_y = 3,
        .uikit = .{ .pad_x = 2, .pad_y = 0, .border_w = 0 },
    };
    st.stageSlot("hexe.status", 0, 23, 80, &sruns, custom, &.{}, false, false);
    var out2: std.Io.Writer.Allocating = .init(alloc);
    defer out2.deinit();
    try st.flush(&out2.writer, caps);
    try std.testing.expect(std.mem.indexOf(u8, out2.written(), "44600;set;id=hexe.status;role=bar;layer=hexe.status;z=40;state=focused;border_w=0;pad_x=2;pad_y=0\x1b\\") != null);
}

test "float title emits sub-cell border alignment offset" {
    const alloc = std.testing.allocator;
    var st = StatusLayerState.init(alloc);
    defer st.deinit();
    const caps: core.outer_caps.OuterExtOscCaps = .{ .has_44200 = true, .has_44600 = true };
    const uuid = "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee".*;

    st.beginFrame();
    st.stageFloatTitlePillEx(uuid, 10, 20, 36, -50, 12, true, "bottom", &.{}, null);
    var out1: std.Io.Writer.Allocating = .init(alloc);
    defer out1.deinit();
    try st.flush(&out1.writer, caps);
    try std.testing.expect(std.mem.indexOf(u8, out1.written(), ";ry=20c+36px;rw=12c;rh=1c;local=1;clip=1;vis=1;a=100;ty=-50%;") != null);

    st.beginFrame();
    st.stageFloatTitlePillEx(uuid, 10, 4, -36, -50, 12, true, "top", &.{}, null);
    var out2: std.Io.Writer.Allocating = .init(alloc);
    defer out2.deinit();
    try st.flush(&out2.writer, caps);
    try std.testing.expect(std.mem.indexOf(u8, out2.written(), ";ry=4c-36px;rw=12c;rh=1c;local=1;clip=1;vis=1;a=100;ty=-50%;") != null);
}

test "StatusLayerState stack_ctx parents float children and supports MRU float Z" {
    const alloc = std.testing.allocator;
    var st = StatusLayerState.init(alloc);
    defer st.deinit();
    st.stack_ctx = true;
    const caps: core.outer_caps.OuterExtOscCaps = .{ .has_44200 = true, .has_44600 = true, .has_stack_ctx = true };

    const uuid_a = "11111111111111111111111111111111".*;
    const uuid_b = "22222222222222222222222222222222".*;
    const uuid_c = "33333333333333333333333333333333".*;

    st.beginFrame();
    st.stageFloatCardWithZ(uuid_a, 5, 3, 40, 14, false, 20, null);
    st.stageBlockCard("hexe.blk.111111.1", "hexe.float.111111", 1, 5, 5, 2, -50, 100, 40, 3, 8, "p4", 8, true, false);
    st.stageFloatCells(uuid_a, 5, 3, 40, 14, false, "A", false, 0, 0, 0);
    st.stageFloatTitlePillLocal(uuid_a, 35, 17, 30, 14, 10, -50, 10, false, "A", &.{}, null);

    st.stageFloatCardWithZ(uuid_b, 12, 6, 40, 14, false, 21, null);
    st.stageFloatCells(uuid_b, 12, 6, 40, 14, false, "B", false, 0, 0, 0);

    st.stageFloatCardWithZ(uuid_c, 20, 9, 40, 14, true, 22, null);
    st.stageFloatCells(uuid_c, 20, 9, 40, 14, true, "C", true, 1, 0, 1);
    st.stageFloatTitlePillLocal(uuid_c, 50, 9, 30, 0, -10, -50, 10, true, "C", &.{}, null);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try st.flush(&out.writer, caps);
    const w = out.written();

    try std.testing.expect(std.mem.indexOf(u8, w, "alloc;name=hexe.float.111111;z=20;pin=1;isolate=1") != null);
    try std.testing.expect(std.mem.indexOf(u8, w, "alloc;name=hexe.float.222222;z=21;pin=1;isolate=1") != null);
    try std.testing.expect(std.mem.indexOf(u8, w, "alloc;name=hexe.float.333333;z=22;pin=1;isolate=1") != null);
    try std.testing.expect(std.mem.indexOf(u8, w, "cfg;layer=hexe.blk.111111.1;z=1;pin=1;parent=hexe.float.111111;rx=0c;ry=2c-50%;rw=40c;rh=3c+100%") != null);
    try std.testing.expect(std.mem.indexOf(u8, w, "cfg;layer=hexe.fcells.111111;z=2;pin=1;parent=hexe.float.111111;isolate=1;rx=0c;ry=0c") != null);
    try std.testing.expect(std.mem.indexOf(u8, w, "cfg;layer=hexe.ftitle.111111;z=10;pin=1;parent=hexe.float.111111;rx=30c;ry=14c+10px;rw=10c;rh=1c;local=1;clip=1;vis=1;a=100;ty=-50%;") != null);
    try std.testing.expect(std.mem.indexOf(u8, w, "cfg;layer=hexe.ftitle.333333;z=10;pin=1;parent=hexe.float.333333;rx=30c;ry=0c-10px;rw=10c;rh=1c;local=1;clip=1;vis=1;a=100;ty=-50%;") != null);
    // Parent floats emitted before parented children.
    const pos_fl = std.mem.indexOf(u8, w, "alloc;name=hexe.float.333333").?;
    const pos_fc = std.mem.indexOf(u8, w, "alloc;name=hexe.fcells.333333").?;
    try std.testing.expect(pos_fl < pos_fc);
}

test "StatusLayerState clears layer Kitty placements with d=a before layer clear and free" {
    const alloc = std.testing.allocator;
    var st = StatusLayerState.init(alloc);
    defer st.deinit();
    const caps: core.outer_caps.OuterExtOscCaps = .{ .has_44200 = true };
    const uuid = "ffffffffffffffffffffffffffffffff".*;

    // Frame 1: initial paint with a Kitty placement.
    st.beginFrame();
    const p1 = st.prepareFloatCells(uuid, 4, 2, 30, 10).?;
    p1.slot.pending_kitty = true;
    st.commitFloatCellsEx(p1, 4, 2, 30, 10, true, "\x1b[1;1H\x1b_Ga=p,i=9,c=4,r=2,C=1,q=2;\x1b\\", true, 0, true, false, 0, 0, 0);
    var out1: std.Io.Writer.Allocating = .init(alloc);
    defer out1.deinit();
    try st.flush(&out1.writer, caps);
    try std.testing.expect(std.mem.indexOf(u8, out1.written(), "a=p,i=9") != null);

    // Frame 2: full clear emits d=a before 44200;clear so named images stay alive.
    st.beginFrame();
    const p2 = st.prepareFloatCells(uuid, 4, 2, 30, 10).?;
    p2.slot.pending_kitty = true;
    st.commitFloatCellsEx(p2, 4, 2, 30, 10, true, "\x1b[1;1H\x1b_Ga=p,i=9,c=4,r=2,C=1,q=2;\x1b\\", true, 0, true, false, 0, 0, 0);
    var out2: std.Io.Writer.Allocating = .init(alloc);
    defer out2.deinit();
    try st.flush(&out2.writer, caps);
    const da2 = std.mem.indexOf(u8, out2.written(), "\x1b_Ga=d,d=a,q=2;\x1b\\").?;
    const clr2 = std.mem.indexOf(u8, out2.written(), "44200;clear;layer=hexe.fcells.ffffff").?;
    try std.testing.expect(da2 < clr2);

    // Frame 3: hiding the float emits d=a before 44200;free.
    st.beginFrame();
    var out3: std.Io.Writer.Allocating = .init(alloc);
    defer out3.deinit();
    try st.flush(&out3.writer, caps);
    const da3 = std.mem.indexOf(u8, out3.written(), "\x1b_Ga=d,d=a,q=2;\x1b\\").?;
    const free3 = std.mem.indexOf(u8, out3.written(), "44200;free;layer=hexe.fcells.ffffff").?;
    try std.testing.expect(da3 < free3);
}

test "StatusLayerState stages and auto-frees conditional float border slots" {
    const alloc = std.testing.allocator;
    var st = StatusLayerState.init(alloc);
    defer st.deinit();
    st.stack_ctx = true;
    const caps: core.outer_caps.OuterExtOscCaps = .{ .has_44200 = true, .has_44600 = true, .has_stack_ctx = true };
    const uuid = "abababababababababababababababab".*;

    st.beginFrame();
    st.stageFloatCardWithZ(uuid, 10, 5, 50, 14, true, 22, null);
    st.stageFloatSlotText(uuid, "bl", 10, 19, 0, 14, 10, -50, 12, true, " running ", .{ .fg = .{ .palette = 2 }, .bold = true });
    var out1: std.Io.Writer.Allocating = .init(alloc);
    defer out1.deinit();
    try st.flush(&out1.writer, caps);
    const w1 = out1.written();
    try std.testing.expect(std.mem.indexOf(u8, w1, "alloc;name=hexe.fslot.ababab.bl") != null);
    try std.testing.expect(std.mem.indexOf(u8, w1, "44600;set;id=hexe.fslot.ababab.bl;role=pill;layer=hexe.fslot.ababab.bl;parent=hexe.float.ababab") != null);

    st.beginFrame();
    st.stageFloatCardWithZ(uuid, 10, 5, 50, 14, true, 22, null);
    var out2: std.Io.Writer.Allocating = .init(alloc);
    defer out2.deinit();
    try st.flush(&out2.writer, caps);
    const w2 = out2.written();
    try std.testing.expect(std.mem.indexOf(u8, w2, "44600;del;id=hexe.fslot.ababab.bl") != null);
    try std.testing.expect(std.mem.indexOf(u8, w2, "44200;free;layer=hexe.fslot.ababab.bl") != null);
}
