//! Library part of the fuzzer, exported as `gpu.fuzz`. fuzz.zig is the command line.
pub const ops = @import("fuzz_ops.zig");
pub const assembler = @import("fuzz_asm.zig");
pub const words = @import("fuzz_words.zig");
pub const actor = @import("fuzz_actor.zig");
pub const script = @import("fuzz_script.zig");
pub const program = @import("fuzz_program.zig");
pub const world = @import("fuzz_world.zig");
pub const batch = @import("fuzz_batch.zig");
pub const case = @import("fuzz_case.zig");
pub const check = @import("fuzz_check.zig");
pub const shrink = @import("fuzz_shrink.zig");
pub const print = @import("fuzz_print.zig");
pub const subject = @import("fuzz_subject.zig");
pub const eest = @import("eest_lib.zig");

test {
    _ = ops;
    _ = assembler;
    _ = words;
    _ = actor;
    _ = script;
    _ = program;
    _ = world;
    _ = batch;
    _ = case;
    _ = check;
    _ = shrink;
    _ = print;
    _ = subject;
    _ = eest;
}
