const std = @import("std");
const log = std.log.scoped(.session_model);

pub const SessionSplitDir = enum {
    horizontal,
    vertical,
};

/// Canonical split-direction rule shared by every parser (Lua config, session
/// snapshot JSON, layout templates, terminal apply). Accepts both the short
/// ("v"/"h") and long ("vertical"/"horizontal") forms; anything else — including
/// malformed input — is horizontal. Previously each site rolled its own check
/// and they disagreed (some defaulted to vertical and rejected the short form,
/// so `dir="h"` decoded as vertical in snapshot JSON), flipping a layout's
/// orientation depending on which component parsed it.
pub fn isVerticalSplitDir(s: []const u8) bool {
    return std.mem.eql(u8, s, "v") or std.mem.eql(u8, s, "vertical");
}

test "isVerticalSplitDir accepts short and long forms with a horizontal default" {
    try std.testing.expect(isVerticalSplitDir("v"));
    try std.testing.expect(isVerticalSplitDir("vertical"));
    try std.testing.expect(!isVerticalSplitDir("h"));
    try std.testing.expect(!isVerticalSplitDir("horizontal"));
    try std.testing.expect(!isVerticalSplitDir("")); // malformed -> horizontal
    try std.testing.expect(!isVerticalSplitDir("nonsense"));
}

pub const SessionPaneKind = enum {
    split,
    float,
};

pub const SessionLayoutNode = union(enum) {
    pane: [32]u8,
    split: Split,

    pub const Split = struct {
        dir: SessionSplitDir,
        ratio: f32,
        first: *SessionLayoutNode,
        second: *SessionLayoutNode,
    };

    pub fn deinit(self: *SessionLayoutNode, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .pane => {},
            .split => |*split| {
                split.first.deinit(allocator);
                allocator.destroy(split.first);
                split.second.deinit(allocator);
                allocator.destroy(split.second);
            },
        }
    }

    pub fn clone(self: *const SessionLayoutNode, allocator: std.mem.Allocator) !*SessionLayoutNode {
        const node = try allocator.create(SessionLayoutNode);
        errdefer allocator.destroy(node);

        switch (self.*) {
            .pane => |uuid| node.* = .{ .pane = uuid },
            .split => |split| {
                const first = try split.first.clone(allocator);
                errdefer {
                    first.deinit(allocator);
                    allocator.destroy(first);
                }
                const second = try split.second.clone(allocator);
                errdefer {
                    second.deinit(allocator);
                    allocator.destroy(second);
                }
                node.* = .{
                    .split = .{
                        .dir = split.dir,
                        .ratio = split.ratio,
                        .first = first,
                        .second = second,
                    },
                };
            },
        }

        return node;
    }
};

pub fn layoutNodeToJson(allocator: std.mem.Allocator, node: ?*const SessionLayoutNode) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    const writer = &aw.writer;
    if (node) |root| {
        try serializeLayoutNode(writer, root);
    } else {
        try writer.writeAll("null");
    }
    return aw.toOwnedSlice();
}

pub fn layoutNodeFromJson(allocator: std.mem.Allocator, json: []const u8) !?*SessionLayoutNode {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    defer parsed.deinit();

    return switch (parsed.value) {
        .null => null,
        else => try parseCanonicalLayoutNode(allocator, parsed.value),
    };
}

fn uuidsEqual(a: [32]u8, b: [32]u8) bool {
    return std.mem.eql(u8, a[0..], b[0..]);
}

pub fn layoutContainsPaneUuid(node: *const SessionLayoutNode, pane_uuid: [32]u8) bool {
    return switch (node.*) {
        .pane => |uuid| uuidsEqual(uuid, pane_uuid),
        .split => |split| layoutContainsPaneUuid(split.first, pane_uuid) or layoutContainsPaneUuid(split.second, pane_uuid),
    };
}

pub fn splitPaneInLayout(
    allocator: std.mem.Allocator,
    node: *SessionLayoutNode,
    source_pane_uuid: [32]u8,
    new_pane_uuid: [32]u8,
    dir: SessionSplitDir,
) !bool {
    switch (node.*) {
        .pane => |uuid| {
            if (!uuidsEqual(uuid, source_pane_uuid)) return false;

            const first = try allocator.create(SessionLayoutNode);
            errdefer allocator.destroy(first);
            first.* = .{ .pane = uuid };

            const second = try allocator.create(SessionLayoutNode);
            errdefer allocator.destroy(second);
            second.* = .{ .pane = new_pane_uuid };

            node.* = .{
                .split = .{
                    .dir = dir,
                    .ratio = 0.5,
                    .first = first,
                    .second = second,
                },
            };
            return true;
        },
        .split => |*split| {
            if (try splitPaneInLayout(allocator, split.first, source_pane_uuid, new_pane_uuid, dir)) return true;
            return try splitPaneInLayout(allocator, split.second, source_pane_uuid, new_pane_uuid, dir);
        },
    }
}

pub fn replacePaneUuidInLayout(
    node: *SessionLayoutNode,
    old_pane_uuid: [32]u8,
    new_pane_uuid: [32]u8,
) bool {
    switch (node.*) {
        .pane => |*uuid| {
            if (!uuidsEqual(uuid.*, old_pane_uuid)) return false;
            uuid.* = new_pane_uuid;
            return true;
        },
        .split => |*split| {
            if (replacePaneUuidInLayout(split.first, old_pane_uuid, new_pane_uuid)) return true;
            return replacePaneUuidInLayout(split.second, old_pane_uuid, new_pane_uuid);
        },
    }
}

const RemoveCloneResult = struct {
    found: bool,
    node: ?*SessionLayoutNode,
};

fn freeLayoutClone(allocator: std.mem.Allocator, node: ?*SessionLayoutNode) void {
    if (node) |root| {
        root.deinit(allocator);
        allocator.destroy(root);
    }
}

fn cloneWithoutPane(
    allocator: std.mem.Allocator,
    node: *const SessionLayoutNode,
    pane_uuid: [32]u8,
) !RemoveCloneResult {
    switch (node.*) {
        .pane => |uuid| {
            if (uuidsEqual(uuid, pane_uuid)) {
                return .{ .found = true, .node = null };
            }
            return .{ .found = false, .node = try node.clone(allocator) };
        },
        .split => |split| {
            const first = try cloneWithoutPane(allocator, split.first, pane_uuid);
            errdefer freeLayoutClone(allocator, first.node);

            const second = try cloneWithoutPane(allocator, split.second, pane_uuid);
            errdefer freeLayoutClone(allocator, second.node);

            if (first.node == null and second.node == null) {
                return .{ .found = first.found or second.found, .node = null };
            }
            if (first.node == null) {
                return .{ .found = first.found or second.found, .node = second.node };
            }
            if (second.node == null) {
                return .{ .found = first.found or second.found, .node = first.node };
            }

            const out = try allocator.create(SessionLayoutNode);
            errdefer allocator.destroy(out);
            out.* = .{
                .split = .{
                    .dir = split.dir,
                    .ratio = split.ratio,
                    .first = first.node.?,
                    .second = second.node.?,
                },
            };
            return .{ .found = first.found or second.found, .node = out };
        },
    }
}

pub fn removePaneFromLayout(
    allocator: std.mem.Allocator,
    root: *?*SessionLayoutNode,
    pane_uuid: [32]u8,
) !bool {
    const current = root.* orelse return false;
    const result = try cloneWithoutPane(allocator, current, pane_uuid);

    if (!result.found) {
        freeLayoutClone(allocator, result.node);
        return false;
    }

    current.deinit(allocator);
    allocator.destroy(current);
    root.* = result.node;
    return true;
}

pub fn setSplitRatioByAnchors(
    node: *SessionLayoutNode,
    first_anchor_uuid: [32]u8,
    second_anchor_uuid: [32]u8,
    target_ratio: f32,
) bool {
    switch (node.*) {
        .pane => return false,
        .split => |*split| {
            if (setSplitRatioByAnchors(split.first, first_anchor_uuid, second_anchor_uuid, target_ratio)) return true;
            if (setSplitRatioByAnchors(split.second, first_anchor_uuid, second_anchor_uuid, target_ratio)) return true;

            const first_has_first = layoutContainsPaneUuid(split.first, first_anchor_uuid);
            const first_has_second = layoutContainsPaneUuid(split.first, second_anchor_uuid);
            const second_has_first = layoutContainsPaneUuid(split.second, first_anchor_uuid);
            const second_has_second = layoutContainsPaneUuid(split.second, second_anchor_uuid);

            if (!((first_has_first and second_has_second) or (first_has_second and second_has_first))) {
                return false;
            }

            var ratio = target_ratio;
            if (ratio < 0.1) ratio = 0.1;
            if (ratio > 0.9) ratio = 0.9;
            split.ratio = ratio;
            return true;
        },
    }
}

pub const SessionTabFocusKind = enum {
    split,
    float,
};

pub const SessionTab = struct {
    uuid: [32]u8,
    name: []u8,
    root: ?*SessionLayoutNode = null,
    focused_pane_uuid: ?[32]u8 = null,
    focused_float_uuid: ?[32]u8 = null,
    last_focus_kind: ?SessionTabFocusKind = null,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *SessionTab) void {
        if (self.root) |root| {
            root.deinit(self.allocator);
            self.allocator.destroy(root);
        }
        self.allocator.free(self.name);
    }

    pub fn clone(self: *const SessionTab, allocator: std.mem.Allocator) !SessionTab {
        return .{
            .uuid = self.uuid,
            .name = try allocator.dupe(u8, self.name),
            .root = if (self.root) |root| try root.clone(allocator) else null,
            .focused_pane_uuid = self.focused_pane_uuid,
            .focused_float_uuid = self.focused_float_uuid,
            .last_focus_kind = self.last_focus_kind,
            .allocator = allocator,
        };
    }
};

pub const SessionPane = struct {
    uuid: [32]u8,
    kind: SessionPaneKind,
    parent_tab: ?usize = null,
    sticky: bool = false,
    is_pwd: bool = false,
    float_key: u8 = 0,
};

pub const SessionFloat = struct {
    pane_uuid: [32]u8,
    parent_tab: ?usize = null,
    visible: bool = true,
    tab_visible: u64 = 0,
    sticky: bool = false,
    is_pwd: bool = false,
    float_key: u8 = 0,
    width_pct: u8 = 60,
    height_pct: u8 = 60,
    pos_x_pct: u8 = 50,
    pos_y_pct: u8 = 50,
    pad_x: u8 = 1,
    pad_y: u8 = 0,

    /// The float this one belongs under, if it is a sub-float.
    ///
    /// A family is a parent and its children: one rectangle, one toggle key,
    /// one member on screen at a time. Floats are stored flat, so a parent
    /// pointer is the entire hierarchy — there is no separate tree to keep in
    /// step with this list.
    ///
    /// Null for a top-level float, which is every float that existed before
    /// sub-floats, so an older snapshot loads as a session of lone parents.
    parent_float: ?[32]u8 = null,

    /// Which chip this member is: the parent is 0, children count up from 1.
    ///
    /// Stored rather than derived from position, because the numbers are
    /// STABLE: closing `<2>` leaves that chip empty and never renumbers `<3>`
    /// under the user's fingers. A new child takes the lowest number no live
    /// member holds, so the gap is reused rather than leaked for ever.
    family_index: u8 = 0,
};

/// Whether `float_state` is a sub-float rather than a top-level one.
pub fn isSubFloat(float_state: SessionFloat) bool {
    return float_state.parent_float != null;
}

/// The uuid that identifies the family `float_state` belongs to.
///
/// Its parent's uuid for a child, its own for a parent — so one comparison
/// groups a family without caring which member is in hand.
pub fn familyRoot(float_state: SessionFloat) [32]u8 {
    return float_state.parent_float orelse float_state.pane_uuid;
}

/// The lowest family number no float in `floats` already holds for `root`.
///
/// Walks for a gap rather than taking `count + 1`: numbers are stable, so after
/// `<2>` closes the next child should fill 2 instead of becoming 4 and leaving a
/// hole nothing can ever occupy.
pub fn nextFamilyIndex(floats: []const SessionFloat, root: [32]u8) u8 {
    var candidate: u8 = 1;
    while (candidate < 255) : (candidate += 1) {
        var taken = false;
        for (floats) |f| {
            if (!std.mem.eql(u8, &familyRoot(f), &root)) continue;
            if (f.family_index == candidate) {
                taken = true;
                break;
            }
        }
        if (!taken) return candidate;
    }
    return 255;
}

/// Shift a per-tab-index visibility bitmask when a tab is inserted at `index`.
/// Bits at or above `index` move up one; the new tab starts hidden.
pub fn shiftTabVisibleForInsert(mask: u64, index: usize) u64 {
    if (index >= 64) return mask;
    const shift: u6 = @intCast(index);
    const low_mask: u64 = (@as(u64, 1) << shift) - 1;
    const low = mask & low_mask;
    const high = (mask & ~low_mask) << 1;
    return low | high;
}

/// Shift a per-tab-index visibility bitmask when the tab at `index` is removed.
/// Its bit is dropped and everything above it moves down one.
pub fn shiftTabVisibleForRemove(mask: u64, index: usize) u64 {
    if (index >= 64) return mask;
    const shift: u6 = @intCast(index);
    const low_mask: u64 = (@as(u64, 1) << shift) - 1;
    const low = mask & low_mask;
    const high = (mask >> shift) >> 1 << shift;
    return low | high;
}

pub fn remapTabIndexForMove(index: usize, from_idx: usize, to_idx: usize) usize {
    if (from_idx == to_idx) return index;
    if (index == from_idx) return to_idx;
    if (from_idx < to_idx) {
        if (index > from_idx and index <= to_idx) return index - 1;
    } else {
        if (index >= to_idx and index < from_idx) return index + 1;
    }
    return index;
}

pub fn remapTabVisibleForMove(mask: u64, from_idx: usize, to_idx: usize) u64 {
    if (from_idx == to_idx) return mask;
    const moved_bit: u64 = if (from_idx < 64) (mask >> @intCast(from_idx)) & 1 else 0;
    const without = shiftTabVisibleForRemove(mask, from_idx);
    const with_gap = shiftTabVisibleForInsert(without, to_idx);
    if (to_idx >= 64) return with_gap;
    return with_gap | (moved_bit << @intCast(to_idx));
}

pub const SessionSnapshot = struct {
    allocator: std.mem.Allocator,
    uuid: [32]u8,
    session_name: []u8,
    base_root: ?[]u8 = null,
    tab_counter: usize,
    active_tab: usize,
    active_float_uuid: ?[32]u8 = null,
    focused_pane_uuid: ?[32]u8 = null,
    tabs: std.ArrayList(SessionTab),
    panes: std.AutoHashMap([32]u8, SessionPane),
    floats: std.ArrayList(SessionFloat),

    pub fn initMinimal(allocator: std.mem.Allocator, uuid: [32]u8, session_name: []const u8) !SessionSnapshot {
        return .{
            .allocator = allocator,
            .uuid = uuid,
            .session_name = try allocator.dupe(u8, session_name),
            .tab_counter = 0,
            .active_tab = 0,
            .tabs = .empty,
            .panes = std.AutoHashMap([32]u8, SessionPane).init(allocator),
            .floats = .empty,
        };
    }

    pub fn deinit(self: *SessionSnapshot) void {
        for (self.tabs.items) |*tab| tab.deinit();
        self.tabs.deinit(self.allocator);
        self.panes.deinit();
        self.floats.deinit(self.allocator);
        if (self.base_root) |root| self.allocator.free(root);
        self.allocator.free(self.session_name);
    }

    pub fn clone(self: *const SessionSnapshot, allocator: std.mem.Allocator) !SessionSnapshot {
        var tabs: std.ArrayList(SessionTab) = .empty;
        errdefer {
            for (tabs.items) |*tab| tab.deinit();
            tabs.deinit(allocator);
        }
        for (self.tabs.items) |tab| {
            try tabs.append(allocator, try tab.clone(allocator));
        }

        var panes = std.AutoHashMap([32]u8, SessionPane).init(allocator);
        errdefer panes.deinit();
        var pane_iter = self.panes.iterator();
        while (pane_iter.next()) |entry| {
            try panes.put(entry.key_ptr.*, entry.value_ptr.*);
        }

        var floats: std.ArrayList(SessionFloat) = .empty;
        errdefer floats.deinit(allocator);
        try floats.appendSlice(allocator, self.floats.items);

        return .{
            .allocator = allocator,
            .uuid = self.uuid,
            .session_name = try allocator.dupe(u8, self.session_name),
            .base_root = if (self.base_root) |root| try allocator.dupe(u8, root) else null,
            .tab_counter = self.tab_counter,
            .active_tab = self.active_tab,
            .active_float_uuid = self.active_float_uuid,
            .focused_pane_uuid = self.focused_pane_uuid,
            .tabs = tabs,
            .panes = panes,
            .floats = floats,
        };
    }

    pub fn fromJson(allocator: std.mem.Allocator, json: []const u8) !SessionSnapshot {
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
        defer parsed.deinit();

        const root = switch (parsed.value) {
            .object => |obj| obj,
            else => return error.InvalidStateJson,
        };

        if (root.get("panes") != null) {
            return fromCanonicalRoot(allocator, root);
        }
        return fromMuxRoot(allocator, root);
    }

    pub fn toJson(self: *const SessionSnapshot, allocator: std.mem.Allocator) ![]u8 {
        var aw: std.Io.Writer.Allocating = .init(allocator);
        errdefer aw.deinit();
        const writer = &aw.writer;

        try writer.writeAll("{");
        try writer.writeAll("\"version\":1,");
        try writer.writeAll("\"uuid\":");
        try writeJsonString(writer, self.uuid[0..]);
        try writer.writeAll(",\"session_name\":");
        try writeJsonString(writer, self.session_name);
        try writer.writeAll(",\"base_root\":");
        if (self.base_root) |root| {
            try writeJsonString(writer, root);
        } else {
            try writer.writeAll("null");
        }
        try writer.print(",\"tab_counter\":{d}", .{self.tab_counter});
        try writer.print(",\"active_tab\":{d}", .{self.active_tab});
        try writer.writeAll(",\"active_float_uuid\":");
        if (self.active_float_uuid) |uuid| {
            try writeJsonString(writer, uuid[0..]);
        } else {
            try writer.writeAll("null");
        }
        try writer.writeAll(",\"focused_pane_uuid\":");
        if (self.focused_pane_uuid) |uuid| {
            try writeJsonString(writer, uuid[0..]);
        } else {
            try writer.writeAll("null");
        }

        try writer.writeAll(",\"tabs\":[");
        for (self.tabs.items, 0..) |tab, i| {
            if (i > 0) try writer.writeAll(",");
            try writer.writeAll("{\"uuid\":");
            try writeJsonString(writer, tab.uuid[0..]);
            try writer.writeAll(",\"name\":");
            try writeJsonString(writer, tab.name);
            try writer.writeAll(",\"focused_pane_uuid\":");
            if (tab.focused_pane_uuid) |uuid| {
                try writeJsonString(writer, uuid[0..]);
            } else {
                try writer.writeAll("null");
            }
            try writer.writeAll(",\"focused_float_uuid\":");
            if (tab.focused_float_uuid) |uuid| {
                try writeJsonString(writer, uuid[0..]);
            } else {
                try writer.writeAll("null");
            }
            try writer.writeAll(",\"last_focus_kind\":");
            if (tab.last_focus_kind) |kind| {
                try writeJsonString(writer, @tagName(kind));
            } else {
                try writer.writeAll("null");
            }
            try writer.writeAll(",\"root\":");
            if (tab.root) |root| {
                try serializeLayoutNode(writer, root);
            } else {
                try writer.writeAll("null");
            }
            try writer.writeAll("}");
        }
        try writer.writeAll("]");

        try writer.writeAll(",\"panes\":[");
        var pane_iter = self.panes.iterator();
        var pane_index: usize = 0;
        while (pane_iter.next()) |entry| {
            if (pane_index > 0) try writer.writeAll(",");
            pane_index += 1;
            const pane = entry.value_ptr.*;
            try writer.writeAll("{\"uuid\":");
            try writeJsonString(writer, pane.uuid[0..]);
            try writer.writeAll(",\"kind\":");
            try writeJsonString(writer, @tagName(pane.kind));
            try writer.writeAll(",\"parent_tab\":");
            if (pane.parent_tab) |parent_tab| {
                try writer.print("{d}", .{parent_tab});
            } else {
                try writer.writeAll("null");
            }
            try writer.print(",\"sticky\":{}", .{pane.sticky});
            try writer.print(",\"is_pwd\":{}", .{pane.is_pwd});
            try writer.print(",\"float_key\":{d}", .{pane.float_key});
            try writer.writeAll("}");
        }
        try writer.writeAll("]");

        try writer.writeAll(",\"floats\":[");
        for (self.floats.items, 0..) |float_state, i| {
            if (i > 0) try writer.writeAll(",");
            try writer.writeAll("{\"pane_uuid\":");
            try writeJsonString(writer, float_state.pane_uuid[0..]);
            try writer.writeAll(",\"parent_tab\":");
            if (float_state.parent_tab) |parent_tab| {
                try writer.print("{d}", .{parent_tab});
            } else {
                try writer.writeAll("null");
            }
            try writer.print(",\"visible\":{}", .{float_state.visible});
            try writer.print(",\"tab_visible\":{d}", .{float_state.tab_visible});
            try writer.print(",\"sticky\":{}", .{float_state.sticky});
            try writer.print(",\"is_pwd\":{}", .{float_state.is_pwd});
            try writer.print(",\"float_key\":{d}", .{float_state.float_key});
            try writer.print(",\"width_pct\":{d}", .{float_state.width_pct});
            try writer.print(",\"height_pct\":{d}", .{float_state.height_pct});
            try writer.print(",\"pos_x_pct\":{d}", .{float_state.pos_x_pct});
            try writer.print(",\"pos_y_pct\":{d}", .{float_state.pos_y_pct});
            try writer.print(",\"pad_x\":{d}", .{float_state.pad_x});
            try writer.print(",\"pad_y\":{d}", .{float_state.pad_y});
            if (float_state.parent_float) |parent| {
                try writer.writeAll(",\"parent_float\":\"");
                try writer.writeAll(parent[0..]);
                try writer.writeAll("\"");
            }
            try writer.print(",\"family_index\":{d}", .{float_state.family_index});
            try writer.writeAll("}");
        }
        try writer.writeAll("]");

        try writer.writeAll("}");
        return aw.toOwnedSlice();
    }

    pub fn fromMuxJson(allocator: std.mem.Allocator, mux_state_json: []const u8) !SessionSnapshot {
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, mux_state_json, .{});
        defer parsed.deinit();

        const root = switch (parsed.value) {
            .object => |obj| obj,
            else => return error.InvalidStateJson,
        };

        return fromMuxRoot(allocator, root);
    }
};

fn fromMuxRoot(allocator: std.mem.Allocator, root: std.json.ObjectMap) !SessionSnapshot {
    const uuid_str = stringField(root, "uuid") orelse return error.InvalidStateJson;
    const session_name = stringField(root, "session_name") orelse return error.InvalidStateJson;
    const tabs_val = root.get("tabs") orelse return error.InvalidStateJson;
    const floats_val = root.get("floats") orelse return error.InvalidStateJson;

    var snapshot = try SessionSnapshot.initMinimal(allocator, try parseUuid(uuid_str), session_name);
    errdefer snapshot.deinit();

    if (stringField(root, "base_root")) |base_root| {
        snapshot.base_root = try allocator.dupe(u8, base_root);
    }
    snapshot.tab_counter = intField(root, "tab_counter") orelse 0;
    snapshot.active_tab = intField(root, "active_tab") orelse 0;

    const tabs = switch (tabs_val) {
        .array => |arr| arr,
        else => return error.InvalidStateJson,
    };
    const floats = switch (floats_val) {
        .array => |arr| arr,
        else => return error.InvalidStateJson,
    };

    for (tabs.items, 0..) |tab_val, tab_idx| {
        const tab_obj = switch (tab_val) {
            .object => |obj| obj,
            else => return error.InvalidStateJson,
        };

        var id_to_uuid = std.AutoHashMap(u16, [32]u8).init(allocator);
        defer id_to_uuid.deinit();

        const splits_val = tab_obj.get("splits") orelse return error.InvalidStateJson;
        const splits = switch (splits_val) {
            .array => |arr| arr,
            else => return error.InvalidStateJson,
        };
        for (splits.items) |split_val| {
            const split_obj = switch (split_val) {
                .object => |obj| obj,
                else => return error.InvalidStateJson,
            };

            const pane_uuid = try parseUuid(stringField(split_obj, "uuid") orelse return error.InvalidStateJson);
            const split_id: u16 = @intCast(intField(split_obj, "id") orelse return error.InvalidStateJson);
            try id_to_uuid.put(split_id, pane_uuid);
            try snapshot.panes.put(pane_uuid, .{
                .uuid = pane_uuid,
                .kind = .split,
                .parent_tab = tab_idx,
            });
        }

        const tab_uuid = try parseUuid(stringField(tab_obj, "uuid") orelse return error.InvalidStateJson);
        var tab = SessionTab{
            .uuid = tab_uuid,
            .name = try allocator.dupe(u8, stringField(tab_obj, "name") orelse return error.InvalidStateJson),
            .allocator = allocator,
        };
        errdefer tab.deinit();

        if (intField(tab_obj, "focused_split_id")) |focused_split_id| {
            tab.focused_pane_uuid = id_to_uuid.get(@intCast(focused_split_id));
        }

        if (tab_obj.get("tree")) |tree_val| {
            if (tree_val != .null) {
                tab.root = try parseLegacyLayoutNode(allocator, tree_val, &id_to_uuid);
            }
        }

        try snapshot.tabs.append(allocator, tab);
    }

    for (floats.items, 0..) |float_val, float_idx| {
        const float_obj = switch (float_val) {
            .object => |obj| obj,
            else => return error.InvalidStateJson,
        };

        const pane_uuid = try parseUuid(stringField(float_obj, "uuid") orelse return error.InvalidStateJson);
        const parent_tab_int = intField(float_obj, "parent_tab");
        const float_state = SessionFloat{
            .pane_uuid = pane_uuid,
            .parent_tab = if (parent_tab_int) |idx| @intCast(idx) else null,
            .visible = boolField(float_obj, "visible") orelse true,
            .tab_visible = u64Field(float_obj, "tab_visible") orelse 0,
            .sticky = boolField(float_obj, "sticky") orelse false,
            .is_pwd = boolField(float_obj, "is_pwd") orelse false,
            .float_key = if (intField(float_obj, "float_key")) |key| @intCast(key) else 0,
            .width_pct = if (intField(float_obj, "float_width_pct")) |v| @intCast(v) else 60,
            .height_pct = if (intField(float_obj, "float_height_pct")) |v| @intCast(v) else 60,
            .pos_x_pct = if (intField(float_obj, "float_pos_x_pct")) |v| @intCast(v) else 50,
            .pos_y_pct = if (intField(float_obj, "float_pos_y_pct")) |v| @intCast(v) else 50,
            .pad_x = if (intField(float_obj, "float_pad_x")) |v| @intCast(v) else 1,
            .pad_y = if (intField(float_obj, "float_pad_y")) |v| @intCast(v) else 0,
            // Absent in a snapshot written before sub-floats, which then loads
            // as a session of top-level floats rather than failing to load.
            .parent_float = if (stringField(float_obj, "parent_float")) |hex|
                parseUuid(hex) catch null
            else
                null,
            .family_index = if (intField(float_obj, "family_index")) |v| @intCast(v) else 0,
        };

        try snapshot.floats.append(allocator, float_state);
        try snapshot.panes.put(pane_uuid, .{
            .uuid = pane_uuid,
            .kind = .float,
            .parent_tab = float_state.parent_tab,
            .sticky = float_state.sticky,
            .is_pwd = float_state.is_pwd,
            .float_key = float_state.float_key,
        });

        if (intField(root, "active_floating")) |active_float_idx| {
            if (@as(usize, @intCast(active_float_idx)) == float_idx) {
                snapshot.active_float_uuid = pane_uuid;
            }
        }
    }

    if (snapshot.active_tab >= snapshot.tabs.items.len and snapshot.tabs.items.len > 0) {
        snapshot.active_tab = 0;
    }

    if (snapshot.active_float_uuid) |active_float_uuid| {
        snapshot.focused_pane_uuid = active_float_uuid;
    } else if (snapshot.tabs.items.len > 0) {
        snapshot.focused_pane_uuid = snapshot.tabs.items[snapshot.active_tab].focused_pane_uuid;
    }

    return snapshot;
}

fn fromCanonicalRoot(allocator: std.mem.Allocator, root: std.json.ObjectMap) !SessionSnapshot {
    const uuid_str = stringField(root, "uuid") orelse return error.InvalidStateJson;
    const session_name = stringField(root, "session_name") orelse return error.InvalidStateJson;
    const tabs_val = root.get("tabs") orelse return error.InvalidStateJson;
    const panes_val = root.get("panes") orelse return error.InvalidStateJson;
    const floats_val = root.get("floats") orelse return error.InvalidStateJson;

    var snapshot = try SessionSnapshot.initMinimal(allocator, try parseUuid(uuid_str), session_name);
    errdefer snapshot.deinit();

    if (stringField(root, "base_root")) |base_root| {
        snapshot.base_root = try allocator.dupe(u8, base_root);
    }
    snapshot.tab_counter = intField(root, "tab_counter") orelse 0;
    snapshot.active_tab = intField(root, "active_tab") orelse 0;
    snapshot.active_float_uuid = if (nullableUuidField(root, "active_float_uuid")) |uuid| uuid else null;
    snapshot.focused_pane_uuid = if (nullableUuidField(root, "focused_pane_uuid")) |uuid| uuid else null;

    const tabs = switch (tabs_val) {
        .array => |arr| arr,
        else => return error.InvalidStateJson,
    };
    for (tabs.items) |tab_val| {
        const tab_obj = switch (tab_val) {
            .object => |obj| obj,
            else => return error.InvalidStateJson,
        };
        const parsed_focus_kind: ?SessionTabFocusKind = blk: {
            const ks = stringField(tab_obj, "last_focus_kind") orelse break :blk null;
            if (std.mem.eql(u8, ks, "float")) break :blk .float;
            if (std.mem.eql(u8, ks, "split")) break :blk .split;
            break :blk null;
        };
        var tab = SessionTab{
            .uuid = try parseUuid(stringField(tab_obj, "uuid") orelse return error.InvalidStateJson),
            .name = try allocator.dupe(u8, stringField(tab_obj, "name") orelse return error.InvalidStateJson),
            .focused_pane_uuid = if (nullableUuidField(tab_obj, "focused_pane_uuid")) |uuid| uuid else null,
            .focused_float_uuid = if (nullableUuidField(tab_obj, "focused_float_uuid")) |uuid| uuid else null,
            .last_focus_kind = parsed_focus_kind,
            .allocator = allocator,
        };
        errdefer tab.deinit();
        if (tab_obj.get("root")) |root_val| {
            if (root_val != .null) {
                tab.root = try parseCanonicalLayoutNode(allocator, root_val);
            }
        }
        try snapshot.tabs.append(allocator, tab);
    }

    const panes = switch (panes_val) {
        .array => |arr| arr,
        else => return error.InvalidStateJson,
    };
    for (panes.items) |pane_val| {
        const pane_obj = switch (pane_val) {
            .object => |obj| obj,
            else => return error.InvalidStateJson,
        };
        const uuid = try parseUuid(stringField(pane_obj, "uuid") orelse return error.InvalidStateJson);
        const kind_str = stringField(pane_obj, "kind") orelse return error.InvalidStateJson;
        try snapshot.panes.put(uuid, .{
            .uuid = uuid,
            .kind = if (std.mem.eql(u8, kind_str, "float")) .float else .split,
            .parent_tab = intField(pane_obj, "parent_tab"),
            .sticky = boolField(pane_obj, "sticky") orelse false,
            .is_pwd = boolField(pane_obj, "is_pwd") orelse false,
            .float_key = if (intField(pane_obj, "float_key")) |key| @intCast(key) else 0,
        });
    }

    const floats = switch (floats_val) {
        .array => |arr| arr,
        else => return error.InvalidStateJson,
    };
    for (floats.items) |float_val| {
        const float_obj = switch (float_val) {
            .object => |obj| obj,
            else => return error.InvalidStateJson,
        };
        try snapshot.floats.append(allocator, .{
            .pane_uuid = try parseUuid(stringField(float_obj, "pane_uuid") orelse return error.InvalidStateJson),
            .parent_tab = intField(float_obj, "parent_tab"),
            .visible = boolField(float_obj, "visible") orelse true,
            .tab_visible = u64Field(float_obj, "tab_visible") orelse 0,
            .sticky = boolField(float_obj, "sticky") orelse false,
            .is_pwd = boolField(float_obj, "is_pwd") orelse false,
            .float_key = if (intField(float_obj, "float_key")) |key| @intCast(key) else 0,
            .width_pct = if (intField(float_obj, "width_pct")) |v| @intCast(v) else 60,
            .height_pct = if (intField(float_obj, "height_pct")) |v| @intCast(v) else 60,
            .pos_x_pct = if (intField(float_obj, "pos_x_pct")) |v| @intCast(v) else 50,
            .pos_y_pct = if (intField(float_obj, "pos_y_pct")) |v| @intCast(v) else 50,
            .pad_x = if (intField(float_obj, "pad_x")) |v| @intCast(v) else 1,
            .pad_y = if (intField(float_obj, "pad_y")) |v| @intCast(v) else 0,
            // The second of two float parsers in this file. A field added to
            // only one of them round-trips in one direction and silently
            // resets in the other -- which for `parent_float` would turn a
            // sub-float into a second top-level float on reload.
            .parent_float = if (stringField(float_obj, "parent_float")) |hex|
                parseUuid(hex) catch null
            else
                null,
            .family_index = if (intField(float_obj, "family_index")) |v| @intCast(v) else 0,
        });
    }

    if (snapshot.active_tab >= snapshot.tabs.items.len and snapshot.tabs.items.len > 0) {
        snapshot.active_tab = 0;
    }

    if (snapshot.focused_pane_uuid == null) {
        if (snapshot.active_float_uuid) |uuid| {
            snapshot.focused_pane_uuid = uuid;
        } else if (snapshot.tabs.items.len > 0) {
            snapshot.focused_pane_uuid = snapshot.tabs.items[snapshot.active_tab].focused_pane_uuid;
        }
    }

    return snapshot;
}

fn serializeLayoutNode(writer: anytype, node: *const SessionLayoutNode) !void {
    switch (node.*) {
        .pane => |uuid| {
            try writer.writeAll("{\"type\":\"pane\",\"uuid\":");
            try writeJsonString(writer, uuid[0..]);
            try writer.writeAll("}");
        },
        .split => |split| {
            try writer.writeAll("{\"type\":\"split\",\"dir\":");
            try writeJsonString(writer, @tagName(split.dir));
            try writer.print(",\"ratio\":{d},\"first\":", .{split.ratio});
            try serializeLayoutNode(writer, split.first);
            try writer.writeAll(",\"second\":");
            try serializeLayoutNode(writer, split.second);
            try writer.writeAll("}");
        },
    }
}

fn parseLegacyLayoutNode(
    allocator: std.mem.Allocator,
    value: std.json.Value,
    id_to_uuid: *const std.AutoHashMap(u16, [32]u8),
) !*SessionLayoutNode {
    return parseLayoutNode(allocator, value, id_to_uuid, true);
}

fn parseCanonicalLayoutNode(allocator: std.mem.Allocator, value: std.json.Value) !*SessionLayoutNode {
    return parseLayoutNode(allocator, value, null, false);
}

fn parseLayoutNode(
    allocator: std.mem.Allocator,
    value: std.json.Value,
    id_to_uuid: ?*const std.AutoHashMap(u16, [32]u8),
    legacy: bool,
) !*SessionLayoutNode {
    const obj = switch (value) {
        .object => |obj| obj,
        else => return error.InvalidStateJson,
    };

    const node_type = stringField(obj, "type") orelse return error.InvalidStateJson;
    const node = try allocator.create(SessionLayoutNode);
    errdefer allocator.destroy(node);

    if (std.mem.eql(u8, node_type, "pane")) {
        const pane_uuid = if (legacy) blk: {
            const pane_id: u16 = @intCast(intField(obj, "id") orelse return error.InvalidStateJson);
            break :blk (id_to_uuid orelse return error.InvalidStateJson).get(pane_id) orelse return error.InvalidStateJson;
        } else try parseUuid(stringField(obj, "uuid") orelse return error.InvalidStateJson);
        node.* = .{ .pane = pane_uuid };
        return node;
    }

    if (std.mem.eql(u8, node_type, "split")) {
        const dir_str = stringField(obj, "dir") orelse return error.InvalidStateJson;
        const first_val = obj.get("first") orelse return error.InvalidStateJson;
        const second_val = obj.get("second") orelse return error.InvalidStateJson;
        const first = try parseLayoutNode(allocator, first_val, id_to_uuid, legacy);
        errdefer {
            first.deinit(allocator);
            allocator.destroy(first);
        }
        const second = try parseLayoutNode(allocator, second_val, id_to_uuid, legacy);
        errdefer {
            second.deinit(allocator);
            allocator.destroy(second);
        }

        node.* = .{
            .split = .{
                .dir = if (isVerticalSplitDir(dir_str)) .vertical else .horizontal,
                .ratio = floatField(obj, "ratio") orelse 0.5,
                .first = first,
                .second = second,
            },
        };
        return node;
    }

    return error.InvalidStateJson;
}

fn parseUuid(value: []const u8) ![32]u8 {
    if (value.len != 32) return error.InvalidStateJson;
    var out: [32]u8 = undefined;
    @memcpy(&out, value[0..32]);
    return out;
}

fn stringField(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = obj.get(key) orelse return null;
    return switch (value) {
        .string => |s| s,
        else => null,
    };
}

fn nullableUuidField(obj: std.json.ObjectMap, key: []const u8) ?[32]u8 {
    const value = obj.get(key) orelse return null;
    return switch (value) {
        .null => null,
        .string => |s| parseUuid(s) catch |err| {
            log.warn("failed to parse nullable uuid field '{s}': {}", .{ key, err });
            return null;
        },
        else => null,
    };
}

fn intField(obj: std.json.ObjectMap, key: []const u8) ?usize {
    const value = obj.get(key) orelse return null;
    return switch (value) {
        .integer => |i| if (i >= 0) @intCast(i) else null,
        else => null,
    };
}

/// Full-range u64 field. std.json parses integers > i64 max (e.g. a
/// `tab_visible` bitmask of `maxInt(u64)` = "visible on every tab") as
/// `.number_string`, which `intField` would miss — losing float visibility on
/// restore. Handle both encodings.
fn u64Field(obj: std.json.ObjectMap, key: []const u8) ?u64 {
    const value = obj.get(key) orelse return null;
    return switch (value) {
        .integer => |i| if (i >= 0) @intCast(i) else null,
        .number_string => |s| std.fmt.parseInt(u64, s, 10) catch null,
        else => null,
    };
}

fn floatField(obj: std.json.ObjectMap, key: []const u8) ?f32 {
    const value = obj.get(key) orelse return null;
    return switch (value) {
        .float => |f| @floatCast(f),
        .integer => |i| @floatFromInt(i),
        else => null,
    };
}

fn boolField(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const value = obj.get(key) orelse return null;
    return switch (value) {
        .bool => |b| b,
        else => null,
    };
}

fn writeJsonString(writer: anytype, value: []const u8) !void {
    try writer.print("{f}", .{std.json.fmt(value, .{})});
}

// ─────────────────────────────────────────────────────────────────────────────
// Serialization / restore round-trip tests (PLAN 1.8 — attach/reattach/restore)
//
// SessionSnapshot.toJson/fromJson is the canonical serialization behind BOTH
// crash-recovery restore (persist.zig) and detach→reattach handoff. These pin
// that a snapshot survives a round-trip intact, including nested split layouts,
// floats with all flags, and the pane map.
// ─────────────────────────────────────────────────────────────────────────────

const testing = std.testing;

fn tsPane(allocator: std.mem.Allocator, uuid: [32]u8) !*SessionLayoutNode {
    const n = try allocator.create(SessionLayoutNode);
    n.* = .{ .pane = uuid };
    return n;
}

fn tsSplit(allocator: std.mem.Allocator, dir: SessionSplitDir, ratio: f32, first: *SessionLayoutNode, second: *SessionLayoutNode) !*SessionLayoutNode {
    const n = try allocator.create(SessionLayoutNode);
    n.* = .{ .split = .{ .dir = dir, .ratio = ratio, .first = first, .second = second } };
    return n;
}

fn expectOptUuidEq(a: ?[32]u8, b: ?[32]u8) !void {
    if (a == null) {
        try testing.expect(b == null);
        return;
    }
    try testing.expect(b != null);
    try testing.expectEqualSlices(u8, &a.?, &b.?);
}

fn expectLayoutEq(a: ?*const SessionLayoutNode, b: ?*const SessionLayoutNode) !void {
    if (a == null) {
        try testing.expect(b == null);
        return;
    }
    try testing.expect(b != null);
    switch (a.?.*) {
        .pane => |ua| {
            try testing.expect(b.?.* == .pane);
            try testing.expectEqualSlices(u8, &ua, &b.?.pane);
        },
        .split => |sa| {
            try testing.expect(b.?.* == .split);
            const sb = b.?.split;
            try testing.expectEqual(sa.dir, sb.dir);
            try testing.expectApproxEqAbs(sa.ratio, sb.ratio, 0.0005);
            try expectLayoutEq(sa.first, sb.first);
            try expectLayoutEq(sa.second, sb.second);
        },
    }
}

fn expectSnapshotEq(a: *const SessionSnapshot, b: *const SessionSnapshot) !void {
    try testing.expectEqualSlices(u8, &a.uuid, &b.uuid);
    try testing.expectEqualStrings(a.session_name, b.session_name);
    if (a.base_root) |ar| {
        try testing.expect(b.base_root != null);
        try testing.expectEqualStrings(ar, b.base_root.?);
    } else try testing.expect(b.base_root == null);
    try testing.expectEqual(a.tab_counter, b.tab_counter);
    try testing.expectEqual(a.active_tab, b.active_tab);
    try expectOptUuidEq(a.active_float_uuid, b.active_float_uuid);
    try expectOptUuidEq(a.focused_pane_uuid, b.focused_pane_uuid);

    try testing.expectEqual(a.tabs.items.len, b.tabs.items.len);
    for (a.tabs.items, b.tabs.items) |ta, tb| {
        try testing.expectEqualSlices(u8, &ta.uuid, &tb.uuid);
        try testing.expectEqualStrings(ta.name, tb.name);
        try expectOptUuidEq(ta.focused_pane_uuid, tb.focused_pane_uuid);
        try expectOptUuidEq(ta.focused_float_uuid, tb.focused_float_uuid);
        try testing.expectEqual(ta.last_focus_kind, tb.last_focus_kind);
        try expectLayoutEq(ta.root, tb.root);
    }

    try testing.expectEqual(a.floats.items.len, b.floats.items.len);
    for (a.floats.items, b.floats.items) |fa, fb| {
        try testing.expectEqualSlices(u8, &fa.pane_uuid, &fb.pane_uuid);
        try testing.expectEqual(fa.parent_tab, fb.parent_tab);
        try testing.expectEqual(fa.visible, fb.visible);
        try testing.expectEqual(fa.tab_visible, fb.tab_visible);
        try testing.expectEqual(fa.sticky, fb.sticky);
        try testing.expectEqual(fa.is_pwd, fb.is_pwd);
        try testing.expectEqual(fa.float_key, fb.float_key);
        try testing.expectEqual(fa.family_index, fb.family_index);
        if (fa.parent_float) |pa| {
            try testing.expectEqualSlices(u8, &pa, &(fb.parent_float orelse return error.TestExpectedParentFloat));
        } else {
            try testing.expect(fb.parent_float == null);
        }
        try testing.expectEqual(fa.width_pct, fb.width_pct);
        try testing.expectEqual(fa.height_pct, fb.height_pct);
        try testing.expectEqual(fa.pos_x_pct, fb.pos_x_pct);
        try testing.expectEqual(fa.pos_y_pct, fb.pos_y_pct);
        try testing.expectEqual(fa.pad_x, fb.pad_x);
        try testing.expectEqual(fa.pad_y, fb.pad_y);
    }

    try testing.expectEqual(a.panes.count(), b.panes.count());
    var it = a.panes.iterator();
    while (it.next()) |entry| {
        const bp = b.panes.get(entry.key_ptr.*) orelse return error.MissingPane;
        try testing.expectEqual(entry.value_ptr.kind, bp.kind);
        try testing.expectEqual(entry.value_ptr.parent_tab, bp.parent_tab);
        try testing.expectEqual(entry.value_ptr.sticky, bp.sticky);
        try testing.expectEqual(entry.value_ptr.is_pwd, bp.is_pwd);
        try testing.expectEqual(entry.value_ptr.float_key, bp.float_key);
    }
}

fn repeatUuid(comptime ch: u8) [32]u8 {
    return @splat(ch);
}

fn buildRichSnapshot(allocator: std.mem.Allocator) !SessionSnapshot {
    var snap = try SessionSnapshot.initMinimal(allocator, repeatUuid('s'), "alpha-session");
    errdefer snap.deinit();
    snap.base_root = try allocator.dupe(u8, "/home/x/proj");
    snap.tab_counter = 3;
    snap.active_tab = 1;
    snap.active_float_uuid = repeatUuid('f');
    snap.focused_pane_uuid = repeatUuid('b');

    // Tab 0: a single pane.
    const p0 = repeatUuid('0');
    try snap.tabs.append(allocator, .{
        .uuid = repeatUuid('t'),
        .name = try allocator.dupe(u8, "main"),
        .root = try tsPane(allocator, p0),
        .focused_pane_uuid = p0,
        .allocator = allocator,
    });

    // Tab 1: nested split h[ a, v[ b, c ] ].
    const pa = repeatUuid('a');
    const pb = repeatUuid('b');
    const pc = repeatUuid('c');
    const inner = try tsSplit(allocator, .vertical, 0.4, try tsPane(allocator, pb), try tsPane(allocator, pc));
    const outer = try tsSplit(allocator, .horizontal, 0.6, try tsPane(allocator, pa), inner);
    try snap.tabs.append(allocator, .{
        .uuid = repeatUuid('u'),
        .name = try allocator.dupe(u8, "work"),
        .root = outer,
        .focused_pane_uuid = pb,
        .allocator = allocator,
    });

    // A sticky, per-CWD float with non-default geometry.
    try snap.floats.append(allocator, .{
        .pane_uuid = repeatUuid('f'),
        .parent_tab = 1,
        .visible = true,
        .tab_visible = std.math.maxInt(u64),
        .sticky = true,
        .is_pwd = true,
        .float_key = 'g',
        .width_pct = 70,
        .height_pct = 50,
        .pos_x_pct = 40,
        .pos_y_pct = 30,
        .pad_x = 2,
        .pad_y = 1,
    });

    // Pane map entries (split + float kinds).
    try snap.panes.put(pa, .{ .uuid = pa, .kind = .split, .parent_tab = 1 });
    try snap.panes.put(repeatUuid('f'), .{ .uuid = repeatUuid('f'), .kind = .float, .sticky = true, .is_pwd = true, .float_key = 'g' });

    return snap;
}

test "SessionSnapshot: toJson -> fromJson round-trips a rich session intact" {
    const allocator = testing.allocator;
    var snap = try buildRichSnapshot(allocator);
    defer snap.deinit();

    const json = try snap.toJson(allocator);
    defer allocator.free(json);

    var restored = try SessionSnapshot.fromJson(allocator, json);
    defer restored.deinit();

    try expectSnapshotEq(&snap, &restored);

    // Serializing the restored copy yields identical bytes (stable form).
    const json2 = try restored.toJson(allocator);
    defer allocator.free(json2);
    try testing.expectEqualStrings(json, json2);
}

test "SessionSnapshot: clone is a deep, independent copy" {
    const allocator = testing.allocator;
    var snap = try buildRichSnapshot(allocator);
    defer snap.deinit();

    var cloned = try snap.clone(allocator);
    defer cloned.deinit();
    try expectSnapshotEq(&snap, &cloned);

    // Mutating the clone's layout must not touch the original.
    cloned.tabs.items[1].root.?.split.ratio = 0.99;
    try testing.expectApproxEqAbs(@as(f32, 0.6), snap.tabs.items[1].root.?.split.ratio, 0.0005);
}

test "SessionSnapshot: minimal (no tabs/floats/panes) round-trips" {
    const allocator = testing.allocator;
    var snap = try SessionSnapshot.initMinimal(allocator, repeatUuid('z'), "empty");
    defer snap.deinit();

    const json = try snap.toJson(allocator);
    defer allocator.free(json);
    var restored = try SessionSnapshot.fromJson(allocator, json);
    defer restored.deinit();
    try expectSnapshotEq(&snap, &restored);
    try testing.expectEqual(@as(usize, 0), restored.tabs.items.len);
    try testing.expectEqual(@as(usize, 0), restored.floats.items.len);
}

test "SessionSnapshot: deep-nested split layout survives round-trip" {
    const allocator = testing.allocator;
    var snap = try SessionSnapshot.initMinimal(allocator, repeatUuid('d'), "deep");
    defer snap.deinit();

    // Left-leaning chain: h[ h[ h[ p1, p2 ], p3 ], p4 ].
    const p1 = repeatUuid('1');
    const p2 = repeatUuid('2');
    const p3 = repeatUuid('3');
    const p4 = repeatUuid('4');
    const l1 = try tsSplit(allocator, .horizontal, 0.3, try tsPane(allocator, p1), try tsPane(allocator, p2));
    const l2 = try tsSplit(allocator, .vertical, 0.55, l1, try tsPane(allocator, p3));
    const root = try tsSplit(allocator, .horizontal, 0.7, l2, try tsPane(allocator, p4));
    try snap.tabs.append(allocator, .{
        .uuid = repeatUuid('t'),
        .name = try allocator.dupe(u8, "deep"),
        .root = root,
        .allocator = allocator,
    });

    const json = try snap.toJson(allocator);
    defer allocator.free(json);
    var restored = try SessionSnapshot.fromJson(allocator, json);
    defer restored.deinit();
    try expectSnapshotEq(&snap, &restored);
}

test "SessionSnapshot.fromJson: rejects malformed / non-object state" {
    const allocator = testing.allocator;
    try testing.expectError(error.SyntaxError, SessionSnapshot.fromJson(allocator, "not json"));
    try testing.expectError(error.UnexpectedEndOfInput, SessionSnapshot.fromJson(allocator, "{"));
    try testing.expectError(error.InvalidStateJson, SessionSnapshot.fromJson(allocator, "[]"));
    try testing.expectError(error.InvalidStateJson, SessionSnapshot.fromJson(allocator, "42"));
}

test "SessionSnapshot.fromJson: canonical root missing required fields is rejected" {
    const allocator = testing.allocator;
    // Has "panes" (→ canonical path) but no uuid.
    try testing.expectError(
        error.InvalidStateJson,
        SessionSnapshot.fromJson(allocator, "{\"panes\":[],\"tabs\":[],\"floats\":[]}"),
    );
}

test "SessionSnapshot.fromJson: tolerates unknown/extra fields (forward compat)" {
    const allocator = testing.allocator;
    var snap = try buildRichSnapshot(allocator);
    defer snap.deinit();
    const json = try snap.toJson(allocator);
    defer allocator.free(json);

    // Splice an unknown top-level field in; a future writer may add fields.
    const injected = try std.mem.concat(allocator, u8, &.{ "{\"future_field\":true,", json[1..] });
    defer allocator.free(injected);

    var restored = try SessionSnapshot.fromJson(allocator, injected);
    defer restored.deinit();
    try expectSnapshotEq(&snap, &restored);
}

test "SessionSnapshot.fromJson: small tab_visible integer round-trips (non-number_string path)" {
    const allocator = testing.allocator;
    var snap = try SessionSnapshot.initMinimal(allocator, repeatUuid('s'), "s");
    defer snap.deinit();
    try snap.floats.append(allocator, .{ .pane_uuid = repeatUuid('f'), .tab_visible = 5, .float_key = 'a' });

    const json = try snap.toJson(allocator);
    defer allocator.free(json);
    var restored = try SessionSnapshot.fromJson(allocator, json);
    defer restored.deinit();
    try testing.expectEqual(@as(u64, 5), restored.floats.items[0].tab_visible);
}

test "layoutContainsPaneUuid: finds panes at any depth" {
    const allocator = testing.allocator;
    const pa = repeatUuid('a');
    const pb = repeatUuid('b');
    const pc = repeatUuid('c');
    const inner = try tsSplit(allocator, .vertical, 0.5, try tsPane(allocator, pb), try tsPane(allocator, pc));
    const root = try tsSplit(allocator, .horizontal, 0.5, try tsPane(allocator, pa), inner);
    defer {
        root.deinit(allocator);
        allocator.destroy(root);
    }
    try testing.expect(layoutContainsPaneUuid(root, pa));
    try testing.expect(layoutContainsPaneUuid(root, pb));
    try testing.expect(layoutContainsPaneUuid(root, pc));
    try testing.expect(!layoutContainsPaneUuid(root, repeatUuid('z')));
}

test "splitPaneInLayout: splits a leaf into a split of two panes" {
    const allocator = testing.allocator;
    const pa = repeatUuid('a');
    const pnew = repeatUuid('n');
    const root = try tsPane(allocator, pa);
    defer {
        root.deinit(allocator);
        allocator.destroy(root);
    }
    try testing.expect(try splitPaneInLayout(allocator, root, pa, pnew, .vertical));
    try testing.expect(root.* == .split);
    try testing.expectEqual(SessionSplitDir.vertical, root.split.dir);
    try testing.expect(layoutContainsPaneUuid(root, pa));
    try testing.expect(layoutContainsPaneUuid(root, pnew));
    // Splitting a non-existent source is a no-op that reports false.
    try testing.expect(!try splitPaneInLayout(allocator, root, repeatUuid('z'), repeatUuid('q'), .horizontal));
}

test "replacePaneUuidInLayout: renames a pane in place" {
    const allocator = testing.allocator;
    const pa = repeatUuid('a');
    const pb = repeatUuid('b');
    const pnew = repeatUuid('x');
    const root = try tsSplit(allocator, .horizontal, 0.5, try tsPane(allocator, pa), try tsPane(allocator, pb));
    defer {
        root.deinit(allocator);
        allocator.destroy(root);
    }
    try testing.expect(replacePaneUuidInLayout(root, pb, pnew));
    try testing.expect(!layoutContainsPaneUuid(root, pb));
    try testing.expect(layoutContainsPaneUuid(root, pnew));
    try testing.expect(!replacePaneUuidInLayout(root, repeatUuid('z'), pnew));
}

test "layoutNodeToJson/fromJson: split tree survives a node round-trip" {
    const allocator = testing.allocator;
    const pa = repeatUuid('a');
    const pb = repeatUuid('b');
    const pc = repeatUuid('c');
    const inner = try tsSplit(allocator, .vertical, 0.35, try tsPane(allocator, pb), try tsPane(allocator, pc));
    const root = try tsSplit(allocator, .horizontal, 0.65, try tsPane(allocator, pa), inner);
    defer {
        root.deinit(allocator);
        allocator.destroy(root);
    }

    const json = try layoutNodeToJson(allocator, root);
    defer allocator.free(json);
    const restored = try layoutNodeFromJson(allocator, json);
    defer freeLayoutClone(allocator, restored);
    try expectLayoutEq(root, restored);

    // A null node round-trips to null.
    const null_json = try layoutNodeToJson(allocator, null);
    defer allocator.free(null_json);
    try testing.expect((try layoutNodeFromJson(allocator, null_json)) == null);
}

test "SessionSnapshot.fromJson: mux-root (frontend reattach) format parses id-based layout + floats" {
    const allocator = testing.allocator;
    const su = "ssssssssssssssssssssssssssssssss";
    const tu = "tttttttttttttttttttttttttttttttt";
    const au = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const bu = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    const fju = "ffffffffffffffffffffffffffffffff";

    // The frontend sends this shape on reattach: id-based `splits` per tab, an
    // id-referencing layout `tree`, and no top-level `panes` key (→ fromMuxRoot).
    const json = "{\"uuid\":\"" ++ su ++ "\",\"session_name\":\"reattach\",\"active_tab\":0,\"tab_counter\":1," ++
        "\"tabs\":[{\"uuid\":\"" ++ tu ++ "\",\"name\":\"T\"," ++
        "\"splits\":[{\"uuid\":\"" ++ au ++ "\",\"id\":1},{\"uuid\":\"" ++ bu ++ "\",\"id\":2}]," ++
        "\"focused_split_id\":1," ++
        "\"tree\":{\"type\":\"split\",\"dir\":\"h\",\"ratio\":0.5,\"first\":{\"type\":\"pane\",\"id\":1},\"second\":{\"type\":\"pane\",\"id\":2}}}]," ++
        "\"floats\":[{\"uuid\":\"" ++ fju ++ "\",\"visible\":true,\"tab_visible\":18446744073709551615,\"sticky\":true,\"float_key\":103,\"float_width_pct\":72}]}";

    var snap = try SessionSnapshot.fromJson(allocator, json);
    defer snap.deinit();

    try testing.expectEqualStrings("reattach", snap.session_name);
    try testing.expectEqualSlices(u8, su, &snap.uuid);

    try testing.expectEqual(@as(usize, 1), snap.tabs.items.len);
    const tab = snap.tabs.items[0];
    try testing.expectEqualStrings("T", tab.name);
    // focused_split_id 1 resolves to pane "a".
    try testing.expectEqualSlices(u8, au, &tab.focused_pane_uuid.?);

    // The id-based tree resolves ids → pane uuids.
    const root = tab.root orelse return error.TestUnexpectedResult;
    try testing.expect(root.* == .split);
    try testing.expectEqual(SessionSplitDir.horizontal, root.split.dir);
    try testing.expectEqualSlices(u8, au, &root.split.first.pane);
    try testing.expectEqualSlices(u8, bu, &root.split.second.pane);

    // Float visibility bitmask survives the frontend reattach parse too.
    try testing.expectEqual(@as(usize, 1), snap.floats.items.len);
    try testing.expectEqual(@as(u64, std.math.maxInt(u64)), snap.floats.items[0].tab_visible);
    try testing.expect(snap.floats.items[0].sticky);
    try testing.expectEqual(@as(u8, 103), snap.floats.items[0].float_key);
    try testing.expectEqual(@as(u8, 72), snap.floats.items[0].width_pct);

    // Pane map derived from splits + floats: a, b (split) and f (float).
    try testing.expectEqual(@as(usize, 3), snap.panes.count());
    const fkey: [32]u8 = fju.*;
    try testing.expectEqual(SessionPaneKind.float, (snap.panes.get(fkey) orelse return error.TestUnexpectedResult).kind);
}

test "removePaneFromLayout: removing a leaf collapses its parent split to the sibling" {
    const allocator = testing.allocator;
    const pa = repeatUuid('a');
    const pb = repeatUuid('b');
    var maybe_root: ?*SessionLayoutNode = try tsSplit(allocator, .horizontal, 0.5, try tsPane(allocator, pa), try tsPane(allocator, pb));
    defer freeLayoutClone(allocator, maybe_root);

    try testing.expect(try removePaneFromLayout(allocator, &maybe_root, pa));
    const r = maybe_root orelse return error.TestUnexpectedResult;
    try testing.expect(r.* == .pane); // collapsed to the surviving sibling
    try testing.expectEqualSlices(u8, &pb, &r.pane);
}

test "removePaneFromLayout: nested tree collapses the inner split" {
    const allocator = testing.allocator;
    const pa = repeatUuid('a');
    const pb = repeatUuid('b');
    const pc = repeatUuid('c');
    // h[ a, v[ b, c ] ]
    const inner = try tsSplit(allocator, .vertical, 0.4, try tsPane(allocator, pb), try tsPane(allocator, pc));
    var maybe_root: ?*SessionLayoutNode = try tsSplit(allocator, .horizontal, 0.6, try tsPane(allocator, pa), inner);
    defer freeLayoutClone(allocator, maybe_root);

    try testing.expect(try removePaneFromLayout(allocator, &maybe_root, pb));
    // → h[ a, c ]: outer split intact, inner collapsed to c.
    const r = maybe_root orelse return error.TestUnexpectedResult;
    try testing.expect(r.* == .split);
    try testing.expectEqualSlices(u8, &pa, &r.split.first.pane);
    try testing.expect(r.split.second.* == .pane);
    try testing.expectEqualSlices(u8, &pc, &r.split.second.pane);
}

test "removePaneFromLayout: removing the only pane empties the layout" {
    const allocator = testing.allocator;
    const pa = repeatUuid('a');
    var maybe_root: ?*SessionLayoutNode = try tsPane(allocator, pa);
    defer freeLayoutClone(allocator, maybe_root);
    try testing.expect(try removePaneFromLayout(allocator, &maybe_root, pa));
    try testing.expect(maybe_root == null);
}

test "removePaneFromLayout: removing a missing pane leaves the tree unchanged" {
    const allocator = testing.allocator;
    const pa = repeatUuid('a');
    const pb = repeatUuid('b');
    var maybe_root: ?*SessionLayoutNode = try tsSplit(allocator, .horizontal, 0.5, try tsPane(allocator, pa), try tsPane(allocator, pb));
    defer freeLayoutClone(allocator, maybe_root);
    try testing.expect(!(try removePaneFromLayout(allocator, &maybe_root, repeatUuid('z'))));
    const r = maybe_root orelse return error.TestUnexpectedResult;
    try testing.expect(r.* == .split);
    try testing.expect(layoutContainsPaneUuid(r, pa));
    try testing.expect(layoutContainsPaneUuid(r, pb));
}

test "setSplitRatioByAnchors: sets and clamps the ratio between two sibling panes" {
    const allocator = testing.allocator;
    const pa = repeatUuid('a');
    const pb = repeatUuid('b');
    const root = try tsSplit(allocator, .horizontal, 0.5, try tsPane(allocator, pa), try tsPane(allocator, pb));
    defer {
        root.deinit(allocator);
        allocator.destroy(root);
    }
    try testing.expect(setSplitRatioByAnchors(root, pa, pb, 0.75));
    try testing.expectApproxEqAbs(@as(f32, 0.75), root.split.ratio, 0.0005);
    _ = setSplitRatioByAnchors(root, pa, pb, 0.99); // clamp high
    try testing.expectApproxEqAbs(@as(f32, 0.9), root.split.ratio, 0.0005);
    _ = setSplitRatioByAnchors(root, pa, pb, 0.01); // clamp low
    try testing.expectApproxEqAbs(@as(f32, 0.1), root.split.ratio, 0.0005);
    // A missing/non-sibling anchor is rejected.
    try testing.expect(!setSplitRatioByAnchors(root, pa, repeatUuid('z'), 0.5));
}

test "SessionSnapshot: names with JSON-special + unicode chars survive round-trip" {
    const allocator = testing.allocator;
    // Quotes, backslash, newline, tab, control char, unicode, emoji.
    const nasty = "a\"b\\c\nd\te\x01f\u{00e9}g\u{4e2d}h\u{1f600}";
    var snap = try SessionSnapshot.initMinimal(allocator, repeatUuid('s'), nasty);
    defer snap.deinit();
    snap.base_root = try allocator.dupe(u8, "/pa\"th\\with\nnewline");
    try snap.tabs.append(allocator, .{
        .uuid = repeatUuid('t'),
        .name = try allocator.dupe(u8, "tab\"with\\stuff\t\u{263a}"),
        .root = try tsPane(allocator, repeatUuid('p')),
        .allocator = allocator,
    });

    const json = try snap.toJson(allocator);
    defer allocator.free(json);
    var restored = try SessionSnapshot.fromJson(allocator, json);
    defer restored.deinit();

    try testing.expectEqualStrings(nasty, restored.session_name);
    try testing.expectEqualStrings("/pa\"th\\with\nnewline", restored.base_root.?);
    try testing.expectEqualStrings("tab\"with\\stuff\t\u{263a}", restored.tabs.items[0].name);
}

test "SessionSnapshot: float geometry boundary values round-trip" {
    const allocator = testing.allocator;
    var snap = try SessionSnapshot.initMinimal(allocator, repeatUuid('s'), "s");
    defer snap.deinit();
    // Extremes: 0 and 255 for u8 geometry, tab_visible = 0 and 1.
    try snap.floats.append(allocator, .{ .pane_uuid = repeatUuid('1'), .tab_visible = 0, .width_pct = 0, .height_pct = 255, .pos_x_pct = 255, .pos_y_pct = 0, .pad_x = 255, .pad_y = 0, .float_key = 255 });
    try snap.floats.append(allocator, .{ .pane_uuid = repeatUuid('2'), .tab_visible = 1, .width_pct = 100, .float_key = 0 });

    const json = try snap.toJson(allocator);
    defer allocator.free(json);
    var restored = try SessionSnapshot.fromJson(allocator, json);
    defer restored.deinit();

    try testing.expectEqual(@as(u8, 0), restored.floats.items[0].width_pct);
    try testing.expectEqual(@as(u8, 255), restored.floats.items[0].height_pct);
    try testing.expectEqual(@as(u8, 255), restored.floats.items[0].float_key);
    try testing.expectEqual(@as(u64, 0), restored.floats.items[0].tab_visible);
    try testing.expectEqual(@as(u64, 1), restored.floats.items[1].tab_visible);
    try testing.expectEqual(@as(u8, 100), restored.floats.items[1].width_pct);
}

test "SessionSnapshot: empty session name and large counters round-trip" {
    const allocator = testing.allocator;
    var snap = try SessionSnapshot.initMinimal(allocator, repeatUuid('s'), "");
    defer snap.deinit();
    snap.tab_counter = 4_000_000_000;
    snap.active_tab = 999;

    const json = try snap.toJson(allocator);
    defer allocator.free(json);
    var restored = try SessionSnapshot.fromJson(allocator, json);
    defer restored.deinit();
    try testing.expectEqualStrings("", restored.session_name);
    try testing.expectEqual(@as(usize, 4_000_000_000), restored.tab_counter);
    try testing.expectEqual(@as(usize, 999), restored.active_tab);
}

test "SessionSnapshot.fromJson: corrupt canonical inputs error, never crash" {
    const allocator = testing.allocator;
    const T = struct {
        fn expectErr(a: std.mem.Allocator, json: []const u8) !void {
            // Any error is fine; the point is it must not crash or succeed.
            if (SessionSnapshot.fromJson(a, json)) |*snap| {
                var s = snap.*;
                s.deinit();
                return error.UnexpectedSuccess;
            } else |_| {}
        }
    };
    const au = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const tu = "tttttttttttttttttttttttttttttttt";
    const pu = "pppppppppppppppppppppppppppppppp";
    // Has "panes" → canonical path. Each is structurally broken.
    try T.expectErr(allocator, "{\"panes\":[],\"session_name\":\"x\",\"tabs\":[],\"floats\":[]}"); // no uuid
    // uuid wrong length (31 chars).
    try T.expectErr(allocator, "{\"panes\":[],\"uuid\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\",\"session_name\":\"x\",\"tabs\":[],\"floats\":[]}");
    // tabs is an object, not an array.
    try T.expectErr(allocator, "{\"panes\":[],\"uuid\":\"" ++ au ++ "\",\"session_name\":\"x\",\"tabs\":{},\"floats\":[]}");
    // A split tree node missing its "second" child.
    try T.expectErr(allocator, "{\"panes\":[],\"uuid\":\"" ++ au ++ "\",\"session_name\":\"x\"," ++
        "\"tabs\":[{\"uuid\":\"" ++ tu ++ "\",\"name\":\"T\",\"root\":{\"type\":\"split\",\"dir\":\"h\",\"ratio\":0.5,\"first\":{\"type\":\"pane\",\"uuid\":\"" ++ pu ++ "\"}}}],\"floats\":[]}");
    // A canonical pane node with no uuid.
    try T.expectErr(allocator, "{\"panes\":[],\"uuid\":\"" ++ au ++ "\",\"session_name\":\"x\"," ++
        "\"tabs\":[{\"uuid\":\"" ++ tu ++ "\",\"name\":\"T\",\"root\":{\"type\":\"pane\"}}],\"floats\":[]}");
}

test "SessionSnapshot.fromJson: wrong field types degrade gracefully (no crash)" {
    const allocator = testing.allocator;
    const au = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const tu = "tttttttttttttttttttttttttttttttt";
    const pu = "pppppppppppppppppppppppppppppppp";
    const qu = "qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq";
    // active_tab / tab_counter as strings → default to 0 (intField returns null).
    // ratio as a string in a split → floatField returns null → default 0.5.
    const json = "{\"panes\":[],\"uuid\":\"" ++ au ++ "\",\"session_name\":\"x\"," ++
        "\"active_tab\":\"nope\",\"tab_counter\":\"lots\"," ++
        "\"tabs\":[{\"uuid\":\"" ++ tu ++ "\",\"name\":\"T\",\"root\":{\"type\":\"split\",\"dir\":\"h\",\"ratio\":\"half\",\"first\":{\"type\":\"pane\",\"uuid\":\"" ++ pu ++ "\"},\"second\":{\"type\":\"pane\",\"uuid\":\"" ++ qu ++ "\"}}}],\"floats\":[]}";
    var snap = try SessionSnapshot.fromJson(allocator, json);
    defer snap.deinit();
    try testing.expectEqual(@as(usize, 0), snap.active_tab);
    try testing.expectEqual(@as(usize, 0), snap.tab_counter);
    try testing.expectApproxEqAbs(@as(f32, 0.5), snap.tabs.items[0].root.?.split.ratio, 0.0005);
}

test "SessionSnapshot.fromJson: deep nested split (recursion) does not crash" {
    const allocator = testing.allocator;
    const au = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const tu = "tttttttttttttttttttttttttttttttt";
    const pu = "pppppppppppppppppppppppppppppppp";
    const qu = "qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq";
    // Build a 40-deep left-nested split JSON.
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("{\"panes\":[],\"uuid\":\"" ++ au ++ "\",\"session_name\":\"x\",\"tabs\":[{\"uuid\":\"" ++ tu ++ "\",\"name\":\"T\",\"root\":");
    const depth = 40;
    var i: usize = 0;
    while (i < depth) : (i += 1) {
        try w.writeAll("{\"type\":\"split\",\"dir\":\"h\",\"ratio\":0.5,\"first\":{\"type\":\"pane\",\"uuid\":\"" ++ pu ++ "\"},\"second\":");
    }
    try w.writeAll("{\"type\":\"pane\",\"uuid\":\"" ++ qu ++ "\"}");
    i = 0;
    while (i < depth) : (i += 1) try w.writeAll("}");
    try w.writeAll("}],\"floats\":[]}");

    var snap = try SessionSnapshot.fromJson(allocator, aw.written());
    defer snap.deinit();
    try testing.expect(snap.tabs.items[0].root.?.* == .split);
}

test "setSplitRatioByAnchors: selects the correct split in a multi-level tree" {
    const allocator = testing.allocator;
    const pa = repeatUuid('a');
    const pb = repeatUuid('b');
    const pc = repeatUuid('c');
    // h[ v[ a, b ], c ] — outer horizontal, inner vertical.
    const inner = try tsSplit(allocator, .vertical, 0.5, try tsPane(allocator, pa), try tsPane(allocator, pb));
    const root = try tsSplit(allocator, .horizontal, 0.5, inner, try tsPane(allocator, pc));
    defer {
        root.deinit(allocator);
        allocator.destroy(root);
    }
    // (a, b) are siblings under the inner split → only that ratio changes.
    try testing.expect(setSplitRatioByAnchors(root, pa, pb, 0.8));
    try testing.expectApproxEqAbs(@as(f32, 0.8), inner.split.ratio, 0.0005);
    try testing.expectApproxEqAbs(@as(f32, 0.5), root.split.ratio, 0.0005); // outer unchanged
    // (a, c) span the outer split (a in first subtree, c in second) → outer changes.
    try testing.expect(setSplitRatioByAnchors(root, pa, pc, 0.3));
    try testing.expectApproxEqAbs(@as(f32, 0.3), root.split.ratio, 0.0005);
}

test "replacePaneUuidInLayout: replaces the first match only" {
    const allocator = testing.allocator;
    const pa = repeatUuid('a');
    const pb = repeatUuid('b');
    const px = repeatUuid('x');
    const root = try tsSplit(allocator, .horizontal, 0.5, try tsPane(allocator, pa), try tsPane(allocator, pb));
    defer {
        root.deinit(allocator);
        allocator.destroy(root);
    }
    try testing.expect(replacePaneUuidInLayout(root, pa, px));
    try testing.expectEqualSlices(u8, &px, &root.split.first.pane);
    try testing.expectEqualSlices(u8, &pb, &root.split.second.pane); // unaffected
}

test "splitPaneInLayout: splitting a pane nested inside a split recurses correctly" {
    const allocator = testing.allocator;
    const pa = repeatUuid('a');
    const pb = repeatUuid('b');
    const pnew = repeatUuid('n');
    // h[ a, b ]; split b → h[ a, v[ b, new ] ].
    const root = try tsSplit(allocator, .horizontal, 0.5, try tsPane(allocator, pa), try tsPane(allocator, pb));
    defer {
        root.deinit(allocator);
        allocator.destroy(root);
    }
    try testing.expect(try splitPaneInLayout(allocator, root, pb, pnew, .vertical));
    try testing.expectEqualSlices(u8, &pa, &root.split.first.pane); // a untouched
    try testing.expect(root.split.second.* == .split);
    try testing.expectEqual(SessionSplitDir.vertical, root.split.second.split.dir);
    try testing.expect(layoutContainsPaneUuid(root, pb));
    try testing.expect(layoutContainsPaneUuid(root, pnew));
}

test "SessionSnapshot.fromJson mux-root: every float field is read (distinct values)" {
    const allocator = testing.allocator;
    const su = "ssssssssssssssssssssssssssssssss";
    const tu = "tttttttttttttttttttttttttttttttt";
    const au = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const fu = "ffffffffffffffffffffffffffffffff";
    // Frontend reattach format uses `float_*`-prefixed geometry keys; a field
    // the parser forgets would silently reset to its default on reattach.
    const json = "{\"uuid\":\"" ++ su ++ "\",\"session_name\":\"r\",\"active_tab\":0," ++
        "\"tabs\":[{\"uuid\":\"" ++ tu ++ "\",\"name\":\"T\",\"splits\":[{\"uuid\":\"" ++ au ++ "\",\"id\":1}],\"tree\":{\"type\":\"pane\",\"id\":1}}]," ++
        "\"floats\":[{\"uuid\":\"" ++ fu ++ "\",\"parent_tab\":0,\"visible\":false,\"tab_visible\":7," ++
        "\"sticky\":true,\"is_pwd\":true,\"float_key\":103," ++
        "\"float_width_pct\":11,\"float_height_pct\":22,\"float_pos_x_pct\":33,\"float_pos_y_pct\":44,\"float_pad_x\":55,\"float_pad_y\":66}]}";

    var snap = try SessionSnapshot.fromJson(allocator, json);
    defer snap.deinit();
    try testing.expectEqual(@as(usize, 1), snap.floats.items.len);
    const f = snap.floats.items[0];
    try testing.expectEqual(@as(?usize, 0), f.parent_tab);
    try testing.expect(!f.visible);
    try testing.expectEqual(@as(u64, 7), f.tab_visible);
    try testing.expect(f.sticky);
    try testing.expect(f.is_pwd);
    try testing.expectEqual(@as(u8, 103), f.float_key);
    try testing.expectEqual(@as(u8, 11), f.width_pct);
    try testing.expectEqual(@as(u8, 22), f.height_pct);
    try testing.expectEqual(@as(u8, 33), f.pos_x_pct);
    try testing.expectEqual(@as(u8, 44), f.pos_y_pct);
    try testing.expectEqual(@as(u8, 55), f.pad_x);
    try testing.expectEqual(@as(u8, 66), f.pad_y);
}

test "a family is grouped by its root, parent or child in hand" {
    const t = testing;
    const parent_uuid = repeatUuid('p');
    const child_uuid = repeatUuid('c');

    const parent: SessionFloat = .{ .pane_uuid = parent_uuid, .family_index = 0 };
    const child: SessionFloat = .{
        .pane_uuid = child_uuid,
        .parent_float = parent_uuid,
        .family_index = 1,
    };

    try t.expect(!isSubFloat(parent));
    try t.expect(isSubFloat(child));
    // Both answer with the same root, which is what makes one comparison group
    // a family however you reached it.
    try t.expectEqualSlices(u8, &parent_uuid, &familyRoot(parent));
    try t.expectEqualSlices(u8, &parent_uuid, &familyRoot(child));
}

test "family numbers are stable: a closed chip is refilled, not renumbered" {
    const t = testing;
    const root = repeatUuid('p');
    const other_root = repeatUuid('o');

    var floats: std.ArrayList(SessionFloat) = .empty;
    defer floats.deinit(t.allocator);
    try floats.append(t.allocator, .{ .pane_uuid = root, .family_index = 0 });

    // First child is 1, then 2, then 3.
    try t.expectEqual(@as(u8, 1), nextFamilyIndex(floats.items, root));
    try floats.append(t.allocator, .{ .pane_uuid = repeatUuid('a'), .parent_float = root, .family_index = 1 });
    try t.expectEqual(@as(u8, 2), nextFamilyIndex(floats.items, root));
    try floats.append(t.allocator, .{ .pane_uuid = repeatUuid('b'), .parent_float = root, .family_index = 2 });
    try floats.append(t.allocator, .{ .pane_uuid = repeatUuid('c'), .parent_float = root, .family_index = 3 });
    try t.expectEqual(@as(u8, 4), nextFamilyIndex(floats.items, root));

    // Close <2>. The others keep their numbers, and the gap is what the next
    // child takes -- not 4, which would leave a chip nothing can ever fill.
    _ = floats.orderedRemove(2);
    try t.expectEqual(@as(u8, 1), floats.items[1].family_index);
    try t.expectEqual(@as(u8, 3), floats.items[2].family_index);
    try t.expectEqual(@as(u8, 2), nextFamilyIndex(floats.items, root));

    // Another family's numbers are its own business.
    try floats.append(t.allocator, .{ .pane_uuid = other_root, .family_index = 0 });
    try t.expectEqual(@as(u8, 1), nextFamilyIndex(floats.items, other_root));
}

test "a float snapshot carries its family through json, both ways" {
    const allocator = testing.allocator;
    const su = "ssssssssssssssssssssssssssssssss";
    const tu = "tttttttttttttttttttttttttttttttt";
    const au = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const pu = "pppppppppppppppppppppppppppppppp";
    const cu = "cccccccccccccccccccccccccccccccc";

    // A parent and one child, the child sharing the parent's float_key -- which
    // is what makes a single toggle key reach the whole family.
    const json = "{\"uuid\":\"" ++ su ++ "\",\"session_name\":\"r\",\"active_tab\":0," ++
        "\"tabs\":[{\"uuid\":\"" ++ tu ++ "\",\"name\":\"T\",\"splits\":[{\"uuid\":\"" ++ au ++ "\",\"id\":1}],\"tree\":{\"type\":\"pane\",\"id\":1}}]," ++
        "\"floats\":[" ++
        "{\"uuid\":\"" ++ pu ++ "\",\"parent_tab\":0,\"float_key\":50,\"family_index\":0}," ++
        "{\"uuid\":\"" ++ cu ++ "\",\"parent_tab\":0,\"float_key\":50," ++
        "\"parent_float\":\"" ++ pu ++ "\",\"family_index\":7}" ++
        "]}";

    var snap = try SessionSnapshot.fromJson(allocator, json);
    defer snap.deinit();
    try testing.expectEqual(@as(usize, 2), snap.floats.items.len);

    const parent = snap.floats.items[0];
    const child = snap.floats.items[1];
    try testing.expect(!isSubFloat(parent));
    try testing.expect(isSubFloat(child));
    try testing.expectEqualSlices(u8, pu, &(child.parent_float.?));
    try testing.expectEqual(@as(u8, 7), child.family_index);
    try testing.expectEqual(parent.float_key, child.float_key);
    // Both resolve to the same family.
    try testing.expectEqualSlices(u8, &familyRoot(parent), &familyRoot(child));

    // And it survives being written back out: a child that lost its parent on
    // save would silently become a second top-level float on reattach.
    const out = try snap.toJson(allocator);
    defer allocator.free(out);
    var again = try SessionSnapshot.fromJson(allocator, out);
    defer again.deinit();
    try testing.expectEqual(@as(usize, 2), again.floats.items.len);
    var found_child = false;
    for (again.floats.items) |f| {
        if (!isSubFloat(f)) continue;
        found_child = true;
        try testing.expectEqualSlices(u8, pu, &(f.parent_float.?));
        try testing.expectEqual(@as(u8, 7), f.family_index);
    }
    try testing.expect(found_child);
}

test "a snapshot without family fields loads as top-level floats" {
    const allocator = testing.allocator;
    const su = "ssssssssssssssssssssssssssssssss";
    const fu = "ffffffffffffffffffffffffffffffff";
    // Exactly what a pre-sub-float daemon wrote: no parent_float, no
    // family_index. It must load, not fail, and look like a lone parent.
    const legacy = "{\"uuid\":\"" ++ su ++ "\",\"session_name\":\"old\",\"active_tab\":0," ++
        "\"tabs\":[],\"floats\":[{\"uuid\":\"" ++ fu ++ "\",\"parent_tab\":null," ++
        "\"visible\":true,\"tab_visible\":1,\"sticky\":false,\"is_pwd\":false,\"float_key\":50}]}";

    var snap = try SessionSnapshot.fromJson(allocator, legacy);
    defer snap.deinit();
    try testing.expectEqual(@as(usize, 1), snap.floats.items.len);
    try testing.expect(snap.floats.items[0].parent_float == null);
    try testing.expectEqual(@as(u8, 0), snap.floats.items[0].family_index);
    try testing.expect(!isSubFloat(snap.floats.items[0]));
}
