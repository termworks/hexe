//! Per-session snapshot of the attaching frontend's display and SSH variables.
const std = @import("std");
const posix = std.posix;
const core = @import("core");
const compat = core.compat;
const ipc = core.ipc;
const pane_spawn = @import("pane_spawn.zig");

pub const synced_keys = [_][]const u8{
    "WAYPIPE_SOCK",
    "WAYLAND_DISPLAY",
    "WAYLAND_SOCKET",
    "DISPLAY",
    "XAUTHORITY",
    "HYPRLAND_INSTANCE_SIGNATURE",
    "SSH_AUTH_SOCK",
    "SSH_CONNECTION",
    "SSH_CLIENT",
    "SSH_TTY",
    "KITTY_WINDOW_ID",
    "TERM_PROGRAM",
    "TERM_EXT_OSC",
    "NO_OSC44XXX",
    "COLORTERM",
};

fn hasUnsafeChars(val: []const u8) bool {
    for (val) |c| {
        if (c == '\n' or c == '\r' or c == 0) return true;
    }
    return false;
}

/// Format synced variables as `KEY=VALUE\n` or `!KEY\n` when absent or empty.
pub fn formatSnapshot(allocator: std.mem.Allocator, session_env_blob: ?[]const u8) ![]u8 {
    var entries: ?[]const []const u8 = null;
    defer if (entries) |list| allocator.free(list);
    if (session_env_blob) |blob| {
        entries = try pane_spawn.parseSessionEnv(allocator, blob);
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    const no_osc = core.outer_caps.OuterExtOscCaps.isDisabledValue(
        pane_spawn.lookupSessionEnv(entries, "NO_OSC44XXX"),
    );

    for (synced_keys) |key| {
        if (no_osc and std.mem.eql(u8, key, "TERM_EXT_OSC")) {
            try out.append(allocator, '!');
            try out.appendSlice(allocator, key);
            try out.append(allocator, '\n');
            continue;
        }
        if (pane_spawn.lookupSessionEnv(entries, key)) |val| {
            if (val.len > 0 and !hasUnsafeChars(val)) {
                try out.appendSlice(allocator, key);
                try out.append(allocator, '=');
                try out.appendSlice(allocator, val);
                try out.append(allocator, '\n');
                continue;
            }
        }
        try out.append(allocator, '!');
        try out.appendSlice(allocator, key);
        try out.append(allocator, '\n');
    }

    return out.toOwnedSlice(allocator);
}

/// Atomically write the snapshot to `path` with mode 0600.
pub fn writeSnapshotToPath(allocator: std.mem.Allocator, path: []const u8, session_env_blob: ?[]const u8) !void {
    const content = try formatSnapshot(allocator, session_env_blob);
    defer allocator.free(content);

    var rand_bytes: [8]u8 = undefined;
    compat.randomBytes(&rand_bytes);
    const suffix = std.fmt.bytesToHex(&rand_bytes, .lower);
    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.tmp.{s}", .{ path, suffix });
    defer allocator.free(tmp_path);

    const fd = try compat.open(tmp_path, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .TRUNC = true,
        .CLOEXEC = true,
    }, 0o600);
    var closed = false;
    errdefer {
        if (!closed) compat.closeFd(fd);
        compat.deleteFile(tmp_path) catch {};
    }

    compat.fchmod(fd, 0o600) catch {};
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    try compat.fileWriteAll(file, content);
    compat.closeFd(fd);
    closed = true;

    try compat.renamePath(tmp_path, path);
}

/// Update the snapshot file for `session_id` from the frontend's environment blob.
pub fn writeSnapshot(allocator: std.mem.Allocator, session_id: [16]u8, session_env_blob: ?[]const u8) void {
    const hex: [32]u8 = std.fmt.bytesToHex(&session_id, .lower);
    const path = ipc.getSessionEnvPath(allocator, &hex) catch |err| {
        core.logging.logError("ses", "failed to resolve session env path", err);
        return;
    };
    defer allocator.free(path);

    if (std.fs.path.dirname(path)) |dir| {
        ipc.ensurePrivateDir(dir) catch |err| {
            core.logging.logError("ses", "failed to ensure session env dir", err);
            return;
        };
    }

    writeSnapshotToPath(allocator, path, session_env_blob) catch |err| {
        core.logging.logError("ses", "failed to write session env snapshot", err);
    };
}

/// Remove the snapshot file for a terminated session.
pub fn removeSnapshot(allocator: std.mem.Allocator, session_id: [16]u8) void {
    const hex: [32]u8 = std.fmt.bytesToHex(&session_id, .lower);
    const path = ipc.getSessionEnvPath(allocator, &hex) catch return;
    defer allocator.free(path);
    compat.deleteFile(path) catch {};
}
