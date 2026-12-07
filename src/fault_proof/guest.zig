//! Stateless fault-proof guest: one EVM frame replayed from a witness on the Zean-verified
//! kernel (`src/core/verified_evm.zig`).
//!
//! ```
//!   witness bytes ──decode──▶ Witness ──▶ evmRun (verified kernel, 112 opcodes)
//!                                            │ Status.host_op
//!                                            ▼
//!                                         host.step (25 witness-backed host opcodes)
//!                                            │
//!   Result { claim, gas_left, output, … } ◀──┘
//! ```
//!
//! The guest performs no allocation, no I/O, no syscalls and no indirect calls. Everything
//! it touches lives in a caller-owned `Workspace`, so the same code runs on a host test and
//! inside a `riscv32-freestanding` fault-proof or zkVM program. A run that the guest cannot
//! decide (malformed or incomplete witness, unsupported host opcode) is rejected with an
//! all-zero claim: it never guesses.
const std = @import("std");
const verified_evm = @import("kernel").evm;
pub const host = @import("host.zig");
const state_mod = @import("state.zig");
pub const witness_mod = @import("witness.zig");

pub const Witness = witness_mod.Witness;
pub const Slot = witness_mod.Slot;
pub const State = state_mod.State;
pub const Status = state_mod.Status;
pub const KernelStatus = verified_evm.Status;

const Keccak256 = std.crypto.hash.sha3.Keccak256;

/// Fixed EVM memory capacity: `MemCapAnalysis.maxAlignedMemCap`. With `gas <= witness.max_gas`
/// growth past it is always out of gas, so the guest never reallocates.
pub const mem_cap: usize = 0xFFFFE0;

/// All mutable guest state. About 16.9 MiB; place it in static memory or on the heap.
pub const Workspace = struct {
    regs: [verified_evm.reg_count]u64,
    stack: [verified_evm.stack_limit]u256,
    jumpdests: [witness_mod.max_code_len + 1]u8,
    state: State,
    mem: [mem_cap]u8,
};

/// Outcome of one guest run. `extern` so the RISC-V entry point can return it by pointer.
pub const Result = extern struct {
    /// `KernelStatus` code, or a `Status` reject code (`>= Status.first_reject`).
    status: u8,
    /// 1 when the frame halted with STOP or RETURN.
    success: u8,
    /// 1 when the guest could not decide the frame. `claim` is then all zero.
    rejected: u8,
    /// Opcode at `pc` when the run ended (0 past the end of code).
    opcode: u8,
    log_count: u32,
    pc: u64,
    sp: u64,
    gas_left: u64,
    refund: u64,
    out_offset: u64,
    out_size: u64,
    witness_hash: [32]u8,
    output_hash: [32]u8,
    logs_hash: [32]u8,
    storage_hash: [32]u8,
    /// `keccak256(witness_hash || success || gas_left || refund || output_hash || logs_hash
    /// || storage_hash)`: the value a dispute game or zk verifier compares.
    claim: [32]u8,

    /// RETURN or REVERT data, borrowed from `ws.mem`.
    pub fn output(self: *const Result, ws: *const Workspace) []const u8 {
        return ws.mem[@intCast(self.out_offset)..][0..@intCast(self.out_size)];
    }
};

const empty: [1]u8 = .{0};

fn ptrOrEmpty(bytes: []const u8) [*]const u8 {
    return if (bytes.len == 0) &empty else bytes.ptr;
}

/// Decode `witness_bytes` and load the frame into `ws`.
pub fn begin(witness_bytes: []const u8, ws: *Workspace) witness_mod.DecodeError!Witness {
    const w = try witness_mod.decode(witness_bytes);
    ws.regs = @splat(0);
    ws.regs[verified_evm.reg_gas] = w.gas;
    ws.regs[verified_evm.reg_mem_cap] = mem_cap;
    ws.regs[verified_evm.reg_code_len] = w.code.len;
    ws.regs[verified_evm.reg_calldata_len] = w.calldata.len;
    verified_evm.markJumpDests(ptrOrEmpty(w.code), w.code.len, &ws.jumpdests);
    ws.state.reset(w.slots);
    return w;
}

/// Opcode the frame is stopped at, or null past the end of code.
pub fn opcodeAt(w: *const Witness, ws: *const Workspace) ?u8 {
    const pc = ws.regs[verified_evm.reg_pc];
    return if (pc < w.code.len) w.code[@intCast(pc)] else null;
}

/// Resolve a kernel yield: serve a host opcode, or turn growth past `mem_cap` into out of gas.
fn resolveYield(status: u8, w: *const Witness, ws: *Workspace) u8 {
    if (status == KernelStatus.mem_cap_exceeded) {
        ws.regs[verified_evm.reg_gas] = 0;
        return KernelStatus.out_of_gas;
    }
    if (status != KernelStatus.host_op) return status;
    const op = opcodeAt(w, ws) orelse return Status.unsupported_host_op;
    return host.step(op, &ws.regs, &ws.stack, &ws.mem, w, &ws.state);
}

/// Execute exactly one opcode. Returns `KernelStatus.running` while the frame continues.
pub fn stepOne(w: *const Witness, ws: *Workspace) u8 {
    const status = verified_evm.evmStep(
        &ws.regs,
        &ws.stack,
        &ws.mem,
        ptrOrEmpty(w.code),
        &ws.jumpdests,
        ptrOrEmpty(w.calldata),
        &empty,
    );
    return resolveYield(status, w, ws);
}

/// Run the frame to its halt: the verified `evmRun` loop, re-entered after each host opcode.
fn run(w: *const Witness, ws: *Workspace) u8 {
    // Every host opcode costs at least 2 gas, so `max_gas` re-entries can never be needed.
    var yields: u64 = 0;
    while (yields <= witness_mod.max_gas) : (yields += 1) {
        const yielded = verified_evm.evmRun(
            &ws.regs,
            &ws.stack,
            &ws.mem,
            ptrOrEmpty(w.code),
            &ws.jumpdests,
            ptrOrEmpty(w.calldata),
            &empty,
        );
        const status = resolveYield(yielded, w, ws);
        if (status != KernelStatus.running) return status;
    }
    return Status.step_bound_exceeded;
}

fn hashOf(bytes: []const u8) [32]u8 {
    var digest: [32]u8 = undefined;
    Keccak256.hash(bytes, &digest, .{});
    return digest;
}

/// Commit to the post-state diff: `(key, value)` of every slot whose value changed, ascending.
pub fn storageHash(state: *const State) [32]u8 {
    var hasher = Keccak256.init(.{});
    for (state.slots, 0..) |slot, i| {
        if (state.current[i] == state.original(i)) continue;
        var value: [32]u8 = undefined;
        std.mem.writeInt(u256, &value, state.current[i], .big);
        hasher.update(&slot.key);
        hasher.update(&value);
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return digest;
}

fn claimOf(result: *const Result) [32]u8 {
    var bytes: [8]u8 = undefined;
    var hasher = Keccak256.init(.{});
    hasher.update(&result.witness_hash);
    hasher.update(&[1]u8{result.success});
    std.mem.writeInt(u64, &bytes, result.gas_left, .big);
    hasher.update(&bytes);
    std.mem.writeInt(u64, &bytes, result.refund, .big);
    hasher.update(&bytes);
    hasher.update(&result.output_hash);
    hasher.update(&result.logs_hash);
    hasher.update(&result.storage_hash);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return digest;
}

fn rejection(status: u8, witness_hash: [32]u8) Result {
    var result = std.mem.zeroes(Result);
    result.status = status;
    result.rejected = 1;
    result.witness_hash = witness_hash;
    return result;
}

/// Build the `Result` of a frame that ended with `status`.
pub fn finish(witness_bytes: []const u8, w: *const Witness, ws: *Workspace, status: u8) Result {
    var result = rejection(status, hashOf(witness_bytes));
    result.opcode = opcodeAt(w, ws) orelse 0;
    result.pc = ws.regs[verified_evm.reg_pc];
    result.sp = ws.regs[verified_evm.reg_sp];
    if (status >= Status.first_reject or status == KernelStatus.running) return result;
    result.rejected = 0;
    result.gas_left = ws.regs[verified_evm.reg_gas];
    if (status == KernelStatus.ret or status == KernelStatus.revert) {
        result.out_offset = ws.regs[verified_evm.reg_out_offset];
        result.out_size = ws.regs[verified_evm.reg_out_size];
    }
    result.output_hash = hashOf(result.output(ws));
    if (status == KernelStatus.stop or status == KernelStatus.ret) {
        result.success = 1;
        result.refund = ws.state.refund;
        result.log_count = ws.state.log_count;
        result.logs_hash = ws.state.logs_hash;
    } else {
        // A reverted or failed frame keeps no storage write, log or refund.
        ws.state.reset(w.slots);
    }
    result.storage_hash = storageHash(&ws.state);
    result.claim = claimOf(&result);
    return result;
}

/// Replay the frame described by `witness_bytes` and return its claim.
pub fn execute(witness_bytes: []const u8, ws: *Workspace) Result {
    const w = begin(witness_bytes, ws) catch |err| switch (err) {
        error.Truncated,
        error.BadMagic,
        error.BadVersion,
        error.GasAboveProvenBound,
        error.CodeTooLarge,
        error.TooManySlots,
        error.TooManyBlockHashes,
        error.TrailingBytes,
        error.UnsortedSlots,
        => return rejection(Status.witness_malformed, hashOf(witness_bytes)),
    };
    return finish(witness_bytes, &w, ws, run(&w, ws));
}

fn word(value: u8) [32]u8 {
    var bytes: [32]u8 = @splat(0);
    bytes[31] = value;
    return bytes;
}

test "guest executes a pure frame and commits to its output" {
    const ws = try std.testing.allocator.create(Workspace);
    defer std.testing.allocator.destroy(ws);
    // PUSH1 7, PUSH1 35, ADD, PUSH0, MSTORE, PUSH1 32, PUSH0, RETURN
    const code = [_]u8{ 0x60, 0x07, 0x60, 0x23, 0x01, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 };
    var buffer: [512]u8 = undefined;
    const len = try witness_mod.encode(.{ .gas = 100_000, .code = &code }, &buffer);
    const result = execute(buffer[0..len], ws);
    try std.testing.expectEqual(KernelStatus.ret, result.status);
    try std.testing.expectEqual(@as(u8, 1), result.success);
    try std.testing.expectEqual(@as(u8, 0), result.rejected);
    try std.testing.expectEqualSlices(u8, &word(42), result.output(ws));
    try std.testing.expectEqual(@as(u64, 100_000 - 3 - 3 - 3 - 2 - 6 - 3 - 2), result.gas_left);
    try std.testing.expectEqualSlices(u8, &hashOf(buffer[0..len]), &result.witness_hash);
    try std.testing.expectEqualSlices(u8, &hashOf(&word(42)), &result.output_hash);
    // Determinism: the same witness yields the same claim on a dirty workspace.
    const again = execute(buffer[0..len], ws);
    try std.testing.expectEqualSlices(u8, &result.claim, &again.claim);
}

test "guest serves storage, env, keccak and log host opcodes from the witness" {
    const ws = try std.testing.allocator.create(Workspace);
    defer std.testing.allocator.destroy(ws);
    const code = [_]u8{
        0x60, 0x01, 0x54, // SLOAD(1) -> 9 (cold, 2100)
        0x34, 0x01, // CALLVALUE + 9 -> 14
        0x60, 0x01, 0x55, // SSTORE(1, 14) (warm reset, 2900)
        0x5f, 0x5f, 0x20, // KECCAK256(0, 0)
        0x5f, 0x52, // MSTORE(0, hash)
        0x60, 0x20, 0x5f, 0xa0, // LOG0(0, 32)
        0x00,
    };
    const slots = [_]Slot{.{ .key = word(1), .value = word(9) }};
    var buffer: [512]u8 = undefined;
    const len = try witness_mod.encode(.{ .gas = 100_000, .code = &code, .value = 5, .slots = &slots }, &buffer);
    const result = execute(buffer[0..len], ws);
    try std.testing.expectEqual(KernelStatus.stop, result.status);
    try std.testing.expectEqual(@as(u8, 1), result.success);
    try std.testing.expectEqual(@as(u32, 1), result.log_count);
    try std.testing.expectEqual(@as(u256, 14), ws.state.current[0]);
    const used: u64 = (3 + 2100) + (2 + 3) + (3 + 2900) + (2 + 2 + 30) + (2 + 3 + 3) + (3 + 2 + 375 + 256);
    try std.testing.expectEqual(100_000 - used, result.gas_left);

    var expected_logs: [32]u8 = @splat(0);
    host.foldLog(&expected_logs, @splat(0), &.{}, &hashOf(""));
    try std.testing.expectEqualSlices(u8, &expected_logs, &result.logs_hash);
    var slot_diff: [64]u8 = undefined;
    @memcpy(slot_diff[0..32], &word(1));
    @memcpy(slot_diff[32..64], &word(14));
    try std.testing.expectEqualSlices(u8, &hashOf(&slot_diff), &result.storage_hash);
}

test "guest discards writes, logs and refunds of a reverted frame" {
    const ws = try std.testing.allocator.create(Workspace);
    defer std.testing.allocator.destroy(ws);
    // SSTORE(1, 0) (clears, refund 4800), LOG0(0, 0), REVERT(0, 0)
    const code = [_]u8{ 0x5f, 0x60, 0x01, 0x55, 0x5f, 0x5f, 0xa0, 0x5f, 0x5f, 0xfd };
    const slots = [_]Slot{.{ .key = word(1), .value = word(9) }};
    var buffer: [512]u8 = undefined;
    const len = try witness_mod.encode(.{ .gas = 100_000, .code = &code, .slots = &slots }, &buffer);
    const result = execute(buffer[0..len], ws);
    try std.testing.expectEqual(KernelStatus.revert, result.status);
    try std.testing.expectEqual(@as(u8, 0), result.success);
    try std.testing.expectEqual(@as(u8, 0), result.rejected);
    try std.testing.expectEqual(@as(u64, 0), result.refund);
    try std.testing.expectEqual(@as(u32, 0), result.log_count);
    try std.testing.expectEqualSlices(u8, &hashOf(""), &result.storage_hash);
    try std.testing.expectEqualSlices(u8, &@as([32]u8, @splat(0)), &result.logs_hash);
}

test "guest rejects what it cannot decide with an all-zero claim" {
    const ws = try std.testing.allocator.create(Workspace);
    defer std.testing.allocator.destroy(ws);
    const zero: [32]u8 = @splat(0);
    var buffer: [512]u8 = undefined;

    const malformed = execute("not a witness", ws);
    try std.testing.expectEqual(Status.witness_malformed, malformed.status);
    try std.testing.expectEqual(@as(u8, 1), malformed.rejected);
    try std.testing.expectEqualSlices(u8, &zero, &malformed.claim);

    // SLOAD(1) with no slot in the witness.
    var len = try witness_mod.encode(.{ .gas = 100_000, .code = &.{ 0x60, 0x01, 0x54, 0x00 } }, &buffer);
    const missing = execute(buffer[0..len], ws);
    try std.testing.expectEqual(Status.witness_missing_slot, missing.status);
    try std.testing.expectEqual(@as(u8, 1), missing.rejected);
    try std.testing.expectEqual(@as(u64, 2), missing.pc);
    try std.testing.expectEqual(@as(u8, 0x54), missing.opcode);
    try std.testing.expectEqualSlices(u8, &zero, &missing.claim);

    // BALANCE needs another account: outside the single-frame witness.
    len = try witness_mod.encode(.{ .gas = 100_000, .code = &.{ 0x5f, 0x31, 0x00 } }, &buffer);
    const unsupported = execute(buffer[0..len], ws);
    try std.testing.expectEqual(Status.unsupported_host_op, unsupported.status);
    try std.testing.expectEqual(@as(u8, 1), unsupported.rejected);
    try std.testing.expectEqual(@as(u8, 0x31), unsupported.opcode);
    try std.testing.expectEqualSlices(u8, &zero, &unsupported.claim);
}

test "guest turns memory growth past the fixed buffer into out of gas" {
    const ws = try std.testing.allocator.create(Workspace);
    defer std.testing.allocator.destroy(ws);
    // MSTORE(0x1000000, 0): one word past the 16 MiB buffer.
    const code = [_]u8{ 0x5f, 0x63, 0x01, 0x00, 0x00, 0x00, 0x52, 0x00 };
    var buffer: [512]u8 = undefined;
    const len = try witness_mod.encode(.{ .gas = witness_mod.max_gas, .code = &code }, &buffer);
    const result = execute(buffer[0..len], ws);
    try std.testing.expectEqual(KernelStatus.out_of_gas, result.status);
    try std.testing.expectEqual(@as(u8, 0), result.rejected);
    try std.testing.expectEqual(@as(u64, 0), result.gas_left);
}

test "stepOne and execute agree on the final state" {
    const ws = try std.testing.allocator.create(Workspace);
    defer std.testing.allocator.destroy(ws);
    // Sum 10..1 in a JUMPI loop, then RETURN the sum.
    const code = [_]u8{
        0x5f, 0x60, 0x0a, 0x5b, 0x80, 0x91, 0x01, 0x90, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x03, 0x57,
        0x50, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3,
    };
    var buffer: [512]u8 = undefined;
    const len = try witness_mod.encode(.{ .gas = 100_000, .code = &code }, &buffer);
    const whole = execute(buffer[0..len], ws);
    const w = try begin(buffer[0..len], ws);
    var status: u8 = KernelStatus.running;
    var steps: usize = 0;
    while (status == KernelStatus.running) : (steps += 1) status = stepOne(&w, ws);
    const stepped = finish(buffer[0..len], &w, ws, status);
    try std.testing.expectEqual(@as(usize, 2 + 10 * 11 + 6), steps);
    try std.testing.expectEqualSlices(u8, &word(55), stepped.output(ws));
    try std.testing.expectEqualSlices(u8, &whole.claim, &stepped.claim);
}
