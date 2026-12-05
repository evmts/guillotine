;; ==========================================================================
;; Theorem : flat_memory_u64_wrap_free_bounds
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 64-bit (t0, len0, mem_len) with `t0 < 2^32`, `len0 < 2^32`, and `mem_len < 2^32`:
;;   Checking `t0 + len0 <= mem_len` in 64-bit arithmetic NEVER wraps (even on 32-bit `usize` targets)
;;   and implies both `t0 <= mem_len`, `len0 <= mem_len`, and exact 32-bit `off + len <= mem_len`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/instructions/handlers_keccak.zig:32 (keccak)
;;   |         pub fn keccak(
;;   |             self: *FrameType,
;;   |             cursor: [*]const Dispatch.Item,
;;   |             sp: [*]WordType,
;;   |             gas: FrameType.GasType,
;;   |             t0: u64,
;;   |             t1: u64,
;;   |             t2: u64,
;;   |             t3: u64,
;;   |         ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
;;   |             if (comptime @bitSizeOf(WordType) == 256 and FrameType.Memory.is_flat) {
;;   |                 var s = N.StackView.init(sp, t0, t1, t2, t3);
;;   |                 const size = sp[1];
;;   |                 if (size == 0) {
;;   |                     @branchHint(.unlikely);
;;   |                     N.before(self, .KECCAK256, cursor, s, gas);
;;   |                     s.sp += 1;
;;   |                     s.tos = keccak_fast.EMPTY_HASH_WORD;
;;   |                     return N.next(self, .KECCAK256, cursor, s, gas);
;;   |                 }
;;   |                 const mem_len = self.memory.flat.len;
;;   |                 const size_limbs = handler_abi.toLimbs(WordType, size);
;;   |                 if ((t1 | t2 | t3 | (t0 >> 32) | size_limbs[1] | size_limbs[2] | size_limbs[3] | (size_limbs[0] >> 32)) == 0) {
;;   |                     if (t0 + size_limbs[0] <= @as(u64, mem_len)) {
;;   |                         @branchHint(.likely);
;;   |                         const off: usize = @intCast(t0);
;;   |                         const len: usize = @intCast(size_limbs[0]);
;;   |                         const words: u64 = (@as(u64, len) + 31) >> 5;
;;   |                         const word_gas: u64 = words * GasConstants.Keccak256WordGas;
;;   |                         const gas_after = if (comptime FrameType.gas_checks_disabled)
;;   |                             gas
;;   |                         else
;;   |                             verified_ops.chargeGasChecked(FrameType.GasType, gas, word_gas) orelse {
;;   |                                 @branchHint(.cold);
;;   |                                 N.before(self, .KECCAK256, cursor, s, gas);
;;   |                                 _ = s.pop_unsafe();
;;   |                                 _ = s.pop_unsafe();
;;   |                                 return N.exit(self, .KECCAK256, s, gas, .out_of_gas);
;;   |                             };
;;   |                         N.before(self, .KECCAK256, cursor, s, gas);
;;   |                         const slice = self.memory.flat.data[off .. off + len];
;;   |                         const hash = if (comptime FrameType.config.enable_keccak_cache)
;;   |                             keccak_cache.keccak256Word(slice)
;;   |                         else
;;   |                             keccak_fast.keccak256Word(slice);
;;   |                         s.sp += 1;
;;   |                         s.tos = hash;
;;   |                         return N.next(self, .KECCAK256, cursor, s, gas_after);
;;   |                     }
;;   |                 }
;;   |             }
;;   |             return @call(handler_abi.tail_mod, N.outlined(keccak_general_handler), .{ self, cursor, sp, gas, t0, t1, t2, t3 });
;;   |         }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const t0 (_ BitVec 64))
(declare-const len0 (_ BitVec 64))
(declare-const mem_len (_ BitVec 64))
(define-fun sum64 () (_ BitVec 64) (bvadd t0 len0))

;; ---- Hypotheses
; t0 fits in u32
(assert (= (bvlshr t0 #x0000000000000020) #x0000000000000000))
; len0 fits in u32
(assert (= (bvlshr len0 #x0000000000000020) #x0000000000000000))
; mem_len fits in u32
(assert (= (bvlshr mem_len #x0000000000000020) #x0000000000000000))
; t0 + len0 <= mem_len in u64
(assert (bvule sum64 mem_len))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvuge sum64 t0)
     (bvuge sum64 len0)
     (bvule t0 mem_len)
     (bvule len0 mem_len)
     (= (bvlshr sum64 #x0000000000000020) #x0000000000000000))))
(check-sat)
(exit)
