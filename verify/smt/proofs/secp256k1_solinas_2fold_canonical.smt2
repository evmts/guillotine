;; ==========================================================================
;; Theorem : secp256k1_solinas_2fold_canonical
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 512-bit products P = lo + hi * 2^256 modulo secp256k1 prime p = 2^256 - C
;;   (C = 0x1000003D1):
;;   1) Fold 1: T = lo + hi * C has carry t_hi = floor(T / 2^256) <= C;
;;   2) Fold 2: U = t_lo + t_hi * C has carry c2 = floor(U / 2^256) in {0, 1};
;;   3) Carry fold: V = u_lo + c2 * C satisfies V < 2^256 (never wraps again);
;;   4) Branchless canonicalization: res = if V + C >= 2^256 then (V + C) - 2^256 else V
;;      satisfies 0 <= res < p and res == P mod p.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- lib/voltaire/src/crypto/secp256k1_field.zig:99 (feMul)
;;   | pub inline fn feMul(a: u256, b: u256) u256 {
;;   |     if (!@inComptime() and builtin.mode == .small) return feMulSmall(a, b);
;;   |     if (comptime arm64.enabled) {
;;   |         if (!@inComptime()) return arm64.feMul(a, b);
;;   |     }
;;   |     return reduce512(mulWide(a, b));
;;   | }
;; --- lib/voltaire/src/crypto/secp256k1_field.zig:77 (reduce512)
;;   | pub inline fn reduce512(value: u512) u256 {
;;   |     const lo: u256 = @truncate(value);
;;   |     const hi: u256 = @truncate(value >> 256);
;;   |     const sum: u320 = if (comptime builtin.cpu.arch == .aarch64)
;;   |         @as(u320, lo) + (@as(u320, hi) << 32) + @as(u320, hi) * 977
;;   |     else
;;   |         @as(u320, lo) + @as(u320, hi) * fold;
;;   |     const sum_lo: u256 = @truncate(sum);
;;   |     const sum_hi: u64 = @intCast(sum >> 256);
;;   |     const folded: u320 = @as(u320, sum_lo) + @as(u128, sum_hi) * fold;
;;   |     const body: u256 = @truncate(folded);
;;   |     const carry: u64 = @intCast(folded >> 256);
;;   |     const s3: u64 = @truncate(body >> 192);
;;   |     if (carry != 0 or s3 == std.math.maxInt(u64)) {
;;   |         @branchHint(.unlikely);
;;   |         return reduceCarries(body, carry);
;;   |     }
;;   |     return body;
;;   | }
;; --- lib/voltaire/src/crypto/secp256k1_arm64.zig:1237 (feMulLimbs)
;;   | pub inline fn feMulLimbs(a: *const [4]u64, b: *const [4]u64) [4]u64 {
;;   |     var out: [4]u64 = undefined;
;;   |     voltaire_secp256k1_arm64_fe_mul_limbs(&out, a, b);
;;   |     return out;
;;   | }
;; --- lib/voltaire/src/crypto/secp256k1_arm64.zig:1251 (feSqrLimbs)
;;   | pub inline fn feSqrLimbs(a: *const [4]u64) [4]u64 {
;;   |     var out: [4]u64 = undefined;
;;   |     voltaire_secp256k1_arm64_fe_sqr_limbs(&out, a);
;;   |     return out;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_NIA)

(declare-const lo Int)
(declare-const hi Int)
(define-fun B256 () Int 115792089237316195423570985008687907853269984665640564039457584007913129639936)
(define-fun C () Int 4294968273)
(define-fun P_MOD () Int (- B256 C))
(define-fun P () Int (+ lo (* hi B256)))
(define-fun T () Int (+ lo (* hi C)))
(define-fun t_lo () Int (mod T B256))
(define-fun t_hi () Int (div T B256))
(define-fun U () Int (+ t_lo (* t_hi C)))
(define-fun u_lo () Int (mod U B256))
(define-fun c2 () Int (div U B256))
(define-fun V () Int (+ u_lo (* c2 C)))
(define-fun res () Int (ite (>= (+ V C) B256) (- (+ V C) B256) V))

;; ---- Hypotheses
; lo, hi are arbitrary 256-bit limbs
(assert (and (<= 0 lo) (< lo B256) (<= 0 hi) (< hi B256)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (<= 0 t_hi)
     (<= t_hi C)
     (or (= c2 0) (= c2 1))
     (< V B256)
     (<= 0 res)
     (< res P_MOD)
     (= res (mod P P_MOD)))))
(check-sat)
(exit)
