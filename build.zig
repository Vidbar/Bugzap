const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The debugger
    const exe = b.addExecutable(.{
        .name = "bugzap",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    b.installArtifact(exe);

    // Test program to debug (Debug + frame pointers to make life easier)
    const testee = b.addExecutable(.{
        .name = "testee",
        .root_module = b.createModule(.{
            .root_source_file = b.path("testee/main.zig"),
            .target = target,
            .optimize = .Debug,
            .omit_frame_pointer = false,
        }),
    });
    b.installArtifact(testee);

    // The same program built the way people actually ship: no frame pointer,
    // optimized. This is where frame-pointer unwinding falls apart, so it is
    // the target the integration suite uses to pin down what Phase 2 must fix.
    // Pinned to baseline x86-64, not the native CPU: the integration
    // expectations pin what the optimizer did (inline counts, line flow), and
    // ReleaseFast codegen changes with the feature set — a machine with
    // AVX-512 inlines differently than a CI runner without it. The Linux twin
    // below is already deterministic for the same reason: a cross target
    // defaults to baseline.
    const release_target = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .windows,
        .cpu_model = .baseline,
    });
    const testee_release = b.addExecutable(.{
        .name = "testee-release",
        .root_module = b.createModule(.{
            .root_source_file = b.path("testee/main.zig"),
            .target = release_target,
            .optimize = .ReleaseFast,
            .omit_frame_pointer = true,
        }),
    });
    b.installArtifact(testee_release);

    // A debuggee with a real second thread. Kept apart from testee/main.zig
    // rather than bolted onto it: the integration expectations pin that file's
    // line numbers, and adding threads to it would move them.
    const testee_threads = b.addExecutable(.{
        .name = "testee-threads",
        .root_module = b.createModule(.{
            .root_source_file = b.path("testee/threads.zig"),
            .target = target,
            .optimize = .Debug,
            .omit_frame_pointer = false,
        }),
    });
    b.installArtifact(testee_threads);

    // Phase 6: a debuggee whose code lives in two images. The DLL is loaded with
    // `LoadLibrary` at runtime, not linked, so the debugger has to pick it up
    // from the `load_dll` event — and the stack it produces crosses the module
    // boundary, which is where one image's `.pdata` used to invent a caller.
    const plugin = b.addLibrary(.{
        .name = "testee-plugin",
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .root_source_file = b.path("testee/plugin.zig"),
            .target = target,
            .optimize = .Debug,
            .omit_frame_pointer = false,
        }),
    });
    b.installArtifact(plugin);

    const testee_host = b.addExecutable(.{
        .name = "testee-host",
        .root_module = b.createModule(.{
            .root_source_file = b.path("testee/host.zig"),
            .target = target,
            .optimize = .Debug,
            .omit_frame_pointer = false,
        }),
    });
    b.installArtifact(testee_host);

    // Post-mortem: a debuggee that dies of an access violation, so a dump can be
    // written from a real crash rather than from a chosen stopping point.
    const testee_crasher = b.addExecutable(.{
        .name = "testee-crasher",
        .root_module = b.createModule(.{
            .root_source_file = b.path("testee/crasher.zig"),
            .target = target,
            .optimize = .Debug,
            .omit_frame_pointer = false,
        }),
    });
    b.installArtifact(testee_crasher);

    // Phase 7: a debuggee that is already running when the debugger arrives, and
    // that has to still be running after it leaves.
    const testee_waiter = b.addExecutable(.{
        .name = "testee-waiter",
        .root_module = b.createModule(.{
            .root_source_file = b.path("testee/waiter.zig"),
            .target = target,
            .optimize = .Debug,
            .omit_frame_pointer = false,
        }),
    });
    b.installArtifact(testee_waiter);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    const run_step = b.step("run", "Run the debugger");
    run_step.dependOn(&run_cmd.step);

    // Rooted at src/tests.zig, NOT at main.zig: only the root file's test
    // blocks are collected, so the root has to be the file that explicitly
    // references every module under test. Pointing this at main.zig silently
    // ran zero tests while reporting success.
    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);

    // End-to-end: drives the real debugger against the compiled test programs.
    // Artifact paths are passed directly rather than resolved from zig-out, so
    // this works even while something holds the installed exe open.
    const integration = b.addExecutable(.{
        .name = "integration",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/integration.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_integration = b.addRunArtifact(integration);
    run_integration.addArtifactArg(exe);
    run_integration.addArtifactArg(testee);
    run_integration.addArtifactArg(testee_release);
    run_integration.addArtifactArg(testee_threads);
    run_integration.addArtifactArg(testee_host);
    // The DLL goes in as an argument too: the host finds it through
    // BUGZAP_PLUGIN, which the runner sets from this path. The artifacts live
    // in separate cache directories, so a relative name would not find it.
    run_integration.addArtifactArg(plugin);
    run_integration.addArtifactArg(testee_waiter);
    run_integration.addArtifactArg(testee_crasher);
    const integration_step = b.step("integration", "Run end-to-end debugger tests");
    integration_step.dependOn(&run_integration.step);

    // The architecture's central claim, checked instead of asserted: the core
    // knows nothing about the OS and reaches it only through `target/Target.zig`.
    //
    // This compiles the whole debugger — core, symbol reader, expression
    // evaluator, value formatter, CLI, DAP and MCP — for Linux, against a backend
    // that is a stub. If any of them grows a Windows dependency, this step fails
    // and names the file. Nothing is run: there is nothing to run yet (see
    // src/target/linux.zig), and the value here is entirely at compile time.
    const linux_target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux });

    const linux_check = b.addObject(.{
        .name = "check-linux",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = linux_target,
            .optimize = .Debug,
        }),
    });
    const linux_step = b.step(
        "check-linux",
        "Type-check the whole debugger for Linux: proves the core has no OS dependency",
    );
    linux_step.dependOn(&linux_check.step);

    // Everything needed to actually *run* the debugger on Linux, cross-compiled
    // from wherever the build is happening and dropped in zig-out/linux.
    //
    // Cross-compiled rather than built inside WSL on purpose: the two would be
    // different compiler versions, and "it fails only in WSL" would then have two
    // possible causes instead of one. The Zig that builds the Windows debugger is
    // the Zig that builds the Linux one; only the running is done over there.
    const linux_out = "linux";
    const linux_exe = b.addExecutable(.{
        .name = "bugzap",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = linux_target,
            .optimize = optimize,
        }),
    });
    // The unit suite for the Linux backend. It cannot be run here — this only
    // builds it, and TESTING.md says to run it with `wsl ./zig-out/linux/...`.
    const linux_tests = b.addTest(.{
        .name = "test-linux",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests.zig"),
            .target = linux_target,
            .optimize = optimize,
        }),
    });
    const linux_integration = b.addExecutable(.{
        .name = "integration",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/integration_linux.zig"),
            .target = linux_target,
            .optimize = optimize,
        }),
    });

    const linux_build_step = b.step(
        "linux",
        "Cross-compile the debugger, its unit tests and its Linux debuggees into zig-out/linux",
    );
    for ([_]*std.Build.Step.Compile{ linux_exe, linux_tests, linux_integration }) |artifact| {
        const install = b.addInstallArtifact(artifact, .{ .dest_dir = .{
            .override = .{ .custom = linux_out },
        } });
        linux_build_step.dependOn(&install.step);
    }
    // The debuggees, built for Linux with the same settings as their Windows
    // twins so the integration expectations mean the same thing.
    //
    // `testee-release` is the twin of the Windows one, and it exists because
    // **nothing optimized could be tested on Linux at all**: inline frames, epilogue
    // unwinding and register-held locals are all things that only happen when the
    // optimizer has been at the code, and every Linux case ran against a Debug build.
    // A feature nobody can point a test at is a feature nobody can claim.
    const linux_debuggees = [_]struct {
        name: []const u8,
        source: []const u8,
        optimize: std.builtin.OptimizeMode = .Debug,
        omit_frame_pointer: bool = false,
    }{
        .{ .name = "testee", .source = "testee/main.zig" },
        .{ .name = "testee-threads", .source = "testee/threads.zig" },
        .{ .name = "testee-crasher", .source = "testee/crasher.zig" },
        .{ .name = "testee-waiter", .source = "testee/waiter.zig" },
        .{
            .name = "testee-release",
            .source = "testee/main.zig",
            .optimize = .ReleaseFast,
            .omit_frame_pointer = true,
        },
    };
    for (linux_debuggees) |debuggee| {
        const artifact = b.addExecutable(.{
            .name = debuggee.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(debuggee.source),
                .target = linux_target,
                .optimize = debuggee.optimize,
                .omit_frame_pointer = debuggee.omit_frame_pointer,
            }),
        });
        const install = b.addInstallArtifact(artifact, .{ .dest_dir = .{
            .override = .{ .custom = linux_out },
        } });
        linux_build_step.dependOn(&install.step);
    }

    // Phase 1's acceptance criterion: the symbol lookups against the linear
    // scans they replaced. ReleaseFast regardless of -Doptimize, because a
    // Debug-build number says nothing about what users feel.
    const bench = b.addExecutable(.{
        .name = "bench-lookups",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/lookups.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            // A relative import would reach outside the bench module's root,
            // which Zig rejects; hand it the file as a named module instead.
            .imports = &.{.{
                .name = "Symbols",
                .module = b.createModule(.{
                    .root_source_file = b.path("src/symbols/Symbols.zig"),
                    .target = target,
                    .optimize = .ReleaseFast,
                }),
            }},
        }),
    });
    const bench_step = b.step("bench", "Time the symbol lookups against linear scans");
    bench_step.dependOn(&b.addRunArtifact(bench).step);
}
