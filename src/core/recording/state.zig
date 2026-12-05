const std = @import("std");
const posix = std.posix;
const compat = @import("../compat.zig");
const ipc = @import("../ipc.zig");

pub const Scope = enum { pod, mux };

pub const RecordState = struct {
    pid: i32 = 0,
    scope: Scope = .pod,
    uuid: []const u8 = "",
    name: []const u8 = "",
    socket: []const u8 = "",
    out: []const u8 = "",
    capture_input: bool = false,
    started_ms: i64 = 0,
    start_tick: u64 = 0,

    pub fn deinit(self: RecordState, allocator: std.mem.Allocator) void {
        if (self.uuid.len > 0) allocator.free(self.uuid);
        if (self.name.len > 0) allocator.free(self.name);
        if (self.socket.len > 0) allocator.free(self.socket);
        if (self.out.len > 0) allocator.free(self.out);
    }
};

pub const LockGuard = struct {
    file: std.Io.File,

    pub fn release(self: *LockGuard) void {
        compat.flockFd(self.file.handle, posix.LOCK.UN) catch {};
        self.file.close(compat.io());
        self.* = undefined;
    }
};

pub fn parseScope(scope_raw: []const u8) ?Scope {
    if (scope_raw.len == 0 or std.mem.eql(u8, scope_raw, "pod")) return .pod;
    if (std.mem.eql(u8, scope_raw, "mux")) return .mux;
    return null;
}

pub fn defaultOutPath(scope: Scope) []const u8 {
    return if (scope == .pod) "/tmp/hexe-pod.cast" else "/tmp/hexe-mux.cast";
}

pub fn statePath(allocator: std.mem.Allocator, scope: Scope) ![]u8 {
    const dir = try ipc.getSocketDir(allocator);
    defer allocator.free(dir);
    try ipc.ensurePrivateDir(dir);
    return std.fmt.allocPrint(allocator, "{s}/record-{s}.state", .{ dir, @tagName(scope) });
}

pub fn errLogPath(allocator: std.mem.Allocator, scope: Scope) ![]u8 {
    const dir = try ipc.getSocketDir(allocator);
    defer allocator.free(dir);
    try ipc.ensurePrivateDir(dir);
    return std.fmt.allocPrint(allocator, "{s}/record-{s}.err", .{ dir, @tagName(scope) });
}

pub fn acquireLock(allocator: std.mem.Allocator, scope: Scope) !LockGuard {
    const dir = try ipc.getSocketDir(allocator);
    defer allocator.free(dir);
    try ipc.ensurePrivateDir(dir);
    const lock_path = try std.fmt.allocPrint(allocator, "{s}/record-{s}.lock", .{ dir, @tagName(scope) });
    defer allocator.free(lock_path);

    const file = try compat.createFile(lock_path, .{ .truncate = false, .permissions = .fromMode(0o600) });
    errdefer file.close(compat.io());
    try compat.flockFd(file.handle, posix.LOCK.EX);
    return .{ .file = file };
}

pub fn isPidAlive(pid: i32) bool {
    if (pid <= 0) return false;
    const rc = std.c.kill(pid, @enumFromInt(0));
    if (rc == 0) return true;
    return compat.errnoFromRet(rc) != .SRCH;
}

/// Reads field 22 (starttime) of /proc/<pid>/stat.
pub fn pidStartTime(allocator: std.mem.Allocator, pid: i32) ?u64 {
    if (pid <= 0) return null;
    const path = std.fmt.allocPrint(allocator, "/proc/{d}/stat", .{pid}) catch return null;
    defer allocator.free(path);
    const data = compat.readFileAlloc(allocator, path, 8 * 1024) catch return null;
    defer allocator.free(data);

    const close = std.mem.lastIndexOfScalar(u8, data, ')') orelse return null;
    var it = std.mem.tokenizeScalar(u8, data[close + 1 ..], ' ');
    var idx: usize = 3;
    while (it.next()) |tok| : (idx += 1) {
        if (idx == 22) return std.fmt.parseInt(u64, std.mem.trim(u8, tok, " \n\r"), 10) catch null;
    }
    return null;
}

/// Checks whether `pid` is alive and matches the recorded start_tick.
pub fn isRecorderAlive(allocator: std.mem.Allocator, pid: i32, start_tick: u64) bool {
    if (!isPidAlive(pid)) return false;
    if (start_tick == 0) return true;
    const now_tick = pidStartTime(allocator, pid) orelse return true;
    return now_tick == start_tick;
}

pub fn save(allocator: std.mem.Allocator, path: []const u8, st: RecordState) !void {
    const capture_input_u8: u8 = if (st.capture_input) 1 else 0;
    const payload = try std.fmt.allocPrint(
        allocator,
        "pid={d}\nscope={s}\nuuid={s}\nname={s}\nsocket={s}\nout={s}\ncapture_input={d}\nstarted_ms={d}\nstart_tick={d}\n",
        .{
            st.pid,
            @tagName(st.scope),
            st.uuid,
            st.name,
            st.socket,
            st.out,
            capture_input_u8,
            st.started_ms,
            st.start_tick,
        },
    );
    defer allocator.free(payload);

    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.{d}.tmp", .{ path, compat.getpid() });
    defer allocator.free(tmp_path);

    {
        const file = try compat.createFile(tmp_path, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer file.close(compat.io());
        try compat.fileWriteAll(file, payload);
    }

    compat.renamePath(tmp_path, path) catch |err| {
        compat.deleteFile(tmp_path) catch {};
        return err;
    };
}

pub fn load(allocator: std.mem.Allocator, path: []const u8) !?RecordState {
    const data = compat.readFileAlloc(allocator, path, 16 * 1024) catch return null;
    defer allocator.free(data);

    var st = RecordState{};
    errdefer st.deinit(allocator);

    var lines = std.mem.tokenizeScalar(u8, data, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const k = line[0..eq];
        const v = line[eq + 1 ..];

        if (std.mem.eql(u8, k, "pid")) {
            st.pid = std.fmt.parseInt(i32, v, 10) catch 0;
        } else if (std.mem.eql(u8, k, "scope")) {
            st.scope = if (std.mem.eql(u8, v, "mux")) .mux else .pod;
        } else if (std.mem.eql(u8, k, "uuid")) {
            if (st.uuid.len > 0) allocator.free(st.uuid);
            st.uuid = if (v.len > 0) try allocator.dupe(u8, v) else "";
        } else if (std.mem.eql(u8, k, "name")) {
            if (st.name.len > 0) allocator.free(st.name);
            st.name = if (v.len > 0) try allocator.dupe(u8, v) else "";
        } else if (std.mem.eql(u8, k, "socket")) {
            if (st.socket.len > 0) allocator.free(st.socket);
            st.socket = if (v.len > 0) try allocator.dupe(u8, v) else "";
        } else if (std.mem.eql(u8, k, "out")) {
            if (st.out.len > 0) allocator.free(st.out);
            st.out = if (v.len > 0) try allocator.dupe(u8, v) else "";
        } else if (std.mem.eql(u8, k, "capture_input")) {
            st.capture_input = (std.fmt.parseInt(u8, v, 10) catch 0) != 0;
        } else if (std.mem.eql(u8, k, "started_ms")) {
            st.started_ms = std.fmt.parseInt(i64, v, 10) catch 0;
        } else if (std.mem.eql(u8, k, "start_tick")) {
            st.start_tick = std.fmt.parseInt(u64, v, 10) catch 0;
        }
    }
    return st;
}

test "recording state roundtrips paths with equals signs and checks start_tick" {
    const allocator = std.testing.allocator;
    const path = try std.fmt.allocPrint(allocator, "/tmp/hexe-rec-state-test-{d}.state", .{compat.nanoTimestamp()});
    defer allocator.free(path);
    defer compat.deleteFile(path) catch {};

    const self_pid: i32 = @intCast(compat.getpid());
    const tick = pidStartTime(allocator, self_pid) orelse 0;

    try save(allocator, path, .{
        .pid = self_pid,
        .scope = .mux,
        .uuid = "0123456789abcdef0123456789abcdef",
        .name = "dev=1",
        .socket = "/tmp/a=b.sock",
        .out = "/tmp/demo=x.cast",
        .capture_input = true,
        .started_ms = 123456,
        .start_tick = tick,
    });

    const loaded = (try load(allocator, path)).?;
    defer loaded.deinit(allocator);

    try std.testing.expectEqual(self_pid, loaded.pid);
    try std.testing.expectEqual(Scope.mux, loaded.scope);
    try std.testing.expectEqualStrings("0123456789abcdef0123456789abcdef", loaded.uuid);
    try std.testing.expectEqualStrings("dev=1", loaded.name);
    try std.testing.expectEqualStrings("/tmp/a=b.sock", loaded.socket);
    try std.testing.expectEqualStrings("/tmp/demo=x.cast", loaded.out);
    try std.testing.expect(loaded.capture_input);
    try std.testing.expectEqual(@as(i64, 123456), loaded.started_ms);
    try std.testing.expect(isRecorderAlive(allocator, loaded.pid, loaded.start_tick));
    if (tick > 0) {
        try std.testing.expect(!isRecorderAlive(allocator, loaded.pid, tick + 999));
    }
}
