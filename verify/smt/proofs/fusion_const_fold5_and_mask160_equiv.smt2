;; ==========================================================================
;; Theorem : fusion_const_fold5_and_mask160_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit push operands (c1, c2, c3) whose folded `PUSH c1; PUSH c2; PUSH c3;
;;   SHL/SHR; SUB` mask equals `2^160 - 1`, and ALL 3-word stacks: appending `AND` produces a stack
;;   bit-for-bit equal to CONST_FOLD5_AND_MASK160 (`maskAddressLimbs(tos)`).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/instructions/handlers_advanced_synthetic.zig:453 (const_fold5_and_mask160)
;;   |         pub fn const_fold5_and_mask160(
;;   |             self: *FrameType,
;;   |             cursor: [*]const Dispatch.Item,
;;   |             sp: [*]WordType,
;;   |             gas: FrameType.GasType,
;;   |             t0: u64,
;;   |             t1: u64,
;;   |             t2: u64,
;;   |             t3: u64,
;;   |         ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
;;   |             N.before(self, .CONST_FOLD5_AND_MASK160, cursor, N.StackView.init(sp, t0, t1, t2, t3), gas);
;;   |             const masked = fused_limb_ops.maskAddressLimbs(.{ t0, t1, t2, t3 });
;;   |             const s = N.StackView.init(sp, masked[0], masked[1], masked[2], masked[3]);
;;   |             return N.next(self, .CONST_FOLD5_AND_MASK160, cursor, s, gas);
;;   |         }
;; --- src/instructions/fused_limb_ops.zig:18 (maskAddressLimbs)
;;   | pub fn maskAddressLimbs(word: Limbs) Limbs {
;;   |     return .{ word[0], word[1], word[2] & address_limb2_mask, 0 };
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const c1 Word)
(declare-const c2 Word)
(declare-const c3 Word)
(declare-const isShl Bool)
(define-fun foldedMask () Word
  (bvsub (ite (bvuge c3 #x0000000000000000000000000000000000000000000000000000000000000100) #x0000000000000000000000000000000000000000000000000000000000000000 (ite isShl (bvshl c2 c3) (bvlshr c2 c3))) c1))
(declare-const s0 Word)
(declare-const s1 Word)
(declare-const s2 Word)
(define-fun t0 () (_ BitVec 64) ((_ extract 63 0) s2))
(define-fun t1 () (_ BitVec 64) ((_ extract 127 64) s2))
(define-fun t2 () (_ BitVec 64) ((_ extract 191 128) s2))
(define-fun t3 () (_ BitVec 64) ((_ extract 255 192) s2))
(define-fun m0 () (_ BitVec 64) t0)
(define-fun m1 () (_ BitVec 64) t1)
(define-fun m2 () (_ BitVec 64) (bvand t2 #x00000000ffffffff))
(define-fun m3 () (_ BitVec 64) #x0000000000000000)

;; ---- Hypotheses
; bytecode matcher requires folded == maxInt(u160)
(assert (= foldedMask #x000000000000000000000000ffffffffffffffffffffffffffffffffffffffff))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
    (= s0 s0)
    (= s1 s1)
    (= (bvand foldedMask s2) (concat m3 m2 m1 m0)))))
(check-sat)
(exit)
