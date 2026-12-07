;; ==========================================================================
;; Theorem : jit_cache_byte_budget_and_gas_shift
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For `src/jit/jit_cache.zig` (`canAdmitBytes`, `makeByteRoom`, `recordGas`):
;;   1) When `budget > 0`, `needed <= budget`, `total <= budget`, and `total + needed > budget`,
;;      evicting victims totaling `freed` bytes with `deficit <= freed <= total` yields
;;      `new_total = total - freed` with zero underflow and `new_total + needed <= budget`;
;;   2) `recordGas` credits `min(gas_used >> shift, 1024)` lie in `[0, 1024]` and saturating
;;      addition into `u32` `slot.hits` never wraps around.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/jit_cache.zig:847 (canAdmitBytes)
;;   |         fn canAdmitBytes(self: *const Self, est_bytes: usize, candidate_hits: u32) bool {
;;   |             const budget = self.config.max_code_bytes;
;;   |             if (budget == 0) return true;
;;   |             if (est_bytes > budget) return false;
;;   |             if (self.total_code_bytes + est_bytes <= budget) return true;
;;   |             const deficit = (self.total_code_bytes + est_bytes) - budget;
;;   |             var freed: usize = 0;
;;   |             var cur = self.oldest;
;;   |             var sampled: usize = 0;
;;   |             while (cur != none and sampled < evict_sample_len) : (cur = self.links[cur].newer) {
;;   |                 const entry = &self.entries[cur];
;;   |                 if (entry.pins != 0) continue;
;;   |                 sampled += 1;
;;   |                 if (self.config.hot_threshold > 1 and candidate_hits <= entry.hits) continue;
;;   |                 freed += Backend.byteSize(&entry.program);
;;   |                 if (freed >= deficit) return true;
;;   |             }
;;   |             return false;
;;   |         }
;; --- src/jit/jit_cache.zig:869 (makeByteRoom)
;;   |         fn makeByteRoom(self: *Self, needed: usize, candidate_hits: u32) bool {
;;   |             const budget = self.config.max_code_bytes;
;;   |             if (budget == 0) return true;
;;   |             if (needed > budget) return false;
;;   |             if (self.total_code_bytes + needed <= budget) return true;
;;   |             const deficit = (self.total_code_bytes + needed) - budget;
;;   |             var victims: [evict_sample_len]u32 = undefined;
;;   |             var victim_count: usize = 0;
;;   |             var freed: usize = 0;
;;   |             var cur = self.oldest;
;;   |             var sampled: usize = 0;
;;   |             while (cur != none and sampled < evict_sample_len) : (cur = self.links[cur].newer) {
;;   |                 const entry = &self.entries[cur];
;;   |                 if (entry.pins != 0) continue;
;;   |                 sampled += 1;
;;   |                 if (self.config.hot_threshold > 1 and candidate_hits <= entry.hits) continue;
;;   |                 victims[victim_count] = cur;
;;   |                 victim_count += 1;
;;   |                 freed += Backend.byteSize(&entry.program);
;;   |                 if (freed >= deficit) break;
;;   |             }
;;   |             if (freed < deficit) return false;
;;   |             for (victims[0..victim_count]) |v| self.evictToFreeList(v);
;;   |             return true;
;;   |         }
;; --- src/jit/jit_cache.zig:1069 (recordGas)
;;   |         pub fn recordGas(self: *Self, hash: *const [32]u8, code: []const u8, gas_used: u64) void {
;;   |             if (comptime !Backend.available) return;
;;   |             if (self.config.gas_weight_shift == 0 or gas_used == 0) return;
;;   |             const credits: u32 = @intCast(@min(gas_used >> self.config.gas_weight_shift, 1024));
;;   |             if (credits == 0) return;
;;   |             const htag = makeHotTag(hash, self.default_options_bits);
;;   |             const slot = self.findHotSlot(htag) orelse return;
;;   |             if (slot.ineligible) return;
;;   |             slot.hits +|= credits;
;;   |             if (self.async_pool) |pool| {
;;   |                 if (!slot.queued and slot.hits >= self.effectiveThreshold(code.len)) {
;;   |                     const est = estimateCodeBytes(code.len);
;;   |                     if (self.config.max_code_bytes == 0 or self.canAdmitBytes(@min(est, self.config.max_code_bytes), slot.hits)) {
;;   |                         const tag = makeTag(hash, self.default_options_bits);
;;   |                         if (self.findCompiled(tag, hash, self.default_options_bits) == null) {
;;   |                             if (pool.submit(hash.*, tag, htag, self.config.options, self.default_options_bits, slot.hits, code)) {
;;   |                                 slot.queued = true;
;;   |                                 self.async_submissions += 1;
;;   |                             }
;;   |                         }
;;   |                     }
;;   |                 }
;;   |             }
;;   |         }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const budget (_ BitVec 64))
(declare-const total (_ BitVec 64))
(declare-const needed (_ BitVec 64))
(declare-const freed (_ BitVec 64))
(declare-const gas_used (_ BitVec 64))
(declare-const shift (_ BitVec 6))
(declare-const hits (_ BitVec 32))
(define-fun max_b () (_ BitVec 64) #x0000000040000000)
(define-fun deficit () (_ BitVec 64) (bvsub (bvadd total needed) budget))
(define-fun new_total () (_ BitVec 64) (bvsub total freed))
(define-fun shifted () (_ BitVec 64) (bvlshr gas_used ((_ zero_extend 58) shift)))
(define-fun credits64 () (_ BitVec 64) (ite (bvule shifted #x0000000000000400) shifted #x0000000000000400))
(define-fun credits32 () (_ BitVec 32) ((_ extract 31 0) credits64))
(define-fun sat_sum33 () (_ BitVec 33) (bvadd ((_ zero_extend 1) hits) ((_ zero_extend 1) credits32)))
(define-fun next_hits () (_ BitVec 32) (ite (= ((_ extract 32 32) sat_sum33) #b1) #xffffffff ((_ extract 31 0) sat_sum33)))

;; ---- Hypotheses
; positive budget <= 1 GiB, total <= budget, needed <= budget
(assert (and (bvugt budget #x0000000000000000) (bvule budget max_b) (bvule total budget) (bvule needed budget)))
; budget exceeded so eviction required
(assert (bvugt (bvadd total needed) budget))
; sampled victims cover deficit without exceeding total
(assert (and (bvuge freed deficit) (bvule freed total)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvule new_total total)
     (bvule (bvadd new_total needed) budget)
     (bvule credits32 #x00000400)
     (bvuge next_hits hits))))
(check-sat)
(exit)
