;; ==========================================================================
;; Theorem : fusion_push_mul_u64_fast_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 64-bit immediate `factor` and ALL 64-bit `t0` (representing any
;;   256-bit `top` with `(t1 | t2 | t3) == 0`):
;;   handlers_arithmetic_synthetic.push_mul_inline's u128 fast path
;;   `@as(u128, factor) * @as(u128, t0)` zero-extended to 256 bits
;;   equals exact 256-bit EVM `factor *% top`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/instructions/handlers_arithmetic_synthetic.zig:41 (push_mul_inline)
;;   |         pub fn push_mul_inline(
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
;;   |             N.before(self, .PUSH_MUL_INLINE, cursor, s, gas);
;;   | 
;;   |             const op_data = dispatch_opcode_data.getOpData(.PUSH_MUL_INLINE, Dispatch, Dispatch.Item, cursor);
;;   |             const factor: u64 = op_data.metadata.value;
;;   |             if (comptime WordType == u256) {
;;   |                 if ((t1 | t2 | t3) == 0) {
;;   |                     @branchHint(.likely);
;;   |                     s.set_top_unsafe(@as(u128, factor) * @as(u128, t0));
;;   |                     return N.next(self, .PUSH_MUL_INLINE, cursor, s, gas);
;;   |                 }
;;   |             }
;;   |             const top = s.peek_unsafe();
;;   |             s.set_top_unsafe(@as(WordType, @truncate(factor)) *% top);
;;   | 
;;   |             return N.next(self, .PUSH_MUL_INLINE, cursor, s, gas);
;;   |         }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const factor (_ BitVec 64))
(declare-const t0 (_ BitVec 64))
(define-fun top () Word ((_ zero_extend 192) t0))
(define-fun fast_mul () Word
  ((_ zero_extend 128) (bvmul ((_ zero_extend 64) factor) ((_ zero_extend 64) t0))))
(define-fun spec_mul () Word
  (bvmul ((_ zero_extend 192) factor) top))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (= fast_mul spec_mul)))
(check-sat)
(exit)
