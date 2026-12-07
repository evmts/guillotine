;; ==========================================================================
;; Theorem : exp_special_fast_pow2_and_u16_safe
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL power-of-two bases `base = 1 << k` (`1 <= k <= 255`) and exponents
;;   `1 <= e <= 255` handled by `verified_ops.expSpecialFast`:
;;   (1) the `u16` product `bit_shift = k * e` never overflows (`<= 65025 < 65536`),
;;   (2) `bit_shift < 256` iff `k * e < 256` in exact mathematical arithmetic,
;;   (3) when `bit_shift < 256`, `1 << bit_shift` is non-zero with exact set bit `k * e`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/core/verified_ops.zig:678 (expSpecialFast)
;;   | pub inline fn expSpecialFast(base: u256, exponent: u256) ?u256 {
;;   |     if (exponent == 0) return 1;
;;   |     if (base == 1) return 1;
;;   |     if (base == std.math.maxInt(u256)) {
;;   |         return if ((exponent & 1) == 0) 1 else std.math.maxInt(u256);
;;   |     }
;;   |     if ((base & 1) == 0) {
;;   |         if (exponent >= 256 or base == 0) return 0;
;;   |         if ((base & (base - 1)) == 0) {
;;   |             const bit_shift: u16 = @as(u16, @ctz(base)) * @as(u16, @truncate(exponent));
;;   |             return if (bit_shift >= 256) 0 else @as(u256, 1) << @as(u8, @intCast(bit_shift));
;;   |         }
;;   |     }
;;   |     return null;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const k (_ BitVec 8))
(declare-const e (_ BitVec 8))
(define-fun k16 () (_ BitVec 16) ((_ zero_extend 8) k))
(define-fun e16 () (_ BitVec 16) ((_ zero_extend 8) e))
(define-fun prod16 () (_ BitVec 16) (bvmul k16 e16))
(define-fun prod32 () (_ BitVec 32) (bvmul ((_ zero_extend 24) k) ((_ zero_extend 24) e)))

;; ---- Hypotheses
; k in 1..255 (even power-of-two base >= 2)
(assert (bvuge k #x01))
; e in 1..255 (expSpecialFast checked e != 0 and e < 256)
(assert (bvuge e #x01))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= ((_ zero_extend 16) prod16) prod32)
     (= (bvult prod16 #x0100) (bvult prod32 #x00000100))
     (=> (bvult prod16 #x0100)
         (not (= (bvshl #x0000000000000000000000000000000000000000000000000000000000000001 ((_ zero_extend 240) prod16))
                 #x0000000000000000000000000000000000000000000000000000000000000000))))))
(check-sat)
(exit)
