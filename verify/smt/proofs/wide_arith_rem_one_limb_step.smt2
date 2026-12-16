;; ==========================================================================
;; Theorem : wide_arith_rem_one_limb_step
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For every nonzero u64 divisor d, its normalization shift and a carry below d,
;;   remOneLimbPreinv builds the exact shifted 128-bit dividend and passes a high limb
;;   strictly below the normalized divisor to divWidePreinv. Unshifting recovers the carry.
;; Notes   :
;;   The two normalization hypotheses characterize clz for nonzero d.
;;   The first carry is zero. The scaling theorem supplies the invariant after each limb.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/core/wide_arith.zig:103 (divByOneLimb)
;;   |         inline fn divByOneLimb(
;;   |             comptime N: usize,
;;   |             comptime M: usize,
;;   |             comptime need_q: bool,
;;   |             comptime need_r: bool,
;;   |             u: [N]Limb,
;;   |             d: Limb,
;;   |             q: *[N]Limb,
;;   |         ) [M]Limb {
;;   |             var r: [M]Limb = @splat(0);
;;   |             // LLVM on AArch64 has native multiply-high but no 128-by-64 divide.
;;   |             const use_reciprocal = builtin.cpu.arch == .aarch64 and builtin.zig_backend == .stage2_llvm;
;;   |             if (comptime Limb == u64 and use_reciprocal and N == 4 and M == 4 and !need_q and need_r) {
;;   |                 if (u[3] != 0 or u[2] != 0) {
;;   |                     r[0] = remOneLimbPreinv(u, d);
;;   |                     return r;
;;   |                 }
;;   |             }
;;   |             var carry: Limb = 0;
;;   |             comptime var idx: usize = N;
;;   |             inline while (idx > 0) {
;;   |                 idx -= 1;
;;   |                 if (idx > 0) {
;;   |                     if ((carry | u[idx]) != 0) {
;;   |                         if (carry == 0 and u[idx] < d) {
;;   |                             carry = u[idx];
;;   |                         } else {
;;   |                             const qi = divWide(Limb, carry, u[idx], d, &carry);
;;   |                             if (comptime need_q) q[idx] = qi;
;;   |                         }
;;   |                     }
;;   |                 } else {
;;   |                     const qi = divWide(Limb, carry, u[0], d, &carry);
;;   |                     if (comptime need_q) q[0] = qi;
;;   |                 }
;;   |             }
;;   |             if (comptime need_r) r[0] = carry;
;;   |             return r;
;;   |         }
;; --- src/core/wide_arith.zig:343 (remOneLimbPreinv)
;;   | inline fn remOneLimbPreinv(u: [4]u64, d: u64) u64 {
;;   |     const shift: u6 = @intCast(@clz(d));
;;   |     const normalized = d << shift;
;;   |     const inverse = recip2by1(normalized);
;;   |     var carry: u64 = 0;
;;   |     inline for (0..4) |i| {
;;   |         const word = u[3 - i];
;;   |         const high = if (shift == 0) carry else carry | (word >> @intCast(@as(u7, 64) - shift));
;;   |         _ = divWidePreinv(high, word << shift, normalized, inverse, &carry);
;;   |     }
;;   |     return carry >> shift;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const shift (_ BitVec 64))
(declare-const d (_ BitVec 64))
(declare-const carry (_ BitVec 64))
(declare-const word (_ BitVec 64))
(define-fun norm () (_ BitVec 64) (bvshl d shift))
(define-fun c () (_ BitVec 64) (bvshl carry shift))
(define-fun hi () (_ BitVec 64)
  (ite (= shift (_ bv0 64)) c (bvor c (bvlshr word (bvsub (_ bv64 64) shift)))))
(define-fun lo () (_ BitVec 64) (bvshl word shift))

;; ---- Hypotheses
; shift is a u6
(assert (bvult shift (_ bv64 64)))
; normalization loses no bits
(assert (= d (bvlshr norm shift)))
; normalized top bit is set
(assert (= ((_ extract 63 63) norm) #b1))
; incoming unscaled carry is reduced
(assert (bvult carry d))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvult hi norm)
 (= (concat hi lo) (bvshl (concat carry word) ((_ zero_extend 64) shift)))
 (= (bvlshr c shift) carry))))
(check-sat)
(exit)
