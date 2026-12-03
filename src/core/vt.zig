const std = @import("std");
const build_options = @import("build_options");
const vaxis = @import("vaxis");
const compat = @import("compat.zig");
const palette_mod = @import("palette.zig");
const blend_mod = @import("blend.zig");
const stretch_mod = @import("stretch.zig");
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
const DEFAULT_SCROLLBACK_BYTES: usize = 16 * 1024 * 1024;

/// Kitty image storage per pane.
///
/// ghostty defaults this to 320MB PER SCREEN, which is a sane number for a
/// terminal that is one window. A mux is not: hexe never lowered it, so twenty
/// panes carried a 6.4GB ceiling for image data alone, and nothing but the
/// programs' own restraint kept it down. 64MB still admits a full 4K RGBA
/// image (33MB) — the largest thing `icat` will hand over without downscaling
/// — and evicts oldest-first past that. It is a ceiling, not an allocation.
const KITTY_IMAGE_LIMIT_BYTES: usize = 64 * 1024 * 1024;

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
        vaxis_id: u32,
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

    /// Per-pane palette namespaces (PLAN.md M1). Slot 0 is the pane's ordinary
    /// palette and passes indices through untouched, so this is inert until a
    /// later milestone selects a namespace.
    ns_table: palette_mod.NamespaceTable = undefined,

    blend_state: blend_mod.State = .{},

    /// OSC 1332 fill patterns and the open stretch line, if any.
    stretch: stretch_mod.State = .{},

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

    /// Enable full Ghostty TerminalStream effects for live panes.
    /// Headless VTs (pod/tests) stay readonly unless this is called.
    pub fn enableStreamEffects(self: *VT) void {
        self.stream_effects_enabled = true;
        self.stream.handler.terminfo_name = "xterm-256color";
        self.stream.handler.effects.write_pty = &onWritePty;
        self.stream.handler.effects.xtversion = &onXtVersion;
        self.stream.handler.effects.size = &onSize;
        self.stream.handler.effects.render_hold = &onRenderHold;
        self.stream.handler.effects.clipboard_write = &onClipboardWrite;
    }

    /// Initialize the VT in-place.
    ///
    /// IMPORTANT: Ghostty terminal state must not be moved after initialization.
    /// This function initializes fields directly on `self` so the terminal lives
    /// at its final stable address.
    pub fn init(self: *VT, allocator: std.mem.Allocator, width: u16, height: u16) !void {
        if (ghostty.sys.decode_png == null) {
            ghostty.sys.decode_png = &ghostty.sys.decodePngWuffs;
        }
        self.* = .{ .allocator = allocator, .width = width, .height = height };

        self.terminal = try Terminal.init(compat.io(), allocator, .{
            .cols = width,
            .rows = height,
            .max_scrollback_bytes = DEFAULT_SCROLLBACK_BYTES,
            .kitty_image_storage_limit = KITTY_IMAGE_LIMIT_BYTES,
        });
        errdefer self.terminal.deinit(allocator);
        // Ghostty's full Termio path defaults cursor blinking on from config.
        // Hexe uses the raw Terminal, so apply the same default here while
        // still allowing DECSCUSR steady-cursor sequences to disable it.
        self.terminal.modes.set(.cursor_blinking, true);

        self.stream = self.terminal.vtStream();
        self.stream.handler.effects.write_pty = &onWritePty;
        self.render_state = .empty;
        self.kitty_image_cache = std.AutoHashMap(u32, KittyImageCache).init(allocator);
        self.ns_table = palette_mod.NamespaceTable.init(allocator);
    }

    pub fn deinit(self: *VT) void {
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

    pub fn freeCachedKittyImages(self: *VT, vx: *vaxis.Vaxis, tty: anytype) void {
        var it = self.kitty_image_cache.iterator();
        while (it.next()) |entry| {
            vx.freeImage(tty, entry.value_ptr.vaxis_id);
        }
        self.kitty_image_cache.clearRetainingCapacity();
    }

    /// Process input data through the terminal emulator.
    ///
    /// We must reuse the same stream across calls so the parser can maintain
    /// state for sequences that arrive split across PTY reads.
    pub fn feed(self: *VT, data: []const u8) !void {
        self.render_state_dirty = true;
        // Not straight to the stream: sixel has to be lifted out and decoded
        // here, because ghostty's VT drops DCS. Output carrying none reaches
        // the stream as the same slices it arrived in.
        try self.images.feed(self, data);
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

    /// OSC 1332 `begin`: the cursor row is a stretch line. Autowrap stays off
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

    /// Get current working directory (from OSC 7)
    pub fn getPwd(self: *VT) ?[]const u8 {
        if (self.terminal.pwd.items.len == 0) return null;
        return self.terminal.pwd.items;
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
};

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
