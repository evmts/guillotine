;; ==========================================================================
;; Theorem : created_contracts_revert_monotonic
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 (count, mark, idx): CreatedContracts.revert(mark)
;;   is a no-op when mark >= count, monotonically non-increasing (new_count <= count),
;;   and retains an entry idx < count iff idx < mark.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/storage/created_contracts.zig:51 (revert)
;;   |     pub fn revert(self: *CreatedContracts, mark: Checkpoint) void {
;;   |         if (mark >= self.created.count()) return;
;;   |         self.created.shrinkRetainingCapacity(mark);
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const count (_ BitVec 64))
(declare-const mark (_ BitVec 64))
(declare-const idx (_ BitVec 64))
(define-fun new_count () (_ BitVec 64) (ite (bvuge mark count) count mark))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvule new_count count)
     (=> (bvuge mark count) (= new_count count))
     (=> (bvult idx count) (= (bvult idx new_count) (bvult idx mark))))))
(check-sat)
(exit)
