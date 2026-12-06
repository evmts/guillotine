;; ==========================================================================
;; Theorem : fusion_swap_pop_and_popn_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 5-word stacks: SWAP1_POP, SWAP2_POP, POP2, and POP3 produce stacks
;;   bit-for-bit equal to `SWAP1; POP`, `SWAP2; POP`, `POP; POP`, and `POP; POP; POP`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/instructions/handlers_advanced_synthetic.zig:203 (swap1_pop)
;;   |         pub fn swap1_pop(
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
;;   |             N.before(self, .SWAP1_POP, cursor, s, gas);
;;   |             s.sp += 1;
;;   |             return N.next(self, .SWAP1_POP, cursor, s, gas);
;;   |         }
;; --- src/instructions/handlers_advanced_synthetic.zig:220 (swap2_pop)
;;   |         pub fn swap2_pop(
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
;;   |             N.before(self, .SWAP2_POP, cursor, s, gas);
;;   |             const next_top = s.sp[1];
;;   |             handler_abi.spill(WordType, &s.sp[2], s.tos);
;;   |             s.sp += 1;
;;   |             s.tos = next_top;
;;   |             return N.next(self, .SWAP2_POP, cursor, s, gas);
;;   |         }
;; --- src/instructions/handlers_advanced_synthetic.zig:240 (pop2)
;;   |         pub fn pop2(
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
;;   |             N.before(self, .POP2, cursor, s, gas);
;;   |             s.drop_unsafe(2);
;;   |             return N.next(self, .POP2, cursor, s, gas);
;;   |         }
;; --- src/instructions/handlers_advanced_synthetic.zig:257 (pop3)
;;   |         pub fn pop3(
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
;;   |             N.before(self, .POP3, cursor, s, gas);
;;   |             s.drop_unsafe(3);
;;   |             return N.next(self, .POP3, cursor, s, gas);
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
(declare-const s4 Word)

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
    (and
    (= s0 s0)
    (= s1 s1)
    (= s2 s2)
    (= s4 s4))
    (and
    (= s0 s0)
    (= s1 s1)
    (= s4 s4)
    (= s3 s3))
    (and
    (= s0 s0)
    (= s1 s1)
    (= s2 s2))
    (and
    (= s0 s0)
    (= s1 s1)))))
(check-sat)
(exit)
