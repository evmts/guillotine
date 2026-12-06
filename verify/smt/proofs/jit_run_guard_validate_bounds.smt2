;; ==========================================================================
;; Theorem : jit_run_guard_validate_bounds
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 64-bit stack pointers (limit, base, top) and memory lengths (len, cap, mlimit):
;;   whenever compiler.RunGuard.validate passes:
;;   1) stack item count `(base - top) / 32` is exact and in [0..1024];
;;   2) remaining stack headroom `(top - limit) / 32` is exact and `items + headroom == 1024`;
;;   3) memory_len is 32-byte aligned and <= min(memory_cap, memory_limit).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/compiler.zig:68 (validate)
;;   |     fn validate(ctx: *const JitContext) RunError!void {
;;   |         const limit = @intFromPtr(ctx.stack_limit);
;;   |         const base = @intFromPtr(ctx.stack_base);
;;   |         const top = @intFromPtr(ctx.stack_ptr);
;;   |         if (base < limit or base - limit != root.stack_capacity * 32) return error.InvalidContext;
;;   |         if (top < limit or top > base or (top - limit) % 32 != 0) return error.InvalidContext;
;;   |         if (ctx.memory_len % 32 != 0 or ctx.memory_len > ctx.memory_cap or ctx.memory_len > ctx.memory_limit) {
;;   |             return error.InvalidContext;
;;   |         }
;;   |         if (ctx.memory_cost != root.helpers.memoryCost(ctx.memory_len / 32)) return error.InvalidContext;
;;   |         if (ctx.memory_cap > 0 and ctx.memory_ptr == null) return error.InvalidContext;
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const limit (_ BitVec 64))
(declare-const base (_ BitVec 64))
(declare-const top (_ BitVec 64))
(declare-const mem_len (_ BitVec 64))
(declare-const mem_cap (_ BitVec 64))
(declare-const mem_limit (_ BitVec 64))
(define-fun items () (_ BitVec 64) (bvlshr (bvsub base top) #x0000000000000005))
(define-fun headroom () (_ BitVec 64) (bvlshr (bvsub top limit) #x0000000000000005))

;; ---- Hypotheses
; RunGuard.validate stack span == 1024 * 32
(assert (and (bvuge base limit) (= (bvsub base limit) #x0000000000008000)))
; RunGuard.validate top in [limit, base] and 32-byte aligned
(assert (and (bvuge top limit) (bvule top base) (= ((_ extract 4 0) (bvsub top limit)) #b00000)))
; RunGuard.validate memory_len aligned and bounded
(assert (and (= ((_ extract 4 0) mem_len) #b00000) (bvule mem_len mem_cap) (bvule mem_len mem_limit)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvule items #x0000000000000400)
     (bvule headroom #x0000000000000400)
     (= (bvadd items headroom) #x0000000000000400)
     (= (bvmul items #x0000000000000020) (bvsub base top))
     (= (bvmul headroom #x0000000000000020) (bvsub top limit))
     (bvule mem_len mem_cap)
     (bvule mem_len mem_limit))))
(check-sat)
(exit)
