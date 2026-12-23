const std = @import("std");
const posix = std.posix;
const core = @import("core");
const pop = @import("pop");

const layout_mod = @import("layout.zig");
const Layout = layout_mod.Layout;
const Pane = @import("pane.zig").Pane;

const NotificationManager = pop.notification.NotificationManager;

/// Pending action that needs confirmation.
pub const PendingAction = enum {
    exit,
    /// Shell asked permission to exit (pre-exit handshake)
    exit_intent,
    detach,
    disown,
    close,
    pane_close, // Close split pane only (not tab)
    adopt_choose, // Choosing which orphaned pane to adopt
    adopt_confirm, // Confirming destroy vs swap
    layout_save_choose, // Choosing local/global/both for layout save
    layout_load_picker, // Choosing which saved layout to load in-mux
    layout_load_choose, // Choosing replace/detach for selected saved layout
    layout_delete_confirm, // Confirming removal of a saved layout in-mux
    attention_choose, // Choosing a pane needing attention to jump to or clear
    html_serve_scope, // Choosing focused pane/float vs whole tab to serve
    html_serve_input, // Entering IP:port for live HTML preview server
    html_serve_menu, // Controlling an already running HTML preview server
    /// Bare `hexe` startup, level 1: exactly one session rooted at this cwd.
    startup_attach_confirm,
    /// Bare `hexe` startup, level 1: several sessions rooted at this cwd (or all).
    startup_attach_choose,
    /// Bare `hexe` startup, level 2: a local .hexe.lua exists.
    startup_layout_confirm,
    /// Interactive `hexe attach` picker (no args, `attach .`, or ambiguous prefix).
    attach_choose,
    /// Confirmation before killing a session from the startup or attach picker.
    chooser_kill_confirm,
    /// Startup / attach saved-layouts picker (toggled with 'l').
    startup_saved_layouts_choose,
    /// Confirmation before removing a saved layout from startup / attach picker.
    startup_layout_delete_confirm,
};

/// Post-teardown summary printed to the user's normal terminal screen once
/// raw mode and the alternate screen have been restored.
pub const ExitSummary = struct {
    pub const Kind = enum {
        none,
        detached,
        stolen,
        disconnected,
        detach_failed,
    };

    kind: Kind = .none,
    session_uuid: [32]u8 = @splat(0),
    session_name_buf: [64]u8 = undefined,
    session_name_len: usize = 0,
    pane_count: usize = 0,

    pub fn sessionName(self: *const ExitSummary) []const u8 {
        return self.session_name_buf[0..self.session_name_len];
    }
};

/// Mode of the tab-less vaxis session chooser.
pub const ChooserMode = enum {
    none,
    /// Bare `hexe`: same-dir sessions -> `.hexe.lua` -> plain new session.
    startup,
    /// `hexe attach` (no args): list all sessions; Esc/q exits without creating a new session.
    attach_all,
    /// `hexe attach .`: list sessions rooted at cwd; Esc/q exits cleanly.
    attach_cwd,
    /// `hexe attach <prefix>` when ambiguous: pre-filtered picker; Esc/q exits cleanly.
    attach_filter,
};

/// A terminal tab view contains only terminal widgets for one projected tab.
pub const TabView = struct {
    layout: Layout,
    notifications: NotificationManager,
    popups: pop.PopupManager,

    pub fn init(allocator: std.mem.Allocator, width: u16, height: u16, notif_cfg: pop.NotificationStyle) TabView {
        return .{
            .layout = Layout.init(allocator, width, height),
            .notifications = NotificationManager.initWithConfig(allocator, notif_cfg),
            .popups = pop.PopupManager.init(allocator),
        };
    }

    pub fn deinit(self: *TabView) void {
        self.layout.deinit();
        self.notifications.deinit();
        self.popups.deinit();
    }
};

pub const TerminalViewState = struct {
    /// Visual tab widgets derived from the shared projection.
    tab_views: std.ArrayList(TabView),
    /// Visual float widgets derived from the shared projection.
    float_views: std.ArrayList(*Pane),

    pub fn init() TerminalViewState {
        return .{
            .tab_views = .empty,
            .float_views = .empty,
        };
    }

    pub fn deinit(self: *TerminalViewState, allocator: std.mem.Allocator) void {
        for (self.float_views.items) |pane| {
            pane.deinit();
            allocator.destroy(pane);
        }
        self.float_views.deinit(allocator);

        for (self.tab_views.items) |*tab| {
            tab.deinit();
        }
        self.tab_views.deinit(allocator);
    }
};

pub const PendingFloatRequest = struct {
    result_path: ?[]u8,
    cursor_snapshot: ?CursorSnapshot = null,
    /// The `float_request` control-header id SES is waiting on. Echoed back on
    /// `float_result` so SES can tell concurrent callers apart.
    ses_request_id: u32 = 0,
};

pub const PendingStartupCommand = struct {
    cmd: []u8,
    deadline_ms: i64,
};

pub const CursorSnapshot = struct {
    source_uuid: [32]u8,
    rel_x: u16,
    rel_y: u16,
    style: u8,
    visible: bool,
};

pub const FloatUiState = struct {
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
    pwd_dir: ?[]u8 = null,
    navigatable: bool = false,
    retained_after_exit: bool = false,
    capture_output: bool = false,
    exit_key: ?[]u8 = null,
    closed_by_exit_key: bool = false,
    float_style: ?*const core.FloatStyle = null,
    float_title: ?[]u8 = null,

    pub fn deinit(self: *FloatUiState, allocator: std.mem.Allocator) void {
        if (self.pwd_dir) |dir| {
            allocator.free(dir);
        }
        if (self.exit_key) |key| {
            allocator.free(key);
        }
        if (self.float_title) |title| {
            allocator.free(title);
        }
        self.* = .{};
    }
};
