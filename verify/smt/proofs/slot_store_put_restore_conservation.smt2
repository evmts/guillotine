;; ==========================================================================
;; Theorem : slot_store_put_restore_conservation
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL single-key SlotStore states (exists, val, non_zero, key_count) satisfying
;;   the account counter invariants and ALL new_val : Word:
;;   SlotStore.put followed by SlotStore.restore(key, previous) preserves no-overflow/no-underflow
;;   and recovers the exact original (exists, val, non_zero, key_count).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/storage/slot_store.zig:292 (restore)
;;   |     pub fn restore(self: *SlotStore, key: SlotKey, previous: ?u256) void {
;;   |         // The `put` being undone created the index entry and nothing removes it.
;;   |         const account = self.findAccountIndex(key.address) orelse return;
;;   |         const value = previous orelse {
;;   |             const removed = self.slots.fetchRemove(key) orelse return;
;;   |             if (removed.value != 0) account.non_zero -= 1;
;;   |             removeKey(&account.keys, key.key);
;;   |             return;
;;   |         };
;;   |         if (self.slots.getPtr(key)) |current| {
;;   |             const before = current.*;
;;   |             current.* = value;
;;   |             if (before == 0 and value != 0) account.non_zero += 1;
;;   |             if (before != 0 and value == 0) account.non_zero -= 1;
;;   |             return;
;;   |         }
;;   |         self.slots.putAssumeCapacity(key, value);
;;   |         account.keys.appendAssumeCapacity(key.key);
;;   |         if (value != 0) account.non_zero += 1;
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const exists0 Bool)
(declare-const val0 Word)
(declare-const nz0 (_ BitVec 64))
(declare-const kc0 (_ BitVec 64))
(declare-const new_val Word)
(define-fun z0 () Word #x0000000000000000000000000000000000000000000000000000000000000000)
(define-fun one64 () (_ BitVec 64) #x0000000000000001)
; put(new_val) -> returns (prev_exists = exists0, prev_val = val0)
(define-fun exists1 () Bool true)
(define-fun val1 () Word new_val)
(define-fun kc1 () (_ BitVec 64) (ite exists0 kc0 (bvadd kc0 one64)))
(define-fun nz1 () (_ BitVec 64)
  (ite exists0
    (ite (= (= val0 z0) (= new_val z0)) nz0
    (ite (not (= new_val z0)) (bvadd nz0 one64) (bvsub nz0 one64)))
    (ite (not (= new_val z0)) (bvadd nz0 one64) nz0)))
; restore(prev_exists = exists0, prev_val = val0) from state 1
(define-fun exists2 () Bool exists0)
(define-fun val2 () Word (ite exists0 val0 val1))
(define-fun kc2 () (_ BitVec 64) (ite exists0 kc1 (bvsub kc1 one64)))
(define-fun nz2 () (_ BitVec 64)
  (ite exists0
    (ite (and (= val1 z0) (not (= val0 z0))) (bvadd nz1 one64)
    (ite (and (not (= val1 z0)) (= val0 z0)) (bvsub nz1 one64) nz1))
    (ite (not (= val1 z0)) (bvsub nz1 one64) nz1)))

;; ---- Hypotheses
; key_count < max_u64 and non_zero <= key_count
(assert (and (bvult kc0 #xffffffffffffffff) (bvule nz0 kc0)))
; if key exists then key_count >= 1
(assert (=> exists0 (bvuge kc0 one64)))
; if key exists and non-zero then non_zero >= 1
(assert (=> (and exists0 (not (= val0 z0))) (bvuge nz0 one64)))
; if key exists and zero then non_zero < key_count
(assert (=> (and exists0 (= val0 z0)) (bvult nz0 kc0)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvule nz1 kc1)
     (=> (not (= new_val z0)) (bvuge nz1 one64))
     (= exists2 exists0)
     (=> exists0 (= val2 val0))
     (= nz2 nz0)
     (= kc2 kc0))))
(check-sat)
(exit)
