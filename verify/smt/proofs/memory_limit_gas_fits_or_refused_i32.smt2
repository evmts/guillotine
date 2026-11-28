;; ==========================================================================
;; Theorem : memory_limit_gas_fits_or_refused_i32
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For GasType = i32 and ALL u64 costs, in particular memoryExpansionGas(memory_limit)
;;   of every memory limit, with fits = memoryLimitGasFits and refused = memoryLimitGasIsRefused:
;;     (1) refused = not fits: exactly one holds, so FrameConfig.validate, which rejects a
;;         configuration only when neither holds, rejects none for the width of its gas type,
;;     (2) when the cost does not fit, chargeGasChecked refuses it for EVERY gas_remaining, not
;;         only for maxInt(i32): the frame halts out of gas before memory reaches the limit,
;;     (3) when the cost fits and a frame pays it, the narrowing to i32 is lossless and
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
(declare-const gas (_ BitVec 32))
; verified_ops.zig chargeGasChecked(i32, gas, cost): null unless gas >= 0 and cost <= gas
(define-fun chargeSome32 ((gas (_ BitVec 32)) (cost (_ BitVec 64))) Bool
  (and (not (bvslt gas #x00000000))
       (not (bvugt cost ((_ zero_extend 32) gas)))))
; the narrowing `@as(i32, @intCast(cost))` keeps the low 32 bits
(define-fun chargeNarrow32 ((cost (_ BitVec 64))) (_ BitVec 32) ((_ extract 31 0) cost))
(define-fun chargeValue32 ((gas (_ BitVec 32)) (cost (_ BitVec 64))) (_ BitVec 32)
  (bvsub gas (chargeNarrow32 cost)))
; frame_config.zig memoryLimitGasFits: cost <= maxInt(i32)
(define-fun fits () Bool (bvule cost #x000000007fffffff))
; frame_config.zig memoryLimitGasIsRefused: chargeGasChecked(Gas, maxInt(Gas), cost) == null
(define-fun refused () Bool (not (chargeSome32 #x7fffffff cost)))
(define-fun gasInt () (_ BitVec 128) ((_ sign_extend 96) gas))
(define-fun costInt () (_ BitVec 128) ((_ zero_extend 64) cost))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (let ((some (chargeSome32 gas cost)) (value (chargeValue32 gas cost)))
  (and (= refused (not fits))
       (=> (not fits) (not some))
       (=> (and fits some)
           (and (= ((_ sign_extend 96) (chargeNarrow32 cost)) costInt)
                (= ((_ sign_extend 96) value) (bvsub gasInt costInt))
                (bvsge value #x00000000)
                (bvsle value gas)))))))
(check-sat)
(exit)
