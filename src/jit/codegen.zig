//! AArch64 code generation for analyzed EVM bytecode.
//!
//! Gas: each block is cut into segments that end at GAS or at an opcode with
//! dynamic gas (EXP, MLOAD, MSTORE, MSTORE8, MCOPY, KECCAK256, RETURN,
//! REVERT). A segment's static gas is charged once at its start, so the gas
//! register is exact whenever GAS reads it or a helper charges dynamic gas.
//! Stack bounds are checked once per block. A failed check halts earlier in
//! the block than an interpreter would, but every such halt is exceptional:
//! it consumes all gas and produces no output, so results are identical.
//!
//! Jumps: `PUSH target; JUMP/JUMPI` branches straight to the target block.
//! Any other JUMP/JUMPI is dynamic and indexes a table of block offsets that
//! follows the native code. The table is emitted only when the program
//! contains a dynamic jump, and it ends at the last JUMPDEST.
//!
//! Native register map inside a compiled function:
//!   x19 ctx  x20 stack top  x21 gas  x22 stack base  x23 stack limit
//!   x24 helpers table  x25 instruction budget.
//!   x0-x17 and v0-v3 are scratch.

const std = @import("std");
const root = @import("root.zig");
const a64 = @import("arm64_emitter.zig");
const analysis = @import("analysis.zig");
const lower = @import("lower.zig");

const ExitCode = root.ExitCode;
const Emitter = a64.Emitter;
const Analysis = analysis.Analysis;
const Instr = analysis.Instr;
const Kind = analysis.Kind;

pub const Error = a64.Error || error{ UnsupportedOpcode, UnboundLabel };

fn helperOffset(comptime name: []const u8) u32 {
    return @offsetOf(root.RuntimeHelpers, name);
}

const R = lower.R;
const ctxOffset = lower.ctxOffset;

const Label = u32;
const unbound = std.math.maxInt(u32);

const Fixup = struct { at: u32, label: Label, kind: a64.FixupKind };

pub const Codegen = struct {
    allocator: std.mem.Allocator,
    e: Emitter,
    code: []const u8,
    kinds: *const analysis.KindTable,
    an: *const Analysis,
    exp_byte_gas: u8,
    /// Byte offset of each label, or `unbound`. Block `i` owns label
    /// `fixed_labels + i`; labels after the blocks are local.
    labels: std.ArrayList(u32) = .empty,
    fixups: std.ArrayList(Fixup) = .empty,
    /// Set by the first dynamic jump that needs the table.
    uses_jump_table: bool = false,

    // Fixed labels, allocated first in this order.
    const epilogue: Label = 0;
    const exit_oog: Label = 1;
    const exit_underflow: Label = 2;
    const exit_overflow: Label = 3;
    const exit_invalid_jump: Label = 4;
    const exit_invalid_opcode: Label = 5;
    const exit_helper_err: Label = 6;
    const jump_table: Label = 7;
    const exit_budget: Label = 8;
    const fixed_labels = 9;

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
        };
    }

    pub fn deinit(self: *Codegen) void {
        self.e.deinit();
        self.labels.deinit(self.allocator);
        self.fixups.deinit(self.allocator);
    }

    fn blockLabel(index: usize) Label {
        return @intCast(fixed_labels + index);
    }

    fn newLabel(self: *Codegen) error{OutOfMemory}!Label {
        try self.labels.append(self.allocator, unbound);
        return @intCast(self.labels.items.len - 1);
    }

    fn bind(self: *Codegen, label: Label) void {
        self.labels.items[label] = self.e.offset();
    }

    fn fixup(self: *Codegen, label: Label, kind: a64.FixupKind) Error!void {
        try self.fixups.append(self.allocator, .{ .at = self.e.offset(), .label = label, .kind = kind });
    }

    fn b(self: *Codegen, label: Label) Error!void {
        try self.fixup(label, .b26);
        try self.e.bPlaceholder();
    }

    fn bcond(self: *Codegen, cond: a64.Cond, label: Label) Error!void {
        try self.fixup(label, .imm19);
        try self.e.bcondPlaceholder(cond);
    }

    fn cbz(self: *Codegen, reg: a64.Reg, label: Label) Error!void {
        try self.fixup(label, .imm19);
        try self.e.cbzPlaceholder(reg);
    }

    fn cbnz(self: *Codegen, reg: a64.Reg, label: Label) Error!void {
        try self.fixup(label, .imm19);
        try self.e.cbnzPlaceholder(reg);
    }

    fn cbnzW(self: *Codegen, reg: a64.Reg, label: Label) Error!void {
        try self.fixup(label, .imm19);
        try self.e.cbnzWPlaceholder(reg);
    }

    /// Compares `reg` with an unsigned constant.
    fn cmpConst(self: *Codegen, reg: a64.Reg, value: u64) Error!void {
        if (value < 4096) return self.e.cmpImm(reg, @intCast(value));
        try self.e.movImm64(10, value);
        try self.e.cmp(reg, 10);
    }

    /// `reg -= amount`, setting flags.
    fn subsConst(self: *Codegen, reg: a64.Reg, amount: u64) Error!void {
        if (amount < 4096) return self.e.subsImm(reg, reg, @intCast(amount));
        try self.e.movImm64(9, amount);
        try self.e.subs(reg, reg, 9);
    }

    fn chargeGas(self: *Codegen, amount: u64) Error!void {
        if (amount == 0) return;
        try self.subsConst(R.gas, amount);
        try self.bcond(.lt, exit_oog);
    }

    fn prologue(self: *Codegen) Error!void {
        const e = &self.e;
        try e.stp(a64.fp, a64.lr, a64.sp, -80, .pre);
        try e.movSp(a64.fp, a64.sp);
        try e.stp(19, 20, a64.sp, 16, .offset);
        try e.stp(21, 22, a64.sp, 32, .offset);
        try e.stp(23, 24, a64.sp, 48, .offset);
        try e.stp(R.budget, a64.xzr, a64.sp, 64, .offset);
        try e.mov(R.ctx, 0);
        try e.ldr(R.sp, R.ctx, ctxOffset("stack_ptr"));
        try e.ldr(R.base, R.ctx, ctxOffset("stack_base"));
        try e.ldr(R.limit, R.ctx, ctxOffset("stack_limit"));
        try e.ldr(R.gas, R.ctx, ctxOffset("gas_remaining"));
        try e.ldr(R.helpers, R.ctx, ctxOffset("helpers"));
        try e.ldr(R.budget, R.ctx, ctxOffset("instruction_budget"));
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
        for (stubs) |stub| {
            self.bind(stub.label);
            try e.movzW(0, @intCast(@backingInt(stub.code)));
            try e.movz(R.gas, 0, 0);
            try self.b(epilogue);
        }
        // Helper failures keep the helper's code in w0; all are exceptional.
        self.bind(exit_helper_err);
        try e.movz(R.gas, 0, 0);

        self.bind(epilogue);
        try e.str(R.sp, R.ctx, ctxOffset("stack_ptr"));
        try e.str(R.gas, R.ctx, ctxOffset("gas_remaining"));
        try e.strW(0, R.ctx, ctxOffset("exit_code"));
        try e.ldp(R.budget, a64.xzr, a64.sp, 64, .offset);
        try e.ldp(23, 24, a64.sp, 48, .offset);
        try e.ldp(21, 22, a64.sp, 32, .offset);
        try e.ldp(19, 20, a64.sp, 16, .offset);
        try e.ldp(a64.fp, a64.lr, a64.sp, 80, .post);
        try e.ret();
    }

    fn exitWith(self: *Codegen, code: ExitCode) Error!void {
        try self.e.movzW(0, @intCast(@backingInt(code)));
        try self.b(epilogue);
    }

    fn callHelper(self: *Codegen, offset: u32) Error!void {
        try self.e.ldr(R.call, R.helpers, offset);
        try self.e.blr(R.call);
    }

    /// Flushes stack pointer and gas, calls `helper(ctx[, arg])`, reloads,
    /// and exits on a nonzero return code.
    fn ctxHelper(self: *Codegen, offset: u32, arg: ?u16) Error!void {
        const e = &self.e;
        try e.str(R.sp, R.ctx, ctxOffset("stack_ptr"));
        try e.str(R.gas, R.ctx, ctxOffset("gas_remaining"));
        try e.mov(0, R.ctx);
        if (arg) |value| try e.movzW(1, value);
        try self.callHelper(offset);
        try e.ldr(R.sp, R.ctx, ctxOffset("stack_ptr"));
        try e.ldr(R.gas, R.ctx, ctxOffset("gas_remaining"));
        try self.cbnzW(0, exit_helper_err);
    }

    /// Jumps to the 256-bit destination in x0..x3 through the jump table.
    /// Without any JUMPDEST every destination is invalid and no table exists.
    fn dynamicJump(self: *Codegen) Error!void {
        const e = &self.e;
        if (self.an.table_len == 0) return self.b(exit_invalid_jump);
        self.uses_jump_table = true;
        try e.orr(1, 1, 2);
        try e.orr(1, 1, 3);
        try self.cbnz(1, exit_invalid_jump);
        try self.cmpConst(0, self.an.table_len);
        try self.bcond(.hs, exit_invalid_jump);
        try self.fixup(jump_table, .adrp);
        try e.adrpPlaceholder(9);
        try e.addImm(9, 9, 0);
        try e.ldrswIndexed(10, 9, 0);
        try self.cbz(10, exit_invalid_jump);
        try e.add(9, 9, 10);
        try e.br(9);
    }

    fn staticTarget(self: *Codegen, target: u256) Label {
        const index = self.an.destBlock(target) orelse return exit_invalid_jump;
        return blockLabel(index);
    }

    /// Static gas of the segment that starts at `start`, within one block.
    fn segmentGas(self: *const Codegen, start: u32, end_pc: u32) u64 {
        var total: u64 = 0;
        var pc = start;
        while (pc < end_pc) {
            const instr = Instr.decode(self.code, self.kinds, pc);
            total += instr.shape().gas;
            if (instr.kind.endsSegment()) break;
            pc = instr.next();
        }
        return total;
    }

    fn emitBlock(self: *Codegen, index: usize) Error!void {
        const e = &self.e;
        const block = self.an.blocks.items[index];
        self.bind(blockLabel(index));

        try self.subsConst(R.budget, block.count);
        try self.bcond(.lo, exit_budget);
        try self.chargeGas(self.segmentGas(block.start_pc, block.end_pc));
        if (block.min_stack > 0) {
            try e.sub(9, R.base, R.sp);
            try self.cmpConst(9, @as(u64, block.min_stack) * 32);
            try self.bcond(.lo, exit_underflow);
        }
        if (block.max_growth > 0) {
            try e.sub(9, R.sp, R.limit);
            try self.cmpConst(9, @as(u64, block.max_growth) * 32);
            try self.bcond(.lo, exit_overflow);
        }

        var pc: u32 = block.start_pc;
        var segment_ended = false;
        while (pc < block.end_pc) {
            if (segment_ended) try self.chargeGas(self.segmentGas(pc, block.end_pc));
            const instr = Instr.decode(self.code, self.kinds, pc);
            segment_ended = instr.kind.endsSegment();
            pc = try self.emitInstr(instr, block.end_pc);
        }
        if (block.falls_through and index + 1 == self.an.blocks.items.len) try self.exitWith(.stop);
    }

    /// Emits one instruction and returns the pc of the next one to emit. A
    /// PUSH directly followed by JUMP or JUMPI in the same block consumes both.
    fn emitInstr(self: *Codegen, instr: Instr, end_pc: u32) Error!u32 {
        switch (instr.kind) {
            .push => return self.emitPush(instr, end_pc),
            .stop, .invalid, .jumpdest, .ret, .revert, .jump, .jumpi => try self.emitControl(instr.kind),
            .pop, .dup, .swap, .calldatasize, .msize, .gas, .pc => try lower.stackOp(&self.e, instr),
            .add, .sub, .mul, .lt, .gt, .slt, .sgt, .eq, .iszero, .not, .and_, .or_, .xor => {
                try lower.arithmetic(&self.e, instr.kind);
            },
            .binary_helper, .ternary_helper, .unary_helper, .calldataload => try self.emitPureHelper(instr),
            .exp => try self.ctxHelper(instr.shape().helper, self.exp_byte_gas),
            .keccak, .mload, .mstore, .mstore8, .mcopy => try self.ctxHelper(instr.shape().helper, null),
            .unsupported => return error.UnsupportedOpcode,
        }
        return instr.next();
    }

    fn emitPush(self: *Codegen, instr: Instr, end_pc: u32) Error!u32 {
        const next = instr.next();
        const value = instr.immediate(self.code);
        if (next >= end_pc) {
            try lower.pushConst(&self.e, value);
            return next;
        }
        const follower = Instr.decode(self.code, self.kinds, next);
        switch (follower.kind) {
            .jump => try self.b(self.staticTarget(value)),
            .jumpi => {
                try lower.popTruth(&self.e);
                try self.cbnz(0, self.staticTarget(value));
            },
            else => {
                try lower.pushConst(&self.e, value);
                return next;
            },
        }
        return follower.next();
    }

    fn emitControl(self: *Codegen, kind: Kind) Error!void {
        const e = &self.e;
        switch (kind) {
            .stop => try self.exitWith(.stop),
            .invalid => try self.b(exit_invalid_opcode),
            .jumpdest => {},
            .ret, .revert => {
                const revert = kind == .revert;
                try self.ctxHelper(helperOffset("ret"), @intFromBool(revert));
                try self.exitWith(if (revert) .revert else .return_ok);
            },
            .jump => {
                try e.ldp(0, 1, R.sp, 0, .offset);
                try e.ldp(2, 3, R.sp, 16, .offset);
                try e.addImm(R.sp, R.sp, 32);
                try self.dynamicJump();
            },
            .jumpi => {
                const skip = try self.newLabel();
                try lower.loadTwo(&self.e);
                try e.addImm(R.sp, R.sp, 64);
                try e.orr(4, 4, 5);
                try e.orr(6, 6, 7);
                try e.orr(4, 4, 6);
                try self.cbz(4, skip);
                try self.dynamicJump();
                self.bind(skip);
            },
            else => return error.UnsupportedOpcode,
        }
    }

    /// Helpers that read and write stack slots in place and cannot fail.
    fn emitPureHelper(self: *Codegen, instr: Instr) Error!void {
        const e = &self.e;
        const offset = instr.shape().helper;
        switch (instr.kind) {
            .binary_helper => {
                try e.mov(0, R.sp);
                try e.addImm(1, R.sp, 32);
                try e.mov(2, 1);
                try self.callHelper(offset);
                try e.addImm(R.sp, R.sp, 32);
            },
            .ternary_helper => {
                try e.mov(0, R.sp);
                try e.addImm(1, R.sp, 32);
                try e.addImm(2, R.sp, 64);
                try e.mov(3, 2);
                try self.callHelper(offset);
                try e.addImm(R.sp, R.sp, 64);
            },
            .unary_helper => {
                try e.mov(0, R.sp);
                try e.mov(1, R.sp);
                try self.callHelper(offset);
            },
            .calldataload => {
                try e.str(R.sp, R.ctx, ctxOffset("stack_ptr"));
                try e.mov(0, R.ctx);
                try self.callHelper(offset);
            },
            else => return error.UnsupportedOpcode,
        }
    }

    /// Emits all code and the jump table (when a dynamic jump needs it), then
    /// patches branches. Returns the size of the native code in bytes; the
    /// table, if any, follows it.
    pub fn generate(self: *Codegen) Error!usize {
        const blocks = self.an.blocks.items;
        try self.labels.appendNTimes(self.allocator, unbound, fixed_labels + blocks.len);
        try self.prologue();
        for (0..blocks.len) |index| try self.emitBlock(index);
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

    /// Dense table indexed by pc: block offset minus table offset, or 0 when
    /// the pc is not a JUMPDEST. Blocks precede the table, so no valid entry
    /// is 0.
    fn emitJumpTable(self: *Codegen) Error!void {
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
