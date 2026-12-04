;; ==========================================================================
;; Theorem : eip150_all_but_one_64th_bounds  [VACUITY CHECK]
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL non-negative integers g1, g2: EIP-150 63/64th forwarding `g - floor(g / 64)`
;;   never underflows, is <= g, is strictly < g for g >= 64, and is monotone.
;; This file asserts ONLY the hypotheses. Expected `sat`: the hypotheses
;; are consistent, so the companion `unsat` proof is not vacuous.
;; Modeled Zig source:
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status sat)
(set-logic QF_NIA)

(declare-const g1 Int)
(declare-const g2 Int)
(define-fun f ((g Int)) Int (- g (div g 64)))

;; ---- Hypotheses
; g1 >= 0
(assert (>= g1 0))
; g2 >= 0
(assert (>= g2 0))

(check-sat)
(exit)
