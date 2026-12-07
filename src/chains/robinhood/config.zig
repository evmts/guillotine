//! Immutable parameters from Robinhood's Nitro chain info files and genesis headers.
const std = @import("std");
const Address = @import("voltaire").Address;
const chain_spec = @import("../chain_spec.zig");
const Network = @import("hardforks.zig").Network;

/// Sequencer block production target. Nitro pricing advances by elapsed header seconds.
pub const TARGET_BLOCK_TIME_MS: u64 = 100;
pub const MAX_CODE_SIZE: u32 = 98_304;
pub const MAX_INIT_CODE_SIZE: u32 = 196_608;

/// Canonical `ChainSpec` for Robinhood Orbit (`mainnet = 4663`, `testnet = 46630`).
pub fn chainSpec(comptime network: Network) chain_spec.ChainSpec {
    const built = chain_spec.ChainSpec{
        .name = if (network == .mainnet) "robinhood" else "robinhood-testnet",
        .chain_id = @backingInt(network),
        .native_symbol = "ETH",
        .family = .arbitrum_orbit,
        .hardfork = .OSAKA,
        .gas_accounting = .arbitrum_2d,
        .block_gas_limit = 1 << 50,
        .max_bytecode_size = MAX_CODE_SIZE,
        .max_initcode_size = MAX_INIT_CODE_SIZE,
        .block_time_ms = TARGET_BLOCK_TIME_MS,
        .base_fee_sink = .burn,
        .blob_schedule = .{ .target = 0, .max = 0, .base_fee_update_fraction = 1 },
        .recommended_dispatch_entries = 16_384,
        .recommended_dispatch_bytes = 512 * 1024 * 1024,
        .recommended_jit_capacity = 8_192,
    };
    comptime built.validate();
    return built;
}

pub const MAINNET_SPEC: chain_spec.ChainSpec = chainSpec(.mainnet);
pub const TESTNET_SPEC: chain_spec.ChainSpec = chainSpec(.testnet);

pub const Genesis = struct {
    hash: [32]u8,
    owner: Address,
    bridge: Address,
    inbox: Address,
    sequencer_inbox: Address,
    rollup: Address,
    l1_deployment_block: u64,
};

pub fn genesis(network: Network) Genesis {
    return switch (network) {
        .mainnet => .{
            .hash = std.mem.toBytes(std.mem.nativeToBig(
                u256,
                0xaad15f3d702aaea00caf3e9bb56395efe9127bc3b31b24921abf1eee3409305c,
            )),
            .owner = Address.fromU256(0xc8451c5de260e7ea1b879e7994967077e71230ca),
            .bridge = Address.fromU256(0xdf8755334ce7a73ccf6b581c02ea649ae3e864b3),
            .inbox = Address.fromU256(0x1a07cc4bd17e0118bdb54d70990d2158abad7a2d),
            .sequencer_inbox = Address.fromU256(0xbd0d173eeb87d57a09521c24388a12789f33ba96),
            .rollup = Address.fromU256(0x23a19d23e89166adedbdcb432518ab01e4272d94),
            .l1_deployment_block = 24_994_238,
        },
        .testnet => .{
            .hash = std.mem.toBytes(std.mem.nativeToBig(
                u256,
                0x829a42e6d68c872aafcef3abb2123fe371138fc415dd8b44381bbbf23049dd32,
            )),
            .owner = Address.fromU256(0x7131b1c28df46d845ee044f2f79ac19ba14526a8),
            .bridge = Address.fromU256(0x96295bdad104ead97cc08797b3dc68eff59ccf30),
            .inbox = Address.fromU256(0xf2939afa86f6f933a3ce17fcab007907b6b0b7a4),
            .sequencer_inbox = Address.fromU256(0xa0d9db3dc9791d54b5183c1c1866efe1eca7d414),
            .rollup = Address.fromU256(0xdc5f8e399dbd8a9f5f87aec4c23beb12431b386d),
            .l1_deployment_block = 10_204_516,
        },
    };
}

test "Robinhood Chain genesis matches both network identities and deployed code limits" {
    const main = genesis(.mainnet);
    const sepolia = genesis(.testnet);
    try std.testing.expectEqual(@as(u64, 24_994_238), main.l1_deployment_block);
    try std.testing.expectEqual(@as(u8, 0xaa), main.hash[0]);
    try std.testing.expectEqual(@as(u8, 0x32), sepolia.hash[31]);
    try std.testing.expect(!main.bridge.equals(sepolia.bridge));
    try std.testing.expectEqual(@as(u32, 96 * 1024), MAX_CODE_SIZE);
    try std.testing.expectEqual(@as(u32, 192 * 1024), MAX_INIT_CODE_SIZE);
}
