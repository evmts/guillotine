;; ==========================================================================
;; Theorem : fused_sub_and_mul_sub_u64_limbs_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit words a, b: fused_limb_ops.subLimbs equals `(a - b) mod 2^256`
;;   bit-for-bit. Here b is arbitrary, so it can be the product supplied by mulSubU64Limbs.
;;   The product is proved separately in fused_mul_u64_limbs_equiv.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/instructions/fused_limb_ops.zig:120 (subLimbs)
;;   | pub fn subLimbs(a: Limbs, b: Limbs) Limbs {
;;   |     const s0 = @subWithOverflow(a[0], b[0]);
;;   |     const s1a = @subWithOverflow(a[1], b[1]);
;;   |     const s1b = @subWithOverflow(s1a[0], @as(u64, s0[1]));
;;   |     const b1: u1 = s1a[1] | s1b[1];
;;   |     const s2a = @subWithOverflow(a[2], b[2]);
;;   |     const s2b = @subWithOverflow(s2a[0], @as(u64, b1));
;;   |     const b2: u1 = s2a[1] | s2b[1];
;;   |     const r3: u64 = a[3] -% b[3] -% @as(u64, b2);
;;   |     return .{ s0[0], s1b[0], s2b[0], r3 };
;;   | }
;; --- src/instructions/fused_limb_ops.zig:133 (mulSubU64Limbs)
;;   | pub fn mulSubU64Limbs(acc: Limbs, x: Limbs, k: u64) Limbs {
;;   |     return subLimbs(acc, mulU64Limbs(x, k));
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const a Word)
(declare-const b Word)
(define-fun subL ((u Word) (v Word)) Word
  (let ((u0 ((_ extract 63 0) u)) (u1 ((_ extract 127 64) u)) (u2 ((_ extract 191 128) u)) (u3 ((_ extract 255 192) u))
        (v0 ((_ extract 63 0) v)) (v1 ((_ extract 127 64) v)) (v2 ((_ extract 191 128) v)) (v3 ((_ extract 255 192) v)))
    (let ((r0 (bvsub u0 v0)) (bw0 (ite (bvult u0 v0) #x0000000000000001 #x0000000000000000)))
      (let ((s1a (bvsub u1 v1)) (bw1a (bvult u1 v1)))
        (let ((r1 (bvsub s1a bw0)) (bw1 (ite (or bw1a (bvult s1a bw0)) #x0000000000000001 #x0000000000000000)))
          (let ((s2a (bvsub u2 v2)) (bw2a (bvult u2 v2)))
            (let ((r2 (bvsub s2a bw1)) (bw2 (ite (or bw2a (bvult s2a bw1)) #x0000000000000001 #x0000000000000000)))
              (let ((r3 (bvsub (bvsub u3 v3) bw2)))
                (concat r3 r2 r1 r0)))))))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (= (subL a b) (bvsub a b))))
(check-sat)
(exit)
