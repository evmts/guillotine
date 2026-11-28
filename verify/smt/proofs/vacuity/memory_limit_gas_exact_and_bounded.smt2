;; ==========================================================================
;; Theorem : memory_limit_gas_exact_and_bounded  [VACUITY CHECK]
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL memory limits FrameConfig.validate accepts (bytes <= maxInt(u32)),
;;   memoryExpansionGas(bytes), the gas that fills a memory of that size:
;;     (1) prices words = ceil(bytes / 32) (exact in 65 bits), and words <= 2^27,
;;     (2) for words <= 134217727 is exactly 3w + floor(w^2 / 512): the u64 arithmetic
;;         of memoryGasCost does not wrap, and the result is at most 35184774217725 < 2^63,
;;         so it is a value of an i64 GasType,
;;     (3) for more words is maxInt(u64), which no gas type holds,
;;     (4) for bytes <= 0xFFFFFF (the default limit) is at most 538443776 < 2^31,
;;         a value of an i32 GasType as well, and reaches that bound at 0xFFFFFF.
;; Notes   :
;;   35184774217725 = 3 * (2^27 - 1) + floor((2^27 - 1)^2 / 512).
;;   Z3 5.3.3 does not finish the 128-bit products within 60 s; Bitwuzla 0.11.0 answers in under 1 s.
;; This file asserts ONLY the hypotheses. Expected `sat`: the hypotheses
;; are consistent, so the companion `unsat` proof is not vacuous.
;; Modeled Zig source:
;; --- src/frame/frame_config.zig:190 (memoryLimitIsAddressable)
;;   |     pub fn memoryLimitIsAddressable(memory_limit: u64) bool {
;;   |         return memory_limit <= std.math.maxInt(u32);
;;   |     }
;; --- src/frame/frame_config.zig:197 (memoryExpansionGas)
;;   |     pub fn memoryExpansionGas(bytes: u64) u64 {
;;   |         const words = (bytes >> 5) + @intFromBool(bytes & 31 != 0);
;;   |         if (words > max_priced_memory_words) return std.math.maxInt(u64);
;;   |         return verified_ops.memoryGasCost(words);
;;   |     }
;; --- src/core/verified_ops.zig:193 (memoryGasCost)
;;   | pub inline fn memoryGasCost(words: u64) u64 {
;;   |     return (words * 3) + ((words * words) >> 9);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status sat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const bytes (_ BitVec 64))
; frame_config.zig memoryExpansionGas: words = (bytes >> 5) + @intFromBool(bytes & 31 != 0)
(define-fun expansionWords ((bytes (_ BitVec 64))) (_ BitVec 64)
  (bvadd (bvlshr bytes #x0000000000000005)
         (ite (distinct (bvand bytes #x000000000000001f) #x0000000000000000) #x0000000000000001 #x0000000000000000)))
; verified_ops.zig memoryGasCost (u64 wrapping model)
(define-fun memoryGasCost ((words (_ BitVec 64))) (_ BitVec 64)
  (bvadd (bvmul words #x0000000000000003) (bvlshr (bvmul words words) #x0000000000000009)))
(define-fun memoryExpansionGas ((bytes (_ BitVec 64))) (_ BitVec 64)
  (let ((words (expansionWords bytes)))
    (ite (bvugt words #x0000000007ffffff) #xffffffffffffffff (memoryGasCost words))))
; exact integer cost 3w + floor(w^2 / 512) in 128 bits
(define-fun exactCost ((words (_ BitVec 64))) (_ BitVec 128)
  (let ((x ((_ zero_extend 64) words)))
    (bvadd (bvmul x #x00000000000000000000000000000003) (bvlshr (bvmul x x) #x00000000000000000000000000000009))))
(define-fun words () (_ BitVec 64) (expansionWords bytes))
(define-fun gas () (_ BitVec 64) (memoryExpansionGas bytes))

;; ---- Hypotheses
; FrameConfig.memoryLimitIsAddressable: bytes <= maxInt(u32)
(assert (bvule bytes #x00000000ffffffff))

(check-sat)
(exit)
