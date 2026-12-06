//! Root of the `chains-tests` binary (`zig build test-chains`).
//!
//! A Zig module may import only files under its root file's directory. Rooting the
//! binary in `src/` lets pure OP Stack chain modules (`src/chains/ink/`,
//! `src/chains/worldchain/`, `src/chains/xlayer/`, etc.) import the shared rules in
//! `src/layer2/optimism/` by relative path, exactly as they do inside the `evm`
//! module rooted at `src/root.zig`.

comptime {
    _ = @import("chains/test_root.zig");
}

test "chains test root pins the chain aggregator" {
    const std = @import("std");
    const chains = @import("chains/mod.zig");
    try std.testing.expectEqual(@as(u64, 57_073), chains.ink.MAINNET_SPEC.chain_id);
    try std.testing.expectEqual(@as(u64, 480), chains.worldchain.MAINNET_SPEC.chain_id);
    try std.testing.expectEqual(@as(u64, 196), chains.xlayer.MAINNET_SPEC.chain_id);
}
