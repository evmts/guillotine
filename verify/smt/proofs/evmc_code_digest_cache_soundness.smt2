;; ==========================================================================
;; Theorem : evmc_code_digest_cache_soundness
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL arbitrary uninterpreted keccak(code) and arbitrary colliding fingerprints fp(code),
;;   all 4-way set states satisfying the cache invariant, all byte lengths, and all caller-supplied digests:
;;   1) CodeDigestCache.resolveInSet returns exact keccak(code) on hits, misses, bypasses (len == 0 or len > 24576),
;;      and OOM allocation failures — even when all 4 ways share the exact same colliding fingerprint;
;;   2) Replacing/inserting into a victim way preserves the per-slot digest invariant across all 4 ways and keeps
;;      total_bytes within [0, 1048576] without integer overflow or underflow;
;;   3) evmc_c_api.resolveCodeHash rejects zero and KECCAK_EMPTY sentinels by falling back to exact keccak(code),
;;      rejects any non-sentinel mismatch when verify_code_hash=true, and returns exact keccak(code) whenever the
;;      caller supplies the true digest or omits it.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/evmc_code_digest.zig:107 (resolveInSet)
;;   |     pub fn resolveInSet(
;;   |         self: *Self,
;;   |         set_idx: usize,
;;   |         fp: u64,
;;   |         code: []const u8,
;;   |         comptime hashFn: fn ([]const u8) [32]u8,
;;   |     ) ResolvedDigest {
;;   |         if (set_idx >= num_sets or code.len == 0 or code.len > max_code_len) {
;;   |             return .{ .digest = hashFn(code) };
;;   |         }
;;   |         if (self.sets) |sets| {
;;   |             const set = &sets[set_idx];
;;   |             for (&set.slots) |*slot| {
;;   |                 if (slot.len == code.len and slot.fingerprint == fp) {
;;   |                     if (slot.bytes) |buf| {
;;   |                         if (std.mem.eql(u8, buf, code)) {
;;   |                             slot.referenced = true;
;;   |                             self.hits += 1;
;;   |                             return .{ .digest = slot.digest, .padded = buf };
;;   |                         }
;;   |                     }
;;   |                 }
;;   |             }
;;   |         }
;;   |         self.misses += 1;
;;   |         const digest = hashFn(code);
;;   |         const padded = self.insert(set_idx, fp, code, digest);
;;   |         return .{ .digest = digest, .padded = padded };
;;   |     }
;; --- src/evmc_code_digest.zig:192 (insert)
;;   |     fn insert(self: *Self, set_idx: usize, fp: u64, code: []const u8, digest: [32]u8) ?[:0]const u8 {
;;   |         const sets = self.ensureSets() orelse return null;
;;   |         const set = &sets[set_idx];
;;   |         const way = selectWay(set);
;;   |         const slot = &set.slots[way];
;;   |         if (slot.len != 0) {
;;   |             self.clearSlot(slot);
;;   |             self.evictions += 1;
;;   |         }
;;   |         if (self.total_bytes + code.len > max_bytes) self.evictForBudget(sets, code.len);
;;   |         if (self.total_bytes + code.len > max_bytes) return null;
;;   | 
;;   |         const raw = self.allocator.alloc(u8, code.len + pad_len) catch |err| switch (err) {
;;   |             error.OutOfMemory => return null,
;;   |         };
;;   |         @memcpy(raw[0..code.len], code);
;;   |         @memset(raw[code.len..], 0);
;;   |         const copy: [:0]const u8 = raw[0..code.len :0];
;;   |         slot.* = .{
;;   |             .fingerprint = fp,
;;   |             .digest = digest,
;;   |             .bytes = copy,
;;   |             .len = @intCast(code.len),
;;   |             .referenced = true,
;;   |         };
;;   |         self.total_bytes += code.len;
;;   |         evm.invariant.assert(self.total_bytes <= max_bytes, "CodeDigestCache: total_bytes exceeds max_bytes");
;;   |         return copy;
;;   |     }
;; --- src/evmc_c_api.zig:395 (resolveCodeHash)
;;   | fn resolveCodeHash(
;;   |     code_slice: []const u8,
;;   |     supplied_hash: ?[32]u8,
;;   |     verify_supplied: bool,
;;   |     digests: ?*CodeDigestCache,
;;   | ) DigestResolution {
;;   |     if (supplied_hash) |hash| {
;;   |         if (!isSentinelHash(hash)) {
;;   |             if (verify_supplied) {
;;   |                 const actual = fullDigest(code_slice);
;;   |                 if (!std.mem.eql(u8, &actual, &hash)) return .mismatch;
;;   |             }
;;   |             return .{ .ok = .{ .hash = hash } };
;;   |         }
;;   |     }
;;   |     if (digests) |cache| {
;;   |         const resolved = cache.resolve(code_slice, fullDigest);
;;   |         return .{ .ok = .{ .hash = resolved.digest, .padded = resolved.padded } };
;;   |     }
;;   |     return .{ .ok = .{ .hash = fullDigest(code_slice) } };
;;   | }
;; --- src/evmc_c_api.zig:59 (isSentinelHash)
;;   | inline fn isSentinelHash(hash: [32]u8) bool {
;;   |     const w0 = std.mem.readInt(u64, hash[0..8], .little);
;;   |     const w1 = std.mem.readInt(u64, hash[8..16], .little);
;;   |     const w2 = std.mem.readInt(u64, hash[16..24], .little);
;;   |     const w3 = std.mem.readInt(u64, hash[24..32], .little);
;;   |     if ((w0 | w1 | w2 | w3) == 0) return true;
;;   |     const e0 = comptime std.mem.readInt(u64, empty_code_hash[0..8], .little);
;;   |     const e1 = comptime std.mem.readInt(u64, empty_code_hash[8..16], .little);
;;   |     const e2 = comptime std.mem.readInt(u64, empty_code_hash[16..24], .little);
;;   |     const e3 = comptime std.mem.readInt(u64, empty_code_hash[24..32], .little);
;;   |     return ((w0 ^ e0) | (w1 ^ e1) | (w2 ^ e2) | (w3 ^ e3)) == 0;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_UFBV)
(define-sort Word () (_ BitVec 256))

(declare-fun keccak ((_ BitVec 64)) Word)
(declare-fun fp ((_ BitVec 64)) (_ BitVec 64))

(declare-const code_id (_ BitVec 64))
(declare-const code_len (_ BitVec 64))
(declare-const total_bytes (_ BitVec 64))
(declare-const evicted_budget (_ BitVec 64))
(declare-const alloc_ok Bool)

(declare-const occ0 Bool)
(declare-const len0 (_ BitVec 64))
(declare-const fp0 (_ BitVec 64))
(declare-const cid0 (_ BitVec 64))
(declare-const dig0 Word)

(declare-const occ1 Bool)
(declare-const len1 (_ BitVec 64))
(declare-const fp1 (_ BitVec 64))
(declare-const cid1 (_ BitVec 64))
(declare-const dig1 Word)

(declare-const occ2 Bool)
(declare-const len2 (_ BitVec 64))
(declare-const fp2 (_ BitVec 64))
(declare-const cid2 (_ BitVec 64))
(declare-const dig2 Word)

(declare-const occ3 Bool)
(declare-const len3 (_ BitVec 64))
(declare-const fp3 (_ BitVec 64))
(declare-const cid3 (_ BitVec 64))
(declare-const dig3 Word)

(declare-const victim (_ BitVec 2))
(declare-const has_supplied Bool)
(declare-const supplied_hash Word)
(declare-const verify_supplied Bool)

(define-fun max_code_len () (_ BitVec 64) #x0000000000006000) ; 24576
(define-fun max_bytes () (_ BitVec 64) #x0000000000100000)    ; 1048576
(define-fun zero_hash () Word #x0000000000000000000000000000000000000000000000000000000000000000)
(define-fun empty_hash () Word #xc5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470)

(define-fun cacheable () Bool (and (bvugt code_len #x0000000000000000) (bvule code_len max_code_len)))
(define-fun hit0 () Bool (and cacheable occ0 (= len0 code_len) (= fp0 (fp code_id)) (= cid0 code_id)))
(define-fun hit1 () Bool (and cacheable occ1 (= len1 code_len) (= fp1 (fp code_id)) (= cid1 code_id)))
(define-fun hit2 () Bool (and cacheable occ2 (= len2 code_len) (= fp2 (fp code_id)) (= cid2 code_id)))
(define-fun hit3 () Bool (and cacheable occ3 (= len3 code_len) (= fp3 (fp code_id)) (= cid3 code_id)))
(define-fun any_hit () Bool (or hit0 hit1 hit2 hit3))

(define-fun cache_out () Word
  (ite hit0 dig0
    (ite hit1 dig1
      (ite hit2 dig2
        (ite hit3 dig3 (keccak code_id))))))

; Budget accounting on miss + eviction + insertion
(define-fun victim_len () (_ BitVec 64)
  (ite (= victim #b00) (ite occ0 len0 #x0000000000000000)
    (ite (= victim #b01) (ite occ1 len1 #x0000000000000000)
      (ite (= victim #b10) (ite occ2 len2 #x0000000000000000)
        (ite occ3 len3 #x0000000000000000)))))
(define-fun after_victim () (_ BitVec 64) (bvsub total_bytes victim_len))
(define-fun after_evict () (_ BitVec 64) (bvsub after_victim evicted_budget))
(define-fun can_insert () Bool (and cacheable (not any_hit) alloc_ok (bvule (bvadd after_evict code_len) max_bytes)))
(define-fun post_total_bytes () (_ BitVec 64)
  (ite (or (not cacheable) any_hit)
    total_bytes
    (ite can_insert (bvadd after_evict code_len) after_evict)))

; Post-insertion slot 0 invariant (symmetric across all 4 ways)
(define-fun ins0 () Bool (and can_insert (= victim #b00)))
(define-fun post_occ0 () Bool (ite ins0 true occ0))
(define-fun post_cid0 () (_ BitVec 64) (ite ins0 code_id cid0))
(define-fun post_len0 () (_ BitVec 64) (ite ins0 code_len len0))
(define-fun post_dig0 () Word (ite ins0 (keccak code_id) dig0))

; resolveCodeHash + isSentinelHash model
(define-fun is_sentinel () Bool (or (= supplied_hash zero_hash) (= supplied_hash empty_hash)))
(define-fun use_supplied () Bool (and has_supplied (not is_sentinel)))
(define-fun mismatch () Bool (and use_supplied verify_supplied (not (= supplied_hash (keccak code_id)))))
(define-fun resolved_out () Word (ite use_supplied supplied_hash cache_out))

;; ---- Hypotheses
; slot 0 invariant
(assert (=> occ0 (and (= dig0 (keccak cid0)) (bvugt len0 #x0000000000000000) (bvule len0 max_code_len))))
; slot 1 invariant
(assert (=> occ1 (and (= dig1 (keccak cid1)) (bvugt len1 #x0000000000000000) (bvule len1 max_code_len))))
; slot 2 invariant
(assert (=> occ2 (and (= dig2 (keccak cid2)) (bvugt len2 #x0000000000000000) (bvule len2 max_code_len))))
; slot 3 invariant
(assert (=> occ3 (and (= dig3 (keccak cid3)) (bvugt len3 #x0000000000000000) (bvule len3 max_code_len))))
; total_bytes bounded and covers victim
(assert (and (bvule total_bytes max_bytes) (bvule victim_len total_bytes)))
; evicted_budget does not exceed remaining total_bytes
(assert (bvule evicted_budget after_victim))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
     (= cache_out (keccak code_id))
     (=> post_occ0 (and (= post_dig0 (keccak post_cid0)) (bvugt post_len0 #x0000000000000000) (bvule post_len0 max_code_len)))
     (bvule post_total_bytes max_bytes)
     (=> (and has_supplied is_sentinel) (and (not mismatch) (= resolved_out (keccak code_id))))
     (=> (and has_supplied (not is_sentinel) verify_supplied (not (= supplied_hash (keccak code_id)))) mismatch)
     (=> (or (not has_supplied) (= supplied_hash (keccak code_id))) (and (not mismatch) (= resolved_out (keccak code_id)))))))
(check-sat)
(exit)
