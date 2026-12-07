;; ==========================================================================
;; Theorem : jit_arm64_encoder_bitfields
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL AArch64 5-bit registers rd, 16-bit immediates imm, 2-bit shift hw,
;;   and 4-bit condition codes cond:
;;   1) movz / movk / movn bitfield encodings have disjoint bitfields and lossless decode;
;;   2) Cond.invert(Cond.invert(cond)) == cond (involution).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/arm64_emitter.zig:84 (movz)
;;   |     pub fn movz(self: *Emitter, rd: Reg, imm: u16, hw: u2) Error!void {
;;   |         try self.emit(0xD2800000 | @as(u32, hw) << 21 | @as(u32, imm) << 5 | rd);
;;   |     }
;; --- src/jit/arm64_emitter.zig:88 (movk)
;;   |     pub fn movk(self: *Emitter, rd: Reg, imm: u16, hw: u2) Error!void {
;;   |         try self.emit(0xF2800000 | @as(u32, hw) << 21 | @as(u32, imm) << 5 | rd);
;;   |     }
;; --- src/jit/arm64_emitter.zig:92 (movn)
;;   |     pub fn movn(self: *Emitter, rd: Reg, imm: u16, hw: u2) Error!void {
;;   |         try self.emit(0x92800000 | @as(u32, hw) << 21 | @as(u32, imm) << 5 | rd);
;;   |     }
;; --- src/jit/arm64_emitter.zig:37 (invert)
;;   |     pub fn invert(self: Cond) Cond {
;;   |         return @fromBackingInt(@intCast(@backingInt(self) ^ 1));
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const rd (_ BitVec 5))
(declare-const imm (_ BitVec 16))
(declare-const hw (_ BitVec 2))
(declare-const cond (_ BitVec 4))
(define-fun enc_movz () (_ BitVec 32)
  (bvor #xd2800000 (bvor (bvshl ((_ zero_extend 30) hw) #x00000015)
                        (bvor (bvshl ((_ zero_extend 16) imm) #x00000005)
                              ((_ zero_extend 27) rd)))))
(define-fun enc_movk () (_ BitVec 32)
  (bvor #xf2800000 (bvor (bvshl ((_ zero_extend 30) hw) #x00000015)
                        (bvor (bvshl ((_ zero_extend 16) imm) #x00000005)
                              ((_ zero_extend 27) rd)))))
(define-fun enc_movn () (_ BitVec 32)
  (bvor #x92800000 (bvor (bvshl ((_ zero_extend 30) hw) #x00000015)
                        (bvor (bvshl ((_ zero_extend 16) imm) #x00000005)
                              ((_ zero_extend 27) rd)))))
(define-fun inv_cond ((c (_ BitVec 4))) (_ BitVec 4) (bvxor c #x1))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= ((_ extract 4 0) enc_movz) rd)
     (= ((_ extract 20 5) enc_movz) imm)
     (= ((_ extract 22 21) enc_movz) hw)
     (= ((_ extract 31 23) enc_movz) #b110100101)
     (= ((_ extract 4 0) enc_movk) rd)
     (= ((_ extract 20 5) enc_movk) imm)
     (= ((_ extract 22 21) enc_movk) hw)
     (= ((_ extract 31 23) enc_movk) #b111100101)
     (= ((_ extract 4 0) enc_movn) rd)
     (= ((_ extract 20 5) enc_movn) imm)
     (= ((_ extract 22 21) enc_movn) hw)
     (= ((_ extract 31 23) enc_movn) #b100100101)
     (= (inv_cond (inv_cond cond)) cond))))
(check-sat)
(exit)
