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
    /// `i64 (ctx, top, offset, gas, lent, helper)`: MLOAD through its helper.
    slow_load,
    /// `i64 (ctx, top, offset, value, gas, lent, helper)`: MSTORE and MSTORE8.
    slow_store,
    /// `void (ctx, top, offset, helper)`: CALLDATALOAD through its helper.
    slow_calldata,
};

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
        .slow_store => ir.fnType(g, &.{ p, p, w, w, g, g, p }),
        .slow_calldata => ir.fnType(ir.void_ty, &.{ p, p, w, p }),
    };
}

/// The function for `kind`, built on first use.
pub fn get(e: *Emitter, kind: Kind) Value {
    const slot = &e.outlined[@backingInt(kind)];
    if (slot.*) |function| return function;
    const ir = &e.ir;
    const here = ir.current();
    const function = c.LLVMAddFunction(ir.module, @tagName(kind), typeOf(ir, kind));
    c.LLVMSetLinkage(function, .internal);
    for ([_][]const u8{ "noinline", "nounwind" }) |attr| {
        c.LLVMAddAttributeAtIndex(function, c.attribute_function_index, ir.enumAttr(attr, 0));
    }
    switch (kind) {
        .slow_load, .slow_store, .slow_calldata => {
            c.LLVMAddAttributeAtIndex(function, c.attribute_function_index, ir.enumAttr("cold", 0));
        },
    }
    ir.at(c.LLVMAppendBasicBlockInContext(ir.ctx, function, "entry"));
    switch (kind) {
        .slow_load, .slow_store => buildSlowMemory(ir, function, kind == .slow_store),
        .slow_calldata => buildSlowCalldata(ir, function),
    }
    ir.at(here);
    slot.* = function;
    return function;
}

fn param(function: Value, index: c_uint) Value {
    return c.LLVMGetParam(function, index);
}

/// Operands to their slots, the helper sees the gas the opcode starts with
/// (`gas + lent`), and the static gas charged ahead is taken back after it.
fn buildSlowMemory(ir: *const Ir, function: Value, has_value: bool) void {
    const b = ir.b;
    const ctx = param(function, 0);
    const top = param(function, 1);
    ir.store(param(function, 2), top, 32, .stack);
    var next: c_uint = 3;
    if (has_value) {
        ir.store(param(function, 3), ir.bytePtr(top, 32), 32, .stack);
        next = 4;
    }
    const gas = param(function, next);
    const lent = param(function, next + 1);
    const helper = param(function, next + 2);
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
