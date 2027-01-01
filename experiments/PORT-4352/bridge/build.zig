//! Standalone build of the first-seen bridge. It consumes the repository's
//! public `evm` and `voltaire` modules and edits no production build file.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const dep = b.dependency("Guillotine", .{ .target = target, .optimize = optimize });
    const module = b.createModule(.{
        .root_source_file = b.path("first_seen.zig"),
        .target = target,
        .optimize = optimize,
    });
    module.addImport("evm", dep.module("evm"));
    module.addImport("voltaire", dep.module("voltaire"));
    module.link_libc = true;
    if (target.result.os.tag == .linux) module.linkSystemLibrary("unwind", .{});
    const lib = b.addLibrary(.{
        .name = "port4352_first_seen",
        .linkage = .dynamic,
        .root_module = module,
        .use_llvm = true,
    });
    b.installArtifact(lib);

    // Semantic analysis only: `zig build check` is quick and writes no library.
    const check = b.step("check", "Analyse the bridge without generating code");
    check.dependOn(&b.addLibrary(.{ .name = "port4352_check", .root_module = module }).step);
}
