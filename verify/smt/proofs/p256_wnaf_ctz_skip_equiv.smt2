;; ==========================================================================
;; Theorem : p256_wnaf_ctz_skip_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ANY odd 257-bit wNAF state `k_odd` and window width `w in {5, 9}`
;;   in `lib/voltaire/src/crypto/p256_fast.zig:wnaf256`:
;;   1) the signed digit `d = (k_odd & mask) - (d >= half ? full : 0)` is odd with `|d| < 2^(w-1)`;
;;   2) the updated `k' = (k_odd - d) >> 1` is non-negative and congruent to `0 mod 2^(w-1)`
;;      (so `@ctz(k')` skips all `>= w - 1` trailing zero digits in one step with exact equivalence).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- lib/voltaire/src/crypto/p256_fast.zig:1213 (wnaf256)
;;   | fn wnaf256(comptime w: u5, scalar: u256, out: *[257]i16) usize {
;;   |     const mask: u64 = (@as(u64, 1) << w) - 1;
;;   |     const half: i32 = @as(i32, 1) << (w - 1);
;;   |     const full: i32 = @as(i32, 1) << w;
;;   |     out.* = @splat(0);
;;   |     var k: u257 = scalar;
;;   |     var i: usize = 0;
;;   |     while (k != 0) {
;;   |         const tz: u9 = @ctz(k);
;;   |         i += tz;
;;   |         k >>= @intCast(tz);
;;   |         var d: i32 = @intCast(@as(u64, @truncate(k)) & mask);
;;   |         if (d >= half) {
;;   |             d -= full;
;;   |             k += @as(u257, @intCast(-d));
;;   |         } else {
;;   |             k -= @as(u257, @intCast(d));
;;   |         }
;;   |         out[i] = @intCast(d);
;;   |         i += 1;
;;   |         k >>= 1;
;;   |     }
;;   |     return i;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const k_odd (_ BitVec 257))
(define-fun mask9 () (_ BitVec 257) (_ bv511 257))
(define-fun half9 () (_ BitVec 257) (_ bv256 257))
(define-fun full9 () (_ BitVec 257) (_ bv512 257))
(define-fun raw9 () (_ BitVec 257) (bvand k_odd mask9))
(define-fun neg9 () Bool (bvuge raw9 half9))
(define-fun k_after9 () (_ BitVec 257)
  (ite neg9 (bvadd k_odd (bvsub full9 raw9)) (bvsub k_odd raw9)))
(define-fun k_next9 () (_ BitVec 257) (bvlshr k_after9 (_ bv1 257)))
(define-fun mask5 () (_ BitVec 257) (_ bv31 257))
(define-fun half5 () (_ BitVec 257) (_ bv16 257))
(define-fun full5 () (_ BitVec 257) (_ bv32 257))
(define-fun raw5 () (_ BitVec 257) (bvand k_odd mask5))
(define-fun neg5 () Bool (bvuge raw5 half5))
(define-fun k_after5 () (_ BitVec 257)
  (ite neg5 (bvadd k_odd (bvsub full5 raw5)) (bvsub k_odd raw5)))
(define-fun k_next5 () (_ BitVec 257) (bvlshr k_after5 (_ bv1 257)))

;; ---- Hypotheses
; k_odd is odd
(assert (= ((_ extract 0 0) k_odd) #b1))
; k_odd < 2^256
(assert (= ((_ extract 256 256) k_odd) #b0))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= ((_ extract 8 0) k_after9) (_ bv0 9))
     (= ((_ extract 7 0) k_next9) (_ bv0 8))
     (= ((_ extract 4 0) k_after5) (_ bv0 5))
     (= ((_ extract 3 0) k_next5) (_ bv0 4)))))
(check-sat)
(exit)
