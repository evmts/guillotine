//! Extracts a `storage_plan.Plan` from runtime bytecode with a bounded symbolic walk.
//!
//! The walk starts at pc 0 with symbolic call inputs. It follows constant jumps,
//! splits at the selector dispatch so each external function gets its own scope,
//! and explores both sides of other undecided branches within fixed budgets. A
//! slot expression is recorded whenever SLOAD or SSTORE sees one built from
//! constants, call inputs, keccak over tracked memory words, or the value of an
//! earlier read. Anything else is unknown and produces no advice.
//!
//! The walk allocates nothing: all state lives in a caller-owned `Workspace`.
//! Every loop is bounded by `Limits`, so hostile bytecode costs bounded CPU.
//! The result is advice only. It may list slots a call never touches and miss
//! slots it does; callers must not treat it as an access list.

const std = @import("std");
const storage_plan = @import("storage_plan.zig");

const workspace_mod = @import("storage_plan_workspace.zig");

pub const max_code_size = workspace_mod.max_code_size;
pub const Workspace = workspace_mod.Workspace;

pub const Limits = struct {
    /// Instructions walked across the whole contract.
    total_steps: u32 = 400_000,
    /// Instructions walked inside one selector's function.
    scope_steps: u32 = 4096,
    /// Undecided branches explored on both sides inside one function.
    scope_forks: u16 = 16,
    /// Reads recorded per function.
    scope_reads: u16 = 16,
    /// Instructions walked before a selector is chosen.
    dispatch_steps: u32 = 16_384,
    /// Undecided non-selector branches explored on both sides before a selector is chosen.
    dispatch_forks: u16 = 256,
};

const Extractor = struct {
    code: []const u8,
    ws: *Workspace,
    limits: Limits,
    steps: u32 = 0,
    truncated: bool = false,

    fn scopeIndex(scope: u16) usize {
        return if (scope == storage_plan.any_scope) workspace_mod.any_index else scope;
    }

    fn chargeStep(self: *Extractor, scope: u16) bool {
        const index = scopeIndex(scope);
        const limit = if (index == workspace_mod.any_index) self.limits.dispatch_steps else self.limits.scope_steps;
        if (self.steps >= self.limits.total_steps or self.ws.scope_steps[index] >= limit) {
            self.truncated = true;
            return false;
        }
        self.steps += 1;
        self.ws.scope_steps[index] += 1;
        return true;
    }

    fn runPath(self: *Extractor, state: *workspace_mod.State) void {
        while (state.pc < self.code.len) {
            if (!self.chargeStep(state.scope)) return;
            if (!self.step(state)) return;
        }
    }

    /// Applies one instruction. Returns false when the path ends.
    fn step(self: *Extractor, state: *workspace_mod.State) bool {
        const op = self.code[state.pc];
        return switch (op) {
            0x01...0x0b, 0x10...0x1e => self.stepArithmetic(state, op),
            0x20 => self.stepKeccak(state),
            0x30...0x4a => self.stepEnvironment(state, op),
            0x50...0x53, 0x58...0x5e => self.stepMemory(state, op),
            0x54, 0x55 => self.stepStorage(state, op),
            0x56, 0x57 => self.stepJump(state, op),
            0x5f...0x7f => self.stepPush(state, op),
            0x80...0x8f => blk: {
                const node = state.peek(@as(usize, op - 0x7f)) orelse break :blk false;
                break :blk advance(state, node);
            },
            0x90...0x9f => blk: {
                if (!state.swap(@as(usize, op - 0x8f))) break :blk false;
                state.pc += 1;
                break :blk true;
            },
            0xa0...0xa4 => blk: {
                var count: usize = @as(usize, op - 0xa0) + 2;
                while (count > 0) : (count -= 1) _ = state.pop() orelse break :blk false;
                state.pc += 1;
                break :blk true;
            },
            0xf0...0xff => self.stepCall(state, op),
            else => false,
        };
    }

    fn advance(state: *workspace_mod.State, pushed: ?u16) bool {
        if (pushed) |node| state.push(node);
        state.pc += 1;
        return true;
    }

    fn stepPush(self: *Extractor, state: *workspace_mod.State, op: u8) bool {
        const len: usize = op - 0x5f;
        const start: usize = state.pc + 1;
        const end = @min(start + len, self.code.len);
        var value: u256 = 0;
        if (start < end) {
            for (self.code[start..end]) |byte| value = (value << 8) | byte;
        }
        const missing = len - (end -| start);
        if (missing > 0) value <<= @as(u8, @intCast(missing * 8));
        state.push(self.ws.constant(value));
        state.pc += @intCast(len + 1);
        return true;
    }

    fn stepArithmetic(self: *Extractor, state: *workspace_mod.State, op: u8) bool {
        const tag: ?storage_plan.Tag = switch (op) {
            0x01 => .add,
            0x02 => .mul,
            0x03 => .sub,
            0x04 => .div,
            0x10 => .lt,
            0x11 => .gt,
            0x14 => .eq,
            0x16 => .bit_and,
            0x17 => .bit_or,
            0x18 => .bit_xor,
            0x1b => .shl,
            0x1c => .shr,
            else => null,
        };
        if (op == 0x15 or op == 0x19 or op == 0x1e) {
            const a = state.pop() orelse return false;
            if (op == 0x1e) return advance(state, workspace_mod.unknown);
            return advance(state, self.ws.unary(if (op == 0x15) .is_zero else .bit_not, a));
        }
        if (op == 0x08 or op == 0x09) {
            _ = state.popN(3) orelse return false;
            return advance(state, workspace_mod.unknown);
        }
        const args = state.popN(2) orelse return false;
        const binary_tag = tag orelse return advance(state, workspace_mod.unknown);
        return advance(state, self.ws.binary(binary_tag, args[0], args[1]));
    }

    fn stepKeccak(self: *Extractor, state: *workspace_mod.State) bool {
        const args = state.popN(2) orelse return false;
        const offset = self.ws.constOf(args[0]) orelse return advance(state, workspace_mod.unknown);
        const len = self.ws.constOf(args[1]) orelse return advance(state, workspace_mod.unknown);
        if (offset > workspace_mod.max_offset) return advance(state, workspace_mod.unknown);
        if (len == 32) return advance(state, self.ws.keccak(state.memLoad(offset), null));
        if (len == 64) {
            return advance(state, self.ws.keccak(state.memLoad(offset), state.memLoad(offset + 32)));
        }
        return advance(state, workspace_mod.unknown);
    }

    fn stepEnvironment(self: *Extractor, state: *workspace_mod.State, op: u8) bool {
        switch (op) {
            0x30 => return advance(state, self.ws.intern(.address, 0, 0)),
            0x32 => return advance(state, self.ws.intern(.origin, 0, 0)),
            0x33 => return advance(state, self.ws.intern(.caller, 0, 0)),
            0x34 => return advance(state, self.ws.intern(.call_value, 0, 0)),
            0x36 => return advance(state, self.ws.intern(.calldata_size, 0, 0)),
            0x38 => return advance(state, self.ws.constant(self.code.len)),
            0x3d => return advance(state, if (state.called) workspace_mod.unknown else self.ws.constant(0)),
            0x35 => {
                const offset_node = state.pop() orelse return false;
                const offset = self.ws.constOf(offset_node) orelse return advance(state, workspace_mod.unknown);
                if (offset >= 0xffff) return advance(state, workspace_mod.unknown);
                return advance(state, self.ws.intern(.calldata_word, @intCast(offset), 0));
            },
            0x31, 0x3b, 0x3f, 0x40, 0x49 => {
                _ = state.pop() orelse return false;
                return advance(state, workspace_mod.unknown);
            },
            0x37, 0x39, 0x3e => {
                const args = state.popN(3) orelse return false;
                self.forgetRange(state, args[0], args[2]);
                if (op == 0x37) self.noteCalldataCopy(state, args);
                return advance(state, null);
            },
            0x3c => {
                const args = state.popN(4) orelse return false;
                self.forgetRange(state, args[1], args[3]);
                return advance(state, null);
            },
            else => return advance(state, workspace_mod.unknown),
        }
    }

    /// Records `CALLDATACOPY(dest, 0, CALLDATASIZE)`: memory at `dest` now mirrors the calldata.
    fn noteCalldataCopy(self: *Extractor, state: *workspace_mod.State, args: [3]u16) void {
        const dest = self.ws.constOf(args[0]) orelse return;
        const source = self.ws.constOf(args[1]) orelse return;
        if (dest > workspace_mod.max_offset or source != 0) return;
        if (self.ws.tagOf(args[2]) != .calldata_size) return;
        state.forward_dest = @intCast(dest);
    }

    fn forgetRange(self: *Extractor, state: *workspace_mod.State, start_node: u16, len_node: u16) void {
        state.forward_dest = null;
        const start = self.ws.constOf(start_node);
        const len = self.ws.constOf(len_node);
        if (start == null or len == null) {
            state.mem_count = 0;
            return;
        }
        state.memForget(start.?, len.?);
    }

    fn stepMemory(self: *Extractor, state: *workspace_mod.State, op: u8) bool {
        switch (op) {
            0x50 => {
                _ = state.pop() orelse return false;
                return advance(state, null);
            },
            0x51 => {
                const offset_node = state.pop() orelse return false;
                const offset = self.ws.constOf(offset_node) orelse return advance(state, workspace_mod.unknown);
                return advance(state, state.memLoad(offset));
            },
            0x52 => {
                const args = state.popN(2) orelse return false;
                state.forward_dest = null;
                const offset = self.ws.constOf(args[0]);
                if (offset == null or offset.? > workspace_mod.max_offset) {
                    state.mem_count = 0;
                    return advance(state, null);
                }
                state.memStore(@intCast(offset.?), args[1]);
                return advance(state, null);
            },
            0x53 => {
                const args = state.popN(2) orelse return false;
                self.forgetRange(state, args[0], self.ws.constant(1));
                return advance(state, null);
            },
            0x58 => return advance(state, self.ws.constant(state.pc)),
            0x59, 0x5a => return advance(state, workspace_mod.unknown),
            0x5b => return advance(state, null),
            0x5c => {
                _ = state.pop() orelse return false;
                return advance(state, workspace_mod.unknown);
            },
            0x5d => {
                _ = state.popN(2) orelse return false;
                return advance(state, null);
            },
            else => {
                const args = state.popN(3) orelse return false;
                self.forgetRange(state, args[0], args[2]);
                return advance(state, null);
            },
        }
    }

    fn stepStorage(self: *Extractor, state: *workspace_mod.State, op: u8) bool {
        const slot = state.pop() orelse return false;
        if (op == 0x55) {
            _ = state.pop() orelse return false;
            if (slot != workspace_mod.unknown) _ = self.addRead(state.scope, slot, .slot, .write, false);
            return advance(state, null);
        }
        if (slot == workspace_mod.unknown) return advance(state, workspace_mod.unknown);
        const index = self.addRead(state.scope, slot, .slot, .read, false) orelse return advance(state, workspace_mod.unknown);
        return advance(state, self.ws.intern(.read_value, index, 0));
    }

    /// Records an access once per scope, merging read and write. Returns its workspace index.
    fn addRead(
        self: *Extractor,
        scope: u16,
        expr: u16,
        kind: storage_plan.ReadKind,
        access: storage_plan.Access,
        forwards_calldata: bool,
    ) ?u16 {
        for (self.ws.reads[0..self.ws.read_count], 0..) |*read, index| {
            if (read.expr != expr or read.kind != kind) continue;
            if (read.scope != storage_plan.any_scope and read.scope != scope) continue;
            read.access = read.access.merge(access);
            return @intCast(index);
        }
        const scope_index = scopeIndex(scope);
        if (self.ws.read_count >= workspace_mod.ws_reads or self.ws.scope_reads[scope_index] >= self.limits.scope_reads) {
            self.truncated = true;
            return null;
        }
        self.ws.reads[self.ws.read_count] = .{
            .expr = expr,
            .scope = scope,
            .kind = kind,
            .access = access,
            .forwards_calldata = forwards_calldata,
        };
        self.ws.scope_reads[scope_index] += 1;
        self.ws.read_count += 1;
        return @intCast(self.ws.read_count - 1);
    }

    fn stepJump(self: *Extractor, state: *workspace_mod.State, op: u8) bool {
        const dest_node = state.pop() orelse return false;
        const dest = self.ws.constOf(dest_node);
        const target: ?u32 = if (dest != null and self.ws.isJumpdest(dest.?, self.code.len)) @intCast(dest.?) else null;
        if (op == 0x56) {
            state.pc = target orelse return false;
            return true;
        }
        const cond = state.pop() orelse return false;
        const fallthrough = state.pc + 1;
        if (self.ws.constOf(cond)) |value| {
            state.pc = if (value == 0) fallthrough else target orelse return false;
            return true;
        }
        const taken = target orelse {
            state.pc = fallthrough;
            return true;
        };
        if (state.scope == storage_plan.any_scope) {
            if (self.ws.selectorBranch(cond)) |branch| return self.forkSelector(state, branch, taken, fallthrough);
        }
        return self.forkGeneric(state, taken, fallthrough);
    }

    fn enqueue(self: *Extractor, state: *const workspace_mod.State, pc: u32) bool {
        if (self.ws.pending_count >= workspace_mod.max_pending) {
            self.truncated = true;
            return false;
        }
        self.ws.pending[self.ws.pending_count] = state.*;
        self.ws.pending[self.ws.pending_count].pc = pc;
        self.ws.pending_count += 1;
        return true;
    }

    /// Queues the rest of the dispatcher and walks the matched function now.
    fn forkSelector(self: *Extractor, state: *workspace_mod.State, branch: workspace_mod.SelectorBranch, taken: u32, fallthrough: u32) bool {
        const matched = if (branch.on_taken) taken else fallthrough;
        const rest = if (branch.on_taken) fallthrough else taken;
        const scope = self.selectorScope(branch.selector) orelse {
            state.pc = rest;
            return true;
        };
        _ = self.enqueue(state, rest);
        state.pc = matched;
        state.scope = scope;
        return true;
    }

    fn selectorScope(self: *Extractor, selector: u32) ?u16 {
        for (self.ws.selectors[0..self.ws.selector_count], 0..) |known, index| {
            if (known == selector) return @intCast(index);
        }
        if (self.ws.selector_count >= storage_plan.max_selectors) {
            self.truncated = true;
            return null;
        }
        self.ws.selectors[self.ws.selector_count] = selector;
        self.ws.selector_count += 1;
        return @intCast(self.ws.selector_count - 1);
    }

    /// Explores both sides while the scope has fork budget, then only the taken
    /// side, which is where compilers place the non-reverting continuation.
    fn forkGeneric(self: *Extractor, state: *workspace_mod.State, taken: u32, fallthrough: u32) bool {
        const index = scopeIndex(state.scope);
        const limit = if (index == workspace_mod.any_index) self.limits.dispatch_forks else self.limits.scope_forks;
        if (self.ws.scope_forks[index] < limit and self.enqueue(state, taken)) {
            self.ws.scope_forks[index] += 1;
            state.pc = fallthrough;
            return true;
        }
        self.truncated = true;
        state.pc = taken;
        return true;
    }

    fn stepCall(self: *Extractor, state: *workspace_mod.State, op: u8) bool {
        switch (op) {
            0xf0, 0xf5 => {
                var count: usize = if (op == 0xf0) 3 else 4;
                while (count > 0) : (count -= 1) _ = state.pop() orelse return false;
            },
            0xf1, 0xf2 => {
                const args = state.popN(7) orelse return false;
                self.forgetRange(state, args[5], args[6]);
            },
            0xf4, 0xfa => {
                const args = state.popN(6) orelse return false;
                if (op == 0xf4 and args[1] != workspace_mod.unknown) {
                    const forwards = state.forward_dest != null and
                        self.ws.constOf(args[2]) == @as(u256, state.forward_dest.?) and
                        self.ws.tagOf(args[3]) == .calldata_size;
                    _ = self.addRead(state.scope, args[1], .delegate, .read, forwards);
                }
                self.forgetRange(state, args[4], args[5]);
            },
            else => return false,
        }
        state.called = true;
        return advance(state, workspace_mod.unknown);
    }
};

/// Builds `plan` from `code` with default limits.
pub fn extract(code: []const u8, ws: *Workspace, plan: *storage_plan.Plan) void {
    extractWithLimits(code, ws, plan, .{});
}

/// Builds `plan` from `code`. Never fails: unsupported code yields
/// `Status.unsupported` and exhausted budgets set `Plan.truncated`.
pub fn extractWithLimits(code: []const u8, ws: *Workspace, plan: *storage_plan.Plan, limits: Limits) void {
    plan.reset(.unsupported);
    if (code.len == 0 or code.len > max_code_size or code[0] == 0xef) return;
    ws.reset(code);
    var extractor = Extractor{ .code = code, .ws = ws, .limits = limits };
    ws.pending[0] = .{};
    ws.pending_count = 1;
    while (ws.pending_count > 0) {
        ws.pending_count -= 1;
        var state = ws.pending[ws.pending_count];
        extractor.runPath(&state);
    }
    compact(ws, plan, extractor.truncated);
}

const MarkCost = struct { nodes: usize = 0, consts: usize = 0, class: storage_plan.ReadClass = .fixed };

/// Marks the nodes under `root`: `reach` for this read, and tentative (2) in
/// `marks` for nodes no kept read uses yet. Returns null when the expression
/// needs a read that was dropped.
fn markTentative(ws: *Workspace, root: u16) ?MarkCost {
    var cost = MarkCost{};
    var failed = false;
    @memset(ws.reach[0 .. @as(usize, root) + 1], false);
    ws.reach[root] = true;
    var position: usize = @as(usize, root) + 1;
    while (position > 1) {
        position -= 1;
        if (!ws.reach[position]) continue;
        const node = ws.nodes[position];
        cost.class = maxClass(cost.class, classOf(node.tag));
        if (ws.marks[position] == 0) {
            ws.marks[position] = 2;
            cost.nodes += 1;
            if (node.tag == .constant) cost.consts += 1;
        }
        if (node.tag == .read_value and ws.read_remap[node.a] == workspace_mod.dropped_read) failed = true;
        const arity = storage_plan.operandCount(node.tag);
        if (arity >= 1) ws.reach[node.a] = true;
        if (arity == 2) ws.reach[node.b] = true;
    }
    return if (failed) null else cost;
}

fn classOf(tag: storage_plan.Tag) storage_plan.ReadClass {
    return switch (tag) {
        .read_value => .dependent,
        .keccak1, .keccak2 => .hashed,
        .calldata_word, .calldata_size, .caller, .address, .origin, .call_value => .input,
        else => .fixed,
    };
}

fn maxClass(a: storage_plan.ReadClass, b: storage_plan.ReadClass) storage_plan.ReadClass {
    return if (@backingInt(b) > @backingInt(a)) b else a;
}

/// Turns tentative marks under `root` into `to` (1 commits, 0 rolls back).
fn settleMarks(ws: *Workspace, root: u16, to: u8) void {
    var position: usize = @as(usize, root) + 1;
    while (position > 1) {
        position -= 1;
        if (ws.marks[position] == 2) ws.marks[position] = to;
    }
}

/// Copies the reads that fit, and only the nodes they use, into `plan`.
fn compact(ws: *Workspace, plan: *storage_plan.Plan, truncated: bool) void {
    @memset(ws.marks[0..ws.node_count], 0);
    var kept_nodes: usize = 0;
    var kept_consts: usize = 0;
    var kept_reads: usize = 0;
    var cut = truncated;
    for (ws.reads[0..ws.read_count], 0..) |read, index| {
        ws.read_remap[index] = workspace_mod.dropped_read;
        const cost = markTentative(ws, read.expr);
        const fits = cost != null and kept_reads < storage_plan.max_reads and
            kept_nodes + cost.?.nodes <= storage_plan.max_nodes and
            kept_consts + cost.?.consts <= storage_plan.max_consts;
        settleMarks(ws, read.expr, if (fits) 1 else 0);
        if (!fits) {
            cut = true;
            continue;
        }
        kept_nodes += cost.?.nodes;
        kept_consts += cost.?.consts;
        ws.read_remap[index] = @intCast(kept_reads);
        plan.reads[kept_reads] = .{
            .expr = read.expr,
            .scope = read.scope,
            .kind = read.kind,
            .access = read.access,
            .class = cost.?.class,
            .forwards_calldata = read.forwards_calldata,
        };
        kept_reads += 1;
    }
    emitNodes(ws, plan);
    for (plan.reads[0..kept_reads]) |*read| read.expr = ws.remap[read.expr];
    @memcpy(plan.selectors[0..ws.selector_count], ws.selectors[0..ws.selector_count]);
    plan.selector_count = @intCast(ws.selector_count);
    plan.read_count = @intCast(kept_reads);
    plan.truncated = cut;
    plan.status = if (kept_reads > 0) .ok else .empty;
}

/// Writes committed nodes in workspace order, which keeps operands below users.
fn emitNodes(ws: *Workspace, plan: *storage_plan.Plan) void {
    var node_count: u16 = 0;
    var const_count: u16 = 0;
    for (ws.nodes[1..ws.node_count], 1..) |node, position| {
        if (ws.marks[position] != 1) continue;
        var out = node;
        const arity = storage_plan.operandCount(node.tag);
        if (node.tag == .constant) {
            plan.consts[const_count] = ws.consts[node.a];
            out.a = const_count;
            const_count += 1;
        }
        if (node.tag == .read_value) {
            out.a = ws.read_remap[node.a];
            plan.reads[out.a].has_dependents = true;
        }
        if (arity >= 1) out.a = ws.remap[node.a];
        if (arity == 2) out.b = ws.remap[node.b];
        plan.nodes[node_count] = out;
        ws.remap[position] = node_count;
        node_count += 1;
    }
    plan.node_count = node_count;
    plan.const_count = const_count;
}

const fixtures = @import("storage_plan_fixtures.zig");

test "extract finds fixed, caller, calldata and nested mapping slots per selector" {
    const allocator = std.testing.allocator;
    const ws = try allocator.create(Workspace);
    defer allocator.destroy(ws);
    var code: [fixtures.probe_hex.len / 2]u8 = undefined;
    _ = try std.fmt.hexToBytes(&code, fixtures.probe_hex);
    var plan = storage_plan.Plan{};
    extract(&code, ws, &plan);
    try std.testing.expectEqual(storage_plan.Status.ok, plan.status);
    try std.testing.expectEqual(@as(u16, 10), plan.selector_count);

    const caller: [20]u8 = @splat(0xc1);
    const caller_word: u256 = std.mem.readInt(u160, &caller, .big);
    const Case = struct { selector: u32, args: [2]u256, want: []const u256, class: storage_plan.ReadClass };
    const cases = [_]Case{
        .{ .selector = fixtures.selector_total, .args = .{ 0, 0 }, .want = &.{0}, .class = .fixed },
        .{
            .selector = fixtures.selector_balance_of,
            .args = .{ 0xb0b, 0 },
            .want = &.{storage_plan.keccakWords(&.{ 0xb0b, 1 })},
            .class = .hashed,
        },
        .{
            .selector = fixtures.selector_mine,
            .args = .{ 0, 0 },
            .want = &.{storage_plan.keccakWords(&.{ caller_word, 1 })},
            .class = .hashed,
        },
        .{
            .selector = fixtures.selector_transfer,
            .args = .{ 0xb0b, 5 },
            .want = &.{ storage_plan.keccakWords(&.{ caller_word, 1 }), storage_plan.keccakWords(&.{ 0xb0b, 1 }) },
            .class = .hashed,
        },
        .{
            .selector = fixtures.selector_allowed,
            .args = .{ 0xa11ce, 0xb0b },
            .want = &.{storage_plan.keccakWords(&.{ 0xb0b, storage_plan.keccakWords(&.{ 0xa11ce, 5 }) })},
            .class = .hashed,
        },
    };
    for (cases) |case| {
        var calldata: [68]u8 = @splat(0);
        std.mem.writeInt(u32, calldata[0..4], case.selector, .big);
        std.mem.writeInt(u256, calldata[4..36], case.args[0], .big);
        std.mem.writeInt(u256, calldata[36..68], case.args[1], .big);
        const inputs = storage_plan.Inputs{ .calldata = &calldata, .calldata_len = calldata.len, .caller = caller };
        const scope = plan.scopeOf(inputs);
        try std.testing.expect(scope != storage_plan.any_scope);
        for (case.want) |want| {
            var found = false;
            for (0..plan.read_count) |index| {
                if (!plan.applies(index, scope) or plan.reads[index].kind == .delegate) continue;
                const slot = plan.resolve(index, inputs, &.{}) orelse continue;
                if (slot != want) continue;
                found = true;
                try std.testing.expectEqual(case.class, plan.reads[index].class);
            }
            try std.testing.expect(found);
        }
    }
}

test "extract models an index read that unlocks two independent array element reads" {
    const allocator = std.testing.allocator;
    const ws = try allocator.create(Workspace);
    defer allocator.destroy(ws);
    var code: [fixtures.probe_hex.len / 2]u8 = undefined;
    _ = try std.fmt.hexToBytes(&code, fixtures.probe_hex);
    var plan = storage_plan.Plan{};
    extract(&code, ws, &plan);

    var calldata: [4]u8 = undefined;
    std.mem.writeInt(u32, &calldata, fixtures.selector_pair, .big);
    const inputs = storage_plan.Inputs{ .calldata = &calldata, .calldata_len = 4 };
    const scope = plan.scopeOf(inputs);
    try std.testing.expect(scope != storage_plan.any_scope);

    var values: [storage_plan.max_reads]?u256 = @splat(null);
    var cursor_read: ?usize = null;
    var pending: usize = 0;
    for (0..plan.read_count) |index| {
        if (!plan.applies(index, scope)) continue;
        const slot = plan.resolve(index, inputs, &values) orelse {
            pending += 1;
            try std.testing.expectEqual(storage_plan.ReadClass.dependent, plan.reads[index].class);
            continue;
        };
        if (slot == 2) cursor_read = index;
    }
    // a[i] and b[i] wait for the cursor value; nothing else does.
    try std.testing.expectEqual(@as(usize, 2), pending);
    const cursor = cursor_read orelse return error.TestExpectedCursorRead;

    values[cursor] = 7;
    const want_a = storage_plan.keccakWords(&.{3}) +% 7;
    const want_b = storage_plan.keccakWords(&.{4}) +% 7;
    var found_a = false;
    var found_b = false;
    for (0..plan.read_count) |index| {
        if (!plan.applies(index, scope) or !plan.dependsOn(index, cursor)) continue;
        const slot = plan.resolve(index, inputs, &values) orelse return error.TestExpectedResolvedSlot;
        if (slot == want_a) found_a = true;
        if (slot == want_b) found_b = true;
    }
    try std.testing.expect(found_a and found_b);
    try std.testing.expect(plan.reads[cursor].has_dependents);
}

test "extract records a calldata-forwarding delegatecall whose target is a stored address" {
    const allocator = std.testing.allocator;
    const ws = try allocator.create(Workspace);
    defer allocator.destroy(ws);
    var code: [fixtures.forwarder_hex.len / 2]u8 = undefined;
    _ = try std.fmt.hexToBytes(&code, fixtures.forwarder_hex);
    var plan = storage_plan.Plan{};
    extract(&code, ws, &plan);
    try std.testing.expectEqual(storage_plan.Status.ok, plan.status);
    try std.testing.expectEqual(@as(u16, 2), plan.read_count);

    const slot_read = plan.reads[0];
    try std.testing.expectEqual(storage_plan.ReadKind.slot, slot_read.kind);
    try std.testing.expectEqual(storage_plan.Access.read, slot_read.access);
    try std.testing.expectEqual(storage_plan.any_scope, slot_read.scope);
    try std.testing.expectEqual(fixtures.forwarder_slot, plan.resolve(0, .{}, &.{}).?);

    const target_read = plan.reads[1];
    try std.testing.expectEqual(storage_plan.ReadKind.delegate, target_read.kind);
    try std.testing.expect(target_read.forwards_calldata);
    try std.testing.expect(plan.dependsOn(1, 0));
    try std.testing.expect(slot_read.has_dependents and !target_read.has_dependents);
    try std.testing.expect(plan.resolve(1, .{}, &.{null}) == null);
    try std.testing.expectEqual(@as(u256, 0xbeef), plan.resolve(1, .{}, &.{0xbeef}).?);
}

test "extract rejects unsupported code and stays bounded on hostile code" {
    const allocator = std.testing.allocator;
    const ws = try allocator.create(Workspace);
    defer allocator.destroy(ws);
    var plan = storage_plan.Plan{};

    extract(&.{}, ws, &plan);
    try std.testing.expectEqual(storage_plan.Status.unsupported, plan.status);
    extract(&.{ 0xef, 0x01, 0x00 }, ws, &plan);
    try std.testing.expectEqual(storage_plan.Status.unsupported, plan.status);
    const oversized = try allocator.alloc(u8, max_code_size + 1);
    defer allocator.free(oversized);
    @memset(oversized, 0x5b);
    extract(oversized, ws, &plan);
    try std.testing.expectEqual(storage_plan.Status.unsupported, plan.status);

    // JUMPDEST PUSH0 JUMP: an unconditional loop ends at the dispatch step budget.
    extract(&.{ 0x5b, 0x5f, 0x56 }, ws, &plan);
    try std.testing.expectEqual(storage_plan.Status.empty, plan.status);
    try std.testing.expect(plan.truncated);

    // JUMPDEST CALLVALUE PUSH0 JUMPI PUSH0 JUMP: every pass forks on an workspace_mod.unknown condition.
    extract(&.{ 0x5b, 0x34, 0x5f, 0x57, 0x5f, 0x56 }, ws, &plan);
    try std.testing.expect(plan.truncated);

    // Stack underflow, a jump into PUSH data and a truncated PUSH32 end their paths quietly.
    extract(&.{ 0x01, 0x54 }, ws, &plan);
    try std.testing.expectEqual(storage_plan.Status.empty, plan.status);
    extract(&.{ 0x60, 0x5b, 0x60, 0x01, 0x56 }, ws, &plan);
    try std.testing.expectEqual(storage_plan.Status.empty, plan.status);
    extract(&.{ 0x7f, 0x01 }, ws, &plan);
    try std.testing.expectEqual(storage_plan.Status.empty, plan.status);
}

test "extract keeps a valid subset when limits are tiny" {
    const allocator = std.testing.allocator;
    const ws = try allocator.create(Workspace);
    defer allocator.destroy(ws);
    var code: [fixtures.probe_hex.len / 2]u8 = undefined;
    _ = try std.fmt.hexToBytes(&code, fixtures.probe_hex);
    var plan = storage_plan.Plan{};
    extractWithLimits(&code, ws, &plan, .{ .total_steps = 600, .scope_steps = 60, .scope_forks = 1, .scope_reads = 1 });
    try std.testing.expect(plan.truncated);
    for (plan.reads[0..plan.read_count]) |read| {
        try std.testing.expect(read.expr < plan.node_count);
        try std.testing.expect(read.scope == storage_plan.any_scope or read.scope < plan.selector_count);
    }
    for (plan.nodes[0..plan.node_count], 0..) |node, position| {
        const arity = storage_plan.operandCount(node.tag);
        if (arity >= 1) try std.testing.expect(node.a < position);
        if (arity == 2) try std.testing.expect(node.b < position);
        if (node.tag == .constant) try std.testing.expect(node.a < plan.const_count);
        if (node.tag == .read_value) try std.testing.expect(node.a < plan.read_count);
    }
}

test "extract reads a calldata word as a slot behind the DIV selector idiom" {
    const allocator = std.testing.allocator;
    const ws = try allocator.create(Workspace);
    defer allocator.destroy(ws);
    // PUSH1 0 CALLDATALOAD PUSH29 2^224 SWAP1 DIV PUSH4 ffffffff AND PUSH4 aabbccdd EQ PUSH1 0x33 JUMPI STOP
    // JUMPDEST PUSH1 4 CALLDATALOAD SLOAD STOP
    var code: [57]u8 = @splat(0);
    @memcpy(code[0..5], &[_]u8{ 0x60, 0x00, 0x35, 0x7c, 0x01 });
    @memcpy(code[33..57], &[_]u8{
        0x90, 0x04, 0x63, 0xff, 0xff, 0xff, 0xff, 0x16, 0x63, 0xaa, 0xbb, 0xcc, 0xdd, 0x14,
        0x60, 0x33, 0x57, 0x00, 0x5b, 0x60, 0x04, 0x35, 0x54, 0x00,
    });
    var plan = storage_plan.Plan{};
    extract(&code, ws, &plan);
    try std.testing.expectEqual(storage_plan.Status.ok, plan.status);
    try std.testing.expectEqual(@as(u16, 1), plan.read_count);
    try std.testing.expectEqual(@as(u32, 0xaabbccdd), plan.selectors[0]);
    try std.testing.expectEqual(storage_plan.ReadClass.input, plan.reads[0].class);

    var calldata: [36]u8 = @splat(0);
    std.mem.writeInt(u32, calldata[0..4], 0xaabbccdd, .big);
    calldata[35] = 0x2a;
    const inputs = storage_plan.Inputs{ .calldata = &calldata, .calldata_len = calldata.len };
    try std.testing.expect(plan.applies(0, plan.scopeOf(inputs)));
    try std.testing.expectEqual(@as(u256, 0x2a), plan.resolve(0, inputs, &.{}).?);

    // A call with another selector gets no advice from this function's read.
    std.mem.writeInt(u32, calldata[0..4], 0x11223344, .big);
    const other = storage_plan.Inputs{ .calldata = &calldata, .calldata_len = calldata.len };
    try std.testing.expect(!plan.applies(0, plan.scopeOf(other)));
}

test "extract keeps read, write and read-write access per predicted slot" {
    const allocator = std.testing.allocator;
    const ws = try allocator.create(Workspace);
    defer allocator.destroy(ws);
    var plan = storage_plan.Plan{};

    // PUSH1 1 PUSH1 4 CALLDATALOAD SSTORE STOP: a write with no read of the slot.
    extract(&.{ 0x60, 0x01, 0x60, 0x04, 0x35, 0x55, 0x00 }, ws, &plan);
    try std.testing.expectEqual(@as(u16, 1), plan.read_count);
    try std.testing.expectEqual(storage_plan.ReadKind.slot, plan.reads[0].kind);
    try std.testing.expectEqual(storage_plan.Access.write, plan.reads[0].access);
    try std.testing.expectEqual(storage_plan.ReadClass.input, plan.reads[0].class);
    try std.testing.expect(!plan.reads[0].has_dependents);

    // PUSH1 7 SLOAD PUSH1 1 ADD PUSH1 7 SSTORE STOP: one slot, read then written.
    extract(&.{ 0x60, 0x07, 0x54, 0x60, 0x01, 0x01, 0x60, 0x07, 0x55, 0x00 }, ws, &plan);
    try std.testing.expectEqual(@as(u16, 1), plan.read_count);
    try std.testing.expectEqual(storage_plan.Access.read_write, plan.reads[0].access);

    // PUSH1 1 PUSH1 7 SSTORE PUSH1 7 SLOAD STOP: written then read merges the same way.
    extract(&.{ 0x60, 0x01, 0x60, 0x07, 0x55, 0x60, 0x07, 0x54, 0x00 }, ws, &plan);
    try std.testing.expectEqual(@as(u16, 1), plan.read_count);
    try std.testing.expectEqual(storage_plan.Access.read_write, plan.reads[0].access);

    var code: [fixtures.probe_hex.len / 2]u8 = undefined;
    _ = try std.fmt.hexToBytes(&code, fixtures.probe_hex);
    extract(&code, ws, &plan);
    const caller: [20]u8 = @splat(0xc1);
    const Case = struct { selector: u32, slot: u256, access: storage_plan.Access };
    const cases = [_]Case{
        .{ .selector = fixtures.selector_balance_of, .slot = storage_plan.keccakWords(&.{ 0xb0b, 1 }), .access = .read },
        .{ .selector = fixtures.selector_transfer, .slot = storage_plan.keccakWords(&.{ 0xb0b, 1 }), .access = .read_write },
        // `cursor = index` stores a full word, so the compiler emits no SLOAD for slot 2.
        .{ .selector = fixtures.selector_seed, .slot = 2, .access = .write },
        .{ .selector = fixtures.selector_seed, .slot = 0, .access = .read_write },
        // The SSTORE-only functions: one predicted write each, no read.
        .{ .selector = fixtures.selector_set_cursor, .slot = 2, .access = .write },
        .{ .selector = fixtures.selector_set_marker, .slot = 6, .access = .write },
        // A write that always reverts is still a predicted write: the plan cannot tell.
        .{ .selector = fixtures.selector_fail_marker, .slot = 6, .access = .write },
    };
    for (cases) |case| {
        var calldata: [100]u8 = @splat(0);
        std.mem.writeInt(u32, calldata[0..4], case.selector, .big);
        std.mem.writeInt(u256, calldata[4..36], 0xb0b, .big);
        const inputs = storage_plan.Inputs{ .calldata = &calldata, .calldata_len = calldata.len, .caller = caller };
        const scope = plan.scopeOf(inputs);
        var found = false;
        for (0..plan.read_count) |index| {
            if (!plan.applies(index, scope) or plan.reads[index].kind != .slot) continue;
            const slot = plan.resolve(index, inputs, &.{}) orelse continue;
            if (slot != case.slot) continue;
            found = true;
            try std.testing.expectEqual(case.access, plan.reads[index].access);
        }
        try std.testing.expect(found);
    }
}
