//! Tier 0: the cold baseline interpreter.
//!
//! Code runs here until its blocks are published in Tier 1. The interpreter executes
//! raw bytecode on the frame's pooled stack and memory, so a cold call pays nothing
//! per byte of code it does not execute.
//!
//! Consensus rules live in one place. The interpreter owns only the instructions
//! whose semantics are a stack shuffle or one word operation (PUSH, DUP, SWAP, POP,
//! the simple arithmetic, comparison and bitwise opcodes, JUMP, JUMPI, JUMPDEST, PC,
//! GAS). Every other instruction runs the Tier 1 handler itself (`delegate`): the
//! handler is entered on a two-item schedule whose second item hands control back.
//! Static gas comes from the table the schedule builder charges blocks from
//! (`OPCODE_INFO` through `fork_gas.staticGas`), and the same predicate decides which
//! bytes are instructions on the configured fork.
//!
//! Tier 0 charges static gas and checks stack bounds per instruction; Tier 1 does
//! both per basic block. The two agree on every outcome: an exceptional halt
//! consumes all gas and reverts the frame whichever instruction of a block detects
//! it, and the instructions that observe gas (GAS, CALL*, CREATE*, SSTORE) end
//! their Tier 1 block.
//!
//! JUMPDEST analysis is lazy. Nothing is scanned until the first JUMP or JUMPI, and
//! then only the code up to the jump target (`JumpDests`).
//!
//! The interpreter is also the driver of Tier 1 by basic block (`BlockSchedule`). It
//! reports every block entry to the code's schedule: the first visit of a block runs
//! here, the second runs here once more while the schedule derives and publishes the
//! block's Tier 1 items, and from the third on the published block runs. A published
//! block that reaches a block which is not ready leaves back to this loop, at a block
//! entry, so each block's static gas is charged by exactly one tier per visit. A loop
//! counts its visits inside one call, so no separate on-stack replacement exists.
const std = @import("std");
const opcode_data = @import("../opcodes/opcode_data.zig");
const Opcode = opcode_data.Opcode;
const fork_gas = @import("fork_gas.zig");
const handler_abi = @import("../preprocessor/handler_abi.zig");
const block_schedule = @import("block_schedule.zig");

/// Largest code whose JUMPDEST bitmap fits the interpreter's own stack buffer: the
/// EIP-170 contract size limit.
pub const inline_bitmap_code_len = 24576;
/// Bytes of the inline JUMPDEST bitmap, one bit per code byte.
pub const inline_bitmap_bytes = inline_bitmap_code_len / 8;

/// Bytes each opcode's instruction occupies: PUSH1..PUSH32 carry 1..32 immediates.
const instruction_len: [256]u8 = table: {
    var lengths: [256]u8 = @splat(1);
    for (0x60..0x80) |opcode| lengths[opcode] = @intCast(opcode - 0x5F + 1);
    break :table lengths;
};

/// Lazily validated JUMPDESTs of one code, one bit per code byte.
///
/// A 0x5B byte is a JUMPDEST unless it is PUSH data, and whether a byte is PUSH data
/// depends on how the code before it decodes. Decoding the whole prefix costs time
/// proportional to the code, which a cold call that makes a few jumps should not pay.
/// A jump target is therefore validated locally:
///
/// 1. `provablyStartsInstruction` finds a position at or just below the target that
///    is an instruction boundary whatever precedes it: no byte in the 32 before it is
///    a PUSH long enough to cover it.
/// 2. Decoding forward from that boundary either lands exactly on the target (it
///    starts an instruction) or steps over it (it is PUSH data).
///
/// Validated targets are remembered in `bits`. When no provable boundary lies within
/// `sync_search_limit` bytes below a target (code dense in wide PUSH bytes), the
/// prefix scan `scanThrough` decides instead. `scanned` is an instruction boundary:
/// every JUMPDEST below it has its bit set, so the prefix is decoded at most once
/// and the work of all lookups is bounded by the code length.
///
/// The set holds no reference to the code: every call names it. One set then serves
/// every frame that runs the same code, whichever copy of the bytes a frame holds.
pub const JumpDests = struct {
    bits: []u8,
    scanned: usize = 0,

    /// Positions tried below a target before falling back to the prefix scan.
    pub const sync_search_limit = 64;

    /// Number of bitmap bytes `code_len` code bytes need.
    pub fn bitmapLen(code_len: usize) usize {
        return code_len / 8 + 1;
    }

    /// An empty set for code of `code_len` bytes. `bits` holds at least
    /// `bitmapLen(code_len)` bytes.
    pub fn init(code_len: usize, bits: []u8) JumpDests {
        const used = bits[0..bitmapLen(code_len)];
        @memset(used, 0);
        return .{ .bits = used };
    }

    inline fn isMarked(self: *const JumpDests, pc: usize) bool {
        return self.bits[pc >> 3] & (@as(u8, 1) << @as(u3, @intCast(pc & 7))) != 0;
    }

    inline fn mark(self: *JumpDests, pc: usize) void {
        self.bits[pc >> 3] |= @as(u8, 1) << @as(u3, @intCast(pc & 7));
    }

    const Window = @Vector(32, u8);
    /// For window index `j`, the byte sits `32 - j` positions before the position
    /// under test and covers it when it is PUSHn with `n >= 32 - j`, that is a byte
    /// in `0x5F + (32 - j) ..= 0x7F`.
    const cover_first: Window = table: {
        var first: [32]u8 = undefined;
        for (&first, 0..) |*byte, j| byte.* = 0x5F + (32 - j);
        break :table first;
    };
    const cover_span: Window = table: {
        var span: [32]u8 = undefined;
        for (&span, 0..) |*byte, j| byte.* = j;
        break :table span;
    };

    /// True when `pc` starts an instruction whatever the code before it is: none of
    /// the up to 32 bytes before it is a PUSH opcode byte whose immediate would
    /// reach `pc`. A byte that is PUSH data lies within the immediate of a PUSH
    /// opcode at most 32 bytes before it, so a position no such byte can cover is
    /// not data. False says nothing: the position may still start an instruction.
    pub fn provablyStartsInstruction(code: []const u8, pc: usize) bool {
        if (pc >= 32) {
            const window: Window = code[pc - 32 ..][0..32].*;
            return !@reduce(.Or, (window -% cover_first) <= cover_span);
        }
        var distance: usize = 1;
        while (distance <= pc) : (distance += 1) {
            const byte = code[pc - distance];
            if (byte >= 0x5F + distance and byte <= 0x7F) return false;
        }
        return true;
    }

    /// Decode instructions until the boundary is past `target`, recording every
    /// JUMPDEST. Every step moves `scanned` forward, so the loop ends after at most
    /// `code.len` steps.
    fn scanThrough(self: *JumpDests, code: []const u8, target: usize) void {
        var pc = self.scanned;
        while (pc <= target and pc < code.len) {
            const opcode = code[pc];
            if (opcode == 0x5B) self.mark(pc);
            pc += instruction_len[opcode];
        }
        self.scanned = pc;
    }

    /// True when `target` is a JUMPDEST instruction of `code` (not a 0x5B byte of
    /// PUSH data). `code` is the code the set was made for, on every call.
    pub fn contains(self: *JumpDests, code: []const u8, target: usize) bool {
        if (target >= code.len) return false;
        if (code[target] != 0x5B) return false;
        if (self.isMarked(target)) return true;
        // Below the scanned prefix every JUMPDEST is marked.
        if (target < self.scanned) return false;

        // Position 0 always starts an instruction, so `boundary` never wraps.
        var boundary = target;
        var tries: usize = 0;
        while (!provablyStartsInstruction(code, boundary)) : (boundary -= 1) {
            if (tries == sync_search_limit) {
                self.scanThrough(code, target);
                return self.isMarked(target);
            }
            tries += 1;
        }
        var pc = boundary;
        while (pc < target) pc += instruction_len[code[pc]];
        if (pc != target) return false;
        self.mark(target);
        return true;
    }
};

/// `BytecodeType` is the EVM's `Bytecode` specialization (fork, fusion setting): the
/// block schedule derives Tier 1 items with it, and its block rules are the ones
/// this interpreter reports block entries by.
pub fn BaselineInterpreter(comptime FrameType: type, comptime BytecodeType: type) type {
    return struct {
        const Item = FrameType.Dispatch.Item;
        const Word = FrameType.WordType;
        const Gas = FrameType.GasType;
        const ExitCode = handler_abi.ExitCode;
        const hardfork = FrameType.config.hardfork;
        const stack_capacity: usize = FrameType.Stack.stack_capacity;
        const Iterator = BytecodeType.Iterator;

        /// The Tier 1 schedule this interpreter builds block by block.
        pub const Blocks = block_schedule.BlockSchedule(FrameType, BytecodeType);

        /// True when this frame configuration can run in Tier 0. Without gas checks
        /// (a Debug-only setting) gas no longer bounds the loop, and the inline
        /// instructions are written for 256-bit words.
        pub const supported = Word == u256 and !FrameType.gas_checks_disabled;

        /// How the frame stopped.
        pub const Outcome = union(enum) {
            /// The frame ended. `frame.stack` and `frame.gas_remaining` are current.
            exit: ExitCode,
            /// A block could not be published: the host is out of memory, or the
            /// analysis broke one of its own invariants. Not an EVM outcome.
            fault: Blocks.Error,
        };

        /// What the interpreter needs to know about one opcode byte before it runs.
        const OpInfo = struct {
            /// Static gas on the configured fork.
            gas: u32,
            /// Stack items the instruction reads.
            need: u8,
            /// Stack items it adds on top of the height it started with (0 or 1).
            grow: u8,
            /// The byte does not continue the block it is met in: it is not an
            /// instruction on the configured fork (`invalid`), or it is a JUMPDEST,
            /// which starts the next block.
            boundary: bool,
            /// Not an instruction on the configured fork: halts and consumes all gas.
            invalid: bool,
            /// Execution continues at the next instruction in a new block.
            ends_block: bool,
        };

        /// One entry per opcode byte. The static gas and the `invalid` predicate are
        /// the ones the schedule builders charge and end blocks with.
        const op_table: [256]OpInfo = table: {
            @setEvalBranchQuota(200_000);
            var entries: [256]OpInfo = undefined;
            for (&entries, 0..) |*entry, byte| {
                const opcode: u8 = @intCast(byte);
                const info = opcode_data.OPCODE_INFO[opcode];
                const invalid = std.enums.fromInt(Opcode, opcode) == null or
                    !fork_gas.isOpcodeDefined(hardfork, opcode) or
                    opcode == 0xF6 or opcode == 0xF7 or opcode == 0xFE;
                const inputs: u8 = info.stack_inputs;
                const outputs: u8 = info.stack_outputs;
                var need: u8 = inputs;
                var grow: u8 = if (outputs > inputs) outputs - inputs else 0;
                if (opcode >= 0x60 and opcode <= 0x7F) {
                    need = 0;
                    grow = 1;
                } else if (opcode >= 0x80 and opcode <= 0x8F) {
                    need = opcode - 0x80 + 1;
                    grow = 1;
                } else if (opcode >= 0x90 and opcode <= 0x9F) {
                    need = opcode - 0x90 + 2;
                    grow = 0;
                }
                entry.* = .{
                    .gas = @intCast(fork_gas.staticGas(hardfork, opcode, info.gas_cost)),
                    .need = need,
                    .grow = grow,
                    .boundary = invalid or opcode == 0x5B,
                    .invalid = invalid,
                    .ends_block = Iterator.endsBlockWithFallthrough(opcode),
                };
            }
            break :table entries;
        };

        comptime {
            @setEvalBranchQuota(20_000);
            for (op_table, 0..) |entry, byte| {
                if (entry.grow > 1) @compileError("an EVM instruction grows the stack by at most one item");
                // Both tiers must cut code into the same blocks.
                if (entry.invalid != Iterator.halts_as_invalid[byte]) {
                    @compileError("Tier 0 and the schedule builders disagree on which opcodes are invalid");
                }
            }
        }

        /// Static gas of a JUMPDEST, which its block charges.
        const jumpdest_gas: Gas = @intCast(op_table[0x5B].gas);

        /// Second item of the two-item schedule a delegated instruction runs on.
        /// The Tier 1 handler tail-calls it as its "next instruction". It writes the
        /// register state back to the frame and records its own cursor in
        /// `frame.dispatch`, which is how `delegate` tells "the instruction
        /// finished" from "the handler ended the frame".
        fn landing(
            frame: *FrameType,
            cursor: [*]const Item,
            sp: [*]Word,
            gas: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            handler_abi.spill(Word, &sp[0], handler_abi.fromLimbs(Word, t0, t1, t2, t3));
            frame.stack.stack_ptr = sp;
            frame.gas_remaining = gas;
            frame.dispatch = .{ .cursor = cursor };
            return .stop;
        }

        /// The immediate of the PUSH at `pc` with `size` immediate bytes. Bytes past
        /// the end of the code read as zero.
        inline fn pushValue(code: []const u8, pc: usize, size: usize) Word {
            // A whole word of code follows the opcode: read it at once and drop
            // the bytes past the immediate. `size` is 2 to 32 here.
            if (code.len >= 33 and pc < code.len - 32) {
                const word = std.mem.readInt(u256, code[pc + 1 ..][0..32], .big);
                return word >> @intCast((32 - size) * 8);
            }
            var bytes: [32]u8 = @splat(0);
            const available = @min(size, code.len - pc - 1);
            @memcpy(bytes[32 - size ..][0..available], code[pc + 1 ..][0..available]);
            return std.mem.readInt(u256, &bytes, .big);
        }

        inline fn finish(frame: *FrameType, sp: [*]Word, gas: Gas, code: ExitCode) Outcome {
            frame.stack.stack_ptr = sp;
            frame.gas_remaining = gas;
            return .{ .exit = code };
        }

        /// Run `code` in `frame` until the frame ends.
        ///
        /// `blocks` is the code's block schedule and `emit` the buffer its emissions
        /// use. With a schedule, every block entry is reported to it and published
        /// blocks run in Tier 1 (see `BlockSchedule`). Without one the whole frame
        /// is interpreted here and nothing is translated.
        ///
        /// Without a schedule the interpreter makes no heap allocation for code up
        /// to `inline_bitmap_code_len` bytes; longer code takes its JUMPDEST bitmap
        /// from `scratch` on the first jump. With a schedule the bitmap is the
        /// schedule's.
        pub fn execute(
            frame: *FrameType,
            code: []const u8,
            blocks: ?*Blocks,
            emit: *Blocks.Scratch,
            scratch: std.mem.Allocator,
        ) Outcome {
            return executeInternal(frame, code, blocks, emit, scratch, null);
        }

        /// Resume a frame that entered Tier 1 directly on a warm block schedule and
        /// left at an unlinked exit `left`.
        pub fn executeFrom(
            frame: *FrameType,
            code: []const u8,
            blocks: *Blocks,
            emit: *Blocks.Scratch,
            scratch: std.mem.Allocator,
            left: Blocks.Exit,
        ) Outcome {
            return executeInternal(frame, code, blocks, emit, scratch, left);
        }

        fn executeInternal(
            frame: *FrameType,
            code: []const u8,
            blocks: ?*Blocks,
            emit: *Blocks.Scratch,
            scratch: std.mem.Allocator,
            initial_exit: ?Blocks.Exit,
        ) Outcome {
            comptime if (!supported) @compileError("this frame configuration cannot run in Tier 0");
            const evm = frame.getEvm();
            frame.database = @ptrCast(evm.database);
            frame.code = code;
            frame.blocks = if (blocks) |schedule| @ptrCast(schedule) else null;

            const base: [*]Word = @as([*]Word, frame.stack.buf_ptr) + stack_capacity;
            const limit: [*]Word = frame.stack.buf_ptr;
            var sp: [*]Word = frame.stack.stack_ptr;
            var gas: Gas = frame.gas_remaining;
            var pc: usize = 0;

            var bridge: [2]Item = .{ .{ .opcode_handler = &landing }, .{ .opcode_handler = &landing } };
            const bridge_cursor: [*]const Item = &bridge;

            var inline_bits: [inline_bitmap_bytes + 1]u8 = undefined;
            var own_jumpdests: ?JumpDests = null;

            var pending_exit = initial_exit;

            // Every pass starts at a block entry: PC 0, a validated jump target, a
            // JUMPDEST reached from the instruction before it, or the instruction
            // after one that ends its block by falling through.
            entry: while (true) {
                if (blocks) |schedule| {
                    var ready: ?[*]const Item = null;
                    if (pending_exit) |left| {
                        pending_exit = null;
                        if (left.kind != .fall) {
                            const target = std.math.cast(usize, left.pc) orelse code.len;
                            if (!schedule.jumpdests.contains(code, target)) return finish(frame, sp, gas, .invalid_jump);
                        }
                        pc = @intCast(left.pc);
                        if (pc >= code.len) return finish(frame, sp, gas, .stop);
                        ready = schedule.visit(emit, code, pc) catch |err| return .{ .fault = err };
                        if (ready) |target_head| schedule.link(left, target_head);
                    } else {
                        if (pc >= code.len) return finish(frame, sp, gas, .stop);
                        ready = schedule.visit(emit, code, pc) catch |err| return .{ .fault = err };
                    }
                    // Tier 1: run published blocks until the frame ends or the
                    // chain leaves at a block that is not ready.
                    while (ready) |head| {
                        frame.stack.stack_ptr = sp;
                        frame.gas_remaining = gas;
                        const code_exit = handler_abi.enter(FrameType, frame, head);
                        const left = schedule.takeExit() orelse return .{ .exit = code_exit };
                        sp = frame.stack.stack_ptr;
                        gas = frame.gas_remaining;
                        // A jump names its target, and only a JUMPDEST is one.
                        if (left.kind != .fall) {
                            const target = std.math.cast(usize, left.pc) orelse code.len;
                            if (!schedule.jumpdests.contains(code, target)) return finish(frame, sp, gas, .invalid_jump);
                        }
                        pc = @intCast(left.pc);
                        ready = schedule.visit(emit, code, pc) catch |err| return .{ .fault = err };
                        if (ready) |target_head| schedule.link(left, target_head);
                    }
                } else {
                    if (pc >= code.len) return finish(frame, sp, gas, .stop);
                }

                // Tier 0 interprets the block that starts at `pc`. A JUMPDEST there
                // heads it.
                if (code[pc] == 0x5B) {
                    gas -= jumpdest_gas;
                    if (gas < 0) return finish(frame, sp, 0, .out_of_gas);
                    pc += 1;
                }

                // Every iteration ends the frame or the block, or charges an
                // instruction with a positive cost; the zero-cost instructions (STOP,
                // SSTORE and SELFDESTRUCT on some forks) end the frame, end the block
                // or charge dynamically. Gas bounds the loop.
                while (true) {
                    if (pc >= code.len) return finish(frame, sp, gas, .stop);
                    const opcode = code[pc];
                    const info = op_table[opcode];
                    if (info.boundary) {
                        if (info.invalid) return finish(frame, sp, 0, .invalid_opcode);
                        // A JUMPDEST reached from the instruction before it starts
                        // the next block, which charges it.
                        continue :entry;
                    }

                    gas -= @as(Gas, @intCast(info.gas));
                    if (gas < 0) return finish(frame, sp, 0, .out_of_gas);
                    const size = (@intFromPtr(base) - @intFromPtr(sp)) / @sizeOf(Word);
                    if (size < info.need) return finish(frame, sp, gas, .stack_underflow);
                    if (info.grow != 0 and @intFromPtr(sp) <= @intFromPtr(limit)) return finish(frame, sp, gas, .stack_overflow);

                    switch (opcode) {
                        0x01 => { // ADD
                            sp[1] = sp[0] +% sp[1];
                            sp += 1;
                        },
                        0x02 => { // MUL
                            sp[1] = sp[0] *% sp[1];
                            sp += 1;
                        },
                        0x03 => { // SUB
                            sp[1] = sp[0] -% sp[1];
                            sp += 1;
                        },
                        0x10 => { // LT
                            sp[1] = @intFromBool(sp[0] < sp[1]);
                            sp += 1;
                        },
                        0x11 => { // GT
                            sp[1] = @intFromBool(sp[0] > sp[1]);
                            sp += 1;
                        },
                        0x14 => { // EQ
                            sp[1] = @intFromBool(sp[0] == sp[1]);
                            sp += 1;
                        },
                        0x15 => sp[0] = @intFromBool(sp[0] == 0), // ISZERO
                        0x16 => { // AND
                            sp[1] = sp[0] & sp[1];
                            sp += 1;
                        },
                        0x17 => { // OR
                            sp[1] = sp[0] | sp[1];
                            sp += 1;
                        },
                        0x18 => { // XOR
                            sp[1] = sp[0] ^ sp[1];
                            sp += 1;
                        },
                        0x19 => sp[0] = ~sp[0], // NOT
                        0x1B => { // SHL: shift on top, value below
                            const shift = sp[0];
                            sp[1] = if (shift >= 256) 0 else sp[1] << @as(u8, @intCast(shift));
                            sp += 1;
                        },
                        0x1C => { // SHR
                            const shift = sp[0];
                            sp[1] = if (shift >= 256) 0 else sp[1] >> @as(u8, @intCast(shift));
                            sp += 1;
                        },
                        0x50 => sp += 1, // POP
                        0x56, 0x57 => { // JUMP, JUMPI
                            const dest = sp[0];
                            if (opcode == 0x57) {
                                const condition = sp[1];
                                sp += 2;
                                if (condition == 0) {
                                    // Not taken: the next instruction starts a block.
                                    pc += 1;
                                    continue :entry;
                                }
                            } else {
                                sp += 1;
                            }
                            if (dest >= code.len) return finish(frame, sp, gas, .invalid_jump);
                            const target: usize = @intCast(dest);
                            const valid = if (blocks) |schedule| schedule.jumpdests.contains(code, target) else valid: {
                                if (own_jumpdests == null) {
                                    const needed = JumpDests.bitmapLen(code.len);
                                    const bits: []u8 = if (needed <= inline_bits.len)
                                        &inline_bits
                                    else
                                        scratch.alloc(u8, needed) catch return finish(frame, sp, gas, .allocation_error);
                                    own_jumpdests = JumpDests.init(code.len, bits);
                                }
                                break :valid own_jumpdests.?.contains(code, target);
                            };
                            if (!valid) return finish(frame, sp, gas, .invalid_jump);
                            pc = target;
                            continue :entry;
                        },
                        0x58 => { // PC
                            sp -= 1;
                            sp[0] = pc;
                        },
                        0x5A => { // GAS: what is left after this instruction's own charge
                            sp -= 1;
                            sp[0] = @as(u64, @intCast(gas));
                        },
                        0x5F => { // PUSH0
                            sp -= 1;
                            sp[0] = 0;
                        },
                        0x60 => { // PUSH1
                            sp -= 1;
                            sp[0] = if (pc + 1 < code.len) code[pc + 1] else 0;
                            pc += 2;
                            continue;
                        },
                        0x61...0x7F => { // PUSH2..PUSH32
                            const push_size: usize = opcode - 0x5F;
                            sp -= 1;
                            sp[0] = pushValue(code, pc, push_size);
                            pc += 1 + push_size;
                            continue;
                        },
                        0x80...0x8F => { // DUP1..DUP16
                            const value = sp[opcode - 0x80];
                            sp -= 1;
                            sp[0] = value;
                        },
                        0x90...0x9F => { // SWAP1..SWAP16
                            const depth: usize = opcode - 0x90 + 1;
                            const top = sp[0];
                            sp[0] = sp[depth];
                            sp[depth] = top;
                        },
                        else => {
                            // The Tier 1 handler runs the instruction: dynamic gas, memory,
                            // host access and every fork rule are its own.
                            bridge[0] = .{ .opcode_handler = FrameType.opcode_handlers[opcode] };
                            frame.stack.stack_ptr = sp;
                            frame.gas_remaining = gas;
                            frame.dispatch = .{ .cursor = bridge_cursor };
                            const code_exit = handler_abi.enter(FrameType, frame, bridge_cursor);
                            if (frame.dispatch.cursor != bridge_cursor + 1) return .{ .exit = code_exit };
                            sp = frame.stack.stack_ptr;
                            gas = frame.gas_remaining;
                        },
                    }
                    pc += 1;
                    // GAS, SSTORE, CALL* and CREATE* end their block.
                    if (info.ends_block) continue :entry;
                }
            }
        }
    };
}

const testing = std.testing;

/// Every JUMPDEST of `code` by decoding it from the start: the definition.
fn referenceJumpDests(code: []const u8, expected: []bool) void {
    @memset(expected, false);
    var pc: usize = 0;
    while (pc < code.len) {
        const opcode = code[pc];
        if (opcode == 0x5B) expected[pc] = true;
        pc += if (opcode >= 0x60 and opcode <= 0x7F) @as(usize, opcode - 0x5F) + 1 else 1;
    }
}

test "JumpDests: PUSH data is not a destination and nothing is scanned up front" {
    // JUMPDEST, PUSH2 5B 5B, JUMPDEST, PUSH1 (truncated)
    const code = [_]u8{ 0x5B, 0x61, 0x5B, 0x5B, 0x5B, 0x60 };
    var bits: [JumpDests.bitmapLen(code.len)]u8 = undefined;
    var set = JumpDests.init(code.len, &bits);
    try testing.expect(set.contains(&code, 0));
    try testing.expect(!set.contains(&code, 2));
    try testing.expect(!set.contains(&code, 3));
    try testing.expect(set.contains(&code, 4));
    try testing.expect(!set.contains(&code, 5));
    try testing.expect(!set.contains(&code, 6));
    try testing.expect(!set.contains(&code, std.math.maxInt(usize)));
    // Local validation decided all of them: the prefix scan never ran.
    try testing.expectEqual(@as(usize, 0), set.scanned);
}

test "JumpDests: a provable boundary is always an instruction start" {
    var prng = std.Random.DefaultPrng.init(0x0B5E_55ED);
    const random = prng.random();
    var code: [1024]u8 = undefined;
    var starts: [code.len]bool = undefined;
    var round: usize = 0;
    while (round < 200) : (round += 1) {
        // Half the bytes are PUSH opcodes of every width.
        for (&code) |*byte| byte.* = if (random.boolean()) random.intRangeAtMost(u8, 0x5F, 0x7F) else random.int(u8);
        @memset(&starts, false);
        var pc: usize = 0;
        while (pc < code.len) {
            starts[pc] = true;
            pc += instruction_len[code[pc]];
        }
        for (0..code.len) |position| {
            if (JumpDests.provablyStartsInstruction(&code, position)) try testing.expect(starts[position]);
        }
    }
    try testing.expect(JumpDests.provablyStartsInstruction(&code, 0));
}

test "JumpDests: agrees with a full decode on generated code, in any query order" {
    var prng = std.Random.DefaultPrng.init(0x7143_5230);
    const random = prng.random();
    var code: [3000]u8 = undefined;
    var bits: [JumpDests.bitmapLen(code.len)]u8 = undefined;
    var expected: [code.len]bool = undefined;
    var round: usize = 0;
    while (round < 120) : (round += 1) {
        // Three mixes: ordinary code, code dense in wide PUSH bytes (no provable
        // boundary nearby, so the prefix scan decides), and JUMPDEST-heavy code.
        for (&code) |*byte| {
            byte.* = switch (round % 3) {
                0 => if (random.uintLessThan(u8, 4) == 0) 0x5B else random.int(u8),
                1 => if (random.uintLessThan(u8, 3) == 0) 0x5B else random.intRangeAtMost(u8, 0x70, 0x7F),
                else => if (random.boolean()) 0x5B else random.intRangeAtMost(u8, 0x5F, 0x62),
            };
        }
        referenceJumpDests(&code, &expected);
        var set = JumpDests.init(code.len, &bits);
        // A scattered order puts queries below and above the scanned prefix, and
        // every position is asked twice (the second time from the bitmap).
        var query: usize = 0;
        while (query < 2 * code.len) : (query += 1) {
            const target = (query * 977) % code.len;
            try testing.expectEqual(expected[target], set.contains(&code, target));
        }
        try testing.expect(set.scanned <= code.len + 32);
    }
}
