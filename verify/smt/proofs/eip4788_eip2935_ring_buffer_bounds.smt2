;; ==========================================================================
;; Theorem : eip4788_eip2935_ring_buffer_bounds
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   1) EIP-4788 beacon_roots.computeSlots: timestamp_slot = timestamp % 8191 and
;;      root_slot = timestamp_slot + 8191 are strictly disjoint, satisfy timestamp_slot < 8191
;;      and 8191 <= root_slot < 16382, and never overflow u64.
;;   2) EIP-2935 historical_block_hashes.computeSlot: block_number % 8191 < 8191 and is
;;      strictly injective on any 8191-block window (0 < b2 - b1 < 8191 => slot(b1) != slot(b2)).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/eips_and_hardforks/beacon_roots.zig:82 (computeSlots)
;;   | pub fn computeSlots(timestamp: u64) struct { timestamp_slot: u64, root_slot: u64 }
;; --- src/eips_and_hardforks/historical_block_hashes.zig:78 (computeSlot)
;;   | pub fn computeSlot(block_number: u64) u64 {
;;   |     return block_number % HISTORY_SERVE_WINDOW;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_NIA)

(declare-const ts Int)
(declare-const b1 Int)
(declare-const b2 Int)
(define-fun H () Int 8191)
(define-fun ts_slot () Int (mod ts H))
(define-fun root_slot () Int (+ ts_slot H))
(define-fun s1 () Int (mod b1 H))
(define-fun s2 () Int (mod b2 H))

;; ---- Hypotheses
; ts, b1, b2 are u64
(assert (and (<= 0 ts) (<= ts 18446744073709551615) (<= 0 b1) (<= b1 18446744073709551615) (<= 0 b2) (<= b2 18446744073709551615)))
; b1 < b2 within one 8191-block window
(assert (and (< b1 b2) (< (- b2 b1) H)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (<= 0 ts_slot) (< ts_slot H)
     (<= H root_slot) (< root_slot 16382) (<= root_slot 18446744073709551615)
     (not (= ts_slot root_slot))
     (<= 0 s1) (< s1 H)
     (<= 0 s2) (< s2 H)
     (not (= s1 s2)))))
(check-sat)
(exit)
