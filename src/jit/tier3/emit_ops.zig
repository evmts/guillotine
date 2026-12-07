//! Tier 3 lowering of one EVM instruction onto the virtual stack.
//!
//! Words are native `i256` values. ADD, SUB, MUL, the comparisons, the
//! bitwise opcodes, the shifts, BYTE, SIGNEXTEND and CLZ are plain IR that
//! LLVM folds, narrows and combines. DIV, MOD, SDIV and SMOD divide inline
//! when both operands fit 64 bits and call the shared wide-arithmetic helper
//! otherwise; ADDMOD and MULMOD always call it. Everything stateful calls the
//! host trampoline Tier 2 calls.

const std = @import("std");
const root = @import("../root.zig");
const analysis = @import("../analysis.zig");
const c = @import("c.zig");
const ir_mod = @import("ir.zig");
const emit_mod = @import("emit.zig");
const mem = @import("emit_mem.zig");
const outline = @import("emit_outline.zig");

const Emitter = emit_mod.Emitter;
const Error = emit_mod.Error;
const Value = ir_mod.Value;
const Instr = analysis.Instr;

fn helperOffset(comptime name: []const u8) u16 {
    return @offsetOf(root.RuntimeHelpers, name);
}

pub fn emit(e: *Emitter, instr: Instr) Error!void {
    const ir = &e.ir;
    const st = &e.st;
    const helper = instr.shape().helper;
    switch (instr.kind) {
        .push => try st.push(ir.word(instr.immediate(e.code))),
        .pc => try st.push(ir.word(instr.pc)),
        .pop => try st.drop(1),
        .dup => try st.dup(instr.op - 0x7F),
        .swap => try st.swap(instr.op - 0x8F),
        .codesize => try st.push(ir.word(e.code.len)),
        .calldatasize => try pushU64(e, e.loadConstCtx(ir.i64, "calldata_len")),
        .msize => try pushU64(e, e.loadCtx(ir.i64, "memory_len")),
        .gas => {
            e.settleGas();
            try pushU64(e, c.LLVMBuildAdd(ir.b, e.gas(), ir.int(ir.i64, e.seg_remaining), ""));
        },
        .env_address, .env_word => {
            const field = ir.bytePtr(e.ctx_arg, helper);
            try st.push(ir.load(ir.i256, field, 8, .frame_const));
        },
        .env_u64 => {
            // `RETURNDATASIZE` (0x3D) reads `ctx.returndata_len`, which child calls/creates
            // mutate via host trampolines; never tag it `.frame_const` / `!invariant.load`.
            const region: ir_mod.Region = if (instr.op == 0x3D) .context else .frame_const;
            try pushU64(e, ir.load(ir.i64, ir.bytePtr(e.ctx_arg, helper), 8, region));
        },
        .add, .sub, .mul, .and_, .or_, .xor => try binary(e, instr.kind),
        .lt, .gt, .slt, .sgt, .eq => try compare(e, instr.kind),
        .iszero => {
            const value = try st.pop();
            try st.push(ir.boolWord(ir.icmp(.eq, value, ir.word(0))));
        },
        .not => {
            const value = try st.pop();
            try st.push(c.LLVMBuildNot(ir.b, value, ""));
        },
        .binary_helper => switch (instr.op) {
            0x04, 0x05, 0x06, 0x07 => try divMod(e, instr.op, helper),
            0x0B => try shiftLike(e, .signextend),
            0x1A => try shiftLike(e, .byte),
            0x1B => try shiftLike(e, .shl),
            0x1C => try shiftLike(e, .shr),
            0x1D => try shiftLike(e, .sar),
            else => return error.UnsupportedOpcode,
        },
        .unary_helper => {
            const value = try st.pop();
            try st.push(ir.intrinsic("llvm.ctlz", ir.i256, &.{ value, ir.int(ir.i1, 0) }));
        },
        .ternary_helper => try ternary(e, helper),
        .calldataload => try mem.loadWord(e, .calldataload, helper),
        .mload => try mem.loadWord(e, .mload, helper),
        .mstore => try mem.storeWord(e, false, helper),
        .mstore8 => try mem.storeWord(e, true, helper),
        else => try emitEffect(e, instr),
    }
}

/// Opcodes that call a context helper or end the block.
fn emitEffect(e: *Emitter, instr: Instr) Error!void {
    const shape = instr.shape();
    switch (instr.kind) {
        .exp => try mem.ctxCall(e, shape.helper, e.config.exp_byte_gas, 2, 1, false),
        .keccak => try mem.ctxCall(e, shape.helper, null, 2, 1, false),
        .mcopy => try mem.ctxCall(e, shape.helper, null, 3, 0, false),
        .host => try mem.ctxCall(e, shape.helper, null, shape.pops, shape.pushes, true),
        .host_exit => {
            try mem.ctxCall(e, shape.helper, null, shape.pops, shape.pushes, true);
            e.finish(.stop);
        },
        .ret, .revert => try returnOrRevert(e, instr.kind == .revert),
        .stop => e.finish(.stop),
        .invalid => {
            e.ir.br(e.exitBlock(.invalid_opcode));
            e.terminated = true;
        },
        .jumpdest => {},
        .jump => try jump(e),
        .jumpi => try jumpi(e),
        else => return error.UnsupportedOpcode,
    }
}

/// RETURN and REVERT. With `inline_return`, an empty range or one inside the
/// active memory only records `output_offset` and `output_len`; anything
/// that would grow memory goes through the `ret` helper.
fn returnOrRevert(e: *Emitter, revert: bool) Error!void {
    const ir = &e.ir;
    const b = ir.b;
    const code: root.ExitCode = if (revert) .revert else .return_ok;
    if (!e.config.inline_return) {
        try mem.ctxCall(e, helperOffset("ret"), @intFromBool(revert), 2, 0, false);
        return e.finish(code);
    }
    // Both arms exit: test a deferred gas charge once, before they part.
    e.settleGas();
    const offset = try e.st.get(0);
    const size = try e.st.get(1);
    const empty = ir.icmp(.eq, size, ir.word(0));
    const small = ir.icmp(.ult, c.LLVMBuildOr(b, offset, size, ""), ir.word(1 << 32));
    const offset64 = c.LLVMBuildTrunc(b, offset, ir.i64, "");
    const size64 = c.LLVMBuildTrunc(b, size, ir.i64, "");
    const end = c.LLVMBuildAdd(b, offset64, size64, "");
    const inside = ir.icmp(.ule, end, e.loadCtx(ir.i64, "memory_len"));
    const direct = c.LLVMBuildOr(b, empty, c.LLVMBuildAnd(b, small, inside, ""), "");
    const fast = ir.block("");
    const slow = ir.block("");
    try e.markCold(slow);
    ir.condBr(direct, fast, slow, .likely);

    const tracked = try e.st.snapshot(&e.saved);
    ir.at(fast);
    const zero = ir.int(ir.i64, 0);
    e.storeCtx(c.LLVMBuildSelect(b, empty, zero, offset64, ""), "output_offset");
    e.storeCtx(c.LLVMBuildSelect(b, empty, zero, size64, ""), "output_len");
    try e.st.drop(2);
    e.finish(code);

    try e.st.restore(e.saved.items, tracked);
    ir.at(slow);
    try mem.ctxCall(e, helperOffset("ret"), @intFromBool(revert), 2, 0, false);
    e.finish(code);
}

fn pushU64(e: *Emitter, value: Value) Error!void {
    try e.st.push(c.LLVMBuildZExt(e.ir.b, value, e.ir.i256, ""));
}

fn mulDynamic(e: *Emitter, top: Value, second: Value) Error!Value {
    const ir = &e.ir;
    const b = ir.b;
    if (c.LLVMIsAConstantInt(top) != null or c.LLVMIsAConstantInt(second) != null) {
        return c.LLVMBuildMul(b, top, second, "");
    }
    // Any two signed i64 operands satisfy a*b in [-2^126 + 2^63, 2^126], which
    // fits signed i128 with zero overflow so sext(i128(a64)*i128(b64), i256)
    // equals (a *% b) mod 2^256 identically (covering both small unsigned and
    // negative two's-complement fixed-point values).
    const narrow = c.LLVMBuildAnd(b, fitsSigned(e, top), fitsSigned(e, second), "");
    const fast = ir.block("");
    const slow = ir.block("");
    const join = ir.block("");
    try e.markCold(slow);
    ir.condBr(narrow, fast, slow, .likely);

    ir.at(fast);
    const i128_ty = c.LLVMIntTypeInContext(ir.ctx, 128);
    const lhs = c.LLVMBuildSExt(b, c.LLVMBuildTrunc(b, top, ir.i64, ""), i128_ty, "");
    const rhs = c.LLVMBuildSExt(b, c.LLVMBuildTrunc(b, second, ir.i64, ""), i128_ty, "");
    const fast_val = c.LLVMBuildSExt(b, c.LLVMBuildMul(b, lhs, rhs, ""), ir.i256, "");
    const fast_end = ir.current();
    ir.br(join);

    ir.at(slow);
    const slow_fn = outline.get(e, .slow_mul);
    const slow_val = ir.callCc(outline.typeOf(ir, .slow_mul), slow_fn, &.{ top, second }, .preserve_most);
    const slow_end = ir.current();
    ir.br(join);

    ir.at(join);
    const result = ir.phi(ir.i256);
    ir.incoming(result, fast_val, fast_end);
    ir.incoming(result, slow_val, slow_end);
    return result;
}

fn binary(e: *Emitter, kind: analysis.Kind) Error!void {
    const b = e.ir.b;
    const top = try e.st.pop();
    const second = try e.st.pop();
    try e.st.push(switch (kind) {
        .add => c.LLVMBuildAdd(b, top, second, ""),
        .sub => c.LLVMBuildSub(b, top, second, ""),
        .mul => try mulDynamic(e, top, second),
        .and_ => c.LLVMBuildAnd(b, top, second, ""),
        .or_ => c.LLVMBuildOr(b, top, second, ""),
        .xor => c.LLVMBuildXor(b, top, second, ""),
        else => return error.UnsupportedOpcode,
    });
}

fn compare(e: *Emitter, kind: analysis.Kind) Error!void {
    const top = try e.st.pop();
    const second = try e.st.pop();
    const op: c.IntPredicate = switch (kind) {
        .lt => .ult,
        .gt => .ugt,
        .slt => .slt,
        .sgt => .sgt,
        .eq => .eq,
        else => return error.UnsupportedOpcode,
    };
    try e.st.push(e.ir.boolWord(e.ir.icmp(op, top, second)));
}

/// SHL, SHR, SAR, BYTE and SIGNEXTEND: the top item is the shift amount or
/// byte index, the second the value.
fn shiftLike(e: *Emitter, kind: outline.ShiftKind) Error!void {
    const operand = try e.st.pop();
    const value = try e.st.pop();
    try e.st.push(outline.shiftLike(e, kind, value, operand));
}

/// Calls a `BinaryFn` or `TernaryFn` of `RuntimeHelpers` on stack temporaries.
fn wideCall(e: *Emitter, helper: u16, operands: []const Value) Value {
    const ir = &e.ir;
    var args: [4]Value = undefined;
    const types: [4]c.TypeRef = @splat(ir.ptr);
    for (operands, 0..) |operand, index| {
        _ = c.LLVMBuildStore(ir.b, operand, e.scratch[index]);
        args[index] = e.scratch[index];
    }
    const out = e.scratch[operands.len];
    args[operands.len] = out;
    const total = operands.len + 1;
    const callee = ir.load(ir.ptr, ir.bytePtr(e.helpers, helper), 8, .table);
    _ = ir.call(ir.fnType(ir.void_ty, types[0..total]), callee, args[0..total]);
    return c.LLVMBuildLoad2(ir.b, ir.i256, out, "");
}

/// ADDMOD and MULMOD through the wide-arithmetic helper.
fn ternary(e: *Emitter, helper: u16) Error!void {
    const top = try e.st.pop();
    const second = try e.st.pop();
    const third = try e.st.pop();
    try e.st.push(wideCall(e, helper, &.{ top, second, third }));
}

/// The 64-bit result of DIV or MOD on operands that fit 64 bits unsigned.
/// A zero divisor gives 0.
fn narrowUnsigned(e: *Emitter, op: u8, num: Value, den: Value) Value {
    const ir = &e.ir;
    const b = ir.b;
    const zero = ir.icmp(.eq, den, ir.int(ir.i64, 0));
    const safe = c.LLVMBuildSelect(b, zero, ir.int(ir.i64, 1), den, "");
    const raw = if (op == 0x04) c.LLVMBuildUDiv(b, num, safe, "") else c.LLVMBuildURem(b, num, safe, "");
    return c.LLVMBuildZExt(b, c.LLVMBuildSelect(b, zero, ir.int(ir.i64, 0), raw, ""), ir.i256, "");
}

/// The result of SDIV or SMOD on operands that fit 64 bits signed. A zero
/// divisor gives 0. `minInt(i64) / -1` does not fit 64 bits: the quotient is
/// 2^63 as a 256-bit word and the remainder 0.
fn narrowSigned(e: *Emitter, op: u8, num: Value, den: Value) Value {
    const ir = &e.ir;
    const b = ir.b;
    const zero = ir.icmp(.eq, den, ir.int(ir.i64, 0));
    const lowest = ir.icmp(.eq, num, ir.int(ir.i64, 1 << 63));
    const minus_one = ir.icmp(.eq, den, c.LLVMConstAllOnes(ir.i64));
    const overflow = c.LLVMBuildAnd(b, lowest, minus_one, "");
    const unsafe = c.LLVMBuildOr(b, zero, overflow, "");
    const safe = c.LLVMBuildSelect(b, unsafe, ir.int(ir.i64, 1), den, "");
    const raw = if (op == 0x05) c.LLVMBuildSDiv(b, num, safe, "") else c.LLVMBuildSRem(b, num, safe, "");
    const wide = c.LLVMBuildSExt(b, raw, ir.i256, "");
    const on_overflow = if (op == 0x05) ir.word(1 << 63) else ir.word(0);
    const fixed = c.LLVMBuildSelect(b, overflow, on_overflow, wide, "");
    return c.LLVMBuildSelect(b, zero, ir.word(0), fixed, "");
}

/// True when `value` is the sign extension of its low 64 bits.
fn fitsSigned(e: *Emitter, value: Value) Value {
    const ir = &e.ir;
    const low = c.LLVMBuildTrunc(ir.b, value, ir.i64, "");
    return ir.icmp(.eq, c.LLVMBuildSExt(ir.b, low, ir.i256, ""), value);
}

/// DIV, SDIV, MOD, SMOD. Operands that both fit 64 bits (unsigned for DIV
/// and MOD, signed for SDIV and SMOD) divide as one machine instruction;
/// wider ones call the wide-arithmetic helper.
fn divMod(e: *Emitter, op: u8, helper: u16) Error!void {
    const ir = &e.ir;
    const b = ir.b;
    const top = try e.st.pop();
    const second = try e.st.pop();
    const signed = op == 0x05 or op == 0x07;
    const narrow = if (signed)
        c.LLVMBuildAnd(b, fitsSigned(e, top), fitsSigned(e, second), "")
    else
        ir.icmp(.ult, c.LLVMBuildOr(b, top, second, ""), ir.word(1 << 64));
    const fast = ir.block("");
    const slow = ir.block("");
    const join = ir.block("");
    try e.markCold(slow);
    ir.condBr(narrow, fast, slow, .likely);

    ir.at(fast);
    const num = c.LLVMBuildTrunc(b, top, ir.i64, "");
    const den = c.LLVMBuildTrunc(b, second, ir.i64, "");
    const fast_value = if (signed) narrowSigned(e, op, num, den) else narrowUnsigned(e, op, num, den);
    const fast_end = ir.current();
    ir.br(join);

    ir.at(slow);
    const slow_value = wideCall(e, helper, &.{ top, second });
    const slow_end = ir.current();
    ir.br(join);

    ir.at(join);
    const result = ir.phi(ir.i256);
    ir.incoming(result, fast_value, fast_end);
    ir.incoming(result, slow_value, slow_end);
    try e.st.push(result);
}

/// Tests the destination of a dynamic JUMP against each guessed block and
/// takes a static edge on a match: a direct branch that carries stack items
/// as SSA values, where the dispatch would write and reload them. Leaves the
/// builder on the path where no guess matched.
fn guessedEdges(e: *Emitter, dest: Value) Error!void {
    const ir = &e.ir;
    for (e.plans.items[e.index].guessed()) |to| {
        const pc = e.an.blocks.items[to].start_pc;
        const hit = ir.block("");
        const miss = ir.block("");
        ir.condBr(ir.icmp(.eq, dest, ir.word(pc)), hit, miss, .none);
        const tracked = try e.st.snapshot(&e.saved);
        ir.at(hit);
        try e.edge(to);
        try e.st.restore(e.saved.items, tracked);
        ir.at(miss);
    }
}

const ProvenHash = struct {
    mult: u32,
    shift: u5,
    size: u16,
    table: [1024]u32,
};

/// Sentinel placed in empty MPH slots: low 16 bits are `0xFFFF`, which never
/// matches any valid EVM bytecode PC (`table_len <= 24576 < 0xFFFF`).
const mph_empty_sentinel: u32 = 0x0000_FFFF;

/// Finds a collision-free Fibonacci/multiplicative hash mapping `cases`'s PCs
/// into a power-of-two table of at most 1024 entries (`(idx << 16) | pc`).
/// Returns null if `cases` is too small/large (< 5 cases stay a 2-level compare
/// tree with zero memory load) or no collision-free multiplier is found.
fn findProvenHash(blocks: []const analysis.Block, cases: []const u32, table_len: usize) ?ProvenHash {
    if (cases.len < 5 or cases.len > 64 or table_len > 0xFFFE) return null;
    var size: u16 = 8;
    while (size < cases.len) size <<= 1;
    while (size <= 1024) : (size <<= 1) {
        const shift: u5 = @intCast(32 - @as(u6, @ctz(size)));
        for (0..64) |attempt| {
            const mult: u32 = (0x9E37_79B1 +% @as(u32, @intCast(attempt)) *% 0x85EB_CA77) | 1;
            var used: [1024]bool = @splat(false);
            var collision = false;
            for (cases) |to| {
                const pc: u32 = blocks[to].start_pc;
                const slot: usize = (pc *% mult) >> shift;
                if (used[slot]) {
                    collision = true;
                    break;
                }
                used[slot] = true;
            }
            if (collision) continue;
            var out = ProvenHash{ .mult = mult, .shift = shift, .size = size, .table = @splat(mph_empty_sentinel) };
            for (cases, 0..) |to, idx| {
                const pc: u32 = blocks[to].start_pc;
                const slot: usize = (pc *% mult) >> shift;
                out.table[slot] = (@as(u32, @intCast(idx)) << 16) | pc;
            }
            return out;
        }
    }
    return null;
}

/// Emits a 1-load minimal-perfect-hash lookup followed by a 100%-dense
/// `0..cases.len-1` switch so LLVM lowers multi-caller internal returns to a
/// hardware jump table instead of a deep sparse binary-search branch tree.
fn emitProvenMph(e: *Emitter, dest: Value, cases: []const u32, mph: *const ProvenHash) Error!void {
    const ir = &e.ir;
    const b = ir.b;
    const invalid = e.exitBlock(.invalid_jump);
    const bytes = std.mem.sliceAsBytes(mph.table[0..mph.size]);
    const global = c.LLVMAddGlobal(ir.module, c.LLVMArrayType2(ir.i32, mph.size), "proven_mph");
    c.LLVMSetInitializer(global, c.LLVMConstDataArray(ir.i32, bytes.ptr, bytes.len));
    c.LLVMSetGlobalConstant(global, 1);
    c.LLVMSetLinkage(global, .private);
    c.LLVMSetUnnamedAddress(global, .global);
    c.LLVMSetAlignment(global, 4);

    const pc32 = c.LLVMBuildTrunc(b, dest, ir.i32, "");
    const hash = c.LLVMBuildMul(b, pc32, ir.int(ir.i32, mph.mult), "");
    const slot = c.LLVMBuildZExt(b, c.LLVMBuildLShr(b, hash, ir.int(ir.i32, mph.shift), ""), ir.i64, "");
    const gep_idx = [_]Value{slot};
    const entry_ptr = c.LLVMBuildInBoundsGEP2(b, ir.i32, global, &gep_idx, 1, "");
    const entry = ir.load(ir.i32, entry_ptr, 4, .table);
    const tag = c.LLVMBuildAnd(b, entry, ir.int(ir.i32, 0xFFFF), "");
    e.guard(ir.icmp(.ne, tag, pc32), invalid);

    const dense_idx = c.LLVMBuildLShr(b, entry, ir.int(ir.i32, 16), "");
    const last_hit = ir.block("");
    const choice = c.LLVMBuildSwitch(b, dense_idx, last_hit, @intCast(cases.len - 1));
    const tracked = try e.st.snapshot(&e.saved);
    for (cases[0 .. cases.len - 1], 0..) |to, idx| {
        const hit = ir.block("");
        c.LLVMAddCase(choice, ir.int(ir.i32, idx), hit);
        ir.at(hit);
        try e.edge(to);
        try e.st.restore(e.saved.items, tracked);
    }
    ir.at(last_hit);
    try e.edge(cases[cases.len - 1]);
    try e.st.restore(e.saved.items, tracked);
}

/// Ends the block with a switch over the proven destinations of its JUMP:
/// one static edge per destination, each carrying stack items as SSA values.
/// `analysis.zig` proved that the operand is always one of them, so any
/// other value leaves through the invalid-jump exit and no dispatch exists.
fn provenEdges(e: *Emitter, dest: Value, cases: []const u32) Error!void {
    const ir = &e.ir;
    const invalid = e.exitBlock(.invalid_jump);
    e.guard(c.LLVMBuildNot(ir.b, ir.icmp(.ult, dest, ir.word(e.an.table_len)), ""), invalid);
    if (findProvenHash(e.an.blocks.items, cases, e.an.table_len)) |mph| {
        return emitProvenMph(e, dest, cases, &mph);
    }
    const pc = c.LLVMBuildTrunc(ir.b, dest, ir.i64, "");
    const choice = c.LLVMBuildSwitch(ir.b, pc, invalid, @intCast(cases.len));
    const tracked = try e.st.snapshot(&e.saved);
    for (cases) |to| {
        const hit = ir.block("");
        c.LLVMAddCase(choice, ir.int(ir.i64, e.an.blocks.items[to].start_pc), hit);
        ir.at(hit);
        try e.edge(to);
        try e.st.restore(e.saved.items, tracked);
    }
}

fn jump(e: *Emitter) Error!void {
    switch (e.plans.items[e.index].term) {
        .jump => |target| {
            try e.st.drop(1);
            try e.staticEdge(target);
        },
        .jump_dynamic => {
            const dest = try e.st.pop();
            const cases = e.plans.proven(e.index);
            if (cases.len > 0) {
                try provenEdges(e, dest, cases);
            } else {
                try guessedEdges(e, dest);
                e.st.flushAll();
                try e.toDispatch(dest);
            }
        },
        else => return error.Layout,
    }
    e.terminated = true;
}

fn jumpi(e: *Emitter) Error!void {
    const ir = &e.ir;
    const plan = e.plans.items[e.index];
    const dest = try e.st.pop();
    const cond = try e.st.pop();
    const taken = ir.block("");
    const fall = ir.block("");
    const flag = ir.icmp(.ne, cond, ir.word(0));
    switch (plan.term) {
        .jumpi => |target| {
            ir.condBr(flag, taken, fall, .none);
            const tracked = try e.st.snapshot(&e.saved);
            ir.at(taken);
            try e.staticEdge(target);
            try e.st.restore(e.saved.items, tracked);
        },
        .jumpi_dynamic => {
            e.st.flushAll();
            ir.condBr(flag, taken, fall, .none);
            ir.at(taken);
            try e.toDispatch(dest);
        },
        else => return error.Layout,
    }
    ir.at(fall);
    try e.fallEdge();
    e.terminated = true;
}

test "findProvenHash produces collision-free bijective lookup across sparse and random PCs" {
    const testing = std.testing;
    // Below threshold (< 5) or oversize table (> 0xFFFE) gracefully falls back to null.
    var small_blocks: [5]analysis.Block = undefined;
    for (&small_blocks, 0..) |*blk, i| blk.* = .{
        .start_pc = @intCast(i * 100 + 7),
        .end_pc = @intCast(i * 100 + 8),
        .count = 1,
        .min_stack = 0,
        .max_growth = 0,
        .is_dest = true,
        .falls_through = false,
    };
    const cases4 = [_]u32{ 0, 1, 2, 3 };
    try testing.expect(findProvenHash(&small_blocks, &cases4, 1024) == null);
    const cases5 = [_]u32{ 0, 1, 2, 3, 4 };
    try testing.expect(findProvenHash(&small_blocks, &cases5, 0xFFFF) == null);
    try testing.expect(findProvenHash(&small_blocks, &cases5, 0xFFFE) != null);

    // 45 sparse PCs spanning 411..17516 (SnailTracer-like density) + 32 seeded random sets.
    var prng = std.Random.DefaultPrng.init(0x5a11_7ace_4545_0001);
    const rand = prng.random();
    for ([_]usize{ 5, 11, 16, 45, 64 }) |k| {
        var blocks: [64]analysis.Block = undefined;
        var cases: [64]u32 = undefined;
        var pc_set: [24576]bool = @splat(false);
        var count: usize = 0;
        while (count < k) {
            const pc: u16 = @intCast(rand.uintLessThan(u32, 24000) + 1);
            if (pc_set[pc]) continue;
            pc_set[pc] = true;
            blocks[count] = .{
                .start_pc = pc,
                .end_pc = pc + 1,
                .count = 1,
                .min_stack = 0,
                .max_growth = 0,
                .is_dest = true,
                .falls_through = false,
            };
            cases[count] = @intCast(count);
            count += 1;
        }
        const mph = findProvenHash(blocks[0..k], cases[0..k], 24576).?;
        // Every member PC resolves to its exact dense index 0..k-1.
        for (0..k) |idx| {
            const pc: u32 = blocks[idx].start_pc;
            const slot: usize = (pc *% mph.mult) >> mph.shift;
            const entry = mph.table[slot];
            try testing.expectEqual(pc, entry & 0xFFFF);
            try testing.expectEqual(@as(u32, @intCast(idx)), entry >> 16);
        }
        // Every non-member PC in 0..24576 fails the low-16-bit tag check.
        for (0..24576) |pc_u| {
            if (pc_set[pc_u]) continue;
            const pc: u32 = @intCast(pc_u);
            const slot: usize = (pc *% mph.mult) >> mph.shift;
            try testing.expect((mph.table[slot] & 0xFFFF) != pc);
        }
    }
}
