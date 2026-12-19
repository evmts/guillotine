;; ==========================================================================
;; Theorem : block_accumulator_dup_repeat_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL initial BlockAccumulator states (gas, se, min_s, max_s), DUP depths n in 1..16,
;;   and positive static gas costs (g_dup, g_op, g_swap1): stepping one (DUPn; OP) pair or
;;   (DUPn; SWAP1; SUB) triple preserves stack_effect (`se' = se`), so repeating it a second time
;;   leaves (se, min_s, max_s) identically unchanged and only adds static gas via associative
;;   saturating u64 addition. Thus O(1) `accumulateFusedAcc` equals stepping all `count` copies.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/preprocessor/dispatch.zig:1829 (accumulateFusedAcc)
;;   |         inline fn accumulateFusedAcc(
;;   |             comptime Iterator: type,
;;   |             acc: *verified_ops.BlockAccumulator,
;;   |             code: []const u8,
;;   |             start_pc: usize,
;;   |             end_pc: usize,
;;   |             fused: anytype,
;;   |         ) void {
;;   |             switch (fused) {
;;   |                 .dup_add_repeat,
;;   |                 .dup_mul_repeat,
;;   |                 .dup_sub_repeat,
;;   |                 .dup_and_repeat,
;;   |                 .dup_or_repeat,
;;   |                 .dup_xor_repeat,
;;   |                 => |r| {
;;   |                     const dup_op = code[start_pc];
;;   |                     const bin_op = code[start_pc + 1];
;;   |                     Iterator.accumulate(acc, dup_op);
;;   |                     Iterator.accumulate(acc, bin_op);
;;   |                     const pair_gas: u64 = @as(u64, Iterator.static_gas[dup_op]) + @as(u64, Iterator.static_gas[bin_op]);
;;   |                     acc.addGas(@as(u64, r.count - 1) *| pair_gas);
;;   |                 },
;;   |                 .dup_swap1_sub_repeat => |r| {
;;   |                     const dup_op = code[start_pc];
;;   |                     Iterator.accumulate(acc, dup_op);
;;   |                     Iterator.accumulate(acc, 0x90);
;;   |                     Iterator.accumulate(acc, 0x03);
;;   |                     const triple_gas: u64 = @as(u64, Iterator.static_gas[dup_op]) +
;;   |                         @as(u64, Iterator.static_gas[0x90]) + @as(u64, Iterator.static_gas[0x03]);
;;   |                     acc.addGas(@as(u64, r.count - 1) *| triple_gas);
;;   |                 },
;;   |                 else => {
;;   |                     var part = start_pc;
;;   |                     while (part < end_pc) : (part += Iterator.instructionLen(code[part])) {
;;   |                         Iterator.accumulate(acc, code[part]);
;;   |                     }
;;   |                 },
;;   |             }
;;   |         }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_NIA)

(declare-const gas Int) (declare-const se Int) (declare-const min_s Int) (declare-const max_s Int)
(declare-const n Int) (declare-const g_dup Int) (declare-const g_op Int) (declare-const g_swap1 Int)
(declare-const k Int)
(define-fun satAdd ((a Int) (b Int)) Int (ite (>= (+ a b) 18446744073709551615) 18446744073709551615 (+ a b)))
(define-fun imin ((a Int) (b Int)) Int (ite (< a b) a b))
(define-fun imax ((a Int) (b Int)) Int (ite (> a b) a b))
; One (DUPn; OP) pair: stepDup(n) then stepRegular(2, 1)
(define-fun min1_pair () Int (imin (imin min_s (- se n)) (- (+ se 1) 2)))
(define-fun max1_pair () Int (imax (imax max_s (+ se 1)) se))
(define-fun se1_pair () Int se)
; Second (DUPn; OP) pair starting from (se1_pair, min1_pair, max1_pair)
(define-fun min2_pair () Int (imin (imin min1_pair (- se1_pair n)) (- (+ se1_pair 1) 2)))
(define-fun max2_pair () Int (imax (imax max1_pair (+ se1_pair 1)) se1_pair))
; One (DUPn; SWAP1; SUB) triple: stepDup(n), stepSwap(1), stepRegular(2, 1)
(define-fun min1_tri () Int (imin (imin (imin min_s (- se n)) (- (+ se 1) 2)) (- (+ se 1) 2)))
(define-fun max1_tri () Int (imax (imax max_s (+ se 1)) se))
(define-fun min2_tri () Int (imin (imin (imin min1_tri (- se n)) (- (+ se 1) 2)) (- (+ se 1) 2)))
(define-fun max2_tri () Int (imax (imax max1_tri (+ se 1)) se))
; Associativity of saturating u64 gas sum for k-step induction
(define-fun pair_g () Int (+ g_dup g_op))
(define-fun tri_g () Int (+ g_dup g_swap1 g_op))

;; ---- Hypotheses
; gas in u64
(assert (and (<= 0 gas) (< gas 18446744073709551616)))
; n in 1..16
(assert (and (<= 1 n) (<= n 16)))
; g_dup non-negative small
(assert (and (<= 0 g_dup) (<= g_dup 65535)))
; g_op non-negative small
(assert (and (<= 0 g_op) (<= g_op 65535)))
; g_swap1 non-negative small
(assert (and (<= 0 g_swap1) (<= g_swap1 65535)))
; k in u32 >= 2
(assert (and (<= 2 k) (< k 4294967296)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
    (= min2_pair min1_pair)
    (= max2_pair max1_pair)
    (= min2_tri min1_tri)
    (= max2_tri max1_tri)
    (= (satAdd (satAdd gas pair_g) (* (- k 1) pair_g)) (satAdd gas (* k pair_g)))
    (= (satAdd (satAdd gas tri_g) (* (- k 1) tri_g)) (satAdd gas (* k tri_g))))))
(check-sat)
(exit)
