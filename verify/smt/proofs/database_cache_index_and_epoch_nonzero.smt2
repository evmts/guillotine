;; ==========================================================================
;; Theorem : database_cache_index_and_epoch_nonzero
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL (address, key, epoch):
;;   1) Database.transientCacheIndex is strictly < 16;
;;   2) Database.codeIndex is strictly < 256;
;;   3) Database.bumpTransientEpoch(e) is always >= 1 (never returns the 0 sentinel),
;;      and strictly increases when e < maxInt(u64).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/storage/database.zig:598 (transientCacheIndex)
;;   |     inline fn transientCacheIndex(address: [20]u8, key: u256) usize {
;;   |         return (@as(usize, @truncate(key)) ^ @as(usize, address[19])) & 15;
;;   |     }
;; --- src/storage/database.zig:288 (codeIndex)
;;   |     fn codeIndex(address: [20]u8) u8 {
;;   |         return address[0] ^ address[9] ^ address[19];
;;   |     }
;; --- src/storage/database.zig:602 (bumpTransientEpoch)
;;   |     inline fn bumpTransientEpoch(self: *Database) void {
;;   |         self.transient_epoch = if (self.transient_epoch == std.math.maxInt(u64)) 1 else self.transient_epoch + 1;
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const key Word)
(declare-const addr0 (_ BitVec 8))
(declare-const addr9 (_ BitVec 8))
(declare-const addr19 (_ BitVec 8))
(declare-const epoch (_ BitVec 64))
(define-fun t_idx () (_ BitVec 64)
  (bvand (bvxor ((_ extract 63 0) key) ((_ zero_extend 56) addr19))
         #x000000000000000f))
(define-fun c_idx () (_ BitVec 8) (bvxor (bvxor addr0 addr9) addr19))
(define-fun next_epoch () (_ BitVec 64)
  (ite (= epoch #xffffffffffffffff)
    #x0000000000000001
    (bvadd epoch #x0000000000000001)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvult t_idx #x0000000000000010)
     (bvult ((_ zero_extend 56) c_idx) #x0000000000000100)
     (bvuge next_epoch #x0000000000000001)
     (=> (bvult epoch #xffffffffffffffff) (bvugt next_epoch epoch)))))
(check-sat)
(exit)
