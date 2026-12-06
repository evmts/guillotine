//! NativeCoinControl (`0x1800...0001`): the native-coin blocklist.
//!
//! Mirrors `circlefin/arc-node` v0.9.0 `crates/precompiles/src/native_coin_control.rs`.
//! Only the USDC token contract (`0x3600...0000`) may change the list; anyone may read
//! it. A blocklisted account cannot send a transaction, send or receive native value,
//! or be a party to a NativeCoinAuthority movement.

const std = @import("std");
const primitives = @import("voltaire");
const abi = @import("abi.zig");
const precompile_state = @import("precompile_state.zig");
const system_contracts = @import("system_contracts.zig");

pub const Address = primitives.Address;
pub const Run = precompile_state.Run;
pub const Outcome = precompile_state.Outcome;

pub const ADDRESS = system_contracts.NATIVE_COIN_CONTROL;
pub const ALLOWED_CALLER = system_contracts.NATIVE_FIAT_TOKEN;

pub const BLOCKLIST_SELECTOR = abi.selector("blocklist(address)");
pub const IS_BLOCKLISTED_SELECTOR = abi.selector("isBlocklisted(address)");
pub const UNBLOCKLIST_SELECTOR = abi.selector("unBlocklist(address)");

pub const BLOCKLISTED_STATUS: u256 = 1;
pub const UNBLOCKLISTED_STATUS: u256 = 0;
/// `IS_BLOCKLISTED_GAS_COST`: gas that must be available before the read.
pub const IS_BLOCKLISTED_GAS: u64 = precompile_state.SLOAD_GAS;
/// `BLOCKLIST_GAS_COST - PRECOMPILE_SLOAD_GAS_COST`: gas that must be available before a
/// list change (one SSTORE reset plus a two-topic log).
pub const CHANGE_FLOOR_GAS: u64 = precompile_state.SSTORE_GAS + precompile_state.logGas(2, 0);

pub const ERR_CANNOT_BLOCKLIST = abi.revertData("Not enabled for blocklisting");
pub const ERR_CANNOT_UNBLOCKLIST = abi.revertData("Not enabled for unblocklisting");

const ERR_DECODE = precompile_state.ERR_EXECUTION_REVERTED;

const Change = struct {
    status: u256,
    topic: u256,
    not_allowed: []const u8,
};

const BLOCK = Change{
    .status = BLOCKLISTED_STATUS,
    .topic = system_contracts.BLOCKLISTED_TOPIC,
    .not_allowed = ERR_CANNOT_BLOCKLIST,
};
const UNBLOCK = Change{
    .status = UNBLOCKLISTED_STATUS,
    .topic = system_contracts.UNBLOCKLISTED_TOPIC,
    .not_allowed = ERR_CANNOT_UNBLOCKLIST,
};

/// `blocklistCall` and `unBlocklistCall`. Zero8 moved the delegatecall check ahead of
/// the gas-floor check.
fn change(run: *Run, args: []const u8, what: Change) anyerror!Outcome {
    try run.checkNotStatic();
    const account = abi.addressArg(args, 0) catch return run.earlyRevert(ERR_DECODE);
    if (!run.call.caller.equals(ALLOWED_CALLER)) return run.earlyRevert(what.not_allowed);
    const delegate_first = run.spec.delegatecallPaysPenalty();
    if (delegate_first) try run.checkNotDelegate();
    try run.requireGas(CHANGE_FLOOR_GAS);
    if (!delegate_first) try run.checkNotDelegate();

    try run.write(ADDRESS, system_contracts.blocklistSlot(account), what.status);
    try run.emit(ADDRESS, &.{ what.topic, account.toU256() }, &.{});
    return run.succeedStatic(&abi.TRUE_WORD);
}

fn isBlocklisted(run: *Run, args: []const u8) anyerror!Outcome {
    const account = abi.addressArg(args, 0) catch return run.earlyRevert(ERR_DECODE);
    try run.requireGas(IS_BLOCKLISTED_GAS);
    const status = try run.read(ADDRESS, system_contracts.blocklistSlot(account));
    return run.succeedWords(&.{@intFromBool(status != UNBLOCKLISTED_STATUS)});
}

fn route(run: *Run) anyerror!Outcome {
    const input = run.call.input;
    if (input.len < 4) return run.earlyRevert(precompile_state.ERR_INPUT_TOO_SHORT);
    const selector = input[0..4].*;
    const args = input[4..];
    if (std.mem.eql(u8, &selector, &BLOCKLIST_SELECTOR)) return change(run, args, BLOCK);
    if (std.mem.eql(u8, &selector, &IS_BLOCKLISTED_SELECTOR)) return isBlocklisted(run, args);
    if (std.mem.eql(u8, &selector, &UNBLOCKLIST_SELECTOR)) return change(run, args, UNBLOCK);
    return run.earlyRevert(precompile_state.ERR_INVALID_SELECTOR);
}

/// `run_native_coin_control`.
pub fn execute(run: *Run) anyerror!Outcome {
    return precompile_state.finish(run, route(run));
}

const testing = std.testing;
const mock = @import("precompile_mock.zig");

const MALLORY = Address.fromU256(0xBAD);

fn calldata(comptime selector: [4]u8, account: Address, buffer: *[36]u8) []const u8 {
    buffer[0..4].* = selector;
    std.mem.writeInt(u256, buffer[4..36], account.toU256(), .big);
    return buffer;
}

fn runWith(world: *mock.World, spec: precompile_state.ArcSpecId, info: precompile_state.CallInfo) anyerror!Outcome {
    var run = Run{ .state = world.state(), .spec = spec, .call = info };
    return execute(&run);
}

fn callInfo(caller: Address, input: []const u8, gas: u64) precompile_state.CallInfo {
    return .{ .caller = caller, .is_static = false, .is_delegate = false, .gas_limit = gas, .input = input };
}

test "Arc NativeCoinControl blocklist round trip with events and gas" {
    var world = mock.World{};
    var buffer: [36]u8 = undefined;
    const slot = system_contracts.blocklistSlot(MALLORY);

    const block_input = calldata(BLOCKLIST_SELECTOR, MALLORY, &buffer);
    const blocked = try runWith(&world, .ZERO8, callInfo(ALLOWED_CALLER, block_input, 100_000));
    try testing.expectEqual(precompile_state.Status.success, blocked.status);
    // cold slot 2100 + SSTORE set 20000 + two-topic log 1125.
    try testing.expectEqual(@as(u64, 2_100 + 20_000 + 1_125), blocked.gas_used);
    try testing.expectEqual(@as(u256, 1), world.slot(ADDRESS, slot));
    const log = world.lastLog().?;
    try testing.expect(log.address.equals(ADDRESS));
    try testing.expectEqual(system_contracts.BLOCKLISTED_TOPIC, log.topics[0]);
    try testing.expectEqual(MALLORY.toU256(), log.topics[1]);
    try testing.expectEqual(@as(usize, 0), log.data_len);

    var query: [36]u8 = undefined;
    const query_input = calldata(IS_BLOCKLISTED_SELECTOR, MALLORY, &query);
    const listed = try runWith(&world, .ZERO8, callInfo(MALLORY, query_input, 2_100));
    try testing.expectEqual(@as(u8, 1), listed.output()[31]);
    try testing.expectEqual(@as(u64, 100), listed.gas_used);
    const starved = try runWith(&world, .ZERO8, callInfo(MALLORY, query_input, 2_099));
    try testing.expectEqual(precompile_state.Status.halt, starved.status);

    world.nextTransaction();
    const unblock_input = calldata(UNBLOCKLIST_SELECTOR, MALLORY, &buffer);
    const unblocked = try runWith(&world, .ZERO8, callInfo(ALLOWED_CALLER, unblock_input, 100_000));
    try testing.expectEqual(@as(u64, 2_100 + 2_900 + 1_125), unblocked.gas_used);
    try testing.expectEqual(@as(u256, 0), world.slot(ADDRESS, slot));
    try testing.expectEqual(system_contracts.UNBLOCKLISTED_TOPIC, world.lastLog().?.topics[0]);
    const cleared = try runWith(&world, .ZERO8, callInfo(MALLORY, query_input, 2_100));
    try testing.expectEqual(@as(u8, 0), cleared.output()[31]);

    // Any nonzero storage value reads as blocklisted.
    world.setSlot(ADDRESS, slot, 7);
    const odd = try runWith(&world, .ZERO8, callInfo(MALLORY, query_input, 2_100));
    try testing.expectEqual(@as(u8, 1), odd.output()[31]);
}

test "Arc NativeCoinControl guards: caller, gas floor, and the Zero8 delegatecall order" {
    var world = mock.World{};
    var buffer: [36]u8 = undefined;
    const input = calldata(BLOCKLIST_SELECTOR, MALLORY, &buffer);

    const foreign = try runWith(&world, .ZERO8, callInfo(MALLORY, input, 100_000));
    try testing.expectEqualSlices(u8, ERR_CANNOT_BLOCKLIST, foreign.output());
    try testing.expectEqual(@as(u64, 200), foreign.gas_used);
    var unblock: [36]u8 = undefined;
    const unblock_input = calldata(UNBLOCKLIST_SELECTOR, MALLORY, &unblock);
    const foreign_unblock = try runWith(&world, .ZERO8, callInfo(MALLORY, unblock_input, 100_000));
    try testing.expectEqualSlices(u8, ERR_CANNOT_UNBLOCKLIST, foreign_unblock.output());

    const below_floor = try runWith(&world, .ZERO8, callInfo(ALLOWED_CALLER, input, CHANGE_FLOOR_GAS - 1));
    try testing.expectEqual(precompile_state.Status.halt, below_floor.status);
    try testing.expectEqual(@as(u64, 4_025), CHANGE_FLOOR_GAS);

    // Below the floor and delegated: Zero8 reverts with the penalty, Zero7 halts on gas first.
    var delegated = callInfo(ALLOWED_CALLER, input, 1_000);
    delegated.is_delegate = true;
    const zero8 = try runWith(&world, .ZERO8, delegated);
    try testing.expectEqual(precompile_state.Status.revert, zero8.status);
    try testing.expectEqual(@as(u64, 200), zero8.gas_used);
    const zero7 = try runWith(&world, .ZERO7, delegated);
    try testing.expectEqual(precompile_state.Status.halt, zero7.status);
    delegated.gas_limit = 100_000;
    const zero7_funded = try runWith(&world, .ZERO7, delegated);
    try testing.expectEqualSlices(u8, precompile_state.ERR_DELEGATE_CALL, zero7_funded.output());
    try testing.expectEqual(@as(u64, 0), zero7_funded.gas_used);

    var static_call = callInfo(ALLOWED_CALLER, input, 9_000);
    static_call.is_static = true;
    const static_out = try runWith(&world, .ZERO8, static_call);
    try testing.expectEqual(@as(u64, 9_000), static_out.gas_used);
    const garbage = try runWith(&world, .ZERO8, callInfo(ALLOWED_CALLER, input[0..35], 9_000));
    try testing.expectEqualSlices(u8, ERR_DECODE, garbage.output());
    const unknown = try runWith(&world, .ZERO8, callInfo(ALLOWED_CALLER, &.{ 9, 9, 9, 9 }, 9_000));
    try testing.expectEqualSlices(u8, precompile_state.ERR_INVALID_SELECTOR, unknown.output());
    try testing.expectEqual(@as(u256, 0), world.slot(ADDRESS, system_contracts.blocklistSlot(MALLORY)));
}
