;; ==========================================================================
;; Theorem : precompile_blake2f_input_and_gas_bounds  [VACUITY CHECK]
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 32-bit `rounds` and 64-bit `gas_limit`:
;;   blake2f.execute's gas_cost = 1 * zero_extend(rounds) never overflows u64,
;;   and when gas_limit >= gas_cost, remaining gas = gas_limit - gas_cost <= gas_limit with zero underflow.
;; This file asserts ONLY the hypotheses. Expected `sat`: the hypotheses
;; are consistent, so the companion `unsat` proof is not vacuous.
;; Modeled Zig source:
;; --- lib/voltaire/src/precompiles/blake2f.zig:11 (execute)
;;   | pub fn execute(
;;   |     allocator: std.mem.Allocator,
;;   |     input: []const u8,
;;   |     gas_limit: u64,
;;   | ) PrecompileError!PrecompileResult {
;;   |     if (input.len != 213) {
;;   |         return error.InvalidInput;
;;   |     }
;;   | 
;;   |     const rounds = std.mem.readInt(u32, input[0..4], .big);
;;   |     const gas_cost = PER_ROUND_GAS * rounds;
;;   | 
;;   |     if (gas_limit < gas_cost) {
;;   |         return error.OutOfGas;
;;   |     }
;;   | 
;;   |     const output = try allocator.alloc(u8, 64);
;;   |     errdefer allocator.free(output);
;;   | 
;;   |     Blake2.compress(input, output) catch |err| switch (err) {
;;   |         error.InvalidInput => return error.InvalidInput,
;;   |         error.InvalidOutput => return error.InvalidOutputSize,
;;   |     };
;;   | 
;;   |     return PrecompileResult{
;;   |         .output = output,
;;   |         .gas_used = gas_cost,
;;   |     };
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status sat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const rounds (_ BitVec 32))
(declare-const gas_limit (_ BitVec 64))
(define-fun gas_cost () (_ BitVec 64) ((_ zero_extend 32) rounds))

;; ---- Hypotheses
; gas_limit >= gas_cost
(assert (bvuge gas_limit gas_cost))

(check-sat)
(exit)
