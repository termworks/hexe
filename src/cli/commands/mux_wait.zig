//! `hexe terminal wait` — block until a pane exits, goes idle, matches a
//! pattern, or reaches a lifecycle status (`done`, `blocked`, `attention`, ...).
//!
//! Uses event-driven I/O (`poll(2)` on the pod's observer stream for `exit`,
//! `idle`, and `pattern`, or `poll(2)` on the session control socket's event
//! subscription for status conditions) rather than busy-spinning.
//!
//! Exit codes:
//!   0   — condition met
//!   1   — invalid arguments
//!   2   — target pane / session unreachable or disappeared unexpectedly
//!   124 — timed out (`--timeout` exceeded)

const std = @import("std");
const posix = std.posix;
const core = @import("core");
const com = @import("com.zig");
const api_cmd = @import("api.zig");
const shared = @import("shared.zig");
const cli_ui = core.cli_ui;

pub const WaitCondition = union(enum) {
    exit,
    idle,
    prompt,
    command_end,
    done,
    blocked,
    attention,
    status: core.pane_status.Status,
    pattern: []const u8,
};

pub const WaitArgs = struct {
    target: shared.PaneTarget = .{},
    until: []const u8 = "",
    pattern: []const u8 = "",
    lines: u32 = 40,
    idle_ms: u64 = 1500,
    timeout_ms: u64 = 0,
    interval_ms: u64 = 100,
    after_seq: ?u32 = null,
    mirror_exit: bool = false,
    print_output: bool = false,
    json: bool = false,
};

pub const WaitResult = struct {
    matched: bool = true,
    reason: []const u8,
    status: ?[]const u8 = null,
    note: ?[]const u8 = null,
    exit_code: ?i32 = null,
    seq: ?u32 = null,
    elapsed_ms: i64 = 0,
    exited: bool = false,
};

pub fn parseCondition(until: []const u8, pattern: []const u8) !WaitCondition {
    if (until.len > 0 and pattern.len > 0) {
        return error.ConflictingConditions;
    }
    if (pattern.len > 0) {
        return .{ .pattern = pattern };
    }
    if (until.len == 0 or std.ascii.eqlIgnoreCase(until, "exit")) {
        return .exit;
    }
    if (std.ascii.eqlIgnoreCase(until, "idle")) return .idle;
    if (std.ascii.eqlIgnoreCase(until, "prompt")) return .prompt;
    if (std.ascii.eqlIgnoreCase(until, "command-end") or std.ascii.eqlIgnoreCase(until, "command_end")) return .command_end;
    if (std.ascii.eqlIgnoreCase(until, "done")) return .done;
    if (std.ascii.eqlIgnoreCase(until, "blocked")) return .blocked;
    if (std.ascii.eqlIgnoreCase(until, "attention")) return .attention;
    if (std.mem.startsWith(u8, until, "status:")) {
        const raw = until["status:".len..];
        const st = core.pane_status.Status.fromString(raw) orelse return error.InvalidCondition;
        return .{ .status = st };
    }
    if (std.mem.startsWith(u8, until, "pattern:")) {
        const pat = until["pattern:".len..];
        if (pat.len == 0) return error.InvalidCondition;
        return .{ .pattern = pat };
    }
    return error.InvalidCondition;
}

fn remainingTimeoutMs(deadline_ms: ?i64, now_ms: i64) ?i32 {
    const dl = deadline_ms orelse return null;
    const rem = dl - now_ms;
    if (rem <= 0) return 0;
    return @intCast(@min(rem, std.math.maxInt(i32)));
}

fn minPositiveTimeout(a: ?i32, b: ?i32) i32 {
    if (a) |va| {
        if (b) |vb| return @min(va, vb);
        return va;
    }
    return b orelse -1;
}

/// Non-blocking framed reader for `pod_protocol` frames (5-byte header + payload).
pub const PodFrameReader = struct {
    hdr: [5]u8 = undefined,
    hdr_got: usize = 0,
    payload_rem: usize = 0,
    frame_type: u8 = 0,
    event_buf: [512]u8 = undefined,
    event_len: usize = 0,

    pub const DrainResult = struct {
        eof: bool = false,
        saw_output: bool = false,
        saw_backlog_end: bool = false,
        saw_prompt_start: bool = false,
        prompt_seq: u32 = 0,
        saw_command_end: bool = false,
        command_end_seq: u32 = 0,
        command_exit_code: ?i32 = null,
        saw_status: bool = false,
        status_val: core.pane_status.Status = .idle,
        status_note_buf: [160]u8 = undefined,
        status_note_len: usize = 0,

        pub fn statusNote(self: *const DrainResult) ?[]const u8 {
            if (self.status_note_len == 0) return null;
            return self.status_note_buf[0..self.status_note_len];
        }
    };

    fn parseEventPayload(allocator: std.mem.Allocator, payload: []const u8, res: *DrainResult) void {
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, payload, .{}) catch return;
        defer parsed.deinit();
        const obj = switch (parsed.value) {
            .object => |o| o,
            else => return,
        };
        const kind = switch (obj.get("kind") orelse return) {
            .string => |s| s,
            else => return,
        };
        if (std.mem.eql(u8, kind, "prompt_start")) {
            res.saw_prompt_start = true;
            if (obj.get("seq")) |sv| {
                if (sv == .integer and sv.integer >= 0) res.prompt_seq = @intCast(sv.integer);
            }
        } else if (std.mem.eql(u8, kind, "command_end")) {
            res.saw_command_end = true;
            if (obj.get("seq")) |sv| {
                if (sv == .integer and sv.integer >= 0) res.command_end_seq = @intCast(sv.integer);
            }
            if (obj.get("exit_code")) |ev| {
                if (ev == .integer) res.command_exit_code = @intCast(ev.integer);
            }
        } else if (std.mem.eql(u8, kind, "status_changed")) {
            if (obj.get("status")) |sv| {
                if (sv == .string) {
                    if (core.pane_status.Status.fromString(sv.string)) |st| {
                        res.saw_status = true;
                        res.status_val = st;
                        if (obj.get("note")) |nv| {
                            if (nv == .string) {
                                const n = @min(nv.string.len, res.status_note_buf.len);
                                @memcpy(res.status_note_buf[0..n], nv.string[0..n]);
                                res.status_note_len = n;
                            }
                        }
                    }
                }
            }
        }
    }

    pub fn drainNonBlocking(self: *PodFrameReader, allocator: std.mem.Allocator, fd: posix.fd_t) !DrainResult {
        var res = DrainResult{};
        var discard_buf: [8192]u8 = undefined;
        const event_ft = @intFromEnum(core.pod_protocol.FrameType.event);

        while (true) {
            if (self.payload_rem > 0) {
                const want = @min(self.payload_rem, discard_buf.len);
                const n = posix.read(fd, discard_buf[0..want]) catch |err| switch (err) {
                    error.WouldBlock => return res,
                    else => return err,
                };
                if (n == 0) {
                    res.eof = true;
                    return res;
                }
                if (self.frame_type == event_ft and self.event_len < self.event_buf.len) {
                    const take = @min(n, self.event_buf.len - self.event_len);
                    @memcpy(self.event_buf[self.event_len .. self.event_len + take], discard_buf[0..take]);
                    self.event_len += take;
                }
                self.payload_rem -= n;
                if (self.payload_rem == 0 and self.frame_type == event_ft) {
                    parseEventPayload(allocator, self.event_buf[0..self.event_len], &res);
                    self.event_len = 0;
                }
                continue;
            }

            const n = posix.read(fd, self.hdr[self.hdr_got..]) catch |err| switch (err) {
                error.WouldBlock => return res,
                else => return err,
            };
            if (n == 0) {
                res.eof = true;
                return res;
            }
            self.hdr_got += n;
            if (self.hdr_got < 5) continue;

            self.frame_type = self.hdr[0];
            self.payload_rem = std.mem.readInt(u32, self.hdr[1..5], .big);
            self.hdr_got = 0;
            self.event_len = 0;

            if (self.frame_type == @intFromEnum(core.pod_protocol.FrameType.output)) {
                res.saw_output = true;
            } else if (self.frame_type == @intFromEnum(core.pod_protocol.FrameType.backlog_end)) {
                res.saw_backlog_end = true;
            }
        }
    }
};

pub fn connectPodObserverSocket(socket_path: []const u8) !core.ipc.Client {
    var client = core.ipc.Client.connect(socket_path) catch |err| {
        if (err == error.ConnectionRefused or err == error.FileNotFound) return error.PodNotRunning;
        return err;
    };
    errdefer client.close();

    try core.wire.sendHandshake(client.fd, core.wire.POD_HANDSHAKE_AUX_OBSERVER);
    try core.ipc.setNonBlocking(client.fd);
    return client;
}

fn readWithBackend(allocator: std.mem.Allocator, backend: com.ReadBackend, req: core.wire.PodReadRequestV2) !shared.PodReadV2 {
    return switch (backend) {
        .direct_socket => |sock| shared.readPodV2Socket(allocator, sock, req),
        .ses_pane => |uuid| com.sesReadPaneV2(allocator, uuid, req),
    };
}

pub fn openObserverForBackend(allocator: std.mem.Allocator, backend: com.ReadBackend) !posix.fd_t {
    return switch (backend) {
        .direct_socket => |sock| (try connectPodObserverSocket(sock)).fd,
        .ses_pane => |uuid| com.sesOpenObserver(allocator, uuid),
    };
}

pub fn waitForPodCondition(
    allocator: std.mem.Allocator,
    backend: com.ReadBackend,
    cond: WaitCondition,
    args: WaitArgs,
    start_ms: i64,
    deadline_ms: ?i64,
) !?WaitResult {
    // Pattern check up front so an already-present line returns immediately.
    if (cond == .pattern) {
        if (readWithBackend(allocator, backend, .{
            .mode = @intFromEnum(core.wire.PodReadModeV2.lines),
            .count = args.lines,
        })) |got_val| {
            var got = got_val;
            defer got.deinit(allocator);
            if (std.mem.indexOf(u8, got.text, cond.pattern) != null) {
                return .{
                    .reason = "pattern",
                    .elapsed_ms = core.compat.milliTimestamp() - start_ms,
                };
            }
        } else |err| switch (err) {
            error.PodNotRunning => return error.PodNotRunning,
            else => {},
        }
    }

    // Immediate seq/status check if caller asked for `--after-seq` or pod status.
    if (cond == .prompt or cond == .command_end or cond == .done or cond == .blocked or cond == .status) {
        if (readWithBackend(allocator, backend, .{
            .mode = @intFromEnum(core.wire.PodReadModeV2.meta),
        })) |meta_val| {
            var meta = meta_val;
            defer meta.deinit(allocator);
            if (cond == .prompt) {
                if (args.after_seq) |want_after| {
                    if (meta.reply.prompt_seq > want_after) {
                        return .{
                            .reason = "prompt",
                            .seq = meta.reply.prompt_seq,
                            .elapsed_ms = core.compat.milliTimestamp() - start_ms,
                        };
                    }
                }
            } else if (cond == .command_end) {
                if (args.after_seq) |want_after| {
                    if (meta.reply.command_end_seq > want_after) {
                        return .{
                            .reason = "command_end",
                            .seq = meta.reply.command_end_seq,
                            .exit_code = if (meta.reply.hasFlag(core.wire.PodReadFlag.has_exit_code)) meta.reply.last_exit_code else null,
                            .elapsed_ms = core.compat.milliTimestamp() - start_ms,
                        };
                    }
                }
            } else if (cond == .done or cond == .blocked or cond == .status) {
                const st: core.pane_status.Status = std.enums.fromInt(core.pane_status.Status, meta.reply.status) orelse .idle;
                if (statusMatchesCondition(cond, st.toString(), false)) {
                    return .{
                        .reason = @tagName(cond),
                        .status = st.toString(),
                        .elapsed_ms = core.compat.milliTimestamp() - start_ms,
                    };
                }
            }
        } else |err| switch (err) {
            error.PodNotRunning => return error.PodNotRunning,
            else => {},
        }
    }

    const obs_fd = openObserverForBackend(allocator, backend) catch |err| {
        if (err == error.PodNotRunning and cond == .exit) {
            return .{
                .reason = "exit",
                .elapsed_ms = core.compat.milliTimestamp() - start_ms,
                .exited = true,
            };
        }
        return err;
    };
    defer core.compat.closeFd(obs_fd);

    return waitOnOpenPodObserver(allocator, backend, obs_fd, cond, args, start_ms, deadline_ms);
}

pub fn waitOnOpenPodObserver(
    allocator: std.mem.Allocator,
    backend: com.ReadBackend,
    observer_fd: posix.fd_t,
    cond: WaitCondition,
    args: WaitArgs,
    start_ms: i64,
    deadline_ms: ?i64,
) !?WaitResult {
    var reader = PodFrameReader{};
    var backlog_done = false;
    var last_activity_ms: i64 = core.compat.milliTimestamp();
    var last_pattern_check_ms: i64 = start_ms;
    var dirty_for_pattern = false;

    while (true) {
        const now_ms = core.compat.milliTimestamp();
        if (deadline_ms) |dl| {
            if (now_ms >= dl) return null;
        }

        if (cond == .idle and backlog_done) {
            if (now_ms - last_activity_ms >= @as(i64, @intCast(args.idle_ms))) {
                return .{
                    .reason = "idle",
                    .elapsed_ms = now_ms - start_ms,
                };
            }
        }

        if (cond == .pattern and dirty_for_pattern and
            (now_ms - last_pattern_check_ms >= @as(i64, @intCast(args.interval_ms))))
        {
            dirty_for_pattern = false;
            last_pattern_check_ms = now_ms;
            if (readWithBackend(allocator, backend, .{
                .mode = @intFromEnum(core.wire.PodReadModeV2.lines),
                .count = args.lines,
            })) |got_val| {
                var got = got_val;
                defer got.deinit(allocator);
                if (std.mem.indexOf(u8, got.text, cond.pattern) != null) {
                    return .{
                        .reason = "pattern",
                        .elapsed_ms = core.compat.milliTimestamp() - start_ms,
                    };
                }
            } else |_| {}
        }

        const dl_rem = remainingTimeoutMs(deadline_ms, now_ms);
        var wake_ms: ?i32 = null;
        if (cond == .idle and backlog_done) {
            const idle_rem = @as(i64, @intCast(args.idle_ms)) - (now_ms - last_activity_ms);
            wake_ms = @intCast(@max(idle_rem, 1));
        } else if (cond == .pattern and dirty_for_pattern) {
            const int_rem = @as(i64, @intCast(args.interval_ms)) - (now_ms - last_pattern_check_ms);
            wake_ms = @intCast(@max(int_rem, 1));
        } else if (cond == .idle and !backlog_done) {
            wake_ms = 250;
        }

        var pfds = [_]posix.pollfd{.{
            .fd = observer_fd,
            .events = posix.POLL.IN,
            .revents = 0,
        }};
        const poll_ms = minPositiveTimeout(dl_rem, wake_ms);
        const rc = try posix.poll(&pfds, poll_ms);

        if (rc == 0) {
            if (cond == .idle and !backlog_done and (core.compat.milliTimestamp() - last_activity_ms) >= 250) {
                backlog_done = true;
            }
            continue;
        }

        if ((pfds[0].revents & (posix.POLL.IN | posix.POLL.HUP | posix.POLL.ERR)) != 0) {
            const step = reader.drainNonBlocking(allocator, observer_fd) catch {
                if (cond == .exit) {
                    return .{
                        .reason = "exit",
                        .elapsed_ms = core.compat.milliTimestamp() - start_ms,
                        .exited = true,
                    };
                }
                return error.PodNotRunning;
            };
            if (step.saw_backlog_end) {
                backlog_done = true;
                last_activity_ms = core.compat.milliTimestamp();
            }
            if (step.saw_output) {
                if (backlog_done) {
                    last_activity_ms = core.compat.milliTimestamp();
                }
                dirty_for_pattern = true;
            }
            if (cond == .prompt and step.saw_prompt_start) {
                if (args.after_seq == null or step.prompt_seq > args.after_seq.?) {
                    return .{
                        .reason = "prompt",
                        .seq = step.prompt_seq,
                        .elapsed_ms = core.compat.milliTimestamp() - start_ms,
                    };
                }
            }
            if (cond == .command_end and step.saw_command_end) {
                if (args.after_seq == null or step.command_end_seq > args.after_seq.?) {
                    return .{
                        .reason = "command_end",
                        .seq = step.command_end_seq,
                        .exit_code = step.command_exit_code,
                        .elapsed_ms = core.compat.milliTimestamp() - start_ms,
                    };
                }
            }
            if ((cond == .done or cond == .blocked or cond == .status) and step.saw_status) {
                if (statusMatchesCondition(cond, step.status_val.toString(), false)) {
                    return .{
                        .reason = @tagName(cond),
                        .status = step.status_val.toString(),
                        .elapsed_ms = core.compat.milliTimestamp() - start_ms,
                    };
                }
            }
            if (step.eof) {
                if (cond == .exit) {
                    return .{
                        .reason = "exit",
                        .elapsed_ms = core.compat.milliTimestamp() - start_ms,
                        .exited = true,
                    };
                }
                if (cond == .pattern) {
                    if (readWithBackend(allocator, backend, .{
                        .mode = @intFromEnum(core.wire.PodReadModeV2.lines),
                        .count = args.lines,
                    })) |got_val| {
                        var got = got_val;
                        defer got.deinit(allocator);
                        if (std.mem.indexOf(u8, got.text, cond.pattern) != null) {
                            return .{
                                .reason = "pattern",
                                .elapsed_ms = core.compat.milliTimestamp() - start_ms,
                                .exited = true,
                            };
                        }
                    } else |_| {}
                }
                return error.PodNotRunning;
            }
        }
    }
}

fn statusMatchesCondition(cond: WaitCondition, st_str: []const u8, attention: bool) bool {
    const st = core.pane_status.Status.fromString(st_str) orelse return false;
    return switch (cond) {
        .done => st == .done,
        .blocked => st == .blocked,
        .attention => attention or st.needsAttention(),
        .status => |want| st == want,
        else => false,
    };
}

fn readFramedJsonWithPoll(
    allocator: std.mem.Allocator,
    fd: posix.fd_t,
    deadline_ms: ?i64,
) !?[]u8 {
    var hdr: [4]u8 = undefined;
    var got: usize = 0;
    while (got < 4) {
        const now_ms = core.compat.milliTimestamp();
        const rem = remainingTimeoutMs(deadline_ms, now_ms);
        if (rem != null and rem.? == 0) return null;

        var pfds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
        const rc = try posix.poll(&pfds, rem orelse -1);
        if (rc == 0) return null;
        const n = posix.read(fd, hdr[got..]) catch |err| switch (err) {
            error.WouldBlock => continue,
            else => return err,
        };
        if (n == 0) return error.UnexpectedEof;
        got += n;
    }

    const len = std.mem.readInt(u32, &hdr, .big);
    if (len > 4 * 1024 * 1024) return error.StreamTooLong;

    const buf = try allocator.alloc(u8, len);
    errdefer allocator.free(buf);
    got = 0;
    while (got < len) {
        const now_ms = core.compat.milliTimestamp();
        const rem = remainingTimeoutMs(deadline_ms, now_ms);
        if (rem != null and rem.? == 0) {
            allocator.free(buf);
            return null;
        }
        var pfds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
        const rc = try posix.poll(&pfds, rem orelse -1);
        if (rc == 0) {
            allocator.free(buf);
            return null;
        }
        const n = posix.read(fd, buf[got..]) catch |err| switch (err) {
            error.WouldBlock => continue,
            else => return err,
        };
        if (n == 0) return error.UnexpectedEof;
        got += n;
    }
    return buf;
}

fn waitForStatusCondition(
    allocator: std.mem.Allocator,
    uuid: [32]u8,
    session_opt: ?[]const u8,
    cond: WaitCondition,
    start_ms: i64,
    deadline_ms: ?i64,
) !?struct { result: WaitResult, owned_status: ?[]u8 = null, owned_note: ?[]u8 = null } {
    const endpoint = try api_cmd.resolveEndpointForPane(allocator, session_opt, &uuid);
    defer endpoint.deinit(allocator);

    // 1. Subscribe FIRST so no status transition can slip between the initial
    //    snapshot query and subscription activation (eliminates TOCTOU race).
    const io = core.compat.io();
    const stream = try core.compat.connectUnixSocket(endpoint.path);
    defer stream.close(io);
    const sub_body = "{\"subscribe\":[\"pane_status_changed\",\"pane_exited\"]}";
    var hdr: [4]u8 = undefined;
    std.mem.writeInt(u32, &hdr, @intCast(sub_body.len), .big);
    try core.compat.fileWriteAll(stream, &hdr);
    try core.compat.fileWriteAll(stream, sub_body);

    // Read subscribe ack.
    const ack = (try readFramedJsonWithPoll(allocator, stream.handle, deadline_ms)) orelse return null;
    defer allocator.free(ack);
    if (std.mem.startsWith(u8, ack, "{\"ok\":false")) return error.SubscribeRefused;

    // 2. Check current status after subscribing so we never miss a transition
    //    that occurred before or during connect/subscribe.
    var req_buf: [128]u8 = undefined;
    const check_req = try std.fmt.bufPrint(&req_buf, "{{\"call\":\"status\",\"args\":[\"{s}\"]}}", .{uuid[0..]});
    const initial_reply = try api_cmd.request(allocator, endpoint.label, endpoint.path, check_req, false);
    defer allocator.free(initial_reply);

    {
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, initial_reply, .{}) catch return error.InvalidReply;
        defer parsed.deinit();
        if (parsed.value == .object) {
            if (parsed.value.object.get("result")) |res| {
                const first = if (res == .array and res.array.items.len > 0) res.array.items[0] else res;
                if (first == .null) return error.PodNotRunning;
                if (first == .object) {
                    const st_str = if (first.object.get("status")) |v| (if (v == .string) v.string else "idle") else "idle";
                    const att = if (first.object.get("attention")) |v| (if (v == .bool) v.bool else false) else false;
                    if (statusMatchesCondition(cond, st_str, att)) {
                        const owned_st = try allocator.dupe(u8, st_str);
                        errdefer allocator.free(owned_st);
                        const owned_note: ?[]u8 = if (first.object.get("note")) |nv|
                            (if (nv == .string) try allocator.dupe(u8, nv.string) else null)
                        else
                            null;
                        return .{
                            .result = .{
                                .reason = @tagName(cond),
                                .status = owned_st,
                                .note = owned_note,
                                .elapsed_ms = core.compat.milliTimestamp() - start_ms,
                            },
                            .owned_status = owned_st,
                            .owned_note = owned_note,
                        };
                    }
                }
            }
        }
    }

    while (true) {
        const frame = (try readFramedJsonWithPoll(allocator, stream.handle, deadline_ms)) orelse return null;
        defer allocator.free(frame);

        const parsed = std.json.parseFromSlice(std.json.Value, allocator, frame, .{}) catch continue;
        defer parsed.deinit();
        const obj = switch (parsed.value) {
            .object => |o| o,
            else => continue,
        };
        const ev = switch (obj.get("event") orelse continue) {
            .string => |s| s,
            else => continue,
        };
        const payload = switch (obj.get("payload") orelse continue) {
            .object => |o| o,
            else => continue,
        };
        const ev_uuid = switch (payload.get("pane_uuid") orelse continue) {
            .string => |s| s,
            else => continue,
        };
        if (!std.mem.eql(u8, ev_uuid, &uuid)) continue;

        if (std.mem.eql(u8, ev, "pane_exited")) {
            if (cond == .done) {
                return .{
                    .result = .{
                        .reason = "exit",
                        .status = "exited",
                        .elapsed_ms = core.compat.milliTimestamp() - start_ms,
                        .exited = true,
                    },
                };
            }
            return error.PodNotRunning;
        }

        if (std.mem.eql(u8, ev, "pane_status_changed")) {
            const st_str = if (payload.get("status")) |v| (if (v == .string) v.string else "idle") else "idle";
            const att = if (payload.get("attention")) |v| (if (v == .bool) v.bool else false) else false;
            if (statusMatchesCondition(cond, st_str, att)) {
                const owned_st = try allocator.dupe(u8, st_str);
                errdefer allocator.free(owned_st);
                const owned_note: ?[]u8 = if (payload.get("note")) |nv|
                    (if (nv == .string) try allocator.dupe(u8, nv.string) else null)
                else
                    null;
                return .{
                    .result = .{
                        .reason = @tagName(cond),
                        .status = owned_st,
                        .note = owned_note,
                        .elapsed_ms = core.compat.milliTimestamp() - start_ms,
                    },
                    .owned_status = owned_st,
                    .owned_note = owned_note,
                };
            }
        }
    }
}

pub fn runPodWait(
    allocator: std.mem.Allocator,
    uuid: []const u8,
    name: []const u8,
    socket_path: []const u8,
    args: WaitArgs,
) !void {
    const cond = parseCondition(args.until, args.pattern) catch |err| {
        switch (err) {
            error.ConflictingConditions => cli_ui.printErr("pass either --until or --pattern, not both", .{}),
            else => cli_ui.printErr("invalid --until condition '{s}' (expected: exit, idle, prompt, command-end, done, blocked, status:<state>, pattern:<text>)", .{args.until}),
        }
        std.process.exit(1);
    };
    const pod_send = @import("pod_send.zig");
    const target_socket = try pod_send.resolveTargetSocket(allocator, uuid, name, socket_path);
    defer allocator.free(target_socket);

    const start_ms = core.compat.milliTimestamp();
    const deadline_ms: ?i64 = if (args.timeout_ms > 0) start_ms + @as(i64, @intCast(args.timeout_ms)) else null;
    const backend: com.ReadBackend = .{ .direct_socket = target_socket };
    const res_opt = waitForPodCondition(allocator, backend, cond, args, start_ms, deadline_ms) catch |err| {
        switch (err) {
            error.PodNotRunning => {
                cli_ui.printErr("pod exited before wait condition was met", .{});
                std.process.exit(2);
            },
            else => {
                cli_ui.printErr("wait failed: {s}", .{@errorName(err)});
                std.process.exit(2);
            },
        }
    };
    try emitWaitResult(allocator, backend, if (uuid.len == 32) uuid else target_socket, args, start_ms, res_opt);
}

pub fn runWait(allocator: std.mem.Allocator, args: WaitArgs) !void {
    const cond = parseCondition(args.until, args.pattern) catch |err| {
        switch (err) {
            error.ConflictingConditions => cli_ui.printErr("pass either --until or --pattern, not both", .{}),
            else => cli_ui.printErr("invalid --until condition '{s}' (expected: exit, idle, prompt, command-end, done, blocked, attention, status:<state>, pattern:<text>)", .{args.until}),
        }
        std.process.exit(1);
    };

    const resolved = com.resolvePaneTarget(allocator, args.target) catch |err| com.exitUnresolved(err, args.target);
    const backend: com.ReadBackend = .{ .ses_pane = resolved.uuid };
    const start_ms = core.compat.milliTimestamp();
    const deadline_ms: ?i64 = if (args.timeout_ms > 0) start_ms + @as(i64, @intCast(args.timeout_ms)) else null;
    const session_opt: ?[]const u8 = if (args.target.session.len > 0) args.target.session else null;

    var final_result: ?WaitResult = null;
    var owned_status: ?[]u8 = null;
    var owned_note: ?[]u8 = null;
    defer if (owned_status) |s| allocator.free(s);
    defer if (owned_note) |n| allocator.free(n);

    switch (cond) {
        .exit, .idle, .prompt, .command_end, .pattern => {
            final_result = waitForPodCondition(allocator, backend, cond, args, start_ms, deadline_ms) catch |err| {
                switch (err) {
                    error.PodNotRunning => {
                        cli_ui.printErr("pane exited before wait condition was met", .{});
                        std.process.exit(2);
                    },
                    else => {
                        cli_ui.printErr("wait failed: {s}", .{@errorName(err)});
                        std.process.exit(2);
                    },
                }
            };
        },
        .done, .blocked, .attention, .status => {
            if (!resolved.attached and cond != .attention) {
                final_result = waitForPodCondition(allocator, backend, cond, args, start_ms, deadline_ms) catch |err| {
                    switch (err) {
                        error.PodNotRunning => {
                            cli_ui.printErr("pane exited before reaching target status", .{});
                            std.process.exit(2);
                        },
                        else => {
                            cli_ui.printErr("wait failed: {s}", .{@errorName(err)});
                            std.process.exit(2);
                        },
                    }
                };
            } else {
                const got = waitForStatusCondition(allocator, resolved.uuid, session_opt, cond, start_ms, deadline_ms) catch |err| {
                    switch (err) {
                        error.PodNotRunning => {
                            cli_ui.printErr("pane exited before reaching target status", .{});
                            std.process.exit(2);
                        },
                        else => {
                            cli_ui.printErr("wait failed: {s}", .{@errorName(err)});
                            std.process.exit(2);
                        },
                    }
                };
                if (got) |g| {
                    final_result = g.result;
                    owned_status = g.owned_status;
                    owned_note = g.owned_note;
                }
            }
        },
    }

    try emitWaitResult(allocator, backend, &resolved.uuid, args, start_ms, final_result);
}

fn emitWaitResult(
    allocator: std.mem.Allocator,
    backend: com.ReadBackend,
    id_str: []const u8,
    args: WaitArgs,
    start_ms: i64,
    final_result: ?WaitResult,
) !void {
    const res = final_result orelse {
        if (args.json) {
            var out_buf: [512]u8 = undefined;
            var out_w = std.Io.File.stdout().writer(core.compat.io(), &out_buf);
            const out = &out_w.interface;
            try out.writeAll("{\"ok\":false,\"timed_out\":true,\"uuid\":");
            try core.regions.writeJsonString(out, id_str);
            try out.print(",\"elapsed_ms\":{d}}}\n", .{core.compat.milliTimestamp() - start_ms});
            try out.flush();
        } else {
            cli_ui.printErr("timed out after {d}ms", .{args.timeout_ms});
        }
        std.process.exit(124);
    };

    var out_buf: [4096]u8 = undefined;
    var out_w = std.Io.File.stdout().writer(core.compat.io(), &out_buf);
    const out = &out_w.interface;
    defer out.flush() catch {};
    if (args.json) {
        try out.writeAll("{\"ok\":true,\"uuid\":");
        try core.regions.writeJsonString(out, id_str);
        try out.writeAll(",\"reason\":");
        try core.regions.writeJsonString(out, res.reason);
        if (res.status) |st| {
            try out.writeAll(",\"status\":");
            try core.regions.writeJsonString(out, st);
        }
        if (res.note) |n| {
            try out.writeAll(",\"note\":");
            try core.regions.writeJsonString(out, n);
        }
        if (res.exit_code) |ec| {
            try out.print(",\"exit_code\":{d}", .{ec});
        }
        if (res.seq) |sq| {
            try out.print(",\"seq\":{d}", .{sq});
        }
        try out.print(",\"exited\":{s},\"elapsed_ms\":{d}}}\n", .{
            if (res.exited) "true" else "false",
            res.elapsed_ms,
        });
        return;
    }

    if (args.print_output) {
        if (res.note) |n| {
            try out.print("{s}\n", .{n});
        } else if (!res.exited) {
            if (readWithBackend(allocator, backend, .{
                .mode = @intFromEnum(core.wire.PodReadModeV2.lines),
                .count = args.lines,
            })) |got_val| {
                var got = got_val;
                defer got.deinit(allocator);
                try out.writeAll(got.text);
                if (got.text.len > 0 and got.text[got.text.len - 1] != '\n') try out.writeAll("\n");
            } else |_| {}
        }
    }

    if (args.mirror_exit) {
        if (res.exit_code) |ec| {
            if (ec != 0) std.process.exit(@intCast(@mod(ec, 256)));
        }
    }
}

test "parseCondition handles all supported forms" {
    try std.testing.expectEqual(WaitCondition.exit, try parseCondition("", ""));
    try std.testing.expectEqual(WaitCondition.exit, try parseCondition("exit", ""));
    try std.testing.expectEqual(WaitCondition.idle, try parseCondition("idle", ""));
    try std.testing.expectEqual(WaitCondition.prompt, try parseCondition("prompt", ""));
    try std.testing.expectEqual(WaitCondition.command_end, try parseCondition("command-end", ""));
    try std.testing.expectEqual(WaitCondition.done, try parseCondition("done", ""));
    try std.testing.expectEqual(WaitCondition.blocked, try parseCondition("blocked", ""));
    try std.testing.expectEqual(WaitCondition.attention, try parseCondition("attention", ""));
    try std.testing.expectEqual(WaitCondition{ .status = .working }, try parseCondition("status:working", ""));
    const p1 = try parseCondition("pattern:READY", "");
    try std.testing.expectEqualStrings("READY", p1.pattern);
    const p2 = try parseCondition("", "DONE");
    try std.testing.expectEqualStrings("DONE", p2.pattern);
    try std.testing.expectError(error.ConflictingConditions, parseCondition("idle", "DONE"));
    try std.testing.expectError(error.InvalidCondition, parseCondition("bogus", ""));
}
