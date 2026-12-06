;; ==========================================================================
;; Theorem : fusion_iszero_iszero_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 3-word stacks: `ISZERO; ISZERO` matches ISZERO_ISZERO
;;   (`(t0 | t1 | t2 | t3) != 0 ? 1 : 0`) bit-for-bit.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/instructions/handlers_advanced_synthetic.zig:351 (iszero_iszero)
;;   |         pub fn iszero_iszero(
;;   |             self: *FrameType,
;;   |             cursor: [*]const Dispatch.Item,
;;   |             sp: [*]WordType,
;;   |             gas: FrameType.GasType,
;;   |             t0: u64,
;;   |             t1: u64,
;;   |             t2: u64,
;;   |             t3: u64,
;;   |         ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
;;   |             N.before(self, .ISZERO_ISZERO, cursor, N.StackView.init(sp, t0, t1, t2, t3), gas);
;;   |             const nonzero: u64 = @intFromBool((t0 | t1 | t2 | t3) != 0);
;;   |             return N.next(self, .ISZERO_ISZERO, cursor, N.StackView.init(sp, nonzero, 0, 0, 0), gas);
;;   |         }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const s0 Word)
(declare-const s1 Word)
(declare-const s2 Word)
(define-fun t0 () (_ BitVec 64) ((_ extract 63 0) s2))
(define-fun t1 () (_ BitVec 64) ((_ extract 127 64) s2))
(define-fun t2 () (_ BitVec 64) ((_ extract 191 128) s2))
(define-fun t3 () (_ BitVec 64) ((_ extract 255 192) s2))
(define-fun fusedBool () Word (ite (not (= (bvor (bvor t0 t1) (bvor t2 t3)) #x0000000000000000)) #x0000000000000000000000000000000000000000000000000000000000000001 #x0000000000000000000000000000000000000000000000000000000000000000))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
    (= s0 s0)
    (= s1 s1)
    (= (ite (= (ite (= s2 #x0000000000000000000000000000000000000000000000000000000000000000) #x0000000000000000000000000000000000000000000000000000000000000001 #x0000000000000000000000000000000000000000000000000000000000000000) #x0000000000000000000000000000000000000000000000000000000000000000) #x0000000000000000000000000000000000000000000000000000000000000001 #x0000000000000000000000000000000000000000000000000000000000000000) fusedBool))))
(check-sat)
(exit)
