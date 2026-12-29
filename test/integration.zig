// Integration test aggregator
// This file imports all integration tests from the test directory
// Unit tests are in src/root.zig, library tests in lib/root.zig

const std = @import("std");

// Suppress debug logging for tests to keep output clean
pub const std_options = std.Options{
    .log_level = .err,
};

test {
    _ = @import("blob_gas_test.zig");
    _ = @import("docs_test.zig");
    _ = @import("embedding_and_inspectors_test.zig");
    _ = @import("fixtures.zig");
    _ = @import("high_gas_limit_test.zig");
    _ = @import("minimal_evm_revm_differential_test.zig");
    _ = @import("differential/verified_evm_differential_test.zig");

    // Differential test suites
    _ = @import("differential/arithmetic_minimal_test.zig");
    _ = @import("differential/bitwise_extended_test.zig");
    _ = @import("differential/call_stack_edge_cases_test.zig");
    _ = @import("differential/comparison_opcodes_test.zig");
    _ = @import("differential/context_operations_test.zig");
    _ = @import("differential/create_failure_test.zig");
    _ = @import("differential/debug_math_only.zig");
    _ = @import("differential/env_operations_test.zig");
    _ = @import("differential/environmental_extended_test.zig");
    _ = @import("differential/gas_edge_cases_test.zig");
    _ = @import("differential/jump_handlers_test.zig");
    _ = @import("differential/keccak_logs_test.zig");
    _ = @import("differential/log_operations_test.zig");
    _ = @import("differential/math_operations_test.zig");
    _ = @import("differential/memory_edge_cases_test.zig");
    _ = @import("differential/memory_missing_operations_test.zig");
    _ = @import("differential/memory_operations_test.zig");
    _ = @import("differential/precompile_comprehensive_test.zig");
    _ = @import("differential/precompiles_test.zig");
    _ = @import("differential/push_comprehensive_test.zig");
    _ = @import("differential/revert_scenarios_test.zig");
    _ = @import("differential/stack_edge_cases_test.zig");
    _ = @import("differential/stack_operations_test.zig");
    _ = @import("differential/stop_opcode_test.zig");
    _ = @import("differential/storage_operations_test.zig");
    _ = @import("differential/synthetic_toggle_test.zig");
    _ = @import("differential/system_extended_test.zig");
    _ = @import("differential/system_handlers_test.zig");
    _ = @import("differential/system_operations_test.zig");
    _ = @import("differential/ten_thousand_hashes_test.zig");

    // EVM integration & state atomicity tests
    _ = @import("evm/transfer_test.zig");
    _ = @import("evm/ephemeral_view_test.zig");
    _ = @import("evm/journal_snapshot_test.zig");
    _ = @import("evm/contract_tracker_test.zig");
    _ = @import("evm/dispatch_slots_test.zig");
    _ = @import("evm/memory_expansion_test.zig");
    _ = @import("evm/branch_fusion_test.zig");
    _ = @import("evm/bytecode_iteration_test.zig");
    _ = @import("evm/exceptional_halts_test.zig");
    _ = @import("evm/block_prologue_test.zig");
    _ = @import("evm/access_list_test.zig");
    _ = @import("evm/access_list_model_check_test.zig");
    _ = @import("evm/erc20_deployment_issue.zig");
    _ = @import("evm/selfdestruct_records_test.zig");
    _ = @import("evm/allocation_failure_snapshot_test.zig");
    _ = @import("evm/transaction_admission_test.zig");
    _ = @import("evm/state_atomicity_test.zig");
    _ = @import("evm/eip161_state_clearing_test.zig");
    _ = @import("evm/host_oom_abort_test.zig");
    _ = @import("evm/gas_and_code_bounds_test.zig");
    _ = @import("evm/custom_evm_config_test.zig");

    // Block-STM protocol tests
    _ = @import("block/block_stm_interleaving_test.zig");

    // Trace validation, C ABI, and frame debug printer tests
    _ = @import("trace_validation_test.zig");
    _ = @import("c_api/c_abi_extensions_test.zig");
    _ = @import("frame/frame_pretty_print_test.zig");

    // Provider integration tests
    _ = @import("provider/mock_provider.zig");
    _ = @import("provider/provider_integration_test.zig");
    _ = @import("provider/provider_advanced_test.zig");

    // End-to-end full-block Osaka and cross-tier equivalence suites
    _ = @import("e2e/block_execution_e2e_test.zig");
    _ = @import("e2e/cross_tier_equivalence_test.zig");
}
