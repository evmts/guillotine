//! x86-64 (System V AMD64) code generation for analyzed EVM bytecode.
//!
//! The backend shares `analysis.zig`, `Options`, `JitContext`,
//! `RuntimeHelpers` and `ExitCode` with the AArch64 backend, and follows the
//! same contract: gas is charged per segment (see `codegen.zig`), stack
//! bounds are checked once per block, and every exceptional exit consumes all
//! gas.
//!
//! Stack: the EVM stack lives in memory and `x86_64_lower.Stack` models it at
//! compile time, so constants stay immediates until something needs them in
//! a slot. Each block starts and ends with every item in memory and r13 on
//! the top item.
//!
//! Jumps: a JUMP or JUMPI whose destination is a known constant is a direct
//! `jmp`/`jcc rel32` to the target block, and a comparison that feeds such a
//! JUMPI branches on its flags. Any other jump indexes a table of 32-bit
//! block offsets that follows the native code and is addressed RIP-relative,
//! so the code is position independent.
//!
//! Register map inside a compiled function (all pinned ones callee-saved):
//!   r12 ctx  r13 EVM stack top  r14 gas
//!   rbp instruction budget (allocatable when `!count_budget`)
//!   rbx, r15 allocatable callee-saved GPRs; r8-r11, rsi, rdi allocatable caller-saved GPRs
//!   rax rcx rdx scratch; rdi rsi rdx rcx carry helper arguments.
//! The prologue pushes six registers and reserves a 16-byte scratch frame
//! `[rsp+0..15]` (with 8 bytes of alignment padding), so rsp is 16-byte
//! aligned at every helper call.

const std = @import("std");
const builtin = @import("builtin");
const root = @import("root.zig");
const x86 = @import("x86_64_emitter.zig");
const analysis = @import("analysis.zig");
const template = @import("template.zig");
const lower = @import("x86_64_lower.zig");
const x86_64_fast = @import("x86_64_fast.zig");
const invariant = @import("invariant.zig");

const ExitCode = root.ExitCode;
const Emitter = x86.Emitter;
const Analysis = analysis.Analysis;
const Instr = analysis.Instr;
const Kind = analysis.Kind;
const R = lower.R;
const ctxOffset = lower.ctxOffset;

pub const Error = lower.Error;

pub const Label = u32;
const unbound = std.math.maxInt(u32);

/// A rel32 field at byte `at` that must reach `label`.
const Fixup = struct { at: u32, label: Label };
/// A PREFETCHT0 of the jump table entry of `pc`; `at` is its rel32 field.
const DestPrefetch = struct { at: u32, pc: u32 };

pub const MemSlowKind = enum { mload, calldataload, mstore, mstore8, storage_load, storage_store };

pub const PostShift = struct {
    signed: bool,
    amount: u6,
    dest_r0: ?lower.Reg = null,
    dest_r1: ?lower.Reg = null,
};

pub const PostMask = struct {
    mask: u64,
    dest_r0: ?lower.Reg = null,
};

pub const AccumOp = enum { add, @"and", @"or", xor };

pub const PostAccum = struct {
    op: AccumOp,
    acc_regs: [4]x86.Reg,
};

pub const MemSlowStub = struct {
    entry: Label,
    done: Label,
    kind: MemSlowKind,
    helper: u16,
    off_op: lower.Operand,
    val_op: lower.Operand,
    dest: i32,
    dest_regs: ?[4]x86.Reg = null,
    rem_gas: u64 = 0,
    rejoin_op: ?Label = null,
    post_shift: ?PostShift = null,
    post_mask: ?PostMask = null,
    post_accum: ?PostAccum = null,
};

pub const BinarySlowStub = struct {
    entry: Label,
    done: Label,
    helper: u16,
    top: lower.Operand,
    second: lower.Operand,
    dest: i32,
};

pub const MulSlowStub = struct {
    entry: Label,
    top_u64: Label,
    done: Label,
    top: lower.Operand,
    second: lower.Operand,
    dest: i32,
    dest_regs: ?[4]x86.Reg = null,
};

pub const McopySlowStub = struct {
    entry: Label,
    done: Label,
    helper: u16,
    dest_op: lower.Operand,
    src_op: lower.Operand,
    bytes: u32,
};

pub const Routine = enum(u8) {
    mem_gas,
    mem_nogas,
    mem_grow,
    binary,
    mul4x4,
    jtab_hash,

    pub fn label(self: Routine) Label {
        return switch (self) {
            .mem_gas => Codegen.routine_mem_gas,
            .mem_nogas => Codegen.routine_mem_nogas,
            .mem_grow => Codegen.routine_mem_grow,
            .binary => Codegen.routine_binary,
            .mul4x4 => Codegen.routine_mul4x4,
            .jtab_hash => Codegen.routine_jtab_hash,
        };
    }
};

const EdgeStub = struct {
    entry: Label,
    target: Label,
    start: u32,
    len: u32,
    synced: usize,
    carry: u8,
    block_idx: u32,
    clean_consts: u32,
};

const HeaderCheckStub = struct {
    index: usize,
    body: Label,
    seg_gas: u64,
    carry: u8,
};

/// Buffer capacities `generate` reserves before it emits code. A hint below
/// the final size costs a reallocation and a copy of the whole buffer in the
/// middle of code generation; a hint above it costs untouched address space.
///
/// Fitted to five mainnet contracts (WETH, SnailTracer, Uniswap V3 pool,
/// BurntPix, Seaport): 15.3 to 26.8 native bytes per bytecode byte, one fixup
/// per 29.8 to 36.8 bytes, 5.0 to 7.0 labels per block, at most one memory
/// slow stub per heavy instruction, and at most one header stub and one saved
/// edge slot per block.
pub const Reserve = struct {
    bytes: usize,
    fixups: usize,
    labels: usize,
    mem_stubs: usize,
    /// `header_stubs` and `saved_slots`.
    per_block: usize,

    /// Takes the live counts the analysis recorded: instructions other than
    /// stack shuffles, heavy instructions and slow-stub instructions.
    pub fn of(code_len: usize, blocks: usize, non_push: usize, heavy: usize, slow: usize) Reserve {
        // Live instruction counts bound the code of contracts that are mostly
        // dead or constant-folded, so those avoid the per-byte reserve.
        const live = non_push * 3 + heavy * 20 + blocks * 10;
        const bytes = @min(code_len * 28 + 512, live * 13 + 512);
        return .{
            .bytes = bytes,
            .fixups = @max(bytes / 29, (blocks + heavy) * 3) + 32,
            .labels = Codegen.fixed_labels + @max(blocks * 7, (blocks + slow) * 2) + 64,
            .mem_stubs = heavy,
            .per_block = blocks,
        };
    }
};

fn helperOffset(comptime name: []const u8) u16 {
    return @offsetOf(root.RuntimeHelpers, name);
}

pub const host_has_movbe: bool = builtin.cpu.arch == .x86_64 and
    std.Target.x86.featureSetHas(builtin.cpu.features, .movbe);
pub const host_has_lzcnt: bool = builtin.cpu.arch == .x86_64 and
    std.Target.x86.featureSetHas(builtin.cpu.features, .lzcnt);

pub const Codegen = struct {
    allocator: std.mem.Allocator,
    e: Emitter,
    code: []const u8,
    kinds: *const analysis.KindTable,
    an: *const Analysis,
    exp_byte_gas: u8,
    /// Emit `MOVBE` for big-endian loads/stores (gated on host CPU feature).
    use_movbe: bool = host_has_movbe,
    /// Emit `LZCNT` for `CLZ` (gated on host CPU feature).
    use_lzcnt: bool = host_has_lzcnt,
    /// Charge every block against the instruction budget.
    count_budget: bool = true,
    /// Inline RETURN/REVERT when size is 0 or in-bounds, bypassing `helpers.ret`.
    inline_return: bool = false,
    /// Inline warm SLOAD/SSTORE and TLOAD/TSTORE cache probes with register-preserving slow stubs.
    inline_storage: bool = false,
    /// Host guarantees all `HostHelpers` trampolines are non-null and preserve
    /// `ctx.stack_ptr` when `pops == pushes`.
    trampolines_nonnull: bool = false,
    /// Optional sorted list of `PUSH32` PCs loaded dynamically from `ctx.code_ptr`.
    param_pushes: ?*const template.ParamMask = null,
    /// True when compiling a shared template program (makes `CODESIZE` read `ctx.code_len`).
    is_template: bool = false,
    /// Byte offset of each label, or `unbound`. Block `i` owns label
    /// `fixed_labels + i`; labels after the blocks are local.
    labels: std.ArrayList(u32) = .empty,
    fixups: std.ArrayList(Fixup) = .empty,
    dest_prefetches: std.ArrayList(DestPrefetch) = .empty,
    mem_stubs: std.ArrayList(MemSlowStub) = .empty,
    binary_stubs: std.ArrayList(BinarySlowStub) = .empty,
    mul_stubs: std.ArrayList(MulSlowStub) = .empty,
    mcopy_stubs: std.ArrayList(McopySlowStub) = .empty,
    routines: [routine_count]bool = @splat(false),
    edges: std.ArrayList(EdgeStub) = .empty,
    saved_slots: std.ArrayList(lower.Slot) = .empty,
    header_stubs: std.ArrayList(HeaderCheckStub) = .empty,
    /// Set by the first dynamic jump that needs the table.
    uses_jump_table: bool = false,
    /// When non-zero, the jump table is an open-addressed power-of-2 hash table
    /// of `{ pc: u32, rel: i32 }` 8-byte buckets instead of a dense `table_len * 4`
    /// array, shrinking sparse Solidity jump tables by 10-25x into L1D cache.
    jtab_hash_cap: u32 = 0,
    jtab_hash_shift: u5 = 0,
    /// High-water mark of EVM `memory_len` (in bytes) proven along the current
    /// straight-line path; memory never shrinks within a frame.
    known_mem_bound: u64 = 0,
    /// Word-aligned memory bound established unconditionally by block 0 before
    /// any block `index > 0` can execute.
    entry_mem_bound: u64 = 0,
    /// Static gas prepaid for instructions strictly after the current
    /// instruction in the active gas segment.
    seg_remaining_gas: u64 = 0,
    /// Sequential cursor into `an.extra_seg_gas` for multi-segment blocks.
    extra_seg_cursor: usize = 0,
    /// Bitmask of fixed exit labels (`0..fixed_labels`) referenced by fixups.
    used_exits: u16 = 0,
    /// True when the preceding block transferred carried values and fell through
    /// directly into the next block's `checkedLabel`.
    fell_into_carry: bool = false,
    /// Index of the block currently being emitted, and the next hot block emitted
    /// immediately after it in Pass 1 (`blocks.len` in Pass 2 / at tail).
    cur_block_idx: usize = 0,
    next_hot_idx: usize = 0,
    /// True when `emitCondBranch` inverted a `JUMPI` over an outlined cold block
    /// so `emitBlock` falls through to `next_hot_idx` instead of jumping to `cur + 1`.
    inverted_cold_skip: bool = false,
    /// The stack model of the block being emitted. Its emitter pointer is
    /// set by `generate`, after which the Codegen must not move.
    st: lower.Stack,

    /// Conditional branch windows longer than this share writeback before the
    /// branch instead of duplicating the full virtual stack into an edge stub.
    pub const max_edge_window = 16;

    // Fixed labels, allocated first in this order.
    pub const epilogue: Label = 0;
    pub const exit_oog: Label = 1;
    pub const exit_underflow: Label = 2;
    pub const exit_overflow: Label = 3;
    pub const exit_invalid_jump: Label = 4;
    pub const exit_invalid_opcode: Label = 5;
    pub const exit_helper_err: Label = 6;
    pub const jump_table: Label = 7;
    pub const exit_budget: Label = 8;
    pub const routine_mem_gas: Label = 9;
    pub const routine_mem_nogas: Label = 10;
    pub const routine_mem_grow: Label = 11;
    pub const routine_binary: Label = 12;
    pub const routine_mul4x4: Label = 13;
    pub const routine_jtab_hash: Label = 14;
    pub const exit_stack_bounds: Label = 15;
    const fixed_labels = 16;
    const jtab_hash_mult: u32 = 0x9E3779B1;
    const jtab_empty_pc: u32 = std.math.maxInt(u32);
    const routine_count = @typeInfo(Routine).@"enum".field_names.len;

    /// `an` may still be empty; it must be analyzed before `generate`.
    pub fn init(
        allocator: std.mem.Allocator,
        code: []const u8,
        kinds: *const analysis.KindTable,
        an: *const Analysis,
        exp_byte_gas: u8,
    ) Codegen {
        return .{
            .allocator = allocator,
            .e = Emitter.init(allocator),
            .code = code,
            .kinds = kinds,
            .an = an,
            .exp_byte_gas = exp_byte_gas,
            .st = .{ .e = undefined, .allocator = allocator },
        };
    }

    pub fn deinit(self: *Codegen) void {
        self.e.deinit();
        self.labels.deinit(self.allocator);
        self.fixups.deinit(self.allocator);
        self.dest_prefetches.deinit(self.allocator);
        self.mem_stubs.deinit(self.allocator);
        self.binary_stubs.deinit(self.allocator);
        self.mul_stubs.deinit(self.allocator);
        self.mcopy_stubs.deinit(self.allocator);
        self.edges.deinit(self.allocator);
        self.saved_slots.deinit(self.allocator);
        self.header_stubs.deinit(self.allocator);
        self.st.deinit();
    }

    fn blockLabel(index: usize) Label {
        return @intCast(fixed_labels + 2 * index);
    }

    fn checkedLabel(index: usize) Label {
        return @intCast(fixed_labels + 2 * index + 1);
    }

    pub fn addMemSlowStub(self: *Codegen, stub: MemSlowStub) Error!void {
        try self.mem_stubs.append(self.allocator, stub);
    }

    pub fn addBinarySlowStub(self: *Codegen, stub: BinarySlowStub) Error!void {
        try self.binary_stubs.append(self.allocator, stub);
    }

    pub fn addMulSlowStub(self: *Codegen, stub: MulSlowStub) Error!void {
        try self.mul_stubs.append(self.allocator, stub);
    }

    pub fn addMcopySlowStub(self: *Codegen, stub: McopySlowStub) Error!void {
        try self.mcopy_stubs.append(self.allocator, stub);
    }

    pub fn callRoutine(self: *Codegen, routine: Routine) Error!void {
        self.routines[@backingInt(routine)] = true;
        const at = try self.e.callRel32Placeholder();
        try self.fixups.append(self.allocator, .{ .at = at, .label = routine.label() });
    }

    pub fn newLabel(self: *Codegen) error{OutOfMemory}!Label {
        try self.labels.append(self.allocator, unbound);
        return @intCast(self.labels.items.len - 1);
    }

    pub fn bind(self: *Codegen, label: Label) void {
        invariant.assert(label < self.labels.items.len, "x86_64 codegen bind: label out of range");
        invariant.assert(self.labels.items[label] == unbound, "x86_64 codegen bind: label bound twice");
        self.labels.items[label] = self.e.offset();
    }

    pub fn jmp(self: *Codegen, label: Label) Error!void {
        invariant.assert(label < self.labels.items.len, "x86_64 codegen jmp: label out of range");
        if (label < fixed_labels) self.used_exits |= @as(u16, 1) << @intCast(label);
        const at = try self.e.jmpPlaceholder();
        try self.fixups.append(self.allocator, .{ .at = at, .label = label });
    }

    pub fn jcc(self: *Codegen, cond: x86.Cond, label: Label) Error!void {
        invariant.assert(label < self.labels.items.len, "x86_64 codegen jcc: label out of range");
        if (label < fixed_labels) self.used_exits |= @as(u16, 1) << @intCast(label);
        const at = try self.e.jccPlaceholder(cond);
        try self.fixups.append(self.allocator, .{ .at = at, .label = label });
    }

    /// `reg op= amount` for an unsigned amount. Clobbers `R.tmp` when the
    /// amount does not fit a sign-extended 32-bit immediate.
    fn aluConst(self: *Codegen, op: x86.Alu, reg: x86.Reg, amount: u64) Error!void {
        if (std.math.cast(i32, amount)) |imm| return self.e.aluRI(op, reg, imm);
        try self.e.movImm(R.tmp, amount);
        try self.e.aluRR(op, reg, R.tmp);
    }

    /// Gas is never negative here and `amount` is far below 2^63, so the
    /// subtraction cannot overflow: a negative result is exactly "less".
    pub fn chargeGas(self: *Codegen, amount: u64) Error!void {
        if (amount == 0) return;
        try self.aluConst(.sub, R.gas, amount);
        try self.jcc(.l, exit_oog);
    }

    const saved = [_]x86.Reg{ .rbp, .rbx, .r12, .r13, .r14, .r15 };

    fn prologue(self: *Codegen) Error!void {
        const e = &self.e;
        for (saved) |reg| try e.push(reg);
        // Save the caller-aligned rsp and align the 128-byte scratch frame to 32
        // bytes so ctx.stack_ptr (`[*]align(32) u256`) in slow stubs is always
        // 32-byte aligned regardless of the caller's stack frame alignment.
        try e.movRR(.rax, .rsp);
        try e.aluRI(.sub, .rsp, 160);
        try e.aluRI(.@"and", .rsp, -32);
        try e.store(.rsp, 128, .rax);
        try e.movRR(R.ctx, .rdi);
        try e.load(R.sp, R.ctx, ctxOffset("stack_ptr"));
        try e.load(R.gas, R.ctx, ctxOffset("gas_remaining"));
        if (self.count_budget) try e.load(R.budget, R.ctx, ctxOffset("instruction_budget"));
    }

    fn exits(self: *Codegen) Error!void {
        const e = &self.e;
        const stubs = [_]struct { label: Label, code: ExitCode }{
            .{ .label = exit_oog, .code = .out_of_gas },
            .{ .label = exit_underflow, .code = .stack_underflow },
            .{ .label = exit_overflow, .code = .stack_overflow },
            .{ .label = exit_invalid_jump, .code = .invalid_jump },
            .{ .label = exit_invalid_opcode, .code = .invalid_opcode },
            .{ .label = exit_budget, .code = .fallback },
        };
        if ((self.used_exits & (@as(u16, 1) << @intCast(exit_stack_bounds))) != 0) {
            self.bind(exit_stack_bounds);
            try e.testRR(.rax, .rax);
            try self.jcc(.s, exit_underflow);
            try self.jmp(exit_overflow);
        }
        var any_stub = false;
        for (stubs) |stub| {
            if ((self.used_exits & (@as(u16, 1) << @intCast(stub.label))) == 0) continue;
            any_stub = true;
            self.bind(stub.label);
            try e.movImm(.rax, @backingInt(stub.code));
            try self.jmp(exit_helper_err);
        }
        // Helper failures keep the helper's code in eax; all are exceptional.
        if (any_stub or (self.used_exits & (@as(u16, 1) << @intCast(exit_helper_err))) != 0) {
            self.bind(exit_helper_err);
            try e.movImm(R.gas, 0);
        }

        self.bind(epilogue);
        try e.store(R.ctx, ctxOffset("stack_ptr"), R.sp);
        try e.store(R.ctx, ctxOffset("gas_remaining"), R.gas);
        try e.store32(R.ctx, ctxOffset("exit_code"), .rax);
        try e.load(.rsp, .rsp, 128);
        var index = saved.len;
        while (index > 0) : (index -= 1) try e.pop(saved[index - 1]);
        try e.ret();
    }

    fn exitWith(self: *Codegen, code: ExitCode) Error!void {
        try self.e.movImm(.rax, @backingInt(code));
        try self.jmp(epilogue);
    }

    /// Stores stack pointer and gas, calls `helper(ctx[, arg])`, reloads
    /// both, and exits on a nonzero return code. The stack must be flushed
    /// and synced; the caller records the helper's stack effect.
    pub fn ctxCallBody(self: *Codegen, offset: u16, arg: ?u32) Error!void {
        const e = &self.e;
        try e.store(R.ctx, ctxOffset("stack_ptr"), R.sp);
        try e.store(R.ctx, ctxOffset("gas_remaining"), R.gas);
        try e.movRR(.rdi, R.ctx);
        if (arg) |value| try e.movImm(.rsi, value);
        try e.load(.rax, R.ctx, ctxOffset("helpers"));
        try e.callMem(.rax, offset);
        try e.load(R.sp, R.ctx, ctxOffset("stack_ptr"));
        try e.load(R.gas, R.ctx, ctxOffset("gas_remaining"));
        try e.testRR32(.rax, .rax);
        try self.jcc(.ne, exit_helper_err);
    }

    pub fn ctxCall(self: *Codegen, offset: u16, arg: ?u32, pops: usize, pushes: usize) Error!void {
        const saved_consts = self.st.saveConstsBelow(pops);
        try self.st.flush();
        try self.st.sync();
        try self.ctxCallBody(offset, arg);
        try self.st.afterCall(pops, pushes);
        self.st.restoreConsts(saved_consts);
    }

    /// Calls the opcode's host trampoline on the flushed stack. A null
    /// trampoline ends the run with a fallback before the call.
    fn emitHost(self: *Codegen, instr: Instr) Error!void {
        if (self.inline_storage) {
            switch (instr.op) {
                0x54 => return x86_64_fast.emitInlineSload(self, instr.shape().helper),
                0x55 => return x86_64_fast.emitInlineSstore(self, instr.shape().helper),
                0x5C => return x86_64_fast.emitInlineTload(self, instr.shape().helper),
                0x5D => return x86_64_fast.emitInlineTstore(self, instr.shape().helper),
                else => {},
            }
        }
        const e = &self.e;
        const shape = instr.shape();
        const saved_consts = self.st.saveConstsBelow(shape.pops);
        try self.st.flush();
        try self.st.sync();
        try e.load(.rax, R.ctx, ctxOffset("helpers"));
        try e.load(.rax, .rax, shape.helper);
        if (!self.trampolines_nonnull) {
            try e.testRR(.rax, .rax);
            try self.jcc(.e, exit_budget);
        }
        try e.store(R.ctx, ctxOffset("stack_ptr"), R.sp);
        try e.store(R.ctx, ctxOffset("gas_remaining"), R.gas);
        try e.movRR(.rdi, R.ctx);
        try e.callReg(.rax);
        if (!self.trampolines_nonnull or shape.pops != shape.pushes) {
            try e.load(R.sp, R.ctx, ctxOffset("stack_ptr"));
        }
        try e.load(R.gas, R.ctx, ctxOffset("gas_remaining"));
        try e.testRR32(.rax, .rax);
        try self.jcc(.ne, exit_helper_err);
        try self.st.afterCall(shape.pops, shape.pushes);
        self.st.restoreConsts(saved_consts);
        if (instr.kind == .host_exit) try self.exitWith(.stop);
    }

    fn initJumpTableSpec(self: *Codegen) void {
        self.jtab_hash_cap = 0;
        self.jtab_hash_shift = 0;
        if (!self.an.has_dynamic_jump or self.an.table_len == 0 or self.an.table_len >= jtab_empty_pc) return;
        var dest_count: u32 = 0;
        for (self.an.blocks.items) |blk| {
            if (blk.is_dest) dest_count += 1;
        }
        if (dest_count == 0) return;
        const min_cap: u64 = @max(@as(u64, dest_count) * 3, 16);
        if (min_cap > (@as(u64, 1) << 27)) return;
        const cap = std.math.ceilPowerOfTwo(u32, @intCast(min_cap)) catch return;
        if (@as(u64, cap) * 8 + 128 > @as(u64, self.an.table_len) * 4) return;
        const log2: u6 = @intCast(@ctz(cap));
        self.jtab_hash_cap = cap;
        self.jtab_hash_shift = @intCast(32 - log2);
    }

    /// Jumps to the destination stored at `[r13 + at]` through the jump
    /// table. Without any JUMPDEST every destination is invalid and no table
    /// exists.
    fn dynamicJump(self: *Codegen, at: i32) Error!void {
        const e = &self.e;
        if (self.an.table_len == 0) return self.jmp(exit_invalid_jump);
        self.uses_jump_table = true;
        try e.load(.rax, R.sp, at + 8);
        try e.aluRM(.@"or", .rax, R.sp, at + 16);
        try e.aluRM(.@"or", .rax, R.sp, at + 24);
        try self.jcc(.ne, exit_invalid_jump);
        try e.load(.rax, R.sp, at);
        if (self.jtab_hash_cap != 0) {
            try self.callRoutine(.jtab_hash);
            return e.jmpReg(.rcx);
        }
        try self.aluConst(.cmp, .rax, self.an.table_len);
        try self.jcc(.ae, exit_invalid_jump);
        const rel = try e.leaRipPlaceholder(.rcx);
        try self.fixups.append(self.allocator, .{ .at = rel, .label = jump_table });
        try e.movsxdIndexed(.rdx, .rcx, .rax);
        try e.testRR(.rdx, .rdx);
        try self.jcc(.e, exit_invalid_jump);
        try e.aluRR(.add, .rcx, .rdx);
        try e.jmpReg(.rcx);
    }

    /// A pushed constant that is the PC of a jump destination and that the next
    /// instruction does not jump to is almost always the return address of an
    /// internal call. The dynamic JUMP that returns there reads the jump table
    /// entry of that PC long after, and the table (four bytes per code byte) is
    /// rarely in the cache by then: fetch the entry's line at the push.
    fn prefetchPushedDest(self: *Codegen, value: u256, next_pc: u32) Error!void {
        if (!self.an.has_dynamic_jump) return;
        if (self.an.destBlock(value) == null) return;
        if (next_pc < self.code.len) {
            const next = self.code[next_pc];
            if (next == 0x56 or next == 0x57) return;
        }
        const at = try self.e.prefetchRipPlaceholder();
        try self.dest_prefetches.append(self.allocator, .{ .at = at, .pc = @intCast(value) });
    }

    fn staticTarget(self: *Codegen, target: u256) Label {
        const index = self.an.destBlock(target) orelse return exit_invalid_jump;
        return blockLabel(index);
    }

    fn x86Carry(self: *const Codegen, blk: analysis.Block) u8 {
        if (blk.carry == 0) return 0;
        return @intCast(@min(blk.carry, lower.maxCarry(self.count_budget)));
    }

    pub const StaticTarget = struct { label: Label, carry: u8 };

    fn resolveStaticTargetIndex(self: *const Codegen, index: u32) StaticTarget {
        const blk = self.an.blocks.items[index];
        const carry = self.x86Carry(blk);
        const bounds_ok = self.st.availItemsAfterSync() >= @as(i64, blk.min_stack) and
            self.st.availHeadroomAfterSync() >= @as(i64, blk.max_growth);
        if (carry > 0) {
            if (bounds_ok and self.st.slots.items.len >= carry) {
                return .{ .label = checkedLabel(index), .carry = carry };
            }
            return .{ .label = blockLabel(index), .carry = 0 };
        }
        if (bounds_ok) {
            return .{ .label = checkedLabel(index), .carry = 0 };
        }
        return .{ .label = blockLabel(index), .carry = 0 };
    }

    pub fn resolveStaticTarget(self: *const Codegen, target: u256) StaticTarget {
        const index = self.an.destBlock(target) orelse return .{ .label = exit_invalid_jump, .carry = 0 };
        return self.resolveStaticTargetIndex(index);
    }

    pub fn emitCondBranch(self: *Codegen, cond: x86.Cond, target_pc: u256) Error!void {
        const blocks = self.an.blocks.items;
        const index = self.an.destBlock(target_pc) orelse return self.jcc(cond, exit_invalid_jump);
        const cur = self.cur_block_idx;
        // Solidity require()/overflow check pattern: hot block ends in JUMPI to a hot
        // target while its fallthrough (cur + 1) is an outlined cold REVERT/INVALID
        // block. Resolve stack bounds before flushing, flush+sync inline (MOV/MOVDQU/LEA
        // preserve flags!), emit a not-taken branch on `!cond` to the cold tail, and
        // either fall straight through into `next_hot_idx` (0 taken jumps!) or jump
        // directly without an out-of-line edge stub.
        if (!blocks[cur].is_cold and blocks[cur].falls_through and
            cur + 1 < blocks.len and blocks[cur + 1].is_cold and !blocks[index].is_cold)
        {
            const res = self.resolveStaticTargetIndex(index);
            try self.st.flush();
            try self.st.sync();
            try self.jcc(cond.invert(), blockLabel(cur + 1));
            self.inverted_cold_skip = true;
            if (index == self.next_hot_idx and self.x86Carry(blocks[index]) == 0 and
                (!self.hasHeaderStub(index) or res.label == checkedLabel(index)))
            {
                return;
            }
            if (res.carry > 0) return self.jmp(blockLabel(index));
            return self.jmp(res.label);
        }
        if (self.st.slots.items.len > max_edge_window) {
            // Flush + sync use only MOV/MOVDQU/LEA, preserving flags for `jcc`.
            try self.st.flush();
            try self.st.sync();
            return self.jcc(cond, blockLabel(index));
        }
        const res = self.resolveStaticTargetIndex(index);
        if (res.carry == 0 and self.st.isFlushedSynced()) {
            return self.jcc(cond, res.label);
        }
        // A backedge whose carried items are already in place needs no stub.
        if (res.carry > 0 and try self.st.carryInPlace(res.carry)) return self.jcc(cond, res.label);
        const entry = try self.newLabel();
        const start: u32 = @intCast(self.saved_slots.items.len);
        try self.saved_slots.appendSlice(self.allocator, self.st.slots.items);
        try self.edges.append(self.allocator, .{
            .entry = entry,
            .target = res.label,
            .start = start,
            .len = @intCast(self.st.slots.items.len),
            .synced = self.st.synced,
            .carry = res.carry,
            .block_idx = @intCast(self.cur_block_idx),
            .clean_consts = self.st.entry_consts_clean,
        });
        try self.jcc(cond, entry);
    }

    fn hasHeaderStub(self: *const Codegen, index: usize) bool {
        const blocks = self.an.blocks.items;
        const block = blocks[index];
        if (self.x86Carry(block) > 0) return true;
        const falls_in = index > 0 and blocks[index - 1].falls_through;
        return block.is_dest and !falls_in and (block.min_stack > 0 or block.max_growth > 0);
    }

    /// Emits underflow (`items`) and overflow (`growth`) checks using the invariant
    /// `stack_base - stack_limit == root.stack_capacity * 32`, eliminating
    /// `[R.ctx + stack_limit]` loads and collapsing combined checks into one branch.
    fn emitStackChecks(self: *Codegen, items: u64, growth: i64) Error!void {
        const e = &self.e;
        const g: u64 = if (growth > 0) @intCast(growth) else 0;
        if (items == 0 and g == 0) return;
        if (items > 0 and g > 0) {
            if (items + g > root.stack_capacity) {
                if (items <= root.stack_capacity) {
                    try e.load(.rax, R.ctx, ctxOffset("stack_base"));
                    try e.aluRR(.sub, .rax, R.sp);
                    try self.aluConst(.cmp, .rax, items * 32);
                    try self.jcc(.b, exit_underflow);
                } else {
                    return self.jmp(exit_underflow);
                }
                return self.jmp(exit_overflow);
            }
            try e.load(.rax, R.ctx, ctxOffset("stack_base"));
            try e.aluRR(.sub, .rax, R.sp);
            try self.aluConst(.sub, .rax, items * 32);
            try self.aluConst(.cmp, .rax, (root.stack_capacity - items - g) * 32);
            try self.jcc(.a, exit_stack_bounds);
            return;
        }
        if (items > 0) {
            if (items > root.stack_capacity) return self.jmp(exit_underflow);
            try e.load(.rax, R.ctx, ctxOffset("stack_base"));
            try e.aluRR(.sub, .rax, R.sp);
            try self.aluConst(.cmp, .rax, items * 32);
            try self.jcc(.b, exit_underflow);
            return;
        }
        if (g > root.stack_capacity) return self.jmp(exit_overflow);
        try e.load(.rax, R.ctx, ctxOffset("stack_base"));
        try e.aluRR(.sub, .rax, R.sp);
        try self.aluConst(.cmp, .rax, (root.stack_capacity - g) * 32);
        try self.jcc(.a, exit_overflow);
    }

    fn emitBlock(self: *Codegen, index: usize) Error!void {
        const blocks = self.an.blocks.items;
        const block = blocks[index];
        self.cur_block_idx = index;
        self.inverted_cold_skip = false;
        self.extra_seg_cursor = block.extra_seg_start;
        const seg_gas: u64 = block.first_seg_gas;
        const continues_cfg = index > 0 and !block.is_dest and !block.is_cold and !blocks[index - 1].is_cold and blocks[index - 1].falls_through;
        const continues = continues_cfg and self.st.slots.items.len <= 32;
        if (!continues_cfg) self.known_mem_bound = self.entry_mem_bound;

        const prev_fell_into_carry = self.fell_into_carry;
        self.fell_into_carry = false;
        const hdr_carry = self.x86Carry(block);
        const falls_in = index > 0 and blocks[index - 1].falls_through;
        const split_checked = !continues and self.hasHeaderStub(index);
        if (split_checked) {
            self.known_mem_bound = self.entry_mem_bound;
            if (continues_cfg) {
                try self.st.flush();
                try self.st.sync();
            }
            if (falls_in and !prev_fell_into_carry) {
                try self.jmp(blockLabel(index));
            }
            self.bind(checkedLabel(index));
            if (self.count_budget) {
                try self.aluConst(.sub, R.budget, block.count);
                try self.jcc(.b, exit_budget);
            }
            try self.chargeGas(seg_gas);
            self.seg_remaining_gas = seg_gas;
            const body = try self.newLabel();
            self.bind(body);
            try self.header_stubs.append(self.allocator, .{
                .index = index,
                .body = body,
                .seg_gas = seg_gas,
                .carry = hdr_carry,
            });
            try self.st.beginCarried(block.min_stack, block.max_growth, hdr_carry);
            self.st.applyEntryConsts(self.an.blockEntryConsts(index), hdr_carry);
        } else if (!continues) {
            if (continues_cfg) {
                try self.st.flush();
                try self.st.sync();
            }
            self.bind(blockLabel(index));
            self.bind(checkedLabel(index));
            if (self.count_budget) {
                try self.aluConst(.sub, R.budget, block.count);
                try self.jcc(.b, exit_budget);
            }
            try self.chargeGas(seg_gas);
            self.seg_remaining_gas = seg_gas;
            try self.emitStackChecks(block.min_stack, block.max_growth);
            try self.st.begin(block.min_stack, block.max_growth);
            self.st.applyEntryConsts(self.an.blockEntryConsts(index), 0);
        } else {
            // Continuing from the fallthrough predecessor with live virtual slots!
            self.bind(blockLabel(index));
            self.bind(checkedLabel(index));
            if (self.count_budget) {
                try self.aluConst(.sub, R.budget, block.count);
                try self.jcc(.b, exit_budget);
            }
            try self.chargeGas(seg_gas);
            self.seg_remaining_gas = seg_gas;
            const cur_len = self.st.slots.items.len;
            const extra: usize = if (block.min_stack > cur_len) block.min_stack - cur_len else 0;
            const check_items: u64 = if (extra > 0) blk: {
                const need_below_sp: u64 = (@as(u64, self.st.synced) + @as(u64, extra)) * 32;
                const have_below_sp: i64 = @as(i64, self.st.max_disp) + 32;
                break :blk if (@as(i64, @intCast(need_below_sp)) > have_below_sp)
                    @as(u64, self.st.synced) + @as(u64, extra)
                else
                    0;
            } else 0;
            const above: i64 = @as(i64, @intCast(cur_len)) - @as(i64, @intCast(self.st.synced));
            const need_above: i64 = above + @as(i64, block.max_growth);
            const checked_above: i64 = @divExact(-@as(i64, self.st.min_disp), 32);
            const check_growth: i64 = if (need_above > checked_above) need_above else 0;
            try self.emitStackChecks(check_items, check_growth);
            if (extra > 0) try self.st.extend(extra);
            if (check_growth > 0) {
                self.st.min_disp = -@as(i32, @intCast(need_above)) * 32;
            }
        }

        var pc: u32 = block.start_pc;
        var segment_ended = false;
        while (pc < block.end_pc) {
            if (segment_ended) {
                const seg: u64 = self.an.extra_seg_gas.items[self.extra_seg_cursor];
                self.extra_seg_cursor += 1;
                try self.chargeGas(seg);
                self.seg_remaining_gas = seg;
            }
            const instr = Instr.decode(self.code, self.kinds, pc);
            if (instr.kind == .jumpdest) {
                // A JUMPDEST inside a block emits no code: charge the whole run at once.
                const run = self.jumpdestRun(pc, block.end_pc);
                self.seg_remaining_gas -= @as(u64, run) * instr.shape().gas;
                segment_ended = false;
                pc += run;
                continue;
            }
            self.seg_remaining_gas -= instr.shape().gas;
            segment_ended = instr.kind.endsSegment();
            const next_pc = try self.emitInstr(instr, block.end_pc);
            var skipped = instr.next();
            while (skipped < next_pc and skipped < block.end_pc) {
                const skipped_instr = Instr.decode(self.code, self.kinds, skipped);
                self.seg_remaining_gas -= skipped_instr.shape().gas;
                skipped = skipped_instr.next();
            }
            pc = next_pc;
        }
        if (block.falls_through) {
            if (self.inverted_cold_skip) return;
            if (index + 1 < blocks.len and blocks[index + 1].is_cold) {
                try self.st.flush();
                try self.st.sync();
                try self.jmp(blockLabel(index + 1));
                return;
            }
            const next_continues = (index + 1 < blocks.len) and !blocks[index + 1].is_dest and
                self.st.slots.items.len <= 32;
            if (!next_continues) {
                if (index + 1 < blocks.len) {
                    const next_blk = blocks[index + 1];
                    const next_carry = self.x86Carry(next_blk);
                    const bounds_ok = self.st.availItemsAfterSync() >= @as(i64, next_blk.min_stack) and
                        self.st.availHeadroomAfterSync() >= @as(i64, next_blk.max_growth);
                    if (next_carry > 0 and bounds_ok and self.st.slots.items.len >= next_carry) {
                        try self.st.transferCarry(next_carry);
                        self.fell_into_carry = true;
                        return;
                    }
                }
                try self.st.flush();
                try self.st.sync();
                if (index + 1 == blocks.len) try self.exitWith(.stop);
            }
        }
    }

    /// Number of consecutive JUMPDEST bytes from the JUMPDEST at `pc` to `end_pc`.
    fn jumpdestRun(self: *const Codegen, pc: u32, end_pc: u32) u32 {
        const end: u32 = @intCast(analysis.jumpdestRunEnd(self.code, pc));
        return @min(end, end_pc) - pc;
    }

    pub fn isParamPush(self: *const Codegen, pc: u32) bool {
        if (self.param_pushes) |mask| return mask.contains(pc);
        return false;
    }

    /// Loads a parameterized 32-byte big-endian `PUSH32` immediate directly
    /// from `[ctx.code_ptr + pc + 1]` and converts it to little-endian limbs.
    fn pushTemplatePush32(self: *Codegen, pc: u32) Error!void {
        const e = &self.e;
        const dest = try self.st.allocPush();
        try e.load(.rcx, R.ctx, ctxOffset("code_ptr"));
        const base: i32 = @intCast(pc + 1);
        inline for (0..4) |limb| {
            const byte_off: i32 = base + @as(i32, @intCast((3 - limb) * 8));
            if (self.use_movbe) {
                try e.movbeLoad(.rax, .rcx, byte_off);
            } else {
                try e.load(.rax, .rcx, byte_off);
                try e.bswap(.rax);
            }
            try e.store(R.sp, dest + @as(i32, @intCast(limb * 8)), .rax);
        }
    }

    /// Emits one instruction and returns the pc of the next one to emit. A
    /// comparison consumes the ISZEROs that follow it, and a JUMPI with a
    /// constant destination after those.
    fn emitInstr(self: *Codegen, instr: Instr, end_pc: u32) Error!u32 {
        const st = &self.st;
        const helper = instr.shape().helper;
        switch (instr.kind) {
            .push => if (self.isParamPush(instr.pc)) {
                try self.pushTemplatePush32(instr.pc);
            } else {
                const value = instr.immediate(self.code);
                // PUSH0 has no immediate; PUSHn has n bytes of it.
                try self.prefetchPushedDest(value, @as(u32, instr.pc) + 1 + (instr.op - 0x5F));
                try st.pushConst(value);
            },
            .pc => try st.pushConst(instr.pc),
            .pop => try st.drop(1),
            .dup => try lower.dup(st, instr.op - 0x7F),
            .swap => try lower.swap(st, instr.op - 0x8F),
            .calldatasize => try self.pushField(ctxOffset("calldata_len")),
            .codesize => if (self.is_template) {
                try self.pushField(ctxOffset("code_len"));
            } else {
                try st.pushConst(self.code.len);
            },
            .env_address, .env_word => try self.pushEnv(instr),
            .env_u64 => try self.pushField(instr.shape().helper),
            .msize => try self.pushField(ctxOffset("memory_len")),
            .gas => {
                if (self.seg_remaining_gas == 0) {
                    try lower.pushReg(st, R.gas);
                } else if (std.math.cast(i32, self.seg_remaining_gas)) |imm| {
                    try self.e.lea(.rax, R.gas, imm);
                    try lower.pushReg(st, .rax);
                } else {
                    try self.e.movRR(.rax, R.gas);
                    try self.aluConst(.add, .rax, self.seg_remaining_gas);
                    try lower.pushReg(st, .rax);
                }
            },
            .add, .sub, .or_, .xor => try lower.binaryCg(self, instr.op),
            .and_ => {
                if (try x86_64_fast.tryFusedAndBranch(self, instr, end_pc)) |next_pc| return next_pc;
                try lower.binaryCg(self, instr.op);
            },
            .mul => try lower.mul(self),
            .lt, .gt, .slt, .sgt, .eq, .iszero => return self.emitCompare(instr, end_pc),
            .not => try lower.not(st),
            .binary_helper => switch (instr.op) {
                0x04, 0x06 => try lower.divMod(self, instr),
                0x05, 0x07 => try lower.sdivMod(self, instr),
                0x0B => try lower.signExtendOp(self, instr),
                0x1A => try lower.byteOp(self, instr),
                0x1B, 0x1C, 0x1D => try lower.shiftOp(self, instr),
                else => try lower.pureHelper(self, instr),
            },
            .unary_helper => try lower.clz(self),
            .ternary_helper => try x86_64_fast.emitTernaryMod(self, instr),
            .calldataload => {
                if (self.peekProjectedShift(instr, end_pc)) |proj| {
                    try lower.loadWordProjected(self, .calldataload, helper, proj.signed, proj.amount);
                    return proj.next_pc;
                }
                if (self.peekProjectedMask(instr, end_pc)) |proj| {
                    try x86_64_fast.loadWordMasked(self, .calldataload, helper, proj.mask);
                    return proj.next_pc;
                }
                if (self.peekFusedAccum(instr, end_pc)) |acc| {
                    if (try x86_64_fast.tryLoadWordFusedAccum(self, .calldataload, helper, acc.op)) {
                        return acc.next_pc;
                    }
                }
                try lower.loadWord(self, .calldataload, helper);
            },
            .mload => {
                if (self.peekProjectedShift(instr, end_pc)) |proj| {
                    try lower.loadWordProjected(self, .mload, helper, proj.signed, proj.amount);
                    return proj.next_pc;
                }
                if (self.peekProjectedMask(instr, end_pc)) |proj| {
                    try x86_64_fast.loadWordMasked(self, .mload, helper, proj.mask);
                    return proj.next_pc;
                }
                if (self.peekFusedAccum(instr, end_pc)) |acc| {
                    if (try x86_64_fast.tryLoadWordFusedAccum(self, .mload, helper, acc.op)) {
                        return acc.next_pc;
                    }
                }
                try lower.loadWord(self, .mload, helper);
            },
            .mstore => try lower.storeWord(self, .mstore, helper),
            .mstore8 => try lower.storeWord(self, .mstore8, helper),
            .exp => try self.emitExp(helper),
            .keccak => {
                if (try st.known(1)) |size_val| {
                    if (size_val == 0) {
                        try st.drop(2);
                        try st.pushConst(0xc5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470);
                        return instr.next();
                    }
                }
                try self.ctxCall(helper, null, 2, 1);
            },
            .mcopy => try lower.mcopy(self, helper),
            .host, .host_exit => try self.emitHost(instr),
            .stop, .invalid, .jumpdest, .ret, .revert, .jump, .jumpi => try self.emitControl(instr),
            .unsupported => return error.UnsupportedOpcode,
        }
        return instr.next();
    }

    const ProjectedShift = struct {
        signed: bool,
        amount: u6,
        next_pc: u32,
    };

    /// Matches `MLOAD/CALLDATALOAD; PUSH (192..255); SHR/SAR` within the current block.
    fn peekProjectedShift(self: *const Codegen, instr: Instr, end_pc: u32) ?ProjectedShift {
        const p1 = instr.next();
        if (p1 >= end_pc) return null;
        const push_instr = Instr.decode(self.code, self.kinds, p1);
        if (push_instr.kind != .push or self.isParamPush(push_instr.pc)) return null;
        const p2 = push_instr.next();
        if (p2 >= end_pc) return null;
        const shift_instr = Instr.decode(self.code, self.kinds, p2);
        if (shift_instr.kind != .binary_helper) return null;
        if (shift_instr.op != 0x1C and shift_instr.op != 0x1D) return null;
        const shift_val = push_instr.immediate(self.code);
        if (shift_val < 192 or shift_val > 255) return null;
        return .{
            .signed = shift_instr.op == 0x1D,
            .amount = @intCast(shift_val - 192),
            .next_pc = shift_instr.next(),
        };
    }

    const ProjectedMask = struct {
        mask: u64,
        next_pc: u32,
    };

    /// Matches `MLOAD/CALLDATALOAD; PUSH (1..u64::MAX); AND` within the current block.
    fn peekProjectedMask(self: *const Codegen, instr: Instr, end_pc: u32) ?ProjectedMask {
        const p1 = instr.next();
        if (p1 >= end_pc) return null;
        const push_instr = Instr.decode(self.code, self.kinds, p1);
        if (push_instr.kind != .push or self.isParamPush(push_instr.pc)) return null;
        const p2 = push_instr.next();
        if (p2 >= end_pc) return null;
        const and_instr = Instr.decode(self.code, self.kinds, p2);
        if (and_instr.kind != .and_) return null;
        const mask_val = push_instr.immediate(self.code);
        if (mask_val == 0 or mask_val > std.math.maxInt(u64)) return null;
        return .{ .mask = @intCast(mask_val), .next_pc = and_instr.next() };
    }

    const FusedAccum = struct {
        op: AccumOp,
        next_pc: u32,
    };

    /// Matches `MLOAD/CALLDATALOAD; ADD/AND/OR/XOR` within the current block.
    fn peekFusedAccum(self: *const Codegen, instr: Instr, end_pc: u32) ?FusedAccum {
        const p1 = instr.next();
        if (p1 >= end_pc) return null;
        const next_instr = Instr.decode(self.code, self.kinds, p1);
        const op: AccumOp = switch (next_instr.kind) {
            .add => .add,
            .and_ => .@"and",
            .or_ => .@"or",
            .xor => .xor,
            else => return null,
        };
        return .{ .op = op, .next_pc = next_instr.next() };
    }

    fn expByteLen(e: u256) u64 {
        if (e == 0) return 0;
        return (@as(u64, 256 - @clz(e)) + 7) >> 3;
    }

    fn powMod256(base_in: u256, exp_in: u256) u256 {
        var result: u256 = 1;
        var base: u256 = base_in;
        var exp: u256 = exp_in;
        while (exp != 0) : (exp >>= 1) {
            if ((exp & 1) != 0) result *%= base;
            base *%= base;
        }
        return result;
    }

    /// EXP(base, exponent): folds constant exponents (const^const, x^0, x^1, x^2)
    /// with exact EIP-160 dynamic byte gas; falls back to the helper otherwise.
    fn emitExp(self: *Codegen, helper: u16) Error!void {
        const st = &self.st;
        if (try st.known(1)) |exp| {
            const dyn_gas: u64 = expByteLen(exp) * @as(u64, self.exp_byte_gas);
            if (try st.known(0)) |base| {
                try st.drop(2);
                try self.chargeGas(dyn_gas);
                return st.pushConst(powMod256(base, exp));
            }
            if (exp == 0) {
                try st.drop(2);
                return st.pushConst(1);
            }
            if (exp == 1) {
                const base = try st.popRaw();
                try st.drop(1);
                try self.chargeGas(dyn_gas);
                return st.pushSlotOwned(base);
            }
            if (exp == 2) {
                const base = try st.popRaw();
                try st.drop(1);
                try self.chargeGas(dyn_gas);
                try st.pushSlotOwned(base);
                try lower.dup(st, 1);
                return lower.mul(self);
            }
        } else if (try st.known(0)) |base| {
            if (try x86_64_fast.tryEmitExpPow2(self, base)) return;
        }
        return self.ctxCall(helper, self.exp_byte_gas, 2, 1);
    }

    /// Pushes the 64-bit context field at `field`.
    fn pushField(self: *Codegen, field: i32) Error!void {
        try self.e.load(.rax, R.ctx, field);
        try lower.pushReg(&self.st, .rax);
    }

    /// Pushes ADDRESS, CALLER (three limbs; the fourth is zero by contract)
    /// or CALLVALUE from the context. Uses `.reg256` directly when enough
    /// allocatable registers are free so common guards (`CALLVALUE; ISZERO; JUMPI`,
    /// `CALLER; EQ`) avoid stack round-trips.
    fn pushEnv(self: *Codegen, instr: Instr) Error!void {
        const e = &self.e;
        const field: i32 = instr.shape().helper;
        const count: usize = if (instr.kind == .env_address) 3 else 4;
        if (@popCount(self.st.free_mask) >= count) {
            var limbs: lower.RegLimbs = .{ null, null, null, null };
            for (0..count) |limb| {
                const r = self.st.tryAllocFreeReg().?;
                try e.load(r, R.ctx, field + @as(i32, @intCast(8 * limb)));
                limbs[limb] = r;
            }
            return self.st.pushSlotOwned(.{ .reg256 = limbs });
        }
        const dest = try self.st.allocPush();
        for (0..count) |limb| {
            const off: i32 = @intCast(8 * limb);
            try e.load(.rax, R.ctx, field + off);
            try e.store(R.sp, dest + off, .rax);
        }
        if (count == 3) try e.storeImm32(R.sp, dest + 24, 0);
    }

    /// The flush and sync between a comparison and its branch are MOVs and
    /// one LEA, none of which changes a flag.
    fn emitCompare(self: *Codegen, instr: Instr, end_pc: u32) Error!u32 {
        const st = &self.st;
        var cond = (try lower.compare(st, instr.op)) orelse return instr.next();
        var pc = instr.next();
        while (pc < end_pc) {
            const following = Instr.decode(self.code, self.kinds, pc);
            if (following.kind != .iszero) break;
            cond = cond.invert();
            pc = following.next();
        }
        if (pc < end_pc) {
            const push = Instr.decode(self.code, self.kinds, pc);
            if (push.kind == .push and !self.isParamPush(push.pc) and push.next() < end_pc) {
                const jump = Instr.decode(self.code, self.kinds, push.next());
                if (jump.kind == .jumpi) {
                    try self.emitCondBranch(cond, push.immediate(self.code));
                    return jump.next();
                }
            }
        }
        try lower.pushBool(st, cond);
        return pc;
    }

    fn emitControl(self: *Codegen, instr: Instr) Error!void {
        const st = &self.st;
        switch (instr.kind) {
            .stop => {
                try st.flush();
                try st.sync();
                try self.exitWith(.stop);
            },
            .invalid => try self.jmp(exit_invalid_opcode),
            .jumpdest => {},
            .ret, .revert => try self.emitReturn(instr.kind == .revert),
            .jump => {
                const dest = (try st.known(0)) orelse self.an.resolvedTarget(instr.pc);
                if (dest) |target| {
                    try st.drop(1);
                    const res = self.resolveStaticTarget(target);
                    if (res.carry > 0) {
                        try st.transferCarry(res.carry);
                    } else {
                        try st.flush();
                        try st.sync();
                    }
                    try self.jmp(res.label);
                } else {
                    try st.flush();
                    try st.drop(1);
                    try st.sync();
                    try self.dynamicJump(-32);
                }
            },
            .jumpi => try self.emitJumpi(instr.pc),
            else => return error.UnsupportedOpcode,
        }
    }

    /// Inline RETURN / REVERT fast path: avoids C-ABI `ret` call when `size == 0`
    /// or `offset + size <= memory_len`, falling back to `ctx.helpers.ret` only
    /// when memory must expand or bounds overflow.
    fn emitReturn(self: *Codegen, revert: bool) Error!void {
        const st = &self.st;
        const e = &self.e;
        const exit_code: ExitCode = if (revert) .revert else .return_ok;
        if (!self.inline_return) {
            try st.flush();
            try st.sync();
            try self.ctxCallBody(helperOffset("ret"), @intFromBool(revert));
            return self.exitWith(exit_code);
        }
        if (try st.known(1)) |sz| {
            if (sz == 0) {
                try st.drop(2);
                try st.flush();
                try st.sync();
                try e.storeImm32(R.ctx, ctxOffset("output_offset"), 0);
                try e.storeImm32(R.ctx, ctxOffset("output_len"), 0);
                return self.exitWith(exit_code);
            }
            if (try st.known(0)) |off| {
                if (off <= std.math.maxInt(u32) and sz <= std.math.maxInt(u32) and
                    @as(u64, @intCast(off)) + @as(u64, @intCast(sz)) <= self.known_mem_bound)
                {
                    try st.drop(2);
                    try st.flush();
                    try st.sync();
                    try self.storeCtxU64(ctxOffset("output_offset"), @intCast(off));
                    try self.storeCtxU64(ctxOffset("output_len"), @intCast(sz));
                    return self.exitWith(exit_code);
                }
            }
        }
        try st.flush();
        try st.sync();
        const slow = try self.newLabel();
        const zero_out = try self.newLabel();
        try e.load(.rax, R.sp, 40);
        try e.aluRM(.@"or", .rax, R.sp, 48);
        try e.aluRM(.@"or", .rax, R.sp, 56);
        try self.jcc(.ne, slow);
        try e.load(.rdx, R.sp, 32); // rdx = size
        try e.testRR(.rdx, .rdx);
        try self.jcc(.e, zero_out);
        try e.load(.rax, R.sp, 8);
        try e.aluRM(.@"or", .rax, R.sp, 16);
        try e.aluRM(.@"or", .rax, R.sp, 24);
        try self.jcc(.ne, slow);
        try e.load(.rax, R.sp, 0); // rax = off
        try e.load(.rcx, R.ctx, ctxOffset("memory_len"));
        try e.aluRR(.sub, .rcx, .rdx);
        try self.jcc(.b, slow);
        try e.aluRR(.cmp, .rax, .rcx);
        try self.jcc(.a, slow);
        try e.store(R.ctx, ctxOffset("output_offset"), .rax);
        try e.store(R.ctx, ctxOffset("output_len"), .rdx);
        try e.lea(R.sp, R.sp, 64);
        try self.exitWith(exit_code);
        self.bind(zero_out);
        try e.storeImm32(R.ctx, ctxOffset("output_offset"), 0);
        try e.storeImm32(R.ctx, ctxOffset("output_len"), 0);
        try e.lea(R.sp, R.sp, 64);
        try self.exitWith(exit_code);
        self.bind(slow);
        try self.ctxCallBody(helperOffset("ret"), @intFromBool(revert));
        try self.exitWith(exit_code);
    }

    fn storeCtxU64(self: *Codegen, field: i32, value: u64) Error!void {
        if (std.math.cast(i32, value)) |imm| return self.e.storeImm32(R.ctx, field, imm);
        try self.e.movImm(.rax, value);
        return self.e.store(R.ctx, field, .rax);
    }

    /// Jumps to a known destination directly, else to the one in the slot at
    /// `[r13 + at]`.
    fn jumpTo(self: *Codegen, dest: ?u256, at: i32) Error!void {
        const target = dest orelse return self.dynamicJump(at);
        try self.jmp(self.staticTarget(target));
    }

    /// JUMPI. An unknown operand is always in its slot. Once both operands
    /// are popped and the stack is synced, the destination's slot is at
    /// `[r13 - 64]` and the condition's at `[r13 - 32]`.
    fn emitJumpi(self: *Codegen, pc: u16) Error!void {
        const st = &self.st;
        const e = &self.e;
        const dest = (try st.known(0)) orelse self.an.resolvedTarget(pc);
        const condition = try st.known(1);
        if (dest != null and condition != null) {
            try st.drop(2);
            if (condition.? != 0) {
                const res = self.resolveStaticTarget(dest.?);
                if (res.carry > 0) {
                    try st.transferCarry(res.carry);
                } else {
                    try st.flush();
                    try st.sync();
                }
                try self.jmp(res.label);
            }
            return;
        }
        if (dest) |target| {
            const cond_op = try st.operand(1);
            switch (cond_op) {
                .reg64 => |r| try e.testRR(r, r),
                .reg256 => |limbs| {
                    var first = true;
                    for (limbs) |mr| {
                        if (mr) |r| {
                            if (first) {
                                try e.movRR(.rax, r);
                                first = false;
                            } else {
                                try e.aluRR(.@"or", .rax, r);
                            }
                        }
                    }
                    if (first) {
                        try st.drop(2);
                        return;
                    }
                    try e.testRR(.rax, .rax);
                },
                .mem => |cond_mem| {
                    try e.load(.rax, R.sp, cond_mem);
                    try e.aluRM(.@"or", .rax, R.sp, cond_mem + 8);
                    try e.aluRM(.@"or", .rax, R.sp, cond_mem + 16);
                    try e.aluRM(.@"or", .rax, R.sp, cond_mem + 24);
                },
                .constant => |value| {
                    try st.drop(2);
                    if (value != 0) {
                        const res = self.resolveStaticTarget(target);
                        if (res.carry > 0) {
                            try st.transferCarry(res.carry);
                        } else {
                            try st.flush();
                            try st.sync();
                        }
                        try self.jmp(res.label);
                    }
                    return;
                },
            }
            try st.drop(2);
            try self.emitCondBranch(.ne, target);
            return;
        }
        try st.flush();
        try st.drop(2);
        try st.sync();
        if (condition) |value| {
            if (value != 0) try self.dynamicJump(-64);
            return;
        }
        try e.load(.rax, R.sp, -32);
        try e.aluRM(.@"or", .rax, R.sp, -24);
        try e.aluRM(.@"or", .rax, R.sp, -16);
        try e.aluRM(.@"or", .rax, R.sp, -8);
        const skip = try self.newLabel();
        try self.jcc(.e, skip);
        try self.dynamicJump(-64);
        self.bind(skip);
    }

    fn emitEdgeStubs(self: *Codegen) Error!void {
        var tmp = lower.Stack{ .e = &self.e, .allocator = self.allocator };
        defer tmp.deinit();
        tmp.setBudgetMode(self.count_budget);
        for (self.edges.items) |edge| {
            self.bind(edge.entry);
            tmp.slots.clearRetainingCapacity();
            tmp.refs = @splat(0);
            tmp.free_mask = tmp.alloc_mask;
            const slice = self.saved_slots.items[edge.start..][0..edge.len];
            try tmp.slots.appendSlice(self.allocator, slice);
            for (slice) |sl| tmp.retainSlot(sl);
            tmp.synced = edge.synced;
            tmp.entry_consts_ptr = self.an.blockEntryConsts(edge.block_idx);
            tmp.entry_consts_clean = edge.clean_consts;
            if (edge.carry > 0) {
                try tmp.transferCarry(edge.carry);
            } else {
                try tmp.flush();
                try tmp.sync();
            }
            try self.jmp(edge.target);
        }
    }

    /// Shared out-of-line within-capacity memory expansion routine for `MSTORE`,
    /// `MLOAD`, and `MSTORE8`: entered via `call rel32` with `rax = last_byte`
    /// (`offset + 31` for word ops, `offset` for `MSTORE8`), clobbers only
    /// `rax, rcx, rdx, xmm0` plus caller scratch `[rsp+8..23]` (zero live-reg
    /// spills and zero C-ABI calls). Returns `ZF=1` (`eax=0`) on growth success or
    /// `ZF=0` (`eax=1`) when fallback to the C helper is required.
    fn emitMemFastGrow(self: *Codegen) Error!void {
        const e = &self.e;
        const max_inline_off: u64 = 0x10_0000;
        const fail = try self.newLabel();
        const zero_loop = try self.newLabel();
        try e.aluRI(.cmp, .rax, @intCast(max_inline_off));
        try self.jcc(.a, fail);
        try e.load(.rcx, R.ctx, ctxOffset("helpers"));
        try e.aluMI(.cmp, .rcx, helperOffset("memory_resize"), 0);
        try self.jcc(.ne, fail);
        try e.aluRI(.add, .rax, 32);
        try e.movRR(.rcx, .rax);
        try e.shrImm(.rcx, 5);
        try e.movRR(.rax, .rcx);
        try e.shlImm(.rax, 5);
        try e.aluRM(.cmp, .rax, R.ctx, ctxOffset("memory_cap"));
        try self.jcc(.a, fail);
        try e.aluRM(.cmp, .rax, R.ctx, ctxOffset("memory_limit"));
        try self.jcc(.a, fail);
        try e.aluMI(.cmp, R.ctx, ctxOffset("memory_ptr"), 0);
        try self.jcc(.e, fail);
        // Caller prologue reserves a 32-byte-aligned 128-byte scratch frame at
        // caller `[rsp+0..127]` which holds no live state across slow stubs.
        // After `call routine_mem_grow` pushes the 8-byte return address, those
        // two scratch slots sit at `[rsp+8]` (new_len) and `[rsp+16]` (new_cost).
        try e.store(.rsp, 8, .rax);
        try e.movRR(.rdx, .rcx);
        try e.imulRR(.rdx, .rcx);
        try e.shrImm(.rdx, 9);
        try e.movRR(.rax, .rcx);
        try e.aluRR(.add, .rcx, .rcx);
        try e.aluRR(.add, .rcx, .rax);
        try e.aluRR(.add, .rdx, .rcx);
        try e.store(.rsp, 16, .rdx);
        try e.aluRM(.sub, .rdx, R.ctx, ctxOffset("memory_cost"));
        try e.aluRR(.cmp, R.gas, .rdx);
        try self.jcc(.b, fail);
        try e.aluRR(.sub, R.gas, .rdx);
        try e.load(.rax, R.ctx, ctxOffset("memory_ptr"));
        try e.load(.rcx, R.ctx, ctxOffset("memory_len"));
        try e.aluRR(.add, .rcx, .rax);
        try e.load(.rdx, .rsp, 8);
        try e.aluRR(.add, .rdx, .rax);
        try e.xorpsRR(0, 0);
        self.bind(zero_loop);
        try e.movdquStore(.rcx, 0, 0);
        try e.movdquStore(.rcx, 16, 0);
        try e.aluRI(.add, .rcx, 32);
        try e.aluRR(.cmp, .rcx, .rdx);
        try self.jcc(.b, zero_loop);
        try e.load(.rax, .rsp, 8);
        try e.store(R.ctx, ctxOffset("memory_len"), .rax);
        try e.load(.rax, .rsp, 16);
        try e.store(R.ctx, ctxOffset("memory_cost"), .rax);
        try e.aluRR(.xor, .rax, .rax); // ZF = 1 (success)
        try e.ret();
        self.bind(fail);
        try e.movImm(.rax, 1);
        try e.testRR32(.rax, .rax); // ZF = 0 (fallback)
        try e.ret();
    }

    fn emitMemSlowStubs(self: *Codegen) Error!void {
        const e = &self.e;
        for (self.mem_stubs.items) |stub| {
            self.bind(stub.entry);
            if (stub.rejoin_op) |rejoin| {
                const max_inline_off: u64 = 0x10_0000;
                const extra: u64 = if (stub.kind == .mstore8) 0 else 31;
                if (stub.off_op != .constant or stub.off_op.constant +| extra <= max_inline_off) {
                    const fallback = try self.newLabel();
                    if (stub.off_op == .constant) {
                        try e.movImm(.rax, @intCast(stub.off_op.constant + extra));
                    } else {
                        try lower.offsetOpToRax(self, stub.off_op, fallback);
                        if (extra != 0) {
                            try e.aluRI(.add, .rax, @intCast(extra));
                            try self.jcc(.b, fallback);
                        }
                    }
                    try self.callRoutine(.mem_grow);
                    try self.jcc(.e, rejoin);
                    self.bind(fallback);
                }
            }
            try lower.Stack.storeSlotTo(e, .rsp, 0, stub.off_op);
            if (stub.kind == .mstore or stub.kind == .mstore8 or stub.kind == .storage_store) {
                try lower.Stack.storeSlotTo(e, .rsp, 32, stub.val_op);
            }
            const has_gas = stub.kind != .calldataload;
            if (has_gas and stub.rem_gas > 0) {
                try self.aluConst(.add, R.gas, stub.rem_gas);
            }
            try e.load(.rax, R.ctx, ctxOffset("helpers"));
            try e.load(.rax, .rax, stub.helper);
            if (stub.kind == .storage_load or stub.kind == .storage_store) {
                try e.testRR(.rax, .rax);
                try self.jcc(.e, exit_budget);
            }
            try self.callRoutine(if (has_gas) .mem_gas else .mem_nogas);
            if (has_gas and stub.rem_gas > 0) {
                try self.chargeGas(stub.rem_gas);
            }
            if (stub.kind == .mload or stub.kind == .calldataload or stub.kind == .storage_load) {
                if (stub.post_shift) |ps| {
                    try e.load(.rax, .rsp, 24);
                    if (ps.signed) {
                        if (ps.amount != 0) try e.sarImm(.rax, ps.amount);
                        if (ps.dest_r0) |r0| {
                            const r1 = ps.dest_r1.?;
                            try e.movRR(r0, .rax);
                            try e.movRR(r1, .rax);
                            try e.sarImm(r1, 63);
                        } else {
                            try e.store(R.sp, stub.dest, .rax);
                            try e.sarImm(.rax, 63);
                            for (1..4) |limb| try e.store(R.sp, stub.dest + @as(i32, @intCast(8 * limb)), .rax);
                        }
                    } else {
                        if (ps.amount != 0) try e.shrImm(.rax, ps.amount);
                        if (ps.dest_r0) |r0| {
                            try e.movRR(r0, .rax);
                        } else {
                            try e.store(R.sp, stub.dest, .rax);
                            for (1..4) |limb| try e.storeImm32(R.sp, stub.dest + @as(i32, @intCast(8 * limb)), 0);
                        }
                    }
                } else if (stub.post_mask) |pm| {
                    try e.load(.rax, .rsp, 0);
                    try x86_64_fast.applyMask64(e, .rax, pm.mask);
                    if (pm.dest_r0) |r0| {
                        try e.movRR(r0, .rax);
                    } else {
                        try e.store(R.sp, stub.dest, .rax);
                        for (1..4) |limb| try e.storeImm32(R.sp, stub.dest + @as(i32, @intCast(8 * limb)), 0);
                    }
                } else if (stub.post_accum) |pa| {
                    for (pa.acc_regs, 0..) |r, limb| {
                        const disp: i32 = @intCast(8 * limb);
                        switch (pa.op) {
                            .add => try e.aluRM(if (limb == 0) .add else .adc, r, .rsp, disp),
                            .@"and" => try e.aluRM(.@"and", r, .rsp, disp),
                            .@"or" => try e.aluRM(.@"or", r, .rsp, disp),
                            .xor => try e.aluRM(.xor, r, .rsp, disp),
                        }
                    }
                } else if (stub.dest_regs) |regs| {
                    for (regs, 0..) |r, limb| try e.load(r, .rsp, @intCast(8 * limb));
                } else {
                    try lower.copySlotBetween(e, R.sp, stub.dest, .rsp, 0);
                }
            }
            try self.jmp(stub.done);
        }
    }

    fn emitBinarySlowStubs(self: *Codegen) Error!void {
        const e = &self.e;
        for (self.binary_stubs.items) |stub| {
            self.bind(stub.entry);
            try lower.Stack.storeSlotTo(e, .rsp, 0, stub.top);
            try lower.Stack.storeSlotTo(e, .rsp, 32, stub.second);
            try e.lea(.rdx, R.sp, stub.dest);
            try e.load(.rax, R.ctx, ctxOffset("helpers"));
            try e.load(.rax, .rax, stub.helper);
            try self.callRoutine(.binary);
            try self.jmp(stub.done);
        }
    }

    fn emitMulSlowStubs(self: *Codegen) Error!void {
        for (self.mul_stubs.items) |stub| {
            try lower.emitMulSlowStub(self, stub);
        }
    }

    fn emitMcopySlowStubs(self: *Codegen) Error!void {
        const e = &self.e;
        for (self.mcopy_stubs.items) |stub| {
            self.bind(stub.entry);
            // 192 = 6 * 32 keeps rsp 32-byte aligned, leaves a 32-byte guard slot
            // between the 3 MCOPY operands ([rsp+0..95]) and caller-saved registers
            // ([rsp+128..175]), and preserves 16-byte C ABI alignment for the call.
            try e.aluRI(.sub, .rsp, 192);
            try lower.Stack.storeSlotTo(e, .rsp, 0, stub.dest_op);
            try lower.Stack.storeSlotTo(e, .rsp, 32, stub.src_op);
            try lower.Stack.emitConstAtReg(e, .rsp, 64, stub.bytes);
            for (lower.caller_saved_alloc, 0..) |r, idx| {
                try e.store(.rsp, @intCast(128 + idx * 8), r);
            }
            try e.store(R.ctx, ctxOffset("stack_ptr"), .rsp);
            try e.store(R.ctx, ctxOffset("gas_remaining"), R.gas);
            try e.movRR(.rdi, R.ctx);
            try e.load(.rax, R.ctx, ctxOffset("helpers"));
            try e.callMem(.rax, stub.helper);
            for (lower.caller_saved_alloc, 0..) |r, idx| {
                try e.load(r, .rsp, @intCast(128 + idx * 8));
            }
            try e.load(R.gas, R.ctx, ctxOffset("gas_remaining"));
            try e.aluRI(.add, .rsp, 192);
            try e.testRR32(.rax, .rax);
            try self.jcc(.ne, exit_helper_err);
            try self.jmp(stub.done);
        }
    }

    fn emitRoutines(self: *Codegen) Error!void {
        const e = &self.e;
        if (self.routines[@backingInt(Routine.mem_gas)]) {
            self.bind(routine_mem_gas);
            const err_path = try self.newLabel();
            // `call rel32` pushed 8 bytes; `sub rsp, 8` restores 16-byte alignment.
            // Caller's `[rsp_old + K]` is now `[rsp + 16 + K]`.
            try e.aluRI(.sub, .rsp, 8);
            for (lower.caller_saved_alloc, 0..) |r, idx| {
                try e.store(.rsp, @intCast(80 + idx * 8), r);
            }
            try e.lea(.rcx, .rsp, 16);
            try e.store(R.ctx, ctxOffset("stack_ptr"), .rcx);
            try e.store(R.ctx, ctxOffset("gas_remaining"), R.gas);
            try e.movRR(.rdi, R.ctx);
            try e.callReg(.rax);
            for (lower.caller_saved_alloc, 0..) |r, idx| {
                try e.load(r, .rsp, @intCast(80 + idx * 8));
            }
            try e.load(R.gas, R.ctx, ctxOffset("gas_remaining"));
            try e.testRR32(.rax, .rax);
            try self.jcc(.ne, err_path);
            try e.aluRI(.add, .rsp, 8);
            try e.ret();
            self.bind(err_path);
            // Discard our 8-byte alignment + 8-byte return address before epilogue.
            try e.aluRI(.add, .rsp, 16);
            try self.jmp(exit_helper_err);
        }
        if (self.routines[@backingInt(Routine.mem_nogas)]) {
            self.bind(routine_mem_nogas);
            try e.aluRI(.sub, .rsp, 8);
            for (lower.caller_saved_alloc, 0..) |r, idx| {
                try e.store(.rsp, @intCast(80 + idx * 8), r);
            }
            try e.lea(.rcx, .rsp, 16);
            try e.store(R.ctx, ctxOffset("stack_ptr"), .rcx);
            try e.movRR(.rdi, R.ctx);
            try e.callReg(.rax);
            for (lower.caller_saved_alloc, 0..) |r, idx| {
                try e.load(r, .rsp, @intCast(80 + idx * 8));
            }
            try e.aluRI(.add, .rsp, 8);
            try e.ret();
        }
        if (self.routines[@backingInt(Routine.mem_grow)]) {
            self.bind(routine_mem_grow);
            try self.emitMemFastGrow();
        }
        if (self.routines[@backingInt(Routine.binary)]) {
            self.bind(routine_binary);
            try e.aluRI(.sub, .rsp, 8);
            for (lower.caller_saved_alloc, 0..) |r, idx| {
                try e.store(.rsp, @intCast(80 + idx * 8), r);
            }
            try e.lea(.rdi, .rsp, 16);
            try e.lea(.rsi, .rsp, 48);
            // `rdx` already holds `&dest`.
            try e.callReg(.rax);
            for (lower.caller_saved_alloc, 0..) |r, idx| {
                try e.load(r, .rsp, @intCast(80 + idx * 8));
            }
            try e.aluRI(.add, .rsp, 8);
            try e.ret();
        }
        if (self.routines[@backingInt(Routine.mul4x4)]) {
            self.bind(routine_mul4x4);
            try lower.emitMul4x4Routine(self);
        }
        if (self.routines[@backingInt(Routine.jtab_hash)]) {
            self.bind(routine_jtab_hash);
            const probe_lbl = try self.newLabel();
            const miss_lbl = try self.newLabel();
            const bad_lbl = try self.newLabel();
            const mask_bytes: i32 = @intCast((@as(u64, self.jtab_hash_cap) - 1) * 8);
            try self.aluConst(.cmp, .rax, self.an.table_len);
            try self.jcc(.ae, bad_lbl);
            // `(rax * (mult << 32)) >> (32 + shift - 3)` places `slot * 8` in bits [3..],
            // and `and mask_bytes` clears bits [0..2] in one instruction (shift >= 5).
            try e.movImm(.rdx, @as(u64, jtab_hash_mult) << 32);
            try e.imulRR(.rdx, .rax);
            try e.shrImm(.rdx, @intCast(32 + @as(u6, self.jtab_hash_shift) - 3));
            try e.aluRI(.@"and", .rdx, mask_bytes);
            const rel = try e.leaRipPlaceholder(.rcx);
            try self.fixups.append(self.allocator, .{ .at = rel, .label = jump_table });
            self.bind(probe_lbl);
            try e.movRR(.rdi, .rcx);
            try e.aluRR(.add, .rdi, .rdx);
            try e.load32(.rsi, .rdi, 0);
            try e.aluRR(.cmp, .rax, .rsi);
            try self.jcc(.ne, miss_lbl);
            // Hot path falls straight through (zero taken branches on 1st-probe hit).
            try e.load(.r8, .rdi, 0);
            try e.sarImm(.r8, 32);
            try e.aluRR(.add, .rcx, .r8);
            try e.ret();
            self.bind(miss_lbl);
            try e.load(.r8, .rdi, 0);
            try e.testRR(.r8, .r8);
            try self.jcc(.ns, bad_lbl);
            try e.aluRI(.add, .rdx, 8);
            try e.aluRI(.@"and", .rdx, mask_bytes);
            try self.jmp(probe_lbl);
            self.bind(bad_lbl);
            // Discard return address pushed by `call routine_jtab_hash` before epilogue.
            try e.aluRI(.add, .rsp, 8);
            try self.jmp(exit_invalid_jump);
        }
    }

    fn emitHeaderCheckStubs(self: *Codegen) Error!void {
        const e = &self.e;
        for (self.header_stubs.items) |stub| {
            const block = self.an.blocks.items[stub.index];
            self.bind(blockLabel(stub.index));
            if (self.count_budget) {
                try self.aluConst(.sub, R.budget, block.count);
                try self.jcc(.b, exit_budget);
            }
            try self.chargeGas(stub.seg_gas);
            try self.emitStackChecks(block.min_stack, block.max_growth);
            for (0..stub.carry) |pos| {
                const regs = try lower.carryRegs(pos);
                const base_d: i32 = @intCast(pos * 32);
                for (0..4) |limb| try e.load(regs[limb], R.sp, base_d + @as(i32, @intCast(limb * 8)));
            }
            try self.jmp(stub.body);
        }
    }

    /// Emits all code and the jump table (when a dynamic jump needs it), then
    /// patches branches. Returns the size of the native code in bytes; the
    /// table, if any, follows it.
    pub fn generate(self: *Codegen) Error!usize {
        self.st.e = &self.e;
        self.st.setBudgetMode(self.count_budget);
        self.initJumpTableSpec();
        const blocks = self.an.blocks.items;
        const an = self.an;
        const reserve = Reserve.of(self.code.len, blocks.len, an.live_non_push, an.live_heavy_ops, an.live_slow_ops);
        try self.e.buf.ensureTotalCapacity(self.allocator, reserve.bytes);
        try self.labels.ensureTotalCapacity(self.allocator, reserve.labels);
        try self.fixups.ensureTotalCapacity(self.allocator, reserve.fixups);
        try self.mem_stubs.ensureTotalCapacity(self.allocator, reserve.mem_stubs);
        try self.header_stubs.ensureTotalCapacity(self.allocator, reserve.per_block);
        try self.saved_slots.ensureTotalCapacity(self.allocator, reserve.per_block);
        try self.labels.appendNTimes(self.allocator, unbound, fixed_labels + 2 * blocks.len);
        try self.prologue();
        if (blocks.len > 0 and self.hasHeaderStub(0)) {
            try self.jmp(blockLabel(0));
        }
        // Pass 1: emit all hot blocks contiguously so cold REVERT/INVALID blocks
        // never fragment the L1i working set or block straight-line fallthrough.
        for (0..blocks.len) |index| {
            if (blocks[index].is_cold) continue;
            var nh = index + 1;
            while (nh < blocks.len and blocks[nh].is_cold) : (nh += 1) {}
            self.next_hot_idx = nh;
            try self.emitBlock(index);
            if (index == 0) self.entry_mem_bound = (self.known_mem_bound + 31) & ~@as(u64, 31);
        }
        // Pass 2: emit outlined cold REVERT/INVALID blocks in the trailing cold section.
        for (0..blocks.len) |index| {
            if (!blocks[index].is_cold) continue;
            self.next_hot_idx = blocks.len;
            try self.emitBlock(index);
        }
        try self.emitEdgeStubs();
        try self.emitMemSlowStubs();
        try self.emitBinarySlowStubs();
        try self.emitMulSlowStubs();
        try self.emitMcopySlowStubs();
        try self.emitHeaderCheckStubs();
        try self.emitRoutines();
        try self.exits();
        const native_len = self.e.offset();
        if (self.uses_jump_table) try self.emitJumpTable();
        for (self.dest_prefetches.items) |p| {
            // Without a table (every dynamic jump was dead code) the prefetch
            // keeps its zero displacement and fetches the code after it.
            if (!self.uses_jump_table) break;
            const entry_off: u32 = if (self.jtab_hash_cap != 0)
                ((p.pc *% jtab_hash_mult) >> self.jtab_hash_shift) * 8
            else
                p.pc * 4;
            try self.e.patchRel32(p.at, self.labels.items[jump_table] + entry_off);
        }
        for (self.fixups.items) |f| {
            const target = self.labels.items[f.label];
            if (target == unbound) return error.UnboundLabel;
            try self.e.patchRel32(f.at, target);
        }
        return native_len;
    }

    /// Emits either the sparse `{ pc: u32, rel: i32 }` hash jump table or the
    /// dense `i32` table indexed by pc. Blocks precede the table, so every valid
    /// entry carries a strictly negative relative offset.
    fn emitJumpTable(self: *Codegen) Error!void {
        if (self.jtab_hash_cap != 0) {
            while ((self.e.buf.items.len & 7) != 0) try self.e.buf.append(self.allocator, 0xCC);
            self.bind(jump_table);
            const table_offset: i64 = self.e.offset();
            const table_start = self.e.buf.items.len;
            const cap = self.jtab_hash_cap;
            try self.e.buf.appendNTimes(self.allocator, 0, @as(usize, cap) * 8);
            for (0..cap) |s| {
                std.mem.writeInt(u32, self.e.buf.items[table_start + s * 8 ..][0..4], jtab_empty_pc, .little);
            }
            const mask = cap - 1;
            for (self.an.blocks.items, 0..) |block, index| {
                if (!block.is_dest) continue;
                var slot: u32 = (block.start_pc *% jtab_hash_mult) >> self.jtab_hash_shift;
                while (std.mem.readInt(u32, self.e.buf.items[table_start + @as(usize, slot) * 8 ..][0..4], .little) != jtab_empty_pc) {
                    slot = (slot + 1) & mask;
                }
                const target: i64 = self.labels.items[blockLabel(index)];
                const rel = std.math.cast(i32, target - table_offset) orelse return error.BranchOutOfRange;
                const bucket = self.e.buf.items[table_start + @as(usize, slot) * 8 ..][0..8];
                std.mem.writeInt(u32, bucket[0..4], block.start_pc, .little);
                std.mem.writeInt(i32, bucket[4..8], rel, .little);
            }
            return;
        }
        self.bind(jump_table);
        const table_offset: i64 = self.e.offset();
        const table_start = self.e.buf.items.len;
        try self.e.buf.appendNTimes(self.allocator, 0, @as(usize, self.an.table_len) * 4);
        for (self.an.blocks.items, 0..) |block, index| {
            if (!block.is_dest) continue;
            const target: i64 = self.labels.items[blockLabel(index)];
            const rel = std.math.cast(i32, target - table_offset) orelse return error.BranchOutOfRange;
            const entry = self.e.buf.items[table_start + @as(usize, block.start_pc) * 4 ..][0..4];
            std.mem.writeInt(i32, entry, rel, .little);
        }
    }
};

const testing = std.testing;

fn generateFor(code: []const u8, options: root.Options, out: *std.ArrayList(u8)) !usize {
    const allocator = testing.allocator;
    const kinds = analysis.kindTable(options);
    var an: Analysis = .{};
    defer an.deinit(allocator);
    try testing.expect(try analysis.analyze(allocator, code, &kinds, &an));
    var cg = Codegen.init(allocator, code, &kinds, &an, options.exp_byte_gas);
    defer cg.deinit();
    cg.count_budget = options.instruction_budget;
    const native_len = try cg.generate();
    try out.appendSlice(allocator, cg.e.bytes());
    return native_len;
}

test "Reserve covers the measured buffers of five mainnet contracts and stays small for dead code" {
    // Measured with the x86-64 backend under the `Evm` options (stateful
    // Osaka, inline storage, no instruction budget). `bytes` includes the
    // jump table, which shares the code buffer.
    // code, blocks, non_push, heavy, slow, bytes, fixups, labels, mem_stubs, header_stubs, saved_slots
    const cases = [_][11]usize{
        .{ 3124, 102, 559, 201, 124, 47816, 1299, 576, 72, 54, 52 }, // WETH
        .{ 10960, 587, 1901, 638, 505, 293312, 9831, 4097, 572, 497, 232 }, // SnailTracer
        .{ 22142, 1033, 5323, 2039, 1676, 480424, 14247, 6316, 787, 519, 594 }, // Uniswap V3 pool
        .{ 23476, 1424, 5328, 1938, 1410, 535152, 16360, 7072, 785, 789, 336 }, // BurntPix
        .{ 24367, 1333, 4664, 1592, 1385, 572520, 17647, 8264, 1040, 1042, 1248 }, // Seaport
    };
    for (cases) |case| {
        const reserve = Reserve.of(case[0], case[1], case[2], case[3], case[4]);
        try std.testing.expect(reserve.bytes >= case[5]);
        try std.testing.expect(reserve.fixups >= case[6]);
        try std.testing.expect(reserve.labels >= case[7]);
        try std.testing.expect(reserve.mem_stubs >= case[8]);
        try std.testing.expect(reserve.per_block >= case[9]);
        try std.testing.expect(reserve.per_block >= case[10]);
        // No more than twice the need.
        try std.testing.expect(reserve.bytes <= 2 * case[5]);
    }
    // 24 KiB of bytecode with ten live instructions in one block.
    const dead = Reserve.of(24576, 1, 10, 0, 0);
    try std.testing.expect(dead.bytes < 2048);
    try std.testing.expect(dead.fixups < 128);
    // Straight-line code with many slow instructions still gets two labels each.
    const straight = Reserve.of(4096, 1, 1500, 1000, 1000);
    try std.testing.expect(straight.labels >= 2000);
}

test "prologue saves the callee-saved registers and aligns the stack" {
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(testing.allocator);
    const native_len = try generateFor(&.{0x00}, .{}, &bytes);
    try testing.expectEqual(bytes.items.len, native_len);
    // push rbp..r15; mov rax, rsp; sub rsp, 160; and rsp, -32; mov [rsp+128], rax; mov r12, rdi
    try testing.expectEqualSlices(u8, &.{
        0x55, 0x53, 0x41, 0x54, 0x41, 0x55, 0x41, 0x56, 0x41, 0x57,
        0x48, 0x89, 0xE0, 0x48, 0x81, 0xEC, 0xA0, 0x00, 0x00, 0x00,
        0x48, 0x83, 0xE4, 0xE0, 0x48, 0x89, 0x84, 0x24, 0x80, 0x00,
        0x00, 0x00, 0x49, 0x89, 0xFC,
    }, bytes.items[0..35]);
    // mov rsp, [rsp+128]; pop r15..rbp; ret
    try testing.expectEqualSlices(u8, &.{
        0x48, 0x8B, 0xA4, 0x24, 0x80, 0x00, 0x00, 0x00,
        0x41, 0x5F, 0x41, 0x5E, 0x41, 0x5D, 0x41, 0x5C,
        0x5B, 0x5D, 0xC3,
    }, bytes.items[bytes.items.len - 19 ..]);
}

test "a jump table follows the code only when a jump is dynamic" {
    var static_jump: std.ArrayList(u8) = .empty;
    defer static_jump.deinit(testing.allocator);
    // PUSH1 3 JUMP JUMPDEST STOP
    const static_len = try generateFor(&.{ 0x60, 0x03, 0x56, 0x5B, 0x00 }, .{}, &static_jump);
    try testing.expectEqual(static_jump.items.len, static_len);

    var dynamic_jump: std.ArrayList(u8) = .empty;
    defer dynamic_jump.deinit(testing.allocator);
    // CALLDATASIZE JUMP JUMPDEST STOP: the table covers pcs 0..2.
    const dynamic_len = try generateFor(&.{ 0x36, 0x56, 0x5B, 0x00 }, .{}, &dynamic_jump);
    try testing.expectEqual(dynamic_len + 3 * 4, dynamic_jump.items.len);
    const table = dynamic_jump.items[dynamic_len..];
    try testing.expectEqual(@as(i32, 0), std.mem.readInt(i32, table[0..4], .little));
    try testing.expectEqual(@as(i32, 0), std.mem.readInt(i32, table[4..8], .little));
    try testing.expect(std.mem.readInt(i32, table[8..12], .little) < 0);
}

test "a pushed jump destination prefetches its jump table entry" {
    var with: std.ArrayList(u8) = .empty;
    defer with.deinit(testing.allocator);
    // PUSH1 7 CALLDATASIZE POP CALLDATASIZE JUMP STOP JUMPDEST STOP: pc 7 is a
    // destination and the JUMP is dynamic.
    const with_len = try generateFor(&.{ 0x60, 0x07, 0x36, 0x50, 0x36, 0x56, 0x00, 0x5B, 0x00 }, .{}, &with);
    try testing.expectEqual(with_len + 8 * 4, with.items.len);

    var without: std.ArrayList(u8) = .empty;
    defer without.deinit(testing.allocator);
    // The same code pushing 6, the PC of the STOP: no prefetch.
    const without_len = try generateFor(&.{ 0x60, 0x06, 0x36, 0x50, 0x36, 0x56, 0x00, 0x5B, 0x00 }, .{}, &without);
    try testing.expectEqual(without_len + 7, with_len);

    // PREFETCHT0 [rip + rel32] is 0F 18 0D rel32; one of them addresses entry 7.
    var found: usize = 0;
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, with.items[0..with_len], at, &.{ 0x0F, 0x18, 0x0D })) |match| : (at = match + 1) {
        if (match + 7 > with_len) break;
        const rel = std.mem.readInt(i32, with.items[match + 3 ..][0..4], .little);
        const address = @as(i64, @intCast(match + 7)) + rel;
        if (address == @as(i64, @intCast(with_len + 7 * 4))) found += 1;
    }
    try testing.expectEqual(@as(usize, 1), found);
}

test "a pushed constant jump target and code without a dynamic jump prefetch nothing" {
    var jumped: std.ArrayList(u8) = .empty;
    defer jumped.deinit(testing.allocator);
    // PUSH1 3 JUMP JUMPDEST STOP
    _ = try generateFor(&.{ 0x60, 0x03, 0x56, 0x5B, 0x00 }, .{}, &jumped);
    try testing.expect(std.mem.indexOf(u8, jumped.items, &.{ 0x0F, 0x18, 0x0D }) == null);

    var kept: std.ArrayList(u8) = .empty;
    defer kept.deinit(testing.allocator);
    // PUSH1 6 POP PUSH1 6 JUMP JUMPDEST STOP: pc 6 is a destination, pushed once
    // without a jump behind it, but no jump is dynamic and no table exists.
    const kept_len = try generateFor(&.{ 0x60, 0x06, 0x50, 0x60, 0x06, 0x56, 0x5B, 0x00 }, .{}, &kept);
    try testing.expectEqual(kept.items.len, kept_len);
    try testing.expect(std.mem.indexOf(u8, kept.items, &.{ 0x0F, 0x18, 0x0D }) == null);
}

test "constant operands fold away: the code is as long as one PUSH" {
    var folded: std.ArrayList(u8) = .empty;
    defer folded.deinit(testing.allocator);
    // PUSH1 2 PUSH1 3 ADD PUSH1 4 MUL STOP
    _ = try generateFor(&.{ 0x60, 0x02, 0x60, 0x03, 0x01, 0x60, 0x04, 0x02, 0x00 }, .{}, &folded);
    var single: std.ArrayList(u8) = .empty;
    defer single.deinit(testing.allocator);
    // PUSH1 20 STOP
    _ = try generateFor(&.{ 0x60, 0x14, 0x00 }, .{}, &single);
    try testing.expectEqual(single.items.len, folded.items.len);
}
