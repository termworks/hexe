const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;

const core = @import("core");
const compat = core.compat;

/// Verify connecting peer has same UID as current process (security check).
/// Thin wrapper around `core.ipc.verifyPeerUid` that preserves the debug log.
fn verifyPeerCredentials(fd: posix.fd_t) bool {
    if (core.ipc.verifyPeerUid(fd)) return true;
    debugLog("peer uid mismatch on fd={d}, rejecting", .{fd});
    return false;
}
const pod_protocol = core.pod_protocol;
const pod_meta = core.pod_meta;
const wire = core.wire;
const input_dedup_mod = @import("input_dedup.zig");
const xev = @import("xev").Dynamic;
const PodUplink = @import("uplink.zig").PodUplink;
const buffering = @import("buffering.zig");
const Osc7Scanner = buffering.Osc7Scanner;

const POD_CTL_IO_TIMEOUT_MS: i32 = 2000;

/// How long a peer may take to deliver its 2-byte handshake before the pod
/// reaps the connection. Generous — the cost of a slow peer is now latency for
/// that peer alone, not a frozen pod.
const POD_HANDSHAKE_TIMEOUT_MS: i64 = 5000;

/// Kind of one-shot request a pending connection is delivering.
const PendingRequestKind = enum { shp, aux_input };

/// Largest request body the pod will buffer for a one-shot connection. Matches
/// the stack buffers the inline handlers used before they were deferred.
const POD_REQUEST_BUF_LEN: usize = 64 * 1024;

/// Payload length of a wire.ControlHeader, for the SHP request reader.
fn shpPayloadLen(hdr: []const u8) u32 {
    const parsed = std.mem.bytesToValue(wire.ControlHeader, hdr[0..@sizeOf(wire.ControlHeader)]);
    return parsed.payload_len;
}

/// Payload length of a 5-byte pod_protocol frame header (big-endian u32).
fn auxPayloadLen(hdr: []const u8) u32 {
    return std.mem.readInt(u32, hdr[1..5], .big);
}

/// A one-shot request connection whose body has not fully arrived yet.
///
/// SHP did THREE bounded blocking reads (~6s) and aux input two, all inside the
/// accept callback that drains the entire listen backlog — so a handful of
/// silent connections wedged the pod, and the user's shell with it, for a
/// minute and a half (PLAN.md C-4). The body is now read resumably.
const PendingPodRequest = struct {
    fd: posix.fd_t,
    kind: PendingRequestKind,
    reader: core.StreamReader,
    started_ms: i64,
};

/// A connection accepted but whose handshake has not fully arrived yet.
///
/// The pod used to read this preamble with a BLOCKING bounded read inside the
/// accept callback, and that callback drains the whole listen backlog in a
/// loop. Any local process could therefore connect, send nothing, and freeze
/// the pod — and with it the user's shell — for the timeout, once per queued
/// connection (PLAN.md C-4). Now the read is attempted inline (so a
/// well-behaved peer pays nothing) and anything incomplete moves here, drained
/// from the periodic tick.
const PendingPodHandshake = struct {
    fd: posix.fd_t,
    buf: [2]u8 = undefined,
    got: usize = 0,
    started_ms: i64,
};

var pod_debug: bool = false;

inline fn debugLog(comptime fmt: []const u8, args: anytype) void {
    if (!pod_debug) return;
    core.logging.debugWithSource("pod", fmt, args, @src());
}

/// Stall budget for writes to the SES VT uplink. The uplink fd is
/// non-blocking: a SES that stops draining (stopped, swapping, wedged) makes
/// a blocking write freeze this pod's event loop — and the user's shell —
/// forever. Output is appended to the backlog ring BEFORE the uplink write,
/// so on timeout the connection is dropped and SES heals via backlog replay.
const CLIENT_WRITE_TIMEOUT_MS: i32 = 2_000;
const CLIENT_WRITE_BUF_MAX: usize = 32 * 1024 * 1024;
const CLIENT_STALL_TIMEOUT_MS: i64 = 10_000;


/// A pod serves ONE pane, so both of these are generous. Neither list was
/// bounded: SES counts its half-open connections against `max_connections`,
/// but the pod accepted without limit, and every observer additionally costs a
/// full backlog dump at attach plus a write per broadcast.
const MAX_PENDING_HANDSHAKES: usize = 64;
const MAX_OBSERVERS: usize = 8;

/// Budget for the share control channel's one-byte request and its reply. Much
/// shorter than the client write timeout because this runs inline on the event
/// loop: the pod must never stop draining the PTY, so a caller that connects
/// and then goes quiet gets dropped long before the shell notices.
const SHARE_CTL_TIMEOUT_MS: i32 = 250;

/// mux→pod INPUT frames from the SES main client carry a 16-byte
/// `[epoch:u64][seq:u64]` (little-endian) prefix for exactly-once dedup across a
/// frontend VT reconnect. Must match vt_write_queue.INPUT_SEQ_PREFIX_LEN.
const INPUT_SEQ_PREFIX_LEN: usize = 16;

fn setNonBlocking(fd: posix.fd_t) void {
    core.ipc.setNonBlocking(fd) catch |err| {
        debugLog("setNonBlocking: failed for fd={d}: {s}", .{ fd, @errorName(err) });
    };
}

pub const PodArgs = struct {
    daemon: bool = true,
    uuid: []const u8,
    name: ?[]const u8 = null,
    socket_path: []const u8,
    shell: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    labels: ?[]const u8 = null,
    write_meta: bool = true,
    write_alias: bool = false,
    log_level: ?core.logging.Level = null,
    log_file: ?[]const u8 = null,
    /// When true, print a single JSON line on stdout once ready.
    emit_ready: bool = false,
};

/// Run a per-pane pod process.
///
/// In normal operation pods are launched by `hexe-ses`.
pub fn run(args: PodArgs) !void {
    // Ignore SIGPIPE so writes to disconnected mux sockets return EPIPE
    // instead of killing the pod process. This is critical for surviving
    // mux detach (terminal close) while the shell is producing output.
    const sigpipe_action = std.os.linux.Sigaction{
        .handler = .{ .handler = std.os.linux.SIG.IGN },
        .mask = std.os.linux.sigemptyset(),
        .flags = 0,
    };
    _ = std.os.linux.sigaction(posix.SIG.PIPE, &sigpipe_action, null);

    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    if (args.uuid.len != 32) return error.InvalidUuid;

    const sh = args.shell orelse (compat.getenv("HEXE_SHELL") orelse compat.getenv("SHELL") orelse "/bin/sh");
    // Use page_allocator for log path since it must survive daemonization
    const log_path: ?[]const u8 = if (args.log_file) |path|
        (if (path.len > 0) path else null)
    else if (args.log_level != null)
        (core.ipc.getLogPath(std.heap.page_allocator) catch |err| blk: {
            core.logging.logError("pod", "failed to resolve default log path", err);
            break :blk null;
        })
    else
        null;

    if (args.daemon) {
        try daemonize(log_path);
    } else if (log_path) |path| {
        redirectStderrToLog(path);
    }

    const effective_level = core.logging.effectiveLevel(args.log_level, args.log_file);
    core.logging.setLogLevel(effective_level);

    // Best-effort: name this process for `ps` discovery.
    setProcessName(args.name);

    var pod = try Pod.init(allocator, args.uuid, args.socket_path, sh, args.cwd, args.name);
    defer pod.deinit();

    // Best-effort: write grep-friendly .meta sidecar for discovery.
    const created_at: i64 = compat.timestamp();
    if (args.write_meta) {
        writePodMetaSidecar(allocator, args.uuid, args.name, args.cwd, args.labels, compat.getpid(), pod.pty.child_pid, created_at) catch |e| {
            core.logging.logError("pod", "writePodMetaSidecar failed", e);
        };
    }

    var created_alias_path: ?[]const u8 = null;
    defer if (created_alias_path) |p| allocator.free(p);

    // Optional: create alias symlink pod@<name>.sock -> pod-<uuid>.sock
    if (args.write_alias and args.name != null and args.name.?.len > 0) {
        created_alias_path = createAliasSymlink(allocator, args.name.?, args.socket_path) catch |err| blk: {
            core.logging.logError("pod", "failed to create pod alias symlink", err);
            break :blk null;
        };
    }

    pod_debug = core.logging.levelEnablesDebug(effective_level);
    debugLog("started uuid={s} socket={s} name={s}", .{ args.uuid[0..@min(args.uuid.len, 8)], args.socket_path, args.name orelse "(none)" });
    debugLog("daemon={} level={s} logfile={s}", .{
        args.daemon,
        if (args.log_level) |level| @tagName(level) else "off",
        log_path orelse "(none)",
    });

    if (args.emit_ready) {
        // IMPORTANT: write handshake to stdout (ses reads stdout).
        var msg_buf: [256]u8 = undefined;
        const msg = try std.fmt.bufPrint(&msg_buf, "{{\"type\":\"pod_ready\",\"uuid\":\"{s}\",\"pid\":{d}}}\n", .{ args.uuid, pod.pty.child_pid });
        try compat.stdoutWriteAll(msg);
    }

    try pod.run(.{ .write_meta = args.write_meta, .created_at = created_at, .name = args.name, .labels = args.labels });

    // Best-effort cleanup on exit.
    if (args.write_meta) {
        deletePodMetaSidecar(allocator, args.uuid) catch |e| {
            core.logging.logError("pod", "deletePodMetaSidecar failed", e);
        };
    }
    if (created_alias_path) |p| {
        compat.deleteFile(p) catch |err| {
            if (err != error.FileNotFound) debugLog("cleanupMetaForUuid: delete alias failed for '{s}': {s}", .{ p, @errorName(err) });
        };
    }
}

fn setProcessName(name: ?[]const u8) void {
    if (name == null or name.?.len == 0) return;

    // Linux prctl(PR_SET_NAME) sets the comm field, max 15 bytes + NUL.
    // Best-effort: ignore errors / non-linux.
    const builtin = @import("builtin");
    if (builtin.os.tag != .linux) return;

    var buf: [16]u8 = @splat(0);
    // Prefix helps scanning; keep ASCII and short.
    const prefix = "hexe-pod:";
    var i: usize = 0;
    while (i < prefix.len and i < buf.len - 1) : (i += 1) {
        buf[i] = prefix[i];
    }
    const raw = name.?;
    for (raw) |ch| {
        if (i >= buf.len - 1) break;
        const ok = (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or ch == '_' or ch == '-' or ch == '.';
        buf[i] = if (ok) ch else '_';
        i += 1;
    }
    buf[i] = 0;
    _ = linux.prctl(@intFromEnum(linux.PR.SET_NAME), @intFromPtr(&buf), 0, 0, 0);
}

fn writePodMetaSidecar(
    allocator: std.mem.Allocator,
    uuid: []const u8,
    name: ?[]const u8,
    cwd: ?[]const u8,
    labels: ?[]const u8,
    pod_pid: std.posix.pid_t,
    child_pid: std.posix.pid_t,
    created_at: i64,
) !void {
    // Detect shell type from /proc/<child_pid>/comm
    const shell = detectShell(child_pid);

    var meta = try pod_meta.PodMeta.init(
        allocator,
        uuid,
        name,
        pod_pid,
        child_pid,
        cwd,
        shell,
        false,
        labels,
        created_at,
    );
    defer meta.deinit();

    const path = try meta.metaPath(allocator);
    defer allocator.free(path);

    const dir = std.fs.path.dirname(path) orelse return;
    compat.makePath(dir) catch |err| {
        debugLog("writePodMetaSidecar: makePath failed for '{s}': {s}", .{ dir, @errorName(err) });
        return;
    };

    const line = try meta.formatMetaLine(allocator);
    defer allocator.free(line);

    // Write to a temp file then atomically rename into place. Truncating the
    // real path in place let a discovery scan (`hexe pod ls`) read an empty or
    // half-written file and drop this pane from listings; rename is atomic on
    // the same filesystem, so readers only ever see the old or the new file.
    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.tmp", .{path});
    defer allocator.free(tmp_path);

    {
        var f = try compat.createFile(tmp_path, .{ .truncate = true, .permissions = .fromMode(0o600) });
        errdefer compat.deleteFile(tmp_path) catch {};
        defer f.close(compat.io());
        try compat.fileWriteAll(f, line);
        try compat.fileWriteAll(f, "\n");
    }
    errdefer compat.deleteFile(tmp_path) catch {};
    try compat.renamePath(tmp_path, path);
}

fn detectShell(child_pid: posix.pid_t) ?[]const u8 {
    if (child_pid <= 0) return null;

    var comm_path_buf: [64]u8 = undefined;
    const comm_path = std.fmt.bufPrint(&comm_path_buf, "/proc/{d}/comm", .{child_pid}) catch |err| {
        debugLog("detectShell: failed to format comm path for pid={d}: {s}", .{ child_pid, @errorName(err) });
        return null;
    };
    const comm_file = compat.openFile(comm_path, .{}) catch |err| {
        debugLog("detectShell: failed to open {s}: {s}", .{ comm_path, @errorName(err) });
        return null;
    };
    defer comm_file.close(compat.io());

    var comm_buf: [64]u8 = undefined;
    const comm_len = compat.fileRead(comm_file, &comm_buf) catch |err| {
        debugLog("detectShell: failed to read {s}: {s}", .{ comm_path, @errorName(err) });
        return null;
    };
    if (comm_len == 0) return null;

    const comm = std.mem.trim(u8, comm_buf[0..comm_len], " \t\n\r");
    if (comm.len == 0) return null;

    // Return known shell types
    if (std.mem.eql(u8, comm, "bash")) return "bash";
    if (std.mem.eql(u8, comm, "zsh")) return "zsh";
    if (std.mem.eql(u8, comm, "fish")) return "fish";
    if (std.mem.eql(u8, comm, "sh")) return "sh";
    if (std.mem.eql(u8, comm, "dash")) return "dash";
    if (std.mem.eql(u8, comm, "ksh")) return "ksh";
    if (std.mem.eql(u8, comm, "tcsh")) return "tcsh";
    if (std.mem.eql(u8, comm, "csh")) return "csh";
    if (std.mem.eql(u8, comm, "nu")) return "nushell";
    if (std.mem.eql(u8, comm, "pwsh")) return "powershell";
    if (std.mem.eql(u8, comm, "elvish")) return "elvish";
    if (std.mem.eql(u8, comm, "xonsh")) return "xonsh";
    if (std.mem.eql(u8, comm, "oil")) return "oil";

    return null;
}

fn createAliasSymlink(allocator: std.mem.Allocator, raw_name: []const u8, target_socket_path: []const u8) ![]const u8 {
    // Create pod@<name>.sock -> pod-<uuid>.sock in the socket dir.
    const base_alias = try pod_meta.PodMeta.aliasSocketPath(allocator, raw_name);
    defer allocator.free(base_alias);

    var attempt: usize = 0;
    while (true) : (attempt += 1) {
        const alias_path = if (attempt == 0) blk: {
            break :blk try allocator.dupe(u8, base_alias);
        } else blk: {
            // Insert suffix before ".sock".
            const dot = std.mem.lastIndexOfScalar(u8, base_alias, '.') orelse base_alias.len;
            break :blk try std.fmt.allocPrint(allocator, "{s}-{d}{s}", .{ base_alias[0..dot], attempt + 1, base_alias[dot..] });
        };
        // Do not defer free on success; return it.

        // Remove existing alias if it points to us; otherwise keep trying.
        compat.deleteFile(alias_path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => {},
        };

        // Try create. If collision races, just try next.
        std.Io.Dir.cwd().symLink(compat.io(), target_socket_path, alias_path, .{}) catch |err| switch (err) {
            error.PathAlreadyExists => {
                allocator.free(alias_path);
                continue;
            },
            else => {
                allocator.free(alias_path);
                return err;
            },
        };

        return alias_path;
    }

    return error.AliasFailed;
}

fn deletePodMetaSidecar(allocator: std.mem.Allocator, uuid: []const u8) !void {
    if (uuid.len != 32) return;
    var tmp = try pod_meta.PodMeta.init(allocator, uuid, null, 0, 0, null, null, false, null, 0);
    defer tmp.deinit();
    const path = try tmp.metaPath(allocator);
    defer allocator.free(path);
    compat.deleteFile(path) catch |err| {
        if (err != error.FileNotFound) debugLog("deletePodMetaSidecar: delete failed for '{s}': {s}", .{ path, @errorName(err) });
    };
}

fn daemonize(log_file: ?[]const u8) !void {
    // First fork
    const pid1 = try compat.forkProcess();
    if (pid1 != 0) compat.exitNow(0);

    _ = try compat.setsid();

    // Second fork
    const pid2 = try compat.forkProcess();
    if (pid2 != 0) compat.exitNow(0);

    // Redirect stdin/stdout/stderr to /dev/null
    const devnull = try compat.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
    try compat.dup2(devnull, posix.STDIN_FILENO);
    try compat.dup2(devnull, posix.STDOUT_FILENO);
    if (log_file) |path| {
        const logfd = try compat.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true }, 0o644);
        try compat.dup2(logfd, posix.STDERR_FILENO);
        if (logfd > 2) compat.closeFd(logfd);
    } else {
        try compat.dup2(devnull, posix.STDERR_FILENO);
    }
    if (devnull > 2) compat.closeFd(devnull);

    try compat.chdir("/");
}

fn redirectStderrToLog(log_path: []const u8) void {
    const logfd = compat.open(log_path, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true }, 0o644) catch |err| {
        debugLog("redirectStderrToLog: open {s} failed: {s}", .{ log_path, @errorName(err) });
        return;
    };
    compat.dup2(logfd, posix.STDERR_FILENO) catch |err| {
        debugLog("redirectStderrToLog: dup2 failed: {s}", .{@errorName(err)});
    };
    if (logfd > 2) compat.closeFd(logfd);
}

/// Write buffer capacity for non-blocking PTY writes.
/// Large enough to absorb typical clipboard pastes without dropping data.
const PTY_WRITE_BUF_CAP: usize = 256 * 1024;
/// Resident pod VT scrollback budget (LZ4-compressed incrementally on tick).
const POD_SCROLLBACK_BYTES: usize = core.vt.DEFAULT_SCROLLBACK_BYTES;

fn resolvePodScrollbackMb(allocator: std.mem.Allocator) u16 {
    if (compat.getenv("HEXE_SCROLLBACK_MB")) |raw| {
        if (std.fmt.parseInt(u16, raw, 10)) |mb| {
            if (mb >= 1 and mb <= 512) return mb;
        } else |_| {}
    }
    var cfg = core.Config.load(allocator);
    defer cfg.deinit();
    return cfg.scrollback;
}
/// Per-pod Kitty image ceiling (allocated on demand only when images arrive).
const POD_KITTY_IMAGE_LIMIT_BYTES: usize = 16 * 1024 * 1024;
/// Chunk size for streaming binary snapshots and VT replay frames.
const SNAPSHOT_CHUNK_BYTES: usize = 32 * 1024;
/// Hard ceiling for the PTY input buffer. Dropping input bytes is NEVER okay
/// short of this: a torn bracketed paste (lost ESC[201~) leaves the shell or
/// app in paste mode swallowing every later keystroke — the pane looks
/// permanently frozen. Grow instead; real pastes are a few MB at most.
const PTY_WRITE_BUF_MAX: usize = 16 * 1024 * 1024;
const POD_EXIT_ATTACH_GRACE_MS: i64 = 300;

/// Working-set buffer for PTY and client reads. See the allocation site.
const IO_BUF_LEN: usize = 64 * 1024;

/// Cadence of the socket-file / accept-watcher self-heal check.
const POD_SOCKET_HEAL_MS: i64 = 5_000;
/// How long without pty traffic before a pane counts as quiet.
const QUIET_AFTER_MS: i64 = 3_000;

fn applyPasswordMode(vt: *core.VT, has_vt_output: *bool, scrollback_truncated: *bool, password_mode: *bool, enabled: bool) void {
    if (password_mode.* == enabled) return;
    password_mode.* = enabled;
    if (enabled) {
        const w = if (vt.width > 0) vt.width else 80;
        const h = if (vt.height > 0) vt.height else 24;
        const alloc = vt.allocator;
        vt.deinit();
        vt.initWithOptions(alloc, w, h, .{
            .max_scrollback_bytes = core.vt.defaultScrollbackBytes(),
            .kitty_image_storage_limit = POD_KITTY_IMAGE_LIMIT_BYTES,
            .continuation_max_bytes = core.vt.SNAPSHOT_MAX_CONTINUATION_BYTES,
            .enable_kitty_responses = false,
        }) catch {};
        vt.enableSemanticTracking();
        has_vt_output.* = false;
        scrollback_truncated.* = false;
    }
}

const Pod = struct {
    allocator: std.mem.Allocator,
    pending_handshakes: std.ArrayList(PendingPodHandshake) = .empty,
    pending_requests: std.ArrayList(PendingPodRequest) = .empty,
    uuid: [32]u8,
    pty: core.Pty,
    server: core.IpcServer,
    client: ?core.IpcConnection = null,
    /// Bumped every time `client` is replaced. The read watcher is keyed on
    /// this, NOT on the fd number: closing a client frees its fd, and the
    /// kernel hands the SAME number back to the next accept. A number-only
    /// check then reads "already watched" for a brand-new connection whose
    /// poll registration died with the old file description — the pod goes
    /// permanently deaf to input while its output keeps flowing.
    client_gen: u64 = 0,
    observers: std.array_list.Managed(core.IpcConnection),
    /// Refuse observers entirely, and stay refusing until told otherwise.
    ///
    /// Dropping the current observers without this would be a race the user
    /// loses: whatever opened them reconnects in the time it takes to read the
    /// notification, and "stop sharing" would silently not have.
    share_blocked: bool = false,
    /// Resident terminal state (heap-pinned so Ghostty stream pointers stay stable).
    vt: *core.VT,
    has_vt_output: bool = false,
    scrollback_truncated: bool = false,
    reader: pod_protocol.Reader,
    password_mode: bool = false,
    /// Last pty output or input. A pane quiet for `QUIET_AFTER_MS` polls its
    /// cwd and foreground process at the detached rate.
    last_io_ms: i64 = 0,

    // Exactly-once input dedup across a frontend VT reconnect. See applyInputFrame.
    input_dedup: input_dedup_mod.InputDedup = .{},

    uplink: PodUplink,

    // Non-blocking PTY write buffer: absorbs data when master_fd would block.
    pty_wbuf: []u8,
    pty_wbuf_len: usize = 0,
    pty_drain_ctx: ?*PtyDrainContext = null,

    // Non-blocking client VT outbound write queue.
    client_wbuf: std.ArrayList(u8) = .empty,
    client_woff: usize = 0,
    client_stall_since_ms: i64 = 0,
    client_drain_ctx: ?*ClientDrainContext = null,

    // OSC 7 CWD tracking
    osc7_scanner: Osc7Scanner = .{},
    osc7_cwd: ?[]u8 = null,
    status_state: core.pane_status.State = .{},
    pane_layers: core.pane_layers.PaneLayerStore = .{},
    osc_state: PodOscState = .idle,
    osc_buf: [2048]u8 = undefined,
    osc_len: usize = 0,
    vt_client_ever_attached: bool = false,
    force_winch_on_resize: bool = false,

    const PodOscState = enum { idle, saw_esc, in_osc, in_osc_esc };

    const RunOptions = struct {
        write_meta: bool,
        created_at: i64,
        name: ?[]const u8,
        labels: ?[]const u8,
    };

    pub fn init(allocator: std.mem.Allocator, uuid_str: []const u8, socket_path: []const u8, shell: []const u8, cwd: ?[]const u8, pod_name: ?[]const u8) !Pod {
        var uuid: [32]u8 = undefined;
        @memcpy(&uuid, uuid_str[0..32]);

        // The pane's own API socket. Derived from the uuid rather than passed
        // down from the frontend: the pod outlives every frontend that shows
        // it, so a path handed over at spawn would be stale after a reattach.
        // The frontend binds this exact name; while none is attached there is
        // nothing listening, which is the truth about a live API.
        var api_buf: [128]u8 = undefined;
        const pane_api: []const u8 = blk: {
            const dir = core.ipc.getSocketDir(allocator) catch break :blk "";
            defer allocator.free(dir);
            break :blk std.fmt.bufPrint(&api_buf, "{s}/pane@{s}.sock", .{ dir, uuid_str }) catch "";
        };

        var ext_osc_buf: [256]u8 = undefined;
        const no_osc = core.outer_caps.OuterExtOscCaps.isDisabled();
        const ext_osc_spec = if (no_osc) "" else core.outer_caps.OuterExtOscCaps.fromEnv().childExtOscSpec(&ext_osc_buf);
        const extra_env_full = [_][2][]const u8{
            .{ "HEXE_PANE_UUID", uuid_str },
            .{ "HEXE_POD_NAME", pod_name orelse "" },
            .{ "HEXE_POD_SOCKET", socket_path },
            .{ "HEXE_PANE_API_SOCKET", pane_api },
            .{ "TERM_EXT_OSC", ext_osc_spec },
            .{ "HEXE_STRETCH", "44102" },
            .{ "HEXE_EVENTS", "44401" },
        };
        const extra_env: []const [2][]const u8 = if (no_osc) extra_env_full[0..5] else &extra_env_full;
        var pty = try core.Pty.spawnWithEnv(shell, cwd, extra_env);
        errdefer pty.close();

        var server = try core.ipc.Server.init(allocator, socket_path);
        errdefer server.deinit();

        var cols: u16 = 80;
        var rows: u16 = 24;
        if (pty.getSize()) |size| {
            if (size.cols > 0) cols = size.cols;
            if (size.rows > 0) rows = size.rows;
        } else |_| {}

        core.vt.setDefaultScrollbackMb(resolvePodScrollbackMb(allocator));
        const vt = try allocator.create(core.VT);
        errdefer allocator.destroy(vt);
        try vt.initWithOptions(allocator, cols, rows, .{
            .max_scrollback_bytes = core.vt.defaultScrollbackBytes(),
            .kitty_image_storage_limit = POD_KITTY_IMAGE_LIMIT_BYTES,
            .continuation_max_bytes = core.vt.SNAPSHOT_MAX_CONTINUATION_BYTES,
            .enable_kitty_responses = false,
        });
        errdefer vt.deinit();
        vt.enableSemanticTracking();

        var reader = try pod_protocol.Reader.init(allocator, pod_protocol.MAX_FRAME_LEN);
        errdefer reader.deinit(allocator);

        const pty_wbuf = try allocator.alloc(u8, PTY_WRITE_BUF_CAP);
        errdefer allocator.free(pty_wbuf);

        // Make PTY master non-blocking so writes never stall the event loop
        // (e.g. during large clipboard pastes when the shell is slow to consume).
        setNonBlocking(pty.master_fd);

        return .{
            .allocator = allocator,
            .uuid = uuid,
            .pty = pty,
            .server = server,
            .observers = std.array_list.Managed(core.IpcConnection).init(allocator),
            .vt = vt,
            .reader = reader,
            .pty_wbuf = pty_wbuf,
            .uplink = PodUplink.init(allocator, uuid),
        };
    }

    pub fn deinit(self: *Pod) void {
        for (self.pending_handshakes.items) |ph| compat.closeFd(ph.fd);
        self.pending_handshakes.deinit(self.allocator);
        for (self.pending_requests.items) |*pr| {
            pr.reader.deinit(self.allocator);
            compat.closeFd(pr.fd);
        }
        self.pending_requests.deinit(self.allocator);
        if (self.client) |*client| {
            client.close();
        }
        for (self.observers.items) |*obs| obs.close();
        self.observers.deinit();
        self.server.deinit();
        self.pty.close();
        self.vt.deinit();
        self.allocator.destroy(self.vt);
        self.reader.deinit(self.allocator);
        self.allocator.free(self.pty_wbuf);
        self.client_wbuf.deinit(self.allocator);
        self.uplink.deinit();
        self.pane_layers.deinit();
        if (self.osc7_cwd) |cwd| self.allocator.free(cwd);
    }

    /// Detect a password prompt the way a terminal has to: the child put its
    /// tty into canonical mode with echo off. Only this process can see that —
    /// the PTY master lives here, not in the frontend, so nothing else in hexe
    /// is in a position to notice.
    fn pollPasswordMode(self: *Pod) void {
        const t = posix.tcgetattr(self.pty.master_fd) catch return;
        self.setPasswordMode(t.lflag.ICANON and !t.lflag.ECHO);
    }

    fn setPasswordMode(self: *Pod, enabled: bool) void {
        const old = self.password_mode;
        applyPasswordMode(self.vt, &self.has_vt_output, &self.scrollback_truncated, &self.password_mode, enabled);
        if (old == self.password_mode) return;
        if (enabled) self.pane_layers.resetAll();
        debugLog("password_mode: {}", .{enabled});

        // Tell observers, so a recorder stops writing keystrokes into its cast
        // for as long as the prompt is hidden. Written directly rather than via
        // broadcastToObservers, which drops everything while password mode is
        // on — that would swallow the very edge that turns it on.
        const flag: [1]u8 = .{@intFromBool(enabled)};
        if (self.enqueueClientFrame(.password_mode, &flag)) {
            self.flushClientWriteBuf();
        }
        var i: usize = 0;
        while (i < self.observers.items.len) {
            const obs = &self.observers.items[i];
            pod_protocol.writeFrameBounded(obs, .password_mode, &flag, CLIENT_WRITE_TIMEOUT_MS) catch {
                obs.close();
                _ = self.observers.swapRemove(i);
                continue;
            };
            i += 1;
        }
    }

    pub fn run(self: *Pod, opts: RunOptions) !void {
        try xev.detect();
        var loop = try xev.Loop.init(.{});
        defer loop.deinit();

        const server_watcher = xev.File.initFd(self.server.getFd());
        const pty_watcher = xev.File.initFd(self.pty.master_fd);
        var pty_completion: xev.Completion = .{};
        var pty_drain_completion: xev.Completion = .{};
        var client_drain_completion: xev.Completion = .{};
        var timer_completion: xev.Completion = .{};
        var ticker = try xev.Timer.init();
        defer ticker.deinit();
        var drain_ticker = try xev.Timer.init();
        defer drain_ticker.deinit();
        var client_drain_ticker = try xev.Timer.init();
        defer client_drain_ticker.deinit();

        const buf = try self.allocator.alloc(u8, IO_BUF_LEN);
        defer self.allocator.free(buf);

        var should_stop = false;
        var callback_error: ?anyerror = null;
        var exit_grace_deadline_ms: ?i64 = null;
        var pty_armed = false;
        var deferred_destroy_clients: std.ArrayList(*ClientNode) = .empty;
        defer {
            for (deferred_destroy_clients.items) |node| self.allocator.destroy(node);
            deferred_destroy_clients.deinit(self.allocator);
        }

        var pty_ctx = PtyContext{
            .pod = self,
            .io_buf = buf,
            .loop = &loop,
            .watcher = pty_watcher,
            .completion = &pty_completion,
            .should_stop = &should_stop,
            .callback_error = &callback_error,
            .armed = &pty_armed,
        };

        var pty_drain_ctx = PtyDrainContext{
            .pod = self,
            .loop = &loop,
            .timer = drain_ticker,
            .completion = &pty_drain_completion,
        };
        self.pty_drain_ctx = &pty_drain_ctx;
        defer self.pty_drain_ctx = null;

        var client_drain_ctx = ClientDrainContext{
            .pod = self,
            .loop = &loop,
            .timer = client_drain_ticker,
            .completion = &client_drain_completion,
        };
        self.client_drain_ctx = &client_drain_ctx;
        defer self.client_drain_ctx = null;

        var client_ctx = ClientContext{
            .pod = self,
            .io_buf = buf,
            .loop = &loop,
            .callback_error = &callback_error,
            .deferred_destroy = &deferred_destroy_clients,
        };
        defer {
            if (client_ctx.current_node) |node| self.allocator.destroy(node);
            client_ctx.current_node = null;
        }

        var accept_ctx = AcceptContext{
            .pod = self,
            .pty_ctx = &pty_ctx,
            .client_ctx = &client_ctx,
            .watcher_armed = true,
        };
        var initial_accept_node = AcceptNode{
            .accept_ctx = &accept_ctx,
            .fd = self.server.getFd(),
        };
        server_watcher.poll(&loop, &initial_accept_node.completion, .read, AcceptNode, &initial_accept_node, acceptNodeCallback);
        armPtyWatcher(&pty_ctx);

        var timer_ctx = TimerContext{
            .pod = self,
            .opts = opts,
            .ticker = ticker,
            .accept_ctx = &accept_ctx,
        };
        ticker.run(&loop, &timer_completion, 100, TimerContext, &timer_ctx, timerCallback);

        var loop_err_burst: usize = 0;
        while (true) {
            for (deferred_destroy_clients.items) |node| self.allocator.destroy(node);
            deferred_destroy_clients.clearRetainingCapacity();

            var waiting_for_initial_vt_attach = false;
            if (self.pty.pollStatus() != null) {
                self.flushRemainingPtyOutput(buf);
                if (self.client != null or self.vt_client_ever_attached) {
                    break;
                }
                if (exit_grace_deadline_ms == null) {
                    exit_grace_deadline_ms = compat.milliTimestamp() + POD_EXIT_ATTACH_GRACE_MS;
                }
                if (compat.milliTimestamp() >= exit_grace_deadline_ms.?) {
                    break;
                }
                waiting_for_initial_vt_attach = true;
            }

            if (should_stop and !waiting_for_initial_vt_attach) break;
            if (callback_error) |err| return err;

            // A loop error must NEVER kill the pod — that kills the user's
            // shell. Log, back off (a persistently rejected completion would
            // otherwise pin a core), and keep serving the PTY.
            var loop_ok = true;
            loop.run(.once) catch |err| {
                loop_ok = false;
                loop_err_burst +|= 1;
                debugLog("pod event loop error (continuing): {s}", .{@errorName(err)});
            };
            if (loop_ok) {
                loop_err_burst = 0;
            } else if (loop_err_burst > 8) {
                compat.sleepNs(20 * std.time.ns_per_ms);
            }

            if (should_stop and !waiting_for_initial_vt_attach) break;
            if (callback_error) |err| return err;
        }
    }

    const AcceptContext = struct {
        pod: *Pod,
        pty_ctx: *PtyContext,
        client_ctx: *ClientContext,
        // Accept-watcher health (see healServerSocket): whether some accept
        // watcher is armed for the CURRENT listener, and how many poll
        // errors it returned in a row.
        watcher_armed: bool = false,
        poll_err_burst: usize = 0,
    };

    /// Per-watcher accept node: records which listener fd the watcher was
    /// armed for, so a watcher left over from a re-bound socket can detect
    /// it is stale and disarm instead of accepting for (or busy-polling) a
    /// listener it no longer represents.
    const AcceptNode = struct {
        accept_ctx: *AcceptContext,
        fd: posix.fd_t,
        completion: xev.Completion = .{},
    };

    fn acceptNodeCallback(
        ctx: ?*AcceptNode,
        loop: *xev.Loop,
        completion: *xev.Completion,
        file: xev.File,
        result: xev.PollError!xev.PollEvent,
    ) xev.CallbackAction {
        const node = ctx orelse return .disarm;
        // Superseded by a socket re-bind: this node's listener is closed.
        if (node.fd != node.accept_ctx.pod.server.getFd()) return .disarm;
        return acceptCallback(node.accept_ctx, loop, completion, file, result);
    }

    const PtyContext = struct {
        pod: *Pod,
        io_buf: []u8,
        loop: *xev.Loop,
        watcher: xev.File,
        completion: *xev.Completion,
        should_stop: *bool,
        callback_error: *?anyerror,
        armed: *bool,
    };

    const PtyDrainContext = struct {
        pod: *Pod,
        loop: *xev.Loop,
        timer: xev.Timer,
        completion: *xev.Completion,
        armed: bool = false,
    };

    const ClientDrainContext = struct {
        pod: *Pod,
        loop: *xev.Loop,
        timer: xev.Timer,
        completion: *xev.Completion,
        armed: bool = false,
    };

    const ClientNode = struct {
        parent: *ClientContext,
        fd: posix.fd_t,
        conn_gen: u64,
        completion: xev.Completion = .{},
    };

    const ClientContext = struct {
        pod: *Pod,
        io_buf: []u8,
        loop: *xev.Loop,
        callback_error: *?anyerror,
        deferred_destroy: *std.ArrayList(*ClientNode),
        current_node: ?*ClientNode = null,

        fn deferDestroy(self: *ClientContext, node: *ClientNode) void {
            self.deferred_destroy.append(self.pod.allocator, node) catch {};
        }
    };

    const TimerContext = struct {
        pod: *Pod,
        opts: RunOptions,
        ticker: xev.Timer,
        accept_ctx: *AcceptContext,
        last_meta_ms: i64 = 0,
        last_meta_cwd_hash: ?u64 = null,
        last_meta_write_ms: i64 = 0,
        last_sock_heal_ms: i64 = 0,
    };

    /// Socket + accept-watcher self-heal, run from the periodic tick. An
    /// externally deleted socket file (runtime-dir cleanup, /tmp reaper)
    /// leaves the pod running but permanently unadoptable: the kernel
    /// listener survives, but no path reaches it and SES can never connect.
    /// Like the meta-sidecar keepalive, detect the missing file and bind a
    /// fresh listener at the same path; established connections (uplink,
    /// attached VT) are unaffected.
    fn healServerSocket(self: *Pod, loop: *xev.Loop, accept_ctx: *AcceptContext) void {
        const path_exists = blk: {
            compat.accessPath(self.server.path, .{}) catch |err| {
                if (err == error.FileNotFound) break :blk false;
                // Transient stat failure: don't churn the listener over it.
                break :blk true;
            };
            break :blk true;
        };
        if (path_exists and accept_ctx.watcher_armed) return;

        if (!path_exists) {
            debugLog("server socket '{s}' vanished; re-binding listener", .{self.server.path});
            const new_server = core.ipc.Server.init(self.allocator, self.server.path) catch |err| {
                debugLog("socket re-bind failed: {s} (will retry)", .{@errorName(err)});
                return;
            };
            // Close the old listener WITHOUT Server.deinit: deinit unlinks
            // self.path, which would delete the freshly bound socket. A poll
            // still pending on the old file description never fires after
            // close; its AcceptNode disarms via the fd guard on any late
            // event.
            compat.closeFd(self.server.fd);
            self.allocator.free(self.server.path);
            self.server = new_server;
        }

        // Arm a fresh heap-owned watcher for the (possibly new) listener.
        // The node is intentionally never freed: the kernel may reference
        // its completion for the pod's remaining lifetime, and heal events
        // are rare (mirrors the accepted stale-node leak in the frontend
        // connection watchers).
        const node = self.allocator.create(AcceptNode) catch |err| {
            debugLog("accept watcher re-arm alloc failed: {s}", .{@errorName(err)});
            return;
        };
        node.* = .{ .accept_ctx = accept_ctx, .fd = self.server.getFd() };
        const watcher = xev.File.initFd(self.server.getFd());
        watcher.poll(loop, &node.completion, .read, AcceptNode, node, acceptNodeCallback);
        accept_ctx.watcher_armed = true;
    }

    /// Re-settle watchers after a connection was dispatched.
    ///
    /// This MUST run on every path that can install a new VT client, not just
    /// the inline accept path. A handshake that cannot complete immediately is
    /// deferred to the periodic tick (PLAN.md C-4), so `acceptVtClient` may now
    /// run from the timer — and skipping this there left the pod never watching
    /// the new client fd, i.e. permanently deaf to input. `smoke_reconnect`
    /// caught exactly that: after a SES restart re-dialled the pod, the pane
    /// never echoed again.
    fn settleAfterAccept(accept_ctx: *AcceptContext) void {
        if (accept_ctx.pod.client) |client| {
            armClientWatcher(accept_ctx.client_ctx, client.fd);
        } else {
            accept_ctx.client_ctx.current_node = null;
        }
        armPtyWatcher(accept_ctx.pty_ctx);
    }

    fn acceptCallback(
        ctx: ?*AcceptContext,
        _: *xev.Loop,
        _: *xev.Completion,
        _: xev.File,
        result: xev.PollError!xev.PollEvent,
    ) xev.CallbackAction {
        const accept_ctx = ctx orelse return .disarm;
        _ = result catch |err| {
            debugLog("acceptCallback: poll error: {s}", .{@errorName(err)});
            // A persistently erroring poll (e.g. EBADF after the listener
            // was replaced under us) would spin the loop at 100% CPU on
            // rearm. Disarm after a burst; the periodic socket healer
            // re-arms a fresh watcher for the current listener.
            accept_ctx.poll_err_burst += 1;
            if (accept_ctx.poll_err_burst >= 3) {
                accept_ctx.poll_err_burst = 0;
                accept_ctx.watcher_armed = false;
                return .disarm;
            }
            return .rearm;
        };
        accept_ctx.poll_err_burst = 0;

        while (accept_ctx.pod.server.tryAccept() catch |err| blk: {
            debugLog("acceptCallback: tryAccept failed: {s}", .{@errorName(err)});
            break :blk null;
        }) |conn| {
            debugLog("acceptCallback: new conn fd={d}, client_before={?d}, pty_armed={}", .{
                conn.fd,
                if (accept_ctx.pod.client) |cl| cl.fd else null,
                accept_ctx.pty_ctx.armed.*,
            });
            accept_ctx.pod.handleAcceptedConnection(conn);
            debugLog("acceptCallback: after handle, client={?d}, pty_armed={}", .{
                if (accept_ctx.pod.client) |cl| cl.fd else null,
                accept_ctx.pty_ctx.armed.*,
            });
            settleAfterAccept(accept_ctx);
        }

        return .rearm;
    }

    fn armClientWatcher(ctx: *ClientContext, client_fd: posix.fd_t) void {
        if (ctx.current_node) |cur| {
            if (cur.fd == client_fd and cur.conn_gen == ctx.pod.client_gen) {
                debugLog("armClientWatcher: SKIP fd={d} (already watching gen={d})", .{ client_fd, cur.conn_gen });
                return;
            }
        }
        const node = ctx.pod.allocator.create(ClientNode) catch |err| {
            debugLog("armClientWatcher: alloc failed: {s}", .{@errorName(err)});
            return;
        };
        node.* = .{
            .parent = ctx,
            .fd = client_fd,
            .conn_gen = ctx.pod.client_gen,
        };
        ctx.current_node = node;
        debugLog("armClientWatcher: ARMED fd={d} conn_gen={d}", .{ client_fd, node.conn_gen });
        const watcher = xev.File.initFd(client_fd);
        watcher.poll(ctx.loop, &node.completion, .read, ClientNode, node, clientCallback);
    }

    fn clientCallback(
        ctx: ?*ClientNode,
        _: *xev.Loop,
        _: *xev.Completion,
        _: xev.File,
        result: xev.PollError!xev.PollEvent,
    ) xev.CallbackAction {
        const node = ctx orelse return .disarm;
        const client_ctx = node.parent;
        if (client_ctx.current_node != node or node.conn_gen != client_ctx.pod.client_gen) {
            client_ctx.deferDestroy(node);
            return .disarm;
        }
        _ = result catch {
            debugLog("clientCallback: ERROR on node.fd={d} gen={d}", .{ node.fd, node.conn_gen });
            client_ctx.pod.dropClient();
            client_ctx.current_node = null;
            client_ctx.deferDestroy(node);
            return .disarm;
        };

        const current = client_ctx.pod.client orelse {
            client_ctx.current_node = null;
            client_ctx.deferDestroy(node);
            return .disarm;
        };
        if (current.fd != node.fd) {
            client_ctx.current_node = null;
            client_ctx.deferDestroy(node);
            armClientWatcher(client_ctx, current.fd);
            return .disarm;
        }

        const n = posix.read(node.fd, client_ctx.io_buf) catch |err| switch (err) {
            error.WouldBlock => return .rearm,
            else => {
                debugLog("clientCallback: read error on fd={d}, dropping client: {s}", .{ node.fd, @errorName(err) });
                client_ctx.pod.dropClient();
                client_ctx.current_node = null;
                client_ctx.deferDestroy(node);
                return .disarm;
            },
        };

        if (n == 0) {
            debugLog("clientCallback: EOF on fd={d}, closing client", .{node.fd});
            client_ctx.pod.dropClient();
            client_ctx.current_node = null;
            client_ctx.deferDestroy(node);
            return .disarm;
        }

        debugLog("clientCallback: read {d} bytes from fd={d}", .{ n, node.fd });
        client_ctx.pod.reader.feed(client_ctx.io_buf[0..n], @ptrCast(client_ctx.pod), podFrameCallback);

        if (client_ctx.pod.reader.hasProtocolError()) {
            debugLog("clientCallback: protocol error on fd={d}, dropping client", .{node.fd});
            client_ctx.pod.reader.reset();
            client_ctx.pod.dropClient();
            client_ctx.current_node = null;
            client_ctx.deferDestroy(node);
            return .disarm;
        }
        return .rearm;
    }

    fn armPtyWatcher(ctx: *PtyContext) void {
        if (ctx.armed.*) {
            debugLog("armPtyWatcher: SKIP (already armed)", .{});
            return;
        }
        debugLog("armPtyWatcher: ARMED", .{});
        ctx.watcher.poll(ctx.loop, ctx.completion, .read, PtyContext, ctx, ptyCallback);
        ctx.armed.* = true;
    }

    fn ptyCallback(
        ctx: ?*PtyContext,
        _: *xev.Loop,
        _: *xev.Completion,
        _: xev.File,
        result: xev.PollError!xev.PollEvent,
    ) xev.CallbackAction {
        const pty_ctx = ctx orelse return .disarm;
        _ = result catch {
            debugLog("ptyCallback: ERROR, disarming, stopping", .{});
            pty_ctx.armed.* = false;
            pty_ctx.should_stop.* = true;
            return .disarm;
        };

        // Drain the PTY unconditionally, attached or not. A detached pod that
        // stops reading leaves its child blocked in write() once the kernel
        // PTY buffer fills, which is indistinguishable from a suspended
        // process — the exact opposite of "detached sessions keep running".
        // Backlog is bounded scrollback: overflow drops the oldest bytes.
        const n = pty_ctx.pod.pty.read(pty_ctx.io_buf) catch |err| switch (err) {
            // Spurious poll wakeup with nothing to read. This must never be
            // conflated with child exit (n == 0): the PTY master is
            // non-blocking, and treating EAGAIN as EOF kills a live shell.
            error.WouldBlock => return .rearm,
            // PTY masters commonly report EIO once the child side is gone.
            // Treat that as clean end-of-stream so the pod can keep the
            // socket alive briefly and SES can still attach/read backlog.
            error.InputOutput => 0,
            else => {
                pty_ctx.callback_error.* = err;
                pty_ctx.armed.* = false;
                return .disarm;
            },
        };
        if (n == 0) {
            pty_ctx.should_stop.* = true;
            pty_ctx.armed.* = false;
            return .disarm;
        }

        pty_ctx.pod.last_io_ms = compat.milliTimestamp();
        pty_ctx.pod.processPtyOutput(pty_ctx.io_buf[0..n]);

        return .rearm;
    }

    /// Queue data for non-blocking write to the PTY master fd.
    /// Tries to write directly first; any remainder is buffered and
    /// an xev write-readiness watcher drains it asynchronously.
    fn queuePtyWrite(self: *Pod, data: []const u8) void {
        self.last_io_ms = compat.milliTimestamp();
        // Read the tty mode before these keystrokes go anywhere, so a prompt
        // that turned echo off is never recorded or forwarded as plain input.
        self.pollPasswordMode();
        // Every input path (mux frames, aux input from `pod attach`) funnels
        // through here, so this is the one place a recorder can see keystrokes.
        // Password mode suppresses it exactly as it suppresses output.
        self.broadcastToObservers(.input, data);

        // Try to drain any previously buffered data first.
        self.drainPtyWriteBuf();

        var remaining = data;

        // If the buffer is empty, attempt a direct write.
        if (self.pty_wbuf_len == 0 and remaining.len > 0) {
            const n = self.pty.write(remaining) catch |err| switch (err) {
                error.WouldBlock => 0,
                else => {
                    debugLog("queuePtyWrite: pty write error: {s}", .{@errorName(err)});
                    return;
                },
            };
            remaining = remaining[n..];
        }

        // Buffer whatever could not be written, growing as needed: a large
        // paste into a slow reader (vim reads pastes in tiny chunks) easily
        // exceeds the initial capacity, and dropping the tail used to tear
        // the bracketed-paste framing and freeze the pane.
        if (remaining.len > 0) {
            const needed = self.pty_wbuf_len + remaining.len;
            if (needed > self.pty_wbuf.len and needed <= PTY_WRITE_BUF_MAX) {
                const new_cap = @min(PTY_WRITE_BUF_MAX, @max(needed, self.pty_wbuf.len * 2));
                if (self.allocator.realloc(self.pty_wbuf, new_cap)) |grown| {
                    self.pty_wbuf = grown;
                } else |err| {
                    core.logging.logError("pod", "failed to grow pty write buffer", err);
                }
            }
            const space = self.pty_wbuf.len - self.pty_wbuf_len;
            const to_copy = @min(remaining.len, space);
            if (to_copy > 0) {
                @memcpy(self.pty_wbuf[self.pty_wbuf_len..][0..to_copy], remaining[0..to_copy]);
                self.pty_wbuf_len += to_copy;
            }
            if (to_copy < remaining.len) {
                core.logging.warn("pod", "pty input buffer overflow: dropped {d} bytes — input framing may be torn", .{remaining.len - to_copy});
            }
            self.armPtyDrainTimer();
        }
    }

    /// Try to write as much of the PTY write buffer as possible.
    fn drainPtyWriteBuf(self: *Pod) void {
        while (self.pty_wbuf_len > 0) {
            const n = self.pty.write(self.pty_wbuf[0..self.pty_wbuf_len]) catch |err| switch (err) {
                error.WouldBlock => return,
                else => {
                    debugLog("drainPtyWriteBuf: pty write error: {s}, discarding {d} bytes", .{ @errorName(err), self.pty_wbuf_len });
                    self.pty_wbuf_len = 0;
                    return;
                },
            };
            if (n == 0) return;
            const leftover = self.pty_wbuf_len - n;
            if (leftover > 0) {
                std.mem.copyForwards(u8, self.pty_wbuf[0..leftover], self.pty_wbuf[n..self.pty_wbuf_len]);
            }
            self.pty_wbuf_len = leftover;
        }
    }

    fn armPtyDrainTimer(self: *Pod) void {
        const ctx = self.pty_drain_ctx orelse return;
        if (ctx.armed) return;
        debugLog("armPtyDrainTimer: ARMED (buffered={d})", .{self.pty_wbuf_len});
        ctx.armed = true;
        // Use fresh timer.run() to avoid xev io_uring absolute-timestamp re-arm bug.
        ctx.timer.run(ctx.loop, ctx.completion, 1, PtyDrainContext, ctx, ptyDrainCallback);
    }

    fn dropClient(self: *Pod) void {
        const had_client = self.client != null;
        if (self.client) |*conn| conn.close();
        self.client = null;
        self.client_wbuf.clearRetainingCapacity();
        self.client_woff = 0;
        self.client_stall_since_ms = 0;
        if (had_client and self.vt.terminal.modes.get(.focus_event)) {
            self.queuePtyWrite("\x1b[O");
        }
    }

    fn enqueueClientFrame(self: *Pod, frame_type: pod_protocol.FrameType, payload: []const u8) bool {
        if (self.client == null) return false;
        if (payload.len > pod_protocol.MAX_FRAME_LEN or payload.len > std.math.maxInt(u32)) return false;

        if (self.client_woff >= self.client_wbuf.items.len) {
            self.client_wbuf.clearRetainingCapacity();
            self.client_woff = 0;
        } else if (self.client_woff >= 64 * 1024) {
            const rem = self.client_wbuf.items.len - self.client_woff;
            std.mem.copyForwards(u8, self.client_wbuf.items[0..rem], self.client_wbuf.items[self.client_woff..]);
            self.client_wbuf.items.len = rem;
            self.client_woff = 0;
        }

        const pending = self.client_wbuf.items.len - self.client_woff;
        const needed = 5 + payload.len;
        if (pending + needed > CLIENT_WRITE_BUF_MAX) {
            debugLog("enqueueClientFrame: client write buffer overflow ({d}+{d}), dropping client", .{ pending, needed });
            self.dropClient();
            return false;
        }

        var hdr: [5]u8 = undefined;
        hdr[0] = @intFromEnum(frame_type);
        std.mem.writeInt(u32, hdr[1..5], @intCast(payload.len), .big);
        self.client_wbuf.ensureUnusedCapacity(self.allocator, needed) catch {
            self.dropClient();
            return false;
        };
        self.client_wbuf.appendSliceAssumeCapacity(&hdr);
        if (payload.len > 0) self.client_wbuf.appendSliceAssumeCapacity(payload);
        return true;
    }

    fn flushClientWriteBuf(self: *Pod) void {
        while (self.client_woff < self.client_wbuf.items.len) {
            const client = self.client orelse {
                self.client_wbuf.clearRetainingCapacity();
                self.client_woff = 0;
                self.client_stall_since_ms = 0;
                return;
            };
            const n = compat.writeFd(client.fd, self.client_wbuf.items[self.client_woff..]) catch |err| switch (err) {
                error.WouldBlock => {
                    const now = compat.milliTimestamp();
                    if (self.client_stall_since_ms == 0) {
                        self.client_stall_since_ms = now;
                    } else if (now - self.client_stall_since_ms >= CLIENT_STALL_TIMEOUT_MS) {
                        debugLog("flushClientWriteBuf: client stalled {d}ms, dropping fd={d}", .{ now - self.client_stall_since_ms, client.fd });
                        self.dropClient();
                        return;
                    }
                    self.armClientDrainTimer();
                    return;
                },
                else => {
                    debugLog("flushClientWriteBuf: write error on fd={d}: {s}", .{ client.fd, @errorName(err) });
                    self.dropClient();
                    return;
                },
            };
            if (n == 0) {
                self.dropClient();
                return;
            }
            self.client_woff += n;
            self.client_stall_since_ms = 0;
        }
        self.client_wbuf.clearRetainingCapacity();
        self.client_woff = 0;
        self.client_stall_since_ms = 0;
    }

    fn armClientDrainTimer(self: *Pod) void {
        const ctx = self.client_drain_ctx orelse return;
        if (ctx.armed) return;
        ctx.armed = true;
        ctx.timer.run(ctx.loop, ctx.completion, 5, ClientDrainContext, ctx, clientDrainCallback);
    }

    fn clientDrainCallback(
        ctx: ?*ClientDrainContext,
        _: *xev.Loop,
        _: *xev.Completion,
        result: xev.Timer.RunError!void,
    ) xev.CallbackAction {
        const drain_ctx = ctx orelse return .disarm;
        drain_ctx.armed = false;
        _ = result catch {
            if (drain_ctx.pod.client != null and drain_ctx.pod.client_woff < drain_ctx.pod.client_wbuf.items.len) {
                drain_ctx.pod.armClientDrainTimer();
            }
            return .disarm;
        };
        drain_ctx.pod.flushClientWriteBuf();
        return .disarm;
    }

    fn ptyDrainCallback(
        ctx: ?*PtyDrainContext,
        _: *xev.Loop,
        _: *xev.Completion,
        result: xev.Timer.RunError!void,
    ) xev.CallbackAction {
        const drain_ctx = ctx orelse return .disarm;
        drain_ctx.armed = false;

        _ = result catch {
            // Timer error; re-arm if there's still data.
            if (drain_ctx.pod.pty_wbuf_len > 0) {
                drain_ctx.pod.armPtyDrainTimer();
            }
            return .disarm;
        };

        drain_ctx.pod.drainPtyWriteBuf();

        if (drain_ctx.pod.pty_wbuf_len > 0) {
            // Still have data — re-arm with a fresh absolute timestamp.
            drain_ctx.pod.armPtyDrainTimer();
        }
        return .disarm;
    }

    fn timerCallback(
        ctx: ?*TimerContext,
        loop: *xev.Loop,
        completion: *xev.Completion,
        result: xev.Timer.RunError!void,
    ) xev.CallbackAction {
        const timer_ctx = ctx orelse return .disarm;
        _ = result catch {
            // Re-arm with fresh absolute timestamp (workaround for xev io_uring timer re-arm bug)
            timer_ctx.ticker.run(loop, completion, 100, TimerContext, timer_ctx, timerCallback);
            return .disarm;
        };

        {
            const gen_before = timer_ctx.pod.client_gen;
            timer_ctx.pod.processPendingHandshakes();
            timer_ctx.pod.processPendingRequests();
            if (gen_before != timer_ctx.pod.client_gen) {
                settleAfterAccept(timer_ctx.accept_ctx);
            }
        }

        timer_ctx.pod.flushClientWriteBuf();

        _ = timer_ctx.pod.vt.compressIncremental();
        timer_ctx.pod.pollPasswordMode();

        const uplink_attached = timer_ctx.pod.client != null or timer_ctx.pod.observers.items.len > 0;
        // A cd or a new foreground process comes with pty traffic, so a pane
        // that has been quiet a while is polled at the detached rate.
        const quiet = compat.milliTimestamp() - timer_ctx.pod.last_io_ms > QUIET_AFTER_MS;
        timer_ctx.pod.uplink.tick(timer_ctx.pod.pty.child_pid, uplink_attached and !quiet);
        // The mutation sites report immediately; this is the retry for the ones
        // that could not reach SES at the time, and the first announcement for a
        // pod nobody has ever watched. Idempotent, so it costs a comparison.
        timer_ctx.pod.publishObservers();

        {
            const now_ms: i64 = compat.milliTimestamp();
            if (now_ms - timer_ctx.last_sock_heal_ms >= POD_SOCKET_HEAL_MS) {
                timer_ctx.last_sock_heal_ms = now_ms;
                timer_ctx.pod.healServerSocket(loop, timer_ctx.accept_ctx);
            }
        }

        if (timer_ctx.opts.write_meta) {
            const now_ms: i64 = compat.milliTimestamp();
            if (now_ms - timer_ctx.last_meta_ms >= 1000) {
                timer_ctx.last_meta_ms = now_ms;
                var proc_cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
                const live_cwd: ?[]const u8 = timer_ctx.pod.lastOsc7Cwd() orelse blk: {
                    var link_path_buf: [64]u8 = undefined;
                    const link_path = std.fmt.bufPrint(&link_path_buf, "/proc/{d}/cwd", .{timer_ctx.pod.pty.child_pid}) catch break :blk null;
                    break :blk compat.readlinkPath(link_path, &proc_cwd_buf) catch null;
                };
                // Only the cwd is live in the sidecar; skip the disk write
                // when it hasn't changed since the last successful write.
                // Still rewrite every 5 minutes regardless: sidecars can live
                // in /tmp where tmpfiles cleaners reap by mtime, and a forced
                // rewrite also recreates an externally deleted file.
                const cwd_hash = std.hash.Wyhash.hash(0, live_cwd orelse "");
                const keepalive_due = now_ms - timer_ctx.last_meta_write_ms >= 5 * std.time.ms_per_min;
                if (timer_ctx.last_meta_cwd_hash == null or timer_ctx.last_meta_cwd_hash.? != cwd_hash or keepalive_due) {
                    if (writePodMetaSidecar(
                        timer_ctx.pod.allocator,
                        timer_ctx.pod.uuid[0..],
                        timer_ctx.opts.name,
                        live_cwd,
                        timer_ctx.opts.labels,
                        compat.getpid(),
                        timer_ctx.pod.pty.child_pid,
                        timer_ctx.opts.created_at,
                    )) |_| {
                        timer_ctx.last_meta_cwd_hash = cwd_hash;
                        timer_ctx.last_meta_write_ms = now_ms;
                    } else |err| {
                        debugLog("timerCallback: writePodMetaSidecar failed: {s}", .{@errorName(err)});
                    }
                }
            }
        }

        // Re-arm with fresh absolute timestamp (workaround for xev io_uring timer re-arm bug)
        timer_ctx.ticker.run(loop, completion, 100, TimerContext, timer_ctx, timerCallback);
        return .disarm;
    }

    fn handleAcceptedConnection(self: *Pod, conn: core.IpcConnection) void {
        if (!verifyPeerCredentials(conn.fd)) {
            var tmp = conn;
            tmp.close();
            return;
        }
        if (self.pending_handshakes.items.len >= MAX_PENDING_HANDSHAKES) {
            debugLog("reject fd={d}: pending handshake limit ({d}) reached", .{ conn.fd, MAX_PENDING_HANDSHAKES });
            var tmp = conn;
            tmp.close();
            return;
        }
        setNonBlocking(conn.fd);

        // Accumulate the handshake without blocking. The common case (the peer
        // wrote both bytes before we accepted) completes inside this call, so a
        // well-behaved connection is no slower than the old blocking read.
        var pending = PendingPodHandshake{ .fd = conn.fd, .started_ms = compat.milliTimestamp() };
        if (self.advancePodHandshake(&pending) == .pending) {
            self.pending_handshakes.append(self.allocator, pending) catch |err| {
                debugLog("failed to track pending handshake fd={d}: {s}", .{ conn.fd, @errorName(err) });
                compat.closeFd(conn.fd);
            };
        }
    }

    const PodHandshakeProgress = enum { done, pending };

    /// Read what is available of the preamble right now. `.done` means the
    /// connection was dispatched or closed, and the entry must be dropped.
    fn advancePodHandshake(self: *Pod, ph: *PendingPodHandshake) PodHandshakeProgress {
        while (ph.got < ph.buf.len) {
            const n = posix.read(ph.fd, ph.buf[ph.got..]) catch |err| switch (err) {
                error.WouldBlock => return .pending,
                else => {
                    debugLog("reject: handshake read failed fd={d}: {s}", .{ ph.fd, @errorName(err) });
                    compat.closeFd(ph.fd);
                    return .done;
                },
            };
            if (n == 0) {
                debugLog("reject: handshake read failed fd={d}: ConnectionClosed", .{ph.fd});
                compat.closeFd(ph.fd);
                return .done;
            }
            ph.got += n;
        }
        self.dispatchHandshake(core.IpcConnection{ .fd = ph.fd }, ph.buf);
        return .done;
    }

    /// Drive handshakes that could not complete inline. Runs on the periodic
    /// tick, so a peer that trickles (or withholds) its preamble costs latency
    /// for itself instead of freezing the pod.
    fn processPendingHandshakes(self: *Pod) void {
        if (self.pending_handshakes.items.len == 0) return;
        const now = compat.milliTimestamp();
        var i: usize = 0;
        while (i < self.pending_handshakes.items.len) {
            const ph = &self.pending_handshakes.items[i];
            if (self.advancePodHandshake(ph) == .done) {
                _ = self.pending_handshakes.swapRemove(i);
                continue;
            }
            if (now - ph.started_ms > POD_HANDSHAKE_TIMEOUT_MS) {
                debugLog("handshake preamble timed out on fd={d} ({d}/2 bytes)", .{ ph.fd, ph.got });
                compat.closeFd(ph.fd);
                _ = self.pending_handshakes.swapRemove(i);
                continue;
            }
            i += 1;
        }
    }

    fn dispatchHandshake(self: *Pod, conn: core.IpcConnection, handshake: [2]u8) void {
        if (!wire.isProtocolVersionSupported(handshake[1])) {
            debugLog("reject: unsupported protocol version {d} fd={d}", .{ handshake[1], conn.fd });
            var tmp_conn = conn;
            tmp_conn.close();
            return;
        }
        if (wire.isProtocolVersionDeprecated(handshake[1])) {
            debugLog("accept: deprecated protocol version {d} fd={d} (current={d})", .{ handshake[1], conn.fd, wire.PROTOCOL_VERSION });
        }

        if (handshake[0] == wire.POD_HANDSHAKE_SES_VT) {
            debugLog("accept: SES VT client fd={d}", .{conn.fd});
            self.acceptVtClient(conn);
        } else if (handshake[0] == wire.POD_HANDSHAKE_SHP_CTL) {
            debugLog("accept: SHP ctl fd={d}", .{conn.fd});
            self.beginPodRequest(conn, .shp);
        } else if (handshake[0] == wire.POD_HANDSHAKE_AUX_INPUT) {
            debugLog("accept: aux input fd={d}", .{conn.fd});
            self.beginPodRequest(conn, .aux_input);
        } else if (handshake[0] == wire.POD_HANDSHAKE_AUX_OBSERVER) {
            debugLog("accept: aux observer fd={d}", .{conn.fd});
            self.acceptObserver(conn);
        } else if (handshake[0] == wire.POD_HANDSHAKE_AUX_CONTROL) {
            debugLog("accept: share control fd={d}", .{conn.fd});
            self.acceptShareControl(conn);
        } else if (handshake[0] == wire.POD_HANDSHAKE_AUX_READ) {
            debugLog("accept: read control fd={d}", .{conn.fd});
            self.acceptReadControl(conn);
        } else if (handshake[0] == wire.POD_HANDSHAKE_AUX_READ_V2) {
            debugLog("accept: read control v2 fd={d}", .{conn.fd});
            self.acceptReadControlV2(conn);
        } else {
            debugLog("accept: unknown handshake 0x{x:0>2} fd={d}", .{ handshake[0], conn.fd });
            var tmp_conn = conn;
            tmp_conn.close();
        }
    }

    /// Tell SES how many programs are watching, so the rest of hexe can say so.
    ///
    /// Called from every path that can change the set. The uplink compares
    /// against what it last delivered, so calling it redundantly costs a
    /// comparison and calling it from a path that did not actually change
    /// anything is harmless -- which is why every mutation site can just call
    /// it rather than reason about whether it needs to.
    fn publishObservers(self: *Pod) void {
        self.uplink.publishObservers(@intCast(self.observers.items.len), self.share_blocked);
    }

    /// Disconnect everyone watching, and decide whether new ones may arrive.
    ///
    /// Returns the state afterwards. `blocked` is what makes this a stop rather
    /// than a pause: dropping alone leaves the door open behind you.
    fn setShareBlocked(self: *Pod, blocked: bool) wire.PodShareStatus {
        self.share_blocked = blocked;
        if (blocked) {
            for (self.observers.items) |*obs| obs.close();
            self.observers.clearRetainingCapacity();
            debugLog("share blocked: dropped all observers", .{});
        }
        self.publishObservers();
        return .{
            .observers = @intCast(self.observers.items.len),
            .blocked = @intFromBool(self.share_blocked),
        };
    }

    /// The share control channel (⑥): one command byte in, one status out.
    ///
    /// Deliberately tiny and synchronous. The bounded read is short because
    /// this runs on the pod's event loop, which must keep draining the PTY --
    /// a caller that opens the channel and then says nothing must not be able
    /// to hold the shell still. Callers send handshake and command in one
    /// write, so in practice the byte is already buffered.
    fn acceptShareControl(self: *Pod, conn: core.IpcConnection) void {
        var ctl = conn;
        defer ctl.close();

        var cmd_buf: [1]u8 = undefined;
        wire.readExactTimeout(ctl.fd, &cmd_buf, SHARE_CTL_TIMEOUT_MS) catch |err| {
            debugLog("share control: no command byte on fd={d}: {s}", .{ ctl.fd, @errorName(err) });
            return;
        };

        const status = switch (@as(wire.PodShareCmd, @enumFromInt(cmd_buf[0]))) {
            .block => self.setShareBlocked(true),
            .allow => self.setShareBlocked(false),
            else => wire.PodShareStatus{
                .observers = @intCast(self.observers.items.len),
                .blocked = @intFromBool(self.share_blocked),
            },
        };
        wire.writeAllTimeout(ctl.fd, std.mem.asBytes(&status), SHARE_CTL_TIMEOUT_MS) catch |err| {
            debugLog("share control: reply failed on fd={d}: {s}", .{ ctl.fd, @errorName(err) });
        };
    }

    /// Answer a read of this pane's text directly from the resident pod VT.
    /// Password mode reads as empty.
    fn acceptReadControl(self: *Pod, conn: core.IpcConnection) void {
        var ctl = conn;
        defer ctl.close();

        var req: wire.PodReadRequest = undefined;
        wire.readExactTimeout(ctl.fd, std.mem.asBytes(&req), SHARE_CTL_TIMEOUT_MS) catch |err| {
            debugLog("read control: no request on fd={d}: {s}", .{ ctl.fd, @errorName(err) });
            return;
        };

        const mode = req.readMode() orelse {
            self.replyRead(ctl.fd, .unreadable, false, "");
            return;
        };
        const fmt: core.vt.ghostty.formatter.Format = switch (req.readFormat() orelse .plain) {
            .plain => .plain,
            .vt => .vt,
            .html => .html,
        };
        const truncated = self.scrollback_truncated;

        if (self.password_mode or !self.has_vt_output) {
            switch (mode) {
                .lines => self.replyRead(ctl.fd, .ok, false, ""),
                .commands => self.replyRead(ctl.fd, .no_marks, false, ""),
            }
            return;
        }

        const count: usize = req.count;
        const text = switch (mode) {
            .lines => core.prompt_marks.lastLinesFormattedAlloc(self.allocator, self.vt, count, fmt),
            .commands => core.prompt_marks.lastCommandsFormattedAlloc(self.allocator, self.vt, count, fmt),
        } catch |err| {
            debugLog("read control: extract failed: {s}", .{@errorName(err)});
            self.replyRead(ctl.fd, .unreadable, false, "");
            return;
        };
        defer if (text) |t| self.allocator.free(t);

        if (text) |t| {
            self.replyRead(ctl.fd, .ok, truncated, t);
        } else {
            self.replyRead(ctl.fd, .no_marks, truncated, "");
        }
    }

    fn buildReadMetaReply(self: *Pod, outcome: wire.PodReadOutcome, text_len: usize) wire.PodReadReplyV2 {
        const meta = core.prompt_marks.collectMeta(self.vt);
        var flags: u8 = 0;
        if (self.scrollback_truncated) flags |= wire.PodReadFlag.truncated;
        if (meta.alt_screen) flags |= wire.PodReadFlag.alt_screen;
        if (meta.command_running) flags |= wire.PodReadFlag.command_running;
        if (meta.has_marks) flags |= wire.PodReadFlag.has_marks;
        if (meta.last_exit_code != null) flags |= wire.PodReadFlag.has_exit_code;
        if (self.password_mode) flags |= wire.PodReadFlag.password_mode;
        return .{
            .outcome = @intFromEnum(outcome),
            .flags = flags,
            .status = @intFromEnum(self.status_state.status),
            .cols = meta.cols,
            .rows = meta.rows,
            .cursor_x = meta.cursor_x,
            .cursor_y = meta.cursor_y,
            .total_rows = meta.total_rows,
            .prompt_seq = meta.prompt_seq,
            .command_end_seq = meta.command_end_seq,
            .last_exit_code = meta.last_exit_code orelse 0,
            .text_len = @intCast(text_len),
        };
    }

    fn writeReadReplyV2(self: *Pod, fd: posix.fd_t, outcome: wire.PodReadOutcome, text: []const u8) void {
        const reply = self.buildReadMetaReply(outcome, text.len);
        wire.writeAllTimeout(fd, std.mem.asBytes(&reply), SHARE_CTL_TIMEOUT_MS) catch |err| {
            debugLog("read control v2: reply header failed: {s}", .{@errorName(err)});
            return;
        };
        if (text.len == 0) return;
        wire.writeAllTimeout(fd, text, SHARE_CTL_TIMEOUT_MS) catch |err| {
            debugLog("read control v2: reply body failed: {s}", .{@errorName(err)});
        };
    }

    /// Answer a structured v2 read request (rows, viewport, all, prompts, current_prompt, or meta).
    fn acceptReadControlV2(self: *Pod, conn: core.IpcConnection) void {
        var ctl = conn;
        defer ctl.close();

        var req: wire.PodReadRequestV2 = undefined;
        wire.readExactTimeout(ctl.fd, std.mem.asBytes(&req), SHARE_CTL_TIMEOUT_MS) catch |err| {
            debugLog("read control v2: no request on fd={d}: {s}", .{ ctl.fd, @errorName(err) });
            return;
        };

        const mode = req.readMode() orelse {
            self.writeReadReplyV2(ctl.fd, .unreadable, "");
            return;
        };
        const fmt: core.vt.ghostty.formatter.Format = switch (req.readFormat() orelse .plain) {
            .plain => .plain,
            .vt => .vt,
            .html => .html,
        };

        if (mode == .meta) {
            self.writeReadReplyV2(ctl.fd, .ok, "");
            return;
        }

        if (self.password_mode or !self.has_vt_output) {
            switch (mode) {
                .commands, .prompts, .current_prompt => self.writeReadReplyV2(ctl.fd, .no_marks, ""),
                else => self.writeReadReplyV2(ctl.fd, .ok, ""),
            }
            return;
        }

        switch (mode) {
            .lines => {
                const text = core.prompt_marks.lastLinesOffsetFormattedAlloc(self.allocator, self.vt, req.count, req.offset, fmt) catch {
                    self.writeReadReplyV2(ctl.fd, .unreadable, "");
                    return;
                };
                defer if (text) |t| self.allocator.free(t);
                self.writeReadReplyV2(ctl.fd, .ok, text orelse "");
            },
            .commands => {
                const text = core.prompt_marks.lastCommandsFormattedAlloc(self.allocator, self.vt, req.count, fmt) catch {
                    self.writeReadReplyV2(ctl.fd, .unreadable, "");
                    return;
                };
                defer if (text) |t| self.allocator.free(t);
                if (text) |t| self.writeReadReplyV2(ctl.fd, .ok, t) else self.writeReadReplyV2(ctl.fd, .no_marks, "");
            },
            .viewport => {
                const text = core.prompt_marks.viewportFormattedAlloc(self.allocator, self.vt, fmt) catch {
                    self.writeReadReplyV2(ctl.fd, .unreadable, "");
                    return;
                };
                defer self.allocator.free(text);
                self.writeReadReplyV2(ctl.fd, .ok, text);
            },
            .all => {
                const text = core.prompt_marks.allFormattedAlloc(self.allocator, self.vt, fmt) catch {
                    self.writeReadReplyV2(ctl.fd, .unreadable, "");
                    return;
                };
                defer self.allocator.free(text);
                self.writeReadReplyV2(ctl.fd, .ok, text);
            },
            .range => {
                const text = core.prompt_marks.rowRangeFormattedAlloc(self.allocator, self.vt, req.range_start, req.range_end, fmt) catch {
                    self.writeReadReplyV2(ctl.fd, .unreadable, "");
                    return;
                };
                defer self.allocator.free(text);
                self.writeReadReplyV2(ctl.fd, .ok, text);
            },
            .prompts => {
                const blocks = core.prompt_marks.lastCommandBlocksAlloc(self.allocator, self.vt, req.count) catch {
                    self.writeReadReplyV2(ctl.fd, .unreadable, "");
                    return;
                };
                if (blocks) |b| {
                    defer core.prompt_marks.freeCommandBlocks(self.allocator, b);
                    const json = core.prompt_marks.formatCommandBlocksJsonAlloc(self.allocator, b) catch {
                        self.writeReadReplyV2(ctl.fd, .unreadable, "");
                        return;
                    };
                    defer self.allocator.free(json);
                    self.writeReadReplyV2(ctl.fd, .ok, json);
                } else {
                    self.writeReadReplyV2(ctl.fd, .no_marks, "");
                }
            },
            .current_prompt => {
                const cur_opt = core.prompt_marks.currentPromptAlloc(self.allocator, self.vt) catch {
                    self.writeReadReplyV2(ctl.fd, .unreadable, "");
                    return;
                };
                if (cur_opt) |cur_val| {
                    var cur = cur_val;
                    defer cur.deinit(self.allocator);
                    const json = core.prompt_marks.formatCurrentPromptJsonAlloc(self.allocator, cur) catch {
                        self.writeReadReplyV2(ctl.fd, .unreadable, "");
                        return;
                    };
                    defer self.allocator.free(json);
                    self.writeReadReplyV2(ctl.fd, .ok, json);
                } else {
                    self.writeReadReplyV2(ctl.fd, .no_marks, "");
                }
            },
            .meta => unreachable,
        }
    }

    fn replyRead(
        self: *Pod,
        fd: posix.fd_t,
        outcome: wire.PodReadOutcome,
        truncated: bool,
        text: []const u8,
    ) void {
        _ = self;
        var reply: wire.PodReadReply = .{
            .outcome = @intFromEnum(outcome),
            .truncated = @intFromBool(truncated),
            .text_len = @intCast(text.len),
        };
        wire.writeAllTimeout(fd, std.mem.asBytes(&reply), SHARE_CTL_TIMEOUT_MS) catch |err| {
            debugLog("read control: reply header failed: {s}", .{@errorName(err)});
            return;
        };
        if (text.len == 0) return;
        wire.writeAllTimeout(fd, text, SHARE_CTL_TIMEOUT_MS) catch |err| {
            debugLog("read control: reply body failed: {s}", .{@errorName(err)});
        };
    }

    /// Say why, then hang up. Best effort: a caller that has already gone away
    /// is exactly the case where the refusal does not matter.
    fn refuse(conn: *core.IpcConnection, why: pod_protocol.Refusal) void {
        const reason: [1]u8 = .{@intFromEnum(why)};
        pod_protocol.writeFrameBounded(conn, .refused, &reason, CLIENT_WRITE_TIMEOUT_MS) catch {};
        conn.close();
    }

    fn acceptObserver(self: *Pod, conn: core.IpcConnection) void {
        var obs_conn = conn;
        if (self.share_blocked) {
            debugLog("reject observer fd={d}: sharing is blocked for this pane", .{conn.fd});
            refuse(&obs_conn, .blocked);
            return;
        }
        if (self.observers.items.len >= MAX_OBSERVERS) {
            debugLog("reject observer fd={d}: observer limit ({d}) reached", .{ conn.fd, MAX_OBSERVERS });
            refuse(&obs_conn, .at_capacity);
            return;
        }
        setNonBlocking(conn.fd);

        if (self.vt.width > 0 and self.vt.height > 0) {
            var dim: [4]u8 = undefined;
            std.mem.writeInt(u16, dim[0..2], self.vt.width, .big);
            std.mem.writeInt(u16, dim[2..4], self.vt.height, .big);
            pod_protocol.writeFrameBounded(&obs_conn, .resize, &dim, CLIENT_WRITE_TIMEOUT_MS) catch {
                var tmp = obs_conn;
                tmp.close();
                return;
            };
        }
        if (self.password_mode) {
            const flag: [1]u8 = .{1};
            pod_protocol.writeFrameBounded(&obs_conn, .password_mode, &flag, CLIENT_WRITE_TIMEOUT_MS) catch {
                var tmp = obs_conn;
                tmp.close();
                return;
            };
        }

        if (!self.password_mode and self.has_vt_output) {
            if (self.vt.formatVtReplay(self.allocator)) |vt_bytes| {
                defer self.allocator.free(vt_bytes);
                var off: usize = 0;
                while (off < vt_bytes.len) {
                    const chunk = @min(@as(usize, 16 * 1024), vt_bytes.len - off);
                    pod_protocol.writeFrameBounded(&obs_conn, .output, vt_bytes[off .. off + chunk], CLIENT_WRITE_TIMEOUT_MS) catch {
                        var tmp = obs_conn;
                        tmp.close();
                        return;
                    };
                    off += chunk;
                }
            } else |err| {
                debugLog("acceptObserver: formatVtReplay failed: {s}", .{@errorName(err)});
            }
        }
        pod_protocol.writeFrameBounded(&obs_conn, .backlog_end, &[_]u8{}, CLIENT_WRITE_TIMEOUT_MS) catch {
            var tmp = obs_conn;
            tmp.close();
            return;
        };

        self.observers.append(obs_conn) catch {
            var tmp = obs_conn;
            tmp.close();
            return;
        };

        self.uplink.forceRefresh();
        self.uplink.tick(self.pty.child_pid, true);
        self.publishObservers();
    }

    fn broadcastToObservers(self: *Pod, frame_type: pod_protocol.FrameType, data: []const u8) void {
        if (self.password_mode) return;
        self.broadcastControlToObservers(frame_type, data);
    }

    fn broadcastControlToObservers(self: *Pod, frame_type: pod_protocol.FrameType, data: []const u8) void {
        var dropped = false;
        var i: usize = 0;
        while (i < self.observers.items.len) {
            const obs = &self.observers.items[i];
            pod_protocol.writeFrameBounded(obs, frame_type, data, CLIENT_WRITE_TIMEOUT_MS) catch {
                obs.close();
                _ = self.observers.swapRemove(i);
                dropped = true;
                continue;
            };
            i += 1;
        }
        if (dropped) self.publishObservers();
    }

    fn podScrollbackRows(self: *const Pod) i64 {
        const screen = self.vt.terminal.screens.active;
        const total: i64 = @intCast(screen.pages.total_rows);
        const active: i64 = @intCast(screen.pages.rows);
        return @max(@as(i64, 0), total - active);
    }

    fn feedPodVtPlain(self: *Pod, data: []const u8) void {
        if (data.len == 0) return;
        if (self.pane_layers.captureOverlayBytes(data, self.vt.inAltScreen())) return;
        self.vt.feed(data) catch {};
    }

    fn applyPodOsc(self: *Pod, seq: []const u8) bool {
        const semi = std.mem.indexOfScalar(u8, seq, ';') orelse return false;
        const code = std.fmt.parseInt(u32, seq[0..semi], 10) catch return false;
        const params = seq[semi + 1 ..];

        if (code == 44200) {
            const cur = self.vt.getCursor();
            const sb = self.podScrollbackRows();
            _ = self.pane_layers.applyOsc44200(params, self.vt.inAltScreen(), cur.x, cur.y, sb, self.vt.width, self.vt.height);
            return true;
        }
        if (code == 44201) {
            self.pane_layers.applyOsc44201(params, self.vt.inAltScreen());
            return true;
        }
        if (code == 44205) {
            self.pane_layers.applyOsc44205(params, self.vt.inAltScreen());
            return true;
        }
        if (self.pane_layers.isCapturingOverlay(self.vt.inAltScreen())) {
            return false;
        }
        if (code == 44104) {
            const cur = self.vt.getCursor();
            _ = self.pane_layers.applyOsc44104(params, self.vt.inAltScreen(), cur.y, self.vt.width, self.vt.height);
            return true;
        }
        if (code == 44300) {
            self.pane_layers.applyOsc44300(params, self.vt.inAltScreen());
            return true;
        }
        if (code == 44600) {
            return self.pane_layers.applyOsc44600(params, self.vt.inAltScreen());
        }

        if (code == core.stretch.OSC) {
            switch (self.vt.stretch.apply(params)) {
                .ignore, .have => {},
                .begin => self.vt.stretchBegin(),
                .end => self.vt.stretchEnd(),
                .fill => |id| self.vt.printStretchFill(id),
            }
            return true;
        }
        if (code == core.pane_status.OSC) {
            const now_ms = core.compat.milliTimestamp();
            switch (self.status_state.applyOsc(params, false, now_ms)) {
                .ignore, .have => {},
                .changed => |ch| {
                    var ev_buf: [320]u8 = undefined;
                    var out: std.ArrayList(u8) = .empty;
                    defer out.deinit(self.allocator);
                    out.appendSlice(self.allocator, "{\"kind\":\"status_changed\",\"status\":\"") catch return true;
                    out.appendSlice(self.allocator, ch.status.toString()) catch return true;
                    out.appendSlice(self.allocator, "\",\"note\":") catch return true;
                    core.prompt_marks.appendJsonString(self.allocator, &out, self.status_state.note() orelse "") catch return true;
                    out.append(self.allocator, '}') catch return true;
                    _ = &ev_buf;
                    self.broadcastToObservers(.event, out.items);
                },
            }
            return true;
        }
        return false;
    }

    fn abortsPodOsc(b: u8) bool {
        return switch (b) {
            0x18, 0x1a, 0x0a, 0x0d => true,
            else => false,
        };
    }

    fn feedPodVt(self: *Pod, data: []const u8) void {
        if (self.osc_state == .idle and std.mem.indexOfScalar(u8, data, 0x1b) == null) {
            self.feedPodVtPlain(data);
            return;
        }

        var plain_start: usize = 0;
        var i: usize = 0;
        while (i < data.len) : (i += 1) {
            const b = data[i];
            switch (self.osc_state) {
                .idle => {
                    if (b == 0x1b) {
                        if (i > plain_start) self.feedPodVtPlain(data[plain_start..i]);
                        self.osc_state = .saw_esc;
                        plain_start = i + 1;
                    }
                },
                .saw_esc => {
                    if (b == ']') {
                        self.osc_len = 0;
                        self.osc_state = .in_osc;
                        plain_start = i + 1;
                    } else if (b == 0x1b) {
                        const esc = [_]u8{0x1b};
                        self.feedPodVtPlain(&esc);
                        plain_start = i + 1;
                    } else {
                        const esc_pair = [_]u8{ 0x1b, b };
                        self.feedPodVtPlain(&esc_pair);
                        self.osc_state = .idle;
                        plain_start = i + 1;
                    }
                },
                .in_osc => {
                    if (abortsPodOsc(b)) {
                        self.osc_len = 0;
                        self.osc_state = .idle;
                        const cur = [_]u8{b};
                        self.feedPodVtPlain(&cur);
                        plain_start = i + 1;
                    } else if (b == 0x07) {
                        const seq = self.osc_buf[0..self.osc_len];
                        if (!self.applyPodOsc(seq)) {
                            self.feedPodVtPlain("\x1b]");
                            self.feedPodVtPlain(seq);
                            const term = [_]u8{b};
                            self.feedPodVtPlain(&term);
                        }
                        self.osc_len = 0;
                        self.osc_state = .idle;
                        plain_start = i + 1;
                    } else if (b == 0x1b) {
                        self.osc_state = .in_osc_esc;
                        plain_start = i + 1;
                    } else if (self.osc_len < self.osc_buf.len) {
                        self.osc_buf[self.osc_len] = b;
                        self.osc_len += 1;
                        plain_start = i + 1;
                    } else {
                        self.feedPodVtPlain("\x1b]");
                        self.feedPodVtPlain(self.osc_buf[0..self.osc_len]);
                        const cur = [_]u8{b};
                        self.feedPodVtPlain(&cur);
                        self.osc_len = 0;
                        self.osc_state = .idle;
                        plain_start = i + 1;
                    }
                },
                .in_osc_esc => {
                    if (b == '\\') {
                        const seq = self.osc_buf[0..self.osc_len];
                        if (!self.applyPodOsc(seq)) {
                            self.feedPodVtPlain("\x1b]");
                            self.feedPodVtPlain(seq);
                            self.feedPodVtPlain("\x1b\\");
                        }
                        self.osc_len = 0;
                        self.osc_state = .idle;
                        plain_start = i + 1;
                    } else if (abortsPodOsc(b)) {
                        self.osc_len = 0;
                        self.osc_state = .idle;
                        const cur = [_]u8{b};
                        self.feedPodVtPlain(&cur);
                        plain_start = i + 1;
                    } else {
                        self.feedPodVtPlain("\x1b]");
                        self.feedPodVtPlain(self.osc_buf[0..self.osc_len]);
                        const esc_pair = [_]u8{ 0x1b, b };
                        self.feedPodVtPlain(&esc_pair);
                        self.osc_len = 0;
                        self.osc_state = .idle;
                        plain_start = i + 1;
                    }
                },
            }
        }
        if (self.osc_state == .idle and plain_start < data.len) {
            self.feedPodVtPlain(data[plain_start..]);
        }
    }

    fn broadcastPodVtEvents(self: *Pod) void {
        var ev_buf: [32]core.vt.VtEvent = undefined;
        const events = self.vt.takeVtEvents(&ev_buf);
        for (events) |ev| {
            var json_buf: [128]u8 = undefined;
            const payload: ?[]const u8 = switch (ev) {
                .prompt_start => std.fmt.bufPrint(&json_buf, "{{\"kind\":\"prompt_start\",\"seq\":{d}}}", .{self.vt.prompt_seq}) catch null,
                .command_end => |ce| if (ce.exit_code) |code|
                    std.fmt.bufPrint(&json_buf, "{{\"kind\":\"command_end\",\"seq\":{d},\"exit_code\":{d}}}", .{ self.vt.command_end_seq, code }) catch null
                else
                    std.fmt.bufPrint(&json_buf, "{{\"kind\":\"command_end\",\"seq\":{d},\"exit_code\":null}}", .{self.vt.command_end_seq}) catch null,
                else => null,
            };
            if (payload) |p| self.broadcastToObservers(.event, p);
        }
    }

    fn processPtyOutput(self: *Pod, data: []const u8) void {
        self.scanOutputMetadata(data);
        if (!self.password_mode and data.len > 0) {
            const pri_before = if (self.vt.terminal.screens.get(.primary)) |s| s.pages.pages.first else null;
            self.feedPodVt(data);
            self.has_vt_output = true;
            if (self.vt.terminal.screens.get(.primary)) |s| {
                if (pri_before != null and s.pages.pages.first != pri_before and s.pages.total_rows > s.pages.rows) {
                    self.scrollback_truncated = true;
                }
            }
            self.broadcastPodVtEvents();
        }
        if (self.client != null) {
            if (self.enqueueClientFrame(.output, data)) {
                self.flushClientWriteBuf();
            }
        } else if (self.observers.items.len == 0) {
            debugLog("processPtyOutput: no client, data goes to pod VT only ({d} bytes)", .{data.len});
        }
        self.broadcastToObservers(.output, data);
    }

    fn flushRemainingPtyOutput(self: *Pod, io_buf: []u8) void {
        while (true) {
            const n = self.pty.read(io_buf) catch |err| switch (err) {
                error.WouldBlock => return,
                else => {
                    debugLog("flushRemainingPtyOutput: read error: {s}", .{@errorName(err)});
                    return;
                },
            };
            if (n == 0) return;
            self.processPtyOutput(io_buf[0..n]);
        }
    }

    fn applyResize(self: *Pod, payload: []const u8) void {
        if (payload.len < 4) return;
        const cols = std.mem.readInt(u16, payload[0..2], .big);
        const rows = std.mem.readInt(u16, payload[2..4], .big);
        const cell = buffering.cellSizeFromResize(payload);
        const force_winch = self.force_winch_on_resize;
        self.force_winch_on_resize = false;
        self.pty.setSizeNotify(cols, rows, cell.w, cell.h, force_winch) catch |err| {
            debugLog("applyResize: pty resize to {d}x{d} failed: {s}", .{ cols, rows, @errorName(err) });
        };
        if (cols > 0 and rows > 0) {
            if (cell.w > 0 and cell.h > 0) {
                _ = core.vt.setCellPixels(cell.w, cell.h);
            }
            const pre_srow = self.podScrollbackRows() + @as(i64, @intCast(self.vt.getCursor().y));
            self.vt.resize(cols, rows) catch |err| {
                debugLog("applyResize: vt resize to {d}x{d} failed: {s}", .{ cols, rows, @errorName(err) });
            };
            const post_srow = self.podScrollbackRows() + @as(i64, @intCast(self.vt.getCursor().y));
            self.pane_layers.shiftAnchorSrows(post_srow - pre_srow);
            self.vt.applyCellPixels();
            var dim: [4]u8 = undefined;
            std.mem.writeInt(u16, dim[0..2], cols, .big);
            std.mem.writeInt(u16, dim[2..4], rows, .big);
            self.broadcastControlToObservers(.resize, &dim);
        }
    }

    fn handleFrame(self: *Pod, frame: pod_protocol.Frame) void {
        switch (frame.frame_type) {
            .input => {
                self.applyInputFrame(frame.payload);
            },
            .resize => self.applyResize(frame.payload),
            .password_mode => {
                if (frame.payload.len < 1) return;
                self.setPasswordMode(frame.payload[0] != 0);
            },
            else => {},
        }
    }

    /// Apply a mux→pod input frame, deduplicating replays across a VT reconnect.
    ///
    /// The 16-byte prefix is `[epoch:u64][seq:u64]` (little-endian). The pod is
    /// the dedup authority because it is the only process that survives every
    /// reconnect trigger (frontend slow, VT-overflow drop, daemon crash):
    ///   - different epoch → a NEW frontend (reattach): adopt it, apply.
    ///   - seq <= last_seq  → already applied (a replay): DROP.
    ///   - else             → apply, advance last_seq.
    /// This makes input exactly-once: the frontend re-sends its replay ring on
    /// reconnect, and anything already delivered here is dropped.
    fn applyInputFrame(self: *Pod, payload: []const u8) void {
        if (payload.len < INPUT_SEQ_PREFIX_LEN) {
            // Malformed (a v4 frontend always prefixes). Drop rather than write
            // partial/garbage bytes to the shell.
            debugLog("applyInputFrame: input frame too short ({d} bytes), dropping", .{payload.len});
            return;
        }
        const epoch = std.mem.readInt(u64, payload[0..8], .little);
        const seq = std.mem.readInt(u64, payload[8..16], .little);
        const real = payload[INPUT_SEQ_PREFIX_LEN..];

        if (!self.input_dedup.accept(epoch, seq)) return; // replayed duplicate
        if (real.len > 0) self.queuePtyWrite(real);
    }

    fn acceptVtClient(self: *Pod, conn: core.IpcConnection) void {
        debugLog("acceptVtClient: fd={d} replacing={}", .{ conn.fd, self.client != null });
        self.dropClient();

        setNonBlocking(conn.fd);
        self.client = conn;
        self.client_gen +%= 1;

        wire.writeControlTimeout(conn.fd, .ok, &.{}, CLIENT_WRITE_TIMEOUT_MS) catch {
            debugLog("acceptVtClient: failed to send ack, closing fd={d}", .{conn.fd});
            self.dropClient();
            return;
        };
        const is_reattach = self.vt_client_ever_attached;
        self.vt_client_ever_attached = true;
        if (is_reattach or self.has_vt_output) {
            self.force_winch_on_resize = true;
        }
        self.reader.reset();

        if (!self.password_mode and self.has_vt_output) {
            if (self.vt.encodeSnapshot(self.allocator)) |snap| {
                defer self.allocator.free(snap);
                debugLog("acceptVtClient: streaming snapshot ({d} bytes)", .{snap.len});
                var off: usize = 0;
                while (off < snap.len) {
                    const chunk = @min(SNAPSHOT_CHUNK_BYTES, snap.len - off);
                    if (!self.enqueueClientFrame(.snapshot, snap[off .. off + chunk])) return;
                    off += chunk;
                }
            } else |err| {
                debugLog("acceptVtClient: snapshot encode failed ({s}), falling back to VT replay", .{@errorName(err)});
                if (self.vt.formatVtReplay(self.allocator)) |vt_bytes| {
                    defer self.allocator.free(vt_bytes);
                    var off: usize = 0;
                    while (off < vt_bytes.len) {
                        const chunk = @min(@as(usize, 16 * 1024), vt_bytes.len - off);
                        if (!self.enqueueClientFrame(.output, vt_bytes[off .. off + chunk])) return;
                        off += chunk;
                    }
                } else |_| {}
            }
            if (self.pane_layers.hasAny()) {
                if (self.pane_layers.encodeSnapshot(self.allocator)) |layer_snap| {
                    defer self.allocator.free(layer_snap);
                    if (!self.enqueueClientFrame(.layers, layer_snap)) return;
                } else |_| {}
            }
        }
        if (!self.enqueueClientFrame(.backlog_end, &[_]u8{})) return;
        self.flushClientWriteBuf();

        self.uplink.forceRefresh();
        self.uplink.tick(self.pty.child_pid, true);
    }

    /// Register a one-shot request connection, trying to complete it inline so
    /// a peer that already wrote its request pays no extra latency.
    fn beginPodRequest(self: *Pod, conn: core.IpcConnection, kind: PendingRequestKind) void {
        if (self.pending_requests.items.len >= MAX_PENDING_HANDSHAKES) {
            debugLog("reject pod request fd={d}: pending request limit ({d}) reached", .{ conn.fd, MAX_PENDING_HANDSHAKES });
            var tmp = conn;
            tmp.close();
            return;
        }
        var pending = PendingPodRequest{
            .fd = conn.fd,
            .kind = kind,
            .reader = switch (kind) {
                .shp => core.StreamReader.init(@sizeOf(wire.ControlHeader), shpPayloadLen),
                .aux_input => core.StreamReader.init(5, auxPayloadLen),
            },
            .started_ms = compat.milliTimestamp(),
        };
        if (self.advancePodRequest(&pending) == .pending) {
            self.pending_requests.append(self.allocator, pending) catch |err| {
                debugLog("failed to track pending request fd={d}: {s}", .{ conn.fd, @errorName(err) });
                pending.reader.deinit(self.allocator);
                compat.closeFd(conn.fd);
            };
        }
    }

    /// Read what is available of a one-shot request. `.done` means the
    /// connection was served or dropped and its entry must go.
    fn advancePodRequest(self: *Pod, pr: *PendingPodRequest) PodHandshakeProgress {
        var scratch: [POD_REQUEST_BUF_LEN]u8 = undefined;
        while (true) {
            switch (pr.reader.next(pr.fd, &scratch, self.allocator)) {
                .none => return .pending,
                .closed, .failed => {
                    self.finishPodRequest(pr);
                    return .done;
                },
                .oversize => |len| {
                    debugLog("pod request: frame too large len={d} fd={d}", .{ len, pr.fd });
                    self.finishPodRequest(pr);
                    return .done;
                },
                .frame => |frame| {
                    switch (pr.kind) {
                        .shp => {
                            self.handleShpRequest(frame.hdr, frame.payload);
                            self.finishPodRequest(pr);
                            return .done;
                        },
                        .aux_input => {
                            self.handleAuxInputRequest(frame.hdr, frame.payload);
                            continue;
                        },
                    }
                },
            }
        }
    }

    fn finishPodRequest(self: *Pod, pr: *PendingPodRequest) void {
        pr.reader.deinit(self.allocator);
        compat.closeFd(pr.fd);
    }

    /// Drive one-shot requests that could not complete inline, from the
    /// periodic tick.
    fn processPendingRequests(self: *Pod) void {
        if (self.pending_requests.items.len == 0) return;
        const now = compat.milliTimestamp();
        var i: usize = 0;
        while (i < self.pending_requests.items.len) {
            const pr = &self.pending_requests.items[i];
            if (self.advancePodRequest(pr) == .done) {
                _ = self.pending_requests.swapRemove(i);
                continue;
            }
            if (now - pr.started_ms > POD_HANDSHAKE_TIMEOUT_MS) {
                debugLog("pod request timed out fd={d}", .{pr.fd});
                self.finishPodRequest(pr);
                _ = self.pending_requests.swapRemove(i);
                continue;
            }
            i += 1;
        }
    }

    /// Act on a fully-buffered SHP request. Takes bytes, never an fd, so it
    /// cannot block the pod.
    fn handleShpRequest(self: *Pod, hdr_bytes: []const u8, payload: []const u8) void {
        const hdr = std.mem.bytesToValue(wire.ControlHeader, hdr_bytes[0..@sizeOf(wire.ControlHeader)]);
        const msg_type: wire.MsgType = @enumFromInt(hdr.msg_type);
        if (msg_type != .shp_shell_event or payload.len < @sizeOf(wire.ShpShellEvent)) return;

        const evt = std.mem.bytesToValue(wire.ShpShellEvent, payload[0..@sizeOf(wire.ShpShellEvent)]);
        const trail = payload[@sizeOf(wire.ShpShellEvent)..];

        // Cross-validate the STRUCT's declared lengths against the frame's.
        // Without this a peer could declare a payload of 21 bytes and cmd_len
        // of 8000, then have the pod forward an event to SES whose trail
        // lengths disagreed with the header it was given.
        const trail_len: usize = @as(usize, evt.cmd_len) + @as(usize, evt.cwd_len);
        if (trail_len != trail.len) {
            debugLog("shp: trail length mismatch (struct={d} frame={d})", .{ trail_len, trail.len });
            return;
        }

        if (!self.uplink.ensureConnected()) return;
        const uplink_fd = self.uplink.fd orelse return;
        wire.writeControlWithTrailTimeout(uplink_fd, .shell_event, std.mem.asBytes(&evt), trail, CLIENT_WRITE_TIMEOUT_MS) catch {
            self.uplink.disconnect();
        };
    }

    /// Act on a fully-buffered aux-input frame.
    fn handleAuxInputRequest(self: *Pod, hdr_bytes: []const u8, payload: []const u8) void {
        const frame_type_byte = hdr_bytes[0];
        if (frame_type_byte == @intFromEnum(pod_protocol.FrameType.input)) {
            self.queuePtyWrite(payload);
        } else if (frame_type_byte == @intFromEnum(pod_protocol.FrameType.output)) {
            // Inject bytes into the pane's output as if the child had written
            // them: they reach the frontend AND land in the backlog, so a
            // reattach replays them. `hexe palette set` rides this rather than
            // reaching into frontend state, which keeps one code path for
            // CLI-driven and app-driven changes (PLAN.md M5).
            //
            // The pod still does not parse them. It gains no capability the
            // existing aux `.input` path did not already have — that one writes
            // to the child's stdin, which is strictly more powerful.
            self.processPtyOutput(payload);
        } else if (frame_type_byte == @intFromEnum(pod_protocol.FrameType.resize) and payload.len >= 4) {
            self.applyResize(payload);
        }
    }

    fn lastOsc7Cwd(self: *Pod) ?[]const u8 {
        return self.osc7_cwd;
    }

    fn scanOsc7(self: *Pod, data: []const u8) void {
        var new_cwd: ?[]const u8 = null;
        self.osc7_scanner.feed(data, &new_cwd);
        if (new_cwd) |path| {
            // Store a copy of the path
            const copy = self.allocator.dupe(u8, path) catch |err| {
                debugLog("scanOsc7: failed to allocate cwd path: {s}", .{@errorName(err)});
                return;
            };
            if (self.osc7_cwd) |old| self.allocator.free(old);
            self.osc7_cwd = copy;
        }
    }

    fn scanOutputMetadata(self: *Pod, data: []const u8) void {
        if (!self.shouldScanOutputMetadata(data)) return;
        self.scanOsc7(data);
    }

    fn shouldScanOutputMetadata(self: *const Pod, data: []const u8) bool {
        if (data.len == 0) return false;
        if (!self.osc7_scanner.isIdle()) return true;
        return std.mem.indexOfScalar(u8, data, 0x1b) != null;
    }
};

fn podFrameCallback(ctx: *anyopaque, frame: pod_protocol.Frame) void {
    const pod: *Pod = @ptrCast(@alignCast(ctx));
    pod.handleFrame(frame);
}

test "password mode clears pod VT state on enter" {
    var vt: core.VT = undefined;
    try vt.initWithOptions(std.testing.allocator, 40, 8, .{
        .max_scrollback_bytes = POD_SCROLLBACK_BYTES,
        .continuation_max_bytes = core.vt.SNAPSHOT_MAX_CONTINUATION_BYTES,
        .enable_kitty_responses = false,
    });
    defer vt.deinit();
    try vt.feed("secret-ish");

    var has_output = true;
    var truncated = true;
    var password_mode = false;
    applyPasswordMode(&vt, &has_output, &truncated, &password_mode, true);

    try std.testing.expect(password_mode);
    try std.testing.expect(!has_output);
    try std.testing.expect(!truncated);
    const text = try vt.formatSelection(std.testing.allocator, null, .plain, true);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqual(@as(usize, 0), text.len);
}

test "feedPodVt ignores UTF-8 0x9d bytes and aborts unterminated OSC on newline" {
    const alloc = std.testing.allocator;
    const vt = try alloc.create(core.VT);
    defer alloc.destroy(vt);
    try vt.initWithOptions(alloc, 40, 8, .{
        .max_scrollback_bytes = POD_SCROLLBACK_BYTES,
        .continuation_max_bytes = core.vt.SNAPSHOT_MAX_CONTINUATION_BYTES,
        .enable_kitty_responses = false,
    });
    defer vt.deinit();

    var pod: Pod = undefined;
    pod.allocator = alloc;
    pod.vt = vt;
    pod.osc_state = .idle;
    pod.osc_len = 0;

    // U+276F '❯' encodes as E2 9D AF; 0x9d must not open an OSC capture.
    pod.feedPodVt("prompt \xe2\x9d\xaf ok\r\n");
    pod.feedPodVt("\x1b]999;unterminated\r\nrecovered");

    const text = try vt.formatSelection(alloc, null, .plain, true);
    defer alloc.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "ok") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "recovered") != null);
}
