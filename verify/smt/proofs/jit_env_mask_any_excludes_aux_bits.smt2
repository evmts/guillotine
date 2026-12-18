;; ==========================================================================
;; Theorem : jit_env_mask_any_excludes_aux_bits
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 16-bit `EnvMask` bit patterns in `src/jit/analysis.zig:EnvMask.any`:
;;   masking with `0x3FFF` returns true iff any of the 14 frame/tx environment bits (0..13)
;;   is set, and is completely invariant to flipping bits 14 (`returndatasize`) and 15 (`storage`).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/analysis.zig:138 (any)
;;   |     pub fn any(self: EnvMask) bool {
;;   |         return (@as(u16, @bitCast(self)) & env_fields_mask) != 0;
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const bits (_ BitVec 16))
(declare-const aux (_ BitVec 2))
(define-fun any_fast ((x (_ BitVec 16))) Bool (not (= (bvand x #x3fff) #x0000)))
(define-fun any_ref () Bool (not (= ((_ extract 13 0) bits) (_ bv0 14))))
(define-fun flipped () (_ BitVec 16) (bvxor bits (concat aux (_ bv0 14))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= (any_fast bits) any_ref)
     (= (any_fast flipped) (any_fast bits)))))
(check-sat)
(exit)
