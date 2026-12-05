;; ==========================================================================
;; Theorem : jit_add_sub_4limb_carry_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit (a, b) and ALL 4-bit static zero-limb masks (za, zb):
;;   JIT lower.addWith (adds/adcs with zero-limb carry elision) equals 256-bit bvadd(a, b),
;;   and lower.subWith (subs/sbcs with zero-limb borrow elision and fill caching) equals
;;   256-bit bvsub(a, b).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/lower.zig:54 (addWith)
;;   | fn addWith(vs: *VStack, a: Limbs, b: Limbs, small: u32) Error!Limbs {
;;   |     var out: Limbs = vstack.zero_limbs;
;;   |     errdefer vs.release(out);
;;   |     var carry = false;
;;   |     for (0..4) |k| {
;;   |         const x = a[k];
;;   |         const y = b[k];
;;   |         if (k == 0 and small != 0) {
;;   |             out[0] = try vs.allocOver(x, zr);
;;   |             try vs.e.addsImm(out[0], x, small);
;;   |             carry = true;
;;   |             continue;
;;   |         }
;;   |         if (!carry) {
;;   |             if (x == zr or y == zr) {
;;   |                 // Adding zero without a carry in: the limb passes through.
;;   |                 out[k] = vs.retain(if (x == zr) y else x);
;;   |                 continue;
;;   |             }
;;   |             out[k] = try vs.allocOver(x, y);
;;   |             try vs.e.adds(out[k], x, y);
;;   |             carry = true;
;;   |             continue;
;;   |         }
;;   |         out[k] = try vs.allocOver(x, y);
;;   |         if (x == zr and y == zr) {
;;   |             // 0 + 0 + carry cannot carry out.
;;   |             try vs.e.adc(out[k], zr, zr);
;;   |             carry = false;
;;   |             continue;
;;   |         }
;;   |         try vs.e.adcs(out[k], x, y);
;;   |     }
;;   |     return out;
;;   | }
;; --- src/jit/lower.zig:96 (subWith)
;;   | fn subWith(vs: *VStack, a: Limbs, b: Limbs, small: u32) Error!Limbs {
;;   |     var out: Limbs = vstack.zero_limbs;
;;   |     errdefer vs.release(out);
;;   |     var borrow = false;
;;   |     // Register holding 0 - 0 - borrow; every following 0 - 0 limb equals it.
;;   |     var fill: Reg = zr;
;;   |     for (0..4) |k| {
;;   |         const x = a[k];
;;   |         const y = b[k];
;;   |         if (k == 0 and small != 0) {
;;   |             out[0] = try vs.allocOver(x, zr);
;;   |             try vs.e.subsImm(out[0], x, small);
;;   |             borrow = true;
;;   |             continue;
;;   |         }
;;   |         if (!borrow) {
;;   |             if (y == zr) {
;;   |                 out[k] = vs.retain(x);
;;   |                 continue;
;;   |             }
;;   |             out[k] = try vs.allocOver(x, y);
;;   |             try vs.e.subs(out[k], x, y);
;;   |             borrow = true;
;;   |             continue;
;;   |         }
;;   |         if (x == zr and y == zr) {
;;   |             if (fill == zr) {
;;   |                 fill = try vs.alloc();
;;   |                 try vs.e.sbcs(fill, zr, zr);
;;   |                 out[k] = fill;
;;   |                 continue;
;;   |             }
;;   |             out[k] = vs.retain(fill);
;;   |             continue;
;;   |         }
;;   |         fill = zr;
;;   |         out[k] = try vs.allocOver(x, y);
;;   |         try vs.e.sbcs(out[k], x, y);
;;   |     }
;;   |     return out;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const raw_a0 (_ BitVec 64))
(declare-const raw_a1 (_ BitVec 64))
(declare-const raw_a2 (_ BitVec 64))
(declare-const raw_a3 (_ BitVec 64))
(declare-const raw_b0 (_ BitVec 64))
(declare-const raw_b1 (_ BitVec 64))
(declare-const raw_b2 (_ BitVec 64))
(declare-const raw_b3 (_ BitVec 64))
(declare-const za (_ BitVec 4))
(declare-const zb (_ BitVec 4))
(define-fun z64 () (_ BitVec 64) #x0000000000000000)
(define-fun u64_add_c ((x (_ BitVec 64)) (y (_ BitVec 64)) (c Bool)) (_ BitVec 65)
  (bvadd ((_ zero_extend 1) x) (bvadd ((_ zero_extend 1) y) (ite c #b00000000000000000000000000000000000000000000000000000000000000001 #b00000000000000000000000000000000000000000000000000000000000000000))))
(define-fun u64_sub_b ((x (_ BitVec 64)) (y (_ BitVec 64)) (b Bool)) (_ BitVec 65)
  (bvsub ((_ zero_extend 1) x) (bvadd ((_ zero_extend 1) y) (ite b #b00000000000000000000000000000000000000000000000000000000000000001 #b00000000000000000000000000000000000000000000000000000000000000000))))
(define-fun za0 () Bool (= ((_ extract 0 0) za) #b1))
(define-fun zb0 () Bool (= ((_ extract 0 0) zb) #b1))
(define-fun a0 () (_ BitVec 64) (ite za0 z64 raw_a0))
(define-fun b0 () (_ BitVec 64) (ite zb0 z64 raw_b0))
(define-fun za1 () Bool (= ((_ extract 1 1) za) #b1))
(define-fun zb1 () Bool (= ((_ extract 1 1) zb) #b1))
(define-fun a1 () (_ BitVec 64) (ite za1 z64 raw_a1))
(define-fun b1 () (_ BitVec 64) (ite zb1 z64 raw_b1))
(define-fun za2 () Bool (= ((_ extract 2 2) za) #b1))
(define-fun zb2 () Bool (= ((_ extract 2 2) zb) #b1))
(define-fun a2 () (_ BitVec 64) (ite za2 z64 raw_a2))
(define-fun b2 () (_ BitVec 64) (ite zb2 z64 raw_b2))
(define-fun za3 () Bool (= ((_ extract 3 3) za) #b1))
(define-fun zb3 () Bool (= ((_ extract 3 3) zb) #b1))
(define-fun a3 () (_ BitVec 64) (ite za3 z64 raw_a3))
(define-fun b3 () (_ BitVec 64) (ite zb3 z64 raw_b3))
(define-fun A () Word (concat a3 a2 a1 a0))
(define-fun B () Word (concat b3 b2 b1 b0))
(define-fun ac_stat0 () Bool false)
(define-fun ac_val0 () Bool false)
(define-fun add_sum0 () (_ BitVec 65) (u64_add_c a0 b0 ac_val0))
(define-fun add_o0 () (_ BitVec 64)
  (ite (not ac_stat0)
    (ite (or za0 zb0) (ite za0 b0 a0) (bvadd a0 b0))
    (ite (and za0 zb0) (ite ac_val0 #x0000000000000001 z64) ((_ extract 63 0) add_sum0))))
(define-fun ac_stat1 () Bool
  (ite (not ac_stat0) (not (or za0 zb0)) (not (and za0 zb0))))
(define-fun ac_val1 () Bool
  (ite (not ac_stat0)
    (ite (or za0 zb0) false (= ((_ extract 64 64) (u64_add_c a0 b0 false)) #b1))
    (ite (and za0 zb0) false (= ((_ extract 64 64) add_sum0) #b1))))
(define-fun add_sum1 () (_ BitVec 65) (u64_add_c a1 b1 ac_val1))
(define-fun add_o1 () (_ BitVec 64)
  (ite (not ac_stat1)
    (ite (or za1 zb1) (ite za1 b1 a1) (bvadd a1 b1))
    (ite (and za1 zb1) (ite ac_val1 #x0000000000000001 z64) ((_ extract 63 0) add_sum1))))
(define-fun ac_stat2 () Bool
  (ite (not ac_stat1) (not (or za1 zb1)) (not (and za1 zb1))))
(define-fun ac_val2 () Bool
  (ite (not ac_stat1)
    (ite (or za1 zb1) false (= ((_ extract 64 64) (u64_add_c a1 b1 false)) #b1))
    (ite (and za1 zb1) false (= ((_ extract 64 64) add_sum1) #b1))))
(define-fun add_sum2 () (_ BitVec 65) (u64_add_c a2 b2 ac_val2))
(define-fun add_o2 () (_ BitVec 64)
  (ite (not ac_stat2)
    (ite (or za2 zb2) (ite za2 b2 a2) (bvadd a2 b2))
    (ite (and za2 zb2) (ite ac_val2 #x0000000000000001 z64) ((_ extract 63 0) add_sum2))))
(define-fun ac_stat3 () Bool
  (ite (not ac_stat2) (not (or za2 zb2)) (not (and za2 zb2))))
(define-fun ac_val3 () Bool
  (ite (not ac_stat2)
    (ite (or za2 zb2) false (= ((_ extract 64 64) (u64_add_c a2 b2 false)) #b1))
    (ite (and za2 zb2) false (= ((_ extract 64 64) add_sum2) #b1))))
(define-fun add_sum3 () (_ BitVec 65) (u64_add_c a3 b3 ac_val3))
(define-fun add_o3 () (_ BitVec 64)
  (ite (not ac_stat3)
    (ite (or za3 zb3) (ite za3 b3 a3) (bvadd a3 b3))
    (ite (and za3 zb3) (ite ac_val3 #x0000000000000001 z64) ((_ extract 63 0) add_sum3))))
(define-fun ac_stat4 () Bool
  (ite (not ac_stat3) (not (or za3 zb3)) (not (and za3 zb3))))
(define-fun ac_val4 () Bool
  (ite (not ac_stat3)
    (ite (or za3 zb3) false (= ((_ extract 64 64) (u64_add_c a3 b3 false)) #b1))
    (ite (and za3 zb3) false (= ((_ extract 64 64) add_sum3) #b1))))
(define-fun add_res () Word (concat add_o3 add_o2 add_o1 add_o0))
(define-fun sb_stat0 () Bool false)
(define-fun sb_val0 () Bool false)
(define-fun fill_set0 () Bool false)
(define-fun fill_reg0 () (_ BitVec 64) z64)
(define-fun sub_diff0 () (_ BitVec 65) (u64_sub_b a0 b0 sb_val0))
(define-fun sub_zero_fill0 () (_ BitVec 64) (ite sb_val0 #xffffffffffffffff z64))
(define-fun sub_o0 () (_ BitVec 64)
  (ite (not sb_stat0)
    (ite zb0 a0 (bvsub a0 b0))
    (ite (and za0 zb0)
      (ite fill_set0 fill_reg0 sub_zero_fill0)
      ((_ extract 63 0) sub_diff0))))
(define-fun sb_stat1 () Bool
  (ite (not sb_stat0) (not zb0) true))
(define-fun sb_val1 () Bool
  (ite (not sb_stat0)
    (ite zb0 false (bvult a0 b0))
    (ite (and za0 zb0)
      sb_val0
      (= ((_ extract 64 64) sub_diff0) #b1))))
(define-fun fill_set1 () Bool
  (and sb_stat0 (and za0 zb0)))
(define-fun fill_reg1 () (_ BitVec 64)
  (ite (and sb_stat0 (and za0 zb0))
    (ite fill_set0 fill_reg0 sub_zero_fill0)
    z64))
(define-fun sub_diff1 () (_ BitVec 65) (u64_sub_b a1 b1 sb_val1))
(define-fun sub_zero_fill1 () (_ BitVec 64) (ite sb_val1 #xffffffffffffffff z64))
(define-fun sub_o1 () (_ BitVec 64)
  (ite (not sb_stat1)
    (ite zb1 a1 (bvsub a1 b1))
    (ite (and za1 zb1)
      (ite fill_set1 fill_reg1 sub_zero_fill1)
      ((_ extract 63 0) sub_diff1))))
(define-fun sb_stat2 () Bool
  (ite (not sb_stat1) (not zb1) true))
(define-fun sb_val2 () Bool
  (ite (not sb_stat1)
    (ite zb1 false (bvult a1 b1))
    (ite (and za1 zb1)
      sb_val1
      (= ((_ extract 64 64) sub_diff1) #b1))))
(define-fun fill_set2 () Bool
  (and sb_stat1 (and za1 zb1)))
(define-fun fill_reg2 () (_ BitVec 64)
  (ite (and sb_stat1 (and za1 zb1))
    (ite fill_set1 fill_reg1 sub_zero_fill1)
    z64))
(define-fun sub_diff2 () (_ BitVec 65) (u64_sub_b a2 b2 sb_val2))
(define-fun sub_zero_fill2 () (_ BitVec 64) (ite sb_val2 #xffffffffffffffff z64))
(define-fun sub_o2 () (_ BitVec 64)
  (ite (not sb_stat2)
    (ite zb2 a2 (bvsub a2 b2))
    (ite (and za2 zb2)
      (ite fill_set2 fill_reg2 sub_zero_fill2)
      ((_ extract 63 0) sub_diff2))))
(define-fun sb_stat3 () Bool
  (ite (not sb_stat2) (not zb2) true))
(define-fun sb_val3 () Bool
  (ite (not sb_stat2)
    (ite zb2 false (bvult a2 b2))
    (ite (and za2 zb2)
      sb_val2
      (= ((_ extract 64 64) sub_diff2) #b1))))
(define-fun fill_set3 () Bool
  (and sb_stat2 (and za2 zb2)))
(define-fun fill_reg3 () (_ BitVec 64)
  (ite (and sb_stat2 (and za2 zb2))
    (ite fill_set2 fill_reg2 sub_zero_fill2)
    z64))
(define-fun sub_diff3 () (_ BitVec 65) (u64_sub_b a3 b3 sb_val3))
(define-fun sub_zero_fill3 () (_ BitVec 64) (ite sb_val3 #xffffffffffffffff z64))
(define-fun sub_o3 () (_ BitVec 64)
  (ite (not sb_stat3)
    (ite zb3 a3 (bvsub a3 b3))
    (ite (and za3 zb3)
      (ite fill_set3 fill_reg3 sub_zero_fill3)
      ((_ extract 63 0) sub_diff3))))
(define-fun sb_stat4 () Bool
  (ite (not sb_stat3) (not zb3) true))
(define-fun sb_val4 () Bool
  (ite (not sb_stat3)
    (ite zb3 false (bvult a3 b3))
    (ite (and za3 zb3)
      sb_val3
      (= ((_ extract 64 64) sub_diff3) #b1))))
(define-fun fill_set4 () Bool
  (and sb_stat3 (and za3 zb3)))
(define-fun fill_reg4 () (_ BitVec 64)
  (ite (and sb_stat3 (and za3 zb3))
    (ite fill_set3 fill_reg3 sub_zero_fill3)
    z64))
(define-fun sub_res () Word (concat sub_o3 sub_o2 sub_o1 sub_o0))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= add_res (bvadd A B)) (= sub_res (bvsub A B)))))
(check-sat)
(exit)
