//! AArch64 code generation for analyzed EVM bytecode.
//!
//! Stack: inside a basic block the EVM stack is a compile-time virtual stack
//! (`vstack.zig`). PUSH, DUP, SWAP and POP emit nothing, constants fold, and
//! arithmetic runs on register limbs (`lower.zig`). The virtual stack is
//! written back to memory at block boundaries and before every call that
//! reads the stack through the context, so each block starts and ends with
//! the stack in memory and `R.sp` on its top item.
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
//!   x0-x13 virtual stack values  x14-x17 scratch
//!   x19 ctx  x20 stack top  x21 gas  x22 stack base  x23 stack limit
//!   x24 helpers table  x25 instruction budget.
//! The native frame is 192 bytes: 80 for the saved registers (and a slot for
//! a slow-path routine's return address) and 112 where that routine parks
//! x0-x13 around a helper call (`fast_paths.zig`).

const std = @import("std");
const root = @import("root.zig");
const a64 = @import("arm64_emitter.zig");
const analysis = @import("analysis.zig");
const lower = @import("lower.zig");
const vstack = @import("vstack.zig");
const fast_paths = @import("fast_paths.zig");
const ops = @import("ops.zig");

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

/// Bytes of the native frame, and where the register save area starts in it.
pub const frame_size = 192;
pub const save_base = 80;

pub const Codegen = struct {
    allocator: std.mem.Allocator,
    e: Emitter,
    code: []const u8,
    kinds: *const analysis.KindTable,
    an: *const Analysis,
    exp_byte_gas: u8,
    /// Charge every block against the instruction budget.
    count_budget: bool = true,
    /// Byte offset of each label, or `unbound`. Block `i` owns label
    /// `fixed_labels + i`; labels after the blocks are local.
    labels: std.ArrayList(u32) = .empty,
    fixups: std.ArrayList(Fixup) = .empty,
    /// Set by the first dynamic jump that needs the table.
    uses_jump_table: bool = false,
    /// The virtual stack of the block being emitted. Its emitter pointer is
    /// set by `generate`, after which the Codegen must not move.
    vs: VStack,
    /// Slow paths of every block, placed after the last block.
    slows: std.ArrayList(fast_paths.Slow) = .empty,
    /// The shared slow-path routines some slow path calls.
    routines: [routine_count]bool = @splat(false),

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
    const fixed_labels = 12;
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
    }

    fn blockLabel(index: usize) Label {
        return @intCast(fixed_labels + index);
    }

    pub fn newLabel(self: *Codegen) error{OutOfMemory}!Label {
        try self.labels.append(self.allocator, unbound);
        return @intCast(self.labels.items.len - 1);
    }

    pub fn bind(self: *Codegen, label: Label) void {
        self.labels.items[label] = self.e.offset();
    }

    fn fixup(self: *Codegen, label: Label, kind: a64.FixupKind) Error!void {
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

    fn cbz(self: *Codegen, reg: Reg, label: Label) Error!void {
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

    fn chargeGas(self: *Codegen, amount: u64) Error!void {
        if (amount == 0) return;
        try self.subsConst(R.gas, amount);
        try self.bcond(.lt, exit_oog);
    }

    fn prologue(self: *Codegen) Error!void {
        const e = &self.e;
        try e.stp(a64.fp, a64.lr, a64.sp, -frame_size, .pre);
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
    fn ctxCall(self: *Codegen, offset: u32, arg: ?u16, pops: usize, pushes: usize) Error!void {
        const e = &self.e;
        try self.vs.flush();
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
    /// trampoline ends the run with a fallback before the call.
    fn emitHost(self: *Codegen, instr: Instr) Error!void {
        const e = &self.e;
        const shape = instr.shape();
        try self.vs.flush();
        try e.ldr(R.call, R.helpers, shape.helper);
        try self.cbz(R.call, exit_budget);
        try e.str(R.sp, R.ctx, ctxOffset("stack_ptr"));
        try e.str(R.gas, R.ctx, ctxOffset("gas_remaining"));
        try e.mov(0, R.ctx);
        try e.blr(R.call);
        try e.ldr(R.sp, R.ctx, ctxOffset("stack_ptr"));
        try e.ldr(R.gas, R.ctx, ctxOffset("gas_remaining"));
        try self.cbnzW(0, exit_helper_err);
        if (!try self.vs.afterCall(shape.pops, shape.pushes)) return error.UnsupportedOpcode;
        if (instr.kind == .host_exit) try self.exitWith(.stop);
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
        var index = dest[0];
        if (index == zr) {
            try e.movz(T.c, 0, 0);
            index = T.c;
        }
        try self.cmpConst(index, self.an.table_len);
        try self.bcond(.hs, exit_invalid_jump);
        try self.fixup(jump_table, .adrp);
        try e.adrpPlaceholder(T.a);
        try e.addImm(T.a, T.a, 0);
        try e.ldrswIndexed(T.b, T.a, index);
        try self.cbz(T.b, exit_invalid_jump);
        try e.add(T.a, T.a, T.b);
        try e.br(T.a);
    }

    pub fn staticTarget(self: *Codegen, target: u256) Label {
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

        if (self.count_budget) {
            try self.subsConst(R.budget, block.count);
            try self.bcond(.lo, exit_budget);
        }
        try self.chargeGas(self.segmentGas(block.start_pc, block.end_pc));
        if (block.min_stack > 0) {
            try e.sub(T.a, R.base, R.sp);
            try self.cmpConst(T.a, @as(u64, block.min_stack) * 32);
            try self.bcond(.lo, exit_underflow);
        }
        if (block.max_growth > 0) {
            try e.sub(T.a, R.sp, R.limit);
            try self.cmpConst(T.a, @as(u64, block.max_growth) * 32);
            try self.bcond(.lo, exit_overflow);
        }

        try self.vs.begin(block.min_stack);
        var pc: u32 = block.start_pc;
        var segment_ended = false;
        while (pc < block.end_pc) {
            if (segment_ended) try self.chargeGas(self.segmentGas(pc, block.end_pc));
            const instr = Instr.decode(self.code, self.kinds, pc);
            segment_ended = instr.kind.endsSegment();
            pc = try self.emitInstr(instr, block.end_pc);
        }
        if (block.falls_through) {
            try self.vs.flush();
            if (index + 1 == self.an.blocks.items.len) try self.exitWith(.stop);
        }
    }

    /// Emits one instruction and returns the pc of the next one to emit. A
    /// comparison that feeds a JUMPI with a constant destination consumes
    /// the instructions up to and including that JUMPI.
    fn emitInstr(self: *Codegen, instr: Instr, end_pc: u32) Error!u32 {
        const vs = &self.vs;
        switch (instr.kind) {
            .push => try vs.pushConst(instr.immediate(self.code)),
            .pc => try vs.pushConst(instr.pc),
            .pop => vs.releaseVal(try self.popVal()),
            .dup => if (!try vs.dup(instr.op - 0x7F)) return error.UnsupportedOpcode,
            .swap => if (!try vs.swap(instr.op - 0x8F)) return error.UnsupportedOpcode,
            .calldatasize => try ops.pushField(self, ctxOffset("calldata_len")),
            .codesize => try vs.pushConst(self.code.len),
            .env_address, .env_word => try ops.pushEnv(self, instr),
            .msize => try ops.pushField(self, ctxOffset("memory_len")),
            .gas => {
                const reg = try vs.alloc();
                try self.e.mov(reg, R.gas);
                try vs.push(.{ .reg64 = reg });
            },
            .add, .sub, .mul, .and_, .or_, .xor => try ops.emitBinary(self, instr),
            .lt, .gt, .slt, .sgt, .eq, .iszero => return ops.emitCompare(self, instr, end_pc),
            .not => try ops.emitNot(self),
            .binary_helper => switch (instr.op) {
                0x04, 0x06 => try fast_paths.divMod(self, instr),
                0x05, 0x07 => try fast_paths.signedDivMod(self, instr),
                0x1B, 0x1C => try ops.emitShift(self, instr),
                else => try ops.pureHelper(self, instr),
            },
            .unary_helper => try ops.emitClz(self),
            .ternary_helper => try ops.pureHelper(self, instr),
            .calldataload => try fast_paths.load(self, .calldataload),
            .mload => try fast_paths.load(self, .mload),
            .mstore => try fast_paths.store(self, .mstore),
            .mstore8 => try fast_paths.store(self, .mstore8),
            .exp => try self.ctxCall(instr.shape().helper, self.exp_byte_gas, 2, 1),
            .keccak => try self.ctxCall(instr.shape().helper, null, 2, 1),
            .mcopy => try self.ctxCall(instr.shape().helper, null, 3, 0),
            .host, .host_exit => try self.emitHost(instr),
            .stop, .invalid, .jumpdest, .ret, .revert, .jump, .jumpi => try self.emitControl(instr.kind),
            .unsupported => return error.UnsupportedOpcode,
        }
        return instr.next();
    }

    fn emitControl(self: *Codegen, kind: Kind) Error!void {
        const vs = &self.vs;
        switch (kind) {
            .stop => {
                try vs.flush();
                try self.exitWith(.stop);
            },
            .invalid => try self.b(exit_invalid_opcode),
            .jumpdest => {},
            .ret, .revert => {
                const revert = kind == .revert;
                try self.ctxCall(helperOffset("ret"), @intFromBool(revert), 2, 0);
                try self.exitWith(if (revert) .revert else .return_ok);
            },
            .jump => try self.emitJump(try self.popVal()),
            .jumpi => {
                const dest = try self.popVal();
                const condition = try self.popVal();
                if (condition == .const_u256) {
                    if (condition.const_u256 != 0) return self.emitJump(dest);
                    vs.releaseVal(dest);
                    return;
                }
                const target: ?Limbs = if (dest == .const_u256) null else try vs.toRegs(dest);
                const flag = try vs.toRegs(condition);
                try lower.testZero(vs, flag);
                vs.release(flag);
                // The flush changes no flag and no register `target` owns.
                try vs.flush();
                const limbs = target orelse return self.bcond(.ne, self.staticTarget(dest.const_u256));
                const skip = try self.newLabel();
                try self.bcond(.eq, skip);
                try self.dynamicJump(limbs);
                self.bind(skip);
                vs.release(limbs);
            },
            else => return error.UnsupportedOpcode,
        }
    }

    fn emitJump(self: *Codegen, dest: VVal) Error!void {
        const vs = &self.vs;
        if (dest == .const_u256) {
            try vs.flush();
            return self.b(self.staticTarget(dest.const_u256));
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
        const blocks = self.an.blocks.items;
        // Typical code needs four to five instructions per bytecode byte.
        try self.e.words.ensureTotalCapacity(self.allocator, self.code.len * 5 + 256);
        try self.labels.ensureTotalCapacity(self.allocator, fixed_labels + blocks.len * 2 + 64);
        try self.fixups.ensureTotalCapacity(self.allocator, blocks.len * 8 + 64);
        try self.labels.appendNTimes(self.allocator, unbound, fixed_labels + blocks.len);
        try self.prologue();
        for (0..blocks.len) |index| try self.emitBlock(index);
        // After the last block, where no block can fall into them.
        for (self.slows.items) |slow| try fast_paths.emitSlow(self, slow);
        for (std.enums.values(fast_paths.Routine)) |routine| {
            if (self.routines[@backingInt(routine)]) try fast_paths.emitRoutine(self, routine);
        }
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
