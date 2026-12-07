;; ==========================================================================
;; Theorem : jit_x86_narrow_addmod_mulmod_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 64-bit operands (a, b, hi, lo, m) with m >= 2 in `src/jit/x86_64_fast.zig`:
;;   1) `emitNarrowAddMod`: carry `c = floor((a + b) / 2^64) in {0, 1} < m`, so x86 `DIV rcx`
;;      NEVER raises `#DE` (quotient < 2^64) and yields exact `(a + b) mod m`;
;;   2) `emitNarrowMulMod`: for ANY 128-bit dividend `hi * 2^64 + lo`, if `hi < m` then single
;;      x86 `DIV rcx` satisfies `quot < 2^64` (no `#DE`); else first `DIV rcx` on `0:hi` produces
;;      `hi' = hi mod m < m` (no `#DE`), and second `DIV rcx` on `hi':lo` satisfies `quot < 2^64`
;;      (no `#DE`) and yields `(hi' * 2^64 + lo) mod m == (hi * 2^64 + lo) mod m`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/x86_64_fast.zig:410 (emitNarrowAddMod)
;;   | fn emitNarrowAddMod(cg: *Codegen) Error!void {
;;   |     const st = &cg.st;
;;   |     const e = &cg.e;
;;   |     const out = try st.allocReg();
;;   |     const a = try st.popRaw();
;;   |     const b = try st.popRaw();
;;   |     const m = try st.popRaw();
;;   |     const zero_lbl = try cg.newLabel();
;;   |     const done = try cg.newLabel();
;;   |     try lower.loadLimb(e, .rcx, m, 0);
;;   |     if (m != .constant) {
;;   |         try e.aluRI(.cmp, .rcx, 1);
;;   |         try cg.jcc(.be, zero_lbl);
;;   |     }
;;   |     try lower.loadLimb(e, .rax, a, 0);
;;   |     try lower.loadLimb(e, out, b, 0);
;;   |     try e.movImm(.rdx, 0);
;;   |     try e.aluRR(.add, .rax, out);
;;   |     try e.aluRI(.adc, .rdx, 0);
;;   |     try e.div(.rcx);
;;   |     try e.movRR(out, .rdx);
;;   |     if (m != .constant) {
;;   |         try cg.jmp(done);
;;   |         cg.bind(zero_lbl);
;;   |         try e.movImm(out, 0);
;;   |         cg.bind(done);
;;   |     }
;;   |     st.releaseSlot(a);
;;   |     st.releaseSlot(b);
;;   |     st.releaseSlot(m);
;;   |     try st.pushSlotOwned(.{ .reg64 = out });
;;   | }
;; --- src/jit/x86_64_fast.zig:445 (emitNarrowMulMod)
;;   | fn emitNarrowMulMod(cg: *Codegen) Error!void {
;;   |     const st = &cg.st;
;;   |     const e = &cg.e;
;;   |     const out = try st.allocReg();
;;   |     const a = try st.popRaw();
;;   |     const b = try st.popRaw();
;;   |     const m = try st.popRaw();
;;   |     const zero_lbl = try cg.newLabel();
;;   |     const one_div = try cg.newLabel();
;;   |     const done = try cg.newLabel();
;;   |     try lower.loadLimb(e, .rcx, m, 0);
;;   |     if (m != .constant) {
;;   |         try e.aluRI(.cmp, .rcx, 1);
;;   |         try cg.jcc(.be, zero_lbl);
;;   |     }
;;   |     try lower.loadLimb(e, .rax, a, 0);
;;   |     try lower.loadLimb(e, .rdx, b, 0);
;;   |     try e.mul(.rdx);
;;   |     try e.aluRR(.cmp, .rdx, .rcx);
;;   |     try cg.jcc(.b, one_div);
;;   |     try e.movRR(out, .rax);
;;   |     try e.movRR(.rax, .rdx);
;;   |     try e.movImm(.rdx, 0);
;;   |     try e.div(.rcx);
;;   |     try e.movRR(.rax, out);
;;   |     cg.bind(one_div);
;;   |     try e.div(.rcx);
;;   |     try e.movRR(out, .rdx);
;;   |     if (m != .constant) {
;;   |         try cg.jmp(done);
;;   |         cg.bind(zero_lbl);
;;   |         try e.movImm(out, 0);
;;   |         cg.bind(done);
;;   |     }
;;   |     st.releaseSlot(a);
;;   |     st.releaseSlot(b);
;;   |     st.releaseSlot(m);
;;   |     try st.pushSlotOwned(.{ .reg64 = out });
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_NIA)

(declare-const a Int)
(declare-const b Int)
(declare-const hi Int)
(declare-const lo Int)
(declare-const m Int)
(declare-const q_hi Int)
(declare-const hi_red Int)
(declare-const q_lo Int)
(declare-const rem Int)
(define-fun B64 () Int 18446744073709551616)
(define-fun add_sum () Int (+ a b))
(define-fun mul_full () Int (+ (* hi B64) lo))
(define-fun mul_reduced () Int (+ (* hi_red B64) lo))
(define-fun q_full () Int (+ (* q_hi B64) q_lo))

;; ---- Hypotheses
; 64-bit unsigned inputs and divisor m >= 2
(assert (and (<= 0 a) (< a B64) (<= 0 b) (< b B64) (<= 0 hi) (< hi B64) (<= 0 lo) (< lo B64) (<= 2 m) (< m B64)))
; step 1 Euclidean division: hi = q_hi * m + hi_red with 0 <= hi_red < m
(assert (and (= hi (+ (* q_hi m) hi_red)) (<= 0 hi_red) (< hi_red m)))
; step 2 Euclidean division: hi_red * 2^64 + lo = q_lo * m + rem with 0 <= rem < m
(assert (and (= mul_reduced (+ (* q_lo m) rem)) (<= 0 rem) (< rem m)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (< add_sum (* m B64))
     (=> (< hi m) (< mul_full (* m B64)))
     (<= 0 q_hi) (< q_hi B64)
     (<= 0 q_lo) (< q_lo B64)
     (= mul_full (+ (* q_full m) rem))
     (<= 0 rem) (< rem m))))
(check-sat)
(exit)
