const std = @import("std");
const core = @import("core");
const posix = std.posix;

pub const TermSize = struct {
    cols: u16,
    rows: u16,
};

/// Get terminal size using ioctl
pub fn getTermSize() TermSize {
    var ws: posix.winsize = undefined;
    if (core.compat.ioctlRaw(posix.STDOUT_FILENO, std.os.linux.T.IOCGWINSZ, @intFromPtr(&ws)) == 0) {
        // The same ioctl carries the pixel size Kitty placements are measured
        // against. Terminals that report nothing leave the default standing.
        if (ws.col > 0 and ws.row > 0) {
            _ = core.vt.setCellPixels(ws.xpixel / ws.col, ws.ypixel / ws.row);
        }
        return .{
            .cols = if (ws.col > 0) ws.col else 80,
            .rows = if (ws.row > 0) ws.row else 24,
        };
    }
    return .{ .cols = 80, .rows = 24 };
}

/// Enable raw mode for terminal input
pub fn enableRawMode(fd: posix.fd_t) !posix.termios {
    var termios = try posix.tcgetattr(fd);
    const orig = termios;

    termios.iflag.BRKINT = false;
    termios.iflag.ICRNL = false;
    termios.iflag.INPCK = false;
    termios.iflag.ISTRIP = false;
    termios.iflag.IXON = false;
    termios.oflag.OPOST = false;
    termios.cflag.CSIZE = .CS8;
    termios.lflag.ECHO = false;
    termios.lflag.ICANON = false;
    termios.lflag.IEXTEN = false;
    termios.lflag.ISIG = false;
    termios.cc[@intFromEnum(posix.V.TIME)] = 0;
    termios.cc[@intFromEnum(posix.V.MIN)] = 0;

    try posix.tcsetattr(fd, .NOW, termios);
    return orig;
}

/// Disable raw mode (restore original termios)
pub fn disableRawMode(fd: posix.fd_t, orig: posix.termios) !void {
    try posix.tcsetattr(fd, .NOW, orig);
}

/// Probe the outer terminal for OSC 44000/44200 capabilities when TERM_EXT_OSC lacks 44200.
pub fn probeOuterExtOscIfNeeded() void {
    if (core.outer_caps.OuterExtOscCaps.isDisabled()) return;
    const env_caps = core.outer_caps.OuterExtOscCaps.fromEnv();
    if (env_caps.has_44200 and env_caps.has_44600 and env_caps.has_44700) return;
    if (!core.compat.isatty(posix.STDIN_FILENO) or !core.compat.isatty(posix.STDOUT_FILENO)) return;
    if (core.compat.getenv("TERM")) |term_env| {
        if (std.mem.eql(u8, term_env, "dumb")) return;
    }

    const orig = enableRawMode(posix.STDIN_FILENO) catch return;
    defer disableRawMode(posix.STDIN_FILENO, orig) catch {};

    const probe = "\x1b]44000;ask\x1b\\\x1b]44200;ask\x1b\\\x1b]44600;ask\x1b\\\x1b]44700;ask\x1b\\\x1b[c";
    var wrote: usize = 0;
    while (wrote < probe.len) {
        const n = core.compat.writeFd(posix.STDOUT_FILENO, probe[wrote..]) catch return;
        if (n == 0) return;
        wrote += n;
    }

    const is_ssh = core.compat.getenv("SSH_CONNECTION") != null or core.compat.getenv("SSH_TTY") != null;
    const budget_ms: i64 = if (is_ssh) 400 else 100;
    const deadline_ms = core.compat.milliTimestamp() + budget_ms;

    var buf: [1024]u8 = undefined;
    var len: usize = 0;
    var fds = [_]posix.pollfd{.{
        .fd = posix.STDIN_FILENO,
        .events = posix.POLL.IN,
        .revents = 0,
    }};

    while (len < buf.len) {
        const now = core.compat.milliTimestamp();
        if (now >= deadline_ms) break;
        const rem_ms: i32 = @intCast(@min(deadline_ms - now, 50));
        fds[0].revents = 0;
        const ready = posix.poll(&fds, rem_ms) catch break;
        if (ready <= 0) continue;
        if ((fds[0].revents & posix.POLL.IN) == 0) break;
        const n = core.compat.readFd(posix.STDIN_FILENO, buf[len..]) catch |err| switch (err) {
            error.WouldBlock => continue,
            else => break,
        };
        if (n == 0) break;
        len += n;
        if (containsPrimaryDa(buf[0..len])) break;
    }

    var caps = env_caps;
    if (len > 0 and parseOuterExtOscProbeReplies(&caps, buf[0..len])) {
        var spec_buf: [256]u8 = undefined;
        const spec = caps.outerExtOscSpec(&spec_buf);
        if (spec.len > 0) {
            core.compat.setEnvVar("TERM_EXT_OSC", spec);
        }
    }
}

fn containsPrimaryDa(data: []const u8) bool {
    var i: usize = 0;
    while (i < data.len) : (i += 1) {
        var j: usize = undefined;
        if (data[i] == 0x1b and i + 1 < data.len and data[i + 1] == '[') {
            j = i + 2;
        } else if (data[i] == 0x9b) {
            j = i + 1;
        } else {
            continue;
        }
        if (j < data.len and data[j] == '?') j += 1;
        const pstart = j;
        while (j < data.len and ((data[j] >= '0' and data[j] <= '9') or data[j] == ';')) : (j += 1) {}
        if (j > pstart and j < data.len and data[j] == 'c') return true;
    }
    return false;
}

fn parseOuterExtOscProbeReplies(caps: *core.outer_caps.OuterExtOscCaps, data: []const u8) bool {
    var applied = false;
    var i: usize = 0;
    while (i < data.len) : (i += 1) {
        var body_start: usize = undefined;
        if (data[i] == 0x1b and i + 1 < data.len and data[i + 1] == ']') {
            body_start = i + 2;
        } else if (data[i] == 0x9d) {
            body_start = i + 1;
        } else {
            continue;
        }
        var j = body_start;
        while (j < data.len) : (j += 1) {
            if (data[j] == 0x07 or data[j] == 0x9c) {
                if (caps.applyOscReply(data[body_start..j])) applied = true;
                i = j;
                break;
            }
            if (data[j] == 0x1b and j + 1 < data.len and data[j + 1] == '\\') {
                if (caps.applyOscReply(data[body_start..j])) applied = true;
                i = j + 1;
                break;
            }
        }
    }
    return applied;
}

test "outer ext osc probe reply parser handles 44000/44200 and DA1 sentinel" {
    const reply = "\x1b]44000;have;44000:1,44200:1,44300:1,44205:1\x1b\\\x1b]44200;have;1;max=63,z,cur,panel-grad\x1b\\\x1b[?62;4;6;22;28c";
    try std.testing.expect(containsPrimaryDa(reply));
    try std.testing.expect(!containsPrimaryDa("\x1b]44000;have;44000:1\x1b\\"));

    var caps: core.outer_caps.OuterExtOscCaps = .{};
    try std.testing.expect(parseOuterExtOscProbeReplies(&caps, reply));
    try std.testing.expect(caps.has_44200);
    try std.testing.expect(caps.has_44300);
    try std.testing.expect(caps.has_44205);
    try std.testing.expect(caps.has_cur_anchor);
    try std.testing.expect(caps.has_panel_grad);
}
