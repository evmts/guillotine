//! Guillotine - High-Performance Ethereum Virtual Machine in Zig
//!
//! This is the main entry point for the Guillotine implementation.
//! It re-exports all the modules from their new organized structure.

pub const opcodes_fusion_profile = @import("opcodes/fusion_profile.zig");
pub const FusionProfile = opcodes_fusion_profile.FusionProfile;
pub const FusionMask = opcodes_fusion_profile.FusionMask;
pub const fusion_trace = @import("internal/fusion_trace.zig");
const std = @import("std");

// Re-export everything from evm/root.zig
pub const Frame = @import("frame/frame.zig").Frame;
pub const FrameConfig = @import("frame/frame_config.zig").FrameConfig;
pub const FrameDispatch = @import("preprocessor/dispatch.zig").Dispatch;
pub const frame_mod = @import("frame/frame.zig");
pub const frame = @import("frame/frame.zig");
pub const frame_handlers = @import("frame/frame_handlers.zig");

// Stack and memory modules
pub const StackConfig = @import("stack/stack_config.zig").StackConfig;
pub const Stack = @import("stack/stack.zig").Stack;
pub const MemoryConfig = @import("memory/memory_config.zig").MemoryConfig;
pub const Memory = @import("memory/memory.zig").Memory;
/// Memory module: `loadWordBigEndian` / `storeWordBigEndian` and the `Memory` factory.
pub const memory = @import("memory/memory.zig");
/// Call arena with a checked hard limit and a retain limit across resets.
pub const GrowingArenaAllocator = @import("evm_arena_allocator.zig").GrowingArenaAllocator;
pub const MemoryError = @import("memory/memory.zig").MemoryError;

// EVM main module and configuration
pub const Evm = @import("evm.zig").Evm;
/// Release the frame stack chunks cached for the calling thread. Call it before a
/// thread that ran an `Evm` exits.
pub const deinitThreadStackCache = @import("evm.zig").deinitThreadStackCache;
pub const EvmConfig = @import("evm_config.zig").EvmConfig;
pub const TierPolicy = @import("evm_config.zig").TierPolicy;
pub const PrecompileOverride = @import("evm_config.zig").PrecompileOverride;
pub const RuntimePrecompileOverride = @import("evm_config.zig").RuntimePrecompileOverride;
pub const PrecompileOutput = @import("evm_config.zig").PrecompileOutput;
pub const StatefulCallKind = @import("evm_config.zig").StatefulCallKind;
pub const StatefulPrecompileStatus = @import("evm_config.zig").StatefulPrecompileStatus;
pub const StatefulPrecompileOutput = @import("evm_config.zig").StatefulPrecompileOutput;
pub const StatefulSlotRead = @import("evm_config.zig").StatefulSlotRead;
pub const StatefulAccountRead = @import("evm_config.zig").StatefulAccountRead;
pub const StatefulSnapshot = @import("evm_config.zig").StatefulSnapshot;
pub const StatefulHost = @import("evm_config.zig").StatefulHost;
pub const StatefulPrecompileCall = @import("evm_config.zig").StatefulPrecompileCall;
pub const StatefulPrecompileDispatcher = @import("evm_config.zig").StatefulPrecompileDispatcher;
pub const block = @import("block/root.zig");
pub const tx_runner = @import("tx_runner.zig");
pub const pq_precompiles = @import("pq_precompiles.zig");
pub const inspectors = @import("tracer/inspectors.zig");
pub const CallTracer = inspectors.CallTracer;
pub const callback_host_db = @import("callback_host_db.zig");
pub const CallbackHostDb = callback_host_db.CallbackHostDb;
pub const GuillotineHostAccount = callback_host_db.GuillotineHostAccount;
pub const GuillotineHostVTable = callback_host_db.GuillotineHostVTable;
pub const GuillotineHostVTableV2 = callback_host_db.GuillotineHostVTableV2;
pub const layer2 = @import("layer2/mod.zig");
pub const chains = @import("chains/mod.zig");
pub const verified_evm = @import("core/verified_evm.zig");

// Build-configured EVM: `zig build -Devm-hardfork=... -Devm-enable-fusion=...`
// select the configuration of DefaultEvm. Modules created without these
// options (for example by external build files) get the EvmConfig defaults.
const build_options = @import("build_options");
const builtin = @import("builtin");

// `-Devm-disable-gas` and `-Ddisable-balance-checks` turn off consensus checks.
// They exist for Debug-mode experiments only; a release artifact built with
// either one would accept transactions that Ethereum rejects.
comptime {
    if (builtin.mode != .debug and buildOption(bool, "disable_gas_checks", false))
        @compileError("-Devm-disable-gas=true is allowed only with -Doptimize=Debug");
    if (builtin.mode != .debug and buildOption(bool, "disable_balance_checks", false))
        @compileError("-Ddisable-balance-checks=true is allowed only with -Doptimize=Debug");
}

/// Value of `-Devm-optimize`. EvmConfig has no strategy field yet, so the
/// value is validated and exported for callers that select code by strategy.
pub const OptimizeStrategy = enum { fast, small, safe };
pub const optimize_strategy: OptimizeStrategy = parseOptimizeStrategy(
    buildOption([]const u8, "optimize_strategy", "safe"),
);

fn buildOption(comptime T: type, comptime name: []const u8, comptime default: T) T {
    return if (@hasDecl(build_options, name)) @field(build_options, name) else default;
}

/// Accept enum tag names (`OSAKA`, `TANGERINE_WHISTLE`) and EEST fork names
/// (`Osaka`, `TangerineWhistle`). An unknown name is a compile error.
pub fn parseHardfork(comptime name: []const u8) Hardfork {
    @setEvalBranchQuota(10_000);
    if (std.meta.stringToEnum(Hardfork, name)) |fork| return fork;
    if (Hardfork.fromString(name)) |fork| return fork;
    @compileError("invalid -Devm-hardfork value: " ++ name);
}

fn parseOptimizeStrategy(comptime name: []const u8) OptimizeStrategy {
    return std.meta.stringToEnum(OptimizeStrategy, name) orelse
        @compileError("invalid -Devm-optimize value (expected fast, small or safe): " ++ name);
}

pub fn getBuildConfig() EvmConfig {
    const defaults = EvmConfig{};
    return EvmConfig{
        .eips = .{
            .hardfork = if (@hasDecl(build_options, "hardfork"))
                parseHardfork(build_options.hardfork)
            else
                defaults.eips.hardfork,
        },
        .fusion_profile = .{
            .mask = comptime @import("opcodes/fusion_profile.zig").parseMask(
                buildOption([]const u8, "fusion_mask", "all"),
            ),
            .tier0_jumps = buildOption(bool, "fusion_tier0_jumps", defaults.fusion_profile.tier0_jumps),
            .prefer_add_dup1 = buildOption(bool, "fusion_prefer_add_dup1", defaults.fusion_profile.prefer_add_dup1),
        },
        .enable_fusion = buildOption(bool, "enable_fusion", defaults.enable_fusion),
        .fusion_trace = buildOption(bool, "fusion_trace", defaults.fusion_trace),
        .disable_gas_checks = buildOption(bool, "disable_gas_checks", defaults.disable_gas_checks),
        .disable_balance_checks = buildOption(bool, "disable_balance_checks", defaults.disable_balance_checks),
        .max_call_depth = buildOption(u11, "max_call_depth", defaults.max_call_depth),
        .stack_size = buildOption(u12, "stack_size", defaults.stack_size),
        .max_bytecode_size = buildOption(u32, "max_bytecode_size", defaults.max_bytecode_size),
        .max_initcode_size = buildOption(u32, "max_initcode_size", defaults.max_initcode_size),
        .block_gas_limit = buildOption(u64, "block_gas_limit", defaults.block_gas_limit),
        .memory_initial_capacity = buildOption(usize, "memory_initial_capacity", defaults.memory_initial_capacity),
        .memory_limit = buildOption(u64, "memory_limit", defaults.memory_limit),
        .arena_capacity_limit = buildOption(usize, "arena_capacity_limit", defaults.arena_capacity_limit),
        .tracer_config = if (buildOption(bool, "enable_tracing", false)) TracerConfig.debug else defaults.tracer_config,
    };
}

pub const BuildConfiguredEvm = Evm(getBuildConfig());

// Pre-configured EVM types for FFI
// These are concrete types that can be stored at runtime
pub const MainnetEvm = Evm(.{});

pub const MainnetEvmWithTracer = Evm(EvmConfig{
    .eips = .{ .hardfork = @import("eips_and_hardforks/eips.zig").Hardfork.DEFAULT },
    .tracer_config = @import("tracer/tracer.zig").TracerConfig{
        .enabled = true,
        .enable_validation = true, // Enable validation for step capture
        .enable_step_capture = true, // Enable step capture for JSON-RPC trace
        .enable_pc_tracking = true,
        .enable_gas_tracking = true,
        .enable_debug_logging = false, // Disable debug logging to reduce noise
        .enable_advanced_trace = false, // Disable advanced trace to simplify
    },
});

pub const TestEvm = Evm(EvmConfig{
    .eips = .{ .hardfork = @import("eips_and_hardforks/eips.zig").Hardfork.CANCUN },
    .tracer_config = @import("tracer/tracer.zig").TracerConfig{
        .enabled = true,
        // TestEvm disables gas checks, so the MinimalEvm sidecar (which always
        // charges gas) diverges by design. Validation would count that expected
        // divergence as failed tracer checks.
        .enable_validation = false,
        .enable_pc_tracking = true,
        .enable_gas_tracking = true,
        .enable_debug_logging = false, // Disable debug logging to reduce noise
    },
    .disable_gas_checks = true,
});

// Default EVM type: the build-configured EVM (OSAKA unless -Devm-hardfork is set)
pub const DefaultEvm = BuildConfiguredEvm;

// Tracer modules
pub const tracer = @import("tracer/tracer.zig");
pub const Tracer = @import("tracer/tracer.zig").Tracer;
pub const TracerConfig = @import("tracer/tracer.zig").TracerConfig;
pub const MinimalEvm = @import("tracer/minimal_evm.zig").MinimalEvm;
// Compatibility alias - to be removed later
pub const DefaultTracer = Tracer;
// differential_tracer removed - using MinimalEvm for differential testing
pub const JSONRPCTracer = @import("tracer/tracer.zig").JSONRPCTracer;

// Logging
pub const log = @import("log.zig");

// Bytecode modules
pub const BytecodeConfig = @import("bytecode/bytecode_config.zig").BytecodeConfig;
pub const Bytecode = @import("bytecode/bytecode.zig").Bytecode;
pub const BytecodeStats = @import("bytecode/bytecode_stats.zig").BytecodeStats;
pub const bytecode = @import("bytecode/bytecode.zig");
/// Standalone single-pass analyzer behind the C API's `evm_bytecode_analyze`.
pub const bytecode_analyze = @import("bytecode/bytecode_analyze.zig");

// Dispatch module
pub const dispatch = @import("preprocessor/dispatch.zig");
pub const dispatch_jump_table = @import("preprocessor/dispatch_jump_table.zig");

// Opcode and instruction data
pub const Opcode = @import("opcodes/opcode.zig").Opcode;
pub const OpcodeData = @import("opcodes/opcode_data.zig");
pub const OpcodeSynthetic = @import("opcodes/opcode_synthetic.zig");
pub const opcode_synthetic = @import("opcodes/opcode_synthetic.zig");
pub const opcode_data = @import("opcodes/opcode_data.zig");

// Precompiles module (from primitives package)
pub const precompiles = @import("precompiles");

// Database and state modules
pub const BlockInfo = @import("block/block_info.zig").BlockInfo(.{});
pub const CompactBlockInfo = @import("block/block_info.zig").BlockInfo(.{ .use_compact_types = true });
pub const DefaultBlockInfo = BlockInfo; // Alias for compatibility
pub const BlockInfoConfig = @import("frame/block_info_config.zig").BlockInfoConfig;
pub const CallParams = @import("frame/call_params.zig").CallParams({});
pub const CallResult = @import("frame/call_result.zig").CallResult({});
pub const CreatedContracts = @import("storage/created_contracts.zig").CreatedContracts;
pub const Database = @import("storage/database.zig").Database;
pub const SlotStore = @import("storage/slot_store.zig").SlotStore;
pub const SlotKey = @import("storage/slot_key.zig").SlotKey;
pub const slot_hash = @import("storage/slot_hash.zig");
pub const undo_log = @import("storage/undo_log.zig");
pub const UndoLog = undo_log.UndoLog;
pub const Account = @import("storage/database_interface_account.zig").Account;
pub const access_list = @import("storage/access_list.zig");
pub const AccessList = access_list.AccessList;
pub const Hardfork = @import("eips_and_hardforks/eips.zig").Hardfork;
pub const Eips = @import("eips_and_hardforks/eips.zig").Eips;
/// EIP constants and validators (EIP-7825, EIP-7934, EIP-7918, EIP-7892, EIP-7685).
pub const eips = @import("eips_and_hardforks/eips.zig");
pub const MemoryDatabase = @import("storage/memory_database.zig").MemoryDatabase;
pub const lru_cache = @import("storage/lru_cache.zig");
pub const LruCache = lru_cache.LruCache;
pub const database_proxy = @import("storage/database_proxy.zig");
pub const DatabaseProxy = database_proxy.DatabaseProxy;
pub const SelfDestruct = @import("storage/self_destruct.zig").SelfDestruct;
pub const Log = @import("voltaire").logs.Log;
pub const TransactionContext = @import("block/transaction_context.zig").TransactionContext;
pub const AccessListEntry = @import("block/transaction_context.zig").AccessListEntry;
pub const Authorization = @import("block/transaction_context.zig").Authorization;
pub const beacon_roots = @import("eips_and_hardforks/beacon_roots.zig");
pub const historical_block_hashes = @import("eips_and_hardforks/historical_block_hashes.zig");
pub const validator_deposits = @import("eips_and_hardforks/validator_deposits.zig");
pub const AuthorizationProcessor = @import("eips_and_hardforks/authorization_processor.zig").AuthorizationProcessor;
pub const AuthorizationError = @import("eips_and_hardforks/authorization_processor.zig").AuthorizationError;
pub const AuthorizationProcessorFor = @import("eips_and_hardforks/authorization_processor.zig").AuthorizationProcessorFor;
pub const trie = @import("trie/root.zig");
/// Ethereum state root over a Database (used by Database.get_state_root).
pub const state_root = @import("storage/state_root.zig");
// KZG setup from primitives package crypto module
pub const kzg_setup = @import("crypto").kzg_setup;

// Re-export from evm module for compatibility
pub const Primitives = @import("voltaire");
pub const Provider = @import("provider");
pub const dispatch_pretty_print = @import("preprocessor/dispatch_pretty_print.zig");
pub const handler_abi = @import("preprocessor/handler_abi.zig");
pub const verified_ops = @import("core/verified_ops.zig");
pub const wide_arith = @import("core/wide_arith.zig");
pub const barrett_mulmod = @import("core/barrett_mulmod.zig");
pub const address_utils = @import("instructions/address_utils.zig");
pub const keccak_cache = @import("instructions/keccak_cache.zig");
pub const slab_pool = @import("internal/slab_pool.zig");
pub const huge_page_allocator = @import("internal/huge_page_allocator.zig");
pub const HugePageAllocator = huge_page_allocator.HugePageAllocator;
pub const safety_counter = @import("internal/safety_counter.zig");
/// Debug/ReleaseSafe invariant checks for code without a `Tracer` pointer.
pub const invariant = @import("internal/invariant.zig");
pub const frame_tx_state = @import("frame/frame_tx_state.zig");
pub const jit = @import("jit/root.zig");

// Unit tests. `zig build test-unit` runs the inline tests of every file imported in
// the block below. An `@import` in a `test` block is what pins a file: a file that
// is only reached through a declaration runs its tests by accident, if at all.
//
// Some src files are outside this module and run from their own roots in build.zig.
// Under `zig build test-unit`: bytecode/bytecode_c.zig, root_c.zig and evm_c_api.zig
// (they import `evm` by name), layer2_package.zig, and provider/ (rooted at
// provider/root.zig). evmc_c_api.zig, evmc_host_db.zig and evmc_types.zig run under
// `zig build test-evmc`, src/layer2 under `zig build test-layer2` and src/jit under
// `zig build test-jit`.
//
// scripts/check-unit-test-inventory.py fails when a src file with `test`
// declarations is pinned by no test root; `--list` prints every file and its root.
test {
    _ = @import("preprocessor/dispatch.zig");
    _ = @import("preprocessor/handler_abi.zig");
    _ = @import("preprocessor/dispatch_jump_table.zig");
    _ = @import("instructions/handlers_advanced_synthetic.zig");
    _ = @import("instructions/handlers_repeat_synthetic.zig");
    _ = @import("bytecode/bytecode_bench_test.zig");
    _ = @import("memory/frame_memory_pool.zig");
    _ = @import("memory/memory.zig");
    _ = @import("memory/memory_config.zig");
    _ = @import("native_stack.zig");
    _ = @import("stack/stack_config.zig");
    _ = @import("stack/stack_bench.zig");
    _ = @import("internal/safety_counter.zig");
    _ = @import("internal/invariant.zig");
    _ = @import("internal/slab_pool.zig");
    _ = @import("internal/huge_page_allocator.zig");
    _ = @import("core/verified_ops.zig");
    _ = @import("core/verified_evm.zig");
    _ = @import("core/verified_evm_ops.zig");
    _ = @import("core/verified_evm_mem.zig");
    _ = @import("evm_arena_allocator.zig");
    _ = @import("stack/stack.zig");
    _ = @import("core/wide_arith.zig");
    _ = @import("core/barrett_mulmod.zig");
    _ = @import("block/block_info.zig");
    _ = @import("block/transaction_context.zig");
    _ = @import("frame/call_result.zig");
    _ = @import("frame/block_schedule.zig");
    _ = @import("bytecode/bytecode_config.zig");
    _ = @import("bytecode/bytecode_analyze.zig");
    _ = @import("frame/block_info_config.zig");
    _ = @import("opcodes/opcode.zig");
    _ = @import("opcodes/opcode_data.zig");
    _ = @import("opcodes/opcode_synthetic.zig");
    _ = @import("storage/database.zig");
    _ = @import("storage/slot_store.zig");
    _ = @import("storage/slot_hash.zig");
    _ = @import("storage/code_pad.zig");
    _ = @import("storage/database_proxy.zig");
    _ = @import("storage/journal.zig");
    _ = @import("eips_and_hardforks/validator_deposits.zig");
    _ = @import("eips_and_hardforks/validator_withdrawals.zig");
    _ = @import("storage/self_destruct.zig");
    _ = @import("storage/state_root.zig");
    _ = @import("storage/access_list_config.zig");
    _ = @import("storage/created_contracts.zig");
    _ = @import("storage/database_interface_account.zig");
    _ = @import("storage/lru_cache.zig");
    _ = @import("storage/memory_database.zig");
    _ = @import("tracer/ring_buffer.zig");
    _ = @import("tracer/minimal_evm.zig");
    _ = @import("tracer/minimal_frame.zig");
    _ = @import("tracer/minimal_host.zig");
    _ = @import("tracer/database_state_reader.zig");
    _ = @import("tracer/minimal_evm_sync.zig");
    _ = @import("tracer/tracer_config.zig");
    _ = @import("tracer/minimal_evm_precompile_test.zig");
    _ = @import("trie/hash_builder_complete.zig");
    _ = @import("trie/known_roots_test.zig");
    _ = @import("trie/test_simple_update.zig");
    _ = @import("trie/node_cache.zig");
    _ = @import("trie/node_type_test.zig");
    _ = @import("trie/optimized_branch.zig");
    _ = @import("tracer/inspectors.zig");
    _ = @import("callback_host_db.zig");

    // bytecode, eips_and_hardforks, storage, tracer, trie and the remaining top-level files.
    _ = @import("build.zig");
    _ = @import("bytecode/bytecode.zig");
    _ = @import("bytecode/bytecode_bench.zig");
    _ = @import("bytecode/bytecode_bench_simple.zig");
    _ = @import("bytecode/bytecode_jump_validation_test.zig");
    _ = @import("bytecode/bytecode_jump_validation_tests.zig");
    _ = @import("bytecode/bytecode_stats.zig");
    _ = @import("bytecode/bytecode_tests.zig");
    _ = @import("eips_and_hardforks/authorization_processor.zig");
    _ = @import("eips_and_hardforks/beacon_roots.zig");
    _ = @import("eips_and_hardforks/eips.zig");
    _ = @import("eips_and_hardforks/hardfork.zig");
    _ = @import("eips_and_hardforks/historical_block_hashes.zig");
    _ = @import("log.zig");
    _ = @import("log_wasm.zig");
    _ = @import("modules.build.zig");
    _ = @import("solidity/snail_shell_benchmark_test.zig");
    _ = @import("storage/access_list.zig");
    _ = @import("storage/journal_bench.zig");
    _ = @import("storage/journal_config.zig");
    _ = @import("storage/journal_entry.zig");
    _ = @import("tracer/events/defi.zig");
    _ = @import("tracer/events/events.zig");
    _ = @import("tracer/events/gas_and_execution.zig");
    _ = @import("tracer/events/lifecycle.zig");
    _ = @import("tracer/events/mainnet_and_layer2.zig");
    _ = @import("tracer/events/metadata.zig");
    _ = @import("tracer/events/proxy_and_contracts.zig");
    _ = @import("tracer/events/state.zig");
    _ = @import("tracer/events/token.zig");
    _ = @import("tracer/lifecycle_events.zig");
    _ = @import("tracer/pc_tracker.zig");
    _ = @import("tracer/tracer.zig");
    _ = @import("trie/iterator_test.zig");
    _ = @import("trie/memory_tests.zig");
    _ = @import("trie/merkle_trie.zig");
    _ = @import("trie/proof.zig");
    _ = @import("trie/root.zig");
    _ = @import("trie/serialization_test.zig");
    _ = @import("trie/stress_tests.zig");
    _ = @import("trie/trie.zig");

    // frame, evm_config, instructions, preprocessor and the Evm-level test files.
    _ = @import("internal/fusion_trace.zig");
    _ = @import("frame/fork_gas.zig");
    _ = @import("frame/frame_config.zig");
    _ = @import("frame/call_params.zig");
    _ = @import("frame/frame.zig");
    _ = @import("frame/baseline_interpreter.zig");
    _ = @import("frame/tco_tier0.zig");
    _ = @import("frame/frame_handlers.zig");
    _ = @import("evm_config.zig");
    _ = @import("instructions/address_utils.zig");
    _ = @import("instructions/dispatch_next.zig");
    _ = @import("instructions/handlers_arithmetic.zig");
    _ = @import("instructions/handlers_arithmetic_synthetic.zig");
    _ = @import("instructions/handlers_bitwise.zig");
    _ = @import("instructions/handlers_bitwise_synthetic.zig");
    _ = @import("instructions/handlers_comparison.zig");
    _ = @import("instructions/handlers_context.zig");
    _ = @import("instructions/handlers_frame.zig");
    _ = @import("instructions/handlers_jump.zig");
    _ = @import("instructions/handlers_jump_synthetic.zig");
    _ = @import("instructions/handlers_keccak.zig");
    _ = @import("instructions/keccak_cache.zig");
    _ = @import("instructions/handlers_log.zig");
    _ = @import("instructions/handlers_memory.zig");
    _ = @import("instructions/handlers_memory_synthetic.zig");
    _ = @import("instructions/handlers_stack.zig");
    _ = @import("instructions/handlers_storage.zig");
    _ = @import("instructions/handlers_system.zig");
    _ = @import("preprocessor/dispatch_allocated_memory.zig");
    _ = @import("preprocessor/dispatch_metadata.zig");
    _ = @import("preprocessor/dispatch_opcode_data.zig");
    _ = @import("preprocessor/dispatch_pretty_print.zig");
    _ = @import("preprocessor/dispatch_layout_test.zig");
    _ = @import("preprocessor/dispatch_test.zig");
    _ = @import("evm.zig");
    _ = @import("evm_tests.zig");
    _ = block;
    _ = @import("tx_runner.zig");
    _ = @import("frame/frame_tx_state.zig");
    _ = @import("jit/evm_bridge.zig");
    _ = @import("pq_precompiles.zig");
}
