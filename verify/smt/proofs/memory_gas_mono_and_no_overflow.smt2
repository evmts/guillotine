;; ==========================================================================
;; Theorem : memory_gas_mono_and_no_overflow
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL words w1, w2 <= 524288 (memory_limit 0xFFFFFF = 16 MiB):
;;     (1) w1 * w1 < 2^64 and 3*w1 + floor(w1^2/512) < 2^64 (zero u64 wrap),
;;     (2) memoryGasCost(w1) <= 538443776,
;;     (3) memoryGasCost(524288) = 538443776 (the bound is tight),
;;     (4) w1 <= w2 implies memoryGasCost(w1) <= memoryGasCost(w2) (monotone).
;; Notes   :
;;   538443776 = 0x20180000 = 3*2^19 + 2^29. Formulated in QF_NIA (Z3 solves in <0.2s vs ~540s in 64-bit QF_BV).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/core/verified_ops.zig:193 (memoryGasCost)
;;   | pub inline fn memoryGasCost(words: u64) u64 {
;;   |     return (words * 3) + ((words * words) >> 9);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_NIA)

; Exact integer model of verified_ops.zig memoryGasCost(words) = 3*words + (words*words) >> 9
(declare-const w1 Int)
(declare-const w2 Int)
(define-fun memoryGasCost ((w Int)) Int (+ (* 3 w) (div (* w w) 512)))

;; ---- Hypotheses
; domain: 0 <= w1 <= 524288
(assert (and (<= 0 w1) (<= w1 524288)))
; domain: 0 <= w2 <= 524288
(assert (and (<= 0 w2) (<= w2 524288)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (< (* w1 w1) 18446744073709551616)
     (< (* 3 w1) 18446744073709551616)
     (<= (memoryGasCost w1) 538443776)
     (= (memoryGasCost 524288) 538443776)
     (=> (<= w1 w2) (<= (memoryGasCost w1) (memoryGasCost w2))))))
(check-sat)
(exit)
