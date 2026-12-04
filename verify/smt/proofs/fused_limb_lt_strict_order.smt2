;; ==========================================================================
;; Theorem : fused_limb_lt_strict_order
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit (top, second): fused_limb_ops.ltLimbs equals 256-bit unsigned
;;   `bvult`, is irreflexive, and is asymmetric (never both lt(a,b) and lt(b,a)).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/instructions/fused_limb_ops.zig:70 (ltLimbs)
;;   | pub fn ltLimbs(top: Limbs, second: Limbs) bool {
;;   |     var borrow: u1 = 0;
;;   |     inline for (0..4) |index| {
;;   |         const first = @subWithOverflow(top[index], second[index]);
;;   |         const rest = @subWithOverflow(first[0], @as(u64, borrow));
;;   |         borrow = first[1] | rest[1];
;;   |     }
;;   |     return borrow == 1;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const t0 (_ BitVec 64))
(declare-const t1 (_ BitVec 64))
(declare-const t2 (_ BitVec 64))
(declare-const t3 (_ BitVec 64))
(declare-const s0 (_ BitVec 64))
(declare-const s1 (_ BitVec 64))
(declare-const s2 (_ BitVec 64))
(declare-const s3 (_ BitVec 64))
(define-fun top () Word (concat t3 t2 t1 t0))
(define-fun sec () Word (concat s3 s2 s1 s0))
(define-fun subBorrow ((x (_ BitVec 64)) (y (_ BitVec 64)) (bin (_ BitVec 64))) (_ BitVec 64)
  (let ((d0 (bvsub x y)))
  (let ((b0 (bvult x y)))
  (let ((b1 (bvult d0 bin)))
    (ite (or b0 b1) #x0000000000000001 #x0000000000000000)))))
(define-fun ltLimbs ((a0 (_ BitVec 64)) (a1 (_ BitVec 64)) (a2 (_ BitVec 64)) (a3 (_ BitVec 64))
                     (b0 (_ BitVec 64)) (b1 (_ BitVec 64)) (b2 (_ BitVec 64)) (b3 (_ BitVec 64))) Bool
  (let ((c0 (subBorrow a0 b0 #x0000000000000000)))
  (let ((c1 (subBorrow a1 b1 c0)))
  (let ((c2 (subBorrow a2 b2 c1)))
  (let ((c3 (subBorrow a3 b3 c2)))
    (= c3 #x0000000000000001))))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= (ltLimbs t0 t1 t2 t3 s0 s1 s2 s3) (bvult top sec))
     (not (ltLimbs t0 t1 t2 t3 t0 t1 t2 t3))
     (not (and (ltLimbs t0 t1 t2 t3 s0 s1 s2 s3) (ltLimbs s0 s1 s2 s3 t0 t1 t2 t3))))))
(check-sat)
(exit)
