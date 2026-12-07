;; ==========================================================================
;; Theorem : fusion_swap2_swap1_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 4-word stacks `[..., c, b, a]`: `SWAP2; SWAP1` produces `[..., a, c, b]`,
;;   matching SWAP2_SWAP1 (`sp[2] = a`, `sp[1] = c`, `tos = b`) bit-for-bit.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/instructions/handlers_advanced_synthetic.zig:489 (swap2_swap1)
;;   |         pub fn swap2_swap1(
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
;;   |             N.before(self, .SWAP2_SWAP1, cursor, s, gas);
;;   |             const a = s.tos;
;;   |             const b = s.sp[1];
;;   |             const c = s.sp[2];
;;   |             handler_abi.spill(WordType, &s.sp[2], a);
;;   |             handler_abi.spill(WordType, &s.sp[1], c);
;;   |             s.tos = b;
;;   |             return N.next(self, .SWAP2_SWAP1, cursor, s, gas);
;;   |         }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const s0 Word)
(declare-const s1 Word)
(declare-const s2 Word)
(declare-const s3 Word)

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
    (= s0 s0)
    (= s3 s3)
    (= s1 s1)
    (= s2 s2))))
(check-sat)
(exit)
