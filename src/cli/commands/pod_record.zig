const std = @import("std");
const posix = std.posix;
const core = @import("core");
const ipc = core.ipc;
const wire = core.wire;
const pod_protocol = core.pod_protocol;
const AsciicastWriter = core.recording.asciicast.AsciicastWriter;
const shared = @import("shared.zig");
const cli_ui = core.cli_ui;

pub const PodRecordOptions = struct {
    title: []const u8 = "",
    idle_time_limit: ?f64 = null,
};

const SignalPipe = struct {
    pub var write_fd: posix.fd_t = -1;
};

fn stopSignalHandler(_: posix.SIG) callconv(.c) void {
    const fd = SignalPipe.write_fd;
    if (fd < 0) return;
    var b: [1]u8 = .{'T'};
    _ = std.c.write(fd, &b, 1);
}

const RecordContext = struct {
    allocator: std.mem.Allocator,
    out_path: []const u8,
    title: []const u8,
    idle_time_limit: ?f64,
    capture_input: bool,
    width: u16,
    height: u16,
    writer: ?AsciicastWriter = null,
    pending_replay: std.ArrayList(u8) = .empty,
    backlog_done: bool = false,
    password_mode: bool = false,
    refused: bool = false,
    failed: ?anyerror = null,

    fn deinit(self: *RecordContext) void {
        self.pending_replay.deinit(self.allocator);
        if (self.writer) |*w| {
            w.flush() catch |err| {
                core.logging.logError("pod_record", "failed to flush recording", err);
            };
            w.deinit();
            self.writer = null;
        }
    }

    fn ensureWriter(self: *RecordContext) !*AsciicastWriter {
        if (self.writer == null) {
            self.writer = try AsciicastWriter.init(self.out_path, .{
                .width = self.width,
                .height = self.height,
                .title = if (self.title.len > 0) self.title else "hexe pod record",
                .command = "hexe pod record",
                .idle_time_limit = self.idle_time_limit,
                .env_term = core.compat.getenv("TERM"),
                .env_shell = core.compat.getenv("SHELL"),
                .strip_queries = true,
                .coalesce_sync_frames = true,
            });
            if (self.pending_replay.items.len > 0) {
                try self.writer.?.writeOutput(self.pending_replay.items);
                self.pending_replay.clearAndFree(self.allocator);
            }
        }
        return &self.writer.?;
    }
};

pub fn runPodRecord(
    allocator: std.mem.Allocator,
    uuid: []const u8,
    name: []const u8,
    socket_path: []const u8,
    out_path: []const u8,
    capture_input: bool,
    opts: PodRecordOptions,
) !void {
    if (out_path.len == 0) {
        cli_ui.printErr("--out is required", .{});
        std.process.exit(1);
    }

    const target_socket = try resolveTargetSocket(allocator, uuid, name, socket_path);
    defer allocator.free(target_socket);

    var client = ipc.Client.connect(target_socket) catch |err| {
        if (err == error.ConnectionRefused or err == error.FileNotFound) {
            cli_ui.printErr("pod is not running", .{});
            std.process.exit(1);
        }
        return err;
    };
    defer client.close();

    wire.sendHandshake(client.fd, wire.POD_HANDSHAKE_AUX_OBSERVER) catch |err| {
        cli_ui.printErr("failed to handshake with pod: {s}", .{@errorName(err)});
        std.process.exit(1);
    };
    ipc.setNonBlocking(client.fd) catch {};
    const conn = client.toConnection();

    var sig_pipe: [2]posix.fd_t = .{ -1, -1 };
    if (core.compat.pipe() catch null) |fds| {
        sig_pipe = fds;
        ipc.setNonBlocking(sig_pipe[0]) catch {};
        ipc.setNonBlocking(sig_pipe[1]) catch {};
    }
    defer {
        SignalPipe.write_fd = -1;
        if (sig_pipe[0] >= 0) core.compat.closeFd(sig_pipe[0]);
        if (sig_pipe[1] >= 0) core.compat.closeFd(sig_pipe[1]);
    }

    if (sig_pipe[1] >= 0) {
        SignalPipe.write_fd = sig_pipe[1];
        const sa: posix.Sigaction = .{
            .handler = .{ .handler = stopSignalHandler },
            .mask = posix.sigemptyset(),
            .flags = 0,
        };
        posix.sigaction(.TERM, &sa, null);
        posix.sigaction(.INT, &sa, null);
        posix.sigaction(.HUP, &sa, null);
    }
    const ign: posix.Sigaction = .{
        .handler = .{ .handler = posix.SIG.IGN },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(.PIPE, &ign, null);

    var reader = try pod_protocol.Reader.init(allocator, pod_protocol.MAX_FRAME_LEN);
    defer reader.deinit(allocator);

    var ctx = RecordContext{
        .allocator = allocator,
        .out_path = out_path,
        .title = opts.title,
        .idle_time_limit = opts.idle_time_limit,
        .capture_input = capture_input,
        .width = parseEnvU16("COLUMNS", 80),
        .height = parseEnvU16("LINES", 24),
    };
    defer ctx.deinit();

    var fds = [_]posix.pollfd{
        .{ .fd = conn.fd, .events = posix.POLL.IN, .revents = 0 },
        .{ .fd = sig_pipe[0], .events = posix.POLL.IN, .revents = 0 },
    };

    var buf: [16384]u8 = undefined;
    var wait_ticks: usize = 0;

    while (true) {
        const ready = try posix.poll(&fds, 200);

        if (sig_pipe[0] >= 0 and (fds[1].revents & posix.POLL.IN) != 0) {
            var drain: [64]u8 = undefined;
            _ = posix.read(sig_pipe[0], &drain) catch 0;
            break;
        }

        if (ready == 0) {
            if (ctx.writer == null and !ctx.refused) {
                wait_ticks += 1;
                if (wait_ticks >= 3) {
                    _ = ctx.ensureWriter() catch |err| return err;
                }
            }
            continue;
        }

        if ((fds[0].revents & (posix.POLL.IN | posix.POLL.HUP | posix.POLL.ERR)) != 0) {
            var eof = false;
            while (true) {
                const n = posix.read(conn.fd, &buf) catch |err| switch (err) {
                    error.WouldBlock => break,
                    error.ConnectionResetByPeer => {
                        eof = true;
                        break;
                    },
                    else => return err,
                };
                if (n == 0) {
                    eof = true;
                    break;
                }
                reader.feed(buf[0..n], @ptrCast(&ctx), podFrameCallback);
                if (reader.hasProtocolError()) {
                    cli_ui.printErr("protocol error while reading pod stream", .{});
                    return error.InvalidData;
                }
                if (ctx.failed) |err| {
                    if (ctx.refused) std.process.exit(1);
                    if (err == error.BrokenPipe) return;
                    return err;
                }
            }
            if (eof) break;
        }
    }
}

fn podFrameCallback(ctx_ptr: *anyopaque, frame: pod_protocol.Frame) void {
    const ctx: *RecordContext = @ptrCast(@alignCast(ctx_ptr));
    if (ctx.failed != null) return;

    switch (frame.frame_type) {
        .output => {
            if (!ctx.backlog_done and ctx.writer == null) {
                ctx.pending_replay.appendSlice(ctx.allocator, frame.payload) catch |err| {
                    ctx.failed = err;
                };
                return;
            }
            const w = ctx.ensureWriter() catch |err| {
                ctx.failed = err;
                return;
            };
            w.writeOutput(frame.payload) catch |err| {
                ctx.failed = err;
            };
        },
        .input => {
            if (ctx.capture_input and !ctx.password_mode) {
                const w = ctx.ensureWriter() catch |err| {
                    ctx.failed = err;
                    return;
                };
                w.writeInput(frame.payload) catch |err| {
                    ctx.failed = err;
                };
            }
        },
        .resize => {
            if (frame.payload.len >= 4) {
                const cols = std.mem.readInt(u16, frame.payload[0..2], .big);
                const rows = std.mem.readInt(u16, frame.payload[2..4], .big);
                if (cols > 0 and rows > 0) {
                    if (ctx.writer) |*w| {
                        w.writeResize(cols, rows) catch |err| {
                            ctx.failed = err;
                        };
                    } else {
                        ctx.width = cols;
                        ctx.height = rows;
                    }
                }
            }
        },
        .backlog_end => {
            ctx.backlog_done = true;
            _ = ctx.ensureWriter() catch |err| {
                ctx.failed = err;
            };
        },
        .password_mode => {
            if (frame.payload.len >= 1) ctx.password_mode = frame.payload[0] != 0;
        },
        .refused => {
            const msg: []const u8 = if (frame.payload.len >= 1) switch (frame.payload[0]) {
                @intFromEnum(pod_protocol.Refusal.blocked) => "pod sharing is disabled for this pane",
                @intFromEnum(pod_protocol.Refusal.at_capacity) => "pod observer slots are full",
                else => "pod refused observer connection",
            } else "pod refused observer connection";
            cli_ui.printErr("{s}", .{msg});
            ctx.refused = true;
            ctx.failed = error.ConnectionRefused;
        },
        else => {},
    }
}

fn parseEnvU16(name: []const u8, default: u16) u16 {
    const s = core.compat.getenv(name) orelse return default;
    const val = std.fmt.parseInt(u16, s, 10) catch return default;
    return if (val > 0) val else default;
}

fn resolveTargetSocket(allocator: std.mem.Allocator, uuid: []const u8, name: []const u8, socket_path: []const u8) ![]const u8 {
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
