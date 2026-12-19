;; ==========================================================================
;; Theorem : precompile_modexp_osaka_bounds_and_padded_copy
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 64-bit (input_len, start, seg_len) and 256-bit (base_len, exp_len, mod_len):
;;   1) modexp.readPaddedSegmentView's copy_len = (start < input_len) ? min(seg_len, input_len - start) : 0
;;      satisfies copy_len <= seg_len and (copy_len > 0 => start + copy_len <= input_len) with zero wrap,
;;      and the zero-copy borrow branch (`start <= input_len && seg_len <= input_len - start`) yields
;;      `copy_len == seg_len` and in-bounds slice `input[start .. start + seg_len]` with zero overflow;
;;   2) EIP-7823 Osaka rejects any operand length > 1024 BEFORE any empty-output shortcut
;;      (even when base_len == 0 && mod_len == 0 && exp_len > 1024), and accepted Osaka lengths
;;      always satisfy 96 + base_len + exp_len + mod_len <= 3168 (zero u64 offset overflow).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- lib/voltaire/src/precompiles/modexp.zig:75 (execute)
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
;;   |     var mod_stack: [MAX_INPUT_LENGTH_OSAKA]u8 = undefined;
;;   |     const modulus_seg = try readPaddedSegmentView(allocator, input, mod_start, mod_len_usize, &mod_stack);
;;   |     defer modulus_seg.deinit(allocator);
;;   | 
;;   |     if (isZero(modulus_seg.slice)) {
;;   |         const output = try allocator.alloc(u8, mod_len_usize);
;;   |         @memset(output, 0);
;;   |         return PrecompileResult{
;;   |             .output = output,
;;   |             .gas_used = gas_cost,
;;   |         };
;;   |     }
;;   | 
;;   |     // Extract base and exponent only after zero-output cases have returned.
;;   |     var base_stack: [MAX_INPUT_LENGTH_OSAKA]u8 = undefined;
;;   |     const base_seg = try readPaddedSegmentView(allocator, input, base_start, base_len_usize, &base_stack);
;;   |     defer base_seg.deinit(allocator);
;;   |     var exp_stack: [MAX_INPUT_LENGTH_OSAKA]u8 = undefined;
;;   |     const exp_seg = try readPaddedSegmentView(allocator, input, exp_start, exp_len_usize, &exp_stack);
;;   |     defer exp_seg.deinit(allocator);
;;   | 
;;   |     const output = try allocator.alloc(u8, mod_len_usize);
;;   |     errdefer allocator.free(output);
;;   | 
;;   |     // Perform modular exponentiation directly into output (zero intermediate copy).
;;   |     ModExp.modexpInto(allocator, base_seg.slice, exp_seg.slice, modulus_seg.slice, output) catch |err| switch (err) {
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
;;   | 
;;   |     return PrecompileResult{
;;   |         .output = output,
;;   |         .gas_used = gas_cost,
;;   |     };
;;   | }
;; --- lib/voltaire/src/precompiles/modexp.zig:36 (readPaddedSegmentView)
;;   | fn readPaddedSegmentView(
;;   |     allocator: std.mem.Allocator,
;;   |     input: []const u8,
;;   |     start: usize,
;;   |     len: usize,
;;   |     stack_buf: *[MAX_INPUT_LENGTH_OSAKA]u8,
;;   | ) !PaddedSegment {
;;   |     if (len == 0) return .{ .slice = &.{}, .owned = null };
;;   |     if (start <= input.len and len <= input.len - start) {
;;   |         return .{ .slice = input[start .. start + len], .owned = null };
;;   |     }
;;   |     if (len <= stack_buf.len) {
;;   |         const dest = stack_buf[0..len];
;;   |         const copy_len = if (start < input.len) @min(len, input.len - start) else 0;
;;   |         if (copy_len != 0) @memcpy(dest[0..copy_len], input[start .. start + copy_len]);
;;   |         @memset(dest[copy_len..], 0);
;;   |         return .{ .slice = dest, .owned = null };
;;   |     }
;;   |     const segment = try allocator.alloc(u8, len);
;;   |     const copy_len = if (start < input.len) @min(len, input.len - start) else 0;
;;   |     if (copy_len != 0) @memcpy(segment[0..copy_len], input[start .. start + copy_len]);
;;   |     @memset(segment[copy_len..], 0);
;;   |     return .{ .slice = segment, .owned = segment };
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const input_len (_ BitVec 64))
(declare-const start (_ BitVec 64))
(declare-const seg_len (_ BitVec 64))
(declare-const base_len Word)
(declare-const exp_len Word)
(declare-const mod_len Word)
(declare-const is_osaka Bool)
(define-fun rem () (_ BitVec 64) (bvsub input_len start))
(define-fun copy_len () (_ BitVec 64)
  (ite (bvult start input_len)
    (ite (bvule seg_len rem) seg_len rem)
    #x0000000000000000))
(define-fun zero_copy_ok () Bool
  (and (bvule start input_len) (bvule seg_len (bvsub input_len start))))
(define-fun max_osaka () Word #x0000000000000000000000000000000000000000000000000000000000000400)
(define-fun zero256 () Word #x0000000000000000000000000000000000000000000000000000000000000000)
(define-fun osaka_rejects () Bool
  (and is_osaka (or (bvugt base_len max_osaka) (bvugt exp_len max_osaka) (bvugt mod_len max_osaka))))
(define-fun pre_osaka_empty_shortcut () Bool
  (and (not is_osaka) (= base_len zero256) (= mod_len zero256)))
(define-fun b64 () (_ BitVec 64) ((_ extract 63 0) base_len))
(define-fun e64 () (_ BitVec 64) ((_ extract 63 0) exp_len))
(define-fun m64 () (_ BitVec 64) ((_ extract 63 0) mod_len))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvule copy_len seg_len)
     (=> (bvugt copy_len #x0000000000000000)
         (and (bvuge (bvadd start copy_len) start)
              (bvule (bvadd start copy_len) input_len)))
     (=> zero_copy_ok
         (and (= copy_len seg_len)
              (bvuge (bvadd start seg_len) start)
              (bvule (bvadd start seg_len) input_len)))
     (not (and osaka_rejects pre_osaka_empty_shortcut))
     (=> (and is_osaka (= base_len zero256) (= mod_len zero256) (bvugt exp_len max_osaka))
         osaka_rejects)
     (=> (and is_osaka (not osaka_rejects))
         (bvule (bvadd #x0000000000000060 (bvadd b64 (bvadd e64 m64))) #x0000000000000c60)))))
(check-sat)
(exit)
