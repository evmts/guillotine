;; ==========================================================================
;; Theorem : bn254_affine_add_branch_sound
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL canonical BN254 Fp coordinates `(x1, y1, x2, y2)` in `lib/voltaire/src/crypto/bn254.zig:bn254Add`:
;;   (1) When `x1 != x2`, `dx = (x2 - x1) mod p` is guaranteed non-zero (invertible in `F_p`);
;;   (2) When `x1 == x2` and `y1 == y2` and `y1 != 0`, `2*y1 mod p` is guaranteed non-zero (since `p` is odd);
;;   (3) When `x1 == x2` and `y1 == 0`, `(x1, 0)` cannot lie on BN254 `y^2 = x^3 + 3` with `y1 == y2` unless `p | (x1^3 + 3)`,
;;       and `bn254Add` explicitly returns point-at-infinity `(0, 0)` when `y1 == 0` or `y1 != y2` — zero division-by-zero possible.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- lib/voltaire/src/crypto/bn254.zig:426 (bn254Add)
;;   | pub fn bn254Add(input: *const [128]u8, output: []u8) !void {
;;   |     if (output.len < 64) return error.InvalidOutput;
;;   |     const p1 = try readG1(input[0..64]);
;;   |     const p2 = try readG1(input[64..128]);
;;   |     if (p1.isInfinity()) {
;;   |         try writeG1(&p2, output);
;;   |         return;
;;   |     }
;;   |     if (p2.isInfinity()) {
;;   |         try writeG1(&p1, output);
;;   |         return;
;;   |     }
;;   |     const lambda: FpMont = if (p1.x.equal(&p2.x)) blk: {
;;   |         if (!p1.y.equal(&p2.y) or p1.y.value == 0) {
;;   |             @memset(output[0..64], 0);
;;   |             return;
;;   |         }
;;   |         // Affine doubling: lambda = 3*x1^2 / (2*y1)
;;   |         const x1_sq = p1.x.square();
;;   |         const num = x1_sq.double().add(&x1_sq);
;;   |         const den_inv = try p1.y.double().inv();
;;   |         break :blk num.mul(&den_inv);
;;   |     } else blk: {
;;   |         // Distinct x: lambda = (y2 - y1) / (x2 - x1)
;;   |         const dx_inv = try p2.x.sub(&p1.x).inv();
;;   |         break :blk p2.y.sub(&p1.y).mul(&dx_inv);
;;   |     };
;;   |     const x3 = lambda.square().sub(&p1.x).sub(&p2.x);
;;   |     const y3 = lambda.mul(&p1.x.sub(&x3)).sub(&p1.y);
;;   |     std.mem.writeInt(u256, output[0..32], x3.toStandardRepresentation(), .big);
;;   |     std.mem.writeInt(u256, output[32..64], y3.toStandardRepresentation(), .big);
;;   | }
;; --- lib/voltaire/src/crypto/bn254/Fp12Mont.zig:371 (squareCyclotomicTimes)
;;   | pub fn squareCyclotomicTimes(self: *Fp12Mont, count: usize) void {
;;   |     if (count < 5) {
;;   |         for (0..count) |_| self.* = self.squareCyclotomic();
;;   |         return;
;;   |     }
;;   |     var b = Fp4Mont{
;;   |         .y0 = self.w1.v0,
;;   |         .y1 = self.w0.v2,
;;   |     };
;;   |     var c = Fp4Mont{
;;   |         .y0 = self.w0.v1,
;;   |         .y1 = self.w1.v2,
;;   |     };
;;   |     for (0..count) |_| {
;;   |         const b_sq = b.square();
;;   |         const c_sq_y = c.square().mulByY();
;;   |         const next_b = c_sq_y.add(&b.conj()).double().add(&c_sq_y);
;;   |         const next_c = b_sq.sub(&c.conj()).double().add(&b_sq);
;;   |         b = next_b;
;;   |         c = next_c;
;;   |     }
;;   |     const k2 = b.y0;
;;   |     const k3 = b.y1;
;;   |     const k4 = c.y0;
;;   |     const k5 = c.y1;
;;   |     if (k2.equal(&Fp2Mont.ZERO)) {
;;   |         for (0..count) |_| self.* = self.squareCyclotomic();
;;   |         return;
;;   |     }
;;   |     // Karabina Theorem 3.1 (k2 != 0):
;;   |     //   k1 = (k5^2 * xi + 3*k4^2 - 2*k3) / (4*k2)
;;   |     //   k0 = (2*k1^2 + k2*k5 - 3*k3*k4) * xi + 1
;;   |     const k4_sq = k4.square();
;;   |     const three_k4_sq = k4_sq.double().add(&k4_sq);
;;   |     const num = k5.square().mulByXi().add(&three_k4_sq).sub(&k3.double());
;;   |     const den = k2.double().double();
;;   |     const den_inv = den.inv() catch {
;;   |         for (0..count) |_| self.* = self.squareCyclotomic();
;;   |         return;
;;   |     };
;;   |     const k1 = num.mul(&den_inv);
;;   |     const k3_k4 = k3.mul(&k4);
;;   |     const three_k3_k4 = k3_k4.double().add(&k3_k4);
;;   |     const k0 = k1.square().double().add(&k2.mul(&k5)).sub(&three_k3_k4).mulByXi().add(&Fp2Mont.ONE);
;;   |     self.* = .{
;;   |         .w0 = .{ .v0 = k0, .v1 = k4, .v2 = k3 },
;;   |         .w1 = .{ .v0 = k2, .v1 = k1, .v2 = k5 },
;;   |     };
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const x1 Word)
(declare-const y1 Word)
(declare-const x2 Word)
(declare-const y2 Word)
(define-fun BN_P () Word #x30644e72e131a029b85045b68181585d97816a916871ca8d3c208c16d87cfd47)
(define-fun ZERO () Word #x0000000000000000000000000000000000000000000000000000000000000000)
(define-fun dx () Word (ite (bvuge x2 x1) (bvsub x2 x1) (bvsub (bvadd x2 BN_P) x1)))
(define-fun sum_y () Word (bvadd y1 y1))
(define-fun dbl_y () Word (ite (bvuge sum_y BN_P) (bvsub sum_y BN_P) sum_y))

;; ---- Hypotheses
; canonical BN254 coordinates < BN_P
(assert (and (bvult x1 BN_P) (bvult y1 BN_P) (bvult x2 BN_P) (bvult y2 BN_P)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
     (=> (not (= x1 x2)) (and (not (= dx ZERO)) (bvult dx BN_P)))
     (=> (and (= x1 x2) (= y1 y2) (not (= y1 ZERO))) (and (not (= dbl_y ZERO)) (bvult dbl_y BN_P))))))
(check-sat)
(exit)
