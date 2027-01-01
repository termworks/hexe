const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Strip debug info and symbols from the installed hexe binary") orelse false;
    const runtime_epoch = computeRuntimeEpoch(b);
    const version = manifestVersion(b);

    // Get ghostty-vt module from dependency
    const ghostty_vt_mod = if (b.lazyDependency("ghostty", .{
        .target = target,
        .optimize = optimize,
    })) |ghostty_dep| ghostty_dep.module("ghostty-vt") else null;

    // Get yazap module from dependency
    const yazap_mod = if (b.lazyDependency("yazap", .{})) |yazap_dep| yazap_dep.module("yazap") else null;

    // Get ziglua dependency for embedded Lua
    const ziglua_dep = b.lazyDependency("ziglua", .{
        .target = target,
        .optimize = optimize,
    });

    // Get libvoid dependency for sandboxing
    const libvoid_mod = if (b.lazyDependency("libvoid", .{
        .target = target,
        .optimize = optimize,
    })) |libvoid_dep| libvoid_dep.module("libvoid") else null;

    // Get libxev dependency (required event loop backend)
    const xev_mod = b.dependency("libxev", .{
        .target = target,
        .optimize = optimize,
    }).module("xev");

    // Get libvaxis dependency (required TUI rendering library).
    // Share Ghostty's singleton uucode module so Zig 0.17 does not reject
    // two separate uucode module instances pointing at the same root.zig.
    const vaxis_mod = b.dependency("libvaxis", .{
        .target = target,
        .optimize = optimize,
        .external_uucode = true,
    }).module("vaxis");
    if (ghostty_vt_mod) |vt| {
        if (vt.import_table.get("uucode")) |uucode_mod| {
            vaxis_mod.addImport("uucode", uucode_mod);
        }
    }

    // Per-module optimization, the same trade oslo makes per-package with
    // `opt-level = "z"`. Zig spells it per-module: every module carries its own
    // optimize mode, so code that runs once is built for size while the VT, the
    // render loop and the pod stay at -OReleaseFast.
    //
    // ONLY ReleaseFast is downgraded. ReleaseSmall turns runtime safety OFF, so
    // mapping ReleaseSafe onto it would quietly drop the checks that mode
    // exists for, and Debug has to stay debuggable.
    //
    // Cold: the subcommands (each runs once and exits), the session daemon
    // (control plane -- pane output never flows through it, pods talk to the
    // frontend directly), argument parsing, the shell and popup helpers, and
    // the two frontends most people never launch.
    //
    // Hot, and staying that way: core, terminal, pod, frontend_core, ghostty-vt,
    // vaxis.
    //
    // Measured 2026-08-30, ReleaseFast + strip, x86_64:
    //
    //   all modules fast (before)       6,329,032
    //   cold split (now)                5,954,992   -374 KB
    //
    // It costs nothing. `scripts/bench_render.py`, interleaved, n=4 each:
    // 1.026 ms/row before against 1.002 after -- if anything slightly better,
    // a smaller binary being friendlier to the instruction cache.
    const cold: std.lang.Optimize = if (optimize == .fast) .small else optimize;

    // `-Dsmall` additionally builds the ROOT module for size: 3,897,128 bytes,
    // another 2.06 MB off. It is not the default, and the reason is worth
    // writing down because it is not obvious and it is not fixable here.
    //
    // `std` follows the ROOT module's optimize mode. There is one std in the
    // compilation and no way to ask for two, so building the root for size
    // builds every hash map, formatter, sorter and writer for size -- including
    // the ones inlined into the render path. Measured, `loop_render.renderTo`
    // goes from 48,147 bytes to 20,605 and `vt_bridge.drawRenderState` from
    // 32,580 to 16,091.
    //
    // Pinning `terminal`, `core` and `pod` to ReleaseFast does NOT rescue it,
    // which is the whole point: their own code stays fast and the std inlined
    // into it does not. `scripts/bench_render.py`, interleaved, n=6 each:
    // 0.972 ms/row default against 1.059 with `-Dsmall`, so **9% slower**.
    //
    // Those two functions are NOT generic and their module stays ReleaseFast;
    // what shrinks inside them is the std they inlined. Rewriting the render
    // path to concrete types was tried on the theory that `anytype` generics
    // were being instantiated in the root's context, and it changed the sizes
    // by nothing at all -- the conversion was kept because concrete types are
    // better, not because it moved this number.
    //
    // So the cold split above is worth 374 KB and cannot be worth much more.
    // The rest of the binary is std, and std has one mode per compilation.
    const small = b.option(bool, "small", "Also build the root module for size: ~2MB smaller, ~9% slower rendering") orelse false;
    const root_optimize: std.lang.Optimize = if (small) cold else optimize;

    // Create core module
    const core_module = b.createModule(.{
        .root_source_file = b.path("src/core/mod.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const build_options = b.addOptions();
    build_options.addOption([]const u8, "runtime_epoch", runtime_epoch);
    build_options.addOption([]const u8, "version", version);
    core_module.addOptions("build_options", build_options);
    if (ghostty_vt_mod) |vt| {
        core_module.addImport("ghostty-vt", vt);
    }
    if (ziglua_dep) |dep| {
        const zlua_mod = dep.module("zlua");
        core_module.addImport("zlua", zlua_mod);
    }
    if (libvoid_mod) |vb| {
        core_module.addImport("libvoid", vb);
    }
    core_module.addImport("xev", xev_mod);

    // Create popup module (popup/overlay system, vaxis-free)
    const pop_module = b.createModule(.{
        .root_source_file = b.path("src/modules/popup/mod.zig"),
        .target = target,
        .optimize = cold,
    });
    pop_module.addImport("core", core_module);

    // Create frontend-core module (host-neutral frontend controller/view/pane boundary, vaxis-free)
    const frontend_core_module = b.createModule(.{
        .root_source_file = b.path("src/frontends/core/mod.zig"),
        .target = target,
        .optimize = optimize,
    });
    frontend_core_module.addImport("core", core_module);
    frontend_core_module.addImport("pop", pop_module);
    if (ghostty_vt_mod) |vt| {
        frontend_core_module.addImport("ghostty-vt", vt);
    }

    // Create shell module (shell prompt/status bar segments)
    const shp_module = b.createModule(.{
        .root_source_file = b.path("src/modules/shell/mod.zig"),
        .target = target,
        .optimize = cold,
    });
    shp_module.addImport("core", core_module);

    // Create terminal frontend module for unified CLI
    const terminal_module = b.createModule(.{
        .root_source_file = b.path("src/frontends/terminal/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    terminal_module.addIncludePath(b.path("src/frontends/terminal"));
    terminal_module.addImport("core", core_module);
    terminal_module.addImport("frontend_core", frontend_core_module);
    terminal_module.addImport("xev", xev_mod);
    terminal_module.addImport("shp", shp_module);
    terminal_module.addImport("pop", pop_module);
    if (ghostty_vt_mod) |vt| {
        terminal_module.addImport("ghostty-vt", vt);
    }
    terminal_module.addImport("vaxis", vaxis_mod);
    // The frontend binds its own Lua accessors (src/frontends/terminal/lua_api.zig),
    // which needs the Lua C API directly rather than through core.
    if (ziglua_dep) |dep| {
        terminal_module.addImport("zlua", dep.module("zlua"));
    }

    // Create web frontend adapter module for CLI entrypoints.
    const web_module = b.createModule(.{
        .root_source_file = b.path("src/frontends/web/mod.zig"),
        .target = target,
        .optimize = cold,
    });
    web_module.addImport("core", core_module);
    web_module.addImport("frontend_core", frontend_core_module);

    const gui_module = b.createModule(.{
        .root_source_file = b.path("src/frontends/gui/mod.zig"),
        .target = target,
        .optimize = cold,
    });
    gui_module.addImport("core", core_module);
    gui_module.addImport("frontend_core", frontend_core_module);
    if (ghostty_vt_mod) |vt| {
        gui_module.addImport("ghostty-vt", vt);
    }

    // Create session module for unified CLI
    const ses_module = b.createModule(.{
        .root_source_file = b.path("src/modules/session/main.zig"),
        .target = target,
        .optimize = cold,
        .link_libc = true,
    });
    ses_module.addImport("core", core_module);
    ses_module.addImport("xev", xev_mod);
    if (libvoid_mod) |vb| {
        ses_module.addImport("libvoid", vb);
    }

    // Create pod module (per-pane PTY + scrollback; launched via `hexe pod daemon`)
    const pod_module = b.createModule(.{
        .root_source_file = b.path("src/modules/pod/mod.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    pod_module.addImport("core", core_module);
    pod_module.addImport("xev", xev_mod);
    if (libvoid_mod) |vb| {
        pod_module.addImport("libvoid", vb);
    }

    // The subcommand implementations. Their own module so they can be built for
    // size: each runs once and exits, and they reach only for `core`, `xev` and
    // the frontend's entry point -- nothing on a hot path.
    const cli_commands_module = b.createModule(.{
        .root_source_file = b.path("src/cli/commands/mod.zig"),
        .target = target,
        .optimize = cold,
        .link_libc = true,
    });
    cli_commands_module.addImport("core", core_module);
    cli_commands_module.addImport("xev", xev_mod);
    cli_commands_module.addImport("terminal", terminal_module);

    // Build unified hexe CLI executable
    const cli_root = b.createModule(.{
        .root_source_file = b.path("src/cli/app.zig"),
        .target = target,
        .optimize = root_optimize,
        .link_libc = true,
    });
    cli_root.addImport("core", core_module);
    cli_root.addImport("frontend_core", frontend_core_module);
    cli_root.addImport("terminal", terminal_module);
    cli_root.addImport("web", web_module);
    cli_root.addImport("gui", gui_module);
    cli_root.addImport("ses", ses_module);
    cli_root.addImport("pod", pod_module);
    cli_root.addImport("shp", shp_module);
    cli_root.addImport("cli_commands", cli_commands_module);
    cli_root.addImport("xev", xev_mod);
    if (yazap_mod) |yazap| {
        // Argument parsing: it runs once, before anything is on screen.
        yazap.optimize = cold;
        cli_root.addImport("yazap", yazap);
    }
    cli_root.addIncludePath(b.path("src/frontends/terminal"));
    cli_root.addCSourceFile(.{
        .file = b.path("src/frontends/terminal/regex_shim.c"),
    });
    const cli_exe = b.addExecutable(.{
        .name = "hexe",
        .root_module = cli_root,
    });
    if (strip) {
        // Zig's per-module strip flag would leave dependency debug info in
        // the link, and `zig objcopy --strip-*` is unimplemented in 0.15, so
        // run the system `strip` on the finished binary (~78MB -> ~22MB).
        // Fine for native builds (`make build`, CI); build without -Dstrip if
        // no `strip` is available for the target.
        const strip_cmd = b.addSystemCommand(&.{ "strip", "-o" });
        const stripped_bin = strip_cmd.addOutputFileArg("hexe");
        strip_cmd.addFileArg(cli_exe.getEmittedBin());
        const install_stripped = b.addInstallBinFile(stripped_bin, "hexe");
        b.getInstallStep().dependOn(&install_stripped.step);
    } else {
        b.installArtifact(cli_exe);
    }

    // Run hexe step
    const run_hexe = b.addRunArtifact(cli_exe);
    run_hexe.step.dependOn(b.getInstallStep());
    run_hexe.addPassthruArgs();
    const run_step = b.step("run", "Run hexe");
    run_step.dependOn(&run_hexe.step);

    // Test step for session module error handling tests
    const ses_test_module = b.createModule(.{
        .root_source_file = b.path("src/modules/session/state_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    ses_test_module.addImport("core", core_module);

    const ses_tests = b.addTest(.{
        .root_module = ses_test_module,
    });

    const run_ses_tests = b.addRunArtifact(ses_tests);

    const ses_server_test_module = b.createModule(.{
        .root_source_file = b.path("src/modules/session/server.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    ses_server_test_module.addImport("core", core_module);
    ses_server_test_module.addImport("xev", xev_mod);
    if (libvoid_mod) |vb| {
        ses_server_test_module.addImport("libvoid", vb);
    }

    const ses_server_tests = b.addTest(.{
        .root_module = ses_server_test_module,
    });
    const run_ses_server_tests = b.addRunArtifact(ses_server_tests);

    // Wire protocol round-trip tests.
    const wire_test_module = b.createModule(.{
        .root_source_file = b.path("src/core/wire_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    wire_test_module.addImport("core", core_module);

    const wire_tests = b.addTest(.{
        .root_module = wire_test_module,
    });
    const run_wire_tests = b.addRunArtifact(wire_tests);

    // Non-blocking (async) command cache used by the render path.
    const async_cmd_test_module = b.createModule(.{
        .root_source_file = b.path("src/core/async_cmd.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const async_cmd_tests = b.addTest(.{
        .root_module = async_cmd_test_module,
    });
    const run_async_cmd_tests = b.addRunArtifact(async_cmd_tests);

    // Unix-socket transport: connect() must be bounded, never park forever.
    const ipc_test_module = b.createModule(.{
        .root_source_file = b.path("src/core/ipc.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const ipc_tests = b.addTest(.{
        .root_module = ipc_test_module,
    });
    const run_ipc_tests = b.addRunArtifact(ipc_tests);

    // Frontend mux-VT write queue: reconnect must not drop complete keystrokes.
    const vtwq_test_module = b.createModule(.{
        .root_source_file = b.path("src/frontends/core/vt_write_queue.zig"),
        .target = target,
        .optimize = optimize,
    });
    vtwq_test_module.addImport("core", core_module);
    const vtwq_tests = b.addTest(.{
        .root_module = vtwq_test_module,
    });
    const run_vtwq_tests = b.addRunArtifact(vtwq_tests);

    // Core VT behavior tests.
    const vt_test_module = b.createModule(.{
        .root_source_file = b.path("src/core/vt_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    vt_test_module.addImport("core", core_module);

    // Encoding an image file as a Kitty placement, which is how hexe's own
    // surfaces (drawings, status zones, sprites) show a picture.
    const image_encode_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/image_encode.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_image_encode_tests = b.addRunArtifact(image_encode_tests);

    // The sixel decoder: bytes in, RGBA out, no terminal involved.
    const sixel_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/sixel.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_sixel_tests = b.addRunArtifact(sixel_tests);

    const vt_tests = b.addTest(.{
        .root_module = vt_test_module,
    });
    const run_vt_tests = b.addRunArtifact(vt_tests);

    // Terminal frontend fast-path encoding regression tests.
    const fast_path_test_module = b.createModule(.{
        .root_source_file = b.path("src/frontends/terminal/fast_path_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    fast_path_test_module.addImport("core", core_module);
    if (ghostty_vt_mod) |vt| {
        fast_path_test_module.addImport("ghostty-vt", vt);
    }

    const fast_path_tests = b.addTest(.{
        .root_module = fast_path_test_module,
    });
    const run_fast_path_tests = b.addRunArtifact(fast_path_tests);

    // Terminal frontend key-decoding regression tests.
    const input_test_module = b.createModule(.{
        .root_source_file = b.path("src/frontends/terminal/input_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    input_test_module.addImport("core", core_module);
    input_test_module.addImport("vaxis", vaxis_mod);
    input_test_module.addImport("pop", pop_module);
    if (ghostty_vt_mod) |vt| {
        input_test_module.addImport("ghostty-vt", vt);
    }

    const input_tests = b.addTest(.{
        .root_module = input_test_module,
    });
    const run_input_tests = b.addRunArtifact(input_tests);

    const mouse_protocol_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/frontends/terminal/mouse_protocol.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_mouse_protocol_tests = b.addRunArtifact(mouse_protocol_tests);

    // Half-block image fallback: sampling and transparency, which is what
    // decides whether an image is legible on a terminal with no graphics.
    const image_fallback_test_module = b.createModule(.{
        .root_source_file = b.path("src/frontends/terminal/image_fallback.zig"),
        .target = target,
        .optimize = optimize,
    });
    image_fallback_test_module.addImport("core", core_module);
    image_fallback_test_module.addImport("vaxis", vaxis_mod);
    if (ghostty_vt_mod) |vt| {
        image_fallback_test_module.addImport("ghostty-vt", vt);
    }
    const image_fallback_tests = b.addTest(.{
        .root_module = image_fallback_test_module,
    });
    const run_image_fallback_tests = b.addRunArtifact(image_fallback_tests);

    // Image occlusion geometry: what a float leaves of an image, and which
    // part of the picture belongs in the strip that survives.
    const vt_bridge_test_module = b.createModule(.{
        .root_source_file = b.path("src/frontends/terminal/vt_bridge.zig"),
        .target = target,
        .optimize = optimize,
    });
    vt_bridge_test_module.addImport("core", core_module);
    vt_bridge_test_module.addImport("vaxis", vaxis_mod);
    if (ghostty_vt_mod) |vt| {
        vt_bridge_test_module.addImport("ghostty-vt", vt);
    }
    const vt_bridge_tests = b.addTest(.{
        .root_module = vt_bridge_test_module,
    });
    const run_vt_bridge_tests = b.addRunArtifact(vt_bridge_tests);

    const pane_osc_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/frontends/terminal/pane_osc.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_pane_osc_tests = b.addRunArtifact(pane_osc_tests);

    const host_color_test_module = b.createModule(.{
        .root_source_file = b.path("src/frontends/terminal/host_colors.zig"),
        .target = target,
        .optimize = optimize,
    });
    host_color_test_module.addImport("core", core_module);
    const host_color_tests = b.addTest(.{ .root_module = host_color_test_module });
    const run_host_color_tests = b.addRunArtifact(host_color_tests);

    const html_server_test_module = b.createModule(.{
        .root_source_file = b.path("src/frontends/terminal/html_server.zig"),
        .target = target,
        .optimize = optimize,
    });
    html_server_test_module.addImport("core", core_module);
    if (ghostty_vt_mod) |vt| {
        html_server_test_module.addImport("ghostty-vt", vt);
    }
    const html_server_tests = b.addTest(.{ .root_module = html_server_test_module });
    const run_html_server_tests = b.addRunArtifact(html_server_tests);

    const blend_bench_module = b.createModule(.{
        .root_source_file = b.path("scripts/bench_blend.zig"),
        .target = target,
        .optimize = optimize,
    });
    blend_bench_module.addImport("vt_bridge", vt_bridge_test_module);
    const blend_bench = b.addExecutable(.{
        .name = "bench-blend",
        .root_module = blend_bench_module,
    });
    const run_blend_bench = b.addRunArtifact(blend_bench);
    const blend_bench_step = b.step("bench-blend", "Benchmark a fully mixed viewport");
    blend_bench_step.dependOn(&run_blend_bench.step);

    // Lua event dispatch. These tests existed but were in no test target, so
    // they never ran — and they cover exactly the two bugs that shipped: a
    // stack underflow after a handler call, and a dropped second handler.
    const lua_events_test_module = b.createModule(.{
        .root_source_file = b.path("src/frontends/terminal/lua_events.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    lua_events_test_module.addImport("core", core_module);
    lua_events_test_module.addImport("vaxis", vaxis_mod);
    if (ziglua_dep) |dep| {
        lua_events_test_module.addImport("zlua", dep.module("zlua"));
    }
    const lua_events_tests = b.addTest(.{ .root_module = lua_events_test_module });
    const run_lua_events_tests = b.addRunArtifact(lua_events_tests);

    // Lua<->JSON conversion for the control socket. The live API's shape is
    // decided by Lua, so the encoder's edge cases (records that also carry
    // [1], empty tables, cycles) are what decide whether a client sees the
    // truth or a plausible-looking lie.
    const api_json_test_module = b.createModule(.{
        .root_source_file = b.path("src/frontends/terminal/api_json.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    api_json_test_module.addImport("core", core_module);
    if (ziglua_dep) |dep| {
        api_json_test_module.addImport("zlua", dep.module("zlua"));
    }
    const api_json_tests = b.addTest(.{ .root_module = api_json_test_module });
    const run_api_json_tests = b.addRunArtifact(api_json_tests);

    // Float position arithmetic: a percent<->cell round trip that silently
    // made float.nudge("right") a no-op, and a u16 multiply that overflowed
    // above 655 columns.
    const float_geometry_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/frontends/terminal/float_geometry.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_float_geometry_tests = b.addRunArtifact(float_geometry_tests);

    // A keypad key has three wire forms; two of them never reached a pane.
    const palette_cli_test_module = b.createModule(.{
        .root_source_file = b.path("src/cli/commands/palette.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    palette_cli_test_module.addImport("core", core_module);
    const palette_cli_tests = b.addTest(.{ .root_module = palette_cli_test_module });
    const run_palette_cli_tests = b.addRunArtifact(palette_cli_tests);

    const mux_wait_cli_test_module = b.createModule(.{
        .root_source_file = b.path("src/cli/commands/mux_wait.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mux_wait_cli_test_module.addImport("core", core_module);
    const mux_wait_cli_tests = b.addTest(.{ .root_module = mux_wait_cli_test_module });
    const run_mux_wait_cli_tests = b.addRunArtifact(mux_wait_cli_tests);

    const statusbar_layout_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/frontends/terminal/statusbar_layout.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_statusbar_layout_tests = b.addRunArtifact(statusbar_layout_tests);

    const status_layers_test_module = b.createModule(.{
        .root_source_file = b.path("src/frontends/terminal/status_layers.zig"),
        .target = target,
        .optimize = optimize,
    });
    status_layers_test_module.addImport("core", core_module);
    const status_layers_tests = b.addTest(.{
        .root_module = status_layers_test_module,
    });
    const run_status_layers_tests = b.addRunArtifact(status_layers_tests);
    const status_layers_test_step = b.step("test-status-layers", "Run status bar layer emitter tests");
    status_layers_test_step.dependOn(&run_status_layers_tests.step);

    const keypad_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/frontends/terminal/keypad.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_keypad_tests = b.addRunArtifact(keypad_tests);

    const prompt_navigation_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/prompt_marks.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    prompt_navigation_tests.root_module.addImport("core", core_module);
    prompt_navigation_tests.root_module.addOptions("build_options", build_options);
    if (ghostty_vt_mod) |vt| {
        prompt_navigation_tests.root_module.addImport("ghostty-vt", vt);
    }
    const run_prompt_navigation_tests = b.addRunArtifact(prompt_navigation_tests);

    // Terminal OSC passthrough/query regression tests.
    const pane_output_test_module = b.createModule(.{
        .root_source_file = b.path("src/frontends/terminal/pane_output.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    pane_output_test_module.addIncludePath(b.path("src/frontends/terminal"));
    pane_output_test_module.addImport("core", core_module);
    pane_output_test_module.addImport("frontend_core", frontend_core_module);
    pane_output_test_module.addImport("pop", pop_module);
    if (ghostty_vt_mod) |vt| {
        pane_output_test_module.addImport("ghostty-vt", vt);
    }

    const pane_output_tests = b.addTest(.{
        .root_module = pane_output_test_module,
    });
    const run_pane_output_tests = b.addRunArtifact(pane_output_tests);

    const pane_layers_test_module = b.createModule(.{
        .root_source_file = b.path("src/core/pane_layers.zig"),
        .target = target,
        .optimize = optimize,
    });
    const pane_layers_tests = b.addTest(.{
        .root_module = pane_layers_test_module,
    });
    const run_pane_layers_tests = b.addRunArtifact(pane_layers_tests);
    const pane_layers_test_step = b.step("test-pane-layers", "Run pane layer proxy unit tests");
    pane_layers_test_step.dependOn(&run_pane_layers_tests.step);
    pane_layers_test_step.dependOn(&run_pane_output_tests.step);

    // Scrollback search (PLAN 3.3) tests.
    const pane_search_test_module = b.createModule(.{
        .root_source_file = b.path("src/frontends/terminal/pane_search.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    pane_search_test_module.addIncludePath(b.path("src/frontends/terminal"));
    pane_search_test_module.addImport("core", core_module);
    pane_search_test_module.addImport("frontend_core", frontend_core_module);
    pane_search_test_module.addImport("pop", pop_module);
    if (ghostty_vt_mod) |vt| {
        pane_search_test_module.addImport("ghostty-vt", vt);
    }

    const pane_search_tests = b.addTest(.{
        .root_module = pane_search_test_module,
    });
    const run_pane_search_tests = b.addRunArtifact(pane_search_tests);

    // Reattach reconciliation (PLAN 1.8) tests.
    const reattach_reconcile_test_module = b.createModule(.{
        .root_source_file = b.path("src/frontends/terminal/reattach_reconcile.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    reattach_reconcile_test_module.addIncludePath(b.path("src/frontends/terminal"));
    reattach_reconcile_test_module.addImport("core", core_module);
    reattach_reconcile_test_module.addImport("pop", pop_module);
    if (ghostty_vt_mod) |vt| {
        reattach_reconcile_test_module.addImport("ghostty-vt", vt);
    }

    const reattach_reconcile_tests = b.addTest(.{
        .root_module = reattach_reconcile_test_module,
    });
    const run_reattach_reconcile_tests = b.addRunArtifact(reattach_reconcile_tests);

    const overlay_engine_test_module = b.createModule(.{
        .root_source_file = b.path("src/frontends/terminal/overlay_engine.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    overlay_engine_test_module.addIncludePath(b.path("src/frontends/terminal"));
    overlay_engine_test_module.addImport("core", core_module);
    overlay_engine_test_module.addImport("frontend_core", frontend_core_module);
    overlay_engine_test_module.addImport("xev", xev_mod);
    overlay_engine_test_module.addImport("shp", shp_module);
    overlay_engine_test_module.addImport("pop", pop_module);
    overlay_engine_test_module.addImport("vaxis", vaxis_mod);
    if (ghostty_vt_mod) |vt| {
        overlay_engine_test_module.addImport("ghostty-vt", vt);
    }
    if (ziglua_dep) |dep| {
        overlay_engine_test_module.addImport("zlua", dep.module("zlua"));
    }
    const overlay_engine_tests = b.addTest(.{
        .root_module = overlay_engine_test_module,
    });
    const run_overlay_engine_tests = b.addRunArtifact(overlay_engine_tests);
    const overlay_test_step = b.step("test-overlay", "Run overlay engine unit tests");
    overlay_test_step.dependOn(&run_overlay_engine_tests.step);

    const gesture_sync_test_module = b.createModule(.{
        .root_source_file = b.path("src/frontends/terminal/gesture_sync.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    gesture_sync_test_module.addIncludePath(b.path("src/frontends/terminal"));
    gesture_sync_test_module.addImport("core", core_module);
    gesture_sync_test_module.addImport("frontend_core", frontend_core_module);
    gesture_sync_test_module.addImport("xev", xev_mod);
    gesture_sync_test_module.addImport("shp", shp_module);
    gesture_sync_test_module.addImport("pop", pop_module);
    gesture_sync_test_module.addImport("vaxis", vaxis_mod);
    if (ghostty_vt_mod) |vt| {
        gesture_sync_test_module.addImport("ghostty-vt", vt);
    }
    if (ziglua_dep) |dep| {
        gesture_sync_test_module.addImport("zlua", dep.module("zlua"));
    }
    const gesture_sync_tests = b.addTest(.{
        .root_module = gesture_sync_test_module,
    });
    const run_gesture_sync_tests = b.addRunArtifact(gesture_sync_tests);

    const dnd_drop_test_module = b.createModule(.{
        .root_source_file = b.path("src/frontends/terminal/dnd_drop.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    dnd_drop_test_module.addIncludePath(b.path("src/frontends/terminal"));
    dnd_drop_test_module.addImport("core", core_module);
    dnd_drop_test_module.addImport("frontend_core", frontend_core_module);
    dnd_drop_test_module.addImport("xev", xev_mod);
    dnd_drop_test_module.addImport("shp", shp_module);
    dnd_drop_test_module.addImport("pop", pop_module);
    dnd_drop_test_module.addImport("vaxis", vaxis_mod);
    if (ghostty_vt_mod) |vt| {
        dnd_drop_test_module.addImport("ghostty-vt", vt);
    }
    if (ziglua_dep) |dep| {
        dnd_drop_test_module.addImport("zlua", dep.module("zlua"));
    }
    const dnd_drop_tests = b.addTest(.{
        .root_module = dnd_drop_test_module,
    });
    const run_dnd_drop_tests = b.addRunArtifact(dnd_drop_tests);

    const float_slots_test_module = b.createModule(.{
        .root_source_file = b.path("src/frontends/terminal/float_slots.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    float_slots_test_module.addIncludePath(b.path("src/frontends/terminal"));
    float_slots_test_module.addImport("core", core_module);
    float_slots_test_module.addImport("frontend_core", frontend_core_module);
    float_slots_test_module.addImport("xev", xev_mod);
    float_slots_test_module.addImport("shp", shp_module);
    float_slots_test_module.addImport("pop", pop_module);
    float_slots_test_module.addImport("vaxis", vaxis_mod);
    if (ghostty_vt_mod) |vt| {
        float_slots_test_module.addImport("ghostty-vt", vt);
    }
    if (ziglua_dep) |dep| {
        float_slots_test_module.addImport("zlua", dep.module("zlua"));
    }
    const float_slots_tests = b.addTest(.{
        .root_module = float_slots_test_module,
    });
    const run_float_slots_tests = b.addRunArtifact(float_slots_tests);
    const float_slots_test_step = b.step("test-float-slots", "Run float border slot unit tests");
    float_slots_test_step.dependOn(&run_float_slots_tests.step);
    float_slots_test_step.dependOn(&run_status_layers_tests.step);
    const dnd_test_step = b.step("test-dnd", "Run cross-host DnD unit tests");
    dnd_test_step.dependOn(&run_dnd_drop_tests.step);
    dnd_test_step.dependOn(&run_vt_tests.step);
    dnd_test_step.dependOn(&run_vt_bridge_tests.step);
    dnd_test_step.dependOn(&run_pane_output_tests.step);

    // Frontend-core host boundary tests.
    const frontend_core_test_module = b.createModule(.{
        .root_source_file = b.path("src/frontends/core/mod.zig"),
        .target = target,
        .optimize = optimize,
    });
    frontend_core_test_module.addImport("core", core_module);
    frontend_core_test_module.addImport("pop", pop_module);
    if (ghostty_vt_mod) |vt| {
        frontend_core_test_module.addImport("ghostty-vt", vt);
    }

    const frontend_core_tests = b.addTest(.{
        .root_module = frontend_core_test_module,
    });
    const run_frontend_core_tests = b.addRunArtifact(frontend_core_tests);

    // Web host adapter boundary tests.
    const web_host_test_module = b.createModule(.{
        .root_source_file = b.path("src/frontends/web/mod.zig"),
        .target = target,
        .optimize = optimize,
    });
    web_host_test_module.addImport("core", core_module);
    web_host_test_module.addImport("frontend_core", frontend_core_module);

    const web_host_tests = b.addTest(.{
        .root_module = web_host_test_module,
    });
    const run_web_host_tests = b.addRunArtifact(web_host_tests);

    const gui_host_test_module = b.createModule(.{
        .root_source_file = b.path("src/frontends/gui/mod.zig"),
        .target = target,
        .optimize = optimize,
    });
    gui_host_test_module.addImport("core", core_module);
    gui_host_test_module.addImport("frontend_core", frontend_core_module);
    if (ghostty_vt_mod) |vt| {
        gui_host_test_module.addImport("ghostty-vt", vt);
    }
    const gui_host_tests = b.addTest(.{
        .root_module = gui_host_test_module,
    });
    const run_gui_host_tests = b.addRunArtifact(gui_host_tests);

    // Core library tests (Lua config parsing, api_bridge, session_config,
    // wire, config_v2, etc.). Reuse `core_module` — it already carries every
    // dependency import — as the test root; the refAllDeclsRecursive shim in
    // src/core/mod.zig collects the submodule test blocks.
    const core_tests = b.addTest(.{
        .root_module = core_module,
    });
    const run_core_tests = b.addRunArtifact(core_tests);
    const gesture_test_step = b.step("test-gestures", "Run OSC 44700 gesture sync and core Lua tests");
    gesture_test_step.dependOn(&run_gesture_sync_tests.step);
    gesture_test_step.dependOn(&run_core_tests.step);

    // POD output-buffering tests (ring buffer + OSC7 cwd scanner). Self-
    // contained (std only), so it roots directly at the module file.
    const pod_buffering_test_module = b.createModule(.{
        .root_source_file = b.path("src/modules/pod/buffering.zig"),
        .target = target,
        .optimize = optimize,
    });
    const pod_buffering_tests = b.addTest(.{
        .root_module = pod_buffering_test_module,
    });
    const run_pod_buffering_tests = b.addRunArtifact(pod_buffering_tests);

    // Exactly-once input dedup (std-only, roots directly at the module file).
    const pod_input_dedup_test_module = b.createModule(.{
        .root_source_file = b.path("src/modules/pod/input_dedup.zig"),
        .target = target,
        .optimize = optimize,
    });
    const pod_input_dedup_tests = b.addTest(.{
        .root_module = pod_input_dedup_test_module,
    });
    const run_pod_input_dedup_tests = b.addRunArtifact(pod_input_dedup_tests);

    const test_step = b.step("test", "Run hexe test suites");
    test_step.dependOn(&run_core_tests.step);
    test_step.dependOn(&run_pod_buffering_tests.step);
    test_step.dependOn(&run_pod_input_dedup_tests.step);
    test_step.dependOn(&run_ses_tests.step);
    test_step.dependOn(&run_ses_server_tests.step);
    test_step.dependOn(&run_wire_tests.step);
    test_step.dependOn(&run_async_cmd_tests.step);
    test_step.dependOn(&run_ipc_tests.step);
    test_step.dependOn(&run_vtwq_tests.step);
    test_step.dependOn(&run_vt_tests.step);
    test_step.dependOn(&run_fast_path_tests.step);
    test_step.dependOn(&run_input_tests.step);
    test_step.dependOn(&run_mouse_protocol_tests.step);
    test_step.dependOn(&run_image_fallback_tests.step);
    test_step.dependOn(&run_vt_bridge_tests.step);
    test_step.dependOn(&run_image_encode_tests.step);
    test_step.dependOn(&run_sixel_tests.step);
    test_step.dependOn(&run_pane_osc_tests.step);
    test_step.dependOn(&run_host_color_tests.step);
    test_step.dependOn(&run_html_server_tests.step);
    test_step.dependOn(&run_lua_events_tests.step);
    test_step.dependOn(&run_api_json_tests.step);
    test_step.dependOn(&run_float_geometry_tests.step);
    test_step.dependOn(&run_keypad_tests.step);
    test_step.dependOn(&run_statusbar_layout_tests.step);
    test_step.dependOn(&run_status_layers_tests.step);
    test_step.dependOn(&run_palette_cli_tests.step);
    test_step.dependOn(&run_mux_wait_cli_tests.step);
    test_step.dependOn(&run_prompt_navigation_tests.step);
    test_step.dependOn(&run_pane_output_tests.step);
    test_step.dependOn(&run_pane_search_tests.step);
    test_step.dependOn(&run_reattach_reconcile_tests.step);
    test_step.dependOn(&run_overlay_engine_tests.step);
    test_step.dependOn(&run_gesture_sync_tests.step);
    test_step.dependOn(&run_dnd_drop_tests.step);
    test_step.dependOn(&run_float_slots_tests.step);
    const pop_tests = b.addTest(.{
        .root_module = pop_module,
    });
    const run_pop_tests = b.addRunArtifact(pop_tests);

    if (yazap_mod) |yazap| {
        const help_test_module = b.createModule(.{
            .root_source_file = b.path("src/cli/help.zig"),
            .target = target,
            .optimize = optimize,
        });
        help_test_module.addImport("core", core_module);
        help_test_module.addImport("yazap", yazap);
        const help_tests = b.addTest(.{ .root_module = help_test_module });
        const run_help_tests = b.addRunArtifact(help_tests);
        test_step.dependOn(&run_help_tests.step);
    }

    test_step.dependOn(&run_frontend_core_tests.step);
    test_step.dependOn(&run_pop_tests.step);
    test_step.dependOn(&run_web_host_tests.step);
    test_step.dependOn(&run_gui_host_tests.step);
}

fn manifestVersion(b: *std.Build) []const u8 {
    const source = std.Io.Dir.cwd().readFileAllocOptions(
        b.graph.io,
        "build.zig.zon",
        b.allocator,
        .limited(1024 * 1024),
        .of(u8),
        0,
    ) catch @panic("failed to read build.zig.zon");
    defer b.allocator.free(source);

    const Manifest = struct { version: []const u8 };
    var diag: std.zon.parse.Diagnostics = undefined;
    const manifest = std.zon.parse.fromSlice(Manifest, .{
        .gpa = b.allocator,
        .arena = b.allocator,
        .source = source,
        .diagnostics = &diag,
        .ignore_unknown_fields = true,
    }) catch @panic("failed to parse build.zig.zon version");
    _ = std.SemanticVersion.parse(manifest.version) catch @panic("invalid build.zig.zon version");
    return manifest.version;
}

const PROTOCOL_SOURCES = [_][]const u8{
    "src/core/wire.zig",
    "src/core/ipc.zig",
    "src/frontends/core/ctl_payloads.zig",
    "src/frontends/core/ctl_events.zig",
    "src/frontends/core/ses_events.zig",
    "src/frontends/core/host_protocol.zig",
    "src/frontends/core/view_model.zig",
};

fn computeRuntimeEpoch(b: *std.Build) []const u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});

    for (PROTOCOL_SOURCES) |path| {
        const data = std.Io.Dir.cwd().readFileAlloc(b.graph.io, path, b.allocator, .limited(64 * 1024 * 1024)) catch
            std.debug.panic("runtime epoch: cannot read protocol source '{s}'", .{path});
        defer b.allocator.free(data);
        hasher.update(path);
        hasher.update(&[_]u8{0});
        hasher.update(data);
        hasher.update(&[_]u8{0});
    }

    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    const hex = std.fmt.bytesToHex(digest[0..16].*, .lower);
    return std.fmt.allocPrint(b.allocator, "{s}", .{&hex}) catch @panic("failed to allocate runtime epoch");
}
