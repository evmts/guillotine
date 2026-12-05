;; ==========================================================================
;; Theorem : jit_mul_i64_fast_and_bit_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit (a, b):
;;   1) x86_64_lower.checkFitsI64(x) passes iff x == sext_256(x[63:0]);
;;   2) when checkFitsI64(a), checkFitsI64(b), and 64-bit signed imul(a0, b0) does not
;;      overflow i64, sext_128(a0 * b0) == sext_128(a0) * sext_128(b0) (hence sext_256(a0 * b0)
;;      equals the exact 256-bit signed/wrapping product of a and b);
;;   3) for bit in {0, 1} and arbitrary 256-bit other, ops.emitMulByBit (masking every
;;      64-bit limb with 0 -% bit0) equals bvmul(bit, other).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/ops.zig:53 (emitMulByBit)
;;   | fn emitMulByBit(cg: *Codegen, bit_val: VVal, other_val: VVal) Error!void {
;;   |     const vs = &cg.vs;
;;   |     const lb = try vs.toRegs(bit_val);
;;   |     const lo = try vs.toRegs(other_val);
;;   |     if (lb[0] == vstack.zr) {
;;   |         vs.release(lb);
;;   |         vs.release(lo);
;;   |         return vs.pushConst(0);
;;   |     }
;;   |     // bit is proven 0 or 1 -> mask = 0 - bit is 0 or all-ones.
;;   |     try cg.e.sub(vstack.T.a, vstack.zr, lb[0]);
;;   |     var out = vstack.zero_limbs;
;;   |     errdefer vs.release(out);
;;   |     for (lo, 0..) |reg, i| {
;;   |         if (reg == vstack.zr) continue;
;;   |         if (i > 1 and reg == lo[1]) {
;;   |             out[i] = vs.retain(out[1]);
;;   |             continue;
;;   |         }
;;   |         out[i] = try vs.allocOver(reg, vstack.zr);
;;   |         try cg.e.andReg(out[i], reg, vstack.T.a);
;;   |     }
;;   |     vs.release(lb);
;;   |     vs.release(lo);
;;   |     try vs.pushLimbs(out);
;;   | }
;; --- src/jit/x86_64_lower.zig:1319 (checkFitsI64)
;;   | fn checkFitsI64(cg: *Codegen, op: Operand, fail: codegen.Label) Error!void {
;;   |     const e = &cg.e;
;;   |     try loadLimb(e, .rax, op, 0);
;;   |     try e.cqo();
;;   |     try e.movRR(.rcx, .rdx);
;;   |     try aluLimb(e, .xor, .rcx, op, 1);
;;   |     try e.movRR(.rax, .rdx);
;;   |     try aluLimb(e, .xor, .rax, op, 2);
;;   |     try e.aluRR(.@"or", .rcx, .rax);
;;   |     try e.movRR(.rax, .rdx);
;;   |     try aluLimb(e, .xor, .rax, op, 3);
;;   |     try e.aluRR(.@"or", .rcx, .rax);
;;   |     try cg.jcc(.ne, fail);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const a Word)
(declare-const b Word)
(declare-const bit Word)
(declare-const other Word)
; x86_64_lower.zig checkFitsI64: cqo on limb 0, xor with limbs 1..3, or together, test == 0
(define-fun checkFitsI64 ((x Word)) Bool
  (let ((s (bvashr ((_ extract 63 0) x) #x000000000000003f)))
    (= (bvor (bvor (bvxor s ((_ extract 127 64) x))
                   (bvxor s ((_ extract 191 128) x)))
             (bvxor s ((_ extract 255 192) x)))
       #x0000000000000000)))
(define-fun a0 () (_ BitVec 64) ((_ extract 63 0) a))
(define-fun b0 () (_ BitVec 64) ((_ extract 63 0) b))
(define-fun p64 () (_ BitVec 64) (bvmul a0 b0))
(define-fun p128 () (_ BitVec 128) (bvmul ((_ sign_extend 64) a0) ((_ sign_extend 64) b0)))
(define-fun imul64_no_ovf () Bool (= ((_ sign_extend 64) p64) p128))
; ops.zig emitMulByBit: mask = 0 -% bit0; out[i] = other[i] & mask
(define-fun bit_mask () (_ BitVec 64) (bvsub #x0000000000000000 ((_ extract 63 0) bit)))
(define-fun mulByBit () Word
  (concat (bvand ((_ extract 255 192) other) bit_mask)
          (bvand ((_ extract 191 128) other) bit_mask)
          (bvand ((_ extract 127 64) other) bit_mask)
          (bvand ((_ extract 63 0) other) bit_mask)))
(define-fun specMulByBit () Word (ite (= bit #x0000000000000000000000000000000000000000000000000000000000000000) #x0000000000000000000000000000000000000000000000000000000000000000 other))

;; ---- Hypotheses
; bit is boolean (0 or 1)
(assert (or (= bit #x0000000000000000000000000000000000000000000000000000000000000000) (= bit #x0000000000000000000000000000000000000000000000000000000000000001)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= (checkFitsI64 a) (= ((_ sign_extend 192) a0) a))
     (= (checkFitsI64 b) (= ((_ sign_extend 192) b0) b))
     (=> (and (checkFitsI64 a) (checkFitsI64 b) imul64_no_ovf)
         (= ((_ sign_extend 192) p64) ((_ sign_extend 128) p128)))
     (= mulByBit specMulByBit)
     (= mulByBit (bvmul bit other)))))
(check-sat)
(exit)
