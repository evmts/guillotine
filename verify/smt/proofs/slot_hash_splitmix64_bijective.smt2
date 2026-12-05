;; ==========================================================================
;; Theorem : slot_hash_splitmix64_bijective
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 64-bit h: every stage of the SplitMix64 finalizer in storage/slot_hash.zig
;;     s1(x) = x ^ (x >> 30)
;;     s2(x) = x *% 0xbf58476d1ce4e5b9
;;     s3(x) = x ^ (x >> 27)
;;     s4(x) = x *% 0x94d049bb133111eb
;;     s5(x) = x ^ (x >> 31)
;;   has an explicit two-sided inverse over BitVec 64 (and C1*C1_inv == 1, C2*C2_inv == 1 mod 2^64),
;;   so the composition s5(s4(s3(s2(s1(h))))) is strictly bijective on BitVec 64.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/storage/slot_hash.zig:30 (hash)
;;   | pub inline fn hash(address: [20]u8, key: u256) u64 {
;;   |     const a0 = std.mem.readInt(u64, address[0..8], .little);
;;   |     const a1 = std.mem.readInt(u64, address[8..16], .little);
;;   |     const a2: u64 = std.mem.readInt(u32, address[16..20], .little);
;;   |     const k0: u64 = @truncate(key);
;;   |     const k1: u64 = @truncate(key >> 64);
;;   |     const k2: u64 = @truncate(key >> 128);
;;   |     const k3: u64 = @truncate(key >> 192);
;;   | 
;;   |     const low = fold(k0 ^ secret[0], a0 ^ secret[1]);
;;   |     const mid = fold(k1 ^ secret[2], a1 ^ secret[3]);
;;   |     const high = fold(k2 ^ secret[4], a2 ^ secret[5]);
;;   |     const top = fold(k3 ^ secret[1], (a0 ^ a1 ^ a2) ^ secret[2]);
;;   | 
;;   |     // Additive combination prevents any single limb from cancelling the whole hash,
;;   |     // followed by the bijective SplitMix64 finalizer for full 64-bit avalanche.
;;   |     var h = low +% mid +% high +% top +% 52;
;;   |     h = (h ^ (h >> 30)) *% 0xbf58476d1ce4e5b9;
;;   |     h = (h ^ (h >> 27)) *% 0x94d049bb133111eb;
;;   |     return h ^ (h >> 31);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const h (_ BitVec 64))
(define-fun C1 () (_ BitVec 64) #xbf58476d1ce4e5b9)
(define-fun C1_inv () (_ BitVec 64) #x96de1b173f119089)
(define-fun C2 () (_ BitVec 64) #x94d049bb133111eb)
(define-fun C2_inv () (_ BitVec 64) #x319642b2d24d8ec3)
(define-fun s1 ((x (_ BitVec 64))) (_ BitVec 64) (bvxor x (bvlshr x #x000000000000001e)))
(define-fun s1_inv ((y (_ BitVec 64))) (_ BitVec 64)
  (bvxor (bvxor y (bvlshr y #x000000000000001e)) (bvlshr y #x000000000000003c)))
(define-fun s3 ((x (_ BitVec 64))) (_ BitVec 64) (bvxor x (bvlshr x #x000000000000001b)))
(define-fun s3_inv ((y (_ BitVec 64))) (_ BitVec 64)
  (bvxor (bvxor y (bvlshr y #x000000000000001b)) (bvlshr y #x0000000000000036)))
(define-fun s5 ((x (_ BitVec 64))) (_ BitVec 64) (bvxor x (bvlshr x #x000000000000001f)))
(define-fun s5_inv ((y (_ BitVec 64))) (_ BitVec 64)
  (bvxor (bvxor y (bvlshr y #x000000000000001f)) (bvlshr y #x000000000000003e)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= (s1_inv (s1 h)) h) (= (s1 (s1_inv h)) h)
     (= (bvmul C1 C1_inv) #x0000000000000001)
     (= (bvmul C1_inv C1) #x0000000000000001)
     (= (s3_inv (s3 h)) h) (= (s3 (s3_inv h)) h)
     (= (bvmul C2 C2_inv) #x0000000000000001)
     (= (bvmul C2_inv C2) #x0000000000000001)
     (= (s5_inv (s5 h)) h) (= (s5 (s5_inv h)) h))))
(check-sat)
(exit)
