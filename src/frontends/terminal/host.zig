const std = @import("std");
const posix = std.posix;
const core = @import("core");
const frontend_core = @import("frontend_core");
const xev = @import("xev").Dynamic;

const State = @import("state.zig").State;
const loop_core = @import("loop_core.zig");
const loop_watchers = @import("loop_watchers.zig");
const loop_input = @import("loop_input.zig");
const vt_bridge = @import("vt_bridge.zig");
const loop_mouse = @import("loop_mouse.zig");
const dnd_drop = @import("dnd_drop.zig");
const loop_render = @import("loop_render.zig");
const float_util = @import("float_util.zig");
const terminal = @import("terminal.zig");
const terminal_main = @import("main.zig");

const TERMINAL_QUERY_TIMEOUT_MS: i64 = 1200;

/// Inform a compatible host terminal (e.g. Kitty watcher) of hexe's outer cell
/// margin via OSC 1337 `SetUserVar=hexe_margin=...`, so host pixel padding can
/// automatically yield while attached and restore on detach/exit.
pub fn syncHostMargin(state: *State, writer: anytype) void {
    const m = state.config.margin;
    if (m.isZero()) {
        if (state.margin_osc_sent) {
            writer.writeAll("\x1b]1337;SetUserVar=hexe_margin=\x1b\\") catch {};
            state.margin_osc_sent = false;
        }
        return;
    }
    var raw_buf: [32]u8 = undefined;
    const raw = std.fmt.bufPrint(&raw_buf, "{d},{d},{d},{d}", .{ m.top, m.bottom, m.left, m.right }) catch return;
    var b64_buf: [64]u8 = undefined;
    const b64 = std.base64.standard.Encoder.encode(&b64_buf, raw);
    var seq_buf: [128]u8 = undefined;
    const seq = std.fmt.bufPrint(&seq_buf, "\x1b]1337;SetUserVar=hexe_margin={s}\x1b\\", .{b64}) catch return;
    writer.writeAll(seq) catch return;
    state.margin_osc_sent = true;
}

pub fn syncHostMarginStdout(state: *State) void {
    const stdout = std.Io.File.stdout();
    var buf: [256]u8 = undefined;
    var tty = stdout.writerStreaming(core.compat.io(), &buf);
    syncHostMargin(state, &tty.interface);
    tty.interface.flush() catch {};
}

fn setCellMouseMode(state: *State, tty: anytype) !void {
    // Hexe hit-tests mouse events in terminal cells. Kitty supports SGR-pixel
    // mouse mode (1016), and vaxis enables it when caps.sgr_pixels is true,
    // but this frontend does not keep vaxis' pixel screen size populated.
    // Force normal SGR cell mouse mode until the renderer owns real pixel
    // dimensions end-to-end.
    state.renderer.vx.state.mouse = true;
    state.renderer.vx.state.pixel_mouse = false;
    try tty.writeAll("\x1b[?1016l\x1b[?1002;1003;1004;1006h");
}

fn connectionLost(state: *State) void {
    state.runtime.requestFrontendDisconnectStop();
}

fn handleInput(state: *State, bytes: []const u8) void {
    state.last_input_ms = core.compat.milliTimestamp();
    loop_input.handleInput(state, bytes);
}

fn handleStopRequest(state: *State, request: frontend_core.StopRequest) void {
    if (request.user_message) |msg| {
        state.notifications.showFor(msg, 3500);
    }
}

fn applyPostQueryFeatureModes(state: *State) void {
    const stdout = std.Io.File.stdout();
    var tty_buf: [1024]u8 = undefined;
    var tty = stdout.writerStreaming(core.compat.io(), &tty_buf);

    // Prefer Unicode width handling when explicit-width modifiers are supported.
    // This lets render output use richer grapheme width semantics without relying
    // on Mode 2027 being active.
    if (state.renderer.vx.caps.explicit_width or state.renderer.vx.caps.unicode == .unicode) {
        state.renderer.vx.screen.width_method = .unicode;
    }

    // Re-apply mouse mode after capability discovery, but keep cell
    // coordinates. See setCellMouseMode above: Kitty pixel mouse breaks Hexe
    // pane hit-testing unless pixel dimensions are tracked consistently.
    setCellMouseMode(state, &tty.interface) catch |err| {
        core.logging.logError("terminal", "failed to set mouse mode after capability query", err);
    };

    // Enable runtime color-scheme updates only when detected.
    if (state.renderer.vx.caps.color_scheme_updates) {
        state.renderer.vx.subscribeToColorSchemeUpdates(&tty.interface) catch |err| {
            core.logging.logError("terminal", "failed to subscribe to color-scheme updates", err);
        };
    }

    tty.interface.flush() catch |err| {
        core.logging.logError("terminal", "failed to flush post-query feature modes", err);
    };
}

fn logTerminalCapabilities(state: *State, timed_out: bool) void {
    const caps = state.renderer.vx.caps;
    core.logging.debug(
        "terminal",
        "terminal caps: version=\"{s}\" kitty_keyboard={} kitty_graphics={} rgb={} no_color={} unicode={s} sgr_pixels={} color_updates={} multi_cursor={} program_status={} explicit_width={} scaled_text={} timeout={}",
        .{
            state.renderer.vx.terminalVersion(),
            caps.kitty_keyboard,
            caps.kitty_graphics,
            caps.rgb,
            caps.no_color,
            @tagName(caps.unicode),
            caps.sgr_pixels,
            caps.color_scheme_updates,
            caps.multi_cursor,
            caps.program_status,
            caps.explicit_width,
            caps.scaled_text,
            timed_out,
        },
    );

    if (timed_out) {
        core.logging.debug("terminal", "terminal capability query timed out; using best-effort feature set", .{});
    }
}

const COMPRESS_INTERVAL_MS: i64 = 250;
var last_compress_ms: i64 = 0;
var compress_pane_cursor: usize = 0;

/// Incrementally LZ4-compress cold scrollback pages across panes during idle ticks.
fn compressIdleScrollback(state: *State, now_ms: i64) void {
    if (now_ms - last_compress_ms < COMPRESS_INTERVAL_MS) return;
    last_compress_ms = now_ms;

    var idx: usize = 0;
    const target = compress_pane_cursor;
    for (state.view.tab_views.items) |*tab| {
        var it = tab.layout.splitIterator();
        while (it.next()) |pane| {
            if (idx == target) {
                _ = pane.*.vt.compressIncremental();
                compress_pane_cursor = target + 1;
                return;
            }
            idx += 1;
        }
    }
    for (state.view.float_views.items) |pane| {
        if (idx == target) {
            _ = pane.vt.compressIncremental();
            compress_pane_cursor = target + 1;
            return;
        }
        idx += 1;
    }
    compress_pane_cursor = 0;
}

/// Advance active Kitty image animations on visible panes.
fn tickPaneAnimations(state: *State, now_ms: i64) void {
    const now_u64: u64 = @intCast(@max(now_ms, 0));
    var changed = false;
    if (state.view.tab_views.items.len > 0) {
        var split_it = state.currentLayout().splitIterator();
        while (split_it.next()) |pane| {
            if (pane.*.vt.tickAnimations(now_u64)) {
                pane.*.vt_gen +%= 1;
                changed = true;
            }
        }
        const active_tab = state.activeTabIndex();
        for (state.view.float_views.items) |pane| {
            if (!float_util.isFloatRenderableOnTab(state, pane, active_tab)) continue;
            if (pane.vt.tickAnimations(now_u64)) {
                pane.vt_gen +%= 1;
                changed = true;
            }
        }
    }
    if (state.search_mode.active and !state.search_mode.complete) {
        if (state.view.tab_views.items.len > 0) {
            if (state.currentLayout().getFocusedPane()) |fp| {
                if (state.search_mode.step(state.allocator, fp, 2)) {
                    state.needs_render = true;
                }
            }
        }
    }
    if (changed) state.needs_render = true;
}

fn finalizeCapabilities(state: *State, now_ms: i64) void {
    state.host_colors.expire(now_ms);
    if (!state.terminal_query_in_flight) {
        if (state.terminal_caps_ready) {
            pollHostColors(state, now_ms);
            compressIdleScrollback(state, now_ms);
            tickPaneAnimations(state, now_ms);
            dnd_drop.tick(state);
        }
        return;
    }

    const query_done = state.renderer.vx.queries_done.load(.unordered);
    const timed_out = now_ms >= state.terminal_query_deadline_ms;
    if (!query_done and !timed_out) return;

    state.renderer.vx.finishQueries();

    const stdout = std.Io.File.stdout();
    var tty_buf: [1024]u8 = undefined;
    var tty = stdout.writerStreaming(core.compat.io(), &tty_buf);
    state.renderer.vx.enableDetectedFeatures(&tty.interface) catch |err| {
        core.logging.logError("terminal", "failed to enable detected terminal features", err);
    };
    applyPostQueryFeatureModes(state);
    tty.interface.flush() catch |err| {
        core.logging.logError("terminal", "failed to flush terminal feature enablement", err);
    };

    state.terminal_query_in_flight = false;
    state.terminal_query_deadline_ms = 0;
    state.terminal_caps_ready = true;
    state.terminal_query_timed_out = timed_out;
    terminal_main.winch_pending.store(true, .release);
    logTerminalCapabilities(state, timed_out);
    startHostColorDiscovery(state, now_ms);
}

fn startHostColorDiscovery(state: *State, now_ms: i64) void {
    const stdout = std.Io.File.stdout();
    var buffer: [1024]u8 = undefined;
    var writer = stdout.writerStreaming(core.compat.io(), &buffer);
    state.host_colors.queryAll(&writer.interface, now_ms) catch |err| {
        core.logging.logError("terminal", "failed to query host colours", err);
    };
    writer.interface.flush() catch |err| {
        core.logging.logError("terminal", "failed to flush host colour queries", err);
    };
}

fn pollHostColors(state: *State, now_ms: i64) void {
    const stdout = std.Io.File.stdout();
    var buffer: [1024]u8 = undefined;
    var writer = stdout.writerStreaming(core.compat.io(), &buffer);
    const queried = state.host_colors.pollUsed(&writer.interface, now_ms) catch |err| {
        core.logging.logError("terminal", "failed to poll host colours", err);
        return;
    };
    if (!queried) return;
    writer.interface.flush() catch |err| {
        core.logging.logError("terminal", "failed to flush host colour polls", err);
    };
}

/// Backstop cadence for the resize check. SIGWINCH is the primary trigger; this
/// bounds the damage if one is ever missed, since a terminal stuck at the wrong
/// size is far worse than one ioctl every few seconds.
const RESIZE_BACKSTOP_MS: i64 = 2_000;
var last_resize_check_ms: i64 = 0;

fn pollResize(state: *State) void {
    // Only ask the kernel when SIGWINCH says the size may have changed. This
    // used to run an unconditional TIOCGWINSZ ioctl on every pass of the main
    // loop, which pane output and the 100ms ticker spin thousands of times a
    // second. The flag starts set so the initial size is still read once.
    const signalled = terminal_main.winch_pending.swap(false, .acquire);
    if (!signalled) {
        const now = core.compat.milliTimestamp();
        if (now - last_resize_check_ms < RESIZE_BACKSTOP_MS) return;
        last_resize_check_ms = now;
    } else {
        last_resize_check_ms = core.compat.milliTimestamp();
    }
    const new_size = terminal.getTermSize();
    if (new_size.cols != state.term_width or new_size.rows != state.term_height) {
        state.applyTerminalResize(new_size.cols, new_size.rows);
    }
}

fn readInput(fd: posix.fd_t, buffer: []u8) !usize {
    return posix.read(fd, buffer);
}

fn render(state: *State) !void {
    const stdout = std.Io.File.stdout();
    try loop_render.renderTo(state, stdout);
}

/// How long a pane may hold the screen with DEC 2026 before it is presented regardless.
///
/// **A program that dies between the begin and the end must not freeze the terminal.** Every real
/// implementation caps the wait for that reason; 150ms is the usual figure and is far longer than
/// any honest frame.
const SYNC_HOLD_MS: i64 = 150;

/// Whether any visible pane is mid-frame under synchronized output (DEC private mode 2026).
///
/// Asked of every pane rather than only the focused one, because they share one screen: presenting
/// while any of them is half-drawn tears that pane, whichever one holds the cursor.
fn outputHeld(state: *State) bool {
    if (state.view.tab_views.items.len > 0) {
        var split_it = state.currentLayout().splitIterator();
        while (split_it.next()) |pane| {
            if (pane.*.vt.outputSynchronized()) return true;
        }
    }
    if (state.view.tab_views.items.len > 0) {
        const active_tab = state.activeTabIndex();
        for (state.view.float_views.items) |pane| {
            if (!float_util.isFloatRenderableOnTab(state, pane, active_tab)) continue;
            if (pane.vt.outputSynchronized()) return true;
        }
    }
    return false;
}

/// Does this render error mean the terminal itself has gone away, rather than
/// something transient? `WriteFailed` is what a write to a pty whose master is
/// closed surfaces as; the rest are the same condition arriving by other names.
fn terminalWriteGone(err: anyerror) bool {
    return err == error.WriteFailed or err == error.BrokenPipe or
        err == error.InputOutput or err == error.NotOpenForWriting or
        err == error.FileDescriptorInvalid;
}

fn hasActiveRenderHold(state: *State) bool {
    if (state.view.tab_views.items.len > 0) {
        var split_it = state.currentLayout().splitIterator();
        while (split_it.next()) |pane| {
            if (pane.*.vt.hasActiveRenderHold()) return true;
        }
        const active_tab = state.activeTabIndex();
        for (state.view.float_views.items) |pane| {
            if (!float_util.isFloatRenderableOnTab(state, pane, active_tab)) continue;
            if (pane.vt.hasActiveRenderHold()) return true;
        }
    }
    return false;
}

const RENDER_MIN_INTERVAL_MS: i64 = 8;
const RENDER_INTERACTIVE_INTERVAL_MS: i64 = 4;

fn renderIfDue(state: *State, last_render_ms: *i64) void {
    if (!state.needs_render) return;

    const render_now = core.compat.milliTimestamp();
    const interactive = state.last_input_ms != 0 and (render_now - state.last_input_ms) < 50;
    const min_interval_ms: i64 = if (interactive) RENDER_INTERACTIVE_INTERVAL_MS else RENDER_MIN_INTERVAL_MS;
    if (render_now - last_render_ms.* < min_interval_ms) return;

    // **Hold the frame while a pane is still building one.** Otherwise a full-screen repaint
    // reaches the screen half-finished — the top of the new frame above the bottom of the old —
    // which is what tearing is, and is the whole reason DEC 2026 exists.
    //
    // Bounded, so a program killed between `?2026h` and `?2026l` costs one late frame rather than
    // a terminal that has stopped drawing. `needs_render` is deliberately left set: the next pass
    // through the loop tries again and nothing is dropped.
    if (outputHeld(state) and render_now - last_render_ms.* < SYNC_HOLD_MS) return;

    state.regions.beginFrame();
    render(state) catch |err| {
        core.logging.logError("terminal", "terminal render failed", err);
        // **A terminal that cannot be written to is a terminal that is gone.**
        // Every pane's output, the status bar's 75ms animation tick and the
        // 100ms ticker all set `needs_render`, so a frontend whose terminal
        // has been closed repaints, fails, and repaints again for as long as
        // the process lives — measured at 63-96% of a core, indefinitely,
        // which is felt by everything else on the machine. Stopping is also
        // simply what the frontend means here: the session and its pods stay
        // up, exactly as they do on detach.
        if (terminalWriteGone(err)) {
            core.logging.warn("terminal", "terminal is gone (write failed), stopping frontend", .{});
            state.runtime.requestFrontendDisconnectStop();
            state.running = false;
            return;
        }
    };
    state.needs_render = hasActiveRenderHold(state);
    state.force_full_render = false;
    last_render_ms.* = render_now;
}

/// Terminal host adapter entrypoint.
///
/// `loop_core` still owns most xev watcher dispatch for now, but this adapter
/// owns terminal-host lifecycle: raw mode, alternate screen setup, terminal
/// capability query startup, and terminal cleanup on exit.
pub const TerminalHost = struct {
    state: *State,

    pub fn init(state: *State) TerminalHost {
        return .{ .state = state };
    }

    pub fn capabilities() frontend_core.HostCapabilities {
        return frontend_core.defaultCapabilities(.terminal);
    }

    pub fn run(self: *TerminalHost) !void {
        const orig_termios = try terminal.enableRawMode(posix.STDIN_FILENO);
        defer terminal.disableRawMode(posix.STDIN_FILENO, orig_termios) catch |err| {
            core.logging.logError("terminal", "failed to restore terminal raw mode", err);
        };

        try self.enterTerminalScreen();
        defer self.restoreTerminalScreen();

        try xev.detect();
        var loop = try xev.Loop.init(.{});
        defer loop.deinit();
        var loop_timer = try xev.Timer.init();
        defer loop_timer.deinit();
        var loop_resources: loop_watchers.LoopResources = undefined;
        loop_resources.init(&loop);

        try loop_core.runMainLoop(self.state, .{
            .connectionLost = connectionLost,
            .finalizeCapabilities = finalizeCapabilities,
            .handleInput = handleInput,
            .handleStopRequest = handleStopRequest,
            .pollResize = pollResize,
            .readInput = readInput,
            .renderIfDue = renderIfDue,
            .stdin_fd = posix.STDIN_FILENO,
        }, &loop, &loop_timer, &loop_resources);
    }

    fn isRemoteHost() bool {
        const vars = [_][:0]const u8{ "KNOT_SESSION", "SSH_CONNECTION", "SSH_TTY" };
        for (vars) |v| {
            if (core.compat.getenv(v)) |val| {
                if (val.len > 0) return true;
            }
        }
        return false;
    }

    fn enterTerminalScreen(self: *TerminalHost) !void {
        const stdout = std.Io.File.stdout();
        var tty_init_buf: [1024]u8 = undefined;
        var tty_init = stdout.writerStreaming(core.compat.io(), &tty_init_buf);
        try self.state.renderer.vx.enterAltScreen(&tty_init.interface);
        syncHostMargin(self.state, &tty_init.interface);
        try self.state.renderer.vx.setBracketedPaste(&tty_init.interface, true);
        try self.state.renderer.vx.setMouseMode(&tty_init.interface, true);
        if (!isRemoteHost()) {
            tty_init.interface.writeAll("\x1b]72;t=a;application/x-remote-uri-list application/x-knot-uri-list text/uri-list\x1b\\") catch {};
        }

        // Probe outer terminal OSC 44000/44200/44600/44700 capabilities in-band (works over SSH).
        if (!core.outer_caps.OuterExtOscCaps.isDisabled()) {
            tty_init.interface.writeAll("\x1b]44000;ask\x1b\\\x1b]44200;ask\x1b\\\x1b]44600;ask\x1b\\\x1b]44700;ask\x1b\\") catch {};
            self.state.gesture_sync.markDirty();
        }

        // Keep kitty keyboard available as baseline while capability probing runs.
        self.state.renderer.vx.caps.kitty_keyboard = true;
        self.state.renderer.vx.queryTerminalSend(&tty_init.interface) catch {
            self.state.renderer.vx.finishQueries();
            try self.state.renderer.vx.enableDetectedFeatures(&tty_init.interface);
            applyPostQueryFeatureModes(self.state);
            self.state.terminal_query_in_flight = false;
            self.state.terminal_query_deadline_ms = 0;
            self.state.terminal_caps_ready = true;
            self.state.terminal_query_timed_out = true;
            logTerminalCapabilities(self.state, true);
            startHostColorDiscovery(self.state, core.compat.milliTimestamp());
        };
        if (!self.state.renderer.vx.queries_done.load(.unordered)) {
            self.state.terminal_query_in_flight = true;
            self.state.terminal_query_deadline_ms = core.compat.milliTimestamp() + TERMINAL_QUERY_TIMEOUT_MS;
        }
        try tty_init.interface.flush();
    }

    fn restoreTerminalScreen(self: *TerminalHost) void {
        const stdout = std.Io.File.stdout();
        var tty_restore_buf: [1024]u8 = undefined;
        var tty_restore = stdout.writerStreaming(core.compat.io(), &tty_restore_buf);
        self.state.status_layers.freeAll(&tty_restore.interface);
        self.state.gesture_sync.clearAll(&tty_restore.interface, self.state.outer_ext_caps.has_44700);
        self.state.pane_layer_proxy.freeAll(&tty_restore.interface);
        for (self.state.view.tab_views.items) |*tab| {
            var split_it = tab.layout.splitIterator();
            while (split_it.next()) |pane| {
                vt_bridge.freeCachedKittyImages(&pane.*.vt, &self.state.renderer.vx, &tty_restore.interface);
            }
        }
        for (self.state.view.float_views.items) |pane| {
            vt_bridge.freeCachedKittyImages(&pane.vt, &self.state.renderer.vx, &tty_restore.interface);
        }
        // Ensure in-band resize mode is reset even if vaxis internal state
        // tracking missed setting it during capability query setup.
        if (!isRemoteHost()) {
            tty_restore.interface.writeAll("\x1b]72;t=A\x1b\\") catch {};
        }
        @import("pane_output.zig").clearOuterRemoteSession();
        dnd_drop.clearProgressUi(self.state);
        tty_restore.interface.writeAll("\x1b[?2048l") catch |err| {
            core.logging.logError("terminal", "failed to disable in-band resize mode on restore", err);
        };
        loop_mouse.resetShape(self.state);
        // A namespace cursor colour is set on the HOST terminal (OSC 12), so
        // it outlives hexe unless we put it back. Only sent if we ever changed
        // it, so a session that never used one writes nothing.
        if (self.state.margin_osc_sent) {
            tty_restore.interface.writeAll("\x1b]1337;SetUserVar=hexe_margin=\x1b\\") catch |err| {
                core.logging.logError("terminal", "failed to reset host margin user var on restore", err);
            };
            self.state.margin_osc_sent = false;
        }
        if (self.state.cursor_color_set) {
            tty_restore.interface.writeAll("\x1b]112\x07") catch |err| {
                core.logging.logError("terminal", "failed to reset cursor colour on restore", err);
            };
            self.state.cursor_color_set = false;
        }
        self.state.renderer.vx.resetState(&tty_restore.interface) catch |err| {
            core.logging.logError("terminal", "failed to reset terminal renderer state", err);
        };
        tty_restore.interface.flush() catch |err| {
            core.logging.logError("terminal", "failed to flush terminal restore state", err);
        };
    }
};

pub fn run(state: *State) !void {
    var terminal_host = TerminalHost.init(state);
    try terminal_host.run();
}
