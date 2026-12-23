const std = @import("std");
const core = @import("core");
const ipc = core.ipc;
const wire = core.wire;
const cli_ui = core.cli_ui;

extern "c" var environ: [*:null]?[*:0]u8;

fn publishCallerEnvToPaneFd() void {
    const text = core.compat.getenv("HEXE_ENV_FD") orelse return;
    const fd = std.fmt.parseInt(i32, text, 10) catch return;
    if (fd < 3) return;
    _ = core.compat.fstat(fd) catch return;
    core.compat.ftruncate(fd, 0) catch return;

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.heap.page_allocator);

    var i: usize = 0;
    while (environ[i]) |entry| : (i += 1) {
        const line = std.mem.span(entry);
        buf.appendSlice(std.heap.page_allocator, line) catch return;
        buf.append(std.heap.page_allocator, 0) catch return;
    }

    var off: usize = 0;
    while (off < buf.items.len) {
        const n = core.compat.pwriteFd(fd, buf.items[off..], off) catch return;
        if (n == 0) break;
        off += n;
    }
}

pub fn runMuxFloat(
    allocator: std.mem.Allocator,
    command: []const u8,
    title: []const u8,
    cwd: []const u8,
    result_file: []const u8,
    pass_env: bool,
    extra_env: []const u8,
    isolated: bool,
    isolation_profile: []const u8,
    size: []const u8,
    exit_key: []const u8,
    sub: bool,
    no_shell: bool,
    focus: bool,
) !void {
    if (no_shell and command.len == 0) {
        cli_ui.printErr("--command is required with --no-shell", .{});
        std.process.exit(1);
    }

    if (isolation_profile.len > 0) {
        const valid = std.mem.eql(u8, isolation_profile, "none") or
            std.mem.eql(u8, isolation_profile, "minimal") or
            std.mem.eql(u8, isolation_profile, "default") or
            std.mem.eql(u8, isolation_profile, "balanced") or
            std.mem.eql(u8, isolation_profile, "sandbox") or
            std.mem.eql(u8, isolation_profile, "full");
        if (!valid) {
            cli_ui.printErr("invalid --isolation profile '{s}' (use: none|minimal|default|balanced|sandbox|full)", .{isolation_profile});
            std.process.exit(1);
        }
    }

    const posix = std.posix;

    // Parse size parameter (format: width,height,shift_x,shift_y)
    var size_width: u16 = 0;
    var size_height: u16 = 0;
    var shift_x: i16 = 0;
    var shift_y: i16 = 0;

    if (size.len > 0) {
        var it = std.mem.splitScalar(u8, size, ',');
        var idx: usize = 0;
        while (it.next()) |part| {
            const trimmed = std.mem.trim(u8, part, " ");
            if (trimmed.len == 0) {
                idx += 1;
                continue;
            }
            switch (idx) {
                0 => size_width = std.fmt.parseInt(u16, trimmed, 10) catch 0,
                1 => size_height = std.fmt.parseInt(u16, trimmed, 10) catch 0,
                2 => shift_x = std.fmt.parseInt(i16, trimmed, 10) catch 0,
                3 => shift_y = std.fmt.parseInt(i16, trimmed, 10) catch 0,
                else => break,
            }
            idx += 1;
        }
    }

    // Collect env entries.
    var env_list: std.ArrayList([]const u8) = .empty;
    defer env_list.deinit(allocator);

    if (pass_env) {
        var env_map = core.compat.getEnvMap(allocator) catch std.process.Environ.Map.init(allocator);
        defer env_map.deinit();
        var it = env_map.iterator();
        while (it.next()) |entry| {
            const line = std.fmt.allocPrint(allocator, "{s}={s}", .{ entry.key_ptr.*, entry.value_ptr.* }) catch continue;
            env_list.append(allocator, line) catch {
                allocator.free(line);
                continue;
            };
        }
    }

    // Parse extra_env (comma-separated KEY=VALUE pairs).
    if (extra_env.len > 0) {
        var it = std.mem.splitScalar(u8, extra_env, ',');
        while (it.next()) |item| {
            const trimmed = std.mem.trim(u8, item, " ");
            if (trimmed.len == 0) continue;
            env_list.append(allocator, trimmed) catch continue;
        }
    }

    // Connect to SES.
    const ses_path = ipc.getSesSocketPath(allocator) catch {
        cli_ui.printErr("cannot determine ses socket path", .{});
        std.process.exit(1);
    };
    defer allocator.free(ses_path);

    var client = ipc.Client.connect(ses_path) catch |err| {
        if (err == error.ConnectionRefused or err == error.FileNotFound) {
            cli_ui.printErr("ses daemon is not running", .{});
            std.process.exit(1);
        }
        return err;
    };
    defer client.close();
    const fd = client.fd;

    // Send versioned CLI handshake.
    wire.sendCliHandshake(fd) catch |err| {
        cli_ui.printErr("failed to handshake with ses: {s}", .{@errorName(err)});
        std.process.exit(1);
    };

    // Determine result path for wait_for_exit.
    var owned_result_path: ?[]u8 = null;
    defer if (owned_result_path) |p| allocator.free(p);
    const actual_result_path: []const u8 = if (result_file.len > 0)
        result_file
    else blk: {
        const tmp_uuid = ipc.generateUuid();
        const socket_dir = ipc.getSocketDir(allocator) catch break :blk "";
        defer allocator.free(socket_dir);
        owned_result_path = std.fmt.allocPrint(allocator, "{s}/float-{s}.result", .{ socket_dir, tmp_uuid }) catch break :blk "";
        break :blk owned_result_path.?;
    };

    // Identify the CALLING pane so SES delivers the float to THIS session.
    //
    // HEXE_SESSION alone is not enough: pane shells are spawned by the pod, so
    // they never inherit the frontend's setenv, and a session uuid can change on
    // reattach anyway. The pod always exports HEXE_PANE_UUID and a pane uuid is
    // stable, so fall back to it — SES maps it to the session that currently
    // owns the pane. Without this the request is untargeted and, with more than
    // one session open, the float surfaced in the wrong one.
    var source_session_id: [32]u8 = @splat(0);
    if (core.compat.getenv("HEXE_SESSION")) |sid| {
        if (sid.len == 32) {
            @memcpy(&source_session_id, sid);
        }
    }
    const zero_id: [32]u8 = @splat(0);
    if (std.mem.eql(u8, &source_session_id, &zero_id)) {
        if (core.compat.getenv("HEXE_PANE_UUID")) |pane_uuid| {
            if (pane_uuid.len == 32) {
                @memcpy(&source_session_id, pane_uuid);
            }
        }
    }

    // `--sub` means "a sub-float of the pane I am running in", which is the
    // only parent an agent inside a float ever wants. Taken from the
    // environment rather than asked for, because the caller cannot know its own
    // uuid any other way, and naming someone else's float would let one agent
    // hang panes off another's.
    var parent_pane: [32]u8 = @splat(0);
    if (sub) {
        const own = core.compat.getenv("HEXE_PANE_UUID") orelse {
            cli_ui.printErr("--sub needs a parent, and this is not running inside a hexe pane", .{});
            std.process.exit(1);
        };
        if (own.len != 32) {
            cli_ui.printErr("HEXE_PANE_UUID is not a pane uuid", .{});
            std.process.exit(1);
        }
        @memcpy(&parent_pane, own);
        publishCallerEnvToPaneFd();
    }

    // Build FloatRequest.
    //
    // `wait_for_exit` for an ordinary CLI float, because that caller wants the
    // float's output: `dir=$(hexe terminal float … yazi …)`. NOT for `--sub`,
    // which opens a lasting member of a family rather than asking a question —
    // an agent that blocked until its helper closed could not go on using it.
    const flags: u8 = (if (sub) @as(u8, 0) else 1) |
        (if (isolated) @as(u8, 2) else 0) |
        (if (no_shell) @as(u8, 4) else 0) |
        (if (focus) @as(u8, 8) else 0);
    const req = wire.FloatRequest{
        .flags = flags,
        .cmd_len = @intCast(command.len),
        .title_len = @intCast(title.len),
        .cwd_len = @intCast(cwd.len),
        .result_path_len = @intCast(actual_result_path.len),
        .exit_key_len = @intCast(@min(exit_key.len, 255)),
        .isolation_profile_len = @intCast(@min(isolation_profile.len, 255)),
        .env_count = @intCast(env_list.items.len),
        .size_width = size_width,
        .size_height = size_height,
        .shift_x = shift_x,
        .shift_y = shift_y,
        .source_session_id = source_session_id,
        .parent_pane = parent_pane,
    };

    // Build trailing data: cmd + title + cwd + result_path + exit_key + isolation_profile + env entries (each: u16 len + bytes).
    var trail: std.Io.Writer.Allocating = .init(allocator);
    defer trail.deinit();
    const tw = &trail.writer;
    try tw.writeAll(command);
    try tw.writeAll(title);
    try tw.writeAll(cwd);
    try tw.writeAll(actual_result_path);
    try tw.writeAll(exit_key[0..req.exit_key_len]);
    try tw.writeAll(isolation_profile[0..req.isolation_profile_len]);
    for (env_list.items) |entry| {
        const entry_len: u16 = @intCast(entry.len);
        try tw.writeAll(std.mem.asBytes(&entry_len));
        try tw.writeAll(entry);
    }

    // Send the float_request message.
    wire.writeControlWithTrail(fd, .float_request, std.mem.asBytes(&req), trail.written()) catch |err| {
        cli_ui.printErr("failed to send float request: {s}", .{@errorName(err)});
        std.process.exit(1);
    };

    // Wait for the response. wait_for_exit is always on for the CLI, so this
    // blocks until the user CLOSES the float — seconds to hours for an
    // interactive float. Must be UNBOUNDED: the 10s wire default made the CLI
    // give up on any float open longer than 10s and return empty, breaking
    // `dir=$(hexe mux float … yazi …)` and every other capture-based float.
    const hdr = wire.readControlHeaderBlocking(fd) catch {
        cli_ui.printErr("no response from ses", .{});
        std.process.exit(1);
    };
    const msg_type: wire.MsgType = @enumFromInt(hdr.msg_type);

    switch (msg_type) {
        .float_result => {
            const result = wire.readStruct(wire.FloatResult, fd) catch {
                cli_ui.printErr("reading float result failed", .{});
                std.process.exit(1);
            };
            const exit_code: u8 = if (result.exit_code >= 0) @intCast(@min(result.exit_code, 255)) else 1;
            // Read output if any (but skip output if exit key was pressed - code 130)
            if (result.output_len > 0) {
                const output = allocator.alloc(u8, result.output_len) catch {
                    cli_ui.printErr("allocating output buffer failed", .{});
                    std.process.exit(1);
                };
                defer allocator.free(output);
                wire.readExact(fd, output) catch {
                    cli_ui.printErr("reading output failed", .{});
                    std.process.exit(1);
                };
                // Only output if not cancelled via exit key (130 = exit key pressed)
                if (output.len > 0 and exit_code != 130) {
                    _ = core.compat.writeFd(posix.STDOUT_FILENO, output) catch |err| {
                        core.logging.logError("mux_float", "failed to write float output", err);
                    };
                    _ = core.compat.writeFd(posix.STDOUT_FILENO, "\n") catch |err| {
                        core.logging.logError("mux_float", "failed to write float output newline", err);
                    };
                }
            }
            std.process.exit(exit_code);
        },
        .@"error" => {
            // Read error message.
            if (hdr.payload_len > 0 and hdr.payload_len <= 1024) {
                var err_buf: [1024]u8 = undefined;
                wire.readExact(fd, err_buf[0..hdr.payload_len]) catch |err| {
                    cli_ui.printErr("reading float error response: {s}", .{@errorName(err)});
                    std.process.exit(1);
                };
                // The payload is wire.Error{msg_len} followed by the message;
                // printing it raw leaked the length bytes ("\x06\x00no_mux").
                const err_hdr_len = @sizeOf(wire.Error);
                const msg = if (hdr.payload_len > err_hdr_len)
                    err_buf[err_hdr_len..hdr.payload_len]
                else
                    err_buf[0..hdr.payload_len];
                cli_ui.printErr("{s}", .{msg});
            } else {
                cli_ui.printErr("error from ses", .{});
            }
            std.process.exit(1);
        },
        // `--sub` does not wait, so the answer is the new float's identity
        // rather than its exit code. Printed on stdout so the caller can keep
        // it: an agent that opened a helper wants to address it afterwards.
        .float_created => {
            const created = wire.readStruct(wire.FloatCreated, fd) catch {
                cli_ui.printErr("reading float uuid failed", .{});
                std.process.exit(1);
            };
            var out_buf: [128]u8 = undefined;
            var out_w = std.Io.File.stdout().writer(core.compat.io(), &out_buf);
            const out = &out_w.interface;
            out.print("{s}\n", .{created.uuid[0..]}) catch {};
            out.flush() catch {};
            return;
        },
        else => {
            cli_ui.printErr("unexpected response from ses", .{});
            std.process.exit(1);
        },
    }
}
