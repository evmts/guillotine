//! Tier 3 code generation: analyzed EVM bytecode to one LLVM function with
//! the Tier 2 entry signature, `fn (ctx: *JitContext) callconv(.c) u32`.
//!
//! The function follows the Tier 2 contract (`x86_64_codegen.zig`): static
//! gas is charged per segment, stack bounds are checked once per block, a
//! helper sees the exact gas left, and every exceptional exit zeroes gas.
//!
//! Shape of the IR for analysis block `B`:
//!
//!     B.dyn   (from the dispatch switch, or the caller for block 0)
//!             load the carried items from the in-memory stack
//!     B.main  (phis: sp, carried items; from B.dyn, fallthrough and static
//!             jumps) charge gas, check bounds, then the block body
//!
//! Static jumps are direct branches that pass the items the target reads as
//! phi operands. Dynamic jumps go to one dispatch block: a constant table
//! maps the destination pc to a dense block number, and a `switch` on that
//! number becomes a jump table.
//!
//! Gas checks are deferred on straight-line code: a block that only its
//! predecessor falls into subtracts its gas without a branch, and the next
//! checked point (a jump target's entry, a helper call, GAS, an exit) tests
//! the sign. Nothing observable runs in between, so a run that is out of gas
//! still ends out of gas.

const std = @import("std");
const root = @import("../root.zig");
const analysis = @import("../analysis.zig");
const c = @import("c.zig");
const ir_mod = @import("ir.zig");
const prepass = @import("prepass.zig");
const vstack = @import("vstack.zig");
const emit_ops = @import("emit_ops.zig");
const outline = @import("emit_outline.zig");

const Ir = ir_mod.Ir;
const Value = ir_mod.Value;
const Block = ir_mod.Block;
const Instr = analysis.Instr;
const ExitCode = root.ExitCode;

pub const Config = struct {
    /// Charge every block against `JitContext.instruction_budget`.
    count_budget: bool = true,
    exp_byte_gas: u8 = 50,
    /// Write the whole stack to memory before a normal exit. A host that
    /// never reads the stack of a finished frame turns this off.
    preserve_stack: bool = true,
    /// `Options.inline_return`: RETURN and REVERT with an empty or in-bounds
    /// range store the output range in the context and skip the `ret` helper.
    inline_return: bool = false,
};

pub const Error = error{ OutOfMemory, Layout, UnsupportedOpcode };

const Gate = struct { block: Block, sp: Value, first: u32 };

const Node = struct {
    main: Gate,
    dyn: ?Gate = null,
    carried: u8,
};

const Dispatch = struct { block: Block, target: Value, sp: Value };
const HelperErr = struct { block: Block, code: Value };

pub fn ctxOffset(comptime field: []const u8) i64 {
    return @offsetOf(root.JitContext, field);
}

pub const Emitter = struct {
    allocator: std.mem.Allocator,
    ir: Ir,
    code: []const u8,
    kinds: *const analysis.KindTable,
    an: *const analysis.Analysis,
    plans: *const prepass.Plans,
    config: Config,

    ctx_arg: Value = undefined,
    helpers: Value = undefined,
    base_int: Value = undefined,
    limit_int: Value = undefined,
    gas_slot: Value = undefined,
    budget_slot: Value = undefined,
    /// Stack temporaries for the operands and result of a wide-arithmetic helper.
    scratch: [4]Value = undefined,
    /// The module's out-of-line helper functions, built on first use.
    outlined: [outline.count]?Value = @splat(null),

    nodes: []Node = &.{},
    phis: std.ArrayList(Value) = .empty,
    cold_blocks: std.ArrayList(Block) = .empty,
    exits: [6]?Block = @splat(null),
    helper_err: ?HelperErr = null,
    dispatch: ?Dispatch = null,

    st: vstack.VStack = undefined,
    saved: std.ArrayList(vstack.Item) = .empty,
    /// Static gas of the current segment not yet consumed by emitted opcodes.
    seg_remaining: u64 = 0,
    /// Known lower bound of `memory_len` at the current instruction.
    mem_bound: u64 = 0,
    /// The bound every block except block 0 starts with: block 0 runs first.
    entry_bound: u64 = 0,
    /// The current block's LLVM block already has a terminator.
    terminated: bool = false,
    /// Gas was charged without a sign test since the last check, so the gas
    /// value may be negative; see `settleGas`.
    unchecked: bool = false,
    index: u32 = 0,

    pub fn deinit(self: *Emitter) void {
        self.allocator.free(self.nodes);
        self.phis.deinit(self.allocator);
        self.cold_blocks.deinit(self.allocator);
        self.saved.deinit(self.allocator);
        self.st.deinit();
    }

    pub fn ctxPtr(self: *const Emitter, comptime field: []const u8) Value {
        return self.ir.bytePtr(self.ctx_arg, ctxOffset(field));
    }

    pub fn loadCtx(self: *const Emitter, ty: c.TypeRef, comptime field: []const u8) Value {
        return self.ir.load(ty, self.ctxPtr(field), 8, .context);
    }

    pub fn loadConstCtx(self: *const Emitter, ty: c.TypeRef, comptime field: []const u8) Value {
        return self.ir.load(ty, self.ctxPtr(field), 8, .frame_const);
    }

    pub fn markCold(self: *Emitter, block: Block) error{OutOfMemory}!void {
        try self.cold_blocks.append(self.allocator, block);
    }

    pub fn storeCtx(self: *const Emitter, value: Value, comptime field: []const u8) void {
        self.ir.store(value, self.ctxPtr(field), @alignOf(@FieldType(root.JitContext, field)), .context);
    }

    pub fn gas(self: *const Emitter) Value {
        return c.LLVMBuildLoad2(self.ir.b, self.ir.i64, self.gas_slot, "");
    }

    pub fn setGas(self: *const Emitter, value: Value) void {
        _ = c.LLVMBuildStore(self.ir.b, value, self.gas_slot);
    }

    /// Branches to `exit` when `bad` holds and continues in a new block.
    pub fn guard(self: *Emitter, bad: Value, exit: Block) void {
        const next = self.ir.block("");
        self.ir.condBr(bad, exit, next, .unlikely);
        self.ir.at(next);
    }

    /// The block of an exceptional exit: gas 0, `code` stored and returned.
    pub fn exitBlock(self: *Emitter, code: ExitCode) Block {
        const slot: usize = switch (code) {
            .out_of_gas => 0,
            .stack_underflow => 1,
            .stack_overflow => 2,
            .invalid_jump => 3,
            .invalid_opcode => 4,
            else => 5,
        };
        if (self.exits[slot]) |block| return block;
        const here = self.ir.current();
        const block = self.ir.block("halt");
        self.ir.at(block);
        self.haltWith(self.ir.int(self.ir.i32, @backingInt(if (slot == 5) ExitCode.fallback else code)));
        self.ir.at(here);
        self.exits[slot] = block;
        return block;
    }

    fn haltWith(self: *Emitter, code: Value) void {
        self.storeCtx(self.ir.int(self.ir.i64, 0), "gas_remaining");
        self.storeCtx(code, "exit_code");
        _ = c.LLVMBuildRet(self.ir.b, code);
    }

    /// Exits with the nonzero code a helper returned.
    pub fn helperFailed(self: *Emitter, code: Value) Block {
        if (self.helper_err == null) {
            const here = self.ir.current();
            const block = self.ir.block("helper_err");
            self.ir.at(block);
            const phi = self.ir.phi(self.ir.i32);
            self.haltWith(phi);
            self.ir.at(here);
            self.helper_err = .{ .block = block, .code = phi };
        }
        self.ir.incoming(self.helper_err.?.code, code, self.ir.current());
        return self.helper_err.?.block;
    }

    /// Subtracts `amount` from the gas left; out of gas when it goes negative.
    pub fn charge(self: *Emitter, amount: u64) void {
        if (amount == 0 and !self.unchecked) return;
        const left = c.LLVMBuildSub(self.ir.b, self.gas(), self.ir.int(self.ir.i64, amount), "");
        self.setGas(left);
        const short = self.ir.icmp(.slt, left, self.ir.int(self.ir.i64, 0));
        self.guard(short, self.exitBlock(.out_of_gas));
        self.unchecked = false;
    }

    /// Subtracts `amount` without testing the result; a later check tests it.
    fn chargeDeferred(self: *Emitter, amount: u64) void {
        if (amount == 0) return;
        self.setGas(c.LLVMBuildSub(self.ir.b, self.gas(), self.ir.int(self.ir.i64, amount), ""));
        self.unchecked = true;
    }

    /// Tests the gas left now if a deferred charge is pending. Called before
    /// anything that observes gas or leaves the function normally.
    pub fn settleGas(self: *Emitter) void {
        if (self.unchecked) self.testGas();
        self.unchecked = false;
    }

    /// Out of gas when the gas left is negative. Leaves `unchecked` alone:
    /// for a check on one arm of a branch that rejoins.
    pub fn testGas(self: *Emitter) void {
        const short = self.ir.icmp(.slt, self.gas(), self.ir.int(self.ir.i64, 0));
        self.guard(short, self.exitBlock(.out_of_gas));
    }

    /// A normal exit: the stack pointer, the gas left and `code`.
    pub fn finish(self: *Emitter, code: ExitCode) void {
        self.settleGas();
        if (self.config.preserve_stack) self.st.flushAll();
        self.storeCtx(self.st.topPtr(), "stack_ptr");
        self.storeCtx(self.gas(), "gas_remaining");
        const value = self.ir.int(self.ir.i32, @backingInt(code));
        self.storeCtx(value, "exit_code");
        _ = c.LLVMBuildRet(self.ir.b, value);
        self.terminated = true;
    }

    fn endsSegment(kind: analysis.Kind) bool {
        return switch (kind) {
            .exp, .keccak, .mcopy, .ret, .revert, .host, .host_exit => true,
            else => false,
        };
    }

    /// Static gas of the segment that starts at `start`, within one block.
    fn segmentGas(self: *const Emitter, start: u32, end_pc: u32) u64 {
        var total: u64 = 0;
        var pc = start;
        while (pc < end_pc) {
            const instr = Instr.decode(self.code, self.kinds, pc);
            total += instr.shape().gas;
            if (endsSegment(instr.kind)) break;
            pc = instr.next();
        }
        return total;
    }

    fn prologue(self: *Emitter) Value {
        const ir = &self.ir;
        ir.at(ir.block("entry"));
        self.gas_slot = c.LLVMBuildAlloca(ir.b, ir.i64, "gas");
        self.budget_slot = c.LLVMBuildAlloca(ir.b, ir.i64, "budget");
        for (&self.scratch) |*slot| {
            slot.* = c.LLVMBuildAlloca(ir.b, ir.i256, "scratch");
            c.LLVMSetAlignment(slot.*, 32);
        }
        self.ctx_arg = c.LLVMGetParam(ir.func, 0);
        self.helpers = self.loadCtx(ir.ptr, "helpers");
        self.base_int = self.loadCtx(ir.i64, "stack_base");
        self.limit_int = self.loadCtx(ir.i64, "stack_limit");
        self.setGas(self.loadCtx(ir.i64, "gas_remaining"));
        if (self.config.count_budget) {
            _ = c.LLVMBuildStore(ir.b, self.loadCtx(ir.i64, "instruction_budget"), self.budget_slot);
        }
        return self.loadCtx(ir.ptr, "stack_ptr");
    }

    fn newGate(self: *Emitter, name: [*:0]const u8, carried: u8) error{OutOfMemory}!Gate {
        const ir = &self.ir;
        const block = ir.block(name);
        ir.at(block);
        const made = Gate{ .block = block, .sp = ir.phi(ir.ptr), .first = @intCast(self.phis.items.len) };
        for (0..carried) |_| try self.phis.append(self.allocator, ir.phi(ir.i256));
        return made;
    }

    fn createNodes(self: *Emitter) error{OutOfMemory}!void {
        self.nodes = try self.allocator.alloc(Node, self.an.blocks.items.len);
        for (self.nodes, self.plans.items) |*node, plan| {
            const carried: u8 = @popCount(plan.carry);
            node.* = .{ .main = undefined, .carried = carried };
            if (!plan.reachable) continue;
            if (plan.dynamic_entry) node.dyn = try self.newGate("dyn", 0);
            node.main = try self.newGate("main", carried);
        }
    }

    /// Block entry: instruction budget, the first segment's gas, then stack
    /// bounds, in the order Tier 2 checks them.
    fn gate(self: *Emitter, sp: Value) void {
        const ir = &self.ir;
        const block = self.an.blocks.items[self.index];
        const plan = self.plans.items[self.index];
        if (self.config.count_budget) {
            const budget = c.LLVMBuildLoad2(ir.b, ir.i64, self.budget_slot, "");
            const count = ir.int(ir.i64, block.count);
            self.guard(ir.icmp(.ult, budget, count), self.exitBlock(.fallback));
            _ = c.LLVMBuildStore(ir.b, c.LLVMBuildSub(ir.b, budget, count, ""), self.budget_slot);
        }
        const amount = self.segmentGas(block.start_pc, block.end_pc);
        // Only the previous block falls into a block that is neither a jump
        // target nor block 0, so its gas check can wait.
        if (plan.dynamic_entry or block.is_dest) {
            self.unchecked = false;
            self.charge(amount);
        } else {
            self.chargeDeferred(amount);
        }
        if (!plan.dynamic_entry and !plan.static_check) return;
        const sp_int = c.LLVMBuildPtrToInt(ir.b, sp, ir.i64, "");
        if (block.min_stack > 0) {
            const have = c.LLVMBuildSub(ir.b, self.base_int, sp_int, "");
            const need = ir.int(ir.i64, @as(u64, block.min_stack) * 32);
            self.guard(ir.icmp(.ult, have, need), self.exitBlock(.stack_underflow));
        }
        if (block.max_growth > 0) {
            const room = c.LLVMBuildSub(ir.b, sp_int, self.limit_int, "");
            const need = ir.int(ir.i64, @as(u64, block.max_growth) * 32);
            self.guard(ir.icmp(.ult, room, need), self.exitBlock(.stack_overflow));
        }
    }

    /// The dynamic entry of the block: loads the carried items from the
    /// in-memory stack, after checking that the deepest of them exists. The
    /// full bounds check follows in the block's gate, so a dynamic entry that
    /// is both out of gas and too shallow reports the underflow.
    fn emitDynamicEntry(self: *Emitter) void {
        const ir = &self.ir;
        const node = self.nodes[self.index];
        const dyn = node.dyn orelse return;
        const plan = self.plans.items[self.index];
        const main_phis = self.phis.items[node.main.first..][0..node.carried];
        ir.at(dyn.block);
        if (plan.carry != 0) {
            const deepest: u64 = 32 - @clz(plan.carry);
            const sp_int = c.LLVMBuildPtrToInt(ir.b, dyn.sp, ir.i64, "");
            const have = c.LLVMBuildSub(ir.b, self.base_int, sp_int, "");
            self.guard(ir.icmp(.ult, have, ir.int(ir.i64, deepest * 32)), self.exitBlock(.stack_underflow));
        }
        var next: usize = 0;
        for (0..32) |depth| {
            if (plan.carry & (@as(u32, 1) << @intCast(depth)) == 0) continue;
            const slot = ir.bytePtr(dyn.sp, @intCast(depth * 32));
            ir.incoming(main_phis[next], ir.load(ir.i256, slot, 32, .stack), ir.current());
            next += 1;
        }
        ir.incoming(node.main.sp, dyn.sp, ir.current());
        ir.br(node.main.block);
    }

    /// Leaves the block for block `to` on a static edge: the items `to`
    /// reads travel as phi operands, the others are written to memory.
    pub fn edge(self: *Emitter, to: u32) Error!void {
        const ir = &self.ir;
        if (!self.plans.items[to].static_entry) return error.Layout;
        const stat = self.nodes[to].main;
        const mask = self.plans.items[to].carry;
        var values: [prepass.max_carry_depth]Value = undefined;
        var count: usize = 0;
        for (0..32) |depth| {
            if (mask & (@as(u32, 1) << @intCast(depth)) == 0) continue;
            values[count] = try self.carriedValue(depth);
            count += 1;
        }
        self.st.flushExcept(mask | self.plans.items[to].dead);
        const from = ir.current();
        ir.incoming(stat.sp, self.st.topPtr(), from);
        for (self.phis.items[stat.first..][0..count], values[0..count]) |phi, value| ir.incoming(phi, value, from);
        ir.br(stat.block);
    }

    /// The item `depth` below the top, for a successor that carries it.
    ///
    /// This block's own bounds check proves `min_stack + delta` items exist
    /// here. A deeper item is the successor's requirement, not yet checked:
    /// its slot may lie past the stack base, so it is loaded only when the
    /// stack is deep enough. When it is not, the successor's bounds check
    /// fails before the value is used.
    fn carriedValue(self: *Emitter, depth: usize) Error!Value {
        const ir = &self.ir;
        const block = self.an.blocks.items[self.index];
        const proven = @as(i64, block.min_stack) + self.st.delta();
        if (depth < self.st.len() or @as(i64, @intCast(depth)) < proven) return self.st.get(depth);
        const top = self.st.topPtr();
        const have = c.LLVMBuildSub(ir.b, self.base_int, c.LLVMBuildPtrToInt(ir.b, top, ir.i64, ""), "");
        const present = ir.icmp(.ugt, have, ir.int(ir.i64, depth * 32));
        const from = ir.current();
        const load = ir.block("");
        const next = ir.block("");
        ir.condBr(present, load, next, .likely);
        ir.at(load);
        const loaded = ir.load(ir.i256, ir.bytePtr(top, @intCast(depth * 32)), 32, .stack);
        ir.br(next);
        ir.at(next);
        const value = ir.phi(ir.i256);
        ir.incoming(value, loaded, load);
        ir.incoming(value, ir.word(0), from);
        return value;
    }

    /// The edge taken when control runs off the end of the block.
    pub fn fallEdge(self: *Emitter) Error!void {
        if (self.index + 1 == self.nodes.len) return self.finish(.stop);
        try self.edge(self.index + 1);
    }

    pub fn staticEdge(self: *Emitter, target: prepass.Target) Error!void {
        switch (target) {
            .block => |to| try self.edge(to),
            .invalid => self.ir.br(self.exitBlock(.invalid_jump)),
        }
    }

    /// Jumps to the destination `dest` through the dispatch block. The whole
    /// stack must be in memory.
    pub fn toDispatch(self: *Emitter, dest: Value) error{OutOfMemory}!void {
        const ir = &self.ir;
        if (self.an.table_len == 0) return ir.br(self.exitBlock(.invalid_jump));
        const dispatch = self.ensureDispatch();
        ir.incoming(dispatch.target, dest, ir.current());
        ir.incoming(dispatch.sp, self.st.topPtr(), ir.current());
        ir.br(dispatch.block);
    }

    fn ensureDispatch(self: *Emitter) Dispatch {
        if (self.dispatch) |dispatch| return dispatch;
        const ir = &self.ir;
        const here = ir.current();
        const block = ir.block("dispatch");
        ir.at(block);
        self.dispatch = .{ .block = block, .target = ir.phi(ir.i256), .sp = ir.phi(ir.ptr) };
        ir.at(here);
        return self.dispatch.?;
    }

    fn finishDispatch(self: *Emitter) error{OutOfMemory}!void {
        const ir = &self.ir;
        if (self.an.table_len == 0 or !self.plans.has_dynamic_jump) return;
        const dispatch = self.ensureDispatch();
        const table = try self.allocator.alloc(u16, self.an.table_len);
        defer self.allocator.free(table);
        @memset(table, 0);
        var cases: c_uint = 0;
        for (self.an.blocks.items, self.nodes, 0..) |block, node, number| {
            if (number == 0 and !block.is_dest) continue;
            if (node.dyn == null) continue;
            table[block.start_pc] = @intCast(number + 1);
            cases += 1;
        }
        const bytes = std.mem.sliceAsBytes(table);
        const global = c.LLVMAddGlobal(ir.module, c.LLVMArrayType2(ir.i16, table.len), "jumpdests");
        c.LLVMSetInitializer(global, c.LLVMConstDataArray(ir.i16, bytes.ptr, bytes.len));
        c.LLVMSetGlobalConstant(global, 1);
        c.LLVMSetLinkage(global, .private);
        c.LLVMSetUnnamedAddress(global, .global);

        ir.at(dispatch.block);
        const invalid = self.exitBlock(.invalid_jump);
        const in_range = ir.icmp(.ult, dispatch.target, ir.word(self.an.table_len));
        self.guard(c.LLVMBuildNot(ir.b, in_range, ""), invalid);
        const pc = c.LLVMBuildTrunc(ir.b, dispatch.target, ir.i64, "");
        const entry = [_]Value{pc};
        const slot = c.LLVMBuildInBoundsGEP2(ir.b, ir.i16, global, &entry, 1, "");
        const number = ir.load(ir.i16, slot, 2, .table);
        const from = ir.current();
        const sw = c.LLVMBuildSwitch(ir.b, number, invalid, cases);
        for (self.nodes, 0..) |node, index| {
            const dyn = node.dyn orelse continue;
            if (table[self.an.blocks.items[index].start_pc] != index + 1) continue;
            c.LLVMAddCase(sw, ir.int(ir.i16, index + 1), dyn.block);
            ir.incoming(dyn.sp, dispatch.sp, from);
        }
    }

    fn emitBlock(self: *Emitter) Error!void {
        const blocks = self.an.blocks.items;
        const block = blocks[self.index];
        self.emitDynamicEntry();
        const node = self.nodes[self.index];
        self.ir.at(node.main.block);
        self.gate(node.main.sp);
        const carried = self.phis.items[node.main.first..][0..node.carried];
        try self.st.begin(node.main.sp, self.plans.items[self.index].carry, carried);
        const continues = self.index > 0 and !block.is_dest and blocks[self.index - 1].falls_through;
        if (!continues) self.mem_bound = if (self.index == 0) 0 else self.entry_bound;
        self.seg_remaining = self.segmentGas(block.start_pc, block.end_pc);
        self.terminated = false;

        var pc: u32 = block.start_pc;
        var segment_ended = false;
        while (pc < block.end_pc) {
            if (segment_ended) {
                self.seg_remaining = self.segmentGas(pc, block.end_pc);
                self.charge(self.seg_remaining);
            }
            const instr = Instr.decode(self.code, self.kinds, pc);
            self.seg_remaining -= instr.shape().gas;
            segment_ended = endsSegment(instr.kind);
            try emit_ops.emit(self, instr);
            pc = instr.next();
        }
        if (!self.terminated) try self.fallEdge();
        if (self.index == 0) self.entry_bound = self.mem_bound;
    }

    /// Emits the whole function body into `ir.func`.
    pub fn generate(self: *Emitter) Error!void {
        self.st = .{ .allocator = self.allocator, .ir = &self.ir };
        const sp = self.prologue();
        const entry = self.ir.current();
        try self.createNodes();
        if (self.nodes.len == 0) return error.Layout;
        const first = self.nodes[0].dyn orelse return error.Layout;
        self.ir.at(entry);
        self.ir.incoming(first.sp, sp, entry);
        self.ir.br(first.block);
        for (0..self.nodes.len) |index| {
            if (!self.plans.items[index].reachable) continue;
            self.index = @intCast(index);
            try self.emitBlock();
        }
        try self.finishDispatch();
        for (self.cold_blocks.items) |cold| self.ir.moveBlockToEnd(cold);
        for (self.exits) |maybe_exit| {
            if (maybe_exit) |exit| self.ir.moveBlockToEnd(exit);
        }
        if (self.helper_err) |err| self.ir.moveBlockToEnd(err.block);
    }
};
