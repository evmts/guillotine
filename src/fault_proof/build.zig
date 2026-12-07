const std = @import("std");

pub fn add(b: *std.Build) void {
    const target = b.resolveTargetQuery(.{
        .cpu_arch = .riscv32,
        .cpu_model = .{ .explicit = &std.Target.riscv.cpu.generic_rv32 },
        .cpu_features_add = std.Target.riscv.featureSet(&.{.m}),
        .os_tag = .freestanding,
        .abi = .none,
    });
    const kernel = b.createModule(.{
        .root_source_file = b.path("src/core/fault_kernel.zig"),
        .target = target,
        .optimize = .ReleaseSmall,
    });
    const root = b.createModule(.{
        .root_source_file = b.path("src/fault_proof/entry.zig"),
        .target = target,
        .optimize = .ReleaseSmall,
        .single_threaded = true,
        .strip = true,
    });
    root.addImport("kernel", kernel);
    const exe = b.addExecutable(.{ .name = "fault-proof-riscv", .root_module = root, .use_llvm = true });
    exe.entry = .{ .symbol_name = "fault_proof_execute" };
    exe.rdynamic = true;
    const archive = b.addLibrary(.{
        .name = "fault-proof-riscv",
        .linkage = .static,
        .root_module = root,
        .use_llvm = true,
    });
    const step = b.step("fault-proof-riscv", "Build allocation-free RV32 verified frame guest");
    step.dependOn(&b.addInstallArtifact(exe, .{}).step);
    step.dependOn(&b.addInstallArtifact(archive, .{}).step);
}
