;; ==========================================================================
;; Theorem : fusion_repeat_pack_meta_roundtrip
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL dup_n in 1..16 and ALL u32 count >= 2: packMeta encodes both losslessly
;;   in one u64 (`(zext(count) << 8) | zext(dup_n)`), and unpackDupN / unpackCount recover them.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/instructions/handlers_repeat_synthetic.zig:20 (packMeta)
;;   | pub inline fn packMeta(dup_n: u8, count: u32) u64 {
;;   |     invariant.assert(dup_n >= 1 and dup_n <= 16, "handlers_repeat_synthetic.packMeta: dup_n out of 1..16");
;;   |     invariant.assert(count >= 2, "handlers_repeat_synthetic.packMeta: count below 2");
;;   |     return (@as(u64, count) << 8) | dup_n;
;;   | }
;; --- src/instructions/handlers_repeat_synthetic.zig:27 (unpackDupN)
;;   | pub inline fn unpackDupN(meta: u64) u8 {
;;   |     return @truncate(meta & 0xFF);
;;   | }
;; --- src/instructions/handlers_repeat_synthetic.zig:32 (unpackCount)
;;   | pub inline fn unpackCount(meta: u64) u64 {
;;   |     return meta >> 8;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const dup_n (_ BitVec 8))
(declare-const count (_ BitVec 32))
(define-fun packed () (_ BitVec 64) (bvor (bvshl ((_ zero_extend 32) count) #x0000000000000008) ((_ zero_extend 56) dup_n)))
(define-fun got_n () (_ BitVec 8) ((_ extract 7 0) (bvand packed #x00000000000000ff)))
(define-fun got_c () (_ BitVec 64) (bvlshr packed #x0000000000000008))

;; ---- Hypotheses
; dup_n >= 1
(assert (bvuge dup_n #x01))
; dup_n <= 16
(assert (bvule dup_n #x10))
; count >= 2
(assert (bvuge count #x00000002))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
    (= got_n dup_n)
    (= got_c ((_ zero_extend 32) count)))))
(check-sat)
(exit)
