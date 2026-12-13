const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });

    const exe = b.addExecutable(.{
        .name = "jog",
        .root_module = exe_mod,
    });
    b.installArtifact(exe);

    // JOG-97: tiny C ABI façade (one export) for Jog `@link` / future in-process tools.
    // Zig tools (JogLSP, JogBuild) should prefer Zig modules over this; see docs note.
    const abi_mod = b.createModule(.{
        .root_source_file = b.path("src/capi/capi.zig"),
        .target = target,
        .optimize = optimize,
    });
    const abi_lib = b.addLibrary(.{
        .name = "jogc_abi",
        .linkage = .dynamic,
        .root_module = abi_mod,
    });
    b.installArtifact(abi_lib);

    // JOG-230: `jog-bindgen` is a separate tool so the compiler binary does not
    // link libclang (design/Compiler.md). `jog bindgen` re-execs this sibling.
    // It links system libclang, which needs the distro dev package (e.g.
    // clang-devel / libclang-dev) providing an unversioned libclang.so. On hosts
    // without it, build with -Dbindgen=false to skip bindgen and still get jog.
    const bindgen_enabled = b.option(bool, "bindgen", "Build the jog-bindgen tool (needs system libclang dev)") orelse true;
    if (bindgen_enabled) {
        const bindgen_mod = b.createModule(.{
            .root_source_file = b.path("src/bindgen/main.zig"),
            .target = target,
            .optimize = optimize,
        });
        const bindgen_exe = b.addExecutable(.{
            .name = "jog-bindgen",
            .root_module = bindgen_mod,
        });
        bindgen_exe.linkLibC();
        bindgen_exe.linkSystemLibrary("clang");
        // Distro layouts for libclang (Ubuntu llvm-N, Fedora /usr/include + lib64).
        bindgen_exe.addIncludePath(.{ .cwd_relative = "/usr/lib/llvm-18/include" });
        bindgen_exe.addIncludePath(.{ .cwd_relative = "/usr/include" });
        bindgen_exe.addLibraryPath(.{ .cwd_relative = "/usr/lib/llvm-18/lib" });
        bindgen_exe.addLibraryPath(.{ .cwd_relative = "/usr/lib64" });
        bindgen_exe.addLibraryPath(.{ .cwd_relative = "/usr/lib" });
        b.installArtifact(bindgen_exe);
    }

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| {
        run_cmd.addArgs(args);
    }
    const run_step = b.step("run", "Run jog");
    run_step.dependOn(&run_cmd.step);

    const unit_tests = b.addTest(.{
        .root_module = exe_mod,
    });
    const run_unit_tests = b.addRunArtifact(unit_tests);

    // JOG-233: deterministic race-detector selftest (links runtime/jogrt_race.c).
    const race_mod = b.createModule(.{
        .root_source_file = b.path("src/race_selftest.zig"),
        .target = target,
        .optimize = optimize,
    });
    const race_tests = b.addTest(.{
        .root_module = race_mod,
        .name = "race_selftest",
    });
    race_tests.addCSourceFile(.{
        .file = b.path("runtime/jogrt_race.c"),
        .flags = &.{ "-fno-sanitize=all", "-std=c11" },
    });
    race_tests.linkLibC();
    const run_race_tests = b.addRunArtifact(race_tests);

    const test_step = b.step("test", "Run host compiler tests");
    test_step.dependOn(&run_unit_tests.step);
    test_step.dependOn(&run_race_tests.step);

    // Emit-only tests (no libclang) live under bindgen/emit.zig — pull into jog tests.
    // Full header smoke: `zig build && ./zig-out/bin/jog bindgen testdata/bindgen/sample.h …`
}
