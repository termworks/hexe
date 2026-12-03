const std = @import("std");
const core = @import("core");
const com = @import("com.zig");
const mux_wait = @import("mux_wait.zig");
const pod_send = @import("pod_send.zig");
const shared = @import("shared.zig");
const cli_ui = core.cli_ui;

pub const RunArgs = struct {
    target: shared.PaneTarget = .{},
    cmd: []const u8 = "",
    timeout_ms: u64 = 0,
    idle_ms: u64 = 0,
    lines: u32 = 80,
    json: bool = false,
};

pub fn runTerminalRun(allocator: std.mem.Allocator, args: RunArgs) !void {
    if (args.cmd.len == 0) {
        cli_ui.printErr("command text is required", .{});
        std.process.exit(1);
    }
    const resolved = com.resolvePaneTarget(allocator, args.target) catch |err| com.exitUnresolved(err, args.target);
    try runOnBackend(allocator, .{ .ses_pane = resolved.uuid }, &resolved.uuid, args);
}

pub fn runPodRun(
    allocator: std.mem.Allocator,
    uuid: []const u8,
    name: []const u8,
    socket_path: []const u8,
    args: RunArgs,
) !void {
    if (args.cmd.len == 0) {
        cli_ui.printErr("command text is required", .{});
        std.process.exit(1);
    }
    const target_socket = try pod_send.resolveTargetSocket(allocator, uuid, name, socket_path);
    defer allocator.free(target_socket);
    try runOnBackend(allocator, .{ .direct_socket = target_socket }, if (uuid.len == 32) uuid else target_socket, args);
}

fn readBackend(allocator: std.mem.Allocator, backend: com.ReadBackend, req: core.wire.PodReadRequestV2) !shared.PodReadV2 {
    return switch (backend) {
        .direct_socket => |sock| shared.readPodV2Socket(allocator, sock, req),
        .ses_pane => |uuid| com.sesReadPaneV2(allocator, uuid, req),
    };
}

fn sendBackend(allocator: std.mem.Allocator, backend: com.ReadBackend, data: []const u8) !void {
    return switch (backend) {
        .direct_socket => |sock| shared.writePodInputSocket(sock, data),
        .ses_pane => |uuid| com.sesSendPane(allocator, uuid, data),
    };
}

pub fn runOnBackend(
    allocator: std.mem.Allocator,
    backend: com.ReadBackend,
    id_str: []const u8,
    args: RunArgs,
) !void {
    const start_ms = core.compat.milliTimestamp();
    const deadline_ms: ?i64 = if (args.timeout_ms > 0) start_ms + @as(i64, @intCast(args.timeout_ms)) else null;

    var meta = readBackend(allocator, backend, .{
        .mode = @intFromEnum(core.wire.PodReadModeV2.meta),
    }) catch |err| {
        if (err == error.PodNotRunning) {
            cli_ui.printErr("that pane's pod is not running", .{});
            std.process.exit(2);
        }
        cli_ui.printErr("failed to inspect target pane: {s}", .{@errorName(err)});
        std.process.exit(2);
    };
    defer meta.deinit(allocator);

    const has_marks = meta.reply.hasFlag(core.wire.PodReadFlag.has_marks);
    const before_seq = meta.reply.command_end_seq;
    if (!has_marks and args.idle_ms == 0) {
        cli_ui.printErr("target pane has no OSC 133 prompt marks", .{});
        cli_ui.printErrHint("Pass --idle-ms <ms> to wait for output silence on non-OSC-133 shells.", .{});
        std.process.exit(3);
    }

    // Attach observer before sending so fast commands never race past the event.
    const obs_fd = mux_wait.openObserverForBackend(allocator, backend) catch |err| {
        cli_ui.printErr("failed to observe pane: {s}", .{@errorName(err)});
        std.process.exit(2);
    };
    defer core.compat.closeFd(obs_fd);

    const payload = try shared.buildSendPayloadAlloc(allocator, .{ .text = args.cmd, .enter = true });
    defer allocator.free(payload);
    sendBackend(allocator, backend, payload) catch |err| {
        cli_ui.printErr("failed to send command: {s}", .{@errorName(err)});
        std.process.exit(2);
    };

    const cond: mux_wait.WaitCondition = if (has_marks) .command_end else .idle;
    const wait_res_opt = mux_wait.waitOnOpenPodObserver(
        allocator,
        backend,
        obs_fd,
        cond,
        .{
            .idle_ms = if (args.idle_ms > 0) args.idle_ms else 1500,
            .timeout_ms = args.timeout_ms,
            .after_seq = if (has_marks) before_seq else null,
        },
        start_ms,
        deadline_ms,
    ) catch |err| {
        cli_ui.printErr("pane exited while running command: {s}", .{@errorName(err)});
        std.process.exit(2);
    };

    const wait_res = wait_res_opt orelse {
        if (args.json) {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(allocator);
            try out.appendSlice(allocator, "{\"ok\":false,\"timed_out\":true,\"uuid\":");
            try core.prompt_marks.appendJsonString(allocator, &out, id_str);
            var buf: [64]u8 = undefined;
            const tail = try std.fmt.bufPrint(&buf, ",\"elapsed_ms\":{d}}}\n", .{core.compat.milliTimestamp() - start_ms});
            try out.appendSlice(allocator, tail);
            try core.compat.stdoutWriteAll(out.items);
        } else {
            cli_ui.printErr("timed out after {d}ms", .{args.timeout_ms});
        }
        std.process.exit(124);
    };

    var output_res = readBackend(allocator, backend, if (has_marks) .{
        .mode = @intFromEnum(core.wire.PodReadModeV2.commands),
        .count = 1,
    } else .{
        .mode = @intFromEnum(core.wire.PodReadModeV2.lines),
        .count = args.lines,
    }) catch |err| {
        cli_ui.printErr("failed to read command output: {s}", .{@errorName(err)});
        std.process.exit(2);
    };
    defer output_res.deinit(allocator);

    const exit_code: ?i32 = wait_res.exit_code orelse if (output_res.reply.hasFlag(core.wire.PodReadFlag.has_exit_code))
        output_res.reply.last_exit_code
    else
        null;

    if (args.json) {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);
        try out.appendSlice(allocator, "{\"ok\":true,\"uuid\":");
        try core.prompt_marks.appendJsonString(allocator, &out, id_str);
        try out.appendSlice(allocator, ",\"command\":");
        try core.prompt_marks.appendJsonString(allocator, &out, args.cmd);
        try out.appendSlice(allocator, ",\"output\":");
        try core.prompt_marks.appendJsonString(allocator, &out, output_res.text);
        if (exit_code) |ec| {
            var eb: [32]u8 = undefined;
            try out.appendSlice(allocator, try std.fmt.bufPrint(&eb, ",\"exit_code\":{d}", .{ec}));
        } else {
            try out.appendSlice(allocator, ",\"exit_code\":null");
        }
        var tb: [96]u8 = undefined;
        const tail = try std.fmt.bufPrint(&tb, ",\"elapsed_ms\":{d},\"truncated\":{s}}}\n", .{
            wait_res.elapsed_ms,
            if (output_res.reply.hasFlag(core.wire.PodReadFlag.truncated)) "true" else "false",
        });
        try out.appendSlice(allocator, tail);
        try core.compat.stdoutWriteAll(out.items);
        return;
    }

    try core.compat.stdoutWriteAll(output_res.text);
    if (output_res.text.len > 0 and output_res.text[output_res.text.len - 1] != '\n') {
        try core.compat.stdoutWriteAll("\n");
    }
    if (exit_code) |ec| {
        if (ec != 0) std.process.exit(@intCast(@mod(ec, 256)));
    }
}
