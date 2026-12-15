;; ==========================================================================
;; Theorem : rem_divisor_width_dispatch
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For every u256 divisor, counting high zero limbs selects zero, the
;;   one-limb routine, or algorithm D with exactly the original significant limb count.
;;   The multi-limb branches can replace the runtime width by the selected constant
;;   without changing any argument to the division kernel.
;; Notes   :
;;   Assumes little-endian 64-bit limbs and the existing arithmetic kernel.
;;   Only dispatch equivalence is modeled. The width sweep checks the kernel against native u256 remainder.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/core/wide_arith.zig:95 (significant)
;;   |         inline fn significant(comptime len: usize, x: [len]Limb) usize {
;;   |             var n: usize = len;
;;   |             while (n > 0 and x[n - 1] == 0) n -= 1;
;;   |             return n;
;;   |         }
;; --- src/core/wide_arith.zig:136 (divRemOpts)
;;   |         pub inline fn divRemOpts(
;;   |             comptime N: usize,
;;   |             comptime M: usize,
;;   |             comptime need_q: bool,
;;   |             comptime need_r: bool,
;;   |             u: [N]Limb,
;;   |             v: [M]Limb,
;;   |             q: *[N]Limb,
;;   |         ) [M]Limb {
;;   |             comptime if (M > N) @compileError("divRem needs a dividend at least as long as the divisor");
;;   |             const r: [M]Limb = @splat(0);
;;   |             if (comptime need_q) q.* = @splat(0);
;;   | 
;;   |             const n = significant(M, v);
;;   |             if (n == 0) return r;
;;   |             if (n == 1) return divByOneLimb(N, M, need_q, need_r, u, v[0], q);
;;   | 
;;   |             // MOD and SMOD can index the normalized divisor with constant offsets.
;;   |             if (comptime N == 4 and M == 4 and !need_q and need_r and Limb == u64) {
;;   |                 switch (n) {
;;   |                     inline 2, 3, 4 => |count| return divMany(N, M, need_q, need_r, u, v, q, count),
;;   |                     else => {},
;;   |                 }
;;   |             }
;;   |             return divMany(N, M, need_q, need_r, u, v, q, n);
;;   |         }
;; --- src/core/wide_arith.zig:189 (divMany)
;;   |         inline fn divMany(
;;   |             comptime N: usize,
;;   |             comptime M: usize,
;;   |             comptime need_q: bool,
;;   |             comptime need_r: bool,
;;   |             u: [N]Limb,
;;   |             v: [M]Limb,
;;   |             q: *[N]Limb,
;;   |             n: usize,
;;   |         ) [M]Limb {
;;   |             var r: [M]Limb = @splat(0);
;;   |             const m = significant(N, u);
;;   |             if (m < n) {
;;   |                 if (comptime need_r) {
;;   |                     for (0..M) |i| r[i] = u[i];
;;   |                 }
;;   |                 return r;
;;   |             }
;;   | 
;;   |             const s = @clz(v[n - 1]);
;;   |             var vn: [M]Limb = v;
;;   |             var un: [N + 1]Limb = @splat(0);
;;   |             if (s == 0) {
;;   |                 for (0..N) |i| un[i] = u[i];
;;   |             } else {
;;   |                 const left: Shift = @intCast(s);
;;   |                 const right: Shift = @intCast(bits - @as(usize, s));
;;   |                 vn[0] = v[0] << left;
;;   |                 inline for (1..M) |i| vn[i] = (v[i] << left) | (v[i - 1] >> right);
;;   |                 un[0] = u[0] << left;
;;   |                 inline for (1..N) |i| un[i] = (u[i] << left) | (u[i - 1] >> right);
;;   |                 un[N] = u[N - 1] >> right;
;;   |             }
;;   | 
;;   |             const v_top = vn[n - 1];
;;   |             const v_next = vn[n - 2];
;;   |             var j: usize = m - n;
;;   |             while (true) {
;;   |                 var qhat = estimateDigit(un[j + n], un[j + n - 1], un[j + n - 2], v_top, v_next);
;;   |                 var carry: Limb = 0;
;;   |                 var borrow: u1 = 0;
;;   |                 for (0..n) |i| {
;;   |                     const product = @as(Double, qhat) * vn[i] + carry;
;;   |                     carry = @intCast(product >> bits);
;;   |                     const d1 = @subWithOverflow(un[i + j], @as(Limb, @truncate(product)));
;;   |                     const d2 = @subWithOverflow(d1[0], @as(Limb, borrow));
;;   |                     un[i + j] = d2[0];
;;   |                     borrow = d1[1] | d2[1];
;;   |                 }
;;   |                 const t1 = @subWithOverflow(un[j + n], carry);
;;   |                 const t2 = @subWithOverflow(t1[0], @as(Limb, borrow));
;;   |                 un[j + n] = t2[0];
;;   | 
;;   |                 if ((t1[1] | t2[1]) != 0) {
;;   |                     qhat -= 1;
;;   |                     var c: u1 = 0;
;;   |                     for (0..n) |i| {
;;   |                         const a1 = @addWithOverflow(un[i + j], vn[i]);
;;   |                         const a2 = @addWithOverflow(a1[0], @as(Limb, c));
;;   |                         un[i + j] = a2[0];
;;   |                         c = a1[1] | a2[1];
;;   |                     }
;;   |                     un[j + n] +%= c;
;;   |                 }
;;   | 
;;   |                 if (comptime need_q) q[j] = qhat;
;;   |                 if (j == 0) break;
;;   |                 j -= 1;
;;   |             }
;;   | 
;;   |             if (comptime need_r) {
;;   |                 if (s == 0) {
;;   |                     for (0..M) |i| r[i] = un[i];
;;   |                 } else {
;;   |                     const right: Shift = @intCast(s);
;;   |                     const left: Shift = @intCast(bits - @as(usize, s));
;;   |                     for (0..M) |i| r[i] = (un[i] >> right) | (un[i + 1] << left);
;;   |                 }
;;   |             }
;;   |             return r;
;;   |         }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const d (_ BitVec 256))
; significant(4, v) decrements the length for each leading zero limb.
(define-fun n () (_ BitVec 4)
  (ite (distinct ((_ extract 255 192) d) (_ bv0 64)) #x4
  (ite (distinct ((_ extract 191 128) d) (_ bv0 64)) #x3
  (ite (distinct ((_ extract 127 64) d) (_ bv0 64)) #x2
  (ite (distinct ((_ extract 63 0) d) (_ bv0 64)) #x1 #x0)))))
(define-fun selected () (_ BitVec 4)
  (ite (= n #x0) #x0 (ite (= n #x1) #x1
  (ite (= n #x2) #x2 (ite (= n #x3) #x3 #x4)))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= selected n)
  (= (= selected #x0) (= d (_ bv0 256)))
  (= (= selected #x1) (and (bvugt d (_ bv0 256)) (bvult d (_ bv18446744073709551616 256))))
  (= (= selected #x2) (and (bvuge d (_ bv18446744073709551616 256)) (bvult d (_ bv340282366920938463463374607431768211456 256))))
  (= (= selected #x3) (and (bvuge d (_ bv340282366920938463463374607431768211456 256)) (bvult d (_ bv6277101735386680763835789423207666416102355444464034512896 256))))
  (= (= selected #x4) (bvuge d (_ bv6277101735386680763835789423207666416102355444464034512896 256))))))
(check-sat)
(exit)
