;; ==========================================================================
;; Theorem : bn254_fp_reduce_small_multiple_exact
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL `wide < 10 * FP_MOD` in `lib/voltaire/src/crypto/bn254/FpMont.zig:reduceSmallMultiple`:
;;   1) `top = floor(wide / 2^252)` satisfies `0 <= top <= 30 < 31` (table index strictly in bounds);
;;   2) `multiple = floor(top * 2^252 / FP_MOD) * FP_MOD` satisfies `0 <= wide - multiple < 2 * FP_MOD < 2^256`,
;;      so `partial = (wide mod 2^256 - multiple mod 2^256) mod 2^256` equals exact `wide - multiple`;
;;   3) one conditional subtraction `if partial >= FP_MOD then partial - FP_MOD else partial`
;;      yields exact `wide mod FP_MOD` in `[0, FP_MOD)`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- lib/voltaire/src/crypto/bn254/FpMont.zig:134 (reduceSmallMultiple)
;;   | pub fn reduceSmallMultiple(wide: u320) FpMont {
;;   |     const top: usize = @as(u8, @truncate(wide >> 252));
;;   |     const partial = @as(u256, @truncate(wide)) -% SMALL_MULTIPLE_TABLE[@min(top, SMALL_MULTIPLE_TABLE.len - 1)];
;;   |     const reduced = @subWithOverflow(partial, FP_MOD);
;;   |     return FpMont{ .value = if (reduced[1] == 0) reduced[0] else partial };
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_NIA)

(declare-const wide Int)
(define-fun BN_P () Int 21888242871839275222246405745257275088696311157297823662689037894645226208583)
(define-fun B252 () Int 7237005577332262213973186563042994240829374041602535252466099000494570602496)
(define-fun B256 () Int 115792089237316195423570985008687907853269984665640564039457584007913129639936)
(define-fun top () Int (div wide B252))
(define-fun q () Int (div (* top B252) BN_P))
(define-fun mult () Int (* q BN_P))
(define-fun diff () Int (- wide mult))
(define-fun partial () Int (mod (- (mod wide B256) (mod mult B256)) B256))
(define-fun res () Int (ite (>= partial BN_P) (- partial BN_P) partial))

;; ---- Hypotheses
; wide is a non-negative integer < 10 * FP_MOD
(assert (and (<= 0 wide) (< wide (* 10 BN_P))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (<= 0 top)
     (< top 31)
     (<= 0 diff)
     (< diff (* 2 BN_P))
     (< diff B256)
     (= partial diff)
     (<= 0 res)
     (< res BN_P)
     (= res (mod wide BN_P)))))
(check-sat)
(exit)
