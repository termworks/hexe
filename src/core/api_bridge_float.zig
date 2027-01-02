//! Float visual-options Lua parsing: `applyFloatVisualOptions` (the entry point
//! lua_runtime calls) plus its `parseFloatStyleTable` / `parseLuaCodepoint`
//! helpers. Split from `api_bridge.zig` (PLAN.md 2.3 spirit); the entry point is
//! re-exported from there so lua_runtime call sites are unchanged. Shared
//! helpers are aliased from api_bridge (circular import is fine in Zig).

const std = @import("std");
const zlua = @import("zlua");
const config = @import("config.zig");
const style_mod = @import("style.zig");
const ab = @import("api_bridge.zig");

const Lua = zlua.Lua;
const log = std.log.scoped(.api_bridge);
const luaNumberOrRaise = ab.luaNumberOrRaise;

fn parseLuaStyleColor(lua: *Lua, idx: i32) style_mod.Color {
    return switch (lua.typeOf(idx)) {
        .number => blk: {
            const n = lua.toNumber(idx) catch break :blk .none;
            if (!std.math.isFinite(n)) break :blk .none;
            break :blk .{ .palette = @intFromFloat(std.math.clamp(n, 0, 255)) };
        },
        .string => blk: {
            const s = lua.toString(idx) catch break :blk .none;
            if (s.len == 7 and s[0] == '#') {
                const r = std.fmt.parseInt(u8, s[1..3], 16) catch break :blk .none;
                const g = std.fmt.parseInt(u8, s[3..5], 16) catch break :blk .none;
                const b = std.fmt.parseInt(u8, s[5..7], 16) catch break :blk .none;
                break :blk .{ .rgb = .{ .r = r, .g = g, .b = b } };
            }
            break :blk .none;
        },
        else => .none,
    };
}

fn parseFloatSlotValue(lua: *Lua, allocator: std.mem.Allocator, pos_name: []const u8) ?config.FloatBorderSlot {
    var slot = config.FloatBorderSlot{};
    switch (lua.typeOf(-1)) {
        .string => {
            const s = lua.toString(-1) catch return null;
            if (s.len == 0) return null;
            slot.view = allocator.dupe(u8, s) catch return null;
            return slot;
        },
        .function => {
            slot.text_cb = ab.parseCallbackRef(lua, allocator, pos_name) orelse return null;
            return slot;
        },
        .table => {
            _ = lua.getField(-1, "view");
            if (lua.typeOf(-1) == .string) {
                const s = lua.toString(-1) catch "";
                if (s.len > 0) slot.view = allocator.dupe(u8, s) catch null;
            }
            lua.pop(1);

            _ = lua.getField(-1, "when");
            if (lua.typeOf(-1) == .function) {
                slot.when = ab.parseCallbackRef(lua, allocator, pos_name);
            }
            lua.pop(1);

            _ = lua.getField(-1, "text");
            if (lua.typeOf(-1) == .string) {
                const s = lua.toString(-1) catch "";
                if (s.len > 0) slot.text = allocator.dupe(u8, s) catch null;
            } else if (lua.typeOf(-1) == .function) {
                slot.text_cb = ab.parseCallbackRef(lua, allocator, pos_name);
            }
            lua.pop(1);

            _ = lua.getField(-1, "fg");
            slot.fg = parseLuaStyleColor(lua, -1);
            lua.pop(1);

            _ = lua.getField(-1, "bg");
            slot.bg = parseLuaStyleColor(lua, -1);
            lua.pop(1);

            _ = lua.getField(-1, "bold");
            if (lua.typeOf(-1) == .boolean) slot.bold = lua.toBoolean(-1);
            lua.pop(1);

            _ = lua.getField(-1, "italic");
            if (lua.typeOf(-1) == .boolean) slot.italic = lua.toBoolean(-1);
            lua.pop(1);

            _ = lua.getField(-1, "dim");
            if (lua.typeOf(-1) == .boolean) slot.dim = lua.toBoolean(-1);
            lua.pop(1);

            _ = lua.getField(-1, "subfloat");
            switch (lua.typeOf(-1)) {
                .boolean => slot.subfloat = if (lua.toBoolean(-1)) .own else .inherit,
                .number => {
                    const n = lua.toNumber(-1) catch -1;
                    if (std.math.isFinite(n) and n >= 0 and n <= 255) {
                        slot.subfloat = .{ .index = @intFromFloat(n) };
                    }
                },
                .string => {
                    const s = lua.toString(-1) catch "";
                    if (std.mem.eql(u8, s, "only")) {
                        slot.subfloat = .only;
                    } else if (std.mem.eql(u8, s, "own")) {
                        slot.subfloat = .own;
                    } else if (std.mem.eql(u8, s, "inherit")) {
                        slot.subfloat = .inherit;
                    }
                },
                else => {},
            }
            lua.pop(1);

            if (slot.view == null and slot.text == null and slot.text_cb == null) {
                slot.deinit(allocator);
                return null;
            }
            return slot;
        },
        else => return null,
    }
}

fn parseFloatStyleTable(lua: *Lua, idx: i32, allocator: std.mem.Allocator) ?config.FloatStyle {
    if (lua.typeOf(idx) != .table) return null;

    var style = config.FloatStyle{};

    _ = lua.getField(idx, "border");
    if (lua.typeOf(-1) == .table) {
        _ = lua.getField(-1, "chars");
        if (lua.typeOf(-1) == .table) {
            const parseChar = struct {
                fn parse(l: *Lua, default: u21) u21 {
                    const s = l.toString(-1) catch |err| {
                        log.warn("failed to read float border character: {}", .{err});
                        return default;
                    };
                    if (s.len == 0) return default;
                    const codepoint = std.unicode.utf8Decode(s[0..@min(s.len, 4)]) catch |err| {
                        log.warn("failed to decode float border character: {}", .{err});
                        return default;
                    };
                    return codepoint;
                }
            }.parse;

            _ = lua.getField(-1, "top_left");
            if (lua.typeOf(-1) == .string) style.top_left = parseChar(lua, style.top_left);
            lua.pop(1);

            _ = lua.getField(-1, "top_right");
            if (lua.typeOf(-1) == .string) style.top_right = parseChar(lua, style.top_right);
            lua.pop(1);

            _ = lua.getField(-1, "bottom_left");
            if (lua.typeOf(-1) == .string) style.bottom_left = parseChar(lua, style.bottom_left);
            lua.pop(1);

            _ = lua.getField(-1, "bottom_right");
            if (lua.typeOf(-1) == .string) style.bottom_right = parseChar(lua, style.bottom_right);
            lua.pop(1);

            _ = lua.getField(-1, "horizontal");
            if (lua.typeOf(-1) == .string) style.horizontal = parseChar(lua, style.horizontal);
            lua.pop(1);

            _ = lua.getField(-1, "vertical");
            if (lua.typeOf(-1) == .string) style.vertical = parseChar(lua, style.vertical);
            lua.pop(1);

            _ = lua.getField(-1, "left_t");
            if (lua.typeOf(-1) == .string) style.left_t = parseChar(lua, style.left_t);
            lua.pop(1);

            _ = lua.getField(-1, "right_t");
            if (lua.typeOf(-1) == .string) style.right_t = parseChar(lua, style.right_t);
            lua.pop(1);

            _ = lua.getField(-1, "top_t");
            if (lua.typeOf(-1) == .string) style.top_t = parseChar(lua, style.top_t);
            lua.pop(1);

            _ = lua.getField(-1, "bottom_t");
            if (lua.typeOf(-1) == .string) style.bottom_t = parseChar(lua, style.bottom_t);
            lua.pop(1);

            _ = lua.getField(-1, "cross");
            if (lua.typeOf(-1) == .string) style.cross = parseChar(lua, style.cross);
            lua.pop(1);
        }
        lua.pop(1);
    }
    lua.pop(1);

    _ = lua.getField(idx, "shadow");
    if (lua.typeOf(-1) == .table) {
        _ = lua.getField(-1, "color");
        if (lua.typeOf(-1) == .number) {
            const color_num = lua.toNumber(-1) catch 0;
            if (std.math.isFinite(color_num)) {
                style.shadow_color = @intFromFloat(std.math.clamp(color_num, 0, 255));
            }
        }
        lua.pop(1);
    }
    lua.pop(1);

    _ = lua.getField(idx, "position");
    if (lua.typeOf(-1) == .string) {
        const pos_str = lua.toString(-1) catch "";
        style.position = std.meta.stringToEnum(config.FloatStylePosition, pos_str);
    }
    lua.pop(1);

    _ = lua.getField(idx, "slots");
    if (lua.typeOf(-1) == .table) {
        const positions = [_]struct { pos: config.FloatStylePosition, name: [:0]const u8 }{
            .{ .pos = .topleft, .name = "topleft" },
            .{ .pos = .topcenter, .name = "topcenter" },
            .{ .pos = .topright, .name = "topright" },
            .{ .pos = .bottomleft, .name = "bottomleft" },
            .{ .pos = .bottomcenter, .name = "bottomcenter" },
            .{ .pos = .bottomright, .name = "bottomright" },
        };
        for (positions) |entry| {
            _ = lua.getField(-1, entry.name);
            if (lua.typeOf(-1) != .nil) {
                if (parseFloatSlotValue(lua, allocator, entry.name)) |slot| {
                    style.slots[@intFromEnum(entry.pos)] = slot;
                }
            }
            lua.pop(1);
        }
    }
    lua.pop(1);

    return style;
}

fn parseLuaCodepoint(lua: *Lua, default: u21, context: []const u8) u21 {
    const s = lua.toString(-1) catch |err| {
        log.warn("{s}: failed to read character: {}", .{ context, err });
        return default;
    };
    if (s.len == 0) return default;
    return std.unicode.utf8Decode(s[0..@min(s.len, 4)]) catch |err| {
        log.warn("{s}: failed to decode character: {}", .{ context, err });
        return default;
    };
}

fn safeFloatToU8(val: f64) u8 {
    if (!std.math.isFinite(val) or val <= 0) return 0;
    if (val >= 255) return 255;
    return @intFromFloat(val);
}

pub fn applyFloatVisualOptions(comptime allow_attributes: bool, lua: *Lua, idx: i32, allocator: std.mem.Allocator, target: anytype) void {
    _ = lua.getField(idx, "size");
    if (lua.typeOf(-1) == .table) {
        _ = lua.getField(-1, "width");
        if (lua.typeOf(-1) == .number) {
            const w = luaNumberOrRaise(lua, -1, "float style: failed to parse width");
            target.width_percent = safeFloatToU8(w);
        }
        lua.pop(1);

        _ = lua.getField(-1, "height");
        if (lua.typeOf(-1) == .number) {
            const h = luaNumberOrRaise(lua, -1, "float style: failed to parse height");
            target.height_percent = safeFloatToU8(h);
        }
        lua.pop(1);
    }
    lua.pop(1);

    _ = lua.getField(idx, "padding");
    if (lua.typeOf(-1) == .table) {
        _ = lua.getField(-1, "x");
        if (lua.typeOf(-1) == .number) {
            const x = luaNumberOrRaise(lua, -1, "float style: failed to parse padding.x");
            target.padding_x = safeFloatToU8(x);
        }
        lua.pop(1);

        _ = lua.getField(-1, "y");
        if (lua.typeOf(-1) == .number) {
            const y = luaNumberOrRaise(lua, -1, "float style: failed to parse padding.y");
            target.padding_y = safeFloatToU8(y);
        }
        lua.pop(1);
    }
    lua.pop(1);

    _ = lua.getField(idx, "color");
    if (lua.typeOf(-1) == .table) {
        var color = config.BorderColor{};
        _ = lua.getField(-1, "active");
        if (lua.typeOf(-1) == .number) {
            const a = luaNumberOrRaise(lua, -1, "float style: failed to parse color.active");
            color.active = safeFloatToU8(a);
        }
        lua.pop(1);

        _ = lua.getField(-1, "passive");
        if (lua.typeOf(-1) == .number) {
            const p = luaNumberOrRaise(lua, -1, "float style: failed to parse color.passive");
            color.passive = safeFloatToU8(p);
        }
        lua.pop(1);

        target.color = color;
    }
    lua.pop(1);

    if (allow_attributes) {
        _ = lua.getField(idx, "attributes");
        if (lua.typeOf(-1) != .nil) {
            _ = lua.pushString("float defaults field 'attributes' is removed; use attrs");
            lua.raiseError();
        }
        lua.pop(1);

        _ = lua.getField(idx, "attrs");
        if (lua.typeOf(-1) == .table) {
            if (target.attributes == null) {
                target.attributes = config.FloatAttributes{};
            }

            _ = lua.getField(-1, "exclusive");
            if (lua.typeOf(-1) == .boolean) target.attributes.?.exclusive = lua.toBoolean(-1);
            lua.pop(1);

            _ = lua.getField(-1, "sticky");
            if (lua.typeOf(-1) == .boolean) target.attributes.?.sticky = lua.toBoolean(-1);
            lua.pop(1);

            _ = lua.getField(-1, "global");
            if (lua.typeOf(-1) == .boolean) target.attributes.?.global = lua.toBoolean(-1);
            lua.pop(1);

            _ = lua.getField(-1, "destroy");
            if (lua.typeOf(-1) == .boolean) target.attributes.?.destroy = lua.toBoolean(-1);
            lua.pop(1);

            _ = lua.getField(-1, "per_cwd");
            if (lua.typeOf(-1) == .boolean) target.attributes.?.per_cwd = lua.toBoolean(-1);
            lua.pop(1);

            _ = lua.getField(-1, "per_git");
            if (lua.typeOf(-1) == .boolean) target.attributes.?.per_git = lua.toBoolean(-1);
            lua.pop(1);

            _ = lua.getField(-1, "navigatable");
            if (lua.typeOf(-1) == .boolean) target.attributes.?.navigatable = lua.toBoolean(-1);
            lua.pop(1);

            _ = lua.getField(-1, "isolated");
            if (lua.typeOf(-1) == .boolean) target.attributes.?.isolated = lua.toBoolean(-1);
            lua.pop(1);

            _ = lua.getField(-1, "inherit_env");
            if (lua.typeOf(-1) == .boolean) target.attributes.?.inherit_env = lua.toBoolean(-1);
            lua.pop(1);
        }
        lua.pop(1);
    }

    _ = lua.getField(idx, "style");
    if (lua.typeOf(-1) == .table) {
        if (target.style) |*existing| {
            var copy = @constCast(existing);
            copy.deinit(allocator);
        }
        target.style = parseFloatStyleTable(lua, -1, allocator);
    }
    lua.pop(1);
}
