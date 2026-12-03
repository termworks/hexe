const std = @import("std");
const core = @import("core");
const style = @import("style.zig");

pub const Style = style.Style;
pub const InputResult = style.InputResult;
pub const PopupKey = style.PopupKey;

pub const MAX_LEN: usize = 128;

pub const InputOptions = struct {
    style: ?Style = null,
    subtitle: ?[]const u8 = null,
    placeholder: ?[]const u8 = null,
    initial_value: ?[]const u8 = null,
    hint: ?[]const u8 = null,
    timeout_ms: ?i64 = null,
};

pub const Input = struct {
    allocator: std.mem.Allocator,
    message: []const u8,
    message_owned: bool,
    subtitle: ?[]const u8,
    subtitle_owned: bool,
    placeholder: ?[]const u8,
    placeholder_owned: bool,
    hint: ?[]const u8,
    hint_owned: bool,
    style: Style,
    buf: [MAX_LEN]u8 = @splat(0),
    len: usize = 0,
    cursor: usize = 0,
    submitted: bool = false,
    cancelled: bool = false,
    timeout_ms: ?i64 = null,
    created_at: i64,

    pub fn initOwned(allocator: std.mem.Allocator, message: []const u8, opts: InputOptions) !Input {
        const owned_msg = try allocator.dupe(u8, message);
        errdefer allocator.free(owned_msg);

        var owned_sub: ?[]u8 = null;
        if (opts.subtitle) |sub| owned_sub = try allocator.dupe(u8, sub);
        errdefer if (owned_sub) |s| allocator.free(s);

        var owned_placeholder: ?[]u8 = null;
        if (opts.placeholder) |ph| owned_placeholder = try allocator.dupe(u8, ph);
        errdefer if (owned_placeholder) |p| allocator.free(p);

        var owned_hint: ?[]u8 = null;
        if (opts.hint) |h| owned_hint = try allocator.dupe(u8, h);
        errdefer if (owned_hint) |h| allocator.free(h);

        var input: Input = .{
            .allocator = allocator,
            .message = owned_msg,
            .message_owned = true,
            .subtitle = owned_sub,
            .subtitle_owned = owned_sub != null,
            .placeholder = owned_placeholder,
            .placeholder_owned = owned_placeholder != null,
            .hint = owned_hint,
            .hint_owned = owned_hint != null,
            .style = opts.style orelse Style.withColors(0, 4),
            .timeout_ms = opts.timeout_ms,
            .created_at = core.compat.milliTimestamp(),
        };
        if (opts.initial_value) |val| {
            input.insertText(val);
        }
        return input;
    }

    pub fn deinit(self: *Input) void {
        if (self.message_owned) self.allocator.free(self.message);
        if (self.subtitle_owned) {
            if (self.subtitle) |s| self.allocator.free(s);
        }
        if (self.placeholder_owned) {
            if (self.placeholder) |p| self.allocator.free(p);
        }
        if (self.hint_owned) {
            if (self.hint) |h| self.allocator.free(h);
        }
    }

    pub fn text(self: *const Input) []const u8 {
        return self.buf[0..self.len];
    }

    pub fn insertText(self: *Input, slice: []const u8) void {
        for (slice) |ch| {
            if (ch < 0x20 or ch > 0x7e) continue;
            if (self.len >= MAX_LEN) break;
            if (self.cursor < self.len) {
                std.mem.copyBackwards(u8, self.buf[self.cursor + 1 .. self.len + 1], self.buf[self.cursor..self.len]);
            }
            self.buf[self.cursor] = ch;
            self.len += 1;
            self.cursor += 1;
        }
    }

    pub fn handleKey(self: *Input, key: PopupKey) InputResult {
        switch (key) {
            .escape, .ctrl_c => {
                self.cancelled = true;
                self.submitted = false;
                return .dismissed;
            },
            .enter => {
                self.submitted = true;
                self.cancelled = false;
                return .dismissed;
            },
            .backspace => {
                if (self.cursor > 0) {
                    if (self.cursor < self.len) {
                        std.mem.copyForwards(u8, self.buf[self.cursor - 1 .. self.len - 1], self.buf[self.cursor..self.len]);
                    }
                    self.cursor -= 1;
                    self.len -= 1;
                }
                return .consumed;
            },
            .ctrl_u => {
                self.len = 0;
                self.cursor = 0;
                return .consumed;
            },
            .left => {
                if (self.cursor > 0) self.cursor -= 1;
                return .consumed;
            },
            .right => {
                if (self.cursor < self.len) self.cursor += 1;
                return .consumed;
            },
            .home => {
                self.cursor = 0;
                return .consumed;
            },
            .end => {
                self.cursor = self.len;
                return .consumed;
            },
            .char => |ch| {
                if (ch >= 0x20 and ch <= 0x7e) {
                    const one = [1]u8{ch};
                    self.insertText(&one);
                }
                return .consumed;
            },
            else => return .consumed,
        }
    }

    pub fn handleInput(self: *Input, key: u8) InputResult {
        return self.handleKey(PopupKey.fromByte(key));
    }

    pub fn getResult(self: *const Input) ?[]const u8 {
        if (!self.submitted) return null;
        return self.buf[0..self.len];
    }

    pub fn wasCancelled(self: *const Input) bool {
        return self.cancelled;
    }

    pub fn isBlocking(_: *const Input) bool {
        return true;
    }

    pub fn isTimedOut(self: *const Input) bool {
        if (self.timeout_ms) |timeout| {
            return (core.compat.milliTimestamp() - self.created_at) >= timeout;
        }
        return false;
    }

    pub fn forceTimeout(self: *Input) void {
        self.cancelled = true;
        self.submitted = false;
    }
};

test "Input edits text, submits, and cancels" {
    const alloc = std.testing.allocator;

    var inp = try Input.initOwned(alloc, "Serve pane HTML", .{
        .placeholder = "0.0.0.0:43983",
    });
    defer inp.deinit();

    inp.insertText("127.0.0.1:8080");
    try std.testing.expectEqual(InputResult.consumed, inp.handleKey(.backspace));
    try std.testing.expectEqual(InputResult.consumed, inp.handleKey(.{ .char = '1' }));
    try std.testing.expectEqual(InputResult.dismissed, inp.handleKey(.enter));
    try std.testing.expectEqualStrings("127.0.0.1:8081", inp.getResult().?);
    try std.testing.expect(!inp.wasCancelled());

    var cancel = try Input.initOwned(alloc, "Serve pane HTML", .{});
    defer cancel.deinit();
    try std.testing.expectEqual(InputResult.dismissed, cancel.handleKey(.escape));
    try std.testing.expect(cancel.getResult() == null);
    try std.testing.expect(cancel.wasCancelled());
}
