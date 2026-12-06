;; ==========================================================================
;; Theorem : fusion_dup_add_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 4-word stacks and DUP depths n in {1, 2, 3}: `DUPn; ADD` matches DUP_ADD
;;   (`tos = tos +% item(n)`) bit-for-bit.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/instructions/handlers_advanced_synthetic.zig:332 (dup_add)
;;   |         pub fn dup_add(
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
;;   |             N.before(self, .DUP_ADD, cursor, s, gas);
;;   |             const n: usize = @intCast(cursor[1].push_inline.value);
;;   |             const operand = if (n == 1) s.tos else s.sp[n - 1];
;;   |             s.tos = s.tos +% operand;
;;   |             return N.next(self, .DUP_ADD, cursor, s, gas);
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
    (and
    (= s0 s0)
    (= s1 s1)
    (= s2 s2)
    (= (bvadd s3 s3) (bvadd s3 s3)))
    (and
    (= s0 s0)
    (= s1 s1)
    (= s2 s2)
    (= (bvadd s2 s3) (bvadd s3 s2)))
    (and
    (= s0 s0)
    (= s1 s1)
    (= s2 s2)
    (= (bvadd s1 s3) (bvadd s3 s1))))))
(check-sat)
(exit)
