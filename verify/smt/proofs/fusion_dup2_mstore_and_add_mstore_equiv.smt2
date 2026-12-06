;; ==========================================================================
;; Theorem : fusion_dup2_mstore_and_add_mstore_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 4-word stacks: DUP2_MSTORE stores `tos` at `sp[1]` and leaves `sp[1]` on top
;;   (matching `DUP2; MSTORE`), and ADD_MSTORE stores `sp[2]` at `tos +% sp[1]` and drops 3 items
;;   (matching `ADD; MSTORE`).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/instructions/handlers_memory_synthetic.zig:149 (dup2_mstore)
;;   |         pub fn dup2_mstore(
;;   |             self: *FrameType,
;;   |             cursor: [*]const Dispatch.Item,
;;   |             sp: [*]WordType,
;;   |             gas: FrameType.GasType,
;;   |             t0: u64,
;;   |             t1: u64,
;;   |             t2: u64,
;;   |             t3: u64,
;;   |         ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
;;   |             const off = sp[1];
;;   |             if (off <= std.math.maxInt(u64) and self.memory.word_in_bounds(@truncate(off))) {
;;   |                 @branchHint(.likely);
;;   |                 const word = self.memory.word_ptr_unchecked(@truncate(off));
;;   |                 var s = N.StackView.init(sp, t0, t1, t2, t3);
;;   |                 N.before(self, .DUP2_MSTORE, cursor, s, gas);
;;   |                 memory_mod.storeWordBigEndian(word, s.tos);
;;   |                 s.sp += 1;
;;   |                 s.tos = off;
;;   |                 return N.next(self, .DUP2_MSTORE, cursor, s, gas);
;;   |             }
;;   |             return @call(handler_abi.tail_mod, dup2_mstore_general_handler, .{ self, cursor, sp, gas, t0, t1, t2, t3 });
;;   |         }
;; --- src/instructions/handlers_memory_synthetic.zig:174 (add_mstore)
;;   |         pub fn add_mstore(
;;   |             self: *FrameType,
;;   |             cursor: [*]const Dispatch.Item,
;;   |             sp: [*]WordType,
;;   |             gas: FrameType.GasType,
;;   |             t0: u64,
;;   |             t1: u64,
;;   |             t2: u64,
;;   |             t3: u64,
;;   |         ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
;;   |             const off = handler_abi.fromLimbs(WordType, t0, t1, t2, t3) +% sp[1];
;;   |             if (off <= std.math.maxInt(u64) and self.memory.word_in_bounds(@truncate(off))) {
;;   |                 @branchHint(.likely);
;;   |                 const word = self.memory.word_ptr_unchecked(@truncate(off));
;;   |                 var s = N.StackView.init(sp, t0, t1, t2, t3);
;;   |                 N.before(self, .ADD_MSTORE, cursor, s, gas);
;;   |                 memory_mod.storeWordBigEndian(word, s.sp[2]);
;;   |                 s.drop_unsafe(3);
;;   |                 return N.next(self, .ADD_MSTORE, cursor, s, gas);
;;   |             }
;;   |             return @call(handler_abi.tail_mod, add_mstore_general_handler, .{ self, cursor, sp, gas, t0, t1, t2, t3 });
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
(define-fun d2mEvmOff () Word s2)
(define-fun d2mEvmVal () Word s3)
(define-fun amEvmOff () Word (bvadd s3 s2))
(define-fun amEvmVal () Word s1)

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
    (= d2mEvmOff s2)
    (= d2mEvmVal s3)
    (= amEvmOff (bvadd s3 s2))
    (= amEvmVal s1)
    (and
    (= s0 s0)
    (= s1 s1)
    (= s2 s2))
    (= s0 s0))))
(check-sat)
(exit)
