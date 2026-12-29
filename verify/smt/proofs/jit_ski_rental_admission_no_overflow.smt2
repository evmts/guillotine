;; ==========================================================================
;; Theorem : jit_ski_rental_admission_no_overflow
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL `prev_hits: u32`, `prev_calls: u16`, `self_gas: u64`, `code_len <= 65536`,
;;   and bounded `.self_gas` Ski-Rental config (`gas_min <= 2^40`, `gas_per_byte <= 2^16`, `compile_floor_bytes <= 65536`):
;;   1. `recordWork` saturating accumulation (`+|=`) never wraps `hits` or `calls` and strictly increases `hits`
;;      whenever `self_gas > 0` and `prev_hits < maxInt(u32)`.
;;   2. `lookupMiss` break-even threshold `(gas_min + gas_per_byte * max(code_len, compile_floor_bytes)) >> 3`
;;      never overflows `u64`, clamps cleanly to `req_work >= 1`, and admits an eligible contract with enough calls
;;      iff `next_hits >= req_work` (monotonically preserved under subsequent `recordWork` calls).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/jit_cache.zig:626 (recordWork)
;;   |         pub fn recordWork(
;;   |             self: *Self,
;;   |             hash: *const [32]u8,
;;   |             code_len: usize,
;;   |             options: Options,
;;   |             self_gas: u64,
;;   |             self_ticks: u64,
;;   |         ) void {
;;   |             if (comptime !Backend.available) return;
;;   |             if (self.config.admission == .call_count) return;
;;   |             if (self.config.min_code_bytes > 0 and code_len < self.config.min_code_bytes) return;
;;   |             if (code_len == 0 or code_len > compiler.max_code_size) return;
;;   |             if (self.aboveCompileLimit(code_len)) return;
;;   | 
;;   |             var work_u64: u64 = switch (self.config.admission) {
;;   |                 .call_count => return,
;;   |                 .self_gas => @max(self_gas >> 3, @intFromBool(self_gas > 0)),
;;   |                 .ski_rental_ticks => @max(self_ticks >> tick_shift, @intFromBool(self_ticks > 0)),
;;   |             };
;;   |             if (self.config.admission == .ski_rental_ticks and self.ticks_per_byte_q8 > 0) {
;;   |                 // Bound per-call ticks proportionally to self_gas (0.0625x compile_byte_time
;;   |                 // per gas ≈ 4-5 ns/gas, above the max ~3 ns/gas of hot mainnet contracts)
;;   |                 // so OS preemption or host contention stalls cannot trigger spurious compiles.
;;   |                 const gas_cap = (@as(u128, @max(self_gas, 64)) * self.ticks_per_byte_q8) >> 12;
;;   |                 work_u64 = @min(work_u64, @as(u64, @intCast(@min(gas_cap, std.math.maxInt(u64)))));
;;   |             }
;;   |             const work_delta: u32 = @intCast(@min(work_u64, std.math.maxInt(u32)));
;;   | 
;;   |             const options_bits = options.bits();
;;   |             const htag = makeHotTag(hash, options_bits);
;;   |             if (self.templates) |*tpl| {
;;   |                 tpl.recordWorkByHtag(
;;   |                     htag,
;;   |                     work_delta,
;;   |                     self_gas,
;;   |                     self.config.admission == .ski_rental_ticks and self.ticks_per_byte_q8 == 0,
;;   |                 );
;;   |             }
;;   |             const set = self.hotSet(htag);
;;   |             var victim_way: usize = 0;
;;   |             var victim_score: u32 = std.math.maxInt(u32);
;;   |             var have_empty = false;
;;   |             for (set, 0..) |*slot, way| {
;;   |                 if (slot.tag == htag) {
;;   |                     if (slot.ineligible) return;
;;   |                     slot.calls +|= 1;
;;   |                     slot.hits +|= work_delta;
;;   |                     if (self.config.admission == .ski_rental_ticks and self.ticks_per_byte_q8 == 0 and self_gas >= 500_000) {
;;   |                         slot.calls = @max(slot.calls, 64);
;;   |                     }
;;   |                     return;
;;   |                 }
;;   |                 if (slot.tag == 0 and !have_empty) {
;;   |                     victim_way = way;
;;   |                     have_empty = true;
;;   |                 } else if (!have_empty) {
;;   |                     const score = slot.hits +| (if (slot.ineligible) @as(u32, 1 << 20) else 0);
;;   |                     if (score < victim_score) {
;;   |                         victim_score = score;
;;   |                         victim_way = way;
;;   |                     }
;;   |                 }
;;   |             }
;;   |             const init_calls: u16 = if (self.config.admission == .ski_rental_ticks and self.ticks_per_byte_q8 == 0 and self_gas >= 500_000)
;;   |                 64
;;   |             else
;;   |                 1;
;;   |             set[victim_way] = .{ .tag = htag, .hits = work_delta, .calls = init_calls, .ineligible = false };
;;   |         }
;; --- src/jit/jit_cache.zig:1784 (lookupMiss)
;;   |         noinline fn lookupMiss(
;;   |             self: *Self,
;;   |             tag: u64,
;;   |             hash: *const [32]u8,
;;   |             code: []const u8,
;;   |             options: Options,
;;   |             options_bits: u64,
;;   |         ) Backend.Error!?*const Backend.Program {
;;   |             if (self.async_pool) |pool| {
;;   |                 if (pool.hasCompleted()) {
;;   |                     self.drainCompleted(pool);
;;   |                     if (self.findCompiled(tag, hash, options_bits)) |number| {
;;   |                         self.promote(number, tag);
;;   |                         const entry = &self.entries[number];
;;   |                         entry.hits +|= entry.work_per_hit;
;;   |                         return if (self.sameCode(entry, code)) &entry.program else null;
;;   |                     }
;;   |                     if (self.findCompiledAlias(tag, hash, options_bits, code.len)) |hit| {
;;   |                         self.promoteRecencyOnly(hit.entry_idx);
;;   |                         self.recent[recentIndex(hash)] = .{ .tag = tag, .idx = hit.alias_idx, .is_alias = true };
;;   |                         const entry = &self.entries[hit.entry_idx];
;;   |                         entry.hits +|= entry.work_per_hit;
;;   |                         return &entry.program;
;;   |                     }
;;   |                 }
;;   |             }
;;   |             if (self.config.min_code_bytes > 0 and code.len < self.config.min_code_bytes) {
;;   |                 return null;
;;   |             }
;;   |             if (self.aboveCompileLimit(code.len)) return null;
;;   |             const htag = makeHotTag(hash, options_bits);
;;   |             const tier3_standalone = if (comptime tiered)
;;   |                 (if (self.tier3) |service| service.config.standalone else false)
;;   |             else
;;   |                 false;
;;   |             if (comptime Backend == NativeBackend) {
;;   |                 if (!tier3_standalone and self.templates != null) {
;;   |                     if (try self.tryTemplateMiss(tag, htag, hash, code, options, options_bits)) |prog| {
;;   |                         return prog;
;;   |                     }
;;   |                 }
;;   |             }
;;   |             const is_async = !tier3_standalone and self.async_pool != null;
;;   |             const hot_slot: *HotSlot = switch (self.config.admission) {
;;   |                 .call_count => blk: {
;;   |                     const slot = self.touchHot(htag);
;;   |                     if (slot.ineligible or slot.queued) return null;
;;   |                     const size_penalty: u32 = if (self.config.bytes_per_hit > 0)
;;   |                         @intCast(code.len / self.config.bytes_per_hit)
;;   |                     else
;;   |                         0;
;;   |                     const eff_threshold: u32 = self.config.hot_threshold +| size_penalty;
;;   |                     if (slot.hits < eff_threshold) return null;
;;   |                     break :blk slot;
;;   |                 },
;;   |                 .self_gas => blk: {
;;   |                     const slot = self.findHot(htag) orelse return null;
;;   |                     if (slot.ineligible or slot.queued) return null;
;;   |                     const min_prior_calls: u32 = self.config.hot_threshold -| 1;
;;   |                     if (slot.calls < min_prior_calls) return null;
;;   |                     const eff_len: u64 = @max(code.len, self.config.compile_floor_bytes);
;;   |                     const full_req: u64 = (self.config.gas_min + self.config.gas_per_byte * eff_len) >> 3;
;;   |                     const req_work_u64: u64 = if (is_async) full_req >> 2 else full_req;
;;   |                     const req_work: u32 = @intCast(@min(@max(req_work_u64, 1), std.math.maxInt(u32)));
;;   |                     if (slot.hits < req_work) return null;
;;   |                     break :blk slot;
;;   |                 },
;;   |                 .ski_rental_ticks => blk: {
;;   |                     const slot = self.findHot(htag) orelse return null;
;;   |                     if (slot.ineligible or slot.queued) return null;
;;   |                     const min_prior_calls: u32 = self.config.hot_threshold -| 1;
;;   |                     if (slot.calls < min_prior_calls) return null;
;;   |                     if (self.ticks_per_byte_q8 == 0) {
;;   |                         // Cold bootstrap before first calibration compile: admit first
;;   |                         // genuinely hot contract (64+ calls sync, 8+ calls async, or >= 500k single-call gas).
;;   |                         const boot_calls: u16 = if (is_async) 8 else 64;
;;   |                         if (slot.calls < boot_calls) return null;
;;   |                     } else {
;;   |                         const eff_len: u64 = @max(code.len, self.config.compile_floor_bytes);
;;   |                         const est_comp_units: u64 = (@as(u64, self.ticks_per_byte_q8) * eff_len) >> 8;
;;   |                         const mult_x10: u32 = if (is_async) self.config.async_ski_mult_x10 else self.config.ski_mult_x10;
;;   |                         const req_work_u64: u64 = (est_comp_units * mult_x10) / 10;
;;   |                         const req_work: u32 = @intCast(@min(@max(req_work_u64, 1), std.math.maxInt(u32)));
;;   |                         if (slot.hits < req_work) return null;
;;   |                     }
;;   |                     break :blk slot;
;;   |                 },
;;   |             };
;;   |             const candidate_hits = hot_slot.hits;
;;   |             const work_per_hit: u32 = if (self.config.admission == .call_count)
;;   |                 1
;;   |             else
;;   |                 @max(candidate_hits / @max(@as(u32, hot_slot.calls), 1), 1);
;;   |             if (self.compiled_count == self.entries.len and self.selectVictim(candidate_hits) == null) {
;;   |                 self.admission_rejects += 1;
;;   |                 return null;
;;   |             }
;;   |             const est_bytes = estimateCodeBytes(code.len);
;;   |             if (self.config.max_code_bytes > 0 and !self.canAdmitBytes(@min(est_bytes, self.config.max_code_bytes), candidate_hits)) {
;;   |                 self.admission_rejects += 1;
;;   |                 return null;
;;   |             }
;;   |             if (is_async) {
;;   |                 if (self.async_pool) |pool| {
;;   |                     if (!hot_slot.queued) {
;;   |                         if (pool.submitEx(.{
;;   |                             .hash = hash.*,
;;   |                             .tag = tag,
;;   |                             .hot_tag = htag,
;;   |                             .options = options,
;;   |                             .options_bits = options_bits,
;;   |                             .hits = candidate_hits,
;;   |                             .work_per_hit = work_per_hit,
;;   |                             .priority = (@as(u64, candidate_hits) << 12) / @max(code.len, 256),
;;   |                             .record_ticks = self.config.admission == .ski_rental_ticks,
;;   |                             .record_compile_timing = self.config.record_compile_timing,
;;   |                         }, code)) {
;;   |                             hot_slot.queued = true;
;;   |                             self.async_submissions += 1;
;;   |                         }
;;   |                     }
;;   |                     return null;
;;   |                 }
;;   |             }
;;   |             self.compile_attempts += 1;
;;   |             const compile_t0: u64 = if (self.config.record_compile_timing) audit.nowNs() else 0;
;;   |             const compile_tick0: u64 = if (self.config.admission == .ski_rental_ticks) readTicks() else 0;
;;   |             var llvm_code: ?llvm.Handle = null;
;;   |             var program = (try self.compileFirst(code, options, options_bits, &llvm_code)) orelse {
;;   |                 hot_slot.ineligible = true;
;;   |                 return null;
;;   |             };
;;   |             errdefer if (comptime tiered) {
;;   |                 if (llvm_code) |handle| self.tier3.?.release(handle);
;;   |             };
;;   |             if (self.config.admission == .ski_rental_ticks) {
;;   |                 self.updateCompileCalibration(code.len, readTicks() -| compile_tick0);
;;   |             }
;;   |             if (self.config.record_compile_timing) {
;;   |                 self.last_compile_ns = audit.nowNs() -| compile_t0;
;;   |                 self.last_native_len = @intCast(@min(program.native_len, std.math.maxInt(u32)));
;;   |                 self.last_mapped_len = if (comptime Backend == NativeBackend)
;;   |                     @intCast(@min(program.mem.code_len, std.math.maxInt(u32)))
;;   |                 else
;;   |                     @intCast(@min(program.words.len * 4, std.math.maxInt(u32)));
;;   |             }
;;   |             errdefer Backend.destroy(&program, self.allocator);
;;   |             const prog_bytes = Backend.byteSize(&program);
;;   |             if (!self.makeByteRoom(prog_bytes, candidate_hits)) {
;;   |                 Backend.destroy(&program, self.allocator);
;;   |                 self.dropTier3(&llvm_code);
;;   |                 if (self.config.max_code_bytes > 0 and prog_bytes > self.config.max_code_bytes) {
;;   |                     hot_slot.ineligible = true;
;;   |                 } else {
;;   |                     hot_slot.hits >>= 1;
;;   |                 }
;;   |                 self.admission_rejects += 1;
;;   |                 return null;
;;   |             }
;;   |             const owned_code = if (self.config.content_addressed) &.{} else try self.allocator.dupe(u8, code);
;;   |             errdefer if (owned_code.len != 0) self.allocator.free(owned_code);
;;   |             const idx = self.acquireEntrySlot(candidate_hits) orelse {
;;   |                 if (owned_code.len != 0) self.allocator.free(owned_code);
;;   |                 Backend.destroy(&program, self.allocator);
;;   |                 self.dropTier3(&llvm_code);
;;   |                 hot_slot.hits >>= 1;
;;   |                 self.admission_rejects += 1;
;;   |                 return null;
;;   |             };
;;   |             hot_slot.hits = 0;
;;   |             hot_slot.calls = 0;
;;   |             hot_slot.queued = false;
;;   |             self.commitEntry(idx, tag, hash.*, options_bits, htag, candidate_hits, work_per_hit, program, owned_code, code.len, false);
;;   |             if (comptime tiered) {
;;   |                 if (llvm_code) |handle| {
;;   |                     self.entries[idx].llvm_code = handle;
;;   |                     self.entries[idx].tier3 = .done;
;;   |                     self.tier3_stats.installed += 1;
;;   |                 }
;;   |             }
;;   |             return &self.entries[idx].program;
;;   |         }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const prev_hits (_ BitVec 32))
(declare-const prev_calls (_ BitVec 16))
(declare-const self_gas (_ BitVec 64))
(declare-const extra_delta (_ BitVec 32))
(declare-const code_len (_ BitVec 64))
(declare-const compile_floor (_ BitVec 64))
(declare-const gas_min (_ BitVec 64))
(declare-const gas_per_byte (_ BitVec 64))
(declare-const hot_threshold (_ BitVec 32))
(declare-const ineligible Bool)
(define-fun MAX32_64 () (_ BitVec 64) #x00000000ffffffff)
(define-fun MAX32 () (_ BitVec 32) #xffffffff)
(define-fun MAX16 () (_ BitVec 16) #xffff)
(define-fun shifted_gas () (_ BitVec 64) (bvlshr self_gas #x0000000000000003))
(define-fun work_u64 () (_ BitVec 64)
  (ite (bvugt shifted_gas #x0000000000000000)
       shifted_gas
       (ite (bvugt self_gas #x0000000000000000) #x0000000000000001 #x0000000000000000)))
(define-fun work_delta () (_ BitVec 32)
  (ite (bvugt work_u64 MAX32_64) MAX32 ((_ extract 31 0) work_u64)))
(define-fun sat_add32 ((a (_ BitVec 32)) (b (_ BitVec 32))) (_ BitVec 32)
  (let ((sum (bvadd ((_ zero_extend 1) a) ((_ zero_extend 1) b))))
    (ite (= ((_ extract 32 32) sum) #b1) MAX32 ((_ extract 31 0) sum))))
(define-fun next_hits () (_ BitVec 32) (sat_add32 prev_hits work_delta))
(define-fun next_hits2 () (_ BitVec 32) (sat_add32 next_hits extra_delta))
(define-fun next_calls () (_ BitVec 16)
  (ite (= prev_calls MAX16) MAX16 (bvadd prev_calls #x0001)))
(define-fun eff_len () (_ BitVec 64) (ite (bvuge code_len compile_floor) code_len compile_floor))
(define-fun prod () (_ BitVec 64) (bvmul gas_per_byte eff_len))
(define-fun total_gas_req () (_ BitVec 64) (bvadd gas_min prod))
(define-fun req_work_u64 () (_ BitVec 64) (bvlshr total_gas_req #x0000000000000003))
(define-fun req_work_min1 () (_ BitVec 64)
  (ite (bvugt req_work_u64 #x0000000000000001) req_work_u64 #x0000000000000001))
(define-fun req_work () (_ BitVec 32)
  (ite (bvugt req_work_min1 MAX32_64) MAX32 ((_ extract 31 0) req_work_min1)))
(define-fun min_prior_calls () (_ BitVec 32)
  (ite (bvugt hot_threshold #x00000000) (bvsub hot_threshold #x00000001) #x00000000))
(define-fun calls_ok () Bool (bvuge ((_ zero_extend 16) next_calls) min_prior_calls))
(define-fun admit () Bool (and (not ineligible) calls_ok (bvuge next_hits req_work)))

;; ---- Hypotheses
; code_len within EIP-170 / compiler bound
(assert (bvule code_len #x0000000000010000))
; compile_floor bounded
(assert (bvule compile_floor #x0000000000010000))
; gas_min bounded
(assert (bvule gas_min #x0000010000000000))
; gas_per_byte bounded
(assert (bvule gas_per_byte #x0000000000010000))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
  (bvuge next_hits prev_hits)
  (bvuge next_calls prev_calls)
  (=> (and (bvugt self_gas #x0000000000000000) (bvult prev_hits MAX32))
      (bvugt next_hits prev_hits))
  (bvuge total_gas_req gas_min)
  (bvuge total_gas_req prod)
  (bvuge req_work #x00000001)
  (=> (and (not ineligible) calls_ok) (= admit (bvuge next_hits req_work)))
  (=> admit (bvuge next_hits2 req_work)))))
(check-sat)
(exit)
