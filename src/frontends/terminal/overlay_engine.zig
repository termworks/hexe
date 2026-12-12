//! Non-blocking overlay engine client (Hexe <-> Pixy) and sparse cell compositor.
//!
//! Spawns a persistent painter (`pixy serve --stdio`) on a dedicated non-blocking
//! pipe, forwards OSC 44401 pane events (`op:"event"`), ticks active animations
//! (`op:"tick"`), and composites sparse transparent Braille/glyph cell patches
//! directly onto the terminal frontend's vaxis grid with RGB background blending.

const std = @import("std");
const posix = std.posix;
const core = @import("core");
const vaxis = @import("vaxis");

const State = @import("state.zig").State;
const Pane = @import("pane.zig").Pane;
const Renderer = @import("render_core.zig").Renderer;
const float_util = @import("float_util.zig");
const host_colors_mod = @import("host_colors.zig");
const statusbar = @import("statusbar.zig");
const float_matrix_mod = @import("float_matrix.zig");
pub const FloatMatrix = float_matrix_mod.FloatMatrix;
pub const FloatMatrixRect = float_matrix_mod.Rect;

const PaneRect = struct {
    x: u16,
    y: u16,
    w: u16,
    h: u16,
    is_float: bool,
};

const VisibleFloat = struct {
    uuid: [32]u8,
    family_root: ?[32]u8,
};

const TabCoords = struct {
    x: u16,
    w: u16,
    y: u16,
};

const MAX_FRAME: usize = 512 * 1024;
const MAX_QUEUED_EVENTS: usize = 32;
const HARD_DEADLINE_MS: i64 = 1000;
const RETRY_BACKOFF_MS: i64 = 1500;

pub const CellPatch = struct {
    x: u16,
    y: u16,
    glyph: [16]u8 = @splat(0),
    glyph_len: u8 = 0,
    has_fg: bool = true,
    fg: core.palette.RGB = .{ .r = 255, .g = 255, .b = 255 },
    alpha: u8 = 100,
    bg: ?core.palette.RGB = null,

    pub fn glyphSlice(self: *const CellPatch) []const u8 {
        return self.glyph[0..self.glyph_len];
    }
};

pub const BorderMode = enum(u8) {
    solid,
    chase,
    progress,
    sweep,
    edge,
};

pub const Layer = struct {
    name: []u8,
    pane_uuid: [32]u8 = @splat(0),
    has_pane: bool = false,
    allow_alt_screen: bool = false,
    border: ?core.palette.RGB = null,
    border_alpha: u8 = 0,
    border_mode: BorderMode = .solid,
    border_pos: u16 = 0,
    border_span: u16 = 180,
    border_dir: i8 = 1,
    cells: std.ArrayList(CellPatch) = .empty,

    fn deinit(self: *Layer, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        self.cells.deinit(allocator);
    }
};

const ChildIo = struct {
    pid: posix.pid_t,
    stdin: posix.fd_t,
    stdout: posix.fd_t,
};

const SpawnFileActions = extern struct {
    __allocated: c_int = 0,
    __used: c_int = 0,
    __actions: ?*anyopaque = null,
    __pad: [16]c_int = @splat(0),
};

extern "c" fn posix_spawn_file_actions_init(actions: *SpawnFileActions) c_int;
extern "c" fn posix_spawn_file_actions_destroy(actions: *SpawnFileActions) c_int;
extern "c" fn posix_spawn_file_actions_adddup2(actions: *SpawnFileActions, fd: c_int, new_fd: c_int) c_int;
extern "c" fn posix_spawnp(
    pid: *posix.pid_t,
    file: [*:0]const u8,
    actions: *const SpawnFileActions,
    attr: ?*const anyopaque,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
) c_int;

pub const OverlayEngine = struct {
    allocator: std.mem.Allocator,
    exec_cmd: ?[]u8 = null,
    child: ?ChildIo = null,
    next_spawn_ms: i64 = 0,

    pending_frames: std.ArrayList([]u8) = .empty,
    in_flight: bool = false,
    send_buf: ?[]u8 = null,
    send_off: usize = 0,
    send_started_ms: i64 = 0,

    recv_hdr: [4]u8 = @splat(0),
    recv_hdr_len: usize = 0,
    recv_body: std.ArrayList(u8) = .empty,
    recv_want: usize = 0,

    layers: std.ArrayList(Layer) = .empty,
    active: bool = false,
    next_tick_ms: i64 = 0,
    changed: bool = false,
    last_focused_uuid: ?[32]u8 = null,
    last_focused_rect: ?PaneRect = null,
    last_visible_floats: std.ArrayList(VisibleFloat) = .empty,
    visible_floats_ready: bool = false,
    last_tab: ?usize = null,
    last_tab_count: usize = 0,
    last_palette_gen: u64 = 0,
    palette_sent: bool = false,
    last_family_root: ?[32]u8 = null,
    last_family_idx: u8 = 0,
    last_zoomed_uuid: ?[32]u8 = null,
    last_sync_input: bool = false,
    last_copy_active: bool = false,
    last_copy_selecting: bool = false,
    last_search_active: bool = false,
    last_search_matches: usize = 0,
    last_search_current: usize = 0,
    last_password: bool = false,
    last_scrolled: bool = false,
    last_html_active: bool = false,
    last_capture_uuid: ?[32]u8 = null,
    float_matrix: FloatMatrix,

    pub fn init(allocator: std.mem.Allocator) OverlayEngine {
        return .{
            .allocator = allocator,
            .float_matrix = FloatMatrix.init(allocator),
        };
    }

    pub fn deinit(self: *OverlayEngine) void {
        self.killChild();
        self.float_matrix.deinit();
        self.last_visible_floats.deinit(self.allocator);
        self.clearLayers();
        self.layers.deinit(self.allocator);
        for (self.pending_frames.items) |f| self.allocator.free(f);
        self.pending_frames.deinit(self.allocator);
        if (self.send_buf) |b| self.allocator.free(b);
        self.recv_body.deinit(self.allocator);
        if (self.exec_cmd) |c| self.allocator.free(c);
    }

    /// Resolve painter command from `HEXE_OVERLAY_EXEC` env var or status config.
    pub fn configure(self: *OverlayEngine, fallback_exec: ?[]const u8) void {
        const chosen = core.compat.getenv("HEXE_OVERLAY_EXEC") orelse fallback_exec;
        if (chosen) |cmd| {
            if (cmd.len == 0) {
                self.setExec(null);
                return;
            }
            self.setExec(cmd);
        } else {
            self.setExec(null);
        }
    }

    fn setExec(self: *OverlayEngine, cmd: ?[]const u8) void {
        if (self.exec_cmd) |cur| {
            if (cmd) |next| {
                if (std.mem.eql(u8, cur, next)) return;
            }
            self.allocator.free(cur);
            self.exec_cmd = null;
            self.killChild();
        }
        if (cmd) |next| {
            self.exec_cmd = self.allocator.dupe(u8, next) catch null;
        }
    }

    pub fn busy(self: *const OverlayEngine) bool {
        return self.in_flight or self.pending_frames.items.len > 0;
    }

    pub fn hasLayers(self: *const OverlayEngine) bool {
        return self.layers.items.len > 0;
    }

    pub fn msUntilDue(self: *const OverlayEngine, now_ms: i64) ?i64 {
        if (self.float_matrix.isPending()) {
            return if (self.float_matrix.isActive(now_ms)) 16 else 0;
        }
        if (self.in_flight or self.pending_frames.items.len > 0) return 4;
        if (!self.active) return null;
        return @max(self.next_tick_ms - now_ms, 0);
    }

    pub fn takeChanged(self: *OverlayEngine) bool {
        const c = self.changed;
        self.changed = false;
        return c;
    }

    /// Emit a pane-scoped event using pane-local cursor coordinates.
    pub fn pushPaneEvent(
        self: *OverlayEngine,
        pane: *Pane,
        topic: []const u8,
        focused: bool,
        data_json: []const u8,
        now_ms: i64,
    ) void {
        if (self.exec_cmd == null) return;
        const cur = pane.vt.getCursor();
        self.pushEvent(
            pane.uuid,
            topic,
            cur.x,
            cur.y,
            pane.width,
            pane.height,
            pane.vt.inAltScreen(),
            focused,
            data_json,
            now_ms,
        );
    }

    /// Emit a pane yank notification for clipboard copy actions.
    pub fn noteYank(self: *OverlayEngine, state: *State, pane: *Pane, byte_len: usize, now_ms: i64) void {
        self.configure(state.config.tabs.status.exec);
        var buf: [64]u8 = undefined;
        if (std.fmt.bufPrint(&buf, "{{\"action\":\"yank\",\"bytes\":{d}}}", .{byte_len})) |js| {
            self.pushPaneEvent(pane, "pane", true, js, now_ms);
        } else |_| {}
    }

    pub fn noteSplit(self: *OverlayEngine, state: *State, pane: *Pane, axis: []const u8, now_ms: i64) void {
        self.configure(state.config.tabs.status.exec);
        const is_h = std.mem.eql(u8, axis, "h");
        const div_x: u16 = if (is_h) pane.x -| 1 else pane.x;
        const div_y: u16 = if (is_h) pane.y else pane.y -| 1;
        const div_len: u16 = if (is_h) pane.height else pane.width;
        var buf: [192]u8 = undefined;
        if (std.fmt.bufPrint(&buf, "{{\"action\":\"split\",\"axis\":\"{s}\",\"div_x\":{d},\"div_y\":{d},\"div_len\":{d},\"screen_w\":{d},\"screen_h\":{d}}}", .{
            axis,
            div_x,
            div_y,
            div_len,
            state.term_width,
            state.term_height,
        })) |js| {
            self.pushPaneEvent(pane, "pane", true, js, now_ms);
        } else |_| {}
    }

    pub fn noteResize(self: *OverlayEngine, state: *State, pane: *Pane, edge: []const u8, now_ms: i64) void {
        self.configure(state.config.tabs.status.exec);
        const is_left = std.mem.eql(u8, edge, "left");
        const is_right = std.mem.eql(u8, edge, "right");
        const is_up = std.mem.eql(u8, edge, "up");
        const axis: []const u8 = if (is_left or is_right) "h" else "v";
        const div_x: u16 = if (is_left) pane.x -| 1 else if (is_right) pane.x +| pane.width else pane.x;
        const div_y: u16 = if (is_up) pane.y -| 1 else if (!is_left and !is_right) pane.y +| pane.height else pane.y;
        const div_len: u16 = if (is_left or is_right) pane.height else pane.width;
        var buf: [200]u8 = undefined;
        if (std.fmt.bufPrint(&buf, "{{\"action\":\"resize\",\"edge\":\"{s}\",\"axis\":\"{s}\",\"div_x\":{d},\"div_y\":{d},\"div_len\":{d},\"screen_w\":{d},\"screen_h\":{d}}}", .{
            edge,
            axis,
            div_x,
            div_y,
            div_len,
            state.term_width,
            state.term_height,
        })) |js| {
            self.pushPaneEvent(pane, "pane", true, js, now_ms);
        } else |_| {}
    }

    pub fn noteFloatShow(self: *OverlayEngine, state: *State, pane: *Pane, now_ms: i64) void {
        self.configure(state.config.tabs.status.exec);
        var buf: [160]u8 = undefined;
        if (std.fmt.bufPrint(&buf, "{{\"action\":\"float_show\",\"fx\":{d},\"fy\":{d},\"fw\":{d},\"fh\":{d},\"screen_w\":{d},\"screen_h\":{d}}}", .{
            state.paneBorderX(pane),
            state.paneBorderY(pane),
            state.paneBorderW(pane),
            state.paneBorderH(pane),
            state.term_width,
            state.term_height,
        })) |js| {
            self.pushPaneEvent(pane, "pane", true, js, now_ms);
        } else |_| {}
    }

    pub fn noteFloatHide(self: *OverlayEngine, state: *State, pane: *Pane, rect: PaneRect, now_ms: i64) void {
        self.configure(state.config.tabs.status.exec);
        var buf: [160]u8 = undefined;
        if (std.fmt.bufPrint(&buf, "{{\"action\":\"float_hide\",\"fx\":{d},\"fy\":{d},\"fw\":{d},\"fh\":{d},\"screen_w\":{d},\"screen_h\":{d}}}", .{
            rect.x,
            rect.y,
            rect.w,
            rect.h,
            state.term_width,
            state.term_height,
        })) |js| {
            self.pushPaneEvent(pane, "pane", true, js, now_ms);
        } else |_| {}
    }

    pub fn noteTabMove(self: *OverlayEngine, state: *State, dir: i8, now_ms: i64) void {
        self.configure(state.config.tabs.status.exec);
        if (self.exec_cmd == null) return;
        const fu = state.getCurrentFocusedUuid() orelse return;
        const fp = state.findPaneByUuid(fu) orelse return;
        const cur_tab = state.activeTabIndex();
        const count = state.view.tab_views.items.len;
        const tc = tabCoordsFor(state, cur_tab);
        const cur = fp.vt.getCursor();
        var buf: [224]u8 = undefined;
        if (std.fmt.bufPrint(&buf, "{{\"action\":\"tab\",\"kind\":\"move\",\"dir\":{d},\"tab\":{d},\"count\":{d},\"tab_x\":{d},\"tab_w\":{d},\"tab_y\":{d},\"screen_w\":{d},\"screen_h\":{d}}}", .{
            dir,
            cur_tab + 1,
            count,
            tc.x,
            tc.w,
            tc.y,
            state.term_width,
            state.term_height,
        })) |js| {
            self.pushEvent(fp.uuid, "mux", cur.x, cur.y, fp.width, fp.height, fp.vt.inAltScreen(), true, js, now_ms);
        } else |_| {}
        self.last_tab = cur_tab;
        self.last_tab_count = count;
    }

    pub fn noteBarClick(self: *OverlayEngine, state: *State, x: u16, y: u16, now_ms: i64) void {
        self.configure(state.config.tabs.status.exec);
        if (self.exec_cmd == null) return;
        const fu = state.getCurrentFocusedUuid() orelse return;
        const fp = state.findPaneByUuid(fu) orelse return;
        const cur = fp.vt.getCursor();
        var buf: [160]u8 = undefined;
        if (std.fmt.bufPrint(&buf, "{{\"action\":\"bar_click\",\"x\":{d},\"y\":{d},\"screen_w\":{d},\"screen_h\":{d}}}", .{
            x,
            y,
            state.term_width,
            state.term_height,
        })) |js| {
            self.pushEvent(fp.uuid, "mux", cur.x, cur.y, fp.width, fp.height, fp.vt.inAltScreen(), true, js, now_ms);
        } else |_| {}
    }

    pub fn noteTabBell(self: *OverlayEngine, state: *State, pane: *Pane, now_ms: i64) void {
        self.configure(state.config.tabs.status.exec);
        if (self.exec_cmd == null) return;
        const active_tab = state.activeTabIndex();
        var owner_tab: ?usize = null;
        for (state.view.tab_views.items, 0..) |*tv, ti| {
            var it = tv.layout.splitIterator();
            while (it.next()) |pane_ptr| {
                if (std.mem.eql(u8, &pane_ptr.*.uuid, &pane.uuid)) {
                    owner_tab = ti;
                    break;
                }
            }
            if (owner_tab != null) break;
        }
        const ti = owner_tab orelse return;
        if (ti == active_tab) return;
        const tc = tabCoordsFor(state, ti);
        const cur = pane.vt.getCursor();
        var buf: [224]u8 = undefined;
        if (std.fmt.bufPrint(&buf, "{{\"action\":\"tab\",\"kind\":\"bell\",\"dir\":0,\"tab\":{d},\"count\":{d},\"tab_x\":{d},\"tab_w\":{d},\"tab_y\":{d},\"screen_w\":{d},\"screen_h\":{d}}}", .{
            ti + 1,
            state.view.tab_views.items.len,
            tc.x,
            tc.w,
            tc.y,
            state.term_width,
            state.term_height,
        })) |js| {
            self.pushEvent(pane.uuid, "mux", cur.x, cur.y, pane.width, pane.height, pane.vt.inAltScreen(), false, js, now_ms);
        } else |_| {}
    }

    /// Push live host terminal palette colors to the overlay engine on attach or theme change.
    pub fn syncPalette(self: *OverlayEngine, state: *State, now_ms: i64) void {
        if (self.exec_cmd == null) return;
        if (self.palette_sent and self.last_palette_gen == state.host_colors.generation) return;
        const frame = buildPaletteFrame(self.allocator, &state.host_colors) catch return orelse return;
        self.enqueueFrame(frame);
        self.palette_sent = true;
        self.last_palette_gen = state.host_colors.generation;
        self.poll(now_ms);
    }

    pub fn notePromptJump(self: *OverlayEngine, state: *State, pane: *Pane, dir: i8, now_ms: i64) void {
        self.configure(state.config.tabs.status.exec);
        var buf: [64]u8 = undefined;
        if (std.fmt.bufPrint(&buf, "{{\"action\":\"prompt_jump\",\"dir\":{d}}}", .{dir})) |js| {
            self.pushPaneEvent(pane, "pane", true, js, now_ms);
        } else |_| {}
    }

    pub fn noteConfigReload(self: *OverlayEngine, state: *State, ok: bool, now_ms: i64) void {
        self.configure(state.config.tabs.status.exec);
        if (self.exec_cmd == null) return;
        const js = if (ok) "{\"action\":\"config_reload\",\"ok\":true}" else "{\"action\":\"config_reload\",\"ok\":false}";
        const cur_tab = state.activeTabIndex();
        if (cur_tab < state.view.tab_views.items.len) {
            var it = state.view.tab_views.items[cur_tab].layout.splitIterator();
            while (it.next()) |pane_ptr| {
                self.pushPaneEvent(pane_ptr.*, "mux", true, js, now_ms);
            }
        }
        if (state.activeFloatingIndex()) |fi| {
            if (fi < state.view.float_views.items.len) {
                self.pushPaneEvent(state.view.float_views.items[fi], "mux", true, js, now_ms);
            }
        }
    }

    /// Observe edge-triggered multiplexer and pane state transitions.
    pub fn syncState(self: *OverlayEngine, state: *State, now_ms: i64) void {
        self.configure(state.config.tabs.status.exec);
        if (self.exec_cmd == null) return;
        self.syncPalette(state, now_ms);

        const fu = state.getCurrentFocusedUuid() orelse return;
        const fp = state.findPaneByUuid(fu) orelse return;
        const cur = fp.vt.getCursor();
        const alt = fp.vt.inAltScreen();
        var buf: [288]u8 = undefined;

        const cur_tab = state.activeTabIndex();
        const cur_count = state.view.tab_views.items.len;
        const tab_changed = if (self.last_tab) |prev_tab| prev_tab != cur_tab else false;
        const count_changed = self.last_tab != null and cur_count != self.last_tab_count;
        const cur_rect: PaneRect = .{
            .x = fp.x,
            .y = fp.y,
            .w = fp.width,
            .h = fp.height,
            .is_float = isFloatPane(state, fp),
        };

        const chip_changed = blk: {
            if (state.familyRootOf(fp)) |root| {
                const idx: u8 = if (state.paneFloatState(fp)) |fs| fs.family_index else 0;
                if (self.last_family_root) |prev_root| {
                    break :blk std.mem.eql(u8, &prev_root, &root) and idx != self.last_family_idx;
                }
            }
            break :blk false;
        };

        var cur_visible: std.ArrayList(VisibleFloat) = .empty;
        defer cur_visible.deinit(self.allocator);
        for (state.view.float_views.items) |vp| {
            if (!float_util.isFloatRenderableOnTab(state, vp, cur_tab)) continue;
            cur_visible.append(self.allocator, .{
                .uuid = vp.uuid,
                .family_root = state.familyRootOf(vp),
            }) catch break;
        }

        var float_toggled = false;
        if (!self.visible_floats_ready) {
            self.visible_floats_ready = true;
        } else if (tab_changed) {
            self.float_matrix.cancel();
        } else {
            var shown_uuid: ?[32]u8 = null;
            for (cur_visible.items) |vf| {
                var existed = false;
                for (self.last_visible_floats.items) |prev| {
                    if (std.mem.eql(u8, &prev.uuid, &vf.uuid)) {
                        existed = true;
                        break;
                    }
                    if (vf.family_root) |fr| {
                        if (prev.family_root) |pfr| {
                            if (std.mem.eql(u8, &fr, &pfr)) {
                                existed = true;
                                break;
                            }
                        }
                    }
                }
                if (!existed) {
                    shown_uuid = vf.uuid;
                    break;
                }
            }

            var hidden_uuid: ?[32]u8 = null;
            for (self.last_visible_floats.items) |prev| {
                var still_there = false;
                for (cur_visible.items) |vf| {
                    if (std.mem.eql(u8, &vf.uuid, &prev.uuid)) {
                        still_there = true;
                        break;
                    }
                    if (prev.family_root) |pfr| {
                        if (vf.family_root) |fr| {
                            if (std.mem.eql(u8, &fr, &pfr)) {
                                still_there = true;
                                break;
                            }
                        }
                    }
                }
                if (!still_there) {
                    hidden_uuid = prev.uuid;
                    break;
                }
            }

            if (!chip_changed) {
                if (shown_uuid) |su| {
                    float_toggled = true;
                    self.float_matrix.startShow(su, now_ms);
                    self.changed = true;
                } else if (hidden_uuid) |hu| {
                    float_toggled = true;
                    self.float_matrix.startHide(hu, now_ms);
                    self.changed = true;
                }
            }
        }
        self.last_visible_floats.clearRetainingCapacity();
        self.last_visible_floats.appendSlice(self.allocator, cur_visible.items) catch {};

        // 1. Focus & float family chip transitions (skip focus event on tab/chip/float toggle).
        const focus_changed = if (self.last_focused_uuid) |prev|
            !std.mem.eql(u8, &prev, &fp.uuid)
        else
            false;
        if (focus_changed) {
            self.last_focused_uuid = fp.uuid;
            if (!tab_changed and !count_changed and !chip_changed and !float_toggled) {
                if (self.last_focused_rect != null and !self.last_focused_rect.?.is_float and !cur_rect.is_float) {
                    const pr = self.last_focused_rect.?;
                    if (std.fmt.bufPrint(&buf, "{{\"action\":\"focus\",\"prev_x\":{d},\"prev_y\":{d},\"prev_w\":{d},\"prev_h\":{d},\"next_x\":{d},\"next_y\":{d},\"next_w\":{d},\"next_h\":{d},\"screen_w\":{d},\"screen_h\":{d}}}", .{
                        pr.x,
                        pr.y,
                        pr.w,
                        pr.h,
                        cur_rect.x,
                        cur_rect.y,
                        cur_rect.w,
                        cur_rect.h,
                        state.term_width,
                        state.term_height,
                    })) |js| {
                        self.pushEvent(fp.uuid, "pane", cur.x, cur.y, fp.width, fp.height, alt, true, js, now_ms);
                    } else |_| {}
                } else {
                    self.pushEvent(fp.uuid, "pane", cur.x, cur.y, fp.width, fp.height, alt, true, "{\"action\":\"focus\"}", now_ms);
                }
            }
        } else if (self.last_focused_uuid == null) {
            self.last_focused_uuid = fp.uuid;
        }
        self.last_focused_rect = cur_rect;

        if (state.familyRootOf(fp)) |root| {
            const idx: u8 = if (state.paneFloatState(fp)) |fs| fs.family_index else 0;
            if (self.last_family_root) |prev_root| {
                if (std.mem.eql(u8, &prev_root, &root) and idx != self.last_family_idx) {
                    const dir: i8 = if (idx > self.last_family_idx) 1 else -1;
                    if (std.fmt.bufPrint(&buf, "{{\"action\":\"chip\",\"dir\":{d},\"index\":{d},\"fx\":{d},\"fy\":{d},\"fw\":{d},\"fh\":{d},\"screen_w\":{d},\"screen_h\":{d}}}", .{
                        dir,
                        idx,
                        state.paneBorderX(fp),
                        state.paneBorderY(fp),
                        state.paneBorderW(fp),
                        state.paneBorderH(fp),
                        state.term_width,
                        state.term_height,
                    })) |js| {
                        self.pushEvent(fp.uuid, "mux", cur.x, cur.y, fp.width, fp.height, alt, true, js, now_ms);
                    } else |_| {}
                }
            }
            self.last_family_root = root;
            self.last_family_idx = idx;
        } else {
            self.last_family_root = null;
            self.last_family_idx = 0;
        }

        // 2. Active tab transition.
        if (tab_changed or count_changed) {
            const dir: i8 = if (self.last_tab) |prev_tab|
                (if (cur_tab > prev_tab) @as(i8, 1) else if (cur_tab < prev_tab) @as(i8, -1) else @as(i8, 0))
            else
                0;
            const kind: []const u8 = if (cur_count > self.last_tab_count)
                "new"
            else if (cur_count < self.last_tab_count)
                "close"
            else
                "switch";
            const tc = tabCoordsFor(state, cur_tab);
            if (std.fmt.bufPrint(&buf, "{{\"action\":\"tab\",\"kind\":\"{s}\",\"dir\":{d},\"tab\":{d},\"count\":{d},\"tab_x\":{d},\"tab_w\":{d},\"tab_y\":{d},\"screen_w\":{d},\"screen_h\":{d}}}", .{
                kind,
                dir,
                cur_tab + 1,
                cur_count,
                tc.x,
                tc.w,
                tc.y,
                state.term_width,
                state.term_height,
            })) |js| {
                self.pushEvent(fp.uuid, "mux", cur.x, cur.y, fp.width, fp.height, alt, true, js, now_ms);
            } else |_| {}
        }
        self.last_tab = cur_tab;
        self.last_tab_count = cur_count;

        // 3. Pane zoom transition.
        const zoom_changed = blk: {
            if (self.last_zoomed_uuid == null and state.zoomed_pane_uuid == null) break :blk false;
            if (self.last_zoomed_uuid != null and state.zoomed_pane_uuid != null) {
                break :blk !std.mem.eql(u8, &self.last_zoomed_uuid.?, &state.zoomed_pane_uuid.?);
            }
            break :blk true;
        };
        if (zoom_changed) {
            if (self.last_zoomed_uuid) |old_z| {
                if (state.findPaneByUuid(old_z)) |op| {
                    self.pushPaneEvent(op, "pane", std.mem.eql(u8, &old_z, &fp.uuid), "{\"action\":\"zoom\",\"active\":false}", now_ms);
                }
            }
            if (state.zoomed_pane_uuid) |new_z| {
                if (state.findPaneByUuid(new_z)) |np| {
                    self.pushPaneEvent(np, "pane", std.mem.eql(u8, &new_z, &fp.uuid), "{\"action\":\"zoom\",\"active\":true}", now_ms);
                }
            }
            self.last_zoomed_uuid = state.zoomed_pane_uuid;
        }

        // 4. Input broadcast / sync mode across visible tiled panes.
        if (state.sync_input != self.last_sync_input or (state.sync_input and tab_changed)) {
            self.last_sync_input = state.sync_input;
            const js = if (state.sync_input) "{\"action\":\"sync\",\"active\":true}" else "{\"action\":\"sync\",\"active\":false}";
            if (cur_tab < state.view.tab_views.items.len) {
                var it = state.view.tab_views.items[cur_tab].layout.splitIterator();
                while (it.next()) |pane_ptr| {
                    const p = pane_ptr.*;
                    self.pushPaneEvent(p, "mux", std.mem.eql(u8, &p.uuid, &fp.uuid), js, now_ms);
                }
            }
        }

        // 5. Copy mode & scrollback search mode transitions.
        if (state.copy_mode.active != self.last_copy_active or
            (state.copy_mode.active and state.copy_mode.selecting != self.last_copy_selecting))
        {
            self.last_copy_active = state.copy_mode.active;
            self.last_copy_selecting = state.copy_mode.selecting;
            if (std.fmt.bufPrint(&buf, "{{\"action\":\"copy\",\"active\":{s},\"selecting\":{s}}}", .{
                if (state.copy_mode.active) "true" else "false",
                if (state.copy_mode.selecting) "true" else "false",
            })) |js| {
                self.pushEvent(fp.uuid, "mode", cur.x, cur.y, fp.width, fp.height, alt, true, js, now_ms);
            } else |_| {}
        }

        if (state.search_mode.active != self.last_search_active or
            (state.search_mode.active and
                (state.search_mode.match_count != self.last_search_matches or
                    state.search_mode.current != self.last_search_current)))
        {
            self.last_search_active = state.search_mode.active;
            self.last_search_matches = state.search_mode.match_count;
            self.last_search_current = state.search_mode.current;
            if (std.fmt.bufPrint(&buf, "{{\"action\":\"search\",\"active\":{s},\"matches\":{d},\"current\":{d}}}", .{
                if (state.search_mode.active) "true" else "false",
                state.search_mode.match_count,
                state.search_mode.current,
            })) |js| {
                self.pushEvent(fp.uuid, "mode", cur.x, cur.y, fp.width, fp.height, alt, true, js, now_ms);
            } else |_| {}
        }

        // 6. Focused pane password-input, scrollback, and live HTML server states.
        const pw = fp.vt.terminal.flags.password_input;
        if (pw != self.last_password) {
            self.last_password = pw;
            const js = if (pw) "{\"action\":\"password\",\"active\":true}" else "{\"action\":\"password\",\"active\":false}";
            self.pushEvent(fp.uuid, "pane", cur.x, cur.y, fp.width, fp.height, alt, true, js, now_ms);
        }

        const sc = fp.isScrolled();
        if (sc != self.last_scrolled) {
            self.last_scrolled = sc;
            const js = if (sc) "{\"action\":\"scrolled\",\"active\":true}" else "{\"action\":\"scrolled\",\"active\":false}";
            self.pushEvent(fp.uuid, "pane", cur.x, cur.y, fp.width, fp.height, alt, true, js, now_ms);
        }

        const html_on = state.html_serve_target != null;
        if (html_on != self.last_html_active or (html_on and focus_changed)) {
            self.last_html_active = html_on;
            const js = if (html_on) "{\"action\":\"html\",\"active\":true}" else "{\"action\":\"html\",\"active\":false}";
            self.pushEvent(fp.uuid, "mux", cur.x, cur.y, fp.width, fp.height, alt, true, js, now_ms);
        }

        // 7. Capture / recording indicator transition.
        const cap_now: ?[32]u8 = if (state.capture.active(now_ms)) state.capture.pane else null;
        const cap_changed = blk: {
            if (self.last_capture_uuid == null and cap_now == null) break :blk false;
            if (self.last_capture_uuid != null and cap_now != null) {
                break :blk !std.mem.eql(u8, &self.last_capture_uuid.?, &cap_now.?);
            }
            break :blk true;
        };
        if (cap_changed) {
            if (self.last_capture_uuid) |old_c| {
                if (state.findPaneByUuid(old_c)) |op| {
                    self.pushPaneEvent(op, "pane", std.mem.eql(u8, &old_c, &fp.uuid), "{\"action\":\"capture\",\"active\":false}", now_ms);
                }
            }
            if (cap_now) |new_c| {
                if (state.findPaneByUuid(new_c)) |np| {
                    self.pushPaneEvent(np, "pane", std.mem.eql(u8, &new_c, &fp.uuid), "{\"action\":\"capture\",\"active\":true}", now_ms);
                }
            }
            self.last_capture_uuid = cap_now;
        }
    }

    /// Emit a pane focus transition event when the focused pane UUID changes.
    pub fn noteFocus(
        self: *OverlayEngine,
        pane_uuid: [32]u8,
        cursor_x: u16,
        cursor_y: u16,
        pane_w: u16,
        pane_h: u16,
        alt_screen: bool,
        now_ms: i64,
    ) void {
        if (self.last_focused_uuid) |prev| {
            if (std.mem.eql(u8, &prev, &pane_uuid)) return;
            self.last_focused_uuid = pane_uuid;
            self.pushEvent(
                pane_uuid,
                "pane",
                cursor_x,
                cursor_y,
                pane_w,
                pane_h,
                alt_screen,
                true,
                "{\"action\":\"focus\"}",
                now_ms,
            );
        } else {
            self.last_focused_uuid = pane_uuid;
        }
    }

    /// Enqueue one pane event frame to send to the overlay engine.
    pub fn pushEvent(
        self: *OverlayEngine,
        pane_uuid: [32]u8,
        topic: []const u8,
        cursor_x: u16,
        cursor_y: u16,
        pane_w: u16,
        pane_h: u16,
        alt_screen: bool,
        focused: bool,
        data_json: []const u8,
        now_ms: i64,
    ) void {
        if (self.exec_cmd == null) return;
        const frame = buildEventFrame(
            self.allocator,
            pane_uuid,
            topic,
            cursor_x,
            cursor_y,
            pane_w,
            pane_h,
            alt_screen,
            focused,
            data_json,
            now_ms,
        ) catch return;
        self.enqueueFrame(frame);
        self.poll(now_ms);
    }

    fn enqueueFrame(self: *OverlayEngine, frame: []u8) void {
        if (self.pending_frames.items.len >= MAX_QUEUED_EVENTS) {
            const dropped = self.pending_frames.orderedRemove(0);
            self.allocator.free(dropped);
        }
        self.pending_frames.append(self.allocator, frame) catch {
            self.allocator.free(frame);
        };
    }

    /// Advance non-blocking I/O and schedule ticks while animations are active.
    pub fn poll(self: *OverlayEngine, now_ms: i64) void {
        if (self.float_matrix.tick(now_ms)) {
            self.changed = true;
        }
        if (self.exec_cmd == null) return;

        // Schedule a tick when active and nothing is already queued or in flight.
        if (self.active and !self.in_flight and self.pending_frames.items.len == 0 and now_ms >= self.next_tick_ms) {
            if (buildTickFrame(self.allocator, now_ms)) |frame| {
                self.enqueueFrame(frame);
            } else |_| {}
        }

        // Start next request if idle.
        if (!self.in_flight and self.pending_frames.items.len > 0) {
            if (!self.ensureChild(now_ms)) {
                // Drop queued frames while backing off after spawn failure.
                for (self.pending_frames.items) |f| self.allocator.free(f);
                self.pending_frames.clearRetainingCapacity();
                self.active = false;
                return;
            }
            self.send_buf = self.pending_frames.orderedRemove(0);
            self.send_off = 0;
            self.send_started_ms = now_ms;
            self.recv_hdr_len = 0;
            self.recv_want = 0;
            self.recv_body.clearRetainingCapacity();
            self.in_flight = true;
        }

        if (!self.in_flight) return;

        // Abort stalled painter so the UI never freezes.
        if (now_ms - self.send_started_ms > HARD_DEADLINE_MS) {
            self.failChild(now_ms);
            return;
        }

        const io = self.child orelse {
            self.failChild(now_ms);
            return;
        };

        // Drain write buffer.
        if (self.send_buf) |buf| {
            while (self.send_off < buf.len) {
                const n = core.compat.writeFd(io.stdin, buf[self.send_off..]) catch |err| switch (err) {
                    error.WouldBlock => break,
                    else => {
                        self.failChild(now_ms);
                        return;
                    },
                };
                if (n == 0) {
                    self.failChild(now_ms);
                    return;
                }
                self.send_off += n;
            }
            if (self.send_off >= buf.len) {
                self.allocator.free(buf);
                self.send_buf = null;
                self.send_off = 0;
            }
        }

        // Read response frame once write completed (or even if pipelined).
        while (self.recv_hdr_len < 4) {
            const n = posix.read(io.stdout, self.recv_hdr[self.recv_hdr_len..4]) catch |err| switch (err) {
                error.WouldBlock => return,
                else => {
                    self.failChild(now_ms);
                    return;
                },
            };
            if (n == 0) {
                self.failChild(now_ms);
                return;
            }
            self.recv_hdr_len += n;
            if (self.recv_hdr_len == 4) {
                const len = std.mem.readInt(u32, &self.recv_hdr, .big);
                if (len == 0 or len > MAX_FRAME) {
                    self.failChild(now_ms);
                    return;
                }
                self.recv_want = len;
                self.recv_body.clearRetainingCapacity();
                self.recv_body.ensureTotalCapacity(self.allocator, len) catch {
                    self.failChild(now_ms);
                    return;
                };
            }
        }

        while (self.recv_body.items.len < self.recv_want) {
            var tmp: [4096]u8 = undefined;
            const remaining = self.recv_want - self.recv_body.items.len;
            const chunk = @min(remaining, tmp.len);
            const n = posix.read(io.stdout, tmp[0..chunk]) catch |err| switch (err) {
                error.WouldBlock => return,
                else => {
                    self.failChild(now_ms);
                    return;
                },
            };
            if (n == 0) {
                self.failChild(now_ms);
                return;
            }
            self.recv_body.appendSlice(self.allocator, tmp[0..n]) catch {
                self.failChild(now_ms);
                return;
            };
        }

        // Complete reply received.
        self.applyResponse(self.recv_body.items, now_ms);
        self.in_flight = false;
        self.recv_hdr_len = 0;
        self.recv_want = 0;
        self.recv_body.clearRetainingCapacity();

        // Immediately kick the next queued event if any.
        if (self.pending_frames.items.len > 0) {
            self.poll(now_ms);
        }
    }

    fn applyResponse(self: *OverlayEngine, body: []const u8, now_ms: i64) void {
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, body, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const root = parsed.value.object;
        const ok_v = root.get("ok") orelse return;
        if (ok_v != .bool or !ok_v.bool) return;
        if (root.get("layers") == null and root.get("active") == null) return;

        const was_nonempty = self.layers.items.len > 0;
        self.clearLayers();

        if (root.get("active")) |act| {
            self.active = act == .bool and act.bool;
        } else {
            self.active = false;
        }

        var delay_ms: i64 = 16;
        if (root.get("next_frame_ms")) |nf| {
            if (nf == .integer and nf.integer >= 16 and nf.integer <= 1000) {
                delay_ms = nf.integer;
            }
        }
        self.next_tick_ms = now_ms + delay_ms;

        if (root.get("layers")) |layers_v| {
            if (layers_v == .array) {
                for (layers_v.array.items) |lv| {
                    if (lv != .object) continue;
                    self.parseLayer(lv.object);
                }
            }
        }

        if (was_nonempty or self.layers.items.len > 0) {
            self.changed = true;
        }
    }

    fn parseLayer(self: *OverlayEngine, obj: std.json.ObjectMap) void {
        const name_str = if (obj.get("name")) |n| (if (n == .string) n.string else "overlay") else "overlay";

        var border: ?core.palette.RGB = null;
        var border_alpha: u8 = 0;
        var border_mode: BorderMode = .solid;
        var border_pos: u16 = 0;
        var border_span: u16 = 180;
        var border_dir: i8 = 1;
        if (obj.get("border")) |bv| {
            if (bv == .string) {
                border = parseHexRgb(bv.string);
                if (border != null) border_alpha = 85;
            }
        }
        if (obj.get("border_alpha")) |ba| {
            if (ba == .integer) {
                border_alpha = @intCast(std.math.clamp(ba.integer, 0, 100));
            }
        }
        if (obj.get("border_mode")) |bm| {
            if (bm == .string) {
                if (std.mem.eql(u8, bm.string, "chase")) border_mode = .chase
                else if (std.mem.eql(u8, bm.string, "progress")) border_mode = .progress
                else if (std.mem.eql(u8, bm.string, "sweep")) border_mode = .sweep
                else if (std.mem.eql(u8, bm.string, "edge")) border_mode = .edge;
            }
        }
        if (obj.get("border_pos")) |bp| {
            if (bp == .integer) {
                border_pos = @intCast(std.math.clamp(bp.integer, 0, 1000));
            }
        }
        if (obj.get("border_span")) |bs| {
            if (bs == .integer) {
                border_span = @intCast(std.math.clamp(bs.integer, 1, 1000));
            }
        }
        if (obj.get("border_dir")) |bd| {
            if (bd == .integer) {
                border_dir = @intCast(std.math.clamp(bd.integer, -2, 2));
            }
        }
        if (border_alpha == 0) border = null;

        const cells_arr: ?[]const std.json.Value = if (obj.get("cells")) |cv|
            (if (cv == .array) cv.array.items else null)
        else
            null;
        if ((cells_arr == null or cells_arr.?.len == 0) and border == null) return;

        var layer = Layer{
            .name = self.allocator.dupe(u8, name_str) catch return,
            .border = border,
            .border_alpha = border_alpha,
            .border_mode = border_mode,
            .border_pos = border_pos,
            .border_span = border_span,
            .border_dir = border_dir,
        };
        errdefer layer.deinit(self.allocator);

        if (obj.get("pane")) |pv| {
            if (pv == .string and pv.string.len == 32) {
                @memcpy(&layer.pane_uuid, pv.string[0..32]);
                layer.has_pane = true;
            }
        }
        if (obj.get("alt_screen")) |av| {
            if (av == .bool) layer.allow_alt_screen = av.bool;
        }

        if (cells_arr) |items_all| {
            layer.cells.ensureTotalCapacity(self.allocator, items_all.len) catch return;
            for (items_all) |cv| {
                if (cv != .array or cv.array.items.len < 4) continue;
                const items = cv.array.items;
                if (items[0] != .integer or items[1] != .integer or items[2] != .string or items[3] != .string) continue;
                if (items[0].integer < 0 or items[1].integer < 0) continue;
                if (items[0].integer > std.math.maxInt(u16) or items[1].integer > std.math.maxInt(u16)) continue;

                const glyph_str = items[2].string;
                if (glyph_str.len > 16) continue;

                var has_fg = false;
                var fg = core.palette.RGB{ .r = 255, .g = 255, .b = 255 };
                if (items[3].string.len > 0) {
                    fg = parseHexRgb(items[3].string) orelse continue;
                    has_fg = true;
                }

                var alpha: u8 = 100;
                if (items.len >= 5 and items[4] == .integer) {
                    alpha = @intCast(std.math.clamp(items[4].integer, 0, 100));
                }
                if (alpha == 0) continue;

                var bg: ?core.palette.RGB = null;
                if (items.len >= 6 and items[5] == .string and items[5].string.len > 0) {
                    bg = parseHexRgb(items[5].string);
                }

                if (glyph_str.len == 0 and !has_fg and bg == null) continue;
                if (glyph_str.len > 0 and !has_fg) continue;

                var patch = CellPatch{
                    .x = @intCast(items[0].integer),
                    .y = @intCast(items[1].integer),
                    .has_fg = has_fg,
                    .fg = fg,
                    .alpha = alpha,
                    .bg = bg,
                };
                if (glyph_str.len > 0) {
                    @memcpy(patch.glyph[0..glyph_str.len], glyph_str);
                    patch.glyph_len = @intCast(glyph_str.len);
                }
                layer.cells.append(self.allocator, patch) catch break;
            }
        }

        if (layer.cells.items.len == 0 and layer.border == null) {
            layer.deinit(self.allocator);
            return;
        }
        self.layers.append(self.allocator, layer) catch {
            layer.deinit(self.allocator);
        };
    }

    fn clearLayers(self: *OverlayEngine) void {
        for (self.layers.items) |*l| l.deinit(self.allocator);
        self.layers.clearRetainingCapacity();
    }

    fn ensureChild(self: *OverlayEngine, now_ms: i64) bool {
        if (self.child != null) return true;
        if (now_ms < self.next_spawn_ms) return false;
        const cmd = self.exec_cmd orelse return false;
        self.child = spawnChild(self.allocator, cmd) catch {
            self.next_spawn_ms = now_ms + RETRY_BACKOFF_MS;
            return false;
        };
        return true;
    }

    fn failChild(self: *OverlayEngine, now_ms: i64) void {
        self.killChild();
        self.in_flight = false;
        if (self.send_buf) |b| {
            self.allocator.free(b);
            self.send_buf = null;
        }
        self.send_off = 0;
        self.recv_hdr_len = 0;
        self.recv_want = 0;
        self.recv_body.clearRetainingCapacity();
        self.active = false;
        if (self.layers.items.len > 0) {
            self.clearLayers();
            self.changed = true;
        }
        self.next_spawn_ms = now_ms + RETRY_BACKOFF_MS;
    }

    fn killChild(self: *OverlayEngine) void {
        self.palette_sent = false;
        const io = self.child orelse return;
        self.child = null;
        core.compat.closeFd(io.stdin);
        core.compat.closeFd(io.stdout);
        _ = posix.kill(io.pid, posix.SIG.TERM) catch {};
        _ = core.compat.waitpid(io.pid, posix.W.NOHANG);
    }
};

/// Composite all active sparse overlay layers onto `renderer`'s vaxis grid.
pub fn composite(state: *State, renderer: *Renderer) void {
    if (state.overlay_engine.exec_cmd != null) {
        markUsedPalette(&state.host_colors);
    }
    if (!state.overlay_engine.hasLayers()) return;
    const active_tab = state.activeTabIndex();
    const arena = renderer.frame_arena.allocator();
    const default_bg: core.palette.RGB = state.host_colors.background orelse .{ .r = 18, .g = 18, .b = 24 };
    const default_fg: core.palette.RGB = state.host_colors.foreground orelse .{ .r = 220, .g = 224, .b = 232 };

    for (state.overlay_engine.layers.items) |*layer| {
        if (layer.has_pane) {
            const pane = findVisiblePane(state, layer.pane_uuid, active_tab) orelse continue;
            const is_float = isFloatPane(state, pane);

            if (!is_float and pane.focused) {
                if (layer.border) |border_rgb| {
                    if (layer.border_alpha > 0) {
                        tintOuterFrame(state, renderer, active_tab, border_rgb, layer, default_fg, default_bg);
                    }
                }
            }
            if (pane.vt.inAltScreen() and !layer.allow_alt_screen) continue;

            for (layer.cells.items) |*patch| {
                if (patch.x >= pane.width or patch.y >= pane.height) continue;
                const cx = pane.x + patch.x;
                const cy = pane.y + patch.y;
                if (cx >= state.term_width or cy >= state.term_height) continue;
                if (!is_float and occludedByFloat(state, cx, cy, active_tab)) continue;
                compositeCell(renderer, arena, cx, cy, patch, &state.host_colors, default_fg, default_bg);
            }
        } else {
            if (layer.border) |border_rgb| {
                if (layer.border_alpha > 0) {
                    tintOuterFrame(state, renderer, active_tab, border_rgb, layer, default_fg, default_bg);
                }
            }
            for (layer.cells.items) |*patch| {
                if (patch.x >= state.term_width or patch.y >= state.term_height) continue;
                compositeCell(renderer, arena, patch.x, patch.y, patch, &state.host_colors, default_fg, default_bg);
            }
        }
    }
}

fn resolveCellColor(color: vaxis.Color, hc: *const host_colors_mod.HostColors, fallback: core.palette.RGB) core.palette.RGB {
    return switch (color) {
        .rgb => |rgb| .{ .r = rgb[0], .g = rgb[1], .b = rgb[2] },
        .index => |idx| hc.palette[idx] orelse fallback,
        else => fallback,
    };
}

fn compositeCell(
    renderer: *Renderer,
    arena: std.mem.Allocator,
    cx: u16,
    cy: u16,
    patch: *const CellPatch,
    hc: *const host_colors_mod.HostColors,
    default_fg: core.palette.RGB,
    default_bg: core.palette.RGB,
) void {
    const existing = renderer.getVaxisCell(cx, cy) orelse vaxis.Cell{};
    var c = existing;

    const existing_bg = resolveCellColor(existing.style.bg, hc, default_bg);
    const existing_fg = resolveCellColor(existing.style.fg, hc, default_fg);

    if (patch.glyph_len == 0 or isBoxDrawing(existing.char.grapheme)) {
        if (patch.has_fg) {
            const fg_out = if (patch.alpha >= 100) patch.fg else core.blend.mixRgb(patch.fg, existing_fg, patch.alpha);
            c.style.fg = .{ .rgb = .{ fg_out.r, fg_out.g, fg_out.b } };
        }
        if (patch.bg) |explicit_bg| {
            const bg_out = if (patch.alpha >= 100) explicit_bg else core.blend.mixRgb(explicit_bg, existing_bg, patch.alpha);
            c.style.bg = .{ .rgb = .{ bg_out.r, bg_out.g, bg_out.b } };
        }
        renderer.setVaxisCell(cx, cy, c);
        return;
    }

    const bg_rgb: core.palette.RGB = if (patch.bg) |explicit_bg|
        (if (patch.alpha >= 100) explicit_bg else core.blend.mixRgb(explicit_bg, existing_bg, patch.alpha))
    else
        existing_bg;

    const blended = if (patch.alpha >= 100)
        patch.fg
    else
        core.blend.mixRgb(patch.fg, bg_rgb, patch.alpha);

    const grapheme = arena.dupe(u8, patch.glyphSlice()) catch return;
    c.char = .{ .grapheme = grapheme, .width = 1 };
    c.style.fg = .{ .rgb = .{ blended.r, blended.g, blended.b } };
    if (patch.bg != null) {
        c.style.bg = .{ .rgb = .{ bg_rgb.r, bg_rgb.g, bg_rgb.b } };
    }
    renderer.setVaxisCell(cx, cy, c);
}

fn isBoxDrawing(g: []const u8) bool {
    return g.len == 3 and g[0] == 0xE2 and (g[1] == 0x94 or g[1] == 0x95);
}

fn isInOuterMargin(state: *const State, x: u16, y: u16) bool {
    if (x < state.layout_x or x >= state.layout_x +| state.layout_width) return true;
    const inner_bottom = state.layout_y +| state.layout_height +| state.status_height;
    return y < state.layout_y or y >= inner_bottom;
}

fn tintBorderCell(
    renderer: *Renderer,
    hc: *const host_colors_mod.HostColors,
    x: u16,
    y: u16,
    glyph: []const u8,
    rgb: core.palette.RGB,
    alpha: u8,
    default_fg: core.palette.RGB,
    default_bg: core.palette.RGB,
    allow_gutter_draw: bool,
) void {
    var cell = renderer.getVaxisCell(x, y) orelse return;
    if (isBoxDrawing(cell.char.grapheme)) {
        const base_fg = resolveCellColor(cell.style.fg, hc, default_fg);
        const out = if (alpha >= 100) rgb else core.blend.mixRgb(rgb, base_fg, alpha);
        cell.style.fg = .{ .rgb = .{ out.r, out.g, out.b } };
        renderer.setVaxisCell(x, y, cell);
        return;
    }
    if (!allow_gutter_draw) return;
    const base_bg = resolveCellColor(cell.style.bg, hc, default_bg);
    const out = if (alpha >= 100) rgb else core.blend.mixRgb(rgb, base_bg, alpha);
    cell.char = .{ .grapheme = glyph, .width = 1 };
    cell.style.fg = .{ .rgb = .{ out.r, out.g, out.b } };
    renderer.setVaxisCell(x, y, cell);
}

fn borderAlphaAt(
    mode: BorderMode,
    base_alpha: u8,
    pos: u16,
    span: u16,
    dir: i8,
    edge_bit: u16,
    perim_p: u16,
    axis_x: u16,
    axis_y: u16,
) u8 {
    if (base_alpha == 0) return 0;
    return switch (mode) {
        .solid => base_alpha,
        .edge => if ((pos & edge_bit) != 0) base_alpha else 0,
        .progress => if (perim_p <= pos) base_alpha else @max(base_alpha / 5, 1),
        .chase => blk: {
            const sp: u32 = @max(@as(u32, span), 40);
            const p: u32 = perim_p;
            const head: u32 = pos % 1000;
            const dist: u32 = if (dir >= 0)
                (if (head >= p) head - p else 1000 + head - p)
            else
                (if (p >= head) p - head else 1000 + p - head);
            if (dist < sp) {
                const remain = sp - dist;
                const floor_a: u32 = @as(u32, base_alpha) / 4;
                const boost = ((@as(u32, base_alpha) - floor_a) * remain) / sp;
                break :blk @intCast(@min(floor_a + boost, 100));
            }
            break :blk @as(u8, @intCast(@as(u32, base_alpha) / 5));
        },
        .sweep => blk: {
            const vertical = (dir == 2 or dir == -2);
            const u: i32 = if (vertical) @as(i32, axis_y) else @as(i32, axis_x);
            const sp: u32 = @max(@as(u32, span), 60);
            const forward = (dir >= 0);
            const behind: i32 = if (forward) @as(i32, pos) - u else u - @as(i32, pos);
            if (behind >= 0 and @as(u32, @intCast(behind)) < sp) {
                const remain = sp - @as(u32, @intCast(behind));
                break :blk @intCast((@as(u32, base_alpha) * remain) / sp);
            }
            break :blk 0;
        },
    };
}

const FrameBounds = struct { x: i32, y: i32, w: i32, h: i32 };

fn outerFrameBounds(
    layout_x: u16,
    layout_y: u16,
    layout_width: u16,
    layout_height: u16,
    status_height: u16,
    margin_bottom: u16,
) FrameBounds {
    const wrap_status: i32 = if (status_height > 0 and margin_bottom > 0) @as(i32, status_height) else 0;
    return .{
        .x = @as(i32, layout_x) - 1,
        .y = @as(i32, layout_y) - 1,
        .w = @as(i32, layout_width) + 2,
        .h = @as(i32, layout_height) + 2 + wrap_status,
    };
}

// Draws an overlay border ring strictly around the outer mux window margin.
fn tintOuterFrame(
    state: *State,
    renderer: *Renderer,
    active_tab: usize,
    rgb: core.palette.RGB,
    layer: *const Layer,
    default_fg: core.palette.RGB,
    default_bg: core.palette.RGB,
) void {
    const bounds = outerFrameBounds(
        state.layout_x,
        state.layout_y,
        state.layout_width,
        state.layout_height,
        state.status_height,
        state.margin_bottom,
    );
    const bx = bounds.x;
    const by = bounds.y;
    const bw = bounds.w;
    const bh = bounds.h;
    if (bw < 2 or bh < 2) return;

    const max_x: i32 = @intCast(state.term_width);
    const max_y: i32 = @intCast(state.term_height);
    const x0 = bx;
    const x1 = bx + bw - 1;
    const y0 = by;
    const y1 = by + bh - 1;
    const perim: u32 = @intCast(@max(2 * (bw - 1) + 2 * (bh - 1), 1));
    const w_span: u32 = @intCast(@max(bw - 1, 1));
    const h_span: u32 = @intCast(@max(bh - 1, 1));

    var x = x0;
    while (x <= x1) : (x += 1) {
        if (x >= 0 and x < max_x) {
            const ux: u16 = @intCast(x);
            const dx: u32 = @intCast(x - x0);
            const ax: u16 = @intCast((dx * 1000) / w_span);
            if (y0 >= 0 and y0 < max_y) {
                const uy: u16 = @intCast(y0);
                if (isInOuterMargin(state, ux, uy) and !occludedByFloat(state, ux, uy, active_tab)) {
                    const pp: u16 = @intCast((dx * 1000) / perim);
                    const a = borderAlphaAt(layer.border_mode, layer.border_alpha, layer.border_pos, layer.border_span, layer.border_dir, 1, pp, ax, 0);
                    if (a > 0) {
                        const g: []const u8 = if (x == x0) "╭" else if (x == x1) "╮" else "─";
                        tintBorderCell(renderer, &state.host_colors, ux, uy, g, rgb, a, default_fg, default_bg, true);
                    }
                }
            }
            if (y1 >= 0 and y1 < max_y) {
                const uy: u16 = @intCast(y1);
                if (isInOuterMargin(state, ux, uy) and !occludedByFloat(state, ux, uy, active_tab)) {
                    const step: u32 = w_span + h_span + (w_span - dx);
                    const pp: u16 = @intCast((step * 1000) / perim);
                    const a = borderAlphaAt(layer.border_mode, layer.border_alpha, layer.border_pos, layer.border_span, layer.border_dir, 2, pp, ax, 1000);
                    if (a > 0) {
                        const g: []const u8 = if (x == x0) "╰" else if (x == x1) "╯" else "─";
                        tintBorderCell(renderer, &state.host_colors, ux, uy, g, rgb, a, default_fg, default_bg, true);
                    }
                }
            }
        }
    }

    var y = y0 + 1;
    while (y < y1) : (y += 1) {
        if (y >= 0 and y < max_y) {
            const uy: u16 = @intCast(y);
            const dy: u32 = @intCast(y - y0);
            const ay: u16 = @intCast((dy * 1000) / h_span);
            if (x0 >= 0 and x0 < max_x) {
                const ux: u16 = @intCast(x0);
                if (isInOuterMargin(state, ux, uy) and !occludedByFloat(state, ux, uy, active_tab)) {
                    const step: u32 = 2 * w_span + h_span + (h_span - dy);
                    const pp: u16 = @intCast((step * 1000) / perim);
                    const a = borderAlphaAt(layer.border_mode, layer.border_alpha, layer.border_pos, layer.border_span, layer.border_dir, 4, pp, 0, ay);
                    if (a > 0) {
                        tintBorderCell(renderer, &state.host_colors, ux, uy, "│", rgb, a, default_fg, default_bg, true);
                    }
                }
            }
            if (x1 >= 0 and x1 < max_x) {
                const ux: u16 = @intCast(x1);
                if (isInOuterMargin(state, ux, uy) and !occludedByFloat(state, ux, uy, active_tab)) {
                    const step: u32 = w_span + dy;
                    const pp: u16 = @intCast((step * 1000) / perim);
                    const a = borderAlphaAt(layer.border_mode, layer.border_alpha, layer.border_pos, layer.border_span, layer.border_dir, 8, pp, 1000, ay);
                    if (a > 0) {
                        tintBorderCell(renderer, &state.host_colors, ux, uy, "│", rgb, a, default_fg, default_bg, true);
                    }
                }
            }
        }
    }
}

fn findVisiblePane(state: *State, uuid: [32]u8, active_tab: usize) ?*Pane {
    for (state.view.float_views.items) |fp| {
        if (std.mem.eql(u8, &fp.uuid, &uuid)) {
            return if (float_util.isFloatRenderableOnTab(state, fp, active_tab)) fp else null;
        }
    }
    if (active_tab >= state.view.tab_views.items.len) return null;
    var it = state.view.tab_views.items[active_tab].layout.splitIterator();
    while (it.next()) |pane_ptr| {
        const p = pane_ptr.*;
        if (std.mem.eql(u8, &p.uuid, &uuid)) {
            if (state.zoomed_pane_uuid) |zu| {
                if (!std.mem.eql(u8, &p.uuid, &zu)) return null;
            }
            return p;
        }
    }
    return null;
}

fn isFloatPane(state: *State, pane: *Pane) bool {
    for (state.view.float_views.items) |fp| {
        if (fp == pane) return true;
    }
    return false;
}

fn occludedByFloat(state: *State, x: u16, y: u16, active_tab: usize) bool {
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

fn buildEventFrame(
    allocator: std.mem.Allocator,
    pane_uuid: [32]u8,
    topic: []const u8,
    cursor_x: u16,
    cursor_y: u16,
    pane_w: u16,
    pane_h: u16,
    alt_screen: bool,
    focused: bool,
    data_json: []const u8,
    now_ms: i64,
) ![]u8 {
    const frame = try std.fmt.allocPrint(
        allocator,
        "\x00\x00\x00\x00{{\"op\":\"event\",\"pane\":\"{s}\",\"topic\":\"{s}\",\"now_ms\":{d},\"pane_w\":{d},\"pane_h\":{d},\"cursor_x\":{d},\"cursor_y\":{d},\"alt_screen\":{s},\"focused\":{s},\"data\":{s}}}",
        .{
            pane_uuid[0..],
            topic,
            now_ms,
            pane_w,
            pane_h,
            cursor_x,
            cursor_y,
            if (alt_screen) "true" else "false",
            if (focused) "true" else "false",
            data_json,
        },
    );
    const payload_len: u32 = @intCast(frame.len - 4);
    std.mem.writeInt(u32, frame[0..4], payload_len, .big);
    return frame;
}

fn buildTickFrame(allocator: std.mem.Allocator, now_ms: i64) ![]u8 {
    const frame = try std.fmt.allocPrint(
        allocator,
        "\x00\x00\x00\x00{{\"op\":\"tick\",\"now_ms\":{d}}}",
        .{now_ms},
    );
    const payload_len: u32 = @intCast(frame.len - 4);
    std.mem.writeInt(u32, frame[0..4], payload_len, .big);
    return frame;
}

fn tabCoordsFor(state: *State, tab_idx: usize) TabCoords {
    const bar_y = state.statusBarRow();
    if (statusbar.tabSpan(state, &state.config, state.view.tab_views, state.activeTabIndex(), state.runtime.sessionName(), tab_idx)) |sp| {
        return .{ .x = sp.x, .w = @max(sp.w, 1), .y = bar_y };
    }
    const bar_x = state.statusBarX();
    const bar_w = @max(state.statusBarWidth(), 1);
    const w: u16 = @min(bar_w, 8);
    return .{ .x = bar_x +| ((bar_w -| w) / 2), .w = w, .y = bar_y };
}

fn markUsedPalette(hc: *host_colors_mod.HostColors) void {
    _ = hc.resolveForeground();
    _ = hc.resolveBackground();
    for (0..40) |i| _ = hc.resolvePalette(@intCast(i));
    for (232..256) |i| _ = hc.resolvePalette(@intCast(i));
}

fn buildPaletteFrame(allocator: std.mem.Allocator, hc: *const host_colors_mod.HostColors) !?[]u8 {
    var has_any = hc.foreground != null or hc.background != null;
    if (!has_any) {
        for (0..40) |i| {
            if (hc.palette[i] != null) {
                has_any = true;
                break;
            }
        }
    }
    if (!has_any) return null;

    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    try buf.appendSlice(allocator, "\x00\x00\x00\x00{\"op\":\"palette\"");
    var tmp: [32]u8 = undefined;
    if (hc.foreground) |fg| {
        const s = try std.fmt.bufPrint(&tmp, ",\"fg\":\"#{x:0>2}{x:0>2}{x:0>2}\"", .{ fg.r, fg.g, fg.b });
        try buf.appendSlice(allocator, s);
    }
    if (hc.background) |bg| {
        const s = try std.fmt.bufPrint(&tmp, ",\"bg\":\"#{x:0>2}{x:0>2}{x:0>2}\"", .{ bg.r, bg.g, bg.b });
        try buf.appendSlice(allocator, s);
    }
    try buf.appendSlice(allocator, ",\"colors\":{");
    var first = true;
    const ranges = [_][2]usize{ .{ 0, 40 }, .{ 232, 256 } };
    for (ranges) |r| {
        for (r[0]..r[1]) |i| {
            const rgb = hc.palette[i] orelse continue;
            if (!first) try buf.append(allocator, ',');
            first = false;
            const s = try std.fmt.bufPrint(&tmp, "\"{d}\":\"#{x:0>2}{x:0>2}{x:0>2}\"", .{ i, rgb.r, rgb.g, rgb.b });
            try buf.appendSlice(allocator, s);
        }
    }
    try buf.appendSlice(allocator, "}}");

    const owned = try buf.toOwnedSlice(allocator);
    const payload_len: u32 = @intCast(owned.len - 4);
    std.mem.writeInt(u32, owned[0..4], payload_len, .big);
    return owned;
}

fn parseHexRgb(s: []const u8) ?core.palette.RGB {
    const hex = if (s.len == 7 and s[0] == '#') s[1..] else if (s.len == 6) s else return null;
    const r = std.fmt.parseUnsigned(u8, hex[0..2], 16) catch return null;
    const g = std.fmt.parseUnsigned(u8, hex[2..4], 16) catch return null;
    const b = std.fmt.parseUnsigned(u8, hex[4..6], 16) catch return null;
    return .{ .r = r, .g = g, .b = b };
}

fn spawnChild(allocator: std.mem.Allocator, cmd: []const u8) !ChildIo {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var list: std.ArrayList(?[*:0]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, cmd, ' ');
    while (it.next()) |word| {
        try list.append(a, try a.dupeSentinel(u8, word, 0));
    }
    if (list.items.len == 0) return error.EmptyCommand;
    const argv = try list.toOwnedSliceSentinel(a, null);

    const to_child = try core.compat.pipe2(.{ .CLOEXEC = true });
    const from_child = core.compat.pipe2(.{ .CLOEXEC = true }) catch |err| {
        core.compat.closeFd(to_child[0]);
        core.compat.closeFd(to_child[1]);
        return err;
    };
    defer core.compat.closeFd(to_child[0]);
    defer core.compat.closeFd(from_child[1]);
    errdefer core.compat.closeFd(to_child[1]);
    errdefer core.compat.closeFd(from_child[0]);

    var actions: SpawnFileActions = .{};
    if (posix_spawn_file_actions_init(&actions) != 0) return error.SpawnFailed;
    defer _ = posix_spawn_file_actions_destroy(&actions);
    if (posix_spawn_file_actions_adddup2(&actions, to_child[0], posix.STDIN_FILENO) != 0) return error.SpawnFailed;
    if (posix_spawn_file_actions_adddup2(&actions, from_child[1], posix.STDOUT_FILENO) != 0) return error.SpawnFailed;

    var pid: posix.pid_t = 0;
    if (posix_spawnp(&pid, argv[0].?, &actions, null, argv.ptr, @ptrCast(std.c.environ)) != 0) {
        return error.SpawnFailed;
    }

    core.ipc.setNonBlocking(to_child[1]) catch {};
    core.ipc.setNonBlocking(from_child[0]) catch {};
    return .{ .pid = pid, .stdin = to_child[1], .stdout = from_child[0] };
}

test "parseHexRgb and sparse layer response decoding" {
    const rgb = parseHexRgb("#34d399").?;
    try std.testing.expectEqual(core.palette.RGB{ .r = 0x34, .g = 0xd3, .b = 0x99 }, rgb);
    try std.testing.expect(parseHexRgb("invalid") == null);

    var eng = OverlayEngine.init(std.testing.allocator);
    defer eng.deinit();
    const reply =
        "{\"ok\":true,\"version\":1,\"active\":true,\"next_frame_ms\":16,\"layers\":[" ++
        "{\"name\":\"spark\",\"pane\":\"0123456789abcdef0123456789abcdef\",\"border\":\"#ff5566\",\"border_alpha\":75,\"cells\":[" ++
        "[10,5,\"⠐\",\"#34d399\",80]," ++
        "[11,5,\"\",\"#ff6677\",70,\"#551118\"]," ++
        "[12,5,\"\",\"\",60,\"#223344\"]" ++
        "]}" ++
        "]}";
    eng.applyResponse(reply, 1000);
    try std.testing.expect(eng.active);
    try std.testing.expect(eng.takeChanged());
    try std.testing.expectEqual(@as(usize, 1), eng.layers.items.len);
    const layer = eng.layers.items[0];
    try std.testing.expectEqual(core.palette.RGB{ .r = 0xff, .g = 0x55, .b = 0x66 }, layer.border.?);
    try std.testing.expectEqual(@as(u8, 75), layer.border_alpha);
    try std.testing.expectEqual(@as(usize, 3), layer.cells.items.len);
    const cell = layer.cells.items[0];
    try std.testing.expectEqual(@as(u16, 10), cell.x);
    try std.testing.expectEqual(@as(u16, 5), cell.y);
    try std.testing.expectEqualStrings("⠐", cell.glyphSlice());
    try std.testing.expectEqual(@as(u8, 80), cell.alpha);
    const tint = layer.cells.items[1];
    try std.testing.expectEqual(@as(u8, 0), tint.glyph_len);
    try std.testing.expect(tint.has_fg);
    try std.testing.expectEqual(core.palette.RGB{ .r = 0x55, .g = 0x11, .b = 0x18 }, tint.bg.?);
    const bg_only = layer.cells.items[2];
    try std.testing.expectEqual(@as(u8, 0), bg_only.glyph_len);
    try std.testing.expect(!bg_only.has_fg);
    try std.testing.expectEqual(core.palette.RGB{ .r = 0x22, .g = 0x33, .b = 0x44 }, bg_only.bg.?);
    try std.testing.expect(isBoxDrawing("─"));
    try std.testing.expect(isBoxDrawing("╭"));
    try std.testing.expect(!isBoxDrawing("a"));
}

test "border modes decode and compute per-edge alpha" {
    var eng = OverlayEngine.init(std.testing.allocator);
    defer eng.deinit();
    const reply =
        "{\"ok\":true,\"version\":1,\"active\":true,\"next_frame_ms\":16,\"layers\":[" ++
        "{\"name\":\"spark\",\"pane\":\"0123456789abcdef0123456789abcdef\"," ++
        "\"border\":\"#50d8ff\",\"border_alpha\":90,\"border_mode\":\"chase\"," ++
        "\"border_pos\":250,\"border_span\":200,\"border_dir\":1,\"cells\":[]}" ++
        "]}";
    eng.applyResponse(reply, 1000);
    try std.testing.expectEqual(@as(usize, 1), eng.layers.items.len);
    const layer = eng.layers.items[0];
    try std.testing.expectEqual(BorderMode.chase, layer.border_mode);
    try std.testing.expectEqual(@as(u16, 250), layer.border_pos);
    try std.testing.expectEqual(@as(u16, 200), layer.border_span);
    try std.testing.expectEqual(@as(i8, 1), layer.border_dir);

    try std.testing.expectEqual(@as(u8, 90), borderAlphaAt(.solid, 90, 0, 0, 1, 1, 500, 500, 0));
    try std.testing.expectEqual(@as(u8, 90), borderAlphaAt(.edge, 90, 1, 0, 1, 1, 0, 0, 0));
    try std.testing.expectEqual(@as(u8, 0), borderAlphaAt(.edge, 90, 1, 0, 1, 2, 0, 0, 0));
    try std.testing.expectEqual(@as(u8, 90), borderAlphaAt(.progress, 90, 500, 0, 1, 1, 400, 0, 0));
    try std.testing.expect(borderAlphaAt(.progress, 90, 500, 0, 1, 1, 800, 0, 0) < 30);
    try std.testing.expectEqual(@as(u8, 90), borderAlphaAt(.chase, 90, 250, 200, 1, 1, 250, 0, 0));
    try std.testing.expect(borderAlphaAt(.chase, 90, 250, 200, 1, 1, 700, 0, 0) < 30);
    try std.testing.expectEqual(@as(u8, 90), borderAlphaAt(.sweep, 90, 500, 200, 1, 1, 0, 500, 0));
    try std.testing.expectEqual(@as(u8, 0), borderAlphaAt(.sweep, 90, 500, 200, 1, 1, 0, 900, 0));

    const cfg: core.Config.MarginConfig = .{ .top = 1, .bottom = 1, .left = 2, .right = 2 };
    const kept = State.computeEffectiveMargin(cfg, 80, 24, 1);
    try std.testing.expectEqual(@as(u16, 1), kept.top);
    try std.testing.expectEqual(@as(u16, 2), kept.left);
    const collapsed = State.computeEffectiveMargin(cfg, 18, 6, 1);
    try std.testing.expect(collapsed.isZero());

    const frame = outerFrameBounds(2, 1, 76, 21, 1, 1);
    try std.testing.expectEqual(@as(i32, 1), frame.x);
    try std.testing.expectEqual(@as(i32, 0), frame.y);
    try std.testing.expectEqual(@as(i32, 78), frame.w);
    try std.testing.expectEqual(@as(i32, 24), frame.h);
}

test "palette frame encoding and ack preserves active layers" {
    var hc: host_colors_mod.HostColors = .{};
    try std.testing.expect((try buildPaletteFrame(std.testing.allocator, &hc)) == null);
    hc.foreground = .{ .r = 0xe8, .g = 0xf2, .b = 0xe6 };
    hc.background = .{ .r = 0x10, .g = 0x16, .b = 0x10 };
    hc.palette[1] = .{ .r = 0x93, .g = 0xe1, .b = 0x89 };
    hc.palette[37] = .{ .r = 0xff, .g = 0x54, .b = 0x54 };
    hc.palette[244] = .{ .r = 0x7a, .g = 0xc8, .b = 0x72 };
    const frame = (try buildPaletteFrame(std.testing.allocator, &hc)).?;
    defer std.testing.allocator.free(frame);
    const payload = frame[4..];
    try std.testing.expectEqual(@as(u32, @intCast(payload.len)), std.mem.readInt(u32, frame[0..4], .big));
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"op\":\"palette\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"fg\":\"#e8f2e6\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"1\":\"#93e189\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"37\":\"#ff5454\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"244\":\"#7ac872\"") != null);

    var eng = OverlayEngine.init(std.testing.allocator);
    defer eng.deinit();
    eng.applyResponse("{\"ok\":true,\"version\":1,\"active\":true,\"next_frame_ms\":16,\"layers\":[{\"name\":\"spark\",\"cells\":[[5,23,\"⠐\",\"#93e189\",80]]}]}", 1000);
    try std.testing.expectEqual(@as(usize, 1), eng.layers.items.len);
    eng.applyResponse("{\"ok\":true,\"version\":1}", 1005);
    try std.testing.expect(eng.active);
    try std.testing.expectEqual(@as(usize, 1), eng.layers.items.len);
}
