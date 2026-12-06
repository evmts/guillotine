//! Out-of-line helper functions of one Tier 3 module.
//!
//! The slow path of a memory access is the same cold sequence at hundreds of
//! sites. Each kind is one internal `noinline` function here, built on first
//! use, and a site is one call. Everything hot stays inline: in-bounds memory
//! access, division, shifts. (Measured on SnailTracer: calling a shared
//! function for variable shifts or wide division costs 15% of the run time
//! and saves no measurable compile time.)
//!
//! The memory slow paths return the gas left, or the bitwise complement of
//! the `ExitCode` that ends the run: gas is never negative, so one sign test
//! at the call site separates the two.

const std = @import("std");
const root = @import("../root.zig");
const c = @import("c.zig");
const ir_mod = @import("ir.zig");
const emit_mod = @import("emit.zig");

const Emitter = emit_mod.Emitter;
const Ir = ir_mod.Ir;
const Value = ir_mod.Value;

pub const Kind = enum {
    /// `i64 (ctx, top, offset, gas, lent, helper)`: MLOAD through grow or helper.
    slow_load,
    /// `i64 (ctx, top, offset, value, gas, lent, helper)`: MSTORE through grow or helper.
    slow_store,
    /// `i64 (ctx, top, offset, value, gas, lent, helper)`: MSTORE8 through grow or helper.
    slow_store8,
    /// `void (ctx, top, offset, helper)`: CALLDATALOAD through its helper.
    slow_calldata,
    /// `i64 (ctx, offset, size, gas)`: within-capacity memory growth. Returns
    /// updated gas (>= 0) on success, or -1 if the caller must run the C helper.
    grow_mem,
    /// `i256 (a, b)`: full 256x256 wrapping multiply for operands outside signed i64.
    slow_mul,
};

/// Maximum single-step expansion zeroed by the 32-byte word loop (4 KiB =
/// 128 words); larger expansions return -1 so `@slow_*` uses `@memset`.
const inline_grow_max_bytes: u64 = 4096;

/// Contracts with at most this many analysis blocks inline `@grow_mem` directly
/// at each MLOAD/MSTORE/MSTORE8 site so tight memory-growing loops keep zero
/// call overhead; larger contracts run `@grow_mem` inside the shared `@slow_*`
/// helper so per-site IR and object size stay compact.
pub const inline_grow_max_blocks: usize = 32;

/// The inline 256-bit operations `shiftLike` emits.
pub const ShiftKind = enum { shl, shr, sar, byte, signextend };

pub const count = @typeInfo(Kind).@"enum".field_names.len;

fn ctxField(ir: *const Ir, ctx: Value, comptime field: []const u8) Value {
    return ir.bytePtr(ctx, emit_mod.ctxOffset(field));
}

pub fn typeOf(ir: *const Ir, kind: Kind) c.TypeRef {
    const p = ir.ptr;
    const w = ir.i256;
    const g = ir.i64;
    return switch (kind) {
        .slow_load => ir.fnType(g, &.{ p, p, w, g, g, p }),
        .slow_store, .slow_store8 => ir.fnType(g, &.{ p, p, w, w, g, g, p }),
        .slow_calldata => ir.fnType(ir.void_ty, &.{ p, p, w, p }),
        .grow_mem => ir.fnType(g, &.{ p, w, g, g }),
        .slow_mul => ir.fnType(w, &.{ w, w }),
    };
}

/// The function for `kind`, built on first use.
pub fn get(e: *Emitter, kind: Kind) Value {
    const slot = &e.outlined[@backingInt(kind)];
    if (slot.*) |function| return function;
    const ir = &e.ir;
    const here = ir.current();
    // Ensure `@grow_mem` exists before building `@slow_load`/`@slow_store*`.
    const grow_fn = switch (kind) {
        .slow_load, .slow_store, .slow_store8 => get(e, .grow_mem),
        else => null,
    };
    const function = c.LLVMAddFunction(ir.module, @tagName(kind), typeOf(ir, kind));
    c.LLVMSetLinkage(function, .internal);
    c.LLVMAddAttributeAtIndex(function, c.attribute_function_index, ir.enumAttr("nounwind", 0));
    const keep_out_of_line = kind != .grow_mem or e.an.blocks.items.len > inline_grow_max_blocks;
    if (keep_out_of_line) {
        c.LLVMAddAttributeAtIndex(function, c.attribute_function_index, ir.enumAttr("noinline", 0));
    }
    switch (kind) {
        .slow_load, .slow_store, .slow_store8, .slow_calldata, .slow_mul => {
            c.LLVMSetFunctionCallConv(function, .preserve_most);
            c.LLVMAddAttributeAtIndex(function, c.attribute_function_index, ir.enumAttr("cold", 0));
        },
        .grow_mem => {
            c.LLVMSetFunctionCallConv(function, .preserve_most);
            if (!keep_out_of_line) {
                c.LLVMAddAttributeAtIndex(function, c.attribute_function_index, ir.enumAttr("alwaysinline", 0));
            }
        },
    }
    ir.at(c.LLVMAppendBasicBlockInContext(ir.ctx, function, "entry"));
    switch (kind) {
        .slow_load, .slow_store, .slow_store8 => buildSlowMemory(ir, function, kind, grow_fn.?),
        .slow_calldata => buildSlowCalldata(ir, function),
        .grow_mem => buildGrowMemory(ir, function),
        .slow_mul => _ = c.LLVMBuildRet(ir.b, c.LLVMBuildMul(ir.b, param(function, 0), param(function, 1), "")),
    }
    ir.at(here);
    slot.* = function;
    return function;
}

fn param(function: Value, index: c_uint) Value {
    return c.LLVMGetParam(function, index);
}

/// Attempts within-capacity growth via `@grow_mem` first (zero C calls); if
/// that returns `-1`, spills operands to their slots, restores the segment's
/// remaining static gas (`gas + lent`), invokes the C helper, and takes `lent`
/// back after it returns.
fn buildSlowMemory(ir: *const Ir, function: Value, kind: Kind, grow_fn: Value) void {
    const b = ir.b;
    const has_value = kind != .slow_load;
    const access_size: u64 = if (kind == .slow_store8) 1 else 32;
    const ctx = param(function, 0);
    const top = param(function, 1);
    const offset = param(function, 2);
    const next: c_uint = if (has_value) 4 else 3;
    const gas = param(function, next);
    const lent = param(function, next + 1);
    const helper = param(function, next + 2);

    const grown = ir.callCc(
        typeOf(ir, .grow_mem),
        grow_fn,
        &.{ ctx, offset, ir.int(ir.i64, access_size), gas },
        .preserve_most,
    );
    const fast_grow = c.LLVMAppendBasicBlockInContext(ir.ctx, function, "fast_grow");
    const c_slow = c.LLVMAppendBasicBlockInContext(ir.ctx, function, "c_slow");
    ir.condBr(ir.icmp(.sge, grown, ir.int(ir.i64, 0)), fast_grow, c_slow, .likely);

    ir.at(fast_grow);
    const mem_ptr = ir.load(ir.ptr, ctxField(ir, ctx, "memory_ptr"), 8, .context);
    const slot = ir.bytePtrAt(mem_ptr, c.LLVMBuildTrunc(b, offset, ir.i64, ""));
    switch (kind) {
        .slow_load => {
            const raw = ir.load(ir.i256, slot, 1, .memory);
            ir.store(ir.intrinsic("llvm.bswap", ir.i256, &.{raw}), top, 32, .stack);
        },
        .slow_store => ir.store(ir.intrinsic("llvm.bswap", ir.i256, &.{param(function, 3)}), slot, 1, .memory),
        .slow_store8 => ir.store(c.LLVMBuildTrunc(b, param(function, 3), ir.i8, ""), slot, 1, .memory),
        else => {},
    }
    _ = c.LLVMBuildRet(b, grown);

    ir.at(c_slow);
    ir.store(offset, top, 32, .stack);
    if (has_value) ir.store(param(function, 3), ir.bytePtr(top, 32), 32, .stack);
    ir.store(top, ctxField(ir, ctx, "stack_ptr"), 8, .context);
    ir.store(c.LLVMBuildAdd(b, gas, lent, ""), ctxField(ir, ctx, "gas_remaining"), 8, .context);
    const code = ir.call(ir.fnType(ir.i32, &.{ir.ptr}), helper, &.{ctx});
    const failed = c.LLVMAppendBasicBlockInContext(ir.ctx, function, "failed");
    const done = c.LLVMAppendBasicBlockInContext(ir.ctx, function, "done");
    ir.condBr(ir.icmp(.ne, code, ir.int(ir.i32, 0)), failed, done, .unlikely);

    ir.at(failed);
    _ = c.LLVMBuildRet(b, c.LLVMBuildNot(b, c.LLVMBuildZExt(b, code, ir.i64, ""), ""));

    ir.at(done);
    const left = c.LLVMBuildSub(b, ir.load(ir.i64, ctxField(ir, ctx, "gas_remaining"), 8, .context), lent, "");
    const out_of_gas = c.LLVMConstInt(ir.i64, ~@as(u64, @backingInt(root.ExitCode.out_of_gas)), 0);
    const short = ir.icmp(.slt, left, ir.int(ir.i64, 0));
    _ = c.LLVMBuildRet(b, c.LLVMBuildSelect(b, short, out_of_gas, left, ""));
}

fn buildSlowCalldata(ir: *const Ir, function: Value) void {
    const ctx = param(function, 0);
    const top = param(function, 1);
    ir.store(param(function, 2), top, 32, .stack);
    ir.store(top, ctxField(ir, ctx, "stack_ptr"), 8, .context);
    _ = ir.call(ir.fnType(ir.void_ty, &.{ir.ptr}), param(function, 3), &.{ctx});
    _ = c.LLVMBuildRetVoid(ir.b);
}

/// Within-capacity EVM memory growth: checks bounds, `memory_resize == null`,
/// exact quadratic gas (no overflow since `offset < 2^32` gives `nw < 2^28`),
/// updates `memory_cost` / `memory_len`, zeroes `[old_len, new_len)` in 32-byte
/// word steps with `!tbaa !memory`, and returns the new gas (`>= 0`). Returns
/// `-1` without mutating state when the caller must fall back to `@slow_*`.
fn buildGrowMemory(ir: *const Ir, function: Value) void {
    const b = ir.b;
    const ctx = param(function, 0);
    const offset = param(function, 1);
    const size = param(function, 2);
    const gas_now = param(function, 3);
    const small = ir.icmp(.ult, offset, ir.word(1 << 32));
    const low = c.LLVMBuildTrunc(b, offset, ir.i64, "");
    const end = c.LLVMBuildAdd(b, low, size, "");
    const nw = c.LLVMBuildLShr(b, c.LLVMBuildAdd(b, end, ir.int(ir.i64, 31), ""), ir.int(ir.i64, 5), "");
    const new_len = c.LLVMBuildShl(b, nw, ir.int(ir.i64, 5), "");
    const helpers = ir.load(ir.ptr, ctxField(ir, ctx, "helpers"), 8, .context);
    const resize = ir.load(ir.ptr, ir.bytePtr(helpers, @offsetOf(root.RuntimeHelpers, "memory_resize")), 8, .table);
    const no_hook = ir.icmp(.eq, c.LLVMBuildPtrToInt(b, resize, ir.i64, ""), ir.int(ir.i64, 0));
    const old_len = ir.load(ir.i64, ctxField(ir, ctx, "memory_len"), 8, .context);
    const cap = ir.load(ir.i64, ctxField(ir, ctx, "memory_cap"), 8, .context);
    const lim = ir.load(ir.i64, ctxField(ir, ctx, "memory_limit"), 8, .frame_const);
    const mem_ptr = ir.load(ir.ptr, ctxField(ir, ctx, "memory_ptr"), 8, .context);
    const quad = c.LLVMBuildLShr(b, c.LLVMBuildMul(b, nw, nw, ""), ir.int(ir.i64, 9), "");
    const new_cost = c.LLVMBuildAdd(b, c.LLVMBuildMul(b, nw, ir.int(ir.i64, 3), ""), quad, "");
    const old_cost = ir.load(ir.i64, ctxField(ir, ctx, "memory_cost"), 8, .context);
    const delta_gas = c.LLVMBuildSub(b, new_cost, old_cost, "");
    var ok = c.LLVMBuildAnd(b, small, no_hook, "");
    for ([_]Value{
        ir.icmp(.ule, new_len, cap),
        ir.icmp(.ule, new_len, lim),
        ir.icmp(.ugt, new_len, old_len),
        ir.icmp(.ule, c.LLVMBuildSub(b, new_len, old_len, ""), ir.int(ir.i64, inline_grow_max_bytes)),
        ir.icmp(.ne, c.LLVMBuildPtrToInt(b, mem_ptr, ir.i64, ""), ir.int(ir.i64, 0)),
        ir.icmp(.uge, new_cost, old_cost),
        ir.icmp(.sge, gas_now, delta_gas),
    }) |cond| ok = c.LLVMBuildAnd(b, ok, cond, "");
    const grow = c.LLVMAppendBasicBlockInContext(ir.ctx, function, "grow");
    const zero_loop = c.LLVMAppendBasicBlockInContext(ir.ctx, function, "zero");
    const done = c.LLVMAppendBasicBlockInContext(ir.ctx, function, "done");
    const bail = c.LLVMAppendBasicBlockInContext(ir.ctx, function, "bail");
    ir.condBr(ok, grow, bail, .likely);

    ir.at(grow);
    ir.store(new_cost, ctxField(ir, ctx, "memory_cost"), 8, .context);
    ir.store(new_len, ctxField(ir, ctx, "memory_len"), 8, .context);
    ir.br(zero_loop);

    ir.at(zero_loop);
    const cur = ir.phi(ir.i64);
    ir.incoming(cur, old_len, grow);
    ir.store(ir.word(0), ir.bytePtrAt(mem_ptr, cur), 1, .memory);
    const next = c.LLVMBuildAdd(b, cur, ir.int(ir.i64, 32), "");
    ir.incoming(cur, next, zero_loop);
    ir.condBr(ir.icmp(.ult, next, new_len), zero_loop, done, .likely);

    ir.at(done);
    _ = c.LLVMBuildRet(b, c.LLVMBuildSub(b, gas_now, delta_gas, ""));

    ir.at(bail);
    _ = c.LLVMBuildRet(b, c.LLVMConstAllOnes(ir.i64));
}

/// SHL, SHR, SAR: a shift of 256 or more gives 0, or the sign for SAR.
pub fn shiftValue(ir: *const Ir, kind: ShiftKind, value: Value, amount: Value) Value {
    const b = ir.b;
    const small = ir.icmp(.ult, amount, ir.word(256));
    if (kind == .sar) {
        const clamped = c.LLVMBuildSelect(b, small, amount, ir.word(255), "");
        return c.LLVMBuildAShr(b, value, clamped, "");
    }
    const safe = c.LLVMBuildSelect(b, small, amount, ir.word(0), "");
    const shifted = if (kind == .shl) c.LLVMBuildShl(b, value, safe, "") else c.LLVMBuildLShr(b, value, safe, "");
    return c.LLVMBuildSelect(b, small, shifted, ir.word(0), "");
}

/// BYTE: byte `index` of `value` counted from the most significant end.
pub fn byteValue(ir: *const Ir, value: Value, index: Value) Value {
    const b = ir.b;
    const small = ir.icmp(.ult, index, ir.word(32));
    const safe = c.LLVMBuildSelect(b, small, index, ir.word(0), "");
    const bits = c.LLVMBuildSub(b, ir.word(248), c.LLVMBuildShl(b, safe, ir.word(3), ""), "");
    const byte = c.LLVMBuildAnd(b, c.LLVMBuildLShr(b, value, bits, ""), ir.word(0xFF), "");
    return c.LLVMBuildSelect(b, small, byte, ir.word(0), "");
}

/// SIGNEXTEND: extends from byte `index`; an index of 31 or more is the identity.
pub fn signExtendValue(ir: *const Ir, value: Value, index: Value) Value {
    const b = ir.b;
    const small = ir.icmp(.ult, index, ir.word(31));
    const safe = c.LLVMBuildSelect(b, small, index, ir.word(31), "");
    const bits = c.LLVMBuildSub(b, ir.word(248), c.LLVMBuildShl(b, safe, ir.word(3), ""), "");
    return c.LLVMBuildAShr(b, c.LLVMBuildShl(b, value, bits, ""), bits, "");
}

/// `value op operand`, inline.
pub fn shiftLike(e: *Emitter, kind: ShiftKind, value: Value, operand: Value) Value {
    const ir = &e.ir;
    return switch (kind) {
        .shl, .shr, .sar => shiftValue(ir, kind, value, operand),
        .byte => byteValue(ir, value, operand),
        else => signExtendValue(ir, value, operand),
    };
}
