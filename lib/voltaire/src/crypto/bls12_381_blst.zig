//! EIP-2537 BLS12-381 operations on `blst`.
//!
//! Every function takes and returns the EIP-2537 wire encoding: an Fp element
//! is 16 zero bytes followed by 48 big-endian bytes below the field modulus, an
//! Fp2 element is `c0 || c1`, a scalar is 32 big-endian bytes, and the point at
//! infinity is all zeros.
//!
//! `blst` reduces field elements and accepts infinity silently, so this module
//! validates the encoding itself before a byte reaches `blst`:
//!
//! | Operation            | On curve | In subgroup |
//! | -------------------- | -------- | ----------- |
//! | G1ADD, G2ADD         | yes      | no          |
//! | G1MSM, G2MSM         | yes      | yes         |
//! | PAIRING_CHECK        | yes      | yes         |
//!
//! Precompile inputs are public, so nothing here needs to run in constant time.
//! Converting a result to affine coordinates uses the variable-time inversion in
//! `inverse`, checks its answer with one multiplication, and falls back to
//! `blst`'s constant-time inversion if the check fails.
const std = @import("std");
const blst = @import("c_kzg").blst;

pub const Error = error{
    InvalidInput,
    InvalidPoint,
    InvalidScalar,
    ComputationFailed,
};

pub const FP_SIZE = 64;
pub const G1_SIZE = 128;
pub const G2_SIZE = 256;
pub const SCALAR_SIZE = 32;
pub const SCALAR_BITS = 256;
pub const G1_MSM_PAIR_SIZE = G1_SIZE + SCALAR_SIZE;
pub const G2_MSM_PAIR_SIZE = G2_SIZE + SCALAR_SIZE;
pub const PAIRING_PAIR_SIZE = G1_SIZE + G2_SIZE;

const FP_PADDING = 16;

/// The BLS12-381 base field modulus.
pub const MODULUS: u384 =
    0x1a0111ea397fe69a4b1ba7b6434bacd764774b84f38512bf6730d2a0f6b0f6241eabfffeb153ffffb9feffffffffaaab;

/// An Fp value as six 64-bit limbs, least significant first.
const Limbs = [6]u64;

const MODULUS_LIMBS: Limbs = toLimbs(MODULUS);

fn toLimbs(value: u384) Limbs {
    var limbs: Limbs = undefined;
    for (&limbs, 0..) |*limb, index| limb.* = @truncate(value >> (64 * @as(u9, @intCast(index))));
    return limbs;
}

fn fromLimbs(limbs: *const Limbs) u384 {
    var value: u384 = 0;
    for (limbs, 0..) |limb, index| value |= @as(u384, limb) << (64 * @as(u9, @intCast(index)));
    return value;
}

fn belowModulus(limbs: *const Limbs) bool {
    var index: usize = limbs.len;
    while (index > 0) {
        index -= 1;
        if (limbs[index] != MODULUS_LIMBS[index]) return limbs[index] < MODULUS_LIMBS[index];
    }
    return false;
}

/// Pairs per `blst_miller_loop_n` call. The arrays live on the stack.
const PAIRING_CHUNK = 8;

fn isZero(bytes: []const u8) bool {
    var acc: u8 = 0;
    for (bytes) |byte| acc |= byte;
    return acc == 0;
}

/// Decodes one padded Fp element, rejecting nonzero padding and values that are
/// not below the modulus. `blst_fp_from_bendian` would reduce them instead.
/// Returns whether the decoded field element is zero.
fn readFp(out: *blst.blst_fp, bytes: *const [FP_SIZE]u8) Error!bool {
    const pad_lo = std.mem.readInt(u64, bytes[0..8], .little);
    const pad_hi = std.mem.readInt(u64, bytes[8..16], .little);
    if ((pad_lo | pad_hi) != 0) return Error.InvalidPoint;
    var limbs: Limbs = undefined;
    var nonzero: u64 = 0;
    inline for (0..6) |index| {
        const limb = std.mem.readInt(u64, bytes[FP_SIZE - 8 * (index + 1) ..][0..8], .big);
        limbs[index] = limb;
        nonzero |= limb;
    }
    if (!belowModulus(&limbs)) return Error.InvalidPoint;
    blst.blst_fp_from_uint64(out, &limbs);
    return nonzero == 0;
}

inline fn fpIsZero(value: *const blst.blst_fp) bool {
    return (value.l[0] | value.l[1] | value.l[2] | value.l[3] | value.l[4] | value.l[5]) == 0;
}

inline fn fp2IsZero(value: *const blst.blst_fp2) bool {
    return fpIsZero(&value.fp[0]) and fpIsZero(&value.fp[1]);
}

fn writeFp(out: *[FP_SIZE]u8, value: *const blst.blst_fp) void {
    var limbs: Limbs = undefined;
    blst.blst_uint64_from_fp(&limbs, value);
    @memset(out[0..FP_PADDING], 0);
    inline for (0..6) |index| {
        std.mem.writeInt(u64, out[FP_SIZE - 8 * (index + 1) ..][0..8], limbs[index], .big);
    }
}

const Membership = enum { curve, subgroup };

/// Decodes a G1 point and returns whether it is the point at infinity. A
/// decoded infinity is the all-zero affine point, which is `blst`'s own
/// encoding of it.
fn readG1(out: *blst.blst_p1_affine, bytes: *const [G1_SIZE]u8, comptime check: Membership) Error!bool {
    const x_zero = try readFp(&out.x, bytes[0..64]);
    const y_zero = try readFp(&out.y, bytes[64..128]);
    if (x_zero and y_zero) return true;
    if (!blst.blst_p1_affine_on_curve(out)) return Error.InvalidPoint;
    if (check == .subgroup and !blst.blst_p1_affine_in_g1(out)) return Error.InvalidPoint;
    return false;
}

/// Decodes a G2 point and returns whether it is the point at infinity.
fn readG2(out: *blst.blst_p2_affine, bytes: *const [G2_SIZE]u8, comptime check: Membership) Error!bool {
    const x0_zero = try readFp(&out.x.fp[0], bytes[0..64]);
    const x1_zero = try readFp(&out.x.fp[1], bytes[64..128]);
    const y0_zero = try readFp(&out.y.fp[0], bytes[128..192]);
    const y1_zero = try readFp(&out.y.fp[1], bytes[192..256]);
    if (x0_zero and x1_zero and y0_zero and y1_zero) return true;
    if (!blst.blst_p2_affine_on_curve(out)) return Error.InvalidPoint;
    if (check == .subgroup and !blst.blst_p2_affine_in_g2(out)) return Error.InvalidPoint;
    return false;
}

fn writeG1(out: *[G1_SIZE]u8, point: *const blst.blst_p1) void {
    if (blst.blst_p1_is_inf(point)) {
        @memset(out, 0);
        return;
    }
    var affine: blst.blst_p1_affine = undefined;
    if (!g1ToAffine(&affine, point)) blst.blst_p1_to_affine(&affine, point);
    writeFp(out[0..64], &affine.x);
    writeFp(out[64..128], &affine.y);
}

fn writeG2(out: *[G2_SIZE]u8, point: *const blst.blst_p2) void {
    if (blst.blst_p2_is_inf(point)) {
        @memset(out, 0);
        return;
    }
    var affine: blst.blst_p2_affine = undefined;
    if (!g2ToAffine(&affine, point)) blst.blst_p2_to_affine(&affine, point);
    writeFp(out[0..64], &affine.x.fp[0]);
    writeFp(out[64..128], &affine.x.fp[1]);
    writeFp(out[128..192], &affine.y.fp[0]);
    writeFp(out[192..256], &affine.y.fp[1]);
}

/// Converts a finite Jacobian point to affine as `(X / Z^2, Y / Z^3)`. Returns
/// false if the fast inversion did not produce an inverse of `Z`.
pub fn g1ToAffine(out: *blst.blst_p1_affine, point: *const blst.blst_p1) bool {
    var z_inverse: blst.blst_fp = undefined;
    if (!inverse.fp(&z_inverse, &point.z)) return false;
    var square: blst.blst_fp = undefined;
    blst.blst_fp_sqr(&square, &z_inverse);
    blst.blst_fp_mul(&out.x, &point.x, &square);
    blst.blst_fp_mul(&square, &square, &z_inverse);
    blst.blst_fp_mul(&out.y, &point.y, &square);
    return true;
}

fn g2ToAffine(out: *blst.blst_p2_affine, point: *const blst.blst_p2) bool {
    var z_inverse: blst.blst_fp2 = undefined;
    if (!inverse.fp2(&z_inverse, &point.z)) return false;
    var square: blst.blst_fp2 = undefined;
    blst.blst_fp2_sqr(&square, &z_inverse);
    blst.blst_fp2_mul(&out.x, &point.x, &square);
    blst.blst_fp2_mul(&square, &square, &z_inverse);
    blst.blst_fp2_mul(&out.y, &point.y, &square);
    return true;
}

/// `blst` takes scalars as little-endian bytes.
fn readScalar(out: *[SCALAR_SIZE]u8, bytes: *const [SCALAR_SIZE]u8) void {
    for (out, 0..) |*byte, index| byte.* = bytes[SCALAR_SIZE - 1 - index];
}

/// G1ADD (0x0B). Input is two G1 points; neither needs to be in the subgroup.
/// Uses direct affine chord/tangent formulas (`1I + 2M + 1S` vs Jacobian `1I + 10M + 5S`).
pub fn g1Add(input: []const u8, output: []u8) Error!void {
    if (input.len != 2 * G1_SIZE or output.len < G1_SIZE) return Error.InvalidInput;
    var first: blst.blst_p1_affine = undefined;
    var second: blst.blst_p1_affine = undefined;
    const first_inf = try readG1(&first, input[0..G1_SIZE], .curve);
    const second_inf = try readG1(&second, input[G1_SIZE..][0..G1_SIZE], .curve);
    if (first_inf) {
        std.mem.copyForwards(u8, output[0..G1_SIZE], input[G1_SIZE..][0..G1_SIZE]);
        return;
    }
    if (second_inf) {
        std.mem.copyForwards(u8, output[0..G1_SIZE], input[0..G1_SIZE]);
        return;
    }

    var dx: blst.blst_fp = undefined;
    var lambda: blst.blst_fp = undefined;
    var inv: blst.blst_fp = undefined;
    blst.blst_fp_sub(&dx, &second.x, &first.x);
    if (fpIsZero(&dx)) {
        var two_y: blst.blst_fp = undefined;
        blst.blst_fp_add(&two_y, &first.y, &second.y);
        if (fpIsZero(&two_y)) {
            @memset(output[0..G1_SIZE], 0);
            return;
        }
        var num: blst.blst_fp = undefined;
        blst.blst_fp_sqr(&num, &first.x);
        blst.blst_fp_mul_by_3(&num, &num);
        if (!inverse.fp(&inv, &two_y)) blst.blst_fp_eucl_inverse(&inv, &two_y);
        blst.blst_fp_mul(&lambda, &num, &inv);
    } else {
        var dy: blst.blst_fp = undefined;
        blst.blst_fp_sub(&dy, &second.y, &first.y);
        if (!inverse.fp(&inv, &dx)) blst.blst_fp_eucl_inverse(&inv, &dx);
        blst.blst_fp_mul(&lambda, &dy, &inv);
    }

    var x3: blst.blst_fp = undefined;
    var y3: blst.blst_fp = undefined;
    var diff: blst.blst_fp = undefined;
    blst.blst_fp_sqr(&x3, &lambda);
    blst.blst_fp_sub(&x3, &x3, &first.x);
    blst.blst_fp_sub(&x3, &x3, &second.x);
    blst.blst_fp_sub(&diff, &first.x, &x3);
    blst.blst_fp_mul(&y3, &lambda, &diff);
    blst.blst_fp_sub(&y3, &y3, &first.y);
    writeFp(output[0..64], &x3);
    writeFp(output[64..128], &y3);
}

/// G2ADD (0x0D). Input is two G2 points; neither needs to be in the subgroup.
/// Uses direct affine chord/tangent formulas (`1I + 2M + 1S` in Fp2).
pub fn g2Add(input: []const u8, output: []u8) Error!void {
    if (input.len != 2 * G2_SIZE or output.len < G2_SIZE) return Error.InvalidInput;
    var first: blst.blst_p2_affine = undefined;
    var second: blst.blst_p2_affine = undefined;
    const first_inf = try readG2(&first, input[0..G2_SIZE], .curve);
    const second_inf = try readG2(&second, input[G2_SIZE..][0..G2_SIZE], .curve);
    if (first_inf) {
        std.mem.copyForwards(u8, output[0..G2_SIZE], input[G2_SIZE..][0..G2_SIZE]);
        return;
    }
    if (second_inf) {
        std.mem.copyForwards(u8, output[0..G2_SIZE], input[0..G2_SIZE]);
        return;
    }

    var dx: blst.blst_fp2 = undefined;
    var lambda: blst.blst_fp2 = undefined;
    var inv: blst.blst_fp2 = undefined;
    blst.blst_fp2_sub(&dx, &second.x, &first.x);
    if (fp2IsZero(&dx)) {
        var two_y: blst.blst_fp2 = undefined;
        blst.blst_fp2_add(&two_y, &first.y, &second.y);
        if (fp2IsZero(&two_y)) {
            @memset(output[0..G2_SIZE], 0);
            return;
        }
        var num: blst.blst_fp2 = undefined;
        blst.blst_fp2_sqr(&num, &first.x);
        blst.blst_fp2_mul_by_3(&num, &num);
        if (!inverse.fp2(&inv, &two_y)) blst.blst_fp2_eucl_inverse(&inv, &two_y);
        blst.blst_fp2_mul(&lambda, &num, &inv);
    } else {
        var dy: blst.blst_fp2 = undefined;
        blst.blst_fp2_sub(&dy, &second.y, &first.y);
        if (!inverse.fp2(&inv, &dx)) blst.blst_fp2_eucl_inverse(&inv, &dx);
        blst.blst_fp2_mul(&lambda, &dy, &inv);
    }

    var x3: blst.blst_fp2 = undefined;
    var y3: blst.blst_fp2 = undefined;
    var diff: blst.blst_fp2 = undefined;
    blst.blst_fp2_sqr(&x3, &lambda);
    blst.blst_fp2_sub(&x3, &x3, &first.x);
    blst.blst_fp2_sub(&x3, &x3, &second.x);
    blst.blst_fp2_sub(&diff, &first.x, &x3);
    blst.blst_fp2_mul(&y3, &lambda, &diff);
    blst.blst_fp2_sub(&y3, &y3, &first.y);
    writeFp(output[0..64], &x3.fp[0]);
    writeFp(output[64..128], &x3.fp[1]);
    writeFp(output[128..192], &y3.fp[0]);
    writeFp(output[192..256], &y3.fp[1]);
}

/// The curve-specific half of an MSM. G1 and G2 share `msm` below.
fn Group(comptime g: enum { g1, g2 }) type {
    return struct {
        const POINT_SIZE = if (g == .g1) G1_SIZE else G2_SIZE;
        const PAIR_SIZE = POINT_SIZE + SCALAR_SIZE;
        const Affine = if (g == .g1) blst.blst_p1_affine else blst.blst_p2_affine;
        const Point = if (g == .g1) blst.blst_p1 else blst.blst_p2;
        const read = if (g == .g1) readG1 else readG2;
        const write = if (g == .g1) writeG1 else writeG2;
        const fromAffine = if (g == .g1) blst.blst_p1_from_affine else blst.blst_p2_from_affine;
        const mult = if (g == .g1) blst.blst_p1_mult else blst.blst_p2_mult;
        const pippenger = if (g == .g1) blst.blst_p1s_mult_pippenger else blst.blst_p2s_mult_pippenger;
        const scratchSize = if (g == .g1)
            blst.blst_p1s_mult_pippenger_scratch_sizeof
        else
            blst.blst_p2s_mult_pippenger_scratch_sizeof;

        /// Validates every pair, then multiplies the ones that can change the
        /// sum. A pair with an infinity point or a zero scalar is validated and
        /// dropped: it adds nothing, and `blst`'s Pippenger expects finite points.
        fn msm(allocator: std.mem.Allocator, input: []const u8, output: []u8) Error!void {
            if (input.len == 0 or input.len % PAIR_SIZE != 0) return Error.InvalidInput;
            if (output.len < POINT_SIZE) return Error.InvalidInput;
            const pairs = input.len / PAIR_SIZE;

            const points = allocator.alloc(Affine, pairs) catch return Error.ComputationFailed;
            defer allocator.free(points);
            const scalars = allocator.alloc([SCALAR_SIZE]u8, pairs) catch return Error.ComputationFailed;
            defer allocator.free(scalars);

            var kept: usize = 0;
            for (0..pairs) |index| {
                const pair = input[index * PAIR_SIZE ..][0..PAIR_SIZE];
                const infinity = try read(&points[kept], pair[0..POINT_SIZE], .subgroup);
                const scalar = pair[POINT_SIZE..PAIR_SIZE];
                if (infinity or isZero(scalar)) continue;
                readScalar(&scalars[kept], scalar);
                kept += 1;
            }

            var result: Point = undefined;
            switch (kept) {
                0 => @memset(std.mem.asBytes(&result), 0),
                1 => {
                    var base: Point = undefined;
                    fromAffine(&base, &points[0]);
                    mult(&result, &base, &scalars[0], SCALAR_BITS);
                },
                else => {
                    const words = (scratchSize(kept) + @sizeOf(blst.limb_t) - 1) / @sizeOf(blst.limb_t);
                    const scratch = allocator.alloc(blst.limb_t, words) catch return Error.ComputationFailed;
                    defer allocator.free(scratch);
                    // A null second entry tells `blst` the first one points at
                    // a contiguous array.
                    const point_list = [2]?*const Affine{ &points[0], null };
                    const scalar_list = [2]?*const u8{ &scalars[0][0], null };
                    pippenger(&result, &point_list, kept, &scalar_list, SCALAR_BITS, scratch.ptr);
                },
            }
            write(output[0..POINT_SIZE], &result);
        }
    };
}

/// G1MSM (0x0C). Input is `k >= 1` pairs of a G1 point and a 32-byte scalar.
/// Every point must be in the subgroup, whatever its scalar.
pub fn g1Msm(allocator: std.mem.Allocator, input: []const u8, output: []u8) Error!void {
    return Group(.g1).msm(allocator, input, output);
}

/// G2MSM (0x0E). Input is `k >= 1` pairs of a G2 point and a 32-byte scalar.
/// Every point must be in the subgroup, whatever its scalar.
pub fn g2Msm(allocator: std.mem.Allocator, input: []const u8, output: []u8) Error!void {
    return Group(.g2).msm(allocator, input, output);
}

/// PAIRING_CHECK (0x0F). Input is `k >= 1` pairs of a G1 and a G2 point.
/// Returns whether the product of the pairings is one. Every point must be in
/// its subgroup, including a point paired with infinity.
pub fn pairingCheck(input: []const u8) Error!bool {
    if (input.len == 0 or input.len % PAIRING_PAIR_SIZE != 0) return Error.InvalidInput;
    const pairs = input.len / PAIRING_PAIR_SIZE;

    var g1s: [PAIRING_CHUNK]blst.blst_p1_affine = undefined;
    var g2s: [PAIRING_CHUNK]blst.blst_p2_affine = undefined;
    const g1_list = [2]?*const blst.blst_p1_affine{ &g1s[0], null };
    const g2_list = [2]?*const blst.blst_p2_affine{ &g2s[0], null };
    var product: blst.blst_fp12 = undefined;
    var started = false;
    var held: usize = 0;

    for (0..pairs) |index| {
        const pair = input[index * PAIRING_PAIR_SIZE ..][0..PAIRING_PAIR_SIZE];
        const g1_infinity = try readG1(&g1s[held], pair[0..G1_SIZE], .subgroup);
        const g2_infinity = try readG2(&g2s[held], pair[G1_SIZE..PAIRING_PAIR_SIZE], .subgroup);
        // A pairing with infinity is one, so the pair leaves the product alone.
        if (!g1_infinity and !g2_infinity) held += 1;
        if (held < PAIRING_CHUNK and index + 1 < pairs) continue;
        if (held == 0) continue;

        var loop: blst.blst_fp12 = undefined;
        blst.blst_miller_loop_n(&loop, &g2_list, &g1_list, held);
        if (started) {
            blst.blst_fp12_mul(&product, &product, &loop);
        } else {
            product = loop;
            started = true;
        }
        held = 0;
    }
    if (!started) return true;

    var result: blst.blst_fp12 = undefined;
    blst.blst_final_exp(&result, &product);
    return blst.blst_fp12_is_one(&result);
}

/// MAP_FP_TO_G1 (0x10). `blst_map_to_g1` applies the simplified SWU map, the
/// 11-isogeny, and cofactor clearing, so the result is in the subgroup.
pub fn mapFpToG1(input: []const u8, output: []u8) Error!void {
    if (input.len != FP_SIZE or output.len != G1_SIZE) return Error.InvalidInput;
    var element: blst.blst_fp = undefined;
    _ = try readFp(&element, input[0..FP_SIZE]);

    var point: blst.blst_p1 = undefined;
    blst.blst_map_to_g1(&point, &element, null);
    writeG1(output[0..G1_SIZE], &point);
}

/// MAP_FP2_TO_G2 (0x11). Input is `c0 || c1`. `blst_map_to_g2` applies the
/// simplified SWU map, the 3-isogeny, and cofactor clearing.
pub fn mapFp2ToG2(input: []const u8, output: []u8) Error!void {
    if (input.len != 2 * FP_SIZE or output.len != G2_SIZE) return Error.InvalidInput;
    var element: blst.blst_fp2 = undefined;
    _ = try readFp(&element.fp[0], input[0..FP_SIZE]);
    _ = try readFp(&element.fp[1], input[FP_SIZE..][0..FP_SIZE]);

    var point: blst.blst_p2 = undefined;
    blst.blst_map_to_g2(&point, &element, null);
    writeG2(output[0..G2_SIZE], &point);
}

/// Variable-time inversion in Fp and Fp2.
///
/// `fp` runs the Bernstein-Yang "safegcd" division steps in batches of 62, the
/// variable-time form libsecp256k1 uses for public inputs. Numbers are held as
/// seven signed 62-bit limbs. Each caller-visible function multiplies its
/// answer by its input and reports failure unless the product is one, so a
/// defect here costs time, never correctness.
const inverse = struct {
    const LIMBS = 7;
    const BATCH = 62;
    const MASK: i64 = (1 << BATCH) - 1;
    /// Division steps always finish within 1110 steps for a 384-bit modulus
    /// (18 batches). The cap bounds the loop if that reasoning is ever wrong.
    const MAX_BATCHES = 32;

    const Signed = [LIMBS]i64;
    /// The transition matrix of one batch, scaled by 2^62.
    const Matrix = struct { u: i64, v: i64, q: i64, r: i64 };

    const MODULUS_SIGNED: Signed = blk: {
        var limbs: Signed = undefined;
        for (&limbs, 0..) |*limb, index| limb.* = @intCast((MODULUS >> (BATCH * index)) & MASK);
        break :blk limbs;
    };

    /// `MODULUS^-1 mod 2^62`, by Newton iteration from the 3-bit inverse.
    const MODULUS_INVERSE: u64 = blk: {
        const low: u64 = @truncate(MODULUS);
        var guess: u64 = low;
        for (0..6) |_| guess *%= 2 -% low *% guess;
        break :blk guess & @as(u64, @intCast(MASK));
    };

    fn toSigned(value: u384) Signed {
        var limbs: Signed = undefined;
        for (&limbs, 0..) |*limb, index| {
            limb.* = @intCast((value >> (BATCH * @as(u9, @intCast(index)))) & @as(u384, @intCast(MASK)));
        }
        return limbs;
    }

    /// Runs 62 division steps on the low limbs of `f` and `g`. Returns the new
    /// `eta` and writes the matrix that applies the same steps to full numbers.
    fn divsteps(eta_in: i64, f0: u64, g0: u64, matrix: *Matrix) i64 {
        var eta = eta_in;
        var f = f0;
        var g = g0;
        var u: u64 = 1;
        var v: u64 = 0;
        var q: u64 = 0;
        var r: u64 = 1;
        var left: u7 = BATCH;
        while (true) {
            const zeros: u6 = @intCast(@ctz(g | (@as(u64, std.math.maxInt(u64)) << @as(u6, @intCast(left)))));
            g >>= zeros;
            u <<= zeros;
            v <<= zeros;
            eta -= zeros;
            left -= zeros;
            if (left == 0) break;
            if (eta < 0) {
                eta = -eta;
                const f_old = f;
                f = g;
                g = 0 -% f_old;
                const u_old = u;
                u = q;
                q = 0 -% u_old;
                const v_old = v;
                v = r;
                r = 0 -% v_old;
            }
            // Cancel up to six low bits of g at once: w = -g / f mod 2^limit.
            const limit: u7 = @intCast(@min(eta + 1, @as(i64, left)));
            const mask = (@as(u64, std.math.maxInt(u64)) >> @as(u6, @intCast(64 - limit))) & 63;
            const w = (f *% g *% (f *% f -% 2)) & mask;
            g +%= f *% w;
            q +%= u *% w;
            r +%= v *% w;
        }
        matrix.* = .{ .u = @bitCast(u), .v = @bitCast(v), .q = @bitCast(q), .r = @bitCast(r) };
        return eta;
    }

    fn low62(value: i128) i64 {
        return @as(i64, @truncate(value)) & MASK;
    }

    /// Applies `matrix / 2^62` to `(d, e)` modulo the field modulus.
    fn updateDe(d: *Signed, e: *Signed, m: *const Matrix) void {
        const sign_d = d[LIMBS - 1] >> 63;
        const sign_e = e[LIMBS - 1] >> 63;
        var multiple_d: i64 = (m.u & sign_d) + (m.v & sign_e);
        var multiple_e: i64 = (m.q & sign_d) + (m.r & sign_e);
        var carry_d: i128 = @as(i128, m.u) * d[0] + @as(i128, m.v) * e[0];
        var carry_e: i128 = @as(i128, m.q) * d[0] + @as(i128, m.r) * e[0];
        // Pick the multiples of the modulus that clear the low 62 bits.
        multiple_d -%= low62(@as(i64, @bitCast(MODULUS_INVERSE *% @as(u64, @bitCast(low62(carry_d))))) +% multiple_d);
        multiple_e -%= low62(@as(i64, @bitCast(MODULUS_INVERSE *% @as(u64, @bitCast(low62(carry_e))))) +% multiple_e);
        carry_d += @as(i128, MODULUS_SIGNED[0]) * multiple_d;
        carry_e += @as(i128, MODULUS_SIGNED[0]) * multiple_e;
        carry_d >>= BATCH;
        carry_e >>= BATCH;
        for (1..LIMBS) |index| {
            const d_limb = d[index];
            const e_limb = e[index];
            carry_d += @as(i128, m.u) * d_limb + @as(i128, m.v) * e_limb;
            carry_e += @as(i128, m.q) * d_limb + @as(i128, m.r) * e_limb;
            carry_d += @as(i128, MODULUS_SIGNED[index]) * multiple_d;
            carry_e += @as(i128, MODULUS_SIGNED[index]) * multiple_e;
            d[index - 1] = low62(carry_d);
            e[index - 1] = low62(carry_e);
            carry_d >>= BATCH;
            carry_e >>= BATCH;
        }
        d[LIMBS - 1] = @truncate(carry_d);
        e[LIMBS - 1] = @truncate(carry_e);
    }

    /// Applies `matrix / 2^62` to the low `len` limbs of `(f, g)`.
    fn updateFg(len: usize, f: *Signed, g: *Signed, m: *const Matrix) void {
        var carry_f: i128 = @as(i128, m.u) * f[0] + @as(i128, m.v) * g[0];
        var carry_g: i128 = @as(i128, m.q) * f[0] + @as(i128, m.r) * g[0];
        carry_f >>= BATCH;
        carry_g >>= BATCH;
        for (1..len) |index| {
            const f_limb = f[index];
            const g_limb = g[index];
            carry_f += @as(i128, m.u) * f_limb + @as(i128, m.v) * g_limb;
            carry_g += @as(i128, m.q) * f_limb + @as(i128, m.r) * g_limb;
            f[index - 1] = low62(carry_f);
            g[index - 1] = low62(carry_g);
            carry_f >>= BATCH;
            carry_g >>= BATCH;
        }
        f[len - 1] = @truncate(carry_f);
        g[len - 1] = @truncate(carry_g);
    }

    /// Reduces `±d` from the range `(-2p, 2p)` into `[0, p)`.
    fn normalize(d: *const Signed, negate: bool) ?u384 {
        var value: i512 = 0;
        for (d, 0..) |limb, index| value += @as(i512, limb) << (BATCH * @as(u9, @intCast(index)));
        if (negate) value = -value;
        for (0..2) |_| {
            if (value < 0) {
                value += MODULUS;
            } else if (value >= MODULUS) {
                value -= MODULUS;
            }
        }
        if (value < 0 or value >= MODULUS) return null;
        return @intCast(value);
    }

    /// The inverse of `x` modulo the field modulus, or null if the division
    /// steps did not end at a gcd of one.
    fn modular(x: u384) ?u384 {
        var d: Signed = @splat(0);
        var e: Signed = @splat(0);
        e[0] = 1;
        var f = MODULUS_SIGNED;
        var g = toSigned(x);
        var eta: i64 = -1;
        var len: usize = LIMBS;
        for (0..MAX_BATCHES) |_| {
            var matrix: Matrix = undefined;
            eta = divsteps(eta, @bitCast(f[0]), @bitCast(g[0]), &matrix);
            updateDe(&d, &e, &matrix);
            updateFg(len, &f, &g, &matrix);
            var rest: i64 = 0;
            for (g[0..len]) |limb| rest |= limb;
            // g reached zero, so f is now ±gcd(x, p).
            if (rest == 0) return finish(&d, &f, len);
            // Drop the top limb once it only holds sign extension.
            const f_top = f[len - 1];
            const g_top = g[len - 1];
            if (len >= 2 and (f_top ^ (f_top >> 63)) == 0 and (g_top ^ (g_top >> 63)) == 0) {
                f[len - 2] |= @bitCast(@as(u64, @bitCast(f_top)) << BATCH);
                g[len - 2] |= @bitCast(@as(u64, @bitCast(g_top)) << BATCH);
                len -= 1;
            }
        }
        return null;
    }

    /// Returns the inverse held in `d` if `f` ended at one or minus one.
    fn finish(d: *const Signed, f: *const Signed, len: usize) ?u384 {
        var value: i512 = 0;
        for (f[0..len], 0..) |limb, index| value += @as(i512, limb) << (BATCH * @as(u9, @intCast(index)));
        if (value == 1) return normalize(d, false);
        if (value == -1) return normalize(d, true);
        return null;
    }

    /// Writes `1 / value` to `out`. Returns false, leaving `out` unspecified,
    /// if the result does not multiply back to one.
    fn fp(out: *blst.blst_fp, value: *const blst.blst_fp) bool {
        var limbs: Limbs = undefined;
        blst.blst_uint64_from_fp(&limbs, value);
        const inverted = modular(fromLimbs(&limbs)) orelse return false;
        limbs = toLimbs(inverted);
        blst.blst_fp_from_uint64(out, &limbs);

        var product: blst.blst_fp = undefined;
        blst.blst_fp_mul(&product, out, value);
        blst.blst_uint64_from_fp(&limbs, &product);
        return std.mem.eql(u64, &limbs, &.{ 1, 0, 0, 0, 0, 0 });
    }

    /// Writes `1 / value` to `out` as `conjugate(value) / norm(value)`.
    fn fp2(out: *blst.blst_fp2, value: *const blst.blst_fp2) bool {
        var norm: blst.blst_fp = undefined;
        var square: blst.blst_fp = undefined;
        blst.blst_fp_sqr(&norm, &value.fp[0]);
        blst.blst_fp_sqr(&square, &value.fp[1]);
        blst.blst_fp_add(&norm, &norm, &square);
        var norm_inverse: blst.blst_fp = undefined;
        if (!fp(&norm_inverse, &norm)) return false;
        blst.blst_fp_mul(&out.fp[0], &value.fp[0], &norm_inverse);
        blst.blst_fp_mul(&out.fp[1], &value.fp[1], &norm_inverse);
        blst.blst_fp_cneg(&out.fp[1], &out.fp[1], true);
        return true;
    }
};

// ============================================================================
// Tests. `arkworks` is the independent Rust implementation of the same wire
// format, so each differential test demands the same bytes or the same error.
// ============================================================================

const testing = std.testing;

/// The Rust `ark-bls12-381` implementation in `bn254_wrapper.rs`, behind the
/// same wire encoding. Only the tests link it.
const arkworks = struct {
    extern fn bls12_381_g1_add(input: [*]const u8, input_len: u32, output: [*]u8, output_len: u32) c_int;
    extern fn bls12_381_g1_mul(input: [*]const u8, input_len: u32, output: [*]u8, output_len: u32) c_int;
    extern fn bls12_381_g1_multiexp(input: [*]const u8, input_len: u32, output: [*]u8, output_len: u32) c_int;
    extern fn bls12_381_g2_add(input: [*]const u8, input_len: u32, output: [*]u8, output_len: u32) c_int;
    extern fn bls12_381_g2_mul(input: [*]const u8, input_len: u32, output: [*]u8, output_len: u32) c_int;
    extern fn bls12_381_g2_multiexp(input: [*]const u8, input_len: u32, output: [*]u8, output_len: u32) c_int;
    extern fn bls12_381_pairing(input: [*]const u8, input_len: u32, output: [*]u8, output_len: u32) c_int;

    const Export = fn ([*]const u8, u32, [*]u8, u32) callconv(.c) c_int;

    fn call(comptime function: Export, input: []const u8, output: []u8) Error!void {
        const input_len = std.math.cast(u32, input.len) orelse return Error.InvalidInput;
        const output_len = std.math.cast(u32, output.len) orelse return Error.InvalidInput;
        return switch (function(input.ptr, input_len, output.ptr, output_len)) {
            0 => {},
            1 => Error.InvalidInput,
            2 => Error.InvalidPoint,
            3 => Error.InvalidScalar,
            else => Error.ComputationFailed,
        };
    }

    pub fn g1Add(input: []const u8, output: []u8) Error!void {
        return call(bls12_381_g1_add, input, output);
    }

    pub fn g1Mul(input: []const u8, output: []u8) Error!void {
        return call(bls12_381_g1_mul, input, output);
    }

    pub fn g1Msm(input: []const u8, output: []u8) Error!void {
        return call(bls12_381_g1_multiexp, input, output);
    }

    pub fn g2Add(input: []const u8, output: []u8) Error!void {
        return call(bls12_381_g2_add, input, output);
    }

    pub fn g2Mul(input: []const u8, output: []u8) Error!void {
        return call(bls12_381_g2_mul, input, output);
    }

    pub fn g2Msm(input: []const u8, output: []u8) Error!void {
        return call(bls12_381_g2_multiexp, input, output);
    }

    pub fn pairingCheck(input: []const u8) Error!bool {
        var output: [32]u8 = undefined;
        try call(bls12_381_pairing, input, &output);
        return output[31] == 1;
    }
};

/// The order of the G1 and G2 subgroups.
const GROUP_ORDER: u256 = 0x73eda753299d7d483339d80809a1d80553bda402fffe5bfeffffffff00000001;

test "inverse.fp matches blst and rejects zero" {
    var prng = std.Random.DefaultPrng.init(0x2537);
    const random = prng.random();
    for (0..2000) |round| {
        var limbs: Limbs = undefined;
        random.bytes(std.mem.asBytes(&limbs));
        // Early rounds use short values so the limb-dropping path runs.
        if (round < 600) for (limbs[1 + round % 6 ..]) |*limb| {
            limb.* = 0;
        };
        limbs = toLimbs(fromLimbs(&limbs) % MODULUS);
        if (round == 0) limbs = toLimbs(1);
        if (round == 1) limbs = toLimbs(MODULUS - 1);
        if (round == 2) limbs = toLimbs(2);
        if (fromLimbs(&limbs) == 0) continue;

        var value: blst.blst_fp = undefined;
        blst.blst_fp_from_uint64(&value, &limbs);
        var expected: blst.blst_fp = undefined;
        blst.blst_fp_eucl_inverse(&expected, &value);
        var actual: blst.blst_fp = undefined;
        try testing.expect(inverse.fp(&actual, &value));
        try testing.expectEqualSlices(u64, &expected.l, &actual.l);
    }

    var zero: blst.blst_fp = undefined;
    blst.blst_fp_from_uint64(&zero, &toLimbs(0));
    var out: blst.blst_fp = undefined;
    try testing.expect(!inverse.fp(&out, &zero));
}

test "inverse.fp2 matches blst and rejects zero" {
    var prng = std.Random.DefaultPrng.init(0x2538);
    const random = prng.random();
    for (0..500) |round| {
        var value: blst.blst_fp2 = undefined;
        for (&value.fp, 0..) |*component, index| {
            var limbs: Limbs = undefined;
            random.bytes(std.mem.asBytes(&limbs));
            limbs = toLimbs(fromLimbs(&limbs) % MODULUS);
            // A zero component leaves the other as the whole norm.
            if (round < 2 and round == index) limbs = toLimbs(0);
            blst.blst_fp_from_uint64(component, &limbs);
        }
        var expected: blst.blst_fp2 = undefined;
        blst.blst_fp2_eucl_inverse(&expected, &value);
        var actual: blst.blst_fp2 = undefined;
        try testing.expect(inverse.fp2(&actual, &value));
        try testing.expectEqualSlices(u64, &expected.fp[0].l, &actual.fp[0].l);
        try testing.expectEqualSlices(u64, &expected.fp[1].l, &actual.fp[1].l);
    }

    var zero: blst.blst_fp2 = undefined;
    blst.blst_fp_from_uint64(&zero.fp[0], &toLimbs(0));
    blst.blst_fp_from_uint64(&zero.fp[1], &toLimbs(0));
    var out: blst.blst_fp2 = undefined;
    try testing.expect(!inverse.fp2(&out, &zero));
}

test "g1Add matches arkworks on subgroup, non-subgroup, infinity, doubling and inverse points" {
    var points: [9][G1_SIZE]u8 = @splat(@splat(0));
    // points[0] stays the point at infinity.
    writeFp(points[1][0..64], &blst.blst_p1_affine_generator().*.x);
    writeFp(points[1][64..128], &blst.blst_p1_affine_generator().*.y);
    // points[2] = -G: the same x with y negated.
    points[2] = points[1];
    std.mem.writeInt(u384, points[2][80..128], MODULUS - std.mem.readInt(u384, points[1][80..128], .big), .big);
    // points[3..6] = 2G, 3G, 4G.
    for (3..6) |index| {
        var mul: [G1_MSM_PAIR_SIZE]u8 = @splat(0);
        @memcpy(mul[0..G1_SIZE], &points[1]);
        mul[G1_MSM_PAIR_SIZE - 1] = @intCast(index - 1);
        try arkworks.g1Mul(&mul, &points[index]);
    }
    // points[6] = (0, 2): on the curve, outside the subgroup.
    points[6][127] = 2;
    // points[7] = (0, -2), its inverse. points[8] = their double.
    std.mem.writeInt(u384, points[7][80..128], MODULUS - 2, .big);
    var doubling: [2 * G1_SIZE]u8 = undefined;
    @memcpy(doubling[0..G1_SIZE], &points[6]);
    @memcpy(doubling[G1_SIZE..], &points[6]);
    try arkworks.g1Add(&doubling, &points[8]);

    for (points) |first| {
        for (points) |second| {
            var input: [2 * G1_SIZE]u8 = undefined;
            @memcpy(input[0..G1_SIZE], &first);
            @memcpy(input[G1_SIZE..], &second);
            var expected: [G1_SIZE]u8 = undefined;
            var actual: [G1_SIZE]u8 = @splat(0xa5);
            try arkworks.g1Add(&input, &expected);
            try g1Add(&input, &actual);
            try testing.expectEqualSlices(u8, &expected, &actual);
        }
    }
}

test "g1Add, g1Msm and pairingCheck reject the encodings arkworks rejects" {
    var generator: [G1_SIZE]u8 = undefined;
    writeFp(generator[0..64], &blst.blst_p1_affine_generator().*.x);
    writeFp(generator[64..128], &blst.blst_p1_affine_generator().*.y);

    var cases: [2 * FP_PADDING + 2 * 4 + 3][G1_SIZE]u8 = undefined;
    var count: usize = 0;
    // Nonzero padding, one byte at a time, in x and then in y.
    for (0..2) |coordinate| {
        for (0..FP_PADDING) |byte| {
            cases[count] = generator;
            cases[count][coordinate * FP_SIZE + byte] = 1;
            count += 1;
        }
    }
    // Coordinates that are not below the modulus.
    for (0..2) |coordinate| {
        for ([_]u384{ MODULUS, MODULUS + 1, MODULUS + 4, std.math.maxInt(u384) }) |value| {
            cases[count] = generator;
            std.mem.writeInt(u384, cases[count][coordinate * FP_SIZE + FP_PADDING ..][0..48], value, .big);
            count += 1;
        }
    }
    // Canonical coordinates off the curve: (1, 1), (0, 1) and (x, 0).
    cases[count] = @splat(0);
    cases[count][63] = 1;
    cases[count][127] = 1;
    count += 1;
    cases[count] = @splat(0);
    cases[count][127] = 1;
    count += 1;
    cases[count] = generator;
    @memset(cases[count][64..128], 0);
    count += 1;
    try testing.expectEqual(cases.len, count);

    var g2: [G2_SIZE]u8 = undefined;
    writeFp(g2[0..64], &blst.blst_p2_affine_generator().*.x.fp[0]);
    writeFp(g2[64..128], &blst.blst_p2_affine_generator().*.x.fp[1]);
    writeFp(g2[128..192], &blst.blst_p2_affine_generator().*.y.fp[0]);
    writeFp(g2[192..256], &blst.blst_p2_affine_generator().*.y.fp[1]);

    for (cases) |point| {
        var output: [G1_SIZE]u8 = undefined;
        // The invalid point in either position of an addition.
        for (0..2) |position| {
            var add: [2 * G1_SIZE]u8 = undefined;
            @memcpy(add[0..G1_SIZE], &generator);
            @memcpy(add[G1_SIZE..], &generator);
            @memcpy(add[position * G1_SIZE ..][0..G1_SIZE], &point);
            try testing.expectError(Error.InvalidPoint, arkworks.g1Add(&add, &output));
            try testing.expectError(Error.InvalidPoint, g1Add(&add, &output));
        }
        // The invalid point after a valid pair, with a zero scalar.
        var msm: [2 * G1_MSM_PAIR_SIZE]u8 = @splat(0);
        @memcpy(msm[0..G1_SIZE], &generator);
        msm[G1_MSM_PAIR_SIZE - 1] = 5;
        @memcpy(msm[G1_MSM_PAIR_SIZE..][0..G1_SIZE], &point);
        try testing.expectError(Error.InvalidPoint, arkworks.g1Msm(&msm, &output));
        try testing.expectError(Error.InvalidPoint, g1Msm(testing.allocator, &msm, &output));
        // The invalid point paired with G2 and with infinity.
        var pair: [PAIRING_PAIR_SIZE]u8 = @splat(0);
        @memcpy(pair[0..G1_SIZE], &point);
        try testing.expectError(Error.InvalidPoint, arkworks.pairingCheck(&pair));
        try testing.expectError(Error.InvalidPoint, pairingCheck(&pair));
        @memcpy(pair[G1_SIZE..], &g2);
        try testing.expectError(Error.InvalidPoint, arkworks.pairingCheck(&pair));
        try testing.expectError(Error.InvalidPoint, pairingCheck(&pair));
    }
}

test "g2Add matches arkworks, and G2 operations reject the encodings arkworks rejects" {
    var points: [6][G2_SIZE]u8 = @splat(@splat(0));
    // points[0] stays the point at infinity. points[1] = G.
    writeFp(points[1][0..64], &blst.blst_p2_affine_generator().*.x.fp[0]);
    writeFp(points[1][64..128], &blst.blst_p2_affine_generator().*.x.fp[1]);
    writeFp(points[1][128..192], &blst.blst_p2_affine_generator().*.y.fp[0]);
    writeFp(points[1][192..256], &blst.blst_p2_affine_generator().*.y.fp[1]);
    // points[2] = -G.
    points[2] = points[1];
    std.mem.writeInt(u384, points[2][144..192], MODULUS - std.mem.readInt(u384, points[1][144..192], .big), .big);
    std.mem.writeInt(u384, points[2][208..256], MODULUS - std.mem.readInt(u384, points[1][208..256], .big), .big);
    // points[3] = 5G.
    var mul: [G2_MSM_PAIR_SIZE]u8 = @splat(0);
    @memcpy(mul[0..G2_SIZE], &points[1]);
    mul[G2_MSM_PAIR_SIZE - 1] = 5;
    try arkworks.g2Mul(&mul, &points[3]);
    // points[4]: the first x = (k, 0) with a square x^3 + 4(1 + i) whose point
    // is outside the subgroup. points[5] = its inverse.
    var outside: blst.blst_p2_affine = undefined;
    var k: u64 = 1;
    while (k < 1000) : (k += 1) {
        var four: blst.blst_fp = undefined;
        blst.blst_fp_from_uint64(&four, &toLimbs(4));
        blst.blst_fp_from_uint64(&outside.x.fp[0], &toLimbs(k));
        blst.blst_fp_from_uint64(&outside.x.fp[1], &toLimbs(0));
        var rhs: blst.blst_fp2 = undefined;
        blst.blst_fp2_sqr(&rhs, &outside.x);
        blst.blst_fp2_mul(&rhs, &rhs, &outside.x);
        blst.blst_fp_add(&rhs.fp[0], &rhs.fp[0], &four);
        blst.blst_fp_add(&rhs.fp[1], &rhs.fp[1], &four);
        if (!blst.blst_fp2_sqrt(&outside.y, &rhs)) continue;
        if (!blst.blst_p2_affine_in_g2(&outside)) break;
    }
    try testing.expect(k < 1000);
    try testing.expect(blst.blst_p2_affine_on_curve(&outside));
    writeFp(points[4][0..64], &outside.x.fp[0]);
    writeFp(points[4][64..128], &outside.x.fp[1]);
    writeFp(points[4][128..192], &outside.y.fp[0]);
    writeFp(points[4][192..256], &outside.y.fp[1]);
    points[5] = points[4];
    std.mem.writeInt(u384, points[5][144..192], (MODULUS - std.mem.readInt(u384, points[4][144..192], .big)) % MODULUS, .big);
    std.mem.writeInt(u384, points[5][208..256], (MODULUS - std.mem.readInt(u384, points[4][208..256], .big)) % MODULUS, .big);

    for (points) |first| {
        for (points) |second| {
            var input: [2 * G2_SIZE]u8 = undefined;
            @memcpy(input[0..G2_SIZE], &first);
            @memcpy(input[G2_SIZE..], &second);
            var expected: [G2_SIZE]u8 = undefined;
            var actual: [G2_SIZE]u8 = @splat(0xa5);
            try arkworks.g2Add(&input, &expected);
            try g2Add(&input, &actual);
            try testing.expectEqualSlices(u8, &expected, &actual);
        }
    }

    // The point outside the subgroup adds, but MSM and pairing refuse it even
    // with a zero scalar or an infinity partner.
    var output: [G2_SIZE]u8 = undefined;
    var msm: [G2_MSM_PAIR_SIZE]u8 = @splat(0);
    @memcpy(msm[0..G2_SIZE], &points[4]);
    try testing.expectError(Error.InvalidPoint, arkworks.g2Msm(&msm, &output));
    try testing.expectError(Error.InvalidPoint, g2Msm(testing.allocator, &msm, &output));
    var pair: [PAIRING_PAIR_SIZE]u8 = @splat(0);
    @memcpy(pair[G1_SIZE..], &points[4]);
    try testing.expectError(Error.InvalidPoint, arkworks.pairingCheck(&pair));
    try testing.expectError(Error.InvalidPoint, pairingCheck(&pair));

    // Each of the four coordinates: nonzero padding, the modulus, and an
    // off-curve value.
    for (0..4) |coordinate| {
        for (0..3) |fault| {
            var point = points[1];
            const field = point[coordinate * FP_SIZE ..][0..FP_SIZE];
            switch (fault) {
                0 => field[coordinate] = 0x80,
                1 => std.mem.writeInt(u384, field[FP_PADDING..], MODULUS, .big),
                else => field[FP_SIZE - 1] ^= 1,
            }
            var add: [2 * G2_SIZE]u8 = @splat(0);
            @memcpy(add[G2_SIZE..], &point);
            try testing.expectError(Error.InvalidPoint, arkworks.g2Add(&add, &output));
            try testing.expectError(Error.InvalidPoint, g2Add(&add, &output));
            @memcpy(msm[0..G2_SIZE], &point);
            try testing.expectError(Error.InvalidPoint, arkworks.g2Msm(&msm, &output));
            try testing.expectError(Error.InvalidPoint, g2Msm(testing.allocator, &msm, &output));
            @memcpy(pair[G1_SIZE..], &point);
            try testing.expectError(Error.InvalidPoint, arkworks.pairingCheck(&pair));
            try testing.expectError(Error.InvalidPoint, pairingCheck(&pair));
        }
    }
}

test "g1Msm matches arkworks for 1 to 32 pairs with edge scalars and infinity points" {
    var generator: [G1_SIZE]u8 = undefined;
    writeFp(generator[0..64], &blst.blst_p1_affine_generator().*.x);
    writeFp(generator[64..128], &blst.blst_p1_affine_generator().*.y);
    const edge_scalars = [_]u256{
        0,               1,               2,                     GROUP_ORDER - 1,
        GROUP_ORDER,     GROUP_ORDER + 1, std.math.maxInt(u256), 1 << 255,
        GROUP_ORDER * 2,
    };

    var prng = std.Random.DefaultPrng.init(0x0c);
    const random = prng.random();
    var input: [32 * G1_MSM_PAIR_SIZE]u8 = undefined;
    for (0..32) |index| {
        const pair = input[index * G1_MSM_PAIR_SIZE ..][0..G1_MSM_PAIR_SIZE];
        // Point index + 1 times the generator, with every fifth one infinity.
        var mul: [G1_MSM_PAIR_SIZE]u8 = @splat(0);
        @memcpy(mul[0..G1_SIZE], &generator);
        mul[G1_MSM_PAIR_SIZE - 1] = @intCast(index + 1);
        try arkworks.g1Mul(&mul, pair[0..G1_SIZE]);
        if (index % 5 == 4) @memset(pair[0..G1_SIZE], 0);
        random.bytes(pair[G1_SIZE..]);
    }

    for (1..33) |pairs| {
        for (0..edge_scalars.len + 1) |variant| {
            var case = input;
            // Put one edge scalar on the last pair, and on the first when it is finite.
            if (variant < edge_scalars.len) {
                std.mem.writeInt(u256, case[pairs * G1_MSM_PAIR_SIZE - SCALAR_SIZE ..][0..SCALAR_SIZE], edge_scalars[variant], .big);
                std.mem.writeInt(u256, case[G1_SIZE..G1_MSM_PAIR_SIZE], edge_scalars[variant], .big);
            }
            var expected: [G1_SIZE]u8 = undefined;
            var actual: [G1_SIZE]u8 = @splat(0xa5);
            try arkworks.g1Msm(case[0 .. pairs * G1_MSM_PAIR_SIZE], &expected);
            try g1Msm(testing.allocator, case[0 .. pairs * G1_MSM_PAIR_SIZE], &actual);
            try testing.expectEqualSlices(u8, &expected, &actual);
        }
    }

    var output: [G1_SIZE]u8 = undefined;
    try testing.expectError(Error.InvalidInput, g1Msm(testing.allocator, input[0..0], &output));
    try testing.expectError(Error.InvalidInput, g1Msm(testing.allocator, input[0 .. G1_MSM_PAIR_SIZE - 1], &output));
    try testing.expectError(Error.InvalidInput, g1Msm(testing.allocator, input[0..G1_MSM_PAIR_SIZE], output[0 .. G1_SIZE - 1]));
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    try testing.expectError(Error.ComputationFailed, g1Msm(failing.allocator(), input[0..G1_MSM_PAIR_SIZE], &output));
}

test "g2Msm matches arkworks for 1 to 32 pairs with edge scalars and infinity points" {
    var generator: [G2_SIZE]u8 = undefined;
    writeFp(generator[0..64], &blst.blst_p2_affine_generator().*.x.fp[0]);
    writeFp(generator[64..128], &blst.blst_p2_affine_generator().*.x.fp[1]);
    writeFp(generator[128..192], &blst.blst_p2_affine_generator().*.y.fp[0]);
    writeFp(generator[192..256], &blst.blst_p2_affine_generator().*.y.fp[1]);
    const edge_scalars = [_]u256{
        0,               1,               2,                     GROUP_ORDER - 1,
        GROUP_ORDER,     GROUP_ORDER + 1, std.math.maxInt(u256), 1 << 255,
        GROUP_ORDER * 2,
    };

    var prng = std.Random.DefaultPrng.init(0x0e);
    const random = prng.random();
    var input: [32 * G2_MSM_PAIR_SIZE]u8 = undefined;
    for (0..32) |index| {
        const pair = input[index * G2_MSM_PAIR_SIZE ..][0..G2_MSM_PAIR_SIZE];
        var mul: [G2_MSM_PAIR_SIZE]u8 = @splat(0);
        @memcpy(mul[0..G2_SIZE], &generator);
        mul[G2_MSM_PAIR_SIZE - 1] = @intCast(index + 1);
        try arkworks.g2Mul(&mul, pair[0..G2_SIZE]);
        if (index % 5 == 4) @memset(pair[0..G2_SIZE], 0);
        random.bytes(pair[G2_SIZE..]);
    }

    for (1..33) |pairs| {
        for (0..edge_scalars.len + 1) |variant| {
            var case = input;
            if (variant < edge_scalars.len) {
                std.mem.writeInt(u256, case[pairs * G2_MSM_PAIR_SIZE - SCALAR_SIZE ..][0..SCALAR_SIZE], edge_scalars[variant], .big);
                std.mem.writeInt(u256, case[G2_SIZE..G2_MSM_PAIR_SIZE], edge_scalars[variant], .big);
            }
            var expected: [G2_SIZE]u8 = undefined;
            var actual: [G2_SIZE]u8 = @splat(0xa5);
            try arkworks.g2Msm(case[0 .. pairs * G2_MSM_PAIR_SIZE], &expected);
            try g2Msm(testing.allocator, case[0 .. pairs * G2_MSM_PAIR_SIZE], &actual);
            try testing.expectEqualSlices(u8, &expected, &actual);
        }
    }

    var output: [G2_SIZE]u8 = undefined;
    try testing.expectError(Error.InvalidInput, g2Msm(testing.allocator, input[0..0], &output));
    try testing.expectError(Error.InvalidInput, g2Msm(testing.allocator, input[0 .. G2_MSM_PAIR_SIZE + 1], &output));
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 1 });
    try testing.expectError(Error.ComputationFailed, g2Msm(failing.allocator(), input[0..G2_MSM_PAIR_SIZE], &output));
}

test "pairingCheck matches arkworks for 1 to 20 pairs, balanced and unbalanced" {
    var g1: [G1_SIZE]u8 = undefined;
    writeFp(g1[0..64], &blst.blst_p1_affine_generator().*.x);
    writeFp(g1[64..128], &blst.blst_p1_affine_generator().*.y);
    var g2: [G2_SIZE]u8 = undefined;
    writeFp(g2[0..64], &blst.blst_p2_affine_generator().*.x.fp[0]);
    writeFp(g2[64..128], &blst.blst_p2_affine_generator().*.x.fp[1]);
    writeFp(g2[128..192], &blst.blst_p2_affine_generator().*.y.fp[0]);
    writeFp(g2[192..256], &blst.blst_p2_affine_generator().*.y.fp[1]);

    // Pair i is (a_i * G1, b_i * G2). The last pair of each case is
    // (-(sum a_i * b_i) * G1, G2) when balanced, which makes the product one.
    var prng = std.Random.DefaultPrng.init(0x0f);
    const random = prng.random();
    for (1..21) |pairs| {
        for (0..4) |variant| {
            var input: [20 * PAIRING_PAIR_SIZE]u8 = @splat(0);
            var sum: u256 = 0;
            for (0..pairs - 1) |index| {
                const pair = input[index * PAIRING_PAIR_SIZE ..][0..PAIRING_PAIR_SIZE];
                const a: u256 = random.int(u64);
                const b: u256 = random.int(u64);
                var mul1: [G1_MSM_PAIR_SIZE]u8 = undefined;
                @memcpy(mul1[0..G1_SIZE], &g1);
                std.mem.writeInt(u256, mul1[G1_SIZE..], a, .big);
                try arkworks.g1Mul(&mul1, pair[0..G1_SIZE]);
                var mul2: [G2_MSM_PAIR_SIZE]u8 = undefined;
                @memcpy(mul2[0..G2_SIZE], &g2);
                std.mem.writeInt(u256, mul2[G2_SIZE..], b, .big);
                try arkworks.g2Mul(&mul2, pair[G1_SIZE..]);
                // Variant 2 turns every third pair into (infinity, Q) or (P, infinity).
                if (variant == 2 and index % 3 == 0) {
                    if (index % 2 == 0) @memset(pair[0..G1_SIZE], 0) else @memset(pair[G1_SIZE..], 0);
                    continue;
                }
                sum = (sum + a * b) % GROUP_ORDER;
            }
            const last = input[(pairs - 1) * PAIRING_PAIR_SIZE ..][0..PAIRING_PAIR_SIZE];
            // Variant 1 is off by one, so the product is not one.
            const closing = (GROUP_ORDER - sum + @intFromBool(variant == 1)) % GROUP_ORDER;
            var mul: [G1_MSM_PAIR_SIZE]u8 = undefined;
            @memcpy(mul[0..G1_SIZE], &g1);
            std.mem.writeInt(u256, mul[G1_SIZE..], closing, .big);
            try arkworks.g1Mul(&mul, last[0..G1_SIZE]);
            @memcpy(last[G1_SIZE..], &g2);
            // Variant 3 is all infinity.
            if (variant == 3) @memset(&input, 0);

            const expected = try arkworks.pairingCheck(input[0 .. pairs * PAIRING_PAIR_SIZE]);
            const actual = try pairingCheck(input[0 .. pairs * PAIRING_PAIR_SIZE]);
            try testing.expectEqual(expected, actual);
            try testing.expectEqual(variant != 1, actual);
        }
    }

    try testing.expectError(Error.InvalidInput, pairingCheck(""));
    var short: [PAIRING_PAIR_SIZE - 1]u8 = @splat(0);
    try testing.expectError(Error.InvalidInput, pairingCheck(&short));
}

test "mapFpToG1 and mapFp2ToG2 return subgroup points and reject non-canonical input" {
    var prng = std.Random.DefaultPrng.init(0x10);
    const random = prng.random();
    for (0..40) |round| {
        var input: [2 * FP_SIZE]u8 = @splat(0);
        for (0..2) |half| {
            var limbs: Limbs = undefined;
            random.bytes(std.mem.asBytes(&limbs));
            var value = fromLimbs(&limbs) % MODULUS;
            if (round == 0) value = 0;
            if (round == 1) value = MODULUS - 1;
            std.mem.writeInt(u384, input[half * FP_SIZE + FP_PADDING ..][0..48], value, .big);
        }

        var g1: [G1_SIZE]u8 = undefined;
        try mapFpToG1(input[0..FP_SIZE], &g1);
        var p1: blst.blst_p1_affine = undefined;
        try testing.expect(!try readG1(&p1, &g1, .subgroup));

        var g2: [G2_SIZE]u8 = undefined;
        try mapFp2ToG2(&input, &g2);
        var p2: blst.blst_p2_affine = undefined;
        try testing.expect(!try readG2(&p2, &g2, .subgroup));
    }

    var g1: [G1_SIZE]u8 = undefined;
    var g2: [G2_SIZE]u8 = undefined;
    for (0..2) |half| {
        var padded: [2 * FP_SIZE]u8 = @splat(0);
        padded[half * FP_SIZE + FP_PADDING - 1] = 1;
        var large: [2 * FP_SIZE]u8 = @splat(0);
        std.mem.writeInt(u384, large[half * FP_SIZE + FP_PADDING ..][0..48], MODULUS, .big);
        try testing.expectError(Error.InvalidPoint, mapFp2ToG2(&padded, &g2));
        try testing.expectError(Error.InvalidPoint, mapFp2ToG2(&large, &g2));
        if (half == 0) {
            try testing.expectError(Error.InvalidPoint, mapFpToG1(padded[0..FP_SIZE], &g1));
            try testing.expectError(Error.InvalidPoint, mapFpToG1(large[0..FP_SIZE], &g1));
        }
    }
    try testing.expectError(Error.InvalidInput, mapFpToG1(g2[0 .. FP_SIZE - 1], &g1));
    try testing.expectError(Error.InvalidInput, mapFp2ToG2(g2[0..FP_SIZE], &g2));
}
