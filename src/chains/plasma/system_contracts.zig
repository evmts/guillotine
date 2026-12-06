//! Canonical Plasma contract and beneficiary addresses.
//!
//! Sources: `docs.plasma.org` "Plasma contracts", `docs.usdt0.to` deployments, the
//! `PlasmaLaboratories/node-templates` genesis files, and `eth_getCode` /
//! `eth_getBlockByNumber` against `rpc.plasma.to` and `testnet-rpc.plasma.to`.
//!
//! Plasma publishes no protocol paymaster address: the zero-fee lane is a relayer
//! service. `host.zig` therefore takes the paymaster account as configuration.

const std = @import("std");
const primitives = @import("voltaire");
const hardforks = @import("hardforks.zig");

pub const Address = primitives.Address;
pub const PlasmaChain = hardforks.PlasmaChain;

/// USDT0 token decimals.
pub const USDT0_DECIMALS: u8 = 6;
/// XPL native token decimals.
pub const XPL_DECIMALS: u8 = 18;

/// Canonical USDT0 token on mainnet, 6 decimals (`0xB8CE59FC3717ada4C02eaDF9682A9e934F625ebb`). No code on testnet.
pub const USDT0: Address = Address{
    .bytes = .{
        0xb8, 0xce, 0x59, 0xfc, 0x37, 0x17, 0xad, 0xa4, 0xc0, 0x2e,
        0xad, 0xf9, 0x68, 0x2a, 0x9e, 0x93, 0x4f, 0x62, 0x5e, 0xbb,
    },
};

/// USDT0 LayerZero OFT adapter on mainnet, endpoint id 30383 (`0x02ca37966753bDdDf11216B73B16C1dE756A7CF9`).
pub const USDT0_OFT: Address = Address{
    .bytes = .{
        0x02, 0xca, 0x37, 0x96, 0x67, 0x53, 0xbd, 0xdd, 0xf1, 0x12,
        0x16, 0xb7, 0x3b, 0x16, 0xc1, 0xde, 0x75, 0x6a, 0x7c, 0xf9,
    },
};

/// Wrapped XPL on both networks (`0x6100E367285b01F48D07953803A2d8dCA5D19873`).
pub const WXPL: Address = Address{
    .bytes = .{
        0x61, 0x00, 0xe3, 0x67, 0x28, 0x5b, 0x01, 0xf4, 0x8d, 0x07,
        0x95, 0x38, 0x03, 0xa2, 0xd8, 0xdc, 0xa5, 0xd1, 0x98, 0x73,
    },
};

/// Multicall3 on both networks (`0xcA11bde05977b3631167028862bE2a173976CA11`).
pub const MULTICALL3: Address = Address{
    .bytes = .{
        0xca, 0x11, 0xbd, 0xe0, 0x59, 0x77, 0xb3, 0x63, 0x11, 0x67,
        0x02, 0x88, 0x62, 0xbe, 0x2a, 0x17, 0x39, 0x76, 0xca, 0x11,
    },
};

/// Permit2 on both networks (`0x000000000022D473030F116dDEE9F6B43aC78BA3`).
pub const PERMIT2: Address = Address{
    .bytes = .{
        0x00, 0x00, 0x00, 0x00, 0x00, 0x22, 0xd4, 0x73, 0x03, 0x0f,
        0x11, 0x6d, 0xde, 0xe9, 0xf6, 0xb4, 0x3a, 0xc7, 0x8b, 0xa3,
    },
};

/// ERC-4337 EntryPoint v0.7 on both networks (`0x0000000071727De22E5E9d8BAf0edAc6f37da032`).
pub const ENTRY_POINT_V07: Address = Address{
    .bytes = .{
        0x00, 0x00, 0x00, 0x00, 0x71, 0x72, 0x7d, 0xe2, 0x2e, 0x5e,
        0x9d, 0x8b, 0xaf, 0x0e, 0xda, 0xc6, 0xf3, 0x7d, 0xa0, 0x32,
    },
};

/// ERC-4337 EntryPoint v0.8 on both networks (`0x4337084d9e255ff0702461cf8895ce9e3b5ff108`).
pub const ENTRY_POINT_V08: Address = Address{
    .bytes = .{
        0x43, 0x37, 0x08, 0x4d, 0x9e, 0x25, 0x5f, 0xf0, 0x70, 0x24,
        0x61, 0xcf, 0x88, 0x95, 0xce, 0x9e, 0x3b, 0x5f, 0xf1, 0x08,
    },
};

/// EIP-4788 beacon roots contract in genesis (`0x000F3df6D732807Ef1319fB7B8bB8522d0Beac02`).
pub const BEACON_ROOTS: Address = Address{
    .bytes = .{
        0x00, 0x0f, 0x3d, 0xf6, 0xd7, 0x32, 0x80, 0x7e, 0xf1, 0x31,
        0x9f, 0xb7, 0xb8, 0xbb, 0x85, 0x22, 0xd0, 0xbe, 0xac, 0x02,
    },
};

/// EIP-2935 block hash history contract in genesis (`0x0000F90827F1C53a10cb7A02335B175320002935`).
pub const HISTORY_STORAGE: Address = Address{
    .bytes = .{
        0x00, 0x00, 0xf9, 0x08, 0x27, 0xf1, 0xc5, 0x3a, 0x10, 0xcb,
        0x7a, 0x02, 0x33, 0x5b, 0x17, 0x53, 0x20, 0x00, 0x29, 0x35,
    },
};

/// EIP-7002 withdrawal request contract in genesis (`0x00000961Ef480Eb55e80D19ad83579A64c007002`).
pub const WITHDRAWAL_REQUESTS: Address = Address{
    .bytes = .{
        0x00, 0x00, 0x09, 0x61, 0xef, 0x48, 0x0e, 0xb5, 0x5e, 0x80,
        0xd1, 0x9a, 0xd8, 0x35, 0x79, 0xa6, 0x4c, 0x00, 0x70, 0x02,
    },
};

/// EIP-7251 consolidation request contract in genesis (`0x0000BBdDc7CE488642fb579F8B00f3a590007251`).
pub const CONSOLIDATION_REQUESTS: Address = Address{
    .bytes = .{
        0x00, 0x00, 0xbb, 0xdd, 0xc7, 0xce, 0x48, 0x86, 0x42, 0xfb,
        0x57, 0x9f, 0x8b, 0x00, 0xf3, 0xa5, 0x90, 0x00, 0x72, 0x51,
    },
};

/// EIP-6110 deposit contract in genesis (`0x00000000219ab540356cBB839Cbe05303d7705Fa`).
pub const DEPOSIT_CONTRACT: Address = Address{
    .bytes = .{
        0x00, 0x00, 0x00, 0x00, 0x21, 0x9a, 0xb5, 0x40, 0x35, 0x6c,
        0xbb, 0x83, 0x9c, 0xbe, 0x05, 0x30, 0x3d, 0x77, 0x05, 0xfa,
    },
};

/// Mainnet block beneficiary observed on 2026-12-06, a genesis Safe proxy
/// (`0x000000000000000000000000000000000a11b005`).
pub const MAINNET_BENEFICIARY: Address = Address{
    .bytes = .{
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x0a, 0x11, 0xb0, 0x05,
    },
};

/// Testnet block beneficiary observed on 2026-12-06, an EOA (`0x59cb96e3f1ddbc68e37ddd0cc33ad9bc7bdb00c0`).
pub const TESTNET_BENEFICIARY: Address = Address{
    .bytes = .{
        0x59, 0xcb, 0x96, 0xe3, 0xf1, 0xdd, 0xbc, 0x68, 0xe3, 0x7d,
        0xdd, 0x0c, 0xc3, 0x3a, 0xd9, 0xbc, 0x7b, 0xdb, 0x00, 0xc0,
    },
};

/// Block beneficiary that receives priority fees on `chain`. The header value is
/// authoritative; this is the address live blocks carry.
pub fn defaultBeneficiary(chain: PlasmaChain) Address {
    return switch (chain) {
        .mainnet => MAINNET_BENEFICIARY,
        .testnet => TESTNET_BENEFICIARY,
    };
}

/// Canonical USDT0 token on `chain`, or null where none is deployed.
pub fn usdt0(chain: PlasmaChain) ?Address {
    return switch (chain) {
        .mainnet => USDT0,
        .testnet => null,
    };
}

const testing = std.testing;

test "Plasma canonical addresses match published checksummed hex" {
    var buf: [20]u8 = undefined;
    _ = try std.fmt.hexToBytes(&buf, "b8ce59fc3717ada4c02eadf9682a9e934f625ebb");
    try testing.expectEqualSlices(u8, &buf, &USDT0.bytes);
    _ = try std.fmt.hexToBytes(&buf, "6100e367285b01f48d07953803a2d8dca5d19873");
    try testing.expectEqualSlices(u8, &buf, &WXPL.bytes);
    _ = try std.fmt.hexToBytes(&buf, "0000f90827f1c53a10cb7a02335b175320002935");
    try testing.expectEqualSlices(u8, &buf, &HISTORY_STORAGE.bytes);
    try testing.expect(MAINNET_BENEFICIARY.equals(Address.fromU256(0x0a11b005)));
}

test "Plasma per-network beneficiary and USDT0 resolution" {
    try testing.expect(defaultBeneficiary(.mainnet).equals(MAINNET_BENEFICIARY));
    try testing.expect(defaultBeneficiary(.testnet).equals(TESTNET_BENEFICIARY));
    try testing.expect(usdt0(.mainnet).?.equals(USDT0));
    try testing.expect(usdt0(.testnet) == null);
    try testing.expectEqual(@as(u8, 6), USDT0_DECIMALS);
    try testing.expectEqual(@as(u8, 18), XPL_DECIMALS);
}
