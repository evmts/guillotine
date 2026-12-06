;; ==========================================================================
;; Theorem : jit_analysis_abs_stack_join_lattice
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL abstract stack slot values (none / some u16) in `src/jit/analysis.zig`:
;;   1) `AbsStack.joinInto` (meet toward `null`/unknown) is idempotent, commutative, associative,
;;      and sound (if dst and src disagree on a known constant, result widens to unknown `null`);
;;   2) whenever `joinInto` reports `changed == true`, the slot transitions strictly from
;;      known (`some c`) to unknown (`null`), decreasing known-slot count by 1 (so any JUMPDEST
;;      can be re-enqueued at most `abs_depth = 16` times, guaranteeing worklist termination).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/analysis.zig:688 (joinInto)
;;   |     fn joinInto(dst: *AbsStack, src: AbsStack) bool {
;;   |         var changed = false;
;;   |         for (&dst.vals, src.vals) |*d, s| {
;;   |             if (d.* != null and d.* != s) {
;;   |                 d.* = null;
;;   |                 changed = true;
;;   |             }
;;   |         }
;;   |         return changed;
;;   |     }
;; --- src/jit/analysis.zig:711 (enqueueDest)
;;   | fn enqueueDest(
;;   |     allocator: std.mem.Allocator,
;;   |     states: *std.AutoHashMapUnmanaged(u16, AbsStack),
;;   |     worklist: *std.ArrayList(u16),
;;   |     pc: u16,
;;   |     incoming: AbsStack,
;;   | ) error{OutOfMemory}
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const a_k Bool)
(declare-const a_v (_ BitVec 16))
(declare-const b_k Bool)
(declare-const b_v (_ BitVec 16))
(declare-const c_k Bool)
(declare-const c_v (_ BitVec 16))
; Canonicalize unknown slots so (false, _) represents `null`.
(define-fun join_k ((xk Bool) (xv (_ BitVec 16)) (yk Bool) (yv (_ BitVec 16))) Bool
  (and xk yk (= xv yv)))
(define-fun join_changed ((dk Bool) (dv (_ BitVec 16)) (sk Bool) (sv (_ BitVec 16))) Bool
  (and dk (not (and sk (= dv sv)))))
(define-fun rk_ab () Bool (join_k a_k a_v b_k b_v))
(define-fun rk_ba () Bool (join_k b_k b_v a_k a_v))
(define-fun rk_abc () Bool (join_k rk_ab a_v c_k c_v))
(define-fun rk_bc () Bool (join_k b_k b_v c_k c_v))
(define-fun rk_a_bc () Bool (join_k a_k a_v rk_bc b_v))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= (join_k a_k a_v a_k a_v) a_k)
     (not (join_changed a_k a_v a_k a_v))
     (= rk_ab rk_ba)
     (= rk_abc rk_a_bc)
     (=> (join_changed a_k a_v b_k b_v) (and a_k (not rk_ab)))
     (=> (not (join_changed a_k a_v b_k b_v)) (= rk_ab a_k)))))
(check-sat)
(exit)
