;; ==========================================================================
;; Theorem : slot_store_nonzero_adjust_inverse
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 non_zero counts (< 2^64 - 1) and ALL 256-bit (before, after):
;;   if `before != 0` implies `non_zero >= 1`, then SlotStore.adjustNonZero transitioning
;;   `before -> after` never overflows/underflows, and restoring `after -> before` recovers the
;;   exact original `non_zero` count.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/storage/slot_store.zig:279 (adjustNonZero)
;;   |     fn adjustNonZero(self: *SlotStore, address: [20]u8, before: u256, after: u256) void {
;;   |         if ((before == 0) == (after == 0)) return;
;;   |         // Every held slot has an index entry: `putHashed` creates it first.
;;   |         const account = self.findAccountIndex(address) orelse return;
;;   |         if (after != 0) {
;;   |             account.non_zero += 1;
;;   |         } else {
;;   |             account.non_zero -= 1;
;;   |         }
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const count (_ BitVec 64))
(declare-const before Word)
(declare-const after Word)
(define-fun adjust ((c (_ BitVec 64)) (b Word) (a Word)) (_ BitVec 64)
  (ite (= (= b #x0000000000000000000000000000000000000000000000000000000000000000) (= a #x0000000000000000000000000000000000000000000000000000000000000000)) c
  (ite (not (= a #x0000000000000000000000000000000000000000000000000000000000000000)) (bvadd c #x0000000000000001)
    (bvsub c #x0000000000000001))))

;; ---- Hypotheses
; count cannot overflow on +1
(assert (bvult count #xffffffffffffffff))
; invariant: a held non-zero slot means count >= 1
(assert (=> (not (= before #x0000000000000000000000000000000000000000000000000000000000000000)) (bvuge count #x0000000000000001)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= (adjust (adjust count before after) after before) count)
     (=> (not (= after #x0000000000000000000000000000000000000000000000000000000000000000))
         (bvuge (adjust count before after) #x0000000000000001)))))
(check-sat)
(exit)
