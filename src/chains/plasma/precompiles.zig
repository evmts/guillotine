//! Plasma precompile configuration by `PlasmaSpecId`.
//!
//! Plasma's `eth_config` lists exactly the Ethereum Prague set: `0x01`..`0x0A`
//! (including the KZG point evaluation precompile, even though the blob schedule
//! is zero) and BLS12-381 `0x0B`..`0x11`. It adds none and removes none, and
//! `P256VERIFY` (`0x100`) is absent because Osaka is not active.

const std = @import("std");
const primitives = @import("voltaire");
const precompiles = @import("precompiles");
const chain_spec = @import("../chain_spec.zig");
const hardforks = @import("hardforks.zig");

pub const Address = primitives.Address;
pub const PlasmaSpecId = hardforks.PlasmaSpecId;
pub const PrecompileEntry = chain_spec.PrecompileEntry;

pub const KZG_POINT_EVAL_ADDRESS: Address = precompiles.POINT_EVALUATION_ADDRESS;
pub const P256_VERIFY_ADDRESS: Address = precompiles.p256verify.P256VERIFY_ADDRESS;
/// First and last address of the contiguous Prague precompile range.
pub const FIRST_PRECOMPILE: u16 = 0x01;
pub const LAST_PRECOMPILE: u16 = 0x11;

/// Chain-specific precompile entries for `spec`. Plasma adds none.
pub fn entries(comptime spec: PlasmaSpecId) []const PrecompileEntry {
    return switch (spec) {
        .PRAGUE => &.{},
    };
}

/// Built-in Ethereum precompiles suppressed under `spec`. Plasma suppresses none.
pub fn disabledPrecompiles(comptime spec: PlasmaSpecId) []const Address {
    return switch (spec) {
        .PRAGUE => &.{},
    };
}

/// True when `address` is an active precompile under `spec`.
pub fn isPrecompile(spec: PlasmaSpecId, address: Address) bool {
    return switch (spec) {
        .PRAGUE => {
            const value = std.mem.readInt(u160, &address.bytes, .big);
            return value >= FIRST_PRECOMPILE and value <= LAST_PRECOMPILE;
        },
    };
}

const testing = std.testing;

test "Plasma precompile set is exactly Ethereum Prague 0x01..0x11" {
    try testing.expectEqual(@as(usize, 0), entries(.PRAGUE).len);
    try testing.expectEqual(@as(usize, 0), disabledPrecompiles(.PRAGUE).len);
    var idx: u16 = FIRST_PRECOMPILE;
    while (idx <= LAST_PRECOMPILE) : (idx += 1) {
        try testing.expect(isPrecompile(.PRAGUE, Address.fromU256(idx)));
    }
    try testing.expect(isPrecompile(.PRAGUE, KZG_POINT_EVAL_ADDRESS));
    try testing.expect(!isPrecompile(.PRAGUE, Address.fromU256(0)));
    try testing.expect(!isPrecompile(.PRAGUE, Address.fromU256(0x12)));
    try testing.expect(!isPrecompile(.PRAGUE, P256_VERIFY_ADDRESS));
}
