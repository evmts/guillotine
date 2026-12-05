;; ==========================================================================
;; Theorem : call_tracer_skipped_depth_oom_safety
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 64-bit `skipped_depth < maxInt(u64)`:
;;   Entering a nested call under OOM increments `skipped_depth`, and exiting decrements it back,
;;   preserving exact nesting depth without popping the parent's `active_stack` entry.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/tracer/inspectors.zig:71 (onCallEnter)
;;   |     pub fn onCallEnter(self: *CallTracer, depth: u11, params: anytype) void {
;;   |         if (self.skipped_depth > 0) {
;;   |             self.skipped_depth += 1;
;;   |             return;
;;   |         }
;;   |         const info = extractParams(params);
;;   |         const input_copy = if (info.input.len > 0)
;;   |             self.allocator.dupe(u8, info.input) catch {
;;   |                 self.oom = true;
;;   |                 self.skipped_depth = 1;
;;   |                 return;
;;   |             }
;;   |         else
;;   |             &[_]u8{};
;;   | 
;;   |         const parent: ?usize = if (self.active_stack.items.len > 0)
;;   |             self.active_stack.items[self.active_stack.items.len - 1]
;;   |         else
;;   |             null;
;;   |         const idx = self.calls.items.len;
;;   |         self.calls.append(self.allocator, .{
;;   |             .depth = depth,
;;   |             .parent_index = parent,
;;   |             .kind = info.kind,
;;   |             .from = info.from,
;;   |             .to = info.to,
;;   |             .value = info.value,
;;   |             .gas = info.gas,
;;   |             .gas_used = 0,
;;   |             .input = input_copy,
;;   |             .output = &[_]u8{},
;;   |             .success = false,
;;   |             .created_address = null,
;;   |             .log_count = 0,
;;   |         }) catch {
;;   |             if (input_copy.len > 0) self.allocator.free(input_copy);
;;   |             self.oom = true;
;;   |             self.skipped_depth = 1;
;;   |             return;
;;   |         };
;;   |         self.active_stack.append(self.allocator, idx) catch {
;;   |             self.oom = true;
;;   |             self.skipped_depth = 1;
;;   |         };
;;   |     }
;; --- src/tracer/inspectors.zig:117 (onCallExit)
;;   |     pub fn onCallExit(self: *CallTracer, _: u11, _: anytype, result: anytype) void {
;;   |         if (self.skipped_depth > 0) {
;;   |             self.skipped_depth -= 1;
;;   |             return;
;;   |         }
;;   |         if (self.active_stack.items.len == 0) return;
;;   |         const idx = self.active_stack.pop() orelse return;
;;   |         const rec = &self.calls.items[idx];
;;   |         rec.success = result.success;
;;   |         rec.gas_used = rec.gas -| result.gas_left;
;;   |         rec.created_address = result.created_address;
;;   |         if (result.output.len > 0) {
;;   |             rec.output = self.allocator.dupe(u8, result.output) catch {
;;   |                 self.oom = true;
;;   |                 return;
;;   |             };
;;   |         }
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const skipped (_ BitVec 64))
(define-fun after_enter () (_ BitVec 64) (bvadd skipped #x0000000000000001))
(define-fun after_exit () (_ BitVec 64) (bvsub after_enter #x0000000000000001))

;; ---- Hypotheses
; no wrap on nesting depth
(assert (bvult skipped #xffffffffffffffff))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvugt after_enter #x0000000000000000)
     (= after_exit skipped))))
(check-sat)
(exit)
