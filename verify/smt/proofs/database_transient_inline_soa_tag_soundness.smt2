;; ==========================================================================
;; Theorem : database_transient_inline_soa_tag_soundness
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL `(addr, key)` and stored slot `(s_addr, s_key)` in `src/storage/database.zig`
;;   (`transientTag`, `TransientInlineStore.find`, `restoreTransientInline`):
;;   1) equal `(addr, key)` ALWAYS produce equal `transientTag` (zero false negatives on tag pre-filter);
;;   2) the guarded predicate `(tag == s_tag && key == s_key && addr == s_addr)` is identically
;;      equivalent to `(key == s_key && addr == s_addr)` (tag collisions can never cause false positives).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/storage/database.zig:729 (transientTag)
;;   |     inline fn transientTag(address: [20]u8, key: u256) u64 {
;;   |         const k0: u64 = @truncate(key);
;;   |         const k1: u64 = @truncate(key >> 64);
;;   |         const k2: u64 = @truncate(key >> 128);
;;   |         const k3: u64 = @truncate(key >> 192);
;;   |         const a0 = std.mem.readInt(u64, address[0..8], .little);
;;   |         const a1 = std.mem.readInt(u64, address[8..16], .little);
;;   |         const a2: u64 = std.mem.readInt(u32, address[16..20], .little);
;;   |         const h = (k0 ^ a0) +% ((k1 ^ a1) *% 0x9E37_79B9_7F4A_7C15) +% ((k2 ^ k3 ^ a2) *% 0xBF58_476D_1CE4_E5B9);
;;   |         return h ^ (h >> 32);
;;   |     }
;; --- src/storage/database.zig:793 (restoreTransientInline)
;;   |     fn restoreTransientInline(
;;   |         store: *TransientInlineStore,
;;   |         len_ptr: *u8,
;;   |         key: StorageKey,
;;   |         previous: ?u256,
;;   |     ) void {
;;   |         const len: usize = len_ptr.*;
;;   |         const tag = transientTag(key.address, key.key);
;;   |         if (store.find(len, tag, key.address, key.key)) |i| {
;;   |             if (previous) |val| {
;;   |                 store.values[i] = val;
;;   |                 store.undo_epochs[i] = 0;
;;   |             } else {
;;   |                 const last = len - 1;
;;   |                 if (i < last) {
;;   |                     store.tags[i] = store.tags[last];
;;   |                     store.keys[i] = store.keys[last];
;;   |                     store.values[i] = store.values[last];
;;   |                     store.undo_epochs[i] = store.undo_epochs[last];
;;   |                     store.addresses[i] = store.addresses[last];
;;   |                 }
;;   |                 len_ptr.* = @intCast(last);
;;   |             }
;;   |             return;
;;   |         }
;;   |         if (previous) |val| {
;;   |             if (len < store.tags.len) {
;;   |                 store.tags[len] = tag;
;;   |                 store.keys[len] = key.key;
;;   |                 store.values[len] = val;
;;   |                 store.undo_epochs[len] = 0;
;;   |                 store.addresses[len] = key.address;
;;   |                 len_ptr.* = @intCast(len + 1);
;;   |             }
;;   |         }
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const k0 (_ BitVec 64))
(declare-const k1 (_ BitVec 64))
(declare-const k2 (_ BitVec 64))
(declare-const k3 (_ BitVec 64))
(declare-const a0 (_ BitVec 64))
(declare-const a1 (_ BitVec 64))
(declare-const a2 (_ BitVec 32))
(declare-const sk0 (_ BitVec 64))
(declare-const sk1 (_ BitVec 64))
(declare-const sk2 (_ BitVec 64))
(declare-const sk3 (_ BitVec 64))
(declare-const sa0 (_ BitVec 64))
(declare-const sa1 (_ BitVec 64))
(declare-const sa2 (_ BitVec 32))
(define-fun ttag ((x0 (_ BitVec 64)) (x1 (_ BitVec 64)) (x2 (_ BitVec 64)) (x3 (_ BitVec 64))
                  (y0 (_ BitVec 64)) (y1 (_ BitVec 64)) (y2 (_ BitVec 32))) (_ BitVec 64)
  (let ((h (bvadd (bvxor x0 y0)
                  (bvadd (bvmul (bvxor x1 y1) #x9e3779b97f4a7c15)
                         (bvmul (bvxor x2 (bvxor x3 ((_ zero_extend 32) y2))) #xbf58476d1ce4e5b9)))))
    (bvxor h (bvlshr h #x0000000000000020))))
(define-fun exact_eq () Bool
  (and (= k0 sk0) (= k1 sk1) (= k2 sk2) (= k3 sk3) (= a0 sa0) (= a1 sa1) (= a2 sa2)))
(define-fun tag_eq () Bool
  (= (ttag k0 k1 k2 k3 a0 a1 a2) (ttag sk0 sk1 sk2 sk3 sa0 sa1 sa2)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (=> exact_eq tag_eq)
     (= (and tag_eq exact_eq) exact_eq))))
(check-sat)
(exit)
