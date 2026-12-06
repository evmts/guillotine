;; ==========================================================================
;; Theorem : jit_audit_static_profile_bounds
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL `StaticProfile` category counts produced by `analyzeStaticOpcodes` on code of length
;;   `<= 65536` (where each live op increments at most one disjoint category counter):
;;   1. Neither `hostOps()` (`storage + call + log + other_host`), `computeOps()` (`alu + stack + mem`),
;;      nor `hostOps() + computeOps()` can overflow `u32`, and `hostOps() + computeOps() <= total_live_ops`.
;;   2. In `AuditRecorder.endFrame`, saturating exclusive attribution (`inclusive = start -| left`,
;;      `self_gas = inclusive -| child_gas`, `self_exec_ns = (inclusive_ns -| compile_ns) -| child_ns`)
;;      never wraps underflow and satisfies `self_gas <= inclusive_gas <= start_gas` and `self_exec_ns <= inclusive_ns`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/audit.zig:116 (hostOps)
;;   |     pub fn hostOps(self: StaticProfile) u32 {
;;   |         return self.storage_ops + self.call_ops + self.log_ops + self.other_host_ops;
;;   |     }
;; --- src/jit/audit.zig:120 (computeOps)
;;   |     pub fn computeOps(self: StaticProfile) u32 {
;;   |         return self.alu_ops + self.stack_ops + self.mem_ops;
;;   |     }
;; --- src/jit/audit.zig:131 (analyzeStaticOpcodes)
;;   | pub fn analyzeStaticOpcodes(allocator: std.mem.Allocator, code: []const u8, options: Options) error{OutOfMemory}
;; --- src/jit/audit.zig:373 (endFrame)
;;   |     pub fn endFrame(
;;   |         self: *AuditRecorder,
;;   |         token: usize,
;;   |         gas_left: u64,
;;   |         ran_jit: bool,
;;   |         compile_info: CompileEvent,
;;   |         reverted: bool,
;;   |         halted: bool,
;;   |         fast_path: FastPathKind,
;;   |     ) void {
;;   |         if (token >= self.active_depth) return;
;;   |         const end_ns = nowNs();
;;   |         const f = self.active_stack[token];
;;   |         self.active_depth = token;
;;   | 
;;   |         const inclusive_ns = end_ns -| f.start_ns;
;;   |         const compile_ns = if (compile_info.compiled) compile_info.compile_ns else 0;
;;   |         const self_exec_ns = (inclusive_ns -| compile_ns) -| f.child_ns;
;;   |         const inclusive_gas = f.start_gas -| gas_left;
;;   |         const self_gas = inclusive_gas -| f.child_gas;
;;   | 
;;   |         if (token > 0) {
;;   |             self.active_stack[token - 1].child_ns +|= inclusive_ns;
;;   |             self.active_stack[token - 1].child_gas +|= inclusive_gas;
;;   |         }
;;   | 
;;   |         if (compile_info.compiled) {
;;   |             self.total_compiles += 1;
;;   |             self.total_compile_ns += compile_ns;
;;   |         }
;;   | 
;;   |         if (f.contract_id) |cid| {
;;   |             self.events.append(self.allocator, .{
;;   |                 .contract_id = cid,
;;   |                 .block_idx = self.current_block_idx,
;;   |                 .depth = f.depth,
;;   |                 .flags = .{
;;   |                     .ran_jit = ran_jit,
;;   |                     .did_compile = compile_info.compiled,
;;   |                     .did_evict = compile_info.evicted,
;;   |                     .did_reject = compile_info.rejected,
;;   |                     .reverted = reverted,
;;   |                     .halted = halted,
;;   |                     .fast_nested_static = fast_path == .nested_static,
;;   |                     .fast_nested_mutable = fast_path == .nested_mutable,
;;   |                 },
;;   |                 .self_gas = @intCast(@min(self_gas, std.math.maxInt(u32))),
;;   |                 .gas_forwarded = @intCast(@min(f.start_gas, std.math.maxInt(u32))),
;;   |                 .self_exec_ns = @intCast(@min(self_exec_ns, std.math.maxInt(u32))),
;;   |                 .compile_ns = @intCast(@min(compile_ns, std.math.maxInt(u32))),
;;   |             }) catch {
;;   |                 self.sticky_error = error.OutOfMemory;
;;   |             };
;;   |         } else {
;;   |             self.unhashed_frames += 1;
;;   |             self.unhashed_self_ns += self_exec_ns;
;;   |         }
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const total_live_ops (_ BitVec 32))
(declare-const alu_ops (_ BitVec 32))
(declare-const stack_ops (_ BitVec 32))
(declare-const mem_ops (_ BitVec 32))
(declare-const keccak_ops (_ BitVec 32))
(declare-const storage_ops (_ BitVec 32))
(declare-const call_ops (_ BitVec 32))
(declare-const log_ops (_ BitVec 32))
(declare-const env_ops (_ BitVec 32))
(declare-const other_host_ops (_ BitVec 32))
(declare-const start_gas (_ BitVec 64))
(declare-const gas_left (_ BitVec 64))
(declare-const child_gas (_ BitVec 64))
(declare-const start_ns (_ BitVec 64))
(declare-const end_ns (_ BitVec 64))
(declare-const compile_ns (_ BitVec 64))
(declare-const child_ns (_ BitVec 64))
(define-fun z64 ((x (_ BitVec 32))) (_ BitVec 64) ((_ zero_extend 32) x))
(define-fun host_ops () (_ BitVec 32)
  (bvadd (bvadd storage_ops call_ops) (bvadd log_ops other_host_ops)))
(define-fun compute_ops () (_ BitVec 32)
  (bvadd (bvadd alu_ops stack_ops) mem_ops))
(define-fun sum_all64 () (_ BitVec 64)
  (bvadd (bvadd (bvadd (z64 alu_ops) (z64 stack_ops)) (bvadd (z64 mem_ops) (z64 keccak_ops)))
         (bvadd (bvadd (z64 storage_ops) (z64 call_ops))
                (bvadd (bvadd (z64 log_ops) (z64 env_ops)) (z64 other_host_ops)))))
(define-fun sat_sub64 ((a (_ BitVec 64)) (b (_ BitVec 64))) (_ BitVec 64)
  (ite (bvuge a b) (bvsub a b) #x0000000000000000))
(define-fun inclusive_gas () (_ BitVec 64) (sat_sub64 start_gas gas_left))
(define-fun self_gas () (_ BitVec 64) (sat_sub64 inclusive_gas child_gas))
(define-fun inclusive_ns () (_ BitVec 64) (sat_sub64 end_ns start_ns))
(define-fun self_exec_ns () (_ BitVec 64) (sat_sub64 (sat_sub64 inclusive_ns compile_ns) child_ns))

;; ---- Hypotheses
; total_live_ops <= max_code_size (65536)
(assert (bvule total_live_ops #x00010000))
; disjoint per-op counters sum <= total_live_ops
(assert (bvule sum_all64 (z64 total_live_ops)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
  (= (z64 host_ops) (bvadd (bvadd (z64 storage_ops) (z64 call_ops)) (bvadd (z64 log_ops) (z64 other_host_ops))))
  (= (z64 compute_ops) (bvadd (bvadd (z64 alu_ops) (z64 stack_ops)) (z64 mem_ops)))
  (bvuge (bvadd host_ops compute_ops) host_ops)
  (bvule (bvadd host_ops compute_ops) total_live_ops)
  (bvule inclusive_gas start_gas)
  (bvule self_gas inclusive_gas)
  (bvule self_exec_ns inclusive_ns))))
(check-sat)
(exit)
