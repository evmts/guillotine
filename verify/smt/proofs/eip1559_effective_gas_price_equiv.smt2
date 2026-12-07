;; ==========================================================================
;; Theorem : eip1559_effective_gas_price_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit (base_fee, max_fee, max_priority_fee) with base_fee <= max_fee
;;   and max_priority_fee <= max_fee:
;;   Eips.effective_gas_price, tx_runner.computeEffectiveGasPrice, and saturating
;;   min(max_fee, base_fee +| max_priority_fee) agree bit-for-bit, and satisfy
;;   base_fee <= eff <= max_fee and eff - base_fee <= max_priority_fee.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/tx_runner.zig:194 (computeEffectiveGasPrice)
;;   | pub fn computeEffectiveGasPrice(tx: Transaction, base_fee: u256) TxError!u256 {
;;   |     const max_fee = tx.max_fee_per_gas orelse return tx.gas_price;
;;   |     if (tx.max_priority_fee_per_gas > max_fee) return error.PriorityFeeExceedsMaxFee;
;;   |     if (max_fee < base_fee) return error.MaxFeeBelowBaseFee;
;;   |     const cap = std.math.add(u256, base_fee, tx.max_priority_fee_per_gas) catch max_fee;
;;   |     return @min(max_fee, cap);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_NIA)

(declare-const base_fee Int)
(declare-const max_fee Int)
(declare-const max_prio Int)
(define-fun max256 () Int 115792089237316195423570985008687907853269984665640564039457584007913129639935)
(define-fun minI ((x Int) (y Int)) Int (ite (<= x y) x y))
; 1) Eips.effective_gas_price
(define-fun eff_eips () Int (+ base_fee (minI max_prio (- max_fee base_fee))))
; 2) tx_runner.computeEffectiveGasPrice (u256 checked add catching overflow -> max_fee)
(define-fun sum_bf_prio () Int (+ base_fee max_prio))
(define-fun cap_tx () Int (ite (> sum_bf_prio max256) max_fee sum_bf_prio))
(define-fun eff_tx () Int (minI max_fee cap_tx))
; 3) saturating add form (executor.Fee.effectiveGasPrice)
(define-fun sat_sum () Int (ite (> sum_bf_prio max256) max256 sum_bf_prio))
(define-fun eff_exec () Int (minI max_fee sat_sum))

;; ---- Hypotheses
; u256 bounds and base_fee <= max_fee, max_priority_fee <= max_fee
(assert (and (<= 0 base_fee) (<= base_fee max_fee) (<= 0 max_prio) (<= max_prio max_fee) (<= max_fee max256)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= eff_eips eff_tx)
     (= eff_tx eff_exec)
     (<= base_fee eff_tx)
     (<= eff_tx max_fee)
     (<= (- eff_tx base_fee) max_prio))))
(check-sat)
(exit)
