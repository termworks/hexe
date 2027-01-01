const std = @import("std");
const core = @import("core");

const pane_mod = @import("pane.zig");
const Pane = pane_mod.Pane;
const pane_respond = @import("pane_respond.zig");
const host_colors = @import("host_colors.zig");

var shared_outer_ext_caps: core.outer_caps.OuterExtOscCaps = .{};
var shared_drag_out_pane_uuid: ?[32]u8 = null;
var shared_outer_remote_session_pushed: bool = false;

pub fn setOuterExtCaps(caps: core.outer_caps.OuterExtOscCaps) void {
    shared_outer_ext_caps = caps;
}

pub fn activeDragOutPaneUuid() ?[32]u8 {
    return shared_drag_out_pane_uuid;
}

pub fn setDragOutPaneUuid(uuid: ?[32]u8) void {
    shared_drag_out_pane_uuid = uuid;
}

pub fn syncOuterRemoteSession(pane: *const Pane, allocator: std.mem.Allocator) void {
    if (!shared_outer_ext_caps.has_44401) return;
    const has_active = pane.knot_sessions.active() != null;
    if (!has_active and !shared_outer_remote_session_pushed) return;
    if (pane.knot_sessions.formatOscReplace(allocator)) |kosc| {
        defer allocator.free(kosc);
        core.compat.stdoutWriteAll(kosc) catch {};
        shared_outer_remote_session_pushed = has_active;
    } else |_| {}
}

pub fn clearOuterRemoteSession() void {
    if (!shared_outer_ext_caps.has_44401 or !shared_outer_remote_session_pushed) return;
    core.compat.stdoutWriteAll("\x1b]44401;event;remote.session;{\"active\":false,\"replace\":true}\x1b\\") catch {};
    shared_outer_remote_session_pushed = false;
}

fn writeResponse(self: *Pane, data: []const u8, comptime context: []const u8) void {
    self.write(data) catch |err| {
        core.logging.logError("terminal", context, err);
    };
}

fn processVtOutput(self: *Pane, data: []const u8, pre_x: u16, pre_y: u16) void {
    if (canSkipControlScanners(self, data)) {
        updateEscTail(self, data);
        return;
    }

    handleCsiQueries(self, data);

    const tail = self.esc_tail[0..self.esc_tail_len];
    if (containsClearSeq(tail, data)) {
        self.did_clear = true;
    }
    if (!self.backlog_replaying and !self.vt.inAltScreen() and containsFullClearSeq(tail, data)) {
        self.did_full_clear = true;
        self.clear_cursor_x = pre_x;
        self.clear_cursor_y = pre_y;
    }

    updateEscTail(self, data);
}

fn feedVtOutput(self: *Pane, data: []const u8, pre_x: u16, pre_y: u16) void {
    if (self.pane_layers.captureOverlayBytes(data, self.vt.inAltScreen())) {
        return;
    }
    // A stretch line ends with its row, even when the program never says `end`.
    if (self.vt.stretch.in_line) {
        if (std.mem.indexOfAny(u8, data, "\n\x0b\x0c")) |i| {
            feedVtSegments(self, data[0..i], pre_x, pre_y);
            self.vt.stretchEnd();
            feedVtSegments(self, data[i..], pre_x, pre_y);
            return;
        }
    }
    feedVtSegments(self, data, pre_x, pre_y);
}

fn feedVtSegments(self: *Pane, data: []const u8, pre_x: u16, pre_y: u16) void {
    if (data.len == 0) return;
    const prev_focus_ev = self.vt.terminal.modes.get(.focus_event);
    self.vt.feed(data) catch |err| {
        core.logging.logError("terminal", "pane VT feed failed", err);
        return;
    };
    if (!prev_focus_ev and self.vt.terminal.modes.get(.focus_event) and !self.backlog_replaying) {
        self.focus_sync_needed = true;
    }
    processVtOutput(self, data, pre_x, pre_y);
    sendPtyResponses(self);
}

/// Drain PTY responses (DECRQM, DSR, DECRQSS, XTGETTCAP, XTVERSION, XTWINOPS,
/// Kitty keyboard/graphics) and OSC 5522 clipboard writes produced by Ghostty's
/// TerminalStream. Suppresses writes back to the PTY during backlog replay.
fn sendPtyResponses(self: *Pane) void {
    const replies = self.vt.takePtyResponses();
    if (replies.len > 0) {
        defer self.vt.allocator.free(replies);
        if (!self.backlog_replaying) {
            writeResponse(self, replies, "failed to write Ghostty VT response to pane");
        }
    }
    const clip = self.vt.takeClipboardWrites();
    if (clip.len > 0) {
        defer self.vt.allocator.free(clip);
        if (!self.backlog_replaying) {
            core.compat.stdoutWriteAll(clip) catch |err| {
                core.logging.logError("terminal", "failed to forward clipboard write to host terminal", err);
            };
        }
    }
}

/// Split `data` into OSC sequences and everything else, feeding the rest to the
/// VT in order.
///
/// The C1 form of OSC (a bare 0x9d) is deliberately NOT recognised here. 0x9d is
/// also a UTF-8 continuation byte: it is the second byte of U+276F `❯`, and of
/// every codepoint in U+2740..U+277F. Treating it as an introducer swallows the
/// rest of the stream into an OSC that never terminates — a shell prompt or TUI
/// using `❯` loses everything printed after it. C1 controls are unreachable in a
/// UTF-8 stream, which is why the VT parser does not honour them either.
pub fn feedOutput(self: *Pane, data: []const u8) void {
    if (data.len > 0 and !self.backlog_replaying) {
        self.last_output_ms = core.compat.milliTimestamp();
    }
    const pre = self.vt.getCursor();
    const ESC: u8 = 0x1b;

    var plain_start: usize = 0;
    var i: usize = 0;
    while (i < data.len) {
        const b = data[i];

        if (self.osc_in_progress) {
            appendOscByte(self, b);
            i += 1;
            plain_start = i;
            continue;
        }

        if (self.osc_pending_esc) {
            self.osc_pending_esc = false;
            if (b == ']') {
                beginOsc(self, false);
                i += 1;
                plain_start = i;
                continue;
            }
            feedVtOutput(self, "\x1b", pre.x, pre.y);
            plain_start = i;
            continue;
        }

        if (b == ESC) {
            feedVtOutput(self, data[plain_start..i], pre.x, pre.y);
            self.osc_pending_esc = true;
            i += 1;
            plain_start = i;
            continue;
        }

        i += 1;
    }

    if (!self.osc_in_progress and !self.osc_pending_esc) {
        feedVtOutput(self, data[plain_start..], pre.x, pre.y);
    }
}

fn canSkipControlScanners(self: *const Pane, data: []const u8) bool {
    if (data.len == 0) return true;
    if (self.csi_query_state != .idle) return false;
    if (self.osc_in_progress or self.osc_pending_esc or self.osc_prev_esc) return false;
    if (std.mem.indexOfScalar(u8, self.esc_tail[0..self.esc_tail_len], 0x1b) != null) return false;

    return std.mem.indexOfAny(u8, data, &.{ 0x1b, 0x0c }) == null;
}

fn updateEscTail(self: *Pane, data: []const u8) void {
    const take: usize = @min(@as(usize, 3), data.len);
    if (take == 0) return;
    @memcpy(self.esc_tail[0..take], data[data.len - take .. data.len]);
    self.esc_tail_len = @intCast(take);
}

fn handleCsiQueries(self: *Pane, data: []const u8) void {
    scanCsi(self, data, self, handleCsiQueryFinal);
}

fn scanCsi(scanner: anytype, data: []const u8, context: anytype, comptime on_final: anytype) void {
    const ESC: u8 = 0x1b;

    for (data) |b| {
        switch (scanner.csi_query_state) {
            .idle => {
                if (b == ESC) scanner.csi_query_state = .esc;
            },
            .esc => {
                if (b == '[') {
                    scanner.csi_query_state = .csi;
                    scanner.csi_query_len = 0;
                } else {
                    scanner.csi_query_state = .idle;
                }
            },
            .csi => {
                if (b >= 0x40 and b <= 0x7e) {
                    on_final(context, b, scanner.csi_query_buf[0..scanner.csi_query_len]);
                    scanner.csi_query_state = .idle;
                    scanner.csi_query_len = 0;
                } else if (scanner.csi_query_len < scanner.csi_query_buf.len) {
                    scanner.csi_query_buf[scanner.csi_query_len] = b;
                    scanner.csi_query_len += 1;
                } else {
                    scanner.csi_query_state = .idle;
                    scanner.csi_query_len = 0;
                }
            },
        }
    }
}

/// Handle only the two CSI queries Ghostty's TerminalStream intentionally
/// leaves to the embedder: hexe's prompt anchor (`CSI ? 1440 n`) and host
/// device-attribute passthrough (`CSI c` / `CSI 0 c` / `CSI > c`).
fn handleCsiQueryFinal(self: *Pane, final: u8, params: []const u8) void {
    if (final == 'n' and std.mem.eql(u8, params, "?1440")) {
        var reply_buf: [128]u8 = undefined;
        switch (pane_respond.csiDisposition(&self.vt, final, params, &reply_buf)) {
            .reply => |reply| {
                if (!self.backlog_replaying) {
                    writeResponse(self, reply, "local CSI response write failed");
                }
            },
            else => {},
        }
        return;
    }

    if (final != 'c') return;
    if (!(params.len == 0 or std.mem.eql(u8, params, "0") or params[0] == '>')) return;
    if (self.backlog_replaying) return;

    var seq_buf: [80]u8 = undefined;
    var n: usize = 0;
    seq_buf[n] = 0x1b;
    n += 1;
    seq_buf[n] = '[';
    n += 1;
    if (params.len > 0) {
        @memcpy(seq_buf[n .. n + params.len], params);
        n += params.len;
    }
    seq_buf[n] = final;
    n += 1;

    self.csi_expected_responses +|= 1;
    core.compat.stdoutWriteAll(seq_buf[0..n]) catch |err| {
        core.logging.logError("terminal", "forward CSI query to terminal stdout", err);
    };
}

fn beginOsc(self: *Pane, c1: bool) void {
    self.osc_in_progress = true;
    self.osc_prev_esc = false;
    self.osc_discarding = false;
    self.osc_buf.clearRetainingCapacity();
    self.osc_buf.append(self.allocator, if (c1) 0x9d else 0x1b) catch {
        self.osc_discarding = true;
        return;
    };
    if (!c1) {
        self.osc_buf.append(self.allocator, ']') catch {
            self.osc_discarding = true;
            self.osc_buf.clearRetainingCapacity();
        };
    }
}

/// Controls that cannot occur inside an OSC string. Their arrival means the
/// emitter never finished the sequence — a program that died mid-write, or a
/// `printf` missing its terminator.
fn abortsOsc(b: u8) bool {
    return switch (b) {
        0x18, 0x1a, 0x0a, 0x0d => true,
        else => false,
    };
}

/// Leave capture without interpreting what was collected.
///
/// Capture diverts every byte away from the VT, so staying in it after a
/// sequence that can no longer terminate blinds the pane for the rest of its
/// life: the prompt, all output, everything. Real terminals abandon the OSC
/// instead, and so does this.
fn abandonOsc(self: *Pane) void {
    self.osc_in_progress = false;
    self.osc_pending_esc = false;
    self.osc_prev_esc = false;
    self.osc_discarding = false;
    self.osc_buf.clearRetainingCapacity();
}

fn appendOscByte(self: *Pane, b: u8) void {
    if (abortsOsc(b)) {
        abandonOsc(self);
        const cur = self.vt.getCursor();
        feedVtOutput(self, &[_]u8{b}, cur.x, cur.y);
        return;
    }

    // BEL or ESC \ only. 0x9c (C1 ST) is a UTF-8 continuation byte — accepting
    // it truncates any OSC whose payload carries non-ASCII text, such as a
    // title or a hyperlink URI containing U+2700..U+273F.
    const done = b == 0x07 or (self.osc_prev_esc and b == '\\');
    self.osc_prev_esc = b == 0x1b;

    if (!self.osc_discarding) {
        self.osc_buf.append(self.allocator, b) catch {
            self.osc_discarding = true;
            self.osc_buf.clearRetainingCapacity();
        };
        if (self.osc_buf.items.len > core.constants.Sizes.max_clipboard_osc_bytes) {
            // Keep consuming, without keeping. Leaving capture here would spill
            // the rest of the payload onto the screen as text; the abort rule
            // above is what guarantees this cannot last forever.
            self.osc_discarding = true;
            self.osc_buf.clearRetainingCapacity();
        }
    }

    if (done) finishOsc(self);
}

fn finishOsc(self: *Pane) void {
    self.osc_in_progress = false;
    self.osc_pending_esc = false;
    self.osc_prev_esc = false;
    defer {
        self.osc_discarding = false;
        self.osc_buf.clearRetainingCapacity();
    }
    if (self.osc_discarding) return;

    const cur = self.vt.getCursor();
    const code = parseOscCode(self.osc_buf.items) orelse {
        feedVtOutput(self, self.osc_buf.items, cur.x, cur.y);
        return;
    };
    if (code == 44000) {
        consumeCapsOsc(self, self.osc_buf.items);
        return;
    }
    if (code >= 44200 and code <= 44205) {
        consumeLayerOsc(self, code, self.osc_buf.items);
        return;
    }
    if (self.pane_layers.isCapturingOverlay(self.vt.inAltScreen())) {
        _ = self.pane_layers.captureOverlayBytes(self.osc_buf.items, self.vt.inAltScreen());
        return;
    }
    if (code == 44104) {
        consumeSliceOsc(self, self.osc_buf.items);
        return;
    }
    if (code == 44300) {
        consumeCanvasOsc(self, self.osc_buf.items);
        return;
    }
    if (code == 44600) {
        consumeUiKitOsc(self, self.osc_buf.items);
        return;
    }
    if (code == self.vt.ns_table.osc) {
        consumePaletteOsc(self, self.osc_buf.items);
        return;
    }
    if (code == core.blend.OSC) {
        consumeBlendOsc(self, self.osc_buf.items);
        return;
    }
    if (code == core.stretch.OSC) {
        consumeStretchOsc(self, self.osc_buf.items);
        return;
    }
    if (code == core.sized_text.OSC) {
        if (oscParams(self.osc_buf.items)) |params| {
            if (core.sized_text.parse(params)) |entry| {
                self.vt.printSizedText(entry);
                self.vt_gen +%= 1;
            }
        }
        return;
    }
    if (code == core.pane_status.OSC) {
        consumeStatusOsc(self, self.osc_buf.items);
        return;
    }
    if (code == core.pane_events.OSC) {
        consumeEventOsc(self, self.osc_buf.items);
        return;
    }
    if (code == 7501) {
        consumeProgramStatusOsc(self, self.osc_buf.items);
        return;
    }
    if (isConsumedOscCode(code)) {
        consumeOsc(self, self.osc_buf.items);
        return;
    }
    if (code == 7) {
        feedVtOutput(self, self.osc_buf.items, cur.x, cur.y);
        return;
    }
    if (code == 72) {
        const k72 = osc72Kind(self.osc_buf.items);
        if (k72 == 'o' or k72 == 'p' or k72 == 'P' or k72 == 'e' or k72 == 'E' or k72 == 'k') {
            if (self.backlog_replaying or !self.focused) return;
            if (k72 == 'o' or k72 == 'p' or k72 == 'P') {
                shared_drag_out_pane_uuid = self.uuid;
            } else if (shared_drag_out_pane_uuid) |du| {
                if (std.mem.eql(u8, &du, &self.uuid)) shared_drag_out_pane_uuid = null;
            }
            if (k72 == 'o') syncOuterRemoteSession(self, self.allocator);
            core.compat.stdoutWriteAll(self.osc_buf.items) catch |err| {
                core.logging.logError("terminal", "forward OSC 72 drag sequence to terminal stdout", err);
            };
            return;
        }
        feedVtOutput(self, self.osc_buf.items, cur.x, cur.y);
        return;
    }
    if ((code == 0 or code == 1 or code == 2) and !self.focused) {
        feedVtOutput(self, self.osc_buf.items, cur.x, cur.y);
        return;
    }
    if (!shouldPassthroughOsc(self.osc_buf.items)) {
        feedVtOutput(self, self.osc_buf.items, cur.x, cur.y);
        return;
    }

    if (isOscQuery(self.osc_buf.items)) {
        if (handleOscQuery(self, code)) return;
        const registered = if (parseHostColorQuery(self.osc_buf.items)) |key| self.queueHostColorQuery(key) else false;
        // The frontend answers a registered one, from its cache or by asking the host itself.
        // Forwarding here as well would ask twice and answer the pane twice.
        if (registered) return;
        self.osc_expected_responses +|= 1;
    }
    if (hostColorInvalidation(self.osc_buf.items, code)) |invalidation| self.host_color_invalidation.merge(invalidation);
    core.compat.stdoutWriteAll(self.osc_buf.items) catch |err| {
        core.logging.logError("terminal", "forward OSC sequence to terminal stdout", err);
    };
}

const HEXE_EXT_OSC_SPEC = "44000:1,44100:1,44101:1,44102:1,44400:1,44401:1";

/// OSC 44000 — capability discovery aligned with term's TERM_EXT_OSC table.
fn consumeCapsOsc(self: *Pane, seq: []const u8) void {
    if (core.outer_caps.OuterExtOscCaps.isDisabled()) return;
    const params = oscParams(seq) orelse return;
    const trimmed = std.mem.trim(u8, params, " \t");
    if (trimmed.len == 0 or std.ascii.eqlIgnoreCase(trimmed, "ask") or std.ascii.eqlIgnoreCase(trimmed, "have") or std.mem.eql(u8, trimmed, "?")) {
        const use_bel = seq.len > 0 and seq[seq.len - 1] == 0x07;
        var spec_buf: [256]u8 = undefined;
        const spec = shared_outer_ext_caps.childExtOscSpec(&spec_buf);
        var reply_buf: [288]u8 = undefined;
        const term = if (use_bel) "\x07" else "\x1b\\";
        const reply = std.fmt.bufPrint(&reply_buf, "\x1b]44000;have;{s}{s}", .{ spec, term }) catch return;
        writeResponse(self, reply, "OSC 44000 capability response write failed");
    }
}

fn paneScrollbackRows(self: *Pane) i64 {
    const screen = self.vt.terminal.screens.active;
    const total: i64 = @intCast(screen.pages.total_rows);
    const active: i64 = @intCast(screen.pages.rows);
    return @max(@as(i64, 0), total - active);
}

fn consumeLayerOsc(self: *Pane, code: u32, seq: []const u8) void {
    const params = oscParams(seq) orelse return;
    const in_alt = self.vt.inAltScreen();
    if (code == 44200) {
        const cur = self.vt.getCursor();
        const sb = paneScrollbackRows(self);
        switch (self.pane_layers.applyOsc44200(params, in_alt, cur.x, cur.y, sb, self.width, self.height)) {
            .none => {},
            .ask => {
                if (shared_outer_ext_caps.has_44200) {
                    const use_bel = seq.len > 0 and seq[seq.len - 1] == 0x07;
                    const reply = if (shared_outer_ext_caps.has_stack_ctx)
                        (if (use_bel)
                            "\x1b]44200;have;1;max=127,z,name,parent,iso-stack,overlay-cells,plane,panel-blur,cur,panel-grad\x07"
                        else
                            "\x1b]44200;have;1;max=127,z,name,parent,iso-stack,overlay-cells,plane,panel-blur,cur,panel-grad\x1b\\")
                    else
                        (if (use_bel)
                            "\x1b]44200;have;1;max=63,z,name,parent,panel-blur,cur,panel-grad\x07"
                        else
                            "\x1b]44200;have;1;max=63,z,name,parent,panel-blur,cur,panel-grad\x1b\\");
                    writeResponse(self, reply, "OSC 44200 capability response write failed");
                }
            },
            .allocated => |alloc| {
                const use_bel = seq.len > 0 and seq[seq.len - 1] == 0x07;
                const term = if (use_bel) "\x07" else "\x1b\\";
                var rbuf: [96]u8 = undefined;
                const reply = std.fmt.bufPrint(&rbuf, "\x1b]44200;alloc;id={d};name={s}{s}", .{
                    alloc.id,
                    alloc.name.slice(),
                    term,
                }) catch return;
                writeResponse(self, reply, "OSC 44200 alloc response write failed");
            },
        }
    } else if (code == 44201) {
        self.pane_layers.applyOsc44201(params, in_alt);
    } else if (code == 44205) {
        self.pane_layers.applyOsc44205(params, in_alt);
    }
}

fn consumeSliceOsc(self: *Pane, seq: []const u8) void {
    const params = oscParams(seq) orelse return;
    const cur = self.vt.getCursor();
    switch (self.pane_layers.applyOsc44104(params, self.vt.inAltScreen(), cur.y, self.width, self.height)) {
        .none => {},
        .ask => {
            if (shared_outer_ext_caps.has_44104) {
                const use_bel = seq.len > 0 and seq[seq.len - 1] == 0x07;
                const reply = if (use_bel)
                    "\x1b]44104;have;1;top,bottom,mid,split,h,bg,a,layer\x07"
                else
                    "\x1b]44104;have;1;top,bottom,mid,split,h,bg,a,layer\x1b\\";
                writeResponse(self, reply, "OSC 44104 capability response write failed");
            }
        },
    }
}

fn consumeCanvasOsc(self: *Pane, seq: []const u8) void {
    const params = oscParams(seq) orelse return;
    self.pane_layers.applyOsc44300(params, self.vt.inAltScreen());
}

fn consumeUiKitOsc(self: *Pane, seq: []const u8) void {
    const params = oscParams(seq) orelse return;
    const trimmed = std.mem.trim(u8, params, " \t");
    if (std.ascii.eqlIgnoreCase(trimmed, "ask") or std.mem.eql(u8, trimmed, "?")) {
        if (shared_outer_ext_caps.has_44600) {
            const use_bel = seq.len > 0 and seq[seq.len - 1] == 0x07;
            const term = if (use_bel) "\x07" else "\x1b\\";
            var rbuf: [128]u8 = undefined;
            const reply = std.fmt.bufPrint(&rbuf, "\x1b]{s}{s}", .{ shared_outer_ext_caps.uikitHaveBody(), term }) catch return;
            writeResponse(self, reply, "OSC 44600 capability response write failed");
        }
        return;
    }
    if (self.pane_layers.applyOsc44600(params, self.vt.inAltScreen())) {
        return;
    }
    const verb = std.mem.trim(u8, if (std.mem.indexOfScalar(u8, trimmed, ';')) |s| trimmed[0..s] else trimmed, " \t");
    if (std.ascii.eqlIgnoreCase(verb, "clear") or std.ascii.eqlIgnoreCase(verb, "reset")) return;
    if (shared_outer_ext_caps.has_44600) {
        core.compat.stdoutWriteAll(seq) catch {};
    }
}

/// OSC 44100 — palette namespaces (PLAN.md §6).
///
/// Handled here rather than in the Consumer because it mutates the pane's
/// namespace table instead of producing a notification, and a `set` carries up
/// to 32 entries that are not worth copying through an Action.
fn consumePaletteOsc(self: *Pane, seq: []const u8) void {
    const params = oscParams(seq) orelse return;
    switch (core.palette.applyOsc(&self.vt.ns_table, params)) {
        .ignore => {},
        .changed => {
            // Selection changed: from here on, cells carry the new namespace.
            self.vt.syncNamespaceStyle();
            self.vt.invalidateRenderState();
            self.palette_dirty = true;
        },
        .have => |reply| {
            var buf: [64]u8 = undefined;
            const text = std.fmt.bufPrint(&buf, "\x1b]{d};have;{d};{d}\x1b\\", .{
                self.vt.ns_table.osc, reply.osc, reply.free,
            }) catch return;
            writeResponse(self, text, "OSC 44100 capability response write failed");
        },
    }
}

fn consumeBlendOsc(self: *Pane, seq: []const u8) void {
    const params = oscParams(seq) orelse return;
    switch (self.vt.blend_state.apply(params)) {
        .ignore => {},
        .changed => {
            self.vt.syncBlendStyle();
            self.vt.invalidateRenderState();
        },
        .have => {
            writeResponse(self, "\x1b]44101;have;1;fg\x1b\\", "OSC 44101 capability response write failed");
        },
        .refresh => self.host_color_refresh_requested = true,
    }
}

/// OSC 44102 — stretch lines (docs/stretch.md).
fn consumeStretchOsc(self: *Pane, seq: []const u8) void {
    const params = oscParams(seq) orelse return;
    switch (self.vt.stretch.apply(params)) {
        .ignore => {},
        .have => writeResponse(self, "\x1b]44102;have;1\x1b\\", "OSC 44102 capability response write failed"),
        .begin => self.vt.stretchBegin(),
        .end => self.vt.stretchEnd(),
        .fill => |id| self.vt.printStretchFill(id),
    }
}

/// OSC 44400 — per-pane lifecycle status (`idle`, `working`, `blocked`, `done`).
fn consumeStatusOsc(self: *Pane, seq: []const u8) void {
    const params = oscParams(seq) orelse return;
    switch (self.status_state.applyOsc(params, self.focused, core.compat.milliTimestamp())) {
        .ignore => {},
        .have => writeResponse(self, "\x1b]44400;have;1\x1b\\", "OSC 44400 capability response write failed"),
        .changed => {
            self.status_changed = true;
        },
    }
}

fn osc72Kind(seq: []const u8) u8 {
    const params = oscParams(seq) orelse return 0;
    const meta = if (std.mem.indexOfScalar(u8, params, ';')) |sep| params[0..sep] else params;
    var it = std.mem.splitScalar(u8, meta, ':');
    while (it.next()) |tok| {
        if (tok.len == 3 and tok[0] == 't' and tok[1] == '=') return tok[2];
    }
    return 0;
}

/// OSC 44401 — extensible pane events forwarded to external overlay renderers (e.g. pixy spark).
fn consumeEventOsc(self: *Pane, seq: []const u8) void {
    const params = oscParams(seq) orelse return;
    switch (core.pane_events.parseOsc(params)) {
        .ignore => {},
        .have => writeResponse(self, "\x1b]44401;have;1\x1b\\", "OSC 44401 capability response write failed"),
        .event => |ev| {
            if (self.backlog_replaying) return;
            if (std.mem.eql(u8, ev.topic, "remote.session") or std.mem.eql(u8, ev.topic, "knot.session")) {
                if (self.knot_sessions.applyEvent(self.allocator, ev.payload) and self.focused) {
                    syncOuterRemoteSession(self, self.allocator);
                }
            }
            if (self.osc_events.items.len >= 32) {
                var dropped = self.osc_events.orderedRemove(0);
                dropped.deinit(self.allocator);
            }
            const topic = self.allocator.dupe(u8, ev.topic) catch return;
            const payload = self.allocator.dupe(u8, ev.payload) catch {
                self.allocator.free(topic);
                return;
            };
            const cur = self.vt.getCursor();
            self.osc_events.append(self.allocator, .{
                .topic = topic,
                .payload = payload,
                .cursor_x = cur.x,
                .cursor_y = cur.y,
                .alt_screen = self.vt.inAltScreen(),
            }) catch {
                self.allocator.free(topic);
                self.allocator.free(payload);
            };
        },
    }
}

/// OSC 7501 — Program Status Protocol (parsed via libghostty-vt).
fn consumeProgramStatusOsc(self: *Pane, seq: []const u8) void {
    const start: usize = if (std.mem.startsWith(u8, seq, "\x1b]")) 2 else if (seq.len > 0 and seq[0] == 0x9d) 1 else return;
    var end = seq.len;
    var term_byte: ?u8 = null;
    if (end > start and seq[end - 1] == 0x07) {
        end -= 1;
        term_byte = 0x07;
    } else if (end > start and seq[end - 1] == 0x9c) {
        end -= 1;
        term_byte = 0x1b;
    } else if (end >= start + 2 and seq[end - 2] == 0x1b and seq[end - 1] == '\\') {
        end -= 2;
        term_byte = 0x1b;
    } else return;

    var parser = core.vt.ghostty.osc.Parser.init(self.allocator);
    defer parser.deinit();
    parser.nextSlice(seq[start..end]);
    const cmd = parser.end(term_byte) orelse return;
    const ps = switch (cmd.*) {
        .program_status => |v| v,
        else => return,
    };

    switch (ps) {
        .query => |term| {
            const reply = switch (term) {
                .bel => "\x1b]7501;" ++ core.vt.ghostty.osc.program_status.query_reply ++ "\x07",
                .st => "\x1b]7501;" ++ core.vt.ghostty.osc.program_status.query_reply ++ "\x1b\\",
            };
            writeResponse(self, reply, "OSC 7501 capability response write failed");
        },
        .report => |rep| {
            const now_ms = core.compat.milliTimestamp();
            if (rep.state == .clear) {
                if (self.status_state.clear(now_ms)) self.status_changed = true;
                return;
            }
            const next: core.pane_status.Status = switch (rep.state) {
                .idle => .idle,
                .working => .working,
                .done => .done,
                .blocked, .@"error" => .blocked,
                .clear => unreachable,
            };
            const note = rep.readOption(.msg) orelse rep.readOption(.title);
            if (self.status_state.set(next, note, self.focused, now_ms)) {
                self.status_changed = true;
            }
        },
    }
}

/// Everything after the OSC number and its `;`, with the introducer and the
/// terminator stripped.
fn oscParams(seq: []const u8) ?[]const u8 {
    var start: usize = 0;
    if (std.mem.startsWith(u8, seq, "\x1b]")) {
        start = 2;
    } else if (seq.len > 0 and seq[0] == 0x9d) {
        start = 1;
    } else return null;

    var end = seq.len;
    if (end > start and (seq[end - 1] == 0x07 or seq[end - 1] == 0x9c)) {
        end -= 1;
    } else if (end >= start + 2 and seq[end - 2] == 0x1b and seq[end - 1] == '\\') {
        end -= 2;
    } else return null;

    const body = seq[start..end];
    const semi = std.mem.indexOfScalar(u8, body, ';') orelse return body[body.len..];
    return body[semi + 1 ..];
}

fn consumeOsc(self: *Pane, seq: []const u8) void {
    switch (self.osc_consumer.consume(seq, core.compat.milliTimestamp())) {
        .ignore => {},
        .notification => |notification| {
            if (self.osc_notifications.items.len >= 16) return;
            self.osc_notifications.append(self.allocator, notification) catch |err| {
                core.logging.logError("terminal", "queue pane OSC notification", err);
            };
        },
        .progress => |progress| {
            self.osc_progress = progress;
            self.osc_progress_changed = true;
        },
        .kitty_query => |query| {
            var reply_buf: [160]u8 = undefined;
            const reply = if (query.id().len > 0)
                std.fmt.bufPrint(&reply_buf, "\x1b]99;i={s}:p=?;p=title,body\x1b\\", .{query.id()}) catch return
            else
                std.fmt.bufPrint(&reply_buf, "\x1b]99;p=?;p=title,body\x1b\\", .{}) catch return;
            writeResponse(self, reply, "OSC 99 capability response write failed");
        },
    }
}

fn parseOscCode(seq: []const u8) ?u32 {
    const starts_esc = seq.len >= 2 and seq[0] == 0x1b and seq[1] == ']';
    const starts_c1 = seq.len >= 1 and seq[0] == 0x9d;
    if (!starts_esc and !starts_c1) return null;

    var i: usize = if (starts_esc) 2 else 1;
    var code: u32 = 0;
    var any: bool = false;
    while (i < seq.len) : (i += 1) {
        const c = seq[i];
        if (c == ';') break;
        if (c == 0x07 or c == 0x9c) break;
        if (c == 0x1b and i + 1 < seq.len and seq[i + 1] == '\\') break;
        if (c < '0' or c > '9') return null;
        any = true;
        code = code * 10 + @as(u32, c - '0');
        if (code > 65535) return null;
    }
    if (!any) return null;
    return code;
}

fn handleOscQuery(self: *Pane, code: u32) bool {
    // All color queries (OSC 10/11/12 and others) are forwarded to the
    // real terminal so child applications receive the actual palette.
    _ = self;
    _ = code;
    return false;
}

fn parseHostColorQuery(seq: []const u8) ?host_colors.QueryKey {
    const code = parseOscCode(seq) orelse return null;
    const params = oscParams(seq) orelse return null;
    if (code == 10 and std.mem.eql(u8, params, "?")) return .foreground;
    if (code == 11 and std.mem.eql(u8, params, "?")) return .background;
    if (code == 12 and std.mem.eql(u8, params, "?")) return .cursor;
    if (code != 4) return null;

    var fields = std.mem.splitScalar(u8, params, ';');
    const index_text = fields.next() orelse return null;
    const value = fields.next() orelse return null;
    if (!std.mem.eql(u8, value, "?") or fields.next() != null) return null;
    const index = std.fmt.parseUnsigned(u8, index_text, 10) catch return null;
    return .{ .palette = index };
}

fn hostColorInvalidation(seq: []const u8, code: u32) ?host_colors.Invalidation {
    const params = oscParams(seq) orelse return null;
    var result: host_colors.Invalidation = .{};
    switch (code) {
        4 => {
            var fields = std.mem.splitScalar(u8, params, ';');
            while (fields.next()) |index_text| {
                const value = fields.next() orelse break;
                if (std.mem.eql(u8, value, "?")) continue;
                const index = std.fmt.parseUnsigned(u8, index_text, 10) catch continue;
                result.addPalette(index);
            }
        },
        104 => {
            if (params.len == 0) {
                result.palette_all = true;
            } else {
                var fields = std.mem.splitScalar(u8, params, ';');
                while (fields.next()) |index_text| {
                    const index = std.fmt.parseUnsigned(u8, index_text, 10) catch continue;
                    result.addPalette(index);
                }
            }
        },
        10 => result.foreground = !std.mem.eql(u8, params, "?"),
        11 => result.background = !std.mem.eql(u8, params, "?"),
        110 => result.foreground = true,
        111 => result.background = true,
        else => return null,
    }
    return if (result.empty()) null else result;
}

fn shouldPassthroughOsc(seq: []const u8) bool {
    const code = parseOscCode(seq) orelse return false;
    return isPassthroughOscCode(code);
}

fn isOscQuery(seq: []const u8) bool {
    const code = parseOscCode(seq) orelse return false;
    if (!isQueryReplyOscCode(code)) return false;
    if (std.mem.indexOf(u8, seq, ";?") != null) return true;
    if (code >= 44500 and code <= 44503) {
        const params = oscParams(seq) orelse return false;
        const trimmed = std.mem.trim(u8, params, " \t");
        if (std.ascii.eqlIgnoreCase(trimmed, "ask")) return true;
    }
    return false;
}

fn isPassthroughOscCode(code: u32) bool {
    // Window title / icon title updates (OSC 7 CWD is owned by syncOuterCwd).
    if (code == 0 or code == 1 or code == 2) return true;

    // Palette and dynamic-color control/query families. Keep this deliberately
    // broader than only OSC 4/10/11/12: terminals and TUIs use OSC 5, 13-19,
    // 50/51, and reset forms such as 104/105/110-119 for color/font feedback.
    if (code == 4 or code == 5 or code == 104 or code == 105) return true;
    if (code >= 10 and code <= 19) return true;
    if (code == 21 or code == 22 or code == 72) return true;
    if (code >= 50 and code <= 59) return true;
    if (code >= 110 and code <= 119) return true;
    if (code == 5113 or code == 5522 or code == 30001 or code == 30101) return true;
    if (code >= 44500 and code <= 44503) return true;
    if (code >= 44900 and code <= 44999) return true;
    return false;
}

fn isConsumedOscCode(code: u32) bool {
    return code == 9 or code == 99 or code == 777;
}

fn isQueryReplyOscCode(code: u32) bool {
    if (code == 4 or code == 5 or code == 104 or code == 105) return true;
    if (code >= 10 and code <= 19) return true;
    if (code == 21 or code == 22 or code == 72) return true;
    if (code >= 50 and code <= 59) return true;
    if (code >= 110 and code <= 119) return true;
    if (code == 5113 or code == 5522) return true;
    if (code >= 44500 and code <= 44503) return true;
    return false;
}

test "OSC passthrough keeps color feedback families including OSC 51" {
    try std.testing.expect(shouldPassthroughOsc("\x1b]4;1;?\x07"));
    try std.testing.expect(shouldPassthroughOsc("\x1b]10;?\x07"));
    try std.testing.expect(shouldPassthroughOsc("\x1b]11;?\x07"));
    try std.testing.expect(shouldPassthroughOsc("\x1b]51;?\x07"));
    try std.testing.expect(shouldPassthroughOsc("\x1b]110;?\x07"));
    try std.testing.expect(shouldPassthroughOsc("\x1b]104\x1b\\"));
    try std.testing.expect(shouldPassthroughOsc("\x1b]110\x07"));

    try std.testing.expect(isOscQuery("\x1b]51;?\x07"));
    try std.testing.expect(isOscQuery("\x1b]119;?\x07"));
    try std.testing.expect(!shouldPassthroughOsc("\x1b]99;?\x07"));
    try std.testing.expect(isConsumedOscCode(9));
    try std.testing.expect(isConsumedOscCode(99));
    try std.testing.expect(isConsumedOscCode(777));
}

test "host colour query parsing names one reply owner" {
    try std.testing.expectEqual(host_colors.QueryKey{ .palette = 7 }, parseHostColorQuery("\x1b]4;7;?\x1b\\").?);
    try std.testing.expectEqual(host_colors.QueryKey.foreground, parseHostColorQuery("\x1b]10;?\x07").?);
    try std.testing.expectEqual(host_colors.QueryKey.background, parseHostColorQuery("\x1b]11;?\x1b\\").?);
    try std.testing.expectEqual(host_colors.QueryKey.cursor, parseHostColorQuery("\x1b]12;?\x1b\\").?);
    try std.testing.expect(parseHostColorQuery("\x1b]4;7;?;8;?\x1b\\") == null);
    try std.testing.expect(parseHostColorQuery("\x1b]4;7;#ffffff\x1b\\") == null);
}

test "host colour mutation parsing targets affected cache entries" {
    const set = hostColorInvalidation("\x1b]4;7;#ffffff;9;rgb:00/00/00\x1b\\", 4).?;
    try std.testing.expect(set.hasPalette(7));
    try std.testing.expect(set.hasPalette(9));
    try std.testing.expect(!set.hasPalette(8));

    const reset_all = hostColorInvalidation("\x1b]104\x1b\\", 104).?;
    try std.testing.expect(reset_all.palette_all);
    try std.testing.expect(hostColorInvalidation("\x1b]10;?\x1b\\", 10) == null);
    try std.testing.expect(hostColorInvalidation("\x1b]110\x1b\\", 110).?.foreground);
    try std.testing.expect(hostColorInvalidation("\x1b]111\x1b\\", 111).?.background);
}

test "CSI scanner preserves query state across every split" {
    const QueryState = enum { idle, esc, csi };
    const Scanner = struct {
        csi_query_state: QueryState = .idle,
        csi_query_buf: [32]u8 = undefined,
        csi_query_len: u8 = 0,
    };
    const Capture = struct {
        count: usize = 0,
        final: u8 = 0,
        params: [32]u8 = undefined,
        params_len: usize = 0,

        fn receive(self: *@This(), final: u8, params: []const u8) void {
            self.count += 1;
            self.final = final;
            self.params_len = params.len;
            @memcpy(self.params[0..params.len], params);
        }
    };

    const sequences = [_][]const u8{
        "\x1b[?u",
        "\x1b[?2026$p",
        "\x1b[6n",
        "\x1b[>0q",
    };
    for (sequences) |sequence| {
        for (0..sequence.len + 1) |split| {
            var scanner: Scanner = .{};
            var capture: Capture = .{};
            scanCsi(&scanner, sequence[0..split], &capture, Capture.receive);
            scanCsi(&scanner, sequence[split..], &capture, Capture.receive);
            try std.testing.expectEqual(@as(usize, 1), capture.count);
            try std.testing.expectEqual(sequence[sequence.len - 1], capture.final);
            try std.testing.expectEqualStrings(sequence[2 .. sequence.len - 1], capture.params[0..capture.params_len]);
        }
    }
}

fn readTestFrame(fd: std.posix.fd_t, buffer: []u8) !struct { header: core.wire.MuxVtHeader, payload: []const u8 } {
    var header_bytes: [@sizeOf(core.wire.MuxVtHeader)]u8 = undefined;
    try readTestExact(fd, &header_bytes);
    const header = std.mem.bytesToValue(core.wire.MuxVtHeader, &header_bytes);
    if (header.len > buffer.len) return error.TestFrameTooLarge;
    try readTestExact(fd, buffer[0..header.len]);
    return .{ .header = header, .payload = buffer[0..header.len] };
}

fn readTestExact(fd: std.posix.fd_t, buffer: []u8) !void {
    var offset: usize = 0;
    while (offset < buffer.len) {
        const count = try std.posix.read(fd, buffer[offset..]);
        if (count == 0) return error.EndOfStream;
        offset += count;
    }
}

test "Kitty replies return to the pane across every query split" {
    const fds = try core.compat.socketPair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0);
    defer core.compat.closeFd(fds[0]);
    defer core.compat.closeFd(fds[1]);

    var pane: Pane = undefined;
    try pane.initWithPod(std.testing.allocator, 1, 0, 0, 80, 24, 7, fds[0], @splat('0'));
    defer pane.deinit();

    var frame_buf: [256]u8 = undefined;
    const resize = try readTestFrame(fds[1], &frame_buf);
    try std.testing.expectEqual(@intFromEnum(core.pod_protocol.FrameType.resize), resize.header.frame_type);

    const query = "\x1b[?u";
    for (0..query.len + 1) |split| {
        pane.feedPodOutput(query[0..split]);
        pane.feedPodOutput(query[split..]);
        const frame = try readTestFrame(fds[1], &frame_buf);
        try std.testing.expectEqual(@as(u16, 7), frame.header.pane_id);
        try std.testing.expectEqual(@intFromEnum(core.pod_protocol.FrameType.input), frame.header.frame_type);
        try std.testing.expectEqualStrings("\x1b[?0u", frame.payload[16..]);
    }

    pane.feedPodOutput("\x1b[>1u");
    pane.feedPodOutput(query);
    const enabled = try readTestFrame(fds[1], &frame_buf);
    try std.testing.expectEqualStrings("\x1b[?1u", enabled.payload[16..]);
}

test "DECRQM replies return to the pane across every query split" {
    const fds = try core.compat.socketPair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0);
    defer core.compat.closeFd(fds[0]);
    defer core.compat.closeFd(fds[1]);

    var pane: Pane = undefined;
    try pane.initWithPod(std.testing.allocator, 1, 0, 0, 80, 24, 7, fds[0], @splat('0'));
    defer pane.deinit();

    var frame_buf: [256]u8 = undefined;
    _ = try readTestFrame(fds[1], &frame_buf);

    const query = "\x1b[?2026$p";
    for (0..query.len + 1) |split| {
        pane.feedPodOutput(query[0..split]);
        pane.feedPodOutput(query[split..]);
        const frame = try readTestFrame(fds[1], &frame_buf);
        try std.testing.expectEqualStrings("\x1b[?2026;2$y", frame.payload[16..]);
    }

    pane.feedPodOutput("\x1b[?2026h");
    pane.feedPodOutput(query);
    const enabled = try readTestFrame(fds[1], &frame_buf);
    try std.testing.expectEqualStrings("\x1b[?2026;1$y", enabled.payload[16..]);
}

test "DSR replies use pane-local coordinates across every query split" {
    const fds = try core.compat.socketPair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0);
    defer core.compat.closeFd(fds[0]);
    defer core.compat.closeFd(fds[1]);

    var pane: Pane = undefined;
    try pane.initWithPod(std.testing.allocator, 1, 31, 12, 80, 24, 7, fds[0], @splat('0'));
    defer pane.deinit();

    var frame_buf: [256]u8 = undefined;
    _ = try readTestFrame(fds[1], &frame_buf);
    pane.focused = false;
    pane.feedPodOutput("\x1b[10;20H");

    const query = "\x1b[6n";
    for (0..query.len + 1) |split| {
        pane.feedPodOutput(query[0..split]);
        pane.feedPodOutput(query[split..]);
        const frame = try readTestFrame(fds[1], &frame_buf);
        try std.testing.expectEqualStrings("\x1b[10;20R", frame.payload[16..]);
    }

    pane.feedPodOutput("\x1b[24;80H");
    pane.feedPodOutput("\x1b[?6n");
    const decxcpr = try readTestFrame(fds[1], &frame_buf);
    try std.testing.expectEqualStrings("\x1b[?24;80;1R", decxcpr.payload[16..]);
}

test "DECRQSS reports real SGR/margins and XTGETTCAP answers TN" {
    const fds = try core.compat.socketPair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0);
    defer core.compat.closeFd(fds[0]);
    defer core.compat.closeFd(fds[1]);

    var pane: Pane = undefined;
    try pane.initWithPod(std.testing.allocator, 1, 0, 0, 80, 24, 7, fds[0], @splat('0'));
    defer pane.deinit();

    var frame_buf: [256]u8 = undefined;
    _ = try readTestFrame(fds[1], &frame_buf);

    // Real SGR DECRQSS reflects active attributes rather than hardcoded 0m.
    pane.feedPodOutput("\x1b[1;3m\x1bP$qm\x1b\\");
    const sgr_frame = try readTestFrame(fds[1], &frame_buf);
    try std.testing.expectEqualStrings("\x1bP1$r0;1;3m\x1b\\", sgr_frame.payload[16..]);

    // Real DECSTBM reflects the configured scroll region.
    pane.feedPodOutput("\x1b[3;18r\x1bP$qr\x1b\\");
    const margin_frame = try readTestFrame(fds[1], &frame_buf);
    try std.testing.expectEqualStrings("\x1bP1$r3;18r\x1b\\", margin_frame.payload[16..]);

    // XTGETTCAP query for TN (544E) returns hex-encoded "xterm-256color".
    pane.feedPodOutput("\x1bP+q544E\x1b\\");
    const tcap_frame = try readTestFrame(fds[1], &frame_buf);
    try std.testing.expectEqualStrings(
        "\x1bP1+r" ++ std.fmt.bytesToHex("TN", .upper) ++ "=" ++
            std.fmt.bytesToHex("xterm-256color", .upper) ++ "\x1b\\",
        tcap_frame.payload[16..],
    );
}

test "local replies preserve byte ordering within one output frame" {
    const fds = try core.compat.socketPair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0);
    defer core.compat.closeFd(fds[0]);
    defer core.compat.closeFd(fds[1]);

    var pane: Pane = undefined;
    try pane.initWithPod(std.testing.allocator, 1, 0, 0, 80, 24, 7, fds[0], @splat('0'));
    defer pane.deinit();

    var frame_buf: [256]u8 = undefined;
    _ = try readTestFrame(fds[1], &frame_buf);

    pane.feedPodOutput("\x1b[10;20H\x1b[6n");
    const after_move = try readTestFrame(fds[1], &frame_buf);
    try std.testing.expectEqualStrings("\x1b[10;20R", after_move.payload[16..]);

    pane.feedPodOutput("\x1b[1;1H\x1b[6n\x1b[10;20H");
    const before_move = try readTestFrame(fds[1], &frame_buf);
    try std.testing.expectEqualStrings("\x1b[1;1R", before_move.payload[16..]);

    pane.feedPodOutput("\x1b[>1u\x1b[?u");
    const after_flags = try readTestFrame(fds[1], &frame_buf);
    try std.testing.expectEqualStrings("\x1b[?1u", after_flags.payload[16..]);

    pane.feedPodOutput("\x1b[?u\x1b[>2u");
    const before_flags = try readTestFrame(fds[1], &frame_buf);
    try std.testing.expectEqualStrings("\x1b[?1u", before_flags.payload[16..]);
}

test "XTVERSION replies return to the pane across every query split" {
    const fds = try core.compat.socketPair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0);
    defer core.compat.closeFd(fds[0]);
    defer core.compat.closeFd(fds[1]);

    var pane: Pane = undefined;
    try pane.initWithPod(std.testing.allocator, 1, 0, 0, 80, 24, 7, fds[0], @splat('0'));
    defer pane.deinit();

    var frame_buf: [256]u8 = undefined;
    _ = try readTestFrame(fds[1], &frame_buf);
    var expected_buf: [128]u8 = undefined;
    const expected = try std.fmt.bufPrint(&expected_buf, "\x1bP>|hexe({s})\x1b\\", .{
        core.build_options.version,
    });

    const query = "\x1b[>0q";
    for (0..query.len + 1) |split| {
        pane.feedPodOutput(query[0..split]);
        pane.feedPodOutput(query[split..]);
        const frame = try readTestFrame(fds[1], &frame_buf);
        try std.testing.expectEqualStrings(expected, frame.payload[16..]);
    }
}

test "consumed OSC notifications and progress survive every split" {
    const fds = try core.compat.socketPair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0);
    defer core.compat.closeFd(fds[0]);
    defer core.compat.closeFd(fds[1]);

    var pane: Pane = undefined;
    try pane.initWithPod(std.testing.allocator, 1, 0, 0, 80, 24, 7, fds[0], @splat('0'));
    defer pane.deinit();

    var frame_buf: [256]u8 = undefined;
    _ = try readTestFrame(fds[1], &frame_buf);

    const notification_seq = "\x1b]777;notify;Build;done\x1b\\";
    for (0..notification_seq.len + 1) |split| {
        pane.feedPodOutput(notification_seq[0..split]);
        pane.feedPodOutput(notification_seq[split..]);
        const notification = pane.takeOscNotification() orelse return error.TestExpectedNotification;
        try std.testing.expectEqualStrings("Build", notification.title());
        try std.testing.expectEqualStrings("done", notification.body());
    }

    const progress_seq = "\x1b]9;4;1;73\x07";
    for (0..progress_seq.len + 1) |split| {
        pane.feedPodOutput(progress_seq[0..split]);
        pane.feedPodOutput(progress_seq[split..]);
        try std.testing.expect(pane.takeOscProgressChanged());
        try std.testing.expectEqual(@as(?u8, 73), pane.osc_progress.percentage);
    }
}

test "OSC 99 capability replies return to the pane across every split" {
    const fds = try core.compat.socketPair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0);
    defer core.compat.closeFd(fds[0]);
    defer core.compat.closeFd(fds[1]);

    var pane: Pane = undefined;
    try pane.initWithPod(std.testing.allocator, 1, 0, 0, 80, 24, 7, fds[0], @splat('0'));
    defer pane.deinit();

    var frame_buf: [256]u8 = undefined;
    _ = try readTestFrame(fds[1], &frame_buf);

    const query = "\x1b]99;i=probe:p=?;\x1b\\";
    for (0..query.len + 1) |split| {
        pane.feedPodOutput(query[0..split]);
        pane.feedPodOutput(query[split..]);
        const frame = try readTestFrame(fds[1], &frame_buf);
        try std.testing.expectEqualStrings("\x1b]99;i=probe:p=?;p=title,body\x1b\\", frame.payload[16..]);
    }
}

test "OSC 44101 scopes survive every split and both terminators" {
    const fds = try core.compat.socketPair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0);
    defer core.compat.closeFd(fds[0]);
    defer core.compat.closeFd(fds[1]);

    var pane: Pane = undefined;
    try pane.initWithPod(std.testing.allocator, 1, 0, 0, 80, 24, 7, fds[0], @splat('0'));
    defer pane.deinit();

    var frame_buf: [256]u8 = undefined;
    _ = try readTestFrame(fds[1], &frame_buf);

    const sequence = "\x1b]44101;use;fg=30\x1b\\";
    for (0..sequence.len + 1) |split| {
        pane.feedPodOutput(sequence[0..split]);
        pane.feedPodOutput(sequence[split..]);
        try std.testing.expectEqual(@as(u8, 30), pane.vt.cursorBlendPercent());
        try std.testing.expectEqual(@as(u8, 30), pane.vt.terminal.screens.active.cursor.style.fgMixPercent());
        pane.feedPodOutput("\x1b]44101;end\x07");
        try std.testing.expectEqual(@as(u8, 100), pane.vt.cursorBlendPercent());
    }
}

test "OSC 44101 ask replies exactly once" {
    const fds = try core.compat.socketPair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0);
    defer core.compat.closeFd(fds[0]);
    defer core.compat.closeFd(fds[1]);

    var pane: Pane = undefined;
    try pane.initWithPod(std.testing.allocator, 1, 0, 0, 80, 24, 7, fds[0], @splat('0'));
    defer pane.deinit();

    var frame_buf: [256]u8 = undefined;
    _ = try readTestFrame(fds[1], &frame_buf);

    const query = "\x1b]44101;ask\x1b\\";
    for (0..query.len + 1) |split| {
        pane.feedPodOutput(query[0..split]);
        pane.feedPodOutput(query[split..]);
        const frame = try readTestFrame(fds[1], &frame_buf);
        try std.testing.expectEqual(@as(u16, 7), frame.header.pane_id);
        try std.testing.expectEqual(@intFromEnum(core.pod_protocol.FrameType.input), frame.header.frame_type);
        try std.testing.expectEqualStrings("\x1b]44101;have;1;fg\x1b\\", frame.payload[16..]);
    }
}

test "OSC 44101 refresh is queued across every split" {
    const fds = try core.compat.socketPair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0);
    defer core.compat.closeFd(fds[0]);
    defer core.compat.closeFd(fds[1]);

    var pane: Pane = undefined;
    try pane.initWithPod(std.testing.allocator, 1, 0, 0, 80, 24, 7, fds[0], @splat('0'));
    defer pane.deinit();

    var frame_buf: [256]u8 = undefined;
    _ = try readTestFrame(fds[1], &frame_buf);

    const sequence = "\x1b]44101;refresh\x1b\\";
    for (0..sequence.len + 1) |split| {
        pane.feedPodOutput(sequence[0..split]);
        pane.feedPodOutput(sequence[split..]);
        try std.testing.expect(pane.takeHostColorRefresh());
        try std.testing.expect(!pane.takeHostColorRefresh());
    }
}

test "OSC 44400 pane status updates and capability replies survive every split" {
    const fds = try core.compat.socketPair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0);
    defer core.compat.closeFd(fds[0]);
    defer core.compat.closeFd(fds[1]);

    var pane: Pane = undefined;
    try pane.initWithPod(std.testing.allocator, 1, 0, 0, 80, 24, 7, fds[0], @splat('0'));
    defer pane.deinit();

    var frame_buf: [256]u8 = undefined;
    _ = try readTestFrame(fds[1], &frame_buf);

    const query = "\x1b]44400;have\x1b\\";
    for (0..query.len + 1) |split| {
        pane.feedPodOutput(query[0..split]);
        pane.feedPodOutput(query[split..]);
        const frame = try readTestFrame(fds[1], &frame_buf);
        try std.testing.expectEqualStrings("\x1b]44400;have;1\x1b\\", frame.payload[16..]);
    }

    const set_seq = "\x1b]44400;set;blocked;Approve deploy?\x1b\\";
    for (0..set_seq.len + 1) |split| {
        _ = pane.status_state.clear(0);
        pane.status_changed = false;
        pane.feedPodOutput(set_seq[0..split]);
        pane.feedPodOutput(set_seq[split..]);
        try std.testing.expect(pane.takeStatusChanged());
        try std.testing.expectEqual(core.pane_status.Status.blocked, pane.status_state.status);
        try std.testing.expectEqualStrings("Approve deploy?", pane.status_state.note().?);
        try std.testing.expect(pane.status_state.attention);
    }

    pane.feedPodOutput("\x1b]44400;clear\x07");
    try std.testing.expect(pane.takeStatusChanged());
    try std.testing.expectEqual(core.pane_status.Status.idle, pane.status_state.status);
    try std.testing.expect(pane.status_state.note() == null);
}

test "OSC 44000 capability discovery mirrors terminator across splits" {
    const fds = try core.compat.socketPair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0);
    defer core.compat.closeFd(fds[0]);
    defer core.compat.closeFd(fds[1]);

    var pane: Pane = undefined;
    try pane.initWithPod(std.testing.allocator, 1, 0, 0, 80, 24, 7, fds[0], @splat('0'));
    defer pane.deinit();

    var frame_buf: [256]u8 = undefined;
    _ = try readTestFrame(fds[1], &frame_buf);

    const st_query = "\x1b]44000;ask\x1b\\";
    for (0..st_query.len + 1) |split| {
        pane.feedPodOutput(st_query[0..split]);
        pane.feedPodOutput(st_query[split..]);
        const frame = try readTestFrame(fds[1], &frame_buf);
        try std.testing.expectEqualStrings("\x1b]44000;have;" ++ HEXE_EXT_OSC_SPEC ++ "\x1b\\", frame.payload[16..]);
    }

    pane.feedPodOutput("\x1b]44000;?\x07");
    const bel_frame = try readTestFrame(fds[1], &frame_buf);
    try std.testing.expectEqualStrings("\x1b]44000;have;" ++ HEXE_EXT_OSC_SPEC ++ "\x07", bel_frame.payload[16..]);
}

test "takeFullClear captures pre-clear cursor row and ignores partial redraws or alt screen" {
    var fds: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &fds));
    defer core.compat.closeFd(fds[0]);
    defer core.compat.closeFd(fds[1]);

    var pane: Pane = undefined;
    try pane.initWithPod(std.testing.allocator, 1, 0, 0, 80, 24, 7, fds[0], @splat('0'));
    defer pane.deinit();

    pane.feedPodOutput("\r\n\r\n\r\n\r\n\r\nhi");
    pane.feedPodOutput("\x1b[J");
    try std.testing.expect(pane.takeFullClear() == null);

    pane.feedPodOutput("\x1b[H\x1b[2J");
    const clr = pane.takeFullClear() orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(u16, 5), clr.y);
    try std.testing.expect(pane.takeFullClear() == null);

    pane.feedPodOutput("\x1b[?1049h\x1b[2J");
    try std.testing.expect(pane.takeFullClear() == null);
}

test "pane_output intercepts OSC 44200/44201/44300 into pane_layers" {
    var fds: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &fds));
    defer core.compat.closeFd(fds[0]);
    defer core.compat.closeFd(fds[1]);

    setOuterExtCaps(.{ .has_44200 = true, .has_44300 = true, .has_44205 = true });
    defer setOuterExtCaps(.{});

    var pane: Pane = undefined;
    try pane.initWithPod(std.testing.allocator, 1, 0, 0, 80, 24, 7, fds[0], @splat('0'));
    defer pane.deinit();

    pane.feedPodOutput("\r\n\r\n");
    pane.feedPodOutput("\x1b]44200;alloc;name=oslo.prompt;z=-15;pin=0\x1b\\");
    pane.feedPodOutput("\x1b]44200;cfg;layer=oslo.prompt;rx=0c;ry=cur-0c;rw=80c;rh=1c;backdrop_blur=18\x1b\\");
    pane.feedPodOutput("\x1b]44300;rect;id=op_0;layer=oslo.prompt;z=-1;x=2c;y=0c;w=5c;h=1c;fill=#313244;fill_a=85\x1b\\");
    pane.feedPodOutput("\x1b]44201;use;layer=oslo.prompt\x1b\\overlay-payload\x1b]44201;end\x1b\\");

    const tbl = pane.pane_layers.tableConst(false);
    try std.testing.expect(tbl.layers[0].active);
    try std.testing.expectEqualStrings("oslo.prompt", tbl.layers[0].name.slice());
    try std.testing.expectEqual(@as(?u8, 18), tbl.layers[0].backdrop_blur);
    try std.testing.expectEqual(@as(i64, 2), tbl.layers[0].anchor_srow);
    try std.testing.expectEqualStrings("overlay-payload", tbl.layers[0].contentSlice());
    try std.testing.expect(tbl.pills[0].active);
    try std.testing.expectEqual(@as(i32, 5), tbl.pills[0].w);
}

test "pane_output captures OSC 66 inside 44201 overlay without leaking to pane VT" {
    var fds: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &fds));
    defer core.compat.closeFd(fds[0]);
    defer core.compat.closeFd(fds[1]);

    setOuterExtCaps(.{ .has_44200 = true });
    defer setOuterExtCaps(.{});

    var pane: Pane = undefined;
    try pane.initWithPod(std.testing.allocator, 1, 0, 0, 40, 20, 7, fds[0], @splat('0'));
    defer pane.deinit();

    pane.feedPodOutput("\x1b[?1049h\x1b[1;1H");
    pane.feedPodOutput("\x1b]44200;alloc;name=trek.sidebar;z=2;pin=1;quiet=1\x1b\\");
    pane.feedPodOutput("\x1b]44201;use;layer=trek.sidebar;own_cursor=1;ba=auto\x1b\\\x1b[3;1H\x1b]66;s=2:v=2:h=2;X\x1b\\\x1b]44201;end\x1b\\");

    const tbl = pane.pane_layers.tableConst(true);
    try std.testing.expect(tbl.layers[0].active);
    try std.testing.expect(std.mem.indexOf(u8, tbl.layers[0].contentSlice(), "\x1b]66;s=2:v=2:h=2;X\x1b\\") != null);
    try std.testing.expectEqual(@as(u16, 0), pane.vt.sized_text.count);
}

fn containsFullClearSeq(tail: []const u8, data: []const u8) bool {
    const has_esc = std.mem.indexOfScalar(u8, data, 0x1b) != null;
    const tail_has_esc = tail.len > 0 and tail[tail.len - 1] == 0x1b;
    if (!has_esc and !tail_has_esc) return false;

    return containsSeq(tail, data, "\x1b[2J") or
        containsSeq(tail, data, "\x1b[3J") or
        containsSeq(tail, data, "\x1b[H\x1b[J") or
        containsSeq(tail, data, "\x1b[H\x1b[0J") or
        containsSeq(tail, data, "\x1b[1;1H\x1b[J") or
        containsSeq(tail, data, "\x1b[1;1H\x1b[0J");
}

fn containsClearSeq(tail: []const u8, data: []const u8) bool {
    const has_esc = std.mem.indexOfScalar(u8, data, 0x1b) != null;
    const has_ff = std.mem.indexOfScalar(u8, data, 0x0c) != null;
    const tail_has_esc = tail.len > 0 and tail[tail.len - 1] == 0x1b;
    if (!has_esc and !has_ff and !tail_has_esc) return false;

    return has_ff or
        containsSeq(tail, data, "\x1b[2J") or
        containsSeq(tail, data, "\x1b[3J") or
        containsSeq(tail, data, "\x1b[J") or
        containsSeq(tail, data, "\x1b[0J") or
        containsSeq(tail, data, "\x1b[H\x1b[2J") or
        containsSeq(tail, data, "\x1b[H\x1b[J") or
        containsSeq(tail, data, "\x1b[H\x1b[0J") or
        containsSeq(tail, data, "\x1b[1;1H\x1b[2J") or
        containsSeq(tail, data, "\x1b[1;1H\x1b[J") or
        containsSeq(tail, data, "\x1b[1;1H\x1b[0J");
}

fn containsSeq(tail: []const u8, data: []const u8, seq: []const u8) bool {
    if (std.mem.indexOf(u8, data, seq) != null) return true;
    if (tail.len == 0) return false;

    const max_k = @min(tail.len, seq.len - 1);
    var k: usize = 1;
    while (k <= max_k) : (k += 1) {
        if (std.mem.eql(u8, tail[tail.len - k .. tail.len], seq[0..k]) and
            data.len >= seq.len - k and
            std.mem.eql(u8, data[0 .. seq.len - k], seq[k..seq.len]))
        {
            return true;
        }
    }

    return false;
}
