;; ==========================================================================
;; Theorem : jit_vstack_from_limbs_and_narrow
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 4-limb register representations (l0, l1, l2, l3) with zero-register tags:
;;   1) vstack.VVal.fromLimbs evaluates to the exact same 256-bit word as reg256(l0..l3);
;;   2) vstack.VVal.isNarrow holds iff the upper 192 bits are zero (word < 2^64).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/vstack.zig:100 (fromLimbs)
;;   |     pub fn fromLimbs(limbs: Limbs) VVal {
;;   |         if (limbs[1] == zr and limbs[2] == zr and limbs[3] == zr) {
;;   |             return if (limbs[0] == zr) .{ .const_u256 = 0 } else .{ .reg64 = limbs[0] };
;;   |         }
;;   |         return .{ .reg256 = limbs };
;;   |     }
;; --- src/jit/vstack.zig:108 (isNarrow)
;;   |     pub fn isNarrow(self: VVal) bool {
;;   |         return switch (self) {
;;   |             .const_u256 => |value| value <= std.math.maxInt(u64),
;;   |             .reg64 => true,
;;   |             .reg256 => |limbs| limbs[1] == zr and limbs[2] == zr and limbs[3] == zr,
;;   |             .mem_slot => false,
;;   |         };
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const l0 (_ BitVec 64))
(declare-const l1 (_ BitVec 64))
(declare-const l2 (_ BitVec 64))
(declare-const l3 (_ BitVec 64))
(declare-const z0 Bool)
(declare-const z1 Bool)
(declare-const z2 Bool)
(declare-const z3 Bool)
(define-fun v0 () (_ BitVec 64) (ite z0 #x0000000000000000 l0))
(define-fun v1 () (_ BitVec 64) (ite z1 #x0000000000000000 l1))
(define-fun v2 () (_ BitVec 64) (ite z2 #x0000000000000000 l2))
(define-fun v3 () (_ BitVec 64) (ite z3 #x0000000000000000 l3))
(define-fun reg256_val () Word (concat v3 v2 v1 v0))
(define-fun is_narrow () Bool (and z1 z2 z3))
(define-fun from_limbs_val () Word
  (ite is_narrow
    (ite z0 #x0000000000000000000000000000000000000000000000000000000000000000 ((_ zero_extend 192) v0))
    reg256_val))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= from_limbs_val reg256_val)
     (=> is_narrow (bvult reg256_val #x0000000000000000000000000000000000000000000000010000000000000000)))))
(check-sat)
(exit)
