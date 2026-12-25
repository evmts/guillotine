//! Device tests of the interpreter: every opcode group with results and gas from the specification,
//! compared with the CPU executor.
//!
//!   tools/gpu-evm/ref/build.sh
//!   GE_LINK=.scratch/ref/libguillotine_ref.dylib tools/gpu-evm/dev.sh test tests/opcodes.zig shaders/exec_interp.metal
test {
    _ = @import("opcodes_asm.zig");
    _ = @import("opcodes_arith.zig");
    _ = @import("opcodes_memory.zig");
    _ = @import("opcodes_env.zig");
    _ = @import("opcodes_flow.zig");
    _ = @import("opcodes_storage.zig");
    _ = @import("opcodes_call.zig");
    _ = @import("opcodes_create.zig");
    _ = @import("opcodes_lane.zig");
    _ = @import("opcodes_fuzz.zig");
}
