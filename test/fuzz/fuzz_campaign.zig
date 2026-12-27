//! Multi-Threaded, Corpus-Backed, Havoc-Mutating Cross-Platform Fuzz Campaign Runner
//!
//! Complements Zig's Linux-only `--fuzz` coverage-guided engine by running continuous,
//! parallel, structure-aware + havoc-mutating fuzzing campaigns across ALL Guillotine
//! targets on BOTH macOS and Linux (including 48-core bare-metal Latitude servers).
//!
//! Features:
//! - Runs all 10 fuzz target suites with weighted scheduling
//! - Havoc byte mutator (bit flips, byte flips, arithmetic +/-1..35, interesting EVM opcodes/constants,
//!   block splice, insertion, deletion, duplication) over an evolving in-memory corpus
//! - Multi-threaded execution (`--threads=N`)
//! - Time-bounded (`--seconds=N`) or iteration-bounded (`--iters=N`)
//! - Reproducible seeds (`--seed=S`)
//! - Saves reproducing input bytes to `.fuzz-crashes/<target>_seed<S>.bin` on any failure
//!
//! Example:
//!   zig build fuzz-campaign -- --seconds=60 --threads=8
//!   zig build fuzz-campaign -- --iters=20000 --target=differential --seed=42

const std = @import("std");
const fuzz_options = @import("fuzz_options");

pub const std_options: std.Options = .{
    .log_level = .err,
};

const TargetFn = *const fn (void, []const u8) anyerror!void;

const TargetSpec = struct {
    name: []const u8,
    weight: u32,
    max_len: usize,
    func: TargetFn,
    /// Restrict targets that touch global C FFI state / pools to worker 0 to prevent cross-thread races.
    single_thread_only: bool = false,
};

const core_targets = blk: {
    const bytecode_fuzz = @import("bytecode_fuzz.zig");
    const stack_fuzz = @import("stack_fuzz.zig");
    const memory_fuzz = @import("memory_fuzz.zig");
    const storage_journal_fuzz = @import("storage_journal_fuzz.zig");
    const arithmetic_u256_fuzz = @import("arithmetic_u256_fuzz.zig");
    const precompiles_fuzz = @import("precompiles_fuzz.zig");
    const trie_fuzz = @import("trie_fuzz.zig");
    const eip_hardfork_fuzz = @import("eip_hardfork_fuzz.zig");
    const limb_fast_paths_fuzz = @import("limb_fast_paths_fuzz.zig");
    const block_stm_fuzz = @import("block_stm_fuzz.zig");
    const jump_table_undo_fuzz = @import("jump_table_undo_fuzz.zig");
    const core_caches_fuzz = @import("core_caches_fuzz.zig");
    const memory_oom_audit_fuzz = @import("memory_oom_audit_fuzz.zig");
    break :blk [_]TargetSpec{
        .{ .name = "arithmetic_u256", .weight = 14, .max_len = 128, .func = arithmetic_u256_fuzz.fuzzBinaryAndTernaryArithmetic },
        .{ .name = "arithmetic_mulmod_push_div", .weight = 6, .max_len = 128, .func = arithmetic_u256_fuzz.fuzzMulmodAndPushDiv },
        .{ .name = "arithmetic_osaka_clz", .weight = 6, .max_len = 64, .func = arithmetic_u256_fuzz.fuzzOsakaClzOracle },
        .{ .name = "bytecode_oracle", .weight = 8, .max_len = 512, .func = bytecode_fuzz.fuzzBytecodeJumpdestOracle },
        .{ .name = "bytecode_fusions", .weight = 8, .max_len = 256, .func = bytecode_fuzz.fuzzStructuredFusionPatterns },
        .{ .name = "bytecode_pretty_print", .weight = 2, .max_len = 64, .func = bytecode_fuzz.fuzzPrettyPrintNeverTraps },
        .{ .name = "bytecode_pc_width", .weight = 2, .max_len = 16, .func = bytecode_fuzz.fuzzPcTypeAndCodeSize },
        .{ .name = "bytecode_block_info_invalid", .weight = 4, .max_len = 128, .func = bytecode_fuzz.fuzzBlockInfoStopsAtInvalidOpcodes },
        .{ .name = "bytecode_analyze_jumps", .weight = 4, .max_len = 128, .func = bytecode_fuzz.fuzzBytecodeAnalyzeStaticJumps },
        .{ .name = "bytecode_dispatch_schedule", .weight = 6, .max_len = 256, .func = bytecode_fuzz.fuzzDispatchScheduleBuild },
        .{ .name = "bytecode_oom_resilience", .weight = 4, .max_len = 128, .func = bytecode_fuzz.fuzzBytecodeOomResilience },
        .{ .name = "memory_gas_charge", .weight = 4, .max_len = 32, .func = memory_fuzz.fuzzHugeExpansionAndGasCharge },
        .{ .name = "memory_gas_formula", .weight = 4, .max_len = 64, .func = memory_fuzz.fuzzMemoryGasFormula },
        .{ .name = "memory_word_endian", .weight = 1, .max_len = 32, .func = memory_fuzz.fuzzWordBigEndianRoundtrip },
        .{ .name = "memory_model", .weight = 8, .max_len = 192, .func = memory_fuzz.fuzzMemoryModel },
        .{ .name = "frame_memory_pool", .weight = 6, .max_len = 192, .func = memory_fuzz.fuzzFrameMemoryPool },
        .{ .name = "arena_capacity", .weight = 3, .max_len = 64, .func = memory_fuzz.fuzzGrowingArenaCapacity },
        .{ .name = "stack_model", .weight = 6, .max_len = 256, .func = stack_fuzz.fuzzDefaultStack },
        .{ .name = "stack_overflow", .weight = 5, .max_len = 192, .func = stack_fuzz.fuzzSmallStackOverflow },
        .{ .name = "stack_dup_swap_domain", .weight = 3, .max_len = 96, .func = stack_fuzz.fuzzCheckedDupSwapDomain },
        .{ .name = "stack_borrowed_dup_swap", .weight = 2, .max_len = 96, .func = stack_fuzz.fuzzBorrowedDupSwap },
        .{ .name = "stack_borrowed", .weight = 4, .max_len = 192, .func = stack_fuzz.fuzzBorrowedStack },
        .{ .name = "storage_db", .weight = 8, .max_len = 192, .func = storage_journal_fuzz.fuzzDatabaseSnapshotsAndViews },
        .{ .name = "storage_slot_store", .weight = 8, .max_len = 192, .func = storage_journal_fuzz.fuzzSlotStoreAndOverlayDirtiness },
        .{ .name = "storage_journal", .weight = 6, .max_len = 192, .func = storage_journal_fuzz.fuzzJournalOriginalStorageIndex },
        .{ .name = "storage_sequence", .weight = 8, .max_len = 384, .func = storage_journal_fuzz.fuzzStorageSequenceModel },
        .{ .name = "access_list", .weight = 4, .max_len = 128, .func = storage_journal_fuzz.fuzzAccessListWarmCold },
        .{ .name = "precompiles_hash", .weight = 5, .max_len = 256, .func = precompiles_fuzz.fuzzSha256AndIdentityAndRipemd },
        .{ .name = "precompiles_modexp", .weight = 6, .max_len = 128, .func = precompiles_fuzz.fuzzModExpOracle },
        .{ .name = "precompiles_bn254", .weight = 4, .max_len = 256, .func = precompiles_fuzz.fuzzBn254GroupAxiomsAndAdversarial },
        .{ .name = "precompiles_blake2_bls", .weight = 5, .max_len = 256, .func = precompiles_fuzz.fuzzBlake2fAndEcrecoverAndBls },
        .{ .name = "trie_mpt", .weight = 6, .max_len = 192, .func = trie_fuzz.fuzzMerkleTrieModelAndOrderIndependence },
        .{ .name = "eip_blob_1559", .weight = 4, .max_len = 64, .func = eip_hardfork_fuzz.fuzzBlobGasAndEip1559Invariants },
        .{ .name = "eip_sstore_refunds", .weight = 4, .max_len = 64, .func = eip_hardfork_fuzz.fuzzSstoreGasAndRefundAcrossHardforks },
        .{ .name = "eip_tx_admission", .weight = 8, .max_len = 16, .func = eip_hardfork_fuzz.fuzzTransactionAdmission },
        .{ .name = "eip_blob_fee", .weight = 2, .max_len = 40, .func = eip_hardfork_fuzz.fuzzCheckedBlobFee },
        .{ .name = "eip_7685_requests", .weight = 3, .max_len = 64, .func = eip_hardfork_fuzz.fuzzRequestsHashOrdering },
        .{ .name = "eip_1283_overrides", .weight = 1, .max_len = 8, .func = eip_hardfork_fuzz.fuzzEip1283AndOverrides },
        .{ .name = "eip_7702_list_oom", .weight = 2, .max_len = 8, .func = eip_hardfork_fuzz.fuzzAuthorizationListAtomicUnderOom },
        .{ .name = "eip_7702", .weight = 4, .max_len = 64, .func = eip_hardfork_fuzz.fuzzEip7702AuthorizationProcessor },
        .{ .name = "eip_calldata_initcode_gas", .weight = 4, .max_len = 64, .func = eip_hardfork_fuzz.fuzzCalldataAndInitcodeGas },
        .{ .name = "limb_calldataload", .weight = 4, .max_len = 96, .func = limb_fast_paths_fuzz.fuzzCalldataLoadBoundaries },
        .{ .name = "limb_addmod", .weight = 4, .max_len = 104, .func = limb_fast_paths_fuzz.fuzzAddmodModulusEdges },
        .{ .name = "limb_exp", .weight = 4, .max_len = 72, .func = limb_fast_paths_fuzz.fuzzExpLimbBoundaries },
        .{ .name = "block_stm_mv_memory", .weight = 6, .max_len = 192, .func = block_stm_fuzz.fuzzMvMemoryWriteSetModel },
        .{ .name = "block_stm_parallel_vs_serial", .weight = 6, .max_len = 96, .func = block_stm_fuzz.fuzzBlockStmParallelVsSerial },
        .{ .name = "block_stm_speculative_db", .weight = 6, .max_len = 256, .func = block_stm_fuzz.fuzzSpeculativeDbFullModel },
        .{ .name = "block_stm_scheduler_pool", .weight = 6, .max_len = 192, .func = block_stm_fuzz.fuzzBlockStmSchedulerAndWorkerPool },
        .{ .name = "block_stm_parallel_auth_oom", .weight = 5, .max_len = 192, .func = block_stm_fuzz.fuzzBlockStmParallelAuthAndOom },
        .{ .name = "jump_table_open_addressed", .weight = 5, .max_len = 256, .func = jump_table_undo_fuzz.fuzzJumpTableOpenAddressed },
        .{ .name = "undo_log_model", .weight = 5, .max_len = 256, .func = jump_table_undo_fuzz.fuzzUndoLogModel },
        .{ .name = "inline_access_list_spill", .weight = 5, .max_len = 256, .func = jump_table_undo_fuzz.fuzzInlineAccessListSpillAndRevert },
        .{ .name = "core_dispatch_single_vs_two", .weight = 6, .max_len = 256, .func = core_caches_fuzz.fuzzDispatchSingleVsTwoPass },
        .{ .name = "core_jump_table_all_widths", .weight = 5, .max_len = 256, .func = core_caches_fuzz.fuzzJumpTableAllPcWidths },
        .{ .name = "core_stack_view_abi", .weight = 6, .max_len = 256, .func = core_caches_fuzz.fuzzStackViewAbiModel },
        .{ .name = "core_wide_arith_limbs", .weight = 10, .max_len = 192, .func = core_caches_fuzz.fuzzWideArithAndLimbFastPaths },
        .{ .name = "core_addr_extcodehash", .weight = 5, .max_len = 160, .func = core_caches_fuzz.fuzzAddressUtilsAndExtcodehash },
        .{ .name = "core_keccak_cache_log", .weight = 6, .max_len = 192, .func = core_caches_fuzz.fuzzKeccakCacheAndNativeLog },
        .{ .name = "core_warm_slots_transient", .weight = 8, .max_len = 192, .func = core_caches_fuzz.fuzzWarmSlotsAndTransient },
        .{ .name = "core_slab_arena_safety", .weight = 5, .max_len = 256, .func = core_caches_fuzz.fuzzSlabPoolAndArenaAndSafety },
        .{ .name = "core_frame_ops_verified_evm", .weight = 8, .max_len = 192, .func = core_caches_fuzz.fuzzFrameOpcodesAndVerifiedEvm },
        .{ .name = "audit_alloc_oom_reclaim", .weight = 6, .max_len = 128, .func = memory_oom_audit_fuzz.fuzzAllocatorOomAndReclamation },
        .{ .name = "audit_trie_oom_nodoublefree", .weight = 6, .max_len = 128, .func = memory_oom_audit_fuzz.fuzzTrieHashBuilderOomNoDoubleFree },
        .{ .name = "audit_storage_root_journal_oom", .weight = 6, .max_len = 128, .func = memory_oom_audit_fuzz.fuzzStorageStateRootAndJournalOom },
        .{ .name = "audit_provider_pool_jsonrpc_oom", .weight = 5, .max_len = 256, .func = memory_oom_audit_fuzz.fuzzProviderPoolAndJsonRpcOom },
        .{ .name = "audit_l2_bytecode_tracer_oom", .weight = 5, .max_len = 128, .func = memory_oom_audit_fuzz.fuzzBaseNativeAndBytecodeTracerOom },
        .{ .name = "audit_jit_blockstm_guards", .weight = 5, .max_len = 128, .func = memory_oom_audit_fuzz.fuzzJitAndBlockStmMemoryGuards },
    };
};

const evm_targets = blk: {
    const differential_evm_fuzz = @import("differential_evm_fuzz.zig");
    const superinstruction_fuzz = @import("superinstruction_fuzz.zig");
    const jit_tier0_fuzz = @import("jit_tier0_fuzz.zig");
    const jit_cross_isa_fuzz = @import("jit_cross_isa_fuzz.zig");
    const perf_kernels_fuzz = @import("perf_kernels_fuzz.zig");
    const tx_eips_pq_fuzz = @import("tx_eips_pq_fuzz.zig");
    const calls_eip161_eip3860_fuzz = @import("calls_eip161_eip3860_fuzz.zig");
    break :blk [_]TargetSpec{
        .{ .name = "differential_evm", .weight = 25, .max_len = 256, .func = differential_evm_fuzz.fuzzDifferentialFusionAndSimulate },
        .{ .name = "differential_hardforks", .weight = 10, .max_len = 160, .func = differential_evm_fuzz.fuzzMultiHardforkDifferential },
        .{ .name = "differential_create", .weight = 8, .max_len = 160, .func = differential_evm_fuzz.fuzzCreateAndCreate2Parity },
        .{ .name = "differential_jumps_memory", .weight = 12, .max_len = 192, .func = differential_evm_fuzz.fuzzStaticJumpsMemoryAndReturnData },
        .{ .name = "differential_transient_multi", .weight = 8, .max_len = 192, .func = differential_evm_fuzz.fuzzTransientStorageMultiContract },
        .{ .name = "differential_create2_selfdestruct", .weight = 8, .max_len = 192, .func = differential_evm_fuzz.fuzzCreate2SelfDestructMultiFork },
        .{ .name = "superinstructions", .weight = 12, .max_len = 192, .func = superinstruction_fuzz.fuzzSuperinstructions },
        .{ .name = "superinstructions_ctrl_mem", .weight = 10, .max_len = 192, .func = superinstruction_fuzz.fuzzControlFlowAndMemoryFusions },
        .{ .name = "superinstructions_all", .weight = 10, .max_len = 192, .func = superinstruction_fuzz.fuzzAllSyntheticFusions },
        .{ .name = "jit_five_way_tier_diff", .weight = 16, .max_len = 256, .func = jit_tier0_fuzz.fuzzFiveWayTierDifferential },
        .{ .name = "jit_stateful_trampolines", .weight = 12, .max_len = 256, .func = jit_tier0_fuzz.fuzzJitStatefulTrampolines },
        .{ .name = "jit_cache_pin_evict_decay", .weight = 6, .max_len = 256, .func = jit_tier0_fuzz.fuzzJitCachePinEvictDecay },
        .{ .name = "jit_exec_pool_slabs", .weight = 4, .max_len = 192, .func = jit_tier0_fuzz.fuzzJitExecPoolSlabs },
        .{ .name = "jit_jumpdests_block_sched", .weight = 6, .max_len = 256, .func = jit_tier0_fuzz.fuzzJumpDestsAndBlockSchedule },
        .{ .name = "tier0_tco_fast_paths", .weight = 10, .max_len = 256, .func = jit_tier0_fuzz.fuzzTcoTier0FastPaths },
        .{ .name = "tier0_osr_push_boundary", .weight = 8, .max_len = 128, .func = jit_tier0_fuzz.fuzzTier0OsrAndPushBoundary },
        .{ .name = "jit_fast_paths_proj_shift", .weight = 10, .max_len = 192, .func = jit_tier0_fuzz.fuzzJitFastPathsAndProjectedShift },
        .{ .name = "jit_keccak_copy_direct", .weight = 8, .max_len = 192, .func = jit_tier0_fuzz.fuzzJitKeccakAndCopyDirect },
        .{ .name = "jit_run_guard_fallback", .weight = 6, .max_len = 128, .func = jit_tier0_fuzz.fuzzJitRunGuardFallback },
        .{ .name = "jit_ski_rental_admission", .weight = 8, .max_len = 256, .func = jit_tier0_fuzz.fuzzJitSkiRentalAdmission },
        .{ .name = "jit_audit_static_profile", .weight = 6, .max_len = 256, .func = jit_tier0_fuzz.fuzzJitAuditRecorderAndStaticProfile },
        .{ .name = "jit_dual_isa_cfg_inline_ret", .weight = 14, .max_len = 192, .func = jit_cross_isa_fuzz.fuzzDualIsaCfgAndInlineReturn },
        .{ .name = "jit_dual_isa_shifts_signext", .weight = 14, .max_len = 192, .func = jit_cross_isa_fuzz.fuzzDualIsaShiftsSignextBytePressure },
        .{ .name = "perf_barrett_mulmod", .weight = 10, .max_len = 256, .func = perf_kernels_fuzz.fuzzBarrettMulmodDifferential },
        .{ .name = "perf_keccak_fast_round0", .weight = 8, .max_len = 256, .func = perf_kernels_fuzz.fuzzKeccakFastRound0Differential },
        .{ .name = "perf_bn254_fpmont_cios", .weight = 10, .max_len = 128, .func = perf_kernels_fuzz.fuzzBn254FpMontCiosDifferential },
        .{ .name = "perf_neon_calldata_gas", .weight = 8, .max_len = 256, .func = perf_kernels_fuzz.fuzzNeonCalldataGasDifferential },
        .{ .name = "perf_jit_async_compiler", .weight = 8, .max_len = 192, .func = perf_kernels_fuzz.fuzzJitAsyncCompilerDifferential },
        .{ .name = "eip_beacon_block_hashes", .weight = 5, .max_len = 192, .func = tx_eips_pq_fuzz.fuzzBeaconRootsAndBlockHashesParity },
        .{ .name = "eip_6110_deposits_parser", .weight = 4, .max_len = 640, .func = tx_eips_pq_fuzz.fuzzValidatorDepositsParser },
        .{ .name = "tx_runner_full_lifecycle", .weight = 10, .max_len = 256, .func = tx_eips_pq_fuzz.fuzzTxRunnerFullLifecycle },
        .{ .name = "tx_frame_eip8141", .weight = 6, .max_len = 256, .func = tx_eips_pq_fuzz.fuzzFrameTxEip8141 },
        .{ .name = "pq_precompiles_and_kzg", .weight = 5, .max_len = 512, .func = tx_eips_pq_fuzz.fuzzPqPrecompilesAndKzg },
        .{ .name = "calls_eip161_eip3860", .weight = 10, .max_len = 128, .func = calls_eip161_eip3860_fuzz.fuzzCallsEip161AndEip3860 },
        .{ .name = "low_addr_call_gate_precompile", .weight = 10, .max_len = 64, .func = calls_eip161_eip3860_fuzz.fuzzLowAddressCallGateAndDelegateHint },
    };
};

const ffi_c_targets = blk: {
    const c_api_fuzz = @import("c_api_fuzz.zig");
    break :blk [_]TargetSpec{
        .{ .name = "c_api_ffi", .weight = 6, .max_len = 160, .func = c_api_fuzz.fuzzCApiLifecycleAndExecution, .single_thread_only = true },
        .{ .name = "c_api_pretty_print", .weight = 2, .max_len = 64, .func = c_api_fuzz.fuzzCApiPrettyPrint },
        .{ .name = "c_api_bytecode_null", .weight = 2, .max_len = 64, .func = c_api_fuzz.fuzzBytecodeCNullSafety },
        .{ .name = "c_api_trace_budget", .weight = 2, .max_len = 8, .func = c_api_fuzz.fuzzSimulateIsolationAndTraceBudget, .single_thread_only = true },
        .{ .name = "c_api_handle_lifetime", .weight = 2, .max_len = 48, .func = c_api_fuzz.fuzzCApiHandleLifetime, .single_thread_only = true },
    };
};

const ffi_evmc_targets = blk: {
    const evmc_c_api_ext_fuzz = @import("evmc_c_api_ext_fuzz.zig");
    break :blk [_]TargetSpec{
        .{ .name = "evmc_execute_revisions", .weight = 8, .max_len = 256, .func = evmc_c_api_ext_fuzz.fuzzEvmcExecuteAndRevisions },
        .{ .name = "evmc_code_digest_trusted", .weight = 6, .max_len = 256, .func = evmc_c_api_ext_fuzz.fuzzEvmcCodeDigestAndTrustedHash },
        .{ .name = "evmc_host_db_snapshots", .weight = 6, .max_len = 256, .func = evmc_c_api_ext_fuzz.fuzzEvmcHostDbSnapshots },
    };
};

const ffi_c_ext_targets = blk: {
    const evmc_c_api_ext_fuzz = @import("evmc_c_api_ext_fuzz.zig");
    break :blk [_]TargetSpec{
        .{ .name = "c_api_block_parallel", .weight = 6, .max_len = 256, .func = evmc_c_api_ext_fuzz.fuzzCApiBlockParallel, .single_thread_only = true },
        .{ .name = "c_api_callback_host_db", .weight = 6, .max_len = 256, .func = evmc_c_api_ext_fuzz.fuzzCallbackHostDbModel, .single_thread_only = true },
        .{ .name = "c_api_ext_tiers_dump", .weight = 6, .max_len = 256, .func = evmc_c_api_ext_fuzz.fuzzCApiExtendedTiersAndDump, .single_thread_only = true },
    };
};

const ffi_storage_targets = blk: {
    const storage_trie_ext_fuzz = @import("storage_trie_ext_fuzz.zig");
    break :blk [_]TargetSpec{
        .{ .name = "storage_state_root_canon", .weight = 6, .max_len = 256, .func = storage_trie_ext_fuzz.fuzzStateRootCanonicalAndOrderIndependence },
        .{ .name = "storage_lru_cache_model", .weight = 5, .max_len = 256, .func = storage_trie_ext_fuzz.fuzzLruCacheModel },
        .{ .name = "storage_selfdestruct_created", .weight = 5, .max_len = 256, .func = storage_trie_ext_fuzz.fuzzSelfDestructAndCreatedContracts },
        .{ .name = "storage_memdb_proxy_model", .weight = 6, .max_len = 256, .func = storage_trie_ext_fuzz.fuzzMemoryDatabaseAndProxyModel },
        .{ .name = "storage_db_ephemeral_tcache", .weight = 6, .max_len = 256, .func = storage_trie_ext_fuzz.fuzzDatabaseEphemeralSpillAndTransientCache },
        .{ .name = "trie_proofs_codec_compact", .weight = 6, .max_len = 256, .func = storage_trie_ext_fuzz.fuzzTrieProofsAndPathCodecAndCompactBranch },
    };
};

const l2_targets = blk: {
    const layer2_fuzz = @import("layer2_fuzz.zig");
    const base_native_fuzz = @import("base_native_fuzz.zig");
    break :blk [_]TargetSpec{
        .{ .name = "l2_op_fastlz_fjord_da", .weight = 5, .max_len = 256, .func = layer2_fuzz.fuzzOpFastLzAndFjordDa },
        .{ .name = "l2_op_l1_block_fees", .weight = 5, .max_len = 192, .func = layer2_fuzz.fuzzOpL1BlockInfoAndFees },
        .{ .name = "l2_op_eip1559_da_foot", .weight = 5, .max_len = 192, .func = layer2_fuzz.fuzzOpEip1559AndDaFootprint },
        .{ .name = "l2_op_deposit_precompiles", .weight = 5, .max_len = 192, .func = layer2_fuzz.fuzzOpDepositAndPrecompiles },
        .{ .name = "l2_op_base_executor", .weight = 6, .max_len = 256, .func = layer2_fuzz.fuzzOpBaseExecutorConservation },
        .{ .name = "l2_arb_abi_addr_table", .weight = 5, .max_len = 256, .func = layer2_fuzz.fuzzArbAbiAndAddressTable },
        .{ .name = "l2_arb_gas_backlog", .weight = 5, .max_len = 192, .func = layer2_fuzz.fuzzArbGasModelAndBacklog },
        .{ .name = "l2_arb_os_state_precompiles", .weight = 6, .max_len = 256, .func = layer2_fuzz.fuzzArbOsStateAndPrecompiles },
        .{ .name = "l2_arb_host_alias_escrow", .weight = 6, .max_len = 256, .func = layer2_fuzz.fuzzArbHostAndAliasConservation },
        .{ .name = "base_native_abi_codec", .weight = 5, .max_len = 256, .func = base_native_fuzz.fuzzBaseNativeAbiCodec },
        .{ .name = "base_native_activation_route", .weight = 5, .max_len = 192, .func = base_native_fuzz.fuzzBaseNativeActivationAndRouting },
        .{ .name = "base_native_b20_token_model", .weight = 10, .max_len = 256, .func = base_native_fuzz.fuzzBaseNativeB20TokenModel },
        .{ .name = "base_native_b20_adversarial", .weight = 8, .max_len = 256, .func = base_native_fuzz.fuzzBaseNativeB20AdversarialCalldata },
        .{ .name = "base_native_policy_v3", .weight = 6, .max_len = 256, .func = base_native_fuzz.fuzzBaseNativePolicyRegistryV3 },
        .{ .name = "base_native_tx_ctx_nonce", .weight = 6, .max_len = 192, .func = base_native_fuzz.fuzzBaseNativeTxContextAndNonceManager },
    };
};

fn chainEnabled(comptime slug: []const u8) bool {
    const flt = fuzz_options.chain_filter;
    return flt.len == 0 or std.mem.eql(u8, flt, slug);
}

const chain_targets = blk: {
    const chains_fuzz = @import("chains/root.zig");
    @setEvalBranchQuota(10_000);
    var buf: [256]TargetSpec = undefined;
    var n: usize = 0;
    const add = struct {
        fn push(out: *[256]TargetSpec, idx: *usize, items: []const TargetSpec) void {
            for (items) |item| {
                out[idx.*] = item;
                idx.* += 1;
            }
        }
    }.push;
    if (chainEnabled("gnosis")) {
        add(&buf, &n, &.{
            .{ .name = "chain_gnosis_schedule", .weight = 5, .max_len = 32, .func = chains_fuzz.gnosis.schedule },
            .{ .name = "chain_gnosis_host", .weight = 8, .max_len = 48, .func = chains_fuzz.gnosis.differential },
        });
    }
    if (chainEnabled("flare")) {
        add(&buf, &n, &.{
            .{ .name = "chain_flare_schedule", .weight = 3, .max_len = 256, .func = chains_fuzz.flare_fuzz.fuzzFlareSchedule },
            .{ .name = "chain_flare_price", .weight = 3, .max_len = 256, .func = chains_fuzz.flare_fuzz.fuzzFlarePrice },
            .{ .name = "chain_flare_fees", .weight = 3, .max_len = 256, .func = chains_fuzz.flare_fuzz.fuzzFlareFees },
            .{ .name = "chain_flare_host", .weight = 3, .max_len = 256, .func = chains_fuzz.flare_fuzz.fuzzFlareHost },
        });
    }
    if (chainEnabled("avalanche")) {
        add(&buf, &n, &.{
            .{ .name = "chain_avalanche", .weight = 8, .max_len = 512, .func = chains_fuzz.avalanche_fuzz.fuzzAvalanche },
        });
    }
    if (chainEnabled("cronos")) {
        add(&buf, &n, &.{
            .{ .name = "chain_cronos_fees", .weight = 5, .max_len = 64, .func = chains_fuzz.cronos_fuzz.fuzzCronosFees },
            .{ .name = "chain_cronos_profiles", .weight = 8, .max_len = 128, .func = chains_fuzz.cronos_fuzz.fuzzCronosProfiles },
        });
    }
    if (chainEnabled("mantle")) {
        add(&buf, &n, &.{
            .{ .name = "chain_mantle_schedule", .weight = 5, .max_len = 64, .func = chains_fuzz.mantle.schedule },
            .{ .name = "chain_mantle_dataFee", .weight = 5, .max_len = 64, .func = chains_fuzz.mantle.dataFee },
            .{ .name = "chain_mantle_legacyGas", .weight = 5, .max_len = 64, .func = chains_fuzz.mantle.legacyGas },
            .{ .name = "chain_mantle_differential", .weight = 5, .max_len = 64, .func = chains_fuzz.mantle.differential },
        });
    }
    if (chainEnabled("robinhood")) {
        add(&buf, &n, &.{
            .{ .name = "chain_robinhood_arbsys", .weight = 7, .max_len = 12, .func = chains_fuzz.robinhood.fuzzArbSys },
            .{ .name = "chain_robinhood_envelope", .weight = 4, .max_len = 512, .func = chains_fuzz.robinhood.fuzzEnvelope },
            .{ .name = "chain_robinhood_poster", .weight = 5, .max_len = 72, .func = chains_fuzz.robinhood.fuzzPosterGas },
            .{ .name = "chain_robinhood_constraints", .weight = 5, .max_len = 128, .func = chains_fuzz.robinhood.fuzzPricingConstraints },
            .{ .name = "chain_robinhood_credits", .weight = 5, .max_len = 81, .func = chains_fuzz.robinhood.fuzzFeeCredits },
        });
    }
    if (chainEnabled("polygon")) {
        add(&buf, &n, &.{
            .{ .name = "chain_polygon_hardforks", .weight = 5, .max_len = 32, .func = chains_fuzz.polygon_fuzz.fuzzPolygonHardforksAndBurntContract },
            .{ .name = "chain_polygon_eip1559", .weight = 5, .max_len = 64, .func = chains_fuzz.polygon_fuzz.fuzzPolygonEip1559Invariants },
            .{ .name = "chain_polygon_fees", .weight = 5, .max_len = 64, .func = chains_fuzz.polygon_fuzz.fuzzPolygonFeeSettlementConservation },
            .{ .name = "chain_polygon_host_diff", .weight = 8, .max_len = 64, .func = chains_fuzz.polygon_fuzz.fuzzPolygonHostAndProfileDifferential },
        });
    }
    if (chainEnabled("hyperevm")) {
        add(&buf, &n, &.{
            .{ .name = "chain_hyperevm_dual_block", .weight = 5, .max_len = 32, .func = chains_fuzz.hyperevm_fuzz.fuzzHyperEvmDualBlockAndSchedule },
            .{ .name = "chain_hyperevm_eip1559", .weight = 5, .max_len = 64, .func = chains_fuzz.hyperevm_fuzz.fuzzHyperEvmEip1559Invariants },
            .{ .name = "chain_hyperevm_fees", .weight = 5, .max_len = 64, .func = chains_fuzz.hyperevm_fuzz.fuzzHyperEvmFeeSettlementConservation },
            .{ .name = "chain_hyperevm_core_writer", .weight = 6, .max_len = 256, .func = chains_fuzz.hyperevm_fuzz.fuzzHyperEvmCoreWriterCodec },
            .{ .name = "chain_hyperevm_read_precompiles", .weight = 6, .max_len = 128, .func = chains_fuzz.hyperevm_fuzz.fuzzHyperEvmReadPrecompiles },
            .{ .name = "chain_hyperevm_host_diff", .weight = 8, .max_len = 64, .func = chains_fuzz.hyperevm_fuzz.fuzzHyperEvmHostAndProfileDifferential },
        });
    }
    if (chainEnabled("bsc")) {
        add(&buf, &n, &.{
            .{ .name = "chain_bsc_hardforks", .weight = 5, .max_len = 32, .func = chains_fuzz.bsc_fuzz.fuzzBscHardforksAndSystemContracts },
            .{ .name = "chain_bsc_header_rules", .weight = 5, .max_len = 64, .func = chains_fuzz.bsc_fuzz.fuzzBscHeaderRules },
            .{ .name = "chain_bsc_fees_bep95", .weight = 5, .max_len = 64, .func = chains_fuzz.bsc_fuzz.fuzzBscFeeSettlementAndBep95 },
            .{ .name = "chain_bsc_precompiles", .weight = 8, .max_len = 512, .func = chains_fuzz.bsc_fuzz.fuzzBscPrecompiles },
            .{ .name = "chain_bsc_host_diff", .weight = 8, .max_len = 64, .func = chains_fuzz.bsc_fuzz.fuzzBscHostAndProfileDifferential },
        });
    }
    if (chainEnabled("monad")) {
        add(&buf, &n, &.{
            .{ .name = "chain_monad_revisions", .weight = 5, .max_len = 32, .func = chains_fuzz.monad_fuzz.fuzzMonadRevisionSchedule },
            .{ .name = "chain_monad_base_fee", .weight = 5, .max_len = 64, .func = chains_fuzz.monad_fuzz.fuzzMonadBaseFeeInvariants },
            .{ .name = "chain_monad_fees", .weight = 5, .max_len = 96, .func = chains_fuzz.monad_fuzz.fuzzMonadFeeSettlementConservation },
            .{ .name = "chain_monad_staking", .weight = 6, .max_len = 128, .func = chains_fuzz.monad_fuzz.fuzzMonadStakingPrecompile },
            .{ .name = "chain_monad_host_diff", .weight = 8, .max_len = 64, .func = chains_fuzz.monad_fuzz.fuzzMonadHostAndProfileDifferential },
        });
    }
    if (chainEnabled("plasma")) {
        add(&buf, &n, &.{
            .{ .name = "chain_plasma_schedule", .weight = 5, .max_len = 32, .func = chains_fuzz.plasma_fuzz.fuzzPlasmaScheduleAndBaseFee },
            .{ .name = "chain_plasma_fees", .weight = 5, .max_len = 96, .func = chains_fuzz.plasma_fuzz.fuzzPlasmaFeeSettlementConservation },
            .{ .name = "chain_plasma_paymaster", .weight = 6, .max_len = 128, .func = chains_fuzz.plasma_fuzz.fuzzPlasmaPaymasterPolicy },
            .{ .name = "chain_plasma_gas_token", .weight = 6, .max_len = 96, .func = chains_fuzz.plasma_fuzz.fuzzPlasmaGasTokenSettlement },
            .{ .name = "chain_plasma_host_diff", .weight = 8, .max_len = 64, .func = chains_fuzz.plasma_fuzz.fuzzPlasmaHostAndProfileDifferential },
        });
    }
    if (chainEnabled("arc")) {
        add(&buf, &n, &.{
            .{ .name = "chain_arc_schedule_usdc", .weight = 5, .max_len = 64, .func = chains_fuzz.arc_fuzz.fuzzArcScheduleAndUsdcScaling },
            .{ .name = "chain_arc_base_fee", .weight = 5, .max_len = 96, .func = chains_fuzz.arc_fuzz.fuzzArcBaseFeeInvariants },
            .{ .name = "chain_arc_fees", .weight = 5, .max_len = 64, .func = chains_fuzz.arc_fuzz.fuzzArcFeeSettlementConservation },
            .{ .name = "chain_arc_native_coin", .weight = 8, .max_len = 160, .func = chains_fuzz.arc_fuzz.fuzzArcNativeCoinPrecompiles },
            .{ .name = "chain_arc_host_diff", .weight = 8, .max_len = 64, .func = chains_fuzz.arc_fuzz.fuzzArcHostAndProfileDifferential },
        });
    }
    if (chainEnabled("tempo")) {
        add(&buf, &n, &.{
            .{ .name = "chain_tempo_hardforks", .weight = 5, .max_len = 32, .func = chains_fuzz.tempo_fuzz.fuzzTempoHardforkSchedule },
            .{ .name = "chain_tempo_base_fee", .weight = 5, .max_len = 32, .func = chains_fuzz.tempo_fuzz.fuzzTempoBaseFeeInvariants },
            .{ .name = "chain_tempo_fees_amm", .weight = 5, .max_len = 96, .func = chains_fuzz.tempo_fuzz.fuzzTempoFeeAndAmmConservation },
            .{ .name = "chain_tempo_tx_rules", .weight = 6, .max_len = 256, .func = chains_fuzz.tempo_fuzz.fuzzTempoTxRules },
            .{ .name = "chain_tempo_host_diff", .weight = 8, .max_len = 64, .func = chains_fuzz.tempo_fuzz.fuzzTempoHostAndProfileDifferential },
        });
    }
    if (chainEnabled("ink")) {
        add(&buf, &n, &.{
            .{ .name = "chain_ink_schedule", .weight = 5, .max_len = 32, .func = chains_fuzz.ink_fuzz.fuzzInkHardforkSchedule },
            .{ .name = "chain_ink_eip1559", .weight = 5, .max_len = 64, .func = chains_fuzz.ink_fuzz.fuzzInkEip1559Invariants },
            .{ .name = "chain_ink_fees", .weight = 5, .max_len = 128, .func = chains_fuzz.ink_fuzz.fuzzInkFeeSettlementConservation },
            .{ .name = "chain_ink_l1_attributes", .weight = 5, .max_len = 64, .func = chains_fuzz.ink_fuzz.fuzzInkL1AttributesRoundtrip },
            .{ .name = "chain_ink_host_diff", .weight = 8, .max_len = 96, .func = chains_fuzz.ink_fuzz.fuzzInkHostAndProfileDifferential },
        });
    }
    if (chainEnabled("op_mainnet")) {
        add(&buf, &n, &.{
            .{ .name = "chain_op_mainnet_schedule", .weight = 5, .max_len = 32, .func = chains_fuzz.op_mainnet_fuzz.fuzzOpMainnetScheduleAndConfig },
            .{ .name = "chain_op_mainnet_eip1559", .weight = 5, .max_len = 64, .func = chains_fuzz.op_mainnet_fuzz.fuzzOpMainnetEip1559Invariants },
            .{ .name = "chain_op_mainnet_fees", .weight = 5, .max_len = 160, .func = chains_fuzz.op_mainnet_fuzz.fuzzOpMainnetFeeSettlementConservation },
            .{ .name = "chain_op_mainnet_l1_attributes", .weight = 6, .max_len = 260, .func = chains_fuzz.op_mainnet_fuzz.fuzzOpMainnetL1AttributesCodec },
            .{ .name = "chain_op_mainnet_host_diff", .weight = 8, .max_len = 64, .func = chains_fuzz.op_mainnet_fuzz.fuzzOpMainnetHostAndProfileDifferential },
        });
    }
    if (chainEnabled("builtins")) {
        add(&buf, &n, &.{
            .{ .name = "chain_builtins_ethereum_profiles", .weight = 8, .max_len = 32, .func = chains_fuzz.builtins_fuzz.ethereumProfiles },
            .{ .name = "chain_builtins_base_fees", .weight = 5, .max_len = 128, .func = chains_fuzz.builtins_fuzz.baseFees },
            .{ .name = "chain_builtins_arbitrum_fees", .weight = 5, .max_len = 256, .func = chains_fuzz.builtins_fuzz.arbitrumFees },
            .{ .name = "chain_builtins_arbitrum_views", .weight = 5, .max_len = 32, .func = chains_fuzz.builtins_fuzz.arbitrumViews },
        });
    }
    if (chainEnabled("worldchain")) {
        add(&buf, &n, &.{
            .{ .name = "chain_worldchain_schedule", .weight = 5, .max_len = 32, .func = chains_fuzz.worldchain_fuzz.fuzzWorldChainHardforkSchedule },
            .{ .name = "chain_worldchain_eip1559", .weight = 5, .max_len = 64, .func = chains_fuzz.worldchain_fuzz.fuzzWorldChainEip1559Invariants },
            .{ .name = "chain_worldchain_fees", .weight = 5, .max_len = 128, .func = chains_fuzz.worldchain_fuzz.fuzzWorldChainFeeSettlementConservation },
            .{ .name = "chain_worldchain_pbh_quota", .weight = 5, .max_len = 96, .func = chains_fuzz.worldchain_fuzz.fuzzWorldChainPbhNullifierAndQuota },
            .{ .name = "chain_worldchain_pbh_calldata", .weight = 8, .max_len = 512, .func = chains_fuzz.worldchain_fuzz.fuzzWorldChainPbhCalldata },
            .{ .name = "chain_worldchain_host_diff", .weight = 8, .max_len = 64, .func = chains_fuzz.worldchain_fuzz.fuzzWorldChainHostAndProfileDifferential },
        });
    }
    if (chainEnabled("xlayer")) {
        add(&buf, &n, &.{
            .{ .name = "chain_xlayer_schedule", .weight = 5, .max_len = 32, .func = chains_fuzz.xlayer_fuzz.fuzzXLayerScheduleAndPredeploys },
            .{ .name = "chain_xlayer_eip1559", .weight = 5, .max_len = 64, .func = chains_fuzz.xlayer_fuzz.fuzzXLayerEip1559Invariants },
            .{ .name = "chain_xlayer_fees", .weight = 5, .max_len = 192, .func = chains_fuzz.xlayer_fuzz.fuzzXLayerFeeSettlementConservation },
            .{ .name = "chain_xlayer_host_diff", .weight = 8, .max_len = 64, .func = chains_fuzz.xlayer_fuzz.fuzzXLayerHostAndProfileDifferential },
        });
    }
    break :blk buf[0..n].*;
};

const TARGETS: []const TargetSpec = if (fuzz_options.chains_only)
    &chain_targets
else switch (fuzz_options.suite) {
    .core => &core_targets,
    .evm => &evm_targets,
    .ffi => &(ffi_c_targets ++ ffi_evmc_targets ++ ffi_c_ext_targets ++ ffi_storage_targets),
    .ffi_c => &(ffi_c_targets ++ ffi_c_ext_targets),
    .ffi_evmc => &ffi_evmc_targets,
    .ffi_storage => &ffi_storage_targets,
    .l2 => &l2_targets,
    .chains => &chain_targets,
    .all => &(core_targets ++ evm_targets ++ ffi_c_targets ++ ffi_evmc_targets ++ ffi_c_ext_targets ++ ffi_storage_targets ++ l2_targets ++ chain_targets),
};

const MAX_BUF_LEN: usize = 1024;

comptime {
    if (TARGETS.len == 0) @compileError("fuzz_campaign matched zero targets for -Dchain filter");
    for (TARGETS) |t| {
        if (t.max_len > MAX_BUF_LEN) @compileError("fuzz_campaign target max_len exceeds MAX_BUF_LEN");
    }
}

/// Curated seed templates injected into each worker's initial corpus ring so
/// multi-threaded campaigns start from rich EVM, DeFi, L2, and Osaka patterns
/// instead of pure uniform random bytes.
const SEED_TEMPLATES = [_][]const u8{
    // 1. Tight counting loop (triggers Tier 0 OSR + Tier 2 JIT loop compilation)
    &.{ 0x60, 0x0a, 0x5b, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x02, 0x57, 0x50, 0x00 },
    // 2. ERC-20 style selector dispatch + CALLDATALOAD + SHR(224) + EQ + JUMPI
    &.{ 0x5f, 0x35, 0x60, 0xe0, 0x1c, 0x63, 0xa9, 0x05, 0x9c, 0xbb, 0x14, 0x60, 0x10, 0x57, 0x5f, 0x5f, 0xfd, 0x5b, 0x60, 0x01, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 },
    // 3. SLOAD / SSTORE / TLOAD / TSTORE / KECCAK256 / MCOPY stateful sequence
    &.{ 0x60, 0x42, 0x5f, 0x55, 0x5f, 0x54, 0x5f, 0x5d, 0x5f, 0x5c, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0x20, 0x60, 0x20, 0x5f, 0x60, 0x10, 0x5e, 0x00 },
    // 4. Osaka CLZ (0x1e) + P256VERIFY (0x0100) + PUSH0 + MSTORE8 + LOG1
    &.{ 0x60, 0x80, 0x1e, 0x5f, 0x53, 0x60, 0x01, 0x5f, 0xa1, 0x5f, 0x5f, 0x5f, 0x5f, 0x61, 0x01, 0x00, 0x5a, 0xfa, 0x00 },
};

const INTERESTING_BYTES = [_]u8{
    0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b,
    0x10, 0x11, 0x14, 0x15, 0x16, 0x19, 0x1b, 0x1c, 0x1d, 0x20, 0x35, 0x37,
    0x39, 0x3d, 0x3e, 0x50, 0x51, 0x52, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58,
    0x59, 0x5a, 0x5b, 0x5c, 0x5d, 0x5e, 0x5f, 0x60, 0x61, 0x63, 0x7f, 0x80,
    0x81, 0x90, 0xa1, 0xef, 0xf0, 0xf1, 0xf2, 0xf3, 0xf4, 0xf5, 0xfa, 0xfd,
    0xfe, 0xff,
};

fn mutateHavoc(rng: std.Random, buf: []u8, cur_len: usize, max_len: usize) usize {
    var len = cur_len;
    if (len == 0) {
        len = @min(max_len, rng.uintLessThan(usize, 32) + 1);
        rng.bytes(buf[0..len]);
        return len;
    }

    const mutations = rng.uintLessThan(usize, 6) + 1;
    for (0..mutations) |_| {
        switch (rng.uintLessThan(u8, 8)) {
            0 => { // Bit flip
                const idx = rng.uintLessThan(usize, len);
                buf[idx] ^= @as(u8, 1) << rng.int(u3);
            },
            1 => { // Interesting EVM byte overwrite
                const idx = rng.uintLessThan(usize, len);
                buf[idx] = INTERESTING_BYTES[rng.uintLessThan(usize, INTERESTING_BYTES.len)];
            },
            2 => { // Arithmetic add/sub
                const idx = rng.uintLessThan(usize, len);
                const delta: u8 = rng.uintLessThan(u8, 35) + 1;
                buf[idx] = if (rng.boolean()) buf[idx] +% delta else buf[idx] -% delta;
            },
            3 => { // Random byte overwrite
                const idx = rng.uintLessThan(usize, len);
                buf[idx] = rng.int(u8);
            },
            4 => { // Insert random bytes
                if (len < max_len) {
                    const add = @min(max_len - len, rng.uintLessThan(usize, 12) + 1);
                    const pos = rng.uintLessThan(usize, len + 1);
                    std.mem.copyBackwards(u8, buf[pos + add .. len + add], buf[pos..len]);
                    rng.bytes(buf[pos .. pos + add]);
                    len += add;
                }
            },
            5 => { // Delete slice
                if (len > 4) {
                    const del = @min(len - 1, rng.uintLessThan(usize, 12) + 1);
                    const pos = rng.uintLessThan(usize, len - del);
                    std.mem.copyForwards(u8, buf[pos .. len - del], buf[pos + del .. len]);
                    len -= del;
                }
            },
            6 => { // Duplicate internal chunk (creates loops/repeated opcodes)
                if (len >= 2 and len < max_len) {
                    const chunk = @min(@min(len, max_len - len), rng.uintLessThan(usize, 16) + 1);
                    const src = rng.uintLessThan(usize, len - chunk + 1);
                    @memcpy(buf[len .. len + chunk], buf[src .. src + chunk]);
                    len += chunk;
                }
            },
            else => { // Fresh random reset (keeps exploration from getting trapped)
                if (rng.uintLessThan(u8, 8) == 0) {
                    len = @min(max_len, rng.uintLessThan(usize, max_len) + 1);
                    rng.bytes(buf[0..len]);
                }
            },
        }
    }
    return len;
}

const WorkerConfig = struct {
    worker_id: usize,
    base_seed: u64,
    max_iters: u64,
    end_ns: ?i96,
    filter: ?[]const u8,
    minimize: bool,
    io: std.Io,
    total_execs: *std.atomic.Value(u64),
    failures: *std.atomic.Value(u64),
    stop_flag: *std.atomic.Value(bool),
};

/// Delta-debugging crash minimizer: shrinks a failing input by (1) deleting chunks
/// of halving size, (2) deleting individual bytes, and (3) zeroing bytes to produce
/// a minimal, canonical regression seed in milliseconds.
fn minimizeCrash(func: TargetFn, input: []const u8, out_buf: *[MAX_BUF_LEN]u8) usize {
    var best_len: usize = @min(input.len, MAX_BUF_LEN);
    @memcpy(out_buf[0..best_len], input[0..best_len]);
    if (best_len <= 1) return best_len;

    var cand: [MAX_BUF_LEN]u8 = undefined;
    var trials: usize = 0;
    const max_trials: usize = 256;

    // Pass 1: binary chunk deletion (ddmin style)
    var chunk: usize = best_len / 2;
    while (chunk >= 1 and trials < max_trials) : (chunk /= 2) {
        var pos: usize = 0;
        while (pos < best_len and best_len > 1 and trials < max_trials) {
            const end = @min(pos + chunk, best_len);
            const new_len = best_len - (end - pos);
            if (new_len == 0) break;
            @memcpy(cand[0..pos], out_buf[0..pos]);
            @memcpy(cand[pos..new_len], out_buf[end..best_len]);
            trials += 1;
            if (func({}, cand[0..new_len])) |_| {
                pos += chunk;
            } else |_| {
                @memcpy(out_buf[0..new_len], cand[0..new_len]);
                best_len = new_len;
            }
        }
    }

    // Pass 2: canonicalize bytes toward 0x00 while preserving the failure
    for (0..best_len) |idx| {
        if (trials >= max_trials) break;
        if (out_buf[idx] == 0) continue;
        const saved = out_buf[idx];
        out_buf[idx] = 0;
        trials += 1;
        if (func({}, out_buf[0..best_len])) |_| {
            out_buf[idx] = saved;
        } else |_| {}
    }

    return best_len;
}

fn printZigSlice(bytes: []const u8) void {
    std.debug.print("  zig=&.{{", .{});
    const cap = @min(bytes.len, 64);
    for (bytes[0..cap], 0..) |b, i| {
        if (i > 0) std.debug.print(",", .{});
        std.debug.print(" 0x{x:0>2}", .{b});
    }
    if (bytes.len > cap) std.debug.print(", ...", .{});
    std.debug.print(" }},\n", .{});
}

fn saveCrash(io: std.Io, target: TargetSpec, seed: u64, iter: u64, input: []const u8, err: anyerror, do_minimize: bool) void {
    var path_buf: [256]u8 = undefined;
    const saved: []const u8 = if (writeCrash(io, &path_buf, target.name, seed, iter, "", input)) |path| path else |save_err| @errorName(save_err);

    std.debug.print(
        "\n[FUZZ FAILURE] target={s} err={s} seed={d} iter={d} len={d} saved={s}\n  hex=",
        .{ target.name, @errorName(err), seed, iter, input.len, saved },
    );
    for (input[0..@min(input.len, 128)]) |b| {
        std.debug.print("{x:0>2}", .{b});
    }
    std.debug.print("\n", .{});

    if (do_minimize and input.len > 1) {
        var min_buf: [MAX_BUF_LEN]u8 = undefined;
        const min_len = minimizeCrash(target.func, input, &min_buf);
        var min_path_buf: [256]u8 = undefined;
        const min_saved: []const u8 = if (writeCrash(io, &min_path_buf, target.name, seed, iter, "_min", min_buf[0..min_len])) |p| p else |save_err| @errorName(save_err);
        std.debug.print(
            "[FUZZ MINIMIZED] target={s} {d}B -> {d}B saved={s}\n",
            .{ target.name, input.len, min_len, min_saved },
        );
        printZigSlice(min_buf[0..min_len]);
    } else {
        printZigSlice(input);
    }
}

/// Write the failing input to `.fuzz-crashes/` and return its path.
fn writeCrash(io: std.Io, path_buf: []u8, target_name: []const u8, seed: u64, iter: u64, suffix: []const u8, input: []const u8) ![]const u8 {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, ".fuzz-crashes");
    const path = try std.fmt.bufPrint(path_buf, ".fuzz-crashes/{s}_seed{d}_iter{d}{s}.bin", .{ target_name, seed, iter, suffix });
    try cwd.writeFile(io, .{ .sub_path = path, .data = input });
    return path;
}

fn nowNs(io: std.Io) i96 {
    return std.Io.Timestamp.now(io, .awake).nanoseconds;
}

fn workerMain(cfg: WorkerConfig) void {
    var prng = std.Random.DefaultPrng.init(cfg.base_seed ^ (@as(u64, cfg.worker_id) *% 0x9e3779b97f4a7c15));
    const rng = prng.random();

    // Build active target list respecting --target filter
    var active_indices: [TARGETS.len]usize = undefined;
    var active_count: usize = 0;
    var total_weight: u32 = 0;

    for (TARGETS, 0..) |t, idx| {
        if (cfg.filter) |flt| {
            if (std.mem.indexOf(u8, t.name, flt) == null) continue;
        }
        // C FFI global pool / handles share global state; run on worker 0 only.
        if (t.single_thread_only and cfg.worker_id != 0) continue;
        active_indices[active_count] = idx;
        active_count += 1;
        total_weight += t.weight;
    }
    if (active_count == 0) return;

    // Per-worker evolving corpus ring (16 slots x MAX_BUF_LEN bytes), seeded with
    // curated EVM/DeFi/Osaka templates plus random seeds.
    var corpus: [16][MAX_BUF_LEN]u8 = undefined;
    var corpus_lens = @as([16]usize, @splat(0));
    for (0..16) |s| {
        if (s < SEED_TEMPLATES.len) {
            const tmpl = SEED_TEMPLATES[s];
            @memcpy(corpus[s][0..tmpl.len], tmpl);
            corpus_lens[s] = tmpl.len;
        } else {
            const l = rng.uintLessThan(usize, 64) + 4;
            rng.bytes(corpus[s][0..l]);
            corpus_lens[s] = l;
        }
    }

    var work_buf: [MAX_BUF_LEN]u8 = undefined;
    var iter: u64 = 0;

    while (!cfg.stop_flag.load(.acquire)) {
        if (cfg.max_iters > 0 and iter >= cfg.max_iters) break;
        if (cfg.end_ns) |deadline| {
            if ((iter & 0x3f) == 0 and nowNs(cfg.io) >= deadline) break;
        }

        // Weighted target selection
        var pick = rng.uintLessThan(u32, total_weight);
        var chosen_idx = active_indices[0];
        for (active_indices[0..active_count]) |t_idx| {
            if (pick < TARGETS[t_idx].weight) {
                chosen_idx = t_idx;
                break;
            }
            pick -= TARGETS[t_idx].weight;
        }
        const target = TARGETS[chosen_idx];

        // Pick corpus entry & mutate
        const slot = rng.uintLessThan(usize, corpus.len);
        const seed_len = @min(corpus_lens[slot], target.max_len);
        @memcpy(work_buf[0..seed_len], corpus[slot][0..seed_len]);
        const mutated_len = mutateHavoc(rng, &work_buf, seed_len, target.max_len);

        // Execute target!
        target.func({}, work_buf[0..mutated_len]) catch |err| {
            saveCrash(cfg.io, target, cfg.base_seed, iter, work_buf[0..mutated_len], err, cfg.minimize);
            _ = cfg.failures.fetchAdd(1, .acq_rel);
            cfg.stop_flag.store(true, .release);
            return;
        };

        // Periodically retain mutated input in corpus ring for multi-generation evolution
        if ((iter & 0x1f) == 0) {
            const dst_slot = rng.uintLessThan(usize, corpus.len);
            @memcpy(corpus[dst_slot][0..mutated_len], work_buf[0..mutated_len]);
            corpus_lens[dst_slot] = mutated_len;
        }

        iter += 1;
        _ = cfg.total_execs.fetchAdd(1, .monotonic);
    }
}

fn findReplayTarget(path: []const u8, explicit_filter: ?[]const u8) ?TargetSpec {
    if (explicit_filter) |flt| {
        for (TARGETS) |t| {
            if (std.mem.eql(u8, t.name, flt)) return t;
        }
        for (TARGETS) |t| {
            if (std.mem.indexOf(u8, t.name, flt) != null) return t;
        }
        return null;
    }
    const base = std.fs.path.basename(path);
    // Match `<target>_seed...` using longest prefix match so nested target names disambiguate cleanly.
    var best: ?TargetSpec = null;
    for (TARGETS) |t| {
        if (std.mem.startsWith(u8, base, t.name)) {
            if (base.len == t.name.len or base[t.name.len] == '_' or base[t.name.len] == '-' or base[t.name.len] == '.') {
                if (best == null or t.name.len > best.?.name.len) best = t;
            }
        }
    }
    return best;
}

fn replayFile(io: std.Io, allocator: std.mem.Allocator, path: []const u8, explicit_filter: ?[]const u8) !bool {
    const target = findReplayTarget(path, explicit_filter) orelse {
        std.debug.print("[guillotine-fuzz] replay error: cannot infer target for '{s}' (pass --target=<name>)\n", .{path});
        return false;
    };
    const data = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024 * 1024));
    defer allocator.free(data);

    target.func({}, data) catch |err| {
        std.debug.print("[guillotine-fuzz] REPLAY FAILED: file={s} target={s} len={d} err={s}\n", .{ path, target.name, data.len, @errorName(err) });
        return false;
    };
    std.debug.print("[guillotine-fuzz] REPLAY OK: file={s} target={s} len={d}\n", .{ path, target.name, data.len });
    return true;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const allocator = init.gpa;

    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var seconds: u64 = 10;
    var max_iters: u64 = 0;
    var threads: usize = 1;
    var seed: u64 = @truncate(@as(u96, @bitCast(std.Io.Timestamp.now(io, .real).nanoseconds)));
    var filter: ?[]const u8 = null;
    var replay_file: ?[]const u8 = null;
    var replay_dir: ?[]const u8 = null;
    var minimize = true;

    for (args[1..]) |arg| {
        if (std.mem.startsWith(u8, arg, "--seconds=")) {
            seconds = try std.fmt.parseInt(u64, arg["--seconds=".len..], 10);
        } else if (std.mem.startsWith(u8, arg, "--iters=")) {
            max_iters = try std.fmt.parseInt(u64, arg["--iters=".len..], 10);
            seconds = 0;
        } else if (std.mem.startsWith(u8, arg, "--threads=")) {
            threads = @max(1, try std.fmt.parseInt(usize, arg["--threads=".len..], 10));
        } else if (std.mem.startsWith(u8, arg, "--seed=")) {
            seed = try std.fmt.parseInt(u64, arg["--seed=".len..], 10);
        } else if (std.mem.startsWith(u8, arg, "--target=")) {
            filter = arg["--target=".len..];
        } else if (std.mem.startsWith(u8, arg, "--replay=")) {
            replay_file = arg["--replay=".len..];
        } else if (std.mem.startsWith(u8, arg, "--replay-dir=")) {
            replay_dir = arg["--replay-dir=".len..];
        } else if (std.mem.eql(u8, arg, "--no-minimize")) {
            minimize = false;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            std.debug.print(
                \\Guillotine Cross-Platform Multi-Threaded Fuzz Campaign Runner
                \\
                \\Options:
                \\  --seconds=N       Run for N seconds (default: 10)
                \\  --iters=N         Run N iterations per thread (overrides --seconds)
                \\  --threads=N       Number of worker threads (default: 1)
                \\  --seed=S          Deterministic PRNG seed
                \\  --target=STR      Substring filter on target name (or explicit target for --replay)
                \\  --replay=PATH     Replay a single saved crash file (.fuzz-crashes/<target>_seed*.bin)
                \\  --replay-dir=DIR  Replay every .bin crash artifact under DIR
                \\  --no-minimize     Disable automatic delta-debugging crash minimization
                \\
                \\Targets ({d}):
                \\
            , .{TARGETS.len});
            for (TARGETS) |t| {
                std.debug.print("  - {s} (weight={d})\n", .{ t.name, t.weight });
            }
            return;
        }
    }

    if (replay_file) |path| {
        const ok = try replayFile(io, allocator, path, filter);
        if (!ok) std.process.exit(1);
        return;
    }

    if (replay_dir) |dir_path| {
        var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walk(allocator);
        defer walker.deinit();
        var replayed: usize = 0;
        var failed: usize = 0;
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file) continue;
            if (!std.mem.endsWith(u8, entry.basename, ".bin")) continue;
            const full_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir_path, entry.path });
            defer allocator.free(full_path);
            replayed += 1;
            if (!(try replayFile(io, allocator, full_path, filter))) failed += 1;
        }
        std.debug.print("[guillotine-fuzz] replay-dir complete: dir={s} files={d} failed={d}\n", .{ dir_path, replayed, failed });
        if (failed > 0) std.process.exit(1);
        return;
    }
    const start_ns = nowNs(io);
    const end_ns: ?i96 = if (seconds > 0) start_ns + @as(i96, seconds) * std.time.ns_per_s else null;

    var total_execs = std.atomic.Value(u64).init(0);
    var failures = std.atomic.Value(u64).init(0);
    var stop_flag = std.atomic.Value(bool).init(false);

    std.debug.print(
        "[guillotine-fuzz] starting campaign: targets={d} threads={d} seconds={d} iters={d} seed={d} filter={s}\n",
        .{ TARGETS.len, threads, seconds, max_iters, seed, filter orelse "*" },
    );

    const handles = try allocator.alloc(std.Thread, threads);
    defer allocator.free(handles);

    var spawned: usize = 0;
    for (0..threads) |tid| {
        const cfg = WorkerConfig{
            .worker_id = tid,
            .base_seed = seed,
            .max_iters = max_iters,
            .end_ns = end_ns,
            .filter = filter,
            .minimize = minimize,
            .io = io,
            .total_execs = &total_execs,
            .failures = &failures,
            .stop_flag = &stop_flag,
        };
        handles[tid] = try std.Thread.spawn(.{}, workerMain, .{cfg});
        spawned += 1;
    }

    for (handles[0..spawned]) |h| {
        h.join();
    }

    const elapsed_ms: f64 = @as(f64, @floatFromInt(nowNs(io) - start_ns)) / 1_000_000.0;
    const execs = total_execs.load(.acquire);
    const exec_per_sec: f64 = if (elapsed_ms > 0) (@as(f64, @floatFromInt(execs)) * 1000.0 / elapsed_ms) else 0;
    const fail_count = failures.load(.acquire);

    std.debug.print(
        "[guillotine-fuzz] finished: execs={d} elapsed={d:.1}ms rate={d:.0} exec/s failures={d}\n",
        .{ execs, elapsed_ms, exec_per_sec, fail_count },
    );

    if (fail_count > 0) {
        std.process.exit(1);
    }
}
