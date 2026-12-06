//! Tier 3: an LLVM 23 optimizing backend for the native JIT.
//!
//! Present only in builds configured with `-Dllvm-jit=true`. In every other
//! build `enabled` is false, nothing in this directory is analyzed, and the
//! binary has no LLVM symbol in it.
//!
//! Tier 3 code has the Tier 2 entry signature and calls the same
//! `RuntimeHelpers` table through the same `JitContext`, so `JitCache`
//! upgrades a contract by storing one function pointer. See `README.md`.

const build_options = @import("build_options");
const compiler = @import("../compiler.zig");

/// True when this build links LLVM and the target can run native code. A
/// `build_options` module without the flag (an embedding build script) is a
/// build without LLVM.
pub const enabled = @hasDecl(build_options, "llvm_jit") and build_options.llvm_jit and compiler.native_supported;

pub const c = @import("c.zig");
pub const ir = @import("ir.zig");
pub const prepass = @import("prepass.zig");
pub const guess = @import("guess.zig");
pub const vstack = @import("vstack.zig");
pub const emit = @import("emit.zig");
pub const engine = @import("engine.zig");
pub const tier = @import("tier.zig");

pub const Engine = engine.Engine;
pub const OptLevel = engine.OptLevel;
pub const Service = tier.Service;
pub const Config = tier.Config;
pub const Mode = tier.Mode;
pub const Handle = tier.Handle;

/// Wraps Tier 3 code as a `Program`, so it runs under the same `RunGuard`
/// as Tier 2 code. The program owns no mapping: free `code` with its engine.
pub fn programOf(code: engine.Code, replay_exceptional_halts: bool) compiler.Program {
    return .{
        .mem = .{ .bytes = &.{}, .code_len = 0 },
        .entry = code.entry,
        .uses_keccak = code.uses_keccak,
        .uses_frame_env = code.uses_frame_env,
        .uses_tx_env = code.uses_tx_env,
        .env_mask = code.env_mask,
        .native_len = 0,
        .replay_exceptional_halts = replay_exceptional_halts,
    };
}

test {
    _ = prepass;
    _ = guess;
    if (enabled) {
        _ = @import("emit_ops.zig");
        _ = @import("llvm_test.zig");
    }
}
