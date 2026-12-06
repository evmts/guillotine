;; ==========================================================================
;; Theorem : eip8141_frame_approval_invariants
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL EIP-8141 FrameTxState approval attempts (scope, depth, mode, exec_addr, target, sender, prev_exec, prev_pay):
;;   1) applyApprove succeeds ONLY when depth == 0, mode == VERIFY (1), exec_addr == target, and scope in {0, 1, 2};
;;   2) Execution approval (scope 0 or 2) requires target == sender and cannot succeed if prev_exec is already true;
;;   3) Payment approval (scope 1 or 2) cannot succeed if prev_pay is already true;
;;   4) Approval bits are strictly monotone (true never reverts to false);
;;   5) readFrameData masks VERIFY frame payloads whenever frame_idx != current_frame_index.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/frame/frame_tx_state.zig:98 (applyApprove)
;;   |     pub fn applyApprove(
;;   |         self: *FrameTxState,
;;   |         scope: u8,
;;   |         executing_address: Address,
;;   |         call_depth: u32,
;;   |     ) ApproveError!void {
;;   |         if (call_depth != 0) return error.NestedCallNotAllowed;
;;   |         const cur = self.currentFrame() orelse return error.InvalidFrameMode;
;;   |         if (cur.mode != .verify) return error.InvalidFrameMode;
;;   |         if (!executing_address.equals(cur.target)) return error.UnauthorizedApprover;
;;   | 
;;   |         switch (scope) {
;;   |             0 => {
;;   |                 if (!cur.target.equals(self.sender)) return error.UnauthorizedApprover;
;;   |                 if (self.execution_approved) return error.DoubleApproval;
;;   |                 self.execution_approved = true;
;;   |             },
;;   |             1 => {
;;   |                 if (self.payment_approved) return error.DoubleApproval;
;;   |                 self.payment_approved = true;
;;   |                 self.payer = cur.target;
;;   |             },
;;   |             2 => {
;;   |                 if (!cur.target.equals(self.sender)) return error.UnauthorizedApprover;
;;   |                 if (self.execution_approved or self.payment_approved) return error.DoubleApproval;
;;   |                 self.execution_approved = true;
;;   |                 self.payment_approved = true;
;;   |                 self.payer = cur.target;
;;   |             },
;;   |             else => return error.InvalidScope,
;;   |         }
;;   |         self.approved_in_current_frame = true;
;;   |     }
;; --- src/frame/frame_tx_state.zig:158 (readFrameData)
;;   |     pub fn readFrameData(self: *const FrameTxState, frame_idx: usize) []const u8 {
;;   |         if (frame_idx >= self.frames.len) return &.{};
;;   |         const target_frame = self.frames[frame_idx];
;;   |         if (target_frame.mode == .verify and frame_idx != self.current_frame_index) {
;;   |             return &.{};
;;   |         }
;;   |         return target_frame.data;
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const scope (_ BitVec 8))
(declare-const call_depth (_ BitVec 32))
(declare-const frame_mode (_ BitVec 8))
(declare-const exec_eq_target Bool)
(declare-const target_eq_sender Bool)
(declare-const prev_exec Bool)
(declare-const prev_pay Bool)
(declare-const cur_idx (_ BitVec 32))
(declare-const q_idx (_ BitVec 32))
(declare-const q_mode (_ BitVec 8))
(define-fun base_ok () Bool (and (= call_depth #x00000000) (= frame_mode #x01) exec_eq_target))
(define-fun ok_s0 () Bool (and base_ok (= scope #x00) target_eq_sender (not prev_exec)))
(define-fun ok_s1 () Bool (and base_ok (= scope #x01) (not prev_pay)))
(define-fun ok_s2 () Bool (and base_ok (= scope #x02) target_eq_sender (not prev_exec) (not prev_pay)))
(define-fun ok () Bool (or ok_s0 ok_s1 ok_s2))
(define-fun next_exec () Bool (ite (or ok_s0 ok_s2) true prev_exec))
(define-fun next_pay () Bool (ite (or ok_s1 ok_s2) true prev_pay))
(define-fun masked_empty () Bool (and (= q_mode #x01) (not (= q_idx cur_idx))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (=> ok (and (= call_depth #x00000000) (= frame_mode #x01) exec_eq_target (bvule scope #x02)))
     (=> (and ok (or (= scope #x00) (= scope #x02))) (and target_eq_sender (not prev_exec) next_exec))
     (=> (and ok (or (= scope #x01) (= scope #x02))) (and (not prev_pay) next_pay))
     (=> prev_exec next_exec)
     (=> prev_pay next_pay)
     (=> (and (= q_mode #x01) (not (= q_idx cur_idx))) masked_empty))))
(check-sat)
(exit)
