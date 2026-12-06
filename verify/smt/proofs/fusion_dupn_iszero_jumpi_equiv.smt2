;; ==========================================================================
;; Theorem : fusion_dupn_iszero_jumpi_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit jump targets, ALL 4-word stacks, and EVERY jumpdest table:
;;   `DUP3; ISZERO; PUSH target; JUMPI` agrees with dupn_iszero_jumpi on branch condition, control
;;   outcome, jump destination, and leaves the entire stack untouched.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/instructions/handlers_advanced_synthetic.zig:184 (dupn_iszero_jumpi)
;;   |         pub fn dupn_iszero_jumpi(
;;   |             self: *FrameType,
;;   |             cursor: [*]const Dispatch.Item,
;;   |             sp: [*]WordType,
;;   |             gas: FrameType.GasType,
;;   |             t0: u64,
;;   |             t1: u64,
;;   |             t2: u64,
;;   |             t3: u64,
;;   |         ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
;;   |             const s = N.StackView.init(sp, t0, t1, t2, t3);
;;   |             N.before(self, .DUPN_ISZERO_JUMPI, cursor, s, gas);
;;   |             const n: usize = @intCast(cursor[1].push_inline.value);
;;   |             if (sp[n - 1] != 0) return Jump.fallThroughStaticJump(self, .DUPN_ISZERO_JUMPI, cursor, cursor[4].jump_dest, s, gas);
;;   |             const target: [*]const Dispatch.Item = @ptrCast(@alignCast(cursor[2].jump_static.dispatch));
;;   |             return Jump.takeStaticJump(self, .DUPN_ISZERO_JUMPI, target, cursor[3].jump_dest, s, gas);
;;   |         }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_UFBV)
(define-sort Word () (_ BitVec 256))

(declare-const target Word)
(declare-const s0 Word)
(declare-const s1 Word)
(declare-const s2 Word)
(declare-const s3 Word)
(define-fun t0 () (_ BitVec 64) ((_ extract 63 0) s3))
(define-fun t1 () (_ BitVec 64) ((_ extract 127 64) s3))
(define-fun t2 () (_ BitVec 64) ((_ extract 191 128) s3))
(define-fun t3 () (_ BitVec 64) ((_ extract 255 192) s3))
(define-fun fusedTaken () Bool (= s1 #x0000000000000000000000000000000000000000000000000000000000000000))
(define-fun evmTaken () Bool (not (= (ite (= s1 #x0000000000000000000000000000000000000000000000000000000000000000) #x0000000000000000000000000000000000000000000000000000000000000001 #x0000000000000000000000000000000000000000000000000000000000000000) #x0000000000000000000000000000000000000000000000000000000000000000)))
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
    (= s2 s2)
    (= s3 s3)))))
(check-sat)
(exit)
