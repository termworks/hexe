const std = @import("std");
const posix = std.posix;
const compat = @import("compat.zig");
const ipc = @import("ipc.zig");
const liblink_transport = @import("frontend_liblink_transport.zig");
const logging = @import("logging.zig");
const session_model = @import("session_model.zig");
const wire = @import("wire.zig");
const palette_mod = @import("palette.zig");
const names_mod = @import("names.zig");
const responses = @import("ses_client_responses.zig");
const commands = @import("ses_client_commands.zig");
const reads = @import("ses_client_reads.zig");
const queries = @import("ses_client_queries.zig");
const cmd_mod = @import("cmd.zig");

/// How long to wait for the ses-daemon starter to fork off and exit before we
/// stop waiting on it. It normally exits in milliseconds.
const SES_STARTER_WAIT_MS: i64 = 3_000;

pub const LocalIpcTransport = struct {
    autostart_ses: bool = true,
    socket_path: ?[]const u8 = null,
};

pub const PreconnectedTransport = struct {
    ctl_fd: posix.fd_t,
    vt_fd: posix.fd_t,
};

pub const LiblinkTransport = liblink_transport.Config;

pub const Transport = union(enum) {
    local_ipc: LocalIpcTransport,
    liblink: LiblinkTransport,
    preconnected: PreconnectedTransport,
};

/// Static buffer for synchronous CWD fetch (getPaneCwdSync).
var sync_cwd_buf: [4096]u8 = undefined;

pub const SYNC_RESPONSE_TIMEOUT_MS: i64 = 10_000;
const REATTACH_RESPONSE_TIMEOUT_MS: i64 = 15_000;
pub const COMMAND_ACK_TIMEOUT_MS: i64 = 5_000;

fn deleteSocketPath(path: []const u8) void {
    compat.deleteFile(path) catch {};
}

/// How long to wait for a stale daemon to exit and release the instance
/// flock, per signal (SIGTERM, then again after SIGKILL escalation).
const STALE_DAEMON_WAIT_MS: u64 = 3_000;

fn readLockPid(lock_path: []const u8) ?posix.pid_t {
    const file = compat.openFile(lock_path, .{}) catch return null;
    defer file.close(compat.io());
    var buf: [32]u8 = undefined;
    const n = compat.fileRead(file, &buf) catch return null;
    const trimmed = std.mem.trim(u8, buf[0..n], " \t\r\n");
    const pid = std.fmt.parseInt(posix.pid_t, trimmed, 10) catch return null;
    if (pid <= 1) return null;
    return pid;
}

/// Pid-reuse guard: only signal the pid from the lock file if its cmdline
/// still looks like `hexe ses daemon ...` (argv is NUL-separated in
/// /proc/<pid>/cmdline, so plain substring checks work per argument).
fn pidIsSesDaemon(pid: posix.pid_t) bool {
    var path_buf: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/proc/{d}/cmdline", .{pid}) catch return false;
    const file = compat.openFile(path, .{}) catch return false;
    defer file.close(compat.io());
    var buf: [512]u8 = undefined;
    const n = compat.fileRead(file, &buf) catch return false;
    const cmd = buf[0..n];
    return std.mem.indexOf(u8, cmd, "hexe") != null and
        std.mem.indexOf(u8, cmd, "ses") != null and
        std.mem.indexOf(u8, cmd, "daemon") != null;
}

/// Whether the user asked for a running daemon to be replaced.
///
/// Off by default: the frontend cannot tell an upgrade from a developer
/// running a second build, and only one of those is worth disconnecting every
/// session in the instance for.
fn replaceStaleDaemonRequested() bool {
    const v = compat.getenv("HEXE_REPLACE_STALE_DAEMON") orelse return false;
    return v.len > 0 and !std.mem.eql(u8, v, "0");
}

/// The last startup diagnosis, waiting to be shown.
///
/// Held rather than printed: by the time the frontend connects it has already
/// claimed the terminal, so anything written now lands on the alternate screen
/// and disappears when that is torn down. The caller prints this once the real
/// screen is back.
var diagnosis_buf: [1400]u8 = undefined;
var diagnosis_len: usize = 0;

pub fn takeStartupDiagnosis() ?[]const u8 {
    if (diagnosis_len == 0) return null;
    const out = diagnosis_buf[0..diagnosis_len];
    diagnosis_len = 0;
    return out;
}

/// Record that the daemon's socket path cannot be used at all.
fn reportSocketPathTooLong(socket_path: []const u8) void {
    const written = std.fmt.bufPrint(&diagnosis_buf,
        \\hexe: cannot reach the session daemon: its socket path is too long.
        \\
        \\  socket: {s}
        \\  length: {d} bytes (a Unix socket path must be under {d})
        \\
        \\The path is built from XDG_RUNTIME_DIR and the profile name. Point
        \\XDG_RUNTIME_DIR at a shorter directory, or use a shorter --profile name.
        \\
    , .{ socket_path, socket_path.len, ipc.MAX_SOCKET_PATH }) catch return;
    diagnosis_len = written.len;
}

test "a socket path over the limit is diagnosed with its length" {
    const ds: [150]u8 = @splat('d');
    var long_buf: [160]u8 = undefined;
    const long = std.fmt.bufPrint(&long_buf, "/{s}/ses.sock", .{&ds}) catch unreachable;
    reportSocketPathTooLong(long);
    const text = takeStartupDiagnosis() orelse return error.NoDiagnosis;
    try std.testing.expect(std.mem.indexOf(u8, text, "socket path is too long") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, long) != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "160 bytes") != null);
    try std.testing.expect(takeStartupDiagnosis() == null);
}

/// Record which two things disagree and how to proceed.
fn reportStaleDaemon(socket_path: []const u8) void {
    var pid_note: [64]u8 = undefined;
    const lock_path = std.fmt.bufPrint(&pid_note, "{s}.lock", .{socket_path}) catch "";
    const pid: ?posix.pid_t = if (lock_path.len > 0) readLockPid(lock_path) else null;

    const written = std.fmt.bufPrint(&diagnosis_buf,
        \\hexe: the running session daemon is from a different build of hexe.
        \\
        \\They cannot talk to each other, and replacing the daemon would
        \\disconnect every session attached to it, so hexe stopped instead.
        \\
        \\  socket: {s}
        \\
        \\Either run the build that daemon came from, or stop it and let this
        \\build start a new one (panes survive and are re-adopted):
        \\
        \\  hexe session kill        # or: kill {?d}
        \\
        \\To replace it automatically, set HEXE_REPLACE_STALE_DAEMON=1.
        \\
    , .{ socket_path, pid }) catch return;
    diagnosis_len = written.len;
}

/// Probe whether the daemon instance flock is currently held. A shared
/// non-blocking flock succeeds iff no daemon holds the exclusive lock.
fn instanceLockFree(lock_path: []const u8) bool {
    const fd = compat.open(lock_path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) catch return true;
    defer compat.closeFd(fd);
    compat.flockFd(fd, posix.LOCK.SH | posix.LOCK.NB) catch return false;
    compat.flockFd(fd, posix.LOCK.UN) catch {};
    return true;
}

fn defaultCapabilityFlags(frontend_kind: wire.FrontendKind, transport_kind: wire.FrontendTransportKind) u32 {
    var flags: u32 = wire.FrontendCapabilityFlag.interactive_input | wire.FrontendCapabilityFlag.cell_render;
    switch (frontend_kind) {
        .terminal => {
            flags |= wire.FrontendCapabilityFlag.mouse |
                wire.FrontendCapabilityFlag.clipboard |
                wire.FrontendCapabilityFlag.desktop_notify;
        },
        // No pixel renderer exists yet, so `pixel_render` is intentionally not
        // advertised — mirrors frontend_core `defaultCapabilities` (PLAN 3.2).
        .web => {
            flags |= wire.FrontendCapabilityFlag.mouse |
                wire.FrontendCapabilityFlag.clipboard |
                wire.FrontendCapabilityFlag.desktop_notify |
                wire.FrontendCapabilityFlag.reconnect;
        },
        .desktop => {
            flags |= wire.FrontendCapabilityFlag.mouse |
                wire.FrontendCapabilityFlag.clipboard |
                wire.FrontendCapabilityFlag.desktop_notify |
                wire.FrontendCapabilityFlag.reconnect;
        },
    }
    if (transport_kind == .liblink) {
        flags |= wire.FrontendCapabilityFlag.remote_transport | wire.FrontendCapabilityFlag.reconnect;
    }
    return flags;
}

/// Client for communicating with the ses daemon using binary protocol.
/// Opens two channels:
///   - ctl_fd (handshake 0x01): binary control messages
///   - vt_fd (handshake 0x02): multiplexed VT data (MuxVtHeader frames)
pub const SesClient = struct {
    pub const PendingCwdResponse = struct {
        uuid: [32]u8,
        cwd: []u8,
    };
    pub const PendingPaneInfoResponse = struct {
        uuid: [32]u8,
        name: ?[]u8 = null,
        fg_name: ?[]u8 = null,
        fg_pid: ?i32 = null,
        /// Same SES-side facts the direct path keeps. A pane_info can arrive on
        /// either path depending on whether a sync reader was mid-wait, so both
        /// must carry them or the fields appear and disappear at random.
        shell_pid: ?i32 = null,
        ses_state: u8 = 0,
        created_at: i64 = 0,

        pub fn deinit(self: *PendingPaneInfoResponse, allocator: std.mem.Allocator) void {
            if (self.name) |name| allocator.free(name);
            if (self.fg_name) |fg_name| allocator.free(fg_name);
            self.* = .{ .uuid = @splat(0) };
        }
    };
    pub const PendingControlResponse = struct {
        request_id: u32,
        msg_type: wire.MsgType,
        payload: []u8,

        pub fn deinit(self: *PendingControlResponse, allocator: std.mem.Allocator) void {
            allocator.free(self.payload);
            self.* = undefined;
        }
    };
    pub const ControlResponseRead = struct {
        hdr: wire.ControlHeader,
        payload: ?[]u8 = null,
        offset: usize = 0,

        pub fn deinit(self: *ControlResponseRead, allocator: std.mem.Allocator) void {
            if (self.payload) |payload| allocator.free(payload);
            self.* = undefined;
        }

        pub fn msgType(self: *const ControlResponseRead) wire.MsgType {
            return @enumFromInt(self.hdr.msg_type);
        }

        pub fn readExact(self: *ControlResponseRead, client: *SesClient, fd: posix.fd_t, dest: []u8) !void {
            if (self.payload) |payload| {
                if (self.offset + dest.len > payload.len) return error.UnexpectedResponse;
                @memcpy(dest, payload[self.offset .. self.offset + dest.len]);
                self.offset += dest.len;
                return;
            }
            try wire.readExact(fd, dest);
            self.offset += dest.len;
            _ = client;
        }

        pub fn readStruct(self: *ControlResponseRead, client: *SesClient, fd: posix.fd_t, comptime T: type) !T {
            var value: T = undefined;
            try self.readExact(client, fd, std.mem.asBytes(&value));
            return value;
        }

        pub fn skip(self: *ControlResponseRead, client: *SesClient, fd: posix.fd_t, len: usize) void {
            if (len == 0) return;
            if (self.payload) |payload| {
                self.offset = @min(payload.len, self.offset + len);
                return;
            }
            client.skipPayload(fd, @intCast(len));
            self.offset += len;
        }

        pub fn skipRemaining(self: *ControlResponseRead, client: *SesClient, fd: posix.fd_t) void {
            const consumed = @min(self.offset, @as(usize, self.hdr.payload_len));
            const remaining = @as(usize, self.hdr.payload_len) - consumed;
            self.skip(client, fd, remaining);
        }
    };

    allocator: std.mem.Allocator,
    ctl_fd: ?posix.fd_t,
    vt_fd: ?posix.fd_t,
    just_started_daemon: bool,
    debug: bool,
    log_level: ?logging.Level,
    log_file: ?[]const u8,
    frontend_kind: wire.FrontendKind,
    transport: Transport,
    stale_runtime_detected: bool,
    bridge: ?*liblink_transport.Bridge = null,

    // Registration info
    session_id: [32]u8, // mux UUID as hex string
    session_name: []const u8, // Pokemon name
    base_root: []const u8, // launch/root directory for this session
    keepalive: bool,

    // Resolved session name from server (may differ if collision detected).
    // Owned by SesClient if non-null. Caller should update their state if this differs.
    resolved_name: ?[]u8 = null,

    // Pending async request tracking
    pending_cwd_responses: std.ArrayList(PendingCwdResponse),
    pending_pane_info_responses: std.ArrayList(PendingPaneInfoResponse),
    pending_pane_exits: std.ArrayList([32]u8),
    pending_control_responses: std.ArrayList(PendingControlResponse),
    pending_session_state: ?[]u8 = null,
    /// Set when a session_stolen push is consumed by a synchronous reader
    /// instead of the IPC loop; the loop drains it so the steal is never lost.
    pending_session_stolen: bool = false,
    /// Last server error text returned by `reattachSession` (e.g., ambiguous
    /// candidate list, prefix_too_short, session_locked), so callers can
    /// present a real diagnostic instead of "not found".
    last_reattach_error: [512]u8 = undefined,
    last_reattach_error_len: usize = 0,
    /// Async pushes (float_request, notify, shell_event, pane_exited, ...)
    /// consumed by a synchronous reader instead of the IPC loop. Dropping
    /// them loses user-visible events — a float_request drop hangs the
    /// `hexe float` CLI until timeout. The loop replays these in order.
    pending_pushes: std.ArrayList(QueuedPush) = .empty,
    /// Bumped every time a NEW ctl/vt connection is established. io_uring
    /// polls are registered against a file DESCRIPTION, and a reconnect often
    /// reuses the same fd NUMBER — watchers must compare generations, not fd
    /// numbers, to know when to re-arm (a poll on the old closed description
    /// never fires, leaving the new connection silently unwatched).
    ctl_conn_gen: u64 = 0,
    vt_conn_gen: u64 = 0,
    next_ctl_request_id: u32 = 1,

    pub const QueuedPush = struct {
        msg_type: u16,
        request_id: u32,
        payload: []u8,
    };

    /// Oldest queued push, ownership transferred to the caller (free payload
    /// with the client's allocator).
    pub fn popPendingPush(self: *SesClient) ?QueuedPush {
        if (self.pending_pushes.items.len == 0) return null;
        return self.pending_pushes.orderedRemove(0);
    }

    pub fn init(allocator: std.mem.Allocator, session_id: [32]u8, session_name: []const u8, keepalive: bool, log_level: ?logging.Level, log_file: ?[]const u8) SesClient {
        return initLocalIpc(allocator, session_id, session_name, keepalive, log_level, log_file, .terminal);
    }

    pub fn initLocalIpc(
        allocator: std.mem.Allocator,
        session_id: [32]u8,
        session_name: []const u8,
        keepalive: bool,
        log_level: ?logging.Level,
        log_file: ?[]const u8,
        frontend_kind: wire.FrontendKind,
    ) SesClient {
        return initWithTransport(allocator, session_id, session_name, keepalive, log_level, log_file, frontend_kind, .{
            .local_ipc = .{},
        });
    }

    pub fn initWithTransport(
        allocator: std.mem.Allocator,
        session_id: [32]u8,
        session_name: []const u8,
        keepalive: bool,
        log_level: ?logging.Level,
        log_file: ?[]const u8,
        frontend_kind: wire.FrontendKind,
        transport: Transport,
    ) SesClient {
        return .{
            .allocator = allocator,
            .ctl_fd = null,
            .vt_fd = null,
            .just_started_daemon = false,
            .debug = logging.levelEnablesDebug(log_level),
            .log_level = log_level,
            .log_file = log_file,
            .frontend_kind = frontend_kind,
            .transport = transport,
            .stale_runtime_detected = false,
            .session_id = session_id,
            .session_name = session_name,
            .base_root = "",
            .keepalive = keepalive,
            .pending_cwd_responses = .empty,
            .pending_pane_info_responses = .empty,
            .pending_pane_exits = .empty,
            .pending_control_responses = .empty,
        };
    }

    pub fn deinit(self: *SesClient) void {
        if (self.ctl_fd) |fd| compat.closeSocketFd(fd);
        if (self.vt_fd) |fd| compat.closeSocketFd(fd);
        if (self.bridge) |bridge| bridge.deinit();
        if (self.resolved_name) |rn| self.allocator.free(rn);
        for (self.pending_cwd_responses.items) |resp| self.allocator.free(resp.cwd);
        self.pending_cwd_responses.deinit(self.allocator);
        for (self.pending_pane_info_responses.items) |*resp| resp.deinit(self.allocator);
        self.pending_pane_info_responses.deinit(self.allocator);
        self.pending_pane_exits.deinit(self.allocator);
        for (self.pending_control_responses.items) |*resp| resp.deinit(self.allocator);
        self.pending_control_responses.deinit(self.allocator);
        if (self.pending_session_state) |json| self.allocator.free(json);
        for (self.pending_pushes.items) |push| self.allocator.free(push.payload);
        self.pending_pushes.deinit(self.allocator);
        self.ctl_fd = null;
        self.vt_fd = null;
        self.bridge = null;
        self.resolved_name = null;
        self.pending_session_state = null;
    }

    pub fn debugLog(self: *const SesClient, comptime fmt: []const u8, args: anytype) void {
        if (!self.debug) return;
        logging.debugWithSource("frontend-client", fmt, args, @src());
    }

    pub fn debugLogUuid(self: *const SesClient, uuid: []const u8, comptime fmt: []const u8, args: anytype) void {
        if (!self.debug) return;
        const short_uuid = if (uuid.len >= 8) uuid[0..8] else uuid;
        logging.debugWithSource("frontend-client", "[{s}] " ++ fmt, .{short_uuid} ++ args, @src());
    }

    fn traceLog(self: *const SesClient, comptime fmt: []const u8, args: anytype) void {
        if (self.log_level != .trace) return;
        logging.traceWithSource("frontend-client", fmt, args, @src());
    }

    fn traceLogUuid(self: *const SesClient, uuid: []const u8, comptime fmt: []const u8, args: anytype) void {
        if (self.log_level != .trace) return;
        const short_uuid = if (uuid.len >= 8) uuid[0..8] else uuid;
        logging.traceWithSource("frontend-client", "[{s}] " ++ fmt, .{short_uuid} ++ args, @src());
    }

    fn transportKind(self: *const SesClient) wire.FrontendTransportKind {
        return switch (self.transport) {
            .local_ipc => .local_ipc,
            .liblink => .liblink,
            .preconnected => .preconnected,
        };
    }

    // Response store: pending sync/async response queues captured while a
    // synchronous CTL call is in flight. Bodies live in `ses_client_responses`;
    // aliased here so `client.<name>(...)` call sites are unchanged (PLAN 2.3).
    pub const queuePendingPaneExit = responses.queuePendingPaneExit;
    pub const drainPendingPaneExits = responses.drainPendingPaneExits;
    pub const queuePendingSessionState = responses.queuePendingSessionState;
    pub const queuePendingCwdResponse = responses.queuePendingCwdResponse;
    pub const drainPendingCwdResponse = responses.drainPendingCwdResponse;
    pub const queuePendingPaneInfoResponse = responses.queuePendingPaneInfoResponse;
    pub const drainPendingPaneInfoResponse = responses.drainPendingPaneInfoResponse;
    pub const drainPendingSessionState = responses.drainPendingSessionState;
    pub const queuePendingControlResponse = responses.queuePendingControlResponse;
    pub const takePendingControlResponse = responses.takePendingControlResponse;
    pub const takeResolvedNameOwned = responses.takeResolvedNameOwned;
    pub const drainPendingSessionStolen = responses.drainPendingSessionStolen;
    pub const queuePendingPush = responses.queuePendingPush;

    /// Reconnect hygiene: a fresh connection must not inherit fds or queued
    /// responses from a previous one. Stale queued responses can match a new
    /// request_id and attribute an old connection's reply to a new operation;
    /// stale fds simply leak.
    fn resetConnectionState(self: *SesClient) void {
        if (self.ctl_fd) |old_fd| {
            compat.closeSocketFd(old_fd);
            self.ctl_fd = null;
        }
        if (self.vt_fd) |old_fd| {
            compat.closeSocketFd(old_fd);
            self.vt_fd = null;
        }
        for (self.pending_cwd_responses.items) |resp| self.allocator.free(resp.cwd);
        self.pending_cwd_responses.clearRetainingCapacity();
        for (self.pending_pane_info_responses.items) |*resp| resp.deinit(self.allocator);
        self.pending_pane_info_responses.clearRetainingCapacity();
        self.pending_pane_exits.clearRetainingCapacity();
        for (self.pending_control_responses.items) |*resp| resp.deinit(self.allocator);
        self.pending_control_responses.clearRetainingCapacity();
        if (self.pending_session_state) |json| {
            self.allocator.free(json);
            self.pending_session_state = null;
        }
        self.pending_session_stolen = false;
        for (self.pending_pushes.items) |push| self.allocator.free(push.payload);
        self.pending_pushes.clearRetainingCapacity();
    }

    /// Connect to the ses daemon, starting it if necessary.
    /// Opens CTL channel, registers, then opens VT channel.
    pub fn connect(self: *SesClient) !void {
        self.resetConnectionState();
        switch (self.transport) {
            .local_ipc => |transport| try self.connectLocalIpc(transport),
            .liblink => |transport| try self.connectLiblink(transport),
            .preconnected => |transport| try self.connectPreconnected(transport),
        }
    }

    fn allocateCtlRequestId(self: *SesClient) u32 {
        const id = self.next_ctl_request_id;
        self.next_ctl_request_id +%= 1;
        if (self.next_ctl_request_id == 0) self.next_ctl_request_id = 1;
        return id;
    }

    pub fn writeControlRequest(self: *SesClient, fd: posix.fd_t, msg_type: wire.MsgType, payload: []const u8) !u32 {
        const request_id = self.allocateCtlRequestId();
        try wire.writeControlWithRequestId(fd, msg_type, request_id, payload);
        return request_id;
    }

    pub fn writeControlTrailRequest(self: *SesClient, fd: posix.fd_t, msg_type: wire.MsgType, fixed: []const u8, trail: []const u8) !u32 {
        const request_id = self.allocateCtlRequestId();
        try wire.writeControlWithTrailAndRequestId(fd, msg_type, request_id, fixed, trail);
        return request_id;
    }

    pub fn writeControlMsgRequest(self: *SesClient, fd: posix.fd_t, msg_type: wire.MsgType, fixed: []const u8, trails: []const []const u8) !u32 {
        const request_id = self.allocateCtlRequestId();
        try wire.writeControlMsgWithRequestId(fd, msg_type, request_id, fixed, trails);
        return request_id;
    }

    fn connectLiblink(self: *SesClient, transport: LiblinkTransport) !void {
        self.debugLog("ses connect: transport=liblink host={s}:{d} user={s}", .{
            transport.host,
            transport.port,
            transport.user,
        });

        const result = try liblink_transport.connect(self.allocator, transport);
        errdefer result.bridge.deinit();

        const timeout = posix.timeval{ .sec = 10, .usec = 0 };
        posix.setsockopt(result.ctl_fd, posix.SOL.SOCKET, posix.SO.RCVTIMEO, std.mem.asBytes(&timeout)) catch {};
        posix.setsockopt(result.ctl_fd, posix.SOL.SOCKET, posix.SO.SNDTIMEO, std.mem.asBytes(&timeout)) catch {};

        try wire.sendHandshake(result.ctl_fd, wire.SES_HANDSHAKE_FRONTEND_CTL);
        try wire.readAndValidateServerHelloAllowEpochDiff(result.ctl_fd);

        try wire.sendHandshake(result.vt_fd, wire.SES_HANDSHAKE_FRONTEND_VT);
        try wire.writeAll(result.vt_fd, &self.session_id);

        try self.connectPreconnected(.{
            .ctl_fd = result.ctl_fd,
            .vt_fd = result.vt_fd,
        });
        self.bridge = result.bridge;
    }

    fn connectPreconnected(self: *SesClient, transport: PreconnectedTransport) !void {
        self.debugLog("ses connect: transport=preconnected ctl_fd={d} vt_fd={d}", .{
            transport.ctl_fd,
            transport.vt_fd,
        });
        self.traceLog("connectPreconnected: session={s} keepalive={} log_level={s}", .{
            self.session_id[0..8],
            self.keepalive,
            if (self.log_level) |level| @tagName(level) else "off",
        });

        self.ctl_fd = transport.ctl_fd;
        self.vt_fd = transport.vt_fd;
        self.just_started_daemon = false;
        errdefer {
            if (self.ctl_fd) |fd| compat.closeFd(fd);
            if (self.vt_fd) |fd| compat.closeFd(fd);
            self.ctl_fd = null;
            self.vt_fd = null;
        }

        try self.register();
        self.setCtlNonBlocking();

        const O_NONBLOCK: usize = 0o4000;
        const flags = compat.fcntl(transport.vt_fd, posix.F.GETFL, 0) catch |err| {
            logging.logError("frontend-client", "failed to read preconnected VT fd flags", err);
            return error.ConnectionRefused;
        };
        _ = compat.fcntl(transport.vt_fd, posix.F.SETFL, flags | O_NONBLOCK) catch |err| {
            logging.logError("frontend-client", "failed to set preconnected VT fd nonblocking", err);
            return error.ConnectionRefused;
        };
    }

    fn connectLocalIpc(self: *SesClient, transport: LocalIpcTransport) !void {
        var owned_socket_path: ?[]const u8 = null;
        defer if (owned_socket_path) |path| self.allocator.free(path);
        const socket_path = if (transport.socket_path) |path|
            path
        else blk: {
            owned_socket_path = try ipc.getSesSocketPath(self.allocator);
            break :blk owned_socket_path.?;
        };
        self.debugLog("ses connect: transport=local_ipc socket_path={s}", .{socket_path});
        // Neither connecting nor starting a daemon can work on this path, and
        // both would fail with nothing more specific than "refused".
        if (socket_path.len >= ipc.MAX_SOCKET_PATH) {
            reportSocketPathTooLong(socket_path);
            return error.NameTooLong;
        }
        self.stale_runtime_detected = false;

        // Try to connect to existing daemon first
        if (self.connectCtl(socket_path)) {
            self.debugLog("ses connect: connected to existing daemon", .{});
            self.just_started_daemon = false;
        } else {
            if (!transport.autostart_ses) {
                self.debugLog("ses connect: local_ipc autostart disabled", .{});
                return error.ConnectionRefused;
            }
            if (self.stale_runtime_detected) {
                self.stale_runtime_detected = false;

                // Taking the instance over means stopping a daemon that other
                // sessions are attached to: every one of them disconnects.
                // That is far too much to do to somebody because two builds of
                // hexe disagree -- which happens on any rebuild, since the
                // epoch is a hash of the whole source tree. Refuse and say
                // what to do, rather than disconnecting sessions the user
                // never mentioned.
                if (!replaceStaleDaemonRequested()) {
                    reportStaleDaemon(socket_path);
                    return error.RuntimeEpochMismatch;
                }

                // Asked for explicitly. Deleting the socket alone bricks the
                // instance: the old daemon keeps the flock so our replacement
                // exits without binding, while the old daemon itself becomes
                // unreachable -- an unlinked socket path cannot be re-linked.
                // So the delete waits on the daemon actually being gone.
                self.debugLog("ses connect: replacing stale-epoch daemon on request", .{});
                if (self.terminateStaleDaemon(socket_path)) {
                    deleteSocketPath(socket_path);
                } else {
                    logging.warn(
                        "frontend-client",
                        "a daemon from another build is still running and would not stop; " ++
                            "keeping its socket so the session stays reachable. " ++
                            "Stop it with `hexe session kill` (or kill its pid) to pick up the new build.",
                        .{},
                    );
                    return error.RuntimeEpochMismatch;
                }
            }
            // Daemon not running, start it
            self.debugLog("ses connect: daemon not running, starting...", .{});
            try self.startSes();
            self.just_started_daemon = true;

            // Wait for daemon to be ready
            compat.sleepNs(200 * std.time.ns_per_ms);

            // Retry connection
            if (!self.connectCtl(socket_path)) {
                self.debugLog("ses connect: retry connection failed", .{});
                return error.ConnectionRefused;
            }
            self.debugLog("ses connect: retry succeeded", .{});
        }

        // Register on CTL channel first, so SES knows our session_id.
        self.debugLog("ses connect: registering session_id={s}", .{&self.session_id});
        try self.register();
        self.debugLog("ses connect: registration complete", .{});

        // Switch to non-blocking mode after successful registration.
        self.setCtlNonBlocking();

        // Now open VT channel — SES can match our session_id.
        if (!self.connectVt(socket_path)) {
            self.debugLog("ses connect: VT channel connection failed", .{});
            return error.ConnectionRefused;
        }
        self.debugLog("ses connect: VT channel connected, fully connected!", .{});
    }

    /// Open the control channel to SES.
    /// Stop a stale-epoch daemon so a replacement can take the instance
    /// flock. The daemon records its pid in the lock file next to the socket
    /// (acquireInstanceLock); we verify the pid still belongs to a ses daemon
    /// before signaling (pid reuse), SIGTERM it (graceful: final persist,
    /// pods survive for re-adoption), and escalate to SIGKILL only if the
    /// flock is still held after the grace window.
    /// Stop the daemon that owns this instance. True only when nothing holds
    /// the instance lock afterwards.
    ///
    /// The return value gates deleting the socket, so every path reports what
    /// is actually true rather than what was attempted: the lock is the
    /// authority on whether a daemon is still there, not whether a signal was
    /// sent. Answering "gone" while one is still running unlinks a socket that
    /// cannot be re-created and leaves the whole instance unreachable.
    fn terminateStaleDaemon(self: *SesClient, socket_path: []const u8) bool {
        const lock_path = std.fmt.allocPrint(self.allocator, "{s}.lock", .{socket_path}) catch return false;
        defer self.allocator.free(lock_path);

        const pid = readLockPid(lock_path) orelse {
            self.debugLog("stale daemon: no pid recorded in lock file", .{});
            return instanceLockFree(lock_path);
        };
        if (!pidIsSesDaemon(pid)) {
            self.debugLog("stale daemon: pid {d} is not a ses daemon, not signaling", .{pid});
            return instanceLockFree(lock_path);
        }

        posix.kill(pid, posix.SIG.TERM) catch |err| {
            self.debugLog("stale daemon: SIGTERM pid {d} failed: {s}", .{ pid, @errorName(err) });
            return instanceLockFree(lock_path);
        };
        if (self.waitInstanceLockFree(lock_path)) return true;

        // Graceful stop didn't finish in time. SIGKILL skips the final state
        // flush, but the daemon persists dirty state every second anyway.
        self.debugLog("stale daemon: pid {d} ignored SIGTERM, escalating to SIGKILL", .{pid});
        posix.kill(pid, posix.SIG.KILL) catch {};
        if (self.waitInstanceLockFree(lock_path)) return true;

        self.debugLog("stale daemon: instance lock still held after SIGKILL", .{});
        return false;
    }

    fn waitInstanceLockFree(self: *SesClient, lock_path: []const u8) bool {
        _ = self;
        var waited_ms: u64 = 0;
        while (waited_ms <= STALE_DAEMON_WAIT_MS) : (waited_ms += 100) {
            if (instanceLockFree(lock_path)) return true;
            compat.sleepNs(100 * std.time.ns_per_ms);
        }
        return false;
    }

    fn connectCtl(self: *SesClient, socket_path: []const u8) bool {
        const ctl_client = ipc.Client.connect(socket_path) catch |err| {
            logging.logError("frontend-client", "failed to connect SES control socket", err);
            return false;
        };
        const ctl_fd = ctl_client.fd;

        // Set socket timeouts for initial registration (prevents hanging on dead daemon).
        // This is needed because register() does blocking I/O waiting for response.
        const timeout = posix.timeval{ .sec = 5, .usec = 0 };
        posix.setsockopt(ctl_fd, posix.SOL.SOCKET, posix.SO.RCVTIMEO, std.mem.asBytes(&timeout)) catch |err| {
            logging.logError("frontend-client", "failed to set SES control receive timeout", err);
        };
        posix.setsockopt(ctl_fd, posix.SOL.SOCKET, posix.SO.SNDTIMEO, std.mem.asBytes(&timeout)) catch |err| {
            logging.logError("frontend-client", "failed to set SES control send timeout", err);
        };

        wire.sendHandshake(ctl_fd, wire.SES_HANDSHAKE_FRONTEND_CTL) catch {
            compat.closeFd(ctl_fd);
            return false;
        };
        wire.readAndValidateServerHello(ctl_fd) catch |err| {
            self.debugLog("ses ctl runtime hello failed: {s}", .{@errorName(err)});
            self.stale_runtime_detected = true;
            compat.closeFd(ctl_fd);
            return false;
        };
        self.ctl_fd = ctl_fd;
        self.ctl_conn_gen +%= 1;
        self.debugLog("ses ctl connected: fd={d} gen={d}", .{ ctl_fd, self.ctl_conn_gen });
        return true;
    }

    /// Set non-blocking mode on CTL fd after registration succeeds.
    /// Called after register() so main loop sync calls don't block.
    fn setCtlNonBlocking(self: *SesClient) void {
        const fd = self.ctl_fd orelse return;
        const O_NONBLOCK: usize = 0o4000;
        const flags = compat.fcntl(fd, posix.F.GETFL, 0) catch |err| {
            logging.logError("frontend-client", "failed to read SES control fd flags", err);
            return;
        };
        _ = compat.fcntl(fd, posix.F.SETFL, flags | O_NONBLOCK) catch |err| {
            logging.logError("frontend-client", "failed to set SES control fd nonblocking", err);
        };
        // Clear the socket timeouts now that we're non-blocking.
        const zero_timeout = posix.timeval{ .sec = 0, .usec = 0 };
        posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.RCVTIMEO, std.mem.asBytes(&zero_timeout)) catch |err| {
            logging.logError("frontend-client", "failed to clear SES control receive timeout", err);
        };
        posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.SNDTIMEO, std.mem.asBytes(&zero_timeout)) catch |err| {
            logging.logError("frontend-client", "failed to clear SES control send timeout", err);
        };
    }

    /// Open the VT data channel to SES.
    fn connectVt(self: *SesClient, socket_path: []const u8) bool {
        const vt_client = ipc.Client.connect(socket_path) catch |err| {
            logging.logError("frontend-client", "failed to connect SES VT socket", err);
            return false;
        };
        const vt_fd = vt_client.fd;

        // Set non-blocking — the VT fd is polled in the event loop, must not block.
        const O_NONBLOCK: usize = 0o4000;
        const flags = compat.fcntl(vt_fd, posix.F.GETFL, 0) catch {
            compat.closeFd(vt_fd);
            return false;
        };
        _ = compat.fcntl(vt_fd, posix.F.SETFL, flags | O_NONBLOCK) catch {
            compat.closeFd(vt_fd);
            return false;
        };

        wire.sendHandshake(vt_fd, wire.SES_HANDSHAKE_FRONTEND_VT) catch {
            compat.closeFd(vt_fd);
            return false;
        };
        // Send 32-byte hex session_id so SES can match us to the registered client.
        wire.writeAll(vt_fd, &self.session_id) catch {
            compat.closeFd(vt_fd);
            return false;
        };
        self.vt_fd = vt_fd;
        self.vt_conn_gen +%= 1;
        self.debugLog("ses vt connected: fd={d} gen={d}", .{ vt_fd, self.vt_conn_gen });
        return true;
    }

    /// Reopen ONLY the VT data channel, reusing the live CTL registration.
    ///
    /// Losing the VT channel while CTL is healthy used to force the full
    /// recovery path: re-register under a fresh UUID, then reattach. That is
    /// enormously more expensive than the fault, and it re-triggers a backlog
    /// replay of every pane — which is what overflowed the daemon's per-client
    /// queue and dropped the VT channel in the first place.
    ///
    /// SES matches a new VT connection to an existing client by session_id
    /// (see the SES_HANDSHAKE_FRONTEND_VT accept path), so while our CTL
    /// registration is alive this is all that is needed.
    ///
    /// Only meaningful for the local_ipc transport: liblink and preconnected
    /// both carry VT over a transport we do not own the reconnect policy for.
    pub fn reconnectVtOnly(self: *SesClient) bool {
        if (self.ctl_fd == null) return false;
        if (self.vt_fd != null) return true;
        const transport = switch (self.transport) {
            .local_ipc => |t| t,
            else => return false,
        };

        var owned_socket_path: ?[]const u8 = null;
        defer if (owned_socket_path) |path| self.allocator.free(path);
        const socket_path = if (transport.socket_path) |path|
            path
        else blk: {
            owned_socket_path = ipc.getSesSocketPath(self.allocator) catch return false;
            break :blk owned_socket_path.?;
        };

        if (!self.connectVt(socket_path)) return false;
        self.debugLog("ses vt-only reconnect succeeded", .{});
        return true;
    }

    /// Register with ses — send session_id, session_name, and keepalive preference.
    /// Server may return a different name if collision detected - stored in resolved_name.
    fn register(self: *SesClient) !void {
        const fd = self.ctl_fd orelse return error.NotConnected;
        self.debugLog("registering frontend={s} session={s} name={s}", .{
            @tagName(self.frontend_kind),
            self.session_id[0..8],
            self.session_name,
        });

        // Only meaningful when SES shares our /proc. Re-sent on every register,
        // so reattaching a session refreshes its environment from the shell
        // that reattached rather than keeping the one it was born with.
        const frontend_pid: i32 = switch (self.transportKind()) {
            .local_ipc, .preconnected => @intCast(std.os.linux.getpid()),
            .liblink => 0,
        };

        var reg: wire.FrontendRegister = .{
            .session_id = self.session_id,
            .keepalive = if (self.keepalive) 1 else 0,
            .frontend_kind = @intFromEnum(self.frontend_kind),
            .transport_kind = @intFromEnum(self.transportKind()),
            .capability_flags = defaultCapabilityFlags(self.frontend_kind, self.transportKind()),
            .name_len = @intCast(self.session_name.len),
            .base_root_len = @intCast(@min(self.base_root.len, std.math.maxInt(u16))),
            .frontend_pid = frontend_pid,
        };
        const trails: []const []const u8 = &.{
            self.session_name,
            self.base_root[0..reg.base_root_len],
        };
        const request_id = try self.writeControlMsgRequest(fd, .register, std.mem.asBytes(&reg), trails);

        // Wait for registered response.
        var read = try self.readSyncResponseForRequest(fd, request_id);
        defer read.deinit(self.allocator);
        const hdr = read.hdr;
        const msg_type: wire.MsgType = @enumFromInt(hdr.msg_type);
        if (msg_type == .@"error") {
            read.skipRemaining(self, fd);
            return error.RegistrationFailed;
        }
        if (msg_type != .registered) {
            read.skipRemaining(self, fd);
            return error.UnexpectedResponse;
        }

        // Read the Registered response with resolved name
        if (hdr.payload_len >= @sizeOf(wire.FrontendRegistered)) {
            const resp = try read.readStruct(self, fd, wire.FrontendRegistered);
            const remaining = hdr.payload_len - @sizeOf(wire.FrontendRegistered);

            // Read resolved name if present
            if (resp.name_len > 0 and resp.name_len <= remaining) {
                // Free old resolved_name if any
                if (self.resolved_name) |old| {
                    self.allocator.free(old);
                    self.resolved_name = null;
                }

                const name_buf = self.allocator.alloc(u8, resp.name_len) catch {
                    read.skip(self, fd, remaining);
                    return;
                };
                read.readExact(self, fd, name_buf) catch {
                    self.allocator.free(name_buf);
                    return;
                };
                self.resolved_name = name_buf;
                self.debugLog("register: server resolved name to '{s}'", .{name_buf});

                // Skip any remaining payload
                if (remaining > resp.name_len) {
                    read.skip(self, fd, remaining - resp.name_len);
                }
            } else if (remaining > 0) {
                read.skip(self, fd, remaining);
            }
        } else if (hdr.payload_len > 0) {
            read.skipRemaining(self, fd);
        }
    }

    /// Update session info and re-register with ses (used after reattach).
    pub fn updateSession(self: *SesClient, session_id: [32]u8, session_name: []const u8) !void {
        self.session_id = session_id;
        self.session_name = session_name;
        try self.register();
    }

    /// Tell ses this mux is exiting normally, then close connections.
    pub fn shutdown(self: *SesClient, preserve_sticky: bool) !void {
        try self.shutdownWithReason(preserve_sticky, .user_exit);
    }

    /// Tell ses this frontend is exiting with an explicit reason, then close
    /// connections. Best effort: if the notify fails, local fd cleanup still
    /// happens.
    pub fn shutdownWithReason(self: *SesClient, preserve_sticky: bool, reason: wire.DisconnectReason) !void {
        const fd = self.ctl_fd orelse return error.NotConnected;
        var msg: wire.Disconnect = .{
            .mode = @intFromEnum(wire.DisconnectMode.shutdown),
            .preserve_sticky = if (preserve_sticky) 1 else 0,
            .reason = @intFromEnum(reason),
        };
        // Best-effort: don't block on a reply.
        _ = self.writeControlRequest(fd, .disconnect, std.mem.asBytes(&msg)) catch |err| {
            self.debugLog("disconnect notify write failed: {s}", .{@errorName(err)});
        };
        // Close fds after notifying
        if (self.ctl_fd) |cfd| compat.closeSocketFd(cfd);
        if (self.vt_fd) |vfd| compat.closeSocketFd(vfd);
        self.ctl_fd = null;
        self.vt_fd = null;
    }

    // Session-mutation commands: bodies live in `ses_client_commands`; aliased
    // here so `client.<name>(...)` call sites are unchanged (PLAN 2.3).
    pub const sessionAddTab = commands.sessionAddTab;
    pub const sessionRemoveTab = commands.sessionRemoveTab;
    pub const sessionSyncFloat = commands.sessionSyncFloat;
    pub const sessionRemoveFloat = commands.sessionRemoveFloat;
    pub const sessionSplitPane = commands.sessionSplitPane;
    pub const sessionReplaceSplitPane = commands.sessionReplaceSplitPane;
    pub const sessionSetSplitRatio = commands.sessionSetSplitRatio;
    pub const sessionRenameTab = commands.sessionRenameTab;
    pub const sessionMoveTab = commands.sessionMoveTab;

    /// Create a new pane via ses.
    /// Returns the pane UUID, pane_id (for VT routing), and pod PID.
    /// If inherit_env_parent_uuid is set, SES will read environment from that pane's process
    /// and pass it to the new pod.
    pub fn createPane(
        self: *SesClient,
        shell: ?[]const u8,
        cwd: ?[]const u8,
        sticky_pwd: ?[]const u8,
        sticky_key: ?u8,
        env: ?[]const []const u8,
        isolation_profile: ?[]const u8,
        inherit_env_parent_uuid: ?[32]u8,
    ) !struct { uuid: [32]u8, pane_id: u16, pid: posix.pid_t } {
        const fd = self.ctl_fd orelse return error.NotConnected;

        const shell_bytes = shell orelse "";
        const cwd_bytes = cwd orelse "";
        const sticky_pwd_bytes = sticky_pwd orelse "";
        const isolation_profile_bytes = isolation_profile orelse "";
        const parent_uuid_bytes: []const u8 = if (inherit_env_parent_uuid) |*u| u[0..] else "";
        const env_items = env orelse &.{};

        var trail: std.ArrayList(u8) = .empty;
        defer trail.deinit(self.allocator);
        try trail.appendSlice(self.allocator, shell_bytes);
        try trail.appendSlice(self.allocator, cwd_bytes);
        try trail.appendSlice(self.allocator, sticky_pwd_bytes);
        try trail.appendSlice(self.allocator, isolation_profile_bytes);
        try trail.appendSlice(self.allocator, parent_uuid_bytes);
        for (env_items) |entry| {
            const entry_len: u16 = @intCast(entry.len);
            try trail.appendSlice(self.allocator, std.mem.asBytes(&entry_len));
            try trail.appendSlice(self.allocator, entry);
        }

        var msg: wire.CreatePane = .{
            .shell_len = @intCast(shell_bytes.len),
            .cwd_len = @intCast(cwd_bytes.len),
            .sticky_key = sticky_key orelse 0,
            .sticky_pwd_len = @intCast(sticky_pwd_bytes.len),
            .isolation_profile_len = @intCast(isolation_profile_bytes.len),
            .inherit_env_parent_uuid_len = @intCast(parent_uuid_bytes.len),
            .env_count = @intCast(env_items.len),
        };
        self.debugLog("createPane: shell={s} cwd={s} isolation={s}", .{ shell_bytes, cwd_bytes, isolation_profile_bytes });
        const request_id = try self.writeControlTrailRequest(fd, .create_pane, std.mem.asBytes(&msg), trail.items);

        // Read response.
        var read = try self.readSyncResponseForRequest(fd, request_id);
        defer read.deinit(self.allocator);
        const hdr = read.hdr;
        const resp_type: wire.MsgType = @enumFromInt(hdr.msg_type);
        if (resp_type == .@"error") {
            read.skipRemaining(self, fd);
            return error.SesError;
        }
        if (resp_type != .pane_created) {
            read.skipRemaining(self, fd);
            return error.UnexpectedResponse;
        }

        const resp = try read.readStruct(self, fd, wire.PaneCreated);
        // Skip socket_path (we don't need it — VT goes through SES).
        if (resp.socket_path_len > 0) {
            read.skip(self, fd, resp.socket_path_len);
        }

        self.debugLog("pane created: uuid={s} pane_id={d} pid={d}", .{ resp.uuid[0..8], resp.pane_id, resp.pid });
        return .{
            .uuid = resp.uuid,
            .pane_id = resp.pane_id,
            .pid = resp.pid,
        };
    }

    /// Find a sticky pane (for pwd floats). With `claim_free` set, SES only
    /// returns (and attaches) the pane when no live client owns it and it is
    /// not parked in a detached session — a safe, non-stealing lookup for
    /// speculative reconciliation. With it unset, SES performs the full
    /// user-driven handoff (steal from live owner / unpark from detached).
    pub fn findStickyPane(self: *SesClient, pwd: []const u8, key: u8, claim_free: bool) !?struct { uuid: [32]u8, pane_id: u16, pid: posix.pid_t } {
        const fd = self.ctl_fd orelse return error.NotConnected;

        var msg: wire.FindSticky = .{
            .key = key,
            .claim_free = if (claim_free) 1 else 0,
            .pwd_len = @intCast(pwd.len),
        };
        const request_id = try self.writeControlTrailRequest(fd, .find_sticky, std.mem.asBytes(&msg), pwd);

        var read = try self.readSyncResponseForRequest(fd, request_id);
        defer read.deinit(self.allocator);
        const hdr = read.hdr;
        const resp_type: wire.MsgType = @enumFromInt(hdr.msg_type);
        if (resp_type == .pane_not_found) {
            read.skipRemaining(self, fd);
            return null;
        }
        if (resp_type != .pane_found) {
            read.skipRemaining(self, fd);
            return error.UnexpectedResponse;
        }

        const resp = try read.readStruct(self, fd, wire.PaneFound);
        // Skip socket_path.
        if (resp.socket_path_len > 0) {
            read.skip(self, fd, resp.socket_path_len);
        }

        return .{ .uuid = resp.uuid, .pane_id = resp.pane_id, .pid = resp.pid };
    }

    // Pane metadata/lifecycle commands: bodies in `ses_client_commands`.
    pub const orphanPane = commands.orphanPane;
    pub const setSticky = commands.setSticky;
    pub const killPane = commands.killPane;
    pub const updatePaneName = commands.updatePaneName;
    pub const updatePaneShell = commands.updatePaneShell;

    /// Request pane CWD from ses (fire-and-forget; response handled in handleSesMessage).
    pub fn requestPaneCwd(self: *SesClient, uuid: [32]u8) void {
        const fd = self.ctl_fd orelse return;
        var msg: wire.GetPaneCwd = .{ .uuid = uuid };
        _ = self.writeControlRequest(fd, .get_pane_cwd, std.mem.asBytes(&msg)) catch |err| {
            logging.logError("frontend-client", "failed to request pane cwd", err);
            if (self.ctl_fd == fd) self.ctl_fd = null;
        };
    }

    /// Synchronous CWD fetch — blocks until SES responds.
    /// Returns a slice into a static buffer (valid until next call).
    pub fn getPaneCwdSync(self: *SesClient, uuid: [32]u8) ?[]const u8 {
        const fd = self.ctl_fd orelse return null;
        var msg: wire.GetPaneCwd = .{ .uuid = uuid };
        const request_id = self.writeControlRequest(fd, .get_pane_cwd, std.mem.asBytes(&msg)) catch |err| {
            logging.logError("frontend-client", "failed to request sync pane cwd", err);
            if (self.ctl_fd == fd) self.ctl_fd = null;
            return null;
        };

        var resp = self.readExpectedPaneCwdResponse(fd, uuid, request_id) catch |err| {
            logging.logError("frontend-client", "failed to read sync pane cwd response", err);
            return null;
        };
        defer resp.deinit(self.allocator);
        if (resp.cwd.len == 0) return null;
        if (resp.cwd.len > sync_cwd_buf.len) {
            return null;
        }
        @memcpy(sync_cwd_buf[0..resp.cwd.len], resp.cwd);
        return sync_cwd_buf[0..resp.cwd.len];
    }

    /// Hand SES the vocabulary panes are named from.
    ///
    /// SES creates panes but never reads the config, so a dictionary produced
    /// there has to be sent. Fire-and-forget and idempotent: SES keeps the last
    /// pool it was given, and without one it uses its built-in pool — which is
    /// exactly what a default config wants anyway.
    pub fn setNamePool(
        self: *SesClient,
        entries: []const []const u8,
        order: names_mod.Order,
        suffix: []const u8,
    ) void {
        const fd = self.ctl_fd orelse return;
        if (entries.len == 0 or entries.len > names_mod.MAX_ENTRIES) return;

        var trail: std.ArrayList(u8) = .empty;
        defer trail.deinit(self.allocator);
        const sfx = suffix[0..@min(suffix.len, 255)];
        trail.appendSlice(self.allocator, sfx) catch return;
        var sent: u16 = 0;
        for (entries) |e| {
            if (e.len > names_mod.MAX_ENTRY_LEN) continue;
            var len_buf: [2]u8 = undefined;
            std.mem.writeInt(u16, &len_buf, @intCast(e.len), .little);
            trail.appendSlice(self.allocator, &len_buf) catch return;
            trail.appendSlice(self.allocator, e) catch return;
            sent += 1;
        }
        if (sent == 0) return;

        var msg: wire.SetNamePool = .{
            .order = if (order == .sequential) 1 else 0,
            .suffix_len = @intCast(sfx.len),
            .count = sent,
        };
        self.drainQueuedControlResponses(fd);
        _ = self.writeControlTrailRequest(fd, .set_name_pool, std.mem.asBytes(&msg), trail.items) catch |err| {
            logging.logError("frontend-client", "failed to send the name pool", err);
            if (self.ctl_fd == fd) self.ctl_fd = null;
        };
    }

    /// Park a pane's palette namespaces in SES (PLAN.md M4).
    ///
    /// The pane's byte ring is not a store — a clear-screen empties it — so
    /// this is what carries colours across a detach. Fire-and-forget: losing
    /// one update costs the next sync, never correctness.
    pub fn updatePanePalette(self: *SesClient, uuid: [32]u8, blob: []const u8) void {
        const fd = self.ctl_fd orelse return;
        if (blob.len > palette_mod.MAX_BLOB_LEN) {
            // Reachable only by a pane that claimed a great many namespaces.
            // Say so rather than quietly ceasing to persist its colours.
            logging.warn("frontend-client", "pane palette too large to park ({d} > {d} bytes); colours will not survive a detach", .{ blob.len, palette_mod.MAX_BLOB_LEN });
            return;
        }
        var msg: wire.UpdatePanePalette = .{ .uuid = uuid, .blob_len = @intCast(blob.len) };
        self.drainQueuedControlResponses(fd);
        _ = self.writeControlTrailRequest(fd, .update_pane_palette, std.mem.asBytes(&msg), blob) catch |err| {
            logging.logError("frontend-client", "failed to sync pane palette", err);
            if (self.ctl_fd == fd) self.ctl_fd = null;
        };
    }

    /// Ask SES for a pane's parked palette.
    ///
    /// Fire-and-forget: the reply arrives as an ordinary control event and is
    /// applied there. It deliberately does NOT read the socket itself — the
    /// event loop owns that fd, and a synchronous read racing it desynced the
    /// control stream and stopped the frontend rendering at all.
    pub fn requestPanePalette(self: *SesClient, uuid: [32]u8) void {
        const fd = self.ctl_fd orelse return;
        var msg: wire.GetPanePalette = .{ .uuid = uuid };
        _ = self.writeControlRequest(fd, .get_pane_palette, std.mem.asBytes(&msg)) catch |err| {
            logging.logError("frontend-client", "failed to request pane palette", err);
            if (self.ctl_fd == fd) self.ctl_fd = null;
        };
    }

    /// Ping ses to check if it's alive.
    pub fn ping(self: *SesClient) !bool {
        const fd = self.ctl_fd orelse return false;
        const request_id = try self.writeControlRequest(fd, .ping, &.{});

        var read = self.readSyncResponseForRequest(fd, request_id) catch |err| {
            logging.logError("frontend-client", "failed to read ping response", err);
            if (self.ctl_fd == fd) self.ctl_fd = null;
            return false;
        };
        defer read.deinit(self.allocator);
        const hdr = read.hdr;
        read.skipRemaining(self, fd);
        const resp_type: wire.MsgType = @enumFromInt(hdr.msg_type);
        return resp_type == .pong;
    }

    /// Pane type enum for auxiliary info.
    pub const PaneType = enum { split, float };
    pub const PaneAuxInfo = struct { created_from: ?[32]u8, focused_from: ?[32]u8 };
    pub const PaneInfoSnapshot = struct {
        pane_id: ?u16,
        pid: ?i32,
        name: ?[]u8,
        cwd: ?[]u8,
        sticky_pwd: ?[]u8,
        fg_name: ?[]u8,
        fg_pid: ?i32,
    };
    pub const PaneProcessInfo = struct { name: ?[]u8 = null, pid: ?i32 = null };
    pub const PaneInfoRead = struct {
        hdr: wire.ControlHeader,
        resp: wire.PaneInfoResp,
        trail: ?[]u8 = null,
        offset: usize = 0,

        pub fn deinit(self: *PaneInfoRead, allocator: std.mem.Allocator) void {
            if (self.trail) |trail| allocator.free(trail);
            self.* = undefined;
        }

        pub fn readExact(self: *PaneInfoRead, client: *SesClient, fd: posix.fd_t, dest: []u8) !void {
            if (self.trail) |trail| {
                if (self.offset + dest.len > trail.len) return error.EndOfStream;
                @memcpy(dest, trail[self.offset .. self.offset + dest.len]);
                self.offset += dest.len;
                return;
            }
            try wire.readExact(fd, dest);
            self.offset += dest.len;
            _ = client;
        }

        pub fn skip(self: *PaneInfoRead, client: *SesClient, fd: posix.fd_t, len: usize) void {
            if (len == 0) return;
            if (self.trail) |trail| {
                self.offset = @min(trail.len, self.offset + len);
                return;
            }
            client.skipPayload(fd, @intCast(len));
            self.offset += len;
        }
    };
    pub const PaneCwdRead = struct {
        uuid: [32]u8,
        cwd: []const u8,

        pub fn deinit(self: *PaneCwdRead, allocator: std.mem.Allocator) void {
            if (self.cwd.len > 0) allocator.free(self.cwd);
            self.* = undefined;
        }
    };

    /// Update auxiliary pane info (synced from mux to ses).
    /// Sends created_from, focused_from, and is_focused to SES.
    pub fn updatePaneAux(
        self: *SesClient,
        uuid: [32]u8,
        active_tab: ?usize,
        is_floating: bool,
        is_focused: bool,
        pane_type: PaneType,
        created_from: ?[32]u8,
        focused_from: ?[32]u8,
        cursor: ?struct { x: u16, y: u16 },
        cursor_style: ?u8,
        cursor_visible: ?bool,
        alt_screen: ?bool,
        size: ?struct { cols: u16, rows: u16 },
        cwd: ?[]const u8,
        fg_process: ?[]const u8,
        fg_pid: ?posix.pid_t,
        layout_path: ?[]const u8,
    ) !void {
        const fd = self.ctl_fd orelse return error.NotConnected;

        // Bound each string so the three lengths always describe the trail we
        // actually write.
        const max_field: usize = 1024;
        const cwd_s = if (cwd) |c| c[0..@min(c.len, max_field)] else "";
        const fg_s = if (fg_process) |f| f[0..@min(f.len, max_field)] else "";
        const layout_s = if (layout_path) |l| l[0..@min(l.len, max_field)] else "";

        var msg: wire.UpdatePaneAux = .{
            .uuid = uuid,
            .created_from = if (created_from) |cf| cf else @splat(0),
            .focused_from = if (focused_from) |ff| ff else @splat(0),
            .active_tab = @intCast(active_tab orelse 0),
            .has_created_from = if (created_from != null) 1 else 0,
            .has_focused_from = if (focused_from != null) 1 else 0,
            .has_active_tab = if (active_tab != null) 1 else 0,
            .is_focused = if (is_focused) 1 else 0,
            .cursor_x = if (cursor) |c| c.x else 0,
            .cursor_y = if (cursor) |c| c.y else 0,
            .has_cursor = if (cursor != null) 1 else 0,
            .cursor_style = cursor_style orelse 0,
            .has_cursor_style = if (cursor_style != null) 1 else 0,
            .cursor_visible = if (cursor_visible) |v| @intFromBool(v) else 0,
            .has_cursor_visible = if (cursor_visible != null) 1 else 0,
            .alt_screen = if (alt_screen) |v| @intFromBool(v) else 0,
            .has_alt_screen = if (alt_screen != null) 1 else 0,
            .cols = if (size) |s| s.cols else 0,
            .rows = if (size) |s| s.rows else 0,
            .has_size = if (size != null) 1 else 0,
            .pane_type = @intFromEnum(pane_type),
            .is_floating = @intFromBool(is_floating),
            .fg_pid = if (fg_pid) |p| @intCast(p) else 0,
            .has_fg_pid = if (fg_pid != null) 1 else 0,
            .cwd_len = @intCast(cwd_s.len),
            .fg_len = @intCast(fg_s.len),
            .layout_len = @intCast(layout_s.len),
        };

        var trail: [3 * 1024]u8 = undefined;
        var n: usize = 0;
        @memcpy(trail[n .. n + cwd_s.len], cwd_s);
        n += cwd_s.len;
        @memcpy(trail[n .. n + fg_s.len], fg_s);
        n += fg_s.len;
        @memcpy(trail[n .. n + layout_s.len], layout_s);
        n += layout_s.len;

        self.drainQueuedControlResponses(fd);
        const request_id = try self.writeControlTrailRequest(fd, .update_pane_aux, std.mem.asBytes(&msg), trail[0..n]);
        try self.readCommandAckForRequest(fd, request_id);
    }

    // Pane read-queries: bodies live in `ses_client_queries`; aliased here so
    // `client.<name>(...)` call sites are unchanged (PLAN 2.3).
    pub const getPaneAux = queries.getPaneAux;
    pub const requestPaneProcess = queries.requestPaneProcess;
    pub const getPaneName = queries.getPaneName;
    pub const probePaneExistence = queries.probePaneExistence;
    pub const getPaneInfoSnapshot = queries.getPaneInfoSnapshot;

    pub const PaneExistence = enum { exists, missing, unknown };

    pub const PaneExistenceProbe = struct {
        outcome: PaneExistence,
        pid: ?posix.pid_t = null,
    };

    /// Adopt an orphaned pane.
    pub fn adoptPane(self: *SesClient, uuid: [32]u8) !struct { uuid: [32]u8, pane_id: u16, pid: posix.pid_t } {
        const fd = self.ctl_fd orelse return error.NotConnected;
        var msg: wire.PaneUuid = .{ .uuid = uuid };
        const request_id = try self.writeControlRequest(fd, .adopt_pane, std.mem.asBytes(&msg));

        var read = try self.readSyncResponseForRequest(fd, request_id);
        defer read.deinit(self.allocator);
        const hdr = read.hdr;
        const resp_type: wire.MsgType = @enumFromInt(hdr.msg_type);
        if (resp_type == .@"error") {
            read.skipRemaining(self, fd);
            return error.SesError;
        }
        if (resp_type != .pane_found) {
            read.skipRemaining(self, fd);
            return error.UnexpectedResponse;
        }

        const resp = try read.readStruct(self, fd, wire.PaneFound);
        if (resp.socket_path_len > 0) {
            read.skip(self, fd, resp.socket_path_len);
        }
        return .{ .uuid = uuid, .pane_id = resp.pane_id, .pid = resp.pid };
    }

    /// List orphaned panes.
    pub fn listOrphanedPanes(self: *SesClient, out_buf: []OrphanedPaneInfo) !usize {
        const fd = self.ctl_fd orelse return error.NotConnected;
        const request_id = try self.writeControlRequest(fd, .list_orphaned, &.{});

        var read = try self.readSyncResponseForRequest(fd, request_id);
        defer read.deinit(self.allocator);
        const hdr = read.hdr;
        const resp_type: wire.MsgType = @enumFromInt(hdr.msg_type);
        if (resp_type != .orphaned_panes) {
            read.skipRemaining(self, fd);
            return error.UnexpectedResponse;
        }

        const resp = try read.readStruct(self, fd, wire.OrphanedPanes);
        var count: usize = 0;
        for (0..resp.pane_count) |_| {
            const entry = read.readStruct(self, fd, wire.OrphanedPaneEntry) catch |err| {
                logging.logError("frontend-client", "failed to read orphaned pane entry", err);
                if (self.ctl_fd == fd) self.ctl_fd = null;
                return err;
            };
            var name_buf: [64]u8 = @splat(0);
            const copy_len = @min(@as(usize, entry.name_len), name_buf.len);
            if (copy_len > 0) {
                read.readExact(self, fd, name_buf[0..copy_len]) catch |err| {
                    logging.logError("frontend-client", "failed to read orphaned pane name", err);
                    if (self.ctl_fd == fd) self.ctl_fd = null;
                    return err;
                };
            }
            if (@as(usize, entry.name_len) > copy_len) {
                read.skip(self, fd, entry.name_len - @as(u16, @intCast(copy_len)));
            }
            if (count < out_buf.len) {
                out_buf[count] = .{
                    .uuid = entry.uuid,
                    .pid = entry.pid,
                    .name = name_buf,
                    .name_len = copy_len,
                };
                count += 1;
            }
        }
        return count;
    }

    /// Detach session — keeps panes grouped for later reattach.
    pub fn detachSession(self: *SesClient, session_id: [32]u8) !void {
        const fd = self.ctl_fd orelse return error.NotConnected;

        const msg: wire.Detach = .{
            .session_id = session_id,
        };
        const request_id = try self.writeControlRequest(fd, .detach, std.mem.asBytes(&msg));

        var read = try self.readSyncResponseForRequest(fd, request_id);
        defer read.deinit(self.allocator);
        const hdr = read.hdr;
        const resp_type: wire.MsgType = @enumFromInt(hdr.msg_type);
        if (resp_type == .@"error") {
            read.skipRemaining(self, fd);
            return error.DetachFailed;
        }
        read.skipRemaining(self, fd);
    }

    /// Result of reattaching a session.
    pub const ReattachResult = struct {
        session_state_json: []const u8, // Owned — caller must free
        pane_uuids: [][32]u8, // Owned — caller must free
    };

    pub fn lastReattachError(self: *const SesClient) []const u8 {
        return self.last_reattach_error[0..self.last_reattach_error_len];
    }

    /// Reattach to a detached session.
    pub fn reattachSession(self: *SesClient, session_id: []const u8) !?ReattachResult {
        self.last_reattach_error_len = 0;
        const fd = self.ctl_fd orelse {
            self.debugLog("reattachSession: not connected (ctl_fd is null)", .{});
            return error.NotConnected;
        };

        self.debugLog("reattachSession: sending reattach request for id={s} len={d}", .{ session_id, session_id.len });

        var msg: wire.Reattach = .{
            .id_len = @intCast(session_id.len),
        };
        const request_id = self.writeControlTrailRequest(fd, .reattach, std.mem.asBytes(&msg), session_id) catch |e| {
            self.debugLog("reattachSession: writeControlWithTrail failed: {s}", .{@errorName(e)});
            return e;
        };

        // Reattach can trigger SES to start backlog replaying pods almost
        // immediately. During that time SES may also send async `.ok` acks.
        // If we block waiting for `.session_reattached` while those acks pile
        // up, we risk a read deadlock (user-visible as a frozen shell).
        //
        // We explicitly queue async `.ok`/`.get_pane_cwd`/`.pane_info`
        // replies here instead of dropping them.
        self.debugLog("reattachSession: waiting for response...", .{});
        const deadline_ms = compat.milliTimestamp() + REATTACH_RESPONSE_TIMEOUT_MS;
        var read = blk: {
            while (true) {
                var h = self.readSyncResponseUntilForRequest(fd, request_id, deadline_ms, "reattachSession") catch |e| {
                    self.debugLog("reattachSession: readSyncResponse failed: {s}", .{@errorName(e)});
                    return e;
                };
                const mt = h.msgType();
                self.debugLog("reattachSession: got msg_type={d} payload_len={d}", .{ h.hdr.msg_type, h.hdr.payload_len });
                if (mt == .ok or mt == .get_pane_cwd or mt == .pane_info or mt == .pane_exited or mt == .session_state) {
                    if (h.payload != null) {
                        h.deinit(self.allocator);
                    } else {
                        self.consumeQueuedControlResponse(fd, h.hdr);
                    }
                    continue;
                }
                break :blk h;
            }
        };
        defer read.deinit(self.allocator);
        const hdr = read.hdr;
        const resp_type = read.msgType();
        self.debugLog("reattachSession: final response type={d}", .{hdr.msg_type});
        if (resp_type == .@"error") {
            // Read the error text so callers can distinguish transient lock
            // contention from non-retryable ambiguity or short prefixes and
            // surface the daemon's real message to the user.
            var busy = false;
            var ambiguous = false;
            var prefix_too_short = false;
            if (read.readStruct(self, fd, wire.Error)) |err_hdr| {
                const n: usize = @min(err_hdr.msg_len, self.last_reattach_error.len);
                if (n > 0) {
                    if (read.readExact(self, fd, self.last_reattach_error[0..n])) {
                        self.last_reattach_error_len = n;
                        const err_text = self.last_reattach_error[0..n];
                        busy = std.mem.startsWith(u8, err_text, "session_locked");
                        ambiguous = std.mem.startsWith(u8, err_text, "ambiguous");
                        prefix_too_short = std.mem.startsWith(u8, err_text, "prefix_too_short");
                        self.debugLog("reattachSession: server error: {s}", .{err_text});
                    } else |_| {}
                }
            } else |_| {}
            read.skipRemaining(self, fd);
            if (busy) return error.SessionBusy;
            if (ambiguous) return error.SessionAmbiguous;
            if (prefix_too_short) return error.PrefixTooShort;
            return null;
        }
        if (resp_type != .session_reattached) {
            self.debugLog("reattachSession: unexpected response type {d}, expected session_reattached", .{hdr.msg_type});
            read.skipRemaining(self, fd);
            return error.UnexpectedResponse;
        }

        const resp = read.readStruct(self, fd, wire.SessionReattached) catch |e| {
            self.debugLog("reattachSession: failed to read SessionReattached struct: {s}", .{@errorName(e)});
            return e;
        };
        self.debugLog("reattachSession: got SessionReattached state_len={d} pane_count={d}", .{ resp.state_len, resp.pane_count });

        // Read canonical session snapshot JSON.
        const session_state = self.allocator.alloc(u8, resp.state_len) catch |err| {
            logging.logError("frontend-client", "failed to allocate reattach session state", err);
            return error.OutOfMemory;
        };
        errdefer self.allocator.free(session_state);
        read.readExact(self, fd, session_state) catch |e| {
            self.debugLog("reattachSession: failed to read session_state_json: {s}", .{@errorName(e)});
            return e;
        };
        self.debugLog("reattachSession: read session_state_json ({d} bytes)", .{session_state.len});

        // Read pane UUIDs (each 32 bytes).
        var pane_uuids = self.allocator.alloc([32]u8, resp.pane_count) catch |err| {
            logging.logError("frontend-client", "failed to allocate reattach pane UUID list", err);
            return error.OutOfMemory;
        };
        errdefer self.allocator.free(pane_uuids);
        for (0..resp.pane_count) |i| {
            read.readExact(self, fd, &pane_uuids[i]) catch |e| {
                self.debugLog("reattachSession: failed to read pane uuid {d}: {s}", .{ i, @errorName(e) });
                return e;
            };
        }
        self.debugLog("reattachSession: read {d} pane UUIDs, success!", .{resp.pane_count});

        return .{
            .session_state_json = session_state,
            .pane_uuids = pane_uuids,
        };
    }

    /// List detached sessions.
    pub fn listSessions(self: *SesClient, out_buf: []DetachedSessionInfo) !usize {
        const fd = self.ctl_fd orelse return error.NotConnected;
        const request_id = try self.writeControlRequest(fd, .list_sessions, &.{});

        var read = try self.readSyncResponseForRequest(fd, request_id);
        defer read.deinit(self.allocator);
        const hdr = read.hdr;
        const resp_type: wire.MsgType = @enumFromInt(hdr.msg_type);
        if (resp_type != .sessions_list) {
            read.skipRemaining(self, fd);
            return error.UnexpectedResponse;
        }

        const resp = try read.readStruct(self, fd, wire.SessionsList);
        var count: usize = 0;
        for (0..resp.session_count) |_| {
            const entry = read.readStruct(self, fd, wire.SessionEntry) catch |err| {
                logging.logError("frontend-client", "failed to read detached session entry", err);
                if (self.ctl_fd == fd) self.ctl_fd = null;
                return err;
            };
            var info: DetachedSessionInfo = undefined;
            info.session_id = entry.session_id;
            info.pane_count = entry.pane_count;
            info.attached = entry.attached != 0;
            // Read name.
            const name_len = @min(@as(usize, entry.name_len), 32);
            if (entry.name_len > 0) {
                var name_buf: [32]u8 = undefined;
                read.readExact(self, fd, name_buf[0..name_len]) catch |err| {
                    logging.logError("frontend-client", "failed to read detached session name", err);
                    if (self.ctl_fd == fd) self.ctl_fd = null;
                    return err;
                };
                @memcpy(info.session_name[0..name_len], name_buf[0..name_len]);
                info.session_name_len = name_len;
                // Skip excess name bytes.
                if (entry.name_len > 32) {
                    read.skip(self, fd, entry.name_len - 32);
                }
            } else {
                info.session_name_len = 0;
            }

            const base_root_len = @min(@as(usize, entry.base_root_len), info.base_root.len);
            if (entry.base_root_len > 0) {
                read.readExact(self, fd, info.base_root[0..base_root_len]) catch |err| {
                    logging.logError("frontend-client", "failed to read detached session base root", err);
                    if (self.ctl_fd == fd) self.ctl_fd = null;
                    return err;
                };
                info.base_root_len = base_root_len;
                if (entry.base_root_len > info.base_root.len) {
                    read.skip(self, fd, entry.base_root_len - @as(u16, @intCast(info.base_root.len)));
                }
            } else {
                info.base_root_len = 0;
            }
            if (count < out_buf.len) {
                out_buf[count] = info;
                count += 1;
            }
        }
        return count;
    }

    /// Start the ses daemon.
    fn startSes(self: *SesClient) !void {
        var args_list: std.ArrayList([]const u8) = .empty;
        defer args_list.deinit(self.allocator);

        const exe_path = try compat.selfExePathAlloc(self.allocator);
        defer self.allocator.free(exe_path);

        try args_list.append(self.allocator, exe_path);
        try args_list.append(self.allocator, "ses");
        try args_list.append(self.allocator, "daemon");

        if (compat.getenv("HEXE_INSTANCE")) |inst| {
            if (inst.len > 0) {
                try args_list.append(self.allocator, "--instance");
                try args_list.append(self.allocator, inst);
            }
        }
        if (compat.getenv("HEXE_TEST_ONLY")) |v| {
            if (v.len > 0 and !std.mem.eql(u8, v, "0")) {
                try args_list.append(self.allocator, "--test-only");
            }
        }
        if (self.log_level) |level| {
            try args_list.append(self.allocator, "--log");
            try args_list.append(self.allocator, @tagName(level));
        }
        if (self.log_file) |path| {
            if (path.len > 0) {
                try args_list.append(self.allocator, "--logfile");
                try args_list.append(self.allocator, path);
            }
        }

        self.traceLog("startSes: argv_count={d}", .{args_list.items.len});
        for (args_list.items) |arg| {
            self.traceLog("startSes argv: {s}", .{arg});
        }

        var child = std.process.spawn(compat.io(), .{
            .argv = args_list.items,
        }) catch |err| {
            self.debugLog("failed to start ses daemon: {s}", .{@errorName(err)});
            return err;
        };
        self.traceLog("startSes: spawned pid={?d}", .{child.id});

        if (child.id) |pid| {
            const deadline = compat.milliTimestamp() + SES_STARTER_WAIT_MS;
            while (compat.milliTimestamp() < deadline) {
                if (compat.waitpid(pid, posix.W.NOHANG).pid != 0) {
                    self.traceLog("startSes: child exited", .{});
                    child.id = null;
                    return;
                }
                compat.sleepNs(5 * std.time.ns_per_ms);
            }
        }

        logging.warn("frontend-client", "ses daemon starter has not exited after {d}ms; not waiting on it", .{SES_STARTER_WAIT_MS});
        if (!cmd_mod.reapLater(child)) {
            _ = child.wait(compat.io()) catch |err| {
                logging.logError("frontend-client", "failed to wait for ses daemon starter", err);
            };
        }
    }

    /// Check if connected to ses.
    pub fn isConnected(self: *SesClient) bool {
        return self.ctl_fd != null;
    }

    /// Get the VT channel fd (for polling in the event loop).
    pub fn getVtFd(self: *SesClient) ?posix.fd_t {
        return self.vt_fd;
    }

    /// Get the control channel fd (for polling async messages).
    pub fn getCtlFd(self: *SesClient) ?posix.fd_t {
        return self.ctl_fd;
    }

    // Synchronous response readers: bodies live in `ses_client_reads`; aliased
    // here so `self.<name>(...)` call sites and the command mixins resolve
    // unchanged (PLAN 2.3). This cluster tolerates interleaved async pushes and
    // is the home of the float-loss bug class — moved verbatim, behavior intact.
    pub const readExpectedPaneInfoResponse = reads.readExpectedPaneInfoResponse;
    pub const readExpectedPaneCwdResponse = reads.readExpectedPaneCwdResponse;
    pub const readSyncResponseForRequest = reads.readSyncResponseForRequest;
    pub const readSyncResponseUntilForRequest = reads.readSyncResponseUntilForRequest;
    pub const drainQueuedControlResponses = reads.drainQueuedControlResponses;
    pub const readCommandAckForRequest = reads.readCommandAckForRequest;
    pub const readCommandAckUntilForRequest = reads.readCommandAckUntilForRequest;
    pub const queuePendingControlResponseBody = reads.queuePendingControlResponseBody;
    pub const consumeQueuedControlResponse = reads.consumeQueuedControlResponse;
    pub const readPaneCwdBody = reads.readPaneCwdBody;
    pub const readPaneCwdBodyOwned = reads.readPaneCwdBodyOwned;
    pub const readPaneCwdPendingPayload = reads.readPaneCwdPendingPayload;
    pub const queuePendingPaneCwdBody = reads.queuePendingPaneCwdBody;
    pub const readPaneInfoPendingPayload = reads.readPaneInfoPendingPayload;
    pub const queuePaneInfoResponseBody = reads.queuePaneInfoResponseBody;
    pub const skipPayloadChecked = reads.skipPayloadChecked;
    pub const skipPayload = reads.skipPayload;
    pub const skipPayloadU16Checked = reads.skipPayloadU16Checked;
    pub const skipPayloadU16 = reads.skipPayloadU16;
    pub const skipPayloadU32 = reads.skipPayloadU32;
    /// Send a ping to SES to check connection is alive.
    /// Returns true if pong received, false if connection appears dead.
    pub fn sendPing(self: *SesClient) bool {
        const fd = self.ctl_fd orelse return false;
        _ = self.writeControlRequest(fd, .ping, &.{}) catch |err| {
            logging.logError("frontend-client", "failed to send ping", err);
            if (self.ctl_fd == fd) self.ctl_fd = null;
            return false;
        };
        // Note: pong response will be received asynchronously and handled
        // by the IPC loop. We just check that the write succeeded.
        return true;
    }

    /// Request SES to trigger backlog replay for adopted panes.
    /// Called after reattachSession completes and MUX is ready to receive data.
    pub fn requestBacklogReplay(self: *SesClient) !void {
        const fd = self.ctl_fd orelse return error.NotConnected;
        self.debugLog("requestBacklogReplay: sending replay_backlogs", .{});
        self.drainQueuedControlResponses(fd);
        const request_id = try self.writeControlRequest(fd, .replay_backlogs, &.{});
        try self.readCommandAckForRequest(fd, request_id);
        self.debugLog("requestBacklogReplay: acknowledged by SES", .{});
    }
};

pub const OrphanedPaneInfo = struct {
    uuid: [32]u8,
    pid: posix.pid_t,
    name: [64]u8 = @splat(0),
    name_len: usize = 0,

    pub fn nameSlice(self: *const OrphanedPaneInfo) []const u8 {
        return self.name[0..self.name_len];
    }
};

pub const DetachedSessionInfo = struct {
    session_id: [32]u8,
    session_name: [32]u8,
    session_name_len: usize,
    base_root: [std.fs.max_path_bytes]u8 = undefined,
    base_root_len: usize = 0,
    pane_count: usize,
    /// Currently attached to a live frontend (attaching will steal it).
    attached: bool = false,
};

fn repeatUuid(comptime ch: u8) [32]u8 {
    return @splat(ch);
}

test "SesClient: queues multiple pending CWD responses FIFO" {
    var client = SesClient.init(std.testing.allocator, repeatUuid('s'), "test", false, null, null);
    defer client.deinit();

    const first_uuid = repeatUuid('1');
    const second_uuid = repeatUuid('2');
    client.queuePendingCwdResponse(first_uuid, "/tmp/one");
    client.queuePendingCwdResponse(second_uuid, "/tmp/two");

    const first = client.drainPendingCwdResponse().?;
    defer std.testing.allocator.free(first.cwd);
    try std.testing.expectEqualSlices(u8, &first_uuid, &first.uuid);
    try std.testing.expectEqualStrings("/tmp/one", first.cwd);

    const second = client.drainPendingCwdResponse().?;
    defer std.testing.allocator.free(second.cwd);
    try std.testing.expectEqualSlices(u8, &second_uuid, &second.uuid);
    try std.testing.expectEqualStrings("/tmp/two", second.cwd);

    try std.testing.expect(client.drainPendingCwdResponse() == null);
}

test "SesClient: queues multiple pending pane-info responses FIFO" {
    var client = SesClient.init(std.testing.allocator, repeatUuid('s'), "test", false, null, null);
    defer client.deinit();

    const first_uuid = repeatUuid('a');
    const second_uuid = repeatUuid('b');
    client.queuePendingPaneInfoResponse(.{
        .uuid = first_uuid,
        .name = try std.testing.allocator.dupe(u8, "one"),
        .fg_name = try std.testing.allocator.dupe(u8, "shell-one"),
        .fg_pid = 11,
    });
    client.queuePendingPaneInfoResponse(.{
        .uuid = second_uuid,
        .name = try std.testing.allocator.dupe(u8, "two"),
        .fg_name = try std.testing.allocator.dupe(u8, "shell-two"),
        .fg_pid = 22,
    });

    var first = client.drainPendingPaneInfoResponse().?;
    defer first.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(u8, &first_uuid, &first.uuid);
    try std.testing.expectEqualStrings("one", first.name.?);
    try std.testing.expectEqualStrings("shell-one", first.fg_name.?);
    try std.testing.expectEqual(@as(?i32, 11), first.fg_pid);

    var second = client.drainPendingPaneInfoResponse().?;
    defer second.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(u8, &second_uuid, &second.uuid);
    try std.testing.expectEqualStrings("two", second.name.?);
    try std.testing.expectEqualStrings("shell-two", second.fg_name.?);
    try std.testing.expectEqual(@as(?i32, 22), second.fg_pid);

    try std.testing.expect(client.drainPendingPaneInfoResponse() == null);
}

test "SesClient: pending control responses are retrieved by request id" {
    var client = SesClient.init(std.testing.allocator, repeatUuid('s'), "test", false, null, null);
    defer client.deinit();

    client.queuePendingControlResponse(.{
        .request_id = 10,
        .msg_type = .ok,
        .payload = try std.testing.allocator.dupe(u8, ""),
    });
    client.queuePendingControlResponse(.{
        .request_id = 20,
        .msg_type = .@"error",
        .payload = try std.testing.allocator.dupe(u8, "bad"),
    });

    var second = client.takePendingControlResponse(20).?;
    defer second.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 20), second.request_id);
    try std.testing.expectEqual(wire.MsgType.@"error", second.msg_type);
    try std.testing.expectEqualStrings("bad", second.payload);

    var first = client.takePendingControlResponse(10).?;
    defer first.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 10), first.request_id);
    try std.testing.expectEqual(wire.MsgType.ok, first.msg_type);
    try std.testing.expectEqualStrings("", first.payload);

    try std.testing.expect(client.takePendingControlResponse(20) == null);
}

test "SesClient: command ack reader queues out-of-order request ids" {
    const pipe_fds = try compat.pipe();
    defer compat.closeFd(pipe_fds[0]);
    defer compat.closeFd(pipe_fds[1]);

    try wire.writeControlWithRequestId(pipe_fds[1], .ok, 20, &.{});
    try wire.writeControlWithRequestId(pipe_fds[1], .ok, 10, &.{});

    var client = SesClient.init(std.testing.allocator, repeatUuid('s'), "test", false, null, null);
    defer client.deinit();

    try client.readCommandAckForRequest(pipe_fds[0], 10);
    try std.testing.expectEqual(@as(usize, 1), client.pending_control_responses.items.len);
    try std.testing.expectEqual(@as(u32, 20), client.pending_control_responses.items[0].request_id);

    try client.readCommandAckForRequest(pipe_fds[0], 20);
    try std.testing.expectEqual(@as(usize, 0), client.pending_control_responses.items.len);
}

test "SesClient: sync response reader queues and replays out-of-order direct payloads" {
    const pipe_fds = try compat.pipe();
    defer compat.closeFd(pipe_fds[0]);
    defer compat.closeFd(pipe_fds[1]);

    const first_body = wire.PaneFound{
        .uuid = repeatUuid('a'),
        .pid = 11,
        .pane_id = 1,
        .socket_path_len = 0,
    };
    const second_body = wire.PaneFound{
        .uuid = repeatUuid('b'),
        .pid = 22,
        .pane_id = 2,
        .socket_path_len = 0,
    };

    try wire.writeControlWithRequestId(pipe_fds[1], .pane_found, 20, std.mem.asBytes(&second_body));
    try wire.writeControlWithRequestId(pipe_fds[1], .pane_found, 10, std.mem.asBytes(&first_body));

    var client = SesClient.init(std.testing.allocator, repeatUuid('s'), "test", false, null, null);
    defer client.deinit();

    var first = try client.readSyncResponseForRequest(pipe_fds[0], 10);
    defer first.deinit(std.testing.allocator);
    try std.testing.expectEqual(wire.MsgType.pane_found, first.msgType());
    const first_resp = try first.readStruct(&client, pipe_fds[0], wire.PaneFound);
    try std.testing.expectEqual(@as(i32, 11), first_resp.pid);
    try std.testing.expectEqual(@as(usize, 1), client.pending_control_responses.items.len);
    try std.testing.expectEqual(@as(u32, 20), client.pending_control_responses.items[0].request_id);

    var second = try client.readSyncResponseForRequest(pipe_fds[0], 20);
    defer second.deinit(std.testing.allocator);
    try std.testing.expectEqual(wire.MsgType.pane_found, second.msgType());
    const second_resp = try second.readStruct(&client, pipe_fds[0], wire.PaneFound);
    try std.testing.expectEqual(@as(i32, 22), second_resp.pid);
    try std.testing.expectEqual(@as(usize, 0), client.pending_control_responses.items.len);
}

test "SesClient: sync pane cwd reader replays queued payload-bearing response" {
    const pipe_fds = try compat.pipe();
    defer compat.closeFd(pipe_fds[0]);
    defer compat.closeFd(pipe_fds[1]);

    const first_uuid = repeatUuid('a');
    const second_uuid = repeatUuid('b');
    const first_cwd = "/tmp/first";
    const second_cwd = "/tmp/second";
    const first_body = wire.PaneCwd{
        .uuid = first_uuid,
        .cwd_len = @intCast(first_cwd.len),
    };
    const second_body = wire.PaneCwd{
        .uuid = second_uuid,
        .cwd_len = @intCast(second_cwd.len),
    };

    try wire.writeControlWithTrailAndRequestId(pipe_fds[1], .get_pane_cwd, 20, std.mem.asBytes(&second_body), second_cwd);
    try wire.writeControlWithTrailAndRequestId(pipe_fds[1], .get_pane_cwd, 10, std.mem.asBytes(&first_body), first_cwd);

    var client = SesClient.init(std.testing.allocator, repeatUuid('s'), "test", false, null, null);
    defer client.deinit();

    var first = try client.readExpectedPaneCwdResponse(pipe_fds[0], first_uuid, 10);
    defer first.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(u8, &first_uuid, &first.uuid);
    try std.testing.expectEqualStrings(first_cwd, first.cwd);
    try std.testing.expectEqual(@as(usize, 1), client.pending_control_responses.items.len);

    var second = try client.readExpectedPaneCwdResponse(pipe_fds[0], second_uuid, 20);
    defer second.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(u8, &second_uuid, &second.uuid);
    try std.testing.expectEqualStrings(second_cwd, second.cwd);
    try std.testing.expectEqual(@as(usize, 0), client.pending_control_responses.items.len);
}

test "SesClient: replayable pushes are queued FIFO; non-replayable are skipped" {
    var client = SesClient.init(std.testing.allocator, repeatUuid('s'), "test", false, null, null);
    defer client.deinit();

    const fds = try compat.socketPair(posix.AF.UNIX, posix.SOCK.STREAM, 0);
    defer compat.closeFd(fds[0]);
    defer compat.closeFd(fds[1]);

    // A replayable notify push: payload staged on the socket, header passed in.
    const payload1 = "hello";
    _ = try compat.writeFd(fds[1], payload1);
    client.queuePendingPush(fds[0], .{
        .msg_type = @intFromEnum(wire.MsgType.notify),
        .request_id = 7,
        .payload_len = payload1.len,
    });

    const payload2 = "float!";
    _ = try compat.writeFd(fds[1], payload2);
    client.queuePendingPush(fds[0], .{
        .msg_type = @intFromEnum(wire.MsgType.float_request),
        .request_id = 8,
        .payload_len = payload2.len,
    });

    // A non-replayable response type is consumed (skipped), never queued.
    _ = try compat.writeFd(fds[1], "xxxx");
    client.queuePendingPush(fds[0], .{
        .msg_type = @intFromEnum(wire.MsgType.pong),
        .request_id = 9,
        .payload_len = 4,
    });

    // FIFO order with intact payloads and metadata.
    const p1 = client.popPendingPush().?;
    defer std.testing.allocator.free(p1.payload);
    try std.testing.expectEqual(@as(u16, @intFromEnum(wire.MsgType.notify)), p1.msg_type);
    try std.testing.expectEqual(@as(u32, 7), p1.request_id);
    try std.testing.expectEqualStrings(payload1, p1.payload);

    const p2 = client.popPendingPush().?;
    defer std.testing.allocator.free(p2.payload);
    try std.testing.expectEqual(@as(u16, @intFromEnum(wire.MsgType.float_request)), p2.msg_type);
    try std.testing.expectEqualStrings(payload2, p2.payload);

    try std.testing.expect(client.popPendingPush() == null);

    // The skipped pong bytes were consumed from the socket (next read would
    // block, not return stale bytes) — verified by the socket being drained.
    var probe: [8]u8 = undefined;
    @import("ipc.zig").setNonBlocking(fds[0]) catch {};
    try std.testing.expectError(error.WouldBlock, posix.read(fds[0], &probe));
}
