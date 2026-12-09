const std = @import("std");

/// Panic without unwinding the stack -- in release builds only.
///
/// The default handler parses DWARF to print a trace: `Dwarf.open`,
/// `runLineNumberProgram`, `ElfModule.load`, `unwindFrameDwarf` and the rest,
/// 179 KB of it. A release binary is stripped, so there are no symbols for any
/// of that to resolve against and the trace it works so hard to build comes out
/// as bare addresses. The message is the part worth keeping.
///
/// Debug builds keep the full handler, because there the symbols are present
/// and the trace is the whole point.
pub const panic = if (@import("builtin").mode == .debug)
    std.debug.FullPanic(std.debug.defaultPanic)
else
    std.debug.simple_panic;

const yazap = @import("yazap");
const core = @import("core");
const frontend_core = @import("frontend_core");
const ipc = core.ipc;
const terminal = @import("terminal");
const web_frontend = @import("web");
const syslink_frontend = @import("syslink");
const gui_frontend = @import("gui");
const ses = @import("ses");
const pod = @import("pod");
const shell_hooks = @import("shp");
const pop_handlers = @import("pop_handlers.zig");
const help = @import("help.zig");
const cli_ui = core.cli_ui;
// The subcommands are their own module so they can be built for size: they run
// once and exit, where the frontend they sit in front of has to keep up with a
// pane. See `cold` in build.zig.
const commands = @import("cli_commands");
const cli_cmds = commands.com;
const profile_cmds = commands.profile;
const palette_cmds = commands.palette;
const api_cmd_impl = commands.api;
const config_validate = commands.config_validate;
const ses_export = commands.ses_export;
const ses_pipe = commands.ses_pipe;
const ses_serve_http = commands.ses_serve_http;
const ses_stats = commands.ses_stats;

const App = yazap.App;
const Arg = yazap.Arg;
const print = std.debug.print;

pub const std_options: std.Options = .{
    .log_level = .debug,
    .logFn = core.logging.stdLogFn,
};

fn setEnvVar(key: []const u8, value: []const u8) void {
    if (key.len == 0 or value.len == 0) return;
    core.compat.setEnvVar(key, value);
}

fn hasInstanceEnv() bool {
    if (core.compat.getenv("HEXE_INSTANCE")) |v| {
        return v.len > 0;
    }
    return false;
}

fn setInstanceFromCli(name: []const u8) void {
    if (name.len == 0) return;
    setEnvVar("HEXE_INSTANCE", name);
}

fn setTestOnlyEnv() void {
    setEnvVar("HEXE_TEST_ONLY", "1");
}

fn setGeneratedTestInstance() void {
    const uuid = ipc.generateUuid();
    var buf: [16]u8 = undefined;
    @memcpy(buf[0..5], "test-");
    @memcpy(buf[5..13], uuid[0..8]);
    setEnvVar("HEXE_INSTANCE", buf[0..13]);
    setTestOnlyEnv();
    const p = cli_ui.Palette.forStderr();
    print("{s}•{s} test instance: {s}{s}{s}\n", .{ p.accent, p.reset, p.bold, buf[0..13], p.reset });
}

fn parseOptionalI64(value: ?[]const u8, field_name: []const u8) !i64 {
    if (value) |raw| {
        return std.fmt.parseInt(i64, raw, 10) catch {
            cli_ui.printErr("invalid integer for --{s}: {s}", .{ field_name, raw });
            return error.InvalidArgument;
        };
    }
    return 0;
}

/// Parse a `--timeout` in milliseconds. Returns i32 because that is what the
/// popup wire carries: parsing as i64 and `@intCast`ing later turns an
/// out-of-range value into a wrapped negative timeout under ReleaseFast.
fn parseOptionalTimeoutMs(value: ?[]const u8) !i32 {
    const raw = value orelse return 0;
    const ms = std.fmt.parseInt(i64, raw, 10) catch {
        cli_ui.printErr("invalid integer for --timeout: {s}", .{raw});
        return error.InvalidArgument;
    };
    if (ms < 0 or ms > std.math.maxInt(i32)) {
        cli_ui.printErr("--timeout out of range (0..{d} ms): {s}", .{ std.math.maxInt(i32), raw });
        return error.InvalidArgument;
    }
    return @intCast(ms);
}

fn parseOptionalU16(value: ?[]const u8, field_name: []const u8) !u16 {
    const raw = value orelse return 0;
    const v = std.fmt.parseInt(u16, raw, 10) catch {
        cli_ui.printErr("invalid positive integer for --{s}: {s}", .{ field_name, raw });
        return error.InvalidArgument;
    };
    if (v == 0) {
        cli_ui.printErr("--{s} must be greater than 0", .{field_name});
        return error.InvalidArgument;
    }
    return v;
}

fn parseOptionalPositiveF64(value: ?[]const u8) !?f64 {
    const raw = value orelse return null;
    const v = std.fmt.parseFloat(f64, raw) catch {
        cli_ui.printErr("invalid number for --idle-time-limit: {s}", .{raw});
        return error.InvalidArgument;
    };
    if (!std.math.isFinite(v) or v <= 0) {
        cli_ui.printErr("--idle-time-limit must be a positive number: {s}", .{raw});
        return error.InvalidArgument;
    }
    return v;
}

fn parseCliLogLevel(value: ?[]const u8) !?core.logging.Level {
    if (value) |raw| {
        const level = core.logging.parseLevel(raw) orelse {
            cli_ui.printErr("invalid --log level '{s}' (use trace|debug|info|warn|err)", .{raw});
            return error.InvalidArgument;
        };
        return level;
    }
    return null;
}

fn printFrontendViewSummary(kind: []const u8, view: *const frontend_core.SessionView) void {
    const p = cli_ui.Palette.forStderr();
    print("{s}{s}{s} frontend snapshot{s}\n", .{ p.bold, p.accent, kind, p.reset });
    print("  {s}session:{s}   {s}{s}{s} {s}name={s}{s}{s}{s}\n", .{
        p.dim, p.reset, p.muted, view.session_uuid[0..8], p.reset,
        p.dim, p.reset, p.bold,  view.session_name,       p.reset,
    });
    if (view.base_root) |root| {
        print("  {s}base_root:{s} {s}{s}{s}\n", .{ p.dim, p.reset, p.accent, root, p.reset });
    } else {
        print("  {s}base_root:{s} {s}-{s}\n", .{ p.dim, p.reset, p.muted, p.reset });
    }
    print("  {s}active_tab:{s} {d}  {s}tabs:{s} {d}  {s}panes:{s} {d}  {s}floats:{s} {d}\n", .{
        p.dim, p.reset, view.active_tab,
        p.dim, p.reset, view.tabs.items.len,
        p.dim, p.reset, view.panes.items.len,
        p.dim, p.reset, view.floats.items.len,
    });
    for (view.tabs.items, 0..) |tab, idx| {
        print("    {s}tab[{d}]:{s} {s}{s}{s} name={s}{s}{s} layout={}\n", .{
            p.info, idx, p.reset, p.muted, tab.uuid[0..8], p.reset, p.bold, tab.name, p.reset, tab.hasLayout(),
        });
    }
    for (view.panes.items, 0..) |pane, idx| {
        print("    {s}pane[{d}]:{s} {s}{s}{s} kind={s} parent_tab={?d} sticky={} pwd={} key={d}\n", .{
            p.success,
            idx,
            p.reset,
            p.muted,
            pane.uuid[0..8],
            p.reset,
            @tagName(pane.kind),
            pane.parent_tab,
            pane.sticky,
            pane.is_pwd,
            pane.float_key,
        });
    }
}

fn runWebInspectSnapshot(allocator: std.mem.Allocator, snapshot_path: []const u8) !void {
    if (snapshot_path.len == 0) {
        cli_ui.printErr("snapshot path is required", .{});
        return error.InvalidArgument;
    }
    const json = try core.compat.readFileAlloc(allocator, snapshot_path, 16 * 1024 * 1024);
    defer allocator.free(json);

    var host = web_frontend.WebHost.init(allocator);
    defer host.deinit();
    try host.applySessionStateJson(json);
    printFrontendViewSummary("web", &host.current_view.?);
}

fn printFrontendProbeSummary(kind: []const u8, caps: frontend_core.HostCapabilities, runtime: *core.FrontendRuntime) void {
    const p = cli_ui.Palette.forStderr();
    print("{s}{s}{s} frontend probe{s}\n", .{ p.bold, p.accent, kind, p.reset });
    print("  {s}session:{s}   {s}{s}{s} {s}name={s}{s}{s}{s}\n", .{
        p.dim, p.reset, p.muted, runtime.sessionUuid()[0..8], p.reset,
        p.dim, p.reset, p.bold,  runtime.sessionName(),       p.reset,
    });
    print("  {s}base_root:{s} {s}{s}{s}\n", .{ p.dim, p.reset, p.accent, runtime.baseRoot(), p.reset });
    print("  {s}capabilities:{s}\n", .{ p.dim, p.reset });
    const CapRow = struct { name: []const u8, val: bool };
    const rows = [_]CapRow{
        .{ .name = "cell_render", .val = caps.cell_render },
        .{ .name = "pixel_render", .val = caps.pixel_render },
        .{ .name = "mouse", .val = caps.mouse },
        .{ .name = "clipboard", .val = caps.clipboard },
        .{ .name = "reconnect", .val = caps.reconnect },
        .{ .name = "remote_transport", .val = caps.remote_transport },
    };
    for (rows) |row| {
        const col: []const u8 = if (row.val) p.success else p.muted;
        print("    {s}{s}:{s} {s}{}{s}\n", .{ p.dim, row.name, p.reset, col, row.val, p.reset });
    }
}

fn runFrontendServe(
    allocator: std.mem.Allocator,
    kind: []const u8,
    frontend_kind: core.FrontendKind,
    caps: frontend_core.HostCapabilities,
    socket_path: []const u8,
    no_autostart_ses: bool,
) !void {
    var session = try frontend_core.FrontendHostSession.create(
        allocator,
        core.ipc.generateUuid(),
        kind,
        frontend_kind,
        core.FrontendTransportHelpers.resolveTransport(.{
            .socket_path = if (socket_path.len > 0) socket_path else null,
            .autostart_ses = !no_autostart_ses,
        }),
    );
    defer session.deinit();

    var startup_attach = try session.attach();
    defer startup_attach.deinit(allocator);

    print("{s} frontend serve ready\n", .{kind});
    printFrontendProbeSummary(kind, caps, session.runtime);
    if (session.currentView()) |view| printFrontendViewSummary(kind, view);
    print("{s} host protocol: tick | render | resize <cols> <rows> | close | disconnect | exit\n", .{kind});

    var in_buf: [4096]u8 = undefined;
    var stdin = std.Io.File.stdin().reader(core.compat.io(), &in_buf);
    while (true) {
        const line = stdin.interface.takeDelimiterExclusive('\n') catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        const action = frontend_core.parseHostProtocolLine(line) catch |err| {
            print("{s} protocol error: {s}\n", .{ kind, @errorName(err) });
            continue;
        };
        switch (action) {
            .host_event => |event| {
                try session.applyHostEvent(event);
                if (session.takeStopRequest()) |stop| {
                    print("{s} stop: {s} detach={}\n", .{ kind, @tagName(stop.kind), stop.detach });
                    break;
                }
            },
            .render => {
                try session.refreshViewFromRuntime();
                if (session.currentView()) |view| printFrontendViewSummary(kind, view);
            },
            .exit => break,
        }
    }
}

fn runWebProbe(allocator: std.mem.Allocator, socket_path: []const u8, no_autostart_ses: bool) !void {
    var host = web_frontend.WebHost.init(allocator);
    defer host.deinit();

    var session = try frontend_core.FrontendHostSession.create(
        allocator,
        core.ipc.generateUuid(),
        "web",
        .web,
        core.FrontendTransportHelpers.resolveTransport(.{
            .socket_path = if (socket_path.len > 0) socket_path else null,
            .autostart_ses = !no_autostart_ses,
        }),
    );
    defer session.deinit();

    var startup_attach = try session.attach();
    defer startup_attach.deinit(allocator);
    if (session.currentView()) |_| {
        host.current_view = try frontend_core.SessionView.fromRuntime(allocator, session.runtime);
    }
    printFrontendProbeSummary("web", web_frontend.WebHost.capabilities(), session.runtime);
    if (host.current_view) |*view| printFrontendViewSummary("web", view);
}

fn runWebServe(allocator: std.mem.Allocator, socket_path: []const u8, no_autostart_ses: bool) !void {
    try runFrontendServe(
        allocator,
        "web",
        .web,
        web_frontend.WebHost.capabilities(),
        socket_path,
        no_autostart_ses,
    );
}

fn runSyslinkInspectSnapshot(allocator: std.mem.Allocator, snapshot_path: []const u8) !void {
    if (snapshot_path.len == 0) {
        cli_ui.printErr("snapshot path is required", .{});
        return error.InvalidArgument;
    }
    const json = try core.compat.readFileAlloc(allocator, snapshot_path, 16 * 1024 * 1024);
    defer allocator.free(json);

    var host = syslink_frontend.SyslinkHost.init(allocator);
    defer host.deinit();
    try host.applySessionStateJson(json);
    printFrontendViewSummary("syslink", &host.current_view.?);
}

fn runSyslinkProbe(allocator: std.mem.Allocator, socket_path: []const u8, no_autostart_ses: bool) !void {
    var host = syslink_frontend.SyslinkHost.init(allocator);
    defer host.deinit();

    var session = try frontend_core.FrontendHostSession.create(
        allocator,
        core.ipc.generateUuid(),
        "syslink",
        .desktop,
        core.FrontendTransportHelpers.resolveTransport(.{
            .socket_path = if (socket_path.len > 0) socket_path else null,
            .autostart_ses = !no_autostart_ses,
        }),
    );
    defer session.deinit();

    var startup_attach = try session.attach();
    defer startup_attach.deinit(allocator);
    if (session.currentView()) |_| {
        host.current_view = try frontend_core.SessionView.fromRuntime(allocator, session.runtime);
    }
    printFrontendProbeSummary("syslink", syslink_frontend.SyslinkHost.capabilities(), session.runtime);
    if (host.current_view) |*view| printFrontendViewSummary("syslink", view);
}

fn runSyslinkServe(allocator: std.mem.Allocator, socket_path: []const u8, no_autostart_ses: bool) !void {
    try runFrontendServe(
        allocator,
        "syslink",
        .desktop,
        syslink_frontend.SyslinkHost.capabilities(),
        socket_path,
        no_autostart_ses,
    );
}

/// A profile and an instance are the SAME thing: one separate daemon with its
/// own sessions, sockets, state and config. `--instance` is the original
/// spelling (and what the tests use); `--profile` is the name users think in.
/// Both are accepted wherever either was.
fn addProfileArgs(command: *yazap.Command) !void {
    try command.addArg(Arg.singleValueOption("instance", 'I', "Profile to act on (alias of --profile)"));
    try command.addArg(Arg.singleValueOption("profile", 'P', "Profile to act on: a separate daemon and sessions"));
}

fn parseTrustMode(raw: []const u8) core.frontend_liblink_transport.TrustMode {
    if (std.mem.eql(u8, raw, "strict") or std.mem.eql(u8, raw, "yes")) return .strict;
    if (std.mem.eql(u8, raw, "insecure") or std.mem.eql(u8, raw, "no")) return .insecure_temporary;
    return .accept_new;
}

fn addRemoteCliArgs(command: *yazap.Command) !void {
    try command.addArg(Arg.singleValueOption("remote", null, "Connect to remote [user@]host[:port] over liblink"));
    try command.addArg(Arg.singleValueOption("remote-user", null, "Remote liblink user (default: $USER)"));
    try command.addArg(Arg.singleValueOption("identity", null, "Ed25519 private key path (default: ~/.ssh/id_ed25519)"));
    try command.addArg(Arg.singleValueOption("trust", null, "Host key policy: accept-new (default), strict, insecure"));
}

fn applyCliRemote(m: anytype) void {
    const raw = m.getSingleValue("remote") orelse root_remote_args.remote;
    if (raw.len == 0) {
        cli_cmds.setCliRemote(null);
        return;
    }
    const parsed = core.frontend_liblink_transport.parseRemoteSpec(raw);
    const user_opt = m.getSingleValue("remote-user") orelse
        (if (root_remote_args.user.len > 0) root_remote_args.user else null) orelse
        parsed.user orelse
        core.compat.getenv("USER") orelse "";
    var identity: []const u8 = m.getSingleValue("identity") orelse root_remote_args.identity;
    if (identity.len == 0) {
        if (core.compat.getenv("HOME")) |home| {
            identity = std.fmt.bufPrint(&remote_identity_buf, "{s}/.ssh/id_ed25519", .{home}) catch "";
        }
    }
    const trust_raw = m.getSingleValue("trust") orelse root_remote_args.trust;
    const inst = core.compat.getenv("HEXE_INSTANCE");
    cli_cmds.setCliRemote(.{
        .host = parsed.host,
        .port = parsed.port,
        .user = user_opt,
        .identity = identity,
        .trust = parseTrustMode(trust_raw),
        .remote_instance = if (inst) |v| (if (v.len > 0) v else null) else null,
    });
}

/// How a command names the pane it acts on: session → pane, or a uuid.
///
/// `--uuid` is absolute and needs nothing else. A pane NAME is unique only
/// within its session, so `--session` disambiguates it; without one, a name two
/// sessions both use is refused rather than guessed at.
fn addPaneTargetArgs(command: *yazap.Command) !void {
    try command.addArg(Arg.singleValueOption("pane", 'p', "Pane name (unique within its session)"));
    try command.addArg(Arg.singleValueOption("session", 'S', "Session holding --pane: name or uuid prefix"));
    try command.addArg(Arg.singleValueOption("chip", null, "A member of this float's family, by chip number"));
}

/// A chip number: 0..9, where 0 is the family's parent.
///
/// Null rather than 0 for "not given", because 0 addresses the parent and a
/// count-style zero-means-absent would have made `--chip 0` unsayable.
fn parseChipArg(value: ?[]const u8) !?u8 {
    const raw = value orelse return null;
    if (raw.len == 0) return null;
    const n = std.fmt.parseInt(u8, raw, 10) catch {
        cli_ui.printErr("--chip wants a chip number from the title row, not '{s}'", .{raw});
        return error.InvalidArgument;
    };
    if (n > 9) {
        cli_ui.printErr("--chip {d} is out of range; a family holds chips 0 to 9", .{n});
        return error.InvalidArgument;
    }
    return n;
}

/// A positive count flag. Zero means "not given", so a literal `0` and a
/// negative value are mistakes rather than a request for nothing.
fn parseCountArg(value: ?[]const u8, field: []const u8) !u32 {
    const raw = value orelse return 0;
    if (raw.len == 0) return 0;
    const n = std.fmt.parseInt(u32, raw, 10) catch {
        cli_ui.printErr("--{s} wants a positive whole number, not '{s}'", .{ field, raw });
        return error.InvalidArgument;
    };
    if (n == 0) {
        cli_ui.printErr("--{s} must be at least 1", .{field});
        return error.InvalidArgument;
    }
    return n;
}

/// The pane a subcommand was pointed at, however it was spelled.
fn paneTargetOf(sub: anytype) !commands.shared.PaneTarget {
    return .{
        .uuid = sub.getSingleValue("uuid") orelse "",
        .pane = sub.getSingleValue("pane") orelse "",
        .session = sub.getSingleValue("session") orelse "",
        .creator = sub.containsArg("creator"),
        .last = sub.containsArg("last"),
        .chip = try parseChipArg(sub.getSingleValue("chip")),
    };
}

/// The profile named on a subcommand, under either spelling.
fn profileArg(m: anytype) []const u8 {
    if (m.getSingleValue("profile")) |v| return v;
    if (m.getSingleValue("instance")) |v| return v;
    return "";
}

fn normalizeTopLevelCommand(command: []const u8) []const u8 {
    if (std.mem.eql(u8, command, "a")) return "attach";
    if (std.mem.eql(u8, command, "d")) return "detach";
    if (std.mem.eql(u8, command, "ls")) return "list";
    if (std.mem.eql(u8, command, "instance")) return "profile";
    if (std.mem.eql(u8, command, "ses")) return "session";
    if (std.mem.eql(u8, command, "lay")) return "layout";
    if (std.mem.eql(u8, command, "mux")) return "terminal";
    if (std.mem.eql(u8, command, "multiplexer")) return "terminal";
    if (std.mem.eql(u8, command, "shp")) return "shell";
    if (std.mem.eql(u8, command, "pop")) return "popup";
    if (std.mem.eql(u8, command, "cfg")) return "config";
    return command;
}

fn ensureArgDescriptions(command: *yazap.Command) void {
    for (command.options.items) |*option| {
        if (option.description == null) {
            option.description = option.name;
        }
    }
    for (command.positional_args.items) |*arg| {
        if (arg.description == null) {
            arg.description = arg.name;
        }
    }
    for (command.subcommands.items) |*subcommand| {
        ensureArgDescriptions(subcommand);
    }
}

/// `hexe --version` / `hexe version`, on stdout.
///
/// A pod keeps the binary it launched with, so "is this pane running the build I
/// just installed" is a question that needs an answer a script can read.
fn printVersion() !void {
    var out_buf: [256]u8 = undefined;
    var out_w = std.Io.File.stdout().writer(core.compat.io(), &out_buf);
    const out = &out_w.interface;
    const p = cli_ui.Palette.forStdout();
    try out.print("{s}{s}hexe{s} {s}{s}{s}\n", .{
        p.bold, p.accent,                  p.reset,
        p.bold, core.build_options.version, p.reset,
    });
    try out.flush();
}

pub fn main(init: std.process.Init) !void {
    core.compat.setIo(init.io);
    const allocator = init.gpa;

    var app = App.init(allocator, "hexe", "Hexe terminal frontend");
    defer app.deinit();

    var root = app.rootCommand();

    var ses_cmd = app.createCommand("session", "Session daemon management");
    ses_cmd.setProperty(.help_on_empty_args);

    var layout_cmd = app.createCommand("layout", "Saved session layouts (.lua)");
    layout_cmd.setProperty(.help_on_empty_args);

    var pod_cmd = app.createCommand("pod", "Per-pane PTY daemon");
    pod_cmd.setProperty(.help_on_empty_args);

    var terminal_cmd = app.createCommand("terminal", "Terminal frontend");
    terminal_cmd.setProperty(.help_on_empty_args);

    var web_cmd = app.createCommand("web", "Web frontend adapter");
    web_cmd.setProperty(.help_on_empty_args);

    var syslink_cmd = app.createCommand("syslink", "Syslink remote frontend adapter");
    syslink_cmd.setProperty(.help_on_empty_args);

    var gui_cmd = app.createCommand("gui", "Native GUI SessionController host (zero vaxis dependency)");
    gui_cmd.setProperty(.help_on_empty_args);

    var shp_cmd = app.createCommand("shell", "Shell prompt renderer");
    shp_cmd.setProperty(.help_on_empty_args);

    var pop_cmd = app.createCommand("popup", "Popup overlays");
    pop_cmd.setProperty(.help_on_empty_args);

    var config_cmd = app.createCommand("config", "Configuration management");
    config_cmd.setProperty(.help_on_empty_args);

    var record_cmd = app.createCommand("record", "Recording lifecycle control");
    record_cmd.setProperty(.help_on_empty_args);

    // Top-level ergonomic session shortcuts
    var top_attach = app.createCommand("attach", "Attach to a session (alias: a; omit target for interactive picker)");
    try top_attach.addArg(Arg.positional("name", "Session name, UUID prefix, or '.' for this directory (omit for picker)", null));
    try top_attach.addArg(Arg.singleValueOption("log", null, "Log level (trace|debug|info|warn|err)"));
    try top_attach.addArg(Arg.singleValueOption("logfile", 'L', "Write debug logs to file"));
    try top_attach.addArg(Arg.singleValueOption("ses-socket", null, "Connect to a specific SES daemon socket path"));
    try top_attach.addArg(Arg.booleanOption("no-autostart-ses", null, "Fail instead of auto-starting the SES daemon"));
    try addProfileArgs(&top_attach);
    try top_attach.addArg(Arg.singleValueOption("remote", null, "Connect to remote [user@]host[:port] over liblink"));
    try top_attach.addArg(Arg.singleValueOption("user", 'u', "Remote SSH user (default: $USER)"));
    try top_attach.addArg(Arg.singleValueOption("identity", 'i', "SSH private key path (default: ~/.ssh/id_ed25519)"));
    try top_attach.addArg(Arg.singleValueOption("trust", null, "Host key policy: accept-new (default), strict, insecure"));

    var top_detach = app.createCommand("detach", "Detach an attached session (alias: d; defaults to current or picker)");
    try top_detach.addArg(Arg.positional("target", "Session name or UUID prefix (omit for current/picker)", null));
    try addProfileArgs(&top_detach);
    try addRemoteCliArgs(&top_detach);

    var top_new = app.createCommand("new", "Create a new terminal session");
    try top_new.addArg(Arg.singleValueOption("name", 'n', "Custom session name (default: random name)"));
    try top_new.addArg(Arg.singleValueOption("log", null, "Log level (trace|debug|info|warn|err)"));
    try top_new.addArg(Arg.singleValueOption("logfile", 'L', "Write debug logs to file"));
    try top_new.addArg(Arg.singleValueOption("ses-socket", null, "Connect to a specific SES daemon socket path"));
    try top_new.addArg(Arg.booleanOption("no-autostart-ses", null, "Fail instead of auto-starting the SES daemon"));
    try addProfileArgs(&top_new);
    try top_new.addArg(Arg.booleanOption("test-only", 'T', "Run inside an isolated ephemeral test instance"));
    try top_new.addArg(Arg.singleValueOption("remote", null, "Connect to remote [user@]host[:port] over liblink"));
    try top_new.addArg(Arg.singleValueOption("user", 'u', "Remote SSH user (default: $USER)"));
    try top_new.addArg(Arg.singleValueOption("identity", 'i', "SSH private key path (default: ~/.ssh/id_ed25519)"));
    try top_new.addArg(Arg.singleValueOption("trust", null, "Host key policy: accept-new (default), strict, insecure"));

    var top_list = app.createCommand("list", "List sessions and panes (alias: ls)");
    try top_list.addArg(Arg.positional("dir", "Filter to sessions rooted at this directory (e.g. '.')", null));
    try top_list.addArg(Arg.booleanOption("details", 'd', "Show tab, split, and float tree details"));
    try addProfileArgs(&top_list);
    try addRemoteCliArgs(&top_list);
    try top_list.addArg(Arg.booleanOption("json", 'j', "Emit machine-readable JSON"));

    var top_kill = app.createCommand("kill", "Kill a session (attached or detached) or a single pane/float");
    try top_kill.addArg(Arg.positional("id", "Session name, pane name, or UUID prefix", null));
    try addProfileArgs(&top_kill);
    try addRemoteCliArgs(&top_kill);

    // SES subcommands
    var ses_daemon = app.createCommand("daemon", "Start the session daemon");
    try ses_daemon.addArg(Arg.booleanOption("foreground", 'f', "Stay in foreground instead of daemonizing"));
    try ses_daemon.addArg(Arg.singleValueOption("log", null, "Log level (trace|debug|info|warn|err)"));
    try ses_daemon.addArg(Arg.singleValueOption("logfile", 'L', "Write daemon logs to file"));
    try addProfileArgs(&ses_daemon);
    try ses_daemon.addArg(Arg.booleanOption("test-only", 'T', "Mark daemon as ephemeral test instance"));

    var ses_status_cmd = app.createCommand("status", "Show daemon status and socket path");
    try addProfileArgs(&ses_status_cmd);

    var ses_list = app.createCommand("list", "List sessions and panes (optionally filtered to a directory)");
    try ses_list.addArg(Arg.positional("dir", "Filter to sessions rooted at this directory (e.g. '.')", null));
    try ses_list.addArg(Arg.booleanOption("details", 'd', "Show tab, split, and float tree details"));
    try addProfileArgs(&ses_list);
    try addRemoteCliArgs(&ses_list);
    try ses_list.addArg(Arg.booleanOption("json", 'j', "Emit machine-readable JSON"));

    var ses_detach = app.createCommand("detach", "Detach an attached session");
    try ses_detach.addArg(Arg.positional("target", "Session name or UUID prefix (omit for current/picker)", null));
    try addProfileArgs(&ses_detach);
    try addRemoteCliArgs(&ses_detach);

    var ses_kill = app.createCommand("kill", "Kill a detached session");
    try ses_kill.addArg(Arg.positional("target", "Session name or UUID prefix", null));
    try addProfileArgs(&ses_kill);
    try addRemoteCliArgs(&ses_kill);

    var ses_clear = app.createCommand("clear", "Kill all detached sessions (--orphans: orphaned/sticky panes instead)");
    try addProfileArgs(&ses_clear);
    try ses_clear.addArg(Arg.booleanOption("force", 'f', "Skip confirmation prompt (required when non-interactive)"));
    try ses_clear.addArg(Arg.booleanOption("orphans", null, "Kill orphaned and sticky panes instead of detached sessions"));

    var ses_export_cmd = app.createCommand("export", "Export detached session to JSON");
    try ses_export_cmd.addArg(Arg.positional("session", "Session name or UUID prefix", null));
    try ses_export_cmd.addArg(Arg.singleValueOption("output", 'o', "Write JSON output to file instead of stdout"));
    try addProfileArgs(&ses_export_cmd);

    var ses_stats_cmd = app.createCommand("stats", "Show resource usage statistics");
    try addProfileArgs(&ses_stats_cmd);

    var ses_pipe_cmd = app.createCommand("pipe", "Internal SES byte-stream bridge");
    try ses_pipe_cmd.addArg(Arg.singleValueOption("ses-socket", null, "Path to SES socket"));
    try addProfileArgs(&ses_pipe_cmd);

    var ses_serve_http_cmd = app.createCommand("serve-http", "Serve live HTML/SSE/JSON viewer over SES (survives detach)");
    try ses_serve_http_cmd.addArg(Arg.singleValueOption("bind", 'b', "Bind address (default: 127.0.0.1:43983)"));
    try ses_serve_http_cmd.addArg(Arg.singleValueOption("session", 'S', "Serve only panes belonging to this session name or UUID prefix"));
    try ses_serve_http_cmd.addArg(Arg.booleanOption("read-only", null, "Disable input POST endpoints (returns 403)"));
    try ses_serve_http_cmd.addArg(Arg.booleanOption("no-auth", null, "Disable bearer/query token authentication"));
    try addProfileArgs(&ses_serve_http_cmd);
    try addRemoteCliArgs(&ses_serve_http_cmd);

    try ses_cmd.addSubcommands(&[_]yazap.Command{
        ses_daemon,
        ses_status_cmd,
        ses_list,
        ses_detach,
        ses_kill,
        ses_clear,
        ses_export_cmd,
        ses_stats_cmd,
        ses_pipe_cmd,
        ses_serve_http_cmd,
    });

    var layout_list = app.createCommand("list", "List saved session layouts");
    try layout_list.addArg(Arg.booleanOption("json", 'j', "Emit machine-readable JSON"));

    var layout_open = app.createCommand("open", "Open a saved session layout");
    try layout_open.addArg(Arg.positional("target", "Directory, .lua file, or registered layout name (optional :tab)", null));
    try layout_open.addArg(Arg.singleValueOption("log", null, "Log level (trace|debug|info|warn|err)"));
    try layout_open.addArg(Arg.singleValueOption("logfile", 'L', "Write debug logs to file"));
    try addProfileArgs(&layout_open);

    var layout_save = app.createCommand("save", "Save current session as .hexe.lua");
    try addProfileArgs(&layout_save);
    try layout_save.addArg(Arg.singleValueOption("name", 'n', "Layout name (skips interactive prompt)"));
    try layout_save.addArg(Arg.singleValueOption("scope", null, "Where to save: local, global, or both (default: both)"));

    var layout_delete = app.createCommand("delete", "Remove a saved session layout from the registry");
    try layout_delete.addArg(Arg.positional("name", "Saved layout name", null));

    try layout_cmd.addSubcommands(&[_]yazap.Command{ layout_list, layout_open, layout_save, layout_delete });

    // POD subcommands
    var pod_daemon = app.createCommand("daemon", "Start a per-pane pod daemon");
    try pod_daemon.addArg(Arg.singleValueOption("uuid", 'u', "32-char hex pod UUID"));
    try pod_daemon.addArg(Arg.singleValueOption("name", 'n', "Human-readable pod name"));
    try pod_daemon.addArg(Arg.singleValueOption("socket", 's', "Unix socket path to listen on"));
    try pod_daemon.addArg(Arg.singleValueOption("shell", 'S', "Shell executable to spawn"));
    try pod_daemon.addArg(Arg.singleValueOption("cwd", 'C', "Initial working directory"));
    try pod_daemon.addArg(Arg.singleValueOption("labels", null, "Comma-separated metadata labels"));
    try pod_daemon.addArg(Arg.booleanOption("write-meta", null, "Write pod-*.meta discovery file"));
    try pod_daemon.addArg(Arg.booleanOption("no-write-meta", null, "Do not write pod-*.meta discovery file"));
    try pod_daemon.addArg(Arg.booleanOption("write-alias", null, "Create pod@<name>.sock alias symlink"));
    try pod_daemon.addArg(Arg.booleanOption("foreground", 'f', "Stay in foreground instead of daemonizing"));
    try pod_daemon.addArg(Arg.singleValueOption("log", null, "Log level (trace|debug|info|warn|err)"));
    try pod_daemon.addArg(Arg.singleValueOption("logfile", 'L', "Write daemon logs to file"));
    try addProfileArgs(&pod_daemon);
    try pod_daemon.addArg(Arg.booleanOption("test-only", 'T', "Mark pod as ephemeral test instance"));

    var pod_list = app.createCommand("list", "List discoverable pods (from .meta)");
    try pod_list.addArg(Arg.singleValueOption("where", null, "Lua predicate body filtering `pod` rows"));
    try pod_list.addArg(Arg.booleanOption("probe", null, "Probe each pod socket to verify liveness"));
    try pod_list.addArg(Arg.booleanOption("alive", null, "Show only pods responding to socket probe"));
    try pod_list.addArg(Arg.booleanOption("json", 'j', "Emit machine-readable JSON"));

    var pod_new = app.createCommand("new", "Create a standalone pod (spawns pod daemon)");
    try pod_new.addArg(Arg.singleValueOption("name", 'n', "Pod name"));
    try pod_new.addArg(Arg.singleValueOption("shell", 'S', "Shell executable to spawn"));
    try pod_new.addArg(Arg.singleValueOption("cwd", 'C', "Initial working directory"));
    try pod_new.addArg(Arg.singleValueOption("labels", null, "Comma-separated metadata labels"));
    try pod_new.addArg(Arg.booleanOption("alias", null, "Create pod@<name>.sock symlink"));
    try pod_new.addArg(Arg.singleValueOption("log", null, "Log level (trace|debug|info|warn|err)"));
    try pod_new.addArg(Arg.singleValueOption("logfile", 'L', "Write daemon logs to file"));
    try addProfileArgs(&pod_new);
    try pod_new.addArg(Arg.booleanOption("test-only", 'T', "Mark pod as ephemeral test instance"));
    try pod_new.addArg(Arg.booleanOption("json", 'j', "Emit machine-readable JSON"));

    var pod_send = app.createCommand("send", "Send input to a pod (by uuid/name/socket)");
    try pod_send.addArg(Arg.singleValueOption("uuid", 'u', "Target pod 32-char hex UUID"));
    try pod_send.addArg(Arg.singleValueOption("name", 'n', "Target pod name"));
    try pod_send.addArg(Arg.singleValueOption("socket", 's', "Target pod socket path"));
    try pod_send.addArg(Arg.booleanOption("enter", 'e', "Append Enter (CR) after input"));
    try pod_send.addArg(Arg.singleValueOption("ctrl", 'C', "Send Ctrl+<letter> control byte"));
    try pod_send.addArg(Arg.singleValueOption("key", 'k', "Send named key (Enter, Esc, Tab, Up, Ctrl+C, ...)"));
    try pod_send.addArg(Arg.booleanOption("paste", null, "Wrap text in bracketed paste markers"));
    try pod_send.addArg(Arg.booleanOption("stdin", null, "Read payload bytes from stdin"));
    try pod_send.addArg(Arg.positional("text", "Text bytes to write to the pod", null));

    var pod_read = app.createCommand("read", "Read rows, viewport, or OSC 133 prompts from a pod");
    try pod_read.addArg(Arg.singleValueOption("uuid", 'u', "Target pod 32-char hex UUID"));
    try pod_read.addArg(Arg.singleValueOption("name", 'n', "Target pod name"));
    try pod_read.addArg(Arg.singleValueOption("socket", 's', "Target pod socket path"));
    try pod_read.addArg(Arg.singleValueOption("lines", 'l', "Last N non-blank rows"));
    try pod_read.addArg(Arg.singleValueOption("offset", null, "Skip N rows from bottom (with --lines)"));
    try pod_read.addArg(Arg.singleValueOption("commands", 'c', "Output of the last N commands (OSC 133)"));
    try pod_read.addArg(Arg.singleValueOption("rows", null, "Row slice START:END (negative counts from end)"));
    try pod_read.addArg(Arg.booleanOption("viewport", null, "Read visible viewport rows only"));
    try pod_read.addArg(Arg.booleanOption("all", null, "Read entire retained scrollback and screen"));
    try pod_read.addArg(Arg.booleanOption("prompt", null, "Read current active OSC 133 prompt and input"));
    try pod_read.addArg(Arg.singleValueOption("prompts", null, "Read last N structured OSC 133 command blocks"));
    try pod_read.addArg(Arg.singleValueOption("format", 'f', "Output format: plain (default), vt, or html"));
    try pod_read.addArg(Arg.booleanOption("json", 'j', "Emit structured JSON with metadata"));

    var pod_wait = app.createCommand("wait", "Wait for a pod to exit, go idle, match text, or finish a command");
    try pod_wait.addArg(Arg.singleValueOption("uuid", 'u', "Target pod 32-char hex UUID"));
    try pod_wait.addArg(Arg.singleValueOption("name", 'n', "Target pod name"));
    try pod_wait.addArg(Arg.singleValueOption("socket", 's', "Target pod socket path"));
    try pod_wait.addArg(Arg.singleValueOption("until", null, "Condition: exit, idle, prompt, command-end, done, blocked, status:<state>, pattern:<text>"));
    try pod_wait.addArg(Arg.singleValueOption("pattern", null, "Wait until substring appears in recent pod output"));
    try pod_wait.addArg(Arg.singleValueOption("lines", 'l', "Trailing lines to scan for --pattern or --print (default: 40)"));
    try pod_wait.addArg(Arg.singleValueOption("idle-ms", null, "Quiet window in ms for --until idle (default: 1500)"));
    try pod_wait.addArg(Arg.singleValueOption("timeout", 't', "Maximum wait duration in ms (0 = unlimited; exits 124 on timeout)"));
    try pod_wait.addArg(Arg.singleValueOption("interval", null, "Minimum check interval in ms for pattern mode (default: 100)"));
    try pod_wait.addArg(Arg.booleanOption("mirror-exit", null, "Exit with the command's own exit code on --until command-end"));
    try pod_wait.addArg(Arg.booleanOption("print", null, "Print recent pod text once condition is met"));
    try pod_wait.addArg(Arg.booleanOption("json", 'j', "Emit structured JSON result"));

    var pod_run = app.createCommand("run", "Send a command to a pod, wait for completion, and print its output");
    try pod_run.addArg(Arg.singleValueOption("uuid", 'u', "Target pod 32-char hex UUID"));
    try pod_run.addArg(Arg.singleValueOption("name", 'n', "Target pod name"));
    try pod_run.addArg(Arg.singleValueOption("socket", 's', "Target pod socket path"));
    try pod_run.addArg(Arg.singleValueOption("timeout", 't', "Maximum wait duration in ms (0 = unlimited; exits 124 on timeout)"));
    try pod_run.addArg(Arg.singleValueOption("idle-ms", null, "Fallback silence window in ms when shell has no OSC 133 marks"));
    try pod_run.addArg(Arg.singleValueOption("lines", 'l', "Trailing lines to return in --idle-ms fallback mode (default: 80)"));
    try pod_run.addArg(Arg.booleanOption("json", 'j', "Emit structured JSON with command, output, and exit_code"));
    try pod_run.addArg(Arg.positional("command", "Command line to execute in the pod", null));

    var pod_attach = app.createCommand("attach", "Attach to a pod (raw tty; omit target for interactive picker)");
    try pod_attach.addArg(Arg.singleValueOption("uuid", 'u', "Target pod 32-char hex UUID"));
    try pod_attach.addArg(Arg.singleValueOption("name", 'n', "Target pod name"));
    try pod_attach.addArg(Arg.singleValueOption("socket", 's', "Target pod socket path"));
    try pod_attach.addArg(Arg.singleValueOption("detach", null, "Detach prefix key letter for Ctrl+<key>, d (default: b)"));
    try pod_attach.addArg(Arg.singleValueOption("record", null, "Record session to asciicast file"));
    try pod_attach.addArg(Arg.booleanOption("capture-input", null, "Include input events in recording"));

    var pod_record = app.createCommand("record", "Attach to a pod and record asciicast");
    try pod_record.addArg(Arg.singleValueOption("uuid", 'u', "Target pod 32-char hex UUID"));
    try pod_record.addArg(Arg.singleValueOption("name", 'n', "Target pod name"));
    try pod_record.addArg(Arg.singleValueOption("socket", 's', "Target pod socket path"));
    try pod_record.addArg(Arg.singleValueOption("out", 'o', "Output asciicast (.cast) file path"));
    try pod_record.addArg(Arg.singleValueOption("title", null, "Title stored in asciicast header"));
    try pod_record.addArg(Arg.singleValueOption("idle-time-limit", null, "Max idle time in seconds stored in header"));
    try pod_record.addArg(Arg.booleanOption("capture-input", null, "Include input events in recording"));

    var pod_kill = app.createCommand("kill", "Kill a pod by uuid/name");
    try pod_kill.addArg(Arg.singleValueOption("uuid", 'u', "Target pod 32-char hex UUID"));
    try pod_kill.addArg(Arg.singleValueOption("name", 'n', "Target pod name"));
    try pod_kill.addArg(Arg.singleValueOption("signal", 's', "Signal name or number (default: TERM)"));
    try pod_kill.addArg(Arg.booleanOption("force", 'f', "Follow with SIGKILL after 50ms"));

    var pod_share = app.createCommand("share", "Show or cut the observers watching a pane");
    try pod_share.addArg(Arg.singleValueOption("uuid", 'u', "Target pod 32-char hex UUID"));
    try pod_share.addArg(Arg.singleValueOption("name", 'n', "Target pod name"));
    try pod_share.addArg(Arg.singleValueOption("socket", 's', "Target pod socket path"));
    try pod_share.addArg(Arg.booleanOption("on", null, "Allow observers on this pod"));
    try pod_share.addArg(Arg.booleanOption("off", null, "Disconnect and block observers on this pod"));
    try pod_share.addArg(Arg.booleanOption("json", null, "Emit machine-readable JSON"));

    // hexe's own subcommand, not a plugin's: nothing a plugin declares is
    // reachable from here.
    // Not a subcommand of anything: it is hexe handing out a file, and the
    // program that wants it is not hexe.
    const lua_api_cmd = app.createCommand("lua-api", "Print the Lua client library other programs require");

    var plugin_cmd = app.createCommand("plugin", "What is on the runtimepath, and what it would run");
    var plugin_list = app.createCommand("list", "The path, and the plugins on it, in load order");
    try plugin_list.addArg(Arg.booleanOption("json", null, "Emit machine-readable JSON"));
    try plugin_cmd.addSubcommands(&[_]yazap.Command{plugin_list});

    var pod_gc = app.createCommand("gc", "Garbage-collect stale pod metadata");
    try pod_gc.addArg(Arg.booleanOption("dry-run", 'n', "Show stale files without deleting them"));

    try pod_cmd.addSubcommands(&[_]yazap.Command{ pod_daemon, pod_list, pod_new, pod_send, pod_read, pod_wait, pod_run, pod_attach, pod_record, pod_kill, pod_share, pod_gc });

    // MUX subcommands
    var mux_new = app.createCommand("new", "Create new terminal session");
    try mux_new.addArg(Arg.singleValueOption("name", 'n', "Custom session name (default: random name)"));
    try mux_new.addArg(Arg.singleValueOption("log", null, "Log level (trace|debug|info|warn|err)"));
    try mux_new.addArg(Arg.singleValueOption("logfile", 'L', "Write debug logs to file"));
    try mux_new.addArg(Arg.singleValueOption("ses-socket", null, "Connect to a specific SES daemon socket path"));
    try mux_new.addArg(Arg.booleanOption("no-autostart-ses", null, "Fail instead of auto-starting the SES daemon"));
    try addProfileArgs(&mux_new);
    try mux_new.addArg(Arg.booleanOption("test-only", 'T', "Run inside an isolated ephemeral test instance"));
    try mux_new.addArg(Arg.singleValueOption("remote", null, "Connect to remote [user@]host[:port] over liblink"));
    try mux_new.addArg(Arg.singleValueOption("user", 'u', "Remote SSH user (default: $USER)"));
    try mux_new.addArg(Arg.singleValueOption("identity", 'i', "SSH private key path (default: ~/.ssh/id_ed25519)"));
    try mux_new.addArg(Arg.singleValueOption("trust", null, "Host key policy: accept-new (default), strict, insecure"));

    var mux_attach = app.createCommand("attach", "Attach to existing session (omit name for interactive picker)");
    try mux_attach.addArg(Arg.positional("name", "Session name, UUID prefix, or '.' for this directory (omit for picker)", null));
    try mux_attach.addArg(Arg.singleValueOption("log", null, "Log level (trace|debug|info|warn|err)"));
    try mux_attach.addArg(Arg.singleValueOption("logfile", 'L', "Write debug logs to file"));
    try mux_attach.addArg(Arg.singleValueOption("ses-socket", null, "Connect to a specific SES daemon socket path"));
    try mux_attach.addArg(Arg.booleanOption("no-autostart-ses", null, "Fail instead of auto-starting the SES daemon"));
    try addProfileArgs(&mux_attach);
    try mux_attach.addArg(Arg.singleValueOption("remote", null, "Connect to remote [user@]host[:port] over liblink"));
    try mux_attach.addArg(Arg.singleValueOption("user", 'u', "Remote SSH user (default: $USER)"));
    try mux_attach.addArg(Arg.singleValueOption("identity", 'i', "SSH private key path (default: ~/.ssh/id_ed25519)"));
    try mux_attach.addArg(Arg.singleValueOption("trust", null, "Host key policy: accept-new (default), strict, insecure"));

    var mux_detach = app.createCommand("detach", "Detach an attached session (defaults to current or picker)");
    try mux_detach.addArg(Arg.positional("target", "Session name or UUID prefix (omit for current/picker)", null));
    try addProfileArgs(&mux_detach);
    try addRemoteCliArgs(&mux_detach);

    var mux_list = app.createCommand("list", "List sessions and panes (alias of session list)");
    try mux_list.addArg(Arg.positional("dir", "Filter to sessions rooted at this directory (e.g. '.')", null));
    try mux_list.addArg(Arg.booleanOption("details", 'd', "Show tab, split, and float tree details"));
    try addProfileArgs(&mux_list);
    try addRemoteCliArgs(&mux_list);
    try mux_list.addArg(Arg.booleanOption("json", 'j', "Emit machine-readable JSON"));

    var mux_kill = app.createCommand("kill", "Kill a session (attached or detached) or a single pane/float by name or uuid prefix");
    try mux_kill.addArg(Arg.positional("id", "Session name, pane name, or UUID prefix", null));
    try addProfileArgs(&mux_kill);
    try addRemoteCliArgs(&mux_kill);

    var mux_close = app.createCommand("close", "Alias of kill");
    try mux_close.addArg(Arg.positional("id", "Session name, pane name, or UUID prefix", null));
    try addProfileArgs(&mux_close);
    try addRemoteCliArgs(&mux_close);

    var mux_record = app.createCommand("record", "Attach to a session and record it as asciicast");
    try mux_record.addArg(Arg.positional("session", "Session name or UUID prefix", null));
    try mux_record.addArg(Arg.singleValueOption("out", 'o', "Output asciicast (.cast) file path"));
    try mux_record.addArg(Arg.singleValueOption("title", null, "Title stored in asciicast header"));
    try mux_record.addArg(Arg.singleValueOption("idle-time-limit", null, "Max idle time in seconds stored in header"));
    try mux_record.addArg(Arg.singleValueOption("cols", null, "Explicit terminal width for headless recording"));
    try mux_record.addArg(Arg.singleValueOption("rows", null, "Explicit terminal height for headless recording"));
    try mux_record.addArg(Arg.booleanOption("capture-input", null, "Include input events in recording"));
    try addProfileArgs(&mux_record);

    var mux_float = app.createCommand("float", "Spawn a transient float pane");
    try mux_float.addArg(Arg.singleValueOption("command", 'c', "Command to execute inside the float"));
    try mux_float.addArg(Arg.singleValueOption("title", null, "Border title text"));
    try mux_float.addArg(Arg.singleValueOption("cwd", null, "Working directory for the float"));
    try mux_float.addArg(Arg.singleValueOption("result-file", null, "Read this file on exit and print its contents to stdout"));
    try mux_float.addArg(Arg.booleanOption("pass-env", null, "Forward current shell environment into the float"));
    try mux_float.addArg(Arg.singleValueOption("extra-env", null, "Comma-separated KEY=VALUE overrides"));
    try mux_float.addArg(Arg.booleanOption("isolated", null, "Run float inside default process isolation"));
    try mux_float.addArg(Arg.singleValueOption("isolation", null, "Isolation profile (none|minimal|default|balanced|sandbox|full)"));
    try mux_float.addArg(Arg.singleValueOption("size", null, "Geometry as width,height[,shift_x,shift_y] percentages"));
    try mux_float.addArg(Arg.singleValueOption("key", null, "Key that dismisses the float (default: Esc, or none with --sub)"));
    try mux_float.addArg(Arg.booleanOption("sub", null, "A sub-float of the pane this runs in: shares its key, dies with it"));
    try addProfileArgs(&mux_float);

    var mux_notify = app.createCommand("notify", "Send notification");
    try mux_notify.addArg(Arg.singleValueOption("uuid", 'u', "Target pane UUID or unique prefix"));
    try addPaneTargetArgs(&mux_notify);
    try mux_notify.addArg(Arg.booleanOption("creator", 'c', "Target the pane that created this one"));
    try mux_notify.addArg(Arg.booleanOption("last", 'l', "Target the previously focused pane"));
    try mux_notify.addArg(Arg.booleanOption("broadcast", 'b', "Broadcast to all panes in the session"));
    try mux_notify.addArg(Arg.positional("message", "Notification text to display", null));
    try addProfileArgs(&mux_notify);

    var mux_send = app.createCommand("send", "Send keystrokes to pane");
    try mux_send.addArg(Arg.singleValueOption("uuid", 'u', "Target pane UUID or unique prefix"));
    try addPaneTargetArgs(&mux_send);
    try mux_send.addArg(Arg.booleanOption("creator", 'c', "Target the pane that created this one"));
    try mux_send.addArg(Arg.booleanOption("last", 'l', "Target the previously focused pane"));
    try mux_send.addArg(Arg.booleanOption("broadcast", 'b', "Broadcast to all panes in the session"));
    try mux_send.addArg(Arg.booleanOption("enter", 'e', "Append Enter (CR) after text"));
    try mux_send.addArg(Arg.singleValueOption("ctrl", 'C', "Send Ctrl+<letter> control byte"));
    try mux_send.addArg(Arg.singleValueOption("key", 'k', "Send named key (Enter, Esc, Tab, Up, Ctrl+C, ...)"));
    try mux_send.addArg(Arg.booleanOption("paste", null, "Wrap text in bracketed paste markers"));
    try mux_send.addArg(Arg.booleanOption("stdin", null, "Read payload bytes from stdin"));
    try mux_send.addArg(Arg.positional("text", "Text to type into the target pane", null));
    try addProfileArgs(&mux_send);
    try addRemoteCliArgs(&mux_send);

    var mux_read = app.createCommand("read", "Print a pane's rows, viewport, scrollback, or OSC 133 prompts");
    try mux_read.addArg(Arg.singleValueOption("uuid", 'u', "Target pane UUID or unique prefix"));
    try addPaneTargetArgs(&mux_read);
    try mux_read.addArg(Arg.singleValueOption("lines", 'n', "The last N rows that have anything on them"));
    try mux_read.addArg(Arg.singleValueOption("offset", null, "Skip N rows from bottom (with -n)"));
    try mux_read.addArg(Arg.singleValueOption("commands", 'c', "The output of the last N commands (needs OSC 133)"));
    try mux_read.addArg(Arg.singleValueOption("rows", null, "Row slice START:END (negative counts from end)"));
    try mux_read.addArg(Arg.booleanOption("viewport", null, "Read visible viewport rows only"));
    try mux_read.addArg(Arg.booleanOption("all", null, "Read entire retained scrollback and screen"));
    try mux_read.addArg(Arg.booleanOption("prompt", null, "Read current active OSC 133 prompt and input"));
    try mux_read.addArg(Arg.singleValueOption("prompts", null, "Read last N structured OSC 133 command blocks"));
    try mux_read.addArg(Arg.singleValueOption("format", 'f', "Output format: plain (default), vt, or html"));
    try mux_read.addArg(Arg.booleanOption("json", 'j', "Emit structured JSON with metadata"));
    try addProfileArgs(&mux_read);
    try addRemoteCliArgs(&mux_read);

    var mux_run = app.createCommand("run", "Send a command to a pane, wait for completion, and print its output");
    try mux_run.addArg(Arg.singleValueOption("uuid", 'u', "Target pane UUID or unique prefix"));
    try addPaneTargetArgs(&mux_run);
    try mux_run.addArg(Arg.booleanOption("creator", 'c', "Target the pane that created this one"));
    try mux_run.addArg(Arg.booleanOption("last", 'l', "Target the previously focused pane"));
    try mux_run.addArg(Arg.singleValueOption("timeout", 't', "Maximum wait duration in ms (0 = unlimited; exits 124 on timeout)"));
    try mux_run.addArg(Arg.singleValueOption("idle-ms", null, "Fallback silence window in ms when shell has no OSC 133 marks"));
    try mux_run.addArg(Arg.singleValueOption("lines", 'n', "Trailing lines to return in --idle-ms fallback mode (default: 80)"));
    try mux_run.addArg(Arg.booleanOption("json", 'j', "Emit structured JSON with command, output, and exit_code"));
    try mux_run.addArg(Arg.positional("command", "Command line to execute in the target pane", null));
    try addProfileArgs(&mux_run);
    try addRemoteCliArgs(&mux_run);

    var mux_info = app.createCommand("info", "Show information about a pane");
    try mux_info.addArg(Arg.singleValueOption("uuid", 'u', "Target pane UUID or unique prefix"));
    try addPaneTargetArgs(&mux_info);
    try mux_info.addArg(Arg.booleanOption("creator", 'c', "Target the pane that created this one"));
    try mux_info.addArg(Arg.booleanOption("last", 'l', "Target the previously focused pane"));
    try addProfileArgs(&mux_info);
    try addRemoteCliArgs(&mux_info);

    var mux_status = app.createCommand("status", "Read or set pane lifecycle status (idle|working|blocked|done)");
    try mux_status.addArg(Arg.singleValueOption("uuid", 'u', "Target pane UUID or unique prefix"));
    try addPaneTargetArgs(&mux_status);
    try mux_status.addArg(Arg.booleanOption("creator", 'c', "Target the pane that created this one"));
    try mux_status.addArg(Arg.booleanOption("last", 'l', "Target the previously focused pane"));
    try mux_status.addArg(Arg.singleValueOption("note", 'm', "Optional single-line status note"));
    try mux_status.addArg(Arg.booleanOption("clear", null, "Reset pane status and attention back to idle"));
    try mux_status.addArg(Arg.booleanOption("attention", 'a', "List all panes currently needing attention"));
    try mux_status.addArg(Arg.booleanOption("json", 'j', "Emit machine-readable JSON"));
    try mux_status.addArg(Arg.positional("status", "New status: idle, working, blocked, done, or clear", null));
    try addProfileArgs(&mux_status);

    var mux_wait = app.createCommand("wait", "Wait until a pane exits, goes idle, matches text, or changes status");
    try mux_wait.addArg(Arg.singleValueOption("uuid", 'u', "Target pane UUID or unique prefix"));
    try addPaneTargetArgs(&mux_wait);
    try mux_wait.addArg(Arg.booleanOption("creator", 'c', "Target the pane that created this one"));
    try mux_wait.addArg(Arg.booleanOption("last", 'l', "Target the previously focused pane"));
    try mux_wait.addArg(Arg.singleValueOption("until", null, "Condition: exit, idle, prompt, command-end, done, blocked, attention, status:<state>, pattern:<text>"));
    try mux_wait.addArg(Arg.singleValueOption("pattern", null, "Wait until substring appears in recent pane output"));
    try mux_wait.addArg(Arg.singleValueOption("lines", 'n', "Trailing lines to scan for --pattern or --print (default: 40)"));
    try mux_wait.addArg(Arg.singleValueOption("idle-ms", null, "Quiet window in ms for --until idle (default: 1500)"));
    try mux_wait.addArg(Arg.singleValueOption("timeout", 't', "Maximum wait duration in ms (0 = unlimited; exits 124 on timeout)"));
    try mux_wait.addArg(Arg.singleValueOption("interval", null, "Minimum check interval in ms for pattern mode (default: 100)"));
    try mux_wait.addArg(Arg.booleanOption("mirror-exit", null, "Exit with the command's own exit code on --until command-end"));
    try mux_wait.addArg(Arg.booleanOption("print", null, "Print recent pane text (or status note) once condition is met"));
    try mux_wait.addArg(Arg.booleanOption("json", 'j', "Emit structured JSON result"));
    try addProfileArgs(&mux_wait);
    try addRemoteCliArgs(&mux_wait);

    var mux_layout = app.createCommand("layout", "Save and restore layouts");
    mux_layout.setProperty(.help_on_empty_args);

    var mux_layout_save = app.createCommand("save", "Save current layout");
    try mux_layout_save.addArg(Arg.positional("name", "Saved layout name", null));

    var mux_layout_load = app.createCommand("load", "Load a saved layout");
    try mux_layout_load.addArg(Arg.positional("name", "Saved layout name", null));

    const mux_layout_list = app.createCommand("list", "List saved layouts");

    try mux_layout.addSubcommands(&[_]yazap.Command{ mux_layout_save, mux_layout_load, mux_layout_list });

    var mux_focus = app.createCommand("focus", "Move focus to adjacent pane");
    try mux_focus.addArg(Arg.positional("dir", "Direction: left, right, up, or down", null));

    try terminal_cmd.addSubcommands(&[_]yazap.Command{ mux_new, mux_attach, mux_detach, mux_list, mux_kill, mux_close, mux_record, mux_float, mux_notify, mux_send, mux_read, mux_run, mux_info, mux_status, mux_wait, mux_layout, mux_focus });

    var web_inspect = app.createCommand("inspect-snapshot", "Load a session snapshot through the web adapter");
    try web_inspect.addArg(Arg.positional("snapshot", "Path to snapshot JSON file", null));
    var web_probe = app.createCommand("probe", "Start the web adapter against SES and print frontend state");
    try web_probe.addArg(Arg.singleValueOption("ses-socket", null, "Path to SES socket"));
    try web_probe.addArg(Arg.booleanOption("no-autostart-ses", null, "Do not start SES automatically"));
    var web_serve = app.createCommand("serve", "Run the web adapter host-protocol serving loop");
    try web_serve.addArg(Arg.singleValueOption("ses-socket", null, "Path to SES socket"));
    try web_serve.addArg(Arg.booleanOption("no-autostart-ses", null, "Do not start SES automatically"));
    try web_cmd.addSubcommands(&[_]yazap.Command{ web_inspect, web_probe, web_serve });

    var syslink_inspect = app.createCommand("inspect-snapshot", "Load a session snapshot through the syslink adapter");
    try syslink_inspect.addArg(Arg.positional("snapshot", "Path to snapshot JSON file", null));
    var syslink_probe = app.createCommand("probe", "Start the syslink adapter against SES and print frontend state");
    try syslink_probe.addArg(Arg.singleValueOption("ses-socket", null, "Path to SES socket"));
    try syslink_probe.addArg(Arg.booleanOption("no-autostart-ses", null, "Do not start SES automatically"));
    var syslink_serve = app.createCommand("serve", "Run the syslink adapter host-protocol serving loop");
    try syslink_serve.addArg(Arg.singleValueOption("ses-socket", null, "Path to SES socket"));
    try syslink_serve.addArg(Arg.booleanOption("no-autostart-ses", null, "Do not start SES automatically"));
    try syslink_cmd.addSubcommands(&[_]yazap.Command{ syslink_inspect, syslink_probe, syslink_serve });

    var gui_serve = app.createCommand("serve", "Attach SessionController to live SES and serve JSON RenderState host loop");
    try gui_serve.addArg(Arg.singleValueOption("name", 'n', "Session name for new GUI session"));
    try gui_serve.addArg(Arg.singleValueOption("attach", 'a', "Existing session name or UUID prefix to reattach"));
    try gui_serve.addArg(Arg.singleValueOption("ses-socket", null, "Path to SES socket"));
    try gui_serve.addArg(Arg.booleanOption("no-autostart-ses", null, "Do not start SES automatically"));
    try addProfileArgs(&gui_serve);
    try addRemoteCliArgs(&gui_serve);
    try gui_cmd.addSubcommands(&[_]yazap.Command{gui_serve});

    // Shell integration: the hooks that report shell state to the mux. The
    // prompt itself is painted by an external program, not by hexe.
    var shp_init = app.createCommand("init", "Print shell integration hooks");
    try shp_init.addArg(Arg.positional("shell", "Shell name: bash, zsh, or fish", null));
    try shp_init.addArg(Arg.booleanOption("no-comms", null, "Emit prompt hooks without shell-to-mux IPC reporting"));

    const shp_exit_intent = app.createCommand("exit-intent", "Ask mux permission before shell exits");

    const shp_env_save = app.createCommand("env-save", "Publish this shell's environment to the pane");

    var shp_shell_event = app.createCommand("shell-event", "Send shell command metadata to the current mux");
    try shp_shell_event.addArg(Arg.singleValueOption("cmd", null, "Command text executed by the shell"));
    try shp_shell_event.addArg(Arg.singleValueOption("status", null, "Exit status code of the last command"));
    try shp_shell_event.addArg(Arg.singleValueOption("duration", null, "Command duration in milliseconds"));
    try shp_shell_event.addArg(Arg.singleValueOption("cwd", null, "Current working directory"));
    try shp_shell_event.addArg(Arg.singleValueOption("jobs", null, "Number of background shell jobs"));
    try shp_shell_event.addArg(Arg.singleValueOption("phase", null, "Shell hook phase (preexec, precmd, prompt)"));
    try shp_shell_event.addArg(Arg.booleanOption("running", null, "Mark command as currently running"));
    try shp_shell_event.addArg(Arg.singleValueOption("started-at", null, "Command start timestamp in milliseconds"));

    try shp_cmd.addSubcommands(&[_]yazap.Command{ shp_init, shp_exit_intent, shp_env_save, shp_shell_event });

    // POP subcommands
    var pop_notify = app.createCommand("notify", "Show notification");
    try pop_notify.addArg(Arg.singleValueOption("uuid", 'u', "Target pane UUID (defaults to $HEXE_PANE_UUID)"));
    try pop_notify.addArg(Arg.singleValueOption("timeout", 't', "Auto-dismiss timeout in milliseconds"));
    try pop_notify.addArg(Arg.positional("message", "Notification message text", null));

    var pop_confirm = app.createCommand("confirm", "Yes/No dialog");
    try pop_confirm.addArg(Arg.singleValueOption("uuid", 'u', "Target pane UUID (defaults to $HEXE_PANE_UUID)"));
    try pop_confirm.addArg(Arg.singleValueOption("timeout", 't', "Dialog timeout in milliseconds"));
    try pop_confirm.addArg(Arg.positional("message", "Confirmation prompt text", null));

    var pop_choose = app.createCommand("choose", "Select from options");
    try pop_choose.addArg(Arg.singleValueOption("uuid", 'u', "Target pane UUID (defaults to $HEXE_PANE_UUID)"));
    try pop_choose.addArg(Arg.singleValueOption("timeout", 't', "Dialog timeout in milliseconds"));
    try pop_choose.addArg(Arg.singleValueOption("items", 'i', "Comma-separated list of choices"));
    try pop_choose.addArg(Arg.positional("message", "Picker title text", null));

    try pop_cmd.addSubcommands(&[_]yazap.Command{ pop_notify, pop_confirm, pop_choose });

    // CONFIG subcommands
    const config_validate_cmd = app.createCommand("validate", "Validate configuration file");
    const config_check_cmd = app.createCommand("check", "Check configuration file");
    const config_dump_cmd = app.createCommand("dump", "Dump normalized configuration");
    const config_paths_cmd = app.createCommand("paths", "Show configuration search paths");
    try config_cmd.addSubcommands(&[_]yazap.Command{ config_validate_cmd, config_check_cmd, config_dump_cmd, config_paths_cmd });

    var record_start = app.createCommand("start", "Start background recording");
    try record_start.addArg(Arg.singleValueOption("scope", null, "Recording scope: pod or mux"));
    try record_start.addArg(Arg.singleValueOption("uuid", 'u', "Target pod/pane UUID"));
    try record_start.addArg(Arg.singleValueOption("name", 'n', "Target pod/session name"));
    try record_start.addArg(Arg.singleValueOption("socket", 's', "Explicit pod socket path"));
    try record_start.addArg(Arg.singleValueOption("out", 'o', "Output asciinema .cast file path"));
    try record_start.addArg(Arg.singleValueOption("title", null, "Title stored in asciicast header"));
    try record_start.addArg(Arg.singleValueOption("idle-time-limit", null, "Max idle time in seconds stored in header"));
    try record_start.addArg(Arg.singleValueOption("cols", null, "Explicit terminal width (mux scope)"));
    try record_start.addArg(Arg.singleValueOption("rows", null, "Explicit terminal height (mux scope)"));
    try record_start.addArg(Arg.booleanOption("capture-input", null, "Include keyboard input events in cast"));

    var record_stop = app.createCommand("stop", "Stop background recording");
    try record_stop.addArg(Arg.singleValueOption("scope", null, "Recording scope: pod or mux"));

    var record_status = app.createCommand("status", "Show recording status");
    try record_status.addArg(Arg.singleValueOption("scope", null, "Recording scope: pod or mux"));
    try record_status.addArg(Arg.booleanOption("json", 'j', "Output recording status as JSON"));

    var record_toggle = app.createCommand("toggle", "Toggle background recording");
    try record_toggle.addArg(Arg.singleValueOption("scope", null, "Recording scope: pod or mux"));
    try record_toggle.addArg(Arg.singleValueOption("uuid", 'u', "Target pod/pane UUID"));
    try record_toggle.addArg(Arg.singleValueOption("name", 'n', "Target pod/session name"));
    try record_toggle.addArg(Arg.singleValueOption("socket", 's', "Explicit pod socket path"));
    try record_toggle.addArg(Arg.singleValueOption("out", 'o', "Output asciinema .cast file path"));
    try record_toggle.addArg(Arg.singleValueOption("title", null, "Title stored in asciicast header"));
    try record_toggle.addArg(Arg.singleValueOption("idle-time-limit", null, "Max idle time in seconds stored in header"));
    try record_toggle.addArg(Arg.singleValueOption("cols", null, "Explicit terminal width (mux scope)"));
    try record_toggle.addArg(Arg.singleValueOption("rows", null, "Explicit terminal height (mux scope)"));
    try record_toggle.addArg(Arg.booleanOption("capture-input", null, "Include keyboard input events in cast"));
    try record_cmd.addSubcommands(&[_]yazap.Command{ record_start, record_stop, record_status, record_toggle });

    var allow_cmd = app.createCommand("allow", "Trust a project .hexe.lua so its on_start/on_stop hooks may run");
    try allow_cmd.addArg(Arg.positional("path", "Path to project directory or .hexe.lua file", null));

    // A profile is a wholly separate daemon with its own sessions, sockets and
    // state. It was reachable only through HEXE_INSTANCE or a subcommand flag,
    // so the command a user actually types -- bare `hexe` -- could not pick one.
    try root.addArg(Arg.singleValueOption("profile", 'P', "Use a named profile (separate daemon and sessions)"));
    try root.addArg(Arg.singleValueOption("instance", 'I', "Alias for --profile"));
    try addRemoteCliArgs(root);
    // The first question when something misbehaves is "is it me or a plugin?",
    // and there has to be a way to answer it.
    try root.addArg(Arg.booleanOption("noplugin", null, "Start without running any plugin"));
    // The second question is "which build is this?". A pod keeps the binary it
    // launched with, so "did my update take effect" is unanswerable without it.
    try root.addArg(Arg.booleanOption("version", 'V', "Print the version and exit"));

    const version_cmd = app.createCommand("version", "Print the version and exit");

    var profile_cmd = app.createCommand("profile", "Profiles: separate daemons and sessions");
    profile_cmd.setProperty(.help_on_empty_args);
    const profile_list = app.createCommand("list", "List profiles and whether each is running");
    try profile_cmd.addSubcommands(&[_]yazap.Command{profile_list});

    // One call against a running mux, answered as JSON. The same request a web
    // gateway makes, so the CLI is also how you see what one would receive.
    var api_cmd = app.createCommand("api", "Call the live API of a running session (JSON in, JSON out)");
    try api_cmd.addArg(Arg.positional("call", "Name of a hexe.live function, e.g. panes, floats, tabs, session, act", null));
    try api_cmd.addArg(Arg.positional("arg", "Optional JSON argument", null));
    try api_cmd.addArg(Arg.positional("arg2", "Second JSON argument, for calls that take (selector, value)", null));
    try api_cmd.addArg(Arg.singleValueOption("session", 's', "Session to call (default: the only one listening)"));

    var palette_cmd = app.createCommand("palette", "Per-pane palette namespaces");
    palette_cmd.setProperty(.help_on_empty_args);

    var palette_list = app.createCommand("list", "Panes a palette change would reach");
    try palette_list.addArg(Arg.booleanOption("json", 'j', "Output reachable panes as JSON"));
    try addProfileArgs(&palette_list);

    var palette_set = app.createCommand("set", "Patch entries: <i>=#rrggbb or fg/bg/cursor");
    try palette_set.addArg(Arg.multiValuesPositional("entries", "Color entries in <i>=#rrggbb or fg/bg/cursor=#rrggbb form", null));
    try palette_set.addArg(Arg.singleValueOption("ns", null, "Namespace, or '*' for all"));
    try palette_set.addArg(Arg.booleanOption("all", 'a', "Every namespace (same as --ns '*')"));
    try palette_set.addArg(Arg.singleValueOption("from", 'f', "Read entries from a colours file"));
    try palette_set.addArg(Arg.singleValueOption("pane", 'p', "Pane uuid (default: every live pane)"));
    try addProfileArgs(&palette_set);

    var palette_use = app.createCommand("use", "Select a namespace for what the pane draws next");
    try palette_use.addArg(Arg.singleValueOption("ns", null, "Palette namespace to activate"));
    try palette_use.addArg(Arg.singleValueOption("pane", 'p', "Pane uuid (default: current or every live pane)"));
    try addProfileArgs(&palette_use);

    var palette_end = app.createCommand("end", "Pop the selected namespace");
    try palette_end.addArg(Arg.singleValueOption("pane", 'p', "Pane uuid (default: current or every live pane)"));
    try addProfileArgs(&palette_end);

    var palette_drop = app.createCommand("drop", "Release a namespace binding");
    try palette_drop.addArg(Arg.singleValueOption("ns", null, "Palette namespace to release"));
    try palette_drop.addArg(Arg.singleValueOption("pane", 'p', "Pane uuid (default: every live pane)"));
    try addProfileArgs(&palette_drop);

    var palette_get = app.createCommand("get", "Show the colours a pane actually has set");
    try palette_get.addArg(Arg.multiValuesPositional("indices", "Palette indices or fg/bg/cursor names to query", null));
    try palette_get.addArg(Arg.singleValueOption("ns", null, "Only this namespace"));
    try palette_get.addArg(Arg.singleValueOption("pane", 'p', "Pane uuid (default: every live pane)"));
    try addProfileArgs(&palette_get);

    var palette_reset = app.createCommand("reset", "Forget a namespace's colours (default: all)");
    try palette_reset.addArg(Arg.singleValueOption("ns", null, "Namespace, or '*' for all"));
    try palette_reset.addArg(Arg.booleanOption("all", 'a', "Every namespace (same as --ns '*')"));
    try palette_reset.addArg(Arg.singleValueOption("pane", 'p', "Pane uuid (default: every live pane)"));
    try addProfileArgs(&palette_reset);

    try palette_cmd.addSubcommands(&[_]yazap.Command{ palette_list, palette_get, palette_set, palette_use, palette_end, palette_drop, palette_reset });

    try root.addSubcommands(&[_]yazap.Command{ top_attach, top_detach, top_new, top_list, top_kill, ses_cmd, layout_cmd, pod_cmd, terminal_cmd, web_cmd, syslink_cmd, gui_cmd, shp_cmd, pop_cmd, record_cmd, config_cmd, allow_cmd, profile_cmd, palette_cmd, api_cmd, plugin_cmd, lua_api_cmd, version_cmd });
    ensureArgDescriptions(root);

    const raw_args = try init.minimal.args.toSlice(init.arena.allocator());

    var normalized_args: std.ArrayList([:0]const u8) = .empty;
    defer normalized_args.deinit(allocator);

    var owned_alias_args: std.ArrayList([:0]u8) = .empty;
    defer {
        for (owned_alias_args.items) |item| allocator.free(item);
        owned_alias_args.deinit(allocator);
    }

    // Alias normalisation applies to the first non-flag token, not literally
    // argv[1]: with a root flag in front (`hexe --profile work ses list`) the
    // subcommand moves, and `ses`/`mux`/`pop` stopped being recognised.
    var normalized_command = false;
    var skip_flag_value = false;
    for (raw_args[1..]) |arg| {
        const is_flag = arg.len > 0 and arg[0] == '-';
        const takes_value = is_flag and !std.mem.containsAtLeast(u8, arg, 1, "=") and
            (std.mem.eql(u8, arg, "--profile") or std.mem.eql(u8, arg, "-P") or
                std.mem.eql(u8, arg, "--instance") or std.mem.eql(u8, arg, "-I") or
                std.mem.eql(u8, arg, "--remote") or std.mem.eql(u8, arg, "--remote-user") or
                std.mem.eql(u8, arg, "--identity") or std.mem.eql(u8, arg, "--trust"));
        const consume_as_value = skip_flag_value;
        skip_flag_value = takes_value;

        const mapped = if (!normalized_command and !is_flag and !consume_as_value) blk: {
            normalized_command = true;
            break :blk normalizeTopLevelCommand(arg);
        } else arg;
        if (!std.mem.eql(u8, mapped, arg)) {
            const duped = try allocator.dupeSentinel(u8, mapped, 0);
            try owned_alias_args.append(allocator, duped);
            try normalized_args.append(allocator, duped);
        } else {
            try normalized_args.append(allocator, arg);
        }
    }

    if (try help.tryHandleHelp(root, normalized_args.items)) {
        return;
    }

    const matches = app.parseFrom(init.io, normalized_args.items) catch {
        cli_ui.printErrHint("Run 'hexe --help' for usage.", .{});
        std.process.exit(1);
    };

    // Before the profile is resolved: asking the version must not start a
    // daemon, read a config or care which profile it would have used.
    if (matches.containsArg("version") or matches.subcommandMatches("version") != null) {
        try printVersion();
        return;
    }

    // Must run before any path is resolved: every socket/state/log path is
    // derived from HEXE_INSTANCE. A flag beats the environment; HEXE_PROFILE is
    // simply the other spelling of HEXE_INSTANCE.
    if (!hasInstanceEnv()) {
        if (core.compat.getenv("HEXE_PROFILE")) |name| setInstanceFromCli(name);
    }
    if (matches.getSingleValue("profile")) |name| setInstanceFromCli(name);
    if (matches.getSingleValue("instance")) |name| setInstanceFromCli(name);
    root_remote_args = .{
        .remote = matches.getSingleValue("remote") orelse "",
        .user = matches.getSingleValue("remote-user") orelse "",
        .identity = matches.getSingleValue("identity") orelse "",
        .trust = matches.getSingleValue("trust") orelse "",
    };
    if (root_remote_args.remote.len > 0) applyCliRemote(matches);
    // Set before anything reads a config: a plugin runs during the config load,
    // so deciding afterwards would be deciding too late.
    if (matches.containsArg("noplugin")) core.lua_runtime.setPluginsEnabled(false);

    // yazap turns a repeated flag into a multi-value, and getSingleValue then
    // answers null — which `orelse "*"` quietly widened into "every namespace in
    // every pane". Repeating a flag is a mistake, not a request to broadcast.
    const repeated = struct {
        fn check(sub: anytype, flag: []const u8) bool {
            const vals = sub.getMultiValues(flag) orelse return false;
            if (vals.len <= 1) return false;
            cli_ui.printErr("--{s} given more than once", .{flag});
            return true;
        }
    }.check;

    if (matches.subcommandMatches("lua-api")) |_| {
        try cli_cmds.runLuaApi();
        return;
    }

    if (matches.subcommandMatches("plugin")) |plugin_matches| {
        if (plugin_matches.subcommandMatches("list")) |m| {
            try cli_cmds.runPluginList(allocator, m.containsArg("json"));
            return;
        }
        try cli_cmds.runPluginList(allocator, false);
        return;
    }

    if (matches.subcommandMatches("api")) |m| {
        return api_cmd_impl.run(
            allocator,
            m.getSingleValue("call") orelse "",
            m.getSingleValue("arg"),
            m.getSingleValue("arg2"),
            m.getSingleValue("session"),
        );
    }

    if (matches.subcommandMatches("palette")) |m| {
        if (m.subcommandMatches("list")) |sub| {
            if (profileArg(sub).len > 0) setInstanceFromCli(profileArg(sub));
            return palette_cmds.runPaletteList(allocator, sub.containsArg("json"));
        }
        if (m.subcommandMatches("set")) |sub| {
            if (profileArg(sub).len > 0) setInstanceFromCli(profileArg(sub));
            if (repeated(sub, "ns") or repeated(sub, "pane")) return error.BadArgument;
            const ns = if (sub.containsArg("all")) "*" else (sub.getSingleValue("ns") orelse "*");
            return palette_cmds.runPaletteSet(
                allocator,
                ns,
                sub.getSingleValue("from") orelse "",
                sub.getSingleValue("pane") orelse "",
                sub.getMultiValues("entries") orelse &[_][]const u8{},
            );
        }
        if (m.subcommandMatches("get")) |sub| {
            if (profileArg(sub).len > 0) setInstanceFromCli(profileArg(sub));
            return palette_cmds.runPaletteGet(
                allocator,
                sub.getSingleValue("ns") orelse "",
                sub.getSingleValue("pane") orelse "",
                sub.getMultiValues("indices") orelse &[_][]const u8{},
            );
        }
        if (m.subcommandMatches("reset")) |sub| {
            if (profileArg(sub).len > 0) setInstanceFromCli(profileArg(sub));
            const ns = if (sub.containsArg("all")) "*" else (sub.getSingleValue("ns") orelse "*");
            return palette_cmds.runPaletteVerb(
                allocator,
                "reset",
                ns,
                sub.getSingleValue("pane") orelse "",
            );
        }
        inline for (.{ "use", "end", "drop" }) |verb| {
            if (m.subcommandMatches(verb)) |sub| {
                if (profileArg(sub).len > 0) setInstanceFromCli(profileArg(sub));
                return palette_cmds.runPaletteVerb(
                    allocator,
                    verb,
                    sub.getSingleValue("ns") orelse "",
                    sub.getSingleValue("pane") orelse "",
                );
            }
        }
        return;
    }

    if (matches.subcommandMatches("profile")) |profile_matches| {
        if (profile_matches.subcommandMatches("list")) |_| {
            try profile_cmds.runProfileList(allocator);
            return;
        }
        return;
    }

    if (!matches.containsArgs()) {
        // Bare `hexe`: the frontend asks — in a popup, once it owns the screen —
        // whether to attach to a session already rooted here, then whether to
        // load .hexe.lua. HEXE_SKIP_LOCAL_CONFIG=1 keeps the unattended
        // straight-to-new-session behaviour for scripts.
        try runTerminalNew("", null, "", "", false, .{}, shouldPromptOnStartup());
        return;
    }

    if (matches.subcommandMatches("attach")) |m| {
        const instance = profileArg(m);
        if (instance.len > 0) setInstanceFromCli(instance);
        const log_level = parseCliLogLevel(m.getSingleValue("log")) catch std.process.exit(1);
        try runTerminalAttach(
            m.getSingleValue("name") orelse "",
            log_level,
            m.getSingleValue("logfile") orelse "",
            m.getSingleValue("ses-socket") orelse "",
            m.containsArg("no-autostart-ses"),
            .{
                .remote = m.getSingleValue("remote") orelse root_remote_args.remote,
                .user = m.getSingleValue("user") orelse root_remote_args.user,
                .identity = m.getSingleValue("identity") orelse root_remote_args.identity,
                .trust = m.getSingleValue("trust") orelse root_remote_args.trust,
            },
        );
        return;
    }

    if (matches.subcommandMatches("detach")) |m| {
        const instance = profileArg(m);
        if (instance.len > 0) setInstanceFromCli(instance);
        applyCliRemote(m);
        try cli_cmds.runDetach(allocator, m.getSingleValue("target") orelse "");
        return;
    }

    if (matches.subcommandMatches("new")) |m| {
        const instance = profileArg(m);
        if (instance.len > 0) {
            setInstanceFromCli(instance);
            if (m.containsArg("test-only")) setTestOnlyEnv();
        } else if (m.containsArg("test-only")) {
            setGeneratedTestInstance();
        }
        const log_level = parseCliLogLevel(m.getSingleValue("log")) catch std.process.exit(1);
        try runTerminalNew(
            m.getSingleValue("name") orelse "",
            log_level,
            m.getSingleValue("logfile") orelse "",
            m.getSingleValue("ses-socket") orelse "",
            m.containsArg("no-autostart-ses"),
            .{
                .remote = m.getSingleValue("remote") orelse root_remote_args.remote,
                .user = m.getSingleValue("user") orelse root_remote_args.user,
                .identity = m.getSingleValue("identity") orelse root_remote_args.identity,
                .trust = m.getSingleValue("trust") orelse root_remote_args.trust,
            },
            false,
        );
        return;
    }

    if (matches.subcommandMatches("list")) |m| {
        const instance = profileArg(m);
        if (instance.len > 0) setInstanceFromCli(instance);
        applyCliRemote(m);
        try cli_cmds.runList(allocator, m.containsArg("details"), m.containsArg("json"), m.getSingleValue("dir") orelse "");
        return;
    }

    if (matches.subcommandMatches("kill")) |m| {
        const instance = profileArg(m);
        if (instance.len > 0) setInstanceFromCli(instance);
        applyCliRemote(m);
        try cli_cmds.runTerminalKill(allocator, m.getSingleValue("id") orelse "");
        return;
    }

    if (matches.subcommandMatches("session")) |ses_matches| {
        if (ses_matches.subcommandMatches("daemon")) |m| {
            const instance = profileArg(m);
            if (instance.len > 0) setInstanceFromCli(instance);
            if (m.containsArg("test-only")) {
                setTestOnlyEnv();
                if (!hasInstanceEnv()) {
                    cli_ui.printErr("--test-only requires --instance or HEXE_INSTANCE", .{});
                    return;
                }
            }
            const log_level = parseCliLogLevel(m.getSingleValue("log")) catch std.process.exit(1);
            try runSesDaemon(m.containsArg("foreground"), log_level, m.getSingleValue("logfile") orelse "");
            return;
        }
        if (ses_matches.subcommandMatches("status")) |m| {
            const instance = profileArg(m);
            if (instance.len > 0) setInstanceFromCli(instance);
            try runSesStatus(allocator);
            return;
        }
        if (ses_matches.subcommandMatches("list")) |m| {
            const instance = profileArg(m);
            if (instance.len > 0) setInstanceFromCli(instance);
            applyCliRemote(m);
            try cli_cmds.runList(allocator, m.containsArg("details"), m.containsArg("json"), m.getSingleValue("dir") orelse "");
            return;
        }
        if (ses_matches.subcommandMatches("detach")) |m| {
            const instance = profileArg(m);
            if (instance.len > 0) setInstanceFromCli(instance);
            applyCliRemote(m);
            try cli_cmds.runDetach(allocator, m.getSingleValue("target") orelse "");
            return;
        }
        if (ses_matches.subcommandMatches("kill")) |m| {
            const instance = profileArg(m);
            if (instance.len > 0) setInstanceFromCli(instance);
            applyCliRemote(m);
            try cli_cmds.runSesKill(allocator, m.getSingleValue("target") orelse "");
            return;
        }
        if (ses_matches.subcommandMatches("clear")) |m| {
            const instance = profileArg(m);
            if (instance.len > 0) setInstanceFromCli(instance);
            if (m.containsArg("orphans")) {
                try cli_cmds.runSesClearOrphans(allocator, m.containsArg("force"));
            } else {
                try cli_cmds.runSesClear(allocator, m.containsArg("force"));
            }
            return;
        }
        if (ses_matches.subcommandMatches("export")) |m| {
            const instance = profileArg(m);
            if (instance.len > 0) setInstanceFromCli(instance);
            try ses_export.run(allocator, m.getSingleValue("session") orelse "", m.getSingleValue("output") orelse "");
            return;
        }
        if (ses_matches.subcommandMatches("stats")) |m| {
            const instance = profileArg(m);
            if (instance.len > 0) setInstanceFromCli(instance);
            try ses_stats.run(allocator);
            return;
        }
        if (ses_matches.subcommandMatches("pipe")) |m| {
            const instance = profileArg(m);
            if (instance.len > 0) setInstanceFromCli(instance);
            try ses_pipe.run(allocator, m.getSingleValue("ses-socket") orelse "");
            return;
        }
        if (ses_matches.subcommandMatches("serve-http")) |m| {
            const instance = profileArg(m);
            if (instance.len > 0) setInstanceFromCli(instance);
            applyCliRemote(m);
            try ses_serve_http.run(allocator, .{
                .bind = m.getSingleValue("bind") orelse "",
                .session_filter = m.getSingleValue("session") orelse "",
                .read_only = m.containsArg("read-only"),
                .no_auth = m.containsArg("no-auth"),
            });
            return;
        }
    } else if (matches.subcommandMatches("allow")) |m| {
        try runAllow(allocator, m.getSingleValue("path") orelse "");
    } else if (matches.subcommandMatches("layout")) |layout_matches| {
        if (layout_matches.subcommandMatches("list")) |m| {
            try cli_cmds.runSessionLayoutList(allocator, m.containsArg("json"));
            return;
        }
        if (layout_matches.subcommandMatches("open")) |m| {
            const instance = profileArg(m);
            if (instance.len > 0) setInstanceFromCli(instance);
            const log_level = parseCliLogLevel(m.getSingleValue("log")) catch std.process.exit(1);
            try cli_cmds.runSesOpen(
                allocator,
                m.getSingleValue("target") orelse ".",
                log_level,
                m.getSingleValue("logfile") orelse "",
                instance,
            );
            return;
        }
        if (layout_matches.subcommandMatches("save")) |m| {
            const instance = profileArg(m);
            if (instance.len > 0) setInstanceFromCli(instance);
            const scope_raw = m.getSingleValue("scope") orelse "both";
            const scope = std.meta.stringToEnum(cli_cmds.LayoutSaveScope, scope_raw) orelse {
                cli_ui.printErr("invalid --scope (use local|global|both)", .{});
                return;
            };
            try cli_cmds.runSesFreeze(allocator, scope, m.getSingleValue("name") orelse "");
            return;
        }
        if (layout_matches.subcommandMatches("delete")) |m| {
            try cli_cmds.runSessionLayoutDelete(allocator, m.getSingleValue("name") orelse "");
            return;
        }
    } else if (matches.subcommandMatches("pod")) |pod_matches| {
        if (pod_matches.subcommandMatches("daemon")) |m| {
            const instance = profileArg(m);
            if (instance.len > 0) setInstanceFromCli(instance);
            if (m.containsArg("test-only")) {
                setTestOnlyEnv();
                if (!hasInstanceEnv()) {
                    cli_ui.printErr("--test-only requires --instance or HEXE_INSTANCE", .{});
                    return;
                }
            }
            const log_level = parseCliLogLevel(m.getSingleValue("log")) catch std.process.exit(1);
            try runPodDaemon(
                m.containsArg("foreground"),
                m.getSingleValue("uuid") orelse "",
                m.getSingleValue("name") orelse "",
                m.getSingleValue("socket") orelse "",
                m.getSingleValue("shell") orelse "",
                m.getSingleValue("cwd") orelse "",
                m.getSingleValue("labels") orelse "",
                m.containsArg("write-meta"),
                m.containsArg("no-write-meta"),
                m.containsArg("write-alias"),
                log_level,
                m.getSingleValue("logfile") orelse "",
            );
            return;
        }
        if (pod_matches.subcommandMatches("list")) |m| {
            const alive_only = m.containsArg("alive");
            const probe = m.containsArg("probe") or alive_only;
            try cli_cmds.runPodList(allocator, m.getSingleValue("where") orelse "", probe, alive_only, m.containsArg("json"));
            return;
        }
        if (pod_matches.subcommandMatches("new")) |m| {
            const instance = profileArg(m);
            if (instance.len > 0) setInstanceFromCli(instance);
            if (m.containsArg("test-only")) {
                setTestOnlyEnv();
                if (!hasInstanceEnv()) {
                    cli_ui.printErr("--test-only requires --instance or HEXE_INSTANCE", .{});
                    return;
                }
            }
            const log_level = parseCliLogLevel(m.getSingleValue("log")) catch std.process.exit(1);
            try cli_cmds.runPodNew(
                allocator,
                m.getSingleValue("name") orelse "",
                m.getSingleValue("shell") orelse "",
                m.getSingleValue("cwd") orelse "",
                m.getSingleValue("labels") orelse "",
                m.containsArg("alias"),
                log_level,
                m.getSingleValue("logfile") orelse "",
                m.containsArg("json"),
            );
            return;
        }
        if (pod_matches.subcommandMatches("send")) |m| {
            try cli_cmds.runPodSend(
                allocator,
                m.getSingleValue("uuid") orelse "",
                m.getSingleValue("name") orelse "",
                m.getSingleValue("socket") orelse "",
                .{
                    .enter = m.containsArg("enter"),
                    .ctrl = m.getSingleValue("ctrl") orelse "",
                    .key = m.getSingleValue("key") orelse "",
                    .paste = m.containsArg("paste"),
                    .stdin = m.containsArg("stdin"),
                    .text = m.getSingleValue("text") orelse "",
                },
            );
            return;
        }
        if (pod_matches.subcommandMatches("read")) |m| {
            try commands.pod_send.runPodRead(
                allocator,
                m.getSingleValue("uuid") orelse "",
                m.getSingleValue("name") orelse "",
                m.getSingleValue("socket") orelse "",
                .{
                    .lines = try parseCountArg(m.getSingleValue("lines"), "lines"),
                    .offset = try parseCountArg(m.getSingleValue("offset"), "offset"),
                    .commands = try parseCountArg(m.getSingleValue("commands"), "commands"),
                    .rows = m.getSingleValue("rows") orelse "",
                    .viewport = m.containsArg("viewport"),
                    .all = m.containsArg("all"),
                    .prompt = m.containsArg("prompt"),
                    .prompts = try parseCountArg(m.getSingleValue("prompts"), "prompts"),
                    .format = m.getSingleValue("format") orelse "plain",
                    .json = m.containsArg("json"),
                },
            );
            return;
        }
        if (pod_matches.subcommandMatches("wait")) |m| {
            const lines_val = try parseCountArg(m.getSingleValue("lines"), "lines");
            const idle_ms: u64 = if (m.getSingleValue("idle-ms")) |raw|
                std.fmt.parseInt(u64, raw, 10) catch {
                    cli_ui.printErr("--idle-ms wants a non-negative integer, not '{s}'", .{raw});
                    return error.InvalidArgument;
                }
            else
                1500;
            const timeout_ms: u64 = if (m.getSingleValue("timeout")) |raw|
                std.fmt.parseInt(u64, raw, 10) catch {
                    cli_ui.printErr("--timeout wants a non-negative integer in ms, not '{s}'", .{raw});
                    return error.InvalidArgument;
                }
            else
                0;
            const interval_ms: u64 = if (m.getSingleValue("interval")) |raw|
                @max(std.fmt.parseInt(u64, raw, 10) catch {
                    cli_ui.printErr("--interval wants a positive integer in ms, not '{s}'", .{raw});
                    return error.InvalidArgument;
                }, 10)
            else
                100;
            try commands.mux_wait.runPodWait(
                allocator,
                m.getSingleValue("uuid") orelse "",
                m.getSingleValue("name") orelse "",
                m.getSingleValue("socket") orelse "",
                .{
                    .until = m.getSingleValue("until") orelse "",
                    .pattern = m.getSingleValue("pattern") orelse "",
                    .lines = if (lines_val > 0) lines_val else 40,
                    .idle_ms = idle_ms,
                    .timeout_ms = timeout_ms,
                    .interval_ms = interval_ms,
                    .mirror_exit = m.containsArg("mirror-exit"),
                    .print_output = m.containsArg("print"),
                    .json = m.containsArg("json"),
                },
            );
            return;
        }
        if (pod_matches.subcommandMatches("run")) |m| {
            const lines_val = try parseCountArg(m.getSingleValue("lines"), "lines");
            const timeout_ms: u64 = if (m.getSingleValue("timeout")) |raw|
                std.fmt.parseInt(u64, raw, 10) catch {
                    cli_ui.printErr("--timeout wants a non-negative integer in ms, not '{s}'", .{raw});
                    return error.InvalidArgument;
                }
            else
                0;
            const idle_ms: u64 = if (m.getSingleValue("idle-ms")) |raw|
                std.fmt.parseInt(u64, raw, 10) catch {
                    cli_ui.printErr("--idle-ms wants a non-negative integer, not '{s}'", .{raw});
                    return error.InvalidArgument;
                }
            else
                0;
            try commands.mux_run.runPodRun(
                allocator,
                m.getSingleValue("uuid") orelse "",
                m.getSingleValue("name") orelse "",
                m.getSingleValue("socket") orelse "",
                .{
                    .cmd = m.getSingleValue("command") orelse "",
                    .timeout_ms = timeout_ms,
                    .idle_ms = idle_ms,
                    .lines = if (lines_val > 0) lines_val else 80,
                    .json = m.containsArg("json"),
                },
            );
            return;
        }
        if (pod_matches.subcommandMatches("attach")) |m| {
            try cli_cmds.runPodAttach(
                allocator,
                m.getSingleValue("uuid") orelse "",
                m.getSingleValue("name") orelse "",
                m.getSingleValue("socket") orelse "",
                m.getSingleValue("detach") orelse "",
                m.getSingleValue("record") orelse "",
                m.containsArg("capture-input"),
            );
            return;
        }
        if (pod_matches.subcommandMatches("record")) |m| {
            const out = m.getSingleValue("out") orelse "";
            if (out.len == 0) {
                cli_ui.printErr("--out is required for pod record", .{});
                std.process.exit(1);
            }
            const idle_limit = parseOptionalPositiveF64(m.getSingleValue("idle-time-limit")) catch std.process.exit(1);
            try cli_cmds.runPodRecord(
                allocator,
                m.getSingleValue("uuid") orelse "",
                m.getSingleValue("name") orelse "",
                m.getSingleValue("socket") orelse "",
                out,
                m.containsArg("capture-input"),
                .{
                    .title = m.getSingleValue("title") orelse "",
                    .idle_time_limit = idle_limit,
                },
            );
            return;
        }
        if (pod_matches.subcommandMatches("kill")) |m| {
            try cli_cmds.runPodKill(
                allocator,
                m.getSingleValue("uuid") orelse "",
                m.getSingleValue("name") orelse "",
                m.getSingleValue("signal") orelse "",
                m.containsArg("force"),
            );
            return;
        }
        if (pod_matches.subcommandMatches("share")) |m| {
            try cli_cmds.runPodShare(
                allocator,
                m.getSingleValue("uuid") orelse "",
                m.getSingleValue("name") orelse "",
                m.getSingleValue("socket") orelse "",
                m.containsArg("on"),
                m.containsArg("off"),
                m.containsArg("json"),
            );
            return;
        }
        if (pod_matches.subcommandMatches("gc")) |m| {
            try cli_cmds.runPodGc(allocator, m.containsArg("dry-run"));
            return;
        }
    } else if (matches.subcommandMatches("terminal")) |mux_matches| {
        if (mux_matches.subcommandMatches("new")) |m| {
            const instance = profileArg(m);
            if (instance.len > 0) {
                setInstanceFromCli(instance);
                if (m.containsArg("test-only")) setTestOnlyEnv();
            } else if (m.containsArg("test-only")) {
                setGeneratedTestInstance();
            }
            const log_level = parseCliLogLevel(m.getSingleValue("log")) catch std.process.exit(1);
            try runTerminalNew(
                m.getSingleValue("name") orelse "",
                log_level,
                m.getSingleValue("logfile") orelse "",
                m.getSingleValue("ses-socket") orelse "",
                m.containsArg("no-autostart-ses"),
                .{
                    .remote = m.getSingleValue("remote") orelse root_remote_args.remote,
                    .user = m.getSingleValue("user") orelse root_remote_args.user,
                    .identity = m.getSingleValue("identity") orelse root_remote_args.identity,
                    .trust = m.getSingleValue("trust") orelse root_remote_args.trust,
                },
                // `hexe mux new` is always an explicit "give me a new one".
                false,
            );
            return;
        }
        if (mux_matches.subcommandMatches("kill")) |m| {
            const instance = profileArg(m);
            if (instance.len > 0) setInstanceFromCli(instance);
            applyCliRemote(m);
            try cli_cmds.runTerminalKill(allocator, m.getSingleValue("id") orelse "");
            return;
        }
        if (mux_matches.subcommandMatches("close")) |m| {
            const instance = profileArg(m);
            if (instance.len > 0) setInstanceFromCli(instance);
            applyCliRemote(m);
            try cli_cmds.runTerminalKill(allocator, m.getSingleValue("id") orelse "");
            return;
        }
        if (mux_matches.subcommandMatches("attach")) |m| {
            const instance = profileArg(m);
            if (instance.len > 0) setInstanceFromCli(instance);
            const log_level = parseCliLogLevel(m.getSingleValue("log")) catch std.process.exit(1);
            try runTerminalAttach(
                m.getSingleValue("name") orelse "",
                log_level,
                m.getSingleValue("logfile") orelse "",
                m.getSingleValue("ses-socket") orelse "",
                m.containsArg("no-autostart-ses"),
                .{
                    .remote = m.getSingleValue("remote") orelse root_remote_args.remote,
                    .user = m.getSingleValue("user") orelse root_remote_args.user,
                    .identity = m.getSingleValue("identity") orelse root_remote_args.identity,
                    .trust = m.getSingleValue("trust") orelse root_remote_args.trust,
                },
            );
            return;
        }
        if (mux_matches.subcommandMatches("detach")) |m| {
            const instance = profileArg(m);
            if (instance.len > 0) setInstanceFromCli(instance);
            applyCliRemote(m);
            try cli_cmds.runDetach(allocator, m.getSingleValue("target") orelse "");
            return;
        }
        if (mux_matches.subcommandMatches("list")) |m| {
            const instance = profileArg(m);
            if (instance.len > 0) setInstanceFromCli(instance);
            applyCliRemote(m);
            try cli_cmds.runList(allocator, m.containsArg("details"), m.containsArg("json"), m.getSingleValue("dir") orelse "");
            return;
        }
        if (mux_matches.subcommandMatches("record")) |m| {
            const instance = profileArg(m);
            if (instance.len > 0) setInstanceFromCli(instance);
            const out = m.getSingleValue("out") orelse "";
            if (out.len == 0) {
                cli_ui.printErr("--out is required for terminal record", .{});
                std.process.exit(1);
            }
            const session = m.getSingleValue("session") orelse "";
            if (session.len == 0) {
                cli_ui.printErr("session name required", .{});
                cli_ui.printErrHint("Usage: hexe terminal record <session> --out FILE", .{});
                std.process.exit(1);
            }
            const idle_limit = parseOptionalPositiveF64(m.getSingleValue("idle-time-limit")) catch std.process.exit(1);
            const cols = parseOptionalU16(m.getSingleValue("cols"), "cols") catch std.process.exit(1);
            const rows = parseOptionalU16(m.getSingleValue("rows"), "rows") catch std.process.exit(1);
            try cli_cmds.runMuxRecord(
                allocator,
                session,
                out,
                m.containsArg("capture-input"),
                .{
                    .title = m.getSingleValue("title") orelse "",
                    .idle_time_limit = idle_limit,
                    .cols = cols,
                    .rows = rows,
                },
            );
            return;
        }
        if (mux_matches.subcommandMatches("float")) |m| {
            const instance = profileArg(m);
            if (instance.len > 0) setInstanceFromCli(instance);
            const sub = m.containsArg("sub");
            const exit_key = m.getSingleValue("key") orelse (if (sub) "" else "Esc");
            try cli_cmds.runMuxFloat(
                allocator,
                m.getSingleValue("command") orelse "",
                m.getSingleValue("title") orelse "",
                m.getSingleValue("cwd") orelse "",
                m.getSingleValue("result-file") orelse "",
                m.containsArg("pass-env"),
                m.getSingleValue("extra-env") orelse "",
                m.containsArg("isolated"),
                m.getSingleValue("isolation") orelse "",
                m.getSingleValue("size") orelse "",
                exit_key,
                sub,
            );
            return;
        }
        if (mux_matches.subcommandMatches("notify")) |m| {
            const instance = profileArg(m);
            if (instance.len > 0) setInstanceFromCli(instance);
            try cli_cmds.runNotify(
                allocator,
                try paneTargetOf(m),
                m.containsArg("broadcast"),
                m.getSingleValue("message") orelse "",
            );
            return;
        }
        if (mux_matches.subcommandMatches("send")) |m| {
            const instance = profileArg(m);
            if (instance.len > 0) setInstanceFromCli(instance);
            applyCliRemote(m);
            try cli_cmds.runSend(
                allocator,
                try paneTargetOf(m),
                .{
                    .broadcast = m.containsArg("broadcast"),
                    .enter = m.containsArg("enter"),
                    .ctrl = m.getSingleValue("ctrl") orelse "",
                    .key = m.getSingleValue("key") orelse "",
                    .paste = m.containsArg("paste"),
                    .stdin = m.containsArg("stdin"),
                    .text = m.getSingleValue("text") orelse "",
                },
            );
            return;
        }
        if (mux_matches.subcommandMatches("layout")) |m| {
            if (m.subcommandMatches("save")) |save_matches| {
                try cli_cmds.runLayoutSave(allocator, save_matches.getSingleValue("name") orelse "");
                return;
            }
            if (m.subcommandMatches("load")) |load_matches| {
                try cli_cmds.runLayoutLoad(allocator, load_matches.getSingleValue("name") orelse "");
                return;
            }
            if (m.subcommandMatches("list")) |_| {
                try cli_cmds.runLayoutList(allocator);
                return;
            }
        }
        if (mux_matches.subcommandMatches("focus")) |m| {
            try cli_cmds.runFocusMove(allocator, m.getSingleValue("dir") orelse "");
            return;
        }
        if (mux_matches.subcommandMatches("read")) |m| {
            const instance = profileArg(m);
            if (instance.len > 0) setInstanceFromCli(instance);
            applyCliRemote(m);
            try cli_cmds.runRead(
                allocator,
                try paneTargetOf(m),
                .{
                    .lines = try parseCountArg(m.getSingleValue("lines"), "lines"),
                    .offset = try parseCountArg(m.getSingleValue("offset"), "offset"),
                    .commands = try parseCountArg(m.getSingleValue("commands"), "commands"),
                    .rows = m.getSingleValue("rows") orelse "",
                    .viewport = m.containsArg("viewport"),
                    .all = m.containsArg("all"),
                    .prompt = m.containsArg("prompt"),
                    .prompts = try parseCountArg(m.getSingleValue("prompts"), "prompts"),
                    .format = m.getSingleValue("format") orelse "plain",
                    .json = m.containsArg("json"),
                },
            );
            return;
        }
        if (mux_matches.subcommandMatches("run")) |m| {
            const instance = profileArg(m);
            if (instance.len > 0) setInstanceFromCli(instance);
            applyCliRemote(m);
            const lines_val = try parseCountArg(m.getSingleValue("lines"), "lines");
            const timeout_ms: u64 = if (m.getSingleValue("timeout")) |raw|
                std.fmt.parseInt(u64, raw, 10) catch {
                    cli_ui.printErr("--timeout wants a non-negative integer in ms, not '{s}'", .{raw});
                    return error.InvalidArgument;
                }
            else
                0;
            const idle_ms: u64 = if (m.getSingleValue("idle-ms")) |raw|
                std.fmt.parseInt(u64, raw, 10) catch {
                    cli_ui.printErr("--idle-ms wants a non-negative integer, not '{s}'", .{raw});
                    return error.InvalidArgument;
                }
            else
                0;
            try commands.mux_run.runTerminalRun(allocator, .{
                .target = try paneTargetOf(m),
                .cmd = m.getSingleValue("command") orelse "",
                .timeout_ms = timeout_ms,
                .idle_ms = idle_ms,
                .lines = if (lines_val > 0) lines_val else 80,
                .json = m.containsArg("json"),
            });
            return;
        }
        if (mux_matches.subcommandMatches("info")) |m| {
            const instance = profileArg(m);
            if (instance.len > 0) setInstanceFromCli(instance);
            applyCliRemote(m);
            try cli_cmds.runInfo(allocator, try paneTargetOf(m));
            return;
        }
        if (mux_matches.subcommandMatches("status")) |m| {
            const instance = profileArg(m);
            if (instance.len > 0) setInstanceFromCli(instance);
            try commands.mux_status.runStatus(allocator, .{
                .target = try paneTargetOf(m),
                .status = m.getSingleValue("status") orelse "",
                .note = m.getSingleValue("note") orelse "",
                .clear = m.containsArg("clear"),
                .attention = m.containsArg("attention"),
                .json = m.containsArg("json"),
            });
            return;
        }
        if (mux_matches.subcommandMatches("wait")) |m| {
            const instance = profileArg(m);
            if (instance.len > 0) setInstanceFromCli(instance);
            applyCliRemote(m);
            const lines_val = try parseCountArg(m.getSingleValue("lines"), "lines");
            const idle_ms: u64 = if (m.getSingleValue("idle-ms")) |raw|
                std.fmt.parseInt(u64, raw, 10) catch {
                    cli_ui.printErr("--idle-ms wants a non-negative integer, not '{s}'", .{raw});
                    return error.InvalidArgument;
                }
            else
                1500;
            const timeout_ms: u64 = if (m.getSingleValue("timeout")) |raw|
                std.fmt.parseInt(u64, raw, 10) catch {
                    cli_ui.printErr("--timeout wants a non-negative integer in ms, not '{s}'", .{raw});
                    return error.InvalidArgument;
                }
            else
                0;
            const interval_ms: u64 = if (m.getSingleValue("interval")) |raw|
                @max(std.fmt.parseInt(u64, raw, 10) catch {
                    cli_ui.printErr("--interval wants a positive integer in ms, not '{s}'", .{raw});
                    return error.InvalidArgument;
                }, 10)
            else
                100;
            try commands.mux_wait.runWait(allocator, .{
                .target = try paneTargetOf(m),
                .until = m.getSingleValue("until") orelse "",
                .pattern = m.getSingleValue("pattern") orelse "",
                .lines = if (lines_val > 0) lines_val else 40,
                .idle_ms = idle_ms,
                .timeout_ms = timeout_ms,
                .interval_ms = interval_ms,
                .mirror_exit = m.containsArg("mirror-exit"),
                .print_output = m.containsArg("print"),
                .json = m.containsArg("json"),
            });
            return;
        }
    } else if (matches.subcommandMatches("web")) |web_matches| {
        if (web_matches.subcommandMatches("inspect-snapshot")) |m| {
            try runWebInspectSnapshot(allocator, m.getSingleValue("snapshot") orelse "");
            return;
        }
        if (web_matches.subcommandMatches("probe")) |m| {
            try runWebProbe(
                allocator,
                m.getSingleValue("ses-socket") orelse "",
                m.containsArg("no-autostart-ses"),
            );
            return;
        }
        if (web_matches.subcommandMatches("serve")) |m| {
            try runWebServe(
                allocator,
                m.getSingleValue("ses-socket") orelse "",
                m.containsArg("no-autostart-ses"),
            );
            return;
        }
    } else if (matches.subcommandMatches("syslink")) |syslink_matches| {
        if (syslink_matches.subcommandMatches("inspect-snapshot")) |m| {
            try runSyslinkInspectSnapshot(allocator, m.getSingleValue("snapshot") orelse "");
            return;
        }
        if (syslink_matches.subcommandMatches("probe")) |m| {
            try runSyslinkProbe(
                allocator,
                m.getSingleValue("ses-socket") orelse "",
                m.containsArg("no-autostart-ses"),
            );
            return;
        }
        if (syslink_matches.subcommandMatches("serve")) |m| {
            try runSyslinkServe(
                allocator,
                m.getSingleValue("ses-socket") orelse "",
                m.containsArg("no-autostart-ses"),
            );
            return;
        }
    } else if (matches.subcommandMatches("gui")) |gui_matches| {
        if (gui_matches.subcommandMatches("serve")) |m| {
            const instance = profileArg(m);
            if (instance.len > 0) setInstanceFromCli(instance);
            const connect_opts = buildTerminalConnectOptions(
                m.getSingleValue("ses-socket") orelse "",
                m.containsArg("no-autostart-ses"),
                .{
                    .remote = m.getSingleValue("remote") orelse root_remote_args.remote,
                    .user = m.getSingleValue("remote-user") orelse root_remote_args.user,
                    .identity = m.getSingleValue("identity") orelse root_remote_args.identity,
                    .trust = m.getSingleValue("trust") orelse root_remote_args.trust,
                },
            );
            try gui_frontend.runServe(allocator, .{
                .session_name = m.getSingleValue("name") orelse "gui",
                .attach_target = m.getSingleValue("attach") orelse "",
                .connect_options = connect_opts,
            });
            return;
        }
    } else if (matches.subcommandMatches("shell")) |shp_matches| {
        if (shp_matches.subcommandMatches("init")) |m| {
            try runShpInit(m.getSingleValue("shell") orelse "", m.containsArg("no-comms"));
            return;
        }
        if (shp_matches.subcommandMatches("exit-intent")) |_| {
            try cli_cmds.runExitIntent(allocator);
            return;
        }
        if (shp_matches.subcommandMatches("env-save")) |_| {
            try cli_cmds.runEnvSave();
            return;
        }
        if (shp_matches.subcommandMatches("shell-event")) |m| {
            const status = try parseOptionalI64(m.getSingleValue("status"), "status");
            const duration = try parseOptionalI64(m.getSingleValue("duration"), "duration");
            const jobs = try parseOptionalI64(m.getSingleValue("jobs"), "jobs");
            const started_at = try parseOptionalI64(m.getSingleValue("started-at"), "started-at");
            try cli_cmds.runShellEvent(
                m.getSingleValue("cmd") orelse "",
                status,
                duration,
                m.getSingleValue("cwd") orelse "",
                jobs,
                m.getSingleValue("phase") orelse "",
                m.containsArg("running"),
                started_at,
            );
            return;
        }
    } else if (matches.subcommandMatches("popup")) |pop_matches| {
        if (pop_matches.subcommandMatches("notify")) |m| {
            const timeout = try parseOptionalTimeoutMs(m.getSingleValue("timeout"));
            try pop_handlers.runPopNotify(allocator, m.getSingleValue("uuid") orelse "", timeout, m.getSingleValue("message") orelse "");
            return;
        }
        if (pop_matches.subcommandMatches("confirm")) |m| {
            const timeout = try parseOptionalTimeoutMs(m.getSingleValue("timeout"));
            try pop_handlers.runPopConfirm(allocator, m.getSingleValue("uuid") orelse "", timeout, m.getSingleValue("message") orelse "");
            return;
        }
        if (pop_matches.subcommandMatches("choose")) |m| {
            const timeout = try parseOptionalTimeoutMs(m.getSingleValue("timeout"));
            try pop_handlers.runPopChoose(allocator, m.getSingleValue("uuid") orelse "", timeout, m.getSingleValue("items") orelse "", m.getSingleValue("message") orelse "");
            return;
        }
    } else if (matches.subcommandMatches("record")) |record_matches| {
        if (record_matches.subcommandMatches("start")) |m| {
            const idle_limit = parseOptionalPositiveF64(m.getSingleValue("idle-time-limit")) catch std.process.exit(1);
            const cols = parseOptionalU16(m.getSingleValue("cols"), "cols") catch std.process.exit(1);
            const rows = parseOptionalU16(m.getSingleValue("rows"), "rows") catch std.process.exit(1);
            try cli_cmds.runRecordStart(
                allocator,
                m.getSingleValue("scope") orelse "pod",
                "",
                m.getSingleValue("uuid") orelse "",
                m.getSingleValue("name") orelse "",
                m.getSingleValue("socket") orelse "",
                m.getSingleValue("out") orelse "",
                m.containsArg("capture-input"),
                .{
                    .title = m.getSingleValue("title") orelse "",
                    .idle_time_limit = idle_limit,
                    .cols = cols,
                    .rows = rows,
                },
            );
            return;
        }
        if (record_matches.subcommandMatches("stop")) |m| {
            try cli_cmds.runRecordStop(allocator, m.getSingleValue("scope") orelse "pod");
            return;
        }
        if (record_matches.subcommandMatches("status")) |m| {
            try cli_cmds.runRecordStatus(allocator, m.getSingleValue("scope") orelse "pod", m.containsArg("json"));
            return;
        }
        if (record_matches.subcommandMatches("toggle")) |m| {
            const idle_limit = parseOptionalPositiveF64(m.getSingleValue("idle-time-limit")) catch std.process.exit(1);
            const cols = parseOptionalU16(m.getSingleValue("cols"), "cols") catch std.process.exit(1);
            const rows = parseOptionalU16(m.getSingleValue("rows"), "rows") catch std.process.exit(1);
            try cli_cmds.runRecordToggle(
                allocator,
                m.getSingleValue("scope") orelse "pod",
                "",
                m.getSingleValue("uuid") orelse "",
                m.getSingleValue("name") orelse "",
                m.getSingleValue("socket") orelse "",
                m.getSingleValue("out") orelse "",
                m.containsArg("capture-input"),
                .{
                    .title = m.getSingleValue("title") orelse "",
                    .idle_time_limit = idle_limit,
                    .cols = cols,
                    .rows = rows,
                },
            );
            return;
        }
    } else if (matches.subcommandMatches("config")) |config_matches| {
        if (config_matches.subcommandMatches("validate")) |_| {
            try config_validate.run();
            return;
        } else if (config_matches.subcommandMatches("check")) |_| {
            try config_validate.runCheck();
            return;
        } else if (config_matches.subcommandMatches("dump")) |_| {
            try config_validate.runDump();
            return;
        } else if (config_matches.subcommandMatches("paths")) |_| {
            try config_validate.runPaths();
            return;
        }
    }
}

fn runSesDaemon(foreground: bool, log_level: ?core.logging.Level, log_file: []const u8) !void {
    const log: ?[]const u8 = if (log_file.len > 0) log_file else null;
    try ses.run(.{
        .daemon = !foreground,
        .log_level = log_level,
        .log_file = log,
    });
}

fn runSesStatus(allocator: std.mem.Allocator) !void {
    const socket_path = try ipc.getSesSocketPath(allocator);
    defer allocator.free(socket_path);

    var out_buf: [4096]u8 = undefined;
    var out_w = std.Io.File.stdout().writer(core.compat.io(), &out_buf);
    const out = &out_w.interface;
    defer out.flush() catch {};
    const p = core.cli_ui.Palette.forStdout();

    var client = ipc.Client.connect(socket_path) catch |err| {
        if (err == error.ConnectionRefused or err == error.FileNotFound) {
            try out.print("{s}○{s} ses daemon is not running\n", .{ p.muted, p.reset });
            return;
        }
        return err;
    };
    defer client.close();

    try out.print("{s}●{s} ses daemon running at {s}{s}{s}\n", .{ p.success, p.reset, p.dim, socket_path, p.reset });
}

fn runPodDaemon(
    foreground: bool,
    uuid: []const u8,
    name: []const u8,
    socket_path: []const u8,
    shell: []const u8,
    cwd: []const u8,
    labels: []const u8,
    write_meta: bool,
    no_write_meta: bool,
    write_alias: bool,
    log_level: ?core.logging.Level,
    log_file: []const u8,
) !void {
    if (uuid.len == 0 or socket_path.len == 0) {
        cli_ui.printErr("--uuid and --socket required", .{});
        std.process.exit(1);
    }

    const effective_write_meta = if (no_write_meta) false else if (write_meta) true else true;

    try pod.run(.{
        .daemon = !foreground,
        .uuid = uuid,
        .name = if (name.len > 0) name else null,
        .socket_path = socket_path,
        .shell = if (shell.len > 0) shell else null,
        .cwd = if (cwd.len > 0) cwd else null,
        .labels = if (labels.len > 0) labels else null,
        .write_meta = effective_write_meta,
        .write_alias = write_alias,
        .log_level = log_level,
        .log_file = if (log_file.len > 0) log_file else null,
        .emit_ready = foreground,
    });
}

fn showNestedMuxConfirmation(pane_uuid: []const u8) !bool {
    const wire = core.wire;

    var target_uuid: [32]u8 = undefined;
    @memcpy(&target_uuid, pane_uuid[0..32]);

    const allocator = std.heap.page_allocator;
    // "Could not ask" is not "the user said no". Reporting it as a decline made
    // `hexe mux new` exit 0 with no session and no error, which a script reads
    // as success. Every unanswerable path below returns an error instead.
    const fd = cli_cmds.connectSesCliChannel(allocator) orelse return error.NestedMuxConfirmUnavailable;

    const message = "Start nested mux session?";
    const timeout_ms: i32 = 0;

    const pc = wire.PopConfirm{
        .uuid = target_uuid,
        .timeout_ms = timeout_ms,
        .msg_len = @intCast(message.len),
    };

    wire.writeControlWithTrail(fd, .pop_confirm, std.mem.asBytes(&pc), message) catch {
        core.compat.closeFd(fd);
        return error.NestedMuxConfirmUnavailable;
    };

    // Block UNBOUNDED: this confirm has timeout_ms=0 (waits for the user forever);
    // the 10s wire default aborted the prompt after 10s.
    const hdr = wire.readControlHeaderBlocking(fd) catch {
        core.compat.closeFd(fd);
        return error.NestedMuxConfirmUnavailable;
    };
    const msg_type: wire.MsgType = @enumFromInt(hdr.msg_type);
    if (msg_type != .pop_response or hdr.payload_len < @sizeOf(wire.PopResponse)) {
        core.compat.closeFd(fd);
        return error.NestedMuxConfirmUnavailable;
    }
    const resp = wire.readStruct(wire.PopResponse, fd) catch {
        core.compat.closeFd(fd);
        return error.NestedMuxConfirmUnavailable;
    };
    core.compat.closeFd(fd);

    return resp.response_type == 1;
}

/// Whether bare `hexe` may ask anything at startup (attach / .hexe.lua).
/// HEXE_SKIP_LOCAL_CONFIG=1 opts scripted runs out of both questions.
fn shouldPromptOnStartup() bool {
    if (!core.compat.isatty(std.posix.STDIN_FILENO)) return false;
    if (core.compat.getenv("HEXE_SKIP_LOCAL_CONFIG")) |v| {
        return !std.mem.eql(u8, v, "1");
    }
    return true;
}

/// Raw `--remote`/`--user`/`--identity` CLI values (empty = unset).
const RemoteConnectArgs = struct {
    remote: []const u8 = "",
    user: []const u8 = "",
    identity: []const u8 = "",
    trust: []const u8 = "",
};

var root_remote_args: RemoteConnectArgs = .{};

// Stable storage for the defaulted identity path (process-lifetime; the CLI
// runs a single session).
var remote_identity_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;

/// `hexe allow [path]` — record a project `.hexe.lua`'s content hash in the
/// trust ledger so its on_start/on_stop hooks may run (PLAN 1.9). `path` may be
/// a `.hexe.lua` file or a directory containing one; defaults to `./.hexe.lua`.
fn runAllow(allocator: std.mem.Allocator, arg_path: []const u8) !void {
    const path = if (arg_path.len == 0)
        try allocator.dupe(u8, ".hexe.lua")
    else if (std.mem.endsWith(u8, arg_path, ".lua"))
        try allocator.dupe(u8, arg_path)
    else
        try std.fmt.allocPrint(allocator, "{s}/.hexe.lua", .{arg_path});
    defer allocator.free(path);

    core.trust.allow(allocator, path) catch |err| {
        switch (err) {
            error.FileNotFound => cli_ui.printErr("no .hexe.lua found at {s}", .{path}),
            else => cli_ui.printErr("failed to trust {s}: {s}", .{ path, @errorName(err) }),
        }
        return;
    };

    const abs = std.Io.Dir.cwd().realPathFileAlloc(core.compat.io(), path, allocator) catch null;
    defer if (abs) |a| allocator.free(a);
    var out_buf: [4096]u8 = undefined;
    var out_w = std.Io.File.stdout().writer(core.compat.io(), &out_buf);
    const out = &out_w.interface;
    defer out.flush() catch {};
    const p = cli_ui.Palette.forStdout();
    try out.print("{s}✓{s} Trusted {s}{s}{s} {s}— its on_start/on_stop hooks will now run.{s}\n", .{
        p.success, p.reset, p.bold, abs orelse path, p.reset, p.dim, p.reset,
    });
}

fn buildTerminalConnectOptions(socket_path: []const u8, no_autostart_ses: bool, remote: RemoteConnectArgs) core.FrontendConnectOptions {
    var opts: core.FrontendConnectOptions = .{
        .socket_path = if (socket_path.len > 0) socket_path else null,
        .autostart_ses = !no_autostart_ses,
    };
    if (remote.remote.len > 0) {
        const parsed = core.frontend_liblink_transport.parseRemoteSpec(remote.remote);
        opts.remote_host = parsed.host;
        opts.remote_port = parsed.port;
        opts.remote_trust = parseTrustMode(remote.trust);
        opts.remote_user = if (remote.user.len > 0) remote.user else (parsed.user orelse core.compat.getenv("USER"));
        if (remote.identity.len > 0) {
            opts.remote_identity = remote.identity;
        } else {
            if (core.compat.getenv("HOME")) |home| {
                opts.remote_identity = std.fmt.bufPrint(&remote_identity_buf, "{s}/.ssh/id_ed25519", .{home}) catch null;
            }
        }
        if (core.compat.getenv("HEXE_INSTANCE")) |inst| {
            if (inst.len > 0) opts.remote_instance = inst;
        }
    }
    return opts;
}

fn runTerminalNew(name: []const u8, log_level: ?core.logging.Level, log_file: []const u8, socket_path: []const u8, no_autostart_ses: bool, remote: RemoteConnectArgs, startup_chooser: bool) !void {
    if (core.compat.getenv("HEXE_PANE_UUID")) |pane_uuid| {
        if (pane_uuid.len >= 32) {
            const allowed = showNestedMuxConfirmation(pane_uuid) catch {
                // Inherited pane identity but no daemon to ask through: usually
                // a script that carried HEXE_PANE_UUID into a different
                // HEXE_INSTANCE. Say so and fail, rather than exiting 0 with no
                // session, which reads as success.
                cli_ui.printErr("cannot ask whether to start a nested mux (ses daemon unreachable)", .{});
                cli_ui.printErrHint("This shell claims a pane (HEXE_PANE_UUID) whose daemon is not running.", .{});
                cli_ui.printErrHint("Unset HEXE_PANE_UUID to start a session anyway.", .{});
                return error.NestedMuxConfirmUnavailable;
            };
            if (!allowed) return;
        }
    }

    try terminal.run(.{
        .name = if (name.len > 0) name else null,
        .log_level = log_level,
        .log_file = if (log_file.len > 0) log_file else null,
        .startup_chooser = startup_chooser,
        .connect_options = buildTerminalConnectOptions(socket_path, no_autostart_ses, remote),
    });
}

fn runTerminalAttach(name: []const u8, log_level: ?core.logging.Level, log_file: []const u8, socket_path: []const u8, no_autostart_ses: bool, remote: RemoteConnectArgs) !void {
    if (name.len > 0) {
        try terminal.run(.{
            .attach = name,
            .log_level = log_level,
            .log_file = if (log_file.len > 0) log_file else null,
            .connect_options = buildTerminalConnectOptions(socket_path, no_autostart_ses, remote),
        });
    } else if (core.compat.isatty(std.posix.STDIN_FILENO) and core.compat.isatty(std.posix.STDOUT_FILENO)) {
        try terminal.run(.{
            .chooser_mode = .attach_all,
            .log_level = log_level,
            .log_file = if (log_file.len > 0) log_file else null,
            .connect_options = buildTerminalConnectOptions(socket_path, no_autostart_ses, remote),
        });
    } else {
        cli_ui.printErr("session name required (or run `hexe attach` interactively on a TTY)", .{});
        std.process.exit(1);
    }
}

fn runShpInit(shell: []const u8, no_comms: bool) !void {
    if (shell.len > 0) {
        try shell_hooks.printInit(shell, no_comms);
    } else {
        cli_ui.printErr("shell name required (bash, zsh, fish)", .{});
        std.process.exit(1);
    }
}
