;; ==========================================================================
;; Theorem : wide_arith_mulmod_max_u256_fold
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit (hi, lo) (covering every 512-bit product a * b):
;;   wide_arith.mulmod's carry-fold for modulus = 2^256 - 1
;;     s1 = lo + hi (carry c1); s2 = s1 + c1 (carry c2); folded = s2 + c2;
;;     res = (folded == maxInt(u256)) ? 0 : folded
;;   satisfies 0 <= res < 2^256 - 1 and hi * 2^256 + lo == q * (2^256 - 1) + res
;;   for exact integer quotient q, proving res == (hi * 2^256 + lo) mod (2^256 - 1).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/core/wide_arith.zig:546 (mulmod)
;;   | pub inline fn mulmod(a: u256, b: u256, modulus: u256) u256 {
;;   |     if (modulus <= 1 or a == 0 or b == 0) return 0;
;;   |     // Fast path for `modulus == 2^256 - 1` (Uniswap V3 FullMath.mulDiv):
;;   |     // 2^256 ≡ 1 (mod 2^256 - 1), so folding hi + lo + carry needs zero divisions.
;;   |     if (modulus == std.math.maxInt(u256)) {
;;   |         const wide = @as(u512, a) * b;
;;   |         const lo: u256 = @truncate(wide);
;;   |         const hi: u256 = @truncate(wide >> 256);
;;   |         const s1 = @addWithOverflow(lo, hi);
;;   |         const s2 = @addWithOverflow(s1[0], @as(u256, s1[1]));
;;   |         const folded = s2[0] +% @as(u256, s2[1]);
;;   |         return if (folded == std.math.maxInt(u256)) 0 else folded;
;;   |     }
;;   |     // Power-of-two modulus: bitmask with zero divisions.
;;   |     if ((modulus & (modulus - 1)) == 0) {
;;   |         return (a *% b) & (modulus - 1);
;;   |     }
;;   |     const wide = @as(u512, a) * b;
;;   |     if (wide < modulus) return @truncate(wide);
;;   |     if ((wide >> 256) == 0) return rem(@truncate(wide), modulus);
;;   |     const mod_limbs = toLimbs(modulus);
;;   |     if (mod_limbs[3] != 0) {
;;   |         return @import("barrett_mulmod.zig").mulmod4LimbsPrechecked(wide, modulus, a < modulus and b < modulus);
;;   |     }
;;   |     var product: [8]u64 = undefined;
;;   |     inline for (0..8) |i| product[i] = @truncate(wide >> (64 * i));
;;   |     var q: [8]u64 = undefined;
;;   |     return fromLimbs(W.divRemOpts(8, 4, false, true, product, mod_limbs, &q));
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const hi Word)
(declare-const lo Word)
(define-fun s1_257 () (_ BitVec 257) (bvadd ((_ zero_extend 1) lo) ((_ zero_extend 1) hi)))
(define-fun s1 () Word ((_ extract 255 0) s1_257))
(define-fun c1 () (_ BitVec 1) ((_ extract 256 256) s1_257))
(define-fun s2_257 () (_ BitVec 257) (bvadd ((_ zero_extend 1) s1) ((_ zero_extend 256) c1)))
(define-fun s2 () Word ((_ extract 255 0) s2_257))
(define-fun c2 () (_ BitVec 1) ((_ extract 256 256) s2_257))
(define-fun folded () Word (bvadd s2 ((_ zero_extend 255) c2)))
(define-fun is_max () Bool (= folded #xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff))
(define-fun res () Word (ite is_max #x0000000000000000000000000000000000000000000000000000000000000000 folded))
; Exact 514-bit Euclidean verification: hi*2^256 + lo == q*(2^256 - 1) + res
(define-fun wide514 () (_ BitVec 514) (concat #b00 hi lo))
(define-fun q514 () (_ BitVec 514)
  (bvadd ((_ zero_extend 258) hi)
  (bvadd ((_ zero_extend 513) c1)
  (bvadd ((_ zero_extend 513) c2)
         (ite is_max ((_ zero_extend 258) #x0000000000000000000000000000000000000000000000000000000000000001) ((_ zero_extend 258) #x0000000000000000000000000000000000000000000000000000000000000000))))))
(define-fun q_times_mod () (_ BitVec 514)
  (bvsub (bvshl q514 ((_ zero_extend 258) #x0000000000000000000000000000000000000000000000000000000000000100)) q514))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvult res #xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff)
     (= wide514 (bvadd q_times_mod ((_ zero_extend 258) res))))))
(check-sat)
(exit)
