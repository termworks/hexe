const std = @import("std");
const posix = std.posix;
const core = @import("core");

pub fn run(allocator: std.mem.Allocator, socket_path: []const u8) !void {
    return runPair(allocator, posix.STDIN_FILENO, posix.STDOUT_FILENO, socket_path);
}

pub fn runOnFd(allocator: std.mem.Allocator, pipe_fd: posix.fd_t, socket_path: []const u8) !void {
    return runPair(allocator, pipe_fd, pipe_fd, socket_path);
}

fn runPair(allocator: std.mem.Allocator, in_fd: posix.fd_t, out_fd: posix.fd_t, socket_path: []const u8) !void {
    var owned_socket_path: ?[]const u8 = null;
    defer if (owned_socket_path) |path| allocator.free(path);

    const resolved_socket = if (socket_path.len > 0)
        socket_path
    else blk: {
        owned_socket_path = try core.ipc.getSesSocketPath(allocator);
        break :blk owned_socket_path.?;
    };

    var client = core.ipc.Client.connect(resolved_socket) catch {
        core.cli_ui.printErr("could not connect to ses daemon socket: {s}", .{resolved_socket});
        return error.SesNotRunning;
    };
    defer client.close();

    const stdin_fd: posix.fd_t = in_fd;
    const stdout_fd: posix.fd_t = out_fd;
    const ses_fd = client.fd;

    var stdin_open = true;
    var buf: [16384]u8 = undefined;

    while (true) {
        var pfds: [2]posix.pollfd = .{
            .{ .fd = ses_fd, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = if (stdin_open) stdin_fd else -1, .events = posix.POLL.IN, .revents = 0 },
        };
        const ready = posix.poll(&pfds, -1) catch |err| return err;
        if (ready == 0) continue;

        if ((pfds[0].revents & (posix.POLL.IN | posix.POLL.HUP | posix.POLL.ERR)) != 0) {
            const n = posix.read(ses_fd, &buf) catch |err| switch (err) {
                error.WouldBlock => continue,
                else => return,
            };
            if (n == 0) return;
            writeAll(stdout_fd, buf[0..n]) catch return;
        }

        if (stdin_open and (pfds[1].revents & (posix.POLL.IN | posix.POLL.HUP | posix.POLL.ERR)) != 0) {
            const n = posix.read(stdin_fd, &buf) catch |err| switch (err) {
                error.WouldBlock => continue,
                else => {
                    stdin_open = false;
                    core.compat.shutdownFd(ses_fd, .send) catch {};
                    continue;
                },
            };
            if (n == 0) {
                stdin_open = false;
                core.compat.shutdownFd(ses_fd, .send) catch {};
            } else {
                writeAll(ses_fd, buf[0..n]) catch return;
            }
        }
    }
}

fn writeAll(fd: posix.fd_t, data: []const u8) !void {
    var offset: usize = 0;
    while (offset < data.len) {
        const wrote = core.compat.writeFd(fd, data[offset..]) catch |err| switch (err) {
            error.WouldBlock => continue,
            error.BrokenPipe, error.ConnectionResetByPeer => return error.BrokenPipe,
            else => return err,
        };
        offset += wrote;
    }
}
