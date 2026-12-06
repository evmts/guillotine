;; ==========================================================================
;; Theorem : jit_x86_byte_reg64_branchless_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 64-bit values `val64` (zero-extended to 256-bit) and ALL 256-bit
;;   byte indices `idx = (i0..i3)`, the branchless x86-64 `byteReg64Dyn` sequence in
;;   `src/jit/x86_64_lower.zig` produces the exact EVM 256-bit `BYTE(idx, zext256(val64))` result.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/x86_64_lower.zig:2754 (byteReg64Dyn)
;;   | fn byteReg64Dyn(st: *Stack, e: *Emitter) Error!void {
;;   |     const val_reg = st.slots.items[st.slots.items.len - 2].reg64;
;;   |     const reuse = st.refs[@backingInt(val_reg)] == 1;
;;   |     const r: Reg = if (reuse) blk: {
;;   |         st.retainReg(val_reg);
;;   |         break :blk val_reg;
;;   |     } else try st.allocReg();
;;   |     const top = try st.popRaw();
;;   |     const val = try st.popRaw();
;;   |     try loadLimb(e, r, val, 0);
;;   |     try loadLimb(e, .rcx, top, 0);
;;   |     try e.movImm(.rax, 31);
;;   |     try e.aluRR(.sub, .rax, .rcx);
;;   |     try e.movRR(.rcx, .rax);
;;   |     try e.shlImm(.rcx, 3);
;;   |     try e.shrCl(r);
;;   |     try e.aluRI(.@"and", r, 0xff);
;;   |     try e.movImm(.rdx, 0);
;;   |     try e.aluRI(.cmp, .rax, 8);
;;   |     try e.cmov(.ae, r, .rdx);
;;   |     if (!top.isNarrow()) {
;;   |         try loadLimb(e, .rax, top, 1);
;;   |         try aluLimb(e, .@"or", .rax, top, 2);
;;   |         try aluLimb(e, .@"or", .rax, top, 3);
;;   |         try e.movImm(.rdx, 0);
;;   |         try e.testRR(.rax, .rax);
;;   |         try e.cmov(.ne, r, .rdx);
;;   |     }
;;   |     st.releaseSlot(top);
;;   |     st.releaseSlot(val);
;;   |     return st.pushSlotOwned(.{ .reg64 = r });
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const val64 (_ BitVec 64))
(declare-const i0 (_ BitVec 64))
(declare-const i1 (_ BitVec 64))
(declare-const i2 (_ BitVec 64))
(declare-const i3 (_ BitVec 64))
(define-fun idx256 () (_ BitVec 256) (concat i3 i2 i1 i0))
(define-fun val256 () (_ BitVec 256) ((_ zero_extend 192) val64))
; Branchless x86-64 sequence
(define-fun le () (_ BitVec 64) (bvsub #x000000000000001f i0))
(define-fun sh_cl () (_ BitVec 64) (bvand (bvshl le #x0000000000000003) #x000000000000003f))
(define-fun shifted () (_ BitVec 64) (bvand (bvlshr val64 sh_cl) #x00000000000000ff))
(define-fun after_ae () (_ BitVec 64) (ite (bvuge le #x0000000000000008) #x0000000000000000 shifted))
(define-fun hi_nz () Bool (not (= (bvor i1 (bvor i2 i3)) #x0000000000000000)))
(define-fun fast_res () (_ BitVec 256) ((_ zero_extend 192) (ite hi_nz #x0000000000000000 after_ae)))
; Exact EVM BYTE(idx, val)
(define-fun evm_shift () (_ BitVec 256)
  (bvshl (bvsub #x000000000000000000000000000000000000000000000000000000000000001f idx256)
         #x0000000000000000000000000000000000000000000000000000000000000003))
(define-fun ref_res () (_ BitVec 256)
  (ite (bvuge idx256 #x0000000000000000000000000000000000000000000000000000000000000020)
       #x0000000000000000000000000000000000000000000000000000000000000000
       (bvand (bvlshr val256 evm_shift)
              #x00000000000000000000000000000000000000000000000000000000000000ff)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (= fast_res ref_res)))
(check-sat)
(exit)
