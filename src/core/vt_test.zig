const std = @import("std");
const core = @import("core");

test "VT defaults to blinking block cursor" {
    var vt: core.VT = undefined;
    try vt.init(std.testing.allocator, 80, 24);
    defer vt.deinit();

    try std.testing.expectEqual(@as(u8, 1), vt.getCursorStyle());
}

test "VT preserves explicit steady cursor style" {
    var vt: core.VT = undefined;
    try vt.init(std.testing.allocator, 80, 24);
    defer vt.deinit();

    try vt.feed("\x1b[2 q");
    try std.testing.expectEqual(@as(u8, 2), vt.getCursorStyle());
}

test "embedder style state keeps measured ghostty layouts" {
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(core.vt.ghostty.Style));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(core.vt.ghostty.Cell));
}

/// The tag hexe stamps onto the cursor is what ghostty copies onto every cell
/// written next. These assert on that tag directly rather than through a
/// rendered frame: a screen capture goes through the renderer, vaxis diffing and
/// a pty, any of which can mask the thing under test.
fn initTagVt(vt: *core.VT) !void {
    try vt.init(std.testing.allocator, 20, 5);
    vt.ns_table.setEnabled(true);
}

fn cursorTag(vt: *core.VT) u8 {
    return vt.terminal.screens.active.cursor.style.flags.ns;
}

fn cursorMix(vt: *core.VT) u8 {
    return vt.terminal.screens.active.cursor.style.fgMixPercent();
}

test "the tag hexe stamps reaches the cursor" {
    var vt: core.VT = undefined;
    try initTagVt(&vt);
    defer vt.deinit();

    try std.testing.expectEqual(@as(u8, 0), cursorTag(&vt));
    _ = core.palette.applyOsc(&vt.ns_table, "use;2");
    vt.syncNamespaceStyle();
    try std.testing.expectEqual(@as(u8, 2), cursorTag(&vt));
}

test "an SGR reset does not clear the tag" {
    var vt: core.VT = undefined;
    try initTagVt(&vt);
    defer vt.deinit();
    _ = core.palette.applyOsc(&vt.ns_table, "use;2");
    vt.syncNamespaceStyle();

    // Programs emit this constantly; clearing here would untag everything
    // printed after the first reset in a run of output.
    try vt.feed("A\x1b[0mB");
    try std.testing.expectEqual(@as(u8, 2), cursorTag(&vt));
}

test "a cursor restore does not resurrect a released selection" {
    var vt: core.VT = undefined;
    try initTagVt(&vt);
    defer vt.deinit();
    _ = core.palette.applyOsc(&vt.ns_table, "use;2");
    vt.syncNamespaceStyle();

    try vt.feed("\x1b7"); // DECSC, saves the style with the tag
    _ = core.palette.applyOsc(&vt.ns_table, "end");
    vt.syncNamespaceStyle();
    try std.testing.expectEqual(@as(u8, 0), cursorTag(&vt));

    try vt.feed("\x1b8"); // DECRC
    // The program released it; the restore must not bring it back, or whatever
    // prints next is stamped with someone else's namespace.
    try std.testing.expectEqual(@as(u8, 0), cursorTag(&vt));
}

test "a full reset does not silently untag later output" {
    var vt: core.VT = undefined;
    try initTagVt(&vt);
    defer vt.deinit();
    _ = core.palette.applyOsc(&vt.ns_table, "use;2");
    vt.syncNamespaceStyle();
    try std.testing.expectEqual(@as(u8, 2), cursorTag(&vt));

    // RIS and the output after it in ONE feed: hexe cannot re-stamp between
    // bytes it has already handed over, so if the reset clears the tag then
    // everything the program prints afterwards is untagged and hexe has no way
    // to notice — it never sees the sequence.
    try vt.feed("\x1bcAFTER");
    try std.testing.expectEqual(@as(u8, 2), cursorTag(&vt));
}

test "the tag follows the pane across an alt-screen switch" {
    var vt: core.VT = undefined;
    try initTagVt(&vt);
    defer vt.deinit();
    _ = core.palette.applyOsc(&vt.ns_table, "use;3");
    vt.syncNamespaceStyle();

    try vt.feed("\x1b[?1049h");
    try std.testing.expectEqual(@as(u8, 3), cursorTag(&vt));

    _ = core.palette.applyOsc(&vt.ns_table, "end");
    vt.syncNamespaceStyle();
    try vt.feed("\x1b[?1049l");
    // Released inside the alternate screen: leaving must not bring it back onto
    // the primary, where the shell's own output would then carry it.
    try std.testing.expectEqual(@as(u8, 0), cursorTag(&vt));
}

test "foreground mix reaches both screen cursors" {
    var vt: core.VT = undefined;
    try vt.init(std.testing.allocator, 20, 5);
    defer vt.deinit();

    try std.testing.expectEqual(core.blend.Applied.changed, vt.blend_state.apply("use;fg=30"));
    vt.syncBlendStyle();
    try std.testing.expectEqual(@as(u8, 30), cursorMix(&vt));

    try vt.feed("\x1b[?1049h");
    try std.testing.expectEqual(@as(u8, 30), cursorMix(&vt));

    try std.testing.expectEqual(core.blend.Applied.changed, vt.blend_state.apply("end"));
    vt.syncBlendStyle();
    try vt.feed("\x1b[?1049l");
    try std.testing.expectEqual(@as(u8, 100), cursorMix(&vt));
}

test "SGR and RIS preserve foreground mix" {
    var vt: core.VT = undefined;
    try vt.init(std.testing.allocator, 20, 5);
    defer vt.deinit();
    _ = vt.blend_state.apply("use;fg=30");
    vt.syncBlendStyle();

    try vt.feed("A\x1b[0mB");
    try std.testing.expectEqual(@as(u8, 30), cursorMix(&vt));
    try vt.feed("\x1bcAFTER");
    try std.testing.expectEqual(@as(u8, 30), cursorMix(&vt));
}

test "cursor restore keeps the live foreground mix" {
    var vt: core.VT = undefined;
    try vt.init(std.testing.allocator, 20, 5);
    defer vt.deinit();
    _ = vt.blend_state.apply("use;fg=30");
    vt.syncBlendStyle();

    try vt.feed("\x1b7");
    _ = vt.blend_state.apply("end");
    vt.syncBlendStyle();
    try vt.feed("\x1b8");
    try std.testing.expectEqual(@as(u8, 100), cursorMix(&vt));
}

fn expectGlyphMix(vt: *core.VT, glyph: u21, expected_percent: u8, expected_count: usize) !void {
    const state = try vt.getRenderState();
    const rows = state.row_data.slice();
    var found: usize = 0;
    for (rows.items(.cells)) |cells| {
        const slice = cells.slice();
        for (slice.items(.raw), slice.items(.style)) |raw, style| {
            if (raw.codepoint() != glyph) continue;
            const percent = if (raw.style_id == 0) @as(u8, 100) else style.fgMixPercent();
            try std.testing.expectEqual(expected_percent, percent);
            found += 1;
        }
    }
    try std.testing.expectEqual(expected_count, found);
}

test "foreground mix stays on cells through reflow" {
    var vt: core.VT = undefined;
    try vt.init(std.testing.allocator, 8, 6);
    defer vt.deinit();

    try vt.feed("AA");
    _ = vt.blend_state.apply("use;fg=30");
    vt.syncBlendStyle();
    try vt.feed("BBBBBBBBBBBB");
    _ = vt.blend_state.apply("end");
    vt.syncBlendStyle();
    try vt.feed("ZZ");

    try expectGlyphMix(&vt, 'A', 100, 2);
    try expectGlyphMix(&vt, 'B', 30, 12);
    try expectGlyphMix(&vt, 'Z', 100, 2);

    try vt.resize(5, 6);
    try expectGlyphMix(&vt, 'A', 100, 2);
    try expectGlyphMix(&vt, 'B', 30, 12);
    try expectGlyphMix(&vt, 'Z', 100, 2);
}

test "VT stores a Kitty image transmitted over APC" {
    var vt: core.VT = undefined;
    try vt.init(std.testing.allocator, 20, 5);
    defer vt.deinit();

    // 4x4 RGBA, transmitted and displayed in one command.
    const pixels = blk: {
        var p: [64]u8 = undefined;
        for (0..16) |i| @memcpy(p[i * 4 ..][0..4], &[_]u8{ 255, 0, 0, 255 });
        break :blk p;
    };
    var b64: [128]u8 = undefined;
    const payload = std.base64.standard.Encoder.encode(&b64, &pixels);

    var seq: std.ArrayListUnmanaged(u8) = .empty;
    defer seq.deinit(std.testing.allocator);
    try seq.appendSlice(std.testing.allocator, "\x1b_Gf=32,s=4,v=4,i=42,a=T;");
    try seq.appendSlice(std.testing.allocator, payload);
    try seq.appendSlice(std.testing.allocator, "\x1b\\");

    try vt.feed(seq.items);

    const storage = &vt.terminal.screens.active.kitty_images;
    try std.testing.expectEqual(@as(usize, 1), storage.images.count());
    try std.testing.expect(storage.imageById(42) != null);
    try std.testing.expect(storage.placements.count() > 0);
}

/// Text on the VT's first row, trimmed. Images are asserted through the image
/// store; this is for the bytes that must reach the screen unchanged.
fn rowText(vt: *core.VT, row: u16, buf: []u8) []const u8 {
    const state = vt.getRenderState() catch return "";
    if (row >= state.rows) return "";
    const rows = state.row_data.slice();
    if (row >= rows.len) return "";
    const cells = rows.items(.cells)[row].slice().items(.raw);
    var n: usize = 0;
    for (cells) |cell| {
        const cp = cell.codepoint();
        if (cp == 0 or cp > 127) continue;
        if (n < buf.len) {
            buf[n] = @intCast(cp);
            n += 1;
        }
    }
    return std.mem.trimEnd(u8, buf[0..n], " ");
}

fn firstRow(vt: *core.VT, buf: []u8) []const u8 {
    const state = vt.getRenderState() catch return "";
    if (state.rows == 0) return "";
    const rows = state.row_data.slice();
    const cells = rows.items(.cells)[0].slice().items(.raw);
    var n: usize = 0;
    for (cells) |cell| {
        const cp = cell.codepoint();
        if (cp == 0 or cp > 127) continue;
        if (n < buf.len) {
            buf[n] = @intCast(cp);
            n += 1;
        }
    }
    return std.mem.trimEnd(u8, buf[0..n], " ");
}

test "render state follows edits, screen switches and scrolls across reuses" {
    var vt: core.VT = undefined;
    try vt.init(std.testing.allocator, 20, 3);
    defer vt.deinit();
    var buf: [32]u8 = undefined;

    try vt.feed("abc\r\nline2");
    try std.testing.expectEqualStrings("abc", rowText(&vt, 0, &buf));
    try std.testing.expectEqualStrings("line2", rowText(&vt, 1, &buf));

    try vt.feed("\x1b[1;1HX");
    try std.testing.expectEqualStrings("Xbc", rowText(&vt, 0, &buf));
    try std.testing.expectEqualStrings("line2", rowText(&vt, 1, &buf));

    try vt.feed("\x1b[?1049h\x1b[2J\x1b[1;1Halt");
    try std.testing.expectEqualStrings("alt", rowText(&vt, 0, &buf));
    try std.testing.expectEqualStrings("", rowText(&vt, 1, &buf));

    try vt.feed("\x1b[?1049l");
    try std.testing.expectEqualStrings("Xbc", rowText(&vt, 0, &buf));

    try vt.feed("\x1b[3;1H\r\nr3\r\nr4\r\nr5");
    try std.testing.expectEqualStrings("r3", rowText(&vt, 0, &buf));
    try std.testing.expectEqualStrings("r5", rowText(&vt, 2, &buf));

    try vt.resize(10, 4);
    try vt.feed("\x1b[4;1Hlast");
    try std.testing.expectEqualStrings("last", rowText(&vt, 3, &buf));
}

test "a stretch fill is one placeholder cell between the text around it" {
    var vt: core.VT = undefined;
    try vt.init(std.testing.allocator, 20, 3);
    defer vt.deinit();

    try std.testing.expect(vt.terminal.modes.get(.wraparound));
    vt.stretchBegin();
    try std.testing.expect(!vt.terminal.modes.get(.wraparound));
    try vt.feed("ab");
    const id = vt.stretch.intern(.{ .glyphs = .{ '-', 0, 0, 0, 0, 0, 0, 0 }, .len = 1 }).?;
    vt.printStretchFill(id);
    try vt.feed("cd");
    vt.stretchEnd();
    try std.testing.expect(vt.terminal.modes.get(.wraparound));

    const state = try vt.getRenderState();
    const cells = state.row_data.slice().items(.cells)[0].slice().items(.raw);
    try std.testing.expectEqual(@as(u21, 'a'), cells[0].codepoint());
    try std.testing.expectEqual(@as(u21, 'b'), cells[1].codepoint());
    try std.testing.expectEqual(@as(?u8, id), core.stretch.fillId(cells[2].codepoint()));
    try std.testing.expectEqual(@as(u21, 'c'), cells[3].codepoint());
    try std.testing.expectEqual(@as(u21, 'd'), cells[4].codepoint());
}

test "a long stretch line does not wrap onto the next row" {
    var vt: core.VT = undefined;
    try vt.init(std.testing.allocator, 10, 3);
    defer vt.deinit();
    var buf: [32]u8 = undefined;

    vt.stretchBegin();
    try vt.feed("0123456789ABCDEF");
    vt.stretchEnd();
    try std.testing.expectEqualStrings("", rowText(&vt, 1, &buf));
}

test "VT imports a sixel image and keeps the text around it" {
    var vt: core.VT = undefined;
    try vt.init(std.testing.allocator, 20, 5);
    defer vt.deinit();

    // Red, four columns wide, one band tall, with ordinary text either side.
    try vt.feed("AB\x1bP0;1;0q#1;2;100;0;0!4~\x1b\\CD");

    const storage = &vt.terminal.screens.active.kitty_images;
    try std.testing.expectEqual(@as(usize, 1), storage.images.count());
    try std.testing.expect(storage.placements.count() > 0);

    var it = storage.images.iterator();
    const img = it.next().?.value_ptr.*;
    try std.testing.expectEqual(@as(u32, 4), img.width);
    try std.testing.expectEqual(@as(u32, 6), img.height);

    // The sixel itself must not have reached the screen as text.
    var buf: [64]u8 = undefined;
    const row = firstRow(&vt, &buf);
    try std.testing.expect(std.mem.indexOf(u8, row, "#1") == null);
    try std.testing.expect(std.mem.startsWith(u8, row, "AB"));
}

test "VT imports a sixel split across feeds" {
    var vt: core.VT = undefined;
    try vt.init(std.testing.allocator, 20, 5);
    defer vt.deinit();

    // A pty read can land anywhere, including between the introducer and its
    // parameters, or mid-payload.
    try vt.feed("\x1bP0;1");
    try vt.feed(";0q#1;2;0;100;0!3");
    try vt.feed("~\x1b");
    try vt.feed("\\done");

    const storage = &vt.terminal.screens.active.kitty_images;
    try std.testing.expectEqual(@as(usize, 1), storage.images.count());

    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("done", firstRow(&vt, &buf));
}

test "VT leaves non-image escape sequences alone" {
    var vt: core.VT = undefined;
    try vt.init(std.testing.allocator, 20, 5);
    defer vt.deinit();

    // An OSC that is not an inline image, a DCS that is not sixel, and a bare
    // ESC sequence. None may be swallowed, and none may load an image.
    try vt.feed("\x1b]0;a title\x07");
    try vt.feed("\x1bP$q\"p\x1b\\");
    try vt.feed("\x1b[31mred\x1b[m");

    const storage = &vt.terminal.screens.active.kitty_images;
    try std.testing.expectEqual(@as(usize, 0), storage.images.count());

    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("red", firstRow(&vt, &buf));
}

test "a measured cell size is told apart from the fallback" {
    // Process-global, so put it back: the other tests render against it.
    const saved = core.vt.cell_px;
    defer core.vt.cell_px = saved;

    core.vt.cell_px = .{};
    try std.testing.expect(!core.vt.cell_px.known);
    // The fallback is a real size, so placement arithmetic never divides by
    // zero even before a terminal has said anything.
    try std.testing.expect(core.vt.cell_px.w > 0 and core.vt.cell_px.h > 0);

    // A terminal reporting nothing leaves the fallback standing, and unknown.
    try std.testing.expect(!core.vt.setCellPixels(0, 0));
    try std.testing.expect(!core.vt.setCellPixels(9, 0));
    try std.testing.expect(!core.vt.cell_px.known);

    try std.testing.expect(core.vt.setCellPixels(9, 19));
    try std.testing.expect(core.vt.cell_px.known);
    try std.testing.expectEqual(@as(u16, 9), core.vt.cell_px.w);

    // Unchanged means unchanged: the panes are only re-synced on a real move.
    try std.testing.expect(!core.vt.setCellPixels(9, 19));
    try std.testing.expect(core.vt.setCellPixels(10, 20));
}

test "the fallback matches the default, so a first report is a change" {
    const saved = core.vt.cell_px;
    defer core.vt.cell_px = saved;

    // A host whose cell size happens to equal the fallback must still count as
    // a report, or its panes would never be told the size is real.
    core.vt.cell_px = .{};
    try std.testing.expect(core.vt.setCellPixels(core.vt.cell_px.w, core.vt.cell_px.h));
    try std.testing.expect(core.vt.cell_px.known);
}

test "VT answers a Kitty graphics support query" {
    var vt: core.VT = undefined;
    try vt.init(std.testing.allocator, 20, 5);
    defer vt.deinit();

    // The probe every image tool sends to decide whether to draw at all: a 1x1
    // RGB image with `a=q`, "tell me if you understood this".
    try vt.feed("\x1b_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\x1b\\");

    const reply = vt.takeImageResponses();
    defer std.testing.allocator.free(reply);

    // Silence is what makes a tool downgrade itself to half blocks, so the
    // answer has to exist, carry the id that was asked about, and say OK.
    try std.testing.expect(reply.len > 0);
    try std.testing.expect(std.mem.startsWith(u8, reply, "\x1b_Gi=31;"));
    try std.testing.expect(std.mem.indexOf(u8, reply, "OK") != null);

    // Drained, not merely peeked: the next feed must not repeat it.
    const again = vt.takeImageResponses();
    defer std.testing.allocator.free(again);
    try std.testing.expectEqual(@as(usize, 0), again.len);
}

test "VT imports a real chafa sixel" {
    var vt: core.VT = undefined;
    try vt.init(std.testing.allocator, 60, 20);
    defer vt.deinit();

    // The full sequence as chafa writes it: cursor hide, the DCS, cursor show,
    // then ordinary text. All of it has to survive.
    try vt.feed("\x1b[?25l\x1bP0;1;0q\"1;1;300;200#0;2;0;62;100#1;2;93;93;93#0!255~!45~-#0!255~!45~-#0!255~!45~-#0!255~!45~-#0!255~!45~-#0!255~!45~-#0!255~!45~-#0!255~!45~-#0!255~!45~-#0!255~!45~-#0!255~!45~-#0!255~!45~-#0!255~!45~-#0!255~!45~-#0!255~!45~-#0!255~!45~-#0!255~!45~-#0!255~!45~-#0!255~!45~-#0!255~!45~-#0!255~!45~-#0!255~!45~-#0!255~!45~-#0!255~!45~-#0!255~!45~-#0!255~!45~-#0!255~!45~-#0!255~!45~-#0!255~!45~-#0!255~!45~-#0!255~!45~-#0!255~!45~-#0!255~!45~-#0!255B!45B\x1b\\\x1b[?25hAFTER");

    const storage = &vt.terminal.screens.active.kitty_images;
    try std.testing.expectEqual(@as(usize, 1), storage.images.count());
    var it = storage.images.iterator();
    const img = it.next().?.value_ptr.*;
    try std.testing.expectEqual(@as(u32, 300), img.width);
    try std.testing.expectEqual(@as(u32, 200), img.height);

    // The text is NOT on row 0: `a=T` leaves the cursor below the picture, so
    // the 200px image pushes it down. Finding it anywhere is the point -- that
    // the sixel was consumed and the stream resumed cleanly after it.
    // The text after the image must survive. chafa follows its sixel with
    // `ESC [ ?25h`, and an escape sequence is exactly what used to replay the
    // stale `ESC P` still held from the introducer -- which put the VT back
    // into DCS and swallowed the rest of the program's output.
    var found = false;
    var row: u16 = 0;
    while (row < 20) : (row += 1) {
        var buf: [80]u8 = undefined;
        if (std.mem.indexOf(u8, rowText(&vt, row, &buf), "AFTER") != null) found = true;
    }
    try std.testing.expect(found);
}

test "VT.getPwd strips NUL sentinel and file://host prefix from OSC 7" {
    var vt: core.VT = undefined;
    try vt.init(std.testing.allocator, 40, 10);
    defer vt.deinit();

    try std.testing.expect(vt.getPwd() == null);

    try vt.feed("\x1b]7;file://tron/home/user/atlasis\x07");
    const p1 = vt.getPwd() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("/home/user/atlasis", p1);
    try std.testing.expect(std.mem.indexOfScalar(u8, p1, 0) == null);

    try vt.feed("\x1b]7;file://tron/tmp/work\x1b\\");
    const p2 = vt.getPwd() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("/tmp/work", p2);
    try std.testing.expect(std.mem.indexOfScalar(u8, p2, 0) == null);

    try vt.feed("\x1b]7;file://localhost/\x07");
    try std.testing.expectEqualStrings("/", vt.getPwd().?);
}
