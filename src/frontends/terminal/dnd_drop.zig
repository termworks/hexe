//! Outer OSC 72 DnD receiver, pane-centered confirm dialog, and async copy transfer with progress UI.

const std = @import("std");
const posix = std.posix;
const core = @import("core");
const State = @import("state.zig").State;
const Pane = @import("pane.zig").Pane;
const loop_mouse = @import("loop_mouse.zig");
const float_util = @import("float_util.zig");
const pane_output = @import("pane_output.zig");

const MAX_PARTIAL_OSC_BYTES: usize = 16 * 1024;
const MAX_RX_PAYLOAD_BYTES: usize = 1024 * 1024;
const XFER_TIMEOUT_MS: i64 = 120_000;

pub const REMOTE_URI_MIME = "application/x-remote-uri-list";
pub const KNOT_URI_MIME = "application/x-knot-uri-list";
pub const FILE_URI_MIME = "text/uri-list";

pub const PendingConfirm = struct {
    active: bool = false,
    pane_uuid: [32]u8 = @splat(0),
    local_x: u16 = 0,
    local_y: u16 = 0,
    paths: std.ArrayList([]u8) = .empty,

    pub fn clear(self: *PendingConfirm, allocator: std.mem.Allocator) void {
        for (self.paths.items) |p| allocator.free(p);
        self.paths.clearRetainingCapacity();
        self.active = false;
        self.pane_uuid = @splat(0);
        self.local_x = 0;
        self.local_y = 0;
    }

    pub fn deinit(self: *PendingConfirm, allocator: std.mem.Allocator) void {
        self.clear(allocator);
        self.paths.deinit(allocator);
    }
};

pub const CopyJob = struct {
    is_local_cp: bool = false,
    make_parent_dir: bool = false,
    scheme: []u8,
    src_spec: []u8,
    dst_spec: []u8,
    dst_local: []u8,
    bname: []u8,

    pub fn deinit(self: *CopyJob, allocator: std.mem.Allocator) void {
        allocator.free(self.scheme);
        allocator.free(self.src_spec);
        allocator.free(self.dst_spec);
        allocator.free(self.dst_local);
        allocator.free(self.bname);
    }
};

const ReapPoll = enum { running, done };

fn waitpidNonBlockStatus(pid: posix.pid_t) ReapPoll {
    var status: i32 = 0;
    while (true) {
        const rc = std.os.linux.waitpid(pid, &status, posix.W.NOHANG);
        const e = std.os.linux.errno(rc);
        if (e == .INTR) continue;
        if (e != .SUCCESS) return .done;
        return if (rc == 0) .running else .done;
    }
}

pub const ActiveTransfer = struct {
    active: bool = false,
    pane_uuid: [32]u8 = @splat(0),
    local_x: u16 = 0,
    local_y: u16 = 0,
    dst_label: []u8 = &.{},
    jobs: std.ArrayList(CopyJob) = .empty,
    resolved: std.ArrayList([]u8) = .empty,
    cur_idx: usize = 0,
    transferred: usize = 0,
    failed: usize = 0,
    child: ?std.process.Child = null,
    stderr_buf: std.ArrayList(u8) = .empty,
    last_err: []u8 = &.{},
    done_bytes: u64 = 0,
    total_bytes: u64 = 0,
    pct: u8 = 0,
    started_ms: i64 = 0,
    last_ui_ms: i64 = 0,
    ui_visible: bool = false,

    pub fn clear(self: *ActiveTransfer, allocator: std.mem.Allocator) void {
        self.clearWithReap(allocator, null);
    }

    pub fn clearWithReap(self: *ActiveTransfer, allocator: std.mem.Allocator, dnd: ?*DndDropState) void {
        if (self.child) |*c| {
            if (c.stderr) |*ef| {
                ef.close(core.compat.io());
                c.stderr = null;
            }
            if (c.id) |pid| {
                _ = posix.kill(pid, posix.SIG.TERM) catch {};
                if (waitpidNonBlockStatus(pid) == .running) {
                    if (dnd) |d| {
                        d.queueReap(pid);
                    } else {
                        _ = posix.kill(pid, posix.SIG.KILL) catch {};
                        _ = core.compat.waitpid(pid, 0);
                    }
                }
                c.id = null;
            }
            self.child = null;
        }
        for (self.jobs.items) |*j| j.deinit(allocator);
        self.jobs.clearRetainingCapacity();
        for (self.resolved.items) |r| allocator.free(r);
        self.resolved.clearRetainingCapacity();
        self.stderr_buf.clearRetainingCapacity();
        if (self.last_err.len > 0) {
            allocator.free(self.last_err);
            self.last_err = &.{};
        }
        if (self.dst_label.len > 0) {
            allocator.free(self.dst_label);
            self.dst_label = &.{};
        }
        self.active = false;
        self.pane_uuid = @splat(0);
        self.cur_idx = 0;
        self.transferred = 0;
        self.failed = 0;
        self.done_bytes = 0;
        self.total_bytes = 0;
        self.pct = 0;
        self.started_ms = 0;
        self.last_ui_ms = 0;
    }

    pub fn deinit(self: *ActiveTransfer, allocator: std.mem.Allocator) void {
        self.clear(allocator);
        self.jobs.deinit(allocator);
        self.resolved.deinit(allocator);
        self.stderr_buf.deinit(allocator);
    }
};

pub const DndDropState = struct {
    allocator: std.mem.Allocator,
    partial_osc: std.ArrayList(u8) = .empty,
    discarding_osc: bool = false,
    discard_prev_esc: bool = false,
    rx_buf: std.ArrayList(u8) = .empty,
    drop_pending: bool = false,
    drop_x: u16 = 0,
    drop_y: u16 = 0,
    hover_pane_uuid: ?[32]u8 = null,
    pending_confirm: PendingConfirm = .{},
    active_xfer: ActiveTransfer = .{},
    reap_pids: [8]posix.pid_t = @splat(0),
    reap_deadlines: [8]i64 = @splat(0),
    reap_len: usize = 0,

    pub fn init(allocator: std.mem.Allocator) DndDropState {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *DndDropState) void {
        self.partial_osc.deinit(self.allocator);
        self.rx_buf.deinit(self.allocator);
        self.pending_confirm.deinit(self.allocator);
        self.active_xfer.deinit(self.allocator);
        for (self.reap_pids[0..self.reap_len]) |pid| {
            if (pid > 0) {
                _ = posix.kill(pid, posix.SIG.KILL) catch {};
                _ = core.compat.waitpid(pid, 0);
            }
        }
        self.reap_len = 0;
    }

    pub fn queueReap(self: *DndDropState, pid: posix.pid_t) void {
        if (pid <= 0) return;
        const deadline = core.compat.milliTimestamp() + 2000;
        if (self.reap_len < self.reap_pids.len) {
            self.reap_pids[self.reap_len] = pid;
            self.reap_deadlines[self.reap_len] = deadline;
            self.reap_len += 1;
            return;
        }
        _ = posix.kill(pid, posix.SIG.KILL) catch {};
        _ = core.compat.waitpid(pid, 0);
    }

    pub fn pollReap(self: *DndDropState) void {
        if (self.reap_len == 0) return;
        const now_ms = core.compat.milliTimestamp();
        var i: usize = 0;
        while (i < self.reap_len) {
            const pid = self.reap_pids[i];
            if (waitpidNonBlockStatus(pid) == .done) {
                self.reap_len -= 1;
                self.reap_pids[i] = self.reap_pids[self.reap_len];
                self.reap_deadlines[i] = self.reap_deadlines[self.reap_len];
                continue;
            }
            if (now_ms >= self.reap_deadlines[i]) {
                posix.kill(pid, posix.SIG.KILL) catch |err| {
                    if (err == error.ProcessNotFound) {
                        self.reap_len -= 1;
                        self.reap_pids[i] = self.reap_pids[self.reap_len];
                        self.reap_deadlines[i] = self.reap_deadlines[self.reap_len];
                        continue;
                    }
                };
                self.reap_deadlines[i] = now_ms + 500;
            }
            i += 1;
        }
    }

    pub fn resetDrop(self: *DndDropState) void {
        self.drop_pending = false;
        self.rx_buf.clearRetainingCapacity();
    }

    pub fn hasActiveTransfer(self: *const DndDropState) bool {
        return self.active_xfer.active or self.reap_len > 0;
    }
};

pub const ConsumeResult = struct {
    bytes: []const u8,
    owned: ?[]u8 = null,
};

pub const ParsedOsc72 = struct {
    kind: u8 = 0,
    x: i32 = 0,
    y: i32 = 0,
    has_x: bool = false,
    has_y: bool = false,
    more: bool = false,
    payload: []const u8 = "",
};

pub const ProgressSample = struct {
    done: u64,
    total: u64,
};

/// Parse a `knot p cp --json` stderr progress line (`{"done":N,"total":M,...}`).
pub fn parseKnotProgressLine(line: []const u8) ?ProgressSample {
    const done = parseJsonU64Field(line, "\"done\":") orelse return null;
    const total = parseJsonU64Field(line, "\"total\":") orelse 0;
    return .{ .done = done, .total = total };
}

fn parseJsonU64Field(line: []const u8, key: []const u8) ?u64 {
    const idx = std.mem.indexOf(u8, line, key) orelse return null;
    var i = idx + key.len;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) : (i += 1) {}
    const start = i;
    while (i < line.len and line[i] >= '0' and line[i] <= '9') : (i += 1) {}
    if (i == start) return null;
    return std.fmt.parseInt(u64, line[start..i], 10) catch null;
}

/// Smoothly ease an indeterminate bar from 15% toward 90% without ever looping.
pub fn indeterminateProgressPct(elapsed_ms: u64) u8 {
    return @intCast(@min(@as(u64, 90), 15 + (75 * elapsed_ms) / (elapsed_ms + 4000)));
}

/// Extract a compact terminal-safe error message from a non-JSON stderr line.
pub fn extractErrorReason(allocator: std.mem.Allocator, raw_line: []const u8) ?[]u8 {
    const trimmed = std.mem.trim(u8, raw_line, " \t\r\n");
    if (trimmed.len == 0 or trimmed[0] == '{') return null;

    var clean: std.ArrayList(u8) = .empty;
    defer clean.deinit(allocator);
    var i: usize = 0;
    while (i < trimmed.len) {
        if (trimmed[i] == 0x1b and i + 1 < trimmed.len and trimmed[i + 1] == '[') {
            i += 2;
            while (i < trimmed.len and (trimmed[i] < 0x40 or trimmed[i] > 0x7e)) : (i += 1) {}
            if (i < trimmed.len) i += 1;
            continue;
        }
        if (trimmed[i] >= 0x20 and trimmed[i] != 0x7f) {
            clean.append(allocator, trimmed[i]) catch break;
        }
        i += 1;
    }

    var s = std.mem.trim(u8, clean.items, " \t");
    if (std.mem.startsWith(u8, s, "\xe2\x80\xba")) return null;
    if (std.mem.startsWith(u8, s, "\xe2\x9c\x97")) s = std.mem.trim(u8, s[3..], " \t");
    if (s.len == 0) return null;
    const cap = @min(s.len, 96);
    return allocator.dupe(u8, s[0..cap]) catch null;
}

/// Format byte counts as compact human-readable strings (`B`, `KB`, `MB`, `GB`).
pub fn formatBytes(buf: []u8, n: u64) []const u8 {
    if (n < 1024) return std.fmt.bufPrint(buf, "{d} B", .{n}) catch "0 B";
    if (n < 1024 * 1024) return std.fmt.bufPrint(buf, "{d}.{d} KB", .{ n / 1024, ((n % 1024) * 10) / 1024 }) catch "0 KB";
    if (n < 1024 * 1024 * 1024) {
        const mb = n / (1024 * 1024);
        const tenths = ((n % (1024 * 1024)) * 10) / (1024 * 1024);
        return std.fmt.bufPrint(buf, "{d}.{d} MB", .{ mb, tenths }) catch "0 MB";
    }
    const gb = n / (1024 * 1024 * 1024);
    const tenths = ((n % (1024 * 1024 * 1024)) * 10) / (1024 * 1024 * 1024);
    return std.fmt.bufPrint(buf, "{d}.{d} GB", .{ gb, tenths }) catch "0 GB";
}

/// Parse the body of an OSC 72 sequence (after `72;`).
pub fn parseOsc72Body(body: []const u8) ParsedOsc72 {
    var res: ParsedOsc72 = .{};
    const sep = std.mem.indexOfScalar(u8, body, ';');
    const meta = if (sep) |s| body[0..s] else body;
    res.payload = if (sep) |s| body[s + 1 ..] else "";

    var it = std.mem.splitScalar(u8, meta, ':');
    while (it.next()) |tok| {
        const eq = std.mem.indexOfScalar(u8, tok, '=') orelse continue;
        const k = tok[0..eq];
        const v = tok[eq + 1 ..];
        if (k.len != 1 or v.len == 0) continue;
        switch (k[0]) {
            't' => res.kind = v[0],
            'x' => {
                if (std.fmt.parseInt(i32, v, 10)) |n| {
                    res.x = n;
                    res.has_x = true;
                } else |_| {}
            },
            'y' => {
                if (std.fmt.parseInt(i32, v, 10)) |n| {
                    res.y = n;
                    res.has_y = true;
                } else |_| {}
            },
            'm' => res.more = std.mem.eql(u8, v, "1"),
            else => {},
        }
    }
    return res;
}

/// Select the preferred 1-based MIME index from a whitespace-separated offer list.
pub fn selectBestMimeIndex(payload: []const u8) usize {
    var remote_idx: usize = 0;
    var knot_idx: usize = 0;
    var uri_idx: usize = 0;
    var idx: usize = 0;
    var it = std.mem.tokenizeAny(u8, payload, " \t\r\n");
    while (it.next()) |tok| {
        idx += 1;
        if (remote_idx == 0 and std.mem.eql(u8, tok, REMOTE_URI_MIME)) remote_idx = idx;
        if (knot_idx == 0 and std.mem.eql(u8, tok, KNOT_URI_MIME)) knot_idx = idx;
        if (uri_idx == 0 and std.mem.eql(u8, tok, FILE_URI_MIME)) uri_idx = idx;
    }
    if (remote_idx != 0) return remote_idx;
    if (knot_idx != 0) return knot_idx;
    if (uri_idx != 0) return uri_idx;
    if (idx == 0) return 1;
    return 0;
}

/// Intercept outer terminal OSC 72 sequences from stdin before input parsing.
pub fn consumeOuterOsc72(state: *State, raw_inp: []const u8) ConsumeResult {
    const prefix = "\x1b]72;";
    var combined: ?[]u8 = null;
    defer if (combined) |c| state.allocator.free(c);
    var inp: []const u8 = raw_inp;

    if (state.dnd_drop.partial_osc.items.len > 0) {
        const plen = state.dnd_drop.partial_osc.items.len;
        const buf = state.allocator.alloc(u8, plen + raw_inp.len) catch return .{ .bytes = raw_inp };
        @memcpy(buf[0..plen], state.dnd_drop.partial_osc.items);
        @memcpy(buf[plen..], raw_inp);
        state.dnd_drop.partial_osc.clearRetainingCapacity();
        combined = buf;
        inp = buf;
    }

    var start_i: usize = 0;
    var discarded_prefix = false;
    if (state.dnd_drop.discarding_osc) {
        discarded_prefix = true;
        while (start_i < inp.len) : (start_i += 1) {
            const b = inp[start_i];
            if (b == 0x07) {
                state.dnd_drop.discarding_osc = false;
                state.dnd_drop.discard_prev_esc = false;
                start_i += 1;
                break;
            }
            if (state.dnd_drop.discard_prev_esc and b == '\\') {
                state.dnd_drop.discarding_osc = false;
                state.dnd_drop.discard_prev_esc = false;
                start_i += 1;
                break;
            }
            state.dnd_drop.discard_prev_esc = (b == 0x1b);
        }
        if (state.dnd_drop.discarding_osc or start_i >= inp.len) {
            return .{ .bytes = &[_]u8{} };
        }
        inp = inp[start_i..];
    }

    if (std.mem.indexOf(u8, inp, prefix) == null) {
        if (discarded_prefix) {
            const rem = state.allocator.dupe(u8, inp) catch return .{ .bytes = &[_]u8{} };
            return .{ .bytes = rem, .owned = rem };
        }
        if (combined) |c| {
            combined = null;
            return .{ .bytes = c, .owned = c };
        }
        return .{ .bytes = inp };
    }

    const out = state.allocator.alloc(u8, inp.len) catch return .{ .bytes = raw_inp };
    var out_i: usize = 0;
    var consumed_any = discarded_prefix;
    var i: usize = 0;
    while (i < inp.len) {
        const rest = inp[i..];
        if (std.mem.startsWith(u8, rest, prefix)) {
            var j: usize = prefix.len;
            var term_len: usize = 0;
            while (j < rest.len) : (j += 1) {
                if (rest[j] == 0x07) {
                    term_len = 1;
                    break;
                }
                if (rest[j] == 0x1b and j + 1 < rest.len and rest[j + 1] == '\\') {
                    term_len = 2;
                    break;
                }
            }
            if (term_len > 0) {
                handleOsc72Body(state, rest[prefix.len..j]);
                consumed_any = true;
                i += j + term_len;
                continue;
            } else if (rest.len < MAX_PARTIAL_OSC_BYTES) {
                state.dnd_drop.partial_osc.appendSlice(state.allocator, rest) catch {};
                consumed_any = true;
                break;
            } else {
                state.dnd_drop.discarding_osc = true;
                state.dnd_drop.discard_prev_esc = rest[rest.len - 1] == 0x1b;
                state.dnd_drop.resetDrop();
                core.compat.stdoutWriteAll("\x1b]72;t=r:o=0\x1b\\") catch {};
                consumed_any = true;
                break;
            }
        }
        out[out_i] = inp[i];
        out_i += 1;
        i += 1;
    }

    if (!consumed_any) {
        if (combined) |c| {
            state.allocator.free(out);
            combined = null;
            return .{ .bytes = c, .owned = c };
        }
        state.allocator.free(out);
        return .{ .bytes = raw_inp };
    }
    if (out_i == 0) {
        state.allocator.free(out);
        return .{ .bytes = &[_]u8{} };
    }
    return .{ .bytes = out[0..out_i], .owned = out };
}

fn sendLeaveToHoveredPane(state: *State) void {
    const prev_uuid = state.dnd_drop.hover_pane_uuid orelse return;
    state.dnd_drop.hover_pane_uuid = null;
    const pane = state.findPaneByUuid(prev_uuid) orelse return;
    if (pane.vt.leaveDnd() catch false) {
        const replies = pane.vt.takePtyResponses();
        if (replies.len > 0) {
            defer pane.vt.allocator.free(replies);
            state.writePaneInput(pane, replies);
        }
    }
}

fn forwardOsc72ToDragPane(state: *State, body: []const u8) void {
    const uuid = pane_output.activeDragOutPaneUuid() orelse return;
    const pane = state.findPaneByUuid(uuid) orelse {
        pane_output.setDragOutPaneUuid(null);
        return;
    };
    const seq = std.fmt.allocPrint(state.allocator, "\x1b]72;{s}\x1b\\", .{body}) catch return;
    defer state.allocator.free(seq);
    state.writePaneInput(pane, seq);
}

fn handleOsc72Body(state: *State, body: []const u8) void {
    const ev = parseOsc72Body(body);
    switch (ev.kind) {
        'o' => {
            forwardOsc72ToDragPane(state, body);
        },
        'm' => {
            if (ev.x < 0 or ev.y < 0) {
                sendLeaveToHoveredPane(state);
                return;
            }
            const col: u16 = @intCast(@min(ev.x, std.math.maxInt(u16)));
            const row: u16 = @intCast(@min(ev.y, std.math.maxInt(u16)));
            const hit = loop_mouse.findFocusableAt(state, col, row);
            if (hit) |target| {
                const pane = target.pane;
                if (state.dnd_drop.hover_pane_uuid) |prev| {
                    if (!std.mem.eql(u8, &prev, &pane.uuid)) sendLeaveToHoveredPane(state);
                }
                state.dnd_drop.hover_pane_uuid = pane.uuid;
                const local_x: u32 = if (col >= pane.x) col - pane.x else 0;
                const local_y: u32 = if (row >= pane.y) row - pane.y else 0;
                if (pane.vt.hoverPaths(local_x, local_y) catch false) {
                    const replies = pane.vt.takePtyResponses();
                    if (replies.len > 0) {
                        defer pane.vt.allocator.free(replies);
                        state.writePaneInput(pane, replies);
                    }
                }
                core.compat.stdoutWriteAll("\x1b]72;t=m:o=1;application/x-remote-uri-list application/x-knot-uri-list text/uri-list\x1b\\") catch {};
            } else {
                sendLeaveToHoveredPane(state);
                core.compat.stdoutWriteAll("\x1b]72;t=m:o=0\x1b\\") catch {};
            }
        },
        'M' => {
            sendLeaveToHoveredPane(state);
            state.dnd_drop.drop_x = if (ev.x > 0) @intCast(@min(ev.x, std.math.maxInt(u16))) else 0;
            state.dnd_drop.drop_y = if (ev.y > 0) @intCast(@min(ev.y, std.math.maxInt(u16))) else 0;
            state.dnd_drop.resetDrop();
            const idx = selectBestMimeIndex(ev.payload);
            if (idx == 0) {
                core.compat.stdoutWriteAll("\x1b]72;t=r:o=0\x1b\\") catch {};
                return;
            }
            state.dnd_drop.drop_pending = true;
            var reply_buf: [64]u8 = undefined;
            if (std.fmt.bufPrint(&reply_buf, "\x1b]72;t=r:x={d}\x1b\\", .{idx})) |reply| {
                core.compat.stdoutWriteAll(reply) catch {};
            } else |_| {}
        },
        'r', 'R' => {
            if (!state.dnd_drop.drop_pending) {
                forwardOsc72ToDragPane(state, body);
                return;
            }
            if (ev.payload.len > 0) {
                const decoded = decodeBase64Alloc(state.allocator, ev.payload) catch {
                    state.dnd_drop.resetDrop();
                    core.compat.stdoutWriteAll("\x1b]72;t=r:o=0\x1b\\") catch {};
                    return;
                };
                defer state.allocator.free(decoded);
                if (state.dnd_drop.rx_buf.items.len + decoded.len > MAX_RX_PAYLOAD_BYTES) {
                    state.dnd_drop.resetDrop();
                    core.compat.stdoutWriteAll("\x1b]72;t=r:o=0\x1b\\") catch {};
                    return;
                }
                state.dnd_drop.rx_buf.appendSlice(state.allocator, decoded) catch {
                    state.dnd_drop.resetDrop();
                    core.compat.stdoutWriteAll("\x1b]72;t=r:o=0\x1b\\") catch {};
                    return;
                };
            }
            if (ev.more) return;

            const raw_copy = state.allocator.dupe(u8, state.dnd_drop.rx_buf.items) catch {
                state.dnd_drop.resetDrop();
                core.compat.stdoutWriteAll("\x1b]72;t=r:o=0\x1b\\") catch {};
                return;
            };
            defer state.allocator.free(raw_copy);
            const drop_x = state.dnd_drop.drop_x;
            const drop_y = state.dnd_drop.drop_y;
            state.dnd_drop.resetDrop();

            const ok = finishDropPayload(state, raw_copy, drop_x, drop_y);
            core.compat.stdoutWriteAll(if (ok) "\x1b]72;t=r:o=1\x1b\\" else "\x1b]72;t=r:o=0\x1b\\") catch {};
        },
        'e', 'E', 'k' => {
            forwardOsc72ToDragPane(state, body);
            pane_output.setDragOutPaneUuid(null);
            sendLeaveToHoveredPane(state);
            state.dnd_drop.resetDrop();
        },
        else => {},
    }
}

/// Format the pane-centered copy confirmation prompt message.
pub fn formatConfirmMessage(
    buf: []u8,
    first_name: []const u8,
    count: usize,
    dst_display: []const u8,
) []const u8 {
    if (count <= 1) {
        return std.fmt.bufPrint(buf, "Copy {s} -> {s}?", .{ first_name, dst_display }) catch "Copy dropped item?";
    }
    return std.fmt.bufPrint(buf, "Copy {d} items -> {s}?", .{ count, dst_display }) catch "Copy dropped items?";
}

fn trimTrailingSlash(p: []const u8) []const u8 {
    var out = p;
    while (out.len > 1 and out[out.len - 1] == '/') {
        out = out[0 .. out.len - 1];
    }
    return out;
}

/// Return true when `src_path`'s parent directory equals `dst_dir`.
pub fn sameParentDir(src_path: []const u8, dst_dir: []const u8) bool {
    const parent = std.fs.path.dirname(trimTrailingSlash(src_path)) orelse "/";
    return std.mem.eql(u8, trimTrailingSlash(parent), trimTrailingSlash(dst_dir));
}

fn finishDropPayload(state: *State, raw: []const u8, drop_x: u16, drop_y: u16) bool {
    var owned_items: std.ArrayList([]u8) = .empty;
    defer {
        for (owned_items.items) |s| state.allocator.free(s);
        owned_items.deinit(state.allocator);
    }
    var items: std.ArrayList([]const u8) = .empty;
    defer items.deinit(state.allocator);

    parseUriListItems(state.allocator, raw, &owned_items, &items);
    if (items.items.len == 0) return false;

    const hit_opt = loop_mouse.findFocusableAt(state, drop_x, drop_y);
    const target_pane: *Pane = blk: {
        if (hit_opt) |hit| break :blk hit.pane;
        if (state.activeFloatingIndex()) |afi| {
            if (afi < state.view.float_views.items.len) break :blk state.view.float_views.items[afi];
        }
        break :blk state.currentLayout().getFocusedPane() orelse return false;
    };

    const local_x: u16 = if (drop_x >= target_pane.x) drop_x - target_pane.x else 0;
    const local_y: u16 = if (drop_y >= target_pane.y) drop_y - target_pane.y else 0;

    if (hit_opt) |hit| {
        loop_mouse.focusTarget(state, hit);
    }

    var first_knot = core.knot_session.parseKnotUri(state.allocator, items.items[0]) catch null;
    defer if (first_knot) |*fk| fk.deinit(state.allocator);
    const first_path: []const u8 = if (first_knot) |fk| fk.path else items.items[0];
    const first_name = core.knot_session.sanitizeStagingName(first_path);
    const src_did: ?[]const u8 = if (first_knot) |fk| fk.did else null;

    const dst_ks = target_pane.knot_sessions.active();
    const dst_did: ?[]const u8 = if (dst_ks) |k| k.did else null;
    const dst_host: []const u8 = if (dst_ks) |k| (if (k.peer.len > 0) k.peer else k.did) else "local";
    const dst_pwd = target_pane.vt.getPwd();

    var dst_buf: [256]u8 = undefined;
    const dst_display: []const u8 = if (dst_pwd) |pwd|
        (if (dst_ks != null)
            std.fmt.bufPrint(&dst_buf, "{s}:{s}", .{ dst_host, pwd }) catch dst_host
        else
            std.fmt.bufPrint(&dst_buf, "{s}", .{pwd}) catch dst_host)
    else
        dst_host;

    var msg_buf: [320]u8 = undefined;
    const msg = formatConfirmMessage(&msg_buf, first_name, items.items.len, dst_display);

    const route = core.knot_session.classifyRoute(src_did, dst_did);
    if (!target_pane.vt.dnd_accepting and items.items.len == 1) {
        if ((route == .local or route == .same_remote) and dst_pwd != null and sameParentDir(first_path, dst_pwd.?)) {
            return true;
        }
    }

    var will_copy = false;
    for (items.items) |it| {
        var sk_opt = core.knot_session.parseKnotUri(state.allocator, it) catch null;
        defer if (sk_opt) |*sk| sk.deinit(state.allocator);
        const it_did: ?[]const u8 = if (sk_opt) |sk| sk.did else null;
        const it_path: []const u8 = if (sk_opt) |sk| sk.path else it;
        const it_route = core.knot_session.classifyRoute(it_did, dst_did);
        switch (it_route) {
            .remote_to_local, .local_to_remote, .remote_to_remote => {
                will_copy = true;
                break;
            },
            .local => {
                if (!target_pane.vt.dnd_accepting) {
                    if (dst_pwd) |pwd| {
                        if (isLocalDir(pwd) and !sameParentDir(it_path, pwd)) {
                            will_copy = true;
                            break;
                        }
                    }
                }
            },
            .same_remote => {},
        }
    }
    if (!will_copy) {
        return startAsyncDelivery(state, target_pane, items.items, local_x, local_y, false);
    }

    const sub: []const u8 = switch (route) {
        .local => "local copy",
        .same_remote => "same host",
        .local_to_remote => "local -> remote",
        .remote_to_local => "remote -> local",
        .remote_to_remote => "remote -> remote",
    };

    state.dnd_drop.pending_confirm.clear(state.allocator);
    for (items.items) |it| {
        const dup = state.allocator.dupe(u8, it) catch continue;
        state.dnd_drop.pending_confirm.paths.append(state.allocator, dup) catch {
            state.allocator.free(dup);
            continue;
        };
    }
    if (state.dnd_drop.pending_confirm.paths.items.len == 0) return false;

    state.dnd_drop.pending_confirm.active = true;
    state.dnd_drop.pending_confirm.pane_uuid = target_pane.uuid;
    state.dnd_drop.pending_confirm.local_x = local_x;
    state.dnd_drop.pending_confirm.local_y = local_y;

    target_pane.popups.showConfirmOwned(msg, .{
        .default = .yes,
        .yes_label = "Yes",
        .no_label = "No",
        .subtitle = sub,
    }) catch {
        state.dnd_drop.pending_confirm.clear(state.allocator);
        return startAsyncDelivery(state, target_pane, items.items, local_x, local_y, true);
    };
    state.renderer.invalidate();
    state.force_full_render = true;
    state.needs_render = true;
    return true;
}

/// Complete or cancel a pane-level DnD confirmation popup once dismissed.
pub fn handlePendingConfirmResult(state: *State, pane: *Pane) bool {
    if (!state.dnd_drop.pending_confirm.active) return false;
    if (!std.mem.eql(u8, &state.dnd_drop.pending_confirm.pane_uuid, &pane.uuid)) return false;

    const confirmed = pane.popups.getConfirmResult() orelse false;
    pane.popups.clearResults();

    const local_x = state.dnd_drop.pending_confirm.local_x;
    const local_y = state.dnd_drop.pending_confirm.local_y;
    var owned_paths = state.dnd_drop.pending_confirm.paths;
    state.dnd_drop.pending_confirm.paths = .empty;
    state.dnd_drop.pending_confirm.active = false;
    state.dnd_drop.pending_confirm.pane_uuid = @splat(0);
    defer {
        for (owned_paths.items) |p| state.allocator.free(p);
        owned_paths.deinit(state.allocator);
    }

    state.renderer.invalidate();
    state.force_full_render = true;
    state.needs_render = true;

    if (!confirmed or owned_paths.items.len == 0) return true;

    var slices: std.ArrayList([]const u8) = .empty;
    defer slices.deinit(state.allocator);
    for (owned_paths.items) |p| slices.append(state.allocator, p) catch continue;
    _ = startAsyncDelivery(state, pane, slices.items, local_x, local_y, true);
    return true;
}

/// Remove the OSC 44600 progress slider and clear OSC 9;4 progress bar.
pub fn clearProgressUi(state: *State) void {
    if (!state.dnd_drop.active_xfer.ui_visible) return;
    state.dnd_drop.active_xfer.ui_visible = false;
    if (state.outer_ext_caps.has_44600) {
        core.compat.stdoutWriteAll("\x1b]44600;del;id=hexe_dnd_prog_bar;anim=0\x1b\\\x1b]44600;del;id=hexe_dnd_prog_card;anim=0\x1b\\") catch {};
    }
    core.compat.stdoutWriteAll("\x1b]9;4;0;0\x1b\\") catch {};
}

fn uikitEscapeAppend(alloc: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) void {
    for (s) |c| {
        if (c == ';' or c == '\\') {
            out.append(alloc, '\\') catch return;
            out.append(alloc, c) catch return;
        } else if (c < 0x20 or c == 0x7f) {
            out.append(alloc, ' ') catch return;
        } else {
            out.append(alloc, c) catch return;
        }
    }
}

fn isPaneVisibleOnActiveTab(state: *State, pane: *Pane) bool {
    if (state.view.tab_views.items.len == 0) return false;
    if (state.currentLayout().splits.get(pane.uuid) != null) {
        if (state.zoomed_pane_uuid) |zu| return std.mem.eql(u8, &zu, &pane.uuid);
        return true;
    }
    const active_tab = state.activeTabIndex();
    for (state.view.float_views.items) |fp| {
        if (fp == pane) return float_util.isFloatRenderableOnTab(state, fp, active_tab);
    }
    return false;
}

fn renderProgressUi(state: *State) void {
    const xfer = &state.dnd_drop.active_xfer;
    if (!xfer.active or xfer.cur_idx >= xfer.jobs.items.len) return;

    const job = &xfer.jobs.items[xfer.cur_idx];
    const now_ms = core.compat.milliTimestamp();
    const has_exact = xfer.total_bytes > 0;
    const pct: u8 = if (has_exact)
        @intCast(@min(@as(u64, 100), (xfer.done_bytes * 100) / xfer.total_bytes))
    else
        indeterminateProgressPct(@intCast(@max(@as(i64, 0), now_ms - xfer.started_ms)));
    xfer.pct = pct;
    xfer.last_ui_ms = now_ms;
    xfer.ui_visible = true;

    var d_buf: [32]u8 = undefined;
    var t_buf: [32]u8 = undefined;
    var sub_buf: [128]u8 = undefined;
    const sub_text: []const u8 = if (has_exact)
        std.fmt.bufPrint(&sub_buf, "{d}% · {s} / {s} -> {s}", .{
            pct,
            formatBytes(&d_buf, xfer.done_bytes),
            formatBytes(&t_buf, xfer.total_bytes),
            xfer.dst_label,
        }) catch "copying..."
    else if (xfer.done_bytes > 0)
        std.fmt.bufPrint(&sub_buf, "{s} -> {s}", .{ formatBytes(&d_buf, xfer.done_bytes), xfer.dst_label }) catch "copying..."
    else if (xfer.jobs.items.len > 1)
        std.fmt.bufPrint(&sub_buf, "{d}/{d} -> {s}", .{ xfer.cur_idx + 1, xfer.jobs.items.len, xfer.dst_label }) catch "copying..."
    else
        std.fmt.bufPrint(&sub_buf, "-> {s}", .{xfer.dst_label}) catch "copying...";

    if (state.outer_ext_caps.has_44600) {
        const pane = state.findPaneByUuid(xfer.pane_uuid);
        const pane_vis = if (pane) |p| isPaneVisibleOnActiveTab(state, p) else false;
        if (!pane_vis) {
            var osc9_buf: [32]u8 = undefined;
            const osc9 = if (has_exact)
                std.fmt.bufPrint(&osc9_buf, "\x1b]9;4;1;{d}\x1b\\", .{pct}) catch ""
            else
                "\x1b]9;4;3;0\x1b\\";
            core.compat.stdoutWriteAll("\x1b]44600;del;id=hexe_dnd_prog_bar;anim=0\x1b\\\x1b]44600;del;id=hexe_dnd_prog_card;anim=0\x1b\\") catch {};
            if (osc9.len > 0) core.compat.stdoutWriteAll(osc9) catch {};
            return;
        }
        const p = pane.?;
        const bx: u16 = p.x;
        const by: u16 = p.y;
        const bw: u16 = p.width;
        const bh: u16 = p.height;

        const cw: u16 = @min(@max(@as(u16, 26), bw -| 4), 48);
        const ch: u16 = 5;
        const cx: u16 = bx + (bw -| cw) / 2;
        const cy: u16 = by + (bh -| ch) / 2;
        const bar_w: u16 = @max(@as(u16, 10), cw -| 4);

        var title_buf: [96]u8 = undefined;
        const title = std.fmt.bufPrint(&title_buf, "Copying {s}", .{job.bname}) catch "Copying";
        var badge_buf: [16]u8 = undefined;
        const badge: []const u8 = if (has_exact)
            std.fmt.bufPrint(&badge_buf, "{d}%", .{pct}) catch "..."
        else
            "...";

        var seq: std.ArrayList(u8) = .empty;
        defer seq.deinit(state.allocator);
        var hdr_buf: [176]u8 = undefined;
        if (std.fmt.bufPrint(
            &hdr_buf,
            "\x1b]44600;set;id=hexe_dnd_prog_card;role=card;px=0;x={d};y={d};w={d};h={d};z=100;blur=14;shadow=16;intent=primary;icon=⇣;badge={s};title=",
            .{ cx, cy, cw, ch, badge },
        )) |hdr| {
            seq.appendSlice(state.allocator, hdr) catch {};
            uikitEscapeAppend(state.allocator, &seq, title);
            seq.appendSlice(state.allocator, ";text=") catch {};
            uikitEscapeAppend(state.allocator, &seq, sub_text);
            seq.appendSlice(state.allocator, ";clickable=0;anim=0\x1b\\") catch {};
        } else |_| {}

        var bar_buf: [160]u8 = undefined;
        if (std.fmt.bufPrint(
            &bar_buf,
            "\x1b]44600;set;id=hexe_dnd_prog_bar;role=progress;px=0;x={d};y={d};w={d};h=1;z=101;intent=primary;val={d};clickable=0;anim=0\x1b\\",
            .{ cx + 2, cy + ch - 2, bar_w, pct },
        )) |bseq| {
            seq.appendSlice(state.allocator, bseq) catch {};
        } else |_| {}

        var osc9_buf: [32]u8 = undefined;
        const osc9 = if (has_exact)
            std.fmt.bufPrint(&osc9_buf, "\x1b]9;4;1;{d}\x1b\\", .{pct}) catch ""
        else
            "\x1b]9;4;3;0\x1b\\";
        seq.appendSlice(state.allocator, osc9) catch {};

        if (seq.items.len > 0) core.compat.stdoutWriteAll(seq.items) catch {};
    } else {
        var bar_str: [10]u8 = undefined;
        const filled: usize = @min(@as(usize, 10), @as(usize, pct) / 10);
        for (0..10) |i| bar_str[i] = if (i < filled) '#' else '-';
        var nbuf: [160]u8 = undefined;
        const nmsg = std.fmt.bufPrint(&nbuf, "Copying {s} [{s}] {s}", .{ job.bname, bar_str, sub_text }) catch "Copying...";
        state.notifications.showFor(nmsg, 2000);
        state.needs_render = true;
    }
}

fn spawnJob(job: *const CopyJob) ?std.process.Child {
    if (job.make_parent_dir) {
        if (std.fs.path.dirname(job.dst_local)) |pdir| {
            var mk = std.process.spawn(core.compat.io(), .{
                .argv = &.{ "mkdir", "-p", "-m", "0700", "--", pdir },
                .stdin = .ignore,
                .stdout = .ignore,
                .stderr = .ignore,
            }) catch null;
            if (mk) |*c| _ = c.wait(core.compat.io()) catch {};
        }
    }

    var argv_buf: [8][]const u8 = undefined;
    const argv: []const []const u8 = if (job.is_local_cp) blk_l: {
        argv_buf[0] = "cp";
        argv_buf[1] = "-r";
        argv_buf[2] = "--";
        argv_buf[3] = job.src_spec;
        argv_buf[4] = job.dst_spec;
        break :blk_l argv_buf[0..5];
    } else blk_r: {
        const custom_cp: ?[]const u8 = if (std.c.getenv("HEXE_REMOTE_CP")) |p|
            (if (std.mem.span(p).len > 0) std.mem.span(p) else null)
        else
            null;
        const knot_bin: []const u8 = if (std.c.getenv("KNOT_BIN")) |p|
            (if (std.mem.span(p).len > 0) std.mem.span(p) else "knot")
        else
            "knot";

        if (custom_cp) |cbin| {
            argv_buf[0] = cbin;
            argv_buf[1] = job.scheme;
            argv_buf[2] = job.src_spec;
            argv_buf[3] = job.dst_spec;
            break :blk_r argv_buf[0..4];
        } else if (std.mem.eql(u8, job.scheme, "ssh") or std.mem.eql(u8, job.scheme, "sftp")) {
            argv_buf[0] = "scp";
            argv_buf[1] = "-r";
            argv_buf[2] = "--";
            argv_buf[3] = job.src_spec;
            argv_buf[4] = job.dst_spec;
            break :blk_r argv_buf[0..5];
        } else {
            argv_buf[0] = knot_bin;
            argv_buf[1] = "p";
            argv_buf[2] = "cp";
            argv_buf[3] = "-r";
            argv_buf[4] = "--json";
            argv_buf[5] = "--";
            argv_buf[6] = job.src_spec;
            argv_buf[7] = job.dst_spec;
            break :blk_r argv_buf[0..8];
        }
    };

    return std.process.spawn(core.compat.io(), .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .pipe,
    }) catch null;
}

fn drainStderrProgress(state: *State) bool {
    const xfer = &state.dnd_drop.active_xfer;
    const child = &(xfer.child orelse return false);
    const ef = child.stderr orelse return false;
    var updated = false;

    var pfds = [_]posix.pollfd{.{ .fd = ef.handle, .events = posix.POLL.IN, .revents = 0 }};
    var tmp: [2048]u8 = undefined;
    var rounds: usize = 0;
    while (rounds < 8) : (rounds += 1) {
        const ready = posix.poll(&pfds, 0) catch break;
        if (ready <= 0 or (pfds[0].revents & posix.POLL.IN) == 0) break;
        const n = std.os.linux.read(ef.handle, &tmp, tmp.len);
        if (std.os.linux.errno(n) != .SUCCESS or n == 0) break;
        xfer.stderr_buf.appendSlice(state.allocator, tmp[0..n]) catch break;
    }

    while (std.mem.indexOfScalar(u8, xfer.stderr_buf.items, '\n')) |nl| {
        const line = xfer.stderr_buf.items[0..nl];
        if (parseKnotProgressLine(line)) |sample| {
            xfer.done_bytes = sample.done;
            xfer.total_bytes = sample.total;
            updated = true;
        } else if (extractErrorReason(state.allocator, line)) |reason| {
            if (xfer.last_err.len > 0) state.allocator.free(xfer.last_err);
            xfer.last_err = reason;
        }
        const rem = xfer.stderr_buf.items.len - (nl + 1);
        if (rem > 0) {
            std.mem.copyForwards(u8, xfer.stderr_buf.items[0..rem], xfer.stderr_buf.items[nl + 1 ..]);
        }
        xfer.stderr_buf.items.len = rem;
    }
    return updated;
}

/// Poll in-flight async copy jobs, update progress slider, and finalize when done.
pub fn tick(state: *State) void {
    state.dnd_drop.pollReap();
    const xfer = &state.dnd_drop.active_xfer;
    if (!xfer.active) return;

    const now_ms = core.compat.milliTimestamp();
    if (xfer.child == null) {
        if (xfer.cur_idx >= xfer.jobs.items.len) {
            finishActiveTransfer(state);
            return;
        }
        xfer.done_bytes = 0;
        xfer.total_bytes = 0;
        xfer.stderr_buf.clearRetainingCapacity();
        xfer.started_ms = now_ms;
        if (spawnJob(&xfer.jobs.items[xfer.cur_idx])) |ch| {
            xfer.child = ch;
            renderProgressUi(state);
        } else {
            xfer.failed += 1;
            xfer.cur_idx += 1;
        }
        return;
    }

    const got_prog = drainStderrProgress(state);
    const child = &(xfer.child.?);
    var finished = false;
    var ok = false;

    if (child.id) |pid| {
        const wres = core.compat.waitpid(pid, posix.W.NOHANG);
        if (wres.pid != 0) {
            finished = true;
            ok = posix.W.IFEXITED(wres.status) and posix.W.EXITSTATUS(wres.status) == 0;
            child.id = null;
        } else if (now_ms - xfer.started_ms > XFER_TIMEOUT_MS) {
            _ = posix.kill(pid, posix.SIG.TERM) catch {};
            if (waitpidNonBlockStatus(pid) == .running) state.dnd_drop.queueReap(pid);
            child.id = null;
            finished = true;
            ok = false;
        }
    } else {
        finished = true;
    }

    if (finished) {
        _ = drainStderrProgress(state);
        if (xfer.stderr_buf.items.len > 0) {
            if (extractErrorReason(state.allocator, xfer.stderr_buf.items)) |reason| {
                if (xfer.last_err.len > 0) state.allocator.free(xfer.last_err);
                xfer.last_err = reason;
            }
            xfer.stderr_buf.clearRetainingCapacity();
        }
        if (child.stderr) |*ef| {
            ef.close(core.compat.io());
            child.stderr = null;
        }
        xfer.child = null;
        if (ok) {
            xfer.transferred += 1;
            const job = &xfer.jobs.items[xfer.cur_idx];
            if (state.allocator.dupe(u8, job.dst_local)) |dup| {
                xfer.resolved.append(state.allocator, dup) catch state.allocator.free(dup);
            } else |_| {}
        } else {
            xfer.failed += 1;
        }
        xfer.cur_idx += 1;
        if (xfer.cur_idx >= xfer.jobs.items.len) {
            finishActiveTransfer(state);
        } else {
            tick(state);
        }
        return;
    }

    if (got_prog or (now_ms - xfer.last_ui_ms >= 80)) {
        renderProgressUi(state);
    }
}

fn finishActiveTransfer(state: *State) void {
    clearProgressUi(state);
    const xfer = &state.dnd_drop.active_xfer;
    const transferred = xfer.transferred;
    const failed = xfer.failed;
    const last_bname: []const u8 = if (xfer.jobs.items.len > 0) xfer.jobs.items[xfer.jobs.items.len - 1].bname else "file";
    const dst_label = xfer.dst_label;

    var nbuf: [192]u8 = undefined;
    const msg = if (failed == 0 and transferred == 1)
        std.fmt.bufPrint(&nbuf, "copied {s} -> {s}", .{ last_bname, dst_label }) catch "copy complete"
    else if (failed == 0 and transferred > 1)
        std.fmt.bufPrint(&nbuf, "copied {d} items -> {s}", .{ transferred, dst_label }) catch "copy complete"
    else if (transferred == 0 and xfer.last_err.len > 0)
        std.fmt.bufPrint(&nbuf, "copy failed: {s}", .{xfer.last_err}) catch "copy failed"
    else if (transferred == 0)
        std.fmt.bufPrint(&nbuf, "copy failed ({d})", .{failed}) catch "copy failed"
    else
        std.fmt.bufPrint(&nbuf, "copied {d}, failed {d}", .{ transferred, failed }) catch "copy partial";
    state.notifications.showFor(msg, if (failed > 0) 5000 else 3000);
    state.needs_render = true;

    if (xfer.resolved.items.len > 0) {
        if (state.findPaneByUuid(xfer.pane_uuid)) |pane| {
            if (pane.vt.dnd_accepting) {
                var slices: std.ArrayList([]const u8) = .empty;
                defer slices.deinit(state.allocator);
                for (xfer.resolved.items) |r| slices.append(state.allocator, r) catch continue;
                if (pane.vt.dropPaths(slices.items, xfer.local_x, xfer.local_y) catch false) {
                    const replies = pane.vt.takePtyResponses();
                    if (replies.len > 0) {
                        defer pane.vt.allocator.free(replies);
                        state.writePaneInput(pane, replies);
                    }
                }
            }
        }
    }

    xfer.clearWithReap(state.allocator, &state.dnd_drop);
}

fn isLocalDir(path: []const u8) bool {
    if (path.len == 0 or path[0] != '/') return false;
    var dir = std.Io.Dir.cwd().openDir(core.compat.io(), path, .{}) catch return false;
    dir.close(core.compat.io());
    return true;
}

/// Queue async copy jobs with live progress UI, or deliver immediately when no copy is needed.
pub fn startAsyncDelivery(
    state: *State,
    pane: *Pane,
    paths: []const []const u8,
    local_x: u16,
    local_y: u16,
    copy_local_into_pwd: bool,
) bool {
    if (paths.len == 0) return false;

    clearProgressUi(state);
    state.dnd_drop.active_xfer.clearWithReap(state.allocator, &state.dnd_drop);

    var direct_owned: std.ArrayList([]u8) = .empty;
    defer {
        for (direct_owned.items) |s| state.allocator.free(s);
        direct_owned.deinit(state.allocator);
    }
    var direct_slices: std.ArrayList([]const u8) = .empty;
    defer direct_slices.deinit(state.allocator);

    const dst_ks = pane.knot_sessions.active();
    const dst_did: ?[]const u8 = if (dst_ks) |k| k.did else null;
    const dst_scheme: []const u8 = if (dst_ks) |k| k.scheme else "knot";
    const dst_label: []const u8 = if (dst_ks) |k| (if (k.peer.len > 0) k.peer else k.did) else "local";

    const xfer = &state.dnd_drop.active_xfer;
    xfer.pane_uuid = pane.uuid;
    xfer.local_x = local_x;
    xfer.local_y = local_y;
    xfer.dst_label = state.allocator.dupe(u8, dst_label) catch &.{};

    for (paths, 0..) |raw_p, idx| {
        var src_knot = core.knot_session.parseKnotUri(state.allocator, raw_p) catch null;
        defer if (src_knot) |*sk| sk.deinit(state.allocator);

        var decoded_file: ?[]u8 = null;
        defer if (decoded_file) |df| state.allocator.free(df);

        const src_did: ?[]const u8 = if (src_knot) |sk| sk.did else null;
        const src_scheme: []const u8 = if (src_knot) |sk| sk.scheme else dst_scheme;
        const src_path: []const u8 = if (src_knot) |sk| sk.path else blk_p: {
            if (std.mem.startsWith(u8, raw_p, "file://")) {
                if (decodeFileUriPath(state.allocator, raw_p)) |dp| {
                    decoded_file = dp;
                    break :blk_p dp;
                }
            }
            break :blk_p raw_p;
        };

        const route = core.knot_session.classifyRoute(src_did, dst_did);
        switch (route) {
            .local => {
                if (copy_local_into_pwd and !pane.vt.dnd_accepting) {
                    if (pane.vt.getPwd()) |pwd| {
                        if (isLocalDir(pwd) and !sameParentDir(src_path, pwd)) {
                            const bname = core.knot_session.sanitizeStagingName(src_path);
                            const sep: []const u8 = if (pwd[pwd.len - 1] == '/') "" else "/";
                            const dst_p = std.fmt.allocPrint(state.allocator, "{s}{s}{s}", .{ pwd, sep, bname }) catch continue;
                            appendCopyJob(state.allocator, xfer, true, false, "file", src_path, dst_p, dst_p, bname);
                            state.allocator.free(dst_p);
                            continue;
                        }
                    }
                }
                const dup = state.allocator.dupe(u8, src_path) catch continue;
                direct_owned.append(state.allocator, dup) catch {
                    state.allocator.free(dup);
                    continue;
                };
                direct_slices.append(state.allocator, dup) catch {};
            },
            .same_remote => {
                const dup = state.allocator.dupe(u8, src_path) catch continue;
                direct_owned.append(state.allocator, dup) catch {
                    state.allocator.free(dup);
                    continue;
                };
                direct_slices.append(state.allocator, dup) catch {};
            },
            .remote_to_local, .local_to_remote, .remote_to_remote => {
                const bname = core.knot_session.sanitizeStagingName(src_path);
                const ts = core.compat.milliTimestamp();
                const src_spec = if (src_did) |sd|
                    std.fmt.allocPrint(state.allocator, "{s}:{s}", .{ sd, src_path }) catch continue
                else
                    state.allocator.dupe(u8, src_path) catch continue;
                defer state.allocator.free(src_spec);

                const dst_local = if (route == .remote_to_local) blk_l: {
                    if (!pane.vt.dnd_accepting) {
                        if (pane.vt.getPwd()) |pwd| {
                            if (isLocalDir(pwd)) {
                                const sep: []const u8 = if (pwd[pwd.len - 1] == '/') "" else "/";
                                break :blk_l std.fmt.allocPrint(state.allocator, "{s}{s}{s}", .{ pwd, sep, bname }) catch continue;
                            }
                        }
                    }
                    const rt_base: []const u8 = if (std.c.getenv("XDG_RUNTIME_DIR")) |p|
                        std.mem.span(p)
                    else
                        "";
                    if (rt_base.len > 0) {
                        break :blk_l std.fmt.allocPrint(state.allocator, "{s}/remote-dnd/{d}_{d}/{s}", .{ rt_base, ts, idx, bname }) catch continue;
                    }
                    break :blk_l std.fmt.allocPrint(state.allocator, "/tmp/remote-dnd-{d}/{d}_{d}/{s}", .{ std.os.linux.getuid(), ts, idx, bname }) catch continue;
                } else blk_r: {
                    if (!pane.vt.dnd_accepting) {
                        if (pane.vt.getPwd()) |pwd| {
                            if (pwd.len > 0 and pwd[0] == '/') {
                                const sep: []const u8 = if (pwd[pwd.len - 1] == '/') "" else "/";
                                break :blk_r std.fmt.allocPrint(state.allocator, "{s}{s}{s}", .{ pwd, sep, bname }) catch continue;
                            }
                        }
                        if (dst_ks) |k| {
                            if (k.home.len > 0 and k.home[0] == '/') {
                                const sep: []const u8 = if (k.home[k.home.len - 1] == '/') "" else "/";
                                break :blk_r std.fmt.allocPrint(state.allocator, "{s}{s}{s}", .{ k.home, sep, bname }) catch continue;
                            }
                        }
                    }
                    break :blk_r std.fmt.allocPrint(state.allocator, "/tmp/remote-dnd/{d}_{d}/{s}", .{ ts, idx, bname }) catch continue;
                };
                defer state.allocator.free(dst_local);

                const dst_spec = if (dst_did) |dd|
                    std.fmt.allocPrint(state.allocator, "{s}:{s}", .{ dd, dst_local }) catch continue
                else
                    state.allocator.dupe(u8, dst_local) catch continue;
                defer state.allocator.free(dst_spec);

                const cp_scheme = if (src_did != null) src_scheme else dst_scheme;
                appendCopyJob(state.allocator, xfer, false, route == .remote_to_local, cp_scheme, src_spec, dst_spec, dst_local, bname);
            },
        }
    }

    if (xfer.jobs.items.len > 0) {
        for (direct_slices.items) |d| {
            if (state.allocator.dupe(u8, d)) |dup| {
                xfer.resolved.append(state.allocator, dup) catch state.allocator.free(dup);
            } else |_| {}
        }
        xfer.active = true;
        tick(state);
        return true;
    }

    xfer.clear(state.allocator);
    if (direct_slices.items.len == 0) return false;
    return deliverDirectPaths(state, pane, direct_slices.items, local_x, local_y, !copy_local_into_pwd);
}

fn appendCopyJob(
    allocator: std.mem.Allocator,
    xfer: *ActiveTransfer,
    is_local_cp: bool,
    make_parent_dir: bool,
    scheme: []const u8,
    src_spec: []const u8,
    dst_spec: []const u8,
    dst_local: []const u8,
    bname: []const u8,
) void {
    const s_dup = allocator.dupe(u8, scheme) catch return;
    errdefer allocator.free(s_dup);
    const src_dup = allocator.dupe(u8, src_spec) catch return;
    errdefer allocator.free(src_dup);
    const dst_dup = allocator.dupe(u8, dst_spec) catch return;
    errdefer allocator.free(dst_dup);
    const dl_dup = allocator.dupe(u8, dst_local) catch return;
    errdefer allocator.free(dl_dup);
    const bn_dup = allocator.dupe(u8, bname) catch return;
    errdefer allocator.free(bn_dup);

    xfer.jobs.append(allocator, .{
        .is_local_cp = is_local_cp,
        .make_parent_dir = make_parent_dir,
        .scheme = s_dup,
        .src_spec = src_dup,
        .dst_spec = dst_dup,
        .dst_local = dl_dup,
        .bname = bn_dup,
    }) catch {
        allocator.free(s_dup);
        allocator.free(src_dup);
        allocator.free(dst_dup);
        allocator.free(dl_dup);
        allocator.free(bn_dup);
    };
}

fn deliverDirectPaths(
    state: *State,
    pane: *Pane,
    paths: []const []const u8,
    local_x: u16,
    local_y: u16,
    allow_shell_paste: bool,
) bool {
    if (pane.vt.dropPaths(paths, local_x, local_y) catch false) {
        const replies = pane.vt.takePtyResponses();
        if (replies.len > 0) {
            defer pane.vt.allocator.free(replies);
            state.writePaneInput(pane, replies);
        }
        return true;
    }
    if (!allow_shell_paste) return true;

    var fallback: std.ArrayList(u8) = .empty;
    defer fallback.deinit(state.allocator);
    const bp = pane.vt.terminal.modes.get(.bracketed_paste);
    if (bp) fallback.appendSlice(state.allocator, "\x1b[200~") catch {};
    var emitted_any = false;
    for (paths) |p| {
        var has_ctrl = false;
        for (p) |ch| {
            if (ch < 0x20 or ch == 0x7f) {
                has_ctrl = true;
                break;
            }
        }
        if (has_ctrl) continue;
        if (emitted_any) fallback.append(state.allocator, ' ') catch break;
        emitted_any = true;
        var needs_quote = p.len == 0;
        for (p) |ch| {
            if (ch <= ' ' or ch == '\'' or ch == '"' or ch == '\\' or ch == '$' or ch == '`' or ch == ';' or ch == '&' or ch == '|' or ch == '(' or ch == ')' or ch == '<' or ch == '>' or ch == '*' or ch == '?') {
                needs_quote = true;
                break;
            }
        }
        if (!needs_quote) {
            fallback.appendSlice(state.allocator, p) catch break;
        } else {
            fallback.append(state.allocator, '\'') catch break;
            for (p) |ch| {
                if (ch == '\'') {
                    fallback.appendSlice(state.allocator, "'\\''") catch break;
                } else {
                    fallback.append(state.allocator, ch) catch break;
                }
            }
            fallback.append(state.allocator, '\'') catch break;
        }
    }
    if (!emitted_any) return false;
    if (bp) fallback.appendSlice(state.allocator, "\x1b[201~") catch {};
    state.writePaneInput(pane, fallback.items);
    return true;
}

/// Lua `ctx.drop_files` entrypoint.
pub fn deliverPathsToPane(
    state: *State,
    pane: *Pane,
    paths: []const []const u8,
    local_x: u16,
    local_y: u16,
    copy_local_into_pwd: bool,
) bool {
    return startAsyncDelivery(state, pane, paths, local_x, local_y, copy_local_into_pwd);
}

/// Parse newline-separated URI list items into owned strings.
pub fn parseUriListItems(
    allocator: std.mem.Allocator,
    raw: []const u8,
    owned: *std.ArrayList([]u8),
    out: *std.ArrayList([]const u8),
) void {
    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (std.mem.startsWith(u8, line, "file://")) {
            if (decodeFileUriPath(allocator, line)) |decoded| {
                owned.append(allocator, decoded) catch {
                    allocator.free(decoded);
                    continue;
                };
                out.append(allocator, decoded) catch {};
            }
            continue;
        }
        const dup = allocator.dupe(u8, line) catch continue;
        owned.append(allocator, dup) catch {
            allocator.free(dup);
            continue;
        };
        out.append(allocator, dup) catch {};
    }
}

/// Decode `file://[host]/path%20name` to `/path name`.
pub fn decodeFileUriPath(allocator: std.mem.Allocator, uri: []const u8) ?[]u8 {
    if (!std.mem.startsWith(u8, uri, "file://")) return null;
    const rest = uri["file://".len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
    const encoded = rest[slash..];
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var i: usize = 0;
    while (i < encoded.len) {
        if (encoded[i] == '%' and i + 2 < encoded.len) {
            const hi = hexVal(encoded[i + 1]) orelse return null;
            const lo = hexVal(encoded[i + 2]) orelse return null;
            const byte: u8 = (hi << 4) | lo;
            if (byte < 0x20 or byte == 0x7f) return null;
            out.append(allocator, byte) catch return null;
            i += 3;
        } else {
            if (encoded[i] < 0x20 or encoded[i] == 0x7f) return null;
            out.append(allocator, encoded[i]) catch return null;
            i += 1;
        }
    }
    if (out.items.len == 0 or out.items[0] != '/') {
        out.deinit(allocator);
        return null;
    }
    return out.toOwnedSlice(allocator) catch null;
}

fn hexVal(c: u8) ?u8 {
    if (c >= '0' and c <= '9') return c - '0';
    if (c >= 'a' and c <= 'f') return c - 'a' + 10;
    if (c >= 'A' and c <= 'F') return c - 'A' + 10;
    return null;
}

fn decodeBase64Alloc(allocator: std.mem.Allocator, src: []const u8) ![]u8 {
    var clean: std.ArrayList(u8) = .empty;
    defer clean.deinit(allocator);
    for (src) |c| {
        if (c == ' ' or c == '\t' or c == '\r' or c == '\n') continue;
        try clean.append(allocator, c);
    }
    const dec_len = try std.base64.standard.Decoder.calcSizeForSlice(clean.items);
    const buf = try allocator.alloc(u8, dec_len);
    errdefer allocator.free(buf);
    try std.base64.standard.Decoder.decode(buf, clean.items);
    return buf;
}

test "parseOsc72Body extracts kind, coordinates, more flag, and payload" {
    const ev = parseOsc72Body("t=M:x=14:y=6:X=120:Y=80;application/x-remote-uri-list text/uri-list");
    try std.testing.expectEqual(@as(u8, 'M'), ev.kind);
    try std.testing.expectEqual(@as(i32, 14), ev.x);
    try std.testing.expectEqual(@as(i32, 6), ev.y);
    try std.testing.expect(!ev.more);
    try std.testing.expectEqualStrings("application/x-remote-uri-list text/uri-list", ev.payload);

    const chunk = parseOsc72Body("t=r:x=1:m=1;aGVsbG8=");
    try std.testing.expectEqual(@as(u8, 'r'), chunk.kind);
    try std.testing.expect(chunk.more);
    try std.testing.expectEqualStrings("aGVsbG8=", chunk.payload);
}

test "selectBestMimeIndex prefers remote > knot > file URI lists" {
    try std.testing.expectEqual(@as(usize, 2), selectBestMimeIndex("text/uri-list application/x-remote-uri-list"));
    try std.testing.expectEqual(@as(usize, 2), selectBestMimeIndex("text/plain application/x-knot-uri-list text/uri-list"));
    try std.testing.expectEqual(@as(usize, 1), selectBestMimeIndex("text/uri-list text/plain"));
    try std.testing.expectEqual(@as(usize, 0), selectBestMimeIndex("text/plain image/png"));
    try std.testing.expectEqual(@as(usize, 1), selectBestMimeIndex(""));
}

test "parseUriListItems decodes file URIs and preserves knot URIs" {
    const alloc = std.testing.allocator;
    var owned: std.ArrayList([]u8) = .empty;
    defer {
        for (owned.items) |s| alloc.free(s);
        owned.deinit(alloc);
    }
    var out: std.ArrayList([]const u8) = .empty;
    defer out.deinit(alloc);

    const raw = "# comment\r\nfile://core/home/u/my%20file.txt\r\nknot://did:key:z6MkTron/home/u/a.md\r\n";
    parseUriListItems(alloc, raw, &owned, &out);
    try std.testing.expectEqual(@as(usize, 2), out.items.len);
    try std.testing.expectEqualStrings("/home/u/my file.txt", out.items[0]);
    try std.testing.expectEqualStrings("knot://did:key:z6MkTron/home/u/a.md", out.items[1]);
}

test "formatConfirmMessage, sameParentDir, parseKnotProgressLine, and formatBytes" {
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("Copy notes.md -> tron:/tmp?", formatConfirmMessage(&buf, "notes.md", 1, "tron:/tmp"));
    try std.testing.expectEqualStrings("Copy 3 items -> /home/u?", formatConfirmMessage(&buf, "a.txt", 3, "/home/u"));
    try std.testing.expect(sameParentDir("/home/u/a.txt", "/home/u"));
    try std.testing.expect(sameParentDir("/home/u/a.txt", "/home/u/"));
    try std.testing.expect(!sameParentDir("/home/u/a.txt", "/tmp"));

    const sample = parseKnotProgressLine("{\"done\":524288,\"total\":1048576,\"file\":\"video.mp4\"}").?;
    try std.testing.expectEqual(@as(u64, 524288), sample.done);
    try std.testing.expectEqual(@as(u64, 1048576), sample.total);
    try std.testing.expect(parseKnotProgressLine("{\"ok\":true}") == null);

    var b1: [32]u8 = undefined;
    try std.testing.expectEqualStrings("512 B", formatBytes(&b1, 512));
    try std.testing.expectEqualStrings("1.5 MB", formatBytes(&b1, 1536 * 1024));

    try std.testing.expectEqual(@as(u8, 15), indeterminateProgressPct(0));
    try std.testing.expect(indeterminateProgressPct(4000) > indeterminateProgressPct(1000));
    try std.testing.expect(indeterminateProgressPct(30000) >= indeterminateProgressPct(10000));
    try std.testing.expect(indeterminateProgressPct(120000) <= 90);

    const err_r = extractErrorReason(std.testing.allocator, "\x1b[31m✗\x1b[0m `knot p` failed: RemoteCpFailed\n").?;
    defer std.testing.allocator.free(err_r);
    try std.testing.expectEqualStrings("`knot p` failed: RemoteCpFailed", err_r);
    try std.testing.expect(extractErrorReason(std.testing.allocator, "{\"done\":1,\"total\":2}") == null);
    try std.testing.expect(extractErrorReason(std.testing.allocator, "  › run `knot -h`") == null);
}
