;; ==========================================================================
;; Theorem : database_cache_index_and_epoch_nonzero
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL (address, key, epoch):
;;   1) Database.transientCacheIndex (16-entry low/high XOR hash) is strictly < 16;
;;   2) Database.codeSetIndex (512-set vanity-safe [8..16]/[16..20] mix) is strictly < 512;
;;   3) Database.bumpTransientEpoch(e), bumpStorageEpoch(e), and bumpAccountsEpoch(e) are always >= 1
;;      (never return the 0 sentinel), and strictly increase when e < maxInt(u64).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/storage/database.zig:855 (transientCacheIndex)
;;   |     inline fn transientCacheIndex(address: [20]u8, key: u256) usize {
;;   |         const k0: u64 = @truncate(key);
;;   |         const k3: u64 = @truncate(key >> 192);
;;   |         return @as(usize, @truncate(k0 ^ k3 ^ @as(u64, address[19]))) & (transient_cache_len - 1);
;;   |     }
;; --- src/storage/database.zig:347 (codeSetIndex)
;;   |     inline fn codeSetIndex(address: [20]u8) u9 {
;;   |         const w1 = std.mem.readInt(u64, address[8..16], .little);
;;   |         const w2: u64 = std.mem.readInt(u32, address[16..20], .little);
;;   |         const mixed = w1 ^ (w1 >> 32) ^ w2;
;;   |         return @truncate(mixed ^ (mixed >> 9));
;;   |     }
;; --- src/storage/database.zig:861 (bumpTransientEpoch)
;;   |     inline fn bumpTransientEpoch(self: *Database) void {
;;   |         self.transient_epoch = if (self.transient_epoch == std.math.maxInt(u64)) 1 else self.transient_epoch + 1;
;;   |     }
;; --- src/storage/database.zig:502 (bumpStorageEpoch)
;;   |     inline fn bumpStorageEpoch(self: *Database) void {
;;   |         self.storage_epoch = if (self.storage_epoch == std.math.maxInt(u64)) 1 else self.storage_epoch + 1;
;;   |     }
;; --- src/storage/database.zig:370 (bumpAccountsEpoch)
;;   |     inline fn bumpAccountsEpoch(self: *Database) void {
;;   |         self.accounts_epoch = if (self.accounts_epoch == std.math.maxInt(u64)) 1 else self.accounts_epoch + 1;
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const key Word)
(declare-const addr19 (_ BitVec 8))
(declare-const w1 (_ BitVec 64))
(declare-const w2_32 (_ BitVec 32))
(declare-const epoch (_ BitVec 64))
(define-fun k0 () (_ BitVec 64) ((_ extract 63 0) key))
(define-fun k3 () (_ BitVec 64) ((_ extract 255 192) key))
(define-fun t_idx () (_ BitVec 64)
  (bvand (bvxor (bvxor k0 k3) ((_ zero_extend 56) addr19))
         #x000000000000000f))
(define-fun c_mixed () (_ BitVec 64)
  (bvxor (bvxor w1 (bvlshr w1 #x0000000000000020)) ((_ zero_extend 32) w2_32)))
(define-fun c_idx () (_ BitVec 9)
  ((_ extract 8 0) (bvxor c_mixed (bvlshr c_mixed #x0000000000000009))))
(define-fun next_epoch () (_ BitVec 64)
  (ite (= epoch #xffffffffffffffff)
    #x0000000000000001
    (bvadd epoch #x0000000000000001)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvult t_idx #x0000000000000010)
     (bvult ((_ zero_extend 55) c_idx) #x0000000000000200)
     (bvuge next_epoch #x0000000000000001)
     (=> (bvult epoch #xffffffffffffffff) (bvugt next_epoch epoch)))))
(check-sat)
(exit)
