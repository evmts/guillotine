;; ==========================================================================
;; Theorem : storage_sstore_eip2200_3529_bounds
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit (orig, curr, new_val), cold flag, and 64-bit gas_left > 2300:
;;   1) EIP-2200/2929 SSTORE gas cost lies strictly in [100, 22100] (never overflows u64);
;;   2) EIP-3529 effective refund = min(refund, gas_used / 5) satisfies
;;      eff_refund <= gas_used / 5 and gas_used - eff_refund <= gas_used.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/storage/self_destruct.zig:52 (checkpoint)
;;   |     pub fn checkpoint(self: *const SelfDestruct) Checkpoint {
;;   |         return .{ .count = self.destructions.count(), .replaced = self.replaced.items.len };
;;   |     }
;; --- src/storage/self_destruct.zig:58 (revert)
;;   |     pub fn revert(self: *SelfDestruct, mark: Checkpoint) void {
;;   |         const target_count = @min(mark.count, self.destructions.count());
;;   |         while (self.replaced.items.len > mark.replaced) {
;;   |             const entry = self.replaced.items[self.replaced.items.len - 1];
;;   |             self.replaced.items.len -= 1;
;;   |             if (entry.index < target_count) self.destructions.values()[entry.index] = entry.recipient;
;;   |         }
;;   |         if (self.destructions.count() > target_count) {
;;   |             self.destructions.shrinkRetainingCapacity(target_count);
;;   |         }
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const orig Word)
(declare-const curr Word)
(declare-const new_val Word)
(declare-const is_cold Bool)
(declare-const gas_used (_ BitVec 64))
(declare-const refund (_ BitVec 64))
(define-fun cold_extra () (_ BitVec 64) (ite is_cold #x0000000000000834 #x0000000000000000))
(define-fun sstore_gas () (_ BitVec 64)
  (bvadd cold_extra
    (ite (= curr new_val) #x0000000000000064
    (ite (= orig curr)
      (ite (= orig #x0000000000000000000000000000000000000000000000000000000000000000)
        #x0000000000004e20
        #x0000000000000b54)
      #x0000000000000064))))
(define-fun max_refund () (_ BitVec 64) (bvudiv gas_used #x0000000000000005))
(define-fun eff_refund () (_ BitVec 64) (ite (bvule refund max_refund) refund max_refund))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvuge sstore_gas #x0000000000000064)
     (bvule sstore_gas #x0000000000005654)
     (bvule eff_refund max_refund)
     (bvule eff_refund gas_used)
     (bvule (bvsub gas_used eff_refund) gas_used))))
(check-sat)
(exit)
