//! Contract bytecode representation, JUMPDEST bitmask analysis, and fusion detection.
//!
//! Pre-scans bytecode once into packed bitmaps, validates PUSH immediates, and identifies
//! basic-block fusion opportunities for Tier 1 schedule emission.
const std = @import("std");
const log = @import("../log.zig");
const builtin = @import("builtin");
const ArrayList = std.ArrayListAligned;
const Opcode = @import("../opcodes/opcode.zig").Opcode;
const bytecode_config = @import("bytecode_config.zig");
const verified_ops = @import("../core/verified_ops.zig");
const BytecodeConfig = bytecode_config.BytecodeConfig;
const fork_gas = @import("../frame/fork_gas.zig");
const invariant = @import("../internal/invariant.zig");

// NOTE: This implementation does not support EOF (Ethereum Object Format) EIPs including:
// - EIP-3540: EOF - EVM Object Format v1
// - EIP-3670: EOF - Code Validation
// - EIP-4750: EOF - Functions
// - EIP-5450: EOF - Stack Validation

const BITS_PER_BYTE = 8;
const BITMAP_SHIFT = 3; // log2(BITS_PER_BYTE) for efficient division by 8
const BITMAP_MASK = 7; // BITS_PER_BYTE - 1 for modulo 8
const INITCODE_GAS_PER_WORD = 2; // EIP-3860: 2 gas per 32-byte word
const BYTES_PER_WORD = 32; // EVM word size in bytes
const MAX_PUSH_BYTES = 32; // Maximum bytes for PUSH32
const OPCODE_TABLE_SIZE = 256; // Total possible opcode values (0x00-0xFF)
const CACHE_LINE_SIZE = 64; // Common cache line size for x86-64 and ARM64
const PREFETCH_DISTANCE = 256; // How far ahead to prefetch in bytes

pub fn Bytecode(cfg: BytecodeConfig) type {
    cfg.validate();

    return struct {
        const Self = @This();

        pub const profile = cfg.fusion_profile;
        const mask = profile.mask;
        pub const fusions_enabled = cfg.fusions_enabled and mask.bits != 0;
        pub const ValidationError = error{
            InvalidOpcode,
            TruncatedPush,
            InvalidJumpDestination,
            OutOfMemory,
            InitcodeTooLarge,
        };

        /// A broken invariant of the analysis itself, never caused by the code analyzed.
        pub const IteratorError = error{AnalysisInvariant};

        pub const Stats = @import("bytecode_stats.zig").BytecodeStats;
        pub const PcType = cfg.PcType();

        /// What validation found at one code position. Four flags in the low bits
        /// of one byte: a `[]PackedBits` takes one byte per code byte, not four bits,
        /// so every lookup is one load with no shift.
        ///
        /// Two entries per byte would halve the bitmap, but the bitmap lives only
        /// while a schedule is built (at most `max_initcode_size` bytes, freed by
        /// `Analysis.init` before an analysis is cached), so it never counts against
        /// the dispatch cache's byte budget.
        const PackedBits = packed struct(u4) {
            is_push_data: bool,
            is_op_start: bool,
            is_jumpdest: bool,
            is_fusion_candidate: bool,
        };

        comptime {
            if (@sizeOf(PackedBits) != 1) @compileError("PackedBits must take one byte per code position");
        }

        // Basic block information for gas calculation
        pub const BasicBlock = struct {
            start: PcType,
            end: PcType,
            gas_cost: u32 = 0, // Total static gas cost for the block
        };

        // Fusion information for bytecode analysis
        pub const FusionInfo = union(enum) {
            constant_fold: struct {
                value: u256,
                original_length: PcType,
            },
            iszero_jumpi: struct {
                target: u256,
                original_length: PcType,
            },
        };

        /// Iterator for traversing bytecode instructions
        /// Handles fusion patterns and provides sequential access to opcodes with their metadata
        /// Note: Current implementation works well. Future optimization could potentially merge
        /// iterator logic into the initial bytecode analysis pass, but this would require
        /// careful refactoring to maintain fusion detection and gas calculation accuracy.
        pub const Iterator = struct {
            bytecode: *const Self,
            pc: PcType,
            /// Disable fusion when analyzing original gas and stack effects.
            enable_fusion: bool = true,

            /// The next instruction, or null at the end of the code.
            /// `error.AnalysisInvariant` reports a validation bitmap shorter than the
            /// code: stopping early there would silently drop the rest of the code from
            /// the schedule, so the caller must fail the analysis instead.
            pub fn next(iterator: *Iterator) IteratorError!?OpcodeData {
                if (iterator.pc >= iterator.bytecode.len()) return null;

                const opcode = iterator.bytecode.get_unsafe(iterator.pc);
                if (iterator.pc >= iterator.bytecode.packed_bitmap.len) return error.AnalysisInvariant;
                const packed_bits = iterator.bytecode.packed_bitmap[iterator.pc];

                // Handle fusion opcodes first (only if fusions are enabled)
                if (fusions_enabled and iterator.enable_fusion and packed_bits.is_fusion_candidate) {
                    const fusion_data = iterator.bytecode.getFusionData(iterator.pc);
                    // Advance PC properly for fusion opcodes
                    switch (fusion_data) {
                        // 2-opcode fusions: PUSH + op
                        // (PUSH0 has no immediate bytes: `opcode - 0x5F` is then 0.)
                        .push_add_fusion,
                        .push_mul_fusion,
                        .push_sub_fusion,
                        .push_div_fusion,
                        .push_and_fusion,
                        .push_or_fusion,
                        .push_xor_fusion,
                        .push_shl_fusion,
                        .push_shr_fusion,
                        .push_sar_fusion,
                        .push_jump_fusion,
                        .push_jumpi_fusion,
                        .push_mload_fusion,
                        .push_mstore_fusion,
                        .push_mstore8_fusion,
                        => {
                            const push_size = opcode - 0x5F;
                            iterator.pc += 1 + push_size + 1;
                        },
                        .swap1_pop, .swap2_pop, .swap2_swap1, .pop2, .dup_add, .dup_and, .dup2_mstore, .add_mstore, .iszero_iszero => {
                            iterator.pc += 2;
                        },
                        .dup_add_repeat,
                        .dup_mul_repeat,
                        .dup_sub_repeat,
                        .dup_and_repeat,
                        .dup_or_repeat,
                        .dup_xor_repeat,
                        => |rep| {
                            iterator.pc += @intCast(@as(usize, rep.count) * 2);
                        },
                        .dup_swap1_sub_repeat => |rep| {
                            iterator.pc += @intCast(@as(usize, rep.count) * 3);
                        },
                        .pop3 => {
                            iterator.pc += 3;
                        },
                        // Multi-opcode fusion patterns with variable PUSH lengths
                        .iszero_jumpi => |ij| {
                            iterator.pc += ij.original_length;
                        },
                        .compare_jumpi => |cj| {
                            iterator.pc += cj.original_length;
                        },
                        .countdown_jumpi => |cd| {
                            iterator.pc += cd.original_length;
                        },
                        .dup_iszero_jumpi => |dj| {
                            iterator.pc += dj.original_length;
                        },
                        .dup1_push_eq_jumpi => |dp| {
                            iterator.pc += dp.original_length;
                        },
                        .push_add_dup1 => |pad| {
                            iterator.pc += pad.original_length;
                        },
                        .push_swap1_sub => |ps| {
                            iterator.pc += ps.original_length;
                        },
                        .push_swap1_div => |ps| {
                            iterator.pc += ps.original_length;
                        },
                        .push_swap1_mod => |ps| {
                            iterator.pc += ps.original_length;
                        },
                        .push_push_inline => |pp| {
                            iterator.pc += pp.original_length;
                        },
                        .push_dup2_inline => |pd| {
                            iterator.pc += pd.original_length;
                        },
                        .push_dup1_inline => |pd| {
                            iterator.pc += pd.original_length;
                        },
                        .const_fold3 => |cf| {
                            iterator.pc += cf.original_length;
                        },
                        .const_fold5 => |cf| {
                            iterator.pc += cf.original_length;
                        },
                        .const_fold5_and_mask160 => |cf| {
                            iterator.pc += cf.original_length;
                        },
                        .push => |push_data| {
                            iterator.pc += 1 + push_data.size;
                        },
                        else => {
                            iterator.pc += 1;
                        },
                    }
                    // A fusion must not run an opcode this fork leaves undefined. Every
                    // fusion is built from `fusion_constituents`, which the `comptime`
                    // block below proves defined on the configured fork, so the range
                    // is not scanned again here.
                    return fusion_data;
                }

                // push

                // Handle regular opcodes
                switch (opcode) {
                    0x60...0x7F => { // PUSH1-PUSH32
                        const push_size = opcode - 0x5F;
                        // Immediate bytes past the end of the code read as zero.
                        const value = iterator.bytecode.pushValuePadded(iterator.pc, push_size);
                        const end_pc: usize = @min(@as(usize, iterator.pc) + 1 + push_size, iterator.bytecode.runtime_code.len);
                        iterator.pc = @intCast(end_pc);
                        return OpcodeData{ .push = .{ .value = value, .size = push_size } };
                    },
                    0x5B => { // JUMPDEST
                        const block_info = iterator.calculateBlockInfoAtJumpdest();
                        iterator.pc += 1;
                        return OpcodeData{ .jumpdest = .{
                            .gas_cost = block_info.gas,
                            .min_stack = block_info.min_stack,
                            .max_stack = block_info.max_stack,
                        } };
                    },
                    0x56 => { // JUMP - Dynamic jump (not fused)
                        iterator.pc += 1;
                        return OpcodeData{ .jump = {} };
                    },
                    0x57 => { // JUMPI - Dynamic jump (not fused)
                        iterator.pc += 1;
                        return OpcodeData{ .jumpi = {} };
                    },
                    0x58 => { // PC
                        const current_pc = iterator.pc;
                        iterator.pc += 1;
                        return OpcodeData{ .pc = .{ .value = current_pc } };
                    },
                    0x00 => { // STOP
                        iterator.pc += 1;
                        return OpcodeData{ .stop = {} };
                    },
                    0xFE => { // INVALID
                        iterator.pc += 1;
                        return OpcodeData{ .invalid = {} };
                    },
                    else => {
                        iterator.pc += 1;
                        return OpcodeData{ .regular = .{ .opcode = opcode } };
                    },
                }
            }

            pub const BlockInfo = struct { gas: u32, min_stack: i16, max_stack: i16 };

            /// True for instructions after which execution can continue at the next
            /// instruction in a new basic block (one that no JUMPDEST heads):
            /// - JUMPI, when the jump is not taken.
            /// - Instructions that observe the exact gas left: GAS, CALL, CALLCODE,
            ///   DELEGATECALL, STATICCALL, CREATE, CREATE2 and SSTORE (EIP-2200 sentry).
            ///   Block gas is charged up front, so later instructions' static gas must not
            ///   be charged before these run.
            pub fn endsBlockWithFallthrough(opcode: u8) bool {
                return switch (opcode) {
                    0x57, // JUMPI
                    0x5A, // GAS
                    0x55, // SSTORE
                    0xF0, // CREATE
                    0xF1, // CALL
                    0xF2, // CALLCODE
                    0xF4, // DELEGATECALL
                    0xF5, // CREATE2
                    0xFA, // STATICCALL
                    => true,
                    else => false,
                };
            }

            // Calculate gas cost and stack requirements for the block starting at current JUMPDEST
            pub fn calculateBlockInfoAtJumpdest(iterator: *Iterator) BlockInfo {
                invariant.assert(iterator.pc < iterator.bytecode.runtime_code.len, "Bytecode.Iterator: bad pc");
                invariant.assert(iterator.bytecode.runtime_code[iterator.pc] == 0x5B, "Bytecode.Iterator: !JUMPDEST");
                // JUMPDEST itself costs 1 gas and is part of its own block.
                return calculateBlockInfo(iterator.bytecode, iterator.pc + 1, 1);
            }

            /// True for every byte that dispatches to the `invalid` handler on the configured
            /// fork: bytes no fork assigns (0x0C, 0xEF, ...), opcodes a later fork introduces
            /// (PUSH0 before Shanghai, TLOAD before Cancun, ...), and the withdrawn EIP-3074
            /// AUTH/AUTHCALL (0xF6/0xF7). The designated INVALID (0xFE) is listed as well.
            pub const halts_as_invalid: [256]bool = blk: {
                @setEvalBranchQuota(200_000);
                var table: [256]bool = @splat(false);
                for (&table, 0..) |*halts, byte| {
                    const opcode: u8 = @intCast(byte);
                    halts.* = std.enums.fromInt(Opcode, opcode) == null or
                        !fork_gas.isOpcodeDefined(cfg.hardfork, opcode) or
                        opcode == 0xF6 or opcode == 0xF7 or opcode == 0xFE;
                }
                break :blk table;
            };

            /// Static gas and stack bounds of the basic block whose first instruction is at `start_pc`.
            ///
            /// A basic block runs until the first JUMP, STOP, RETURN, REVERT, SELFDESTRUCT or
            /// `endsBlockWithFallthrough` instruction (inclusive: its static gas and stack
            /// inputs belong to the block), until the next JUMPDEST (exclusive: it charges its
            /// own block), or until the first `halts_as_invalid` opcode (exclusive: it charges
            /// nothing and consumes all gas when reached).
            /// `initial_gas` seeds the total, e.g. 1 for a JUMPDEST that heads the block.
            pub fn calculateBlockInfo(bytecode: *const Self, start_pc: PcType, initial_gas: u32) BlockInfo {
                return blockInfoIn(bytecode.runtime_code, start_pc, initial_gas);
            }

            /// `calculateBlockInfo` on raw code: the single-pass schedule builder
            /// uses it for the first block, before any validation pass has run.
            pub fn blockInfoIn(code: []const u8, start_pc: usize, initial_gas: u32) BlockInfo {
                invariant.assert(start_pc <= code.len, "Bytecode.Iterator.blockInfoIn: start_pc exceeds code len");
                var acc = verified_ops.BlockAccumulator{ .gas = initial_gas };
                var pc: usize = start_pc;

                // `pc` strictly increases, so the loop ends after at most `code.len` steps.
                while (pc < code.len) {
                    const opcode = code[pc];

                    if (opcode == 0x5B) break; // Next JUMPDEST starts a new block.
                    // An undefined, fork-disabled or withdrawn opcode halts the frame and
                    // consumes all gas. Nothing after it in this block is reachable, so it
                    // ends the block and contributes no gas or stack requirement.
                    if (halts_as_invalid[opcode]) break;

                    accumulate(&acc, opcode);
                    pc += instructionLen(opcode);
                    if (endsBlockWithFallthrough(opcode) or endsBlockWithoutFallthrough(opcode)) break;
                }

                return blockInfoOf(acc);
            }

            /// Static gas of every opcode byte on the configured fork. The opcode
            /// table holds the Berlin+ schedule; earlier forks price the state-access
            /// opcodes differently (`fork_gas.staticGas`).
            pub const static_gas: [256]u32 = blk: {
                @setEvalBranchQuota(200_000);
                const opcode_info = @import("../opcodes/opcode_data.zig").OPCODE_INFO;
                var table: [256]u32 = undefined;
                for (&table, 0..) |*cost, byte| {
                    cost.* = @intCast(fork_gas.staticGas(cfg.hardfork, @intCast(byte), opcode_info[byte].gas_cost));
                }
                break :blk table;
            };

            /// Bytes the instruction `opcode` occupies: PUSH1-PUSH32 carry immediates.
            pub inline fn instructionLen(opcode: u8) usize {
                return if (opcode >= 0x60 and opcode <= 0x7F) @as(usize, opcode - 0x5F) + 1 else 1;
            }

            /// True for the instructions that end a basic block and never continue
            /// at the next instruction: STOP, JUMP, RETURN, REVERT and SELFDESTRUCT.
            pub inline fn endsBlockWithoutFallthrough(opcode: u8) bool {
                return switch (opcode) {
                    0x00, 0x56, 0xF3, 0xFD, 0xFF => true,
                    else => false,
                };
            }

            /// Add the static gas and stack effect of `opcode` to a block's totals.
            /// The one accounting rule both schedule builders share.
            pub inline fn accumulate(acc: *verified_ops.BlockAccumulator, opcode: u8) void {
                const opcode_info = @import("../opcodes/opcode_data.zig").OPCODE_INFO;
                const cost: u64 = static_gas[opcode];
                switch (opcode) {
                    0x60...0x7F => acc.stepPush(cost), // PUSH1-PUSH32
                    0x80...0x8F => acc.stepDup(opcode - 0x80 + 1, cost), // DUPn needs n items, pushes one
                    0x90...0x9F => acc.stepSwap(opcode - 0x90 + 1, cost), // SWAPn needs n+1 items
                    else => acc.stepRegular(opcode_info[opcode].stack_inputs, opcode_info[opcode].stack_outputs, cost),
                }
            }

            /// A finished block's totals in the form schedule metadata stores.
            pub inline fn blockInfoOf(acc: verified_ops.BlockAccumulator) BlockInfo {
                return .{
                    .gas = acc.clampedGasU32(),
                    .min_stack = acc.requiredMinStackI16(),
                    .max_stack = acc.requiredMaxStackI16(),
                };
            }
        };

        /// Shared payload for repeated same-depth `DUPn; OP` and `DUPn; SWAP1; SUB` runs.
        pub const DupRepeatData = struct { dup_n: u8, count: u32 };

        // Tagged union for opcode data returned by iterator
        pub const OpcodeData = union(enum) {
            regular: struct { opcode: u8 },
            push: struct { value: u256, size: u8 },
            jumpdest: struct { gas_cost: u32, min_stack: i16, max_stack: i16 },
            jump: void, // Dynamic JUMP (not fused)
            jumpi: void, // Dynamic JUMPI (not fused)
            pc: struct { value: PcType }, // PC opcode with current PC value
            push_add_fusion: struct { value: u256 },
            push_mul_fusion: struct { value: u256 },
            push_sub_fusion: struct { value: u256 },
            push_div_fusion: struct { value: u256 },
            push_and_fusion: struct { value: u256 },
            push_or_fusion: struct { value: u256 },
            push_xor_fusion: struct { value: u256 },
            /// PUSH0/PUSH1 shift; SHL. `value` is the shift amount, at most 255.
            push_shl_fusion: struct { value: u256 },
            /// PUSH0/PUSH1 shift; SHR. `value` is the shift amount, at most 255.
            push_shr_fusion: struct { value: u256 },
            /// PUSH0/PUSH1 shift; SAR. `value` is the shift amount, at most 255.
            push_sar_fusion: struct { value: u256 },
            push_jump_fusion: struct { value: u256 },
            push_jumpi_fusion: struct { value: u256 },
            push_mload_fusion: struct { value: u256 },
            push_mstore_fusion: struct { value: u256 },
            push_mstore8_fusion: struct { value: u256 },
            // Multi-opcode fusion patterns
            iszero_jumpi: struct { target: u256, original_length: u8 },
            /// EQ, LT or GT (`compare`), optionally followed by ISZERO (`invert`); PUSH target; JUMPI.
            compare_jumpi: struct { compare: u8, invert: bool, target: u256, original_length: u8 },
            /// PUSH(<=8B) k; SWAP1; SUB; DUP1; PUSH target; JUMPI.
            countdown_jumpi: struct { decrement: u64, target: u256, original_length: u8 },
            /// DUPn (1..16); ISZERO; PUSH target; JUMPI.
            dup_iszero_jumpi: struct { dup_n: u8, target: u256, original_length: u8 },
            /// DUP1; PUSH(<=8B) val; EQ; PUSH target; JUMPI.
            dup1_push_eq_jumpi: struct { value: u64, target: u256, original_length: u8 },
            push_add_dup1: struct { value: u256, original_length: u8 },
            push_swap1_sub: struct { value: u64, original_length: u8 },
            push_swap1_div: struct { value: u64, original_length: u8 },
            push_swap1_mod: struct { value: u64, original_length: u8 },
            swap1_pop: void,
            swap2_pop: void,
            swap2_swap1: void,
            pop2: void,
            pop3: void,
            push_push_inline: struct { first: u64, second: u64, original_length: u8 },
            push_dup2_inline: struct { value: u64, original_length: u8 },
            push_dup1_inline: struct { value: u64, original_length: u8 },
            const_fold3: struct { value: u256, original_length: u8 },
            const_fold5: struct { value: u256, original_length: u8 },
            const_fold5_and_mask160: struct { original_length: u8 },
            dup_add: struct { dup_n: u8 },
            dup_and: struct { dup_n: u8 },
            dup_add_repeat: DupRepeatData,
            dup_mul_repeat: DupRepeatData,
            dup_sub_repeat: DupRepeatData,
            dup_and_repeat: DupRepeatData,
            dup_or_repeat: DupRepeatData,
            dup_xor_repeat: DupRepeatData,
            dup_swap1_sub_repeat: DupRepeatData,
            dup2_mstore: void,
            add_mstore: void,
            iszero_iszero: void,
            stop: void,
            invalid: void,
        };

        // Full bytecode including any metadata
        full_code: []const u8,
        // Runtime bytecode (excludes trailing metadata)
        runtime_code: []const u8,
        allocator: std.mem.Allocator,
        /// One `PackedBits` (one byte, four flags) per byte of `runtime_code`; one
        /// entry for empty code.
        packed_bitmap: []PackedBits,
        /// Number of instructions the validation pass found. The schedule builder
        /// sizes its item list from it.
        opcode_count: usize = 0,
        /// Number of JUMPDESTs the validation pass found. The schedule builder sizes
        /// its jump table from it.
        jumpdest_count: usize = 0,

        pub fn init(allocator: std.mem.Allocator, code: []const u8) ValidationError!Self {
            return initWithTracer(allocator, code, null);
        }

        pub fn initWithTracer(allocator: std.mem.Allocator, code: []const u8, tracer: anytype) ValidationError!Self {
            // Notify tracer of analysis start
            if (tracer) |t| {
                t.onBytecodeAnalysisStart(code.len);
            }

            // Note: Size validation is done by the caller (EVM) based on context:
            // - execute_init_code checks against max_initcode_size (49KB)
            // - runtime code is checked against max_bytecode_size (24KB)

            // PcType indexes the code, and analysis looks up to one PUSH32 ahead. Code
            // that cannot be indexed is rejected here instead of overflowing a cast.
            // The comparison subtracts on the limit side (`verified_ops.codeFitsPc`), so
            // no code length can wrap it.
            if (!verified_ops.codeFitsPc(code.len, std.math.maxInt(PcType))) return error.InitcodeTooLarge;

            // Every byte of the code is executable. Trailing compiler metadata is not
            // special to the EVM: it can hold JUMPDESTs and be jumped into, so it is
            // analyzed like any other code.
            const runtime_code = code;

            var self = Self{
                .full_code = code,
                .runtime_code = runtime_code,
                .allocator = allocator,
                .packed_bitmap = &.{},
            };
            // Build bitmaps and validate only the runtime code
            try self.buildBitmapsAndValidateWithTracer(runtime_code.len, tracer);
            invariant.assert(self.packed_bitmap.len == @max(runtime_code.len, 1), "Bytecode.init: bitmap len mismatch");
            invariant.assert(self.opcode_count <= runtime_code.len, "Bytecode.init: opcode_count exceeds code len");
            invariant.assert(self.jumpdest_count <= self.opcode_count, "Bytecode.init: jumpdests exceed opcodes");

            // Notify tracer of analysis completion if not already done
            if (tracer) |t| {
                if (runtime_code.len == 0) {
                    // For empty bytecode, notify completion with zero counts
                    t.onBytecodeAnalysisComplete(0, 0, 0);
                }
            }

            return self;
        }

        /// Calculate the gas cost for initcode (EIP-3860)
        /// Returns 2 gas per 32-byte word of initcode
        pub fn calculateInitcodeGas(initcode_len: usize) u64 {
            // Gas cost is 2 per 32-byte word, rounding up (saturating to prevent overflow).
            const words: u64 = (@as(u64, initcode_len) +| (BYTES_PER_WORD - 1)) / BYTES_PER_WORD;
            return words *| INITCODE_GAS_PER_WORD;
        }

        pub fn deinit(self: *Self) void {
            self.allocator.free(self.packed_bitmap);
            self.* = undefined;
        }

        /// Create an iterator for efficient bytecode traversal
        pub fn createIterator(self: *const Self) Iterator {
            return Iterator{
                .bytecode = self,
                .pc = 0,
            };
        }

        /// PUSH0 takes part in fusions only on forks that define it (Shanghai and
        /// later). Before that 0x5F is an invalid opcode and must reach the invalid
        /// handler unfused.
        pub const push0_fusable = fork_gas.isOpcodeDefined(cfg.hardfork, 0x5F);

        /// SHL and SHR take part in fusions only on forks that define them
        /// (Constantinople and later, EIP-145).
        pub const shift_fusable = fork_gas.isOpcodeDefined(cfg.hardfork, 0x1B) and
            fork_gas.isOpcodeDefined(cfg.hardfork, 0x1C);

        /// Number of immediate bytes of `opcode` when it is a PUSH a fusion may
        /// contain: 1 to 32 for PUSH1-PUSH32, 0 for PUSH0 where the fork defines it.
        /// Null for every other byte.
        pub fn fusablePushSize(opcode: u8) ?u8 {
            if (opcode >= 0x60 and opcode <= 0x7F) return opcode - 0x5F;
            if (comptime push0_fusable) {
                if (opcode == 0x5F) return 0;
            }
            return null;
        }

        /// True for the comparison opcodes that fuse with a following `PUSH target; JUMPI`.
        pub fn isBranchCompare(opcode: u8) bool {
            return switch (opcode) {
                0x10, 0x11, 0x14 => true, // LT, GT, EQ
                else => false,
            };
        }

        /// True when `opcode` after a PUSH of `push_size` immediate bytes forms a
        /// two-opcode fusion. The validation pass marks candidates with it and
        /// `getFusionData` decodes exactly the same set.
        pub fn fusesAfterPush(push_size: u8, opcode: u8) bool {
            return switch (opcode) {
                0x01 => comptime profile.widths(.push_add) != 0 or profile.widths(.push_add_dup1) != 0,
                0x02 => comptime profile.widths(.push_mul) != 0,
                0x03 => comptime profile.widths(.push_sub) != 0,
                0x04 => comptime profile.widths(.push_div) != 0,
                0x16 => comptime profile.widths(.push_and) != 0 or profile.has(.AND_MASK160),
                0x17 => comptime profile.widths(.push_or) != 0,
                0x18 => comptime profile.widths(.push_xor) != 0,
                0x51 => comptime profile.has(.PUSH_MLOAD_INLINE) or profile.has(.PUSH_MEMORY_OUT_OF_BOUNDS),
                0x52 => comptime profile.has(.PUSH_MSTORE_INLINE) or profile.has(.PUSH_MEMORY_OUT_OF_BOUNDS),
                0x53 => comptime profile.has(.PUSH_MSTORE8_INLINE) or profile.has(.PUSH_MEMORY_OUT_OF_BOUNDS),
                0x56 => comptime profile.has(.JUMP_TO_STATIC_LOCATION),
                0x57 => comptime profile.has(.JUMPI_TO_STATIC_LOCATION),
                0x1B => profile.has(.PUSH_SHL_INLINE) and shift_fusable and push_size <= 1,
                0x1C => profile.has(.PUSH_SHR_INLINE) and shift_fusable and push_size <= 1,
                0x1D => profile.has(.PUSH_SAR_INLINE) and shift_fusable and push_size <= 1,
                else => false,
            };
        }

        /// The `PUSH target; JUMPI` that directly follows the one-byte instruction at
        /// `pc`: the pushed target and the PC after the JUMPI. Null when the code
        /// does not continue that way.
        fn staticJumpiAfter(code: []const u8, pc: usize) ?struct { target: u256, end_pc: usize } {
            invariant.assert(pc < code.len, "Bytecode.staticJumpiAfter: pc out of bounds");
            const push_pc = pc + 1;
            if (push_pc >= code.len) return null;
            const push_size = fusablePushSize(code[push_pc]) orelse return null;
            const jumpi_pc = push_pc + 1 + @as(usize, push_size);
            if (jumpi_pc >= code.len or code[jumpi_pc] != 0x57) return null;
            return .{ .target = pushValueIn(code, push_pc, push_size), .end_pc = jumpi_pc + 1 };
        }

        // Three-opcode fusion pattern detection

        fn checkIszeroJumpiPattern(code: []const u8, pc: usize) ?OpcodeData {
            if (code[pc] != 0x15) return null;
            const jumpi = staticJumpiAfter(code, pc) orelse return null;
            return OpcodeData{ .iszero_jumpi = .{
                .target = jumpi.target,
                .original_length = @intCast(jumpi.end_pc - pc),
            } };
        }

        fn checkCompareJumpiPattern(code: []const u8, pc: usize) ?OpcodeData {
            const compare = code[pc];
            if (!isBranchCompare(compare)) return null;
            if (compareInvertEnabled(compare) and pc + 1 < code.len and code[pc + 1] == 0x15) {
                if (staticJumpiAfter(code, pc + 1)) |jumpi| {
                    return OpcodeData{ .compare_jumpi = .{
                        .compare = compare,
                        .invert = true,
                        .target = jumpi.target,
                        .original_length = @intCast(jumpi.end_pc - pc),
                    } };
                }
            }
            if (!branchEnabled(compare)) return null;
            const jumpi = staticJumpiAfter(code, pc) orelse return null;
            return OpcodeData{ .compare_jumpi = .{
                .compare = compare,
                .invert = false,
                .target = jumpi.target,
                .original_length = @intCast(jumpi.end_pc - pc),
            } };
        }

        /// Every opcode a fused instruction can contain: the first opcode of a
        /// fusion candidate (ISZERO, EQ, LT, GT, ADD, POP, DUPn, SWAP1/2 or a PUSH)
        /// and the opcodes `getFusionData` accepts after it. PUSH0, SHL, SHR and SAR are
        /// listed only on forks that define them, which is also the only place
        /// `fusablePushSize` and `fusesAfterPush` accept them.
        pub const fusion_constituents = blk: {
            const always = [_]u8{
                0x15, // ISZERO
                0x10, // LT
                0x11, // GT
                0x14, // EQ
                0x01, // ADD
                0x02, // MUL
                0x03, // SUB
                0x04, // DIV
                0x06, // MOD
                0x16, // AND
                0x17, // OR
                0x18, // XOR
                0x50, // POP
                0x51, // MLOAD
                0x52, // MSTORE
                0x53, // MSTORE8
                0x56, // JUMP
                0x57, // JUMPI
                0x90, // SWAP1
                0x91, // SWAP2
            };
            var dups: [16]u8 = undefined;
            for (0..16) |index| dups[index] = 0x80 + index;
            const push0 = if (push0_fusable) [_]u8{0x5F} else [_]u8{};
            const shifts = if (shift_fusable) [_]u8{ 0x1B, 0x1C, 0x1D } else [_]u8{};
            var pushes: [32]u8 = undefined;
            for (0..32) |index| pushes[index] = 0x60 + index;
            break :blk pushes ++ dups ++ always ++ push0 ++ shifts;
        };

        comptime {
            // The iterator emits a fusion without checking its opcodes against the
            // fork again. That is sound only while every constituent is defined on
            // the fork this type is configured for.
            for (fusion_constituents) |opcode| {
                if (!fork_gas.isOpcodeDefined(cfg.hardfork, opcode)) {
                    @compileError(std.fmt.comptimePrint(
                        "fusion constituent 0x{x:0>2} is undefined on the configured fork",
                        .{opcode},
                    ));
                }
            }
        }

        /// Get fusion data for a bytecode position marked as fusion candidate
        /// The three-opcode patterns are checked before the two-opcode ones.
        pub fn getFusionData(self: *const Self, pc: PcType) OpcodeData {
            if (pc >= self.len()) {
                return OpcodeData{ .regular = .{ .opcode = 0x00 } }; // STOP fallback
            }
            return fusionDataIn(self.runtime_code, pc);
        }

        pub fn branchEnabled(op: u8) bool {
            return switch (op) {
                0x14 => profile.has(.EQ_JUMPI),
                0x10 => profile.has(.LT_JUMPI),
                0x11 => profile.has(.GT_JUMPI),
                else => false,
            };
        }

        pub fn compareInvertEnabled(op: u8) bool {
            return switch (op) {
                0x14 => profile.has(.NOT_EQ_JUMPI),
                0x10 => profile.has(.LT_ISZERO_JUMPI),
                0x11 => profile.has(.GT_ISZERO_JUMPI),
                else => false,
            };
        }

        const any_dup_repeat = profile.has(.DUP_ADD_REPEAT) or
            profile.has(.DUP_MUL_REPEAT) or
            profile.has(.DUP_SUB_REPEAT) or
            profile.has(.DUP_AND_REPEAT) or
            profile.has(.DUP_OR_REPEAT) or
            profile.has(.DUP_XOR_REPEAT) or
            profile.has(.DUP_SWAP1_SUB_REPEAT);

        /// True when a one-byte non-PUSH opcode `op` can start a fusion under the active
        /// `FusionProfile` (used by `Dispatch.plainOpcodes` to keep the fast-loop filter exact).
        pub fn canStartFusionOp(op: u8) bool {
            if (comptime !fusions_enabled) return false;
            return switch (op) {
                0x15 => profile.has(.ISZERO_JUMPI) or profile.has(.ISZERO_ISZERO),
                0x10, 0x11, 0x14 => branchEnabled(op) or compareInvertEnabled(op),
                0x01 => profile.has(.ADD_MSTORE),
                0x50 => profile.has(.POP2) or profile.has(.POP3),
                0x80 => profile.has(.DUP1_ISZERO_JUMPI) or profile.has(.DUP1_PUSH_EQ_JUMPI) or
                    profile.has(.DUP_ADD) or profile.has(.DUP_AND) or any_dup_repeat,
                0x81 => profile.has(.DUPN_ISZERO_JUMPI) or profile.has(.DUP_ADD) or
                    profile.has(.DUP_AND) or profile.has(.DUP2_MSTORE) or any_dup_repeat,
                0x82...0x8F => profile.has(.DUPN_ISZERO_JUMPI) or profile.has(.DUP_ADD) or
                    profile.has(.DUP_AND) or any_dup_repeat,
                0x90 => profile.has(.SWAP1_POP),
                0x91 => profile.has(.SWAP2_POP) or profile.has(.SWAP2_SWAP1),
                else => false,
            };
        }

        inline fn secondPushStartsHigherFusion(code: []const u8, push2_pc: usize, push2_size: u8) bool {
            const after2 = push2_pc + 1 + @as(usize, push2_size);
            if (after2 >= code.len) return false;
            const op3 = code[after2];
            if (fusesAfterPush(push2_size, op3)) return true;
            if (op3 == 0x90 and after2 + 1 < code.len) {
                const op4 = code[after2 + 1];
                if ((op4 == 0x03 and (profile.has(.PUSH_SWAP1_SUB_INLINE) or profile.has(.COUNTDOWN_JUMPI))) or
                    (op4 == 0x04 and profile.has(.PUSH_SWAP1_DIV_INLINE)) or
                    (op4 == 0x06 and profile.has(.PUSH_SWAP1_MOD_INLINE)))
                {
                    return true;
                }
            }
            if (comptime shift_fusable) {
                const fold3_on = profile.has(.CONST_FOLD3_INLINE) or profile.has(.CONST_FOLD3_WIDE);
                const fold5_on = profile.has(.CONST_FOLD5_WIDE) or profile.has(.CONST_FOLD5_AND_MASK160);
                if (fold3_on or fold5_on) {
                    if (fusablePushSize(op3)) |p3| {
                        const after3 = after2 + 1 + @as(usize, p3);
                        if (fold3_on and after3 < code.len and (code[after3] == 0x1B or code[after3] == 0x1C)) return true;
                        if (fold5_on and after3 < code.len) {
                            if (fusablePushSize(code[after3])) |p4| {
                                const after4 = after3 + 1 + @as(usize, p4);
                                if (after4 + 1 < code.len and (code[after4] == 0x1B or code[after4] == 0x1C) and code[after4 + 1] == 0x03) {
                                    return true;
                                }
                            }
                        }
                    }
                }
            }
            return false;
        }

        inline fn memoryEnabled(
            comptime tag: @import("../opcodes/opcode_synthetic.zig").OpcodeSynthetic,
            value: u256,
        ) bool {
            if (comptime profile.has(tag) == profile.has(.PUSH_MEMORY_OUT_OF_BOUNDS)) return profile.has(tag);
            return (value <= std.math.maxInt(u64)) == profile.has(tag);
        }

        /// Count consecutive copies of `(op0, op1)` starting at `start` (caller verified >= 2).
        fn countPairRun(code: []const u8, start: usize, op0: u8, op1: u8) u32 {
            var pos: usize = start + 4;
            const pat16 = @Vector(16, u8){
                op0, op1, op0, op1, op0, op1, op0, op1,
                op0, op1, op0, op1, op0, op1, op0, op1,
            };
            while (pos + 16 <= code.len) {
                const chunk: @Vector(16, u8) = code[pos..][0..16].*;
                if (@reduce(.And, chunk == pat16)) {
                    pos += 16;
                } else {
                    break;
                }
            }
            while (pos + 1 < code.len and code[pos] == op0 and code[pos + 1] == op1) pos += 2;
            return @intCast((pos - start) / 2);
        }

        /// Count consecutive copies of `(op0, op1, op2)` starting at `start` (caller verified >= 2).
        fn countTripleRun(code: []const u8, start: usize, op0: u8, op1: u8, op2: u8) u32 {
            var pos: usize = start + 6;
            while (pos + 2 < code.len and code[pos] == op0 and code[pos + 1] == op1 and code[pos + 2] == op2) {
                pos += 3;
            }
            return @intCast((pos - start) / 3);
        }

        /// True when `code[pc..]` starts a repeated same-depth DUPn+OP / DUPn+SWAP1+SUB run (`k >= 2`).
        /// O(1) check used so `PUSH_DUP{1,2}_INLINE` does not steal the head of a repeat run.
        inline fn startsDupRepeat(code: []const u8, pc: usize) bool {
            if (comptime !any_dup_repeat) return false;
            if (pc + 3 >= code.len) return false;
            const dup_op = code[pc];
            const next_op = code[pc + 1];
            if (code[pc + 2] == dup_op and code[pc + 3] == next_op) {
                return switch (next_op) {
                    0x01 => profile.has(.DUP_ADD_REPEAT),
                    0x02 => profile.has(.DUP_MUL_REPEAT),
                    0x03 => profile.has(.DUP_SUB_REPEAT),
                    0x16 => profile.has(.DUP_AND_REPEAT),
                    0x17 => profile.has(.DUP_OR_REPEAT),
                    0x18 => profile.has(.DUP_XOR_REPEAT),
                    else => false,
                };
            }
            return next_op == 0x90 and profile.has(.DUP_SWAP1_SUB_REPEAT) and
                pc + 5 < code.len and code[pc + 2] == 0x03 and
                code[pc + 3] == dup_op and code[pc + 4] == 0x90 and code[pc + 5] == 0x03;
        }

        /// Detect fusions starting at a `DUP1..DUP16` byte (`0x80..0x8F`).
        /// When `scan_full` is false (`startsFusionIn`), repeated runs return in O(1) without scanning.
        inline fn dupFusionAt(comptime scan_full: bool, code: []const u8, pc: usize, first_op: u8) ?OpcodeData {
            if (pc + 1 >= code.len) return null;
            const dup_n: u8 = first_op - 0x7F;
            const next_op = code[pc + 1];
            if (dup_n == 1 and profile.has(.DUP1_PUSH_EQ_JUMPI)) {
                if (fusablePushSize(next_op)) |p_size| {
                    if (p_size <= 8) {
                        const eq_pc = pc + 2 + @as(usize, p_size);
                        if (eq_pc < code.len and code[eq_pc] == 0x14) {
                            if (staticJumpiAfter(code, eq_pc)) |jumpi| {
                                return .{ .dup1_push_eq_jumpi = .{
                                    .value = @intCast(pushValueIn(code, pc + 1, p_size)),
                                    .target = jumpi.target,
                                    .original_length = @intCast(jumpi.end_pc - pc),
                                } };
                            }
                        }
                    }
                }
            }
            if (next_op == 0x15) {
                const enabled = if (dup_n == 1) profile.has(.DUP1_ISZERO_JUMPI) else profile.has(.DUPN_ISZERO_JUMPI);
                if (enabled) {
                    if (staticJumpiAfter(code, pc + 1)) |jumpi| {
                        return .{ .dup_iszero_jumpi = .{
                            .dup_n = dup_n,
                            .target = jumpi.target,
                            .original_length = @intCast(jumpi.end_pc - pc),
                        } };
                    }
                }
                return null;
            }
            const pair_rep = pc + 3 < code.len and code[pc + 2] == first_op and code[pc + 3] == next_op;
            return switch (next_op) {
                0x01 => if (profile.has(.DUP_ADD_REPEAT) and pair_rep)
                    .{ .dup_add_repeat = .{
                        .dup_n = dup_n,
                        .count = if (comptime scan_full) countPairRun(code, pc, first_op, 0x01) else 2,
                    } }
                else if (profile.has(.DUP_ADD))
                    .{ .dup_add = .{ .dup_n = dup_n } }
                else
                    null,
                0x02 => if (profile.has(.DUP_MUL_REPEAT) and pair_rep)
                    .{ .dup_mul_repeat = .{
                        .dup_n = dup_n,
                        .count = if (comptime scan_full) countPairRun(code, pc, first_op, 0x02) else 2,
                    } }
                else
                    null,
                0x03 => if (profile.has(.DUP_SUB_REPEAT) and pair_rep)
                    .{ .dup_sub_repeat = .{
                        .dup_n = dup_n,
                        .count = if (comptime scan_full) countPairRun(code, pc, first_op, 0x03) else 2,
                    } }
                else
                    null,
                0x16 => if (profile.has(.DUP_AND_REPEAT) and pair_rep)
                    .{ .dup_and_repeat = .{
                        .dup_n = dup_n,
                        .count = if (comptime scan_full) countPairRun(code, pc, first_op, 0x16) else 2,
                    } }
                else if (profile.has(.DUP_AND))
                    .{ .dup_and = .{ .dup_n = dup_n } }
                else
                    null,
                0x17 => if (profile.has(.DUP_OR_REPEAT) and pair_rep)
                    .{ .dup_or_repeat = .{
                        .dup_n = dup_n,
                        .count = if (comptime scan_full) countPairRun(code, pc, first_op, 0x17) else 2,
                    } }
                else
                    null,
                0x18 => if (profile.has(.DUP_XOR_REPEAT) and pair_rep)
                    .{ .dup_xor_repeat = .{
                        .dup_n = dup_n,
                        .count = if (comptime scan_full) countPairRun(code, pc, first_op, 0x18) else 2,
                    } }
                else
                    null,
                0x90 => if (profile.has(.DUP_SWAP1_SUB_REPEAT) and pc + 5 < code.len and
                    code[pc + 2] == 0x03 and code[pc + 3] == first_op and code[pc + 4] == 0x90 and code[pc + 5] == 0x03)
                    .{ .dup_swap1_sub_repeat = .{
                        .dup_n = dup_n,
                        .count = if (comptime scan_full) countTripleRun(code, pc, first_op, 0x90, 0x03) else 2,
                    } }
                else
                    null,
                0x52 => if (dup_n == 2 and profile.has(.DUP2_MSTORE)) .dup2_mstore else null,
                else => null,
            };
        }

        /// The fused instruction that starts at `pc` of raw `code`, or null when the
        /// instruction there runs unfused. Decides in a single pass exactly what the
        /// validation pass's candidate bit followed by `getFusionData` decides.
        pub inline fn fusionAt(code: []const u8, pc: usize) ?OpcodeData {
            return fusionAtMode(true, code, pc);
        }

        inline fn fusionAtMode(comptime scan_full: bool, code: []const u8, pc: usize) ?OpcodeData {
            if (comptime !fusions_enabled) return null;
            const first_op = code[pc];
            if (first_op == 0x15) {
                if (profile.has(.ISZERO_JUMPI)) {
                    if (checkIszeroJumpiPattern(code, pc)) |ij| return ij;
                }
                if (profile.has(.ISZERO_ISZERO) and pc + 1 < code.len and code[pc + 1] == 0x15) {
                    return .iszero_iszero;
                }
                return null;
            }
            if (branchEnabled(first_op) or compareInvertEnabled(first_op)) return checkCompareJumpiPattern(code, pc);
            if (first_op >= 0x80 and first_op <= 0x8F) return dupFusionAt(scan_full, code, pc, first_op);
            if (first_op == 0x01) {
                if (profile.has(.ADD_MSTORE) and pc + 1 < code.len and code[pc + 1] == 0x52) {
                    return .add_mstore;
                }
                return null;
            }
            if (first_op == 0x90) {
                if (profile.has(.SWAP1_POP) and pc + 1 < code.len and code[pc + 1] == 0x50) {
                    return .swap1_pop;
                }
                return null;
            }
            if (first_op == 0x91) {
                if (pc + 1 >= code.len) return null;
                const next_op = code[pc + 1];
                if (profile.has(.SWAP2_POP) and next_op == 0x50) {
                    return .swap2_pop;
                }
                if (profile.has(.SWAP2_SWAP1) and next_op == 0x90) {
                    return .swap2_swap1;
                }
                return null;
            }
            if (first_op == 0x50) {
                if (profile.has(.POP3) and pc + 2 < code.len and code[pc + 1] == 0x50 and code[pc + 2] == 0x50) {
                    return .pop3;
                }
                if (profile.has(.POP2) and pc + 1 < code.len and code[pc + 1] == 0x50) {
                    return .pop2;
                }
                return null;
            }
            const push_size = fusablePushSize(first_op) orelse return null;
            const second_op_pc = pc + 1 + @as(usize, push_size);
            if (second_op_pc >= code.len) return null;
            const second_op = code[second_op_pc];

            switch (second_op) {
                0x90 => { // PUSH(<=8B) k; SWAP1; {SUB [+ DUP1 + PUSH + JUMPI], DIV, MOD}
                    if (push_size > 8) return null;
                    const third_pc = second_op_pc + 1;
                    if (third_pc >= code.len) return null;
                    const third_op = code[third_pc];
                    if (third_op != 0x03 and third_op != 0x04 and third_op != 0x06) return null;
                    const value64: u64 = @intCast(pushValueIn(code, pc, push_size));
                    if (third_op == 0x03) {
                        if (profile.has(.COUNTDOWN_JUMPI) and third_pc + 1 < code.len and code[third_pc + 1] == 0x80) {
                            if (staticJumpiAfter(code, third_pc + 1)) |jumpi| {
                                return .{ .countdown_jumpi = .{
                                    .decrement = value64,
                                    .target = jumpi.target,
                                    .original_length = @intCast(jumpi.end_pc - pc),
                                } };
                            }
                        }
                        if (profile.has(.PUSH_SWAP1_SUB_INLINE)) {
                            return .{ .push_swap1_sub = .{
                                .value = value64,
                                .original_length = @intCast(third_pc + 1 - pc),
                            } };
                        }
                    } else if (third_op == 0x04 and profile.has(.PUSH_SWAP1_DIV_INLINE)) {
                        return .{ .push_swap1_div = .{
                            .value = value64,
                            .original_length = @intCast(third_pc + 1 - pc),
                        } };
                    } else if (third_op == 0x06 and profile.has(.PUSH_SWAP1_MOD_INLINE)) {
                        return .{ .push_swap1_mod = .{
                            .value = value64,
                            .original_length = @intCast(third_pc + 1 - pc),
                        } };
                    }
                    return null;
                },
                0x5F...0x7F => { // PUSH a; PUSH b [; PUSH c; SHL/SHR; SUB [; AND] | ; SHL/SHR]
                    const push2_size = fusablePushSize(second_op) orelse return null;
                    const push2_end = second_op_pc + 1 + @as(usize, push2_size);
                    if (comptime shift_fusable) {
                        if ((profile.has(.CONST_FOLD5_WIDE) or profile.has(.CONST_FOLD5_AND_MASK160)) and push2_end < code.len) {
                            if (fusablePushSize(code[push2_end])) |push3_size| {
                                const push3_end = push2_end + 1 + @as(usize, push3_size);
                                if (push3_end + 1 < code.len) {
                                    const shift_op = code[push3_end];
                                    const sub_op = code[push3_end + 1];
                                    if ((shift_op == 0x1B or shift_op == 0x1C) and sub_op == 0x03) {
                                        const c1 = pushValueIn(code, pc, push_size);
                                        const c2 = pushValueIn(code, second_op_pc, push2_size);
                                        const c3 = pushValueIn(code, push2_end, push3_size);
                                        const shifted: u256 = if (c3 >= 256)
                                            0
                                        else if (shift_op == 0x1B)
                                            c2 << @intCast(c3)
                                        else
                                            c2 >> @intCast(c3);
                                        const folded: u256 = shifted -% c1;
                                        if (profile.has(.CONST_FOLD5_AND_MASK160) and
                                            folded == std.math.maxInt(u160) and
                                            push3_end + 2 < code.len and
                                            code[push3_end + 2] == 0x16)
                                        {
                                            return .{ .const_fold5_and_mask160 = .{
                                                .original_length = @intCast(push3_end + 3 - pc),
                                            } };
                                        }
                                        if (profile.has(.CONST_FOLD5_WIDE)) {
                                            return .{ .const_fold5 = .{
                                                .value = folded,
                                                .original_length = @intCast(push3_end + 2 - pc),
                                            } };
                                        }
                                    }
                                }
                            }
                        }
                        if ((profile.has(.CONST_FOLD3_INLINE) or profile.has(.CONST_FOLD3_WIDE)) and push2_end < code.len) {
                            const third_op = code[push2_end];
                            if (third_op == 0x1B or third_op == 0x1C) {
                                const val_a = pushValueIn(code, pc, push_size);
                                const shift_b = pushValueIn(code, second_op_pc, push2_size);
                                const folded: u256 = if (shift_b >= 256)
                                    0
                                else if (third_op == 0x1B)
                                    val_a << @intCast(shift_b)
                                else
                                    val_a >> @intCast(shift_b);
                                const ok = if (folded <= std.math.maxInt(u64))
                                    profile.has(.CONST_FOLD3_INLINE)
                                else
                                    profile.has(.CONST_FOLD3_WIDE);
                                if (ok) {
                                    return .{ .const_fold3 = .{
                                        .value = folded,
                                        .original_length = @intCast(push2_end + 1 - pc),
                                    } };
                                }
                            }
                        }
                    }
                    if (profile.has(.PUSH_PUSH_INLINE) and push_size <= 8 and push2_size <= 8 and
                        push2_end <= code.len and !secondPushStartsHigherFusion(code, second_op_pc, push2_size))
                    {
                        const v1: u64 = @intCast(pushValueIn(code, pc, push_size));
                        // Preserve BlockSchedule's `prefetchTarget` on internal-call return addresses.
                        if (push_size >= 1 and push_size <= 4 and v1 < code.len and code[@intCast(v1)] == 0x5B) {
                            return null;
                        }
                        return .{ .push_push_inline = .{
                            .first = v1,
                            .second = @intCast(pushValueIn(code, second_op_pc, push2_size)),
                            .original_length = @intCast(push2_end - pc),
                        } };
                    }
                    return null;
                },
                0x80 => { // PUSH(<=8B) val; DUP1 (unless DUP1 starts a higher fusion like DUP1_PUSH_EQ_JUMPI or DUP_*_REPEAT)
                    if (profile.has(.PUSH_DUP1_INLINE) and push_size <= 8) {
                        if (startsDupRepeat(code, second_op_pc)) return null;
                        if (profile.has(.DUP1_PUSH_EQ_JUMPI) and second_op_pc + 1 < code.len) {
                            if (fusablePushSize(code[second_op_pc + 1])) |p_size| {
                                if (p_size <= 8) {
                                    const eq_pc = second_op_pc + 2 + @as(usize, p_size);
                                    if (eq_pc < code.len and code[eq_pc] == 0x14 and staticJumpiAfter(code, eq_pc) != null) {
                                        return null;
                                    }
                                }
                            }
                        }
                        return .{ .push_dup1_inline = .{
                            .value = @intCast(pushValueIn(code, pc, push_size)),
                            .original_length = @intCast(second_op_pc + 1 - pc),
                        } };
                    }
                    return null;
                },
                0x81 => { // PUSH(<=8B) val; DUP2 (unless DUP2 starts a higher DUP_*_REPEAT fusion)
                    if (profile.has(.PUSH_DUP2_INLINE) and push_size <= 8) {
                        if (startsDupRepeat(code, second_op_pc)) return null;
                        return .{ .push_dup2_inline = .{
                            .value = @intCast(pushValueIn(code, pc, push_size)),
                            .original_length = @intCast(second_op_pc + 1 - pc),
                        } };
                    }
                    return null;
                },
                else => {},
            }

            if (!fusesAfterPush(push_size, second_op)) return null;
            const value = pushValueIn(code, pc, push_size);
            const can_fuse_add_dup1 = profile.accepts(.push_add_dup1, value) and
                (profile.prefer_add_dup1 or !profile.accepts(.push_add, value)) and
                second_op == 0x01 and // ADD
                second_op_pc + 1 < code.len and
                code[second_op_pc + 1] == 0x80; // DUP1
            if (can_fuse_add_dup1) {
                return .{ .push_add_dup1 = .{
                    .value = value,
                    .original_length = @intCast(1 + @as(usize, push_size) + 2),
                } };
            }
            return switch (second_op) {
                0x01 => if (profile.accepts(.push_add, value)) .{ .push_add_fusion = .{ .value = value } } else null, // ADD
                0x02 => if (profile.accepts(.push_mul, value)) .{ .push_mul_fusion = .{ .value = value } } else null, // MUL
                0x03 => if (profile.accepts(.push_sub, value)) .{ .push_sub_fusion = .{ .value = value } } else null, // SUB
                0x04 => if (profile.accepts(.push_div, value)) .{ .push_div_fusion = .{ .value = value } } else null, // DIV
                // AND (including address-masking 20-byte AND_MASK160 specialization)
                0x16 => if (profile.accepts(.push_and, value) or
                    (profile.has(.AND_MASK160) and value == std.math.maxInt(u160)))
                    .{ .push_and_fusion = .{ .value = value } }
                else
                    null,
                0x17 => if (profile.accepts(.push_or, value)) .{ .push_or_fusion = .{ .value = value } } else null, // OR
                0x18 => if (profile.accepts(.push_xor, value)) .{ .push_xor_fusion = .{ .value = value } } else null, // XOR
                0x1B => if (profile.has(.PUSH_SHL_INLINE)) .{ .push_shl_fusion = .{ .value = value } } else null, // SHL
                0x1C => if (profile.has(.PUSH_SHR_INLINE)) .{ .push_shr_fusion = .{ .value = value } } else null, // SHR
                0x1D => if (profile.has(.PUSH_SAR_INLINE)) .{ .push_sar_fusion = .{ .value = value } } else null, // SAR
                // MLOAD / MSTORE / MSTORE8
                0x51 => if (memoryEnabled(.PUSH_MLOAD_INLINE, value))
                    .{ .push_mload_fusion = .{ .value = value } }
                else
                    null,
                0x52 => if (memoryEnabled(.PUSH_MSTORE_INLINE, value))
                    .{ .push_mstore_fusion = .{ .value = value } }
                else
                    null,
                0x53 => if (memoryEnabled(.PUSH_MSTORE8_INLINE, value))
                    .{ .push_mstore8_fusion = .{ .value = value } }
                else
                    null,
                // JUMP / JUMPI
                0x56 => if (profile.has(.JUMP_TO_STATIC_LOCATION))
                    .{ .push_jump_fusion = .{ .value = value } }
                else
                    null,
                0x57 => if (profile.has(.JUMPI_TO_STATIC_LOCATION))
                    .{ .push_jumpi_fusion = .{ .value = value } }
                else
                    null,
                else => null,
            };
        }

        /// `getFusionData` on raw code. `pc` is inside `code`.
        /// The three-opcode patterns are checked before the two-opcode ones.
        pub fn fusionDataIn(code: []const u8, pc: usize) OpcodeData {
            invariant.assert(pc < code.len, "Bytecode.fusionDataIn: pc out of bounds");
            if (fusionAt(code, pc)) |fusion| return fusion;
            const first_op = code[pc];
            const push_size = fusablePushSize(first_op) orelse return .{ .regular = .{ .opcode = first_op } };
            const value = pushValueIn(code, pc, push_size);
            // No fusion: an ordinary PUSH. PUSH0 carries no immediate and is a regular opcode.
            if (push_size == 0) return OpcodeData{ .regular = .{ .opcode = first_op } };
            return OpcodeData{ .push = .{ .value = value, .size = push_size } };
        }

        /// Get the length of the bytecode
        pub inline fn len(self: Self) PcType {
            // Guaranteed by config that runtime_code.len fits in PcType
            // This is validated during init(), so this should always be true
            return @intCast(self.runtime_code.len);
        }

        /// Get the raw bytecode slice
        pub inline fn raw(self: Self) []const u8 {
            return self.runtime_code;
        }

        /// Get bytecode without Solidity metadata
        /// Returns a slice excluding the metadata at the end, or the full bytecode if no metadata found
        pub fn rawWithoutMetadata(self: Self) []const u8 {
            // Since we already separated metadata during init, just return runtime_code
            return self.runtime_code;
        }

        /// Get byte at index
        pub inline fn get(self: Self, index: PcType) ?u8 {
            if (index >= self.runtime_code.len) return null;
            return self.runtime_code[index];
        }
        /// Get byte at index
        pub inline fn get_unsafe(self: Self, index: PcType) u8 {
            invariant.assert(index < self.runtime_code.len, "Bytecode.get_unsafe: index out of bounds");
            return self.runtime_code[index];
        }

        /// Value pushed by the PUSH instruction at `push_pc` that carries `size`
        /// immediate bytes. Immediate bytes past the end of the code read as zero, so a
        /// PUSH truncated by the end of the code is right-padded with zeros (Yellow
        /// Paper, PUSH: "the bytes default to zero if they extend past the limits").
        pub fn pushValuePadded(self: Self, push_pc: usize, size: usize) u256 {
            return pushValueIn(self.runtime_code, push_pc, size);
        }

        /// `pushValuePadded` on raw code. Fast-paths PUSH1, PUSH2, and PUSH3..PUSH8
        /// with native loads instead of a 256-bit variable shift.
        pub inline fn pushValueIn(code: []const u8, push_pc: usize, size: usize) u256 {
            const first = push_pc + 1;
            if (size == 1) {
                return if (first < code.len) code[first] else 0;
            }
            if (size == 2 and first + 2 <= code.len) {
                return std.mem.readInt(u16, code[first..][0..2], .big);
            }
            if (size <= 8 and size != 0 and code.len >= 8 and first <= code.len - 8) {
                return std.mem.readInt(u64, code[first..][0..8], .big) >> @intCast((8 - size) * 8);
            }
            if (size <= 32 and size != 0 and code.len >= 32 and first <= code.len - 32) {
                const word = std.mem.readInt(u256, code[first..][0..32], .big);
                return word >> @intCast((32 - size) * 8);
            }
            return pushValueSlow(code, first, size);
        }

        noinline fn pushValueSlow(code: []const u8, first: usize, size: usize) u256 {
            if (size > 32) {
                var value: u256 = 0;
                var i: usize = 0;
                while (i < size) : (i += 1) {
                    const index = first + i;
                    const byte: u8 = if (index < code.len) code[index] else 0;
                    value = (value << 8) | byte;
                }
                return value;
            }
            var bytes: [32]u8 = @splat(0);
            const available = if (first >= code.len) 0 else @min(size, code.len - first);
            invariant.assert(available <= size and available <= 32, "Bytecode.pushValueSlow: bad available count");
            if (available > 0) @memcpy(bytes[32 - size ..][0..available], code[first..][0..available]);
            return std.mem.readInt(u256, &bytes, .big);
        }

        /// Get opcode at position (doesn't check if it's actually an opcode start)
        pub inline fn getOpcode(self: Self, pc: PcType) ?u8 {
            return self.get(pc);
        }
        /// Get opcode at position (doesn't check if it's actually an opcode start)
        pub inline fn getOpcodeUnsafe(self: Self, pc: PcType) u8 {
            return self.get_unsafe(pc);
        }

        /// Read a PUSH value at the given PC with the specified size
        /// Returns null if the PC doesn't point to a PUSH instruction of the correct size
        pub fn readPushValue(self: Self, pc: PcType, comptime size: comptime_int) ?@Int(.unsigned, size * 8) {
            const opcode = self.get(pc) orelse return null;
            const expected_push = 0x60 + (size - 1); // PUSH1 = 0x60, PUSH2 = 0x61, etc.
            if (opcode != expected_push) return null;

            const start: usize = @as(usize, pc) + 1;
            const end_pc = start + size;
            if (end_pc > self.len()) return null;
            invariant.assert(end_pc <= self.runtime_code.len, "Bytecode.readPushValue: end_pc exceeds code len");

            var value: @Int(.unsigned, size * 8) = 0;
            for (start..end_pc) |i| {
                value = std.math.shl(@TypeOf(value), value, 8) | self.get_unsafe(@intCast(i));
            }
            return value;
        }

        /// Read a PUSH value at the given PC with dynamic size (returns u256)
        pub fn readPushValueN(self: Self, pc: PcType, size: u8) ?u256 {
            const opcode = self.get(pc) orelse return null;
            if (size == 0) return if (opcode == 0x5F) 0 else null;
            if (size > 32) return null;
            const expected_push = 0x60 + (size - 1); // PUSH1 = 0x60, PUSH2 = 0x61, etc.
            if (opcode != expected_push and opcode != 0x5F) return null; // Also allow PUSH0

            if (opcode == 0x5F) return 0; // PUSH0

            const start: usize = @as(usize, pc) + 1;
            const end_pc = start + size;
            if (end_pc > self.len()) return null;
            invariant.assert(size >= 1 and size <= 32, "Bytecode.readPushValueN: push size out of 1..32 range");

            var value: u256 = 0;
            for (start..end_pc) |i| {
                value = std.math.shl(u256, value, 8) | self.get_unsafe(@intCast(i));
            }
            return value;
        }

        /// Get the size of the instruction at the given PC
        pub fn getInstructionSize(self: Self, pc: PcType) PcType {
            const opcode = self.get(pc) orelse return 1;
            if (opcode >= 0x60 and opcode <= 0x7F) {
                // PUSH1 through PUSH32
                const push_size = opcode - 0x5F;
                return 1 + push_size;
            }
            return 1;
        }

        /// Get the PC of the next instruction after the one at the given PC
        /// Returns null if we're at the end of the bytecode
        pub fn getNextPc(self: Self, pc: PcType) ?PcType {
            const size = self.getInstructionSize(pc);
            const next = pc + size;
            if (next >= self.len()) return null;
            return next;
        }

        /// Check if a position is a valid jump destination
        /// Uses precomputed bitmap for O(1) lookup
        pub fn isValidJumpDest(self: Self, pc: PcType) bool {
            if (pc >= self.len()) return false;
            invariant.assert(pc < self.packed_bitmap.len, "Bytecode.isValidJumpDest: pc out of bitmap bounds");
            return self.packed_bitmap[pc].is_jumpdest;
        }

        /// Analyze bytecode and call callbacks for jump destinations
        /// This allows callers to build their own data structures
        pub fn analyzeJumpDests(
            self: Self,
            context: anytype,
            callback: fn (@TypeOf(context), pc: PcType) void,
        ) void {
            var i: PcType = 0;
            while (i < self.runtime_code.len) {
                @branchHint(.likely);
                const op = self.runtime_code[i];
                // https://ziglang.org/documentation/master/#intFromEnum
                // @intFromEnum converts an enum value to its integer representation
                if (op >= @backingInt(Opcode.PUSH1) and op <= @backingInt(Opcode.PUSH32)) {
                    const n = op - (@backingInt(Opcode.PUSH1) - 1);
                    i += 1 + n;
                } else {
                    if (op == @backingInt(Opcode.JUMPDEST)) {
                        callback(context, i);
                    }
                    i += 1;
                }
            }
        }

        // NOTE: Opcode validation occurs during bitmap construction via safe enum conversion.

        // Fusion detection uses scalar approach in getStats for simplicity and robustness

        /// Build bitmaps and validate bytecode in a single pass
        fn buildBitmapsAndValidate(self: *Self) ValidationError!void {
            return self.buildBitmapsAndValidateWithTracer(self.runtime_code.len, null);
        }

        fn buildBitmapsAndValidateWithTracer(
            self: *Self,
            validation_length: usize,
            tracer: anytype,
        ) ValidationError!void {
            return self.buildBitmapsAndValidateWithLengthAndTracer(validation_length, tracer);
        }

        /// Build bitmaps and validate bytecode with a specific validation length
        /// This allows validating only the code portion of deployment bytecode, excluding metadata
        fn buildBitmapsAndValidateWithLength(self: *Self, validation_length: usize) ValidationError!void {
            return self.buildBitmapsAndValidateWithLengthAndTracer(validation_length, null);
        }

        fn tracePushJumpPatterns(
            self: *const Self,
            tracer: anytype,
            i: PcType,
            push_end: PcType,
            validate_up_to: usize,
            push_value: u256,
            last_push_value: ?u256,
            last_push_end: PcType,
        ) void {
            if (push_end >= validate_up_to) return;
            const next_op = self.runtime_code[push_end];
            if (next_op == @backingInt(Opcode.JUMP)) {
                if (tracer) |tr| {
                    tr.debug(
                        "Detected PUSH + JUMP fusion opportunity at pc={}, push_value={}, next_op={x}",
                        .{ i, push_value, next_op },
                    );
                }
            } else if (next_op == @backingInt(Opcode.JUMPI) and last_push_value != null and last_push_end == i) {
                if (tracer) |tr| {
                    tr.debug(
                        "Detected PUSH + PUSH + JUMPI fusion opportunity at pc={}, jump_dest={}, next_op={x}",
                        .{ i, last_push_value.?, next_op },
                    );
                }
            }
        }

        fn buildBitmapsAndValidateWithLengthAndTracer(
            self: *Self,
            validation_length: usize,
            tracer: anytype,
        ) ValidationError!void {
            const N = self.runtime_code.len;
            const validate_up_to = @min(validation_length, N);
            const zero_bits = PackedBits{
                .is_push_data = false,
                .is_op_start = false,
                .is_jumpdest = false,
                .is_fusion_candidate = false,
            };
            const push_data_bits = PackedBits{
                .is_push_data = true,
                .is_op_start = false,
                .is_jumpdest = false,
                .is_fusion_candidate = false,
            };

            if (N == 0) {
                self.packed_bitmap = try self.allocator.alloc(PackedBits, 1);
                self.packed_bitmap[0] = zero_bits;
                return;
            }

            const bitmap = self.allocator.alloc(PackedBits, N) catch return error.OutOfMemory;
            self.packed_bitmap = bitmap;
            if (validate_up_to < N) @memset(bitmap[validate_up_to..N], zero_bits);

            const has_tracer = comptime @TypeOf(tracer) != @TypeOf(null);
            const describes_fusions = comptime fusions_enabled and has_tracer;
            var last_push_value: ?u256 = null;
            var last_push_end: PcType = 0;

            const code = self.runtime_code;
            var opcode_count: usize = 0;
            var jumpdest_count: usize = 0;
            var i: PcType = 0;
            while (i < validate_up_to) {
                const op = code[i];
                opcode_count += 1;
                if (comptime has_tracer) {
                    if (std.enums.fromInt(Opcode, op) == null) {
                        if (tracer) |tr| tr.onInvalidOpcode(@intCast(i), op);
                    }
                }

                if (op >= @backingInt(Opcode.PUSH1) and op <= @backingInt(Opcode.PUSH32)) {
                    const n: u8 = op - (@backingInt(Opcode.PUSH1) - 1);
                    const available: PcType = @intCast(@min(@as(usize, n), validate_up_to - @as(usize, i) - 1));
                    const push_end: PcType = i + 1 + available;
                    const is_fusion = startsFusionIn(code, i, validate_up_to);
                    bitmap[i] = .{
                        .is_push_data = false,
                        .is_op_start = true,
                        .is_jumpdest = false,
                        .is_fusion_candidate = is_fusion,
                    };
                    if (available > 0) @memset(bitmap[i + 1 .. push_end], push_data_bits);
                    if (comptime has_tracer) {
                        if (available < n) {
                            if (tracer) |tr| tr.onTruncatedPush(@intCast(i), @intCast(n), available);
                        }
                        if (comptime describes_fusions) {
                            const push_value = self.pushValuePadded(i, n);
                            self.tracePushJumpPatterns(
                                tracer,
                                i,
                                push_end,
                                validate_up_to,
                                push_value,
                                last_push_value,
                                last_push_end,
                            );
                            last_push_value = push_value;
                            last_push_end = push_end;
                        }
                    }
                    i = push_end;
                } else {
                    var bits = PackedBits{
                        .is_push_data = false,
                        .is_op_start = true,
                        .is_jumpdest = false,
                        .is_fusion_candidate = false,
                    };
                    if (op == @backingInt(Opcode.JUMPDEST)) {
                        bits.is_jumpdest = true;
                        jumpdest_count += 1;
                        if (comptime has_tracer) {
                            if (tracer) |tr| tr.onJumpdestFound(@intCast(i), 1);
                        }
                    } else if (comptime fusions_enabled) {
                        bits.is_fusion_candidate = startsFusionIn(code, i, validate_up_to);
                        if (comptime has_tracer) {
                            if (bits.is_fusion_candidate and op == @backingInt(Opcode.ISZERO)) {
                                if (tracer) |tr| tr.debug(
                                    "Marked ISZERO at PC {} as ISZERO+PUSH+JUMPI fusion candidate",
                                    .{i},
                                );
                            }
                        }
                    }
                    bitmap[i] = bits;
                    if (comptime describes_fusions) {
                        if (op != @backingInt(Opcode.JUMPI) and op != @backingInt(Opcode.JUMP)) {
                            last_push_value = null;
                            last_push_end = 0;
                        }
                    }
                    i += 1;
                }
            }
            self.opcode_count = opcode_count;
            self.jumpdest_count = jumpdest_count;

            if (comptime has_tracer) {
                if (tracer) |tr| tr.onBytecodeAnalysisComplete(validate_up_to, opcode_count, jumpdest_count);
            }
        }

        /// True when the instruction at `pc` starts a fusion that lies entirely inside
        /// the first `limit` bytes of the code: ISZERO, EQ, LT or GT followed by
        /// `PUSH target; JUMPI`, or a PUSH followed by an opcode `fusesAfterPush`
        /// accepts. PUSH0, SHL and SHR qualify only on forks that define them.
        pub fn startsFusionIn(code: []const u8, pc: usize, limit: usize) bool {
            return pc < limit and fusionAtMode(false, code[0..limit], pc) != null;
        }

        /// Pretty print bytecode with human-readable formatting, colors, and metadata
        pub fn pretty_print(self: Self, allocator: std.mem.Allocator) ![]u8 {
            const opcode_data = @import("../opcodes/opcode_data.zig");

            // ANSI color codes
            const Colors = struct {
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
                const black = "\x1b[30m";
                const bright_red = "\x1b[91m";
                const bright_green = "\x1b[92m";
                const bright_yellow = "\x1b[93m";
                const bright_blue = "\x1b[94m";
                const bright_magenta = "\x1b[95m";
                const bright_cyan = "\x1b[96m";
                const bright_white = "\x1b[97m";
                const bg_yellow = "\x1b[43m";
                const bg_green = "\x1b[42m";
                const bg_red = "\x1b[41m";
                const bg_magenta = "\x1b[45m";
            };

            var output = std.ArrayListAligned(u8, null).empty;
            defer output.deinit(allocator);

            // Add new colors for different instruction categories

            const InstructionColors = struct {
                const push = Colors.blue;
                const arithmetic = Colors.cyan;
                const comparison = Colors.magenta;
                const bitwise = Colors.bright_cyan;
                const memory = Colors.bright_blue;
                const storage = Colors.bright_magenta;
                const jump_yellow = "\x1b[93m"; // Yellow for JUMP
                const jump_gold = "\x1b[33m"; // Gold (darker yellow) for JUMPI
                const jumpdest_bg = "\x1b[42m"; // Green background
                const stack = Colors.green;
                const flow_control = Colors.red;
                const system = Colors.bright_yellow;
            };

            // Header with improved styling
            try output.print(
                allocator,
                "\n{s}╔══════════════════════════════════════╗{s}\n",
                .{ Colors.bright_cyan, Colors.reset },
            );
            try output.print(
                allocator,
                "{s}║     EVM Bytecode Disassembly         ║{s}\n",
                .{ Colors.bright_cyan, Colors.reset },
            );
            try output.print(
                allocator,
                "{s}╚══════════════════════════════════════╝{s}\n\n",
                .{ Colors.bright_cyan, Colors.reset },
            );

            try output.print(
                allocator,
                "{s}📊 Length: {s}{}{s} bytes{s}\n",
                .{ Colors.dim, Colors.bright_white, self.runtime_code.len, Colors.dim, Colors.reset },
            );
            try output.print(
                allocator,
                "{s}📍 Legend: {s}{s}●{s}=JUMPDEST  {s}{s}⚡{s}=Fusion  {s}✗{s}=Invalid Jump{s}\n\n",
                .{ Colors.dim, InstructionColors.jumpdest_bg, Colors.black, Colors.reset, Colors.bg_green, Colors.black, Colors.reset, Colors.bg_red, Colors.reset, Colors.reset },
            );

            // Column headers with stack depth
            try output.print(
                allocator,
                "{s} #   | PC   | Stack | Hex                     | Opcode         | Jump      | Details{s}\n",
                .{ Colors.bold, Colors.reset },
            );
            try output.print(
                allocator,
                "{s}-----|------|-------|-------------------------|----------------|-----------|-------------------------------------------{s}\n",
                .{ Colors.dim, Colors.reset },
            );

            // First pass: collect all JUMPs, JUMPIs and their targets
            var jump_map = std.ArrayList(struct { from_pc: PcType, to_pc: ?PcType, is_conditional: bool, line_from: u32, line_to: ?u32 }).empty;
            defer jump_map.deinit(allocator);
            var line_pc_map = std.ArrayList(struct { pc: PcType, line: u32 }).empty;
            defer line_pc_map.deinit(allocator);

            // First pass - build line/pc mapping
            var scan_pc: PcType = 0;
            var scan_line: u32 = 1;
            while (scan_pc < self.runtime_code.len) {
                try line_pc_map.append(allocator, .{ .pc = scan_pc, .line = scan_line });
                const op = self.runtime_code[scan_pc];
                const size: PcType = if (op >= 0x60 and op <= 0x7f) op - 0x5f + 1 else 1;
                scan_pc += size;
                scan_line += 1;
            }

            // Find JUMPs and their targets
            scan_pc = 0;
            scan_line = 1;
            while (scan_pc < self.runtime_code.len) {
                const op = self.runtime_code[scan_pc];

                // Check for JUMP or JUMPI preceded by PUSH
                if ((op == 0x56 or op == 0x57) and scan_pc > 0) {
                    // Look for preceding PUSH to get the jump target
                    var target: ?PcType = null;
                    var check_pc = if (scan_pc > 0) scan_pc - 1 else 0;

                    // Search backwards for a PUSH instruction
                    while (check_pc > 0 and scan_pc - check_pc < 33) : (check_pc -= 1) {
                        const prev_op = self.runtime_code[check_pc];
                        if (prev_op >= 0x60 and prev_op <= 0x7f) {
                            // Found a PUSH, extract the value
                            const push_size = prev_op - 0x5f;
                            if (check_pc + 1 + push_size == scan_pc) {
                                // This PUSH provides the value for our JUMP
                                var value: u256 = 0;
                                for (check_pc + 1..check_pc + 1 + push_size) |i| {
                                    value = (value << 8) | self.runtime_code[i];
                                }
                                target = std.math.cast(PcType, value);
                                break;
                            }
                        }
                        if (check_pc == 0) break;
                    }

                    // Find line number for target
                    var target_line: ?u32 = null;
                    if (target) |t| {
                        for (line_pc_map.items) |mapping| {
                            if (mapping.pc == t) {
                                target_line = mapping.line;
                                break;
                            }
                        }
                    }

                    try jump_map.append(allocator, .{
                        .from_pc = scan_pc,
                        .to_pc = target,
                        .is_conditional = op == 0x57,
                        .line_from = scan_line,
                        .line_to = target_line,
                    });
                }

                const size: PcType = if (op >= 0x60 and op <= 0x7f) op - 0x5f + 1 else 1;
                scan_pc += size;
                scan_line += 1;
            }

            // Function to analyze a basic block
            const BlockInfo = struct {
                gas: u64,
                min_stack: u16,
                max_stack: u16,
                length: u32,
            };

            const analyzeBlock = struct {
                fn analyze(bytecode: *const Self, start_pc: PcType) BlockInfo {
                    var gas: u64 = 0;
                    var stack_effect: i32 = 0;
                    var min_stack: i32 = 0;
                    var max_stack: i32 = 0;
                    // Widened: a PUSH at the end of the code steps past `maxInt(PcType)`.
                    var current_pc: usize = start_pc;
                    var length: u32 = 0;
                    const opcode_info = @import("../opcodes/opcode_data.zig").OPCODE_INFO;

                    while (current_pc < bytecode.runtime_code.len) {
                        const opcode = bytecode.runtime_code[current_pc];
                        length += 1;

                        // Add gas cost for this instruction
                        if (opcode < opcode_info.len) {
                            gas = std.math.add(u64, gas, opcode_info[opcode].gas_cost) catch std.math.maxInt(u64);

                            // Update stack effect. The height saturates in i32: a block of
                            // millions of pops must not trap.
                            const step = verified_ops.stackEffectStep(
                                stack_effect,
                                opcode_info[opcode].stack_inputs,
                                opcode_info[opcode].stack_outputs,
                            );
                            if (step.low < min_stack) min_stack = step.low;
                            stack_effect = step.high;
                            if (stack_effect > max_stack) max_stack = stack_effect;
                        }

                        // Move to next instruction
                        const instruction_size: usize = if (opcode >= 0x60 and opcode <= 0x7f) @as(usize, opcode - 0x5f) + 1 else 1;
                        current_pc += instruction_size;

                        // Check if this opcode terminates the block
                        const terminates = switch (opcode) {
                            0x00, // STOP
                            0x56, // JUMP
                            0x57, // JUMPI
                            0xf3, // RETURN
                            0xfd, // REVERT
                            0xfe, // INVALID
                            0xff, // SELFDESTRUCT
                            => true,
                            else => false,
                        };

                        if (terminates) break; // End of this block

                        // Check if next instruction is a JUMPDEST (starts new block)
                        if (current_pc < bytecode.runtime_code.len) {
                            const next_op = if (current_pc < bytecode.runtime_code.len) bytecode.runtime_code[current_pc] else 0x00;
                            if (next_op == 0x5b) break; // Next instruction is JUMPDEST, end this block
                        }
                    }

                    return .{
                        .gas = gas,
                        // Saturating: 10,923 LOG4 in a row need 65,538 items, which no
                        // u16 holds. The display clamps instead of trapping.
                        .min_stack = verified_ops.saturatingMinStackU16(min_stack),
                        .max_stack = verified_ops.saturatingMaxStackU16(max_stack),
                        .length = length,
                    };
                }
            }.analyze;

            // Track basic blocks and stack depth
            var pc: PcType = 0;
            var line_num: u32 = 1;
            var stack_depth: i32 = 0;
            var current_block: u32 = 0;
            var last_was_terminator = false;
            var block_start_line: u32 = 1;
            var block_start_pc: PcType = 0;

            while (pc < self.runtime_code.len) {
                const opcode_byte = self.runtime_code[pc];

                // Check if we're starting a new basic block
                const is_new_block = (pc == 0) or last_was_terminator or self.isValidJumpDest(pc);
                if (is_new_block) {
                    // Add blank line between blocks for visual separation (except for first block)
                    if (pc > 0) {
                        try output.print(allocator, "\n", .{});
                    }
                    if (pc == 0) {
                        block_start_pc = 0;
                    } else if (last_was_terminator or self.isValidJumpDest(pc)) {
                        if (last_was_terminator) current_block += 1;
                        block_start_line = line_num;
                        block_start_pc = pc;
                    }
                }

                // Add block header with analysis at start of each block
                if (is_new_block or line_num == block_start_line) {
                    const block_info = analyzeBlock(&self, block_start_pc);

                    // Format block header with gas, stack requirements, and length
                    try output.print(allocator, "{s}[Block {}]{s} ", .{
                        "\x1b[38;5;240m", // Very muted gray color
                        current_block,
                        Colors.reset,
                    });

                    // Add block analysis info
                    try output.print(allocator, "{s}gas: {}{s} ", .{
                        Colors.dim,
                        block_info.gas,
                        Colors.reset,
                    });

                    try output.print(allocator, "{s}stack: [{}, {}]{s} ", .{
                        Colors.dim,
                        block_info.min_stack,
                        block_info.max_stack,
                        Colors.reset,
                    });

                    try output.print(allocator, "{s}len: {}{s}\n", .{
                        Colors.dim,
                        block_info.length,
                        Colors.reset,
                    });

                    // Add green "Begin" marker for JUMPDEST blocks
                    if (self.isValidJumpDest(block_start_pc)) {
                        try output.print(allocator, "{s}{s} Begin {s}\n", .{
                            Colors.bg_green,
                            Colors.black,
                            Colors.reset,
                        });
                    }
                }

                // Line number
                try output.print(allocator, "{s}{d:4}{s} | ", .{ Colors.dim, line_num, Colors.reset });

                // PC address column (decimal)
                try output.print(allocator, "{s}{d:4}{s} | ", .{ Colors.cyan, pc, Colors.reset });

                // Stack depth column
                const stack_color = if (stack_depth < 0) Colors.red else if (stack_depth > 10) Colors.yellow else Colors.dim;
                try output.print(allocator, "{s}{d:5}{s} | ", .{ stack_color, stack_depth, Colors.reset });

                // Check if this is a jump destination or fusion candidate
                const is_jumpdest = self.isValidJumpDest(pc);
                const is_fusion = self.packed_bitmap[pc].is_fusion_candidate;

                // Raw hex bytes (show opcode + data for PUSH instructions)
                // Calculate instruction size based on opcode
                const instruction_size: usize = blk: {
                    if (opcode_byte >= 0x60 and opcode_byte <= 0x7f) {
                        // PUSH1-PUSH32: size = 1 + (opcode - 0x5f)
                        const push_size = opcode_byte - 0x5f;
                        break :blk 1 + push_size;
                    } else {
                        break :blk 1;
                    }
                };
                var hex_output = std.ArrayListAligned(u8, null).empty;
                defer hex_output.deinit(allocator);

                // Format the raw hex bytes first
                for (0..instruction_size) |i| {
                    if (pc + i < self.runtime_code.len) {
                        try hex_output.print(allocator, "{x:0>2}", .{self.runtime_code[pc + i]});
                        if (i + 1 < instruction_size) try hex_output.print(allocator, " ", .{});
                    }
                }

                // Format the hex column with proper padding and optional markers
                if (is_jumpdest) {
                    // JUMPDEST marker - emoji takes ~2 display columns, so reduce padding by 2
                    try output.print(
                        allocator,
                        "{s}{s}●{s} {s}{s:<21}{s} | ",
                        .{ InstructionColors.jumpdest_bg, Colors.black, Colors.reset, Colors.dim, hex_output.items, Colors.reset },
                    );
                } else if (is_fusion) {
                    // Fusion marker - emoji takes ~2 display columns, so reduce padding by 2
                    try output.print(
                        allocator,
                        "{s}{s}⚡{s} {s}{s:<20}{s} | ",
                        .{ Colors.bg_green, Colors.black, Colors.reset, Colors.dim, hex_output.items, Colors.reset },
                    );
                } else {
                    // No marker, full width for hex bytes
                    try output.print(allocator, "{s}{s:<23}{s} | ", .{ Colors.dim, hex_output.items, Colors.reset });
                }

                // Parse and format the opcode name ONLY (no values)
                if (std.enums.fromInt(Opcode, opcode_byte)) |opcode| {
                    // Store push value for later use in details column
                    var push_value: ?u256 = null;

                    switch (opcode) {
                        .PUSH0 => {
                            try output.print(
                                allocator,
                                "{s}{s:<14}{s}",
                                .{ InstructionColors.push, @tagName(opcode), Colors.reset },
                            );
                            push_value = 0;
                        },
                        .PUSH1,
                        .PUSH2,
                        .PUSH3,
                        .PUSH4,
                        .PUSH5,
                        .PUSH6,
                        .PUSH7,
                        .PUSH8,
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
                            const push_size = @backingInt(opcode) - @backingInt(Opcode.PUSH1) + 1;
                            try output.print(
                                allocator,
                                "{s}{s:<14}{s}",
                                .{ InstructionColors.push, @tagName(opcode), Colors.reset },
                            );

                            // Extract push value for details column
                            var value: u256 = 0;
                            const end_pc = @min(pc + 1 + push_size, self.len());
                            if (pc + 1 < self.len()) {
                                for (pc + 1..end_pc) |i| {
                                    value = std.math.shl(u256, value, 8) | self.get_unsafe(@intCast(i));
                                }
                                push_value = value;
                            }
                        },
                        .JUMPDEST => {
                            try output.print(
                                allocator,
                                "{s}{s}{s:<14}{s}",
                                .{ InstructionColors.jumpdest_bg, Colors.black, @tagName(opcode), Colors.reset },
                            );
                        },
                        .JUMP => {
                            try output.print(
                                allocator,
                                "{s}{s:<14}{s}",
                                .{ InstructionColors.jump_yellow, @tagName(opcode), Colors.reset },
                            );
                        },
                        .JUMPI => {
                            try output.print(
                                allocator,
                                "{s}{s:<14}{s}",
                                .{ InstructionColors.jump_gold, @tagName(opcode), Colors.reset },
                            );
                        },
                        .STOP, .RETURN, .REVERT, .INVALID, .SELFDESTRUCT, .APPROVE => {
                            try output.print(
                                allocator,
                                "{s}{s:<14}{s}",
                                .{ InstructionColors.flow_control, @tagName(opcode), Colors.reset },
                            );
                        },
                        .ADD, .SUB, .MUL, .DIV, .SDIV, .MOD, .SMOD, .ADDMOD, .MULMOD, .EXP, .SIGNEXTEND => {
                            try output.print(
                                allocator,
                                "{s}{s:<14}{s}",
                                .{ InstructionColors.arithmetic, @tagName(opcode), Colors.reset },
                            );
                        },
                        .LT, .GT, .SLT, .SGT, .EQ, .ISZERO => {
                            try output.print(
                                allocator,
                                "{s}{s:<14}{s}",
                                .{ InstructionColors.comparison, @tagName(opcode), Colors.reset },
                            );
                        },
                        .AND, .OR, .XOR, .NOT, .BYTE, .SHL, .SHR, .SAR, .CLZ => {
                            try output.print(
                                allocator,
                                "{s}{s:<14}{s}",
                                .{ InstructionColors.bitwise, @tagName(opcode), Colors.reset },
                            );
                        },
                        .MLOAD, .MSTORE, .MSTORE8, .MSIZE, .MCOPY => {
                            try output.print(
                                allocator,
                                "{s}{s:<14}{s}",
                                .{ InstructionColors.memory, @tagName(opcode), Colors.reset },
                            );
                        },
                        .SLOAD, .SSTORE, .TLOAD, .TSTORE => {
                            try output.print(
                                allocator,
                                "{s}{s:<14}{s}",
                                .{ InstructionColors.storage, @tagName(opcode), Colors.reset },
                            );
                        },
                        .POP,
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
                            try output.print(
                                allocator,
                                "{s}{s:<14}{s}",
                                .{ InstructionColors.stack, @tagName(opcode), Colors.reset },
                            );
                        },
                        .ADDRESS,
                        .BALANCE,
                        .ORIGIN,
                        .CALLER,
                        .CALLVALUE,
                        .CALLDATALOAD,
                        .CALLDATASIZE,
                        .CALLDATACOPY,
                        .CODESIZE,
                        .CODECOPY,
                        .GASPRICE,
                        .EXTCODESIZE,
                        .EXTCODECOPY,
                        .RETURNDATASIZE,
                        .RETURNDATACOPY,
                        .EXTCODEHASH,
                        .BLOCKHASH,
                        .COINBASE,
                        .TIMESTAMP,
                        .NUMBER,
                        .DIFFICULTY,
                        .GASLIMIT,
                        .CHAINID,
                        .SELFBALANCE,
                        .BASEFEE,
                        .BLOBHASH,
                        .BLOBBASEFEE,
                        .SLOTNUM,
                        .PC,
                        .GAS,
                        .CREATE,
                        .CREATE2,
                        .CALL,
                        .CALLCODE,
                        .DELEGATECALL,
                        .STATICCALL,
                        .LOG0,
                        .LOG1,
                        .LOG2,
                        .LOG3,
                        .LOG4,
                        .KECCAK256,
                        => {
                            try output.print(
                                allocator,
                                "{s}{s:<14}{s}",
                                .{ InstructionColors.system, @tagName(opcode), Colors.reset },
                            );
                        },
                        else => {
                            try output.print(
                                allocator,
                                "{s}{s:<14}{s}",
                                .{ Colors.white, @tagName(opcode), Colors.reset },
                            );
                        },
                    }

                    // Now handle the rest of the columns
                    // Jump visualization column
                    try output.print(allocator, " | ", .{});

                    // Check if this line has a jump connection
                    var jump_visual = std.ArrayListAligned(u8, null).empty;
                    defer jump_visual.deinit(allocator);

                    // Find if this line is part of a jump
                    for (jump_map.items) |jump| {
                        if (jump.line_from == line_num) {
                            // This is where a jump originates
                            if (jump.to_pc) |target| {
                                if (jump.line_to) |target_line| {
                                    const color = if (jump.is_conditional) InstructionColors.jump_gold else InstructionColors.jump_yellow;
                                    if (target_line > line_num) {
                                        try jump_visual.print(
                                            allocator,
                                            "{s}┐→{d}{s}",
                                            .{ color, target, Colors.reset },
                                        );
                                    } else {
                                        try jump_visual.print(
                                            allocator,
                                            "{s}┘→{d}{s}",
                                            .{ color, target, Colors.reset },
                                        );
                                    }
                                } else {
                                    try jump_visual.print(allocator, "{s}→?{s}", .{ Colors.red, Colors.reset });
                                }
                            }
                            break; // Found the jump from this line
                        }
                    }
                    // Check if this PC is a jump destination
                    for (jump_map.items) |jump| {
                        if (jump.to_pc) |target| {
                            if (target == pc) {
                                if (self.isValidJumpDest(pc)) {
                                    // Valid jump destination
                                    const color = InstructionColors.jumpdest_bg;
                                    try jump_visual.print(allocator, "{s}←●{s}", .{ color, Colors.reset });
                                } else {
                                    // INVALID jump destination! This is a bug!
                                    try jump_visual.print(allocator, "{s}←✗{s}", .{ Colors.bg_red, Colors.reset });
                                }
                                break;
                            }
                        }
                    }

                    try output.print(allocator, "{s:<10}| ", .{jump_visual.items});

                    // Details column
                    if (push_value) |value| {
                        // Show push value in details
                        try output.print(allocator, "{s}0x{x}{s}", .{ Colors.bright_magenta, value, Colors.reset });
                        if (value <= 0xFFFF) {
                            try output.print(allocator, " {s}({}){s} ", .{ Colors.dim, value, Colors.reset });
                        } else {
                            try output.print(allocator, " ", .{});
                        }
                    }

                    // Add remaining details that apply to all opcodes
                    const opcode_info = opcode_data.OPCODE_INFO[opcode_byte];

                    // Special details for specific opcodes
                    if (opcode == .JUMPDEST) {
                        try output.print(
                            allocator,
                            "{s}[target: PC={d}]{s} ",
                            .{ Colors.bright_green, pc, Colors.reset },
                        );
                    } else if (opcode == .JUMP) {
                        try output.print(
                            allocator,
                            "{s}[unconditional jump]{s} ",
                            .{ InstructionColors.jump_yellow, Colors.reset },
                        );
                    } else if (opcode == .JUMPI) {
                        try output.print(
                            allocator,
                            "{s}[conditional jump]{s} ",
                            .{ InstructionColors.jump_gold, Colors.reset },
                        );
                    }

                    // Gas cost
                    try output.print(allocator, "{s}[gas: {}]{s}", .{ Colors.dim, opcode_info.gas_cost, Colors.reset });

                    // Stack effects
                    if (opcode_info.stack_inputs > 0 or opcode_info.stack_outputs > 0) {
                        try output.print(
                            allocator,
                            " {s}[stack: -{}, +{}]{s}",
                            .{ Colors.dim, opcode_info.stack_inputs, opcode_info.stack_outputs, Colors.reset },
                        );
                        // Update stack depth based on this instruction
                        stack_depth = verified_ops.stackEffectStep(
                            stack_depth,
                            opcode_info.stack_inputs,
                            opcode_info.stack_outputs,
                        ).high;
                    }

                    // Check if this is a block terminator
                    last_was_terminator = switch (opcode) {
                        .STOP, .RETURN, .REVERT, .INVALID, .SELFDESTRUCT, .JUMP, .JUMPI => true,
                        else => false,
                    };
                } else {
                    // Invalid opcode case
                    try output.print(
                        allocator,
                        "{s}INVALID(0x{x:0>2}){s}",
                        .{ Colors.bright_red, opcode_byte, Colors.reset },
                    );
                    try output.print(allocator, " | ", .{}); // Jump column
                    try output.print(allocator, "          | ", .{}); // Empty jump visual
                    last_was_terminator = true; // INVALID terminates block
                }

                // Check for fusion patterns and show what they fuse into
                if (self.packed_bitmap[pc].is_fusion_candidate) {
                    const fusion_data = self.getFusionData(pc);
                    switch (fusion_data) {
                        .push_add_fusion => try output.print(
                            allocator,
                            " {s}⚡ PUSH+ADD{s}",
                            .{ Colors.bright_green, Colors.reset },
                        ),
                        .push_mul_fusion => try output.print(
                            allocator,
                            " {s}⚡ PUSH+MUL{s}",
                            .{ Colors.bright_green, Colors.reset },
                        ),
                        .push_sub_fusion => try output.print(
                            allocator,
                            " {s}⚡ PUSH+SUB{s}",
                            .{ Colors.bright_green, Colors.reset },
                        ),
                        .push_mstore_fusion => try output.print(
                            allocator,
                            " {s}⚡ PUSH+MSTORE{s}",
                            .{ Colors.bright_green, Colors.reset },
                        ),
                        .push_mstore8_fusion => try output.print(
                            allocator,
                            " {s}⚡ PUSH+MSTORE8{s}",
                            .{ Colors.bright_green, Colors.reset },
                        ),
                        .push_mload_fusion => try output.print(
                            allocator,
                            " {s}⚡ PUSH+MLOAD{s}",
                            .{ Colors.bright_green, Colors.reset },
                        ),
                        .push_jump_fusion => try output.print(
                            allocator,
                            " {s}⚡ PUSH+JUMP{s}",
                            .{ Colors.bright_green, Colors.reset },
                        ),
                        .push_jumpi_fusion => try output.print(
                            allocator,
                            " {s}⚡ PUSH+JUMPI{s}",
                            .{ Colors.bright_green, Colors.reset },
                        ),
                        .push_and_fusion => try output.print(
                            allocator,
                            " {s}⚡ PUSH+AND{s}",
                            .{ Colors.bright_green, Colors.reset },
                        ),
                        .push_or_fusion => try output.print(
                            allocator,
                            " {s}⚡ PUSH+OR{s}",
                            .{ Colors.bright_green, Colors.reset },
                        ),
                        .push_xor_fusion => try output.print(
                            allocator,
                            " {s}⚡ PUSH+XOR{s}",
                            .{ Colors.bright_green, Colors.reset },
                        ),
                        .push_div_fusion => try output.print(
                            allocator,
                            " {s}⚡ PUSH+DIV{s}",
                            .{ Colors.bright_green, Colors.reset },
                        ),
                        .push_add_dup1 => try output.print(
                            allocator,
                            " {s}⚡ PUSH+ADD+DUP1{s}",
                            .{ Colors.bright_green, Colors.reset },
                        ),
                        .iszero_jumpi => try output.print(
                            allocator,
                            " {s}⚡ ISZERO+JUMPI{s}",
                            .{ Colors.bright_green, Colors.reset },
                        ),
                        .compare_jumpi => try output.print(
                            allocator,
                            " {s}⚡ COMPARE+JUMPI{s}",
                            .{ Colors.bright_green, Colors.reset },
                        ),
                        .push_shl_fusion => try output.print(
                            allocator,
                            " {s}⚡ PUSH+SHL{s}",
                            .{ Colors.bright_green, Colors.reset },
                        ),
                        .push_shr_fusion => try output.print(
                            allocator,
                            " {s}⚡ PUSH+SHR{s}",
                            .{ Colors.bright_green, Colors.reset },
                        ),
                        else => {},
                    }
                }

                try output.print(allocator, "\n", .{});

                pc += @intCast(instruction_size);
                line_num += 1;
            }

            // Footer with enhanced summary
            try output.print(
                allocator,
                "\n{s}╔══════════════════════════════════════╗{s}\n",
                .{ Colors.bright_cyan, Colors.reset },
            );
            try output.print(
                allocator,
                "{s}║            Summary                   ║{s}\n",
                .{ Colors.bright_cyan, Colors.reset },
            );
            try output.print(
                allocator,
                "{s}╚══════════════════════════════════════╝{s}\n",
                .{ Colors.bright_cyan, Colors.reset },
            );

            // Count jump destinations and fusions
            var jumpdest_count: u32 = 0;
            var jump_count: u32 = 0;
            var jumpi_count: u32 = 0;
            var fusion_count: u32 = 0;
            var invalid_jump_count: u32 = 0;

            for (0..self.runtime_code.len) |i| {
                if (self.isValidJumpDest(@intCast(i))) {
                    jumpdest_count += 1;
                }
                if (i < self.runtime_code.len) {
                    const byte = self.runtime_code[i];
                    if (byte == 0x56) jump_count += 1;
                    if (byte == 0x57) jumpi_count += 1;
                }
                if (self.packed_bitmap[i].is_fusion_candidate) {
                    fusion_count += 1;
                }
            }

            // Count invalid jumps
            for (jump_map.items) |jump| {
                if (jump.to_pc) |target| {
                    if (!self.isValidJumpDest(target)) {
                        invalid_jump_count += 1;
                    }
                }
            }

            try output.print(
                allocator,
                "{s}📈 Basic blocks: {s}{}{s}\n",
                .{ Colors.dim, Colors.bright_white, current_block + 1, Colors.reset },
            );
            try output.print(
                allocator,
                "{s}🎯 Jump destinations: {s}{}{s}\n",
                .{ Colors.dim, Colors.bright_green, jumpdest_count, Colors.reset },
            );
            try output.print(
                allocator,
                "{s}➡️  Unconditional jumps: {s}{}{s}\n",
                .{ Colors.dim, Colors.bright_yellow, jump_count, Colors.reset },
            );
            try output.print(
                allocator,
                "{s}❓ Conditional jumps: {s}{}{s}\n",
                .{ Colors.dim, Colors.yellow, jumpi_count, Colors.reset },
            );
            if (invalid_jump_count > 0) {
                try output.print(
                    allocator,
                    "{s}⚠️  Invalid jumps: {s}{}{s}\n",
                    .{ Colors.dim, Colors.bright_red, invalid_jump_count, Colors.reset },
                );
            }
            try output.print(
                allocator,
                "{s}⚡ Fusion candidates: {s}{}{s}\n",
                .{ Colors.dim, Colors.bright_cyan, fusion_count, Colors.reset },
            );
            try output.print(
                allocator,
                "{s}📝 Total instructions: {s}{}{s}\n",
                .{ Colors.dim, Colors.bright_white, line_num - 1, Colors.reset },
            );

            // Stack analysis summary
            if (stack_depth != 0) {
                const stack_msg = if (stack_depth > 0) "⚠️  Final stack depth:" else "❌ Stack underflow:";
                const stack_color = if (stack_depth > 0) Colors.yellow else Colors.red;
                try output.print(
                    allocator,
                    "{s}{s} {s}{}{s}\n",
                    .{ Colors.dim, stack_msg, stack_color, stack_depth, Colors.reset },
                );
            }

            return output.toOwnedSlice(allocator);
        }
    };
}

const default_config = BytecodeConfig{};
pub const BytecodeDefault = Bytecode(default_config);
pub const BytecodeValidationError = BytecodeDefault.ValidationError;

// Export the factory function for creating Bytecode types
pub const createBytecode = Bytecode;

test "pretty_print: should format bytecode with colors and metadata" {
    const allocator = std.testing.allocator;

    // Simple bytecode: PUSH1 0x42, PUSH1 0x24, ADD, JUMPDEST, STOP
    const code = [_]u8{ 0x60, 0x42, 0x60, 0x24, 0x01, 0x5B, 0x00 };
    var bytecode = try BytecodeDefault.init(allocator, &code);
    defer bytecode.deinit();

    const formatted = try bytecode.pretty_print(allocator);
    defer allocator.free(formatted);

    // Expected output should contain:
    // - The PC column
    // - Opcode names (PUSH1, ADD, JUMPDEST, STOP)
    // - Push values (0x42, 0x24)
    // - Gas costs
    // - Jump destinations highlighted
    // - ANSI colors

    const expected_parts = [_][]const u8{
        "| PC ", // Column header; PCs are printed in decimal
        "PUSH1", // Opcode name
        "0x42", // Push value
        "0x24", // Second push value
        "ADD", // Add opcode
        "JUMPDEST", // Jump destination
        "STOP", // Stop opcode
        "gas:", // Gas cost indicator
        "\x1b[", // ANSI escape sequence for colors
    };

    for (expected_parts) |part| {
        std.testing.expect(std.mem.indexOf(u8, formatted, part) != null) catch |err| {
            log.err("Expected to find '{s}' in:\n{s}", .{ part, formatted });
            return err;
        };
    }

    // Verify it's a valid string
    try std.testing.expect(formatted.len > 0);
}

test "pretty_print: enhanced visualization with JUMP/JUMPDEST/fusions" {
    std.testing.log_level = .err;
    const allocator = std.testing.allocator;

    // Complex bytecode with JUMPs, JUMPDESTs and fusion patterns
    const code = [_]u8{
        0x60, 0x0A, // PC=0: PUSH1 10
        0x60, 0x20, // PC=2: PUSH1 32 (fusion candidate with ADD)
        0x01, // PC=4: ADD
        0x60, 0x0B, // PC=5: PUSH1 11 (jump target)
        0x57, // PC=7: JUMPI (conditional jump)
        0x60, 0x0D, // PC=8: PUSH1 13 (jump to JUMPDEST at PC=13)
        0x56, // PC=10: JUMP (unconditional jump)
        0x5B, // PC=11: JUMPDEST (jump target 1)
        0x5F, // PC=12: PUSH0
        0x5B, // PC=13: JUMPDEST (jump target 2)
        0x00, // PC=14: STOP
    };

    var bytecode = try BytecodeDefault.init(allocator, &code);
    defer bytecode.deinit();

    const formatted = try bytecode.pretty_print(allocator);
    defer allocator.free(formatted);

    // Log for visual inspection during test
    log.debug("\n=== Enhanced Pretty Print Output ===\n{s}", .{formatted});

    // Verify new features are present
    try std.testing.expect(std.mem.indexOf(u8, formatted, "Legend") != null);
    try std.testing.expect(std.mem.indexOf(u8, formatted, " PC") != null); // PC column header
    try std.testing.expect(std.mem.indexOf(u8, formatted, "[target:") != null or
        std.mem.indexOf(u8, formatted, "[unconditional") != null or
        std.mem.indexOf(u8, formatted, "[conditional") != null);

    // Verify formatting structure
    try std.testing.expect(std.mem.indexOf(u8, formatted, "---|------") != null); // Table separator
}

// Additional comprehensive test coverage for bytecode.zig

const testing = std.testing;

test "debug: fusion detection for CALL bytecode" {
    std.testing.log_level = .err;
    const allocator = testing.allocator;

    // The exact bytecode from failing CALL test
    const test_bytecode = &[_]u8{
        0x5f, // PC=0: PUSH0
        0x5f, // PC=1: PUSH0
        0x5f, // PC=2: PUSH0
        0x5f, // PC=3: PUSH0
        0x5f, // PC=4: PUSH0
        0x30, // PC=5: ADDRESS
        0x61, // PC=6: PUSH2
        0x27, // PC=7: value byte 1
        0x10, // PC=8: value byte 2
        0xf1, // PC=9: CALL
        0x60, // PC=10: PUSH1
        0x00, // PC=11: value 0
        0x52, // PC=12: MSTORE
        0x60, // PC=13: PUSH1
        0x20, // PC=14: value 32
        0x60, // PC=15: PUSH1
        0x00, // PC=16: value 0
        0xf3, // PC=17: RETURN
    };

    const BytecodeType = Bytecode(.{
        .max_bytecode_size = 24576,
        .fusions_enabled = true,
    });

    var bytecode = try BytecodeType.init(allocator, test_bytecode);
    defer bytecode.deinit();

    var iter = bytecode.createIterator();
    var op_count: usize = 0;

    while (try iter.next()) |_| {
        op_count += 1;
    }
}

test "Bytecode init - valid simple bytecode" {
    const allocator = testing.allocator;

    // Simple valid bytecode: PUSH1 0x01, PUSH1 0x02, ADD, STOP
    const code = [_]u8{ 0x60, 0x01, 0x60, 0x02, 0x01, 0x00 };
    var bytecode = try BytecodeDefault.init(allocator, &code);
    defer bytecode.deinit();

    try testing.expectEqual(@as(usize, 6), bytecode.len());
    try testing.expect(bytecode.isValidJumpDest(4) == false); // ADD is not a JUMPDEST
}

test "Bytecode init - empty bytecode" {
    const allocator = testing.allocator;

    const code = [_]u8{};
    var bytecode = try BytecodeDefault.init(allocator, &code);
    defer bytecode.deinit();

    try testing.expectEqual(@as(usize, 0), bytecode.len());
}

test "Bytecode validation - undefined opcode treated as INVALID" {
    const allocator = testing.allocator;

    // Undefined opcode 0x0c (gap in opcode range) should be accepted as INVALID
    const code = [_]u8{0x0c};
    var bytecode = try BytecodeDefault.init(allocator, &code);
    defer bytecode.deinit();

    try testing.expectEqual(@as(usize, 1), bytecode.len());
}

test "Bytecode validation - truncated PUSH instruction" {
    const allocator = testing.allocator;

    // PUSH1 without data byte: valid code, the missing byte reads as zero.
    const code = [_]u8{0x60};
    var bytecode = try BytecodeDefault.init(allocator, &code);
    defer bytecode.deinit();
    try testing.expectEqual(@as(u256, 0), bytecode.pushValuePadded(0, 1));

    var iter = bytecode.createIterator();
    const first = (try iter.next()).?;
    try testing.expectEqual(@as(u256, 0), first.push.value);
    try testing.expectEqual(@as(u8, 1), first.push.size);
    try testing.expect((try iter.next()) == null);
}

test "Bytecode validation - truncated PUSH32" {
    const allocator = testing.allocator;

    // PUSH32 with only 31 bytes of data: the 32nd byte reads as zero, so the
    // value is the 31 bytes shifted left by one byte.
    var code = [_]u8{0x7F} ++ @as([31]u8, @splat(0xFF));
    var bytecode = try BytecodeDefault.init(allocator, &code);
    defer bytecode.deinit();
    const expected: u256 = @as(u256, std.math.maxInt(u256)) << 8;
    try testing.expectEqual(expected, bytecode.pushValuePadded(0, 32));

    var iter = bytecode.createIterator();
    const first = (try iter.next()).?;
    try testing.expectEqual(expected, first.push.value);
    try testing.expect((try iter.next()) == null);
}

test "Bytecode validation - truncated PUSH is zero-padded for every PUSH size" {
    const allocator = testing.allocator;

    // PUSHn followed by k < n bytes of 0xAB, for every n and every k.
    var n: usize = 1;
    while (n <= 32) : (n += 1) {
        var k: usize = 0;
        while (k < n) : (k += 1) {
            var code: [33]u8 = undefined;
            code[0] = @intCast(0x5F + n);
            @memset(code[1 .. 1 + k], 0xAB);
            var bytecode = try BytecodeDefault.init(allocator, code[0 .. 1 + k]);
            defer bytecode.deinit();

            var expected: u256 = 0;
            var b: usize = 0;
            while (b < n) : (b += 1) {
                expected = (expected << 8) | @as(u256, if (b < k) 0xAB else 0);
            }

            var iter = bytecode.createIterator();
            iter.enable_fusion = false;
            const first = (try iter.next()).?;
            try testing.expectEqual(expected, first.push.value);
            try testing.expect((try iter.next()) == null);
            // No byte of a truncated PUSH is a jump destination.
            var pc: usize = 0;
            while (pc < 1 + k) : (pc += 1) {
                try testing.expect(!bytecode.isValidJumpDest(@intCast(pc)));
            }
        }
    }
}

test "pushValueIn - every PUSH size at every position agrees with a byte-wise read" {
    // 80 bytes: positions with a whole word of code behind them take the
    // word-at-once path, the last 32 positions take the zero-padding path.
    var prng = std.Random.DefaultPrng.init(0x9E37_79B9);
    var code: [80]u8 = undefined;
    prng.random().bytes(&code);
    for ([_]usize{ 0, 1, 31, 32, 33, 34, 80 }) |len| {
        var pc: usize = 0;
        while (pc <= len) : (pc += 1) {
            var size: usize = 0;
            while (size <= 32) : (size += 1) {
                var expected: u256 = 0;
                var index: usize = 0;
                while (index < size) : (index += 1) {
                    const at = pc + 1 + index;
                    expected = (expected << 8) | @as(u256, if (at < len) code[at] else 0);
                }
                try testing.expectEqual(expected, BytecodeDefault.pushValueIn(code[0..len], pc, size));
            }
        }
    }
}

test "Bytecode validation - JUMPDEST byte inside a truncated PUSH is push data" {
    const allocator = testing.allocator;

    // JUMPDEST, PUSH2 0x5b (truncated): pc 0 is a jump destination, pc 2 is not.
    const code = [_]u8{ 0x5b, 0x61, 0x5b };
    var bytecode = try BytecodeDefault.init(allocator, &code);
    defer bytecode.deinit();
    try testing.expect(bytecode.isValidJumpDest(0));
    try testing.expect(!bytecode.isValidJumpDest(2));
    try testing.expectEqual(@as(u256, 0x5b00), bytecode.pushValuePadded(1, 2));
}

test "Jump destination validation - valid JUMPDEST" {
    const allocator = testing.allocator;

    // PUSH1 3, JUMP, JUMPDEST, STOP
    const code = [_]u8{ 0x60, 0x03, 0x56, 0x5B, 0x00 };
    var bytecode = try BytecodeDefault.init(allocator, &code);
    defer bytecode.deinit();

    try testing.expect(bytecode.isValidJumpDest(3) == true); // JUMPDEST at PC 3
    try testing.expect(bytecode.isValidJumpDest(0) == false); // PUSH1 is not a JUMPDEST
    try testing.expect(bytecode.isValidJumpDest(2) == false); // JUMP is not a JUMPDEST
}

test "Jump destination validation - JUMPI pattern" {
    const allocator = testing.allocator;

    // PUSH1 6, PUSH1 1, JUMPI, STOP, JUMPDEST, STOP
    const code = [_]u8{ 0x60, 0x06, 0x60, 0x01, 0x57, 0x00, 0x5B, 0x00 };
    var bytecode = try BytecodeDefault.init(allocator, &code);
    defer bytecode.deinit();

    try testing.expect(bytecode.isValidJumpDest(6) == true);
}

test "PUSH instruction handling - all PUSH sizes" {
    const allocator = testing.allocator;

    // Test PUSH1 through PUSH4
    const push1_code = [_]u8{ 0x60, 0x42, 0x00 }; // PUSH1 0x42, STOP
    var bytecode1 = try BytecodeDefault.init(allocator, &push1_code);
    defer bytecode1.deinit();

    const push2_code = [_]u8{ 0x61, 0x12, 0x34, 0x00 }; // PUSH2 0x1234, STOP
    var bytecode2 = try BytecodeDefault.init(allocator, &push2_code);
    defer bytecode2.deinit();

    const push4_code = [_]u8{ 0x63, 0x12, 0x34, 0x56, 0x78, 0x00 }; // PUSH4 0x12345678, STOP
    var bytecode4 = try BytecodeDefault.init(allocator, &push4_code);
    defer bytecode4.deinit();

    try testing.expectEqual(@as(usize, 3), bytecode1.len());
    try testing.expectEqual(@as(usize, 4), bytecode2.len());
    try testing.expectEqual(@as(usize, 6), bytecode4.len());
}

test "PUSH value reading - readPushValue" {
    const allocator = testing.allocator;

    // PUSH4 0x12345678, STOP
    const code = [_]u8{ 0x63, 0x12, 0x34, 0x56, 0x78, 0x00 };
    var bytecode = try BytecodeDefault.init(allocator, &code);
    defer bytecode.deinit();

    const value = bytecode.readPushValue(0, 4);
    try testing.expect(value != null);
    try testing.expectEqual(@as(u32, 0x12345678), value.?);
}

test "PUSH value reading - readPushValueN" {
    const allocator = testing.allocator;

    // PUSH8 with max value that fits in u64
    const code = [_]u8{ 0x67, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00 };
    var bytecode = try BytecodeDefault.init(allocator, &code);
    defer bytecode.deinit();

    const value = bytecode.readPushValueN(0, 8);
    try testing.expect(value != null);
    try testing.expectEqual(@as(u256, 0xFFFFFFFFFFFFFFFF), value.?);
}

test "Iterator functionality - basic iteration" {
    const allocator = testing.allocator;

    // PUSH1 0x42, ADD, JUMPDEST, STOP
    const code = [_]u8{ 0x60, 0x42, 0x01, 0x5B, 0x00 };
    var bytecode = try BytecodeDefault.init(allocator, &code);
    defer bytecode.deinit();

    var iter = bytecode.createIterator();
    // Report the original instructions: with fusion on, PUSH1 + ADD is one item.
    iter.enable_fusion = false;

    // First instruction: PUSH1
    var opcode_data = try iter.next();
    try testing.expect(opcode_data != null);
    switch (opcode_data.?) {
        .push => |p| {
            try testing.expectEqual(@as(u8, 1), p.size);
            try testing.expectEqual(@as(u256, 0x42), p.value);
        },
        else => return error.UnexpectedToken,
    }

    // Second instruction: ADD (should skip push data)
    opcode_data = try iter.next();
    try testing.expect(opcode_data != null);
    switch (opcode_data.?) {
        .regular => |r| try testing.expectEqual(@as(u8, 0x01), r.opcode),
        else => return error.UnexpectedToken,
    }

    // Third instruction: JUMPDEST
    opcode_data = try iter.next();
    try testing.expect(opcode_data != null);
    switch (opcode_data.?) {
        .jumpdest => |j| {
            _ = j; // gas_cost checked elsewhere
        },
        else => return error.UnexpectedToken,
    }

    // Fourth instruction: STOP
    opcode_data = try iter.next();
    try testing.expect(opcode_data != null);
    switch (opcode_data.?) {
        .stop => {},
        else => return error.UnexpectedToken,
    }

    // Should be at end
    opcode_data = try iter.next();
    try testing.expect(opcode_data == null);
}

test "Bitmap operations - push data detection" {
    const allocator = testing.allocator;

    // PUSH2 0x1234, STOP
    const code = [_]u8{ 0x61, 0x12, 0x34, 0x00 };
    var bytecode = try BytecodeDefault.init(allocator, &code);
    defer bytecode.deinit();

    // PC 0: PUSH2 instruction (not push data)
    try testing.expect(!bytecode.packed_bitmap[0].is_push_data);
    try testing.expect(bytecode.packed_bitmap[0].is_op_start);

    // PC 1, 2: Push data bytes
    try testing.expect(bytecode.packed_bitmap[1].is_push_data);
    try testing.expect(!bytecode.packed_bitmap[1].is_op_start);
    try testing.expect(bytecode.packed_bitmap[2].is_push_data);
    try testing.expect(!bytecode.packed_bitmap[2].is_op_start);

    // PC 3: STOP instruction
    try testing.expect(!bytecode.packed_bitmap[3].is_push_data);
    try testing.expect(bytecode.packed_bitmap[3].is_op_start);
}

test "Instruction size calculation - getInstructionSize" {
    const allocator = testing.allocator;

    // PUSH1 0x42, PUSH4 0x12345678, ADD, STOP
    const code = [_]u8{ 0x60, 0x42, 0x63, 0x12, 0x34, 0x56, 0x78, 0x01, 0x00 };
    var bytecode = try BytecodeDefault.init(allocator, &code);
    defer bytecode.deinit();

    try testing.expectEqual(@as(BytecodeDefault.PcType, 2), bytecode.getInstructionSize(0)); // PUSH1
    try testing.expectEqual(@as(BytecodeDefault.PcType, 5), bytecode.getInstructionSize(2)); // PUSH4
    try testing.expectEqual(@as(BytecodeDefault.PcType, 1), bytecode.getInstructionSize(7)); // ADD
    try testing.expectEqual(@as(BytecodeDefault.PcType, 1), bytecode.getInstructionSize(8)); // STOP
}

test "PC navigation - getNextPc" {
    const allocator = testing.allocator;

    // PUSH2 0x1234, ADD, STOP
    const code = [_]u8{ 0x61, 0x12, 0x34, 0x01, 0x00 };
    var bytecode = try BytecodeDefault.init(allocator, &code);
    defer bytecode.deinit();

    try testing.expectEqual(@as(?BytecodeDefault.PcType, 3), bytecode.getNextPc(0)); // PUSH2 -> ADD
    try testing.expectEqual(@as(?BytecodeDefault.PcType, 4), bytecode.getNextPc(3)); // ADD -> STOP
    try testing.expectEqual(@as(?BytecodeDefault.PcType, null), bytecode.getNextPc(4)); // STOP -> end
}

test "Fusion candidate detection" {
    const allocator = testing.allocator;

    // PUSH1 0x42, ADD, PUSH1 0x24, MUL, STOP
    const code = [_]u8{ 0x60, 0x42, 0x01, 0x60, 0x24, 0x02, 0x00 };
    const config = BytecodeConfig{
        .max_bytecode_size = 1024,
        .fusions_enabled = true,
        .fusion_profile = .all,
    };
    const TestBytecode = Bytecode(config);
    var bytecode = try TestBytecode.init(allocator, &code);
    defer bytecode.deinit();

    // PUSH1 at PC 0 followed by ADD should be fusion candidate
    try testing.expect(bytecode.packed_bitmap[0].is_fusion_candidate);

    // PUSH1 at PC 3 followed by MUL should be fusion candidate
    try testing.expect(bytecode.packed_bitmap[3].is_fusion_candidate);
}

test "Large bytecode handling - EIP-170 limit" {
    const allocator = testing.allocator;

    // Test bytecode exactly at EIP-170 limit (24576 bytes)
    const max_size = 24576;
    const large_code = try allocator.alloc(u8, max_size);
    defer allocator.free(large_code);

    // Fill with STOP opcodes (valid)
    @memset(large_code, 0x00);

    var bytecode = try BytecodeDefault.init(allocator, large_code);
    defer bytecode.deinit();

    try testing.expectEqual(@as(usize, max_size), bytecode.len());
}

test "Complex jump patterns - multiple JUMPDESTs" {
    const allocator = testing.allocator;

    // PUSH1 5, JUMP, PUSH1 9, JUMP, JUMPDEST (PC 5), PUSH1 7, JUMP, STOP, JUMPDEST (PC 9), STOP
    const code = [_]u8{ 0x60, 0x05, 0x56, 0x60, 0x09, 0x56, 0x5B, 0x60, 0x07, 0x56, 0x00, 0x5B, 0x00 };
    var bytecode = try BytecodeDefault.init(allocator, &code);
    defer bytecode.deinit();

    try testing.expect(bytecode.isValidJumpDest(6) == true); // JUMPDEST at PC 6
    try testing.expect(bytecode.isValidJumpDest(11) == true); // JUMPDEST at PC 11
    try testing.expect(bytecode.isValidJumpDest(0) == false); // PUSH1 is not a JUMPDEST
}

test "Bitmap utility functions - countBitsInRange" {
    // Test the bitmap counting utility
    const bitmap = [_]u8{ 0b10101010, 0b11110000, 0b00001111 };

    const count1 = countBitsInRange(&bitmap, 0, 8);
    try testing.expectEqual(@as(usize, 4), count1); // First byte has 4 bits set

    const count2 = countBitsInRange(&bitmap, 8, 16);
    try testing.expectEqual(@as(usize, 4), count2); // Second byte has 4 bits set

    const count3 = countBitsInRange(&bitmap, 0, 24);
    try testing.expectEqual(@as(usize, 12), count3); // All three bytes have 12 bits total

    // Ranges are half-open; an empty or reversed range, or one past the bitmap, counts nothing.
    try testing.expectEqual(@as(usize, 2), countBitsInRange(&bitmap, 0, 4));
    try testing.expectEqual(@as(usize, 0), countBitsInRange(&bitmap, 5, 5));
    try testing.expectEqual(@as(usize, 0), countBitsInRange(&bitmap, 20, 4));
    try testing.expectEqual(@as(usize, 0), countBitsInRange(&bitmap, 24, 4000));
    try testing.expectEqual(@as(usize, 4), countBitsInRange(&bitmap, 16, 4000));
}

test "Bitmap utility functions - findNextSetBit" {
    // Test finding next set bit in bitmap
    // Bit n of the bitmap is bit (n % 8), counted from the least significant, of byte n / 8.
    const bitmap = [_]u8{ 0b00000000, 0b00010000, 0b10000000 };

    const next_bit1 = findNextSetBit(&bitmap, 0);
    try testing.expectEqual(@as(?usize, 12), next_bit1); // Bit 4 of the second byte

    const next_bit2 = findNextSetBit(&bitmap, 13);
    try testing.expectEqual(@as(?usize, 23), next_bit2); // Bit 7 of the third byte

    // A start past the end of the bitmap finds nothing.
    try testing.expectEqual(@as(?usize, null), findNextSetBit(&bitmap, 1000));

    const next_bit3 = findNextSetBit(&bitmap, 24);
    try testing.expectEqual(@as(?usize, null), next_bit3); // No more set bits
}

test "Initcode gas calculation - EIP-3860" {
    // Test initcode gas calculation per EIP-3860
    const gas1 = BytecodeDefault.calculateInitcodeGas(32);
    try testing.expectEqual(@as(u64, 2), gas1); // 32 bytes = 1 word = 2 gas

    const gas2 = BytecodeDefault.calculateInitcodeGas(64);
    try testing.expectEqual(@as(u64, 4), gas2); // 64 bytes = 2 words = 4 gas

    const gas3 = BytecodeDefault.calculateInitcodeGas(33);
    try testing.expectEqual(@as(u64, 4), gas3); // 33 bytes = 2 words (rounded up) = 4 gas

    const gas4 = BytecodeDefault.calculateInitcodeGas(0);
    try testing.expectEqual(@as(u64, 0), gas4); // 0 bytes = 0 gas
}

test "Memory management - proper cleanup" {
    const allocator = testing.allocator;

    // Test that multiple init/deinit cycles work properly
    for (0..10) |_| {
        const code = [_]u8{ 0x60, 0x42, 0x01, 0x5B, 0x00 };
        var bytecode = try BytecodeDefault.init(allocator, &code);
        defer bytecode.deinit();

        try testing.expectEqual(@as(usize, 5), bytecode.len());
    }
}

/// Count set bits in a bitmap range
pub fn countBitsInRange(bitmap: []const u8, start: usize, end: usize) usize {
    if (start >= end) return 0;
    var count: usize = 0;
    const start_byte = start / 8;
    const end_byte = end / 8 + @intFromBool(end % 8 != 0);
    const last_byte = @min(end_byte, bitmap.len);
    if (start_byte >= last_byte) return 0;

    for (start_byte..last_byte) |i| {
        const byte = bitmap[i];
        const start_bit = if (i == start_byte) start % 8 else 0;
        const end_bit = if (i == end_byte - 1 and end % 8 != 0) end % 8 else 8;

        for (start_bit..end_bit) |bit| {
            if ((byte >> @intCast(bit)) & 1 == 1) {
                count += 1;
            }
        }
    }
    return count;
}

/// Find the next set bit in a bitmap starting from a given position
pub fn findNextSetBit(bitmap: []const u8, start: usize) ?usize {
    const start_byte = start / 8;
    const start_bit = start % 8;
    if (start_byte >= bitmap.len) return null;

    for (start_byte..bitmap.len) |i| {
        const byte = bitmap[i];
        const first_bit = if (i == start_byte) start_bit else 0;

        for (first_bit..8) |bit| {
            if ((byte >> @intCast(bit)) & 1 == 1) {
                return i * 8 + bit;
            }
        }
    }
    return null;
}

test "Edge cases - single byte bytecode" {
    const allocator = testing.allocator;

    // Single STOP instruction
    const code = [_]u8{0x00};
    var bytecode = try BytecodeDefault.init(allocator, &code);
    defer bytecode.deinit();

    try testing.expectEqual(@as(usize, 1), bytecode.len());
    try testing.expect(bytecode.packed_bitmap[0].is_op_start);
    try testing.expect(!bytecode.packed_bitmap[0].is_push_data);
    try testing.expect(!bytecode.packed_bitmap[0].is_jumpdest);
}

test "Edge cases - maximum PUSH32 instruction" {
    const allocator = testing.allocator;

    // PUSH32 with 32 bytes of data
    var code = [_]u8{0x7F} ++ @as([32]u8, @splat(0xFF)) ++ [_]u8{0x00}; // PUSH32 + 32 bytes + STOP
    var bytecode = try BytecodeDefault.init(allocator, &code);
    defer bytecode.deinit();

    try testing.expectEqual(@as(usize, 34), bytecode.len()); // PUSH32 + 32 data bytes + STOP

    // Verify push data is marked correctly
    for (1..33) |i| {
        try testing.expect(bytecode.packed_bitmap[i].is_push_data);
        try testing.expect(!bytecode.packed_bitmap[i].is_op_start);
    }
}

test "Boundary conditions - jump to last instruction" {
    const allocator = testing.allocator;

    // PUSH1 3, JUMP, JUMPDEST
    const code = [_]u8{ 0x60, 0x03, 0x56, 0x5B };
    var bytecode = try BytecodeDefault.init(allocator, &code);
    defer bytecode.deinit();

    try testing.expect(bytecode.isValidJumpDest(3) == true);
}

test "Invalid jump - jumping to non-JUMPDEST opcode" {
    const allocator = testing.allocator;

    // This test reproduces the bug from 15_test.zig where we jump to position 37
    // instead of position 36 where the JUMPDEST is located
    // PUSH32 value (33 bytes total), PUSH1 37, JUMP, JUMPDEST (at 36), ISZERO (at 37)
    var code = std.ArrayList(u8).empty;
    defer code.deinit(allocator);

    // PUSH32 with value 0
    try code.append(allocator, 0x7F); // PUSH32 opcode
    try code.appendNTimes(allocator, 0x00, 32); // 32 zero bytes

    // PUSH1 37 - incorrect jump destination (should be 36)
    try code.append(allocator, 0x60); // PUSH1
    try code.append(allocator, 37); // Jump to position 37 (ISZERO) instead of 36 (JUMPDEST)

    // JUMP
    try code.append(allocator, 0x56);

    // JUMPDEST at position 36
    try code.append(allocator, 0x5B);

    // ISZERO at position 37
    try code.append(allocator, 0x15);

    // STOP
    try code.append(allocator, 0x00);

    // This bytecode is valid from a structural perspective (no truncated pushes)
    // but contains an invalid jump that should be caught at runtime
    var bytecode = try BytecodeDefault.init(allocator, code.items);
    defer bytecode.deinit();

    // Verify that position 36 is a valid JUMPDEST
    try testing.expect(bytecode.isValidJumpDest(36) == true);

    // Verify that position 37 is NOT a valid JUMPDEST (it's an ISZERO opcode)
    try testing.expect(bytecode.isValidJumpDest(37) == false);

    // The bytecode itself is valid - the invalid jump will be caught at runtime
    // This test documents that bytecode validation does NOT catch runtime jump errors
}

test "Valid jump - jumping to correct JUMPDEST" {
    const allocator = testing.allocator;

    // Same as above but with correct jump destination
    var code = std.ArrayList(u8).empty;
    defer code.deinit(allocator);

    // PUSH32 with value 0
    try code.append(allocator, 0x7F); // PUSH32 opcode
    try code.appendNTimes(allocator, 0x00, 32); // 32 zero bytes

    // PUSH1 36 - correct jump destination
    try code.append(allocator, 0x60); // PUSH1
    try code.append(allocator, 36); // Jump to position 36 (JUMPDEST)

    // JUMP
    try code.append(allocator, 0x56);

    // JUMPDEST at position 36
    try code.append(allocator, 0x5B);

    // ISZERO at position 37
    try code.append(allocator, 0x15);

    // STOP
    try code.append(allocator, 0x00);

    var bytecode = try BytecodeDefault.init(allocator, code.items);
    defer bytecode.deinit();

    // Verify that position 36 is a valid JUMPDEST
    try testing.expect(bytecode.isValidJumpDest(36) == true);

    // This is valid bytecode with a valid jump
}

test "Minimal repro - deployment bytecode with apparent truncated PUSH" {
    const allocator = testing.allocator;

    // Minimal case that triggers TruncatedPush
    // This simulates the end of deployment bytecode where a PUSH instruction
    // appears to be truncated but is actually part of the constructor return data
    const code = [_]u8{
        0x60, 0x80, // PUSH1 0x80
        0x60, 0x40, // PUSH1 0x40
        0x52, // MSTORE
        0x60, 0x97, // PUSH1 0x97 (size of runtime code)
        0x80, // DUP1
        0x60, 0x1a, // PUSH1 0x1a (offset in memory)
        0x5f, // PUSH0
        0x39, // CODECOPY
        0x5f, // PUSH0
        0xf3, // RETURN
        0xfe, // INVALID (start of runtime code)
        0x60, // PUSH1 without data: valid, pushes zero if ever executed
    };

    var bytecode = try BytecodeDefault.init(allocator, &code);
    defer bytecode.deinit();
    try testing.expectEqual(@as(usize, code.len), bytecode.len());
    try testing.expectEqual(@as(u256, 0), bytecode.pushValuePadded(code.len - 1, 1));
}

test "Deployment bytecode - actual ten-thousand-hashes fixture" {
    const allocator = testing.allocator;

    // First 32 bytes of the actual ten-thousand-hashes bytecode that's failing
    // This is deployment bytecode that ends with what looks like a truncated PUSH
    const code = [_]u8{
        0x60, 0x80, 0x60, 0x40, 0x52, 0x34, 0x80, 0x15,
        0x60, 0x0e, 0x57, 0x5f, 0x5f, 0xfd, 0x5b, 0x50,
        0x60, 0x97, 0x80, 0x60, 0x1a, 0x5f, 0x39, 0x5f,
        0xf3, 0xfe, // RETURN opcode followed by INVALID
        0x60, 0x80, 0x60, 0x40, 0x52, 0x34, // Start of runtime bytecode
        0x80, 0x15, 0x60, // This ends with 0x60 (PUSH1) without the data byte
    };

    // Code ending in an incomplete PUSH1 is valid EVM code.
    var bytecode = try BytecodeDefault.init(allocator, &code);
    defer bytecode.deinit();
    try testing.expectEqual(@as(usize, code.len), bytecode.len());
}

test "Iterator should not read past truncated PUSH32" {
    const allocator = testing.allocator;

    // PUSH32 with only 31 bytes of data (malformed)
    // Total: 1 byte opcode + 31 bytes data = 32 bytes (should be 33)
    var code = [_]u8{0x7F} ++ @as([31]u8, @splat(0x00)); // PUSH32 (truncated)

    var bytecode = try BytecodeDefault.init(allocator, &code);
    defer bytecode.deinit();
    var iter = bytecode.createIterator();
    const first = (try iter.next()).?;
    try testing.expectEqual(@as(u256, 0), first.push.value);
    // The iterator stops exactly at the end of the code.
    try testing.expectEqual(@as(usize, code.len), @as(usize, iter.pc));
    try testing.expect((try iter.next()) == null);
}

test "Deployment vs Runtime bytecode handling" {
    const allocator = testing.allocator;

    // Simplified deployment bytecode that deploys a simple runtime code
    // Constructor bytecode that returns runtime bytecode
    const deployment_code = [_]u8{
        // Constructor code
        0x60, 0x04, // PUSH1 0x04 (size of runtime code)
        0x80, // DUP1
        0x60, 0x0c, // PUSH1 0x0c (offset of runtime code)
        0x5f, // PUSH0 (destination in memory)
        0x39, // CODECOPY
        0x5f, // PUSH0 (offset in memory)
        0xf3, // RETURN
        // Runtime code (what gets deployed)
        0x60, 0x42, // PUSH1 0x42
        0x60, 0x00, // PUSH1 0x00
        0x55, // SSTORE
        0x00, // STOP
    };

    // This should work because it's complete deployment bytecode
    var bytecode = try BytecodeDefault.init(allocator, &deployment_code);
    defer bytecode.deinit();

    // The bytecode init detects deployment pattern and uses full code
    try testing.expect(bytecode.runtime_code.len == deployment_code.len);
}

test "Bytecode with Solidity metadata - ipfs format" {
    const allocator = testing.allocator;

    // Real bytecode pattern with IPFS metadata
    const code_with_metadata = [_]u8{
        // Some valid bytecode
        0x60, 0x80, // PUSH1 0x80
        0x60, 0x40, // PUSH1 0x40
        0x52, // MSTORE
        0x00, // STOP
        // IPFS metadata (CBOR encoded)
        0xa2, // CBOR map with 2 entries
        0x64, // string of length 4
        0x69, 0x70, 0x66, 0x73, // "ipfs"
        0x58, 0x22, // bytes of length 34
        // 34 bytes of IPFS hash would follow...
        0x12, 0x20, // multihash: SHA256
    } ++ @as([32]u8, @splat(0xAA)) ++ // 32 bytes of hash data
        [_]u8{
            0x64, // string of length 4
            0x73, 0x6f, 0x6c, 0x63, // "solc"
            0x43, // bytes of length 3
            0x00, 0x08, 0x13, // version 0.8.19
        };

    var bytecode = try BytecodeDefault.init(allocator, &code_with_metadata);
    defer bytecode.deinit();

    // Metadata is ordinary code to the EVM: nothing is trimmed.
    try testing.expectEqual(code_with_metadata.len, bytecode.runtime_code.len);
    try testing.expectEqualSlices(u8, &code_with_metadata, bytecode.runtime_code);
}

test "Bytecode with Solidity metadata - bzzr format" {
    const allocator = testing.allocator;

    // Older Solidity versions use bzzr0 or bzzr1 format
    const code_with_metadata = [_]u8{
        // Some valid bytecode
        0x60, 0x01, // PUSH1 0x01
        0x60, 0x02, // PUSH1 0x02
        0x01, // ADD
        0x00, // STOP
        // bzzr metadata (CBOR encoded)
        0xa1, // CBOR map with 1 entry
        0x65, // string of length 5
        0x62, 0x7a, 0x7a, 0x72, 0x30, // "bzzr0"
        0x58, 0x20, // bytes of length 32
    } ++ @as([32]u8, @splat(0xBB)); // 32 bytes of swarm hash

    var bytecode = try BytecodeDefault.init(allocator, &code_with_metadata);
    defer bytecode.deinit();

    // Metadata is ordinary code to the EVM: nothing is trimmed.
    try testing.expectEqual(code_with_metadata.len, bytecode.runtime_code.len);
    try testing.expectEqualSlices(u8, &code_with_metadata, bytecode.runtime_code);
}

test "Bytecode without metadata should remain unchanged" {
    const allocator = testing.allocator;

    // Bytecode without any metadata
    const clean_code = [_]u8{
        0x60, 0x80, // PUSH1 0x80
        0x60, 0x40, // PUSH1 0x40
        0x52, // MSTORE
        0x34, // CALLVALUE
        0x80, // DUP1
        0x15, // ISZERO
        0x60, 0x0e, // PUSH1 0x0e
        0x57, // JUMPI
        0x00, // STOP
    };

    var bytecode = try BytecodeDefault.init(allocator, &clean_code);
    defer bytecode.deinit();

    // Should not modify bytecode without metadata
    try testing.expectEqual(clean_code.len, bytecode.runtime_code.len);
    try testing.expectEqualSlices(u8, &clean_code, bytecode.runtime_code);
}
