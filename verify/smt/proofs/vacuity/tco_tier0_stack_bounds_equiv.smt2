;; ==========================================================================
;; Theorem : tco_tier0_stack_bounds_equiv  [VACUITY CHECK]
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL valid EVM stack states (depth in 0..1024, word_size = 32, need in 0..17, grow in 0..1):
;;   tco_tier0.underflows (pointer difference `stack_base - sp < need * 32`) is exact iff `depth < need`,
;;   and tco_tier0.overflows (`sp <= stack_limit` when grow == 1) is exact iff `depth == 1024` (depth + 1 > 1024).
;; This file asserts ONLY the hypotheses. Expected `sat`: the hypotheses
;; are consistent, so the companion `unsat` proof is not vacuous.
;; Modeled Zig source:
;; --- src/frame/tco_tier0.zig:178 (underflows)
;;   |         inline fn underflows(comptime op: u8, ctx: *Context, sp: [*]Word) bool {
;;   |             const need_bytes = comptime @as(usize, op_table[op].need) * @sizeOf(Word);
;;   |             if (comptime need_bytes == 0) return false;
;;   |             return @intFromPtr(ctx.stack_base) - @intFromPtr(sp) < need_bytes;
;;   |         }
;; --- src/frame/tco_tier0.zig:184 (overflows)
;;   |         inline fn overflows(comptime op: u8, ctx: *Context, sp: [*]Word) bool {
;;   |             if (comptime op_table[op].grow == 0) return false;
;;   |             return @intFromPtr(sp) <= @intFromPtr(ctx.stack_limit);
;;   |         }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status sat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const limit_addr (_ BitVec 64))
(declare-const depth (_ BitVec 64))
(declare-const need (_ BitVec 64))
(define-fun base_addr () (_ BitVec 64) (bvadd limit_addr #x0000000000008000))
(define-fun sp_addr () (_ BitVec 64) (bvsub base_addr (bvshl depth #x0000000000000005)))
(define-fun ptr_underflow () Bool (bvult (bvsub base_addr sp_addr) (bvshl need #x0000000000000005)))
(define-fun ptr_overflow () Bool (bvule sp_addr limit_addr))

;; ---- Hypotheses
; stack buffer does not wrap 64-bit address space
(assert (bvule limit_addr #xffffffffffff0000))
; valid stack depth 0..1024
(assert (bvule depth #x0000000000000400))
; valid opcode need 0..17
(assert (bvule need #x0000000000000011))

(check-sat)
(exit)
