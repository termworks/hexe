//! Outer OSC 72 DnD receiver, pane-centered confirm dialog, and cross-host copy delivery.

const std = @import("std");
const core = @import("core");
const State = @import("state.zig").State;
const Pane = @import("pane.zig").Pane;
const loop_mouse = @import("loop_mouse.zig");

const MAX_PARTIAL_OSC_BYTES: usize = 16 * 1024;
const MAX_RX_PAYLOAD_BYTES: usize = 1024 * 1024;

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

pub const DndDropState = struct {
    allocator: std.mem.Allocator,
    partial_osc: std.ArrayList(u8) = .empty,
    rx_buf: std.ArrayList(u8) = .empty,
    drop_pending: bool = false,
    drop_x: u16 = 0,
    drop_y: u16 = 0,
    hover_pane_uuid: ?[32]u8 = null,
    pending_confirm: PendingConfirm = .{},

    pub fn init(allocator: std.mem.Allocator) DndDropState {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *DndDropState) void {
        self.partial_osc.deinit(self.allocator);
        self.rx_buf.deinit(self.allocator);
        self.pending_confirm.deinit(self.allocator);
    }

    pub fn resetDrop(self: *DndDropState) void {
        self.drop_pending = false;
        self.rx_buf.clearRetainingCapacity();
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

    if (std.mem.indexOf(u8, inp, prefix) == null) {
        if (combined) |c| {
            combined = null;
            return .{ .bytes = c, .owned = c };
        }
        return .{ .bytes = inp };
    }

    const out = state.allocator.alloc(u8, inp.len) catch return .{ .bytes = raw_inp };
    var out_i: usize = 0;
    var consumed_any = false;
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

fn handleOsc72Body(state: *State, body: []const u8) void {
    const ev = parseOsc72Body(body);
    switch (ev.kind) {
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
            if (!state.dnd_drop.drop_pending) return;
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
        return deliverPathsToPane(state, target_pane, items.items, local_x, local_y, true);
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
    _ = deliverPathsToPane(state, pane, slices.items, local_x, local_y, true);
    return true;
}

fn isLocalDir(path: []const u8) bool {
    if (path.len == 0 or path[0] != '/') return false;
    var dir = std.Io.Dir.cwd().openDir(core.compat.io(), path, .{}) catch return false;
    dir.close(core.compat.io());
    return true;
}

fn runLocalCopy(src_path: []const u8, dst_path: []const u8) bool {
    const argv = [_][]const u8{ "cp", "-r", "--", src_path, dst_path };
    var cp_proc = std.process.spawn(core.compat.io(), .{
        .argv = &argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return false;
    const term_res = cp_proc.wait(core.compat.io()) catch return false;
    return switch (term_res) {
        .exited => |code| code == 0,
        else => false,
    };
}

/// Resolve routes, copy files via knot/scp/cp, and deliver to `pane`.
pub fn deliverPathsToPane(
    state: *State,
    pane: *Pane,
    paths: []const []const u8,
    local_x: u16,
    local_y: u16,
    copy_local_into_pwd: bool,
) bool {
    if (paths.len == 0) return false;

    var resolved: std.ArrayList([]const u8) = .empty;
    defer resolved.deinit(state.allocator);
    var owned_resolved: std.ArrayList([]u8) = .empty;
    defer {
        for (owned_resolved.items) |s| state.allocator.free(s);
        owned_resolved.deinit(state.allocator);
    }

    const dst_ks = pane.knot_sessions.active();
    const dst_did: ?[]const u8 = if (dst_ks) |k| k.did else null;
    const dst_scheme: []const u8 = if (dst_ks) |k| k.scheme else "knot";
    const dst_label: []const u8 = if (dst_ks) |k| (if (k.peer.len > 0) k.peer else k.did) else "local";
    var transferred: usize = 0;
    var failed: usize = 0;
    var last_bname: []const u8 = "";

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
                            last_bname = bname;
                            const sep: []const u8 = if (pwd[pwd.len - 1] == '/') "" else "/";
                            const dst_p = std.fmt.allocPrint(state.allocator, "{s}{s}{s}", .{ pwd, sep, bname }) catch continue;
                            if (runLocalCopy(src_path, dst_p)) {
                                transferred += 1;
                                owned_resolved.append(state.allocator, dst_p) catch {
                                    state.allocator.free(dst_p);
                                    continue;
                                };
                                resolved.append(state.allocator, dst_p) catch {};
                            } else {
                                failed += 1;
                                state.allocator.free(dst_p);
                            }
                            continue;
                        }
                    }
                }
                const dup = state.allocator.dupe(u8, src_path) catch continue;
                owned_resolved.append(state.allocator, dup) catch {
                    state.allocator.free(dup);
                    continue;
                };
                resolved.append(state.allocator, dup) catch {};
            },
            .same_remote => {
                const dup = state.allocator.dupe(u8, src_path) catch continue;
                owned_resolved.append(state.allocator, dup) catch {
                    state.allocator.free(dup);
                    continue;
                };
                resolved.append(state.allocator, dup) catch {};
            },
            .remote_to_local, .local_to_remote, .remote_to_remote => {
                const bname = core.knot_session.sanitizeStagingName(src_path);
                last_bname = bname;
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
                    }
                    break :blk_r std.fmt.allocPrint(state.allocator, "/tmp/remote-dnd/{d}_{d}/{s}", .{ ts, idx, bname }) catch continue;
                };

                const dst_spec = if (dst_did) |dd|
                    std.fmt.allocPrint(state.allocator, "{s}:{s}", .{ dd, dst_local }) catch {
                        state.allocator.free(dst_local);
                        continue;
                    }
                else
                    state.allocator.dupe(u8, dst_local) catch {
                        state.allocator.free(dst_local);
                        continue;
                    };
                defer state.allocator.free(dst_spec);

                if (route == .remote_to_local) {
                    if (std.fs.path.dirname(dst_local)) |pdir| {
                        var mk = std.process.spawn(core.compat.io(), .{
                            .argv = &.{ "mkdir", "-p", "-m", "0700", "--", pdir },
                            .stdin = .ignore,
                            .stdout = .ignore,
                            .stderr = .ignore,
                        }) catch null;
                        if (mk) |*c| _ = c.wait(core.compat.io()) catch {};
                    }
                }

                const cp_scheme = if (src_did != null) src_scheme else dst_scheme;
                if (runRemoteCopy(cp_scheme, src_spec, dst_spec)) {
                    transferred += 1;
                    owned_resolved.append(state.allocator, dst_local) catch {
                        state.allocator.free(dst_local);
                        continue;
                    };
                    resolved.append(state.allocator, dst_local) catch {};
                } else {
                    failed += 1;
                    state.allocator.free(dst_local);
                }
            },
        }
    }

    if (transferred > 0 or failed > 0) {
        var nbuf: [160]u8 = undefined;
        const msg = if (failed == 0 and transferred == 1)
            std.fmt.bufPrint(&nbuf, "copied {s} -> {s}", .{ last_bname, dst_label }) catch "transfer complete"
        else if (failed == 0)
            std.fmt.bufPrint(&nbuf, "copied {d} items -> {s}", .{ transferred, dst_label }) catch "transfer complete"
        else if (transferred == 0)
            std.fmt.bufPrint(&nbuf, "transfer failed ({d})", .{failed}) catch "transfer failed"
        else
            std.fmt.bufPrint(&nbuf, "copied {d}, failed {d}", .{ transferred, failed }) catch "transfer partial";
        state.notifications.showFor(msg, 2800);
        state.needs_render = true;
    }

    if (resolved.items.len == 0) return false;

    if (pane.vt.dropPaths(resolved.items, local_x, local_y) catch false) {
        const replies = pane.vt.takePtyResponses();
        if (replies.len > 0) {
            defer pane.vt.allocator.free(replies);
            state.writePaneInput(pane, replies);
        }
        return true;
    }

    if (transferred > 0) return true;

    var fallback: std.ArrayList(u8) = .empty;
    defer fallback.deinit(state.allocator);
    const bp = pane.vt.terminal.modes.get(.bracketed_paste);
    if (bp) fallback.appendSlice(state.allocator, "\x1b[200~") catch {};
    var emitted_any = false;
    for (resolved.items) |p| {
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

fn runRemoteCopy(cp_scheme: []const u8, src_spec: []const u8, dst_spec: []const u8) bool {
    const custom_cp: ?[]const u8 = if (std.c.getenv("HEXE_REMOTE_CP")) |p|
        (if (std.mem.span(p).len > 0) std.mem.span(p) else null)
    else
        null;
    const knot_bin: []const u8 = if (std.c.getenv("KNOT_BIN")) |p|
        (if (std.mem.span(p).len > 0) std.mem.span(p) else "knot")
    else
        "knot";

    var argv_buf: [8][]const u8 = undefined;
    const argv: []const []const u8 = if (custom_cp) |cbin| blk_a: {
        argv_buf[0] = cbin;
        argv_buf[1] = cp_scheme;
        argv_buf[2] = src_spec;
        argv_buf[3] = dst_spec;
        break :blk_a argv_buf[0..4];
    } else if (std.mem.eql(u8, cp_scheme, "ssh") or std.mem.eql(u8, cp_scheme, "sftp")) blk_s: {
        argv_buf[0] = "scp";
        argv_buf[1] = "-r";
        argv_buf[2] = "--";
        argv_buf[3] = src_spec;
        argv_buf[4] = dst_spec;
        break :blk_s argv_buf[0..5];
    } else blk_k: {
        argv_buf[0] = knot_bin;
        argv_buf[1] = "p";
        argv_buf[2] = "cp";
        argv_buf[3] = "-r";
        argv_buf[4] = "--json";
        argv_buf[5] = "--";
        argv_buf[6] = src_spec;
        argv_buf[7] = dst_spec;
        break :blk_k argv_buf[0..8];
    };

    var cp_proc = std.process.spawn(core.compat.io(), .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return false;
    const term_res = cp_proc.wait(core.compat.io()) catch return false;
    return switch (term_res) {
        .exited => |code| code == 0,
        else => false,
    };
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

test "formatConfirmMessage and sameParentDir" {
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("Copy notes.md -> tron:/tmp?", formatConfirmMessage(&buf, "notes.md", 1, "tron:/tmp"));
    try std.testing.expectEqualStrings("Copy 3 items -> /home/u?", formatConfirmMessage(&buf, "a.txt", 3, "/home/u"));
    try std.testing.expect(sameParentDir("/home/u/a.txt", "/home/u"));
    try std.testing.expect(sameParentDir("/home/u/a.txt", "/home/u/"));
    try std.testing.expect(!sameParentDir("/home/u/a.txt", "/tmp"));
}
