const std = @import("std");
const core = @import("core");
const ghostty = @import("ghostty-vt");

/// Renderer-agnostic per-pane VT and semantic/OSC state.
///
/// Designed for both terminal and native GUI frontends: tracks independent
/// `(cols, rows, cell_px_w, cell_px_h)` sizing, VT cell/render state, OSC
/// 7/133/44102/44400 metadata, backlog snapshot restore, and dirty state with
/// zero dependency on `vaxis` or any global screen grid.
pub const PaneRuntime = struct {
    allocator: std.mem.Allocator,
    uuid: [32]u8,
    pane_id: u16 = 0,
    vt: core.VT = .{},

    cols: u16 = 80,
    rows: u16 = 24,
    cell_px_w: u16 = 0,
    cell_px_h: u16 = 0,

    dirty: bool = true,
    alive: bool = true,
    backlog_replaying: bool = false,
    last_output_ms: i64 = 0,

    status_state: core.pane_status.State = .{},
    status_changed: bool = false,
    cwd: ?[]u8 = null,

    snapshot_buf: std.ArrayList(u8) = .empty,
    snapshot_overflowed: bool = false,

    osc_buf: std.ArrayList(u8) = .empty,
    osc_in_progress: bool = false,
    osc_pending_esc: bool = false,
    osc_prev_esc: bool = false,
    osc_discarding: bool = false,

    const MAX_SNAPSHOT_BYTES: usize = 32 * 1024 * 1024;
    const MAX_OSC_BYTES: usize = 4096;

    pub fn initInPlace(
        self: *PaneRuntime,
        allocator: std.mem.Allocator,
        uuid: [32]u8,
        pane_id: u16,
        cols: u16,
        rows: u16,
    ) !void {
        const w = @max(cols, 1);
        const h = @max(rows, 1);
        self.* = .{
            .allocator = allocator,
            .uuid = uuid,
            .pane_id = pane_id,
            .cols = w,
            .rows = h,
        };
        try self.vt.init(allocator, w, h);
        self.vt.enableStreamEffects();
    }

    pub fn deinit(self: *PaneRuntime) void {
        self.vt.deinit();
        self.snapshot_buf.deinit(self.allocator);
        self.osc_buf.deinit(self.allocator);
        if (self.cwd) |c| self.allocator.free(c);
        self.* = undefined;
    }

    /// Resize this pane independently and return the 8-byte pod resize payload
    /// (`cols`, `rows`, `cell_px_w`, `cell_px_h` big-endian).
    pub fn resize(
        self: *PaneRuntime,
        cols: u16,
        rows: u16,
        cell_px_w: u16,
        cell_px_h: u16,
    ) ![8]u8 {
        const w = @max(cols, 1);
        const h = @max(rows, 1);
        if (self.cols != w or self.rows != h) {
            try self.vt.resize(w, h);
            self.cols = w;
            self.rows = h;
            self.dirty = true;
        }
        if (self.cell_px_w != cell_px_w or self.cell_px_h != cell_px_h) {
            self.cell_px_w = cell_px_w;
            self.cell_px_h = cell_px_h;
            self.dirty = true;
        }
        var payload: [8]u8 = undefined;
        std.mem.writeInt(u16, payload[0..2], w, .big);
        std.mem.writeInt(u16, payload[2..4], h, .big);
        std.mem.writeInt(u16, payload[4..6], cell_px_w, .big);
        std.mem.writeInt(u16, payload[6..8], cell_px_h, .big);
        return payload;
    }

    pub fn setPasswordMode(self: *PaneRuntime, enabled: bool) void {
        if (self.vt.terminal.flags.password_input != enabled) {
            self.vt.terminal.flags.password_input = enabled;
            self.dirty = true;
        }
    }

    pub fn isPasswordMode(self: *const PaneRuntime) bool {
        return self.vt.terminal.flags.password_input;
    }

    pub fn beginBacklogReplay(self: *PaneRuntime) void {
        self.backlog_replaying = true;
        self.snapshot_buf.clearRetainingCapacity();
        self.snapshot_overflowed = false;
    }

    pub fn appendSnapshotChunk(self: *PaneRuntime, data: []const u8) void {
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

    pub fn applyPendingSnapshot(self: *PaneRuntime) bool {
        defer {
            self.snapshot_buf.clearAndFree(self.allocator);
            self.snapshot_overflowed = false;
            self.backlog_replaying = false;
        }
        if (self.snapshot_overflowed or self.snapshot_buf.items.len == 0) return false;
        self.vt.restoreSnapshot(self.snapshot_buf.items) catch return false;
        self.vt.enableStreamEffects();
        if (self.vt.width != self.cols or self.vt.height != self.rows) {
            self.vt.resize(self.cols, self.rows) catch {};
        }
        self.dirty = true;
        return true;
    }

    /// Feed raw PTY output bytes into the VT while extracting OSC 7, 44102, and 44400.
    pub fn feedOutput(self: *PaneRuntime, data: []const u8) !void {
        if (data.len == 0) return;
        if (!self.backlog_replaying) {
            self.last_output_ms = core.compat.milliTimestamp();
        }
        self.scanOscAndFeed(data);
        self.dirty = true;
    }

    /// Drain pending terminal query replies generated by Ghostty's VT stream.
    pub fn takePendingReplies(self: *PaneRuntime) []u8 {
        const replies = self.vt.takePtyResponses();
        if (self.backlog_replaying and replies.len > 0) {
            self.vt.allocator.free(replies);
            return &.{};
        }
        return replies;
    }

    /// Return Ghostty's GPU/cell RenderState for direct frontend rendering.
    pub fn updateRenderState(self: *PaneRuntime) !*const ghostty.RenderState {
        return self.vt.getRenderState();
    }

    pub fn markClean(self: *PaneRuntime) void {
        self.dirty = false;
    }

    pub fn meta(self: *PaneRuntime) core.prompt_marks.ScreenMeta {
        return core.prompt_marks.collectMeta(&self.vt);
    }

    pub fn takeStatusChanged(self: *PaneRuntime) bool {
        const changed = self.status_changed;
        self.status_changed = false;
        return changed;
    }

    fn scanOscAndFeed(self: *PaneRuntime, data: []const u8) void {
        var plain_start: usize = 0;
        var i: usize = 0;
        while (i < data.len) : (i += 1) {
            const b = data[i];
            if (self.osc_in_progress) {
                self.appendOscByte(b);
                plain_start = i + 1;
                continue;
            }
            if (self.osc_pending_esc) {
                self.osc_pending_esc = false;
                if (b == ']') {
                    self.osc_in_progress = true;
                    self.osc_prev_esc = false;
                    self.osc_discarding = false;
                    self.osc_buf.clearRetainingCapacity();
                    plain_start = i + 1;
                    continue;
                }
                self.feedVtWithStretch("\x1b");
                plain_start = i;
                continue;
            }
            if (b == 0x1b) {
                self.feedVtWithStretch(data[plain_start..i]);
                self.osc_pending_esc = true;
                plain_start = i + 1;
                continue;
            }
        }
        if (!self.osc_in_progress and !self.osc_pending_esc and plain_start < data.len) {
            self.feedVtWithStretch(data[plain_start..]);
        }
    }

    fn feedVtWithStretch(self: *PaneRuntime, data: []const u8) void {
        if (data.len == 0) return;
        if (self.vt.stretch.in_line) {
            if (std.mem.indexOfAny(u8, data, "\n\x0b\x0c")) |nl| {
                self.vt.feed(data[0..nl]) catch {};
                self.vt.stretchEnd();
                self.vt.feed(data[nl..]) catch {};
                return;
            }
        }
        self.vt.feed(data) catch {};
    }

    fn abortsOsc(b: u8) bool {
        return switch (b) {
            0x18, 0x1a, 0x0a, 0x0d => true,
            else => false,
        };
    }

    fn appendOscByte(self: *PaneRuntime, b: u8) void {
        if (abortsOsc(b)) {
            self.osc_in_progress = false;
            self.osc_prev_esc = false;
            self.osc_discarding = false;
            self.osc_buf.clearRetainingCapacity();
            self.feedVtWithStretch(&[_]u8{b});
            return;
        }
        if (self.osc_prev_esc) {
            self.osc_prev_esc = false;
            if (b == '\\') {
                self.finishOsc(true);
                return;
            }
            if (!self.osc_discarding and self.osc_buf.items.len < MAX_OSC_BYTES) {
                self.osc_buf.append(self.allocator, 0x1b) catch {
                    self.osc_discarding = true;
                };
            }
        }
        if (b == 0x07) {
            self.finishOsc(false);
            return;
        }
        if (b == 0x1b) {
            self.osc_prev_esc = true;
            return;
        }
        if (!self.osc_discarding) {
            if (self.osc_buf.items.len < MAX_OSC_BYTES) {
                self.osc_buf.append(self.allocator, b) catch {
                    self.osc_discarding = true;
                };
            } else {
                self.osc_discarding = true;
            }
        }
    }

    fn finishOsc(self: *PaneRuntime, st_terminated: bool) void {
        self.osc_in_progress = false;
        self.osc_prev_esc = false;
        const discarded = self.osc_discarding;
        self.osc_discarding = false;
        if (discarded) {
            self.osc_buf.clearRetainingCapacity();
            return;
        }
        const payload = self.osc_buf.items;
        defer self.osc_buf.clearRetainingCapacity();

        if (std.mem.startsWith(u8, payload, "44102;")) {
            const rest = payload["44102;".len..];
            switch (self.vt.stretch.apply(rest)) {
                .ignore, .have => {},
                .begin => self.vt.stretchBegin(),
                .end => self.vt.stretchEnd(),
                .fill => |id| self.vt.printStretchFill(id),
            }
            return;
        }

        if (std.mem.startsWith(u8, payload, "44400;")) {
            const rest = payload["44400;".len..];
            switch (self.status_state.applyOsc(rest, false, core.compat.milliTimestamp())) {
                .ignore, .have => {},
                .changed => self.status_changed = true,
            }
            return;
        }

        if (std.mem.startsWith(u8, payload, "7;")) {
            self.captureOsc7Cwd(payload["7;".len..]);
        }

        // Forward standard OSC sequences (including OSC 133, 0, 2, 7, 8) to Ghostty VT.
        self.vt.feed("\x1b]") catch {};
        self.vt.feed(payload) catch {};
        self.vt.feed(if (st_terminated) "\x1b\\" else "\x07") catch {};
    }

    fn captureOsc7Cwd(self: *PaneRuntime, raw: []const u8) void {
        var path = raw;
        if (std.mem.startsWith(u8, path, "file://")) {
            const after = path["file://".len..];
            if (std.mem.indexOfScalar(u8, after, '/')) |slash| {
                path = after[slash..];
            } else {
                return;
            }
        }
        if (path.len == 0) return;
        const duped = self.allocator.dupe(u8, path) catch return;
        if (self.cwd) |old| self.allocator.free(old);
        self.cwd = duped;
    }
};

test "PaneRuntime tracks independent resize, OSC 133/44400/7, and RenderState" {
    const alloc = std.testing.allocator;
    const uuid = "11111111111111111111111111111111".*;
    var pane: PaneRuntime = undefined;
    try pane.initInPlace(alloc, uuid, 7, 40, 10);
    defer pane.deinit();

    const resize_frame = try pane.resize(64, 18, 9, 18);
    try std.testing.expectEqual(@as(u16, 64), std.mem.readInt(u16, resize_frame[0..2], .big));
    try std.testing.expectEqual(@as(u16, 18), std.mem.readInt(u16, resize_frame[2..4], .big));
    try std.testing.expectEqual(@as(u16, 9), std.mem.readInt(u16, resize_frame[4..6], .big));
    try std.testing.expectEqual(@as(u16, 18), std.mem.readInt(u16, resize_frame[6..8], .big));
    try std.testing.expect(pane.dirty);
    pane.markClean();

    try pane.feedOutput("\x1b]7;file://host/tmp/work\x07\x1b]44400;working;compiling\x07\x1b]133;A\x07$ \x1b]133;B\x07ok\r\n\x1b]133;C\x07done\r\n\x1b]133;D;0\x07");
    try std.testing.expect(pane.dirty);
    try std.testing.expect(pane.takeStatusChanged());
    try std.testing.expectEqual(core.pane_status.Status.working, pane.status_state.status);
    try std.testing.expectEqualStrings("/tmp/work", pane.cwd.?);
    try std.testing.expectEqualStrings("/tmp/work", pane.vt.getPwd().?);
    try std.testing.expectEqual(@as(?i32, 0), pane.meta().last_exit_code);

    const rs = try pane.updateRenderState();
    try std.testing.expectEqual(@as(u16, 64), rs.cols);
    try std.testing.expectEqual(@as(u16, 18), rs.rows);
}
