;; ==========================================================================
;; Theorem : secp256k1_modinv_divsteps6_exact
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL odd 64-bit `f, g` and `limit in {3, 4, 5, 6}` in `lib/voltaire/src/crypto/secp256k1_modinv.zig:divsteps62`:
;;   1) One Newton step `f_inv = f * (2 - f * f)` satisfies `(f * f_inv) mod 64 == 1`;
;;   2) The centered multiplier `w = -(g * f_inv) mod 2^limit` satisfies `|w| <= 2^(limit - 1) - 1`;
;;   3) `(g + w * f) mod 2^limit == 0`, guaranteeing at least `limit` trailing zeros are cancelled
;;      while keeping matrix row-norm growth `1 + |w| <= 2^(limit - 1) <= 2^limit`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- lib/voltaire/src/crypto/secp256k1_modinv.zig:22 (divsteps62)
;;   | fn divsteps62(eta: *i64, f0: u64, g0: u64) Matrix {
;;   |     var f = f0;
;;   |     var g = g0;
;;   |     // Matrix entries in two's complement.
;;   |     var u: u64 = 1;
;;   |     var v: u64 = 0;
;;   |     var q: u64 = 0;
;;   |     var r: u64 = 1;
;;   |     var e = eta.*;
;;   |     var remaining: u6 = 62;
;;   |     while (true) {
;;   |         // Halve g while it is even, at most `remaining` times.
;;   |         const zeros: u6 = @intCast(@ctz(g | (@as(u64, std.math.maxInt(u64)) << remaining)));
;;   |         g >>= zeros;
;;   |         u <<= zeros;
;;   |         v <<= zeros;
;;   |         e -= zeros;
;;   |         remaining -= zeros;
;;   |         if (remaining == 0) break;
;;   | 
;;   |         // g is odd. Swap (f, g) to (g, -f) when eta < 0; using an unpredictable
;;   |         // branch here outperforms bit-mask swaps because cmov/branch mispredicts less
;;   |         // than the 15-instruction mask chain.
;;   |         if (e < 0) {
;;   |             e = -e;
;;   |             const tf = f;
;;   |             f = g;
;;   |             g = 0 -% tf;
;;   |             const tu = u;
;;   |             u = q;
;;   |             q = 0 -% tu;
;;   |             const tv = v;
;;   |             v = r;
;;   |             r = 0 -% tv;
;;   |         }
;;   | 
;;   |         // Cancel up to `limit` low bits of g with an odd multiplier w in (-2^(limit-1), 2^(limit-1)].
;;   |         // Since |w| <= 2^(limit-1) - 1 (or 1 when limit == 1), the subsequent shift by >= limit
;;   |         // preserves |u| + |v| <= 2^(62 - remaining') and |q| + |r| <= 2^(62 - remaining').
;;   |         const max_bits: u6 = if (e >= 5) 6 else if (e <= 1) 2 else @intCast(e + 1);
;;   |         const limit: u6 = @min(remaining, max_bits);
;;   |         if (limit <= 2) {
;;   |             if (((f ^ g) & 2) == 0) {
;;   |                 g -%= f;
;;   |                 q -%= u;
;;   |                 r -%= v;
;;   |             } else {
;;   |                 g +%= f;
;;   |                 q +%= u;
;;   |                 r +%= v;
;;   |             }
;;   |         } else {
;;   |             // For odd f, f^2 ≡ 1 (mod 8), so one Newton step gives f^-1 mod 64.
;;   |             const f_inv = f *% (2 -% f *% f);
;;   |             const mask: u64 = (@as(u64, 1) << limit) - 1;
;;   |             const half: u64 = @as(u64, 1) << (limit - 1);
;;   |             const w_u: u64 = (0 -% (g *% f_inv)) & mask;
;;   |             const w: u64 = if (w_u > half) w_u -% (mask +% 1) else w_u;
;;   |             g +%= w *% f;
;;   |             q +%= w *% u;
;;   |             r +%= w *% v;
;;   |         }
;;   |     }
;;   |     eta.* = e;
;;   |     return .{ .u = @bitCast(u), .v = @bitCast(v), .q = @bitCast(q), .r = @bitCast(r) };
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const f (_ BitVec 64))
(declare-const g (_ BitVec 64))
(declare-const limit (_ BitVec 64))
(define-fun f_inv () (_ BitVec 64) (bvmul f (bvsub (_ bv2 64) (bvmul f f))))
(define-fun mask () (_ BitVec 64) (bvsub (bvshl (_ bv1 64) limit) (_ bv1 64)))
(define-fun half () (_ BitVec 64) (bvshl (_ bv1 64) (bvsub limit (_ bv1 64))))
(define-fun w_u () (_ BitVec 64) (bvand (bvneg (bvmul g f_inv)) mask))
(define-fun w () (_ BitVec 64) (ite (bvugt w_u half) (bvsub w_u (bvadd mask (_ bv1 64))) w_u))
(define-fun abs_w () (_ BitVec 64) (ite (bvslt w (_ bv0 64)) (bvneg w) w))
(define-fun g_new () (_ BitVec 64) (bvadd g (bvmul w f)))

;; ---- Hypotheses
; f is odd
(assert (= ((_ extract 0 0) f) #b1))
; g is odd
(assert (= ((_ extract 0 0) g) #b1))
; limit in 3..6
(assert (and (bvuge limit (_ bv3 64)) (bvule limit (_ bv6 64))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= ((_ extract 5 0) (bvmul f f_inv)) (_ bv1 6))
     (bvult abs_w half)
     (= (bvand g_new mask) (_ bv0 64))
     (bvule (bvadd (_ bv1 64) abs_w) half))))
(check-sat)
(exit)
