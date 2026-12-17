;; ==========================================================================
;; Theorem : template_skeleton_set_coverage
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   Model makeHotTag's final OR with 1 using an arbitrary 64-bit pre-OR value.
;;   For the 2048 sets and four ways of TemplateStore, the shared lookup and insertion
;;   index equals the ordinal of the odd tag modulo 2048. For every set and every
;;   replacement way, an odd tag selects both. The model assumes the widths in
;;   TemplateStore and makes no claim about the distribution of contract hashes.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/jit_cache.zig:504 (makeHotTag)
;;   |         fn makeHotTag(hash: *const [32]u8, options_bits: u64) u64 {
;;   |             const w0 = std.mem.readInt(u64, hash[0..8], .little);
;;   |             const w1 = std.mem.readInt(u64, hash[8..16], .little);
;;   |             const w2 = std.mem.readInt(u64, hash[16..24], .little);
;;   |             const w3 = std.mem.readInt(u64, hash[24..32], .little);
;;   |             var h = w0 ^ (w1 *% 0x9E37_79B9_7F4A_7C15);
;;   |             h ^= w2 *% 0xBF58_476D_1CE4_E5B9;
;;   |             h ^= w3 *% 0x94D0_49BB_1331_11EB;
;;   |             h ^= options_bits *% 0xD6E8_FEB8_6659_FD93;
;;   |             h ^= h >> 30;
;;   |             h *%= 0xBF58_476D_1CE4_E5B9;
;;   |             h ^= h >> 27;
;;   |             return h | 1;
;;   |         }
;; --- src/jit/template.zig:498 (skelCacheIndex)
;;   |     inline fn skelCacheIndex(htag: u64) usize {
;;   |         return @as(usize, @truncate(htag >> 1)) & (skel_cache_sets - 1);
;;   |     }
;; --- src/jit/template.zig:502 (findSkelCache)
;;   |     fn findSkelCache(self: *TemplateStore, htag: u64) ?*SkelCacheSlot {
;;   |         const set = &self.skel_cache[skelCacheIndex(htag)];
;;   |         for (set) |*slot| {
;;   |             if (slot.htag == htag) return slot;
;;   |         }
;;   |         return null;
;;   |     }
;; --- src/jit/template.zig:510 (allocSkelCache)
;;   |     fn allocSkelCache(self: *TemplateStore, htag: u64) *SkelCacheSlot {
;;   |         const set = &self.skel_cache[skelCacheIndex(htag)];
;;   |         for (set) |*slot| {
;;   |             if (slot.htag == 0 or slot.htag == htag) return slot;
;;   |         }
;;   |         // Prefer replacing a non-family singleton slot over a clone-family member.
;;   |         for (set) |*slot| {
;;   |             if (slot.family_idx == none_u16) return slot;
;;   |         }
;;   |         return &set[@as(usize, @truncate(htag >> 12)) & (skel_cache_ways - 1)];
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const raw (_ BitVec 64))
(declare-const target_set (_ BitVec 11))
(declare-const target_way (_ BitVec 2))
(define-fun tag () (_ BitVec 64) (bvor raw (_ bv1 64)))
(define-fun idx ((t (_ BitVec 64))) (_ BitVec 64)
  (bvand (bvlshr t (_ bv1 64)) (_ bv2047 64)))
(define-fun way ((t (_ BitVec 64))) (_ BitVec 64)
  (bvand (bvlshr t (_ bv12 64)) (_ bv3 64)))
(define-fun witness () (_ BitVec 64)
  (concat (_ bv0 50) target_way target_set #b1))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvult (idx tag) (_ bv2048 64))
     (= (idx tag) (bvurem (bvudiv (bvsub tag (_ bv1 64)) (_ bv2 64)) (_ bv2048 64)))
     (= (idx witness) ((_ zero_extend 53) target_set))
     (= (way witness) ((_ zero_extend 62) target_way)))))
(check-sat)
(exit)
