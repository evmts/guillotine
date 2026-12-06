//! A thin layer over the LLVM C builder for the Tier 3 emitter: the types and
//! metadata one compiled function uses, and helpers that attach alignment,
//! TBAA tags and branch weights where they are created.
//!
//! TBAA: the EVM stack, EVM memory, calldata, the `JitContext` and the
//! helpers table are separate allocations. One scalar TBAA type per region
//! tells LLVM that a store to one never changes a load from another, so a
//! memory write does not force a reload of stack slots or context fields.

const std = @import("std");
const c = @import("c.zig");

pub const Value = c.ValueRef;
pub const Block = c.BasicBlockRef;

pub const Region = enum { stack, memory, calldata, context, frame_const, table };
pub const Hint = enum { none, likely, unlikely };

pub const Ir = struct {
    ctx: c.ContextRef,
    module: c.ModuleRef,
    b: c.BuilderRef,
    func: Value,

    i1: c.TypeRef,
    i8: c.TypeRef,
    i16: c.TypeRef,
    i32: c.TypeRef,
    i64: c.TypeRef,
    i256: c.TypeRef,
    ptr: c.TypeRef,
    void_ty: c.TypeRef,

    kind_tbaa: c_uint,
    kind_prof: c_uint,
    kind_invariant: c_uint,
    tags: [@typeInfo(Region).@"enum".field_names.len]Value,
    weights_likely: Value,
    weights_unlikely: Value,
    empty_node: Value,

    pub fn init(ctx: c.ContextRef, module: c.ModuleRef, b: c.BuilderRef, func: Value) Ir {
        var self: Ir = undefined;
        self.ctx = ctx;
        self.module = module;
        self.b = b;
        self.func = func;
        self.i1 = c.LLVMIntTypeInContext(ctx, 1);
        self.i8 = c.LLVMIntTypeInContext(ctx, 8);
        self.i16 = c.LLVMIntTypeInContext(ctx, 16);
        self.i32 = c.LLVMIntTypeInContext(ctx, 32);
        self.i64 = c.LLVMIntTypeInContext(ctx, 64);
        self.i256 = c.LLVMIntTypeInContext(ctx, 256);
        self.ptr = c.LLVMPointerTypeInContext(ctx, 0);
        self.void_ty = c.LLVMVoidTypeInContext(ctx);
        self.kind_tbaa = kindId(ctx, "tbaa");
        self.kind_prof = kindId(ctx, "prof");
        self.kind_invariant = kindId(ctx, "invariant.load");
        const root = node(ctx, &.{mdString(ctx, "guillotine jit tbaa")});
        const zero = c.LLVMValueAsMetadata(c.LLVMConstInt(self.i64, 0, 0));
        inline for (@typeInfo(Region).@"enum".field_names, 0..) |name, index| {
            const ty = node(ctx, &.{ mdString(ctx, name), root, zero });
            self.tags[index] = c.LLVMMetadataAsValue(ctx, node(ctx, &.{ ty, ty, zero }));
        }
        self.weights_likely = self.weights(1 << 20, 1);
        self.weights_unlikely = self.weights(1, 1 << 20);
        self.empty_node = c.LLVMMetadataAsValue(ctx, c.LLVMMDNodeInContext2(ctx, null, 0));
        return self;
    }

    fn kindId(ctx: c.ContextRef, name: []const u8) c_uint {
        return c.LLVMGetMDKindIDInContext(ctx, name.ptr, @intCast(name.len));
    }

    fn mdString(ctx: c.ContextRef, text: []const u8) c.MetadataRef {
        return c.LLVMMDStringInContext2(ctx, text.ptr, text.len);
    }

    fn node(ctx: c.ContextRef, items: []const c.MetadataRef) c.MetadataRef {
        return c.LLVMMDNodeInContext2(ctx, items.ptr, items.len);
    }

    fn weights(self: *const Ir, taken: u32, other: u32) Value {
        const items = [_]c.MetadataRef{
            mdString(self.ctx, "branch_weights"),
            c.LLVMValueAsMetadata(c.LLVMConstInt(self.i32, taken, 0)),
            c.LLVMValueAsMetadata(c.LLVMConstInt(self.i32, other, 0)),
        };
        return c.LLVMMetadataAsValue(self.ctx, node(self.ctx, &items));
    }

    pub fn block(self: *const Ir, name: [*:0]const u8) Block {
        return c.LLVMAppendBasicBlockInContext(self.ctx, self.func, name);
    }

    pub fn at(self: *const Ir, target: Block) void {
        c.LLVMPositionBuilderAtEnd(self.b, target);
    }

    pub fn current(self: *const Ir) Block {
        return c.LLVMGetInsertBlock(self.b);
    }

    pub fn int(self: *const Ir, ty: c.TypeRef, value: u64) Value {
        _ = self;
        return c.LLVMConstInt(ty, value, 0);
    }

    pub fn word(self: *const Ir, value: u256) Value {
        const limbs: [4]u64 = .{
            @truncate(value),
            @truncate(value >> 64),
            @truncate(value >> 128),
            @truncate(value >> 192),
        };
        return c.LLVMConstIntOfArbitraryPrecision(self.i256, 4, &limbs);
    }

    /// The value of `value` when it is a constant below 2^62, else null.
    pub fn knownU64(self: *const Ir, value: Value) ?u64 {
        if (c.LLVMIsAConstantInt(value) == null) return null;
        const small = c.LLVMBuildICmp(self.b, .ult, value, self.word(1 << 62), "");
        if (c.LLVMIsAConstantInt(small) == null) return null;
        if (c.LLVMConstIntGetZExtValue(small) == 0) return null;
        const low = c.LLVMBuildTrunc(self.b, value, self.i64, "");
        if (c.LLVMIsAConstantInt(low) == null) return null;
        return c.LLVMConstIntGetZExtValue(low);
    }

    /// `base + offset` bytes.
    pub fn bytePtr(self: *const Ir, base: Value, offset: i64) Value {
        if (offset == 0) return base;
        const index = [_]Value{c.LLVMConstInt(self.i64, @bitCast(offset), 1)};
        return c.LLVMBuildGEP2(self.b, self.i8, base, &index, 1, "");
    }

    pub fn bytePtrAt(self: *const Ir, base: Value, offset: Value) Value {
        const index = [_]Value{offset};
        return c.LLVMBuildGEP2(self.b, self.i8, base, &index, 1, "");
    }

    pub fn load(self: *const Ir, ty: c.TypeRef, pointer: Value, alignment: u32, region: Region) Value {
        const value = c.LLVMBuildLoad2(self.b, ty, pointer, "");
        c.LLVMSetAlignment(value, alignment);
        c.LLVMSetMetadata(value, self.kind_tbaa, self.tags[@backingInt(region)]);
        if (region == .table or region == .frame_const) {
            c.LLVMSetMetadata(value, self.kind_invariant, self.empty_node);
        }
        return value;
    }

    pub fn store(self: *const Ir, value: Value, pointer: Value, alignment: u32, region: Region) void {
        const inst = c.LLVMBuildStore(self.b, value, pointer);
        c.LLVMSetAlignment(inst, alignment);
        c.LLVMSetMetadata(inst, self.kind_tbaa, self.tags[@backingInt(region)]);
    }

    pub fn br(self: *const Ir, target: Block) void {
        _ = c.LLVMBuildBr(self.b, target);
    }

    pub fn condBr(self: *const Ir, cond: Value, then: Block, otherwise: Block, hint: Hint) void {
        const inst = c.LLVMBuildCondBr(self.b, cond, then, otherwise);
        switch (hint) {
            .none => {},
            .likely => c.LLVMSetMetadata(inst, self.kind_prof, self.weights_likely),
            .unlikely => c.LLVMSetMetadata(inst, self.kind_prof, self.weights_unlikely),
        }
    }

    pub fn icmp(self: *const Ir, op: c.IntPredicate, lhs: Value, rhs: Value) Value {
        return c.LLVMBuildICmp(self.b, op, lhs, rhs, "");
    }

    /// An i1 as a 0/1 EVM word.
    pub fn boolWord(self: *const Ir, flag: Value) Value {
        return c.LLVMBuildZExt(self.b, flag, self.i256, "");
    }

    pub fn phi(self: *const Ir, ty: c.TypeRef) Value {
        return c.LLVMBuildPhi(self.b, ty, "");
    }

    pub fn incoming(self: *const Ir, phi_value: Value, value: Value, from: Block) void {
        _ = self;
        const values = [_]Value{value};
        const blocks = [_]Block{from};
        c.LLVMAddIncoming(phi_value, &values, &blocks, 1);
    }

    pub fn call(self: *const Ir, fn_ty: c.TypeRef, callee: Value, args: []const Value) Value {
        return c.LLVMBuildCall2(self.b, fn_ty, callee, args.ptr, @intCast(args.len), "");
    }

    pub fn callCc(self: *const Ir, fn_ty: c.TypeRef, callee: Value, args: []const Value, cc: c.CallConv) Value {
        const inst = self.call(fn_ty, callee, args);
        c.LLVMSetInstructionCallConv(inst, cc);
        return inst;
    }

    pub fn moveBlockToEnd(self: *const Ir, target: Block) void {
        const last = c.LLVMGetLastBasicBlock(self.func);
        if (last != target) c.LLVMMoveBasicBlockAfter(target, last);
    }

    pub fn fnType(self: *const Ir, ret: c.TypeRef, params: []const c.TypeRef) c.TypeRef {
        _ = self;
        return c.LLVMFunctionType(ret, params.ptr, @intCast(params.len), 0);
    }

    /// Calls the overloaded intrinsic `name` at type `ty`.
    pub fn intrinsic(self: *const Ir, name: []const u8, ty: c.TypeRef, args: []const Value) Value {
        const id = c.LLVMLookupIntrinsicID(name.ptr, name.len);
        const overloads = [_]c.TypeRef{ty};
        const decl = c.LLVMGetIntrinsicDeclaration(self.module, id, &overloads, 1);
        var params: [4]c.TypeRef = undefined;
        params[0] = ty;
        for (args[1..], 1..) |_, index| params[index] = self.i1;
        const fn_ty = self.fnType(ty, params[0..args.len]);
        return self.call(fn_ty, decl, args);
    }

    pub fn enumAttr(self: *const Ir, name: []const u8, value: u64) c.AttributeRef {
        const kind = c.LLVMGetEnumAttributeKindForName(name.ptr, name.len);
        return c.LLVMCreateEnumAttribute(self.ctx, kind, value);
    }

    pub fn stringAttr(self: *const Ir, key: []const u8, value: []const u8) c.AttributeRef {
        return c.LLVMCreateStringAttribute(self.ctx, key.ptr, @intCast(key.len), value.ptr, @intCast(value.len));
    }
};
