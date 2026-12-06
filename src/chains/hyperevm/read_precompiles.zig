//! HyperCore read precompiles (`0x800..`): strict ABI decoding, encoding, and gas.
//!
//! Sources:
//! - Addresses and struct layouts: `hyperliquid-dev/hyper-evm-lib` `HLConstants.sol` and
//!   `PrecompileLib.sol` (`0x800` position .. `0x810` coreUserExists, `0x813` position2).
//! - Hyperliquid docs, "Interacting with HyperCore": "Precompiles have a gas cost of
//!   `2000 + 65 * (input_len + output_len)`" and "Precompiles called on invalid inputs such as
//!   invalid assets or vault address will return an error and consume all gas passed into the
//!   precompile call frame."
//! - Live `eth_call` gas measurements on mainnet at block 53,151,056 (after the MRB height):
//!   every read precompile charged exactly `1000 + 33 * (input_len + output_len)` for 20
//!   input/output length pairs, including non-word-aligned inputs. `HlSpecId.V1` therefore uses
//!   the documented formula and `HlSpecId.V2` the measured one.
//! - Live behaviour: input shorter than the argument words fails; extra trailing input is
//!   accepted and charged; a word outside its Solidity type (dirty address high bytes, a
//!   `uint32` above `2^32 - 1`) fails; an unknown user yields zero values.
//! - nanoreth `run_unrecorded_precompile`: a call the block did not record burns its gas.

const std = @import("std");
const primitives = @import("voltaire");
const core_state = @import("core_state.zig");
const hardforks = @import("hardforks.zig");

const read_abi = @import("read_abi.zig");

pub const Address = primitives.Address;
pub const CoreState = core_state.CoreState;
pub const HlSpecId = hardforks.HlSpecId;
pub const FIRST_ADDRESS = read_abi.FIRST_ADDRESS;
pub const HIGHEST_ADDRESS = read_abi.HIGHEST_ADDRESS;
pub const ADDRESS_COUNT = read_abi.ADDRESS_COUNT;
pub const ReadPrecompile = read_abi.ReadPrecompile;
pub const Outcome = read_abi.Outcome;
pub const precompileIndex = read_abi.precompileIndex;
pub const gasCost = read_abi.gasCost;

const Call = read_abi.Call;
const Error = read_abi.Error;
const stringWords = read_abi.stringWords;

fn position(c: *Call, comptime PerpInt: type) Error!Outcome {
    const user = try c.arg(Address, 0);
    const perp: u32 = try c.arg(PerpInt, 1);
    if (perp >= c.state.perps.len) return error.Invalid;
    const fallback = core_state.Position{ .leverage = c.state.perps[perp].default_leverage };
    const value = if (c.state.user(user)) |found| found.position(perp) orelse fallback else fallback;
    try c.begin(5);
    c.int(value.szi);
    c.uint(value.entry_ntl);
    c.int(value.isolated_raw_usd);
    c.uint(value.leverage);
    c.uint(@intFromBool(value.is_isolated));
    return c.finish();
}

fn spotBalance(c: *Call) Error!Outcome {
    const user = try c.arg(Address, 0);
    const token = try c.arg(u64, 1);
    if (token >= c.state.tokens.len) return error.Invalid;
    const value = if (c.state.user(user)) |found| found.spotBalance(token) else core_state.SpotBalance{};
    try c.begin(3);
    c.uint(value.total);
    c.uint(value.hold);
    c.uint(value.entry_ntl);
    return c.finish();
}

fn vaultEquity(c: *Call) Error!Outcome {
    const user = try c.arg(Address, 0);
    const vault = try c.arg(Address, 1);
    if (!c.state.isVault(vault)) return error.Invalid;
    const value = if (c.state.user(user)) |found| found.vaultEquity(vault) else core_state.UserVaultEquity{};
    try c.begin(2);
    c.uint(value.equity);
    c.uint(value.locked_until_timestamp);
    return c.finish();
}

fn userScalar(c: *Call, kind: ReadPrecompile) Error!Outcome {
    const found = c.state.user(try c.arg(Address, 0));
    try c.begin(1);
    const value: u64 = switch (kind) {
        .withdrawable => if (found) |user| user.withdrawable else 0,
        else => @intFromBool(found != null),
    };
    c.uint(value);
    return c.finish();
}

fn delegations(c: *Call) Error!Outcome {
    const found = c.state.user(try c.arg(Address, 0));
    const list: []const core_state.Delegation = if (found) |user| user.delegations else &.{};
    try c.begin(2 + 3 * list.len);
    c.uint(32);
    c.uint(list.len);
    for (list) |entry| {
        c.addr(entry.validator);
        c.uint(entry.amount);
        c.uint(entry.locked_until_timestamp);
    }
    return c.finish();
}

fn delegatorSummary(c: *Call) Error!Outcome {
    const found = c.state.user(try c.arg(Address, 0));
    const value = if (found) |user| user.delegator_summary else core_state.DelegatorSummary{};
    try c.begin(4);
    c.uint(value.delegated);
    c.uint(value.undelegated);
    c.uint(value.total_pending_withdrawal);
    c.uint(value.n_pending_withdrawals);
    return c.finish();
}

fn price(c: *Call, kind: ReadPrecompile) Error!Outcome {
    const value: u64 = switch (kind) {
        .spot_px => blk: {
            const spot = try c.arg(u64, 0);
            if (spot >= c.state.spots.len) return error.Invalid;
            break :blk c.state.spots[@intCast(spot)].px;
        },
        else => blk: {
            const perp = try c.arg(u32, 0);
            if (perp >= c.state.perps.len) return error.Invalid;
            const entry = c.state.perps[perp];
            break :blk if (kind == .mark_px) entry.mark_px else entry.oracle_px;
        },
    };
    try c.begin(1);
    c.uint(value);
    return c.finish();
}

fn l1BlockNumber(c: *Call) Error!Outcome {
    try c.begin(1);
    c.uint(c.state.l1_block_number);
    return c.finish();
}

fn perpAssetInfo(c: *Call) Error!Outcome {
    const perp = try c.arg(u32, 0);
    if (perp >= c.state.perps.len) return error.Invalid;
    const info = c.state.perps[perp].info;
    try c.begin(7 + stringWords(info.coin));
    c.uint(32);
    c.uint(160);
    c.uint(info.margin_table_id);
    c.uint(info.sz_decimals);
    c.uint(info.max_leverage);
    c.uint(@intFromBool(info.only_isolated));
    c.string(info.coin);
    return c.finish();
}

fn spotInfo(c: *Call) Error!Outcome {
    const spot = try c.arg(u64, 0);
    if (spot >= c.state.spots.len) return error.Invalid;
    const info = c.state.spots[@intCast(spot)].info;
    try c.begin(5 + stringWords(info.name));
    c.uint(32);
    c.uint(96);
    c.uint(info.tokens[0]);
    c.uint(info.tokens[1]);
    c.string(info.name);
    return c.finish();
}

fn tokenInfo(c: *Call) Error!Outcome {
    const token = try c.arg(u64, 0);
    if (token >= c.state.tokens.len) return error.Invalid;
    const info = c.state.tokens[@intCast(token)].info;
    const name_words = stringWords(info.name);
    try c.begin(11 + name_words + info.spots.len);
    c.uint(32);
    c.uint(256);
    c.uint(256 + 32 + name_words * 32);
    c.uint(info.deployer_trading_fee_share);
    c.addr(info.deployer);
    c.addr(info.evm_contract);
    c.uint(info.sz_decimals);
    c.uint(info.wei_decimals);
    c.int(info.evm_extra_wei_decimals);
    c.string(info.name);
    c.uint(info.spots.len);
    for (info.spots) |spot| c.uint(spot);
    return c.finish();
}

fn tokenSupply(c: *Call) Error!Outcome {
    const token = try c.arg(u64, 0);
    if (token >= c.state.tokens.len) return error.Invalid;
    const supply = c.state.tokens[@intCast(token)].supply;
    try c.begin(7 + 2 * supply.non_circulating_user_balances.len);
    c.uint(32);
    c.uint(supply.max_supply);
    c.uint(supply.total_supply);
    c.uint(supply.circulating_supply);
    c.uint(supply.future_emissions);
    c.uint(160);
    c.uint(supply.non_circulating_user_balances.len);
    for (supply.non_circulating_user_balances) |entry| {
        c.addr(entry.user);
        c.uint(entry.balance);
    }
    return c.finish();
}

fn bestBidOffer(c: *Call) Error!Outcome {
    const value = c.state.bbo(try c.arg(u64, 0)) orelse return error.Invalid;
    try c.begin(2);
    c.uint(value.bid);
    c.uint(value.ask);
    return c.finish();
}

fn accountMarginSummary(c: *Call) Error!Outcome {
    const dex = try c.arg(u32, 0);
    const user = try c.arg(Address, 1);
    if (dex >= c.state.perp_dex_count) return error.Invalid;
    const value = if (c.state.user(user)) |found| found.marginSummary(dex) else core_state.AccountMarginSummary{};
    try c.begin(4);
    c.int(value.account_value);
    c.uint(value.margin_used);
    c.uint(value.ntl_pos);
    c.int(value.raw_usd);
    return c.finish();
}

fn run(kind: ReadPrecompile, c: *Call) Error!Outcome {
    return switch (kind) {
        .position => position(c, u16),
        .position2 => position(c, u32),
        .spot_balance => spotBalance(c),
        .vault_equity => vaultEquity(c),
        .withdrawable, .core_user_exists => userScalar(c, kind),
        .delegations => delegations(c),
        .delegator_summary => delegatorSummary(c),
        .mark_px, .oracle_px, .spot_px => price(c, kind),
        .l1_block_number => l1BlockNumber(c),
        .perp_asset_info => perpAssetInfo(c),
        .spot_info => spotInfo(c),
        .token_info => tokenInfo(c),
        .token_supply => tokenSupply(c),
        .bbo => bestBidOffer(c),
        .account_margin_summary => accountMarginSummary(c),
    };
}

fn replay(
    allocator: std.mem.Allocator,
    recorded: core_state.RecordedResult,
    gas_limit: u64,
) std.mem.Allocator.Error!Outcome {
    switch (recorded) {
        .out_of_gas, .err => return .halt,
        .ok => |ok| {
            if (ok.gas_used > gas_limit) return .halt;
            return .{ .ok = .{ .gas_used = ok.gas_used, .output = try allocator.dupe(u8, ok.bytes) } };
        },
    }
}

/// Execute the read precompile at `precompile` (low 16 address bits, `0x800..=0x814`).
/// A recorded call wins over the modeled state. The caller owns `Outcome.ok.output`.
pub fn execute(
    allocator: std.mem.Allocator,
    state: *const CoreState,
    spec: HlSpecId,
    precompile: u16,
    input: []const u8,
    gas_limit: u64,
) std.mem.Allocator.Error!Outcome {
    if (state.findRecorded(precompile, input, gas_limit)) |recorded| {
        return replay(allocator, recorded, gas_limit);
    }
    const kind = std.enums.fromInt(ReadPrecompile, precompile) orelse return .halt;
    var call = Call{ .allocator = allocator, .state = state, .spec = spec, .input = input, .gas_limit = gas_limit };
    return run(kind, &call) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Invalid, error.OutOfGas => .halt,
    };
}

const testing = std.testing;

fn wordBytes(comptime values: []const u256) [values.len * 32]u8 {
    var out: [values.len * 32]u8 = undefined;
    for (values, 0..) |value, i| std.mem.writeInt(u256, out[i * 32 ..][0..32], value, .big);
    return out;
}

const ALICE = Address.fromU256(0xA11CE);
const TEST_STATE = CoreState{
    .l1_block_number = 0x4a58986e,
    .perps = &.{.{
        .info = .{ .coin = "BTC", .margin_table_id = 56, .sz_decimals = 5, .max_leverage = 40, .only_isolated = false },
        .mark_px = 440_944,
        .oracle_px = 37_540,
        .bbo = .{ .bid = 439_300, .ask = 439_390 },
        .default_leverage = 20,
    }},
    .spots = &.{.{ .info = .{ .name = "PURR/USDC", .tokens = .{ 1, 0 } }, .px = 6_202_500 }},
    .tokens = &.{.{
        .info = .{
            .name = "USDC",
            .evm_contract = Address.fromU256(0x6b9e773128f453f5c2c60935ee2de2cbc5390a24),
            .sz_decimals = 8,
            .wei_decimals = 8,
            .evm_extra_wei_decimals = -2,
        },
        .supply = .{ .non_circulating_user_balances = &.{.{ .user = Address.fromU256(0xdead), .balance = 7 }} },
    }},
    .users = &.{.{
        .address = ALICE,
        .withdrawable = 565_136_441,
        .positions = &.{.{ .perp = 0, .position = .{ .szi = -3, .entry_ntl = 9, .leverage = 5, .is_isolated = true } }},
        .delegations = &.{.{ .validator = Address.fromU256(0x5AFE), .amount = 11, .locked_until_timestamp = 12 }},
    }},
};

test "HyperEvm read precompile scalar results, strict ABI, and trailing input" {
    const input = wordBytes(&.{0});
    const ok = (try execute(testing.allocator, &TEST_STATE, .V2, 0x807, &input, 100_000)).ok;
    defer testing.allocator.free(ok.output);
    try testing.expectEqual(@as(u64, 3_112), ok.gas_used);
    try testing.expectEqualSlices(u8, &wordBytes(&.{37_540}), ok.output);

    // Extra trailing input is accepted and charged (live: oraclePx with 64 input bytes = 4168).
    const long = wordBytes(&.{ 0, 99 });
    const long_ok = (try execute(testing.allocator, &TEST_STATE, .V2, 0x807, &long, 100_000)).ok;
    defer testing.allocator.free(long_ok.output);
    try testing.expectEqual(@as(u64, 4_168), long_ok.gas_used);

    // l1BlockNumber takes no arguments.
    const l1 = (try execute(testing.allocator, &TEST_STATE, .V1, 0x809, &.{}, 4_080)).ok;
    defer testing.allocator.free(l1.output);
    try testing.expectEqual(@as(u64, 4_080), l1.gas_used);
    try testing.expectEqualSlices(u8, &wordBytes(&.{0x4a58986e}), l1.output);

    try testing.expect(try execute(testing.allocator, &TEST_STATE, .V2, 0x807, input[0..31], 100_000) == .halt);
    try testing.expect(try execute(testing.allocator, &TEST_STATE, .V2, 0x807, &input, 3_111) == .halt);
    try testing.expect(try execute(testing.allocator, &TEST_STATE, .V2, 0x807, &wordBytes(&.{1}), 100_000) == .halt);
    const overflow = wordBytes(&.{1 << 32});
    try testing.expect(try execute(testing.allocator, &TEST_STATE, .V2, 0x807, &overflow, 100_000) == .halt);
    const dirty = wordBytes(&.{(1 << 200) | 0xA11CE});
    try testing.expect(try execute(testing.allocator, &TEST_STATE, .V2, 0x810, &dirty, 100_000) == .halt);
    // Live but unmodeled addresses burn their gas unless the block recorded the call.
    try testing.expect(try execute(testing.allocator, &TEST_STATE, .V2, 0x811, &long, 100_000) == .halt);
}

test "HyperEvm read precompile user state: position, withdrawable, existence, delegations" {
    const args = wordBytes(&.{ 0xA11CE, 0 });
    const pos = (try execute(testing.allocator, &TEST_STATE, .V2, 0x800, &args, 100_000)).ok;
    defer testing.allocator.free(pos.output);
    try testing.expectEqual(@as(u64, 8_392), pos.gas_used);
    const minus_three: u256 = std.math.maxInt(u256) - 2;
    try testing.expectEqualSlices(u8, &wordBytes(&.{ minus_three, 9, 0, 5, 1 }), pos.output);

    // Unknown user: zero position at the asset's default leverage (live: 20 for BTC).
    const other = wordBytes(&.{ 0xB0B, 0 });
    const empty = (try execute(testing.allocator, &TEST_STATE, .V2, 0x813, &other, 100_000)).ok;
    defer testing.allocator.free(empty.output);
    try testing.expectEqualSlices(u8, &wordBytes(&.{ 0, 0, 0, 20, 0 }), empty.output);
    const bad_perp = wordBytes(&.{ 0xA11CE, 65_536 });
    try testing.expect(try execute(testing.allocator, &TEST_STATE, .V2, 0x800, &bad_perp, 100_000) == .halt);

    const who = wordBytes(&.{0xA11CE});
    const wd = (try execute(testing.allocator, &TEST_STATE, .V2, 0x803, &who, 100_000)).ok;
    defer testing.allocator.free(wd.output);
    try testing.expectEqualSlices(u8, &wordBytes(&.{565_136_441}), wd.output);
    const exists = (try execute(testing.allocator, &TEST_STATE, .V2, 0x810, &who, 100_000)).ok;
    defer testing.allocator.free(exists.output);
    try testing.expectEqualSlices(u8, &wordBytes(&.{1}), exists.output);
    const missing = (try execute(testing.allocator, &TEST_STATE, .V2, 0x810, other[0..32], 100_000)).ok;
    defer testing.allocator.free(missing.output);
    try testing.expectEqualSlices(u8, &wordBytes(&.{0}), missing.output);

    const del = (try execute(testing.allocator, &TEST_STATE, .V2, 0x804, &who, 100_000)).ok;
    defer testing.allocator.free(del.output);
    try testing.expectEqualSlices(u8, &wordBytes(&.{ 32, 1, 0x5AFE, 11, 12 }), del.output);
    const none = (try execute(testing.allocator, &TEST_STATE, .V2, 0x804, other[0..32], 100_000)).ok;
    defer testing.allocator.free(none.output);
    try testing.expectEqual(@as(u64, 4_168), none.gas_used);
    try testing.expectEqualSlices(u8, &wordBytes(&.{ 32, 0 }), none.output);
}

test "HyperEvm read precompile dynamic structs match live mainnet encodings" {
    // perpAssetInfo(0) on mainnet: 256 bytes, 10504 gas.
    const perp = (try execute(testing.allocator, &TEST_STATE, .V2, 0x80a, &wordBytes(&.{0}), 100_000)).ok;
    defer testing.allocator.free(perp.output);
    try testing.expectEqual(@as(u64, 10_504), perp.gas_used);
    const btc: u256 = 0x425443 << 232;
    try testing.expectEqualSlices(u8, &wordBytes(&.{ 32, 160, 56, 5, 40, 0, 3, btc }), perp.output);

    // spotInfo(0) on mainnet: 192 bytes.
    const spot = (try execute(testing.allocator, &TEST_STATE, .V2, 0x80b, &wordBytes(&.{0}), 100_000)).ok;
    defer testing.allocator.free(spot.output);
    const purr: u256 = 0x505552522f55534443 << 184;
    try testing.expectEqualSlices(u8, &wordBytes(&.{ 32, 96, 1, 0, 9, purr }), spot.output);

    // tokenInfo(0) on mainnet (USDC): name offset 0x100, spots offset 0x140, int8 -2 sign-extended.
    const token = (try execute(testing.allocator, &TEST_STATE, .V2, 0x80c, &wordBytes(&.{0}), 100_000)).ok;
    defer testing.allocator.free(token.output);
    const usdc: u256 = 0x55534443 << 224;
    const minus_two: u256 = std.math.maxInt(u256) - 1;
    try testing.expectEqualSlices(u8, &wordBytes(&.{
        32, 0x100, 0x140,     0, 0,    0x6b9e773128f453f5c2c60935ee2de2cbc5390a24,
        8,  8,     minus_two, 4, usdc, 0,
    }), token.output);

    const supply = (try execute(testing.allocator, &TEST_STATE, .V2, 0x80d, &wordBytes(&.{0}), 100_000)).ok;
    defer testing.allocator.free(supply.output);
    try testing.expectEqualSlices(u8, &wordBytes(&.{ 32, 0, 0, 0, 0, 160, 1, 0xdead, 7 }), supply.output);
}

test "HyperEvm read precompile replays recorded calls before the modeled state" {
    const input = wordBytes(&.{0});
    const bytes = wordBytes(&.{0xFEED});
    const state = CoreState{
        .perps = TEST_STATE.perps,
        .recorded = &.{
            .{ .precompile = 0x807, .input = &input, .gas_limit = 50_000, .result = .{
                .ok = .{ .gas_used = 4_160, .bytes = &bytes },
            } },
            .{ .precompile = 0x812, .input = &input, .gas_limit = 50_000, .result = .err },
            .{ .precompile = 0x806, .input = &input, .gas_limit = 10, .result = .{
                .ok = .{ .gas_used = 11, .bytes = &bytes },
            } },
        },
    };
    const hit = (try execute(testing.allocator, &state, .V2, 0x807, &input, 50_000)).ok;
    defer testing.allocator.free(hit.output);
    try testing.expectEqual(@as(u64, 4_160), hit.gas_used);
    try testing.expectEqualSlices(u8, &bytes, hit.output);

    // A different gas limit misses the record and falls back to the model.
    const miss = (try execute(testing.allocator, &state, .V2, 0x807, &input, 50_001)).ok;
    defer testing.allocator.free(miss.output);
    try testing.expectEqual(@as(u64, 3_112), miss.gas_used);
    try testing.expect(try execute(testing.allocator, &state, .V2, 0x812, &input, 50_000) == .halt);
    try testing.expect(try execute(testing.allocator, &state, .V2, 0x806, &input, 10) == .halt);
}

test "HyperEvm read precompile releases nothing on allocation failure" {
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    const input = wordBytes(&.{0});
    try testing.expectError(error.OutOfMemory, execute(failing.allocator(), &TEST_STATE, .V2, 0x807, &input, 100_000));
}
