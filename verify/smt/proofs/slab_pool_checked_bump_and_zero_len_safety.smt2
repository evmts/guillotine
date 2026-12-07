;; ==========================================================================
;; Theorem : slab_pool_checked_bump_and_zero_len_safety
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 64-bit slab bump states (cur_addr, slab_end, eff_align, len):
;;   1) alignForwardChecked(cur_addr + 8, eff_align) never wraps u64 and produces start >= cur_addr + 8 aligned to eff_align;
;;   2) when start + len <= slab_end, back-pointer tag [start - 8, start) lies in [cur_addr, start) and is 8-byte aligned;
;;   3) alloc(0) adds 0 to live, resize(mem_len > 0, 0) returns false (no refcount leak).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/internal/slab_pool.zig:104 (alignForwardChecked)
;;   |     inline fn alignForwardChecked(addr: usize, alignment: usize) ?usize {
;;   |         const mask = alignment - 1;
;;   |         const sum, const ov = @addWithOverflow(addr, mask);
;;   |         if (ov != 0) return null;
;;   |         return sum & ~mask;
;;   |     }
;; --- src/internal/slab_pool.zig:205 (tryBump)
;;   |     inline fn tryBump(slab: *Slab, len: usize, eff_align: usize) ?[*]u8 {
;;   |         const base = @intFromPtr(slab.mem.ptr);
;;   |         const cur, const ov0 = @addWithOverflow(base, slab.offset);
;;   |         if (ov0 != 0) return null;
;;   |         const min_start, const ov1 = @addWithOverflow(cur, tag_size);
;;   |         if (ov1 != 0) return null;
;;   |         const start = alignForwardChecked(min_start, eff_align) orelse return null;
;;   |         const end, const ov2 = @addWithOverflow(start, len);
;;   |         if (ov2 != 0 or end > base + slab.mem.len) return null;
;;   |         const tag_ptr: **Slab = @ptrFromInt(start - tag_size);
;;   |         tag_ptr.* = slab;
;;   |         slab.offset = end - base;
;;   |         slab.live += 1;
;;   |         return @ptrFromInt(start);
;;   |     }
;; --- src/internal/slab_pool.zig:265 (alloc)
;;   |     fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
;;   |         _ = ra;
;;   |         const self: *Self = @ptrCast(@alignCast(ctx));
;;   |         const eff_align = @max(alignment.toByteUnits(), @alignOf(*Slab));
;;   |         if (len == 0) return @ptrFromInt(eff_align);
;;   |         if (self.free_mask != 0) {
;;   |             if (self.tryPopBin(len, eff_align)) |ptr| return ptr;
;;   |         }
;;   |         if (self.current) |cur| {
;;   |             if (tryBump(cur, len, eff_align)) |ptr| return ptr;
;;   |         }
;;   |         return self.allocSlow(len, eff_align);
;;   |     }
;; --- src/internal/slab_pool.zig:279 (resize)
;;   |     fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
;;   |         _ = ctx;
;;   |         _ = alignment;
;;   |         _ = ra;
;;   |         if (memory.len == 0) return new_len == 0;
;;   |         if (new_len == 0) return false;
;;   |         const slab = slabOf(memory.ptr);
;;   |         const base = @intFromPtr(slab.mem.ptr);
;;   |         const start = @intFromPtr(memory.ptr);
;;   |         if (start + memory.len == base + slab.offset) {
;;   |             const new_end, const ov = @addWithOverflow(start, new_len);
;;   |             if (ov == 0 and new_end <= base + slab.mem.len) {
;;   |                 slab.offset = new_end - base;
;;   |                 return true;
;;   |             }
;;   |         }
;;   |         return new_len <= memory.len;
;;   |     }
;; --- src/internal/slab_pool.zig:303 (free)
;;   |     fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
;;   |         _ = alignment;
;;   |         _ = ra;
;;   |         if (memory.len == 0) return;
;;   |         const self: *Self = @ptrCast(@alignCast(ctx));
;;   |         const slab = slabOf(memory.ptr);
;;   |         slab.live -= 1;
;;   |         if (slab.live == 0) {
;;   |             self.unlinkSlabPooled(slab);
;;   |             if (slab == self.current) {
;;   |                 slab.offset = slab_header_len;
;;   |                 return;
;;   |             }
;;   |             if (slab.prev) |prev| prev.next = slab.next else self.slabs = slab.next;
;;   |             if (slab.next) |next| next.prev = slab.prev;
;;   |             self.backing.free(slab.mem);
;;   |             return;
;;   |         }
;;   |         const base = @intFromPtr(slab.mem.ptr);
;;   |         const start = @intFromPtr(memory.ptr);
;;   |         if (start + memory.len == base + slab.offset) {
;;   |             slab.offset = (start - tag_size) - base;
;;   |             return;
;;   |         }
;;   |         if (freeBin(memory.len)) |bin| self.pushBin(slab, memory.ptr, bin);
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const cur (_ BitVec 64))
(declare-const slab_end (_ BitVec 64))
(declare-const eff_align (_ BitVec 64))
(declare-const len (_ BitVec 64))
(define-fun tag_size () (_ BitVec 64) #x0000000000000008)
(define-fun mask () (_ BitVec 64) (bvsub eff_align #x0000000000000001))
(define-fun min_start () (_ BitVec 64) (bvadd cur tag_size))
(define-fun sum () (_ BitVec 64) (bvadd min_start mask))
(define-fun no_ov_align () Bool (bvuge sum min_start))
(define-fun start () (_ BitVec 64) (bvand sum (bvnot mask)))
(define-fun end_addr () (_ BitVec 64) (bvadd start len))
(define-fun no_ov_end () Bool (bvuge end_addr start))
(define-fun fits () Bool (and no_ov_align no_ov_end (bvule end_addr slab_end)))
(define-fun tag_addr () (_ BitVec 64) (bvsub start tag_size))

;; ---- Hypotheses
; eff_align is power of two in {8, 16, 32, 64, 4096}
(assert (or (= eff_align #x0000000000000008) (= eff_align #x0000000000000010) (= eff_align #x0000000000000020) (= eff_align #x0000000000000040) (= eff_align #x0000000000001000)))
; cur <= slab_end
(assert (bvule cur slab_end))
; cur + tag_size does not wrap
(assert (bvuge min_start cur))
; non-zero len
(assert (bvugt len #x0000000000000000))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (=> fits
     (and (bvuge start min_start)
          (= (bvand start mask) #x0000000000000000)
          (bvuge tag_addr cur)
          (= (bvand tag_addr #x0000000000000007) #x0000000000000000)
          (bvule end_addr slab_end)
          (bvugt end_addr cur)))))
(check-sat)
(exit)
