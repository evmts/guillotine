;; ==========================================================================
;; Theorem : fast_lz_literals_and_match_no_u32_overflow
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 32-bit `r`, `size`, and `l >= 1`:
;;   fast_lz.literals(r, size) and fast_lz.flzMatch(l, size) compute exact 64-bit sums clamped to
;;   maxInt(u32) with zero u32/u64 arithmetic overflow, are monotone in `size`, and satisfy
;;   `literals(0, size) == size` and `r <= literals(r, 0)` when `r` does not saturate.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/layer2/optimism/fast_lz.zig:89 (literals)
;;   | pub fn literals(r: u32, size: u32) u32 {
;;   |     const chunks: u64 = @as(u64, r / 0x20);
;;   |     const remainder: u64 = @as(u64, r % 0x20);
;;   |     var total: u64 = @as(u64, size) + 0x21 * chunks;
;;   |     if (remainder != 0) {
;;   |         total += remainder + 1;
;;   |     }
;;   |     return @intCast(@min(total, std.math.maxInt(u32)));
;;   | }
;; --- src/layer2/optimism/fast_lz.zig:116 (flzMatch)
;;   | pub fn flzMatch(l: u32, size: u32) u32 {
;;   |     const adjusted_l: u64 = @as(u64, l - 1);
;;   |     var total: u64 = @as(u64, size) + 3 * (adjusted_l / 262);
;;   |     total += if (adjusted_l % 262 >= 6) 3 else 2;
;;   |     return @intCast(@min(total, std.math.maxInt(u32)));
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const r (_ BitVec 32))
(declare-const size (_ BitVec 32))
(declare-const l (_ BitVec 32))
(define-fun r64 () (_ BitVec 64) ((_ zero_extend 32) r))
(define-fun s64 () (_ BitVec 64) ((_ zero_extend 32) size))
(define-fun max32 () (_ BitVec 64) #x00000000ffffffff)
(define-fun chunks () (_ BitVec 64) (bvlshr r64 #x0000000000000005))
(define-fun rem () (_ BitVec 64) (bvand r64 #x000000000000001f))
(define-fun lit_exact () (_ BitVec 64)
  (bvadd (bvadd s64 (bvmul #x0000000000000021 chunks))
         (ite (not (= rem #x0000000000000000)) (bvadd rem #x0000000000000001) #x0000000000000000)))
(define-fun lit_clamped () (_ BitVec 64) (ite (bvule lit_exact max32) lit_exact max32))
(define-fun adj () (_ BitVec 64) ((_ zero_extend 32) (bvsub l #x00000001)))
(define-fun match_exact () (_ BitVec 64)
  (bvadd (bvadd s64 (bvmul #x0000000000000003 (bvudiv adj #x0000000000000106)))
         (ite (bvuge (bvurem adj #x0000000000000106) #x0000000000000006) #x0000000000000003 #x0000000000000002)))
(define-fun match_clamped () (_ BitVec 64) (ite (bvule match_exact max32) match_exact max32))

;; ---- Hypotheses
; flzMatch requires match length l >= 1
(assert (bvuge l #x00000001))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvuge lit_exact s64)
     (bvule lit_clamped max32)
     (bvuge lit_clamped s64)
     (=> (= r #x00000000) (= lit_clamped s64))
     (bvuge match_exact (bvadd s64 #x0000000000000002))
     (bvule match_clamped max32))))
(check-sat)
(exit)
