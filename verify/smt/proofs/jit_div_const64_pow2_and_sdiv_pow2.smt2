;; ==========================================================================
;; Theorem : jit_div_const64_pow2_and_sdiv_pow2
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL signed 64-bit x and ALL shift k in [1..62]:
;;   lower.sdivConst64Into's power-of-two branch
;;     k == 1 : (x + (x >>> 63)) >>s 1
;;     k >= 2 : (x + ((x >>s 63) >>> (64 - k))) >>s k
;;   equals exact signed 64-bit truncating division bvsdiv(x, 2^k).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/lower.zig:577 (sdivConst64Into)
;;   | pub fn sdivConst64Into(vs: *VStack, dst: Reg, src: Reg, d: u64) Error!void {
;;   |     const e = vs.e;
;;   |     if ((d & (d - 1)) == 0) {
;;   |         const shift: u6 = @intCast(@ctz(d));
;;   |         if (shift == 1) {
;;   |             try e.lsrImm(T.a, src, 63);
;;   |             try e.add(T.a, src, T.a);
;;   |             try e.asrImm(dst, T.a, 1);
;;   |             return;
;;   |         }
;;   |         try e.asrImm(T.a, src, 63);
;;   |         try e.lsrImm(T.a, T.a, @intCast(64 - @as(u7, shift)));
;;   |         try e.add(T.a, src, T.a);
;;   |         try e.asrImm(dst, T.a, shift);
;;   |         return;
;;   |     }
;;   |     const m = signedMagic64(d);
;;   |     try e.movImm64(T.b, m.magic);
;;   |     try e.smulh(T.a, src, T.b);
;;   |     if (m.add_dividend) try e.add(T.a, T.a, src);
;;   |     if (m.shift != 0) try e.asrImm(T.a, T.a, m.shift);
;;   |     try e.lsrImm(T.b, src, 63);
;;   |     try e.add(dst, T.a, T.b);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const x (_ BitVec 64))
(declare-const k (_ BitVec 64))
(define-fun fast_sdiv_pow2 () (_ BitVec 64)
  (ite (= k #x0000000000000001)
    (bvashr (bvadd x (bvlshr x #x000000000000003f)) #x0000000000000001)
    (bvashr (bvadd x (bvlshr (bvashr x #x000000000000003f)
                             (bvsub #x0000000000000040 k)))
            k)))
(define-fun pow2k () (_ BitVec 64) (bvshl #x0000000000000001 k))

;; ---- Hypotheses
; 1 <= k <= 62 (positive power-of-two divisor in [2..2^62])
(assert (and (bvuge k #x0000000000000001) (bvule k #x000000000000003e)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (= fast_sdiv_pow2 (bvsdiv x pow2k))))
(check-sat)
(exit)
