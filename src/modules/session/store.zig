const std = @import("std");
const posix = std.posix;
const core = @import("core");
const compat = core.compat;
const ses = @import("main.zig");
const session_model = core.session_model;

/// Pane state machine for session lifecycle management.
/// See /doc/code/hexa/SESSION_LIFECYCLE.md for complete documentation.
///
/// Valid transitions:
///   attached  -> detached, sticky, orphaned
///   detached  -> attached, orphaned
///   sticky    -> attached, orphaned
///   orphaned  -> attached, sticky
///
/// CRITICAL: Always use Pane.transitionState() to change states.
/// Never set pane.state directly - transitions are validated and logged.
pub const PaneState = enum {
    /// Active connection to MUX client. Pane receives input, sends output.
    attached,
    /// Part of a detached session (keepalive), waiting for reattachment.
    detached,
    /// Half-orphaned pane with sticky pwd+key, waiting for same-directory adoption.
    sticky,
    /// Fully orphaned pane, can be adopted by any MUX.
    orphaned,

    /// Validate state transition and return true if valid.
    /// Idempotent updates (same state) are always valid.
    /// Invalid transitions return false and are logged.
    pub fn isValidTransition(from: PaneState, to: PaneState) bool {
        if (from == to) return true;

        return switch (from) {
            .attached => switch (to) {
                .detached, .sticky, .orphaned => true,
                else => false,
            },
            .detached => switch (to) {
                .attached, .orphaned => true,
                else => false,
            },
            .sticky => switch (to) {
                .attached, .detached, .orphaned => true,
                else => false,
            },
            .orphaned => switch (to) {
                .attached, .detached, .sticky => true,
                else => false,
            },
        };
    }
};

/// Pane type - split or float.
pub const PaneType = enum {
    split,
    float,
};

/// Minimal pane structure - just what's needed to keep process alive.
pub const Pane = struct {
    uuid: [32]u8,
    name: ?[]const u8 = null,
    pod_pid: posix.pid_t,
    pod_socket_path: []const u8,
    child_pid: posix.pid_t,
    state: PaneState,

    pane_id: u16 = 0,
    pod_vt_fd: ?posix.fd_t = null,
    pod_ctl_fd: ?posix.fd_t = null,
    /// An anonymous file holding this pane's exported environment, rewritten by
    /// the shell integration at every prompt.
    ///
    /// The environment has to be PUSHED, not asked for: a shell running a
    /// foreground command is blocked in `waitpid` and cannot answer, and that
    /// is a common moment to open a float. `/proc/<pid>/environ` is the only
    /// thing readable unilaterally and it is the image as of `execve`, so it
    /// can never contain a later `export`.
    ///
    /// A memfd rather than the `/tmp/hexe-env-<uuid>` file it replaces: that
    /// path was world-readable under the usual umask, held the whole
    /// environment including tokens, and was never unlinked. This one has no
    /// name to open and dies with the pane.
    env_fd: ?posix.fd_t = null,
    needs_backlog_replay: bool = false,
    /// Backoff state for `needs_backlog_replay` retries.
    ///
    /// `connectPodVt` blocks the single-threaded event loop (connect + ack
    /// read). A pod that is alive but not accepting fails every attempt and
    /// keeps the flag set, so retrying it on every 1s cleanup tick froze the
    /// WHOLE daemon — every other session included — once per second, forever.
    /// Back off instead: the healthy first attempt is unaffected.
    backlog_replay_attempts: u8 = 0,
    backlog_replay_next_ms: i64 = 0,
    pending_resize: [12]u8 = undefined,
    pending_resize_len: u8 = 0,

    sticky_pwd: ?[]const u8,
    sticky_key: ?u8,
    sticky_session_name: ?[]const u8 = null,

    attached_to: ?usize,
    session_id: ?[16]u8,

    created_at: i64,
    orphaned_at: ?i64,

    is_float: bool = false,
    is_focused: bool = false,
    pane_type: PaneType = .split,
    created_from: ?[32]u8 = null,
    focused_from: ?[32]u8 = null,
    cursor_x: u16 = 0,
    cursor_y: u16 = 0,
    cursor_style: u8 = 0,
    cursor_visible: bool = true,
    alt_screen: bool = false,
    cols: u16 = 0,
    rows: u16 = 0,
    cwd: ?[]const u8 = null,
    fg_process: ?[]const u8 = null,
    fg_pid: ?i32 = null,
    /// How many programs are watching this pane's output, and whether the pane
    /// is refusing new ones. Reported by the pod, which owns the observer list;
    /// mirrored here so anything that can see a pane can see that it is shared.
    observers: u16 = 0,
    share_blocked: bool = false,
    layout_path: ?[]const u8 = null,
    last_cmd: ?[]const u8 = null,
    last_status: ?i32 = null,
    last_duration_ms: ?u64 = null,
    last_jobs: ?u16 = null,

    /// Palette namespaces parked for this pane (PLAN.md M4). Opaque here: the
    /// daemon stores and returns the bytes, and never interprets one.
    palette_blob: ?[]u8 = null,

    allocator: std.mem.Allocator,

    /// Request a pod VT reconnect + backlog replay, clearing any retry backoff.
    ///
    /// Always use this instead of setting `needs_backlog_replay` directly: a
    /// stale backoff left by earlier failures would otherwise delay a fresh
    /// attach by up to the maximum backoff interval.
    pub fn requestBacklogReplay(self: *Pane) void {
        self.needs_backlog_replay = true;
        self.backlog_replay_attempts = 0;
        self.backlog_replay_next_ms = 0;
    }

    pub fn transitionState(self: *Pane, new_state: PaneState, reason: []const u8) bool {
        const old_state = self.state;

        if (!PaneState.isValidTransition(old_state, new_state)) {
            ses.debugLog("INVALID state transition: {s} -> {s} (reason: {s}) uuid={s}", .{
                @tagName(old_state),
                @tagName(new_state),
                reason,
                self.uuid[0..8],
            });
            return false;
        }

        if (old_state != new_state) {
            ses.debugLog("state transition: {s} -> {s} (reason: {s}) uuid={s}", .{
                @tagName(old_state),
                @tagName(new_state),
                reason,
                self.uuid[0..8],
            });
        }

        self.state = new_state;
        if (new_state == .orphaned and old_state != .orphaned) {
            self.orphaned_at = compat.timestamp();
        }

        return true;
    }

    pub fn deinit(self: *Pane) void {
        // Closed here rather than beside the pod descriptors: SES is the only
        // owner of this one, so every path that drops a pane drops it too.
        if (self.env_fd) |fd| {
            compat.closeFd(fd);
            self.env_fd = null;
        }
        if (self.name) |n| self.allocator.free(n);
        self.allocator.free(self.pod_socket_path);
        if (self.sticky_pwd) |pwd| self.allocator.free(pwd);
        if (self.sticky_session_name) |ssn| self.allocator.free(ssn);
        if (self.cwd) |c| self.allocator.free(c);
        if (self.fg_process) |p| self.allocator.free(p);
        if (self.layout_path) |path| self.allocator.free(path);
        if (self.last_cmd) |c| self.allocator.free(c);
        if (self.palette_blob) |b| self.allocator.free(b);
    }

    var proc_cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    var proc_comm_buf: [128]u8 = undefined;
    var proc_stat_buf: [512]u8 = undefined;
    var proc_tty_buf: [std.fs.max_path_bytes]u8 = undefined;

    pub fn getProcCwd(self: *const Pane) ?[]const u8 {
        if (self.child_pid == 0) return null;

        var path_buf: [64]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "/proc/{d}/cwd", .{self.child_pid}) catch |err| {
            core.logging.logError("ses", "failed to format pane cwd path", err);
            return null;
        };
        const link = compat.readlinkPath(path, &proc_cwd_buf) catch |err| {
            if (err != error.FileNotFound) {
                core.logging.logError("ses", "failed to read pane cwd link", err);
            }
            return null;
        };
        return link;
    }

    fn parseNulSeparatedEnv(allocator: std.mem.Allocator, data: []const u8) ?[]const []const u8 {
        if (data.len == 0) return null;

        var count: usize = 0;
        for (data) |b| {
            if (b == 0) count += 1;
        }
        if (data[data.len - 1] != 0) count += 1;

        const entries = allocator.alloc([]const u8, count) catch |err| {
            core.logging.logError("ses", "failed to allocate environment entry list", err);
            return null;
        };
        errdefer allocator.free(entries);

        var idx: usize = 0;
        var start: usize = 0;
        for (data, 0..) |b, i| {
            if (b != 0) continue;
            if (i > start) {
                entries[idx] = allocator.dupe(u8, data[start..i]) catch |err| {
                    core.logging.logError("ses", "failed to copy environment entry", err);
                    for (entries[0..idx]) |e| allocator.free(e);
                    allocator.free(entries);
                    return null;
                };
                idx += 1;
            }
            start = i + 1;
        }

        if (start < data.len) {
            entries[idx] = allocator.dupe(u8, data[start..]) catch |err| {
                core.logging.logError("ses", "failed to copy trailing environment entry", err);
                for (entries[0..idx]) |e| allocator.free(e);
                allocator.free(entries);
                return null;
            };
            idx += 1;
        }

        if (idx == 0) {
            allocator.free(entries);
            return null;
        }

        if (idx < count) {
            const shrunk = allocator.realloc(entries, idx) catch |err| {
                core.logging.logError("ses", "failed to shrink environment entry list", err);
                return entries[0..idx];
            };
            return shrunk;
        }
        return entries;
    }

    /// The environment the pane's shell last published.
    ///
    /// `pread`, so this never disturbs any offset the shell is using, and the
    /// shell need not be responsive: it wrote at its last prompt and SES reads
    /// whenever it likes. That is the whole point — a shell blocked in
    /// `waitpid` cannot answer a question, and opening a float during a build
    /// is exactly when this gets asked.
    fn preadFd(fd: posix.fd_t, buf: []u8, offset: u64) !usize {
        while (true) {
            const rc = std.c.pread(fd, buf.ptr, buf.len, @intCast(offset));
            if (rc >= 0) return @intCast(rc);
            switch (compat.errnoFromRet(rc)) {
                .INTR => continue,
                .AGAIN => return error.WouldBlock,
                .IO => return error.InputOutput,
                else => return error.Unexpected,
            }
        }
    }

    fn getPublishedEnviron(self: *const Pane, allocator: std.mem.Allocator) ?[]const []const u8 {
        const fd = self.env_fd orelse return null;

        const size = blk: {
            const st = compat.fstat(fd) catch |err| {
                core.logging.logError("ses", "failed to stat pane env descriptor", err);
                return null;
            };
            break :blk @as(usize, @intCast(st.size));
        };
        if (size == 0) return null;

        const max_size: usize = 1024 * 1024;
        const data = allocator.alloc(u8, @min(size, max_size)) catch return null;
        defer allocator.free(data);

        var off: usize = 0;
        while (off < data.len) {
            const n = preadFd(fd, data[off..], off) catch |err| {
                core.logging.logError("ses", "failed to read pane environment", err);
                return null;
            };
            if (n == 0) break;
            off += n;
        }
        if (off == 0) return null;

        return parseNulSeparatedEnv(allocator, data[0..off]);
    }

    pub fn getProcEnviron(self: *const Pane, allocator: std.mem.Allocator) ?[]const []const u8 {
        // What the shell published, first. `/proc/<pid>/environ` is the image
        // as of `execve` and can never contain a later `export`, so it is the
        // fallback for a pane whose shell has no integration loaded -- stale,
        // but present, which beats no environment at all.
        if (self.getPublishedEnviron(allocator)) |published| return published;
        if (self.child_pid == 0) return null;

        var path_buf: [64]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "/proc/{d}/environ", .{self.child_pid}) catch |err| {
            core.logging.logError("ses", "failed to format process environ path", err);
            return null;
        };
        const max_size: usize = 128 * 1024;
        const data = compat.readFileAlloc(allocator, path, max_size) catch |err| {
            if (err != error.FileNotFound) {
                core.logging.logError("ses", "failed to read process environ", err);
            }
            return null;
        };
        defer allocator.free(data);

        return parseNulSeparatedEnv(allocator, data);
    }

    fn readProcComm(self: *const Pane, pid: i32) ?[]const u8 {
        _ = self;
        if (pid <= 0) return null;

        var path_buf: [64]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "/proc/{d}/comm", .{pid}) catch |err| {
            core.logging.logError("ses", "failed to format process comm path", err);
            return null;
        };
        const file = compat.openFile(path, .{}) catch |err| {
            if (err != error.FileNotFound) {
                core.logging.logError("ses", "failed to open process comm", err);
            }
            return null;
        };
        defer file.close(compat.io());

        const len = compat.fileRead(file, &proc_comm_buf) catch |err| {
            core.logging.logError("ses", "failed to read process comm", err);
            return null;
        };
        if (len == 0) return null;
        const end = if (proc_comm_buf[len - 1] == '\n') len - 1 else len;
        return proc_comm_buf[0..end];
    }

    pub fn getProcProcessName(self: *const Pane) ?[]const u8 {
        if (self.child_pid == 0) return null;
        return self.readProcComm(@intCast(self.child_pid));
    }

    pub fn getProcForegroundPid(self: *const Pane) ?i32 {
        if (self.child_pid == 0) return null;

        var path_buf: [64]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "/proc/{d}/stat", .{self.child_pid}) catch |err| {
            core.logging.logError("ses", "failed to format process stat path", err);
            return null;
        };
        const file = compat.openFile(path, .{}) catch |err| {
            if (err != error.FileNotFound) {
                core.logging.logError("ses", "failed to open process stat", err);
            }
            return null;
        };
        defer file.close(compat.io());

        const len = compat.fileRead(file, &proc_stat_buf) catch |err| {
            core.logging.logError("ses", "failed to read process stat", err);
            return null;
        };
        if (len == 0) return null;
        const stat = proc_stat_buf[0..len];

        const right_paren = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return null;
        if (right_paren + 2 >= stat.len) return null;
        const rest = stat[right_paren + 2 ..];

        var it = std.mem.tokenizeScalar(u8, rest, ' ');
        var idx: usize = 0;
        while (it.next()) |tok| {
            idx += 1;
            if (idx == 6) {
                const tpgid = std.fmt.parseInt(i32, tok, 10) catch |err| {
                    core.logging.logError("ses", "failed to parse process foreground pid", err);
                    return null;
                };
                if (tpgid <= 0) return null;
                return tpgid;
            }
        }

        return null;
    }

    pub fn getProcForegroundProcess(self: *const Pane) ?struct { name: []const u8, pid: i32 } {
        const fg_pid = self.getProcForegroundPid() orelse return null;
        const name = self.readProcComm(fg_pid) orelse return null;
        return .{ .name = name, .pid = fg_pid };
    }

    pub fn getProcTty(self: *const Pane) ?[]const u8 {
        if (self.child_pid == 0) return null;

        var path_buf: [64]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "/proc/{d}/fd/0", .{self.child_pid}) catch |err| {
            core.logging.logError("ses", "failed to format process tty path", err);
            return null;
        };
        const link = compat.readlinkPath(path, &proc_tty_buf) catch |err| {
            if (err != error.FileNotFound) {
                core.logging.logError("ses", "failed to read process tty link", err);
            }
            return null;
        };
        return link;
    }
};

/// Client connection state.
pub const Client = struct {
    id: usize,
    fd: posix.fd_t,
    pane_uuids: std.ArrayList([32]u8),
    allocator: std.mem.Allocator,

    keepalive: bool,
    session_id: ?[16]u8,
    pending_reattach_session_id: ?[16]u8,
    /// When pending_reattach_session_id was set. The reattach float-steal
    /// privilege is time-boxed on this: the flag itself must survive until
    /// commit (client removal uses it to restore panes to the detached
    /// session), but the right to rip floats out of live muxes must not
    /// outlive the reattach flow if the commit register never arrives.
    pending_reattach_started_at: i64 = 0,
    session_name: ?[]const u8,
    base_root: ?[]const u8,
    /// The registering frontend's environment, NUL-separated, used as the base
    /// environment for panes this session spawns. Null falls back to SES's own
    /// environ (see `wire.FrontendRegister`).
    session_env: ?[]const u8 = null,
    session_snapshot: ?session_model.SessionSnapshot,
    frontend_kind: u8 = 0,
    transport_kind: u8 = 0,
    capability_flags: u32 = 0,

    mux_ctl_fd: ?posix.fd_t = null,
    mux_vt_fd: ?posix.fd_t = null,

    pub fn init(allocator: std.mem.Allocator, id: usize, fd: posix.fd_t) Client {
        return .{
            .id = id,
            .fd = fd,
            .pane_uuids = .empty,
            .allocator = allocator,
            .keepalive = true,
            .session_id = null,
            .pending_reattach_session_id = null,
            .session_name = null,
            .base_root = null,
            .session_snapshot = null,
        };
    }

    pub fn deinit(self: *Client) void {
        self.pane_uuids.deinit(self.allocator);
        if (self.session_name) |name| self.allocator.free(name);
        if (self.base_root) |root| self.allocator.free(root);
        if (self.session_env) |env| self.allocator.free(env);
        if (self.session_snapshot) |*snapshot| snapshot.deinit();
    }

    pub fn appendUuid(self: *Client, uuid: [32]u8) !void {
        for (self.pane_uuids.items) |existing| {
            if (std.mem.eql(u8, &existing, &uuid)) return;
        }
        try self.pane_uuids.append(self.allocator, uuid);
    }

    pub fn updateSessionSnapshot(self: *Client, snapshot: session_model.SessionSnapshot) void {
        if (self.session_snapshot) |*old| old.deinit();
        self.session_snapshot = snapshot;
    }

    pub fn snapshotOwnsPane(self: *const Client, uuid: [32]u8) bool {
        const snap = &(self.session_snapshot orelse return true);
        return snap.panes.contains(uuid);
    }

    pub fn snapshotOwnsTab(self: *const Client, tab_uuid: [32]u8) bool {
        const snap = &(self.session_snapshot orelse return true);
        for (snap.tabs.items) |*tab| {
            if (std.mem.eql(u8, &tab.uuid, &tab_uuid)) return true;
        }
        return false;
    }
};

/// One owned outbound frame (pod_protocol header + payload) awaiting delivery
/// to a POD VT socket. `written` tracks partial non-blocking writes.
pub const PodVtFrame = struct {
    /// Backing buffer, which may be LONGER than the frame (see FramePool).
    bytes: []u8,
    /// Logical frame length. Always use this, never `bytes.len`.
    len: usize,
    written: usize = 0,
};

/// Bounded outbound queue for the MUX→POD (input) VT direction, keyed by
/// pod_vt_fd. Mirrors the POD→MUX `MuxVtQueue` in server.zig so a wedged POD
/// (child not draining its VT input) can never block the SES event loop on a
/// synchronous write. Input frames are lossless — never coalesced or dropped
/// individually; on overflow the whole POD VT connection is dropped instead.
/// Owned by the store (not the server) so it can be freed at every fd-close
/// site through `noteClosedFd`, which prevents a reused fd number from
/// inheriting a previous connection's stale input bytes.
pub const PodVtQueue = struct {
    frames: std.ArrayList(PodVtFrame) = .empty,
    bytes: usize = 0,
    head: usize = 0,

    pub fn pendingLen(self: *const PodVtQueue) usize {
        if (self.head >= self.frames.items.len) return 0;
        return self.frames.items.len - self.head;
    }

    pub fn compactConsumed(self: *PodVtQueue) void {
        if (self.head == 0) return;
        if (self.head >= self.frames.items.len) {
            self.frames.clearRetainingCapacity();
            self.head = 0;
            return;
        }
        if (self.head < 64 and self.head * 2 < self.frames.items.len) return;

        const remaining = self.frames.items.len - self.head;
        std.mem.copyForwards(
            PodVtFrame,
            self.frames.items[0..remaining],
            self.frames.items[self.head..],
        );
        self.frames.shrinkRetainingCapacity(remaining);
        self.head = 0;
    }

    pub fn deinit(self: *PodVtQueue, allocator: std.mem.Allocator) void {
        // Frames before `head` were freed as they finished writing; only
        // `head..len` still own their bytes.
        var i: usize = self.head;
        while (i < self.frames.items.len) : (i += 1) {
            allocator.free(self.frames.items[i].bytes);
        }
        self.frames.deinit(allocator);
        self.* = .{};
    }
};

fn closeUniqueFd(fd: posix.fd_t, closed: *[3]posix.fd_t, closed_count: *usize) void {
    for (closed[0..closed_count.*]) |existing| {
        if (existing == fd) return;
    }
    compat.closeSocketFd(fd);
    closed[closed_count.*] = fd;
    closed_count.* += 1;
}

pub fn closeClientFds(store: *SessionStore, client: *Client) void {
    var closed: [3]posix.fd_t = undefined;
    var closed_count: usize = 0;

    if (client.mux_ctl_fd) |fd| {
        closeUniqueFd(fd, &closed, &closed_count);
        store.noteClosedFd(fd);
        client.mux_ctl_fd = null;
    }
    if (client.mux_vt_fd) |fd| {
        closeUniqueFd(fd, &closed, &closed_count);
        store.noteClosedFd(fd);
        client.mux_vt_fd = null;
    }
}

/// Detached session info (for listing).
pub const DetachedSession = struct {
    session_id: [16]u8,
    session_name: []const u8,
    base_root: []const u8,
    pane_count: usize,
};

/// Detached session state stored in SES canonical form.
pub const DetachedSessionState = struct {
    session_id: [16]u8,
    session_snapshot: session_model.SessionSnapshot,
    pane_uuids: [][32]u8,
    detached_at: i64,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *DetachedSessionState) void {
        self.session_snapshot.deinit();
        self.allocator.free(self.pane_uuids);
    }
};

/// Canonical session graph: panes, clients, detached sessions, plus the
/// pane-id <-> pod VT fd routing maps.
pub const SessionStore = struct {
    allocator: std.mem.Allocator,
    panes: std.AutoHashMap([32]u8, Pane),
    clients: std.ArrayList(Client),
    detached_sessions: std.AutoHashMap([16]u8, DetachedSessionState),
    next_client_id: usize = 1,
    orphan_timeout_hours: u32 = 24,
    detached_session_ttl_hours: u32 = 168,
    dirty: bool = false,
    next_pane_id: u16 = 1,
    pane_id_to_pod_vt: std.AutoHashMap(u16, posix.fd_t),
    pod_vt_to_pane_id: std.AutoHashMap(posix.fd_t, u16),
    pane_id_to_uuid: std.AutoHashMap(u16, [32]u8),
    /// MUX→POD (input) outbound write queues, keyed by pod_vt_fd. Populated by
    /// the server's VT router; freed here at every fd-close site via
    /// `noteClosedFd`. See `PodVtQueue`.
    pod_vt_queues: std.AutoHashMap(posix.fd_t, PodVtQueue),
    /// fds closed directly (client removal, killPane, detach) in the last two
    /// event-loop iterations. The server's pending-close queues consult this
    /// before their own posix.close: an fd number already released here may
    /// have been reused by a brand-new connection, and closing it again would
    /// tear that connection down (or trip the EBADF safety check). Two
    /// generations because a watcher error CQE for a directly-closed fd can
    /// surface one full loop iteration after the close.
    /// Set once next_pane_id has wrapped, after which allocPaneId must check
    /// for collisions with live panes.
    pane_ids_wrapped: bool = false,
    closed_fds_cur: std.AutoHashMap(posix.fd_t, void),
    closed_fds_prev: std.AutoHashMap(posix.fd_t, void),

    pub fn init(allocator: std.mem.Allocator) SessionStore {
        return .{
            .allocator = allocator,
            .panes = std.AutoHashMap([32]u8, Pane).init(allocator),
            .clients = .empty,
            .detached_sessions = std.AutoHashMap([16]u8, DetachedSessionState).init(allocator),
            .pane_id_to_pod_vt = std.AutoHashMap(u16, posix.fd_t).init(allocator),
            .pod_vt_to_pane_id = std.AutoHashMap(posix.fd_t, u16).init(allocator),
            .pane_id_to_uuid = std.AutoHashMap(u16, [32]u8).init(allocator),
            .pod_vt_queues = std.AutoHashMap(posix.fd_t, PodVtQueue).init(allocator),
            .closed_fds_cur = std.AutoHashMap(posix.fd_t, void).init(allocator),
            .closed_fds_prev = std.AutoHashMap(posix.fd_t, void).init(allocator),
        };
    }

    /// Pre-size the closed-fd log so `noteClosedFd` cannot fail to allocate.
    ///
    /// That log is the ONLY thing stopping the pending-close processors from
    /// `posix.close`-ing an fd number that was already closed and reused by a
    /// brand-new connection -- the failure the comments around it describe in
    /// detail. Swallowing a failed `put` therefore re-enabled exactly the
    /// double-close it exists to prevent, silently tearing down a live client.
    /// Reserved generously: it holds at most two event-loop generations of
    /// closes, and reserving is far cheaper than the failure it rules out.
    pub fn reserveClosedFdLog(self: *SessionStore) void {
        const capacity: u32 = @intCast(core.constants.Limits.max_clients * 8);
        self.closed_fds_cur.ensureTotalCapacity(capacity) catch |err| {
            core.logging.logError("ses", "failed to reserve closed-fd log", err);
        };
        self.closed_fds_prev.ensureTotalCapacity(capacity) catch |err| {
            core.logging.logError("ses", "failed to reserve closed-fd log", err);
        };
    }

    pub fn noteClosedFd(self: *SessionStore, fd: posix.fd_t) void {
        // Capacity is reserved up front (see reserveClosedFdLog), so this
        // should never fail. If it somehow does, say so loudly: the next
        // pending-close pass may now close an fd number that a new connection
        // already owns.
        self.closed_fds_cur.put(fd, {}) catch |err| {
            core.logging.warn(
                "ses",
                "closed-fd log insert FAILED for fd={d} ({s}); a reused fd number may now be double-closed",
                .{ fd, @errorName(err) },
            );
        };
        // Free any pending MUX→POD input queue for this fd before its number can
        // be reused by a new connection (which would otherwise inherit stale
        // input bytes). Harmless no-op for non-pod-vt fds.
        if (self.pod_vt_queues.fetchRemove(fd)) |entry| {
            var queue = entry.value;
            queue.deinit(self.allocator);
        }
    }

    pub fn closedFdNoted(self: *const SessionStore, fd: posix.fd_t) bool {
        return self.closed_fds_cur.contains(fd) or self.closed_fds_prev.contains(fd);
    }

    /// Age the log by one event-loop iteration: notes survive exactly two
    /// pending-close processing rounds, then stop shielding the fd number.
    pub fn rotateClosedFdLog(self: *SessionStore) void {
        std.mem.swap(std.AutoHashMap(posix.fd_t, void), &self.closed_fds_cur, &self.closed_fds_prev);
        // clearRetainingCapacity, not clearAndFree: the reservation from
        // reserveClosedFdLog is what makes noteClosedFd infallible.
        self.closed_fds_cur.clearRetainingCapacity();
    }

    pub fn deinit(self: *SessionStore) void {
        var pane_iter = self.panes.valueIterator();
        while (pane_iter.next()) |pane| {
            var p = pane;
            if (p.pod_vt_fd) |fd| compat.closeSocketFd(fd);
            if (p.pod_ctl_fd) |fd| compat.closeSocketFd(fd);
            p.deinit();
        }
        self.panes.deinit();

        var sess_iter = self.detached_sessions.valueIterator();
        while (sess_iter.next()) |sess| {
            var s = sess;
            s.deinit();
        }
        self.detached_sessions.deinit();

        for (self.clients.items) |*client| {
            closeClientFds(self, client);
            client.deinit();
        }
        self.clients.deinit(self.allocator);

        self.pane_id_to_pod_vt.deinit();
        self.pod_vt_to_pane_id.deinit();
        self.pane_id_to_uuid.deinit();
        var pod_queue_it = self.pod_vt_queues.valueIterator();
        while (pod_queue_it.next()) |queue| queue.deinit(self.allocator);
        self.pod_vt_queues.deinit();
        self.closed_fds_cur.deinit();
        self.closed_fds_prev.deinit();
    }

    /// Allocate a routing id that no live pane already holds.
    ///
    /// `pane_id` is the key for pane_id_to_pod_vt / pod_vt_to_pane_id /
    /// pane_id_to_uuid. The counter is a u16 that wraps to 1, and it used to
    /// hand the wrapped value out unconditionally — so after 65535 pane
    /// creations in one daemon lifetime (very reachable for a multiplexer
    /// opening and closing per-CWD floats over weeks) a new pane aliased a live
    /// pane's routes: connectPodVt would overwrite them, and killing either
    /// pane would tear down the other's routing.
    ///
    /// Before the first wrap the counter is strictly monotonic, so the common
    /// path stays a plain increment with no scan.
    pub fn allocPaneId(self: *SessionStore) u16 {
        var attempts: usize = 0;
        while (attempts <= std.math.maxInt(u16)) : (attempts += 1) {
            const id = self.next_pane_id;
            self.next_pane_id +%= 1;
            if (self.next_pane_id == 0) {
                self.next_pane_id = 1;
                self.pane_ids_wrapped = true;
            }
            if (!self.pane_ids_wrapped) return id;
            if (!self.paneIdInUse(id)) return id;
        }
        // Every id is live (65535 concurrent panes). Nothing better to do than
        // hand one back; the caller is far past any sane resource limit.
        core.logging.warn("ses", "pane id space exhausted; reusing {d}", .{self.next_pane_id});
        return self.next_pane_id;
    }

    fn paneIdInUse(self: *const SessionStore, id: u16) bool {
        if (self.pane_id_to_pod_vt.contains(id)) return true;
        var it = self.panes.valueIterator();
        while (it.next()) |pane| {
            if (pane.pane_id == id) return true;
        }
        return false;
    }

    pub fn markDirty(self: *SessionStore) void {
        self.dirty = true;
    }
};
