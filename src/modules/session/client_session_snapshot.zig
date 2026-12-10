const std = @import("std");
const core = @import("core");

const session_model = core.session_model;
const store_mod = @import("store.zig");
const snapshot_mod = @import("snapshot.zig");

pub fn ensureClientSessionSnapshot(
    allocator: std.mem.Allocator,
    client: *store_mod.Client,
) !*session_model.SessionSnapshot {
    if (client.session_snapshot == null) {
        const session_id = client.session_id orelse @as([16]u8, @splat('0'));
        const hex_id: [32]u8 = std.fmt.bytesToHex(&session_id, .lower);
        const session_name = client.session_name orelse "session";
        client.session_snapshot = try session_model.SessionSnapshot.initMinimal(allocator, hex_id, session_name);
        if (client.base_root) |base_root| {
            client.session_snapshot.?.base_root = try allocator.dupe(u8, base_root);
        }
    }
    return &client.session_snapshot.?;
}

pub fn updateFocus(
    self: anytype,
    client_id: usize,
    pane_uuid: [32]u8,
    active_tab_hint: ?u16,
    is_focused: bool,
) void {
    if (!is_focused) return;

    const client = self.getClient(client_id) orelse {
        core.logging.warn("ses", "client snapshot focus update skipped: client {d} is not registered", .{client_id});
        return;
    };
    const snapshot = ensureClientSessionSnapshot(self.allocator, client) catch |err| {
        core.logging.logError("ses", "failed to ensure client session snapshot for focus update", err);
        return;
    };
    const pane = snapshot.panes.get(pane_uuid) orelse {
        core.logging.warn("ses", "client snapshot focus update skipped: pane is not in snapshot", .{});
        return;
    };
    const before = focusFingerprint(snapshot);

    var active_tab: ?usize = null;
    if (active_tab_hint) |hint| {
        const idx: usize = @intCast(hint);
        if (idx < snapshot.tabs.items.len) {
            active_tab = idx;
        }
    }
    if (active_tab == null) {
        if (pane.parent_tab) |pt| {
            if (pt < snapshot.tabs.items.len) active_tab = pt;
        }
    }

    snapshot.focused_pane_uuid = pane_uuid;
    if (active_tab) |idx| {
        snapshot.active_tab = idx;
    }

    switch (pane.kind) {
        .split => {
            snapshot.active_float_uuid = null;
            // Write split focus to the split's own owning tab (falling back to
            // active_tab only when parent_tab is absent) so a delayed aux frame
            // never overwrites another tab's focused_pane_uuid.
            const split_tab = if (pane.parent_tab) |pt|
                (if (pt < snapshot.tabs.items.len) pt else active_tab)
            else
                active_tab;
            if (split_tab) |idx| {
                snapshot.tabs.items[idx].focused_pane_uuid = pane_uuid;
                snapshot.tabs.items[idx].last_focus_kind = .split;
            }
        },
        .float => {
            snapshot.active_float_uuid = pane_uuid;
            if (active_tab) |idx| {
                snapshot.tabs.items[idx].focused_float_uuid = pane_uuid;
                snapshot.tabs.items[idx].last_focus_kind = .float;
            }
        },
    }
    // Attached-session crash recovery persists this snapshot, so a change must
    // reach the periodic save; repeating the same focus changes nothing.
    if (focusFingerprint(snapshot) != before) self.store.markDirty();
}

/// Hash of the focus state `updateFocus` writes.
fn focusFingerprint(snapshot: *const session_model.SessionSnapshot) u64 {
    var h = std.hash.Wyhash.init(0);
    std.hash.autoHash(&h, snapshot.focused_pane_uuid);
    std.hash.autoHash(&h, snapshot.active_tab);
    std.hash.autoHash(&h, snapshot.active_float_uuid);
    for (snapshot.tabs.items) |tab| {
        std.hash.autoHash(&h, tab.focused_pane_uuid);
        std.hash.autoHash(&h, tab.focused_float_uuid);
        std.hash.autoHash(&h, tab.last_focus_kind);
    }
    return h.final();
}

pub fn addTab(
    self: anytype,
    client_id: usize,
    tab_uuid: [32]u8,
    pane_uuid: [32]u8,
    tab_index: usize,
    name: []const u8,
) !void {
    const client = self.getClient(client_id) orelse {
        core.logging.warn("ses", "client snapshot tab add failed: client {d} is not registered", .{client_id});
        return error.InvalidClient;
    };
    const snapshot = try ensureClientSessionSnapshot(self.allocator, client);
    const insert_index = @min(tab_index, snapshot.tabs.items.len);

    var pane_iter = snapshot.panes.iterator();
    while (pane_iter.next()) |entry| {
        if (entry.value_ptr.parent_tab) |parent| {
            if (parent >= insert_index) {
                entry.value_ptr.parent_tab = parent + 1;
            }
        }
    }
    for (snapshot.floats.items) |*float_state| {
        if (float_state.parent_tab) |parent| {
            if (parent >= insert_index) {
                float_state.parent_tab = parent + 1;
            }
        }
        // Keep the per-tab-index visibility mask aligned with the shift.
        float_state.tab_visible = snapshot_mod.shiftTabVisibleForInsert(float_state.tab_visible, insert_index);
    }

    const root = try snapshot.allocator.create(session_model.SessionLayoutNode);
    errdefer snapshot.allocator.destroy(root);
    root.* = .{ .pane = pane_uuid };

    var tab = session_model.SessionTab{
        .uuid = tab_uuid,
        .name = try snapshot.allocator.dupe(u8, name),
        .root = root,
        .focused_pane_uuid = pane_uuid,
        .last_focus_kind = .split,
        .allocator = snapshot.allocator,
    };
    errdefer tab.deinit();

    try snapshot.tabs.insert(snapshot.allocator, insert_index, tab);
    try snapshot.panes.put(pane_uuid, .{
        .uuid = pane_uuid,
        .kind = .split,
        .parent_tab = insert_index,
    });
    snapshot.tab_counter +%= 1;
    snapshot.active_tab = insert_index;
    snapshot.active_float_uuid = null;
    snapshot.focused_pane_uuid = pane_uuid;
    self.store.markDirty();
}

pub fn renameTab(
    self: anytype,
    client_id: usize,
    tab_uuid: [32]u8,
    name: []const u8,
) void {
    const client = self.getClient(client_id) orelse {
        core.logging.warn("ses", "client snapshot tab rename skipped: client {d} is not registered", .{client_id});
        return;
    };
    const snapshot = ensureClientSessionSnapshot(self.allocator, client) catch |err| {
        core.logging.logError("ses", "failed to ensure client session snapshot for tab rename", err);
        return;
    };
    for (snapshot.tabs.items) |*tab| {
        if (std.mem.eql(u8, &tab.uuid, &tab_uuid)) {
            const owned = snapshot.allocator.dupe(u8, name) catch |err| {
                core.logging.logError("ses", "failed to allocate renamed tab name", err);
                return;
            };
            snapshot.allocator.free(tab.name);
            tab.name = owned;
            self.store.markDirty();
            return;
        }
    }
    core.logging.warn("ses", "client snapshot tab rename skipped: tab UUID is not in snapshot", .{});
}

pub fn moveTab(
    self: anytype,
    client_id: usize,
    tab_uuid: [32]u8,
    target_idx_raw: u16,
) void {
    const client = self.getClient(client_id) orelse {
        core.logging.warn("ses", "client snapshot tab move skipped: client {d} is not registered", .{client_id});
        return;
    };
    const snapshot = ensureClientSessionSnapshot(self.allocator, client) catch |err| {
        core.logging.logError("ses", "failed to ensure client session snapshot for tab move", err);
        return;
    };
    if (snapshot.tabs.items.len <= 1) return;

    var found_idx: ?usize = null;
    for (snapshot.tabs.items, 0..) |tab, idx| {
        if (std.mem.eql(u8, &tab.uuid, &tab_uuid)) {
            found_idx = idx;
            break;
        }
    }
    const from_idx = found_idx orelse {
        core.logging.warn("ses", "client snapshot tab move skipped: tab UUID is not in snapshot", .{});
        return;
    };
    const to_idx = @min(@as(usize, target_idx_raw), snapshot.tabs.items.len - 1);
    if (from_idx == to_idx) return;

    const moved = snapshot.tabs.orderedRemove(from_idx);
    snapshot.tabs.insertAssumeCapacity(to_idx, moved);
    snapshot.active_tab = session_model.remapTabIndexForMove(snapshot.active_tab, from_idx, to_idx);

    var pane_iter = snapshot.panes.iterator();
    while (pane_iter.next()) |entry| {
        if (entry.value_ptr.parent_tab) |parent| {
            entry.value_ptr.parent_tab = session_model.remapTabIndexForMove(parent, from_idx, to_idx);
        }
    }
    for (snapshot.floats.items) |*float_state| {
        if (float_state.parent_tab) |parent| {
            float_state.parent_tab = session_model.remapTabIndexForMove(parent, from_idx, to_idx);
        }
        float_state.tab_visible = session_model.remapTabVisibleForMove(float_state.tab_visible, from_idx, to_idx);
    }

    self.store.markDirty();
}

pub fn removeTab(
    self: anytype,
    client_id: usize,
    tab_uuid: [32]u8,
    active_tab_hint: ?u16,
) void {
    const client = self.getClient(client_id) orelse {
        core.logging.warn("ses", "client snapshot tab removal skipped: client {d} is not registered", .{client_id});
        return;
    };
    const snapshot = ensureClientSessionSnapshot(self.allocator, client) catch |err| {
        core.logging.logError("ses", "failed to ensure client session snapshot for tab removal", err);
        return;
    };

    var removed_index: ?usize = null;
    for (snapshot.tabs.items, 0..) |tab, idx| {
        if (std.mem.eql(u8, &tab.uuid, &tab_uuid)) {
            removed_index = idx;
            break;
        }
    }
    const idx = removed_index orelse {
        core.logging.warn("ses", "client snapshot tab removal skipped: tab UUID is not in snapshot", .{});
        return;
    };

    var removed = snapshot.tabs.orderedRemove(idx);
    removed.deinit();
    self.store.markDirty();

    var remove_pane_uuids: std.ArrayList([32]u8) = .empty;
    defer remove_pane_uuids.deinit(self.allocator);

    var pane_iter = snapshot.panes.iterator();
    while (pane_iter.next()) |entry| {
        if (entry.value_ptr.parent_tab) |parent| {
            if (parent == idx) {
                remove_pane_uuids.append(self.allocator, entry.key_ptr.*) catch |err| {
                    core.logging.logError("ses", "failed to collect pane for tab removal", err);
                };
            } else if (parent > idx) {
                entry.value_ptr.parent_tab = parent - 1;
            }
        }
    }
    for (remove_pane_uuids.items) |pane_uuid| {
        _ = snapshot.panes.remove(pane_uuid);
    }

    var float_index: usize = 0;
    while (float_index < snapshot.floats.items.len) {
        const float_state = &snapshot.floats.items[float_index];
        if (float_state.parent_tab) |parent| {
            if (parent == idx) {
                _ = snapshot.floats.orderedRemove(float_index);
                continue;
            } else if (parent > idx) {
                float_state.parent_tab = parent - 1;
            }
        }
        float_state.tab_visible = snapshot_mod.shiftTabVisibleForRemove(float_state.tab_visible, idx);
        float_index += 1;
    }

    if (snapshot.tabs.items.len == 0) {
        snapshot.active_tab = 0;
        snapshot.active_float_uuid = null;
        snapshot.focused_pane_uuid = null;
        return;
    }

    if (active_tab_hint) |hint| {
        const new_active: usize = @intCast(hint);
        snapshot.active_tab = @min(new_active, snapshot.tabs.items.len - 1);
    } else if (snapshot.active_tab > idx) {
        snapshot.active_tab -= 1;
    } else if (snapshot.active_tab >= snapshot.tabs.items.len) {
        snapshot.active_tab = snapshot.tabs.items.len - 1;
    }

    if (snapshot.active_float_uuid) |active_float_uuid| {
        const keep = blk: {
            if (!snapshot.panes.contains(active_float_uuid)) break :blk false;
            for (snapshot.floats.items) |f| {
                if (!std.mem.eql(u8, &f.pane_uuid, &active_float_uuid)) continue;
                if (f.parent_tab) |pt| break :blk pt == snapshot.active_tab and f.visible;
                if (snapshot.active_tab >= 64) break :blk false;
                break :blk (f.tab_visible & (@as(u64, 1) << @intCast(snapshot.active_tab))) != 0;
            }
            break :blk false;
        };
        if (!keep) {
            snapshot.active_float_uuid = null;
        }
    }
    snapshot.focused_pane_uuid = if (snapshot.active_float_uuid) |float_uuid|
        float_uuid
    else
        snapshot.tabs.items[snapshot.active_tab].focused_pane_uuid;
}

fn findSnapshotTabIndex(snapshot: *session_model.SessionSnapshot, tab_uuid: [32]u8) ?usize {
    for (snapshot.tabs.items, 0..) |tab, idx| {
        if (std.mem.eql(u8, tab.uuid[0..], tab_uuid[0..])) return idx;
    }
    return null;
}

fn setSnapshotActiveTab(snapshot: *session_model.SessionSnapshot, active_tab: u16) void {
    if (snapshot.tabs.items.len == 0) {
        snapshot.active_tab = 0;
        return;
    }
    snapshot.active_tab = @min(@as(usize, @intCast(active_tab)), snapshot.tabs.items.len - 1);
}

fn setSnapshotSplitFocus(
    snapshot: *session_model.SessionSnapshot,
    tab_index: usize,
    focused_pane_uuid: ?[32]u8,
) void {
    if (tab_index < snapshot.tabs.items.len) {
        snapshot.tabs.items[tab_index].focused_pane_uuid = focused_pane_uuid;
        snapshot.tabs.items[tab_index].last_focus_kind = .split;
    }
    snapshot.active_float_uuid = null;
    snapshot.focused_pane_uuid = focused_pane_uuid;
}

pub fn splitPane(
    self: anytype,
    client_id: usize,
    tab_uuid: [32]u8,
    source_pane_uuid: [32]u8,
    new_pane_uuid: [32]u8,
    active_tab: u16,
    focused_pane_uuid: ?[32]u8,
    dir: session_model.SessionSplitDir,
) !void {
    const client = self.getClient(client_id) orelse {
        core.logging.warn("ses", "client snapshot split-pane failed: client {d} is not registered", .{client_id});
        return error.InvalidClient;
    };
    const snapshot = try ensureClientSessionSnapshot(self.allocator, client);
    const tab_index = findSnapshotTabIndex(snapshot, tab_uuid) orelse return error.InvalidLayout;
    const root = snapshot.tabs.items[tab_index].root orelse return error.InvalidLayout;

    if (!try session_model.splitPaneInLayout(
        snapshot.allocator,
        root,
        source_pane_uuid,
        new_pane_uuid,
        dir,
    )) {
        return error.InvalidLayout;
    }

    try snapshot.panes.put(new_pane_uuid, .{
        .uuid = new_pane_uuid,
        .kind = .split,
        .parent_tab = tab_index,
    });

    setSnapshotActiveTab(snapshot, active_tab);
    setSnapshotSplitFocus(snapshot, tab_index, focused_pane_uuid);
    self.store.markDirty();
}

pub fn replaceSplitPane(
    self: anytype,
    client_id: usize,
    tab_uuid: [32]u8,
    old_pane_uuid: [32]u8,
    new_pane_uuid: [32]u8,
    active_tab: u16,
    focused_pane_uuid: ?[32]u8,
) !void {
    const client = self.getClient(client_id) orelse {
        core.logging.warn("ses", "client snapshot split-pane replacement failed: client {d} is not registered", .{client_id});
        return error.InvalidClient;
    };
    const snapshot = try ensureClientSessionSnapshot(self.allocator, client);
    const tab_index = findSnapshotTabIndex(snapshot, tab_uuid) orelse return error.InvalidLayout;
    const root = snapshot.tabs.items[tab_index].root orelse return error.InvalidLayout;

    if (!session_model.replacePaneUuidInLayout(root, old_pane_uuid, new_pane_uuid)) {
        return error.InvalidLayout;
    }

    var new_pane_state = snapshot.panes.get(old_pane_uuid) orelse session_model.SessionPane{
        .uuid = new_pane_uuid,
        .kind = .split,
        .parent_tab = tab_index,
    };
    _ = snapshot.panes.remove(old_pane_uuid);
    new_pane_state.uuid = new_pane_uuid;
    new_pane_state.kind = .split;
    new_pane_state.parent_tab = tab_index;
    try snapshot.panes.put(new_pane_uuid, new_pane_state);

    setSnapshotActiveTab(snapshot, active_tab);
    setSnapshotSplitFocus(snapshot, tab_index, focused_pane_uuid);
    self.store.markDirty();
}

pub fn setSplitRatio(
    self: anytype,
    client_id: usize,
    tab_uuid: [32]u8,
    active_tab: u16,
    first_anchor_uuid: [32]u8,
    second_anchor_uuid: [32]u8,
    ratio: f32,
) !void {
    const client = self.getClient(client_id) orelse {
        core.logging.warn("ses", "client snapshot split-ratio update failed: client {d} is not registered", .{client_id});
        return error.InvalidClient;
    };
    const snapshot = try ensureClientSessionSnapshot(self.allocator, client);
    const tab_index = findSnapshotTabIndex(snapshot, tab_uuid) orelse return error.InvalidLayout;
    const root = snapshot.tabs.items[tab_index].root orelse return error.InvalidLayout;

    if (!session_model.setSplitRatioByAnchors(root, first_anchor_uuid, second_anchor_uuid, ratio)) {
        return error.InvalidLayout;
    }

    setSnapshotActiveTab(snapshot, active_tab);
    self.store.markDirty();
}

pub fn syncFloat(
    self: anytype,
    client_id: usize,
    pane_uuid: [32]u8,
    active_tab_hint: ?u16,
    parent_tab_hint: ?u16,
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
    parent_float: ?[32]u8,
    family_index: u8,
) !void {
    const client = self.getClient(client_id) orelse {
        core.logging.warn("ses", "client snapshot float sync failed: client {d} is not registered", .{client_id});
        return error.InvalidClient;
    };
    const snapshot = try ensureClientSessionSnapshot(self.allocator, client);

    const parent_tab: ?usize = if (parent_tab_hint) |hint| @intCast(hint) else null;
    try snapshot.panes.put(pane_uuid, .{
        .uuid = pane_uuid,
        .kind = .float,
        .parent_tab = parent_tab,
        .sticky = sticky,
        .is_pwd = is_pwd,
        .float_key = float_key,
    });

    const float_state = session_model.SessionFloat{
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
        .parent_float = parent_float,
        .family_index = family_index,
    };

    for (snapshot.floats.items) |*existing| {
        if (std.mem.eql(u8, &existing.pane_uuid, &pane_uuid)) {
            existing.* = float_state;
            break;
        }
    } else {
        try snapshot.floats.append(snapshot.allocator, float_state);
    }

    const effective_tab: usize = if (active_tab_hint) |hint| blk: {
        const tab_idx: usize = @intCast(hint);
        break :blk if (tab_idx < snapshot.tabs.items.len) tab_idx else snapshot.active_tab;
    } else snapshot.active_tab;

    const visible_on_active_tab = if (parent_tab) |pt|
        pt == effective_tab and visible
    else if (effective_tab < 64)
        (tab_visible & (@as(u64, 1) << @intCast(effective_tab))) != 0
    else
        false;

    for (snapshot.tabs.items, 0..) |*tab, ti| {
        const visible_on_ti = if (parent_tab) |pt|
            pt == ti and visible
        else if (ti < 64)
            (tab_visible & (@as(u64, 1) << @intCast(ti))) != 0
        else
            false;
        if (!visible_on_ti) {
            if (tab.focused_float_uuid) |fu| {
                if (std.mem.eql(u8, &fu, &pane_uuid)) {
                    tab.focused_float_uuid = null;
                    if (tab.last_focus_kind == .float) tab.last_focus_kind = .split;
                }
            }
        }
    }

    if (active and visible_on_active_tab) {
        if (active_tab_hint) |hint| {
            const tab_idx: usize = @intCast(hint);
            if (tab_idx < snapshot.tabs.items.len) {
                snapshot.active_tab = tab_idx;
            }
        }
        if (effective_tab < snapshot.tabs.items.len) {
            snapshot.tabs.items[effective_tab].focused_float_uuid = pane_uuid;
            snapshot.tabs.items[effective_tab].last_focus_kind = .float;
        }
        snapshot.active_float_uuid = pane_uuid;
        snapshot.focused_pane_uuid = pane_uuid;
    } else if (!active or !visible_on_active_tab) {
        if (snapshot.active_float_uuid) |active_float_uuid| {
            if (std.mem.eql(u8, &active_float_uuid, &pane_uuid)) {
                snapshot.active_float_uuid = null;
                if (effective_tab < snapshot.tabs.items.len) {
                    snapshot.tabs.items[effective_tab].last_focus_kind = .split;
                    snapshot.focused_pane_uuid = snapshot.tabs.items[effective_tab].focused_pane_uuid;
                } else {
                    snapshot.focused_pane_uuid = null;
                }
            }
        }
    }
    self.store.markDirty();
}

pub fn removeFloat(self: anytype, client_id: usize, pane_uuid: [32]u8) void {
    const client = self.getClient(client_id) orelse {
        core.logging.warn("ses", "client snapshot float removal skipped: client {d} is not registered", .{client_id});
        return;
    };
    const snapshot = ensureClientSessionSnapshot(self.allocator, client) catch |err| {
        core.logging.logError("ses", "failed to ensure client session snapshot for float removal", err);
        return;
    };

    // Cascade-remove any sub-floats whose parent_float is `pane_uuid`.
    var fi: usize = snapshot.floats.items.len;
    while (fi > 0) {
        fi -= 1;
        const f = snapshot.floats.items[fi];
        const is_target = std.mem.eql(u8, &f.pane_uuid, &pane_uuid);
        const is_child = if (f.parent_float) |pf| std.mem.eql(u8, &pf, &pane_uuid) else false;
        if (!is_target and !is_child) continue;
        const drop_uuid = f.pane_uuid;
        _ = snapshot.floats.orderedRemove(fi);
        if (snapshot.panes.get(drop_uuid)) |pane| {
            if (pane.kind == .float) _ = snapshot.panes.remove(drop_uuid);
        }
        for (snapshot.tabs.items) |*tab| {
            if (tab.focused_float_uuid) |fu| {
                if (std.mem.eql(u8, &fu, &drop_uuid)) {
                    tab.focused_float_uuid = null;
                    if (tab.last_focus_kind == .float) tab.last_focus_kind = .split;
                }
            }
        }
        if (snapshot.active_float_uuid) |af| {
            if (std.mem.eql(u8, &af, &drop_uuid)) snapshot.active_float_uuid = null;
        }
        if (snapshot.focused_pane_uuid) |fp| {
            if (std.mem.eql(u8, &fp, &drop_uuid)) {
                snapshot.focused_pane_uuid = if (snapshot.active_tab < snapshot.tabs.items.len)
                    snapshot.tabs.items[snapshot.active_tab].focused_pane_uuid
                else
                    null;
            }
        }
    }
    if (snapshot.panes.get(pane_uuid)) |pane| {
        if (pane.kind == .float) {
            _ = snapshot.panes.remove(pane_uuid);
        }
    }
    for (snapshot.tabs.items) |*tab| {
        if (tab.focused_float_uuid) |fu| {
            if (std.mem.eql(u8, &fu, &pane_uuid)) {
                tab.focused_float_uuid = null;
                if (tab.last_focus_kind == .float) tab.last_focus_kind = .split;
            }
        }
    }
    if (snapshot.active_float_uuid) |active_float_uuid| {
        if (std.mem.eql(u8, &active_float_uuid, &pane_uuid)) {
            snapshot.active_float_uuid = null;
        }
    }
    if (snapshot.focused_pane_uuid) |focused_pane_uuid| {
        if (std.mem.eql(u8, &focused_pane_uuid, &pane_uuid)) {
            snapshot.focused_pane_uuid = if (snapshot.active_tab < snapshot.tabs.items.len)
                snapshot.tabs.items[snapshot.active_tab].focused_pane_uuid
            else
                null;
        }
    }
    self.store.markDirty();
}
