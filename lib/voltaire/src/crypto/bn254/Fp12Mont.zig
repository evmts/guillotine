const FpMont = @import("FpMont.zig");
const Fp2Mont = @import("Fp2Mont.zig");
const Fp4Mont = @import("Fp4Mont.zig");
const Fp6Mont = @import("Fp6Mont.zig");
const curve_parameters = @import("curve_parameters.zig");

//
// Field extension: F_p12 = F_p6[w] / (w^2 - v)
// Elements: a = a0 + a1*w, where a0, a1 ∈ F_p6 and w^2 = v
//

pub const Fp12Mont = @This();

w0: Fp6Mont,
w1: Fp6Mont,

pub const ZERO = Fp12Mont{ .w0 = Fp6Mont.ZERO, .w1 = Fp6Mont.ZERO };
pub const ONE = Fp12Mont{ .w0 = Fp6Mont.ONE, .w1 = Fp6Mont.ZERO };

pub fn init(w0: *const Fp6Mont, w1: *const Fp6Mont) Fp12Mont {
    return Fp12Mont{ .w0 = w0.*, .w1 = w1.* };
}

pub fn initFromInt(w0_v0_real: u256, w0_v0_imag: u256, w0_v1_real: u256, w0_v1_imag: u256, w0_v2_real: u256, w0_v2_imag: u256, w1_v0_real: u256, w1_v0_imag: u256, w1_v1_real: u256, w1_v1_imag: u256, w1_v2_real: u256, w1_v2_imag: u256) Fp12Mont {
    const w0 = Fp6Mont.initFromInt(w0_v0_real, w0_v0_imag, w0_v1_real, w0_v1_imag, w0_v2_real, w0_v2_imag);
    const w1 = Fp6Mont.initFromInt(w1_v0_real, w1_v0_imag, w1_v1_real, w1_v1_imag, w1_v2_real, w1_v2_imag);
    return Fp12Mont{
        .w0 = w0,
        .w1 = w1,
    };
}

pub fn add(self: *const Fp12Mont, other: *const Fp12Mont) Fp12Mont {
    return Fp12Mont{
        .w0 = self.w0.add(&other.w0),
        .w1 = self.w1.add(&other.w1),
    };
}

pub fn addAssign(self: *Fp12Mont, other: *const Fp12Mont) void {
    self.* = self.add(other);
}

pub fn neg(self: *const Fp12Mont) Fp12Mont {
    return Fp12Mont{
        .w0 = self.w0.neg(),
        .w1 = self.w1.neg(),
    };
}

pub fn negAssign(self: *Fp12Mont) void {
    self.* = self.neg();
}

pub fn sub(self: *const Fp12Mont, other: *const Fp12Mont) Fp12Mont {
    return Fp12Mont{
        .w0 = self.w0.sub(&other.w0),
        .w1 = self.w1.sub(&other.w1),
    };
}

pub fn subAssign(self: *Fp12Mont, other: *const Fp12Mont) void {
    self.* = self.sub(other);
}

/// Karatsuba multiplication: (a0 + a1*w)(b0 + b1*w) mod (w² - v)
pub fn mul(self: *const Fp12Mont, other: *const Fp12Mont) Fp12Mont {
    // a = a0 + a1*w, b = b0 + b1*w, where w² = v
    const a0_b0 = self.w0.mul(&other.w0);
    const a1_b1 = self.w1.mul(&other.w1);

    const a0_plus_a1 = self.w0.add(&self.w1);
    const b0_plus_b1 = other.w0.add(&other.w1);

    const c0 = a0_b0.add(&a1_b1.mulByV()); // a0*b0 + v*a1*b1
    const c1 = a0_plus_a1.mul(&b0_plus_b1).sub(&a0_b0).sub(&a1_b1); // (a0+a1)(b0+b1) - a0*b0 - a1*b1 = a0*b1 + a1*b0

    return Fp12Mont{
        .w0 = c0,
        .w1 = c1,
    };
}

/// Multiplies by a Miller-loop line function, whose only nonzero Fp2
/// coefficients are `w0.v0`, `w1.v0` and `w1.v1`. Equals `mul` by that element
/// at thirteen Fp2 multiplications instead of eighteen.
pub fn mulByLine(self: *const Fp12Mont, w0_v0: *const Fp2Mont, w1_v0: *const Fp2Mont, w1_v1: *const Fp2Mont) Fp12Mont {
    const a0_b0 = self.w0.mulByFp2(w0_v0);
    const a1_b1 = self.w1.mulBySparse01(w1_v0, w1_v1);
    const cross = self.w0.add(&self.w1).mulBySparse01(&w0_v0.add(w1_v0), w1_v1);
    return Fp12Mont{
        .w0 = a0_b0.add(&a1_b1.mulByV()),
        .w1 = cross.sub(&a0_b0).sub(&a1_b1),
    };
}

/// Product of two Miller-loop line functions `(a0, a1, a2)` and `(b0, b1, b2)`.
/// The result has `w1.v2 == 0` and takes 6 Fp2 multiplications.
pub fn mulLines(
    a0: *const Fp2Mont,
    a1: *const Fp2Mont,
    a2: *const Fp2Mont,
    b0: *const Fp2Mont,
    b1: *const Fp2Mont,
    b2: *const Fp2Mont,
) Fp12Mont {
    const m00 = a0.mul(b0);
    const m11 = a1.mul(b1);
    const m22 = a2.mul(b2);
    const m12 = a1.add(a2).mul(&b1.add(b2)).sub(&m11).sub(&m22);
    const m01 = a0.add(a1).mul(&b0.add(b1)).sub(&m00).sub(&m11);
    const m02 = a0.add(a2).mul(&b0.add(b2)).sub(&m00).sub(&m22);
    return .{
        .w0 = .{ .v0 = m00.add(&m22.mulByXi()), .v1 = m11, .v2 = m12 },
        .w1 = .{ .v0 = m01, .v1 = m02, .v2 = Fp2Mont.ZERO },
    };
}

/// Multiplies `self` by a product of two lines (`other.w1.v2 == 0`) in 17 Fp2
/// multiplications (6 + 17 = 23 vs 26 for two separate `mulByLine` calls).
pub fn mulByLinePair(self: *const Fp12Mont, pair: *const Fp12Mont) Fp12Mont {
    const a0_b0 = self.w0.mul(&pair.w0);
    const a1_b1 = self.w1.mulBySparse01(&pair.w1.v0, &pair.w1.v1);
    const b_sum = Fp6Mont{
        .v0 = pair.w0.v0.add(&pair.w1.v0),
        .v1 = pair.w0.v1.add(&pair.w1.v1),
        .v2 = pair.w0.v2,
    };
    const cross = self.w0.add(&self.w1).mul(&b_sum);
    return .{
        .w0 = a0_b0.add(&a1_b1.mulByV()),
        .w1 = cross.sub(&a0_b0).sub(&a1_b1),
    };
}

pub fn mulAssign(self: *Fp12Mont, other: *const Fp12Mont) void {
    self.* = self.mul(other);
}

pub fn div(self: *const Fp12Mont, other: *const Fp12Mont) !Fp12Mont {
    var inverse = try other.inv();
    return self.mul(&inverse);
}

pub fn divAssign(self: *Fp12Mont, other: *const Fp12Mont) !void {
    self.* = try self.div(other);
}

//we use double and add to multiply by a small integer
pub fn mulBySmallInt(self: *const Fp12Mont, other: u8) Fp12Mont {
    var result = ZERO;
    var base = self.*;
    var exp = other;
    while (exp > 0) : (exp >>= 1) {
        if (exp & 1 == 1) {
            result.addAssign(&base);
        }
        base.addAssign(&base);
    }
    return result;
}

pub fn mulBySmallIntAssign(self: *Fp12Mont, other: u8) void {
    self.* = self.mulBySmallInt(other);
}

/// Complex squaring: (a0 + a1*w)² = (a0 + a1)(a0 + v*a1) - a0*a1 - v*a0*a1 + 2*a0*a1*w
pub fn square(self: *const Fp12Mont) Fp12Mont {
    // a = a0 + a1*w, where w² = v
    const a0_a1 = self.w0.mul(&self.w1);
    const a0_plus_a1 = self.w0.add(&self.w1);
    const a0_plus_v_a1 = self.w0.add(&self.w1.mulByV());

    const c0 = a0_plus_a1.mul(&a0_plus_v_a1).sub(&a0_a1).sub(&a0_a1.mulByV()); // (a0+a1)(a0+v*a1) - a0*a1 - v*a0*a1
    const c1 = a0_a1.double(); // 2*a0*a1

    return Fp12Mont{
        .w0 = c0,
        .w1 = c1,
    };
}

pub fn squareAssign(self: *Fp12Mont) void {
    self.* = self.square();
}

pub fn pow(self: *const Fp12Mont, exponent: u256) Fp12Mont {
    var result = ONE;
    var base = self.*;
    var exp = exponent;
    while (exp > 0) : (exp >>= 1) {
        if (exp & 1 == 1) {
            result.mulAssign(&base);
        }
        base.squareAssign();
    }
    return result;
}

pub fn powAssign(self: *Fp12Mont, exponent: u256) void {
    self.* = self.pow(exponent);
}

pub fn inv(self: *const Fp12Mont) !Fp12Mont {
    const w0_squared = self.w0.square();
    const w1_squared = self.w1.square();
    const norm = w0_squared.sub(&w1_squared.mulByV());
    const norm_inv = try norm.inv();

    return Fp12Mont{
        .w0 = self.w0.mul(&norm_inv),
        .w1 = self.w1.mul(&norm_inv).neg(),
    };
}

pub fn invAssign(self: *Fp12Mont) !void {
    self.* = try self.inv();
}

// The inverse of a unary field element is it's conjugate
pub fn unaryInverse(self: *const Fp12Mont) Fp12Mont {
    return Fp12Mont{
        .w0 = self.w0,
        .w1 = self.w1.neg(),
    };
}

pub fn unaryInverseAssign(self: *Fp12Mont) void {
    self.* = self.unaryInverse();
}

pub fn equal(self: *const Fp12Mont, other: *const Fp12Mont) bool {
    return self.w0.equal(&other.w0) and self.w1.equal(&other.w1);
}

const FROB1_W1_V1: Fp2Mont = curve_parameters.FROBENIUS_COEFF_FP6_V1.mul(&curve_parameters.FROBENIUS_COEFF_FP12);
const FROB1_W1_V2: Fp2Mont = curve_parameters.FROBENIUS_COEFF_FP6_V2.mul(&curve_parameters.FROBENIUS_COEFF_FP12);

const FROB2_W0_V1: FpMont = blk: {
    const c = curve_parameters.FROBENIUS_COEFF_FP6_V1.frobeniusMap().mul(&curve_parameters.FROBENIUS_COEFF_FP6_V1);
    if (c.u1.value != 0) @compileError("expected scalar p^2 frobenius coeff");
    break :blk c.u0;
};
const FROB2_W0_V2: FpMont = blk: {
    const c = curve_parameters.FROBENIUS_COEFF_FP6_V2.frobeniusMap().mul(&curve_parameters.FROBENIUS_COEFF_FP6_V2);
    if (c.u1.value != 0) @compileError("expected scalar p^2 frobenius coeff");
    break :blk c.u0;
};
const FROB2_W1_V0: FpMont = blk: {
    const c = curve_parameters.FROBENIUS_COEFF_FP12.frobeniusMap().mul(&curve_parameters.FROBENIUS_COEFF_FP12);
    if (c.u1.value != 0) @compileError("expected scalar p^2 frobenius coeff");
    break :blk c.u0;
};
const FROB2_W1_V2: FpMont = blk: {
    const c = FROB1_W1_V2.frobeniusMap().mul(&FROB1_W1_V2);
    if (c.u1.value != 0) @compileError("expected scalar p^2 frobenius coeff");
    break :blk c.u0;
};

const FROB3_W0_V1: Fp2Mont = curve_parameters.FROBENIUS_COEFF_FP6_V1.scalarMul(&FROB2_W0_V1);
const FROB3_W0_V2: Fp2Mont = curve_parameters.FROBENIUS_COEFF_FP6_V2.scalarMul(&FROB2_W0_V2);
const FROB3_W1_V0: Fp2Mont = curve_parameters.FROBENIUS_COEFF_FP12.scalarMul(&FROB2_W1_V0);
const FROB3_W1_V1: Fp2Mont = FROB1_W1_V1.neg();
const FROB3_W1_V2: Fp2Mont = FROB1_W1_V2.scalarMul(&FROB2_W1_V2);

pub fn frobeniusMap(self: *const Fp12Mont) Fp12Mont {
    return Fp12Mont{
        .w0 = self.w0.frobeniusMap(),
        .w1 = .{
            .v0 = self.w1.v0.frobeniusMap().mul(&curve_parameters.FROBENIUS_COEFF_FP12),
            .v1 = self.w1.v1.frobeniusMap().mul(&FROB1_W1_V1),
            .v2 = self.w1.v2.frobeniusMap().mul(&FROB1_W1_V2),
        },
    };
}

/// Applies the Frobenius endomorphism twice (`x^(p^2)`). Every BN254 p^2
/// coefficient lies in Fp, so this needs only 4 Fp2 scalar muls and 1 neg.
pub fn frobeniusMap2(self: *const Fp12Mont) Fp12Mont {
    return Fp12Mont{
        .w0 = .{
            .v0 = self.w0.v0,
            .v1 = self.w0.v1.scalarMul(&FROB2_W0_V1),
            .v2 = self.w0.v2.scalarMul(&FROB2_W0_V2),
        },
        .w1 = .{
            .v0 = self.w1.v0.scalarMul(&FROB2_W1_V0),
            .v1 = self.w1.v1.neg(),
            .v2 = self.w1.v2.scalarMul(&FROB2_W1_V2),
        },
    };
}

/// Applies the Frobenius endomorphism three times (`x^(p^3)`).
pub fn frobeniusMap3(self: *const Fp12Mont) Fp12Mont {
    return Fp12Mont{
        .w0 = .{
            .v0 = self.w0.v0.frobeniusMap(),
            .v1 = self.w0.v1.frobeniusMap().mul(&FROB3_W0_V1),
            .v2 = self.w0.v2.frobeniusMap().mul(&FROB3_W0_V2),
        },
        .w1 = .{
            .v0 = self.w1.v0.frobeniusMap().mul(&FROB3_W1_V0),
            .v1 = self.w1.v1.frobeniusMap().mul(&FROB3_W1_V1),
            .v2 = self.w1.v2.frobeniusMap().mul(&FROB3_W1_V2),
        },
    };
}

pub fn frobeniusMapAssign(self: *Fp12Mont) void {
    self.* = self.frobeniusMap();
}

/// Raises a cyclotomic-subgroup element to the curve parameter
/// t = 4965661367192848881 with 62 cyclotomic squarings and 17
/// multiplications. `self` must be in the cyclotomic subgroup, as it is
/// after the easy part of the final exponentiation.
///
/// Addition chain (binary exponents):
///   _10001  = 1 + (1 << 4)        _10011  = _10 + _10001
///   _10100  = 1 + _10011          _11001  = _1000 + _10001
///   _100010 = 2 * _10001          _100111 = _10011 + _10100
///   _101001 = _10 + _100111
///   i27 = ((_100010 << 6) + _100 + _11001 << 7) + _11001
///   i44 = ((i27 << 8) + _101001 + _10 << 6) + _10001
///   i70 = (((i44 << 8) + _101001 << 6) + _101001) << 10
///   t   = ((_100111 + i70) << 6) + _101001 + _1000
pub fn powParamT(self: *const Fp12Mont) Fp12Mont {
    const x_10 = self.squareCyclotomic();
    const x_100 = x_10.squareCyclotomic();
    const x_1000 = x_100.squareCyclotomic();
    const x_10001 = self.mul(&x_1000.squareCyclotomic());
    const x_10011 = x_10.mul(&x_10001);
    const x_10100 = self.mul(&x_10011);
    const x_11001 = x_1000.mul(&x_10001);
    const x_100111 = x_10011.mul(&x_10100);
    const x_101001 = x_10.mul(&x_100111);

    var result = x_10001.squareCyclotomic();
    result.squareCyclotomicTimes(6);
    result.mulAssign(&x_100);
    result.mulAssign(&x_11001);
    result.squareCyclotomicTimes(7);
    result.mulAssign(&x_11001);

    result.squareCyclotomicTimes(8);
    result.mulAssign(&x_101001);
    result.mulAssign(&x_10);
    result.squareCyclotomicTimes(6);
    result.mulAssign(&x_10001);

    result.squareCyclotomicTimes(8);
    result.mulAssign(&x_101001);
    result.squareCyclotomicTimes(6);
    result.mulAssign(&x_101001);
    result.squareCyclotomicTimes(10);

    result.mulAssign(&x_100111);
    result.squareCyclotomicTimes(6);
    result.mulAssign(&x_101001);
    result.mulAssign(&x_1000);
    return result;
}

/// Applies `squareCyclotomic` `count` times in place.
/// For runs of length >= 5, uses Karabina compressed cyclotomic squaring
/// (ePrint 2010/542, Theorem 3.1): tracks only `(b, c)` at 2 Fp4 squarings
/// per step instead of 3 (-33% Fp2 squarings) and recovers `a = (w0.v0, w1.v1)`
/// once at the end via a single `Fp2Mont.inv`. Falls back to uncompressed
/// Granger-Scott if `k2 == 0` (e.g., subfield or identity elements).
pub fn squareCyclotomicTimes(self: *Fp12Mont, count: usize) void {
    if (count < 5) {
        for (0..count) |_| self.* = self.squareCyclotomic();
        return;
    }
    var b = Fp4Mont{
        .y0 = self.w1.v0,
        .y1 = self.w0.v2,
    };
    var c = Fp4Mont{
        .y0 = self.w0.v1,
        .y1 = self.w1.v2,
    };
    for (0..count) |_| {
        const b_sq = b.square();
        const c_sq_y = c.square().mulByY();
        const next_b = c_sq_y.add(&b.conj()).double().add(&c_sq_y);
        const next_c = b_sq.sub(&c.conj()).double().add(&b_sq);
        b = next_b;
        c = next_c;
    }
    const k2 = b.y0;
    const k3 = b.y1;
    const k4 = c.y0;
    const k5 = c.y1;
    if (k2.equal(&Fp2Mont.ZERO)) {
        for (0..count) |_| self.* = self.squareCyclotomic();
        return;
    }
    // Karabina Theorem 3.1 (k2 != 0):
    //   k1 = (k5^2 * xi + 3*k4^2 - 2*k3) / (4*k2)
    //   k0 = (2*k1^2 + k2*k5 - 3*k3*k4) * xi + 1
    const k4_sq = k4.square();
    const three_k4_sq = k4_sq.double().add(&k4_sq);
    const num = k5.square().mulByXi().add(&three_k4_sq).sub(&k3.double());
    const den = k2.double().double();
    const den_inv = den.inv() catch {
        for (0..count) |_| self.* = self.squareCyclotomic();
        return;
    };
    const k1 = num.mul(&den_inv);
    const k3_k4 = k3.mul(&k4);
    const three_k3_k4 = k3_k4.double().add(&k3_k4);
    const k0 = k1.square().double().add(&k2.mul(&k5)).sub(&three_k3_k4).mulByXi().add(&Fp2Mont.ONE);
    self.* = .{
        .w0 = .{ .v0 = k0, .v1 = k4, .v2 = k3 },
        .w1 = .{ .v0 = k2, .v1 = k1, .v2 = k5 },
    };
}

pub fn powParamTAssign(self: *Fp12Mont) void {
    self.* = self.powParamT();
}

// faster squaring for cyclotomic elements
// Granger and Scott, https://eprint.iacr.org/2009/565.pdf
pub fn squareCyclotomic(self: *const Fp12Mont) Fp12Mont {
    const a = Fp4Mont{
        .y0 = self.w0.v0,
        .y1 = self.w1.v1,
    };
    const b = Fp4Mont{
        .y0 = self.w1.v0,
        .y1 = self.w0.v2,
    };
    const c = Fp4Mont{
        .y0 = self.w0.v1,
        .y1 = self.w1.v2,
    };

    // 3*x ∓ 2*y is computed as 2*(x ∓ y) + x.
    const a_sq = a.square();
    const b_sq = b.square();
    const c_sq_y = c.square().mulByY();
    const A = a_sq.sub(&a.conj()).double().add(&a_sq);
    const B = c_sq_y.add(&b.conj()).double().add(&c_sq_y);
    const C = b_sq.sub(&c.conj()).double().add(&b_sq);

    const result1 = Fp6Mont{
        .v0 = A.y0,
        .v1 = C.y0,
        .v2 = B.y1,
    };
    const result2 = Fp6Mont{
        .v0 = B.y0,
        .v1 = A.y1,
        .v2 = C.y1,
    };

    return Fp12Mont{
        .w0 = result1,
        .w1 = result2,
    };
}

pub fn squareCyclotomicAssign(self: *Fp12Mont) void {
    self.* = self.squareCyclotomic();
}

// ============================================================================
// TESTS - Following patterns from FpMont.zig and Fp2Mont.zig
// ============================================================================

const std = @import("std");

fn fp12mont(w0_v0_real: u256, w0_v0_imag: u256, w0_v1_real: u256, w0_v1_imag: u256, w0_v2_real: u256, w0_v2_imag: u256, w1_v0_real: u256, w1_v0_imag: u256, w1_v1_real: u256, w1_v1_imag: u256, w1_v2_real: u256, w1_v2_imag: u256) Fp12Mont {
    return Fp12Mont.initFromInt(w0_v0_real, w0_v0_imag, w0_v1_real, w0_v1_imag, w0_v2_real, w0_v2_imag, w1_v0_real, w1_v0_imag, w1_v1_real, w1_v1_imag, w1_v2_real, w1_v2_imag);
}

fn expectFp12MontEqual(expected: Fp12Mont, actual: Fp12Mont) !void {
    try std.testing.expect(expected.equal(&actual));
}

test "Fp12Mont.init basic initialization" {
    const a = fp12mont(123, 456, 789, 101112, 131415, 161718, 192021, 222324, 252627, 282930, 313233, 343536);
    const expected = Fp12Mont{
        .w0 = Fp6Mont.initFromInt(123, 456, 789, 101112, 131415, 161718),
        .w1 = Fp6Mont.initFromInt(192021, 222324, 252627, 282930, 313233, 343536),
    };
    try expectFp12MontEqual(expected, a);
}

test "Fp12Mont.init with modular reduction" {
    const a = fp12mont(curve_parameters.FP_MOD + 5, curve_parameters.FP_MOD + 10, curve_parameters.FP_MOD + 15, curve_parameters.FP_MOD + 20, curve_parameters.FP_MOD + 25, curve_parameters.FP_MOD + 30, curve_parameters.FP_MOD + 35, curve_parameters.FP_MOD + 40, curve_parameters.FP_MOD + 45, curve_parameters.FP_MOD + 50, curve_parameters.FP_MOD + 55, curve_parameters.FP_MOD + 60);
    const expected = fp12mont(5, 10, 15, 20, 25, 30, 35, 40, 45, 50, 55, 60);
    try expectFp12MontEqual(expected, a);
}

test "Fp12Mont.add basic addition" {
    const a = fp12mont(10, 20, 30, 40, 50, 60, 70, 80, 90, 100, 110, 120);
    const b = fp12mont(130, 140, 150, 160, 170, 180, 190, 200, 210, 220, 230, 240);
    const result = a.add(&b);
    try expectFp12MontEqual(fp12mont(140, 160, 180, 200, 220, 240, 260, 280, 300, 320, 340, 360), result);
}

test "Fp12Mont.add with zero" {
    const a = fp12mont(100, 200, 300, 400, 500, 600, 700, 800, 900, 1000, 1100, 1200);
    const zero = fp12mont(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
    const result = a.add(&zero);
    try expectFp12MontEqual(a, result);
}

test "Fp12Mont.add with modular reduction" {
    const a = fp12mont(curve_parameters.FP_MOD - 1, curve_parameters.FP_MOD - 2, curve_parameters.FP_MOD - 3, curve_parameters.FP_MOD - 4, curve_parameters.FP_MOD - 5, curve_parameters.FP_MOD - 6, curve_parameters.FP_MOD - 7, curve_parameters.FP_MOD - 8, curve_parameters.FP_MOD - 9, curve_parameters.FP_MOD - 10, curve_parameters.FP_MOD - 11, curve_parameters.FP_MOD - 12);
    const b = fp12mont(5, 10, 15, 20, 25, 30, 35, 40, 45, 50, 55, 60);
    const result = a.add(&b);
    try expectFp12MontEqual(fp12mont(4, 8, 12, 16, 20, 24, 28, 32, 36, 40, 44, 48), result);
}

test "Fp12Mont.add commutative property" {
    const a = fp12mont(15, 25, 35, 45, 55, 65, 75, 85, 95, 105, 115, 125);
    const b = fp12mont(135, 145, 155, 165, 175, 185, 195, 205, 215, 225, 235, 245);
    const result1 = a.add(&b);
    const result2 = b.add(&a);
    try expectFp12MontEqual(result1, result2);
}

test "Fp12Mont.neg basic negation" {
    const a = fp12mont(100, 200, 300, 400, 500, 600, 700, 800, 900, 1000, 1100, 1200);
    const result = a.neg();
    const expected = fp12mont(curve_parameters.FP_MOD - 100, curve_parameters.FP_MOD - 200, curve_parameters.FP_MOD - 300, curve_parameters.FP_MOD - 400, curve_parameters.FP_MOD - 500, curve_parameters.FP_MOD - 600, curve_parameters.FP_MOD - 700, curve_parameters.FP_MOD - 800, curve_parameters.FP_MOD - 900, curve_parameters.FP_MOD - 1000, curve_parameters.FP_MOD - 1100, curve_parameters.FP_MOD - 1200);
    try expectFp12MontEqual(expected, result);
}

test "Fp12Mont.neg double negation" {
    const a = fp12mont(123, 456, 789, 101112, 131415, 161718, 192021, 222324, 252627, 282930, 313233, 343536);
    const result = a.neg().neg();
    try expectFp12MontEqual(a, result);
}

test "Fp12Mont.neg of zero" {
    const zero = fp12mont(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
    const result = zero.neg();
    const expected = fp12mont(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
    try expectFp12MontEqual(expected, result);
}

test "Fp12Mont.sub basic subtraction" {
    const a = fp12mont(100, 150, 200, 250, 300, 350, 400, 450, 500, 550, 600, 650);
    const b = fp12mont(30, 50, 70, 90, 110, 130, 150, 170, 190, 210, 230, 250);
    const result = a.sub(&b);
    try expectFp12MontEqual(fp12mont(70, 100, 130, 160, 190, 220, 250, 280, 310, 340, 370, 400), result);
}

test "Fp12Mont.sub with zero" {
    const a = fp12mont(100, 200, 300, 400, 500, 600, 700, 800, 900, 1000, 1100, 1200);
    const zero = fp12mont(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
    const result = a.sub(&zero);
    try expectFp12MontEqual(a, result);
}

test "Fp12Mont.sub from zero" {
    const a = fp12mont(25, 35, 45, 55, 65, 75, 85, 95, 105, 115, 125, 135);
    const zero = fp12mont(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
    const result = zero.sub(&a);
    try expectFp12MontEqual(a.neg(), result);
}

test "Fp12Mont.mul basic multiplication" {
    const a = fp12mont(1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0); // 1
    const b = fp12mont(0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0); // w
    const result = a.mul(&b);
    try expectFp12MontEqual(fp12mont(0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0), result);
}

test "Fp12Mont.mul with zero" {
    const a = fp12mont(100, 200, 300, 400, 500, 600, 700, 800, 900, 1000, 1100, 1200);
    const zero = fp12mont(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
    const result = a.mul(&zero);
    try expectFp12MontEqual(zero, result);
}

test "Fp12Mont.mul with one" {
    const a = fp12mont(123, 456, 789, 101112, 131415, 161718, 192021, 222324, 252627, 282930, 313233, 343536);
    const one = fp12mont(1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
    const result = a.mul(&one);
    try expectFp12MontEqual(a, result);
}

test "Fp12Mont.mul commutative property" {
    const a = fp12mont(6, 8, 10, 12, 14, 16, 18, 20, 22, 24, 26, 28);
    const b = fp12mont(3, 5, 7, 9, 11, 13, 15, 17, 19, 21, 23, 25);
    const result1 = a.mul(&b);
    const result2 = b.mul(&a);
    try expectFp12MontEqual(result1, result2);
}

test "Fp12Mont.square basic squaring" {
    const a = fp12mont(2, 1, 1, 2, 3, 1, 1, 2, 3, 1, 2, 1);
    const result_square = a.square();
    const result_mul = a.mul(&a);
    try expectFp12MontEqual(result_square, result_mul);
}

test "Fp12Mont.square of zero" {
    const zero = fp12mont(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
    const result = zero.square();
    try expectFp12MontEqual(zero, result);
}

test "Fp12Mont.square of one" {
    const one = fp12mont(1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
    const result = one.square();
    try expectFp12MontEqual(one, result);
}

test "Fp12Mont.pow to power of zero" {
    const a = fp12mont(123, 456, 789, 101112, 131415, 161718, 192021, 222324, 252627, 282930, 313233, 343536);
    const result = a.pow(0);
    try expectFp12MontEqual(fp12mont(1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0), result);
}

test "Fp12Mont.pow to power of one" {
    const a = fp12mont(123, 456, 789, 101112, 131415, 161718, 192021, 222324, 252627, 282930, 313233, 343536);
    const result = a.pow(1);
    try expectFp12MontEqual(a, result);
}

test "Fp12Mont.pow basic power" {
    const a = fp12mont(2, 1, 1, 0, 0, 1, 1, 0, 0, 1, 2, 1);
    const result = a.pow(2);
    const expected = a.mul(&a);
    try expectFp12MontEqual(expected, result);
}

test "Fp12Mont.pow with base zero" {
    const a = fp12mont(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
    const result = a.pow(5);
    try expectFp12MontEqual(fp12mont(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0), result);
}

test "Fp12Mont.pow with base one" {
    const a = fp12mont(1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
    const result = a.pow(100);
    try expectFp12MontEqual(fp12mont(1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0), result);
}

test "Fp12Mont.mulBySmallInt basic multiplication" {
    const a = fp12mont(2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13);
    const result = a.mulBySmallInt(3);
    try expectFp12MontEqual(fp12mont(6, 9, 12, 15, 18, 21, 24, 27, 30, 33, 36, 39), result);
}

test "Fp12Mont.mulBySmallInt with zero" {
    const a = fp12mont(10, 20, 30, 40, 50, 60, 70, 80, 90, 100, 110, 120);
    const result = a.mulBySmallInt(0);
    try expectFp12MontEqual(fp12mont(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0), result);
}

test "Fp12Mont.mulBySmallInt with one" {
    const a = fp12mont(123, 456, 789, 101112, 131415, 161718, 192021, 222324, 252627, 282930, 313233, 343536);
    const result = a.mulBySmallInt(1);
    try expectFp12MontEqual(a, result);
}

test "Fp12Mont.inv basic inverse" {
    const a = fp12mont(3, 4, 1, 2, 5, 6, 7, 8, 9, 10, 11, 12);
    const a_inv = try a.inv();
    const product = a.mul(&a_inv);
    try expectFp12MontEqual(fp12mont(1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0), product);
}

test "Fp12Mont.inv of one" {
    const one = fp12mont(1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
    const result = try one.inv();
    try expectFp12MontEqual(one, result);
}

test "Fp12Mont.inv double inverse" {
    const a = fp12mont(17, 23, 29, 31, 37, 41, 43, 47, 53, 59, 61, 67);
    const a_inv = try a.inv();
    const a_double_inv = try a_inv.inv();
    try expectFp12MontEqual(a, a_double_inv);
}

test "Fp12Mont.unaryInverse basic operation" {
    const a = fp12mont(5, 7, 9, 11, 13, 15, 17, 19, 21, 23, 25, 27);
    const result = a.unaryInverse();
    // Verify unaryInverse is indeed the conjugate: (a0, a1) -> (a0, -a1)
    const expected = fp12mont(5, 7, 9, 11, 13, 15, curve_parameters.FP_MOD - 17, curve_parameters.FP_MOD - 19, curve_parameters.FP_MOD - 21, curve_parameters.FP_MOD - 23, curve_parameters.FP_MOD - 25, curve_parameters.FP_MOD - 27);
    try expectFp12MontEqual(expected, result);
}

test "Fp12Mont.unaryInverse double application" {
    const a = fp12mont(123, 456, 789, 101112, 131415, 161718, 192021, 222324, 252627, 282930, 313233, 343536);
    const result = a.unaryInverse().unaryInverse();
    try expectFp12MontEqual(a, result);
}

test "Fp12Mont.equal basic equality" {
    const a = fp12mont(123, 456, 789, 101112, 131415, 161718, 192021, 222324, 252627, 282930, 313233, 343536);
    const b = fp12mont(123, 456, 789, 101112, 131415, 161718, 192021, 222324, 252627, 282930, 313233, 343536);
    try std.testing.expect(a.equal(&b));
}

test "Fp12Mont.equal different values" {
    const a = fp12mont(123, 456, 789, 101112, 131415, 161718, 192021, 222324, 252627, 282930, 313233, 343536);
    const b = fp12mont(321, 456, 789, 101112, 131415, 161718, 192021, 222324, 252627, 282930, 313233, 343536);
    try std.testing.expect(!a.equal(&b));
}

test "Fp12Mont.equal reflexive property" {
    const a = fp12mont(111, 222, 333, 444, 555, 666, 777, 888, 999, 1010, 1111, 1212);
    try std.testing.expect(a.equal(&a));
}

test "Fp12Mont.frobeniusMap basic operation" {
    const a = fp12mont(5, 7, 9, 11, 13, 15, 17, 19, 21, 23, 25, 27);
    const result = a.frobeniusMap();
    // Verify Frobenius map changes the element (unless it's in the base field)
    try std.testing.expect(!a.equal(&result));
    // Verify 12th power of Frobenius returns to original element (in Fp12)
    var current = a;
    for (0..12) |_| {
        current = current.frobeniusMap();
    }
    try expectFp12MontEqual(a, current);
}

test "Fp12Mont.powParamT basic operation" {
    const pairing = @import("pairing.zig");
    const a = fp12mont(2, 1, 1, 2, 3, 1, 1, 2, 3, 1, 2, 1);
    const a_cycl = try pairing.finalExponentiationEasyPart(&a);
    const result = a_cycl.powParamT();
    // Verify it's equivalent to a.pow(curve_parameters.CURVE_PARAM_T)
    const expected = a_cycl.pow(curve_parameters.CURVE_PARAM_T);
    try expectFp12MontEqual(expected, result);
    // Verify for identity element
    const one = fp12mont(1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
    const one_result = one.powParamT();
    try expectFp12MontEqual(one, one_result);
}

test "Fp12Mont.squareCyclotomic basic operation" {
    // Test with identity element - this should always work
    const pairing = @import("pairing.zig");
    const one = fp12mont(1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
    const one_squared = one.squareCyclotomic();
    try expectFp12MontEqual(one, one_squared);

    // Test with a non-trivial element
    const a = fp12mont(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12);
    const a_cycl = try pairing.finalExponentiationEasyPart(&a);
    const result = a_cycl.squareCyclotomic();
    const result2 = a_cycl.square();

    try std.testing.expect(result.equal(&result2));
}

// Mathematical property tests

test "Fp12Mont.mul distributive property over addition" {
    const a = fp12mont(123, 456, 789, 101112, 131415, 161718, 192021, 222324, 252627, 282930, 313233, 343536);
    const b = fp12mont(13, 17, 19, 23, 29, 31, 37, 41, 43, 47, 53, 59);
    const c = fp12mont(61, 67, 71, 73, 79, 83, 89, 97, 101, 103, 107, 109);
    const left = a.mul(&b.add(&c));
    const right = a.mul(&b).add(&a.mul(&c));
    try expectFp12MontEqual(left, right);
}

test "Fp12Mont.mul associative property" {
    const a = fp12mont(12, 34, 56, 78, 90, 12, 34, 56, 78, 90, 12, 34);
    const b = fp12mont(11, 13, 17, 19, 23, 29, 31, 37, 41, 43, 47, 53);
    const c = fp12mont(59, 61, 67, 71, 73, 79, 83, 89, 97, 101, 103, 107);
    const left = a.mul(&b).mul(&c);
    const right = a.mul(&b.mul(&c));
    try expectFp12MontEqual(left, right);
}

test "Fp12Mont.mulByLine matches mul by the same sparse element" {
    var prng = std.Random.DefaultPrng.init(0xb258);
    const random = prng.random();
    for (0..200) |round| {
        var a = ONE;
        const coefficients: [6]*Fp2Mont = .{ &a.w0.v0, &a.w0.v1, &a.w0.v2, &a.w1.v0, &a.w1.v1, &a.w1.v2 };
        for (coefficients) |coefficient| {
            coefficient.* = Fp2Mont.initFromInt(random.int(u256), random.int(u256));
        }
        var line = Fp12Mont{ .w0 = Fp6Mont.ZERO, .w1 = Fp6Mont.ZERO };
        line.w0.v0 = Fp2Mont.initFromInt(random.int(u256), random.int(u256));
        line.w1.v0 = Fp2Mont.initFromInt(random.int(u256), random.int(u256));
        line.w1.v1 = Fp2Mont.initFromInt(random.int(u256), random.int(u256));
        if (round == 0) a = ONE;
        if (round == 1) line.w0.v0 = Fp2Mont.ZERO;
        if (round == 2) line.w1.v1 = Fp2Mont.ZERO;
        try std.testing.expect(a.mul(&line).equal(&a.mulByLine(&line.w0.v0, &line.w1.v0, &line.w1.v1)));
    }
}

test "Fp12Mont.squareCyclotomic matches square on cyclotomic elements" {
    var prng = std.Random.DefaultPrng.init(0xb259);
    const random = prng.random();
    for (0..20) |_| {
        var a = ONE;
        const coefficients: [6]*Fp2Mont = .{ &a.w0.v0, &a.w0.v1, &a.w0.v2, &a.w1.v0, &a.w1.v1, &a.w1.v2 };
        for (coefficients) |coefficient| {
            coefficient.* = Fp2Mont.initFromInt(random.int(u256), random.int(u256));
        }
        // a^((p^6 - 1)(p^2 + 1)) lies in the cyclotomic subgroup.
        var cyclotomic = a.unaryInverse().mul(&try a.inv());
        cyclotomic = cyclotomic.frobeniusMap().frobeniusMap().mul(&cyclotomic);
        try std.testing.expect(cyclotomic.square().equal(&cyclotomic.squareCyclotomic()));
    }
}

test "Fp12Mont.powParamT addition chain matches square-and-multiply" {
    const pairing = @import("pairing.zig");
    const seeds = [_]Fp12Mont{
        fp12mont(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12),
        fp12mont(2, 1, 1, 2, 3, 1, 1, 2, 3, 1, 2, 1),
        fp12mont(curve_parameters.FP_MOD - 1, 0, 7, curve_parameters.FP_MOD - 2, 0, 3, 5, 0, 0, 11, 13, 1),
    };
    for (seeds) |seed| {
        var element = try pairing.finalExponentiationEasyPart(&seed);
        for (0..4) |_| {
            try expectFp12MontEqual(element.pow(curve_parameters.CURVE_PARAM_T), element.powParamT());
            element = element.powParamT();
        }
    }
}

test "Fp12Mont.squareCyclotomicTimes repeats the cyclotomic squaring" {
    const pairing = @import("pairing.zig");
    const seed = fp12mont(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12);
    const element = try pairing.finalExponentiationEasyPart(&seed);
    var repeated = element;
    repeated.squareCyclotomicTimes(0);
    try expectFp12MontEqual(element, repeated);
    repeated.squareCyclotomicTimes(5);
    try expectFp12MontEqual(element.pow(32), repeated);
}
