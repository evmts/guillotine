;; ==========================================================================
;; Theorem : memory_limit_gas_fits_or_refused_i64
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For GasType = i64 and ALL u64 costs, in particular memoryExpansionGas(memory_limit)
;;   of every memory limit, with fits = memoryLimitGasFits and refused = memoryLimitGasIsRefused:
;;     (1) refused = not fits: exactly one holds, so FrameConfig.validate, which rejects a
;;         configuration only when neither holds, rejects none for the width of its gas type,
;;     (2) when the cost does not fit, chargeGasChecked refuses it for EVERY gas_remaining, not
;;         only for maxInt(i64): the frame halts out of gas before memory reaches the limit,
;;     (3) when the cost fits and a frame pays it, the narrowing to i64 is lossless and
;;         the gas left is exactly gas_remaining - cost, in [0, gas_remaining].
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/frame/frame_config.zig:211 (memoryLimitGasFits)
;;   |     pub fn memoryLimitGasFits(comptime Gas: type, memory_limit: u64) bool {
;;   |         return memoryExpansionGas(memory_limit) <= std.math.maxInt(Gas);
;;   |     }
;; --- src/frame/frame_config.zig:218 (memoryLimitGasIsRefused)
;;   |     pub fn memoryLimitGasIsRefused(comptime Gas: type, memory_limit: u64) bool {
;;   |         const cost = memoryExpansionGas(memory_limit);
;;   |         return verified_ops.chargeGasChecked(Gas, std.math.maxInt(Gas), cost) == null;
;;   |     }
;; --- src/core/verified_ops.zig:414 (chargeGasChecked)
;;   | pub inline fn chargeGasChecked(comptime GasType: type, gas_remaining: GasType, cost: u64) ?GasType {
;;   |     if (gas_remaining < 0) return null;
;;   |     const available: u64 = @intCast(gas_remaining);
;;   |     if (cost > available) return null;
;;   |     return gas_remaining - @as(GasType, @intCast(cost));
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const cost (_ BitVec 64))
(declare-const gas (_ BitVec 64))
; verified_ops.zig chargeGasChecked(i64, gas, cost): null unless gas >= 0 and cost <= gas
(define-fun chargeSome64 ((gas (_ BitVec 64)) (cost (_ BitVec 64))) Bool
  (and (not (bvslt gas #x0000000000000000))
       (not (bvugt cost gas))))
; the narrowing `@as(i64, @intCast(cost))` keeps the low 64 bits
(define-fun chargeNarrow64 ((cost (_ BitVec 64))) (_ BitVec 64) cost)
(define-fun chargeValue64 ((gas (_ BitVec 64)) (cost (_ BitVec 64))) (_ BitVec 64)
  (bvsub gas (chargeNarrow64 cost)))
; frame_config.zig memoryLimitGasFits: cost <= maxInt(i64)
(define-fun fits () Bool (bvule cost #x7fffffffffffffff))
; frame_config.zig memoryLimitGasIsRefused: chargeGasChecked(Gas, maxInt(Gas), cost) == null
(define-fun refused () Bool (not (chargeSome64 #x7fffffffffffffff cost)))
(define-fun gasInt () (_ BitVec 128) ((_ sign_extend 64) gas))
(define-fun costInt () (_ BitVec 128) ((_ zero_extend 64) cost))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (let ((some (chargeSome64 gas cost)) (value (chargeValue64 gas cost)))
  (and (= refused (not fits))
       (=> (not fits) (not some))
       (=> (and fits some)
           (and (= ((_ sign_extend 64) (chargeNarrow64 cost)) costInt)
                (= ((_ sign_extend 64) value) (bvsub gasInt costInt))
                (bvsge value #x0000000000000000)
                (bvsle value gas)))))))
(check-sat)
(exit)
