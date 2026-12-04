//! Zean call-machine capture roots for Guillotine's non-JIT EVM frame execution engine
//! (`src/core/verified_evm.zig`), lifted directly from Zig 0.17.1 AIR into Lean 4.
const evm = @import("verified_evm.zig");

export fn evm_step(
    regs: [*]u64,
    stack: [*]u256,
    mem: [*]u8,
    code: [*]const u8,
    valid_jd: [*]const u8,
    calldata: [*]const u8,
    returndata: [*]const u8,
) u8 {
    return evm.evmStep(regs, stack, mem, code, valid_jd, calldata, returndata);
}

export fn evm_run(
    regs: [*]u64,
    stack: [*]u256,
    mem: [*]u8,
    code: [*]const u8,
    valid_jd: [*]const u8,
    calldata: [*]const u8,
    returndata: [*]const u8,
) u8 {
    return evm.evmRun(regs, stack, mem, code, valid_jd, calldata, returndata);
}
