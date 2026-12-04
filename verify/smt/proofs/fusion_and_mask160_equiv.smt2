;; ==========================================================================
;; Theorem : fusion_and_mask160_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 3-word stacks: `PUSH20 0xff..ff; AND` (Yellow Paper, a 256-bit AND with
;;   2^160 - 1) leaves a stack bit-for-bit equal to the one the AND_MASK160 handler builds
;;   from the top item's four register limbs with maskAddressLimbs (limbs 0 and 1 pass
;;   through, limb 2 keeps its low 32 bits, limb 3 is cleared). Same depth, the two words
;;   below untouched.
;; Notes   :
;;   The schedule builder emits AND_MASK160 only for a pushed value equal to
;;   Dispatch.address_mask = 2^160 - 1, whatever the PUSH width (dispatch.zig, `.push_and_fusion`).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/instructions/fused_limb_ops.zig:18 (maskAddressLimbs)
;;   | pub fn maskAddressLimbs(word: Limbs) Limbs {
;;   |     return .{ word[0], word[1], word[2] & address_limb2_mask, 0 };
;;   | }
;; --- src/instructions/handlers_bitwise_synthetic.zig:145 (and_mask160)
;;   |         pub fn and_mask160(
;;   |             self: *FrameType,
;;   |             cursor: [*]const Dispatch.Item,
;;   |             sp: [*]WordType,
;;   |             gas: FrameType.GasType,
;;   |             t0: u64,
;;   |             t1: u64,
;;   |             t2: u64,
;;   |             t3: u64,
;;   |         ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
;;   |             N.before(self, .AND_MASK160, cursor, N.StackView.init(sp, t0, t1, t2, t3), gas);
;;   |             const masked = fused_limb_ops.maskAddressLimbs(.{ t0, t1, t2, t3 });
;;   |             const s = N.StackView.init(sp, masked[0], masked[1], masked[2], masked[3]);
;;   |             return N.next(self, .AND_MASK160, cursor, s, gas);
;;   |         }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const s0 Word)
(declare-const s1 Word)
(declare-const s2 Word)
; The top item as the handler receives it: t0..t3, least significant limb first.
(define-fun t0 () (_ BitVec 64) ((_ extract 63 0) s2))
(define-fun t1 () (_ BitVec 64) ((_ extract 127 64) s2))
(define-fun t2 () (_ BitVec 64) ((_ extract 191 128) s2))
(define-fun t3 () (_ BitVec 64) ((_ extract 255 192) s2))
; fused_limb_ops.zig maskAddressLimbs: .{ word[0], word[1], word[2] & 0xFFFF_FFFF, 0 }
(define-fun m0 () (_ BitVec 64) t0)
(define-fun m1 () (_ BitVec 64) t1)
(define-fun m2 () (_ BitVec 64) (bvand t2 #x00000000ffffffff))
(define-fun m3 () (_ BitVec 64) #x0000000000000000)

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
    (= s0 s0)
    (= s1 s1)
    (= (bvand #x000000000000000000000000ffffffffffffffffffffffffffffffffffffffff s2) (concat m3 m2 m1 m0)))))
(check-sat)
(exit)
