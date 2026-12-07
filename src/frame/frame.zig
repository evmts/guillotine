//! EVM execution frame state (`Frame(config)`), dispatch-schedule runner, and host bridge.
//!
//! Holds the operand stack, linear memory, gas remaining, and dispatch schedule cursor.
const std = @import("std");
const builtin = @import("builtin");
const memory_mod = @import("../memory/memory.zig");
const stack_mod = @import("../stack/stack.zig");
const opcode_data = @import("../opcodes/opcode_data.zig");
const Opcode = opcode_data.Opcode;
const OpcodeSynthetic = @import("../opcodes/opcode_synthetic.zig").OpcodeSynthetic;
pub const FrameConfig = @import("frame_config.zig").FrameConfig;
const Database = @import("../storage/database.zig").Database;
const Account = @import("../storage/database.zig").Account;
const MemoryDatabase = @import("../storage/memory_database.zig").MemoryDatabase;
const BytecodeConfig = @import("../bytecode/bytecode_config.zig").BytecodeConfig;
const primitives = @import("voltaire");
const GasConstants = primitives.GasConstants;
const Address = primitives.Address.Address;
const to_u256 = primitives.Address.to_u256;
const from_u256 = primitives.Address.from_u256;
const frame_handlers = @import("frame_handlers.zig");
const SelfDestruct = @import("../storage/self_destruct.zig").SelfDestruct;
const call_params_mod = @import("call_params.zig");
const call_result_mod = @import("call_result.zig");
const dispatch_mod = @import("../preprocessor/dispatch.zig");
const handler_abi = @import("../preprocessor/handler_abi.zig");
const invariant = @import("../internal/invariant.zig");
const verified_ops = @import("../core/verified_ops.zig");

/// The core most important datastructure of the entire EVM
/// Holds the StackFrame state along with an `interpret` method for executing a stack frame
///
/// Parameters:
/// - _config: The FrameConfig containing settings like stack_size, WordType, etc.
/// - EvmType: The concrete EVM type that this Frame is associated with.
///            This is passed from Evm(config) to ensure getEvm() returns the correct type.
pub fn Frame(_config: FrameConfig, comptime EvmType: type) type {
    _config.validate();

    return struct {
        const Self = @This();

        /// The config passed into Frame(_config)
        pub const config = _config;

        /// The EVM type that this Frame is associated with
        pub const Evm = EvmType;

        pub const Error = error{
            StackOverflow,
            StackUnderflow,
            REVERT,
            BytecodeTooLarge,
            AllocationError,
            InvalidJump,
            InvalidOpcode,
            UndefinedOpcode,
            OutOfBounds,
            OutOfGas,
            GasOverflow,
            InvalidAmount,
            WriteProtection,
            /// A safety counter reached its limit. Returned instead of aborting.
            SafetyLimitExceeded,
            ReturnDataNotAvailable,
            // Success termination cases (not actually errors)
            // We treat every exit as errors in the low level interpreter while evm.zig catches them and
            // returns them as success
            // This is a perf optimization
            Stop,
            Return,
            SelfDestruct,
        };

        /// Opcode handlers are expected to recursively dispatch the next opcode if they themselves don't
        /// error or return
        /// Takes cursor pointer with jump table available through dispatch metadata when needed
        pub const OpcodeHandler = *const fn (
            frame: *Self,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode;

        /// The struct in charge of efficiently dispatching opcode handlers and providing them metadata
        pub const Dispatch = dispatch_mod.Preprocessor(Self);

        /// The "word" type used by the evm. Defaults to u256. "Word" is the type used by Stack and throughout the Evm
        /// If set to something else the EVM will update to that new word size. e.g. run kekkak128 instead of kekkak256
        /// Lowering the word size can improve perf and bundle size
        pub const WordType = config.WordType;
        /// Generic Uint type based on WordType for optimized arithmetic operations
        /// Automatically determines the bit width and limb count from WordType
        pub const UintN = blk: {
            const Uint = @import("voltaire").Uint;
            const bits = @bitSizeOf(WordType);
            const limbs = if (bits <= 64) 1 else (bits + 63) / 64;
            break :blk Uint(bits, limbs);
        };
        /// The type used to measure gas. Unsigned integer for perf reasons
        pub const GasType = config.GasType();
        /// True when this frame charges no gas: `config.disable_gas_checks` in a
        /// Debug build. Every charge of the interpreter (first block, block entry,
        /// dynamic gas, memory expansion) tests this one constant, so they all
        /// agree. In every other build mode the flag is ignored and gas is always
        /// charged: without charges gas no longer bounds execution, which no
        /// release artifact may allow.
        pub const gas_checks_disabled = config.disable_gas_checks and builtin.mode == .debug;
        /// The type used to index into bytecode or instructions. It is the bytecode
        /// analyzer's program counter type, sized for the larger of max_bytecode_size and
        /// max_initcode_size, so frame and analyzer always agree and initcode PCs never truncate.
        pub const PcType = (BytecodeConfig{
            .hardfork = config.hardfork,
            .max_bytecode_size = config.max_bytecode_size,
            .max_initcode_size = config.max_initcode_size,
        }).PcType();

        // Compile-time check: PcType must be at least u8 for dispatch cache optimization
        comptime {
            if (@bitSizeOf(PcType) < 8) @compileError("PcType must be at least u8 (8 bits). Current max_bytecode_size is too small.");
        }

        /// The struct in charge of managing Evm memory
        pub const Memory = memory_mod.Memory(.{
            .initial_capacity = config.memory_initial_capacity,
            .memory_limit = config.memory_limit,
            .owned = true,
            .vector_length = config.vector_length,
            // A frame is the only user of its memory buffer, pooled or not, so the
            // buffer's address and size live in the frame itself.
            .flat = true,
        });
        /// The struct in charge of managing Evm Word stack
        pub const Stack = stack_mod.Stack(.{
            .stack_size = config.stack_size,
            .WordType = config.WordType,
        });
        /// A fixed size array of opcode handlers indexed by opcode number
        /// Note: Tracer is now part of EVM struct, not config - always use non-traced handlers
        pub const opcode_handlers: [256]OpcodeHandler = frame_handlers.getOpcodeHandlers(Self, &.{});

        // Individual handler groups for testing and direct access
        pub const ArithmeticHandlers = @import("../instructions/handlers_arithmetic.zig").Handlers(Self);
        pub const BitwiseHandlers = @import("../instructions/handlers_bitwise.zig").Handlers(Self);
        pub const ComparisonHandlers = @import("../instructions/handlers_comparison.zig").Handlers(Self);
        pub const ContextHandlers = @import("../instructions/handlers_context.zig").Handlers(Self);
        pub const JumpHandlers = @import("../instructions/handlers_jump.zig").Handlers(Self);
        pub const KeccakHandlers = @import("../instructions/handlers_keccak.zig").Handlers(Self);
        pub const LogHandlers = @import("../instructions/handlers_log.zig").Handlers(Self);
        pub const MemoryHandlers = @import("../instructions/handlers_memory.zig").Handlers(Self);
        pub const StackHandlers = @import("../instructions/handlers_stack.zig").Handlers(Self);
        pub const StorageHandlers = @import("../instructions/handlers_storage.zig").Handlers(Self);
        pub const SystemHandlers = @import("../instructions/handlers_system.zig").Handlers(Self);

        // Synthetic handler groups for optimized opcode fusion
        pub const ArithmeticSyntheticHandlers = @import("../instructions/handlers_arithmetic_synthetic.zig").Handlers(Self);
        pub const BitwiseSyntheticHandlers = @import("../instructions/handlers_bitwise_synthetic.zig").Handlers(Self);
        pub const MemorySyntheticHandlers = @import("../instructions/handlers_memory_synthetic.zig").Handlers(Self);
        pub const JumpSyntheticHandlers = @import("../instructions/handlers_jump_synthetic.zig").Handlers(Self);

        // Fields are declared in the order of the base layout that every benchmark is
        // measured on. Zig lays out an auto struct by decreasing alignment and keeps the
        // declaration order among equal alignments, so on a 64-bit target with a u256
        // word, `value` comes first and `contract_address` and `caller` come last.
        // `hot_prefix_checked` pins the part of that layout that handlers depend on.

        /// The word stack. Handlers keep the live stack pointer in a register and
        /// read the buffer's bounds from here.
        stack: Stack,
        /// Gas left. Stale while handlers run: they keep the counter in a register
        /// and write it back before they call out or exit.
        gas_remaining: GasType,
        /// The owning EVM; see `getEvm`.
        evm_ptr: *anyopaque,
        /// The EVM's database, for storage opcodes; see `getDatabase`.
        database: *anyopaque,
        /// Call memory. Its first two words are the address and the size of the
        /// memory's bytes (`Memory.Flat`): MLOAD, MSTORE and MSTORE8 in bounds read
        /// nothing else.
        memory: Memory,
        /// The account whose storage and balance this frame works on.
        contract_address: Address,
        caller: Address,
        /// Only CALLVALUE reads it.
        value: WordType,
        /// For CALLDATALOAD, CALLDATASIZE and CALLDATACOPY.
        calldata_slice: []const u8,
        /// Raw bytecode, for CODESIZE and CODECOPY.
        code: []const u8 = &[_]u8{},
        /// The code's JUMPDEST table, for dynamic JUMP and JUMPI.
        jump_table: *const Dispatch.JumpTable,
        /// Where the frame entered the schedule.
        dispatch: Dispatch,
        // When enabled (by default only in Debug and Safe mode) we track how many instructions we executed and limit it
        instruction_counter: config.createLoopSafetyCounter(),
        // Output data for RETURN and REVERT operations
        output_data: []const u8 = &[_]u8{},
        /// The code's block schedule (`Evm.Baseline.Blocks`) while the frame runs
        /// blocks published one at a time; null on a whole schedule. Only the
        /// exits of published blocks read it.
        blocks: ?*anyopaque = null,

        /// The fields most handlers read, in declaration order, and the bytes from
        /// the frame's start that all of them must end within (two cache lines).
        pub const hot_fields = [_][]const u8{ "stack", "gas_remaining", "evm_ptr", "database", "memory" };
        pub const hot_prefix_bytes = 2 * 64;

        /// Pins the layout of the hot fields. Every bound is derived from the sizes
        /// and alignments of this configuration's field types, so the checks hold
        /// whatever the word type, gas type, stack size, pointer width or tracer
        /// configuration is:
        ///
        /// - every hot field ends within `hot_prefix_bytes` of the frame's start;
        /// - the address and size of the memory's bytes are the first two words of
        ///   `memory`, and `stack` is two pointers;
        /// - where pointers are 8 bytes, the hot fields are contiguous and in
        ///   declaration order (each starts where the previous one ends, rounded up
        ///   to its alignment).
        ///
        /// A 32-bit target may lay a 64-bit gas counter out before the pointers, so
        /// only the first two checks apply there.
        pub const hot_prefix_checked = checked: {
            for (hot_fields) |name| {
                const end = @offsetOf(Self, name) + @sizeOf(@FieldType(Self, name));
                if (end > hot_prefix_bytes) @compileError(std.fmt.comptimePrint(
                    "Frame hot field '{s}' ends at byte {d}, past the hot prefix of {d}",
                    .{ name, end, hot_prefix_bytes },
                ));
            }
            const Flat = @FieldType(Memory, "flat");
            if (!Memory.is_flat or @offsetOf(Memory, "flat") != 0 or @sizeOf(Flat) != 2 * @sizeOf(usize))
                @compileError("Frame memory must start with the address and size of its bytes");
            if (@sizeOf(Stack) != 2 * @sizeOf(usize)) @compileError("Frame stack must be two pointers");
            if (@offsetOf(Self, "contract_address") + @sizeOf(@FieldType(Self, "contract_address")) > 4 * 64)
                @compileError("Frame.contract_address should stay within the first four cache lines");
            if (@offsetOf(Self, "jump_table") + @sizeOf(@FieldType(Self, "jump_table")) > 5 * 64)
                @compileError("Frame.jump_table should stay within the first five cache lines");
            if (@sizeOf(usize) != 8) break :checked true;

            var expected: usize = @offsetOf(Self, hot_fields[0]);
            for (hot_fields) |name| {
                expected = std.mem.alignForward(usize, expected, @alignOf(@FieldType(Self, name)));
                if (@offsetOf(Self, name) != expected) @compileError(std.fmt.comptimePrint(
                    "Frame hot field '{s}' is at offset {d}, expected {d}",
                    .{ name, @offsetOf(Self, name), expected },
                ));
                expected += @sizeOf(@FieldType(Self, name));
            }
            break :checked true;
        };

        comptime {
            if (!hot_prefix_checked) @compileError("Frame hot prefix layout is not checked");
        }

        /// Initialize a new frame for EVM bytecode execution.
        ///
        /// Creates a frame with its own isolated stack and memory for executing
        /// contract code. The frame receives gas, caller context, call value,
        /// and input data.
        ///
        /// Parameters:
        ///   allocator: Memory allocator for stack and memory
        ///   gas_remaining: Gas available for this frame's execution
        ///   caller: Address of the account making the call
        ///   value: Amount of wei transferred with the call
        ///   calldata_input: Input data for the call (calldata)
        ///   evm_ptr: Opaque pointer to parent EVM instance
        ///
        /// Returns:
        ///   Initialized frame ready for interpret() call
        ///
        /// Errors:
        ///   AllocationError: Failed to allocate stack or memory
        ///   InvalidAmount: Gas value out of range
        pub fn init(
            allocator: std.mem.Allocator,
            gas_remaining: GasType,
            caller: Address,
            value: WordType,
            calldata_input: []const u8,
            evm_ptr: *anyopaque,
        ) Error!Self {
            var stack = Stack.init(allocator, null) catch return Error.AllocationError;
            errdefer stack.deinit(allocator);
            return initWithStack(stack, allocator, gas_remaining, caller, value, calldata_input, evm_ptr);
        }

        /// The words of one frame stack, sentinel included.
        pub const StackBuffer = *align(64) [Stack.buffer_len]WordType;

        /// `init` on a stack buffer the caller owns (the EVM's stack pool) and keeps
        /// alive until `deinitBorrowed` has returned. `allocator` backs the frame's
        /// memory when it does not come from the EVM's memory pool. No allocator is
        /// called for the stack.
        pub fn initBorrowed(
            stack_buffer: StackBuffer,
            allocator: std.mem.Allocator,
            gas_remaining: GasType,
            caller: Address,
            value: WordType,
            calldata_input: []const u8,
            evm_ptr: *anyopaque,
        ) Error!Self {
            const stack = Stack.initBorrowed(stack_buffer);
            return initWithStack(stack, allocator, gas_remaining, caller, value, calldata_input, evm_ptr);
        }

        /// The frame of `init` and `initBorrowed`, on a stack that is already set up.
        fn initWithStack(
            stack: Stack,
            allocator: std.mem.Allocator,
            gas_remaining: GasType,
            caller: Address,
            value: WordType,
            calldata_input: []const u8,
            evm_ptr: *anyopaque,
        ) Error!Self {
            // Resolve the database pointer immediately from the provided EVM pointer
            const evm = @as(*EvmType, @ptrCast(@alignCast(evm_ptr)));
            var memory = if (comptime pooled_memory)
                Memory.init_reserved(evm.frame_memory.acquire() catch return Error.AllocationError)
            else
                Memory.init(allocator) catch return Error.AllocationError;
            errdefer releaseMemory(evm, &memory, allocator);

            return Self{
                .stack = stack,
                .gas_remaining = std.math.cast(GasType, @max(gas_remaining, 0)) orelse return Error.InvalidAmount,
                .dispatch = Dispatch{ .cursor = undefined }, // Will be set during interpret
                .memory = memory,
                .evm_ptr = evm_ptr,
                .database = @as(*anyopaque, @ptrCast(evm.database)),
                .contract_address = Address.ZERO_ADDRESS,
                .jump_table = &Dispatch.JumpTable.empty, // Until `interpret` installs the code's table
                .caller = caller,
                .value = value,
                .calldata_slice = calldata_input,
                .code = &[_]u8{}, // Will be set during interpret
                .instruction_counter = config.createLoopSafetyCounter().init(config.loop_quota orelse 0),
                .output_data = &[_]u8{},
            };
        }

        /// Initialize `self` in place on a caller-owned stack buffer and inline memory
        /// backing. Starts on `inline_backing` with zero syscalls, zero heap allocs,
        /// and zero pool traffic while memory stays <= 4 KiB; exceeding 4 KiB acquires
        /// a reusable pooled reservation on demand.
        pub fn initBorrowedInPlace(
            self: *Self,
            stack_buffer: StackBuffer,
            inline_backing: *Memory.InlineBacking,
            gas_remaining: GasType,
            caller: Address,
            value: WordType,
            calldata_input: []const u8,
            evm_ptr: *anyopaque,
        ) Error!void {
            const evm = @as(*EvmType, @ptrCast(@alignCast(evm_ptr)));
            const gas_checked = std.math.cast(GasType, @max(gas_remaining, 0)) orelse return Error.InvalidAmount;
            self.stack = Stack.initBorrowed(stack_buffer);
            (&evm.tracer).assert(self.stack.size() == 0, "Frame.initBorrowedInPlace: borrowed stack not empty");
            self.gas_remaining = gas_checked;
            self.evm_ptr = evm_ptr;
            self.database = @as(*anyopaque, @ptrCast(evm.database));
            self.memory = if (comptime pooled_memory)
                Memory.init_inline_pooled(inline_backing, @ptrCast(&evm.frame_memory), &frame_pool_ops)
            else
                Memory.init_inline(inline_backing);
            self.contract_address = Address.ZERO_ADDRESS;
            self.caller = caller;
            self.value = value;
            self.calldata_slice = calldata_input;
            self.code = &[_]u8{};
            self.jump_table = &Dispatch.JumpTable.empty;
            self.dispatch = Dispatch{ .cursor = undefined };
            self.instruction_counter = config.createLoopSafetyCounter().init(config.loop_quota orelse 0);
            self.output_data = &[_]u8{};
            self.blocks = null;
        }

        /// True when frame memory comes from the EVM's buffer pool instead of `allocator`.
        const pooled_memory = @hasDecl(EvmType, "FrameMemory") and EvmType.FrameMemory.enabled;

        const frame_pool_ops: Memory.PoolOps = .{
            .acquire = acquirePooledMemory,
            .release = releasePooledMemory,
        };

        fn acquirePooledMemory(ctx: *anyopaque) memory_mod.MemoryError!*std.ArrayList(u8) {
            const pool: *EvmType.FrameMemory = @ptrCast(@alignCast(ctx));
            return pool.acquire() catch return memory_mod.MemoryError.OutOfMemory;
        }

        fn releasePooledMemory(ctx: *anyopaque, buffer: *std.ArrayList(u8)) void {
            const pool: *EvmType.FrameMemory = @ptrCast(@alignCast(ctx));
            const released = pool.release(buffer);
            invariant.assert(released, "Frame.releasePooledMemory: buffer not live in pool");
        }

        /// Give the frame's memory back: to the pool when it came from there, otherwise
        /// (a copied frame, or a target without the pool) to `allocator`.
        fn releaseMemory(evm: *EvmType, memory: *Memory, allocator: std.mem.Allocator) void {
            if (memory.inline_small) return;
            if (comptime pooled_memory) {
                // Only a pooled buffer is a reservation; a copied frame owns its own.
                if (memory.reserved) {
                    const released = evm.frame_memory.release(memory.buffer_ptr);
                    (&evm.tracer).assert(released, "Frame memory is not a live buffer of the pool");
                    return;
                }
            }
            memory.deinit(allocator);
        }

        /// Clean up all frame resources.
        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            (&self.getEvm().tracer).debug("Frame.deinit: Starting cleanup", .{});
            self.stack.deinit(allocator);
            releaseMemory(self.getEvm(), &self.memory, allocator);
            (&self.getEvm().tracer).debug("Frame.deinit: Cleanup complete", .{});
        }

        /// Clean up a frame made by `initBorrowed`: its memory goes back where it came
        /// from and its stack buffer stays with the caller.
        pub fn deinitBorrowed(self: *Self, allocator: std.mem.Allocator) void {
            releaseMemory(self.getEvm(), &self.memory, allocator);
        }

        /// Clean up a frame made by `initBorrowedInPlace`: adopts any upgraded
        /// reservation from `inline_backing` into the pool, or returns pooled memory.
        pub fn deinitBorrowedInPlace(
            self: *Self,
            inline_backing: *Memory.InlineBacking,
            allocator: std.mem.Allocator,
        ) void {
            if (self.memory.inline_small) return;
            const evm = self.getEvm();
            if (comptime pooled_memory) {
                if (self.memory.reserved and self.memory.buffer_ptr == &inline_backing.reservation.list) {
                    const touched = inline_backing.reservation.list.items.len;
                    evm.frame_memory.adopt(inline_backing.reservation, touched, evm.depth > 1);
                    inline_backing.reservation = .{ .list = .empty, .reserved = 0 };
                    return;
                }
            }
            releaseMemory(evm, &self.memory, allocator);
        }

        /// Execute bytecode using the preprocessed dispatch schedule.
        ///
        /// This is the main execution entry point for the frame. It uses the
        /// dispatch-based execution model (NOT a traditional interpreter):
        ///
        /// - Takes a preprocessed dispatch schedule (not raw bytecode)
        /// - Schedule contains metadata and function pointers
        /// - Uses tail-call optimization for performance
        /// - Validates gas and stack requirements per basic block
        ///
        /// CRITICAL: This is NOT a PC-based interpreter! The schedule cursor
        /// is an index into the dispatch schedule, not a bytecode PC.
        ///
        /// Parameters:
        ///   dispatch_schedule: Preprocessed execution schedule with metadata
        ///   jump_table: Precomputed jump destinations for JUMP/JUMPI
        ///   bytecode_raw: Original bytecode (for tracer/debugging only)
        ///
        /// Errors:
        ///   OutOfGas: Insufficient gas for basic block
        ///   StackUnderflow: Stack has fewer items than required
        ///   StackOverflow: Stack would exceed capacity
        ///   All other execution errors from handlers
        pub fn interpret(
            self: *Self,
            dispatch_schedule: *const Dispatch.DispatchSchedule,
            jump_table: *const Dispatch.JumpTable,
            bytecode_raw: []const u8,
        ) Error!void {
            @branchHint(.likely);
            const evm = self.getEvm();
            // Set the database pointer now that we have proper EVM context
            self.database = @as(*anyopaque, @ptrCast(evm.database));
            if (comptime handler_abi.hooksEnabled(Self)) {
                (&evm.tracer).onInterpret(self, bytecode_raw, @as(i64, @intCast(self.gas_remaining)));
                (&evm.tracer).onFrameBytecodeInit(bytecode_raw.len, true, null);
                (&evm.tracer).initPcTracker(bytecode_raw);
            }
            self.code = bytecode_raw;

            self.jump_table = jump_table;
            const schedule = dispatch_schedule.items;

            var start_index: usize = 0;

            // Every schedule ends with two STOP handlers, so running off the end of
            // the code stops the frame. The builder guarantees it; builds with
            // instruction hooks check it, and every other build compiles the check
            // and the loads it needs away.
            if (comptime handler_abi.hooksEnabled(Self)) {
                (&evm.tracer).assert(
                    dispatch_schedule.endsWithStops(),
                    "Frame.interpret: Bytecode stream does not end with 2 stop handlers",
                );
            }

            // The full structural walk is O(schedule length) and reads item tags, so it
            // runs only in Debug and ReleaseSafe builds, never per frame in ReleaseFast.
            if (comptime (builtin.mode == .debug or builtin.mode == .safe)) {
                (&self.getEvm().tracer).assert(
                    dispatch_schedule.validate(),
                    "Frame.interpret: Invalid dispatch schedule structure",
                );
            }

            // The schedule starts with first-block metadata unless the first block
            // charges no gas and has no stack requirements.
            if (dispatch_schedule.has_first_block) {
                const meta = schedule[0].first_block_gas;
                if (meta.gas > 0) {
                    try self.consumeGasChecked(@intCast(meta.gas));
                }

                // Validate stack requirements for the first block using verified single-compare guard
                const current_stack_size: u32 = @intCast(self.stack.size());
                const min_u16: u16 = if (meta.min_stack > 0) @intCast(meta.min_stack) else 0;
                const max_u16: u16 = if (meta.max_stack > 0) @intCast(meta.max_stack) else 0;
                switch (verified_ops.blockStackGuardFast(
                    current_stack_size,
                    min_u16,
                    max_u16,
                    @TypeOf(self.stack).stack_capacity,
                )) {
                    .ok => {},
                    .underflow => {
                        (&self.getEvm().tracer).debug(
                            "First block: Stack underflow - required min={}, current={}",
                            .{ meta.min_stack, current_stack_size },
                        );
                        return Error.StackUnderflow;
                    },
                    .overflow => {
                        (&self.getEvm().tracer).debug(
                            "First block: Stack overflow - current={}, max_change={}, capacity={}",
                            .{ current_stack_size, meta.max_stack, @TypeOf(self.stack).stack_capacity },
                        );
                        return Error.StackOverflow;
                    },
                }

                start_index = 1;
            }

            self.dispatch = Dispatch{
                .cursor = schedule.ptr + start_index,
            };

            // The handler chain keeps the stack pointer and gas in registers and writes
            // them back to the frame before it exits. Every exit, including STOP and
            // RETURN, is reported to the EVM as an error value.
            const status = handler_abi.errorFromExit(Error, handler_abi.enter(Self, self, self.dispatch.cursor));
            if (comptime handler_abi.hooksEnabled(Self)) (&evm.tracer).onInterpretExit(self, status);
            return status;
        }

        /// Create a deep copy of the frame.
        /// This is used by DebugPlan to create a sidecar frame for validation.
        pub fn copy(self: *const Self, allocator: std.mem.Allocator) Error!Self {
            (&self.getEvm().tracer).debug(
                "Frame.copy: Creating deep copy, stack_size={}, memory_size={}",
                .{ self.stack.get_slice().len, self.memory.size() },
            );
            var new_stack = Stack.init(
                allocator,
                @as(?*anyopaque, @ptrCast(&self.getEvm().tracer)),
            ) catch return Error.AllocationError;
            errdefer new_stack.deinit(allocator);
            const src_stack_slice = self.stack.get_slice();
            if (src_stack_slice.len > 0) {
                var i: usize = src_stack_slice.len;
                while (i > 0) {
                    i -= 1;
                    try new_stack.push(src_stack_slice[i]);
                }
            }

            var new_memory = Memory.init(allocator) catch return Error.AllocationError;
            errdefer new_memory.deinit(allocator);
            const mem_size = self.memory.size();
            if (mem_size > 0) {
                const bytes = self.memory.get_slice(0, @intCast(mem_size)) catch return Error.OutOfBounds;
                new_memory.set_data(allocator, 0, bytes) catch return Error.AllocationError;
            }

            (&self.getEvm().tracer).debug("Frame.copy: Deep copy complete", .{});
            return Self{
                .stack = new_stack,
                .gas_remaining = self.gas_remaining,
                .dispatch = self.dispatch,
                .memory = new_memory,
                .evm_ptr = self.evm_ptr,
                .database = self.database,
                .contract_address = self.contract_address,
                .jump_table = self.jump_table,
                .caller = self.caller,
                .value = self.value,
                .calldata_slice = self.calldata_slice,
                .code = self.code,
                .instruction_counter = self.instruction_counter,
                .output_data = self.output_data,
            };
        }

        /// Consume gas with bounds checking and safe casting
        /// Returns GasOverflow if amount doesn't fit in GasType (extremely rare)
        /// Returns OutOfGas if insufficient gas remaining
        pub fn consumeGasChecked(self: *Self, amount: u32) Error!void {
            if (comptime gas_checks_disabled) return;

            if (!self.chargeDynamicGas(amount)) {
                (&self.getEvm().tracer).debug(
                    "Frame.consumeGasChecked: Out of gas, required={}, remaining={}",
                    .{ amount, self.gas_remaining },
                );
                return Error.OutOfGas;
            }
        }

        /// Charge `cost` of dynamic gas. Returns false, and charges nothing, when the
        /// frame cannot pay. Every dynamic charge of the opcode handlers goes through
        /// here: `verified_ops.chargeGasChecked` compares in `u64` before it narrows
        /// `cost`, so a cost wider than `GasType` (a saturated memory expansion, or
        /// 2^31 against an `i32` frame) is an out-of-gas halt and never a trap or a wrap.
        /// With `gas_checks_disabled` nothing is charged and the charge never fails,
        /// the same as `consumeGasChecked` and block entry.
        pub inline fn chargeDynamicGas(self: *Self, cost: u64) bool {
            if (comptime gas_checks_disabled) return true;
            self.gas_remaining = verified_ops.chargeGasChecked(GasType, self.gas_remaining, cost) orelse return false;
            return true;
        }

        /// The halt a failed frame-memory operation ends the frame with. Running out
        /// of host memory is `AllocationError`: `Evm.execute_frame` reports it as a
        /// host failure, which aborts the transaction instead of deciding its outcome.
        /// Every other error is a range the frame's memory cannot hold.
        pub inline fn memoryHalt(err: anyerror) Error {
            return if (err == error.OutOfMemory) Error.AllocationError else Error.OutOfBounds;
        }

        /// Recover the concrete parent specialization. Evm(config) passes itself
        /// as EvmType, so nested calls use the same fork and configuration as
        /// the frame. The caller supplying evm_ptr to init must provide that type.
        pub inline fn getEvm(self: *const Self) *EvmType {
            return @as(*EvmType, @ptrCast(@alignCast(self.evm_ptr)));
        }

        /// Get the database directly (for hot path storage operations)
        /// This avoids double pointer dereference: self -> evm -> database
        /// Instead we go directly: self -> database
        pub inline fn getDatabase(self: *const Self) *config.DatabaseType {
            return @as(*config.DatabaseType, @ptrCast(@alignCast(self.database)));
        }

        /// Validate that the current dispatch cursor points to the expected handler and metadata.
        /// This provides extra validation that cursor logic is working as expected.
        /// Only runs in Debug and ReleaseSafe modes, no-op in ReleaseSmall/ReleaseFast.
        pub inline fn validateOpcodeHandler(
            self: *Self,
            comptime opcode: Dispatch.UnifiedOpcode,
            cursor: [*]const Dispatch.Item,
        ) void {
            if (comptime (builtin.mode != .debug and builtin.mode != .safe)) return;
            const dispatch = Dispatch{ .cursor = cursor };
            dispatch.validateOpcodeHandler(opcode, self);
        }

        /// Unified method to handle pre-instruction operations
        /// Combines tracer's before_instruction and opcode validation
        pub inline fn beforeInstruction(
            self: *Self,
            comptime opcode: Dispatch.UnifiedOpcode,
            cursor: [*]const Dispatch.Item,
        ) void {
            if (comptime (builtin.mode != .debug and builtin.mode != .safe and !Evm.tracing_enabled)) return;
            (&self.getEvm().tracer).before_instruction(self, opcode, cursor);
            self.validateOpcodeHandler(opcode, cursor);
        }

        /// Unified method to handle post-instruction operations
        /// Called right before the tail call to the next instruction (normal flow)
        pub inline fn afterInstruction(
            self: *Self,
            comptime opcode: Dispatch.UnifiedOpcode,
            next_handler: OpcodeHandler,
            next_cursor: [*]const Dispatch.Item,
        ) void {
            if (comptime (builtin.mode != .debug and builtin.mode != .safe and !Evm.tracing_enabled)) return;
            (&self.getEvm().tracer).after_instruction(self, opcode, next_handler, next_cursor);
        }

        /// Called when an instruction completes with a terminal state
        /// (Error, Return, Stop, etc.) rather than continuing to next instruction
        pub inline fn afterComplete(
            self: *Self,
            comptime opcode: Dispatch.UnifiedOpcode,
        ) void {
            if (comptime (builtin.mode != .debug and builtin.mode != .safe and !Evm.tracing_enabled)) return;
            (&self.getEvm().tracer).after_complete(self, opcode);
        }

        const PrintColors = struct {
            const reset = "\x1b[0m";
            const bold = "\x1b[1m";
            const dim = "\x1b[2m";
            const red = "\x1b[31m";
            const green = "\x1b[32m";
            const yellow = "\x1b[33m";
            const blue = "\x1b[34m";
            const magenta = "\x1b[35m";
            const cyan = "\x1b[36m";
            const white = "\x1b[37m";
        };

        /// Bytes of memory and of calldata `pretty_print` shows before eliding the rest.
        const print_memory_limit: usize = 64;
        const print_calldata_limit: usize = 32;

        /// Pretty print the frame state for debugging and visualization.
        /// Shows gas, addresses, value, memory and calldata with ANSI colors.
        /// Every failure is returned: an allocation failure as `error.OutOfMemory` or
        /// `error.WriteFailed`, an unreadable memory range as `error.OutOfBounds`.
        pub fn pretty_print(self: *Self, allocator: std.mem.Allocator) ![]u8 {
            const C = PrintColors;
            var output = try std.Io.Writer.Allocating.initCapacity(allocator, 4096);
            defer output.deinit();
            const writer = &output.writer;

            const rule = "══════════════════════════════════════════════════════════════";
            try writer.print("{s}{s}╔{s}╗{s}\n", .{ C.bold, C.cyan, rule, C.reset });
            try writer.print("{s}{s}║                       FRAME STATE                               ║{s}\n", .{
                C.bold, C.cyan, C.reset,
            });
            try writer.print("{s}{s}╚{s}╝{s}\n", .{ C.bold, C.cyan, rule, C.reset });

            try self.printGas(writer);

            const contract_hex = std.fmt.bytesToHex(&self.contract_address.bytes, .lower);
            const caller_hex = std.fmt.bytesToHex(&self.caller.bytes, .lower);
            try writer.print("\n{s}📍 Contract:{s} {s}0x{s}{s}\n", .{ C.blue, C.reset, C.dim, contract_hex, C.reset });
            try writer.print("{s}📞 Caller:{s}   {s}0x{s}{s}\n", .{ C.blue, C.reset, C.dim, caller_hex, C.reset });
            if (self.value != 0) {
                try writer.print("{s}💰 Value:{s}    {s}{d}{s}\n", .{ C.magenta, C.reset, C.bold, self.value, C.reset });
            }

            try self.printMemory(writer);
            try self.printCalldata(writer);

            try writer.print("\n{s}{s}══{s}{s}\n", .{ C.dim, C.cyan, rule, C.reset });
            return try output.toOwnedSlice();
        }

        fn printGas(self: *const Self, writer: *std.Io.Writer) !void {
            const C = PrintColors;
            const gas = self.gas_remaining;
            try writer.print("\n{s}⛽ Gas:{s} ", .{ C.yellow, C.reset });
            if (gas > 1_000_000) {
                try writer.print("{s}{d:.2}M{s}", .{ C.green, @as(f64, @floatFromInt(gas)) / 1_000_000.0, C.reset });
            } else if (gas > 1_000) {
                try writer.print("{s}{d:.2}K{s}", .{ C.green, @as(f64, @floatFromInt(gas)) / 1_000.0, C.reset });
            } else {
                try writer.print("{s}{d}{s}", .{ if (gas > 100) C.green else C.red, gas, C.reset });
            }
            try writer.writeAll("\n");
        }

        /// Hex and ASCII dump of the first `print_memory_limit` bytes of memory.
        fn printMemory(self: *Self, writer: *std.Io.Writer) !void {
            const C = PrintColors;
            const mem_size = self.memory.size();
            try writer.print("\n{s}💾 Memory [{d} bytes]:{s}\n", .{ C.magenta, mem_size, C.reset });
            if (mem_size == 0) {
                try writer.print("  {s}(empty){s}\n", .{ C.dim, C.reset });
                return;
            }

            const shown = @min(mem_size, print_memory_limit);
            const mem_slice = try self.memory.get_slice(0, shown);
            var offset: usize = 0;
            while (offset < shown) : (offset += 16) {
                const line = mem_slice[offset..@min(offset + 16, shown)];
                try writer.print("  {s}0x{x:0>4}:{s} ", .{ C.dim, offset, C.reset });
                for (line) |byte| {
                    try writer.print("{s}{x:0>2}{s} ", .{ if (byte == 0) C.dim else C.white, byte, C.reset });
                }
                try writer.splatByteAll(' ', (16 - line.len) * 3);
                try writer.print(" {s}│{s}", .{ C.dim, C.reset });
                for (line) |byte| {
                    if (byte >= 32 and byte < 127) {
                        try writer.print("{s}{c}{s}", .{ C.green, byte, C.reset });
                    } else if (byte == 0) {
                        try writer.print("{s}.{s}", .{ C.dim, C.reset });
                    } else {
                        try writer.print("{s}·{s}", .{ C.yellow, C.reset });
                    }
                }
                try writer.writeAll("\n");
            }
            if (mem_size > shown) {
                try writer.print("  {s}... {d} more bytes{s}\n", .{ C.dim, mem_size - shown, C.reset });
            }
        }

        fn printCalldata(self: *const Self, writer: *std.Io.Writer) !void {
            const C = PrintColors;
            const calldata = self.calldata_slice;
            if (calldata.len == 0) return;
            try writer.print("\n{s}📥 Calldata [{d} bytes]:{s} ", .{ C.yellow, calldata.len, C.reset });
            for (calldata[0..@min(calldata.len, print_calldata_limit)]) |byte| {
                try writer.print("{x:0>2}", .{byte});
            }
            if (calldata.len > print_calldata_limit) try writer.writeAll("...");
            try writer.writeAll("\n");
        }
    };
}

test "Frame type constructor instantiates default configuration" {
    const DefaultEvm = @import("../evm.zig").Evm(.{});
    const DefaultFrame = Frame(.{ .DatabaseType = DefaultEvm.Db }, DefaultEvm);
    try std.testing.expect(@sizeOf(DefaultFrame) > 0);
    try std.testing.expect(DefaultFrame.Evm == DefaultEvm);
    try std.testing.expect(DefaultFrame.WordType == u256);
    try std.testing.expectEqual(@as(usize, 1024), @as(usize, DefaultFrame.config.stack_size));
    try std.testing.expectEqual(@as(u32, 24576), DefaultFrame.config.max_bytecode_size);
}
