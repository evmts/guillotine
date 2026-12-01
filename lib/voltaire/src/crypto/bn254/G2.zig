const std = @import("std");
const FpMont = @import("FpMont.zig");
const Fp2Mont = @import("Fp2Mont.zig");
const Fr = @import("Fr.zig");
const curve_parameters = @import("curve_parameters.zig");

pub const G2 = @This();
x: Fp2Mont,
y: Fp2Mont,
z: Fp2Mont,

pub const INFINITY = curve_parameters.G2_INFINITY;
pub const GENERATOR = curve_parameters.G2_GENERATOR;

pub const FROBENIUS_X_COEFF = curve_parameters.FROBENIUS_G2_X_COEFF;
pub const FROBENIUS_Y_COEFF = curve_parameters.FROBENIUS_G2_Y_COEFF;

const FROB2_X_SCALAR: FpMont = blk: {
    const c = FROBENIUS_X_COEFF.frobeniusMap().mul(&FROBENIUS_X_COEFF);
    if (c.u1.value != 0) @compileError("expected scalar G2 frobenius2 X coeff");
    break :blk c.u0;
};
const FROB2_Y_SCALAR: FpMont = blk: {
    const c = FROBENIUS_Y_COEFF.frobeniusMap().mul(&FROBENIUS_Y_COEFF);
    if (c.u1.value != 0) @compileError("expected scalar G2 frobenius2 Y coeff");
    break :blk c.u0;
};
const FROB3_X_COEFF: Fp2Mont = FROBENIUS_X_COEFF.scalarMul(&FROB2_X_SCALAR);
const FROB3_Y_COEFF: Fp2Mont = FROBENIUS_Y_COEFF.scalarMul(&FROB2_Y_SCALAR);

pub fn isInfinity(self: *const G2) bool {
    return self.z.u0.value == 0 and self.z.u1.value == 0;
}

pub fn initUnchecked(x: *const Fp2Mont, y: *const Fp2Mont, z: *const Fp2Mont) G2 {
    return G2{ .x = x.*, .y = y.*, .z = z.* };
}

// Checked constructor - validates point is on curve AND in correct subgroup
pub fn init(x: *const Fp2Mont, y: *const Fp2Mont, z: *const Fp2Mont) !G2 {
    const point = G2{ .x = x.*, .y = y.*, .z = z.* };
    if (!point.isOnCurve()) {
        return error.InvalidPoint;
    }
    // CRITICAL: Check subgroup membership to prevent wrong-subgroup attacks
    if (!point.isInSubgroupOnCurve()) {
        return error.NotInSubgroup;
    }
    return point;
}

pub fn toAffine(self: *const G2) G2 {
    if (self.isInfinity()) {
        return INFINITY;
    }
    if (self.z.equal(&Fp2Mont.ONE)) return self.*;
    // Inversion fails only for z = 0, which is the point at infinity.
    const z_inv = self.z.inv() catch |err| switch (err) {
        error.DivisionByZero => return INFINITY,
    };
    const z_inv_sq = z_inv.mul(&z_inv);
    const z_inv_cubed = z_inv_sq.mul(&z_inv);

    return G2{
        .x = self.x.mul(&z_inv_sq),
        .y = self.y.mul(&z_inv_cubed),
        .z = Fp2Mont.ONE,
    };
}

/// The twist curve constant b' = 3/ξ of Y² = X³ + b'.
pub const TWIST_B: Fp2Mont = blk: {
    @setEvalBranchQuota(1_000_000);
    const xi_inv = curve_parameters.XI.inv() catch |err| @compileError(@errorName(err));
    break :blk Fp2Mont.initFromInt(3, 0).mul(&xi_inv);
};

pub fn isOnCurve(self: *const G2) bool {
    if (self.isInfinity()) return true;

    // BN254 Jacobian equation: Y² = X³ + (3/xi)Z⁶
    const y_squared = self.y.square();
    const x_cubed = self.x.square().mul(&self.x);
    if (self.z.equal(&Fp2Mont.ONE)) return y_squared.equal(&x_cubed.add(&TWIST_B));
    const z_squared = self.z.square();
    const z_sixth = z_squared.square().mul(&z_squared);
    const rhs = x_cubed.add(&z_sixth.mul(&TWIST_B));

    return y_squared.equal(&rhs);
}

/// Multiplies by the curve parameter t, scanning its signed digits from the
/// most significant. Every addition has `self` as an operand, so an affine
/// `self` takes the mixed-addition path of `add`.
pub fn mulByCurveParamT(self: *const G2) G2 {
    const exp = curve_parameters.CURVE_PARAM_T_NAF;
    const negated = self.neg();
    var result = INFINITY;
    var index: usize = exp.len;
    while (index > 0) {
        index -= 1;
        result.doubleAssign();
        if (exp[index] == 1) {
            result.addAssign(self);
        } else if (exp[index] == -1) {
            result.addAssign(&negated);
        }
    }
    return result;
}

pub fn isInSubgroup(self: *const G2) bool {
    if (self.isInfinity()) return true;
    if (!self.isOnCurve()) return false;
    return self.isInSubgroupOnCurve();
}

/// Shortest-vector subgroup check (https://eprint.iacr.org/2022/348.pdf)
/// for a point already verified to lie on the twist curve.
pub fn isInSubgroupOnCurve(self: *const G2) bool {
    if (self.isInfinity()) return true;

    const point_times_t = self.mulByCurveParamT();
    const point_times_2t = point_times_t.double();
    const point_times_tp1 = point_times_t.add(self);

    const lhs = point_times_tp1
        .add(&point_times_t.frobenius())
        .add(&point_times_t.frobenius2());
    const rhs = point_times_2t.frobenius3();

    return lhs.equal(&rhs);
}

/// Verifies G2 subgroup membership for an on-curve point `self` given `t_6tp2 = [6t + 2]self`
/// already computed by the Miller loop. Because `#E'(Fp2) = r * (2p - r)` satisfies
/// `gcd(6, #E'(Fp2)) == 1`, multiplying the shortest-vector check by 6 is an exact equivalence:
/// `[6t + 6]Q + psi([6t]Q) + psi^2([6t]Q) == psi^3([12t]Q)`.
pub fn isInSubgroupFromSixTPlusTwo(self: *const G2, t_6tp2: *const G2) bool {
    const q2 = self.double();
    const q4 = q2.double();
    const q_6t = t_6tp2.add(&q2.neg());
    const q_6tp6 = t_6tp2.add(&q4);
    const q_12t = q_6t.double();
    const lhs = q_6tp6
        .add(&q_6t.frobenius())
        .add(&q_6t.frobenius2());
    const rhs = q_12t.frobenius3();
    return lhs.equal(&rhs);
}

pub fn neg(self: *const G2) G2 {
    return G2{
        .x = self.x,
        .y = self.y.neg(),
        .z = self.z,
    };
}

pub fn negAssign(self: *G2) void {
    self.* = self.neg();
}

pub fn equal(self: *const G2, other: *const G2) bool {
    const selfInf = self.isInfinity();
    const otherInf = other.isInfinity();

    if (selfInf and otherInf) {
        return true;
    }
    if (selfInf != otherInf) {
        return false;
    }

    // Both not infinity: cross-multiply to compare
    // For X coordinates: X1/Z1² = X2/Z2² => X1 * Z2² = X2 * Z1²
    const Z1_sq = self.z.mul(&self.z);
    const Z2_sq = other.z.mul(&other.z);
    const X1_Z2_sq = self.x.mul(&Z2_sq);
    const X2_Z1_sq = other.x.mul(&Z1_sq);

    // For Y coordinates: Y1/Z1³ = Y2/Z2³ => Y1 * Z2³ = Y2 * Z1³
    const Z1_cubed = Z1_sq.mul(&self.z);
    const Z2_cubed = Z2_sq.mul(&other.z);
    const Y1_Z2_cubed = self.y.mul(&Z2_cubed);
    const Y2_Z1_cubed = other.y.mul(&Z1_cubed);

    return X1_Z2_sq.equal(&X2_Z1_sq) and Y1_Z2_cubed.equal(&Y2_Z1_cubed);
}

pub fn double(self: *const G2) G2 {
    // Compute intermediate values
    const X_squared = self.x.square(); // X²
    const Y_squared = self.y.square(); // Y²
    const Y_fourth = Y_squared.square(); // Y⁴

    // S = 4XY²
    const S = self.x.mul(&Y_squared).double().double();

    // M = 3X²
    const M = X_squared.double().add(&X_squared);

    // X' = M² - 2S
    const M_squared = M.square();
    const two_S = S.double();
    const x_result = M_squared.sub(&two_S);

    // Y' = M(S - X') - 8Y⁴
    const S_minus_X = S.sub(&x_result);
    const eight_Y_fourth = Y_fourth.double().double().double();
    const y_result = M.mul(&S_minus_X).sub(&eight_Y_fourth);

    // Z' = 2YZ
    const z_result = self.y.mul(&self.z).double();

    return G2{ .x = x_result, .y = y_result, .z = z_result };
}

pub fn doubleAssign(self: *G2) void {
    self.* = self.double();
}

pub fn add(self: *const G2, other: *const G2) G2 {
    if (self.isInfinity()) {
        return other.*;
    }
    if (other.isInfinity()) {
        return self.*;
    }

    // An affine `other` (Z2 = 1) needs none of the Z2 products.
    const mixed = other.z.equal(&Fp2Mont.ONE);

    // Compute U1 = X1 * Z2² and U2 = X2 * Z1²
    const Z1_sq = self.z.square();
    const Z2_sq = if (mixed) Fp2Mont.ONE else other.z.square();
    const U1 = if (mixed) self.x else self.x.mul(&Z2_sq);
    const U2 = other.x.mul(&Z1_sq);

    // Compute S1 = Y1 * Z2³ and S2 = Y2 * Z1³
    const Z1_cubed = Z1_sq.mul(&self.z);
    const S1 = if (mixed) self.y else self.y.mul(&Z2_sq.mul(&other.z));
    const S2 = other.y.mul(&Z1_cubed);

    // Check if points are equal or negatives
    if (U1.equal(&U2)) {
        if (S1.equal(&S2)) {
            return self.double();
        }
        return INFINITY;
    }

    // Compute H = U2 - U1 and R = S2 - S1
    const H = U2.sub(&U1);
    const R = S2.sub(&S1);

    // Compute H², H³, and intermediate values
    const H_sq = H.square();
    const H_cubed = H_sq.mul(&H);
    const U1_H_sq = U1.mul(&H_sq);

    // X3 = R² - H³ - 2*U1*H²
    const R_sq = R.square();
    const two_U1_H_sq = U1_H_sq.double();
    const result_x = R_sq.sub(&H_cubed).sub(&two_U1_H_sq);

    // Y3 = R*(U1*H² - X3) - S1*H³
    const result_y = R.mul(&U1_H_sq.sub(&result_x)).sub(&S1.mul(&H_cubed));

    // Z3 = Z1 * Z2 * H
    const result_z = if (mixed) self.z.mul(&H) else self.z.mul(&other.z).mul(&H);

    return G2{ .x = result_x, .y = result_y, .z = result_z };
}

pub fn addAssign(self: *G2, other: *const G2) void {
    self.* = self.add(other);
}

const ScalarDecomposition = struct {
    k1: i70,
    k2: i70,
    k3: i70,
    k4: i70,
};

pub fn decomposeScalar(scalar: u256) ScalarDecomposition {
    const k: i512 = @intCast(scalar);
    const params = curve_parameters.G2_SCALAR;
    const r_mod = @as(i512, @intCast(curve_parameters.FR_MOD));
    const coeffs = params.projection_coeffs;

    const b1 = @divTrunc(coeffs[0] * k, r_mod);
    const b2 = @divTrunc(coeffs[1] * k, r_mod);
    const b3 = @divTrunc(coeffs[2] * k, r_mod);
    const b4 = @divTrunc(coeffs[3] * k, r_mod);

    const basis = params.lattice_basis;
    const v1 = basis[0];
    const v2 = basis[1];
    const v3 = basis[2];
    const v4 = basis[3];

    const k1 = k - b1 * @as(i512, v1[0]) - b2 * @as(i512, v2[0]) - b3 * @as(i512, v3[0]) - b4 * @as(i512, v4[0]);
    const k2 = -b1 * @as(i512, v1[1]) - b2 * @as(i512, v2[1]) - b3 * @as(i512, v3[1]) - b4 * @as(i512, v4[1]);
    const k3 = -b1 * @as(i512, v1[2]) - b2 * @as(i512, v2[2]) - b3 * @as(i512, v3[2]) - b4 * @as(i512, v4[2]);
    const k4 = -b1 * @as(i512, v1[3]) - b2 * @as(i512, v2[3]) - b3 * @as(i512, v3[3]) - b4 * @as(i512, v4[3]);

    return ScalarDecomposition{
        .k1 = @intCast(k1),
        .k2 = @intCast(k2),
        .k3 = @intCast(k3),
        .k4 = @intCast(k4),
    };
}

pub fn mul(self: *const G2, scalar: *const Fr) G2 {
    return self.mulByInt(scalar.value);
}

pub fn mulByInt(self: *const G2, scalar: u256) G2 {
    if (self.isInfinity() or scalar == 0) {
        return INFINITY;
    }

    const decomposition = decomposeScalar(scalar);

    var base_points = [4]G2{
        self.*,
        self.lambdaEndomorphism(),
        self.gammaEndomorphism(),
        self.gammaLambdaEndomorphism(),
    };

    if (decomposition.k1 < 0) base_points[0].negAssign();
    if (decomposition.k2 < 0) base_points[1].negAssign();
    if (decomposition.k3 < 0) base_points[2].negAssign();
    if (decomposition.k4 < 0) base_points[3].negAssign();

    const precomputed_points = init_precomputed_points(&base_points);

    const k1_abs: u70 = @intCast(@abs(decomposition.k1));
    const k2_abs: u70 = @intCast(@abs(decomposition.k2));
    const k3_abs: u70 = @intCast(@abs(decomposition.k3));
    const k4_abs: u70 = @intCast(@abs(decomposition.k4));

    const window_bits: usize = 70;
    var result = INFINITY;
    var i: usize = 0;
    while (i < window_bits) : (i += 1) {
        result.doubleAssign();
        const bit_index: u7 = @intCast(window_bits - 1 - i);
        const prec_index = get_precomputed_index(k1_abs, k2_abs, k3_abs, k4_abs, bit_index);
        if (prec_index != 0) {
            result.addAssign(&precomputed_points[prec_index]);
        }
    }

    return result;
}

fn get_precomputed_index(k1: u70, k2: u70, k3: u70, k4: u70, i: u7) u4 {
    const k4_bit = @as(u4, @intCast((k4 >> i) & 1));
    const k3_bit = @as(u4, @intCast((k3 >> i) & 1));
    const k2_bit = @as(u4, @intCast((k2 >> i) & 1));
    const k1_bit = @as(u4, @intCast((k1 >> i) & 1));
    return k4_bit << 3 | k3_bit << 2 | k2_bit << 1 | k1_bit;
}

fn init_precomputed_points(points: *const [4]G2) [16]G2 {
    var result: [16]G2 = undefined;
    result[0] = INFINITY;
    inline for (0..4) |i| {
        const current_size = 1 << i;
        for (0..current_size) |j| {
            result[current_size + j] = result[j].add(&points[i]);
        }
    }
    return result;
}

pub fn mulAssign(self: *G2, scalar: *const Fr) void {
    self.* = self.mul(scalar);
}

pub fn frobenius(self: *const G2) G2 {
    return G2{
        .x = self.x.frobeniusMap().mul(&FROBENIUS_X_COEFF),
        .y = self.y.frobeniusMap().mul(&FROBENIUS_Y_COEFF),
        .z = self.z.frobeniusMap(),
    };
}

/// Applies the G2 Frobenius endomorphism twice using scalar Fp coefficients.
pub fn frobenius2(self: *const G2) G2 {
    return G2{
        .x = self.x.scalarMul(&FROB2_X_SCALAR),
        .y = self.y.scalarMul(&FROB2_Y_SCALAR),
        .z = self.z,
    };
}

/// Applies the G2 Frobenius endomorphism three times in one pass.
pub fn frobenius3(self: *const G2) G2 {
    return G2{
        .x = self.x.frobeniusMap().mul(&FROB3_X_COEFF),
        .y = self.y.frobeniusMap().mul(&FROB3_Y_COEFF),
        .z = self.z.frobeniusMap(),
    };
}

pub fn lambdaEndomorphism(self: *const G2) G2 {
    const cube_root = FpMont.init(curve_parameters.G2_SCALAR.cube_root);

    const self_aff = self.toAffine();
    return G2{
        .x = self_aff.x.scalarMul(&cube_root),
        .y = self_aff.y,
        .z = Fp2Mont.ONE,
    };
}

pub fn gammaEndomorphism(self: *const G2) G2 {
    return self.frobenius().frobenius().frobenius();
}

pub fn gammaLambdaEndomorphism(self: *const G2) G2 {
    return self.gammaEndomorphism().lambdaEndomorphism();
}

test "G2.isOnCurve generator" {
    try std.testing.expect(G2.GENERATOR.isOnCurve());
}

test "G2.isOnCurve identity" {
    try std.testing.expect(G2.INFINITY.isOnCurve());
}

test "G2.isOnCurve multiples" {
    const scalars = [_]u256{ 2, 3, 7, 13, 27 };
    for (scalars) |k| {
        var scalar = Fr.init(k);
        const point = G2.GENERATOR.mul(&scalar);
        try std.testing.expect(point.isOnCurve());
    }
}

test "G2.curve order annihilates subgroup points" {
    const order = curve_parameters.FR_MOD;
    const scalars = [_]u256{ 1, 5, 9, 33, 101 };
    for (scalars) |k| {
        var scalar = Fr.init(k);
        const point = G2.GENERATOR.mul(&scalar);
        const multiple = point.mulByInt(order);
        try std.testing.expect(multiple.isInfinity());
    }
}

test "G2.isInSubgroup generator multiples" {
    const scalars = [_]u256{ 1, 7, 19, 123, 98765 };
    for (scalars) |k| {
        var scalar = Fr.init(k);
        const point = G2.GENERATOR.mul(&scalar);
        try std.testing.expect(point.isInSubgroup());
    }
}

test "G2.isInSubgroup non subgroup point" {
    const x = Fp2Mont{ .u0 = FpMont{ .value = 122 }, .u1 = FpMont{ .value = 3333 } };
    const y = Fp2Mont{ .u0 = FpMont{ .value = 4562906498667794019468448659772613644715180855375958127421599247974276735405 }, .u1 = FpMont{ .value = 11306249705311604911826567979787687424320829738512421461876664403170710609448 } };
    const z = Fp2Mont.ONE;
    const point = G2.initUnchecked(&x, &y, &z);
    try std.testing.expect(point.isOnCurve());
    try std.testing.expect(!point.isInSubgroup());
}

test "G2.equal different representations same point" {
    var scalar = Fr.init(11);
    const point = G2.GENERATOR.mul(&scalar);
    const scale = Fp2Mont.initFromInt(5, 0);
    const scale_sq = scale.mul(&scale);
    const scale_cu = scale_sq.mul(&scale);
    const scaled = G2{
        .x = point.x.mul(&scale_sq),
        .y = point.y.mul(&scale_cu),
        .z = point.z.mul(&scale),
    };
    try std.testing.expect(point.equal(&scaled));
}

test "G2.toAffine normalizes coordinates" {
    var scalar = Fr.init(19);
    const projective = G2.GENERATOR.mul(&scalar);
    const affine = projective.toAffine();
    try std.testing.expect(affine.z.equal(&Fp2Mont.ONE));
    try std.testing.expect(projective.equal(&affine));
    try std.testing.expect(affine.isOnCurve());
}

test "G2.add inverse gives infinity" {
    var scalar = Fr.init(23);
    const point = G2.GENERATOR.mul(&scalar);
    const inverse = point.neg();
    const sum = point.add(&inverse);
    try std.testing.expect(sum.isInfinity());
}

test "G2.add commutativity" {
    var s1 = Fr.init(9);
    var s2 = Fr.init(17);
    const p1 = G2.GENERATOR.mul(&s1);
    const p2 = G2.GENERATOR.mul(&s2);
    const left = p1.add(&p2);
    const right = p2.add(&p1);
    try std.testing.expect(left.equal(&right));
}

test "G2.add associativity" {
    var s1 = Fr.init(5);
    var s2 = Fr.init(11);
    var s3 = Fr.init(19);
    const p1 = G2.GENERATOR.mul(&s1);
    const p2 = G2.GENERATOR.mul(&s2);
    const p3 = G2.GENERATOR.mul(&s3);

    var left = p1.add(&p2);
    left.addAssign(&p3);
    var right = p2.add(&p3);
    right.addAssign(&p1);
    try std.testing.expect(left.equal(&right));
}

test "G2.double matches add self" {
    var scalar = Fr.init(29);
    const point = G2.GENERATOR.mul(&scalar);
    const doubled = point.double();
    const sum = point.add(&point);
    try std.testing.expect(doubled.equal(&sum));
}

test "G2.assignment helpers" {
    var s1 = Fr.init(7);
    var s2 = Fr.init(13);
    var p = G2.GENERATOR.mul(&s1);
    const q = G2.GENERATOR.mul(&s2);

    const add_expected = p.add(&q);
    p.addAssign(&q);
    try std.testing.expect(p.equal(&add_expected));

    p = G2.GENERATOR.mul(&s1);
    const double_expected = p.double();
    p.doubleAssign();
    try std.testing.expect(p.equal(&double_expected));

    p = G2.GENERATOR.mul(&s1);
    const neg_expected = p.neg();
    p.negAssign();
    try std.testing.expect(p.equal(&neg_expected));

    p = G2.GENERATOR.mul(&s1);
    var scalar = Fr.init(21);
    const mul_expected = p.mul(&scalar);
    p.mulAssign(&scalar);
    try std.testing.expect(p.equal(&mul_expected));
}

test "G2.mul matches naive ladder" {
    const scalars = [_]u256{ 0, 1, 2, 3, 5, 9, 15, 37 };
    for (scalars) |k| {
        var expected = INFINITY;
        var addend = G2.GENERATOR;
        var tmp = k;
        while (tmp != 0) : (tmp >>= 1) {
            if ((tmp & 1) == 1) {
                expected = expected.add(&addend);
            }
            addend = addend.double();
        }
        const actual = G2.GENERATOR.mulByInt(k);
        try std.testing.expect(expected.equal(&actual));
    }
}

test "G2.mul edge cases" {
    const zero = G2.GENERATOR.mulByInt(0);
    try std.testing.expect(zero.isInfinity());

    const one = G2.GENERATOR.mulByInt(1);
    try std.testing.expect(one.equal(&G2.GENERATOR));

    const near_order = curve_parameters.FR_MOD - 1;
    const neg_point = G2.GENERATOR.neg();
    const result = G2.GENERATOR.mulByInt(near_order);
    try std.testing.expect(result.equal(&neg_point));
}

test "G2.distributivity over addition" {
    var s1 = Fr.init(8);
    var s2 = Fr.init(21);
    const scalar = Fr.init(17);
    const p = G2.GENERATOR.mul(&s1);
    const q = G2.GENERATOR.mul(&s2);

    const lhs = p.mul(&scalar).add(&q.mul(&scalar));
    const rhs = p.add(&q).mul(&scalar);
    try std.testing.expect(lhs.equal(&rhs));
}

test "G2.lambda endomorphism equals multiplication by lambda" {
    const lambda = Fr{ .value = curve_parameters.G2_SCALAR.lambda };
    const scalars = [_]u256{ 1, 3, 17, 55, 1234 };
    for (scalars) |k| {
        var scalar = Fr.init(k);
        const point = G2.GENERATOR.mul(&scalar);
        const by_lambda = point.mul(&lambda);
        const endo = point.lambdaEndomorphism();
        try std.testing.expect(by_lambda.equal(&endo));
    }
}

test "G2.gamma endomorphism equals multiplication by gamma" {
    const gamma = Fr{ .value = curve_parameters.G2_SCALAR.gamma };
    const scalars = [_]u256{ 2, 9, 27, 91 };
    for (scalars) |k| {
        var scalar = Fr.init(k);
        const point = G2.GENERATOR.mul(&scalar);
        const by_gamma = point.mul(&gamma);
        const endo = point.gammaEndomorphism();
        try std.testing.expect(by_gamma.equal(&endo));
    }
}

test "G2.gamma lambda endomorphism equals multiplication by gamma lambda" {
    const gamma_lambda = Fr{ .value = curve_parameters.G2_SCALAR.gamma_lambda };
    const scalars = [_]u256{ 4, 13, 29, 123 };
    for (scalars) |k| {
        var scalar = Fr.init(k);
        const point = G2.GENERATOR.mul(&scalar);
        const composed = point.gammaEndomorphism().lambdaEndomorphism();
        const by_gamma_lambda = point.mul(&gamma_lambda);
        const direct = point.gammaLambdaEndomorphism();
        try std.testing.expect(by_gamma_lambda.equal(&direct));
        try std.testing.expect(composed.equal(&direct));
    }
}

test "G2.frobenius has order 12" {
    var scalar = Fr.init(15);
    const point = G2.GENERATOR.mul(&scalar);
    var iter = point;
    var i: usize = 0;
    while (i < 12) : (i += 1) {
        iter = iter.frobenius();
        try std.testing.expect(iter.isOnCurve());
    }
    try std.testing.expect(iter.equal(&point));
}

test "G2.decomposeScalar recomposes original" {
    const scalars = [_]Fr{
        Fr.init(1),
        Fr.init(56789),
        Fr.init(9876543210),
        Fr.init(curve_parameters.FR_MOD - 5),
        Fr.init(curve_parameters.FR_MOD / 2 + 12345),
    };

    const lambda = @as(i512, @intCast(curve_parameters.G2_SCALAR.lambda));
    const gamma = @as(i512, @intCast(curve_parameters.G2_SCALAR.gamma));
    const gamma_lambda = @as(i512, @intCast(curve_parameters.G2_SCALAR.gamma_lambda));
    const modulus = @as(i512, @intCast(curve_parameters.FR_MOD));

    for (scalars) |scalar_val| {
        const decomposition = G2.decomposeScalar(scalar_val.value);
        const k1 = @as(i512, decomposition.k1);
        const k2 = @as(i512, decomposition.k2);
        const k3 = @as(i512, decomposition.k3);
        const k4 = @as(i512, decomposition.k4);

        var acc = k1;
        acc += lambda * k2;
        acc += gamma * k3;
        acc += gamma_lambda * k4;

        var reconstructed = @mod(acc, modulus);
        if (reconstructed < 0) {
            reconstructed += modulus;
        }
        const expected = @as(i512, @intCast(scalar_val.value));
        try std.testing.expect(reconstructed == expected);
    }
}

test "G2.init validates subgroup membership for valid points" {
    // Generator should be in subgroup
    const gen_affine = G2.GENERATOR.toAffine();
    const valid_point = try G2.init(&gen_affine.x, &gen_affine.y, &gen_affine.z);
    try std.testing.expect(valid_point.isInSubgroup());

    // Multiple of generator should be in subgroup
    var scalar = Fr.init(17);
    const multiple = G2.GENERATOR.mul(&scalar);
    const multiple_affine = multiple.toAffine();
    const valid_multiple = try G2.init(&multiple_affine.x, &multiple_affine.y, &multiple_affine.z);
    try std.testing.expect(valid_multiple.isInSubgroup());

    // Infinity should be in subgroup
    const infinity = try G2.init(&G2.INFINITY.x, &G2.INFINITY.y, &G2.INFINITY.z);
    try std.testing.expect(infinity.isInfinity());
    try std.testing.expect(infinity.isInSubgroup());
}

test "G2.init rejects points not in subgroup" {
    // Known point on curve but not in subgroup
    const x = Fp2Mont{ .u0 = FpMont{ .value = 122 }, .u1 = FpMont{ .value = 3333 } };
    const y = Fp2Mont{ .u0 = FpMont{ .value = 4562906498667794019468448659772613644715180855375958127421599247974276735405 }, .u1 = FpMont{ .value = 11306249705311604911826567979787687424320829738512421461876664403170710609448 } };
    const z = Fp2Mont.ONE;

    // Verify it's on curve but not in subgroup using unchecked constructor
    const unchecked_point = G2.initUnchecked(&x, &y, &z);
    try std.testing.expect(unchecked_point.isOnCurve());
    try std.testing.expect(!unchecked_point.isInSubgroup());

    // Now verify init() rejects it
    const result = G2.init(&x, &y, &z);
    try std.testing.expectError(error.NotInSubgroup, result);
}

test "G2.init rejects points not on curve" {
    // Random point not on curve
    const x = Fp2Mont{ .u0 = FpMont{ .value = 12345 }, .u1 = FpMont{ .value = 67890 } };
    const y = Fp2Mont{ .u0 = FpMont{ .value = 11111 }, .u1 = FpMont{ .value = 22222 } };
    const z = Fp2Mont.ONE;

    // Verify it's not on curve
    const unchecked_point = G2.initUnchecked(&x, &y, &z);
    try std.testing.expect(!unchecked_point.isOnCurve());

    // Now verify init() rejects it
    const result = G2.init(&x, &y, &z);
    try std.testing.expectError(error.InvalidPoint, result);
}

test "G2.TWIST_B is 3/xi" {
    // b' = 3/(9 + u), the EIP-197 twist constant.
    const expected = Fp2Mont.initFromInt(
        19485874751759354771024239261021720505790618469301721065564631296452457478373,
        266929791119991161246907387137283842545076965332900288569378510910307636690,
    );
    try std.testing.expect(TWIST_B.equal(&expected));
    try std.testing.expect(TWIST_B.mul(&curve_parameters.XI).equal(&Fp2Mont.initFromInt(3, 0)));
}

test "G2 mixed addition and mulByCurveParamT match the projective results" {
    const lambda = Fp2Mont.initFromInt(5, 7);
    const lambda_squared = lambda.square();
    var point = G2.GENERATOR;
    for (0..20) |round| {
        const affine = point.toAffine();
        try std.testing.expect(affine.z.equal(&Fp2Mont.ONE));
        // The same point with Z = lambda, so `add` takes the general path.
        const projective = G2{
            .x = affine.x.mul(&lambda_squared),
            .y = affine.y.mul(&lambda_squared.mul(&lambda)),
            .z = lambda,
        };
        try std.testing.expect(affine.equal(&projective));

        const other = affine.double().add(&G2.GENERATOR);
        try std.testing.expect(other.add(&affine).equal(&other.add(&projective)));
        try std.testing.expect(affine.add(&affine).equal(&affine.double()));
        try std.testing.expect(affine.neg().add(&affine).isInfinity());

        const expected = affine.mulByInt(curve_parameters.CURVE_PARAM_T);
        try std.testing.expect(affine.mulByCurveParamT().equal(&expected));
        try std.testing.expect(projective.mulByCurveParamT().equal(&expected));
        try std.testing.expect(affine.isOnCurve() and projective.isOnCurve());
        try std.testing.expect(affine.isInSubgroup() and projective.isInSubgroup());
        point = point.mulByInt(0x9e3779b97f4a7c15 + round);
    }
}
