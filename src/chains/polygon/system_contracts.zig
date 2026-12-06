//! Canonical Polygon PoS (Bor) system contracts, predeploys, coinbase, and BurntContract addresses.
//!
//! Source: `0xPolygon/bor` `params/config.go` (`BorMainnetChainConfig`, `AmoyChainConfig`).

const std = @import("std");
const primitives = @import("voltaire");
const hardforks = @import("hardforks.zig");

pub const Address = primitives.Address;
pub const PolygonChain = hardforks.PolygonChain;

/// Bor ValidatorSet system predeploy (`0x0000...1000`).
pub const VALIDATOR_SET: Address = Address.fromU256(0x1000);
/// Bor StateReceiver predeploy invoked by zero-gas StateSync system calls (`0x0000...1001`).
pub const STATE_RECEIVER: Address = Address.fromU256(0x1001);
/// Polygon PoS native POL / MATIC MRC20 wrapper predeploy (`0x0000...1010`).
pub const MRC20: Address = Address.fromU256(0x1010);
/// Protocol system caller address for Bor StateSync (`0xffff...fffe`).
pub const SYSTEM_ADDRESS: Address = Address{
    .bytes = .{
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xfe,
    },
};

/// Post-Rio VEBloP default block coinbase (`0x7Ee41D8A25641000661B1EF5E6AE8A00400466B0`).
pub const RIO_COINBASE: Address = Address{
    .bytes = .{
        0x7e, 0xe4, 0x1d, 0x8a, 0x25, 0x64, 0x10, 0x00, 0x66, 0x1b,
        0x1e, 0xf5, 0xe6, 0xae, 0x8a, 0x00, 0x40, 0x04, 0x66, 0xb0,
    },
};

/// Mainnet BurntContract at London (block 23,850,000): `0x70bcA57F4579f58670aB2d18Ef16e02C17553C38`.
pub const MAINNET_BURNT_LONDON: Address = Address{
    .bytes = .{
        0x70, 0xbc, 0xa5, 0x7f, 0x45, 0x79, 0xf5, 0x86, 0x70, 0xab,
        0x2d, 0x18, 0xef, 0x16, 0xe0, 0x2c, 0x17, 0x55, 0x3c, 0x38,
    },
};

/// Mainnet BurntContract at Agra (block 50,523,000): `0x7A8ed27F4C30512326878652d20fC85727401854`.
pub const MAINNET_BURNT_AGRA: Address = Address{
    .bytes = .{
        0x7a, 0x8e, 0xd2, 0x7f, 0x4c, 0x30, 0x51, 0x23, 0x26, 0x87,
        0x86, 0x52, 0xd2, 0x0f, 0xc8, 0x57, 0x27, 0x40, 0x18, 0x54,
    },
};

/// Mainnet BurntContract at Lisovo (block 83,756,500): `0x3ef57def668054dd750bd260526105c4eeef104f`.
pub const MAINNET_BURNT_LISOVO: Address = Address{
    .bytes = .{
        0x3e, 0xf5, 0x7d, 0xef, 0x66, 0x80, 0x54, 0xdd, 0x75, 0x0b,
        0xd2, 0x60, 0x52, 0x61, 0x05, 0xc4, 0xee, 0xef, 0x10, 0x4f,
    },
};

/// Amoy BurntContract at genesis (block 0): `0x000000000000000000000000000000000000dEaD`.
pub const AMOY_BURNT_GENESIS: Address = Address.fromU256(0xdead);

/// Amoy BurntContract at London (block 73,100): `0xeCDD77cE6f146cCf5dab707941d318Bd50eeD2C9`.
pub const AMOY_BURNT_LONDON: Address = Address{
    .bytes = .{
        0xec, 0xdd, 0x77, 0xce, 0x6f, 0x14, 0x6c, 0xcf, 0x5d, 0xab,
        0x70, 0x79, 0x41, 0xd3, 0x18, 0xbd, 0x50, 0xee, 0xd2, 0xc9,
    },
};

/// Resolve the active Bor `BurntContract` address at `block_number` (mirrors `BorConfig.CalculateBurntContract`).
/// Returns null on Mainnet before London (block 23,850,000).
pub fn burntContractAt(chain: PolygonChain, block_number: u64) ?Address {
    return switch (chain) {
        .mainnet => {
            if (block_number >= hardforks.MAINNET.lisovo) return MAINNET_BURNT_LISOVO;
            if (block_number >= hardforks.MAINNET.agra) return MAINNET_BURNT_AGRA;
            if (block_number >= hardforks.MAINNET.london) return MAINNET_BURNT_LONDON;
            return null;
        },
        .amoy => {
            if (block_number >= hardforks.AMOY.london) return AMOY_BURNT_LONDON;
            return AMOY_BURNT_GENESIS;
        },
    };
}

/// Resolve the active `BurntContract` for a named `BorSpecId`.
pub fn burntContractForSpec(chain: PolygonChain, spec: hardforks.BorSpecId) Address {
    return burntContractAt(chain, chain.schedule().activationBlock(spec)) orelse MAINNET_BURNT_LONDON;
}

/// Default block coinbase address at `block_number` (mirrors `BorConfig.CalculateCoinbase`).
pub fn defaultCoinbaseAt(chain: PolygonChain, block_number: u64) Address {
    const rio_block = chain.schedule().rio;
    return if (block_number >= rio_block) RIO_COINBASE else primitives.ZERO_ADDRESS;
}

const testing = std.testing;

test "Polygon BurntContract transitions match 0xPolygon/bor" {
    try testing.expect(burntContractAt(.mainnet, hardforks.MAINNET.london - 1) == null);
    try testing.expect(burntContractAt(.mainnet, hardforks.MAINNET.london).?.equals(MAINNET_BURNT_LONDON));
    try testing.expect(burntContractAt(.mainnet, hardforks.MAINNET.agra - 1).?.equals(MAINNET_BURNT_LONDON));
    try testing.expect(burntContractAt(.mainnet, hardforks.MAINNET.agra).?.equals(MAINNET_BURNT_AGRA));
    try testing.expect(burntContractAt(.mainnet, hardforks.MAINNET.lisovo - 1).?.equals(MAINNET_BURNT_AGRA));
    try testing.expect(burntContractAt(.mainnet, hardforks.MAINNET.lisovo).?.equals(MAINNET_BURNT_LISOVO));

    try testing.expect(burntContractAt(.amoy, 0).?.equals(AMOY_BURNT_GENESIS));
    try testing.expect(burntContractAt(.amoy, hardforks.AMOY.london).?.equals(AMOY_BURNT_LONDON));
    try testing.expect(defaultCoinbaseAt(.mainnet, hardforks.MAINNET.rio - 1).equals(primitives.ZERO_ADDRESS));
    try testing.expect(defaultCoinbaseAt(.mainnet, hardforks.MAINNET.rio).equals(RIO_COINBASE));
}
