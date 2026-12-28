const std = @import("std");
const core = @import("core");
const xev = @import("xev").Dynamic;

const State = @import("state.zig").State;
const HostHooks = @import("loop_host_hooks.zig").HostHooks;

const loop_input = @import("loop_input.zig");
const loop_watchers = @import("loop_watchers.zig");
const runtime_events = @import("runtime_events.zig");
const dead_panes = @import("dead_panes.zig");
const loop_updates = @import("loop_updates.zig");
const loop_ipc = @import("loop_ipc.zig");
const ApiServer = @import("api_server.zig").ApiServer;
const terminal_main = @import("main.zig");

const LoopTimerContext = struct {
    last_fire: i64 = 0,
    next_fire_ms: i64 = 0,
    state: *State,
    ticker: xev.Timer,
    last_pane_sync: i64,
    last_heartbeat: i64,
    pane_sync_interval: i64,
    heartbeat_interval: i64,
};

fn hasActiveApiConns(state: *const State) bool {
    if (state.api_server) |*srv| {
        if (srv.hasConns()) return true;
    }
    for (state.plugin_servers.items) |*srv| {
        if (srv.hasConns()) return true;
    }
    for (state.pane_servers.items) |*srv| {
        if (srv.hasConns()) return true;
    }
    return false;
}

fn transientUiDelayMs(state: *State, now_ms: i64) ?u64 {
    var soonest: ?u64 = null;
    const clampExpiry = struct {
        fn apply(dst: *?u64, exp_opt: ?i64, now: i64) void {
            const exp = exp_opt orelse return;
            const rem: u64 = @intCast(@max(exp - now, 16));
            dst.* = if (dst.*) |cur| @min(cur, rem) else rem;
        }
    }.apply;

    if (state.overlays.hasContent() or state.popups.isBlocked()) {
        soonest = 100;
    }
    clampExpiry(&soonest, state.notifications.nextExpiryMs(), now_ms);
    for (state.view.tab_views.items) |*tab| {
        if (tab.popups.isBlocked()) {
            soonest = if (soonest) |cur| @min(cur, 100) else 100;
        }
        clampExpiry(&soonest, tab.notifications.nextExpiryMs(), now_ms);
        var it = tab.layout.splitIterator();
        while (it.next()) |pane| {
            if (pane.*.popups.isBlocked()) {
                soonest = if (soonest) |cur| @min(cur, 100) else 100;
            }
            if (pane.*.notifications_initialized) {
                clampExpiry(&soonest, pane.*.notifications.nextExpiryMs(), now_ms);
            }
        }
    }
    for (state.view.float_views.items) |pane| {
        if (pane.popups.isBlocked()) {
            soonest = if (soonest) |cur| @min(cur, 100) else 100;
        }
        if (pane.notifications_initialized) {
            clampExpiry(&soonest, pane.notifications.nextExpiryMs(), now_ms);
        }
    }
    return soonest;
}

/// Compute sleep duration until the earliest active timer, region, animation, or periodic sync deadline.
fn tickDelayMs(state: *State, timer_ctx: *const LoopTimerContext) u64 {
    const now_ms = core.compat.milliTimestamp();
    const sync_rem = timer_ctx.pane_sync_interval - (now_ms - timer_ctx.last_pane_sync);
    const hb_rem = timer_ctx.heartbeat_interval - (now_ms - timer_ctx.last_heartbeat);
    var delay: u64 = @intCast(@max(@min(sync_rem, hb_rem), 16));
    delay = @min(delay, 1000);

    if (state.pending_startup_cmds.count() > 0) delay = @min(delay, 50);

    if (core.regions.active) |registry| {
        if (registry.busy()) delay = @min(delay, 16);
        if (registry.msUntilDue(now_ms)) |delta| {
            delay = @min(delay, @as(u64, @intCast(@max(delta, 16))));
        }
        if (registry.msUntilFrame(now_ms)) |delta| {
            delay = @min(delay, @as(u64, @intCast(@max(delta, 16))));
        }
    }
    if (state.host_colors.pollDelayMs(now_ms)) |poll_delay| {
        delay = @min(delay, @max(poll_delay, 16));
    }
    if (state.drawings.nextExpiry()) |at| {
        delay = @min(delay, @as(u64, @intCast(@max(at - now_ms, 16))));
    }
    if (state.overlay_engine.msUntilDue(now_ms)) |delta| {
        delay = @min(delay, @as(u64, @intCast(@max(delta, 16))));
    }
    if (state.held_escape_deadline_ms != 0) {
        delay = @min(delay, @as(u64, @intCast(@max(state.held_escape_deadline_ms - now_ms, 8))));
    }
    for (state.key_timers.items) |t| {
        delay = @min(delay, @as(u64, @intCast(@max(t.deadline_ms - now_ms, 8))));
    }
    if (state.async_cmds.hasInFlight() or state.dnd_drop.hasActiveTransfer()) {
        delay = @min(delay, 33);
    }
    if (state.capture.pane != null) {
        delay = @min(delay, 100);
    }
    if (state.mouse_selection.active and state.mouse_selection.edge_scroll != .none) {
        delay = @min(delay, @as(u64, @intCast(core.constants.Timing.key_timer_interval)));
    }
    for (state.stream_plugins.items) |*p| {
        if (p.attached()) {
            delay = @min(delay, 50);
            break;
        }
    }
    if (transientUiDelayMs(state, now_ms)) |ui_delay| {
        delay = @min(delay, ui_delay);
    }
    if (hasActiveApiConns(state)) {
        delay = @min(delay, 16);
    }
    if (state.runtime.getCtlFd() == null or state.runtime.getVtFd() == null) {
        delay = @min(delay, 500);
    }
    if (state.html_server.isRunning()) {
        delay = @min(delay, if (state.html_server.hasActiveConns()) @as(u64, 16) else @as(u64, 50));
    }
    if (state.needs_render) {
        delay = @min(delay, 8);
    }
    return delay;
}

const ApiWakeContext = struct {
    epoll_fd: std.posix.fd_t = -1,
    armed: bool = false,
    completion: xev.Completion = .{},
    reg_fds: [64]std.posix.fd_t = @splat(-1),
    reg_len: usize = 0,

    fn isRegistered(self: *const ApiWakeContext, fd: std.posix.fd_t) bool {
        for (self.reg_fds[0..self.reg_len]) |r| {
            if (r == fd) return true;
        }
        return false;
    }

    fn noteRegistered(self: *ApiWakeContext, fd: std.posix.fd_t) void {
        if (self.reg_len < self.reg_fds.len) {
            self.reg_fds[self.reg_len] = fd;
            self.reg_len += 1;
        }
    }
};

fn apiWakeCallback(
    ctx: ?*ApiWakeContext,
    _: *xev.Loop,
    _: *xev.Completion,
    _: xev.File,
    _: xev.PollError!xev.PollEvent,
) xev.CallbackAction {
    if (ctx) |c| c.armed = false;
    return .disarm;
}

fn createApiEpollFd() std.posix.fd_t {
    if (@import("builtin").os.tag != .linux) return -1;
    const linux = std.os.linux;
    const rc = linux.epoll_create1(linux.EPOLL.CLOEXEC);
    if (linux.errno(rc) != .SUCCESS) return -1;
    return @intCast(rc);
}

fn registerApiListenerFd(api_wake: *ApiWakeContext, fd: std.posix.fd_t) void {
    if (@import("builtin").os.tag != .linux) return;
    if (api_wake.epoll_fd < 0 or fd < 0) return;
    if (api_wake.isRegistered(fd)) return;
    const linux = std.os.linux;
    var ev: linux.epoll_event = .{
        .events = linux.EPOLL.IN,
        .data = .{ .fd = fd },
    };
    const rc = linux.epoll_ctl(api_wake.epoll_fd, linux.EPOLL.CTL_ADD, fd, &ev);
    const err = linux.errno(rc);
    if (err == .SUCCESS or err == .EXIST) {
        api_wake.noteRegistered(fd);
    }
}

fn hasListenerFd(state: *const State, fd: std.posix.fd_t) bool {
    if (state.api_server) |*srv| {
        if (srv.fd == fd) return true;
    }
    for (state.plugin_servers.items) |*srv| {
        if (srv.fd == fd) return true;
    }
    for (state.pane_servers.items) |*srv| {
        if (srv.fd == fd) return true;
    }
    return false;
}

fn syncAndArmApiWake(state: *const State, loop: *xev.Loop, api_wake: *ApiWakeContext) void {
    if (api_wake.epoll_fd < 0) return;
    var ri: usize = 0;
    while (ri < api_wake.reg_len) {
        if (!hasListenerFd(state, api_wake.reg_fds[ri])) {
            api_wake.reg_len -= 1;
            api_wake.reg_fds[ri] = api_wake.reg_fds[api_wake.reg_len];
            api_wake.reg_fds[api_wake.reg_len] = -1;
        } else {
            ri += 1;
        }
    }
    if (state.api_server) |*srv| registerApiListenerFd(api_wake, srv.fd);
    for (state.plugin_servers.items) |*srv| registerApiListenerFd(api_wake, srv.fd);
    for (state.pane_servers.items) |*srv| registerApiListenerFd(api_wake, srv.fd);
    if (!api_wake.armed) {
        api_wake.armed = true;
        api_wake.completion = .{};
        const file = xev.File.initFd(api_wake.epoll_fd);
        file.poll(loop, &api_wake.completion, .read, ApiWakeContext, api_wake, apiWakeCallback);
    }
}

const RenderWakeContext = struct {
    armed: bool = false,
    target_ms: i64 = 0,
};

fn renderWakeCallback(
    ctx: ?*RenderWakeContext,
    _: *xev.Loop,
    _: *xev.Completion,
    _: xev.Timer.RunError!void,
) xev.CallbackAction {
    if (ctx) |c| {
        c.armed = false;
        c.target_ms = 0;
    }
    return .disarm;
}

/// Advance painter fetches; content that changed asks for a render.
fn pollRegions(state: *State) void {
    state.regions.poll();
    if (state.regions.takeChanged()) state.needs_render = true;
    state.overlay_engine.poll(core.compat.milliTimestamp());
    if (state.overlay_engine.takeChanged()) state.needs_render = true;
}

/// Service the control sockets that have something to do. Servers with an
/// open connection are serviced as always; the listeners of the rest share
/// one `poll()` instead of an `accept()` each.
fn serviceApiServers(state: *State) void {
    const max_polled = 64;
    var pfds: [max_polled]std.posix.pollfd = undefined;
    var owners: [max_polled]*ApiServer = undefined;
    var n: usize = 0;

    var servers: [1]*ApiServer = undefined;
    const main_server: []*ApiServer = if (state.api_server) |*srv| blk: {
        servers[0] = srv;
        break :blk servers[0..1];
    } else servers[0..0];
    const groups = [_][]ApiServer{ state.plugin_servers.items, state.pane_servers.items };

    for (main_server) |srv| collect(state, srv, &pfds, &owners, &n);
    for (groups) |group| {
        for (group) |*srv| collect(state, srv, &pfds, &owners, &n);
    }
    if (n == 0) return;

    const ready = std.posix.poll(pfds[0..n], 0) catch {
        for (owners[0..n]) |srv| srv.service(state);
        return;
    };
    if (ready == 0) return;
    for (pfds[0..n], owners[0..n]) |pfd, srv| {
        if (pfd.revents != 0) srv.service(state);
    }
}

fn collect(state: *State, srv: *ApiServer, pfds: []std.posix.pollfd, owners: []*ApiServer, n: *usize) void {
    if (srv.fd < 0) return;
    if (srv.hasConns() or n.* == pfds.len) {
        srv.service(state);
        return;
    }
    pfds[n.*] = .{ .fd = srv.fd, .events = std.posix.POLL.IN, .revents = 0 };
    owners[n.*] = srv;
    n.* += 1;
}

fn loopTimerCallback(
    ctx: ?*LoopTimerContext,
    loop: *xev.Loop,
    completion: *xev.Completion,
    result: xev.Timer.RunError!void,
) xev.CallbackAction {
    const timer_ctx = ctx orelse return .disarm;
    _ = result catch {
        const err_delay = tickDelayMs(timer_ctx.state, timer_ctx);
        timer_ctx.next_fire_ms = core.compat.milliTimestamp() + @as(i64, @intCast(err_delay));
        timer_ctx.ticker.run(loop, completion, err_delay, LoopTimerContext, timer_ctx, loopTimerCallback);
        return .disarm;
    };

    const now = core.compat.milliTimestamp();
    loop_input.flushHeldEscape(timer_ctx.state);
    timer_ctx.state.flushDueStartupCmds(now);
    if (now - timer_ctx.last_pane_sync >= timer_ctx.pane_sync_interval) {
        timer_ctx.last_pane_sync = now;
        timer_ctx.state.syncFocusedPaneInfo();
        timer_ctx.state.syncNamePool();
        timer_ctx.state.syncPalettes();
    }
    if (now - timer_ctx.last_heartbeat >= timer_ctx.heartbeat_interval) {
        timer_ctx.last_heartbeat = now;
        _ = timer_ctx.state.runtime.sendPing();
    }

    // Input typed back by a stream plugin: a pipe the render loop owns, read
    // here so a plugin that says nothing can never block it.
    @import("stream_attach.zig").pollInput(timer_ctx.state);

    // Keeps the capture bars moving, and drops a claim whose owner stopped
    // renewing -- an indicator left lit by a crashed plugin teaches the user to
    // ignore it, which is worse than not having one.
    @import("capture.zig").tick(timer_ctx.state);

    const done_now = core.compat.milliTimestamp();
    timer_ctx.last_fire = done_now;
    const next_delay = tickDelayMs(timer_ctx.state, timer_ctx);
    timer_ctx.next_fire_ms = done_now + @as(i64, @intCast(next_delay));
    timer_ctx.ticker.run(loop, completion, next_delay, LoopTimerContext, timer_ctx, loopTimerCallback);
    return .disarm;
}

/// Reconnect-and-restore after the SES connection is lost (daemon crash or
/// restart). Everything needed to survive this already exists: pods keep
/// running with their backlogs, the daemon persists attached sessions as
/// reattachable records (loaded before it binds its socket), and the fd
/// watchers re-arm themselves once fresh fds exist. The missing piece was
/// anyone actually reconnecting — the frontend used to show "Lost
/// connection" and sit frozen until manually restarted.
const RECONNECT_RETRY_MS: i64 = 2_000;
/// Ceiling for the reconnect backoff. A flat 2s retry turns any persistent
/// reconnect fault into a tight flap loop that also hammers the daemon; back
/// off so a degraded state degrades quietly instead.
/// Backoff only engages after a few fast attempts, and caps well short of the
/// old 30s. The daemon-restart path goes through here: after a daemon dies, the
/// first attempt can legitimately fail (its socket may still be bound, or its
/// instance flock not yet released), and backing off immediately turned a
/// transient loss into a many-second outage. Keep recovery snappy first, then
/// degrade quietly if the fault persists.
const RECONNECT_FAST_ATTEMPTS: u8 = 3;
const RECONNECT_MAX_RETRY_MS: i64 = 10_000;

/// Consecutive VT-only repairs to try before falling back to full recovery.
///
/// A VT-only reconnect can *appear* to succeed and still not stick: if our CTL
/// registration is gone (daemon restarted) but our CTL fd has not been reaped
/// yet, the connect and handshake both succeed and SES then drops the channel
/// because no client matches the session id. Without this cap the frontend
/// would keep "repairing" the VT channel forever and never run the real
/// recovery.
const MAX_VT_ONLY_ATTEMPTS: u8 = 3;

const ReconnectState = struct {
    last_attempt_ms: i64 = 0,
    /// Current retry interval, doubling on each failed full reconnect.
    retry_ms: i64 = RECONNECT_RETRY_MS,
    /// Consecutive VT-only repairs that have not produced a healthy link.
    vt_only_attempts: u8 = 0,
    /// Consecutive failed full recoveries.
    failures: u8 = 0,

    fn recordSuccess(self: *ReconnectState) void {
        self.retry_ms = RECONNECT_RETRY_MS;
        self.vt_only_attempts = 0;
        self.failures = 0;
    }

    fn recordFailure(self: *ReconnectState) void {
        self.failures +|= 1;
        // Stay at the base interval for the first few tries so a daemon
        // restart is not needlessly delayed.
        if (self.failures <= RECONNECT_FAST_ATTEMPTS) return;
        self.retry_ms = @min(self.retry_ms * 2, RECONNECT_MAX_RETRY_MS);
    }
};

fn maybeReconnectSes(state: *State, rc: *ReconnectState) void {
    const ctl_ok = state.runtime.getCtlFd() != null;
    const vt_ok = state.runtime.getVtFd() != null;
    if (ctl_ok and vt_ok) {
        rc.recordSuccess();
        return;
    }
    const now = core.compat.milliTimestamp();
    if (now - rc.last_attempt_ms < rc.retry_ms) return;
    rc.last_attempt_ms = now;

    // VT-only loss with a healthy CTL: just reopen the data channel. The old
    // code ran the FULL recovery here (fresh UUID + re-register + reattach),
    // which replays every pane's backlog — the very thing that overflows the
    // daemon's per-client VT queue and drops the channel, so the "cure"
    // re-caused the fault and the session flapped forever.
    if (ctl_ok and !vt_ok and rc.vt_only_attempts < MAX_VT_ONLY_ATTEMPTS) {
        rc.vt_only_attempts += 1;
        // Prove the CTL registration is actually live before attempting the
        // cheap repair. `ctl_ok` only means we still hold an fd — after a
        // daemon restart that fd can be stale, and then the VT reconnect
        // "succeeds" (connect + handshake both work) only for SES to drop the
        // channel because no client matches our session id. Burning the retry
        // budget on that delays the real recovery, which is what a killed
        // daemon actually needs.
        if (state.runtime.sendPing() and state.runtime.reconnectVtOnly()) {
            terminal_main.debugLog("ses vt-only reconnect: data channel restored (attempt {d})", .{rc.vt_only_attempts});
            // Panes must repaint from the pods' backlogs over the new channel.
            state.runtime.requestBacklogReplay() catch |err| {
                terminal_main.debugLog("ses vt-only reconnect: replay request failed: {s}", .{@errorName(err)});
            };
            // Deliberately NOT recordSuccess() here: the channel is open but
            // unproven. If it really is healthy the next iteration sees both
            // fds live and resets the backoff there; if SES drops it again we
            // come back, burn another attempt, and then do full recovery.
            state.needs_render = true;
            state.force_full_render = true;
            return;
        }
        terminal_main.debugLog("ses vt-only reconnect failed; falling back to full recovery", .{});
    }
    // Full recovery from here on: give up on cheap repairs for this episode.
    rc.vt_only_attempts = MAX_VT_ONLY_ATTEMPTS;

    // The previous session survives (persisted or still live) under our old
    // identity; capture it before re-registering mints anything new.
    const old_uuid: [32]u8 = state.runtime.sessionUuid();

    // Re-register under a FRESH identity, exactly like a manual `hexe attach`
    // from a new terminal. Registering with the OLD id would make the daemon
    // delete the persisted session record (register handler treats an id
    // match as "frontend restored it") and then the reattach RPC, finding
    // only ourselves attached under that id, would force-detach US mid-call.
    // reattachSession restores the old identity on success.
    const old_name = state.allocator.dupe(u8, state.runtime.sessionName()) catch return;
    defer state.allocator.free(old_name);
    {
        const fresh_uuid = core.uuid.generateHex();
        if (!state.runtime.setSessionIdentity(fresh_uuid, old_name)) {
            terminal_main.debugLog("ses reconnect: failed to set recovery identity", .{});
            rc.recordFailure();
            return;
        }
        state.runtime.syncClientSessionIdentity();
    }

    var attach = state.runtime.attachFrontend() catch |err| {
        terminal_main.debugLog("ses reconnect attempt failed: {s}", .{@errorName(err)});
        // Roll the identity back. Without this the throwaway UUID sticks, so
        // the NEXT attempt captures `old_uuid` = that throwaway — and once the
        // daemon returns, reattachSession asks for a session id that never
        // existed on it. The real persisted session and its pods survive but
        // become permanently unreachable ("session could not be restored"),
        // which is far worse than the failed attempt itself.
        if (!state.runtime.setSessionIdentity(old_uuid, old_name)) {
            terminal_main.debugLog("ses reconnect: failed to restore identity after failed attach", .{});
        }
        state.runtime.syncClientSessionIdentity();
        rc.recordFailure();
        return;
    };
    defer attach.deinit(state.allocator);
    terminal_main.debugLog("ses reconnected (started_daemon={}); restoring session {s}", .{ attach.started_daemon, old_uuid[0..8] });

    rc.recordSuccess();
    if (state.reattachSession(old_uuid[0..])) {
        terminal_main.exportSessionEnv(state.runtime.sessionUuid());
        state.notifications.showFor("ses daemon reconnected — session restored", 3000);
    } else {
        state.notifications.showFor("ses daemon reconnected, but the previous session could not be restored", 5000);
    }
    state.needs_render = true;
    state.force_full_render = true;
}

pub fn runMainLoop(state: *State, hooks: HostHooks, loop: *xev.Loop, loop_timer: *xev.Timer, resources: *loop_watchers.LoopResources) !void {
    const allocator = state.allocator;

    // Frame timing.
    var last_render: i64 = core.compat.milliTimestamp();
    const pane_sync_interval: i64 = core.constants.Timing.pane_sync_interval;
    const heartbeat_interval: i64 = core.constants.Timing.heartbeat_interval;

    var timer_ctx = LoopTimerContext{
        .state = state,
        .ticker = loop_timer.*,
        .last_pane_sync = last_render,
        .last_heartbeat = last_render,
        .pane_sync_interval = pane_sync_interval,
        .heartbeat_interval = heartbeat_interval,
    };
    var timer_completion: xev.Completion = .{};
    const init_now = core.compat.milliTimestamp();
    timer_ctx.last_fire = init_now;
    const init_delay = tickDelayMs(state, &timer_ctx);
    timer_ctx.next_fire_ms = init_now + @as(i64, @intCast(init_delay));
    loop_timer.run(loop, &timer_completion, init_delay, LoopTimerContext, &timer_ctx, loopTimerCallback);

    var api_wake: ApiWakeContext = .{ .epoll_fd = createApiEpollFd() };
    defer if (api_wake.epoll_fd >= 0) core.compat.closeFd(api_wake.epoll_fd);

    var render_timer = try xev.Timer.init();
    defer render_timer.deinit();
    var render_wake_ctx: RenderWakeContext = .{};
    var render_wake_completion: xev.Completion = .{};

    // Reusable lists for dead pane tracking (avoid per-iteration allocations).
    var dead_splits: std.ArrayList([32]u8) = .empty;
    defer dead_splits.deinit(allocator);

    var reconnect_state: ReconnectState = .{};
    var loop_err_burst: usize = 0;

    // Main loop.
    while (state.running) {
        if (runtime_events.applyRuntimeStopRequest(state, hooks)) break;
        // Drive background commands (statusbar segments, git, sudo, `when`
        // conditions): drain their output, reap finished ones, kill overruns.
        // Never blocks — that is the whole point.
        state.async_cmds.poll();
        // Same contract for externally painted regions: advance in-flight
        // fetches with non-blocking syscalls only.
        pollRegions(state);
        maybeReconnectSes(state, &reconnect_state);
        runtime_events.applyDeferredPaneExits(state);
        if (!state.startup_choice_pending) dead_panes.cleanupDeadFloats(state);
        runtime_events.applyDeferredCwdResponse(state);
        runtime_events.applyDeferredPaneInfoResponse(state);
        runtime_events.applyDeferredSessionSnapshots(state);
        runtime_events.applyDeferredSessionStolen(state);
        state.flushPendingMuxVtWrites();
        loop_watchers.ensureSesVtWatcherArmed(state, &resources.ses_vt_watcher, &resources.ses_vt_buffer);
        loop_watchers.ensureSesCtlWatcherArmed(state, &resources.ses_ctl_watcher, &resources.ses_ctl_buffer);
        loop_watchers.ensureStdinWatcherArmed(state, &resources.stdin_watcher, &resources.stdin_buffer, &hooks);
        syncAndArmApiWake(state, loop, &api_wake);

        const dbg_t0 = core.compat.milliTimestamp();
        // A loop error must not tear the frontend down (it used to propagate
        // straight out of the main loop = the window just vanished) and must
        // not spin: back off if a completion keeps getting rejected.
        var loop_ok = true;
        loop.run(.once) catch |err| {
            loop_ok = false;
            loop_err_burst +|= 1;
            terminal_main.debugLog("event loop error (continuing): {s}", .{@errorName(err)});
        };
        if (loop_ok) {
            loop_err_burst = 0;
        } else if (loop_err_burst > 8) {
            core.compat.sleepNs(20 * std.time.ns_per_ms);
        }
        const dbg_t1 = core.compat.milliTimestamp();
        if (dbg_t1 - dbg_t0 > 300) terminal_main.debugLog("SLOW loop.run: {d}ms", .{dbg_t1 - dbg_t0});

        // Belt-and-braces keyboard input: drain stdin directly every iteration,
        // independent of the io_uring stdin watcher. A lost poll re-arm (under
        // heavy pane output) used to leave the terminal painting output but deaf
        // to the keyboard, unrecoverably. The loop is spun constantly here by
        // that same output and the 100ms ticker, so this always services keys.
        loop_watchers.pumpStdin(state, &resources.stdin_buffer, &hooks);

        // Ticker watchdog: the 100ms re-arm chain can die silently (xev
        // io_uring submission loss under load). We are AFTER loop.run, so
        // every ready CQE was just processed — if the ticker still looks
        // silent for 5s, its chain has provably no pending CQE and the
        // completion is safe to reuse for a fresh arm. A dead ticker
        // otherwise starves renders, pane sync, and key timers whenever no
        // fd event happens to wake the loop.
        if (dbg_t1 - timer_ctx.last_fire > 5000) {
            terminal_main.debugLog("loop ticker silent {d}ms; resurrecting", .{dbg_t1 - timer_ctx.last_fire});
            timer_ctx.last_fire = dbg_t1;
            const res_delay = tickDelayMs(state, &timer_ctx);
            timer_ctx.next_fire_ms = dbg_t1 + @as(i64, @intCast(res_delay));
            timer_ctx.ticker.run(loop, &timer_completion, res_delay, LoopTimerContext, &timer_ctx, loopTimerCallback);
        }
        if (runtime_events.applyRuntimeStopRequest(state, hooks)) break;
        if (!state.running) break;
        runtime_events.applyDeferredCwdResponse(state);
        runtime_events.applyDeferredPaneInfoResponse(state);
        if (!state.startup_choice_pending) dead_panes.cleanupDeadFloats(state);
        runtime_events.applyDeferredSessionSnapshots(state);
        runtime_events.applyDeferredSessionStolen(state);
        // The bare-`hexe` startup chooser runs with no tab on purpose: its
        // answer decides whether this session gets one at all, and creating a
        // fallback here would spawn the throwaway pane it exists to avoid.
        if (state.view.tab_views.items.len == 0 and !state.startup_choice_pending) {
            dead_panes.handleDeferredRespawn(state);
            if (state.view.tab_views.items.len == 0) {
                if (state.pending_action == .exit and state.exit_from_shell_death) {
                    continue;
                }
                state.createTab() catch |err| {
                    core.logging.logError("terminal", "main loop: failed to create fallback tab", err);
                    state.running = false;
                    break;
                };
                state.skip_dead_check = true;
            }
        }

        // Clear skip flag from previous iteration.
        state.skip_dead_check = false;

        hooks.finalizeCapabilities(state, core.compat.milliTimestamp());

        hooks.pollResize(state);

        // The startup chooser owns a pane-less session on purpose; the
        // dead-pane sweep reads "no panes left" as "last shell exited" and
        // would tear the frontend down before the user could answer.
        const skip_dead_sweep = state.startup_choice_pending;

        // Before the dead sweep: a queued pane_exited is what marks a float
        // dead in the first place.
        loop_ipc.drainQueuedPushes(state, &resources.ses_ctl_buffer);

        if (!skip_dead_sweep) dead_panes.cleanupDeadFloats(state);

        const now2 = core.compat.milliTimestamp();
        loop_updates.updateSelectionAndStatus(state, now2);

        // Handle a cancelled shell-death exit confirmation before dead-pane
        // cleanup re-enters the last-pane exit path.
        if (!skip_dead_sweep) {
            dead_panes.handleDeferredRespawn(state);
            dead_panes.cleanupDeadSplits(state, &dead_splits);
        }

        loop_updates.updateOverlaysPopupsAndKeyTimers(state, now2);

        // Control-socket requests. Bound and non-blocking: a client that stops
        // reading must never suspend the panes.
        state.startApiServer();
        // After the socket, so HEXE_API_SOCKET is real when they read it.
        state.startPlugins();
        // Plus each plugin's own socket and one per pane. Separate listeners
        // rather than one with per-connection grants, so authority is a
        // property of the door rather than of what the caller claims.
        state.syncPaneServers();
        serviceApiServers(state);
        state.html_server.service(state);

        const dbg_t2 = core.compat.milliTimestamp();
        hooks.renderIfDue(state, &last_render);
        // Start the painter fetches this frame queued.
        pollRegions(state);
        // Arm a one-shot wake timer when a frame or a shorter deadline falls before the main ticker.
        {
            const wake_now = core.compat.milliTimestamp();
            var desired_wait: ?u64 = null;
            if (state.needs_render) {
                const interactive = state.last_input_ms != 0 and (wake_now - state.last_input_ms) < 50;
                const min_iv: i64 = if (interactive) 4 else 8;
                const elapsed = wake_now - last_render;
                desired_wait = if (elapsed < min_iv)
                    @intCast(@max(@as(i64, 1), min_iv - elapsed))
                else
                    8;
            } else {
                const next_d = tickDelayMs(state, &timer_ctx);
                if (wake_now + @as(i64, @intCast(next_d)) + 4 < timer_ctx.next_fire_ms) {
                    desired_wait = next_d;
                }
            }
            if (desired_wait) |wait_ms| {
                if (!render_wake_ctx.armed) {
                    render_wake_ctx.armed = true;
                    render_wake_ctx.target_ms = wake_now + @as(i64, @intCast(wait_ms));
                    render_wake_completion = .{};
                    render_timer.run(loop, &render_wake_completion, wait_ms, RenderWakeContext, &render_wake_ctx, renderWakeCallback);
                }
            }
        }
        const dbg_t3 = core.compat.milliTimestamp();
        if (dbg_t3 - dbg_t2 > 300) terminal_main.debugLog("SLOW renderIfDue: {d}ms", .{dbg_t3 - dbg_t2});
        if (dbg_t2 - dbg_t1 > 300) terminal_main.debugLog("SLOW mid-steps: {d}ms", .{dbg_t2 - dbg_t1});
    }
}
