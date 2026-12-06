//! Zean-verifiable flat-buffer memory, register, and data-copy helpers for `verified_evm.zig`.
//!
//! Separated from `verified_evm.zig` so every file stays concise and every `noinline` helper
//! remains well below Zean's per-function AIR instruction budget.
const verified_ops = @import("verified_ops.zig");
const evm_ops = @import("verified_evm_ops.zig");

/// Register indices inside `regs: [*]u64`.
pub const reg_pc: usize = 0;
pub const reg_sp: usize = 1;
pub const reg_gas: usize = 2;
pub const reg_mem_len: usize = 3;
pub const reg_mem_cap: usize = 4;
pub const reg_code_len: usize = 5;
pub const reg_calldata_len: usize = 6;
pub const reg_returndata_len: usize = 7;
pub const reg_out_offset: usize = 8;
pub const reg_out_size: usize = 9;
pub const reg_count: usize = 10;

pub const stack_limit: u64 = 1024;

/// Result status codes of `evmStep` / `evmRun` (plain `u8` for Zean AIR compatibility).
pub const Status = struct {
    pub const running: u8 = 0;
    pub const stop: u8 = 1;
    pub const ret: u8 = 2;
    pub const revert: u8 = 3;
    pub const out_of_gas: u8 = 4;
    pub const stack_underflow: u8 = 5;
    pub const stack_overflow: u8 = 6;
    pub const invalid_jump: u8 = 7;
    pub const invalid_opcode: u8 = 8;
    pub const out_of_bounds: u8 = 9;
    pub const host_op: u8 = 10;
    pub const mem_cap_exceeded: u8 = 11;
};

/// Exceptional halt helper: exhausts remaining gas per Yellow Paper §9.4.
pub noinline fn haltError(regs: [*]u64, status: u8) u8 {
    regs[reg_gas] = 0;
    return status;
}

/// Deduct `cost` gas or trigger an `out_of_gas` exceptional halt.
pub noinline fn chargeGas(regs: [*]u64, cost: u64) bool {
    if (regs[reg_gas] < cost) {
        regs[reg_gas] = 0;
        return false;
    }
    regs[reg_gas] -= cost;
    return true;
}

/// Expand memory to cover `[offset, offset + size)` when `size > 0`, charging `base_cost`
/// plus Yellow Paper quadratic memory growth gas, and zero-filling newly exposed bytes.
/// Returns `Status.mem_cap_exceeded` without mutating state if the target exceeds `regs[reg_mem_cap]`.
pub noinline fn chargeGasAndGrowMem(
    regs: [*]u64,
    mem: [*]u8,
    base_cost: u64,
    offset: u256,
    size: u256,
) u8 {
    const cur_len: u64 = regs[reg_mem_len];
    const cap: u64 = regs[reg_mem_cap];
    var new_len: u64 = cur_len;
    var growth_cost: u64 = 0;
    if (size != 0) {
        if (offset > cap or size > cap - @as(u64, @intCast(offset))) {
            return Status.mem_cap_exceeded;
        }
        const end_u64: u64 = @as(u64, @intCast(offset)) + @as(u64, @intCast(size));
        const aligned: u64 = verified_ops.alignUp32(@intCast(end_u64));
        if (aligned > cap) return Status.mem_cap_exceeded;
        if (aligned > cur_len) {
            growth_cost = evm_ops.evmMemoryExpansionCost(@intCast(cur_len), @intCast(aligned));
            new_len = aligned;
        }
    }
    if (base_cost > regs[reg_gas] or growth_cost > regs[reg_gas] - base_cost) {
        return haltError(regs, Status.out_of_gas);
    }
    regs[reg_gas] -= base_cost + growth_cost;
    var i: usize = @intCast(cur_len);
    const end_i: usize = @intCast(new_len);
    while (i < end_i) : (i += 1) {
        mem[i] = 0;
    }
    regs[reg_mem_len] = new_len;
    return Status.running;
}

/// Read `n` bytes (`0 <= n <= 32`) big-endian from `buf[0..buf_len]` at `start`, zero-padded past end.
pub noinline fn loadBeWord(buf: [*]const u8, buf_len: u64, start: u64, n: u64) u256 {
    var acc: u256 = 0;
    var i: u64 = 0;
    while (i < n) : (i += 1) {
        var b: u8 = 0;
        if (start < buf_len and i < buf_len - start) {
            b = buf[@intCast(start + i)];
        }
        acc = (acc << 8) | @as(u256, b);
    }
    return acc;
}

/// Store a 256-bit word big-endian into `mem[offset..offset+32]`.
pub noinline fn storeBeWord(mem: [*]u8, offset: u64, value: u256) void {
    var i: u64 = 0;
    while (i < 32) : (i += 1) {
        const shift: u8 = @intCast((31 - i) * 8);
        const byte_u256: u256 = (value >> shift) & 0xFF;
        mem[@intCast(offset + i)] = @intCast(byte_u256);
    }
}

/// Copy `size` bytes from `src[0..src_len]` at `src_off` into `dst[dst_off..]`, zero-padded.
pub noinline fn copyFromBufZeroPadded(
    dst: [*]u8,
    dst_off: u64,
    src: [*]const u8,
    src_len: u64,
    src_off: u256,
    size: u64,
) void {
    var i: u64 = 0;
    var b: u8 = 0;
    while (i < size) : (i += 1) {
        b = 0;
        if (src_off < src_len) {
            const so: u64 = @intCast(src_off);
            if (i < src_len - so) {
                b = src[@intCast(so + i)];
            }
        }
        dst[@intCast(dst_off + i)] = b;
    }
}

/// Copy `size` bytes inside `mem` from `src_off` to `dst_off`, preserving overlap semantics (MCOPY).
pub noinline fn memmoveBytes(mem: [*]u8, dst_off: u64, src_off: u64, size: u64) void {
    if (size == 0 or dst_off == src_off) return;
    if (dst_off < src_off) {
        var i: u64 = 0;
        while (i < size) : (i += 1) {
            mem[@intCast(dst_off + i)] = mem[@intCast(src_off + i)];
        }
    } else {
        var i: u64 = size;
        while (i > 0) {
            i -= 1;
            mem[@intCast(dst_off + i)] = mem[@intCast(src_off + i)];
        }
    }
}

/// Execute `MCOPY` (0x5e, EIP-5656) with dual-range memory growth and overlap-safe copy.
pub noinline fn stepMcopy(regs: [*]u64, stack: [*]u256, mem: [*]u8) u8 {
    const sp = regs[reg_sp];
    if (sp < 3) return haltError(regs, Status.stack_underflow);
    const dst = stack[@intCast(sp - 1)];
    const src = stack[@intCast(sp - 2)];
    const len = stack[@intCast(sp - 3)];
    if (len == 0) {
        if (!chargeGas(regs, 3)) return Status.out_of_gas;
        regs[reg_sp] = sp - 3;
        regs[reg_pc] += 1;
        return Status.running;
    }
    const max_off = if (dst > src) dst else src;
    const cap = regs[reg_mem_cap];
    if (len > cap) return Status.mem_cap_exceeded;
    const len_u32: u32 = @intCast(len);
    const copy_cost: u64 = 3 + 3 * verified_ops.memoryWordCountFast(len_u32);
    const st = chargeGasAndGrowMem(regs, mem, copy_cost, max_off, len);
    if (st != Status.running) return st;
    memmoveBytes(mem, @intCast(dst), @intCast(src), @intCast(len));
    regs[reg_sp] = sp - 3;
    regs[reg_pc] += 1;
    return Status.running;
}

/// Execute memory opcodes `MLOAD`, `MSTORE`, `MSTORE8`, `MCOPY`, `RETURN`, `REVERT`.
pub noinline fn stepMemory(op: u8, regs: [*]u64, stack: [*]u256, mem: [*]u8) u8 {
    const sp = regs[reg_sp];
    if (op == 0x51) {
        if (sp < 1) return haltError(regs, Status.stack_underflow);
        const start = stack[@intCast(sp - 1)];
        const st = chargeGasAndGrowMem(regs, mem, 3, start, 32);
        if (st != Status.running) return st;
        stack[@intCast(sp - 1)] = loadBeWord(mem, regs[reg_mem_len], @intCast(start), 32);
        regs[reg_pc] += 1;
        return Status.running;
    }
    if (op == 0x52 or op == 0x53) {
        if (sp < 2) return haltError(regs, Status.stack_underflow);
        const start = stack[@intCast(sp - 1)];
        const val = stack[@intCast(sp - 2)];
        const sz: u256 = if (op == 0x52) 32 else 1;
        const st = chargeGasAndGrowMem(regs, mem, 3, start, sz);
        if (st != Status.running) return st;
        if (op == 0x52) {
            storeBeWord(mem, @intCast(start), val);
        } else {
            mem[@intCast(start)] = @intCast(val & 0xFF);
        }
        regs[reg_sp] = sp - 2;
        regs[reg_pc] += 1;
        return Status.running;
    }
    if (op == 0x5e) return stepMcopy(regs, stack, mem);
    if (sp < 2) return haltError(regs, Status.stack_underflow);
    const start = stack[@intCast(sp - 1)];
    const size = stack[@intCast(sp - 2)];
    const st = chargeGasAndGrowMem(regs, mem, 0, start, size);
    if (st != Status.running) return st;
    regs[reg_sp] = sp - 2;
    regs[reg_out_offset] = if (size == 0) 0 else @intCast(start);
    regs[reg_out_size] = @intCast(size);
    return if (op == 0xf3) Status.ret else Status.revert;
}

/// Execute calldata, code, and returndata instructions (`0x35..0x39`, `0x3d`, `0x3e`).
pub noinline fn stepDataOps(
    op: u8,
    regs: [*]u64,
    stack: [*]u256,
    mem: [*]u8,
    code: [*]const u8,
    calldata: [*]const u8,
    returndata: [*]const u8,
) u8 {
    const sp = regs[reg_sp];
    if (op == 0x36 or op == 0x38 or op == 0x3d) {
        if (!chargeGas(regs, 2)) return Status.out_of_gas;
        if (sp >= stack_limit) return haltError(regs, Status.stack_overflow);
        stack[@intCast(sp)] = switch (op) {
            0x36 => @as(u256, regs[reg_calldata_len]),
            0x38 => @as(u256, regs[reg_code_len]),
            else => @as(u256, regs[reg_returndata_len]),
        };
        regs[reg_sp] = sp + 1;
        regs[reg_pc] += 1;
        return Status.running;
    }
    if (op == 0x35) {
        if (sp < 1) return haltError(regs, Status.stack_underflow);
        if (!chargeGas(regs, 3)) return Status.out_of_gas;
        const start = stack[@intCast(sp - 1)];
        const cd_len = regs[reg_calldata_len];
        stack[@intCast(sp - 1)] = if (start >= cd_len)
            0
        else
            loadBeWord(calldata, cd_len, @intCast(start), 32);
        regs[reg_pc] += 1;
        return Status.running;
    }
    if (sp < 3) return haltError(regs, Status.stack_underflow);
    const dst = stack[@intCast(sp - 1)];
    const src_off = stack[@intCast(sp - 2)];
    const size = stack[@intCast(sp - 3)];
    const words: u64 = if (size == 0)
        0
    else if (size > regs[reg_mem_cap])
        return Status.mem_cap_exceeded
    else
        verified_ops.memoryWordCountFast(@intCast(size));
    const st = chargeGasAndGrowMem(regs, mem, 3 + 3 * words, dst, size);
    if (st != Status.running) return st;
    const rd_len = regs[reg_returndata_len];
    if (op == 0x3e) {
        if (src_off > rd_len or size > rd_len - @as(u64, @intCast(src_off))) {
            return haltError(regs, Status.out_of_bounds);
        }
    }
    if (size != 0) {
        const src_ptr = if (op == 0x37) calldata else if (op == 0x39) code else returndata;
        const src_len = if (op == 0x37) regs[reg_calldata_len] else if (op == 0x39) regs[reg_code_len] else rd_len;
        copyFromBufZeroPadded(mem, @intCast(dst), src_ptr, src_len, src_off, @intCast(size));
    }
    regs[reg_sp] = sp - 3;
    regs[reg_pc] += 1;
    return Status.running;
}

const std = @import("std");
const testing = std.testing;

test "verified_evm_mem: haltError, chargeGas, and chargeGasAndGrowMem bounds & zero-fill" {
    var regs: [reg_count]u64 = @splat(0);
    regs[reg_gas] = 100;
    regs[reg_mem_cap] = 128;
    var mem: [128]u8 = @splat(0xAA);

    try testing.expect(chargeGas(&regs, 40));
    try testing.expectEqual(@as(u64, 60), regs[reg_gas]);
    try testing.expect(!chargeGas(&regs, 61));
    try testing.expectEqual(@as(u64, 0), regs[reg_gas]);

    regs[reg_gas] = 50;
    try testing.expectEqual(Status.invalid_jump, haltError(&regs, Status.invalid_jump));
    try testing.expectEqual(@as(u64, 0), regs[reg_gas]);

    // Size 0 never expands memory even for huge offset.
    regs[reg_gas] = 100;
    try testing.expectEqual(Status.running, chargeGasAndGrowMem(&regs, &mem, 3, std.math.maxInt(u256), 0));
    try testing.expectEqual(@as(u64, 0), regs[reg_mem_len]);
    try testing.expectEqual(@as(u64, 97), regs[reg_gas]);

    // Grow to 33 bytes -> rounds up to 64 bytes (2 words, growth gas = 6), zero-fills [0..64).
    try testing.expectEqual(Status.running, chargeGasAndGrowMem(&regs, &mem, 3, 1, 32));
    try testing.expectEqual(@as(u64, 64), regs[reg_mem_len]);
    try testing.expectEqual(@as(u64, 97 - 3 - 6), regs[reg_gas]);
    for (mem[0..64]) |b| try testing.expectEqual(@as(u8, 0), b);
    try testing.expectEqual(@as(u8, 0xAA), mem[64]);

    // Exceeding mem_cap returns mem_cap_exceeded without mutating gas or mem_len.
    const gas_before = regs[reg_gas];
    try testing.expectEqual(Status.mem_cap_exceeded, chargeGasAndGrowMem(&regs, &mem, 3, 100, 32));
    try testing.expectEqual(gas_before, regs[reg_gas]);
    try testing.expectEqual(@as(u64, 64), regs[reg_mem_len]);

    // Insufficient gas for base + growth returns out_of_gas and zeroes gas without growing mem_len.
    regs[reg_gas] = 5;
    try testing.expectEqual(Status.out_of_gas, chargeGasAndGrowMem(&regs, &mem, 3, 96, 32));
    try testing.expectEqual(@as(u64, 0), regs[reg_gas]);
    try testing.expectEqual(@as(u64, 64), regs[reg_mem_len]);
}

test "verified_evm_mem: loadBeWord, storeBeWord, copyFromBufZeroPadded, and memmoveBytes overlap" {
    var mem: [64]u8 = @splat(0);
    const val: u256 = 0x0102030405060708_1112131415161718_2122232425262728_3132333435363738;
    storeBeWord(&mem, 0, val);
    try testing.expectEqual(val, loadBeWord(&mem, mem.len, 0, 32));
    // Partial read past end zero-pads trailing bytes.
    try testing.expectEqual(@as(u256, 0x37380000), loadBeWord(&mem, 32, 30, 4));
    try testing.expectEqual(@as(u256, 0), loadBeWord(&mem, 32, 32, 32));

    // copyFromBufZeroPadded with partial tail & out-of-bounds offset.
    const src = [_]u8{ 0xde, 0xad, 0xbe, 0xef };
    var dst: [8]u8 = @splat(0xff);
    copyFromBufZeroPadded(&dst, 0, &src, src.len, 2, 6);
    try testing.expectEqualSlices(u8, &[_]u8{ 0xbe, 0xef, 0, 0, 0, 0 }, dst[0..6]);
    copyFromBufZeroPadded(&dst, 0, &src, src.len, std.math.maxInt(u256), 4);
    try testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 0, 0 }, dst[0..4]);

    // memmoveBytes overlapping forward (dst > src) and backward (dst < src).
    var buf = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    memmoveBytes(&buf, 2, 0, 4); // [1, 2, 1, 2, 3, 4, 7, 8]
    try testing.expectEqualSlices(u8, &[_]u8{ 1, 2, 1, 2, 3, 4, 7, 8 }, &buf);
    memmoveBytes(&buf, 0, 2, 4); // [1, 2, 3, 4, 3, 4, 7, 8]
    try testing.expectEqualSlices(u8, &[_]u8{ 1, 2, 3, 4, 3, 4, 7, 8 }, &buf);
}

test "verified_evm_mem: stepMemory (MSTORE/MLOAD/MSTORE8/MCOPY/RETURN/REVERT) and stepDataOps" {
    var regs: [reg_count]u64 = @splat(0);
    var stack: [16]u256 = @splat(0);
    var mem: [256]u8 = @splat(0);
    const code = [_]u8{ 0x60, 0x01, 0x60, 0x02, 0x01, 0x00 };
    const calldata = [_]u8{ 0xca, 0xfe, 0xba, 0xbe };
    const returndata = [_]u8{ 0xaa, 0xbb, 0xcc };

    regs[reg_gas] = 10_000;
    regs[reg_mem_cap] = mem.len;
    regs[reg_code_len] = code.len;
    regs[reg_calldata_len] = calldata.len;
    regs[reg_returndata_len] = returndata.len;

    // Stack underflow on MLOAD / MSTORE / MCOPY / RETURN.
    try testing.expectEqual(Status.stack_underflow, stepMemory(0x51, &regs, &stack, &mem));
    regs[reg_gas] = 10_000;
    try testing.expectEqual(Status.stack_underflow, stepMemory(0x5e, &regs, &stack, &mem));

    // MSTORE(0, 0xdeadbeef), MSTORE8(31, 0x42), MLOAD(0) -> 0xdeadbe42.
    regs[reg_gas] = 10_000;
    stack[0] = 0xdeadbeef;
    stack[1] = 0;
    regs[reg_sp] = 2;
    try testing.expectEqual(Status.running, stepMemory(0x52, &regs, &stack, &mem));
    try testing.expectEqual(@as(u64, 0), regs[reg_sp]);

    stack[0] = 0x142;
    stack[1] = 31;
    regs[reg_sp] = 2;
    try testing.expectEqual(Status.running, stepMemory(0x53, &regs, &stack, &mem));

    stack[0] = 0;
    regs[reg_sp] = 1;
    try testing.expectEqual(Status.running, stepMemory(0x51, &regs, &stack, &mem));
    try testing.expectEqual(@as(u256, 0xdeadbe42), stack[0]);

    // MCOPY(dst=32, src=0, len=32), then RETURN(32, 32).
    stack[0] = 32; // len
    stack[1] = 0; // src
    stack[2] = 32; // dst
    regs[reg_sp] = 3;
    try testing.expectEqual(Status.running, stepMemory(0x5e, &regs, &stack, &mem));
    try testing.expectEqual(@as(u256, 0xdeadbe42), loadBeWord(&mem, regs[reg_mem_len], 32, 32));

    stack[0] = 32; // size
    stack[1] = 32; // offset
    regs[reg_sp] = 2;
    try testing.expectEqual(Status.ret, stepMemory(0xf3, &regs, &stack, &mem));
    try testing.expectEqual(@as(u64, 32), regs[reg_out_offset]);
    try testing.expectEqual(@as(u64, 32), regs[reg_out_size]);

    // stepDataOps: CALLDATASIZE, CALLDATALOAD, RETURNDATASIZE, RETURNDATACOPY (ok + OOB wraparound).
    regs[reg_sp] = 0;
    try testing.expectEqual(Status.running, stepDataOps(0x36, &regs, &stack, &mem, &code, &calldata, &returndata));
    try testing.expectEqual(@as(u256, calldata.len), stack[0]);

    stack[0] = 0;
    regs[reg_sp] = 1;
    try testing.expectEqual(Status.running, stepDataOps(0x35, &regs, &stack, &mem, &code, &calldata, &returndata));
    try testing.expectEqual(@as(u256, 0xcafebabe) << (28 * 8), stack[0]);

    // RETURNDATACOPY ok: dst=64, src_off=0, size=3
    stack[0] = 3;
    stack[1] = 0;
    stack[2] = 64;
    regs[reg_sp] = 3;
    try testing.expectEqual(Status.running, stepDataOps(0x3e, &regs, &stack, &mem, &code, &calldata, &returndata));
    try testing.expectEqualSlices(u8, &returndata, mem[64..67]);

    // RETURNDATACOPY OOB: src_off=2, size=2 (> 3) -> out_of_bounds with 0 gas.
    stack[0] = 2;
    stack[1] = 2;
    stack[2] = 64;
    regs[reg_sp] = 3;
    try testing.expectEqual(
        Status.out_of_bounds,
        stepDataOps(0x3e, &regs, &stack, &mem, &code, &calldata, &returndata),
    );
    try testing.expectEqual(@as(u64, 0), regs[reg_gas]);
}
