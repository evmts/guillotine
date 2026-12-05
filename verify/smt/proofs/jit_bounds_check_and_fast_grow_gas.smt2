;; ==========================================================================
;; Theorem : jit_bounds_check_and_fast_grow_gas
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   1) For ALL 256-bit offset, u32 width >= 1, and u64 len64:
;;      fast_paths.boundsCheck passes iff offset < 2^64 and offset + width <= len64 (no wrap).
;;   2) For ALL word-aligned memory_len <= memory_limit <= 64 GiB and offset in {memory_len, memory_len+32}:
;;      fast_paths.emitMstoreFastGrow's 64-bit quadratic memory cost formula
;;      `(nw * nw >> 9) + nw + (nw << 1)` never overflows u64, is >= old memory_cost,
;;      and its delta equals exact `memoryCost((off+32)/32) - memoryCost(memory_len/32)`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/fast_paths.zig:137 (boundsCheck)
;;   | fn boundsCheck(cg: *Codegen, offset: Operand, width: u32, len_field: u32, slow: Label) Error!void {
;;   |     const e = &cg.e;
;;   |     switch (offset) {
;;   |         .constant => |value| {
;;   |             try e.ldr(T.a, R.ctx, len_field);
;;   |             try cg.cmpConst(T.a, @as(u64, @intCast(value)) + width);
;;   |             try cg.bcond(.lo, slow);
;;   |         },
;;   |         .limbs => |limbs| {
;;   |             const high = try orLimbs(cg, &.{ limbs[1], limbs[2], limbs[3] });
;;   |             if (high != zr) try cg.cbnz(high, slow);
;;   |             try e.ldr(T.a, R.ctx, len_field);
;;   |             if (width == 1) {
;;   |                 try e.cmp(limbs[0], T.a);
;;   |                 return cg.bcond(.hs, slow);
;;   |             }
;;   |             // offset <= length - width, with the subtraction checked first so
;;   |             // that neither side can wrap.
;;   |             try e.subsImm(T.a, T.a, width);
;;   |             try cg.bcond(.lo, slow);
;;   |             try e.cmp(limbs[0], T.a);
;;   |             try cg.bcond(.hi, slow);
;;   |         },
;;   |     }
;;   | }
;; --- src/jit/fast_paths.zig:825 (emitMstoreFastGrow)
;;   | fn emitMstoreFastGrow(cg: *Codegen, off_limbs: Limbs, rejoin_store: Label) Error!void {
;;   |     const off_reg = off_limbs[0];
;;   |     if (off_reg == zr) return;
;;   |     const e = &cg.e;
;;   |     const fallback = try cg.newLabel();
;;   |     const gap_ok = try cg.newLabel();
;;   |     const high = try orLimbs(cg, &.{ off_limbs[1], off_limbs[2], off_limbs[3] });
;;   |     if (high != zr) try cg.cbnz(high, fallback);
;;   |     // Custom memory_resize hooks must always be notified via the helper.
;;   |     try e.ldr(T.a, R.helpers, helperOffset("memory_resize"));
;;   |     try cg.cbnz(T.a, fallback);
;;   |     try e.ldr(T.a, R.ctx, ctxOffset("memory_len"));
;;   |     try e.subs(T.d, off_reg, T.a);
;;   |     try cg.cbz(T.d, gap_ok);
;;   |     try e.cmpImm(T.d, 32);
;;   |     try cg.bcond(.ne, fallback);
;;   |     cg.bind(gap_ok);
;;   |     // `memory_len` is a multiple of 32 and `gap` is 0 or 32, so `off + 32` is word-aligned.
;;   |     try e.addsImm(T.b, off_reg, 32);
;;   |     try cg.bcond(.hs, fallback);
;;   |     try e.ldr(T.c, R.ctx, ctxOffset("memory_cap"));
;;   |     try e.cmp(T.b, T.c);
;;   |     try cg.bcond(.hi, fallback);
;;   |     try e.ldr(T.c, R.ctx, ctxOffset("memory_limit"));
;;   |     try e.cmp(T.b, T.c);
;;   |     try cg.bcond(.hi, fallback);
;;   |     try e.ldr(T.a, R.ctx, ctxOffset("memory_ptr"));
;;   |     try cg.cbz(T.a, fallback);
;;   |     // Charge exact quadratic memory expansion gas: (3*nw + (nw*nw >> 9)) - memory_cost.
;;   |     // Guard `nw <= 0xFFFF_FFFF` so `nw * nw` never wraps 64-bit arithmetic in standalone runs.
;;   |     try e.lsrImm(T.c, T.b, 5);
;;   |     try e.lsrImm(T.a, T.c, 32);
;;   |     try cg.cbnz(T.a, fallback);
;;   |     try e.mul(T.a, T.c, T.c);
;;   |     try e.lsrImm(T.a, T.a, 9);
;;   |     try e.add(T.a, T.a, T.c);
;;   |     try e.lslImm(T.c, T.c, 1);
;;   |     try e.add(T.c, T.a, T.c);
;;   |     try e.ldr(T.a, R.ctx, ctxOffset("memory_cost"));
;;   |     try e.sub(T.a, T.c, T.a);
;;   |     try e.subs(R.gas, R.gas, T.a);
;;   |     try cg.bcond(.lt, Codegen.exit_oog);
;;   |     try e.str(T.c, R.ctx, ctxOffset("memory_cost"));
;;   |     try e.str(T.b, R.ctx, ctxOffset("memory_len"));
;;   |     try cg.cbz(T.d, rejoin_store);
;;   |     try e.ldr(T.a, R.ctx, ctxOffset("memory_ptr"));
;;   |     try e.add(T.a, T.a, off_reg);
;;   |     try e.stp(zr, zr, T.a, -32, .offset);
;;   |     try e.stp(zr, zr, T.a, -16, .offset);
;;   |     try cg.b(rejoin_store);
;;   |     cg.bind(fallback);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_NIA)

(declare-const offset Int)
(declare-const width Int)
(declare-const len64 Int)
(define-fun off64 () Int (mod offset 18446744073709551616))
(define-fun high_zero () Bool (< offset 18446744073709551616))
(define-fun jit_bounds_ok () Bool
  (and high_zero
       (ite (= width 1)
         (< off64 len64)
         (and (>= len64 width)
              (<= off64 (- len64 width))))))
(define-fun spec_bounds_ok () Bool
  (and (< offset 18446744073709551616)
       (<= (+ off64 width) len64)))

; emitMstoreFastGrow gas delta
(declare-const mem_len Int)
(declare-const mem_limit Int)
(declare-const grow_off Int)
(define-fun new_len () Int (+ grow_off 32))
(define-fun nw () Int (div new_len 32))
(define-fun ow () Int (div mem_len 32))
(define-fun nw_sq () Int (* nw nw))
(define-fun jit_cost ((w Int)) Int (+ (+ (div (* w w) 512) w) (* 2 w)))
(define-fun spec_cost ((w Int)) Int (+ (* 3 w) (div (* w w) 512)))
(define-fun new_cost () Int (jit_cost nw))
(define-fun old_cost () Int (jit_cost ow))

;; ---- Hypotheses
; u256 offset, u32 width >= 1, u64 len64
(assert (and (<= 0 offset) (<= offset 115792089237316195423570985008687907853269984665640564039457584007913129639935) (<= 1 width) (<= width 4294967295) (<= 0 len64) (<= len64 18446744073709551615)))
; mem_len is 32-byte word aligned and <= mem_limit <= 64 GiB
(assert (and (<= 0 mem_len) (= (mod mem_len 32) 0) (<= mem_len mem_limit) (<= mem_limit 68719476736)))
; grow_off is mem_len or mem_len + 32, and new_len <= mem_limit
(assert (and (or (= grow_off mem_len) (= grow_off (+ mem_len 32))) (<= new_len mem_limit)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= jit_bounds_ok spec_bounds_ok)
     (<= nw_sq 18446744073709551615)
     (<= new_cost 18446744073709551615)
     (= new_cost (spec_cost nw))
     (= old_cost (spec_cost ow))
     (>= new_cost old_cost)
     (= (- new_cost old_cost) (- (spec_cost nw) (spec_cost ow))))))
(check-sat)
(exit)
