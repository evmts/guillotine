;; ==========================================================================
;; Theorem : lru_cache_capacity_conservation
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 capacity >= 1 and ALL (size, free_count) satisfying
;;   0 <= size <= capacity and size + free_count == capacity:
;;   LruCache put (hit, miss-with-free, miss-with-evictLru), remove (hit, miss), and clear
;;   all preserve 0 <= size' <= capacity and size' + free_count' == capacity without u64 underflow.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/storage/lru_cache.zig:105 (put)
;;   |         pub fn put(self: *Self, key: K, value: V) Error!?EvictedItem {
;;   |             // Update existing entry
;;   |             if (self.map.get(key)) |idx| {
;;   |                 self.nodes[idx].value = value;
;;   |                 self.moveToFront(idx);
;;   |                 return null;
;;   |             }
;;   | 
;;   |             // The map holds at most `capacity` keys and was sized for them in `init`, so
;;   |             // this never allocates; it only guarantees the insert below has a slot
;;   |             // before the cache is modified.
;;   |             try self.map.ensureTotalCapacity(@intCast(config.capacity));
;;   | 
;;   |             // Need to add new entry
;;   |             var evicted: ?EvictedItem = null;
;;   | 
;;   |             // Take a free node, evicting the least recently used entry when none is free.
;;   |             const idx = self.allocateNode() orelse blk: {
;;   |                 evicted = self.evictLru() orelse return Error.LruCacheCorrupted;
;;   |                 break :blk self.allocateNode() orelse return Error.LruCacheCorrupted;
;;   |             };
;;   |             self.nodes[idx] = .{
;;   |                 .key = key,
;;   |                 .value = value,
;;   |                 .prev = INVALID_INDEX,
;;   |                 .next = self.head,
;;   |                 .in_use = true,
;;   |             };
;;   | 
;;   |             // Update head's prev pointer if it exists
;;   |             if (self.head != INVALID_INDEX) {
;;   |                 self.nodes[self.head].prev = idx;
;;   |             }
;;   | 
;;   |             // Update head
;;   |             self.head = idx;
;;   | 
;;   |             // Update tail if this is the first node
;;   |             if (self.tail == INVALID_INDEX) {
;;   |                 self.tail = idx;
;;   |             }
;;   | 
;;   |             // Add to map; capacity was reserved above.
;;   |             self.map.putAssumeCapacityNoClobber(key, idx);
;;   |             self.size += 1;
;;   | 
;;   |             return evicted;
;;   |         }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const cap (_ BitVec 64))
(declare-const size (_ BitVec 64))
(declare-const free_cnt (_ BitVec 64))
(define-fun inv ((s (_ BitVec 64)) (f (_ BitVec 64))) Bool
  (and (bvule s cap)
       (bvule f cap)
       (= (bvadd s f) cap)))
; put miss with free slot (free_cnt > 0)
(define-fun s_put_free () (_ BitVec 64) (bvadd size #x0000000000000001))
(define-fun f_put_free () (_ BitVec 64) (bvsub free_cnt #x0000000000000001))
; put miss with evictLru (free_cnt == 0 => size == cap >= 1)
(define-fun s_evict () (_ BitVec 64) (bvsub size #x0000000000000001))
(define-fun f_evict () (_ BitVec 64) (bvadd free_cnt #x0000000000000001))
(define-fun s_put_evict () (_ BitVec 64) (bvadd s_evict #x0000000000000001))
(define-fun f_put_evict () (_ BitVec 64) (bvsub f_evict #x0000000000000001))
; remove hit (size > 0)
(define-fun s_rem () (_ BitVec 64) (bvsub size #x0000000000000001))
(define-fun f_rem () (_ BitVec 64) (bvadd free_cnt #x0000000000000001))

;; ---- Hypotheses
; capacity >= 1
(assert (bvuge cap #x0000000000000001))
; invariant holds before transition
(assert (inv size free_cnt))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (=> (bvugt free_cnt #x0000000000000000) (inv s_put_free f_put_free))
     (=> (= free_cnt #x0000000000000000)
         (and (bvugt size #x0000000000000000)
              (inv s_evict f_evict)
              (inv s_put_evict f_put_evict)))
     (=> (bvugt size #x0000000000000000) (inv s_rem f_rem))
     (inv #x0000000000000000 cap))))
(check-sat)
(exit)
