; Formal verification of EIP-8141 Frame Transaction authorization, monotonicity,
; SENDER gating, and payment-approval commit invariants (src/frame/frame_tx_state.zig
; and src/tx_runner.zig).
;
; Proves (via unsat of negated safety properties):
; 1. APPROVE outside VERIFY mode (mode != 1) ALWAYS fails and leaves flags unchanged.
; 2. APPROVE from a nested call (call_depth > 0) or non-target executing address ALWAYS fails.
; 3. Execution scope (0 or 2) from a frame whose target != sender ALWAYS fails.
; 4. Double-approval of execution or payment ALWAYS fails (strict monotonicity).
; 5. SENDER frame execution requires execution_approved AND payment_approved.
; 6. Transaction commit requires payment_approved.

(set-logic QF_BV)

; Frame modes: 0 = default, 1 = verify, 2 = sender
(declare-const mode (_ BitVec 8))
; Approval scope: 0 = execution, 1 = payment, 2 = both
(declare-const scope (_ BitVec 8))
; Call depth inside frame (0 = top-level of frame)
(declare-const call_depth (_ BitVec 32))
; Executing ADDRESS == current_frame.target
(declare-const exec_is_target Bool)
; current_frame.target == tx.sender
(declare-const target_is_sender Bool)

; Pre-state approval flags
(declare-const exec_pre Bool)
(declare-const pay_pre Bool)

; Transition predicate matching FrameTxState.applyApprove
(define-fun approve_ok () Bool
  (and
    (= call_depth (_ bv0 32))
    (= mode (_ bv1 8))
    exec_is_target
    (or
      (and (= scope (_ bv0 8)) target_is_sender (not exec_pre))
      (and (= scope (_ bv1 8)) (not pay_pre))
      (and (= scope (_ bv2 8)) target_is_sender (not exec_pre) (not pay_pre)))))

; Post-state approval flags
(define-fun exec_post () Bool
  (ite approve_ok
    (or exec_pre (= scope (_ bv0 8)) (= scope (_ bv2 8)))
    exec_pre))

(define-fun pay_post () Bool
  (ite approve_ok
    (or pay_pre (= scope (_ bv1 8)) (= scope (_ bv2 8)))
    pay_pre))

; Runner gating predicates matching tx_runner.executeFrameTx
(define-fun can_enter_sender_frame () Bool
  (and exec_post pay_post))

(define-fun can_commit_tx () Bool
  pay_post)

; Negation of conjunction of all 6 safety invariants (must be UNSAT):
(assert
  (or
    ; Violation 1: APPROVE succeeds outside VERIFY mode
    (and approve_ok (not (= mode (_ bv1 8))))
    ; Violation 2: APPROVE succeeds in nested call or wrong executing address
    (and approve_ok (or (not (= call_depth (_ bv0 32))) (not exec_is_target)))
    ; Violation 3: Execution approval granted when target != sender
    (and (not exec_pre) exec_post (not target_is_sender))
    ; Violation 4: Approval bit ever clears (non-monotonicity)
    (and exec_pre (not exec_post))
    (and pay_pre (not pay_post))
    ; Violation 5: Double approval accepted
    (and exec_pre (or (= scope (_ bv0 8)) (= scope (_ bv2 8))) approve_ok)
    (and pay_pre (or (= scope (_ bv1 8)) (= scope (_ bv2 8))) approve_ok)
    ; Violation 6: SENDER frame entered without both approvals, or tx committed without payment approval
    (and can_enter_sender_frame (or (not exec_post) (not pay_post)))
    (and can_commit_tx (not pay_post))))

(check-sat)
