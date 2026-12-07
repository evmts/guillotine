//! Witness-backed host opcodes for the fault-proof guest.
//!
//! `verified_evm.evmRun` yields `Status.host_op` at the 37 Fusaka host opcodes. This file
//! serves the 25 that a single stateless frame can answer from its witness:
//!
//! ```
//!   envRead   15  ADDRESS ORIGIN CALLER CALLVALUE GASPRICE BLOCKHASH COINBASE TIMESTAMP
//!                 NUMBER PREVRANDAO GASLIMIT CHAINID BASEFEE BLOBHASH BLOBBASEFEE
//!   keccak     1  KECCAK256
//!   storage    4  SLOAD SSTORE TLOAD TSTORE                      (state.zig)
//!   log        5  LOG0..LOG4
//! ```
//!
//! The other 12 (`accountRead` and `callOrSelfdestruct`) need other accounts or nested
//! frames, so they reject the run with `Status.unsupported_host_op`.
const std = @import("std");
const mem_ops = @import("kernel").memory;
const state_mod = @import("state.zig");
const witness_mod = @import("witness.zig");

const Keccak256 = std.crypto.hash.sha3.Keccak256;
const Witness = witness_mod.Witness;
const State = state_mod.State;
const Status = state_mod.Status;
const reg_sp = mem_ops.reg_sp;
const reg_pc = mem_ops.reg_pc;
const reg_mem_cap = mem_ops.reg_mem_cap;

/// The category `AUDIT.md` (`host_contract_iff_six_categories`) files a host opcode under.
pub const Category = enum { env_read, keccak, account_read, storage, log, call_or_selfdestruct, none };

pub fn category(op: u8) Category {
    return switch (op) {
        0x30, 0x32, 0x33, 0x34, 0x3a, 0x40...0x46, 0x48...0x4a => .env_read,
        0x20 => .keccak,
        0x31, 0x3b, 0x3c, 0x3f, 0x47 => .account_read,
        0x54, 0x55, 0x5c, 0x5d => .storage,
        0xa0...0xa4 => .log,
        0xf0, 0xf1, 0xf2, 0xf4, 0xf5, 0xfa, 0xff => .call_or_selfdestruct,
        else => .none,
    };
}

/// True when the guest serves `op` from the witness.
pub fn supported(op: u8) bool {
    return switch (category(op)) {
        .env_read, .keccak, .storage, .log => true,
        .account_read, .call_or_selfdestruct, .none => false,
    };
}

fn addressWord(address: [20]u8) u256 {
    return std.mem.readInt(u160, &address, .big);
}

fn push(regs: [*]u64, stack: [*]u256, value: u256) u8 {
    const sp = regs[reg_sp];
    if (!mem_ops.chargeGas(regs, 2)) return Status.out_of_gas;
    if (sp >= mem_ops.stack_limit) return mem_ops.haltError(regs, Status.stack_overflow);
    stack[@intCast(sp)] = value;
    regs[reg_sp] = sp + 1;
    regs[reg_pc] += 1;
    return Status.running;
}

/// `BLOCKHASH` (0x40): the hash of one of the 256 blocks before `w.number`, else zero.
fn blockhash(regs: [*]u64, stack: [*]u256, w: *const Witness) u8 {
    const sp = regs[reg_sp];
    if (sp < 1) return mem_ops.haltError(regs, Status.stack_underflow);
    if (!mem_ops.chargeGas(regs, 20)) return Status.out_of_gas;
    const requested = stack[@intCast(sp - 1)];
    var value: u256 = 0;
    if (requested < w.number) {
        const age: u64 = w.number - @as(u64, @intCast(requested));
        if (age <= 256) {
            if (age - 1 >= w.block_hashes.len) return Status.witness_missing_blockhash;
            value = std.mem.readInt(u256, &w.block_hashes[@intCast(age - 1)], .big);
        }
    }
    stack[@intCast(sp - 1)] = value;
    regs[reg_pc] += 1;
    return Status.running;
}

/// `BLOBHASH` (0x49): the indexed EIP-4844 versioned hash, else zero.
fn blobhash(regs: [*]u64, stack: [*]u256, w: *const Witness) u8 {
    const sp = regs[reg_sp];
    if (sp < 1) return mem_ops.haltError(regs, Status.stack_underflow);
    if (!mem_ops.chargeGas(regs, 3)) return Status.out_of_gas;
    const index = stack[@intCast(sp - 1)];
    stack[@intCast(sp - 1)] = if (index < w.blob_hashes.len)
        std.mem.readInt(u256, &w.blob_hashes[@intCast(index)], .big)
    else
        0;
    regs[reg_pc] += 1;
    return Status.running;
}

fn envRead(op: u8, regs: [*]u64, stack: [*]u256, w: *const Witness) u8 {
    return switch (op) {
        0x30 => push(regs, stack, addressWord(w.address)),
        0x32 => push(regs, stack, addressWord(w.origin)),
        0x33 => push(regs, stack, addressWord(w.caller)),
        0x34 => push(regs, stack, w.value),
        0x3a => push(regs, stack, w.gas_price),
        0x40 => blockhash(regs, stack, w),
        0x41 => push(regs, stack, addressWord(w.coinbase)),
        0x42 => push(regs, stack, w.timestamp),
        0x43 => push(regs, stack, w.number),
        0x44 => push(regs, stack, w.prevrandao),
        0x45 => push(regs, stack, w.gas_limit),
        0x46 => push(regs, stack, w.chain_id),
        0x48 => push(regs, stack, w.base_fee),
        0x49 => blobhash(regs, stack, w),
        else => push(regs, stack, w.blob_base_fee),
    };
}

/// Charge `base + per_word * ceil(size / 32)` plus memory growth over `[offset, offset + size)`.
/// A range past the fixed 16 MiB buffer costs more than `witness.max_gas`, so it is out of gas
/// (`MemCapAnalysis.mainnet_memNeedsGrowth_is_outOfGas`).
fn chargeRange(regs: [*]u64, mem: [*]u8, base: u64, per_unit: u64, unit: u64, offset: u256, size: u256) u8 {
    if (size > regs[reg_mem_cap]) return mem_ops.haltError(regs, Status.out_of_gas);
    const size_u64: u64 = @intCast(size);
    const units: u64 = if (unit == 1) size_u64 else (size_u64 + unit - 1) / unit;
    const status = mem_ops.chargeGasAndGrowMem(regs, mem, base + per_unit * units, offset, size);
    if (status == mem_ops.Status.mem_cap_exceeded) return mem_ops.haltError(regs, Status.out_of_gas);
    return status;
}

/// `KECCAK256` (0x20).
fn keccak(regs: [*]u64, stack: [*]u256, mem: [*]u8) u8 {
    const sp = regs[reg_sp];
    if (sp < 2) return mem_ops.haltError(regs, Status.stack_underflow);
    const offset = stack[@intCast(sp - 1)];
    const size = stack[@intCast(sp - 2)];
    const status = chargeRange(regs, mem, 30, 6, 32, offset, size);
    if (status != Status.running) return status;
    const data: []const u8 = if (size == 0) &.{} else mem[@intCast(offset)..][0..@intCast(size)];
    var digest: [32]u8 = undefined;
    Keccak256.hash(data, &digest, .{});
    stack[@intCast(sp - 2)] = std.mem.readInt(u256, &digest, .big);
    regs[reg_sp] = sp - 1;
    regs[reg_pc] += 1;
    return Status.running;
}

/// Fold one log into the running commitment:
/// `logs_hash' = keccak256(logs_hash || address || topic_count || topics || keccak256(data))`.
pub fn foldLog(logs_hash: *[32]u8, address: [20]u8, topics: []const u256, data: []const u8) void {
    var data_hash: [32]u8 = undefined;
    Keccak256.hash(data, &data_hash, .{});
    var hasher = Keccak256.init(.{});
    hasher.update(logs_hash);
    hasher.update(&address);
    hasher.update(&[1]u8{@intCast(topics.len)});
    for (topics) |topic| {
        var topic_bytes: [32]u8 = undefined;
        std.mem.writeInt(u256, &topic_bytes, topic, .big);
        hasher.update(&topic_bytes);
    }
    hasher.update(&data_hash);
    hasher.final(logs_hash);
}

/// `LOG0..LOG4` (0xa0..0xa4).
fn log(op: u8, regs: [*]u64, stack: [*]u256, mem: [*]u8, w: *const Witness, state: *State) u8 {
    const topic_count: u64 = op - 0xa0;
    const sp = regs[reg_sp];
    if (sp < 2 + topic_count) return mem_ops.haltError(regs, Status.stack_underflow);
    const offset = stack[@intCast(sp - 1)];
    const size = stack[@intCast(sp - 2)];
    const status = chargeRange(regs, mem, 375 + 375 * topic_count, 8, 1, offset, size);
    if (status != Status.running) return status;
    var topics: [4]u256 = undefined;
    var i: u64 = 0;
    while (i < topic_count) : (i += 1) {
        topics[@intCast(i)] = stack[@intCast(sp - 3 - i)];
    }
    const data: []const u8 = if (size == 0) &.{} else mem[@intCast(offset)..][0..@intCast(size)];
    foldLog(&state.logs_hash, w.address, topics[0..@intCast(topic_count)], data);
    state.log_count += 1;
    regs[reg_sp] = sp - 2 - topic_count;
    regs[reg_pc] += 1;
    return Status.running;
}

/// Execute the host opcode `op` the kernel yielded at, or reject it.
pub fn step(op: u8, regs: [*]u64, stack: [*]u256, mem: [*]u8, w: *const Witness, state: *State) u8 {
    return switch (category(op)) {
        .env_read => envRead(op, regs, stack, w),
        .keccak => keccak(regs, stack, mem),
        .storage => state_mod.step(op, regs, stack, state),
        .log => log(op, regs, stack, mem, w, state),
        .account_read, .call_or_selfdestruct, .none => Status.unsupported_host_op,
    };
}

test "host categories partition the 37 Fusaka host opcodes" {
    var counts: [7]usize = @splat(0);
    var served: usize = 0;
    var op: usize = 0;
    while (op < 256) : (op += 1) {
        counts[@backingInt(category(@intCast(op)))] += 1;
        if (supported(@intCast(op))) served += 1;
    }
    try std.testing.expectEqual(@as(usize, 15), counts[@backingInt(Category.env_read)]);
    try std.testing.expectEqual(@as(usize, 1), counts[@backingInt(Category.keccak)]);
    try std.testing.expectEqual(@as(usize, 5), counts[@backingInt(Category.account_read)]);
    try std.testing.expectEqual(@as(usize, 4), counts[@backingInt(Category.storage)]);
    try std.testing.expectEqual(@as(usize, 5), counts[@backingInt(Category.log)]);
    try std.testing.expectEqual(@as(usize, 7), counts[@backingInt(Category.call_or_selfdestruct)]);
    try std.testing.expectEqual(@as(usize, 219), counts[@backingInt(Category.none)]);
    try std.testing.expectEqual(@as(usize, 25), served);
}

test "BLOCKHASH serves only the 256 most recent ancestors" {
    const hashes = [_][32]u8{ @splat(0x11), @splat(0x22) };
    const w = Witness{ .gas = 0, .number = 1000, .block_hashes = &hashes };
    var regs = [_]u64{ 0, 1, 1000, 0, 0, 0, 0, 0, 0, 0 };
    var stack = [_]u256{999};
    try std.testing.expectEqual(Status.running, blockhash(&regs, &stack, &w));
    try std.testing.expectEqual(std.mem.readInt(u256, &hashes[0], .big), stack[0]);
    stack[0] = 998;
    try std.testing.expectEqual(Status.running, blockhash(&regs, &stack, &w));
    try std.testing.expectEqual(std.mem.readInt(u256, &hashes[1], .big), stack[0]);
    stack[0] = 997;
    try std.testing.expectEqual(Status.witness_missing_blockhash, blockhash(&regs, &stack, &w));
    const zero_cases = [_]u256{ 742, 1000, 1001, 743, std.math.maxInt(u256) };
    for (zero_cases) |requested| {
        stack[0] = requested;
        try std.testing.expectEqual(Status.running, blockhash(&regs, &stack, &w));
        try std.testing.expectEqual(@as(u256, 0), stack[0]);
    }
    try std.testing.expectEqual(@as(u64, 1000 - 8 * 20), regs[mem_ops.reg_gas]);
}

test "foldLog commits to address, topics and data" {
    var base: [32]u8 = @splat(0);
    foldLog(&base, @splat(1), &.{ 2, 3 }, "data");
    var other_address: [32]u8 = @splat(0);
    foldLog(&other_address, @splat(9), &.{ 2, 3 }, "data");
    var other_topic: [32]u8 = @splat(0);
    foldLog(&other_topic, @splat(1), &.{ 2, 4 }, "data");
    var other_data: [32]u8 = @splat(0);
    foldLog(&other_data, @splat(1), &.{ 2, 3 }, "dat4");
    try std.testing.expect(!std.mem.eql(u8, &base, &other_address));
    try std.testing.expect(!std.mem.eql(u8, &base, &other_topic));
    try std.testing.expect(!std.mem.eql(u8, &base, &other_data));
}
