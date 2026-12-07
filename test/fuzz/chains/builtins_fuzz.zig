//! Ethereum Osaka execution, Base Denim fees and Arbitrum One Callisto accounting.
const std = @import("std");
const chains = @import("chains");
const evm = @import("evm");
const fuzz_alloc = @import("../fuzz_alloc.zig");

const host = chains.host_common;
const addr = host.Address.fromU256;
const base = evm.layer2.base;
const arb = evm.layer2.arbitrum;
const testing = std.testing;

fn prefix(input: []const u8) u64 {
    var bytes: [8]u8 = @splat(0);
    const len = @min(bytes.len, input.len);
    @memcpy(bytes[0..len], input[0..len]);
    return std.mem.readInt(u64, &bytes, .little);
}

fn clz(comptime profile: chains.EvmProfile, input: []const u8) !u64 {
    const allocator = fuzz_alloc.get();
    var db = evm.Database.init(allocator);
    defer db.deinit();
    const sender = addr(0xa11ce);
    const contract = addr(0xc0de);
    const coinbase = addr(0xfee);
    const balance: u256 = 1_000_000_000_000;
    try db.set_balance(sender.bytes, balance);

    // Return CLZ(CALLDATALOAD(0)).
    const code = [_]u8{ 0x5f, 0x35, 0x1e, 0x5f, 0x52, 0x60, 32, 0x5f, 0xf3 };
    try db.set_account(contract.bytes, .{
        .balance = 0,
        .nonce = 1,
        .code_hash = try db.set_code(&code),
        .storage_root = @splat(0),
    });

    const spec = chains.registry.ETHEREUM_SPEC;
    var chain = try host.ChainHost(spec, profile).init(allocator, &db, .{
        .chain_id = spec.chain_id,
        .number = 24_000_000,
        .timestamp = 1_765_000_000,
        .gas_limit = spec.block_gas_limit,
        .coinbase = coinbase,
        .base_fee = 10,
    });
    defer chain.deinit();

    var bytes: [32]u8 = @splat(0);
    const len = @min(bytes.len, input.len);
    @memcpy(bytes[0..len], input[0..len]);
    var receipt = try chain.execute(.{
        .sender = sender,
        .to = contract,
        .gas_limit = 50_000,
        .input = &bytes,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = 20, .max_priority_fee_per_gas = 3 } },
    });
    defer receipt.deinit(allocator);
    try testing.expect(receipt.success);
    try testing.expectEqual(@as(usize, 32), receipt.output.len);
    try testing.expectEqual(
        @as(u256, @clz(std.mem.readInt(u256, &bytes, .big))),
        std.mem.readInt(u256, receipt.output[0..32], .big),
    );
    try testing.expectEqual(balance - @as(u256, receipt.gas_used) * 13, try db.get_balance(sender.bytes));
    try testing.expectEqual(@as(u256, receipt.gas_used) * 3, try db.get_balance(coinbase.bytes));
    return receipt.gas_used;
}

pub fn ethereumProfiles(_: void, input: []const u8) anyerror!void {
    const gas = try clz(.portable, input);
    try testing.expectEqual(gas, try clz(.optimized, input));
    try testing.expectEqual(gas, try clz(.jit_aggressive, input));
}

pub fn baseFees(_: void, input: []const u8) anyerror!void {
    const n = prefix(input);
    var info = base.fees.L1BlockInfo.empty();
    info.l1_base_fee = 1 + (n >> 32);
    info.l1_base_fee_scalar = 1_368;
    info.l1_blob_base_fee = 2_000_000_000;
    info.l1_blob_base_fee_scalar = 810_949;
    info.operator_fee_scalar = n % 1_000_000;
    info.operator_fee_constant = n % 10_000;
    var envelope: [128]u8 = undefined;
    envelope[0] = 2;
    const len: usize = @min(input.len, envelope.len - 1);
    @memcpy(envelope[1..][0..len], input[0..len]);
    const wire = envelope[0 .. len + 1];
    const used = 21_000 + n % 100_000;
    const limit = used + (n >> 16) % 100_000;
    const price = 1_500_000;
    const value = n >> 48;
    const before = try base.fees.upfrontCost(&info, .DENIM, wire, limit, price, value);
    const after = try base.fees.settle(&info, .DENIM, wire, limit, used, 1_000_000, price);
    try testing.expectEqual(before, after.total() + value);
    try testing.expect(after.l1_fee_vault > 0);
    try testing.expectEqual(@as(u256, used) * 1_000_000, after.base_fee_vault);
    try testing.expectEqual(@as(u256, used) * 500_000, after.sequencer_fee_vault);
}

pub fn arbitrumFees(_: void, input: []const u8) anyerror!void {
    const allocator = fuzz_alloc.get();
    const model = arb.gas_model;
    const n = prefix(input);
    const price = 100_000_000;
    const l1_price = 1 + n % 1_000_000_000;
    const wire = input[0..@min(input.len, 256)];
    const units = try model.posterDataUnits(allocator, wire, 0);
    const fee = @as(u256, units) * l1_price;
    const poster = model.l1PosterGas(fee, price);
    const used = 21_000 + (n >> 16) % 100_000;
    const limit = used + poster + (n >> 32) % 100_000;
    const refund = (n >> 48) % used;
    const after = try model.settle(limit, poster, used, refund, price, price);
    try testing.expectEqual(used - @min(refund, used / 5), after.l2_execution_gas);
    try testing.expectEqual(after.l2_execution_gas + poster, after.total_gas_used);
    try testing.expectEqual(@as(u256, poster) * price, after.l1_poster_fee);
    try testing.expectEqual(@as(u256, limit) * price, after.caller_refund + after.l1_poster_fee + after.l2_base_fee_paid);
}

pub fn arbitrumViews(_: void, input: []const u8) anyerror!void {
    const allocator = fuzz_alloc.get();
    const n = prefix(input);
    var state = arb.ArbOsState.init(allocator, arb.ArbitrumConfig.ARBITRUM_ONE);
    defer state.deinit();
    state.l2_block_number = n;
    state.current_tx_l1_gas_fees = @as(u256, n) * 100_000_000;
    var context = arb.PrecompileContext{
        .arbos = &state,
        .host = .{
            .get_balance = struct {
                fn call(_: ?*anyopaque, _: host.Address) anyerror!u256 {
                    return error.UnexpectedBalanceRead;
                }
            }.call,
            .get_code = struct {
                fn call(_: ?*anyopaque, _: std.mem.Allocator, _: host.Address) anyerror![]u8 {
                    return error.UnexpectedCodeRead;
                }
            }.call,
            .emit_log = struct {
                fn call(_: ?*anyopaque, _: host.Address, _: []const u256, _: []const u8) anyerror!void {
                    return error.UnexpectedLog;
                }
            }.call,
            .burn_balance = unexpectedBalanceChange,
            .credit_balance = unexpectedBalanceChange,
        },
    };
    const calls = [_]struct { address: host.Address, selector: [4]u8, value: u256, cost: u64 }{
        .{
            .address = addr(0x64),
            .selector = arb.abi.selector("arbBlockNumber()"),
            .value = n,
            .cost = 803,
        },
        .{
            .address = addr(0x6c),
            .selector = arb.abi.selector("getCurrentTxL1GasFees()"),
            .value = state.current_tx_l1_gas_fees,
            .cost = 100,
        },
    };
    for (calls) |call| {
        const limit = n % 920;
        const result = try arb.precompiles.execute(call.address, &context, allocator, &call.selector, limit);
        defer if (result.output.len != 0) allocator.free(result.output);
        try testing.expectEqual(limit >= call.cost, result.success);
        if (result.success) {
            try testing.expectEqual(call.cost, result.gas_used);
            try testing.expectEqual(@as(usize, 32), result.output.len);
            try testing.expectEqual(call.value, std.mem.readInt(u256, result.output[0..32], .big));
        } else {
            try testing.expectEqual(limit, result.gas_used);
            try testing.expectEqual(@as(usize, 0), result.output.len);
        }
    }
}

fn unexpectedBalanceChange(_: ?*anyopaque, _: host.Address, _: u256) anyerror!void {
    return error.UnexpectedBalanceChange;
}

test "fuzz builtins Ethereum Osaka CLZ and fee parity" {
    try testing.fuzz({}, fuzz_alloc.bytes(ethereumProfiles), .{ .corpus = &.{ "", "\x01", "\x80", "\xff" } });
}

test "fuzz builtins Base Denim DA and operator fee conservation" {
    try testing.fuzz({}, fuzz_alloc.bytes(baseFees), .{ .corpus = &.{ "", "\x01\x02\x03\x04", &@as([128]u8, @splat(0xff)) } });
}

test "fuzz builtins Arbitrum Callisto nonrefundable poster gas" {
    try testing.fuzz({}, fuzz_alloc.bytes(arbitrumFees), .{ .corpus = &.{ "", "\x03", &@as([64]u8, @splat(0xff)) } });
}

test "fuzz builtins Arbitrum ArbSys and ArbGasInfo views" {
    try testing.fuzz({}, fuzz_alloc.bytes(arbitrumViews), .{ .corpus = &.{ "", "\x63", "\x64", &@as([8]u8, @splat(0xff)) } });
}
