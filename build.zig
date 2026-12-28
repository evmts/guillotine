const std = @import("std");
const Modules = @import("src/modules.build.zig");
const GuillotineExe = @import("src/build.zig");
const lib_build = @import("lib/build.zig");
const bench_step = @import("bench/bench_step.zig");
const foundry_accel_step = @import("tools/foundry-accel/build_step.zig");
const gpu_evm_step = @import("tools/gpu-evm/build_step.zig");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip_debug = b.option(bool, "strip", "Strip debug info from compiled binaries and test artifacts");

    // Build configuration
    const build_options = b.addOptions();
    build_options.addOption(bool, "enable_tracing", b.option(bool, "enable-tracing", "Enable EVM instruction tracing") orelse false);
    build_options.addOption(bool, "disable_tailcall_dispatch", b.option(bool, "disable-tailcall-dispatch", "Disable tailcall-based dispatch") orelse false);
    build_options.addOption([]const u8, "hardfork", b.option([]const u8, "evm-hardfork", "EVM hardfork (default: OSAKA)") orelse "OSAKA");
    build_options.addOption(bool, "disable_gas_checks", b.option(bool, "evm-disable-gas", "Disable gas checks for testing") orelse false);
    const enable_fusion = b.option(bool, "evm-enable-fusion", "Enable bytecode fusion (also selects the state-tests EVM)") orelse true;
    const enable_jit_specs = b.option(bool, "evm-enable-jit", "Enable Tier 2 native JIT (.eager) in the EEST state-tests runner") orelse false;
    build_options.addOption(bool, "enable_fusion", enable_fusion);
    build_options.addOption([]const u8, "fusion_mask", b.option([]const u8, "evm-fusion-mask", "Tier 1 handler names separated by commas, default, legacy, all, or none") orelse "default");
    build_options.addOption(bool, "fusion_tier0_jumps", b.option(bool, "evm-fusion-tier0-jumps", "Enable Tier 0 PUSH1/2+JUMP/JUMPI fast path") orelse true);
    build_options.addOption(bool, "fusion_prefer_add_dup1", b.option(bool, "evm-fusion-prefer-add-dup1", "Prefer PUSH+ADD+DUP1 over PUSH+ADD when both are enabled") orelse true);
    build_options.addOption(bool, "fusion_trace", b.option(bool, "evm-fusion-trace", "Enable Tier 1 basic-block dynamic census tracing for fusion optimization") orelse false);
    build_options.addOption([]const u8, "optimize_strategy", b.option([]const u8, "evm-optimize", "EVM optimization strategy") orelse "safe");
    build_options.addOption(u11, "max_call_depth", b.option(u11, "max-call-depth", "Maximum call depth (default: 1024)") orelse 1024);
    build_options.addOption(u12, "stack_size", b.option(u12, "stack-size", "Maximum stack size (default: 1024)") orelse 1024);
    build_options.addOption(u32, "max_bytecode_size", b.option(u32, "max-bytecode-size", "Maximum bytecode size (default: 24576)") orelse 24576);
    build_options.addOption(u32, "max_initcode_size", b.option(u32, "max-initcode-size", "Maximum initcode size (default: 49152)") orelse 49152);
    build_options.addOption(u64, "block_gas_limit", b.option(u64, "block-gas-limit", "Block gas limit (default: 30000000)") orelse 30_000_000);
    build_options.addOption(usize, "memory_initial_capacity", b.option(usize, "memory-initial-capacity", "Memory initial capacity (default: 4096)") orelse 4096);
    build_options.addOption(u64, "memory_limit", b.option(u64, "memory-limit", "Memory limit (default: 0xFFFFFF)") orelse 0xFFFFFF);
    build_options.addOption(usize, "arena_capacity_limit", b.option(usize, "arena-capacity-limit", "Arena capacity limit (default: 64MB)") orelse (64 * 1024 * 1024));
    build_options.addOption(bool, "disable_balance_checks", b.option(bool, "disable-balance-checks", "Disable balance checks") orelse false);
    // Tier 3 (src/jit/tier3): off by default, so a plain `zig build` neither
    // needs nor links LLVM. `-Dllvm-jit=true -Dllvm-prefix=<LLVM 23 install>`.
    const llvm_jit = b.option(bool, "llvm-jit", "Build the LLVM 23 Tier 3 JIT backend (needs -Dllvm-prefix)") orelse false;
    const llvm_prefix = b.option([]const u8, "llvm-prefix", "LLVM 23 install prefix (contains bin/llvm-config and lib/)");
    build_options.addOption(bool, "llvm_jit", llvm_jit);
    const llvm_link: ?LlvmLink = if (llvm_jit) LlvmLink.find(b, llvm_prefix) else null;
    const options_mod = build_options.createModule();

    const rust_target = b: {
        const os = target.result.os.tag;
        const arch = target.result.cpu.arch;

        break :b switch (os) {
            .macos => switch (arch) {
                .aarch64 => "aarch64-apple-darwin",
                .x86_64 => "x86_64-apple-darwin",
                else => "x86_64-apple-darwin",
            },
            .linux => switch (arch) {
                .aarch64 => "aarch64-unknown-linux-gnu",
                .x86_64 => "x86_64-unknown-linux-gnu",
                else => "x86_64-unknown-linux-gnu",
            },
            .windows => "x86_64-pc-windows-msvc",
            else => "x86_64-unknown-linux-gnu",
        };
    };

    // Dependencies
    const primitives_dep = b.dependency("voltaire", .{ .target = target, .optimize = optimize });

    // Use Rust build step for Guillotine-specific libraries
    const rust_build_step = lib_build.FoundryLib.createRustBuildStep(b, rust_target, optimize);
    const bn254_lib = lib_build.Bn254Lib.createBn254Library(b, target, optimize, .{ .enable_tracy = false }, rust_build_step, rust_target);
    const foundry_lib = lib_build.FoundryLib.createFoundryLibrary(b, target, optimize, rust_build_step, rust_target);

    // Install Guillotine-specific libraries
    if (bn254_lib) |bn254| b.installArtifact(bn254);

    // Modules
    const modules = Modules.createModules(b, target, optimize, options_mod, primitives_dep, bn254_lib, foundry_lib);
    // Only strip compilation root modules — setting .strip on a shared imported
    // module (like evm_mod) when a root module leaves .strip unset triggers a
    // Zig 0.17.1 SEGV on Linux.
    if (strip_debug) |strip| {
        modules.exe_mod.strip = strip;
    }
    const encoder = @import("lib/nitro-brotli/build.zig").module(b, target, optimize);
    modules.evm_mod.addImport("nitro_brotli", encoder);
    modules.lib_mod.addImport("nitro_brotli", encoder);
    if (llvm_link) |link| link.apply(modules.evm_mod);

    // Test configuration options
    const test_filters = b.option([]const []const u8, "test-filter", "Filter tests by pattern (repeatable; applies to all test types)") orelse &.{};
    const test_verbose = b.option(bool, "test-verbose", "Print every EEST state-test failure (state-tests)") orelse false;

    // Importing an external module's functions does not run its inline tests.
    // Keep the synchronized ModExp implementation's arithmetic and precompile
    // regressions reachable from this repository's validation surface.
    const modexp_tests_step = b.step("test-modexp", "Run vendored ModExp arithmetic and precompile tests");
    for ([_][]const u8{ "crypto", "precompiles" }) |area| {
        const is_crypto = std.mem.eql(u8, area, "crypto");
        const modexp_test = b.addTest(.{
            .name = b.fmt("modexp-{s}", .{area}),
            .root_module = if (is_crypto) modules.crypto_mod else b.createModule(.{
                .root_source_file = b.path(b.fmt("lib/voltaire/src/{s}/modexp.zig", .{area})),
                .target = target,
                .optimize = optimize,
                .strip = strip_debug,
            }),
            .use_llvm = true,
        });
        if (!is_crypto) {
            modexp_test.root_module.addImport("voltaire", modules.primitives_mod);
            modexp_test.root_module.addImport("crypto", modules.crypto_mod);
        }
        modexp_test.root_module.link_libc = true;
        if (test_filters.len > 0) modexp_test.filters = test_filters;
        modexp_tests_step.dependOn(&b.addRunArtifact(modexp_test).step);
    }

    // Executables. The `guillotine` CLI (src/cli) imports the EVM by name and takes
    // its version from build.zig.zon, so `guillotine --version` cannot drift from it.
    const cli_options = b.addOptions();
    cli_options.addOption([]const u8, "version", @import("build.zig.zon").version);
    const cli_options_mod = cli_options.createModule();
    modules.exe_mod.addImport("evm", modules.evm_mod);
    modules.exe_mod.addImport("cli_options", cli_options_mod);
    modules.exe_mod.link_libc = true;
    if (target.result.os.tag == .linux) modules.exe_mod.linkSystemLibrary("unwind", .{});
    const guillotine_exe = GuillotineExe.createExecutable(b, modules.exe_mod);
    _ = GuillotineExe.createRunStep(b, guillotine_exe);

    // Shared library for FFI bindings. Release packaging passes -Dstrip=true:
    // DWARF is about 80% of a ReleaseFast libguillotine_ffi.
    const shared_lib_mod = b.createModule(.{
        .root_source_file = b.path("src/evm_c_api.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip_debug,
    });
    shared_lib_mod.addImport("evm", modules.evm_mod);
    shared_lib_mod.addImport("voltaire", modules.primitives_mod);
    shared_lib_mod.addImport("crypto", modules.crypto_mod);
    shared_lib_mod.addImport("precompiles", modules.precompiles_mod);
    shared_lib_mod.addImport("build_options", options_mod);
    // The C ABI reaches the chain and Layer 2 hosts through their package modules. Importing those
    // files by path put them in two modules of every binary that also imports `chains` or `layer2`.
    shared_lib_mod.addImport("chains", modules.chains_mod);
    shared_lib_mod.addImport("layer2", modules.layer2_mod);
    if (llvm_link) |link| link.apply(shared_lib_mod);

    const shared_lib = b.addLibrary(.{
        .name = "guillotine_ffi",
        .linkage = .dynamic,
        .root_module = shared_lib_mod,
        // Force LLVM backend: native Zig backend on Linux x86 doesn't support tail calls yet
        .use_llvm = true,
    });
    if (bn254_lib) |bn254| shared_lib.root_module.linkLibrary(bn254);
    shared_lib.root_module.link_libc = true;
    if (target.result.os.tag == .linux) shared_lib.root_module.linkSystemLibrary("unwind", .{});
    // Export all symbols for Linux to ensure BLS symbols are available
    shared_lib.rdynamic = true;
    b.installArtifact(shared_lib);

    const shared_lib_step = b.step("shared", "Build shared library for FFI");
    shared_lib_step.dependOn(&b.addInstallArtifact(shared_lib, .{}).step);

    // Also create a static library for Rust FFI
    const static_lib = b.addLibrary(.{
        .name = "guillotine_ffi_static",
        .linkage = .static,
        .root_module = shared_lib_mod,
        // Force LLVM backend: native Zig backend on Linux x86 doesn't support tail calls yet
        .use_llvm = true,
    });
    if (bn254_lib) |bn254| static_lib.root_module.linkLibrary(bn254);
    static_lib.root_module.link_libc = true;
    if (target.result.os.tag == .linux) static_lib.root_module.linkSystemLibrary("unwind", .{});
    b.installArtifact(static_lib);

    const static_lib_step = b.step("static", "Build static library for FFI");
    static_lib_step.dependOn(&b.addInstallArtifact(static_lib, .{}).step);

    const bundle_step = b.step("bundle-static", "Build a self-contained C FFI static archive (macOS/Linux)");
    if (target.result.os.tag == .macos or target.result.os.tag == .linux) {
        // Flatten exact dependency outputs; never select archives by searching a cache.
        const bundle = b.addSystemCommand(&.{"bash"});
        bundle.addFileArg(b.path("scripts/bundle-static-lib.sh"));
        const bundled = bundle.addOutputFileArg("libguillotine_ffi_bundle.a");
        bundle.addFileArg(static_lib.getEmittedBin());
        bundle.addFileArg(primitives_dep.artifact("blst").getEmittedBin());
        bundle.addFileArg(primitives_dep.artifact("c-kzg-4844").getEmittedBin());
        // Voltaire installs static and dynamic artifacts with the same name.
        for (primitives_dep.builder.install_tls.step.dependencies.items) |step| {
            const install = step.cast(std.Build.Step.InstallArtifact) orelse continue;
            const artifact = install.artifact;
            if (!std.mem.eql(u8, artifact.name, "primitives_c") or artifact.linkage != .static) continue;
            for (artifact.root_module.link_objects.items) |object| {
                switch (object) {
                    .static_path => |path| bundle.addFileArg(path),
                    else => {},
                }
            }
        }
        bundle_step.dependOn(&b.addInstallFileWithDir(bundled, .lib, "libguillotine_ffi_bundle.a").step);
    } else {
        bundle_step.dependOn(&b.addFail("bundle-static requires macOS or Linux").step);
    }

    // EVMC ABI v12 shared library (`libguillotine_evmc`) for drop-in client integration
    // (Erigon, Nethermind, Silkworm, Besu, evmc-vmtester).
    const evmc_mod = b.createModule(.{
        .root_source_file = b.path("src/evmc_c_api.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip_debug,
    });
    evmc_mod.addImport("evm", modules.evm_mod);
    evmc_mod.addImport("voltaire", modules.primitives_mod);
    evmc_mod.addImport("crypto", modules.crypto_mod);
    evmc_mod.addImport("build_options", options_mod);
    if (llvm_link) |link| link.apply(evmc_mod);

    const evmc_lib = b.addLibrary(.{
        .name = "guillotine_evmc",
        .linkage = .dynamic,
        .root_module = evmc_mod,
        .use_llvm = true,
    });
    if (bn254_lib) |bn254| evmc_lib.root_module.linkLibrary(bn254);
    evmc_lib.root_module.link_libc = true;
    if (target.result.os.tag == .linux) evmc_lib.root_module.linkSystemLibrary("unwind", .{});
    evmc_lib.rdynamic = true;
    const evmc_step = b.step("evmc", "Build EVMC ABI v12 shared library (libguillotine_evmc)");
    evmc_step.dependOn(&b.addInstallArtifact(evmc_lib, .{}).step);

    const evmc_test_mod = b.createModule(.{
        .root_source_file = b.path("test/evmc_test.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip_debug,
    });
    evmc_test_mod.addImport("evmc_c_api", evmc_mod);
    evmc_test_mod.addImport("evm", modules.evm_mod);
    evmc_test_mod.addImport("voltaire", modules.primitives_mod);
    evmc_test_mod.link_libc = true;
    if (bn254_lib) |bn254| evmc_test_mod.linkLibrary(bn254);
    if (target.result.os.tag == .linux) evmc_test_mod.linkSystemLibrary("unwind", .{});
    const evmc_tests = b.addTest(.{
        .name = "evmc-tests",
        .root_module = evmc_test_mod,
        .use_llvm = true,
    });
    if (test_filters.len > 0) evmc_tests.filters = test_filters;
    const evmc_test_step = b.step("test-evmc", "Run EVMC ABI v12 integration tests");
    evmc_test_step.dependOn(&b.addRunArtifact(evmc_tests).step);

    // Zero-node-gyp Node-API (N-API v8) native addon (`zig-out/lib/guillotine.node`)
    // for Node.js >=20, Bun >=1.1, and Deno.
    const napi_mod = b.createModule(.{
        .root_source_file = b.path("src/evm_c_api.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip_debug,
    });
    napi_mod.addImport("evm", modules.evm_mod);
    napi_mod.addImport("voltaire", modules.primitives_mod);
    napi_mod.addImport("crypto", modules.crypto_mod);
    napi_mod.addImport("build_options", options_mod);
    napi_mod.addImport("chains", modules.chains_mod);
    napi_mod.addImport("layer2", modules.layer2_mod);
    if (llvm_link) |link| link.apply(napi_mod);
    napi_mod.addIncludePath(b.path("sdks/c/include"));
    napi_mod.addIncludePath(b.path("sdks/typescript/native"));
    napi_mod.addCSourceFile(.{
        .file = b.path("sdks/typescript/native/guillotine_napi.c"),
        .flags = &.{ "-std=c99", "-Wall", "-Wextra" },
    });
    const napi_lib = b.addLibrary(.{
        .name = "guillotine_napi",
        .linkage = .dynamic,
        .root_module = napi_mod,
        .use_llvm = true,
    });
    napi_lib.linker_allow_shlib_undefined = true;
    if (bn254_lib) |bn254| napi_lib.root_module.linkLibrary(bn254);
    napi_lib.root_module.link_libc = true;
    if (target.result.os.tag == .linux) napi_lib.root_module.linkSystemLibrary("unwind", .{});
    const install_napi = b.addInstallFileWithDir(napi_lib.getEmittedBin(), .lib, "guillotine.node");
    const napi_step = b.step("napi", "Build Node-API native addon (zig-out/lib/guillotine.node)");
    napi_step.dependOn(&install_napi.step);

    // Unit tests from src/root.zig (same imports as evm_mod; dedicated root
    // module so -Dstrip applies only to the test root, never shared evm_mod).
    const unit_tests_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip_debug,
    });
    unit_tests_mod.addImport("nitro_brotli", encoder);
    unit_tests_mod.addImport("voltaire", modules.primitives_mod);
    unit_tests_mod.addImport("crypto", modules.crypto_mod);
    unit_tests_mod.addImport("precompiles", modules.precompiles_mod);
    unit_tests_mod.addImport("build_options", options_mod);
    if (llvm_link) |link| link.apply(unit_tests_mod);
    if (bn254_lib) |bn254| {
        unit_tests_mod.linkLibrary(bn254);
        unit_tests_mod.addIncludePath(b.path("lib/ark"));
    }
    const unit_tests = b.addTest(.{
        .name = "unit-tests",
        .root_module = unit_tests_mod,
        // Force LLVM backend: native Zig backend on Linux x86 doesn't support tail calls yet
        .use_llvm = true,
    });
    if (test_filters.len > 0) {
        unit_tests.filters = test_filters;
    }
    const run_unit_tests = b.addRunArtifact(unit_tests);
    const unit_test_step = b.step("test-unit", "Run unit tests from src/**/*.zig");
    unit_test_step.dependOn(&run_unit_tests.step);

    // src files that are not part of the `evm` module run their inline tests from
    // their own roots: the bytecode C API (compiled into the FFI libraries, imports
    // `evm` by name), the `layer2` package root, and the `provider` module.
    const bytecode_c_tests = b.addTest(.{
        .name = "bytecode-c-api-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/bytecode/bytecode_c.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip_debug,
        }),
        .use_llvm = true,
    });
    bytecode_c_tests.root_module.addImport("evm", modules.evm_mod);
    const layer2_package_tests = b.addTest(.{
        .name = "layer2-package-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/layer2_package.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip_debug,
        }),
        .use_llvm = true,
    });
    layer2_package_tests.root_module.addImport("evm", modules.evm_mod);
    layer2_package_tests.root_module.addImport("voltaire", modules.primitives_mod);
    const provider_tests = b.addTest(.{
        .name = "provider-tests",
        .root_module = modules.provider_mod,
        .use_llvm = true,
    });
    for ([_]*std.Build.Step.Compile{ bytecode_c_tests, layer2_package_tests }) |tests| {
        if (bn254_lib) |bn254| tests.root_module.linkLibrary(bn254);
        tests.root_module.link_libc = true;
        if (target.result.os.tag == .linux) tests.root_module.linkSystemLibrary("unwind", .{});
    }
    for ([_]*std.Build.Step.Compile{ bytecode_c_tests, layer2_package_tests, provider_tests }) |tests| {
        if (test_filters.len > 0) tests.filters = test_filters;
        unit_test_step.dependOn(&b.addRunArtifact(tests).step);
    }

    // Inline tests of the FFI sources. Those files import the `evm` module by name, so
    // src/root.zig cannot import them; they get their own test artifact instead.
    const c_abi_test_mod = b.createModule(.{
        .root_source_file = b.path("src/root_c.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip_debug,
    });
    c_abi_test_mod.addImport("evm", modules.evm_mod);
    c_abi_test_mod.addImport("voltaire", modules.primitives_mod);
    c_abi_test_mod.addImport("crypto", modules.crypto_mod);
    c_abi_test_mod.addImport("precompiles", modules.precompiles_mod);
    c_abi_test_mod.addImport("build_options", options_mod);
    c_abi_test_mod.addImport("chains", modules.chains_mod);
    c_abi_test_mod.addImport("layer2", modules.layer2_mod);
    if (llvm_link) |link| link.apply(c_abi_test_mod);
    c_abi_test_mod.link_libc = true;
    if (bn254_lib) |bn254| c_abi_test_mod.linkLibrary(bn254);
    if (target.result.os.tag == .linux) c_abi_test_mod.linkSystemLibrary("unwind", .{});
    const c_abi_unit_tests = b.addTest(.{
        .name = "c-abi-unit-tests",
        .root_module = c_abi_test_mod,
        // Force LLVM backend: native Zig backend on Linux x86 doesn't support tail calls yet
        .use_llvm = true,
    });
    if (test_filters.len > 0) c_abi_unit_tests.filters = test_filters;
    unit_test_step.dependOn(&b.addRunArtifact(c_abi_unit_tests).step);

    // Inline tests of the `guillotine` CLI (src/cli), which imports `evm` by name.
    const cli_test_mod = b.createModule(.{
        .root_source_file = b.path("src/cli/root.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip_debug,
    });
    cli_test_mod.addImport("evm", modules.evm_mod);
    cli_test_mod.addImport("cli_options", cli_options_mod);
    cli_test_mod.link_libc = true;
    if (bn254_lib) |bn254| cli_test_mod.linkLibrary(bn254);
    if (target.result.os.tag == .linux) cli_test_mod.linkSystemLibrary("unwind", .{});
    const cli_unit_tests = b.addTest(.{
        .name = "cli-unit-tests",
        .root_module = cli_test_mod,
        // Force LLVM backend: native Zig backend on Linux x86 doesn't support tail calls yet
        .use_llvm = true,
    });
    if (test_filters.len > 0) cli_unit_tests.filters = test_filters;
    const run_cli_unit_tests = b.addRunArtifact(cli_unit_tests);
    unit_test_step.dependOn(&run_cli_unit_tests.step);
    const cli_test_step = b.step("test-cli", "Run the guillotine CLI and MCP server tests (src/cli)");
    cli_test_step.dependOn(&run_cli_unit_tests.step);

    // Inline tests of the EVMC sources (evmc_c_api.zig, evmc_host_db.zig, evmc_types.zig).
    // They run with the EVMC integration tests because compiling the EVMC module is slow.
    const evmc_unit_tests = b.addTest(.{
        .name = "evmc-unit-tests",
        .root_module = evmc_mod,
        // Force LLVM backend: native Zig backend on Linux x86 doesn't support tail calls yet
        .use_llvm = true,
    });
    if (test_filters.len > 0) evmc_unit_tests.filters = test_filters;
    evmc_test_step.dependOn(&b.addRunArtifact(evmc_unit_tests).step);

    // Library tests from lib/root.zig
    const lib_tests = b.addTest(.{
        .name = "lib-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("lib/root.zig"),
            .target = target,
            .optimize = optimize,
        }),
        // Force LLVM backend: native Zig backend on Linux x86 doesn't support tail calls yet
        .use_llvm = true,
    });
    if (foundry_lib) |foundry| {
        lib_tests.root_module.linkLibrary(foundry);
        lib_tests.root_module.addIncludePath(b.path("lib/foundry-compilers"));
    }
    if (bn254_lib) |bn254| lib_tests.root_module.linkLibrary(bn254);
    lib_tests.root_module.link_libc = true;
    if (test_filters.len > 0) {
        lib_tests.filters = test_filters;
    }
    const run_lib_tests = b.addRunArtifact(lib_tests);
    const lib_test_step = b.step("test-lib", "Run library tests from lib/**/*.zig");
    lib_test_step.dependOn(&run_lib_tests.step);

    // Integration tests from test/root.zig
    // The ordinary integration gate includes the opcode tests. CI runs those in
    // their own jobs so its integration binary can fit on a hosted runner.
    const separate_opcodes = b.option(bool, "separate-opcode-tests", "Run the integration suite with opcode tests supplied by a separate test-opcodes gate") orelse false;
    const integration_tests = b.addTest(.{
        .name = "integration-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path(if (separate_opcodes) "test/integration.zig" else "test/root.zig"),
            .strip = strip_debug orelse if (separate_opcodes and target.result.os.tag == .linux) true else null,
            .target = target,
            .optimize = optimize,
        }),
        // Force LLVM backend: native Zig backend on Linux x86 doesn't support tail calls yet
        .use_llvm = true,
    });
    integration_tests.root_module.addImport("evm", modules.evm_mod);
    integration_tests.root_module.addImport("voltaire", modules.primitives_mod);
    integration_tests.root_module.addImport("crypto", modules.crypto_mod);
    integration_tests.root_module.addImport("compilers", modules.compilers_mod);
    integration_tests.root_module.addImport("provider", modules.provider_mod);
    integration_tests.root_module.addImport("trie", modules.trie_mod);
    integration_tests.root_module.addImport("Guillotine_lib", modules.lib_mod);
    integration_tests.root_module.addImport("build_options", options_mod);
    // The C ABI tests under test/c_api call the exported symbols of the FFI module.
    integration_tests.root_module.addImport("evm_c_api", shared_lib_mod);
    if (bn254_lib) |bn254| integration_tests.root_module.linkLibrary(bn254);
    integration_tests.root_module.link_libc = true;
    if (test_filters.len > 0) {
        integration_tests.filters = test_filters;
    }
    const run_integration_tests = b.addRunArtifact(integration_tests);
    const integration_test_step = b.step("test-integration", "Run integration tests from test/**/*.zig");
    integration_test_step.dependOn(&run_integration_tests.step);

    // Fixture tests - test all Solidity fixtures with both EVMs
    const fixture_tests = b.addTest(.{
        .name = "fixture-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/fixtures.zig"),
            .target = target,
            .optimize = optimize,
        }),
        .use_llvm = true,
    });
    fixture_tests.root_module.addImport("evm", modules.evm_mod);
    fixture_tests.root_module.addImport("voltaire", modules.primitives_mod);
    if (bn254_lib) |bn254| fixture_tests.root_module.linkLibrary(bn254);
    if (foundry_lib) |foundry| {
        fixture_tests.root_module.linkLibrary(foundry);
        fixture_tests.root_module.addIncludePath(b.path("lib/foundry-compilers"));
    }
    fixture_tests.root_module.link_libc = true;
    if (test_filters.len > 0) {
        fixture_tests.filters = test_filters;
    }
    const run_fixture_tests = b.addRunArtifact(fixture_tests);
    const fixture_test_step = b.step("test-fixtures", "Run fixture tests comparing MainEvm and MinimalEvm");
    fixture_test_step.dependOn(&run_fixture_tests.step);

    // `test` runs every suite that is self-contained in this repository; see the
    // end of this function. `specs` and `state-tests` need fetched fixtures.
    const test_step = b.step("test", "Run unit, opcode, integration, layer 2, precompile, fusion, ModExp, fuzz and JIT tests");

    // Native JIT (src/jit): depends only on std. Three suites: the inline unit
    // tests, the execution tests (emitted AArch64 code runs in a simulator on
    // every host and natively on AArch64), and the differential tests against
    // Frame and MinimalEvm.
    const jit_tests = b.addTest(.{
        .name = "jit-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/jit/root.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip_debug,
        }),
        .use_llvm = true,
    });
    jit_tests.root_module.addImport("build_options", options_mod);
    if (llvm_link) |link| link.apply(jit_tests.root_module);
    if (test_filters.len > 0) jit_tests.filters = test_filters;
    const jit_test_step = b.step("test-jit", "Run native JIT tests (src/jit, test/jit)");
    jit_test_step.dependOn(&b.addRunArtifact(jit_tests).step);

    const jit_mod = b.createModule(.{
        .root_source_file = b.path("src/jit/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    jit_mod.addImport("build_options", options_mod);
    if (llvm_link) |link| link.apply(jit_mod);
    const jit_exec_tests = b.addTest(.{
        .name = "jit-exec-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/jit/root.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip_debug,
        }),
        .use_llvm = true,
    });
    jit_exec_tests.root_module.addImport("jit", jit_mod);
    if (test_filters.len > 0) jit_exec_tests.filters = test_filters;
    jit_test_step.dependOn(&b.addRunArtifact(jit_exec_tests).step);

    const jit_differential_tests = b.addTest(.{
        .name = "jit-differential-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/jit/differential_root.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip_debug,
        }),
        .use_llvm = true,
    });
    jit_differential_tests.root_module.addImport("jit", jit_mod);
    jit_differential_tests.root_module.addImport("evm", modules.evm_mod);
    jit_differential_tests.root_module.addImport("voltaire", modules.primitives_mod);
    if (bn254_lib) |bn254| jit_differential_tests.root_module.linkLibrary(bn254);
    jit_differential_tests.root_module.link_libc = true;
    if (target.result.os.tag == .linux) jit_differential_tests.root_module.linkSystemLibrary("unwind", .{});
    if (test_filters.len > 0) jit_differential_tests.filters = test_filters;
    jit_test_step.dependOn(&b.addRunArtifact(jit_differential_tests).step);

    const jit_bogota_tests = b.addTest(.{
        .name = "jit-bogota-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/jit/bogota_test.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip_debug,
        }),
        .use_llvm = true,
    });
    jit_bogota_tests.root_module.addImport("evm", modules.evm_mod);
    jit_bogota_tests.root_module.addImport("voltaire", modules.primitives_mod);
    if (bn254_lib) |bn254| jit_bogota_tests.root_module.linkLibrary(bn254);
    jit_bogota_tests.root_module.link_libc = true;
    if (target.result.os.tag == .linux) jit_bogota_tests.root_module.linkSystemLibrary("unwind", .{});
    if (test_filters.len > 0) jit_bogota_tests.filters = test_filters;
    jit_test_step.dependOn(&b.addRunArtifact(jit_bogota_tests).step);

    // JIT compile-side benchmark (emitted size, compile time, peak temporary
    // allocation, cache lookup). Portable: it never executes the emitted code.
    // Default to ReleaseFast when the caller omits -Doptimize (one-off debug
    // runs can still pass -Doptimize=ReleaseSafe or inspect test-jit).
    const jit_bench_opt: std.builtin.OptimizeMode = if (optimize == .debug) .fast else optimize;
    const jit_bench_mod = if (jit_bench_opt == optimize) jit_mod else blk: {
        const mod = b.createModule(.{
            .root_source_file = b.path("src/jit/root.zig"),
            .target = target,
            .optimize = jit_bench_opt,
        });
        mod.addImport("build_options", options_mod);
        if (llvm_link) |link| link.apply(mod);
        break :blk mod;
    };
    const jit_bench = b.addExecutable(.{
        .name = "guillotine-jit-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/jit/bench.zig"),
            .target = target,
            .optimize = jit_bench_opt,
        }),
        .use_llvm = true,
    });
    jit_bench.root_module.addImport("jit", jit_bench_mod);
    const jit_bench_step = b.step("bench-jit", "Run the JIT compile-side benchmark (ReleaseFast by default)");
    const jit_bench_run = b.addRunArtifact(jit_bench);
    // `zig build bench-jit -- --code-hex <file> --seconds 5` times one real contract.
    jit_bench_run.addPassthruArgs();
    jit_bench_step.dependOn(&jit_bench_run.step);
    // Installs `zig-out/bin/guillotine-jit-bench` for `scripts/jit-ab.py compile`.
    const jit_bench_build = b.step("bench-jit-build", "Build the JIT compile-side benchmark without running it");
    jit_bench_build.dependOn(&b.addInstallArtifact(jit_bench, .{}).step);
    const jit_bench_tests = b.addTest(.{
        .name = "jit-bench-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/jit/bench.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip_debug,
        }),
        .use_llvm = true,
    });
    jit_bench_tests.root_module.addImport("jit", jit_mod);
    if (test_filters.len > 0) jit_bench_tests.filters = test_filters;
    jit_test_step.dependOn(&b.addRunArtifact(jit_bench_tests).step);

    // ERC20 deployment gas issue test
    const erc20_gas_test = b.addTest(.{
        .name = "test-erc20-gas",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/erc20_deployment_gas_issue.zig"),
            .target = target,
            .optimize = .debug, // Debug for better logging
        }),
        // Force LLVM backend: native Zig backend on Linux x86 doesn't support tail calls yet
        .use_llvm = true,
    });
    erc20_gas_test.root_module.addImport("evm", modules.evm_mod);
    erc20_gas_test.root_module.addImport("voltaire", modules.primitives_mod);
    erc20_gas_test.root_module.addImport("crypto", modules.crypto_mod);
    erc20_gas_test.root_module.addImport("build_options", options_mod);
    erc20_gas_test.root_module.addImport("log", b.createModule(.{
        .root_source_file = b.path("src/log.zig"),
        .target = target,
        .optimize = .debug,
    }));
    if (bn254_lib) |bn254| erc20_gas_test.root_module.linkLibrary(bn254);
    erc20_gas_test.root_module.link_libc = true;

    const run_erc20_gas_test = b.addRunArtifact(erc20_gas_test);
    const erc20_gas_test_step = b.step("test-erc20-gas", "Test ERC20 deployment gas issue");
    erc20_gas_test_step.dependOn(&run_erc20_gas_test.step);

    // Jump table issue test
    const jump_table_test = b.addTest(.{
        .name = "test-jump-table",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/jump_table_issue.zig"),
            .target = target,
            .optimize = .debug,
        }),
        // Force LLVM backend: native Zig backend on Linux x86 doesn't support tail calls yet
        .use_llvm = true,
    });
    jump_table_test.root_module.addImport("evm", modules.evm_mod);
    jump_table_test.root_module.addImport("voltaire", modules.primitives_mod);
    jump_table_test.root_module.addImport("crypto", modules.crypto_mod);
    jump_table_test.root_module.addImport("build_options", options_mod);
    jump_table_test.root_module.addImport("log", b.createModule(.{
        .root_source_file = b.path("src/log.zig"),
        .target = target,
        .optimize = .debug,
    }));
    if (bn254_lib) |bn254| jump_table_test.root_module.linkLibrary(bn254);
    jump_table_test.root_module.link_libc = true;

    const run_jump_table_test = b.addRunArtifact(jump_table_test);
    const jump_table_test_step = b.step("test-jump-table", "Test jump table JUMPDEST recognition");
    jump_table_test_step.dependOn(&run_jump_table_test.step);

    // ERC20 deployment issue test
    const erc20_deployment_test = b.addTest(.{
        .name = "test-erc20-deployment",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/evm/erc20_deployment_issue.zig"),
            .target = target,
            .optimize = .debug,
        }),
        // Force LLVM backend: native Zig backend on Linux x86 doesn't support tail calls yet
        .use_llvm = true,
    });
    erc20_deployment_test.root_module.addImport("evm", modules.evm_mod);
    erc20_deployment_test.root_module.addImport("voltaire", modules.primitives_mod);
    erc20_deployment_test.root_module.addImport("crypto", modules.crypto_mod);
    erc20_deployment_test.root_module.addImport("build_options", options_mod);
    erc20_deployment_test.root_module.addImport("log", b.createModule(.{
        .root_source_file = b.path("src/log.zig"),
        .target = target,
        .optimize = .debug,
    }));

    // Using MinimalEvm for differential testing (REVM removed)

    if (bn254_lib) |bn254| erc20_deployment_test.root_module.linkLibrary(bn254);
    erc20_deployment_test.root_module.link_libc = true;

    const run_erc20_deployment_test = b.addRunArtifact(erc20_deployment_test);
    const erc20_deployment_test_step = b.step("test-erc20-deployment", "Test ERC20 deployment issue");
    erc20_deployment_test_step.dependOn(&run_erc20_deployment_test.step);

    // Fixtures comprehensive differential test
    const fixtures_differential_test = b.addTest(.{
        .name = "fixtures-differential-test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/differential/fixtures_comprehensive_differential_test.zig"),
            .target = target,
            .optimize = .debug,
        }),
        // Force LLVM backend: native Zig backend on Linux x86 doesn't support tail calls yet
        .use_llvm = true,
    });
    fixtures_differential_test.root_module.addImport("evm", modules.evm_mod);
    fixtures_differential_test.root_module.addImport("voltaire", modules.primitives_mod);
    fixtures_differential_test.root_module.addImport("crypto", modules.crypto_mod);
    fixtures_differential_test.root_module.addImport("build_options", options_mod);
    fixtures_differential_test.root_module.addImport("log", b.createModule(.{
        .root_source_file = b.path("src/log.zig"),
        .target = target,
        .optimize = .debug,
    }));

    // Using MinimalEvm for differential testing (REVM removed)

    if (bn254_lib) |bn254| fixtures_differential_test.root_module.linkLibrary(bn254);
    fixtures_differential_test.root_module.link_libc = true;

    const run_fixtures_differential_test = b.addRunArtifact(fixtures_differential_test);
    const fixtures_differential_test_step = b.step("test-fixtures-differential", "Run differential tests for benchmark fixtures (ERC20, etc.)");
    fixtures_differential_test_step.dependOn(&run_fixtures_differential_test.step);

    // Development test for quick debugging
    const dev_test = b.addTest(.{
        .name = "dev-test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/dev_test.zig"),
            .target = target,
            .optimize = .debug,
        }),
        // Force LLVM backend: native Zig backend on Linux x86 doesn't support tail calls yet
        .use_llvm = true,
    });
    dev_test.root_module.addImport("evm", modules.evm_mod);
    dev_test.root_module.addImport("voltaire", modules.primitives_mod);
    dev_test.root_module.addImport("crypto", modules.crypto_mod);
    dev_test.root_module.addImport("build_options", options_mod);
    if (bn254_lib) |bn254| dev_test.root_module.linkLibrary(bn254);
    dev_test.root_module.link_libc = true;
    const test_dev = b.step("test-dev", "Run development test for debugging");
    test_dev.dependOn(&b.addRunArtifact(dev_test).step);

    // Per-opcode differential tests discovered in test/evm/opcodes
    // We dynamically scan the directory and add a test target for each file matching *_test.zig
    const opcode_tests_step = b.step("test-opcodes", "Run all per-opcode differential tests");
    // Compile the engine once for the complete gate. Linking a separate copy
    // for every opcode consumes gigabytes of cache and repeats LLVM work.
    const OpcodeSuite = enum { all, core, stack_system, forks, gas, regressions };
    const opcode_suite = b.option(OpcodeSuite, "opcode-suite", "Select a group of opcode tests (default: all)") orelse .all;
    // Run the companion suites once when CI splits the full gate across runners.
    const include_opcode_companions = opcode_suite == .all or opcode_suite == .core;
    if (include_opcode_companions) opcode_tests_step.dependOn(modexp_tests_step);
    const opcode_root = if (opcode_suite == .all)
        "test/evm/opcodes/all_opcodes.zig"
    else
        b.fmt("test/evm/opcodes/suite_{s}.zig", .{@tagName(opcode_suite)});
    const all_opcode_tests = b.addTest(.{
        .name = b.fmt("all-opcodes-{s}", .{@tagName(opcode_suite)}),
        .root_module = b.createModule(.{
            .root_source_file = b.path(opcode_root),
            // Omit DWARF from sharded Linux binaries while retaining Debug checks.
            .strip = strip_debug orelse if (target.result.os.tag == .linux and opcode_suite != .all) true else null,
            .target = target,
            .optimize = optimize,
        }),
        .use_llvm = true,
    });
    if (test_filters.len > 0) all_opcode_tests.filters = test_filters;
    all_opcode_tests.root_module.addImport("evm", modules.evm_mod);
    all_opcode_tests.root_module.addImport("voltaire", modules.primitives_mod);
    all_opcode_tests.root_module.addImport("crypto", modules.crypto_mod);
    all_opcode_tests.root_module.addImport("build_options", options_mod);
    all_opcode_tests.root_module.addImport("log", b.createModule(.{
        .root_source_file = b.path("src/log.zig"),
        .target = target,
        .optimize = optimize,
    }));
    if (bn254_lib) |bn254| all_opcode_tests.root_module.linkLibrary(bn254);
    all_opcode_tests.root_module.link_libc = true;
    if (target.result.os.tag == .linux) all_opcode_tests.root_module.linkSystemLibrary("unwind", .{});
    opcode_tests_step.dependOn(&b.addRunArtifact(all_opcode_tests).step);
    // test/ is not in build.zig.zon .paths, so package consumers have no
    // opcode directory; they get no per-opcode steps instead of a panic.
    const io = b.graph.io;
    if (b.root.openDir(io, "test/evm/opcodes", .{ .iterate = true })) |opened| {
        var op_dir = opened;
        defer op_dir.close(io);
        var it = op_dir.iterate();
        while (it.next(io) catch |err| std.debug.panic("unable to iterate test/evm/opcodes: {s}", .{@errorName(err)})) |entry| {
            if (entry.kind != .file) continue;
            if (!std.mem.endsWith(u8, entry.name, "_test.zig")) continue;

            const file_path = b.fmt("test/evm/opcodes/{s}", .{entry.name});
            const test_name = b.fmt("opcode-{s}", .{entry.name});

            // Extract opcode hex from filename (e.g., "01_test.zig" -> "0x01")
            const opcode_hex = entry.name[0 .. std.mem.indexOf(u8, entry.name, "_") orelse continue];
            const individual_step_name = b.fmt("test-opcodes-0x{s}", .{opcode_hex});
            const individual_step_desc = b.fmt("Test opcode 0x{s}", .{opcode_hex});

            const t = b.addTest(.{
                .name = test_name,
                .root_module = b.createModule(.{
                    .root_source_file = b.path(file_path),
                    .target = target,
                    .optimize = .debug,
                }),
                // Force LLVM backend: native Zig backend on Linux x86 doesn't support tail calls yet
                .use_llvm = true,
            });
            // Apply test filter if specified
            if (test_filters.len > 0) {
                t.filters = test_filters;
            }
            // Inject module dependencies used by the differential harness
            t.root_module.addImport("evm", modules.evm_mod);
            t.root_module.addImport("voltaire", modules.primitives_mod);
            t.root_module.addImport("crypto", modules.crypto_mod);
            t.root_module.addImport("build_options", options_mod);
            t.root_module.addImport("log", b.createModule(.{
                .root_source_file = b.path("src/log.zig"),
                .target = target,
                .optimize = .debug,
            }));

            // Link external libs
            if (bn254_lib) |bn254| t.root_module.linkLibrary(bn254);
            t.root_module.link_libc = true;

            // Using MinimalEvm for differential testing (REVM removed)

            const run_t = b.addRunArtifact(t);

            // Create individual test step for this opcode
            const individual_step = b.step(individual_step_name, individual_step_desc);
            individual_step.dependOn(&run_t.step);
        }
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => std.debug.panic("unable to open test/evm/opcodes: {s}", .{@errorName(err)}),
    }

    // Precompile integration tests with known vectors, including EIP-4844
    // point evaluation against the embedded mainnet KZG trusted setup.
    {
        const precompile_tests = b.addTest(.{
            .name = "precompile-tests",
            .root_module = b.createModule(.{
                .root_source_file = b.path("test/evm/precompiles_test.zig"),
                .target = target,
                .optimize = optimize,
                .strip = strip_debug,
            }),
            .use_llvm = true,
        });
        if (test_filters.len > 0) precompile_tests.filters = test_filters;
        precompile_tests.root_module.addImport("evm", modules.evm_mod);
        precompile_tests.root_module.addImport("voltaire", modules.primitives_mod);
        precompile_tests.root_module.addImport("crypto", modules.crypto_mod);
        if (bn254_lib) |bn254| precompile_tests.root_module.linkLibrary(bn254);
        precompile_tests.root_module.link_libc = true;
        if (target.result.os.tag == .linux) precompile_tests.root_module.linkSystemLibrary("unwind", .{});
        const precompile_tests_step = b.step("test-precompiles", "Run precompile integration tests (SHA256..KZG point evaluation)");
        precompile_tests_step.dependOn(&b.addRunArtifact(precompile_tests).step);
    }

    // ERC20 mint differential test
    {
        const erc20_mint_test = b.addTest(.{
            .name = "erc20_mint_test",
            .root_module = b.createModule(.{
                .root_source_file = b.path("test/evm/erc20_mint_test.zig"),
                .target = target,
                .optimize = optimize,
            }),
            // Force LLVM backend: native Zig backend on Linux x86 doesn't support tail calls yet
            .use_llvm = true,
        });

        // Add all the required dependencies
        erc20_mint_test.root_module.addImport("evm", modules.evm_mod);
        erc20_mint_test.root_module.addImport("voltaire", modules.primitives_mod);
        erc20_mint_test.root_module.addImport("crypto", modules.crypto_mod);

        // Using MinimalEvm for differential testing (REVM removed)

        // Link other required libraries
        if (bn254_lib) |bn254| erc20_mint_test.root_module.linkLibrary(bn254);
        erc20_mint_test.root_module.link_libc = true;

        const run_erc20_mint_test = b.addRunArtifact(erc20_mint_test);

        const erc20_mint_step = b.step("test-erc20-mint", "Run ERC20 mint differential test");
        erc20_mint_step.dependOn(&run_erc20_mint_test.step);
    }

    // ERC20 transfer test
    {
        const erc20_transfer_test = b.addTest(.{
            .name = "erc20_transfer_test",
            .root_module = b.createModule(.{
                .root_source_file = b.path("test/evm/erc20_transfer_test.zig"),
                .target = target,
                .optimize = optimize,
            }),
            // Force LLVM backend: native Zig backend on Linux x86 doesn't support tail calls yet
            .use_llvm = true,
        });

        erc20_transfer_test.root_module.addImport("evm", modules.evm_mod);
        erc20_transfer_test.root_module.addImport("voltaire", modules.primitives_mod);
        erc20_transfer_test.root_module.addImport("crypto", modules.crypto_mod);
        erc20_transfer_test.root_module.addImport("build_options", options_mod);

        // Link required libraries
        if (bn254_lib) |bn254| erc20_transfer_test.root_module.linkLibrary(bn254);
        erc20_transfer_test.root_module.link_libc = true;

        const run_erc20_transfer_test = b.addRunArtifact(erc20_transfer_test);
        const erc20_transfer_step = b.step("test-erc20-transfer", "Run ERC20 transfer test");
        erc20_transfer_step.dependOn(&run_erc20_transfer_test.step);
    }

    // CODECOPY+RETURN test
    {
        const codecopy_test = b.addTest(.{
            .name = "codecopy_return_test",
            .root_module = b.createModule(.{
                .root_source_file = b.path("test/evm/codecopy_return_test.zig"),
                .target = target,
                .optimize = optimize,
            }),
            // Force LLVM backend: native Zig backend on Linux x86 doesn't support tail calls yet
            .use_llvm = true,
        });

        codecopy_test.root_module.addImport("evm", modules.evm_mod);
        codecopy_test.root_module.addImport("voltaire", modules.primitives_mod);
        codecopy_test.root_module.addImport("crypto", modules.crypto_mod);
        codecopy_test.root_module.addImport("build_options", options_mod);

        const run_codecopy_test = b.addRunArtifact(codecopy_test);
        const codecopy_step = b.step("test-codecopy-return", "Test CODECOPY and RETURN opcodes");
        codecopy_step.dependOn(&run_codecopy_test.step);
    }

    // Official execution-spec state fixture smoke test
    {
        const official_state_test = b.addTest(.{
            .name = "official_state_fixtures_smoke",
            .root_module = b.createModule(.{
                .root_source_file = b.path("test/official/state_smoke_test.zig"),
                .target = target,
                .optimize = optimize,
            }),
            // Force LLVM backend: native Zig backend on Linux x86 doesn't support tail calls yet
            .use_llvm = true,
        });

        // Add required imports
        official_state_test.root_module.addImport("evm", modules.evm_mod);
        official_state_test.root_module.addImport("voltaire", modules.primitives_mod);
        official_state_test.root_module.addImport("crypto", modules.crypto_mod);
        official_state_test.root_module.addImport("build_options", options_mod);

        // Link libraries used by EVM
        if (bn254_lib) |bn254| official_state_test.root_module.linkLibrary(bn254);
        official_state_test.root_module.link_libc = true;

        const run_official_state_test = b.addRunArtifact(official_state_test);
        // Non-strict by default to avoid failing on WIP EVM differences
        run_official_state_test.setEnvironmentVariable("OFFICIAL_STRICT", "0");
        const official_state_step = b.step("test-official", "Run execution-spec state fixture smoke test (non-strict)");
        official_state_step.dependOn(&run_official_state_test.step);

        // Strict mode (will compare post-state and likely fail until parity improves)
        const run_official_state_test_strict = b.addRunArtifact(official_state_test);
        run_official_state_test_strict.setEnvironmentVariable("OFFICIAL_STRICT", "1");
        const official_state_strict_step = b.step("test-official-strict", "Run execution-spec state fixture smoke test (strict)");
        official_state_strict_step.dependOn(&run_official_state_test_strict.step);
    }

    // Official execution-spec blockchain fixture smoke test
    {
        const official_chain_test = b.addTest(.{
            .name = "official_blockchain_fixtures_smoke",
            .root_module = b.createModule(.{
                .root_source_file = b.path("test/official/blockchain_smoke_test.zig"),
                .target = target,
                .optimize = optimize,
            }),
            // Force LLVM backend: native Zig backend on Linux x86 doesn't support tail calls yet
            .use_llvm = true,
        });

        official_chain_test.root_module.addImport("evm", modules.evm_mod);
        official_chain_test.root_module.addImport("voltaire", modules.primitives_mod);
        official_chain_test.root_module.addImport("crypto", modules.crypto_mod);
        official_chain_test.root_module.addImport("build_options", options_mod);

        if (bn254_lib) |bn254| official_chain_test.root_module.linkLibrary(bn254);
        official_chain_test.root_module.link_libc = true;

        const run_official_chain_test = b.addRunArtifact(official_chain_test);
        run_official_chain_test.setEnvironmentVariable("OFFICIAL_STRICT", "0");
        const official_chain_step = b.step("test-official-blockchain", "Run execution-spec blockchain fixture smoke test (non-strict)");
        official_chain_step.dependOn(&run_official_chain_test.step);

        const run_official_chain_test_strict = b.addRunArtifact(official_chain_test);
        run_official_chain_test_strict.setEnvironmentVariable("OFFICIAL_STRICT", "1");
        const official_chain_strict_step = b.step("test-official-blockchain-strict", "Run execution-spec blockchain fixture smoke test (strict)");
        official_chain_strict_step.dependOn(&run_official_chain_test_strict.step);
    }

    // Zig specs runner (new default)
    const specs_test = b.addTest(.{
        .name = "ethereum-specs-test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("specs/cases/root.zig"),
            .target = target,
            .optimize = .debug,
        }),
        // Force LLVM backend: native Zig backend on Linux x86 doesn't support tail calls yet
        .use_llvm = true,
    });
    specs_test.root_module.addImport("evm", modules.evm_mod);
    specs_test.root_module.addImport("voltaire", modules.primitives_mod);
    specs_test.root_module.addImport("crypto", modules.crypto_mod);
    specs_test.root_module.addImport("build_options", options_mod);
    const runner_module = b.createModule(.{
        .root_source_file = b.path("specs/runner.zig"),
    });
    runner_module.addImport("evm", modules.evm_mod);
    runner_module.addImport("voltaire", modules.primitives_mod);
    specs_test.root_module.addImport("runner", runner_module);
    if (bn254_lib) |bn254| specs_test.root_module.linkLibrary(bn254);
    specs_test.root_module.link_libc = true;

    // Apply test filter if specified
    if (test_filters.len > 0) {
        specs_test.filters = test_filters;
    }

    const run_specs_test = b.addRunArtifact(specs_test);

    // Set MAX_SPEC_FILES environment variable
    const spec_max_files = b.option([]const u8, "spec-max-files", "Maximum number of spec files to run (default: all)");
    if (spec_max_files) |max_files| {
        run_specs_test.setEnvironmentVariable("MAX_SPEC_FILES", max_files);
    } else {
        run_specs_test.setEnvironmentVariable("MAX_SPEC_FILES", "999999"); // Run all test files
    }

    // Set SKIP_SPEC_FILES environment variable to skip the first N files
    const spec_skip_files = b.option([]const u8, "spec-skip-files", "Number of spec files to skip from the beginning");
    if (spec_skip_files) |skip_files| {
        run_specs_test.setEnvironmentVariable("SKIP_SPEC_FILES", skip_files);
    }

    const specs_step = b.step("specs", "Run Ethereum execution spec tests (Zig version) - use -Dspec-max-files=N to limit, -Dtest-filter=pattern to filter");
    specs_step.dependOn(&run_specs_test.step);

    // Official pre-filled EEST state tests runner (Frontier through Osaka)
    const eest_mod = b.createModule(.{
        .root_source_file = b.path("specs/eest_runner.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip_debug,
    });
    // The runner instantiates `evm.Evm(.{...})` without `enable_fusion`. With
    // -Devm-enable-fusion=false it sees specs/evm_fusion_off.zig instead, whose
    // `Evm` forces fusion off, so one runner covers both dispatch modes.
    const evm_fusion_off_mod = b.createModule(.{
        .root_source_file = b.path("specs/evm_fusion_off.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip_debug,
    });
    evm_fusion_off_mod.addImport("evm_base", modules.evm_mod);
    const eest_options = b.addOptions();
    eest_options.addOption(bool, "enable_jit", enable_jit_specs);
    eest_mod.addImport("evm", if (enable_fusion) modules.evm_mod else evm_fusion_off_mod);
    eest_mod.addImport("crypto", modules.crypto_mod);
    eest_mod.addImport("eest_options", eest_options.createModule());
    const evm_fusion_off_tests = b.addTest(.{
        .name = "evm-fusion-off",
        .root_module = evm_fusion_off_mod,
        .use_llvm = true,
    });
    if (test_filters.len > 0) evm_fusion_off_tests.filters = test_filters;
    if (bn254_lib) |bn254| evm_fusion_off_tests.root_module.linkLibrary(bn254);
    evm_fusion_off_tests.root_module.link_libc = true;
    if (target.result.os.tag == .linux) evm_fusion_off_tests.root_module.linkSystemLibrary("unwind", .{});
    if (include_opcode_companions) opcode_tests_step.dependOn(&b.addRunArtifact(evm_fusion_off_tests).step);
    const eest_exe = b.addExecutable(.{
        .name = "eest-runner",
        .root_module = eest_mod,
        .use_llvm = true,
    });
    if (bn254_lib) |bn254| eest_exe.root_module.linkLibrary(bn254);
    eest_exe.root_module.link_libc = true;
    if (target.result.os.tag == .linux) eest_exe.root_module.linkSystemLibrary("unwind", .{});

    const run_state_tests = b.addRunArtifact(eest_exe);
    if (b.option([]const u8, "spec-fork", "EEST fork(s) to run (comma-separated)")) |fork| {
        run_state_tests.addArg(b.fmt("--fork={s}", .{fork}));
    }
    for (test_filters) |filter| {
        run_state_tests.addArg(b.fmt("--filter={s}", .{filter}));
    }
    if (b.option([]const u8, "spec-report", "Path to write EEST JSON summary report")) |report_path| {
        run_state_tests.addArg(b.fmt("--report={s}", .{report_path}));
    }
    if (test_verbose) run_state_tests.addArg("--verbose");
    run_state_tests.addPassthruArgs();

    const state_tests_step = b.step("state-tests", "Run official pre-filled EEST state tests (Frontier through Osaka)");
    state_tests_step.dependOn(&run_state_tests.step);

    // Layer 2 (Base + OP Stack) unit tests
    const layer2_tests = b.addTest(.{
        .name = "layer2-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/layer2/test_root.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip_debug,
        }),
        .use_llvm = true,
    });
    layer2_tests.root_module.addImport("nitro_brotli", encoder);
    layer2_tests.root_module.addImport("voltaire", modules.primitives_mod);
    layer2_tests.root_module.addImport("crypto", modules.crypto_mod);
    layer2_tests.root_module.addImport("precompiles", modules.precompiles_mod);
    if (bn254_lib) |bn254| layer2_tests.root_module.linkLibrary(bn254);
    layer2_tests.root_module.link_libc = true;
    if (target.result.os.tag == .linux) layer2_tests.root_module.linkSystemLibrary("unwind", .{});
    if (test_filters.len > 0) layer2_tests.filters = test_filters;
    const layer2_tests_step = b.step("test-layer2", "Run Layer 2 (Base & OP Stack) unit tests");
    layer2_tests_step.dependOn(&b.addRunArtifact(layer2_tests).step);
    // Layer 2 host adapter over the real EVM. Separate artifact: the `evm` module already
    // owns src/layer2/mod.zig, so evm_host.zig reaches layer 2 code through `evm.layer2`.
    const layer2_host_tests = b.addTest(.{
        .name = "layer2-evm-host-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/layer2/evm_host.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip_debug,
        }),
        .use_llvm = true,
    });
    layer2_host_tests.root_module.addImport("evm", modules.evm_mod);
    layer2_host_tests.root_module.addImport("voltaire", modules.primitives_mod);
    if (bn254_lib) |bn254| layer2_host_tests.root_module.linkLibrary(bn254);
    layer2_host_tests.root_module.link_libc = true;
    if (target.result.os.tag == .linux) layer2_host_tests.root_module.linkSystemLibrary("unwind", .{});
    if (test_filters.len > 0) layer2_host_tests.filters = test_filters;
    layer2_tests_step.dependOn(&b.addRunArtifact(layer2_host_tests).step);

    // Full-block Layer 2 E2E tests (Base Denim + Arbitrum Nitro)
    const layer2_host_mod = b.createModule(.{
        .root_source_file = b.path("src/layer2/evm_host.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip_debug,
    });
    layer2_host_mod.addImport("evm", modules.evm_mod);
    layer2_host_mod.addImport("voltaire", modules.primitives_mod);
    const layer2_e2e_tests = b.addTest(.{
        .name = "layer2-block-e2e-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/e2e/layer2_block_e2e_test.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip_debug,
        }),
        .use_llvm = true,
    });
    layer2_e2e_tests.root_module.addImport("evm", modules.evm_mod);
    layer2_e2e_tests.root_module.addImport("voltaire", modules.primitives_mod);
    layer2_e2e_tests.root_module.addImport("layer2_host", layer2_host_mod);
    if (bn254_lib) |bn254| layer2_e2e_tests.root_module.linkLibrary(bn254);
    layer2_e2e_tests.root_module.link_libc = true;
    if (target.result.os.tag == .linux) layer2_e2e_tests.root_module.linkSystemLibrary("unwind", .{});
    if (test_filters.len > 0) layer2_e2e_tests.filters = test_filters;
    layer2_tests_step.dependOn(&b.addRunArtifact(layer2_e2e_tests).step);

    // Multi-chain EVM support tests (`test-chains`: pure chain specs + real-EVM hosts)
    const chains_tests = b.addTest(.{
        .name = "chains-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/chains_test_root.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip_debug,
        }),
        .use_llvm = true,
    });
    chains_tests.root_module.addImport("nitro_brotli", encoder);
    chains_tests.root_module.addImport("voltaire", modules.primitives_mod);
    chains_tests.root_module.addImport("crypto", modules.crypto_mod);
    chains_tests.root_module.addImport("precompiles", modules.precompiles_mod);
    if (bn254_lib) |bn254| chains_tests.root_module.linkLibrary(bn254);
    chains_tests.root_module.link_libc = true;
    if (target.result.os.tag == .linux) chains_tests.root_module.linkSystemLibrary("unwind", .{});
    if (test_filters.len > 0) chains_tests.filters = test_filters;
    const chains_tests_step = b.step("test-chains", "Run multi-chain EVM unit and E2E host tests");
    chains_tests_step.dependOn(&b.addRunArtifact(chains_tests).step);

    // Split host tests into primary and secondary shards to reduce peak
    // compile memory. Secondary compilation is serialized after primary.
    const chains_host_tests = b.addTest(.{
        .name = "chains-host-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/chains_package.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip_debug,
        }),
        .use_llvm = true,
    });
    const chains_host_secondary_tests = b.addTest(.{
        .name = "chains-host-secondary-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/chains_secondary_host_tests.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip_debug,
        }),
        .use_llvm = true,
    });
    chains_host_secondary_tests.step.dependOn(&chains_host_tests.step);
    for ([_]*std.Build.Step.Compile{ chains_host_tests, chains_host_secondary_tests }) |host_tests| {
        host_tests.root_module.addImport("evm", modules.evm_mod);
        host_tests.root_module.addImport("voltaire", modules.primitives_mod);
        host_tests.root_module.addImport("precompiles", modules.precompiles_mod);
        if (bn254_lib) |bn254| host_tests.root_module.linkLibrary(bn254);
        host_tests.root_module.link_libc = true;
        if (target.result.os.tag == .linux) host_tests.root_module.linkSystemLibrary("unwind", .{});
        if (test_filters.len > 0) host_tests.filters = test_filters;
        chains_tests_step.dependOn(&b.addRunArtifact(host_tests).step);
    }

    // Self-contained in-repo benchmark steps (`bench`, `bench-build`, `test-bench`).
    // The benchmark links a host-built Rust crypto archive, so they exist only for
    // native builds; `-Dtarget=` cross builds (release prebuilds) skip them.
    if (target.query.isNative()) {
        // Benchmarks always link ReleaseFast native C/Rust dependencies (voltaire blst,
        // c-kzg-4844, bn254_wrapper) even when the root `zig build` omits -Doptimize=ReleaseFast.
        const bench_evm_fast = if (optimize == .fast) modules.evm_mod else blk: {
            const fast_primitives = b.dependency("voltaire", .{ .target = target, .optimize = .fast });
            const fast_rust_step = lib_build.FoundryLib.createCargoBuildStep(b, rust_target, .fast, "bn254_wrapper");
            const fast_bn254 = lib_build.Bn254Lib.createBn254Library(b, target, .fast, .{ .enable_tracy = false }, fast_rust_step, rust_target);
            const fast_evm = Modules.createBenchEvmModule(b, target, .fast, options_mod, fast_primitives, fast_bn254);
            fast_evm.addImport("nitro_brotli", encoder);
            if (llvm_link) |link| link.apply(fast_evm);
            break :blk fast_evm;
        };
        _ = bench_step.addBenchSteps(b, .{
            .target = target,
            .evm = modules.evm_mod,
            .evm_fast = bench_evm_fast,
            .optimize = .fast,
            .blocks = .{
                .emit_relocs = b.option(bool, "bench-emit-relocs", "Link guillotine-bench-blocks with --emit-relocs (llvm-bolt input)") orelse false,
                .object = if (b.option([]const u8, "bench-blocks-object", "Link guillotine-bench-blocks from this prebuilt object instead of Zig sources")) |path| .{ .cwd_relative = path } else null,
                .profile_runtime = if (b.option([]const u8, "bench-profile-runtime", "libclang_rt.profile.a for a -fprofile-generate bench-blocks object")) |path| .{ .cwd_relative = path } else null,
                .keccak_cache = b.option(bool, "bench-keccak-cache", "Enable EvmConfig.enable_keccak_cache in guillotine-bench-blocks") orelse false,
                .minimal = b.option(bool, "bench-blocks-minimal", "Compile only the primary EvmType in guillotine-bench-blocks for fast mask screening") orelse false,
            },
        });
    }

    // Bun specs runner (kept as alternative)
    const bun_check = b.addSystemCommand(&[_][]const u8{ "which", "bun" });
    bun_check.addCheck(.{ .expect_stdout_match = "bun" });

    const run_specs_bun = b.addSystemCommand(&[_][]const u8{
        "bun", "test", "runner-validation.test.ts", "post-state-validation.test.ts", "ethereum-specs.test.ts",
    });
    run_specs_bun.setCwd(b.path("specs/bun-runner"));
    run_specs_bun.step.dependOn(&bun_check.step);

    // Set MAX_SPEC_FILES to run all tests by default for Bun version
    if (spec_max_files) |max_files| {
        run_specs_bun.setEnvironmentVariable("MAX_SPEC_FILES", max_files);
    } else {
        run_specs_bun.setEnvironmentVariable("MAX_SPEC_FILES", "999999"); // Run all test files
    }

    const specs_bun_step = b.step("specs-bun", "Run Ethereum execution spec tests (Bun/TypeScript version) - use -Dspec-max-files=N to limit, TEST_FILTER to select cases");
    specs_bun_step.dependOn(&run_specs_bun.step);

    // Focused fusion tests aggregator
    {
        // Basic fusion detection and execution tests
        const fusions_basic = b.addTest(.{
            .name = "fusions_basic",
            .root_module = b.createModule(.{
                .root_source_file = b.path("test/fusions.zig"),
                .target = target,
                .optimize = optimize,
                .strip = strip_debug,
            }),
            // Force LLVM backend: native Zig backend on Linux x86 doesn't support tail calls yet
            .use_llvm = true,
        });
        fusions_basic.root_module.addImport("evm", modules.evm_mod);
        fusions_basic.root_module.addImport("voltaire", modules.primitives_mod);
        fusions_basic.root_module.addImport("crypto", modules.crypto_mod);
        fusions_basic.root_module.addImport("build_options", options_mod);
        fusions_basic.root_module.addImport("log", b.createModule(.{ .root_source_file = b.path("src/log.zig"), .target = target, .optimize = optimize }));
        if (bn254_lib) |bn254| fusions_basic.root_module.linkLibrary(bn254);
        fusions_basic.root_module.link_libc = true;
        if (test_filters.len > 0) fusions_basic.filters = test_filters;

        // Dispatch-specific fusion tests (jump resolution, etc.)
        const fusions_dispatch = b.addTest(.{
            .name = "fusions_dispatch",
            .root_module = b.createModule(.{
                .root_source_file = b.path("test/fusions_dispatch.zig"),
                .target = target,
                .optimize = optimize,
                .strip = strip_debug,
            }),
            // Force LLVM backend: native Zig backend on Linux x86 doesn't support tail calls yet
            .use_llvm = true,
        });
        fusions_dispatch.root_module.addImport("evm", modules.evm_mod);
        fusions_dispatch.root_module.addImport("voltaire", modules.primitives_mod);
        fusions_dispatch.root_module.addImport("crypto", modules.crypto_mod);
        fusions_dispatch.root_module.addImport("build_options", options_mod);
        fusions_dispatch.root_module.addImport("log", b.createModule(.{ .root_source_file = b.path("src/log.zig"), .target = target, .optimize = optimize }));
        if (bn254_lib) |bn254| fusions_dispatch.root_module.linkLibrary(bn254);
        fusions_dispatch.root_module.link_libc = true;
        if (test_filters.len > 0) fusions_dispatch.filters = test_filters;

        // Differential harness: non-fuseable pattern sanity check
        const fusions_diff_toggle = b.addTest(.{
            .name = "fusions_diff_toggle",
            .root_module = b.createModule(.{
                .root_source_file = b.path("test/differential/synthetic_toggle_test.zig"),
                .target = target,
                .optimize = optimize,
                .strip = strip_debug,
            }),
            // Force LLVM backend: native Zig backend on Linux x86 doesn't support tail calls yet
            .use_llvm = true,
        });
        fusions_diff_toggle.root_module.addImport("evm", modules.evm_mod);
        fusions_diff_toggle.root_module.addImport("voltaire", modules.primitives_mod);
        fusions_diff_toggle.root_module.addImport("crypto", modules.crypto_mod);
        fusions_diff_toggle.root_module.addImport("build_options", options_mod);
        fusions_diff_toggle.root_module.addImport("log", b.createModule(.{ .root_source_file = b.path("src/log.zig"), .target = target, .optimize = optimize }));
        // Using MinimalEvm for differential testing (REVM removed)
        if (bn254_lib) |bn254| fusions_diff_toggle.root_module.linkLibrary(bn254);
        fusions_diff_toggle.root_module.link_libc = true;
        if (test_filters.len > 0) fusions_diff_toggle.filters = test_filters;

        const run_fusions_basic = b.addRunArtifact(fusions_basic);
        const run_fusions_dispatch = b.addRunArtifact(fusions_dispatch);
        const run_fusions_diff_toggle = b.addRunArtifact(fusions_diff_toggle);

        const test_fusions_step = b.step("test-fusions", "Run focused fusion tests (unit + dispatch + differential)");
        test_fusions_step.dependOn(&run_fusions_basic.step);
        test_fusions_step.dependOn(&run_fusions_dispatch.step);
        test_fusions_step.dependOn(&run_fusions_diff_toggle.step);
    }

    // Comprehensive Fuzz Testing Suite (Zig std.testing.fuzz + multi-threaded fuzz-campaign)
    {
        const fuzz_a64_sim_mod = b.createModule(.{
            .root_source_file = b.path("test/jit/a64_sim.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip_debug,
        });
        const fuzz_x86_sim_mod = b.createModule(.{
            .root_source_file = b.path("test/jit/x86_64_sim.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip_debug,
        });
        const fuzz_a64_sim_fast_mod = b.createModule(.{
            .root_source_file = b.path("test/jit/a64_sim.zig"),
            .target = target,
            .optimize = .fast,
            .strip = strip_debug,
        });
        const fuzz_x86_sim_fast_mod = b.createModule(.{
            .root_source_file = b.path("test/jit/x86_64_sim.zig"),
            .target = target,
            .optimize = .fast,
            .strip = strip_debug,
        });
        const fuzz_campaign_opt: std.builtin.OptimizeMode = if (optimize == .debug) .safe else optimize;
        const fuzz_a64_sim_camp_mod = b.createModule(.{
            .root_source_file = b.path("test/jit/a64_sim.zig"),
            .target = target,
            .optimize = fuzz_campaign_opt,
            .strip = strip_debug,
        });
        const fuzz_x86_sim_camp_mod = b.createModule(.{
            .root_source_file = b.path("test/jit/x86_64_sim.zig"),
            .target = target,
            .optimize = fuzz_campaign_opt,
            .strip = strip_debug,
        });

        const fuzz_tests = b.addTest(.{
            .name = "fuzz-tests",
            .root_module = b.createModule(.{
                .root_source_file = b.path("test/fuzz/root.zig"),
                .target = target,
                .optimize = optimize,
                .strip = strip_debug,
            }),
            .use_llvm = true,
        });
        fuzz_tests.root_module.addImport("evm", modules.evm_mod);
        fuzz_tests.root_module.addImport("voltaire", modules.primitives_mod);
        fuzz_tests.root_module.addImport("crypto", modules.crypto_mod);
        fuzz_tests.root_module.addImport("precompiles", modules.precompiles_mod);
        fuzz_tests.root_module.addImport("build_options", options_mod);
        fuzz_tests.root_module.addImport("evm_c_api", shared_lib_mod);
        fuzz_tests.root_module.addImport("evmc_c_api", evmc_mod);
        fuzz_tests.root_module.addImport("jit", jit_mod);
        fuzz_tests.root_module.addImport("a64_sim", fuzz_a64_sim_mod);
        fuzz_tests.root_module.addImport("x86_64_sim", fuzz_x86_sim_mod);
        fuzz_tests.root_module.addImport("layer2", modules.layer2_mod);
        fuzz_tests.root_module.addImport("provider", modules.provider_mod);
        fuzz_tests.root_module.addImport("chains", modules.chains_mod);
        if (bn254_lib) |bn254| fuzz_tests.root_module.linkLibrary(bn254);
        fuzz_tests.root_module.link_libc = true;
        if (test_filters.len > 0) {
            fuzz_tests.filters = test_filters;
        }
        const run_fuzz_tests = b.addRunArtifact(fuzz_tests);
        const fuzz_test_step = b.step("test-fuzz", "Run all Zig fuzz targets (pass --fuzz on Linux for LLVM coverage-guided fuzzing)");
        fuzz_test_step.dependOn(&run_fuzz_tests.step);

        // ReleaseFast fuzz corpus check: exercises `!N.traced` untraced fast paths
        // (mstore_grow, push_mstore_inline_grow, haltFast, takeStaticJump, executeNested*Code).
        const fuzz_fast_tests = b.addTest(.{
            .name = "fuzz-tests-fast",
            .root_module = b.createModule(.{
                .root_source_file = b.path("test/fuzz/root.zig"),
                .target = target,
                .optimize = .fast,
                .strip = strip_debug,
            }),
            .use_llvm = true,
        });
        fuzz_fast_tests.root_module.addImport("evm", modules.evm_mod);
        fuzz_fast_tests.root_module.addImport("voltaire", modules.primitives_mod);
        fuzz_fast_tests.root_module.addImport("crypto", modules.crypto_mod);
        fuzz_fast_tests.root_module.addImport("precompiles", modules.precompiles_mod);
        fuzz_fast_tests.root_module.addImport("build_options", options_mod);
        fuzz_fast_tests.root_module.addImport("evm_c_api", shared_lib_mod);
        fuzz_fast_tests.root_module.addImport("evmc_c_api", evmc_mod);
        fuzz_fast_tests.root_module.addImport("jit", jit_mod);
        fuzz_fast_tests.root_module.addImport("a64_sim", fuzz_a64_sim_fast_mod);
        fuzz_fast_tests.root_module.addImport("x86_64_sim", fuzz_x86_sim_fast_mod);
        fuzz_fast_tests.root_module.addImport("layer2", modules.layer2_mod);
        fuzz_fast_tests.root_module.addImport("provider", modules.provider_mod);
        fuzz_fast_tests.root_module.addImport("chains", modules.chains_mod);
        if (bn254_lib) |bn254| fuzz_fast_tests.root_module.linkLibrary(bn254);
        fuzz_fast_tests.root_module.link_libc = true;
        if (test_filters.len > 0) {
            fuzz_fast_tests.filters = test_filters;
        }
        const run_fuzz_fast_tests = b.addRunArtifact(fuzz_fast_tests);
        const fuzz_fast_step = b.step("test-fuzz-fast", "Run all Zig fuzz targets in ReleaseFast to exercise untraced fast paths");
        fuzz_fast_step.dependOn(&run_fuzz_fast_tests.step);

        // Standalone multi-threaded cross-platform fuzz campaign runner (macOS + Linux).
        // Shards keep ReleaseSafe compilation within hosted runner limits.
        // ffi_c = C API + C API extension targets, ffi_evmc = pure EVMC targets,
        // ffi_storage = storage/trie targets. ffi and all include all 17 FFI targets.
        const FuzzSuite = enum { all, core, evm, ffi, ffi_c, ffi_evmc, ffi_storage, l2, chains };
        const fuzz_suite = b.option(FuzzSuite, "fuzz-suite", "Fuzz campaign shard: all (default), core, evm, ffi, ffi_c, ffi_evmc, ffi_storage, l2, or chains") orelse .all;
        const fuzz_chain = b.option([]const u8, "chain", "Optional single chain slug for fuzz-campaign-chains (e.g. -Dchain=polygon)");
        const fuzz_campaign_options = b.addOptions();
        fuzz_campaign_options.addOption(FuzzSuite, "suite", fuzz_suite);
        fuzz_campaign_options.addOption(bool, "chains_only", fuzz_suite == .chains);
        fuzz_campaign_options.addOption([]const u8, "chain_filter", fuzz_chain orelse "");

        const fuzz_campaign_exe = b.addExecutable(.{
            .name = "guillotine-fuzz-campaign",
            .root_module = b.createModule(.{
                .root_source_file = b.path("test/fuzz/fuzz_campaign.zig"),
                .target = target,
                .optimize = fuzz_campaign_opt,
                .strip = strip_debug,
            }),
            .use_llvm = true,
        });
        fuzz_campaign_exe.root_module.addImport("evm", modules.evm_mod);
        fuzz_campaign_exe.root_module.addImport("voltaire", modules.primitives_mod);
        fuzz_campaign_exe.root_module.addImport("crypto", modules.crypto_mod);
        fuzz_campaign_exe.root_module.addImport("precompiles", modules.precompiles_mod);
        fuzz_campaign_exe.root_module.addImport("build_options", options_mod);
        fuzz_campaign_exe.root_module.addImport("evm_c_api", shared_lib_mod);
        fuzz_campaign_exe.root_module.addImport("evmc_c_api", evmc_mod);
        fuzz_campaign_exe.root_module.addImport("jit", jit_mod);
        fuzz_campaign_exe.root_module.addImport("a64_sim", fuzz_a64_sim_camp_mod);
        fuzz_campaign_exe.root_module.addImport("x86_64_sim", fuzz_x86_sim_camp_mod);
        fuzz_campaign_exe.root_module.addImport("layer2", modules.layer2_mod);
        fuzz_campaign_exe.root_module.addImport("provider", modules.provider_mod);
        fuzz_campaign_exe.root_module.addImport("chains", modules.chains_mod);
        fuzz_campaign_exe.root_module.addOptions("fuzz_options", fuzz_campaign_options);
        if (bn254_lib) |bn254| fuzz_campaign_exe.root_module.linkLibrary(bn254);
        fuzz_campaign_exe.root_module.link_libc = true;

        const run_fuzz_campaign = b.addRunArtifact(fuzz_campaign_exe);
        run_fuzz_campaign.addPassthruArgs();
        const fuzz_campaign_step = b.step("fuzz-campaign", "Run multi-threaded cross-platform fuzz campaign (pass -- --seconds=N --threads=M)");
        fuzz_campaign_step.dependOn(&run_fuzz_campaign.step);

        // Fast chains-only havoc fuzz campaign runner (skips non-chain fuzz modules; pass -Dchain=<slug> for O(1) compile)
        const fuzz_campaign_chains_options = b.addOptions();
        fuzz_campaign_chains_options.addOption(FuzzSuite, "suite", .chains);
        fuzz_campaign_chains_options.addOption(bool, "chains_only", true);
        fuzz_campaign_chains_options.addOption([]const u8, "chain_filter", fuzz_chain orelse "");

        const fuzz_campaign_chains_exe = b.addExecutable(.{
            .name = "guillotine-fuzz-campaign-chains",
            .root_module = b.createModule(.{
                .root_source_file = b.path("test/fuzz/fuzz_campaign.zig"),
                .target = target,
                .optimize = if (optimize == .debug) .safe else optimize,
                .strip = strip_debug,
            }),
            .use_llvm = true,
        });
        fuzz_campaign_chains_exe.root_module.addImport("evm", modules.evm_mod);
        fuzz_campaign_chains_exe.root_module.addImport("voltaire", modules.primitives_mod);
        fuzz_campaign_chains_exe.root_module.addImport("crypto", modules.crypto_mod);
        fuzz_campaign_chains_exe.root_module.addImport("precompiles", modules.precompiles_mod);
        fuzz_campaign_chains_exe.root_module.addImport("build_options", options_mod);
        fuzz_campaign_chains_exe.root_module.addImport("layer2", modules.layer2_mod);
        fuzz_campaign_chains_exe.root_module.addImport("chains", modules.chains_mod);
        fuzz_campaign_chains_exe.root_module.addOptions("fuzz_options", fuzz_campaign_chains_options);
        if (bn254_lib) |bn254| fuzz_campaign_chains_exe.root_module.linkLibrary(bn254);
        fuzz_campaign_chains_exe.root_module.link_libc = true;

        const run_fuzz_campaign_chains = b.addRunArtifact(fuzz_campaign_chains_exe);
        run_fuzz_campaign_chains.addPassthruArgs();
        const fuzz_campaign_chains_step = b.step("fuzz-campaign-chains", "Run fast multi-chain havoc fuzz campaign (pass -- --target=chain_<slug> --iters=N --threads=M)");
        fuzz_campaign_chains_step.dependOn(&run_fuzz_campaign_chains.step);
    }

    // Zig-vs-Lean differential fuzz suite: Guillotine against the executable Lean 4
    // reference specification in verify/lean/GuillotineSpec (FUZZ_SEED / FUZZ_ITERS).
    {
        const lean_diff_exe = b.addExecutable(.{
            .name = "guillotine-lean-diff",
            .root_module = b.createModule(.{
                .root_source_file = b.path("test/fuzz/lean_differential_fuzz.zig"),
                .target = target,
                .optimize = optimize,
            }),
            .use_llvm = true,
        });
        lean_diff_exe.root_module.addImport("evm", modules.evm_mod);
        lean_diff_exe.root_module.addImport("voltaire", modules.primitives_mod);
        lean_diff_exe.root_module.addImport("crypto", modules.crypto_mod);
        lean_diff_exe.root_module.addImport("build_options", options_mod);
        if (bn254_lib) |bn254| lean_diff_exe.root_module.linkLibrary(bn254);
        lean_diff_exe.root_module.link_libc = true;
        if (target.result.os.tag == .linux) lean_diff_exe.root_module.linkSystemLibrary("unwind", .{});

        const build_lean_ref = b.addSystemCommand(&.{ "bash", "-c", "export PATH=\"$HOME/.elan/bin:$PATH\" && cd verify/lean && lake build guillotine-lean-ref" });
        const run_lean_diff = b.addRunArtifact(lean_diff_exe);
        run_lean_diff.step.dependOn(&build_lean_ref.step);
        run_lean_diff.has_side_effects = true;
        const lean_diff_step = b.step("test-lean-diff", "Differential fuzz Guillotine against the Lean 4 reference specification (FUZZ_SEED, FUZZ_ITERS)");
        lean_diff_step.dependOn(&run_lean_diff.step);
    }

    // Formal verification suite (LLVM 20 IR equivalence/UB, Bitwuzla/Z3 SMT, Lean 4 proofs)
    {
        const verified_ops_mod = b.createModule(.{
            .root_source_file = b.path("src/core/verified_ops.zig"),
            .target = target,
            .optimize = .fast,
        });
        const fused_limb_ops_mod = b.createModule(.{
            .root_source_file = b.path("src/instructions/fused_limb_ops.zig"),
            .target = target,
            .optimize = .fast,
        });
        const fast_lz_verify_mod = b.createModule(.{
            .root_source_file = b.path("src/layer2/optimism/fast_lz.zig"),
            .target = target,
            .optimize = .fast,
        });
        const fork_gas_verify_mod = b.createModule(.{
            .root_source_file = b.path("src/frame/fork_gas.zig"),
            .target = target,
            .optimize = .fast,
        });
        fork_gas_verify_mod.addImport("voltaire", modules.primitives_mod);
        const arb_config_verify_mod = b.createModule(.{
            .root_source_file = b.path("src/layer2/arbitrum/chain_config.zig"),
            .target = target,
            .optimize = .fast,
        });
        arb_config_verify_mod.addImport("voltaire", modules.primitives_mod);
        const jit_options_verify_mod = b.createModule(.{
            .root_source_file = b.path("src/jit/options.zig"),
            .target = target,
            .optimize = .fast,
        });
        const verify_exports_mod = b.createModule(.{
            .root_source_file = b.path("verify/zig/verify_exports.zig"),
            .target = target,
            .optimize = .fast,
        });
        verify_exports_mod.addImport("verified_ops", verified_ops_mod);
        verify_exports_mod.addImport("fused_limb_ops", fused_limb_ops_mod);
        verify_exports_mod.addImport("fast_lz", fast_lz_verify_mod);
        verify_exports_mod.addImport("fork_gas", fork_gas_verify_mod);
        verify_exports_mod.addImport("arb_chain_config", arb_config_verify_mod);
        verify_exports_mod.addImport("jit_options", jit_options_verify_mod);
        verify_exports_mod.addImport("crypto", modules.crypto_mod);
        verify_exports_mod.addImport("voltaire", modules.primitives_mod);
        const verify_exports_obj = b.addObject(.{
            .name = "guillotine_verify_exports",
            .root_module = verify_exports_mod,
            .use_llvm = true,
        });
        const run_verify_ir = b.addSystemCommand(&.{ "python3", "verify/llvm/llvm_ir_verify.py" });
        run_verify_ir.addFileArg(verify_exports_obj.getEmittedLlvmIr());
        const verify_ir_step = b.step("verify-ir", "Verify compiled Zig ReleaseFast LLVM 20 IR equivalence and UB-freedom via Bitwuzla/Z3");
        verify_ir_step.dependOn(&run_verify_ir.step);

        const run_verify_smt = b.addSystemCommand(&.{ "python3", "verify/smt/run_smt_suite.py", "--solver", "auto" });
        const verify_smt_step = b.step("verify-smt", "Run Bitwuzla/Z3 SMT-LIB2 formal proofs for EVM arithmetic, memory, stack, and fusions");
        verify_smt_step.dependOn(&run_verify_smt.step);

        const run_opt_gate = b.addSystemCommand(&.{ "python3", "scripts/opt-gate.py" });
        run_opt_gate.addPassthruArgs();
        const opt_gate_step = b.step("opt-gate", "Run diff-aware fast optimization verification gate (-- --tier fast|standard|full)");
        opt_gate_step.dependOn(&run_opt_gate.step);

        const run_check_memory_audit = b.addSystemCommand(&.{ "python3", "scripts/check-memory-audit.py", "--stats" });
        const check_memory_audit_step = b.step("check-memory-audit", "Verify every production allocation and free is documented and proved in MEMORY.md");
        check_memory_audit_step.dependOn(&run_check_memory_audit.step);

        const run_verify_lean = b.addSystemCommand(&.{ "bash", "scripts/verify-lean.sh", "--verify" });
        const verify_lean_step = b.step("verify-lean", "Build and kernel-check hand-authored Lean 4 proofs and executable spec in verify/lean/");
        verify_lean_step.dependOn(&run_verify_lean.step);

        const run_verify_zean = b.addSystemCommand(&.{ "bash", "scripts/verify-lean.sh", "--zean" });
        const verify_zean_step = b.step("verify-zean", "Build and kernel-check Zean direct Zig 0.17.1 AIR -> Lean 4 proofs and EthLib refinement (and run zean --check when ZEAN_BIN/ZEAN_TOOLCHAIN are set)");
        verify_zean_step.dependOn(&run_verify_zean.step);

        const run_verify_ethlib = b.addSystemCommand(&.{ "bash", "scripts/verify-lean.sh", "--ethlib" });
        const verify_ethlib_step = b.step("verify-ethlib", "Build and kernel-audit Zean-lifted Zig -> ethereum/EthLib refinement proofs in verify/lean/");
        verify_ethlib_step.dependOn(&run_verify_ethlib.step);

        const run_verify_lean_lint = b.addSystemCommand(&.{ "bash", "scripts/verify-lean.sh", "--all", "--style-lint" });
        const verify_lean_lint_step = b.step("verify-lean-lint", "Run exhaustive Lean 4 kernel axiom audit (GuillotineLint), Batteries env linters, and 23-linter style sweep");
        verify_lean_lint_step.dependOn(&run_verify_lean_lint.step);

        const verified_ops_unit = b.addTest(.{
            .name = "verified-ops-unit",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/core/verified_ops.zig"),
                .target = target,
                .optimize = .safe,
            }),
            .use_llvm = true,
        });
        if (test_filters.len > 0) verified_ops_unit.filters = test_filters;
        const run_verified_ops_unit = b.addRunArtifact(verified_ops_unit);

        const verified_evm_unit = b.addTest(.{
            .name = "verified-evm-unit",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/core/verified_evm.zig"),
                .target = target,
                .optimize = .safe,
            }),
            .use_llvm = true,
        });
        if (test_filters.len > 0) verified_evm_unit.filters = test_filters;
        const run_verified_evm_unit = b.addRunArtifact(verified_evm_unit);

        const verify_all_step = b.step("verify", "Run full formal verification suite (LLVM 20 IR + SMT + Lean 4 + Zean direct Zig AIR -> EthLib + unit tests)");
        verify_all_step.dependOn(&run_verified_ops_unit.step);
        verify_all_step.dependOn(&run_verified_evm_unit.step);
        verify_all_step.dependOn(verify_ir_step);
        verify_all_step.dependOn(verify_smt_step);
        verify_all_step.dependOn(verify_lean_step);
        verify_all_step.dependOn(verify_zean_step);
        verify_all_step.dependOn(verify_ethlib_step);
    }

    // Fast (<5s) local pre-push static verification gate mirroring CI `ast-check`.
    {
        const run_check = b.addSystemCommand(&.{ "bash", "scripts/check-fast.sh" });
        const check_step = b.step("check", "Run fast (<5s) static checks: ast-check, fmt, TigerStyle, inventories, C ABI parity, Lean hygiene, SMT pins");
        check_step.dependOn(&run_check.step);
    }

    foundry_accel_step.addSteps(b, .{
        .target = target,
        .optimize = optimize,
        .evm = modules.evm_mod,
        .bn254 = bn254_lib,
        .test_filters = test_filters,
    });
    // Opt-in: nothing else depends on these steps.
    gpu_evm_step.addSteps(b, .{ .target = target, .optimize = optimize, .test_filters = test_filters });

    // `test` aggregates the self-contained suites. Each name is a step defined above.
    for ([_][]const u8{
        "test-unit",
        "test-opcodes",
        "test-integration",
        "test-layer2",
        "test-chains",
        "test-precompiles",
        "test-fusions",
        "test-modexp",
        "test-evmc",
        "test-fuzz",
        "test-jit",
    }) |name| {
        const suite = b.top_level_steps.get(name) orelse std.debug.panic("test suite step '{s}' is not defined", .{name});
        test_step.dependOn(&suite.step);
    }
    if (target.query.isNative()) {
        const bench_suite = b.top_level_steps.get("test-bench") orelse std.debug.panic("test suite step 'test-bench' is not defined", .{});
        test_step.dependOn(&bench_suite.step);
    }
}

/// The LLVM libraries a module that contains the Tier 3 backend links.
///
/// A prefix with static component libraries (the upstream release tarballs)
/// links exactly the archives `llvm-config` lists for the ORC JIT, the native
/// target and the pass pipeline, plus the C++ runtime they were built with.
/// A prefix that only ships `libLLVM` (Homebrew) links that shared library.
const LlvmLink = struct {
    b: *std.Build,
    lib_dir: []const u8,
    /// Absolute paths of static archives; empty selects the shared library.
    archives: []const []const u8,
    system_libs: []const []const u8,

    fn find(b: *std.Build, prefix_option: ?[]const u8) LlvmLink {
        const prefix = prefix_option orelse @panic("-Dllvm-jit=true needs -Dllvm-prefix=<LLVM 23 install prefix>");
        const lib_dir = b.pathJoin(&.{ prefix, "lib" });
        const config = b.pathJoin(&.{ prefix, "bin", "llvm-config" });
        const version = std.mem.trim(u8, b.run(&.{ config, "--version" }), " \n");
        if (!std.mem.startsWith(u8, version, "23.")) {
            std.debug.panic("-Dllvm-prefix has LLVM {s}; the Tier 3 backend needs LLVM 23", .{version});
        }
        const shared_only = std.mem.indexOf(u8, b.run(&.{ config, "--shared-mode" }), "shared") != null;
        if (shared_only) return .{ .b = b, .lib_dir = lib_dir, .archives = &.{}, .system_libs = &.{} };

        var archives: std.ArrayList([]const u8) = .empty;
        const libs = b.run(&.{ config, "--link-static", "--libs", "orcjit", "native", "passes" });
        var names = std.mem.tokenizeAny(u8, libs, " \n");
        while (names.next()) |flag| {
            if (!std.mem.startsWith(u8, flag, "-l")) continue;
            const file = b.fmt("lib{s}.a", .{flag[2..]});
            archives.append(b.allocator, b.pathJoin(&.{ lib_dir, file })) catch @panic("out of memory");
        }
        var system_libs: std.ArrayList([]const u8) = .empty;
        const extra = b.run(&.{ config, "--link-static", "--system-libs" });
        var flags = std.mem.tokenizeAny(u8, extra, " \n");
        while (flags.next()) |flag| {
            // libxml2 serves only the Windows manifest tool, which is not linked.
            if (std.mem.eql(u8, flag, "-lxml2")) continue;
            // glibc carries these; Zig links them with libc.
            if (std.mem.eql(u8, flag, "-lrt") or std.mem.eql(u8, flag, "-ldl") or std.mem.eql(u8, flag, "-lm")) continue;
            const name = if (std.mem.startsWith(u8, flag, "-l")) flag[2..] else libraryName(flag);
            system_libs.append(b.allocator, systemLibrary(b, name)) catch @panic("out of memory");
        }
        system_libs.append(b.allocator, systemLibrary(b, "stdc++")) catch @panic("out of memory");
        return .{ .b = b, .lib_dir = lib_dir, .archives = archives.items, .system_libs = system_libs.items };
    }

    /// `zstd` for `/usr/lib/libzstd.a`.
    fn libraryName(path: []const u8) []const u8 {
        const base = std.fs.path.basename(path);
        const stem = if (std.mem.startsWith(u8, base, "lib")) base[3..] else base;
        return stem[0 .. std.mem.indexOfScalar(u8, stem, '.') orelse stem.len];
    }

    /// The path of system library `name`. A host without the development
    /// symlink (`libz.so`) still has the runtime file (`libz.so.1`), which
    /// links just as well, so that is accepted too.
    fn systemLibrary(b: *std.Build, name: []const u8) []const u8 {
        const script = b.fmt(
            "for d in /usr/lib/x86_64-linux-gnu /usr/lib/aarch64-linux-gnu /usr/lib64 /usr/lib " ++
                "/usr/lib/gcc/*-linux-gnu/*; do for f in $d/lib{s}.so $d/lib{s}.a $d/lib{s}.so.[0-9]; do " ++
                "if [ -e $f ]; then echo $f; exit 0; fi; done; done; echo",
            .{ name, name, name },
        );
        const found = std.mem.trim(u8, b.run(&.{ "sh", "-c", script }), " \n");
        if (found.len == 0) std.debug.panic("-Dllvm-jit=true: system library lib{s} not found", .{name});
        return b.dupe(found);
    }

    fn apply(self: LlvmLink, module: *std.Build.Module) void {
        module.link_libc = true;
        if (self.archives.len == 0) {
            module.addLibraryPath(.{ .cwd_relative = self.lib_dir });
            module.addRPath(.{ .cwd_relative = self.lib_dir });
            module.linkSystemLibrary("LLVM", .{});
            return;
        }
        for (self.archives) |archive| module.addObjectFile(.{ .cwd_relative = archive });
        for (self.system_libs) |path| module.addObjectFile(.{ .cwd_relative = path });
        // LLVM registers JIT unwind tables (`__register_frame`) and walks the
        // stack in its crash handler (`_Unwind_Backtrace`).
        module.linkSystemLibrary("unwind", .{});
    }
};
