const std = @import("std");
const ghostty = @import("ghostty-vt");
const vaxis = @import("vaxis");
const core = @import("core");
const log = std.log.scoped(.terminal_key_translate);

const BindKey = core.Config.BindKey;
const BindKeyKind = core.Config.BindKeyKind;

/// Which half of a keystroke this is.
///
/// Defaulted at every existing call site because they are all bind dispatch on
/// a press. It has to be a parameter at all because the encoder writes the
/// event type into the sequence: without it a release encodes as a press, and
/// an application receiving that sees a phantom second press rather than the
/// release it was waiting for.
pub const Action = ghostty.input.KeyAction;

pub fn encodeKey(
    out: *[64]u8,
    mods: u8,
    key: BindKey,
    text_codepoint: ?u21,
    action: Action,
    terminal: *const ghostty.Terminal,
) ?[]const u8 {
    var utf8_buf: [4]u8 = undefined;
    const utf8 = keyUtf8(key, text_codepoint, &utf8_buf);

    const shift = (mods & 4) != 0;

    const event: ghostty.input.KeyEvent = .{
        .action = action,
        .key = bindKeyToGhosttyKey(key),
        .utf8 = utf8,
        .unshifted_codepoint = bindKeyCodepoint(key),
        .mods = .{
            .alt = (mods & 1) != 0,
            .ctrl = (mods & 2) != 0,
            .shift = shift,
            .super = (mods & 8) != 0,
        },
        // Only printable text consumes Shift; control keys retain the modifier.
        .consumed_mods = .{ .shift = shift and utf8.len > 0 and !isControlText(utf8) },
    };

    var writer = std.Io.Writer.fixed(out);
    var opts = ghostty.input.KeyEncodeOptions.fromTerminal(terminal);
    opts.macos_option_as_alt = .false;
    ghostty.input.encodeKey(&writer, event, opts) catch |err| {
        log.debug("failed to encode key event: {}", .{err});
        return null;
    };
    return writer.buffered();
}

fn isControlText(text: []const u8) bool {
    return text.len == 1 and std.ascii.isControl(text[0]);
}

fn bindKeyCodepoint(key: BindKey) u21 {
    return switch (@as(BindKeyKind, key)) {
        .space => ' ',
        .char => key.char,
        else => 0,
    };
}

fn keyUtf8(key: BindKey, text_codepoint: ?u21, out: *[4]u8) []const u8 {
    if (text_codepoint) |cp| {
        if (cp == 0) return "";
        const n = std.unicode.utf8Encode(cp, out) catch |err| {
            log.debug("failed to encode key text codepoint {d}: {}", .{ cp, err });
            return "";
        };
        return out[0..n];
    }

    return switch (@as(BindKeyKind, key)) {
        .space => " ",
        .char => blk: {
            out[0] = key.char;
            break :blk out[0..1];
        },
        else => "",
    };
}

fn bindKeyToGhosttyKey(key: BindKey) ghostty.input.Key {
    return switch (@as(BindKeyKind, key)) {
        .up => .arrow_up,
        .down => .arrow_down,
        .left => .arrow_left,
        .right => .arrow_right,
        .space => .space,
        .char => charToGhosttyKey(key.char),
    };
}

fn charToGhosttyKey(ch: u8) ghostty.input.Key {
    const c = std.ascii.toLower(ch);
    return switch (c) {
        'a' => .key_a,
        'b' => .key_b,
        'c' => .key_c,
        'd' => .key_d,
        'e' => .key_e,
        'f' => .key_f,
        'g' => .key_g,
        'h' => .key_h,
        'i' => .key_i,
        'j' => .key_j,
        'k' => .key_k,
        'l' => .key_l,
        'm' => .key_m,
        'n' => .key_n,
        'o' => .key_o,
        'p' => .key_p,
        'q' => .key_q,
        'r' => .key_r,
        's' => .key_s,
        't' => .key_t,
        'u' => .key_u,
        'v' => .key_v,
        'w' => .key_w,
        'x' => .key_x,
        'y' => .key_y,
        'z' => .key_z,
        '0' => .digit_0,
        '1' => .digit_1,
        '2' => .digit_2,
        '3' => .digit_3,
        '4' => .digit_4,
        '5' => .digit_5,
        '6' => .digit_6,
        '7' => .digit_7,
        '8' => .digit_8,
        '9' => .digit_9,
        '-' => .minus,
        '=' => .equal,
        '[' => .bracket_left,
        ']' => .bracket_right,
        '\\' => .backslash,
        ';' => .semicolon,
        '\'' => .quote,
        '`' => .backquote,
        ',' => .comma,
        '.' => .period,
        '/' => .slash,
        '\t' => .tab,
        '\r', '\n' => .enter,
        0x7f, 0x08 => .backspace,
        0x1b => .escape,
        else => .unidentified,
    };
}

/// Encode a full `vaxis.Key` (including F1..F24, navigation, and keypad keys)
/// according to the target pane's terminal keyboard modes.
pub fn encodeVaxisKey(
    out: *[64]u8,
    vk: vaxis.Key,
    action: Action,
    terminal: *const ghostty.Terminal,
) ?[]const u8 {
    // Preserve modified keypad sequences unchanged when the pane isn't in Kitty keyboard mode.
    if (vk.codepoint >= vaxis.Key.kp_0 and vk.codepoint <= vaxis.Key.kp_begin and
        (vk.mods.ctrl or vk.mods.alt or vk.mods.super) and
        terminal.screens.active.kitty_keyboard.current().int() == 0)
    {
        return null;
    }
    const gk = vaxisCodepointToGhosttyKey(vk.codepoint);
    if (gk == .unidentified) return null;

    const utf8: []const u8 = vk.text orelse "";
    const event: ghostty.input.KeyEvent = .{
        .action = action,
        .key = gk,
        .utf8 = utf8,
        .unshifted_codepoint = if (vk.base_layout_codepoint) |b| b else if (vk.codepoint < 0xE000) vk.codepoint else 0,
        .mods = .{
            .shift = vk.mods.shift,
            .ctrl = vk.mods.ctrl,
            .alt = vk.mods.alt,
            .super = vk.mods.super,
            .caps_lock = vk.mods.caps_lock,
            .num_lock = vk.mods.num_lock,
        },
        .consumed_mods = .{ .shift = vk.mods.shift and utf8.len > 0 and !isControlText(utf8) },
    };

    var writer = std.Io.Writer.fixed(out);
    var opts = ghostty.input.KeyEncodeOptions.fromTerminal(terminal);
    opts.macos_option_as_alt = .false;
    ghostty.input.encodeKey(&writer, event, opts) catch |err| {
        log.debug("failed to encode vaxis key event: {}", .{err});
        return null;
    };
    const encoded = writer.buffered();
    if (encoded.len == 0) return null;
    return encoded;
}

fn vaxisCodepointToGhosttyKey(cp: u21) ghostty.input.Key {
    return switch (cp) {
        vaxis.Key.up => .arrow_up,
        vaxis.Key.down => .arrow_down,
        vaxis.Key.left => .arrow_left,
        vaxis.Key.right => .arrow_right,
        vaxis.Key.home => .home,
        vaxis.Key.end => .end,
        vaxis.Key.page_up => .page_up,
        vaxis.Key.page_down => .page_down,
        vaxis.Key.insert => .insert,
        vaxis.Key.delete => .delete,
        vaxis.Key.f1 => .f1,
        vaxis.Key.f2 => .f2,
        vaxis.Key.f3 => .f3,
        vaxis.Key.f4 => .f4,
        vaxis.Key.f5 => .f5,
        vaxis.Key.f6 => .f6,
        vaxis.Key.f7 => .f7,
        vaxis.Key.f8 => .f8,
        vaxis.Key.f9 => .f9,
        vaxis.Key.f10 => .f10,
        vaxis.Key.f11 => .f11,
        vaxis.Key.f12 => .f12,
        vaxis.Key.f13 => .f13,
        vaxis.Key.f14 => .f14,
        vaxis.Key.f15 => .f15,
        vaxis.Key.f16 => .f16,
        vaxis.Key.f17 => .f17,
        vaxis.Key.f18 => .f18,
        vaxis.Key.f19 => .f19,
        vaxis.Key.f20 => .f20,
        vaxis.Key.f21 => .f21,
        vaxis.Key.f22 => .f22,
        vaxis.Key.f23 => .f23,
        vaxis.Key.f24 => .f24,
        vaxis.Key.kp_0 => .numpad_0,
        vaxis.Key.kp_1 => .numpad_1,
        vaxis.Key.kp_2 => .numpad_2,
        vaxis.Key.kp_3 => .numpad_3,
        vaxis.Key.kp_4 => .numpad_4,
        vaxis.Key.kp_5 => .numpad_5,
        vaxis.Key.kp_6 => .numpad_6,
        vaxis.Key.kp_7 => .numpad_7,
        vaxis.Key.kp_8 => .numpad_8,
        vaxis.Key.kp_9 => .numpad_9,
        vaxis.Key.kp_decimal => .numpad_decimal,
        vaxis.Key.kp_divide => .numpad_divide,
        vaxis.Key.kp_multiply => .numpad_multiply,
        vaxis.Key.kp_subtract => .numpad_subtract,
        vaxis.Key.kp_add => .numpad_add,
        vaxis.Key.kp_enter => .numpad_enter,
        vaxis.Key.kp_equal => .numpad_equal,
        vaxis.Key.kp_separator => .numpad_separator,
        vaxis.Key.kp_left => .numpad_left,
        vaxis.Key.kp_right => .numpad_right,
        vaxis.Key.kp_up => .numpad_up,
        vaxis.Key.kp_down => .numpad_down,
        vaxis.Key.kp_page_up => .numpad_page_up,
        vaxis.Key.kp_page_down => .numpad_page_down,
        vaxis.Key.kp_home => .numpad_home,
        vaxis.Key.kp_end => .numpad_end,
        vaxis.Key.kp_insert => .numpad_insert,
        vaxis.Key.kp_delete => .numpad_delete,
        vaxis.Key.kp_begin => .numpad_begin,
        else => .unidentified,
    };
}
