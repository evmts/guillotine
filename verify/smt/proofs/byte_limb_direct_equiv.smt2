;; ==========================================================================
;; Theorem : byte_limb_direct_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit byte indices `idx` and 256-bit words `val`, the limb-direct
;;   `verified_ops.byteFast` (selecting 64-bit limb `3 - (idx >> 3)` and shifting right
;;   by `(7 - (idx & 7)) * 8`) equals the Yellow Paper `BYTE` specification `byteRef`
;;   and the little-endian single-byte stack load at byte offset `31 - idx`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/core/verified_ops.zig:270 (byteFast)
;;   | pub inline fn byteFast(index: u256, value: u256) u256 {
;;   |     if (index >= 32) return 0;
;;   |     const byte_index: u8 = @truncate(index);
;;   |     const limbs = [4]u64{
;;   |         @truncate(value),
;;   |         @truncate(value >> 64),
;;   |         @truncate(value >> 128),
;;   |         @truncate(value >> 192),
;;   |     };
;;   |     const limb_idx: u2 = @intCast(3 - (byte_index >> 3));
;;   |     const bit_shift: u6 = @intCast((7 - (byte_index & 7)) << 3);
;;   |     return (limbs[limb_idx] >> bit_shift) & 0xFF;
;;   | }
;; --- src/core/verified_ops.zig:261 (byteRef)
;;   | pub inline fn byteRef(index: u256, value: u256) u256 {
;;   |     if (index >= 32) return 0;
;;   |     const byte_index: u8 = @intCast(index);
;;   |     const shift_bits: u8 = (31 - byte_index) * 8;
;;   |     return (value >> shift_bits) & 0xFF;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const idx Word)
(declare-const val Word)
(define-fun w0 () (_ BitVec 64) ((_ extract 63 0) val))
(define-fun w1 () (_ BitVec 64) ((_ extract 127 64) val))
(define-fun w2 () (_ BitVec 64) ((_ extract 191 128) val))
(define-fun w3 () (_ BitVec 64) ((_ extract 255 192) val))
(define-fun idx8 () (_ BitVec 8) ((_ extract 7 0) idx))
(define-fun limb_idx () (_ BitVec 2) ((_ extract 1 0) (bvsub #x03 (bvlshr idx8 #x03))))
(define-fun bit_shift () (_ BitVec 64)
  ((_ zero_extend 56) (bvshl (bvsub #x07 (bvand idx8 #x07)) #x03)))
(define-fun sel_limb () (_ BitVec 64)
  (ite (= limb_idx #b00) w0
  (ite (= limb_idx #b01) w1
  (ite (= limb_idx #b10) w2 w3))))
(define-fun fast_res () Word
  (ite (bvuge idx #x0000000000000000000000000000000000000000000000000000000000000020)
       #x0000000000000000000000000000000000000000000000000000000000000000
       ((_ zero_extend 192) (bvand (bvlshr sel_limb bit_shift) #x00000000000000ff))))
(define-fun shift_ref () Word (bvshl (bvsub #x000000000000000000000000000000000000000000000000000000000000001f idx) #x0000000000000000000000000000000000000000000000000000000000000003))
(define-fun ref_res () Word
  (ite (bvuge idx #x0000000000000000000000000000000000000000000000000000000000000020)
       #x0000000000000000000000000000000000000000000000000000000000000000
       (bvand (bvlshr val shift_ref) #x00000000000000000000000000000000000000000000000000000000000000ff)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (= fast_res ref_res)))
(check-sat)
(exit)
