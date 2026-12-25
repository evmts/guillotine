//! Builds `guillotine.wasm` from the engine modules plus `portable.zig`. The engine comes in as
//! an ordinary package dependency: a copy with the edits of portable-gates.json applied.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const optimize = b.option(std.builtin.OptimizeMode, "optimize", "Default: fast") orelse .fast;
    const tail_call = b.option(bool, "tail-call", "Use wasm tail calls. false is a negative control") orelse true;
    const stack_mib = b.option(u32, "stack-mib", "Shadow stack in linear memory, MiB") orelse 48;

    const f = std.Target.wasm.Feature;
    var features = std.Target.wasm.featureSet(&[_]f{
        .bulk_memory, .bulk_memory_opt, .mutable_globals, .nontrapping_fptoint, .sign_ext, .simd128,
    });
    if (tail_call) features.addFeature(@backingInt(f.tail_call));
    const target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .wasi,
        .cpu_features_add = features,
    });

    const dep = b.dependency("Guillotine", .{ .target = target, .optimize = optimize, .strip = true });
    const evm = dep.module("evm");
    const voltaire = dep.module("voltaire");

    const api = b.createModule(.{
        .root_source_file = dep.path("src/evm_c_api.zig"),
        .target = target,
        .optimize = optimize,
        .strip = true,
    });
    api.addImport("evm", evm);
    api.addImport("voltaire", voltaire);
    api.addImport("crypto", dep.module("crypto"));
    api.addImport("precompiles", dep.module("precompiles"));
    api.addImport("layer2", dep.module("layer2"));
    api.addImport("chains", dep.module("chains"));
    api.addImport("build_options", evm.import_table.get("build_options").?);

    const root = b.createModule(.{
        .root_source_file = b.path("portable.zig"),
        .target = target,
        .optimize = optimize,
        .strip = true,
        .link_libc = true,
        .single_threaded = true,
    });
    root.addImport("c_api", api);

    const exe = b.addExecutable(.{ .name = "guillotine", .root_module = root, .use_llvm = true });
    exe.entry = .disabled;
    exe.wasi_exec_model = .reactor;
    exe.rdynamic = true;
    exe.stack_size = @as(u64, stack_mib) * 1024 * 1024;
    b.installArtifact(exe);
}
