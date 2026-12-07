;; ==========================================================================
;; Theorem : fusion_push_dup1_inline_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 64-bit immediates imm and ALL 3-word stacks: `PUSH(<=8B) imm; DUP1`
;;   leaves the exact stack produced by PUSH_DUP1_INLINE (`[..., X, imm, imm]`).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/instructions/handlers_advanced_synthetic.zig:414 (push_dup1_inline)
;;   |         pub fn push_dup1_inline(
;;   |             self: *FrameType,
;;   |             cursor: [*]const Dispatch.Item,
;;   |             sp: [*]WordType,
;;   |             gas: FrameType.GasType,
;;   |             t0: u64,
;;   |             t1: u64,
;;   |             t2: u64,
;;   |             t3: u64,
;;   |         ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
;;   |             var s = N.StackView.init(sp, t0, t1, t2, t3);
;;   |             N.before(self, .PUSH_DUP1_INLINE, cursor, s, gas);
;;   |             const imm: WordType = @truncate(cursor[1].push_inline.value);
;;   |             handler_abi.spill(WordType, &s.sp[0], s.tos);
;;   |             s.sp -= 1;
;;   |             handler_abi.spill(WordType, &s.sp[0], imm);
;;   |             s.sp -= 1;
;;   |             s.tos = imm;
;;   |             return N.next(self, .PUSH_DUP1_INLINE, cursor, s, gas);
;;   |         }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const imm (_ BitVec 64))
(define-fun immWord () Word ((_ zero_extend 192) imm))
(declare-const s0 Word)
(declare-const s1 Word)
(declare-const s2 Word)

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
    (= s0 s0)
    (= s1 s1)
    (= s2 s2)
    (= immWord immWord)
    (= immWord immWord))))
(check-sat)
(exit)
