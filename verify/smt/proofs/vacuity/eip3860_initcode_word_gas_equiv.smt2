;; ==========================================================================
;; Theorem : eip3860_initcode_word_gas_equiv  [VACUITY CHECK]
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL initcode byte lengths len1, len2 <= 2^32 - 32: Bytecode.calculateInitcodeGas
;;   computes `2 * ceil(len / 32)` without u64 overflow, is monotone, and is <= 3072 for EIP-3860
;;   49152-byte max initcode size.
;; This file asserts ONLY the hypotheses. Expected `sat`: the hypotheses
;; are consistent, so the companion `unsat` proof is not vacuous.
;; Modeled Zig source:
;; --- src/bytecode/bytecode.zig:434 (calculateInitcodeGas)
;;   |         pub fn calculateInitcodeGas(initcode_len: usize) u64 {
;;   |             // Gas cost is 2 per 32-byte word, rounding up (saturating to prevent overflow).
;;   |             const words: u64 = (@as(u64, initcode_len) +| (BYTES_PER_WORD - 1)) / BYTES_PER_WORD;
;;   |             return words *| INITCODE_GAS_PER_WORD;
;;   |         }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status sat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const l1 (_ BitVec 64))
(declare-const l2 (_ BitVec 64))
(define-fun initGas ((n (_ BitVec 64))) (_ BitVec 64)
  (bvmul (bvudiv (bvadd n #x000000000000001f) #x0000000000000020) #x0000000000000002))
(define-fun ceilWords ((n (_ BitVec 64))) (_ BitVec 64)
  (ite (= n #x0000000000000000) #x0000000000000000
    (bvadd (bvudiv (bvsub n #x0000000000000001) #x0000000000000020) #x0000000000000001)))

;; ---- Hypotheses
; l1 <= 2^32 - 32
(assert (bvule l1 #x00000000ffffffe0))
; l2 <= 2^32 - 32
(assert (bvule l2 #x00000000ffffffe0))

(check-sat)
(exit)
