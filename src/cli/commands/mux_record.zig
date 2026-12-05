const std = @import("std");
const core = @import("core");
const AsciicastWriter = core.recording.asciicast.AsciicastWriter;
const tty = @import("tty.zig");
const cli_ui = core.cli_ui;
const posix = std.posix;

pub const MuxRecordOptions = struct {
    title: []const u8 = "",
    idle_time_limit: ?f64 = null,
    cols: u16 = 0,
    rows: u16 = 0,
};

const SignalPipe = struct {
    pub var write_fd: posix.fd_t = -1;
};

fn stopHandler(_: posix.SIG) callconv(.c) void {
    const fd = SignalPipe.write_fd;
    if (fd < 0) return;
    var b: [1]u8 = .{'T'};
    _ = std.c.write(fd, &b, 1);
}

fn winchHandler(_: posix.SIG) callconv(.c) void {
    const fd = SignalPipe.write_fd;
    if (fd < 0) return;
    var b: [1]u8 = .{'W'};
    _ = std.c.write(fd, &b, 1);
}

pub fn runMuxRecord(
    allocator: std.mem.Allocator,
    session: []const u8,
    out_path: []const u8,
    capture_input: bool,
    opts: MuxRecordOptions,
) !void {
    if (out_path.len == 0) {
        cli_ui.printErr("--out is required for terminal record", .{});
        std.process.exit(1);
    }
    if (session.len == 0) {
        cli_ui.printErr("session name required", .{});
        std.process.exit(1);
    }

    for (session) |ch| {
        const safe = (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or
            (ch >= '0' and ch <= '9') or ch == '-' or ch == '_' or ch == '.';
        if (!safe) {
            cli_ui.printErr("invalid session name: '{s}'", .{session});
            std.process.exit(1);
        }
    }

    var exe_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const exe = core.compat.selfExePath(&exe_buf) catch "hexe";

    const quoted_exe = try shellQuote(allocator, exe);
    defer allocator.free(quoted_exe);
    const attach_cmd = try std.fmt.allocPrint(allocator, "{s} terminal attach '{s}'", .{ quoted_exe, session });
    defer allocator.free(attach_cmd);

    const stdout_is_tty = core.compat.isatty(posix.STDOUT_FILENO);
    const term_size = resolveInitialSize(stdout_is_tty, opts.cols, opts.rows);

    var rec = try AsciicastWriter.init(out_path, .{
        .width = term_size.cols,
        .height = term_size.rows,
        .title = if (opts.title.len > 0) opts.title else "hexe terminal record",
        .command = attach_cmd,
        .idle_time_limit = opts.idle_time_limit,
        .env_term = core.compat.getenv("TERM"),
        .env_shell = core.compat.getenv("SHELL"),
        .strip_queries = true,
        .coalesce_sync_frames = true,
    });
    defer {
        rec.flush() catch |err| {
            core.logging.logError("mux_record", "failed to flush recording", err);
        };
        rec.deinit();
    }

    var pty = try core.Pty.spawn(attach_cmd);
    defer pty.close();
    pty.setSize(term_size.cols, term_size.rows, term_size.cell_w, term_size.cell_h) catch |err| {
        cli_ui.printWarn("failed to set PTY size: {s}", .{@errorName(err)});
    };
    core.ipc.setNonBlocking(pty.master_fd) catch {};

    const stdin_is_tty = core.compat.isatty(posix.STDIN_FILENO);
    var orig_termios: ?posix.termios = null;
    if (stdin_is_tty) {
        orig_termios = try tty.enableRawMode(posix.STDIN_FILENO);
    }
    defer if (orig_termios) |orig| tty.disableRawMode(posix.STDIN_FILENO, orig) catch |err| {
        core.logging.logError("mux_record", "failed to restore terminal mode", err);
    };

    var sig_pipe: [2]posix.fd_t = .{ -1, -1 };
    if (core.compat.pipe() catch null) |fds| {
        sig_pipe = fds;
        core.ipc.setNonBlocking(sig_pipe[0]) catch {};
        core.ipc.setNonBlocking(sig_pipe[1]) catch {};
    }
    defer {
        SignalPipe.write_fd = -1;
        if (sig_pipe[0] >= 0) core.compat.closeFd(sig_pipe[0]);
        if (sig_pipe[1] >= 0) core.compat.closeFd(sig_pipe[1]);
    }

    if (sig_pipe[1] >= 0) {
        SignalPipe.write_fd = sig_pipe[1];
        const stop_sa: posix.Sigaction = .{
            .handler = .{ .handler = stopHandler },
            .mask = posix.sigemptyset(),
            .flags = 0,
        };
        posix.sigaction(.TERM, &stop_sa, null);
        posix.sigaction(.INT, &stop_sa, null);
        posix.sigaction(.HUP, &stop_sa, null);

        const winch_sa: posix.Sigaction = .{
            .handler = .{ .handler = winchHandler },
            .mask = posix.sigemptyset(),
            .flags = 0,
        };
        posix.sigaction(.WINCH, &winch_sa, null);
    }
    const ign: posix.Sigaction = .{
        .handler = .{ .handler = posix.SIG.IGN },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(.PIPE, &ign, null);

    var fds = [_]posix.pollfd{
        .{ .fd = posix.STDIN_FILENO, .events = posix.POLL.IN, .revents = 0 },
        .{ .fd = pty.master_fd, .events = posix.POLL.IN, .revents = 0 },
        .{ .fd = sig_pipe[0], .events = posix.POLL.IN, .revents = 0 },
    };

    var stdout_open = true;
    var headless_responder = HeadlessResponder{ .enabled = !stdin_is_tty };
    var in_buf: [4096]u8 = undefined;
    var out_buf: [16384]u8 = undefined;

    while (true) {
        _ = try posix.poll(&fds, 100);

        if (sig_pipe[0] >= 0 and (fds[2].revents & posix.POLL.IN) != 0) {
            var sig_buf: [64]u8 = undefined;
            var stop_requested = false;
            var winch_requested = false;
            while (true) {
                const n = posix.read(sig_pipe[0], &sig_buf) catch break;
                if (n == 0) break;
                for (sig_buf[0..n]) |b| {
                    if (b == 'T') stop_requested = true;
                    if (b == 'W') winch_requested = true;
                }
            }
            if (winch_requested and stdout_is_tty) {
                const sz = tty.getTermSize();
                pty.setSize(sz.cols, sz.rows, sz.cell_w, sz.cell_h) catch {};
                rec.writeResize(sz.cols, sz.rows) catch |err| {
                    if (err == error.BrokenPipe) break;
                    return err;
                };
            }
            if (stop_requested) {
                if (pty.child_pid > 0) {
                    _ = std.c.kill(pty.child_pid, .TERM);
                }
                _ = drainPty(&pty, &rec, &out_buf, &stdout_open, &headless_responder);
                break;
            }
        }

        if (fds[0].fd >= 0) {
            if ((fds[0].revents & posix.POLL.IN) != 0) {
                const n = posix.read(posix.STDIN_FILENO, &in_buf) catch 0;
                if (n == 0) {
                    fds[0].fd = -1;
                } else {
                    writePtyAll(&pty, in_buf[0..n]);
                    if (capture_input) {
                        rec.writeInput(in_buf[0..n]) catch |err| {
                            if (err == error.BrokenPipe) break;
                            return err;
                        };
                    }
                }
            } else if ((fds[0].revents & (posix.POLL.HUP | posix.POLL.ERR | posix.POLL.NVAL)) != 0) {
                fds[0].fd = -1;
            }
        }

        if ((fds[1].revents & (posix.POLL.IN | posix.POLL.HUP | posix.POLL.ERR)) != 0) {
            const pty_closed = drainPty(&pty, &rec, &out_buf, &stdout_open, &headless_responder);
            if (pty_closed) break;
        }

        if (pty.pollStatus() != null) {
            _ = drainPty(&pty, &rec, &out_buf, &stdout_open, &headless_responder);
            break;
        }
    }
}

const HeadlessResponder = struct {
    enabled: bool = false,
    tail: [16]u8 = undefined,
    tail_len: usize = 0,

    const Entry = struct {
        query: []const u8,
        reply: []const u8,
    };

    const REPLIES = [_]Entry{
        .{ .query = "\x1b[?u", .reply = "\x1b[?1u" },
        .{ .query = "\x1b[>0q", .reply = "\x1bP>|hexe-record(1)\x1b\\" },
        .{ .query = "\x1b[>c", .reply = "\x1b[>0;10;1c" },
        .{ .query = "\x1b[c", .reply = "\x1b[?62;22c" },
        .{ .query = "\x1b[6n", .reply = "\x1b[1;1R" },
    };

    fn inspect(self: *HeadlessResponder, pty: *core.Pty, chunk: []const u8) void {
        if (!self.enabled or chunk.len == 0) return;
        var scan_buf: [16 + 16384]u8 = undefined;
        const prefix_len = self.tail_len;
        @memcpy(scan_buf[0..prefix_len], self.tail[0..prefix_len]);
        const take = @min(chunk.len, 16384);
        @memcpy(scan_buf[prefix_len .. prefix_len + take], chunk[0..take]);
        const combined = scan_buf[0 .. prefix_len + take];

        for (REPLIES) |entry| {
            var pos: usize = 0;
            while (std.mem.indexOfPos(u8, combined, pos, entry.query)) |idx| {
                if (idx + entry.query.len > prefix_len) {
                    writePtyAll(pty, entry.reply);
                }
                pos = idx + entry.query.len;
            }
        }

        const keep = @min(combined.len, self.tail.len);
        @memcpy(self.tail[0..keep], combined[combined.len - keep ..]);
        self.tail_len = keep;
    }
};

fn drainPty(pty: *core.Pty, rec: *AsciicastWriter, out_buf: []u8, stdout_open: *bool, responder: *HeadlessResponder) bool {
    while (true) {
        const n = pty.read(out_buf) catch |err| switch (err) {
            error.WouldBlock => return false,
            else => return true,
        };
        if (n == 0) return true;
        responder.inspect(pty, out_buf[0..n]);
        if (stdout_open.*) {
            writeStdoutAll(out_buf[0..n]) catch {
                stdout_open.* = false;
            };
        }
        rec.writeOutput(out_buf[0..n]) catch |err| {
            if (err == error.BrokenPipe) return true;
            return true;
        };
    }
}

fn writePtyAll(pty: *core.Pty, bytes: []const u8) void {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = pty.write(bytes[off..]) catch |err| switch (err) {
            error.WouldBlock => {
                core.compat.sleepNs(1 * std.time.ns_per_ms);
                continue;
            },
            else => return,
        };
        if (n == 0) return;
        off += n;
    }
}

fn writeStdoutAll(bytes: []const u8) !void {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = core.compat.writeFd(posix.STDOUT_FILENO, bytes[off..]) catch |err| switch (err) {
            error.WouldBlock => {
                core.compat.sleepNs(1 * std.time.ns_per_ms);
                continue;
            },
            else => return err,
        };
        if (n == 0) return error.BrokenPipe;
        off += n;
    }
}

fn resolveInitialSize(stdout_is_tty: bool, cols_opt: u16, rows_opt: u16) tty.TermSize {
    var sz: tty.TermSize = if (stdout_is_tty)
        tty.getTermSize()
    else
        .{
            .cols = parseEnvU16("COLUMNS", 80),
            .rows = parseEnvU16("LINES", 24),
        };
    if (cols_opt > 0) sz.cols = cols_opt;
    if (rows_opt > 0) sz.rows = rows_opt;
    return sz;
}

fn parseEnvU16(name: []const u8, default: u16) u16 {
    const s = core.compat.getenv(name) orelse return default;
    const val = std.fmt.parseInt(u16, s, 10) catch return default;
    return if (val > 0) val else default;
}

fn shellQuote(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try out.append(allocator, '\'');
    for (text) |ch| {
        if (ch == '\'') {
            try out.appendSlice(allocator, "'\"'\"'");
        } else {
            try out.append(allocator, ch);
        }
    }
    try out.append(allocator, '\'');
    return out.toOwnedSlice(allocator);
}
