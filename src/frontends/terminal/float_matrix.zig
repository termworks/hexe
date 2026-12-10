//! Native per-cell CMatrix digital rain transition for float appear and disappear.
const std = @import("std");
const core = @import("core");
const vaxis = @import("vaxis");

const Renderer = @import("render_core.zig").Renderer;
const host_colors_mod = @import("host_colors.zig");

const SHOW_DURATION_MS: i64 = 360;
const HIDE_DURATION_MS: i64 = 380;

pub const Rect = struct {
    x: u16 = 0,
    y: u16 = 0,
    w: u16 = 0,
    h: u16 = 0,
};

const SnapCell = struct {
    grapheme: [16]u8 = @splat(0),
    len: u8 = 0,
    width: u8 = 1,
    style: vaxis.Style = .{},

    fn fromVaxis(c: vaxis.Cell) SnapCell {
        var out: SnapCell = .{
            .width = c.char.width,
            .style = c.style,
        };
        const n = @min(c.char.grapheme.len, out.grapheme.len);
        if (n > 0) {
            @memcpy(out.grapheme[0..n], c.char.grapheme[0..n]);
            out.len = @intCast(n);
        }
        return out;
    }

    fn toVaxis(self: *const SnapCell) vaxis.Cell {
        return .{
            .char = .{
                .grapheme = if (self.len > 0) self.grapheme[0..self.len] else " ",
                .width = self.width,
            },
            .style = self.style,
        };
    }

    fn isBlank(self: *const SnapCell) bool {
        if (self.len == 0) return true;
        return self.len == 1 and self.grapheme[0] == ' ';
    }
};

const Mode = enum {
    none,
    show,
    hide,
};

const GLYPHS = [_][]const u8{
    "\xEF\xBD\xB1", "\xEF\xBD\xB2", "\xEF\xBD\xB3", "\xEF\xBD\xB4", "\xEF\xBD\xB5",
    "\xEF\xBD\xB6", "\xEF\xBD\xB7", "\xEF\xBD\xB8", "\xEF\xBD\xB9", "\xEF\xBD\xBA",
    "\xEF\xBD\xBB", "\xEF\xBD\xBC", "\xEF\xBD\xBD", "\xEF\xBD\xBE", "\xEF\xBD\xBF",
    "\xEF\xBE\x80", "\xEF\xBE\x81", "\xEF\xBE\x82", "\xEF\xBE\x83", "\xEF\xBE\x84",
    "\xEF\xBE\x85", "\xEF\xBE\x86", "\xEF\xBE\x87", "\xEF\xBE\x88", "\xEF\xBE\x89",
    "\xEF\xBE\x8A", "\xEF\xBE\x8B", "\xEF\xBE\x8C", "\xEF\xBE\x8D", "\xEF\xBE\x8E",
    "\xEF\xBE\x8F", "\xEF\xBE\x90", "\xEF\xBE\x91", "\xEF\xBE\x92", "\xEF\xBE\x93",
    "\xEF\xBE\x94", "\xEF\xBE\x95", "\xEF\xBE\x96", "\xEF\xBE\x97", "\xEF\xBE\x98",
    "\xEF\xBE\x99", "\xEF\xBE\x9A", "\xEF\xBE\x9B", "\xEF\xBE\x9C", "\xEF\xBE\x9D",
    "0",            "1",            "2",            "3",            "4",
    "5",            "6",            "7",            "8",            "9",
    ":",            ".",            "+",            "*",            "=",
};

fn hashU32(v: u32) u32 {
    var x = v;
    x ^= x >> 16;
    x *%= 0x7feb352d;
    x ^= x >> 15;
    x *%= 0x846ca68b;
    x ^= x >> 16;
    return x;
}

fn rand01(seed: u32, idx: u32) f64 {
    return @as(f64, @floatFromInt(hashU32(seed ^ (idx *% 2654435761)) & 0xFFFF)) / 65535.0;
}

fn clamp01(v: f64) f64 {
    return std.math.clamp(v, 0.0, 1.0);
}

fn easeOutQuad(t: f64) f64 {
    const u = 1.0 - clamp01(t);
    return 1.0 - u * u;
}

fn easeInOutQuad(t: f64) f64 {
    const u = clamp01(t);
    return if (u < 0.5) 2.0 * u * u else 1.0 - 2.0 * (1.0 - u) * (1.0 - u);
}

fn resolveColor(color: vaxis.Color, hc: *const host_colors_mod.HostColors, fallback: core.palette.RGB) core.palette.RGB {
    return switch (color) {
        .rgb => |rgb| .{ .r = rgb[0], .g = rgb[1], .b = rgb[2] },
        .index => |idx| hc.palette[idx] orelse fallback,
        else => fallback,
    };
}

fn anchoredGlyph(seed: u32, col: u16, row: u16, slow_tick: u32) []const u8 {
    const base = hashU32(seed ^ (@as(u32, col) *% 73856093) ^ (@as(u32, row) *% 19349663));
    const mutate = hashU32(base ^ (slow_tick *% 83492791));
    const idx = if ((mutate & 15) == 0) mutate else base;
    return GLYPHS[idx % GLYPHS.len];
}

const ColumnParams = struct {
    head: f64,
    trail: f64,
    long_tail: bool,
};

fn columnParams(seed: u32, col: u16, height: u16, t: f64, is_hide: bool) ColumnParams {
    const c_f: f64 = @floatFromInt(col);
    const h_f: f64 = @floatFromInt(@max(height, 1));
    const phase = rand01(seed, 991) * 6.28318530718;
    const wave = 0.08 * @sin(c_f * 0.14 + phase) + 0.05 * @cos(c_f * 0.31 - phase * 0.7);
    const jitter = rand01(seed, @as(u32, col) * 3 + 1) * 0.22;
    const delay = std.math.clamp(jitter + wave + 0.06, 0.0, 0.30);
    const speed = 1.0 + rand01(seed, @as(u32, col) * 3 + 2) * 0.38;
    const raw_t = clamp01((t - delay) / (1.0 - delay));
    const col_t = clamp01(raw_t * speed);
    const trail = 6.0 + rand01(seed, @as(u32, col) * 3 + 3) * 7.0;
    const prog = if (is_hide) easeInOutQuad(col_t) else easeOutQuad(col_t);
    return .{
        .head = prog * (h_f + trail + 1.0),
        .trail = trail,
        .long_tail = (hashU32(seed ^ @as(u32, col)) & 3) != 0,
    };
}

const MatrixPalette = struct {
    head: core.palette.RGB,
    accent: core.palette.RGB,
    dim: core.palette.RGB,
    default_fg: core.palette.RGB,
    default_bg: core.palette.RGB,
};

fn matrixPalette(hc: *const host_colors_mod.HostColors) MatrixPalette {
    const default_bg: core.palette.RGB = hc.background orelse .{ .r = 18, .g = 18, .b = 24 };
    const default_fg: core.palette.RGB = hc.foreground orelse .{ .r = 225, .g = 232, .b = 238 };
    const accent: core.palette.RGB = hc.palette[1] orelse .{ .r = 72, .g = 245, .b = 135 };
    const dim: core.palette.RGB = hc.palette[2] orelse core.blend.mixRgb(accent, default_bg, 62);
    const white: core.palette.RGB = .{ .r = 246, .g = 255, .b = 250 };
    const head = core.blend.mixRgb(white, accent, 72);
    return .{
        .head = head,
        .accent = accent,
        .dim = dim,
        .default_fg = default_fg,
        .default_bg = default_bg,
    };
}

const FloatSnap = struct {
    uuid: [32]u8 = @splat(0),
    rect: Rect = .{},
    cells: std.ArrayList(SnapCell) = .empty,

    fn deinit(self: *FloatSnap, allocator: std.mem.Allocator) void {
        self.cells.deinit(allocator);
    }
};

pub const FloatMatrix = struct {
    allocator: std.mem.Allocator,
    mode: Mode = .none,
    target_uuid: [32]u8 = @splat(0),
    start_ms: i64 = 0,
    duration_ms: i64 = SHOW_DURATION_MS,
    seed: u32 = 1,
    seq: u32 = 1,

    // Live background captured immediately before drawing the revealing float.
    bg_rect: Rect = .{},
    bg_cells: std.ArrayList(SnapCell) = .empty,

    // Snapshots of visible floats keyed by UUID so hiding any float dissolves its real cells.
    snaps: std.ArrayList(FloatSnap) = .empty,
    hide_snap: ?FloatSnap = null,

    pub fn init(allocator: std.mem.Allocator) FloatMatrix {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *FloatMatrix) void {
        self.bg_cells.deinit(self.allocator);
        for (self.snaps.items) |*s| s.deinit(self.allocator);
        self.snaps.deinit(self.allocator);
        if (self.hide_snap) |*hs| hs.deinit(self.allocator);
    }

    pub fn isPending(self: *const FloatMatrix) bool {
        return self.mode != .none;
    }

    pub fn isActive(self: *const FloatMatrix, now_ms: i64) bool {
        if (self.mode == .none) return false;
        return now_ms < self.start_ms + self.duration_ms;
    }

    pub fn isShowingUuid(self: *const FloatMatrix, uuid: [32]u8, now_ms: i64) bool {
        return self.mode == .show and now_ms < self.start_ms + self.duration_ms and std.mem.eql(u8, &self.target_uuid, &uuid);
    }

    pub fn isHiding(self: *const FloatMatrix, now_ms: i64) bool {
        return self.mode == .hide and self.hide_snap != null and now_ms < self.start_ms + self.duration_ms;
    }

    pub fn startShow(self: *FloatMatrix, uuid: [32]u8, now_ms: i64) void {
        self.seq +%= 1;
        self.mode = .show;
        self.target_uuid = uuid;
        self.start_ms = now_ms;
        self.duration_ms = SHOW_DURATION_MS;
        self.seed = hashU32(self.seq ^ @as(u32, @truncate(@as(u64, @bitCast(now_ms)))));
    }

    pub fn startHide(self: *FloatMatrix, uuid: [32]u8, now_ms: i64) void {
        var found_idx: ?usize = null;
        for (self.snaps.items, 0..) |s, i| {
            if (std.mem.eql(u8, &s.uuid, &uuid)) {
                found_idx = i;
                break;
            }
        }
        const idx = found_idx orelse {
            self.mode = .none;
            return;
        };
        var picked = self.snaps.swapRemove(idx);
        if (picked.rect.w < 2 or picked.rect.h < 2) {
            picked.deinit(self.allocator);
            self.mode = .none;
            return;
        }
        if (self.hide_snap) |*prev| prev.deinit(self.allocator);
        self.hide_snap = picked;
        self.seq +%= 1;
        self.mode = .hide;
        self.target_uuid = uuid;
        self.start_ms = now_ms;
        self.duration_ms = HIDE_DURATION_MS;
        self.seed = hashU32(self.seq ^ @as(u32, @truncate(@as(u64, @bitCast(now_ms)))));
    }

    pub fn cancel(self: *FloatMatrix) void {
        self.mode = .none;
    }

    /// Returns true if the screen needs a repaint (either animating or just finished).
    pub fn tick(self: *FloatMatrix, now_ms: i64) bool {
        if (self.mode == .none) return false;
        if (now_ms >= self.start_ms + self.duration_ms) {
            self.mode = .none;
            return true;
        }
        return true;
    }

    fn captureRect(self: *FloatMatrix, list: *std.ArrayList(SnapCell), renderer: *const Renderer, rect: Rect) bool {
        const sw = renderer.screenWidth();
        const sh = renderer.screenHeight();
        if (rect.x >= sw or rect.y >= sh) return false;
        const w = @min(rect.w, sw - rect.x);
        const h = @min(rect.h, sh - rect.y);
        if (w < 2 or h < 2) return false;
        const total: usize = @as(usize, w) * @as(usize, h);
        list.resize(self.allocator, total) catch return false;
        var row: u16 = 0;
        while (row < h) : (row += 1) {
            const base: usize = @as(usize, row) * @as(usize, w);
            var col: u16 = 0;
            while (col < w) : (col += 1) {
                const cell = renderer.getVaxisCell(rect.x + col, rect.y + row) orelse vaxis.Cell{};
                list.items[base + col] = SnapCell.fromVaxis(cell);
            }
        }
        return true;
    }

    /// Snapshot live background cells before drawing the revealing float.
    pub fn captureBackground(self: *FloatMatrix, renderer: *const Renderer, rect: Rect) void {
        const sw = renderer.screenWidth();
        const sh = renderer.screenHeight();
        if (rect.x >= sw or rect.y >= sh) {
            self.bg_rect = .{};
            return;
        }
        const clipped: Rect = .{
            .x = rect.x,
            .y = rect.y,
            .w = @min(rect.w, sw - rect.x),
            .h = @min(rect.h, sh - rect.y),
        };
        if (self.captureRect(&self.bg_cells, renderer, clipped)) {
            self.bg_rect = clipped;
        } else {
            self.bg_rect = .{};
        }
    }

    /// Snapshot a visible float by UUID so hiding it melts its real cells.
    pub fn captureFloat(self: *FloatMatrix, renderer: *const Renderer, uuid: [32]u8, rect: Rect) void {
        const sw = renderer.screenWidth();
        const sh = renderer.screenHeight();
        if (rect.x >= sw or rect.y >= sh) return;
        const clipped: Rect = .{
            .x = rect.x,
            .y = rect.y,
            .w = @min(rect.w, sw - rect.x),
            .h = @min(rect.h, sh - rect.y),
        };
        for (self.snaps.items) |*s| {
            if (std.mem.eql(u8, &s.uuid, &uuid)) {
                if (self.captureRect(&s.cells, renderer, clipped)) {
                    s.rect = clipped;
                }
                return;
            }
        }
        if (self.snaps.items.len >= 8) {
            var oldest = self.snaps.orderedRemove(0);
            oldest.deinit(self.allocator);
        }
        var fresh: FloatSnap = .{ .uuid = uuid, .rect = clipped };
        if (self.captureRect(&fresh.cells, renderer, clipped)) {
            self.snaps.append(self.allocator, fresh) catch {
                fresh.deinit(self.allocator);
            };
        } else {
            fresh.deinit(self.allocator);
        }
    }

    /// Apply progressive CMatrix materialize reveal over the freshly drawn float.
    pub fn applyShow(
        self: *FloatMatrix,
        renderer: *Renderer,
        hc: *const host_colors_mod.HostColors,
        now_ms: i64,
    ) void {
        if (self.mode != .show) return;
        const rect = self.bg_rect;
        if (rect.w < 2 or rect.h < 2) return;
        const total: usize = @as(usize, rect.w) * @as(usize, rect.h);
        if (self.bg_cells.items.len < total) return;

        const elapsed = @max(now_ms - self.start_ms, 0);
        const t = clamp01(@as(f64, @floatFromInt(elapsed)) / @as(f64, @floatFromInt(self.duration_ms)));
        if (t >= 1.0) return;

        const pal = matrixPalette(hc);
        const slow_tick: u32 = @intCast(@divTrunc(elapsed, 95));

        var col: u16 = 0;
        while (col < rect.w) : (col += 1) {
            const cp = columnParams(self.seed, col, rect.h, t, false);
            var row: u16 = 0;
            while (row < rect.h) : (row += 1) {
                const dist = cp.head - @as(f64, @floatFromInt(row));
                if (dist >= cp.trail) continue;

                const sx = rect.x + col;
                const sy = rect.y + row;
                const idx: usize = @as(usize, row) * @as(usize, rect.w) + col;

                if (dist < 0.0) {
                    renderer.setVaxisCell(sx, sy, self.bg_cells.items[idx].toVaxis());
                    continue;
                }

                const real = renderer.getVaxisCell(sx, sy) orelse vaxis.Cell{};
                const real_bg = resolveColor(real.style.bg, hc, pal.default_bg);
                const real_fg = resolveColor(real.style.fg, hc, pal.default_fg);
                const is_blank = real.char.grapheme.len == 0 or (real.char.grapheme.len == 1 and real.char.grapheme[0] == ' ');

                if (dist < 1.2) {
                    const g = anchoredGlyph(self.seed, col, row, slow_tick);
                    renderer.setVaxisCell(sx, sy, .{
                        .char = .{ .grapheme = g, .width = 1 },
                        .style = .{
                            .fg = .{ .rgb = .{ pal.head.r, pal.head.g, pal.head.b } },
                            .bg = real.style.bg,
                            .bold = true,
                        },
                    });
                } else if (dist < 3.2) {
                    const u = (dist - 1.2) / 2.0;
                    const c = core.blend.mixRgb(pal.accent, pal.head, @intFromFloat(clamp01(u) * 100.0));
                    const g = anchoredGlyph(self.seed, col, row, slow_tick);
                    renderer.setVaxisCell(sx, sy, .{
                        .char = .{ .grapheme = g, .width = 1 },
                        .style = .{
                            .fg = .{ .rgb = .{ c.r, c.g, c.b } },
                            .bg = real.style.bg,
                        },
                    });
                } else {
                    const u = clamp01((dist - 3.2) / @max(cp.trail - 3.2, 1.0));
                    if (!is_blank) {
                        const tint_pct: u8 = @intFromFloat((1.0 - u) * 78.0);
                        const fg_out = core.blend.mixRgb(pal.accent, real_fg, tint_pct);
                        var out = real;
                        out.style.fg = .{ .rgb = .{ fg_out.r, fg_out.g, fg_out.b } };
                        renderer.setVaxisCell(sx, sy, out);
                    } else if (cp.long_tail) {
                        const fade = (1.0 - u) * (1.0 - u);
                        const pct: u8 = @intFromFloat(fade * 65.0);
                        if (pct >= 8) {
                            const fg_out = core.blend.mixRgb(pal.dim, real_bg, pct);
                            const g = anchoredGlyph(self.seed, col, row, slow_tick);
                            renderer.setVaxisCell(sx, sy, .{
                                .char = .{ .grapheme = g, .width = 1 },
                                .style = .{
                                    .fg = .{ .rgb = .{ fg_out.r, fg_out.g, fg_out.b } },
                                    .bg = real.style.bg,
                                },
                            });
                        }
                    }
                }
            }
        }
    }

    /// Apply progressive CMatrix dissolve melting the snapshotted float into the live background.
    pub fn applyHide(
        self: *FloatMatrix,
        renderer: *Renderer,
        hc: *const host_colors_mod.HostColors,
        now_ms: i64,
    ) void {
        if (self.mode != .hide) return;
        const hs = &(self.hide_snap orelse return);
        const rect = hs.rect;
        if (rect.w < 2 or rect.h < 2) return;
        const total: usize = @as(usize, rect.w) * @as(usize, rect.h);
        if (hs.cells.items.len < total) return;

        const elapsed = @max(now_ms - self.start_ms, 0);
        const t = clamp01(@as(f64, @floatFromInt(elapsed)) / @as(f64, @floatFromInt(self.duration_ms)));
        if (t >= 1.0) return;

        const pal = matrixPalette(hc);
        const slow_tick: u32 = @intCast(@divTrunc(elapsed, 95));
        const sw = renderer.screenWidth();
        const sh = renderer.screenHeight();

        var col: u16 = 0;
        while (col < rect.w) : (col += 1) {
            const sx = rect.x + col;
            if (sx >= sw) break;
            const cp = columnParams(self.seed, col, rect.h, t, true);
            var row: u16 = 0;
            while (row < rect.h) : (row += 1) {
                const sy = rect.y + row;
                if (sy >= sh) break;
                const dist = cp.head - @as(f64, @floatFromInt(row));
                if (dist >= cp.trail) continue;

                const idx: usize = @as(usize, row) * @as(usize, rect.w) + col;
                const snap = &hs.cells.items[idx];

                if (dist < 0.0) {
                    var out = snap.toVaxis();
                    if (dist > -2.2 and !snap.isBlank()) {
                        const near = clamp01((2.2 + dist) / 2.2);
                        const old_fg = resolveColor(snap.style.fg, hc, pal.default_fg);
                        const fg_out = core.blend.mixRgb(pal.accent, old_fg, @intFromFloat(near * 65.0));
                        out.style.fg = .{ .rgb = .{ fg_out.r, fg_out.g, fg_out.b } };
                    }
                    renderer.setVaxisCell(sx, sy, out);
                    continue;
                }

                const live_bg_cell = renderer.getVaxisCell(sx, sy) orelse vaxis.Cell{};
                const live_bg = resolveColor(live_bg_cell.style.bg, hc, pal.default_bg);

                if (dist < 1.3) {
                    const g = anchoredGlyph(self.seed, col, row, slow_tick);
                    renderer.setVaxisCell(sx, sy, .{
                        .char = .{ .grapheme = g, .width = 1 },
                        .style = .{
                            .fg = .{ .rgb = .{ pal.head.r, pal.head.g, pal.head.b } },
                            .bg = live_bg_cell.style.bg,
                            .bold = true,
                        },
                    });
                } else {
                    const u = clamp01((dist - 1.3) / @max(cp.trail - 1.3, 1.0));
                    if (u > 0.72 and !cp.long_tail) continue;
                    const fade = (1.0 - u) * (1.0 - u);
                    const pct: u8 = @intFromFloat(fade * 90.0);
                    if (pct < 8) continue;
                    const trail_col = core.blend.mixRgb(pal.dim, pal.accent, @intFromFloat(u * 100.0));
                    const fg_out = core.blend.mixRgb(trail_col, live_bg, pct);
                    const g = anchoredGlyph(self.seed, col, row, slow_tick);
                    renderer.setVaxisCell(sx, sy, .{
                        .char = .{ .grapheme = g, .width = 1 },
                        .style = .{
                            .fg = .{ .rgb = .{ fg_out.r, fg_out.g, fg_out.b } },
                            .bg = live_bg_cell.style.bg,
                        },
                    });
                }
            }
        }
    }
};

test "float_matrix column wavefront sweeps entire height cleanly" {
    const start = columnParams(42, 10, 40, 0.0, false);
    const mid = columnParams(42, 10, 40, 0.5, false);
    const done = columnParams(42, 10, 40, 1.0, false);
    try std.testing.expect(start.head <= 0.001);
    try std.testing.expect(mid.head > 10.0);
    try std.testing.expect(done.head >= 40.0 + done.trail);
}
