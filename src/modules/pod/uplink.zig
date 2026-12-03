const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;

const core = @import("core");
const compat = core.compat;
const wire = core.wire;
const log = std.log.scoped(.pod_uplink);

/// Stall budget for uplink writes (same rationale as the VT client's
/// CLIENT_WRITE_TIMEOUT_MS): bounded pain, then disconnect-and-heal.
const UPLINK_WRITE_TIMEOUT_MS: i32 = 2_000;

pub const PodUplink = struct {
    allocator: std.mem.Allocator,
    uuid: [32]u8,
    fd: ?posix.fd_t = null,
    last_sent_ms: i64 = 0,
    last_cwd: ?[]u8 = null,
    last_fg_process: ?[]u8 = null,
    last_fg_pid: ?i32 = null,
    /// A cached value has changed but has not been successfully delivered yet.
    /// Set when the cache is updated, cleared only after both uplink messages
    /// are written, so a failed send is retried on the next tick.
    send_pending: bool = false,
    /// Last observer count delivered to SES, so the report is edge-triggered.
    /// Null until the first send, which is what makes a pod with zero observers
    /// still announce zero once: otherwise "never watched" and "never reported"
    /// look identical from the outside.
    last_observers: ?u16 = null,
    last_blocked: bool = false,

    pub fn init(allocator: std.mem.Allocator, uuid: [32]u8) PodUplink {
        return .{ .allocator = allocator, .uuid = uuid };
    }

    pub fn deinit(self: *PodUplink) void {
        if (self.fd) |fd| compat.closeFd(fd);
        if (self.last_cwd) |s| self.allocator.free(s);
        if (self.last_fg_process) |s| self.allocator.free(s);
        self.* = undefined;
    }

    /// Force the next tick() to re-read /proc immediately, bypassing the
    /// poll interval. Call when a client attaches so cwd/fg info is fresh.
    pub fn forceRefresh(self: *PodUplink) void {
        self.last_sent_ms = 0;
    }

    pub fn tick(self: *PodUplink, child_pid: posix.pid_t, attached: bool) void {
        // /proc reads cost ~6 syscalls per tick; while nobody is attached the
        // info is only consumed on (re)attach, so poll much less often.
        const interval_ms: i64 = if (attached) 100 else 2000;
        const now_ms: i64 = compat.milliTimestamp();
        if (now_ms - self.last_sent_ms < interval_ms) return;
        self.last_sent_ms = now_ms;

        const proc_cwd = readProcCwd(self.allocator, child_pid) catch |err| blk: {
            log.warn("failed to read process cwd for pid={d}: {}", .{ child_pid, err });
            break :blk null;
        };
        defer if (proc_cwd) |s| self.allocator.free(s);

        const fg = readProcForeground(self.allocator, child_pid) catch |err| blk: {
            log.warn("failed to read foreground process for pid={d}: {}", .{ child_pid, err });
            break :blk null;
        };
        defer if (fg) |v| {
            self.allocator.free(v.name);
        };

        var changed = false;
        if (!optStrEql(self.last_cwd, proc_cwd)) changed = true;
        const fg_name = if (fg) |v| v.name else null;
        const fg_pid = if (fg) |v| v.pid else null;
        if (!optStrEql(self.last_fg_process, fg_name)) changed = true;
        if (!optIntEql(i32, self.last_fg_pid, fg_pid)) changed = true;
        // `send_pending` survives a failed send, so a connect failure or a
        // write timeout is retried. Without it the cache was committed BEFORE
        // the send: the next tick then saw `changed == false` and the update
        // was suppressed permanently -- a pane's cwd and foreground process
        // stayed stale in SES and the statusbar until the user happened to
        // change directory again. forceRefresh() only resets last_sent_ms, not
        // the caches, so reattaching did not heal it either.
        if (!changed and !self.send_pending) return;

        if (self.last_cwd) |s| self.allocator.free(s);
        self.last_cwd = if (proc_cwd) |s| self.allocator.dupe(u8, s) catch |err| blk: {
            log.warn("failed to cache uplink cwd: {}", .{err});
            break :blk null;
        } else null;

        if (self.last_fg_process) |s| self.allocator.free(s);
        self.last_fg_process = if (fg_name) |s| self.allocator.dupe(u8, s) catch |err| blk: {
            log.warn("failed to cache uplink foreground process: {}", .{err});
            break :blk null;
        } else null;
        self.last_fg_pid = fg_pid;
        self.send_pending = true;

        if (!self.ensureConnected()) return;
        const fd = self.fd.?;

        if (proc_cwd) |cwd_str| {
            var cwd_msg: wire.CwdChanged = .{
                .uuid = self.uuid,
                .cwd_len = @intCast(@min(cwd_str.len, std.math.maxInt(u16))),
            };
            const trails = [_][]const u8{cwd_str[0..cwd_msg.cwd_len]};
            wire.writeControlMsgTimeout(fd, .cwd_changed, std.mem.asBytes(&cwd_msg), &trails, UPLINK_WRITE_TIMEOUT_MS) catch |err| {
                log.warn("failed to send cwd_changed uplink message: {}", .{err});
                self.disconnect();
                return;
            };
        }

        if (fg_name) |name_str| {
            var fg_msg: wire.FgChanged = .{
                .uuid = self.uuid,
                .pid = fg_pid orelse 0,
                .name_len = @intCast(@min(name_str.len, std.math.maxInt(u16))),
            };
            const trails = [_][]const u8{name_str[0..fg_msg.name_len]};
            wire.writeControlMsgTimeout(fd, .fg_changed, std.mem.asBytes(&fg_msg), &trails, UPLINK_WRITE_TIMEOUT_MS) catch |err| {
                log.warn("failed to send fg_changed uplink message: {}", .{err});
                self.disconnect();
                return;
            };
        }

        // Both messages are on the wire; only now is the cache authoritative.
        self.send_pending = false;
    }

    pub fn ensureConnected(self: *PodUplink) bool {
        if (self.fd != null) return true;

        const ses_path = core.ipc.getSesSocketPath(self.allocator) catch |err| {
            log.warn("failed to resolve SES socket path for POD uplink: {}", .{err});
            return false;
        };
        defer self.allocator.free(ses_path);

        const client = core.ipc.Client.connect(ses_path) catch |err| {
            log.debug("failed to connect POD uplink to SES at {s}: {}", .{ ses_path, err });
            return false;
        };
        const fd = client.fd;

        var handshake: [18]u8 = undefined;
        handshake[0] = wire.SES_HANDSHAKE_POD_CTL;
        handshake[1] = wire.PROTOCOL_VERSION;

        const uuid_bin = core.uuid.hexToBin(self.uuid) orelse {
            compat.closeFd(fd);
            return false;
        };
        @memcpy(handshake[2..18], &uuid_bin);

        // Non-blocking is load-bearing: the wire write timeouts only engage
        // on WouldBlock. On a blocking fd a wedged SES that stops draining
        // this channel parks the write in the kernel FOREVER, freezing the
        // pod's event loop — and the user's shell — for good.
        //
        // This MUST happen before the handshake write below, not after it: that
        // write is small, but "small" is not "cannot block" — if SES's receive
        // buffer for this connection is already full, an 18-byte write on a
        // blocking fd hangs exactly as hard as a big one.
        core.ipc.setNonBlocking(fd) catch |err| {
            log.warn("failed to set POD uplink non-blocking: {}", .{err});
            compat.closeFd(fd);
            return false;
        };

        wire.writeAllTimeout(fd, &handshake, UPLINK_WRITE_TIMEOUT_MS) catch |err| {
            log.warn("failed to send POD uplink handshake: {}", .{err});
            compat.closeFd(fd);
            return false;
        };

        self.fd = fd;
        return true;
    }

    /// Report who is watching this pane, if it changed since the last report.
    ///
    /// Compare-and-send rather than fire-on-every-mutation: the callers are the
    /// accept path, the drop-on-stall path and the kill switch, and making this
    /// idempotent means none of them has to know whether the others already
    /// reported. A failed send leaves the cache untouched, so the next tick
    /// retries instead of stranding SES on a stale count -- the same hazard
    /// `send_pending` exists for above.
    pub fn publishObservers(self: *PodUplink, count: u16, blocked: bool) void {
        if (self.last_observers) |prev| {
            if (prev == count and self.last_blocked == blocked) return;
        }
        if (!self.ensureConnected()) return;

        const msg: wire.ObserversChanged = .{
            .uuid = self.uuid,
            .count = count,
            .blocked = @intFromBool(blocked),
        };
        wire.writeControlMsgTimeout(self.fd.?, .observers_changed, std.mem.asBytes(&msg), &.{}, UPLINK_WRITE_TIMEOUT_MS) catch |err| {
            log.warn("failed to send observers_changed uplink message: {}", .{err});
            self.disconnect();
            return;
        };
        self.last_observers = count;
        self.last_blocked = blocked;
    }

    pub fn disconnect(self: *PodUplink) void {
        if (self.fd) |fd| compat.closeFd(fd);
        self.fd = null;
    }
};

fn optStrEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return std.mem.eql(u8, a.?, b.?);
}

fn optIntEql(comptime T: type, a: ?T, b: ?T) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return a.? == b.?;
}

fn readProcCwd(allocator: std.mem.Allocator, pid: posix.pid_t) !?[]u8 {
    if (pid <= 0) return null;
    var path_buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/proc/{d}/cwd", .{pid});
    var tmp: [std.fs.max_path_bytes]u8 = undefined;
    const link = compat.readlinkPath(path, &tmp) catch |err| {
        log.debug("failed to readlink {s}: {}", .{ path, err });
        return null;
    };
    return try allocator.dupe(u8, link);
}

fn readProcForeground(allocator: std.mem.Allocator, child_pid: posix.pid_t) !?struct { name: []u8, pid: i32 } {
    if (child_pid <= 0) return null;

    var stat_path_buf: [64]u8 = undefined;
    const stat_path = try std.fmt.bufPrint(&stat_path_buf, "/proc/{d}/stat", .{child_pid});
    const stat_file = compat.openFile(stat_path, .{}) catch |err| {
        log.debug("failed to open {s}: {}", .{ stat_path, err });
        return null;
    };
    defer stat_file.close(compat.io());

    var stat_buf: [512]u8 = undefined;
    const stat_len = compat.fileRead(stat_file, &stat_buf) catch |err| {
        log.debug("failed to read {s}: {}", .{ stat_path, err });
        return null;
    };
    if (stat_len == 0) return null;
    const stat = stat_buf[0..stat_len];

    const right_paren = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return null;
    if (right_paren + 2 >= stat.len) return null;
    const rest = stat[right_paren + 2 ..];

    var it = std.mem.tokenizeScalar(u8, rest, ' ');
    var idx: usize = 0;
    var tpgid: ?i32 = null;
    while (it.next()) |tok| {
        idx += 1;
        if (idx == 6) {
            const v = std.fmt.parseInt(i32, tok, 10) catch |err| {
                log.debug("failed to parse foreground process group from /proc stat token '{s}': {}", .{ tok, err });
                return null;
            };
            if (v > 0) tpgid = v;
            break;
        }
    }
    if (tpgid == null) return null;

    var comm_path_buf: [64]u8 = undefined;
    const comm_path = try std.fmt.bufPrint(&comm_path_buf, "/proc/{d}/comm", .{tpgid.?});
    const comm_file = compat.openFile(comm_path, .{}) catch |err| {
        log.debug("failed to open {s}: {}", .{ comm_path, err });
        return null;
    };
    defer comm_file.close(compat.io());
    var comm_buf: [128]u8 = undefined;
    const comm_len = compat.fileRead(comm_file, &comm_buf) catch |err| {
        log.debug("failed to read {s}: {}", .{ comm_path, err });
        return null;
    };
    if (comm_len == 0) return null;
    const end = if (comm_buf[comm_len - 1] == '\n') comm_len - 1 else comm_len;

    const name = try allocator.dupe(u8, comm_buf[0..end]);
    return .{ .name = name, .pid = tpgid.? };
}
