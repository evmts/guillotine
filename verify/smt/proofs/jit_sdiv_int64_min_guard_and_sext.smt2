;; ==========================================================================
;; Theorem : jit_sdiv_int64_min_guard_and_sext
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit (a, b):
;;   1) AArch64 `subs(0, a0)` sets signed overflow flag V iff a0 == INT64_MIN (0x8000...0000);
;;   2) fast_paths.checkSigned64(x) passes iff x == sext_256(x[63:0]);
;;   3) under checkSigned64(a), checkSigned64(b), b != 0, and !(a == INT64_MIN && b == -1),
;;      sext_256(sdiv64(a0, b0)) == sdiv256(a, b) for any unsigned division satisfying
;;      udiv(x, 1) == x and (y >= 2 => udiv(x, y) <= x >> 1).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/fast_paths.zig:770 (checkSigned64)
;;   | fn checkSigned64(cg: *Codegen, val: VVal, limbs: Limbs, slow: Label) Error!bool {
;;   |     if (val == .const_u256) return checkConst(val.const_u256);
;;   |     const e = &cg.e;
;;   |     try e.asrImm(T.a, limbs[0], 63);
;;   |     try e.cmp(limbs[1], T.a);
;;   |     try e.ccmp(limbs[2], T.a, 0, .eq);
;;   |     try e.ccmp(limbs[3], T.a, 0, .eq);
;;   |     try cg.bcond(.ne, slow);
;;   |     return true;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_UFBV)
(define-sort Word () (_ BitVec 256))

(declare-fun udiv64 ((_ BitVec 64) (_ BitVec 64)) (_ BitVec 64))
(declare-const a Word)
(declare-const b Word)
(define-fun a0 () (_ BitVec 64) ((_ extract 63 0) a))
(define-fun b0 () (_ BitVec 64) ((_ extract 63 0) b))
; ARM64 subs(0, a0) sets V iff sign(0) != sign(a0) && sign(0 - a0) != sign(0)
(define-fun neg_a0 () (_ BitVec 64) (bvneg a0))
(define-fun v_flag () Bool
  (and (= ((_ extract 63 63) a0) #b1)
       (= ((_ extract 63 63) neg_a0) #b1)))
; fast_paths.zig checkSigned64: asr(x0, 63) == x1 == x2 == x3
(define-fun checkSigned64 ((x Word)) Bool
  (let ((s (bvashr ((_ extract 63 0) x) #x000000000000003f)))
    (and (= ((_ extract 127 64) x) s)
         (= ((_ extract 191 128) x) s)
         (= ((_ extract 255 192) x) s))))
(define-fun abs64 ((x (_ BitVec 64))) (_ BitVec 64)
  (ite (bvslt x #x0000000000000000) (bvneg x) x))
(define-fun abs256 ((x Word)) Word
  (ite (bvslt x #x0000000000000000000000000000000000000000000000000000000000000000) (bvneg x) x))
(define-fun ua () (_ BitVec 64) (abs64 a0))
(define-fun ub () (_ BitVec 64) (abs64 b0))
(define-fun q_mag () (_ BitVec 64) (udiv64 ua ub))
(define-fun neg_res () Bool (xor (bvslt a0 #x0000000000000000) (bvslt b0 #x0000000000000000)))
(define-fun sdiv64 () (_ BitVec 64) (ite neg_res (bvneg q_mag) q_mag))
(define-fun sdiv256 () Word
  (let ((q256 ((_ zero_extend 192) q_mag)))
    (ite (xor (bvslt a #x0000000000000000000000000000000000000000000000000000000000000000) (bvslt b #x0000000000000000000000000000000000000000000000000000000000000000)) (bvneg q256) q256)))

;; ---- Hypotheses
; udiv64(ua, 1) == ua
(assert (=> (= ub #x0000000000000001) (= q_mag ua)))
; ub >= 2 => udiv64(ua, ub) <= ua >> 1
(assert (=> (bvuge ub #x0000000000000002) (bvule q_mag (bvlshr ua #x0000000000000001))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= v_flag (= a0 #x8000000000000000))
     (= (checkSigned64 a) (= ((_ sign_extend 192) a0) a))
     (= (checkSigned64 b) (= ((_ sign_extend 192) b0) b))
     (=> (and (checkSigned64 a)
              (checkSigned64 b)
              (not (= b0 #x0000000000000000))
              (not (and (= a0 #x8000000000000000) (= b0 #xffffffffffffffff))))
         (and (= (abs256 a) ((_ zero_extend 192) ua))
              (= (abs256 b) ((_ zero_extend 192) ub))
              (= ((_ sign_extend 192) sdiv64) sdiv256))))))
(check-sat)
(exit)
