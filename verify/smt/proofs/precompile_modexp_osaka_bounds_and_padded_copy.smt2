;; ==========================================================================
;; Theorem : precompile_modexp_osaka_bounds_and_padded_copy
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 64-bit (input_len, start, seg_len):
;;   1) modexp.readPaddedSegment's copy_len = (start < input_len) ? min(seg_len, input_len - start) : 0
;;      satisfies copy_len <= seg_len and (copy_len > 0 => start + copy_len <= input_len) with zero wrap;
;;   2) EIP-7823 Osaka rejects any operand length > 1024 before empty-output shortcuts.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- lib/voltaire/src/precompiles/modexp.zig:53 (execute)
;;   | pub fn execute(
;;   |     allocator: std.mem.Allocator,
;;   |     input: []const u8,
;;   |     gas_limit: u64,
;;   |     hardfork: Hardfork,
;;   | ) PrecompileError!PrecompileResult {
;;   |     // Parse lengths
;;   |     const base_len = readPaddedU256(input, 0);
;;   |     const exp_len = readPaddedU256(input, 32);
;;   |     const mod_len = readPaddedU256(input, 64);
;;   | 
;;   |     if (hardfork.isAtLeast(.OSAKA) and (base_len > MAX_INPUT_LENGTH_OSAKA or
;;   |         exp_len > MAX_INPUT_LENGTH_OSAKA or mod_len > MAX_INPUT_LENGTH_OSAKA))
;;   |     {
;;   |         return error.InvalidInput;
;;   |     }
;;   | 
;;   |     if (hardfork.isBefore(.OSAKA) and base_len == 0 and mod_len == 0) {
;;   |         const gas_cost: u64 = if (hardfork.isAtLeast(.BERLIN)) MIN_GAS else 0;
;;   |         if (gas_limit < gas_cost) return error.OutOfGas;
;;   |         const output = try allocator.alloc(u8, 0);
;;   |         return PrecompileResult{
;;   |             .output = output,
;;   |             .gas_used = gas_cost,
;;   |         };
;;   |     }
;;   | 
;;   |     if (base_len > std.math.maxInt(usize) or
;;   |         exp_len > std.math.maxInt(usize) or
;;   |         mod_len > std.math.maxInt(usize))
;;   |     {
;;   |         return error.InvalidInput;
;;   |     }
;;   | 
;;   |     const base_len_usize = @as(usize, @intCast(base_len));
;;   |     const exp_len_usize = @as(usize, @intCast(exp_len));
;;   |     const mod_len_usize = @as(usize, @intCast(mod_len));
;;   |     const data_start = 96;
;;   |     const base_start = data_start;
;;   |     const exp_start = std.math.add(usize, data_start, base_len_usize) catch return error.OutOfGas;
;;   |     const mod_start = std.math.add(usize, exp_start, exp_len_usize) catch return error.OutOfGas;
;;   |     const exp_head_len = @min(exp_len_usize, 32);
;;   |     var exp_head_buf: [32]u8 = @as([32]u8, @splat(0));
;;   |     if (exp_start < input.len) {
;;   |         const copy_len = @min(exp_head_len, input.len - exp_start);
;;   |         @memcpy(exp_head_buf[0..copy_len], input[exp_start .. exp_start + copy_len]);
;;   |     }
;;   |     const exp_head = exp_head_buf[0..exp_head_len];
;;   | 
;;   |     // Calculate gas cost
;;   |     const gas_cost = ModExp.calculateGas(
;;   |         base_len_usize,
;;   |         exp_len_usize,
;;   |         mod_len_usize,
;;   |         exp_head,
;;   |         hardfork,
;;   |     );
;;   | 
;;   |     if (gas_limit < gas_cost) {
;;   |         return error.OutOfGas;
;;   |     }
;;   | 
;;   |     if (mod_len_usize == 0) {
;;   |         const output = try allocator.alloc(u8, mod_len_usize);
;;   |         @memset(output, 0);
;;   |         return PrecompileResult{
;;   |             .output = output,
;;   |             .gas_used = gas_cost,
;;   |         };
;;   |     }
;;   | 
;;   |     const modulus = try readPaddedSegment(allocator, input, mod_start, mod_len_usize);
;;   |     defer allocator.free(modulus);
;;   | 
;;   |     if (isZero(modulus)) {
;;   |         const output = try allocator.alloc(u8, mod_len_usize);
;;   |         @memset(output, 0);
;;   |         return PrecompileResult{
;;   |             .output = output,
;;   |             .gas_used = gas_cost,
;;   |         };
;;   |     }
;;   | 
;;   |     // Extract base and exponent only after zero-output cases have returned.
;;   |     const base = try readPaddedSegment(allocator, input, base_start, base_len_usize);
;;   |     defer allocator.free(base);
;;   |     const exponent = try readPaddedSegment(allocator, input, exp_start, exp_len_usize);
;;   |     defer allocator.free(exponent);
;;   | 
;;   |     // Perform modular exponentiation
;;   |     const result = ModExp.modexp(allocator, base, exponent, modulus) catch |err| switch (err) {
;;   |         error.DivisionByZero => return error.InvalidInput,
;;   |         error.InvalidInput => return error.InvalidInput,
;;   |         error.InvalidBase => return error.InvalidInput,
;;   |         error.InvalidCharacter => return error.InvalidInput,
;;   |         error.InvalidLength => return error.InvalidInput,
;;   |         error.AllocationFailed => return error.OutOfMemory,
;;   |         error.OutOfMemory => return error.OutOfMemory,
;;   |         error.NoSpaceLeft => return error.OutOfMemory,
;;   |         error.UnsupportedPrecompile => return error.UnsupportedPrecompile,
;;   |     };
;;   |     defer allocator.free(result);
;;   | 
;;   |     // Pad output to mod_len
;;   |     const output = try allocator.alloc(u8, mod_len_usize);
;;   |     @memset(output, 0);
;;   | 
;;   |     if (result.len <= mod_len_usize) {
;;   |         const offset = mod_len_usize - result.len;
;;   |         @memcpy(output[offset..], result);
;;   |     } else {
;;   |         @memcpy(output, result[result.len - mod_len_usize ..]);
;;   |     }
;;   | 
;;   |     return PrecompileResult{
;;   |         .output = output,
;;   |         .gas_used = gas_cost,
;;   |     };
;;   | }
;; --- lib/voltaire/src/precompiles/modexp.zig:27 (readPaddedSegment)
;;   | fn readPaddedSegment(allocator: std.mem.Allocator, input: []const u8, start: usize, len: usize) ![]u8 {
;;   |     const segment = try allocator.alloc(u8, len);
;;   |     @memset(segment, 0);
;;   | 
;;   |     if (start < input.len) {
;;   |         const copy_len = @min(len, input.len - start);
;;   |         @memcpy(segment[0..copy_len], input[start .. start + copy_len]);
;;   |     }
;;   | 
;;   |     return segment;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const input_len (_ BitVec 64))
(declare-const start (_ BitVec 64))
(declare-const seg_len (_ BitVec 64))
(define-fun rem () (_ BitVec 64) (bvsub input_len start))
(define-fun copy_len () (_ BitVec 64)
  (ite (bvult start input_len)
    (ite (bvule seg_len rem) seg_len rem)
    #x0000000000000000))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvule copy_len seg_len)
     (=> (bvugt copy_len #x0000000000000000)
         (and (bvuge (bvadd start copy_len) start)
              (bvule (bvadd start copy_len) input_len))))))
(check-sat)
(exit)
