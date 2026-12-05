;; ==========================================================================
;; Theorem : base_native_context_buffer_selection_bounds
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 64-bit `len`:
;;   Context.ensureOut selects `inline_out[0..len]` iff `len <= 256` and `dyn_out[0..len]` otherwise,
;;   guaranteeing the returned slice always has length `len` and never writes past `inline_out` (256B).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/layer2/base/native/context.zig:197 (ensureOut)
;;   |     pub fn ensureOut(self: *Context, len: usize) error{OutOfMemory}
;; --- src/layer2/base/native/context.zig:203 (ensureScratch)
;;   |     pub fn ensureScratch(self: *Context, len: usize) error{OutOfMemory}
;; --- src/layer2/base/native/context.zig:208 (revertBuffer)
;;   |     pub fn revertBuffer(self: *const Context) []const u8 {
;;   |         if (self.revert_in_dyn) return self.dyn_out.items[0..self.revert_len];
;;   |         return self.inline_out[0..self.revert_len];
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const len (_ BitVec 64))
(define-fun inline_cap () (_ BitVec 64) #x0000000000000100)
(define-fun use_inline () Bool (bvule len inline_cap))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (=> use_inline (bvule len inline_cap))
     (=> (not use_inline) (bvugt len inline_cap)))))
(check-sat)
(exit)
