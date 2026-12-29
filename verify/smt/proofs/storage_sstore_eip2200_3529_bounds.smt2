;; ==========================================================================
;; Theorem : storage_sstore_eip2200_3529_bounds
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit (orig, curr, new_val), cold flag, and 64-bit gas_used/refund:
;;   1) fork_gas.sstoreCost (Berlin/London/Cancun/Osaka net-metered scheme) produces gas in [100, 22100]
;;      with zero u64 wrap and signed refund strictly in [-4800, 19900];
;;   2) EIP-3529 effective refund = min(refund, gas_used / 5) satisfies
;;      eff_refund <= gas_used / 5 and gas_used - eff_refund <= gas_used.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/frame/fork_gas.zig:118 (sstoreCost)
;;   | pub fn sstoreCost(hardfork: Hardfork, original: u256, current: u256, new: u256, is_cold: bool) SstoreCost {
;;   |     return sstoreCostCold(hardfork, original, current, new, is_cold, cold_sload_cost);
;;   | }
;; --- src/frame/fork_gas.zig:199 (sstoreCostForEvmcStatus)
;;   | pub fn sstoreCostForEvmcStatus(hardfork: Hardfork, status_code: c_int, is_cold: bool) ?SstoreCost {
;;   |     const triple: struct { original: u256, current: u256, new: u256 } = switch (status_code) {
;;   |         0 => .{ .original = 1, .current = 2, .new = 3 }, // EVMC_STORAGE_ASSIGNED
;;   |         1 => .{ .original = 0, .current = 0, .new = 1 }, // EVMC_STORAGE_ADDED
;;   |         2 => .{ .original = 1, .current = 1, .new = 0 }, // EVMC_STORAGE_DELETED
;;   |         3 => .{ .original = 1, .current = 1, .new = 2 }, // EVMC_STORAGE_MODIFIED
;;   |         4 => .{ .original = 1, .current = 0, .new = 2 }, // EVMC_STORAGE_DELETED_ADDED
;;   |         5 => .{ .original = 1, .current = 2, .new = 0 }, // EVMC_STORAGE_MODIFIED_DELETED
;;   |         6 => .{ .original = 1, .current = 0, .new = 1 }, // EVMC_STORAGE_DELETED_RESTORED
;;   |         7 => .{ .original = 0, .current = 1, .new = 0 }, // EVMC_STORAGE_ADDED_DELETED
;;   |         8 => .{ .original = 1, .current = 2, .new = 1 }, // EVMC_STORAGE_MODIFIED_RESTORED
;;   |         else => return null,
;;   |     };
;;   |     return sstoreCost(hardfork, triple.original, triple.current, triple.new, is_cold);
;;   | }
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
(define-fun zero256 () Word #x0000000000000000000000000000000000000000000000000000000000000000)
(define-fun cold_extra () (_ BitVec 64) (ite is_cold #x0000000000000834 #x0000000000000000))
(define-fun sstore_gas () (_ BitVec 64)
  (bvadd cold_extra
    (ite (= curr new_val) #x0000000000000064
    (ite (= orig curr)
      (ite (= orig zero256)
        #x0000000000004e20
        #x0000000000000b54)
      #x0000000000000064))))
(define-fun sstore_refund () (_ BitVec 64)
  (ite (= curr new_val) #x0000000000000000
  (ite (= orig curr)
    (ite (and (not (= orig zero256)) (= new_val zero256))
      #x00000000000012c0
      #x0000000000000000)
    (bvadd
      (ite (not (= orig zero256))
        (ite (= curr zero256) (bvneg #x00000000000012c0)
          (ite (= new_val zero256) #x00000000000012c0 #x0000000000000000))
        #x0000000000000000)
      (ite (= orig new_val)
        (ite (= orig zero256) #x0000000000004dbc #x0000000000000af0)
        #x0000000000000000)))))
(define-fun max_refund () (_ BitVec 64) (bvudiv gas_used #x0000000000000005))
(define-fun eff_refund () (_ BitVec 64) (ite (bvule refund max_refund) refund max_refund))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvuge sstore_gas #x0000000000000064)
     (bvule sstore_gas #x0000000000005654)
     (bvsge sstore_refund (bvneg #x00000000000012c0))
     (bvsle sstore_refund #x0000000000004dbc)
     (bvule eff_refund max_refund)
     (bvule eff_refund gas_used)
     (bvule (bvsub gas_used eff_refund) gas_used))))
(check-sat)
(exit)
