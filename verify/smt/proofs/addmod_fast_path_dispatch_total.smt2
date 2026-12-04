;; ==========================================================================
;; Theorem : addmod_fast_path_dispatch_total
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u256 a, b, modulus, including modulus = 0, modulus = 1,
;;   modulus = 2^256 - 1 and sums a + b >= 2^256: wide_arith.addmod, which the ADDMOD
;;   handler runs, returns
;;     0                       if modulus = 0,
;;     (a + b) mod modulus     otherwise (exact integer sum, Euclidean remainder),
;;   GIVEN that its general path (Knuth algorithm D over the five-limb sum) returns that
;;   same value. The theorem is about the dispatch: the compare-subtract path is taken
;;   only where it is exact, and never for modulus = 0.
;; Notes   :
;;   The general path is not modeled here; `wide_arith.zig` tests it against 512-bit
;;   arithmetic, and the opcode, state and fuzz suites against the reference interpreter.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/core/verified_ops.zig:651 (addmodReduced)
;;   | pub inline fn addmodReduced(a: u256, b: u256, modulus: u256) u256 {
;;   |     const sum = @addWithOverflow(a, b);
;;   |     const difference = @subWithOverflow(sum[0], modulus);
;;   |     return if (sum[1] != 0 or difference[1] == 0) difference[0] else sum[0];
;;   | }
;; --- src/core/verified_ops.zig:638 (addmodOperandsReduced)
;;   | pub inline fn addmodOperandsReduced(a: u256, b: u256, modulus: u256) bool {
;;   |     return a < modulus and b < modulus;
;;   | }
;; --- src/core/verified_ops.zig:630 (addmodRef)
;;   | pub inline fn addmodRef(a: u256, b: u256, modulus: u256) u256 {
;;   |     if (modulus == 0) return 0;
;;   |     const sum = @as(u512, a) + @as(u512, b);
;;   |     return @intCast(sum % modulus);
;;   | }
;; --- src/core/wide_arith.zig:290 (addmod)
;;   | pub inline fn addmod(a: u256, b: u256, modulus: u256) u256 {
;;   |     if (verified_ops.addmodOperandsReduced(a, b, modulus)) return verified_ops.addmodReduced(a, b, modulus);
;;   |     const sum = @addWithOverflow(a, b);
;;   |     const low = toLimbs(sum[0]);
;;   |     const numerator = [5]u64{ low[0], low[1], low[2], low[3], sum[1] };
;;   |     var q: [5]u64 = undefined;
;;   |     return fromLimbs(W.divRemOpts(5, 4, false, true, numerator, toLimbs(modulus), &q));
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_NIA)

(declare-const a Int)
(declare-const b Int)
(declare-const m Int)
; sum = @addWithOverflow(a, b)
(define-fun carry () Bool (>= (+ a b) 115792089237316195423570985008687907853269984665640564039457584007913129639936))
(define-fun sumLow () Int (ite carry (- (+ a b) 115792089237316195423570985008687907853269984665640564039457584007913129639936) (+ a b)))
; difference = @subWithOverflow(sum[0], modulus)
(define-fun borrow () Bool (< sumLow m))
(define-fun difference () Int (ite borrow (+ (- sumLow m) 115792089237316195423570985008687907853269984665640564039457584007913129639936) (- sumLow m)))
; verified_ops.zig addmodReduced
(define-fun addmodReduced () Int (ite (or carry (not borrow)) difference sumLow))
; verified_ops.zig addmodOperandsReduced
(define-fun operandsReduced () Bool (and (< a m) (< b m)))
; The ADDMOD specification (addmodRef): 0 for a zero modulus, else the remainder r_ref.
(declare-const q_ref Int)
(declare-const r_ref Int)
(define-fun spec () Int (ite (= m 0) 0 r_ref))
; wide_arith.zig addmod: if (addmodOperandsReduced) return addmodReduced; else the
; general path, whose result is ASSUMED equal to the specification.
(define-fun addmod () Int (ite operandsReduced addmodReduced spec))

;; ---- Hypotheses
; a, b, modulus are u256
(assert (and (<= 0 a) (< a 115792089237316195423570985008687907853269984665640564039457584007913129639936) (<= 0 b) (< b 115792089237316195423570985008687907853269984665640564039457584007913129639936) (<= 0 m) (< m 115792089237316195423570985008687907853269984665640564039457584007913129639936)))
; r_ref = (a + b) % m when m > 0
(assert (=> (> m 0) (and (= (+ a b) (+ (* q_ref m) r_ref)) (<= 0 r_ref) (< r_ref m) (<= 0 q_ref))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= addmod spec)
     (=> (= m 0) (= addmod 0))
     (=> (= m 1) (= addmod 0))
     (=> operandsReduced (> m 0))
     (<= 0 addmod)
     (< addmod 115792089237316195423570985008687907853269984665640564039457584007913129639936))))
(check-sat)
(exit)
