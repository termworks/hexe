const std = @import("std");
const posix = std.posix;
const core = @import("core");
const frontend_core = @import("frontend_core");
const xev = @import("xev").Dynamic;

const State = @import("state.zig").State;
const Pane = @import("pane.zig").Pane;
const host_colors = @import("host_colors.zig");
const HostHooks = @import("loop_host_hooks.zig").HostHooks;
const terminal_main = @import("main.zig");
const loop_ipc = @import("loop_ipc.zig");
const state_sync = @import("state_sync.zig");

// SES fd watchers use heap-allocated per-connection nodes (the same model as
// the SES daemon's watchers). The completion handed to io_uring must stay
// alive until its CQE — and a poll on a since-closed fd may NEVER complete,
// so a node can neither be reused nor freed at replace time. When the
// connection fd changes (reattach, reconnect), the old node is ORPHANED: a
// fresh node is armed immediately for the new fd, and the orphan is left
// allocated (a stale CQE just disarms it). Waiting for the old CQE instead —
// the previous design — left the NEW fd unwatched forever: after a reattach
// the loop only woke on unrelated CTL pushes and VT replay trickled in at
// one frame per ~2.5s ("reattach is stuck").
const SesVtSlot = struct {
    state: *State,
    fd: posix.fd_t,
    gen: u64,
    buffer: []u8,
    watcher: *SesVtWatcher,
    node: *SesVtNode,
};

pub const SesVtNode = struct {
    completion: xev.Completion = .{},
    slot: SesVtSlot = undefined,
};

pub const SesVtWatcher = struct {
    loop: *xev.Loop,
    current: ?*SesVtNode = null,
    // The VT callback yields (returns .disarm) after each bounded batch instead
    // of self-re-arming, so a sustained pane-output flood cannot keep loop.run
    // busy forever and starve the loop body (keyboard input, rendering). This
    // tracks whether `current` is presently armed so the loop body re-arms it —
    // reusing the SAME node, so a flood does not leak a node per batch.
    armed: bool = false,
};

const SesVtDispatchContext = struct {
    state: *State,
};

fn presentPaneNotification(state: *State, pane: *Pane, notification: anytype) void {
    var message_buf: [768]u8 = undefined;
    const message = if (notification.title().len > 0 and notification.body().len > 0)
        std.fmt.bufPrint(&message_buf, "[{s}] {s}: {s}", .{ pane.uuid[0..8], notification.title(), notification.body() }) catch return
    else
        std.fmt.bufPrint(&message_buf, "[{s}] {s}", .{
            pane.uuid[0..8],
            if (notification.body().len > 0) notification.body() else notification.title(),
        }) catch return;
    state.notifications.show(message);

    if (frontend_core.defaultCapabilities(.terminal).desktop_notify) {
        var title_buf: [256]u8 = undefined;
        const title = if (notification.title().len > 0)
            std.fmt.bufPrint(&title_buf, "hexe {s} — {s}", .{ pane.uuid[0..8], notification.title() }) catch return
        else
            std.fmt.bufPrint(&title_buf, "hexe {s}", .{pane.uuid[0..8]}) catch return;
        const body = if (notification.body().len > 0) notification.body() else notification.title();
        const stdout = std.Io.File.stdout();
        var writer_buf: [512]u8 = undefined;
        var writer = stdout.writerStreaming(core.compat.io(), &writer_buf);
        state.renderer.vx.notify(&writer.interface, title, body) catch |err| {
            core.logging.logError("terminal", "pane desktop notification failed", err);
        };
    }
    state.needs_render = true;
}

fn drainPaneOscEvents(state: *State, pane: *Pane, present: bool) void {
    const attention = @import("attention.zig");
    while (pane.takeOscNotification()) |notification| {
        if (present) {
            presentPaneNotification(state, pane, &notification);
            const focused = if (state.getCurrentFocusedUuid()) |fu|
                std.mem.eql(u8, &fu, &pane.uuid)
            else
                pane.focused;
            if (!focused) {
                const summary = if (notification.body().len > 0)
                    notification.body()
                else if (notification.title().len > 0)
                    notification.title()
                else
                    null;
                if (pane.status_state.markNotificationAttention(summary, core.compat.milliTimestamp())) {
                    attention.emitStatusChanged(state, pane);
                }
            }
        }
    }
    if (pane.takeStatusChanged()) {
        attention.handleOscStatusChanged(state, pane, present);
    }
    if (pane.takeOscProgressChanged()) {
        state.needs_render = true;
        if (present) {
            state.overlay_engine.configure(state.config.tabs.status.exec);
            const focused = if (state.getCurrentFocusedUuid()) |fu|
                std.mem.eql(u8, &fu, &pane.uuid)
            else
                pane.focused;
            const st_name: []const u8 = switch (pane.osc_progress.state) {
                .inactive => "inactive",
                .in_progress => "in_progress",
                .error_state => "error",
                .indeterminate => "indeterminate",
                .paused => "paused",
            };
            const pct: u8 = pane.osc_progress.percentage orelse 0;
            var pbuf: [96]u8 = undefined;
            if (std.fmt.bufPrint(&pbuf, "{{\"action\":\"progress\",\"state\":\"{s}\",\"percent\":{d}}}", .{ st_name, pct })) |js| {
                state.overlay_engine.pushPaneEvent(pane, "pane", focused, js, core.compat.milliTimestamp());
                if (state.overlay_engine.takeChanged()) state.needs_render = true;
            } else |_| {}
        }
    }

    while (pane.takeOscEvent()) |ev_val| {
        var ev = ev_val;
        defer ev.deinit(pane.allocator);
        if (present) {
            state.overlay_engine.configure(state.config.tabs.status.exec);
            const focused = if (state.getCurrentFocusedUuid()) |fu|
                std.mem.eql(u8, &fu, &pane.uuid)
            else
                pane.focused;
            state.overlay_engine.pushEvent(
                pane.uuid,
                ev.topic,
                ev.cursor_x,
                ev.cursor_y,
                pane.width,
                pane.height,
                ev.alt_screen,
                focused,
                ev.payload,
                core.compat.milliTimestamp(),
            );
            if (state.overlay_engine.takeChanged()) state.needs_render = true;
        }
    }

    if (pane.takeFocusSyncNeeded()) {
        if (!pane.backlog_replaying) {
            const focused = if (state.getCurrentFocusedUuid()) |fu|
                std.mem.eql(u8, &fu, &pane.uuid)
            else
                pane.focused;
            pane.focus_reported = null;
            state_sync.sendFocusEventToPane(state, pane, if (focused and state.host_focused) .gained else .lost);
        }
    }

    if (pane.takeFullClear()) |clr| {
        if (present and !pane.backlog_replaying and !pane.vt.inAltScreen()) {
            state.overlay_engine.configure(state.config.tabs.status.exec);
            const focused = if (state.getCurrentFocusedUuid()) |fu|
                std.mem.eql(u8, &fu, &pane.uuid)
            else
                pane.focused;
            state.overlay_engine.pushEvent(
                pane.uuid,
                "pane",
                clr.x,
                clr.y,
                pane.width,
                pane.height,
                false,
                focused,
                "{\"action\":\"clear\"}",
                core.compat.milliTimestamp(),
            );
            if (state.overlay_engine.takeChanged()) state.needs_render = true;
        }
    }

    var vt_ev_buf: [32]core.vt.VtEvent = undefined;
    const vt_evs = pane.vt.takeVtEvents(&vt_ev_buf);
    if (present and vt_evs.len > 0) {
        const lua_events = @import("lua_events.zig");
        const focused = if (state.getCurrentFocusedUuid()) |fu|
            std.mem.eql(u8, &fu, &pane.uuid)
        else
            pane.focused;
        const has_subs = if (state.api_server) |*s| s.hasSubscribers() else false;
        const now_vt_ms = core.compat.milliTimestamp();
        state.overlay_engine.configure(state.config.tabs.status.exec);
        for (vt_evs) |ev| {
            switch (ev) {
                .bell => {
                    state.overlay_engine.pushPaneEvent(pane, "pane", focused, "{\"action\":\"bell\"}", now_vt_ms);
                    if (!focused) {
                        state.overlay_engine.noteTabBell(state, pane, now_vt_ms);
                    }
                    if (state.config._lua_runtime) |rt| {
                        if (has_subs or lua_events.hasHandlers(rt, "pane_bell")) {
                            lua_events.emit(state, rt, "pane_bell", &.{
                                .{ .name = "pane_uuid", .value = .{ .uuid = pane.uuid } },
                                .{ .name = "focused", .value = .{ .boolean = focused } },
                            });
                        }
                    }
                },
                .reset => {
                    if (pane.knot_sessions.active() != null) {
                        pane.knot_sessions.clear(pane.allocator);
                        if (focused and state.outer_ext_caps.has_44401) {
                            if (pane.knot_sessions.formatOscReplace(pane.allocator)) |kosc| {
                                defer pane.allocator.free(kosc);
                                core.compat.stdoutWriteAll(kosc) catch {};
                            } else |_| {}
                        }
                    }
                    state.overlay_engine.pushPaneEvent(pane, "pane", focused, "{\"action\":\"reset\"}", now_vt_ms);
                    if (pane.status_state.clear(now_vt_ms)) {
                        attention.emitStatusChanged(state, pane);
                    }
                    if (state.config._lua_runtime) |rt| {
                        if (has_subs or lua_events.hasHandlers(rt, "pane_reset")) {
                            lua_events.emit(state, rt, "pane_reset", &.{
                                .{ .name = "pane_uuid", .value = .{ .uuid = pane.uuid } },
                            });
                        }
                    }
                },
                .prompt_start => {
                    if (state.config._lua_runtime) |rt| {
                        if (has_subs or lua_events.hasHandlers(rt, "pane_prompt_start")) {
                            lua_events.emit(state, rt, "pane_prompt_start", &.{
                                .{ .name = "pane_uuid", .value = .{ .uuid = pane.uuid } },
                            });
                        }
                    }
                },
                .input_start => {
                    state.deliverPendingStartupCmd(pane);
                },
                .output_start => |os| {
                    state.overlay_engine.pushPaneEvent(pane, "pane", focused, "{\"action\":\"running\",\"active\":true}", now_vt_ms);
                    if (state.config._lua_runtime) |rt| {
                        if (has_subs or lua_events.hasHandlers(rt, "pane_command_start")) {
                            lua_events.emit(state, rt, "pane_command_start", &.{
                                .{ .name = "pane_uuid", .value = .{ .uuid = pane.uuid } },
                                .{ .name = "command", .value = .{ .str = os.command() } },
                            });
                        }
                    }
                },
                .command_end => |ce| {
                    var cbuf: [80]u8 = undefined;
                    const code_i: i32 = if (ce.exit_code) |code| @intCast(code) else 0;
                    if (std.fmt.bufPrint(&cbuf, "{{\"action\":\"running\",\"active\":false,\"status\":{d}}}", .{code_i})) |js| {
                        state.overlay_engine.pushPaneEvent(pane, "pane", focused, js, now_vt_ms);
                    } else |_| {}
                    if (state.config._lua_runtime) |rt| {
                        if (has_subs or lua_events.hasHandlers(rt, "pane_command_end")) {
                            if (ce.exit_code) |code| {
                                lua_events.emit(state, rt, "pane_command_end", &.{
                                    .{ .name = "pane_uuid", .value = .{ .uuid = pane.uuid } },
                                    .{ .name = "exit_code", .value = .{ .int = code } },
                                    .{ .name = "focused", .value = .{ .boolean = focused } },
                                });
                            } else {
                                lua_events.emit(state, rt, "pane_command_end", &.{
                                    .{ .name = "pane_uuid", .value = .{ .uuid = pane.uuid } },
                                    .{ .name = "focused", .value = .{ .boolean = focused } },
                                });
                            }
                        }
                    }
                },
            }
        }
        if (state.overlay_engine.takeChanged()) state.needs_render = true;
    }
}

const SesCtlSlot = struct {
    state: *State,
    fd: posix.fd_t,
    gen: u64,
    buffer: []u8,
    watcher: *SesCtlWatcher,
    node: *SesCtlNode,
};

pub const SesCtlNode = struct {
    completion: xev.Completion = .{},
    slot: SesCtlSlot = undefined,
};

pub const SesCtlWatcher = struct {
    loop: *xev.Loop,
    current: ?*SesCtlNode = null,
};

const StdinSlot = struct {
    state: *State,
    fd: posix.fd_t,
    buffer: []u8,
    hooks: *const HostHooks,
    watcher: *StdinWatcher,
};

pub const StdinWatcher = struct {
    loop: *xev.Loop,
    completion: xev.Completion = .{},
    slot: StdinSlot = undefined,
    armed: bool = false,
    /// The terminal this frontend was drawing to is gone for good: the pty
    /// master was closed (EIO/ENXIO) or the fd was taken away (EBADF).
    ///
    /// Without this the frontend spins: the read fails, the callback disarms,
    /// the loop's `ensureStdinWatcherArmed` re-arms it, and a dead fd polls
    /// ready immediately — a re-arm loop at 100% of a core, for as long as the
    /// process lives. One was found doing that for 33 minutes after its
    /// recorder was killed, and everything else on the machine felt it.
    dead: bool = false,
};

/// Host-owned watcher and reusable read-buffer storage.
///
/// `TerminalHost` owns an instance of this type and passes it to the loop. The
/// callback implementations live here so `loop_core` is no longer the implicit
/// owner of terminal stdin/SES fd plumbing.
pub const LoopResources = struct {
    ses_vt_buffer: [1024 * 1024]u8 = undefined,
    ses_ctl_buffer: [1024 * 1024]u8 = undefined,
    stdin_buffer: [64 * 1024]u8 = undefined,
    ses_vt_watcher: SesVtWatcher = undefined,
    ses_ctl_watcher: SesCtlWatcher = undefined,
    stdin_watcher: StdinWatcher = undefined,

    pub fn init(self: *LoopResources, loop: *xev.Loop) void {
        self.ses_vt_watcher = .{ .loop = loop };
        self.ses_ctl_watcher = .{ .loop = loop };
        self.stdin_watcher = .{ .loop = loop };
    }
};

pub fn ensureSesVtWatcherArmed(state: *State, watcher: *SesVtWatcher, buffer: []u8) void {
    const vt_fd = state.runtime.getVtFd() orelse {
        watcher.current = null; // connection gone; orphan any node
        watcher.armed = false;
        return;
    };
    const gen = state.runtime.vtConnGen();
    if (watcher.current) |node| {
        // Compare the GENERATION, not just the fd number: a reconnect often
        // reuses the number, but the old poll watches the old (closed) file
        // description and will never fire for the new connection.
        if (node.slot.fd == vt_fd and node.slot.gen == gen) {
            if (watcher.armed) return;
            // Same live connection, just disarmed after a batch: re-arm the
            // SAME node (no realloc, no leak) and do NOT reset the reader or
            // clear the write queue — this is a continuation, not a new link.
            watcher.armed = true;
            const rf = xev.File.initFd(vt_fd);
            rf.poll(watcher.loop, &node.completion, .read, SesVtSlot, &node.slot, sesVtCallback);
            return;
        }
        watcher.current = null; // connection replaced: orphan, arm fresh below
    }
    const node = state.allocator.create(SesVtNode) catch |err| {
        core.logging.logError("terminal", "failed to allocate SES VT watcher node", err);
        return;
    };
    node.* = .{};
    node.slot = .{ .state = state, .fd = vt_fd, .gen = gen, .buffer = buffer, .watcher = watcher, .node = node };
    watcher.current = node;
    watcher.armed = true;
    // Fresh connection: any partial-frame progress belonged to the old one.
    state.mux_vt_reader.reset();
    // Drop the live queue (its head frame may be half-written to the dead
    // socket; the ring holds the intact frames). The replay itself is deferred
    // to backlog_end, NOT done here: right after the VT channel comes up, SES has
    // not yet reconnected the pod (pod_vt_fd), so input sent now is dropped as
    // "unknown pane". backlog_end fires only after the pod reconnected and
    // replayed through pod_vt_fd, so routing is ready — see the backlog_end arm.
    state.mux_vt_write_queue.clear();
    const file = xev.File.initFd(vt_fd);
    file.poll(watcher.loop, &node.completion, .read, SesVtSlot, &node.slot, sesVtCallback);
}

pub fn ensureSesCtlWatcherArmed(state: *State, watcher: *SesCtlWatcher, buffer: []u8) void {
    const ctl_fd = state.runtime.getCtlFd() orelse {
        watcher.current = null;
        return;
    };
    const gen = state.runtime.ctlConnGen();
    if (watcher.current) |node| {
        if (node.slot.fd == ctl_fd and node.slot.gen == gen) return;
        watcher.current = null;
    }
    const node = state.allocator.create(SesCtlNode) catch |err| {
        core.logging.logError("terminal", "failed to allocate SES CTL watcher node", err);
        return;
    };
    node.* = .{};
    node.slot = .{ .state = state, .fd = ctl_fd, .gen = gen, .buffer = buffer, .watcher = watcher, .node = node };
    watcher.current = node;
    const file = xev.File.initFd(ctl_fd);
    file.poll(watcher.loop, &node.completion, .read, SesCtlSlot, &node.slot, sesCtlCallback);
}

/// Drain any pending stdin RIGHT NOW, without relying on the io_uring watcher.
///
/// The watcher is the fast path (instant wakeup on a keypress), but an
/// io_uring poll re-arm can be lost under heavy output — and once it is, the
/// terminal goes permanently deaf to the keyboard while still painting. So the
/// main loop also calls this every iteration as a belt-and-braces: the loop is
/// already spun constantly by pane output and the 100ms ticker, so input is
/// serviced regardless of the watcher's health.
///
/// Safe to run alongside the watcher: raw mode sets VMIN=0/VTIME=0, so a read
/// on stdin returns immediately (0 bytes when empty), never blocking the loop,
/// and the single-threaded loop means the watcher and this pump never race.
pub fn pumpStdin(state: *State, buffer: []u8, hooks: *const HostHooks) void {
    // Bound the drain so a a relentless paste can't starve rendering: a few
    // reads per iteration is plenty, and the loop comes straight back.
    var iters: usize = 0;
    while (iters < 8) : (iters += 1) {
        const n = hooks.readInput(hooks.stdin_fd, buffer) catch |err| {
            // VMIN=0 means EOF does not arrive as 0 here; a real error is the
            // only "input is gone" signal, and it is handled by the watcher's
            // connection-lost path. Just stop draining this iteration.
            if (err == error.WouldBlock) return;
            return;
        };
        if (n == 0) return; // nothing pending right now
        hooks.handleInput(state, buffer[0..n]);
        if (n < buffer.len) return; // drained what was available
    }
}

/// Is this the terminal going away, rather than a hiccup to retry?
///
/// EIO is what a pty slave read returns once the master is closed; ENXIO and
/// EBADF are the same story told differently. None of them can be waited out,
/// so re-arming on any of them is a spin.
fn terminalGone(err: anyerror) bool {
    return err == error.InputOutput or err == error.NoDevice or
        err == error.NotOpenForReading or err == error.FileDescriptorInvalid;
}

pub fn ensureStdinWatcherArmed(state: *State, watcher: *StdinWatcher, buffer: []u8, hooks: *const HostHooks) void {
    if (watcher.armed or watcher.dead) return;
    watcher.slot = .{ .state = state, .fd = hooks.stdin_fd, .buffer = buffer, .hooks = hooks, .watcher = watcher };
    const file = xev.File.initFd(hooks.stdin_fd);
    watcher.completion = .{};
    file.poll(watcher.loop, &watcher.completion, .read, StdinSlot, &watcher.slot, stdinCallback);
    watcher.armed = true;
}

/// Best-effort synchronous SES VT catch-up.
///
/// This is used before revealing a previously hidden float. Some TUIs (notably
/// Codex-style redraw-heavy terminal apps) can generate a lot of viewport
/// updates while the float is hidden. If the frontend reveals the float before
/// draining those queued frames, the user sees stale history repaint/catch up
/// from the beginning instead of the latest viewport. Draining here advances the
/// pane VT models to the freshest available state before the first visible
/// render.
pub fn drainSesVtAvailable(state: *State, max_frames: usize, comptime context: []const u8) void {
    const vt_fd = state.runtime.getVtFd() orelse return;
    const buffer = state.allocator.alloc(u8, 1024 * 1024) catch |err| {
        core.logging.logError("terminal", context ++ ": failed to allocate VT catch-up buffer", err);
        return;
    };
    defer state.allocator.free(buffer);

    state.mux_vt_reader.drain(
        vt_fd,
        buffer,
        max_frames,
        SesVtDispatchContext{ .state = state },
        dispatchSesVtFrame,
        dispatchOversizedSesVtFrame,
    ) catch |err| {
        core.logging.logError("terminal", context ++ ": failed to catch up SES VT frames", err);
        if (state.runtime.closeVtFdIf(vt_fd)) {
            state.notifications.showFor("Lost connection to ses daemon (VT) — reconnecting...", 5000);
        }
    };
}

fn sesVtCallback(
    ctx: ?*SesVtSlot,
    _: *xev.Loop,
    _: *xev.Completion,
    _: xev.File,
    result: xev.PollError!xev.PollEvent,
) xev.CallbackAction {
    const slot = ctx orelse return .disarm;
    // Stale CQE for an orphaned node (fd was replaced): just stop. The node
    // stays allocated — freeing here races xev's batch processing, and
    // orphans are rare (one per reconnect/reattach) and tiny.
    if (slot.watcher.current != slot.node) return .disarm;
    _ = result catch {
        if (slot.watcher.current == slot.node) slot.watcher.current = null;
        if (slot.state.runtime.closeVtFdIf(slot.fd)) {
            slot.state.notifications.showFor("Lost connection to ses daemon (VT) — reconnecting...", 5000);
        }
        return .disarm;
    };

    const vt_fd = slot.state.runtime.getVtFd() orelse {
        if (slot.watcher.current == slot.node) slot.watcher.current = null;
        return .disarm;
    };
    if (vt_fd != slot.fd) {
        if (slot.watcher.current == slot.node) slot.watcher.current = null;
        return .disarm;
    }

    slot.state.mux_vt_reader.drain(
        vt_fd,
        slot.buffer,
        64,
        SesVtDispatchContext{ .state = slot.state },
        dispatchSesVtFrame,
        dispatchOversizedSesVtFrame,
    ) catch |read_err| {
        core.logging.logError("terminal", "failed to read SES VT frame", read_err);
        if (slot.watcher.current == slot.node) slot.watcher.current = null;
        slot.watcher.armed = false;
        if (slot.state.runtime.closeVtFdIf(slot.fd)) {
            slot.state.notifications.showFor("Lost connection to ses daemon (VT) — reconnecting...", 5000);
        }
        return .disarm;
    };

    // Yield after this bounded batch instead of self-re-arming. Returning
    // .rearm here kept loop.run(.once) processing VT frames indefinitely while
    // a pane flooded — the loop body (keyboard input, rendering, the ticker)
    // never ran, so the terminal painted output but went deaf to the keyboard.
    // The loop body re-arms this same node next iteration, so the flood is
    // paced one batch per loop turn and input/rendering always get a turn.
    slot.watcher.armed = false;
    return .disarm;
}

/// Answer the colour queries a pane made, from the cache where there is one.
///
/// A terminal answers these in microseconds and the asker reads with a budget to match — oslo
/// allows 100 ms for its whole startup exchange. A relayed answer costs the round trip to the host
/// on top of two daemons, so it can arrive after the asker stopped reading, where the line
/// discipline prints it as text. Hexe already holds the host's palette; where it does, the pane
/// gets its answer without leaving the frontend.
fn answerPaneColorQueries(state: *State, pane: *Pane, now_ms: i64) void {
    var answer: [64]u8 = undefined;
    var query_buf: [256]u8 = undefined;
    var query_writer = std.Io.File.stdout().writerStreaming(core.compat.io(), &query_buf);
    var asked_host = false;

    while (pane.takeHostColorQuery()) |key| {
        if (state.host_colors.cachedAnswer(key, &answer)) |reply| {
            pane.write(reply) catch |err| {
                core.logging.logError("terminal", "answer a pane's colour query from cache", err);
            };
            continue;
        }
        host_colors.HostColors.writeQuery(&query_writer.interface, key) catch |err| {
            core.logging.logError("terminal", "ask the host for a pane's colour", err);
            continue;
        };
        asked_host = true;
        if (!state.host_colors.registerPane(key, pane.uuid, now_ms)) state.enqueueOscReplyTarget(pane.uuid);
    }

    if (asked_host) {
        query_writer.interface.flush() catch |err| {
            core.logging.logError("terminal", "flush a pane's colour queries", err);
        };
    }
}

fn dispatchSesVtFrame(ctx: SesVtDispatchContext, vt_event: frontend_core.VtFrameEvent, payload: []const u8) bool {
    const state = ctx.state;
    if (state.findPaneByPaneId(vt_event.pane_id)) |pane| {
        switch (vt_event.kind) {
            .output => {
                terminal_main.debugLogUuid(&pane.uuid, "vt recv: pane_id={d} output len={d}", .{ vt_event.pane_id, vt_event.payload_len });
                pane.feedPodOutput(payload);
                const now_ms = core.compat.milliTimestamp();
                if (pane.hasHostColorQuery()) answerPaneColorQueries(state, pane, now_ms);
                const color_invalidation = pane.takeHostColorInvalidation();
                if (!color_invalidation.empty()) {
                    const stdout = std.Io.File.stdout();
                    var color_buf: [1024]u8 = undefined;
                    var color_writer = stdout.writerStreaming(core.compat.io(), &color_buf);
                    state.host_colors.refresh(&color_writer.interface, color_invalidation, now_ms) catch |err| {
                        core.logging.logError("terminal", "failed to refresh host colours", err);
                    };
                    color_writer.interface.flush() catch |err| {
                        core.logging.logError("terminal", "failed to flush host colour queries", err);
                    };
                    state.needs_render = true;
                }
                if (pane.takeHostColorRefresh()) {
                    const stdout = std.Io.File.stdout();
                    var color_buf: [1024]u8 = undefined;
                    var color_writer = stdout.writerStreaming(core.compat.io(), &color_buf);
                    const queried = state.host_colors.refreshUsed(&color_writer.interface, now_ms) catch |err| blk: {
                        core.logging.logError("terminal", "failed to refresh used host colours", err);
                        break :blk false;
                    };
                    if (queried) {
                        color_writer.interface.flush() catch |err| {
                            core.logging.logError("terminal", "failed to flush used host colour queries", err);
                        };
                    }
                }
                // The frontend already has these bytes, so a plugin watching
                // this pane is fed from here rather than opening its own
                // observer against the pod -- same data, one fewer consumer.
                @import("stream_attach.zig").feedOutput(state, pane.uuid, payload);
                drainPaneOscEvents(state, pane, !pane.backlog_replaying);
                const osc_responses = pane.takeOscExpectedResponses();
                if (osc_responses > 0) {
                    var j: u16 = 0;
                    while (j < osc_responses) : (j += 1) {
                        state.enqueueOscReplyTarget(pane.uuid);
                    }
                }
                const csi_responses = pane.takeCsiExpectedResponses();
                if (csi_responses > 0) {
                    var j: u16 = 0;
                    while (j < csi_responses) : (j += 1) {
                        state.enqueueCsiReplyTarget(pane.uuid);
                    }
                }
                // During backlog replay, feed the VT silently: scheduling a
                // render per 16K chunk repainted the whole UI hundreds of
                // times and made reattaching to a large history feel stuck.
                // backlog_end triggers the single full repaint. Auto-clear
                // after a short timeout so a raced/dropped backlog_end can
                // never leave a pane permanently suppressed from rendering.
                if (pane.backlog_replaying and pane.backlog_replay_started_ms > 0 and
                    (now_ms - pane.backlog_replay_started_ms) > 1500)
                {
                    pane.backlog_replaying = false;
                }
                if (!pane.backlog_replaying) {
                    pane.vt.invalidateRenderState();
                    state.needs_render = true;
                }
            },
            .snapshot => {
                pane.appendSnapshotChunk(payload);
            },
            .layers => {
                if (core.pane_layers.PaneLayerStore.decodeSnapshot(payload)) |store| {
                    pane.pane_layers.deinit();
                    pane.pane_layers = store;
                    pane.pane_layers.dirty = true;
                    state.needs_render = true;
                } else |_| {}
            },
            .backlog_end => {
                terminal_main.debugLogUuid(&pane.uuid, "vt recv: pane_id={d} backlog_end", .{vt_event.pane_id});
                _ = pane.applyPendingSnapshot();
                pane.backlog_replaying = false;
                pane.syncBackendSize();
                if (pane.vt.terminal.modes.get(.focus_event)) {
                    const focused = if (state.getCurrentFocusedUuid()) |fu|
                        std.mem.eql(u8, &fu, &pane.uuid)
                    else
                        pane.focused;
                    pane.focus_reported = null;
                    state_sync.sendFocusEventToPane(state, pane, if (focused and state.host_focused) .gained else .lost);
                }
                pane.vt.invalidateRenderState();
                state.needs_render = true;
                state.force_full_render = true;
                // The pod for this pane has reconnected and finished replaying
                // its backlog, so mux→pod routing is now established. Re-send the
                // input replay ring: any keystroke typed around the disconnect
                // (dropped while the pod was reconnecting) is delivered now, and
                // the pod deduplicates anything it already applied (by epoch,seq).
                // A fresh reattaching frontend has a different epoch and an empty
                // ring, so this is a no-op for it.
                state.mux_vt_write_queue.replayForPane(state.allocator, vt_event.pane_id, 8 * 1024 * 1024);
                state.flushPendingMuxVtWrites();
            },
            .password_mode => {
                // The pod owns the PTY, so it is the only process that can see
                // the child switch its tty to canonical+noecho. Everything here
                // that must hard-stop on a password prompt (keycast, the Lua
                // `password_input` field) reads this flag.
                if (payload.len >= 1) pane.vt.terminal.flags.password_input = payload[0] != 0;
                @import("stream_attach.zig").feedPasswordMode(state, pane.uuid, pane.vt.terminal.flags.password_input);
                terminal_main.debugLogUuid(&pane.uuid, "vt recv: pane_id={d} password_input={}", .{ vt_event.pane_id, pane.vt.terminal.flags.password_input });
                state.needs_render = true;
            },
            .ignored => {},
        }
    } else {
        terminal_main.debugLog("vt recv: UNKNOWN pane_id={d} type={d} len={d} — no matching pane!", .{ vt_event.pane_id, vt_event.raw_frame_type, vt_event.payload_len });
    }
    return true;
}

fn dispatchOversizedSesVtFrame(ctx: SesVtDispatchContext, vt_event: frontend_core.VtFrameEvent) bool {
    _ = ctx;
    terminal_main.debugLog("vt recv: drained oversized pane_id={d} type={d} len={d}", .{ vt_event.pane_id, vt_event.raw_frame_type, vt_event.payload_len });
    return true;
}

fn sesCtlCallback(
    ctx: ?*SesCtlSlot,
    _: *xev.Loop,
    _: *xev.Completion,
    _: xev.File,
    result: xev.PollError!xev.PollEvent,
) xev.CallbackAction {
    const slot = ctx orelse return .disarm;
    if (slot.watcher.current != slot.node) return .disarm;
    _ = result catch {
        if (slot.watcher.current == slot.node) slot.watcher.current = null;
        if (slot.state.runtime.closeCtlFdIf(slot.fd)) {
            slot.state.notifications.showFor("Lost connection to ses daemon — reconnecting...", 5000);
        }
        return .disarm;
    };

    const ctl_fd = slot.state.runtime.getCtlFd() orelse {
        if (slot.watcher.current == slot.node) slot.watcher.current = null;
        return .disarm;
    };
    if (ctl_fd != slot.fd) {
        if (slot.watcher.current == slot.node) slot.watcher.current = null;
        return .disarm;
    }

    loop_ipc.handleSesMessage(slot.state, slot.buffer);
    return .rearm;
}

fn stdinCallback(
    ctx: ?*StdinSlot,
    _: *xev.Loop,
    _: *xev.Completion,
    _: xev.File,
    result: xev.PollError!xev.PollEvent,
) xev.CallbackAction {
    const slot = ctx orelse return .disarm;
    // On ANY exit from this callback that does not re-arm, the watcher's `armed`
    // flag MUST be cleared, or ensureStdinWatcherArmed (guarded by `if armed
    // return`) will never re-arm it and the terminal goes permanently deaf to
    // the keyboard while still painting output. That is the freeze this whole
    // path caused: a poll error or a spurious EAGAIN under heavy output
    // disarmed stdin for good.
    _ = result catch {
        slot.watcher.armed = false;
        slot.hooks.connectionLost(slot.state);
        return .disarm;
    };

    const n = slot.hooks.readInput(slot.fd, slot.buffer) catch |err| {
        // EAGAIN from a readiness callback is not end-of-input: a spurious
        // wakeup, or the loop's per-iteration stdin pump drained the fd first.
        // Re-arm and wait, rather than tearing the terminal's input down.
        if (err == error.WouldBlock) return .rearm;
        slot.watcher.armed = false;
        // A gone terminal is never coming back, so stop the loop from
        // re-arming this fd; otherwise the failure repeats as fast as the
        // event loop can turn.
        if (terminalGone(err)) slot.watcher.dead = true;
        slot.hooks.connectionLost(slot.state);
        return .disarm;
    };
    // n == 0 is NOT treated as end-of-input. Raw mode sets VMIN=0, so a read of
    // zero means "nothing available right now" — which is exactly what happens
    // when the per-iteration pumpStdin already consumed the bytes this readiness
    // was signalling. Treating it as EOF here made the frontend exit (rc=0) the
    // instant the pump and the watcher both saw the same keystroke. A genuine
    // terminal close arrives as SIGHUP, handled elsewhere; here we just re-arm.
    if (n > 0) slot.hooks.handleInput(slot.state, slot.buffer[0..n]);
    return .rearm;
}
