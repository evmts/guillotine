; 05242833. Restrict validateTxEnvelope to an ordinary type-0 transfer
; without access lists, authorizations or blobs. A non-null fee cap
; invalidates that envelope, even at zero. computeEffectiveGasPrice
; uses gas_price directly on the null-cap path. The adapter tests check
; actual execution. These laws model fee fields and arithmetic only.
(set-logic QF_LIA)
(declare-const price Int)
(declare-const base Int)
(declare-const value Int)
(define-fun admitted ((hasCap Bool)) Bool (and (not hasCap) (>= price base)))
(assert (and (>= price base) (>= base 0) (>= value 0)))
(push)
(assert (or (admitted true) (not (admitted false))))
(check-sat)
(pop)
; Exact funding for a plain 21,000 gas transfer covers both fee parts.
(define-fun funding () Int (+ value (* 21000 price)))
(define-fun burn () Int (* 21000 base))
(define-fun tip () Int (* 21000 (- price base)))
(push)
(assert (or (< tip 0) (< burn 0) (distinct (- funding burn tip) value)))
(check-sat)
(pop)
; Every generated price below 2^240 fits together with value = 100.
(assert (< price 1766847064778384329583297500742918515827483896875618958121606201292619776))
(assert (= value 100))
(assert (>= funding 115792089237316195423570985008687907853269984665640564039457584007913129639936))
(check-sat)
