const std = @import("std");
const posix = std.posix;
const c = std.c;
const compat = @import("compat.zig");
const liblink = @import("liblink");
const ipc = @import("ipc.zig");

const log = std.log.scoped(.frontend_liblink_transport);

pub const default_port: u16 = 2222;

pub const TrustMode = enum {
    strict,
    accept_new,
    insecure_temporary,
};

const c_ssh = struct {
    extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
};

pub const Config = struct {
    host: []const u8,
    user: []const u8,
    identity_path: []const u8,
    port: u16 = default_port,
    trust: TrustMode = .accept_new,
    use_ssh: bool = false,
    remote_hexe_path: []const u8 = "hexe",
    remote_ses_socket: ?[]const u8 = null,
    remote_instance: ?[]const u8 = null,
};

pub const ParsedRemote = struct {
    use_ssh: bool = false,
    host: []const u8 = "",
    port: u16 = 0,
    user: ?[]const u8 = null,
};

/// Parse `[ssh://][user@]host[:port]` into transport mode, host, port, and optional user.
pub fn parseRemoteSpec(raw: []const u8) ParsedRemote {
    var rest = raw;
    var use_ssh = false;
    if (std.mem.startsWith(u8, rest, "ssh://")) {
        use_ssh = true;
        rest = rest["ssh://".len..];
    }
    var user: ?[]const u8 = null;
    if (std.mem.indexOfScalar(u8, rest, '@')) |at| {
        if (at > 0) user = rest[0..at];
        rest = rest[at + 1 ..];
    }
    var host = rest;
    var port: u16 = 0;
    if (std.mem.lastIndexOfScalar(u8, rest, ':')) |ci| {
        if (std.fmt.parseInt(u16, rest[ci + 1 ..], 10)) |p| {
            host = rest[0..ci];
            port = p;
        } else |_| {}
    }
    return .{
        .use_ssh = use_ssh,
        .host = host,
        .port = port,
        .user = user,
    };
}

pub const ConnectResult = struct {
    bridge: *Bridge,
    ctl_fd: posix.fd_t,
    vt_fd: posix.fd_t,
};

pub const Bridge = struct {
    allocator: std.mem.Allocator,
    host: []u8,
    user: []u8,
    identity_path: []u8,
    remote_hexe_path: []u8,
    remote_ses_socket: ?[]u8,
    remote_instance: ?[]u8,
    port: u16,
    trust: TrustMode,
    use_ssh: bool = false,
    ctl_bridge_fd: posix.fd_t,
    vt_bridge_fd: posix.fd_t,
    ctl_thread: ?std.Thread = null,
    vt_thread: ?std.Thread = null,
    ctl_pid: posix.pid_t = 0,
    vt_pid: posix.pid_t = 0,

    pub fn deinit(self: *Bridge) void {
        if (self.ctl_thread) |thread| thread.join();
        if (self.vt_thread) |thread| thread.join();
        if (self.ctl_bridge_fd >= 0) compat.closeFd(self.ctl_bridge_fd);
        if (self.vt_bridge_fd >= 0) compat.closeFd(self.vt_bridge_fd);
        if (self.ctl_pid > 0) {
            posix.kill(self.ctl_pid, posix.SIG.TERM) catch {};
            _ = compat.waitpid(self.ctl_pid, 0);
        }
        if (self.vt_pid > 0) {
            posix.kill(self.vt_pid, posix.SIG.TERM) catch {};
            _ = compat.waitpid(self.vt_pid, 0);
        }
        self.allocator.free(self.host);
        self.allocator.free(self.user);
        self.allocator.free(self.identity_path);
        self.allocator.free(self.remote_hexe_path);
        if (self.remote_ses_socket) |value| self.allocator.free(value);
        if (self.remote_instance) |value| self.allocator.free(value);
        const allocator = self.allocator;
        self.* = undefined;
        allocator.destroy(self);
    }
};

const ChannelKind = enum { ctl, vt };

const WorkerArgs = struct {
    bridge: *Bridge,
    kind: ChannelKind,
};

pub const SingleConnectResult = struct {
    fd: posix.fd_t,
};

const SingleWorkerArgs = struct {
    allocator: std.mem.Allocator,
    host: []u8,
    user: []u8,
    identity_path: []u8,
    remote_hexe_path: []u8,
    remote_ses_socket: ?[]u8,
    remote_instance: ?[]u8,
    port: u16,
    trust: TrustMode,
    local_fd: posix.fd_t,

    fn deinit(self: *SingleWorkerArgs) void {
        if (self.local_fd >= 0) compat.closeFd(self.local_fd);
        self.allocator.free(self.host);
        self.allocator.free(self.user);
        self.allocator.free(self.identity_path);
        self.allocator.free(self.remote_hexe_path);
        if (self.remote_ses_socket) |v| self.allocator.free(v);
        if (self.remote_instance) |v| self.allocator.free(v);
        const alloc = self.allocator;
        self.* = undefined;
        alloc.destroy(self);
    }
};

fn effectiveRemoteHexe(config: Config) []const u8 {
    if (config.remote_hexe_path.len > 0 and !std.mem.eql(u8, config.remote_hexe_path, "hexe")) {
        return config.remote_hexe_path;
    }
    if (compat.getenv("HEXE_REMOTE_BIN")) |env_bin| {
        if (env_bin.len > 0) return env_bin;
    }
    return if (config.remote_hexe_path.len > 0) config.remote_hexe_path else "hexe";
}

fn spawnSshPipeChannel(allocator: std.mem.Allocator, config: Config, auto_reap: bool) !struct { fd: posix.fd_t, pid: posix.pid_t } {
    const pair = try makeSocketPair();
    errdefer {
        compat.closeFd(pair[0]);
        compat.closeFd(pair[1]);
    }

    const remote_cmd = try buildPipeCommand(
        allocator,
        effectiveRemoteHexe(config),
        config.remote_ses_socket,
        config.remote_instance,
    );
    defer allocator.free(remote_cmd);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    var argv: std.ArrayList(?[*:0]const u8) = .empty;
    try argv.append(aa, "ssh");
    try argv.append(aa, "-T");
    try argv.append(aa, "-o");
    try argv.append(aa, "BatchMode=yes");
    try argv.append(aa, "-o");
    try argv.append(aa, switch (config.trust) {
        .strict => "StrictHostKeyChecking=yes",
        .accept_new => "StrictHostKeyChecking=accept-new",
        .insecure_temporary => "StrictHostKeyChecking=no",
    });
    if (config.trust == .insecure_temporary) {
        try argv.append(aa, "-o");
        try argv.append(aa, "UserKnownHostsFile=/dev/null");
        try argv.append(aa, "-o");
        try argv.append(aa, "LogLevel=ERROR");
    }
    if (config.port != 0) {
        try argv.append(aa, "-p");
        const port_str = try std.fmt.allocPrintSentinel(aa, "{d}", .{config.port}, 0);
        try argv.append(aa, port_str);
    }
    if (config.identity_path.len > 0) {
        try argv.append(aa, "-i");
        try argv.append(aa, try aa.dupeSentinel(u8, config.identity_path, 0));
    }
    const target = if (config.user.len > 0)
        try std.fmt.allocPrintSentinel(aa, "{s}@{s}", .{ config.user, config.host }, 0)
    else
        try aa.dupeSentinel(u8, config.host, 0);
    try argv.append(aa, target);
    try argv.append(aa, try aa.dupeSentinel(u8, remote_cmd, 0));
    const argv_z = try argv.toOwnedSliceSentinel(aa, null);

    const pid = try compat.forkProcess();
    if (pid == 0) {
        compat.closeFd(pair[0]);
        if (auto_reap) {
            const grand = compat.forkProcess() catch compat.exitNow(126);
            if (grand != 0) compat.exitNow(0);
        }
        compat.dup2(pair[1], posix.STDIN_FILENO) catch compat.exitNow(126);
        compat.dup2(pair[1], posix.STDOUT_FILENO) catch compat.exitNow(126);
        if (pair[1] > 2) compat.closeFd(pair[1]);
        _ = c_ssh.execvp("ssh", argv_z.ptr);
        compat.exitNow(127);
    }
    compat.closeFd(pair[1]);
    if (auto_reap) {
        _ = compat.waitpid(pid, 0);
        return .{ .fd = pair[0], .pid = 0 };
    }
    return .{ .fd = pair[0], .pid = pid };
}

/// Open a single remote exec channel to `hexe session pipe` backed by a local socketpair fd.
pub fn connectSingle(allocator: std.mem.Allocator, config: Config) !SingleConnectResult {
    if (config.use_ssh) {
        const res = try spawnSshPipeChannel(allocator, config, true);
        return .{ .fd = res.fd };
    }
    const pair = try makeSocketPair();
    errdefer {
        compat.closeFd(pair[0]);
        compat.closeFd(pair[1]);
    }
    const args = try allocator.create(SingleWorkerArgs);
    errdefer allocator.destroy(args);
    args.* = .{
        .allocator = allocator,
        .host = try allocator.dupe(u8, config.host),
        .user = try allocator.dupe(u8, config.user),
        .identity_path = try allocator.dupe(u8, config.identity_path),
        .remote_hexe_path = try allocator.dupe(u8, effectiveRemoteHexe(config)),
        .remote_ses_socket = if (config.remote_ses_socket) |v| try allocator.dupe(u8, v) else null,
        .remote_instance = if (config.remote_instance) |v| try allocator.dupe(u8, v) else null,
        .port = if (config.port != 0) config.port else default_port,
        .trust = config.trust,
        .local_fd = pair[1],
    };
    const thread = std.Thread.spawn(.{}, singleWorkerMain, .{args}) catch |err| {
        args.deinit();
        compat.closeFd(pair[0]);
        return err;
    };
    thread.detach();
    return .{ .fd = pair[0] };
}

fn singleWorkerMain(args: *SingleWorkerArgs) void {
    defer args.deinit();
    var tmp_bridge = Bridge{
        .allocator = args.allocator,
        .host = args.host,
        .user = args.user,
        .identity_path = args.identity_path,
        .remote_hexe_path = args.remote_hexe_path,
        .remote_ses_socket = args.remote_ses_socket,
        .remote_instance = args.remote_instance,
        .port = args.port,
        .trust = args.trust,
        .ctl_bridge_fd = args.local_fd,
        .vt_bridge_fd = -1,
    };
    bridgeSession(&tmp_bridge, .ctl) catch |err| {
        log.warn("single liblink bridge failed: {}", .{err});
    };
    args.local_fd = tmp_bridge.ctl_bridge_fd;
}

pub fn connect(allocator: std.mem.Allocator, config: Config) !ConnectResult {
    const bridge = try allocator.create(Bridge);
    errdefer allocator.destroy(bridge);

    bridge.* = .{
        .allocator = allocator,
        .host = try allocator.dupe(u8, config.host),
        .user = try allocator.dupe(u8, config.user),
        .identity_path = try allocator.dupe(u8, config.identity_path),
        .remote_hexe_path = try allocator.dupe(u8, effectiveRemoteHexe(config)),
        .remote_ses_socket = if (config.remote_ses_socket) |value| try allocator.dupe(u8, value) else null,
        .remote_instance = if (config.remote_instance) |value| try allocator.dupe(u8, value) else null,
        .port = if (config.port != 0) config.port else if (config.use_ssh) 0 else default_port,
        .trust = config.trust,
        .use_ssh = config.use_ssh,
        .ctl_bridge_fd = -1,
        .vt_bridge_fd = -1,
    };
    errdefer {
        allocator.free(bridge.host);
        allocator.free(bridge.user);
        allocator.free(bridge.identity_path);
        allocator.free(bridge.remote_hexe_path);
        if (bridge.remote_ses_socket) |value| allocator.free(value);
        if (bridge.remote_instance) |value| allocator.free(value);
    }

    if (config.use_ssh) {
        const ctl_ch = try spawnSshPipeChannel(allocator, config, false);
        errdefer {
            compat.closeFd(ctl_ch.fd);
            posix.kill(ctl_ch.pid, posix.SIG.TERM) catch {};
            _ = compat.waitpid(ctl_ch.pid, 0);
        }
        const vt_ch = try spawnSshPipeChannel(allocator, config, false);
        bridge.ctl_pid = ctl_ch.pid;
        bridge.vt_pid = vt_ch.pid;
        return .{
            .bridge = bridge,
            .ctl_fd = ctl_ch.fd,
            .vt_fd = vt_ch.fd,
        };
    }

    const ctl_pair = try makeSocketPair();
    errdefer {
        compat.closeFd(ctl_pair[0]);
        compat.closeFd(ctl_pair[1]);
    }
    const vt_pair = try makeSocketPair();
    errdefer {
        compat.closeFd(vt_pair[0]);
        compat.closeFd(vt_pair[1]);
    }

    bridge.ctl_bridge_fd = ctl_pair[1];
    bridge.vt_bridge_fd = vt_pair[1];

    bridge.ctl_thread = try std.Thread.spawn(.{}, workerMain, .{WorkerArgs{
        .bridge = bridge,
        .kind = .ctl,
    }});
    errdefer {
        compat.closeFd(ctl_pair[0]);
        if (bridge.ctl_thread) |thread| thread.join();
    }

    bridge.vt_thread = try std.Thread.spawn(.{}, workerMain, .{WorkerArgs{
        .bridge = bridge,
        .kind = .vt,
    }});
    errdefer {
        compat.closeFd(vt_pair[0]);
        if (bridge.vt_thread) |thread| thread.join();
    }

    return .{
        .bridge = bridge,
        .ctl_fd = ctl_pair[0],
        .vt_fd = vt_pair[0],
    };
}

fn workerMain(args: WorkerArgs) void {
    bridgeSession(args.bridge, args.kind) catch |err| {
        log.warn("{s} bridge session failed: {}", .{ @tagName(args.kind), err });
    };
}

fn bridgeSession(bridge: *Bridge, kind: ChannelKind) !void {
    const local_fd_ptr = switch (kind) {
        .ctl => &bridge.ctl_bridge_fd,
        .vt => &bridge.vt_bridge_fd,
    };
    const local_fd = local_fd_ptr.*;
    if (local_fd < 0) return;
    defer {
        compat.closeFd(local_fd);
        local_fd_ptr.* = -1;
    }

    try ipc.setNonBlocking(local_fd);

    var conn = try connectRemoteRaw(bridge);
    defer conn.deinit();

    const auth_ok = try liblink.auth.workflow.authenticateClient(bridge.allocator, &conn, bridge.user, .{
        .identity_path = bridge.identity_path,
    });
    if (!auth_ok) return error.AuthenticationFailed;

    const command = try buildPipeCommand(bridge.allocator, bridge.remote_hexe_path, bridge.remote_ses_socket, bridge.remote_instance);
    defer bridge.allocator.free(command);

    var session = try conn.requestExec(command);
    defer session.close() catch |err| {
        log.warn("{s} bridge session close failed: {}", .{ @tagName(kind), err });
    };

    var local_eof = false;
    while (true) {
        session.manager.transport.poll(10) catch |err| {
            log.warn("{s} bridge transport poll failed: {}", .{ @tagName(kind), err });
            return err;
        };

        var made_progress = false;
        var remote_closed = false;

        while (true) {
            const message = session.manager.receiveMessage(session.stream_id) catch |err| switch (err) {
                error.NoData, error.EndOfBuffer => break,
                error.StreamClosed, error.StreamNotFound => {
                    remote_closed = true;
                    break;
                },
                else => return err,
            };
            defer session.allocator.free(message);
            made_progress = true;
            if (!try forwardRemoteMessage(local_fd, message)) {
                remote_closed = true;
                break;
            }
        }

        if (!local_eof) {
            var buf: [8192]u8 = undefined;
            const maybe_len: ?usize = posix.read(local_fd, &buf) catch |err| switch (err) {
                error.WouldBlock => null,
                error.ConnectionResetByPeer => return,
                else => return err,
            };
            if (maybe_len) |len| {
                if (len > 0) {
                    try session.sendData(buf[0..len]);
                    made_progress = true;
                } else {
                    local_eof = true;
                    session.sendEof() catch |err| {
                        log.warn("{s} bridge send EOF failed: {}", .{ @tagName(kind), err });
                        return err;
                    };
                }
            }
        }

        if (remote_closed) return;
        if (!made_progress) compat.sleepNs(2 * std.time.ns_per_ms);
    }
}

fn forwardRemoteMessage(local_fd: posix.fd_t, message: []const u8) !bool {
    if (message.len == 0) return true;

    switch (message[0]) {
        94 => {
            var data = try liblink.protocol.channel.ChannelData.decode(std.heap.page_allocator, message);
            defer data.deinit(std.heap.page_allocator);
            try writeAllNonBlocking(local_fd, data.data);
            return true;
        },
        95 => {
            var ext = try liblink.protocol.channel.ChannelExtendedData.decode(std.heap.page_allocator, message);
            defer ext.deinit(std.heap.page_allocator);
            return true;
        },
        96, 97 => return false,
        98 => {
            var req = try liblink.protocol.channel.ChannelRequest.decode(std.heap.page_allocator, message);
            defer req.deinit(std.heap.page_allocator);
            return true;
        },
        else => return true,
    }
}

fn makeSocketPair() ![2]posix.fd_t {
    return compat.socketPair(c.AF.UNIX, c.SOCK.STREAM, 0);
}

fn writeAllNonBlocking(fd: posix.fd_t, data: []const u8) !void {
    var offset: usize = 0;
    while (offset < data.len) {
        const wrote = compat.writeFd(fd, data[offset..]) catch |err| switch (err) {
            error.WouldBlock => {
                compat.sleepNs(1 * std.time.ns_per_ms);
                continue;
            },
            error.BrokenPipe, error.ConnectionResetByPeer => return error.ConnectionResetByPeer,
            else => return err,
        };
        offset += wrote;
    }
}

fn connectRemoteRaw(bridge: *const Bridge) !liblink.connection.ClientConnection {
    var prng = std.Random.DefaultPrng.init(@as(u64, @intCast(compat.nanoTimestamp())));
    const random = prng.random();

    return switch (bridge.trust) {
        .strict => liblink.connection.connectClientTrusted(bridge.allocator, bridge.host, bridge.port, random, .strict),
        .accept_new => liblink.connection.connectClientTrusted(bridge.allocator, bridge.host, bridge.port, random, .accept_new),
        .insecure_temporary => liblink.connection.connectClient(bridge.allocator, bridge.host, bridge.port, random),
    };
}

fn buildPipeCommand(
    allocator: std.mem.Allocator,
    remote_hexe_path: []const u8,
    remote_ses_socket: ?[]const u8,
    remote_instance: ?[]const u8,
) ![]u8 {
    const quoted_hexe = try shellQuoteOwned(allocator, remote_hexe_path);
    defer allocator.free(quoted_hexe);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, quoted_hexe);
    try out.appendSlice(allocator, " session pipe");

    if (remote_ses_socket) |socket_path| {
        const quoted_socket = try shellQuoteOwned(allocator, socket_path);
        defer allocator.free(quoted_socket);
        try out.appendSlice(allocator, " --ses-socket ");
        try out.appendSlice(allocator, quoted_socket);
    } else if (remote_instance) |inst| {
        if (inst.len > 0) {
            const quoted_inst = try shellQuoteOwned(allocator, inst);
            defer allocator.free(quoted_inst);
            try out.appendSlice(allocator, " --instance ");
            try out.appendSlice(allocator, quoted_inst);
        }
    }

    return out.toOwnedSlice(allocator);
}

fn shellQuoteOwned(allocator: std.mem.Allocator, value: []const u8) ![]u8 {
    var buffer: std.ArrayList(u8) = .empty;
    errdefer buffer.deinit(allocator);

    try buffer.append(allocator, '\'');
    for (value) |ch| {
        if (ch == '\'') {
            try buffer.appendSlice(allocator, "'\\''");
        } else {
            try buffer.append(allocator, ch);
        }
    }
    try buffer.append(allocator, '\'');

    return buffer.toOwnedSlice(allocator);
}

test "buildPipeCommand quotes arguments and forwards instance" {
    const allocator = std.testing.allocator;

    const command = try buildPipeCommand(allocator, "/tmp/hexe path", "/tmp/ses socket", null);
    defer allocator.free(command);
    try std.testing.expectEqualStrings("'/tmp/hexe path' session pipe --ses-socket '/tmp/ses socket'", command);

    const inst_cmd = try buildPipeCommand(allocator, "hexe", null, "prod");
    defer allocator.free(inst_cmd);
    try std.testing.expectEqualStrings("'hexe' session pipe --instance 'prod'", inst_cmd);
}

test "parseRemoteSpec handles ssh://, user@, and host:port" {
    const ssh = parseRemoteSpec("ssh://alice@127.0.0.1:2222");
    try std.testing.expect(ssh.use_ssh);
    try std.testing.expectEqualStrings("alice", ssh.user.?);
    try std.testing.expectEqualStrings("127.0.0.1", ssh.host);
    try std.testing.expectEqual(@as(u16, 2222), ssh.port);

    const ll = parseRemoteSpec("hive.netbird:2222");
    try std.testing.expect(!ll.use_ssh);
    try std.testing.expect(ll.user == null);
    try std.testing.expectEqualStrings("hive.netbird", ll.host);
    try std.testing.expectEqual(@as(u16, 2222), ll.port);
}
