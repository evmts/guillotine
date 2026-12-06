//! SystemAccounting (`0x1800...0002`): ring buffer of per-block gas values.
//!
//! Mirrors `circlefin/arc-node` v0.9.0 `crates/precompiles/src/system_accounting.rs`.
//! The block executor calls `storeGasValues` from `SYSTEM_ADDRESS` at the end of every
//! block; the next block reads the smoothed gas used back with `getGasValues`.

const std = @import("std");
const primitives = @import("voltaire");
const abi = @import("abi.zig");
const eip1559 = @import("eip1559.zig");
const precompile_state = @import("precompile_state.zig");
const system_contracts = @import("system_contracts.zig");

pub const Address = primitives.Address;
pub const Run = precompile_state.Run;
pub const Outcome = precompile_state.Outcome;
pub const GasValues = eip1559.GasValues;

pub const ADDRESS = system_contracts.SYSTEM_ACCOUNTING;
/// `ARC_SYSTEM_CALLER`.
pub const SYSTEM_CALLER = system_contracts.SYSTEM_ADDRESS;

pub const STORE_SELECTOR = abi.selector("storeGasValues(uint64,(uint64,uint64,uint64))");
pub const GET_SELECTOR = abi.selector("getGasValues(uint64)");

const ERR_DECODE = precompile_state.ERR_EXECUTION_REVERTED;

/// Calldata of `storeGasValues(block_number, values)`.
pub fn encodeStore(block_number: u64, values: GasValues) [4 + 4 * 32]u8 {
    var out: [4 + 4 * 32]u8 = undefined;
    out[0..4].* = STORE_SELECTOR;
    const words = [4]u64{ block_number, values.gas_used, values.gas_used_smoothed, values.next_base_fee };
    for (words, 0..) |value, i| std.mem.writeInt(u256, out[4 + i * 32 ..][0..32], value, .big);
    return out;
}

/// Calldata of `getGasValues(block_number)`.
pub fn encodeGet(block_number: u64) [4 + 32]u8 {
    var out: [4 + 32]u8 = undefined;
    out[0..4].* = GET_SELECTOR;
    std.mem.writeInt(u256, out[4..36], block_number, .big);
    return out;
}

/// Decode the three-word return value of `getGasValues`.
pub fn decodeGasValues(output: []const u8) abi.DecodeError!GasValues {
    return .{
        .gas_used = try abi.u64Arg(output, 0),
        .gas_used_smoothed = try abi.u64Arg(output, 1),
        .next_base_fee = try abi.u64Arg(output, 2),
    };
}

fn store(run: *Run, args: []const u8) anyerror!Outcome {
    try run.checkNotStatic();
    const block_number = abi.u64Arg(args, 0) catch return run.earlyRevert(ERR_DECODE);
    const values = GasValues{
        .gas_used = abi.u64Arg(args, 1) catch return run.earlyRevert(ERR_DECODE),
        .gas_used_smoothed = abi.u64Arg(args, 2) catch return run.earlyRevert(ERR_DECODE),
        .next_base_fee = abi.u64Arg(args, 3) catch return run.earlyRevert(ERR_DECODE),
    };
    if (!run.call.caller.equals(SYSTEM_CALLER)) return run.earlyRevert(precompile_state.ERR_INVALID_CALLER);
    try run.checkNotDelegate();
    try run.write(ADDRESS, system_contracts.gasValuesSlot(block_number), values.pack());
    return run.succeedStatic(&abi.TRUE_WORD);
}

fn get(run: *Run, args: []const u8) anyerror!Outcome {
    const block_number = abi.u64Arg(args, 0) catch return run.earlyRevert(ERR_DECODE);
    const word = try run.read(ADDRESS, system_contracts.gasValuesSlot(block_number));
    const values = GasValues.unpack(word);
    return run.succeedWords(&.{ values.gas_used, values.gas_used_smoothed, values.next_base_fee });
}

fn route(run: *Run) anyerror!Outcome {
    const input = run.call.input;
    if (input.len < 4) return run.earlyRevert(precompile_state.ERR_INPUT_TOO_SHORT);
    const selector = input[0..4].*;
    const args = input[4..];
    if (std.mem.eql(u8, &selector, &STORE_SELECTOR)) return store(run, args);
    if (std.mem.eql(u8, &selector, &GET_SELECTOR)) return get(run, args);
    return run.earlyRevert(precompile_state.ERR_INVALID_SELECTOR);
}

/// `run_system_accounting`.
pub fn execute(run: *Run) anyerror!Outcome {
    return precompile_state.finish(run, route(run));
}

const testing = std.testing;
const mock = @import("precompile_mock.zig");

fn runWith(world: *mock.World, caller: Address, input: []const u8, gas: u64) anyerror!Outcome {
    var run = Run{ .state = world.state(), .spec = .ZERO8, .call = .{
        .caller = caller,
        .is_static = false,
        .is_delegate = false,
        .gas_limit = gas,
        .input = input,
    } };
    return execute(&run);
}

test "Arc SystemAccounting stores and returns gas values through the 64-block ring" {
    var world = mock.World{};
    const values = GasValues{ .gas_used = 21_000, .gas_used_smoothed = 4_200, .next_base_fee = 20_000_000_000 };

    const stored = try runWith(&world, SYSTEM_CALLER, &encodeStore(70, values), 100_000);
    try testing.expectEqual(precompile_state.Status.success, stored.status);
    try testing.expectEqualSlices(u8, &abi.TRUE_WORD, stored.output());
    try testing.expectEqual(@as(u64, 2_100 + 20_000), stored.gas_used);
    try testing.expectEqual(values.pack(), world.slot(ADDRESS, system_contracts.gasValuesSlot(70)));

    // Block 70 shares its slot with block 6 (70 % 64).
    const got = try runWith(&world, Address.fromU256(0xBEEF), &encodeGet(6), 100_000);
    try testing.expectEqual(@as(usize, 96), got.output().len);
    try testing.expectEqual(values, try decodeGasValues(got.output()));
    try testing.expectEqual(@as(u64, 100), got.gas_used);

    const empty = try runWith(&world, SYSTEM_CALLER, &encodeGet(7), 100_000);
    try testing.expectEqual(GasValues{ .gas_used = 0, .gas_used_smoothed = 0, .next_base_fee = 0 }, try decodeGasValues(
        empty.output(),
    ));
    try testing.expectError(error.AbiDecodeFailed, decodeGasValues(got.output()[0..95]));
}

test "Arc SystemAccounting only lets the system address store, with strict uint64 decoding" {
    var world = mock.World{};
    const values = GasValues{ .gas_used = 1, .gas_used_smoothed = 2, .next_base_fee = 3 };
    var input = encodeStore(1, values);

    const foreign = try runWith(&world, Address.fromU256(0xBEEF), &input, 100_000);
    try testing.expectEqualSlices(u8, precompile_state.ERR_INVALID_CALLER, foreign.output());
    try testing.expectEqual(@as(u64, 200), foreign.gas_used);

    input[4 + 32] = 1; // gasUsed above 64 bits
    const dirty = try runWith(&world, SYSTEM_CALLER, &input, 100_000);
    try testing.expectEqualSlices(u8, ERR_DECODE, dirty.output());
    const short = try runWith(&world, SYSTEM_CALLER, input[0 .. input.len - 1], 100_000);
    try testing.expectEqualSlices(u8, ERR_DECODE, short.output());
    const unknown = try runWith(&world, SYSTEM_CALLER, &.{ 0, 0, 0, 0 }, 100_000);
    try testing.expectEqualSlices(u8, precompile_state.ERR_INVALID_SELECTOR, unknown.output());
    const tiny = try runWith(&world, SYSTEM_CALLER, &.{0}, 100_000);
    try testing.expectEqualSlices(u8, precompile_state.ERR_INPUT_TOO_SHORT, tiny.output());
    try testing.expectEqual(@as(u256, 0), world.slot(ADDRESS, system_contracts.gasValuesSlot(1)));
}
