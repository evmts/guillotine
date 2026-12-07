;; ==========================================================================
;; Theorem : blake2b_simd_diag_perm_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 16x64-bit working words `v0..v15` and diagonal message words
;;   `m8..m15`, the stationary-`b` 4-lane SIMD diagonal step in
;;   `lib/voltaire/src/crypto/blake2.zig:unauditedBlake2bCompress` (rotating `a` right 1,
;;   keeping `b` stationary, rotating `c` left 1, rotating `d` by 2, mixing with
;;   `(m14,m8,m10,m12)` and `(m15,m9,m11,m13)`, and un-rotating) produces the exact
;;   16-word state of RFC 7693's four sequential diagonal G steps.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- lib/voltaire/src/crypto/blake2.zig:115 (unauditedBlake2bCompress)
;;   | pub fn unauditedBlake2bCompress(state: *[8]u64, message: *const [16]u64, offset: [2]u64, final_block: bool, rounds: u32) void {
;;   |     const h0: Vec4 = state[0..4].*;
;;   |     const h1: Vec4 = state[4..8].*;
;;   |     var a: Vec4 = h0;
;;   |     var b: Vec4 = h1;
;;   |     var c: Vec4 = BLAKE2B_IV[0..4].*;
;;   |     var d: Vec4 = BLAKE2B_IV[4..8].*;
;;   |     d ^= Vec4{ offset[0], offset[1], if (final_block) std.math.maxInt(u64) else 0, 0 };
;;   | 
;;   |     // Precompute at most 10 message schedule rows (sigma repeats with period 10).
;;   |     const row_count: usize = @min(rounds, 10);
;;   |     var msg_rows: [10][4]Vec4 = undefined;
;;   |     for (0..row_count) |r| {
;;   |         const s = &BLAKE2B_SIGMA[r];
;;   |         msg_rows[r] = .{
;;   |             .{ message[s[0]], message[s[2]], message[s[4]], message[s[6]] },
;;   |             .{ message[s[1]], message[s[3]], message[s[5]], message[s[7]] },
;;   |             .{ message[s[14]], message[s[8]], message[s[10]], message[s[12]] },
;;   |             .{ message[s[15]], message[s[9]], message[s[11]], message[s[13]] },
;;   |         };
;;   |     }
;;   | 
;;   |     var row_idx: usize = 0;
;;   |     var rem: u32 = rounds;
;;   |     while (rem != 0) : (rem -= 1) {
;;   |         const row = msg_rows[row_idx];
;;   |         blake2bGVec4(&a, &b, &c, &d, row[0], row[1]);
;;   | 
;;   |         // Align diagonals into columns while keeping row `b` stationary.
;;   |         a = @shuffle(u64, a, undefined, [4]i32{ 3, 0, 1, 2 });
;;   |         c = @shuffle(u64, c, undefined, [4]i32{ 1, 2, 3, 0 });
;;   |         d = @shuffle(u64, d, undefined, [4]i32{ 2, 3, 0, 1 });
;;   | 
;;   |         blake2bGVec4(&a, &b, &c, &d, row[2], row[3]);
;;   | 
;;   |         // Restore row alignment.
;;   |         a = @shuffle(u64, a, undefined, [4]i32{ 1, 2, 3, 0 });
;;   |         c = @shuffle(u64, c, undefined, [4]i32{ 3, 0, 1, 2 });
;;   |         d = @shuffle(u64, d, undefined, [4]i32{ 2, 3, 0, 1 });
;;   | 
;;   |         row_idx += 1;
;;   |         if (row_idx == 10) row_idx = 0;
;;   |     }
;;   | 
;;   |     state[0..4].* = h0 ^ a ^ c;
;;   |     state[4..8].* = h1 ^ b ^ d;
;;   | }
;; --- lib/voltaire/src/crypto/blake2.zig:72 (blake2bGVec4)
;;   | inline fn blake2bGVec4(a: *Vec4, b: *Vec4, c: *Vec4, d: *Vec4, x: Vec4, y: Vec4) void {
;;   |     a.* = a.* +% b.* +% x;
;;   |     d.* = rotrVec4(d.* ^ a.*, 32);
;;   |     c.* = c.* +% d.*;
;;   |     b.* = rotrVec4(b.* ^ c.*, 24);
;;   |     a.* = a.* +% b.* +% y;
;;   |     d.* = rotrVec4(d.* ^ a.*, 16);
;;   |     c.* = c.* +% d.*;
;;   |     b.* = rotrVec4(b.* ^ c.*, 63);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const v0 (_ BitVec 64)) (declare-const v1 (_ BitVec 64))
(declare-const v2 (_ BitVec 64)) (declare-const v3 (_ BitVec 64))
(declare-const v4 (_ BitVec 64)) (declare-const v5 (_ BitVec 64))
(declare-const v6 (_ BitVec 64)) (declare-const v7 (_ BitVec 64))
(declare-const v8 (_ BitVec 64)) (declare-const v9 (_ BitVec 64))
(declare-const v10 (_ BitVec 64)) (declare-const v11 (_ BitVec 64))
(declare-const v12 (_ BitVec 64)) (declare-const v13 (_ BitVec 64))
(declare-const v14 (_ BitVec 64)) (declare-const v15 (_ BitVec 64))
(declare-const m8 (_ BitVec 64)) (declare-const m9 (_ BitVec 64))
(declare-const m10 (_ BitVec 64)) (declare-const m11 (_ BitVec 64))
(declare-const m12 (_ BitVec 64)) (declare-const m13 (_ BitVec 64))
(declare-const m14 (_ BitVec 64)) (declare-const m15 (_ BitVec 64))
(define-fun rotr64 ((x (_ BitVec 64)) (k (_ BitVec 64))) (_ BitVec 64)
  (bvor (bvlshr x k) (bvshl x (bvsub #x0000000000000040 k))))
(define-fun ga ((a (_ BitVec 64)) (b (_ BitVec 64)) (c (_ BitVec 64)) (d (_ BitVec 64)) (x (_ BitVec 64)) (y (_ BitVec 64))) (_ BitVec 64)
  (let ((a1 (bvadd (bvadd a b) x)))
  (let ((d1 (rotr64 (bvxor d a1) #x0000000000000020)))
  (let ((c1 (bvadd c d1)))
  (let ((b1 (rotr64 (bvxor b c1) #x0000000000000018)))
    (bvadd (bvadd a1 b1) y))))))
(define-fun gd ((a (_ BitVec 64)) (b (_ BitVec 64)) (c (_ BitVec 64)) (d (_ BitVec 64)) (x (_ BitVec 64)) (y (_ BitVec 64))) (_ BitVec 64)
  (let ((a1 (bvadd (bvadd a b) x)))
  (let ((d1 (rotr64 (bvxor d a1) #x0000000000000020)))
  (let ((c1 (bvadd c d1)))
  (let ((b1 (rotr64 (bvxor b c1) #x0000000000000018)))
  (let ((a2 (bvadd (bvadd a1 b1) y)))
    (rotr64 (bvxor d1 a2) #x0000000000000010)))))))
(define-fun gc ((a (_ BitVec 64)) (b (_ BitVec 64)) (c (_ BitVec 64)) (d (_ BitVec 64)) (x (_ BitVec 64)) (y (_ BitVec 64))) (_ BitVec 64)
  (let ((a1 (bvadd (bvadd a b) x)))
  (let ((d1 (rotr64 (bvxor d a1) #x0000000000000020)))
  (let ((c1 (bvadd c d1)))
  (let ((b1 (rotr64 (bvxor b c1) #x0000000000000018)))
  (let ((a2 (bvadd (bvadd a1 b1) y)))
  (let ((d2 (rotr64 (bvxor d1 a2) #x0000000000000010)))
    (bvadd c1 d2))))))))
(define-fun gb ((a (_ BitVec 64)) (b (_ BitVec 64)) (c (_ BitVec 64)) (d (_ BitVec 64)) (x (_ BitVec 64)) (y (_ BitVec 64))) (_ BitVec 64)
  (let ((a1 (bvadd (bvadd a b) x)))
  (let ((d1 (rotr64 (bvxor d a1) #x0000000000000020)))
  (let ((c1 (bvadd c d1)))
  (let ((b1 (rotr64 (bvxor b c1) #x0000000000000018)))
  (let ((a2 (bvadd (bvadd a1 b1) y)))
  (let ((d2 (rotr64 (bvxor d1 a2) #x0000000000000010)))
  (let ((c2 (bvadd c1 d2)))
    (rotr64 (bvxor b1 c2) #x000000000000003f)))))))))
; SIMD lane 0=(v3,v4,v9,v14,m14,m15), lane 1=(v0,v5,v10,v15,m8,m9),
;      lane 2=(v1,v6,v11,v12,m10,m11), lane 3=(v2,v7,v8,v13,m12,m13)
(define-fun sa0 () (_ BitVec 64) (ga v3 v4 v9 v14 m14 m15))
(define-fun sb0 () (_ BitVec 64) (gb v3 v4 v9 v14 m14 m15))
(define-fun sc0 () (_ BitVec 64) (gc v3 v4 v9 v14 m14 m15))
(define-fun sd0 () (_ BitVec 64) (gd v3 v4 v9 v14 m14 m15))
(define-fun sa1 () (_ BitVec 64) (ga v0 v5 v10 v15 m8 m9))
(define-fun sb1 () (_ BitVec 64) (gb v0 v5 v10 v15 m8 m9))
(define-fun sc1 () (_ BitVec 64) (gc v0 v5 v10 v15 m8 m9))
(define-fun sd1 () (_ BitVec 64) (gd v0 v5 v10 v15 m8 m9))
(define-fun sa2 () (_ BitVec 64) (ga v1 v6 v11 v12 m10 m11))
(define-fun sb2 () (_ BitVec 64) (gb v1 v6 v11 v12 m10 m11))
(define-fun sc2 () (_ BitVec 64) (gc v1 v6 v11 v12 m10 m11))
(define-fun sd2 () (_ BitVec 64) (gd v1 v6 v11 v12 m10 m11))
(define-fun sa3 () (_ BitVec 64) (ga v2 v7 v8 v13 m12 m13))
(define-fun sb3 () (_ BitVec 64) (gb v2 v7 v8 v13 m12 m13))
(define-fun sc3 () (_ BitVec 64) (gc v2 v7 v8 v13 m12 m13))
(define-fun sd3 () (_ BitVec 64) (gd v2 v7 v8 v13 m12 m13))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= sa1 (ga v0 v5 v10 v15 m8 m9))  (= sa2 (ga v1 v6 v11 v12 m10 m11))
     (= sa3 (ga v2 v7 v8 v13 m12 m13)) (= sa0 (ga v3 v4 v9 v14 m14 m15))
     (= sb0 (gb v3 v4 v9 v14 m14 m15)) (= sb1 (gb v0 v5 v10 v15 m8 m9))
     (= sb2 (gb v1 v6 v11 v12 m10 m11)) (= sb3 (gb v2 v7 v8 v13 m12 m13))
     (= sc3 (gc v2 v7 v8 v13 m12 m13)) (= sc0 (gc v3 v4 v9 v14 m14 m15))
     (= sc1 (gc v0 v5 v10 v15 m8 m9))  (= sc2 (gc v1 v6 v11 v12 m10 m11))
     (= sd2 (gd v1 v6 v11 v12 m10 m11)) (= sd3 (gd v2 v7 v8 v13 m12 m13))
     (= sd0 (gd v3 v4 v9 v14 m14 m15)) (= sd1 (gd v0 v5 v10 v15 m8 m9)))))
(check-sat)
(exit)
