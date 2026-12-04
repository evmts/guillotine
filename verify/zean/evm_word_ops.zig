//! Zean memory-profile capture roots for Guillotine's pure 256-bit EVM opcode kernels
//! in `src/core/verified_evm_ops.zig` (proven directly against `EthLib.Execution.Evm`).
//!
//! `u256` values cross the C ABI by pointer (`*const u256` / `*u256`, 32-byte size, 16-byte align).
const evm_ops = @import("verified_evm_ops.zig");

export fn evm_add(x: *const u256, y: *const u256, out: *u256) void {
    out.* = evm_ops.evmAdd(x.*, y.*);
}

export fn evm_mul(x: *const u256, y: *const u256, out: *u256) void {
    out.* = evm_ops.evmMul(x.*, y.*);
}

export fn evm_sub(x: *const u256, y: *const u256, out: *u256) void {
    out.* = evm_ops.evmSub(x.*, y.*);
}

export fn evm_div(x: *const u256, y: *const u256, out: *u256) void {
    out.* = evm_ops.evmDiv(x.*, y.*);
}

export fn evm_sdiv(x: *const u256, y: *const u256, out: *u256) void {
    out.* = evm_ops.evmSdiv(x.*, y.*);
}

export fn evm_mod(x: *const u256, y: *const u256, out: *u256) void {
    out.* = evm_ops.evmMod(x.*, y.*);
}

export fn evm_smod(x: *const u256, y: *const u256, out: *u256) void {
    out.* = evm_ops.evmSmod(x.*, y.*);
}

export fn evm_addmod(x: *const u256, y: *const u256, m: *const u256, out: *u256) void {
    out.* = evm_ops.evmAddmod(x.*, y.*, m.*);
}

export fn evm_signextend(byte_num: *const u256, value: *const u256, out: *u256) void {
    out.* = evm_ops.evmSignextend(byte_num.*, value.*);
}

export fn evm_lt(x: *const u256, y: *const u256, out: *u256) void {
    out.* = evm_ops.evmLt(x.*, y.*);
}

export fn evm_gt(x: *const u256, y: *const u256, out: *u256) void {
    out.* = evm_ops.evmGt(x.*, y.*);
}

export fn evm_slt(x: *const u256, y: *const u256, out: *u256) void {
    out.* = evm_ops.evmSlt(x.*, y.*);
}

export fn evm_sgt(x: *const u256, y: *const u256, out: *u256) void {
    out.* = evm_ops.evmSgt(x.*, y.*);
}

export fn evm_eq(x: *const u256, y: *const u256, out: *u256) void {
    out.* = evm_ops.evmEq(x.*, y.*);
}

export fn evm_iszero(x: *const u256, out: *u256) void {
    out.* = evm_ops.evmIszero(x.*);
}

export fn evm_and(x: *const u256, y: *const u256, out: *u256) void {
    out.* = evm_ops.evmAnd(x.*, y.*);
}

export fn evm_or(x: *const u256, y: *const u256, out: *u256) void {
    out.* = evm_ops.evmOr(x.*, y.*);
}

export fn evm_xor(x: *const u256, y: *const u256, out: *u256) void {
    out.* = evm_ops.evmXor(x.*, y.*);
}

export fn evm_not(x: *const u256, out: *u256) void {
    out.* = evm_ops.evmNot(x.*);
}

export fn evm_byte(index: *const u256, value: *const u256, out: *u256) void {
    out.* = evm_ops.evmByte(index.*, value.*);
}

export fn evm_shl(shift: *const u256, value: *const u256, out: *u256) void {
    out.* = evm_ops.evmShl(shift.*, value.*);
}

export fn evm_shr(shift: *const u256, value: *const u256, out: *u256) void {
    out.* = evm_ops.evmShr(shift.*, value.*);
}

export fn evm_sar(shift: *const u256, value: *const u256, out: *u256) void {
    out.* = evm_ops.evmSar(shift.*, value.*);
}

export fn evm_clz(value: *const u256, out: *u256) void {
    out.* = evm_ops.evmClz(value.*);
}

export fn evm_exp_byte_len(exponent: *const u256) u64 {
    return evm_ops.evmExpByteLen(exponent.*);
}

export fn evm_memory_expansion_cost(old_len: u32, new_len: u32) u64 {
    return evm_ops.evmMemoryExpansionCost(old_len, new_len);
}
