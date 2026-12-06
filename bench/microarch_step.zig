//! Build steps for Guillotine's CPU cache pressure, branch prediction,
//! and hardware PMU microarchitecture regression suite.
const std = @import("std");

pub const Options = struct {
    target: std.Build.ResolvedTarget,
    evm_fast: *std.Build.Module,
    evm_debug: *std.Build.Module,
    directory: ?std.Build.LazyPath = null,
    repository: ?std.Build.LazyPath = null,
};

pub fn addMicroarchSteps(b: *std.Build, options: Options) void {
    const directory = options.directory orelse b.path("bench");
    const repository = options.repository orelse b.path(".");

    const run_mod = b.createModule(.{
        .root_source_file = directory.path(b, "microarch_bench.zig"),
        .target = options.target,
        .optimize = .fast,
    });
    run_mod.addImport("guillotine", options.evm_fast);

    const exe = b.addExecutable(.{
        .name = "guillotine-microarch-bench",
        .root_module = run_mod,
        .use_llvm = true,
    });
    exe.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) exe.root_module.linkSystemLibrary("unwind", .{});

    const run = b.addRunArtifact(exe);
    run.setCwd(repository);
    run.has_side_effects = true;
    run.addPassthruArgs();

    const bench_step = b.step("bench-microarch", "Run CPU cache pressure, branch prediction, and PMU microarchitecture probes (ReleaseFast)");
    bench_step.dependOn(&run.step);

    const build_step = b.step("bench-microarch-build", "Build the microarchitecture regression benchmark binary (ReleaseFast)");
    build_step.dependOn(&b.addInstallArtifact(exe, .{}).step);

    const test_mod = b.createModule(.{
        .root_source_file = directory.path(b, "microarch_bench.zig"),
        .target = options.target,
        .optimize = .debug,
    });
    test_mod.addImport("guillotine", options.evm_debug);
    const microarch_tests = b.addTest(.{
        .name = "microarch-tests",
        .root_module = test_mod,
        .use_llvm = true,
    });
    microarch_tests.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) microarch_tests.root_module.linkSystemLibrary("unwind", .{});

    const pmu_tests = b.addTest(.{
        .name = "pmu-tests",
        .root_module = b.createModule(.{
            .root_source_file = directory.path(b, "pmu.zig"),
            .target = options.target,
            .optimize = .debug,
        }),
        .use_llvm = true,
    });
    pmu_tests.root_module.link_libc = true;

    const test_step = b.step("test-microarch", "Run comptime cache-line layout, PMU, and deterministic microarch probe tests");
    test_step.dependOn(&b.addRunArtifact(microarch_tests).step);
    test_step.dependOn(&b.addRunArtifact(pmu_tests).step);
}
