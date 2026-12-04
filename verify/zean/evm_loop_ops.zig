//! Zean loops-profile capture roots for Guillotine's looping 256-bit EVM opcode kernels
//! (`MULMOD`, `EXP`, and `markJumpDests`).
const evm_ops = @import("verified_evm_ops.zig");
const evm = @import("verified_evm.zig");

export fn evm_mulmod(x: *const u256, y: *const u256, m: *const u256, out: *u256) void {
    out.* = evm_ops.evmMulmod(x.*, y.*, m.*);
}

export fn evm_exp(base: *const u256, exponent: *const u256, out: *u256) void {
    out.* = evm_ops.evmExp(base.*, exponent.*);
}

export fn mark_jump_dests(code: [*]const u8, code_len: u64, valid_jd: [*]u8) void {
    evm.markJumpDests(code, code_len, valid_jd);
}
