//! Inline fast paths with out-of-line slow paths: MLOAD, MSTORE, MSTORE8,
//! MCOPY, CALLDATALOAD, DIV and MOD.
//!
//! The fast path keeps every virtual-stack register live. It checks its
//! precondition and branches to a slow path placed after the last block:
//!
//! - MLOAD, MSTORE: the offset fits 64 bits and `offset + 32 <= memory_len`.
//!   The word moves between registers and `memory_ptr + offset` with a byte
//!   swap. No gas is due: the memory is already paid for.
//! - MSTORE8: `offset < memory_len`.
//! - MCOPY: a constant size of one to four words with both ranges inside
//!   active memory; the per-word copy gas is charged inline.
//! - CALLDATALOAD: `offset + 32 <= calldata_len`.
//! - DIV, MOD: both operands fit 64 bits; one `udiv`.
//! - SDIV, SMOD: both operands are sign-extended 64-bit values and the
//!   dividend is not INT64_MIN; one `sdiv`.
//!
//! The slow path is the runtime helper. It writes the operands to the stack
//! slots they would occupy and calls one of three shared routines, which
//! parks x0-x13 in the native frame, calls the helper on those slots and
//! restores (the helper itself preserves x26-x28). The slow path then reads the result into the registers the fast
//! path would have filled and rejoins. The virtual stack is the same on both
//! paths, and a slow path costs a handful of instructions per site.

const std = @import("std");
const root = @import("root.zig");
const a64 = @import("arm64_emitter.zig");
const analysis = @import("analysis.zig");
const lower = @import("lower.zig");
const vstack = @import("vstack.zig");
const codegen = @import("codegen.zig");
const ops = @import("ops.zig");
const arm64_fast = @import("arm64_fast.zig");

const Codegen = codegen.Codegen;
const Error = codegen.Error;
const Label = codegen.Label;
const VVal = vstack.VVal;
const Limbs = vstack.Limbs;
const Reg = vstack.Reg;
const zr = vstack.zr;
const T = vstack.T;
const R = vstack.R;
const ctxOffset = lower.ctxOffset;

pub const Operand = union(enum) {
    limbs: Limbs,
    constant: u256,
};

pub const SlowKind = enum { mload, calldataload, mstore, mstore8, mcopy, binary, keccak };

pub const PostShift = struct {
    signed: bool,
    amount: u6,
};

pub const Slow = struct {
    kind: SlowKind,
    /// Byte offset of the helper in `RuntimeHelpers`.
    helper: u32,
    entry: Label,
    done: Label,
    /// Operands, top of stack first.
    count: u8,
    operands: [3]Operand,
    /// Registers that receive the result, when the operation has one.
    dest: Limbs,
    /// Offset from `R.sp` of the slot the top operand occupies.
    top_home: i32,
    /// Optional label in the fast path right before the word store (`MSTORE`),
    /// so inline within-capacity growth can rejoin without parking registers.
    rejoin_store: ?Label = null,
    /// Prepaid gas for instructions after this op in the same gas segment;
    /// restored before calling a `.ctx` helper and re-charged afterwards.
    rem_gas: u64 = 0,
    /// Optional high-limb shift fused with `MLOAD` / `CALLDATALOAD` (`SHR`/`SAR` >= 192).
    post_shift: ?PostShift = null,
    /// Optional low-64 mask fused with `MLOAD` / `CALLDATALOAD` (`AND (1..u64::MAX)`).
    post_mask: ?u64 = null,
};

/// Constant offsets up to this are bounds-checked at compile time against
/// the 32-bit immediates the fast path uses; larger ones go through registers.
const max_const_offset = std.math.maxInt(u32);

pub fn helperOffset(comptime name: []const u8) u32 {
    return @offsetOf(root.RuntimeHelpers, name);
}

/// A register holding the OR of `regs`, or `zr` when all are `zr`. Clobbers
/// `T.a` (and `T.b` for 4-way tree reduction) when more than one is not.
pub fn orLimbs(cg: *Codegen, regs: []const Reg) Error!Reg {
    if (regs.len == 4 and regs[0] != zr and regs[1] != zr and regs[2] != zr and regs[3] != zr) {
        try cg.e.orr(T.a, regs[0], regs[1]);
        try cg.e.orr(T.b, regs[2], regs[3]);
        try cg.e.orr(T.a, T.a, T.b);
        return T.a;
    }
    var acc: Reg = zr;
    for (regs) |reg| {
        if (reg == zr) continue;
        if (acc == zr) {
            acc = reg;
            continue;
        }
        try cg.e.orr(T.a, acc, reg);
        acc = T.a;
    }
    return acc;
}

fn operandOf(cg: *Codegen, val: VVal) Error!Operand {
    return switch (val) {
        .const_u256 => |value| .{ .constant = value },
        else => .{ .limbs = try cg.vs.toRegs(val) },
    };
}

/// A memory or calldata offset: a small constant stays a constant.
pub fn offsetOf(cg: *Codegen, val: VVal) Error!Operand {
    if (val == .const_u256 and val.const_u256 <= max_const_offset) return .{ .constant = val.const_u256 };
    return .{ .limbs = try cg.vs.toRegs(val) };
}

pub fn releaseOperand(cg: *Codegen, operand: Operand) void {
    switch (operand) {
        .limbs => |limbs| cg.vs.release(limbs),
        .constant => {},
    }
}

comptime {
    if (ctxOffset("memory_len") != ctxOffset("memory_ptr") + 8) @compileError("memory_ptr/memory_len must be adjacent");
    if (ctxOffset("calldata_len") != ctxOffset("calldata_ptr") + 8) @compileError("calldata_ptr/calldata_len must be adjacent");
}

/// Single-branch `ccmp` check that `limbs + width <= T.a` (with `1 <= width <= 4095`).
/// Clobbers `T.a` when `width > 1`; preserves `T.b` so `ldp(T.b, T.a, ...)` stays live.
fn emitLimbBoundsBranch(cg: *Codegen, limbs: [4]Reg, width: u32, slow: Label) Error!void {
    const e = &cg.e;
    // Collect distinct non-zero upper limbs to verify `limbs[1..3] == 0`.
    var highs: [3]Reg = undefined;
    var n_high: usize = 0;
    for ([3]Reg{ limbs[1], limbs[2], limbs[3] }) |r| {
        if (r == zr) continue;
        var dup = false;
        for (highs[0..n_high]) |prev| {
            if (prev == r) {
                dup = true;
                break;
            }
        }
        if (!dup) {
            highs[n_high] = r;
            n_high += 1;
        }
    }
    if (width == 1) {
        try e.cmp(limbs[0], T.a);
        if (n_high == 0) return cg.bcond(.hs, slow);
        try e.ccmp(highs[0], zr, 0b0000, .lo);
        for (highs[1..n_high]) |r| try e.ccmp(r, zr, 0b0000, .eq);
        return cg.bcond(.ne, slow);
    }
    // offset <= length - width, checking both `length >= width` (.hs) and
    // `limbs[0] <= length - width` (.ls) via one `ccmp` (nzcv = 0b0010 sets
    // C=1, Z=0 so .hi is true / .ls is false whenever `length < width`).
    try e.subsImm(T.a, T.a, width);
    try e.ccmp(limbs[0], T.a, 0b0010, .hs);
    if (n_high == 0) return cg.bcond(.hi, slow);
    try e.ccmp(highs[0], zr, 0b0000, .ls);
    for (highs[1..n_high]) |r| try e.ccmp(r, zr, 0b0000, .eq);
    try cg.bcond(.ne, slow);
}

/// Branches to `slow` unless `offset + width <= length`, where the length is
/// the context field at `len_field` and `width` is between 1 and 4095.
fn boundsCheck(cg: *Codegen, offset: Operand, width: u32, len_field: u32, slow: Label) Error!void {
    const e = &cg.e;
    switch (offset) {
        .constant => |value| {
            try e.ldr(T.a, R.ctx, len_field);
            try cg.cmpConst(T.a, @as(u64, @intCast(value)) + width);
            try cg.bcond(.lo, slow);
        },
        .limbs => |limbs| {
            try e.ldr(T.a, R.ctx, len_field);
            try emitLimbBoundsBranch(cg, limbs, width, slow);
        },
    }
}

/// Like `boundsCheck`, and simultaneously loads `ptr_field` into `T.b` via one `ldp`
/// when `cmpConst` won't clobber `T.b`. Returns true when `T.b` already holds `ptr`.
pub fn boundsCheckWithPtr(cg: *Codegen, offset: Operand, width: u32, ptr_field: u32, slow: Label) Error!bool {
    const e = &cg.e;
    switch (offset) {
        .constant => |value| {
            const end = @as(u64, @intCast(value)) + width;
            if (end < 4096) {
                try e.ldp(T.b, T.a, R.ctx, @intCast(ptr_field), .offset);
                try e.cmpImm(T.a, @intCast(end));
                try cg.bcond(.lo, slow);
                return true;
            }
            try e.ldr(T.a, R.ctx, ptr_field + 8);
            try cg.cmpConst(T.a, end);
            try cg.bcond(.lo, slow);
            return false;
        },
        .limbs => |limbs| {
            try e.ldp(T.b, T.a, R.ctx, @intCast(ptr_field), .offset);
            try emitLimbBoundsBranch(cg, limbs, width, slow);
            return true;
        },
    }
}

/// `T.b` = the context pointer at `ptr_field` (already in `T.b` if `ptr_loaded`) plus `offset`.
pub fn addressWithLoaded(cg: *Codegen, offset: Operand, ptr_field: u32, ptr_loaded: bool) Error!void {
    const e = &cg.e;
    if (!ptr_loaded) try e.ldr(T.b, R.ctx, ptr_field);
    switch (offset) {
        .constant => |value| {
            const delta: u64 = @intCast(value);
            if (delta < 1 << 24) return cg.vs.addOffset(T.b, T.b, @intCast(delta));
            try e.movImm64(T.a, delta);
            try e.add(T.b, T.b, T.a);
        },
        .limbs => |limbs| try e.add(T.b, T.b, limbs[0]),
    }
}

/// `T.b` = the context pointer at `ptr_field` plus `offset`.
fn address(cg: *Codegen, offset: Operand, ptr_field: u32) Error!void {
    return addressWithLoaded(cg, offset, ptr_field, false);
}

/// Returns the displacement folded directly into `ldp`/`stp` (0 when `address()`
/// must add the full offset to `T.b`), and loads `T.b` accordingly.
fn addressForPair(cg: *Codegen, offset: Operand, ptr_field: u32, ptr_loaded: bool) Error!i32 {
    const e = &cg.e;
    if (offset == .constant) {
        const delta: u64 = @intCast(offset.constant);
        if (delta <= 488 and (delta & 7) == 0) {
            if (!ptr_loaded) try e.ldr(T.b, R.ctx, ptr_field);
            return @intCast(delta);
        }
    }
    try addressWithLoaded(cg, offset, ptr_field, ptr_loaded);
    return 0;
}

/// MLOAD and CALLDATALOAD.
pub fn load(cg: *Codegen, kind: SlowKind) Error!void {
    const vs = &cg.vs;
    const e = &cg.e;
    const memory = kind == .mload;
    const ptr_field = if (memory) ctxOffset("memory_ptr") else ctxOffset("calldata_ptr");
    const offset = try offsetOf(cg, try cg.popVal());
    const dest = try vs.alloc4();
    const checked = memory and offset == .constant and @as(u64, @intCast(offset.constant)) + 32 <= cg.known_mem_bound;
    const slow: ?Label = if (checked) null else try cg.newLabel();
    const done: ?Label = if (checked) null else try cg.newLabel();
    const do_load: ?Label = if (!checked and memory) try cg.newLabel() else null;
    const ptr_loaded = if (slow) |s| blk: {
        if (do_load == null) {
            break :blk try boundsCheckWithPtr(cg, offset, 32, ptr_field, s);
        }
        try boundsCheck(cg, offset, 32, ctxOffset("memory_len"), s);
        break :blk false;
    } else false;
    if (do_load) |lbl| cg.bind(lbl);
    const disp = try addressForPair(cg, offset, ptr_field, ptr_loaded);
    // Big-endian word: the first eight bytes are the most significant limb.
    try e.ldp(dest[3], dest[2], T.b, disp, .offset);
    try e.ldp(dest[1], dest[0], T.b, disp + 16, .offset);
    for (dest) |reg| try e.rev(reg, reg);
    releaseOperand(cg, offset);
    if (slow) |s| {
        try cg.slows.append(cg.allocator, .{
            .kind = kind,
            .helper = if (memory) helperOffset("mload") else helperOffset("calldataload"),
            .entry = s,
            .done = done.?,
            .rejoin_store = do_load,
            .count = 1,
            .operands = .{ offset, .{ .constant = 0 }, .{ .constant = 0 } },
            .dest = dest,
            .top_home = vs.home(vs.len()),
            .rem_gas = if (memory) cg.seg_remaining_gas else 0,
        });
        cg.bind(done.?);
        if (memory and offset == .constant) {
            const end32 = (@as(u64, @intCast(offset.constant)) + 32 + 31) & ~@as(u64, 31);
            cg.known_mem_bound = @max(cg.known_mem_bound, end32);
        }
    }
    try vs.pushLimbs(dest);
}

/// Fused `MLOAD; PUSH (192..255); SHR/SAR` or `CALLDATALOAD; PUSH (192..255); SHR/SAR`.
/// Loads only the top 4 or 8 bytes on the fast path while preserving full `off + 32`
/// memory-expansion bounds for `MLOAD` and zero-padded short-calldata semantics via
/// the slow path for `CALLDATALOAD`.
pub fn loadProjected(cg: *Codegen, kind: SlowKind, signed: bool, amount: u6) Error!void {
    const vs = &cg.vs;
    const e = &cg.e;
    const memory = kind == .mload;
    const narrow32 = !memory and !signed and amount >= 32;
    const check_width: u32 = if (memory) 32 else if (narrow32) 4 else 8;
    const ptr_field = if (memory) ctxOffset("memory_ptr") else ctxOffset("calldata_ptr");
    const offset = try offsetOf(cg, try cg.popVal());
    const r0 = try vs.alloc();
    errdefer vs.releaseReg(r0);
    const r1: Reg = if (signed) try vs.alloc() else zr;
    errdefer if (signed) vs.releaseReg(r1);
    const dest: Limbs = if (signed) .{ r0, r1, zr, zr } else .{ r0, zr, zr, zr };
    const checked = memory and offset == .constant and @as(u64, @intCast(offset.constant)) + 32 <= cg.known_mem_bound;
    const slow: ?Label = if (checked) null else try cg.newLabel();
    const done: ?Label = if (checked) null else try cg.newLabel();
    const ptr_loaded = if (slow) |s| try boundsCheckWithPtr(cg, offset, check_width, ptr_field, s) else false;
    try addressWithLoaded(cg, offset, ptr_field, ptr_loaded);
    if (narrow32) {
        try e.ldrW(r0, T.b, 0);
        try e.revW(r0, r0);
        const rem: u6 = amount - 32;
        if (rem != 0) try e.lsrImm(r0, r0, rem);
    } else {
        try e.ldr(r0, T.b, 0);
        try e.rev(r0, r0);
        if (signed) {
            if (amount != 0) try e.asrImm(r0, r0, amount);
            try e.asrImm(r1, r0, 63);
        } else if (amount != 0) {
            try e.lsrImm(r0, r0, amount);
        }
    }
    releaseOperand(cg, offset);
    if (slow) |s| {
        try cg.slows.append(cg.allocator, .{
            .kind = kind,
            .helper = if (memory) helperOffset("mload") else helperOffset("calldataload"),
            .entry = s,
            .done = done.?,
            .count = 1,
            .operands = .{ offset, .{ .constant = 0 }, .{ .constant = 0 } },
            .dest = dest,
            .top_home = vs.home(vs.len()),
            .rem_gas = if (memory) cg.seg_remaining_gas else 0,
            .post_shift = .{ .signed = signed, .amount = amount },
        });
        cg.bind(done.?);
        if (memory and offset == .constant) {
            const end32 = (@as(u64, @intCast(offset.constant)) + 32 + 31) & ~@as(u64, 31);
            cg.known_mem_bound = @max(cg.known_mem_bound, end32);
        }
    }
    if (signed) {
        try vs.pushLimbs(.{ r0, r1, vs.retain(r1), vs.retain(r1) });
    } else {
        try vs.push(.{ .reg64 = r0 });
        if (amount == 63) vs.markTopBit();
    }
}

/// Fused `MLOAD/CALLDATALOAD; PUSH (1..u64::MAX); AND`: loads only the bottom
/// 8 bytes (`off + 24`) on the fast path while keeping full 32-byte bounds checks.
pub fn loadMasked(cg: *Codegen, kind: SlowKind, mask: u64) Error!void {
    const vs = &cg.vs;
    const e = &cg.e;
    const memory = kind == .mload;
    const ptr_field = if (memory) ctxOffset("memory_ptr") else ctxOffset("calldata_ptr");
    const offset = try offsetOf(cg, try cg.popVal());
    const r0 = try vs.alloc();
    errdefer vs.releaseReg(r0);
    const dest: Limbs = .{ r0, zr, zr, zr };
    const checked = memory and offset == .constant and
        @as(u64, @intCast(offset.constant)) + 32 <= cg.known_mem_bound;
    const slow: ?Label = if (checked) null else try cg.newLabel();
    const done: ?Label = if (checked) null else try cg.newLabel();
    const ptr_loaded = if (slow) |s| try boundsCheckWithPtr(cg, offset, 32, ptr_field, s) else false;
    try addressWithLoaded(cg, offset, ptr_field, ptr_loaded);
    try e.ldr(r0, T.b, 24);
    try e.rev(r0, r0);
    try arm64_fast.applyMask64(e, r0, mask);
    releaseOperand(cg, offset);
    if (slow) |s| {
        try cg.slows.append(cg.allocator, .{
            .kind = kind,
            .helper = if (memory) helperOffset("mload") else helperOffset("calldataload"),
            .entry = s,
            .done = done.?,
            .count = 1,
            .operands = .{ offset, .{ .constant = 0 }, .{ .constant = 0 } },
            .dest = dest,
            .top_home = vs.home(vs.len()),
            .rem_gas = if (memory) cg.seg_remaining_gas else 0,
            .post_mask = mask,
        });
        cg.bind(done.?);
        if (memory and offset == .constant) {
            const end32 = (@as(u64, @intCast(offset.constant)) + 32 + 31) & ~@as(u64, 31);
            cg.known_mem_bound = @max(cg.known_mem_bound, end32);
        }
    }
    try vs.push(.{ .reg64 = r0 });
    if (mask == 1) vs.markTopBit();
}

/// The byte-swapped limb `index` of `value` in a register: `zr`, or `scratch`.
fn swappedLimb(cg: *Codegen, value: Operand, index: usize, scratch: Reg) Error!Reg {
    switch (value) {
        .constant => |constant| {
            const limb = vstack.limbOf(constant, index);
            if (limb == 0) return zr;
            try cg.e.movImm64(scratch, @byteSwap(limb));
        },
        .limbs => |limbs| {
            if (limbs[index] == zr) return zr;
            try cg.e.rev(scratch, limbs[index]);
        },
    }
    return scratch;
}

/// MSTORE and MSTORE8.
pub fn store(cg: *Codegen, kind: SlowKind) Error!void {
    const vs = &cg.vs;
    const e = &cg.e;
    const word = kind == .mstore;
    const width: u32 = if (word) 32 else 1;
    const offset = try offsetOf(cg, try cg.popVal());
    const value = try operandOf(cg, try cg.popVal());
    const checked = offset == .constant and @as(u64, @intCast(offset.constant)) + width <= cg.known_mem_bound;
    const slow: ?Label = if (checked) null else try cg.newLabel();
    const done: ?Label = if (checked) null else try cg.newLabel();
    const do_store: ?Label = if (!checked and word) try cg.newLabel() else null;
    const ptr_loaded = if (slow) |s| blk: {
        if (do_store == null) {
            break :blk try boundsCheckWithPtr(cg, offset, width, ctxOffset("memory_ptr"), s);
        }
        try boundsCheck(cg, offset, width, ctxOffset("memory_len"), s);
        break :blk false;
    } else false;
    if (do_store) |lbl| cg.bind(lbl);
    if (word) {
        const disp = try addressForPair(cg, offset, ctxOffset("memory_ptr"), ptr_loaded);
        for (0..2) |half| {
            const index = 3 - 2 * half;
            const first = try swappedLimb(cg, value, index, T.a);
            const second = try swappedLimb(cg, value, index - 1, T.c);
            try e.stp(first, second, T.b, disp + @as(i32, @intCast(16 * half)), .offset);
        }
    } else {
        try addressWithLoaded(cg, offset, ctxOffset("memory_ptr"), ptr_loaded);
        var byte: Reg = zr;
        switch (value) {
            .constant => |constant| if (constant & 0xFF != 0) {
                try e.movImm64(T.a, @intCast(constant & 0xFF));
                byte = T.a;
            },
            .limbs => |limbs| byte = limbs[0],
        }
        try e.strbIndexed(byte, T.b, zr);
    }
    releaseOperand(cg, offset);
    releaseOperand(cg, value);
    if (slow) |s| {
        try cg.slows.append(cg.allocator, .{
            .kind = kind,
            .helper = if (word) helperOffset("mstore") else helperOffset("mstore8"),
            .entry = s,
            .done = done.?,
            .count = 2,
            .operands = .{ offset, value, .{ .constant = 0 } },
            .dest = vstack.zero_limbs,
            .top_home = vs.home(vs.len() + 1),
            .rejoin_store = do_store,
            .rem_gas = cg.seg_remaining_gas,
        });
        cg.bind(done.?);
        if (offset == .constant) {
            const end32 = (@as(u64, @intCast(offset.constant)) + width + 31) & ~@as(u64, 31);
            cg.known_mem_bound = @max(cg.known_mem_bound, end32);
        }
    }
}

/// Largest constant MCOPY size copied inline: four pairs of 16-byte
/// registers (q0-q7, which hold nothing else).
const max_inline_copy = 128;

/// Loads `bytes` (8..128) from `T.b` into q0..q7 (or T.c/T.d for 8..15).
fn emitCopyLoad(e: *a64.Emitter, bytes: u32) Error!void {
    if (bytes < 16) {
        try e.ldr(T.c, T.b, 0);
        if (bytes > 8) {
            try e.addImm(T.a, T.b, bytes - 8);
            try e.ldr(T.d, T.a, 0);
        }
        return;
    }
    const pairs: usize = bytes / 32;
    for (0..pairs) |pair| try e.ldpQ(@intCast(2 * pair), @intCast(2 * pair + 1), T.b, @intCast(32 * pair), .offset);
    var next_q: Reg = @intCast(2 * pairs);
    var rem_off: u32 = @intCast(32 * pairs);
    if (bytes - rem_off >= 16) {
        try e.ldrQ(next_q, T.b, rem_off);
        next_q += 1;
        rem_off += 16;
    }
    if (rem_off < bytes) {
        try e.addImm(T.a, T.b, bytes - 16);
        try e.ldrQ(next_q, T.a, 0);
    }
}

/// Stores `bytes` (8..128) to `T.b` from q0..q7 (or T.c/T.d for 8..15).
fn emitCopyStore(e: *a64.Emitter, bytes: u32) Error!void {
    if (bytes < 16) {
        try e.str(T.c, T.b, 0);
        if (bytes > 8) {
            try e.addImm(T.a, T.b, bytes - 8);
            try e.str(T.d, T.a, 0);
        }
        return;
    }
    const pairs: usize = bytes / 32;
    for (0..pairs) |pair| try e.stpQ(@intCast(2 * pair), @intCast(2 * pair + 1), T.b, @intCast(32 * pair), .offset);
    var next_q: Reg = @intCast(2 * pairs);
    var rem_off: u32 = @intCast(32 * pairs);
    if (bytes - rem_off >= 16) {
        try e.strQ(next_q, T.b, rem_off);
        next_q += 1;
        rem_off += 16;
    }
    if (rem_off < bytes) {
        try e.addImm(T.a, T.b, bytes - 16);
        try e.strQ(next_q, T.a, 0);
    }
}

/// MCOPY. Constant size 0 is a no-op (zero dynamic gas, zero expansion).
/// Constant sizes 8..128 whose source and destination lie inside active memory
/// copy inline using overlapping load-all-before-store-all (`memmove`-safe).
pub fn copy(cg: *Codegen, instr: analysis.Instr) Error!void {
    const vs = &cg.vs;
    const helper = instr.shape().helper;
    const size = vs.peek(2) orelse return error.UnsupportedOpcode;
    if (size == .const_u256 and size.const_u256 == 0) {
        vs.releaseVal(try cg.popVal());
        vs.releaseVal(try cg.popVal());
        _ = try cg.popVal();
        return;
    }
    const inline_size = size == .const_u256 and size.const_u256 >= 8 and size.const_u256 <= max_inline_copy;
    if (!inline_size) return cg.ctxCall(helper, null, 3, 0);
    const bytes: u32 = @intCast(size.const_u256);
    const dest = try offsetOf(cg, try cg.popVal());
    const src = try offsetOf(cg, try cg.popVal());
    _ = try cg.popVal();
    const dest_checked = dest == .constant and @as(u64, @intCast(dest.constant)) + bytes <= cg.known_mem_bound;
    const src_checked = src == .constant and @as(u64, @intCast(src.constant)) + bytes <= cg.known_mem_bound;
    const all_checked = dest_checked and src_checked;
    const slow: ?Label = if (all_checked) null else try cg.newLabel();
    const done: ?Label = if (all_checked) null else try cg.newLabel();
    if (!all_checked) {
        if (dest == .constant and src == .constant) {
            const hi = Operand{ .constant = @max(dest.constant, src.constant) };
            try boundsCheck(cg, hi, bytes, ctxOffset("memory_len"), slow.?);
        } else {
            if (!dest_checked) try boundsCheck(cg, dest, bytes, ctxOffset("memory_len"), slow.?);
            if (!src_checked) try boundsCheck(cg, src, bytes, ctxOffset("memory_len"), slow.?);
        }
    }
    try cg.chargeGas(3 * ((bytes + 31) / 32));
    try address(cg, src, ctxOffset("memory_ptr"));
    try emitCopyLoad(&cg.e, bytes);
    try address(cg, dest, ctxOffset("memory_ptr"));
    try emitCopyStore(&cg.e, bytes);
    releaseOperand(cg, dest);
    releaseOperand(cg, src);
    if (slow) |s| {
        try cg.slows.append(cg.allocator, .{
            .kind = .mcopy,
            .helper = helper,
            .entry = s,
            .done = done.?,
            .count = 3,
            .operands = .{ dest, src, .{ .constant = bytes } },
            .dest = vstack.zero_limbs,
            .top_home = vs.home(vs.len() + 2),
        });
        cg.bind(done.?);
        if (dest == .constant) {
            cg.known_mem_bound = @max(cg.known_mem_bound, (@as(u64, @intCast(dest.constant)) + bytes + 31) & ~@as(u64, 31));
        }
        if (src == .constant) {
            cg.known_mem_bound = @max(cg.known_mem_bound, (@as(u64, @intCast(src.constant)) + bytes + 31) & ~@as(u64, 31));
        }
    }
}

/// One branchless Möller-Granlund `udiv_qrnnd_preinv` step in AArch64 registers.
fn emitPreinvStep(
    e: *a64.Emitter,
    rem_reg: Reg,
    ui_reg: Reg,
    d_reg: Reg,
    d_inv_reg: Reg,
    q_out: ?Reg,
) Error!void {
    try e.umulh(T.a, rem_reg, d_inv_reg);
    try e.mul(T.b, rem_reg, d_inv_reg);
    try e.adds(T.b, T.b, ui_reg);
    try e.adc(T.a, T.a, rem_reg);
    try e.addImm(T.a, T.a, 1);
    try e.msub(T.c, T.a, d_reg, ui_reg);
    try e.cmp(T.c, T.b);
    if (q_out != null) {
        try e.subImm(T.d, T.a, 1);
        try e.csel(T.a, T.d, T.a, .hi);
    }
    try e.add(T.d, T.c, d_reg);
    try e.csel(T.c, T.d, T.c, .hi);
    try e.cmp(T.c, d_reg);
    if (q_out) |q| {
        try e.addImm(T.d, T.a, 1);
        try e.csel(q, T.d, T.a, .hs);
    }
    try e.sub(T.d, T.c, d_reg);
    try e.csel(rem_reg, T.d, T.c, .hs);
}

/// Inline 256-bit ÷ constant `u64` (DIV or MOD): checks for runtime 64-bit
/// dividends first (3-5 instructions via `divModConst64Into`), and skips leading
/// statically-zero limbs in the Möller-Granlund 2-by-1 wide fallback.
fn divModConstU64(cg: *Codegen, dividend: VVal, constant: u64, modulo: bool) Error!void {
    const vs = &cg.vs;
    const e = &cg.e;
    const a = try vs.toRegs(dividend);
    errdefer vs.release(a);
    var highest: usize = 3;
    while (highest > 0 and a[highest] == zr) highest -= 1;
    if (highest == 0) {
        const out = try lower.divModConst64(vs, a[0], constant, modulo);
        vs.release(a);
        return vs.pushLimbs(out);
    }
    const s: u6 = @intCast(@clz(constant));
    const d: u64 = constant << s;
    const d_inv: u64 = @intCast(((@as(u128, ~d) << 64) | std.math.maxInt(u64)) / d);

    const d_reg = try vs.alloc();
    errdefer vs.releaseReg(d_reg);
    const d_inv_reg = try vs.alloc();
    errdefer vs.releaseReg(d_inv_reg);
    const rem_reg = try vs.alloc();
    errdefer vs.releaseReg(rem_reg);
    const ui_reg: Reg = if (s > 0) try vs.alloc() else zr;
    errdefer if (ui_reg != zr) vs.releaseReg(ui_reg);

    var dest: Limbs = vstack.zero_limbs;
    errdefer vs.release(dest);
    if (!modulo) {
        for (0..highest + 1) |k| dest[k] = try vs.alloc();
    }

    const wide = try cg.newLabel();
    const done = try cg.newLabel();
    const high = try orLimbs(cg, a[1 .. highest + 1]);
    try cg.cbnz(high, wide);
    try lower.divModConst64Into(vs, if (modulo) rem_reg else dest[0], a[0], constant, modulo);
    if (!modulo) {
        for (1..highest + 1) |k| try e.movz(dest[k], 0, 0);
    }
    try cg.b(done);

    cg.bind(wide);
    try e.movImm64(d_reg, d);
    try e.movImm64(d_inv_reg, d_inv);
    if (highest == 3) {
        // Runtime leading-zero limb skip: when a[2] == 0 and a[3] == 0 (65..128-bit
        // DeFi fixed-point / 18-decimal amounts), skip steps 3 and 2 (28 insns saved).
        const full256 = try cg.newLabel();
        const step1_lbl = try cg.newLabel();
        try e.orr(T.a, a[2], a[3]);
        try cg.cbnz(T.a, full256);
        if (!modulo) {
            try e.movz(dest[3], 0, 0);
            try e.movz(dest[2], 0, 0);
        }
        if (s == 0) {
            try e.movz(rem_reg, 0, 0);
        } else {
            try e.lsrImm(rem_reg, a[1], @intCast(64 - @as(u7, s)));
        }
        try cg.b(step1_lbl);
        cg.bind(full256);
        if (s == 0) {
            try e.movz(rem_reg, 0, 0);
        } else {
            try e.lsrImm(rem_reg, a[3], @intCast(64 - @as(u7, s)));
        }
        var step: usize = 4;
        while (step > 0) {
            step -= 1;
            if (step == 1) cg.bind(step1_lbl);
            const ui: Reg = if (s == 0)
                a[step]
            else if (step == 0) blk: {
                if (a[0] == zr) break :blk zr;
                try e.lslImm(ui_reg, a[0], s);
                break :blk ui_reg;
            } else blk: {
                if (a[step] == zr and a[step - 1] == zr) break :blk zr;
                try e.extr(ui_reg, a[step], a[step - 1], @intCast(64 - @as(u7, s)));
                break :blk ui_reg;
            };
            try emitPreinvStep(e, rem_reg, ui, d_reg, d_inv_reg, if (modulo) null else dest[step]);
        }
    } else {
        if (s == 0) {
            try e.movz(rem_reg, 0, 0);
        } else {
            try e.lsrImm(rem_reg, a[highest], @intCast(64 - @as(u7, s)));
        }
        var step: usize = highest + 1;
        while (step > 0) {
            step -= 1;
            const ui: Reg = if (s == 0)
                a[step]
            else if (step == 0) blk: {
                if (a[0] == zr) break :blk zr;
                try e.lslImm(ui_reg, a[0], s);
                break :blk ui_reg;
            } else blk: {
                if (a[step] == zr and a[step - 1] == zr) break :blk zr;
                try e.extr(ui_reg, a[step], a[step - 1], @intCast(64 - @as(u7, s)));
                break :blk ui_reg;
            };
            try emitPreinvStep(e, rem_reg, ui, d_reg, d_inv_reg, if (modulo) null else dest[step]);
        }
    }
    if (modulo and s > 0) try e.lsrImm(rem_reg, rem_reg, s);
    cg.bind(done);

    vs.release(a);
    vs.releaseReg(d_reg);
    vs.releaseReg(d_inv_reg);
    if (ui_reg != zr) vs.releaseReg(ui_reg);
    if (modulo) return vs.push(.{ .reg64 = rem_reg });
    vs.releaseReg(rem_reg);
    return vs.pushLimbs(dest);
}

/// DIV and MOD: constant divisors fold to shifts/masks or inline reciprocal
/// division, 64-bit operands divide inline, and wider ones take the helper.
pub fn divMod(cg: *Codegen, instr: analysis.Instr) Error!void {
    const vs = &cg.vs;
    const modulo = instr.op == 0x06;
    const dividend = try cg.popVal();
    const divisor = try cg.popVal();
    if (dividend == .const_u256 and divisor == .const_u256) {
        const folded = lower.fold(instr.op, dividend.const_u256, divisor.const_u256);
        return vs.pushConst(folded orelse return error.UnsupportedOpcode);
    }
    if (divisor == .const_u256) {
        const constant = divisor.const_u256;
        if (constant == 0) {
            vs.releaseVal(dividend);
            return vs.pushConst(0);
        }
        if (ops.powerOfTwo(constant)) |shift| {
            const limbs = try vs.toRegs(dividend);
            const out = if (modulo)
                try lower.andConst(vs, limbs, constant - 1)
            else
                try lower.shrConst(vs, limbs, shift);
            vs.release(limbs);
            return vs.pushLimbs(out);
        }
        if (constant <= std.math.maxInt(u64)) {
            if (!dividend.isNarrow()) {
                return divModConstU64(cg, dividend, @intCast(constant), modulo);
            }
            const a = try vs.toRegs(dividend);
            const out = try lower.divModConst64(vs, a[0], @intCast(constant), modulo);
            vs.release(a);
            return vs.pushLimbs(out);
        }
    }
    const nonzero = divisor == .const_u256;
    const narrow = dividend.isNarrow() and divisor.isNarrow();
    const a = try vs.toRegs(dividend);
    const d = try vs.toRegs(divisor);
    if (narrow) {
        const out = try lower.divMod64(vs, a[0], d[0], modulo, nonzero);
        vs.release(a);
        vs.release(d);
        return vs.pushLimbs(out);
    }
    const dest = try vs.alloc4();
    const slow = try cg.newLabel();
    const done = try cg.newLabel();
    const high = try orLimbs(cg, &.{ a[1], a[2], a[3], d[1], d[2], d[3] });
    if (high != zr) try cg.cbnz(high, slow);
    try lower.divMod64Into(vs, dest[0], a[0], d[0], modulo, nonzero);
    for (dest[1..]) |reg| try cg.e.movz(reg, 0, 0);
    vs.release(a);
    vs.release(d);
    try cg.slows.append(cg.allocator, .{
        .kind = .binary,
        .helper = instr.shape().helper,
        .entry = slow,
        .done = done,
        .count = 2,
        .operands = .{ .{ .limbs = a }, .{ .limbs = d }, .{ .constant = 0 } },
        .dest = dest,
        .top_home = vs.home(vs.len() + 1),
    });
    cg.bind(done);
    try vs.pushLimbs(dest);
}

/// Branches to `slow` unless `limbs` is a sign-extended 64-bit value. A
/// constant is checked here and needs no code; returns false when it fails.
fn checkSigned64(cg: *Codegen, val: VVal, limbs: Limbs, slow: Label) Error!bool {
    if (val == .const_u256) return checkConst(val.const_u256);
    const e = &cg.e;
    try e.asrImm(T.a, limbs[0], 63);
    try e.cmp(limbs[1], T.a);
    try e.ccmp(limbs[2], T.a, 0, .eq);
    try e.ccmp(limbs[3], T.a, 0, .eq);
    try cg.bcond(.ne, slow);
    return true;
}

/// SDIV and SMOD: operands that are sign-extended 64-bit values divide
/// inline with `sdiv`; anything wider takes the helper on the slow path.
pub fn signedDivMod(cg: *Codegen, instr: analysis.Instr) Error!void {
    const vs = &cg.vs;
    const e = &cg.e;
    const modulo = instr.op == 0x07;
    const dividend = vs.peek(0) orelse return error.UnsupportedOpcode;
    const divisor = vs.peek(1) orelse return error.UnsupportedOpcode;
    if (dividend == .const_u256 and divisor == .const_u256) {
        _ = try cg.popVal();
        _ = try cg.popVal();
        const folded = lower.fold(
            instr.op,
            dividend.const_u256,
            divisor.const_u256,
        ) orelse return error.UnsupportedOpcode;
        return vs.pushConst(folded);
    }
    if (divisor == .const_u256) {
        if (divisor.const_u256 == 0) {
            const d_val = try cg.popVal();
            _ = try cg.popVal();
            vs.releaseVal(d_val);
            return vs.pushConst(0);
        }
        if (divisor.const_u256 == 1) {
            const d_val = try cg.popVal();
            _ = try cg.popVal();
            if (modulo) {
                vs.releaseVal(d_val);
                return vs.pushConst(0);
            }
            return vs.push(d_val);
        }
    }
    const min_i64: u256 = @bitCast(@as(i256, std.math.minInt(i64)));
    // Constants the inline path cannot take use the helper on the flushed stack.
    const dividend_fits = dividend != .const_u256 or checkConst(dividend.const_u256) and dividend.const_u256 != min_i64;
    const divisor_fits = divisor != .const_u256 or checkConst(divisor.const_u256) and divisor.const_u256 != 0;
    if (!dividend_fits or !divisor_fits) return ops.pureHelper(cg, instr);

    _ = try cg.popVal();
    _ = try cg.popVal();
    const pos_const_div: ?u64 = if (divisor == .const_u256 and
        divisor.const_u256 >= 2 and
        divisor.const_u256 <= std.math.maxInt(i64))
        @intCast(divisor.const_u256)
    else
        null;
    const a = try vs.toRegs(dividend);
    const d_regs: ?Limbs = if (pos_const_div != null and !modulo) null else try vs.toRegs(divisor);
    const dest = try vs.alloc4();
    const slow = try cg.newLabel();
    const done = try cg.newLabel();
    _ = try checkSigned64(cg, dividend, a, slow);
    if (d_regs) |d| _ = try checkSigned64(cg, divisor, d, slow);
    const can_overflow_min = dividend != .const_u256 and
        (divisor != .const_u256 or divisor.const_u256 == std.math.maxInt(u256));
    if (can_overflow_min) {
        // INT64_MIN / -1 overflows `sdiv`: negating INT64_MIN sets V.
        try e.subs(T.a, zr, a[0]);
        try cg.bcond(.vs, slow);
    }
    if (pos_const_div) |const_d| {
        if (modulo) {
            try lower.sdivConst64Into(vs, T.c, a[0], const_d);
            try e.msub(dest[0], T.c, d_regs.?[0], a[0]);
        } else {
            try lower.sdivConst64Into(vs, dest[0], a[0], const_d);
        }
    } else if (modulo) {
        const d = d_regs.?;
        try e.sdiv(T.a, a[0], d[0]);
        try e.msub(dest[0], T.a, d[0], a[0]);
        if (divisor != .const_u256) {
            // a % 0 is 0; the multiply-subtract above left a.
            try e.cmp(d[0], zr);
            try e.csel(dest[0], zr, dest[0], .eq);
        }
    } else {
        // SDIV by zero is 0, as the opcode requires.
        try e.sdiv(dest[0], a[0], d_regs.?[0]);
    }
    // Sign-extend the 64-bit result.
    try e.asrImm(dest[1], dest[0], 63);
    try e.mov(dest[2], dest[1]);
    try e.mov(dest[3], dest[1]);
    vs.release(a);
    if (d_regs) |d| vs.release(d);
    try cg.slows.append(cg.allocator, .{
        .kind = .binary,
        .helper = instr.shape().helper,
        .entry = slow,
        .done = done,
        .count = 2,
        .operands = .{
            .{ .limbs = a },
            if (d_regs) |d| .{ .limbs = d } else .{ .constant = divisor.const_u256 },
            .{ .constant = 0 },
        },
        .dest = dest,
        .top_home = vs.home(vs.len() + 1),
    });
    cg.bind(done);
    try vs.pushLimbs(dest);
}

/// True when the constant is a sign-extended 64-bit value.
fn checkConst(value: u256) bool {
    const signed: i256 = @bitCast(value);
    return signed >= std.math.minInt(i64) and signed <= std.math.maxInt(i64);
}

/// Stores or reloads x0-x13 in the save area of the native frame.
fn park(cg: *Codegen, restore: bool) Error!void {
    var reg: Reg = 0;
    while (reg < vstack.parked_count) : (reg += 2) {
        const at: i32 = @intCast(codegen.save_base + 8 * @as(u32, reg));
        if (restore) {
            try cg.e.ldp(reg, reg + 1, a64.sp, at, .offset);
        } else {
            try cg.e.stp(reg, reg + 1, a64.sp, at, .offset);
        }
    }
}

/// Bitmask of caller-saved registers (`x0..x13`) currently live in `vs.items`.
fn liveCallerMask(vs: *const vstack.VStack) u32 {
    const caller_mask: u32 = (1 << vstack.parked_count) - 1;
    var live: u32 = 0;
    for (vs.items.items) |entry| {
        switch (entry.val) {
            .reg64 => |r| {
                if (r != zr) live |= @as(u32, 1) << @intCast(r);
            },
            .reg256 => |limbs| {
                for (limbs) |r| {
                    if (r != zr) live |= @as(u32, 1) << @intCast(r);
                }
            },
            .const_u256, .mem_slot => {},
        }
    }
    return live & caller_mask;
}

/// Saves or restores only the registers set in `live_mask` (subset of `x0..x13`)
/// packed contiguously into the native frame's save area via paired `stp`/`ldp`.
fn parkMask(cg: *Codegen, live_mask: u32, restore: bool) Error!void {
    var regs: [vstack.parked_count]Reg = undefined;
    var n: usize = 0;
    var m = live_mask;
    while (m != 0) {
        regs[n] = @intCast(@ctz(m));
        m &= m - 1;
        n += 1;
    }
    var i: usize = 0;
    while (i + 1 < n) : (i += 2) {
        const at: i32 = @intCast(codegen.save_base + 8 * i);
        if (restore) {
            try cg.e.ldp(regs[i], regs[i + 1], a64.sp, at, .offset);
        } else {
            try cg.e.stp(regs[i], regs[i + 1], a64.sp, at, .offset);
        }
    }
    if (i < n) {
        const at: u32 = @intCast(codegen.save_base + 8 * i);
        if (restore) {
            try cg.e.ldr(regs[i], a64.sp, at);
        } else {
            try cg.e.str(regs[i], a64.sp, at);
        }
    }
}

/// KECCAK256 (0x20): folds constant size 0, hashes in-bounds 32B/64B directly via
/// `helpers.keccak_word32`/`keccak_word64` without flushing `VStack`, and falls
/// back to `helpers.keccak256` via `SlowKind.keccak` (or `ctxCall` for other sizes).
pub fn keccak(cg: *Codegen, instr: analysis.Instr) Error!void {
    const vs = &cg.vs;
    const e = &cg.e;
    if (vs.peek(1)) |size_peek| {
        if (size_peek == .const_u256) {
            const sz = size_peek.const_u256;
            if (sz == 0) {
                const off_val = try cg.popVal();
                _ = try cg.popVal();
                vs.releaseVal(off_val);
                return vs.pushConst(0xc5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470);
            }
            if (sz == 32 or sz == 64) {
                const off_val = try cg.popVal();
                _ = try cg.popVal();
                const width: u32 = @intCast(sz);
                const word_gas: u32 = if (width == 64) 12 else 6;
                const direct_off = if (width == 64) helperOffset("keccak_word64") else helperOffset("keccak_word32");
                const off_op = try offsetOf(cg, off_val);
                const top_home = vs.home(vs.len() + 1);
                const dest = try vs.alloc4();
                const slow = try cg.newLabel();
                const done = try cg.newLabel();

                try e.ldr(T.c, R.helpers, direct_off);
                try cg.cbz(T.c, slow);
                const skip_bounds = off_op == .constant and off_op.constant + width <= cg.known_mem_bound;
                const ptr_loaded = if (skip_bounds) false else try boundsCheckWithPtr(cg, off_op, width, ctxOffset("memory_ptr"), slow);
                try e.cmpImm(R.gas, word_gas);
                try cg.bcond(.lt, slow);
                try e.subImm(R.gas, R.gas, word_gas);
                try addressWithLoaded(cg, off_op, ctxOffset("memory_ptr"), ptr_loaded);
                const live_caller = liveCallerMask(vs);
                if (@popCount(live_caller) <= 4) {
                    // Inline call saving only the 0..4 live caller-saved registers
                    // instead of branching to `keccak_direct` (which parks all 14 + lr).
                    try parkMask(cg, live_caller, false);
                    try e.mov(0, T.b);
                    try vs.addOffset(1, R.sp, top_home + 32);
                    try e.blr(T.c);
                    try parkMask(cg, live_caller, true);
                } else {
                    try e.mov(T.d, T.b);
                    try vs.addOffset(T.b, R.sp, top_home + 32);
                    try e.mov(R.call, T.c);
                    try cg.bl(.keccak_direct);
                }
                try vs.loadInto(dest, top_home + 32);
                cg.bind(done);

                try cg.slows.append(cg.allocator, .{
                    .kind = .keccak,
                    .helper = instr.shape().helper,
                    .entry = slow,
                    .done = done,
                    .count = 2,
                    .operands = .{ off_op, .{ .constant = sz }, .{ .constant = 0 } },
                    .dest = dest,
                    .top_home = top_home,
                    .rem_gas = cg.seg_remaining_gas,
                });
                if (off_op == .constant) {
                    const aligned = (@as(u64, @intCast(off_op.constant)) + width + 31) & ~@as(u64, 31);
                    if (aligned > cg.known_mem_bound) cg.known_mem_bound = aligned;
                }
                releaseOperand(cg, off_op);
                return vs.pushLimbs(dest);
            }
        }
    }
    return cg.ctxCall(instr.shape().helper, null, 2, 1);
}

/// The shared routine a slow path calls with `bl`.
pub const Routine = enum(u8) {
    /// `helper(ctx)` returning a code: MLOAD, MSTORE, MSTORE8, MCOPY, KECCAK256.
    ctx,
    /// `helper(ctx)` returning nothing and charging nothing: CALLDATALOAD.
    ctx_void,
    /// `helper(&top, &second, out = &second)`: DIV, MOD, SDIV, SMOD.
    binary,
    /// Shared within-capacity memory expansion for MLOAD/MSTORE (`T.d` = offset -> `T.a` = 0 on ok).
    mem_grow,
    /// Direct 32B/64B Keccak-256 (`T.a` = input, `T.b` = out, `R.call` = helper).
    keccak_direct,

    pub fn label(self: Routine) Label {
        return switch (self) {
            .ctx => Codegen.routine_ctx,
            .ctx_void => Codegen.routine_ctx_void,
            .binary => Codegen.routine_binary,
            .mem_grow => Codegen.routine_mem_grow,
            .keccak_direct => Codegen.routine_keccak_direct,
        };
    }
};

fn routineOf(kind: SlowKind) Routine {
    return switch (kind) {
        .mload, .mstore, .mstore8, .mcopy, .keccak => .ctx,
        .calldataload => .ctx_void,
        .binary => .binary,
    };
}

/// Byte offset in the native frame where a routine keeps its return address.
const link_slot = 72;

/// Emits one shared routine. On entry `T.b` is the address of the top
/// operand's stack slot and `R.call` the helper. Every allocatable register
/// survives; `T.a` and `T.b` do not.
pub fn emitRoutine(cg: *Codegen, routine: Routine) Error!void {
    const e = &cg.e;
    cg.bind(routine.label());
    if (routine == .mem_grow) {
        return emitMemGrowRoutine(cg);
    }
    try e.str(a64.lr, a64.sp, link_slot);
    try park(cg, false);
    switch (routine) {
        .mem_grow => return,
        .keccak_direct => {
            try e.mov(0, T.d);
            try e.mov(1, T.b);
            try e.blr(R.call);
        },
        .binary => {
            try e.mov(0, T.b);
            try e.addImm(1, T.b, 32);
            try e.mov(2, 1);
            try e.blr(R.call);
        },
        .ctx, .ctx_void => {
            // The helper sees the operands as the top of the stack. `R.sp`
            // itself does not move: the virtual stack still describes it.
            try e.str(T.b, R.ctx, ctxOffset("stack_ptr"));
            if (routine == .ctx) try e.str(R.gas, R.ctx, ctxOffset("gas_remaining"));
            try e.mov(0, R.ctx);
            try e.blr(R.call);
            if (routine == .ctx) {
                try cg.cbnzW(0, Codegen.exit_helper_err);
                try e.ldr(R.gas, R.ctx, ctxOffset("gas_remaining"));
            }
        },
    }
    try park(cg, true);
    try e.ldr(a64.lr, a64.sp, link_slot);
    try e.ret();
}

/// Shared within-capacity memory expansion subroutine (`T.d` = offset).
/// Touches only `T.a..T.d` and `R.gas` (no virtual-stack register parking).
/// Returns `T.a = 0` on success (memory grown & zeroed, gas charged) or `T.a = 1`
/// to fall back to the C helper without mutating `R.gas` or `ctx`.
fn emitMemGrowRoutine(cg: *Codegen) Error!void {
    const e = &cg.e;
    const max_inline_off: u64 = 0x10_0000;
    const fail = try cg.newLabel();
    const zero_loop = try cg.newLabel();
    try e.movImm64(T.a, max_inline_off);
    try e.cmp(T.d, T.a);
    try cg.bcond(.hi, fail);
    // Custom memory_resize hooks must always be notified via the helper.
    try e.ldr(T.a, R.helpers, helperOffset("memory_resize"));
    try cg.cbnz(T.a, fail);
    // `nw = (off + 63) >> 5`, `new_len = nw << 5` (word-aligned, >= off + 32).
    try e.addImm(T.b, T.d, 63);
    try e.lsrImm(T.c, T.b, 5);
    try e.lslImm(T.b, T.c, 5);
    try e.ldr(T.a, R.ctx, ctxOffset("memory_cap"));
    try e.cmp(T.b, T.a);
    try cg.bcond(.hi, fail);
    try e.ldr(T.a, R.ctx, ctxOffset("memory_limit"));
    try e.cmp(T.b, T.a);
    try cg.bcond(.hi, fail);
    try e.ldr(T.a, R.ctx, ctxOffset("memory_ptr"));
    try cg.cbz(T.a, fail);
    try e.ldr(T.d, R.ctx, ctxOffset("memory_len"));
    try e.cmp(T.b, T.d);
    try cg.bcond(.ls, fail);
    // Exact quadratic gas: (3 * nw + ((nw * nw) >> 9)) - memory_cost.
    // Guard `nw <= 0xFFFF_FFFF` so `nw * nw` never wraps 64-bit arithmetic in standalone runs.
    // On tight gas (`R.gas < delta`), fall back without mutating gas or memory so
    // the helper restores `rem_gas` and reports exact OOG semantics.
    try e.lsrImm(T.a, T.c, 32);
    try cg.cbnz(T.a, fail);
    try e.mul(T.a, T.c, T.c);
    try e.lsrImm(T.a, T.a, 9);
    try e.add(T.a, T.a, T.c);
    try e.lslImm(T.c, T.c, 1);
    try e.add(T.c, T.a, T.c);
    try e.ldr(T.a, R.ctx, ctxOffset("memory_cost"));
    try e.sub(T.a, T.c, T.a);
    try e.cmp(R.gas, T.a);
    try cg.bcond(.lt, fail);
    try e.sub(R.gas, R.gas, T.a);
    try e.str(T.c, R.ctx, ctxOffset("memory_cost"));
    try e.str(T.b, R.ctx, ctxOffset("memory_len"));
    try e.ldr(T.a, R.ctx, ctxOffset("memory_ptr"));
    try e.add(T.c, T.a, T.b);
    try e.add(T.a, T.a, T.d);
    cg.bind(zero_loop);
    try e.stp(zr, zr, T.a, 16, .post);
    try e.stp(zr, zr, T.a, 16, .post);
    try e.cmp(T.a, T.c);
    try cg.bcond(.lo, zero_loop);
    try e.movz(T.a, 0, 0);
    try e.ret();
    cg.bind(fail);
    try e.movz(T.a, 1, 0);
    try e.ret();
}

/// Calls the shared `routine_mem_grow` subroutine for word `MSTORE` and `MLOAD`
/// within capacity (3-6 instructions per site instead of 45 inline), rejoining
/// `rejoin` directly on success without parking virtual-stack registers.
fn emitMemFastGrow(cg: *Codegen, off_op: Operand, rejoin: Label) Error!void {
    const e = &cg.e;
    const max_inline_off: u64 = 0x10_0000;
    const fallback = try cg.newLabel();
    switch (off_op) {
        .constant => |c| {
            if (c > max_inline_off) return;
            if (c == 0) try e.mov(T.d, zr) else try e.movImm64(T.d, @intCast(c));
        },
        .limbs => |off_limbs| {
            const high = try orLimbs(cg, &.{ off_limbs[1], off_limbs[2], off_limbs[3] });
            if (high != zr) try cg.cbnz(high, fallback);
            try e.mov(T.d, off_limbs[0]);
        },
    }
    try cg.bl(.mem_grow);
    try cg.cbz(T.a, rejoin);
    cg.bind(fallback);
}

pub fn emitSlow(cg: *Codegen, slow: Slow) Error!void {
    const vs = &cg.vs;
    cg.bind(slow.entry);
    if (slow.rejoin_store) |rejoin| {
        if (slow.kind == .mstore or slow.kind == .mload) {
            try emitMemFastGrow(cg, slow.operands[0], rejoin);
        }
    }
    for (slow.operands[0..slow.count], 0..) |operand, index| {
        const at = slow.top_home + 32 * @as(i32, @intCast(index));
        switch (operand) {
            .limbs => |limbs| try vs.storeLimbs(limbs, at),
            .constant => |value| try vs.storeConst(value, at),
        }
    }
    const routine = routineOf(slow.kind);
    if (routine == .ctx and slow.rem_gas > 0) {
        try cg.addConstTo(R.gas, R.gas, slow.rem_gas);
    }
    try vs.addOffset(T.b, R.sp, slow.top_home);
    try cg.e.ldr(R.call, R.helpers, slow.helper);
    try cg.bl(routine);
    if (routine == .ctx and slow.rem_gas > 0) {
        try cg.chargeGas(slow.rem_gas);
    }
    switch (slow.kind) {
        .mload, .calldataload => {
            if (slow.post_shift) |ps| {
                try vs.loadLimb3Into(slow.dest[0], slow.top_home);
                if (ps.signed) {
                    if (ps.amount != 0) try cg.e.asrImm(slow.dest[0], slow.dest[0], ps.amount);
                    try cg.e.asrImm(slow.dest[1], slow.dest[0], 63);
                } else if (ps.amount != 0) {
                    try cg.e.lsrImm(slow.dest[0], slow.dest[0], ps.amount);
                }
            } else if (slow.post_mask) |mask| {
                try vs.loadLimb0Into(slow.dest[0], slow.top_home);
                try arm64_fast.applyMask64(&cg.e, slow.dest[0], mask);
            } else {
                try vs.loadInto(slow.dest, slow.top_home);
            }
        },
        .binary, .keccak => try vs.loadInto(slow.dest, slow.top_home + 32),
        .mstore, .mstore8, .mcopy => {},
    }
    try cg.b(slow.done);
}

test "Routine.label and routineOf map every SlowKind to a distinct routine label" {
    try std.testing.expect(Routine.ctx.label() != Routine.ctx_void.label());
    try std.testing.expect(Routine.ctx.label() != Routine.binary.label());
    try std.testing.expect(Routine.ctx_void.label() != Routine.binary.label());

    try std.testing.expectEqual(Routine.ctx, routineOf(.mload));
    try std.testing.expectEqual(Routine.ctx, routineOf(.mstore));
    try std.testing.expectEqual(Routine.ctx, routineOf(.mstore8));
    try std.testing.expectEqual(Routine.ctx, routineOf(.mcopy));
    try std.testing.expectEqual(Routine.ctx_void, routineOf(.calldataload));
    try std.testing.expectEqual(Routine.binary, routineOf(.binary));
}

test "emitMemFastGrow expands MSTORE(0), MSTORE(0x40), unaligned MSTORE, and MLOAD within capacity without calling C helpers" {
    const compiler = @import("compiler.zig");
    if (!compiler.native_supported or @import("builtin").cpu.arch != .aarch64) return;
    const allocator = std.testing.allocator;
    const FailHelpers = struct {
        fn unexpected(_: *root.JitContext) callconv(.c) u32 {
            return @backingInt(root.ExitCode.fallback);
        }
    };
    var helpers = root.default_helpers;
    helpers.mstore = &FailHelpers.unexpected;
    helpers.mload = &FailHelpers.unexpected;

    // 1. MSTORE(0x40, 0x80) (Solidity prologue!), MSTORE(0, 42), MSTORE(5, 0xAB), MLOAD(96), RETURN(0, 128)
    const code = [_]u8{
        0x60, 0x80, 0x60, 0x40, 0x52, // MSTORE(0x40, 0x80) -> grows 0..96
        0x60, 0x2A, 0x5F, 0x52, // MSTORE(0, 42)
        0x60, 0xAB, 0x60, 0x05, 0x52, // MSTORE(5, 0xAB)
        0x60, 0x60, 0x51, 0x50, // MLOAD(96) -> grows 96..128, POP
        0x60, 0x80, 0x5F, 0xF3, // RETURN(0, 128)
    };
    var prog = (try compiler.compile(allocator, &code, .{})).?;
    defer prog.deinit();

    var mem_buf: [4096]u8 align(32) = @splat(0xEE); // poisoned bytes must be zeroed on expansion!
    var frame: root.Frame = undefined;
    frame.init(100_000, &.{}, &helpers);
    defer {
        frame.ctx.memory_ptr = null;
        frame.ctx.memory_cap = 0;
        frame.deinit();
    }
    frame.ctx.memory_ptr = &mem_buf;
    frame.ctx.memory_cap = mem_buf.len;
    frame.ctx.memory_len = 0;
    frame.ctx.memory_cost = 0;

    try std.testing.expectEqual(root.ExitCode.return_ok, prog.run(&frame.ctx));
    try std.testing.expectEqual(@as(usize, 128), frame.ctx.memory_len);
    // Exact quadratic cost for 4 words = 3*4 + (16 >> 9) = 12
    try std.testing.expectEqual(@as(u64, 12), frame.ctx.memory_cost);
    // Zero-filled region [96..128) must be all zeros (not 0xEE poison!)
    try std.testing.expect(std.mem.allEqual(u8, mem_buf[96..128], 0));
    // MSTORE(0x40, 0x80) wrote 0x80 at byte 95
    try std.testing.expectEqual(@as(u8, 0x80), mem_buf[0x5F]);
    // MSTORE(5, 0xAB) wrote 0xAB at byte 36
    try std.testing.expectEqual(@as(u8, 0xAB), mem_buf[36]);
}

test "fast_paths.keccak calls keccak_word32/64 directly without flushing live registers and falls back on OOG/OOB" {
    const compiler = @import("compiler.zig");
    if (!compiler.native_supported or @import("builtin").cpu.arch != .aarch64) return;
    const allocator = std.testing.allocator;
    const Stubs = struct {
        var calls32: usize = 0;
        var calls64: usize = 0;
        var slow_calls: usize = 0;

        fn word32(input: *const [32]u8, out: *u256) callconv(.c) u32 {
            calls32 += 1;
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha3.Keccak256.hash(input, &digest, .{});
            out.* = std.mem.readInt(u256, &digest, .big);
            return 0;
        }
        fn word64(input: *const [64]u8, out: *u256) callconv(.c) u32 {
            calls64 += 1;
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha3.Keccak256.hash(input, &digest, .{});
            out.* = std.mem.readInt(u256, &digest, .big);
            return 0;
        }
        fn slowKeccak(ctx: *root.JitContext) callconv(.c) u32 {
            slow_calls += 1;
            return root.helpers.keccak256(ctx);
        }
    };
    Stubs.calls32 = 0;
    Stubs.calls64 = 0;
    Stubs.slow_calls = 0;
    var helpers = root.default_helpers;
    helpers.keccak_word32 = &Stubs.word32;
    helpers.keccak_word64 = &Stubs.word64;
    helpers.keccak256 = &Stubs.slowKeccak;

    // Keep live values on the stack across KECCAK256(0, 64) and KECCAK256(0, 32),
    // then hash out-of-bounds (64, 64) to exercise slow fallback.
    const code = [_]u8{
        0x60, 0x11, 0x5F, 0x52, // MSTORE(0, 0x11)
        0x60, 0x22, 0x60, 0x20, 0x52, // MSTORE(32, 0x22)
        0x63, 0xDE, 0xAD, 0xBE, 0xEF, // live sentinel kept on VStack across both hashes!
        0x60, 0x40, 0x5F, 0x20, // KECCAK256(0, 64) -> fast path (known_mem_bound >= 64)
        0x60, 0x20, 0x5F, 0x20, // KECCAK256(0, 32) -> fast path
        0x18, // XOR(h32, h64)
        0x18, // XOR(sentinel)
        0x60, 0x40, 0x60, 0x40, 0x20, // KECCAK256(64, 64) -> OOB slow fallback!
        0x18, // XOR
        0x5F, 0x52, 0x60, 0x20, 0x5F, 0xF3, // MSTORE(0, res); RETURN(0, 32)
    };
    var prog = (try compiler.compile(allocator, &code, .{})).?;
    defer prog.deinit();

    // Run with direct helpers enabled.
    var mem_a: [4096]u8 align(32) = @splat(0);
    var fa: root.Frame = undefined;
    fa.init(100_000, &.{}, &helpers);
    defer {
        fa.ctx.memory_ptr = null;
        fa.ctx.memory_cap = 0;
        fa.deinit();
    }
    fa.ctx.memory_ptr = &mem_a;
    fa.ctx.memory_cap = mem_a.len;
    try std.testing.expectEqual(root.ExitCode.return_ok, prog.run(&fa.ctx));
    try std.testing.expectEqual(@as(usize, 1), Stubs.calls64);
    try std.testing.expectEqual(@as(usize, 1), Stubs.calls32);
    try std.testing.expectEqual(@as(usize, 1), Stubs.slow_calls);

    // Compare bit-for-bit (output & gas) against reference helpers (keccak_word32/64 = null).
    var mem_b: [4096]u8 align(32) = @splat(0);
    var fb: root.Frame = undefined;
    fb.init(100_000, &.{}, &root.default_helpers);
    defer {
        fb.ctx.memory_ptr = null;
        fb.ctx.memory_cap = 0;
        fb.deinit();
    }
    fb.ctx.memory_ptr = &mem_b;
    fb.ctx.memory_cap = mem_b.len;
    try std.testing.expectEqual(root.ExitCode.return_ok, prog.run(&fb.ctx));
    try std.testing.expectEqual(fb.ctx.gas_remaining, fa.ctx.gas_remaining);
    try std.testing.expectEqualSlices(u8, mem_b[0..32], mem_a[0..32]);
}

test "Wave 4 JIT: mul2x2Into, divModConstU64 limb skip, carryInPlace loop, and exact stack bounds" {
    const compiler = @import("compiler.zig");
    if (!compiler.native_supported or @import("builtin").cpu.arch != .aarch64) return;
    const allocator = std.testing.allocator;

    // 1. Seeded fuzz of u128 x u128 (mul2x2Into) + 128-bit & 256-bit DIV/MOD by constant u64
    //    (both s > 0 like 10 / 1e18 and s == 0 like 0x8000_0000_0000_0001).
    //    Input calldata layout: [0..32) = a, [32..64) = b -> executes MUL(a, b) and DIV/MOD(a, const).
    const mul_code = [_]u8{
        0x5F, 0x35, // CALLDATALOAD(0) = a
        0x60, 0x20, 0x35, // CALLDATALOAD(32) = b
        0x02, // MUL (both reg256 -> hits emitMulSlow 2x2 path when a,b < 2^128)
        0x5F,
        0x52,
        0x60,
        0x20,
        0x5F,
        0xF3,
    };
    var mul_prog = (try compiler.compile(allocator, &mul_code, .{})).?;
    defer mul_prog.deinit();

    const div_consts = [_]u64{ 10, 1_000_000_000_000_000_000, 0x8000_0000_0000_0001 };
    var prng = std.Random.DefaultPrng.init(0x5761_7665_3034_5F4A); // seed: "Wave04_J"
    const rng = prng.random();

    const u128_max: u256 = std.math.maxInt(u128);
    const edge_pairs = [_][2]u256{
        .{ u128_max, u128_max },
        .{ (@as(u256, 1) << 64), (@as(u256, 1) << 64) },
        .{ (@as(u256, 1) << 64) - 1, (@as(u256, 1) << 64) + 1 },
        .{ (@as(u256, 0xFFFF_FFFF_FFFF_FFFF) << 64) | 0xFFFF_FFFF_FFFF_FFFF, (@as(u256, 1) << 64) | 1 },
        .{ (@as(u256, 1) << 128) | 7, (@as(u256, 1) << 128) | 9 }, // falls through 2x2 -> 4x4
    };
    for (0..edge_pairs.len + 32) |i| {
        const a: u256 = if (i < edge_pairs.len) edge_pairs[i][0] else @as(u256, rng.int(u128));
        const b: u256 = if (i < edge_pairs.len) edge_pairs[i][1] else @as(u256, rng.int(u128));
        var cd: [64]u8 = undefined;
        std.mem.writeInt(u256, cd[0..32], a, .big);
        std.mem.writeInt(u256, cd[32..64], b, .big);
        var frame: root.Frame = undefined;
        frame.init(100_000, &cd, &root.default_helpers);
        defer frame.deinit();
        try std.testing.expectEqual(root.ExitCode.return_ok, mul_prog.run(&frame.ctx));
        const got = std.mem.readInt(u256, frame.output()[0..32], .big);
        try std.testing.expectEqual(a *% b, got);
    }

    for (div_consts) |c| {
        for ([_]u8{ 0x04, 0x06 }) |op| { // DIV and MOD
            var code: [20]u8 = undefined;
            code[0] = 0x67; // PUSH8 c
            std.mem.writeInt(u64, code[1..9], c, .big);
            code[9] = 0x5F; // PUSH0
            code[10] = 0x35; // CALLDATALOAD(0)
            code[11] = op;
            code[12] = 0x5F;
            code[13] = 0x52;
            code[14] = 0x60;
            code[15] = 0x20;
            code[16] = 0x5F;
            code[17] = 0xF3;
            var prog = (try compiler.compile(allocator, code[0..18], .{})).?;
            defer prog.deinit();
            for (0..24) |j| {
                const dividend: u256 = if (j == 0)
                    u128_max
                else if (j == 1)
                    (@as(u256, 1) << 64) + 1
                else if (j < 16)
                    @as(u256, rng.int(u128))
                else
                    rng.int(u256);
                var cd: [32]u8 = undefined;
                std.mem.writeInt(u256, &cd, dividend, .big);
                var frame: root.Frame = undefined;
                frame.init(100_000, &cd, &root.default_helpers);
                defer frame.deinit();
                try std.testing.expectEqual(root.ExitCode.return_ok, prog.run(&frame.ctx));
                const got = std.mem.readInt(u256, frame.output()[0..32], .big);
                const want = if (op == 0x04) dividend / @as(u256, c) else dividend % @as(u256, c);
                try std.testing.expectEqual(want, got);
            }
        }
    }

    // 2. Single-compare stack bounds check: exact underflow vs overflow at 1024-item boundary.
    var push1024_and_add: [1027]u8 = @splat(0x5F); // 1024 PUSH0 -> depth 1024, then DUP1 (overflow!)
    push1024_and_add[1024] = 0x80; // DUP1: items=1, growth=1 at depth 1024 -> stack_overflow
    push1024_and_add[1025] = 0x00;
    push1024_and_add[1026] = 0x00;
    var ov_prog = (try compiler.compile(allocator, push1024_and_add[0..1026], .{})).?;
    defer ov_prog.deinit();
    var ov_frame: root.Frame = undefined;
    ov_frame.init(100_000, &.{}, &root.default_helpers);
    defer ov_frame.deinit();
    try std.testing.expectEqual(root.ExitCode.stack_overflow, ov_prog.run(&ov_frame.ctx));

    // DUP1 at depth 0 (items=1, growth=1): must return exact stack_underflow (not overflow!).
    const uf_code = [_]u8{ 0x80, 0x00 };
    var uf_prog = (try compiler.compile(allocator, &uf_code, .{})).?;
    defer uf_prog.deinit();
    var uf_frame: root.Frame = undefined;
    uf_frame.init(100_000, &.{}, &root.default_helpers);
    defer uf_frame.deinit();
    try std.testing.expectEqual(root.ExitCode.stack_underflow, uf_prog.run(&uf_frame.ctx));
}

test "Wave 10 JIT: selective-save keccak (0..6 live regs), compacted prologue, and trampolines_nonnull host loop" {
    const compiler = @import("compiler.zig");
    if (!compiler.native_supported or @import("builtin").cpu.arch != .aarch64) return;
    const allocator = std.testing.allocator;

    const Stubs = struct {
        var direct_hits: usize = 0;
        var sload_hits: usize = 0;

        fn word32(input: *const [32]u8, out: *u256) callconv(.c) u32 {
            direct_hits += 1;
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha3.Keccak256.hash(input, &digest, .{});
            out.* = std.mem.readInt(u256, &digest, .big);
            return 0;
        }
        fn word64(input: *const [64]u8, out: *u256) callconv(.c) u32 {
            direct_hits += 1;
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha3.Keccak256.hash(input, &digest, .{});
            out.* = std.mem.readInt(u256, &digest, .big);
            return 0;
        }
        fn sloadEcho(raw: *anyopaque) callconv(.c) u32 {
            const ctx: *root.JitContext = @ptrCast(@alignCast(raw));
            sload_hits += 1;
            if (ctx.gas_remaining < 100) return @backingInt(root.ExitCode.out_of_gas);
            ctx.gas_remaining -= 100;
            // Net-zero stack effect (1 pop, 1 push): replaces top in place without moving stack_ptr.
            ctx.stack_ptr[0] = ctx.stack_ptr[0] ^ 0xA5A5_5A5A;
            return 0;
        }
    };

    var helpers = root.default_helpers;
    helpers.keccak_word32 = &Stubs.word32;
    helpers.keccak_word64 = &Stubs.word64;
    helpers.host.sload = &Stubs.sloadEcho;

    // 1. Selective-save inline keccak across 0, 1, 2, 3, 4, and 5+ live caller-saved regs
    //    (each CALLDATALOAD loads a live 4-limb reg256 value kept on VStack across KECCAK256).
    var prng = std.Random.DefaultPrng.init(0x5761_7665_3130_4A54); // "Wave10JT"
    const rng = prng.random();
    for ([_]usize{ 0, 1, 2 }) |live_words| {
        // live_words = 0 -> 0 live regs; 1 -> 4 live regs (inline parkMask); 2 -> 8 live regs (bl keccak_direct).
        var code_list: std.ArrayList(u8) = .empty;
        defer code_list.deinit(allocator);
        // Write 64B calldata[0..64] into mem[0..64] via CALLDATALOAD + MSTORE
        try code_list.appendSlice(allocator, &.{ 0x5F, 0x35, 0x5F, 0x52, 0x60, 0x20, 0x35, 0x60, 0x20, 0x52 });
        // Push `live_words` live 256-bit values from calldata[64..]
        for (0..live_words) |w| {
            try code_list.appendSlice(allocator, &.{ 0x60, @intCast(64 + w * 32), 0x35 });
        }
        // Also test 1-reg (narrow) live value via CALLDATASIZE when live_words == 0 in second hash
        try code_list.appendSlice(allocator, &.{ 0x60, 0x40, 0x5F, 0x20 }); // KECCAK256(0, 64)
        try code_list.appendSlice(allocator, &.{ 0x60, 0x20, 0x5F, 0x20 }); // KECCAK256(0, 32)
        try code_list.append(allocator, 0x18); // XOR both hashes
        for (0..live_words) |_| try code_list.append(allocator, 0x18); // XOR all preserved live words
        try code_list.appendSlice(allocator, &.{ 0x5F, 0x52, 0x60, 0x20, 0x5F, 0xF3 });

        var opts = root.Options.forFork(.osaka);
        opts.instruction_budget = false;
        var prog = (try compiler.compile(allocator, code_list.items, opts)).?;
        defer prog.deinit();

        for (0..8) |_| {
            var cd: [128]u8 = undefined;
            rng.bytes(&cd);
            Stubs.direct_hits = 0;
            var mem_a: [4096]u8 align(32) = @splat(0);
            var fa: root.Frame = undefined;
            fa.init(100_000, &cd, &helpers);
            defer {
                fa.ctx.memory_ptr = null;
                fa.ctx.memory_cap = 0;
                fa.deinit();
            }
            fa.ctx.memory_ptr = &mem_a;
            fa.ctx.memory_cap = mem_a.len;
            try std.testing.expectEqual(root.ExitCode.return_ok, prog.run(&fa.ctx));
            try std.testing.expectEqual(@as(usize, 2), Stubs.direct_hits);

            var mem_b: [4096]u8 align(32) = @splat(0);
            var fb: root.Frame = undefined;
            fb.init(100_000, &cd, &root.default_helpers);
            defer {
                fb.ctx.memory_ptr = null;
                fb.ctx.memory_cap = 0;
                fb.deinit();
            }
            fb.ctx.memory_ptr = &mem_b;
            fb.ctx.memory_cap = mem_b.len;
            try std.testing.expectEqual(root.ExitCode.return_ok, prog.run(&fb.ctx));
            try std.testing.expectEqual(fb.ctx.gas_remaining, fa.ctx.gas_remaining);
            try std.testing.expectEqualSlices(u8, mem_b[0..32], mem_a[0..32]);
        }
    }

    // 2. Compacted prologue shrinks small functions (<= 15 regs, instruction_budget=false)
    //    compared to budget-enabled builds, and `trampolines_nonnull` shrinks emitHost code
    //    while preserving exact loop + SLOAD results and bounds checks.
    const sload_loop = [_]u8{
        0x60, 0x05, // PUSH1 5 (counter)
        0x5B, // JUMPDEST (pc=2)
        0x80, 0x54, // DUP1, SLOAD (net-zero host op!)
        0x50, // POP
        0x60, 0x01, 0x90, 0x03, // counter - 1
        0x80, 0x60, 0x02, 0x57, // DUP1, PUSH1 2, JUMPI
        0x5F, 0x52, 0x60, 0x20, 0x5F, 0xF3, // MSTORE(0, 0); RETURN(0, 32)
    };
    var o_default = root.Options.forFork(.osaka);
    o_default.stateful = true;
    var o_fast = o_default;
    o_fast.instruction_budget = false;
    o_fast.trampolines_nonnull = true;

    var asm_default = (try compiler.assemble(allocator, &sload_loop, o_default)).?;
    defer asm_default.deinit(allocator);
    var asm_fast = (try compiler.assemble(allocator, &sload_loop, o_fast)).?;
    defer asm_fast.deinit(allocator);
    // Compacted prologue/epilogue + omitted null-check & stack_ptr reload strictly reduces code size.
    try std.testing.expect(asm_fast.words.len < asm_default.words.len);

    var p_fast = (try compiler.compile(allocator, &sload_loop, o_fast)).?;
    defer p_fast.deinit();
    Stubs.sload_hits = 0;
    var f_loop: root.Frame = undefined;
    f_loop.init(100_000, &.{}, &helpers);
    defer f_loop.deinit();
    try std.testing.expectEqual(root.ExitCode.return_ok, p_fast.run(&f_loop.ctx));
    try std.testing.expectEqual(@as(usize, 5), Stubs.sload_hits);
    try std.testing.expectEqual(@as(u256, 0), std.mem.readInt(u256, f_loop.output()[0..32], .big));
}
