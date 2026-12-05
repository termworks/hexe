const std = @import("std");
const compat = @import("../compat.zig");
const stream_filter = @import("stream_filter.zig");

pub const AsciicastOptions = struct {
    width: u16,
    height: u16,
    title: ?[]const u8 = null,
    command: ?[]const u8 = null,
    idle_time_limit: ?f64 = null,
    env_term: ?[]const u8 = null,
    env_shell: ?[]const u8 = null,
    strip_queries: bool = false,
    coalesce_sync_frames: bool = false,
};

const Utf8Carry = struct {
    buf: [4]u8 = undefined,
    len: u8 = 0,

    fn clear(self: *Utf8Carry) void {
        self.len = 0;
    }

    fn slice(self: *const Utf8Carry) []const u8 {
        return self.buf[0..self.len];
    }
};

const UTF8_REPLACEMENT = "\u{FFFD}";

pub const AsciicastWriter = struct {
    file: std.Io.File,
    timer: compat.Timer,
    last_elapsed_ns: u64 = 0,
    owns_file: bool = true,
    syncable: bool = true,
    last_cols: u16 = 0,
    last_rows: u16 = 0,
    strip_queries: bool = false,
    coalesce_sync_frames: bool = false,
    query_stripper: stream_filter.QueryStripper = .{},
    sync_coalescer: stream_filter.SyncFrameCoalescer = .{},
    output_carry: Utf8Carry = .{},
    input_carry: Utf8Carry = .{},

    pub fn init(path: []const u8, opts: AsciicastOptions) !AsciicastWriter {
        if (std.mem.eql(u8, path, "-")) return initFile(std.Io.File.stdout(), false, opts);

        if (std.fs.path.dirname(path)) |dir| {
            if (dir.len > 0) {
                try compat.makePath(dir);
            }
        }

        const file = try compat.createFile(path, .{ .truncate = true, .permissions = .fromMode(0o600) });
        errdefer file.close(compat.io());
        return initFile(file, true, opts);
    }

    pub fn initFile(file: std.Io.File, owns: bool, opts: AsciicastOptions) !AsciicastWriter {
        const syncable = blk: {
            const st = compat.fstat(file.handle) catch break :blk false;
            break :blk std.posix.S.ISREG(st.mode);
        };
        const width: u16 = if (opts.width > 0) opts.width else 80;
        const height: u16 = if (opts.height > 0) opts.height else 24;
        var writer = AsciicastWriter{
            .file = file,
            .timer = compat.Timer.start() catch .{ .start_ts = std.Io.Clock.real.now(compat.io()) },
            .owns_file = owns,
            .syncable = syncable,
            .last_cols = width,
            .last_rows = height,
            .strip_queries = opts.strip_queries,
            .coalesce_sync_frames = opts.coalesce_sync_frames,
        };
        var normalized = opts;
        normalized.width = width;
        normalized.height = height;
        try writer.writeHeader(normalized);
        return writer;
    }

    pub fn deinit(self: *AsciicastWriter) void {
        self.flushPendingOutput() catch {};
        self.sync_coalescer.deinit(std.heap.page_allocator);
        if (self.owns_file) self.file.close(compat.io());
        self.* = undefined;
    }

    pub fn writeMarker(self: *AsciicastWriter, label: []const u8) !void {
        try self.flushPendingOutput();
        try self.writeEvent('m', label, null);
    }

    pub fn writeResize(self: *AsciicastWriter, cols: u16, rows: u16) !void {
        if (cols == 0 or rows == 0) return;
        if (cols == self.last_cols and rows == self.last_rows) return;
        try self.flushPendingOutput();
        self.last_cols = cols;
        self.last_rows = rows;
        var dim_buf: [32]u8 = undefined;
        const dim = try std.fmt.bufPrint(&dim_buf, "{d}x{d}", .{ cols, rows });
        try self.writeEvent('r', dim, null);
    }

    pub fn writeOutput(self: *AsciicastWriter, bytes: []const u8) !void {
        if (bytes.len == 0) return;
        const allocator = std.heap.page_allocator;
        if (self.strip_queries) {
            var filtered: std.ArrayList(u8) = .empty;
            defer filtered.deinit(allocator);
            try self.query_stripper.feed(allocator, bytes, &filtered);
            if (filtered.items.len == 0) return;
            try self.writeFilteredOutput(allocator, filtered.items);
        } else {
            try self.writeFilteredOutput(allocator, bytes);
        }
    }

    pub fn writeInput(self: *AsciicastWriter, bytes: []const u8) !void {
        if (bytes.len == 0) return;
        try self.writeEvent('i', bytes, &self.input_carry);
    }

    pub fn flush(self: *AsciicastWriter) !void {
        try self.flushPendingOutput();
        if (!self.syncable) return;
        try self.file.sync(compat.io());
    }

    fn writeFilteredOutput(self: *AsciicastWriter, allocator: std.mem.Allocator, bytes: []const u8) !void {
        if (self.coalesce_sync_frames) {
            try self.sync_coalescer.feed(allocator, bytes, self, emitOutputChunk);
        } else {
            try self.writeEvent('o', bytes, &self.output_carry);
        }
    }

    fn emitOutputChunk(self: *AsciicastWriter, chunk: []const u8) anyerror!void {
        if (chunk.len == 0) return;
        try self.writeEvent('o', chunk, &self.output_carry);
    }

    fn flushPendingOutput(self: *AsciicastWriter) !void {
        const allocator = std.heap.page_allocator;
        if (self.strip_queries) {
            var tail: std.ArrayList(u8) = .empty;
            defer tail.deinit(allocator);
            try self.query_stripper.flush(allocator, &tail);
            if (tail.items.len > 0) {
                try self.writeFilteredOutput(allocator, tail.items);
            }
        }
        if (self.coalesce_sync_frames) {
            try self.sync_coalescer.flush(self, emitOutputChunk);
        }
        try self.flushPendingUtf8();
    }

    fn flushPendingUtf8(self: *AsciicastWriter) !void {
        if (self.output_carry.len > 0) {
            self.output_carry.clear();
            try self.writeRawEvent('o', UTF8_REPLACEMENT);
        }
        if (self.input_carry.len > 0) {
            self.input_carry.clear();
            try self.writeRawEvent('i', UTF8_REPLACEMENT);
        }
    }

    fn nextElapsedSeconds(self: *AsciicastWriter) f64 {
        const raw_ns = self.timer.read();
        const clamped_ns = @max(raw_ns, self.last_elapsed_ns);
        self.last_elapsed_ns = clamped_ns;
        return @as(f64, @floatFromInt(clamped_ns)) / 1_000_000_000.0;
    }

    fn writeHeader(self: *AsciicastWriter, opts: AsciicastOptions) !void {
        const allocator = std.heap.page_allocator;
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(allocator);

        var num_buf: [64]u8 = undefined;
        try line.appendSlice(allocator, "{\"version\":2,\"width\":");
        try line.appendSlice(allocator, try std.fmt.bufPrint(&num_buf, "{d}", .{opts.width}));
        try line.appendSlice(allocator, ",\"height\":");
        try line.appendSlice(allocator, try std.fmt.bufPrint(&num_buf, "{d}", .{opts.height}));
        try line.appendSlice(allocator, ",\"timestamp\":");
        try line.appendSlice(allocator, try std.fmt.bufPrint(&num_buf, "{d}", .{compat.timestamp()}));

        if (opts.idle_time_limit) |limit| {
            if (std.math.isFinite(limit) and limit > 0) {
                try line.appendSlice(allocator, ",\"idle_time_limit\":");
                try line.appendSlice(allocator, try std.fmt.bufPrint(&num_buf, "{d:.3}", .{limit}));
            }
        }

        if (opts.title) |title| {
            try line.appendSlice(allocator, ",\"title\":");
            try appendJsonString(allocator, &line, title);
        }

        if (opts.command) |command| {
            try line.appendSlice(allocator, ",\"command\":");
            try appendJsonString(allocator, &line, command);
        }

        if (opts.env_term != null or opts.env_shell != null) {
            try line.appendSlice(allocator, ",\"env\":{");
            var first = true;
            if (opts.env_term) |term| {
                try line.appendSlice(allocator, "\"TERM\":");
                try appendJsonString(allocator, &line, term);
                first = false;
            }
            if (opts.env_shell) |shell| {
                if (!first) try line.append(allocator, ',');
                try line.appendSlice(allocator, "\"SHELL\":");
                try appendJsonString(allocator, &line, shell);
            }
            try line.append(allocator, '}');
        }

        try line.appendSlice(allocator, "}\n");
        try compat.fileWriteAll(self.file, line.items);
    }

    fn writeEvent(self: *AsciicastWriter, kind: u8, bytes: []const u8, carry: ?*Utf8Carry) !void {
        const allocator = std.heap.page_allocator;
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(allocator);

        var num_buf: [64]u8 = undefined;
        const elapsed_s = self.nextElapsedSeconds();

        try line.ensureTotalCapacity(allocator, bytes.len + 40);
        try line.append(allocator, '[');
        try line.appendSlice(allocator, try std.fmt.bufPrint(&num_buf, "{d:.6}", .{elapsed_s}));
        try line.appendSlice(allocator, ",\"");
        try line.append(allocator, kind);
        try line.appendSlice(allocator, "\",\"");

        const content_start = line.items.len;
        if (carry) |c| {
            try appendStreamingUtf8JsonBody(allocator, &line, bytes, c);
            if (line.items.len == content_start) return;
        } else {
            try appendUtf8JsonBody(allocator, &line, bytes);
        }

        try line.appendSlice(allocator, "\"]\n");
        try compat.fileWriteAll(self.file, line.items);
    }

    fn writeRawEvent(self: *AsciicastWriter, kind: u8, bytes: []const u8) !void {
        try self.writeEvent(kind, bytes, null);
    }
};

pub fn appendJsonString(allocator: std.mem.Allocator, out: *std.ArrayList(u8), input: []const u8) !void {
    try out.append(allocator, '"');
    try appendUtf8JsonBody(allocator, out, input);
    try out.append(allocator, '"');
}

fn appendEscapedAscii(allocator: std.mem.Allocator, out: *std.ArrayList(u8), ch: u8) !void {
    switch (ch) {
        '"' => try out.appendSlice(allocator, "\\\""),
        '\\' => try out.appendSlice(allocator, "\\\\"),
        '\n' => try out.appendSlice(allocator, "\\n"),
        '\r' => try out.appendSlice(allocator, "\\r"),
        '\t' => try out.appendSlice(allocator, "\\t"),
        0x08 => try out.appendSlice(allocator, "\\b"),
        0x0c => try out.appendSlice(allocator, "\\f"),
        else => {
            if (ch < 0x20) {
                var esc_buf: [6]u8 = undefined;
                const esc = try std.fmt.bufPrint(&esc_buf, "\\u00{x:0>2}", .{ch});
                try out.appendSlice(allocator, esc);
            } else {
                try out.append(allocator, ch);
            }
        },
    }
}

fn isSafeAscii(ch: u8) bool {
    return ch >= 0x20 and ch < 0x80 and ch != '"' and ch != '\\';
}

fn isContinuationByte(ch: u8) bool {
    return (ch & 0xC0) == 0x80;
}

/// Validates and JSON-escapes UTF-8, carrying trailing incomplete sequences across calls.
fn appendStreamingUtf8JsonBody(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    input: []const u8,
    carry: *Utf8Carry,
) !void {
    var i: usize = 0;

    if (carry.len > 0) {
        const expected = std.unicode.utf8ByteSequenceLength(carry.buf[0]) catch {
            carry.clear();
            try out.appendSlice(allocator, UTF8_REPLACEMENT);
            return appendStreamingUtf8JsonBody(allocator, out, input, carry);
        };
        while (carry.len < expected and i < input.len) {
            if (!isContinuationByte(input[i])) {
                carry.clear();
                try out.appendSlice(allocator, UTF8_REPLACEMENT);
                break;
            }
            carry.buf[carry.len] = input[i];
            carry.len += 1;
            i += 1;
        }
        if (carry.len == expected) {
            if (std.unicode.utf8Decode(carry.slice())) |_| {
                try out.appendSlice(allocator, carry.slice());
            } else |_| {
                try out.appendSlice(allocator, UTF8_REPLACEMENT);
            }
            carry.clear();
        } else if (carry.len > 0) {
            return;
        }
    }

    while (i < input.len) {
        const ch = input[i];
        if (isSafeAscii(ch)) {
            const start = i;
            i += 1;
            while (i < input.len and isSafeAscii(input[i])) : (i += 1) {}
            try out.appendSlice(allocator, input[start..i]);
            continue;
        }
        if (ch < 0x80) {
            try appendEscapedAscii(allocator, out, ch);
            i += 1;
            continue;
        }

        const seq_len = std.unicode.utf8ByteSequenceLength(ch) catch {
            try out.appendSlice(allocator, UTF8_REPLACEMENT);
            i += 1;
            continue;
        };

        if (i + seq_len > input.len) {
            const rem = input[i..];
            var all_cont = true;
            for (rem[1..]) |b| {
                if (!isContinuationByte(b)) {
                    all_cont = false;
                    break;
                }
            }
            if (all_cont) {
                @memcpy(carry.buf[0..rem.len], rem);
                carry.len = @intCast(rem.len);
                break;
            }
            try out.appendSlice(allocator, UTF8_REPLACEMENT);
            i += 1;
            continue;
        }

        if (std.unicode.utf8Decode(input[i .. i + seq_len])) |_| {
            try out.appendSlice(allocator, input[i .. i + seq_len]);
            i += seq_len;
        } else |_| {
            try out.appendSlice(allocator, UTF8_REPLACEMENT);
            i += 1;
        }
    }
}

fn appendUtf8JsonBody(allocator: std.mem.Allocator, out: *std.ArrayList(u8), input: []const u8) !void {
    var carry: Utf8Carry = .{};
    try appendStreamingUtf8JsonBody(allocator, out, input, &carry);
    if (carry.len > 0) {
        try out.appendSlice(allocator, UTF8_REPLACEMENT);
    }
}

fn tempCastPath(allocator: std.mem.Allocator, suffix: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "/tmp/hexe-asciicast-test-{d}-{s}.cast", .{ compat.nanoTimestamp(), suffix });
}

test "asciicast writes header and both event kinds" {
    const allocator = std.testing.allocator;
    const path = try tempCastPath(allocator, "events");
    defer allocator.free(path);
    defer compat.deleteFile(path) catch {};

    var writer = try AsciicastWriter.init(path, .{
        .width = 120,
        .height = 33,
        .title = "record test",
        .command = "echo hi",
        .idle_time_limit = 2.5,
        .env_term = "xterm-256color",
        .env_shell = "/bin/sh",
    });
    defer writer.deinit();

    try writer.writeOutput("hello\n");
    try writer.writeInput("ls\t-a\r\n");
    try writer.writeResize(140, 40);
    try writer.writeResize(140, 40); // duplicate ignored
    try writer.writeMarker("mark1");
    try writer.flush();

    const content = try compat.readFileAlloc(allocator, path, 64 * 1024);
    defer allocator.free(content);

    var lines = std.mem.tokenizeScalar(u8, content, '\n');
    const header_line = lines.next().?;
    var header = try std.json.parseFromSlice(std.json.Value, allocator, header_line, .{});
    defer header.deinit();
    try std.testing.expectEqual(@as(i64, 2), header.value.object.get("version").?.integer);
    try std.testing.expectEqual(@as(i64, 120), header.value.object.get("width").?.integer);
    try std.testing.expectEqual(@as(i64, 33), header.value.object.get("height").?.integer);
    try std.testing.expectEqualStrings("record test", header.value.object.get("title").?.string);
    try std.testing.expectEqualStrings("echo hi", header.value.object.get("command").?.string);
    try std.testing.expect(header.value.object.get("idle_time_limit") != null);
    const env_obj = header.value.object.get("env").?.object;
    try std.testing.expectEqualStrings("xterm-256color", env_obj.get("TERM").?.string);
    try std.testing.expectEqualStrings("/bin/sh", env_obj.get("SHELL").?.string);

    var count: usize = 0;
    var prev_t: f64 = -1.0;
    while (lines.next()) |ev_line| {
        var ev = try std.json.parseFromSlice(std.json.Value, allocator, ev_line, .{});
        defer ev.deinit();
        const t = ev.value.array.items[0].float;
        try std.testing.expect(t >= 0.0);
        try std.testing.expect(t >= prev_t);
        prev_t = t;
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 4), count);
    try std.testing.expect(std.mem.indexOf(u8, content, ",\"o\",\"hello\\n\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, ",\"i\",\"ls\\t-a\\r\\n\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, ",\"r\",\"140x40\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, ",\"m\",\"mark1\"") != null);
}

test "asciicast escapes quotes backslashes and control chars" {
    const allocator = std.testing.allocator;
    const path = try tempCastPath(allocator, "escape");
    defer allocator.free(path);
    defer compat.deleteFile(path) catch {};

    var writer = try AsciicastWriter.init(path, .{ .width = 80, .height = 24 });
    defer writer.deinit();

    const payload = "\"\\\x01\n";
    try writer.writeOutput(payload);
    try writer.flush();

    const content = try compat.readFileAlloc(allocator, path, 64 * 1024);
    defer allocator.free(content);

    try std.testing.expect(std.mem.indexOf(u8, content, "\\\"\\\\\\u0001\\n") != null);
}

test "asciicast reassembles split utf8 and replaces invalid bytes" {
    const allocator = std.testing.allocator;
    const path = try tempCastPath(allocator, "utf8");
    defer allocator.free(path);
    defer compat.deleteFile(path) catch {};

    var writer = try AsciicastWriter.init(path, .{ .width = 0, .height = 0 });
    defer writer.deinit();

    // U+2500 '─' is 0xE2 0x94 0x80, split across three writes.
    try writer.writeOutput("a\xe2");
    try writer.writeOutput("\x94");
    try writer.writeOutput("\x80b");
    // Invalid byte sequence followed by valid ASCII.
    try writer.writeOutput("\xff\xfeok");
    // Trailing incomplete sequence flushed on flush().
    try writer.writeOutput("\xe2\x94");
    try writer.flush();

    const content = try compat.readFileAlloc(allocator, path, 64 * 1024);
    defer allocator.free(content);

    var lines = std.mem.tokenizeScalar(u8, content, '\n');
    const hdr_line = lines.next().?;
    var hdr = try std.json.parseFromSlice(std.json.Value, allocator, hdr_line, .{});
    defer hdr.deinit();
    try std.testing.expectEqual(@as(i64, 80), hdr.value.object.get("width").?.integer);
    try std.testing.expectEqual(@as(i64, 24), hdr.value.object.get("height").?.integer);

    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(allocator);
    while (lines.next()) |ev_line| {
        var ev = try std.json.parseFromSlice(std.json.Value, allocator, ev_line, .{});
        defer ev.deinit();
        try joined.appendSlice(allocator, ev.value.array.items[2].string);
    }
    try std.testing.expectEqualStrings("a─b\u{FFFD}\u{FFFD}ok\u{FFFD}", joined.items);
}

test "asciicast skips empty input and output events" {
    const allocator = std.testing.allocator;
    const path = try tempCastPath(allocator, "empty");
    defer allocator.free(path);
    defer compat.deleteFile(path) catch {};

    var writer = try AsciicastWriter.init(path, .{ .width = 80, .height = 24 });
    defer writer.deinit();

    try writer.writeOutput("");
    try writer.writeInput("");
    try writer.flush();

    const content = try compat.readFileAlloc(allocator, path, 64 * 1024);
    defer allocator.free(content);

    var lines = std.mem.tokenizeScalar(u8, content, '\n');
    var count: usize = 0;
    while (lines.next()) |_| count += 1;
    try std.testing.expectEqual(@as(usize, 1), count);
}
