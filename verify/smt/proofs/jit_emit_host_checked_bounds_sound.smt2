;; ==========================================================================
;; Theorem : jit_emit_host_checked_bounds_sound
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL actual stack heights `N0 in [0..1024]`, proven lower bounds `checked_items in [0..N0]`
;;   and `checked_growth in [0..1024-N0]`, virtual-stack flush delta `sp_growth in [-1024..1024]`, and
;;   host opcode `(pops, pushes) in [0..16]`:
;;   Whenever the flushed height `N1 = N0 + sp_growth` and post-call height `N2 = N1 + pushes - pops`
;;   stay valid (`0 <= N1 <= 1024`, `N1 >= pops`, `0 <= N2 <= 1024`), `Codegen.emitHost`'s updated bounds
;;   `new_items = max(pushes, checked_items + sp_growth + pushes - pops)` and
;;   `new_growth = max(0, checked_growth - (sp_growth + pushes - pops))` remain sound (`new_items <= N2`
;;   and `new_growth <= 1024 - N2`).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/codegen.zig:513 (emitHost)
;;   |     fn emitHost(self: *Codegen, instr: Instr) Error!void {
;;   |         const e = &self.e;
;;   |         const shape = instr.shape();
;;   |         const sp_growth: i64 = @as(i64, @intCast(self.vs.len())) - @as(i64, self.vs.depth);
;;   |         try self.vs.flush();
;;   |         try e.ldr(R.call, R.helpers, shape.helper);
;;   |         if (!self.trampolines_nonnull) try self.cbz(R.call, exit_budget);
;;   |         try e.str(R.sp, R.ctx, ctxOffset("stack_ptr"));
;;   |         try e.str(R.gas, R.ctx, ctxOffset("gas_remaining"));
;;   |         try e.mov(0, R.ctx);
;;   |         try e.blr(R.call);
;;   |         if (!self.trampolines_nonnull or shape.pops != shape.pushes) {
;;   |             try e.ldr(R.sp, R.ctx, ctxOffset("stack_ptr"));
;;   |         }
;;   |         try e.ldr(R.gas, R.ctx, ctxOffset("gas_remaining"));
;;   |         try self.cbnzW(0, exit_helper_err);
;;   |         const call_delta: i64 = @as(i64, shape.pushes) - @as(i64, shape.pops);
;;   |         const net_delta: i64 = sp_growth + call_delta;
;;   |         self.checked_items = @max(@as(i64, shape.pushes), self.checked_items + net_delta);
;;   |         self.checked_growth = @max(0, self.checked_growth - net_delta);
;;   |         if (!try self.vs.afterCall(shape.pops, shape.pushes)) return error.UnsupportedOpcode;
;;   |         if (instr.kind == .host_exit) try self.exitWith(.stop);
;;   |     }
;; --- src/jit/codegen.zig:382 (compactPrologueSaves)
;;   |     fn compactPrologueSaves(self: *Codegen) void {
;;   |         const start: usize = self.prologue_save_start;
;;   |         const keep = [3]bool{ self.needsSave25(), self.needsSave26_27(), self.needsSave28() };
;;   |         var write_idx: usize = start;
;;   |         for (keep, 0..) |k, i| {
;;   |             if (k) {
;;   |                 self.e.words.items[write_idx] = self.e.words.items[start + i];
;;   |                 write_idx += 1;
;;   |             }
;;   |         }
;;   |         const removed_words: usize = (start + 3) - write_idx;
;;   |         if (removed_words == 0) return;
;;   |         const tail_start: usize = start + 3;
;;   |         const tail_len: usize = self.e.words.items.len - tail_start;
;;   |         std.mem.copyForwards(u32, self.e.words.items[write_idx..][0..tail_len], self.e.words.items[tail_start..][0..tail_len]);
;;   |         self.e.words.items.len -= removed_words;
;;   |         const shift_bytes: u32 = @intCast(removed_words * 4);
;;   |         const min_shifted_byte: u32 = @intCast(tail_start * 4);
;;   |         for (self.labels.items) |*lbl| {
;;   |             if (lbl.* != unbound) {
;;   |                 invariant.assert(lbl.* >= min_shifted_byte, "compactPrologueSaves: label inside prologue saves");
;;   |                 lbl.* -= shift_bytes;
;;   |             }
;;   |         }
;;   |         for (self.fixups.items) |*f| {
;;   |             invariant.assert(f.at >= min_shifted_byte, "compactPrologueSaves: fixup inside prologue saves");
;;   |             f.at -= shift_bytes;
;;   |         }
;;   |     }
;; --- src/jit/fast_paths.zig:968 (liveCallerMask)
;;   | fn liveCallerMask(vs: *const vstack.VStack) u32 {
;;   |     const caller_mask: u32 = (1 << vstack.parked_count) - 1;
;;   |     var live: u32 = 0;
;;   |     for (vs.items.items) |entry| {
;;   |         switch (entry.val) {
;;   |             .reg64 => |r| {
;;   |                 if (r != zr) live |= @as(u32, 1) << @intCast(r);
;;   |             },
;;   |             .reg256 => |limbs| {
;;   |                 for (limbs) |r| {
;;   |                     if (r != zr) live |= @as(u32, 1) << @intCast(r);
;;   |                 }
;;   |             },
;;   |             .const_u256, .mem_slot => {},
;;   |         }
;;   |     }
;;   |     return live & caller_mask;
;;   | }
;; --- src/jit/fast_paths.zig:989 (parkMask)
;;   | fn parkMask(cg: *Codegen, live_mask: u32, restore: bool) Error!void {
;;   |     var regs: [vstack.parked_count]Reg = undefined;
;;   |     var n: usize = 0;
;;   |     var m = live_mask;
;;   |     while (m != 0) {
;;   |         regs[n] = @intCast(@ctz(m));
;;   |         m &= m - 1;
;;   |         n += 1;
;;   |     }
;;   |     var i: usize = 0;
;;   |     while (i + 1 < n) : (i += 2) {
;;   |         const at: i32 = @intCast(codegen.save_base + 8 * i);
;;   |         if (restore) {
;;   |             try cg.e.ldp(regs[i], regs[i + 1], a64.sp, at, .offset);
;;   |         } else {
;;   |             try cg.e.stp(regs[i], regs[i + 1], a64.sp, at, .offset);
;;   |         }
;;   |     }
;;   |     if (i < n) {
;;   |         const at: u32 = @intCast(codegen.save_base + 8 * i);
;;   |         if (restore) {
;;   |             try cg.e.ldr(regs[i], a64.sp, at);
;;   |         } else {
;;   |             try cg.e.str(regs[i], a64.sp, at);
;;   |         }
;;   |     }
;;   | }
;; --- src/jit/fast_paths.zig:1020 (keccak)
;;   | pub fn keccak(cg: *Codegen, instr: analysis.Instr) Error!void {
;;   |     const vs = &cg.vs;
;;   |     const e = &cg.e;
;;   |     if (vs.peek(1)) |size_peek| {
;;   |         if (size_peek == .const_u256) {
;;   |             const sz = size_peek.const_u256;
;;   |             if (sz == 0) {
;;   |                 const off_val = try cg.popVal();
;;   |                 _ = try cg.popVal();
;;   |                 vs.releaseVal(off_val);
;;   |                 return vs.pushConst(0xc5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470);
;;   |             }
;;   |             if (sz == 32 or sz == 64) {
;;   |                 const off_val = try cg.popVal();
;;   |                 _ = try cg.popVal();
;;   |                 const width: u32 = @intCast(sz);
;;   |                 const word_gas: u32 = if (width == 64) 12 else 6;
;;   |                 const direct_off = if (width == 64) helperOffset("keccak_word64") else helperOffset("keccak_word32");
;;   |                 const off_op = try offsetOf(cg, off_val);
;;   |                 const top_home = vs.home(vs.len() + 1);
;;   |                 const dest = try vs.alloc4();
;;   |                 const slow = try cg.newLabel();
;;   |                 const done = try cg.newLabel();
;;   | 
;;   |                 try e.ldr(T.c, R.helpers, direct_off);
;;   |                 try cg.cbz(T.c, slow);
;;   |                 const skip_bounds = off_op == .constant and off_op.constant + width <= cg.known_mem_bound;
;;   |                 const ptr_loaded = if (skip_bounds) false else try boundsCheckWithPtr(cg, off_op, width, ctxOffset("memory_ptr"), slow);
;;   |                 try e.cmpImm(R.gas, word_gas);
;;   |                 try cg.bcond(.lt, slow);
;;   |                 try e.subImm(R.gas, R.gas, word_gas);
;;   |                 try addressWithLoaded(cg, off_op, ctxOffset("memory_ptr"), ptr_loaded);
;;   |                 const live_caller = liveCallerMask(vs);
;;   |                 if (@popCount(live_caller) <= 4) {
;;   |                     // Inline call saving only the 0..4 live caller-saved registers
;;   |                     // instead of branching to `keccak_direct` (which parks all 14 + lr).
;;   |                     try parkMask(cg, live_caller, false);
;;   |                     try e.mov(0, T.b);
;;   |                     try vs.addOffset(1, R.sp, top_home + 32);
;;   |                     try e.blr(T.c);
;;   |                     try parkMask(cg, live_caller, true);
;;   |                 } else {
;;   |                     try e.mov(T.d, T.b);
;;   |                     try vs.addOffset(T.b, R.sp, top_home + 32);
;;   |                     try e.mov(R.call, T.c);
;;   |                     try cg.bl(.keccak_direct);
;;   |                 }
;;   |                 try vs.loadInto(dest, top_home + 32);
;;   |                 cg.bind(done);
;;   | 
;;   |                 try cg.slows.append(cg.allocator, .{
;;   |                     .kind = .keccak,
;;   |                     .helper = instr.shape().helper,
;;   |                     .entry = slow,
;;   |                     .done = done,
;;   |                     .count = 2,
;;   |                     .operands = .{ off_op, .{ .constant = sz }, .{ .constant = 0 } },
;;   |                     .dest = dest,
;;   |                     .top_home = top_home,
;;   |                     .rem_gas = cg.seg_remaining_gas,
;;   |                 });
;;   |                 if (off_op == .constant) {
;;   |                     const aligned = (@as(u64, @intCast(off_op.constant)) + width + 31) & ~@as(u64, 31);
;;   |                     if (aligned > cg.known_mem_bound) cg.known_mem_bound = aligned;
;;   |                 }
;;   |                 releaseOperand(cg, off_op);
;;   |                 return vs.pushLimbs(dest);
;;   |             }
;;   |         }
;;   |     }
;;   |     return cg.ctxCall(instr.shape().helper, null, 2, 1);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const n0 (_ BitVec 32))
(declare-const checked_items (_ BitVec 32))
(declare-const checked_growth (_ BitVec 32))
(declare-const sp_growth (_ BitVec 32))
(declare-const pops (_ BitVec 32))
(declare-const pushes (_ BitVec 32))
(define-fun cap () (_ BitVec 32) #x00000400)
(define-fun z () (_ BitVec 32) #x00000000)
(define-fun n1 () (_ BitVec 32) (bvadd n0 sp_growth))
(define-fun call_delta () (_ BitVec 32) (bvsub pushes pops))
(define-fun net_delta () (_ BitVec 32) (bvadd sp_growth call_delta))
(define-fun n2 () (_ BitVec 32) (bvadd n0 net_delta))
(define-fun raw_items () (_ BitVec 32) (bvadd checked_items net_delta))
(define-fun new_items () (_ BitVec 32) (ite (bvsgt pushes raw_items) pushes raw_items))
(define-fun raw_growth () (_ BitVec 32) (bvsub checked_growth net_delta))
(define-fun new_growth () (_ BitVec 32) (ite (bvsgt z raw_growth) z raw_growth))

;; ---- Hypotheses
; n0 in [0..1024]
(assert (and (bvsge n0 z) (bvsle n0 cap)))
; checked_items sound before call
(assert (and (bvsge checked_items z) (bvsle checked_items n0)))
; checked_growth sound before call
(assert (and (bvsge checked_growth z) (bvsle checked_growth (bvsub cap n0))))
; sp_growth in [-1024..1024]
(assert (and (bvsge sp_growth #xFFFFFC00) (bvsle sp_growth cap)))
; pops/pushes in [0..16]
(assert (and (bvsge pops z) (bvsle pops #x00000010) (bvsge pushes z) (bvsle pushes #x00000010)))
; flushed height valid and has pops items
(assert (and (bvsge n1 pops) (bvsle n1 cap)))
; post-call height valid
(assert (and (bvsge n2 z) (bvsle n2 cap)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
     (bvsge new_items z)
     (bvsle new_items n2)
     (bvsge new_growth z)
     (bvsle new_growth (bvsub cap n2)))))
(check-sat)
(exit)
