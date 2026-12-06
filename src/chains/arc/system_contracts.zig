//! Canonical Arc system contract, precompile, and storage-slot constants.
//!
//! Source: `circlefin/arc-node` v0.9.0 `crates/precompiles/src/{helpers,native_coin_authority,
//! native_coin_control,system_accounting}.rs`, `crates/execution-config/src/
//! {native_coin_control,protocol_config}.rs` and `assets/mainnet/genesis.json`.

const std = @import("std");
const primitives = @import("voltaire");
const hardforks = @import("hardforks.zig");

pub const Address = primitives.Address;
pub const ArcChain = hardforks.ArcChain;

/// USDC ERC-20 interface over the native balance: a `FiatTokenProxy` in genesis whose
/// implementation is `NativeFiatTokenV2_2` (6 decimals; native balances have 18).
pub const NATIVE_FIAT_TOKEN: Address = Address.fromU256(0x3600000000000000000000000000000000000000);
/// `ProtocolConfig` proxy: `feeParams()` supplies the fee-market parameters.
pub const PROTOCOL_CONFIG: Address = Address.fromU256(0x3600000000000000000000000000000000000001);
/// `NativeFiatTokenV2_2` implementation behind the Mainnet proxy.
pub const MAINNET_FIAT_TOKEN_IMPL: Address = Address.fromU256(0xC6AD664ac6679F4Ce74e10E91449C93Ec1ae3cA6);
/// `NativeFiatTokenV2_2` implementation behind the Testnet proxy.
pub const TESTNET_FIAT_TOKEN_IMPL: Address = Address.fromU256(0xF44DaEafA093C414441a1fD668Ac4AcC73855e7d);

/// NativeCoinAuthority: mint, burn, and transfer of the native coin; total supply.
pub const NATIVE_COIN_AUTHORITY: Address = Address.fromU256(0x1800000000000000000000000000000000000000);
/// NativeCoinControl: the native-coin blocklist.
pub const NATIVE_COIN_CONTROL: Address = Address.fromU256(0x1800000000000000000000000000000000000001);
/// SystemAccounting: per-block gas values ring buffer written at the end of every block.
pub const SYSTEM_ACCOUNTING: Address = Address.fromU256(0x1800000000000000000000000000000000000002);
/// CallFrom subcall precompile (Zero7+).
pub const CALL_FROM: Address = Address.fromU256(0x1800000000000000000000000000000000000003);
/// SLH-DSA-SHA2-128s signature verification precompile (Zero6+).
pub const PQ_VERIFY: Address = Address.fromU256(0x1800000000000000000000000000000000000004);
/// Ed25519 (ZIP-215) signature verification precompile (Zero9+).
pub const ED25519_VERIFY: Address = Address.fromU256(0x1800000000000000000000000000000000000006);

/// `revm::handler::SYSTEM_ADDRESS`: emitter of native `Transfer` logs and caller of
/// `SystemAccounting.storeGasValues`.
pub const SYSTEM_ADDRESS: Address = Address.fromU256(0xfffffffffffffffffffffffffffffffffffffffe);
/// EIP-2935 history contract; the only Ethereum system call Arc makes per block.
pub const HISTORY_STORAGE: Address = Address.fromU256(0x0000F90827F1C53a10cb7A02335B175320002935);

/// Genesis header `coinbase`. Live blocks carry the proposing validator's fee recipient.
pub const MAINNET_GENESIS_COINBASE: Address = Address.fromU256(0x3141592653589793238462643383279502884197);
pub const TESTNET_GENESIS_COINBASE: Address = Address.fromU256(0xa693CC18Aa09d33dD388013B7A02E5Ff863b8760);

/// Storage slot of the native total supply (18 decimals) in NativeCoinAuthority.
pub const TOTAL_SUPPLY_SLOT: u256 = 2;
/// Mapping base slot of the blocklist in NativeCoinControl.
pub const BLOCKLIST_MAPPING_SLOT: u256 = 2;
/// Mapping base slot of the gas values ring buffer in SystemAccounting.
pub const GAS_VALUES_MAPPING_SLOT: u256 = 1;
pub const GAS_VALUES_RING_BUFFER_SIZE: u64 = 64;

/// `Transfer(address,address,uint256)` topic of native and ERC-20 transfer logs.
pub const TRANSFER_TOPIC: u256 = 0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef;
/// `Blocklisted(address)` topic emitted by NativeCoinControl.
pub const BLOCKLISTED_TOPIC: u256 = 0x917c251bb231c4b997a420bebe47edad5c20e70715da16c38e9b2e172e44ab92;
/// `UnBlocklisted(address)` topic emitted by NativeCoinControl.
pub const UNBLOCKLISTED_TOPIC: u256 = 0xbc3fe0fc667d12a7a22748747f024a7d971127ffc48f6622675d3e97a2591a51;

fn mappingSlot(key: u256, base: u256) u256 {
    var preimage: [64]u8 = undefined;
    std.mem.writeInt(u256, preimage[0..32], key, .big);
    std.mem.writeInt(u256, preimage[32..64], base, .big);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(&preimage, &digest, .{});
    return std.mem.readInt(u256, &digest, .big);
}

/// `compute_is_blocklisted_storage_slot`: `keccak256(pad32(account) ++ pad32(2))`.
/// Any nonzero value at the slot means `account` is blocklisted.
pub fn blocklistSlot(account: Address) u256 {
    return mappingSlot(account.toU256(), BLOCKLIST_MAPPING_SLOT);
}

/// `compute_gas_values_storage_slot`: `keccak256(pad32(block_number % 64) ++ pad32(1))`.
pub fn gasValuesSlot(block_number: u64) u256 {
    return mappingSlot(block_number % GAS_VALUES_RING_BUFFER_SIZE, GAS_VALUES_MAPPING_SLOT);
}

/// True for an address in the `0x1800...00`..`0x1800...ff` range, which genesis seeds
/// with one byte of placeholder code so Solidity `extcodesize` checks pass.
pub fn isArcPrecompileRange(address: Address) bool {
    const base = NATIVE_COIN_AUTHORITY.toU256();
    const value = address.toU256();
    return value >= base and value <= base + 0xff;
}

/// CREATE address `keccak256(rlp([sender, nonce]))[12..]`, computed without allocating.
/// The transaction-level blocklist check reads it for value-bearing creations (Zero9).
pub fn createAddress(sender: Address, nonce: u64) Address {
    var nonce_bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &nonce_bytes, nonce, .big);
    const nonce_len: usize = 8 - @clz(nonce) / 8;
    // rlp: list prefix, 0x94 ++ sender, then the nonce as a scalar.
    var encoded: [1 + 21 + 9]u8 = undefined;
    encoded[1] = 0x94;
    @memcpy(encoded[2..22], &sender.bytes);
    var len: usize = 22;
    if (nonce == 0) {
        encoded[len] = 0x80;
        len += 1;
    } else if (nonce < 0x80) {
        encoded[len] = @intCast(nonce);
        len += 1;
    } else {
        encoded[len] = 0x80 + @as(u8, @intCast(nonce_len));
        @memcpy(encoded[len + 1 ..][0..nonce_len], nonce_bytes[8 - nonce_len ..]);
        len += 1 + nonce_len;
    }
    encoded[0] = 0xc0 + @as(u8, @intCast(len - 1));
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(encoded[0..len], &digest, .{});
    return .{ .bytes = digest[12..32].* };
}

pub fn fiatTokenImpl(chain: ArcChain) Address {
    return switch (chain) {
        .mainnet => MAINNET_FIAT_TOKEN_IMPL,
        .testnet => TESTNET_FIAT_TOKEN_IMPL,
    };
}

pub fn genesisCoinbase(chain: ArcChain) Address {
    return switch (chain) {
        .mainnet => MAINNET_GENESIS_COINBASE,
        .testnet => TESTNET_GENESIS_COINBASE,
    };
}

const testing = std.testing;

test "Arc system addresses match arc-node v0.9.0" {
    try testing.expectEqual(@as(u8, 0x36), NATIVE_FIAT_TOKEN.bytes[0]);
    try testing.expectEqual(@as(u8, 0x00), NATIVE_FIAT_TOKEN.bytes[19]);
    try testing.expectEqual(@as(u8, 0x01), PROTOCOL_CONFIG.bytes[19]);
    try testing.expectEqual(@as(u8, 0x18), NATIVE_COIN_AUTHORITY.bytes[0]);
    try testing.expectEqual(@as(u8, 0x06), ED25519_VERIFY.bytes[19]);
    try testing.expectEqual(@as(u8, 0xfe), SYSTEM_ADDRESS.bytes[19]);
    try testing.expectEqual(@as(u8, 0xff), SYSTEM_ADDRESS.bytes[0]);
    try testing.expect(isArcPrecompileRange(NATIVE_COIN_AUTHORITY));
    try testing.expect(isArcPrecompileRange(Address.fromU256(NATIVE_COIN_AUTHORITY.toU256() + 0xff)));
    try testing.expect(!isArcPrecompileRange(Address.fromU256(NATIVE_COIN_AUTHORITY.toU256() + 0x100)));
    try testing.expect(!isArcPrecompileRange(NATIVE_FIAT_TOKEN));
    try testing.expect(fiatTokenImpl(.mainnet).equals(MAINNET_FIAT_TOKEN_IMPL));
    try testing.expect(genesisCoinbase(.testnet).equals(TESTNET_GENESIS_COINBASE));
}

test "Arc blocklist and gas-values slots are Solidity mapping slots" {
    // keccak256(pad32(0) ++ pad32(2)): the well-known slot of `mapping[0]` at base slot 2.
    try testing.expectEqual(
        @as(u256, 0xac33ff75c19e70fe83507db0d683fd3465c996598dc972688b7ace676c89077b),
        blocklistSlot(primitives.ZERO_ADDRESS),
    );
    // keccak256(pad32(0) ++ pad32(1)): `mapping[0]` at base slot 1.
    try testing.expectEqual(
        @as(u256, 0xa6eef7e35abe7026729641147f7915573c7e97b47efa546f5f6e3230263bcb49),
        gasValuesSlot(0),
    );
    try testing.expectEqual(gasValuesSlot(0), gasValuesSlot(64));
    try testing.expect(gasValuesSlot(1) != gasValuesSlot(2));
    try testing.expect(blocklistSlot(NATIVE_FIAT_TOKEN) != blocklistSlot(PROTOCOL_CONFIG));
}

test "Arc createAddress matches the RLP CREATE address rule" {
    const sender = Address.fromU256(0x6ac7ea33f8831ea9dcc53393aaa88b25a785dbf0);
    try testing.expect(createAddress(sender, 0).equals(Address.fromU256(0xcd234a471b72ba2f1ccf0a70fcaba648a5eecd8d)));
    try testing.expect(createAddress(sender, 1).equals(Address.fromU256(0x343c43a37d37dff08ae8c4a11544c718abb4fcf8)));
    try testing.expect(createAddress(sender, 2).equals(Address.fromU256(0xf778b86fa74e846c4f0a1fbd1335fe81c00a0c91)));
    // Multi-byte nonces must agree with the allocating reference implementation.
    for ([_]u64{ 0x7f, 0x80, 0xff, 0x100, 0xdead_beef, std.math.maxInt(u64) }) |nonce| {
        const expected = try primitives.Address.getContractAddress(testing.allocator, sender, nonce);
        try testing.expect(createAddress(sender, nonce).equals(expected));
    }
}
