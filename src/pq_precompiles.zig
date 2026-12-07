//! Opt-in Post-Quantum Precompile Pack for Guillotine.
//!
//! Mainnet L1 hardforks (Osaka, Amsterdam, Bogotá) deliberately keep experimental
//! lattice precompiles disabled by default to match Ethereum L1 consensus.
//! Layer 2 rollups (OP Stack, Base, Arbitrum), enterprise chains, and wallet
//! test harnesses can mount these overrides via `EvmConfig.precompile_overrides`:
//!
//! ```zig
//! const PqEvm = evm.Evm(.{
//!     .eips = .{ .hardfork = .BOGOTA },
//!     .precompile_overrides = &evm.pq_precompiles.all_overrides,
//! });
//! ```

const std = @import("std");
const precompiles = @import("precompiles");
const invariant = @import("internal/invariant.zig");
const EvmConfigMod = @import("evm_config.zig");
const PrecompileOverride = EvmConfigMod.PrecompileOverride;
const PrecompileOutput = EvmConfigMod.PrecompileOutput;

pub const MLDSA44_ADDRESS = precompiles.MLDSA44_VERIFY_ADDRESS;
pub const MLDSA65_ADDRESS = precompiles.MLDSA65_VERIFY_ADDRESS;
pub const MLDSA87_ADDRESS = precompiles.MLDSA87_VERIFY_ADDRESS;
pub const NTT_ADDRESS = precompiles.NTT_ADDRESS;
pub const LEAN_SPHINCS_ADDRESS = precompiles.LEAN_SPHINCS_VERIFY_ADDRESS;

fn wrapPrecompile(
    comptime executeFn: fn (std.mem.Allocator, []const u8, u64) precompiles.PrecompileError!precompiles.PrecompileResult,
) fn (std.mem.Allocator, []const u8, u64) anyerror!PrecompileOutput {
    return struct {
        fn call(allocator: std.mem.Allocator, input: []const u8, gas_limit: u64) anyerror!PrecompileOutput {
            const res = executeFn(allocator, input, gas_limit) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return PrecompileOutput{
                    .output = &.{},
                    .gas_used = gas_limit,
                    .success = false,
                },
            };
            invariant.assert(res.gas_used <= gas_limit, "pq_precompiles: gas_used exceeds gas_limit");
            return PrecompileOutput{
                .output = res.output,
                .gas_used = res.gas_used,
                .success = true,
            };
        }
    }.call;
}

pub const mldsa44_override = PrecompileOverride{
    .address = MLDSA44_ADDRESS,
    .execute = &wrapPrecompile(precompiles.mldsa_verify.execute44),
};

pub const mldsa65_override = PrecompileOverride{
    .address = MLDSA65_ADDRESS,
    .execute = &wrapPrecompile(precompiles.mldsa_verify.execute65),
};

pub const mldsa87_override = PrecompileOverride{
    .address = MLDSA87_ADDRESS,
    .execute = &wrapPrecompile(precompiles.mldsa_verify.execute87),
};

pub const ntt_override = PrecompileOverride{
    .address = NTT_ADDRESS,
    .execute = &wrapPrecompile(precompiles.ntt.execute),
};

pub const lean_sphincs_override = PrecompileOverride{
    .address = LEAN_SPHINCS_ADDRESS,
    .execute = &wrapPrecompile(precompiles.lean_sphincs_verify.execute),
};

/// Full opt-in Post-Quantum precompile override table (`0x0200`–`0x0204`).
pub const all_overrides = [_]PrecompileOverride{
    mldsa44_override,
    mldsa65_override,
    mldsa87_override,
    ntt_override,
    lean_sphincs_override,
};

test "pq_precompiles all_overrides verify ML-DSA-44, NTT, and LeanSphincs" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const crypto = @import("crypto");

    // 1. ML-DSA-44 via override
    const kp = crypto.ml_dsa.MLDSA44.keyGenFromSeed(@splat(0x42));
    const msg = "pq override test";
    const sig = try crypto.ml_dsa.MLDSA44.sign(msg, &kp.secret_key, "", null);
    var mldsa_in = std.ArrayList(u8).empty;
    defer mldsa_in.deinit(allocator);
    try mldsa_in.appendSlice(allocator, &kp.public_key);
    try mldsa_in.appendSlice(allocator, &sig);
    try mldsa_in.append(allocator, 0);
    try mldsa_in.appendSlice(allocator, msg);

    const mldsa_out = try mldsa44_override.execute(allocator, mldsa_in.items, 100_000);
    defer if (mldsa_out.output.len > 0) allocator.free(mldsa_out.output);
    try testing.expect(mldsa_out.success);
    try testing.expectEqual(@as(usize, 32), mldsa_out.output.len);
    try testing.expectEqual(@as(u8, 1), mldsa_out.output[31]);

    // 2. LeanSphincs via override
    var seed48: [crypto.lean_sphincs.SEED_LENGTH]u8 = undefined;
    for (&seed48, 0..) |*b, i| b.* = @intCast(i + 1);
    const lkp = crypto.lean_sphincs.keyGenFromSeed(seed48, .fast_128);
    const lsig = try crypto.lean_sphincs.sign(allocator, msg, &lkp.secret_key, .fast_128, null);
    defer allocator.free(lsig);
    var ls_in = std.ArrayList(u8).empty;
    defer ls_in.deinit(allocator);
    try ls_in.append(allocator, 0);
    try ls_in.appendSlice(allocator, &lkp.public_key);
    try ls_in.appendSlice(allocator, lsig);
    try ls_in.appendSlice(allocator, msg);

    const ls_oog = try lean_sphincs_override.execute(allocator, ls_in.items, 100_000);
    defer if (ls_oog.output.len > 0) allocator.free(ls_oog.output);
    try testing.expect(!ls_oog.success);
    try testing.expectEqual(@as(u64, 100_000), ls_oog.gas_used);

    const ls_out = try lean_sphincs_override.execute(allocator, ls_in.items, 500_000);
    defer if (ls_out.output.len > 0) allocator.free(ls_out.output);
    try testing.expect(ls_out.success);
    try testing.expectEqual(@as(usize, 32), ls_out.output.len);
    try testing.expectEqual(@as(u8, 1), ls_out.output[31]);

    // 3. NTT via override (Falcon ring_id=0, forward then inverse roundtrip)
    var ntt_in: [2 + 512 * 2]u8 = undefined;
    ntt_in[0] = 0; // Falcon ring (q=12289, n=512, 2B/coeff)
    ntt_in[1] = 0; // forward
    for (0..512) |i| std.mem.writeInt(u16, ntt_in[2 + i * 2 ..][0..2], @intCast((i * 17 + 1) % 12289), .big);
    const ntt_out = try ntt_override.execute(allocator, &ntt_in, 100_000);
    defer if (ntt_out.output.len > 0) allocator.free(ntt_out.output);
    try testing.expect(ntt_out.success);
    try testing.expectEqual(@as(usize, 1024), ntt_out.output.len);

    var intt_in: [2 + 512 * 2]u8 = undefined;
    intt_in[0] = 0;
    intt_in[1] = 1; // inverse
    @memcpy(intt_in[2..], ntt_out.output);
    const intt_out = try ntt_override.execute(allocator, &intt_in, 100_000);
    defer if (intt_out.output.len > 0) allocator.free(intt_out.output);
    try testing.expect(intt_out.success);
    try testing.expectEqualSlices(u8, ntt_in[2..], intt_out.output);
}

/// Static runtime table: enabling it borrows immutable storage and allocates nothing.
pub const runtime_overrides = makeRuntime();

fn makeRuntime() [all_overrides.len]EvmConfigMod.RuntimePrecompileOverride {
    var table: [all_overrides.len]EvmConfigMod.RuntimePrecompileOverride = undefined;
    for (all_overrides, 0..) |entry, index| {
        table[index] = .{ .address = entry.address, .execute = struct {
            fn call(_: ?*anyopaque, allocator: std.mem.Allocator, input: []const u8, gas: u64) !PrecompileOutput {
                return entry.execute(allocator, input, gas);
            }
        }.call };
    }
    return table;
}
