;; ==========================================================================
;; Theorem : op_eip1559_next_base_fee_bounds
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 metered, target > 0, denominator > 0, u256 parent_base_fee, u64 min_base_fee,
;;   and ANY unsigned u512 delta:
;;   1) metered == target => calcInner == parent_base_fee;
;;   2) metered > target (and no u256 overflow) => calcInner >= parent_base_fee + 1;
;;   3) metered < target => calcInner <= parent_base_fee and never underflows;
;;   4) On Jovian with min_base_fee, nextBaseFee == max(calcInner, min_base_fee) >= min_base_fee.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/layer2/optimism/eip1559.zig:133 (nextBaseFee)
;;   | pub fn nextBaseFee(constants: Constants, parent_spec: OpSpecId, child_spec: OpSpecId, parent: Parent) Error!u256 {
;;   |     var elasticity = constants.elasticity;
;;   |     var denominator = constants.denominatorFor(child_spec);
;;   |     var min_base_fee: ?u64 = null;
;;   |     // The parent's own extraData only carries parameters from Holocene; before that
;;   |     // it is not consulted (op-geth `DecodeOptimismExtraData` returns zeros).
;;   |     if (parent_spec.isAtLeast(.HOLOCENE)) {
;;   |         const params = (try decodeExtraData(parent_spec, parent.extra_data)).?;
;;   |         elasticity = params.elasticity;
;;   |         denominator = params.denominator;
;;   |         min_base_fee = params.min_base_fee;
;;   |     }
;;   |     if (elasticity == 0) return error.ZeroElasticity;
;;   |     if (denominator == 0) return error.ZeroDenominator;
;;   |     var metered = parent.gas_used;
;;   |     if (parent_spec.isAtLeast(.JOVIAN)) {
;;   |         metered = @max(metered, parent.blob_gas_used orelse return error.MissingBlobGasUsed);
;;   |     }
;;   |     const base_fee = try calcInner(parent, elasticity, denominator, metered);
;;   |     if (min_base_fee) |min| return @max(base_fee, min);
;;   |     return base_fee;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_UFBV)
(define-sort Word () (_ BitVec 256))

(declare-fun delta512 ((_ BitVec 64) Word (_ BitVec 64) (_ BitVec 64)) (_ BitVec 512))
(declare-const metered (_ BitVec 64))
(declare-const target (_ BitVec 64))
(declare-const denom (_ BitVec 64))
(declare-const parent_bf Word)
(declare-const min_bf (_ BitVec 64))
(define-fun bf512 () (_ BitVec 512) ((_ zero_extend 256) parent_bf))
(define-fun max256_512 () (_ BitVec 512) ((_ zero_extend 256) #xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff))
(define-fun one512 () (_ BitVec 512) ((_ zero_extend 256) #x0000000000000000000000000000000000000000000000000000000000000001))
(define-fun d_inc () (_ BitVec 512) (delta512 (bvsub metered target) parent_bf target denom))
(define-fun d_dec () (_ BitVec 512) (delta512 (bvsub target metered) parent_bf target denom))
(define-fun inc512 () (_ BitVec 512) (ite (bvuge d_inc one512) d_inc one512))
(define-fun next_inc512 () (_ BitVec 512) (bvadd bf512 inc512))
(define-fun no_ovf () Bool (bvule next_inc512 max256_512))
(define-fun calc_inner () Word
  (ite (= metered target) parent_bf
  (ite (bvugt metered target) ((_ extract 255 0) next_inc512)
  (ite (bvuge d_dec bf512) #x0000000000000000000000000000000000000000000000000000000000000000
    (bvsub parent_bf ((_ extract 255 0) d_dec))))))
(define-fun min_bf256 () Word ((_ zero_extend 192) min_bf))
(define-fun next_jovian () Word (ite (bvuge calc_inner min_bf256) calc_inner min_bf256))

;; ---- Hypotheses
; target > 0 and denom > 0
(assert (and (bvugt target #x0000000000000000) (bvugt denom #x0000000000000000)))
; no u256 overflow when metered > target
(assert (=> (bvugt metered target) (and (bvuge next_inc512 bf512) no_ovf)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (=> (= metered target) (= calc_inner parent_bf))
     (=> (bvugt metered target)
         (and (bvult parent_bf #xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff)
              (bvuge calc_inner (bvadd parent_bf #x0000000000000000000000000000000000000000000000000000000000000001))))
     (=> (bvult metered target) (bvule calc_inner parent_bf))
     (bvuge next_jovian min_bf256))))
(check-sat)
(exit)
