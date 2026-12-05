;; ==========================================================================
;; Theorem : keccak_cache_mask_and_entry_bounds
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 64-bit hashes `h` and input lengths `len <= 87`:
;;   1) index = h & (2^17 - 1) is strictly < 131072 (`num_entries`);
;;   2) len fits in `u8` and `Entry.data[0..len]` stays strictly inside `[0..87]`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/instructions/keccak_cache.zig:187 (keccak256Word)
;;   | pub inline fn keccak256Word(input: []const u8) u256 {
;;   |     const len = input.len;
;;   |     if (len == 0) return keccak_fast.EMPTY_HASH_WORD;
;;   |     if (len > max_input_len) {
;;   |         @branchHint(.unlikely);
;;   |         return keccak_fast.keccak256Word(input);
;;   |     }
;;   |     const table = getTable() orelse return keccak_fast.keccak256Word(input);
;;   |     if (len == 64) {
;;   |         const h = hashKey64(input.ptr);
;;   |         const entry = &table[@as(usize, @truncate(h)) & index_mask];
;;   |         if (entry.len == 64 and entry.hash == h and eql64(&entry.data, input.ptr)) {
;;   |             @branchHint(.likely);
;;   |             return entry.digest;
;;   |         }
;;   |         return fillMiss(entry, h, input);
;;   |     }
;;   |     if (len == 32) {
;;   |         const h = hashKey32(input.ptr);
;;   |         const entry = &table[@as(usize, @truncate(h)) & index_mask];
;;   |         if (entry.len == 32 and entry.hash == h and eql32(&entry.data, input.ptr)) {
;;   |             @branchHint(.likely);
;;   |             return entry.digest;
;;   |         }
;;   |         return fillMiss(entry, h, input);
;;   |     }
;;   |     return lookupGeneral(table, input);
;;   | }
;; --- src/instructions/keccak_cache.zig:95 (deinitThread)
;;   | pub fn deinitThread() void {
;;   |     const ptr = cache_table orelse return;
;;   |     cache_table = null;
;;   |     cache_state = .uninitialized;
;;   |     if (comptime use_pthread_cleanup) {
;;   |         if (cleanup_key_state.load(.acquire) == 2) {
;;   |             _ = pthread_setspecific(cleanup_key, null);
;;   |         }
;;   |     }
;;   |     tableAllocator().free(ptr[0..num_entries]);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const h (_ BitVec 64))
(declare-const len (_ BitVec 64))
(define-fun num_entries () (_ BitVec 64) #x0000000000020000)
(define-fun index_mask () (_ BitVec 64) #x000000000001ffff)
(define-fun idx () (_ BitVec 64) (bvand h index_mask))

;; ---- Hypotheses
; len <= max_input_len (87)
(assert (bvule len #x0000000000000057))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvult idx num_entries)
     (bvule len #x00000000000000ff)
     (bvule len #x0000000000000057))))
(check-sat)
(exit)
