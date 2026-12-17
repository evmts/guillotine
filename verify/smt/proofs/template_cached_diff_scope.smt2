;; ==========================================================================
;; Theorem : template_cached_diff_scope
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For every candidate tag, reference tag, family pair, generation and flags,
;;   a resident entry must be compared. A non-reference candidate may skip comparison
;;   only if it was compared in this same, never-installed family. Model the guard
;;   in needsTemplateDiff, assuming nonzero installed generations, stable reference
;;   tags and monotone mask growth during initial warmup. This does not model compilation.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/template.zig:279 (needsTemplateDiff)
;;   |         fn needsTemplateDiff(self: *const SkelCacheSlot, family_idx: u16, fam: *const Family, resident: bool) bool {
;;   |             if (resident) return true;
;;   |             if (self.htag == fam.ref_htag) return false;
;;   |             return self.family_idx != family_idx or fam.entry_gen != 0 or (self.flags & flag_diffed) == 0;
;;   |         }
;; --- src/jit/template.zig:645 (observeMiss)
;;   |     pub fn observeMiss(
;;   |         self: *TemplateStore,
;;   |         htag: u64,
;;   |         code: []const u8,
;;   |         options_bits: u64,
;;   |         entry_gens: []const u32,
;;   |         count_miss_hit: bool,
;;   |     ) MissAction {
;;   |         var cache_slot: *SkelCacheSlot = undefined;
;;   |         var skel_key: u64 = 0;
;;   |         var body_len: u32 = 0;
;;   |         if (self.findSkelCache(htag)) |existing| {
;;   |             cache_slot = existing;
;;   |             if ((cache_slot.flags & SkelCacheSlot.flag_ineligible) != 0) return .none;
;;   |             skel_key = cache_slot.skel_key;
;;   |             body_len = cache_slot.body_len;
;;   |         } else {
;;   |             const sk = computeSkeleton(code);
;;   |             skel_key = makeSkelKey(sk, options_bits);
;;   |             body_len = sk.body_len;
;;   |             cache_slot = self.allocSkelCache(htag);
;;   |             cache_slot.* = .{
;;   |                 .htag = htag,
;;   |                 .skel_key = skel_key,
;;   |                 .body_len = body_len,
;;   |             };
;;   |         }
;;   | 
;;   |         const slot = self.touchSkelSlot(skel_key, body_len, htag);
;;   |         if (count_miss_hit) {
;;   |             slot.pooled_calls +|= 1;
;;   |             slot.pooled_hits +|= 1;
;;   |         }
;;   |         if (slot.distinct_hashes < 2) return .none;
;;   | 
;;   |         // Allocate a Family slot on the first confirmation of a 2nd distinct clone.
;;   |         if (slot.family_idx == none_u16) {
;;   |             if (self.family_count >= max_families) return .none;
;;   |             if (self.ref_body_bytes + body_len > max_ref_body_bytes) return .none;
;;   |             const ref_copy = self.allocator.dupe(u8, code[0..body_len]) catch return .none;
;;   |             const fidx = self.family_count;
;;   |             self.family_count += 1;
;;   |             self.ref_body_bytes += body_len;
;;   |             self.families[fidx] = .{
;;   |                 .key = skel_key,
;;   |                 .options_bits = options_bits,
;;   |                 .ref_body = ref_copy,
;;   |                 .ref_htag = htag,
;;   |             };
;;   |             slot.family_idx = fidx;
;;   |             cache_slot.family_idx = fidx;
;;   |             return .none;
;;   |         }
;;   | 
;;   |         const fam = &self.families[slot.family_idx];
;;   |         if (fam.ineligible) return .none;
;;   | 
;;   |         // Check whether an already-compiled template Entry is still resident.
;;   |         const resident = fam.entry_idx != none_u32 and
;;   |             fam.entry_idx < entry_gens.len and
;;   |             entry_gens[fam.entry_idx] == fam.entry_gen;
;;   |         if (!resident and fam.entry_idx != none_u32) {
;;   |             fam.entry_idx = none_u32;
;;   |             fam.pending_widen = false;
;;   |         }
;;   | 
;;   |         const needs_diff = cache_slot.needsTemplateDiff(slot.family_idx, fam, resident);
;;   |         cache_slot.family_idx = slot.family_idx;
;;   |         if (needs_diff) {
;;   |             const active_mask = if (fam.pending_widen) &fam.pending_mask else &fam.param_mask;
;;   |             switch (diffAgainstTemplate(fam.ref_body, code, active_mask)) {
;;   |                 .incompatible => {
;;   |                     cache_slot.flags |= SkelCacheSlot.flag_ineligible;
;;   |                     return .none;
;;   |                 },
;;   |                 .match_existing => {
;;   |                     cache_slot.flags |= SkelCacheSlot.flag_diffed;
;;   |                     if (htag != fam.ref_htag) fam.diffed = true;
;;   |                     if (resident) {
;;   |                         if (fam.pending_widen) {
;;   |                             return .{ .widen_existing = .{
;;   |                                 .family_idx = slot.family_idx,
;;   |                                 .entry_idx = fam.entry_idx,
;;   |                                 .entry_gen = fam.entry_gen,
;;   |                                 .new_mask = fam.pending_mask,
;;   |                             } };
;;   |                         }
;;   |                         return .{ .bind_existing = .{
;;   |                             .family_idx = slot.family_idx,
;;   |                             .entry_idx = fam.entry_idx,
;;   |                             .entry_gen = fam.entry_gen,
;;   |                         } };
;;   |                     }
;;   |                 },
;;   |                 .needs_widen => |widened| {
;;   |                     cache_slot.flags |= SkelCacheSlot.flag_diffed;
;;   |                     fam.diffed = true;
;;   |                     if (resident) {
;;   |                         return .{ .widen_existing = .{
;;   |                             .family_idx = slot.family_idx,
;;   |                             .entry_idx = fam.entry_idx,
;;   |                             .entry_gen = fam.entry_gen,
;;   |                             .new_mask = widened,
;;   |                         } };
;;   |                     }
;;   |                     fam.param_mask = widened;
;;   |                 },
;;   |             }
;;   |         }
;;   | 
;;   |         if (!fam.diffed) return .none;
;;   |         return .{ .ready_to_compile = .{
;;   |             .family_idx = slot.family_idx,
;;   |             .pooled_hits = slot.pooled_hits,
;;   |             .pooled_calls = slot.pooled_calls,
;;   |             .body_len = body_len,
;;   |             .mask = fam.param_mask,
;;   |         } };
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const resident Bool)
(declare-const tag (_ BitVec 64))
(declare-const ref_tag (_ BitVec 64))
(declare-const prev_family (_ BitVec 16))
(declare-const family (_ BitVec 16))
(declare-const gen (_ BitVec 32))
(declare-const flags (_ BitVec 8))
(define-fun compare () Bool
  (ite resident true
    (ite (= tag ref_tag) false
      (or (distinct prev_family family) (distinct gen #x00000000)
          (= (bvand flags #x02) #x00)))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (=> resident compare)
     (= (not compare)
        (and (not resident)
             (or (= tag ref_tag)
                 (and (= prev_family family) (= gen #x00000000)
                      (= ((_ extract 1 1) flags) #b1))))))))
(check-sat)
(exit)
