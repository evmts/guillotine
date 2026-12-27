//! Dispatch-schedule preprocessor (`Preprocessor`) for Tier 1 fused execution.
//!
//! Compiles analyzed `Bytecode` into a flat stream of `Dispatch.Item` entries
//! (handler pointers, inline immediates, and basic-block gas/stack metadata).
const std = @import("std");
const builtin = @import("builtin");
const opcode_mod = @import("../opcodes/opcode.zig");
const Opcode = @import("../opcodes/opcode_data.zig").Opcode;
const OpcodeSynthetic = @import("../opcodes/opcode_synthetic.zig").OpcodeSynthetic;
const bytecode_mod = @import("../bytecode/bytecode.zig");
const ArrayList = std.ArrayListAligned;
const dispatch_metadata = @import("dispatch_metadata.zig");
const dispatch_jump_table = @import("dispatch_jump_table.zig");
const dispatch_opcode_data = @import("dispatch_opcode_data.zig");
const dispatch_pretty_print = @import("dispatch_pretty_print.zig");
const handler_abi = @import("handler_abi.zig");
const verified_ops = @import("../core/verified_ops.zig");
const invariant = @import("../internal/invariant.zig");

pub fn Preprocessor(FrameType: type) type {
    return struct {
        const Self = @This();

        /// Returns the appropriate tail call modifier based on the target architecture
        /// and compiler backend.
        /// WebAssembly doesn't support tail calls by default, so we use .auto for wasm targets.
        /// Zig's self-hosted x86_64 backend cannot lower guaranteed tail calls either; it gets
        /// .auto so the handlers still compile there (each instruction then consumes native
        /// stack, so that backend is for tests and debugging, not long-running execution).
        /// Production builds force the LLVM backend, which always gets .always_tail.
        pub inline fn getTailCallModifier() std.builtin.CallModifier {
            return if (comptime builtin.target.cpu.arch == .wasm32 or builtin.target.cpu.arch == .wasm64)
                .auto
            else if (comptime builtin.zig_backend == .stage2_x86_64)
                .auto
            else
                .always_tail;
        }

        const Metadata = dispatch_metadata.DispatchMetadata(FrameType);

        const OpcodeHandler = *const fn (
            frame: *FrameType,
            cursor: [*]const Item,
            sp: [*]FrameType.WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode;

        /// True when a schedule item carries a runtime tag naming what it holds.
        ///
        /// Debug and ReleaseSafe builds, and builds with the tracer compiled in, keep the
        /// tag so the schedule can be validated item by item (`validateOpcodeHandler`,
        /// `DispatchSchedule.validate`, the tracer). Every other build drops it: the
        /// item is then eight bytes and a handler reads its metadata without a check. That
        /// is sound because a handler's metadata layout is fixed by the handler itself,
        /// which the schedule builder alone chooses.
        pub const item_tagged = handler_abi.hooksEnabled(FrameType);

        /// One slot of the dispatch schedule: a handler pointer or one word of the
        /// preceding handler's metadata.
        pub const Item = if (item_tagged) union(enum) {
            opcode_handler: OpcodeHandler,
            jump_dest: Metadata.JumpDestMetadata,
            push_inline: Metadata.PushInlineMetadata,
            pc: Metadata.PcMetadata,
            jump_static: Metadata.JumpStaticMetadata,
            first_block_gas: Metadata.FirstBlockMetadata,
        } else extern union {
            opcode_handler: OpcodeHandler,
            jump_dest: Metadata.JumpDestMetadata,
            push_inline: Metadata.PushInlineMetadata,
            pc: Metadata.PcMetadata,
            jump_static: Metadata.JumpStaticMetadata,
            first_block_gas: Metadata.FirstBlockMetadata,
        };

        comptime {
            if (!item_tagged and @sizeOf(Item) != 8) {
                @compileError(std.fmt.comptimePrint(
                    "untagged dispatch Item must be 8 bytes, found {d}",
                    .{@sizeOf(Item)},
                ));
            }
        }

        /// Number of 64-bit limbs the schedule stores for a PUSH with `size` immediate
        /// bytes: one for PUSH1-8, two for PUSH9-16, three for PUSH17-24, four for PUSH25-32.
        pub fn pushLimbCount(size: u8) u8 {
            invariant.assert(size >= 1 and size <= 32, "Dispatch.pushLimbCount: push size out of 1..32 range");
            return (size + 7) / 8;
        }

        /// Number of 64-bit limbs needed to hold `value`: 1 for anything that fits 64
        /// bits (zero included), up to 4. A fused PUSH + op stores its operand in this
        /// many inline limbs, so leading zero bytes of the immediate cost nothing.
        pub fn operandLimbCount(value: u256) u8 {
            const bits: u16 = 256 - @as(u16, @clz(value));
            return @intCast(@max(1, (bits + 63) / 64));
        }

        /// Append the low `limbs` 64-bit limbs of `value` as inline metadata, least
        /// significant first.
        fn appendLimbs(schedule_items: anytype, schedule_allocator: std.mem.Allocator, value: u256, limbs: u8) !void {
            var limb: u8 = 0;
            while (limb < limbs) : (limb += 1) {
                const shift: u8 = @intCast(@as(u16, limb) * 64);
                const limb_value: u64 = @truncate(value >> shift);
                try schedule_items.append(schedule_allocator, .{ .push_inline = .{ .value = limb_value } });
            }
        }

        /// Append a PUSH handler followed by its value as `pushLimbCount(size)` inline
        /// 64-bit limbs, least significant first. The handler rebuilds the word from the
        /// schedule itself, so no PUSH reads through a pointer.
        fn processPushOpcode(
            schedule_items: anytype,
            schedule_allocator: std.mem.Allocator,
            opcode_handlers: *const [256]OpcodeHandler,
            data: anytype,
        ) !void {
            invariant.assert(data.size >= 1 and data.size <= 32, "Dispatch.processPushOpcode: size out of range");
            const push_opcode = 0x60 + data.size - 1;

            try schedule_items.append(schedule_allocator, .{ .opcode_handler = opcode_handlers.*[push_opcode] });
            try appendLimbs(schedule_items, schedule_allocator, data.value, pushLimbCount(data.size));
        }

        cursor: [*]const Item,

        pub const JumpDestMetadata = Metadata.JumpDestMetadata;
        pub const FirstBlockMetadata = Metadata.FirstBlockMetadata;
        pub const PushInlineMetadata = Metadata.PushInlineMetadata;
        pub const PcMetadata = Metadata.PcMetadata;
        pub const JumpStaticMetadata = Metadata.JumpStaticMetadata;

        pub const JumpTable = dispatch_jump_table.JumpTable(FrameType, Self);

        pub const UnifiedOpcode = opcode_mod.UnifiedOpcode;

        /// Validate that the cursor points to the expected handler and metadata for the given opcode.
        /// This includes validating:
        /// - Handler pointer matches expected opcode handler
        /// - Metadata type matches expected format for the opcode
        /// - Stack requirements are met (min/max stack sizes)
        /// Only runs in Debug and ReleaseSafe modes.
        pub inline fn validateOpcodeHandler(
            self: Self,
            comptime opcode: UnifiedOpcode,
            frame: *FrameType,
        ) void {
            if (comptime (builtin.mode != .debug and builtin.mode != .safe)) return;

            // Helper function for conditional tracing assertions
            const tracerAssert = struct {
                fn call(f: *FrameType, condition: bool, comptime message: []const u8) void {
                    (&f.getEvm().tracer).assert(condition, message);
                }
            }.call;

            // Validate handler pointer matches expected opcode handler
            const frame_handlers = @import("../frame/frame_handlers.zig");
            const expected_handler = if (opcode.isRegular())
                FrameType.opcode_handlers[@backingInt(opcode.toOpcode())]
            else
                frame_handlers.getSyntheticHandler(FrameType, opcode.toSynthetic());

            const handler_matches = self.cursor[0].opcode_handler == expected_handler or
                (opcode == .INVALID and self.cursor[0].opcode_handler == frame_handlers.undefinedHandler(FrameType));
            tracerAssert(frame, handler_matches, "Opcode handler mismatch");

            // Validate metadata type and stack requirements based on opcode
            switch (opcode) {
                // Opcodes with PC metadata
                .PC => {
                    tracerAssert(frame, self.cursor[1] == .pc, "PC opcode: expected .pc metadata");
                    tracerAssert(
                        frame,
                        frame.stack.size() < @TypeOf(frame.stack).stack_capacity,
                        "Dispatch validation failed",
                    ); // Ensure space for push
                },

                // Opcodes with inline push metadata (PUSH1-PUSH8)
                .PUSH1, .PUSH2, .PUSH3, .PUSH4, .PUSH5, .PUSH6, .PUSH7, .PUSH8 => {
                    tracerAssert(frame, self.cursor[1] == .push_inline, "PUSH opcode: expected .push_inline metadata");
                    tracerAssert(
                        frame,
                        frame.stack.size() < @TypeOf(frame.stack).stack_capacity,
                        "Dispatch validation failed",
                    ); // Ensure space for push
                },

                // Opcodes with multi-limb inline push metadata (PUSH9-PUSH32)
                .PUSH9,
                .PUSH10,
                .PUSH11,
                .PUSH12,
                .PUSH13,
                .PUSH14,
                .PUSH15,
                .PUSH16,
                .PUSH17,
                .PUSH18,
                .PUSH19,
                .PUSH20,
                .PUSH21,
                .PUSH22,
                .PUSH23,
                .PUSH24,
                .PUSH25,
                .PUSH26,
                .PUSH27,
                .PUSH28,
                .PUSH29,
                .PUSH30,
                .PUSH31,
                .PUSH32,
                => {
                    const push_bytes = @backingInt(opcode) - @backingInt(UnifiedOpcode.PUSH1) + 1;
                    const limbs = comptime pushLimbCount(@intCast(push_bytes));
                    inline for (1..@as(usize, limbs) + 1) |limb| {
                        tracerAssert(
                            frame,
                            self.cursor[limb] == .push_inline,
                            "PUSH opcode: expected .push_inline limb metadata",
                        );
                    }
                    tracerAssert(
                        frame,
                        frame.stack.size() < @TypeOf(frame.stack).stack_capacity,
                        "Dispatch validation failed",
                    ); // Ensure space for push
                },

                // JUMPDEST with gas and stack validation metadata
                .JUMPDEST => {
                    tracerAssert(frame, self.cursor[1] == .jump_dest, "JUMPDEST: expected .jump_dest metadata");
                    // Stack validation is done within JUMPDEST handler using metadata
                },

                // Jump operations
                .JUMP => {
                    // Stack validation moved to handler to return proper error instead of asserting
                },
                .JUMPI => {
                    // Stack validation moved to handler to return proper error instead of asserting
                },

                // Static jump operations with jump_static metadata
                .JUMP_TO_STATIC_LOCATION, .JUMPI_TO_STATIC_LOCATION => {
                    tracerAssert(frame, self.cursor[1] == .jump_static, "Static jump: expected .jump_static metadata");
                    tracerAssert(
                        frame,
                        self.cursor[2] == .jump_dest,
                        "Static jump: expected the target block's .jump_dest metadata",
                    );
                    if (opcode == .JUMPI_TO_STATIC_LOCATION) {
                        tracerAssert(
                            frame,
                            self.cursor[3] == .jump_dest,
                            "JUMPI_TO_STATIC: expected the fall-through block's .jump_dest metadata",
                        );
                        tracerAssert(
                            frame,
                            frame.stack.size() >= 1,
                            "JUMPI_TO_STATIC: stack underflow, requires condition",
                        );
                    }
                },

                // Arithmetic operations requiring 2 stack items
                .ADD, .MUL, .SUB, .DIV, .SDIV, .MOD, .SMOD => {
                    tracerAssert(frame, frame.stack.size() >= 2, "Binary op: stack underflow, requires 2 items");
                },

                // ADDMOD and MULMOD require 3 stack items
                .ADDMOD, .MULMOD => {
                    tracerAssert(frame, frame.stack.size() >= 3, "Ternary op: stack underflow, requires 3 items");
                },

                // EXP and SIGNEXTEND require 2 stack items
                .EXP, .SIGNEXTEND => {
                    tracerAssert(frame, frame.stack.size() >= 2, "Binary op: stack underflow, requires 2 items");
                },

                // Comparison operations requiring 2 stack items (except ISZERO)
                .LT, .GT, .SLT, .SGT, .EQ => {
                    tracerAssert(frame, frame.stack.size() >= 2, "Binary op: stack underflow, requires 2 items");
                },
                .ISZERO => {
                    tracerAssert(frame, frame.stack.size() >= 1, "Unary op: stack underflow, requires 1 item");
                },

                // Bitwise operations
                .AND, .OR, .XOR => {
                    tracerAssert(frame, frame.stack.size() >= 2, "Binary op: stack underflow, requires 2 items");
                },
                .NOT, .CLZ => {
                    tracerAssert(frame, frame.stack.size() >= 1, "Unary op: stack underflow, requires 1 item");
                },
                .BYTE, .SHL, .SHR, .SAR => {
                    tracerAssert(frame, frame.stack.size() >= 2, "Binary op: stack underflow, requires 2 items");
                },

                // Memory operations
                .MLOAD => {
                    tracerAssert(frame, frame.stack.size() >= 1, "Unary op: stack underflow, requires 1 item");
                },
                .MSTORE => {
                    tracerAssert(frame, frame.stack.size() >= 2, "Binary op: stack underflow, requires 2 items");
                },
                .MSTORE8 => {
                    tracerAssert(frame, frame.stack.size() >= 2, "Binary op: stack underflow, requires 2 items");
                },
                .MSIZE => {
                    tracerAssert(
                        frame,
                        frame.stack.size() < @TypeOf(frame.stack).stack_capacity,
                        "Dispatch validation failed",
                    );
                },
                .MCOPY => {
                    tracerAssert(frame, frame.stack.size() >= 3, "Ternary op: stack underflow, requires 3 items");
                },

                // Storage operations
                .SLOAD, .TLOAD => {
                    tracerAssert(frame, frame.stack.size() >= 1, "Unary op: stack underflow, requires 1 item");
                },
                .SSTORE, .TSTORE => {
                    tracerAssert(frame, frame.stack.size() >= 2, "Binary op: stack underflow, requires 2 items");
                },

                // Stack operations
                .POP => {
                    tracerAssert(frame, frame.stack.size() >= 1, "Unary op: stack underflow, requires 1 item");
                },
                .PUSH0 => {
                    tracerAssert(
                        frame,
                        frame.stack.size() < @TypeOf(frame.stack).stack_capacity,
                        "Dispatch validation failed",
                    );
                },

                // DUP operations
                .DUP1,
                .DUP2,
                .DUP3,
                .DUP4,
                .DUP5,
                .DUP6,
                .DUP7,
                .DUP8,
                .DUP9,
                .DUP10,
                .DUP11,
                .DUP12,
                .DUP13,
                .DUP14,
                .DUP15,
                .DUP16,
                => {
                    // Stack validation is handled in the handler itself to return proper errors
                    // The handler checks stack.size() >= n and returns Error.StackUnderflow
                    // We don't assert here to avoid crashes on invalid bytecode
                },

                // SWAP operations
                .SWAP1,
                .SWAP2,
                .SWAP3,
                .SWAP4,
                .SWAP5,
                .SWAP6,
                .SWAP7,
                .SWAP8,
                .SWAP9,
                .SWAP10,
                .SWAP11,
                .SWAP12,
                .SWAP13,
                .SWAP14,
                .SWAP15,
                .SWAP16,
                => {
                    // Stack validation is handled in the handler itself to return proper errors
                    // The handler checks stack.size() >= n and returns Error.StackUnderflow
                    // We don't assert here to avoid crashes on invalid bytecode
                },

                // LOG operations (stack: offset, length, topic1..topicN)
                .LOG0 => {
                    tracerAssert(frame, frame.stack.size() >= 2, "Dispatch validation failed");
                },
                .LOG1 => {
                    tracerAssert(frame, frame.stack.size() >= 3, "Dispatch validation failed");
                },
                .LOG2 => {
                    tracerAssert(frame, frame.stack.size() >= 4, "Dispatch validation failed");
                },
                .LOG3 => {
                    tracerAssert(frame, frame.stack.size() >= 5, "Dispatch validation failed");
                },
                .LOG4 => {
                    tracerAssert(frame, frame.stack.size() >= 6, "Dispatch validation failed");
                },

                // EIP-8141 Frame Transaction opcodes
                .APPROVE => {
                    tracerAssert(frame, frame.stack.size() >= 3, "APPROVE: stack underflow, requires 3 items");
                },
                .TXPARAMLOAD, .TXPARAMSIZE => {
                    tracerAssert(frame, frame.stack.size() >= 1, "TXPARAM: stack underflow, requires 1 item");
                },
                .TXPARAMCOPY => {
                    tracerAssert(frame, frame.stack.size() >= 4, "TXPARAMCOPY: stack underflow, requires 4 items");
                },
                .FRAMEDATALOAD, .FRAMEPARAM => {
                    tracerAssert(frame, frame.stack.size() >= 2, "FRAME op: stack underflow, requires 2 items");
                },
                .FRAMEDATACOPY => {
                    tracerAssert(frame, frame.stack.size() >= 4, "FRAMEDATACOPY: stack underflow, requires 4 items");
                },

                // Keccak256
                .KECCAK256 => {
                    tracerAssert(frame, frame.stack.size() >= 2, "Binary op: stack underflow, requires 2 items");
                },

                // Context operations that push values
                .ADDRESS,
                .ORIGIN,
                .CALLER,
                .CALLVALUE,
                .CALLDATASIZE,
                .CODESIZE,
                .GASPRICE,
                .RETURNDATASIZE,
                .COINBASE,
                .TIMESTAMP,
                .NUMBER,
                .PREVRANDAO,
                .GASLIMIT,
                .CHAINID,
                .SELFBALANCE,
                .BASEFEE,
                .BLOBBASEFEE,
                .SLOTNUM,
                .GAS,
                => {
                    tracerAssert(
                        frame,
                        frame.stack.size() < @TypeOf(frame.stack).stack_capacity,
                        "Dispatch validation failed",
                    );
                },

                // Context operations that require stack items
                .BALANCE, .EXTCODESIZE, .EXTCODEHASH, .BLOCKHASH, .BLOBHASH => {
                    tracerAssert(frame, frame.stack.size() >= 1, "Unary op: stack underflow, requires 1 item");
                },
                .CALLDATALOAD => {
                    tracerAssert(frame, frame.stack.size() >= 1, "Unary op: stack underflow, requires 1 item");
                },
                .CALLDATACOPY, .CODECOPY, .RETURNDATACOPY => {
                    tracerAssert(frame, frame.stack.size() >= 3, "Ternary op: stack underflow, requires 3 items");
                },
                .EXTCODECOPY => {
                    tracerAssert(frame, frame.stack.size() >= 4, "Dispatch validation failed");
                },

                // System operations
                .CREATE => {
                    tracerAssert(frame, frame.stack.size() >= 3, "Ternary op: stack underflow, requires 3 items");
                },
                .CREATE2 => {
                    tracerAssert(frame, frame.stack.size() >= 4, "Dispatch validation failed");
                },
                .CALL, .CALLCODE => {
                    tracerAssert(frame, frame.stack.size() >= 7, "Dispatch validation failed");
                },
                .DELEGATECALL, .STATICCALL => {
                    tracerAssert(frame, frame.stack.size() >= 6, "Dispatch validation failed");
                },
                .RETURN, .REVERT => {
                    tracerAssert(frame, frame.stack.size() >= 2, "Binary op: stack underflow, requires 2 items");
                },
                .SELFDESTRUCT => {
                    tracerAssert(frame, frame.stack.size() >= 1, "Unary op: stack underflow, requires 1 item");
                },

                // Synthetic arithmetic opcodes with inline metadata
                // PUSH_ADD_INLINE can work with empty stack (just pushes), others require 1 item
                .PUSH_ADD_INLINE => {
                    tracerAssert(
                        frame,
                        self.cursor[1] == .push_inline,
                        "Invalid metadata for synthetic opcode: expected push_inline",
                    );
                    // PUSH_ADD_INLINE handles empty stack case internally
                },
                .PUSH_MUL_INLINE,
                .PUSH_DIV_INLINE,
                .PUSH_SUB_INLINE,
                .PUSH_AND_INLINE,
                .PUSH_OR_INLINE,
                .PUSH_XOR_INLINE,
                .PUSH_SHL_INLINE,
                .PUSH_SHR_INLINE,
                .PUSH_SAR_INLINE,
                .PUSH_SWAP1_SUB_INLINE,
                .PUSH_SWAP1_DIV_INLINE,
                .PUSH_SWAP1_MOD_INLINE,
                => {
                    tracerAssert(
                        frame,
                        self.cursor[1] == .push_inline,
                        "Invalid metadata for synthetic opcode: expected push_inline",
                    );
                    tracerAssert(
                        frame,
                        frame.stack.size() >= 1,
                        "Stack underflow for synthetic opcode: requires 1 item",
                    );
                },
                // PUSH (2^160 - 1) + AND: no metadata, masks the top item in place.
                .AND_MASK160, .CONST_FOLD5_AND_MASK160, .ISZERO_ISZERO => {
                    tracerAssert(frame, frame.stack.size() >= 1, "Stack underflow for unary synthetic opcode: requires 1 item");
                },
                .SWAP1_POP, .POP2, .DUP2_MSTORE => {
                    tracerAssert(frame, frame.stack.size() >= 2, "Stack underflow for synthetic opcode: requires 2 items");
                },
                .SWAP2_POP, .SWAP2_SWAP1, .POP3, .ADD_MSTORE => {
                    tracerAssert(frame, frame.stack.size() >= 3, "Stack underflow for synthetic opcode: requires 3 items");
                },
                .DUP_ADD, .DUP_AND => {
                    tracerAssert(
                        frame,
                        self.cursor[1] == .push_inline,
                        "DUP_OP: expected .push_inline metadata",
                    );
                    const dup_n: usize = @intCast(self.cursor[1].push_inline.value);
                    tracerAssert(frame, frame.stack.size() >= dup_n, "DUP_OP: stack underflow");
                },
                .DUP_ADD_REPEAT,
                .DUP_MUL_REPEAT,
                .DUP_SUB_REPEAT,
                .DUP_AND_REPEAT,
                .DUP_OR_REPEAT,
                .DUP_XOR_REPEAT,
                .DUP_SWAP1_SUB_REPEAT,
                => {
                    const repeat = @import("../instructions/handlers_repeat_synthetic.zig");
                    tracerAssert(
                        frame,
                        self.cursor[1] == .push_inline,
                        "DUP_OP_REPEAT: expected .push_inline metadata",
                    );
                    const meta = self.cursor[1].push_inline.value;
                    const dup_n: usize = repeat.unpackDupN(meta);
                    const count = repeat.unpackCount(meta);
                    tracerAssert(frame, dup_n >= 1 and dup_n <= 16, "DUP_OP_REPEAT: dup_n out of 1..16");
                    tracerAssert(frame, count >= 2, "DUP_OP_REPEAT: repeat count below 2");
                    tracerAssert(frame, frame.stack.size() >= dup_n, "DUP_OP_REPEAT: stack underflow");
                    tracerAssert(
                        frame,
                        frame.stack.size() < @TypeOf(frame.stack).stack_capacity,
                        "DUP_OP_REPEAT: stack overflow",
                    );
                },
                .PUSH_PUSH_INLINE => {
                    tracerAssert(
                        frame,
                        self.cursor[1] == .push_inline and self.cursor[2] == .push_inline,
                        "PUSH_PUSH_INLINE: expected two .push_inline metadata items",
                    );
                    tracerAssert(
                        frame,
                        frame.stack.size() + 2 <= @TypeOf(frame.stack).stack_capacity,
                        "PUSH_PUSH_INLINE: stack overflow",
                    );
                },
                .PUSH_DUP2_INLINE => {
                    tracerAssert(frame, self.cursor[1] == .push_inline, "PUSH_DUP2_INLINE: expected .push_inline");
                    tracerAssert(frame, frame.stack.size() >= 1, "PUSH_DUP2_INLINE: stack underflow");
                    tracerAssert(
                        frame,
                        frame.stack.size() + 2 <= @TypeOf(frame.stack).stack_capacity,
                        "PUSH_DUP2_INLINE: stack overflow",
                    );
                },
                .PUSH_DUP1_INLINE => {
                    tracerAssert(frame, self.cursor[1] == .push_inline, "PUSH_DUP1_INLINE: expected .push_inline");
                    tracerAssert(
                        frame,
                        frame.stack.size() + 2 <= @TypeOf(frame.stack).stack_capacity,
                        "PUSH_DUP1_INLINE: stack overflow",
                    );
                },
                .CONST_FOLD3_INLINE => {
                    tracerAssert(
                        frame,
                        self.cursor[1] == .push_inline,
                        "CONST_FOLD3_INLINE: expected .push_inline metadata",
                    );
                    tracerAssert(
                        frame,
                        frame.stack.size() < @TypeOf(frame.stack).stack_capacity,
                        "CONST_FOLD3_INLINE: stack overflow",
                    );
                },
                .CONST_FOLD3_WIDE, .CONST_FOLD5_WIDE => {
                    inline for (1..5) |limb| {
                        tracerAssert(
                            frame,
                            self.cursor[limb] == .push_inline,
                            "CONST_FOLD_WIDE: expected .push_inline limb metadata",
                        );
                    }
                    tracerAssert(
                        frame,
                        frame.stack.size() < @TypeOf(frame.stack).stack_capacity,
                        "CONST_FOLD_WIDE: stack overflow",
                    );
                },

                // Synthetic memory load with inline metadata (no stack requirement)
                .PUSH_MLOAD_INLINE => {
                    tracerAssert(
                        frame,
                        self.cursor[1] == .push_inline,
                        "Invalid metadata for PUSH_MLOAD_INLINE: expected push_inline",
                    );
                    // PUSH_MLOAD doesn't require anything on stack - it pushes offset then loads
                },

                // Synthetic memory store with inline metadata (require 1 stack item for value)
                .PUSH_MSTORE_INLINE, .PUSH_MSTORE8_INLINE => {
                    tracerAssert(
                        frame,
                        self.cursor[1] == .push_inline,
                        "Invalid metadata for synthetic store opcode: expected push_inline",
                    );
                    tracerAssert(
                        frame,
                        frame.stack.size() >= 1,
                        "Stack underflow for synthetic store opcode: requires 1 item",
                    );
                },

                // Terminal: raises OutOfBounds, reads no metadata or stack.
                .PUSH_MEMORY_OUT_OF_BOUNDS => {},

                // Wide PUSH + op fusions: 2, 3 or 4 inline operand limbs follow the handler.
                .PUSH_ADD_LIMBS2,
                .PUSH_ADD_LIMBS3,
                .PUSH_ADD_LIMBS4,
                .PUSH_MUL_LIMBS2,
                .PUSH_MUL_LIMBS3,
                .PUSH_MUL_LIMBS4,
                .PUSH_DIV_LIMBS2,
                .PUSH_DIV_LIMBS3,
                .PUSH_DIV_LIMBS4,
                .PUSH_SUB_LIMBS2,
                .PUSH_SUB_LIMBS3,
                .PUSH_SUB_LIMBS4,
                .PUSH_AND_LIMBS2,
                .PUSH_AND_LIMBS3,
                .PUSH_AND_LIMBS4,
                .PUSH_OR_LIMBS2,
                .PUSH_OR_LIMBS3,
                .PUSH_OR_LIMBS4,
                .PUSH_XOR_LIMBS2,
                .PUSH_XOR_LIMBS3,
                .PUSH_XOR_LIMBS4,
                .PUSH_ADD_DUP1_LIMBS2,
                .PUSH_ADD_DUP1_LIMBS3,
                .PUSH_ADD_DUP1_LIMBS4,
                => {
                    const limbs = comptime opcode.toSynthetic().wideLimbCount().?;
                    inline for (1..@as(usize, limbs) + 1) |limb| {
                        tracerAssert(
                            frame,
                            self.cursor[limb] == .push_inline,
                            "Wide fusion: expected a .push_inline limb",
                        );
                    }
                    tracerAssert(frame, frame.stack.size() >= 1, "Wide fusion: stack underflow, requires 1 item");
                },

                // Three- and four-opcode jump fusions
                .ISZERO_JUMPI,
                .DUP1_ISZERO_JUMPI,
                .EQ_JUMPI,
                .LT_JUMPI,
                .GT_JUMPI,
                .NOT_EQ_JUMPI,
                .LT_ISZERO_JUMPI,
                .GT_ISZERO_JUMPI,
                => {
                    tracerAssert(frame, self.cursor[1] == .jump_static, "Fused JUMPI: expected .jump_static metadata");
                    tracerAssert(
                        frame,
                        self.cursor[2] == .jump_dest,
                        "Fused JUMPI: expected the target block's metadata",
                    );
                    tracerAssert(
                        frame,
                        self.cursor[3] == .jump_dest,
                        "Fused JUMPI: expected the fall-through block's metadata",
                    );
                    const needed: usize = if (opcode == .ISZERO_JUMPI or opcode == .DUP1_ISZERO_JUMPI) 1 else 2;
                    tracerAssert(frame, frame.stack.size() >= needed, "Fused JUMPI: stack underflow");
                },
                .COUNTDOWN_JUMPI, .DUPN_ISZERO_JUMPI, .DUP1_PUSH_EQ_JUMPI => {
                    tracerAssert(frame, self.cursor[1] == .push_inline, "Parameterized fused JUMPI: expected .push_inline");
                    tracerAssert(frame, self.cursor[2] == .jump_static, "Parameterized fused JUMPI: expected .jump_static");
                    tracerAssert(frame, self.cursor[3] == .jump_dest, "Parameterized fused JUMPI: expected target .jump_dest");
                    tracerAssert(frame, self.cursor[4] == .jump_dest, "Parameterized fused JUMPI: expected fallthrough .jump_dest");
                    const needed: usize = if (opcode == .COUNTDOWN_JUMPI or opcode == .DUP1_PUSH_EQ_JUMPI) 1 else @intCast(self.cursor[1].push_inline.value);
                    tracerAssert(frame, frame.stack.size() >= needed, "Parameterized fused JUMPI: stack underflow");
                },
                .PUSH_ADD_DUP1_INLINE => {
                    tracerAssert(
                        frame,
                        self.cursor[1] == .push_inline,
                        "PUSH_ADD_DUP1_INLINE: expected .push_inline metadata",
                    );
                    tracerAssert(frame, frame.stack.size() >= 1, "Dispatch validation failed"); // Requires 1 for ADD
                    tracerAssert(
                        frame,
                        frame.stack.size() < @TypeOf(frame.stack).stack_capacity,
                        "Dispatch validation failed",
                    ); // DUP1 needs space
                },
                .BLOCK_BEGIN => {
                    tracerAssert(frame, self.cursor[1] == .jump_dest, "BLOCK_BEGIN: expected .jump_dest metadata");
                },
                // Terminal: raises InvalidJump, reads no metadata or stack.
                .INVALID_JUMP_TARGET => {},

                // Opcodes that don't require special validation
                .STOP, .INVALID, .AUTH, .AUTHCALL => {},
            }
        }

        fn GetOpDataReturnType(comptime opcode: UnifiedOpcode) type {
            return dispatch_opcode_data.GetOpDataReturnType(opcode, OpcodeHandler, Self, Item);
        }

        pub inline fn getOpData(self: Self, comptime opcode: UnifiedOpcode) GetOpDataReturnType(opcode) {
            return dispatch_opcode_data.getOpData(opcode, Self, Item, self.cursor);
        }

        pub fn calculateFirstBlockGas(bytecode: anytype) u64 {
            const info = calculateFirstBlockInfo(bytecode);
            return info.gas;
        }

        /// Calculate gas and stack requirements for the first basic block
        /// Returns metadata suitable for FirstBlockMetadata
        pub fn calculateFirstBlockInfo(bytecode: anytype) FirstBlockMetadata {
            // Metadata must describe the original instruction stream, so scan raw
            // bytecode rather than the (possibly fused) iterator output.
            const iter = bytecode.createIterator();
            const info = @TypeOf(iter).calculateBlockInfo(iter.bytecode, 0, 0);
            return .{ .gas = info.gas, .min_stack = info.min_stack, .max_stack = info.max_stack };
        }

        /// Opcode of the last instruction in the raw bytecode range [start_pc, end_pc).
        /// A schedule item (plain or fused) covers exactly such a range. A fused item must
        /// never contain a block-ending instruction before its last one: the block after it
        /// would never be charged, so that is rejected as a schedule-building error.
        fn lastOpcodeInRange(bytecode: anytype, start_pc: usize, end_pc: usize) error{FusionSpansBasicBlocks}!?u8 {
            invariant.assert(start_pc <= end_pc, "Dispatch.lastOpcodeInRange: start_pc exceeds end_pc");
            var pc = start_pc;
            var last: ?u8 = null;
            while (pc < end_pc and pc < bytecode.len()) {
                const opcode = bytecode.get_unsafe(@intCast(pc));
                if (last) |previous| {
                    if (@TypeOf(bytecode.*).Iterator.endsBlockWithFallthrough(previous)) return error.FusionSpansBasicBlocks;
                }
                last = opcode;
                pc += if (opcode >= 0x60 and opcode <= 0x7F) @as(usize, opcode - 0x5F) + 1 else 1;
            }
            return last;
        }

        /// True when the schedule holds a BLOCK_BEGIN after the item that covers the raw
        /// bytecode range [instr_pc, next_pc): the item's last instruction ends its basic
        /// block by falling through, more code follows, and that code does not start with
        /// a JUMPDEST (which charges its own block).
        pub fn blockBeginFollows(
            bytecode: anytype,
            instr_pc: usize,
            next_pc: usize,
        ) error{FusionSpansBasicBlocks}!bool {
            const last_opcode = try lastOpcodeInRange(bytecode, instr_pc, next_pc) orelse return false;
            return @TypeOf(bytecode.*).Iterator.endsBlockWithFallthrough(last_opcode) and
                next_pc < bytecode.len() and
                bytecode.get_unsafe(@intCast(next_pc)) != @backingInt(Opcode.JUMPDEST);
        }

        /// A static jump whose target is resolved once the whole schedule exists.
        pub const UnresolvedJump = struct {
            /// Index of the jump's `jump_static` item. The target block's
            /// `jump_dest` metadata is the item after it.
            schedule_index: usize,
            /// PC of the jump destination; null when the pushed value exceeds PcType.
            target_pc: ?FrameType.PcType,
        };

        /// A JUMPDEST found while building: its PC and its handler's schedule index.
        const JumpDestEntry = struct {
            pc: FrameType.PcType,
            schedule_index: usize,
        };

        /// How the item for one iterator step ends its basic block.
        const BlockEnd = enum {
            /// The block continues, or ends without falling through.
            none,
            /// A gas-observing instruction or a dynamic JUMPI: the next block is
            /// entered by falling through and gets a BLOCK_BEGIN.
            fallthrough,
            /// A static JUMPI or a fused compare/ISZERO + JUMPI: the handler enters the fall-through
            /// block itself, from metadata stored with the jump.
            folded,
        };

        /// How the schedule item built from `op_data` ends its block. The item's last
        /// bytecode instruction decides, and the iterator already knows it, so the
        /// code is not scanned again (`blockBeginFollows` does that scan for
        /// consumers that have only PCs). No fused item holds a block-ending
        /// instruction before its last one: every fusion is PUSH, ISZERO, EQ, LT, GT
        /// or ADD followed by one final instruction.
        fn blockEndOf(comptime Iterator: type, op_data: anytype) BlockEnd {
            return switch (op_data) {
                .regular => |data| if (Iterator.endsBlockWithFallthrough(data.opcode)) .fallthrough else .none,
                .jumpi => .fallthrough,
                .push_jumpi_fusion, .iszero_jumpi, .compare_jumpi, .countdown_jumpi, .dup_iszero_jumpi, .dup1_push_eq_jumpi => .folded,
                else => .none,
            };
        }

        const zero_block: Metadata.JumpDestMetadata = .{};

        pub fn init(
            allocator: std.mem.Allocator,
            bytecode: anytype,
            opcode_handlers: *const [256]OpcodeHandler,
            tracer: anytype,
        ) !DispatchSchedule {
            const log = @import("../log.zig");
            log.debug("Dispatch.init: Starting bytecode analysis", .{});

            if (tracer) |t| t.onScheduleBuildStart(bytecode.len());

            const ScheduleList = ArrayList(Self.Item, null);
            var schedule_items = ScheduleList.empty;
            errdefer schedule_items.deinit(allocator);

            var jumpdest_entries = ArrayList(JumpDestEntry, null).empty;
            defer jumpdest_entries.deinit(allocator);

            var unresolved_jumps = ArrayList(UnresolvedJump, null).empty;
            defer unresolved_jumps.deinit(allocator);

            // Bytecode validation counted the instructions and JUMPDESTs, so the lists
            // start at their final size instead of growing from nothing. Most
            // instructions take one or two items; the lists still grow when needed.
            const BytecodeType = switch (@typeInfo(@TypeOf(bytecode))) {
                .pointer => |pointer| pointer.child,
                else => @TypeOf(bytecode),
            };
            if (comptime @hasField(BytecodeType, "opcode_count") and @hasField(BytecodeType, "jumpdest_count")) {
                const doubled = std.math.mul(usize, bytecode.opcode_count, 2) catch return error.OutOfMemory;
                const cap = std.math.add(usize, doubled, 8) catch return error.OutOfMemory;
                try schedule_items.ensureTotalCapacity(allocator, cap);
                try jumpdest_entries.ensureTotalCapacityPrecise(allocator, bytecode.jumpdest_count);
            }

            var iter = bytecode.createIterator();
            const Iterator = @TypeOf(iter);

            const first_block_info = calculateFirstBlockInfo(bytecode);

            // Add first block metadata if there's any gas cost OR stack requirements
            const has_first_block = first_block_info.gas > 0 or first_block_info.min_stack > 0 or first_block_info.max_stack > 0;
            if (has_first_block) {
                try schedule_items.append(allocator, .{ .first_block_gas = first_block_info });
            }

            // Every iteration consumes at least one byte of code, so the loop ends after
            // at most `bytecode.len()` steps.
            while (true) {
                const instr_pc = iter.pc;
                const op_data = try iter.next() orelse break;

                switch (op_data) {
                    .regular => |data| {
                        try schedule_items.append(allocator, .{ .opcode_handler = opcode_handlers.*[data.opcode] });
                    },
                    .pc => |data| {
                        try schedule_items.append(
                            allocator,
                            .{ .opcode_handler = opcode_handlers.*[@backingInt(Opcode.PC)] },
                        );
                        try schedule_items.append(allocator, .{ .pc = .{ .value = data.value } });
                    },
                    .jump => {
                        try schedule_items.append(
                            allocator,
                            .{ .opcode_handler = opcode_handlers.*[@backingInt(Opcode.JUMP)] },
                        );
                    },
                    .jumpi => {
                        try schedule_items.append(
                            allocator,
                            .{ .opcode_handler = opcode_handlers.*[@backingInt(Opcode.JUMPI)] },
                        );
                    },
                    .push => |data| {
                        try processPushOpcode(&schedule_items, allocator, opcode_handlers, data);
                    },
                    .jumpdest => |data| {
                        // The iterator walks the code forward, so JUMPDESTs arrive in
                        // strictly increasing PC order and need no sorting.
                        if (jumpdest_entries.items.len > 0) {
                            const previous = jumpdest_entries.items[jumpdest_entries.items.len - 1].pc;
                            if (instr_pc <= previous) return error.JumpDestsNotMonotonic;
                        }
                        try jumpdest_entries.append(allocator, .{
                            .pc = @intCast(instr_pc),
                            .schedule_index = schedule_items.items.len,
                        });

                        try schedule_items.append(
                            allocator,
                            .{ .opcode_handler = opcode_handlers.*[@backingInt(Opcode.JUMPDEST)] },
                        );
                        try schedule_items.append(allocator, .{
                            .jump_dest = .init(data.gas_cost, data.min_stack, data.max_stack),
                        });
                    },
                    .stop => {
                        try schedule_items.append(
                            allocator,
                            .{ .opcode_handler = opcode_handlers.*[@backingInt(Opcode.STOP)] },
                        );
                    },
                    .invalid => {
                        const raw_op = iter.bytecode.get_unsafe(@intCast(instr_pc));
                        try schedule_items.append(
                            allocator,
                            .{ .opcode_handler = opcode_handlers.*[raw_op] },
                        );
                    },
                    else => try Self.emitFused(
                        &schedule_items,
                        &unresolved_jumps,
                        allocator,
                        op_data,
                        instr_pc,
                        tracer,
                    ),
                }

                // A non-taken JUMPI, or a gas-observing instruction (GAS, CALL*, CREATE*,
                // SSTORE), falls through into a new basic block that no JUMPDEST heads.
                // That block's static gas must be charged and its stack bounds validated,
                // exactly as a JUMPDEST would. A JUMPDEST that directly follows does this
                // itself, and code that ends here has no next block.
                const block_end = blockEndOf(Iterator, op_data);
                if (block_end == .none) continue;
                const next_pc: usize = iter.pc;
                const headless = next_pc < bytecode.len() and
                    iter.bytecode.get_unsafe(@intCast(next_pc)) != @backingInt(Opcode.JUMPDEST);
                const block: Metadata.JumpDestMetadata = if (headless) info: {
                    const block_info = Iterator.calculateBlockInfo(iter.bytecode, @intCast(next_pc), 0);
                    break :info .init(block_info.gas, block_info.min_stack, block_info.max_stack);
                } else zero_block;
                switch (block_end) {
                    .none => {},
                    // The static jump enters the fall-through block itself: its item ends
                    // with that block's metadata and no BLOCK_BEGIN is dispatched. When a
                    // JUMPDEST follows, or the code ends, the metadata charges nothing.
                    .folded => try schedule_items.append(allocator, .{ .jump_dest = block }),
                    .fallthrough => if (headless) {
                        const frame_handlers = @import("../frame/frame_handlers.zig");
                        const handler = frame_handlers.getSyntheticHandler(FrameType, .BLOCK_BEGIN);
                        try schedule_items.append(allocator, .{ .opcode_handler = handler });
                        try schedule_items.append(allocator, .{ .jump_dest = block });
                    },
                }
            }

            return finishSchedule(
                allocator,
                &schedule_items,
                jumpdest_entries.items,
                unresolved_jumps.items,
                has_first_block,
                opcode_handlers,
                tracer,
            );
        }

        /// Append the schedule items of one fused instruction. `op_data` is a fusion
        /// variant of the bytecode's `OpcodeData`; `instr_pc` is the PC of its first
        /// opcode. Both schedule builders emit fusions through here.
        fn emitFused(
            schedule_items: anytype,
            unresolved_jumps: *ArrayList(UnresolvedJump, null),
            allocator: std.mem.Allocator,
            op_data: anytype,
            instr_pc: usize,
            tracer: anytype,
        ) !void {
            switch (op_data) {
                .push_add_fusion => |data| {
                    if (tracer) |t| t.onFusionDetected(@intCast(instr_pc), "push_add", 2);
                    try Self.handleFusionOperation(schedule_items, allocator, data.value, .push_add);
                },
                .push_mul_fusion => |data| {
                    try Self.handleFusionOperation(schedule_items, allocator, data.value, .push_mul);
                },
                .push_sub_fusion => |data| {
                    try Self.handleFusionOperation(schedule_items, allocator, data.value, .push_sub);
                },
                .push_div_fusion => |data| {
                    try Self.handleFusionOperation(schedule_items, allocator, data.value, .push_div);
                },
                .push_and_fusion => |data| {
                    if (FrameType.config.fusion_profile.has(.AND_MASK160) and data.value == address_mask) {
                        try Self.appendSynthetic(schedule_items, allocator, .AND_MASK160);
                    } else {
                        try Self.handleFusionOperation(schedule_items, allocator, data.value, .push_and);
                    }
                },
                .push_or_fusion => |data| {
                    try Self.handleFusionOperation(schedule_items, allocator, data.value, .push_or);
                },
                .push_xor_fusion => |data| {
                    try Self.handleFusionOperation(schedule_items, allocator, data.value, .push_xor);
                },
                .push_shl_fusion => |data| {
                    try Self.handleShiftFusion(schedule_items, allocator, data.value, .PUSH_SHL_INLINE);
                },
                .push_shr_fusion => |data| {
                    try Self.handleShiftFusion(schedule_items, allocator, data.value, .PUSH_SHR_INLINE);
                },
                .push_sar_fusion => |data| {
                    try Self.handleShiftFusion(schedule_items, allocator, data.value, .PUSH_SAR_INLINE);
                },
                .push_jump_fusion => |data| {
                    if (tracer) |t| t.onFusionDetected(@intCast(instr_pc), "push_jump", 2);
                    try Self.handleStaticJumpFusion(
                        schedule_items,
                        unresolved_jumps,
                        allocator,
                        data.value,
                        .JUMP_TO_STATIC_LOCATION,
                        tracer,
                        @intCast(instr_pc),
                    );
                },
                .push_jumpi_fusion => |data| {
                    if (tracer) |t| t.onFusionDetected(@intCast(instr_pc), "push_jumpi", 3);
                    try Self.handleStaticJumpFusion(
                        schedule_items,
                        unresolved_jumps,
                        allocator,
                        data.value,
                        .JUMPI_TO_STATIC_LOCATION,
                        tracer,
                        @intCast(instr_pc),
                    );
                },
                .push_mload_fusion => |data| {
                    try Self.handleMemoryFusion(schedule_items, allocator, data.value, .push_mload);
                },
                .push_mstore_fusion => |data| {
                    try Self.handleMemoryFusion(schedule_items, allocator, data.value, .push_mstore);
                },
                .push_mstore8_fusion => |data| {
                    try Self.handleMemoryFusion(schedule_items, allocator, data.value, .push_mstore8);
                },
                .iszero_jumpi => |ij| {
                    // The target is a constant, so it resolves at build time exactly
                    // like PUSH+JUMPI.
                    try Self.handleStaticJumpFusion(
                        schedule_items,
                        unresolved_jumps,
                        allocator,
                        ij.target,
                        .ISZERO_JUMPI,
                        tracer,
                        @intCast(instr_pc),
                    );
                },
                .compare_jumpi => |cj| {
                    // Same build-time target resolution as ISZERO_JUMPI.
                    if (tracer) |t| t.onFusionDetected(@intCast(instr_pc), "compare_jumpi", if (cj.invert) 4 else 3);
                    const static_opcode: OpcodeSynthetic = switch (cj.compare) {
                        0x10 => if (cj.invert) .LT_ISZERO_JUMPI else .LT_JUMPI,
                        0x11 => if (cj.invert) .GT_ISZERO_JUMPI else .GT_JUMPI,
                        0x14 => if (cj.invert) .NOT_EQ_JUMPI else .EQ_JUMPI,
                        else => return error.UnknownCompareFusion,
                    };
                    try Self.handleStaticJumpFusion(
                        schedule_items,
                        unresolved_jumps,
                        allocator,
                        cj.target,
                        static_opcode,
                        tracer,
                        @intCast(instr_pc),
                    );
                },
                .countdown_jumpi => |cd| {
                    if (tracer) |t| t.onFusionDetected(@intCast(instr_pc), "countdown_jumpi", 6);
                    try Self.handleParamStaticJumpFusion(
                        schedule_items,
                        unresolved_jumps,
                        allocator,
                        cd.decrement,
                        cd.target,
                        .COUNTDOWN_JUMPI,
                        tracer,
                        @intCast(instr_pc),
                    );
                },
                .dup_iszero_jumpi => |dj| {
                    if (tracer) |t| t.onFusionDetected(@intCast(instr_pc), "dup_iszero_jumpi", 4);
                    if (dj.dup_n == 1) {
                        try Self.handleStaticJumpFusion(
                            schedule_items,
                            unresolved_jumps,
                            allocator,
                            dj.target,
                            .DUP1_ISZERO_JUMPI,
                            tracer,
                            @intCast(instr_pc),
                        );
                    } else {
                        try Self.handleParamStaticJumpFusion(
                            schedule_items,
                            unresolved_jumps,
                            allocator,
                            dj.dup_n,
                            dj.target,
                            .DUPN_ISZERO_JUMPI,
                            tracer,
                            @intCast(instr_pc),
                        );
                    }
                },
                .dup1_push_eq_jumpi => |dp| {
                    if (tracer) |t| t.onFusionDetected(@intCast(instr_pc), "dup1_push_eq_jumpi", 5);
                    try Self.handleParamStaticJumpFusion(
                        schedule_items,
                        unresolved_jumps,
                        allocator,
                        dp.value,
                        dp.target,
                        .DUP1_PUSH_EQ_JUMPI,
                        tracer,
                        @intCast(instr_pc),
                    );
                },
                .push_add_dup1 => |pad| {
                    if (tracer) |t| t.onFusionDetected(@intCast(instr_pc), "push_add_dup1", 3);
                    try Self.handleFusionOperation(schedule_items, allocator, pad.value, .push_add_dup1);
                },
                .push_swap1_sub => |ps| {
                    try Self.appendSynthetic(schedule_items, allocator, .PUSH_SWAP1_SUB_INLINE);
                    try schedule_items.append(allocator, .{ .push_inline = .{ .value = ps.value } });
                },
                .push_swap1_div => |ps| {
                    try Self.appendSynthetic(schedule_items, allocator, .PUSH_SWAP1_DIV_INLINE);
                    try schedule_items.append(allocator, .{ .push_inline = .{ .value = ps.value } });
                },
                .push_swap1_mod => |ps| {
                    try Self.appendSynthetic(schedule_items, allocator, .PUSH_SWAP1_MOD_INLINE);
                    try schedule_items.append(allocator, .{ .push_inline = .{ .value = ps.value } });
                },
                .swap1_pop => try Self.appendSynthetic(schedule_items, allocator, .SWAP1_POP),
                .swap2_pop => try Self.appendSynthetic(schedule_items, allocator, .SWAP2_POP),
                .swap2_swap1 => try Self.appendSynthetic(schedule_items, allocator, .SWAP2_SWAP1),
                .pop2 => try Self.appendSynthetic(schedule_items, allocator, .POP2),
                .pop3 => try Self.appendSynthetic(schedule_items, allocator, .POP3),
                .push_push_inline => |pp| {
                    try Self.appendSynthetic(schedule_items, allocator, .PUSH_PUSH_INLINE);
                    try schedule_items.append(allocator, .{ .push_inline = .{ .value = pp.first } });
                    try schedule_items.append(allocator, .{ .push_inline = .{ .value = pp.second } });
                },
                .push_dup2_inline => |pd| {
                    try Self.appendSynthetic(schedule_items, allocator, .PUSH_DUP2_INLINE);
                    try schedule_items.append(allocator, .{ .push_inline = .{ .value = pd.value } });
                },
                .push_dup1_inline => |pd| {
                    try Self.appendSynthetic(schedule_items, allocator, .PUSH_DUP1_INLINE);
                    try schedule_items.append(allocator, .{ .push_inline = .{ .value = pd.value } });
                },
                .const_fold3 => |cf| {
                    if (cf.value <= std.math.maxInt(u64)) {
                        try Self.appendSynthetic(schedule_items, allocator, .CONST_FOLD3_INLINE);
                        try schedule_items.append(allocator, .{ .push_inline = .{ .value = @intCast(cf.value) } });
                    } else {
                        try Self.appendSynthetic(schedule_items, allocator, .CONST_FOLD3_WIDE);
                        try appendLimbs(schedule_items, allocator, cf.value, 4);
                    }
                },
                .const_fold5 => |cf| {
                    try Self.appendSynthetic(schedule_items, allocator, .CONST_FOLD5_WIDE);
                    try appendLimbs(schedule_items, allocator, cf.value, 4);
                },
                .const_fold5_and_mask160 => try Self.appendSynthetic(schedule_items, allocator, .CONST_FOLD5_AND_MASK160),
                .dup_add => |da| {
                    try Self.appendSynthetic(schedule_items, allocator, .DUP_ADD);
                    try schedule_items.append(allocator, .{ .push_inline = .{ .value = da.dup_n } });
                },
                .dup_and => |da| {
                    try Self.appendSynthetic(schedule_items, allocator, .DUP_AND);
                    try schedule_items.append(allocator, .{ .push_inline = .{ .value = da.dup_n } });
                },
                .dup_add_repeat => |r| try Self.appendDupRepeat(schedule_items, allocator, .DUP_ADD_REPEAT, r.dup_n, r.count),
                .dup_mul_repeat => |r| try Self.appendDupRepeat(schedule_items, allocator, .DUP_MUL_REPEAT, r.dup_n, r.count),
                .dup_sub_repeat => |r| try Self.appendDupRepeat(schedule_items, allocator, .DUP_SUB_REPEAT, r.dup_n, r.count),
                .dup_and_repeat => |r| try Self.appendDupRepeat(schedule_items, allocator, .DUP_AND_REPEAT, r.dup_n, r.count),
                .dup_or_repeat => |r| try Self.appendDupRepeat(schedule_items, allocator, .DUP_OR_REPEAT, r.dup_n, r.count),
                .dup_xor_repeat => |r| try Self.appendDupRepeat(schedule_items, allocator, .DUP_XOR_REPEAT, r.dup_n, r.count),
                .dup_swap1_sub_repeat => |r| try Self.appendDupRepeat(schedule_items, allocator, .DUP_SWAP1_SUB_REPEAT, r.dup_n, r.count),
                .dup2_mstore => try Self.appendSynthetic(schedule_items, allocator, .DUP2_MSTORE),
                .add_mstore => try Self.appendSynthetic(schedule_items, allocator, .ADD_MSTORE),
                .iszero_iszero => try Self.appendSynthetic(schedule_items, allocator, .ISZERO_ISZERO),
                else => return error.NotAFusion,
            }
        }

        /// Upper bound on the schedule items the code can need beyond its handlers'
        /// usual one or two: first-block metadata, the implicit STOP, the invalid
        /// jump item and the two closing STOPs.
        const schedule_trailer_items = 8;

        /// Comptime 2-byte quick-reject lookup tables separating plain opcodes from
        /// special / fusion-starting opcodes in `initFromCode` and `emitBlock`.
        const QuickPlainTables = struct {
            /// Per-opcode quick-reject mask:
            /// - `0x00`: unconditionally plain (never fuses, never special/block-ending).
            /// - `0xFF`: always needs slow path (`PUSH`, `JUMPDEST`, `PC`, `JUMP`, `JUMPI`, block-ending/invalid).
            /// - `0x01..0xFE`: non-special fusion starter; takes the plain fast path whenever
            ///   `pc + 1 >= code.len` or `(first_need[op] & second_mask[code[pc + 1]]) == 0`.
            first_need: [256]u8,
            second_mask: [256]u8,
        };

        /// Comptime 2-byte quick-reject tables for `initFromCode` and `emitBlock`.
        /// Keeps ~92%+ of `DUP1..16`, `SWAP1/2`, `ADD`, `POP`, `EQ`, `LT`, `GT`, `ISZERO`
        /// inside the 4-instruction plain loop without calling `BytecodeType.fusionAt`.
        fn quickPlainTables(comptime BytecodeType: type) QuickPlainTables {
            const Iterator = BytecodeType.Iterator;
            const prof = BytecodeType.profile;
            var first_need: [256]u8 = @splat(0);
            var second_mask: [256]u8 = @splat(0);
            @setEvalBranchQuota(30_000);

            const bit_mstore: u8 = 0x01;
            const bit_pop: u8 = 0x02;
            const bit_add: u8 = 0x04;
            const bit_iszero: u8 = 0x08;
            const bit_push: u8 = 0x10;
            const bit_and: u8 = 0x20;
            const bit_swap1: u8 = 0x40;
            const bit_rep_arith: u8 = 0x80;

            second_mask[0x52] |= bit_mstore;
            second_mask[0x50] |= bit_pop;
            second_mask[0x01] |= bit_add;
            second_mask[0x02] |= bit_rep_arith;
            second_mask[0x03] |= bit_rep_arith;
            second_mask[0x15] |= bit_iszero;
            second_mask[0x16] |= bit_and;
            second_mask[0x17] |= bit_rep_arith;
            second_mask[0x18] |= bit_rep_arith;
            second_mask[0x90] |= bit_swap1;
            for (0..256) |b| {
                if (BytecodeType.fusablePushSize(@intCast(b)) != null) {
                    second_mask[b] |= bit_push;
                }
            }

            const dup_common: u8 =
                (if (prof.has(.DUP_ADD) or prof.has(.DUP_ADD_REPEAT)) bit_add else 0) |
                (if (prof.has(.DUP_AND) or prof.has(.DUP_AND_REPEAT)) bit_and else 0) |
                (if (prof.has(.DUP_MUL_REPEAT) or prof.has(.DUP_SUB_REPEAT) or
                    prof.has(.DUP_OR_REPEAT) or prof.has(.DUP_XOR_REPEAT)) bit_rep_arith else 0) |
                (if (prof.has(.DUP_SWAP1_SUB_REPEAT)) bit_swap1 else 0);

            for (0..256) |byte| {
                const op: u8 = @intCast(byte);
                const always_slow = Iterator.halts_as_invalid[op] or
                    Iterator.endsBlockWithFallthrough(op) or
                    Iterator.endsBlockWithoutFallthrough(op) or
                    Iterator.instructionLen(op) != 1 or
                    BytecodeType.fusablePushSize(op) != null or
                    op == 0x5B or op == 0x58;
                if (always_slow) {
                    first_need[op] = 0xFF;
                    continue;
                }
                if (!BytecodeType.canStartFusionOp(op)) {
                    first_need[op] = 0;
                    continue;
                }
                first_need[op] = switch (op) {
                    0x01 => bit_mstore,
                    0x50, 0x90 => bit_pop,
                    0x91 => (if (prof.has(.SWAP2_POP)) bit_pop else 0) |
                        (if (prof.has(.SWAP2_SWAP1)) bit_swap1 else 0),
                    0x80 => dup_common |
                        (if (prof.has(.DUP1_ISZERO_JUMPI)) bit_iszero else 0) |
                        (if (prof.has(.DUP1_PUSH_EQ_JUMPI)) bit_push else 0),
                    0x81 => dup_common |
                        (if (prof.has(.DUPN_ISZERO_JUMPI)) bit_iszero else 0) |
                        (if (prof.has(.DUP2_MSTORE)) bit_mstore else 0),
                    0x82...0x8F => dup_common |
                        (if (prof.has(.DUPN_ISZERO_JUMPI)) bit_iszero else 0),
                    0x10, 0x11, 0x14 => (if (BytecodeType.compareInvertEnabled(op)) bit_iszero else 0) |
                        (if (BytecodeType.branchEnabled(op)) bit_push else 0),
                    0x15 => (if (prof.has(.ISZERO_ISZERO)) bit_iszero else 0) |
                        (if (prof.has(.ISZERO_JUMPI)) bit_push else 0),
                    else => 0xFF,
                };
            }
            return .{ .first_need = first_need, .second_mask = second_mask };
        }

        /// Upper bound on the schedule items one instruction appends in the
        /// single pass: a PUSH32 or a fused PUSH + op with four limbs is five, a
        /// static jump with its fall-through metadata is four, and a PUSH of a
        /// jump target with the prefetch item before it (`emitBlock`) is three.
        const max_instruction_items = 8;

        inline fn fusedOriginalLength(fused: anytype, opcode: u8) usize {
            return switch (fused) {
                .iszero_jumpi => |data| data.original_length,
                .compare_jumpi => |data| data.original_length,
                .countdown_jumpi => |data| data.original_length,
                .dup_iszero_jumpi => |data| data.original_length,
                .dup1_push_eq_jumpi => |data| data.original_length,
                .push_add_dup1 => |data| data.original_length,
                .push_swap1_sub => |data| data.original_length,
                .push_swap1_div => |data| data.original_length,
                .push_swap1_mod => |data| data.original_length,
                .push_push_inline => |data| data.original_length,
                .push_dup2_inline => |data| data.original_length,
                .push_dup1_inline => |data| data.original_length,
                .const_fold3 => |data| data.original_length,
                .const_fold5 => |data| data.original_length,
                .const_fold5_and_mask160 => |data| data.original_length,
                .swap1_pop, .swap2_pop, .swap2_swap1, .pop2, .dup_add, .dup_and, .dup2_mstore, .add_mstore, .iszero_iszero => 2,
                .dup_add_repeat,
                .dup_mul_repeat,
                .dup_sub_repeat,
                .dup_and_repeat,
                .dup_or_repeat,
                .dup_xor_repeat,
                => |r| @as(usize, r.count) * 2,
                .dup_swap1_sub_repeat => |r| @as(usize, r.count) * 3,
                .pop3 => 3,
                // PUSH + op. PUSH0 has no immediate: `opcode - 0x5F` is then 0.
                else => @as(usize, opcode - 0x5F) + 2,
            };
        }

        /// Build the schedule of raw `code` in one forward pass.
        ///
        /// Produces the schedule and jump table `init` produces for
        /// `BytecodeType.init(code)`, item for item, without that validation pass or
        /// its per-byte bitmap:
        ///
        /// - Fusions are recognized from the code itself (`BytecodeType.fusionAt`).
        /// - A basic block's gas and stack bounds accumulate while its instructions
        ///   are emitted. When the block ends, the totals are written into the
        ///   metadata item that heads it (`BlockBuilder.close`); no block is scanned
        ///   a second time. Only the first block is scanned ahead, because whether
        ///   the schedule starts with its metadata must be known before item 0.
        ///
        /// `BytecodeType` is the `Bytecode` specialization of the EVM (fork, fusion
        /// setting, PC type). Builds with a tracer use `init`, which reports each
        /// analysis step to it.
        pub fn initFromCode(
            comptime BytecodeType: type,
            allocator: std.mem.Allocator,
            code: []const u8,
            opcode_handlers: *const [256]OpcodeHandler,
        ) !DispatchSchedule {
            const Iterator = BytecodeType.Iterator;
            if (!verified_ops.codeFitsPc(code.len, std.math.maxInt(BytecodeType.PcType))) return error.CodeTooLarge;

            const ScheduleList = ArrayList(Self.Item, null);
            var schedule_items = ScheduleList.empty;
            errdefer schedule_items.deinit(allocator);
            // Solidity output needs a little over one item per code byte. Denser
            // code grows the list; nothing depends on this estimate.
            const base_cap = std.math.add(usize, code.len, code.len / 2) catch return error.OutOfMemory;
            const cap = std.math.add(usize, base_cap, schedule_trailer_items) catch return error.OutOfMemory;
            try schedule_items.ensureTotalCapacityPrecise(allocator, cap);

            // Every JUMPDEST is a 0x5B byte, so the byte count bounds their number.
            var jumpdest_entries = ArrayList(JumpDestEntry, null).empty;
            defer jumpdest_entries.deinit(allocator);
            try jumpdest_entries.ensureTotalCapacityPrecise(allocator, std.mem.count(u8, code, &.{0x5B}));

            var unresolved_jumps = ArrayList(UnresolvedJump, null).empty;
            defer unresolved_jumps.deinit(allocator);

            const first = Iterator.blockInfoIn(code, 0, 0);
            const has_first_block = first.gas > 0 or first.min_stack > 0 or first.max_stack > 0;
            if (has_first_block) {
                schedule_items.appendAssumeCapacity(.{ .first_block_gas = .{
                    .gas = first.gas,
                    .min_stack = first.min_stack,
                    .max_stack = first.max_stack,
                } });
            }

            const quick = comptime quickPlainTables(BytecodeType);

            // The first block is open from PC 0 and its metadata is already final.
            var block = BlockBuilder(Iterator){ .open = true, .header = null };
            const frame_handlers = @import("../frame/frame_handlers.zig");

            // Every iteration consumes at least one byte of code.
            var pc: usize = 0;
            while (pc < code.len) {
                // One reservation covers everything an instruction appends, so
                // the appends below never grow the list.
                try schedule_items.ensureUnusedCapacity(allocator, max_instruction_items);
                const instr_pc = pc;
                const opcode = code[pc];
                const need = quick.first_need[opcode];
                if (need == 0 or (need != 0xFF and (pc + 1 >= code.len or (need & quick.second_mask[code[pc + 1]]) == 0))) {
                    schedule_items.appendAssumeCapacity(.{ .opcode_handler = opcode_handlers.*[opcode] });
                    if (block.open) Iterator.accumulate(&block.acc, opcode);
                    pc += 1;
                    continue;
                }
                var block_end: BlockEnd = .none;

                if (BytecodeType.fusionAt(code, pc)) |fused| {
                    try Self.emitFused(&schedule_items, &unresolved_jumps, allocator, fused, instr_pc, null);
                    pc += fusedOriginalLength(fused, opcode);
                    block_end = blockEndOf(Iterator, fused);
                    // A fusion holds neither a JUMPDEST nor an undefined opcode, and
                    // only its last instruction can end the block.
                    if (block.open) accumulateFusedBlock(Iterator, &block, schedule_items.items, code, instr_pc, pc, fused);
                } else {
                    switch (opcode) {
                        0x60...0x7F => { // PUSH1-PUSH32
                            const push_size = opcode - 0x5F;
                            try schedule_items.append(allocator, .{ .opcode_handler = opcode_handlers.*[opcode] });
                            try appendLimbs(
                                &schedule_items,
                                allocator,
                                BytecodeType.pushValueIn(code, pc, push_size),
                                pushLimbCount(push_size),
                            );
                            pc = @min(pc + 1 + push_size, code.len);
                        },
                        0x5B => { // JUMPDEST
                            // The pass walks forward, so JUMPDESTs arrive in increasing PC order.
                            jumpdest_entries.appendAssumeCapacity(.{
                                .pc = @intCast(pc),
                                .schedule_index = schedule_items.items.len,
                            });
                            try schedule_items.append(allocator, .{ .opcode_handler = opcode_handlers.*[opcode] });
                            try schedule_items.append(allocator, .{ .jump_dest = zero_block });
                            pc += 1;
                        },
                        0x58 => { // PC
                            try schedule_items.append(allocator, .{ .opcode_handler = opcode_handlers.*[opcode] });
                            try schedule_items.append(allocator, .{ .pc = .{ .value = @intCast(pc) } });
                            pc += 1;
                        },
                        else => {
                            try schedule_items.append(allocator, .{ .opcode_handler = opcode_handlers.*[opcode] });
                            pc += 1;
                            if (Iterator.endsBlockWithFallthrough(opcode)) block_end = .fallthrough;
                        },
                    }
                    if (opcode == 0x5B) {
                        block.enterJumpdest(schedule_items.items, schedule_items.items.len - 1);
                    } else {
                        block.step(schedule_items.items, opcode);
                    }
                }

                // The instruction ends its block by falling through: the next block
                // has no JUMPDEST to charge it, unless one follows directly or the
                // code ends. Its metadata item is appended empty and filled in when
                // that block ends.
                if (block_end == .none) continue;
                const headless = pc < code.len and code[pc] != @backingInt(Opcode.JUMPDEST);
                switch (block_end) {
                    .none => {},
                    .folded => try schedule_items.append(allocator, .{ .jump_dest = zero_block }),
                    .fallthrough => if (headless) {
                        try schedule_items.append(
                            allocator,
                            .{ .opcode_handler = frame_handlers.getSyntheticHandler(FrameType, .BLOCK_BEGIN) },
                        );
                        try schedule_items.append(allocator, .{ .jump_dest = zero_block });
                    },
                }
                if (headless) block.begin(schedule_items.items.len - 1);
            }
            // Code that ends inside a block ends the block.
            block.close(schedule_items.items);

            return finishSchedule(
                allocator,
                &schedule_items,
                jumpdest_entries.items,
                unresolved_jumps.items,
                has_first_block,
                opcode_handlers,
                null,
            );
        }

        /// The handlers `emitBlock` gives a dynamic JUMP and JUMPI. A whole schedule
        /// resolves them through its jump table; a schedule built block by block
        /// supplies handlers that look the target block up instead.
        ///
        /// `prefetch_target[n - 1]` goes in an item of its own before a `PUSHn`
        /// (n <= 4) whose value is the PC of a JUMPDEST byte of the code and
        /// which no fusion consumed: most likely the return address of an
        /// internal call, which a dynamic JUMP looks up later. The handler has no
        /// effect on the frame and continues with the `PUSHn` in the next item,
        /// whose inline value it may read.
        pub const JumpHandlers = struct {
            jump: OpcodeHandler,
            jumpi: OpcodeHandler,
            prefetch_target: [push_target_sizes]OpcodeHandler,
        };
        /// PUSH1 to PUSH4 can hold the PC of a jump target.
        pub const push_target_sizes = 4;

        /// How the block `emitBlock` appended ends.
        pub const BlockExit = union(enum) {
            /// Nothing follows the block's last item: STOP, RETURN, REVERT,
            /// SELFDESTRUCT, JUMP, an opcode that halts as invalid, or the end of
            /// the code (an implicit STOP, which `emitBlock` appended). Carries
            /// the bytecode PC immediately past the block's last instruction.
            closed: usize,
            /// Execution continues at `pc`, which starts another block: after a
            /// JUMPI that was not taken, after a gas-observing instruction, or at a
            /// JUMPDEST. `pc` may be the end of the code.
            fallthrough: struct {
                pc: usize,
                /// The block ends with a static conditional jump, whose last item
                /// is the metadata of the fall-through block (appended empty).
                folded: bool,
            },
        };

        /// Append the Tier 1 items of the one basic block that starts at `start_pc`
        /// of raw `code`, and nothing after it.
        ///
        /// The block is the unit `initFromCode` charges at once: it starts at
        /// `start_pc` and ends with its first block-ending instruction, before the
        /// next JUMPDEST, at an opcode that halts as invalid, or with the code.
        /// `start_pc` must start an instruction; a JUMPDEST there heads the block.
        ///
        /// The items are the ones `initFromCode` emits for the same instructions,
        /// fusions included, with two differences. The block always starts with a
        /// head, `[JUMPDEST or BLOCK_BEGIN handler][jump_dest metadata]`, so it can
        /// be entered on its own. And nothing outside the block is resolved: every
        /// static jump keeps its placeholder target and is listed in `jumps`
        /// (indexes into `items`), and the block's successor is reported, not
        /// emitted.
        pub fn emitBlock(
            comptime BytecodeType: type,
            allocator: std.mem.Allocator,
            items: *ArrayList(Item, null),
            jumps: *ArrayList(UnresolvedJump, null),
            code: []const u8,
            start_pc: usize,
            opcode_handlers: *const [256]OpcodeHandler,
            jump_handlers: JumpHandlers,
        ) !BlockExit {
            const Iterator = BytecodeType.Iterator;
            const frame_handlers = @import("../frame/frame_handlers.zig");
            if (start_pc >= code.len) return error.BlockStartOutOfRange;

            // Reserve generously up front so typical blocks never call the allocator inside the loop.
            try items.ensureUnusedCapacity(allocator, 64);
            var acc = verified_ops.BlockAccumulator{};
            var pc = start_pc;
            const header = items.items.len + 1;
            if (code[pc] == @backingInt(Opcode.JUMPDEST)) {
                items.appendAssumeCapacity(.{ .opcode_handler = opcode_handlers.*[code[pc]] });
                acc.gas = 1;
                pc += 1;
            } else {
                items.appendAssumeCapacity(.{ .opcode_handler = frame_handlers.getSyntheticHandler(FrameType, .BLOCK_BEGIN) });
            }
            items.appendAssumeCapacity(.{ .jump_dest = zero_block });

            // Every iteration consumes at least one byte of code or ends the block.
            const quick = comptime quickPlainTables(BytecodeType);
            const exit: BlockExit = exit: while (true) {
                if (items.capacity - items.items.len < max_instruction_items) {
                    @branchHint(.cold);
                    try items.ensureUnusedCapacity(allocator, 64);
                }
                if (pc >= code.len) {
                    // Code that runs off its end executes an implicit STOP.
                    items.appendAssumeCapacity(.{ .opcode_handler = opcode_handlers.*[@backingInt(Opcode.STOP)] });
                    break :exit .{ .closed = pc };
                }
                const opcode = code[pc];
                const need = quick.first_need[opcode];
                if (need == 0 or (need != 0xFF and (pc + 1 >= code.len or (need & quick.second_mask[code[pc + 1]]) == 0))) {
                    items.appendAssumeCapacity(.{ .opcode_handler = opcode_handlers.*[opcode] });
                    Iterator.accumulate(&acc, opcode);
                    pc += 1;
                    continue;
                }
                if (opcode == @backingInt(Opcode.JUMPDEST)) break :exit .{ .fallthrough = .{ .pc = pc, .folded = false } };

                if (BytecodeType.fusionAt(code, pc)) |fused| {
                    try Self.emitFused(items, jumps, allocator, fused, pc, null);
                    const end = pc + fusedOriginalLength(fused, opcode);
                    // A fusion holds neither a JUMPDEST nor an undefined opcode.
                    accumulateFusedAcc(Iterator, &acc, code, pc, end, fused);
                    pc = end;
                    switch (fused) {
                        .push_jump_fusion => break :exit .{ .closed = pc },
                        .push_jumpi_fusion, .iszero_jumpi, .compare_jumpi, .countdown_jumpi, .dup_iszero_jumpi, .dup1_push_eq_jumpi => {
                            try items.append(allocator, .{ .jump_dest = zero_block });
                            break :exit .{ .fallthrough = .{ .pc = pc, .folded = true } };
                        },
                        else => continue,
                    }
                }

                // An opcode that halts as invalid ends the block without joining it.
                if (Iterator.halts_as_invalid[opcode]) {
                    items.appendAssumeCapacity(.{ .opcode_handler = opcode_handlers.*[opcode] });
                    break :exit .{ .closed = pc + 1 };
                }
                Iterator.accumulate(&acc, opcode);
                switch (opcode) {
                    0x60...0x7F => { // PUSH1-PUSH32
                        const push_size = opcode - 0x5F;
                        const value = BytecodeType.pushValueIn(code, pc, push_size);
                        const pushes_target = push_size <= push_target_sizes and value < code.len and
                            code[@intCast(value)] == @backingInt(Opcode.JUMPDEST);
                        const handler = if (pushes_target)
                            jump_handlers.prefetch_target[push_size - 1]
                        else
                            opcode_handlers.*[opcode];
                        items.appendAssumeCapacity(.{ .opcode_handler = handler });
                        try appendLimbs(items, allocator, value, pushLimbCount(push_size));
                        pc = @min(pc + 1 + push_size, code.len);
                    },
                    0x58 => { // PC
                        items.appendAssumeCapacity(.{ .opcode_handler = opcode_handlers.*[opcode] });
                        items.appendAssumeCapacity(.{ .pc = .{ .value = @intCast(pc) } });
                        pc += 1;
                    },
                    0x56 => { // Dynamic JUMP: looks up target in BlockSchedule.buckets
                        items.appendAssumeCapacity(.{ .opcode_handler = jump_handlers.jump });
                        break :exit .{ .closed = pc + 1 };
                    },
                    0x57 => { // Dynamic JUMPI: falls through at cursor + 1 when cond == 0
                        items.appendAssumeCapacity(.{ .opcode_handler = jump_handlers.jumpi });
                        break :exit .{ .fallthrough = .{ .pc = pc + 1, .folded = false } };
                    },
                    else => {
                        items.appendAssumeCapacity(.{ .opcode_handler = opcode_handlers.*[opcode] });
                        pc += 1;
                        if (Iterator.endsBlockWithoutFallthrough(opcode)) break :exit .{ .closed = pc };
                        if (Iterator.endsBlockWithFallthrough(opcode)) break :exit .{ .fallthrough = .{ .pc = pc, .folded = false } };
                    },
                }
            };

            const info = Iterator.blockInfoOf(acc);
            items.items[header] = .{ .jump_dest = .init(info.gas, info.min_stack, info.max_stack) };
            return exit;
        }

        /// Running totals of the basic block the single pass is inside, and the
        /// schedule index of the metadata item that will receive them.
        fn BlockBuilder(comptime Iterator: type) type {
            return struct {
                /// False in code no block covers: after a block-ending instruction,
                /// up to the next JUMPDEST or fall-through block.
                open: bool,
                /// The open block's `jump_dest` item. Null for the first block, whose
                /// metadata is written before the pass starts.
                header: ?usize,
                acc: verified_ops.BlockAccumulator = .{},

                /// Start a block whose metadata is the item at `header`.
                fn begin(self: *@This(), header: usize) void {
                    self.* = .{ .open = true, .header = header };
                }

                /// Write the open block's totals into its metadata item.
                fn close(self: *@This(), items: []Item) void {
                    if (!self.open) return;
                    self.open = false;
                    const header = self.header orelse return;
                    invariant.assert(header < items.len, "Dispatch.BlockBuilder.close: header out of bounds");
                    const info = Iterator.blockInfoOf(self.acc);
                    items[header] = .{ .jump_dest = .init(info.gas, info.min_stack, info.max_stack) };
                }

                /// A JUMPDEST ends the block before it and heads its own, which
                /// includes the JUMPDEST's own gas. `header` is its metadata item.
                fn enterJumpdest(self: *@This(), items: []Item, header: usize) void {
                    invariant.assert(header < items.len, "Dispatch.BlockBuilder.enterJumpdest: bad header");
                    self.close(items);
                    self.begin(header);
                    self.acc.gas = 1;
                }

                /// Account one instruction that is not a JUMPDEST, exactly as
                /// `Iterator.blockInfoIn` walks a block: an opcode that halts as
                /// invalid ends the block without joining it, and a block-ending
                /// instruction is the last one its block charges.
                fn step(self: *@This(), items: []Item, opcode: u8) void {
                    if (!self.open) return;
                    if (Iterator.halts_as_invalid[opcode]) return self.close(items);
                    Iterator.accumulate(&self.acc, opcode);
                    if (Iterator.endsBlockWithFallthrough(opcode) or Iterator.endsBlockWithoutFallthrough(opcode)) self.close(items);
                }
            };
        }

        /// Close a schedule: the implicit STOP, the invalid-jump item, the two final
        /// STOPs, the jump table and static jump resolution. Takes ownership of
        /// `schedule_items`.
        fn finishSchedule(
            allocator: std.mem.Allocator,
            schedule_items: anytype,
            jumpdest_entries: []const JumpDestEntry,
            unresolved_jumps: []const UnresolvedJump,
            has_first_block: bool,
            opcode_handlers: *const [256]OpcodeHandler,
            tracer: anytype,
        ) !DispatchSchedule {
            // Code that runs off its end executes an implicit STOP.
            try schedule_items.append(allocator, .{ .opcode_handler = opcode_handlers.*[@backingInt(Opcode.STOP)] });

            // Static jumps whose target is not a JUMPDEST resolve to this item. Invalid
            // targets in unreachable code are legal bytecode, so the error is raised only
            // when such a jump is actually taken at runtime. The STOP above keeps
            // fall-through away from it; the two STOPs below keep the schedule invariant
            // that it ends with two STOP handlers.
            const invalid_jump_index = schedule_items.items.len;
            {
                const frame_handlers = @import("../frame/frame_handlers.zig");
                try schedule_items.append(
                    allocator,
                    .{ .opcode_handler = frame_handlers.getSyntheticHandler(FrameType, .INVALID_JUMP_TARGET) },
                );
            }

            try schedule_items.append(allocator, .{ .opcode_handler = opcode_handlers.*[@backingInt(Opcode.STOP)] });
            try schedule_items.append(allocator, .{ .opcode_handler = opcode_handlers.*[@backingInt(Opcode.STOP)] });

            const final_schedule = try schedule_items.toOwnedSlice(allocator);
            errdefer allocator.free(final_schedule);
            invariant.assert(final_schedule.len >= 4, "Dispatch.finishSchedule: missing 4-item trailer");
            invariant.assert(invalid_jump_index + 2 < final_schedule.len, "Dispatch.finishSchedule: bad invalid_jump");

            // The one record of the code's JUMPDESTs: dynamic jumps look targets up in
            // it at run time, and static jumps are resolved from it here.
            var jump_table = try JumpTable.create(allocator, jumpdest_entries.len, final_schedule.ptr);
            errdefer jump_table.deinit(allocator);
            for (jumpdest_entries) |entry| try jump_table.insert(entry.pc, entry.schedule_index);
            invariant.assert(jump_table.count() == jumpdest_entries.len, "Dispatch.finishSchedule: jump count");

            resolveStaticJumps(final_schedule, unresolved_jumps, jump_table, invalid_jump_index, tracer);

            if (tracer) |t| {
                t.onScheduleBuildComplete(final_schedule.len, 0); // No longer tracking u256 count
                t.onJumpTableCreated(jump_table.count());
            }

            return DispatchSchedule{
                .items = final_schedule,
                .has_first_block = has_first_block,
                .jump_table = jump_table,
                .allocator = allocator,
            };
        }

        /// The operand of `PUSH20 0xff..ff; AND`, the mask Solidity applies to addresses.
        pub const address_mask: u256 = (1 << 160) - 1;

        /// Append a repeated DUPn+OP handler and its packed `(dup_n, count)` inline word.
        fn appendDupRepeat(
            schedule_items: anytype,
            schedule_allocator: std.mem.Allocator,
            synthetic: OpcodeSynthetic,
            dup_n: u8,
            count: u32,
        ) !void {
            const repeat = @import("../instructions/handlers_repeat_synthetic.zig");
            try appendSynthetic(schedule_items, schedule_allocator, synthetic);
            try schedule_items.append(schedule_allocator, .{ .push_inline = .{ .value = repeat.packMeta(dup_n, count) } });
        }

        /// Accumulate static gas and stack bounds for a fused instruction into `acc`.
        /// Repeated net-0 DUP+OP runs accumulate in O(1), identical to stepping all `count` copies.
        inline fn accumulateFusedAcc(
            comptime Iterator: type,
            acc: *verified_ops.BlockAccumulator,
            code: []const u8,
            start_pc: usize,
            end_pc: usize,
            fused: anytype,
        ) void {
            switch (fused) {
                .dup_add_repeat,
                .dup_mul_repeat,
                .dup_sub_repeat,
                .dup_and_repeat,
                .dup_or_repeat,
                .dup_xor_repeat,
                => |r| {
                    const dup_op = code[start_pc];
                    const bin_op = code[start_pc + 1];
                    Iterator.accumulate(acc, dup_op);
                    Iterator.accumulate(acc, bin_op);
                    const pair_gas: u64 = @as(u64, Iterator.static_gas[dup_op]) + @as(u64, Iterator.static_gas[bin_op]);
                    acc.addGas(@as(u64, r.count - 1) *| pair_gas);
                },
                .dup_swap1_sub_repeat => |r| {
                    const dup_op = code[start_pc];
                    Iterator.accumulate(acc, dup_op);
                    Iterator.accumulate(acc, 0x90);
                    Iterator.accumulate(acc, 0x03);
                    const triple_gas: u64 = @as(u64, Iterator.static_gas[dup_op]) +
                        @as(u64, Iterator.static_gas[0x90]) + @as(u64, Iterator.static_gas[0x03]);
                    acc.addGas(@as(u64, r.count - 1) *| triple_gas);
                },
                else => {
                    var part = start_pc;
                    while (part < end_pc) : (part += Iterator.instructionLen(code[part])) {
                        Iterator.accumulate(acc, code[part]);
                    }
                },
            }
        }

        /// Same as `accumulateFusedAcc`, updating an open `BlockBuilder` in `initFromCode`.
        inline fn accumulateFusedBlock(
            comptime Iterator: type,
            block: *BlockBuilder(Iterator),
            items: []Item,
            code: []const u8,
            start_pc: usize,
            end_pc: usize,
            fused: anytype,
        ) void {
            switch (fused) {
                .dup_add_repeat,
                .dup_mul_repeat,
                .dup_sub_repeat,
                .dup_and_repeat,
                .dup_or_repeat,
                .dup_xor_repeat,
                .dup_swap1_sub_repeat,
                => accumulateFusedAcc(Iterator, &block.acc, code, start_pc, end_pc, fused),
                else => {
                    var part = start_pc;
                    while (part < end_pc) : (part += Iterator.instructionLen(code[part])) {
                        block.step(items, code[part]);
                    }
                },
            }
        }

        /// Append the handler of a synthetic opcode that carries no metadata.
        fn appendSynthetic(
            schedule_items: anytype,
            schedule_allocator: std.mem.Allocator,
            synthetic: OpcodeSynthetic,
        ) !void {
            const frame_handlers = @import("../frame/frame_handlers.zig");
            const handler = frame_handlers.getSyntheticHandler(FrameType, synthetic);
            try schedule_items.append(schedule_allocator, .{ .opcode_handler = handler });
        }

        /// Append a fused PUSH + op: its handler and the pushed operand as 1 to 4
        /// inline 64-bit limbs, least significant first. The limb count selects the
        /// handler, so every handler reads a fixed number of schedule items.
        fn handleFusionOperation(
            schedule_items: anytype,
            schedule_allocator: std.mem.Allocator,
            value: FrameType.WordType,
            fusion_type: ValueFusionType,
        ) !void {
            const limbs = operandLimbCount(value);
            try appendSynthetic(schedule_items, schedule_allocator, getSyntheticOpcode(fusion_type, limbs));
            try appendLimbs(schedule_items, schedule_allocator, value, limbs);
        }

        /// Append a fused `PUSH shift; SHL` or `PUSH shift; SHR`. The bytecode iterator
        /// only fuses PUSH0 and PUSH1, so the shift is below 256; anything else is a
        /// schedule-building error, never a wrong shift.
        fn handleShiftFusion(
            schedule_items: anytype,
            schedule_allocator: std.mem.Allocator,
            shift: u256,
            synthetic: OpcodeSynthetic,
        ) !void {
            if (shift > 255) return error.ShiftFusionOutOfRange;
            try appendSynthetic(schedule_items, schedule_allocator, synthetic);
            try schedule_items.append(schedule_allocator, .{ .push_inline = .{ .value = @intCast(shift) } });
        }

        /// Append a fused PUSH + MLOAD/MSTORE/MSTORE8. An offset that fits 64 bits is
        /// stored inline and bounds-checked by the handler at run time. A wider offset
        /// can never address memory: the unfused MLOAD, MSTORE and MSTORE8 all halt
        /// with OutOfBounds on it, so one handler without metadata does the same.
        fn handleMemoryFusion(
            schedule_items: anytype,
            schedule_allocator: std.mem.Allocator,
            value: FrameType.WordType,
            fusion_type: MemoryFusionType,
        ) !void {
            if (value > std.math.maxInt(u64)) {
                return appendSynthetic(schedule_items, schedule_allocator, .PUSH_MEMORY_OUT_OF_BOUNDS);
            }
            try appendSynthetic(schedule_items, schedule_allocator, switch (fusion_type) {
                .push_mload => .PUSH_MLOAD_INLINE,
                .push_mstore => .PUSH_MSTORE_INLINE,
                .push_mstore8 => .PUSH_MSTORE8_INLINE,
            });
            try schedule_items.append(schedule_allocator, .{ .push_inline = .{ .value = @intCast(value) } });
        }

        /// Append a static jump: its handler, the `jump_static` cursor and the target
        /// block's `jump_dest` metadata. Both metadata items are placeholders until
        /// `resolveStaticJumps` runs. The conditional forms get one more item, the
        /// fall-through block's metadata, which `init` appends.
        fn handleStaticJumpFusion(
            schedule_items: anytype,
            unresolved_jumps: *ArrayList(UnresolvedJump, null),
            allocator: std.mem.Allocator,
            value: FrameType.WordType,
            static_opcode: OpcodeSynthetic,
            tracer: anytype,
            jump_pc: u32,
        ) !void {
            // A target beyond PcType can never be a JUMPDEST. It still gets a static jump
            // item so JUMPI falls through on a zero condition; resolution points it at the
            // invalid-jump item.
            const dest_pc: ?FrameType.PcType = if (value > std.math.maxInt(FrameType.PcType)) blk: {
                if (tracer) |t| t.onInvalidStaticJump(jump_pc, @intCast(value & 0xFFFFFFFF));
                break :blk null;
            } else @intCast(value);

            const frame_handlers = @import("../frame/frame_handlers.zig");
            const static_handler = frame_handlers.getSyntheticHandler(FrameType, static_opcode);
            try schedule_items.append(allocator, .{ .opcode_handler = static_handler });

            const meta_index = schedule_items.items.len;
            const placeholder: *const anyopaque = @as(*const anyopaque, @ptrFromInt(1));
            try schedule_items.append(allocator, .{ .jump_static = .{ .dispatch = placeholder } });
            try schedule_items.append(allocator, .{ .jump_dest = zero_block });
            invariant.assert(meta_index + 2 == schedule_items.items.len, "Dispatch.handleStaticJumpFusion: bad len");
            try unresolved_jumps.append(allocator, .{ .schedule_index = meta_index, .target_pc = dest_pc });
        }

        /// Append a parameterized static conditional jump (`COUNTDOWN_JUMPI`, `DUPN_ISZERO_JUMPI`):
        /// `[handler, push_inline(param), jump_static, target_meta]` (+ fallthrough `jump_dest`).
        fn handleParamStaticJumpFusion(
            schedule_items: anytype,
            unresolved_jumps: *ArrayList(UnresolvedJump, null),
            allocator: std.mem.Allocator,
            param: u64,
            value: FrameType.WordType,
            static_opcode: OpcodeSynthetic,
            tracer: anytype,
            jump_pc: u32,
        ) !void {
            const dest_pc: ?FrameType.PcType = if (value > std.math.maxInt(FrameType.PcType)) blk: {
                if (tracer) |t| t.onInvalidStaticJump(jump_pc, @intCast(value & 0xFFFFFFFF));
                break :blk null;
            } else @intCast(value);

            const frame_handlers = @import("../frame/frame_handlers.zig");
            const static_handler = frame_handlers.getSyntheticHandler(FrameType, static_opcode);
            try schedule_items.append(allocator, .{ .opcode_handler = static_handler });
            try schedule_items.append(allocator, .{ .push_inline = .{ .value = param } });

            const meta_index = schedule_items.items.len;
            const placeholder: *const anyopaque = @as(*const anyopaque, @ptrFromInt(1));
            try schedule_items.append(allocator, .{ .jump_static = .{ .dispatch = placeholder } });
            try schedule_items.append(allocator, .{ .jump_dest = zero_block });
            try unresolved_jumps.append(allocator, .{ .schedule_index = meta_index, .target_pc = dest_pc });
        }

        /// Number of schedule items between a JUMPDEST's handler and the first
        /// instruction of its block: the handler and its `jump_dest` metadata.
        pub const jumpdest_items = 2;

        /// Point every static jump at its target.
        ///
        /// A jump to a JUMPDEST gets a copy of that JUMPDEST's block metadata and the
        /// cursor of the instruction after it. The jump handler charges and validates
        /// the block itself and continues there, so a taken static jump dispatches
        /// once, not twice. A jump to anything else gets the invalid-jump item and
        /// metadata that charges nothing.
        fn resolveStaticJumps(
            schedule: []Item,
            unresolved_jumps: []const UnresolvedJump,
            jump_table: JumpTable,
            invalid_jump_index: usize,
            tracer: anytype,
        ) void {
            for (unresolved_jumps) |unresolved| {
                invariant.assert(unresolved.schedule_index + 1 < schedule.len, "Dispatch.resolveStaticJumps: bad idx");
                const resolved: ?u32 = if (unresolved.target_pc) |target_pc| jump_table.findOffset(target_pc) else null;
                const jumpdest_index = resolved orelse {
                    @branchHint(.cold);
                    if (unresolved.target_pc) |target_pc| {
                        if (tracer) |t| t.onInvalidStaticJump(0, target_pc);
                    }
                    schedule[unresolved.schedule_index] = .{ .jump_static = .{
                        .dispatch = @as(*const anyopaque, @ptrCast(schedule.ptr + invalid_jump_index)),
                    } };
                    schedule[unresolved.schedule_index + 1] = .{ .jump_dest = zero_block };
                    continue;
                };
                invariant.assert(
                    @as(usize, jumpdest_index) + jumpdest_items < schedule.len,
                    "Dispatch.resolveStaticJumps: target out of bounds",
                );
                schedule[unresolved.schedule_index] = .{ .jump_static = .{
                    .dispatch = @as(*const anyopaque, @ptrCast(schedule.ptr + jumpdest_index + jumpdest_items)),
                } };
                schedule[unresolved.schedule_index + 1] = .{ .jump_dest = schedule[jumpdest_index + 1].jump_dest };
                if (tracer) |t| t.onStaticJumpResolved(0, unresolved.target_pc.?);
            }
        }

        const ValueFusionType = @import("../opcodes/fusion_profile.zig").Family;
        const getSyntheticOpcode = @import("../opcodes/fusion_profile.zig").variant;
        const MemoryFusionType = enum { push_mload, push_mstore, push_mstore8 };

        pub const DispatchSchedule = struct {
            items: []Item,
            /// True when `items[0]` is the first block's gas and stack metadata, false
            /// when the first item is already a handler (the first block charges nothing
            /// and has no stack requirements).
            has_first_block: bool,
            /// Every JUMPDEST in the code with the schedule index of its handler: the
            /// table dynamic jumps look their target up in. It is the only record of
            /// the JUMPDESTs the schedule keeps, and it points into `items`.
            jump_table: JumpTable,
            allocator: std.mem.Allocator,

            pub fn init(
                allocator: std.mem.Allocator,
                bytecode: anytype,
                opcode_handlers: *const [256]OpcodeHandler,
                tracer: anytype,
            ) !DispatchSchedule {
                return try Self.init(allocator, bytecode, opcode_handlers, tracer);
            }

            pub fn deinit(self: *DispatchSchedule) void {
                self.jump_table.deinit(self.allocator);
                self.allocator.free(self.items);
            }

            pub fn getDispatch(self: *const DispatchSchedule) Self {
                return Self{
                    .cursor = self.items.ptr,
                };
            }

            /// True when the schedule ends with the two STOP handlers every schedule
            /// must end with. Constant time; needs no item tags.
            pub fn endsWithStops(self: *const DispatchSchedule) bool {
                if (self.items.len < 2) return false;
                const stop_handler = FrameType.opcode_handlers[@backingInt(Opcode.STOP)];
                if (comptime item_tagged) {
                    if (self.items[self.items.len - 1] != .opcode_handler) return false;
                    if (self.items[self.items.len - 2] != .opcode_handler) return false;
                }
                return self.items[self.items.len - 1].opcode_handler == stop_handler and
                    self.items[self.items.len - 2].opcode_handler == stop_handler;
            }

            /// Validates the dispatch schedule structure for correctness.
            /// Ensures:
            /// 1. Schedule ends with two STOP handlers
            /// 2. `has_first_block` agrees with the first item
            /// 3. No orphaned metadata items (metadata without preceding handler)
            ///
            /// Checks 2 and 3 read item tags and walk the whole schedule, so they run
            /// only in builds that keep the tags (`item_tagged`). Untagged builds check
            /// the terminator alone.
            pub fn validate(self: *const DispatchSchedule) bool {
                if (!self.endsWithStops()) return false;
                if (comptime !item_tagged) return true;

                if ((self.items[0] == .first_block_gas) != self.has_first_block) return false;

                var idx: usize = if (self.has_first_block) 1 else 0;
                const end = self.items.len - 2; // The last two STOP handlers are already validated.
                while (idx < end) {
                    switch (self.items[idx]) {
                        .opcode_handler => {
                            idx += 1;
                            if (idx >= end) break;
                            // Skip the metadata that belongs to this handler: one item,
                            // or up to four inline limbs of a PUSH value.
                            switch (self.items[idx]) {
                                .jump_dest, .pc => idx += 1,
                                // A static jump: its target cursor, the target block's
                                // metadata and, for the conditional forms, the
                                // fall-through block's metadata.
                                .jump_static => {
                                    idx += 1;
                                    var blocks: usize = 0;
                                    while (idx < end and blocks < 2 and self.items[idx] == .jump_dest) : (blocks += 1) {
                                        idx += 1;
                                    }
                                    if (blocks == 0) return false;
                                },
                                .push_inline => {
                                    var limbs: usize = 0;
                                    while (idx < end and limbs < 4 and self.items[idx] == .push_inline) : (limbs += 1) {
                                        idx += 1;
                                    }
                                    // Parameterized static conditional jumps (`COUNTDOWN_JUMPI`,
                                    // `DUPN_ISZERO_JUMPI`): 1 inline param + jump_static + 2 jump_dest.
                                    if (limbs == 1 and idx < end and self.items[idx] == .jump_static) {
                                        idx += 1;
                                        var blocks: usize = 0;
                                        while (idx < end and blocks < 2 and self.items[idx] == .jump_dest) : (blocks += 1) {
                                            idx += 1;
                                        }
                                        if (blocks == 0) return false;
                                    }
                                },
                                .opcode_handler, .first_block_gas => {},
                            }
                        },
                        // Metadata without a preceding handler.
                        .jump_dest, .push_inline, .pc, .jump_static => return false,
                        // Only valid as the first item.
                        .first_block_gas => return false,
                    }
                }

                return true;
            }
        };

        pub fn pretty_print(allocator: std.mem.Allocator, schedule: []const Item, bytecode: anytype) ![]u8 {
            return dispatch_pretty_print.pretty_print(allocator, schedule, bytecode, FrameType, Item);
        }
    };
}

// Compatibility alias for existing code
pub const Dispatch = Preprocessor;

pub fn ScheduleElement(comptime FrameType: type) type {
    const DispatchType = Preprocessor(FrameType);
    return DispatchType.Item;
}

// ====== TESTS ======

const testing = std.testing;
const SinglePassHardfork = @import("../eips_and_hardforks/eips.zig").Hardfork;
/// The default fork, and one that leaves PUSH0, CLZ, CREATE2 and the shifts undefined
/// and has no init code limit (a wider PC type).
const single_pass_evms = .{
    @import("../evm.zig").Evm(.{}),
    @import("../evm.zig").Evm(.{ .eips = .{ .hardfork = SinglePassHardfork.BYZANTIUM } }),
};

/// Build `code` with the validating two-pass builder and with the single-pass
/// builder and require the same schedule, item for item, and the same jump table.
fn expectSameSchedule(comptime FrameType: type, comptime fusions_enabled: bool, code: []const u8) !void {
    const allocator = testing.allocator;
    const DispatchType = FrameType.Dispatch;
    const handlers = &FrameType.opcode_handlers;
    const BytecodeType = bytecode_mod.Bytecode(.{
        .max_bytecode_size = FrameType.config.max_bytecode_size,
        .max_initcode_size = FrameType.config.max_initcode_size,
        .fusions_enabled = fusions_enabled,
        .fusion_profile = FrameType.config.fusion_profile,
        .hardfork = FrameType.config.hardfork,
    });

    var bytecode = try BytecodeType.init(allocator, code);
    defer bytecode.deinit();
    var expected = try DispatchType.DispatchSchedule.init(allocator, &bytecode, handlers, null);
    defer expected.deinit();
    var actual = try DispatchType.initFromCode(BytecodeType, allocator, code, handlers);
    defer actual.deinit();

    try testing.expectEqual(expected.has_first_block, actual.has_first_block);
    try testing.expectEqual(expected.items.len, actual.items.len);
    try testing.expect(actual.validate());
    comptime if (!DispatchType.item_tagged) @compileError("this test compares item tags and needs a tagged build");
    for (expected.items, actual.items) |want, got| {
        try testing.expectEqual(std.meta.activeTag(want), std.meta.activeTag(got));
        switch (want) {
            .opcode_handler => |handler| try testing.expectEqual(handler, got.opcode_handler),
            .jump_dest => |meta| try testing.expectEqual(@as(u64, @bitCast(meta)), @as(u64, @bitCast(got.jump_dest))),
            .push_inline => |meta| try testing.expectEqual(meta.value, got.push_inline.value),
            .pc => |meta| try testing.expectEqual(meta.value, got.pc.value),
            .first_block_gas => |meta| try testing.expectEqual(
                @as(u64, @bitCast(meta)),
                @as(u64, @bitCast(got.first_block_gas)),
            ),
            // A static jump points into its own schedule: compare the item index.
            .jump_static => |meta| try testing.expectEqual(
                @intFromPtr(meta.dispatch) - @intFromPtr(expected.items.ptr),
                @intFromPtr(got.jump_static.dispatch) - @intFromPtr(actual.items.ptr),
            ),
        }
    }

    try testing.expectEqual(expected.jump_table.count(), actual.jump_table.count());
    var pc: usize = 0;
    while (pc <= code.len) : (pc += 1) {
        try testing.expectEqual(
            expected.jump_table.findOffset(@intCast(pc)),
            actual.jump_table.findOffset(@intCast(pc)),
        );
    }
}

fn expectSameScheduleEverywhere(code: []const u8) !void {
    inline for (single_pass_evms) |EvmType| {
        inline for (.{ true, false }) |fusions_enabled| {
            try expectSameSchedule(EvmType.Frame, fusions_enabled, code);
        }
    }
}

test "initFromCode: same schedule as the two-pass builder on block and fusion edge cases" {
    const cases = [_][]const u8{
        &.{},
        &.{0x00},
        &.{0x5B},
        &.{0xFE},
        &.{0x0C},
        &.{ 0x60, 0x01, 0x60, 0x02, 0x01, 0x00 },
        // Truncated PUSH at the end of the code, alone and after a JUMPDEST.
        &.{0x60},
        &.{ 0x5B, 0x7F, 0x01, 0x02 },
        &.{ 0x61, 0x5B },
        // PUSH data that looks like JUMPDEST and like a fusion.
        &.{ 0x62, 0x5B, 0x60, 0x01, 0x5B, 0x00 },
        // Static jumps: valid, invalid, out of PcType range, backward.
        &.{ 0x60, 0x03, 0x56, 0x5B, 0x00 },
        &.{ 0x60, 0x02, 0x56, 0x5B, 0x00 },
        &.{ 0x7F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x56 },
        &.{ 0x5B, 0x60, 0x01, 0x60, 0x00, 0x57, 0x00 },
        // Conditional jumps: dynamic, PUSH + JUMPI, ISZERO/EQ/LT/GT + PUSH + JUMPI,
        // followed by a JUMPDEST, by headless code, by an invalid opcode, by nothing.
        &.{ 0x57, 0x01, 0x00 },
        &.{ 0x57, 0x5B, 0x00 },
        &.{0x57},
        &.{ 0x60, 0x06, 0x57, 0x60, 0x01, 0x00, 0x5B, 0x00 },
        &.{ 0x60, 0x04, 0x57, 0x0C, 0x5B, 0x00 },
        &.{ 0x60, 0x03, 0x57 },
        &.{ 0x15, 0x60, 0x06, 0x57, 0x01, 0x00, 0x5B, 0x00 },
        &.{ 0x14, 0x60, 0x05, 0x57, 0x5B, 0x5B, 0x00 },
        &.{ 0x10, 0x5F, 0x57, 0x11, 0x61, 0x00, 0x00, 0x57 },
        // Gas-observing instructions end their block, also in unreachable code and
        // on forks where they are undefined (CREATE2, STATICCALL, DELEGATECALL).
        &.{ 0x5A, 0x5A, 0x5A },
        &.{ 0x00, 0x5A, 0x01, 0x55, 0x5B, 0x55 },
        &.{ 0xF5, 0x01, 0xFA, 0x02, 0xF4, 0x03, 0xF1, 0xF0, 0xF2 },
        // PUSH + op fusions, wide operands, PUSH0, shifts, the address mask, memory.
        &.{ 0x60, 0x01, 0x01, 0x60, 0x02, 0x02, 0x60, 0x03, 0x03, 0x60, 0x04, 0x04 },
        &.{ 0x60, 0x01, 0x01, 0x80, 0x5F, 0x01, 0x80, 0x5F, 0x1B, 0x60, 0x08, 0x1C, 0x61, 0x01, 0x00, 0x1B },
        &.{ 0x73, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x16 },
        &.{ 0x69, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 0x17, 0x71, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 0x18 },
        &.{ 0x60, 0x40, 0x51, 0x60, 0x40, 0x52, 0x60, 0x40, 0x53, 0x68, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0x51 },
        // PC, terminators mid-code, DUP and SWAP depth, a PUSH + ADD at the very end.
        &.{ 0x58, 0x58, 0x56, 0x58, 0x5B, 0x58 },
        &.{ 0x8F, 0x9F, 0x80, 0x90, 0xF3, 0x01, 0xFD, 0x01, 0xFF, 0x01, 0x5B, 0x01 },
        &.{ 0x60, 0x01, 0x01 },
        &.{ 0x60, 0x01 },
        // Repeated DUPn + arithmetic/bitwise runs: k=1, k=2, k=3, k=10 (past 16-byte SIMD chunk),
        // DUP1/DUP2/DUP16, JUMPDEST boundaries, trailing lone DUPn, and PUSH data mimicry.
        &.{ 0x81, 0x01, 0x00 },
        &.{ 0x81, 0x01, 0x81, 0x01, 0x00 },
        &.{ 0x80, 0x02, 0x80, 0x02, 0x80, 0x02, 0x00 },
        &.{ 0x8F, 0x03, 0x8F, 0x03, 0x5B, 0x8F, 0x03, 0x8F, 0x03, 0x8F },
        &.{ 0x81, 0x16, 0x81, 0x16, 0x81, 0x17, 0x81, 0x17, 0x81, 0x18, 0x81, 0x18, 0x00 },
        &.{ 0x82, 0x90, 0x03, 0x82, 0x90, 0x03, 0x82, 0x90, 0x03, 0x00 },
        &.{ 0x81, 0x01, 0x81, 0x01, 0x81, 0x01, 0x81, 0x01, 0x81, 0x01, 0x81, 0x01, 0x81, 0x01, 0x81, 0x01, 0x81, 0x01, 0x81, 0x01, 0x00 },
        &.{ 0x63, 0x81, 0x01, 0x81, 0x01, 0x81, 0x01, 0x81, 0x01, 0x5A, 0x81, 0x01, 0x81, 0x01, 0x00 },
    };
    for (cases) |code| try expectSameScheduleEverywhere(code);
}

test "initFromCode: same schedule as the two-pass builder on generated code" {
    // Bytes drawn so that blocks, jumps, PUSHes and fusions are all frequent.
    const common = [_]u8{
        0x00, 0x01, 0x02, 0x03, 0x04, 0x10, 0x11, 0x14, 0x15, 0x16, 0x17, 0x18, 0x1B, 0x1C,
        0x50, 0x51, 0x52, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x5A, 0x5B, 0x5B, 0x5B, 0x5F,
        0x60, 0x60, 0x60, 0x61, 0x62, 0x67, 0x68, 0x6F, 0x73, 0x7F, 0x80, 0x81, 0x90, 0x91,
        0xF1, 0xF3, 0xF5, 0xFA, 0xFD, 0xFE, 0xFF, 0x0C,
    };
    var prng = std.Random.DefaultPrng.init(0x51D6_1E9A);
    const random = prng.random();
    var code: [512]u8 = undefined;
    var round: usize = 0;
    while (round < 300) : (round += 1) {
        const len = random.uintLessThan(usize, code.len + 1);
        for (code[0..len]) |*byte| {
            byte.* = if (random.uintLessThan(u8, 8) == 0) random.int(u8) else common[random.uintLessThan(usize, common.len)];
        }
        try expectSameScheduleEverywhere(code[0..len]);
    }
}

test "selective fusion schedules preserve metadata and jump patching" {
    const profile = @import("../opcodes/fusion_profile.zig");
    const selected = comptime profile.FusionProfile{ .mask = profile.FusionMask.initMany(&.{
        .PUSH_ADD_INLINE, .PUSH_DIV_LIMBS2, .EQ_JUMPI, .PUSH_AND_LIMBS3,
    }) };
    const code = [_]u8{ 0x60, 1, 1, 0x80, 0x68, 1, 0, 0, 0, 0, 0, 0, 0, 0, 4, 0x14, 0x60, 19, 0x57, 0x5b, 0 };
    inline for (.{ profile.FusionProfile.legacy, profile.FusionProfile.off, selected }) |policy| {
        const Vm = @import("../evm.zig").Evm(.{ .fusion_profile = policy });
        try expectSameSchedule(Vm.Frame, true, &code);
    }
}
