//! The JIT sources as compiled into the `evm` module. A test binary that
//! links the EVM uses this namespace instead of the standalone `jit` module:
//! Zig lets a source file belong to only one module per compilation.

const evm = @import("evm");

pub const jit = evm.Evm(.{ .enable_jit = true }).JitBridge.jit;
