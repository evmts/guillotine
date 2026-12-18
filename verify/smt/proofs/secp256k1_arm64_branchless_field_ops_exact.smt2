;; ==========================================================================
;; Theorem : secp256k1_arm64_branchless_field_ops_exact
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL canonical `a, b in [0, p)` (where `p = 2^256 - C`, `C = 0x1000003D1`)
;;   in `lib/voltaire/src/crypto/secp256k1_arm64.zig`:
;;   1) `add_x0_x4_mod_p` equals `(a + b) mod p`;
;;   2) `sub_x0_x4_mod_p` equals `(a - b) mod p`;
;;   3) `mul_three_halves_x0_mod_p` (`a + half(a) mod p`) satisfies `0 <= res < p` and `(2 * res) mod p == (3 * a) mod p`;
;;   4) `load_neg_to_buf` computes `(p - a) mod p`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- lib/voltaire/src/crypto/secp256k1_arm64.zig:1281 (buildOddMultiples)
;;   | pub inline fn buildOddMultiples(
;;   |     x0: *const [4]u64,
;;   |     y0: *const [4]u64,
;;   |     table: *[8][2][4]u64,
;;   |     endo_x: *[8][4]u64,
;;   |     gz_out: *[4]u64,
;;   |     beta: *const [4]u64,
;;   | ) bool {
;;   |     return voltaire_secp256k1_arm64_build_odd_multiples(x0, y0, table, endo_x, gz_out, beta);
;;   | }
;; --- lib/voltaire/src/crypto/secp256k1_arm64.zig:1293 (ecGlvLoop)
;;   | pub inline fn ecGlvLoop(
;;   |     pt: *[3][4]u64,
;;   |     gz: *const [4]u64,
;;   |     ptable: *const [8][2][4]u64,
;;   |     endo_x: *const [8][4]u64,
;;   |     gen_tbl: *const anyopaque,
;;   |     dg0: [*]const i16,
;;   |     dg1: [*]const i16,
;;   |     dp0: [*]const i8,
;;   |     dp1: [*]const i8,
;;   |     len: usize,
;;   | ) void {
;;   |     voltaire_secp256k1_arm64_ec_glv_loop(pt, gz, ptable, endo_x, gen_tbl, dg0, dg1, dp0, dp1, len);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_NIA)

(declare-const a Int)
(declare-const b Int)
(define-fun B256 () Int 115792089237316195423570985008687907853269984665640564039457584007913129639936)
(define-fun C () Int 4294968273)
(define-fun P () Int (- B256 C))
; add_x0_x4_mod_p
(define-fun add_raw () Int (+ a b))
(define-fun add_lo () Int (mod add_raw B256))
(define-fun add_c () Bool (>= add_raw B256))
(define-fun add_sh () Int (+ add_lo C))
(define-fun add_ov () Bool (or add_c (>= add_sh B256)))
(define-fun add_res () Int (ite add_ov (mod add_sh B256) add_lo))
; sub_x0_x4_mod_p
(define-fun sub_borrow () Bool (< a b))
(define-fun sub_raw () Int (ite sub_borrow (+ (- a b) B256) (- a b)))
(define-fun sub_res () Int (ite sub_borrow (- sub_raw C) sub_raw))
; mul_three_halves_x0_mod_p
(define-fun is_odd () Bool (= (mod a 2) 1))
(define-fun half_a () Int (div (ite is_odd (+ a P) a) 2))
(define-fun h_raw () Int (+ a half_a))
(define-fun h_lo () Int (mod h_raw B256))
(define-fun h_sh () Int (+ h_lo C))
(define-fun h_ov () Bool (or (>= h_raw B256) (>= h_sh B256)))
(define-fun three_halves () Int (ite h_ov (mod h_sh B256) h_lo))
; load_neg_to_buf
(define-fun neg_res () Int (ite (= a 0) 0 (- P a)))

;; ---- Hypotheses
; a, b are canonical field elements
(assert (and (<= 0 a) (< a P) (<= 0 b) (< b P)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (<= 0 add_res) (< add_res P) (= add_res (mod (+ a b) P))
     (<= 0 sub_res) (< sub_res P) (= sub_res (mod (+ (- a b) P) P))
     (<= 0 three_halves) (< three_halves P) (= (mod (* 2 three_halves) P) (mod (* 3 a) P))
     (<= 0 neg_res) (< neg_res P) (= (mod (+ a neg_res) P) 0))))
(check-sat)
(exit)
