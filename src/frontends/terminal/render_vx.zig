const std = @import("std");
const vaxis = @import("vaxis");
const core = @import("core");
const CursorInfo = @import("render_core.zig").CursorInfo;
const vt_bridge = @import("vt_bridge.zig");
const status_layers_mod = @import("status_layers.zig");

fn mapCursorShape(style: u8) vaxis.Cell.CursorShape {
    return switch (style) {
        1 => .block_blink,
        2 => .block,
        3 => .underline_blink,
        4 => .underline,
        5 => .beam_blink,
        6 => .beam,
        else => .default,
    };
}

pub fn initVaxisForSize(allocator: std.mem.Allocator, vx: *vaxis.Vaxis, width: u16, height: u16) !void {
    if (width == 0 or height == 0) return;
    vx.screen = try vaxis.Screen.init(allocator, .{
        .rows = height,
        .cols = width,
        .x_pixel = 0,
        .y_pixel = 0,
    });
    vx.screen_last.deinit(allocator);
    vx.screen_last = try vaxis.AllocatingScreen.init(allocator, width, height);
}

pub fn resizeVaxisForSize(allocator: std.mem.Allocator, vx: *vaxis.Vaxis, width: u16, height: u16) !void {
    // Screen.init resets width_method to its .wcwidth default, and capability
    // detection is one-shot at startup (host.zig / loop_input.zig) with nothing
    // to re-apply it. Replacing the screen therefore silently downgraded
    // grapheme measurement for the rest of the session, so every emoji and wide
    // character misaligned by a column after the first resize. Carry the
    // detected settings across.
    const width_method = vx.screen.width_method;
    const cursor_shape = vx.screen.cursor_shape;
    const mouse_shape = vx.screen.mouse_shape;

    vx.resetAllTerminalSecondaryCursors(allocator) catch {};
    vx.screen.deinit(allocator);
    vx.screen = try vaxis.Screen.init(allocator, .{
        .rows = height,
        .cols = width,
        .x_pixel = 0,
        .y_pixel = 0,
    });
    vx.screen.width_method = width_method;
    vx.screen.cursor_shape = cursor_shape;
    vx.screen.mouse_shape = mouse_shape;

    vx.screen_last.deinit(allocator);
    vx.screen_last = try vaxis.AllocatingScreen.init(allocator, width, height);
}

pub const SecondaryCursor = struct {
    row: u16,
    col: u16,
};

pub fn renderFrame(vx: *vaxis.Vaxis, stdout: std.Io.File, cursor: CursorInfo, force_full: bool) !void {
    return renderFrameWithSecondaryCursors(vx, stdout, cursor, force_full, &.{}, 237);
}

pub fn renderFrameWithSecondaryCursors(
    vx: *vaxis.Vaxis,
    stdout: std.Io.File,
    cursor: CursorInfo,
    force_full: bool,
    secondary_cursors: []const SecondaryCursor,
    secondary_color: u8,
) !void {
    return renderFrameWithLayers(vx, stdout, cursor, force_full, secondary_cursors, secondary_color, null, null, .{});
}

threadlocal var tl_vx_writer: ?std.Io.Writer.Allocating = null;
threadlocal var tl_extra_writer: ?std.Io.Writer.Allocating = null;
threadlocal var tl_last_sec_hash: u64 = 0;
threadlocal var tl_had_sec_cursors: bool = false;

pub fn renderFrameWithLayers(
    vx: *vaxis.Vaxis,
    stdout: std.Io.File,
    cursor: CursorInfo,
    force_full: bool,
    secondary_cursors: []const SecondaryCursor,
    secondary_color: u8,
    status_layers: ?*status_layers_mod.StatusLayerState,
    pane_layer_proxy: ?*core.pane_layers.PaneLayerProxy,
    outer_caps: core.outer_caps.OuterExtOscCaps,
) !void {
    return renderFrameWithLayersEx(
        vx,
        stdout,
        cursor,
        force_full,
        false,
        secondary_cursors,
        secondary_color,
        status_layers,
        pane_layer_proxy,
        outer_caps,
    );
}

pub fn renderFrameWithLayersEx(
    vx: *vaxis.Vaxis,
    stdout: std.Io.File,
    cursor: CursorInfo,
    force_full: bool,
    skip_vx_render: bool,
    secondary_cursors: []const SecondaryCursor,
    secondary_color: u8,
    status_layers: ?*status_layers_mod.StatusLayerState,
    pane_layer_proxy: ?*core.pane_layers.PaneLayerProxy,
    outer_caps: core.outer_caps.OuterExtOscCaps,
) !void {
    const alloc = std.heap.c_allocator;
    if (tl_vx_writer == null) tl_vx_writer = .init(alloc);
    if (tl_extra_writer == null) tl_extra_writer = .init(alloc);
    const vx_buf = &tl_vx_writer.?;
    const extra_buf = &tl_extra_writer.?;
    vx_buf.clearRetainingCapacity();
    extra_buf.clearRetainingCapacity();

    if (!skip_vx_render or force_full) {
        vx.screen.cursor_vis = cursor.visible;
        if (cursor.visible) {
            vx.screen.cursor = .{ .col = cursor.x, .row = cursor.y };
            vx.screen.cursor_shape = mapCursorShape(cursor.style);
        }

        if (force_full) {
            vx.refresh = true;
        }

        try vx.render(&vx_buf.writer);
    }

    vt_bridge.flushDeferredKittyFrees(vx, &extra_buf.writer);
    try vt_bridge.flushSizedDraws(&extra_buf.writer, vx_buf.written().len > 0 or force_full);
    if (status_layers) |sl| {
        try sl.flush(&extra_buf.writer, outer_caps);
    }
    if (pane_layer_proxy) |plp| {
        try plp.endFrameAndFlush(&extra_buf.writer);
    }
    if (vx.caps.multi_cursor) {
        if (secondary_cursors.len > 0) {
            var sh = std.hash.Wyhash.init(0x5ec0);
            sh.update(std.mem.asBytes(&secondary_color));
            for (secondary_cursors) |cur| {
                sh.update(std.mem.asBytes(&cur.row));
                sh.update(std.mem.asBytes(&cur.col));
            }
            const sig = sh.final();
            if (force_full or !tl_had_sec_cursors or sig != tl_last_sec_hash) {
                try extra_buf.writer.writeAll("\x1b[>0;4 q");
                try extra_buf.writer.print("\x1b[>40;5:{d} q\x1b[>30;5:250 q", .{secondary_color});
                for (secondary_cursors) |cur| {
                    try extra_buf.writer.print("\x1b[>1;2:{d}:{d} q", .{ cur.row + 1, cur.col + 1 });
                }
                tl_had_sec_cursors = true;
                tl_last_sec_hash = sig;
            }
        } else if (tl_had_sec_cursors or force_full) {
            try extra_buf.writer.writeAll("\x1b[>0;4 q");
            tl_had_sec_cursors = false;
            tl_last_sec_hash = 0;
        }
    }

    const vx_bytes = vx_buf.written();
    const extra_bytes = extra_buf.written();
    if (vx_bytes.len > 0 or extra_bytes.len > 0) {
        var write_buf: [16384]u8 = undefined;
        var writer = stdout.writerStreaming(core.compat.io(), &write_buf);
        const esu = "\x1b[?2026l";
        const bsu = "\x1b[?2026h";
        if (vx_bytes.len > 0 and extra_bytes.len > 0 and std.mem.endsWith(u8, vx_bytes, esu)) {
            // Merge Layer 0 diff and OSC 44200/44300 layers into one atomic DEC 2026 sync frame.
            try writer.interface.writeAll(vx_bytes[0 .. vx_bytes.len - esu.len]);
            try writer.interface.writeAll(extra_bytes);
            try writer.interface.writeAll(esu);
        } else if (vx_bytes.len == 0 and extra_bytes.len > 0) {
            try writer.interface.writeAll(bsu);
            try writer.interface.writeAll(extra_bytes);
            try writer.interface.writeAll(esu);
        } else {
            if (vx_bytes.len > 0) try writer.interface.writeAll(vx_bytes);
            if (extra_bytes.len > 0) try writer.interface.writeAll(extra_bytes);
        }
        try writer.interface.flush();
    }

    vx.refresh = false;
}
