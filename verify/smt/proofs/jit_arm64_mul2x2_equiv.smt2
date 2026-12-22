;; ==========================================================================
;; Theorem : jit_arm64_mul2x2_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 128-bit unsigned integers `a = a0 + 2^64*a1` and `b = b0 + 2^64*b1`:
;;   the 15-instruction limb multiply chain in `src/jit/lower.zig:mul2x2Into` computes the
;;   EXACT 256-bit product `a * b` with zero carry loss across all four 64-bit limbs
;;   (and `o3 < 2^64`, so the final `adc` never overflows).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/lower.zig:197 (mul2x2Into)
;;   | pub fn mul2x2Into(vs: *VStack, out: Limbs, a: Limbs, b: Limbs) Error!void {
;;   |     const e = vs.e;
;;   |     try e.mul(out[0], a[0], b[0]);
;;   |     try e.umulh(out[1], a[0], b[0]);
;;   |     try e.mul(T.a, a[0], b[1]);
;;   |     try e.umulh(T.b, a[0], b[1]);
;;   |     try e.adds(out[1], out[1], T.a);
;;   |     try e.adc(out[2], T.b, zr);
;;   |     try e.mul(T.a, a[1], b[0]);
;;   |     try e.umulh(T.b, a[1], b[0]);
;;   |     try e.adds(out[1], out[1], T.a);
;;   |     try e.adcs(out[2], out[2], T.b);
;;   |     try e.adc(out[3], zr, zr);
;;   |     try e.mul(T.a, a[1], b[1]);
;;   |     try e.umulh(T.b, a[1], b[1]);
;;   |     try e.adds(out[2], out[2], T.a);
;;   |     try e.adc(out[3], out[3], T.b);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_NIA)

(set-option :smt.arith.solver 2)
(declare-const a0 Int)
(declare-const a1 Int)
(declare-const b0 Int)
(declare-const b1 Int)
(define-fun B () Int 18446744073709551616)
(define-fun p00 () Int (* a0 b0))
(define-fun p01 () Int (* a0 b1))
(define-fun p10 () Int (* a1 b0))
(define-fun p11 () Int (* a1 b1))
(define-fun o0 () Int (mod p00 B))
; step 1: adds o1_1, hi(p00), lo(p01); adc o2_1, hi(p01), 0
(define-fun s1 () Int (+ (div p00 B) (mod p01 B)))
(define-fun o1_1 () Int (mod s1 B))
(define-fun c1 () Int (div s1 B))
(define-fun o2_1 () Int (+ (div p01 B) c1))
; step 2: adds o1, o1_1, lo(p10); adcs o2_2, o2_1, hi(p10); adc o3_1, 0, 0
(define-fun s2a () Int (+ o1_1 (mod p10 B)))
(define-fun o1 () Int (mod s2a B))
(define-fun c2a () Int (div s2a B))
(define-fun s2b () Int (+ (+ o2_1 (div p10 B)) c2a))
(define-fun o2_2 () Int (mod s2b B))
(define-fun o3_1 () Int (div s2b B))
; step 3: adds o2, o2_2, lo(p11); adc o3, o3_1, hi(p11)
(define-fun s3a () Int (+ o2_2 (mod p11 B)))
(define-fun o2 () Int (mod s3a B))
(define-fun c3a () Int (div s3a B))
(define-fun o3 () Int (+ (+ o3_1 (div p11 B)) c3a))
(define-fun out_val () Int (+ o0 (* B (+ o1 (* B (+ o2 (* B o3)))))))
(define-fun ref_val () Int (* (+ a0 (* B a1)) (+ b0 (* B b1))))

;; ---- Hypotheses
; a0, a1, b0, b1 are u64
(assert (and (<= 0 a0) (< a0 18446744073709551616) (<= 0 a1) (< a1 18446744073709551616) (<= 0 b0) (< b0 18446744073709551616) (<= 0 b1) (< b1 18446744073709551616)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (< o2_1 B) (< o3 B) (= out_val ref_val))))
(check-sat)
(exit)
