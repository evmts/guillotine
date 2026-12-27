//! Build steps of the GPU EVM. They are opt-in: no other step depends on them, and on a machine
//! without macOS on Apple silicon they fail with an explanation instead of doing something else.
const std = @import("std");

pub const Options = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    test_filters: []const []const u8,
};

const dir = "tools/gpu-evm/";
const engine_shaders = [_][]const u8{ "exec_interp", "settle" };

const Program = struct { step: []const u8, file: []const u8, exe: []const u8, about: []const u8 };
const programs = [_]Program{
    .{
        .step = "gpu-evm-example",
        .file = "example.zig",
        .exe = "guillotine-gpu-example",
        .about = "Run one batch on the Metal GPU and check it against the CPU",
    },
    .{
        .step = "gpu-evm",
        .file = "bench.zig",
        .exe = "guillotine-gpu-bench",
        .about = "Benchmark transaction batches on the Metal GPU against the CPU (-- --help)",
    },
    .{
        .step = "gpu-evm-mev",
        .file = "mev.zig",
        .exe = "guillotine-gpu-mev",
        .about = "Benchmark a two-venue arbitrage search against serial Guillotine (-- --help)",
    },
    .{
        .step = "gpu-evm-fuzz",
        .file = "fuzz.zig",
        .exe = "guillotine-gpu-fuzz",
        .about = "Fuzz the GPU EVM against the CPU EVM (-- --help)",
    },
    .{
        .step = "gpu-evm-eest",
        .file = "eest.zig",
        .exe = "guillotine-gpu-eest",
        .about = "Run the official state tests on the GPU EVM (scripts/fetch-eest-fixtures.sh first)",
    },
};

/// A test root and the kernels it embeds.
const Suite = struct { name: []const u8, shaders: []const []const u8 };
const suites = [_]Suite{
    .{ .name = "device", .shaders = &.{"abi_unit"} },
    .{ .name = "arith", .shaders = &.{"unit"} },
    .{ .name = "precompiles", .shaders = &.{"precompile_unit"} },
    .{ .name = "txstate", .shaders = &.{"state_unit"} },
    .{ .name = "opcodes", .shaders = &.{"exec_interp"} },
    .{ .name = "ref", .shaders = &.{} },
    .{ .name = "acceptance", .shaders = &engine_shaders },
    .{ .name = "engine_batch", .shaders = &engine_shaders },
    .{ .name = "mev_reduce", .shaders = &engine_shaders },
    .{ .name = "engine_regroup", .shaders = &engine_shaders },
    .{ .name = "engine_schedule", .shaders = &engine_shaders },
    .{ .name = "engine_state", .shaders = &engine_shaders },
    .{ .name = "engine_settle", .shaders = &engine_shaders },
    .{ .name = "engine_differential", .shaders = &engine_shaders },
    .{ .name = "differential", .shaders = &engine_shaders },
};

const Builder = struct {
    b: *std.Build,
    options: Options,
    reference: *std.Build.Step.Run,
    engine: std.Build.LazyPath,

    /// Compiles shaders/NAME.metal and links the results into one metallib. No names give an empty file.
    fn metallib(b: *std.Build, names: []const []const u8, output: []const u8) std.Build.LazyPath {
        if (names.len == 0) return b.addWriteFiles().add(output, "");
        const link = b.addSystemCommand(&.{ "xcrun", "metallib" });
        for (names) |name| {
            const compile = b.addSystemCommand(&.{
                "xcrun", "metal", "-std=metal3.2", "-O2", "-Wno-unused-function", "-MMD", "-MF",
            });
            _ = compile.addDepFileOutputArg(b.fmt("{s}.d", .{name}));
            compile.addArg("-I");
            compile.addDirectoryArg(b.path(dir ++ "shaders"));
            compile.addArg("-c");
            compile.addFileArg(b.path(b.fmt(dir ++ "shaders/{s}.metal", .{name})));
            compile.addArg("-o");
            link.addFileArg(compile.addOutputFileArg(b.fmt("{s}.air", .{name})));
        }
        link.addArg("-o");
        return link.addOutputFileArg(output);
    }

    /// The root module of a program or test together with the module `gpu`.
    fn module(self: *const Builder, file: []const u8, kernels: std.Build.LazyPath) *std.Build.Module {
        const b = self.b;
        const embedded = b.createModule(.{ .root_source_file = kernels });
        const gpu = b.createModule(.{
            .root_source_file = b.path(dir ++ "gpu.zig"),
            .target = self.options.target,
            .optimize = self.options.optimize,
            .link_libc = true,
        });
        gpu.addImport("metallib", embedded);
        gpu.addCSourceFile(.{ .file = b.path(dir ++ "metal/bridge.m"), .flags = &.{ "-fobjc-arc", "-O2" } });
        gpu.linkFramework("Metal", .{});
        gpu.linkFramework("Foundation", .{});
        gpu.linkSystemLibrary("objc", .{});
        gpu.addObjectFile(.{ .cwd_relative = rooted(b, reference_dir ++ "/libguillotine_ref.dylib") });
        const root = b.createModule(.{
            .root_source_file = b.path(b.fmt(dir ++ "{s}", .{file})),
            .target = self.options.target,
            .optimize = self.options.optimize,
        });
        root.addImport("gpu", gpu);
        root.addImport("metallib", embedded);
        return root;
    }
};

/// Path below the build root.
fn rooted(b: *std.Build, sub_path: []const u8) []const u8 {
    return b.root.joinString(b.allocator, sub_path) catch @panic("out of memory joining a path");
}

const reference_dir = ".zig-cache/gpu-evm-ref";

/// The CPU reference: a library of its own, always in ReleaseFast. The script keeps its results.
fn addReference(b: *std.Build) *std.Build.Step.Run {
    const run = b.addSystemCommand(&.{ "bash", dir ++ "ref/build.sh" });
    // Keep reference build progress out of the programs' machine-readable output.
    _ = run.captureStdOut(.{});
    run.setCwd(b.path("."));
    run.setEnvironmentVariable("GE_REF_OUT", reference_dir);
    run.setEnvironmentVariable("GE_CACHE", ".zig-cache");
    run.setEnvironmentVariable("ZIG", b.graph.zig_exe);
    run.has_side_effects = true;
    return run;
}

/// Register each program, the shared install step and the GPU and host tests.
pub fn addSteps(b: *std.Build, options: Options) void {
    const install = b.step("gpu-evm-build", "Build zig-out/bin/guillotine-gpu-{example,bench,mev,fuzz,eest}");
    const tests = b.step("test-gpu-evm", "Run the GPU EVM tests on the Metal GPU");
    // Argument and outcome checks do not need Metal or the CPU reference.
    const cli = b.createModule(.{
        .root_source_file = b.path(dir ++ "cli.zig"),
        .target = b.graph.host,
        .optimize = options.optimize,
    });
    cli.addImport("gpu", b.createModule(.{ .root_source_file = b.path(dir ++ "gpu.zig") }));
    const check = b.addTest(.{ .name = "gpu-evm-cli", .root_module = cli, .filters = options.test_filters });
    const cli_tests = b.step("test-gpu-evm-cli", "Check the GPU EVM CLI, pricing model and code generator without Metal");
    cli_tests.dependOn(&b.addRunArtifact(check).step);
    for ([_][]const u8{ "engine_jit", "jit" }) |name| {
        const host_test = b.addTest(.{
            .name = b.fmt("gpu-evm-{s}", .{name}),
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt(dir ++ "{s}.zig", .{name})),
                .target = b.graph.host,
                .optimize = options.optimize,
            }),
            .filters = options.test_filters,
        });
        cli_tests.dependOn(&b.addRunArtifact(host_test).step);
    }
    const target = options.target.result;
    const host = b.graph.host.result;
    if (target.os.tag != .macos or target.cpu.arch != .aarch64 or host.os.tag != .macos or host.cpu.arch != .aarch64) {
        const fail = b.addFail("the GPU EVM needs macOS on Apple silicon, as host and as target");
        install.dependOn(&fail.step);
        tests.dependOn(&fail.step);
        for (programs) |program| b.step(program.step, program.about).dependOn(&fail.step);
        return;
    }
    tests.dependOn(cli_tests);
    const builder: Builder = .{
        .b = b,
        .options = options,
        .reference = addReference(b),
        .engine = Builder.metallib(b, &engine_shaders, "engine.metallib"),
    };
    for (programs) |program| {
        const exe = b.addExecutable(.{
            .name = program.exe,
            .root_module = builder.module(program.file, builder.engine),
        });
        exe.step.dependOn(&builder.reference.step);
        install.dependOn(&b.addInstallArtifact(exe, .{}).step);
        const run = b.addRunArtifact(exe);
        run.has_side_effects = true;
        run.addPassthruArgs();
        b.step(program.step, program.about).dependOn(&run.step);
        if (std.mem.eql(u8, program.file, "mev.zig")) {
            const smoke = b.addRunArtifact(exe);
            smoke.addArgs(&.{ "--markets", "2", "--sizes", "8", "--rounds", "2", "--warmup", "0", "--gas-gwei", "0" });
            smoke.has_side_effects = true;
            _ = smoke.captureStdOut(.{});
            tests.dependOn(&smoke.step);
            const reduced = b.addRunArtifact(exe);
            reduced.addArgs(&.{
                "--markets",  "17", "--sizes",       "8", "--rounds",     "2", "--warmup", "0",
                "--gas-gwei", "0",  "--reuse-input", "1", "--gpu-reduce", "1",
            });
            reduced.has_side_effects = true;
            _ = reduced.captureStdOut(.{});
            tests.dependOn(&reduced.step);
            const fused = b.addRunArtifact(exe);
            fused.addArgs(&.{
                "--markets",       "17", "--sizes",       "8", "--rounds",     "2", "--warmup",      "0",
                "--gas-gwei",      "0",  "--reuse-input", "1", "--gpu-reduce", "1", "--fuse-reduce", "1",
                "--compact-lanes", "1",
            });
            fused.has_side_effects = true;
            _ = fused.captureStdOut(.{});
            tests.dependOn(&fused.step);
        }
    }
    for (suites) |suite| {
        const kernels = Builder.metallib(b, suite.shaders, b.fmt("{s}.metallib", .{suite.name}));
        const exe = b.addTest(.{
            .name = b.fmt("gpu-evm-{s}", .{suite.name}),
            .root_module = builder.module(b.fmt("tests/{s}.zig", .{suite.name}), kernels),
            .filters = options.test_filters,
        });
        exe.step.dependOn(&builder.reference.step);
        const run = b.addRunArtifact(exe);
        if (std.mem.eql(u8, suite.name, "ref")) {
            run.setEnvironmentVariable("GE_REF_REVM", rooted(b, reference_dir ++ "/gpu-evm-revm"));
        }
        tests.dependOn(&run.step);
    }
}
