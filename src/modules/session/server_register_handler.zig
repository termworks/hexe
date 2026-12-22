//! Client registration CTL handler (frontend_register), extracted from
//! server.zig (PLAN.md 2.3 god-object split). Pure move: Server method taking
//! `*Server`, dispatched by name.
const std = @import("std");
const posix = std.posix;
const core = @import("core");
const wire = core.wire;
const ses = @import("main.zig");
const server = @import("server.zig");
const pane_spawn = @import("pane_spawn.zig");
const client_env = @import("client_env.zig");
const Server = server.Server;

pub fn handleBinaryRegister(self: *Server, fd: posix.fd_t, payload_len: u32, buf: []u8) void {
    if (payload_len < @sizeOf(wire.Register)) {
        self.skipPayloadRest();
        self.sendBinaryError(fd, "register: payload too small");
        return;
    }
    const reg = self.readPayloadStruct(wire.FrontendRegister) catch |err| {
        self.ctlStreamDesynced(fd, "mid-message read failed");
        core.logging.logError("ses", "register request read failed", err);
        self.sendBinaryError(fd, "register: read failed");
        return;
    };

    const trailing_len: usize = @as(usize, reg.name_len) + @as(usize, reg.base_root_len);
    if (trailing_len != payload_len - @sizeOf(wire.Register)) {
        self.skipPayloadRest();
        self.sendBinaryError(fd, "register: trailing payload size mismatch");
        return;
    }

    // Read trailing name and base root.
    var name_slice: []const u8 = "";
    var base_root_slice: []const u8 = "";
    if (trailing_len > 0) {
        if (trailing_len > wire.MAX_PAYLOAD_LEN) {
            // Name exceeds protocol limit - drain and reject
            self.skipPayloadRest();
            self.sendBinaryError(fd, "register: trailing payload exceeds MAX_PAYLOAD_LEN");
            return;
        }
        if (trailing_len <= buf.len) {
            self.readPayloadInto(buf[0..trailing_len]) catch |err| {
                self.ctlStreamDesynced(fd, "mid-message read failed");
                core.logging.logError("ses", "register trailing payload read failed", err);
                self.sendBinaryError(fd, "register: name read failed");
                return;
            };
            name_slice = buf[0..reg.name_len];
            base_root_slice = buf[reg.name_len..trailing_len];
        } else {
            // Name too large for buffer - drain bytes to keep stream aligned, then reject
            self.skipPayloadRest();
            self.sendBinaryError(fd, "register: trailing payload too long for buffer");
            return;
        }
    }

    // Convert 32-byte hex session_id to 16-byte binary.
    const session_id = core.uuid.hexToBin(reg.session_id) orelse {
        self.sendBinaryError(fd, "register: invalid session_id hex");
        return;
    };

    // Find or create client.
    const client_id = self.findClientForCtlFd(fd) orelse blk: {
        const cid = self.ses_state.addClient(fd) catch |err| {
            core.logging.logError("ses", "register failed to add client", err);
            self.sendBinaryError(fd, "register: addClient failed");
            return;
        };
        break :blk cid;
    };

    // Resolve session name to ensure uniqueness (avoid collisions with detached sessions)
    const resolved_name: ?[]u8 = if (name_slice.len > 0)
        self.ses_state.resolveSessionName(name_slice, client_id, session_id) catch |err| {
            core.logging.logError("ses", "failed to resolve client session name", err);
            self.sendBinaryError(fd, "register: session name resolution failed");
            return;
        }
    else
        null;
    defer if (resolved_name) |rn| self.allocator.free(rn);

    if (self.ses_state.getClient(client_id)) |client| {
        if (client.session_id) |old_sid| {
            if (!std.mem.eql(u8, &old_sid, &session_id) and !self.ses_state.store.detached_sessions.contains(old_sid)) {
                client_env.removeSnapshot(self.allocator, old_sid);
            }
        }
        client.keepalive = (reg.keepalive != 0);
        client.session_id = session_id;
        client.pending_reattach_session_id = null;
        client.mux_ctl_fd = fd;
        client.frontend_kind = reg.frontend_kind;
        client.transport_kind = reg.transport_kind;
        client.capability_flags = reg.capability_flags;
        if (base_root_slice.len > 0) {
            const owned_root = client.allocator.dupe(u8, base_root_slice) catch |err| {
                core.logging.logError("ses", "failed to store frontend base root", err);
                self.sendBinaryError(fd, "register: base root allocation failed");
                return;
            };
            if (client.base_root) |old| client.allocator.free(old);
            client.base_root = owned_root;
            if (client.session_snapshot) |*snapshot| {
                if (snapshot.base_root) |old| snapshot.allocator.free(old);
                snapshot.base_root = snapshot.allocator.dupe(u8, base_root_slice) catch |err| {
                    core.logging.logError("ses", "failed to store snapshot base root", err);
                    self.sendBinaryError(fd, "register: snapshot base root allocation failed");
                    return;
                };
            }
        }
        // Replaced on every register, so a reattach refreshes the session's
        // environment instead of keeping the one it was first opened with. A
        // failed read leaves the previous value alone rather than dropping the
        // session back onto the daemon's environment.
        if (pane_spawn.readFrontendEnv(client.allocator, reg.frontend_pid)) |raw_blob| {
            const env_blob = appendCapabilityExtOscEnv(client.allocator, raw_blob, reg.capability_flags);
            if (client.session_env) |old| client.allocator.free(old);
            client.session_env = env_blob;
            client_env.writeSnapshot(self.allocator, session_id, env_blob);
            ses.debugLog("register: session env captured from pid={d} ({d} bytes)", .{ reg.frontend_pid, env_blob.len });
        }
        // Store the resolved name (duplicated since resolved_name will be freed)
        if (resolved_name) |rn| {
            const owned_name = client.allocator.dupe(u8, rn) catch |err| {
                core.logging.logError("ses", "failed to store resolved client session name", err);
                self.sendBinaryError(fd, "register: session name allocation failed");
                return;
            };
            if (client.session_name) |old| client.allocator.free(old);
            client.session_name = owned_name;
            if (client.session_snapshot) |*snapshot| {
                if (snapshot.allocator.dupe(u8, rn)) |snap_name| {
                    snapshot.allocator.free(snapshot.session_name);
                    snapshot.session_name = snap_name;
                } else |_| {}
            }
        } else {
            if (client.session_name) |old| client.allocator.free(old);
            client.session_name = null;
        }
    }

    // If this session_id matches a detached session, the frontend has successfully
    // restored it — remove the detached entry now.
    self.ses_state.removeDetachedSession(session_id);

    // Transaction log: reattach commit
    const hex_id: [32]u8 = std.fmt.bytesToHex(&session_id, .lower);
    self.ses_state.persistence.txlog.write(.reattach_commit, session_id, &hex_id) catch |err| {
        core.logging.logError("ses", "failed to write reattach_commit txlog entry", err);
    };

    // Release session lock (set during reattach in completeReattach)
    self.ses_state.releaseSessionLock(session_id);

    const final_name = resolved_name orelse name_slice;
    ses.debugLog("registered: session={s} name={s} (requested={s}) client_id={d} frontend_kind={d} transport_kind={d} caps=0x{x}", .{
        reg.session_id[0..8],
        final_name,
        name_slice,
        client_id,
        reg.frontend_kind,
        reg.transport_kind,
        reg.capability_flags,
    });

    // Send Registered response with resolved name
    const resp = wire.FrontendRegistered{ .name_len = @intCast(final_name.len) };
    self.replyOrCloseWithTrail(fd, .registered, std.mem.asBytes(&resp), final_name);
}

/// Check if a NUL-delimited environment blob contains a truthy `NO_OSC44XXX`.
fn blobHasNoOsc44xxx(raw_blob: []const u8) bool {
    var val: ?[]const u8 = null;
    var it = std.mem.splitScalar(u8, raw_blob, 0);
    while (it.next()) |entry| {
        if (std.mem.startsWith(u8, entry, "NO_OSC44XXX=")) {
            val = entry["NO_OSC44XXX=".len..];
        }
    }
    return core.outer_caps.OuterExtOscCaps.isDisabledValue(val);
}

/// Append outer OSC 44xxx capability bits to the frontend's env blob.
fn appendCapabilityExtOscEnv(allocator: std.mem.Allocator, raw_blob: []u8, cap_flags: u32) []u8 {
    if (core.outer_caps.OuterExtOscCaps.isDisabled() or blobHasNoOsc44xxx(raw_blob)) return raw_blob;
    const has_44200 = (cap_flags & wire.FrontendCapabilityFlag.ext_osc_44200) != 0;
    const caps: core.outer_caps.OuterExtOscCaps = .{
        .has_44104 = (cap_flags & wire.FrontendCapabilityFlag.ext_osc_44104) != 0,
        .has_44200 = has_44200,
        .has_44205 = has_44200 and (cap_flags & wire.FrontendCapabilityFlag.ext_osc_44205) != 0,
        .has_44300 = has_44200 and (cap_flags & wire.FrontendCapabilityFlag.ext_osc_44300) != 0,
        .has_44500 = (cap_flags & wire.FrontendCapabilityFlag.ext_osc_44500) != 0,
        .has_44600 = has_44200 and (cap_flags & wire.FrontendCapabilityFlag.ext_osc_44600) != 0,
    };
    var spec_buf: [256]u8 = undefined;
    const spec = caps.childExtOscSpec(&spec_buf);
    const prefix = "TERM_EXT_OSC=";
    const need_sep = raw_blob.len > 0 and raw_blob[raw_blob.len - 1] != 0;
    const extra_len = (if (need_sep) @as(usize, 1) else 0) + prefix.len + spec.len + 1;
    const out = allocator.alloc(u8, raw_blob.len + extra_len) catch return raw_blob;
    @memcpy(out[0..raw_blob.len], raw_blob);
    var pos = raw_blob.len;
    if (need_sep) {
        out[pos] = 0;
        pos += 1;
    }
    @memcpy(out[pos .. pos + prefix.len], prefix);
    pos += prefix.len;
    @memcpy(out[pos .. pos + spec.len], spec);
    pos += spec.len;
    out[pos] = 0;
    allocator.free(raw_blob);
    return out;
}
