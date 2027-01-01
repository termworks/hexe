const std = @import("std");
const posix = std.posix;
const core = @import("core");
const ghostty = @import("ghostty-vt");
const pod_protocol = core.pod_protocol;
const wire = core.wire;

const pane_output = @import("pane_output.zig");
const pane_osc = @import("pane_osc.zig");
const host_colors = @import("host_colors.zig");
const vt_write_queue = @import("vt_write_queue.zig");
const widgets = pop.widgets;

const pop = @import("pop");
const NotificationManager = pop.notification.NotificationManager;

const Backend = union(enum) {
    /// Pod-backed pane — VT routed through SES.
    pod: struct {
        pane_id: u16,
        vt_fd: posix.fd_t, // shared MUX VT channel fd
        dead: bool = false,
    },
};

const CsiQueryState = enum {
    idle,
    esc,
    csi,
};

/// A Pane is a ghostty VT that receives bytes via the SES VT channel
/// (pod-backed, persistent scrollback).
/// The State's shared mux-VT write queue, registered once at State init.
/// All pane->pod frames MUST go through it: the queue can hold a PARTIAL
/// frame after a backpressured flush, and a direct writeMuxVt would inject
/// its bytes ahead of the queued remainder — desyncing the multiplexed
/// stream for every pane on the fd. Direct writes also block the UI loop
/// for up to the 10s wire default when SES stops draining.
var shared_vt_queue: ?*vt_write_queue.Queue = null;
var shared_vt_queue_alloc: std.mem.Allocator = undefined;
const max_pending_mux_vt_bytes: usize = 8 * 1024 * 1024;

pub fn setSharedVtWriteQueue(queue: *vt_write_queue.Queue, allocator: std.mem.Allocator) void {
    shared_vt_queue = queue;
    shared_vt_queue_alloc = allocator;
}

fn queuePodFrame(pane_id: u16, vt_fd: std.posix.fd_t, frame_type: u8, payload: []const u8) !void {
    if (shared_vt_queue) |queue| {
        const queued = queue.enqueueFrame(shared_vt_queue_alloc, pane_id, frame_type, payload, max_pending_mux_vt_bytes) catch {
            return error.WriteFailed;
        };
        if (!queued) return error.WriteFailed;
        return;
    }
    // No queue registered (tests / probe contexts): one-shot through a temporary
    // queue so the (epoch, seq) INPUT-frame prefix framing is byte-identical to
    // the normal path — a v4 pod strips that prefix, so a raw writeMuxVt here
    // would corrupt input. Zero epoch/seq is fine: this path never reconnects.
    var tmp: vt_write_queue.Queue = .{};
    defer tmp.deinit(std.heap.page_allocator);
    const queued = tmp.enqueueFrame(std.heap.page_allocator, pane_id, frame_type, payload, max_pending_mux_vt_bytes) catch {
        return error.WriteFailed;
    };
    if (!queued) return error.WriteFailed;
    tmp.flushToFd(vt_fd) catch return error.WriteFailed;
}

pub const PaneEvent = struct {
    topic: []u8,
    payload: []u8,
    cursor_x: u16,
    cursor_y: u16,
    alt_screen: bool,

    pub fn deinit(self: *PaneEvent, allocator: std.mem.Allocator) void {
        allocator.free(self.topic);
        allocator.free(self.payload);
    }
};

pub const Pane = struct {
    allocator: std.mem.Allocator = undefined,
    id: u16 = 0,
    vt: core.VT = .{},
    vt_gen: u64 = 1,
    pane_layers: core.pane_layers.PaneLayerStore = .{},
    selection_gesture: ghostty.SelectionGesture = .init,
    backend: Backend = undefined,
    /// True while an adopted/reattached pod's backlog replay is in flight
    /// (cleared by the backlog_end frame or a bounded timeout). Freshly
    /// created pods start false so a raced/dropped backlog_end can never
    /// leave a new pane permanently suppressed from rendering.
    backlog_replaying: bool = false,
    backlog_replay_started_ms: i64 = 0,
    snapshot_buf: std.ArrayList(u8) = .empty,
    snapshot_overflowed: bool = false,

    // UUID for tracking (32 hex chars)
    uuid: [32]u8 = undefined,

    // Position and size in the terminal
    x: u16,
    y: u16,
    width: u16,
    height: u16,

    // Is this pane focused?
    focused: bool = false,
    focus_reported: ?bool = null,
    focus_sync_needed: bool = false,
    // Tracks whether we saw a clear-screen sequence in the last output.
    did_clear: bool = false,
    did_full_clear: bool = false,
    clear_cursor_x: u16 = 0,
    clear_cursor_y: u16 = 0,
    // Keep last bytes so we can detect escape sequences across boundaries.
    esc_tail: [3]u8 = .{ 0, 0, 0 },
    esc_tail_len: u8 = 0,

    // OSC passthrough (clipboard, colors, etc.)
    osc_buf: std.ArrayList(u8) = .empty,
    osc_in_progress: bool = false,
    osc_pending_esc: bool = false,
    osc_prev_esc: bool = false,
    osc_discarding: bool = false,
    osc_expected_responses: u16 = 0,
    osc_consumer: pane_osc.Consumer = .{},
    osc_notifications: std.ArrayList(pane_osc.Notification) = .empty,
    osc_events: std.ArrayList(PaneEvent) = .empty,
    knot_sessions: core.knot_session.KnotSessionStack = .{},
    osc_progress: pane_osc.Progress = .{},
    osc_progress_changed: bool = false,
    /// Per-pane agent/lifecycle status (`idle`, `working`, `blocked`, `done`)
    /// updated via OSC 44400, `hexe api status`, or background notifications.
    status_state: core.pane_status.State = .{},
    status_changed: bool = false,
    /// Monotonic-ish wall timestamp (ms) of the last non-replay VT output chunk.
    last_output_ms: i64 = 0,
    /// A whole palette plus the two dynamic colours, because programs ask for all of them in one
    /// burst and the overflow used to be relayed to the host instead of answered from cache.
    host_color_queries: [260]host_colors.QueryKey = undefined,
    host_color_query_len: u16 = 0,
    host_color_invalidation: host_colors.Invalidation = .{},
    host_color_refresh_requested: bool = false,
    /// Last observed alt-screen state, for the palette stack save/restore.
    /// Palette colours changed and SES has not been told yet.
    palette_dirty: bool = false,
    /// SES has been asked for this pane's parked palette. One attempt per
    /// pane: a miss must not turn into a per-tick request storm.
    palette_restored: bool = false,

    // Pane-local CSI query capture (DA1/DA2 host forwarding + prompt anchor ?1440n)
    csi_query_state: CsiQueryState = .idle,
    csi_query_buf: [32]u8 = undefined,
    csi_query_len: u8 = 0,
    csi_expected_responses: u16 = 0,

    // Pane-local notifications (PANE realm - renders at bottom of pane)
    notifications: NotificationManager = undefined,
    notifications_initialized: bool = false,
    // Pane-local popups (blocking at PANE level)
    popups: pop.PopupManager = undefined,
    popups_initialized: bool = false,

    // Pokemon widget
    pokemon_state: widgets.PokemonState = undefined,
    pokemon_initialized: bool = false,

    pub fn takeOscExpectedResponses(self: *Pane) u16 {
        const v = self.osc_expected_responses;
        self.osc_expected_responses = 0;
        return v;
    }

    pub fn takeOscNotification(self: *Pane) ?pane_osc.Notification {
        if (self.osc_notifications.items.len == 0) return null;
        return self.osc_notifications.orderedRemove(0);
    }

    pub fn takeOscEvent(self: *Pane) ?PaneEvent {
        if (self.osc_events.items.len == 0) return null;
        return self.osc_events.orderedRemove(0);
    }

    pub fn takeOscProgressChanged(self: *Pane) bool {
        const changed = self.osc_progress_changed;
        self.osc_progress_changed = false;
        return changed;
    }

    pub fn takeStatusChanged(self: *Pane) bool {
        const changed = self.status_changed;
        self.status_changed = false;
        return changed;
    }

    pub fn queueHostColorQuery(self: *Pane, key: host_colors.QueryKey) bool {
        if (self.host_color_query_len >= self.host_color_queries.len) return false;
        self.host_color_queries[self.host_color_query_len] = key;
        self.host_color_query_len += 1;
        return true;
    }

    pub fn hasHostColorQuery(self: *const Pane) bool {
        return self.host_color_query_len > 0;
    }

    pub fn takeHostColorQuery(self: *Pane) ?host_colors.QueryKey {
        if (self.host_color_query_len == 0) return null;
        const key = self.host_color_queries[0];
        const len: usize = self.host_color_query_len;
        if (len > 1) std.mem.copyForwards(host_colors.QueryKey, self.host_color_queries[0 .. len - 1], self.host_color_queries[1..len]);
        self.host_color_query_len -= 1;
        return key;
    }

    pub fn takeHostColorInvalidation(self: *Pane) host_colors.Invalidation {
        const invalidation = self.host_color_invalidation;
        self.host_color_invalidation = .{};
        return invalidation;
    }

    pub fn takeHostColorRefresh(self: *Pane) bool {
        const requested = self.host_color_refresh_requested;
        self.host_color_refresh_requested = false;
        return requested;
    }

    pub fn takeCsiExpectedResponses(self: *Pane) u16 {
        const v = self.csi_expected_responses;
        self.csi_expected_responses = 0;
        return v;
    }

    const MAX_SNAPSHOT_BYTES: usize = 32 * 1024 * 1024;

    pub fn beginBacklogReplay(self: *Pane) void {
        self.backlog_replaying = true;
        self.backlog_replay_started_ms = core.compat.milliTimestamp();
        self.snapshot_buf.clearRetainingCapacity();
        self.snapshot_overflowed = false;
    }

    pub fn appendSnapshotChunk(self: *Pane, data: []const u8) void {
        if (data.len == 0) {
            self.snapshot_buf.clearRetainingCapacity();
            self.snapshot_overflowed = false;
            return;
        }
        if (self.snapshot_overflowed) return;
        if (self.snapshot_buf.items.len + data.len > MAX_SNAPSHOT_BYTES) {
            self.snapshot_buf.clearAndFree(self.allocator);
            self.snapshot_overflowed = true;
            return;
        }
        self.snapshot_buf.appendSlice(self.allocator, data) catch {
            self.snapshot_buf.clearAndFree(self.allocator);
            self.snapshot_overflowed = true;
        };
    }

    fn vtScrollbackRows(self: *const Pane) i64 {
        const screen = self.vt.terminal.screens.active;
        const total: i64 = @intCast(screen.pages.total_rows);
        const active: i64 = @intCast(screen.pages.rows);
        return @max(@as(i64, 0), total - active);
    }

    pub fn applyPendingSnapshot(self: *Pane) bool {
        defer {
            self.snapshot_buf.clearAndFree(self.allocator);
            self.snapshot_overflowed = false;
        }
        if (self.snapshot_overflowed or self.snapshot_buf.items.len == 0) return false;
        self.selection_gesture.deinit(&self.vt.terminal);
        self.selection_gesture = .init;
        self.vt.restoreSnapshot(self.snapshot_buf.items) catch |err| {
            core.logging.logError("terminal", "failed to restore pod VT snapshot", err);
            return false;
        };
        if (self.width > 0 and self.height > 0 and (self.vt.width != self.width or self.vt.height != self.height)) {
            const pre_srow = self.vtScrollbackRows() + @as(i64, @intCast(self.vt.getCursor().y));
            self.vt.resize(self.width, self.height) catch {};
            const post_srow = self.vtScrollbackRows() + @as(i64, @intCast(self.vt.getCursor().y));
            self.pane_layers.shiftAnchorSrows(post_srow - pre_srow);
            const dropped = self.vt.takePtyResponses();
            if (dropped.len > 0) self.vt.allocator.free(dropped);
            self.syncBackendSize();
        }
        self.vt.terminal.flags.focused = self.focused;
        self.vt.applyCellPixels();
        self.vt.invalidateRenderState();
        self.vt_gen +%= 1;
        return true;
    }

    /// Initialize a pane backed by a per-pane pod process.
    /// VT data is routed through the SES VT channel.
    pub fn initWithPod(self: *Pane, allocator: std.mem.Allocator, id: u16, x: u16, y: u16, width: u16, height: u16, pane_id: u16, vt_fd: posix.fd_t, uuid: [32]u8) !void {
        try self.initWithPodImpl(allocator, id, x, y, width, height, pane_id, vt_fd, uuid, true);
    }

    pub fn initWithPodDeferredResize(self: *Pane, allocator: std.mem.Allocator, id: u16, x: u16, y: u16, width: u16, height: u16, pane_id: u16, vt_fd: posix.fd_t, uuid: [32]u8) !void {
        try self.initWithPodImpl(allocator, id, x, y, width, height, pane_id, vt_fd, uuid, false);
    }

    fn initWithPodImpl(self: *Pane, allocator: std.mem.Allocator, id: u16, x: u16, y: u16, width: u16, height: u16, pane_id: u16, vt_fd: posix.fd_t, uuid: [32]u8, send_initial_resize: bool) !void {
        self.* = .{ .allocator = allocator, .id = id, .x = x, .y = y, .width = width, .height = height, .uuid = uuid };

        self.backend = .{ .pod = .{ .pane_id = pane_id, .vt_fd = vt_fd } };
        self.backlog_replaying = false;
        self.backlog_replay_started_ms = 0;

        const vt_w = @max(@as(u16, 1), width);
        const vt_h = @max(@as(u16, 1), height);
        try self.vt.init(allocator, vt_w, vt_h);
        errdefer self.vt.deinit();
        self.vt.enableStreamEffects();

        self.notifications = NotificationManager.init(allocator);
        self.notifications_initialized = true;
        self.popups = pop.PopupManager.init(allocator);
        self.popups_initialized = true;
        self.pokemon_state = widgets.PokemonState.init(allocator);
        self.pokemon_initialized = true;

        if (send_initial_resize) {
            self.sendResizeToPod(vt_w, vt_h);
            self.vt_gen +%= 1;
        }
    }

    /// Rebind this pane object to a different pane.
    ///
    /// Reattach recycles Pane structs rather than reallocating them, so the
    /// namespace table would otherwise carry the previous occupant's colours
    /// into a pane that never asked for them — and `palette_restored` would
    /// still read "already asked", so the new pane would never fetch its own.
    pub fn adoptIdentity(self: *Pane, new_uuid: [32]u8) void {
        // Same pane, recycled object: keep everything. Reattach reuses Pane
        // structs for the panes it is restoring, so this runs on the common
        // path with an UNCHANGED uuid — resetting there threw away the live
        // palette on every reconnect, and after a daemon restart there was no
        // parked copy left to restore it from either.
        if (std.mem.eql(u8, &self.uuid, &new_uuid)) return;

        self.uuid = new_uuid;
        self.vt.ns_table.deinit();
        self.vt.ns_table = core.palette.NamespaceTable.init(self.allocator);
        self.palette_restored = false;
        self.palette_dirty = false;
    }

    pub fn deinit(self: *Pane) void {
        self.pane_layers.deinit();
        self.snapshot_buf.deinit(self.allocator);
        self.selection_gesture.deinit(&self.vt.terminal);
        self.selection_gesture = .init;
        self.vt.deinit();
        self.osc_buf.deinit(self.allocator);
        self.osc_notifications.deinit(self.allocator);
        for (self.osc_events.items) |*ev| ev.deinit(self.allocator);
        self.osc_events.deinit(self.allocator);
        self.knot_sessions.deinit(self.allocator);
        if (self.notifications_initialized) {
            self.notifications.deinit();
        }
        if (self.popups_initialized) {
            self.popups.deinit();
        }
        if (self.pokemon_initialized) {
            self.pokemon_state.deinit();
        }
    }

    /// Replace backend with a pod (used during reattach to adopt panes).
    pub fn replaceWithPod(self: *Pane, pane_id: u16, vt_fd: posix.fd_t, uuid: [32]u8) !void {
        self.selection_gesture.deinit(&self.vt.terminal);
        self.selection_gesture = .init;
        try self.vt.reinit(self.width, self.height);
        self.vt.enableStreamEffects();

        self.beginBacklogReplay();
        self.uuid = uuid;
        self.backend = .{ .pod = .{ .pane_id = pane_id, .vt_fd = vt_fd } };

        self.did_clear = false;
        self.did_full_clear = false;
        self.pane_layers.resetAll();
        self.focus_reported = null;
        self.focus_sync_needed = false;
        self.esc_tail = .{ 0, 0, 0 };
        self.esc_tail_len = 0;
        self.osc_in_progress = false;
        self.osc_pending_esc = false;
        self.osc_prev_esc = false;
        self.osc_discarding = false;
        self.osc_buf.clearRetainingCapacity();
        // The VT was just rebuilt, taking the namespace table with it. Without
        // clearing these the pane believes it already has its colours and syncs
        // the empty table back over the copy SES parked for it.
        self.palette_restored = false;
        self.palette_dirty = false;
        // Edge detector for the alt-screen save/restore. Left stale it never
        // sees the next transition, so a full-screen app's namespace is neither
        // parked on entry nor restored on exit.
        self.osc_consumer.reset();
        self.osc_notifications.clearRetainingCapacity();
        self.knot_sessions.clear(self.allocator);
        self.osc_progress = .{};
        self.osc_progress_changed = false;
        self.host_color_query_len = 0;
        self.host_color_invalidation = .{};
        self.host_color_refresh_requested = false;
        self.csi_query_state = .idle;
        self.csi_query_len = 0;

        self.sendResizeToPod(@max(@as(u16, 1), self.width), @max(@as(u16, 1), self.height));
        self.vt_gen +%= 1;
    }

    /// Feed output data received from the SES VT channel.
    /// Called by the event loop when a MuxVtHeader frame arrives for this pane.
    pub fn feedPodOutput(self: *Pane, data: []const u8) void {
        self.did_clear = false;
        self.did_full_clear = false;
        self.focus_reported = null;
        self.focus_sync_needed = false;
        pane_output.feedOutput(self, data);
        if (data.len > 0) self.vt_gen +%= 1;
    }

    /// Write input to backend.
    pub fn write(self: *Pane, data: []const u8) !void {
        const pod = self.backend.pod;
        const frame_type = @intFromEnum(pod_protocol.FrameType.input);
        try queuePodFrame(pod.pane_id, pod.vt_fd, frame_type, data);
    }

    pub fn resize(self: *Pane, x: u16, y: u16, width: u16, height: u16) !void {
        self.x = x;
        self.y = y;
        if (width != self.width or height != self.height) {
            const vt_w = @max(@as(u16, 1), width);
            const vt_h = @max(@as(u16, 1), height);
            try self.vt.resize(vt_w, vt_h);
            self.width = width;
            self.height = height;
            const replies = self.vt.takePtyResponses();
            if (replies.len > 0) {
                defer self.vt.allocator.free(replies);
                if (!self.backlog_replaying) self.write(replies) catch {};
            }
            self.sendResizeToPod(vt_w, vt_h);
            self.vt_gen +%= 1;
        }
    }

    pub fn syncBackendSize(self: *Pane) void {
        self.sendResizeToPod(self.width, self.height);
    }

    pub fn takeFocusSyncNeeded(self: *Pane) bool {
        if (!self.focus_sync_needed) return false;
        self.focus_sync_needed = false;
        return true;
    }

    pub fn takeFullClear(self: *Pane) ?struct { x: u16, y: u16 } {
        if (!self.did_full_clear) return null;
        self.did_full_clear = false;
        return .{ .x = self.clear_cursor_x, .y = self.clear_cursor_y };
    }

    pub fn isAlive(self: *Pane) bool {
        return !self.backend.pod.dead;
    }

    /// Get a stable snapshot of the viewport for rendering.
    pub fn getRenderState(self: *Pane) !*const ghostty.RenderState {
        return self.vt.getRenderState();
    }

    /// Return the canonical DisplayView for this pane (folding + visual scroll aware).
    pub fn getDisplayView(self: *Pane, now_ms: i64, block_gap: u8) !*const core.display_map.DisplayView {
        const rs = try self.vt.getRenderState();
        const rows = rs.row_data.slice();
        const available = @min(@as(usize, self.height), rows.len);
        return self.vt.getDisplayView(rows.items(.pin), available, now_ms, block_gap);
    }

    fn syncGhosttyScrollIntoVisual(self: *Pane) void {
        if (self.vt.inAltScreen()) return;
        const screen = self.vt.terminal.screens.active;
        if (screen.viewportIsBottom()) return;
        // Count buffer rows below Ghostty's current viewport bottom before resetting viewport.
        const rs = self.vt.getRenderState() catch {
            self.vt.terminal.scrollViewport(.bottom);
            return;
        };
        const rows = rs.row_data.slice();
        if (rows.len > 0) {
            var below: usize = 0;
            var it = rows.items(.pin)[rows.len - 1].rowIterator(.right_down, null);
            _ = it.next();
            while (it.next()) |_| below += 1;
            self.vt.visual_scroll_offset = below;
        }
        self.vt.terminal.scrollViewport(.bottom);
    }

    pub fn toggleBlockFold(self: *Pane, seq: u32) bool {
        if (self.vt.inAltScreen()) return false;
        const rec = self.vt.blocks.findBySeq(seq) orelse return false;
        if (!rec.canFold()) return false;
        self.syncGhosttyScrollIntoVisual();
        if (!self.vt.blocks.toggleFold(seq)) return false;
        if (!self.vt.blocks.hasAnyFolded()) {
            self.vt.visual_scroll_offset = 0;
        } else if (self.vt.visual_scroll_offset > 0) {
            self.vt.invalidateDisplayView();
            if (self.getDisplayView(core.compat.milliTimestamp(), self.vt.blocks.gap)) |dv| {
                if (self.vt.visual_scroll_offset > dv.max_scroll_offset) {
                    self.vt.visual_scroll_offset = dv.max_scroll_offset;
                }
            } else |_| {}
        }
        self.vt.invalidateDisplayView();
        self.vt.invalidateRenderState();
        self.vt_gen +%= 1;
        return true;
    }

    pub fn foldAllBlocks(self: *Pane) bool {
        if (self.vt.inAltScreen()) return false;
        if (!self.vt.blocks.foldAll()) return false;
        self.syncGhosttyScrollIntoVisual();
        if (self.vt.visual_scroll_offset > 0) {
            self.vt.invalidateDisplayView();
            if (self.getDisplayView(core.compat.milliTimestamp(), self.vt.blocks.gap)) |dv| {
                if (self.vt.visual_scroll_offset > dv.max_scroll_offset) {
                    self.vt.visual_scroll_offset = dv.max_scroll_offset;
                }
            } else |_| {}
        }
        self.vt.invalidateDisplayView();
        self.vt.invalidateRenderState();
        self.vt_gen +%= 1;
        return true;
    }

    pub fn unfoldAllBlocks(self: *Pane) bool {
        if (self.vt.inAltScreen()) return false;
        if (!self.vt.blocks.unfoldAll()) return false;
        self.vt.visual_scroll_offset = 0;
        self.vt.invalidateDisplayView();
        self.vt.invalidateRenderState();
        self.vt_gen +%= 1;
        return true;
    }

    /// Get cursor position relative to screen
    pub fn getCursorPos(self: *Pane) struct { x: u16, y: u16 } {
        if (!self.vt.inAltScreen() and (self.vt.blocks.hasAnyFolded() or self.vt.visual_scroll_offset > 0)) {
            if (self.getDisplayView(core.compat.milliTimestamp(), self.vt.blocks.gap)) |dv| {
                if (dv.cursor_display_y) |dy| {
                    return .{ .x = self.x + dv.cursor_x, .y = self.y + dy };
                }
            } else |_| {}
        }
        const cursor = self.vt.getCursor();
        return .{ .x = self.x + cursor.x, .y = self.y + cursor.y };
    }

    /// Get cursor style (DECSCUSR value)
    pub fn getCursorStyle(self: *Pane) u8 {
        return self.vt.getCursorStyle();
    }

    pub fn isCursorVisible(self: *Pane) bool {
        if (!self.vt.isCursorVisible()) return false;
        if (!self.vt.inAltScreen() and (self.vt.blocks.hasAnyFolded() or self.vt.visual_scroll_offset > 0)) {
            if (self.getDisplayView(core.compat.milliTimestamp(), self.vt.blocks.gap)) |dv| {
                if (dv.cursor_display_y == null) return false;
            } else |_| {}
        }
        return true;
    }

    /// Get current working directory (from OSC 7)
    pub fn getPwd(self: *Pane) ?[]const u8 {
        return self.vt.getPwd();
    }

    pub fn getFgPid(self: *Pane) ?posix.pid_t {
        _ = self;
        return null;
    }

    pub fn getFgProcess(self: *Pane) ?[]const u8 {
        _ = self;
        return null;
    }

    /// Get the pane_id for pod-backed panes (used for VT routing).
    pub fn getPaneId(self: *const Pane) ?u16 {
        return self.backend.pod.pane_id;
    }

    /// Scroll up by given number of lines
    pub fn scrollUp(self: *Pane, lines: u32) void {
        if (!self.vt.inAltScreen() and (self.vt.blocks.hasAnyFolded() or self.vt.visual_scroll_offset > 0)) {
            self.syncGhosttyScrollIntoVisual();
            self.vt.visual_scroll_offset +|= @as(usize, lines);
            self.vt.invalidateDisplayView();
            if (self.getDisplayView(core.compat.milliTimestamp(), self.vt.blocks.gap)) |dv| {
                if (self.vt.visual_scroll_offset > dv.max_scroll_offset) {
                    self.vt.visual_scroll_offset = dv.max_scroll_offset;
                    self.vt.invalidateDisplayView();
                }
            } else |_| {}
            self.vt.invalidateRenderState();
            self.vt_gen +%= 1;
            return;
        }
        self.vt.terminal.scrollViewport(.{ .delta = -@as(isize, @intCast(lines)) });
        self.vt.invalidateDisplayView();
        self.vt.invalidateRenderState();
        self.vt_gen +%= 1;
    }

    /// Scroll down by given number of lines
    pub fn scrollDown(self: *Pane, lines: u32) void {
        if (!self.vt.inAltScreen() and (self.vt.blocks.hasAnyFolded() or self.vt.visual_scroll_offset > 0)) {
            self.vt.visual_scroll_offset -|= @as(usize, lines);
            self.vt.invalidateDisplayView();
            self.vt.invalidateRenderState();
            self.vt_gen +%= 1;
            return;
        }
        self.vt.terminal.scrollViewport(.{ .delta = @as(isize, @intCast(lines)) });
        self.vt.invalidateDisplayView();
        self.vt.invalidateRenderState();
        self.vt_gen +%= 1;
    }

    /// Scroll to top of history
    pub fn scrollToTop(self: *Pane) void {
        if (!self.vt.inAltScreen() and self.vt.blocks.hasAnyFolded()) {
            self.syncGhosttyScrollIntoVisual();
            self.vt.visual_scroll_offset = 100_000;
            self.vt.invalidateDisplayView();
            if (self.getDisplayView(core.compat.milliTimestamp(), self.vt.blocks.gap)) |dv| {
                self.vt.visual_scroll_offset = dv.max_scroll_offset;
                self.vt.invalidateDisplayView();
            } else |_| {}
            self.vt.invalidateRenderState();
            self.vt_gen +%= 1;
            return;
        }
        self.vt.terminal.scrollViewport(.top);
        self.vt.invalidateDisplayView();
        self.vt.invalidateRenderState();
        self.vt_gen +%= 1;
    }

    /// Scroll to bottom (current output)
    pub fn scrollToBottom(self: *Pane) void {
        self.vt.visual_scroll_offset = 0;
        self.vt.terminal.scrollViewport(.bottom);
        self.vt.invalidateDisplayView();
        self.vt.invalidateRenderState();
        self.vt_gen +%= 1;
    }

    /// Check if we're scrolled (not at bottom)
    pub fn isScrolled(self: *Pane) bool {
        if (self.vt.visual_scroll_offset > 0) return true;
        return !self.vt.terminal.screens.active.viewportIsBottom();
    }

    /// Update notifications (call each frame)
    pub fn updateNotifications(self: *Pane) bool {
        if (self.notifications_initialized) {
            return self.notifications.update();
        }
        return false;
    }

    /// Update popups (call each frame) - checks for timeout
    pub fn updatePopups(self: *Pane) bool {
        if (self.popups_initialized) {
            return self.popups.update();
        }
        return false;
    }

    /// Check if pane has active notification
    pub fn hasActiveNotification(self: *Pane) bool {
        if (self.notifications_initialized) {
            return self.notifications.hasActive();
        }
        return false;
    }

    /// Configure notifications from pop.NotificationStyle config
    pub fn configureNotificationsFromPop(self: *Pane, cfg: anytype) void {
        if (self.notifications_initialized) {
            self.notifications.default_style = pop.notification.Style.fromConfig(cfg);
            self.notifications.default_duration_ms = @intCast(cfg.duration_ms);
        }
    }
    fn sendResizeToPod(self: *Pane, cols: u16, rows: u16) void {
        const pod = self.backend.pod;
        // The host's cell size travels with the size in cells, so the pane's
        // pty can report a pixel geometry. A program that draws images divides
        // one by the other to learn how tall a picture will be; without it the
        // pane reported zero and every such program fell back to a guess.
        //
        // Only a size the host actually reported is passed on. hexe's internal
        // fallback keeps placement arithmetic working, but sending it here
        // would tell the program a cell is 8x16 when nobody knows, and a wrong
        // geometry is worse than an absent one: the program cannot tell.
        const cell = core.vt.cell_px;
        var payload: [8]u8 = undefined;
        std.mem.writeInt(u16, payload[0..2], cols, .big);
        std.mem.writeInt(u16, payload[2..4], rows, .big);
        std.mem.writeInt(u16, payload[4..6], if (cell.known) cell.w else 0, .big);
        std.mem.writeInt(u16, payload[6..8], if (cell.known) cell.h else 0, .big);
        const frame_type = @intFromEnum(pod_protocol.FrameType.resize);
        queuePodFrame(pod.pane_id, pod.vt_fd, frame_type, &payload) catch |err| {
            core.logging.logError("terminal", "pane resize mux write failed", err);
        };
    }
};
