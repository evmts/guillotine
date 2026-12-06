//! Test root aggregating Layer 2 unit tests (Optimism, Base, Arbitrum).
comptime {
    _ = @import("invariant.zig");
    _ = @import("layer2_config.zig");
    _ = @import("optimism/spec.zig");
    _ = @import("optimism/constants.zig");
    _ = @import("optimism/l1_block_info.zig");
    _ = @import("optimism/transaction.zig");
    _ = @import("optimism/deposit.zig");
    _ = @import("optimism/da_footprint.zig");
    _ = @import("optimism/eip1559.zig");
    _ = @import("optimism/fast_lz.zig");
    _ = @import("optimism/precompiles.zig");
    _ = @import("base/config.zig");
    _ = @import("base/hardforks.zig");
    _ = @import("base/fees.zig");
    _ = @import("base/precompiles.zig");
    _ = @import("base/predeploys.zig");
    _ = @import("base/transitions.zig");
    _ = @import("base/native/mod.zig");
    _ = @import("base/native/abi.zig");
    _ = @import("base/native/context.zig");
    _ = @import("base/native/storage.zig");
    _ = @import("base/native/activation.zig");
    _ = @import("base/native/policy.zig");
    _ = @import("base/native/tx_context.zig");
    _ = @import("base/native/b20_core.zig");
    _ = @import("base/native/b20_factory.zig");
    _ = @import("base/native/b20_token.zig");
    _ = @import("arbitrum/mod.zig");
    _ = @import("arbitrum/chain_config.zig");
    _ = @import("arbitrum/abi.zig");
    _ = @import("arbitrum/arbos_state.zig");
    _ = @import("arbitrum/storage_layout.zig");
    _ = @import("arbitrum/gas_model.zig");
    _ = @import("arbitrum/precompiles.zig");
    _ = @import("arbitrum/precompiles_sys.zig");
    _ = @import("arbitrum/precompiles_ops.zig");
    _ = @import("arbitrum/precompiles_table.zig");
    _ = @import("arbitrum/arbos_types.zig");
    _ = @import("arbitrum/transactions.zig");
}

test {
    @import("std").testing.refAllDecls(@import("mod.zig"));
}

comptime {
    _ = @import("executor.zig");
}
