//! Unit test aggregator for pure chain consensus modules (`zig build test-chains`).

comptime {
    _ = @import("gnosis/mod.zig");
    _ = @import("mod.zig");
    _ = @import("chain_spec.zig");
    _ = @import("registry.zig");
    _ = @import("polygon/mod.zig");
    _ = @import("avalanche/mod.zig");
    _ = @import("avalanche/hardforks.zig");
    _ = @import("avalanche/acp176.zig");
    _ = @import("avalanche/precompiles.zig");
    _ = @import("polygon/hardforks.zig");
    _ = @import("polygon/system_contracts.zig");
    _ = @import("polygon/eip1559.zig");
    _ = @import("polygon/fees.zig");
    _ = @import("polygon/precompiles.zig");
    _ = @import("polygon/config.zig");
    _ = @import("bsc/mod.zig");
    _ = @import("bsc/hardforks.zig");
    _ = @import("bsc/system_contracts.zig");
    _ = @import("bsc/eip1559.zig");
    _ = @import("bsc/blobs.zig");
    _ = @import("bsc/fees.zig");
    _ = @import("bsc/outcome.zig");
    _ = @import("bsc/rlp_view.zig");
    _ = @import("bsc/secp256k1.zig");
    _ = @import("bsc/bls_signature.zig");
    _ = @import("bsc/double_sign.zig");
    _ = @import("bsc/precompiles.zig");
    _ = @import("bsc/config.zig");
    _ = @import("bsc/tendermint/mod.zig");
    _ = @import("bsc/tendermint/amino.zig");
    _ = @import("bsc/tendermint/pubkey.zig");
    _ = @import("bsc/tendermint/ed25519.zig");
    _ = @import("bsc/tendermint/secp256k1.zig");
    _ = @import("bsc/tendermint/types.zig");
    _ = @import("bsc/tendermint/hash.zig");
    _ = @import("bsc/tendermint/lightclient.zig");
    _ = @import("bsc/tendermint/proto.zig");
    _ = @import("bsc/tendermint/ics23.zig");
    _ = @import("bsc/tendermint/iavl.zig");
    _ = @import("bsc/tendermint/vectors_header.zig");
    _ = @import("bsc/tendermint/vectors_iavl.zig");
    _ = @import("bsc/cometbft/mod.zig");
    _ = @import("bsc/cometbft/proto.zig");
    _ = @import("bsc/cometbft/messages.zig");
    _ = @import("bsc/cometbft/ed25519.zig");
    _ = @import("bsc/cometbft/hashing.zig");
    _ = @import("bsc/cometbft/validate.zig");
    _ = @import("bsc/cometbft/consensus_state.zig");
    _ = @import("bsc/cometbft/verify.zig");
    _ = @import("bsc/cometbft/apply.zig");
    _ = @import("hyperevm/mod.zig");
    _ = @import("hyperevm/hardforks.zig");
    _ = @import("hyperevm/dual_block.zig");
    _ = @import("hyperevm/eip1559.zig");
    _ = @import("hyperevm/fees.zig");
    _ = @import("hyperevm/system_contracts.zig");
    _ = @import("hyperevm/core_writer.zig");
    _ = @import("hyperevm/core_state.zig");
    _ = @import("hyperevm/read_abi.zig");
    _ = @import("hyperevm/read_precompiles.zig");
    _ = @import("hyperevm/precompiles.zig");
    _ = @import("hyperevm/config.zig");
    _ = @import("monad/mod.zig");
    _ = @import("monad/hardforks.zig");
    _ = @import("monad/base_fee.zig");
    _ = @import("monad/fees.zig");
    _ = @import("monad/precompiles.zig");
    _ = @import("monad/system.zig");
    _ = @import("monad/reserve.zig");
    _ = @import("monad/config.zig");
    _ = @import("monad/staking/test_root.zig");
}

test {
    @import("std").testing.refAllDecls(@import("mod.zig"));
}
