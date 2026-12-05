const std = @import("std");
const posix = std.posix;
const core = @import("core");
const cli_ui = core.cli_ui;
const rec_state = core.recording.state;
const asciicast = core.recording.asciicast;

const Scope = rec_state.Scope;
const RecordState = rec_state.RecordState;

pub const RecordStartOptions = struct {
    title: []const u8 = "",
    idle_time_limit: ?f64 = null,
    cols: u16 = 0,
    rows: u16 = 0,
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
    opts: RecordStartOptions,
) !void {
    const scope = rec_state.parseScope(scope_raw) orelse {
        cli_ui.printErr("unsupported scope '{s}' (supported: pod|mux)", .{scope_raw});
        std.process.exit(1);
    };

    var lock = try rec_state.acquireLock(allocator, scope);
    defer lock.release();

    try startLocked(allocator, scope, target, uuid, name, socket, out, capture_input, opts);
}

fn startLocked(
    allocator: std.mem.Allocator,
    scope: Scope,
    target: []const u8,
    uuid: []const u8,
    name: []const u8,
    socket: []const u8,
    out: []const u8,
    capture_input: bool,
    opts: RecordStartOptions,
) !void {
    const state_path = try rec_state.statePath(allocator, scope);
    defer allocator.free(state_path);

    if (try rec_state.load(allocator, state_path)) |st| {
        defer st.deinit(allocator);
        if (rec_state.isRecorderAlive(allocator, st.pid, st.start_tick)) {
            cli_ui.printErr("already recording (pid={d})", .{st.pid});
            std.process.exit(1);
        }
        deleteStateFile(state_path, "start");
    }

    const exe = try core.compat.selfExePathAlloc(allocator);
    defer allocator.free(exe);

    const out_final = if (out.len > 0) out else rec_state.defaultOutPath(scope);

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

    var idle_buf: [32]u8 = undefined;
    var cols_buf: [16]u8 = undefined;
    var rows_buf: [16]u8 = undefined;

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
        if (name.len == 0) {
            cli_ui.printErr("--scope mux needs --name <session>", .{});
            std.process.exit(1);
        }
        try argv.append(allocator, "terminal");
        try argv.append(allocator, "record");
        try argv.append(allocator, name);
        if (opts.cols > 0) {
            try argv.append(allocator, "--cols");
            try argv.append(allocator, try std.fmt.bufPrint(&cols_buf, "{d}", .{opts.cols}));
        }
        if (opts.rows > 0) {
            try argv.append(allocator, "--rows");
            try argv.append(allocator, try std.fmt.bufPrint(&rows_buf, "{d}", .{opts.rows}));
        }
    }

    try argv.append(allocator, "--out");
    try argv.append(allocator, out_final);
    if (capture_input) try argv.append(allocator, "--capture-input");
    if (opts.title.len > 0) {
        try argv.append(allocator, "--title");
        try argv.append(allocator, opts.title);
    }
    if (opts.idle_time_limit) |limit| {
        if (std.math.isFinite(limit) and limit > 0) {
            try argv.append(allocator, "--idle-time-limit");
            try argv.append(allocator, try std.fmt.bufPrint(&idle_buf, "{d:.3}", .{limit}));
        }
    }

    const io = core.compat.io();
    const child = try std.process.spawn(io, .{
        .argv = argv.items,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .pipe,
    });
    defer if (child.stderr) |stderr_file| stderr_file.close(io);

    const pid: i32 = @intCast(child.id.?);

    var stderr_text: std.ArrayList(u8) = .empty;
    defer stderr_text.deinit(allocator);
    if (child.stderr) |stderr_file| {
        core.ipc.setNonBlocking(stderr_file.handle) catch {};
    }

    // Poll child exit status during the startup window.
    var exited = false;
    var elapsed_ms: usize = 0;
    while (elapsed_ms < 250) : (elapsed_ms += 25) {
        if (child.stderr) |stderr_file| {
            drainNonBlocking(allocator, stderr_file.handle, &stderr_text);
        }
        const wr = core.compat.waitpid(pid, posix.W.NOHANG);
        if (wr.pid == pid) {
            exited = true;
            break;
        }
        core.compat.sleepNs(25 * std.time.ns_per_ms);
    }
    if (child.stderr) |stderr_file| {
        drainNonBlocking(allocator, stderr_file.handle, &stderr_text);
    }
    if (!exited) {
        const wr = core.compat.waitpid(pid, posix.W.NOHANG);
        if (wr.pid == pid) exited = true;
    }

    if (exited or !rec_state.isPidAlive(pid)) {
        const msg = std.mem.trim(u8, stderr_text.items, " \t\r\n");
        if (msg.len > 0) {
            cli_ui.printErr("recorder exited immediately: {s}", .{msg});
        } else {
            cli_ui.printErr("recorder exited immediately (check --out path and that the target exists)", .{});
        }
        std.process.exit(1);
    }

    const st = RecordState{
        .pid = pid,
        .scope = scope,
        .uuid = target_uuid,
        .name = name,
        .socket = socket,
        .out = out_final,
        .capture_input = capture_input,
        .started_ms = core.compat.milliTimestamp(),
        .start_tick = rec_state.pidStartTime(allocator, pid) orelse 0,
    };
    try rec_state.save(allocator, state_path, st);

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
    const scope = rec_state.parseScope(scope_raw) orelse {
        cli_ui.printErr("unsupported scope '{s}' (supported: pod|mux)", .{scope_raw});
        std.process.exit(1);
    };

    var lock = try rec_state.acquireLock(allocator, scope);
    defer lock.release();

    try stopLocked(allocator, scope);
}

fn stopLocked(allocator: std.mem.Allocator, scope: Scope) !void {
    const state_path = try rec_state.statePath(allocator, scope);
    defer allocator.free(state_path);

    const st = (try rec_state.load(allocator, state_path)) orelse {
        cli_ui.printErr("not recording", .{});
        std.process.exit(1);
    };
    defer st.deinit(allocator);

    if (st.pid > 0 and rec_state.isPidAlive(st.pid)) {
        const now_tick = rec_state.pidStartTime(allocator, st.pid);
        const same_process = st.start_tick == 0 or now_tick == null or now_tick.? == st.start_tick;
        if (!same_process) {
            cli_ui.printWarn("recorder pid={d} was recycled; not signalling", .{st.pid});
        } else if (std.c.kill(st.pid, .TERM) != 0) {
            cli_ui.printWarn("failed to signal recorder pid={d}", .{st.pid});
        } else {
            // Wait for graceful flush and exit before returning to the caller.
            var waited_ms: usize = 0;
            while (waited_ms < 3000) : (waited_ms += 25) {
                if (!rec_state.isRecorderAlive(allocator, st.pid, st.start_tick)) break;
                core.compat.sleepNs(25 * std.time.ns_per_ms);
            }
            if (rec_state.isRecorderAlive(allocator, st.pid, st.start_tick)) {
                cli_ui.printWarn("recorder pid={d} did not exit after SIGTERM; sending SIGKILL", .{st.pid});
                _ = std.c.kill(st.pid, .KILL);
                var kill_wait: usize = 0;
                while (kill_wait < 500) : (kill_wait += 25) {
                    if (!rec_state.isRecorderAlive(allocator, st.pid, st.start_tick)) break;
                    core.compat.sleepNs(25 * std.time.ns_per_ms);
                }
            }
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
    const is_tty = core.compat.isatty(posix.STDOUT_FILENO);
    const p = cli_ui.Palette.forStdout();

    const scope = rec_state.parseScope(scope_raw) orelse {
        if (json) {
            try stdout.writeAll("{\"active\":false}\n");
        } else if (is_tty) {
            try stdout.print("{s}○{s} Not recording\n", .{ p.muted, p.reset });
        } else {
            try stdout.writeAll("0\n");
        }
        return;
    };
    const state_path = try rec_state.statePath(allocator, scope);
    defer allocator.free(state_path);

    const st_opt = try rec_state.load(allocator, state_path);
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
    defer st.deinit(allocator);

    const active = rec_state.isRecorderAlive(allocator, st.pid, st.start_tick);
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
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(allocator);
        var num_buf: [64]u8 = undefined;

        try line.appendSlice(allocator, "{\"active\":true,\"pid\":");
        try line.appendSlice(allocator, try std.fmt.bufPrint(&num_buf, "{d}", .{st.pid}));
        try line.appendSlice(allocator, ",\"scope\":");
        try asciicast.appendJsonString(allocator, &line, @tagName(st.scope));
        try line.appendSlice(allocator, ",\"out\":");
        try asciicast.appendJsonString(allocator, &line, st.out);
        if (st.uuid.len > 0) {
            try line.appendSlice(allocator, ",\"uuid\":");
            try asciicast.appendJsonString(allocator, &line, st.uuid);
        }
        if (st.name.len > 0) {
            try line.appendSlice(allocator, ",\"name\":");
            try asciicast.appendJsonString(allocator, &line, st.name);
        }
        try line.appendSlice(allocator, ",\"started_ms\":");
        try line.appendSlice(allocator, try std.fmt.bufPrint(&num_buf, "{d}", .{st.started_ms}));
        try line.appendSlice(allocator, "}\n");
        try stdout.writeAll(line.items);
    } else if (is_tty) {
        try stdout.print("{s}●{s} {s}Recording active{s} {s}({s}){s}  {s}pid={d}{s}  {s}{s}{s}\n", .{
            p.err,    p.reset,
            p.bold,   p.reset,
            p.dim,    @tagName(st.scope),
            p.reset,  p.dim,
            st.pid,   p.reset,
            p.accent, st.out,
            p.reset,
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
    opts: RecordStartOptions,
) !void {
    const scope = rec_state.parseScope(scope_raw) orelse {
        cli_ui.printErr("unsupported scope '{s}' (supported: pod|mux)", .{scope_raw});
        std.process.exit(1);
    };

    var lock = try rec_state.acquireLock(allocator, scope);
    defer lock.release();

    const state_path = try rec_state.statePath(allocator, scope);
    defer allocator.free(state_path);

    if (try rec_state.load(allocator, state_path)) |st| {
        const alive = rec_state.isRecorderAlive(allocator, st.pid, st.start_tick);
        st.deinit(allocator);
        if (alive) {
            try stopLocked(allocator, scope);
            return;
        }
        deleteStateFile(state_path, "toggle");
    }
    try startLocked(allocator, scope, target, uuid, name, socket, out, capture_input, opts);
}

fn drainNonBlocking(allocator: std.mem.Allocator, fd: posix.fd_t, out: *std.ArrayList(u8)) void {
    var buf: [1024]u8 = undefined;
    while (out.items.len < 4096) {
        const n = posix.read(fd, &buf) catch break;
        if (n == 0) break;
        out.appendSlice(allocator, buf[0..n]) catch break;
    }
}

fn resolveActivePodUuid(allocator: std.mem.Allocator) !?[]u8 {
    if (core.compat.getenv("HEXE_PANE_UUID")) |u| {
        if (isUuid32Hex(u)) {
            return try allocator.dupe(u8, u);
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
