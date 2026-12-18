//! Exact multi-limb division for the 256-bit arithmetic opcodes (DIV, SDIV, MOD, SMOD,
//! ADDMOD, MULMOD).
//!
//! LLVM lowers `u256 / u256` and `u512 % u512` to a bit-at-a-time loop, and it lowers
//! `u128 / u64` to a compiler-rt call. Both are wrong for a `preserve_none` opcode
//! handler: the loop needs a large stack frame, and the call forces the handler to
//! spill its pinned register arguments. The routines here use one hardware division
//! per quotient limb (Knuth, TAOCP volume 2, algorithm D) and contain no calls.
//!
//! Every routine follows the EVM convention that division by zero yields zero.
const std = @import("std");
const builtin = @import("builtin");
const verified_ops = @import("verified_ops.zig");
const invariant = @import("../internal/invariant.zig");

/// True when `divWide(u64, ...)` is a single `divq` instruction.
const has_divq = builtin.cpu.arch == .x86_64 and builtin.os.tag != .windows and builtin.zig_backend == .stage2_llvm;

/// Divide the two-limb value `hi:lo` by `d`, store the remainder in `remainder` and return the
/// quotient. The caller guarantees `hi < d`, so the quotient fits one limb.
pub inline fn divWide(comptime Limb: type, hi: Limb, lo: Limb, d: Limb, remainder: *Limb) Limb {
    if (Limb == u64) {
        if (comptime has_divq) {
            var r: u64 = undefined;
            const q = asm (
                \\divq %[d]
                : [_] "={rax}" (-> u64),
                  [_] "={rdx}" (r),
                : [d] "r" (d),
                  [_] "{rax}" (lo),
                  [_] "{rdx}" (hi),
            );
            remainder.* = r;
            return q;
        }
        return divWideSoft(hi, lo, d, remainder);
    }
    const bits = @bitSizeOf(Limb);
    const Double = @Int(.unsigned, 2 * bits);
    const n = (@as(Double, hi) << bits) | lo;
    remainder.* = @intCast(n % d);
    return @intCast(n / d);
}

/// `divWide` for 64-bit limbs without a 128-by-64 divide instruction: two 64-by-32
/// divisions (Hacker's Delight, `divlu`). The caller guarantees `hi < d`.
pub inline fn divWideSoft(hi: u64, lo: u64, d: u64, remainder: *u64) u64 {
    return divWideShifted(hi, lo, d, remainder, @intCast(@clz(d)), false);
}

// Callers that normalized their divisor already pass a zero shift.
inline fn divWideShifted(hi: u64, lo: u64, d: u64, remainder: *u64, s: u6, comptime skip_leading: bool) u64 {
    const b: u64 = 1 << 32;
    const mask: u64 = b - 1;

    // Normalize so the divisor's top bit is set. `hi < d` implies `d != 0`.
    const v = d << s;
    const vn1 = v >> 32;
    const vn0 = v & mask;
    const un32 = if (s == 0) hi else (hi << s) | (lo >> @intCast(@as(u7, 64) - s));
    const un10 = lo << s;
    const un1 = un10 >> 32;
    const un0 = un10 & mask;

    // First quotient digit. The estimate is at most 2 too large.
    var q1: u64 = 0;
    var un21 = (un32 << 32) | un1;
    // Below vn1 the first digit is zero and needs no correction.
    // Only normalized AArch64 remainder estimates opt into this branch.
    if (!skip_leading or un32 >= vn1) {
        q1 = un32 / vn1;
        var rhat = un32 - q1 * vn1;
        while (q1 >= b or q1 * vn0 > (rhat << 32) + un1) {
            q1 -= 1;
            rhat += vn1;
            if (rhat >= b) break;
        }
        un21 -%= q1 *% v;
    }

    // Second quotient digit.
    var q0 = un21 / vn1;
    var rhat = un21 - q0 * vn1;
    while (q0 >= b or q0 * vn0 > (rhat << 32) + un0) {
        q0 -= 1;
        rhat += vn1;
        if (rhat >= b) break;
    }

    remainder.* = ((un21 << 32) +% un0 -% q0 *% v) >> s;
    return (q1 << 32) +% q0;
}

/// Multi-limb arithmetic on little-endian arrays of `Limb`. The opcodes use `u64` limbs.
/// The tests also instantiate `u8` limbs, where the rare correction steps of algorithm D
/// run often enough to be checked against native division.
pub fn Wide(comptime Limb: type) type {
    return struct {
        const bits = @bitSizeOf(Limb);
        const Double = @Int(.unsigned, 2 * bits);
        const Shift = std.math.Log2Int(Limb);
        const limb_max: Limb = std.math.maxInt(Limb);

        /// Number of limbs up to and including the most significant non-zero limb.
        inline fn significant(comptime len: usize, x: [len]Limb) usize {
            var n: usize = len;
            while (n > 0 and x[n - 1] == 0) n -= 1;
            return n;
        }

        /// One-limb divisor with fully static limb accesses (zero stack spills)
        /// that skips `divWide` on leading zero or undersized limbs.
        inline fn divByOneLimb(
            comptime N: usize,
            comptime M: usize,
            comptime need_q: bool,
            comptime need_r: bool,
            u: [N]Limb,
            d: Limb,
            q: *[N]Limb,
        ) [M]Limb {
            var r: [M]Limb = @splat(0);
            // LLVM on AArch64 has native multiply-high but no 128-by-64 divide.
            const use_reciprocal = builtin.cpu.arch == .aarch64 and builtin.zig_backend == .stage2_llvm;
            if (comptime Limb == u64 and use_reciprocal and N == 4 and M == 4 and !need_q and need_r) {
                if (u[3] != 0 or u[2] != 0) {
                    r[0] = remOneLimbPreinv(u, d);
                    return r;
                }
            }
            var carry: Limb = 0;
            comptime var idx: usize = N;
            inline while (idx > 0) {
                idx -= 1;
                if (idx > 0) {
                    if ((carry | u[idx]) != 0) {
                        if (carry == 0 and u[idx] < d) {
                            carry = u[idx];
                        } else {
                            const qi = divWide(Limb, carry, u[idx], d, &carry);
                            if (comptime need_q) q[idx] = qi;
                        }
                    }
                } else {
                    const qi = divWide(Limb, carry, u[0], d, &carry);
                    if (comptime need_q) q[0] = qi;
                }
            }
            if (comptime need_r) r[0] = carry;
            return r;
        }

        /// Divide `u` by `v`, optionally skipping quotient or remainder materialization.
        pub inline fn divRemOpts(
            comptime N: usize,
            comptime M: usize,
            comptime need_q: bool,
            comptime need_r: bool,
            u: [N]Limb,
            v: [M]Limb,
            q: *[N]Limb,
        ) [M]Limb {
            comptime if (M > N) @compileError("divRem needs a dividend at least as long as the divisor");
            const r: [M]Limb = @splat(0);
            if (comptime need_q) q.* = @splat(0);

            const n = significant(M, v);
            if (n == 0) return r;
            if (n == 1) return divByOneLimb(N, M, need_q, need_r, u, v[0], q);

            // MOD and SMOD can index the normalized divisor with constant offsets.
            if (comptime N == 4 and M == 4 and !need_q and need_r and Limb == u64) {
                switch (n) {
                    inline 2, 3, 4 => |count| return divMany(N, M, need_q, need_r, u, v, q, count),
                    else => {},
                }
            }
            return divMany(N, M, need_q, need_r, u, v, q, n);
        }

        const Estimate = struct { q: Limb, r: Limb };

        // Algorithm D, step D3. The leading bit of v_top is set by normalization.
        inline fn estimateDigit(
            high: Limb,
            mid: Limb,
            low: Limb,
            v_top: Limb,
            v_next: Limb,
            comptime fast_rem: bool,
        ) Estimate {
            var qhat: Limb = undefined;
            var rhat: Limb = undefined;
            var rhat_fits = true;
            if (high >= v_top) {
                qhat = limb_max;
                const sum = @addWithOverflow(mid, v_top);
                rhat = sum[0];
                rhat_fits = sum[1] == 0;
            } else if (comptime fast_rem) {
                // With a zero high limb the normalized divisor fits at most once.
                if (high == 0) {
                    qhat = @intFromBool(mid >= v_top);
                    rhat = mid - qhat * v_top;
                } else {
                    qhat = divWideShifted(high, mid, v_top, &rhat, 0, true);
                }
            } else {
                qhat = divWide(Limb, high, mid, v_top, &rhat);
            }
            while (rhat_fits) {
                const lhs = @as(Double, qhat) * v_next;
                const rhs = (@as(Double, rhat) << bits) | low;
                if (lhs <= rhs) break;
                qhat -= 1;
                const sum = @addWithOverflow(rhat, v_top);
                rhat = sum[0];
                rhat_fits = sum[1] == 0;
            }

            return .{ .q = qhat, .r = rhat };
        }

        // Algorithm D, steps D4-D6. If the subtraction borrows, add the divisor back.
        inline fn subtractDigit(
            comptime N: usize,
            comptime M: usize,
            un: *[N + 1]Limb,
            vn: *const [M]Limb,
            j: usize,
            n: usize,
            digit: Limb,
        ) Limb {
            var qhat = digit;
            var carry: Limb = 0;
            var borrow: u1 = 0;
            for (0..n) |i| {
                const product = @as(Double, qhat) * vn[i] + carry;
                carry = @intCast(product >> bits);
                const d1 = @subWithOverflow(un[i + j], @as(Limb, @truncate(product)));
                const d2 = @subWithOverflow(d1[0], @as(Limb, borrow));
                un[i + j] = d2[0];
                borrow = d1[1] | d2[1];
            }
            const t1 = @subWithOverflow(un[j + n], carry);
            const t2 = @subWithOverflow(t1[0], @as(Limb, borrow));
            un[j + n] = t2[0];

            if ((t1[1] | t2[1]) != 0) {
                qhat -= 1;
                var c: u1 = 0;
                for (0..n) |i| {
                    const a1 = @addWithOverflow(un[i + j], vn[i]);
                    const a2 = @addWithOverflow(a1[0], @as(Limb, c));
                    un[i + j] = a2[0];
                    c = a1[1] | a2[1];
                }
                un[j + n] +%= c;
            }
            return qhat;
        }

        inline fn divMany(
            comptime N: usize,
            comptime M: usize,
            comptime need_q: bool,
            comptime need_r: bool,
            u: [N]Limb,
            v: [M]Limb,
            q: *[N]Limb,
            n: usize,
        ) [M]Limb {
            var r: [M]Limb = @splat(0);
            const m = significant(N, u);
            if (m < n) {
                if (comptime need_r) {
                    for (0..M) |i| r[i] = u[i];
                }
                return r;
            }

            const s = @clz(v[n - 1]);
            var vn: [M]Limb = v;
            var un: [N + 1]Limb = @splat(0);
            if (s == 0) {
                for (0..N) |i| un[i] = u[i];
            } else {
                const left: Shift = @intCast(s);
                const right: Shift = @intCast(bits - @as(usize, s));
                vn[0] = v[0] << left;
                inline for (1..M) |i| vn[i] = (v[i] << left) | (v[i - 1] >> right);
                un[0] = u[0] << left;
                inline for (1..N) |i| un[i] = (u[i] << left) | (u[i - 1] >> right);
                un[N] = u[N - 1] >> right;
            }

            const v_top = vn[n - 1];
            const v_next = vn[n - 2];
            var j: usize = m - n;
            while (true) {
                const fast_rem = builtin.cpu.arch == .aarch64 and builtin.zig_backend == .stage2_llvm and
                    Limb == u64 and N == 4 and M == 4 and !need_q and need_r;
                const est = estimateDigit(un[j + n], un[j + n - 1], un[j + n - 2], v_top, v_next, fast_rem);
                if (fast_rem and n == 2) {
                    // D3 compared both divisor limbs. The corrected digit is exact,
                    // so D6 cannot occur. A wrapped rhat loses only a multiple of B^2.
                    const pair = (@as(Double, est.r) << bits) | un[j];
                    const residual = pair -% (@as(Double, est.q) * v_next);
                    un[j] = @truncate(residual);
                    un[j + 1] = @truncate(residual >> bits);
                    un[j + 2] = 0;
                } else {
                    const qhat = subtractDigit(N, M, &un, &vn, j, n, est.q);
                    if (comptime need_q) q[j] = qhat;
                }
                if (j == 0) break;
                j -= 1;
            }

            if (comptime need_r) {
                if (s == 0) {
                    for (0..M) |i| r[i] = un[i];
                } else {
                    const right: Shift = @intCast(s);
                    const left: Shift = @intCast(bits - @as(usize, s));
                    for (0..M) |i| r[i] = (un[i] >> right) | (un[i + 1] << left);
                }
            }
            return r;
        }

        /// Divide `u` by `v`. Stores the quotient in `q` and returns the remainder.
        /// A zero `v` gives a zero quotient and a zero remainder.
        pub inline fn divRem(comptime N: usize, comptime M: usize, u: [N]Limb, v: [M]Limb, q: *[N]Limb) [M]Limb {
            return divRemOpts(N, M, true, true, u, v, q);
        }
    };
}

const W = Wide(u64);

pub inline fn toLimbs(x: u256) [4]u64 {
    return .{
        @truncate(x),
        @truncate(x >> 64),
        @truncate(x >> 128),
        @truncate(x >> 192),
    };
}

pub inline fn fromLimbs(l: [4]u64) u256 {
    return @as(u256, l[0]) | (@as(u256, l[1]) << 64) | (@as(u256, l[2]) << 128) | (@as(u256, l[3]) << 192);
}

/// True when `x` has no bits above bit 63.
pub inline fn fitsU64(x: u256) bool {
    return (x >> 64) == 0;
}

/// `numerator / divisor`, or 0 when `divisor` is 0.
/// Contains zero function calls so `preserve_none` division handlers (`div_wide`,
/// `sdiv_wide`) never spill their pinned registers on entry.
pub inline fn div(numerator: u256, divisor: u256) u256 {
    if (divisor == 0 or numerator < divisor) return 0;
    const d0: u64 = @truncate(divisor);
    if ((d0 & (d0 -% 1)) == 0) {
        if ((divisor & (divisor - 1)) == 0) {
            return numerator >> @as(u8, @intCast(@ctz(divisor)));
        }
    }
    var q: [4]u64 = undefined;
    _ = W.divRemOpts(4, 4, true, false, toLimbs(numerator), toLimbs(divisor), &q);
    return fromLimbs(q);
}

/// `numerator % divisor`, or 0 when `divisor` is 0.
/// Contains zero function calls so `preserve_none` modulo handlers (`mod_wide`,
/// `smod_wide`) never spill their pinned registers on entry.
pub inline fn rem(numerator: u256, divisor: u256) u256 {
    if (divisor == 0) return 0;
    if (numerator < divisor) return numerator;
    const d0: u64 = @truncate(divisor);
    if ((d0 & (d0 -% 1)) == 0) {
        if ((divisor & (divisor - 1)) == 0) {
            return numerator & (divisor - 1);
        }
    }
    var q: [4]u64 = undefined;
    return fromLimbs(W.divRemOpts(4, 4, false, true, toLimbs(numerator), toLimbs(divisor), &q));
}

/// `(a + b) % modulus` over the 257-bit sum, or 0 when `modulus` is 0.
/// Addends that are already below `modulus`, the usual case in modular arithmetic,
/// need no division. Everything else, a zero modulus included, takes algorithm D.
pub inline fn addmod(a: u256, b: u256, modulus: u256) u256 {
    if (verified_ops.addmodOperandsReduced(a, b, modulus)) return verified_ops.addmodReduced(a, b, modulus);
    const sum = @addWithOverflow(a, b);
    const low = toLimbs(sum[0]);
    const numerator = [5]u64{ low[0], low[1], low[2], low[3], sum[1] };
    var q: [5]u64 = undefined;
    return fromLimbs(W.divRemOpts(5, 4, false, true, numerator, toLimbs(modulus), &q));
}

/// Möller-Granlund (2010) `recip_2by1`: `floor((2^128 - 1) / d) - 2^64` for
/// normalized `d >= 2^63`, computed with one hardware wide division.
pub inline fn recip2by1(d: u64) u64 {
    invariant.assert((d >> 63) == 1, "wide_arith.recip2by1: divisor must be normalized");
    var rem_unused: u64 = undefined;
    return divWide(u64, ~d, std.math.maxInt(u64), d, &rem_unused);
}

/// Exact `(hi * 2^64 + lo) / d` with `hi < d` and normalized `d >= 2^63`,
/// using `d_inv = recip2by1(d)` (zero hardware divisions; Möller-Granlund Algorithm 4).
pub inline fn divWidePreinv(hi: u64, lo: u64, d: u64, d_inv: u64, rem_out: *u64) u64 {
    const prod: u128 = @as(u128, hi) * d_inv + ((@as(u128, hi) << 64) | lo);
    var q1: u64 = @truncate(prod >> 64);
    const q0: u64 = @truncate(prod);
    q1 +%= 1;
    var r: u64 = lo -% q1 *% d;
    if (r > q0) {
        q1 -%= 1;
        r +%= d;
    }
    if (r >= d) {
        q1 +%= 1;
        r -%= d;
    }
    rem_out.* = r;
    return q1;
}

/// Remainder of four little-endian limbs by a nonzero divisor.
/// Keep the carry scaled by 2^shift so its low bits are free for the next
/// word's high bits. The combined high limb stays below the normalized divisor.
inline fn remOneLimbPreinv(u: [4]u64, d: u64) u64 {
    const shift: u6 = @intCast(@clz(d));
    const normalized = d << shift;
    const inverse = recip2by1(normalized);
    var carry: u64 = 0;
    inline for (0..4) |i| {
        const word = u[3 - i];
        const high = if (shift == 0) carry else carry | (word >> @intCast(@as(u7, 64) - shift));
        _ = divWidePreinv(high, word << shift, normalized, inverse, &carry);
    }
    return carry >> shift;
}

/// One quotient-step of Knuth Algorithm D for a 4-limb normalized divisor `vn`.
inline fn rem512Step4(un: *[9]u64, vn: [4]u64, d_inv: u64, j: usize) void {
    const v_top = vn[3];
    const v_next = vn[2];
    var qhat: u64 = undefined;
    var rhat: u64 = undefined;
    var rhat_fits = true;
    if (un[j + 4] >= v_top) {
        qhat = std.math.maxInt(u64);
        const sum = @addWithOverflow(un[j + 3], v_top);
        rhat = sum[0];
        rhat_fits = sum[1] == 0;
    } else {
        qhat = divWidePreinv(un[j + 4], un[j + 3], v_top, d_inv, &rhat);
    }
    while (rhat_fits) {
        const lhs = @as(u128, qhat) * v_next;
        const rhs = (@as(u128, rhat) << 64) | un[j + 2];
        if (lhs <= rhs) break;
        qhat -= 1;
        const sum = @addWithOverflow(rhat, v_top);
        rhat = sum[0];
        rhat_fits = sum[1] == 0;
    }

    var carry: u64 = 0;
    var borrow: u1 = 0;
    inline for (0..4) |i| {
        const prod = @as(u128, qhat) * vn[i] + carry;
        carry = @intCast(prod >> 64);
        const d1 = @subWithOverflow(un[j + i], @as(u64, @truncate(prod)));
        const d2 = @subWithOverflow(d1[0], @as(u64, borrow));
        un[j + i] = d2[0];
        borrow = d1[1] | d2[1];
    }
    const t1 = @subWithOverflow(un[j + 4], carry);
    const t2 = @subWithOverflow(t1[0], @as(u64, borrow));
    un[j + 4] = t2[0];

    if ((t1[1] | t2[1]) != 0) {
        var c: u1 = 0;
        inline for (0..4) |i| {
            const a1 = @addWithOverflow(un[j + i], vn[i]);
            const a2 = @addWithOverflow(a1[0], @as(u64, c));
            un[j + i] = a2[0];
            c = a1[1] | a2[1];
        }
        un[j + 4] +%= c;
    }
}

/// Unrolled remainder of a 512-bit value modulo a pre-normalized 4-limb divisor `(vn, d_inv, shift)`.
pub fn rem512By4LimbsPrecomp(u: [8]u64, vn: [4]u64, d_inv: u64, s: u6) u256 {
    var m: usize = 8;
    while (m > 4 and u[m - 1] == 0) m -= 1;
    var un: [9]u64 = @splat(0);
    if (s == 0) {
        inline for (0..8) |i| un[i] = u[i];
    } else {
        const right: u6 = @intCast(64 - @as(usize, s));
        un[0] = u[0] << s;
        inline for (1..8) |i| un[i] = (u[i] << s) | (u[i - 1] >> right);
        un[8] = u[7] >> right;
    }

    var j: usize = m - 4;
    while (true) {
        rem512Step4(&un, vn, d_inv, j);
        if (j == 0) break;
        j -= 1;
    }

    var r: [4]u64 = undefined;
    if (s == 0) {
        inline for (0..4) |i| r[i] = un[i];
    } else {
        const left: u6 = @intCast(64 - @as(usize, s));
        inline for (0..4) |i| r[i] = (un[i] >> s) | (un[i + 1] << left);
    }
    return fromLimbs(r);
}

/// Unrolled remainder of a 512-bit value modulo a 4-limb (193..256-bit) divisor.
pub fn rem512By4Limbs(u: [8]u64, v: [4]u64) u256 {
    invariant.assert(v[3] != 0, "wide_arith.rem512By4Limbs: top limb must be non-zero");
    const s: u6 = @intCast(@clz(v[3]));
    var vn: [4]u64 = v;
    if (s != 0) {
        const right: u6 = @intCast(64 - @as(usize, s));
        vn[0] = v[0] << s;
        inline for (1..4) |i| vn[i] = (v[i] << s) | (v[i - 1] >> right);
    }
    invariant.assert((vn[3] >> 63) == 1, "wide_arith.rem512By4Limbs: normalized top limb MSB must be 1");
    const d_inv = recip2by1(vn[3]);
    return rem512By4LimbsPrecomp(u, vn, d_inv, s);
}

/// `(a * b) % modulus` over the 512-bit product, or 0 when `modulus` is 0.
pub inline fn mulmod(a: u256, b: u256, modulus: u256) u256 {
    if (modulus <= 1 or a == 0 or b == 0) return 0;
    // Fast path for `modulus == 2^256 - 1` (Uniswap V3 FullMath.mulDiv):
    // 2^256 ≡ 1 (mod 2^256 - 1), so folding hi + lo + carry needs zero divisions.
    if (modulus == std.math.maxInt(u256)) {
        const wide = @as(u512, a) * b;
        const lo: u256 = @truncate(wide);
        const hi: u256 = @truncate(wide >> 256);
        const s1 = @addWithOverflow(lo, hi);
        const s2 = @addWithOverflow(s1[0], @as(u256, s1[1]));
        const folded = s2[0] +% @as(u256, s2[1]);
        return if (folded == std.math.maxInt(u256)) 0 else folded;
    }
    // Power-of-two modulus: bitmask with zero divisions.
    if ((modulus & (modulus - 1)) == 0) {
        return (a *% b) & (modulus - 1);
    }
    const wide = @as(u512, a) * b;
    if (wide < modulus) return @truncate(wide);
    if ((wide >> 256) == 0) return rem(@truncate(wide), modulus);
    const mod_limbs = toLimbs(modulus);
    if (mod_limbs[3] != 0) {
        return @import("barrett_mulmod.zig").mulmod4LimbsPrechecked(wide, modulus, a < modulus and b < modulus);
    }
    var product: [8]u64 = undefined;
    inline for (0..8) |i| product[i] = @truncate(wide >> (64 * i));
    var q: [8]u64 = undefined;
    return fromLimbs(W.divRemOpts(8, 4, false, true, product, mod_limbs, &q));
}

/// `a / b` for one-limb operands, or 0 when `b` is 0.
pub inline fn div64(a: u64, b: u64) u64 {
    return if (b == 0) 0 else a / b;
}

/// `a % b` for one-limb operands, or 0 when `b` is 0.
pub inline fn rem64(a: u64, b: u64) u64 {
    return if (b == 0) 0 else a % b;
}

/// `(a + b) % modulus` for one-limb operands, or 0 when `modulus` is 0.
/// Reduced inputs (`a < modulus and b < modulus`) use a branchless conditional
/// subtraction with zero divisions even when `a + b >= 2^64`.
pub inline fn addmod64(a: u64, b: u64, modulus: u64) u64 {
    if (modulus <= 1) return 0;
    if (a < modulus and b < modulus) {
        @branchHint(.likely);
        return verified_ops.addmod64Reduced(a, b, modulus);
    }
    const sum = @addWithOverflow(a, b);
    if (sum[1] == 0) return sum[0] % modulus;
    var r: u64 = undefined;
    _ = divWide(u64, 1, sum[0], modulus, &r);
    return r;
}

/// `(a * b) % modulus` for one-limb operands, or 0 when `modulus` is 0.
pub inline fn mulmod64(a: u64, b: u64, modulus: u64) u64 {
    if (modulus <= 1 or a == 0 or b == 0) return 0;
    const product = @as(u128, a) * b;
    const hi: u64 = @intCast(product >> 64);
    const lo: u64 = @truncate(product);
    if (hi == 0) return lo % modulus;
    var r: u64 = undefined;
    const hi_rem = if (hi < modulus) hi else hi % modulus;
    _ = divWide(u64, hi_rem, lo, modulus, &r);
    return r;
}

// ====== TESTS ======

const testing = std.testing;

/// Limbs that reach the boundary cases of algorithm D far more often than uniform
/// random limbs do.
fn edgeLimb(random: std.Random) u64 {
    return switch (random.uintLessThan(u8, 10)) {
        0 => 0,
        1 => 1,
        2 => std.math.maxInt(u64),
        3 => std.math.maxInt(u64) - 1,
        4 => 1 << 63,
        5 => (1 << 63) - 1,
        6 => (1 << 63) + 1,
        7 => random.int(u32),
        else => random.int(u64),
    };
}

/// A 256-bit value with a random number of significant limbs made of edge limbs.
fn edgeWord(random: std.Random) u256 {
    const count = random.uintLessThan(u8, 5);
    var limbs: [4]u64 = @splat(0);
    for (0..count) |i| limbs[i] = edgeLimb(random);
    return fromLimbs(limbs);
}

test "divWide matches native 128-bit division" {
    var prng = std.Random.DefaultPrng.init(0x5eed_d1f1_de00_0001);
    const random = prng.random();
    for (0..200_000) |_| {
        const d = @max(edgeLimb(random), 1);
        const hi = edgeLimb(random) % d;
        const lo = edgeLimb(random);
        const n = (@as(u128, hi) << 64) | lo;
        var r_soft: u64 = undefined;
        const q_soft = divWideSoft(hi, lo, d, &r_soft);
        var r: u64 = undefined;
        const q = divWide(u64, hi, lo, d, &r);
        try testing.expectEqual(@as(u64, @intCast(n / d)), q_soft);
        try testing.expectEqual(@as(u64, @intCast(n % d)), r_soft);
        try testing.expectEqual(q_soft, q);
        try testing.expectEqual(r_soft, r);
    }
}

test "divWideSoft handles the largest operands" {
    const max = std.math.maxInt(u64);
    var r: u64 = undefined;
    try testing.expectEqual(@as(u64, max), divWideSoft(max - 1, max, max, &r));
    try testing.expectEqual(@as(u64, max - 1), r);
    try testing.expectEqual(@as(u64, 0), divWideSoft(0, 0, 1, &r));
    try testing.expectEqual(@as(u64, 0), r);
    try testing.expectEqual(@as(u64, max), divWideSoft(0, max, 1, &r));
    try testing.expectEqual(@as(u64, 0), r);
    try testing.expectEqual(@as(u64, 1), divWideSoft(0, 1 << 63, 1 << 63, &r));
    try testing.expectEqual(@as(u64, 0), r);
}

test "algorithm D with 8-bit limbs: every 16-bit divisor against random 32-bit dividends" {
    const W8 = Wide(u8);
    var prng = std.Random.DefaultPrng.init(0x5eed_d1f1_de00_0002);
    const random = prng.random();
    var divisor: u32 = 0;
    while (divisor <= std.math.maxInt(u16)) : (divisor += 1) {
        for (0..24) |round| {
            // Mix uniform dividends with dividends just below and above multiples of the
            // divisor, where the quotient estimate is most often wrong.
            var dividend = random.int(u32);
            if (round % 3 == 1 and divisor != 0) dividend = (dividend / divisor) *% divisor -% @as(u32, @intCast(round % 5));
            if (round % 3 == 2) dividend |= 0xff00_0000;
            const u = [4]u8{ @truncate(dividend), @truncate(dividend >> 8), @truncate(dividend >> 16), @truncate(dividend >> 24) };
            const v = [2]u8{ @truncate(divisor), @truncate(divisor >> 8) };
            var q: [4]u8 = undefined;
            const r = W8.divRem(4, 2, u, v, &q);
            const got_q = @as(u32, q[0]) | (@as(u32, q[1]) << 8) | (@as(u32, q[2]) << 16) | (@as(u32, q[3]) << 24);
            const got_r = @as(u32, r[0]) | (@as(u32, r[1]) << 8);
            const want_q: u32 = if (divisor == 0) 0 else dividend / divisor;
            const want_r: u32 = if (divisor == 0) 0 else dividend % divisor;
            try testing.expectEqual(want_q, got_q);
            try testing.expectEqual(want_r, got_r);
        }
    }
}

test "algorithm D with 8-bit limbs: 64-bit dividends by 32-bit divisors" {
    const W8 = Wide(u8);
    var prng = std.Random.DefaultPrng.init(0x5eed_d1f1_de00_0003);
    const random = prng.random();
    for (0..1_000_000) |round| {
        var dividend = random.int(u64);
        var divisor = random.int(u32);
        // Vary the number of significant limbs and saturate limbs to hit `qhat == max`.
        divisor >>= @intCast(8 * random.uintLessThan(u8, 4));
        dividend >>= @intCast(8 * random.uintLessThan(u8, 8));
        if (round % 4 == 0) divisor |= 0xff00_0000;
        if (round % 8 == 0) dividend |= 0xffff_0000_0000_0000;
        if (round % 16 == 0 and divisor != 0) dividend = (dividend / divisor) * divisor;
        var u: [8]u8 = undefined;
        var v: [4]u8 = undefined;
        for (0..8) |i| u[i] = @truncate(dividend >> @intCast(8 * i));
        for (0..4) |i| v[i] = @truncate(divisor >> @intCast(8 * i));
        var q: [8]u8 = undefined;
        const r = W8.divRem(8, 4, u, v, &q);
        var got_q: u64 = 0;
        var got_r: u64 = 0;
        for (0..8) |i| got_q |= @as(u64, q[i]) << @intCast(8 * i);
        for (0..4) |i| got_r |= @as(u64, r[i]) << @intCast(8 * i);
        const want_q: u64 = if (divisor == 0) 0 else dividend / divisor;
        const want_r: u64 = if (divisor == 0) 0 else dividend % divisor;
        try testing.expectEqual(want_q, got_q);
        try testing.expectEqual(want_r, got_r);
    }
}

test "remainder dispatch covers every divisor width and normalization shift" {
    var prng = std.Random.DefaultPrng.init(0x4152_4954_4815);
    const random = prng.random();
    const max = std.math.maxInt(u256);
    try testing.expectEqual(@as(u256, 0), rem(max, 0));
    for (0..256) |bit| {
        const high = @as(u256, 1) << @intCast(bit);
        for (0..32) |index| {
            const d = switch (index) {
                0 => high,
                1 => high | (high - 1),
                else => high | (random.int(u256) & (high - 1)),
            };
            for ([_]u256{ d - 1, d, d +% 1, max, random.int(u256) }) |a| {
                try testing.expectEqual(a % d, rem(a, d));
                var untouched = [_]u64{ 1, 2, 3, 4 };
                const r = W.divRemOpts(4, 4, false, true, toLimbs(a), toLimbs(d), &untouched);
                try testing.expectEqual(a % d, fromLimbs(r));
                try testing.expectEqual([_]u64{ 1, 2, 3, 4 }, untouched);
            }
        }
    }
}

test "div and rem match native u256 division" {
    var prng = std.Random.DefaultPrng.init(0x5eed_d1f1_de00_0004);
    const random = prng.random();
    for (0..200_000) |_| {
        const a = edgeWord(random);
        const b = edgeWord(random);
        const want_q: u256 = if (b == 0) 0 else a / b;
        const want_r: u256 = if (b == 0) 0 else a % b;
        try testing.expectEqual(want_q, div(a, b));
        try testing.expectEqual(want_r, rem(a, b));
    }
}

test "div and rem: add-back and saturated-estimate vectors" {
    const max = std.math.maxInt(u64);
    const cases = [_][2][4]u64{
        // 64-bit forms of the Hacker's Delight `divmnu` vectors that need step D6.
        .{ .{ 3, 0, 1 << 63, 0 }, .{ 1, 0, 1 << 61, 0 } },
        .{ .{ 0, max - 1, 1 << 63, 0 }, .{ max, 1 << 63, 0, 0 } },
        .{ .{ 0, 0, 1 << 63, (1 << 63) - 1 }, .{ max, 0, 1 << 63, 0 } },
        .{ .{ 0, 0, 0, 1 << 63 }, .{ 1, 0, 1 << 63, 0 } },
        // Top limbs equal: the estimate saturates.
        .{ .{ 0, 0, max, max }, .{ max, max, 0, 0 } },
        .{ .{ max, max, max, max }, .{ max, max, max, 0 } },
        .{ .{ max, max, max, max }, .{ 1, max, 0, 0 } },
        .{ .{ 0, 0, 0, max }, .{ 0, 0, max, 0 } },
        .{ .{ max, max, max, max }, .{ max, max, max, max } },
        .{ .{ max - 1, max, max, max }, .{ max, max, max, max } },
        .{ .{ 0, 0, 0, 1 << 63 }, .{ max, max, max, (1 << 63) - 1 } },
        .{ .{ 0, 0, 0, 1 << 63 }, .{ 0, 0, 0, 1 << 63 } },
        .{ .{ 0, 0, 0, 1 }, .{ max, max, max, 0 } },
        .{ .{ 5, 0, 0, 0 }, .{ 0, 1, 0, 0 } },
        .{ .{ max, max, max, max }, .{ 0, 0, 0, 0 } },
        .{ .{ max, max, max, max }, .{ 1, 0, 0, 0 } },
        .{ .{ max, max, max, max }, .{ 2, 0, 0, 0 } },
        .{ .{ max, max, max, max }, .{ max, 0, 0, 0 } },
    };
    for (cases) |case| {
        const a = fromLimbs(case[0]);
        const b = fromLimbs(case[1]);
        const want_q: u256 = if (b == 0) 0 else a / b;
        const want_r: u256 = if (b == 0) 0 else a % b;
        try testing.expectEqual(want_q, div(a, b));
        try testing.expectEqual(want_r, rem(a, b));
        // The quotient and remainder reconstruct the dividend.
        if (b != 0) try testing.expectEqual(a, div(a, b) *% b +% rem(a, b));
    }
}

test "addmod matches 512-bit reference arithmetic" {
    var prng = std.Random.DefaultPrng.init(0x5eed_d1f1_de00_0005);
    const random = prng.random();
    for (0..100_000) |_| {
        const a = edgeWord(random);
        const b = edgeWord(random);
        const m = edgeWord(random);
        const want: u256 = if (m == 0) 0 else @intCast((@as(u512, a) + b) % m);
        try testing.expectEqual(want, addmod(a, b, m));
    }
    const max = std.math.maxInt(u256);
    try testing.expectEqual(@as(u256, 0), addmod(max, max, 0));
    try testing.expectEqual(@as(u256, 0), addmod(max, max, max));
    try testing.expectEqual(@as(u256, max - 1), addmod(max, max - 1, max));
    try testing.expectEqual(@as(u256, 0), addmod(max, 1, 1));
    try testing.expectEqual(@as(u256, 2), addmod(max, 2, max));
    try testing.expectEqual(@as(u256, 0), addmod(max, 1, 2));
}

test "addmod with reduced addends matches 512-bit reference arithmetic" {
    var prng = std.Random.DefaultPrng.init(0x5eed_d1f1_de00_0008);
    const random = prng.random();
    var reduced_cases: usize = 0;
    for (0..100_000) |round| {
        var m = edgeWord(random);
        if (round % 2 == 0) m |= @as(u256, 1) << 255;
        // Addends on both sides of the modulus: below it, equal to it, one above it.
        const a = if (m == 0) edgeWord(random) else switch (round % 4) {
            0 => m - 1,
            1 => m,
            2 => m +% 1,
            else => edgeWord(random) % m,
        };
        const b = if (m == 0) edgeWord(random) else switch ((round / 4) % 3) {
            0 => m - 1,
            1 => random.int(u256) % m,
            else => random.int(u256),
        };
        if (verified_ops.addmodOperandsReduced(a, b, m)) reduced_cases += 1;
        const want: u256 = if (m == 0) 0 else @intCast((@as(u512, a) + b) % m);
        try testing.expectEqual(want, addmod(a, b, m));
    }
    try testing.expect(reduced_cases > 10_000);
}

test "mulmod matches 512-bit reference arithmetic" {
    var prng = std.Random.DefaultPrng.init(0x5eed_d1f1_de00_0006);
    const random = prng.random();
    for (0..50_000) |_| {
        const a = edgeWord(random);
        const b = edgeWord(random);
        const m = edgeWord(random);
        const want: u256 = if (m == 0) 0 else @intCast((@as(u512, a) * b) % m);
        try testing.expectEqual(want, mulmod(a, b, m));
    }
    const max = std.math.maxInt(u256);
    try testing.expectEqual(@as(u256, 0), mulmod(max, max, 0));
    try testing.expectEqual(@as(u256, 0), mulmod(max, max, 1));
    try testing.expectEqual(@as(u256, 0), mulmod(max, max, max));
    try testing.expectEqual(@as(u256, 1), mulmod(max, max, max - 1));
    try testing.expectEqual(@as(u256, 0), mulmod(0, max, 7));
}

test "one-limb fast paths match the wide routines" {
    var prng = std.Random.DefaultPrng.init(0x5eed_d1f1_de00_0007);
    const random = prng.random();
    for (0..200_000) |_| {
        const a = edgeLimb(random);
        const b = edgeLimb(random);
        const m = edgeLimb(random);
        try testing.expectEqual(div(a, b), @as(u256, div64(a, b)));
        try testing.expectEqual(rem(a, b), @as(u256, rem64(a, b)));
        try testing.expectEqual(mulmod(a, b, m), @as(u256, mulmod64(a, b, m)));
        const want: u64 = if (m == 0) 0 else @intCast((@as(u128, a) * b) % m);
        try testing.expectEqual(want, mulmod64(a, b, m));
        try testing.expect(fitsU64(a));
        try testing.expect(!fitsU64((@as(u256, 1) << 64) | a));
    }
}

test "single limb remainder across all shifts and the two-limb crossover" {
    var prng = std.Random.DefaultPrng.init(0x7265_6d31_3231_35);
    const random = prng.random();
    const max = std.math.maxInt(u256);
    const threshold = @as(u256, 1) << 128;
    for (0..64) |bit| {
        const high = @as(u64, 1) << @intCast(bit);
        for (0..128) |i| {
            const d = switch (i) {
                0 => high,
                1 => high | (high - 1),
                else => high | (random.int(u64) & (high - 1)),
            };
            const wide: u256 = d;
            const multiple = max - max % wide;
            const inputs = [_]u256{
                threshold - 1, threshold,     threshold + 1,    max, multiple - 1,
                multiple,      multiple +% 1, random.int(u256),
            };
            for (inputs) |a| {
                try testing.expectEqual(a % wide, rem(a, wide));
                // Exercise the software path even on targets with hardware divq.
                try testing.expectEqual(a % wide, @as(u256, remOneLimbPreinv(toLimbs(a), d)));
            }
        }
    }
}

test "divWidePreinv matches divWide across exhaustive 8-bit and 200k 64-bit cases" {
    // Exhaustively verify Möller-Granlund Algorithm 4 over all normalized u8 triples.
    var d8: usize = 128;
    while (d8 < 256) : (d8 += 1) {
        const d: u8 = @intCast(d8);
        const inv: u8 = @intCast((@as(u32, 0xFFFF) / d) - 256);
        var hi_i: usize = 0;
        while (hi_i < d8) : (hi_i += 1) {
            const hi: u8 = @intCast(hi_i);
            var lo_i: usize = 0;
            while (lo_i < 256) : (lo_i += 1) {
                const lo: u8 = @intCast(lo_i);
                const prod: u16 = @as(u16, hi) * inv + ((@as(u16, hi) << 8) | lo);
                var q1: u8 = @truncate(prod >> 8);
                const q0: u8 = @truncate(prod);
                q1 +%= 1;
                var r: u8 = lo -% q1 *% d;
                if (r > q0) {
                    q1 -%= 1;
                    r +%= d;
                }
                if (r >= d) {
                    q1 +%= 1;
                    r -%= d;
                }
                const num: u16 = (@as(u16, hi) << 8) | lo;
                try testing.expectEqual(@as(u8, @intCast(num / d)), q1);
                try testing.expectEqual(@as(u8, @intCast(num % d)), r);
            }
        }
    }
    var prng = std.Random.DefaultPrng.init(0x5eed_d1f1_de00_0008);
    const random = prng.random();
    const edge_ds = [_]u64{ 1 << 63, (1 << 63) + 1, std.math.maxInt(u64), std.math.maxInt(u64) - 1, 0xC19139CB84C680A6 };
    for (edge_ds) |d| {
        const d_inv = recip2by1(d);
        for ([_]u64{ 0, 1, d - 1, d >> 1 }) |hi| {
            for ([_]u64{ 0, 1, d - 1, d, std.math.maxInt(u64) }) |lo| {
                var r_ref: u64 = undefined;
                const q_ref = divWide(u64, hi, lo, d, &r_ref);
                var r_got: u64 = undefined;
                const q_got = divWidePreinv(hi, lo, d, d_inv, &r_got);
                try testing.expectEqual(q_ref, q_got);
                try testing.expectEqual(r_ref, r_got);
            }
        }
    }
    for (0..200_000) |_| {
        const d = edgeLimb(random) | (@as(u64, 1) << 63);
        const hi = edgeLimb(random) % d;
        const lo = edgeLimb(random);
        var r_ref: u64 = undefined;
        const q_ref = divWide(u64, hi, lo, d, &r_ref);
        var r_got: u64 = undefined;
        const q_got = divWidePreinv(hi, lo, d, recip2by1(d), &r_got);
        try testing.expectEqual(q_ref, q_got);
        try testing.expectEqual(r_ref, r_got);
    }
}

test "rem512By4Limbs boundary cases" {
    // 1. s == 0 (top bit of v[3] set): max 512-bit mod max 256-bit = 0 since 2^512 - 1 = (2^256 + 1)(2^256 - 1)
    const max4: [4]u64 = .{ std.math.maxInt(u64), std.math.maxInt(u64), std.math.maxInt(u64), std.math.maxInt(u64) };
    const max8: [8]u64 = @splat(std.math.maxInt(u64));
    try testing.expectEqual(@as(u256, 0), rem512By4Limbs(max8, max4));

    // 2. s == 0, (max 512-bit - 1) mod max 256-bit = max 256-bit - 1
    var max8_minus_1 = max8;
    max8_minus_1[0] -= 1;
    try testing.expectEqual(std.math.maxInt(u256) - 1, rem512By4Limbs(max8_minus_1, max4));

    // 3. s == 63 (v[3] == 1, minimal 4-limb divisor = 2^192): remainder is the low 192 bits of u
    const v_min4: [4]u64 = .{ 0, 0, 0, 1 };
    const u_mixed: [8]u64 = .{
        0x1122334455667788, 0x99aabbccddeeff00, 0xfedcba9876543210, 0x0123456789abcdef,
        0xdeadbeefcafebabe, 0x0badf00d12345678, 0xabcdef0123456789, 0xffffffffffffffff,
    };
    const expected_low192 = fromLimbs(.{ u_mixed[0], u_mixed[1], u_mixed[2], 0 });
    try testing.expectEqual(expected_low192, rem512By4Limbs(u_mixed, v_min4));

    // 4. u < v (high 4 limbs all zero and u_lo < v): remainder equals u_lo unchanged
    const v_msb: [4]u64 = .{ 7, 11, 13, (@as(u64, 1) << 63) | 5 };
    const u_small: [8]u64 = .{ 6, 11, 13, (@as(u64, 1) << 63) | 5, 0, 0, 0, 0 };
    try testing.expectEqual(fromLimbs(.{ 6, 11, 13, (@as(u64, 1) << 63) | 5 }), rem512By4Limbs(u_small, v_msb));

    // 5. u == v (exact single multiple): remainder is 0
    const u_eq: [8]u64 = .{ v_msb[0], v_msb[1], v_msb[2], v_msb[3], 0, 0, 0, 0 };
    try testing.expectEqual(@as(u256, 0), rem512By4Limbs(u_eq, v_msb));

    // 6. Trigger Knuth D6 add-back branch: v = [max, max, max, 2^63], u_hi = [0, 0, 0, 2^63 - 1]
    const v_d6: [4]u64 = .{ std.math.maxInt(u64), std.math.maxInt(u64), std.math.maxInt(u64), @as(u64, 1) << 63 };
    const u_d6: [8]u64 = .{ 0, 0, 0, 0, 0, 0, 0, (@as(u64, 1) << 63) - 1 };
    const u_d6_512: u512 = @as(u512, (@as(u64, 1) << 63) - 1) << 448;
    const v_d6_512: u512 = @as(u512, fromLimbs(v_d6));
    try testing.expectEqual(@as(u256, @intCast(u_d6_512 % v_d6_512)), rem512By4Limbs(u_d6, v_d6));
}

test "addmod64 matches exact 128-bit modular addition across carry and edge moduli" {
    const max64 = std.math.maxInt(u64);
    const edges = [_]u64{ 0, 1, 2, 3, 7, 1 << 63, (1 << 63) + 1, max64 - 1, max64 };
    for (edges) |m| {
        for (edges) |a| {
            for (edges) |b| {
                const want: u64 = if (m == 0) 0 else @intCast((@as(u128, a) + @as(u128, b)) % @as(u128, m));
                try testing.expectEqual(want, addmod64(a, b, m));
            }
        }
    }
    var prng = std.Random.DefaultPrng.init(0x5eed_add6_4000_0001);
    const random = prng.random();
    for (0..50_000) |_| {
        const a = edgeLimb(random);
        const b = edgeLimb(random);
        const m = edgeLimb(random);
        const want: u64 = if (m == 0) 0 else @intCast((@as(u128, a) + @as(u128, b)) % @as(u128, m));
        try testing.expectEqual(want, addmod64(a, b, m));
    }
}

test "div and rem power-of-two and quotient-1 fast paths match native u256" {
    const max256 = std.math.maxInt(u256);
    var prng = std.Random.DefaultPrng.init(0x5eed_d1f1_de00_0009);
    const random = prng.random();
    for (0..256) |k| {
        const d: u256 = @as(u256, 1) << @intCast(k);
        const n = random.int(u256);
        try testing.expectEqual(n / d, div(n, d));
        try testing.expectEqual(n % d, rem(n, d));
    }
    for (0..20_000) |_| {
        const d = edgeWord(random);
        if (d == 0) continue;
        const delta = edgeWord(random) % d;
        const n_ov = @addWithOverflow(d, delta);
        if (n_ov[1] == 0) {
            try testing.expectEqual(@as(u256, 1), div(n_ov[0], d));
            try testing.expectEqual(delta, rem(n_ov[0], d));
        }
        try testing.expectEqual(max256 / d, div(max256, d));
        try testing.expectEqual(max256 % d, rem(max256, d));
    }
}
test "normalized estimates across the zero high limb boundary" {
    var prng = std.Random.DefaultPrng.init(0xd311_1215);
    const random = prng.random();
    for (0..4096) |i| {
        const d = switch (i) {
            0 => @as(u64, 1) << 63,
            1 => std.math.maxInt(u64),
            else => random.int(u64) | (@as(u64, 1) << 63),
        };
        for ([_]u64{ 0, 1, d - 1, random.int(u64) % d }) |hi| {
            for ([_]u64{ 0, d - 1, d, std.math.maxInt(u64), random.int(u64) }) |lo| {
                const n = (@as(u128, hi) << 64) | lo;
                var r: u64 = undefined;
                const q = divWideShifted(hi, lo, d, &r, 0, true);
                try testing.expectEqual(@as(u64, @intCast(n / d)), q);
                try testing.expectEqual(@as(u64, @intCast(n % d)), r);
            }
        }
    }
}

test "two-limb remainder with saturated and corrected digits" {
    var rng = std.Random.DefaultPrng.init(0x1215_d3);
    const random = rng.random();
    const max = std.math.maxInt(u256);
    for (0..64) |bit| {
        const high = @as(u256, 1) << @intCast(64 + bit);
        for (0..512) |_| {
            const d = high | (random.int(u256) & (high - 1));
            const shifted = d << 64;
            for ([_]u256{ shifted - 1, shifted, shifted + 1, max, random.int(u256) }) |a| {
                try testing.expectEqual(a % d, rem(a, d));
            }
        }
    }
}

test "normalized division straddles the leading quotient digit cutoff" {
    var prng = std.Random.DefaultPrng.init(0x918e_ca44);
    const random = prng.random();
    const max = std.math.maxInt(u64);
    for (0..4096) |i| {
        const d = switch (i) {
            0 => @as(u64, 1) << 63,
            1 => max,
            else => random.int(u64) | (@as(u64, 1) << 63),
        };
        const cutoff = d >> 32;
        for ([_]u64{ cutoff - 1, cutoff, cutoff + 1, random.int(u32) }) |hi| {
            for ([_]u64{ 0, max, random.int(u64) }) |lo| {
                const n = (@as(u128, hi) << 64) | lo;
                var r: u64 = undefined;
                const q = divWideShifted(hi, lo, d, &r, 0, true);
                try testing.expectEqual(@as(u64, @intCast(n / d)), q);
                try testing.expectEqual(@as(u64, @intCast(n % d)), r);
                const divisor = (@as(u256, d) << 64) | random.int(u64);
                const dividend = (@as(u256, n) << 64) | random.int(u64);
                try testing.expectEqual(dividend % divisor, rem(dividend, divisor));
            }
        }
    }
}
