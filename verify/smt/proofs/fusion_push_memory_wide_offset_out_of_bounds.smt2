;; ==========================================================================
;; Theorem : fusion_push_memory_wide_offset_out_of_bounds
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL fused memory offsets wider than 64 bits and ALL memory sizes a 64-bit
;;   machine can hold: the unfused MLOAD, MSTORE and MSTORE8 never take their in-bounds fast
;;   path (the offset is not inside memory, for a word or for a byte) and their general
;;   handler takes the `offset > maxInt(usize)` exit, which returns OutOfBounds before any
;;   dynamic gas is charged. PUSH_MEMORY_OUT_OF_BOUNDS returns the same OutOfBounds, so the
;;   fused and unfused sequences end the frame identically.
;; Notes   :
;;   usize is 64 bits on every target the register ABI supports (x86_64, aarch64). On a
;;   32-bit target the inline handler still range-checks an offset between 2^32 and 2^64.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/preprocessor/dispatch.zig:1233 (handleMemoryFusion)
;;   |         fn handleMemoryFusion(
;;   |             schedule_items: anytype,
;;   |             schedule_allocator: std.mem.Allocator,
;;   |             value: FrameType.WordType,
;;   |             fusion_type: MemoryFusionType,
;;   |         ) !void {
;;   |             if (value > std.math.maxInt(u64)) {
;;   |                 return appendSynthetic(schedule_items, schedule_allocator, .PUSH_MEMORY_OUT_OF_BOUNDS);
;;   |             }
;;   |             try appendSynthetic(schedule_items, schedule_allocator, switch (fusion_type) {
;;   |                 .push_mload => .PUSH_MLOAD_INLINE,
;;   |                 .push_mstore => .PUSH_MSTORE_INLINE,
;;   |                 .push_mstore8 => .PUSH_MSTORE8_INLINE,
;;   |             });
;;   |             try schedule_items.append(schedule_allocator, .{ .push_inline = .{ .value = @intCast(value) } });
;;   |         }
;; --- src/instructions/handlers_memory_synthetic.zig:130 (push_memory_out_of_bounds)
;;   |         pub fn push_memory_out_of_bounds(
;;   |             self: *FrameType,
;;   |             cursor: [*]const Dispatch.Item,
;;   |             sp: [*]WordType,
;;   |             gas: FrameType.GasType,
;;   |             t0: u64,
;;   |             t1: u64,
;;   |             t2: u64,
;;   |             t3: u64,
;;   |         ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
;;   |             const s = N.StackView.init(sp, t0, t1, t2, t3);
;;   |             N.before(self, .PUSH_MEMORY_OUT_OF_BOUNDS, cursor, s, gas);
;;   |             return N.exit(self, .PUSH_MEMORY_OUT_OF_BOUNDS, s, gas, .out_of_bounds);
;;   |         }
;; --- src/instructions/handlers_memory.zig:176 (mload_general)
;;   |         pub fn mload_general(self: *FrameType, cursor: [*]const Dispatch.Item) Error![*]const FrameType.Dispatch.Item {
;;   |             self.beforeInstruction(.MLOAD, cursor);
;;   |             self.validateOpcodeHandler(.MLOAD, cursor);
;;   |             // MLOAD loads a 32-byte word from memory
;;   |             const offset = self.stack.peek_unsafe();
;;   | 
;;   |             // Check if offset fits in usize
;;   |             if (offset > std.math.maxInt(usize)) {
;;   |                 self.afterComplete(.MLOAD);
;;   |                 return Error.OutOfBounds;
;;   |             }
;;   |             const offset_usize = @as(usize, @intCast(offset));
;;   | 
;;   |             // Calculate gas cost for memory expansion
;;   |             // Check if offset + 32 would overflow u32
;;   |             if (!checkMemoryBounds(offset_usize, 32)) {
;;   |                 self.afterComplete(.MLOAD);
;;   |                 return Error.OutOfBounds;
;;   |             }
;;   |             const end_offset = offset_usize + 32;
;;   |             const memory_expansion_cost = self.memory.get_expansion_cost(@as(u32, @intCast(end_offset)));
;;   |             // Only check and consume dynamic gas (memory expansion), static gas is handled by JUMPDEST
;;   |             if (!chargeGas(self, memory_expansion_cost)) {
;;   |                 @branchHint(.unlikely);
;;   |                 self.afterComplete(.MLOAD);
;;   |                 return Error.OutOfGas;
;;   |             }
;;   | 
;;   |             // Read 32 bytes from memory (EVM-compliant with automatic expansion)
;;   |             const call_alloc = self.getEvm().getCallArenaAllocator();
;;   |             const offset_u32: u32 = @intCast(offset_usize);
;;   |             const value_u256 = self.memory.get_u256_evm(call_alloc, offset_u32) catch |err| switch (err) {
;;   |                 memory_mod.MemoryError.OutOfBounds => {
;;   |                     self.afterComplete(.MLOAD);
;;   |                     return Error.OutOfBounds;
;;   |                 },
;;   |                 memory_mod.MemoryError.MemoryOverflow => {
;;   |                     self.afterComplete(.MLOAD);
;;   |                     return Error.OutOfBounds;
;;   |                 },
;;   |                 else => {
;;   |                     self.afterComplete(.MLOAD);
;;   |                     return Error.AllocationError;
;;   |                 },
;;   |             };
;;   | 
;;   |             // Convert to WordType (truncate if necessary for smaller word types)
;;   |             const value = @as(WordType, @truncate(value_u256));
;;   |             self.stack.set_top_unsafe(value);
;;   | 
;;   |             return dispatch_next.nextInstruction(FrameType, self, cursor, .MLOAD);
;;   |         }
;; --- src/instructions/handlers_memory.zig:231 (mstore_general)
;;   |         pub fn mstore_general(self: *FrameType, cursor: [*]const Dispatch.Item) Error![*]const FrameType.Dispatch.Item {
;;   |             self.beforeInstruction(.MSTORE, cursor);
;;   |             // MSTORE stores a 32-byte word to memory
;;   |             self.validateOpcodeHandler(.MSTORE, cursor);
;;   |             const offset = self.stack.pop_unsafe();
;;   |             const value = self.stack.pop_unsafe();
;;   | 
;;   |             // Check if offset fits in usize
;;   |             if (offset > std.math.maxInt(usize)) {
;;   |                 self.afterComplete(.MSTORE);
;;   |                 return Error.OutOfBounds;
;;   |             }
;;   |             const offset_usize = @as(usize, @intCast(offset));
;;   | 
;;   |             // Calculate gas cost for memory expansion
;;   |             // Check if offset + 32 would overflow u32
;;   |             if (!checkMemoryBounds(offset_usize, 32)) {
;;   |                 self.afterComplete(.MSTORE);
;;   |                 return Error.OutOfBounds;
;;   |             }
;;   |             const end_offset = offset_usize + 32;
;;   |             const memory_expansion_cost = self.memory.get_expansion_cost(@as(u32, @intCast(end_offset)));
;;   |             // Only check and consume dynamic gas (memory expansion), static gas is handled by JUMPDEST
;;   |             if (!chargeGas(self, memory_expansion_cost)) {
;;   |                 @branchHint(.unlikely);
;;   |                 self.afterComplete(.MSTORE);
;;   |                 return Error.OutOfGas;
;;   |             }
;;   | 
;;   |             // Convert to u256 if necessary and store
;;   |             const value_u256 = @as(u256, value);
;;   |             const call_alloc = self.getEvm().getCallArenaAllocator();
;;   |             const offset_u32: u32 = @intCast(offset_usize);
;;   |             self.memory.set_u256_evm(call_alloc, offset_u32, value_u256) catch |err| switch (err) {
;;   |                 memory_mod.MemoryError.OutOfBounds => {
;;   |                     self.afterComplete(.MSTORE);
;;   |                     return Error.OutOfBounds;
;;   |                 },
;;   |                 memory_mod.MemoryError.MemoryOverflow => {
;;   |                     self.afterComplete(.MSTORE);
;;   |                     return Error.OutOfBounds;
;;   |                 },
;;   |                 else => {
;;   |                     self.afterComplete(.MSTORE);
;;   |                     return Error.AllocationError;
;;   |                 },
;;   |             };
;;   | 
;;   |             return dispatch_next.nextInstruction(FrameType, self, cursor, .MSTORE);
;;   |         }
;; --- src/instructions/handlers_memory.zig:284 (mstore8_general)
;;   |         pub fn mstore8_general(
;;   |             self: *FrameType,
;;   |             cursor: [*]const Dispatch.Item,
;;   |         ) Error![*]const FrameType.Dispatch.Item {
;;   |             self.beforeInstruction(.MSTORE8, cursor);
;;   |             self.validateOpcodeHandler(.MSTORE8, cursor);
;;   |             const offset = self.stack.pop_unsafe();
;;   |             const value = self.stack.pop_unsafe();
;;   | 
;;   |             // Check if offset fits in usize
;;   |             if (offset > std.math.maxInt(usize)) {
;;   |                 self.afterComplete(.MSTORE8);
;;   |                 return Error.OutOfBounds;
;;   |             }
;;   |             const offset_usize = @as(usize, @intCast(offset));
;;   | 
;;   |             // Calculate gas cost for memory expansion
;;   |             // Check if offset + 1 would overflow u32
;;   |             if (!checkMemoryBounds(offset_usize, 1)) {
;;   |                 self.afterComplete(.MSTORE8);
;;   |                 return Error.OutOfBounds;
;;   |             }
;;   |             const end_offset = offset_usize + 1;
;;   |             const memory_expansion_cost = self.memory.get_expansion_cost(@as(u32, @intCast(end_offset)));
;;   |             // Only check and consume dynamic gas (memory expansion), static gas is handled by JUMPDEST
;;   |             if (!chargeGas(self, memory_expansion_cost)) {
;;   |                 @branchHint(.unlikely);
;;   |                 self.afterComplete(.MSTORE8);
;;   |                 return Error.OutOfGas;
;;   |             }
;;   | 
;;   |             // Store the least significant byte
;;   |             const byte_value = @as(u8, @truncate(value));
;;   |             const call_alloc = self.getEvm().getCallArenaAllocator();
;;   |             const offset_u32: u32 = @intCast(offset_usize);
;;   |             self.memory.set_byte_evm(call_alloc, offset_u32, byte_value) catch |err| switch (err) {
;;   |                 memory_mod.MemoryError.OutOfBounds => {
;;   |                     self.afterComplete(.MSTORE8);
;;   |                     return Error.OutOfBounds;
;;   |                 },
;;   |                 memory_mod.MemoryError.MemoryOverflow => {
;;   |                     self.afterComplete(.MSTORE8);
;;   |                     return Error.OutOfBounds;
;;   |                 },
;;   |                 else => {
;;   |                     self.afterComplete(.MSTORE8);
;;   |                     return Error.AllocationError;
;;   |                 },
;;   |             };
;;   | 
;;   |             return dispatch_next.nextInstruction(FrameType, self, cursor, .MSTORE8);
;;   |         }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const offset Word)
(declare-const memLen (_ BitVec 64)) ; current memory size in bytes (a usize)
(define-fun MAX_USIZE () Word #x000000000000000000000000000000000000000000000000ffffffffffffffff)
(define-fun len () Word ((_ zero_extend 192) memLen))
; memory.zig word_in_bounds: len >= 32 and offset <= len - 32
(define-fun wordInBounds () Bool (and (bvuge len #x0000000000000000000000000000000000000000000000000000000000000020) (bvule offset (bvsub len #x0000000000000000000000000000000000000000000000000000000000000020))))
; memory.zig byte_in_bounds: len > 0 and offset < len
(define-fun byteInBounds () Bool (and (bvugt len #x0000000000000000000000000000000000000000000000000000000000000000) (bvult offset len)))
; handlers_memory.zig mload_general / mstore_general / mstore8_general, first check
(define-fun generalOutOfBounds () Bool (bvugt offset MAX_USIZE))

;; ---- Hypotheses
; dispatch.zig handleMemoryFusion routes exactly these offsets to the shared handler
(assert (bvugt offset MAX_USIZE))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (not wordInBounds) (not byteInBounds) generalOutOfBounds)))
(check-sat)
(exit)
