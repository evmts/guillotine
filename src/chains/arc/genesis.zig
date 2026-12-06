//! Arc Mainnet genesis system contracts: runtime bytecode and storage.
//!
//! Extracted verbatim from `circlefin/arc-node` v0.9.0 `assets/mainnet/genesis.json`
//! (Apache-2.0). The USDC ERC-20 interface is Solidity, not a native precompile: a
//! `FiatTokenProxy` at `0x3600...0000` delegates to `NativeFiatTokenV2_2`, which calls
//! the NativeCoinAuthority and NativeCoinControl precompiles. Running the real bytecode
//! is what makes ERC-20 gas and logs match the chain.

const std = @import("std");
const primitives = @import("voltaire");
const system_contracts = @import("system_contracts.zig");

pub const Address = primitives.Address;

pub const SlotValue = struct {
    slot: u256,
    value: u256,
};

/// One genesis `alloc` entry with code. Every such account has nonce 1 and no balance.
pub const GenesisAccount = struct {
    address: Address,
    code: []const u8,
    storage: []const SlotValue = &.{},
};

pub const GENESIS_NONCE: u64 = 1;
pub const GENESIS_TIMESTAMP: u64 = 1_778_544_000;
/// Native total supply at genesis: 10,000 USDC in 18 decimals, the sum of all balances.
pub const TOTAL_SUPPLY: u256 = 10_000 * 1_000_000_000_000_000_000;

pub const USDC_PROXY_CODE = @embedFile("genesis/usdc_proxy.bin");
pub const USDC_IMPL_CODE = @embedFile("genesis/usdc_impl.bin");
pub const PROTOCOL_CONFIG_PROXY_CODE = @embedFile("genesis/protocol_config_proxy.bin");
pub const PROTOCOL_CONFIG_IMPL_CODE = @embedFile("genesis/protocol_config_impl.bin");
/// One-byte code at `0x1800...00`..`0x1800...ff`, so `extcodesize` checks pass.
pub const PRECOMPILE_PLACEHOLDER_CODE = [_]u8{0xef};
pub const PRECOMPILE_PLACEHOLDER_COUNT: u16 = 256;

/// `org.zeppelinos.proxy.implementation` slot of `FiatTokenProxy`.
pub const USDC_IMPLEMENTATION_SLOT: u256 = 0x7050c9e0f4ca769c69bd3a8ef740bc37934f8e2c036e5a723fd8ee048ed3f8c3;
/// `org.zeppelinos.proxy.admin` slot of `FiatTokenProxy`.
pub const USDC_ADMIN_SLOT: u256 = 0x10d6a54a4754c8869d6886b5f5d7fbfa5b4522237ea5c60d11bc4e7a1ff9390b;
/// `FiatTokenV1.decimals` storage slot.
pub const USDC_DECIMALS_SLOT: u256 = 6;
/// ERC-7201 base slot of `ProtocolConfig`: packed `alpha`, `kRate`, `inverseElasticityMultiplier`.
pub const PROTOCOL_CONFIG_BASE_SLOT: u256 = 0x668f09ce856848ead6cb1ddee963f15ef833cea8958030868f867aec84385200;
/// Address blocklisted by the one NativeCoinControl slot set at genesis is not published;
/// only its mapping slot is.
pub const GENESIS_BLOCKLIST_SLOT: u256 = 0xc141df5e4f31a4ad000065d1c11b38075b88c74e6e761baa68cd227ec7b803c6;

const USDC_PROXY_STORAGE = [_]SlotValue{
    .{ .slot = USDC_ADMIN_SLOT, .value = 0x9005e53e3ee2f27999f15e7a52c58f804fc716e0 },
    .{ .slot = USDC_IMPLEMENTATION_SLOT, .value = 0xc6ad664ac6679f4ce74e10e91449c93ec1ae3ca6 },
    .{ .slot = 0x0, .value = 0xf5a5658b55983e2aa037cac7a8431b510e8a97f4 },
    .{ .slot = 0x4, .value = 0x5553444300000000000000000000000000000000000000000000000000000008 },
    .{ .slot = 0x5, .value = 0x5553444300000000000000000000000000000000000000000000000000000008 },
    .{ .slot = USDC_DECIMALS_SLOT, .value = 0x6 },
    .{ .slot = 0x7, .value = 0x5553440000000000000000000000000000000000000000000000000000000006 },
    .{ .slot = 0x8, .value = 0x10000000000000000000000000000000000000000 },
    .{ .slot = 0x12, .value = 0x3 },
};

const PROTOCOL_CONFIG_STORAGE = [_]SlotValue{
    .{
        .slot = 0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103,
        .value = 0xbd3738ab866eff9b0908ef8985d00eeca22da4ef,
    },
    .{
        .slot = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc,
        .value = 0x695d85e3437daa1f8f6de97c5aedf75b82dea80a,
    },
    .{
        .slot = 0x9016d09d72d40fdae2fd8ceac6b6234c7706214fd39c1cd1e609a0528c199300,
        .value = 0xa5fed552f38e11291dd2fc9cb91e2a5f6ae86ed4,
    },
    .{ .slot = 0xf0c57e16840df040f15088dc2f81fe391c3923bec73e23a9662efc9c229c6a00, .value = 0x1 },
    .{
        .slot = 0x958f8fec699b51a1249f513eceda5429078000657f74abd1721bba363087af00,
        .value = 0x41fe044f1f71ff69f46f35f41ec93369a0e94733,
    },
    .{
        .slot = 0x0642d7922329a434cf4fd17a3c95eb692c24fd95f9f94d0b55420a5d895f4a00,
        .value = 0x85c8825829fc649694d569bccc374e8382df2d12,
    },
    .{ .slot = PROTOCOL_CONFIG_BASE_SLOT, .value = 0x138800000000000000c80000000000000014 },
    .{ .slot = PROTOCOL_CONFIG_BASE_SLOT + 1, .value = 0x4a817c800 },
    .{ .slot = PROTOCOL_CONFIG_BASE_SLOT + 2, .value = 0x12309ce54000 },
    .{ .slot = PROTOCOL_CONFIG_BASE_SLOT + 3, .value = 0x1c9c380 },
    .{ .slot = PROTOCOL_CONFIG_BASE_SLOT + 5, .value = 0x1f4138801f403e801f403e801f40bb8 },
};

/// `ProtocolConfig` implementation behind the Mainnet proxy.
pub const PROTOCOL_CONFIG_IMPL: Address = Address.fromU256(0x695d85e3437daa1f8f6de97c5aedf75b82dea80a);

/// Mainnet genesis contracts outside the `0x1800...` placeholder range.
pub const MAINNET_CONTRACTS = [_]GenesisAccount{
    .{ .address = system_contracts.NATIVE_FIAT_TOKEN, .code = USDC_PROXY_CODE, .storage = &USDC_PROXY_STORAGE },
    .{ .address = system_contracts.MAINNET_FIAT_TOKEN_IMPL, .code = USDC_IMPL_CODE },
    .{
        .address = system_contracts.PROTOCOL_CONFIG,
        .code = PROTOCOL_CONFIG_PROXY_CODE,
        .storage = &PROTOCOL_CONFIG_STORAGE,
    },
    .{ .address = PROTOCOL_CONFIG_IMPL, .code = PROTOCOL_CONFIG_IMPL_CODE },
};

/// Mainnet genesis storage of the precompile accounts.
pub const MAINNET_PRECOMPILE_STORAGE = [_]struct { address: Address, entry: SlotValue }{
    .{
        .address = system_contracts.NATIVE_COIN_AUTHORITY,
        .entry = .{ .slot = system_contracts.TOTAL_SUPPLY_SLOT, .value = TOTAL_SUPPLY },
    },
    .{
        .address = system_contracts.NATIVE_COIN_CONTROL,
        .entry = .{ .slot = GENESIS_BLOCKLIST_SLOT, .value = 1 },
    },
};

const testing = std.testing;

fn sha256Hex(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

test "Arc genesis bytecode matches the pinned arc-node v0.9.0 genesis.json" {
    try testing.expectEqual(@as(usize, 1_798), USDC_PROXY_CODE.len);
    try testing.expectEqual(@as(usize, 23_659), USDC_IMPL_CODE.len);
    try testing.expectEqual(@as(usize, 1_494), PROTOCOL_CONFIG_PROXY_CODE.len);
    try testing.expectEqual(@as(usize, 5_030), PROTOCOL_CONFIG_IMPL_CODE.len);
    try testing.expectEqualStrings(
        "d06405421b354a12b2f03fcc8aac4b324f274aed5b8ecc5fd62d8fa119067154",
        &sha256Hex(USDC_PROXY_CODE),
    );
    try testing.expectEqualStrings(
        "e473fcfea30ffc44af1278d3691b1523e30bcd9b620be902796870f32d1a1e99",
        &sha256Hex(USDC_IMPL_CODE),
    );
    try testing.expectEqualStrings(
        "c164d021bc04caa68d71ec7b0dc16407e97a1efcd171d93c4b0976efb79b672e",
        &sha256Hex(PROTOCOL_CONFIG_PROXY_CODE),
    );
    try testing.expectEqualStrings(
        "3615f1e426898b5b5f23f1e8fe199139bde285d764902cccd9fda2087ec85ecb",
        &sha256Hex(PROTOCOL_CONFIG_IMPL_CODE),
    );
    // Deployed code is within EIP-170 and never starts with the EIP-3541 prefix.
    for (MAINNET_CONTRACTS) |contract| {
        try testing.expect(contract.code.len <= 24_576);
        try testing.expect(contract.code[0] != 0xef);
    }
}

test "Arc genesis storage wires the USDC proxy, 6 decimals, fee parameters and supply" {
    const proxy = MAINNET_CONTRACTS[0];
    try testing.expect(proxy.address.equals(system_contracts.NATIVE_FIAT_TOKEN));
    var saw_impl = false;
    var saw_decimals = false;
    for (proxy.storage) |entry| {
        if (entry.slot == USDC_IMPLEMENTATION_SLOT) {
            saw_impl = Address.fromU256(entry.value).equals(system_contracts.MAINNET_FIAT_TOKEN_IMPL);
        }
        if (entry.slot == USDC_DECIMALS_SLOT) saw_decimals = entry.value == 6;
    }
    try testing.expect(saw_impl and saw_decimals);
    try testing.expect(MAINNET_CONTRACTS[1].address.equals(system_contracts.MAINNET_FIAT_TOKEN_IMPL));

    // Packed fee parameters: alpha 20, kRate 200, inverseElasticityMultiplier 5000.
    const packed_params: u256 = PROTOCOL_CONFIG_STORAGE[6].value;
    try testing.expectEqual(@as(u64, 20), @as(u64, @truncate(packed_params)));
    try testing.expectEqual(@as(u64, 200), @as(u64, @truncate(packed_params >> 64)));
    try testing.expectEqual(@as(u64, 5_000), @as(u64, @truncate(packed_params >> 128)));
    try testing.expectEqual(@as(u256, 20_000_000_000), PROTOCOL_CONFIG_STORAGE[7].value);
    try testing.expectEqual(@as(u256, 20_000_000_000_000), PROTOCOL_CONFIG_STORAGE[8].value);
    try testing.expectEqual(@as(u256, 30_000_000), PROTOCOL_CONFIG_STORAGE[9].value);

    try testing.expectEqual(@as(u256, 0x21e19e0c9bab2400000), TOTAL_SUPPLY);
    try testing.expectEqual(TOTAL_SUPPLY, MAINNET_PRECOMPILE_STORAGE[0].entry.value);
    try testing.expect(system_contracts.isArcPrecompileRange(MAINNET_PRECOMPILE_STORAGE[1].address));
    try testing.expectEqual(@as(u8, 0xef), PRECOMPILE_PLACEHOLDER_CODE[0]);
}
