//! Experimental Negacyclic NTT Precompile (0x0203) — Falcon & ML-DSA Rings
//!
//! Computes the forward or inverse **negacyclic** Number Theoretic Transform over
//! $R_q = \mathbb{Z}_q[X]/(X^n + 1)$ for lattice signature rings:
//! - `ring_id = 0`: Falcon ($q = 12289$, $n = 512$, primitive $2n$-th root $\psi = 49$, 2 bytes/coeff)
//! - `ring_id = 1`: ML-DSA ($q = 8380417$, $n = 256$, primitive $2n$-th root $\psi = 1753$, 4 bytes/coeff)
//!
//! Input ABI (opt-in experimental 2-op ABI):
//! `ring_id (1B) || op (1B: 0=forward, 1=inverse) || coeffs (n * elem_bytes, big-endian, each < q)`
//! Output: `n * elem_bytes` big-endian coefficients in `[0, q-1]`.
//!
//! NOTE: Mainnet L1 hardforks keep `0x0203` disabled by default.

const std = @import("std");
const PrecompileResult = @import("common.zig").PrecompileResult;
const PrecompileError = @import("common.zig").PrecompileError;

pub const NTT_BASE_GAS: u64 = 600;
pub const NTT_PER_COEFF_GAS: u64 = 1;

const Ring = struct {
    q: u64,
    n: usize,
    log2_n: u6,
    psi: u64, // primitive 2n-th root of unity (psi^n == -1 mod q)
    elem_bytes: usize,
};

const FALCON = Ring{ .q = 12289, .n = 512, .log2_n = 9, .psi = 49, .elem_bytes = 2 };
const MLDSA = Ring{ .q = 8380417, .n = 256, .log2_n = 8, .psi = 1753, .elem_bytes = 4 };

fn modPow(base_in: u64, exp_in: u64, modulus: u64) u64 {
    var result: u128 = 1;
    var base: u128 = base_in % modulus;
    var exp = exp_in;
    while (exp > 0) : (exp >>= 1) {
        if ((exp & 1) == 1) result = (result * base) % modulus;
        base = (base * base) % modulus;
    }
    return @intCast(result);
}

fn bitReverse(val: usize, log2_n: u6) usize {
    var x = val;
    var r: usize = 0;
    var i: u6 = 0;
    while (i < log2_n) : (i += 1) {
        r = (r << 1) | (x & 1);
        x >>= 1;
    }
    return r;
}

fn cyclicNtt(coeffs: []u64, q: u64, omega: u64, log2_n: u6) void {
    const n = coeffs.len;
    for (0..n) |i| {
        const j = bitReverse(i, log2_n);
        if (i < j) std.mem.swap(u64, &coeffs[i], &coeffs[j]);
    }
    var len: usize = 2;
    while (len <= n) : (len <<= 1) {
        const half = len >> 1;
        const w_step = modPow(omega, n / len, q);
        var start: usize = 0;
        while (start < n) : (start += len) {
            var w: u128 = 1;
            for (0..half) |j| {
                const u = coeffs[start + j];
                const v: u64 = @intCast((@as(u128, coeffs[start + j + half]) * w) % q);
                coeffs[start + j] = (u + v) % q;
                coeffs[start + j + half] = (u + q - v) % q;
                w = (w * w_step) % q;
            }
        }
    }
}

fn negacyclicNtt(coeffs: []u64, ring: Ring, inverse: bool) void {
    const q = ring.q;
    const omega = modPow(ring.psi, 2, q);
    if (!inverse) {
        // Forward negacyclic: twist by psi^i, then cyclic NTT with omega = psi^2
        var p: u128 = 1;
        for (coeffs) |*c| {
            c.* = @intCast((@as(u128, c.*) * p) % q);
            p = (p * ring.psi) % q;
        }
        cyclicNtt(coeffs, q, omega, ring.log2_n);
    } else {
        // Inverse negacyclic: cyclic INTT with omega^{-1}, scale by n^{-1}, untwist by psi^{-i}
        const omega_inv = modPow(omega, q - 2, q);
        const n_inv = modPow(ring.n, q - 2, q);
        const psi_inv = modPow(ring.psi, q - 2, q);
        cyclicNtt(coeffs, q, omega_inv, ring.log2_n);
        var p: u128 = n_inv;
        for (coeffs) |*c| {
            c.* = @intCast((@as(u128, c.*) * p) % q);
            p = (p * psi_inv) % q;
        }
    }
}

pub fn execute(
    allocator: std.mem.Allocator,
    input: []const u8,
    gas_limit: u64,
) PrecompileError!PrecompileResult {
    if (input.len < 2) return PrecompileError.InvalidInput;
    const ring: Ring = switch (input[0]) {
        0 => FALCON,
        1 => MLDSA,
        else => return PrecompileError.InvalidInput,
    };
    const op = input[1];
    if (op > 1) return PrecompileError.InvalidInput;
    if (input.len != 2 + ring.n * ring.elem_bytes) return PrecompileError.InvalidInput;

    const gas_cost = NTT_BASE_GAS + @as(u64, @intCast(ring.n)) * NTT_PER_COEFF_GAS;
    if (gas_limit < gas_cost) return PrecompileError.OutOfGas;

    var buf: [FALCON.n]u64 = undefined;
    const coeffs = buf[0..ring.n];
    for (0..ring.n) |i| {
        const off = 2 + i * ring.elem_bytes;
        const raw: u64 = if (ring.elem_bytes == 2)
            std.mem.readInt(u16, input[off..][0..2], .big)
        else
            std.mem.readInt(u32, input[off..][0..4], .big);
        if (raw >= ring.q) return PrecompileError.InvalidInput;
        coeffs[i] = raw;
    }

    negacyclicNtt(coeffs, ring, op == 1);

    const out = try allocator.alloc(u8, ring.n * ring.elem_bytes);
    for (0..ring.n) |i| {
        const off = i * ring.elem_bytes;
        if (ring.elem_bytes == 2) {
            std.mem.writeInt(u16, out[off..][0..2], @intCast(coeffs[i]), .big);
        } else {
            std.mem.writeInt(u32, out[off..][0..4], @intCast(coeffs[i]), .big);
        }
    }
    return PrecompileResult{ .output = out, .gas_used = gas_cost };
}

test "negacyclic NTT matches schoolbook polynomial multiplication mod (X^n + 1, q) for Falcon and ML-DSA" {
    const testing = std.testing;
    const allocator = testing.allocator;

    // Verify primitive 2n-th root conditions: psi^n == q - 1 (mod q)
    try testing.expectEqual(FALCON.q - 1, modPow(FALCON.psi, FALCON.n, FALCON.q));
    try testing.expectEqual(MLDSA.q - 1, modPow(MLDSA.psi, MLDSA.n, MLDSA.q));

    inline for (.{ .{ 0, FALCON }, .{ 1, MLDSA } }) |entry| {
        const ring_id: u8 = entry[0];
        const ring: Ring = entry[1];

        var a: [ring.n]u64 = @splat(0);
        var b: [ring.n]u64 = @splat(0);
        // Non-trivial polynomials that wrap around X^n = -1
        a[0] = 7;
        a[1] = 19;
        a[ring.n - 1] = 123;
        b[0] = 11;
        b[1] = 29;
        b[ring.n - 1] = 456;

        // Schoolbook negacyclic multiplication: (a * b) mod (X^n + 1, q)
        var expected: [ring.n]u64 = @splat(0);
        for (0..ring.n) |i| {
            if (a[i] == 0) continue;
            for (0..ring.n) |j| {
                if (b[j] == 0) continue;
                const prod: u64 = @intCast((@as(u128, a[i]) * b[j]) % ring.q);
                if (i + j < ring.n) {
                    expected[i + j] = (expected[i + j] + prod) % ring.q;
                } else {
                    expected[i + j - ring.n] = (expected[i + j - ring.n] + ring.q - prod) % ring.q;
                }
            }
        }

        // Encode a and b, run forward NTT via precompile, multiply pointwise, run inverse NTT
        var in_a: [2 + ring.n * ring.elem_bytes]u8 = @splat(0);
        var in_b: [2 + ring.n * ring.elem_bytes]u8 = @splat(0);
        in_a[0] = ring_id;
        in_a[1] = 0;
        in_b[0] = ring_id;
        in_b[1] = 0;
        for (0..ring.n) |i| {
            const off = 2 + i * ring.elem_bytes;
            if (ring.elem_bytes == 2) {
                std.mem.writeInt(u16, in_a[off..][0..2], @intCast(a[i]), .big);
                std.mem.writeInt(u16, in_b[off..][0..2], @intCast(b[i]), .big);
            } else {
                std.mem.writeInt(u32, in_a[off..][0..4], @intCast(a[i]), .big);
                std.mem.writeInt(u32, in_b[off..][0..4], @intCast(b[i]), .big);
            }
        }

        const ntt_a = try execute(allocator, &in_a, 10_000);
        defer allocator.free(ntt_a.output);
        const ntt_b = try execute(allocator, &in_b, 10_000);
        defer allocator.free(ntt_b.output);

        var in_prod: [2 + ring.n * ring.elem_bytes]u8 = @splat(0);
        in_prod[0] = ring_id;
        in_prod[1] = 1; // inverse
        for (0..ring.n) |i| {
            const off = i * ring.elem_bytes;
            const va: u64 = if (ring.elem_bytes == 2)
                std.mem.readInt(u16, ntt_a.output[off..][0..2], .big)
            else
                std.mem.readInt(u32, ntt_a.output[off..][0..4], .big);
            const vb: u64 = if (ring.elem_bytes == 2)
                std.mem.readInt(u16, ntt_b.output[off..][0..2], .big)
            else
                std.mem.readInt(u32, ntt_b.output[off..][0..4], .big);
            const vp: u64 = @intCast((@as(u128, va) * vb) % ring.q);
            if (ring.elem_bytes == 2) {
                std.mem.writeInt(u16, in_prod[2 + off ..][0..2], @intCast(vp), .big);
            } else {
                std.mem.writeInt(u32, in_prod[2 + off ..][0..4], @intCast(vp), .big);
            }
        }

        const prod = try execute(allocator, &in_prod, 10_000);
        defer allocator.free(prod.output);

        for (0..ring.n) |i| {
            const off = i * ring.elem_bytes;
            const got: u64 = if (ring.elem_bytes == 2)
                std.mem.readInt(u16, prod.output[off..][0..2], .big)
            else
                std.mem.readInt(u32, prod.output[off..][0..4], .big);
            try testing.expectEqual(expected[i], got);
        }
    }
}
