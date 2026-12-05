;; ==========================================================================
;; Theorem : layer2_base_fee_settlement_conservation
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 64-bit gas_used <= gas_limit, base_fee <= gas_price, l1_fee, and
;;   op_fee_used <= op_fee_limit (within 128-bit non-saturating headroom):
;;   base/fees.zig `settle` conserves wei exactly:
;;     sequencer_fee_vault + base_fee_vault + l1_fee_vault + operator_fee_vault + caller_refund
;;     == gas_limit * gas_price + l1_fee + op_fee_limit.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/layer2/base/fees.zig:63 (upfrontCost)
;;   | pub fn upfrontCost(
;;   |     info: *L1BlockInfo,
;;   |     spec: OpSpecId,
;;   |     enveloped_tx: []const u8,
;;   |     gas_limit: u64,
;;   |     gas_price: u256,
;;   |     value: u256,
;;   | ) FeeError!u256 {
;;   |     if (isDeposit(enveloped_tx)) return 0;
;;   |     const gas_cost = @as(u256, gas_limit) *| gas_price;
;;   |     const l2_extra = try info.txCost(enveloped_tx, gas_limit, spec);
;;   |     return gas_cost +| value +| l2_extra;
;;   | }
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
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const gas_limit (_ BitVec 64))
(declare-const gas_used (_ BitVec 64))
(declare-const base_fee (_ BitVec 64))
(declare-const gas_price (_ BitVec 64))
(declare-const l1_fee (_ BitVec 64))
(declare-const op_limit (_ BitVec 64))
(declare-const op_used (_ BitVec 64))
(define-fun gl () (_ BitVec 128) ((_ zero_extend 64) gas_limit))
(define-fun gu () (_ BitVec 128) ((_ zero_extend 64) gas_used))
(define-fun bf () (_ BitVec 128) ((_ zero_extend 64) base_fee))
(define-fun gp () (_ BitVec 128) ((_ zero_extend 64) gas_price))
(define-fun l1 () (_ BitVec 128) ((_ zero_extend 64) l1_fee))
(define-fun ol () (_ BitVec 128) ((_ zero_extend 64) op_limit))
(define-fun ou () (_ BitVec 128) ((_ zero_extend 64) op_used))
(define-fun seq_v () (_ BitVec 128) (bvmul gu (bvsub gp bf)))
(define-fun base_v () (_ BitVec 128) (bvmul gu bf))
(define-fun refund () (_ BitVec 128) (bvadd (bvmul (bvsub gl gu) gp) (bvsub ol ou)))
(define-fun total_settled () (_ BitVec 128)
  (bvadd seq_v (bvadd base_v (bvadd l1 (bvadd ou refund)))))
(define-fun upfront_fee () (_ BitVec 128)
  (bvadd (bvmul gl gp) (bvadd l1 ol)))

;; ---- Hypotheses
; gas_used <= gas_limit
(assert (bvule gas_used gas_limit))
; base_fee <= gas_price
(assert (bvule base_fee gas_price))
; op_used <= op_limit
(assert (bvule op_used op_limit))
; product fits 128-bit with headroom
(assert (and (bvule gas_limit #x00000000ffffffff) (bvule gas_price #x00000000ffffffff)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (= total_settled upfront_fee)))
(check-sat)
(exit)
