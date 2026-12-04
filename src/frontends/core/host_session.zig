const std = @import("std");
const core = @import("core");

const controller_mod = @import("controller.zig");
const events = @import("events.zig");
const ses_events = @import("ses_events.zig");
const view_model = @import("view_model.zig");

/// Frontend-neutral host session backed by `SessionController`.
///
/// Wraps `SessionController` with the `HostEvent` adapter used by web,
/// syslink, and headless protocol loops.
pub const FrontendHostSession = struct {
    controller: controller_mod.SessionController,
    runtime: *core.FrontendRuntime,

    pub fn initExisting(allocator: std.mem.Allocator, runtime: *core.FrontendRuntime) FrontendHostSession {
        return .{
            .controller = controller_mod.SessionController.initExisting(allocator, runtime),
            .runtime = runtime,
        };
    }

    pub fn create(
        allocator: std.mem.Allocator,
        session_id: [32]u8,
        session_name: []const u8,
        frontend_kind: core.FrontendKind,
        transport: core.FrontendTransport,
    ) !FrontendHostSession {
        const ctrl = try controller_mod.SessionController.create(
            allocator,
            session_id,
            session_name,
            frontend_kind,
            transport,
        );
        return .{
            .controller = ctrl,
            .runtime = ctrl.runtime,
        };
    }

    pub fn deinit(self: *FrontendHostSession) void {
        self.controller.deinit();
        self.* = undefined;
    }

    pub fn attach(self: *FrontendHostSession) !core.FrontendRuntime.StartupAttachResult {
        return self.controller.attach();
    }

    pub fn refreshViewFromRuntime(self: *FrontendHostSession) !void {
        try self.controller.refreshViewFromRuntime();
    }

    pub fn currentView(self: *FrontendHostSession) ?*view_model.SessionView {
        if (self.controller.view) |*v| return v;
        return null;
    }

    pub fn applyPendingRuntimeEvents(self: *FrontendHostSession) view_model.RuntimeEventApplyResult {
        if (self.controller.view) |*view| {
            return ses_events.applyPendingRuntimeEvents(view, self.runtime);
        }
        return .{};
    }

    pub fn applyHostEvent(self: *FrontendHostSession, event: events.HostEvent) !void {
        switch (event) {
            .tick => {
                _ = try self.controller.tick();
                _ = self.controller.pollVtFrames(64) catch 0;
            },
            .resize => |sz| {
                if (self.controller.focusedPane()) |pane| {
                    _ = try self.controller.resizePane(pane.uuid, sz.cols, sz.rows, 0, 0);
                }
            },
            .input_bytes => |bytes| {
                if (self.controller.focusedPane()) |pane| {
                    _ = self.controller.writePaneInput(pane.uuid, bytes);
                }
            },
            .paste => |bytes| {
                if (self.controller.focusedPane()) |pane| {
                    _ = self.controller.writePaneInput(pane.uuid, bytes);
                }
            },
            .close_requested => {
                self.runtime.requestExplicitDetachStop();
            },
            .connection_lost => {
                self.runtime.requestFrontendDisconnectStop();
            },
            .key, .mouse => {},
        }
    }

    pub fn takeStopRequest(self: *FrontendHostSession) ?events.StopRequest {
        return self.controller.takeStopRequest();
    }
};

test "FrontendHostSession maps generic host close/loss to stop requests" {
    const allocator = std.testing.allocator;
    var session = try FrontendHostSession.create(
        allocator,
        @splat('h'),
        "host",
        .web,
        .{ .local_ipc = .{ .autostart_ses = false } },
    );
    defer session.deinit();

    try session.applyHostEvent(.close_requested);
    const close = session.takeStopRequest().?;
    try std.testing.expectEqual(events.StopKind.explicit_detach, close.kind);

    try session.applyHostEvent(.{ .connection_lost = .transport_lost });
    const lost = session.takeStopRequest().?;
    try std.testing.expectEqual(events.StopKind.frontend_disconnect, lost.kind);
}

test "FrontendHostSession routes resize and input host events to focused pane" {
    const allocator = std.testing.allocator;
    var session = try FrontendHostSession.create(
        allocator,
        @splat('v'),
        "view",
        .web,
        .{ .local_ipc = .{ .autostart_ses = false } },
    );
    defer session.deinit();

    const p1 = "11111111111111111111111111111111".*;
    try session.controller.loadSessionViewJson(
        \\{"uuid":"vvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvv","session_name":"view","active_tab":0,"focused_pane_uuid":"11111111111111111111111111111111","tabs":[{"uuid":"tttttttttttttttttttttttttttttttt","name":"main","focused_pane_uuid":"11111111111111111111111111111111","layout":{"type":"pane","uuid":"11111111111111111111111111111111"}}],"panes":[{"uuid":"11111111111111111111111111111111","kind":"split","parent_tab":0}],"floats":[]}
    );
    _ = try session.controller.registerPane(p1, 5, 80, 24);
    try session.applyHostEvent(.{ .resize = .{ .cols = 100, .rows = 30 } });
    const pane = session.controller.findPane(p1).?;
    try std.testing.expectEqual(@as(u16, 100), pane.cols);
    try std.testing.expectEqual(@as(u16, 30), pane.rows);
    try std.testing.expect(session.currentView() != null);
    try std.testing.expectEqualStrings("view", session.currentView().?.session_name);
}
