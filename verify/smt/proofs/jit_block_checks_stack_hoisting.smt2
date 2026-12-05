;; ==========================================================================
;; Theorem : jit_block_checks_stack_hoisting
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   Given base - limit == 32768 (1024 words), limit <= sp <= base, (sp - limit) % 32 == 0,
;;   and codegen.blockChecks passing for (items, growth) with checked_growth >= growth:
;;   1) Any pop of k_pop <= items words keeps sp' in [limit, base] and 32-byte aligned;
;;   2) Any push of k_push <= growth words keeps sp' in [limit, base] and 32-byte aligned;
;;   3) Hoisting the overflow check via checked_growth >= growth strictly implies the
;;      unhoisted growth check `sp - limit >= growth * 32`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/codegen.zig:552 (blockChecks)
;;   |     fn blockChecks(self: *Codegen, block: analysis.Block, items: u64, growth: i64) Error!void {
;;   |         const e = &self.e;
;;   |         if (self.count_budget) {
;;   |             try self.subsConst(R.budget, block.count);
;;   |             try self.bcond(.lo, exit_budget);
;;   |         }
;;   |         const seg = self.segmentGas(block.start_pc, block.end_pc);
;;   |         try self.chargeGas(seg);
;;   |         self.seg_remaining_gas = seg;
;;   |         if (items > 0) {
;;   |             try e.sub(T.a, R.base, R.sp);
;;   |             try self.cmpConst(T.a, items * 32);
;;   |             try self.bcond(.lo, exit_underflow);
;;   |         }
;;   |         if (growth > 0) {
;;   |             try e.sub(T.a, R.sp, R.limit);
;;   |             try self.cmpConst(T.a, @as(u64, @intCast(growth)) * 32);
;;   |             try self.bcond(.lo, exit_overflow);
;;   |         }
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const limit (_ BitVec 64))
(declare-const base (_ BitVec 64))
(declare-const sp (_ BitVec 64))
(declare-const items (_ BitVec 64))
(declare-const growth (_ BitVec 64))
(declare-const checked_growth (_ BitVec 64))
(declare-const k_pop (_ BitVec 64))
(declare-const k_push (_ BitVec 64))
(define-fun sp_pop () (_ BitVec 64) (bvadd sp (bvmul k_pop #x0000000000000020)))
(define-fun sp_push () (_ BitVec 64) (bvsub sp (bvmul k_push #x0000000000000020)))

;; ---- Hypotheses
; limit + 32768 == base without wrap
(assert (and (bvule limit #xffffffffffff7fff) (= base (bvadd limit #x0000000000008000))))
; sp in [limit, base] and 32-byte aligned
(assert (and (bvule limit sp) (bvule sp base) (= ((_ extract 4 0) (bvsub sp limit)) #b00000)))
; items, growth, checked_growth <= 1024
(assert (and (bvule items #x0000000000000400) (bvule growth #x0000000000000400) (bvule checked_growth #x0000000000000400)))
; blockChecks underflow guard passed
(assert (or (= items #x0000000000000000) (bvuge (bvsub base sp) (bvmul items #x0000000000000020))))
; hoisted checked_growth overflow guard passed
(assert (and (bvuge checked_growth growth) (or (= checked_growth #x0000000000000000) (bvuge (bvsub sp limit) (bvmul checked_growth #x0000000000000020)))))
; k_pop <= items and k_push <= growth
(assert (and (bvule k_pop items) (bvule k_push growth)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvule limit sp_pop) (bvule sp_pop base) (= ((_ extract 4 0) (bvsub sp_pop limit)) #b00000)
     (bvule limit sp_push) (bvule sp_push base) (= ((_ extract 4 0) (bvsub sp_push limit)) #b00000)
     (bvuge (bvsub sp limit) (bvmul growth #x0000000000000020)))))
(check-sat)
(exit)
