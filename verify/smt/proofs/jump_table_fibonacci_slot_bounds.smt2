;; ==========================================================================
;; Theorem : jump_table_fibonacci_slot_bounds
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 32-bit PCs `key` and ALL power-of-two bucket capacities 2^k with k in [2..31]:
;;   JumpTable.slot(key) = (key *% 0x9E3779B1) >> (32 - k) is strictly less than 2^k, and the
;;   shift amount (32 - k) fits in u5 (<= 31).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/preprocessor/dispatch_jump_table.zig:109 (slot)
;;   |         inline fn slot(self: Table, key: u32) usize {
;;   |             return @intCast((key *% HASH_MULT) >> self.shift);
;;   |         }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const key (_ BitVec 32))
(declare-const k (_ BitVec 32))
(define-fun cap () (_ BitVec 32) (bvshl #x00000001 k))
(define-fun shift () (_ BitVec 32) (bvsub #x00000020 k))
(define-fun idx () (_ BitVec 32) (bvlshr (bvmul key #x9e3779b1) shift))

;; ---- Hypotheses
; bucketCapacity returns at least 4 (k >= 2)
(assert (bvuge k #x00000002))
; capacity fits in u32 (k <= 31)
(assert (bvule k #x0000001f))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvult idx cap)
     (bvule shift #x0000001f))))
(check-sat)
(exit)
