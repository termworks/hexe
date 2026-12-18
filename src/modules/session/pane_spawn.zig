const std = @import("std");
const posix = std.posix;
const core = @import("core");
const compat = core.compat;
const ipc = core.ipc;
const wire = core.wire;
const ses = @import("main.zig");
const store_mod = @import("store.zig");

pub const SpawnResult = struct {
    pod_pid: posix.pid_t,
    child_pid: posix.pid_t,
    /// The pane's environment file; the caller puts it on the `Pane`.
    env_fd: ?posix.fd_t = null,
};

/// Which session a pane's name belongs to.
///
/// Names are unique per session, not per daemon, so `romeo` may exist in two
/// sessions at once. That needs a scope key, and a pane carries it two different
/// ways: `session_id` is stamped only on DETACH, so a live pane has none and is
/// identified by the client it is attached to instead.
///
/// `null` is a scope of its own, not "any": a standalone `hexe pod new` pane
/// belongs to no session, and those share one pool among themselves.
pub fn sessionScopeOf(store: *store_mod.SessionStore, pane: *const store_mod.Pane) ?[16]u8 {
    if (pane.session_id) |sid| return sid;
    const client_id = pane.attached_to orelse return null;
    for (store.clients.items) |*client| {
        if (client.id == client_id) return client.session_id;
    }
    return null;
}

fn sameScope(a: ?[16]u8, b: ?[16]u8) bool {
    if (a == null and b == null) return true;
    const x = a orelse return false;
    const y = b orelse return false;
    return std.mem.eql(u8, &x, &y);
}

/// Whether a pane in `scope` already answers to this name.
///
/// Scoped rather than daemon-wide because the hierarchy is session → pane: a
/// name only has to be unambiguous within the session that addresses it.
pub fn paneNameTaken(
    store: *store_mod.SessionStore,
    candidate: []const u8,
    scope: ?[16]u8,
) bool {
    var it = store.panes.valueIterator();
    while (it.next()) |p| {
        const n = p.name orelse continue;
        if (!std.mem.eql(u8, n, candidate)) continue;
        if (sameScope(sessionScopeOf(store, p), scope)) return true;
    }
    return false;
}

/// Whether a name is free for `pane` to take, ignoring the name it holds now.
///
/// A rename that keeps the same name, or re-sends it, must not collide with
/// itself.
pub fn paneNameTakenByOther(
    store: *store_mod.SessionStore,
    candidate: []const u8,
    uuid: [32]u8,
    scope: ?[16]u8,
) bool {
    var it = store.panes.iterator();
    while (it.next()) |entry| {
        if (std.mem.eql(u8, entry.key_ptr, &uuid)) continue;
        const p = entry.value_ptr;
        const n = p.name orelse continue;
        if (!std.mem.eql(u8, n, candidate)) continue;
        if (sameScope(sessionScopeOf(store, p), scope)) return true;
    }
    return false;
}

/// The outcome of looking a pane up by name or uuid prefix.
///
/// `ambiguous` is its own answer rather than a pick: addressing resolves to a
/// write into somebody's shell, so two candidates must stop the command, not
/// pick the first or the newest.
pub const PaneMatch = union(enum) {
    none,
    one: [32]u8,
    ambiguous,
};

/// The one pane in `scope` that `selector` names.
///
/// `by_uuid` chooses the alphabet: a uuid prefix, or an exact name. When
/// `scope_given` is false every session is searched, which is why a name two
/// sessions share comes back `ambiguous` instead of silently picking one.
pub fn findPaneInScope(
    store: *store_mod.SessionStore,
    selector: []const u8,
    by_uuid: bool,
    scope: ?[16]u8,
    scope_given: bool,
) PaneMatch {
    if (selector.len == 0) return .none;
    var found: ?[32]u8 = null;
    var count: usize = 0;
    var it = store.panes.iterator();
    while (it.next()) |entry| {
        const pane = entry.value_ptr;
        if (scope_given and !sameScope(sessionScopeOf(store, pane), scope)) continue;
        const hit = if (by_uuid)
            selector.len <= entry.key_ptr.len and std.mem.startsWith(u8, entry.key_ptr, selector)
        else if (pane.name) |n|
            std.mem.eql(u8, n, selector)
        else
            false;
        if (!hit) continue;
        found = entry.key_ptr.*;
        count += 1;
        if (count > 1) return .ambiguous;
    }
    return if (found) |u| .{ .one = u } else .none;
}

/// Take the first free entry from `pool`, in `order`, suffixing on exhaustion.
pub fn pickPaneName(
    allocator: std.mem.Allocator,
    store: *store_mod.SessionStore,
    pool: []const []const u8,
    order: core.names.Order,
    suffix: []const u8,
    scope: ?[16]u8,
) ![]const u8 {
    const Ctx = struct { store: *store_mod.SessionStore, scope: ?[16]u8 };
    return core.names.pick(allocator, pool, order, suffix, Ctx{ .store = store, .scope = scope }, struct {
        fn taken(ctx: Ctx, candidate: []const u8) bool {
            return paneNameTaken(ctx.store, candidate, ctx.scope);
        }
    }.taken);
}

/// Variables that describe the frontend *process*, not the session it opens.
/// Carried into a session env they would reach every pane: a pane claiming its
/// parent's uuid, or a stale session id from the shell hexe was launched in.
/// PWD/OLDPWD/BOX/TERM are restated per-pane by `Pty.buildEnv`.
fn isPerProcessEnvKey(key: []const u8) bool {
    for ([_][]const u8{
        "HEXE_PANE_UUID",
        "HEXE_POD_NAME",
        "HEXE_POD_SOCKET",
        "HEXE_SESSION",
        "HEXE_CLIENT_ENV",
        "HEXE_FLOAT",
        "HEXE_FLOAT_NAME",
        "HEXE_STRETCH",
        "HEXE_EVENTS",
        "PWD",
        "OLDPWD",
        "BOX",
        "TERM",
    }) |skip| {
        if (std.mem.eql(u8, key, skip)) return true;
    }
    return false;
}

/// Read a registering frontend's environment from `/proc/<pid>/environ`.
///
/// This is the environment the frontend was *exec'd* with — the launching
/// shell's, including its direnv/nix profile — which is exactly what the
/// session should hand to its panes. Returns a NUL-separated blob for the
/// caller to own, or null when the pid is unusable (remote frontend, exited,
/// different uid).
pub fn readFrontendEnv(allocator: std.mem.Allocator, pid: i32) ?[]u8 {
    if (pid <= 0) return null;

    var path_buf: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/proc/{d}/environ", .{pid}) catch return null;
    const data = compat.readFileAlloc(allocator, path, 1024 * 1024) catch |err| {
        if (err != error.FileNotFound) {
            core.logging.logError("ses", "failed to read frontend environ", err);
        }
        return null;
    };
    defer allocator.free(data);

    var blob: std.ArrayList(u8) = .empty;
    errdefer blob.deinit(allocator);

    var it = std.mem.splitScalar(u8, data, 0);
    while (it.next()) |entry| {
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
        if (eq == 0) continue;
        if (isPerProcessEnvKey(entry[0..eq])) continue;
        blob.appendSlice(allocator, entry) catch return null;
        blob.append(allocator, 0) catch return null;
    }

    if (blob.items.len == 0) {
        blob.deinit(allocator);
        return null;
    }
    return blob.toOwnedSlice(allocator) catch null;
}

/// Split a NUL-separated session env blob into `KEY=VALUE` entries.
///
/// Entries borrow `blob`, which is owned by the Client for as long as it is
/// registered — every spawn path copies them into an EnvMap before returning,
/// so nothing outlives the borrow. Only the returned slice needs freeing.
pub fn parseSessionEnv(allocator: std.mem.Allocator, blob: []const u8) !?[]const []const u8 {
    var entries: std.ArrayList([]const u8) = .empty;
    errdefer entries.deinit(allocator);

    var it = std.mem.splitScalar(u8, blob, 0);
    while (it.next()) |entry| {
        if (entry.len == 0) continue;
        if (std.mem.indexOfScalar(u8, entry, '=') == null) continue;
        try entries.append(allocator, entry);
    }

    if (entries.items.len == 0) {
        entries.deinit(allocator);
        return null;
    }
    return try entries.toOwnedSlice(allocator);
}

/// Look a key up in parsed session env entries. Later entries win, matching
/// how the environment itself resolves duplicates.
pub fn lookupSessionEnv(entries: ?[]const []const u8, key: []const u8) ?[]const u8 {
    const items = entries orelse return null;
    var i = items.len;
    while (i > 0) {
        i -= 1;
        if (items[i].len > key.len and
            std.mem.startsWith(u8, items[i], key) and
            items[i][key.len] == '=')
        {
            return items[i][key.len + 1 ..];
        }
    }
    return null;
}

fn putEnvEntries(env_map: *std.process.Environ.Map, entries: []const []const u8) !void {
    for (entries) |entry| {
        const sep = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
        if (sep == 0) continue;
        try env_map.put(entry[0..sep], entry[sep + 1 ..]);
    }
}

/// Fork `hexe pod daemon` and return immediately, WITHOUT reading its
/// handshake. The caller polls `pollPodHandshake` until it resolves.
pub fn startPodSpawn(
    allocator: std.mem.Allocator,
    uuid: [32]u8,
    name: []const u8,
    pod_socket_path: []const u8,
    shell: []const u8,
    cwd: ?[]const u8,
    base_env: ?[]const []const u8,
    env: ?[]const []const u8,
    isolation_profile: ?[]const u8,
    client_env_path: ?[]const u8,
) !PendingPodSpawn {
    var args_list: std.ArrayList([]const u8) = .empty;
    defer args_list.deinit(allocator);

    const exe_path = try compat.selfExePathAlloc(allocator);
    defer allocator.free(exe_path);

    try args_list.append(allocator, exe_path);
    try args_list.append(allocator, "pod");
    try args_list.append(allocator, "daemon");

    // Propagate instance/test-only flags for debugging/clarity.
    // Runtime behavior is primarily controlled by environment (HEXE_INSTANCE).
    if (compat.getenv("HEXE_INSTANCE")) |inst| {
        if (inst.len > 0) {
            try args_list.append(allocator, "--instance");
            try args_list.append(allocator, inst);
        }
    }
    if (compat.getenv("HEXE_TEST_ONLY")) |v| {
        if (v.len > 0 and !std.mem.eql(u8, v, "0")) {
            try args_list.append(allocator, "--test-only");
        }
    }

    try args_list.append(allocator, "--uuid");
    try args_list.append(allocator, uuid[0..]);
    try args_list.append(allocator, "--name");
    try args_list.append(allocator, name);
    try args_list.append(allocator, "--socket");
    try args_list.append(allocator, pod_socket_path);
    try args_list.append(allocator, "--shell");
    try args_list.append(allocator, shell);
    if (cwd) |dir| {
        try args_list.append(allocator, "--cwd");
        try args_list.append(allocator, dir);
    }
    if (ses.active_log_level) |level| {
        try args_list.append(allocator, "--log");
        try args_list.append(allocator, @tagName(level));
    }
    if (ses.log_file_path) |path| {
        try args_list.append(allocator, "--logfile");
        try args_list.append(allocator, path);
    }
    try args_list.append(allocator, "--foreground");

    ses.traceLog(
        "spawnPod uuid={s} name={s} socket={s} shell={s} cwd={s} log_level={s}",
        .{
            uuid[0..8],
            name,
            pod_socket_path,
            shell,
            cwd orelse "(none)",
            if (ses.active_log_level) |level| @tagName(level) else "off",
        },
    );

    var env_map_storage: ?std.process.Environ.Map = null;
    defer if (env_map_storage) |*map| map.deinit();

    const instance_env = compat.getenv("HEXE_INSTANCE");
    const test_only_env = compat.getenv("HEXE_TEST_ONLY");

    // The pane's environment file. Anonymous, so there is no path for anyone
    // else to open; it dies with the last descriptor.
    //
    // Created with CLOEXEC and handed to the pod as a `dup`, which does NOT
    // carry the flag — that copy is the one that survives `execve` into the
    // pod, and its number is what `HEXE_ENV_FD` names. SES keeps the CLOEXEC
    // original so no other child it spawns inherits it.
    const env_fd: ?posix.fd_t = posix.memfd_create("hexe-env", std.os.linux.MFD.CLOEXEC) catch |err| blk: {
        core.logging.logError("ses", "failed to create pane env descriptor", err);
        break :blk null;
    };
    errdefer if (env_fd) |fd| compat.closeFd(fd);

    var inherit_fd: ?posix.fd_t = null;
    if (env_fd) |fd| {
        const dup_rc = std.c.dup(fd);
        if (dup_rc >= 0) {
            inherit_fd = dup_rc;
        } else {
            core.logging.logError("ses", "failed to dup pane env descriptor", error.Unexpected);
        }
    }
    // The parent's copy is only needed until the fork; the pod keeps its own.
    defer if (inherit_fd) |fd| compat.closeFd(fd);

    {
        // `base_env` is the session's own environment, captured from the
        // frontend at register. Falling back to SES's environ is the legacy
        // path: the daemon outlives every session, so its environment is
        // whichever shell first started it and belongs to no session at all.
        var env_map = if (base_env) |base| blk: {
            var map = std.process.Environ.Map.init(allocator);
            errdefer map.deinit();
            try putEnvEntries(&map, base);
            break :blk map;
        } else try compat.getEnvMap(allocator);
        errdefer env_map.deinit();

        // Ad-hoc float env overlays the base, so it can override as well as add.
        if (env) |vars| try putEnvEntries(&env_map, vars);

        // Force instance/test-only values from this ses process.
        // This prevents user-provided env overrides from escaping the instance namespace.
        if (instance_env) |inst| {
            if (inst.len > 0) try env_map.put("HEXE_INSTANCE", inst);
        }
        if (test_only_env) |v| {
            if (v.len > 0) try env_map.put("HEXE_TEST_ONLY", v);
        }

        if (inherit_fd) |fd| {
            var fd_buf: [16]u8 = undefined;
            const text = std.fmt.bufPrint(&fd_buf, "{d}", .{fd}) catch "";
            if (text.len > 0) try env_map.put("HEXE_ENV_FD", text);
        }

        if (client_env_path) |path| {
            if (path.len > 0) try env_map.put("HEXE_CLIENT_ENV", path);
        }

        // The hexe that owns this pane, by absolute path.
        //
        // The integration would otherwise run whatever `hexe` the user's PATH
        // finds, and a shell's rc file commonly reorders PATH — so the pane can
        // easily be talking to a DIFFERENT, older build than the one that
        // spawned it. When that build predates a subcommand the integration
        // uses, the hook fails silently and the feature simply does not happen.
        var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (compat.readlinkPath("/proc/self/exe", &exe_buf)) |exe| {
            try env_map.put("HEXE_BIN", exe);
        } else |err| {
            core.logging.logError("ses", "could not resolve own path for HEXE_BIN", err);
        }

        if (isolation_profile) |profile| {
            if (profile.len > 0) {
                ses.debugLog("spawnPod: setting HEXE_VOIDBOX_PROFILE={s}", .{profile});
                try env_map.put("HEXE_VOIDBOX_PROFILE", profile);
            }
        } else {
            ses.debugLog("spawnPod: isolation_profile is null", .{});
        }

        env_map_storage = env_map;
        ses.traceLog("spawnPod: custom env map entries={d}", .{env_map_storage.?.count()});
    }

    const child = try std.process.spawn(compat.io(), .{
        .argv = args_list.items,
        .stdin = .ignore,
        .stderr = .ignore,
        .stdout = .pipe,
        .environ_map = &env_map_storage.?,
    });

    const stdout_file = child.stdout orelse return error.PodNoStdout;
    // Non-blocking, so `pollHandshake` can be called from the event loop
    // without ever waiting on a slow pod (PLAN.md 1.1).
    core.ipc.setNonBlocking(stdout_file.handle) catch {};

    return .{
        .pod_pid = @intCast(child.id.?),
        .stdout_file = stdout_file,
        .deadline_ms = compat.milliTimestamp() + core.constants.Timing.ses_spawn_timeout,
        .env_fd = env_fd,
    };
}

/// A forked pod whose handshake line has not fully arrived yet.
///
/// `spawnPod` used to fork and then BLOCK reading this line, for up to
/// `ses_spawn_timeout`, on the single-threaded SES loop — so one slow pod
/// stalled every other session (PLAN.md 1.1). Splitting the fork from the read
/// lets the caller poll it from the periodic tick instead.
///
/// Owns `stdout_file`; whoever drops the spawn must call `deinit`.
pub const PendingPodSpawn = struct {
    pod_pid: posix.pid_t,
    stdout_file: std.Io.File,
    deadline_ms: i64,
    buf: [512]u8 = undefined,
    pos: usize = 0,
    /// The pane's environment file, to be moved onto the `Pane`.
    ///
    /// Held here so a spawn that fails still closes it: `takeEnvFd` hands over
    /// ownership, and whatever is left when `deinit` runs was never claimed.
    env_fd: ?posix.fd_t = null,

    pub fn takeEnvFd(self: *PendingPodSpawn) ?posix.fd_t {
        const fd = self.env_fd;
        self.env_fd = null;
        return fd;
    }

    pub fn deinit(self: *PendingPodSpawn) void {
        self.stdout_file.close(compat.io());
        if (self.env_fd) |fd| compat.closeFd(fd);
        self.env_fd = null;
    }

    pub fn expired(self: *const PendingPodSpawn, now_ms: i64) bool {
        return now_ms >= self.deadline_ms;
    }
};

pub const HandshakeProgress = union(enum) {
    /// Nothing to do yet; call again later.
    pending,
    /// Handshake parsed; this is the pod's shell pid.
    ready: posix.pid_t,
    /// Unusable (EOF, malformed, or oversized). The caller must reap the pod.
    failed,
};

/// Read whatever of the handshake line is available right now. Never blocks.
pub fn pollPodHandshake(sp: *PendingPodSpawn) HandshakeProgress {
    while (sp.pos < sp.buf.len) {
        const n = posix.read(sp.stdout_file.handle, sp.buf[sp.pos..]) catch |err| switch (err) {
            error.WouldBlock => return .pending,
            else => return .failed,
        };
        if (n == 0) return .failed; // EOF before a newline
        const chunk_start = sp.pos;
        sp.pos += n;
        if (std.mem.indexOfScalar(u8, sp.buf[chunk_start..sp.pos], '\n')) |rel| {
            return parseHandshakeLine(sp.buf[0 .. chunk_start + rel]);
        }
    }
    // Filled the buffer with no newline: this is not a handshake.
    return .failed;
}

/// Parse the pod's handshake JSON and extract its shell pid.
///
/// Validates the shape: anything writing to the pod's stdout before the
/// handshake (shell profile noise, wrapper output) can produce valid JSON of
/// the wrong type, and unchecked union accesses would be safety-checked illegal
/// behavior in the daemon.
fn parseHandshakeLine(line: []const u8) HandshakeProgress {
    if (line.len == 0) return .failed;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const parsed = std.json.parseFromSlice(std.json.Value, arena.allocator(), line, .{}) catch return .failed;
    if (parsed.value != .object) return .failed;
    const pid_node = parsed.value.object.get("pid") orelse return .failed;
    if (pid_node != .integer) return .failed;
    const pid_val = pid_node.integer;
    if (pid_val <= 0 or pid_val > std.math.maxInt(posix.pid_t)) return .failed;
    return .{ .ready = @intCast(pid_val) };
}

/// Fork a pod AND wait for its handshake, blocking up to `ses_spawn_timeout`.
///
/// Retained for `layout_apply`, which builds a tree from panes it consumes
/// immediately and so cannot tolerate a deferred result. The interactive
/// `create_pane` path uses `startPodSpawn` + `pollPodHandshake` instead.
pub fn spawnPod(
    allocator: std.mem.Allocator,
    uuid: [32]u8,
    name: []const u8,
    pod_socket_path: []const u8,
    shell: []const u8,
    cwd: ?[]const u8,
    base_env: ?[]const []const u8,
    env: ?[]const []const u8,
    isolation_profile: ?[]const u8,
    client_env_path: ?[]const u8,
) !SpawnResult {
    var sp = try startPodSpawn(allocator, uuid, name, pod_socket_path, shell, cwd, base_env, env, isolation_profile, client_env_path);
    defer sp.deinit();

    while (true) {
        switch (pollPodHandshake(&sp)) {
            // Taken out of `sp` so its `deinit` does not close what the pane is
            // about to own.
            .ready => |child_pid| return .{ .pod_pid = sp.pod_pid, .child_pid = child_pid, .env_fd = sp.takeEnvFd() },
            .failed => return error.PodBadHandshake,
            .pending => {},
        }
        const remaining_ms = sp.deadline_ms - compat.milliTimestamp();
        if (remaining_ms <= 0) return error.PodSpawnTimeout;
        wire.waitReadableTimeout(sp.stdout_file.handle, @intCast(remaining_ms)) catch |err| switch (err) {
            error.Timeout => return error.PodSpawnTimeout,
            else => return err,
        };
    }
}
