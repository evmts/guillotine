;; ==========================================================================
;; Theorem : tier3_signed_i64_mul_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL signed 64-bit operands `a64, b64 in [-2^63, 2^63 - 1]` sign-extended
;;   to 256-bit two's-complement EVM words `a = a64 mod 2^256`, `b = b64 mod 2^256` (the exact
;;   `fitsSigned` guard in `src/jit/tier3/emit_ops.zig:mulDynamic`):
;;   1) the exact signed product `p = a64 * b64` lies strictly in `[-2^127, 2^127 - 1]`, so
;;      widening to `i128` and multiplying never overflows signed `i128`;
;;   2) sign-extending `p` from `i128` to `i256` (`p mod 2^256`) equals exact 256-bit wrapping
;;      multiplication `(a * b) mod 2^256`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/tier3/emit_ops.zig:157 (mulDynamic)
;;   | fn mulDynamic(e: *Emitter, top: Value, second: Value) Error!Value {
;;   |     const ir = &e.ir;
;;   |     const b = ir.b;
;;   |     if (c.LLVMIsAConstantInt(top) != null or c.LLVMIsAConstantInt(second) != null) {
;;   |         return c.LLVMBuildMul(b, top, second, "");
;;   |     }
;;   |     // Any two signed i64 operands satisfy a*b in [-2^126 + 2^63, 2^126], which
;;   |     // fits signed i128 with zero overflow so sext(i128(a64)*i128(b64), i256)
;;   |     // equals (a *% b) mod 2^256 identically (covering both small unsigned and
;;   |     // negative two's-complement fixed-point values).
;;   |     const narrow = c.LLVMBuildAnd(b, fitsSigned(e, top), fitsSigned(e, second), "");
;;   |     const fast = ir.block("");
;;   |     const slow = ir.block("");
;;   |     const join = ir.block("");
;;   |     try e.markCold(slow);
;;   |     ir.condBr(narrow, fast, slow, .likely);
;;   | 
;;   |     ir.at(fast);
;;   |     const i128_ty = c.LLVMIntTypeInContext(ir.ctx, 128);
;;   |     const lhs = c.LLVMBuildSExt(b, c.LLVMBuildTrunc(b, top, ir.i64, ""), i128_ty, "");
;;   |     const rhs = c.LLVMBuildSExt(b, c.LLVMBuildTrunc(b, second, ir.i64, ""), i128_ty, "");
;;   |     const fast_val = c.LLVMBuildSExt(b, c.LLVMBuildMul(b, lhs, rhs, ""), ir.i256, "");
;;   |     const fast_end = ir.current();
;;   |     ir.br(join);
;;   | 
;;   |     ir.at(slow);
;;   |     const slow_fn = outline.get(e, .slow_mul);
;;   |     const slow_val = ir.callCc(outline.typeOf(ir, .slow_mul), slow_fn, &.{ top, second }, .preserve_most);
;;   |     const slow_end = ir.current();
;;   |     ir.br(join);
;;   | 
;;   |     ir.at(join);
;;   |     const result = ir.phi(ir.i256);
;;   |     ir.incoming(result, fast_val, fast_end);
;;   |     ir.incoming(result, slow_val, slow_end);
;;   |     return result;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_NIA)

(declare-const a64 Int)
(declare-const b64 Int)
(define-fun B63 () Int 9223372036854775808)
(define-fun B127 () Int 170141183460469231731687303715884105728)
(define-fun B256 () Int 115792089237316195423570985008687907853269984665640564039457584007913129639936)
(define-fun a_u256 () Int (ite (< a64 0) (+ a64 B256) a64))
(define-fun b_u256 () Int (ite (< b64 0) (+ b64 B256) b64))
(define-fun p () Int (* a64 b64))
(define-fun fast_u256 () Int (ite (< p 0) (+ p B256) p))
(define-fun ref_u256 () Int (mod (* a_u256 b_u256) B256))

;; ---- Hypotheses
; a64 in signed i64
(assert (and (<= (- B63) a64) (< a64 B63)))
; b64 in signed i64
(assert (and (<= (- B63) b64) (< b64 B63)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (<= (- B127) p)
     (< p B127)
     (<= 0 fast_u256)
     (< fast_u256 B256)
     (= fast_u256 ref_u256))))
(check-sat)
(exit)
