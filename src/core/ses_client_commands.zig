//! SesClient session-mutation commands: the fire-and-ack CTL senders that
//! mutate canonical session structure (tabs, floats, splits). Each drains any
//! queued control responses, writes the request, and awaits its ack — the
//! client-side mirror of `server_session_handlers`.
//!
//! Extracted from `frontend_client.zig` as free functions taking `*SesClient`
//! and re-exported there via `pub const` aliases, so call sites are unchanged
//! (PLAN.md 2.3). They rely only on the client's `ctl_fd` plus its (now `pub`)
//! request/ack helpers: `drainQueuedControlResponses`, `writeControlRequest`,
//! `writeControlTrailRequest`, `readCommandAckForRequest`.

const std = @import("std");
const session_model = @import("session_model.zig");
const wire = @import("wire.zig");
const frontend_client = @import("frontend_client.zig");

const SesClient = frontend_client.SesClient;

pub fn sessionAddTab(
    self: *SesClient,
    tab_uuid: [32]u8,
    pane_uuid: [32]u8,
    tab_index: usize,
    name: []const u8,
) !void {
    const fd = self.ctl_fd orelse return error.NotConnected;
    var msg: wire.SessionAddTab = .{
        .tab_uuid = tab_uuid,
        .pane_uuid = pane_uuid,
        .tab_index = @intCast(tab_index),
        .name_len = @intCast(name.len),
    };
    self.drainQueuedControlResponses(fd);
    const request_id = try self.writeControlTrailRequest(fd, .session_add_tab, std.mem.asBytes(&msg), name);
    try self.readCommandAckForRequest(fd, request_id);
}

pub fn sessionRemoveTab(self: *SesClient, tab_uuid: [32]u8, active_tab: ?usize) !void {
    const fd = self.ctl_fd orelse return error.NotConnected;
    var msg: wire.SessionRemoveTab = .{
        .tab_uuid = tab_uuid,
        .active_tab = @intCast(active_tab orelse 0),
        .has_active_tab = if (active_tab != null) 1 else 0,
    };
    self.drainQueuedControlResponses(fd);
    const request_id = try self.writeControlRequest(fd, .session_remove_tab, std.mem.asBytes(&msg));
    try self.readCommandAckForRequest(fd, request_id);
}

pub fn sessionSyncFloat(
    self: *SesClient,
    pane_uuid: [32]u8,
    active_tab: ?usize,
    parent_tab: ?usize,
    visible: bool,
    tab_visible: u64,
    sticky: bool,
    is_pwd: bool,
    float_key: u8,
    width_pct: u8,
    height_pct: u8,
    pos_x_pct: u8,
    pos_y_pct: u8,
    pad_x: u8,
    pad_y: u8,
    active: bool,
    parent_float: ?[32]u8,
    family_index: u8,
) !void {
    const fd = self.ctl_fd orelse return error.NotConnected;
    var msg: wire.SessionSyncFloat = .{
        .pane_uuid = pane_uuid,
        .active_tab = @intCast(active_tab orelse 0),
        .parent_tab = @intCast(parent_tab orelse 0),
        .tab_visible = tab_visible,
        .has_active_tab = if (active_tab != null) 1 else 0,
        .has_parent_tab = if (parent_tab != null) 1 else 0,
        .visible = @intFromBool(visible),
        .sticky = @intFromBool(sticky),
        .is_pwd = @intFromBool(is_pwd),
        .float_key = float_key,
        .width_pct = width_pct,
        .height_pct = height_pct,
        .pos_x_pct = pos_x_pct,
        .pos_y_pct = pos_y_pct,
        .pad_x = pad_x,
        .pad_y = pad_y,
        .active = @intFromBool(active),
        .parent_float = parent_float orelse @splat(0),
        .has_parent_float = @intFromBool(parent_float != null),
        .family_index = family_index,
    };
    self.drainQueuedControlResponses(fd);
    const request_id = try self.writeControlRequest(fd, .session_sync_float, std.mem.asBytes(&msg));
    try self.readCommandAckForRequest(fd, request_id);
}

pub fn sessionRemoveFloat(self: *SesClient, pane_uuid: [32]u8) !void {
    const fd = self.ctl_fd orelse return error.NotConnected;
    var msg: wire.SessionRemoveFloat = .{ .pane_uuid = pane_uuid };
    self.drainQueuedControlResponses(fd);
    const request_id = try self.writeControlRequest(fd, .session_remove_float, std.mem.asBytes(&msg));
    try self.readCommandAckForRequest(fd, request_id);
}

pub fn sessionSplitPane(
    self: *SesClient,
    tab_uuid: [32]u8,
    source_pane_uuid: [32]u8,
    new_pane_uuid: [32]u8,
    active_tab: usize,
    focused_pane_uuid: ?[32]u8,
    dir: session_model.SessionSplitDir,
) !void {
    const fd = self.ctl_fd orelse return error.NotConnected;
    var msg: wire.SessionSplitPane = .{
        .tab_uuid = tab_uuid,
        .source_pane_uuid = source_pane_uuid,
        .new_pane_uuid = new_pane_uuid,
        .focused_pane_uuid = if (focused_pane_uuid) |uuid| uuid else @splat(0),
        .active_tab = @intCast(active_tab),
        .dir = switch (dir) {
            .horizontal => 0,
            .vertical => 1,
        },
        .has_focused_pane = if (focused_pane_uuid != null) 1 else 0,
    };
    self.drainQueuedControlResponses(fd);
    const request_id = try self.writeControlRequest(fd, .session_split_pane, std.mem.asBytes(&msg));
    try self.readCommandAckForRequest(fd, request_id);
}

pub fn sessionReplaceSplitPane(
    self: *SesClient,
    tab_uuid: [32]u8,
    old_pane_uuid: [32]u8,
    new_pane_uuid: [32]u8,
    active_tab: usize,
    focused_pane_uuid: ?[32]u8,
) !void {
    const fd = self.ctl_fd orelse return error.NotConnected;
    var msg: wire.SessionReplaceSplitPane = .{
        .tab_uuid = tab_uuid,
        .old_pane_uuid = old_pane_uuid,
        .new_pane_uuid = new_pane_uuid,
        .focused_pane_uuid = if (focused_pane_uuid) |uuid| uuid else @splat(0),
        .active_tab = @intCast(active_tab),
        .has_focused_pane = if (focused_pane_uuid != null) 1 else 0,
    };
    self.drainQueuedControlResponses(fd);
    const request_id = try self.writeControlRequest(fd, .session_replace_split_pane, std.mem.asBytes(&msg));
    try self.readCommandAckForRequest(fd, request_id);
}

pub fn sessionSetSplitRatio(
    self: *SesClient,
    tab_uuid: [32]u8,
    active_tab: usize,
    first_anchor_uuid: [32]u8,
    second_anchor_uuid: [32]u8,
    ratio: f32,
) !void {
    const fd = self.ctl_fd orelse return error.NotConnected;
    var msg: wire.SessionSetSplitRatio = .{
        .tab_uuid = tab_uuid,
        .first_anchor_uuid = first_anchor_uuid,
        .second_anchor_uuid = second_anchor_uuid,
        .active_tab = @intCast(active_tab),
        .ratio = ratio,
    };
    self.drainQueuedControlResponses(fd);
    const request_id = try self.writeControlRequest(fd, .session_set_split_ratio, std.mem.asBytes(&msg));
    try self.readCommandAckForRequest(fd, request_id);
}

pub fn sessionRenameTab(self: *SesClient, tab_uuid: [32]u8, name: []const u8) !void {
    const fd = self.ctl_fd orelse return error.NotConnected;
    var msg: wire.SessionRenameTab = .{
        .tab_uuid = tab_uuid,
        .name_len = @intCast(name.len),
    };
    self.drainQueuedControlResponses(fd);
    const request_id = try self.writeControlTrailRequest(fd, .session_rename_tab, std.mem.asBytes(&msg), name);
    try self.readCommandAckForRequest(fd, request_id);
}

pub fn sessionMoveTab(self: *SesClient, tab_uuid: [32]u8, target_idx: usize) !void {
    const fd = self.ctl_fd orelse return error.NotConnected;
    const msg: wire.SessionMoveTab = .{
        .tab_uuid = tab_uuid,
        .target_idx = @intCast(@min(target_idx, std.math.maxInt(u16))),
    };
    self.drainQueuedControlResponses(fd);
    const request_id = try self.writeControlRequest(fd, .session_move_tab, std.mem.asBytes(&msg));
    try self.readCommandAckForRequest(fd, request_id);
}

/// Orphan a pane (manual suspend).
pub fn orphanPane(self: *SesClient, uuid: [32]u8) !void {
    const fd = self.ctl_fd orelse return error.NotConnected;
    self.drainQueuedControlResponses(fd);
    var msg: wire.PaneUuid = .{ .uuid = uuid };
    const request_id = try self.writeControlRequest(fd, .orphan_pane, std.mem.asBytes(&msg));
    try self.readCommandAckForRequest(fd, request_id);
}

/// Set sticky info on a pane.
pub fn setSticky(self: *SesClient, uuid: [32]u8, pwd: []const u8, key: u8) !void {
    const fd = self.ctl_fd orelse return error.NotConnected;
    var msg: wire.SetSticky = .{
        .uuid = uuid,
        .key = key,
        .pwd_len = @intCast(pwd.len),
    };
    self.drainQueuedControlResponses(fd);
    const request_id = try self.writeControlTrailRequest(fd, .set_sticky, std.mem.asBytes(&msg), pwd);
    try self.readCommandAckForRequest(fd, request_id);
}

/// Kill a pane.
pub fn killPane(self: *SesClient, uuid: [32]u8) !void {
    const fd = self.ctl_fd orelse return error.NotConnected;
    self.debugLogUuid(&uuid, "killPane: sending to SES ctl_fd={d} vt_fd={?d}", .{ fd, self.vt_fd });
    self.drainQueuedControlResponses(fd);
    var msg: wire.PaneUuid = .{ .uuid = uuid };
    const request_id = try self.writeControlRequest(fd, .kill_pane, std.mem.asBytes(&msg));
    try self.readCommandAckForRequest(fd, request_id);
    self.debugLogUuid(&uuid, "killPane: acknowledged by SES", .{});
}

/// Update pane name in ses and consume its acknowledgement.
pub fn updatePaneName(self: *SesClient, uuid: [32]u8, name: ?[]const u8) !void {
    const fd = self.ctl_fd orelse return error.NotConnected;
    const name_bytes = name orelse "";
    var msg: wire.UpdatePaneName = .{
        .uuid = uuid,
        .name_len = @intCast(name_bytes.len),
    };
    self.drainQueuedControlResponses(fd);
    const request_id = try self.writeControlTrailRequest(fd, .update_pane_name, std.mem.asBytes(&msg), name_bytes);
    try self.readCommandAckForRequest(fd, request_id);
}

/// Update shell-provided pane metadata and consume its acknowledgement.
pub fn updatePaneShell(self: *SesClient, uuid: [32]u8, cmd: ?[]const u8, cwd: ?[]const u8, status: ?i32, duration_ms: ?u64, jobs: ?u16) !void {
    const fd = self.ctl_fd orelse return error.NotConnected;
    const cmd_bytes = cmd orelse "";
    const cwd_bytes = cwd orelse "";
    var msg: wire.UpdatePaneShell = .{
        .uuid = uuid,
        .status = status orelse 0,
        .has_status = if (status != null) 1 else 0,
        .duration_ms = if (duration_ms) |d| @intCast(d) else 0,
        .has_duration = if (duration_ms != null) 1 else 0,
        .jobs = jobs orelse 0,
        .has_jobs = if (jobs != null) 1 else 0,
        .cmd_len = @intCast(cmd_bytes.len),
        .cwd_len = @intCast(cwd_bytes.len),
    };
    const trails: []const []const u8 = &.{ cmd_bytes, cwd_bytes };
    self.drainQueuedControlResponses(fd);
    const request_id = try self.writeControlMsgRequest(fd, .update_pane_shell, std.mem.asBytes(&msg), trails);
    try self.readCommandAckForRequest(fd, request_id);
}
