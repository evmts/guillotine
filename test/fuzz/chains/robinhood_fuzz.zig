//! Robinhood fee and fork invariants. The poster-cost oracle uses arbitrary-precision integers.
const std = @import("std");
const robinhood = @import("chains").robinhood;
const fuzz_alloc = @import("../fuzz_alloc.zig");

fn read(comptime T: type, input: []const u8, offset: usize) T {
    var bytes: [@sizeOf(T)]u8 = @splat(0);
    if (offset < input.len) {
        const len = @min(input.len - offset, bytes.len);
        @memcpy(bytes[0..len], input[offset..][0..len]);
    }
    return std.mem.readInt(T, &bytes, .little);
}

pub fn fuzzPosterGas(_: void, input: []const u8) !void {
    const length = read(u64, input, 0);
    const unit = read(u256, input, 8);
    const price = read(u256, input, 40);
    const gas = robinhood.fees.posterGas(length, unit, price);
    if (price == 0) return std.testing.expectEqual(@as(u64, 0), gas);

    const Big = std.math.big.int.Managed;
    const allocator = fuzz_alloc.get();
    var units = try Big.initSet(allocator, @min(@as(u128, length) * 16, std.math.maxInt(u64)));
    defer units.deinit();
    var cost = try Big.initSet(allocator, unit);
    defer cost.deinit();
    try cost.mul(&cost, &units);
    var divisor = try Big.initSet(allocator, price);
    defer divisor.deinit();
    var quotient = try Big.init(allocator);
    defer quotient.deinit();
    var remainder = try Big.init(allocator);
    defer remainder.deinit();
    try quotient.divFloor(&remainder, &cost, &divisor);
    const expected: u64 = @intCast(@min(try quotient.toInt(u512), std.math.maxInt(u64)));
    try std.testing.expectEqual(expected, gas);
}

pub fn fuzzFeeCredits(_: void, input: []const u8) !void {
    const gas = read(u64, input, 0);
    const poster = read(u64, input, 8);
    const base = read(u256, input, 16);
    const minimum = read(u256, input, 48);
    const infra = read(u8, input, 80) & 1 == 1;
    const result = robinhood.fees.credits(gas, poster, base, minimum, infra);
    if (poster > gas) return std.testing.expectError(error.InvalidPosterGas, result);
    const total = @as(u512, gas) * base;
    if (total > std.math.maxInt(u256)) return std.testing.expectError(error.FeeOverflow, result);
    const fees = try result;
    try std.testing.expectEqual(total, @as(u512, fees.poster) + fees.infra + fees.network);
    try std.testing.expectEqual(@as(u512, poster) * base, fees.poster);
    const network_price = if (infra) base -| minimum else base;
    try std.testing.expectEqual(@as(u512, gas - poster) * network_price, fees.network);
}

test "fuzz Robinhood Chain poster gas against arbitrary precision division" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzPosterGas), .{
        .corpus = &.{ "", &(@as([72]u8, @splat(0xff))), &(@as([72]u8, @splat(1))) },
    });
}

test "fuzz Robinhood Chain fee credits conserve wei and reject overflow" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzFeeCredits), .{
        .corpus = &.{ "", &(@as([81]u8, @splat(0xff))), &([_]u8{2} ++ @as([15]u8, @splat(0)) ++ .{7}) },
    });
}

pub fn fuzzPricingConstraints(_: void, input: []const u8) !void {
    const pricing = @import("evm").layer2.arbitrum.gas_model;
    const alloc = fuzz_alloc.get();
    const rows = if (input.len > 8) (input.len - 8) / 24 else 0;
    const limits = try alloc.alloc(pricing.GasConstraint, rows);
    defer alloc.free(limits);
    var valid = true;
    for (limits, 0..) |*limit, i| {
        const start = 8 + i * 24;
        limit.* = .{
            .target = read(u64, input, start),
            .window = read(u64, input, start + 8),
            .backlog = read(u64, input, start + 16),
        };
        if (limit.target == 0 or limit.window == 0) valid = false;
    }
    const elapsed = read(u64, input, 0);
    const fee = pricing.constrainedBaseFee(limits, elapsed, 20_000_000);
    if (rows == 0) return std.testing.expectError(error.EmptyGasConstraints, fee);
    if (!valid) return std.testing.expectError(error.InvalidGasConstraint, fee);
    const later = try pricing.constrainedBaseFee(limits, elapsed +| 1, 20_000_000);
    try std.testing.expect(later <= try fee);
    try std.testing.expect(later >= 20_000_000);
    try std.testing.expectEqual(@as(u256, 20_000_000), try pricing.constrainedBaseFee(
        limits,
        std.math.maxInt(u64),
        20_000_000,
    ));
}

test "fuzz Robinhood Chain single-resource gas constraints" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzPricingConstraints), .{
        .corpus = &.{ "", &@as([56]u8, @splat(0)), &@as([56]u8, @splat(0xff)) },
    });
}

pub fn fuzzEnvelope(_: void, input: []const u8) !void {
    const alloc = fuzz_alloc.get();
    const level = read(u8, input, 0) & 15;
    const envelope = input[@min(input.len, 1)..];
    const result = robinhood.fees.signedPosterGas(alloc, envelope, level, 1, 16);
    if (envelope.len == 0) return std.testing.expectError(error.MissingSignedEnvelope, result);
    if (level > 11) return std.testing.expectError(error.InvalidBrotliLevel, result);
    const bytes = try result;
    try std.testing.expect(bytes > 0);
    try std.testing.expect(bytes <= envelope.len + (envelope.len >> 10) * 8 + 64);
    try std.testing.expectEqual(bytes * 16, try robinhood.fees.signedPosterGas(alloc, envelope, level, 1, 1));
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, robinhood.fees.signedPosterGas(
        failing.allocator(),
        envelope,
        level,
        1,
        1,
    ));
}

test "fuzz Robinhood Chain signed-envelope sizing, charging and allocation failure" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzEnvelope), .{
        .corpus = &.{ "", "\x01signed transaction", "\x0brepeated repeated", "\x0finvalid level" },
    });
}

/// Compare the real EVM's ArbSys call against the Nitro identity ABI and storage-open charge.
pub fn fuzzArbSys(_: void, input: []const u8) !void {
    const chains = @import("chains");
    const evm = @import("evm");
    const arb = evm.layer2.arbitrum;
    const host = chains.hosts.robinhood;
    const Vm = chains.evm_profiles.EvmFor(host.messageSpec(.mainnet), .portable);
    const alloc = fuzz_alloc.get();
    var db = evm.Database.init(alloc);
    defer db.deinit();
    const network: robinhood.Network = if (read(u8, input, 0) & 1 == 0) .mainnet else .testnet;
    const number = read(u64, input, 1);
    var id = arb.precompiles_sys.Identity{
        .chain = @backingInt(network),
        .block = number,
        .version = @backingInt(network.versionAt(number)),
    };
    var block = evm.BlockInfo.init();
    block.chain_id = id.chain;
    const caller = @import("voltaire").Address.fromU256(0x1234);
    const gas: u64 = 790 + @as(u64, read(u8, input, 9));
    var vm = try Vm.init(alloc, &db, block, .{ .gas_limit = gas, .coinbase = block.coinbase, .chain_id = id.chain }, 0, caller);
    defer vm.deinit();
    vm.setStatefulPrecompileDispatcher(.{ .context = &id, .execute = struct {
        fn run(ctx: ?*anyopaque, call: evm.StatefulPrecompileCall) !?evm.StatefulPrecompileOutput {
            const ptr: *const arb.precompiles_sys.Identity = @ptrCast(@alignCast(ctx orelse return error.MissingIdentity));
            return host.identityCall(ptr.*, call);
        }
    }.run });
    const index = read(u8, input, 10) % 3;
    const selectors = [_][4]u8{
        arb.precompiles_sys.SEL_ARB_CHAIN_ID, arb.precompiles_sys.SEL_ARB_BLOCK_NUMBER, arb.precompiles_sys.SEL_ARBOS_VERSION,
    };
    var data: [259]u8 = @splat(0);
    data[0..4].* = selectors[index];
    const extra = read(u8, input, 11);
    var result = vm.runInnerWithRoots(.{ .call = .{
        .caller = caller,
        .to = arb.chain_config.ARBSYS_ADDRESS,
        .value = 0,
        .input = data[0 .. 4 + @as(usize, extra)],
        .gas = gas,
    } });
    defer if (result.trace) |*trace| trace.deinit();
    if (vm.host_failure) |err| return err;
    const cost = 803 + 3 * ((@as(u64, extra) + 31) / 32);
    try std.testing.expectEqual(gas >= cost, result.success);
    try std.testing.expectEqual(gas -| cost, result.gas_left);
    try std.testing.expectEqual(@as(usize, 0), db.snapshot_depth());
    if (result.success) {
        const expected = [_]u64{ id.chain, id.block, id.version + 55 };
        try std.testing.expectEqual(@as(usize, 32), result.output.len);
        try std.testing.expectEqual(@as(u256, expected[index]), std.mem.readInt(u256, result.output[0..32], .big));
    } else try std.testing.expectEqual(@as(usize, 0), result.output.len);
}

test "fuzz Robinhood Chain ArbSys ABI and gas on both networks" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzArbSys), .{
        .corpus = &.{ "", &@as([12]u8, @splat(0xff)), &([_]u8{1} ++ @as([8]u8, @splat(0)) ++ .{ 13, 2, 0 }) },
    });
}
