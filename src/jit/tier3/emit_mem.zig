//! Tier 3 lowering of context helper calls and of the inline fast paths for
//! MLOAD, MSTORE, MSTORE8 and CALLDATALOAD.
//!
//! A fast path reads or writes the flat EVM memory (or calldata) directly as
//! one unaligned 256-bit access plus `llvm.bswap.i256`, when the access lies
//! inside the active length. Anything else, including every access that has
//! to grow memory, calls the same runtime helper Tier 2 calls, so memory
//! expansion and its gas have one implementation.
//!
//! `Emitter.mem_bound` is a compile-time lower bound of `memory_len`: memory
//! never shrinks inside a frame, so once an access at a constant offset
//! completed, later accesses below that bound need no check and no slow path.

const std = @import("std");
const root = @import("../root.zig");
const c = @import("c.zig");
const ir_mod = @import("ir.zig");
const emit_mod = @import("emit.zig");
const outline = @import("emit_outline.zig");

const Emitter = emit_mod.Emitter;
const Error = emit_mod.Error;
const Value = ir_mod.Value;

pub const LoadKind = enum { mload, calldataload };

fn helperPtr(e: *Emitter, offset: u16) Value {
    return e.ir.load(e.ir.ptr, e.ir.bytePtr(e.helpers, offset), 8, .table);
}

fn bswap(e: *Emitter, value: Value) Value {
    return e.ir.intrinsic("llvm.bswap", e.ir.i256, &.{value});
}

/// Calls the context helper at `offset` in `RuntimeHelpers` with the top
/// `pops` items in memory, and exits with its code when that is nonzero.
/// `check_null` ends the run with a fallback when the helper is missing.
pub fn ctxCall(e: *Emitter, offset: u16, arg: ?u32, pops: usize, pushes: usize, check_null: bool) Error!void {
    const ir = &e.ir;
    e.settleGas();
    try e.st.flushTop(pops);
    const callee = helperPtr(e, offset);
    if (check_null) {
        const missing = ir.icmp(.eq, c.LLVMBuildPtrToInt(ir.b, callee, ir.i64, ""), ir.int(ir.i64, 0));
        e.guard(missing, e.exitBlock(.fallback));
    }
    e.storeCtx(e.st.topPtr(), "stack_ptr");
    e.storeCtx(e.gas(), "gas_remaining");
    const code = if (arg) |value|
        ir.call(ir.fnType(ir.i32, &.{ ir.ptr, ir.i32 }), callee, &.{ e.ctx_arg, ir.int(ir.i32, value) })
    else
        ir.call(ir.fnType(ir.i32, &.{ir.ptr}), callee, &.{e.ctx_arg});
    e.setGas(e.loadCtx(ir.i64, "gas_remaining"));
    const failed = ir.icmp(.ne, code, ir.int(ir.i32, 0));
    e.guard(failed, e.helperFailed(code));
    try e.st.afterCall(pops, pushes);
}

/// The slow path of MLOAD, MSTORE and MSTORE8: one call of the out-of-line
/// function that tries within-capacity growth first and otherwise runs the
/// helper. It returns the gas left, or the complement of the exit code.
fn slowMemory(e: *Emitter, kind: outline.Kind, helper: u16, offset: Value, value: ?Value) void {
    const ir = &e.ir;
    if (e.unchecked) e.testGas();
    const lent = ir.int(ir.i64, e.seg_remaining);
    const callee = helperPtr(e, helper);
    const top = e.st.topPtr();
    const function = outline.get(e, kind);
    const ty = outline.typeOf(ir, kind);
    const result = if (value) |stored|
        ir.callCc(ty, function, &.{ e.ctx_arg, top, offset, stored, e.gas(), lent, callee }, .preserve_most)
    else
        ir.callCc(ty, function, &.{ e.ctx_arg, top, offset, e.gas(), lent, callee }, .preserve_most);
    const failed = ir.icmp(.slt, result, ir.int(ir.i64, 0));
    const code = c.LLVMBuildTrunc(ir.b, c.LLVMBuildNot(ir.b, result, ""), ir.i32, "");
    e.guard(failed, e.helperFailed(code));
    e.setGas(result);
}

const Range = struct { ok: Value, offset: Value };

/// `offset + size <= len`, with `offset` a 256-bit word and `len` 64 bits.
fn inRange(e: *Emitter, offset: Value, size: u64, len: Value) Range {
    const ir = &e.ir;
    const small = ir.icmp(.ult, offset, ir.word(1 << 32));
    const low = c.LLVMBuildTrunc(ir.b, offset, ir.i64, "");
    const end = c.LLVMBuildAdd(ir.b, low, ir.int(ir.i64, size), "");
    const fits = ir.icmp(.ule, end, len);
    return .{ .ok = c.LLVMBuildAnd(ir.b, small, fits, ""), .offset = low };
}

/// Calls `@grow_mem` (`preserve_mostcc`, inlined only on small contracts) for
/// within-capacity growth: on success updates gas and jumps to `fast`, else
/// falls through to `slow`.
fn tryInlineGrow(e: *Emitter, offset: Value, size: u64, fast: ir_mod.Block, slow: ir_mod.Block) Error!void {
    const ir = &e.ir;
    const grow_fn = outline.get(e, .grow_mem);
    const grown_gas = ir.callCc(
        outline.typeOf(ir, .grow_mem),
        grow_fn,
        &.{ e.ctx_arg, offset, ir.int(ir.i64, size), e.gas() },
        .preserve_most,
    );
    const grow_ok = ir.block("");
    try e.markCold(grow_ok);
    ir.condBr(ir.icmp(.sge, grown_gas, ir.int(ir.i64, 0)), grow_ok, slow, .likely);

    ir.at(grow_ok);
    e.setGas(grown_gas);
    ir.br(fast);
}

fn noteAccess(e: *Emitter, known: ?u64, size: u64) void {
    const offset = known orelse return;
    const end = (offset + size + 31) & ~@as(u64, 31);
    e.mem_bound = @max(e.mem_bound, end);
}

fn proven(e: *const Emitter, known: ?u64, size: u64) bool {
    const offset = known orelse return false;
    return offset + size <= e.mem_bound;
}

fn readWord(e: *Emitter, kind: LoadKind, offset: Value) Value {
    const ir = &e.ir;
    const base = if (kind == .mload) e.loadCtx(ir.ptr, "memory_ptr") else e.loadConstCtx(ir.ptr, "calldata_ptr");
    const region: ir_mod.Region = if (kind == .mload) .memory else .calldata;
    return bswap(e, ir.load(ir.i256, ir.bytePtrAt(base, offset), 1, region));
}

/// MLOAD and CALLDATALOAD.
pub fn loadWord(e: *Emitter, kind: LoadKind, helper: u16) Error!void {
    const ir = &e.ir;
    const offset = try e.st.get(0);
    const known = ir.knownU64(offset);
    if (kind == .mload and proven(e, known, 32)) {
        const low = c.LLVMBuildTrunc(ir.b, offset, ir.i64, "");
        return e.st.replaceTop(readWord(e, kind, low));
    }
    const len = if (kind == .mload) e.loadCtx(ir.i64, "memory_len") else e.loadConstCtx(ir.i64, "calldata_len");
    const range = inRange(e, offset, 32, len);
    const fast = ir.block("");
    const slow = ir.block("");
    const join = ir.block("");
    try e.markCold(slow);
    const inline_grow = kind == .mload and e.an.blocks.items.len <= outline.inline_grow_max_blocks;
    if (inline_grow) {
        const grow_check = ir.block("");
        try e.markCold(grow_check);
        ir.condBr(range.ok, fast, grow_check, .likely);
        ir.at(grow_check);
        try tryInlineGrow(e, offset, 32, fast, slow);
    } else {
        ir.condBr(range.ok, fast, slow, .likely);
    }

    ir.at(fast);
    const fast_value = readWord(e, kind, range.offset);
    const fast_end = ir.current();
    ir.br(join);

    ir.at(slow);
    if (kind == .mload) {
        slowMemory(e, .slow_load, helper, offset, null);
    } else {
        const callee = helperPtr(e, helper);
        const slow_fn = outline.get(e, .slow_calldata);
        _ = ir.callCc(
            outline.typeOf(ir, .slow_calldata),
            slow_fn,
            &.{ e.ctx_arg, e.st.topPtr(), offset, callee },
            .preserve_most,
        );
    }
    const slow_value = ir.load(ir.i256, e.st.slotPtr(e.st.len() - 1), 32, .stack);
    const slow_end = ir.current();
    ir.br(join);

    ir.at(join);
    const result = ir.phi(ir.i256);
    ir.incoming(result, fast_value, fast_end);
    ir.incoming(result, slow_value, slow_end);
    e.st.replaceTop(result);
    if (kind == .mload) noteAccess(e, known, 32);
}

fn writeValue(e: *Emitter, byte: bool, offset: Value, value: Value) void {
    const ir = &e.ir;
    const slot = ir.bytePtrAt(e.loadCtx(ir.ptr, "memory_ptr"), offset);
    if (byte) return ir.store(c.LLVMBuildTrunc(ir.b, value, ir.i8, ""), slot, 1, .memory);
    ir.store(bswap(e, value), slot, 1, .memory);
}

/// MSTORE and MSTORE8.
pub fn storeWord(e: *Emitter, byte: bool, helper: u16) Error!void {
    const ir = &e.ir;
    const size: u64 = if (byte) 1 else 32;
    const offset = try e.st.get(0);
    const value = try e.st.get(1);
    const known = ir.knownU64(offset);
    if (proven(e, known, size)) {
        writeValue(e, byte, c.LLVMBuildTrunc(ir.b, offset, ir.i64, ""), value);
        return e.st.drop(2);
    }
    const len = e.loadCtx(ir.i64, "memory_len");
    const range = inRange(e, offset, size, len);
    const fast = ir.block("");
    const slow = ir.block("");
    const join = ir.block("");
    try e.markCold(slow);
    if (e.an.blocks.items.len <= outline.inline_grow_max_blocks) {
        const grow_check = ir.block("");
        try e.markCold(grow_check);
        ir.condBr(range.ok, fast, grow_check, .likely);
        ir.at(grow_check);
        try tryInlineGrow(e, offset, size, fast, slow);
    } else {
        ir.condBr(range.ok, fast, slow, .likely);
    }

    ir.at(fast);
    writeValue(e, byte, range.offset, value);
    ir.br(join);

    ir.at(slow);
    slowMemory(e, if (byte) .slow_store8 else .slow_store, helper, offset, value);
    ir.br(join);

    ir.at(join);
    try e.st.drop(2);
    noteAccess(e, known, size);
}
