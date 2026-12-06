//! HyperEVM precompile configuration by `HlSpecId`.
//!
//! Sources:
//! - nanoreth `src/node/evm/mrb.rs` (`precompile_multiplier`) and `src/node/evm/factory.rs`
//!   (`apply_mrb_precompiles`, `run_mrb_precompile`): from the MRB height (`HlSpecId.V2`) ModExp
//!   switches to the Osaka implementation (EIP-7823 bounds, EIP-7883 price) and seven
//!   precompiles charge a multiple of their Cancun price: ECRECOVER x5; MODEXP, BN254 add,
//!   mul, pairing and BLAKE2F x10; KZG point evaluation x40. "Dividing the gas limit before
//!   the call and multiplying the result after it fails exactly when
//!   `multiplier * cost > gas_limit`."
//! - Live mainnet `eth_call` gas at block 53,151,056: ECRECOVER 15,000, empty MODEXP 5,000,
//!   32-byte MODEXP 40,800, BN254 add 1,500, mul 60,000, empty pairing 450,000.
//! - The KZG point evaluation precompile (`0x0A`) stays active: the chain is Cancun "without
//!   blobs", but `eth_call` to `0x0A` with malformed input fails as a precompile, while the
//!   Prague BLS precompiles (`0x0B`) and `P256VERIFY` (`0x100`) are empty accounts.
//! - Read precompiles `0x800..=0x814` are warm precompile addresses. Without HyperCore data
//!   for a call they burn all gas (nanoreth `run_unrecorded_precompile`); `HyperEvmHost`
//!   answers them from a `CoreState` through the stateful precompile dispatcher.

const std = @import("std");
const primitives = @import("voltaire");
const precompiles = @import("precompiles");
const chain_spec = @import("../chain_spec.zig");
const hardforks = @import("hardforks.zig");
const read_abi = @import("read_abi.zig");

pub const Address = primitives.Address;
pub const HlSpecId = hardforks.HlSpecId;
pub const PrecompileEntry = chain_spec.PrecompileEntry;
pub const RawPrecompileFn = chain_spec.RawPrecompileFn;
pub const PrecompileError = precompiles.PrecompileError;
pub const PrecompileResult = precompiles.PrecompileResult;

pub const ECRECOVER_MULTIPLIER: u64 = 5;
pub const ARITHMETIC_MULTIPLIER: u64 = 10;
pub const KZG_MULTIPLIER: u64 = 40;

/// MRB gas multiplier of the precompile at `address` (1 for unaffected addresses).
pub fn mrbMultiplier(address: Address) u64 {
    if (address.equals(precompiles.ECRECOVER_ADDRESS)) return ECRECOVER_MULTIPLIER;
    if (address.equals(precompiles.POINT_EVALUATION_ADDRESS)) return KZG_MULTIPLIER;
    const scaled = [_]Address{
        precompiles.MODEXP_ADDRESS,
        precompiles.ECADD_ADDRESS,
        precompiles.ECMUL_ADDRESS,
        precompiles.ECPAIRING_ADDRESS,
        precompiles.BLAKE2F_ADDRESS,
    };
    for (scaled) |candidate| {
        if (address.equals(candidate)) return ARITHMETIC_MULTIPLIER;
    }
    return 1;
}

fn modexpOsaka(allocator: std.mem.Allocator, input: []const u8, gas_limit: u64) PrecompileError!PrecompileResult {
    return precompiles.modexp.execute(allocator, input, gas_limit, .OSAKA);
}

fn bnAdd(allocator: std.mem.Allocator, input: []const u8, gas_limit: u64) PrecompileError!PrecompileResult {
    return precompiles.bn254_add.executeAtFork(allocator, input, gas_limit, .CANCUN);
}

fn bnMul(allocator: std.mem.Allocator, input: []const u8, gas_limit: u64) PrecompileError!PrecompileResult {
    return precompiles.bn254_mul.executeAtFork(allocator, input, gas_limit, .CANCUN);
}

fn bnPairing(allocator: std.mem.Allocator, input: []const u8, gas_limit: u64) PrecompileError!PrecompileResult {
    return precompiles.bn254_pairing.executeAtFork(allocator, input, gas_limit, .CANCUN);
}

/// Wrap `inner` so it charges `multiplier` times its price with an exact out-of-gas boundary.
fn Mrb(comptime inner: RawPrecompileFn, comptime multiplier: u64) type {
    return struct {
        pub fn run(
            allocator: std.mem.Allocator,
            input: []const u8,
            gas_limit: u64,
        ) PrecompileError!PrecompileResult {
            const result = try inner(allocator, input, gas_limit / multiplier);
            return .{ .output = result.output, .gas_used = result.gas_used *| multiplier };
        }
    };
}

pub const mrbEcrecover = Mrb(precompiles.ecrecover.execute, ECRECOVER_MULTIPLIER).run;
pub const mrbModexp = Mrb(modexpOsaka, ARITHMETIC_MULTIPLIER).run;
pub const mrbBnAdd = Mrb(bnAdd, ARITHMETIC_MULTIPLIER).run;
pub const mrbBnMul = Mrb(bnMul, ARITHMETIC_MULTIPLIER).run;
pub const mrbBnPairing = Mrb(bnPairing, ARITHMETIC_MULTIPLIER).run;
pub const mrbBlake2f = Mrb(precompiles.blake2f.execute, ARITHMETIC_MULTIPLIER).run;
pub const mrbPointEvaluation = Mrb(precompiles.point_evaluation.execute, KZG_MULTIPLIER).run;

/// A read precompile call with no HyperCore data: fails and consumes all gas.
pub fn unrecordedRead(_: std.mem.Allocator, _: []const u8, _: u64) PrecompileError!PrecompileResult {
    return error.InvalidInput;
}

const MRB_ENTRIES = [_]PrecompileEntry{
    .{ .address = precompiles.ECRECOVER_ADDRESS, .execute = &mrbEcrecover },
    .{ .address = precompiles.MODEXP_ADDRESS, .execute = &mrbModexp },
    .{ .address = precompiles.ECADD_ADDRESS, .execute = &mrbBnAdd },
    .{ .address = precompiles.ECMUL_ADDRESS, .execute = &mrbBnMul },
    .{ .address = precompiles.ECPAIRING_ADDRESS, .execute = &mrbBnPairing },
    .{ .address = precompiles.BLAKE2F_ADDRESS, .execute = &mrbBlake2f },
    .{ .address = precompiles.POINT_EVALUATION_ADDRESS, .execute = &mrbPointEvaluation },
};

const READ_ENTRIES = blk: {
    var out: [read_abi.ADDRESS_COUNT]PrecompileEntry = undefined;
    for (&out, 0..) |*entry, i| {
        entry.* = .{ .address = Address.fromU256(read_abi.FIRST_ADDRESS + i), .execute = &unrecordedRead };
    }
    break :blk out;
};

const V1_ENTRIES = READ_ENTRIES;
const V2_ENTRIES = MRB_ENTRIES ++ READ_ENTRIES;

/// Chain-specific precompile entries for `spec`: MRB repricing (V2) plus the warm read range.
pub fn entries(comptime spec: HlSpecId) []const PrecompileEntry {
    return switch (spec) {
        .V1 => &V1_ENTRIES,
        .V2 => &V2_ENTRIES,
    };
}

const testing = std.testing;

test "HyperEvm precompile entries: read range on V1, MRB repricing plus read range on V2" {
    try testing.expectEqual(@as(usize, 21), entries(.V1).len);
    try testing.expectEqual(@as(usize, 28), entries(.V2).len);
    try testing.expect(entries(.V1)[0].address.equals(Address.fromU256(0x800)));
    try testing.expect(entries(.V2)[27].address.equals(Address.fromU256(0x814)));
    try testing.expectEqual(@as(u64, 5), mrbMultiplier(Address.fromU256(0x01)));
    try testing.expectEqual(@as(u64, 1), mrbMultiplier(Address.fromU256(0x02)));
    try testing.expectEqual(@as(u64, 10), mrbMultiplier(Address.fromU256(0x05)));
    try testing.expectEqual(@as(u64, 10), mrbMultiplier(Address.fromU256(0x06)));
    try testing.expectEqual(@as(u64, 10), mrbMultiplier(Address.fromU256(0x07)));
    try testing.expectEqual(@as(u64, 10), mrbMultiplier(Address.fromU256(0x08)));
    try testing.expectEqual(@as(u64, 10), mrbMultiplier(Address.fromU256(0x09)));
    try testing.expectEqual(@as(u64, 40), mrbMultiplier(Address.fromU256(0x0A)));
    try testing.expectEqual(@as(u64, 1), mrbMultiplier(Address.fromU256(0x800)));
    try testing.expectError(error.InvalidInput, unrecordedRead(testing.allocator, &.{}, 1_000_000));
}

test "HyperEvm MRB ECRECOVER costs 15000 with an exact out-of-gas boundary" {
    // Vector from nanoreth `v2_charges_multiplied_prices_with_an_exact_out_of_gas_boundary`.
    var input: [128]u8 = undefined;
    _ = try std.fmt.hexToBytes(&input, "456e9aea5e197a1f1af7a3e85a3212fa4049a3ba34c2289b4c860fc0b0c64ef3" ++
        "000000000000000000000000000000000000000000000000000000000000001c" ++
        "9242685bf161793cc25603c231bc2f568eb630ea16aa137d2664ac8038825608" ++
        "4f8ae3bd7535248d0bd448298cc2e2071e56992d0774dc340c368ae950852ada");
    const base = try precompiles.ecrecover.execute(testing.allocator, &input, 3_000);
    defer base.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 3_000), base.gas_used);

    const mrb = try mrbEcrecover(testing.allocator, &input, 15_000);
    defer mrb.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 15_000), mrb.gas_used);
    try testing.expectEqualSlices(u8, base.output, mrb.output);
    try testing.expectEqual(@as(usize, 32), mrb.output.len);
    try testing.expectError(error.OutOfGas, mrbEcrecover(testing.allocator, &input, 14_999));
}

test "HyperEvm MRB ModExp is Osaka-priced x10: empty 5000, 32-byte operands 40800" {
    const empty = try mrbModexp(testing.allocator, &.{}, 5_000);
    defer empty.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 5_000), empty.gas_used);
    try testing.expectError(error.OutOfGas, mrbModexp(testing.allocator, &.{}, 4_999));

    // base_len = exp_len = mod_len = 32, base 3, exponent 2^256-1, modulus 2^255+19 (live: 40800).
    var input: [192]u8 = @splat(0);
    input[31] = 32;
    input[63] = 32;
    input[95] = 32;
    input[127] = 3;
    @memset(input[128..160], 0xff);
    input[160] = 0x80;
    input[191] = 19;
    const big = try mrbModexp(testing.allocator, &input, 40_800);
    defer big.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 40_800), big.gas_used);
    try testing.expectEqual(@as(usize, 32), big.output.len);
    try testing.expectError(error.OutOfGas, mrbModexp(testing.allocator, &input, 40_799));
}

test "HyperEvm MRB BN254 and BLAKE2F prices: add 1500, mul 60000, empty pairing 450000" {
    const add = try mrbBnAdd(testing.allocator, &.{}, 1_500);
    defer add.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 1_500), add.gas_used);
    try testing.expectError(error.OutOfGas, mrbBnAdd(testing.allocator, &.{}, 1_499));

    const mul = try mrbBnMul(testing.allocator, &.{}, 60_000);
    defer mul.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 60_000), mul.gas_used);

    const pairing = try mrbBnPairing(testing.allocator, &.{}, 450_000);
    defer pairing.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 450_000), pairing.gas_used);
    try testing.expectError(error.OutOfGas, mrbBnPairing(testing.allocator, &.{}, 449_999));

    // BLAKE2F with 12 rounds (EIP-152 vector 5) costs 12 * 10.
    var blake: [213]u8 = undefined;
    _ = try std.fmt.hexToBytes(&blake, "0000000c48c9bdf267e6096a3ba7ca8485ae67bb2bf894fe72f36e3cf1361d5f" ++
        "3af54fa5d182e6ad7f520e511f6c3e2b8c68059b6bbd41fbabd9831f79217e13" ++
        "19cde05b61626300000000000000000000000000000000000000000000000000" ++
        "0000000000000000000000000000000000000000000000000000000000000000" ++
        "0000000000000000000000000000000000000000000000000000000000000000" ++
        "0000000000000000000000000000000000000000000000000000000000000000" ++
        "000000000300000000000000000000000000000001");
    const hashed = try mrbBlake2f(testing.allocator, &blake, 120);
    defer hashed.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 120), hashed.gas_used);
    try testing.expectEqual(@as(u8, 0xba), hashed.output[0]);
    try testing.expectError(error.OutOfGas, mrbBlake2f(testing.allocator, &blake, 119));
}
