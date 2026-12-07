;; ==========================================================================
;; Theorem : op_base_fee_wei_conservation
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 gas_used <= gas_limit, u32 op_scalar, u64 op_const, Isthmus/Jovian spec,
;;   and non-saturating u256 (base_fee <= gas_price, l1_fee, value):
;;   1) operatorFee(gas_limit) >= operatorFee(gas_used);
;;   2) operatorFee(gas_limit) < 2^103 (fits in u128/u256 without saturation);
;;   3) upfrontCost == sequencer_vault + base_vault + l1_vault + operator_vault + caller_refund + value.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/layer2/base/fees.zig:78 (settle)
;;   | pub fn settle(
;;   |     info: *L1BlockInfo,
;;   |     spec: OpSpecId,
;;   |     enveloped_tx: []const u8,
;;   |     gas_limit: u64,
;;   |     gas_used: u64,
;;   |     base_fee: u256,
;;   |     gas_price: u256,
;;   | ) FeeError!Settlement {
;;   |     if (isDeposit(enveloped_tx)) return Settlement.ZERO;
;;   |     if (gas_used > gas_limit) return error.GasUsedExceedsGasLimit;
;;   |     if (gas_price < base_fee) return error.GasPriceBelowBaseFee;
;;   | 
;;   |     const used = @as(u256, gas_used);
;;   |     return .{
;;   |         .sequencer_fee_vault = used *| (gas_price - base_fee),
;;   |         .base_fee_vault = used *| base_fee,
;;   |         .l1_fee_vault = info.calculateTxL1Cost(enveloped_tx, spec),
;;   |         .operator_fee_vault = try info.operatorFee(enveloped_tx, gas_used, spec),
;;   |         .caller_refund = (@as(u256, gas_limit - gas_used) *| gas_price) +|
;;   |             try info.operatorFeeRefund(gas_limit, gas_used, spec),
;;   |     };
;;   | }
;; --- src/layer2/optimism/l1_block_info.zig:209 (operatorFeeRefund)
;;   |     pub fn operatorFeeRefund(
;;   |         self: L1BlockInfo,
;;   |         gas_limit: u64,
;;   |         gas_used: u64,
;;   |         spec_id: OpSpecId,
;;   |     ) OperatorFeeError!u256 {
;;   |         if (spec_id.isBefore(.ISTHMUS)) return 0;
;;   |         const charged = try self.operatorFeeInner(gas_limit, spec_id);
;;   |         const used = try self.operatorFeeInner(gas_used, spec_id);
;;   |         return charged -| used;
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_NIA)

(declare-const gas_limit Int)
(declare-const gas_used Int)
(declare-const op_scalar Int)
(declare-const op_const Int)
(declare-const is_jovian Bool)
(declare-const base_fee Int)
(declare-const gas_price Int)
(declare-const l1_fee Int)
(declare-const val Int)
(define-fun opFee ((g Int)) Int
  (+ (ite is_jovian
       (* (* g op_scalar) 100)
       (div (* g op_scalar) 1000000))
     op_const))
(define-fun op_limit () Int (opFee gas_limit))
(define-fun op_used () Int (opFee gas_used))
(define-fun op_refund () Int (- op_limit op_used))
(define-fun upfront () Int (+ (+ (* gas_limit gas_price) val) (+ l1_fee op_limit)))
(define-fun seq_vault () Int (* gas_used (- gas_price base_fee)))
(define-fun base_vault () Int (* gas_used base_fee))
(define-fun caller_ref () Int (+ (* (- gas_limit gas_used) gas_price) op_refund))
(define-fun settled_plus_val () Int
  (+ (+ (+ seq_vault base_vault) (+ l1_fee op_used)) (+ caller_ref val)))

;; ---- Hypotheses
; u64 gas_used <= gas_limit
(assert (and (<= 0 gas_used) (<= gas_used gas_limit) (<= gas_limit 18446744073709551615)))
; u32 op_scalar and u64 op_const
(assert (and (<= 0 op_scalar) (<= op_scalar 4294967295) (<= 0 op_const) (<= op_const 18446744073709551615)))
; 0 <= base_fee <= gas_price and non-negative l1_fee, val
(assert (and (<= 0 base_fee) (<= base_fee gas_price) (<= 0 l1_fee) (<= 0 val)))
; upfront fits in u256 (no saturation)
(assert (<= upfront 115792089237316195423570985008687907853269984665640564039457584007913129639935))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (>= op_limit op_used)
     (< op_limit 10141204801825835211973625643008)
     (= upfront settled_plus_val))))
(check-sat)
(exit)
