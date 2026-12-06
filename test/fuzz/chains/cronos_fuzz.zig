//! Cronos fee-market, native calldata and real execution differential fuzzing.

const std = @import("std");
const evm = @import("evm");
const chains = @import("chains");
const fuzz_alloc = @import("../fuzz_alloc.zig");
const cronos = chains.cronos;
const types = chains.host_common;

pub fn fuzzCronosFees(_: void, input: []const u8) !void {
    if (input.len < 24) return;
    const fee: u128 = std.mem.readInt(u64, input[0..8], .big);
    const used = std.mem.readInt(u32, input[8..12], .big) % 80_000_001;
    const limit = 40_000_000 + std.mem.readInt(u32, input[12..16], .big) % 40_000_001;
    const elasticity = 1 + @as(u32, input[16]) % 8;
    const denominator = 1 + @as(u32, input[17]);
    const target = limit / elasticity;
    const floor: u256 = std.mem.readInt(u32, input[18..22], .big);
    const market: cronos.fee_market.Params = .{
        .base_fee = fee,
        .min_gas_price = floor,
        .elasticity_multiplier = elasticity,
        .base_fee_change_denominator = denominator,
    };
    const delta = if (used >= target) used - target else target - used;
    const change = fee * delta / (@as(u128, target) * denominator);
    const expect: ?u256 = if (used > target)
        fee + @max(change, 1)
    else if (used < target)
        @max(fee - change, floor)
    else
        fee;
    try std.testing.expectEqual(expect, try market.calcBaseFee(1, limit, used));

    const network: cronos.Network = if ((input[22] & 1) == 0) .mainnet else .testnet;
    const schedule = network.schedule();
    const at: u64 = std.mem.readInt(u32, input[0..4], .big) % (schedule.v1_5 + 1);
    try std.testing.expect(schedule.hardforkAt(at +| input[23]).isAtLeast(schedule.hardforkAt(at)));
}

const Outcome = struct {
    success: bool,
    gas: u64,
    balance: u256,
    fees: u256,
    slot: u256,
    output: [32]u8,
};

fn run(comptime profile: chains.EvmProfile, input: []const u8) !Outcome {
    const Keeper = struct {
        fn receive(_: ?*anyopaque, _: chains.hosts.cronos.native.Request) !bool {
            return error.NativeRejected;
        }

        fn execute(_: ?*anyopaque, request: chains.hosts.cronos.native.Request) !chains.hosts.cronos.native.Reply {
            return switch (request.method.output) {
                .protobuf, .string => .{ .bytes = "" },
                .boolean => .{ .boolean = true },
                .uint64 => .{ .uint64 = 0 },
                .uint256 => .{ .uint256 = 0 },
            };
        }
    };
    const allocator = fuzz_alloc.get();
    const sender = types.Address.fromU256(0xa1);
    const target = types.Address.fromU256(0xa2);
    const proposer = types.Address.fromU256(0xa3);
    const price: u256 = 375_000_000_000;
    const initial: u256 = 1_000_000_000_000_000_000;
    const value = input[0];
    var db = evm.Database.init(allocator);
    defer db.deinit();
    try db.set_account(sender.bytes, .{ .balance = initial, .nonce = 0, .code_hash = @splat(0), .storage_root = @splat(0) });
    const hash = try db.set_code(&.{ 0x5f, 0x35, 0x80, 0x5f, 0x55, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 });
    try db.set_account(target.bytes, .{ .balance = 0, .nonce = 1, .code_hash = hash, .storage_root = @splat(0) });
    var instance = try chains.CronosHost(.mainnet, .PRAGUE, profile).init(allocator, &db, .{
        .number = cronos.hardforks.MAINNET.v1_5,
        .timestamp = 0,
        .proposer = proposer,
        .base_fee = price,
    }, .{ .execute = Keeper.execute, .receiver_is_source = Keeper.receive });
    defer instance.deinit();
    const tx: types.Transaction = .{
        .sender = sender,
        .to = switch (input[1] % 3) {
            0 => target,
            1 => chains.hosts.cronos.native.methods.ica,
            else => chains.hosts.cronos.native.methods.bank,
        },
        .gas_limit = 45_000 + @as(u64, input[2]) * 100,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = price + input[3], .max_priority_fee_per_gas = input[3] } },
        .value = value,
        .input = input[4..],
    };
    var receipt = try instance.execute(tx);
    defer receipt.deinit(allocator);
    const balance = (try db.get_account(sender.bytes)).?.balance;
    const fees = (try db.get_account(cronos.fee_market.collector.bytes)).?.balance;
    try std.testing.expectEqual(initial, balance + fees + if (receipt.success) @as(u256, value) else 0);
    try std.testing.expectEqual(receipt.base_fee_paid + receipt.priority_fee_paid, fees);
    try std.testing.expectEqual(@as(usize, 0), db.snapshot_depth());
    var output: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(receipt.output, &output, .{});
    return .{
        .success = receipt.success,
        .gas = receipt.gas_used,
        .balance = balance,
        .fees = fees,
        .slot = try db.get_storage(target.bytes, 0),
        .output = output,
    };
}

pub fn fuzzCronosProfiles(_: void, input: []const u8) !void {
    if (input.len < 4) return;
    // Limit this campaign to bounded calldata; the test runner can generate arbitrary slice lengths.
    const data = input[0..@min(input.len, 128)];
    const portable = try run(.portable, data);
    try std.testing.expectEqualDeep(portable, try run(.optimized, data));
    try std.testing.expectEqualDeep(portable, try run(.jit_aggressive, data));
}

test "Cronos fee market fuzz" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzCronosFees), .{ .corpus = &.{
        &(@as([24]u8, @splat(0xff))),
        &(@as([24]u8, @splat(0))),
    } });
}

test "Cronos profile and native dispatch fuzz" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzCronosProfiles), .{ .corpus = &.{ "abcd012345", &.{ 9, 1, 1, 3, 0 }, &.{ 3, 2, 1, 9 } } });
}
