;; ==========================================================================
;; Theorem : jit_x86_narrow_dyn_shr_branchless_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 64-bit values `val64` (zero-extended to 256-bit) and ALL 256-bit
;;   shift amounts `shift = (s0..s3)`, the branchless `CMOVcc` sequence in
;;   `src/jit/x86_64_fast.zig:tryNarrowDynShr` equals both EVM `SHR(shift, zext256(val64))`
;;   and EVM `SAR(shift, zext256(val64))`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/x86_64_fast.zig:157 (tryNarrowDynShr)
;;   | pub fn tryNarrowDynShr(cg: *Codegen, op: u8) Error!bool {
;;   |     if (op != 0x1C and op != 0x1D) return false;
;;   |     const st = &cg.st;
;;   |     if (st.slots.items.len < 2) return false;
;;   |     const val_peek = st.slots.items[st.slots.items.len - 2];
;;   |     if (val_peek != .reg64) return false;
;;   |     const e = &cg.e;
;;   |     const reuse = st.refs[@backingInt(val_peek.reg64)] == 1;
;;   |     const out: Reg = if (reuse) blk: {
;;   |         st.retainReg(val_peek.reg64);
;;   |         break :blk val_peek.reg64;
;;   |     } else try st.allocReg();
;;   |     const top = try st.popRaw();
;;   |     const val = try st.popRaw();
;;   |     try lower.loadLimb(e, out, val, 0);
;;   |     try lower.loadLimb(e, .rcx, top, 0);
;;   |     try e.shrCl(out);
;;   |     if (!top.isNarrow()) {
;;   |         try lower.loadLimb(e, .rax, top, 1);
;;   |         try lower.aluLimb(e, .@"or", .rax, top, 2);
;;   |         try lower.aluLimb(e, .@"or", .rax, top, 3);
;;   |         try e.movImm(.rdx, 0);
;;   |         try e.testRR(.rax, .rax);
;;   |         try e.cmov(.ne, out, .rdx);
;;   |     } else {
;;   |         try e.movImm(.rdx, 0);
;;   |     }
;;   |     try e.aluRI(.cmp, .rcx, 64);
;;   |     try e.cmov(.ae, out, .rdx);
;;   |     st.releaseSlot(top);
;;   |     st.releaseSlot(val);
;;   |     try st.pushSlotOwned(.{ .reg64 = out });
;;   |     return true;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const val64 (_ BitVec 64))
(declare-const s0 (_ BitVec 64))
(declare-const s1 (_ BitVec 64))
(declare-const s2 (_ BitVec 64))
(declare-const s3 (_ BitVec 64))
(define-fun shift256 () (_ BitVec 256) (concat s3 s2 s1 s0))
(define-fun val256 () (_ BitVec 256) ((_ zero_extend 192) val64))
(define-fun shr_cl () (_ BitVec 64) (bvlshr val64 (bvand s0 #x000000000000003f)))
(define-fun hi_nz () Bool (not (= (bvor s1 (bvor s2 s3)) #x0000000000000000)))
(define-fun after_hi () (_ BitVec 64) (ite hi_nz #x0000000000000000 shr_cl))
(define-fun after_64 () (_ BitVec 64) (ite (bvuge s0 #x0000000000000040) #x0000000000000000 after_hi))
(define-fun fast_res () (_ BitVec 256) ((_ zero_extend 192) after_64))
(define-fun ref_shr () (_ BitVec 256)
  (ite (bvuge shift256 #x0000000000000000000000000000000000000000000000000000000000000100)
       #x0000000000000000000000000000000000000000000000000000000000000000
       (bvlshr val256 shift256)))
(define-fun ref_sar () (_ BitVec 256)
  (ite (bvuge shift256 #x0000000000000000000000000000000000000000000000000000000000000100)
       (bvashr val256 #x00000000000000000000000000000000000000000000000000000000000000ff)
       (bvashr val256 shift256)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= fast_res ref_shr) (= fast_res ref_sar))))
(check-sat)
(exit)
