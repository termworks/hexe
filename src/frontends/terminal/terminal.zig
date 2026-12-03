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
