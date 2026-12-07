//! Build steps of the Foundry fuzz and invariant accelerator.
const std = @import("std");

pub const Options = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    evm: *std.Build.Module,
    bn254: ?*std.Build.Step.Compile,
    test_filters: []const []const u8,
};

fn link(module: *std.Build.Module, options: Options) void {
    module.addImport("evm", options.evm);
    if (options.bn254) |bn254| module.linkLibrary(bn254);
    module.link_libc = true;
    if (options.target.result.os.tag == .linux) module.linkSystemLibrary("unwind", .{});
}

/// Adds `foundry-accel` (run), `foundry-accel-build` (install
/// `zig-out/bin/guillotine-foundry`) and `test-foundry-accel`.
pub fn addSteps(b: *std.Build, options: Options) void {
    const exe = b.addExecutable(.{
        .name = "guillotine-foundry",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/foundry-accel/main.zig"),
            .target = options.target,
            .optimize = options.optimize,
        }),
        // Force LLVM backend: the handlers need guaranteed tail calls.
        .use_llvm = true,
    });
    link(exe.root_module, options);
    const run = b.addRunArtifact(exe);
    run.has_side_effects = true;
    run.addPassthruArgs();
    const run_step = b.step(
        "foundry-accel",
        "Run a Foundry project's fuzz and invariant tests on Guillotine (-- --project <dir>)",
    );
    run_step.dependOn(&run.step);
    const build_step = b.step("foundry-accel-build", "Build zig-out/bin/guillotine-foundry");
    build_step.dependOn(&b.addInstallArtifact(exe, .{}).step);

    const fixture = b.addOptions();
    const fixture_dir = b.root.joinString(b.allocator, "tools/foundry-accel/fixture") catch
        @panic("out of memory joining the fixture path");
    fixture.addOption([]const u8, "fixture_dir", fixture_dir);
    const tests = b.addTest(.{
        .name = "foundry-accel-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/foundry-accel/tests.zig"),
            .target = options.target,
            .optimize = options.optimize,
        }),
        .use_llvm = true,
    });
    link(tests.root_module, options);
    tests.root_module.addOptions("accel_options", fixture);
    if (options.test_filters.len > 0) tests.filters = options.test_filters;
    const test_step = b.step("test-foundry-accel", "Run the Foundry accelerator unit and fixture tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
}
