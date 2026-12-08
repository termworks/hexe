//! Zig 0.17 runtime I/O, clock, environment, filesystem, and POSIX syscall
//! helpers shared across hexe modules.

const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const c = std.c;

const c_ext = struct {
    extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
    extern "c" fn close(fd: c_int) c_int;
    extern "c" fn fork() posix.pid_t;
    extern "c" fn _exit(status: c_int) noreturn;
    extern "c" fn pipe2(fds: *[2]posix.fd_t, flags: c_int) c_int;
    extern "c" fn socket(domain: c_int, sock_type: c_int, protocol: c_int) c_int;
    extern "c" fn socketpair(domain: c_int, sock_type: c_int, protocol: c_int, sv: *[2]c_int) c_int;
    extern "c" fn flock(fd: c_int, operation: c_int) c_int;
    extern "c" fn ioctl(fd: c_int, request: c_ulong, ...) c_int;
    extern "c" fn realpath(path: [*:0]const u8, resolved: ?[*]u8) ?[*:0]u8;
};

var runtime_io: ?std.Io = null;
var fallback_threaded: std.Io.Threaded = undefined;
var fallback_initialized: bool = false;

pub fn setIo(io_impl: std.Io) void {
    runtime_io = io_impl;
}

pub fn io() std.Io {
    if (runtime_io) |r| return r;
    if (!fallback_initialized) {
        const envp: [*:null]const ?[*:0]const u8 = @ptrCast(c.environ);
        fallback_threaded = std.Io.Threaded.init(std.heap.c_allocator, .{
            .environ = .{ .block = .{ .slice = std.mem.span(envp) } },
        });
        fallback_initialized = true;
    }
    return fallback_threaded.io();
}

// ---------------------------------------------------------------------------
// Time & sleep
// ---------------------------------------------------------------------------

pub fn milliTimestamp() i64 {
    return std.Io.Clock.real.now(io()).toMilliseconds();
}

pub fn timestamp() i64 {
    return std.Io.Clock.real.now(io()).toSeconds();
}

pub fn nanoTimestamp() i128 {
    return @as(i128, std.Io.Clock.real.now(io()).toNanoseconds());
}

pub fn sleepNs(ns: u64) void {
    io().sleep(.fromNanoseconds(@intCast(ns)), .awake) catch {};
}

pub const Timer = struct {
    start_ts: std.Io.Timestamp,

    pub fn start() error{Unsupported}!Timer {
        return .{ .start_ts = std.Io.Clock.awake.now(io()) };
    }

    pub fn read(self: *const Timer) u64 {
        const now = std.Io.Clock.awake.now(io());
        const ns = self.start_ts.durationTo(now).toNanoseconds();
        return if (ns <= 0) 0 else @intCast(ns);
    }

    pub fn lap(self: *Timer) u64 {
        const now = std.Io.Clock.awake.now(io());
        const ns = self.start_ts.durationTo(now).toNanoseconds();
        self.start_ts = now;
        return if (ns <= 0) 0 else @intCast(ns);
    }

    pub fn reset(self: *Timer) void {
        self.start_ts = std.Io.Clock.awake.now(io());
    }
};

// ---------------------------------------------------------------------------
// Random
// ---------------------------------------------------------------------------

pub fn randomBytes(buf: []u8) void {
    io().random(buf);
}

const IoRandomImpl = struct {
    fn fill(_: *anyopaque, buf: []u8) void {
        io().random(buf);
    }
};

var io_random_dummy: u8 = 0;

pub fn random() std.Random {
    return .{
        .ptr = &io_random_dummy,
        .fillFn = IoRandomImpl.fill,
    };
}

// ---------------------------------------------------------------------------
// Environment & executable path
// ---------------------------------------------------------------------------

pub fn getenv(key: []const u8) ?[]const u8 {
    if (key.len == 0 or key.len >= 512) return null;
    var buf: [512]u8 = undefined;
    @memcpy(buf[0..key.len], key);
    buf[key.len] = 0;
    const raw = c.getenv(buf[0..key.len :0]) orelse return null;
    return std.mem.span(raw);
}

pub fn getenvZ(key: [*:0]const u8) ?[:0]const u8 {
    const raw = c.getenv(key) orelse return null;
    return std.mem.span(raw);
}

pub fn setEnvVar(key: []const u8, value: []const u8) void {
    if (key.len == 0) return;
    const key_z = std.heap.c_allocator.dupeSentinel(u8, key, 0) catch return;
    defer std.heap.c_allocator.free(key_z);
    const val_z = std.heap.c_allocator.dupeSentinel(u8, value, 0) catch return;
    defer std.heap.c_allocator.free(val_z);
    _ = c_ext.setenv(key_z.ptr, val_z.ptr, 1);
}

pub fn getEnvMap(allocator: std.mem.Allocator) !std.process.Environ.Map {
    var map = std.process.Environ.Map.init(allocator);
    errdefer map.deinit();
    var envp = c.environ;
    while (envp[0]) |entry_ptr| : (envp += 1) {
        const entry = std.mem.span(entry_ptr);
        if (std.mem.indexOfScalar(u8, entry, '=')) |eq| {
            try map.put(entry[0..eq], entry[eq + 1 ..]);
        }
    }
    return map;
}

pub fn selfExePath(buf: []u8) ![]u8 {
    const n = try std.process.executablePath(io(), buf);
    return buf[0..n];
}

pub fn selfExePathAlloc(allocator: std.mem.Allocator) ![:0]u8 {
    return std.process.executablePathAlloc(io(), allocator);
}

// ---------------------------------------------------------------------------
// POSIX wrappers removed from std.posix in Zig 0.17
// ---------------------------------------------------------------------------

pub const WriteError = error{
    AccessDenied,
    BrokenPipe,
    ConnectionResetByPeer,
    DiskQuota,
    FileTooBig,
    InputOutput,
    InvalidArgument,
    NoSpaceLeft,
    NotOpenForWriting,
    WouldBlock,
    Unexpected,
};

pub fn errnoFromRet(rc: anytype) posix.E {
    return posix.errno(rc);
}

pub fn closeFd(fd: posix.fd_t) void {
    _ = c_ext.close(fd);
}

pub fn writeFd(fd: posix.fd_t, bytes: []const u8) WriteError!usize {
    if (bytes.len == 0) return 0;
    while (true) {
        const rc = c.write(fd, bytes.ptr, bytes.len);
        if (rc >= 0) return @intCast(rc);
        switch (posix.errno(rc)) {
            .INTR => continue,
            .AGAIN => return error.WouldBlock,
            .BADF => return error.NotOpenForWriting,
            .PIPE => return error.BrokenPipe,
            .CONNRESET => return error.ConnectionResetByPeer,
            .DQUOT => return error.DiskQuota,
            .FBIG => return error.FileTooBig,
            .IO => return error.InputOutput,
            .INVAL => return error.InvalidArgument,
            .NOSPC => return error.NoSpaceLeft,
            .PERM, .ACCES => return error.AccessDenied,
            else => |e| return posix.unexpectedErrno(e),
        }
    }
}

pub fn pwriteFd(fd: posix.fd_t, bytes: []const u8, offset: u64) WriteError!usize {
    if (bytes.len == 0) return 0;
    while (true) {
        const rc = c.pwrite(fd, bytes.ptr, bytes.len, @intCast(offset));
        if (rc >= 0) return @intCast(rc);
        switch (posix.errno(rc)) {
            .INTR => continue,
            .AGAIN => return error.WouldBlock,
            .BADF => return error.NotOpenForWriting,
            .PIPE => return error.BrokenPipe,
            .DQUOT => return error.DiskQuota,
            .FBIG => return error.FileTooBig,
            .IO => return error.InputOutput,
            .INVAL => return error.InvalidArgument,
            .NOSPC => return error.NoSpaceLeft,
            .PERM, .ACCES => return error.AccessDenied,
            else => |e| return posix.unexpectedErrno(e),
        }
    }
}

pub fn readFd(fd: posix.fd_t, buf: []u8) posix.ReadError!usize {
    return posix.read(fd, buf);
}

pub fn isatty(fd: posix.fd_t) bool {
    return c.isatty(fd) != 0;
}

pub fn getcwd(buf: []u8) ![]u8 {
    const ptr = c.getcwd(buf.ptr, buf.len) orelse return error.NameTooLong;
    return std.mem.span(@as([*:0]u8, @ptrCast(ptr)));
}

pub fn chdir(path: []const u8) !void {
    const z = try posix.toPosixPath(path);
    return chdirZ(&z);
}

pub fn chdirZ(path: [*:0]const u8) !void {
    if (c.chdir(path) != 0) return error.FileNotFound;
}

pub fn open(path: []const u8, flags: posix.O, mode: posix.mode_t) !posix.fd_t {
    const z = try posix.toPosixPath(path);
    return openZ(&z, flags, mode);
}

pub fn openZ(path: [*:0]const u8, flags: posix.O, mode: posix.mode_t) !posix.fd_t {
    while (true) {
        const rc = c.open(path, flags, mode);
        if (rc >= 0) return rc;
        switch (posix.errno(rc)) {
            .INTR => continue,
            .ACCES, .PERM => return error.AccessDenied,
            .EXIST => return error.PathAlreadyExists,
            .NOENT => return error.FileNotFound,
            .NOTDIR => return error.NotDir,
            .ISDIR => return error.IsDir,
            .MFILE => return error.ProcessFdQuotaExceeded,
            .NFILE => return error.SystemFdQuotaExceeded,
            .NAMETOOLONG => return error.NameTooLong,
            else => |e| return posix.unexpectedErrno(e),
        }
    }
}

pub fn fcntl(fd: posix.fd_t, cmd: c_int, arg: usize) !usize {
    const rc = c.fcntl(fd, cmd, arg);
    if (rc < 0) return error.Unexpected;
    return @intCast(rc);
}

pub fn dup2(old_fd: posix.fd_t, new_fd: posix.fd_t) !void {
    while (true) {
        const rc = c.dup2(old_fd, new_fd);
        if (rc >= 0) return;
        switch (posix.errno(rc)) {
            .INTR => continue,
            else => |e| return posix.unexpectedErrno(e),
        }
    }
}

pub fn pipe() ![2]posix.fd_t {
    var fds: [2]posix.fd_t = undefined;
    if (c.pipe(&fds) != 0) return error.SystemResources;
    return fds;
}

pub fn pipe2(flags: posix.O) ![2]posix.fd_t {
    var fds: [2]posix.fd_t = undefined;
    const raw_flags: c_int = @bitCast(flags);
    if (c_ext.pipe2(&fds, raw_flags) != 0) return error.SystemResources;
    return fds;
}

pub fn forkProcess() !posix.pid_t {
    const rc = c_ext.fork();
    if (rc < 0) return error.SystemResources;
    return rc;
}

pub fn execveZ(
    path: [*:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
) !noreturn {
    _ = c.execve(path, argv, envp);
    return error.FileNotFound;
}

pub const WaitPidResult = struct {
    pid: posix.pid_t,
    status: u32,
};

pub fn waitpid(pid: posix.pid_t, flags: u32) WaitPidResult {
    var status: c_int = 0;
    while (true) {
        const rc = c.waitpid(pid, &status, @intCast(flags));
        if (rc < 0 and posix.errno(rc) == .INTR) continue;
        return .{
            .pid = if (rc < 0) 0 else rc,
            .status = @bitCast(status),
        };
    }
}

pub fn exitNow(status: u8) noreturn {
    c_ext._exit(@intCast(status));
}

pub fn fchmod(fd: posix.fd_t, mode: posix.mode_t) !void {
    if (c.fchmod(fd, mode) != 0) return error.AccessDenied;
}

pub fn ftruncate(fd: posix.fd_t, length: u64) !void {
    if (c.ftruncate(fd, @intCast(length)) != 0) return error.Unexpected;
}

pub const FileStat = struct {
    mode: posix.mode_t,
    uid: posix.uid_t,
    gid: posix.gid_t,
    size: i64,
    ino: u64,
    nlink: u32,
    mtime_sec: i64,
};

fn statxToFileStat(stx: linux.Statx) FileStat {
    return .{
        .mode = @intCast(stx.mode),
        .uid = stx.uid,
        .gid = stx.gid,
        .size = @intCast(stx.size),
        .ino = stx.ino,
        .nlink = stx.nlink,
        .mtime_sec = stx.mtime.sec,
    };
}

pub fn fstat(fd: posix.fd_t) !FileStat {
    var stx: linux.Statx = undefined;
    const mask: linux.STATX = .{
        .TYPE = true,
        .MODE = true,
        .UID = true,
        .GID = true,
        .SIZE = true,
        .INO = true,
        .NLINK = true,
        .MTIME = true,
    };
    const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, mask, &stx);
    if (linux.errno(rc) != .SUCCESS) return error.Unexpected;
    return statxToFileStat(stx);
}

pub fn flockFd(fd: posix.fd_t, op: i32) !void {
    while (true) {
        const rc = c_ext.flock(fd, op);
        if (rc == 0) return;
        switch (posix.errno(rc)) {
            .INTR => continue,
            .AGAIN => return error.WouldBlock,
            else => |e| return posix.unexpectedErrno(e),
        }
    }
}

pub fn socketFd(domain: u32, sock_type: u32, protocol: u32) !posix.socket_t {
    const rc = c_ext.socket(@intCast(domain), @intCast(sock_type), @intCast(protocol));
    if (rc < 0) return error.SystemResources;
    return rc;
}

pub fn socketPair(domain: c_int, sock_type: c_int, protocol: c_int) ![2]posix.fd_t {
    var fds: [2]c_int = undefined;
    if (c_ext.socketpair(domain, sock_type, protocol, &fds) != 0) return error.SystemResources;
    return fds;
}

pub fn bindFd(sock: posix.socket_t, addr: *const posix.sockaddr, len: posix.socklen_t) !void {
    const rc = c.bind(sock, addr, len);
    if (rc != 0) {
        return switch (posix.errno(rc)) {
            .ADDRINUSE => error.AddressInUse,
            .ADDRNOTAVAIL => error.AddressNotAvailable,
            .ACCES, .PERM => error.AccessDenied,
            .NOENT => error.FileNotFound,
            else => error.Unexpected,
        };
    }
}

pub fn getsocknameFd(sock: posix.socket_t, addr: *posix.sockaddr, len: *posix.socklen_t) !void {
    if (c.getsockname(sock, addr, len) != 0) return error.Unexpected;
}

pub fn listenFd(sock: posix.socket_t, backlog: u31) !void {
    if (c.listen(sock, backlog) != 0) return error.Unexpected;
}

pub fn acceptFd(sock: posix.socket_t, addr: ?*posix.sockaddr, len: ?*posix.socklen_t, flags: u32) !posix.socket_t {
    while (true) {
        const rc = c.accept4(sock, addr, len, flags);
        if (rc >= 0) return rc;
        switch (posix.errno(rc)) {
            .INTR => continue,
            .AGAIN => return error.WouldBlock,
            .CONNABORTED => return error.ConnectionAborted,
            .MFILE => return error.ProcessFdQuotaExceeded,
            .NFILE => return error.SystemFdQuotaExceeded,
            else => |e| return posix.unexpectedErrno(e),
        }
    }
}

pub fn connectFd(sock: posix.socket_t, addr: *const posix.sockaddr, len: posix.socklen_t) !void {
    while (true) {
        const rc = c.connect(sock, addr, len);
        if (rc == 0) return;
        switch (posix.errno(rc)) {
            .INTR => continue,
            .INPROGRESS, .AGAIN => return error.WouldBlock,
            .CONNREFUSED => return error.ConnectionRefused,
            .NOENT => return error.FileNotFound,
            .ACCES, .PERM => return error.AccessDenied,
            .TIMEDOUT => return error.ConnectionTimedOut,
            else => |e| return posix.unexpectedErrno(e),
        }
    }
}

pub fn getsockoptError(sock: posix.socket_t) !void {
    var err_code: c_int = 0;
    var len: posix.socklen_t = @sizeOf(c_int);
    if (c.getsockopt(sock, posix.SOL.SOCKET, posix.SO.ERROR, &err_code, &len) != 0) {
        return error.Unexpected;
    }
    if (err_code == 0) return;
    return switch (@as(posix.E, @enumFromInt(err_code))) {
        .CONNREFUSED => error.ConnectionRefused,
        .TIMEDOUT => error.ConnectionTimedOut,
        .ACCES, .PERM => error.AccessDenied,
        .NOENT => error.FileNotFound,
        .CONNRESET => error.ConnectionResetByPeer,
        else => error.Unexpected,
    };
}

pub fn shutdownFd(sock: posix.socket_t, how: enum { recv, send, both }) !void {
    const flag: c_int = switch (how) {
        .recv => posix.SHUT.RD,
        .send => posix.SHUT.WR,
        .both => posix.SHUT.RDWR,
    };
    _ = c.shutdown(sock, flag);
}

pub fn closeSocketFd(sock: posix.socket_t) void {
    _ = c.shutdown(sock, posix.SHUT.RDWR);
    closeFd(sock);
}

pub fn unlinkPath(path: []const u8) !void {
    const z = try posix.toPosixPath(path);
    if (c.unlink(&z) != 0) {
        return switch (posix.errno(-1)) {
            .NOENT => error.FileNotFound,
            .ACCES, .PERM => error.AccessDenied,
            else => error.Unexpected,
        };
    }
}

pub fn ioctlRaw(fd: posix.fd_t, req: c_ulong, arg: usize) c_int {
    return c_ext.ioctl(fd, req, arg);
}

pub fn getpid() posix.pid_t {
    return c.getpid();
}

pub fn getuid() posix.uid_t {
    return c.getuid();
}

pub fn geteuid() posix.uid_t {
    return c.geteuid();
}

pub fn setsid() !posix.pid_t {
    const rc = c.setsid();
    if (rc < 0) return error.PermissionDenied;
    return rc;
}

pub fn readlinkPath(path: []const u8, buf: []u8) ![]u8 {
    const z = try posix.toPosixPath(path);
    const rc = c.readlink(&z, buf.ptr, buf.len);
    if (rc < 0) return error.FileNotFound;
    return buf[0..@intCast(rc)];
}

// ---------------------------------------------------------------------------
// Filesystem convenience helpers (using std.Io.Dir / std.Io.File + compat.io)
// ---------------------------------------------------------------------------

pub fn openFile(path: []const u8, opts: std.Io.Dir.OpenFileOptions) !std.Io.File {
    if (std.fs.path.isAbsolute(path)) {
        return std.Io.Dir.openFileAbsolute(io(), path, opts);
    }
    return std.Io.Dir.cwd().openFile(io(), path, opts);
}

pub fn createFile(path: []const u8, opts: std.Io.Dir.CreateFileOptions) !std.Io.File {
    if (std.fs.path.isAbsolute(path)) {
        return std.Io.Dir.createFileAbsolute(io(), path, opts);
    }
    return std.Io.Dir.cwd().createFile(io(), path, opts);
}

pub fn deleteFile(path: []const u8) !void {
    if (std.fs.path.isAbsolute(path)) {
        return std.Io.Dir.deleteFileAbsolute(io(), path);
    }
    return std.Io.Dir.cwd().deleteFile(io(), path);
}

pub fn accessPath(path: []const u8, opts: std.Io.Dir.AccessOptions) !void {
    if (std.fs.path.isAbsolute(path)) {
        return std.Io.Dir.accessAbsolute(io(), path, opts);
    }
    return std.Io.Dir.cwd().access(io(), path, opts);
}

pub fn openDir(path: []const u8, opts: std.Io.Dir.OpenOptions) !std.Io.Dir {
    if (std.fs.path.isAbsolute(path)) {
        return std.Io.Dir.openDirAbsolute(io(), path, opts);
    }
    return std.Io.Dir.cwd().openDir(io(), path, opts);
}

pub fn makePath(path: []const u8) !void {
    return std.Io.Dir.cwd().createDirPath(io(), path);
}

pub fn renamePath(old_path: []const u8, new_path: []const u8) !void {
    if (std.fs.path.isAbsolute(old_path) and std.fs.path.isAbsolute(new_path)) {
        return std.Io.Dir.renameAbsolute(old_path, new_path, io());
    }
    return std.Io.Dir.cwd().rename(old_path, std.Io.Dir.cwd(), new_path, io());
}

pub fn readFileAlloc(allocator: std.mem.Allocator, path: []const u8, max_bytes: usize) ![]u8 {
    const file = try openFile(path, .{});
    defer file.close(io());

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var buf: [4096]u8 = undefined;
    while (true) {
        const n = fileRead(file, &buf) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        if (out.items.len + n > max_bytes) return error.StreamTooLong;
        try out.appendSlice(allocator, buf[0..n]);
    }
    return out.toOwnedSlice(allocator);
}

pub fn fileWriteAll(file: std.Io.File, bytes: []const u8) !void {
    return file.writeStreamingAll(io(), bytes);
}

pub fn fileRead(file: std.Io.File, buf: []u8) !usize {
    var bufs = [_][]u8{buf};
    return file.readStreaming(io(), &bufs);
}

pub fn stdoutWriteAll(bytes: []const u8) !void {
    return std.Io.File.stdout().writeStreamingAll(io(), bytes);
}

pub fn stderrWriteAll(bytes: []const u8) !void {
    return std.Io.File.stderr().writeStreamingAll(io(), bytes);
}

pub fn connectUnixSocket(path: []const u8) !std.Io.File {
    const sock = try socketFd(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0);
    errdefer closeFd(sock);

    var addr: posix.sockaddr.un = .{ .family = posix.AF.UNIX, .path = @splat(0) };
    if (path.len >= addr.path.len) return error.NameTooLong;
    @memcpy(addr.path[0..path.len], path);
    try connectFd(sock, @ptrCast(&addr), @intCast(@offsetOf(posix.sockaddr.un, "path") + path.len + 1));
    return .{ .handle = sock, .flags = .{ .nonblocking = false } };
}

pub fn realpathAlloc(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const z = try posix.toPosixPath(path);
    var resolved: [std.fs.max_path_bytes]u8 = undefined;
    const ptr = c_ext.realpath(&z, &resolved) orelse return error.FileNotFound;
    return allocator.dupe(u8, std.mem.span(ptr));
}

pub fn statPath(path: []const u8) !FileStat {
    const z = try posix.toPosixPath(path);
    var stx: linux.Statx = undefined;
    const mask: linux.STATX = .{
        .TYPE = true,
        .MODE = true,
        .UID = true,
        .GID = true,
        .SIZE = true,
        .INO = true,
        .NLINK = true,
        .MTIME = true,
    };
    const rc = linux.statx(linux.AT.FDCWD, &z, 0, mask, &stx);
    return switch (linux.errno(rc)) {
        .SUCCESS => statxToFileStat(stx),
        .NOENT => error.FileNotFound,
        .ACCES, .PERM => error.AccessDenied,
        .NOTDIR => error.NotDir,
        .NAMETOOLONG => error.NameTooLong,
        else => error.Unexpected,
    };
}

pub fn fileSeekFromEnd(file: std.Io.File, offset: i64) !void {
    const rc = c.lseek(file.handle, offset, c.SEEK.END);
    if (rc < 0) return error.Unexpected;
}

pub fn execvpeZ(
    file: [*:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
) !noreturn {
    const file_slice = std.mem.span(file);
    if (std.mem.indexOfScalar(u8, file_slice, '/') != null) {
        _ = c.execve(file, argv, envp);
        return execErrnoToError(posix.errno(-1));
    }

    const path_env = blk: {
        var i: usize = 0;
        while (envp[i]) |entry_ptr| : (i += 1) {
            const entry = std.mem.span(entry_ptr);
            if (std.mem.startsWith(u8, entry, "PATH=")) break :blk entry[5..];
        }
        break :blk getenv("PATH") orelse "/usr/local/bin:/usr/bin:/bin";
    };

    var seen_eacces = false;
    var it = std.mem.splitScalar(u8, path_env, ':');
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    while (it.next()) |dir| {
        const prefix = if (dir.len == 0) "." else dir;
        if (prefix.len + 1 + file_slice.len + 1 > path_buf.len) continue;
        @memcpy(path_buf[0..prefix.len], prefix);
        path_buf[prefix.len] = '/';
        @memcpy(path_buf[prefix.len + 1 ..][0..file_slice.len], file_slice);
        path_buf[prefix.len + 1 + file_slice.len] = 0;
        _ = c.execve(path_buf[0 .. prefix.len + 1 + file_slice.len :0], argv, envp);
        switch (posix.errno(-1)) {
            .NOENT, .NOTDIR => continue,
            .ACCES, .PERM => seen_eacces = true,
            else => |e| return execErrnoToError(e),
        }
    }
    return if (seen_eacces) error.AccessDenied else error.FileNotFound;
}

fn execErrnoToError(e: posix.E) anyerror {
    return switch (e) {
        .NOENT, .NOTDIR => error.FileNotFound,
        .ACCES => error.AccessDenied,
        .PERM => error.PermissionDenied,
        .NOEXEC => error.InvalidExe,
        else => error.Unexpected,
    };
}

test "compat basic clock, random, and env" {
    std.testing.refAllDecls(@This());
    try std.testing.expect(milliTimestamp() > 0);
    try std.testing.expect(timestamp() > 0);
    var t = try Timer.start();
    try std.testing.expect(t.read() < 10 * std.time.ns_per_s);
    var buf: [16]u8 = @splat(0);
    randomBytes(&buf);
    var any_nz = false;
    for (buf) |b| if (b != 0) {
        any_nz = true;
    };
    try std.testing.expect(any_nz);
}
