// Run from repository root:
// zig run -OReleaseFast --dep lattice --dep hashsig -Mroot=sdks/c/testdata/generate_pq.zig \
//   -Mlattice=lib/voltaire/src/crypto/ml_dsa.zig -Mhashsig=lib/voltaire/src/crypto/lean_sphincs.zig
const std = @import("std");
const lattice = @import("lattice");
const hashsig = @import("hashsig");

pub fn main(init: std.process.Init) !void {
    const msg = "Guillotine issue 883 devnet vector";
    const kp = lattice.MLDSA44.keyGenFromSeed(@splat(0x42));
    const signature = try lattice.MLDSA44.sign(msg, &kp.secret_key, "", null);
    const input = kp.public_key ++ signature ++ [_]u8{0} ++ msg.*;
    try std.Io.Dir.cwd().writeFile(init.io, .{
        .sub_path = "sdks/c/testdata/mldsa44.bin",
        .data = &input,
    });
    const pair = hashsig.keyGenFromSeed(@splat(0x43), .fast_128);
    const sig = try hashsig.sign(init.gpa, msg, &pair.secret_key, .fast_128, null);
    defer init.gpa.free(sig);
    const bytes = try std.mem.concat(init.gpa, u8, &.{ &.{0}, &pair.public_key, sig, msg });
    defer init.gpa.free(bytes);
    try std.Io.Dir.cwd().writeFile(init.io, .{
        .sub_path = "sdks/c/testdata/leansphincs.bin",
        .data = bytes,
    });
}
