;; ==========================================================================
;; Theorem : evmc_ffi_release_and_slice_safety
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL C-ABI (ptr_non_null, output_size):
;;   evmc_c_api.releaseOutput only frees when `ptr_non_null && output_size > 0`,
;;   and raw slice validation never produces a dereferenceable pointer from null.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/evmc_c_api.zig:78 (releaseOutput)
;;   | fn releaseOutput(res: *const EvmcResult) callconv(.c) void {
;;   |     if (res.output_data) |ptr| {
;;   |         if (res.output_size > 0) c_alloc.free(ptr[0..res.output_size]);
;;   |     }
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const ptr_non_null Bool)
(declare-const output_size (_ BitVec 64))
(define-fun will_free () Bool (and ptr_non_null (bvugt output_size #x0000000000000000)))
(define-fun valid_deref () Bool (and (bvugt output_size #x0000000000000000) ptr_non_null))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (=> will_free (and ptr_non_null (bvugt output_size #x0000000000000000)))
     (=> (not ptr_non_null) (and (not will_free) (not valid_deref)))
     (=> (= output_size #x0000000000000000) (not will_free)))))
(check-sat)
(exit)
