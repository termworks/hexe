const std = @import("std");
const posix = std.posix;
const cregex = struct {
    pub const hexe_regex_holder = opaque {};
    pub extern "c" fn hexe_regex_create() ?*hexe_regex_holder;
    pub extern "c" fn hexe_regex_destroy(holder: ?*hexe_regex_holder) void;
    pub extern "c" fn hexe_regex_compile(holder: ?*hexe_regex_holder, pattern: [*:0]const u8) c_int;
    pub extern "c" fn hexe_regex_match(holder: ?*const hexe_regex_holder, text: [*:0]const u8) c_int;
};

const core = @import("core");
const lua_events = @import("lua_events.zig");
const frontend_core = @import("frontend_core");
const wire = core.wire;
const pop = @import("pop");
const lua_api = @import("lua_api.zig");
const drawings_mod = @import("drawings.zig");
const overlay_engine_mod = @import("overlay_engine.zig");
const host_colors_mod = @import("host_colors.zig");
const status_layers_mod = @import("status_layers.zig");
const gesture_sync_mod = @import("gesture_sync.zig");
const dnd_drop_mod = @import("dnd_drop.zig");
const pane_output = @import("pane_output.zig");

const state_types = @import("state_types.zig");
pub const PendingAction = state_types.PendingAction;
pub const TabView = state_types.TabView;
pub const TerminalViewState = state_types.TerminalViewState;
pub const PendingFloatRequest = state_types.PendingFloatRequest;
pub const PendingStartupCommand = state_types.PendingStartupCommand;
pub const CursorSnapshot = state_types.CursorSnapshot;
pub const FloatUiState = state_types.FloatUiState;

const layout_mod = @import("layout.zig");
const pane_search = @import("pane_search.zig");
const capture_mod = @import("capture.zig");
const api_server = @import("api_server.zig");
const html_server_mod = @import("html_server.zig");
const stream_attach = @import("stream_attach.zig");
const Layout = layout_mod.Layout;

const Renderer = @import("render_core.zig").Renderer;

const FrontendRuntime = core.FrontendRuntime;
const PaneShellInfo = core.SessionProjectionPaneShellInfo;
const PaneProcInfo = core.SessionProjectionPaneProcInfo;

const NotificationManager = pop.notification.NotificationManager;

const OverlayManager = pop.overlay.OverlayManager;

const Pane = @import("pane.zig").Pane;
const VtWriteQueue = @import("vt_write_queue.zig").Queue;
const helpers = @import("helpers.zig");

const BindKey = core.Config.BindKey;

fn writeControlLogged(fd: posix.fd_t, msg_type: wire.MsgType, payload: []const u8, comptime context: []const u8) void {
    wire.writeControl(fd, msg_type, payload) catch |err| {
        core.logging.logError("terminal", context, err);
    };
}
const BindAction = core.Config.BindAction;
/// Simple focus context for timer storage (float vs split).
pub const FocusContext = enum { split, float };

const state_tabs = @import("state_tabs.zig");
const state_sync = @import("state_sync.zig");
const state_session = @import("state_session.zig");
const mouse_selection = @import("mouse_selection.zig");

const max_pending_mux_vt_bytes: usize = 8 * 1024 * 1024;

pub const PaneBounds = struct {
    x: u16,
    y: u16,
    width: u16,
    height: u16,
};

pub const PaneFloatUiConfig = struct {
    border_x: u16 = 0,
    border_y: u16 = 0,
    border_w: u16 = 0,
    border_h: u16 = 0,
    border_color: core.BorderColor = .{},
    width_pct: u8 = 60,
    height_pct: u8 = 60,
    pos_x_pct: u8 = 50,
    pos_y_pct: u8 = 50,
    pad_x: u8 = 1,
    pad_y: u8 = 0,
    pwd_dir: ?[]const u8 = null,
    navigatable: bool = false,
    retained_after_exit: bool = false,
    capture_output: bool = false,
    exit_key: ?[]const u8 = null,
    closed_by_exit_key: bool = false,
    float_style: ?*const core.FloatStyle = null,
    float_title: ?[]const u8 = null,
};

pub const FloatVisualKind = enum { named, adhoc };

pub const ResolvedFloatVisuals = struct {
    width_pct: u8,
    height_pct: u8,
    pad_x: u8,
    pad_y: u8,
    border_color: core.BorderColor,
    float_style: ?*const core.FloatStyle = null,
};

const ReplacementNewPaneRollback = enum {
    kill_new_pane,
    orphan_new_pane,
};

/// Adhoc floats get a title slot; the painter fills it (`float.title`).
const adhoc_title_style = core.FloatStyle{
    .position = .bottomright,
};

/// Keyboard copy-mode cursor state. Coordinates are local to the focused pane
/// (same convention mouse_selection.begin/update expect), so selection reuses
/// the exact scroll-aware machinery the mouse path uses.
/// Resolve the enabled layout's float definitions, merging in the global
/// default attributes.
///
/// Shared by startup and `config.reload`. It used to exist only inline in
/// `init`, so a reload kept the OLD float definitions forever: editing a float
/// in the config and reloading appeared to do nothing, and the previous
/// allocation leaked.
pub fn mergeLayoutFloatsWithDefaults(
    allocator: std.mem.Allocator,
    cfg: *const core.Config,
    floats: []const core.LayoutFloatDef,
) []const core.LayoutFloatDef {
    if (floats.len == 0) return &[_]core.LayoutFloatDef{};
    const floats_with_defaults = allocator.alloc(core.LayoutFloatDef, floats.len) catch {
        return &[_]core.LayoutFloatDef{};
    };
    for (floats, 0..) |float_def, i| {
        var merged = float_def;
        if (!float_def.has_custom_attributes) {
            merged.attributes = cfg.float_default_attributes;
        } else {
            const ov = float_def.attribute_overrides;
            const d = cfg.float_default_attributes;
            const f = float_def.attributes;
            // Respect explicit `false` overrides when `attribute_overrides` is
            // populated; fall back to OR-merge for hand-constructed structs.
            const has_ov = @as(u9, @bitCast(ov)) != 0;
            merged.attributes.exclusive = if (has_ov) (if (ov.exclusive) f.exclusive else d.exclusive) else (d.exclusive or f.exclusive);
            merged.attributes.sticky = if (has_ov) (if (ov.sticky) f.sticky else d.sticky) else (d.sticky or f.sticky);
            merged.attributes.global = if (has_ov) (if (ov.global) f.global else d.global) else (d.global or f.global);
            merged.attributes.destroy = if (has_ov) (if (ov.destroy) f.destroy else d.destroy) else (d.destroy or f.destroy);
            merged.attributes.isolated = if (has_ov) (if (ov.isolated) f.isolated else d.isolated) else (d.isolated or f.isolated);
            merged.attributes.per_cwd = if (has_ov) (if (ov.per_cwd) f.per_cwd else d.per_cwd) else (d.per_cwd or f.per_cwd);
            merged.attributes.per_git = if (has_ov) (if (ov.per_git) f.per_git else d.per_git) else (d.per_git or f.per_git);
            merged.attributes.inherit_env = if (has_ov) (if (ov.inherit_env) f.inherit_env else d.inherit_env) else (d.inherit_env or f.inherit_env);
            merged.attributes.navigatable = if (has_ov) (if (ov.navigatable) f.navigatable else d.navigatable) else (d.navigatable or f.navigatable);
        }
        floats_with_defaults[i] = merged;
    }
    return floats_with_defaults;
}

pub fn resolveLayoutFloats(
    allocator: std.mem.Allocator,
    cfg: *const core.Config,
    ses_cfg: *const core.SesConfig,
) []const core.LayoutFloatDef {
    for (ses_cfg.layouts) |*layout| {
        if (!layout.enabled) continue;
        return mergeLayoutFloatsWithDefaults(allocator, cfg, layout.floats);
    }
    return &[_]core.LayoutFloatDef{};
}

pub const CopyMode = struct {
    active: bool = false,
    x: u16 = 0,
    y: u16 = 0,
    selecting: bool = false,
};

fn clampAdd(cur: u16, delta: i16, max: u16) u16 {
    const signed = @as(i32, cur) + delta;
    if (signed < 0) return 0;
    const val: u16 = @intCast(@min(signed, @as(i32, max)));
    return val;
}

pub const State = struct {
    /// A float shows a title when it has somewhere to put one. What goes in it
    /// is the painter's business.
    fn floatStyleShowsTitle(style: ?*const core.FloatStyle) bool {
        const value = style orelse return false;
        return value.position != null;
    }

    fn titleMatchesPattern(self: *const State, pattern: []const u8, title: ?[]const u8) bool {
        const title_text = title orelse return false;
        if (pattern.len == 0 or title_text.len == 0) return false;
        const pattern_z = self.allocator.dupeSentinel(u8, pattern, 0) catch |err| {
            core.logging.logError("terminal", "failed to allocate float match pattern", err);
            return false;
        };
        defer self.allocator.free(pattern_z);
        const title_z = self.allocator.dupeSentinel(u8, title_text, 0) catch |err| {
            core.logging.logError("terminal", "failed to allocate float title match text", err);
            return false;
        };
        defer self.allocator.free(title_z);

        const holder = cregex.hexe_regex_create() orelse return false;
        defer cregex.hexe_regex_destroy(holder);

        if (cregex.hexe_regex_compile(holder, pattern_z.ptr) != 0) {
            return false;
        }
        return cregex.hexe_regex_match(holder, title_z.ptr) == 0;
    }

    fn applyFloatMatchRule(result: *ResolvedFloatVisuals, rule: *const core.config.FloatVisualRule) void {
        if (rule.width_percent) |value| result.width_pct = value;
        if (rule.height_percent) |value| result.height_pct = value;
        if (rule.padding_x) |value| result.pad_x = value;
        if (rule.padding_y) |value| result.pad_y = value;
        if (rule.color) |value| result.border_color = value;
        if (rule.style) |*value| result.float_style = value;
    }

    pub fn resolveFloatVisuals(self: *const State, kind: FloatVisualKind, title: ?[]const u8) ResolvedFloatVisuals {
        const base = switch (kind) {
            .named => &self.config.float_named_defaults,
            .adhoc => &self.config.float_adhoc_defaults,
        };

        var result = ResolvedFloatVisuals{
            .width_pct = base.width_percent,
            .height_pct = base.height_percent,
            .pad_x = base.padding_x,
            .pad_y = base.padding_y,
            .border_color = base.color,
            .float_style = if (base.style) |*style| style else null,
        };

        for (self.config.float_match_rules) |*rule| {
            if (!self.titleMatchesPattern(rule.pattern, title)) continue;
            applyFloatMatchRule(&result, &rule.visual);
        }

        if (kind == .adhoc and !floatStyleShowsTitle(result.float_style)) {
            if (title) |value| {
                if (value.len > 0) {
                    if (floatStyleShowsTitle(if (self.config.float_named_defaults.style) |*style| style else null)) {
                        result.float_style = if (self.config.float_named_defaults.style) |*style| style else null;
                    } else {
                        result.float_style = &adhoc_title_style;
                    }
                }
            }
        }

        return result;
    }

    /// Get float definition by key from active layout
    pub fn getLayoutFloatByKey(self: *const State, key: u8) ?*const core.LayoutFloatDef {
        for (self.active_layout_floats) |*f| {
            if (f.key == key) return f;
        }
        return null;
    }
    pub const MouseDragSplitResize = struct {
        split: *layout_mod.LayoutNode.Split,
        first_anchor_uuid: [32]u8,
        second_anchor_uuid: [32]u8,
        dir: layout_mod.SplitDir,
        x: u16,
        y: u16,
        w: u16,
        h: u16,
    };

    pub const MouseDragFloatMove = struct {
        uuid: [32]u8,
        start_x: u16,
        start_y: u16,
        orig_x: u16,
        orig_y: u16,
    };

    pub const MouseDragFloatResize = struct {
        uuid: [32]u8,
        edge_mask: u8,
        start_x: u16,
        start_y: u16,
        orig_x: u16,
        orig_y: u16,
        orig_w: u16,
        orig_h: u16,
    };

    pub const MouseDrag = union(enum) {
        none,
        split_resize: MouseDragSplitResize,
        float_move: MouseDragFloatMove,
        float_resize: MouseDragFloatResize,
    };

    allocator: std.mem.Allocator,
    config: core.Config,
    pop_config: pop.PopConfig,
    ses_config: core.SesConfig,
    runtime: *FrontendRuntime,
    frontend_view: ?frontend_core.SessionView,
    active_layout_floats: []const core.LayoutFloatDef,
    /// Deep-owned backing slice for floats loaded from an explicit `--config` /
    /// `applyLayoutDef` call whose `LayoutDef` was freed after startup.
    owned_layout_floats: ?[]core.LayoutFloatDef = null,
    host_focused: bool = true,
    view: TerminalViewState,
    float_ui: std.AutoHashMap([32]u8, FloatUiState),

    /// Which chip each family is showing, keyed by the family root.
    ///
    /// Not in `float_ui`: that is rebuilt from the session snapshot whenever
    /// the set of floats changes, and adding a sub-float is exactly such a
    /// change -- the frame would snap back to the parent the moment a child
    /// opened. An absent entry means chip 0.
    family_shown: std.AutoHashMap([32]u8, u8),
    running: bool,
    needs_render: bool,
    last_input_ms: i64 = 0,
    /// Whether SES has been told this config's pane-name dictionary on the
    /// current connection. Reset on disconnect so a reconnect re-sends it.
    name_pool_sent: bool = false,
    /// Key of the last pane aux the sync tick sent, and when.
    aux_sent_key: u64 = 0,
    aux_sent_ms: i64 = 0,
    force_full_render: bool,
    /// When true, keyboard input is broadcast to every split pane in the
    /// active tab (tmux `synchronize-panes`). Toggled by pane.sync_toggle.
    sync_input: bool = false,
    /// When set, the tiled pane with this uuid is zoomed to full tab bounds
    /// (tmux `resize-pane -Z`). Local view state — resets on reattach. Toggled
    /// by pane.zoom; auto-cleared by any layout-mutating operation.
    zoomed_pane_uuid: ?[32]u8 = null,
    /// Pane focused before the current one. Feeds `hexe.pane("last")`.
    prev_focused_pane_uuid: ?[32]u8 = null,
    /// Keyboard copy-mode (tmux copy-mode): a cursor over the focused pane that
    /// drives the shared mouse_selection machinery. When active, input is
    /// captured for navigation/selection instead of forwarded to the pane.
    copy_mode: CopyMode = .{},
    search_mode: pane_search.PaneSearch = .{},
    /// When true, force cursor visible on next render (set after float death)
    cursor_needs_restore: bool,
    /// One-shot cursor snapshot restored after transient CLI float exits.
    cursor_restore_snapshot: ?CursorSnapshot,
    /// Cursor colour last pushed to the HOST terminal for a palette namespace,
    /// and whether anything was pushed at all. OSC 12 is global to the
    /// terminal, so this is emitted only on change and undone on teardown.
    cursor_color: ?core.palette.RGB = null,
    cursor_color_set: bool = false,
    outer_cwd: [std.fs.max_path_bytes]u8 = undefined,
    outer_cwd_len: usize = 0,
    last_mouse_x: ?u16 = null,
    last_mouse_y: ?u16 = null,
    /// Set when `requestSystemClipboard` was called to refresh the host clipboard
    /// cache (rather than paste into the focused pane).
    pending_clipboard_refresh: bool = false,
    host_colors: host_colors_mod.HostColors = .{},
    term_width: u16,
    term_height: u16,
    status_height: u16,
    margin_top: u16,
    margin_bottom: u16,
    margin_left: u16,
    margin_right: u16,
    layout_x: u16,
    layout_y: u16,
    layout_width: u16,
    layout_height: u16,
    margin_osc_sent: bool = false,
    last_z0_sig: u64 = 0,
    last_z0_cursor_sig: u64 = 0,
    last_z0_valid: bool = false,
    renderer: Renderer,
    notifications: NotificationManager,
    overlays: OverlayManager,
    /// Named rectangles anything may draw into, placed through the API.
    drawings: drawings_mod.Registry,
    /// Persistent sparse transparent overlay engine (e.g. pixy spark).
    overlay_engine: overlay_engine_mod.OverlayEngine,
    popups: pop.PopupManager,
    pending_action: ?PendingAction,
    /// Stand-in layout handed out by `currentLayout()` while the session has
    /// no tab (the startup chooser). It stays empty — splitCount() 0, no
    /// focused pane — so the loop's per-frame helpers are no-ops instead of
    /// indexing an empty tab list.
    empty_layout: Layout,
    /// Bare `hexe` / interactive `hexe attach` chooser is on screen and no tab
    /// exists yet. While set, the loop must NOT create its fallback tab and the
    /// renderer must draw the MUX popup only — the answer decides what the
    /// session becomes.
    startup_choice_pending: bool,
    startup_chooser_mode: state_types.ChooserMode,
    startup_show_all: bool,
    startup_initial_filter: [64]u8,
    startup_initial_filter_len: usize,
    startup_kill_target: [8]u8,
    startup_kill_name: [64]u8,
    startup_kill_name_len: usize,
    /// Session-id prefixes of the attach candidates offered by the chooser,
    /// in the order their labels were listed.
    startup_attach_ids: [64][8]u8,
    startup_attach_names: [64][64]u8,
    startup_attach_name_lens: [64]usize,
    startup_attach_count: usize,
    /// Saved-layout picker entries (shared by in-mux layout.load and startup chooser).
    saved_layouts: [64]@import("layout_picker.zig").SavedLayoutItem = undefined,
    saved_layout_count: usize = 0,
    saved_layout_selected: ?usize = null,
    saved_layout_delete_idx: ?usize = null,
    /// Attention picker entries (pane UUIDs listed in the open attention picker).
    attention_uuids: [64][32]u8 = undefined,
    attention_count: usize = 0,
    html_server: html_server_mod.HtmlServer = .{},
    html_serve_target: ?html_server_mod.ServeTarget = null,
    /// Recorded before teardown so `main.zig` can print a styled banner to
    /// `real_stderr` after restoring the terminal screen.
    exit_summary: state_types.ExitSummary,
    exit_from_shell_death: bool,
    pending_exit_intent: bool,
    /// Request id of the exit_intent the confirmation popup is answering, echoed
    /// back so SES can match it to the CLI that is blocked on it.
    pending_exit_intent_request_id: u32,
    /// If non-zero and in the future, skip confirm_on_exit for the next last-pane death.
    exit_intent_deadline_ms: i64,
    /// If true, respawn the focused pane after handling input
    needs_respawn: bool,
    skip_dead_check: bool,
    pending_pop_response: bool,
    pending_pop_scope: pop.Scope,
    pending_pop_tab: usize,
    pending_pop_pane: ?*Pane,

    osc_reply_target_uuid: ?[32]u8,
    osc_reply_targets: std.ArrayList([32]u8),
    osc_reply_target_enqueued_ms: std.ArrayList(i64),
    osc_reply_buf: std.ArrayList(u8),
    osc_reply_in_progress: bool,
    osc_reply_prev_esc: bool,

    csi_reply_target_uuid: ?[32]u8,
    csi_reply_targets: std.ArrayList([32]u8),
    csi_reply_target_enqueued_ms: std.ArrayList(i64),
    csi_reply_buf: std.ArrayList(u8),
    csi_reply_in_progress: bool,

    mux_vt_write_queue: VtWriteQueue,
    /// Background runner for every external command the render path needs
    /// (statusbar segments, float titles, `when` conditions, git, sudo).
    /// Driven once per event-loop iteration; the render path only ever reads
    /// its last completed values, so a slow command can never stall a frame.
    async_cmds: core.async_cmd.AsyncCmdCache,
    /// Content for regions painted by an external program. Same contract as
    /// `async_cmds`: the render path reads only completed responses, so a slow
    /// or dead painter costs a stale region rather than a frame.
    regions: core.regions.Registry,
    /// Headless terminals backing surface-mode regions, one per region.
    region_surfaces: @import("region_render.zig").SurfaceCache,
    /// Outer host terminal extended OSC capabilities (`TERM_EXT_OSC` / OSC 44000).
    outer_ext_caps: core.outer_caps.OuterExtOscCaps = .{},
    /// Differential OSC 44200 frosted layer state for hexe's status bar.
    status_layers: status_layers_mod.StatusLayerState,
    /// OSC 44700 temporal gesture & modal layer sync with outer host terminal.
    gesture_sync: gesture_sync_mod.GestureSyncState,
    dnd_drop: dnd_drop_mod.DndDropState,
    /// Proxied OSC 44200/44300 layers emitted by apps inside child panes.
    pane_layer_proxy: core.pane_layers.PaneLayerProxy = .{},
    /// The control socket, once a session name exists to name it after.
    api_server: ?@import("api_server.zig").ApiServer = null,
    /// Whether the configured plugins have been started for this session.
    plugins_started: bool = false,
    /// True while a Lua callback or control-socket API handler is on the stack;
    /// `config.reload` defers via `pending_config_reload` instead of closing
    /// the executing LuaRuntime mid-call.
    in_lua_call: bool = false,
    pending_config_reload: bool = false,
    /// What the caller currently being served may do. Full authority except
    /// while a scoped socket's request is in flight; the loop is single
    /// threaded, so this is a stack discipline rather than shared state.
    api_grant: core.access.Set = core.access.Set.all,
    /// Set while serving a request that arrived on a pane's own socket: every
    /// selector resolves to this pane or to nothing.
    api_pane_scope: ?[32]u8 = null,
    /// One scoped control socket per plugin, each with its own grant.
    plugin_servers: std.ArrayList(api_server.ApiServer) = .empty,
    /// One per pane on screen, bound by `syncPaneServers`.
    pane_servers: std.ArrayList(api_server.ApiServer) = .empty,
    /// Plugins that declared `stream` and so may be handed a pane's bytes.
    /// Kept (rather than spawned and forgotten) because their pipes are the
    /// channel.
    stream_plugins: std.ArrayList(stream_attach.Attachable) = .empty,

    /// Whether something has claimed it is capturing a pane. See capture.zig.
    capture: capture_mod.Capture = .{},
    /// Resumable non-blocking reader for the SES VT stream. Reset whenever
    /// the VT connection is replaced (loop_watchers arms a new node).
    mux_vt_reader: @import("frontend_core").MuxVtReader = .{},
    mux_vt_write_overflow_notified: bool,

    // Partial terminal input sequence retained across reads.
    stdin_tail: std.ArrayList(u8) = .empty,
    stdin_discard_osc: bool = false,
    stdin_discard_prev_esc: bool = false,

    // Track bracketed paste mode to suppress keycast during paste
    in_bracketed_paste: bool = false,
    bracketed_paste_target_uuid: ?[32]u8 = null,
    bracketed_paste_buf: std.ArrayList(u8) = .empty,

    /// When a lone trailing escape must be delivered as a key press after all.
    held_escape_deadline_ms: i64 = 0,
    /// Set while that held escape is being delivered, so it is not held again.
    delivering_held_escape: bool = false,

    // Terminal capability query lifecycle for custom event loop mode.
    terminal_query_in_flight: bool = false,
    terminal_query_deadline_ms: i64 = 0,
    terminal_caps_ready: bool = false,
    terminal_query_timed_out: bool = false,

    // Drop one stdin batch after focus handoff to a newly spawned float, so the
    // key that triggered the float cannot leak into it.
    //
    // TIME-BOUNDED on purpose. This used to be a plain "drop the next batch"
    // flag with no expiry: when a float opened without a trailing trigger key
    // (every `hexe mux float` from a shell, and any float the user does not type
    // into immediately) the flag stayed armed and silently ate the next thing
    // typed — seconds or minutes later, a completely unrelated keystroke batch.
    // That is the "I typed a command and nothing happened" / "the first key I
    // press after a float does nothing" unreliability. Leftover trigger bytes
    // are already in the tty buffer when the float opens, so they always land
    // within a few ms; anything arriving after this deadline is genuine input
    // and must be delivered.
    drop_input_until_ms: i64 = 0,

    pending_float_requests: std.AutoHashMap([32]u8, PendingFloatRequest),
    pending_startup_cmds: std.AutoHashMap([32]u8, PendingStartupCommand),

    mouse_selection: mouse_selection.MouseSelection,
    mouse_selection_last_autoscroll_ms: i64,

    mouse_drag: MouseDrag,

    // Float title rename (inline editing)
    float_rename_uuid: ?[32]u8,
    float_rename_buf: std.ArrayList(u8),

    // Tab rename (inline editing). While active, keystrokes edit the tab name
    // live in the projection (so the tab bar reflects them with no special
    // render path); Enter persists to SES, Esc restores the original.
    tab_rename_index: ?usize = null,
    tab_rename_buf: std.ArrayList(u8) = .empty,
    tab_rename_original: std.ArrayList(u8) = .empty,

    // Title click counter (for double-click rename)
    mouse_title_last_ms: i64,
    mouse_title_click_count: u8,
    mouse_title_last_uuid: ?[32]u8,
    mouse_title_last_x: u16,
    mouse_title_last_y: u16,

    mouse_click_last_ms: i64,
    mouse_click_count: u8,
    mouse_click_last_pane_uuid: ?[32]u8,
    mouse_click_last_x: u16,
    mouse_click_last_y: u16,

    // Keybinding timers (hold/double-tap delayed press)
    key_timers: std.ArrayList(PendingKeyTimer),

    // What each recent press actually wrote to its pane, for releaseAllowed.
    sent_presses: [sent_press_slots]?SentPress = @splat(null),
    sent_press_next: usize = 0,

    // Scroll acceleration tracking
    scroll_repeat_count: u8 = 0,
    last_scroll_key: u8 = 0, // 5=pageup, 6=pagedown
    last_scroll_time_ms: i64 = 0,

    pub fn init(
        allocator: std.mem.Allocator,
        width: u16,
        height: u16,
        log_level: ?core.logging.Level,
        log_file: ?[]const u8,
        connect_options: core.FrontendConnectOptions,
    ) !State {
        const cfg = core.Config.load(allocator);
        core.vt.setDefaultScrollbackMb(cfg.scrollback);
        // Before any pane exists: every NamespaceTable seeds itself from these.
        core.palette.default_enabled = cfg.palette_namespaces;
        core.palette.default_osc = if (core.palette.isReservedOsc(cfg.palette_osc)) blk: {
            core.logging.warn("palette", "palette.osc {d} is reserved; using {d}", .{
                cfg.palette_osc, core.palette.DEFAULT_OSC,
            });
            break :blk core.palette.DEFAULT_OSC;
        } else cfg.palette_osc;
        // Bind the live query API onto the `hexe` table the config already
        // built. Done after load so callbacks registered during load can call
        // it, and once per runtime rather than per evaluation.
        if (cfg._lua_runtime) |rt| lua_api.install(rt);
        const pop_cfg = pop.PopConfig.load(allocator);
        const ses_cfg = core.SesConfig.load(allocator);

        const layout_floats = resolveLayoutFloats(allocator, &cfg, &ses_cfg);

        const outer_caps = core.outer_caps.OuterExtOscCaps.fromEnv();
        pane_output.setOuterExtCaps(outer_caps);
        const floating_bar = cfg.tabs.status.enabled and cfg.tabs.status.floating and cfg.tabs.status.layer != .off and outer_caps.has_44200;
        const status_h: u16 = if (cfg.tabs.status.enabled and !floating_bar) 1 else 0;
        const eff_margin = computeEffectiveMargin(cfg.margin, width, height, status_h);
        const layout_w = width -| eff_margin.left -| eff_margin.right;
        const layout_h = height -| eff_margin.top -| eff_margin.bottom -| status_h;

        const uuid = core.ipc.generateUuid();
        // A configured dictionary wins over the built-in Greek pool. Uniqueness
        // is SES's to enforce — it resolves a collision on register and tells us
        // the name it settled on — so this only has to choose a candidate.
        const session_name = core.ipc.generateSessionName();
        const session_name_owned: ?[]const u8 = if (cfg.names.session) |pool| blk: {
            const Never = struct {
                fn taken(_: void, _: []const u8) bool {
                    return false;
                }
            };
            break :blk core.names.pick(allocator, pool, cfg.names.order, cfg.names.suffix, {}, Never.taken) catch null;
        } else null;
        defer if (session_name_owned) |n| allocator.free(n);
        const runtime = try FrontendRuntime.createTerminal(allocator, uuid, session_name_owned orelse session_name, log_level, log_file, connect_options);
        errdefer runtime.destroy();

        return .{
            .allocator = allocator,
            .config = cfg,
            .pop_config = pop_cfg,
            .ses_config = ses_cfg,
            .runtime = runtime,
            .frontend_view = null,
            .active_layout_floats = layout_floats,
            .view = TerminalViewState.init(),
            .float_ui = std.AutoHashMap([32]u8, FloatUiState).init(allocator),
            .family_shown = std.AutoHashMap([32]u8, u8).init(allocator),
            .running = true,
            .needs_render = true,
            .force_full_render = true,
            .cursor_needs_restore = false,
            .cursor_restore_snapshot = null,
            .term_width = width,
            .term_height = height,
            .status_height = status_h,
            .margin_top = eff_margin.top,
            .margin_bottom = eff_margin.bottom,
            .margin_left = eff_margin.left,
            .margin_right = eff_margin.right,
            .layout_x = eff_margin.left,
            .layout_y = eff_margin.top,
            .layout_width = layout_w,
            .layout_height = layout_h,
            .renderer = try Renderer.init(allocator, width, height),
            .notifications = NotificationManager.initWithConfig(allocator, pop_cfg.carrier.notification),
            .overlays = OverlayManager.init(allocator),
            .drawings = drawings_mod.Registry.init(allocator),
            .overlay_engine = overlay_engine_mod.OverlayEngine.init(allocator),
            .popups = pop.PopupManager.init(allocator),
            .pending_action = null,
            .empty_layout = Layout.init(allocator, 0, 0),
            .startup_choice_pending = false,
            .startup_chooser_mode = .none,
            .startup_show_all = false,
            .startup_initial_filter = @splat(0),
            .startup_initial_filter_len = 0,
            .startup_kill_target = @splat(0),
            .startup_kill_name = @splat(0),
            .startup_kill_name_len = 0,
            .startup_attach_ids = @splat(@splat(0)),
            .startup_attach_names = @splat(@splat(0)),
            .startup_attach_name_lens = @splat(0),
            .startup_attach_count = 0,
            .exit_summary = .{},
            .exit_from_shell_death = false,
            .pending_exit_intent = false,
            .pending_exit_intent_request_id = 0,
            .exit_intent_deadline_ms = 0,
            .needs_respawn = false,
            .skip_dead_check = false,
            .pending_pop_response = false,
            .pending_pop_scope = .mux,
            .pending_pop_tab = 0,
            .pending_pop_pane = null,

            .osc_reply_target_uuid = null,
            .osc_reply_targets = .empty,
            .osc_reply_target_enqueued_ms = .empty,
            .osc_reply_buf = .empty,
            .osc_reply_in_progress = false,
            .osc_reply_prev_esc = false,

            .csi_reply_target_uuid = null,
            .csi_reply_targets = .empty,
            .csi_reply_target_enqueued_ms = .empty,
            .csi_reply_buf = .empty,
            .csi_reply_in_progress = false,

            .mux_vt_write_queue = .{},
            .async_cmds = core.async_cmd.AsyncCmdCache.init(allocator),
            .regions = core.regions.Registry.init(allocator),
            .region_surfaces = @import("region_render.zig").SurfaceCache.init(allocator),
            .outer_ext_caps = outer_caps,
            .status_layers = status_layers_mod.StatusLayerState.init(allocator),
            .gesture_sync = gesture_sync_mod.GestureSyncState.init(allocator),
            .dnd_drop = dnd_drop_mod.DndDropState.init(allocator),
            .mux_vt_write_overflow_notified = false,

            .held_escape_deadline_ms = 0,
            .delivering_held_escape = false,

            .terminal_query_in_flight = false,
            .terminal_query_deadline_ms = 0,
            .terminal_caps_ready = false,
            .terminal_query_timed_out = false,
            .host_colors = .{},
            .drop_input_until_ms = 0,

            .pending_float_requests = std.AutoHashMap([32]u8, PendingFloatRequest).init(allocator),
            .pending_startup_cmds = std.AutoHashMap([32]u8, PendingStartupCommand).init(allocator),

            .mouse_selection = .{},
            .mouse_selection_last_autoscroll_ms = 0,

            .mouse_drag = .none,

            .float_rename_uuid = null,
            .float_rename_buf = .empty,

            .mouse_title_last_ms = 0,
            .mouse_title_click_count = 0,
            .mouse_title_last_uuid = null,
            .mouse_title_last_x = 0,
            .mouse_title_last_y = 0,

            .mouse_click_last_ms = 0,
            .mouse_click_count = 0,
            .mouse_click_last_pane_uuid = null,
            .mouse_click_last_x = 0,
            .mouse_click_last_y = 0,

            .key_timers = .empty,
        };
    }

    pub fn beginFloatRename(self: *State, pane: *Pane) void {
        // The border always displays the family root's title, so rename the
        // root rather than an individual sub-float chip.
        const target: *Pane = if (self.familyRootOf(pane)) |root|
            self.findPaneByUuid(root) orelse pane
        else
            pane;
        const title = self.paneFloatTitle(target) orelse return;
        if (title.len == 0) return;

        self.float_rename_uuid = target.uuid;
        self.float_rename_buf.clearRetainingCapacity();

        const cap: usize = 64;
        const slice = title[0..@min(title.len, cap)];
        self.float_rename_buf.appendSlice(self.allocator, slice) catch |err| {
            core.logging.logError("terminal", "failed to initialize float rename buffer", err);
            self.float_rename_uuid = null;
            self.notifications.show("Rename failed");
            self.needs_render = true;
            return;
        };
        self.needs_render = true;
    }

    pub fn clearFloatRename(self: *State) void {
        self.float_rename_uuid = null;
        self.float_rename_buf.clearRetainingCapacity();
        self.needs_render = true;
    }

    pub fn beginTabRename(self: *State) void {
        const idx = self.activeTabIndex();
        const current = self.runtime.tabName(idx) orelse "";
        self.tab_rename_buf.clearRetainingCapacity();
        self.tab_rename_original.clearRetainingCapacity();
        const cap: usize = 64;
        const slice = current[0..@min(current.len, cap)];
        self.tab_rename_buf.appendSlice(self.allocator, slice) catch {
            self.notifications.show("Rename failed");
            self.needs_render = true;
            return;
        };
        self.tab_rename_original.appendSlice(self.allocator, current) catch {};
        self.tab_rename_index = idx;
        self.needs_render = true;
    }

    /// Append typed text to the tab rename buffer and reflect it live.
    pub fn appendTabRenameText(self: *State, text: []const u8) void {
        const idx = self.tab_rename_index orelse return;
        const max_len: usize = 64;
        if (self.tab_rename_buf.items.len >= max_len) return;
        const remaining = max_len - self.tab_rename_buf.items.len;
        const n = @min(text.len, remaining);
        self.tab_rename_buf.appendSlice(self.allocator, text[0..n]) catch return;
        _ = self.runtime.setTabName(idx, self.tab_rename_buf.items);
        self.needs_render = true;
    }

    pub fn backspaceTabRename(self: *State) void {
        const idx = self.tab_rename_index orelse return;
        if (self.tab_rename_buf.items.len > 0) {
            _ = self.tab_rename_buf.pop();
            _ = self.runtime.setTabName(idx, self.tab_rename_buf.items);
            self.needs_render = true;
        }
    }

    pub fn commitTabRename(self: *State) void {
        const idx = self.tab_rename_index orelse return;
        const new_name = std.mem.trim(u8, self.tab_rename_buf.items, " \t\r\n");
        if (new_name.len > 0) {
            _ = self.runtime.setTabName(idx, new_name);
            if (self.runtime.tabUuid(idx)) |tab_uuid| {
                self.runtime.sessionRenameTab(tab_uuid, new_name) catch |err| {
                    core.logging.logError("terminal", "tab rename SES sync failed", err);
                };
            }
        } else {
            // Empty name — restore the original.
            _ = self.runtime.setTabName(idx, self.tab_rename_original.items);
        }
        self.tab_rename_index = null;
        self.renderer.invalidate();
        self.force_full_render = true;
        self.needs_render = true;
    }

    pub fn cancelTabRename(self: *State) void {
        const idx = self.tab_rename_index orelse return;
        _ = self.runtime.setTabName(idx, self.tab_rename_original.items);
        self.tab_rename_index = null;
        self.needs_render = true;
    }

    pub fn isTabRenameActive(self: *const State) bool {
        return self.tab_rename_index != null;
    }

    /// Toggle zoom (maximize) of the focused tiled pane to full tab bounds.
    pub fn toggleZoom(self: *State) void {
        if (self.zoomed_pane_uuid != null) {
            self.clearZoom();
            return;
        }
        // Only tiled panes zoom; ignore when a float is focused or there is
        // nothing to maximize over.
        if (self.activeFloatingIndex() != null) return;
        const layout = self.currentLayout();
        if (layout.splitCount() <= 1) return;
        const pane = layout.getFocusedPane() orelse return;
        pane.resize(self.layout_x, self.layout_y, self.layout_width, self.layout_height) catch |err| {
            core.logging.logError("terminal", "zoom resize failed", err);
            return;
        };
        self.zoomed_pane_uuid = pane.uuid;
        self.renderer.invalidate();
        self.force_full_render = true;
        self.needs_render = true;
        self.notifications.showFor("Zoom: ON", 900);
    }

    /// Restore normal tiled geometry if a pane is currently zoomed.
    pub fn clearZoom(self: *State) void {
        if (self.zoomed_pane_uuid == null) return;
        self.zoomed_pane_uuid = null;
        // Recompute the split tree geometry, resizing every pane back.
        self.currentLayout().setBounds(self.layout_x, self.layout_y, self.layout_width, self.layout_height);
        self.renderer.invalidate();
        self.force_full_render = true;
        self.needs_render = true;
        self.notifications.showFor("Zoom: OFF", 900);
    }

    /// Silently drop zoom state without a notification or recalc — used by
    /// layout-mutating operations that will recompute geometry themselves.
    pub fn dropZoom(self: *State) void {
        self.zoomed_pane_uuid = null;
    }

    /// Reconcile zoom with the current layout. The uuid is a bare key with no
    /// owner: nothing dropped it when the zoomed pane exited (the renderer then
    /// matches no pane and draws an empty tab), and `Layout.resize` hands the
    /// zoomed pane its small tiled rect back while zoom stays on.
    /// Push the configured side-panel widths into every tab's layout and
    /// re-place the panes.
    ///
    /// Layout does not read config, so this is the one place the two meet. Safe
    /// to call repeatedly: it recalculates from the same inputs.
    pub fn applyDecorInsets(self: *State) void {
        const left = self.config.decor.leftInset();
        const right = self.config.decor.rightInset();
        for (self.view.tab_views.items) |*tab| {
            tab.layout.decor_left = left;
            tab.layout.decor_right = right;
            tab.layout.recalculateLayout();
        }
        self.revalidateZoom();
    }

    /// A tab view with the side panels already reserved.
    ///
    /// Every tab is born through here rather than through `TabView.init`
    /// directly: tabs are created from six places (new tab, session open,
    /// reattach, restore) and a site that forgot the insets would hand the
    /// programs in that tab the panels' columns as if they were free.
    pub fn computeEffectiveMargin(
        cfg: core.Config.MarginConfig,
        cols: u16,
        rows: u16,
        status_h: u16,
    ) core.Config.MarginConfig {
        if (cfg.isZero()) return .{};
        const min_w: u32 = 20 + @as(u32, cfg.left) + @as(u32, cfg.right);
        const min_h: u32 = 8 + @as(u32, cfg.top) + @as(u32, cfg.bottom) + @as(u32, status_h);
        if (cols < min_w or rows < min_h) return .{};
        return cfg;
    }

    pub fn statusBarRow(self: *const State) u16 {
        return self.term_height -| 1 -| self.margin_bottom;
    }

    pub fn statusBarX(self: *const State) u16 {
        return self.layout_x;
    }

    pub fn statusBarWidth(self: *const State) u16 {
        return self.layout_width;
    }

    pub fn recomputeLayoutBounds(self: *State) void {
        const floating_bar = self.config.tabs.status.enabled and self.config.tabs.status.floating and self.config.tabs.status.layer != .off and self.outer_ext_caps.has_44200;
        const status_h: u16 = if (self.config.tabs.status.enabled and !floating_bar) 1 else 0;
        const eff = computeEffectiveMargin(self.config.margin, self.term_width, self.term_height, status_h);
        self.status_height = status_h;
        self.margin_top = eff.top;
        self.margin_bottom = eff.bottom;
        self.margin_left = eff.left;
        self.margin_right = eff.right;
        self.layout_x = eff.left;
        self.layout_y = eff.top;
        self.layout_width = self.term_width -| eff.left -| eff.right;
        self.layout_height = self.term_height -| eff.top -| eff.bottom -| status_h;

        for (self.view.tab_views.items) |*tab| {
            tab.layout.setBounds(self.layout_x, self.layout_y, self.layout_width, self.layout_height);
        }
        self.revalidateZoom();
        self.resizeFloatingPanes();
    }

    pub fn newTabView(self: *State) TabView {
        var tab = TabView.init(self.allocator, self.layout_width, self.layout_height, self.pop_config.carrier.notification);
        tab.layout.x = self.layout_x;
        tab.layout.y = self.layout_y;
        tab.layout.decor_left = self.config.decor.leftInset();
        tab.layout.decor_right = self.config.decor.rightInset();
        return tab;
    }

    pub fn revalidateZoom(self: *State) void {
        const zu = self.zoomed_pane_uuid orelse return;
        const layout = self.currentLayout();
        const pane = layout.splits.get(zu) orelse {
            self.zoomed_pane_uuid = null;
            layout.setBounds(self.layout_x, self.layout_y, self.layout_width, self.layout_height);
            return;
        };
        pane.resize(self.layout_x, self.layout_y, self.layout_width, self.layout_height) catch |err| {
            core.logging.logError("terminal", "zoom re-apply resize failed", err);
            self.zoomed_pane_uuid = null;
            layout.setBounds(self.layout_x, self.layout_y, self.layout_width, self.layout_height);
        };
    }

    /// Enter keyboard copy-mode over the focused tiled pane.
    pub fn enterCopyMode(self: *State) void {
        if (self.activeFloatingIndex() != null) return; // tiled panes only (v1)
        if (self.currentLayout().getFocusedPane() == null) return;
        self.copy_mode = .{ .active = true, .x = 0, .y = 0, .selecting = false };
        self.notifications.showFor("Copy mode: hjkl/arrows move · v select · y yank · Esc exit", 2500);
        self.needs_render = true;
    }

    /// Move the copy-mode cursor, extending the selection if one is active.
    pub fn copyMove(self: *State, dx: i16, dy: i16) void {
        if (!self.copy_mode.active) return;
        const pane = self.currentLayout().getFocusedPane() orelse return;
        const max_x = if (pane.width > 0) pane.width - 1 else 0;
        const max_y = if (pane.height > 0) pane.height - 1 else 0;
        self.copy_mode.x = clampAdd(self.copy_mode.x, dx, max_x);
        self.copy_mode.y = clampAdd(self.copy_mode.y, dy, max_y);
        if (self.copy_mode.selecting) {
            self.mouse_selection.update(pane, self.copy_mode.x, self.copy_mode.y);
        }
        self.needs_render = true;
    }

    /// Start (or restart) a selection anchored at the current cursor.
    pub fn copyToggleSelect(self: *State) void {
        if (!self.copy_mode.active) return;
        const pane = self.currentLayout().getFocusedPane() orelse return;
        if (self.copy_mode.selecting) {
            self.mouse_selection.clear();
            self.copy_mode.selecting = false;
        } else {
            self.mouse_selection.begin(self.activeTabIndex(), pane.uuid, pane, self.copy_mode.x, self.copy_mode.y);
            self.copy_mode.selecting = true;
        }
        self.needs_render = true;
    }

    /// Yank the current selection to the system clipboard and exit copy-mode.
    pub fn copyYank(self: *State) void {
        if (!self.copy_mode.active) return;
        defer self.exitCopyMode();
        if (!self.copy_mode.selecting) return;
        const pane = self.currentLayout().getFocusedPane() orelse return;
        self.mouse_selection.update(pane, self.copy_mode.x, self.copy_mode.y);
        self.mouse_selection.finish();
        const range = self.mouse_selection.bufRangeForPane(self.activeTabIndex(), pane) orelse return;
        const bytes = mouse_selection.extractText(self.allocator, pane, range) catch return;
        defer self.allocator.free(bytes);
        if (bytes.len == 0) return;
        const stdout = std.Io.File.stdout();
        var io_buf: [256]u8 = undefined;
        var writer = stdout.writerStreaming(core.compat.io(), &io_buf);
        self.renderer.vx.copyToSystemClipboard(&writer.interface, bytes, self.allocator) catch return;
        writer.interface.flush() catch return;
        self.notifications.showFor("Copied selection", 1200);
        self.overlay_engine.noteYank(self, pane, bytes.len, core.compat.milliTimestamp());
    }

    pub fn exitCopyMode(self: *State) void {
        self.copy_mode = .{};
        self.mouse_selection.clear();
        self.renderer.invalidate();
        self.force_full_render = true;
        self.needs_render = true;
    }

    pub fn isCopyModeActive(self: *const State) bool {
        return self.copy_mode.active;
    }

    // ── Scrollback search (PLAN 3.3) ──────────────────────────────────────────

    /// Enter scrollback-search over the focused pane.
    pub fn enterSearchMode(self: *State) void {
        if (self.activeFloatingIndex() != null) return;
        if (self.currentLayout().getFocusedPane() == null) return;
        self.search_mode.enter();
        self.notifications.showFor("Search: type · Enter search · n/N next/prev · Esc exit", 2500);
        self.needs_render = true;
    }

    pub fn searchAppend(self: *State, text: []const u8) void {
        self.search_mode.appendText(self.allocator, text);
        self.needs_render = true;
    }

    pub fn searchBackspace(self: *State) void {
        self.search_mode.backspace();
        self.needs_render = true;
    }

    /// Run the typed query against the focused pane's scrollback.
    pub fn searchRun(self: *State) void {
        const pane = self.currentLayout().getFocusedPane() orelse {
            self.exitSearchMode();
            return;
        };
        const count = self.search_mode.run(self.allocator, pane);
        if (count == 0) self.notifications.showFor("No matches", 1500);
        self.markSearchDirty();
    }

    pub fn searchNext(self: *State) void {
        const pane = self.currentLayout().getFocusedPane() orelse return;
        self.search_mode.next(self.allocator, pane);
        self.markSearchDirty();
    }

    pub fn searchPrev(self: *State) void {
        const pane = self.currentLayout().getFocusedPane() orelse return;
        self.search_mode.prev(self.allocator, pane);
        self.markSearchDirty();
    }

    /// Tear down search. MUST be called before the focused pane can change
    /// (tab switch, pane close, reattach) — the search holds a screen pointer.
    pub fn exitSearchMode(self: *State) void {
        self.search_mode.exit();
        self.markSearchDirty();
    }

    pub fn isSearchActive(self: *const State) bool {
        return self.search_mode.active;
    }

    fn markSearchDirty(self: *State) void {
        self.renderer.invalidate();
        self.force_full_render = true;
        self.needs_render = true;
    }

    fn removeQueuedPaneReplyTargets(
        uuids: *std.ArrayList([32]u8),
        enqueued_ms: *std.ArrayList(i64),
        pane_uuid: [32]u8,
    ) void {
        var i: usize = 0;
        while (i < uuids.items.len) {
            if (std.mem.eql(u8, &uuids.items[i], &pane_uuid)) {
                _ = uuids.orderedRemove(i);
                if (i < enqueued_ms.items.len) {
                    _ = enqueued_ms.orderedRemove(i);
                }
                continue;
            }
            i += 1;
        }
    }

    pub fn clearTransientPaneState(self: *State, pane: *const Pane) void {
        const pane_uuid = pane.uuid;

        if (self.pending_pop_pane) |pending_pane| {
            if (@intFromPtr(pending_pane) == @intFromPtr(pane)) {
                self.pending_pop_pane = null;
                if (self.pending_pop_response and self.pending_pop_scope == .pane) {
                    self.pending_pop_response = false;
                    self.pending_pop_scope = .mux;
                    self.pending_pop_tab = 0;
                    if (self.runtime.getCtlFd()) |fd| {
                        const resp = wire.PopResponse{
                            .response_type = 0,
                            .selected_idx = 0,
                        };
                        writeControlLogged(fd, .pop_response, std.mem.asBytes(&resp), "failed to send pane pop cancel response");
                    }
                }
            }
        }

        if (self.mouse_selection.pane_uuid) |uuid| {
            if (std.mem.eql(u8, &uuid, &pane_uuid)) {
                self.mouse_selection.clear();
            }
        }

        if (self.bracketed_paste_target_uuid) |uuid| {
            if (std.mem.eql(u8, &uuid, &pane_uuid)) {
                self.bracketed_paste_target_uuid = null;
                self.in_bracketed_paste = false;
                self.bracketed_paste_buf.clearRetainingCapacity();
            }
        }

        if (self.osc_reply_target_uuid) |uuid| {
            if (std.mem.eql(u8, &uuid, &pane_uuid)) {
                self.osc_reply_target_uuid = null;
                self.osc_reply_in_progress = false;
                self.osc_reply_prev_esc = false;
                self.osc_reply_buf.clearRetainingCapacity();
            }
        }
        removeQueuedPaneReplyTargets(&self.osc_reply_targets, &self.osc_reply_target_enqueued_ms, pane_uuid);

        if (self.csi_reply_target_uuid) |uuid| {
            if (std.mem.eql(u8, &uuid, &pane_uuid)) {
                self.csi_reply_target_uuid = null;
                self.csi_reply_in_progress = false;
                self.csi_reply_buf.clearRetainingCapacity();
            }
        }
        removeQueuedPaneReplyTargets(&self.csi_reply_targets, &self.csi_reply_target_enqueued_ms, pane_uuid);

        // Pane destruction invalidates any tracked search pins/screen pointer,
        // copy mode cursor, or raw `*LayoutNode.Split` divider drag pointer.
        if (self.isSearchActive()) self.exitSearchMode();
        if (self.isCopyModeActive()) self.exitCopyMode();

        if (self.dnd_drop.pending_confirm.active and std.mem.eql(u8, &self.dnd_drop.pending_confirm.pane_uuid, &pane_uuid)) {
            self.dnd_drop.pending_confirm.clear(self.allocator);
        }
        if (self.dnd_drop.hover_pane_uuid) |hu| {
            if (std.mem.eql(u8, &hu, &pane_uuid)) self.dnd_drop.hover_pane_uuid = null;
        }
        if (pane_output.activeDragOutPaneUuid()) |du| {
            if (std.mem.eql(u8, &du, &pane_uuid)) pane_output.setDragOutPaneUuid(null);
        }

        switch (self.mouse_drag) {
            .float_move => |drag| {
                if (std.mem.eql(u8, &drag.uuid, &pane_uuid)) {
                    self.mouse_drag = .none;
                    self.overlays.hideResizeInfo();
                }
            },
            .float_resize => |drag| {
                if (std.mem.eql(u8, &drag.uuid, &pane_uuid)) {
                    self.mouse_drag = .none;
                    self.overlays.hideResizeInfo();
                }
            },
            .split_resize => {
                self.mouse_drag = .none;
                self.overlays.hideResizeInfo();
            },
            .none => {},
        }

        if (self.float_rename_uuid) |uuid| {
            if (std.mem.eql(u8, &uuid, &pane_uuid)) {
                self.float_rename_uuid = null;
                self.float_rename_buf.clearRetainingCapacity();
            }
        }

        if (self.mouse_title_last_uuid) |uuid| {
            if (std.mem.eql(u8, &uuid, &pane_uuid)) {
                self.mouse_title_last_uuid = null;
                self.mouse_title_click_count = 0;
            }
        }

        if (self.mouse_click_last_pane_uuid) |uuid| {
            if (std.mem.eql(u8, &uuid, &pane_uuid)) {
                self.mouse_click_last_pane_uuid = null;
                self.mouse_click_count = 0;
            }
        }
    }

    pub fn commitFloatRename(self: *State) void {
        const uuid = self.float_rename_uuid orelse return;
        const pane = self.findPaneByUuid(uuid) orelse {
            self.clearFloatRename();
            return;
        };

        const new_title = std.mem.trim(u8, self.float_rename_buf.items, " \t\r\n");
        if (!self.setPaneFloatTitle(pane.uuid, if (new_title.len > 0) new_title else null)) {
            self.notifications.show("Rename failed");
            self.needs_render = true;
            return;
        }

        // Keep the pod's pane name separate from the float title.

        self.clearFloatRename();
        self.renderer.invalidate();
        self.force_full_render = true;
        const sync_pane: *Pane = blk: {
            if (self.activeFloatingIndex()) |afi| {
                if (afi < self.view.float_views.items.len) {
                    const active_fp = self.view.float_views.items[afi];
                    if (self.familyRootOf(active_fp)) |ar| {
                        if (std.mem.eql(u8, &ar, &pane.uuid)) break :blk active_fp;
                    }
                }
            }
            break :blk pane;
        };
        const is_active = if (self.activeFloatingIndex()) |afi|
            afi < self.view.float_views.items.len and self.view.float_views.items[afi] == sync_pane
        else
            false;
        if (!self.syncFamilyFloats(sync_pane, is_active)) {
            self.notifications.show("Rename failed: session sync rejected update");
        }
    }

    pub fn totalPaneCount(self: *const State) usize {
        var count: usize = self.view.float_views.items.len;
        for (self.view.tab_views.items) |*tab| {
            count += tab.layout.splits.count();
        }
        return count;
    }

    pub fn recordExitSummary(self: *State, kind: state_types.ExitSummary.Kind) void {
        // Keep a more specific earlier summary (e.g., explicit detach recorded
        // before the stop request is drained).
        if (self.exit_summary.kind != .none and kind == .disconnected) return;
        const uuid = self.runtime.sessionUuid();
        const name = self.runtime.sessionName();
        const nlen = @min(name.len, self.exit_summary.session_name_buf.len);
        self.exit_summary.kind = kind;
        self.exit_summary.session_uuid = uuid;
        @memcpy(self.exit_summary.session_name_buf[0..nlen], name[0..nlen]);
        self.exit_summary.session_name_len = nlen;
        self.exit_summary.pane_count = self.totalPaneCount();
    }

    pub fn showConfirmWithOptions(self: *State, pending_action: PendingAction, message: []const u8, opts: pop.ConfirmOptions) bool {
        self.pending_action = pending_action;
        self.popups.showConfirmOwned(message, opts) catch |err| {
            core.logging.logError("terminal", "failed to show confirmation popup", err);
            self.pending_action = null;
            self.notifications.show("Confirmation failed");
            self.needs_render = true;
            return false;
        };
        self.needs_render = true;
        return true;
    }

    pub fn showPickerWithOptions(
        self: *State,
        pending_action: PendingAction,
        labels: []const []const u8,
        opts: pop.PickerOptions,
    ) bool {
        self.popups.showPickerOwned(labels, opts) catch |err| {
            core.logging.logError("terminal", "failed to show picker popup", err);
            self.pending_action = null;
            self.notifications.show("Picker failed");
            self.needs_render = true;
            return false;
        };
        self.pending_action = pending_action;
        self.needs_render = true;
        return true;
    }

    pub fn showConfirmOrNotify(self: *State, pending_action: PendingAction, message: []const u8) bool {
        self.pending_action = pending_action;
        self.popups.showConfirm(message, .{}) catch |err| {
            core.logging.logError("terminal", "failed to show confirmation popup", err);
            self.pending_action = null;
            self.notifications.show("Confirmation failed");
            self.needs_render = true;
            return false;
        };
        self.needs_render = true;
        return true;
    }

    /// Like `showConfirmOrNotify` but the popup copies `message`, so callers
    /// may build it in a temporary buffer. (`showConfirm` only borrows.)
    pub fn showConfirmOwnedOrNotify(self: *State, pending_action: PendingAction, message: []const u8) bool {
        self.pending_action = pending_action;
        self.popups.showConfirmOwned(message, .{}) catch |err| {
            core.logging.logError("terminal", "failed to show confirmation popup", err);
            self.pending_action = null;
            self.notifications.show("Confirmation failed");
            self.needs_render = true;
            return false;
        };
        self.needs_render = true;
        return true;
    }

    pub fn showInputWithOptions(
        self: *State,
        pending_action: PendingAction,
        message: []const u8,
        opts: pop.InputOptions,
    ) bool {
        self.popups.showInput(message, opts) catch |err| {
            core.logging.logError("terminal", "failed to show input popup", err);
            self.pending_action = null;
            self.notifications.show("Input popup failed");
            self.needs_render = true;
            return false;
        };
        self.pending_action = pending_action;
        self.needs_render = true;
        return true;
    }

    pub fn showPickerOrNotify(
        self: *State,
        pending_action: PendingAction,
        labels: []const []const u8,
        title: []const u8,
    ) bool {
        self.popups.showPickerOwned(labels, .{ .title = title }) catch |err| {
            core.logging.logError("terminal", "failed to show picker popup", err);
            self.pending_action = null;
            self.notifications.show("Picker failed");
            self.needs_render = true;
            return false;
        };
        self.pending_action = pending_action;
        self.needs_render = true;
        return true;
    }

    /// Open the control socket for this session, if it is not open already.
    ///
    /// Deferred rather than done at init: the socket is named after the
    /// session, and the session name is not known until the frontend has
    /// registered. A frontend that cannot bind it still runs — the mux is not
    /// less useful because a control client cannot attach.
    pub fn startApiServer(self: *State) void {
        if (self.api_server != null) return;
        const session = self.runtime.sessionName();
        if (session.len == 0) return;
        self.api_server = @import("api_server.zig").ApiServer.init(self.allocator, session) catch |err| {
            core.logging.logError("terminal", "control socket unavailable", err);
            return;
        };
        self.publishSelfSocket();
    }

    /// Give every pane on screen its own socket, and take back the ones whose
    /// pane is gone.
    ///
    /// Driven off the live pane set each iteration rather than hooked into
    /// pane creation and destruction: panes appear from splits, layouts,
    /// reattach and adoption, and a hook on each is four places to forget.
    /// Comparing what exists against what is bound cannot drift.
    pub fn syncPaneServers(self: *State) void {
        if (self.api_server == null) return;

        var i: usize = 0;
        while (i < self.pane_servers.items.len) {
            const scope = self.pane_servers.items[i].pane_scope orelse @as([32]u8, @splat(0));
            if (self.findPaneByUuid(scope) == null) {
                var dead = self.pane_servers.swapRemove(i);
                dead.deinit();
                continue;
            }
            i += 1;
        }

        for (self.view.tab_views.items) |*tab| {
            var it = tab.layout.splitIterator();
            while (it.next()) |p| self.ensurePaneServer(p.*);
        }
        for (self.view.float_views.items) |p| self.ensurePaneServer(p);
    }

    fn ensurePaneServer(self: *State, pane: *Pane) void {
        for (self.pane_servers.items) |srv| {
            const scope = srv.pane_scope orelse continue;
            if (std.mem.eql(u8, &scope, &pane.uuid)) return;
        }
        const srv = api_server.ApiServer.initPane(self.allocator, pane.uuid[0..]) catch |err| {
            core.logging.logError("terminal", "could not open a pane's own socket", err);
            return;
        };
        self.pane_servers.append(self.allocator, srv) catch {
            var tmp = srv;
            tmp.deinit();
        };
    }

    /// Start the helper programs the config declared, once.
    ///
    /// After the control socket exists, so `HEXE_API_SOCKET` can point at it:
    /// a plugin's first job is to ask hexe what the session contains, and
    /// making it guess the path would be making it know hexe's layout.
    ///
    /// Detached, stdio closed, and not supervised. Restarting one that exits
    /// deliberately is a fork loop with a delay; one that wants to survive its
    /// own crashes knows better than hexe how to.
    /// Tell our own Lua which socket is ours, so the client library can refuse
    /// a connection to it.
    ///
    /// Calling your own session from inside its event loop cannot be answered:
    /// the frontend is busy running the caller. It looks like a hang and ends
    /// in a socket timeout, which says nothing about the cause.
    pub fn publishSelfSocket(self: *State) void {
        const srv = if (self.api_server) |*s| s else return;
        const rt = self.config._lua_runtime orelse return;
        _ = rt.lua.getGlobal("hexe");
        if (rt.lua.typeOf(-1) == .table) {
            _ = rt.lua.pushString(srv.path);
            rt.lua.setField(-2, "__self_socket");
        }
        rt.lua.pop(1);
    }

    pub fn startPlugins(self: *State) void {
        if (self.plugins_started) return;
        if (self.config.plugins.len == 0) {
            self.plugins_started = true;
            return;
        }
        // Waits until the session's own socket exists, which is the signal
        // that the frontend is far enough along to serve anyone at all.
        if (self.api_server == null) return;
        self.plugins_started = true;

        for (self.config.plugins) |plugin| {
            // Its own socket, carrying only what it declared. Falling back to
            // the session socket would hand a plugin everything precisely when
            // its narrower socket failed to open -- the wrong way round -- so a
            // plugin whose socket cannot be made does not start.
            const scoped = api_server.ApiServer.initScoped(
                self.allocator,
                self.runtime.sessionName(),
                .{ .plugin = plugin.name },
                plugin.access,
            ) catch |err| {
                core.logging.logError("terminal", "could not open a scoped socket for a plugin", err);
                core.logging.warn("terminal", "plugin '{s}' did not start: no scoped socket", .{plugin.name});
                continue;
            };
            self.plugin_servers.append(self.allocator, scoped) catch {
                var tmp = scoped;
                tmp.deinit();
                continue;
            };
            const sock = self.plugin_servers.items[self.plugin_servers.items.len - 1].path;

            // A plugin that may be handed a stream keeps its pipes: stdin is
            // how the bytes reach it, and stdout is how it types back if it
            // also holds `typing`. Everything else is spawned and forgotten.
            const wants_stream = plugin.access.has(.stream);

            var env_map = core.compat.getEnvMap(self.allocator) catch |err| {
                core.logging.logError("terminal", "plugin env copy failed", err);
                continue;
            };
            defer env_map.deinit();
            env_map.put("HEXE_API_SOCKET", sock) catch {};
            env_map.put("HEXE_SESSION", self.runtime.sessionName()) catch {};
            // Told what it holds, so it can fail loudly at startup instead of
            // discovering a missing grant halfway through doing something.
            var acc_buf: [96]u8 = undefined;
            var acc_w = std.Io.Writer.fixed(&acc_buf);
            plugin.access.format(&acc_w) catch {};
            const acc_str = acc_w.buffered();
            env_map.put("HEXE_ACCESS", acc_str) catch {};

            const child = std.process.spawn(core.compat.io(), .{
                .argv = &.{ "/bin/sh", "-c", plugin.command },
                .stdin = if (wants_stream) .pipe else .ignore,
                .stdout = if (wants_stream) .pipe else .ignore,
                .stderr = .ignore,
                .environ_map = &env_map,
                .cwd = if (plugin.dir.len > 0) .{ .path = plugin.dir } else .inherit,
            }) catch |err| {
                core.logging.logError("terminal", "failed to start plugin", err);
                core.logging.warn("terminal", "plugin '{s}' did not start: {s}", .{ plugin.name, plugin.command });
                continue;
            };
            core.logging.warn("terminal", "started plugin '{s}' ({s}): {s}", .{ plugin.name, acc_str, plugin.command });

            if (wants_stream) {
                // Non-blocking: this is read from the render loop, and a plugin
                // that says nothing must not park every pane in the session.
                if (child.stdout) |o| core.ipc.setNonBlocking(o.handle) catch {};
                const owned_name = self.allocator.dupe(u8, plugin.name) catch continue;
                self.stream_plugins.append(self.allocator, .{
                    .name = owned_name,
                    .child = child,
                    .access = plugin.access,
                }) catch {
                    self.allocator.free(owned_name);
                };
            }
        }
    }

    pub fn clearOwnedLayoutFloats(self: *State) void {
        if (self.owned_layout_floats) |owned| {
            for (owned) |*f| f.deinit(self.allocator);
            self.allocator.free(owned);
            self.owned_layout_floats = null;
        }
    }

    /// Replace `active_layout_floats` with deep-cloned copies of `floats`
    /// merged against `self.config.float_default_attributes`. Used when a
    /// session starts from `--config <file>` or switches via `applyLayoutDef`.
    pub fn setActiveLayoutFloats(self: *State, floats: []const core.LayoutFloatDef) void {
        if (floats.len == 0) return;
        const cloned = self.allocator.alloc(core.LayoutFloatDef, floats.len) catch return;
        var built: usize = 0;
        for (floats) |*f| {
            cloned[built] = f.clone(self.allocator) catch {
                for (cloned[0..built]) |*c| c.deinit(self.allocator);
                self.allocator.free(cloned);
                return;
            };
            built += 1;
        }
        const merged = mergeLayoutFloatsWithDefaults(self.allocator, &self.config, cloned);
        if (merged.len == 0) {
            for (cloned) |*f| f.deinit(self.allocator);
            self.allocator.free(cloned);
            return;
        }
        if (self.active_layout_floats.len > 0) self.allocator.free(self.active_layout_floats);
        self.clearOwnedLayoutFloats();
        self.owned_layout_floats = cloned;
        self.active_layout_floats = merged;
    }

    pub fn deinit(self: *State) void {
        self.status_layers.deinit();
        self.gesture_sync.deinit();
        self.dnd_drop.deinit();
        self.pane_layer_proxy.deinit(self.allocator);
        for (self.stream_plugins.items) |*p| {
            if (p.cast) |*c| c.deinit();
            p.in_buf.deinit(self.allocator);
            self.allocator.free(p.name);
        }
        self.stream_plugins.deinit(self.allocator);
        for (self.plugin_servers.items) |*srv| srv.deinit();
        self.plugin_servers.deinit(self.allocator);
        for (self.pane_servers.items) |*srv| srv.deinit();
        self.pane_servers.deinit(self.allocator);
        if (self.api_server) |*srv| srv.deinit();
        self.api_server = null;
        self.runtime.prepareFrontendExit(posix.STDIN_FILENO, true) catch |err| {
            core.logging.logError("terminal", "failed to finalize frontend exit with SES", err);
        };

        if (self.frontend_view) |*view| view.deinit();
        self.frontend_view = null;

        self.search_mode.deinit(self.allocator);
        self.key_timers.deinit(self.allocator);

        self.view.deinit(self.allocator);
        self.empty_layout.deinit();
        {
            var it = self.float_ui.iterator();
            while (it.next()) |entry| {
                entry.value_ptr.deinit(self.allocator);
            }
            self.float_ui.deinit();
            self.family_shown.deinit();
        }
        self.config.deinit();
        if (self.active_layout_floats.len > 0) self.allocator.free(self.active_layout_floats);
        self.clearOwnedLayoutFloats();
        // After view/empty_layout: setPanePopConfig hands layouts a pointer
        // into this struct, so it has to outlive them.
        self.pop_config.deinit();
        var ses_cfg = self.ses_config;
        ses_cfg.deinit(self.allocator);
        self.osc_reply_targets.deinit(self.allocator);
        self.osc_reply_target_enqueued_ms.deinit(self.allocator);
        self.osc_reply_buf.deinit(self.allocator);
        self.csi_reply_targets.deinit(self.allocator);
        self.csi_reply_target_enqueued_ms.deinit(self.allocator);
        self.csi_reply_buf.deinit(self.allocator);
        self.stdin_tail.deinit(self.allocator);
        self.mux_vt_write_queue.deinit(self.allocator);
        self.async_cmds.deinit();
        self.regions.deinit();
        self.region_surfaces.deinit();
        self.bracketed_paste_buf.deinit(self.allocator);
        self.renderer.deinit();
        self.notifications.deinit();
        self.overlays.deinit();
        self.drawings.deinit();
        self.overlay_engine.deinit();
        self.html_server.deinit(self.allocator);
        self.popups.deinit();
        var req_it = self.pending_float_requests.iterator();
        while (req_it.next()) |entry| {
            if (entry.value_ptr.result_path) |path| {
                self.allocator.free(path);
            }
        }
        self.pending_float_requests.deinit();

        var cmd_it = self.pending_startup_cmds.iterator();
        while (cmd_it.next()) |entry| {
            self.allocator.free(entry.value_ptr.cmd);
        }
        self.pending_startup_cmds.deinit();

        self.float_rename_buf.deinit(self.allocator);
        self.tab_rename_buf.deinit(self.allocator);
        self.tab_rename_original.deinit(self.allocator);
        self.runtime.destroy();
    }

    pub fn queuePendingStartupCmd(self: *State, uuid: [32]u8, cmd: []const u8, now_ms: i64) void {
        if (cmd.len == 0) return;
        const dup = self.allocator.dupe(u8, cmd) catch return;
        if (self.pending_startup_cmds.fetchRemove(uuid)) |old| {
            self.allocator.free(old.value.cmd);
        }
        self.pending_startup_cmds.put(uuid, .{
            .cmd = dup,
            .deadline_ms = now_ms + 800,
        }) catch {
            self.allocator.free(dup);
        };
    }

    pub fn clearPendingStartupCmd(self: *State, uuid: [32]u8) void {
        if (self.pending_startup_cmds.fetchRemove(uuid)) |old| {
            self.allocator.free(old.value.cmd);
        }
    }

    fn writeStartupCmdToPane(self: *State, pane: *Pane, cmd: []const u8) void {
        if (pane.vt.terminal.modes.get(.bracketed_paste)) {
            const framed = std.fmt.allocPrint(self.allocator, "\x1b[200~{s}\x1b[201~\r", .{cmd}) catch {
                pane.write(cmd) catch {};
                pane.write("\r") catch {};
                return;
            };
            defer self.allocator.free(framed);
            pane.write(framed) catch {};
        } else {
            const line = std.fmt.allocPrint(self.allocator, "{s}\r", .{cmd}) catch {
                pane.write(cmd) catch {};
                pane.write("\r") catch {};
                return;
            };
            defer self.allocator.free(line);
            pane.write(line) catch {};
        }
    }

    pub fn deliverPendingStartupCmd(self: *State, pane: *Pane) void {
        const entry = self.pending_startup_cmds.fetchRemove(pane.uuid) orelse return;
        defer self.allocator.free(entry.value.cmd);
        self.writeStartupCmdToPane(pane, entry.value.cmd);
    }

    pub fn flushDueStartupCmds(self: *State, now_ms: i64) void {
        if (self.pending_startup_cmds.count() == 0) return;
        var due: [16][32]u8 = undefined;
        var count: usize = 0;
        var it = self.pending_startup_cmds.iterator();
        while (it.next()) |entry| {
            if (now_ms >= entry.value_ptr.deadline_ms and count < due.len) {
                due[count] = entry.key_ptr.*;
                count += 1;
            }
        }
        for (due[0..count]) |uuid| {
            const entry = self.pending_startup_cmds.fetchRemove(uuid) orelse continue;
            defer self.allocator.free(entry.value.cmd);
            if (self.findPaneByUuid(uuid)) |pane| {
                self.writeStartupCmdToPane(pane, entry.value.cmd);
            }
        }
    }

    pub fn enqueueOscReplyTarget(self: *State, uuid: [32]u8) void {
        self.osc_reply_targets.append(self.allocator, uuid) catch |err| {
            core.logging.logError("terminal", "failed to enqueue OSC reply target", err);
            return;
        };
        self.osc_reply_target_enqueued_ms.append(self.allocator, core.compat.milliTimestamp()) catch |err| {
            core.logging.logError("terminal", "failed to timestamp OSC reply target", err);
            if (self.osc_reply_targets.items.len > 0) {
                _ = self.osc_reply_targets.pop();
            }
        };
    }

    pub fn dequeueOscReplyTarget(self: *State) ?[32]u8 {
        const now_ms = core.compat.milliTimestamp();
        while (self.osc_reply_targets.items.len > 0) {
            const queued_at = if (self.osc_reply_target_enqueued_ms.items.len > 0)
                self.osc_reply_target_enqueued_ms.items[0]
            else
                now_ms;
            const next = self.osc_reply_targets.items[0];
            _ = self.osc_reply_targets.orderedRemove(0);
            if (self.osc_reply_target_enqueued_ms.items.len > 0) {
                _ = self.osc_reply_target_enqueued_ms.orderedRemove(0);
            }

            // Drop stale expected replies so old panes cannot monopolize routing.
            if (now_ms - queued_at > 1200) continue;
            return next;
        }
        return null;
    }

    pub fn enqueueCsiReplyTarget(self: *State, uuid: [32]u8) void {
        self.csi_reply_targets.append(self.allocator, uuid) catch |err| {
            core.logging.logError("terminal", "failed to enqueue CSI reply target", err);
            return;
        };
        self.csi_reply_target_enqueued_ms.append(self.allocator, core.compat.milliTimestamp()) catch |err| {
            core.logging.logError("terminal", "failed to timestamp CSI reply target", err);
            if (self.csi_reply_targets.items.len > 0) {
                _ = self.csi_reply_targets.pop();
            }
        };
    }

    pub fn dequeueCsiReplyTarget(self: *State) ?[32]u8 {
        const now_ms = core.compat.milliTimestamp();
        while (self.csi_reply_targets.items.len > 0) {
            const queued_at = if (self.csi_reply_target_enqueued_ms.items.len > 0)
                self.csi_reply_target_enqueued_ms.items[0]
            else
                now_ms;
            const next = self.csi_reply_targets.items[0];
            _ = self.csi_reply_targets.orderedRemove(0);
            if (self.csi_reply_target_enqueued_ms.items.len > 0) {
                _ = self.csi_reply_target_enqueued_ms.orderedRemove(0);
            }

            if (now_ms - queued_at > 1200) continue;
            return next;
        }
        return null;
    }

    fn handleMuxVtWriteFailure(self: *State, fd: posix.fd_t) void {
        // The write to the dying socket failed. Drop the live queue (its head
        // frame may be half-written to the dead socket) but KEEP the replay ring
        // — the reconnect rebuilds the live queue from it, so input typed as the
        // daemon died is re-sent and the pod dedups anything already applied.
        self.mux_vt_write_queue.clear();
        _ = self.runtime.closeVtFdIf(fd);
        self.notifications.showFor("Lost connection to ses daemon (VT) — reconnecting...", 5000);
        self.needs_render = true;
    }

    fn noteMuxVtQueueOverflow(self: *State) void {
        if (self.mux_vt_write_overflow_notified) return;
        self.mux_vt_write_overflow_notified = true;
        self.notifications.showFor("Pane input queue full; some pasted bytes were dropped", 3000);
        self.needs_render = true;
    }

    pub fn flushPendingMuxVtWrites(self: *State) void {
        const fd = self.runtime.getVtFd() orelse {
            if (self.mux_vt_write_queue.queuedBytes() > 0) {
                core.logging.warn("terminal", "pending pane input cannot flush: SES VT channel is unavailable", .{});
            }
            return;
        };
        self.mux_vt_write_queue.flushToFd(fd) catch {
            self.handleMuxVtWriteFailure(fd);
            return;
        };
        if (self.mux_vt_write_queue.queuedBytes() == 0) {
            self.mux_vt_write_overflow_notified = false;
        }
    }

    /// Register this State's mux-VT write queue as the single writer for all
    /// pane->pod frames (input, resize, password-mode). Must be called once
    /// the State has a stable address. See pane.zig queuePodFrame for why
    /// direct writes are forbidden.
    pub fn registerSharedVtQueue(self: *State) void {
        // A per-process input epoch, stable across THIS frontend's own reconnects
        // but unique vs a fresh reattaching frontend. The pod uses it to tell a
        // reconnect (dedup by seq) from a reattach (reset the input stream).
        if (self.mux_vt_write_queue.epoch == 0) {
            self.mux_vt_write_queue.epoch = core.compat.random().int(u64) | 1; // never 0
        }
        @import("pane.zig").setSharedVtWriteQueue(&self.mux_vt_write_queue, self.allocator);
        // Register the async command runner too: from here on, every segment
        // command in the render path is served from cache and executed in the
        // background instead of blocking the loop.
        core.cmd.setAsyncCache(&self.async_cmds);
        core.regions.setActive(&self.regions);
        @import("region_render.zig").setActive(&self.region_surfaces);
    }

    pub fn writePaneInput(self: *State, pane: *Pane, data: []const u8) void {
        if (data.len == 0) return;
        const pod = pane.backend.pod;
        self.flushPendingMuxVtWrites();
        const frame_type = @intFromEnum(core.pod_protocol.FrameType.input);
        const queued = self.mux_vt_write_queue.enqueueFrame(
            self.allocator,
            pod.pane_id,
            frame_type,
            data,
            max_pending_mux_vt_bytes,
        ) catch {
            self.noteMuxVtQueueOverflow();
            return;
        };
        if (!queued) {
            self.noteMuxVtQueueOverflow();
            return;
        }
        self.flushPendingMuxVtWrites();
    }

    pub const sent_press_slots = 16;

    /// What a key's press actually wrote to a pane.
    ///
    /// The Kitty protocol offers no release for a key that produced text: with
    /// `report_events` alone the press goes out as a literal byte, and the spec
    /// says of that case that "there is no way to be notified of key
    /// repeat/release events" -- only `report_all`, which stops text being sent
    /// at all, makes one reportable. Sending a `:3` sequence anyway is read as
    /// the character a second time by any application that does not inspect the
    /// event subfield, which is a keystroke appearing twice with nothing on
    /// screen to say why.
    ///
    /// The press is recorded rather than re-derived at release time. Encoding a
    /// hypothetical press to ask what it would have been is what `139effc` did,
    /// and a probe that disagrees with the bytes actually sent -- a missing
    /// `text_codepoint`, an encoder that declined -- leaks exactly the release
    /// this exists to withhold.
    pub const SentPress = struct {
        pane_uuid: [32]u8,
        mods: u8,
        key: BindKey,
        as_text: bool,
    };

    pub fn recordSentPress(self: *State, pane_uuid: [32]u8, mods: u8, key: BindKey, as_text: bool) void {
        for (&self.sent_presses) |*slot| {
            const s = &(slot.* orelse continue);
            if (s.mods == mods and sentPressKeyEq(s.key, key) and std.mem.eql(u8, &s.pane_uuid, &pane_uuid)) {
                s.as_text = as_text;
                return;
            }
        }
        self.sent_presses[self.sent_press_next] = .{
            .pane_uuid = pane_uuid,
            .mods = mods,
            .key = key,
            .as_text = as_text,
        };
        self.sent_press_next = (self.sent_press_next + 1) % sent_press_slots;
    }

    /// Take the record of this key's press, if one is still held.
    ///
    /// Consuming it keeps a single press from authorising a second release, and
    /// keeps a stale entry from outliving the pane it named.
    pub fn takeSentPress(self: *State, pane_uuid: [32]u8, mods: u8, key: BindKey) ?SentPress {
        for (&self.sent_presses) |*slot| {
            const s = slot.* orelse continue;
            if (s.mods == mods and sentPressKeyEq(s.key, key) and std.mem.eql(u8, &s.pane_uuid, &pane_uuid)) {
                slot.* = null;
                return s;
            }
        }
        return null;
    }

    fn sentPressKeyEq(a: BindKey, b: BindKey) bool {
        if (@as(core.Config.BindKeyKind, a) != @as(core.Config.BindKeyKind, b)) return false;
        if (@as(core.Config.BindKeyKind, a) == .char) return a.char == b.char;
        return true;
    }

    pub const PendingKeyTimerKind = enum { delayed_press, tap_pending, hold, hold_fired, repeat_wait, repeat_active, repeat_locked };

    pub const PendingKeyTimer = struct {
        kind: PendingKeyTimerKind,
        deadline_ms: i64,
        mods: u8,
        key: BindKey,
        action: BindAction,
        focus_ctx: FocusContext,
        press_start_ms: i64 = 0, // When the key was first pressed (for tap vs repeat detection)
        is_repeat: bool = false, // True if this press was part of a repeat sequence (don't fire tap)
    };

    pub fn currentLayout(self: *State) *Layout {
        // No tab yet (startup chooser): hand back the empty stand-in rather
        // than indexing an empty list.
        if (self.view.tab_views.items.len == 0) return &self.empty_layout;
        return state_tabs.currentLayout(self);
    }

    pub fn isDetachMode(self: *const State) bool {
        return self.runtime.isDetachMode();
    }

    pub fn setDetachMode(self: *State, enabled: bool) void {
        self.runtime.setDetachMode(enabled);
    }

    pub fn nextStateVersion(self: *State) u32 {
        return self.runtime.nextStateVersion();
    }

    pub fn activeTabIndex(self: *const State) usize {
        return self.runtime.activeTab(self.view.tab_views.items.len);
    }

    pub fn setActiveTabIndex(self: *State, idx: usize) void {
        // Zoom is per-tab and would blank a tab whose panes don't match the
        // zoomed uuid — drop it on any tab change.
        self.zoomed_pane_uuid = null;
        const clamped = if (self.view.tab_views.items.len == 0) 0 else @min(idx, self.view.tab_views.items.len - 1);
        // Read BEFORE the change: `tab_changed` is emitted here rather than in
        // nextTab/prevTab because the tab_next/tab_prev binds, statusbar clicks
        // and ctx.tab_select all reach the active tab through this function and
        // never through those — so the event almost never fired.
        const previous = self.runtime.activeTab(self.view.tab_views.items.len);
        self.runtime.setActiveTab(clamped);
        if (previous != clamped) {
            if (self.config._lua_runtime) |rt| {
                lua_events.emit(self, rt, "tab_changed", &.{
                    .{ .name = "previous_tab", .value = .{ .int = @intCast(previous + 1) } },
                    .{ .name = "active_tab", .value = .{ .int = @intCast(clamped + 1) } },
                    .{ .name = "tab_count", .value = .{ .int = @intCast(self.view.tab_views.items.len) } },
                });
            }
        }
        if (self.frontend_view) |*view| {
            _ = frontend_core.applyViewActionWithContext(view, .tab_select, .{
                .active_tab_idx = clamped,
            }) catch |err| {
                core.logging.logError("terminal", "failed to apply shared active tab selection", err);
            };
        }
    }

    pub fn activeFloatingIndex(self: *State) ?usize {
        if (self.runtime.activeFloatUuid()) |uuid| {
            for (self.view.float_views.items, 0..) |pane, idx| {
                if (std.mem.eql(u8, &pane.uuid, &uuid)) return idx;
            }
        }

        if (self.runtime.focusedPaneUuid()) |focused_uuid| {
            const tab = self.activeTabIndex();
            for (self.view.float_views.items, 0..) |pane, idx| {
                if (std.mem.eql(u8, &pane.uuid, &focused_uuid)) {
                    // Never resurrect a hidden, other-tab, or non-current-chip
                    // float from a stale focused_pane_uuid.
                    if (!self.paneVisibleOnTab(pane, tab) or !self.isCurrentFamilyMember(pane)) {
                        break;
                    }
                    self.runtime.setActiveFloatUuid(focused_uuid);
                    return idx;
                }
            }
        }

        if (self.runtime.activeFloatUuid() != null) {
            self.runtime.setActiveFloatUuid(null);
        }
        return null;
    }

    fn clearFocusedFloatUuid(self: *State) void {
        const focused_uuid = self.runtime.focusedPaneUuid() orelse return;
        for (self.view.float_views.items) |pane| {
            if (std.mem.eql(u8, &pane.uuid, &focused_uuid)) {
                self.runtime.setFocusedPaneUuid(null);
                return;
            }
        }
    }

    pub fn setActiveFloatingIndex(self: *State, idx: ?usize) void {
        if (idx) |value| {
            if (value < self.view.float_views.items.len) {
                const uuid = self.view.float_views.items[value].uuid;
                if (self.runtime.floatState(uuid)) |fs| {
                    self.setFamilyShown(core.session_model.familyRoot(fs), fs.family_index);
                }
                self.runtime.setActiveFloatUuid(uuid);
                if (self.frontend_view) |*view| {
                    _ = frontend_core.applyViewActionWithContext(view, .float_select, .{
                        .active_float_uuid = uuid,
                    }) catch |err| {
                        core.logging.logError("terminal", "failed to apply shared active float selection", err);
                    };
                }
                return;
            }
        }
        self.runtime.setActiveFloatUuid(null);
        self.clearFocusedFloatUuid();
        if (self.frontend_view) |*view| {
            _ = frontend_core.applyViewActionWithContext(view, .float_select, .{
                .clear_active_float = true,
            }) catch |err| {
                core.logging.logError("terminal", "failed to clear shared active float selection", err);
            };
        }
    }

    pub fn setActiveFloatingUuid(self: *State, uuid: ?[32]u8) void {
        if (uuid) |value| {
            if (self.runtime.floatState(value)) |fs| {
                self.setFamilyShown(core.session_model.familyRoot(fs), fs.family_index);
            }
        } else {
            self.clearFocusedFloatUuid();
        }
        self.runtime.setActiveFloatUuid(uuid);
        if (self.frontend_view) |*view| {
            _ = frontend_core.applyViewActionWithContext(view, .float_select, if (uuid) |value| .{
                .active_float_uuid = value,
            } else .{
                .clear_active_float = true,
            }) catch |err| {
                core.logging.logError("terminal", "failed to apply shared active float uuid", err);
            };
        }
    }

    pub fn rememberFloatingFocus(self: *State, pane: *Pane) void {
        self.runtime.rememberFloatingFocus(self.activeTabIndex(), pane.uuid);
    }

    pub fn rememberSplitFocus(self: *State) void {
        self.runtime.rememberSplitFocus(self.activeTabIndex());
    }

    pub fn findPaneByUuid(self: *State, uuid: [32]u8) ?*Pane {
        return state_tabs.findPaneByUuid(self, uuid);
    }

    pub fn findPaneByPaneId(self: *State, pane_id: u16) ?*Pane {
        return state_tabs.findPaneByPaneId(self, pane_id);
    }

    pub fn createTab(self: *State) !void {
        return state_tabs.createTab(self);
    }

    pub fn closeCurrentTab(self: *State) bool {
        return state_tabs.closeCurrentTab(self);
    }

    pub fn moveTab(self: *State, from_idx: usize, to_idx: usize) bool {
        return state_tabs.moveTab(self, from_idx, to_idx);
    }

    pub fn adoptStickyPanes(self: *State) void {
        return state_tabs.adoptStickyPanes(self);
    }

    /// SES-authoritative identity directory for a sticky/per-CWD float.
    /// Returns the captured `sticky_pwd`, never the float shell's live cwd.
    pub fn stickyFloatDir(self: *State, pane: *Pane) ?[]const u8 {
        return state_tabs.ensureStickyFloatDir(self, pane);
    }

    pub fn adoptAsFloat(self: *State, uuid: [32]u8, pane_id: u16, float_def: *const core.LayoutFloatDef, cwd: []const u8) !void {
        return state_tabs.adoptAsFloat(self, uuid, pane_id, float_def, cwd);
    }

    pub fn nextTab(self: *State) void {
        return state_tabs.nextTab(self);
    }

    pub fn prevTab(self: *State) void {
        return state_tabs.prevTab(self);
    }

    pub fn adoptOrphanedPane(self: *State) bool {
        return state_tabs.adoptOrphanedPane(self);
    }

    pub fn reattachSession(self: *State, session_id_prefix: []const u8) bool {
        return state_tabs.reattachSession(self, session_id_prefix);
    }

    pub fn reattachSessionDetailed(self: *State, session_id_prefix: []const u8) state_tabs.ReattachOutcome {
        return state_tabs.reattachSessionDetailed(self, session_id_prefix);
    }

    pub fn applySessionSnapshot(self: *State) bool {
        const applied = state_tabs.applySessionSnapshot(self);
        if (applied) self.refreshFrontendView();
        return applied;
    }

    /// PARKED (PLAN.md 2.2): `frontend_view` is a `SessionView` mirror of the
    /// runtime that nothing renders from — `state.view` + `runtime` are the
    /// source of truth, and the only readers (switchToNextTab/Prev) fall back to
    /// them when it is null. Rather than pay to rebuild the mirror on every
    /// refresh for a consumer that doesn't exist yet, we leave it permanently
    /// null: every mutation site is already null-guarded and inert, and the
    /// `SessionView` machinery stays in the tree dormant for when a real second
    /// frontend needs it (at which point this becomes a populate + a renderer
    /// that reads it — the "commit" path). Do not repopulate it piecemeal.
    pub fn refreshFrontendView(self: *State) void {
        _ = self;
    }

    pub fn applyFrontendPaneCwd(self: *State, uuid: [32]u8, cwd: []const u8) void {
        if (self.frontend_view) |*view| {
            frontend_core.applyPaneCwdPayload(view, .{
                .uuid = uuid,
                .cwd = @constCast(cwd),
            }) catch {};
        }
    }

    pub fn applyFrontendPaneInfo(self: *State, uuid: [32]u8, name: ?[]const u8, fg_name: ?[]const u8, fg_pid: ?i32) void {
        if (self.frontend_view) |*view| {
            frontend_core.applyPaneInfoPayload(view, .{
                .uuid = uuid,
                .name = if (name) |value| @constCast(value) else null,
                .fg_name = if (fg_name) |value| @constCast(value) else null,
                .fg_pid = fg_pid,
            }) catch {};
        }
    }

    pub fn applyFrontendShellEvent(self: *State, payload: frontend_core.ShellEventPayload) void {
        if (self.frontend_view) |*view| {
            frontend_core.applyShellEventPayload(view, payload) catch {};
        }
    }

    pub fn applyFrontendPaneExited(self: *State, uuid: [32]u8) void {
        if (self.frontend_view) |*view| {
            frontend_core.applyPaneExitedPayload(view, .{ .uuid = uuid }) catch {};
        }
    }

    pub fn applyFrontendTabAdded(self: *State, tab_idx: usize, tab_uuid: [32]u8, name: []const u8, pane_uuid: [32]u8) void {
        if (self.frontend_view) |*view| {
            _ = frontend_core.applyViewActionWithContext(view, .tab_new, .{
                .add_tab = .{
                    .tab_idx = tab_idx,
                    .tab_uuid = tab_uuid,
                    .name = name,
                    .pane_uuid = pane_uuid,
                },
            }) catch |err| {
                core.logging.logError("terminal", "failed to mirror added tab into shared frontend view", err);
                return;
            };
        }
    }

    pub fn applyFrontendSplitPane(self: *State, tab_idx: usize, source_pane_uuid: [32]u8, new_pane_uuid: [32]u8, focused_pane_uuid: ?[32]u8, dir: layout_mod.SplitDir) void {
        if (self.frontend_view) |*view| {
            _ = frontend_core.applyViewActionWithContext(
                view,
                switch (dir) {
                    .horizontal => .split_h,
                    .vertical => .split_v,
                },
                .{
                    .split_pane = .{
                        .tab_idx = tab_idx,
                        .source_pane_uuid = source_pane_uuid,
                        .new_pane_uuid = new_pane_uuid,
                        .focused_pane_uuid = focused_pane_uuid,
                    },
                },
            ) catch |err| {
                core.logging.logError("terminal", "failed to mirror split pane into shared frontend view", err);
                return;
            };
        }
    }

    pub fn applyFrontendPaneRemoved(self: *State, pane_uuid: [32]u8, next_focus_uuid: ?[32]u8) void {
        if (self.frontend_view) |*view| {
            _ = frontend_core.applyViewActionWithContext(
                view,
                .pane_close,
                .{
                    .remove_pane_uuid = pane_uuid,
                    .next_focus_uuid = next_focus_uuid,
                },
            ) catch |err| {
                core.logging.logError("terminal", "failed to mirror removed pane into shared frontend view", err);
                return;
            };
        }
    }

    pub fn applyFrontendFloatSynced(self: *State, pane_uuid: [32]u8, pane: *Pane, active: bool) void {
        if (self.frontend_view) |*view| {
            _ = frontend_core.applyViewActionWithContext(view, .{ .float_toggle = self.paneFloatKey(pane) }, .{
                .sync_float = .{
                    .float_state = .{
                        .pane_uuid = pane_uuid,
                        .parent_tab = self.paneParentTab(pane),
                        .visible = if (self.paneFloatState(pane)) |float_state| float_state.visible else true,
                        .tab_visible = if (self.paneFloatState(pane)) |float_state| float_state.tab_visible else 0,
                        .sticky = self.paneSticky(pane),
                        .is_pwd = self.paneIsPwd(pane),
                        .float_key = self.paneFloatKey(pane),
                        .width_pct = self.paneFloatWidthPct(pane),
                        .height_pct = self.paneFloatHeightPct(pane),
                        .pos_x_pct = self.paneFloatPosXPct(pane),
                        .pos_y_pct = self.paneFloatPosYPct(pane),
                        .pad_x = self.paneFloatPadX(pane),
                        .pad_y = self.paneFloatPadY(pane),
                    },
                    .active = active,
                },
            }) catch |err| {
                core.logging.logError("terminal", "failed to mirror synced float into shared frontend view", err);
                return;
            };
        }
    }

    pub fn applyFrontendPaneReplaced(self: *State, old_pane_uuid: [32]u8, new_pane_uuid: [32]u8) void {
        if (self.frontend_view) |*view| {
            _ = frontend_core.applyViewActionWithContext(view, .pane_adopt, .{
                .replace_pane = .{
                    .old_pane_uuid = old_pane_uuid,
                    .new_pane_uuid = new_pane_uuid,
                },
            }) catch |err| {
                core.logging.logError("terminal", "failed to mirror replaced pane into shared frontend view", err);
                return;
            };
        }
    }

    pub fn applyFrontendSplitRatio(self: *State, first_anchor_uuid: [32]u8, second_anchor_uuid: [32]u8, ratio: f32) void {
        if (self.frontend_view) |*view| {
            _ = frontend_core.applyViewActionWithContext(view, .{ .split_resize = .right }, .{
                .split_ratio = .{
                    .first_anchor_uuid = first_anchor_uuid,
                    .second_anchor_uuid = second_anchor_uuid,
                    .ratio = ratio,
                },
            }) catch |err| {
                core.logging.logError("terminal", "failed to mirror split ratio into shared frontend view", err);
                return;
            };
        }
    }

    pub fn applyFrontendSplitResize(self: *State, direction: frontend_core.Direction, step_cells: u16) ?frontend_core.SplitRatioChange {
        if (self.frontend_view) |*view| {
            const axis_cells = switch (direction) {
                .left, .right => self.currentLayout().width,
                .up, .down => self.currentLayout().height,
            };
            const outcome = frontend_core.applyViewActionWithContext(
                view,
                .{ .split_resize = direction },
                .{
                    .split_axis_cells = axis_cells,
                    .step_cells = step_cells,
                },
            ) catch |err| {
                core.logging.logError("terminal", "failed to apply shared split resize", err);
                return null;
            };
            if (outcome.result != .applied) return null;
            return outcome.split_ratio;
        }
        return null;
    }

    pub fn applyFrontendFloatNudge(self: *State, pane: *Pane) void {
        if (self.frontend_view) |*view| {
            _ = frontend_core.applyViewActionWithContext(
                view,
                .{ .float_nudge = .right },
                .{
                    .float_geometry = .{
                        .pane_uuid = pane.uuid,
                        .width_pct = self.paneFloatWidthPct(pane),
                        .height_pct = self.paneFloatHeightPct(pane),
                        .pos_x_pct = self.paneFloatPosXPct(pane),
                        .pos_y_pct = self.paneFloatPosYPct(pane),
                        .pad_x = self.paneFloatPadX(pane),
                        .pad_y = self.paneFloatPadY(pane),
                    },
                },
            ) catch |err| {
                core.logging.logError("terminal", "failed to apply shared float nudge", err);
                return;
            };
        }
    }

    pub fn applyFrontendFocusMove(self: *State, direction: frontend_core.Direction, target_uuid: [32]u8) void {
        if (self.frontend_view) |*view| {
            _ = frontend_core.applyViewActionWithContext(
                view,
                .{ .focus_move = direction },
                .{ .focus_target_uuid = target_uuid },
            ) catch |err| {
                core.logging.logError("terminal", "failed to apply shared focus move", err);
                return;
            };
        }
    }

    pub fn applyFrontendTabRemoved(self: *State, tab_idx: usize, next_active_tab: ?usize) void {
        if (self.frontend_view) |*view| {
            if (view.active_tab == tab_idx) {
                switch (frontend_core.applyViewAction(view, .tab_close) catch |err| {
                    core.logging.logError("terminal", "failed to apply shared tab-close action", err);
                    return;
                }) {
                    .applied, .ignored => return,
                    .unsupported => {},
                }
            }
            _ = frontend_core.applyViewActionWithContext(view, .tab_remove, .{
                .remove_tab_idx = tab_idx,
                .next_active_tab_idx = next_active_tab,
            }) catch |err| {
                core.logging.logError("terminal", "failed to mirror removed tab into shared frontend view", err);
            };
        }
    }

    pub fn applyFrontendTabMoved(self: *State, from_idx: usize, to_idx: usize) void {
        if (self.frontend_view) |*view| {
            view.applyMoveTab(from_idx, to_idx) catch |err| {
                core.logging.logError("terminal", "failed to mirror moved tab into shared frontend view", err);
            };
        }
    }

    pub fn attachOrphanedPane(self: *State, uuid_prefix: []const u8) bool {
        return state_tabs.attachOrphanedPane(self, uuid_prefix);
    }

    pub fn applySessionConfig(self: *State, config: core.SessionConfig, tab_filter: ?[]const u8) !void {
        return state_session.applySessionConfig(self, config, tab_filter);
    }

    pub fn applyLayoutDef(self: *State, layout: *const core.LayoutDef) !void {
        return state_session.applyLayoutDef(self, layout);
    }

    pub fn replaceWithSessionConfig(self: *State, config: core.SessionConfig, tab_filter: ?[]const u8) !void {
        return state_session.replaceWithSessionConfig(self, config, tab_filter);
    }

    pub fn replaceWithLayoutDef(self: *State, layout: *const core.LayoutDef) !void {
        return state_session.replaceWithLayoutDef(self, layout);
    }

    pub fn syncSessionTabAddedChecked(self: *State, tab_uuid: [32]u8, name: []const u8, pane_uuid: [32]u8) bool {
        if (!self.runtime.isConnected()) {
            self.applyFrontendTabAdded(self.activeTabIndex(), tab_uuid, name, pane_uuid);
            return true;
        }
        self.runtime.sessionAddTab(tab_uuid, pane_uuid, self.activeTabIndex(), name) catch |err| {
            core.logging.logError("terminal", "failed sessionAddTab IPC", err);
            return false;
        };
        self.applyFrontendTabAdded(self.activeTabIndex(), tab_uuid, name, pane_uuid);
        return true;
    }

    pub fn syncSessionTabRemovedChecked(self: *State, tab_uuid: [32]u8, active_tab: ?usize) bool {
        if (!self.runtime.isConnected()) return true;
        self.runtime.sessionRemoveTab(tab_uuid, active_tab) catch |err| {
            core.logging.logError("terminal", "failed sessionRemoveTab IPC", err);
            return false;
        };
        return true;
    }

    pub fn syncSessionTabMovedChecked(self: *State, tab_uuid: [32]u8, target_idx: usize) bool {
        if (!self.runtime.isConnected()) return true;
        self.runtime.sessionMoveTab(tab_uuid, target_idx) catch |err| {
            core.logging.logError("terminal", "failed sessionMoveTab IPC", err);
            return false;
        };
        return true;
    }

    pub fn syncSessionFloatChecked(self: *State, pane: *Pane, active: bool) bool {
        if (!self.runtime.isConnected()) {
            self.applyFrontendFloatSynced(pane.uuid, pane, active);
            return true;
        }
        if (pane.uuid[0] == 0) return true;

        return self.syncSessionFloatUuid(pane.uuid, pane, active, "failed sessionSyncFloat IPC");
    }

    fn syncSessionFloatUuid(
        self: *State,
        pane_uuid: [32]u8,
        pane: *Pane,
        active: bool,
        comptime context: []const u8,
    ) bool {
        const outer_state = self.outerFloatState(pane);
        self.runtime.sessionSyncFloat(
            pane_uuid,
            self.activeTabIndex(),
            self.paneParentTab(pane),
            if (outer_state) |float_state| float_state.visible else true,
            if (outer_state) |float_state| float_state.tab_visible else 0,
            self.paneSticky(pane),
            self.paneIsPwd(pane),
            self.paneFloatKey(pane),
            self.paneFloatWidthPct(pane),
            self.paneFloatHeightPct(pane),
            self.paneFloatPosXPct(pane),
            self.paneFloatPosYPct(pane),
            self.paneFloatPadX(pane),
            self.paneFloatPadY(pane),
            active,
            // Read from the float's own record: the family link and chip index
            // belong to this member, while visibility/geometry belong to the root.
            if (self.paneFloatState(pane)) |float_state| float_state.parent_float else null,
            if (self.paneFloatState(pane)) |float_state| float_state.family_index else 0,
        ) catch |err| {
            core.logging.logError("terminal", context, err);
            return false;
        };
        self.applyFrontendFloatSynced(pane_uuid, pane, active);
        return true;
    }

    pub fn syncSessionSplitPaneChecked(
        self: *State,
        source_pane_uuid: [32]u8,
        new_pane_uuid: [32]u8,
        dir: layout_mod.SplitDir,
        focused_pane_uuid: ?[32]u8,
    ) bool {
        if (!self.runtime.isConnected()) {
            self.applyFrontendSplitPane(self.activeTabIndex(), source_pane_uuid, new_pane_uuid, focused_pane_uuid, dir);
            return true;
        }
        const tab_uuid = self.runtime.tabUuid(self.activeTabIndex()) orelse {
            core.logging.warn("terminal", "session split-pane sync skipped: active tab has no session UUID", .{});
            return false;
        };
        self.runtime.sessionSplitPane(
            tab_uuid,
            source_pane_uuid,
            new_pane_uuid,
            self.activeTabIndex(),
            focused_pane_uuid,
            switch (dir) {
                .horizontal => .horizontal,
                .vertical => .vertical,
            },
        ) catch |err| {
            core.logging.logError("terminal", "failed sessionSplitPane IPC", err);
            return false;
        };
        self.applyFrontendSplitPane(self.activeTabIndex(), source_pane_uuid, new_pane_uuid, focused_pane_uuid, dir);
        return true;
    }

    pub fn syncSessionPaneUuidReplacement(
        self: *State,
        old_pane_uuid: [32]u8,
        new_pane_uuid: [32]u8,
        pane: *Pane,
        active_float: bool,
    ) bool {
        if (!self.runtime.isConnected()) return true;

        if (self.paneIsFloating(pane)) {
            self.runtime.sessionRemoveFloat(old_pane_uuid) catch |err| {
                core.logging.logError("terminal", "failed sessionRemoveFloat IPC during pane replacement", err);
                return false;
            };
            if (!self.syncSessionFloatUuid(
                new_pane_uuid,
                pane,
                active_float,
                "failed sessionSyncFloat IPC during pane replacement",
            )) {
                _ = self.syncSessionFloatUuid(
                    old_pane_uuid,
                    pane,
                    active_float,
                    "failed sessionSyncFloat rollback during pane replacement",
                );
                return false;
            }
        } else {
            const tab_uuid = self.runtime.tabUuid(self.activeTabIndex()) orelse {
                core.logging.warn("terminal", "session split-pane replacement skipped: active tab has no session UUID", .{});
                return false;
            };
            self.runtime.sessionReplaceSplitPane(
                tab_uuid,
                old_pane_uuid,
                new_pane_uuid,
                self.activeTabIndex(),
                if (pane.focused) new_pane_uuid else null,
            ) catch |err| {
                core.logging.logError("terminal", "failed sessionReplaceSplitPane IPC during pane replacement", err);
                return false;
            };
        }
        return true;
    }

    pub fn rollbackSessionPaneUuidReplacement(
        self: *State,
        old_pane_uuid: [32]u8,
        new_pane_uuid: [32]u8,
        pane: *Pane,
        active_float: bool,
    ) void {
        if (!self.runtime.isConnected()) return;

        if (self.paneIsFloating(pane)) {
            self.runtime.sessionRemoveFloat(new_pane_uuid) catch |err| {
                core.logging.logError("terminal", "failed sessionRemoveFloat rollback IPC", err);
            };
            _ = self.syncSessionFloatUuid(
                old_pane_uuid,
                pane,
                active_float,
                "failed sessionSyncFloat rollback IPC",
            );
        } else {
            const tab_uuid = self.runtime.tabUuid(self.activeTabIndex()) orelse {
                core.logging.warn("terminal", "session split-pane replacement rollback skipped: active tab has no session UUID", .{});
                return;
            };
            self.runtime.sessionReplaceSplitPane(
                tab_uuid,
                new_pane_uuid,
                old_pane_uuid,
                self.activeTabIndex(),
                if (pane.focused) old_pane_uuid else null,
            ) catch |err| {
                core.logging.logError("terminal", "failed sessionReplaceSplitPane rollback IPC", err);
            };
        }
    }

    fn rollbackNewReplacementPane(
        self: *State,
        new_pane_uuid: [32]u8,
        rollback: ReplacementNewPaneRollback,
        comptime context: []const u8,
    ) void {
        switch (rollback) {
            .kill_new_pane => self.runtime.killPane(new_pane_uuid) catch |err| {
                core.logging.logError("terminal", context, err);
            },
            .orphan_new_pane => self.runtime.orphanPane(new_pane_uuid) catch |err| {
                core.logging.logError("terminal", context, err);
            },
        }
    }

    pub fn replacePaneWithPodSynced(
        self: *State,
        old_pane_uuid: [32]u8,
        new_pane_uuid: [32]u8,
        pane_id: u16,
        vt_fd: posix.fd_t,
        pane: *Pane,
        active_float: bool,
        rollback: ReplacementNewPaneRollback,
        comptime rollback_context: []const u8,
    ) bool {
        if (!self.syncSessionPaneUuidReplacement(old_pane_uuid, new_pane_uuid, pane, active_float)) {
            self.rollbackNewReplacementPane(new_pane_uuid, rollback, rollback_context);
            return false;
        }

        pane.replaceWithPod(pane_id, vt_fd, new_pane_uuid) catch |err| {
            core.logging.logError("terminal", "replacePaneWithPodSynced replaceWithPod failed", err);
            self.rollbackSessionPaneUuidReplacement(old_pane_uuid, new_pane_uuid, pane, active_float);
            self.rollbackNewReplacementPane(new_pane_uuid, rollback, rollback_context);
            return false;
        };
        if (pane.focused) pane_output.syncOuterRemoteSession(pane, self.allocator);
        // Rekey local layout/UI/zoom maps from old_pane_uuid -> new_pane_uuid
        // so splits, zoom, and float UI stay consistent immediately (not only
        // after an async SES snapshot rebuild).
        for (self.view.tab_views.items) |*tab| {
            if (tab.layout.splits.fetchRemove(old_pane_uuid)) |kv| {
                tab.layout.splits.put(new_pane_uuid, kv.value) catch {};
            }
            if (tab.layout.root) |root| {
                rekeyLayoutNodeUuid(root, old_pane_uuid, new_pane_uuid);
            }
            if (tab.layout.focused_pane_uuid) |fu| {
                if (std.mem.eql(u8, &fu, &old_pane_uuid)) {
                    tab.layout.focused_pane_uuid = new_pane_uuid;
                }
            }
        }
        if (self.zoomed_pane_uuid) |zu| {
            if (std.mem.eql(u8, &zu, &old_pane_uuid)) {
                self.zoomed_pane_uuid = new_pane_uuid;
            }
        }
        if (self.float_ui.fetchRemove(old_pane_uuid)) |kv| {
            self.float_ui.put(new_pane_uuid, kv.value) catch {
                var tmp = kv.value;
                tmp.deinit(self.allocator);
            };
        }
        if (self.family_shown.fetchRemove(old_pane_uuid)) |kv| {
            self.family_shown.put(new_pane_uuid, kv.value) catch {};
        }
        self.applyFrontendPaneReplaced(old_pane_uuid, new_pane_uuid);

        return true;
    }

    fn rekeyLayoutNodeUuid(node: *layout_mod.LayoutNode, old_uuid: [32]u8, new_uuid: [32]u8) void {
        switch (node.*) {
            .pane => |*u| {
                if (std.mem.eql(u8, u, &old_uuid)) u.* = new_uuid;
            },
            .split => |sp| {
                rekeyLayoutNodeUuid(sp.first, old_uuid, new_uuid);
                rekeyLayoutNodeUuid(sp.second, old_uuid, new_uuid);
            },
        }
    }

    pub fn respawnFocusedPaneAfterShellDeath(self: *State) bool {
        if (self.view.tab_views.items.len == 0) {
            core.logging.warn("terminal", "respawn shell death: no local tabs remain; creating replacement tab", .{});
            self.createTab() catch |err| {
                core.logging.logError("terminal", "respawn dead pane: failed to create replacement tab", err);
                self.notifications.show("Respawn failed");
                return false;
            };
            self.skip_dead_check = true;
            self.needs_render = true;
            return true;
        }

        const pane = self.currentLayout().getFocusedPane() orelse return false;
        const old_uuid = pane.uuid;
        if (!pane.isAlive() and self.currentLayout().splitCount() <= 1) {
            core.logging.warn("terminal", "respawn shell death: replacing last dead split with fresh tab", .{});
            self.runtime.killPane(old_uuid) catch |err| {
                core.logging.logError("terminal", "respawn dead pane: kill old pane failed", err);
            };
            self.clearTransientPaneState(pane);
            // Clean up all tab-bound floats so they aren't left with stale parent_tab
            // indices once existing tabs are torn down.
            var fi: usize = self.view.float_views.items.len;
            while (fi > 0) {
                fi -= 1;
                const fp = self.view.float_views.items[fi];
                if (self.paneParentTab(fp) == null) continue;
                const fp_uuid = fp.uuid;
                if (self.runtime.isConnected()) {
                    self.runtime.killPane(fp_uuid) catch {};
                }
                @import("float_completion.zig").handleBlockingFloatCompletion(self, fp);
                self.clearTransientPaneState(fp);
                self.clearFloatUi(fp_uuid);
                self.clearLocalFloatState(fp_uuid);
                if (self.runtime.activeFloatUuid()) |active_uuid| {
                    if (std.mem.eql(u8, &active_uuid, &fp_uuid)) {
                        self.setActiveFloatingUuid(null);
                    }
                }
                _ = self.view.float_views.orderedRemove(fi);
                fp.deinit();
                self.allocator.destroy(fp);
            }
            var ti: usize = self.view.tab_views.items.len;
            while (ti > 0) {
                ti -= 1;
                if (self.runtime.isConnected()) {
                    if (self.runtime.tabUuid(ti)) |tab_uuid| {
                        _ = self.syncSessionTabRemovedChecked(tab_uuid, null);
                    }
                }
                var tab = self.view.tab_views.pop().?;
                var split_it = tab.layout.splits.valueIterator();
                while (split_it.next()) |pane_ptr| {
                    if (self.runtime.isConnected() and !std.mem.eql(u8, &pane_ptr.*.uuid, &old_uuid)) {
                        self.runtime.killPane(pane_ptr.*.uuid) catch {};
                    }
                    self.clearTransientPaneState(pane_ptr.*);
                }
                tab.deinit();
            }
            self.runtime.clearTabMeta();
            self.runtime.clearTabFocusMemory();
            self.setActiveTabIndex(0);
            self.runtime.setFocusedPaneUuid(null);
            self.createTab() catch |err| {
                core.logging.logError("terminal", "respawn dead pane: failed to create replacement tab after clearing dead split", err);
                self.notifications.show("Respawn failed");
                return false;
            };
            self.skip_dead_check = true;
            self.needs_render = true;
            return true;
        }

        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        var cwd = self.getReliableCwd(pane);
        if (cwd == null) {
            cwd = core.compat.getcwd(&cwd_buf) catch |err| blk: {
                core.logging.logError("terminal", "respawn dead pane: failed to get fallback cwd", err);
                break :blk null;
            };
        }
        const old_aux = self.runtime.getPaneAux(pane.uuid) catch FrontendRuntime.PaneAuxInfo{
            .created_from = null,
            .focused_from = null,
        };
        const result = self.runtime.createPane(null, cwd, null, null, null, null, null) catch {
            self.notifications.show("Respawn failed");
            return false;
        };
        const vt_fd = self.runtime.getVtFd() orelse {
            self.runtime.killPane(result.uuid) catch {};
            self.notifications.show("Respawn failed: no VT channel");
            return false;
        };

        const active_float = self.paneIsFloating(pane);
        if (!self.replacePaneWithPodSynced(
            old_uuid,
            result.uuid,
            result.pane_id,
            vt_fd,
            pane,
            active_float,
            .kill_new_pane,
            "respawn dead pane: rollback killPane failed after replacement error",
        )) {
            self.notifications.show("Respawn failed");
            return false;
        }

        self.runtime.killPane(old_uuid) catch {};
        const pane_type: FrontendRuntime.PaneType = if (self.paneIsFloating(pane)) .float else .split;
        const cursor = pane.getCursorPos();
        const cursor_style = pane.vt.getCursorStyle();
        const cursor_visible = pane.vt.isCursorVisible();
        const alt_screen = pane.vt.inAltScreen();
        const layout_path = helpers.getLayoutPath(self, pane) catch |err| blk: {
            core.logging.logError("terminal", "respawn dead pane: failed to resolve layout path", err);
            break :blk null;
        };
        defer if (layout_path) |path| self.allocator.free(path);
        self.runtime.updatePaneAux(
            pane.uuid,
            self.activeTabIndex(),
            self.paneIsFloating(pane),
            self.paneIsFocused(pane),
            pane_type,
            old_aux.created_from,
            old_aux.focused_from,
            .{ .x = cursor.x, .y = cursor.y },
            cursor_style,
            cursor_visible,
            alt_screen,
            .{ .cols = pane.width, .rows = pane.height },
            pane.getPwd(),
            null,
            null,
            layout_path,
        ) catch |err| {
            core.logging.logError("terminal", "respawn dead pane: updatePaneAux failed after replacement", err);
            self.notifications.show("Respawn metadata sync failed");
        };

        self.skip_dead_check = true;
        self.needs_render = true;
        return true;
    }

    pub fn syncSessionSplitRatio(
        self: *State,
        first_anchor_uuid: [32]u8,
        second_anchor_uuid: [32]u8,
        ratio: f32,
    ) void {
        return state_sync.syncSessionSplitRatio(self, first_anchor_uuid, second_anchor_uuid, ratio);
    }

    pub fn getCurrentFocusedUuid(self: *State) ?[32]u8 {
        return state_sync.getCurrentFocusedUuid(self);
    }

    pub fn syncPaneAux(self: *State, pane: *Pane, created_from: ?[32]u8) void {
        return state_sync.syncPaneAux(self, pane, created_from);
    }

    pub fn syncNamePool(self: *State) void {
        return state_sync.syncNamePool(self);
    }

    pub fn syncPalettes(self: *State) void {
        return state_sync.syncPalettes(self);
    }

    pub fn unfocusAllPanes(self: *State) void {
        return state_sync.unfocusAllPanes(self);
    }

    pub fn syncPaneFocus(self: *State, pane: *Pane, focused_from: ?[32]u8) void {
        return state_sync.syncPaneFocus(self, pane, focused_from);
    }

    pub fn syncPaneUnfocus(self: *State, pane: *Pane) void {
        return state_sync.syncPaneUnfocus(self, pane);
    }

    pub fn refreshPaneCwd(self: *State, pane: *Pane) ?[]const u8 {
        return state_sync.refreshPaneCwd(self, pane);
    }

    pub fn getSpawnCwd(self: *State, pane: *Pane) ?[]const u8 {
        return state_sync.getSpawnCwd(self, pane);
    }

    pub fn getReliableCwd(self: *State, pane: *Pane) ?[]const u8 {
        return state_sync.getReliableCwd(self, pane);
    }

    pub fn syncFocusedPaneInfo(self: *State) void {
        return state_sync.syncFocusedPaneInfo(self);
    }

    pub fn resizeFloatingPanes(self: *State) void {
        return state_sync.resizeFloatingPanes(self);
    }

    pub fn applyTerminalResize(self: *State, cols: u16, rows: u16) void {
        if (cols == 0 or rows == 0) return;
        if (cols == self.term_width and rows == self.term_height) return;

        self.term_width = cols;
        self.term_height = rows;
        self.recomputeLayoutBounds();
        self.renderer.resize(cols, rows) catch |err| {
            core.logging.logError("terminal", "renderer resize failed after terminal resize", err);
        };
        self.renderer.invalidate();
        self.needs_render = true;
        self.force_full_render = true;
    }

    pub fn setPaneShell(self: *State, uuid: [32]u8, cmd: ?[]const u8, cwd: ?[]const u8, status: ?i32, duration_ms: ?u64, jobs: ?u16) void {
        self.runtime.setPaneShell(uuid, cmd, cwd, status, duration_ms, jobs);
    }

    pub fn setPaneShellRunning(self: *State, uuid: [32]u8, running: bool, started_at_ms: ?u64, cmd: ?[]const u8, cwd: ?[]const u8, jobs: ?u16) void {
        self.runtime.setPaneShellRunning(uuid, running, started_at_ms, cmd, cwd, jobs);
    }

    pub fn clearPaneShellStartedAt(self: *State, uuid: [32]u8) void {
        self.runtime.clearPaneShellStartedAt(uuid);
    }

    pub fn setPaneSesInfo(self: *State, uuid: [32]u8, shell_pid: ?i32, ses_state: u8, created_at: i64) void {
        self.runtime.setPaneSesInfo(uuid, shell_pid, ses_state, created_at);
    }

    pub fn setPaneProc(self: *State, uuid: [32]u8, name: ?[]const u8, pid: ?i32) void {
        self.runtime.setPaneProc(uuid, name, pid);
    }

    pub fn setPaneObservers(self: *State, uuid: [32]u8, observers: u16, blocked: bool) void {
        self.runtime.setPaneObservers(uuid, observers, blocked);
    }

    pub fn getPaneShell(self: *const State, uuid: [32]u8) ?PaneShellInfo {
        return self.runtime.getPaneShell(uuid);
    }

    pub fn getPaneProc(self: *const State, uuid: [32]u8) ?PaneProcInfo {
        return self.runtime.getPaneProc(uuid);
    }

    pub fn paneExitCode(self: *const State, uuid: [32]u8) u8 {
        const shell_info = self.getPaneShell(uuid) orelse return 0;
        const status = shell_info.status orelse return 0;
        if (status < 0) return 0;
        return @intCast(@min(status, std.math.maxInt(u8)));
    }

    pub fn paneRealCwd(self: *const State, pane: *Pane) ?[]const u8 {
        if (pane.getPwd()) |pwd| {
            return pwd;
        }
        if (self.getPaneShell(pane.uuid)) |shell_info| {
            if (shell_info.cwd) |cwd| {
                return cwd;
            }
        }
        return null;
    }

    pub fn paneFloatState(self: *const State, pane: *const Pane) ?core.session_model.SessionFloat {
        return self.runtime.floatState(pane.uuid);
    }

    /// The record that owns `pane`'s OUTER state: its family's, which is the
    /// root's. A float with no family is its own root, so this is the same
    /// record for every float that has no sub-floats.
    ///
    /// The frame, where it sits and whether it is on screen belong to the
    /// family. Stepping chips changes only what is drawn inside it.
    pub fn outerFloatState(self: *const State, pane: *const Pane) ?core.session_model.SessionFloat {
        const own = self.runtime.floatState(pane.uuid) orelse return null;
        const root = core.session_model.familyRoot(own);
        if (std.mem.eql(u8, &root, &pane.uuid)) return own;
        return self.runtime.floatState(root) orelse own;
    }

    /// The float UI state that owns `pane`'s outer appearance: the family's.
    ///
    /// A member keeps its own entry for what belongs to it alone — its title,
    /// its sticky directory, its exit key — and that is read through
    /// `floatUiConst`.
    fn outerUi(self: *const State, pane: *const Pane) ?*const FloatUiState {
        if (self.runtime.floatState(pane.uuid)) |own| {
            const root = core.session_model.familyRoot(own);
            if (!std.mem.eql(u8, &root, &pane.uuid)) {
                if (self.float_ui.getPtr(root)) |ui| return ui;
            }
        }
        return self.float_ui.getPtr(pane.uuid);
    }

    /// Whether `pane` is the member of its family currently inside the frame.
    ///
    /// True for a float with no family: it is the only member it has.
    /// If the recorded `family_shown` chip was closed, falls back to the
    /// lowest surviving chip so a family can never become permanently invisible.
    pub fn isCurrentFamilyMember(self: *const State, pane: *const Pane) bool {
        const own = self.runtime.floatState(pane.uuid) orelse return true;
        const root = core.session_model.familyRoot(own);
        const want = self.family_shown.get(root) orelse 0;
        if (own.family_index == want) return true;
        var buf: [16]FamilyMember = undefined;
        const members = self.familyMembers(root, &buf);
        if (members.len == 0) return true;
        for (members) |m| {
            if (m.index == want) return false;
        }
        return std.mem.eql(u8, &members[0].uuid, &pane.uuid);
    }

    /// Push every member of `pane`'s family to the session.
    ///
    /// Visibility belongs to the family, so a change to it has to reach every
    /// member's record: syncing only the one in hand left the siblings' records
    /// saying the opposite, and the next snapshot handed that back as the
    /// family's state.
    ///
    /// Returns what the sync of `pane` itself reported, which is what the
    /// callers already branch on.
    pub fn syncFamilyFloats(self: *State, pane: *Pane, active: bool) bool {
        const root = self.familyRootOf(pane) orelse return self.syncSessionFloatChecked(pane, active);
        var buf: [16]FamilyMember = undefined;
        const members = self.familyMembers(root, &buf);
        // Sync the active member first so SES moves `active_float_uuid` to it
        // before siblings sync with `active = false` (avoiding any intermediate
        // pushed snapshot with `active_float_uuid = null`).
        const own = self.syncSessionFloatChecked(pane, active);
        for (members) |m| {
            if (std.mem.eql(u8, &m.uuid, &pane.uuid)) continue;
            _ = self.syncSessionFloatChecked(m.pane, false);
        }
        return own;
    }

    /// Where the family's current member sits in the float view list.
    ///
    /// Null when `pane` has no family, so a caller that matched a float by key
    /// keeps the pane it found.
    pub fn familyCurrentIndex(self: *const State, pane: *const Pane) ?usize {
        const root = self.familyRootOf(pane) orelse return null;
        var buf: [16]FamilyMember = undefined;
        const members = self.familyMembers(root, &buf);
        if (members.len < 2) return null;
        const want: u8 = self.family_shown.get(root) orelse 0;
        var target = members[0].uuid;
        for (members) |m| {
            if (m.index == want) {
                target = m.uuid;
                break;
            }
        }
        for (self.view.float_views.items, 0..) |fp, i| {
            if (std.mem.eql(u8, &fp.uuid, &target)) return i;
        }
        return null;
    }

    /// Point the family's frame at `member`, without touching whether the
    /// family is on screen.
    fn setFamilyShown(self: *State, root: [32]u8, index: u8) void {
        self.family_shown.put(root, index) catch |err| {
            core.logging.logError("terminal", "failed to record the family's current chip", err);
        };
    }

    pub fn paneIsFloating(self: *const State, pane: *const Pane) bool {
        return self.runtime.floatState(pane.uuid) != null;
    }

    pub fn paneIsFocused(self: *const State, pane: *const Pane) bool {
        if (self.runtime.focusedPaneUuid()) |uuid| {
            return std.mem.eql(u8, &uuid, &pane.uuid);
        }
        return pane.focused;
    }

    pub fn paneParentTab(self: *const State, pane: *const Pane) ?usize {
        if (self.outerFloatState(pane)) |float_state| return float_state.parent_tab;
        for (self.view.tab_views.items, 0..) |*tab, idx| {
            if (tab.layout.splits.contains(pane.uuid)) return idx;
        }
        return null;
    }

    pub fn paneVisibleOnTab(self: *const State, pane: *const Pane, tab: usize) bool {
        // A family is one float: on screen or not as a whole, whichever member
        // is inside the frame. Every member answers from the root's record.
        if (self.outerFloatState(pane)) |float_state| {
            if (float_state.parent_tab) |parent| {
                return parent == tab and float_state.visible;
            }
            if (tab >= 64) return false;
            return (float_state.tab_visible & (@as(u64, 1) << @intCast(tab))) != 0;
        }
        return true;
    }

    pub fn paneNavigatable(self: *const State, pane: *const Pane) bool {
        if (self.outerUi(pane)) |ui| return ui.navigatable;
        return false;
    }

    pub fn paneFloatKey(self: *const State, pane: *const Pane) u8 {
        if (self.outerFloatState(pane)) |float_state| return float_state.float_key;
        return 0;
    }

    pub fn paneSticky(self: *const State, pane: *const Pane) bool {
        if (self.outerFloatState(pane)) |float_state| return float_state.sticky;
        return false;
    }

    pub fn paneIsPwd(self: *const State, pane: *const Pane) bool {
        if (self.outerFloatState(pane)) |float_state| return float_state.is_pwd;
        return false;
    }

    pub fn floatUi(self: *State, pane: *const Pane) ?*FloatUiState {
        return self.float_ui.getPtr(pane.uuid);
    }

    pub fn floatUiConst(self: *const State, pane: *const Pane) ?*const FloatUiState {
        return self.float_ui.getPtr(pane.uuid);
    }

    /// By uuid, for a caller that is about to change which uuid a pane carries
    /// and needs what the target already had.
    pub fn floatUiByUuid(self: *const State, uuid: [32]u8) ?*const FloatUiState {
        return self.float_ui.getPtr(uuid);
    }

    pub fn ensureFloatUi(self: *State, pane_uuid: [32]u8) ?*FloatUiState {
        const entry = self.float_ui.getOrPut(pane_uuid) catch |err| {
            core.logging.logError("terminal", "failed to allocate float UI state", err);
            return null;
        };
        if (!entry.found_existing) {
            entry.value_ptr.* = .{};
        }
        return entry.value_ptr;
    }

    pub fn clearFloatUi(self: *State, pane_uuid: [32]u8) void {
        if (self.float_ui.fetchRemove(pane_uuid)) |entry| {
            var ui = entry.value;
            ui.deinit(self.allocator);
        }
        if (self.float_rename_uuid) |uuid| {
            if (std.mem.eql(u8, &uuid, &pane_uuid)) {
                self.float_rename_uuid = null;
                self.float_rename_buf.clearRetainingCapacity();
            }
        }
    }

    pub fn setPaneFloatUi(self: *State, pane_uuid: [32]u8, cfg: PaneFloatUiConfig) bool {
        var next = FloatUiState{
            .border_x = cfg.border_x,
            .border_y = cfg.border_y,
            .border_w = cfg.border_w,
            .border_h = cfg.border_h,
            .border_color = cfg.border_color,
            .width_pct = cfg.width_pct,
            .height_pct = cfg.height_pct,
            .pos_x_pct = cfg.pos_x_pct,
            .pos_y_pct = cfg.pos_y_pct,
            .pad_x = cfg.pad_x,
            .pad_y = cfg.pad_y,
            .navigatable = cfg.navigatable,
            .retained_after_exit = cfg.retained_after_exit,
            .capture_output = cfg.capture_output,
            .closed_by_exit_key = cfg.closed_by_exit_key,
            .float_style = cfg.float_style,
        };
        if (cfg.pwd_dir) |dir| {
            next.pwd_dir = self.allocator.dupe(u8, dir) catch {
                core.logging.logError("terminal", "failed to allocate float pwd dir", error.OutOfMemory);
                next.deinit(self.allocator);
                return false;
            };
        }
        if (cfg.exit_key) |key| {
            next.exit_key = self.allocator.dupe(u8, key) catch {
                core.logging.logError("terminal", "failed to allocate float exit key", error.OutOfMemory);
                next.deinit(self.allocator);
                return false;
            };
        }
        if (cfg.float_title) |title| {
            next.float_title = self.allocator.dupe(u8, title) catch {
                core.logging.logError("terminal", "failed to allocate float title", error.OutOfMemory);
                next.deinit(self.allocator);
                return false;
            };
        }
        const ui = self.ensureFloatUi(pane_uuid) orelse {
            next.deinit(self.allocator);
            return false;
        };
        ui.deinit(self.allocator);
        ui.* = next;
        return true;
    }

    pub fn setPaneBorderFrame(
        self: *State,
        pane_uuid: [32]u8,
        border_x: u16,
        border_y: u16,
        border_w: u16,
        border_h: u16,
        border_color: core.BorderColor,
    ) void {
        if (self.ensureFloatUi(pane_uuid)) |ui| {
            ui.border_x = border_x;
            ui.border_y = border_y;
            ui.border_w = border_w;
            ui.border_h = border_h;
            ui.border_color = border_color;
        }
    }

    pub fn setPaneFloatGeometryUi(
        self: *State,
        pane_uuid: [32]u8,
        width_pct: u8,
        height_pct: u8,
        pos_x_pct: u8,
        pos_y_pct: u8,
        pad_x: u8,
        pad_y: u8,
    ) void {
        if (self.ensureFloatUi(pane_uuid)) |ui| {
            ui.width_pct = width_pct;
            ui.height_pct = height_pct;
            ui.pos_x_pct = pos_x_pct;
            ui.pos_y_pct = pos_y_pct;
            ui.pad_x = pad_x;
            ui.pad_y = pad_y;
        }
    }

    pub fn swapPaneFloatUi(self: *State, a_uuid: [32]u8, b_uuid: [32]u8) void {
        const a_root = if (self.runtime.floatState(a_uuid)) |fs| core.session_model.familyRoot(fs) else a_uuid;
        const b_root = if (self.runtime.floatState(b_uuid)) |fs| core.session_model.familyRoot(fs) else b_uuid;
        if (std.mem.eql(u8, &a_root, &b_root)) return;
        const a = self.float_ui.getPtr(a_root) orelse {
            core.logging.warn("terminal", "swapPaneFloatUi skipped: first pane has no float UI state", .{});
            return;
        };
        const b = self.float_ui.getPtr(b_root) orelse {
            core.logging.warn("terminal", "swapPaneFloatUi skipped: second pane has no float UI state", .{});
            return;
        };

        std.mem.swap(u16, &a.border_x, &b.border_x);
        std.mem.swap(u16, &a.border_y, &b.border_y);
        std.mem.swap(u16, &a.border_w, &b.border_w);
        std.mem.swap(u16, &a.border_h, &b.border_h);
        std.mem.swap(u8, &a.width_pct, &b.width_pct);
        std.mem.swap(u8, &a.height_pct, &b.height_pct);
        std.mem.swap(u8, &a.pos_x_pct, &b.pos_x_pct);
        std.mem.swap(u8, &a.pos_y_pct, &b.pos_y_pct);
        std.mem.swap(u8, &a.pad_x, &b.pad_x);
        std.mem.swap(u8, &a.pad_y, &b.pad_y);
    }

    pub fn paneBorderX(self: *const State, pane: *const Pane) u16 {
        if (self.outerUi(pane)) |ui| return ui.border_x;
        return 0;
    }

    pub fn paneBorderY(self: *const State, pane: *const Pane) u16 {
        if (self.outerUi(pane)) |ui| return ui.border_y;
        return 0;
    }

    pub fn paneBorderW(self: *const State, pane: *const Pane) u16 {
        if (self.outerUi(pane)) |ui| return ui.border_w;
        return 0;
    }

    pub fn paneBorderH(self: *const State, pane: *const Pane) u16 {
        if (self.outerUi(pane)) |ui| return ui.border_h;
        return 0;
    }

    pub fn paneBorderColor(self: *const State, pane: *const Pane) core.BorderColor {
        if (self.outerUi(pane)) |ui| return ui.border_color;
        return .{};
    }

    pub fn mainFloatPane(self: *const State, pane: *const Pane) *const Pane {
        const fs = self.runtime.floatState(pane.uuid) orelse return pane;
        const parent_uuid = fs.parent_float orelse return pane;
        for (self.view.float_views.items) |fp| {
            if (std.mem.eql(u8, &fp.uuid, &parent_uuid)) return fp;
        }
        return pane;
    }

    pub fn paneFloatStyle(self: *const State, pane: *const Pane) ?*const core.FloatStyle {
        const root = self.mainFloatPane(pane);
        if (root != pane) {
            if (self.outerUi(root)) |ui| {
                if (ui.float_style) |s| return s;
            }
        }
        if (self.outerUi(pane)) |ui| return ui.float_style;
        return null;
    }

    pub fn paneFloatHasShadow(self: *const State, pane: *const Pane) bool {
        if (self.paneFloatStyle(pane)) |style| {
            return style.shadow_color != null;
        }
        return false;
    }

    pub const FloatUsableArea = struct {
        w: u16,
        h: u16,
    };

    pub const FloatFrame = struct {
        usable_w: u16,
        usable_h: u16,
        outer_x: u16,
        outer_y: u16,
        outer_w: u16,
        outer_h: u16,
        content_x: u16,
        content_y: u16,
        content_w: u16,
        content_h: u16,
        max_x: u16,
        max_y: u16,
    };

    pub fn floatUsableArea(self: *const State, shadow_enabled: bool) FloatUsableArea {
        const avail_w: u16 = self.layout_width;
        const avail_h: u16 = self.layout_height;
        return .{
            .w = if (shadow_enabled and self.margin_right == 0) (avail_w -| 1) else avail_w,
            .h = if (shadow_enabled and self.status_height == 0 and self.margin_bottom == 0) (avail_h -| 1) else avail_h,
        };
    }

    pub fn floatFrameFromValues(
        self: *const State,
        width_pct: u16,
        height_pct: u16,
        pos_x_pct: u16,
        pos_y_pct: u16,
        pad_x_cfg: u16,
        pad_y_cfg: u16,
        shadow_enabled: bool,
    ) FloatFrame {
        const usable = self.floatUsableArea(shadow_enabled);
        const width = @min(width_pct, 100);
        const height = @min(height_pct, 100);
        const pos_x = @min(pos_x_pct, 100);
        const pos_y = @min(pos_y_pct, 100);

        const outer_w: u16 = @intCast(@as(u32, usable.w) * @as(u32, width) / 100);
        const outer_h: u16 = @intCast(@as(u32, usable.h) * @as(u32, height) / 100);
        const max_x: u16 = usable.w -| outer_w;
        const max_y: u16 = usable.h -| outer_h;
        const outer_x: u16 = self.layout_x + @as(u16, @intCast(@as(u32, max_x) * @as(u32, pos_x) / 100));
        const outer_y: u16 = self.layout_y + @as(u16, @intCast(@as(u32, max_y) * @as(u32, pos_y) / 100));
        const pad_x: u16 = 1 + pad_x_cfg;
        const pad_y: u16 = 1 + pad_y_cfg;

        // Side panels reserve columns from the CONTENT, never from the border:
        // the frame keeps its position and size, and the program inside gets a
        // narrower pty. Asymmetric on purpose — a panel on one side must not
        // shift the float.
        const decor = &self.config.decor;
        const left_inset = decor.leftInset();
        const right_inset = decor.rightInset();

        return .{
            .usable_w = usable.w,
            .usable_h = usable.h,
            .outer_x = outer_x,
            .outer_y = outer_y,
            .outer_w = outer_w,
            .outer_h = outer_h,
            .content_x = outer_x + pad_x + left_inset,
            .content_y = outer_y + pad_y,
            .content_w = outer_w -| (pad_x * 2) -| left_inset -| right_inset,
            .content_h = outer_h -| (pad_y * 2),
            .max_x = max_x,
            .max_y = max_y,
        };
    }

    pub fn floatFrameForPane(self: *const State, pane: *const Pane) FloatFrame {
        return self.floatFrameFromValues(
            self.paneFloatWidthPct(pane),
            self.paneFloatHeightPct(pane),
            self.paneFloatPosXPct(pane),
            self.paneFloatPosYPct(pane),
            self.paneFloatPadX(pane),
            self.paneFloatPadY(pane),
            self.paneFloatHasShadow(pane),
        );
    }

    pub fn paneFloatTitle(self: *const State, pane: *const Pane) ?[]const u8 {
        if (self.floatUiConst(pane)) |ui| return ui.float_title;
        return null;
    }

    pub fn setPaneFloatTitle(self: *State, pane_uuid: [32]u8, title: ?[]const u8) bool {
        const ui = self.ensureFloatUi(pane_uuid) orelse {
            core.logging.warn("terminal", "setPaneFloatTitle skipped: failed to ensure float UI state", .{});
            return false;
        };
        const next_title = if (title) |value|
            self.allocator.dupe(u8, value) catch |err| {
                core.logging.logError("terminal", "failed to allocate pane float title", err);
                return false;
            }
        else
            null;
        if (ui.float_title) |old| {
            self.allocator.free(old);
            ui.float_title = null;
        }
        ui.float_title = next_title;
        return true;
    }

    pub fn panePwdDir(self: *const State, pane: *const Pane) ?[]const u8 {
        // A sub-float shares its family root's per-CWD/per-git directory identity.
        if (self.outerUi(pane)) |ui| {
            if (ui.pwd_dir) |dir| return dir;
        }
        if (self.floatUiConst(pane)) |ui| return ui.pwd_dir;
        return null;
    }

    pub fn setPanePwdDir(self: *State, pane_uuid: [32]u8, pwd_dir: ?[]const u8) bool {
        const ui = self.ensureFloatUi(pane_uuid) orelse return false;
        if (ui.pwd_dir) |old| {
            self.allocator.free(old);
            ui.pwd_dir = null;
        }
        if (pwd_dir) |dir| {
            ui.pwd_dir = self.allocator.dupe(u8, dir) catch {
                core.logging.logError("terminal", "failed to allocate float pwd dir", error.OutOfMemory);
                return false;
            };
        }
        return true;
    }

    pub fn paneCaptureOutput(self: *const State, pane: *const Pane) bool {
        if (self.floatUiConst(pane)) |ui| return ui.capture_output;
        return false;
    }

    pub fn setPaneCaptureOutput(self: *State, pane_uuid: [32]u8, capture_output: bool) void {
        if (self.ensureFloatUi(pane_uuid)) |ui| {
            ui.capture_output = capture_output;
        }
    }

    pub fn paneExitKey(self: *const State, pane: *const Pane) ?[]const u8 {
        if (self.floatUiConst(pane)) |ui| return ui.exit_key;
        return null;
    }

    pub fn paneClosedByExitKey(self: *const State, pane_uuid: [32]u8) bool {
        if (self.float_ui.get(pane_uuid)) |ui| return ui.closed_by_exit_key;
        return false;
    }

    pub fn setPaneClosedByExitKey(self: *State, pane_uuid: [32]u8, closed: bool) void {
        if (self.ensureFloatUi(pane_uuid)) |ui| {
            ui.closed_by_exit_key = closed;
        }
    }

    pub fn paneFloatWidthPct(self: *const State, pane: *const Pane) u8 {
        if (self.outerUi(pane)) |ui| return ui.width_pct;
        return 60;
    }

    pub fn paneFloatHeightPct(self: *const State, pane: *const Pane) u8 {
        if (self.outerUi(pane)) |ui| return ui.height_pct;
        return 60;
    }

    pub fn paneFloatPosXPct(self: *const State, pane: *const Pane) u8 {
        if (self.outerUi(pane)) |ui| return ui.pos_x_pct;
        return 50;
    }

    pub fn paneFloatPosYPct(self: *const State, pane: *const Pane) u8 {
        if (self.outerUi(pane)) |ui| return ui.pos_y_pct;
        return 50;
    }

    pub fn paneFloatPadX(self: *const State, pane: *const Pane) u8 {
        if (self.outerUi(pane)) |ui| return ui.pad_x;
        return 1;
    }

    pub fn paneFloatPadY(self: *const State, pane: *const Pane) u8 {
        if (self.outerUi(pane)) |ui| return ui.pad_y;
        return 0;
    }

    pub fn setLocalFloatState(
        self: *State,
        pane_uuid: [32]u8,
        parent_tab: ?usize,
        visible: bool,
        tab_visible: u64,
        sticky: bool,
        is_pwd: bool,
        float_key: u8,
        width_pct: u8,
        height_pct: u8,
        pos_x_pct: u8,
        pos_y_pct: u8,
        pad_x: u8,
        pad_y: u8,
        active: bool,
    ) void {
        self.runtime.syncFloatState(.{
            .pane_uuid = pane_uuid,
            .parent_tab = parent_tab,
            .visible = visible,
            .tab_visible = tab_visible,
            .sticky = sticky,
            .is_pwd = is_pwd,
            .float_key = float_key,
            .width_pct = width_pct,
            .height_pct = height_pct,
            .pos_x_pct = pos_x_pct,
            .pos_y_pct = pos_y_pct,
            .pad_x = pad_x,
            .pad_y = pad_y,
        }, active);
    }

    pub fn clearLocalFloatState(self: *State, pane_uuid: [32]u8) void {
        self.runtime.removeLocalFloatState(pane_uuid);
    }

    /// Every float record this session holds, newest-last, into `out`.
    ///
    /// A fixed buffer because the only caller is picking a family number and a
    /// session with more floats than this has bigger problems than numbering.
    fn collectFloatStates(
        self: *const State,
        out: *[64]core.session_model.SessionFloat,
    ) []core.session_model.SessionFloat {
        var n: usize = 0;
        for (self.view.float_views.items) |fp| {
            if (n >= out.len) break;
            out[n] = self.runtime.floatState(fp.uuid) orelse continue;
            n += 1;
        }
        return out[0..n];
    }

    /// One member of a family, for navigating and drawing chips.
    pub const FamilyMember = struct { uuid: [32]u8, index: u8, pane: *Pane };

    /// Every member of the family `root` belongs to, in chip order.
    ///
    /// Chip order, not creation order: the numbers are what the user sees and
    /// navigates by, so `ctrl+alt+down` must follow 0,1,2,3 even when chip 2
    /// was opened last to refill a gap.
    pub fn familyMembers(
        self: *const State,
        root: [32]u8,
        out: *[16]FamilyMember,
    ) []FamilyMember {
        var n: usize = 0;
        for (self.view.float_views.items) |fp| {
            if (n >= out.len) break;
            const fs = self.runtime.floatState(fp.uuid) orelse continue;
            if (!std.mem.eql(u8, &core.session_model.familyRoot(fs), &root)) continue;
            out[n] = .{ .uuid = fp.uuid, .index = fs.family_index, .pane = fp };
            n += 1;
        }
        const slice = out[0..n];
        std.mem.sort(FamilyMember, slice, {}, struct {
            fn lt(_: void, a: FamilyMember, b: FamilyMember) bool {
                return a.index < b.index;
            }
        }.lt);
        return slice;
    }

    /// The family a pane belongs to, or null when it is not a float.
    pub fn familyRootOf(self: *const State, pane: *const Pane) ?[32]u8 {
        const fs = self.runtime.floatState(pane.uuid) orelse return null;
        return core.session_model.familyRoot(fs);
    }

    /// Show exactly one member of a family and hide the others.
    ///
    /// A family occupies one rectangle, so two members visible at once would
    /// draw over each other. Switching members is therefore a single operation
    /// rather than a hide followed by a show -- those leave a frame with
    /// nothing visible, which reads as the float having closed.
    /// `sync_others` false keeps the siblings' new visibility local.
    ///
    /// Every sync is a BLOCKING round trip to SES, and this is called from
    /// inside the float-request handler, where the caller is already waiting
    /// and SES may be pushing a snapshot down the same socket. Syncing a whole
    /// family there left the request unanswered often enough to time out.
    ///
    /// The shown member still syncs whatever happens -- that is what records
    /// the family, and without it the next pushed snapshot undoes the adoption.
    /// The siblings' `visible` flag stays local: SES's copy matters only on
    /// reattach, where a stale flag costs a redraw, while a stalled request
    /// costs the whole float.
    pub fn showFamilyMember(self: *State, member_uuid: [32]u8, sync_others: bool) bool {
        const target = self.findPaneByUuid(member_uuid) orelse return false;
        const root = self.familyRootOf(target) orelse return false;
        const tab = self.activeTabIndex();

        var buf: [16]FamilyMember = undefined;
        const members = self.familyMembers(root, &buf);
        if (members.len == 0) return false;

        const old_uuid = self.getCurrentFocusedUuid();
        if (self.activeFloatingIndex()) |afi| {
            if (afi < self.view.float_views.items.len and self.view.float_views.items[afi] != target) {
                self.syncPaneUnfocus(self.view.float_views.items[afi]);
            }
        } else if (self.currentLayout().getFocusedPane()) |tiled| {
            self.syncPaneUnfocus(tiled);
        }

        // Which member is inside the frame, and nothing else: the family's
        // visibility is the float's and a step must not disturb it. The float
        // is put on screen if it was not, because asking for a member is
        // asking to see it.
        for (members) |m| {
            if (std.mem.eql(u8, &m.uuid, &member_uuid)) {
                self.setFamilyShown(root, m.index);
                break;
            }
        }
        if (!self.paneVisibleOnTab(target, tab)) {
            self.setPaneVisibleOnTab(target, tab, true);
        }
        _ = self.syncFamilyFloats(target, true);
        _ = sync_others;
        self.setActiveFloatingUuid(member_uuid);
        for (self.view.float_views.items, 0..) |fp, i| {
            if (std.mem.eql(u8, &fp.uuid, &member_uuid)) {
                self.setActiveFloatingIndex(i);
                break;
            }
        }
        self.rememberFloatingFocus(target);
        self.syncPaneFocus(target, old_uuid);
        self.renderer.invalidate();
        self.needs_render = true;
        self.force_full_render = true;
        return true;
    }

    /// Step to the next or previous chip in the family holding `pane`, wrapping.
    ///
    /// Wraps because a family is a short ring the user flicks through, and
    /// stopping at the ends would make `ctrl+alt+down` feel broken on the last
    /// member. Returns false when the pane is not in a family of two or more,
    /// so the caller can leave the keypress to whatever it meant before.
    pub fn stepFamilyMember(self: *State, pane: *const Pane, forward: bool) bool {
        const root = self.familyRootOf(pane) orelse return false;
        var buf: [16]FamilyMember = undefined;
        const members = self.familyMembers(root, &buf);
        if (members.len < 2) return false;

        var at: usize = 0;
        for (members, 0..) |m, i| {
            if (std.mem.eql(u8, &m.uuid, &pane.uuid)) {
                at = i;
                break;
            }
        }
        const next = if (forward)
            (at + 1) % members.len
        else
            (at + members.len - 1) % members.len;
        return self.showFamilyMember(members[next].uuid, true);
    }

    /// Make `child` a member of `parent`'s family.
    ///
    /// The child takes the family's identity, not its own: the parent's toggle
    /// key (so one key reaches the whole family), the parent's rectangle and
    /// tab binding (so a member appears exactly where the family lives), and
    /// the lowest free chip number.
    ///
    /// A sub-float opened BY a sub-float joins the same family rather than
    /// nesting a level deeper: the design is one row of chips per float, and a
    /// tree of unbounded depth has no way to show itself in a title row.
    pub fn adoptIntoFloatFamily(self: *State, child: [32]u8, parent: [32]u8, switch_shown: bool) bool {
        const parent_state = self.runtime.floatState(parent) orelse {
            core.logging.warn("terminal", "adopt: no float record for the parent", .{});
            return false;
        };
        var child_state = self.runtime.floatState(child) orelse {
            core.logging.warn("terminal", "adopt: no float record for the child", .{});
            return false;
        };
        const root = core.session_model.familyRoot(parent_state);
        const root_state = self.runtime.floatState(root) orelse parent_state;

        var buf: [64]core.session_model.SessionFloat = undefined;
        const floats = self.collectFloatStates(&buf);

        child_state.parent_float = root;
        child_state.family_index = core.session_model.nextFamilyIndex(floats, root);
        child_state.float_key = root_state.float_key;
        child_state.parent_tab = root_state.parent_tab;
        child_state.visible = root_state.visible;
        child_state.tab_visible = root_state.tab_visible;
        child_state.sticky = root_state.sticky;
        child_state.is_pwd = root_state.is_pwd;
        // The rectangle is mirrored into the child's record for the daemon and
        // for a reattach; the frontend reads the family's, never this copy.
        child_state.width_pct = root_state.width_pct;
        child_state.height_pct = root_state.height_pct;
        child_state.pos_x_pct = root_state.pos_x_pct;
        child_state.pos_y_pct = root_state.pos_y_pct;
        child_state.pad_x = root_state.pad_x;
        child_state.pad_y = root_state.pad_y;

        if (self.findPaneByUuid(root)) |root_pane| {
            if (self.panePwdDir(root_pane)) |dir| {
                _ = self.setPanePwdDir(child, dir);
            }
        }

        self.runtime.syncFloatState(child_state, false);
        if (switch_shown) {
            self.setFamilyShown(root, child_state.family_index);
        }
        self.resizeFloatingPanes();
        return true;
    }

    /// Show or hide the float `pane` belongs to — every member of its family,
    /// so the daemon's records agree with the one frame the family draws.
    pub fn setPaneVisibleOnTab(self: *State, pane: *const Pane, tab: usize, visible: bool) void {
        const root = self.familyRootOf(pane) orelse {
            self.runtime.setFloatVisibleOnTab(pane.uuid, tab, visible);
            return;
        };
        var buf: [16]FamilyMember = undefined;
        for (self.familyMembers(root, &buf)) |m| {
            self.runtime.setFloatVisibleOnTab(m.uuid, tab, visible);
        }
    }

    pub fn togglePaneVisibleOnTab(self: *State, pane: *const Pane, tab: usize) void {
        self.setPaneVisibleOnTab(pane, tab, !self.paneVisibleOnTab(pane, tab));
    }

    pub fn setPaneFloatGeometry(
        self: *State,
        pane: *const Pane,
        width_pct: u8,
        height_pct: u8,
        pos_x_pct: u8,
        pos_y_pct: u8,
        pad_x: u8,
        pad_y: u8,
    ) void {
        // Geometry belongs to the whole family: update the root UI and every
        // member's projection record so sub-floats stay aligned with chip 0.
        const root = self.familyRootOf(pane) orelse pane.uuid;
        self.setPaneFloatGeometryUi(root, width_pct, height_pct, pos_x_pct, pos_y_pct, pad_x, pad_y);
        var buf: [16]FamilyMember = undefined;
        const members = self.familyMembers(root, &buf);
        if (members.len > 0) {
            for (members) |m| {
                self.runtime.setFloatGeometry(m.uuid, width_pct, height_pct, pos_x_pct, pos_y_pct, pad_x, pad_y);
            }
        } else {
            self.runtime.setFloatGeometry(
                pane.uuid,
                width_pct,
                height_pct,
                pos_x_pct,
                pos_y_pct,
                pad_x,
                pad_y,
            );
        }
    }

    pub fn reindexFloatParentTabsAfterRemovedTab(self: *State, removed_idx: usize) void {
        self.runtime.reindexFloatParentTabsAfterRemovedTab(removed_idx);
    }

    pub fn normalizeFloatParentTabs(self: *State, tab_count: usize) usize {
        return self.runtime.normalizeFloatParentTabs(tab_count);
    }

    pub fn setPaneNameOwned(self: *State, uuid: [32]u8, name_owned: []u8) void {
        self.runtime.setPaneNameOwned(uuid, name_owned);
    }

    pub fn paneName(self: *const State, uuid: [32]u8) ?[]const u8 {
        return self.runtime.paneName(uuid);
    }

    pub fn hasPaneName(self: *const State, uuid: [32]u8) bool {
        return self.runtime.hasPaneName(uuid);
    }

    pub fn removePaneProcMetadata(self: *State, uuid: [32]u8) void {
        self.runtime.removePaneProc(uuid);
    }

    pub fn removePaneName(self: *State, uuid: [32]u8) void {
        self.runtime.removePaneName(uuid);
    }
};
