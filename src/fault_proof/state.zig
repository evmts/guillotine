//! Witness-backed storage for the fault-proof guest: `SLOAD`, `SSTORE`, `TLOAD`, `TSTORE`.
//!
//! Persistent slots live in the witness in ascending key order, so the guest keeps the
//! current value and EIP-2929 warmth in arrays parallel to the witness and never
//! allocates. A slot the witness does not carry is never assumed to be zero: touching
//! it rejects the run with `Status.witness_missing_slot`.
const std = @import("std");
const mem_ops = @import("kernel").memory;
const witness_mod = @import("witness.zig");

const Slot = witness_mod.Slot;
const reg_sp = mem_ops.reg_sp;
const reg_pc = mem_ops.reg_pc;
const reg_gas = mem_ops.reg_gas;

/// Transient (EIP-1153) slots one frame may write.
pub const max_transient: usize = 256;

/// Guest status codes. Values below `first_reject` are `verified_evm.Status` codes.
pub const Status = struct {
    pub const running: u8 = mem_ops.Status.running;
    pub const out_of_gas: u8 = mem_ops.Status.out_of_gas;
    pub const stack_underflow: u8 = mem_ops.Status.stack_underflow;
    pub const stack_overflow: u8 = mem_ops.Status.stack_overflow;
    /// First status that rejects the run instead of deciding it.
    pub const first_reject: u8 = 32;
    pub const witness_malformed: u8 = 32;
    pub const witness_missing_slot: u8 = 33;
    pub const unsupported_host_op: u8 = 34;
    pub const capacity_exceeded: u8 = 35;
    pub const refund_underflow: u8 = 36;
    pub const step_bound_exceeded: u8 = 37;
    pub const witness_missing_blockhash: u8 = 38;
};

const cold_sload_cost: u64 = 2100;
const warm_read_cost: u64 = 100;
const sstore_sentry: u64 = 2300;
const sstore_set_cost: u64 = 20_000;
const sstore_reset_cost: u64 = 2900;
const sstore_clear_refund: u64 = 4800;

pub const State = struct {
    slots: []const Slot,
    current: [witness_mod.max_slots]u256,
    warm: [witness_mod.max_slots]u8,
    transient_keys: [max_transient]u256,
    transient_values: [max_transient]u256,
    transient_len: usize,
    refund: u64,
    log_count: u32,
    logs_hash: [32]u8,

    /// Load the witness pre-state: every slot cold and at its original value.
    pub fn reset(self: *State, slots: []const Slot) void {
        self.slots = slots;
        for (slots, 0..) |slot, i| {
            self.current[i] = std.mem.readInt(u256, &slot.value, .big);
            self.warm[i] = 0;
        }
        self.transient_len = 0;
        self.refund = 0;
        self.log_count = 0;
        self.logs_hash = @splat(0);
    }

    pub fn original(self: *const State, index: usize) u256 {
        return std.mem.readInt(u256, &self.slots[index].value, .big);
    }

    /// Binary search for `key` among the witness slots.
    pub fn find(self: *const State, key: u256) ?usize {
        var key_bytes: [32]u8 = undefined;
        std.mem.writeInt(u256, &key_bytes, key, .big);
        var low: usize = 0;
        var high: usize = self.slots.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            switch (std.mem.order(u8, &self.slots[mid].key, &key_bytes)) {
                .eq => return mid,
                .lt => low = mid + 1,
                .gt => high = mid,
            }
        }
        return null;
    }

    fn findTransient(self: *const State, key: u256) ?usize {
        var i: usize = 0;
        while (i < self.transient_len) : (i += 1) {
            if (self.transient_keys[i] == key) return i;
        }
        return null;
    }
};

fn sload(regs: [*]u64, stack: [*]u256, state: *State) u8 {
    const sp = regs[reg_sp];
    if (sp < 1) return mem_ops.haltError(regs, Status.stack_underflow);
    const index = state.find(stack[@intCast(sp - 1)]);
    // A slot missing from the witness was never touched, so it is cold.
    const warm = if (index) |i| state.warm[i] != 0 else false;
    if (!mem_ops.chargeGas(regs, if (warm) warm_read_cost else cold_sload_cost)) return Status.out_of_gas;
    const i = index orelse return Status.witness_missing_slot;
    state.warm[i] = 1;
    stack[@intCast(sp - 1)] = state.current[i];
    regs[reg_pc] += 1;
    return Status.running;
}

const SstoreCost = struct { gas: u64, refund_add: u64, refund_sub: u64 };

/// EIP-2200 net metering with EIP-2929 cold surcharge and EIP-3529 refunds.
fn sstoreCost(original: u256, current: u256, new: u256, cold: bool) SstoreCost {
    var cost = SstoreCost{ .gas = if (cold) cold_sload_cost else 0, .refund_add = 0, .refund_sub = 0 };
    if (current == new) {
        cost.gas += warm_read_cost;
        return cost;
    }
    if (original == current) {
        cost.gas += if (original == 0) sstore_set_cost else sstore_reset_cost;
        if (original != 0 and new == 0) cost.refund_add = sstore_clear_refund;
        return cost;
    }
    cost.gas += warm_read_cost;
    if (original != 0) {
        if (current == 0) cost.refund_sub = sstore_clear_refund;
        if (new == 0) cost.refund_add = sstore_clear_refund;
    }
    if (original == new) {
        const restored = if (original == 0) sstore_set_cost else sstore_reset_cost;
        cost.refund_add += restored - warm_read_cost;
    }
    return cost;
}

fn sstore(regs: [*]u64, stack: [*]u256, state: *State) u8 {
    const sp = regs[reg_sp];
    if (sp < 2) return mem_ops.haltError(regs, Status.stack_underflow);
    if (regs[reg_gas] <= sstore_sentry) return mem_ops.haltError(regs, Status.out_of_gas);
    const i = state.find(stack[@intCast(sp - 1)]) orelse return Status.witness_missing_slot;
    const new = stack[@intCast(sp - 2)];
    const cost = sstoreCost(state.original(i), state.current[i], new, state.warm[i] == 0);
    if (!mem_ops.chargeGas(regs, cost.gas)) return Status.out_of_gas;
    if (cost.refund_sub > state.refund) return Status.refund_underflow;
    state.refund = state.refund - cost.refund_sub + cost.refund_add;
    state.warm[i] = 1;
    state.current[i] = new;
    regs[reg_sp] = sp - 2;
    regs[reg_pc] += 1;
    return Status.running;
}

fn tload(regs: [*]u64, stack: [*]u256, state: *State) u8 {
    const sp = regs[reg_sp];
    if (sp < 1) return mem_ops.haltError(regs, Status.stack_underflow);
    if (!mem_ops.chargeGas(regs, warm_read_cost)) return Status.out_of_gas;
    const found = state.findTransient(stack[@intCast(sp - 1)]);
    stack[@intCast(sp - 1)] = if (found) |i| state.transient_values[i] else 0;
    regs[reg_pc] += 1;
    return Status.running;
}

fn tstore(regs: [*]u64, stack: [*]u256, state: *State) u8 {
    const sp = regs[reg_sp];
    if (sp < 2) return mem_ops.haltError(regs, Status.stack_underflow);
    if (!mem_ops.chargeGas(regs, warm_read_cost)) return Status.out_of_gas;
    const key = stack[@intCast(sp - 1)];
    const i = state.findTransient(key) orelse blk: {
        if (state.transient_len == max_transient) return Status.capacity_exceeded;
        state.transient_keys[state.transient_len] = key;
        state.transient_len += 1;
        break :blk state.transient_len - 1;
    };
    state.transient_values[i] = stack[@intCast(sp - 2)];
    regs[reg_sp] = sp - 2;
    regs[reg_pc] += 1;
    return Status.running;
}

/// Execute `SLOAD` (0x54), `SSTORE` (0x55), `TLOAD` (0x5c) or `TSTORE` (0x5d).
pub fn step(op: u8, regs: [*]u64, stack: [*]u256, state: *State) u8 {
    return switch (op) {
        0x54 => sload(regs, stack, state),
        0x55 => sstore(regs, stack, state),
        0x5c => tload(regs, stack, state),
        else => tstore(regs, stack, state),
    };
}

fn wordBytes(value: u8) [32]u8 {
    var bytes: [32]u8 = @splat(0);
    bytes[31] = value;
    return bytes;
}

test "sstoreCost follows EIP-2200, EIP-2929 and EIP-3529" {
    const fresh_set = sstoreCost(0, 0, 1, true);
    try std.testing.expectEqual(@as(u64, 22_100), fresh_set.gas);
    try std.testing.expectEqual(@as(u64, 0), fresh_set.refund_add);
    const clear = sstoreCost(1, 1, 0, false);
    try std.testing.expectEqual(@as(u64, 2900), clear.gas);
    try std.testing.expectEqual(@as(u64, 4800), clear.refund_add);
    const no_op = sstoreCost(1, 1, 1, false);
    try std.testing.expectEqual(@as(u64, 100), no_op.gas);
    const undo_clear = sstoreCost(1, 0, 1, false);
    try std.testing.expectEqual(@as(u64, 100), undo_clear.gas);
    try std.testing.expectEqual(@as(u64, 4800), undo_clear.refund_sub);
    try std.testing.expectEqual(@as(u64, 2800), undo_clear.refund_add);
    const undo_set = sstoreCost(0, 1, 0, false);
    try std.testing.expectEqual(@as(u64, 19_900), undo_set.refund_add);
}

test "SLOAD rejects a slot the witness does not carry" {
    const slots = [_]Slot{.{ .key = wordBytes(1), .value = wordBytes(9) }};
    var state: State = undefined;
    state.reset(&slots);
    var regs = [_]u64{ 0, 1, 10_000, 0, 0, 0, 0, 0, 0, 0 };
    var stack = [_]u256{ 2, 0 };
    try std.testing.expectEqual(Status.witness_missing_slot, step(0x54, &regs, &stack, &state));
    stack[0] = 1;
    regs[reg_gas] = 10_000;
    try std.testing.expectEqual(Status.running, step(0x54, &regs, &stack, &state));
    try std.testing.expectEqual(@as(u256, 9), stack[0]);
    try std.testing.expectEqual(@as(u64, 7900), regs[reg_gas]);
    regs[reg_gas] = 2099;
    stack[0] = 2;
    try std.testing.expectEqual(Status.out_of_gas, step(0x54, &regs, &stack, &state));
}

test "TSTORE fails closed when the transient table is full" {
    var state: State = undefined;
    state.reset(&.{});
    var regs = [_]u64{ 0, 0, 1_000_000, 0, 0, 0, 0, 0, 0, 0 };
    var stack: [2]u256 = undefined;
    var key: u256 = 0;
    while (key < max_transient) : (key += 1) {
        stack = .{ key + 100, key };
        regs[reg_sp] = 2;
        try std.testing.expectEqual(Status.running, step(0x5d, &regs, &stack, &state));
    }
    stack = .{ 1, max_transient };
    regs[reg_sp] = 2;
    try std.testing.expectEqual(Status.capacity_exceeded, step(0x5d, &regs, &stack, &state));
    stack = .{ 7, 0 };
    regs[reg_sp] = 1;
    try std.testing.expectEqual(Status.running, step(0x5c, &regs, &stack, &state));
    try std.testing.expectEqual(@as(u256, 107), stack[0]);
}
