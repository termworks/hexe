//! Record C-API glue: Lua-exported `hexe_record_{start,stop,toggle,status}`
//! functions and command builders.

const std = @import("std");
const compat = @import("compat.zig");
const rec_state = @import("recording/state.zig");
const zlua = @import("zlua");

const Lua = zlua.Lua;
const LuaState = zlua.LuaState;
const log = std.log.scoped(.api_bridge);

fn appendBridgeCommandChunk(cmd: *std.ArrayList(u8), allocator: std.mem.Allocator, chunk: []const u8, comptime context: []const u8) bool {
    cmd.appendSlice(allocator, chunk) catch |err| {
        log.warn(context ++ ": {}", .{err});
        return false;
    };
    return true;
}

fn shellQuote(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try out.append(allocator, '\'');
    for (text) |ch| {
        if (ch == '\'') {
            try out.appendSlice(allocator, "'\"'\"'");
        } else {
            try out.append(allocator, ch);
        }
    }
    try out.append(allocator, '\'');
    return out.toOwnedSlice(allocator);
}

fn buildRecordCommand(lua: *Lua, action: enum { start, stop, toggle, status }) ?[]u8 {
    if (lua.typeOf(1) != .table) return null;
    const allocator = std.heap.page_allocator;

    _ = lua.getField(1, "scope");
    const scope_raw = if (lua.typeOf(-1) == .string) (lua.toString(-1) catch "pod") else "pod";
    lua.pop(1);
    const scope_enum = rec_state.parseScope(scope_raw) orelse return null;
    const scope = @tagName(scope_enum);

    _ = lua.getField(1, "target");
    _ = if (lua.typeOf(-1) == .string) (lua.toString(-1) catch "") else "";
    lua.pop(1);

    _ = lua.getField(1, "uuid");
    const uuid = if (lua.typeOf(-1) == .string) (lua.toString(-1) catch "") else "";
    lua.pop(1);
    _ = lua.getField(1, "name");
    const name = if (lua.typeOf(-1) == .string) (lua.toString(-1) catch "") else "";
    lua.pop(1);
    _ = lua.getField(1, "socket");
    const socket = if (lua.typeOf(-1) == .string) (lua.toString(-1) catch "") else "";
    lua.pop(1);

    _ = lua.getField(1, "out");
    const out = if (lua.typeOf(-1) == .string) (lua.toString(-1) catch "") else rec_state.defaultOutPath(scope_enum);
    lua.pop(1);

    _ = lua.getField(1, "title");
    const title = if (lua.typeOf(-1) == .string) (lua.toString(-1) catch "") else "";
    lua.pop(1);

    _ = lua.getField(1, "idle_time_limit");
    const idle_time_limit: ?f64 = if (lua.typeOf(-1) == .number) (lua.toNumber(-1) catch null) else null;
    lua.pop(1);

    _ = lua.getField(1, "capture_input");
    const capture_input = if (lua.typeOf(-1) == .boolean) lua.toBoolean(-1) else false;
    lua.pop(1);

    var target_flag: []const u8 = "";
    var target_value: []const u8 = "";
    if (scope_enum == .pod) {
        if (uuid.len > 0) {
            target_flag = "--uuid";
            target_value = uuid;
        } else if (name.len > 0) {
            target_flag = "--name";
            target_value = name;
        } else if (socket.len > 0) {
            target_flag = "--socket";
            target_value = socket;
        }
    } else if (name.len > 0) {
        target_flag = "--name";
        target_value = name;
    }

    var cmd: std.ArrayList(u8) = .empty;
    defer cmd.deinit(allocator);

    const action_name: []const u8 = switch (action) {
        .start => "start",
        .stop => "stop",
        .toggle => "toggle",
        .status => "status",
    };

    if (!appendBridgeCommandChunk(&cmd, allocator, "hexe record ", "failed to append record command prefix")) return null;
    if (!appendBridgeCommandChunk(&cmd, allocator, action_name, "failed to append record command action")) return null;
    if (!appendBridgeCommandChunk(&cmd, allocator, " --scope ", "failed to append record command scope flag")) return null;
    if (!appendBridgeCommandChunk(&cmd, allocator, scope, "failed to append record command scope")) return null;

    if ((action == .start or action == .toggle) and out.len > 0) {
        const qout = shellQuote(allocator, out) catch |err| {
            log.warn("failed to quote record output path: {}", .{err});
            return null;
        };
        defer allocator.free(qout);
        if (!appendBridgeCommandChunk(&cmd, allocator, " --out ", "failed to append record command output flag")) return null;
        if (!appendBridgeCommandChunk(&cmd, allocator, qout, "failed to append record command output path")) return null;
    }
    if (target_flag.len > 0 and (action == .start or action == .toggle)) {
        if (!appendBridgeCommandChunk(&cmd, allocator, " ", "failed to append record command target separator")) return null;
        if (!appendBridgeCommandChunk(&cmd, allocator, target_flag, "failed to append record command target flag")) return null;
        if (!appendBridgeCommandChunk(&cmd, allocator, " ", "failed to append record command target value separator")) return null;
        if (std.mem.startsWith(u8, target_value, "$HEXE_") or std.mem.startsWith(u8, target_value, "${HEXE_")) {
            if (!appendBridgeCommandChunk(&cmd, allocator, target_value, "failed to append record command dynamic target")) return null;
        } else {
            const qtarget = shellQuote(allocator, target_value) catch |err| {
                log.warn("failed to quote record target value: {}", .{err});
                return null;
            };
            defer allocator.free(qtarget);
            if (!appendBridgeCommandChunk(&cmd, allocator, qtarget, "failed to append record command target value")) return null;
        }
    }
    if ((action == .start or action == .toggle) and title.len > 0) {
        const qtitle = shellQuote(allocator, title) catch |err| {
            log.warn("failed to quote record title: {}", .{err});
            return null;
        };
        defer allocator.free(qtitle);
        if (!appendBridgeCommandChunk(&cmd, allocator, " --title ", "failed to append record command title flag")) return null;
        if (!appendBridgeCommandChunk(&cmd, allocator, qtitle, "failed to append record command title")) return null;
    }
    if ((action == .start or action == .toggle)) {
        if (idle_time_limit) |limit| {
            if (std.math.isFinite(limit) and limit > 0) {
                var num_buf: [32]u8 = undefined;
                const formatted = std.fmt.bufPrint(&num_buf, "{d:.3}", .{limit}) catch return null;
                if (!appendBridgeCommandChunk(&cmd, allocator, " --idle-time-limit ", "failed to append record command idle flag")) return null;
                if (!appendBridgeCommandChunk(&cmd, allocator, formatted, "failed to append record command idle value")) return null;
            }
        }
    }
    if ((action == .start or action == .toggle) and capture_input) {
        if (!appendBridgeCommandChunk(&cmd, allocator, " --capture-input", "failed to append record command capture flag")) return null;
    }
    return cmd.toOwnedSlice(allocator) catch |err| {
        log.warn("failed to finalize API bridge record command: {}", .{err});
        return null;
    };
}

pub export fn hexe_record_start(L: ?*LuaState) callconv(.c) c_int {
    const lua: *Lua = @ptrCast(L);
    const cmd = buildRecordCommand(lua, .start) orelse {
        _ = lua.pushString("record.start: expected opts table with scope='pod' or 'mux'");
        lua.raiseError();
    };
    defer std.heap.page_allocator.free(cmd);
    _ = lua.pushString(cmd);
    return 1;
}

pub export fn hexe_record_stop(L: ?*LuaState) callconv(.c) c_int {
    const lua: *Lua = @ptrCast(L);
    const cmd = buildRecordCommand(lua, .stop) orelse {
        _ = lua.pushString("record.stop: expected opts table with scope='pod' or 'mux'");
        lua.raiseError();
    };
    defer std.heap.page_allocator.free(cmd);
    _ = lua.pushString(cmd);
    return 1;
}

pub export fn hexe_record_toggle(L: ?*LuaState) callconv(.c) c_int {
    const lua: *Lua = @ptrCast(L);
    const cmd = buildRecordCommand(lua, .toggle) orelse {
        _ = lua.pushString("record.toggle: expected opts table with scope='pod' or 'mux'");
        lua.raiseError();
    };
    defer std.heap.page_allocator.free(cmd);
    _ = lua.pushString(cmd);
    return 1;
}

pub export fn hexe_record_status(L: ?*LuaState) callconv(.c) c_int {
    const lua: *Lua = @ptrCast(L);

    var scope_raw: []const u8 = "pod";
    if (lua.typeOf(1) == .table) {
        _ = lua.getField(1, "scope");
        if (lua.typeOf(-1) == .string) {
            scope_raw = lua.toString(-1) catch "pod";
        }
        lua.pop(1);
    }
    const scope_enum = rec_state.parseScope(scope_raw) orelse .pod;
    const scope = @tagName(scope_enum);

    const allocator = std.heap.page_allocator;
    const state_path = rec_state.statePath(allocator, scope_enum) catch {
        return pushInactiveStatus(lua, scope);
    };
    defer allocator.free(state_path);

    const st_opt = rec_state.load(allocator, state_path) catch {
        return pushInactiveStatus(lua, scope);
    };
    if (st_opt == null) {
        return pushInactiveStatus(lua, scope);
    }
    const st = st_opt.?;
    defer st.deinit(allocator);

    const active = rec_state.isRecorderAlive(allocator, st.pid, st.start_tick);
    if (!active) {
        compat.deleteFile(state_path) catch |err| {
            if (err != error.FileNotFound) log.warn("record.status: failed to delete stale state file '{s}': {}", .{ state_path, err });
        };
    }

    lua.createTable(0, 7);
    lua.pushBoolean(active);
    lua.setField(-2, "active");
    _ = lua.pushString(scope);
    lua.setField(-2, "scope");
    if (active) {
        lua.pushInteger(st.pid);
        lua.setField(-2, "pid");
        if (st.out.len > 0) {
            _ = lua.pushString(st.out);
            lua.setField(-2, "out");
        }
        if (st.uuid.len > 0) {
            _ = lua.pushString(st.uuid);
            lua.setField(-2, "uuid");
        }
        if (st.name.len > 0) {
            _ = lua.pushString(st.name);
            lua.setField(-2, "name");
        }
        if (st.started_ms > 0) {
            lua.pushInteger(st.started_ms);
            lua.setField(-2, "started_ms");
        }
    }
    return 1;
}

fn pushInactiveStatus(lua: *Lua, scope: []const u8) c_int {
    lua.createTable(0, 2);
    lua.pushBoolean(false);
    lua.setField(-2, "active");
    _ = lua.pushString(scope);
    lua.setField(-2, "scope");
    return 1;
}

test "api_bridge_record builds mux and pod commands and reads shared state" {
    const allocator = std.testing.allocator;
    var lua = try Lua.init(allocator);
    defer lua.deinit();

    lua.pushFunction(hexe_record_start);
    lua.setGlobal("rec_start");
    lua.pushFunction(hexe_record_status);
    lua.setGlobal("rec_status");

    const script =
        \\mux_cmd = rec_start({ scope = "mux", name = "work", title = "demo", idle_time_limit = 2.0, capture_input = true })
        \\pod_cmd = rec_start({ scope = "pod", uuid = "0123456789abcdef0123456789abcdef" })
    ;
    try lua.loadString(script);
    try lua.protectedCall(.{ .args = 0, .results = 0 });

    _ = lua.getGlobal("mux_cmd");
    const mux_cmd = try lua.toString(-1);
    try std.testing.expect(std.mem.indexOf(u8, mux_cmd, "--scope mux") != null);
    try std.testing.expect(std.mem.indexOf(u8, mux_cmd, "--out '/tmp/hexe-mux.cast'") != null);
    try std.testing.expect(std.mem.indexOf(u8, mux_cmd, "--name 'work'") != null);
    try std.testing.expect(std.mem.indexOf(u8, mux_cmd, "--title 'demo'") != null);
    try std.testing.expect(std.mem.indexOf(u8, mux_cmd, "--idle-time-limit 2.000") != null);
    try std.testing.expect(std.mem.indexOf(u8, mux_cmd, "--capture-input") != null);
    lua.pop(1);

    _ = lua.getGlobal("pod_cmd");
    const pod_cmd = try lua.toString(-1);
    try std.testing.expect(std.mem.indexOf(u8, pod_cmd, "--scope pod") != null);
    try std.testing.expect(std.mem.indexOf(u8, pod_cmd, "--out '/tmp/hexe-pod.cast'") != null);
    try std.testing.expect(std.mem.indexOf(u8, pod_cmd, "--uuid '0123456789abcdef0123456789abcdef'") != null);
    lua.pop(1);
}
