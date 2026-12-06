//! NativeCoinAuthority (`0x1800...0000`): mint, burn and transfer of the native coin,
//! and its total supply. Only the USDC token contract (`0x3600...0000`) may move funds.
//!
//! Mirrors `circlefin/arc-node` v0.9.0 `crates/precompiles/src/native_coin_authority.rs`.
//! Every successful movement logs `Transfer(from, to, amount)` in 18 decimals from
//! `SYSTEM_ADDRESS` (`0xff...fe`), the EIP-7708 emitter.

const std = @import("std");
const primitives = @import("voltaire");
const abi = @import("abi.zig");
const precompile_state = @import("precompile_state.zig");
const system_contracts = @import("system_contracts.zig");

pub const Address = primitives.Address;
pub const Run = precompile_state.Run;
pub const Outcome = precompile_state.Outcome;

pub const ADDRESS = system_contracts.NATIVE_COIN_AUTHORITY;
/// `ALLOWED_CALLER_ADDRESS`.
pub const ALLOWED_CALLER = system_contracts.NATIVE_FIAT_TOKEN;

pub const MINT_SELECTOR = abi.selector("mint(address,uint256)");
pub const BURN_SELECTOR = abi.selector("burn(address,uint256)");
pub const TRANSFER_SELECTOR = abi.selector("transfer(address,address,uint256)");
pub const TOTAL_SUPPLY_SELECTOR = abi.selector("totalSupply()");

pub const ERR_CANNOT_MINT = abi.revertData("Not enabled native coin minter");
pub const ERR_CANNOT_BURN = abi.revertData("Not enabled native coin burner");
pub const ERR_CANNOT_TRANSFER = abi.revertData("Not enabled for native coin transfers");
pub const ERR_ZERO_AMOUNT = abi.revertData("Zero amount invalid");

const ERR_DECODE = precompile_state.ERR_EXECUTION_REVERTED;
const ERR_ZERO_ADDRESS = precompile_state.ERR_ZERO_ADDRESS;
const ERR_BLOCKED = precompile_state.ERR_BLOCKED_ADDRESS;

/// `is_blocklisted`: a metered read of the NativeCoinControl mapping slot.
fn isBlocklisted(run: *Run, account: Address) anyerror!bool {
    const slot = system_contracts.blocklistSlot(account);
    return (try run.read(system_contracts.NATIVE_COIN_CONTROL, slot)) != 0;
}

fn emitTransfer(run: *Run, from: Address, to: Address, amount: u256) anyerror!void {
    const topics = [_]u256{ system_contracts.TRANSFER_TOPIC, from.toU256(), to.toU256() };
    try run.emit(system_contracts.SYSTEM_ADDRESS, &topics, &abi.encodeWord(amount));
}

fn mint(run: *Run, args: []const u8) anyerror!Outcome {
    try run.checkNotStatic();
    const to = abi.addressArg(args, 0) catch return run.earlyRevert(ERR_DECODE);
    const amount = abi.word(args, 1) catch return run.earlyRevert(ERR_DECODE);
    if (!run.call.caller.equals(ALLOWED_CALLER)) return run.earlyRevert(ERR_CANNOT_MINT);
    try run.checkNotDelegate();
    if (to.isZero()) return run.earlyRevert(ERR_ZERO_ADDRESS);
    if (try isBlocklisted(run, to)) return run.earlyRevert(ERR_BLOCKED);
    if (amount == 0) return run.earlyRevert(ERR_ZERO_AMOUNT);

    const supply = try run.read(ADDRESS, system_contracts.TOTAL_SUPPLY_SLOT);
    const new_supply = std.math.add(u256, supply, amount) catch {
        return run.earlyRevert(precompile_state.ERR_OVERFLOW);
    };
    try run.write(ADDRESS, system_contracts.TOTAL_SUPPLY_SLOT, new_supply);
    try run.credit(to, amount);
    try emitTransfer(run, primitives.ZERO_ADDRESS, to, amount);
    return run.succeedStatic(&abi.TRUE_WORD);
}

fn burn(run: *Run, args: []const u8) anyerror!Outcome {
    try run.checkNotStatic();
    const from = abi.addressArg(args, 0) catch return run.earlyRevert(ERR_DECODE);
    const amount = abi.word(args, 1) catch return run.earlyRevert(ERR_DECODE);
    if (!run.call.caller.equals(ALLOWED_CALLER)) return run.earlyRevert(ERR_CANNOT_BURN);
    try run.checkNotDelegate();
    if (from.isZero()) return run.earlyRevert(ERR_ZERO_ADDRESS);
    if (try isBlocklisted(run, from)) return run.earlyRevert(ERR_BLOCKED);
    if (amount == 0) return run.earlyRevert(ERR_ZERO_AMOUNT);

    try run.debit(from, amount);
    const supply = try run.read(ADDRESS, system_contracts.TOTAL_SUPPLY_SLOT);
    try run.write(ADDRESS, system_contracts.TOTAL_SUPPLY_SLOT, supply -| amount);
    try emitTransfer(run, from, primitives.ZERO_ADDRESS, amount);
    return run.succeedStatic(&abi.TRUE_WORD);
}

fn transfer(run: *Run, args: []const u8) anyerror!Outcome {
    try run.checkNotStatic();
    const from = abi.addressArg(args, 0) catch return run.earlyRevert(ERR_DECODE);
    const to = abi.addressArg(args, 1) catch return run.earlyRevert(ERR_DECODE);
    const amount = abi.word(args, 2) catch return run.earlyRevert(ERR_DECODE);
    if (!run.call.caller.equals(ALLOWED_CALLER)) return run.earlyRevert(ERR_CANNOT_TRANSFER);
    try run.checkNotDelegate();
    if (from.isZero() or to.isZero()) return run.earlyRevert(ERR_ZERO_ADDRESS);
    if (try isBlocklisted(run, from)) return run.earlyRevert(ERR_BLOCKED);
    if (try isBlocklisted(run, to)) return run.earlyRevert(ERR_BLOCKED);

    if (amount != 0) {
        try run.transfer(from, to, amount);
        if (!from.equals(to)) try emitTransfer(run, from, to, amount);
    }
    return run.succeedStatic(&abi.TRUE_WORD);
}

fn totalSupply(run: *Run) anyerror!Outcome {
    try run.requireGas(precompile_state.SLOAD_GAS);
    const supply = try run.read(ADDRESS, system_contracts.TOTAL_SUPPLY_SLOT);
    return run.succeedWords(&.{supply});
}

fn route(run: *Run) anyerror!Outcome {
    const input = run.call.input;
    if (input.len < 4) return run.earlyRevert(precompile_state.ERR_INPUT_TOO_SHORT);
    const selector = input[0..4].*;
    const args = input[4..];
    if (std.mem.eql(u8, &selector, &MINT_SELECTOR)) return mint(run, args);
    if (std.mem.eql(u8, &selector, &BURN_SELECTOR)) return burn(run, args);
    if (std.mem.eql(u8, &selector, &TRANSFER_SELECTOR)) return transfer(run, args);
    if (std.mem.eql(u8, &selector, &TOTAL_SUPPLY_SELECTOR)) return totalSupply(run);
    return run.earlyRevert(precompile_state.ERR_INVALID_SELECTOR);
}

/// `run_native_coin_authority`.
pub fn execute(run: *Run) anyerror!Outcome {
    return precompile_state.finish(run, route(run));
}

const testing = std.testing;
const mock = @import("precompile_mock.zig");

const ALICE = Address.fromU256(0xA11CE);
const BOB = Address.fromU256(0xB0B);

fn calldata(comptime selector: [4]u8, words: []const u256, buffer: *[100]u8) []const u8 {
    buffer[0..4].* = selector;
    for (words, 0..) |value, i| std.mem.writeInt(u256, buffer[4 + i * 32 ..][0..32], value, .big);
    return buffer[0 .. 4 + words.len * 32];
}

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

test "Arc NativeCoinAuthority transfer moves native wei, logs from the system address, and meters gas" {
    var world = mock.World{};
    world.setBalance(ALICE, 5_000_000_000_000);
    var buffer: [100]u8 = undefined;
    const input = calldata(TRANSFER_SELECTOR, &.{ ALICE.toU256(), BOB.toU256(), 1_000_000_000_000 }, &buffer);

    const out = try runWith(&world, ALLOWED_CALLER, input, 100_000);
    try testing.expectEqual(precompile_state.Status.success, out.status);
    try testing.expectEqualSlices(u8, &abi.TRUE_WORD, out.output());
    // 2 cold blocklist reads (4200) + cold from (2600) + 2900 + cold to (2600) + 2900
    // + empty target (25000) + log with 3 topics and 32 data bytes (1756).
    try testing.expectEqual(@as(u64, 4_200 + 2_600 + 2_900 + 2_600 + 2_900 + 25_000 + 1_756), out.gas_used);
    try testing.expectEqual(@as(u256, 4_000_000_000_000), world.balance(ALICE));
    try testing.expectEqual(@as(u256, 1_000_000_000_000), world.balance(BOB));
    const log = world.lastLog().?;
    try testing.expect(log.address.equals(system_contracts.SYSTEM_ADDRESS));
    try testing.expectEqual(system_contracts.TRANSFER_TOPIC, log.topics[0]);
    try testing.expectEqual(ALICE.toU256(), log.topics[1]);
    try testing.expectEqual(BOB.toU256(), log.topics[2]);
    try testing.expectEqual(@as(u256, 1_000_000_000_000), std.mem.readInt(u256, log.data[0..32], .big));

    // Warm repeat to a funded target: 200 + 100 + 2900 + 100 + 2900 + 1756.
    const warm = try runWith(&world, ALLOWED_CALLER, input, 100_000);
    try testing.expectEqual(@as(u64, 7_956), warm.gas_used);

    // Zero amount: only the two blocklist reads, no log.
    world.nextTransaction();
    const zero = calldata(TRANSFER_SELECTOR, &.{ ALICE.toU256(), BOB.toU256(), 0 }, &buffer);
    const zero_out = try runWith(&world, ALLOWED_CALLER, zero, 100_000);
    try testing.expectEqual(@as(u64, 4_200), zero_out.gas_used);
    try testing.expect(world.lastLog() == null);
}

test "Arc NativeCoinAuthority rejects foreign callers, blocked parties, static and short calls" {
    var world = mock.World{};
    world.setBalance(ALICE, 100);
    var buffer: [100]u8 = undefined;
    const input = calldata(TRANSFER_SELECTOR, &.{ ALICE.toU256(), BOB.toU256(), 1 }, &buffer);

    const foreign = try runWith(&world, ALICE, input, 50_000);
    try testing.expectEqual(precompile_state.Status.revert, foreign.status);
    try testing.expectEqual(@as(u64, 200), foreign.gas_used);
    try testing.expectEqualSlices(u8, ERR_CANNOT_TRANSFER, foreign.output());

    world.setSlot(system_contracts.NATIVE_COIN_CONTROL, system_contracts.blocklistSlot(BOB), 1);
    const blocked = try runWith(&world, ALLOWED_CALLER, input, 50_000);
    try testing.expectEqualSlices(u8, ERR_BLOCKED, blocked.output());
    try testing.expectEqual(@as(u64, 2_100 + 2_100 + 200), blocked.gas_used);
    try testing.expectEqual(@as(u256, 100), world.balance(ALICE));

    const to_zero = calldata(TRANSFER_SELECTOR, &.{ ALICE.toU256(), 0, 1 }, &buffer);
    const zero_out = try runWith(&world, ALLOWED_CALLER, to_zero, 50_000);
    try testing.expectEqualSlices(u8, ERR_ZERO_ADDRESS, zero_out.output());

    const short = try runWith(&world, ALLOWED_CALLER, input[0..67], 50_000);
    try testing.expectEqualSlices(u8, ERR_DECODE, short.output());
    const tiny = try runWith(&world, ALLOWED_CALLER, input[0..3], 50_000);
    try testing.expectEqualSlices(u8, precompile_state.ERR_INPUT_TOO_SHORT, tiny.output());
    const unknown = try runWith(&world, ALLOWED_CALLER, &.{ 1, 2, 3, 4 }, 50_000);
    try testing.expectEqualSlices(u8, precompile_state.ERR_INVALID_SELECTOR, unknown.output());
    const starved = try runWith(&world, ALLOWED_CALLER, &.{ 1, 2, 3, 4 }, 199);
    try testing.expectEqual(precompile_state.Status.halt, starved.status);

    var static_run = Run{ .state = world.state(), .spec = .ZERO8, .call = .{
        .caller = ALLOWED_CALLER,
        .is_static = true,
        .is_delegate = false,
        .gas_limit = 50_000,
        .input = input,
    } };
    const static_out = try execute(&static_run);
    try testing.expectEqual(precompile_state.Status.revert, static_out.status);
    try testing.expectEqual(@as(u64, 50_000), static_out.gas_used);
}

test "Arc NativeCoinAuthority mint and burn keep total supply in step with balances" {
    var world = mock.World{};
    world.setSlot(ADDRESS, system_contracts.TOTAL_SUPPLY_SLOT, 1_000);
    var buffer: [100]u8 = undefined;

    const mint_input = calldata(MINT_SELECTOR, &.{ BOB.toU256(), 50 }, &buffer);
    const minted = try runWith(&world, ALLOWED_CALLER, mint_input, 100_000);
    try testing.expectEqual(precompile_state.Status.success, minted.status);
    // blocklist read 2100 + supply read 2100 + RESET write 2900 + cold account 2600 + 2900
    // + empty account 25000 + log 1756.
    try testing.expectEqual(@as(u64, 2_100 + 2_100 + 2_900 + 2_600 + 2_900 + 25_000 + 1_756), minted.gas_used);
    try testing.expectEqual(@as(u256, 1_050), world.slot(ADDRESS, system_contracts.TOTAL_SUPPLY_SLOT));
    try testing.expectEqual(@as(u256, 50), world.balance(BOB));
    try testing.expectEqual(@as(u256, 0), world.lastLog().?.topics[1]);

    world.nextTransaction();
    const burn_input = calldata(BURN_SELECTOR, &.{ BOB.toU256(), 20 }, &buffer);
    const burned = try runWith(&world, ALLOWED_CALLER, burn_input, 100_000);
    try testing.expectEqual(precompile_state.Status.success, burned.status);
    try testing.expectEqual(@as(u256, 1_030), world.slot(ADDRESS, system_contracts.TOTAL_SUPPLY_SLOT));
    try testing.expectEqual(@as(u256, 30), world.balance(BOB));
    try testing.expectEqual(@as(u256, 0), world.lastLog().?.topics[2]);

    const zero = try runWith(&world, ALLOWED_CALLER, calldata(MINT_SELECTOR, &.{ BOB.toU256(), 0 }, &buffer), 100_000);
    try testing.expectEqualSlices(u8, ERR_ZERO_AMOUNT, zero.output());
    const overflow = calldata(MINT_SELECTOR, &.{ BOB.toU256(), std.math.maxInt(u256) }, &buffer);
    const overflowed = try runWith(&world, ALLOWED_CALLER, overflow, 100_000);
    try testing.expectEqualSlices(u8, precompile_state.ERR_OVERFLOW, overflowed.output());
    const not_minter = try runWith(&world, BOB, calldata(MINT_SELECTOR, &.{ BOB.toU256(), 1 }, &buffer), 100_000);
    try testing.expectEqualSlices(u8, ERR_CANNOT_MINT, not_minter.output());
    const not_burner = try runWith(&world, BOB, calldata(BURN_SELECTOR, &.{ BOB.toU256(), 1 }, &buffer), 100_000);
    try testing.expectEqualSlices(u8, ERR_CANNOT_BURN, not_burner.output());

    // totalSupply is open to every caller and needs 2100 gas available even when warm.
    const supply = try runWith(&world, BOB, &TOTAL_SUPPLY_SELECTOR, 2_100);
    try testing.expectEqual(@as(u256, 1_030), std.mem.readInt(u256, supply.output()[0..32], .big));
    try testing.expectEqual(@as(u64, 100), supply.gas_used);
    const starved = try runWith(&world, BOB, &TOTAL_SUPPLY_SELECTOR, 2_099);
    try testing.expectEqual(precompile_state.Status.halt, starved.status);
}
