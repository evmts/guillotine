//! AArch64 code generation for analyzed EVM bytecode.
//!
//! Stack: inside a basic block the EVM stack is a compile-time virtual stack
//! (`vstack.zig`). PUSH, DUP, SWAP and POP emit nothing, constants fold, and
//! arithmetic runs on register limbs (`lower.zig`). The virtual stack is
//! written back to memory before every call that reads the stack through the
//! context and wherever a block is entered from more than one place, with
//! two exceptions that keep values in registers across blocks:
//! - A short JUMPI window continues through fallthrough. Its taken edge uses
//!   a stub after the last block. A large window is materialized once before
//!   the branch and its taken edge goes to the in-memory entry.
//! - A loop header (`Block.carry > 0`) has a register entry that takes its
//!   top `carry` items in fixed registers. Static jumps and fall-through use
//!   it; its JUMPDEST label is an entry stub, also after the last block, that
//!   runs the same checks, loads those items and joins the block body.
//!
//! Gas: each block is cut into segments that end at GAS or at an opcode with
//! dynamic gas (EXP, MLOAD, MSTORE, MSTORE8, MCOPY, KECCAK256, RETURN,
//! REVERT, every host opcode). A segment's static gas is charged once at its
//! start, so the gas register is exact whenever GAS reads it or a helper
//! charges dynamic gas. Stack bounds are checked once per block. A failed
//! check halts earlier in the block than an interpreter would, but every such
//! halt is exceptional: it consumes all gas and produces no output, so
//! results are identical.
//!
//! Jumps: a JUMP or JUMPI whose destination is a constant on the virtual
//! stack branches straight to the target block, and a comparison that feeds
//! such a JUMPI branches on its flags without building the boolean. Any other
//! JUMP/JUMPI is dynamic and indexes a table of block offsets that follows
//! the native code. The table is emitted only when the program contains a
//! dynamic jump, and it ends at the last JUMPDEST.
//!
//! Native register map inside a compiled function:
//!   x0-x13, x23, x26-x28 (+ x25 without budget) virtual stack values  x14-x17 scratch
//!   x19 ctx  x20 stack top  x21 gas  x22 stack base
//!   x24 helpers table  x25 instruction budget (when enabled).
//! The native frame is 224 bytes: 80 for x19-x25, the frame record and a
//! slow-path routine's return address, 112 where that routine parks x0-x13
//! around a helper call (`fast_paths.zig`), and 32 for x26-x28.

const std = @import("std");
const root = @import("root.zig");
const a64 = @import("arm64_emitter.zig");
const analysis = @import("analysis.zig");
const template = @import("template.zig");
const lower = @import("lower.zig");
const vstack = @import("vstack.zig");
const fast_paths = @import("fast_paths.zig");
const ops = @import("ops.zig");
const arm64_fast = @import("arm64_fast.zig");
const invariant = @import("invariant.zig");

const ExitCode = root.ExitCode;
const Emitter = a64.Emitter;
const Analysis = analysis.Analysis;
const Instr = analysis.Instr;
const Kind = analysis.Kind;
const VStack = vstack.VStack;
const VVal = vstack.VVal;
const Limbs = vstack.Limbs;
const Reg = vstack.Reg;
const zr = vstack.zr;
const T = vstack.T;

pub const Error = a64.Error || error{ UnsupportedOpcode, UnboundLabel, OutOfRegisters };

fn helperOffset(comptime name: []const u8) u32 {
    return @offsetOf(root.RuntimeHelpers, name);
}

const R = lower.R;
const ctxOffset = lower.ctxOffset;

pub const Label = u32;
const unbound = std.math.maxInt(u32);

const Fixup = struct { at: u32, label: Label, kind: a64.FixupKind };

/// The taken side of a conditional branch that has work to do before it
/// reaches `target`: `VStack.emitEdge` on the window copied to `Codegen.saved`.
const Edge = struct { entry: Label, target: Label, start: u32, len: u32, depth: i32, carry: u8 };

/// The JUMPDEST entry of loop header `index`; `body` follows its checks.
const HeaderEntry = struct { index: u32, body: Label };

/// Out-of-line slow path for a 256-bit MUL between two full-width register values.
pub const MulSlow = struct {
    entry: Label,
    done: Label,
    a: Limbs,
    b: Limbs,
    out: Limbs,
};

/// A block that continues its predecessor's window starts over in memory
/// when the window is longer than this, which bounds the copy an edge takes.
const max_continued_window = 64;

/// Keep branch stubs small. Larger windows are materialized once before
/// the conditional branch so both successors share that writeback.
pub const max_edge_window = 8;

/// Bytes of the native frame, and where the register save area starts in it.
pub const frame_size = 224;
pub const save_base = 80;
/// Where the prologue keeps x26-x28.
const preserved_base = 192;

/// Capacity hints for the buffers a compile fills. A hint below the final
/// size costs a reallocation and a copy of the whole buffer in the middle of
/// code generation; a hint above it costs untouched address space.
///
/// Fitted to five mainnet contracts (WETH, SnailTracer, Uniswap V3 pool,
/// BurntPix, Seaport): 2.3 to 4.8 instruction words per bytecode byte, one
/// fixup per 5.1 to 6.1 words, 5.6 to 7.5 labels per block.
pub const Reserve = struct {
    words: usize,
    fixups: usize,
    labels: usize,

    pub fn of(code_len: usize, blocks: usize, live_non_push: usize, live_heavy_ops: usize) Reserve {
        // Live instruction counts bound the code of contracts that are mostly
        // dead or constant-folded, so those avoid the per-byte reserve.
        const live = live_non_push * 3 + live_heavy_ops * 20 + blocks * 10;
        const words = @min(code_len * 5 + 256, live * 5 / 2 + 128);
        return .{
            .words = words,
            .fixups = words / 5 + 32,
            .labels = Codegen.fixed_labels + blocks * 8 + 64,
        };
    }
};

pub const Codegen = struct {
    allocator: std.mem.Allocator,
    e: Emitter,
    code: []const u8,
    kinds: *const analysis.KindTable,
    an: *const Analysis,
    exp_byte_gas: u8,
    /// Charge every block against the instruction budget.
    count_budget: bool = true,
    /// Inline RETURN/REVERT when size is 0 or in-bounds, bypassing `helpers.ret`.
    inline_return: bool = false,
    /// Host guarantees all `HostHelpers` trampolines are non-null and preserve
    /// `ctx.stack_ptr` when `pops == pushes`.
    trampolines_nonnull: bool = false,
    /// Word index of the first optional callee-saved spill (`x25`, `x26..x27`, `x28`)
    /// in `prologue()`, compacted out before `exits()` when unused.
    prologue_save_start: u32 = 0,
    /// Optional sorted list of `PUSH32` PCs loaded dynamically from `ctx.code_ptr`.
    param_pushes: ?*const template.ParamMask = null,
    /// True when compiling a shared template program (makes `CODESIZE` read `ctx.code_len`).
    is_template: bool = false,
    /// Byte offset of each label, or `unbound`. Block `i` owns the labels
    /// `fixed_labels + i` and `fixed_labels + blocks + i`; later ones are
    /// local.
    labels: std.ArrayList(u32) = .empty,
    fixups: std.ArrayList(Fixup) = .empty,
    /// Set by the first dynamic jump that needs the table.
    uses_jump_table: bool = false,
    /// When non-zero, the jump table is an open-addressed power-of-2 hash table
    /// of `{ pc: u32, rel: i32 }` 8-byte buckets instead of a dense `table_len * 4`
    /// array, shrinking sparse Solidity jump tables by 10-25x into L1D cache.
    jtab_hash_cap: u32 = 0,
    jtab_hash_shift: u5 = 0,
    jtab_hash_log2: u5 = 0,
    /// The virtual stack of the block being emitted. Its emitter pointer is
    /// set by `generate`, after which the Codegen must not move.
    vs: VStack,
    /// Slow paths of every block, placed after the last block.
    slows: std.ArrayList(fast_paths.Slow) = .empty,
    /// Out-of-line wide MUL slow paths, placed after the last block.
    mul_slows: std.ArrayList(MulSlow) = .empty,
    /// The shared slow-path routines some slow path calls.
    routines: [routine_count]bool = @splat(false),
    /// Edge stubs and loop-header entry stubs, placed after the last block.
    edges: std.ArrayList(Edge) = .empty,
    saved: std.ArrayList(vstack.Entry) = .empty,
    headers: std.ArrayList(HeaderEntry) = .empty,
    /// Stack headroom (items above current `R.sp`) already proven since `R.sp` last changed.
    checked_growth: i64 = 0,
    /// Stack depth (items at and below current `R.sp`) already proven since `R.sp` last changed.
    checked_items: i64 = 0,
    /// High-water mark of EVM `memory_len` (in bytes) proven along the current
    /// straight-line path; memory never shrinks within a frame.
    known_mem_bound: u64 = 0,
    /// Word-aligned memory bound established unconditionally by block 0 before
    /// any block `index > 0` can execute (e.g., Solidity's `0x40` free-memory
    /// pointer init proves `memory_len >= 96` in every subsequent block).
    entry_mem_bound: u64 = 0,
    /// Static gas already prepaid for instructions strictly after the current
    /// instruction in the active gas segment.
    seg_remaining_gas: u64 = 0,
    /// Sequential cursor into `an.extra_seg_gas` for multi-segment blocks.
    extra_seg_cursor: usize = 0,
    /// Bitmask of fixed exit labels (`0..fixed_labels`) referenced by fixups.
    used_exits: u16 = 0,
    /// Block index currently being emitted (for hot/cold branch inversion).
    cur_block_idx: usize = 0,
    /// Next hot block emitted immediately after `cur_block_idx` in Pass 1.
    next_hot_idx: usize = 0,
    /// True when `branchTo`/`branchZero` inverted a hot->cold skip branch so
    /// `emitBlock` skips emitting a redundant fallthrough jump to the cold tail.
    inverted_cold_skip: bool = false,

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
    pub const routine_ctx: Label = 9;
    pub const routine_ctx_void: Label = 10;
    pub const routine_binary: Label = 11;
    pub const exit_stack_bounds: Label = 12;
    pub const routine_mem_grow: Label = 13;
    pub const routine_jtab_hash: Label = 14;
    pub const routine_keccak_direct: Label = 15;
    const fixed_labels = 16;
    const jtab_hash_mult: u32 = 0x9E3779B1;
    const jtab_empty_pc: u32 = std.math.maxInt(u32);
    const routine_count = @typeInfo(fast_paths.Routine).@"enum".field_names.len;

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
            .vs = .{ .e = undefined, .allocator = allocator },
        };
    }

    pub fn deinit(self: *Codegen) void {
        self.e.deinit();
        self.labels.deinit(self.allocator);
        self.fixups.deinit(self.allocator);
        self.vs.deinit();
        self.slows.deinit(self.allocator);
        self.mul_slows.deinit(self.allocator);
        self.edges.deinit(self.allocator);
        self.saved.deinit(self.allocator);
        self.headers.deinit(self.allocator);
    }

    /// The entry of block `index` with the whole stack in memory.
    fn blockLabel(index: usize) Label {
        return @intCast(fixed_labels + index);
    }

    /// The register entry of loop header `index`.
    fn carryLabel(self: *const Codegen, index: usize) Label {
        return @intCast(fixed_labels + self.an.blocks.items.len + index);
    }

    /// Loop header `index` after its stack-overflow check (for backedges that
    /// already proved enough headroom at the same or deeper `R.sp`).
    fn carryCheckedLabel(self: *const Codegen, index: usize) Label {
        return @intCast(fixed_labels + 2 * self.an.blocks.items.len + index);
    }

    pub fn newLabel(self: *Codegen) error{OutOfMemory}!Label {
        try self.labels.append(self.allocator, unbound);
        return @intCast(self.labels.items.len - 1);
    }

    pub fn bind(self: *Codegen, label: Label) void {
        invariant.assert(label < self.labels.items.len, "arm64 codegen bind: label out of range");
        invariant.assert(self.labels.items[label] == unbound, "arm64 codegen bind: label bound twice");
        self.labels.items[label] = self.e.offset();
    }

    fn fixup(self: *Codegen, label: Label, kind: a64.FixupKind) Error!void {
        invariant.assert(label < self.labels.items.len, "arm64 codegen fixup: label out of range");
        if (label < fixed_labels) self.used_exits |= @as(u16, 1) << @intCast(label);
        try self.fixups.append(self.allocator, .{ .at = self.e.offset(), .label = label, .kind = kind });
    }

    pub fn b(self: *Codegen, label: Label) Error!void {
        try self.fixup(label, .b26);
        try self.e.bPlaceholder();
    }

    /// Calls a shared slow-path routine, which is emitted once it is used.
    pub fn bl(self: *Codegen, routine: fast_paths.Routine) Error!void {
        self.routines[@backingInt(routine)] = true;
        try self.fixup(routine.label(), .b26);
        try self.e.blPlaceholder();
    }

    pub fn bcond(self: *Codegen, cond: a64.Cond, label: Label) Error!void {
        try self.fixup(label, .imm19);
        try self.e.bcondPlaceholder(cond);
    }

    pub fn cbz(self: *Codegen, reg: Reg, label: Label) Error!void {
        try self.fixup(label, .imm19);
        try self.e.cbzPlaceholder(reg);
    }

    pub fn cbnz(self: *Codegen, reg: Reg, label: Label) Error!void {
        try self.fixup(label, .imm19);
        try self.e.cbnzPlaceholder(reg);
    }

    pub fn cbnzW(self: *Codegen, reg: Reg, label: Label) Error!void {
        try self.fixup(label, .imm19);
        try self.e.cbnzWPlaceholder(reg);
    }

    /// Compares `reg` with an unsigned constant. Clobbers `T.b`.
    pub fn cmpConst(self: *Codegen, reg: Reg, value: u64) Error!void {
        if (value < 4096) return self.e.cmpImm(reg, @intCast(value));
        try self.e.movImm64(T.b, value);
        try self.e.cmp(reg, T.b);
    }

    /// `reg -= amount`, setting flags. Clobbers `T.a`.
    fn subsConst(self: *Codegen, reg: Reg, amount: u64) Error!void {
        if (amount < 4096) return self.e.subsImm(reg, reg, @intCast(amount));
        try self.e.movImm64(T.a, amount);
        try self.e.subs(reg, reg, T.a);
    }

    /// `dst = src - amount` (wrapping). Clobbers `T.b` when `amount >= 4096`.
    fn subConstTo(self: *Codegen, dst: Reg, src: Reg, amount: u64) Error!void {
        if (amount == 0) {
            if (dst != src) try self.e.mov(dst, src);
            return;
        }
        if (amount < 4096) return self.e.subImm(dst, src, @intCast(amount));
        try self.e.movImm64(T.b, amount);
        try self.e.sub(dst, src, T.b);
    }

    /// `dst = src + amount`. Clobbers `T.a` when `amount >= 4096`.
    pub fn addConstTo(self: *Codegen, dst: Reg, src: Reg, amount: u64) Error!void {
        if (amount == 0) {
            if (dst != src) try self.e.mov(dst, src);
            return;
        }
        if (amount < 4096) return self.e.addImm(dst, src, @intCast(amount));
        try self.e.movImm64(T.a, amount);
        try self.e.add(dst, src, T.a);
    }

    pub fn chargeGas(self: *Codegen, amount: u64) Error!void {
        if (amount == 0) return;
        try self.subsConst(R.gas, amount);
        try self.bcond(.lt, exit_oog);
    }

    inline fn needsSave25(self: *const Codegen) bool {
        return self.count_budget or ((self.vs.used_mask & (@as(u32, 1) << R.budget)) != 0);
    }

    inline fn needsSave26_27(self: *const Codegen) bool {
        return (self.vs.used_mask & ((@as(u32, 1) << 26) | (@as(u32, 1) << 27))) != 0;
    }

    inline fn needsSave28(self: *const Codegen) bool {
        return (self.vs.used_mask & (@as(u32, 1) << 28)) != 0;
    }

    /// Compacts unused optional callee-saved spills (`x25`, `x26..x27`, `x28`)
    /// out of `prologue()` before `exits()` and `emitJumpTable()`, shifting all
    /// bound labels and fixups by the exact number of removed bytes.
    fn compactPrologueSaves(self: *Codegen) void {
        const start: usize = self.prologue_save_start;
        const keep = [3]bool{ self.needsSave25(), self.needsSave26_27(), self.needsSave28() };
        var write_idx: usize = start;
        for (keep, 0..) |k, i| {
            if (k) {
                self.e.words.items[write_idx] = self.e.words.items[start + i];
                write_idx += 1;
            }
        }
        const removed_words: usize = (start + 3) - write_idx;
        if (removed_words == 0) return;
        const tail_start: usize = start + 3;
        const tail_len: usize = self.e.words.items.len - tail_start;
        std.mem.copyForwards(u32, self.e.words.items[write_idx..][0..tail_len], self.e.words.items[tail_start..][0..tail_len]);
        self.e.words.items.len -= removed_words;
        const shift_bytes: u32 = @intCast(removed_words * 4);
        const min_shifted_byte: u32 = @intCast(tail_start * 4);
        for (self.labels.items) |*lbl| {
            if (lbl.* != unbound) {
                invariant.assert(lbl.* >= min_shifted_byte, "compactPrologueSaves: label inside prologue saves");
                lbl.* -= shift_bytes;
            }
        }
        for (self.fixups.items) |*f| {
            invariant.assert(f.at >= min_shifted_byte, "compactPrologueSaves: fixup inside prologue saves");
            f.at -= shift_bytes;
        }
    }

    fn prologue(self: *Codegen) Error!void {
        const e = &self.e;
        try e.stp(a64.fp, a64.lr, a64.sp, -frame_size, .pre);
        try e.movSp(a64.fp, a64.sp);
        try e.stp(19, 20, a64.sp, 16, .offset);
        try e.stp(21, 22, a64.sp, 32, .offset);
        try e.stp(23, 24, a64.sp, 48, .offset);
        self.prologue_save_start = @intCast(e.words.items.len);
        try e.str(R.budget, a64.sp, 64);
        try e.stp(26, 27, a64.sp, preserved_base, .offset);
        try e.str(28, a64.sp, preserved_base + 16);
        try e.mov(R.ctx, 0);
        try e.ldr(R.sp, R.ctx, ctxOffset("stack_ptr"));
        try e.ldr(R.base, R.ctx, ctxOffset("stack_base"));
        try e.ldr(R.gas, R.ctx, ctxOffset("gas_remaining"));
        try e.ldr(R.helpers, R.ctx, ctxOffset("helpers"));
        if (self.count_budget) try e.ldr(R.budget, R.ctx, ctxOffset("instruction_budget"));
        if (self.an.blocks.items.len > 0 and self.an.blocks.items[0].carry > 0) {
            try self.b(blockLabel(0));
        }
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
            try e.cmp(T.a, zr);
            try self.bcond(.lt, exit_underflow);
            try self.b(exit_overflow);
        }
        for (stubs) |stub| {
            if ((self.used_exits & (@as(u16, 1) << @intCast(stub.label))) == 0) continue;
            self.bind(stub.label);
            try e.movzW(0, @intCast(@backingInt(stub.code)));
            try e.movz(R.gas, 0, 0);
            try self.b(epilogue);
        }
        // Helper failures keep the helper's code in w0; all are exceptional.
        if ((self.used_exits & (@as(u16, 1) << @intCast(exit_helper_err))) != 0) {
            self.bind(exit_helper_err);
            try e.movz(R.gas, 0, 0);
        }

        self.bind(epilogue);
        try e.str(R.sp, R.ctx, ctxOffset("stack_ptr"));
        try e.str(R.gas, R.ctx, ctxOffset("gas_remaining"));
        try e.strW(0, R.ctx, ctxOffset("exit_code"));
        if (self.needsSave28()) try e.ldr(28, a64.sp, preserved_base + 16);
        if (self.needsSave26_27()) try e.ldp(26, 27, a64.sp, preserved_base, .offset);
        if (self.needsSave25()) try e.ldr(R.budget, a64.sp, 64);
        try e.ldp(23, 24, a64.sp, 48, .offset);
        try e.ldp(21, 22, a64.sp, 32, .offset);
        try e.ldp(19, 20, a64.sp, 16, .offset);
        try e.ldp(a64.fp, a64.lr, a64.sp, frame_size, .post);
        try e.ret();
    }

    fn exitWith(self: *Codegen, code: ExitCode) Error!void {
        try self.e.movzW(0, @intCast(@backingInt(code)));
        try self.b(epilogue);
    }

    pub fn callHelper(self: *Codegen, offset: u32) Error!void {
        try self.e.ldr(R.call, R.helpers, offset);
        try self.e.blr(R.call);
    }

    pub fn popVal(self: *Codegen) Error!VVal {
        return self.vs.pop() orelse error.UnsupportedOpcode;
    }

    /// Flushes the virtual stack, stores stack pointer and gas, calls
    /// `helper(ctx[, arg])`, reloads, and exits on a nonzero return code.
    /// The helper removed `pops` stack items and added `pushes`.
    pub fn ctxCall(self: *Codegen, offset: u32, arg: ?u16, pops: usize, pushes: usize) Error!void {
        const e = &self.e;
        try self.vs.flush();
        self.checked_growth = 0;
        self.checked_items = 0;
        try e.str(R.sp, R.ctx, ctxOffset("stack_ptr"));
        try e.str(R.gas, R.ctx, ctxOffset("gas_remaining"));
        try e.mov(0, R.ctx);
        if (arg) |value| try e.movzW(1, value);
        try self.callHelper(offset);
        try e.ldr(R.sp, R.ctx, ctxOffset("stack_ptr"));
        try e.ldr(R.gas, R.ctx, ctxOffset("gas_remaining"));
        try self.cbnzW(0, exit_helper_err);
        if (!try self.vs.afterCall(pops, pushes)) return error.UnsupportedOpcode;
    }

    /// Calls the opcode's host trampoline on the flushed stack. A null
    /// trampoline ends the run with a fallback before the call unless
    /// `trampolines_nonnull` guarantees every trampoline is populated.
    fn emitHost(self: *Codegen, instr: Instr) Error!void {
        const e = &self.e;
        const shape = instr.shape();
        const sp_growth: i64 = @as(i64, @intCast(self.vs.len())) - @as(i64, self.vs.depth);
        try self.vs.flush();
        try e.ldr(R.call, R.helpers, shape.helper);
        if (!self.trampolines_nonnull) try self.cbz(R.call, exit_budget);
        try e.str(R.sp, R.ctx, ctxOffset("stack_ptr"));
        try e.str(R.gas, R.ctx, ctxOffset("gas_remaining"));
        try e.mov(0, R.ctx);
        try e.blr(R.call);
        if (!self.trampolines_nonnull or shape.pops != shape.pushes) {
            try e.ldr(R.sp, R.ctx, ctxOffset("stack_ptr"));
        }
        try e.ldr(R.gas, R.ctx, ctxOffset("gas_remaining"));
        try self.cbnzW(0, exit_helper_err);
        const call_delta: i64 = @as(i64, shape.pushes) - @as(i64, shape.pops);
        const net_delta: i64 = sp_growth + call_delta;
        self.checked_items = @max(@as(i64, shape.pushes), self.checked_items + net_delta);
        self.checked_growth = @max(0, self.checked_growth - net_delta);
        if (!try self.vs.afterCall(shape.pops, shape.pushes)) return error.UnsupportedOpcode;
        if (instr.kind == .host_exit) try self.exitWith(.stop);
    }

    fn initJumpTableSpec(self: *Codegen) void {
        self.jtab_hash_cap = 0;
        self.jtab_hash_shift = 0;
        self.jtab_hash_log2 = 0;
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
        const log2: u5 = @intCast(@ctz(cap));
        self.jtab_hash_cap = cap;
        self.jtab_hash_log2 = log2;
        self.jtab_hash_shift = @intCast(32 - @as(u6, log2));
    }

    /// Jumps to the destination in `dest` through the jump table. The
    /// virtual stack is flushed. Without any JUMPDEST every destination is
    /// invalid and no table exists.
    fn dynamicJump(self: *Codegen, dest: Limbs) Error!void {
        const e = &self.e;
        if (self.an.table_len == 0) return self.b(exit_invalid_jump);
        self.uses_jump_table = true;
        const high = try fast_paths.orLimbs(self, &.{ dest[1], dest[2], dest[3] });
        if (high != zr) try self.cbnz(high, exit_invalid_jump);
        if (self.jtab_hash_cap != 0) {
            if (dest[0] == zr) {
                try e.movz(0, 0, 0);
            } else if (dest[0] != 0) {
                try e.mov(0, dest[0]);
            }
            return self.b(routine_jtab_hash);
        }
        var index = dest[0];
        if (index == zr) {
            try e.movz(T.c, 0, 0);
            index = T.c;
        }
        try self.cmpConst(index, self.an.table_len);
        try self.bcond(.hs, exit_invalid_jump);
        try self.fixup(jump_table, .adr);
        try e.adrPlaceholder(T.a);
        try e.ldrswIndexed(T.b, T.a, index);
        try self.cbz(T.b, exit_invalid_jump);
        try e.add(T.a, T.a, T.b);
        try e.br(T.a);
    }

    /// Shared open-addressed `{ pc: u32, rel: i32 }` jump-table probe on AArch64.
    /// Virtual stack is already flushed, so `x0` (target pc) and `x1` are free.
    /// Probe-0 hit falls straight through into `br T.a` with zero taken branches.
    fn emitJumpTableHashRoutine(self: *Codegen) Error!void {
        const e = &self.e;
        self.bind(routine_jtab_hash);
        try self.cmpConst(0, self.an.table_len);
        try self.bcond(.hs, exit_invalid_jump);
        try e.movImm64(T.b, jtab_hash_mult);
        try e.mul(T.b, 0, T.b);
        try e.ubfx(T.b, T.b, @as(u6, self.jtab_hash_shift), @as(u6, self.jtab_hash_log2));
        try e.lslImm(T.b, T.b, 3);
        try self.fixup(jump_table, .adr);
        try e.adrPlaceholder(T.a);
        try e.movImm64(1, (@as(u64, self.jtab_hash_cap) - 1) * 8);
        const probe_lbl = try self.newLabel();
        const miss_lbl = try self.newLabel();
        self.bind(probe_lbl);
        try e.add(T.c, T.a, T.b);
        try e.ldr(T.d, T.c, 0);
        try e.ubfx(T.c, T.d, 0, 32);
        try e.cmp(0, T.c);
        try self.bcond(.ne, miss_lbl);
        try e.asrImm(T.d, T.d, 32);
        try e.add(T.a, T.a, T.d);
        try e.br(T.a);
        self.bind(miss_lbl);
        try e.asrImm(T.d, T.d, 32);
        try self.cbz(T.d, exit_invalid_jump);
        try e.addImm(T.b, T.b, 8);
        try e.andReg(T.b, T.b, 1);
        try self.b(probe_lbl);
    }

    /// Number of items the edge from the current window to block `index`
    /// passes in registers.
    fn carryTo(self: *const Codegen, index: usize) u8 {
        const carry = self.an.blocks.items[index].carry;
        return if (self.vs.len() >= carry) carry else 0;
    }

    fn canSkipCarryBounds(self: *const Codegen, index: usize, carry: u8) bool {
        if (carry == 0) return false;
        const blk = self.an.blocks.items[index];
        const sp_growth: i64 = @as(i64, @intCast(self.vs.len())) - @as(i64, self.vs.depth);
        const overflow_ok = self.checked_growth - sp_growth >= @as(i64, blk.max_growth);
        const underflow_ok = blk.min_stack <= carry or
            self.checked_items + sp_growth >= @as(i64, blk.min_stack);
        return overflow_ok and underflow_ok;
    }

    /// Leaves the current block for block `index`, which is the next block
    /// when `adjacent` is set.
    fn leaveTo(self: *Codegen, index: usize, adjacent: bool) Error!void {
        const carry = self.carryTo(index);
        const skip_bounds = !adjacent and self.canSkipCarryBounds(index, carry);
        try self.vs.transfer(carry);
        self.checked_growth = 0;
        self.checked_items = 0;
        if (carry > 0) {
            // A loop header starts with its register entry.
            if (!adjacent) try self.b(if (skip_bounds) self.carryCheckedLabel(index) else self.carryLabel(index));
            return;
        }
        if (!adjacent or self.an.blocks.items[index].carry > 0) try self.b(blockLabel(index));
    }

    fn canInvertColdSkip(self: *const Codegen, target_index: usize) bool {
        const blocks = self.an.blocks.items;
        const cur = self.cur_block_idx;
        return !blocks[cur].is_cold and blocks[cur].falls_through and
            cur + 1 < blocks.len and blocks[cur + 1].is_cold and !blocks[target_index].is_cold;
    }

    /// Branches to `target` when `reg == 0` (`zero`) or `reg != 0` (`!zero`)
    /// using `cbz`/`cbnz` without clobbering condition flags. Requires
    /// `self.vs.len() <= max_edge_window`.
    pub fn branchZero(self: *Codegen, reg: Reg, zero: bool, target: u256) Error!void {
        const vs = &self.vs;
        if (reg != zr) {
            if (self.an.destBlock(target)) |index| {
                if (self.canInvertColdSkip(index)) {
                    const cur = self.cur_block_idx;
                    if (vs.isFlushed()) {
                        if (zero) try self.cbnz(reg, blockLabel(cur + 1)) else try self.cbz(reg, blockLabel(cur + 1));
                    } else {
                        try self.e.cmp(reg, zr);
                        try vs.flush();
                        try self.bcond(if (zero) .ne else .eq, blockLabel(cur + 1));
                    }
                    self.checked_growth = 0;
                    self.checked_items = 0;
                    self.inverted_cold_skip = true;
                    if (index == self.next_hot_idx and self.an.blocks.items[index].carry == 0) return;
                    return self.b(blockLabel(index));
                }
            }
        }
        const dest: Label = blk: {
            const index = self.an.destBlock(target) orelse break :blk exit_invalid_jump;
            const carry = self.carryTo(index);
            if (carry == 0 and vs.isFlushed()) break :blk blockLabel(index);
            const skip_bounds = self.canSkipCarryBounds(index, carry);
            const carry_target = if (carry > 0)
                (if (skip_bounds) self.carryCheckedLabel(index) else self.carryLabel(index))
            else
                blockLabel(index);
            if (carry > 0 and vs.carryInPlace(carry)) break :blk carry_target;
            const entry = try self.newLabel();
            try self.edges.append(self.allocator, .{
                .entry = entry,
                .target = carry_target,
                .start = @intCast(self.saved.items.len),
                .len = @intCast(vs.len()),
                .depth = vs.depth,
                .carry = carry,
            });
            try self.saved.appendSlice(self.allocator, vs.items.items);
            break :blk entry;
        };
        if (reg == zr) {
            if (zero) try self.b(dest);
            return;
        }
        if (zero) try self.cbz(reg, dest) else try self.cbnz(reg, dest);
    }

    /// Branches to the JUMPDEST at `target` when `cond` holds, and otherwise
    /// continues with the virtual stack unchanged. Emits no flag-changing
    /// code before the branch.
    pub fn branchTo(self: *Codegen, cond: a64.Cond, target: u256) Error!void {
        const vs = &self.vs;
        // An invalid jump is an exceptional halt, which discards the stack.
        const index = self.an.destBlock(target) orelse return self.bcond(cond, exit_invalid_jump);
        if (self.canInvertColdSkip(index)) {
            const cur = self.cur_block_idx;
            try vs.flush(); // Keeps the condition flags for b.cond intact.
            self.checked_growth = 0;
            self.checked_items = 0;
            try self.bcond(cond.invert(), blockLabel(cur + 1));
            self.inverted_cold_skip = true;
            if (index == self.next_hot_idx and self.an.blocks.items[index].carry == 0) return;
            return self.b(blockLabel(index));
        }
        if (vs.len() > max_edge_window) {
            try vs.flush(); // Keeps the condition flags for b.cond intact.
            self.checked_growth = 0;
            self.checked_items = 0;
            return self.bcond(cond, blockLabel(index));
        }
        const carry = self.carryTo(index);
        if (carry == 0 and vs.isFlushed()) return self.bcond(cond, blockLabel(index));
        const skip_bounds = self.canSkipCarryBounds(index, carry);
        const carry_target = if (carry > 0)
            (if (skip_bounds) self.carryCheckedLabel(index) else self.carryLabel(index))
        else
            blockLabel(index);
        if (carry > 0 and vs.carryInPlace(carry)) return self.bcond(cond, carry_target);
        const entry = try self.newLabel();
        try self.edges.append(self.allocator, .{
            .entry = entry,
            .target = carry_target,
            .start = @intCast(self.saved.items.len),
            .len = @intCast(vs.len()),
            .depth = vs.depth,
            .carry = carry,
        });
        try self.saved.appendSlice(self.allocator, vs.items.items);
        try self.bcond(cond, entry);
    }

    fn emitEdgeStub(self: *Codegen, edge: Edge) Error!void {
        self.bind(edge.entry);
        try self.vs.emitEdge(self.saved.items[edge.start..][0..edge.len], edge.depth, edge.carry);
        try self.b(edge.target);
    }

    /// The JUMPDEST entry of a loop header: the block's checks on the
    /// in-memory stack, then its carried items into their registers.
    fn emitHeaderEntry(self: *Codegen, header: HeaderEntry) Error!void {
        const block = self.an.blocks.items[header.index];
        self.bind(blockLabel(header.index));
        try self.blockChecks(block, block.min_stack, block.max_growth);
        for (0..block.carry) |position| {
            try self.vs.loadInto(vstack.carryRegs(position), 32 * @as(i32, @intCast(position)));
        }
        try self.b(header.body);
    }

    /// Emits underflow (`items`) and overflow (`growth`) checks using the invariant
    /// `R.base - stack_limit == root.stack_capacity * 32`, reclaiming `x23` for `VStack`
    /// and collapsing combined checks into a single hot branch.
    fn emitStackChecks(self: *Codegen, items: u64, growth: i64) Error!void {
        const e = &self.e;
        const g: u64 = if (growth > 0) @intCast(growth) else 0;
        if (items == 0 and g == 0) return;
        if (items > 0 and g > 0) {
            if (items + g > root.stack_capacity) {
                if (items <= root.stack_capacity) {
                    try e.sub(T.a, R.base, R.sp);
                    try self.cmpConst(T.a, items * 32);
                    try self.bcond(.lo, exit_underflow);
                } else {
                    return self.b(exit_underflow);
                }
                return self.b(exit_overflow);
            }
            try e.sub(T.a, R.base, R.sp);
            try self.subConstTo(T.a, T.a, items * 32);
            try self.cmpConst(T.a, (root.stack_capacity - items - g) * 32);
            try self.bcond(.hi, exit_stack_bounds);
            return;
        }
        if (items > 0) {
            if (items > root.stack_capacity) return self.b(exit_underflow);
            try e.sub(T.a, R.base, R.sp);
            try self.cmpConst(T.a, items * 32);
            try self.bcond(.lo, exit_underflow);
            return;
        }
        if (g > root.stack_capacity) return self.b(exit_overflow);
        try e.sub(T.a, R.base, R.sp);
        try self.cmpConst(T.a, (root.stack_capacity - g) * 32);
        try self.bcond(.hi, exit_overflow);
    }

    /// The checks every block entry makes: instruction budget, static gas of
    /// the first segment, `items` stack items at and below `R.sp`, and room
    /// for `growth` more above it.
    fn blockChecks(self: *Codegen, block: analysis.Block, items: u64, growth: i64) Error!void {
        if (self.count_budget) {
            try self.subsConst(R.budget, block.count);
            try self.bcond(.lo, exit_budget);
        }
        const seg: u64 = block.first_seg_gas;
        try self.chargeGas(seg);
        self.seg_remaining_gas = seg;
        try self.emitStackChecks(items, growth);
    }

    /// Starts block `index` and leaves the virtual stack ready for its first
    /// instruction.
    fn enterBlock(self: *Codegen, index: usize) Error!void {
        const vs = &self.vs;
        const blocks = self.an.blocks.items;
        const block = blocks[index];
        if (block.carry > 0) {
            self.known_mem_bound = self.entry_mem_bound;
            // Carried items exist: the edge that passes them had them in its
            // window. Only deeper items still need the underflow check.
            // Check both underflow and overflow before `carryCheckedLabel` so
            // backedges with proven bounds jump straight to the gas check.
            self.bind(self.carryLabel(index));
            const carry_items: u64 = if (block.min_stack > block.carry) block.min_stack else 0;
            try self.emitStackChecks(carry_items, block.max_growth);
            self.bind(self.carryCheckedLabel(index));
            try self.blockChecks(block, 0, 0);
            self.checked_items = block.min_stack;
            self.checked_growth = block.max_growth;
            const body = try self.newLabel();
            self.bind(body);
            try self.headers.append(self.allocator, .{ .index = @intCast(index), .body = body });
            try vs.beginCarried(block.min_stack, block.carry);
            return vs.applyEntryConsts(self.an.blockEntryConsts(index), block.carry);
        }
        self.bind(blockLabel(index));
        const continues = index > 0 and !block.is_dest and !block.is_cold and !blocks[index - 1].is_cold and blocks[index - 1].falls_through;
        if (!continues) self.known_mem_bound = self.entry_mem_bound;
        if (!continues or vs.len() > max_continued_window) {
            if (continues) try vs.flush();
            try self.blockChecks(block, block.min_stack, block.max_growth);
            self.checked_items = block.min_stack;
            self.checked_growth = block.max_growth;
            try vs.begin(block.min_stack);
            return vs.applyEntryConsts(self.an.blockEntryConsts(index), 0);
        }
        // The window covers `depth` items at and below `R.sp` and its top is
        // `len - depth` items above `R.sp`.
        const len: i64 = @intCast(vs.len());
        const extra: u64 = @intCast(@max(0, @as(i64, block.min_stack) - len));
        const need_items: i64 = if (extra > 0) @as(i64, vs.depth) + @as(i64, @intCast(extra)) else 0;
        const items: u64 = if (need_items > self.checked_items) @intCast(need_items) else 0;
        const needed: i64 = @as(i64, block.max_growth) + len - vs.depth;
        const growth: i64 = if (needed <= self.checked_growth) 0 else needed;
        try self.blockChecks(block, items, growth);
        if (need_items > self.checked_items) self.checked_items = need_items;
        if (needed > self.checked_growth) self.checked_growth = needed;
        try vs.extend(extra);
    }

    fn emitBlock(self: *Codegen, index: usize) Error!void {
        const blocks = self.an.blocks.items;
        const block = blocks[index];
        self.cur_block_idx = index;
        self.inverted_cold_skip = false;
        self.extra_seg_cursor = block.extra_seg_start;
        try self.enterBlock(index);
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
        if (!block.falls_through) return;
        if (self.inverted_cold_skip) return;
        if (index + 1 == blocks.len) {
            try self.vs.flush();
            return self.exitWith(.stop);
        }
        if (blocks[index + 1].is_cold) {
            try self.vs.flush();
            self.checked_growth = 0;
            self.checked_items = 0;
            return self.b(blockLabel(index + 1));
        }
        // A block that is not a JUMPDEST continues with this virtual stack.
        if (blocks[index + 1].is_dest) try self.leaveTo(index + 1, true);
    }

    pub fn isParamPush(self: *const Codegen, pc: u32) bool {
        if (self.param_pushes) |mask| return mask.contains(pc);
        return false;
    }

    /// Emits one instruction and returns the pc of the next one to emit. A
    /// comparison that feeds a JUMPI with a constant destination consumes
    /// the instructions up to and including that JUMPI.
    fn emitInstr(self: *Codegen, instr: Instr, end_pc: u32) Error!u32 {
        const vs = &self.vs;
        switch (instr.kind) {
            .push => if (self.isParamPush(instr.pc)) {
                try ops.pushTemplatePush32(self, instr.pc);
            } else {
                try vs.pushConst(instr.immediate(self.code));
            },
            .pc => try vs.pushConst(instr.pc),
            .pop => vs.releaseVal(try self.popVal()),
            .dup => if (!try vs.dup(instr.op - 0x7F)) return error.UnsupportedOpcode,
            .swap => if (!try vs.swap(instr.op - 0x8F)) return error.UnsupportedOpcode,
            .calldatasize => try ops.pushField(self, ctxOffset("calldata_len")),
            .codesize => if (self.is_template) {
                try ops.pushField(self, ctxOffset("code_len"));
            } else {
                try vs.pushConst(self.code.len);
            },
            .env_address, .env_word => try ops.pushEnv(self, instr),
            .env_u64 => try ops.pushField(self, instr.shape().helper),
            .msize => try ops.pushField(self, ctxOffset("memory_len")),
            .gas => {
                const reg = try vs.alloc();
                try self.addConstTo(reg, R.gas, self.seg_remaining_gas);
                try vs.push(.{ .reg64 = reg });
            },
            .add, .sub, .mul, .or_, .xor => try ops.emitBinary(self, instr),
            .and_ => {
                if (try arm64_fast.tryFusedAndBranch(self, instr, end_pc)) |next_pc| return next_pc;
                try ops.emitBinary(self, instr);
            },
            .lt, .gt, .slt, .sgt, .eq, .iszero => return ops.emitCompare(self, instr, end_pc),
            .not => try ops.emitNot(self),
            .binary_helper => switch (instr.op) {
                0x04, 0x06 => try fast_paths.divMod(self, instr),
                0x05, 0x07 => try fast_paths.signedDivMod(self, instr),
                0x0B => try ops.emitSignExtend(self, instr),
                0x1A => try ops.emitByte(self),
                0x1B, 0x1C, 0x1D => try ops.emitShift(self, instr),
                else => try ops.pureHelper(self, instr),
            },
            .unary_helper => try ops.emitClz(self),
            .ternary_helper => try arm64_fast.emitTernaryMod(self, instr),
            .calldataload => {
                if (self.peekProjectedShift(instr, end_pc)) |proj| {
                    try fast_paths.loadProjected(self, .calldataload, proj.signed, proj.amount);
                    return proj.next_pc;
                }
                if (self.peekProjectedMask(instr, end_pc)) |proj| {
                    try fast_paths.loadMasked(self, .calldataload, proj.mask);
                    return proj.next_pc;
                }
                try fast_paths.load(self, .calldataload);
            },
            .mload => {
                if (self.peekProjectedShift(instr, end_pc)) |proj| {
                    try fast_paths.loadProjected(self, .mload, proj.signed, proj.amount);
                    return proj.next_pc;
                }
                if (self.peekProjectedMask(instr, end_pc)) |proj| {
                    try fast_paths.loadMasked(self, .mload, proj.mask);
                    return proj.next_pc;
                }
                try fast_paths.load(self, .mload);
            },
            .mstore => try fast_paths.store(self, .mstore),
            .mstore8 => try fast_paths.store(self, .mstore8),
            .exp => try ops.emitExp(self, instr),
            .keccak => try fast_paths.keccak(self, instr),
            .mcopy => try fast_paths.copy(self, instr),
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

    fn emitControl(self: *Codegen, instr: Instr) Error!void {
        const vs = &self.vs;
        switch (instr.kind) {
            .stop => {
                try vs.flush();
                try self.exitWith(.stop);
            },
            .invalid => try self.b(exit_invalid_opcode),
            .jumpdest => {},
            .ret, .revert => try self.emitReturn(instr.kind == .revert),
            .jump => try self.emitJumpResolved(try self.popVal(), self.an.resolvedTarget(instr.pc)),
            .jumpi => {
                const dest = try self.popVal();
                const condition = try self.popVal();
                const static_dest: ?u256 = if (dest == .const_u256)
                    dest.const_u256
                else
                    self.an.resolvedTarget(instr.pc);
                if (condition == .const_u256) {
                    if (condition.const_u256 != 0) return self.emitJumpResolved(dest, static_dest);
                    vs.releaseVal(dest);
                    return;
                }
                if (static_dest) |target_pc| {
                    vs.releaseVal(dest);
                    const flag = try vs.toRegs(condition);
                    try lower.testZero(vs, flag);
                    vs.release(flag);
                    return self.branchTo(.ne, target_pc);
                }
                const target = try vs.toRegs(dest);
                const flag = try vs.toRegs(condition);
                try lower.testZero(vs, flag);
                vs.release(flag);
                // The flush changes no flag and no register `target` owns.
                try vs.flush();
                self.checked_growth = 0;
                self.checked_items = 0;
                const skip = try self.newLabel();
                try self.bcond(.eq, skip);
                try self.dynamicJump(target);
                self.bind(skip);
                vs.release(target);
            },
            else => return error.UnsupportedOpcode,
        }
    }

    fn emitReturn(self: *Codegen, revert: bool) Error!void {
        comptime {
            if (ctxOffset("output_len") != ctxOffset("output_offset") + 8) {
                @compileError("output_offset/output_len must be adjacent");
            }
        }
        const vs = &self.vs;
        const e = &self.e;
        const exit_code: ExitCode = if (revert) .revert else .return_ok;
        if (!self.inline_return) {
            try vs.flush();
            self.checked_growth = 0;
            return self.emitReturnSlow(revert, exit_code);
        }
        if (vs.peek(1)) |sz_val| {
            if (sz_val == .const_u256 and sz_val.const_u256 == 0) {
                vs.releaseVal(try self.popVal());
                vs.releaseVal(try self.popVal());
                try vs.flush();
                try e.stp(zr, zr, R.ctx, @intCast(ctxOffset("output_offset")), .offset);
                return self.exitWith(exit_code);
            }
            if (vs.peek(0)) |off_val| {
                if (off_val == .const_u256 and sz_val == .const_u256 and
                    off_val.const_u256 <= std.math.maxInt(u32) and
                    sz_val.const_u256 <= std.math.maxInt(u32) and
                    @as(u64, @intCast(off_val.const_u256)) + @as(u64, @intCast(sz_val.const_u256)) <= self.known_mem_bound)
                {
                    const off_u: u64 = @intCast(off_val.const_u256);
                    const sz_u: u64 = @intCast(sz_val.const_u256);
                    vs.releaseVal(try self.popVal());
                    vs.releaseVal(try self.popVal());
                    try vs.flush();
                    if (off_u == 0) try e.mov(T.a, zr) else try e.movImm64(T.a, off_u);
                    try e.movImm64(T.b, sz_u);
                    try e.stp(T.a, T.b, R.ctx, @intCast(ctxOffset("output_offset")), .offset);
                    return self.exitWith(exit_code);
                }
            }
        }
        try vs.flush();
        self.checked_growth = 0;
        const slow = try self.newLabel();
        const zero_out = try self.newLabel();
        try e.ldp(T.a, T.b, R.sp, 40, .offset);
        try e.ldr(T.c, R.sp, 56);
        try e.orr(T.a, T.a, T.b);
        try e.orr(T.a, T.a, T.c);
        try self.cbnz(T.a, slow);
        try e.ldr(T.b, R.sp, 32);
        try self.cbz(T.b, zero_out);
        try e.ldp(T.a, T.c, R.sp, 8, .offset);
        try e.ldr(T.d, R.sp, 24);
        try e.orr(T.a, T.a, T.c);
        try e.orr(T.a, T.a, T.d);
        try self.cbnz(T.a, slow);
        try e.ldr(T.a, R.sp, 0);
        try e.ldr(T.c, R.ctx, ctxOffset("memory_len"));
        try e.subs(T.c, T.c, T.b);
        try self.bcond(.lo, slow);
        try e.cmp(T.a, T.c);
        try self.bcond(.hi, slow);
        try e.stp(T.a, T.b, R.ctx, @intCast(ctxOffset("output_offset")), .offset);
        try e.addImm(R.sp, R.sp, 64);
        try self.exitWith(exit_code);
        self.bind(zero_out);
        try e.stp(zr, zr, R.ctx, @intCast(ctxOffset("output_offset")), .offset);
        try e.addImm(R.sp, R.sp, 64);
        try self.exitWith(exit_code);
        self.bind(slow);
        return self.emitReturnSlow(revert, exit_code);
    }

    fn emitReturnSlow(self: *Codegen, revert: bool, exit_code: ExitCode) Error!void {
        const e = &self.e;
        try e.str(R.sp, R.ctx, ctxOffset("stack_ptr"));
        try e.str(R.gas, R.ctx, ctxOffset("gas_remaining"));
        try e.mov(0, R.ctx);
        try e.movzW(1, @intFromBool(revert));
        try self.callHelper(helperOffset("ret"));
        try e.ldr(R.sp, R.ctx, ctxOffset("stack_ptr"));
        try e.ldr(R.gas, R.ctx, ctxOffset("gas_remaining"));
        try self.cbnzW(0, exit_helper_err);
        return self.exitWith(exit_code);
    }

    pub fn emitJump(self: *Codegen, dest: VVal) Error!void {
        return self.emitJumpResolved(dest, null);
    }

    fn emitJumpResolved(self: *Codegen, dest: VVal, resolved: ?u256) Error!void {
        const vs = &self.vs;
        const static_dest: ?u256 = if (dest == .const_u256) dest.const_u256 else resolved;
        if (static_dest) |target_pc| {
            vs.releaseVal(dest);
            const index = self.an.destBlock(target_pc) orelse return self.b(exit_invalid_jump);
            return self.leaveTo(index, false);
        }
        const limbs = try vs.toRegs(dest);
        try vs.flush();
        try self.dynamicJump(limbs);
        vs.release(limbs);
    }

    /// Emits all code and the jump table (when a dynamic jump needs it), then
    /// patches branches. Returns the size of the native code in bytes; the
    /// table, if any, follows it.
    pub fn generate(self: *Codegen) Error!usize {
        self.vs.e = &self.e;
        self.vs.setBudgetMode(self.count_budget);
        self.initJumpTableSpec();
        const blocks = self.an.blocks.items;
        // Size temporary buffers from live instruction counts instead of raw
        // bytecode length so dead/constant-folded contracts avoid huge reserves.
        const reserve = Reserve.of(self.code.len, blocks.len, self.an.live_non_push, self.an.live_heavy_ops);
        try self.e.words.ensureTotalCapacity(self.allocator, reserve.words);
        try self.labels.ensureTotalCapacity(self.allocator, reserve.labels);
        try self.fixups.ensureTotalCapacity(self.allocator, reserve.fixups);
        if (self.an.live_slow_ops > 0) {
            try self.slows.ensureTotalCapacity(self.allocator, self.an.live_slow_ops);
        }
        try self.labels.appendNTimes(self.allocator, unbound, fixed_labels + 3 * blocks.len);
        try self.prologue();
        // Pass 1: emit all hot blocks contiguously so cold REVERT/INVALID blocks
        // stay out of L1i and Solidity require() branches fall straight through.
        for (0..blocks.len) |index| {
            if (blocks[index].is_cold) continue;
            var next_hot: usize = blocks.len;
            for (index + 1..blocks.len) |j| {
                if (!blocks[j].is_cold) {
                    next_hot = j;
                    break;
                }
            }
            self.next_hot_idx = next_hot;
            try self.emitBlock(index);
            if (index == 0) self.entry_mem_bound = (self.known_mem_bound + 31) & ~@as(u64, 31);
        }
        // Pass 2: emit outlined cold REVERT/INVALID blocks at the tail.
        self.next_hot_idx = blocks.len;
        for (0..blocks.len) |index| {
            if (!blocks[index].is_cold) continue;
            try self.emitBlock(index);
        }
        // After the last block, where no block can fall into them.
        for (self.edges.items) |edge| try self.emitEdgeStub(edge);
        for (self.headers.items) |header| try self.emitHeaderEntry(header);
        for (self.slows.items) |slow| try fast_paths.emitSlow(self, slow);
        for (self.mul_slows.items) |m| try ops.emitMulSlow(self, m);
        for (std.enums.values(fast_paths.Routine)) |routine| {
            if (self.routines[@backingInt(routine)]) try fast_paths.emitRoutine(self, routine);
        }
        if (self.uses_jump_table and self.jtab_hash_cap != 0) try self.emitJumpTableHashRoutine();
        self.compactPrologueSaves();
        try self.exits();
        const native_len = self.e.offset();
        if (self.uses_jump_table) try self.emitJumpTable();
        for (self.fixups.items) |f| {
            const target = self.labels.items[f.label];
            if (target == unbound) return error.UnboundLabel;
            try self.e.patch(f.at, target, f.kind);
        }
        return native_len;
    }

    /// Emits either the sparse `{ pc: u32, rel: i32 }` hash jump table or the
    /// dense `i32` table indexed by pc. Blocks precede the table, so every valid
    /// entry carries a strictly negative relative offset.
    fn emitJumpTable(self: *Codegen) Error!void {
        if (self.jtab_hash_cap != 0) {
            if ((self.e.words.items.len & 1) != 0) try self.e.words.append(self.allocator, 0);
            self.bind(jump_table);
            const table_offset: i64 = self.e.offset();
            const table_start = self.e.words.items.len;
            const cap = self.jtab_hash_cap;
            try self.e.words.ensureTotalCapacityPrecise(self.allocator, table_start + @as(usize, cap) * 2);
            self.e.words.appendNTimesAssumeCapacity(0, @as(usize, cap) * 2);
            for (0..cap) |s| self.e.words.items[table_start + s * 2] = jtab_empty_pc;
            const mask = cap - 1;
            for (self.an.blocks.items, 0..) |block, index| {
                if (!block.is_dest) continue;
                var slot: u32 = (block.start_pc *% jtab_hash_mult) >> self.jtab_hash_shift;
                while (self.e.words.items[table_start + @as(usize, slot) * 2] != jtab_empty_pc) {
                    slot = (slot + 1) & mask;
                }
                const target: i64 = self.labels.items[blockLabel(index)];
                const rel = std.math.cast(i32, target - table_offset) orelse return error.BranchOutOfRange;
                self.e.words.items[table_start + @as(usize, slot) * 2] = block.start_pc;
                self.e.words.items[table_start + @as(usize, slot) * 2 + 1] = @bitCast(rel);
            }
            return;
        }
        self.bind(jump_table);
        const table_offset: i64 = self.e.offset();
        const table_start = self.e.words.items.len;
        try self.e.words.ensureTotalCapacityPrecise(self.allocator, table_start + self.an.table_len);
        self.e.words.appendNTimesAssumeCapacity(0, self.an.table_len);
        for (self.an.blocks.items, 0..) |block, index| {
            if (!block.is_dest) continue;
            const target: i64 = self.labels.items[blockLabel(index)];
            const rel = std.math.cast(i32, target - table_offset) orelse return error.BranchOutOfRange;
            self.e.words.items[table_start + block.start_pc] = @bitCast(rel);
        }
    }
};

test "Reserve covers the measured buffers of five mainnet contracts and stays small for dead code" {
    // Measured with the AArch64 backend under the `Evm` options (stateful
    // Osaka, no instruction budget, inline RETURN).
    const Case = struct { code: usize, blocks: usize, non_push: usize, heavy: usize, words: usize, fixups: usize, labels: usize };
    const cases = [_]Case{
        .{ .code = 3124, .blocks = 102, .non_push = 559, .heavy = 201, .words = 7172, .fixups = 1184, .labels = 594 }, // WETH
        .{ .code = 10960, .blocks = 587, .non_push = 1901, .heavy = 638, .words = 52031, .fixups = 10004, .labels = 4383 }, // SnailTracer
        .{ .code = 22142, .blocks = 1033, .non_push = 5323, .heavy = 2039, .words = 78265, .fixups = 13915, .labels = 6658 }, // Uniswap V3 pool
        .{ .code = 23476, .blocks = 1424, .non_push = 5328, .heavy = 1938, .words = 87405, .fixups = 16610, .labels = 7984 }, // BurntPix
        .{ .code = 24367, .blocks = 1333, .non_push = 4664, .heavy = 1592, .words = 113602, .fixups = 20625, .labels = 9656 }, // Seaport
    };
    for (cases) |case| {
        const reserve = Reserve.of(case.code, case.blocks, case.non_push, case.heavy);
        try std.testing.expect(reserve.words >= case.words);
        try std.testing.expect(reserve.fixups >= case.fixups);
        try std.testing.expect(reserve.labels >= case.labels);
        // No more than twice the need, except the small-contract floor.
        try std.testing.expect(reserve.words <= 2 * case.words + 2048);
    }
    // 24 KiB of bytecode with ten live instructions in one block.
    const dead = Reserve.of(24576, 1, 10, 0);
    try std.testing.expect(dead.words < 512);
    // The label list always holds the three labels each block owns.
    const many = Reserve.of(100, 40, 0, 0);
    try std.testing.expect(many.labels >= Codegen.fixed_labels + 3 * 40);
}

test "a short conditional edge keeps its window and a larger one shares writeback" {
    const allocator = std.testing.allocator;
    inline for (.{ max_edge_window, max_edge_window + 1 }) |slots| {
        // Keep ordinary constants live across a single calldata-dependent
        // branch. Both destinations stop with the original values intact.
        const initial: [slots]u8 = @splat(0x5f);
        const code = initial ++ [_]u8{
            0x5f, 0x35, 0x15, 0x60, slots + 7, 0x57, 0x00, 0x5b, 0x00,
        };
        const kinds = analysis.kindTable(.{});
        var an: Analysis = .{};
        defer an.deinit(allocator);
        try std.testing.expect(try analysis.analyze(allocator, &code, &kinds, &an));
        var cg = Codegen.init(allocator, &code, &kinds, &an, 50);
        defer cg.deinit();
        _ = try cg.generate();
        const expected: usize = if (slots <= max_edge_window) 1 else 0;
        try std.testing.expectEqual(expected, cg.edges.items.len);
    }
}
