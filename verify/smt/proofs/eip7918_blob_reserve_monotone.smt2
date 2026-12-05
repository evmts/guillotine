;; ==========================================================================
;; Theorem : eip7918_blob_reserve_monotone
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 parent_excess, ALL blob schedules 1 <= target_blobs < max_blobs <= max_u64,
;;   and ALL parent_used <= max_blobs * 131072 with parent_excess + parent_used >= target_blobs * 131072:
;;   EIP-7918's reserve branch `parent_excess + (parent_used * (max - target)) / max`
;;   produces next_excess >= classic `parent_excess + parent_used - target_blob_gas`
;;   (both clamped to maxInt(u64)).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/eips_and_hardforks/eips.zig:800 (excess_blob_gas)
;;   |     pub fn excess_blob_gas(self: Self, parent_excess: u64, parent_blob_gas_used: u64, parent_base_fee_per_gas: u256) u64 {
;;   |         const schedule = self.blob_schedule() orelse return 0;
;;   |         const target_blob_gas_value: u128 = schedule.target_blob_gas();
;;   |         const parent_total = @as(u128, parent_excess) + parent_blob_gas_used;
;;   |         if (parent_total < target_blob_gas_value) return 0;
;;   | 
;;   |         if (self.is_eip_active(7918)) {
;;   |             const parent_blob_base_fee = primitives.Blob.calculateBlobGasPriceWithFractionU256(
;;   |                 parent_excess,
;;   |                 schedule.base_fee_update_fraction,
;;   |             );
;;   |             const execution_cost = std.math.mulWide(u256, BLOB_BASE_COST, parent_base_fee_per_gas);
;;   |             const blob_cost = std.math.mulWide(u256, GAS_PER_BLOB, parent_blob_base_fee);
;;   |             if (execution_cost > blob_cost) {
;;   |                 const growth = @as(u128, parent_blob_gas_used) * (schedule.max - schedule.target) / schedule.max;
;;   |                 return std.math.cast(u64, @as(u128, parent_excess) + growth) orelse std.math.maxInt(u64);
;;   |             }
;;   |         }
;;   | 
;;   |         return std.math.cast(u64, parent_total - target_blob_gas_value) orelse std.math.maxInt(u64);
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_NIA)

(declare-const parent_excess Int)
(declare-const parent_used Int)
(declare-const target_blobs Int)
(declare-const max_blobs Int)
(define-fun GAS_PER_BLOB () Int 131072)
(define-fun target_gas () Int (* target_blobs GAS_PER_BLOB))
(define-fun max_gas () Int (* max_blobs GAS_PER_BLOB))
(define-fun clamp64 ((v Int)) Int (ite (> v 18446744073709551615) 18446744073709551615 v))
(define-fun classic () Int (clamp64 (- (+ parent_excess parent_used) target_gas)))
(define-fun growth () Int (div (* parent_used (- max_blobs target_blobs)) max_blobs))
(define-fun reserve () Int (clamp64 (+ parent_excess growth)))

;; ---- Hypotheses
; u64 bounds and 1 <= target_blobs < max_blobs
(assert (and (<= 0 parent_excess) (<= parent_excess 18446744073709551615) (<= 0 parent_used) (<= parent_used 18446744073709551615) (<= 1 target_blobs) (< target_blobs max_blobs) (<= max_blobs 18446744073709551615)))
; parent_used <= max_blob_gas
(assert (<= parent_used max_gas))
; parent_excess + parent_used >= target_blob_gas
(assert (>= (+ parent_excess parent_used) target_gas))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (>= reserve classic)))
(check-sat)
(exit)
