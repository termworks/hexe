const std = @import("std");
const outer_caps_mod = @import("outer_caps.zig");

pub const MAX_PANE_LAYERS: usize = 12;
pub const MAX_PANE_PILLS: usize = 12;
pub const MAX_PANE_SLICES: usize = 256;
pub const MAX_ACTIVE_OUTER: usize = 64;
pub const MAX_ACTIVE_SLICE_PANES: usize = 32;
pub const MAX_LAYER_CONTENT_BYTES: usize = 131072;

pub const UNDERLAY_Z_MIN: i16 = -20;
pub const UNDERLAY_Z_MAX: i16 = -1;
pub const OVERLAY_Z_MIN: i16 = 1;
pub const OVERLAY_Z_MAX: i16 = 19;
pub const STACK_Z_MIN: i16 = -1000;
pub const STACK_Z_MAX: i16 = 1000;

pub fn FixedStr(comptime N: usize) type {
    return struct {
        buf: [N]u8 = @splat(0),
        len: u8 = 0,

        pub fn set(self: *@This(), src: []const u8) void {
            const n = @min(N, src.len);
            @memcpy(self.buf[0..n], src[0..n]);
            self.len = @intCast(n);
        }

        pub fn clear(self: *@This()) void {
            self.len = 0;
        }

        pub fn slice(self: *const @This()) []const u8 {
            return self.buf[0..self.len];
        }
    };
}

pub const Rect = struct {
    x: u16,
    y: u16,
    w: u16,
    h: u16,

    pub fn overlaps(a: Rect, b: Rect) bool {
        if (a.w == 0 or a.h == 0 or b.w == 0 or b.h == 0) return false;
        const ax2: u32 = @as(u32, a.x) + a.w;
        const ay2: u32 = @as(u32, a.y) + a.h;
        const bx2: u32 = @as(u32, b.x) + b.w;
        const by2: u32 = @as(u32, b.y) + b.h;
        return a.x < bx2 and b.x < ax2 and a.y < by2 and b.y < ay2;
    }
};

pub const PaneViewport = struct {
    uuid: [32]u8,
    x: u16,
    y: u16,
    w: u16,
    h: u16,
    sb_rows: i64 = 0,
    viewport_top: i64 = 0,
    in_alt: bool = false,
    has_left_split: bool = false,
    has_right_split: bool = false,
    has_top_split: bool = false,
    has_bottom_split: bool = false,
    parent_layer: FixedStr(32) = .{},
    z_underlay_override: ?i16 = null,
    z_overlay_override: ?i16 = null,
    projected_dy: i32 = 0,
    hide_cursor_layers: bool = false,
    vt_gen: u64 = 0,
};

pub const PaneLayer = struct {
    active: bool = false,
    id: u8 = 0,
    name: FixedStr(32) = .{},
    parent: FixedStr(32) = .{},
    isolate: bool = false,
    z: i16 = -15,
    pin: bool = false,
    vis: bool = true,
    local_coords: bool = false,
    clip: bool = false,
    rx: i32 = 0,
    ry: i32 = 0,
    rx_px: i16 = 0,
    ry_px: i16 = 0,
    ty_pct: i16 = 0,
    rw: i32 = 0,
    rh: i32 = 1,
    fg_a: ?u8 = null,
    bg_a: ?u8 = null,
    has_anchor_srow: bool = false,
    anchor_srow: i64 = 0,
    panel_bg: FixedStr(16) = .{},
    panel_bg2: FixedStr(16) = .{},
    panel_grad: FixedStr(8) = .{},
    panel_a: ?u8 = null,
    backdrop_blur: ?u8 = null,
    border: FixedStr(16) = .{},
    border_a: ?u8 = null,
    border_w: ?u8 = null,
    radius: ?u8 = null,
    pad_x: ?u8 = null,
    pad_y: ?u8 = null,
    shadow: FixedStr(16) = .{},
    shadow_a: ?u8 = null,
    shadow_x: ?i8 = null,
    shadow_y: ?i8 = null,
    shadow_blur: ?u8 = null,
    shader: FixedStr(64) = .{},
    dur: FixedStr(16) = .{},
    ease: FixedStr(16) = .{},
    uikit_role: FixedStr(24) = .{},
    uikit_state: FixedStr(16) = .{},
    uikit_parent: FixedStr(32) = .{},
    uikit_extra: FixedStr(160) = .{},
    cursor_vis: bool = false,
    cursor_x: u16 = 0,
    cursor_y: u16 = 0,
    cursor_shape: FixedStr(12) = .{},
    content_buf: ?[]u8 = null,
    content_len: u32 = 0,
    content_hash: u64 = 0,

    pub fn contentSlice(self: *const PaneLayer) []const u8 {
        const buf = self.content_buf orelse return "";
        return buf[0..@min(@as(usize, self.content_len), buf.len)];
    }

    pub fn clearContent(self: *PaneLayer) void {
        self.content_len = 0;
        self.content_hash = 0;
    }

    pub fn deinitContent(self: *PaneLayer) void {
        if (self.content_buf) |buf| {
            std.heap.page_allocator.free(buf);
            self.content_buf = null;
        }
        self.content_len = 0;
        self.content_hash = 0;
    }

    pub fn appendContent(self: *PaneLayer, bytes: []const u8) void {
        if (bytes.len == 0) return;
        const cur_len: usize = self.content_len;
        if (cur_len >= MAX_LAYER_CONTENT_BYTES) return;
        const n = @min(bytes.len, MAX_LAYER_CONTENT_BYTES - cur_len);
        const need = cur_len + n;
        const cur_cap = if (self.content_buf) |b| b.len else 0;
        if (need > cur_cap) {
            var new_cap: usize = if (cur_cap == 0) 4096 else cur_cap;
            while (new_cap < need and new_cap < MAX_LAYER_CONTENT_BYTES) {
                new_cap = @min(MAX_LAYER_CONTENT_BYTES, new_cap * 2);
            }
            const next = std.heap.page_allocator.alloc(u8, new_cap) catch return;
            if (self.content_buf) |old| {
                if (cur_len > 0) @memcpy(next[0..cur_len], old[0..cur_len]);
                std.heap.page_allocator.free(old);
            }
            self.content_buf = next;
        }
        const buf = self.content_buf orelse return;
        @memcpy(buf[cur_len .. cur_len + n], bytes[0..n]);
        self.content_len = @intCast(cur_len + n);
        self.content_hash = hashBytes(self.contentSlice());
    }
};

pub const PanePill = struct {
    active: bool = false,
    id: FixedStr(32) = .{},
    layer: FixedStr(32) = .{},
    z: i16 = -1,
    pin: bool = false,
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 1,
    fill: FixedStr(16) = .{},
    fill_a: u8 = 0,
    radius: u8 = 0,
    pad_x: u8 = 0,
    pad_y: u8 = 0,
    border: FixedStr(16) = .{},
    border_a: u8 = 0,
    border_w: u8 = 0,
};

pub const PaneSlice = struct {
    active: bool = false,
    layer: FixedStr(32) = .{},
    x: u16 = 0,
    y: u16 = 0,
    len: u16 = 0,
    rows: u16 = 1,
    pos: FixedStr(8) = .{},
    h_pct: u8 = 50,
    top_pct: u8 = 35,
    bot_pct: u8 = 35,
    bg: FixedStr(20) = .{},
    top_bg: FixedStr(20) = .{},
    bot_bg: FixedStr(20) = .{},
    alpha: u8 = 100,
};

pub const ScreenTable = struct {
    layers: [MAX_PANE_LAYERS]PaneLayer = @splat(.{}),
    pills: [MAX_PANE_PILLS]PanePill = @splat(.{}),
    slices: [MAX_PANE_SLICES]PaneSlice = @splat(.{}),
    slice_count: u16 = 0,
    draw_target: ?usize = null,

    pub fn clear(self: *ScreenTable) void {
        for (&self.layers) |*l| l.deinitContent();
        self.layers = @splat(.{});
        self.pills = @splat(.{});
        self.slices = @splat(.{});
        self.slice_count = 0;
        self.draw_target = null;
    }

    pub fn removeSlicesForLayer(self: *ScreenTable, layer_name: []const u8) void {
        var write_idx: usize = 0;
        const n: usize = self.slice_count;
        for (0..n) |i| {
            const s = self.slices[i];
            if (!s.active) continue;
            const is_l0 = s.layer.len == 0 or std.mem.eql(u8, s.layer.slice(), "0");
            const match = if (layer_name.len == 0 or std.mem.eql(u8, layer_name, "0"))
                is_l0
            else
                std.mem.eql(u8, s.layer.slice(), layer_name);
            if (!match) {
                self.slices[write_idx] = s;
                write_idx += 1;
            }
        }
        for (write_idx..n) |i| self.slices[i] = .{};
        self.slice_count = @intCast(write_idx);
    }

    pub fn findLayerIdx(self: *const ScreenTable, key: []const u8) ?usize {
        if (key.len == 0) return null;
        if (std.fmt.parseInt(u8, key, 10)) |num| {
            for (self.layers, 0..) |l, i| {
                if (l.active and l.id == num) return i;
            }
        } else |_| {}
        for (self.layers, 0..) |l, i| {
            if (l.active and std.mem.eql(u8, l.name.slice(), key)) return i;
        }
        return null;
    }

    pub fn removePillsForLayer(self: *ScreenTable, layer_name: []const u8) void {
        for (&self.pills) |*p| {
            if (p.active and std.mem.eql(u8, p.layer.slice(), layer_name)) {
                p.active = false;
            }
        }
    }
};

pub const Osc44104Action = enum {
    none,
    ask,
};

pub const Osc44200Action = union(enum) {
    none,
    ask,
    allocated: struct { id: u8, name: FixedStr(32) },
};

pub fn clampPaneZ(z: i16) i16 {
    if (z < 0) return std.math.clamp(z, UNDERLAY_Z_MIN, UNDERLAY_Z_MAX);
    return std.math.clamp(z, OVERLAY_Z_MIN, OVERLAY_Z_MAX);
}

pub fn clampStackZ(z: i16) i16 {
    return std.math.clamp(z, STACK_Z_MIN, STACK_Z_MAX);
}

fn parsePlaneZ(val: []const u8) ?i16 {
    const s = std.mem.trim(u8, val, " \t");
    if (std.ascii.eqlIgnoreCase(s, "underlay") or std.ascii.eqlIgnoreCase(s, "bg") or std.ascii.eqlIgnoreCase(s, "back")) return -10;
    if (std.ascii.eqlIgnoreCase(s, "content") or std.ascii.eqlIgnoreCase(s, "base") or std.ascii.eqlIgnoreCase(s, "body")) return 0;
    if (std.ascii.eqlIgnoreCase(s, "overlay") or std.ascii.eqlIgnoreCase(s, "fg") or std.ascii.eqlIgnoreCase(s, "chrome")) return 10;
    if (std.ascii.eqlIgnoreCase(s, "float") or std.ascii.eqlIgnoreCase(s, "floating") or std.ascii.eqlIgnoreCase(s, "panel")) return 20;
    if (std.ascii.eqlIgnoreCase(s, "hud") or std.ascii.eqlIgnoreCase(s, "bar") or std.ascii.eqlIgnoreCase(s, "status")) return 40;
    if (std.ascii.eqlIgnoreCase(s, "modal") or std.ascii.eqlIgnoreCase(s, "popup") or std.ascii.eqlIgnoreCase(s, "toast")) return 50;
    return null;
}

fn parseCellInt(val: []const u8) ?i32 {
    var s = std.mem.trim(u8, val, " \t");
    if (s.len == 0) return null;
    if (std.mem.endsWith(u8, s, "c")) s = s[0 .. s.len - 1];
    return std.fmt.parseInt(i32, s, 10) catch null;
}

const CurAnchorVal = struct {
    is_cur: bool,
    value: i32,
    px: i16 = 0,
};

fn parseAxisExpr(val: []const u8, cursor_pos: i32, pane_span: i32) ?CurAnchorVal {
    const s = std.mem.trim(u8, val, " \t");
    if (s.len == 0) return null;
    if (std.mem.startsWith(u8, s, "cur")) {
        var rest = s[3..];
        if (std.mem.startsWith(u8, rest, "sor")) rest = rest[3..];
        if (rest.len == 0) return .{ .is_cur = true, .value = 0 };
        const off = parseCellInt(rest) orelse return null;
        return .{ .is_cur = true, .value = off };
    }
    if (std.mem.endsWith(u8, s, "vw") or std.mem.endsWith(u8, s, "vh") or std.mem.endsWith(u8, s, "%")) {
        const num_part = if (std.mem.endsWith(u8, s, "%")) s[0 .. s.len - 1] else s[0 .. s.len - 2];
        const pct = std.fmt.parseInt(i32, num_part, 10) catch return null;
        return .{ .is_cur = false, .value = @divTrunc(pane_span * pct, 100) };
    }
    _ = cursor_pos;
    // Support compound cell + pixel offsets such as `12c-18px` or `0c+4px`.
    if (std.mem.endsWith(u8, s, "px")) {
        const body = s[0 .. s.len - 2];
        if (std.mem.lastIndexOfAny(u8, body, "+-")) |op_idx| {
            if (op_idx > 0) {
                const c_part = body[0..op_idx];
                const px_part = body[op_idx..];
                if (parseCellInt(c_part)) |cells| {
                    if (std.fmt.parseInt(i16, px_part, 10)) |px_off| {
                        return .{ .is_cur = false, .value = cells, .px = px_off };
                    } else |_| {}
                }
            }
        }
        if (std.fmt.parseInt(i16, body, 10)) |px_only| {
            return .{ .is_cur = false, .value = 0, .px = px_only };
        } else |_| {}
        return null;
    }
    const cells = parseCellInt(s) orelse return null;
    return .{ .is_cur = false, .value = cells };
}

fn parseBoolVal(val: []const u8) ?bool {
    if (std.mem.eql(u8, val, "1") or std.ascii.eqlIgnoreCase(val, "true") or std.ascii.eqlIgnoreCase(val, "on")) return true;
    if (std.mem.eql(u8, val, "0") or std.ascii.eqlIgnoreCase(val, "false") or std.ascii.eqlIgnoreCase(val, "off")) return false;
    return null;
}

fn hashBytes(bytes: []const u8) u64 {
    var h: u64 = 14695981039346656037;
    for (bytes) |b| {
        h ^= b;
        h *%= 1099511628211;
    }
    return h;
}

pub const PaneLayerStore = struct {
    main: ScreenTable = .{},
    alt: ScreenTable = .{},
    dirty: bool = false,

    fn table(self: *PaneLayerStore, in_alt: bool) *ScreenTable {
        return if (in_alt) &self.alt else &self.main;
    }

    pub fn tableConst(self: *const PaneLayerStore, in_alt: bool) *const ScreenTable {
        return if (in_alt) &self.alt else &self.main;
    }

    pub fn deinit(self: *PaneLayerStore) void {
        self.main.clear();
        self.alt.clear();
    }

    pub fn resetAll(self: *PaneLayerStore) void {
        self.main.clear();
        self.alt.clear();
        self.dirty = true;
    }

    pub fn hasAny(self: *const PaneLayerStore) bool {
        for ([_]*const ScreenTable{ &self.main, &self.alt }) |tbl| {
            for (tbl.layers) |l| if (l.active) return true;
            for (tbl.pills) |p| if (p.active) return true;
            if (tbl.slice_count > 0) return true;
        }
        return false;
    }

    pub fn shiftAnchorSrows(self: *PaneLayerStore, delta: i64) void {
        if (delta == 0) return;
        for (&self.main.layers) |*l| {
            if (l.active and l.has_anchor_srow) {
                l.anchor_srow = @max(@as(i64, 0), l.anchor_srow + delta);
                self.dirty = true;
            }
        }
    }

    const SNAP_MAGIC = "HXPL";
    const SNAP_VERSION: u8 = 4;

    fn writeInt(out: *std.ArrayList(u8), allocator: std.mem.Allocator, comptime T: type, v: T) !void {
        var buf: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &buf, v, .little);
        try out.appendSlice(allocator, &buf);
    }

    fn writeStr(out: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
        const n: u8 = @intCast(@min(s.len, 255));
        try out.append(allocator, n);
        if (n > 0) try out.appendSlice(allocator, s[0..n]);
    }

    fn readBytes(data: []const u8, pos: *usize, n: usize) ![]const u8 {
        if (pos.* + n > data.len) return error.InvalidSnapshot;
        const slice = data[pos.* .. pos.* + n];
        pos.* += n;
        return slice;
    }

    fn readInt(data: []const u8, pos: *usize, comptime T: type) !T {
        const slice = try readBytes(data, pos, @sizeOf(T));
        return std.mem.readInt(T, slice[0..@sizeOf(T)], .little);
    }

    fn readFixedStr(comptime N: usize, data: []const u8, pos: *usize, dst: *FixedStr(N)) !void {
        const n = try readInt(data, pos, u8);
        const slice = try readBytes(data, pos, n);
        dst.set(slice);
    }

    fn encodeTable(out: *std.ArrayList(u8), allocator: std.mem.Allocator, tbl: *const ScreenTable) !void {
        var lcount: u8 = 0;
        for (tbl.layers) |l| if (l.active) {
            lcount += 1;
        };
        try out.append(allocator, lcount);
        for (tbl.layers, 0..) |l, idx| {
            if (!l.active) continue;
            try out.append(allocator, @intCast(idx));
            try out.append(allocator, l.id);
            try writeInt(out, allocator, i16, l.z);
            const flags: u8 =
                (@as(u8, @intFromBool(l.pin)) << 0) |
                (@as(u8, @intFromBool(l.vis)) << 1) |
                (@as(u8, @intFromBool(l.local_coords)) << 2) |
                (@as(u8, @intFromBool(l.clip)) << 3) |
                (@as(u8, @intFromBool(l.has_anchor_srow)) << 4);
            try out.append(allocator, flags);
            try writeInt(out, allocator, i32, l.rx);
            try writeInt(out, allocator, i32, l.ry);
            try writeInt(out, allocator, i32, l.rw);
            try writeInt(out, allocator, i32, l.rh);
            try writeInt(out, allocator, i64, l.anchor_srow);
            try writeStr(out, allocator, l.name.slice());
            try writeStr(out, allocator, l.panel_bg.slice());
            try writeStr(out, allocator, l.panel_bg2.slice());
            try writeStr(out, allocator, l.panel_grad.slice());
            try writeStr(out, allocator, l.border.slice());
            try writeStr(out, allocator, l.shadow.slice());
            try writeStr(out, allocator, l.shader.slice());
            try writeStr(out, allocator, l.dur.slice());
            try writeStr(out, allocator, l.ease.slice());
            try writeStr(out, allocator, l.uikit_role.slice());
            try writeStr(out, allocator, l.uikit_state.slice());
            var opt_mask: u16 = 0;
            if (l.panel_a != null) opt_mask |= 1 << 0;
            if (l.backdrop_blur != null) opt_mask |= 1 << 1;
            if (l.border_a != null) opt_mask |= 1 << 2;
            if (l.border_w != null) opt_mask |= 1 << 3;
            if (l.radius != null) opt_mask |= 1 << 4;
            if (l.pad_x != null) opt_mask |= 1 << 5;
            if (l.pad_y != null) opt_mask |= 1 << 6;
            if (l.shadow_a != null) opt_mask |= 1 << 7;
            if (l.shadow_x != null) opt_mask |= 1 << 8;
            if (l.shadow_y != null) opt_mask |= 1 << 9;
            if (l.shadow_blur != null) opt_mask |= 1 << 10;
            if (l.uikit_extra.len > 0) opt_mask |= 1 << 11;
            if (l.uikit_parent.len > 0) opt_mask |= 1 << 12;
            try writeInt(out, allocator, u16, opt_mask);
            if (l.panel_a) |v| try out.append(allocator, v);
            if (l.backdrop_blur) |v| try out.append(allocator, v);
            if (l.border_a) |v| try out.append(allocator, v);
            if (l.border_w) |v| try out.append(allocator, v);
            if (l.radius) |v| try out.append(allocator, v);
            if (l.pad_x) |v| try out.append(allocator, v);
            if (l.pad_y) |v| try out.append(allocator, v);
            if (l.shadow_a) |v| try out.append(allocator, v);
            if (l.shadow_x) |v| try out.append(allocator, @bitCast(v));
            if (l.shadow_y) |v| try out.append(allocator, @bitCast(v));
            if (l.shadow_blur) |v| try out.append(allocator, v);
            if (l.uikit_extra.len > 0) try writeStr(out, allocator, l.uikit_extra.slice());
            if (l.uikit_parent.len > 0) try writeStr(out, allocator, l.uikit_parent.slice());
            try writeStr(out, allocator, l.parent.slice());
            try out.append(allocator, @intFromBool(l.isolate));
            try writeInt(out, allocator, i16, l.rx_px);
            try writeInt(out, allocator, i16, l.ry_px);
            try writeInt(out, allocator, i16, l.ty_pct);
            var alpha_mask: u8 = 0;
            if (l.fg_a != null) alpha_mask |= 1 << 0;
            if (l.bg_a != null) alpha_mask |= 1 << 1;
            try out.append(allocator, alpha_mask);
            if (l.fg_a) |v| try out.append(allocator, v);
            if (l.bg_a) |v| try out.append(allocator, v);
            try out.append(allocator, @intFromBool(l.cursor_vis));
            try writeInt(out, allocator, u16, l.cursor_x);
            try writeInt(out, allocator, u16, l.cursor_y);
            try writeStr(out, allocator, l.cursor_shape.slice());
            try writeInt(out, allocator, u32, l.content_len);
            if (l.content_len > 0) try out.appendSlice(allocator, l.contentSlice());
        }

        var pcount: u8 = 0;
        for (tbl.pills) |p| if (p.active) {
            pcount += 1;
        };
        try out.append(allocator, pcount);
        for (tbl.pills, 0..) |p, idx| {
            if (!p.active) continue;
            try out.append(allocator, @intCast(idx));
            try writeInt(out, allocator, i16, p.z);
            try out.append(allocator, @intFromBool(p.pin));
            try writeInt(out, allocator, i32, p.x);
            try writeInt(out, allocator, i32, p.y);
            try writeInt(out, allocator, i32, p.w);
            try writeInt(out, allocator, i32, p.h);
            try out.append(allocator, p.fill_a);
            try out.append(allocator, p.radius);
            try out.append(allocator, p.pad_x);
            try out.append(allocator, p.pad_y);
            try out.append(allocator, p.border_a);
            try out.append(allocator, p.border_w);
            try writeStr(out, allocator, p.id.slice());
            try writeStr(out, allocator, p.layer.slice());
            try writeStr(out, allocator, p.fill.slice());
            try writeStr(out, allocator, p.border.slice());
        }

        try writeInt(out, allocator, u16, tbl.slice_count);
        for (tbl.slices[0..tbl.slice_count]) |s| {
            try writeInt(out, allocator, u16, s.x);
            try writeInt(out, allocator, u16, s.y);
            try writeInt(out, allocator, u16, s.len);
            try writeInt(out, allocator, u16, s.rows);
            try out.append(allocator, s.h_pct);
            try out.append(allocator, s.top_pct);
            try out.append(allocator, s.bot_pct);
            try out.append(allocator, s.alpha);
            try writeStr(out, allocator, s.layer.slice());
            try writeStr(out, allocator, s.pos.slice());
            try writeStr(out, allocator, s.bg.slice());
            try writeStr(out, allocator, s.top_bg.slice());
            try writeStr(out, allocator, s.bot_bg.slice());
        }
    }

    fn decodeTable(data: []const u8, pos: *usize, tbl: *ScreenTable, ver: u8) !void {
        const lcount = try readInt(data, pos, u8);
        if (lcount > MAX_PANE_LAYERS) return error.InvalidSnapshot;
        var li: u8 = 0;
        while (li < lcount) : (li += 1) {
            const idx = try readInt(data, pos, u8);
            if (idx >= MAX_PANE_LAYERS) return error.InvalidSnapshot;
            var l: PaneLayer = .{ .active = true };
            l.id = try readInt(data, pos, u8);
            l.z = try readInt(data, pos, i16);
            const flags = try readInt(data, pos, u8);
            l.pin = (flags & (1 << 0)) != 0;
            l.vis = (flags & (1 << 1)) != 0;
            l.local_coords = (flags & (1 << 2)) != 0;
            l.clip = (flags & (1 << 3)) != 0;
            l.has_anchor_srow = (flags & (1 << 4)) != 0;
            l.rx = try readInt(data, pos, i32);
            l.ry = try readInt(data, pos, i32);
            l.rw = try readInt(data, pos, i32);
            l.rh = try readInt(data, pos, i32);
            l.anchor_srow = try readInt(data, pos, i64);
            try readFixedStr(32, data, pos, &l.name);
            try readFixedStr(16, data, pos, &l.panel_bg);
            try readFixedStr(16, data, pos, &l.panel_bg2);
            try readFixedStr(8, data, pos, &l.panel_grad);
            try readFixedStr(16, data, pos, &l.border);
            try readFixedStr(16, data, pos, &l.shadow);
            try readFixedStr(64, data, pos, &l.shader);
            try readFixedStr(16, data, pos, &l.dur);
            try readFixedStr(16, data, pos, &l.ease);
            try readFixedStr(24, data, pos, &l.uikit_role);
            try readFixedStr(16, data, pos, &l.uikit_state);
            const opt_mask = try readInt(data, pos, u16);
            if ((opt_mask & (1 << 0)) != 0) l.panel_a = try readInt(data, pos, u8);
            if ((opt_mask & (1 << 1)) != 0) l.backdrop_blur = try readInt(data, pos, u8);
            if ((opt_mask & (1 << 2)) != 0) l.border_a = try readInt(data, pos, u8);
            if ((opt_mask & (1 << 3)) != 0) l.border_w = try readInt(data, pos, u8);
            if ((opt_mask & (1 << 4)) != 0) l.radius = try readInt(data, pos, u8);
            if ((opt_mask & (1 << 5)) != 0) l.pad_x = try readInt(data, pos, u8);
            if ((opt_mask & (1 << 6)) != 0) l.pad_y = try readInt(data, pos, u8);
            if ((opt_mask & (1 << 7)) != 0) l.shadow_a = try readInt(data, pos, u8);
            if ((opt_mask & (1 << 8)) != 0) l.shadow_x = @bitCast(try readInt(data, pos, u8));
            if ((opt_mask & (1 << 9)) != 0) l.shadow_y = @bitCast(try readInt(data, pos, u8));
            if ((opt_mask & (1 << 10)) != 0) l.shadow_blur = try readInt(data, pos, u8);
            if ((opt_mask & (1 << 11)) != 0) try readFixedStr(160, data, pos, &l.uikit_extra);
            if ((opt_mask & (1 << 12)) != 0) try readFixedStr(32, data, pos, &l.uikit_parent);
            if (ver >= 2) {
                try readFixedStr(32, data, pos, &l.parent);
                l.isolate = (try readInt(data, pos, u8)) != 0;
                l.rx_px = try readInt(data, pos, i16);
                l.ry_px = try readInt(data, pos, i16);
                l.ty_pct = try readInt(data, pos, i16);
                const alpha_mask = try readInt(data, pos, u8);
                if ((alpha_mask & (1 << 0)) != 0) l.fg_a = try readInt(data, pos, u8);
                if ((alpha_mask & (1 << 1)) != 0) l.bg_a = try readInt(data, pos, u8);
            }
            if (ver >= 3) {
                l.cursor_vis = (try readInt(data, pos, u8)) != 0;
                l.cursor_x = try readInt(data, pos, u16);
                l.cursor_y = try readInt(data, pos, u16);
                try readFixedStr(12, data, pos, &l.cursor_shape);
            }
            const clen: usize = if (ver >= 3)
                @intCast(try readInt(data, pos, u32))
            else
                @intCast(try readInt(data, pos, u16));
            if (clen > MAX_LAYER_CONTENT_BYTES) return error.InvalidSnapshot;
            const cslice = try readBytes(data, pos, clen);
            if (clen > 0) l.appendContent(cslice);
            tbl.layers[idx] = l;
        }

        const pcount = try readInt(data, pos, u8);
        if (pcount > MAX_PANE_PILLS) return error.InvalidSnapshot;
        var pi: u8 = 0;
        while (pi < pcount) : (pi += 1) {
            const idx = try readInt(data, pos, u8);
            if (idx >= MAX_PANE_PILLS) return error.InvalidSnapshot;
            var p: PanePill = .{ .active = true };
            p.z = try readInt(data, pos, i16);
            p.pin = (try readInt(data, pos, u8)) != 0;
            p.x = try readInt(data, pos, i32);
            p.y = try readInt(data, pos, i32);
            p.w = try readInt(data, pos, i32);
            p.h = try readInt(data, pos, i32);
            p.fill_a = try readInt(data, pos, u8);
            p.radius = try readInt(data, pos, u8);
            p.pad_x = try readInt(data, pos, u8);
            p.pad_y = try readInt(data, pos, u8);
            p.border_a = try readInt(data, pos, u8);
            p.border_w = try readInt(data, pos, u8);
            try readFixedStr(32, data, pos, &p.id);
            try readFixedStr(32, data, pos, &p.layer);
            try readFixedStr(16, data, pos, &p.fill);
            try readFixedStr(16, data, pos, &p.border);
            tbl.pills[idx] = p;
        }

        if (ver >= 4) {
            const scount = try readInt(data, pos, u16);
            if (scount > MAX_PANE_SLICES) return error.InvalidSnapshot;
            tbl.slice_count = scount;
            for (0..scount) |si| {
                var s: PaneSlice = .{ .active = true };
                s.x = try readInt(data, pos, u16);
                s.y = try readInt(data, pos, u16);
                s.len = try readInt(data, pos, u16);
                s.rows = try readInt(data, pos, u16);
                s.h_pct = try readInt(data, pos, u8);
                s.top_pct = try readInt(data, pos, u8);
                s.bot_pct = try readInt(data, pos, u8);
                s.alpha = try readInt(data, pos, u8);
                try readFixedStr(32, data, pos, &s.layer);
                try readFixedStr(8, data, pos, &s.pos);
                try readFixedStr(20, data, pos, &s.bg);
                try readFixedStr(20, data, pos, &s.top_bg);
                try readFixedStr(20, data, pos, &s.bot_bg);
                tbl.slices[si] = s;
            }
        }
    }

    pub fn encodeSnapshot(self: *const PaneLayerStore, allocator: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.appendSlice(allocator, SNAP_MAGIC);
        try out.append(allocator, SNAP_VERSION);
        try encodeTable(&out, allocator, &self.main);
        try encodeTable(&out, allocator, &self.alt);
        return out.toOwnedSlice(allocator);
    }

    pub fn decodeSnapshot(data: []const u8) !PaneLayerStore {
        var pos: usize = 0;
        const magic = try readBytes(data, &pos, SNAP_MAGIC.len);
        if (!std.mem.eql(u8, magic, SNAP_MAGIC)) return error.InvalidSnapshot;
        const ver = try readInt(data, &pos, u8);
        if (ver < 1 or ver > SNAP_VERSION) return error.InvalidSnapshot;
        var store: PaneLayerStore = .{ .dirty = true };
        errdefer store.deinit();
        try decodeTable(data, &pos, &store.main, ver);
        try decodeTable(data, &pos, &store.alt, ver);
        return store;
    }

    pub fn isCapturingOverlay(self: *const PaneLayerStore, in_alt: bool) bool {
        return self.tableConst(in_alt).draw_target != null;
    }

    pub fn captureOverlayBytes(self: *PaneLayerStore, bytes: []const u8, in_alt: bool) bool {
        const tbl = self.table(in_alt);
        const idx = tbl.draw_target orelse return false;
        if (idx >= MAX_PANE_LAYERS or !tbl.layers[idx].active) {
            tbl.draw_target = null;
            return false;
        }
        var l = &tbl.layers[idx];
        const before = l.content_len;
        l.appendContent(bytes);
        if (l.content_len != before) {
            self.dirty = true;
        }
        return true;
    }

    pub fn applyOsc44200(
        self: *PaneLayerStore,
        params: []const u8,
        in_alt: bool,
        cursor_x: u16,
        cursor_y: u16,
        sb_rows: i64,
        pane_w: u16,
        pane_h: u16,
    ) Osc44200Action {
        var it = std.mem.splitScalar(u8, params, ';');
        const op = std.mem.trim(u8, it.next() orelse return .none, " \t");
        if (op.len == 0 or std.ascii.eqlIgnoreCase(op, "ask") or std.mem.eql(u8, op, "?")) {
            return .ask;
        }
        const tbl = self.table(in_alt);
        if (std.ascii.eqlIgnoreCase(op, "reset")) {
            tbl.clear();
            self.dirty = true;
            return .none;
        }
        if (std.ascii.eqlIgnoreCase(op, "alloc")) {
            var name: FixedStr(32) = .{};
            var parent: FixedStr(32) = .{};
            var has_parent: bool = false;
            var isolate: bool = false;
            var has_isolate: bool = false;
            var z: i16 = -15;
            var has_z: bool = false;
            var plane_z: ?i16 = null;
            var pin: bool = false;
            var quiet: bool = false;
            while (it.next()) |kv| {
                const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
                const k = std.mem.trim(u8, kv[0..eq], " \t");
                const v = std.mem.trim(u8, kv[eq + 1 ..], " \t");
                if (std.mem.eql(u8, k, "name")) name.set(v) else if (std.mem.eql(u8, k, "parent") or std.mem.eql(u8, k, "p")) {
                    has_parent = true;
                    if (v.len == 0 or std.mem.eql(u8, v, "0") or std.ascii.eqlIgnoreCase(v, "none")) {
                        parent.clear();
                    } else {
                        parent.set(v);
                    }
                } else if (std.mem.eql(u8, k, "isolate") or std.mem.eql(u8, k, "stack")) {
                    if (parseBoolVal(v)) |iv| {
                        has_isolate = true;
                        isolate = iv;
                    }
                } else if (std.mem.eql(u8, k, "plane")) {
                    if (parsePlaneZ(v)) |pz| plane_z = pz;
                } else if (std.mem.eql(u8, k, "z")) {
                    if (std.fmt.parseInt(i16, v, 10)) |zv| {
                        z = zv;
                        has_z = true;
                    } else |_| {}
                } else if (std.mem.eql(u8, k, "pin")) {
                    if (parseBoolVal(v)) |pv| pin = pv;
                } else if (std.mem.eql(u8, k, "quiet") or std.mem.eql(u8, k, "noreply")) {
                    if (parseBoolVal(v)) |qv| quiet = qv;
                }
            }
            const existing = if (name.len > 0) tbl.findLayerIdx(name.slice()) else null;
            const slot_idx: usize = existing orelse blk: {
                for (tbl.layers, 0..) |l, i| {
                    if (!l.active) break :blk i;
                }
                return .none;
            };
            var l = &tbl.layers[slot_idx];
            if (!l.active) {
                l.* = .{};
                l.active = true;
                l.id = @intCast(slot_idx + 1);
            }
            if (name.len > 0) {
                l.name = name;
            } else if (l.name.len == 0) {
                var nbuf: [16]u8 = undefined;
                const def = std.fmt.bufPrint(&nbuf, "l{d}", .{l.id}) catch "l";
                l.name.set(def);
            }
            if (has_parent) l.parent = parent;
            if (has_isolate) l.isolate = isolate;
            const eff_alloc_z: i16 = if (has_z) z else (plane_z orelse z);
            l.z = clampStackZ(eff_alloc_z);
            l.pin = pin;
            l.vis = true;
            self.dirty = true;
            if (quiet) return .none;
            return .{ .allocated = .{ .id = l.id, .name = l.name } };
        }
        if (std.ascii.eqlIgnoreCase(op, "free")) {
            var target: []const u8 = "";
            while (it.next()) |kv| {
                const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
                const k = std.mem.trim(u8, kv[0..eq], " \t");
                const v = std.mem.trim(u8, kv[eq + 1 ..], " \t");
                if (std.mem.eql(u8, k, "layer") or std.mem.eql(u8, k, "name") or std.mem.eql(u8, k, "id")) {
                    target = v;
                }
            }
            if (tbl.findLayerIdx(target)) |idx| {
                const lname = tbl.layers[idx].name;
                tbl.removePillsForLayer(lname.slice());
                if (tbl.draw_target == idx) tbl.draw_target = null;
                tbl.layers[idx].deinitContent();
                tbl.layers[idx] = .{};
                self.dirty = true;
            }
            return .none;
        }
        if (std.ascii.eqlIgnoreCase(op, "clear")) {
            var target: []const u8 = "";
            while (it.next()) |kv| {
                const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
                const k = std.mem.trim(u8, kv[0..eq], " \t");
                const v = std.mem.trim(u8, kv[eq + 1 ..], " \t");
                if (std.mem.eql(u8, k, "layer") or std.mem.eql(u8, k, "name") or std.mem.eql(u8, k, "id")) {
                    target = v;
                }
            }
            if (tbl.findLayerIdx(target)) |idx| {
                tbl.layers[idx].clearContent();
                self.dirty = true;
            }
            return .none;
        }
        if (std.ascii.eqlIgnoreCase(op, "cfg")) {
            var target: []const u8 = "";
            var scan = std.mem.splitScalar(u8, params, ';');
            _ = scan.next();
            while (scan.next()) |kv| {
                const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
                const k = std.mem.trim(u8, kv[0..eq], " \t");
                const v = std.mem.trim(u8, kv[eq + 1 ..], " \t");
                if (std.mem.eql(u8, k, "layer") or std.mem.eql(u8, k, "name") or std.mem.eql(u8, k, "id")) {
                    target = v;
                    break;
                }
            }
            const idx = tbl.findLayerIdx(target) orelse return .none;
            var l = &tbl.layers[idx];
            var rx_expr: ?CurAnchorVal = null;
            var ry_expr: ?CurAnchorVal = null;
            var cfg_has_z: bool = false;
            var cfg_plane_z: ?i16 = null;
            while (it.next()) |kv| {
                const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
                const k = std.mem.trim(u8, kv[0..eq], " \t");
                const v = std.mem.trim(u8, kv[eq + 1 ..], " \t");
                if (std.mem.eql(u8, k, "z")) {
                    if (std.fmt.parseInt(i16, v, 10)) |zv| {
                        l.z = clampStackZ(zv);
                        cfg_has_z = true;
                    } else |_| {}
                } else if (std.mem.eql(u8, k, "plane")) {
                    if (parsePlaneZ(v)) |pz| cfg_plane_z = pz;
                } else if (std.mem.eql(u8, k, "parent") or std.mem.eql(u8, k, "p")) {
                    if (v.len == 0 or std.mem.eql(u8, v, "0") or std.ascii.eqlIgnoreCase(v, "none")) {
                        l.parent.clear();
                    } else {
                        l.parent.set(v);
                    }
                } else if (std.mem.eql(u8, k, "isolate") or std.mem.eql(u8, k, "stack")) {
                    if (parseBoolVal(v)) |iv| l.isolate = iv;
                } else if (std.mem.eql(u8, k, "pin")) {
                    if (parseBoolVal(v)) |pv| l.pin = pv;
                } else if (std.mem.eql(u8, k, "vis")) {
                    if (parseBoolVal(v)) |vv| l.vis = vv;
                } else if (std.mem.eql(u8, k, "local")) {
                    if (parseBoolVal(v)) |lv| l.local_coords = lv;
                } else if (std.mem.eql(u8, k, "clip")) {
                    if (parseBoolVal(v)) |cv| l.clip = cv;
                } else if (std.mem.eql(u8, k, "rx")) {
                    rx_expr = parseAxisExpr(v, @intCast(cursor_x), @intCast(pane_w));
                } else if (std.mem.eql(u8, k, "ry")) {
                    ry_expr = parseAxisExpr(v, @intCast(cursor_y), @intCast(pane_h));
                } else if (std.mem.eql(u8, k, "ty")) {
                    if (std.mem.endsWith(u8, v, "%")) {
                        if (std.fmt.parseInt(i16, v[0 .. v.len - 1], 10)) |tp| l.ty_pct = tp else |_| {}
                    }
                } else if (std.mem.eql(u8, k, "fg_a")) {
                    if (std.ascii.eqlIgnoreCase(v, "auto")) {
                        l.fg_a = null;
                    } else if (std.fmt.parseInt(u8, v, 10)) |fa| {
                        l.fg_a = @min(fa, 100);
                    } else |_| {}
                } else if (std.mem.eql(u8, k, "bg_a")) {
                    if (std.ascii.eqlIgnoreCase(v, "auto")) {
                        l.bg_a = null;
                    } else if (std.fmt.parseInt(u8, v, 10)) |ba| {
                        l.bg_a = @min(ba, 100);
                    } else |_| {}
                } else if (std.mem.eql(u8, k, "rw")) {
                    if (parseAxisExpr(v, 0, @intCast(pane_w))) |e| l.rw = @max(0, e.value);
                } else if (std.mem.eql(u8, k, "rh")) {
                    if (parseAxisExpr(v, 0, @intCast(pane_h))) |e| l.rh = @max(1, e.value);
                } else if (std.mem.eql(u8, k, "cursor_vis")) {
                    if (parseBoolVal(v)) |cv| l.cursor_vis = cv;
                } else if (std.mem.eql(u8, k, "cursor_x")) {
                    if (std.fmt.parseInt(u16, v, 10)) |cx| l.cursor_x = cx else |_| {}
                } else if (std.mem.eql(u8, k, "cursor_y")) {
                    if (std.fmt.parseInt(u16, v, 10)) |cy| l.cursor_y = cy else |_| {}
                } else if (std.mem.eql(u8, k, "cursor_shape")) {
                    l.cursor_shape.set(v);
                } else if (std.mem.eql(u8, k, "panel_bg")) {
                    l.panel_bg.set(v);
                } else if (std.mem.eql(u8, k, "panel_bg2")) {
                    l.panel_bg2.set(v);
                } else if (std.mem.eql(u8, k, "panel_grad") or std.mem.eql(u8, k, "pgrad")) {
                    l.panel_grad.set(v);
                } else if (std.mem.eql(u8, k, "panel_a")) {
                    if (std.fmt.parseInt(u8, v, 10)) |n| l.panel_a = n else |_| {}
                } else if (std.mem.eql(u8, k, "backdrop_blur")) {
                    if (std.fmt.parseInt(u8, v, 10)) |n| l.backdrop_blur = n else |_| {}
                } else if (std.mem.eql(u8, k, "border")) {
                    l.border.set(v);
                } else if (std.mem.eql(u8, k, "border_a")) {
                    if (std.fmt.parseInt(u8, v, 10)) |n| l.border_a = n else |_| {}
                } else if (std.mem.eql(u8, k, "border_w")) {
                    if (std.fmt.parseInt(u8, v, 10)) |n| l.border_w = n else |_| {}
                } else if (std.mem.eql(u8, k, "radius")) {
                    if (std.fmt.parseInt(u8, v, 10)) |n| l.radius = n else |_| {}
                } else if (std.mem.eql(u8, k, "pad_x")) {
                    if (std.fmt.parseInt(u8, v, 10)) |n| l.pad_x = n else |_| {}
                } else if (std.mem.eql(u8, k, "pad_y")) {
                    if (std.fmt.parseInt(u8, v, 10)) |n| l.pad_y = n else |_| {}
                } else if (std.mem.eql(u8, k, "shadow_rgb") or std.mem.eql(u8, k, "shc")) {
                    l.shadow.set(v);
                } else if (std.mem.eql(u8, k, "shadow_a") or std.mem.eql(u8, k, "sha")) {
                    if (std.fmt.parseInt(u8, v, 10)) |n| l.shadow_a = n else |_| {}
                } else if (std.mem.eql(u8, k, "shadow_dx") or std.mem.eql(u8, k, "shx")) {
                    if (std.fmt.parseInt(i8, v, 10)) |n| l.shadow_x = n else |_| {}
                } else if (std.mem.eql(u8, k, "shadow_dy") or std.mem.eql(u8, k, "shy")) {
                    if (std.fmt.parseInt(i8, v, 10)) |n| l.shadow_y = n else |_| {}
                } else if (std.mem.eql(u8, k, "shadow") or std.mem.eql(u8, k, "shadow_blur")) {
                    if (std.fmt.parseInt(u8, v, 10)) |n| l.shadow_blur = n else |_| {}
                } else if (std.mem.eql(u8, k, "dur")) {
                    l.dur.set(v);
                } else if (std.mem.eql(u8, k, "ease")) {
                    l.ease.set(v);
                }
            }
            if (!cfg_has_z) {
                if (cfg_plane_z) |pz| l.z = clampStackZ(pz);
            }
            if (rx_expr) |e| {
                l.rx = if (e.is_cur) @as(i32, @intCast(cursor_x)) + e.value else e.value;
                l.rx_px = e.px;
            }
            if (ry_expr) |e| {
                l.ry_px = e.px;
                if (e.is_cur) {
                    if (l.pin) {
                        l.has_anchor_srow = false;
                        l.ry = @as(i32, @intCast(cursor_y)) + e.value;
                    } else {
                        l.has_anchor_srow = true;
                        l.anchor_srow = sb_rows + @as(i64, @intCast(cursor_y)) + e.value;
                    }
                } else {
                    l.has_anchor_srow = false;
                    l.ry = e.value;
                }
            }
            self.dirty = true;
            return .none;
        }
        return .none;
    }

    pub fn applyOsc44201(self: *PaneLayerStore, params: []const u8, in_alt: bool) void {
        var it = std.mem.splitScalar(u8, params, ';');
        const op = std.mem.trim(u8, it.next() orelse return, " \t");
        const tbl = self.table(in_alt);
        if (std.ascii.eqlIgnoreCase(op, "end")) {
            tbl.draw_target = null;
            return;
        }
        if (std.ascii.eqlIgnoreCase(op, "use")) {
            var target: []const u8 = "";
            while (it.next()) |kv| {
                const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
                const k = std.mem.trim(u8, kv[0..eq], " \t");
                const v = std.mem.trim(u8, kv[eq + 1 ..], " \t");
                if (std.mem.eql(u8, k, "layer") or std.mem.eql(u8, k, "name") or std.mem.eql(u8, k, "id")) {
                    target = v;
                }
            }
            if (tbl.findLayerIdx(target)) |idx| {
                tbl.draw_target = idx;
                tbl.layers[idx].clearContent();
                self.dirty = true;
            }
        }
    }

    fn nextEscapedSemi(s: []const u8, pos: *usize) ?[]const u8 {
        if (pos.* > s.len) return null;
        if (pos.* == s.len) {
            pos.* = s.len + 1;
            return "";
        }
        const start = pos.*;
        var i = start;
        var esc = false;
        while (i < s.len) : (i += 1) {
            const c = s[i];
            if (esc) {
                esc = false;
                continue;
            }
            if (c == '\\') {
                esc = true;
                continue;
            }
            if (c == ';') {
                pos.* = i + 1;
                return s[start..i];
            }
        }
        pos.* = s.len + 1;
        return s[start..s.len];
    }

    pub fn applyOsc44600(self: *PaneLayerStore, params: []const u8, in_alt: bool) bool {
        var pos: usize = 0;
        const op = std.mem.trim(u8, nextEscapedSemi(params, &pos) orelse return false, " \t");
        const tbl = self.table(in_alt);
        if (std.ascii.eqlIgnoreCase(op, "set")) {
            var target_layer: []const u8 = "";
            var role: []const u8 = "";
            var state_v: []const u8 = "";
            var parent_v: []const u8 = "";
            var extra_buf: [160]u8 = undefined;
            var extra_w = std.Io.Writer.fixed(&extra_buf);
            while (nextEscapedSemi(params, &pos)) |kv| {
                const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
                const k = std.mem.trim(u8, kv[0..eq], " \t");
                const v = std.mem.trim(u8, kv[eq + 1 ..], " \t");
                if (std.mem.eql(u8, k, "layer")) {
                    target_layer = v;
                } else if (std.mem.eql(u8, k, "role")) {
                    role = v;
                } else if (std.mem.eql(u8, k, "state")) {
                    state_v = v;
                } else if (std.mem.eql(u8, k, "parent")) {
                    parent_v = v;
                } else if (std.mem.eql(u8, k, "id") or std.mem.eql(u8, k, "z") or std.mem.eql(u8, k, "anim")) {
                    // Re-emitted by proxy with translated outer identity/z.
                } else if (k.len > 0 and v.len > 0) {
                    extra_w.print(";{s}={s}", .{ k, v }) catch {};
                }
            }
            if (target_layer.len == 0) return false;
            if (tbl.findLayerIdx(target_layer)) |idx| {
                var l = &tbl.layers[idx];
                if (role.len > 0) l.uikit_role.set(role) else if (l.uikit_role.len == 0) l.uikit_role.set("panel");
                if (state_v.len > 0) l.uikit_state.set(state_v) else if (l.uikit_state.len == 0) l.uikit_state.set("focused");
                if (parent_v.len > 0) l.uikit_parent.set(parent_v) else l.uikit_parent.clear();
                l.uikit_extra.set(extra_w.buffered());
                self.dirty = true;
            }
            return true;
        }
        if (std.ascii.eqlIgnoreCase(op, "del")) {
            var target_id: []const u8 = "";
            while (nextEscapedSemi(params, &pos)) |kv| {
                const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
                const k = std.mem.trim(u8, kv[0..eq], " \t");
                const v = std.mem.trim(u8, kv[eq + 1 ..], " \t");
                if (std.mem.eql(u8, k, "id") or std.mem.eql(u8, k, "layer")) target_id = v;
            }
            if (target_id.len > 0) {
                if (tbl.findLayerIdx(target_id)) |idx| {
                    tbl.layers[idx].uikit_role.clear();
                    tbl.layers[idx].uikit_state.clear();
                    tbl.layers[idx].uikit_parent.clear();
                    tbl.layers[idx].uikit_extra.clear();
                    self.dirty = true;
                    return true;
                }
            }
        }
        return false;
    }

    pub fn applyOsc44205(self: *PaneLayerStore, params: []const u8, in_alt: bool) void {
        var it = std.mem.splitScalar(u8, params, ';');
        const op = std.mem.trim(u8, it.next() orelse return, " \t");
        const tbl = self.table(in_alt);
        var target: []const u8 = "";
        var path: []const u8 = "";
        while (it.next()) |kv| {
            const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
            const k = std.mem.trim(u8, kv[0..eq], " \t");
            const v = std.mem.trim(u8, kv[eq + 1 ..], " \t");
            if (std.mem.eql(u8, k, "layer") or std.mem.eql(u8, k, "name")) target = v else if (std.mem.eql(u8, k, "path")) path = v;
        }
        const idx = tbl.findLayerIdx(target) orelse return;
        if (std.ascii.eqlIgnoreCase(op, "set")) {
            tbl.layers[idx].shader.set(path);
            self.dirty = true;
        } else if (std.ascii.eqlIgnoreCase(op, "clear")) {
            tbl.layers[idx].shader.clear();
            self.dirty = true;
        }
    }

    pub fn applyOsc44104(
        self: *PaneLayerStore,
        params: []const u8,
        in_alt: bool,
        cursor_y: u16,
        pane_w: u16,
        pane_h: u16,
    ) Osc44104Action {
        var it = std.mem.splitScalar(u8, params, ';');
        const op = std.mem.trim(u8, it.next() orelse return .none, " \t");
        if (op.len == 0) return .none;
        if (std.ascii.eqlIgnoreCase(op, "ask") or std.mem.eql(u8, op, "?")) return .ask;

        const tbl = self.table(in_alt);
        if (std.ascii.eqlIgnoreCase(op, "clear")) {
            var layer_ref: []const u8 = "";
            var all_layers = false;
            while (it.next()) |tok| {
                const t = std.mem.trim(u8, tok, " \t");
                if (std.mem.indexOfScalar(u8, t, '=')) |eq| {
                    const k = std.mem.trim(u8, t[0..eq], " \t");
                    const v = std.mem.trim(u8, t[eq + 1 ..], " \t");
                    if (std.ascii.eqlIgnoreCase(k, "layer") or std.ascii.eqlIgnoreCase(k, "l")) {
                        if (std.mem.eql(u8, v, "*") or std.ascii.eqlIgnoreCase(v, "all")) {
                            all_layers = true;
                        } else {
                            layer_ref = v;
                        }
                    }
                } else if (std.mem.eql(u8, t, "*") or std.ascii.eqlIgnoreCase(t, "all")) {
                    all_layers = true;
                } else if (t.len > 0) {
                    layer_ref = t;
                }
            }
            if (all_layers or layer_ref.len == 0) {
                tbl.slices = @splat(.{});
                tbl.slice_count = 0;
            } else {
                tbl.removeSlicesForLayer(layer_ref);
            }
            self.dirty = true;
            return .none;
        }

        if (std.ascii.eqlIgnoreCase(op, "del") or std.ascii.eqlIgnoreCase(op, "erase")) {
            var layer_ref: []const u8 = "0";
            var x0: u16 = 0;
            var y0: u16 = cursor_y;
            var len: u16 = pane_w;
            var rows: u16 = 1;
            while (it.next()) |tok| {
                const eq = std.mem.indexOfScalar(u8, tok, '=') orelse continue;
                const k = std.mem.trim(u8, tok[0..eq], " \t");
                const v = std.mem.trim(u8, tok[eq + 1 ..], " \t");
                if (std.ascii.eqlIgnoreCase(k, "layer") or std.ascii.eqlIgnoreCase(k, "l")) {
                    layer_ref = v;
                } else if (std.ascii.eqlIgnoreCase(k, "x")) {
                    x0 = std.fmt.parseInt(u16, v, 10) catch x0;
                } else if (std.ascii.eqlIgnoreCase(k, "y")) {
                    y0 = std.fmt.parseInt(u16, v, 10) catch y0;
                } else if (std.ascii.eqlIgnoreCase(k, "len") or std.ascii.eqlIgnoreCase(k, "w")) {
                    len = std.fmt.parseInt(u16, v, 10) catch len;
                } else if (std.ascii.eqlIgnoreCase(k, "rows") or std.ascii.eqlIgnoreCase(k, "rh")) {
                    rows = std.fmt.parseInt(u16, v, 10) catch rows;
                }
            }
            const x1 = x0 +| len;
            const y1 = y0 +| rows;
            const want_l0 = layer_ref.len == 0 or std.mem.eql(u8, layer_ref, "0");
            var write_idx: usize = 0;
            const n: usize = tbl.slice_count;
            for (0..n) |i| {
                const s = tbl.slices[i];
                if (!s.active) continue;
                const s_l0 = s.layer.len == 0 or std.mem.eql(u8, s.layer.slice(), "0");
                const same_l = if (want_l0) s_l0 else std.mem.eql(u8, s.layer.slice(), layer_ref);
                const overlaps = same_l and s.x < x1 and (s.x +| s.len) > x0 and s.y < y1 and (s.y +| s.rows) > y0;
                if (!overlaps) {
                    tbl.slices[write_idx] = s;
                    write_idx += 1;
                }
            }
            for (write_idx..n) |i| tbl.slices[i] = .{};
            tbl.slice_count = @intCast(write_idx);
            self.dirty = true;
            return .none;
        }

        if (std.ascii.eqlIgnoreCase(op, "span") or std.ascii.eqlIgnoreCase(op, "row")) {
            var s = PaneSlice{
                .active = true,
                .y = cursor_y,
                .len = pane_w,
                .rows = 1,
                .h_pct = 50,
                .top_pct = 35,
                .bot_pct = 35,
                .alpha = 100,
            };
            s.pos.set("bottom");
            var has_len = false;
            var has_h = false;
            while (it.next()) |tok| {
                const eq = std.mem.indexOfScalar(u8, tok, '=') orelse continue;
                const k = std.mem.trim(u8, tok[0..eq], " \t");
                const v = std.mem.trim(u8, tok[eq + 1 ..], " \t");
                if (std.ascii.eqlIgnoreCase(k, "layer") or std.ascii.eqlIgnoreCase(k, "l")) {
                    if (!std.mem.eql(u8, v, "0")) s.layer.set(v);
                } else if (std.ascii.eqlIgnoreCase(k, "x")) {
                    s.x = std.fmt.parseInt(u16, v, 10) catch continue;
                } else if (std.ascii.eqlIgnoreCase(k, "y")) {
                    s.y = std.fmt.parseInt(u16, v, 10) catch continue;
                } else if (std.ascii.eqlIgnoreCase(k, "len") or std.ascii.eqlIgnoreCase(k, "w")) {
                    s.len = std.fmt.parseInt(u16, v, 10) catch continue;
                    has_len = true;
                } else if (std.ascii.eqlIgnoreCase(k, "rows") or std.ascii.eqlIgnoreCase(k, "rh")) {
                    s.rows = @max(@as(u16, 1), std.fmt.parseInt(u16, v, 10) catch 1);
                } else if (std.ascii.eqlIgnoreCase(k, "pos") or std.ascii.eqlIgnoreCase(k, "p")) {
                    s.pos.set(v);
                } else if (std.ascii.eqlIgnoreCase(k, "h") or std.ascii.eqlIgnoreCase(k, "height")) {
                    s.h_pct = std.math.clamp(std.fmt.parseInt(u8, v, 10) catch 50, 1, 100);
                    has_h = true;
                } else if (std.ascii.eqlIgnoreCase(k, "top") or std.ascii.eqlIgnoreCase(k, "t")) {
                    s.top_pct = std.math.clamp(std.fmt.parseInt(u8, v, 10) catch 35, 1, 50);
                } else if (std.ascii.eqlIgnoreCase(k, "bot") or std.ascii.eqlIgnoreCase(k, "bottom") or std.ascii.eqlIgnoreCase(k, "b")) {
                    s.bot_pct = std.math.clamp(std.fmt.parseInt(u8, v, 10) catch 35, 1, 50);
                } else if (std.ascii.eqlIgnoreCase(k, "bg") or std.ascii.eqlIgnoreCase(k, "color") or std.ascii.eqlIgnoreCase(k, "c")) {
                    s.bg.set(v);
                } else if (std.ascii.eqlIgnoreCase(k, "top_bg") or std.ascii.eqlIgnoreCase(k, "tbg")) {
                    s.top_bg.set(v);
                } else if (std.ascii.eqlIgnoreCase(k, "bot_bg") or std.ascii.eqlIgnoreCase(k, "bbg")) {
                    s.bot_bg.set(v);
                } else if (std.ascii.eqlIgnoreCase(k, "a") or std.ascii.eqlIgnoreCase(k, "alpha")) {
                    s.alpha = std.math.clamp(std.fmt.parseInt(u8, v, 10) catch 100, 0, 100);
                }
            }
            if (!has_h and std.ascii.eqlIgnoreCase(s.pos.slice(), "mid")) {
                s.h_pct = 15;
            }
            if (!has_len) {
                s.len = if (pane_w > s.x) pane_w - s.x else 0;
            }
            if (s.len == 0 or s.rows == 0 or (pane_h > 0 and s.y >= pane_h)) return .none;
            if (tbl.slice_count >= MAX_PANE_SLICES) {
                std.mem.copyForwards(PaneSlice, tbl.slices[0 .. MAX_PANE_SLICES - 1], tbl.slices[1..MAX_PANE_SLICES]);
                tbl.slice_count = MAX_PANE_SLICES - 1;
            }
            tbl.slices[tbl.slice_count] = s;
            tbl.slice_count += 1;
            self.dirty = true;
        }
        return .none;
    }

    pub fn applyOsc44300(self: *PaneLayerStore, params: []const u8, in_alt: bool) void {
        var it = std.mem.splitScalar(u8, params, ';');
        const op = std.mem.trim(u8, it.next() orelse return, " \t");
        const tbl = self.table(in_alt);
        if (std.ascii.eqlIgnoreCase(op, "clear")) {
            var layer_filter: []const u8 = "";
            while (it.next()) |kv| {
                const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
                const k = std.mem.trim(u8, kv[0..eq], " \t");
                const v = std.mem.trim(u8, kv[eq + 1 ..], " \t");
                if (std.mem.eql(u8, k, "layer")) layer_filter = v;
            }
            if (layer_filter.len > 0) {
                tbl.removePillsForLayer(layer_filter);
            } else {
                tbl.pills = @splat(.{});
            }
            self.dirty = true;
            return;
        }
        if (std.ascii.eqlIgnoreCase(op, "del")) {
            while (it.next()) |kv| {
                const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
                const k = std.mem.trim(u8, kv[0..eq], " \t");
                const v = std.mem.trim(u8, kv[eq + 1 ..], " \t");
                if (std.mem.eql(u8, k, "id")) {
                    for (&tbl.pills) |*p| {
                        if (p.active and std.mem.eql(u8, p.id.slice(), v)) {
                            p.active = false;
                            self.dirty = true;
                        }
                    }
                }
            }
            return;
        }
        if (std.ascii.eqlIgnoreCase(op, "rect")) {
            var pill = PanePill{ .active = true };
            while (it.next()) |kv| {
                const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
                const k = std.mem.trim(u8, kv[0..eq], " \t");
                const v = std.mem.trim(u8, kv[eq + 1 ..], " \t");
                if (std.mem.eql(u8, k, "id")) pill.id.set(v) else if (std.mem.eql(u8, k, "layer")) pill.layer.set(v) else if (std.mem.eql(u8, k, "z")) {
                    if (std.fmt.parseInt(i16, v, 10)) |n| pill.z = n else |_| {}
                } else if (std.mem.eql(u8, k, "pin")) {
                    if (parseBoolVal(v)) |b| pill.pin = b;
                } else if (std.mem.eql(u8, k, "x")) {
                    if (parseCellInt(v)) |n| pill.x = n;
                } else if (std.mem.eql(u8, k, "y")) {
                    if (parseCellInt(v)) |n| pill.y = n;
                } else if (std.mem.eql(u8, k, "w")) {
                    if (parseCellInt(v)) |n| pill.w = n;
                } else if (std.mem.eql(u8, k, "h")) {
                    if (parseCellInt(v)) |n| pill.h = n;
                } else if (std.mem.eql(u8, k, "fill")) {
                    pill.fill.set(v);
                } else if (std.mem.eql(u8, k, "fill_a") or std.mem.eql(u8, k, "fa")) {
                    if (std.fmt.parseInt(u8, v, 10)) |n| pill.fill_a = n else |_| {}
                } else if (std.mem.eql(u8, k, "radius") or std.mem.eql(u8, k, "r")) {
                    if (std.fmt.parseInt(u8, v, 10)) |n| pill.radius = n else |_| {}
                } else if (std.mem.eql(u8, k, "pad_x")) {
                    if (std.fmt.parseInt(u8, v, 10)) |n| pill.pad_x = n else |_| {}
                } else if (std.mem.eql(u8, k, "pad_y")) {
                    if (std.fmt.parseInt(u8, v, 10)) |n| pill.pad_y = n else |_| {}
                } else if (std.mem.eql(u8, k, "border") or std.mem.eql(u8, k, "stroke")) {
                    pill.border.set(v);
                } else if (std.mem.eql(u8, k, "border_a") or std.mem.eql(u8, k, "sa")) {
                    if (std.fmt.parseInt(u8, v, 10)) |n| pill.border_a = n else |_| {}
                } else if (std.mem.eql(u8, k, "border_w") or std.mem.eql(u8, k, "sw")) {
                    if (std.fmt.parseInt(u8, v, 10)) |n| pill.border_w = n else |_| {}
                }
            }
            if (pill.layer.len == 0 or pill.w <= 0) return;
            for (&tbl.pills) |*slot| {
                if (slot.active and pill.id.len > 0 and std.mem.eql(u8, slot.id.slice(), pill.id.slice())) {
                    slot.* = pill;
                    self.dirty = true;
                    return;
                }
            }
            for (&tbl.pills) |*slot| {
                if (!slot.active) {
                    slot.* = pill;
                    self.dirty = true;
                    return;
                }
            }
        }
    }
};

pub const OuterPlacement = struct {
    x: u16,
    y: u16,
    w: u16,
    h: u16,
    pad_x: ?u8,
    pad_y: ?u8,
    clip_dx: i32,
    clip_dy: i32,
};

pub fn computeOuterPlacement(
    layer: *const PaneLayer,
    vp: PaneViewport,
    occluders: []const Rect,
) ?OuterPlacement {
    if (!layer.active or !layer.vis or vp.w == 0 or vp.h == 0) return null;
    if (vp.hide_cursor_layers) return null;

    const base_y: i64 = if (layer.has_anchor_srow and !layer.pin)
        layer.anchor_srow - vp.viewport_top
    else
        @as(i64, layer.ry);
    const local_y: i64 = base_y + vp.projected_dy;
    const local_x: i64 = @as(i64, layer.rx);
    const raw_w: i64 = if (layer.rw > 0) @as(i64, layer.rw) else @as(i64, vp.w);
    const raw_h: i64 = @max(@as(i64, 1), @as(i64, layer.rh));

    const x0 = @max(@as(i64, 0), local_x);
    const y0 = @max(@as(i64, 0), local_y);
    const x1 = @min(@as(i64, vp.w), local_x + raw_w);
    const y1 = @min(@as(i64, vp.h), local_y + raw_h);
    if (x1 <= x0 or y1 <= y0) return null;

    const out_rect = Rect{
        .x = vp.x + @as(u16, @intCast(x0)),
        .y = vp.y + @as(u16, @intCast(y0)),
        .w = @intCast(x1 - x0),
        .h = @intCast(y1 - y0),
    };

    for (occluders) |occ| {
        if (out_rect.overlaps(occ)) return null;
    }

    var pad_x = layer.pad_x;
    var pad_y = layer.pad_y;
    const is_inner_prompt = std.mem.eql(u8, layer.name.slice(), "oslo.prompt.left") or
        std.mem.eql(u8, layer.name.slice(), "oslo.prompt.right");
    if ((vp.has_left_split and x0 == 0) or (vp.has_right_split and x1 == vp.w)) {
        const cap_x: u8 = if (is_inner_prompt) 0 else 3;
        if (pad_x) |px| pad_x = @min(px, cap_x);
    }
    if ((vp.has_top_split and y0 == 0) or (vp.has_bottom_split and y1 == vp.h)) {
        const cap_y: u8 = if (is_inner_prompt) 0 else 3;
        if (pad_y) |py| pad_y = @min(py, cap_y);
    }

    return .{
        .x = out_rect.x,
        .y = out_rect.y,
        .w = out_rect.w,
        .h = out_rect.h,
        .pad_x = pad_x,
        .pad_y = pad_y,
        .clip_dx = @intCast(x0 - local_x),
        .clip_dy = @intCast(y0 - local_y),
    };
}

fn effectiveUikitRole(l: *const PaneLayer) []const u8 {
    if (l.uikit_role.len > 0) return l.uikit_role.slice();
    const nm = l.name.slice();
    if (std.mem.eql(u8, nm, "oslo.prompt")) return "prompt";
    if (std.mem.eql(u8, nm, "oslo.prompt.left")) return "prompt_left";
    if (std.mem.eql(u8, nm, "oslo.prompt.right")) return "prompt_right";
    return "";
}

pub fn formatOuterName(buf: *[32]u8, uuid: [32]u8, local_name: []const u8) []const u8 {
    var short_buf: [20]u8 = undefined;
    var short_len: usize = 0;
    for (local_name) |ch| {
        if (short_len >= short_buf.len) break;
        const ok = (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or ch == '.' or ch == '_' or ch == '-';
        short_buf[short_len] = if (ok) ch else '_';
        short_len += 1;
    }
    const suffix = if (short_len > 0) short_buf[0..short_len] else "l";
    return std.fmt.bufPrint(buf, "p.{s}.{s}", .{ uuid[0..6], suffix }) catch "p.layer";
}

const ActiveOuterSlot = struct {
    active: bool = false,
    seen: bool = false,
    outer_name: FixedStr(32) = .{},
    parent_name: FixedStr(32) = .{},
    was_isolated: bool = false,
    cfg_hash: u64 = 0,
    content_hash: u64 = 0,
    shader_hash: u64 = 0,
    pills_hash: u64 = 0,
    pill_count: u8 = 0,
    uikit_hash: u64 = 0,
    has_uikit: bool = false,
};

fn overlayRank(tbl: *const ScreenTable, target_z: i16) i16 {
    var rank: i16 = 0;
    var seen: [MAX_PANE_LAYERS]i16 = undefined;
    var seen_len: usize = 0;
    for (tbl.layers) |other| {
        if (!other.active or other.z < 0 or other.z >= target_z) continue;
        var dup = false;
        for (seen[0..seen_len]) |s| {
            if (s == other.z) {
                dup = true;
                break;
            }
        }
        if (!dup and seen_len < seen.len) {
            seen[seen_len] = other.z;
            seen_len += 1;
            rank += 1;
        }
    }
    return rank;
}

const ActivePaneSliceSlot = struct {
    active: bool = false,
    seen: bool = false,
    uuid: [32]u8 = @splat(0),
    target_layer: FixedStr(32) = .{},
    x: u16 = 0,
    y: u16 = 0,
    w: u16 = 0,
    h: u16 = 0,
    hash: u64 = 0,
};

pub const PaneLayerProxy = struct {
    slots: [MAX_ACTIVE_OUTER]ActiveOuterSlot = @splat(.{}),
    slice_slots: [MAX_ACTIVE_SLICE_PANES]ActivePaneSliceSlot = @splat(.{}),
    pending: std.ArrayList(u8) = .empty,

    pub fn deinit(self: *PaneLayerProxy, allocator: std.mem.Allocator) void {
        self.pending.deinit(allocator);
    }

    pub fn beginFrame(self: *PaneLayerProxy) void {
        self.pending.clearRetainingCapacity();
        for (&self.slots) |*s| {
            s.seen = false;
        }
        for (&self.slice_slots) |*ss| {
            ss.seen = false;
        }
    }

    fn findOrAllocSliceSlot(self: *PaneLayerProxy, uuid: [32]u8) ?*ActivePaneSliceSlot {
        for (&self.slice_slots) |*ss| {
            if (ss.active and std.mem.eql(u8, &ss.uuid, &uuid)) return ss;
        }
        for (&self.slice_slots) |*ss| {
            if (!ss.active) {
                ss.* = .{ .active = true, .seen = true, .uuid = uuid };
                return ss;
            }
        }
        return null;
    }

    fn appendSliceClear(out: *std.ArrayList(u8), allocator: std.mem.Allocator, ss: *const ActivePaneSliceSlot) !void {
        if (ss.target_layer.len > 0) {
            try appendFmt(out, allocator, "\x1b]44104;clear;layer={s}\x1b\\", .{ss.target_layer.slice()});
        } else if (ss.w > 0 and ss.h > 0) {
            try appendFmt(out, allocator, "\x1b]44104;del;layer=0;x={d};y={d};len={d};rows={d}\x1b\\", .{ ss.x, ss.y, ss.w, ss.h });
        }
    }

    fn writeSliceClear(writer: anytype, ss: *const ActivePaneSliceSlot) !void {
        if (ss.target_layer.len > 0) {
            try writer.print("\x1b]44104;clear;layer={s}\x1b\\", .{ss.target_layer.slice()});
        } else if (ss.w > 0 and ss.h > 0) {
            try writer.print("\x1b]44104;del;layer=0;x={d};y={d};len={d};rows={d}\x1b\\", .{ ss.x, ss.y, ss.w, ss.h });
        }
    }

    fn appendOneSliceSpan(
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
        target_layer: []const u8,
        x: u16,
        y: u16,
        len: u16,
        rows: u16,
        s: *const PaneSlice,
    ) !void {
        var buf: [256]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        if (target_layer.len > 0) {
            try w.print("\x1b]44104;span;layer={s};x={d};y={d};len={d}", .{ target_layer, x, y, len });
        } else {
            try w.print("\x1b]44104;span;layer=0;x={d};y={d};len={d}", .{ x, y, len });
        }
        if (rows > 1) try w.print(";rows={d}", .{rows});
        const pos = if (s.pos.len > 0) s.pos.slice() else "bottom";
        try w.print(";pos={s}", .{pos});
        if (std.ascii.eqlIgnoreCase(pos, "split")) {
            try w.print(";top={d};bot={d}", .{ s.top_pct, s.bot_pct });
            if (s.top_bg.len > 0) try w.print(";top_bg={s}", .{s.top_bg.slice()});
            if (s.bot_bg.len > 0) try w.print(";bot_bg={s}", .{s.bot_bg.slice()});
        } else {
            try w.print(";h={d}", .{s.h_pct});
            if (s.bg.len > 0) try w.print(";bg={s}", .{s.bg.slice()});
        }
        if (s.alpha != 100) try w.print(";a={d}", .{s.alpha});
        try w.writeAll("\x1b\\");
        try out.appendSlice(allocator, w.buffered());
    }

    fn syncPaneSlices(
        self: *PaneLayerProxy,
        allocator: std.mem.Allocator,
        tbl: *const ScreenTable,
        vp: PaneViewport,
        occluders: []const Rect,
    ) !void {
        if (vp.w == 0 or vp.h == 0 or tbl.slice_count == 0) return;

        var emitted: std.ArrayList(u8) = .empty;
        defer emitted.deinit(allocator);
        const target = vp.parent_layer.slice();

        for (tbl.slices[0..tbl.slice_count]) |*s| {
            if (!s.active or s.len == 0 or s.rows == 0) continue;
            if (s.layer.len > 0 and !std.mem.eql(u8, s.layer.slice(), "0")) continue;
            if (s.x >= vp.w or s.y >= vp.h) continue;
            const clipped_len = @min(s.len, vp.w - s.x);
            const clipped_rows = @min(s.rows, vp.h - s.y);
            if (clipped_len == 0 or clipped_rows == 0) continue;

            if (target.len > 0) {
                try appendOneSliceSpan(&emitted, allocator, target, s.x, s.y, clipped_len, clipped_rows, s);
            } else if (occluders.len == 0) {
                try appendOneSliceSpan(&emitted, allocator, "", vp.x +| s.x, vp.y +| s.y, clipped_len, clipped_rows, s);
            } else {
                var ry: u16 = 0;
                while (ry < clipped_rows) : (ry += 1) {
                    const abs_y = vp.y +| s.y +| ry;
                    var segs: [16][2]u16 = undefined;
                    segs[0] = .{ vp.x +| s.x, vp.x +| s.x +| clipped_len };
                    var seg_n: usize = 1;
                    for (occluders) |occ| {
                        if (occ.w == 0 or occ.h == 0) continue;
                        if (abs_y < occ.y or abs_y >= occ.y +| occ.h) continue;
                        const ox0 = occ.x;
                        const ox1 = occ.x +| occ.w;
                        var next_segs: [16][2]u16 = undefined;
                        var next_n: usize = 0;
                        for (segs[0..seg_n]) |seg| {
                            if (ox1 <= seg[0] or ox0 >= seg[1]) {
                                if (next_n < next_segs.len) {
                                    next_segs[next_n] = seg;
                                    next_n += 1;
                                }
                            } else {
                                if (ox0 > seg[0] and next_n < next_segs.len) {
                                    next_segs[next_n] = .{ seg[0], ox0 };
                                    next_n += 1;
                                }
                                if (ox1 < seg[1] and next_n < next_segs.len) {
                                    next_segs[next_n] = .{ ox1, seg[1] };
                                    next_n += 1;
                                }
                            }
                        }
                        segs = next_segs;
                        seg_n = next_n;
                        if (seg_n == 0) break;
                    }
                    for (segs[0..seg_n]) |seg| {
                        if (seg[1] > seg[0]) {
                            try appendOneSliceSpan(&emitted, allocator, "", seg[0], abs_y, seg[1] - seg[0], 1, s);
                        }
                    }
                }
            }
        }

        if (emitted.items.len == 0) return;
        const ss = self.findOrAllocSliceSlot(vp.uuid) orelse return;
        ss.seen = true;

        var h = std.hash.Wyhash.init(0x44104);
        h.update(target);
        h.update(std.mem.asBytes(&vp.x));
        h.update(std.mem.asBytes(&vp.y));
        h.update(std.mem.asBytes(&vp.w));
        h.update(std.mem.asBytes(&vp.h));
        h.update(std.mem.asBytes(&vp.vt_gen));
        h.update(emitted.items);
        const digest = h.final();

        if (ss.hash == digest and std.mem.eql(u8, ss.target_layer.slice(), target) and
            ss.x == vp.x and ss.y == vp.y and ss.w == vp.w and ss.h == vp.h)
        {
            return;
        }
        if (ss.hash != 0) {
            try appendSliceClear(&self.pending, allocator, ss);
        }
        try self.pending.appendSlice(allocator, emitted.items);
        ss.target_layer.set(target);
        ss.x = vp.x;
        ss.y = vp.y;
        ss.w = vp.w;
        ss.h = vp.h;
        ss.hash = digest;
    }

    fn findOrAllocSlot(self: *PaneLayerProxy, outer_name: []const u8) ?struct { idx: usize, created: bool } {
        for (self.slots, 0..) |s, i| {
            if (s.active and std.mem.eql(u8, s.outer_name.slice(), outer_name)) {
                return .{ .idx = i, .created = false };
            }
        }
        for (&self.slots, 0..) |*s, i| {
            if (!s.active) {
                s.* = .{ .active = true, .seen = true };
                s.outer_name.set(outer_name);
                return .{ .idx = i, .created = true };
            }
        }
        return null;
    }

    fn writeCoordPx(cw: anytype, key: []const u8, cells: i32, px: i16) !void {
        if (px > 0) {
            try cw.print(";{s}={d}c+{d}px", .{ key, cells, px });
        } else if (px < 0) {
            try cw.print(";{s}={d}c-{d}px", .{ key, cells, -px });
        } else {
            try cw.print(";{s}={d}c", .{ key, cells });
        }
    }

    fn ensureSplitContainer(
        self: *PaneLayerProxy,
        allocator: std.mem.Allocator,
        vp: PaneViewport,
        name_buf: *[32]u8,
    ) ![]const u8 {
        const cname = std.fmt.bufPrint(name_buf, "hexe.pane.{s}", .{vp.uuid[0..6]}) catch "hexe.pane";
        const found = self.findOrAllocSlot(cname) orelse return "";
        var slot = &self.slots[found.idx];
        slot.seen = true;
        if (found.created) {
            try appendFmt(&self.pending, allocator, "\x1b]44200;alloc;name={s};z=0;pin=1;isolate=1;quiet=1\x1b\\", .{cname});
            slot.cfg_hash = 0;
            slot.content_hash = 0;
            slot.shader_hash = 0;
            slot.pills_hash = 0;
            slot.uikit_hash = 0;
            slot.has_uikit = false;
        }
        var cbuf: [160]u8 = undefined;
        const cslice = std.fmt.bufPrint(
            &cbuf,
            "layer={s};z=0;pin=1;isolate=1;vis=1;rx={d}c;ry={d}c;rw={d}c;rh={d}c;clip=1;panel_a=0;backdrop_blur=0",
            .{ cname, vp.x, vp.y, vp.w, vp.h },
        ) catch return cname;
        const ch = hashBytes(cslice);
        if (ch != slot.cfg_hash) {
            try appendFmt(&self.pending, allocator, "\x1b]44200;cfg;{s}\x1b\\", .{cslice});
            slot.cfg_hash = ch;
        }
        return cname;
    }

    pub fn syncPane(
        self: *PaneLayerProxy,
        allocator: std.mem.Allocator,
        store: *const PaneLayerStore,
        vp: PaneViewport,
        occluders: []const Rect,
        caps: outer_caps_mod.OuterExtOscCaps,
    ) !void {
        const tbl = store.tableConst(vp.in_alt);
        if (caps.has_44104) {
            try self.syncPaneSlices(allocator, tbl, vp, occluders);
        }
        if (!caps.has_44200) return;

        var split_ctr_buf: [32]u8 = undefined;
        var split_ctr_name: []const u8 = "";
        if (caps.has_stack_ctx and vp.parent_layer.len == 0 and vp.w > 0 and vp.h > 0) {
            var needs_split_ctr = false;
            for (&tbl.layers) |*l| {
                if (l.active and l.vis and l.parent.len == 0 and l.z >= 0) {
                    if (computeOuterPlacement(l, vp, occluders) != null) {
                        needs_split_ctr = true;
                        break;
                    }
                }
            }
            if (needs_split_ctr) {
                split_ctr_name = try self.ensureSplitContainer(allocator, vp, &split_ctr_buf);
            }
        }

        // Emit root layers (pass 0) before child layers (pass 1) so `parent=` always resolves cleanly.
        var pass: u8 = 0;
        while (pass < 2) : (pass += 1) {
            for (&tbl.layers) |*l| {
                const is_child = l.parent.len > 0;
                if (caps.has_stack_ctx) {
                    if ((pass == 0 and is_child) or (pass == 1 and !is_child)) continue;
                } else {
                    if (pass == 1) break;
                }

                var out_x: i32 = 0;
                var out_y: i32 = 0;
                var out_w: u16 = 0;
                var out_h: u16 = 0;
                var clip_dx: i32 = 0;
                var clip_dy: i32 = 0;
                var pad_x: ?u8 = l.pad_x;
                var pad_y: ?u8 = l.pad_y;
                var parent_buf: [32]u8 = undefined;
                var eff_parent: []const u8 = "";

                if (caps.has_stack_ctx and is_child) {
                    if (!l.active or !l.vis or vp.w == 0 or vp.h == 0) continue;
                    // Hide child if its inner parent layer is absent, hidden, or occluded.
                    const pidx = tbl.findLayerIdx(l.parent.slice()) orelse continue;
                    if (!tbl.layers[pidx].active or !tbl.layers[pidx].vis) continue;
                    if (tbl.layers[pidx].parent.len == 0 and computeOuterPlacement(&tbl.layers[pidx], vp, occluders) == null) continue;
                    eff_parent = formatOuterName(&parent_buf, vp.uuid, l.parent.slice());
                    out_x = l.rx;
                    out_y = l.ry;
                    out_w = @intCast(@max(@as(i32, 1), if (l.rw > 0) l.rw else @as(i32, vp.w)));
                    out_h = @intCast(@max(@as(i32, 1), l.rh));
                } else {
                    const place = computeOuterPlacement(l, vp, occluders) orelse continue;
                    out_w = place.w;
                    out_h = place.h;
                    clip_dx = place.clip_dx;
                    clip_dy = place.clip_dy;
                    pad_x = place.pad_x;
                    pad_y = place.pad_y;
                    if (caps.has_stack_ctx and vp.parent_layer.len > 0) {
                        eff_parent = vp.parent_layer.slice();
                        out_x = @as(i32, place.x) - @as(i32, vp.x);
                        out_y = @as(i32, place.y) - @as(i32, vp.y);
                    } else if (caps.has_stack_ctx and l.z >= 0 and split_ctr_name.len > 0) {
                        eff_parent = split_ctr_name;
                        out_x = @as(i32, place.x) - @as(i32, vp.x);
                        out_y = @as(i32, place.y) - @as(i32, vp.y);
                    } else {
                        out_x = @as(i32, place.x);
                        out_y = @as(i32, place.y);
                    }
                }

                var name_buf: [32]u8 = undefined;
                const outer_name = formatOuterName(&name_buf, vp.uuid, l.name.slice());
                const found = self.findOrAllocSlot(outer_name) orelse continue;
                var slot = &self.slots[found.idx];
                slot.seen = true;

                const eff_z: i16 = if (caps.has_stack_ctx)
                    l.z
                else if (l.z < 0)
                    (vp.z_underlay_override orelse clampPaneZ(l.z))
                else if (vp.z_overlay_override) |base|
                    base + overlayRank(tbl, l.z)
                else
                    clampPaneZ(l.z);

                const prev_parent = slot.parent_name.slice();
                const detached_from_fcells = !found.created and
                    std.mem.startsWith(u8, prev_parent, "hexe.fcells.") and
                    !std.mem.eql(u8, prev_parent, eff_parent);
                const need_alloc = found.created or detached_from_fcells;
                const want_isolate = caps.has_stack_ctx and l.isolate;
                const clear_parent = !need_alloc and prev_parent.len > 0 and eff_parent.len == 0;
                const clear_isolate = !need_alloc and slot.was_isolated and !want_isolate;

                if (need_alloc) {
                    const iso: []const u8 = if (want_isolate) ";isolate=1" else "";
                    try appendFmt(&self.pending, allocator, "\x1b]44200;alloc;name={s};z={d};pin=1{s};quiet=1\x1b\\", .{ outer_name, eff_z, iso });
                    slot.cfg_hash = 0;
                    slot.content_hash = 0;
                    slot.shader_hash = 0;
                    slot.pills_hash = 0;
                    slot.uikit_hash = 0;
                    slot.has_uikit = false;
                }

                const ui_role = effectiveUikitRole(l);
                const use_uikit = caps.has_44600 and ui_role.len > 0;
                var cfg_buf: [512]u8 = undefined;
                var cw = std.Io.Writer.fixed(&cfg_buf);
                try cw.print("layer={s};z={d};pin=1;vis=1", .{ outer_name, eff_z });
                if (eff_parent.len > 0) {
                    try cw.print(";parent={s}", .{eff_parent});
                } else if (clear_parent) {
                    try cw.writeAll(";parent=0");
                }
                if (want_isolate) {
                    try cw.writeAll(";isolate=1");
                } else if (clear_isolate) {
                    try cw.writeAll(";isolate=0");
                }
                slot.parent_name.set(eff_parent);
                slot.was_isolated = want_isolate;
                if (l.local_coords or l.content_len > 0) try cw.writeAll(";local=1;clip=1");
                try writeCoordPx(&cw, "rx", out_x, l.rx_px);
                try writeCoordPx(&cw, "ry", out_y, l.ry_px);
                try cw.print(";rw={d}c;rh={d}c", .{ out_w, out_h });
                if (l.ty_pct != 0) try cw.print(";ty={d}%", .{l.ty_pct});
                if (l.cursor_vis) {
                    const shape_s = if (l.cursor_shape.len > 0) l.cursor_shape.slice() else "block";
                    try cw.print(";cursor_vis=1;cursor_shape={s};cursor_x={d};cursor_y={d}", .{ shape_s, l.cursor_x, l.cursor_y });
                } else if (l.local_coords) {
                    try cw.writeAll(";cursor_vis=0");
                }
                if (l.fg_a) |fa| try cw.print(";fg_a={d}", .{fa});
                if (l.bg_a) |ba| try cw.print(";bg_a={d}", .{ba});
                if (use_uikit) {
                    try cw.writeAll(";panel_a=0;backdrop_blur=0;radius=0;pad_x=0;pad_y=0");
                } else {
                    if (l.panel_bg.len > 0) try cw.print(";panel_bg={s}", .{l.panel_bg.slice()});
                    if (l.panel_bg2.len > 0) try cw.print(";panel_bg2={s}", .{l.panel_bg2.slice()});
                    if (l.panel_grad.len > 0) try cw.print(";panel_grad={s}", .{l.panel_grad.slice()});
                    if (l.panel_a) |a| try cw.print(";panel_a={d}", .{a});
                    if (l.backdrop_blur) |b| try cw.print(";backdrop_blur={d}", .{b});
                    if (l.border.len > 0) try cw.print(";border={s}", .{l.border.slice()});
                    if (l.border_a) |ba| try cw.print(";border_a={d}", .{ba});
                    if (l.border_w) |bw| try cw.print(";border_w={d}", .{bw});
                    if (l.radius) |r| try cw.print(";radius={d}", .{r});
                    if (pad_x) |px| try cw.print(";pad_x={d}", .{px});
                    if (pad_y) |py| try cw.print(";pad_y={d}", .{py});
                    if (l.shadow_blur) |sb| {
                        if (sb > 0) try cw.print(";shadow={d}", .{sb});
                    }
                    if (l.shadow.len > 0) try cw.print(";shadow_rgb={s}", .{l.shadow.slice()});
                    if (l.shadow_a) |sa| try cw.print(";shadow_a={d}", .{sa});
                    if (l.shadow_x) |sx| try cw.print(";shadow_dx={d}", .{sx});
                    if (l.shadow_y) |sy| try cw.print(";shadow_dy={d}", .{sy});
                    if (l.dur.len > 0) try cw.print(";dur={s}", .{l.dur.slice()});
                    if (l.ease.len > 0) try cw.print(";ease={s}", .{l.ease.slice()});
                }
                const cfg_slice = cw.buffered();
                const cfg_h = hashBytes(cfg_slice);
                if (cfg_h != slot.cfg_hash) {
                    try appendFmt(&self.pending, allocator, "\x1b]44200;cfg;{s}\x1b\\", .{cfg_slice});
                    slot.cfg_hash = cfg_h;
                }
                if (use_uikit) {
                    var ubuf: [384]u8 = undefined;
                    var uw = std.Io.Writer.fixed(&ubuf);
                    const st_s = if (l.uikit_state.len > 0) l.uikit_state.slice() else "focused";
                    uw.print(
                        "set;id={s};role={s};layer={s}",
                        .{ outer_name, ui_role, outer_name },
                    ) catch {};
                    if (l.uikit_parent.len > 0) {
                        var pbuf: [32]u8 = undefined;
                        const oparent = formatOuterName(&pbuf, vp.uuid, l.uikit_parent.slice());
                        uw.print(";parent={s}", .{oparent}) catch {};
                    }
                    uw.print(";z={d};state={s};anim=0{s}", .{ eff_z, st_s, l.uikit_extra.slice() }) catch {};
                    const uikit_slice = uw.buffered();
                    const uh = hashBytes(uikit_slice);
                    if (uikit_slice.len > 0 and uh != slot.uikit_hash) {
                        try appendFmt(&self.pending, allocator, "\x1b]44600;{s}\x1b\\", .{uikit_slice});
                        slot.uikit_hash = uh;
                        slot.has_uikit = true;
                    }
                } else if (slot.has_uikit) {
                    try appendFmt(&self.pending, allocator, "\x1b]44600;del;id={s};anim=0\x1b\\", .{outer_name});
                    slot.uikit_hash = 0;
                    slot.has_uikit = false;
                }

                if (l.content_len > 0 and l.content_hash != slot.content_hash) {
                    try appendFmt(&self.pending, allocator, "\x1b]44200;clear;layer={s}\x1b\\\x1b]44201;use;layer={s};own_cursor=1;ba=auto\x1b\\", .{ outer_name, outer_name });
                    try self.pending.appendSlice(allocator, l.contentSlice());
                    try self.pending.appendSlice(allocator, "\x1b]44201;end\x1b\\");
                    slot.content_hash = l.content_hash;
                    slot.pills_hash = 0;
                } else if (l.content_len == 0 and slot.content_hash != 0) {
                    try appendFmt(&self.pending, allocator, "\x1b]44200;clear;layer={s}\x1b\\", .{outer_name});
                    slot.content_hash = 0;
                }

                if (caps.has_44205) {
                    const sh = if (l.shader.len > 0) hashBytes(l.shader.slice()) else 0;
                    if (sh != slot.shader_hash) {
                        if (l.shader.len > 0) {
                            try appendFmt(&self.pending, allocator, "\x1b]44205;set;layer={s};path={s}\x1b\\", .{ outer_name, l.shader.slice() });
                        } else {
                            try appendFmt(&self.pending, allocator, "\x1b]44205;clear;layer={s}\x1b\\", .{outer_name});
                        }
                        slot.shader_hash = sh;
                    }
                }

                if (caps.has_44300) {
                    var pbuf: [2048]u8 = undefined;
                    var pw = std.Io.Writer.fixed(&pbuf);
                    var count: u8 = 0;
                    for (&tbl.pills) |*pill| {
                        if (!pill.active) continue;
                        if (!std.mem.eql(u8, pill.layer.slice(), l.name.slice())) continue;
                        const px0 = pill.x - clip_dx;
                        const py0 = pill.y - clip_dy;
                        if (px0 < 0 or py0 < 0 or px0 >= out_w or py0 >= out_h) continue;
                        const pw_clip = @min(pill.w, @as(i32, out_w) - px0);
                        const ph_clip = @min(pill.h, @as(i32, out_h) - py0);
                        if (pw_clip <= 0 or ph_clip <= 0) continue;
                        try pw.print("\x1b]44300;rect;id={s}_{d};layer={s};z={d};pin=1;x={d};y={d};w={d};h={d}", .{
                            outer_name, count, outer_name, pill.z, px0, py0, pw_clip, ph_clip,
                        });
                        if (pill.fill.len > 0) try pw.print(";fill={s}", .{pill.fill.slice()});
                        if (pill.fill_a > 0) try pw.print(";fa={d}", .{pill.fill_a});
                        if (pill.radius > 0) try pw.print(";r={d}", .{pill.radius});
                        if (pill.border.len > 0) try pw.print(";stroke={s}", .{pill.border.slice()});
                        if (pill.border_a > 0) try pw.print(";sa={d}", .{pill.border_a});
                        if (pill.border_w > 0) try pw.print(";sw={d}", .{pill.border_w});
                        try pw.writeAll("\x1b\\");
                        count += 1;
                    }
                    const pslice = pw.buffered();
                    const ph = if (pslice.len > 0) hashBytes(pslice) else 0;
                    if (ph != slot.pills_hash) {
                        var i: u8 = 0;
                        while (i < slot.pill_count) : (i += 1) {
                            try appendFmt(&self.pending, allocator, "\x1b]44300;del;id={s}_{d}\x1b\\", .{ outer_name, i });
                        }
                        try self.pending.appendSlice(allocator, pslice);
                        slot.pills_hash = ph;
                        slot.pill_count = count;
                    }
                }
            }
        }
    }

    pub fn endFrameAndFlush(self: *PaneLayerProxy, writer: anytype) !void {
        for (&self.slice_slots) |*ss| {
            if (ss.active and !ss.seen) {
                try writeSliceClear(writer, ss);
                ss.* = .{};
            }
        }
        for (0..2) |phase| {
            const want_ctr = phase == 1;
            for (&self.slots) |*s| {
                if (!(s.active and !s.seen)) continue;
                const is_ctr = std.mem.startsWith(u8, s.outer_name.slice(), "hexe.pane.");
                if (is_ctr != want_ctr) continue;
                var i: u8 = 0;
                while (i < s.pill_count) : (i += 1) {
                    try writer.print("\x1b]44300;del;id={s}_{d}\x1b\\", .{ s.outer_name.slice(), i });
                }
                if (s.has_uikit) {
                    try writer.print("\x1b]44600;del;id={s};anim=0\x1b\\", .{s.outer_name.slice()});
                }
                try writer.print("\x1b]44200;free;layer={s}\x1b\\", .{s.outer_name.slice()});
                s.* = .{};
            }
        }
        if (self.pending.items.len > 0) {
            try writer.writeAll(self.pending.items);
            self.pending.clearRetainingCapacity();
        }
    }

    pub fn freeAll(self: *PaneLayerProxy, writer: anytype) void {
        for (&self.slice_slots) |*ss| {
            if (!ss.active) continue;
            writeSliceClear(writer, ss) catch {};
            ss.* = .{};
        }
        for (&self.slots) |*s| {
            if (!s.active) continue;
            var i: u8 = 0;
            while (i < s.pill_count) : (i += 1) {
                writer.print("\x1b]44300;del;id={s}_{d}\x1b\\", .{ s.outer_name.slice(), i }) catch {};
            }
            if (s.has_uikit) {
                writer.print("\x1b]44600;del;id={s}\x1b\\", .{s.outer_name.slice()}) catch {};
            }
            writer.print("\x1b]44200;free;layer={s}\x1b\\", .{s.outer_name.slice()}) catch {};
            s.* = .{};
        }
        self.pending.clearRetainingCapacity();
    }
};

fn appendFmt(list: *std.ArrayList(u8), allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !void {
    var tmp: [768]u8 = undefined;
    const s = try std.fmt.bufPrint(&tmp, fmt, args);
    try list.appendSlice(allocator, s);
}

test "PaneLayerStore translates cur anchor, clamps z, isolates alt-screen, and handles float occlusion" {
    const allocator = std.testing.allocator;
    var store = PaneLayerStore{};
    const alloc_res = store.applyOsc44200("alloc;name=oslo.prompt;z=-99;pin=0", false, 0, 5, 10, 40, 20);
    try std.testing.expect(alloc_res == .allocated);
    try std.testing.expectEqual(@as(u8, 1), alloc_res.allocated.id);
    try std.testing.expectEqual(@as(i16, -99), store.main.layers[0].z);

    _ = store.applyOsc44200(
        "cfg;layer=oslo.prompt;rx=0c;ry=cur-1c;rw=40c;rh=2c;panel_bg=#1e1e2e;backdrop_blur=16;pad_x=8;pad_y=3",
        false,
        4,
        5,
        10,
        40,
        20,
    );
    try std.testing.expect(store.main.layers[0].has_anchor_srow);
    try std.testing.expectEqual(@as(i64, 14), store.main.layers[0].anchor_srow);

    const uuid = "abcdef0123456789abcdef0123456789".*;
    const vp = PaneViewport{
        .uuid = uuid,
        .x = 41,
        .y = 1,
        .w = 40,
        .h = 20,
        .sb_rows = 10,
        .viewport_top = 10,
        .in_alt = false,
        .has_left_split = true,
    };

    var proxy = PaneLayerProxy{};
    defer proxy.deinit(allocator);
    const caps = outer_caps_mod.OuterExtOscCaps{ .has_44200 = true, .has_44300 = true };

    proxy.beginFrame();
    try proxy.syncPane(allocator, &store, vp, &.{}, caps);
    var out1: [2048]u8 = undefined;
    var s1 = std.Io.Writer.fixed(&out1);
    try proxy.endFrameAndFlush(&s1);
    const written1 = s1.buffered();
    try std.testing.expect(std.mem.indexOf(u8, written1, "44200;alloc;name=p.abcdef.oslo.prompt;z=-20;pin=1;quiet=1") != null);
    try std.testing.expect(std.mem.indexOf(u8, written1, "rx=41c;ry=5c;rw=40c;rh=2c") != null);
    try std.testing.expect(std.mem.indexOf(u8, written1, "pad_x=3") != null);

    // No-op frame emits nothing.
    proxy.beginFrame();
    try proxy.syncPane(allocator, &store, vp, &.{}, caps);
    var out2: [256]u8 = undefined;
    var s2 = std.Io.Writer.fixed(&out2);
    try proxy.endFrameAndFlush(&s2);
    try std.testing.expectEqual(@as(usize, 0), s2.buffered().len);

    // Overlapping float occludes and frees the pane layer cleanly.
    const float_occ = [_]Rect{.{ .x = 35, .y = 4, .w = 20, .h = 10 }};
    proxy.beginFrame();
    try proxy.syncPane(allocator, &store, vp, &float_occ, caps);
    var out3: [256]u8 = undefined;
    var s3 = std.Io.Writer.fixed(&out3);
    try proxy.endFrameAndFlush(&s3);
    try std.testing.expect(std.mem.indexOf(u8, s3.buffered(), "44200;free;layer=p.abcdef.oslo.prompt") != null);

    // Alt-screen isolation: main screen layer does not appear while in alt screen.
    var vp_alt = vp;
    vp_alt.in_alt = true;
    try std.testing.expect(computeOuterPlacement(&store.alt.layers[0], vp_alt, &.{}) == null);
}

test "PaneLayerStore snapshot roundtrips layers, pills, uikit, and overlay content" {
    const allocator = std.testing.allocator;
    var src = PaneLayerStore{};
    defer src.deinit();
    _ = src.applyOsc44200("alloc;name=oslo.prompt;z=-15;pin=0;quiet=1", false, 0, 4, 20, 80, 24);
    _ = src.applyOsc44200(
        "cfg;layer=oslo.prompt;rx=0c;ry=cur-0c;rw=80c;rh=1c;panel_bg=bg+8;panel_a=76;backdrop_blur=14;pad_x=8;pad_y=2",
        false,
        0,
        4,
        20,
        80,
        24,
    );
    try std.testing.expect(src.applyOsc44600("set;id=oslo.prompt;role=prompt;layer=oslo.prompt;state=focused;pad_x=2;pad_y=0;border_w=0", false));
    src.applyOsc44300("rect;id=p0;layer=oslo.prompt;z=-14;x=0;y=0;w=10;h=1;fill=p1;fa=100;r=4", false);
    _ = src.applyOsc44200("alloc;name=oslo.prompt.right;z=15;pin=0;quiet=1", false, 0, 4, 20, 80, 24);
    src.applyOsc44201("use;layer=oslo.prompt.right", false);
    try std.testing.expect(src.captureOverlayBytes("\x1b[32mok\x1b[0m", false));
    src.applyOsc44201("end", false);

    try std.testing.expect(src.hasAny());
    const encoded = try src.encodeSnapshot(allocator);
    defer allocator.free(encoded);

    var dst = try PaneLayerStore.decodeSnapshot(encoded);
    defer dst.deinit();
    try std.testing.expect(dst.hasAny());
    try std.testing.expectEqualStrings("oslo.prompt", dst.main.layers[0].name.slice());
    try std.testing.expectEqual(@as(i64, 24), dst.main.layers[0].anchor_srow);
    try std.testing.expectEqualStrings("prompt", dst.main.layers[0].uikit_role.slice());
    try std.testing.expectEqualStrings("focused", dst.main.layers[0].uikit_state.slice());
    try std.testing.expectEqualStrings(";pad_x=2;pad_y=0;border_w=0", dst.main.layers[0].uikit_extra.slice());
    try std.testing.expectEqual(@as(?u8, 76), dst.main.layers[0].panel_a);
    try std.testing.expectEqualStrings("p1", dst.main.pills[0].fill.slice());
    try std.testing.expectEqual(@as(i32, 10), dst.main.pills[0].w);
    try std.testing.expectEqualStrings("\x1b[32mok\x1b[0m", dst.main.layers[1].contentSlice());

    dst.shiftAnchorSrows(-3);
    try std.testing.expectEqual(@as(i64, 21), dst.main.layers[0].anchor_srow);
}

test "PaneLayerProxy preserves relative overlay z order inside glass float" {
    const allocator = std.testing.allocator;
    var store = PaneLayerStore{};
    _ = store.applyOsc44200("alloc;name=trek.sidebar;z=2;pin=1;quiet=1", true, 0, 0, 0, 30, 20);
    _ = store.applyOsc44200("cfg;layer=trek.sidebar;rx=0c;ry=0c;rw=2c;rh=20c;local=1;clip=1", true, 0, 0, 0, 30, 20);
    _ = store.applyOsc44200("alloc;name=trek.sb.hover;z=3;pin=1;quiet=1", true, 0, 0, 0, 30, 20);
    _ = store.applyOsc44200("cfg;layer=trek.sb.hover;rx=0c;ry=4c;rw=2c;rh=2c;local=1;clip=1", true, 0, 0, 0, 30, 20);
    _ = store.applyOsc44200("alloc;name=trek.sb.active;z=4;pin=1;quiet=1", true, 0, 0, 0, 30, 20);
    _ = store.applyOsc44200("cfg;layer=trek.sb.active;rx=0c;ry=8c;rw=2c;rh=2c;local=1;clip=1", true, 0, 0, 0, 30, 20);

    const uuid = "1234567890abcdef1234567890abcdef".*;
    const vp = PaneViewport{
        .uuid = uuid,
        .x = 10,
        .y = 5,
        .w = 30,
        .h = 20,
        .in_alt = true,
        .z_underlay_override = 29,
        .z_overlay_override = 31,
    };

    var proxy = PaneLayerProxy{};
    defer proxy.deinit(allocator);
    const caps = outer_caps_mod.OuterExtOscCaps{ .has_44200 = true };

    proxy.beginFrame();
    try proxy.syncPane(allocator, &store, vp, &.{}, caps);
    var out: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&out);
    try proxy.endFrameAndFlush(&w);
    const s = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, s, "alloc;name=p.123456.trek.sidebar;z=31;") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "alloc;name=p.123456.trek.sb.hover;z=32;") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "alloc;name=p.123456.trek.sb.active;z=33;") != null);
}

test "PaneLayerProxy preserves nested magi float hierarchy, parent links, and pixel offsets under stack-ctx" {
    const allocator = std.testing.allocator;
    var store = PaneLayerStore{};
    _ = store.applyOsc44200("alloc;name=magi.float;plane=float;isolate=1;pin=1;quiet=1", true, 0, 0, 0, 60, 24);
    _ = store.applyOsc44200("cfg;layer=magi.float;plane=float;isolate=1;rx=5c;ry=4c;rw=40c;rh=12c;vis=1", true, 0, 0, 0, 60, 24);
    _ = store.applyOsc44200("alloc;name=magi.fcells;parent=magi.float;z=1;pin=1;quiet=1", true, 0, 0, 0, 60, 24);
    _ = store.applyOsc44200("cfg;layer=magi.fcells;parent=magi.float;z=1;rx=0c;ry=0c;rw=40c;rh=12c;local=1;clip=1;vis=1", true, 0, 0, 0, 60, 24);
    _ = store.applyOsc44200("alloc;name=magi.ftitle;parent=magi.float;z=2;pin=1;quiet=1", true, 0, 0, 0, 60, 24);
    _ = store.applyOsc44200("cfg;layer=magi.ftitle;parent=magi.float;z=2;rx=2c;ry=0c-18px;rw=12c;rh=1c;ty=-50%;local=1;clip=1;vis=1", true, 0, 0, 0, 60, 24);

    const uuid = "aabbcc0123456789aabbcc0123456789".*;
    var vp = PaneViewport{
        .uuid = uuid,
        .x = 12,
        .y = 6,
        .w = 60,
        .h = 24,
        .in_alt = true,
    };
    vp.parent_layer.set("hexe.fcells.aabbcc");

    var proxy = PaneLayerProxy{};
    defer proxy.deinit(allocator);
    const caps = outer_caps_mod.OuterExtOscCaps{ .has_44200 = true, .has_44600 = true, .has_stack_ctx = true };

    proxy.beginFrame();
    try proxy.syncPane(allocator, &store, vp, &.{}, caps);
    var out: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&out);
    try proxy.endFrameAndFlush(&w);
    const s = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, s, "layer=p.aabbcc.magi.float;z=20;pin=1;vis=1;parent=hexe.fcells.aabbcc;isolate=1;rx=5c;ry=4c;rw=40c;rh=12c") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "layer=p.aabbcc.magi.fcells;z=1;pin=1;vis=1;parent=p.aabbcc.magi.float;local=1;clip=1;rx=0c;ry=0c;rw=40c;rh=12c") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "layer=p.aabbcc.magi.ftitle;z=2;pin=1;vis=1;parent=p.aabbcc.magi.float;local=1;clip=1;rx=2c;ry=0c-18px;rw=12c;rh=1c;ty=-50%") != null);
}

test "PaneLayerStore captures large overlay cell payloads beyond 2 KiB without truncation" {
    const allocator = std.testing.allocator;
    var store = PaneLayerStore{};
    defer store.deinit();
    _ = store.applyOsc44200("alloc;name=magi.fcells;z=1;pin=1;quiet=1", true, 0, 0, 0, 80, 24);
    store.applyOsc44201("use;layer=magi.fcells", true);
    var big: [8192]u8 = undefined;
    @memset(&big, 'X');
    try std.testing.expect(store.captureOverlayBytes(&big, true));
    store.applyOsc44201("end", true);
    try std.testing.expectEqual(@as(usize, 8192), store.alt.layers[0].contentSlice().len);
    const snap = try store.encodeSnapshot(allocator);
    defer allocator.free(snap);
    var roundtrip = try PaneLayerStore.decodeSnapshot(snap);
    defer roundtrip.deinit();
    try std.testing.expectEqual(@as(usize, 8192), roundtrip.alt.layers[0].contentSlice().len);
}

test "PaneLayerProxy proxies OSC 44104 slices for split panes with occlusion and float fcells" {
    const allocator = std.testing.allocator;
    var store = PaneLayerStore{};
    defer store.deinit();

    try std.testing.expectEqual(Osc44104Action.ask, store.applyOsc44104("ask", true, 0, 60, 20));
    try std.testing.expectEqual(
        Osc44104Action.none,
        store.applyOsc44104("span;layer=0;x=2;y=1;len=40;pos=bottom;h=50;bg=idx:237", true, 0, 60, 20),
    );
    try std.testing.expectEqual(
        Osc44104Action.none,
        store.applyOsc44104("span;layer=0;x=2;y=3;len=40;pos=mid;h=12;bg=bg", true, 0, 60, 20),
    );

    const snap = try store.encodeSnapshot(allocator);
    defer allocator.free(snap);
    var decoded = try PaneLayerStore.decodeSnapshot(snap);
    defer decoded.deinit();
    try std.testing.expectEqual(@as(u16, 2), decoded.alt.slice_count);

    var proxy = PaneLayerProxy{};
    defer proxy.deinit(allocator);
    const caps = outer_caps_mod.OuterExtOscCaps{ .has_44104 = true, .has_44200 = true };
    const uuid = "11223301234567891122330123456789".*;
    const vp = PaneViewport{ .uuid = uuid, .x = 10, .y = 5, .w = 60, .h = 20, .in_alt = true, .vt_gen = 1 };
    const occ = [_]Rect{.{ .x = 20, .y = 6, .w = 10, .h = 2 }};

    proxy.beginFrame();
    try proxy.syncPane(allocator, &decoded, vp, &occ, caps);
    var b1: [2048]u8 = undefined;
    var w1 = std.Io.Writer.fixed(&b1);
    try proxy.endFrameAndFlush(&w1);
    const s1 = w1.buffered();
    // Row y=1 -> abs y=6 split around occ [20..30): [12..20) len=8 and [30..52) len=22.
    try std.testing.expect(std.mem.indexOf(u8, s1, "44104;span;layer=0;x=12;y=6;len=8;pos=bottom;h=50;bg=idx:237") != null);
    try std.testing.expect(std.mem.indexOf(u8, s1, "44104;span;layer=0;x=30;y=6;len=22;pos=bottom;h=50;bg=idx:237") != null);
    // Row y=3 -> abs y=8 unoccluded: [12..52) len=40.
    try std.testing.expect(std.mem.indexOf(u8, s1, "44104;span;layer=0;x=12;y=8;len=40;pos=mid;h=12;bg=bg") != null);

    // Idle frame emits nothing.
    proxy.beginFrame();
    try proxy.syncPane(allocator, &decoded, vp, &occ, caps);
    var b2: [256]u8 = undefined;
    var w2 = std.Io.Writer.fixed(&b2);
    try proxy.endFrameAndFlush(&w2);
    try std.testing.expectEqual(@as(usize, 0), w2.buffered().len);

    // Float pane targets its `hexe.fcells` layer in pane-local coordinates and clears previous split rect.
    var fvp = vp;
    fvp.parent_layer.set("hexe.fcells.112233");
    proxy.beginFrame();
    try proxy.syncPane(allocator, &decoded, fvp, &.{}, caps);
    var b3: [2048]u8 = undefined;
    var w3 = std.Io.Writer.fixed(&b3);
    try proxy.endFrameAndFlush(&w3);
    const s3 = w3.buffered();
    try std.testing.expect(std.mem.indexOf(u8, s3, "44104;del;layer=0;x=10;y=5;len=60;rows=20") != null);
    try std.testing.expect(std.mem.indexOf(u8, s3, "44104;span;layer=hexe.fcells.112233;x=2;y=1;len=40;pos=bottom;h=50;bg=idx:237") != null);
}

test "PaneLayerProxy reallocates prompt layers cleanly on float-to-tiled adopt" {
    const allocator = std.testing.allocator;
    var store = PaneLayerStore{};
    defer store.deinit();

    _ = store.applyOsc44200("alloc;name=oslo.prompt;z=-18;pin=0;quiet=1", false, 0, 2, 0, 60, 20);
    _ = store.applyOsc44200("cfg;layer=oslo.prompt;rx=0c;ry=cur-0c;rw=60c;rh=1c;vis=1", false, 0, 2, 0, 60, 20);
    _ = store.applyOsc44200("alloc;name=oslo.prompt.right;z=15;pin=0;quiet=1", false, 0, 2, 0, 60, 20);
    _ = store.applyOsc44200("cfg;layer=oslo.prompt.right;rx=40c;ry=cur-0c;rw=20c;rh=1c;local=1;clip=1;vis=1", false, 0, 2, 0, 60, 20);
    store.applyOsc44201("use;layer=oslo.prompt.right", false);
    try std.testing.expect(store.captureOverlayBytes("right", false));
    store.applyOsc44201("end", false);

    var proxy = PaneLayerProxy{};
    defer proxy.deinit(allocator);
    const caps = outer_caps_mod.OuterExtOscCaps{ .has_44200 = true, .has_44600 = true, .has_stack_ctx = true };
    const uuid = "fedcba0123456789fedcba0123456789".*;

    // Frame 1: pane rendered inside a glass float parented to `hexe.fcells.fedcba`.
    var float_vp = PaneViewport{ .uuid = uuid, .x = 10, .y = 4, .w = 60, .h = 20 };
    float_vp.parent_layer.set("hexe.fcells.fedcba");
    proxy.beginFrame();
    try proxy.syncPane(allocator, &store, float_vp, &.{}, caps);
    var b1: [4096]u8 = undefined;
    var w1 = std.Io.Writer.fixed(&b1);
    try proxy.endFrameAndFlush(&w1);
    const s1 = w1.buffered();
    try std.testing.expect(std.mem.indexOf(u8, s1, "layer=p.fedcba.oslo.prompt;z=-18;pin=1;vis=1;parent=hexe.fcells.fedcba;") != null);

    // Frame 2: pane adopted into a tiled split (parent cleared); proxy must re-alloc because fcells was freed.
    const tiled_vp = PaneViewport{ .uuid = uuid, .x = 2, .y = 1, .w = 60, .h = 20 };
    proxy.beginFrame();
    try proxy.syncPane(allocator, &store, tiled_vp, &.{}, caps);
    var b2: [4096]u8 = undefined;
    var w2 = std.Io.Writer.fixed(&b2);
    try proxy.endFrameAndFlush(&w2);
    const s2 = w2.buffered();
    try std.testing.expect(std.mem.indexOf(u8, s2, "44200;alloc;name=p.fedcba.oslo.prompt;z=-18;pin=1;quiet=1") != null);
    try std.testing.expect(std.mem.indexOf(u8, s2, "44200;alloc;name=p.fedcba.oslo.prompt.right;z=15;pin=1;quiet=1") != null);
    try std.testing.expect(std.mem.indexOf(u8, s2, "layer=p.fedcba.oslo.prompt;z=-18;pin=1;vis=1;rx=2c;ry=3c;") != null);
    try std.testing.expect(std.mem.indexOf(u8, s2, "parent=hexe.fcells.fedcba") == null);
    try std.testing.expect(std.mem.indexOf(u8, s2, "parent=hexe.pane.fedcba") != null);
}
