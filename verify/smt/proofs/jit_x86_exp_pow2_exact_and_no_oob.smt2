;; ==========================================================================
;; Theorem : jit_x86_exp_pow2_exact_and_no_oob
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL power-of-two bases `2^k` (`1 <= k <= 255`) and 64-bit exponents `e >= 1`
;;   in `src/jit/x86_64_fast.zig:tryEmitExpPow2`:
;;   1) `max_e = floor(255 / k)`: `e <= max_e` iff `e * k <= 255` (and `e > max_e` implies `2^(e*k) mod 2^256 == 0`);
;;   2) whenever `e <= max_e`, the target limb index `(e * k) >> 6` lies strictly in `{0, 1, 2, 3}`
;;      (so writing `[rsp + dest + limb*8]` NEVER writes out of bounds on the 32-byte stack slot),
;;      and placing `1 << ((e * k) & 63)` into that limb equals `(1 << (e * k)) mod 2^256`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/x86_64_fast.zig:356 (tryEmitExpPow2)
;;   | pub fn tryEmitExpPow2(cg: *Codegen, base_val: u256) Error!bool {
;;   |     const k = ops.powerOfTwo(base_val) orelse return false;
;;   |     if (k == 0) return false;
;;   |     const st = &cg.st;
;;   |     const exp_peek = try st.operand(1);
;;   |     if (!exp_peek.isNarrow()) return false;
;;   |     const e = &cg.e;
;;   |     const base_slot = try st.popRaw();
;;   |     const exp_slot = try st.popRaw();
;;   |     st.releaseSlot(base_slot);
;;   |     const keep_len = st.slots.items.len;
;;   |     const dest = if (exp_slot == .mem and !st.isUsedBelow(keep_len, exp_slot.mem))
;;   |         exp_slot.mem
;;   |     else
;;   |         try st.allocDisp(keep_len, st.disp(-1), null, null);
;;   |     const zero_exp = try cg.newLabel();
;;   |     const done = try cg.newLabel();
;;   | 
;;   |     try lower.loadLimb(e, .rcx, exp_slot, 0);
;;   |     try e.testRR(.rcx, .rcx);
;;   |     try cg.jcc(.e, zero_exp);
;;   |     try e.bsr(.rax, .rcx);
;;   |     try e.shrImm(.rax, 3);
;;   |     try e.aluRI(.add, .rax, 1);
;;   |     try e.movImm(.rdx, cg.exp_byte_gas);
;;   |     try e.imulRR(.rax, .rdx);
;;   |     try e.aluRR(.sub, R.gas, .rax);
;;   |     try cg.jcc(.l, Codegen.exit_oog);
;;   | 
;;   |     for (0..4) |limb| try e.storeImm32(R.sp, lower.limbDisp(dest, limb), 0);
;;   |     const max_e: i32 = @intCast(255 / @as(u32, k));
;;   |     try e.aluRI(.cmp, .rcx, max_e);
;;   |     try cg.jcc(.a, done);
;;   |     if (k != 1) {
;;   |         if ((k & (k - 1)) == 0) {
;;   |             try e.shlImm(.rcx, @intCast(@ctz(k)));
;;   |         } else {
;;   |             try e.movImm(.rdx, k);
;;   |             try e.imulRR(.rcx, .rdx);
;;   |         }
;;   |     }
;;   |     try e.movImm(.rax, 1);
;;   |     try e.shlCl(.rax);
;;   |     try e.shrImm(.rcx, 6);
;;   |     try e.lea(.rdx, R.sp, dest);
;;   |     try e.shlImm(.rcx, 3);
;;   |     try e.aluRR(.add, .rdx, .rcx);
;;   |     try e.store(.rdx, 0, .rax);
;;   |     try cg.jmp(done);
;;   | 
;;   |     cg.bind(zero_exp);
;;   |     try e.storeImm32(R.sp, dest, 1);
;;   |     for (1..4) |limb| try e.storeImm32(R.sp, lower.limbDisp(dest, limb), 0);
;;   | 
;;   |     cg.bind(done);
;;   |     st.releaseSlot(exp_slot);
;;   |     try st.pushMemAt(dest);
;;   |     return true;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const k (_ BitVec 9))
(declare-const e (_ BitVec 64))
(define-fun max_e9 () (_ BitVec 9) (bvudiv #b011111111 k))
(define-fun max_e64 () (_ BitVec 64) ((_ zero_extend 55) max_e9))
(define-fun ek73 () (_ BitVec 73) (bvmul ((_ zero_extend 64) k) ((_ zero_extend 9) e)))
(define-fun in_range () Bool (bvule e max_e64))
(define-fun ek256 () Word ((_ zero_extend 183) ek73))
(define-fun limb_idx () (_ BitVec 64) (bvlshr ((_ extract 63 0) ek73) #x0000000000000006))
(define-fun bit_off () (_ BitVec 64) (bvand ((_ extract 63 0) ek73) #x000000000000003f))
(define-fun one_limb () (_ BitVec 64) (bvshl #x0000000000000001 bit_off))
(define-fun z64 () (_ BitVec 64) #x0000000000000000)
(define-fun jit_word () Word
  (ite (not in_range) #x0000000000000000000000000000000000000000000000000000000000000000
  (ite (= limb_idx #x0000000000000000) (concat z64 z64 z64 one_limb)
  (ite (= limb_idx #x0000000000000001) (concat z64 z64 one_limb z64)
  (ite (= limb_idx #x0000000000000002) (concat z64 one_limb z64 z64)
    (concat one_limb z64 z64 z64))))))
(define-fun spec_word () Word
  (ite (bvuge ek73 ((_ zero_extend 64) #b100000000))
    #x0000000000000000000000000000000000000000000000000000000000000000
    (bvshl #x0000000000000000000000000000000000000000000000000000000000000001 ek256)))

;; ---- Hypotheses
; 1 <= k <= 255
(assert (and (bvuge k #b000000001) (bvule k #b011111111)))
; e >= 1
(assert (bvuge e #x0000000000000001))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= in_range (bvule ek73 ((_ zero_extend 64) #b011111111)))
     (=> in_range (bvule limb_idx #x0000000000000003))
     (= jit_word spec_word))))
(check-sat)
(exit)
