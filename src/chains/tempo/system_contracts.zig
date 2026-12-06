//! Canonical Tempo precompile, token and predeploy addresses.
//!
//! Source: `tempoxyz/tempo` `crates/contracts/src/precompiles/mod.rs`
//! (`SYSTEM_PRECOMPILES`), `crates/hardfork/src/constants.rs` and
//! `crates/primitives/src/address.rs` (`TIP20_TOKEN_PREFIX`).

const std = @import("std");
const primitives = @import("voltaire");
const hardforks = @import("hardforks.zig");

pub const Address = primitives.Address;
pub const TempoSpecId = hardforks.TempoSpecId;

fn addr(comptime hex: *const [40]u8) Address {
    var out: Address = undefined;
    _ = std.fmt.hexToBytes(&out.bytes, hex) catch @compileError("bad Tempo address literal");
    return out;
}

/// PathUSD, the default fee token and first TIP-20 (`id = 0`).
pub const PATH_USD: Address = addr("20C0000000000000000000000000000000000000");
/// oUSD, the second fallback fee token from T13.
pub const OUSD: Address = addr("20c0000000000000000000006a37da5c996874be");
pub const DEFAULT_FEE_TOKEN: Address = PATH_USD;

pub const TIP_FEE_MANAGER: Address = addr("feec000000000000000000000000000000000000");
pub const TIP403_REGISTRY: Address = addr("403C000000000000000000000000000000000000");
pub const TIP20_FACTORY: Address = addr("20FC000000000000000000000000000000000000");
pub const STABLECOIN_DEX: Address = addr("dec0000000000000000000000000000000000000");
pub const NONCE_MANAGER: Address = addr("4E4F4E4345000000000000000000000000000000");
pub const VALIDATOR_CONFIG: Address = addr("CCCCCCCC00000000000000000000000000000000");
pub const VALIDATOR_CONFIG_V2: Address = addr("CCCCCCCC00000000000000000000000000000001");
pub const ACCOUNT_KEYCHAIN: Address = addr("AAAAAAAA00000000000000000000000000000000");
pub const ADDRESS_REGISTRY: Address = addr("FDC0000000000000000000000000000000000000");
pub const SIGNATURE_VERIFIER: Address = addr("5165300000000000000000000000000000000000");
pub const RECEIVE_POLICY_GUARD: Address = addr("B10C000000000000000000000000000000000000");
pub const STORAGE_CREDITS: Address = addr("1060000000000000000000000000000000000000");
pub const CURRENT_COMMITTEE: Address = addr("C077E00000000000000000000000000000000000");
pub const CONFIGURABLE_ACCOUNT: Address = addr("AACC000000000000000000000000000000000000");

/// Standard predeploys in the Tempo genesis (`crates/contracts/src/lib.rs`).
pub const MULTICALL3: Address = addr("cA11bde05977b3631167028862bE2a173976CA11");
pub const CREATEX: Address = addr("ba5Ed099633D3B313e4D5F7bdc1305d3c28ba5Ed");
pub const PERMIT2: Address = addr("000000000022d473030f116ddee9f6b43ac78ba3");

/// Every TIP-20 token address starts with these 12 bytes; the last 8 are the token id.
pub const TIP20_TOKEN_PREFIX = [12]u8{ 0x20, 0xC0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };

/// `is_tip20_prefix`: prefix check only, not proof that the token was created.
pub fn isTip20(address: Address) bool {
    return std.mem.eql(u8, address.bytes[0..12], &TIP20_TOKEN_PREFIX);
}

/// `Address::new_tip20`: the token address for an 8-byte id (`0` is PathUSD).
pub fn tip20Address(id: u64) Address {
    var out: Address = undefined;
    @memcpy(out.bytes[0..12], &TIP20_TOKEN_PREFIX);
    std.mem.writeInt(u64, out.bytes[12..20], id, .big);
    return out;
}

pub const SystemPrecompile = struct {
    address: Address,
    since: TempoSpecId,
};

/// Fixed-address system precompiles and the fork that activates each.
pub const SYSTEM_PRECOMPILES = [_]SystemPrecompile{
    .{ .address = TIP403_REGISTRY, .since = .GENESIS },
    .{ .address = TIP_FEE_MANAGER, .since = .GENESIS },
    .{ .address = STABLECOIN_DEX, .since = .GENESIS },
    .{ .address = NONCE_MANAGER, .since = .GENESIS },
    .{ .address = ACCOUNT_KEYCHAIN, .since = .GENESIS },
    .{ .address = VALIDATOR_CONFIG, .since = .GENESIS },
    .{ .address = VALIDATOR_CONFIG_V2, .since = .GENESIS },
    .{ .address = TIP20_FACTORY, .since = .GENESIS },
    .{ .address = ADDRESS_REGISTRY, .since = .T3 },
    .{ .address = SIGNATURE_VERIFIER, .since = .T3 },
    .{ .address = RECEIVE_POLICY_GUARD, .since = .T6 },
    .{ .address = STORAGE_CREDITS, .since = .T7 },
    .{ .address = CURRENT_COMMITTEE, .since = .T8 },
    .{ .address = CONFIGURABLE_ACCOUNT, .since = .T14 },
};

/// True when `address` is a fixed-address system precompile active at `spec`.
pub fn isSystemPrecompile(address: Address, spec: TempoSpecId) bool {
    for (SYSTEM_PRECOMPILES) |entry| {
        if (entry.address.equals(address)) return spec.isAtLeast(entry.since);
    }
    return false;
}

/// `Address::is_precompile`: any TIP-20 prefixed address or an active system precompile.
pub fn isTempoPrecompile(address: Address, spec: TempoSpecId) bool {
    return isTip20(address) or isSystemPrecompile(address, spec);
}

/// `fallback_fee_tokens`: PathUSD, then oUSD from T13.
pub fn fallbackFeeTokens(spec: TempoSpecId) []const Address {
    const both = comptime [_]Address{ PATH_USD, OUSD };
    return if (spec.isAtLeast(.T13)) &both else both[0..1];
}

const testing = std.testing;

test "Tempo TIP-20 prefix, token ids and system precompile activation" {
    try testing.expect(isTip20(PATH_USD));
    try testing.expect(isTip20(OUSD));
    try testing.expect(!isTip20(TIP20_FACTORY));
    try testing.expect(!isTip20(TIP_FEE_MANAGER));
    try testing.expect(tip20Address(0).equals(PATH_USD));
    try testing.expect(tip20Address(0x6a37da5c996874be).equals(OUSD));
    try testing.expectEqual(@as(u8, 0xfe), TIP_FEE_MANAGER.bytes[0]);
    try testing.expectEqual(@as(u8, 0xec), TIP_FEE_MANAGER.bytes[1]);
    try testing.expectEqualStrings("NONCE", NONCE_MANAGER.bytes[0..5]);

    try testing.expect(isSystemPrecompile(TIP_FEE_MANAGER, .GENESIS));
    try testing.expect(isSystemPrecompile(NONCE_MANAGER, .T0));
    try testing.expect(!isSystemPrecompile(SIGNATURE_VERIFIER, .T2));
    try testing.expect(isSystemPrecompile(SIGNATURE_VERIFIER, .T3));
    try testing.expect(!isSystemPrecompile(STORAGE_CREDITS, .T6));
    try testing.expect(isSystemPrecompile(CONFIGURABLE_ACCOUNT, .T14));
    try testing.expect(!isSystemPrecompile(MULTICALL3, .T14));
    try testing.expect(isTempoPrecompile(tip20Address(42), .T0));
    try testing.expect(!isTempoPrecompile(Address.fromU256(0x100), .T0));

    try testing.expectEqual(@as(usize, 1), fallbackFeeTokens(.T12).len);
    try testing.expectEqual(@as(usize, 2), fallbackFeeTokens(.T13).len);
    try testing.expect(fallbackFeeTokens(.T13)[1].equals(OUSD));
}
