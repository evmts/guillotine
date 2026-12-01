const Fr = @import("Fr.zig");
const G1 = @import("G1.zig");
const G2 = @import("G2.zig");
const FpMont = @import("FpMont.zig");
const Fp2Mont = @import("Fp2Mont.zig");
const Fp6Mont = @import("Fp6Mont.zig");
const Fp12Mont = @import("Fp12Mont.zig");
const std = @import("std");
const curve_parameters = @import("curve_parameters.zig");

const FR_MOD = Fr.FR_MOD;
const miller_loop_constant_signed = curve_parameters.miller_loop_constant_signed;
const miller_loop_iterations = curve_parameters.miller_loop_iterations;
pub const CURVE_PARAM_T = curve_parameters.CURVE_PARAM_T;

pub const MontgomeryPointLine = struct {
    point: G2,
    line: Fp12Mont,
};

/// Compact sparse line evaluation (3 non-zero Fp2 coefficients instead of 6 in Fp12).
const LineEval = struct {
    w0_v0: Fp2Mont,
    w1_v0: Fp2Mont,
    w1_v1: Fp2Mont,
};

const CompactPointLine = struct {
    point: G2,
    line: LineEval,
};

pub fn pairing(g1: *const G1, g2: *const G2) !Fp12Mont {
    const f = try millerLoop(g1, g2);
    return try finalExponentiation(&f);
}

/// One (G1, G2) input to a product of pairings.
pub const Pair = struct {
    g1: G1,
    g2: G2,
};

/// Pairs evaluated per shared Miller loop. Working state lives on the stack;
/// longer inputs run one shared loop per chunk and multiply the results.
pub const MULTI_MILLER_CHUNK: usize = 16;

/// Returns true when prod_i e(P_i, Q_i) == 1.
/// Runs one shared Miller loop per chunk of `MULTI_MILLER_CHUNK` pairs and a
/// single final exponentiation. Pairs with an infinity operand contribute 1.
pub fn multiPairing(pairs: []const Pair) !bool {
    var active: usize = 0;
    for (pairs) |pair| {
        if (!pair.g1.isInfinity() and !pair.g2.isInfinity()) active += 1;
    }
    if (active == 0) return true;
    const f = try multiMillerLoop(pairs);
    const result = try finalExponentiation(&f);
    return result.equal(&Fp12Mont.ONE);
}

/// Product of the Miller loops of all pairs, before final exponentiation.
/// Equals prod_i millerLoop(P_i, Q_i) but squares the accumulator once per
/// loop bit per chunk instead of once per bit per pair.
pub fn multiMillerLoop(pairs: []const Pair) !Fp12Mont {
    var result = Fp12Mont.ONE;
    var has_result = false;
    var start: usize = 0;
    while (start < pairs.len) {
        const end = @min(start + MULTI_MILLER_CHUNK, pairs.len);
        const chunk = try multiMillerLoopChunk(pairs[start..end], false);
        result = if (has_result) result.mul(&chunk) else chunk;
        has_result = true;
        start = end;
    }
    return result;
}

/// Like `multiMillerLoop`, but also verifies G2 subgroup membership for every
/// non-infinity on-curve pair directly from the Miller-loop accumulator `[6t + 2]Q`
/// (avoiding a separate `[t]Q` scalar multiplication per pair).
pub fn multiMillerLoopChecked(pairs: []const Pair) !Fp12Mont {
    var result = Fp12Mont.ONE;
    var has_result = false;
    var start: usize = 0;
    while (start < pairs.len) {
        const end = @min(start + MULTI_MILLER_CHUNK, pairs.len);
        const chunk = try multiMillerLoopChunk(pairs[start..end], true);
        result = if (has_result) result.mul(&chunk) else chunk;
        has_result = true;
        start = end;
    }
    return result;
}

fn multiMillerLoopChunk(pairs: []const Pair, comptime verify_subgroup: bool) !Fp12Mont {
    if (pairs.len > MULTI_MILLER_CHUNK) return error.TooManyPairs;

    var p_affine: [MULTI_MILLER_CHUNK]G1 = undefined;
    var q_affine: [MULTI_MILLER_CHUNK]G2 = undefined;
    var q_negated: [MULTI_MILLER_CHUNK]G2 = undefined;
    var t: [MULTI_MILLER_CHUNK]G2 = undefined;
    var degenerate: [MULTI_MILLER_CHUNK]bool = @splat(false);
    var n: usize = 0;
    for (pairs) |pair| {
        if (pair.g1.isInfinity() or pair.g2.isInfinity()) continue;
        p_affine[n] = try pair.g1.toAffine();
        q_affine[n] = pair.g2.toAffine();
        q_negated[n] = q_affine[n].neg();
        t[n] = q_affine[n];
        n += 1;
    }

    var f = Fp12Mont.ONE;
    if (n == 0) return f;

    var lines: [MULTI_MILLER_CHUNK]LineEval = undefined;
    var first_step = true;
    for (1..miller_loop_iterations + 1) |j| {
        const i = miller_loop_iterations - j;
        const signed_bit = miller_loop_constant_signed[i];
        if (!first_step) f.squareAssign();

        for (0..n) |k| {
            const double_step = pointDoubleLineCompact(&p_affine[k], &t[k]);
            t[k] = double_step.point;
            lines[k] = double_step.line;
            if (comptime verify_subgroup) {
                if (t[k].isInfinity()) degenerate[k] = true;
            }
        }
        applyLines(&f, lines[0..n], &first_step);

        if (signed_bit != 0) {
            const src = if (signed_bit == 1) &q_affine else &q_negated;
            for (0..n) |k| {
                const add_step = pointAddLineCompactChecked(&p_affine[k], &src[k], &t[k]);
                t[k] = add_step.point;
                lines[k] = add_step.line;
                if (comptime verify_subgroup) {
                    if (add_step.degenerate) degenerate[k] = true;
                }
            }
            applyLines(&f, lines[0..n], &first_step);
        }
    }

    if (comptime verify_subgroup) {
        for (0..n) |k| {
            const valid = if (degenerate[k])
                q_affine[k].isInSubgroupOnCurve()
            else
                q_affine[k].isInSubgroupFromSixTPlusTwo(&t[k]);
            if (!valid) return error.NotInSubgroup;
        }
    }

    for (0..n) |k| {
        const q1 = q_affine[k].frobenius();
        const q1_step = pointAddLineCompact(&p_affine[k], &q1, &t[k]);
        t[k] = q1_step.point;
        lines[k] = q1_step.line;
    }
    applyLines(&f, lines[0..n], &first_step);

    for (0..n) |k| {
        const q2 = q_affine[k].frobenius2().neg();
        const q2_step = pointAddLineCompact(&p_affine[k], &q2, &t[k]);
        lines[k] = q2_step.line;
    }
    applyLines(&f, lines[0..n], &first_step);
    return f;
}

/// Multiplies `f` by `lines`, combining adjacent pairs via `mulLines` + `mulByLinePair`
/// (23 Fp2 muls per pair instead of 26) and initializing `f` directly on the first step.
fn applyLines(f: *Fp12Mont, lines: []const LineEval, first_step: *bool) void {
    var k: usize = 0;
    while (k + 1 < lines.len) : (k += 2) {
        const pair = Fp12Mont.mulLines(
            &lines[k].w0_v0,
            &lines[k].w1_v0,
            &lines[k].w1_v1,
            &lines[k + 1].w0_v0,
            &lines[k + 1].w1_v0,
            &lines[k + 1].w1_v1,
        );
        if (first_step.*) {
            f.* = pair;
            first_step.* = false;
        } else {
            f.* = f.mulByLinePair(&pair);
        }
    }
    if (k < lines.len) {
        if (first_step.*) {
            f.* = .{
                .w0 = .{ .v0 = lines[k].w0_v0, .v1 = Fp2Mont.ZERO, .v2 = Fp2Mont.ZERO },
                .w1 = .{ .v0 = lines[k].w1_v0, .v1 = lines[k].w1_v1, .v2 = Fp2Mont.ZERO },
            };
            first_step.* = false;
        } else {
            f.* = f.mulByLine(&lines[k].w0_v0, &lines[k].w1_v0, &lines[k].w1_v1);
        }
    }
}

pub fn millerLoop(p: *const G1, q: *const G2) !Fp12Mont {
    var result = Fp12Mont.ONE;
    if (p.isInfinity() or q.isInfinity()) {
        return result;
    }
    const p_affine = try p.toAffine();
    const q_affine = q.toAffine();
    const q_negated = q_affine.neg();
    var t = q_affine;
    for (1..miller_loop_iterations + 1) |j| {
        const i = miller_loop_iterations - j;
        const signed_bit = miller_loop_constant_signed[i];
        const double_step = pointDoubleLineCompact(&p_affine, &t);
        t = double_step.point;
        result = result.square().mulByLine(&double_step.line.w0_v0, &double_step.line.w1_v0, &double_step.line.w1_v1);

        if (signed_bit == 1) {
            const add_step = pointAddLineCompact(&p_affine, &q_affine, &t);
            t = add_step.point;
            result = result.mulByLine(&add_step.line.w0_v0, &add_step.line.w1_v0, &add_step.line.w1_v1);
        } else if (signed_bit == -1) {
            const add_step = pointAddLineCompact(&p_affine, &q_negated, &t);
            t = add_step.point;
            result = result.mulByLine(&add_step.line.w0_v0, &add_step.line.w1_v0, &add_step.line.w1_v1);
        }
    }

    const q1 = q_affine.frobenius();
    const q1_step = pointAddLineCompact(&p_affine, &q1, &t);
    t = q1_step.point;
    result = result.mulByLine(&q1_step.line.w0_v0, &q1_step.line.w1_v0, &q1_step.line.w1_v1);

    const q2 = q1.frobenius().neg();
    const q2_step = pointAddLineCompact(&p_affine, &q2, &t);
    result = result.mulByLine(&q2_step.line.w0_v0, &q2_step.line.w1_v0, &q2_step.line.w1_v1);
    return result;
}

pub fn finalExponentiation(f: *const Fp12Mont) !Fp12Mont {
    const easy_part = try finalExponentiationEasyPart(f);
    return finalExponentiationHardPart(&easy_part);
}

pub fn finalExponentiationEasyPart(f: *const Fp12Mont) !Fp12Mont {
    // f^(p^6) is the conjugate of f over Fp6.
    var result = f.unaryInverse();
    // f should not be zero in a valid pairing computation
    // If inv() fails, return error instead of panicking
    const f_inv = try f.inv();
    result.mulAssign(&f_inv);
    result.mulAssign(&result.frobeniusMap2());
    return result;
}

//this is algorithm 6 from this paper: https://eprint.iacr.org/2015/192.pdf
pub fn finalExponentiationHardPart(f: *const Fp12Mont) Fp12Mont {
    // Every value here is in the cyclotomic subgroup, so each squaring is
    // the cheaper cyclotomic one.
    var t0 = f.powParamT().unaryInverse();

    t0.squareCyclotomicAssign();

    var t1 = t0.squareCyclotomic();
    t1.mulAssign(&t0);

    var t2 = t1.powParamT().unaryInverse();
    var t3 = t1.unaryInverse();

    t1 = t2;
    t1.mulAssign(&t3);

    t3 = t2.squareCyclotomic();
    var t4 = t3.powParamT().unaryInverse();

    t4.unaryInverseAssign();
    t4.mulAssign(&t1);

    t3 = t4;
    t3.mulAssign(&t0);

    t0 = t2;
    t0.mulAssign(&t4);

    t0.mulAssign(f);

    t2 = t3.frobeniusMap();

    t0.mulAssign(&t2);
    t2 = t4.frobeniusMap2();

    t0.mulAssign(&t2);
    t2 = f.unaryInverse();

    t2.mulAssign(&t3);
    t2 = t2.frobeniusMap3();

    t0.mulAssign(&t2);

    return t0;
}

// p needs to be in affine form
fn pointDoubleLineCompact(p: *const G1, q: *const G2) CompactPointLine {
    const z_squared = q.z.square();
    var t0 = q.x.square();
    const t1 = q.y.square();
    const t2 = t1.square();
    var t3 = t1.add(&q.x).square();
    t3.subAssign(&t0.add(&t2));
    t3.addAssign(&t3);

    const t4 = t0.double().add(&t0);
    var t6 = q.x.add(&t4);
    const t5 = t4.square();

    const result_x = t5.sub(&t3.double());
    const result_y = t3.sub(&result_x)
        .mul(&t4)
        .sub(&t2.double().double().double());

    const result_z = q.y.add(&q.z).square()
        .sub(&t1)
        .sub(&z_squared);

    t3 = t4.mul(&z_squared).double().neg();
    t3.scalarMulAssign(&p.x);
    t6 = t6.square()
        .sub(&t0)
        .sub(&t5)
        .sub(&t1.double().double());

    t0 = result_z.mul(&z_squared).double();
    t0.scalarMulAssign(&p.y);

    return .{
        .point = .{ .x = result_x, .y = result_y, .z = result_z },
        .line = .{ .w0_v0 = t0, .w1_v0 = t3, .w1_v1 = t6 },
    };
}

pub fn pointDoubleLineEvaluation(p: *const G1, q: *const G2) MontgomeryPointLine {
    const step = pointDoubleLineCompact(p, q);
    return .{
        .point = step.point,
        .line = .{
            .w0 = .{ .v0 = step.line.w0_v0, .v1 = Fp2Mont.ZERO, .v2 = Fp2Mont.ZERO },
            .w1 = .{ .v0 = step.line.w1_v0, .v1 = step.line.w1_v1, .v2 = Fp2Mont.ZERO },
        },
    };
}

const CheckedPointLine = struct {
    point: G2,
    line: LineEval,
    degenerate: bool,
};

fn pointAddLineCompact(p: *const G1, q: *const G2, r: *const G2) CompactPointLine {
    const res = pointAddLineCompactChecked(p, q, r);
    return .{ .point = res.point, .line = res.line };
}

fn pointAddLineCompactChecked(p: *const G1, q: *const G2, r: *const G2) CheckedPointLine {
    // Miller-loop callers pass affine Q; skip the Fp2 inversion in that case.
    const q_affine = if (q.z.equal(&Fp2Mont.ONE)) q.* else q.toAffine();

    const z_squared = r.z.square();
    const y_squared = q_affine.y.square();
    var t0 = q_affine.x.mul(&z_squared);
    var t1 = q_affine.y.add(&r.z).square();
    t1.subAssign(&y_squared);
    t1.subAssign(&z_squared);
    t1.mulAssign(&z_squared);

    const t2 = t0.sub(&r.x);
    const t2_zero = t2.u0.value == 0 and t2.u1.value == 0;
    const t3 = t2.square();
    const t4 = t3.double().double();
    const t5 = t4.mul(&t2);
    var t6 = t1.sub(&r.y.double());
    var t9 = t6.mul(&q_affine.x);
    const t7 = r.x.mul(&t4);

    const result_x = t6.square().sub(&t5).sub(&t7.double());
    const result_z = r.z.add(&t2).square()
        .sub(&z_squared)
        .sub(&t3);

    var t10 = q_affine.y.add(&result_z);
    const t8 = t7.sub(&result_x).mul(&t6);
    t0 = r.y.mul(&t5).double();
    const result_y = t8.sub(&t0);

    t10 = t10.square()
        .sub(&y_squared)
        .sub(&result_z.square());

    t9 = t9.double().sub(&t10);

    t10 = result_z.scalarMul(&p.y.double());
    t6.negAssign();
    t1 = t6.scalarMul(&p.x.double());

    const res_point = G2{ .x = result_x, .y = result_y, .z = result_z };
    return .{
        .point = res_point,
        .line = .{ .w0_v0 = t10, .w1_v0 = t1, .w1_v1 = t9 },
        .degenerate = t2_zero or res_point.isInfinity(),
    };
}

pub fn pointAddLineEvaluation(p: *const G1, q: *const G2, r: *const G2) MontgomeryPointLine {
    const step = pointAddLineCompact(p, q, r);
    return .{
        .point = step.point,
        .line = .{
            .w0 = .{ .v0 = step.line.w0_v0, .v1 = Fp2Mont.ZERO, .v2 = Fp2Mont.ZERO },
            .w1 = .{ .v0 = step.line.w1_v0, .v1 = step.line.w1_v1, .v2 = Fp2Mont.ZERO },
        },
    };
}

test "finalExponentiation" {
    const test_values = [_]Fp12Mont{
        Fp12Mont.initFromInt(1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1),
        Fp12Mont.initFromInt(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12),
        Fp12Mont.initFromInt(123, 456, 789, 1011, 1213, 1415, 1617, 1819, 2021, 2223, 2425, 2627),
        Fp12Mont.initFromInt(999, 888, 777, 666, 555, 444, 333, 222, 111, 100, 99, 88),
        Fp12Mont.initFromInt(17, 23, 31, 47, 53, 61, 67, 71, 73, 79, 83, 89),
        Fp12Mont.initFromInt(2023, 2024, 2025, 2026, 2027, 2028, 2029, 2030, 2031, 2032, 2033, 2034),
        Fp12Mont.initFromInt(7, 6, 5, 4, 3, 2, 1, 0, 9, 8, 7, 6),
        Fp12Mont.initFromInt(13, 37, 73, 97, 137, 173, 197, 233, 277, 313, 337, 373),
    };

    for (test_values) |f| {
        const f_pow_r = f.pow(FR_MOD);
        const result = try finalExponentiation(&f_pow_r);
        try std.testing.expect(result.equal(&Fp12Mont.ONE));
    }
}

test "pairing bilinearity and infinity montgomery" {
    const test_cases = [_]struct { p1: u256, p2: u256, q1: u256, q2: u256, scalar: u256 }{
        .{ .p1 = 123, .p2 = 456, .q1 = 321, .q2 = 654, .scalar = 3 },
        .{ .p1 = 789, .p2 = 1011, .q1 = 987, .q2 = 1213, .scalar = 5 },
        .{ .p1 = 1337, .p2 = 2023, .q1 = 1729, .q2 = 2024, .scalar = 7 },
    };
    var i: u256 = 0;
    for (test_cases) |test_case| {
        i += 1;
        const p1 = try G1.GENERATOR.mulByInt(test_case.p1);
        const p2 = try G1.GENERATOR.mulByInt(test_case.p2);
        const q1 = G2.GENERATOR.mulByInt(test_case.q1);
        const q2 = G2.GENERATOR.mulByInt(test_case.q2);

        // Test bilinearity in first argument: e(P1 + P2, Q) = e(P1, Q) * e(P2, Q)
        const p1_plus_p2 = p1.add(&p2);
        const left_side_1 = try pairing(&p1_plus_p2, &q1);
        const e_p1_q1 = try pairing(&p1, &q1);
        const e_p2_q1 = try pairing(&p2, &q1);
        const right_side_1 = e_p1_q1.mul(&e_p2_q1);
        try std.testing.expect(left_side_1.equal(&right_side_1));

        // Test bilinearity in second argument: e(P, Q1 + Q2) = e(P, Q1) * e(P, Q2)
        const q1_plus_q2 = q1.add(&q2);
        const left_side_2 = try pairing(&p1, &q1_plus_q2);
        const e_p1_q2 = try pairing(&p1, &q2);
        const right_side_2 = e_p1_q1.mul(&e_p1_q2);
        try std.testing.expect(left_side_2.equal(&right_side_2));

        // Test scalar multiplication
        const scalar_times_p1 = try p1.mulByInt(test_case.scalar);
        const left_side_3 = try pairing(&scalar_times_p1, &q1);
        const right_side_3 = e_p1_q1.pow(test_case.scalar);
        try std.testing.expect(left_side_3.equal(&right_side_3));
    }

    //Test infinity properties
    const result_inf_gen = try pairing(&G1.INFINITY, &G2.GENERATOR);
    try std.testing.expect(result_inf_gen.equal(&Fp12Mont.ONE));

    const result_gen_inf = try pairing(&G1.GENERATOR, &G2.INFINITY);
    try std.testing.expect(result_gen_inf.equal(&Fp12Mont.ONE));

    const result_both_inf = try pairing(&G1.INFINITY, &G2.INFINITY);
    try std.testing.expect(result_both_inf.equal(&Fp12Mont.ONE));
}

test "multiMillerLoop equals product of single Miller loops" {
    const p1 = try G1.GENERATOR.mulByInt(3);
    const p2 = try G1.GENERATOR.mulByInt(11);
    const q1 = G2.GENERATOR.mulByInt(5);
    const q2 = G2.GENERATOR.mulByInt(7);
    const pairs = [_]Pair{
        .{ .g1 = p1, .g2 = q1 },
        .{ .g1 = G1.INFINITY, .g2 = q2 },
        .{ .g1 = p2, .g2 = q2 },
        .{ .g1 = p1, .g2 = G2.INFINITY },
    };
    const shared = try multiMillerLoop(&pairs);
    const single1 = try millerLoop(&p1, &q1);
    const single2 = try millerLoop(&p2, &q2);
    const expected = single1.mul(&single2);
    try std.testing.expect(shared.equal(&expected));
}

test "multiPairing e(P, Q) * e(-P, Q) == 1" {
    const p = try G1.GENERATOR.mulByInt(9);
    const q = G2.GENERATOR.mulByInt(4);
    const pairs = [_]Pair{
        .{ .g1 = p, .g2 = q },
        .{ .g1 = p.neg(), .g2 = q },
    };
    try std.testing.expect(try multiPairing(&pairs));
}

test "multiPairing e(2P, Q) * e(-P, 2Q) == 1" {
    const p = G1.GENERATOR;
    const q = G2.GENERATOR;
    const pairs = [_]Pair{
        .{ .g1 = p.double(), .g2 = q },
        .{ .g1 = p.neg(), .g2 = q.double() },
    };
    try std.testing.expect(try multiPairing(&pairs));
}

test "multiPairing single non-degenerate pair is not 1" {
    const pairs = [_]Pair{.{ .g1 = G1.GENERATOR, .g2 = G2.GENERATOR }};
    try std.testing.expect(!(try multiPairing(&pairs)));
}

test "multiPairing empty and all-infinity inputs are 1" {
    const empty = [_]Pair{};
    try std.testing.expect(try multiPairing(&empty));
    const pairs = [_]Pair{
        .{ .g1 = G1.INFINITY, .g2 = G2.GENERATOR },
        .{ .g1 = G1.GENERATOR, .g2 = G2.INFINITY },
    };
    try std.testing.expect(try multiPairing(&pairs));
}

test "multiPairing crosses the chunk boundary" {
    // 17 pairs with Q fixed: [G, 2G, -2G, 4G, -4G, ..., 14G, -14G, O, -G].
    // The first 16 fill one chunk; the 17th (-G) cancels pair 0 from the
    // second chunk, so the G1 scalars sum to 0 and the product is 1.
    var pairs: [MULTI_MILLER_CHUNK + 1]Pair = undefined;
    const q = G2.GENERATOR;
    pairs[0] = .{ .g1 = G1.GENERATOR, .g2 = q };
    for (1..MULTI_MILLER_CHUNK) |i| {
        const p = try G1.GENERATOR.mulByInt(@intCast(i + 1));
        pairs[i] = if (i % 2 == 1)
            .{ .g1 = p, .g2 = q }
        else
            .{ .g1 = pairs[i - 1].g1.neg(), .g2 = q };
    }
    pairs[MULTI_MILLER_CHUNK - 1] = .{ .g1 = G1.INFINITY, .g2 = q };
    pairs[MULTI_MILLER_CHUNK] = .{ .g1 = G1.GENERATOR.neg(), .g2 = q };
    try std.testing.expect(try multiPairing(&pairs));

    pairs[MULTI_MILLER_CHUNK] = .{ .g1 = G1.GENERATOR, .g2 = q };
    try std.testing.expect(!(try multiPairing(&pairs)));
}

test "the sixth Frobenius power is conjugation over Fp6" {
    const values = [_]Fp12Mont{
        Fp12Mont.initFromInt(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12),
        Fp12Mont.initFromInt(123, 456, 789, 1011, 1213, 1415, 1617, 1819, 2021, 2223, 2425, 2627),
        Fp12Mont.ONE,
    };
    for (values) |value| {
        var frobenius = value;
        for (0..6) |_| frobenius.frobeniusMapAssign();
        try std.testing.expect(frobenius.equal(&value.unaryInverse()));
    }
}
