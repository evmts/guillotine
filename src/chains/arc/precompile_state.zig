//! Execution context shared by the Arc stateful precompiles: host state interface,
//! gas meter, outcome, and the metered storage/balance/log helpers.
//!
//! Mirrors `circlefin/arc-node` v0.9.0 `crates/precompiles/src/helpers.rs`. Gas is
//! charged before the state change it pays for, in upstream order, so an
//! out-of-gas halt and a revert happen at the same step as in arc-node. A revert
//! or halt leaves earlier writes in place: the EVM reverts the call frame.

const std = @import("std");
const primitives = @import("voltaire");
const abi = @import("abi.zig");
const hardforks = @import("hardforks.zig");

pub const Address = primitives.Address;
pub const ArcSpecId = hardforks.ArcSpecId;

pub const SSTORE_GAS: u64 = 2_900; // PRECOMPILE_SSTORE_GAS_COST
pub const SLOAD_GAS: u64 = 2_100; // PRECOMPILE_SLOAD_GAS_COST, the cold SLOAD cost
pub const WARM_READ_GAS: u64 = 100;
pub const SSTORE_SET_GAS: u64 = 20_000;
pub const COLD_ACCOUNT_GAS: u64 = 2_600;
pub const EMPTY_ACCOUNT_GAS: u64 = 25_000; // PRECOMPILE_EMPTY_ACCOUNT_GAS_COST
pub const LOG_BASE_GAS: u64 = 375;
pub const LOG_TOPIC_GAS: u64 = 375;
pub const LOG_DATA_GAS: u64 = 8;
pub const EARLY_REVERT_PENALTY: u64 = 200; // PRECOMPILE_EARLY_REVERT_GAS_PENALTY
pub const CALL_STIPEND: u64 = 2_300; // EIP-2200 sentry

pub const ERR_INPUT_TOO_SHORT = abi.revertData("Input too short");
pub const ERR_INVALID_SELECTOR = abi.revertData("Invalid selector");
pub const ERR_EXECUTION_REVERTED = abi.revertData("Execution reverted");
pub const ERR_INSUFFICIENT_FUNDS = abi.revertData("Insufficient funds");
pub const ERR_OVERFLOW = abi.revertData("Arithmetic overflow");
pub const ERR_INVALID_CALLER = abi.revertData("Invalid caller");
pub const ERR_CLEAR_EMPTY = abi.revertData("Cannot clear balance of empty account");
pub const ERR_DELEGATE_CALL = abi.revertData("Delegate call not allowed");
pub const ERR_STATIC_CALL = abi.revertData("State change during static call");
pub const ERR_BLOCKED_ADDRESS = abi.revertData("Blocked address");
pub const ERR_ZERO_ADDRESS = abi.revertData("Zero address not allowed");
pub const ERR_SELFDESTRUCTED = abi.revertData("Cannot increase the balance of selfdestructed account");

/// Storage slot as the journal sees it. Reading warms the slot.
pub const SlotRead = struct {
    value: u256,
    original: u256,
    is_cold: bool,
};

/// Account as the journal sees it. Loading warms the account.
pub const AccountRead = struct {
    balance: u256,
    nonce: u64,
    has_code: bool,
    is_cold: bool,
    selfdestructed: bool,

    /// `AccountInfo::is_empty`: no balance, no nonce, no code.
    pub fn isEmpty(self: AccountRead) bool {
        return self.balance == 0 and self.nonce == 0 and !self.has_code;
    }
};

/// Type-erased host state. Every vtable error is fatal and propagates to the caller.
pub const State = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        sload: *const fn (ctx: *anyopaque, address: Address, slot: u256) anyerror!SlotRead,
        sstore: *const fn (ctx: *anyopaque, address: Address, slot: u256, value: u256) anyerror!void,
        load_account: *const fn (ctx: *anyopaque, address: Address) anyerror!AccountRead,
        /// Balances are set to checked values; the caller has ruled out under- and overflow.
        set_balance: *const fn (ctx: *anyopaque, address: Address, balance: u256) anyerror!void,
        emit_log: *const fn (ctx: *anyopaque, address: Address, topics: []const u256, data: []const u8) anyerror!void,
    };
};

pub const Status = enum { success, revert, halt };

/// Result of one precompile call. `output` points at static data or into `buffer`.
pub const Outcome = struct {
    status: Status,
    gas_used: u64,
    buffer: [96]u8 = @splat(0),
    len: usize = 0,
    static_output: ?[]const u8 = null,

    pub fn output(self: *const Outcome) []const u8 {
        return self.static_output orelse self.buffer[0..self.len];
    }
};

/// How the precompile was entered.
pub const CallInfo = struct {
    caller: Address,
    /// STATICCALL, or any call inside a static context.
    is_static: bool,
    /// DELEGATECALL or CALLCODE: the storage context is not the precompile's.
    is_delegate: bool,
    gas_limit: u64,
    input: []const u8,
};

/// Raised after `Run.stop` is set; unwinds to `Run.finish`.
pub const Stop = error{PrecompileStop};

/// One precompile invocation: gas meter plus state access.
pub const Run = struct {
    state: State,
    spec: ArcSpecId,
    call: CallInfo,
    used: u64 = 0,
    stop: ?Outcome = null,

    pub fn remaining(self: *const Run) u64 {
        return self.call.gas_limit - self.used;
    }

    /// `PrecompileOutput::halt(OutOfGas)`: the call consumes all of its gas.
    pub fn halt(self: *Run) Stop {
        self.stop = .{ .status = .halt, .gas_used = self.call.gas_limit };
        return error.PrecompileStop;
    }

    /// `record_cost_or_out_of_gas`.
    pub fn charge(self: *Run, cost: u64) Stop!void {
        if (cost > self.remaining()) return self.halt();
        self.used += cost;
    }

    /// `check_gas_remaining`: halt unless `cost` is available; charges nothing.
    pub fn requireGas(self: *Run, cost: u64) Stop!void {
        if (self.remaining() < cost) return self.halt();
    }

    /// `new_reverted`: revert keeping the gas used so far.
    pub fn revert(self: *Run, message: []const u8) Stop {
        self.stop = .{ .status = .revert, .gas_used = self.used, .static_output = message };
        return error.PrecompileStop;
    }

    /// `new_reverted_with_early_penalty`: 200 gas on top, or a halt when it is not available.
    pub fn earlyRevert(self: *Run, message: []const u8) Stop {
        self.charge(EARLY_REVERT_PENALTY) catch |err| return err;
        return self.revert(message);
    }

    /// `check_staticcall`: a state-changing method in a static context spends all gas.
    pub fn checkNotStatic(self: *Run) Stop!void {
        if (!self.call.is_static) return;
        self.used = self.call.gas_limit;
        return self.revert(ERR_STATIC_CALL);
    }

    /// `check_delegatecall`: Zero8 adds the early-revert penalty.
    pub fn checkNotDelegate(self: *Run) Stop!void {
        if (!self.call.is_delegate) return;
        if (self.spec.delegatecallPaysPenalty()) return self.earlyRevert(ERR_DELEGATE_CALL);
        return self.revert(ERR_DELEGATE_CALL);
    }

    /// `read`: 100 gas for a warm slot, 2100 for a cold one.
    pub fn read(self: *Run, address: Address, slot: u256) anyerror!u256 {
        const loaded = try self.state.vtable.sload(self.state.ctx, address, slot);
        try self.charge(if (loaded.is_cold) SLOAD_GAS else WARM_READ_GAS);
        return loaded.value;
    }

    /// `write`: EIP-2200 sentry, cold surcharge, then the Istanbul SSTORE base cost.
    pub fn write(self: *Run, address: Address, slot: u256, value: u256) anyerror!void {
        if (self.remaining() <= CALL_STIPEND) return self.halt();
        const loaded = try self.state.vtable.sload(self.state.ctx, address, slot);
        if (loaded.is_cold) try self.charge(SLOAD_GAS);
        try self.charge(sstoreBaseCost(loaded.original, loaded.value, value));
        try self.state.vtable.sstore(self.state.ctx, address, slot, value);
    }

    fn loadAccount(self: *Run, address: Address) anyerror!AccountRead {
        const account = try self.state.vtable.load_account(self.state.ctx, address);
        try self.charge(if (account.is_cold) COLD_ACCOUNT_GAS else WARM_READ_GAS);
        return account;
    }

    /// `check_can_decr_account`; returns the balance left after the debit.
    fn checkCanDebit(self: *Run, account: AccountRead, amount: u256) Stop!u256 {
        if (account.balance < amount) return self.revert(ERR_INSUFFICIENT_FUNDS);
        const left = account.balance - amount;
        if (self.spec.debitMayEmptyAccount()) return left;
        if (left == 0 and account.nonce == 0 and !account.has_code) {
            try self.charge(SSTORE_GAS);
            return self.revert(ERR_CLEAR_EMPTY);
        }
        return left;
    }

    /// `helpers::transfer`: move `amount` native wei from `from` to `to`.
    pub fn transfer(self: *Run, from: Address, to: Address, amount: u256) anyerror!void {
        const source = try self.loadAccount(from);
        const source_left = try self.checkCanDebit(source, amount);
        try self.charge(SSTORE_GAS);
        const target = try self.loadAccount(to);
        try self.charge(SSTORE_GAS);
        if (target.selfdestructed) return self.revert(ERR_SELFDESTRUCTED);
        if (amount != 0 and target.isEmpty()) try self.charge(EMPTY_ACCOUNT_GAS);
        // A self-transfer changes nothing once the balance check has passed.
        if (from.equals(to)) return;
        const target_new = std.math.add(u256, target.balance, amount) catch return self.revert(ERR_OVERFLOW);
        try self.state.vtable.set_balance(self.state.ctx, from, source_left);
        try self.state.vtable.set_balance(self.state.ctx, to, target_new);
    }

    /// `balance_incr`: credit newly minted native wei to `to`.
    pub fn credit(self: *Run, to: Address, amount: u256) anyerror!void {
        const target = try self.loadAccount(to);
        if (target.selfdestructed) return self.revert(ERR_SELFDESTRUCTED);
        const target_new = std.math.add(u256, target.balance, amount) catch return self.revert(ERR_OVERFLOW);
        try self.charge(SSTORE_GAS);
        if (amount != 0 and target.isEmpty()) try self.charge(EMPTY_ACCOUNT_GAS);
        try self.state.vtable.set_balance(self.state.ctx, to, target_new);
    }

    /// `balance_decr`: debit burned native wei from `from`.
    pub fn debit(self: *Run, from: Address, amount: u256) anyerror!void {
        const source = try self.loadAccount(from);
        const source_left = try self.checkCanDebit(source, amount);
        try self.charge(SSTORE_GAS);
        try self.state.vtable.set_balance(self.state.ctx, from, source_left);
    }

    /// `emit_event`: `375 + 375 * topics + 8 * data bytes` gas, then the log.
    pub fn emit(self: *Run, address: Address, topics: []const u256, data: []const u8) anyerror!void {
        try self.charge(logGas(topics.len, data.len));
        try self.state.vtable.emit_log(self.state.ctx, address, topics, data);
    }

    pub fn succeedStatic(self: *const Run, bytes: []const u8) Outcome {
        return .{ .status = .success, .gas_used = self.used, .static_output = bytes };
    }

    pub fn succeedWords(self: *const Run, words: []const u256) Outcome {
        var out = Outcome{ .status = .success, .gas_used = self.used, .len = words.len * 32 };
        for (words, 0..) |value, i| std.mem.writeInt(u256, out.buffer[i * 32 ..][0..32], value, .big);
        return out;
    }
};

/// Map the result of a precompile body to an `Outcome`; vtable errors stay errors.
pub fn finish(run: *Run, result: anyerror!Outcome) anyerror!Outcome {
    return result catch |err| switch (err) {
        error.PrecompileStop => run.stop orelse error.PrecompileStopWithoutOutcome,
        else => err,
    };
}

/// `sstore_base_cost`: Istanbul net metering without refunds.
pub fn sstoreBaseCost(original: u256, present: u256, new: u256) u64 {
    if (new == present) return WARM_READ_GAS;
    if (original != present) return WARM_READ_GAS;
    return if (original == 0) SSTORE_SET_GAS else SSTORE_GAS;
}

pub fn logGas(topics: usize, data_len: usize) u64 {
    return LOG_BASE_GAS +| LOG_TOPIC_GAS *| @as(u64, topics) +| LOG_DATA_GAS *| @as(u64, data_len);
}

const testing = std.testing;
const mock = @import("precompile_mock.zig");

test "Arc precompile gas helpers match helpers.rs constants" {
    try testing.expectEqual(@as(u64, 100), sstoreBaseCost(5, 7, 7));
    try testing.expectEqual(@as(u64, 100), sstoreBaseCost(5, 7, 9));
    try testing.expectEqual(@as(u64, 20_000), sstoreBaseCost(0, 0, 1));
    try testing.expectEqual(@as(u64, 2_900), sstoreBaseCost(3, 3, 0));
    try testing.expectEqual(@as(u64, 375 + 3 * 375 + 32 * 8), logGas(3, 32));
    try testing.expectEqual(@as(u64, 1_125), logGas(2, 0));
}

test "Arc precompile Run meters reads, writes and early reverts" {
    var world = mock.World{};
    const target = Address.fromU256(0x1800);
    world.setSlot(target, 1, 9);
    var run = Run{ .state = world.state(), .spec = .ZERO8, .call = .{
        .caller = Address.fromU256(1),
        .is_static = false,
        .is_delegate = false,
        .gas_limit = 30_000,
        .input = &.{},
    } };
    try testing.expectEqual(@as(u256, 9), try run.read(target, 1));
    try testing.expectEqual(@as(u64, 2_100), run.used);
    try testing.expectEqual(@as(u256, 9), try run.read(target, 1));
    try testing.expectEqual(@as(u64, 2_200), run.used);
    try run.write(target, 1, 4); // warm, original == present != 0: RESET
    try testing.expectEqual(@as(u64, 5_100), run.used);
    try run.write(target, 2, 4); // cold, zero to nonzero: 2100 + 20000
    try testing.expectEqual(@as(u64, 27_200), run.used);
    try testing.expectEqual(@as(u256, 4), world.slot(target, 2));

    // 2800 gas left: above the 2300 sentry, but a cold SET does not fit.
    try testing.expectError(error.PrecompileStop, run.write(target, 3, 1));
    try testing.expectEqual(Status.halt, run.stop.?.status);
    try testing.expectEqual(@as(u64, 30_000), run.stop.?.gas_used);

    var penalty = Run{ .state = world.state(), .spec = .ZERO8, .call = .{
        .caller = Address.fromU256(1),
        .is_static = false,
        .is_delegate = true,
        .gas_limit = 1_000,
        .input = &.{},
    } };
    try testing.expectError(error.PrecompileStop, penalty.checkNotDelegate());
    try testing.expectEqual(Status.revert, penalty.stop.?.status);
    try testing.expectEqual(@as(u64, 200), penalty.stop.?.gas_used);
    penalty.spec = .ZERO7;
    penalty.used = 0;
    try testing.expectError(error.PrecompileStop, penalty.checkNotDelegate());
    try testing.expectEqual(@as(u64, 0), penalty.stop.?.gas_used);
    penalty.call.gas_limit = 199;
    try testing.expectEqual(error.PrecompileStop, penalty.earlyRevert(ERR_INVALID_CALLER));
    try testing.expectEqual(Status.halt, penalty.stop.?.status);
}

test "Arc precompile transfer charges accounts, refuses selfdestructed targets, drains at Zero8" {
    var world = mock.World{};
    const alice = Address.fromU256(0xA);
    const bob = Address.fromU256(0xB);
    world.setBalance(alice, 100);
    const info = CallInfo{
        .caller = Address.fromU256(1),
        .is_static = false,
        .is_delegate = false,
        .gas_limit = 100_000,
        .input = &.{},
    };

    var run = Run{ .state = world.state(), .spec = .ZERO8, .call = info };
    try run.transfer(alice, bob, 40);
    // cold from 2600 + 2900 + cold to 2600 + 2900 + empty target 25000
    try testing.expectEqual(@as(u64, 36_000), run.used);
    try testing.expectEqual(@as(u256, 60), world.balance(alice));
    try testing.expectEqual(@as(u256, 40), world.balance(bob));

    // Zero8 drains alice to an empty account; Zero7 refuses and charges 2900 more.
    var drain = Run{ .state = world.state(), .spec = .ZERO7, .call = info };
    try testing.expectError(error.PrecompileStop, drain.transfer(alice, bob, 60));
    try testing.expectEqualSlices(u8, ERR_CLEAR_EMPTY, drain.stop.?.output());
    try testing.expectEqual(@as(u64, 100 + 2_900), drain.stop.?.gas_used);
    drain = Run{ .state = world.state(), .spec = .ZERO8, .call = info };
    try drain.transfer(alice, bob, 60);
    try testing.expectEqual(@as(u64, 100 + 2_900 + 100 + 2_900), drain.used);
    try testing.expectEqual(@as(u256, 0), world.balance(alice));

    var short = Run{ .state = world.state(), .spec = .ZERO8, .call = info };
    try testing.expectError(error.PrecompileStop, short.transfer(alice, bob, 1));
    try testing.expectEqualSlices(u8, ERR_INSUFFICIENT_FUNDS, short.stop.?.output());

    world.markSelfdestructed(alice);
    var dead = Run{ .state = world.state(), .spec = .ZERO8, .call = info };
    try testing.expectError(error.PrecompileStop, dead.transfer(bob, alice, 1));
    try testing.expectEqualSlices(u8, ERR_SELFDESTRUCTED, dead.stop.?.output());
    try testing.expectEqual(@as(u256, 100), world.balance(bob));

    // Self-transfer: balance check and gas only.
    var same = Run{ .state = world.state(), .spec = .ZERO8, .call = info };
    try same.transfer(bob, bob, 100);
    try testing.expectEqual(@as(u256, 100), world.balance(bob));
    // `finish` turns the unwinding error back into the recorded outcome.
    const stopped = try finish(&short, error.PrecompileStop);
    try testing.expectEqual(Status.revert, stopped.status);
    try testing.expectError(error.Unexpected, finish(&same, error.Unexpected));
}
