;; ==========================================================================
;; Theorem : eip150_all_but_one_64th_bounds
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL non-negative integers g1, g2: EIP-150 63/64th forwarding `g - floor(g / 64)`
;;   never underflows, is <= g, is strictly < g for g >= 64, and is monotone.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_NIA)

(declare-const g1 Int)
(declare-const g2 Int)
(define-fun f ((g Int)) Int (- g (div g 64)))

;; ---- Hypotheses
; g1 >= 0
(assert (>= g1 0))
; g2 >= 0
(assert (>= g2 0))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (>= (f g1) 0)
     (<= (f g1) g1)
     (=> (>= g1 64) (< (f g1) g1))
     (=> (<= g1 g2) (<= (f g1) (f g2))))))
(check-sat)
(exit)
