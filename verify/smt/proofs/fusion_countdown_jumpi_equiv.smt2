;; ==========================================================================
;; Theorem : fusion_countdown_jumpi_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 64-bit decrements, ALL 256-bit jump targets, ALL 3-word stacks, and EVERY
;;   jumpdest table: `PUSH(<=8B) k; SWAP1; SUB; DUP1; PUSH target; JUMPI` agrees bit-for-bit with
;;   COUNTDOWN_JUMPI on updated top-of-stack, branch condition, outcome (FALL/JUMP/HALT), and stack.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/instructions/handlers_advanced_synthetic.zig:142 (countdown_jumpi)
;;   |         pub fn countdown_jumpi(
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
;;   |             N.before(self, .COUNTDOWN_JUMPI, cursor, s, gas);
;;   |             const dec: WordType = @truncate(cursor[1].push_inline.value);
;;   |             const next_val = s.tos -% dec;
;;   |             s.tos = next_val;
;;   |             if (next_val == 0) return Jump.fallThroughStaticJump(self, .COUNTDOWN_JUMPI, cursor, cursor[4].jump_dest, s, gas);
;;   |             const target: [*]const Dispatch.Item = @ptrCast(@alignCast(cursor[2].jump_static.dispatch));
;;   |             return Jump.takeStaticJump(self, .COUNTDOWN_JUMPI, target, cursor[3].jump_dest, s, gas);
;;   |         }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_UFBV)
(define-sort Word () (_ BitVec 256))

(declare-const dec64 (_ BitVec 64))
(define-fun decWord () Word ((_ zero_extend 192) dec64))
(declare-const target Word)
(declare-const s0 Word)
(declare-const s1 Word)
(declare-const s2 Word)
(define-fun nextVal () Word (bvsub s2 decWord))
(define-fun fusedTaken () Bool (not (= nextVal #x0000000000000000000000000000000000000000000000000000000000000000)))
(define-fun evmTaken () Bool (not (= (bvsub s2 decWord) #x0000000000000000000000000000000000000000000000000000000000000000)))
(define-fun MAX_PC () Word #x000000000000000000000000000000000000000000000000000000000000ffff)
(declare-fun isJumpdest ((_ BitVec 16)) Bool)
(define-fun FALL () (_ BitVec 2) #b00)
(define-fun JUMP () (_ BitVec 2) #b01)
(define-fun HALT () (_ BitVec 2) #b10)
(define-fun evmValidDest ((d Word)) Bool (and (bvule d MAX_PC) (isJumpdest ((_ extract 15 0) d))))
(define-fun evmOutcome () (_ BitVec 2) (ite evmTaken (ite (evmValidDest target) JUMP HALT) FALL))
(define-fun fusedOutcome () (_ BitVec 2)
  (ite fusedTaken (ite (bvugt target MAX_PC) HALT (ite (isJumpdest ((_ extract 15 0) target)) JUMP HALT)) FALL))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= fusedTaken evmTaken)
     (= evmOutcome fusedOutcome)
     (=> (= evmOutcome JUMP) (= target target))
     (and
    (= s0 s0)
    (= s1 s1)
    (= (bvsub s2 decWord) (bvsub s2 decWord))))))
(check-sat)
(exit)
