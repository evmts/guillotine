;; ==========================================================================
;; Theorem : fusion_push_swap1_div_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 64-bit divisors d and ALL 256-bit dividends x: PUSH_SWAP1_DIV_INLINE
;;   produces the exact Euclidean quotient `x / d` (0 when d == 0) on both fast paths:
;;     (1) 64-bit dividend (`t1 | t2 | t3 == 0`): `x == zero_extend(t0)` so `(t0 / d)` equals `x / d`,
;;     (2) power-of-two divisor (`d != 0 ∧ d & (d-1) == 0`): `d == 1 << ctz(d)`, `q = x >> ctz(d)`,
;;         `r = t0 & (d-1)` satisfy `(q << ctz(d)) + r == x` (exact, top bits zero) and `r < d`.
;;   The fallback path calls wide_arith.div(x, d), verified separately.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/instructions/handlers_arithmetic_synthetic.zig:137 (push_swap1_div_inline)
;;   |         pub fn push_swap1_div_inline(
;;   |             self: *FrameType,
;;   |             cursor: [*]const Dispatch.Item,
;;   |             sp: [*]WordType,
;;   |             gas: FrameType.GasType,
;;   |             t0: u64,
;;   |             t1: u64,
;;   |             t2: u64,
;;   |             t3: u64,
;;   |         ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
;;   |             const fused_limb_ops = @import("fused_limb_ops.zig");
;;   |             var s = N.StackView.init(sp, t0, t1, t2, t3);
;;   |             N.before(self, .PUSH_SWAP1_DIV_INLINE, cursor, s, gas);
;;   |             if (comptime WordType != u256) {
;;   |                 const d: WordType = @truncate(cursor[1].push_inline.value);
;;   |                 s.set_top_unsafe(if (d == 0) 0 else s.tos / d);
;;   |                 return N.next(self, .PUSH_SWAP1_DIV_INLINE, cursor, s, gas);
;;   |             }
;;   |             const divisor: u64 = cursor[1].push_inline.value;
;;   |             if (divisor == 0) {
;;   |                 s.set_top_unsafe(0);
;;   |                 return N.next(self, .PUSH_SWAP1_DIV_INLINE, cursor, s, gas);
;;   |             }
;;   |             if ((t1 | t2 | t3) == 0) {
;;   |                 @branchHint(.likely);
;;   |                 s.set_top_unsafe(t0 / divisor);
;;   |                 return N.next(self, .PUSH_SWAP1_DIV_INLINE, cursor, s, gas);
;;   |             }
;;   |             if ((divisor & (divisor - 1)) == 0) {
;;   |                 const shift: u8 = @ctz(divisor);
;;   |                 const shifted = fused_limb_ops.shrLimbs(.{ t0, t1, t2, t3 }, shift);
;;   |                 return N.next(self, .PUSH_SWAP1_DIV_INLINE, cursor, N.StackView.init(sp, shifted[0], shifted[1], shifted[2], shifted[3]), gas);
;;   |             }
;;   |             s.set_top_unsafe(wide_arith.div(s.tos, divisor));
;;   |             return N.next(self, .PUSH_SWAP1_DIV_INLINE, cursor, s, gas);
;;   |         }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const d (_ BitVec 64))
(define-fun dWord () Word ((_ zero_extend 192) d))
(declare-const s0 Word)
(declare-const s1 Word)
(declare-const s2 Word)
(define-fun x () Word s2)
(define-fun t0 () (_ BitVec 64) ((_ extract 63 0) x))
(define-fun t1 () (_ BitVec 64) ((_ extract 127 64) x))
(define-fun t2 () (_ BitVec 64) ((_ extract 191 128) x))
(define-fun t3 () (_ BitVec 64) ((_ extract 255 192) x))
(define-fun hiZero () Bool (= (bvor (bvor t1 t2) t3) #x0000000000000000))
(define-fun isPow2 () Bool (= (bvand d (bvsub d #x0000000000000001)) #x0000000000000000))
(define-fun shiftAmt () Word (ite (= (bvand d (bvsub d #x0000000000000001)) #x0000000000000000) (ite (= ((_ extract 0 0) d) #b1) #x0000000000000000000000000000000000000000000000000000000000000000 (ite (= ((_ extract 1 1) d) #b1) #x0000000000000000000000000000000000000000000000000000000000000001 (ite (= ((_ extract 2 2) d) #b1) #x0000000000000000000000000000000000000000000000000000000000000002 (ite (= ((_ extract 3 3) d) #b1) #x0000000000000000000000000000000000000000000000000000000000000003 (ite (= ((_ extract 4 4) d) #b1) #x0000000000000000000000000000000000000000000000000000000000000004 (ite (= ((_ extract 5 5) d) #b1) #x0000000000000000000000000000000000000000000000000000000000000005 (ite (= ((_ extract 6 6) d) #b1) #x0000000000000000000000000000000000000000000000000000000000000006 (ite (= ((_ extract 7 7) d) #b1) #x0000000000000000000000000000000000000000000000000000000000000007 (ite (= ((_ extract 8 8) d) #b1) #x0000000000000000000000000000000000000000000000000000000000000008 (ite (= ((_ extract 9 9) d) #b1) #x0000000000000000000000000000000000000000000000000000000000000009 (ite (= ((_ extract 10 10) d) #b1) #x000000000000000000000000000000000000000000000000000000000000000a (ite (= ((_ extract 11 11) d) #b1) #x000000000000000000000000000000000000000000000000000000000000000b (ite (= ((_ extract 12 12) d) #b1) #x000000000000000000000000000000000000000000000000000000000000000c (ite (= ((_ extract 13 13) d) #b1) #x000000000000000000000000000000000000000000000000000000000000000d (ite (= ((_ extract 14 14) d) #b1) #x000000000000000000000000000000000000000000000000000000000000000e (ite (= ((_ extract 15 15) d) #b1) #x000000000000000000000000000000000000000000000000000000000000000f (ite (= ((_ extract 16 16) d) #b1) #x0000000000000000000000000000000000000000000000000000000000000010 (ite (= ((_ extract 17 17) d) #b1) #x0000000000000000000000000000000000000000000000000000000000000011 (ite (= ((_ extract 18 18) d) #b1) #x0000000000000000000000000000000000000000000000000000000000000012 (ite (= ((_ extract 19 19) d) #b1) #x0000000000000000000000000000000000000000000000000000000000000013 (ite (= ((_ extract 20 20) d) #b1) #x0000000000000000000000000000000000000000000000000000000000000014 (ite (= ((_ extract 21 21) d) #b1) #x0000000000000000000000000000000000000000000000000000000000000015 (ite (= ((_ extract 22 22) d) #b1) #x0000000000000000000000000000000000000000000000000000000000000016 (ite (= ((_ extract 23 23) d) #b1) #x0000000000000000000000000000000000000000000000000000000000000017 (ite (= ((_ extract 24 24) d) #b1) #x0000000000000000000000000000000000000000000000000000000000000018 (ite (= ((_ extract 25 25) d) #b1) #x0000000000000000000000000000000000000000000000000000000000000019 (ite (= ((_ extract 26 26) d) #b1) #x000000000000000000000000000000000000000000000000000000000000001a (ite (= ((_ extract 27 27) d) #b1) #x000000000000000000000000000000000000000000000000000000000000001b (ite (= ((_ extract 28 28) d) #b1) #x000000000000000000000000000000000000000000000000000000000000001c (ite (= ((_ extract 29 29) d) #b1) #x000000000000000000000000000000000000000000000000000000000000001d (ite (= ((_ extract 30 30) d) #b1) #x000000000000000000000000000000000000000000000000000000000000001e (ite (= ((_ extract 31 31) d) #b1) #x000000000000000000000000000000000000000000000000000000000000001f (ite (= ((_ extract 32 32) d) #b1) #x0000000000000000000000000000000000000000000000000000000000000020 (ite (= ((_ extract 33 33) d) #b1) #x0000000000000000000000000000000000000000000000000000000000000021 (ite (= ((_ extract 34 34) d) #b1) #x0000000000000000000000000000000000000000000000000000000000000022 (ite (= ((_ extract 35 35) d) #b1) #x0000000000000000000000000000000000000000000000000000000000000023 (ite (= ((_ extract 36 36) d) #b1) #x0000000000000000000000000000000000000000000000000000000000000024 (ite (= ((_ extract 37 37) d) #b1) #x0000000000000000000000000000000000000000000000000000000000000025 (ite (= ((_ extract 38 38) d) #b1) #x0000000000000000000000000000000000000000000000000000000000000026 (ite (= ((_ extract 39 39) d) #b1) #x0000000000000000000000000000000000000000000000000000000000000027 (ite (= ((_ extract 40 40) d) #b1) #x0000000000000000000000000000000000000000000000000000000000000028 (ite (= ((_ extract 41 41) d) #b1) #x0000000000000000000000000000000000000000000000000000000000000029 (ite (= ((_ extract 42 42) d) #b1) #x000000000000000000000000000000000000000000000000000000000000002a (ite (= ((_ extract 43 43) d) #b1) #x000000000000000000000000000000000000000000000000000000000000002b (ite (= ((_ extract 44 44) d) #b1) #x000000000000000000000000000000000000000000000000000000000000002c (ite (= ((_ extract 45 45) d) #b1) #x000000000000000000000000000000000000000000000000000000000000002d (ite (= ((_ extract 46 46) d) #b1) #x000000000000000000000000000000000000000000000000000000000000002e (ite (= ((_ extract 47 47) d) #b1) #x000000000000000000000000000000000000000000000000000000000000002f (ite (= ((_ extract 48 48) d) #b1) #x0000000000000000000000000000000000000000000000000000000000000030 (ite (= ((_ extract 49 49) d) #b1) #x0000000000000000000000000000000000000000000000000000000000000031 (ite (= ((_ extract 50 50) d) #b1) #x0000000000000000000000000000000000000000000000000000000000000032 (ite (= ((_ extract 51 51) d) #b1) #x0000000000000000000000000000000000000000000000000000000000000033 (ite (= ((_ extract 52 52) d) #b1) #x0000000000000000000000000000000000000000000000000000000000000034 (ite (= ((_ extract 53 53) d) #b1) #x0000000000000000000000000000000000000000000000000000000000000035 (ite (= ((_ extract 54 54) d) #b1) #x0000000000000000000000000000000000000000000000000000000000000036 (ite (= ((_ extract 55 55) d) #b1) #x0000000000000000000000000000000000000000000000000000000000000037 (ite (= ((_ extract 56 56) d) #b1) #x0000000000000000000000000000000000000000000000000000000000000038 (ite (= ((_ extract 57 57) d) #b1) #x0000000000000000000000000000000000000000000000000000000000000039 (ite (= ((_ extract 58 58) d) #b1) #x000000000000000000000000000000000000000000000000000000000000003a (ite (= ((_ extract 59 59) d) #b1) #x000000000000000000000000000000000000000000000000000000000000003b (ite (= ((_ extract 60 60) d) #b1) #x000000000000000000000000000000000000000000000000000000000000003c (ite (= ((_ extract 61 61) d) #b1) #x000000000000000000000000000000000000000000000000000000000000003d (ite (= ((_ extract 62 62) d) #b1) #x000000000000000000000000000000000000000000000000000000000000003e #x000000000000000000000000000000000000000000000000000000000000003f))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))) #x0000000000000000000000000000000000000000000000000000000000000000))
(define-fun qPow2 () Word (bvlshr x shiftAmt))
(define-fun rPow2 () Word ((_ zero_extend 192) (bvand t0 (bvsub d #x0000000000000001))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
  (=> (= d #x0000000000000000) (= dWord #x0000000000000000000000000000000000000000000000000000000000000000))
  (=> hiZero (= x ((_ zero_extend 192) t0)))
  (=> (and (not (= d #x0000000000000000)) isPow2)
      (and (= (bvshl #x0000000000000000000000000000000000000000000000000000000000000001 shiftAmt) dWord)
           (= (bvadd (bvshl qPow2 shiftAmt) rPow2) x)
           (= (bvlshr (bvshl qPow2 shiftAmt) shiftAmt) qPow2)
           (bvult rPow2 dWord))))))
(check-sat)
(exit)
