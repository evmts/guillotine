;; ==========================================================================
;; Theorem : fast_precompile_bn254_pairing_blake2f_gas_exact
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL input lengths `in_len` (64-bit) with `in_len % 192 == 0` and `forwarded_gas` (64-bit),
;;   and for ALL 32-bit `rounds` of BLAKE2F:
;;   1) BN254 pairing gas `45000 + 34000 * (in_len / 192)` matches arbitrary-precision arithmetic whenever
;;      checked `mul` and `add` do not overflow 64 bits, and whenever `forwarded_gas >= gas_cost` the
;;      remaining gas `forwarded_gas - gas_cost` does not underflow.
;;   2) BLAKE2F gas `1 * zext32(rounds)` never overflows u64, and `forwarded_gas >= rounds` guarantees
;;      no underflow on `forwarded_gas - rounds`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/evm.zig:7637 (isFastBuiltinPrecompile)
;;   |         pub inline fn isFastBuiltinPrecompile(self: *const Self, address: primitives.Address) bool {
;;   |             if (comptime !config.enable_precompiles or !fast_access_list or
;;   |                 config.precompile_overrides.len != 0 or config.InspectorType != void or
;;   |                 config.enable_jit_audit or !config.eips.hardfork.isAtLeast(.BERLIN) or
;;   |                 !@hasDecl(Db, "hasPrecompileAccount"))
;;   |             {
;;   |                 return false;
;;   |             }
;;   |             if (comptime config.enable_jit) {
;;   |                 if (self.jit_uncompiled_ancestors > 0) return false;
;;   |             }
;;   |             if (self.runtime_precompile_overrides.len != 0 or self.stateful_precompile_dispatcher != null) {
;;   |                 return false;
;;   |             }
;;   |             if (self.database.hasPrecompileAccount(address.bytes)) return false;
;;   |             if (address.bytes[18] == 0) {
;;   |                 const b = address.bytes[19];
;;   |                 if (b == 1 or b == 2 or b == 4 or (b >= 6 and b <= 9)) return isBuiltinPrecompileActive(address);
;;   |                 return false;
;;   |             }
;;   |             if (comptime config.eips.hardfork.isAtLeast(.OSAKA)) {
;;   |                 if (address.bytes[18] == 0x01 and address.bytes[19] == 0x00) {
;;   |                     return isBuiltinPrecompileActive(address);
;;   |                 }
;;   |             }
;;   |             return false;
;;   |         }
;; --- src/evm.zig:7667 (executeFastBuiltinPrecompile)
;;   |         pub fn executeFastBuiltinPrecompile(
;;   |             self: *Self,
;;   |             address: primitives.Address,
;;   |             input: []const u8,
;;   |             forwarded_gas: u64,
;;   |             out_buf: []u8,
;;   |         ) NestedCallOutcome {
;;   |             if (address.bytes[18] == 0) {
;;   |                 switch (address.bytes[19]) {
;;   |                     4 => {
;;   |                         const words: u64 = (@as(u64, input.len) + 31) >> 5;
;;   |                         const gas_cost = precompiles.identity.BASE_GAS + precompiles.identity.PER_WORD_GAS * words;
;;   |                         if (forwarded_gas < gas_cost) {
;;   |                             self.clear_return_data();
;;   |                             return .{ .success = false, .gas_left = 0 };
;;   |                         }
;;   |                         if (input.len == 0) {
;;   |                             self.clear_return_data();
;;   |                             return .{ .success = true, .gas_left = forwarded_gas - gas_cost };
;;   |                         }
;;   |                         const dest = self.acquireReturnSlice(input.len) catch |err| {
;;   |                             self.noteHostFailure(err);
;;   |                             self.clear_return_data();
;;   |                             return .{ .success = false, .gas_left = 0 };
;;   |                         };
;;   |                         if (input.ptr != dest.ptr) @memmove(dest, input);
;;   |                         self.return_data = dest;
;;   |                         const copy_len = @min(dest.len, out_buf.len);
;;   |                         if (copy_len > 0) @memcpy(out_buf[0..copy_len], dest[0..copy_len]);
;;   |                         return .{ .success = true, .gas_left = forwarded_gas - gas_cost };
;;   |                     },
;;   |                     1 => {
;;   |                         if (forwarded_gas < precompiles.ecrecover.GAS) {
;;   |                             self.clear_return_data();
;;   |                             return .{ .success = false, .gas_left = 0 };
;;   |                         }
;;   |                         const buf = self.simulation_return orelse &self.inline_return;
;;   |                         const out = precompiles.ecrecover.executeInto(input, buf[0..32]);
;;   |                         self.return_data = out;
;;   |                         const copy_len = @min(out.len, out_buf.len);
;;   |                         if (copy_len > 0) @memcpy(out_buf[0..copy_len], out[0..copy_len]);
;;   |                         return .{ .success = true, .gas_left = forwarded_gas - precompiles.ecrecover.GAS };
;;   |                     },
;;   |                     2 => {
;;   |                         const words: u64 = (@as(u64, input.len) + 31) >> 5;
;;   |                         const gas_cost = precompiles.sha256.BASE_GAS + precompiles.sha256.PER_WORD_GAS * words;
;;   |                         if (forwarded_gas < gas_cost) {
;;   |                             self.clear_return_data();
;;   |                             return .{ .success = false, .gas_left = 0 };
;;   |                         }
;;   |                         const buf = self.simulation_return orelse &self.inline_return;
;;   |                         precompiles.sha256.hash(input, buf[0..32]);
;;   |                         const out = buf[0..32];
;;   |                         self.return_data = out;
;;   |                         const copy_len = @min(out.len, out_buf.len);
;;   |                         if (copy_len > 0) @memcpy(out_buf[0..copy_len], out[0..copy_len]);
;;   |                         return .{ .success = true, .gas_left = forwarded_gas - gas_cost };
;;   |                     },
;;   |                     6 => {
;;   |                         const gas_cost = precompiles.bn254_add.GAS;
;;   |                         if (forwarded_gas < gas_cost) {
;;   |                             self.clear_return_data();
;;   |                             return .{ .success = false, .gas_left = 0 };
;;   |                         }
;;   |                         var input_buf: [128]u8 = undefined;
;;   |                         const in_ptr: *const [128]u8 = if (input.len >= 128) input[0..128] else blk: {
;;   |                             input_buf = @splat(0);
;;   |                             @memcpy(input_buf[0..input.len], input);
;;   |                             break :blk &input_buf;
;;   |                         };
;;   |                         const buf = self.simulation_return orelse &self.inline_return;
;;   |                         crypto.bn254.bn254Add(in_ptr, buf[0..64]) catch {
;;   |                             self.clear_return_data();
;;   |                             return .{ .success = false, .gas_left = 0 };
;;   |                         };
;;   |                         const out = buf[0..64];
;;   |                         self.return_data = out;
;;   |                         const copy_len = @min(out.len, out_buf.len);
;;   |                         if (copy_len > 0) @memcpy(out_buf[0..copy_len], out[0..copy_len]);
;;   |                         return .{ .success = true, .gas_left = forwarded_gas - gas_cost };
;;   |                     },
;;   |                     7 => {
;;   |                         const gas_cost = precompiles.bn254_mul.GAS;
;;   |                         if (forwarded_gas < gas_cost) {
;;   |                             self.clear_return_data();
;;   |                             return .{ .success = false, .gas_left = 0 };
;;   |                         }
;;   |                         var input_buf: [96]u8 = undefined;
;;   |                         const in_ptr: *const [96]u8 = if (input.len >= 96) input[0..96] else blk: {
;;   |                             input_buf = @splat(0);
;;   |                             @memcpy(input_buf[0..input.len], input);
;;   |                             break :blk &input_buf;
;;   |                         };
;;   |                         const buf = self.simulation_return orelse &self.inline_return;
;;   |                         crypto.bn254.bn254Mul(in_ptr, buf[0..64]) catch {
;;   |                             self.clear_return_data();
;;   |                             return .{ .success = false, .gas_left = 0 };
;;   |                         };
;;   |                         const out = buf[0..64];
;;   |                         self.return_data = out;
;;   |                         const copy_len = @min(out.len, out_buf.len);
;;   |                         if (copy_len > 0) @memcpy(out_buf[0..copy_len], out[0..copy_len]);
;;   |                         return .{ .success = true, .gas_left = forwarded_gas - gas_cost };
;;   |                     },
;;   |                     8 => {
;;   |                         if (input.len % 192 != 0) {
;;   |                             self.clear_return_data();
;;   |                             return .{ .success = false, .gas_left = 0 };
;;   |                         }
;;   |                         const num_pairs: u64 = input.len / 192;
;;   |                         const pair_gas = std.math.mul(u64, precompiles.bn254_pairing.PER_POINT_GAS, num_pairs) catch {
;;   |                             self.clear_return_data();
;;   |                             return .{ .success = false, .gas_left = 0 };
;;   |                         };
;;   |                         const gas_cost = std.math.add(u64, precompiles.bn254_pairing.BASE_GAS, pair_gas) catch {
;;   |                             self.clear_return_data();
;;   |                             return .{ .success = false, .gas_left = 0 };
;;   |                         };
;;   |                         if (forwarded_gas < gas_cost) {
;;   |                             self.clear_return_data();
;;   |                             return .{ .success = false, .gas_left = 0 };
;;   |                         }
;;   |                         const valid = crypto.bn254.bn254Pairing(input) catch {
;;   |                             self.clear_return_data();
;;   |                             return .{ .success = false, .gas_left = 0 };
;;   |                         };
;;   |                         const buf = self.simulation_return orelse &self.inline_return;
;;   |                         @memset(buf[0..31], 0);
;;   |                         buf[31] = @intFromBool(valid);
;;   |                         const out = buf[0..32];
;;   |                         self.return_data = out;
;;   |                         const copy_len = @min(out.len, out_buf.len);
;;   |                         if (copy_len > 0) @memcpy(out_buf[0..copy_len], out[0..copy_len]);
;;   |                         return .{ .success = true, .gas_left = forwarded_gas - gas_cost };
;;   |                     },
;;   |                     9 => {
;;   |                         if (input.len != 213) {
;;   |                             self.clear_return_data();
;;   |                             return .{ .success = false, .gas_left = 0 };
;;   |                         }
;;   |                         const rounds = std.mem.readInt(u32, input[0..4], .big);
;;   |                         const gas_cost: u64 = precompiles.blake2f.PER_ROUND_GAS * rounds;
;;   |                         if (forwarded_gas < gas_cost) {
;;   |                             self.clear_return_data();
;;   |                             return .{ .success = false, .gas_left = 0 };
;;   |                         }
;;   |                         const buf = self.simulation_return orelse &self.inline_return;
;;   |                         crypto.Blake2.compress(input, buf[0..64]) catch {
;;   |                             self.clear_return_data();
;;   |                             return .{ .success = false, .gas_left = 0 };
;;   |                         };
;;   |                         const out = buf[0..64];
;;   |                         self.return_data = out;
;;   |                         const copy_len = @min(out.len, out_buf.len);
;;   |                         if (copy_len > 0) @memcpy(out_buf[0..copy_len], out[0..copy_len]);
;;   |                         return .{ .success = true, .gas_left = forwarded_gas - gas_cost };
;;   |                     },
;;   |                     else => {
;;   |                         invariant.assert(false, "executeFastBuiltinPrecompile: unexpected low precompile address");
;;   |                         self.clear_return_data();
;;   |                         return .{ .success = false, .gas_left = 0 };
;;   |                     },
;;   |                 }
;;   |             }
;;   |             if (comptime config.eips.hardfork.isAtLeast(.OSAKA)) {
;;   |                 const gas_cost = precompiles.p256verify.GAS_COST_EIP7951;
;;   |                 if (forwarded_gas < gas_cost) {
;;   |                     self.clear_return_data();
;;   |                     return .{ .success = false, .gas_left = 0 };
;;   |                 }
;;   |                 const valid = input.len == precompiles.p256verify.INPUT_LENGTH and precompiles.p256verify.verify(
;;   |                     input[0..32],
;;   |                     input[32..64],
;;   |                     input[64..96],
;;   |                     input[96..128],
;;   |                     input[128..160],
;;   |                 );
;;   |                 if (!valid) {
;;   |                     self.clear_return_data();
;;   |                     return .{ .success = true, .gas_left = forwarded_gas - gas_cost };
;;   |                 }
;;   |                 const buf = self.simulation_return orelse &self.inline_return;
;;   |                 @memset(buf[0..31], 0);
;;   |                 buf[31] = 1;
;;   |                 const out = buf[0..32];
;;   |                 self.return_data = out;
;;   |                 const copy_len = @min(out.len, out_buf.len);
;;   |                 if (copy_len > 0) @memcpy(out_buf[0..copy_len], out[0..copy_len]);
;;   |                 return .{ .success = true, .gas_left = forwarded_gas - gas_cost };
;;   |             }
;;   |             invariant.assert(false, "executeFastBuiltinPrecompile: unexpected precompile address");
;;   |             self.clear_return_data();
;;   |             return .{ .success = false, .gas_left = 0 };
;;   |         }
;; --- src/instructions/keccak_cache.zig:209 (keccak256CachedWord32)
;;   | pub fn keccak256CachedWord32(input: *const [32]u8, out: *u256) callconv(.c) u32 {
;;   |     if (getTable()) |table| {
;;   |         const h = hashKey32(input);
;;   |         const entry = &table[@as(usize, @truncate(h)) & index_mask];
;;   |         if (entry.len == 32 and entry.hash == h and eql32(&entry.data, input)) {
;;   |             @branchHint(.likely);
;;   |             out.* = entry.digest;
;;   |             return 0;
;;   |         }
;;   |         out.* = fillMiss32(entry, h, input);
;;   |         return 0;
;;   |     }
;;   |     if (comptime keccak_fast.has_direct_word) {
;;   |         return keccak_fast.keccak256DirectWord32(input, out);
;;   |     }
;;   |     out.* = keccak_fast.keccak256Word(input);
;;   |     return 0;
;;   | }
;; --- src/instructions/keccak_cache.zig:229 (keccak256CachedWord64)
;;   | pub fn keccak256CachedWord64(input: *const [64]u8, out: *u256) callconv(.c) u32 {
;;   |     if (getTable()) |table| {
;;   |         const h = hashKey64(input);
;;   |         const entry = &table[@as(usize, @truncate(h)) & index_mask];
;;   |         if (entry.len == 64 and entry.hash == h and eql64(&entry.data, input)) {
;;   |             @branchHint(.likely);
;;   |             out.* = entry.digest;
;;   |             return 0;
;;   |         }
;;   |         out.* = fillMiss64(entry, h, input);
;;   |         return 0;
;;   |     }
;;   |     if (comptime keccak_fast.has_direct_word) {
;;   |         return keccak_fast.keccak256DirectWord64(input, out);
;;   |     }
;;   |     out.* = keccak_fast.keccak256Word(input);
;;   |     return 0;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const num_pairs (_ BitVec 64))
(declare-const forwarded_gas (_ BitVec 64))
(declare-const rounds (_ BitVec 32))
(define-fun base () (_ BitVec 64) #x000000000000afc8)
(define-fun per_pair () (_ BitVec 64) #x00000000000084d0)
(define-fun wide_pairs () (_ BitVec 128) ((_ zero_extend 64) num_pairs))
(define-fun wide_cost () (_ BitVec 128)
  (bvadd ((_ zero_extend 64) base) (bvmul ((_ zero_extend 64) per_pair) wide_pairs)))
(define-fun no_overflow () Bool (bvule wide_cost #x0000000000000000ffffffffffffffff))
(define-fun cost64 () (_ BitVec 64) (bvadd base (bvmul per_pair num_pairs)))
(define-fun rounds64 () (_ BitVec 64) ((_ zero_extend 32) rounds))

;; ---- Hypotheses
; num_pairs fits u64 / 192
(assert (bvule num_pairs #x0015555555555555))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
     (=> no_overflow (= ((_ zero_extend 64) cost64) wide_cost))
     (=> (and no_overflow (bvuge forwarded_gas cost64))
         (bvule (bvsub forwarded_gas cost64) forwarded_gas))
     (=> (bvuge forwarded_gas rounds64)
         (bvule (bvsub forwarded_gas rounds64) forwarded_gas)))))
(check-sat)
(exit)
