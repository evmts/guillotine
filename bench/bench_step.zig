const std = @import("std");
const microarch_step = @import("microarch_step.zig");

pub const Options = struct {
    target: std.Build.ResolvedTarget,
    evm: *std.Build.Module,
    /// Pre-optimized EVM module graph whose C/Rust static dependencies (blst,
    /// c-kzg-4844, bn254_wrapper) were also built in ReleaseFast. Falls back to
    /// `evm` when omitted.
    evm_fast: ?*std.Build.Module = null,
    loop_evm: ?*std.Build.Module = null,
    native_archive: ?std.Build.LazyPath = null,
    optimize: std.builtin.OptimizeMode = .fast,
    hardfork: []const u8 = "OSAKA",
    gas_limit: ?u64 = null,
    directory: ?std.Build.LazyPath = null,
    repository: ?std.Build.LazyPath = null,
    /// PGO/BOLT hooks for `guillotine-bench-blocks` (`scripts/build-pgo-bolt.sh`).
    blocks: BlocksOptions = .{},
};

/// Hooks that let an external LLVM toolchain rebuild `guillotine-bench-blocks`
/// with profile-guided optimization and BOLT. Zig has no `-fprofile-use`, so
/// the pipeline compiles Zig's unoptimized LLVM bitcode with `clang` and hands
/// the object back for Zig to link against the same native libraries.
pub const BlocksOptions = struct {
    /// Link with `--emit-relocs`, which `llvm-bolt` needs to move functions.
    emit_relocs: bool = false,
    /// Link this object instead of compiling the Zig sources.
    object: ?std.Build.LazyPath = null,
    /// `libclang_rt.profile.a` for an object built with `-fprofile-generate`.
    profile_runtime: ?std.Build.LazyPath = null,
    /// Build the replay with `EvmConfig.enable_keccak_cache`.
    keccak_cache: bool = false,
    /// Build only the primary `EvmType` (skipping JIT/KC/ablation monomorphizations) for fast screening.
    minimal: bool = false,
};

pub const Steps = struct {
    exe: *std.Build.Step.Compile,
    run: *std.Build.Step.Run,
    bench: *std.Build.Step,
    tests: *std.Build.Step,
};

/// Add `bench`, `bench-build`, and `test-bench` without modifying shared modules.
/// Copy the supplied EVM import graph into the requested optimization mode,
/// retaining native links and providing the benchmark crypto archive.
pub fn addBenchSteps(b: *std.Build, options: Options) Steps {
    const directory = options.directory orelse b.path("bench");
    const repository = options.repository orelse b.path(".");
    const archive = options.native_archive orelse nativeArchive(b, directory, repository, options.target);
    const config = b.addOptions();
    config.addOption([]const u8, "hardfork", options.hardfork);
    const capped = std.mem.eql(u8, options.hardfork, "OSAKA") or std.mem.eql(u8, options.hardfork, "AMSTERDAM");
    const gas: u64 = options.gas_limit orelse if (capped) @as(u64, 16_777_216) else 1_000_000_000;
    if (gas == 0 or (capped and gas > 16_777_216)) @panic("invalid benchmark gas budget (Osaka+ cap is 16777216)");
    config.addOption(u64, "gas_limit", gas);
    config.addOption(bool, "loop_available", options.loop_evm != null);
    config.addOption([]const u8, "fixture_directory", switch (repository) {
        .src_path => |source| source.owner.root.joinString(b.allocator, b.pathJoin(&.{ source.sub_path, "fixtures" })) catch @panic("out of memory joining fixture path"),
        .cwd_relative => |relative| b.pathJoin(&.{ relative, "fixtures" }),
        else => @panic("benchmark repository must be a source or cwd-relative path"),
    });
    const module = b.createModule(.{
        .root_source_file = directory.path(b, "main.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    var copies: std.AutoHashMap(*std.Build.Module, *std.Build.Module) = .init(b.allocator);
    defer copies.deinit();
    const fast_source = options.evm_fast orelse options.evm;
    const evm = optimized(b, fast_source, options.optimize, archive, &copies);
    module.addImport("guillotine", evm);
    module.addImport("guillotine_loop", if (options.loop_evm) |loop| optimized(b, loop, options.optimize, archive, &copies) else evm);
    module.addImport("bench_options", config.createModule());
    const exe = b.addExecutable(.{ .name = "guillotine-bench", .root_module = module, .use_llvm = true });
    exe.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) exe.root_module.linkSystemLibrary("unwind", .{});
    const run = b.addRunArtifact(exe);
    run.setCwd(repository);
    run.has_side_effects = true;
    run.addPassthruArgs();
    const bench = b.step("bench", "Run self-contained EVM benchmarks (ReleaseFast)");
    bench.dependOn(&run.step);
    const compile = b.step("bench-build", "Build the standalone EVM benchmark runner");
    compile.dependOn(&b.addInstallArtifact(exe, .{}).step);

    // Cross-EVM comparison runner (bench/compare/runners/guillotine/main.zig)
    const compare_full_opts = b.addOptions();
    compare_full_opts.addOption(bool, "osaka_only", false);
    const compare_mod = b.createModule(.{
        .root_source_file = directory.path(b, "compare/runners/guillotine/main.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    compare_mod.addImport("guillotine", evm);
    compare_mod.addImport("compare_options", compare_full_opts.createModule());
    const compare_exe = b.addExecutable(.{ .name = "guillotine-compare", .root_module = compare_mod, .use_llvm = true });
    compare_exe.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) compare_exe.root_module.linkSystemLibrary("unwind", .{});
    const compare_build = b.step("bench-compare-build", "Build the Guillotine cross-EVM comparison runner (ReleaseFast)");
    compare_build.dependOn(&b.addInstallArtifact(compare_exe, .{}).step);

    // Fast OSAKA-only comparison runner for rapid 1-by-1 optimization benchmarking (~15s build)
    const compare_fast_opts = b.addOptions();
    compare_fast_opts.addOption(bool, "osaka_only", true);
    const compare_fast_mod = b.createModule(.{
        .root_source_file = directory.path(b, "compare/runners/guillotine/main.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    compare_fast_mod.addImport("guillotine", evm);
    compare_fast_mod.addImport("compare_options", compare_fast_opts.createModule());
    const compare_fast_exe = b.addExecutable(.{ .name = "guillotine-compare-fast", .root_module = compare_fast_mod, .use_llvm = true });
    compare_fast_exe.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) compare_fast_exe.root_module.linkSystemLibrary("unwind", .{});
    const compare_fast_build = b.step("bench-compare-fast-build", "Build the OSAKA-only Guillotine comparison runner for rapid benchmarking");
    compare_fast_build.dependOn(&b.addInstallArtifact(compare_fast_exe, .{}).step);

    // Tier 2 versus Tier 3 (LLVM) microbenchmark (bench/tier3_bench.zig).
    const tier3_mod = b.createModule(.{
        .root_source_file = directory.path(b, "tier3_bench.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    tier3_mod.addImport("guillotine", evm);
    tier3_mod.addImport("bench_options", config.createModule());
    const tier3_exe = b.addExecutable(.{ .name = "guillotine-bench-tier3", .root_module = tier3_mod, .use_llvm = true });
    tier3_exe.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) tier3_exe.root_module.linkSystemLibrary("unwind", .{});
    const tier3_run = b.addRunArtifact(tier3_exe);
    tier3_run.setCwd(repository);
    tier3_run.has_side_effects = true;
    tier3_run.addPassthruArgs();
    const tier3_step = b.step("bench-tier3", "Compare Tier 2 with Tier 3 LLVM on contract workloads (needs -Dllvm-jit=true)");
    tier3_step.dependOn(&tier3_run.step);
    const tier3_build = b.step("bench-tier3-build", "Build the Tier 2 versus Tier 3 microbenchmark");
    tier3_build.dependOn(&b.addInstallArtifact(tier3_exe, .{}).step);

    // 100-block Ethereum mainnet replay benchmark (bench/blocks/main.zig)
    const blocks_mod = b.createModule(.{
        .root_source_file = directory.path(b, "blocks/main.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    blocks_mod.addImport("guillotine", evm);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        blocks_mod.addImport("voltaire", voltaire_mod);
    }
    const blocks_config = b.addOptions();
    blocks_config.addOption(bool, "keccak_cache", options.blocks.keccak_cache);
    blocks_config.addOption(bool, "minimal", options.blocks.minimal);
    blocks_mod.addImport("blocks_options", blocks_config.createModule());
    const blocks_exe = b.addExecutable(.{
        .name = "guillotine-bench-blocks",
        .root_module = if (options.blocks.object) |object| objectModule(b, blocks_mod, object, options.blocks.profile_runtime) else blocks_mod,
        .use_llvm = true,
    });
    blocks_exe.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) blocks_exe.root_module.linkSystemLibrary("unwind", .{});
    blocks_exe.link_emit_relocs = options.blocks.emit_relocs;
    // Clang's driver forces this symbol so the linker keeps the runtime's
    // constructor, which registers the at-exit profile writer.
    if (options.blocks.profile_runtime != null) blocks_exe.forceUndefinedSymbol("__llvm_profile_runtime");
    const blocks_run = b.addRunArtifact(blocks_exe);
    blocks_run.setCwd(repository);
    blocks_run.has_side_effects = true;
    blocks_run.addPassthruArgs();
    const blocks_step = b.step("bench-blocks", "Replay 100 pinned Ethereum mainnet blocks (ReleaseFast)");
    blocks_step.dependOn(&blocks_run.step);
    const blocks_build = b.step("bench-blocks-build", "Build the 100-block Ethereum mainnet replay benchmark");
    blocks_build.dependOn(&b.addInstallArtifact(blocks_exe, .{}).step);

    // Exact offline fusion rematcher, dynamic Tier-1 census analyzer, and n-gram miner (bench/fusion/main.zig)
    const fusion_sim_mod = b.createModule(.{
        .root_source_file = directory.path(b, "fusion/main.zig"),
        .target = options.target,
        .optimize = .ReleaseFast,
    });
    fusion_sim_mod.addImport("guillotine", evm);
    const fusion_sim_exe = b.addExecutable(.{
        .name = "guillotine-fusion-sim",
        .root_module = fusion_sim_mod,
        .use_llvm = true,
    });
    fusion_sim_exe.root_module.link_libc = true;
    const fusion_sim_run = b.addRunArtifact(fusion_sim_exe);
    fusion_sim_run.setCwd(repository);
    fusion_sim_run.has_side_effects = true;
    fusion_sim_run.addPassthruArgs();
    const fusion_sim_step = b.step("fusion-sim", "Run exact offline Tier 1 fusion rematcher, census, and n-gram miner");
    fusion_sim_step.dependOn(&fusion_sim_run.step);
    const fusion_sim_build = b.step("fusion-sim-build", "Build guillotine-fusion-sim binary");
    fusion_sim_build.dependOn(&b.addInstallArtifact(fusion_sim_exe, .{}).step);

    // Mainnet JIT heuristic false-hit / false-negative / oracle auditor (bench/blocks/jit_audit.zig)
    const jit_audit_mod = b.createModule(.{
        .root_source_file = directory.path(b, "blocks/jit_audit.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    jit_audit_mod.addImport("guillotine", evm);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        jit_audit_mod.addImport("voltaire", voltaire_mod);
    }
    jit_audit_mod.addImport("blocks_options", blocks_config.createModule());
    const jit_audit_exe = b.addExecutable(.{ .name = "guillotine-jit-audit", .root_module = jit_audit_mod, .use_llvm = true });
    jit_audit_exe.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) jit_audit_exe.root_module.linkSystemLibrary("unwind", .{});
    const jit_audit_run = b.addRunArtifact(jit_audit_exe);
    jit_audit_run.setCwd(repository);
    jit_audit_run.has_side_effects = true;
    jit_audit_run.addPassthruArgs();
    const jit_audit_step = b.step("bench-jit-audit", "Audit JIT heuristic false hits, false negatives, and oracle regret on mainnet blocks");
    jit_audit_step.dependOn(&jit_audit_run.step);
    const jit_audit_build = b.step("bench-jit-audit-build", "Build the mainnet JIT heuristic auditor");
    jit_audit_build.dependOn(&b.addInstallArtifact(jit_audit_exe, .{}).step);

    // C-ABI shared library for embedding Guillotine into alloy-rs/evm2 Criterion benchmarks
    const evm2_bridge_mod = b.createModule(.{
        .root_source_file = directory.path(b, "evm2_criterion_bridge.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    evm2_bridge_mod.addImport("guillotine", evm);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        evm2_bridge_mod.addImport("voltaire", voltaire_mod);
    }
    const evm2_bridge_lib = b.addLibrary(.{
        .name = "guillotine_evm2bench",
        .linkage = .dynamic,
        .root_module = evm2_bridge_mod,
        .use_llvm = true,
    });
    evm2_bridge_lib.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) evm2_bridge_lib.root_module.linkSystemLibrary("unwind", .{});
    const evm2_bridge_step = b.step("bench-evm2-bridge", "Build libguillotine_evm2bench.so (ReleaseFast)");
    evm2_bridge_step.dependOn(&b.addInstallArtifact(evm2_bridge_lib, .{}).step);
    // Component microbenchmark runner (bench/micro_bench.zig)
    const micro_mod = b.createModule(.{
        .root_source_file = directory.path(b, "micro_bench.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    micro_mod.addImport("guillotine", evm);
    if (evm.import_table.get("crypto")) |crypto_mod| {
        micro_mod.addImport("crypto", crypto_mod);
    }
    const micro_exe = b.addExecutable(.{ .name = "guillotine-micro-bench", .root_module = micro_mod, .use_llvm = true });
    micro_exe.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) micro_exe.root_module.linkSystemLibrary("unwind", .{});
    const micro_run = b.addRunArtifact(micro_exe);
    micro_run.setCwd(repository);
    micro_run.has_side_effects = true;
    micro_run.addPassthruArgs();
    const micro_step = b.step("bench-micro", "Run component microbenchmarks for hot subsystems (ReleaseFast)");
    micro_step.dependOn(&micro_run.step);
    const micro_build = b.step("bench-micro-build", "Build the component microbenchmark runner");
    micro_build.dependOn(&b.addInstallArtifact(micro_exe, .{}).step);

    const micro_test_mod = b.createModule(.{
        .root_source_file = directory.path(b, "micro_bench.zig"),
        .target = options.target,
        .optimize = .debug,
    });
    micro_test_mod.addImport("guillotine", options.evm);
    if (options.evm.import_table.get("crypto")) |crypto_mod| {
        micro_test_mod.addImport("crypto", crypto_mod);
    }
    const micro_tests = b.addTest(.{
        .root_module = micro_test_mod,
        .use_llvm = true,
    });
    micro_tests.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) micro_tests.root_module.linkSystemLibrary("unwind", .{});

    // In-process Rust benchmark suite bridges (ReleaseFast + ReleaseSafe)
    var safe_copies: std.AutoHashMap(*std.Build.Module, *std.Build.Module) = .init(b.allocator);
    defer safe_copies.deinit();
    const evm_safe = optimized(b, fast_source, .safe, archive, &safe_copies);

    const rust_bridge_fast_mod = b.createModule(.{
        .root_source_file = directory.path(b, "rust-suite/guillotine_bridge.zig"),
        .target = options.target,
        .optimize = .fast,
    });
    rust_bridge_fast_mod.addImport("guillotine", evm);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        rust_bridge_fast_mod.addImport("voltaire", voltaire_mod);
    }
    const rust_bridge_fast = b.addLibrary(.{
        .name = "guillotine_rust_suite_fast",
        .linkage = .dynamic,
        .root_module = rust_bridge_fast_mod,
        .use_llvm = true,
    });
    rust_bridge_fast.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) rust_bridge_fast.root_module.linkSystemLibrary("unwind", .{});

    const rust_bridge_safe_mod = b.createModule(.{
        .root_source_file = directory.path(b, "rust-suite/guillotine_bridge.zig"),
        .target = options.target,
        .optimize = .safe,
    });
    rust_bridge_safe_mod.addImport("guillotine", evm_safe);
    if (evm_safe.import_table.get("voltaire")) |voltaire_mod| {
        rust_bridge_safe_mod.addImport("voltaire", voltaire_mod);
    }
    const rust_bridge_safe = b.addLibrary(.{
        .name = "guillotine_rust_suite_safe",
        .linkage = .dynamic,
        .root_module = rust_bridge_safe_mod,
        .use_llvm = true,
    });
    rust_bridge_safe.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) rust_bridge_safe.root_module.linkSystemLibrary("unwind", .{});

    const rust_bridge_step = b.step("bench-rust-bridge", "Build ReleaseFast + ReleaseSafe C-ABI bridges for bench/rust-suite");
    rust_bridge_step.dependOn(&b.addInstallArtifact(rust_bridge_fast, .{}).step);
    rust_bridge_step.dependOn(&b.addInstallArtifact(rust_bridge_safe, .{}).step);

    // Multi-language CLI suite native Zig runner (bench/cli-suite/runners/guillotine-zig/main.zig)
    const cli_zig_mod = b.createModule(.{
        .root_source_file = directory.path(b, "cli-suite/runners/guillotine-zig/main.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    cli_zig_mod.addImport("guillotine", evm);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        cli_zig_mod.addImport("voltaire", voltaire_mod);
    }
    const cli_zig_exe = b.addExecutable(.{
        .name = "guillotine-cli-bench",
        .root_module = cli_zig_mod,
        .use_llvm = true,
    });
    cli_zig_exe.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) cli_zig_exe.root_module.linkSystemLibrary("unwind", .{});
    const cli_zig_step = b.step("bench-cli-zig", "Build native Zig CLI benchmark runner for bench/cli-suite");
    cli_zig_step.dependOn(&b.addInstallArtifact(cli_zig_exe, .{}).step);

    // Layer 2 (OP Stack / Base & Arbitrum) benchmark artifacts (bench/l2-suite/)
    const layer2_host_mod = b.createModule(.{
        .root_source_file = repository.path(b, "src/layer2/evm_host.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    layer2_host_mod.addImport("evm", evm);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        layer2_host_mod.addImport("voltaire", voltaire_mod);
    }

    const l2_bridge_mod = b.createModule(.{
        .root_source_file = directory.path(b, "l2-suite/guillotine_l2_bridge.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    l2_bridge_mod.addImport("evm", evm);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        l2_bridge_mod.addImport("voltaire", voltaire_mod);
    }
    l2_bridge_mod.addImport("layer2_host", layer2_host_mod);
    const l2_bridge_lib = b.addLibrary(.{
        .name = "guillotine_l2_bench",
        .linkage = .dynamic,
        .root_module = l2_bridge_mod,
        .use_llvm = true,
    });
    l2_bridge_lib.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) l2_bridge_lib.root_module.linkSystemLibrary("unwind", .{});
    const l2_bridge_step = b.step("bench-l2-bridge", "Build libguillotine_l2_bench.so for OP Stack / Base L2 benchmarks");
    l2_bridge_step.dependOn(&b.addInstallArtifact(l2_bridge_lib, .{}).step);

    const arb_bench_mod = b.createModule(.{
        .root_source_file = directory.path(b, "l2-suite/arbitrum_bench.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    arb_bench_mod.addImport("evm", evm);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        arb_bench_mod.addImport("voltaire", voltaire_mod);
    }
    arb_bench_mod.addImport("layer2_host", layer2_host_mod);
    const arb_bench_exe = b.addExecutable(.{
        .name = "guillotine-arbitrum-bench",
        .root_module = arb_bench_mod,
        .use_llvm = true,
    });
    arb_bench_exe.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) arb_bench_exe.root_module.linkSystemLibrary("unwind", .{});
    const arb_bench_step = b.step("bench-l2-arbitrum", "Build Arbitrum Nitro / ArbOS L2 benchmark runner");
    arb_bench_step.dependOn(&b.addInstallArtifact(arb_bench_exe, .{}).step);

    // Multi-chain EVM benchmarks (`bench/chains/`, ReleaseFast)
    const chains_pkg_mod = b.createModule(.{
        .root_source_file = repository.path(b, "src/chains_package.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    chains_pkg_mod.addImport("evm", evm);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        chains_pkg_mod.addImport("voltaire", voltaire_mod);
    }
    if (evm.import_table.get("precompiles")) |precompiles_mod| {
        chains_pkg_mod.addImport("precompiles", precompiles_mod);
    }

    const poly_bench_mod = b.createModule(.{
        .root_source_file = directory.path(b, "chains/polygon/bench_polygon.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    poly_bench_mod.addImport("evm", evm);
    poly_bench_mod.addImport("chains", chains_pkg_mod);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        poly_bench_mod.addImport("voltaire", voltaire_mod);
    }
    const poly_bench_exe = b.addExecutable(.{
        .name = "guillotine-bench-polygon",
        .root_module = poly_bench_mod,
        .use_llvm = true,
    });
    poly_bench_exe.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) poly_bench_exe.root_module.linkSystemLibrary("unwind", .{});
    const poly_bench_run = b.addRunArtifact(poly_bench_exe);
    poly_bench_run.setCwd(repository);
    poly_bench_run.has_side_effects = true;
    poly_bench_run.addPassthruArgs();
    const poly_bench_step = b.step("bench-chain-polygon", "Run Polygon PoS multi-config benchmark (ReleaseFast)");
    poly_bench_step.dependOn(&poly_bench_run.step);
    const chains_bench_step = b.step("bench-chains", "Run all multi-chain EVM benchmarks (ReleaseFast)");
    // `bench-chains` gets its own run steps (see `orderChainRuns`), so running
    // a single chain does not build the others.
    var chain_exes: std.ArrayList(*std.Build.Step.Compile) = .empty;
    var chain_bridges: std.ArrayList(*std.Build.Step) = .empty;
    chain_exes.append(b.allocator, poly_bench_exe) catch @panic("OOM");

    const builtins_bench_mod = b.createModule(.{
        .root_source_file = directory.path(b, "chains/builtins/bench_builtins.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    builtins_bench_mod.addImport("evm", evm);
    builtins_bench_mod.addImport("chains", chains_pkg_mod);
    builtins_bench_mod.addImport("layer2_host", layer2_host_mod);
    if (evm.import_table.get("voltaire")) |voltaire_mod| builtins_bench_mod.addImport("voltaire", voltaire_mod);

    for ([_][]const u8{ "ethereum", "base", "arbitrum" }) |slug| {
        const bench_mod = b.createModule(.{
            .root_source_file = directory.path(b, b.fmt("chains/{s}/bench_{s}.zig", .{ slug, slug })),
            .target = options.target,
            .optimize = options.optimize,
            .link_libc = true,
        });
        bench_mod.addImport("bench_builtins", builtins_bench_mod);
        if (options.target.result.os.tag == .linux) bench_mod.linkSystemLibrary("unwind", .{});
        const chain_exe = b.addExecutable(.{
            .name = b.fmt("guillotine-bench-{s}", .{slug}),
            .root_module = bench_mod,
            .use_llvm = true,
        });
        const chain_run = b.addRunArtifact(chain_exe);
        chain_run.setCwd(repository);
        chain_run.has_side_effects = true;
        chain_run.addPassthruArgs();
        b.step(b.fmt("bench-chain-{s}", .{slug}), b.fmt("Run {s} seven-profile benchmark", .{slug})).dependOn(&chain_run.step);
        chain_exes.append(b.allocator, chain_exe) catch @panic("OOM");

        const bridge_mod = b.createModule(.{
            .root_source_file = directory.path(b, b.fmt("chains/{s}/guillotine_{s}_bridge.zig", .{ slug, slug })),
            .target = options.target,
            .optimize = options.optimize,
            .link_libc = true,
        });
        bridge_mod.addImport("bench_builtins", builtins_bench_mod);
        if (options.target.result.os.tag == .linux) bridge_mod.linkSystemLibrary("unwind", .{});
        const bridge_lib = b.addLibrary(.{
            .name = b.fmt("guillotine_{s}_bench", .{slug}),
            .root_module = bridge_mod,
            .linkage = .dynamic,
            .use_llvm = true,
        });
        const bridge_step = b.step(b.fmt("bench-chain-{s}-bridge", .{slug}), b.fmt("Build {s} cross-EVM bridge", .{slug}));
        bridge_step.dependOn(&b.addInstallArtifact(bridge_lib, .{}).step);
        chain_bridges.append(b.allocator, bridge_step) catch @panic("OOM");
    }

    const poly_bridge_mod = b.createModule(.{
        .root_source_file = directory.path(b, "chains/polygon/guillotine_polygon_bridge.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    poly_bridge_mod.addImport("evm", evm);
    poly_bridge_mod.addImport("chains", chains_pkg_mod);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        poly_bridge_mod.addImport("voltaire", voltaire_mod);
    }
    const poly_bridge_lib = b.addLibrary(.{
        .name = "guillotine_polygon_bench",
        .linkage = .dynamic,
        .root_module = poly_bridge_mod,
        .use_llvm = true,
    });
    poly_bridge_lib.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) poly_bridge_lib.root_module.linkSystemLibrary("unwind", .{});
    const poly_bridge_step = b.step("bench-chain-polygon-bridge", "Build libguillotine_polygon_bench shared library for cross-EVM comparison");
    poly_bridge_step.dependOn(&b.addInstallArtifact(poly_bridge_lib, .{}).step);
    const tempo_bench_mod = b.createModule(.{
        .root_source_file = directory.path(b, "chains/tempo/bench_tempo.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    tempo_bench_mod.addImport("evm", evm);
    tempo_bench_mod.addImport("chains", chains_pkg_mod);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        tempo_bench_mod.addImport("voltaire", voltaire_mod);
    }
    const tempo_bench_exe = b.addExecutable(.{
        .name = "guillotine-bench-tempo",
        .root_module = tempo_bench_mod,
        .use_llvm = true,
    });
    tempo_bench_exe.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) tempo_bench_exe.root_module.linkSystemLibrary("unwind", .{});
    const tempo_bench_run = b.addRunArtifact(tempo_bench_exe);
    tempo_bench_run.setCwd(repository);
    tempo_bench_run.has_side_effects = true;
    tempo_bench_run.addPassthruArgs();
    const tempo_bench_step = b.step("bench-chain-tempo", "Run Tempo multi-config benchmark (ReleaseFast)");
    tempo_bench_step.dependOn(&tempo_bench_run.step);
    chain_exes.append(b.allocator, tempo_bench_exe) catch @panic("OOM");

    const tempo_bridge_mod = b.createModule(.{
        .root_source_file = directory.path(b, "chains/tempo/guillotine_tempo_bridge.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    tempo_bridge_mod.addImport("evm", evm);
    tempo_bridge_mod.addImport("chains", chains_pkg_mod);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        tempo_bridge_mod.addImport("voltaire", voltaire_mod);
    }
    const tempo_bridge_lib = b.addLibrary(.{
        .name = "guillotine_tempo_bench",
        .linkage = .dynamic,
        .root_module = tempo_bridge_mod,
        .use_llvm = true,
    });
    tempo_bridge_lib.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) tempo_bridge_lib.root_module.linkSystemLibrary("unwind", .{});
    const tempo_bridge_step = b.step("bench-chain-tempo-bridge", "Build libguillotine_tempo_bench shared library for cross-EVM comparison");
    tempo_bridge_step.dependOn(&b.addInstallArtifact(tempo_bridge_lib, .{}).step);
    const worldchain_bench_mod = b.createModule(.{
        .root_source_file = directory.path(b, "chains/worldchain/bench_worldchain.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    worldchain_bench_mod.addImport("evm", evm);
    worldchain_bench_mod.addImport("chains", chains_pkg_mod);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        worldchain_bench_mod.addImport("voltaire", voltaire_mod);
    }
    const worldchain_bench_exe = b.addExecutable(.{
        .name = "guillotine-bench-worldchain",
        .root_module = worldchain_bench_mod,
        .use_llvm = true,
    });
    worldchain_bench_exe.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) worldchain_bench_exe.root_module.linkSystemLibrary("unwind", .{});
    const worldchain_bench_run = b.addRunArtifact(worldchain_bench_exe);
    worldchain_bench_run.setCwd(repository);
    worldchain_bench_run.has_side_effects = true;
    worldchain_bench_run.addPassthruArgs();
    const worldchain_bench_step = b.step("bench-chain-worldchain", "Run World Chain multi-config benchmark (ReleaseFast)");
    worldchain_bench_step.dependOn(&worldchain_bench_run.step);
    chain_exes.append(b.allocator, worldchain_bench_exe) catch @panic("OOM");

    const worldchain_bridge_mod = b.createModule(.{
        .root_source_file = directory.path(b, "chains/worldchain/guillotine_worldchain_bridge.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    worldchain_bridge_mod.addImport("evm", evm);
    worldchain_bridge_mod.addImport("chains", chains_pkg_mod);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        worldchain_bridge_mod.addImport("voltaire", voltaire_mod);
    }
    const worldchain_bridge_lib = b.addLibrary(.{
        .name = "guillotine_worldchain_bench",
        .linkage = .dynamic,
        .root_module = worldchain_bridge_mod,
        .use_llvm = true,
    });
    worldchain_bridge_lib.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) worldchain_bridge_lib.root_module.linkSystemLibrary("unwind", .{});
    const worldchain_bridge_step = b.step("bench-chain-worldchain-bridge", "Build libguillotine_worldchain_bench shared library for cross-EVM comparison");
    worldchain_bridge_step.dependOn(&b.addInstallArtifact(worldchain_bridge_lib, .{}).step);

    const rh_bench_mod = b.createModule(.{
        .root_source_file = directory.path(b, "chains/robinhood/bench_robinhood.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    rh_bench_mod.addImport("evm", evm);
    rh_bench_mod.addImport("chains", chains_pkg_mod);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        rh_bench_mod.addImport("voltaire", voltaire_mod);
    }
    const rh_bench_exe = b.addExecutable(.{
        .name = "guillotine-bench-robinhood",
        .root_module = rh_bench_mod,
        .use_llvm = true,
    });
    rh_bench_exe.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) rh_bench_exe.root_module.linkSystemLibrary("unwind", .{});
    const rh_bench_run = b.addRunArtifact(rh_bench_exe);
    rh_bench_run.setCwd(repository);
    rh_bench_run.has_side_effects = true;
    rh_bench_run.addPassthruArgs();
    const rh_bench_step = b.step("bench-chain-robinhood", "Run Robinhood Chain multi-config benchmark (ReleaseFast)");
    rh_bench_step.dependOn(&rh_bench_run.step);
    chain_exes.append(b.allocator, rh_bench_exe) catch @panic("OOM");

    const rh_bridge_mod = b.createModule(.{
        .root_source_file = directory.path(b, "chains/robinhood/guillotine_robinhood_bridge.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    rh_bridge_mod.addImport("evm", evm);
    rh_bridge_mod.addImport("chains", chains_pkg_mod);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        rh_bridge_mod.addImport("voltaire", voltaire_mod);
    }
    const rh_bridge_lib = b.addLibrary(.{
        .name = "guillotine_robinhood_bench",
        .linkage = .dynamic,
        .root_module = rh_bridge_mod,
        .use_llvm = true,
    });
    rh_bridge_lib.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) rh_bridge_lib.root_module.linkSystemLibrary("unwind", .{});
    const rh_bridge_step = b.step("bench-chain-robinhood-bridge", "Build libguillotine_robinhood_bench shared library for cross-EVM comparison");
    rh_bridge_step.dependOn(&b.addInstallArtifact(rh_bridge_lib, .{}).step);
    const hyper_bench_mod = b.createModule(.{
        .root_source_file = directory.path(b, "chains/hyperevm/bench_hyperevm.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    hyper_bench_mod.addImport("evm", evm);
    hyper_bench_mod.addImport("chains", chains_pkg_mod);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        hyper_bench_mod.addImport("voltaire", voltaire_mod);
    }
    const hyper_bench_exe = b.addExecutable(.{
        .name = "guillotine-bench-hyperevm",
        .root_module = hyper_bench_mod,
        .use_llvm = true,
    });
    hyper_bench_exe.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) hyper_bench_exe.root_module.linkSystemLibrary("unwind", .{});
    const hyper_bench_run = b.addRunArtifact(hyper_bench_exe);
    hyper_bench_run.setCwd(repository);
    hyper_bench_run.has_side_effects = true;
    hyper_bench_run.addPassthruArgs();
    const hyper_bench_step = b.step("bench-chain-hyperevm", "Run HyperEVM (Hyperliquid) multi-config benchmark (ReleaseFast)");
    hyper_bench_step.dependOn(&hyper_bench_run.step);
    chain_exes.append(b.allocator, hyper_bench_exe) catch @panic("OOM");

    const hyper_bridge_mod = b.createModule(.{
        .root_source_file = directory.path(b, "chains/hyperevm/guillotine_hyperevm_bridge.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    hyper_bridge_mod.addImport("evm", evm);
    hyper_bridge_mod.addImport("chains", chains_pkg_mod);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        hyper_bridge_mod.addImport("voltaire", voltaire_mod);
    }
    const hyper_bridge_lib = b.addLibrary(.{
        .name = "guillotine_hyperevm_bench",
        .linkage = .dynamic,
        .root_module = hyper_bridge_mod,
        .use_llvm = true,
    });
    hyper_bridge_lib.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) hyper_bridge_lib.root_module.linkSystemLibrary("unwind", .{});
    const hyper_bridge_step = b.step("bench-chain-hyperevm-bridge", "Build libguillotine_hyperevm_bench shared library for cross-EVM comparison");
    hyper_bridge_step.dependOn(&b.addInstallArtifact(hyper_bridge_lib, .{}).step);

    const flare_bench_mod = b.createModule(.{
        .root_source_file = directory.path(b, "chains/flare/bench_flare.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    flare_bench_mod.addImport("evm", evm);
    flare_bench_mod.addImport("chains", chains_pkg_mod);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        flare_bench_mod.addImport("voltaire", voltaire_mod);
    }
    const flare_bench_exe = b.addExecutable(.{
        .name = "guillotine-bench-flare",
        .root_module = flare_bench_mod,
        .use_llvm = true,
    });
    flare_bench_exe.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) flare_bench_exe.root_module.linkSystemLibrary("unwind", .{});
    const flare_bench_run = b.addRunArtifact(flare_bench_exe);
    flare_bench_run.setCwd(repository);
    flare_bench_run.has_side_effects = true;
    flare_bench_run.addPassthruArgs();
    const flare_bench_step = b.step("bench-chain-flare", "Run Flare multi-config benchmark (ReleaseFast)");
    flare_bench_step.dependOn(&flare_bench_run.step);
    chain_exes.append(b.allocator, flare_bench_exe) catch @panic("OOM");

    const flare_bridge_mod = b.createModule(.{
        .root_source_file = directory.path(b, "chains/flare/guillotine_flare_bridge.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    flare_bridge_mod.addImport("evm", evm);
    flare_bridge_mod.addImport("chains", chains_pkg_mod);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        flare_bridge_mod.addImport("voltaire", voltaire_mod);
    }
    const flare_bridge_lib = b.addLibrary(.{
        .name = "guillotine_flare_bench",
        .linkage = .dynamic,
        .root_module = flare_bridge_mod,
        .use_llvm = true,
    });
    flare_bridge_lib.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) flare_bridge_lib.root_module.linkSystemLibrary("unwind", .{});
    const flare_bridge_step = b.step("bench-chain-flare-bridge", "Build libguillotine_flare_bench shared library for cross-EVM comparison");
    flare_bridge_step.dependOn(&b.addInstallArtifact(flare_bridge_lib, .{}).step);

    const ava_bench_mod = b.createModule(.{
        .root_source_file = directory.path(b, "chains/avalanche/bench_avalanche.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    ava_bench_mod.addImport("evm", evm);
    ava_bench_mod.addImport("chains", chains_pkg_mod);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        ava_bench_mod.addImport("voltaire", voltaire_mod);
    }
    const ava_bench_exe = b.addExecutable(.{
        .name = "guillotine-bench-avalanche",
        .root_module = ava_bench_mod,
        .use_llvm = true,
    });
    ava_bench_exe.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) ava_bench_exe.root_module.linkSystemLibrary("unwind", .{});
    const ava_bench_run = b.addRunArtifact(ava_bench_exe);
    ava_bench_run.setCwd(repository);
    ava_bench_run.has_side_effects = true;
    ava_bench_run.addPassthruArgs();
    const ava_bench_step = b.step("bench-chain-avalanche", "Run Avalanche C-Chain multi-config benchmark (ReleaseFast)");
    ava_bench_step.dependOn(&ava_bench_run.step);
    chain_exes.append(b.allocator, ava_bench_exe) catch @panic("OOM");

    const ava_bridge_mod = b.createModule(.{
        .root_source_file = directory.path(b, "chains/avalanche/guillotine_avalanche_bridge.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    ava_bridge_mod.addImport("evm", evm);
    ava_bridge_mod.addImport("chains", chains_pkg_mod);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        ava_bridge_mod.addImport("voltaire", voltaire_mod);
    }
    const ava_bridge_lib = b.addLibrary(.{
        .name = "guillotine_avalanche_bench",
        .linkage = .dynamic,
        .root_module = ava_bridge_mod,
        .use_llvm = true,
    });
    ava_bridge_lib.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) ava_bridge_lib.root_module.linkSystemLibrary("unwind", .{});
    const ava_bridge_step = b.step("bench-chain-avalanche-bridge", "Build libguillotine_avalanche_bench shared library for cross-EVM comparison");
    ava_bridge_step.dependOn(&b.addInstallArtifact(ava_bridge_lib, .{}).step);

    const bsc_bench_mod = b.createModule(.{
        .root_source_file = directory.path(b, "chains/bsc/bench_bsc.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    bsc_bench_mod.addImport("evm", evm);
    bsc_bench_mod.addImport("chains", chains_pkg_mod);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        bsc_bench_mod.addImport("voltaire", voltaire_mod);
    }
    const bsc_bench_exe = b.addExecutable(.{
        .name = "guillotine-bench-bsc",
        .root_module = bsc_bench_mod,
        .use_llvm = true,
    });
    bsc_bench_exe.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) bsc_bench_exe.root_module.linkSystemLibrary("unwind", .{});
    const bsc_bench_run = b.addRunArtifact(bsc_bench_exe);
    bsc_bench_run.setCwd(repository);
    bsc_bench_run.has_side_effects = true;
    bsc_bench_run.addPassthruArgs();
    const bsc_bench_step = b.step("bench-chain-bsc", "Run BNB Smart Chain multi-config benchmark (ReleaseFast)");
    bsc_bench_step.dependOn(&bsc_bench_run.step);
    chain_exes.append(b.allocator, bsc_bench_exe) catch @panic("OOM");

    const bsc_bridge_mod = b.createModule(.{
        .root_source_file = directory.path(b, "chains/bsc/guillotine_bsc_bridge.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    bsc_bridge_mod.addImport("evm", evm);
    bsc_bridge_mod.addImport("chains", chains_pkg_mod);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        bsc_bridge_mod.addImport("voltaire", voltaire_mod);
    }
    const bsc_bridge_lib = b.addLibrary(.{
        .name = "guillotine_bsc_bench",
        .linkage = .dynamic,
        .root_module = bsc_bridge_mod,
        .use_llvm = true,
    });
    bsc_bridge_lib.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) bsc_bridge_lib.root_module.linkSystemLibrary("unwind", .{});
    const bsc_bridge_step = b.step("bench-chain-bsc-bridge", "Build libguillotine_bsc_bench shared library for cross-EVM comparison");
    bsc_bridge_step.dependOn(&b.addInstallArtifact(bsc_bridge_lib, .{}).step);
    const gnosis_bench_mod = b.createModule(.{
        .root_source_file = directory.path(b, "chains/gnosis/bench_gnosis.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    gnosis_bench_mod.addImport("evm", evm);
    gnosis_bench_mod.addImport("chains", chains_pkg_mod);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        gnosis_bench_mod.addImport("voltaire", voltaire_mod);
    }
    const gnosis_bench_exe = b.addExecutable(.{
        .name = "guillotine-bench-gnosis",
        .root_module = gnosis_bench_mod,
        .use_llvm = true,
    });
    gnosis_bench_exe.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) gnosis_bench_exe.root_module.linkSystemLibrary("unwind", .{});
    const gnosis_bench_run = b.addRunArtifact(gnosis_bench_exe);
    gnosis_bench_run.setCwd(repository);
    gnosis_bench_run.has_side_effects = true;
    gnosis_bench_run.addPassthruArgs();
    const gnosis_bench_step = b.step("bench-chain-gnosis", "Run Gnosis Chain multi-config benchmark (ReleaseFast)");
    gnosis_bench_step.dependOn(&gnosis_bench_run.step);
    chain_exes.append(b.allocator, gnosis_bench_exe) catch @panic("OOM");

    const gnosis_bridge_mod = b.createModule(.{
        .root_source_file = directory.path(b, "chains/gnosis/guillotine_gnosis_bridge.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    gnosis_bridge_mod.addImport("evm", evm);
    gnosis_bridge_mod.addImport("chains", chains_pkg_mod);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        gnosis_bridge_mod.addImport("voltaire", voltaire_mod);
    }
    const gnosis_bridge_lib = b.addLibrary(.{
        .name = "guillotine_gnosis_bench",
        .linkage = .dynamic,
        .root_module = gnosis_bridge_mod,
        .use_llvm = true,
    });
    gnosis_bridge_lib.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) gnosis_bridge_lib.root_module.linkSystemLibrary("unwind", .{});
    const gnosis_bridge_step = b.step("bench-chain-gnosis-bridge", "Build libguillotine_gnosis_bench shared library for cross-EVM comparison");
    gnosis_bridge_step.dependOn(&b.addInstallArtifact(gnosis_bridge_lib, .{}).step);
    const monad_bench_mod = b.createModule(.{
        .root_source_file = directory.path(b, "chains/monad/bench_monad.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    monad_bench_mod.addImport("evm", evm);
    monad_bench_mod.addImport("chains", chains_pkg_mod);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        monad_bench_mod.addImport("voltaire", voltaire_mod);
    }
    const monad_bench_exe = b.addExecutable(.{
        .name = "guillotine-bench-monad",
        .root_module = monad_bench_mod,
        .use_llvm = true,
    });
    monad_bench_exe.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) monad_bench_exe.root_module.linkSystemLibrary("unwind", .{});
    const monad_bench_run = b.addRunArtifact(monad_bench_exe);
    monad_bench_run.setCwd(repository);
    monad_bench_run.has_side_effects = true;
    monad_bench_run.addPassthruArgs();
    const monad_bench_step = b.step("bench-chain-monad", "Run Monad multi-config benchmark (ReleaseFast)");
    monad_bench_step.dependOn(&monad_bench_run.step);
    chain_exes.append(b.allocator, monad_bench_exe) catch @panic("OOM");

    const monad_bridge_mod = b.createModule(.{
        .root_source_file = directory.path(b, "chains/monad/guillotine_monad_bridge.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    monad_bridge_mod.addImport("evm", evm);
    monad_bridge_mod.addImport("chains", chains_pkg_mod);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        monad_bridge_mod.addImport("voltaire", voltaire_mod);
    }
    const monad_bridge_lib = b.addLibrary(.{
        .name = "guillotine_monad_bench",
        .linkage = .dynamic,
        .root_module = monad_bridge_mod,
        .use_llvm = true,
    });
    monad_bridge_lib.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) monad_bridge_lib.root_module.linkSystemLibrary("unwind", .{});
    const monad_bridge_step = b.step("bench-chain-monad-bridge", "Build libguillotine_monad_bench shared library for cross-EVM comparison");
    monad_bridge_step.dependOn(&b.addInstallArtifact(monad_bridge_lib, .{}).step);
    const plasma_bench_mod = b.createModule(.{
        .root_source_file = directory.path(b, "chains/plasma/bench_plasma.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    plasma_bench_mod.addImport("evm", evm);
    plasma_bench_mod.addImport("chains", chains_pkg_mod);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        plasma_bench_mod.addImport("voltaire", voltaire_mod);
    }
    const plasma_bench_exe = b.addExecutable(.{
        .name = "guillotine-bench-plasma",
        .root_module = plasma_bench_mod,
        .use_llvm = true,
    });
    plasma_bench_exe.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) plasma_bench_exe.root_module.linkSystemLibrary("unwind", .{});
    const plasma_bench_run = b.addRunArtifact(plasma_bench_exe);
    plasma_bench_run.setCwd(repository);
    plasma_bench_run.has_side_effects = true;
    plasma_bench_run.addPassthruArgs();
    const plasma_bench_step = b.step("bench-chain-plasma", "Run Plasma multi-config benchmark (ReleaseFast)");
    plasma_bench_step.dependOn(&plasma_bench_run.step);
    chain_exes.append(b.allocator, plasma_bench_exe) catch @panic("OOM");

    const plasma_bridge_mod = b.createModule(.{
        .root_source_file = directory.path(b, "chains/plasma/guillotine_plasma_bridge.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    plasma_bridge_mod.addImport("evm", evm);
    plasma_bridge_mod.addImport("chains", chains_pkg_mod);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        plasma_bridge_mod.addImport("voltaire", voltaire_mod);
    }
    const plasma_bridge_lib = b.addLibrary(.{
        .name = "guillotine_plasma_bench",
        .linkage = .dynamic,
        .root_module = plasma_bridge_mod,
        .use_llvm = true,
    });
    plasma_bridge_lib.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) plasma_bridge_lib.root_module.linkSystemLibrary("unwind", .{});
    const plasma_bridge_step = b.step("bench-chain-plasma-bridge", "Build libguillotine_plasma_bench shared library for cross-EVM comparison");
    plasma_bridge_step.dependOn(&b.addInstallArtifact(plasma_bridge_lib, .{}).step);

    const xlayer_bench_mod = b.createModule(.{
        .root_source_file = directory.path(b, "chains/xlayer/bench_xlayer.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    xlayer_bench_mod.addImport("evm", evm);
    xlayer_bench_mod.addImport("chains", chains_pkg_mod);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        xlayer_bench_mod.addImport("voltaire", voltaire_mod);
    }
    const xlayer_bench_exe = b.addExecutable(.{
        .name = "guillotine-bench-xlayer",
        .root_module = xlayer_bench_mod,
        .use_llvm = true,
    });
    xlayer_bench_exe.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) xlayer_bench_exe.root_module.linkSystemLibrary("unwind", .{});
    const xlayer_bench_run = b.addRunArtifact(xlayer_bench_exe);
    xlayer_bench_run.setCwd(repository);
    xlayer_bench_run.has_side_effects = true;
    xlayer_bench_run.addPassthruArgs();
    const xlayer_bench_step = b.step("bench-chain-xlayer", "Run X Layer multi-config benchmark (ReleaseFast)");
    xlayer_bench_step.dependOn(&xlayer_bench_run.step);
    chain_exes.append(b.allocator, xlayer_bench_exe) catch @panic("OOM");

    const xlayer_bridge_mod = b.createModule(.{
        .root_source_file = directory.path(b, "chains/xlayer/guillotine_xlayer_bridge.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    xlayer_bridge_mod.addImport("evm", evm);
    xlayer_bridge_mod.addImport("chains", chains_pkg_mod);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        xlayer_bridge_mod.addImport("voltaire", voltaire_mod);
    }
    const xlayer_bridge_lib = b.addLibrary(.{
        .name = "guillotine_xlayer_bench",
        .linkage = .dynamic,
        .root_module = xlayer_bridge_mod,
        .use_llvm = true,
    });
    xlayer_bridge_lib.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) xlayer_bridge_lib.root_module.linkSystemLibrary("unwind", .{});
    const xlayer_bridge_step = b.step("bench-chain-xlayer-bridge", "Build libguillotine_xlayer_bench shared library for cross-EVM comparison");
    xlayer_bridge_step.dependOn(&b.addInstallArtifact(xlayer_bridge_lib, .{}).step);

    const cronos_bench_mod = b.createModule(.{
        .root_source_file = directory.path(b, "chains/cronos/bench_cronos.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    cronos_bench_mod.addImport("evm", evm);
    cronos_bench_mod.addImport("chains", chains_pkg_mod);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        cronos_bench_mod.addImport("voltaire", voltaire_mod);
    }
    const cronos_bench_exe = b.addExecutable(.{
        .name = "guillotine-bench-cronos",
        .root_module = cronos_bench_mod,
        .use_llvm = true,
    });
    cronos_bench_exe.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) cronos_bench_exe.root_module.linkSystemLibrary("unwind", .{});
    const cronos_bench_run = b.addRunArtifact(cronos_bench_exe);
    cronos_bench_run.setCwd(repository);
    cronos_bench_run.has_side_effects = true;
    cronos_bench_run.addPassthruArgs();
    const cronos_bench_step = b.step("bench-chain-cronos", "Run Cronos multi-config benchmark (ReleaseFast)");
    cronos_bench_step.dependOn(&cronos_bench_run.step);
    chain_exes.append(b.allocator, cronos_bench_exe) catch @panic("OOM");

    const cronos_bridge_mod = b.createModule(.{
        .root_source_file = directory.path(b, "chains/cronos/guillotine_cronos_bridge.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    cronos_bridge_mod.addImport("evm", evm);
    cronos_bridge_mod.addImport("chains", chains_pkg_mod);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        cronos_bridge_mod.addImport("voltaire", voltaire_mod);
    }
    const cronos_bridge_lib = b.addLibrary(.{
        .name = "guillotine_cronos_bench",
        .linkage = .dynamic,
        .root_module = cronos_bridge_mod,
        .use_llvm = true,
    });
    cronos_bridge_lib.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) cronos_bridge_lib.root_module.linkSystemLibrary("unwind", .{});
    const cronos_bridge_step = b.step("bench-chain-cronos-bridge", "Build libguillotine_cronos_bench shared library for cross-EVM comparison");
    cronos_bridge_step.dependOn(&b.addInstallArtifact(cronos_bridge_lib, .{}).step);

    const arc_bench_mod = b.createModule(.{
        .root_source_file = directory.path(b, "chains/arc/bench_arc.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    arc_bench_mod.addImport("evm", evm);
    arc_bench_mod.addImport("chains", chains_pkg_mod);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        arc_bench_mod.addImport("voltaire", voltaire_mod);
    }
    const arc_bench_exe = b.addExecutable(.{
        .name = "guillotine-bench-arc",
        .root_module = arc_bench_mod,
        .use_llvm = true,
    });
    arc_bench_exe.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) arc_bench_exe.root_module.linkSystemLibrary("unwind", .{});
    const arc_bench_run = b.addRunArtifact(arc_bench_exe);
    arc_bench_run.setCwd(repository);
    arc_bench_run.has_side_effects = true;
    arc_bench_run.addPassthruArgs();
    const arc_bench_step = b.step("bench-chain-arc", "Run Arc (Circle) multi-config benchmark (ReleaseFast)");
    arc_bench_step.dependOn(&arc_bench_run.step);
    chain_exes.append(b.allocator, arc_bench_exe) catch @panic("OOM");

    const arc_bridge_mod = b.createModule(.{
        .root_source_file = directory.path(b, "chains/arc/guillotine_arc_bridge.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    arc_bridge_mod.addImport("evm", evm);
    arc_bridge_mod.addImport("chains", chains_pkg_mod);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        arc_bridge_mod.addImport("voltaire", voltaire_mod);
    }
    const arc_bridge_lib = b.addLibrary(.{
        .name = "guillotine_arc_bench",
        .linkage = .dynamic,
        .root_module = arc_bridge_mod,
        .use_llvm = true,
    });
    arc_bridge_lib.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) arc_bridge_lib.root_module.linkSystemLibrary("unwind", .{});
    const arc_bridge_step = b.step("bench-chain-arc-bridge", "Build libguillotine_arc_bench shared library for cross-EVM comparison");
    arc_bridge_step.dependOn(&b.addInstallArtifact(arc_bridge_lib, .{}).step);
    const ink_bench_mod = b.createModule(.{
        .root_source_file = directory.path(b, "chains/ink/bench_ink.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    ink_bench_mod.addImport("evm", evm);
    ink_bench_mod.addImport("chains", chains_pkg_mod);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        ink_bench_mod.addImport("voltaire", voltaire_mod);
    }
    const ink_bench_exe = b.addExecutable(.{
        .name = "guillotine-bench-ink",
        .root_module = ink_bench_mod,
        .use_llvm = true,
    });
    ink_bench_exe.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) ink_bench_exe.root_module.linkSystemLibrary("unwind", .{});
    const ink_bench_run = b.addRunArtifact(ink_bench_exe);
    ink_bench_run.setCwd(repository);
    ink_bench_run.has_side_effects = true;
    ink_bench_run.addPassthruArgs();
    const ink_bench_step = b.step("bench-chain-ink", "Run Ink multi-config benchmark (ReleaseFast)");
    ink_bench_step.dependOn(&ink_bench_run.step);
    chain_exes.append(b.allocator, ink_bench_exe) catch @panic("OOM");

    const ink_bridge_mod = b.createModule(.{
        .root_source_file = directory.path(b, "chains/ink/guillotine_ink_bridge.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    ink_bridge_mod.addImport("evm", evm);
    ink_bridge_mod.addImport("chains", chains_pkg_mod);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        ink_bridge_mod.addImport("voltaire", voltaire_mod);
    }
    const ink_bridge_lib = b.addLibrary(.{
        .name = "guillotine_ink_bench",
        .linkage = .dynamic,
        .root_module = ink_bridge_mod,
        .use_llvm = true,
    });
    ink_bridge_lib.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) ink_bridge_lib.root_module.linkSystemLibrary("unwind", .{});
    const ink_bridge_step = b.step("bench-chain-ink-bridge", "Build libguillotine_ink_bench shared library for cross-EVM comparison");
    ink_bridge_step.dependOn(&b.addInstallArtifact(ink_bridge_lib, .{}).step);

    const mantle_bench_mod = b.createModule(.{
        .root_source_file = directory.path(b, "chains/mantle/bench_mantle.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    mantle_bench_mod.addImport("evm", evm);
    mantle_bench_mod.addImport("chains", chains_pkg_mod);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        mantle_bench_mod.addImport("voltaire", voltaire_mod);
    }
    const mantle_bench_exe = b.addExecutable(.{
        .name = "guillotine-bench-mantle",
        .root_module = mantle_bench_mod,
        .use_llvm = true,
    });
    mantle_bench_exe.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) mantle_bench_exe.root_module.linkSystemLibrary("unwind", .{});
    const mantle_bench_run = b.addRunArtifact(mantle_bench_exe);
    mantle_bench_run.setCwd(repository);
    mantle_bench_run.has_side_effects = true;
    mantle_bench_run.addPassthruArgs();
    const mantle_bench_step = b.step("bench-chain-mantle", "Run Mantle multi-config benchmark (ReleaseFast)");
    mantle_bench_step.dependOn(&mantle_bench_run.step);
    chain_exes.append(b.allocator, mantle_bench_exe) catch @panic("OOM");

    const mantle_bridge_mod = b.createModule(.{
        .root_source_file = directory.path(b, "chains/mantle/guillotine_mantle_bridge.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    mantle_bridge_mod.addImport("evm", evm);
    mantle_bridge_mod.addImport("chains", chains_pkg_mod);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        mantle_bridge_mod.addImport("voltaire", voltaire_mod);
    }
    const mantle_bridge_lib = b.addLibrary(.{
        .name = "guillotine_mantle_bench",
        .linkage = .dynamic,
        .root_module = mantle_bridge_mod,
        .use_llvm = true,
    });
    mantle_bridge_lib.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) mantle_bridge_lib.root_module.linkSystemLibrary("unwind", .{});
    const mantle_bridge_step = b.step("bench-chain-mantle-bridge", "Build libguillotine_mantle_bench shared library for cross-EVM comparison");
    mantle_bridge_step.dependOn(&b.addInstallArtifact(mantle_bridge_lib, .{}).step);

    const opm_bench_mod = b.createModule(.{
        .root_source_file = directory.path(b, "chains/op_mainnet/bench_op_mainnet.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    opm_bench_mod.addImport("evm", evm);
    opm_bench_mod.addImport("chains", chains_pkg_mod);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        opm_bench_mod.addImport("voltaire", voltaire_mod);
    }
    const opm_bench_exe = b.addExecutable(.{
        .name = "guillotine-bench-op_mainnet",
        .root_module = opm_bench_mod,
        .use_llvm = true,
    });
    opm_bench_exe.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) opm_bench_exe.root_module.linkSystemLibrary("unwind", .{});
    const opm_bench_run = b.addRunArtifact(opm_bench_exe);
    opm_bench_run.setCwd(repository);
    opm_bench_run.has_side_effects = true;
    opm_bench_run.addPassthruArgs();
    const opm_bench_step = b.step("bench-chain-op_mainnet", "Run OP Mainnet multi-config benchmark (ReleaseFast)");
    opm_bench_step.dependOn(&opm_bench_run.step);
    chain_exes.append(b.allocator, opm_bench_exe) catch @panic("OOM");

    const opm_bridge_mod = b.createModule(.{
        .root_source_file = directory.path(b, "chains/op_mainnet/guillotine_op_mainnet_bridge.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    opm_bridge_mod.addImport("evm", evm);
    opm_bridge_mod.addImport("chains", chains_pkg_mod);
    if (evm.import_table.get("voltaire")) |voltaire_mod| {
        opm_bridge_mod.addImport("voltaire", voltaire_mod);
    }
    const opm_bridge_lib = b.addLibrary(.{
        .name = "guillotine_op_mainnet_bench",
        .linkage = .dynamic,
        .root_module = opm_bridge_mod,
        .use_llvm = true,
    });
    opm_bridge_lib.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) opm_bridge_lib.root_module.linkSystemLibrary("unwind", .{});
    const opm_bridge_step = b.step("bench-chain-op_mainnet-bridge", "Build libguillotine_op_mainnet_bench shared library for cross-EVM comparison");
    opm_bridge_step.dependOn(&b.addInstallArtifact(opm_bridge_lib, .{}).step);
    chains_bench_step.dependOn(orderChainRuns(b, repository, chain_exes.items, chain_bridges.items));

    const tests = b.addTest(.{
        .root_module = b.createModule(.{ .root_source_file = directory.path(b, "tests.zig"), .target = options.target, .optimize = .debug }),
        .use_llvm = true,
    });
    const engine_test_mod = b.createModule(.{
        .root_source_file = directory.path(b, "engine.zig"),
        .target = options.target,
        .optimize = .debug,
    });
    engine_test_mod.addImport("guillotine", options.evm);
    engine_test_mod.addImport("bench_options", config.createModule());
    const engine_tests = b.addTest(.{
        .name = "bench-engine-tests",
        .root_module = engine_test_mod,
        .use_llvm = true,
    });
    engine_tests.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) engine_tests.root_module.linkSystemLibrary("unwind", .{});
    const run_engine_tests = b.addRunArtifact(engine_tests);
    run_engine_tests.setCwd(repository);

    const blocks_test_mod = b.createModule(.{
        .root_source_file = directory.path(b, "blocks/main.zig"),
        .target = options.target,
        .optimize = .debug,
    });
    blocks_test_mod.addImport("guillotine", options.evm);
    if (options.evm.import_table.get("voltaire")) |voltaire_mod| {
        blocks_test_mod.addImport("voltaire", voltaire_mod);
    }
    blocks_test_mod.addImport("blocks_options", blocks_config.createModule());
    const blocks_tests = b.addTest(.{
        .name = "bench-blocks-tests",
        .root_module = blocks_test_mod,
        .use_llvm = true,
    });
    blocks_tests.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) blocks_tests.root_module.linkSystemLibrary("unwind", .{});
    const run_blocks_tests = b.addRunArtifact(blocks_tests);
    run_blocks_tests.setCwd(repository);

    const perf_budget_mod = b.createModule(.{
        .root_source_file = repository.path(b, "test/perf_budgets_test.zig"),
        .target = options.target,
        .optimize = .debug,
    });
    perf_budget_mod.addImport("guillotine", options.evm);
    if (options.evm.import_table.get("voltaire")) |voltaire_mod| {
        perf_budget_mod.addImport("voltaire", voltaire_mod);
    }
    const perf_budget_tests = b.addTest(.{
        .name = "perf-budgets-tests",
        .root_module = perf_budget_mod,
        .use_llvm = true,
    });
    perf_budget_tests.root_module.link_libc = true;
    if (options.target.result.os.tag == .linux) perf_budget_tests.root_module.linkSystemLibrary("unwind", .{});
    const run_perf_budget_tests = b.addRunArtifact(perf_budget_tests);
    run_perf_budget_tests.setCwd(repository);

    const test_step = b.step("test-bench", "Check benchmark statistics, CLI, workloads, engine, block replay, and deterministic perf budgets");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    test_step.dependOn(&b.addRunArtifact(micro_tests).step);
    test_step.dependOn(&run_engine_tests.step);
    test_step.dependOn(&run_blocks_tests.step);
    test_step.dependOn(&run_perf_budget_tests.step);

    const build_all_step = b.step("bench-build-all", "Build core benchmark runners to guard against compile bitrot");
    build_all_step.dependOn(compile);
    build_all_step.dependOn(compare_build);
    build_all_step.dependOn(blocks_build);
    build_all_step.dependOn(jit_audit_build);
    build_all_step.dependOn(micro_build);
    build_all_step.dependOn(cli_zig_step);
    build_all_step.dependOn(arb_bench_step);
    microarch_step.addMicroarchSteps(b, .{
        .target = options.target,
        .evm_fast = evm,
        .evm_debug = options.evm,
        .directory = directory,
        .repository = repository,
    });
    return .{ .exe = exe, .run = run, .bench = bench, .tests = test_step };
}

/// Add one run step per executable and return the last. The first run waits for
/// every executable and bridge, and each later run waits for the previous one,
/// so no chain is timed while another chain compiles or runs.
fn orderChainRuns(b: *std.Build, repository: std.Build.LazyPath, exes: []const *std.Build.Step.Compile, bridges: []const *std.Build.Step) *std.Build.Step {
    var previous: ?*std.Build.Step = null;
    for (exes) |exe| {
        const run = b.addRunArtifact(exe);
        run.setCwd(repository);
        run.has_side_effects = true;
        run.addPassthruArgs();
        if (previous) |step| {
            run.step.dependOn(step);
        } else {
            for (exes) |other| run.step.dependOn(&other.step);
            for (bridges) |bridge| run.step.dependOn(bridge);
        }
        previous = &run.step;
    }
    return previous.?;
}


// Copy the import graph with memoization (Voltaire/crypto have a cycle).
// Keep include paths, native link objects and generated-file dependencies;
// change optimization without mutating modules shared with tests or SDKs.
fn optimized(b: *std.Build, source: *std.Build.Module, mode: std.builtin.OptimizeMode, archive: ?std.Build.LazyPath, copies: *std.AutoHashMap(*std.Build.Module, *std.Build.Module)) *std.Build.Module {
    if (copies.get(source)) |copy| return copy;
    const copy = b.allocator.create(std.Build.Module) catch @panic("out of memory creating benchmark module");
    copy.* = source.*;
    copy.optimize = mode;
    if (mode == .fast or mode == .small) copy.omit_frame_pointer = true;
    if (archive) |replacement| {
        copy.link_objects = source.link_objects.clone(b.allocator) catch @panic("out of memory copying benchmark links");
        for (copy.link_objects.items) |*object| {
            switch (object.*) {
                .static_path => |path| if (std.mem.endsWith(u8, subPath(path), "libcrypto_wrappers.a")) {
                    object.* = .{ .static_path = replacement };
                },
                else => {},
            }
        }
    }
    copy.import_table = .{};
    copy.cached_graph = .{ .modules = &.{}, .names = &.{} };
    copies.put(source, copy) catch @panic("out of memory recording benchmark module");
    var imports = source.import_table.iterator();
    while (imports.next()) |entry| copy.addImport(entry.key_ptr.*, optimized(b, entry.value_ptr.*, mode, archive, copies));
    return copy;
}

/// A module with no Zig source: `object` plus every native library that the
/// module graph of `source` links. Compiled Zig code lives in `object`; C and
/// Rust dependencies still come from the build graph, so the link line cannot
/// drift from the stock build.
fn objectModule(b: *std.Build, source: *std.Build.Module, object: std.Build.LazyPath, profile_runtime: ?std.Build.LazyPath) *std.Build.Module {
    const module = b.createModule(.{ .target = source.resolved_target, .optimize = source.optimize });
    module.addObjectFile(object);
    if (profile_runtime) |runtime| module.addObjectFile(runtime);
    for (source.getGraph().modules) |dependency| {
        for (dependency.link_objects.items) |link| switch (link) {
            .static_path, .other_step, .system_lib => module.link_objects.append(b.allocator, link) catch @panic("out of memory copying benchmark links"),
            .assembly_file, .c_source_file, .c_source_files, .win32_resource_file => @panic("bench-blocks object link does not rebuild C sources attached to modules"),
        };
    }
    return module;
}

/// Own the crypto producer here so the three-line root integration does not
/// inherit Voltaire's missing-archive dependency. A caller can instead supply
/// an already-produced native_archive (including for cross compilation).
fn nativeArchive(b: *std.Build, directory: std.Build.LazyPath, repository: std.Build.LazyPath, target: std.Build.ResolvedTarget) std.Build.LazyPath {
    if (!target.query.isNativeOs() or !target.query.isNativeAbi()) @panic("supply a target-specific native_archive for cross-compiled benchmarks");
    const cargo = b.addSystemCommand(&.{ "cargo", "build", "--release", "--locked", "--manifest-path" });
    const portable = b.graph.environ_map.get("GUILLOTINE_PORTABLE_RUST");
    if (portable == null or !std.mem.eql(u8, portable.?, "1")) {
        const existing = b.graph.environ_map.get("RUSTFLAGS");
        if (existing == null or std.mem.indexOf(u8, existing.?, "target-cpu=") == null) {
            const flags = if (existing) |prev|
                b.fmt("{s} -C target-cpu=native", .{prev})
            else
                "-C target-cpu=native";
            cargo.setEnvironmentVariable("RUSTFLAGS", flags);
        }
    }
    cargo.addFileArg(directory.path(b, "native/Cargo.toml"));
    cargo.addFileInput(directory.path(b, "native/Cargo.lock"));
    for ([_][]const u8{ "lib.rs", "bn254_wrapper.rs", "keccak_wrapper.rs", "p256_wrapper.rs" }) |file|
        cargo.addFileInput(repository.path(b, b.fmt("lib/voltaire/src/crypto/{s}", .{file})));
    const archive = cargo.addPrefixedOutputDirectoryArg("--target-dir=", "crypto");
    return archive.path(b, "release/libcrypto_wrappers.a");
}

fn subPath(path: std.Build.LazyPath) []const u8 {
    return switch (path) {
        .src_path => |source| source.sub_path,
        .generated => |generated| generated.sub_path,
        .cwd_relative => |relative| relative,
        .dependency => |dependency| dependency.sub_path,
        .relative => |relative| relative.sub_path,
    };
}
