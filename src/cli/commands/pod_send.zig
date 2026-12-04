const std = @import("std");
const core = @import("core");
const shared = @import("shared.zig");
const com = @import("com.zig");
const cli_ui = core.cli_ui;

pub fn runPodSend(
    allocator: std.mem.Allocator,
    uuid: []const u8,
    name: []const u8,
    socket_path: []const u8,
    opts: shared.SendPayloadOpts,
) !void {
    const payload = shared.buildSendPayloadAlloc(allocator, opts) catch |err| {
        switch (err) {
            error.InvalidCtrl => cli_ui.printErr("--ctrl requires a single letter (a-z)", .{}),
            error.InvalidKey => cli_ui.printErr("unknown --key '{s}'", .{opts.key}),
            error.EmptyPayload => cli_ui.printErr("no data to send (use text, --stdin, --key, --ctrl, or --enter)", .{}),
            error.PayloadTooLarge => cli_ui.printErr("payload exceeds 4 MiB limit", .{}),
            else => cli_ui.printErr("failed to build send payload: {s}", .{@errorName(err)}),
        }
        std.process.exit(1);
    };
    defer allocator.free(payload);

    const target_socket = try resolveTargetSocket(allocator, uuid, name, socket_path);
    defer allocator.free(target_socket);

    shared.writePodInputSocket(target_socket, payload) catch |err| {
        if (err == error.PodNotRunning) {
            cli_ui.printErr("pod is not running", .{});
            std.process.exit(1);
        }
        return err;
    };
}

pub fn runPodRead(
    allocator: std.mem.Allocator,
    uuid: []const u8,
    name: []const u8,
    socket_path: []const u8,
    args: com.ReadArgs,
) !void {
    const target_socket = try resolveTargetSocket(allocator, uuid, name, socket_path);
    defer allocator.free(target_socket);
    try com.runReadOnSocket(allocator, target_socket, args);
}

pub fn resolveTargetSocket(allocator: std.mem.Allocator, uuid: []const u8, name: []const u8, socket_path: []const u8) ![]const u8 {
    return shared.resolvePodSocketTarget(allocator, uuid, name, socket_path) catch |err| {
        switch (err) {
            error.InvalidUuid => cli_ui.printErr("--uuid must be 32 hex chars", .{}),
            error.MissingTarget => cli_ui.printErr("must provide --socket, --uuid, or --name", .{}),
            error.AmbiguousPodName => cli_ui.printErr("several pods are called that; use --uuid", .{}),
            else => {},
        }
        return err;
    };
}
