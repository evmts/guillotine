//! Tier 0: the cold baseline interpreter.
//!
//! Code runs here until its blocks are published in Tier 1. The interpreter executes
//! raw bytecode on the frame's pooled stack and memory, so a cold call pays nothing
//! per byte of code it does not execute.
//!
//! Unseen cold calls execute in `tco_tier0.zig` — a `preserve_none` tail-call (TCO)
//! interpreter with top-of-stack cached in registers and lazy JUMPDEST validation —
//! without allocating a `BlockSchedule`. When a single backward-jump target loops 6+
//! times (or a contract reaches the cache admission threshold), execution promotes
//! into `BlockSchedule` (`executeWithSchedule`), which publishes hot blocks into Tier 1.
const std = @import("std");
const opcode_data = @import("../opcodes/opcode_data.zig");
const Opcode = opcode_data.Opcode;
const fork_gas = @import("fork_gas.zig");
const handler_abi = @import("../preprocessor/handler_abi.zig");
const block_schedule = @import("block_schedule.zig");
const wide_arith = @import("../core/wide_arith.zig");
const verified_ops = @import("../core/verified_ops.zig");
const memory_mod = @import("../memory/memory.zig");
const slot_hash = @import("../storage/slot_hash.zig");
const tco_tier0 = @import("tco_tier0.zig");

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

    /// True when `pc` starts an instruction whatever the code before it is.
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

    /// Decode instructions until the boundary is past `target`, recording every JUMPDEST.
    fn scanThrough(self: *JumpDests, code: []const u8, target: usize) void {
        var pc = self.scanned;
        while (pc <= target and pc < code.len) {
            const opcode = code[pc];
            if (opcode == 0x5B) self.mark(pc);
            pc += instruction_len[opcode];
        }
        self.scanned = pc;
    }

    pub const LocalResult = enum { valid, invalid, need_scan };

    /// Stateless local validation of a jump target without touching any bitmap.
    pub fn validateLocal(code: []const u8, target: usize) LocalResult {
        if (target >= code.len or code[target] != 0x5B) return .invalid;
        var boundary = target;
        var tries: usize = 0;
        while (!provablyStartsInstruction(code, boundary)) : (boundary -= 1) {
            if (tries == sync_search_limit) return .need_scan;
            tries += 1;
        }
        var pc = boundary;
        while (pc < target) pc += instruction_len[code[pc]];
        return if (pc == target) .valid else .invalid;
    }

    /// True when `target` is a JUMPDEST instruction of `code` (not a 0x5B byte of PUSH data).
    pub fn contains(self: *JumpDests, code: []const u8, target: usize) bool {
        if (target >= code.len) return false;
        if (code[target] != 0x5B) return false;
        if (self.isMarked(target)) return true;
        if (target < self.scanned) return false;

        switch (validateLocal(code, target)) {
            .valid => {
                self.mark(target);
                return true;
            },
            .invalid => return false,
            .need_scan => {
                self.scanThrough(code, target);
                return self.isMarked(target);
            },
        }
    }
};

/// `BytecodeType` is the EVM's `Bytecode` specialization (fork, fusion setting).
pub fn BaselineInterpreter(comptime FrameType: type, comptime BytecodeType: type) type {
    return struct {
        const Self = @This();
        const Item = FrameType.Dispatch.Item;
        const Word = FrameType.WordType;
        const Gas = FrameType.GasType;
        const ExitCode = handler_abi.ExitCode;
        const hardfork = FrameType.config.hardfork;
        const stack_capacity: usize = FrameType.Stack.stack_capacity;
        const Iterator = BytecodeType.Iterator;
        pub const inline_bitmap_bytes = @import("baseline_interpreter.zig").inline_bitmap_bytes;

        /// The Tier 1 schedule this interpreter builds block by block.
        pub const Blocks = block_schedule.BlockSchedule(FrameType, BytecodeType);
        const Tco = tco_tier0.TcoTier0(FrameType, Self);

        /// True when this frame configuration can run in Tier 0.
        pub const supported = Word == u256 and !FrameType.gas_checks_disabled;

        /// How the frame stopped.
        pub const Outcome = union(enum) {
            exit: ExitCode,
            fault: Blocks.Error,
        };

        /// What the interpreter needs to know about one opcode byte before it runs.
        /// Packed into 4 bytes so the entire 256-entry table fits in 1 KiB.
        pub const OpInfo = packed struct(u32) {
            gas: u16,
            need: u5,
            grow: u1,
            boundary: bool,
            invalid: bool,
            ends_block: bool,
            _pad: u7 = 0,
        };

        const hashed_storage = @hasDecl(FrameType.Evm, "access_storage_slot_hashed") and
            @hasDecl(FrameType.config.DatabaseType, "read_storage_hashed");
        const memory_limit: u64 = @min(FrameType.Memory.MEMORY_LIMIT, std.math.maxInt(u32));
        const sload_base_gas: u64 = opcode_data.OPCODE_INFO[@backingInt(Opcode.SLOAD)].gas_cost;

        /// Metadata enabling lazy promotion of an uncached cold call into a `BlockSchedule`.
        pub const ColdTarget = struct {
            address: @FieldType(FrameType, "contract_address"),
            code_hash: ?[32]u8,
            allow_promote: bool,
        };

        /// One entry per opcode byte.
        pub const op_table: [256]OpInfo = table: {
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
                const static_gas = fork_gas.staticGas(hardfork, opcode, info.gas_cost);
                if (static_gas > std.math.maxInt(u16)) @compileError("static gas exceeds u16");
                if (grow > 1) @compileError("an EVM instruction grows the stack by at most one item");
                entry.* = .{
                    .gas = @intCast(static_gas),
                    .need = @intCast(need),
                    .grow = @intCast(grow),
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
                if (entry.invalid != Iterator.halts_as_invalid[byte]) {
                    @compileError("Tier 0 and the schedule builders disagree on which opcodes are invalid");
                }
            }
        }

        const jumpdest_gas: Gas = @intCast(op_table[0x5B].gas);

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

        pub inline fn pushValue(code: []const u8, pc: usize, size: usize) Word {
            if (code.len >= 33 and pc < code.len - 32) {
                const word = memory_mod.loadWordBigEndian(code[pc + 1 ..][0..32]);
                return word >> @intCast((32 - size) * 8);
            }
            var bytes: [32]u8 = @splat(0);
            const available = @min(size, code.len - pc - 1);
            @memcpy(bytes[32 - size ..][0..available], code[pc + 1 ..][0..available]);
            return memory_mod.loadWordBigEndian(&bytes);
        }

        inline fn finish(frame: *FrameType, sp: [*]Word, gas: Gas, code: ExitCode) Outcome {
            frame.stack.stack_ptr = sp;
            frame.gas_remaining = gas;
            return .{ .exit = code };
        }

        pub inline fn calldataLoadWord(cd: []const u8, offset: Word) Word {
            const full_end = cd.len -| 32;
            if (cd.len >= 32 and offset <= full_end) {
                @branchHint(.likely);
                return memory_mod.loadWordBigEndian(cd[@as(usize, @intCast(offset))..][0..32]);
            }
            if (offset >= cd.len) return 0;
            var buf: [32]u8 = @splat(0);
            const start: usize = @intCast(offset);
            @memcpy(buf[0 .. cd.len - start], cd[start..]);
            return memory_mod.loadWordBigEndian(&buf);
        }

        pub inline fn mstoreInline(frame: *FrameType, gas: *Gas, offset: Word, value: Word) bool {
            if (frame.memory.word_in_bounds(offset)) {
                @branchHint(.likely);
                memory_mod.storeWordBigEndian(frame.memory.word_ptr_unchecked(offset), value);
                return true;
            }
            if (!verified_ops.checkMemoryBoundsFast(offset, 32, memory_limit)) return false;
            const off_usize: usize = @truncate(offset);
            const cost = frame.memory.get_expansion_cost(off_usize + 32);
            const gas_after = verified_ops.chargeGasChecked(Gas, gas.*, cost) orelse return false;
            if (!frame.memory.growWithinCapacityForWordWrite(off_usize)) return false;
            gas.* = gas_after;
            memory_mod.storeWordBigEndian(frame.memory.word_ptr_unchecked(offset), value);
            return true;
        }

        pub inline fn mcopyInline(frame: *FrameType, gas: *Gas, dest_off: Word, src_off: Word, len: Word) bool {
            if (len == 0) return true;
            if (comptime !FrameType.Memory.is_flat) return false;
            const mem_len = frame.memory.flat.len;
            if (dest_off > mem_len or src_off > mem_len) return false;
            const d: usize = @intCast(dest_off);
            const s: usize = @intCast(src_off);
            if (len > mem_len - d or len > mem_len - s) return false;
            const l: usize = @intCast(len);
            const words: u64 = (@as(u64, l) + 31) >> 5;
            const gas_after = verified_ops.chargeGasChecked(Gas, gas.*, words * 3) orelse return false;
            gas.* = gas_after;
            const data = frame.memory.flat.data;
            if (d <= s) {
                std.mem.copyForwards(u8, data[d .. d + l], data[s .. s + l]);
            } else {
                std.mem.copyBackwards(u8, data[d .. d + l], data[s .. s + l]);
            }
            return true;
        }

        pub inline fn calldatacopyInline(frame: *FrameType, gas: *Gas, dest_off: Word, src_off: Word, len: Word) bool {
            if (len == 0) return true;
            if (comptime !FrameType.Memory.is_flat) return false;
            const mem_len = frame.memory.flat.len;
            const cd = frame.calldata_slice;
            if (dest_off > mem_len or src_off > cd.len) return false;
            const d: usize = @intCast(dest_off);
            const s: usize = @intCast(src_off);
            if (len > mem_len - d or len > cd.len - s) return false;
            const l: usize = @intCast(len);
            const words: u64 = (@as(u64, l) + 31) >> 5;
            const gas_after = verified_ops.chargeGasChecked(Gas, gas.*, words * 3) orelse return false;
            gas.* = gas_after;
            @memcpy(frame.memory.flat.data[d .. d + l], cd[s .. s + l]);
            return true;
        }

        pub inline fn returndatacopyInline(
            frame: *FrameType,
            evm: *FrameType.Evm,
            gas: *Gas,
            dest_off: Word,
            src_off: Word,
            len: Word,
        ) bool {
            const ret = evm.get_return_data() orelse &[_]u8{};
            if (src_off > ret.len) return false;
            const s: usize = @intCast(src_off);
            if (len > ret.len - s) return false;
            if (len == 0) return true;
            if (comptime !FrameType.Memory.is_flat) return false;
            const mem_len = frame.memory.flat.len;
            if (dest_off > mem_len) return false;
            const d: usize = @intCast(dest_off);
            const l: usize = @intCast(len);
            if (l > mem_len - d) return false;
            const words: u64 = (@as(u64, l) + 31) >> 5;
            const gas_after = verified_ops.chargeGasChecked(Gas, gas.*, words * 3) orelse return false;
            gas.* = gas_after;
            @memcpy(frame.memory.flat.data[d .. d + l], ret[s .. s + l]);
            return true;
        }

        pub inline fn sloadInline(frame: *FrameType, evm: *FrameType.Evm, gas: *Gas, slot_ptr: *Word) ?ExitCode {
            const slot = slot_ptr.*;
            const contract_addr = frame.contract_address;
            const hash = slot_hash.hash(contract_addr.bytes, slot);
            const access_cost = evm.access_storage_slot_hashed(contract_addr, slot, hash) catch return .allocation_error;
            const surcharge: u64 = if (comptime fork_gas.hasAccessLists(hardfork))
                access_cost -| sload_base_gas
            else
                0;
            if (surcharge != 0) {
                const gas_after = verified_ops.chargeGasChecked(Gas, gas.*, surcharge) orelse {
                    gas.* = 0;
                    return .out_of_gas;
                };
                gas.* = gas_after;
            }
            slot_ptr.* = frame.getDatabase().read_storage_hashed(contract_addr.bytes, slot, hash);
            return null;
        }

        pub inline fn haltInline(frame: *FrameType, offset: Word, len: Word, exit_code: ExitCode) ?ExitCode {
            if (len == 0) {
                frame.output_data = &.{};
                return exit_code;
            }
            if (comptime FrameType.Memory.is_flat) {
                const mem_len = frame.memory.flat.len;
                if (offset <= mem_len) {
                    const off_usize: usize = @intCast(offset);
                    if (len <= mem_len - off_usize) {
                        const len_usize: usize = @intCast(len);
                        frame.output_data = frame.memory.flat.data[off_usize .. off_usize + len_usize];
                        return exit_code;
                    }
                }
            }
            return null;
        }

        pub inline fn delegateOp(
            frame: *FrameType,
            bridge: *[2]Item,
            opcode: u8,
            sp: *[*]Word,
            gas: *Gas,
        ) ?ExitCode {
            const bridge_cursor: [*]const Item = bridge;
            bridge[0] = .{ .opcode_handler = FrameType.opcode_handlers[opcode] };
            frame.stack.stack_ptr = sp.*;
            frame.gas_remaining = gas.*;
            frame.dispatch = .{ .cursor = bridge_cursor };
            const code_exit = handler_abi.enter(FrameType, frame, bridge_cursor);
            if (frame.dispatch.cursor != bridge_cursor + 1) return code_exit;
            sp.* = frame.stack.stack_ptr;
            gas.* = frame.gas_remaining;
            return null;
        }

        pub fn execute(
            frame: *FrameType,
            code: []const u8,
            blocks: ?*Blocks,
            emit: *Blocks.Scratch,
            scratch: std.mem.Allocator,
        ) Outcome {
            if (blocks) |schedule| return executeWithSchedule(frame, code, schedule, emit, scratch, null, 0, false);
            return executePureTier0(frame, code, .{ .address = frame.contract_address, .code_hash = null, .allow_promote = false }, emit, scratch);
        }

        pub fn executeCold(
            frame: *FrameType,
            code: []const u8,
            target: ColdTarget,
            emit: *Blocks.Scratch,
            scratch: std.mem.Allocator,
        ) Outcome {
            return executePureTier0(frame, code, target, emit, scratch);
        }

        pub fn executeFrom(
            frame: *FrameType,
            code: []const u8,
            blocks: *Blocks,
            emit: *Blocks.Scratch,
            scratch: std.mem.Allocator,
            left: Blocks.Exit,
        ) Outcome {
            return executeWithSchedule(frame, code, blocks, emit, scratch, left, 0, false);
        }

        /// Lazy JUMPDEST cache + per-edge `(pc, target)` backward-jump loop detector for pure Tier 0.
        /// Keying on both source `pc` and `target` distinguishes genuine loops (same back-edge
        /// repeating) from internal Solidity helper calls (same target reached from many call sites).
        /// Large contracts require more back-edge iterations before paying `BlockSchedule` promotion.
        pub const ColdJumpState = struct {
            const BackSlot = struct { edge: u64 = 0, hits: u8 = 0 };
            inline_jd: [4]u32 = undefined,
            inline_jd_len: u8 = 0,
            back_hits: [4]BackSlot = @splat(.{}),
            own_jumpdests: ?JumpDests = null,

            pub inline fn noteBackJump(self: *ColdJumpState, pc: usize, target: usize, code_len: usize, looping: *bool) void {
                const edge: u64 = (@as(u64, @as(u32, @truncate(pc))) << 32) | @as(u32, @truncate(target));
                const idx: usize = ((target >> 2) ^ (pc >> 2)) & 3;
                const slot = &self.back_hits[idx];
                const threshold: u8 = if (code_len >= 8192) 16 else 2;
                if (slot.edge == edge) {
                    slot.hits +|= 1;
                    if (slot.hits >= threshold) looping.* = true;
                } else {
                    slot.* = .{ .edge = edge, .hits = 1 };
                }
            }

            noinline fn ensureBitmap(self: *ColdJumpState, code_len: usize, inline_bits: []u8, scratch: std.mem.Allocator) ?*JumpDests {
                if (self.own_jumpdests == null) {
                    const needed = JumpDests.bitmapLen(code_len);
                    const bits: []u8 = if (needed <= inline_bits.len)
                        inline_bits
                    else
                        scratch.alloc(u8, needed) catch return null;
                    var jd = JumpDests.init(code_len, bits);
                    for (self.inline_jd[0..self.inline_jd_len]) |prev| jd.mark(prev);
                    self.own_jumpdests = jd;
                }
                return &self.own_jumpdests.?;
            }

            pub fn validate(
                self: *ColdJumpState,
                code: []const u8,
                target: usize,
                pc: usize,
                inline_bits: []u8,
                scratch: std.mem.Allocator,
                looping: *bool,
            ) enum { valid, invalid, allocation_error } {
                if (self.own_jumpdests == null) {
                    if (target <= std.math.maxInt(u32)) {
                        const t32: u32 = @intCast(target);
                        for (self.inline_jd[0..self.inline_jd_len]) |prev| {
                            if (prev == t32) {
                                if (target <= pc) self.noteBackJump(pc, target, code.len, looping);
                                return .valid;
                            }
                        }
                    }
                    switch (JumpDests.validateLocal(code, target)) {
                        .invalid => return .invalid,
                        .valid => {
                            if (target <= pc) self.noteBackJump(pc, target, code.len, looping);
                            if (code.len > 4096 and self.inline_jd_len < self.inline_jd.len and target <= std.math.maxInt(u32)) {
                                self.inline_jd[self.inline_jd_len] = @intCast(target);
                                self.inline_jd_len += 1;
                                return .valid;
                            }
                            const jd = self.ensureBitmap(code.len, inline_bits, scratch) orelse return .allocation_error;
                            jd.mark(target);
                            return .valid;
                        },
                        .need_scan => {
                            const jd = self.ensureBitmap(code.len, inline_bits, scratch) orelse return .allocation_error;
                            if (!jd.contains(code, target)) return .invalid;
                            if (target <= pc) self.noteBackJump(pc, target, code.len, looping);
                            return .valid;
                        },
                    }
                }
                const jd = &self.own_jumpdests.?;
                if (target < code.len and code[target] == 0x5B and jd.isMarked(target)) {
                    if (target <= pc) self.noteBackJump(pc, target, code.len, looping);
                    return .valid;
                }
                if (!jd.contains(code, target)) return .invalid;
                if (target <= pc) self.noteBackJump(pc, target, code.len, looping);
                return .valid;
            }
        };

        /// Execute an unseen cold call in `preserve_none` TCO Tier 0, promoting into
        /// `executeWithSchedule` only if a single backward-jump target loops 6+ times.
        fn executePureTier0(
            frame: *FrameType,
            code: []const u8,
            cold_target: ColdTarget,
            emit: *Blocks.Scratch,
            scratch: std.mem.Allocator,
        ) Outcome {
            comptime if (!supported) @compileError("this frame configuration cannot run in Tier 0");
            const evm = frame.getEvm();
            frame.database = @ptrCast(evm.database);
            frame.code = code;
            frame.blocks = null;

            var ctx = Tco.Context{
                .code_end = code.ptr + code.len,
                .stack_base = @as([*]Word, frame.stack.buf_ptr) + stack_capacity,
                .stack_limit = frame.stack.buf_ptr,
                .frame = frame,
                .evm = evm,
                .code_ptr = code.ptr,
                .code_len = code.len,
                .scratch = scratch,
                .allow_promote = cold_target.allow_promote,
                .bridge = .{ .{ .opcode_handler = &landing }, .{ .opcode_handler = &landing } },
            };
            const exit = Tco.run(&ctx);
            if (ctx.promoted) {
                @branchHint(.unlikely);
                return promoteAndRun(frame, evm, code, cold_target, emit, scratch, frame.stack.stack_ptr, frame.gas_remaining, ctx.promote_pc);
            }
            return .{ .exit = exit };
        }

        noinline fn promoteAndRun(
            frame: *FrameType,
            evm: *FrameType.Evm,
            code: []const u8,
            cold_target: ColdTarget,
            emit: *Blocks.Scratch,
            scratch: std.mem.Allocator,
            sp: [*]Word,
            gas: Gas,
            start_pc: usize,
        ) Outcome {
            if (comptime !@hasDecl(FrameType.Evm, "promoteColdSchedule")) return finish(frame, sp, gas, .invalid_opcode);
            var local_blocks: Blocks = undefined;
            const promoted = evm.promoteColdSchedule(cold_target.address, cold_target.code_hash, code, &local_blocks, scratch) catch |err| return .{ .fault = err };
            defer {
                if (promoted.cached_entry) |entry| {
                    if (comptime @hasDecl(FrameType.Evm, "releasePromotedSchedule")) evm.releasePromotedSchedule(entry);
                }
                if (promoted.local_owned) local_blocks.deinit();
            }
            frame.stack.stack_ptr = sp;
            frame.gas_remaining = gas;
            return executeWithSchedule(frame, code, promoted.blocks, emit, scratch, null, start_pc, true);
        }

        /// Tier 0 + Tier 1 block-schedule driver. Published blocks run in Tier 1;
        /// Visit #1 of any unpublished block runs once in this compact loop before
        /// Visit #2 publishes and links it into Tier 1 (or publishes immediately
        /// when `eager_publish` is set after OSR promotion from a hot Tier 0 loop).
        fn executeWithSchedule(
            frame: *FrameType,
            code: []const u8,
            schedule: *Blocks,
            emit: *Blocks.Scratch,
            scratch: std.mem.Allocator,
            initial_exit: ?Blocks.Exit,
            start_pc: usize,
            eager_publish: bool,
        ) Outcome {
            _ = scratch;
            comptime if (!supported) @compileError("this frame configuration cannot run in Tier 0");
            const evm = frame.getEvm();
            frame.database = @ptrCast(evm.database);
            frame.code = code;
            frame.blocks = @ptrCast(schedule);

            const code_len = code.len;
            const base: [*]Word = @as([*]Word, frame.stack.buf_ptr) + stack_capacity;
            const limit: [*]Word = frame.stack.buf_ptr;
            var sp: [*]Word = frame.stack.stack_ptr;
            var gas: Gas = frame.gas_remaining;
            var pc: usize = start_pc;

            var bridge: [2]Item = .{ .{ .opcode_handler = &landing }, .{ .opcode_handler = &landing } };
            var pending_exit = initial_exit;

            entry: while (true) {
                var ready: ?[*]const Item = null;
                if (pending_exit) |left| {
                    pending_exit = null;
                    if (left.kind != .fall) {
                        const target = std.math.cast(usize, left.pc) orelse code_len;
                        if (!schedule.jumpdests.contains(code, target)) return finish(frame, sp, gas, .invalid_jump);
                    }
                    pc = @intCast(left.pc);
                    if (pc >= code_len) return finish(frame, sp, gas, .stop);
                    ready = (if (eager_publish) schedule.visitEager(emit, code, pc) else schedule.visit(emit, code, pc)) catch |err| return .{ .fault = err };
                    if (ready) |target_head| schedule.link(left, target_head);
                } else {
                    if (pc >= code_len) return finish(frame, sp, gas, .stop);
                    ready = (if (eager_publish) schedule.visitEager(emit, code, pc) else schedule.visit(emit, code, pc)) catch |err| return .{ .fault = err };
                }
                while (ready) |head| {
                    frame.stack.stack_ptr = sp;
                    frame.gas_remaining = gas;
                    const code_exit = handler_abi.enter(FrameType, frame, head);
                    const left = schedule.takeExit() orelse return .{ .exit = code_exit };
                    sp = frame.stack.stack_ptr;
                    gas = frame.gas_remaining;
                    if (left.kind != .fall) {
                        const target = std.math.cast(usize, left.pc) orelse code_len;
                        if (!schedule.jumpdests.contains(code, target)) return finish(frame, sp, gas, .invalid_jump);
                    }
                    pc = @intCast(left.pc);
                    if (pc >= code_len) return finish(frame, sp, gas, .stop);
                    ready = (if (eager_publish) schedule.visitEager(emit, code, pc) else schedule.visit(emit, code, pc)) catch |err| return .{ .fault = err };
                    if (ready) |target_head| schedule.link(left, target_head);
                }

                if (code[pc] == 0x5B) {
                    gas -= jumpdest_gas;
                    if (gas < 0) return finish(frame, sp, 0, .out_of_gas);
                    pc += 1;
                }
                while (pc < code_len) {
                    const op = code[pc];
                    const info = op_table[op];
                    if (info.boundary) {
                        if (info.invalid) return finish(frame, sp, 0, .invalid_opcode);
                        continue :entry;
                    }
                    gas -= @as(Gas, @intCast(info.gas));
                    if (gas < 0) return finish(frame, sp, 0, .out_of_gas);
                    if (@intFromPtr(base) - @intFromPtr(sp) < @as(usize, info.need) * @sizeOf(Word)) {
                        return finish(frame, sp, gas, .stack_underflow);
                    }
                    if (info.grow != 0 and @intFromPtr(sp) <= @intFromPtr(limit)) {
                        return finish(frame, sp, gas, .stack_overflow);
                    }
                    switch (op) {
                        0x00 => return finish(frame, sp, gas, .stop),
                        0x01 => {
                            sp[1] = sp[0] +% sp[1];
                            sp += 1;
                            pc += 1;
                        },
                        0x02 => {
                            sp[1] = sp[0] *% sp[1];
                            sp += 1;
                            pc += 1;
                        },
                        0x03 => {
                            sp[1] = sp[0] -% sp[1];
                            sp += 1;
                            pc += 1;
                        },
                        0x04 => {
                            sp[1] = if (wide_arith.fitsU64(sp[0] | sp[1]))
                                wide_arith.div64(@truncate(sp[0]), @truncate(sp[1]))
                            else
                                wide_arith.div(sp[0], sp[1]);
                            sp += 1;
                            pc += 1;
                        },
                        0x06 => {
                            sp[1] = if (wide_arith.fitsU64(sp[0] | sp[1]))
                                wide_arith.rem64(@truncate(sp[0]), @truncate(sp[1]))
                            else
                                wide_arith.rem(sp[0], sp[1]);
                            sp += 1;
                            pc += 1;
                        },
                        0x10 => {
                            sp[1] = @intFromBool(sp[0] < sp[1]);
                            sp += 1;
                            pc += 1;
                        },
                        0x11 => {
                            sp[1] = @intFromBool(sp[0] > sp[1]);
                            sp += 1;
                            pc += 1;
                        },
                        0x14 => {
                            sp[1] = @intFromBool(sp[0] == sp[1]);
                            sp += 1;
                            pc += 1;
                        },
                        0x15 => {
                            sp[0] = @intFromBool(sp[0] == 0);
                            pc += 1;
                        },
                        0x16 => {
                            sp[1] = sp[0] & sp[1];
                            sp += 1;
                            pc += 1;
                        },
                        0x17 => {
                            sp[1] = sp[0] | sp[1];
                            sp += 1;
                            pc += 1;
                        },
                        0x18 => {
                            sp[1] = sp[0] ^ sp[1];
                            sp += 1;
                            pc += 1;
                        },
                        0x19 => {
                            sp[0] = ~sp[0];
                            pc += 1;
                        },
                        0x1B => {
                            const shift = sp[0];
                            sp[1] = if (shift >= 256) 0 else sp[1] << @as(u8, @intCast(shift));
                            sp += 1;
                            pc += 1;
                        },
                        0x1C => {
                            const shift = sp[0];
                            sp[1] = if (shift >= 256) 0 else sp[1] >> @as(u8, @intCast(shift));
                            sp += 1;
                            pc += 1;
                        },
                        0x50 => {
                            sp += 1;
                            pc += 1;
                        },
                        0x51 => {
                            if (frame.memory.word_in_bounds(sp[0])) {
                                sp[0] = memory_mod.loadWordBigEndian(frame.memory.word_ptr_unchecked(sp[0]));
                            } else if (delegateOp(frame, &bridge, 0x51, &sp, &gas)) |code_exit| {
                                return .{ .exit = code_exit };
                            }
                            pc += 1;
                        },
                        0x52 => {
                            if (mstoreInline(frame, &gas, sp[0], sp[1])) {
                                sp += 2;
                            } else if (delegateOp(frame, &bridge, 0x52, &sp, &gas)) |code_exit| {
                                return .{ .exit = code_exit };
                            }
                            pc += 1;
                        },
                        0x54 => {
                            if (comptime hashed_storage) {
                                if (sloadInline(frame, evm, &gas, &sp[0])) |halt| return finish(frame, sp, gas, halt);
                            } else if (delegateOp(frame, &bridge, 0x54, &sp, &gas)) |code_exit| {
                                return .{ .exit = code_exit };
                            }
                            pc += 1;
                        },
                        0x56 => {
                            const dest = sp[0];
                            sp += 1;
                            if (dest >= code_len) return finish(frame, sp, gas, .invalid_jump);
                            const target: usize = @intCast(dest);
                            if (!schedule.jumpdests.contains(code, target)) return finish(frame, sp, gas, .invalid_jump);
                            pc = target;
                            continue :entry;
                        },
                        0x57 => {
                            const dest = sp[0];
                            const condition = sp[1];
                            sp += 2;
                            if (condition == 0) {
                                pc += 1;
                                continue :entry;
                            }
                            if (dest >= code_len) return finish(frame, sp, gas, .invalid_jump);
                            const target: usize = @intCast(dest);
                            if (!schedule.jumpdests.contains(code, target)) return finish(frame, sp, gas, .invalid_jump);
                            pc = target;
                            continue :entry;
                        },
                        0x58 => {
                            sp -= 1;
                            sp[0] = pc;
                            pc += 1;
                        },
                        0x5A => {
                            sp -= 1;
                            sp[0] = @as(u64, @intCast(gas));
                            pc += 1;
                            continue :entry;
                        },
                        0x5F => {
                            sp -= 1;
                            sp[0] = 0;
                            pc += 1;
                        },
                        0x60 => {
                            sp -= 1;
                            sp[0] = if (pc + 1 < code_len) code[pc + 1] else 0;
                            pc += 2;
                        },
                        0x61...0x7F => {
                            const push_size: usize = op - 0x5F;
                            sp -= 1;
                            sp[0] = pushValue(code, pc, push_size);
                            pc += 1 + push_size;
                        },
                        0x80...0x8F => {
                            const value = sp[op - 0x80];
                            sp -= 1;
                            sp[0] = value;
                            pc += 1;
                        },
                        0x90...0x9F => {
                            const depth: usize = op - 0x90 + 1;
                            const top = sp[0];
                            sp[0] = sp[depth];
                            sp[depth] = top;
                            pc += 1;
                        },
                        0xF3 => {
                            if (haltInline(frame, sp[0], sp[1], .@"return")) |code_exit| {
                                return finish(frame, sp + 2, gas, code_exit);
                            }
                            if (delegateOp(frame, &bridge, 0xF3, &sp, &gas)) |code_exit| return .{ .exit = code_exit };
                            return finish(frame, sp, gas, .@"return");
                        },
                        0xFD => {
                            if (haltInline(frame, sp[0], sp[1], .revert)) |code_exit| {
                                return finish(frame, sp + 2, gas, code_exit);
                            }
                            if (delegateOp(frame, &bridge, 0xFD, &sp, &gas)) |code_exit| return .{ .exit = code_exit };
                            return finish(frame, sp, gas, .revert);
                        },
                        else => {
                            if (delegateOp(frame, &bridge, op, &sp, &gas)) |code_exit| return .{ .exit = code_exit };
                            pc += 1;
                            if (info.ends_block) continue :entry;
                        },
                    }
                }
                return finish(frame, sp, gas, .stop);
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
