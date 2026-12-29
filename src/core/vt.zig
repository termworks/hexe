const std = @import("std");
const build_options = @import("build_options");
const compat = @import("compat.zig");
const palette_mod = @import("palette.zig");
const blend_mod = @import("blend.zig");
const stretch_mod = @import("stretch.zig");
const sized_text_mod = @import("sized_text.zig");
const blocks_mod = @import("blocks.zig");
const display_map_mod = @import("display_map.zig");
const logging = @import("logging.zig");
const image_import = @import("image_import.zig");

// Re-export ghostty-vt - this IS our terminal emulation
pub const ghostty = @import("ghostty-vt");
pub const Terminal = ghostty.Terminal;

// Ghostty's `max_scrollback` is measured in BYTES (rounded up to its internal
// page size), not in lines.
//
// We set this to match the pod backlog size so the interactive in-mux
// scrollback feels consistent with detach/reattach behavior.
pub const DEFAULT_SCROLLBACK_MB: u16 = 8;
pub const DEFAULT_SCROLLBACK_BYTES: usize = @as(usize, DEFAULT_SCROLLBACK_MB) * 1024 * 1024;
var configured_scrollback_bytes: usize = DEFAULT_SCROLLBACK_BYTES;

pub fn setDefaultScrollbackMb(mb: u16) void {
    const clamped: usize = @max(@as(u16, 1), @min(mb, 512));
    configured_scrollback_bytes = clamped * 1024 * 1024;
}

pub fn defaultScrollbackBytes() usize {
    return configured_scrollback_bytes;
}

/// Kitty image storage per pane.
///
/// ghostty defaults this to 320MB PER SCREEN, which is a sane number for a
/// terminal that is one window. A mux is not: hexe never lowered it, so twenty
/// panes carried a 6.4GB ceiling for image data alone, and nothing but the
/// programs' own restraint kept it down. 64MB still admits a full 4K RGBA
/// image (33MB) — the largest thing `icat` will hand over without downscaling
/// — and evicts oldest-first past that. It is a ceiling, not an allocation.
const KITTY_IMAGE_LIMIT_BYTES: usize = 64 * 1024 * 1024;
pub const SNAPSHOT_MAX_CONTINUATION_BYTES: usize = 64 * 1024;

pub const VtEvent = union(enum) {
    bell,
    reset,
    prompt_start,
    input_start,
    output_start: struct {
        cmd_buf: [256]u8 = undefined,
        cmd_len: usize = 0,
        pub fn command(self: *const @This()) []const u8 {
            return self.cmd_buf[0..self.cmd_len];
        }
    },
    command_end: struct {
        exit_code: ?i32 = null,
    },
};

pub const InitOptions = struct {
    max_scrollback_bytes: usize = DEFAULT_SCROLLBACK_BYTES,
    kitty_image_storage_limit: usize = KITTY_IMAGE_LIMIT_BYTES,
    continuation_max_bytes: ?usize = null,
    enable_kitty_responses: bool = true,
};

const ReadonlyStream = @TypeOf((@as(*Terminal, undefined)).vtStream());

/// The host terminal's cell size in pixels.
///
/// A Kitty placement with no explicit `r=`/`c=` is sized by dividing the
/// image's pixels by the cell's, so a terminal reporting nothing leaves ghostty
/// dividing by zero: the placement collapses to zero cells and the image
/// transmits but is never drawn. Most ptys report nothing -- hexe's own set
/// `ws_xpixel = 0` until `setCellPixels` is called -- so this starts at a
/// typical 8x16 cell and the frontend replaces it as soon as the host reports
/// a real size. One terminal, one cell size, hence one global.
///
/// `known` separates a measurement from that fallback, and the distinction
/// matters as soon as the figure leaves hexe. Placement arithmetic needs some
/// non-zero cell size or every image collapses to zero cells, so the default
/// stands in for one. A pane's pty is different: a program there divides the
/// pixel fields by the cell counts and believes the answer, so reporting the
/// fallback would be telling it the cell is 8x16 when hexe has no idea. Zero
/// means "unknown" in that protocol, and unknown is the honest answer.
pub var cell_px: struct { w: u16 = 8, h: u16 = 16, known: bool = false } = .{};
pub var host_color_scheme: ?ghostty.device_status.ColorScheme = null;

var host_clipboard_buf: [64 * 1024]u8 = undefined;
var host_clipboard_len: usize = 0;

pub fn setHostClipboard(bytes: []const u8) void {
    const n = @min(bytes.len, host_clipboard_buf.len);
    if (n > 0) @memcpy(host_clipboard_buf[0..n], bytes[0..n]);
    host_clipboard_len = n;
}

pub fn getHostClipboard() []const u8 {
    return host_clipboard_buf[0..host_clipboard_len];
}

pub fn setHostColorScheme(scheme: ghostty.device_status.ColorScheme) bool {
    if (host_color_scheme == scheme) return false;
    host_color_scheme = scheme;
    return true;
}

/// Record the host's cell size. Zero in either axis means the terminal reported
/// none, which leaves the fallback standing rather than reintroducing the
/// divide by zero.
///
/// Returns whether the value actually changed. A font size change moves the
/// cell size without moving the rows and columns, and the panes have to be
/// told: their pty geometry is derived from this.
pub fn setCellPixels(w: u16, h: u16) bool {
    if (w == 0 or h == 0) return false;
    if (cell_px.known and cell_px.w == w and cell_px.h == h) return false;
    cell_px = .{ .w = w, .h = h, .known = true };
    return true;
}

/// Thin wrapper around ghostty Terminal
pub const VT = struct {
    const KittyImageCache = struct {
        host_id: u32,
        generation: u64,
    };

    allocator: std.mem.Allocator = undefined,
    terminal: Terminal = undefined,
    stream: ReadonlyStream = undefined,
    render_state: ghostty.RenderState = .empty,
    kitty_image_cache: std.AutoHashMap(u32, KittyImageCache) = undefined,
    width: u16 = 0,
    height: u16 = 0,
    // RenderState cache validity. Every terminal mutation must mark this:
    // feed() and resize() do it internally; viewport movement without new
    // output (scrollViewport) happens only via the Pane scroll methods, which
    // call invalidateRenderState(). Without complete invalidation coverage a
    // cached snapshot makes panes appear frozen — the historical bug here.
    render_state_dirty: bool = true,
    render_state_gen: u64 = 0,
    vblocks_cache: blocks_mod.ViewportBlocks = .{},
    vblocks_cache_gen: u64 = 0,
    vblocks_cache_rows: usize = 0,
    vblocks_cache_blocks_count: usize = 0,
    vblocks_cache_last_seq: u32 = 0,
    vblocks_cache_fold_gen: u64 = 0,
    vblocks_cache_alt: bool = false,
    vblocks_cache_running: bool = false,
    vblocks_cache_dur_bucket: i64 = -1,
    dview_cache: display_map_mod.DisplayView = .{},
    dview_cache_gen: u64 = 0,
    dview_cache_rows: usize = 0,
    dview_cache_blocks_count: usize = 0,
    dview_cache_last_seq: u32 = 0,
    dview_cache_fold_gen: u64 = 0,
    dview_cache_scroll: usize = 0,
    dview_cache_gap: u8 = 0,
    dview_cache_alt: bool = false,
    dview_cache_running: bool = false,
    dview_cache_dur_bucket: i64 = -1,
    visual_scroll_offset: usize = 0,

    /// Per-pane palette namespaces (PLAN.md M1). Slot 0 is the pane's ordinary
    /// palette and passes indices through untouched, so this is inert until a
    /// later milestone selects a namespace.
    ns_table: palette_mod.NamespaceTable = undefined,

    blend_state: blend_mod.State = .{},

    /// OSC 44102 fill patterns and the open stretch line, if any.
    stretch: stretch_mod.State = .{},
    /// OSC 66 Kitty text sizing spans interned into cell placeholders.
    sized_text: sized_text_mod.State = .{},

    /// Sixel images, which ghostty's VT does not speak. It holds partial
    /// sequences across feeds, so it is per-pane state and lives for as long as
    /// the VT.
    images: image_import.Importer = .{},

    /// Queued PTY replies written back by Ghostty's stream handler.
    image_responses: std.ArrayList(u8) = .empty,
    /// Queued OSC 52 clipboard payloads emitted from Ghostty's clipboard_write effect.
    clipboard_writes: std.ArrayList(u8) = .empty,
    /// When true, Ghostty's TerminalStream handles DECRQM/DSR/DECRQSS/XTGETTCAP/
    /// XTVERSION/XTWINOPS/mode-2048/mode-2026/clipboard effects natively.
    stream_effects_enabled: bool = false,
    /// Edge-triggered synchronized output hold (mode 2026).
    render_hold: bool = false,
    render_hold_since_ms: i64 = 0,
    /// Command lifecycle tracked via Ghostty's semantic_prompt effect (OSC 133).
    command_running: bool = false,
    last_exit_code: ?i32 = null,
    prompt_seq: u32 = 0,
    command_end_seq: u32 = 0,
    recent_exit_codes: [64]?i32 = @splat(null),
    recent_exit_count: usize = 0,
    blocks: blocks_mod.BlockTracker = .{},
    vt_events: [32]VtEvent = undefined,
    vt_event_len: u8 = 0,
    /// When true, unsolicited OSC 52/5522 clipboard reads are served from cache.
    /// Granted reads (mode 5522 paste events / remembered passwords) always work.
    allow_unsolicited_clipboard_read: bool = false,
    /// Kitty OSC 72 drag-and-drop registration and in-flight URI-list payload.
    dnd_accepting: bool = false,
    dnd_drop_payload: std.ArrayList(u8) = .empty,

    fn vtFromHandler(handler: *ReadonlyStream.Handler) *VT {
        const stream: *ReadonlyStream = @alignCast(@fieldParentPtr("handler", handler));
        return @alignCast(@fieldParentPtr("stream", stream));
    }

    fn onWritePty(handler: *ReadonlyStream.Handler, bytes: []const u8) void {
        const self = vtFromHandler(handler);
        if (!self.stream_effects_enabled and !std.mem.startsWith(u8, bytes, "\x1b_G")) return;
        self.image_responses.appendSlice(self.allocator, bytes) catch {};
    }

    fn onXtVersion(_: *ReadonlyStream.Handler) []const u8 {
        return "hexe(" ++ build_options.version ++ ")";
    }

    fn onColorScheme(_: *ReadonlyStream.Handler) ?ghostty.device_status.ColorScheme {
        return host_color_scheme;
    }

    fn onSize(handler: *ReadonlyStream.Handler) ?ghostty.size_report.Size {
        const self = vtFromHandler(handler);
        return .{
            .rows = self.height,
            .columns = self.width,
            .cell_width = cell_px.w,
            .cell_height = cell_px.h,
        };
    }

    fn onRenderHold(handler: *ReadonlyStream.Handler, held: bool) void {
        const self = vtFromHandler(handler);
        if (held) {
            self.render_state.update(self.allocator, &self.terminal) catch {};
            self.render_state_gen +%= 1;
            self.render_hold = true;
            self.render_hold_since_ms = compat.milliTimestamp();
            self.render_state_dirty = false;
        } else {
            self.render_hold = false;
            self.render_state_dirty = true;
        }
    }

    fn onClipboardWrite(handler: *ReadonlyStream.Handler, req: ghostty.clipboard.Write) void {
        const self = vtFromHandler(handler);
        const dest: u8 = switch (req.location) {
            .primary, .selection => 'p',
            else => 'c',
        };
        for (req.contents) |content| {
            if (!ghostty.clipboard.isTextMime(content.mime)) continue;
            setHostClipboard(content.data);
            const enc_len = std.base64.standard.Encoder.calcSize(content.data.len);
            const enc_buf = self.allocator.alloc(u8, enc_len) catch {
                req.reply(.io_error);
                return;
            };
            defer self.allocator.free(enc_buf);
            const b64 = std.base64.standard.Encoder.encode(enc_buf, content.data);
            self.clipboard_writes.appendSlice(self.allocator, "\x1b]52;") catch break;
            self.clipboard_writes.append(self.allocator, dest) catch break;
            self.clipboard_writes.append(self.allocator, ';') catch break;
            self.clipboard_writes.appendSlice(self.allocator, b64) catch break;
            self.clipboard_writes.appendSlice(self.allocator, "\x1b\\") catch break;
            req.reply(.{ .success = .{} });
            return;
        }
        req.reply(.unsupported);
    }

    fn onClipboardRead(handler: *ReadonlyStream.Handler, req: ghostty.clipboard.Read) void {
        const self = vtFromHandler(handler);
        const avail = [_][]const u8{"text/plain"};
        if (req.mimes.len == 0 and req.list) {
            req.reply(.{ .success = .{ .available = &avail } });
            return;
        }
        if (!req.granted and !self.allow_unsolicited_clipboard_read) {
            req.reply(.denied);
            return;
        }
        const data = getHostClipboard();
        for (req.mimes) |mime| {
            if (!ghostty.clipboard.isTextMime(mime)) continue;
            const items = [_]ghostty.clipboard.Content{.{ .mime = mime, .data = data }};
            req.reply(.{ .success = .{
                .contents = &items,
                .available = if (req.list) &avail else &.{},
            } });
            return;
        }
        req.reply(.{ .success = .{
            .contents = &.{},
            .available = if (req.list) &avail else &.{},
        } });
    }

    const DropEvent = @typeInfo(@typeInfo(@TypeOf(ghostty.kitty.dnd.dropEvent)).@"fn".return_type.?).optional.child;

    fn onDrop(handler: *ReadonlyStream.Handler, ev: DropEvent) void {
        const self = vtFromHandler(handler);
        switch (ev) {
            .registration => |reg| {
                self.dnd_accepting = reg.accepting;
                if (!reg.accepting) self.dnd_drop_payload.clearRetainingCapacity();
            },
            .acceptance => {},
            .data_request => |req| {
                const dnd_state = self.terminal.kitty_dnd orelse return;
                var out: std.Io.Writer.Allocating = .init(self.allocator);
                defer out.deinit();
                if (self.dnd_drop_payload.items.len > 0) {
                    _ = ghostty.kitty.dnd.dropInput(dnd_state, self.allocator, &out.writer, .{
                        .data = .{ .id = req.id, .bytes = self.dnd_drop_payload.items },
                    }) catch {};
                    _ = ghostty.kitty.dnd.dropInput(dnd_state, self.allocator, &out.writer, .{
                        .end = req.id,
                    }) catch {};
                } else {
                    _ = ghostty.kitty.dnd.dropInput(dnd_state, self.allocator, &out.writer, .{
                        .fail = .{ .id = req.id, .reason = .not_found },
                    }) catch {};
                }
                if (out.written().len > 0) {
                    self.image_responses.appendSlice(self.allocator, out.written()) catch {};
                }
            },
            .concluded => {
                self.dnd_drop_payload.clearRetainingCapacity();
            },
        }
    }

    /// Deliver pasted text via Ghostty's paste handler when Kitty mode 5522
    /// paste events are active. Returns true if handled via mode 5522.
    pub fn pasteViaMode5522(self: *VT, text: []const u8) bool {
        if (!self.stream_effects_enabled) return false;
        if (!self.terminal.modes.get(.kitty_paste_events)) return false;
        setHostClipboard(text);
        const contents = [_]ghostty.clipboard.Content{.{ .mime = "text/plain", .data = text }};
        return self.stream.handler.paste(.{
            .source = .{ .clipboard = .standard },
            .contents = .{ .memory = &contents },
            .allow_unsafe = true,
        }) catch false;
    }

    /// Deliver hover motion to an OSC 72 DnD-registered pane.
    pub fn hoverPaths(self: *VT, cell_x: u32, cell_y: u32) !bool {
        if (!self.dnd_accepting) return false;
        const dnd_state = self.terminal.kitty_dnd orelse return false;
        const mimes = [_][]const u8{"text/uri-list"};
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        defer out.deinit();
        _ = ghostty.kitty.dnd.dropInput(dnd_state, self.allocator, &out.writer, .{
            .move = .{
                .position = .{
                    .cell_x = cell_x,
                    .cell_y = cell_y,
                    .pixel_x = @as(i32, @intCast(cell_x)) * @as(i32, cell_px.w),
                    .pixel_y = @as(i32, @intCast(cell_y)) * @as(i32, cell_px.h),
                },
                .operations = .{ .copy = true },
                .mimes = &mimes,
            },
        }) catch return false;
        if (out.written().len > 0) {
            try self.image_responses.appendSlice(self.allocator, out.written());
        }
        return true;
    }

    /// Notify an OSC 72 DnD-registered pane that a hovered drag left its area.
    pub fn leaveDnd(self: *VT) !bool {
        if (!self.dnd_accepting) return false;
        const dnd_state = self.terminal.kitty_dnd orelse return false;
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        defer out.deinit();
        _ = ghostty.kitty.dnd.dropInput(dnd_state, self.allocator, &out.writer, .leave) catch return false;
        if (out.written().len > 0) {
            try self.image_responses.appendSlice(self.allocator, out.written());
        }
        return true;
    }

    /// Deliver file paths to an OSC 72 DnD-registered pane (`text/uri-list`).
    /// Returns false if the pane has not registered to accept drops.
    pub fn dropPaths(self: *VT, paths: []const []const u8, cell_x: u32, cell_y: u32) !bool {
        if (!self.dnd_accepting) return false;
        const dnd_state = self.terminal.kitty_dnd orelse return false;
        if (paths.len == 0) return false;

        self.dnd_drop_payload.clearRetainingCapacity();
        for (paths) |p| {
            if (p.len == 0) continue;
            const raw_p = if (std.mem.startsWith(u8, p, "file://")) p["file://".len..] else p;
            try self.dnd_drop_payload.appendSlice(self.allocator, "file://");
            for (raw_p) |c| {
                const safe = (c >= '0' and c <= '9') or (c >= 'A' and c <= 'Z') or
                    (c >= 'a' and c <= 'z') or c == '/' or c == '-' or c == '.' or c == '_' or c == '~';
                if (safe) {
                    try self.dnd_drop_payload.append(self.allocator, c);
                } else if (c >= 0x20 and c != 0x7f) {
                    const hex = "0123456789ABCDEF";
                    try self.dnd_drop_payload.appendSlice(self.allocator, &.{ '%', hex[(c >> 4) & 0x0f], hex[c & 0x0f] });
                }
            }
            try self.dnd_drop_payload.appendSlice(self.allocator, "\r\n");
        }
        if (self.dnd_drop_payload.items.len == 0) return false;

        const mimes = [_][]const u8{"text/uri-list"};
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        defer out.deinit();
        _ = ghostty.kitty.dnd.dropInput(dnd_state, self.allocator, &out.writer, .{
            .move = .{
                .position = .{
                    .cell_x = cell_x,
                    .cell_y = cell_y,
                    .pixel_x = @as(i32, @intCast(cell_x)) * @as(i32, cell_px.w),
                    .pixel_y = @as(i32, @intCast(cell_y)) * @as(i32, cell_px.h),
                },
                .operations = .{ .copy = true },
                .mimes = &mimes,
            },
        }) catch return false;
        _ = ghostty.kitty.dnd.dropInput(dnd_state, self.allocator, &out.writer, .{
            .drop = .{
                .position = .{
                    .cell_x = cell_x,
                    .cell_y = cell_y,
                    .pixel_x = @as(i32, @intCast(cell_x)) * @as(i32, cell_px.w),
                    .pixel_y = @as(i32, @intCast(cell_y)) * @as(i32, cell_px.h),
                },
                .operations = .{ .copy = true },
                .mimes = &mimes,
            },
        }) catch return false;
        if (out.written().len > 0) {
            try self.image_responses.appendSlice(self.allocator, out.written());
        }
        return true;
    }

    fn pushVtEvent(self: *VT, ev: VtEvent) void {
        if (self.vt_event_len < self.vt_events.len) {
            self.vt_events[self.vt_event_len] = ev;
            self.vt_event_len += 1;
        }
    }

    fn onBell(handler: *ReadonlyStream.Handler) void {
        const self = vtFromHandler(handler);
        self.pushVtEvent(.bell);
    }

    fn primaryScreen(self: *VT) ?*ghostty.Screen {
        return self.terminal.screens.get(.primary);
    }

    fn onReset(handler: *ReadonlyStream.Handler) void {
        const self = vtFromHandler(handler);
        self.command_running = false;
        self.dnd_accepting = false;
        self.dnd_drop_payload.clearRetainingCapacity();
        self.blend_state = .{};
        self.stretch = .{};
        self.sized_text = .{};
        self.visual_scroll_offset = 0;
        self.blocks.resetWithScreen(self.primaryScreen());
        self.pushVtEvent(.reset);
    }

    fn onSemanticPrompt(handler: *ReadonlyStream.Handler, sp: ghostty.SemanticPrompt) void {
        const self = vtFromHandler(handler);
        const on_primary = !self.inAltScreen();
        const pri = self.primaryScreen();
        switch (sp.kind) {
            .prompt_start => {
                self.command_running = false;
                self.prompt_seq +%= 1;
                if (on_primary) self.blocks.onPromptStart(self.prompt_seq, pri);
                self.pushVtEvent(.prompt_start);
            },
            .input_start => {
                self.pushVtEvent(.input_start);
            },
            .output_start => {
                self.command_running = true;
                var cmd_tmp: [blocks_mod.MAX_CMD_BYTES]u8 = undefined;
                const cmd_slice = if (sp.command.len > 0)
                    sp.command
                else if (on_primary)
                    blocks_mod.extractCommandFromScreen(self, &cmd_tmp)
                else
                    "";
                if (on_primary) self.blocks.onOutputStart(cmd_slice, compat.milliTimestamp(), pri);
                var ev: VtEvent = .{ .output_start = .{} };
                const n = @min(cmd_slice.len, ev.output_start.cmd_buf.len);
                if (n > 0) @memcpy(ev.output_start.cmd_buf[0..n], cmd_slice[0..n]);
                ev.output_start.cmd_len = n;
                self.pushVtEvent(ev);
            },
            .command_end => {
                self.command_running = false;
                self.command_end_seq +%= 1;
                if (sp.exit_code) |code| self.last_exit_code = code;
                self.recent_exit_codes[self.recent_exit_count % self.recent_exit_codes.len] = sp.exit_code;
                self.recent_exit_count += 1;
                if (on_primary) self.blocks.onCommandEnd(sp.exit_code, compat.milliTimestamp(), pri);
                self.pushVtEvent(.{ .command_end = .{ .exit_code = sp.exit_code } });
            },
            .invalid => {},
        }
    }

    pub fn recentExitCode(self: *const VT, idx_from_newest: usize) ?i32 {
        if (idx_from_newest >= self.recent_exit_count or idx_from_newest >= self.recent_exit_codes.len) return null;
        const pos = (self.recent_exit_count - 1 - idx_from_newest) % self.recent_exit_codes.len;
        return self.recent_exit_codes[pos];
    }

    /// Enable passive OSC 133 semantic-prompt and reset tracking without PTY replies.
    pub fn enableSemanticTracking(self: *VT) void {
        self.stream.handler.effects.reset = &onReset;
        self.stream.handler.effects.semantic_prompt = &onSemanticPrompt;
    }

    /// Drain queued semantic-prompt, bell, and reset events into `out`.
    pub fn takeVtEvents(self: *VT, out: []VtEvent) []VtEvent {
        const n = @min(@as(usize, self.vt_event_len), out.len);
        if (n > 0) @memcpy(out[0..n], self.vt_events[0..n]);
        self.vt_event_len = 0;
        return out[0..n];
    }

    /// Enable full Ghostty TerminalStream effects for live panes.
    /// Headless VTs (pod/tests) stay readonly unless this is called.
    pub fn enableStreamEffects(self: *VT) void {
        self.stream_effects_enabled = true;
        self.stream.handler.terminfo_name = "xterm-256color";
        self.stream.handler.effects.write_pty = &onWritePty;
        self.stream.handler.effects.xtversion = &onXtVersion;
        self.stream.handler.effects.color_scheme = &onColorScheme;
        self.stream.handler.effects.size = &onSize;
        self.stream.handler.effects.render_hold = &onRenderHold;
        self.stream.handler.effects.clipboard_write = &onClipboardWrite;
        self.stream.handler.effects.clipboard_read = &onClipboardRead;
        self.stream.handler.effects.drop = &onDrop;
        self.stream.handler.effects.bell = &onBell;
        self.stream.handler.effects.reset = &onReset;
        self.stream.handler.effects.semantic_prompt = &onSemanticPrompt;
    }

    /// Initialize the VT in-place with default interactive options.
    pub fn init(self: *VT, allocator: std.mem.Allocator, width: u16, height: u16) !void {
        try self.initWithOptions(allocator, width, height, .{
            .max_scrollback_bytes = defaultScrollbackBytes(),
        });
    }

    /// Initialize the VT in-place at its final stable address.
    pub fn initWithOptions(
        self: *VT,
        allocator: std.mem.Allocator,
        width: u16,
        height: u16,
        opts: InitOptions,
    ) !void {
        if (ghostty.sys.decode_png == null) {
            ghostty.sys.decode_png = &ghostty.sys.decodePngWuffs;
        }
        self.* = .{ .allocator = allocator, .width = width, .height = height };

        self.terminal = try Terminal.init(compat.io(), allocator, .{
            .cols = width,
            .rows = height,
            .max_scrollback_bytes = opts.max_scrollback_bytes,
            .kitty_image_storage_limit = opts.kitty_image_storage_limit,
        });
        errdefer self.terminal.deinit(allocator);
        self.terminal.modes.set(.cursor_blinking, true);

        self.stream = ReadonlyStream.init(.{
            .allocator = allocator,
            .handler = self.terminal.vtHandler(),
            .continuation_max_bytes = opts.continuation_max_bytes,
        });
        if (opts.enable_kitty_responses) {
            self.stream.handler.effects.write_pty = &onWritePty;
        }
        self.render_state = .empty;
        self.kitty_image_cache = std.AutoHashMap(u32, KittyImageCache).init(allocator);
        self.ns_table = palette_mod.NamespaceTable.init(allocator);
        self.applyCellPixels();
    }

    /// Reinitialize the VT in-place at its final stable address.
    /// Builds the new terminal first so failure leaves the existing VT intact.
    pub fn reinit(self: *VT, width: u16, height: u16) !void {
        const alloc = self.allocator;
        const cols = @max(@as(u16, 1), width);
        const rows = @max(@as(u16, 1), height);
        const was_effects = self.stream_effects_enabled;

        var new_terminal = try Terminal.init(compat.io(), alloc, .{
            .cols = cols,
            .rows = rows,
            .max_scrollback_bytes = defaultScrollbackBytes(),
            .kitty_image_storage_limit = KITTY_IMAGE_LIMIT_BYTES,
        });
        new_terminal.modes.set(.cursor_blinking, true);

        self.blocks.untrackAllPins(self.primaryScreen());
        self.dnd_drop_payload.deinit(alloc);
        self.clipboard_writes.deinit(alloc);
        self.image_responses.deinit(alloc);
        self.images.deinit(alloc);
        self.ns_table.deinit();
        self.render_state.deinit(alloc);
        self.kitty_image_cache.deinit();
        self.stream.deinit();
        self.terminal.deinit(alloc);

        self.* = .{ .allocator = alloc, .width = cols, .height = rows };
        self.terminal = new_terminal;
        self.stream = ReadonlyStream.init(.{
            .allocator = alloc,
            .handler = self.terminal.vtHandler(),
            .continuation_max_bytes = null,
        });
        self.stream.handler.effects.write_pty = &onWritePty;
        self.render_state = .empty;
        self.kitty_image_cache = std.AutoHashMap(u32, KittyImageCache).init(alloc);
        self.ns_table = palette_mod.NamespaceTable.init(alloc);
        self.applyCellPixels();
        if (was_effects) self.enableStreamEffects();
    }

    pub fn deinit(self: *VT) void {
        self.blocks.untrackAllPins(self.primaryScreen());
        self.dnd_drop_payload.deinit(self.allocator);
        self.clipboard_writes.deinit(self.allocator);
        self.image_responses.deinit(self.allocator);
        self.images.deinit(self.allocator);
        self.ns_table.deinit();
        self.render_state.deinit(self.allocator);
        self.kitty_image_cache.deinit();
        self.stream.deinit();
        self.terminal.deinit(self.allocator);
        self.* = undefined;
    }

    /// Process input data through the terminal emulator.
    ///
    /// We must reuse the same stream across calls so the parser can maintain
    /// state for sequences that arrive split across PTY reads.
    pub fn feed(self: *VT, data: []const u8) !void {
        self.render_state_dirty = true;
        const had_clear = std.mem.indexOf(u8, data, "\x1b[2J") != null or
            std.mem.indexOf(u8, data, "\x1b[3J") != null;
        if (self.blocks.osc_state == .ground and std.mem.indexOf(u8, data, "]133;") == null) {
            self.blocks.scanOsc133(data);
            try self.images.feed(self, data);
            if (had_clear and !self.inAltScreen() and self.blocks.count > 0) {
                self.visual_scroll_offset = 0;
                self.blocks.markClearFloor(self.primaryScreen());
            }
            return;
        }
        var pos: usize = 0;
        while (pos < data.len) {
            var search_from = pos;
            if (self.blocks.osc_state == .ground) {
                const hit = std.mem.indexOfPos(u8, data, pos, "]133;") orelse {
                    self.blocks.scanOsc133(data[pos..]);
                    try self.images.feed(self, data[pos..]);
                    break;
                };
                search_from = hit + 5;
            }
            var end: usize = data.len;
            var k: usize = search_from;
            while (k < data.len) : (k += 1) {
                if (data[k] == 0x07) {
                    end = k + 1;
                    break;
                }
                if (data[k] == 0x1b and k + 1 < data.len and data[k + 1] == '\\') {
                    end = k + 2;
                    break;
                }
            }
            const chunk = data[pos..end];
            const chunk_clear = had_clear and (std.mem.indexOf(u8, chunk, "\x1b[2J") != null or std.mem.indexOf(u8, chunk, "\x1b[3J") != null);
            self.blocks.scanOsc133(chunk);
            try self.images.feed(self, chunk);
            if (chunk_clear and !self.inAltScreen() and self.blocks.count > 0) {
                self.visual_scroll_offset = 0;
                self.blocks.markClearFloor(self.primaryScreen());
            }
            pos = end;
        }
    }

    /// Kitty graphics replies this pane owes its program, or an empty slice.
    ///
    /// The protocol has a response half -- a program asks `a=q` whether the
    /// terminal speaks it at all, and waits for the answer before drawing. The
    /// readonly stream cannot reply on its own (it has no pty), so it queues
    /// what it produced and the frontend posts it back. Without that drain a
    /// program that asks politely gets silence and falls back to half blocks,
    /// which is how `chafa` behaved in a pane while hexe was perfectly able to
    /// carry the image.
    ///
    /// Caller frees with the VT's allocator.
    pub fn takePtyResponses(self: *VT) []u8 {
        if (self.image_responses.items.len == 0) return &.{};
        return self.image_responses.toOwnedSlice(self.allocator) catch &.{};
    }

    pub fn takeImageResponses(self: *VT) []u8 {
        return self.takePtyResponses();
    }

    pub fn takeClipboardWrites(self: *VT) []u8 {
        if (self.clipboard_writes.items.len == 0) return &.{};
        return self.clipboard_writes.toOwnedSlice(self.allocator) catch &.{};
    }

    /// Return cached viewport command-block analysis for the current render state.
    pub fn getViewportBlocks(
        self: *VT,
        row_pins: []const ghostty.PageList.Pin,
        available_rows: usize,
        now_ms: i64,
    ) *const blocks_mod.ViewportBlocks {
        const alt = self.inAltScreen();
        const latest_seq: u32 = if (self.blocks.fromNewest(0)) |r| r.seq else 0;
        const dur_bucket: i64 = if (self.command_running) @divTrunc(now_ms, 100) else 0;
        if (self.vblocks_cache_gen != 0 and
            self.vblocks_cache_gen == self.render_state_gen and
            self.vblocks_cache_rows == available_rows and
            self.vblocks_cache_blocks_count == self.blocks.count and
            self.vblocks_cache_last_seq == latest_seq and
            self.vblocks_cache_fold_gen == self.blocks.fold_gen and
            self.vblocks_cache_alt == alt and
            self.vblocks_cache_running == self.command_running and
            self.vblocks_cache_dur_bucket == dur_bucket)
        {
            return &self.vblocks_cache;
        }
        self.vblocks_cache = blocks_mod.analyzeViewport(self, row_pins, available_rows, now_ms);
        self.vblocks_cache_gen = self.render_state_gen;
        self.vblocks_cache_rows = available_rows;
        self.vblocks_cache_blocks_count = self.blocks.count;
        self.vblocks_cache_last_seq = latest_seq;
        self.vblocks_cache_fold_gen = self.blocks.fold_gen;
        self.vblocks_cache_alt = alt;
        self.vblocks_cache_running = self.command_running;
        self.vblocks_cache_dur_bucket = dur_bucket;
        return &self.vblocks_cache;
    }

    /// Return cached DisplayView projecting Ghostty rows with folded blocks and visual scroll.
    pub fn getDisplayView(
        self: *VT,
        row_pins: []const ghostty.PageList.Pin,
        available_rows: usize,
        now_ms: i64,
        block_gap: u8,
    ) *const display_map_mod.DisplayView {
        const alt = self.inAltScreen();
        const latest_seq: u32 = if (self.blocks.fromNewest(0)) |r| r.seq else 0;
        const dur_bucket: i64 = if (self.command_running) @divTrunc(now_ms, 100) else 0;
        if (self.dview_cache_gen != 0 and
            self.dview_cache_gen == self.render_state_gen and
            self.dview_cache_rows == available_rows and
            self.dview_cache_blocks_count == self.blocks.count and
            self.dview_cache_last_seq == latest_seq and
            self.dview_cache_fold_gen == self.blocks.fold_gen and
            self.dview_cache_scroll == self.visual_scroll_offset and
            self.dview_cache_gap == block_gap and
            self.dview_cache_alt == alt and
            self.dview_cache_running == self.command_running and
            self.dview_cache_dur_bucket == dur_bucket)
        {
            return &self.dview_cache;
        }
        self.dview_cache = display_map_mod.buildDisplayView(self, row_pins, available_rows, now_ms, block_gap);
        self.dview_cache_gen = self.render_state_gen;
        self.dview_cache_rows = available_rows;
        self.dview_cache_blocks_count = self.blocks.count;
        self.dview_cache_last_seq = latest_seq;
        self.dview_cache_fold_gen = self.blocks.fold_gen;
        self.dview_cache_scroll = self.visual_scroll_offset;
        self.dview_cache_gap = block_gap;
        self.dview_cache_alt = alt;
        self.dview_cache_running = self.command_running;
        self.dview_cache_dur_bucket = dur_bucket;
        return &self.dview_cache;
    }

    pub fn invalidateDisplayView(self: *VT) void {
        self.dview_cache_gen = 0;
        self.vblocks_cache_gen = 0;
    }

    /// Mark the VT as needing a fresh render snapshot.
    pub fn invalidateRenderState(self: *VT) void {
        self.render_state_dirty = true;
    }

    /// Restate the pane's size in pixels, which is what Kitty placements are
    /// measured against. Cheap enough to call every frame, which is what the
    /// renderer does -- the host's cell size can change under us (a font size
    /// change) without the pane's cell dimensions moving at all.
    pub fn applyCellPixels(self: *VT) void {
        self.terminal.width_px = @as(u32, cell_px.w) * self.width;
        self.terminal.height_px = @as(u32, cell_px.h) * self.height;
    }

    /// Resize the virtual terminal
    pub fn resize(self: *VT, width: u16, height: u16) !void {
        if (width == self.width and height == self.height) return;
        self.render_state_dirty = true;
        self.render_hold = false;
        const resize_val: Terminal.Resize = .{
            .cols = width,
            .rows = height,
            .cell_size_px = if (cell_px.known) .{ .width = cell_px.w, .height = cell_px.h } else null,
        };
        if (self.stream_effects_enabled) {
            try self.stream.handler.resize(resize_val);
        } else {
            try self.terminal.resize(self.allocator, resize_val);
        }
        self.width = width;
        self.height = height;
        if (self.blocks.count > 0) {
            if (self.primaryScreen()) |pri| {
                self.blocks.recomputeOutputLines(pri);
            }
        }
    }

    /// Get cursor position
    pub fn getCursor(self: *VT) struct { x: u16, y: u16 } {
        const cursor = self.terminal.screens.active.cursor;
        return .{ .x = cursor.x, .y = cursor.y };
    }

    /// Get cursor style (returns DECSCUSR value: 0=default, 1=block blink, 2=block, 3=underline blink, 4=underline, 5=bar blink, 6=bar)
    pub fn getCursorStyle(self: *VT) u8 {
        const screen = self.terminal.screens.active;
        const cursor_style = screen.cursor.cursor_style;
        const blink = self.terminal.modes.get(.cursor_blinking);
        // Map ghostty cursor style to DECSCUSR values
        return switch (cursor_style) {
            .block, .block_hollow => if (blink) 1 else 2,
            .underline => if (blink) 3 else 4,
            .bar => if (blink) 5 else 6,
        };
    }

    /// Check if cursor is visible
    pub fn isCursorVisible(self: *VT) bool {
        return self.terminal.modes.get(.cursor_visible);
    }

    /// Whether this pane has asked for its updates to be presented all at once.
    ///
    /// DEC private mode 2026, "synchronized output": a program brackets a whole frame with
    /// `CSI ? 2026 h` … `CSI ? 2026 l` and the terminal presents nothing in between. Without it a
    /// full-screen repaint can reach the screen half-finished — the top of the new frame above the
    /// bottom of the old — which is what tearing is, and on a list of rows it reads as lines
    /// flickering in and out.
    ///
    /// ghostty's parser has always tracked this mode; nothing here ever asked it. See
    /// `renderIfDue`, which is where the answer is used.
    pub fn outputSynchronized(self: *VT) bool {
        return self.terminal.modes.get(.synchronized_output);
    }

    pub fn hasActiveRenderHold(self: *const VT) bool {
        return self.render_hold;
    }

    /// Check if in alternate screen mode
    pub fn inAltScreen(self: *VT) bool {
        return self.terminal.screens.active_key == .alternate;
    }

    /// Stamp the pane's current namespace onto the cursor's style.
    ///
    /// From here on every cell the program writes records which namespace was
    /// selected when it was written, so recolouring one namespace repaints
    /// exactly its own cells and leaves the rest of the screen alone. The tag
    /// is opaque to the terminal engine (patches/ghostty-vt-ns.patch); it only
    /// keeps styles distinct.
    pub fn syncNamespaceStyle(self: *VT) void {
        const ns = self.ns_table.currentSlot();
        // Both screens, not just the active one. The selection is a property of
        // the pane; each screen keeps its own cursor, and entering or leaving
        // the alternate screen swaps which one is writing. Stamping only the
        // active one let a program select on the primary, switch, release, and
        // switch back to a cursor still carrying the released namespace.
        var it = self.terminal.screens.all.iterator();
        while (it.next()) |entry| {
            const screen = entry.value.*;
            if (screen.cursor.style.flags.ns == ns) continue;
            screen.cursor.style.flags.ns = @truncate(ns);
            screen.manualStyleUpdate() catch |err| {
                logging.logError("vt", "failed to apply palette namespace to cursor style", err);
            };
        }
    }

    /// OSC 44102 `begin`: the cursor row is a stretch line. Autowrap stays off
    /// until `end`, so a long line cannot spill onto the next row.
    pub fn stretchBegin(self: *VT) void {
        if (!self.stretch.in_line) self.stretch.saved_wrap = self.terminal.modes.get(.wraparound);
        self.stretch.in_line = true;
        self.terminal.modes.set(.wraparound, false);
    }

    pub fn stretchEnd(self: *VT) void {
        if (!self.stretch.in_line) return;
        self.stretch.in_line = false;
        self.terminal.modes.set(.wraparound, self.stretch.saved_wrap);
    }

    /// Print the placeholder cell for fill pattern `id` at the cursor, in the
    /// current style.
    pub fn printStretchFill(self: *VT, id: u8) void {
        self.terminal.print(stretch_mod.placeholder(id)) catch |err| {
            logging.logError("vt", "failed to print stretch fill", err);
        };
        self.render_state_dirty = true;
    }

    /// Place an OSC 66 sized text span at the current cursor using SPUA-B
    /// anchor and continuation placeholders in the active cell grid.
    pub fn printSizedText(self: *VT, entry: sized_text_mod.Entry) void {
        const screen = self.terminal.screens.active;
        const cols: u16 = screen.pages.cols;
        const rows: u16 = screen.pages.rows;
        if (cols == 0 or rows == 0) return;
        const cur = self.getCursor();
        const start_x = cur.x;
        const start_y = cur.y;
        if (start_x >= cols or start_y >= rows) return;

        const span_cols: u16 = @min(@as(u16, entry.span_cols), cols - start_x);
        const span_rows: u16 = @min(@as(u16, entry.span_rows), rows - start_y);
        if (span_cols == 0 or span_rows == 0) return;

        const id = self.sized_text.intern(entry);
        const saved_wrap = self.terminal.modes.get(.wraparound);
        const saved_insert = self.terminal.modes.get(.insert);
        self.terminal.modes.set(.wraparound, false);
        self.terminal.modes.set(.insert, false);
        defer {
            self.terminal.modes.set(.wraparound, saved_wrap);
            self.terminal.modes.set(.insert, saved_insert);
        }

        for (0..span_rows) |dy| {
            const target_y: u16 = start_y + @as(u16, @intCast(dy));
            if (start_x >= screen.pages.cols or target_y >= screen.pages.rows) break;
            screen.cursor.pending_wrap = false;
            screen.cursorAbsolute(@intCast(start_x), @intCast(target_y));
            for (0..span_cols) |dx| {
                const cp = if (dy == 0 and dx == 0) sized_text_mod.anchorCp(id) else sized_text_mod.CONT_CP;
                self.terminal.print(cp) catch break;
            }
        }
        if (screen.pages.cols > 0 and start_y < screen.pages.rows) {
            const next_x: u16 = @min(start_x +| span_cols, screen.pages.cols - 1);
            screen.cursor.pending_wrap = false;
            screen.cursorAbsolute(@intCast(next_x), @intCast(start_y));
        }
        self.render_state_dirty = true;
    }

    pub fn syncBlendStyle(self: *VT) void {
        const percent = self.blend_state.currentFgPercent();
        var it = self.terminal.screens.all.iterator();
        while (it.next()) |entry| {
            const screen = entry.value.*;
            if (screen.cursor.style.fgMixPercent() == percent) continue;
            screen.cursor.style.setFgMixPercent(percent);
            screen.manualStyleUpdate() catch |err| {
                logging.logError("vt", "failed to apply foreground mix to cursor style", err);
            };
        }
    }

    pub fn cursorBlendPercent(self: *const VT) u8 {
        return self.blend_state.currentFgPercent();
    }

    /// The palette namespace the cursor sits in.
    ///
    /// The pane's current selection: hexe does not decide where a namespace
    /// applies, the program does, by selecting one and releasing it.
    pub fn cursorNamespace(self: *VT) u8 {
        return self.ns_table.currentSlot();
    }

    /// Return the current Kitty graphics storage generation on the active screen.
    pub fn kittyStorageGen(self: *const VT) u64 {
        const Storage = @TypeOf(self.terminal.screens.active.kitty_images);
        if (comptime !@hasField(Storage, "generation")) return 0;
        return self.terminal.screens.active.kitty_images.generation;
    }

    /// Advance any active Kitty image animations on the active screen.
    /// Returns true if an image frame changed and the viewport needs redraw.
    pub fn tickAnimations(self: *VT, now_ms: u64) bool {
        const Storage = @TypeOf(self.terminal.screens.active.kitty_images);
        if (comptime !@hasDecl(Storage, "animationTick")) return false;
        const storage = &self.terminal.screens.active.kitty_images;
        const before = storage.generation;
        _ = storage.animationTick(compat.io(), now_ms);
        if (storage.generation != before) {
            self.render_state_dirty = true;
            return true;
        }
        return false;
    }

    /// Run one incremental LZ4 compression step on cold scrollback pages.
    /// Returns true while more pages remain eligible for compression.
    pub fn compressIncremental(self: *VT) bool {
        return self.terminal.compress(.incremental) == .pending;
    }

    /// Return the current working directory from OSC 7 without NUL sentinel or `file://host` prefix.
    pub fn getPwd(self: *VT) ?[]const u8 {
        const raw = self.terminal.getPwd() orelse return null;
        const clean = std.mem.trimEnd(u8, raw, "\x00");
        if (clean.len == 0) return null;
        if (std.mem.startsWith(u8, clean, "file://")) {
            const after = clean["file://".len..];
            const slash = std.mem.indexOfScalar(u8, after, '/') orelse return null;
            return after[slash..];
        }
        return clean;
    }

    /// Update and return a stable snapshot of the currently visible viewport.
    ///
    /// This uses ghostty's `RenderState` which duplicates any managed cell data
    /// required for rendering. Reading cells via `PageList` directly can be
    /// fragile when pins/pages are shifting due to scrollback or resize.
    ///
    /// SAFETY: When scrollback is very large, this can fail or return invalid data.
    /// Callers should check the returned RenderState's rows/cols are reasonable.
    pub fn getRenderState(self: *VT) !*const ghostty.RenderState {
        if (self.render_hold and self.render_state.rows > 0) {
            if (compat.milliTimestamp() - self.render_hold_since_ms < 150) {
                return &self.render_state;
            }
            self.render_hold = false;
            self.render_state_dirty = true;
        }
        // Reuse the previous snapshot while the terminal is unchanged; the
        // idle render loop redraws every pane at a fixed cadence and the
        // snapshot rebuild (full viewport duplication) dominates that cost.
        if (!self.render_state_dirty) return &self.render_state;

        // Incremental: ghostty rewrites only dirty rows, or everything on a
        // resize, screen switch or viewport move.
        self.render_state.update(self.allocator, &self.terminal) catch |err| {
            self.render_state.deinit(self.allocator);
            self.render_state = .empty;
            return err;
        };
        self.render_state_gen +%= 1;

        // Validate the RenderState dimensions are reasonable
        // Large scrollback can cause rows to become extremely large
        const MAX_REASONABLE_ROWS: usize = 10000;
        const MAX_REASONABLE_COLS: usize = 1000;

        if (self.render_state.rows > MAX_REASONABLE_ROWS or
            self.render_state.cols > MAX_REASONABLE_COLS)
        {
            // RenderState has invalid dimensions - likely due to corrupted scrollback
            // Return empty state to prevent rendering corruption.
            // Stay dirty so the next frame retries instead of caching the
            // empty fallback.
            self.render_state.deinit(self.allocator);
            self.render_state = .empty;
            return &self.render_state;
        }

        self.render_state_dirty = false;
        return &self.render_state;
    }

    /// Encode complete terminal state (screens, scrollback, modes, palette,
    /// Kitty images, and unfinished stream continuation) into a CRC32C binary
    /// snapshot. Caller owns the returned slice.
    pub fn encodeSnapshot(self: *const VT, allocator: std.mem.Allocator) ![]u8 {
        var cont_writer: std.Io.Writer.Allocating = .init(allocator);
        defer cont_writer.deinit();

        const cont: ghostty.snapshot.Continuation = blk: {
            if (self.stream.continuation == null or self.stream.ground()) break :blk .ground;
            self.stream.writeContinuation(&cont_writer.writer) catch break :blk .ground;
            const bytes = cont_writer.written();
            if (bytes.len == 0) break :blk .ground;
            break :blk .{ .bytes = bytes };
        };

        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        try ghostty.snapshot.encode(allocator, &out.writer, &self.terminal, .{
            .continuation = cont,
        });
        return out.toOwnedSlice();
    }

    /// Restore terminal state transactionally from a `ghostty.snapshot` payload.
    /// Existing state is untouched if decoding fails.
    pub fn restoreSnapshot(self: *VT, data: []const u8) !void {
        var reader = std.Io.Reader.fixed(data);
        var decoded = try ghostty.snapshot.decode(self.allocator, compat.io(), &reader, .{
            .max_continuation_bytes = SNAPSHOT_MAX_CONTINUATION_BYTES,
            .compress_history = true,
            .kitty_image_storage_limit = KITTY_IMAGE_LIMIT_BYTES,
        });
        defer decoded.deinit(self.allocator);

        const was_effects = self.stream_effects_enabled;
        const had_write_pty = self.stream.handler.effects.write_pty != null;

        self.blocks.resetWithScreen(self.primaryScreen());
        self.visual_scroll_offset = 0;
        self.stream.deinit();
        self.terminal.deinit(self.allocator);
        self.terminal = decoded.toOwned();
        if (self.terminal.screens.get(.primary)) |ps| {
            ps.pages.setMaxBytes(defaultScrollbackBytes());
        }
        self.width = self.terminal.cols;
        self.height = self.terminal.rows;

        self.stream = self.terminal.vtStream();
        if (had_write_pty) {
            self.stream.handler.effects.write_pty = &onWritePty;
        }
        if (was_effects) {
            self.enableStreamEffects();
        }

        switch (decoded.continuation) {
            .ground => {},
            .bytes => |cont_bytes| {
                self.stream.nextSlice(cont_bytes);
                const dropped = self.takePtyResponses();
                if (dropped.len > 0) self.allocator.free(dropped);
            },
        }

        self.images.reset();
        self.kitty_image_cache.clearRetainingCapacity();
        self.render_hold = false;
        self.render_state_dirty = true;
    }

    /// Format the active screen (scrollback + modes + cursor + styles) as VT
    /// escape sequences for raw-byte observers (`hexe pod attach`, `pod record`).
    pub fn formatVtReplay(self: *const VT, allocator: std.mem.Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();

        var fmt: ghostty.formatter.TerminalFormatter = .init(&self.terminal, .{
            .emit = .vt,
            .trim = true,
        });
        fmt.extra = .{
            .palette = false,
            .modes = true,
            .scrolling_region = true,
            .tabstops = false,
            .pwd = true,
            .keyboard = true,
            .screen = .all,
        };
        try fmt.format(&out.writer);
        return out.toOwnedSlice();
    }

    /// Format an optional selection on the active screen in `.plain`, `.vt`,
    /// or `.html`. Caller owns the returned slice.
    pub fn formatSelection(
        self: *const VT,
        allocator: std.mem.Allocator,
        sel: ?ghostty.Selection,
        emit: ghostty.formatter.Format,
        trim: bool,
    ) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();

        var fmt: ghostty.formatter.ScreenFormatter = .init(self.terminal.screens.active, .{
            .emit = emit,
            .trim = trim,
        });
        fmt.content = .{ .selection = sel };
        try fmt.format(&out.writer);
        return out.toOwnedSlice();
    }
};

test "VT snapshot round-trip preserves primary, alt, modes, Kitty PNG, and continuation" {
    const testing = std.testing;
    var src: VT = undefined;
    try src.initWithOptions(testing.allocator, 40, 8, .{
        .continuation_max_bytes = SNAPSHOT_MAX_CONTINUATION_BYTES,
        .enable_kitty_responses = false,
    });
    defer src.deinit();

    // Primary screen text, Kitty PNG, modes, alt screen, and an unfinished CSI SGR.
    try src.feed("primary-line-1\r\nprimary-line-2\r\n");
    try src.feed("\x1b_Ga=T,f=100,i=7;iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFBQIAX8jx0gAAAABJRU5ErkJggg==\x1b\\");
    try src.feed("\x1b[?2004h\x1b[?1004h\x1b[?1049hALT_CONTENT\x1b[3");

    const snap = try src.encodeSnapshot(testing.allocator);
    defer testing.allocator.free(snap);

    var dst: VT = undefined;
    try dst.init(testing.allocator, 80, 24);
    defer dst.deinit();
    dst.enableStreamEffects();

    try dst.restoreSnapshot(snap);
    try testing.expectEqual(@as(u16, 40), dst.width);
    try testing.expectEqual(@as(u16, 8), dst.height);
    try testing.expect(dst.inAltScreen());
    try testing.expect(dst.terminal.modes.get(.bracketed_paste));
    try testing.expect(dst.terminal.modes.get(.focus_event));

    // Finish the split CSI sequence ("\x1b[3" + "1mRED") after restore.
    try dst.feed("1mRED");
    const alt_text = try dst.formatSelection(testing.allocator, null, .plain, true);
    defer testing.allocator.free(alt_text);
    try testing.expect(std.mem.indexOf(u8, alt_text, "ALT_CONTENTRED") != null);

    // Leave alt screen and verify primary screen + Kitty PNG survived intact.
    try dst.feed("\x1b[?1049l");
    try testing.expect(!dst.inAltScreen());
    const pri_text = try dst.formatSelection(testing.allocator, null, .plain, true);
    defer testing.allocator.free(pri_text);
    try testing.expect(std.mem.indexOf(u8, pri_text, "primary-line-1") != null);
    const img = dst.terminal.screens.active.kitty_images.imageById(7) orelse
        return error.TestExpectedEqual;
    try testing.expectEqual(@as(u32, 1), img.width);
}

test "VT decodes f=100 PNG Kitty graphics via wuffs" {
    const testing = std.testing;
    var vt: VT = undefined;
    try vt.init(testing.allocator, 20, 6);
    defer vt.deinit();

    // 1x1 red RGBA PNG
    const seq = "\x1b_Ga=T,f=100,i=42;iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFBQIAX8jx0gAAAABJRU5ErkJggg==\x1b\\";
    try vt.feed(seq);

    const img = vt.terminal.screens.active.kitty_images.imageById(42) orelse
        return error.TestExpectedEqual;
    try testing.expectEqual(@as(u32, 1), img.width);
    try testing.expectEqual(@as(u32, 1), img.height);
    const pixels = img.renderData().bytes() orelse return error.TestExpectedEqual;
    try testing.expectEqual(@as(usize, 4), pixels.len);
    try testing.expectEqual(@as(u8, 255), pixels[0]);
    try testing.expectEqual(@as(u8, 0), pixels[1]);
    try testing.expectEqual(@as(u8, 0), pixels[2]);
    try testing.expectEqual(@as(u8, 255), pixels[3]);
}

test "VT effects: color scheme ?996n, semantic_prompt, bell, reset, mode 5522, and OSC 72 DnD" {
    const testing = std.testing;
    var vt: VT = undefined;
    try vt.init(testing.allocator, 40, 8);
    defer vt.deinit();
    vt.enableStreamEffects();

    // 1. Color scheme query CSI ? 996 n
    const prev_scheme = host_color_scheme;
    defer host_color_scheme = prev_scheme;
    _ = setHostColorScheme(.dark);
    try vt.feed("\x1b[?996n");
    const dark_reply = vt.takePtyResponses();
    defer testing.allocator.free(dark_reply);
    try testing.expectEqualStrings("\x1b[?997;1n", dark_reply);

    _ = setHostColorScheme(.light);
    try vt.feed("\x1b[?996n");
    const light_reply = vt.takePtyResponses();
    defer testing.allocator.free(light_reply);
    try testing.expectEqualStrings("\x1b[?997;2n", light_reply);

    // 2. Semantic prompt lifecycle + bell + reset
    try vt.feed("\x1b]133;A\x07$ \x1b]133;B\x07ls\r\n\x1b]133;C\x07out\x07\x1b]133;D;42\x07");
    try testing.expect(!vt.command_running);
    try testing.expectEqual(@as(?i32, 42), vt.last_exit_code);
    var ev_buf: [16]VtEvent = undefined;
    const evs = vt.takeVtEvents(&ev_buf);
    try testing.expect(evs.len >= 4);

    try vt.feed("\x1bc");
    const reset_evs = vt.takeVtEvents(&ev_buf);
    var saw_reset = false;
    for (reset_evs) |ev| {
        if (ev == .reset) saw_reset = true;
    }
    try testing.expect(saw_reset);

    // 3. Kitty mode 5522 paste event grant
    try vt.feed("\x1b[?5522h");
    try testing.expect(vt.pasteViaMode5522("hello-5522"));
    const paste_evt = vt.takePtyResponses();
    defer testing.allocator.free(paste_evt);
    try testing.expect(std.mem.indexOf(u8, paste_evt, "\x1b]5522;") != null);

    // 4. Kitty OSC 72 DnD registration, dropPaths, and data request round-trip
    try vt.feed("\x1b]72;t=a;text/uri-list\x1b\\");
    try testing.expect(vt.dnd_accepting);
    const drop_paths = [_][]const u8{"/tmp/demo.txt"};
    try testing.expect(try vt.dropPaths(&drop_paths, 2, 1));
    const dnd_out = vt.takePtyResponses();
    defer testing.allocator.free(dnd_out);
    try testing.expect(std.mem.indexOf(u8, dnd_out, "\x1b]72;t=M:") != null);

    // Client requests MIME index 1 (text/uri-list) and receives our URI payload.
    try vt.feed("\x1b]72;t=r:x=1\x1b\\");
    const dnd_data = vt.takePtyResponses();
    defer testing.allocator.free(dnd_data);
    try testing.expect(std.mem.indexOf(u8, dnd_data, "\x1b]72;t=r:x=1") != null);

    // 5. trek-style OSC 72 registration (t=a:o=3), live hoverPaths, leaveDnd, and t=A unregister
    try vt.feed("\x1b]72;t=A\x1b\\");
    try testing.expect(!vt.dnd_accepting);
    try vt.feed("\x1b]72;t=a:o=3;text/uri-list\x1b\\");
    try testing.expect(vt.dnd_accepting);
    try testing.expect(try vt.hoverPaths(3, 5));
    const hov_out = vt.takePtyResponses();
    defer testing.allocator.free(hov_out);
    try testing.expect(std.mem.indexOf(u8, hov_out, "\x1b]72;t=m:x=3:y=5:") != null);
    try testing.expect(try vt.leaveDnd());
    const leave_out = vt.takePtyResponses();
    defer testing.allocator.free(leave_out);
    try testing.expect(std.mem.indexOf(u8, leave_out, "\x1b]72;t=m:x=-1:y=-1") != null);
}

test "VT sixel importer aborts unterminated capture on CAN and resumes output" {
    const testing = std.testing;
    var vt: VT = undefined;
    try vt.init(testing.allocator, 40, 8);
    defer vt.deinit();

    try vt.feed("before ");
    try vt.feed("\x1bPq#0;2;100;0;0~");
    try vt.feed("\x18after");

    const text = try vt.formatSelection(testing.allocator, null, .plain, true);
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "before after") != null);
}

test "VT reinit clamps zero dimensions and keeps VT valid" {
    const testing = std.testing;
    var vt: VT = undefined;
    try vt.init(testing.allocator, 20, 6);
    defer vt.deinit();
    vt.enableStreamEffects();
    try vt.feed("hello");

    try vt.reinit(0, 0);
    try testing.expectEqual(@as(u16, 1), vt.width);
    try testing.expectEqual(@as(u16, 1), vt.height);
    _ = vt.tickAnimations(0);
    try vt.feed("x");
}

test "VT printSizedText handles right-margin pending_wrap, 1x1, insert mode, and grapheme mode" {
    const testing = std.testing;
    var vt: VT = undefined;
    try vt.init(testing.allocator, 4, 2);
    defer vt.deinit();
    try vt.feed("\x1b[?2027h\x1b[4hABCD");
    const entry = sized_text_mod.parse("s=2;Hi").?;
    vt.printSizedText(entry);

    var tiny: VT = undefined;
    try tiny.init(testing.allocator, 1, 1);
    defer tiny.deinit();
    try tiny.feed("A");
    tiny.printSizedText(entry);
}
