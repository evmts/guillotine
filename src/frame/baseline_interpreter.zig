//! Tier 0: the cold baseline interpreter.
//!
//! A contract that misses the dispatch cache runs here on its first call. The
//! interpreter executes raw bytecode on the frame's pooled stack and memory and
//! builds no dispatch schedule, so a cold call pays nothing per byte of code it does
//! not execute.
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
//! A backward jump taken after the frame has executed `osr_gas` of static gas in
//! Tier 0 ends it with `Outcome.promote`. Static gas measures instructions
//! interpreted here: dynamic charges (SSTORE, cold access, memory) and gas spent by
//! callees say nothing about how hot this code is. The caller builds the Tier 1 schedule and continues at the
//! target JUMPDEST with `resumeAt` (on-stack replacement). The JUMPDEST is not yet
//! charged at that point: its Tier 1 handler charges its block.
const std = @import("std");
const opcode_data = @import("../opcodes/opcode_data.zig");
const Opcode = opcode_data.Opcode;
const fork_gas = @import("fork_gas.zig");
const handler_abi = @import("../preprocessor/handler_abi.zig");
const verified_ops = @import("../core/verified_ops.zig");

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
pub const JumpDests = struct {
    code: []const u8,
    bits: []u8,
    scanned: usize = 0,

    /// Positions tried below a target before falling back to the prefix scan.
    pub const sync_search_limit = 64;

    /// Number of bitmap bytes `code_len` code bytes need.
    pub fn bitmapLen(code_len: usize) usize {
        return code_len / 8 + 1;
    }

    /// A set over `code`. `bits` holds at least `bitmapLen(code.len)` bytes.
    pub fn init(code: []const u8, bits: []u8) JumpDests {
        const used = bits[0..bitmapLen(code.len)];
        @memset(used, 0);
        return .{ .code = code, .bits = used };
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
    fn scanThrough(self: *JumpDests, target: usize) void {
        const code = self.code;
        var pc = self.scanned;
        while (pc <= target and pc < code.len) {
            const opcode = code[pc];
            if (opcode == 0x5B) self.mark(pc);
            pc += instruction_len[opcode];
        }
        self.scanned = pc;
    }

    /// True when `target` is a JUMPDEST instruction (not a 0x5B byte of PUSH data).
    pub fn contains(self: *JumpDests, target: usize) bool {
        const code = self.code;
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
                self.scanThrough(target);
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

pub fn BaselineInterpreter(comptime FrameType: type) type {
    return struct {
        const Item = FrameType.Dispatch.Item;
        const Word = FrameType.WordType;
        const Gas = FrameType.GasType;
        const ExitCode = handler_abi.ExitCode;
        const hardfork = FrameType.config.hardfork;
        const stack_capacity: usize = FrameType.Stack.stack_capacity;

        /// True when this frame configuration can run in Tier 0. Without gas checks
        /// (a Debug-only setting) gas no longer bounds the loop, and the inline
        /// instructions are written for 256-bit words.
        pub const supported = Word == u256 and !FrameType.gas_checks_disabled;

        /// How Tier 0 stopped.
        pub const Outcome = union(enum) {
            /// The frame ended. `frame.stack` and `frame.gas_remaining` are current.
            exit: ExitCode,
            /// A hot backward jump to the JUMPDEST at this PC. The jump is charged
            /// and its operands are popped; the JUMPDEST is not yet charged.
            /// Continue with `resumeAt`.
            promote: FrameType.PcType,
        };

        /// What the interpreter needs to know about one opcode byte before it runs.
        const OpInfo = struct {
            /// Static gas on the configured fork.
            gas: u32,
            /// Stack items the instruction reads.
            need: u8,
            /// Stack items it adds on top of the height it started with (0 or 1).
            grow: u8,
            /// Not an instruction on the configured fork: halts and consumes all gas.
            invalid: bool,
        };

        /// One entry per opcode byte. The static gas and the `invalid` predicate are
        /// the ones `Bytecode.Iterator.calculateBlockInfo` charges blocks with.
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
                    .invalid = invalid,
                };
            }
            break :table entries;
        };

        comptime {
            for (op_table) |entry| {
                if (entry.grow > 1) @compileError("an EVM instruction grows the stack by at most one item");
            }
        }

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

        /// Run `code` in `frame` until the frame ends or a hot backward jump asks
        /// for promotion. `osr_gas` is the static gas the frame must have executed
        /// here before a backward jump promotes; `null` never promotes.
        ///
        /// Makes no heap allocation for code up to `inline_bitmap_code_len` bytes.
        /// Longer code (init code, or a contract from before EIP-170) takes its
        /// JUMPDEST bitmap from `scratch` on the first jump.
        pub fn execute(frame: *FrameType, code: []const u8, osr_gas: ?u64, scratch: std.mem.Allocator) Outcome {
            comptime if (!supported) @compileError("this frame configuration cannot run in Tier 0");
            const evm = frame.getEvm();
            frame.database = @ptrCast(evm.database);
            frame.code = code;

            const base: [*]Word = @as([*]Word, frame.stack.buf_ptr) + stack_capacity;
            const limit: [*]Word = frame.stack.buf_ptr;
            var sp: [*]Word = frame.stack.stack_ptr;
            var gas: Gas = frame.gas_remaining;
            // Static gas of the instructions interpreted so far: the hotness measure.
            var interpreted: u64 = 0;
            var pc: usize = 0;

            var bridge: [2]Item = .{ .{ .opcode_handler = &landing }, .{ .opcode_handler = &landing } };
            const bridge_cursor: [*]const Item = &bridge;

            var inline_bits: [inline_bitmap_bytes + 1]u8 = undefined;
            var jumpdests: ?JumpDests = null;

            // Every iteration either ends the frame or charges an instruction with a
            // positive cost; the zero-cost instructions (STOP, SSTORE and SELFDESTRUCT
            // on some forks) end the frame or charge dynamically. Gas bounds the loop.
            while (true) {
                if (pc >= code.len) return finish(frame, sp, gas, .stop);
                const opcode = code[pc];
                const info = op_table[opcode];
                if (info.invalid) return finish(frame, sp, 0, .invalid_opcode);

                gas -= @as(Gas, @intCast(info.gas));
                interpreted += info.gas;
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
                                pc += 1;
                                continue;
                            }
                        } else {
                            sp += 1;
                        }
                        if (dest >= code.len) return finish(frame, sp, gas, .invalid_jump);
                        const target: usize = @intCast(dest);
                        if (jumpdests == null) {
                            const needed = JumpDests.bitmapLen(code.len);
                            const bits: []u8 = if (needed <= inline_bits.len)
                                &inline_bits
                            else
                                scratch.alloc(u8, needed) catch return finish(frame, sp, gas, .allocation_error);
                            jumpdests = JumpDests.init(code, bits);
                        }
                        if (!jumpdests.?.contains(target)) return finish(frame, sp, gas, .invalid_jump);
                        if (osr_gas) |threshold| {
                            if (target < pc and interpreted >= threshold and verified_ops.codeFitsPc(code.len, std.math.maxInt(FrameType.PcType))) {
                                if (std.math.cast(FrameType.PcType, target)) |target_pc| {
                                    frame.stack.stack_ptr = sp;
                                    frame.gas_remaining = gas;
                                    return .{ .promote = target_pc };
                                }
                            }
                        }
                        pc = target;
                        continue;
                    },
                    0x58 => { // PC
                        sp -= 1;
                        sp[0] = pc;
                    },
                    0x5A => { // GAS: what is left after this instruction's own charge
                        sp -= 1;
                        sp[0] = @as(u64, @intCast(gas));
                    },
                    0x5B => {}, // JUMPDEST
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
            }
        }

        /// Continue a promoted frame in Tier 1 at the JUMPDEST at `target_pc`, which
        /// `execute` reported with `Outcome.promote`. `schedule` is the code's Tier 1
        /// schedule and outlives the frame. The JUMPDEST handler charges and
        /// validates its block, so nothing is charged twice.
        pub fn resumeAt(
            frame: *FrameType,
            schedule: *const FrameType.Dispatch.DispatchSchedule,
            target_pc: FrameType.PcType,
        ) FrameType.Error {
            // `execute` validated the target against the code itself; a schedule
            // without it does not describe this code.
            const target = schedule.jump_table.findJumpTarget(target_pc) orelse return error.InvalidJump;
            frame.jump_table = &schedule.jump_table;
            frame.dispatch = .{ .cursor = target.cursor };
            return handler_abi.errorFromExit(FrameType.Error, handler_abi.enter(FrameType, frame, target.cursor));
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
    var set = JumpDests.init(&code, &bits);
    try testing.expect(set.contains(0));
    try testing.expect(!set.contains(2));
    try testing.expect(!set.contains(3));
    try testing.expect(set.contains(4));
    try testing.expect(!set.contains(5));
    try testing.expect(!set.contains(6));
    try testing.expect(!set.contains(std.math.maxInt(usize)));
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
        var set = JumpDests.init(&code, &bits);
        // A scattered order puts queries below and above the scanned prefix, and
        // every position is asked twice (the second time from the bitmap).
        var query: usize = 0;
        while (query < 2 * code.len) : (query += 1) {
            const target = (query * 977) % code.len;
            try testing.expectEqual(expected[target], set.contains(target));
        }
        try testing.expect(set.scanned <= code.len + 32);
    }
}
