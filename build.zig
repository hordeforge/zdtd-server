const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // Strip release binaries by default so Debug stays inspectable and
    // Release{Safe,Fast,Small} do not ship full debug info unless asked.
    const strip = b.option(bool, "strip", "Strip debug info from the installed binary") orelse
        (optimize != .Debug);

    // Optional Tracy zones over the apm profiler sections. Tracy is not
    // vendored and is not a Zig package dependency: the operator supplies a
    // checkout path. See docs/APM.md.
    const tracy = b.option(
        bool,
        "tracy",
        "Emit Tracy zone markers from apm profiler sections (requires -Dtracy-src)",
    ) orelse false;
    const tracy_src = b.option(
        []const u8,
        "tracy-src",
        "Path to a Tracy checkout containing public/TracyClient.cpp (Tracy is not vendored)",
    );

    // The markers are only compiled in when a client is actually linked, so the
    // misconfigured case reports the one actionable message below instead of a
    // wall of undefined-symbol errors from the same mistake.
    const build_opts = b.addOptions();
    build_opts.addOption(bool, "tracy_enabled", tracy and tracy_src != null);
    // Test/offline stock paths resolve from $HOME so sources never embed a
    // personal home directory (see src/util/stock_paths.zig). Only the test
    // and fuzz modules get it: every stock_paths reference outside a `test`
    // block is a skip-when-absent offline fixture lookup, so the shipped
    // executable has nothing to resolve against an install.
    build_opts.addOption([]const u8, "home_dir", b.graph.environ_map.get("HOME") orelse "");

    // The shipped executable builds with an empty stock root. Embedding the
    // builder's $HOME would make the artifact's bytes depend on the build
    // machine (breaking the reproducibility gate on any other host) and leak
    // the builder's home path into an operator-facing binary. scripts/repro-
    // release.sh gives its two trees different $HOME values so a reintroduced
    // leak fails that gate instead of passing it.
    const exe_build_opts = b.addOptions();
    exe_build_opts.addOption(bool, "tracy_enabled", tracy and tracy_src != null);
    exe_build_opts.addOption([]const u8, "home_dir", "");

    // Loud failure beats a silent shim: a no-op -Dtracy build would let an
    // operator believe they were profiling when they were not.
    const tracy_missing_src: ?*std.Build.Step.Fail = if (tracy and tracy_src == null)
        b.addFail(
            "-Dtracy=true requires -Dtracy-src=PATH (a Tracy checkout with " ++
                "public/TracyClient.cpp). Tracy is not vendored and is not a Zig " ++
                "package dependency; see docs/APM.md.",
        )
    else
        null;
    const tracy_cpp: ?std.Build.LazyPath = if (tracy and tracy_src != null)
        .{ .cwd_relative = b.pathJoin(&.{ tracy_src.?, "public", "TracyClient.cpp" }) }
    else
        null;

    const root_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
    });
    wireApmOptions(root_mod, exe_build_opts, tracy_cpp);

    // Wasm plugin runtime (ADR 0020, zwasm v2). Anything linking it needs
    // .use_llvm = true: Zig 0.16's self-hosted x86 backend fails on
    // R_X86_64_PC64 (PLUGIN_API.md "Known constraint").
    const zwasm_dep = b.dependency("zwasm", .{
        .target = target,
        .optimize = optimize,
        .wasi = .none,
        .engine = .interp,
    });
    root_mod.addImport("zwasm", zwasm_dep.module("zwasm"));

    const exe = b.addExecutable(.{
        .name = "zdtd",
        .root_module = root_mod,
        .use_llvm = true,
    });
    b.installArtifact(exe);

    // Embeddable static library: the versioned C ABI over the ECS simulation.
    // It imports ecs (which may import util only), so unlike the server root it
    // needs no zwasm or build_options wiring.
    //
    // Position-independent, because the host that embeds it links it into a shared
    // object: Unreal's modules are .so files, and an archive built without PIC fails
    // there with "relocation R_X86_64_32S cannot be used ... recompile with -fPIC".
    const abi_mod = b.createModule(.{
        .root_source_file = b.path("src/abi.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .pic = true,
    });
    const abi_lib = b.addLibrary(.{
        .name = "zdtd",
        .root_module = abi_mod,
        .linkage = .static,
        .use_llvm = true,
    });
    // Zig's own runtime (compiler_rt) carries `__zig_probe_stack`, which the generated
    // code calls. A Zig executable links it implicitly; an archive handed to clang does
    // not, so the symbol must travel inside the archive.
    abi_lib.bundle_compiler_rt = true;
    b.installArtifact(abi_lib);
    b.installFile("include/zdtd.h", "include/zdtd.h");

    const run_step = b.step("run", "Run zdtd dedicated server");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| {
        run_cmd.addArgs(args);
    }

    // Tests keep symbols for better failure context regardless of -Dstrip.
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = false,
    });
    wireApmOptions(test_mod, build_opts, tracy_cpp);
    test_mod.addImport("zwasm", zwasm_dep.module("zwasm"));
    // Substring filter over test names, for tools that re-run one test many
    // times: tools/wire_order_mutants.py rebuilds the suite once per mutant,
    // and running all of it per mutant makes a full audit take a day.
    // `make check` never passes this, so the gate always runs everything.
    // Repeatable: no single substring covers every test touching one wire
    // file (stock_te.zig alone needs "te ", "trigger", "workstation" and
    // more), and a filter that misses the covering test makes the mutant look
    // like a test gap it is not.
    const test_filters = b.option(
        []const []const u8,
        "test-filter",
        "Run only tests whose name contains this substring; repeatable (audit tooling; not used by make check)",
    ) orelse &.{};
    const unit_tests = b.addTest(.{
        .root_module = test_mod,
        .use_llvm = true,
        .filters = test_filters,
    });
    const run_unit_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_unit_tests.step);

    // C ABI smoke test: a foreign C program compiled and linked against the
    // static archive. A missing archive or symbol fails the link; a wrong ABI
    // version, create failure or failed tick fails the run.
    const abi_smoke_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    abi_smoke_mod.addCSourceFile(.{
        .file = b.path("tests/abi_smoke.c"),
        .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" },
    });
    abi_smoke_mod.addIncludePath(b.path("include"));
    abi_smoke_mod.linkLibrary(abi_lib);
    const abi_smoke = b.addExecutable(.{
        .name = "abi-smoke",
        .root_module = abi_smoke_mod,
    });
    const run_abi_smoke = b.addRunArtifact(abi_smoke);
    const abi_smoke_step = b.step("abi-smoke", "Build and run the C ABI smoke test");
    abi_smoke_step.dependOn(&run_abi_smoke.step);
    test_step.dependOn(&run_abi_smoke.step);

    const cli_test_step = b.step("test-cli", "Check CLI output and exit codes without starting the server");
    test_step.dependOn(cli_test_step);
    const collision_cases = .{
        .{ "--admin-port", "--port" },
        .{ "--webui-port", "--port" },
        .{ "--webui-port", "--admin-port" },
        .{ "--mcp-port", "--port" },
        .{ "--mcp-port", "--admin-port" },
        .{ "--mcp-port", "--webui-port" },
    };
    inline for (collision_cases) |flags| {
        const collision = b.addRunArtifact(exe);
        collision.addArgs(&.{ flags[0], "27111", flags[1], "27111" });
        collision.setEnvironmentVariable("ZDTD_WEBUI_SECRET", "test-only-secret");
        collision.expectExitCode(2);
        collision.expectStdOutEqual("");
        collision.expectStdErrEqual("zdtd: options '" ++ flags[0] ++ "' and '" ++ flags[1] ++
            "' cannot use the same TCP port (27111)\nzdtd: try 'zdtd --help'\n");
        cli_test_step.dependOn(&collision.step);
    }
    const default_collision = b.addRunArtifact(exe);
    default_collision.addArgs(&.{ "--admin-port", "26902" });
    default_collision.expectExitCode(1);
    default_collision.expectStdOutEqual("");
    default_collision.expectStdErrEqual("zdtd: AdminPort/TelnetPort 26902 collides with ServerPort (TCP GameServerInfo)\n");
    cli_test_step.dependOn(&default_collision.step);

    // Uncreatable --world must fail closed at startup (exit 1, no Zig dump).
    // The cause is environment-determined: /nonexistent is AccessDenied under a
    // normal root and ReadOnlyFileSystem under a read-only mount, so assert the
    // contract (dedicated world-dir message naming the path, which main.zig
    // emits for both) rather than one host's errno.
    const bad_world = b.addRunArtifact(exe);
    bad_world.addArgs(&.{ "--world", "/nonexistent/zdtd_cli_world", "--once", "--port", "0", "--quiet" });
    bad_world.expectExitCode(1);
    bad_world.expectStdOutEqual("");
    bad_world.expectStdErrMatch(
        "zdtd: cannot create world dir '/nonexistent/zdtd_cli_world': ",
    );
    cli_test_step.dependOn(&bad_world.step);

    // Truncated/unknown option: suggest the nearest known flag on stderr, exit 2.
    const config_typo = b.addRunArtifact(exe);
    config_typo.addArgs(&.{"--config"});
    config_typo.expectExitCode(2);
    config_typo.expectStdOutEqual("");
    config_typo.expectStdErrEqual(
        "zdtd: unknown option '--config' (did you mean '--config-dir'?)\nzdtd: try 'zdtd --help'\n",
    );
    cli_test_step.dependOn(&config_typo.step);

    // Clustered shorts are not supported; do not suggest a half-match like `-q`.
    const clustered = b.addRunArtifact(exe);
    clustered.addArgs(&.{"-qh"});
    clustered.expectExitCode(2);
    clustered.expectStdOutEqual("");
    clustered.expectStdErrEqual(
        "zdtd: unknown option '-qh' (short options cannot be clustered; pass them separately)\nzdtd: try 'zdtd --help'\n",
    );
    cli_test_step.dependOn(&clustered.step);

    // mods/plugin_common.zig is the shared guest helper (Buf, Config) that the
    // core plugins compile against for wasm32-freestanding. It is not part of
    // the server's import graph, so its tests would never run under the unit
    // suite. Build it as its own host-target test binary: the tests touch only
    // the pure helpers, never the `extern "zdtd"` imports, so it links fine.
    const guest_common_mod = b.createModule(.{
        .root_source_file = b.path("mods/plugin_common.zig"),
        .target = target,
        .optimize = optimize,
    });
    const guest_common_tests = b.addTest(.{ .root_module = guest_common_mod });
    test_step.dependOn(&b.addRunArtifact(guest_common_tests).step);

    const fuzz_mod = b.createModule(.{
        .root_source_file = b.path("src/fuzz.zig"),
        .target = target,
        .optimize = optimize,
        .strip = false,
    });
    wireApmOptions(fuzz_mod, build_opts, tracy_cpp);
    // fuzz.zig imports server/persist.zig -> game.zig -> plugin/root.zig ->
    // wasm.zig, which needs the zwasm import (and use_llvm, per PLUGIN_API.md
    // "Known constraint": self-hosted x86 backend fails on R_X86_64_PC64).
    fuzz_mod.addImport("zwasm", zwasm_dep.module("zwasm"));
    const fuzz_tests = b.addTest(.{
        .root_module = fuzz_mod,
        .use_llvm = true,
    });
    const run_fuzz_tests = b.addRunArtifact(fuzz_tests);
    const fuzz_step = b.step("fuzz", "Run wire-parser fuzz targets");
    fuzz_step.dependOn(&run_fuzz_tests.step);

    // Every entry point stops on the one-line message, not a stack trace.
    if (tracy_missing_src) |fail| {
        b.getInstallStep().dependOn(&fail.step);
        test_step.dependOn(&fail.step);
        fuzz_step.dependOn(&fail.step);
        run_step.dependOn(&fail.step);
    }
}

/// Give a module the `build_options` import that `src/apm/tracy.zig` needs, and
/// compile the operator-supplied Tracy client into it when enabled.
///
/// TRACY_ON_DEMAND is deliberately NOT defined: it appends a field to
/// `___tracy_c_zone_context`, which src/apm/tracy.zig mirrors as an extern
/// struct returned by value. These flags are the ABI contract.
fn wireApmOptions(m: *std.Build.Module, opts: *std.Build.Step.Options, cpp: ?std.Build.LazyPath) void {
    m.addOptions("build_options", opts);
    const file = cpp orelse return;
    m.addCSourceFile(.{
        .file = file,
        .flags = &.{ "-DTRACY_ENABLE", "-fno-sanitize=undefined" },
        .language = .cpp,
    });
    m.link_libcpp = true;
}
