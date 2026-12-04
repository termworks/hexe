//! POD→SES channel-④ event handlers (cwd_changed, fg_changed, shell_event),
//! extracted from server.zig (PLAN.md 2.3 god-object split). Pure move: these
//! are Server methods relocated to a sibling file; they take `*Server` and call
//! back into its (pub) helpers. server.zig dispatches to them by name.
const std = @import("std");
const posix = std.posix;
const core = @import("core");
const wire = core.wire;
const ses = @import("main.zig");
const server = @import("server.zig");
const Server = server.Server;

/// Forward a pod event to the mux that owns the pane.
///
/// `cwd_changed` and `fg_changed` used to stop here: SES recorded them and
/// returned, so a frontend only learned a pane's cwd or foreground process by
/// asking (`pane_info`), which it does every tick for the FOCUSED pane and once
/// at attach for the rest. Background panes therefore reported whatever was
/// true when they were attached, forever.
fn forwardToOwningMux(
    self: *Server,
    uuid: [32]u8,
    msg_type: wire.MsgType,
    fixed: []const u8,
    trail: []const u8,
) void {
    const pane = self.ses_state.store.panes.get(uuid) orelse return;
    const client_id = pane.attached_to orelse return;
    const client = self.ses_state.getClient(client_id) orelse return;
    const mux_fd = client.mux_ctl_fd orelse return;

    const trails: []const []const u8 = &.{trail};
    wire.writeControlMsgTimeout(mux_fd, msg_type, fixed, trails, server.HANDLER_IO_TIMEOUT_MS) catch |err| {
        core.logging.warnWithSource("ses", "{s} forward failed: fd={d} err={s}", .{ @tagName(msg_type), mux_fd, @errorName(err) }, @src());
        self.queueCtlClose(mux_fd, null);
    };
}

pub fn handleBinaryCwdChanged(self: *Server, fd: posix.fd_t, payload_len: u32, buf: []u8) void {
    if (payload_len < @sizeOf(wire.CwdChanged)) {
        self.skipPayloadRest();
        core.logging.warnWithSource("ses", "cwd_changed payload too small: fd={d} len={d}", .{ fd, payload_len }, @src());
        return;
    }
    const cc = self.readPayloadStruct(wire.CwdChanged) catch |err| {
        self.ctlStreamDesynced(fd, "mid-message read failed");
        core.logging.warnWithSource("ses", "cwd_changed read failed: fd={d} err={s}", .{ fd, @errorName(err) }, @src());
        return;
    };
    if (cc.cwd_len > wire.MAX_PAYLOAD_LEN or cc.cwd_len > buf.len) {
        self.skipPayloadRest();
        self.sendBinaryError(fd, "cwd_changed: path too large");
        return;
    }
    if (cc.cwd_len > 0) {
        self.readPayloadInto(buf[0..cc.cwd_len]) catch |err| {
            self.ctlStreamDesynced(fd, "mid-message read failed");
            core.logging.warnWithSource("ses", "cwd_changed path read failed: fd={d} err={s}", .{ fd, @errorName(err) }, @src());
            return;
        };
    }

    if (self.ses_state.store.panes.getPtr(cc.uuid)) |pane| {
        ses.debugLog("cwd_changed: uuid={s} cwd={s}", .{ cc.uuid[0..8], if (cc.cwd_len > 0) buf[0..cc.cwd_len] else "(empty)" });
        const new_cwd = if (cc.cwd_len > 0)
            self.allocator.dupe(u8, buf[0..cc.cwd_len]) catch |err| {
                core.logging.logError("ses", "failed to store cwd_changed path", err);
                return;
            }
        else
            null;
        if (pane.cwd) |old| self.allocator.free(old);
        pane.cwd = new_cwd;
    }

    forwardToOwningMux(self, cc.uuid, .cwd_changed, std.mem.asBytes(&cc), buf[0..cc.cwd_len]);
}

pub fn handleBinaryFgChanged(self: *Server, fd: posix.fd_t, payload_len: u32, buf: []u8) void {
    if (payload_len < @sizeOf(wire.FgChanged)) {
        self.skipPayloadRest();
        core.logging.warnWithSource("ses", "fg_changed payload too small: fd={d} len={d}", .{ fd, payload_len }, @src());
        return;
    }
    const fc = self.readPayloadStruct(wire.FgChanged) catch |err| {
        self.ctlStreamDesynced(fd, "mid-message read failed");
        core.logging.warnWithSource("ses", "fg_changed read failed: fd={d} err={s}", .{ fd, @errorName(err) }, @src());
        return;
    };
    if (fc.name_len > wire.MAX_PAYLOAD_LEN or fc.name_len > buf.len) {
        self.skipPayloadRest();
        self.sendBinaryError(fd, "fg_changed: name too large");
        return;
    }
    if (fc.name_len > 0) {
        self.readPayloadInto(buf[0..fc.name_len]) catch |err| {
            self.ctlStreamDesynced(fd, "mid-message read failed");
            core.logging.warnWithSource("ses", "fg_changed name read failed: fd={d} err={s}", .{ fd, @errorName(err) }, @src());
            return;
        };
    }

    if (self.ses_state.store.panes.getPtr(fc.uuid)) |pane| {
        ses.debugLog("fg_changed: uuid={s} pid={d} name={s}", .{ fc.uuid[0..8], fc.pid, if (fc.name_len > 0) buf[0..fc.name_len] else "(empty)" });
        const new_fg_process = if (fc.name_len > 0)
            self.allocator.dupe(u8, buf[0..fc.name_len]) catch |err| {
                core.logging.logError("ses", "failed to store foreground process name", err);
                return;
            }
        else
            null;
        pane.fg_pid = fc.pid;
        if (pane.fg_process) |old| self.allocator.free(old);
        pane.fg_process = new_fg_process;
    }

    forwardToOwningMux(self, fc.uuid, .fg_changed, std.mem.asBytes(&fc), buf[0..fc.name_len]);
}

/// Record who is watching a pane, and pass it on to the frontend showing it.
///
/// SES keeps a copy so a pane that is detached, or attached to a frontend that
/// has not started yet, still reports its true state when someone asks. The
/// forward is what makes the on-screen indicator live rather than polled.
pub fn handleBinaryObserversChanged(self: *Server, fd: posix.fd_t, payload_len: u32) void {
    if (payload_len < @sizeOf(wire.ObserversChanged)) {
        self.skipPayloadRest();
        core.logging.warnWithSource("ses", "observers_changed payload too small: fd={d} len={d}", .{ fd, payload_len }, @src());
        return;
    }
    const oc = self.readPayloadStruct(wire.ObserversChanged) catch |err| {
        self.ctlStreamDesynced(fd, "mid-message read failed");
        core.logging.warnWithSource("ses", "observers_changed read failed: fd={d} err={s}", .{ fd, @errorName(err) }, @src());
        return;
    };

    if (self.ses_state.store.panes.getPtr(oc.uuid)) |pane| {
        ses.debugLog("observers_changed: uuid={s} count={d} blocked={d}", .{ oc.uuid[0..8], oc.count, oc.blocked });
        pane.observers = oc.count;
        pane.share_blocked = oc.blocked != 0;
        self.ses_state.markDirty();
    }

    forwardToOwningMux(self, oc.uuid, .observers_changed, std.mem.asBytes(&oc), &.{});
}

pub fn handleBinaryShellEvent(self: *Server, fd: posix.fd_t, payload_len: u32, buf: []u8) void {
    if (payload_len < @sizeOf(wire.ShpShellEvent)) {
        self.skipPayloadRest();
        core.logging.warnWithSource("ses", "shell_event payload too small: fd={d} len={d}", .{ fd, payload_len }, @src());
        return;
    }
    const ev = self.readPayloadStruct(wire.ShpShellEvent) catch |err| {
        self.ctlStreamDesynced(fd, "mid-message read failed");
        core.logging.warnWithSource("ses", "shell_event read failed: fd={d} err={s}", .{ fd, @errorName(err) }, @src());
        return;
    };
    const trail_len = payload_len - @sizeOf(wire.ShpShellEvent);
    if (trail_len > wire.MAX_PAYLOAD_LEN or trail_len > buf.len) {
        self.skipPayloadRest();
        return;
    }
    if (trail_len > 0) {
        self.readPayloadInto(buf[0..trail_len]) catch |err| {
            self.ctlStreamDesynced(fd, "mid-message read failed");
            core.logging.warnWithSource("ses", "shell_event trail read failed: fd={d} err={s}", .{ fd, @errorName(err) }, @src());
            return;
        };
    }

    // Identify pane by pod_ctl_fd.
    var pane_uuid: ?[32]u8 = null;
    var pane_iter = self.ses_state.store.panes.iterator();
    while (pane_iter.next()) |entry| {
        if (entry.value_ptr.pod_ctl_fd) |ctl_fd| {
            if (ctl_fd == fd) {
                pane_uuid = entry.key_ptr.*;
                break;
            }
        }
    }
    const uuid = pane_uuid orelse {
        core.logging.warn("ses", "shell_event skipped: no pane registered for POD control fd {d}", .{fd});
        return;
    };
    ses.debugLog("shell_event: uuid={s} phase={d} status={d}", .{ uuid[0..8], ev.phase, ev.status });

    // Forward to MUX as ForwardedShellEvent.
    var fwd = wire.ForwardedShellEvent{
        .uuid = uuid,
        .phase = ev.phase,
        .status = ev.status,
        .duration_ms = ev.duration_ms,
        .started_at = ev.started_at,
        .jobs = ev.jobs,
        .running = ev.running,
        .cmd_len = ev.cmd_len,
        .cwd_len = ev.cwd_len,
    };

    // Persist shell metadata in SES so detached `hexe terminal info` stays fresh.
    if (self.ses_state.store.panes.getPtr(uuid)) |pane| {
        const cmd_end = @min(@as(usize, ev.cmd_len), trail_len);
        const cmd_slice = buf[0..cmd_end];
        const cwd_end = @min(cmd_end + @as(usize, ev.cwd_len), trail_len);
        const cwd_slice = buf[cmd_end..cwd_end];

        pane.last_jobs = ev.jobs;
        if (ev.phase != 0) {
            pane.last_status = ev.status;
            pane.last_duration_ms = if (ev.duration_ms >= 0) @intCast(ev.duration_ms) else 0;
        }
        if (cmd_slice.len > 0) {
            if (self.allocator.dupe(u8, cmd_slice)) |copy| {
                if (pane.last_cmd) |old| self.allocator.free(old);
                pane.last_cmd = copy;
            } else |_| {}
        }
        if (cwd_slice.len > 0) {
            if (self.allocator.dupe(u8, cwd_slice)) |copy| {
                if (pane.cwd) |old| self.allocator.free(old);
                pane.cwd = copy;
            } else |_| {}
        }
        self.ses_state.markDirty();
    }

    // Find the MUX CTL fd for this pane's owning client.
    if (self.ses_state.store.panes.get(uuid)) |pane| {
        if (pane.attached_to) |client_id| {
            if (self.ses_state.getClient(client_id)) |client| {
                if (client.mux_ctl_fd) |mux_fd| {
                    const trails: []const []const u8 = &.{buf[0..trail_len]};
                    wire.writeControlMsgTimeout(mux_fd, .shell_event, std.mem.asBytes(&fwd), trails, server.HANDLER_IO_TIMEOUT_MS) catch |err| {
                        core.logging.warnWithSource("ses", "shell_event forward failed: fd={d} err={s}", .{ mux_fd, @errorName(err) }, @src());
                        self.queueCtlClose(mux_fd, null);
                    };
                }
            }
        }
    }
}
