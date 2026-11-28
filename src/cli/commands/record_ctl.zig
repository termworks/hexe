const std = @import("std");
const core = @import("core");
const cli_ui = core.cli_ui;

const Scope = enum { pod, mux };

const RecordState = struct {
    pid: i32 = 0,
    scope: Scope = .pod,
    uuid: []const u8 = "",
    name: []const u8 = "",
    socket: []const u8 = "",
    out: []const u8 = "",
    capture_input: bool = false,
    started_ms: i64 = 0,
    /// /proc start time of `pid`, so a recycled pid is not mistaken for ours.
    start_tick: u64 = 0,
};

fn deleteStateFile(path: []const u8, comptime context: []const u8) void {
    core.compat.deleteFile(path) catch |err| {
        if (err != error.FileNotFound) {
            cli_ui.printWarn("{s}: failed to delete state file '{s}': {s}", .{ context, path, @errorName(err) });
        }
    };
}

pub fn runRecordStart(
    allocator: std.mem.Allocator,
    scope_raw: []const u8,
    target: []const u8,
    uuid: []const u8,
    name: []const u8,
    socket: []const u8,
    out: []const u8,
    capture_input: bool,
) !void {
    const scope = parseScope(scope_raw) orelse {
        cli_ui.printErr("unsupported scope '{s}' (supported: pod|mux)", .{scope_raw});
        std.process.exit(1);
    };

    const state_path = try getStatePath(allocator, scope);
    defer allocator.free(state_path);

    if (try loadState(allocator, state_path)) |st| {
        defer freeState(allocator, st);
        if (isPidAlive(st.pid)) {
            cli_ui.printErr("already recording (pid={d})", .{st.pid});
            std.process.exit(1);
        }
        deleteStateFile(state_path, "start");
    }

    const exe = try core.compat.selfExePathAlloc(allocator);
    defer allocator.free(exe);

    const out_final = if (out.len > 0) out else (if (scope == .pod) "/tmp/hexe-pod.cast" else "/tmp/hexe-mux.cast");

    var argv = std.ArrayList([]const u8).empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, exe);
    var target_uuid: []const u8 = uuid;
    var owned_target_uuid: ?[]u8 = null;
    defer if (owned_target_uuid) |v| allocator.free(v);

    if (scope == .pod and target_uuid.len == 0 and name.len == 0 and socket.len == 0 and (target.len == 0 or std.mem.eql(u8, target, "active"))) {
        owned_target_uuid = try resolveActivePodUuid(allocator);
        if (owned_target_uuid == null) {
            cli_ui.printErr("no active pod target found (use --uuid/--name/--socket)", .{});
            std.process.exit(1);
        }
        target_uuid = owned_target_uuid.?;
    }

    if (scope == .pod) {
        try argv.append(allocator, "pod");
        try argv.append(allocator, "record");
        if (target_uuid.len > 0) {
            try argv.append(allocator, "--uuid");
            try argv.append(allocator, target_uuid);
        } else if (name.len > 0) {
            try argv.append(allocator, "--name");
            try argv.append(allocator, name);
        } else if (socket.len > 0) {
            try argv.append(allocator, "--socket");
            try argv.append(allocator, socket);
        }
    } else {
        // `terminal record` needs a session to attach to. Without this the
        // child exits immediately with "session name required" while
        // `record start` still reported success.
        if (name.len == 0) {
            cli_ui.printErr("--scope mux needs --name <session>", .{});
            std.process.exit(1);
        }
        try argv.append(allocator, "terminal");
        try argv.append(allocator, "record");
        try argv.append(allocator, name);
    }
    try argv.append(allocator, "--out");
    try argv.append(allocator, out_final);
    if (capture_input) try argv.append(allocator, "--capture-input");

    const io = core.compat.io();
    const child = try std.process.spawn(io, .{
        .argv = argv.items,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });

    const pid: i32 = @intCast(child.id.?);
    // Confirm the recorder is still alive before claiming success. A child
    // that dies instantly (no pod, wrong instance, unwritable --out) used to
    // produce "recording started pid=N" followed by a status of inactive and a
    // stop of "not recording".
    core.compat.sleepNs(200 * std.time.ns_per_ms);
    if (!isPidAlive(pid)) {
        cli_ui.printErr("recorder exited immediately (check --out path and that the target exists)", .{});
        std.process.exit(1);
    }
    const state = RecordState{
        .pid = pid,
        .scope = scope,
        .uuid = target_uuid,
        .name = name,
        .socket = socket,
        .out = out_final,
        .capture_input = capture_input,
        .started_ms = core.compat.milliTimestamp(),
        .start_tick = pidStartTime(allocator, pid) orelse 0,
    };
    try saveState(allocator, state_path, state);

    var out_buf: [4096]u8 = undefined;
    var out_w = std.Io.File.stdout().writer(io, &out_buf);
    const stdout = &out_w.interface;
    defer stdout.flush() catch {};
    const p = cli_ui.Palette.forStdout();
    if (p.enabled) {
        try stdout.print("{s}●{s} Recording started {s}pid={d}{s} {s}out={s}{s}\n", .{
            p.err, p.reset, p.dim, pid, p.reset, p.accent, out_final, p.reset,
        });
    } else {
        try stdout.print("recording started pid={d} out={s}\n", .{ pid, out_final });
    }
}

pub fn runRecordStop(allocator: std.mem.Allocator, scope_raw: []const u8) !void {
    const scope = parseScope(scope_raw) orelse {
        cli_ui.printErr("unsupported scope '{s}' (supported: pod|mux)", .{scope_raw});
        std.process.exit(1);
    };
    const state_path = try getStatePath(allocator, scope);
    defer allocator.free(state_path);

    const st = (try loadState(allocator, state_path)) orelse {
        cli_ui.printErr("not recording", .{});
        std.process.exit(1);
    };
    defer freeState(allocator, st);

    if (st.pid > 0 and isPidAlive(st.pid)) {
        // Nothing removes the state file when a recorder exits cleanly, so a
        // stale file plus a recycled pid would have us SIGTERM an unrelated
        // process. Only signal when the start time still matches.
        const now_tick = pidStartTime(allocator, st.pid);
        const same_process = st.start_tick == 0 or now_tick == null or now_tick.? == st.start_tick;
        if (!same_process) {
            cli_ui.printWarn("recorder pid={d} was recycled; not signalling", .{st.pid});
        } else if (std.c.kill(st.pid, .TERM) != 0) {
            cli_ui.printWarn("failed to signal recorder pid={d}", .{st.pid});
        }
    }
    deleteStateFile(state_path, "stop");

    var out_buf: [4096]u8 = undefined;
    var out_w = std.Io.File.stdout().writer(core.compat.io(), &out_buf);
    const stdout = &out_w.interface;
    defer stdout.flush() catch {};
    const p = cli_ui.Palette.forStdout();
    if (p.enabled) {
        try stdout.print("{s}■{s} Recording stopped", .{ p.success, p.reset });
        if (st.out.len > 0) {
            try stdout.print(" {s}({s}){s}", .{ p.dim, st.out, p.reset });
        }
        try stdout.writeByte('\n');
    } else {
        try stdout.writeAll("recording stopped\n");
    }
}

pub fn runRecordStatus(allocator: std.mem.Allocator, scope_raw: []const u8, json: bool) !void {
    var out_buf: [4096]u8 = undefined;
    var out_w = std.Io.File.stdout().writer(core.compat.io(), &out_buf);
    const stdout = &out_w.interface;
    defer stdout.flush() catch {};
    const is_tty = core.compat.isatty(std.posix.STDOUT_FILENO);
    const p = cli_ui.Palette.forStdout();

    const scope = parseScope(scope_raw) orelse {
        if (is_tty and !json) {
            try stdout.print("{s}○{s} Not recording\n", .{ p.muted, p.reset });
        } else {
            try stdout.writeAll("0\n");
        }
        return;
    };
    const state_path = try getStatePath(allocator, scope);
    defer allocator.free(state_path);

    const st_opt = try loadState(allocator, state_path);
    if (st_opt == null) {
        if (json) {
            try stdout.writeAll("{\"active\":false}\n");
        } else if (is_tty) {
            try stdout.print("{s}○{s} Not recording {s}({s}){s}\n", .{ p.muted, p.reset, p.dim, @tagName(scope), p.reset });
        } else {
            try stdout.writeAll("0\n");
        }
        return;
    }
    const st = st_opt.?;
    defer freeState(allocator, st);

    const active = st.pid > 0 and isPidAlive(st.pid);
    if (!active) {
        deleteStateFile(state_path, "status");
        if (json) {
            try stdout.writeAll("{\"active\":false}\n");
        } else if (is_tty) {
            try stdout.print("{s}○{s} Not recording {s}({s}){s}\n", .{ p.muted, p.reset, p.dim, @tagName(scope), p.reset });
        } else {
            try stdout.writeAll("0\n");
        }
        return;
    }

    if (json) {
        try stdout.print("{{\"active\":true,\"pid\":{d},\"scope\":\"{s}\",\"out\":\"{s}\",\"started_ms\":{d}}}\n", .{ st.pid, @tagName(st.scope), st.out, st.started_ms });
    } else if (is_tty) {
        try stdout.print("{s}●{s} {s}Recording active{s} {s}({s}){s}  {s}pid={d}{s}  {s}{s}{s}\n", .{
            p.err,  p.reset,
            p.bold, p.reset,
            p.dim,  @tagName(st.scope), p.reset,
            p.dim,  st.pid,             p.reset,
            p.accent, st.out,           p.reset,
        });
    } else {
        try stdout.writeAll("1\n");
    }
}

pub fn runRecordToggle(
    allocator: std.mem.Allocator,
    scope_raw: []const u8,
    target: []const u8,
    uuid: []const u8,
    name: []const u8,
    socket: []const u8,
    out: []const u8,
    capture_input: bool,
) !void {
    const scope = parseScope(scope_raw) orelse {
        cli_ui.printErr("unsupported scope '{s}' (supported: pod|mux)", .{scope_raw});
        std.process.exit(1);
    };
    const state_path = try getStatePath(allocator, scope);
    defer allocator.free(state_path);

    if (try loadState(allocator, state_path)) |st| {
        defer freeState(allocator, st);
        if (isPidAlive(st.pid)) {
            try runRecordStop(allocator, scope_raw);
            return;
        }
        deleteStateFile(state_path, "toggle");
    }
    try runRecordStart(allocator, scope_raw, target, uuid, name, socket, out, capture_input);
}

fn parseScope(scope_raw: []const u8) ?Scope {
    if (scope_raw.len == 0 or std.mem.eql(u8, scope_raw, "pod")) return .pod;
    if (std.mem.eql(u8, scope_raw, "mux")) return .mux;
    return null;
}

fn resolveActivePodUuid(allocator: std.mem.Allocator) !?[]u8 {
    if (core.compat.getenv("HEXE_PANE_UUID")) |u| {
        if (isUuid32Hex(u)) {
            const dup = try allocator.dupe(u8, u);
            return dup;
        }
    }

    const io = core.compat.io();
    const exe = try core.compat.selfExePathAlloc(allocator);
    defer allocator.free(exe);

    var child = try std.process.spawn(io, .{
        .argv = &[_][]const u8{ exe, "terminal", "info", "--last" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer child.kill(io);

    const out = if (child.stdout) |stdout_file| blk: {
        var read_buf: [4096]u8 = undefined;
        var reader = stdout_file.reader(io, &read_buf);
        break :blk try reader.interface.allocRemaining(allocator, .limited(64 * 1024));
    } else return null;
    defer allocator.free(out);

    _ = child.wait(io) catch |err| {
        cli_ui.printWarn("failed to wait for active-pod resolver: {s}", .{@errorName(err)});
    };

    return extractUuidFromText(allocator, out);
}

fn extractUuidFromText(allocator: std.mem.Allocator, text: []const u8) ?[]u8 {
    if (text.len < 32) return null;
    var i: usize = 0;
    while (i + 32 <= text.len) : (i += 1) {
        const cand = text[i .. i + 32];
        if (isUuid32Hex(cand)) {
            return allocator.dupe(u8, cand) catch null;
        }
    }
    return null;
}

fn isUuid32Hex(s: []const u8) bool {
    if (s.len != 32) return false;
    for (s) |ch| {
        if (!std.ascii.isHex(ch)) return false;
    }
    return true;
}

fn isPidAlive(pid: i32) bool {
    if (pid <= 0) return false;
    // kill(pid, 0) also returns -1 for EPERM — a live process we may not
    // signal. Treat only ESRCH as dead, or a recorder owned by another uid is
    // reported inactive and its state file deleted.
    const rc = std.c.kill(pid, @enumFromInt(0));
    if (rc == 0) return true;
    return core.compat.errnoFromRet(rc) != .SRCH;
}

/// Field 22 of /proc/<pid>/stat: the process start time in clock ticks.
///
/// Pids are recycled. Recording state outlives the recorder (nothing removes
/// it on a clean exit), so `stop` must confirm the pid is still the SAME
/// process before signalling it.
fn pidStartTime(allocator: std.mem.Allocator, pid: i32) ?u64 {
    const path = std.fmt.allocPrint(allocator, "/proc/{d}/stat", .{pid}) catch return null;
    defer allocator.free(path);
    const data = core.compat.readFileAlloc(allocator, path, 8 * 1024) catch return null;
    defer allocator.free(data);
    // comm may contain spaces and parentheses; fields are counted after the
    // final ')'.
    const close = std.mem.lastIndexOfScalar(u8, data, ')') orelse return null;
    var it = std.mem.tokenizeScalar(u8, data[close + 1 ..], ' ');
    var idx: usize = 3; // the token after ')' is field 3 (state); field 22 is starttime
    while (it.next()) |tok| : (idx += 1) {
        if (idx == 22) return std.fmt.parseInt(u64, std.mem.trim(u8, tok, " \n"), 10) catch null;
    }
    return null;
}

fn getStatePath(allocator: std.mem.Allocator, scope: Scope) ![]u8 {
    // The per-boot runtime dir, uid-checked, not a hand-rolled /tmp path.
    // `record stop` signals the pid it reads out of this file, so anyone able
    // to plant a file here could make hexe SIGTERM an arbitrary process of the
    // user's. `ensurePrivateDir` fstats the opened directory and refuses one
    // owned by anybody else.
    const dir = try core.ipc.getSocketDir(allocator);
    defer allocator.free(dir);
    try core.ipc.ensurePrivateDir(dir);
    return std.fmt.allocPrint(allocator, "{s}/record-{s}.state", .{ dir, @tagName(scope) });
}

fn sanitizeInstance(buf: []u8, input: []const u8) []const u8 {
    var n: usize = 0;
    for (input) |ch| {
        if (n >= buf.len) break;
        if ((ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or ch == '_' or ch == '-') {
            buf[n] = ch;
            n += 1;
        }
    }
    if (n == 0) {
        const d = "default";
        @memcpy(buf[0..d.len], d);
        return buf[0..d.len];
    }
    return buf[0..n];
}

fn saveState(allocator: std.mem.Allocator, path: []const u8, st: RecordState) !void {
    const capture_input_u8: u8 = if (st.capture_input) 1 else 0;
    const payload = try std.fmt.allocPrint(allocator, "pid={d}\nscope={s}\nuuid={s}\nname={s}\nsocket={s}\nout={s}\ncapture_input={d}\nstarted_ms={d}\nstart_tick={d}\n", .{
        st.pid,
        @tagName(st.scope),
        st.uuid,
        st.name,
        st.socket,
        st.out,
        capture_input_u8,
        st.started_ms,
        st.start_tick,
    });
    defer allocator.free(payload);

    // Per-pid tmp name: two concurrent `record start`s used to share one
    // `<path>.tmp`, and the loser's rename failed. The old fallback then
    // DELETED the winner's state and re-tried, leaving live recorders with no
    // state file at all — unkillable by `record stop`.
    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.{d}.tmp", .{ path, core.compat.getpid() });
    defer allocator.free(tmp_path);
    try std.Io.Dir.cwd().writeFile(core.compat.io(), .{ .sub_path = tmp_path, .data = payload });
    // rename(2) replaces atomically on Linux; there is no case where deleting
    // the destination first is correct.
    core.compat.renamePath(tmp_path, path) catch |err| {
        core.compat.deleteFile(tmp_path) catch {};
        return err;
    };
}

fn loadState(allocator: std.mem.Allocator, path: []const u8) !?RecordState {
    const data = core.compat.readFileAlloc(allocator, path, 16 * 1024) catch return null;
    errdefer allocator.free(data);

    var st = RecordState{};
    var lines = std.mem.tokenizeAny(u8, data, "\n");
    while (lines.next()) |line| {
        var kv = std.mem.splitScalar(u8, line, '=');
        const k = kv.first();
        const v = kv.next() orelse "";
        if (std.mem.eql(u8, k, "pid")) st.pid = std.fmt.parseInt(i32, v, 10) catch 0;
        if (std.mem.eql(u8, k, "scope")) {
            if (std.mem.eql(u8, v, "mux")) st.scope = .mux else st.scope = .pod;
        }
        if (std.mem.eql(u8, k, "uuid")) st.uuid = try allocator.dupe(u8, v);
        if (std.mem.eql(u8, k, "name")) st.name = try allocator.dupe(u8, v);
        if (std.mem.eql(u8, k, "socket")) st.socket = try allocator.dupe(u8, v);
        if (std.mem.eql(u8, k, "out")) st.out = try allocator.dupe(u8, v);
        if (std.mem.eql(u8, k, "capture_input")) st.capture_input = (std.fmt.parseInt(u8, v, 10) catch 0) != 0;
        if (std.mem.eql(u8, k, "started_ms")) st.started_ms = std.fmt.parseInt(i64, v, 10) catch 0;
        if (std.mem.eql(u8, k, "start_tick")) st.start_tick = std.fmt.parseInt(u64, v, 10) catch 0;
    }
    allocator.free(data);
    return st;
}

fn freeState(allocator: std.mem.Allocator, st: RecordState) void {
    if (st.uuid.len > 0) allocator.free(st.uuid);
    if (st.name.len > 0) allocator.free(st.name);
    if (st.socket.len > 0) allocator.free(st.socket);
    if (st.out.len > 0) allocator.free(st.out);
}
