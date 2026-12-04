//! Zean-verifiable non-JIT EVM frame execution core matching `EthLib.Execution.Evm` (Fusaka/Osaka).
//!
//! Operates on caller-owned flat buffers with zero heap allocation, zero `*anyopaque`,
//! zero indirect function pointers, and zero panics so Zean (`okcontract/zean`) can lift
//! the actual compiled Zig 0.17.1 AIR directly into Lean 4 (`nested-calls` / `call-machine`)
//! and prove step-by-step refinement against `ethereum/EthLib` (`EthLib.Execution.Evm.step`).
//!
//! Host/state/crypto/subcall opcodes return `Status.host_op` without mutating frame state
//! so the enclosing `Evm` handles them cleanly across an explicit, auditable boundary.
const std = @import("std");
const evm_ops = @import("verified_evm_ops.zig");
const mem_ops = @import("verified_evm_mem.zig");

pub const reg_pc = mem_ops.reg_pc;
pub const reg_sp = mem_ops.reg_sp;
pub const reg_gas = mem_ops.reg_gas;
pub const reg_mem_len = mem_ops.reg_mem_len;
pub const reg_mem_cap = mem_ops.reg_mem_cap;
pub const reg_code_len = mem_ops.reg_code_len;
pub const reg_calldata_len = mem_ops.reg_calldata_len;
pub const reg_returndata_len = mem_ops.reg_returndata_len;
pub const reg_out_offset = mem_ops.reg_out_offset;
pub const reg_out_size = mem_ops.reg_out_size;
pub const reg_count = mem_ops.reg_count;
pub const stack_limit = mem_ops.stack_limit;
pub const Status = mem_ops.Status;

const haltError = mem_ops.haltError;
const chargeGas = mem_ops.chargeGas;
const loadBeWord = mem_ops.loadBeWord;

noinline fn opSdiv(x: u256, y: u256) u256 {
    return evm_ops.evmSdiv(x, y);
}
noinline fn opSmod(x: u256, y: u256) u256 {
    return evm_ops.evmSmod(x, y);
}
noinline fn opAddmod(x: u256, y: u256, m: u256) u256 {
    return evm_ops.evmAddmod(x, y, m);
}
noinline fn opMulmod(x: u256, y: u256, m: u256) u256 {
    return evm_ops.evmMulmod(x, y, m);
}
noinline fn opExp(base: u256, exponent: u256) u256 {
    return evm_ops.evmExp(base, exponent);
}
noinline fn opExpByteLen(exponent: u256) u64 {
    return evm_ops.evmExpByteLen(exponent);
}
noinline fn opSignextend(byte_idx: u256, val: u256) u256 {
    return evm_ops.evmSignextend(byte_idx, val);
}
noinline fn opClz(x: u256) u256 {
    return evm_ops.evmClz(x);
}
noinline fn opSar(shift: u256, value: u256) u256 {
    return evm_ops.evmSar(shift, value);
}

/// Execute basic arithmetic opcodes `0x01..0x07` (`ADD`, `MUL`, `SUB`, `DIV`, `SDIV`, `MOD`, `SMOD`).
noinline fn stepArithBasic(op: u8, regs: [*]u64, stack: [*]u256) u8 {
    const sp = regs[reg_sp];
    if (sp < 2) return haltError(regs, Status.stack_underflow);
    const x = stack[@intCast(sp - 1)];
    const y = stack[@intCast(sp - 2)];
    const cost: u64 = if (op == 0x01 or op == 0x03) 3 else 5;
    if (!chargeGas(regs, cost)) return Status.out_of_gas;
    const res: u256 = switch (op) {
        0x01 => evm_ops.evmAdd(x, y),
        0x02 => evm_ops.evmMul(x, y),
        0x03 => evm_ops.evmSub(x, y),
        0x04 => evm_ops.evmDiv(x, y),
        0x05 => opSdiv(x, y),
        0x06 => evm_ops.evmMod(x, y),
        else => opSmod(x, y),
    };
    stack[@intCast(sp - 2)] = res;
    regs[reg_sp] = sp - 1;
    regs[reg_pc] += 1;
    return Status.running;
}

/// Execute extended arithmetic opcodes `0x08..0x0b` (`ADDMOD`, `MULMOD`, `EXP`, `SIGNEXTEND`).
noinline fn stepArithExt(op: u8, regs: [*]u64, stack: [*]u256) u8 {
    const sp = regs[reg_sp];
    if (op == 0x08 or op == 0x09) {
        if (sp < 3) return haltError(regs, Status.stack_underflow);
        if (!chargeGas(regs, 8)) return Status.out_of_gas;
        const x = stack[@intCast(sp - 1)];
        const y = stack[@intCast(sp - 2)];
        const m = stack[@intCast(sp - 3)];
        stack[@intCast(sp - 3)] = if (op == 0x08) opAddmod(x, y, m) else opMulmod(x, y, m);
        regs[reg_sp] = sp - 2;
        regs[reg_pc] += 1;
        return Status.running;
    }
    if (sp < 2) return haltError(regs, Status.stack_underflow);
    const x = stack[@intCast(sp - 1)];
    const y = stack[@intCast(sp - 2)];
    const cost: u64 = if (op == 0x0a) 10 + 50 * opExpByteLen(y) else 5;
    if (!chargeGas(regs, cost)) return Status.out_of_gas;
    stack[@intCast(sp - 2)] = if (op == 0x0a) opExp(x, y) else opSignextend(x, y);
    regs[reg_sp] = sp - 1;
    regs[reg_pc] += 1;
    return Status.running;
}

/// Execute comparison and bitwise opcodes `0x10..0x1e` (including EIP-7939 CLZ).
noinline fn stepCmpBitwise(op: u8, regs: [*]u64, stack: [*]u256) u8 {
    const sp = regs[reg_sp];
    if (op == 0x15 or op == 0x19 or op == 0x1e) {
        if (sp < 1) return haltError(regs, Status.stack_underflow);
        const cost: u64 = if (op == 0x1e) 5 else 3;
        if (!chargeGas(regs, cost)) return Status.out_of_gas;
        const x = stack[@intCast(sp - 1)];
        stack[@intCast(sp - 1)] = switch (op) {
            0x15 => evm_ops.evmIszero(x),
            0x19 => evm_ops.evmNot(x),
            else => opClz(x),
        };
        regs[reg_pc] += 1;
        return Status.running;
    }
    if (sp < 2) return haltError(regs, Status.stack_underflow);
    if (!chargeGas(regs, 3)) return Status.out_of_gas;
    const x = stack[@intCast(sp - 1)];
    const y = stack[@intCast(sp - 2)];
    const res: u256 = switch (op) {
        0x10 => evm_ops.evmLt(x, y),
        0x11 => evm_ops.evmGt(x, y),
        0x12 => evm_ops.evmSlt(x, y),
        0x13 => evm_ops.evmSgt(x, y),
        0x14 => evm_ops.evmEq(x, y),
        0x16 => evm_ops.evmAnd(x, y),
        0x17 => evm_ops.evmOr(x, y),
        0x18 => evm_ops.evmXor(x, y),
        0x1a => evm_ops.evmByte(x, y),
        0x1b => evm_ops.evmShl(x, y),
        0x1c => evm_ops.evmShr(x, y),
        else => opSar(x, y),
    };
    stack[@intCast(sp - 2)] = res;
    regs[reg_sp] = sp - 1;
    regs[reg_pc] += 1;
    return Status.running;
}

/// Execute stack opcodes `POP`, `PUSH0..PUSH32`, `DUP1..DUP16`, `SWAP1..SWAP16`.
noinline fn stepStack(op: u8, regs: [*]u64, stack: [*]u256, code: [*]const u8) u8 {
    const sp = regs[reg_sp];
    if (op == 0x50) {
        if (sp < 1) return haltError(regs, Status.stack_underflow);
        if (!chargeGas(regs, 2)) return Status.out_of_gas;
        regs[reg_sp] = sp - 1;
        regs[reg_pc] += 1;
        return Status.running;
    }
    if (op >= 0x5f and op <= 0x7f) {
        const n: u64 = @as(u64, op - 0x5f);
        const cost: u64 = if (n == 0) 2 else 3;
        if (!chargeGas(regs, cost)) return Status.out_of_gas;
        if (sp >= stack_limit) return haltError(regs, Status.stack_overflow);
        const pc = regs[reg_pc];
        const word = if (n == 0) @as(u256, 0) else loadBeWord(code, regs[reg_code_len], pc + 1, n);
        stack[@intCast(sp)] = word;
        regs[reg_sp] = sp + 1;
        regs[reg_pc] = pc + 1 + n;
        return Status.running;
    }
    if (op >= 0x80 and op <= 0x8f) {
        const depth: u64 = @as(u64, op - 0x80) + 1;
        if (!chargeGas(regs, 3)) return Status.out_of_gas;
        if (sp < depth) return haltError(regs, Status.stack_underflow);
        if (sp >= stack_limit) return haltError(regs, Status.stack_overflow);
        stack[@intCast(sp)] = stack[@intCast(sp - depth)];
        regs[reg_sp] = sp + 1;
        regs[reg_pc] += 1;
        return Status.running;
    }
    const depth: u64 = @as(u64, op - 0x90) + 2;
    if (!chargeGas(regs, 3)) return Status.out_of_gas;
    if (sp < depth) return haltError(regs, Status.stack_underflow);
    const top_idx: usize = @intCast(sp - 1);
    const swap_idx: usize = @intCast(sp - depth);
    const tmp = stack[top_idx];
    stack[top_idx] = stack[swap_idx];
    stack[swap_idx] = tmp;
    regs[reg_pc] += 1;
    return Status.running;
}

/// Execute control-flow opcodes `JUMP`, `JUMPI`, `PC`, `MSIZE`, `GAS`, `JUMPDEST`.
noinline fn stepControlFlow(op: u8, regs: [*]u64, stack: [*]u256, valid_jd: [*]const u8) u8 {
    const sp = regs[reg_sp];
    if (op == 0x56) {
        if (sp < 1) return haltError(regs, Status.stack_underflow);
        if (!chargeGas(regs, 8)) return Status.out_of_gas;
        const dest = stack[@intCast(sp - 1)];
        regs[reg_sp] = sp - 1;
        if (dest >= regs[reg_code_len] or valid_jd[@intCast(dest)] == 0) {
            return haltError(regs, Status.invalid_jump);
        }
        regs[reg_pc] = @intCast(dest);
        return Status.running;
    }
    if (op == 0x57) {
        if (sp < 2) return haltError(regs, Status.stack_underflow);
        if (!chargeGas(regs, 10)) return Status.out_of_gas;
        const dest = stack[@intCast(sp - 1)];
        const cond = stack[@intCast(sp - 2)];
        regs[reg_sp] = sp - 2;
        if (cond == 0) {
            regs[reg_pc] += 1;
            return Status.running;
        }
        if (dest >= regs[reg_code_len] or valid_jd[@intCast(dest)] == 0) {
            return haltError(regs, Status.invalid_jump);
        }
        regs[reg_pc] = @intCast(dest);
        return Status.running;
    }
    if (op == 0x5b) {
        if (!chargeGas(regs, 1)) return Status.out_of_gas;
        regs[reg_pc] += 1;
        return Status.running;
    }
    if (!chargeGas(regs, 2)) return Status.out_of_gas;
    if (sp >= stack_limit) return haltError(regs, Status.stack_overflow);
    stack[@intCast(sp)] = switch (op) {
        0x58 => @as(u256, regs[reg_pc]),
        0x59 => @as(u256, regs[reg_mem_len]),
        0x5a => @as(u256, regs[reg_gas]),
        else => 0,
    };
    regs[reg_sp] = sp + 1;
    regs[reg_pc] += 1;
    return Status.running;
}

/// True when `op` is a valid Fusaka/Osaka host/state/env/crypto/subcall opcode.
inline fn isHostOpcode(op: u8) bool {
    return switch (op) {
        0x20, 0x30...0x34, 0x3a...0x3c, 0x3f, 0x40...0x4a => true,
        0x54, 0x55, 0x5c, 0x5d, 0xa0...0xa4 => true,
        0xf0, 0xf1, 0xf2, 0xf4, 0xf5, 0xfa, 0xff => true,
        else => false,
    };
}

/// Execute one EVM step (Fusaka/Osaka) directly on flat caller buffers.
pub fn evmStep(
    regs: [*]u64,
    stack: [*]u256,
    mem: [*]u8,
    code: [*]const u8,
    valid_jd: [*]const u8,
    calldata: [*]const u8,
    returndata: [*]const u8,
) u8 {
    const pc = regs[reg_pc];
    if (pc >= regs[reg_code_len]) {
        regs[reg_pc] = pc + 1;
        return Status.stop;
    }
    const op = code[@intCast(pc)];
    if (op == 0x00) {
        regs[reg_pc] = pc + 1;
        return Status.stop;
    }
    if (op >= 0x01 and op <= 0x07) return stepArithBasic(op, regs, stack);
    if (op >= 0x08 and op <= 0x0b) return stepArithExt(op, regs, stack);
    if (op >= 0x10 and op <= 0x1e) return stepCmpBitwise(op, regs, stack);
    if (op == 0x50 or (op >= 0x5f and op <= 0x9f)) return stepStack(op, regs, stack, code);
    if (op == 0x56 or op == 0x57 or op == 0x58 or op == 0x59 or op == 0x5a or op == 0x5b) {
        return stepControlFlow(op, regs, stack, valid_jd);
    }
    if (op == 0x51 or op == 0x52 or op == 0x53 or op == 0x5e or op == 0xf3 or op == 0xfd) {
        return mem_ops.stepMemory(op, regs, stack, mem);
    }
    if ((op >= 0x35 and op <= 0x39) or op == 0x3d or op == 0x3e) {
        return mem_ops.stepDataOps(op, regs, stack, mem, code, calldata, returndata);
    }
    if (isHostOpcode(op)) return Status.host_op;
    return haltError(regs, Status.invalid_opcode);
}

/// Populate `valid_jd[0..code_len]` with `1` at every valid JUMPDEST and `0` elsewhere.
pub inline fn markJumpDests(code: [*]const u8, code_len: u64, valid_jd: [*]u8) void {
    var i: u64 = 0;
    while (i < code_len) : (i += 1) {
        valid_jd[@intCast(i)] = 0;
    }
    var pc: u64 = 0;
    while (pc < code_len) {
        const op = code[@intCast(pc)];
        if (op == 0x5b) {
            valid_jd[@intCast(pc)] = 1;
            pc += 1;
        } else if (op >= 0x60 and op <= 0x7f) {
            const step: u64 = @as(u64, op - 0x60) + 2;
            if (step > code_len - pc) break;
            pc += step;
        } else {
            pc += 1;
        }
    }
}

/// Run `evmStep` in a loop until the frame halts or yields for a host opcode.
pub fn evmRun(
    regs: [*]u64,
    stack: [*]u256,
    mem: [*]u8,
    code: [*]const u8,
    valid_jd: [*]const u8,
    calldata: [*]const u8,
    returndata: [*]const u8,
) u8 {
    while (true) {
        const st = evmStep(regs, stack, mem, code, valid_jd, calldata, returndata);
        if (st != Status.running) return st;
    }
}

test "verified_evm executes arithmetic, memory, and RETURN" {
    const prog = [_]u8{
        0x60, 0x07, // PUSH1 7
        0x60, 0x23, // PUSH1 35
        0x01, // ADD -> 42
        0x60, 0x02, // PUSH1 2
        0x02, // MUL -> 84
        0x60, 0x00, // PUSH1 0
        0x52, // MSTORE
        0x60, 0x20, // PUSH1 32
        0x60, 0x00, // PUSH1 0
        0xf3, // RETURN
    };
    var regs = [_]u64{ 0, 0, 100_000, 0, 1024, prog.len, 0, 0, 0, 0 };
    var stack: [1024]u256 = undefined;
    var mem: [1024]u8 = undefined;
    var jd: [prog.len]u8 = undefined;
    var empty: [1]u8 = .{0};
    markJumpDests(&prog, prog.len, &jd);
    const status = evmRun(&regs, &stack, &mem, &prog, &jd, &empty, &empty);
    try std.testing.expectEqual(Status.ret, status);
    try std.testing.expectEqual(@as(u64, 0), regs[reg_out_offset]);
    try std.testing.expectEqual(@as(u64, 32), regs[reg_out_size]);
    try std.testing.expectEqual(@as(u256, 84), loadBeWord(&mem, regs[reg_mem_len], 0, 32));
}
