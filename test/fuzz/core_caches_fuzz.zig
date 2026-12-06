//! Comprehensive fuzz targets for Guillotine EVM core subsystems, caches,
//! allocators, verified execution core, and EIP-8141 frame opcodes:
//!
//! 1. `fuzzDispatchSingleVsTwoPass`: `DispatchSchedule.initFromCode` vs `init`
//!    equivalence, `validate()`, and `DispatchPrettyPrint` (`getDebugInfo` & `pretty_print`).
//! 2. `fuzzJumpTableAllPcWidths`: parameterized `JumpTable` model across
//!    `PcType in {u8, u12, u16, u32}`, `findPc` roundtrip, and `bucketCapacityChecked`.
//! 3. `fuzzStackViewAbiModel`: stateful model fuzzer of `Native.StackView`
//!    against a flat `[1024]u256` reference stack.
//! 4. `fuzzWideArithAndLimbFastPaths`: `wide_arith` (`divWideSoft`, `divRemOpts`,
//!    `rem512By4Limbs`, `mulmod`, `addmod`) vs `std.math.big.int.Managed`, plus
//!    limb-shape-biased `handlers_arithmetic` (`fitsI64Limbs` edges, `u64 x u256`)
//!    differential EVM fuzzing.
//! 5. `fuzzAddressUtilsAndExtcodehash`: `address_utils.toWord`/`fromWord` roundtrip
//!    + `EXTCODEHASH` differential EVM fuzzing across nonexistent, dead, EOA,
//!    contract, and EIP-7702 delegated accounts.
//! 6. `fuzzKeccakCacheAndNativeLog`: `keccak_cache` for lengths `0..128` (edges
//!    `31..33`, `63..65`, `86..88`) + EVM parity (`enable_keccak_cache` true vs false)
//!    + `LOG0..LOG4` static/OOG/flat-memory differential fuzzing.
//! 7. `fuzzWarmSlotsAndTransient`: `WarmSlotEntry` 64-slot direct-mapped cache across
//!    nested `CALL`/`STATICCALL`/`REVERT` with colliding `(address, slot)` hashes,
//!    plus `TLOAD`/`TSTORE` static/OOG (`99..101` gas)/revert ordering.
//! 8. `fuzzSlabPoolAndArenaAndSafety`: stateful model fuzzing of `SlabPool`,
//!    `GrowingArenaAllocator`, and `SafetyCounter`.
//! 9. `fuzzFrameOpcodesAndVerifiedEvm`: EIP-8141 `handlers_frame` (`0xAA`, `0xB0..0xB5`)
//!    outside and inside synthetic `FrameTxState`, `verified_ops.BlockAccumulator` /
//!    `bsearchJumpTableU32`, and `verified_evm.evmRun` vs `MinimalEvm` differential fuzzing.

const std = @import("std");
const evm = @import("evm");
const fuzz_alloc = @import("fuzz_alloc.zig");
const primitives = @import("voltaire");
const crypto = @import("crypto");

const Address = primitives.Address.Address;
const Database = evm.Database;
const BlockInfo = evm.BlockInfo;
const TransactionContext = evm.TransactionContext;
const MinimalEvm = evm.MinimalEvm;
const wide_arith = evm.wide_arith;
const address_utils = evm.address_utils;
const keccak_cache = evm.keccak_cache;
const SlabPool = evm.slab_pool.SlabPool;
const GrowingArenaAllocator = evm.GrowingArenaAllocator;
const SafetyCounter = evm.safety_counter.SafetyCounter;
const verified_ops = evm.verified_ops;
const verified_evm = evm.verified_evm;
const FrameTxState = evm.frame_tx_state.FrameTxState;
const TxFrame = evm.frame_tx_state.TxFrame;

const CancunFused = evm.Evm(.{ .enable_fusion = true, .eips = .{ .hardfork = .CANCUN } });
const CancunPlain = evm.Evm(.{ .enable_fusion = false, .eips = .{ .hardfork = .CANCUN } });
const CancunKeccakCached = evm.Evm(.{ .enable_fusion = true, .enable_keccak_cache = true, .eips = .{ .hardfork = .CANCUN } });
const CancunKeccakUncached = evm.Evm(.{ .enable_fusion = true, .enable_keccak_cache = false, .eips = .{ .hardfork = .CANCUN } });
const PragueFused = evm.Evm(.{ .enable_fusion = true, .eips = .{ .hardfork = .PRAGUE } });
const PraguePlain = evm.Evm(.{ .enable_fusion = false, .eips = .{ .hardfork = .PRAGUE } });
const OsakaFused = evm.Evm(.{ .enable_fusion = true, .eips = .{ .hardfork = .OSAKA } });
const OsakaPlain = evm.Evm(.{ .enable_fusion = false, .eips = .{ .hardfork = .OSAKA } });

const CALLER = Address{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0x11} };
const TARGET = Address{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0x22} };
const HELPER = Address{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0x33} };

fn makeBlockInfo() BlockInfo {
    return .{
        .chain_id = 1,
        .number = 20_000_000,
        .timestamp = 1_700_000_000,
        .difficulty = 0,
        .prev_randao = @as([32]u8, @splat(0)),
        .gas_limit = 30_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 0,
        .blob_base_fee = 1,
        .blob_versioned_hashes = &.{},
    };
}

fn makeTxContext(gas_limit: u64) TransactionContext {
    return .{
        .gas_limit = gas_limit,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };
}

fn appendPush32(out: *std.ArrayList(u8), allocator: std.mem.Allocator, val: u256) !void {
    try out.append(allocator, 0x7f);
    var bytes: [32]u8 = undefined;
    std.mem.writeInt(u256, &bytes, val, .big);
    try out.appendSlice(allocator, &bytes);
}

fn appendPush1(out: *std.ArrayList(u8), allocator: std.mem.Allocator, val: u8) !void {
    try out.appendSlice(allocator, &.{ 0x60, val });
}

fn appendPush2(out: *std.ArrayList(u8), allocator: std.mem.Allocator, val: u16) !void {
    try out.appendSlice(allocator, &.{ 0x61, @intCast(val >> 8), @intCast(val & 0xff) });
}

fn readU64Le(bytes: []const u8, offset: usize) u64 {
    var buf: [8]u8 = @splat(0);
    if (offset < bytes.len) {
        const n = @min(8, bytes.len - offset);
        @memcpy(buf[0..n], bytes[offset .. offset + n]);
    }
    return std.mem.readInt(u64, &buf, .little);
}

fn readU256Be(bytes: []const u8, offset: usize) u256 {
    var buf: [32]u8 = @splat(0);
    if (offset < bytes.len) {
        const n = @min(32, bytes.len - offset);
        @memcpy(buf[32 - n ..], bytes[offset .. offset + n]);
    }
    return std.mem.readInt(u256, &buf, .big);
}

// ============================================================================
// 1. Dispatch single-pass vs two-pass equivalence + validate + pretty_print
// ============================================================================

const FusedFrame = CancunFused.Frame;
const FusedBytecode = evm.Bytecode(.{
    .max_bytecode_size = FusedFrame.config.max_bytecode_size,
    .max_initcode_size = FusedFrame.config.max_initcode_size,
    .fusions_enabled = true,
    .hardfork = FusedFrame.config.hardfork,
});

fn expectSameDispatchSchedule(a: *const FusedFrame.Dispatch.DispatchSchedule, b: *const FusedFrame.Dispatch.DispatchSchedule) !void {
    try std.testing.expectEqual(a.items.len, b.items.len);
    const a_base = @intFromPtr(a.items.ptr);
    const b_base = @intFromPtr(b.items.ptr);
    const item_size = @sizeOf(FusedFrame.Dispatch.Item);

    for (a.items, b.items) |ia, ib| {
        if (comptime FusedFrame.Dispatch.item_tagged) {
            try std.testing.expectEqual(std.meta.activeTag(ia), std.meta.activeTag(ib));
            switch (ia) {
                .opcode_handler => try std.testing.expectEqual(ia.opcode_handler, ib.opcode_handler),
                .jump_dest => try std.testing.expectEqual(ia.jump_dest, ib.jump_dest),
                .push_inline => try std.testing.expectEqual(ia.push_inline, ib.push_inline),
                .pc => try std.testing.expectEqual(ia.pc, ib.pc),
                .first_block_gas => try std.testing.expectEqual(ia.first_block_gas, ib.first_block_gas),
                .jump_static => {
                    const a_ptr = @intFromPtr(ia.jump_static.dispatch);
                    const b_ptr = @intFromPtr(ib.jump_static.dispatch);
                    try std.testing.expectEqual((a_ptr - a_base) / item_size, (b_ptr - b_base) / item_size);
                },
            }
        }
    }
}

/// Fuzz `DispatchSchedule.initFromCode` vs `DispatchSchedule.init` equivalence,
/// `validate()`, and `dispatch_pretty_print.getDebugInfo` / `pretty_print`.
pub fn fuzzDispatchSingleVsTwoPass(_: void, input: []const u8) anyerror!void {
    const allocator = fuzz_alloc.get();
    const code = input[0..@min(input.len, 256)];

    var bc = try FusedBytecode.init(allocator, code);
    defer bc.deinit();

    var two_pass = try FusedFrame.Dispatch.DispatchSchedule.init(allocator, &bc, &FusedFrame.opcode_handlers, null);
    defer two_pass.deinit();

    var single_pass = try FusedFrame.Dispatch.initFromCode(FusedBytecode, allocator, code, &FusedFrame.opcode_handlers);
    defer single_pass.deinit();

    try expectSameDispatchSchedule(&two_pass, &single_pass);
    try std.testing.expect(two_pass.validate());
    try std.testing.expect(single_pass.validate());

    var debug_info = try evm.dispatch_pretty_print.getDebugInfo(
        allocator,
        two_pass.items,
        &bc,
        FusedFrame,
        FusedFrame.Dispatch.Item,
    );
    defer debug_info.deinit();

    const formatted = try evm.dispatch_pretty_print.pretty_print(
        allocator,
        two_pass.items,
        &bc,
        FusedFrame,
        FusedFrame.Dispatch.Item,
    );
    defer allocator.free(formatted);
    try std.testing.expect(formatted.len > 0);
}

// ============================================================================
// 2. JumpTable parameterized across PcType in {u8, u12, u16, u32}
// ============================================================================

fn runJumpTableForWidth(comptime Pc: type, allocator: std.mem.Allocator, bytes: []const u8) !void {
    if (bytes.len < 2) return;
    const MockFrame = struct {
        pub const PcType = Pc;
    };
    const MockDispatch = struct {
        cursor: [*]const u64,
    };
    const Table = evm.dispatch_jump_table.JumpTable(MockFrame, MockDispatch);

    // Check bucketCapacityChecked edge cases including overflow rejection.
    try std.testing.expectEqual(@as(usize, 0), try Table.bucketCapacityChecked(0));
    try std.testing.expectError(error.OutOfMemory, Table.bucketCapacityChecked(std.math.maxInt(usize)));
    try std.testing.expectError(error.OutOfMemory, Table.bucketCapacityChecked(std.math.maxInt(usize) - 1));

    const max_entries: usize = @as(usize, bytes[0] % 48);
    const cap = try Table.bucketCapacityChecked(max_entries);
    if (max_entries > 0) {
        try std.testing.expect(std.math.isPowerOfTwo(cap));
        try std.testing.expect(cap >= max_entries + max_entries / 2 + 1);
    }

    const schedule_len: usize = @max(max_entries * 2 + 8, 16);
    const schedule = try allocator.alloc(u64, schedule_len);
    defer allocator.free(schedule);
    @memset(schedule, 0);

    var table = try Table.create(allocator, max_entries, schedule.ptr);
    defer table.deinit(allocator);

    var ref = std.AutoHashMap(Pc, u32).init(allocator);
    defer ref.deinit();

    var idx: usize = 1;
    var next_offset: u32 = 0;
    while (idx + 5 <= bytes.len) : (idx += 5) {
        const op = bytes[idx] % 4;
        const raw = std.mem.readInt(u32, bytes[idx + 1 ..][0..4], .little);
        const pc: Pc = @truncate(raw);
        switch (op) {
            0, 1 => {
                const offset: usize = next_offset % schedule_len;
                next_offset +%= 1;
                if (@as(u32, pc) >= Table.EMPTY_PC) {
                    try std.testing.expectError(Table.Error.JumpDestOutOfRange, table.insert(pc, offset));
                } else if (table.count() + 1 >= table.buckets.len) {
                    try std.testing.expectError(Table.Error.JumpTableFull, table.insert(pc, offset));
                } else if (ref.contains(pc)) {
                    try std.testing.expectError(Table.Error.DuplicateJumpDest, table.insert(pc, offset));
                } else {
                    try table.insert(pc, offset);
                    try ref.put(pc, @intCast(offset));
                }
            },
            2 => {
                const expected = ref.get(pc);
                try std.testing.expectEqual(expected, table.findOffset(pc));
                const target = table.findJumpTarget(pc);
                if (expected) |off| {
                    try std.testing.expect(target != null);
                    try std.testing.expectEqual(@intFromPtr(schedule.ptr + off), @intFromPtr(target.?.cursor));
                } else {
                    try std.testing.expect(target == null);
                }
            },
            else => {
                if (ref.get(pc)) |off| {
                    const found_pc = table.findPc(.{ .cursor = schedule.ptr + off });
                    try std.testing.expect(found_pc != null);
                    try std.testing.expectEqual(@as(?u32, off), ref.get(found_pc.?));
                }
            },
        }
    }

    try std.testing.expectEqual(ref.count(), table.count());
    var it = ref.iterator();
    while (it.next()) |entry| {
        const pc = entry.key_ptr.*;
        const off = entry.value_ptr.*;
        try std.testing.expectEqual(@as(?u32, off), table.findOffset(pc));
        const rev = table.findPc(.{ .cursor = schedule.ptr + off });
        try std.testing.expect(rev != null);
        try std.testing.expectEqual(@as(?u32, off), ref.get(rev.?));
    }
}

/// Parameterized model fuzz of `JumpTable` across `PcType in {u8, u12, u16, u32}`.
pub fn fuzzJumpTableAllPcWidths(_: void, input: []const u8) anyerror!void {
    if (input.len < 3) return;
    const allocator = fuzz_alloc.get();
    switch (input[0] % 4) {
        0 => try runJumpTableForWidth(u8, allocator, input[1..]),
        1 => try runJumpTableForWidth(u12, allocator, input[1..]),
        2 => try runJumpTableForWidth(u16, allocator, input[1..]),
        else => try runJumpTableForWidth(u32, allocator, input[1..]),
    }
}

// ============================================================================
// 3. Stateful model fuzzer of Native.StackView against flat [1024]u256 stack
// ============================================================================

/// Stateful model fuzzer of `Native.StackView` (`init`, `push_unsafe`, `pop_unsafe`,
/// `dup_n_unsafe`, `swap_n_unsafe`, `binary_op_unsafe`, `spill`, `flush`).
pub fn fuzzStackViewAbiModel(_: void, input: []const u8) anyerror!void {
    const ModelStack = struct {
        pub const stack_capacity: usize = 1024;
        buf_ptr: [*]u256,
        stack_ptr: [*]u256,
    };
    const ModelDispatch = struct {
        pub const Item = u64;
        pub const UnifiedOpcode = enum(u8) { STOP = 0 };
    };
    const ModelEvm = struct {
        pub const tracing_enabled = false;
    };
    const ModelFrame = struct {
        pub const WordType = u256;
        pub const GasType = i64;
        pub const Stack = ModelStack;
        pub const Dispatch = ModelDispatch;
        pub const Evm = ModelEvm;
        stack: ModelStack,
        gas_remaining: i64,
    };
    const N = evm.handler_abi.Native(ModelFrame);
    const guard: u256 = 0x55aa_ff00_1234_5678_9abc_def0_cafe_babe;

    var words: [ModelStack.stack_capacity + 3]u256 = @splat(guard);
    const buf: [*]u256 = words[1 .. ModelStack.stack_capacity + 2];
    const sentinel = buf + ModelStack.stack_capacity;
    sentinel[0] = 0;

    var frame = ModelFrame{
        .stack = .{ .buf_ptr = buf, .stack_ptr = sentinel },
        .gas_remaining = 1_000_000,
    };
    var view = N.StackView.init(frame.stack.stack_ptr, 0xdeadbeef, 0, 0, 0);

    var ref: [ModelStack.stack_capacity]u256 = @splat(0);
    var ref_len: usize = 0;

    var i: usize = 0;
    while (i < input.len) : (i += 1) {
        const b = input[i];
        switch (b % 7) {
            0 => { // push_unsafe
                if (ref_len < ModelStack.stack_capacity) {
                    const val: u256 = (@as(u256, readU64Le(input, i + 1)) << 192) |
                        (@as(u256, b) << 64) | @as(u256, i);
                    view.push_unsafe(val);
                    ref[ref_len] = val;
                    ref_len += 1;
                }
            },
            1 => { // pop_unsafe
                if (ref_len > 0) {
                    const got = view.pop_unsafe();
                    ref_len -= 1;
                    try std.testing.expectEqual(ref[ref_len], got);
                }
            },
            2 => { // dup_n_unsafe (1..16)
                const n: u8 = (b >> 4) + 1;
                if (ref_len >= n and ref_len < ModelStack.stack_capacity) {
                    view.dup_n_unsafe(n);
                    ref[ref_len] = ref[ref_len - n];
                    ref_len += 1;
                }
            },
            3 => { // swap_n_unsafe (1..16)
                const n: u8 = (b >> 4) + 1;
                if (ref_len > n) {
                    view.swap_n_unsafe(n);
                    const top_idx = ref_len - 1;
                    const swap_idx = ref_len - 1 - n;
                    const tmp = ref[top_idx];
                    ref[top_idx] = ref[swap_idx];
                    ref[swap_idx] = tmp;
                }
            },
            4 => { // binary_op_unsafe
                if (ref_len >= 2) {
                    const op_fn = struct {
                        fn combine(top: u256, second: u256) u256 {
                            return (top +% second) ^ (top -% second);
                        }
                    }.combine;
                    view.binary_op_unsafe(op_fn);
                    const top = ref[ref_len - 1];
                    const second = ref[ref_len - 2];
                    ref[ref_len - 2] = op_fn(top, second);
                    ref_len -= 1;
                }
            },
            5 => { // spill + reload roundtrip via toLimbs / fromLimbs
                const limbs = evm.handler_abi.toLimbs(u256, view.tos);
                try std.testing.expectEqual(view.tos, evm.handler_abi.fromLimbs(u256, limbs[0], limbs[1], limbs[2], limbs[3]));
                var tmp_slot: u256 = 0;
                evm.handler_abi.spill(u256, &tmp_slot, view.tos);
                try std.testing.expectEqual(view.tos, tmp_slot);
            },
            else => { // flush + verify entire stack memory matches ref[0..ref_len]
                const new_gas: i64 = @as(i64, 500_000) - @as(i64, @intCast(i));
                N.flush(&frame, view, new_gas);
                try std.testing.expectEqual(new_gas, frame.gas_remaining);
                try std.testing.expectEqual(ref_len, view.size(&frame));
                for (0..ref_len) |depth| {
                    try std.testing.expectEqual(ref[ref_len - 1 - depth], frame.stack.stack_ptr[depth]);
                }
            },
        }
        try std.testing.expectEqual(ref_len, view.size(&frame));
        if (ref_len > 0) {
            try std.testing.expectEqual(ref[ref_len - 1], view.peek_unsafe());
        }
        try std.testing.expectEqual(guard, words[0]);
        try std.testing.expectEqual(guard, words[ModelStack.stack_capacity + 2]);
    }

    N.flush(&frame, view, 12345);
    for (0..ref_len) |depth| {
        try std.testing.expectEqual(ref[ref_len - 1 - depth], frame.stack.stack_ptr[depth]);
    }
}

// ============================================================================
// 4. wide_arith vs BigInt + limb-shape-biased handlers_arithmetic differential
// ============================================================================

fn bigFromLimbs(comptime Limb: type, comptime N: usize, allocator: std.mem.Allocator, limbs: [N]Limb) !std.math.big.int.Managed {
    var acc = try std.math.big.int.Managed.initSet(allocator, 0);
    errdefer acc.deinit();
    var idx: usize = N;
    while (idx > 0) {
        idx -= 1;
        try acc.shiftLeft(&acc, @bitSizeOf(Limb));
        var part = try std.math.big.int.Managed.initSet(allocator, limbs[idx]);
        defer part.deinit();
        try acc.add(&acc, &part);
    }
    return acc;
}

fn bigToU256(val: *const std.math.big.int.Managed) !u256 {
    return val.toInt(u256);
}

const I64_EDGE_WORDS = [_]u256{
    0,
    1,
    @bitCast(@as(i256, -1)),
    @bitCast(@as(i256, std.math.minInt(i64))),
    @bitCast(@as(i256, std.math.minInt(i64) + 1)),
    @bitCast(@as(i256, std.math.maxInt(i64))),
    std.math.maxInt(u64),
    @as(u256, 1) << 64,
    (@as(u256, 1) << 255),
    (@as(u256, 1) << 255) - 1,
    std.math.maxInt(u256),
};

/// Fuzz `wide_arith` (`divWideSoft`, `divRemOpts`, `rem512By4Limbs`, `mulmod`, `addmod`)
/// against `std.math.big.int.Managed`, plus limb-shape-biased `handlers_arithmetic`
/// (`fitsI64Limbs` edges and `u64 x u256`) differential EVM fuzzing.
pub fn fuzzWideArithAndLimbFastPaths(_: void, input: []const u8) anyerror!void {
    if (input.len < 8) return;
    const allocator = fuzz_alloc.get();

    // 4a. divWideSoft against native u128 division
    {
        const raw_hi = readU64Le(input, 0);
        const lo = readU64Le(input, 8);
        const raw_d = readU64Le(input, 16);
        const d: u64 = if (raw_d == 0) 1 else raw_d;
        const hi: u64 = raw_hi % d;
        var rem_got: u64 = 0;
        const q_got = wide_arith.divWideSoft(hi, lo, d, &rem_got);
        const full: u128 = (@as(u128, hi) << 64) | lo;
        try std.testing.expectEqual(@as(u64, @intCast(full / d)), q_got);
        try std.testing.expectEqual(@as(u64, @intCast(full % d)), rem_got);
    }

    // 4b. Wide(u64).divRemOpts (4/4) and Wide(u8).divRemOpts (6/3) vs BigInt
    {
        const a = readU256Be(input, 0);
        const b = readU256Be(input, 32);
        const W64 = wide_arith.Wide(u64);
        const al = wide_arith.toLimbs(a);
        const bl = wide_arith.toLimbs(b);
        var q_both: [4]u64 = @splat(0);
        const r_both = W64.divRemOpts(4, 4, true, true, al, bl, &q_both);
        var q_only: [4]u64 = @splat(0);
        _ = W64.divRemOpts(4, 4, true, false, al, bl, &q_only);
        var q_unused: [4]u64 = @splat(0);
        const r_only = W64.divRemOpts(4, 4, false, true, al, bl, &q_unused);
        try std.testing.expectEqualSlices(u64, &q_both, &q_only);
        try std.testing.expectEqualSlices(u64, &r_both, &r_only);

        if (b == 0) {
            try std.testing.expectEqual(@as(u256, 0), wide_arith.fromLimbs(q_both));
            try std.testing.expectEqual(@as(u256, 0), wide_arith.fromLimbs(r_both));
        } else {
            var ba = try std.math.big.int.Managed.initSet(allocator, a);
            defer ba.deinit();
            var bb = try std.math.big.int.Managed.initSet(allocator, b);
            defer bb.deinit();
            var bq = try std.math.big.int.Managed.init(allocator);
            defer bq.deinit();
            var br = try std.math.big.int.Managed.init(allocator);
            defer br.deinit();
            try bq.divTrunc(&br, &ba, &bb);
            try std.testing.expectEqual(try bigToU256(&bq), wide_arith.fromLimbs(q_both));
            try std.testing.expectEqual(try bigToU256(&br), wide_arith.fromLimbs(r_both));
        }

        // Wide(u8) hits Knuth Algorithm D correction paths frequently
        const W8 = wide_arith.Wide(u8);
        var u8_num: [6]u8 = @splat(0);
        var u8_den: [3]u8 = @splat(0);
        for (0..6) |k| u8_num[k] = input[k % input.len];
        for (0..3) |k| u8_den[k] = input[(k + 6) % input.len];
        var q8: [6]u8 = @splat(0);
        const r8 = W8.divRemOpts(6, 3, true, true, u8_num, u8_den, &q8);
        var bu = try bigFromLimbs(u8, 6, allocator, u8_num);
        defer bu.deinit();
        var bv = try bigFromLimbs(u8, 3, allocator, u8_den);
        defer bv.deinit();
        if (bv.eqlZero()) {
            try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 0, 0, 0, 0 }, &q8);
            try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 0 }, &r8);
        } else {
            var bq8 = try std.math.big.int.Managed.init(allocator);
            defer bq8.deinit();
            var br8 = try std.math.big.int.Managed.init(allocator);
            defer br8.deinit();
            try bq8.divTrunc(&br8, &bu, &bv);
            var got_q8 = try bigFromLimbs(u8, 6, allocator, q8);
            defer got_q8.deinit();
            var got_r8 = try bigFromLimbs(u8, 3, allocator, r8);
            defer got_r8.deinit();
            try std.testing.expect(bq8.eql(got_q8));
            try std.testing.expect(br8.eql(got_r8));
        }
    }

    // 4c. rem512By4Limbs, mulmod (including maxInt(u256) carry-fold & 2^k bitmask), and addmod vs BigInt
    {
        const a = readU256Be(input, 0);
        const b = readU256Be(input, 32);
        const m_sel = input[0] % 6;
        const modulus: u256 = switch (m_sel) {
            0 => std.math.maxInt(u256), // carry-fold fast path
            1 => @as(u256, 1) << input[1], // 2^k bitmask fast path
            2 => 0,
            3 => 1,
            4 => readU256Be(input, 64) | (@as(u256, 1) << 192), // guaranteed 4-limb modulus
            else => readU256Be(input, 64),
        };

        var ba = try std.math.big.int.Managed.initSet(allocator, a);
        defer ba.deinit();
        var bb = try std.math.big.int.Managed.initSet(allocator, b);
        defer bb.deinit();
        var bm = try std.math.big.int.Managed.initSet(allocator, modulus);
        defer bm.deinit();

        // addmod
        const got_addmod = wide_arith.addmod(a, b, modulus);
        if (modulus == 0) {
            try std.testing.expectEqual(@as(u256, 0), got_addmod);
        } else {
            var sum = try std.math.big.int.Managed.init(allocator);
            defer sum.deinit();
            try sum.add(&ba, &bb);
            var q = try std.math.big.int.Managed.init(allocator);
            defer q.deinit();
            var r = try std.math.big.int.Managed.init(allocator);
            defer r.deinit();
            try q.divTrunc(&r, &sum, &bm);
            try std.testing.expectEqual(try bigToU256(&r), got_addmod);
        }

        // mulmod
        const got_mulmod = wide_arith.mulmod(a, b, modulus);
        if (modulus == 0) {
            try std.testing.expectEqual(@as(u256, 0), got_mulmod);
        } else {
            var prod = try std.math.big.int.Managed.init(allocator);
            defer prod.deinit();
            try prod.mul(&ba, &bb);
            var q = try std.math.big.int.Managed.init(allocator);
            defer q.deinit();
            var r = try std.math.big.int.Managed.init(allocator);
            defer r.deinit();
            try q.divTrunc(&r, &prod, &bm);
            try std.testing.expectEqual(try bigToU256(&r), got_mulmod);
        }

        // Direct rem512By4Limbs check whenever modulus has a non-zero top limb
        const v_limbs = wide_arith.toLimbs(modulus | (@as(u256, 1) << 192));
        var u_limbs: [8]u64 = undefined;
        for (0..8) |k| u_limbs[k] = readU64Le(input, (k * 7) % input.len);
        const got_rem512 = wide_arith.rem512By4Limbs(u_limbs, v_limbs);
        var bu512 = try bigFromLimbs(u64, 8, allocator, u_limbs);
        defer bu512.deinit();
        var bv256 = try bigFromLimbs(u64, 4, allocator, v_limbs);
        defer bv256.deinit();
        var q512 = try std.math.big.int.Managed.init(allocator);
        defer q512.deinit();
        var r512 = try std.math.big.int.Managed.init(allocator);
        defer r512.deinit();
        try q512.divTrunc(&r512, &bu512, &bv256);
        try std.testing.expectEqual(try bigToU256(&r512), got_rem512);
    }

    // 4d. Limb-shape-biased handlers_arithmetic differential EVM fuzzing (MUL/SDIV/SMOD/DIV/MOD)
    {
        const lhs: u256 = if ((input[0] & 1) == 0)
            I64_EDGE_WORDS[input[1] % I64_EDGE_WORDS.len]
        else
            readU256Be(input, 2);
        const rhs: u256 = if ((input[0] & 2) == 0)
            I64_EDGE_WORDS[input[2] % I64_EDGE_WORDS.len]
        else
            readU256Be(input, 10);

        const ops = [_]u8{ 0x02, 0x04, 0x05, 0x06, 0x07 }; // MUL, DIV, SDIV, MOD, SMOD
        const op = ops[input[3] % ops.len];

        var code = std.ArrayList(u8).empty;
        defer code.deinit(allocator);
        try appendPush32(&code, allocator, rhs);
        try appendPush32(&code, allocator, lhs);
        try code.appendSlice(allocator, &.{ op, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3 });

        const gas: u64 = 100_000;
        var db1 = Database.init(allocator);
        defer db1.deinit();
        try db1.set_account(TARGET.bytes, .{ .balance = 0, .nonce = 1, .code_hash = try db1.set_code(code.items), .storage_root = @splat(0) });
        var vm1 = try CancunFused.init(allocator, &db1, makeBlockInfo(), makeTxContext(gas), 0, CALLER);
        defer vm1.deinit();
        var r1 = vm1.call(.{ .call = .{ .caller = CALLER, .to = TARGET, .value = 0, .input = &.{}, .gas = gas } });
        defer r1.deinit(allocator);

        var db2 = Database.init(allocator);
        defer db2.deinit();
        try db2.set_account(TARGET.bytes, .{ .balance = 0, .nonce = 1, .code_hash = try db2.set_code(code.items), .storage_root = @splat(0) });
        var vm2 = try CancunPlain.init(allocator, &db2, makeBlockInfo(), makeTxContext(gas), 0, CALLER);
        defer vm2.deinit();
        var r2 = vm2.call(.{ .call = .{ .caller = CALLER, .to = TARGET, .value = 0, .input = &.{}, .gas = gas } });
        defer r2.deinit(allocator);

        const minimal = try MinimalEvm.initPtr(allocator);
        defer minimal.deinitPtr(allocator);
        minimal.setHardfork(.CANCUN);
        try minimal.setCode(TARGET, code.items);
        const r3 = try minimal.execute(code.items, @intCast(gas), CALLER, TARGET, 0, &.{});

        try std.testing.expectEqual(r1.success, r2.success);
        try std.testing.expectEqual(r1.gas_left, r2.gas_left);
        try std.testing.expectEqualSlices(u8, r1.output, r2.output);
        try std.testing.expectEqual(r1.success, r3.success);
        try std.testing.expectEqual(r1.gas_left, r3.gas_left);
        try std.testing.expectEqualSlices(u8, r1.output, r3.output);
    }
}

// ============================================================================
// 5. address_utils roundtrip + EXTCODEHASH differential (incl. EIP-7702)
// ============================================================================

/// Fuzz `address_utils.toWord`/`fromWord` roundtrip + `EXTCODEHASH` across
/// nonexistent, dead, EOA, contract, and EIP-7702 delegated accounts.
pub fn fuzzAddressUtilsAndExtcodehash(_: void, input: []const u8) anyerror!void {
    if (input.len < 4) return;
    const allocator = fuzz_alloc.get();

    // 5a. address_utils roundtrip and upper-bit masking
    var addr_bytes: [20]u8 = @splat(0);
    const n = @min(20, input.len);
    @memcpy(addr_bytes[0..n], input[0..n]);
    const addr = Address{ .bytes = addr_bytes };
    const word = address_utils.toWord(u256, addr);
    try std.testing.expectEqualSlices(u8, &addr.bytes, &address_utils.fromWord(u256, word).bytes);
    const upper: u256 = @as(u256, readU64Le(input, 0)) << 160;
    try std.testing.expectEqualSlices(u8, &addr.bytes, &address_utils.fromWord(u256, word | upper).bytes);
    try std.testing.expectEqualSlices(u8, &addr.bytes, &address_utils.fromWord(u160, address_utils.toWord(u160, addr)).bytes);

    // 5b. EXTCODEHASH differential across 5 account archetypes
    const probe_addr = Address{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0x55} };
    const delegate_target = Address{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0x77} };
    const eip7702_code: [23]u8 = [_]u8{ 0xef, 0x01, 0x00 } ++ delegate_target.bytes;
    const sample_contract_code = [_]u8{ 0x60, 0x2a, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3 };

    var code = std.ArrayList(u8).empty;
    defer code.deinit(allocator);
    // PUSH20 probe_addr; EXTCODEHASH; PUSH1 0; MSTORE; PUSH1 32; PUSH1 0; RETURN
    try code.append(allocator, 0x73);
    try code.appendSlice(allocator, &probe_addr.bytes);
    try code.appendSlice(allocator, &.{ 0x3f, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3 });

    const kind = input[0] % 5;
    const gas: u64 = 100_000;

    const setupDb = struct {
        fn populate(db: *Database, prog: []const u8, k: u8, del_code: []const u8, ctr_code: []const u8) !void {
            try db.set_account(TARGET.bytes, .{ .balance = 0, .nonce = 1, .code_hash = try db.set_code(prog), .storage_root = @splat(0) });
            switch (k) {
                0 => {}, // nonexistent
                1 => try db.set_account(probe_addr.bytes, .{ .balance = 0, .nonce = 0, .code_hash = @splat(0), .storage_root = @splat(0) }), // dead/empty
                2 => try db.set_account(probe_addr.bytes, .{ .balance = 1000, .nonce = 1, .code_hash = @splat(0), .storage_root = @splat(0) }), // EOA
                3 => try db.set_account(probe_addr.bytes, .{ .balance = 0, .nonce = 1, .code_hash = try db.set_code(ctr_code), .storage_root = @splat(0) }), // contract
                else => { // EIP-7702 delegated account
                    try db.set_account(probe_addr.bytes, .{ .balance = 1, .nonce = 1, .code_hash = try db.set_code(del_code), .storage_root = @splat(0) });
                    try db.set_account(delegate_target.bytes, .{ .balance = 0, .nonce = 1, .code_hash = try db.set_code(ctr_code), .storage_root = @splat(0) });
                },
            }
        }
    }.populate;

    var db1 = Database.init(allocator);
    defer db1.deinit();
    try setupDb(&db1, code.items, kind, &eip7702_code, &sample_contract_code);
    var vm1 = try PragueFused.init(allocator, &db1, makeBlockInfo(), makeTxContext(gas), 0, CALLER);
    defer vm1.deinit();
    var r1 = vm1.call(.{ .call = .{ .caller = CALLER, .to = TARGET, .value = 0, .input = &.{}, .gas = gas } });
    defer r1.deinit(allocator);

    var db2 = Database.init(allocator);
    defer db2.deinit();
    try setupDb(&db2, code.items, kind, &eip7702_code, &sample_contract_code);
    var vm2 = try PraguePlain.init(allocator, &db2, makeBlockInfo(), makeTxContext(gas), 0, CALLER);
    defer vm2.deinit();
    var r2 = vm2.call(.{ .call = .{ .caller = CALLER, .to = TARGET, .value = 0, .input = &.{}, .gas = gas } });
    defer r2.deinit(allocator);

    try std.testing.expectEqual(r1.success, r2.success);
    try std.testing.expectEqual(r1.gas_left, r2.gas_left);
    try std.testing.expectEqualSlices(u8, r1.output, r2.output);

    const minimal = try MinimalEvm.initPtr(allocator);
    defer minimal.deinitPtr(allocator);
    minimal.setHardfork(.PRAGUE);
    try minimal.setCode(TARGET, code.items);
    switch (kind) {
        0 => {},
        1 => {}, // empty/dead account has EXTCODEHASH == 0
        2 => try minimal.setBalance(probe_addr, 1000),
        3 => try minimal.setCode(probe_addr, &sample_contract_code),
        else => {
            try minimal.setBalance(probe_addr, 1);
            try minimal.setCode(probe_addr, &eip7702_code);
            try minimal.setCode(delegate_target, &sample_contract_code);
        },
    }
    const r3 = try minimal.execute(code.items, @intCast(gas), CALLER, TARGET, 0, &.{});
    try std.testing.expectEqual(r1.success, r3.success);
    try std.testing.expectEqualSlices(u8, r1.output, r3.output);
}

// ============================================================================
// 6. keccak_cache + EVM parity + LOG0..LOG4 static/OOG/flat-memory differential
// ============================================================================

/// Fuzz `keccak_cache` for lengths `0..128` (especially `31..33`, `63..65`, `86..88`)
/// + EVM parity (`enable_keccak_cache` true vs false) + `LOG0..LOG4` differential fuzzing.
pub fn fuzzKeccakCacheAndNativeLog(_: void, input: []const u8) anyerror!void {
    if (input.len < 4) return;
    const allocator = fuzz_alloc.get();

    // 6a. Direct keccak_cache differential across boundary lengths & mutations
    const edge_lens = [_]usize{ 0, 1, 31, 32, 33, 63, 64, 65, 86, 87, 88, 128 };
    var buf: [128]u8 = @splat(0);
    for (&buf, 0..) |*slot, idx| {
        slot.* = input[idx % input.len] ^ @as(u8, @truncate(idx *% 29));
    }
    for (edge_lens) |len| {
        const slice = buf[0..len];
        const expected = crypto.keccak_fast.keccak256Word(slice);
        // Miss then hit
        try std.testing.expectEqual(expected, keccak_cache.keccak256Word(slice));
        try std.testing.expectEqual(expected, keccak_cache.keccak256Word(slice));
        if (len > 0) {
            // Mutate last byte to detect any stale hit / collision bug
            buf[len - 1] ^= 0x01;
            const mutated_expected = crypto.keccak_fast.keccak256Word(buf[0..len]);
            try std.testing.expectEqual(mutated_expected, keccak_cache.keccak256Word(buf[0..len]));
            try std.testing.expectEqual(mutated_expected, keccak_cache.keccak256Word(buf[0..len]));
            buf[len - 1] ^= 0x01;
        }
    }

    // 6b. EVM KECCAK256 parity between enable_keccak_cache = true and false
    {
        const sz: u8 = @intCast(edge_lens[input[0] % edge_lens.len]);
        var code = std.ArrayList(u8).empty;
        defer code.deinit(allocator);
        // Write 32 bytes into memory, then hash `sz` bytes twice (miss + hit) and XOR results.
        try appendPush32(&code, allocator, readU256Be(input, 1));
        try code.appendSlice(allocator, &.{ 0x60, 0x00, 0x52 }); // MSTORE(0)
        try code.appendSlice(allocator, &.{ 0x60, sz, 0x60, 0x00, 0x20 }); // KECCAK256(0, sz)
        try code.appendSlice(allocator, &.{ 0x60, sz, 0x60, 0x00, 0x20 }); // KECCAK256(0, sz)
        try code.appendSlice(allocator, &.{ 0x01, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3 });

        const gas: u64 = 100_000;
        var db1 = Database.init(allocator);
        defer db1.deinit();
        try db1.set_account(TARGET.bytes, .{ .balance = 0, .nonce = 1, .code_hash = try db1.set_code(code.items), .storage_root = @splat(0) });
        var vm1 = try CancunKeccakCached.init(allocator, &db1, makeBlockInfo(), makeTxContext(gas), 0, CALLER);
        defer vm1.deinit();
        var r1 = vm1.call(.{ .call = .{ .caller = CALLER, .to = TARGET, .value = 0, .input = &.{}, .gas = gas } });
        defer r1.deinit(allocator);

        var db2 = Database.init(allocator);
        defer db2.deinit();
        try db2.set_account(TARGET.bytes, .{ .balance = 0, .nonce = 1, .code_hash = try db2.set_code(code.items), .storage_root = @splat(0) });
        var vm2 = try CancunKeccakUncached.init(allocator, &db2, makeBlockInfo(), makeTxContext(gas), 0, CALLER);
        defer vm2.deinit();
        var r2 = vm2.call(.{ .call = .{ .caller = CALLER, .to = TARGET, .value = 0, .input = &.{}, .gas = gas } });
        defer r2.deinit(allocator);

        try std.testing.expectEqual(r1.success, r2.success);
        try std.testing.expectEqual(r1.gas_left, r2.gas_left);
        try std.testing.expectEqualSlices(u8, r1.output, r2.output);
    }

    // 6c. LOG0..LOG4 static / OOG / flat-memory differential
    {
        const topic_count: u8 = input[1] % 5; // 0..4
        const log_size: u8 = input[2] & 0x7f;
        const log_offset: u8 = input[3] & 0x3f;
        const is_static = (input[0] & 0x80) != 0;
        const tight_gas: u64 = switch (input[0] & 0x03) {
            0 => 21_400, // OOG during LOG
            1 => 22_000,
            2 => 25_000,
            else => 100_000,
        };

        var code = std.ArrayList(u8).empty;
        defer code.deinit(allocator);
        try appendPush32(&code, allocator, readU256Be(input, 0));
        try code.appendSlice(allocator, &.{ 0x60, 0x00, 0x52 }); // MSTORE(0)
        // Push topics (bottom of stack for LOG), then size, then offset (top)
        for (0..topic_count) |t| {
            try appendPush1(&code, allocator, @intCast(t + 0x10));
        }
        try appendPush1(&code, allocator, log_size);
        try appendPush1(&code, allocator, log_offset);
        try code.append(allocator, 0xa0 + topic_count); // LOG0..LOG4
        try code.append(allocator, 0x00); // STOP

        const params: evm.CallParams = if (is_static)
            .{ .staticcall = .{ .caller = CALLER, .to = TARGET, .input = &.{}, .gas = tight_gas } }
        else
            .{ .call = .{ .caller = CALLER, .to = TARGET, .value = 0, .input = &.{}, .gas = tight_gas } };

        var db1 = Database.init(allocator);
        defer db1.deinit();
        try db1.set_account(TARGET.bytes, .{ .balance = 0, .nonce = 1, .code_hash = try db1.set_code(code.items), .storage_root = @splat(0) });
        var vm1 = try CancunFused.init(allocator, &db1, makeBlockInfo(), makeTxContext(tight_gas), 0, CALLER);
        defer vm1.deinit();
        var r1 = vm1.call(params);
        defer r1.deinit(allocator);

        var db2 = Database.init(allocator);
        defer db2.deinit();
        try db2.set_account(TARGET.bytes, .{ .balance = 0, .nonce = 1, .code_hash = try db2.set_code(code.items), .storage_root = @splat(0) });
        var vm2 = try CancunPlain.init(allocator, &db2, makeBlockInfo(), makeTxContext(tight_gas), 0, CALLER);
        defer vm2.deinit();
        var r2 = vm2.call(params);
        defer r2.deinit(allocator);

        if (is_static) {
            try std.testing.expect(!r1.success);
        }
        try std.testing.expectEqual(r1.success, r2.success);
        try std.testing.expectEqual(r1.gas_left, r2.gas_left);
        try std.testing.expectEqual(r1.logs.len, r2.logs.len);
        for (r1.logs, r2.logs) |l1, l2| {
            try std.testing.expectEqualSlices(u256, l1.topics, l2.topics);
            try std.testing.expectEqualSlices(u8, l1.data, l2.data);
        }
    }

    // 6d. Nested CALL + LOG0..LOG4 + REVERT/STOP flat StoredLog rollback differential vs MinimalEvm
    if (input.len >= 8) {
        const parent_topics: u8 = input[4] % 5;
        const child_topics: u8 = input[5] % 5;
        const parent_data_len: u8 = input[6] & 0x3f;
        const child_data_len: u8 = input[7] & 0x3f;
        const child_reverts = (input[4] & 0x80) != 0;

        var child = std.ArrayList(u8).empty;
        defer child.deinit(allocator);
        try appendPush32(&child, allocator, readU256Be(input, 2));
        try child.appendSlice(allocator, &.{ 0x60, 0x00, 0x52 });
        for (0..child_topics) |t| try appendPush1(&child, allocator, @intCast(0x40 + t));
        try appendPush1(&child, allocator, child_data_len);
        try appendPush1(&child, allocator, 0x00);
        try child.append(allocator, 0xa0 + child_topics);
        if (child_reverts) {
            try child.appendSlice(allocator, &.{ 0x60, 0x00, 0x60, 0x00, 0xfd }); // REVERT
        } else {
            try child.append(allocator, 0x00); // STOP
        }

        var parent = std.ArrayList(u8).empty;
        defer parent.deinit(allocator);
        try appendPush32(&parent, allocator, readU256Be(input, 0));
        try parent.appendSlice(allocator, &.{ 0x60, 0x00, 0x52 });
        // Emit log before child call
        for (0..parent_topics) |t| try appendPush1(&parent, allocator, @intCast(0x10 + t));
        try appendPush1(&parent, allocator, parent_data_len);
        try appendPush1(&parent, allocator, 0x00);
        try parent.append(allocator, 0xa0 + parent_topics);
        // CALL(50_000, HELPER, 0, 0, 0, 0, 0)
        try parent.appendSlice(allocator, &.{ 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x60, 0x00 });
        try parent.append(allocator, 0x73);
        try parent.appendSlice(allocator, &HELPER.bytes);
        try appendPush32(&parent, allocator, 50_000);
        try parent.appendSlice(allocator, &.{ 0xf1, 0x50 }); // CALL; POP
        // Emit log after child call (tests flat buffer reuse after rollback)
        for (0..parent_topics) |t| try appendPush1(&parent, allocator, @intCast(0x80 + t));
        try appendPush1(&parent, allocator, parent_data_len);
        try appendPush1(&parent, allocator, 0x00);
        try parent.append(allocator, 0xa0 + parent_topics);
        try parent.append(allocator, 0x00); // STOP

        const gas: u64 = 200_000;
        var db1 = Database.init(allocator);
        defer db1.deinit();
        try db1.set_account(TARGET.bytes, .{ .balance = 0, .nonce = 1, .code_hash = try db1.set_code(parent.items), .storage_root = @splat(0) });
        try db1.set_account(HELPER.bytes, .{ .balance = 0, .nonce = 1, .code_hash = try db1.set_code(child.items), .storage_root = @splat(0) });
        var vm1 = try CancunFused.init(allocator, &db1, makeBlockInfo(), makeTxContext(gas), 0, CALLER);
        defer vm1.deinit();
        var r1 = vm1.call(.{ .call = .{ .caller = CALLER, .to = TARGET, .value = 0, .input = &.{}, .gas = gas } });
        defer r1.deinit(allocator);

        var db2 = Database.init(allocator);
        defer db2.deinit();
        try db2.set_account(TARGET.bytes, .{ .balance = 0, .nonce = 1, .code_hash = try db2.set_code(parent.items), .storage_root = @splat(0) });
        try db2.set_account(HELPER.bytes, .{ .balance = 0, .nonce = 1, .code_hash = try db2.set_code(child.items), .storage_root = @splat(0) });
        var vm2 = try CancunPlain.init(allocator, &db2, makeBlockInfo(), makeTxContext(gas), 0, CALLER);
        defer vm2.deinit();
        var r2 = vm2.call(.{ .call = .{ .caller = CALLER, .to = TARGET, .value = 0, .input = &.{}, .gas = gas } });
        defer r2.deinit(allocator);

        try std.testing.expectEqual(r1.success, r2.success);
        try std.testing.expectEqual(r1.gas_left, r2.gas_left);
        try std.testing.expectEqual(r1.logs.len, r2.logs.len);
        const expected_logs: usize = if (child_reverts) 2 else 3;
        try std.testing.expectEqual(expected_logs, r1.logs.len);
        for (r1.logs, r2.logs) |l1, l2| {
            try std.testing.expectEqual(l1.address, l2.address);
            try std.testing.expectEqualSlices(u256, l1.topics, l2.topics);
            try std.testing.expectEqualSlices(u8, l1.data, l2.data);
        }
    }
}

// ============================================================================
// 7. WarmSlotEntry 64-slot colliding cache + TLOAD/TSTORE differential
// ============================================================================

/// Differential EVM fuzzing of `WarmSlotEntry` 64-slot direct-mapped cache across
/// nested `CALL`/`STATICCALL`/`REVERT` with colliding `(address, slot)` hashes,
/// plus `TLOAD`/`TSTORE` static/OOG (`99..101` gas)/revert ordering.
pub fn fuzzWarmSlotsAndTransient(_: void, input: []const u8) anyerror!void {
    if (input.len < 6) return;
    const allocator = fuzz_alloc.get();

    // Find two slots on HELPER whose warmSlotIndex collides modulo 256 (direct-mapped WarmSlotEntry index).
    const slot_a: u8 = input[0] & 0x0f;
    const idx_a = CancunFused.warmSlotIndex(HELPER.bytes, @as(u256, slot_a));
    var slot_b: u8 = slot_a +% 1;
    var probe: u16 = 0;
    while (probe < 256) : (probe += 1) {
        const cand: u8 = @truncate(slot_a +% 1 +% probe);
        if (cand != slot_a and CancunFused.warmSlotIndex(HELPER.bytes, @as(u256, cand)) == idx_a) {
            slot_b = cand;
            break;
        }
    }

    const child_reverts = (input[1] & 1) != 0;
    const use_static = (input[1] & 2) != 0;
    const transient_mode = (input[1] & 4) != 0;
    const val1: u8 = input[2];
    const val2: u8 = input[3];

    // Child bytecode: writes slot_a, slot_b (storage or transient), then either returns or reverts.
    var child = std.ArrayList(u8).empty;
    defer child.deinit(allocator);
    if (transient_mode) {
        // TSTORE(slot_a, val1); TSTORE(slot_b, val2); TLOAD(slot_a); MSTORE(0)
        try child.appendSlice(allocator, &.{ 0x60, val1, 0x60, slot_a, 0x5d });
        try child.appendSlice(allocator, &.{ 0x60, val2, 0x60, slot_b, 0x5d });
        try child.appendSlice(allocator, &.{ 0x60, slot_a, 0x5c, 0x60, 0x00, 0x52 });
    } else {
        // SSTORE(slot_a, val1); SSTORE(slot_b, val2); SLOAD(slot_a); SLOAD(slot_b); XOR; MSTORE(0)
        try child.appendSlice(allocator, &.{ 0x60, val1, 0x60, slot_a, 0x55 });
        try child.appendSlice(allocator, &.{ 0x60, val2, 0x60, slot_b, 0x55 });
        try child.appendSlice(allocator, &.{ 0x60, slot_a, 0x54, 0x60, slot_b, 0x54, 0x18, 0x60, 0x00, 0x52 });
    }
    if (child_reverts) {
        try child.appendSlice(allocator, &.{ 0x60, 0x20, 0x60, 0x00, 0xfd }); // REVERT
    } else {
        try child.appendSlice(allocator, &.{ 0x60, 0x20, 0x60, 0x00, 0xf3 }); // RETURN
    }

    // Parent bytecode: pre-warms slot_a & slot_b on TARGET, calls HELPER (CALL or STATICCALL)
    // with exact child gas (including 99..101 for TLOAD/TSTORE OOG boundary), then reads slots back.
    const child_gas: u64 = switch (input[4] % 5) {
        0 => 99,
        1 => 100,
        2 => 101,
        3 => 5_000,
        else => 80_000,
    };
    var parent = std.ArrayList(u8).empty;
    defer parent.deinit(allocator);
    if (transient_mode) {
        try parent.appendSlice(allocator, &.{ 0x60, 0xaa, 0x60, slot_a, 0x5d }); // TSTORE(slot_a, 0xaa)
    } else {
        try parent.appendSlice(allocator, &.{ 0x60, 0xaa, 0x60, slot_a, 0x55 }); // SSTORE(slot_a, 0xaa)
        try parent.appendSlice(allocator, &.{ 0x60, slot_b, 0x54, 0x50 }); // SLOAD(slot_b); POP
    }
    if (use_static) {
        // STATICCALL(gas, HELPER, 0, 0, 0, 32)
        try parent.appendSlice(allocator, &.{ 0x60, 0x20, 0x60, 0x00, 0x60, 0x00, 0x60, 0x00 });
        try parent.append(allocator, 0x73);
        try parent.appendSlice(allocator, &HELPER.bytes);
        try appendPush32(&parent, allocator, child_gas);
        try parent.append(allocator, 0xfa); // STATICCALL
    } else {
        // CALL(gas, HELPER, 0, 0, 0, 0, 32)
        try parent.appendSlice(allocator, &.{ 0x60, 0x20, 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x60, 0x00 });
        try parent.append(allocator, 0x73);
        try parent.appendSlice(allocator, &HELPER.bytes);
        try appendPush32(&parent, allocator, child_gas);
        try parent.append(allocator, 0xf1); // CALL
    }
    // Store call success at 0x20, and reload slot_a into 0x00, then RETURN(0, 0x40)
    try parent.appendSlice(allocator, &.{ 0x60, 0x20, 0x52 });
    if (transient_mode) {
        try parent.appendSlice(allocator, &.{ 0x60, slot_a, 0x5c, 0x60, 0x00, 0x52 });
    } else {
        try parent.appendSlice(allocator, &.{ 0x60, slot_a, 0x54, 0x60, 0x00, 0x52 });
    }
    try parent.appendSlice(allocator, &.{ 0x60, 0x40, 0x60, 0x00, 0xf3 });

    const gas: u64 = 500_000;
    var db1 = Database.init(allocator);
    defer db1.deinit();
    try db1.set_account(TARGET.bytes, .{ .balance = 0, .nonce = 1, .code_hash = try db1.set_code(parent.items), .storage_root = @splat(0) });
    try db1.set_account(HELPER.bytes, .{ .balance = 0, .nonce = 1, .code_hash = try db1.set_code(child.items), .storage_root = @splat(0) });
    var vm1 = try CancunFused.init(allocator, &db1, makeBlockInfo(), makeTxContext(gas), 0, CALLER);
    defer vm1.deinit();
    var r1 = vm1.call(.{ .call = .{ .caller = CALLER, .to = TARGET, .value = 0, .input = &.{}, .gas = gas } });
    defer r1.deinit(allocator);

    var db2 = Database.init(allocator);
    defer db2.deinit();
    try db2.set_account(TARGET.bytes, .{ .balance = 0, .nonce = 1, .code_hash = try db2.set_code(parent.items), .storage_root = @splat(0) });
    try db2.set_account(HELPER.bytes, .{ .balance = 0, .nonce = 1, .code_hash = try db2.set_code(child.items), .storage_root = @splat(0) });
    var vm2 = try CancunPlain.init(allocator, &db2, makeBlockInfo(), makeTxContext(gas), 0, CALLER);
    defer vm2.deinit();
    var r2 = vm2.call(.{ .call = .{ .caller = CALLER, .to = TARGET, .value = 0, .input = &.{}, .gas = gas } });
    defer r2.deinit(allocator);

    try std.testing.expectEqual(r1.success, r2.success);
    try std.testing.expectEqual(r1.gas_left, r2.gas_left);
    try std.testing.expectEqualSlices(u8, r1.output, r2.output);

    const minimal = try MinimalEvm.initPtr(allocator);
    defer minimal.deinitPtr(allocator);
    minimal.setHardfork(.CANCUN);
    try minimal.setCode(TARGET, parent.items);
    try minimal.setCode(HELPER, child.items);
    const r3 = try minimal.execute(parent.items, @intCast(gas), CALLER, TARGET, 0, &.{});
    try std.testing.expectEqual(r1.success, r3.success);
    try std.testing.expectEqual(r1.gas_left, r3.gas_left);
    try std.testing.expectEqualSlices(u8, r1.output, r3.output);

    // 7b. `simulate()` (overlay_active = true) with pre-populated non-zero base storage:
    // base slots cache as read-only (`writable = false`), SSTORE isolates into overlay,
    // and base storage remains untouched after simulate().
    {
        var db_sim = Database.init(allocator);
        defer db_sim.deinit();
        try db_sim.set_account(TARGET.bytes, .{ .balance = 0, .nonce = 1, .code_hash = try db_sim.set_code(parent.items), .storage_root = @splat(0) });
        try db_sim.set_account(HELPER.bytes, .{ .balance = 0, .nonce = 1, .code_hash = try db_sim.set_code(child.items), .storage_root = @splat(0) });
        const base_a: u256 = @as(u256, val1) + 1;
        const base_b: u256 = @as(u256, val2) + 1;
        try db_sim.set_storage(TARGET.bytes, slot_a, base_a);
        try db_sim.set_storage(HELPER.bytes, slot_a, base_a);
        try db_sim.set_storage(HELPER.bytes, slot_b, base_b);

        var db_ref = Database.init(allocator);
        defer db_ref.deinit();
        try db_ref.set_account(TARGET.bytes, .{ .balance = 0, .nonce = 1, .code_hash = try db_ref.set_code(parent.items), .storage_root = @splat(0) });
        try db_ref.set_account(HELPER.bytes, .{ .balance = 0, .nonce = 1, .code_hash = try db_ref.set_code(child.items), .storage_root = @splat(0) });
        try db_ref.set_storage(TARGET.bytes, slot_a, base_a);
        try db_ref.set_storage(HELPER.bytes, slot_a, base_a);
        try db_ref.set_storage(HELPER.bytes, slot_b, base_b);

        var vm_sim = try CancunFused.init(allocator, &db_sim, makeBlockInfo(), makeTxContext(gas), 0, CALLER);
        defer vm_sim.deinit();
        var r_sim = vm_sim.simulate(.{ .call = .{ .caller = CALLER, .to = TARGET, .value = 0, .input = &.{}, .gas = gas } });
        defer r_sim.deinit(allocator);

        var vm_ref = try CancunPlain.init(allocator, &db_ref, makeBlockInfo(), makeTxContext(gas), 0, CALLER);
        defer vm_ref.deinit();
        var r_ref = vm_ref.call(.{ .call = .{ .caller = CALLER, .to = TARGET, .value = 0, .input = &.{}, .gas = gas } });
        defer r_ref.deinit(allocator);

        try std.testing.expectEqual(r_ref.success, r_sim.success);
        try std.testing.expectEqual(r_ref.gas_left, r_sim.gas_left);
        try std.testing.expectEqualSlices(u8, r_ref.output, r_sim.output);
        // Base database must be 100% untouched after simulate().
        try std.testing.expectEqual(base_a, db_sim.read_storage(TARGET.bytes, slot_a));
        try std.testing.expectEqual(base_a, db_sim.read_storage(HELPER.bytes, slot_a));
        try std.testing.expectEqual(base_b, db_sim.read_storage(HELPER.bytes, slot_b));
    }
}

// ============================================================================
// 8. SlabPool, GrowingArenaAllocator, and SafetyCounter stateful model fuzzers
// ============================================================================

/// Stateful model fuzzing of `SlabPool`, `GrowingArenaAllocator`, and `SafetyCounter`.
pub fn fuzzSlabPoolAndArenaAndSafety(_: void, input: []const u8) anyerror!void {
    if (input.len < 4) return;
    const allocator = fuzz_alloc.get();

    // 8a. SlabPool stateful model (alloc across alignments & oversized slabs, resize, remap, free)
    {
        const LiveAlloc = struct {
            ptr: [*]u8,
            len: usize,
            align_bytes: usize,
            tag: u8,
        };
        var pool = SlabPool.init(allocator);
        defer pool.deinit();
        const a = pool.allocator();

        var live = std.ArrayList(LiveAlloc).empty;
        defer {
            for (live.items) |blk| {
                a.rawFree(blk.ptr[0..blk.len], std.mem.Alignment.fromByteUnits(blk.align_bytes), @returnAddress());
            }
            live.deinit(allocator);
        }

        const aligns = [_]usize{ 1, 2, 4, 8, 16, 32, 64 };
        var idx: usize = 0;
        while (idx + 2 <= input.len and idx < 96) : (idx += 2) {
            const cmd = input[idx];
            const arg = input[idx + 1];
            switch (cmd % 5) {
                0, 1 => { // alloc
                    if (live.items.len >= 32) continue;
                    const align_bytes = aligns[cmd / 5 % aligns.len];
                    const len: usize = switch (arg % 8) {
                        0 => 0,
                        1 => 1,
                        2 => 16,
                        3 => 256,
                        4 => 4096,
                        5 => 20_000,
                        6 => 600 * 1024, // dedicated oversized slab (> max_slab_size / 2)
                        else => @as(usize, arg) * 32,
                    };
                    if (a.rawAlloc(len, std.mem.Alignment.fromByteUnits(align_bytes), @returnAddress())) |ptr| {
                        try std.testing.expectEqual(@as(usize, 0), @intFromPtr(ptr) % align_bytes);
                        if (len > 0) @memset(ptr[0..len], arg);
                        try live.append(allocator, .{ .ptr = ptr, .len = len, .align_bytes = align_bytes, .tag = arg });
                    }
                },
                2 => { // resize (shrink or grow)
                    if (live.items.len == 0) continue;
                    const slot_idx = arg % live.items.len;
                    var blk = &live.items[slot_idx];
                    const new_len: usize = if ((cmd & 0x80) != 0)
                        blk.len / 2
                    else
                        blk.len + @as(usize, arg & 0x3f);
                    if (a.rawResize(blk.ptr[0..blk.len], std.mem.Alignment.fromByteUnits(blk.align_bytes), new_len, @returnAddress())) {
                        const preserved = @min(blk.len, new_len);
                        for (blk.ptr[0..preserved]) |byte| {
                            try std.testing.expectEqual(blk.tag, byte);
                        }
                        if (new_len > blk.len) @memset(blk.ptr[blk.len..new_len], blk.tag);
                        blk.len = new_len;
                    }
                },
                3 => { // remap
                    if (live.items.len == 0) continue;
                    const slot_idx = arg % live.items.len;
                    var blk = &live.items[slot_idx];
                    const new_len: usize = if ((cmd & 0x40) != 0)
                        blk.len / 2
                    else
                        blk.len + 16;
                    if (a.rawRemap(blk.ptr[0..blk.len], std.mem.Alignment.fromByteUnits(blk.align_bytes), new_len, @returnAddress())) |new_ptr| {
                        const preserved = @min(blk.len, new_len);
                        for (new_ptr[0..preserved]) |byte| {
                            try std.testing.expectEqual(blk.tag, byte);
                        }
                        if (new_len > blk.len) @memset(new_ptr[blk.len..new_len], blk.tag);
                        blk.ptr = new_ptr;
                        blk.len = new_len;
                    }
                },
                else => { // free
                    if (live.items.len == 0) continue;
                    const slot_idx = arg % live.items.len;
                    const blk = live.swapRemove(slot_idx);
                    if (blk.len > 0) {
                        try std.testing.expectEqual(blk.tag, blk.ptr[0]);
                        try std.testing.expectEqual(blk.tag, blk.ptr[blk.len - 1]);
                    }
                    a.rawFree(blk.ptr[0..blk.len], std.mem.Alignment.fromByteUnits(blk.align_bytes), @returnAddress());
                },
            }
        }

        // Free all remaining blocks and verify exact slab reclamation (zero leaked live counts).
        for (live.items) |blk| {
            a.rawFree(blk.ptr[0..blk.len], std.mem.Alignment.fromByteUnits(blk.align_bytes), @returnAddress());
        }
        live.clearRetainingCapacity();
        try std.testing.expectEqual(pool.slabs, pool.current);
        if (pool.current) |cur| {
            try std.testing.expectEqual(@as(usize, 0), cur.live);
            try std.testing.expect(cur.next == null);
        }
    }

    // 8b. GrowingArenaAllocator stateful model (lazy init, resize, free, trimToInitialCapacity, free_all)
    {
        const trim_cap: usize = 256 + (@as(usize, input[0] & 0x0f) * 64);
        const max_cap: usize = trim_cap + 512 + (@as(usize, input[1] & 0x0f) * 128);
        var arena = try GrowingArenaAllocator.initLazyWithMaxCapacity(allocator, trim_cap, max_cap);
        defer arena.deinit();
        const a = arena.allocator();

        var last_slice: ?[]u8 = null;
        var idx: usize = 2;
        while (idx < input.len and idx < 64) : (idx += 1) {
            const b = input[idx];
            switch (b % 6) {
                0, 1 => { // alloc (sometimes exceeding max_cap to trigger trimToInitialCapacity on reset)
                    const sz: usize = switch (b & 0x07) {
                        0 => 0,
                        1 => 32,
                        2 => 256,
                        3 => max_cap + 1024,
                        else => (@as(usize, b) + 1) * 16,
                    };
                    const s = try a.alloc(u8, sz);
                    @memset(s, b);
                    last_slice = s;
                },
                2 => { // shrink / grow resize on last slice
                    if (last_slice) |s| {
                        const new_len: usize = if ((b & 0x80) != 0) s.len / 2 else s.len + 32;
                        if (a.resize(s, new_len)) {
                            last_slice = s.ptr[0..new_len];
                        }
                    }
                },
                3 => { // free last slice
                    if (last_slice) |s| {
                        a.free(s);
                        last_slice = null;
                    }
                },
                4 => { // resetRetainCapacity (exercises trimToInitialCapacity when oversized)
                    arena.resetRetainCapacity();
                    last_slice = null;
                    try std.testing.expectEqual(@as(usize, 0), arena.used);
                },
                else => { // reset(.free_all)
                    _ = arena.reset(.free_all);
                    last_slice = null;
                    try std.testing.expectEqual(@as(usize, 0), arena.used);
                    try std.testing.expectEqual(@as(usize, 0), arena.current_capacity);
                },
            }
        }
    }

    // 8c. SafetyCounter threshold & saturation model
    {
        const limit: u8 = input[0];
        var enabled = SafetyCounter(u8, .enabled).init(limit);
        var disabled = SafetyCounter(u8, .disabled).init(limit);
        var model_count: u8 = 0;

        for (input[1..@min(input.len, 64)]) |b| {
            switch (b % 3) {
                0 => { // tick
                    const res = enabled.tick();
                    try disabled.tick();
                    try std.testing.expect(!disabled.isExceeded());
                    if (model_count >= limit) {
                        try std.testing.expectError(error.SafetyLimitExceeded, res);
                    } else {
                        model_count += 1;
                        if (model_count >= limit) {
                            try std.testing.expectError(error.SafetyLimitExceeded, res);
                        } else {
                            try res;
                        }
                    }
                },
                1 => { // inc
                    enabled.inc();
                    disabled.inc();
                    if (model_count < limit) model_count += 1;
                },
                else => { // set
                    enabled.set(b);
                    disabled.set(b);
                    model_count = if (b >= limit) limit else b;
                },
            }
            try std.testing.expectEqual(model_count, enabled.count);
            try std.testing.expectEqual(model_count >= limit, enabled.isExceeded());
            try std.testing.expectEqual(@as(u8, 0), disabled.count);
        }
    }
}

// ============================================================================
// 9. EIP-8141 handlers_frame + verified_ops + verified_evm vs MinimalEvm
// ============================================================================

/// Fuzz EIP-8141 `handlers_frame` opcodes (`0xAA`, `0xB0..0xB5`) when `frame_tx == null`
/// and inside a synthetic `FrameTxState`, `verified_ops.BlockAccumulator` /
/// `bsearchJumpTableU32`, and `verified_evm.evmRun` vs `MinimalEvm` differential fuzzing.
pub fn fuzzFrameOpcodesAndVerifiedEvm(_: void, input: []const u8) anyerror!void {
    if (input.len < 6) return;
    const allocator = fuzz_alloc.get();

    // 9a. EIP-8141 opcodes outside a FrameTx (frame_tx == null) MUST fail as InvalidOpcode
    {
        const frame_ops = [_]u8{ 0xaa, 0xb0, 0xb1, 0xb2, 0xb3, 0xb4, 0xb5 };
        const op = frame_ops[input[0] % frame_ops.len];
        // Push 4 dummy zero words so stack underflow never masks InvalidOpcode.
        const code = [_]u8{ 0x5f, 0x5f, 0x5f, 0x5f, op, 0x00 };
        const gas: u64 = 100_000;

        var db1 = Database.init(allocator);
        defer db1.deinit();
        try db1.set_account(TARGET.bytes, .{ .balance = 0, .nonce = 1, .code_hash = try db1.set_code(&code), .storage_root = @splat(0) });
        var vm1 = try OsakaFused.init(allocator, &db1, makeBlockInfo(), makeTxContext(gas), 0, CALLER);
        defer vm1.deinit();
        var r1 = vm1.call(.{ .call = .{ .caller = CALLER, .to = TARGET, .value = 0, .input = &.{}, .gas = gas } });
        defer r1.deinit(allocator);

        try std.testing.expect(!r1.success);
        try std.testing.expectEqual(@as(u64, 0), r1.gas_left);
    }

    // 9b. EIP-8141 opcodes inside a synthetic FrameTxState (Fused vs Plain parity)
    {
        const param_id: u8 = input[1] % 14;
        const field_id: u8 = input[2] % 5;
        const scope: u8 = input[3] % 4; // 0..2 valid, 3 invalid
        const frame_idx: u8 = input[4] % 3;
        const frame_data = input[0..@min(input.len, 16)];

        var code = std.ArrayList(u8).empty;
        defer code.deinit(allocator);
        // TXPARAMLOAD(param_id); TXPARAMSIZE(param_id); ADD
        try code.appendSlice(allocator, &.{ 0x60, param_id, 0xb0, 0x60, param_id, 0xb1, 0x01 });
        // TXPARAMCOPY(param_id, dest=0, offset=0, size=32) -> stack order: size, offset, dest, param_id (top)
        try code.appendSlice(allocator, &.{ 0x60, 0x20, 0x60, 0x00, 0x60, 0x00, 0x60, param_id, 0xb2 });
        // FRAMEDATALOAD(frame_idx, offset=0) -> offset, frame_idx (top)
        try code.appendSlice(allocator, &.{ 0x60, 0x00, 0x60, frame_idx, 0xb3, 0x18 });
        // FRAMEDATACOPY(frame_idx, dest=32, offset=0, size=16)
        try code.appendSlice(allocator, &.{ 0x60, 0x10, 0x60, 0x00, 0x60, 0x20, 0x60, frame_idx, 0xb4 });
        // FRAMEPARAM(frame_idx, field_id) -> field_id, frame_idx (top)
        try code.appendSlice(allocator, &.{ 0x60, field_id, 0x60, frame_idx, 0xb5, 0x18 });
        // Store accumulator at 0x40, then APPROVE(offset=0, length=0x60, scope) -> scope, length, offset (top)
        try code.appendSlice(allocator, &.{ 0x60, 0x40, 0x52, 0x60, scope, 0x60, 0x60, 0x60, 0x00, 0xaa });

        const frames = [_]TxFrame{
            .{ .mode = .verify, .target = TARGET, .gas_limit = 200_000, .data = frame_data },
            .{ .mode = .sender, .target = HELPER, .gas_limit = 100_000, .data = frame_data },
        };
        const gas: u64 = 200_000;

        var ftx1 = FrameTxState{ .sender = TARGET, .frames = &frames, .current_frame_index = 0 };
        var db1 = Database.init(allocator);
        defer db1.deinit();
        try db1.set_account(TARGET.bytes, .{ .balance = 0, .nonce = 1, .code_hash = try db1.set_code(code.items), .storage_root = @splat(0) });
        var vm1 = try OsakaFused.init(allocator, &db1, makeBlockInfo(), makeTxContext(gas), 0, CALLER);
        defer vm1.deinit();
        vm1.frame_tx = &ftx1;
        var r1 = vm1.call(.{ .call = .{ .caller = CALLER, .to = TARGET, .value = 0, .input = frame_data, .gas = gas } });
        defer r1.deinit(allocator);

        var ftx2 = FrameTxState{ .sender = TARGET, .frames = &frames, .current_frame_index = 0 };
        var db2 = Database.init(allocator);
        defer db2.deinit();
        try db2.set_account(TARGET.bytes, .{ .balance = 0, .nonce = 1, .code_hash = try db2.set_code(code.items), .storage_root = @splat(0) });
        var vm2 = try OsakaPlain.init(allocator, &db2, makeBlockInfo(), makeTxContext(gas), 0, CALLER);
        defer vm2.deinit();
        vm2.frame_tx = &ftx2;
        var r2 = vm2.call(.{ .call = .{ .caller = CALLER, .to = TARGET, .value = 0, .input = frame_data, .gas = gas } });
        defer r2.deinit(allocator);

        try std.testing.expectEqual(r1.success, r2.success);
        try std.testing.expectEqual(r1.gas_left, r2.gas_left);
        try std.testing.expectEqualSlices(u8, r1.output, r2.output);
        try std.testing.expectEqual(ftx1.execution_approved, ftx2.execution_approved);
        try std.testing.expectEqual(ftx1.payment_approved, ftx2.payment_approved);
    }

    // 9c. verified_ops.BlockAccumulator + bsearchJumpTableU32
    {
        var acc = verified_ops.BlockAccumulator{};
        var ref_height: i32 = 0;
        var ref_min: i32 = 0;
        var ref_max: i32 = 0;
        var ref_gas: u64 = 0;

        for (input[0..@min(input.len, 32)]) |b| {
            const cost: u64 = (b & 0x0f) + 1;
            switch (b % 4) {
                0 => {
                    const ins: u8 = (b >> 4) & 3;
                    const outs: u8 = (b >> 6) & 3;
                    acc.stepRegular(ins, outs, cost);
                    const need_min = ref_height - @as(i32, ins);
                    if (need_min < ref_min) ref_min = need_min;
                    ref_height = ref_height - @as(i32, ins) + @as(i32, outs);
                    if (ref_height > ref_max) ref_max = ref_height;
                    ref_gas +|= cost;
                },
                1 => {
                    const n: u8 = ((b >> 4) % 16) + 1;
                    acc.stepDup(n, cost);
                    const need_min = ref_height - @as(i32, n);
                    if (need_min < ref_min) ref_min = need_min;
                    ref_height += 1;
                    if (ref_height > ref_max) ref_max = ref_height;
                    ref_gas +|= cost;
                },
                2 => {
                    const n: u8 = ((b >> 4) % 16) + 1;
                    acc.stepSwap(n, cost);
                    const need_min = ref_height - (@as(i32, n) + 1);
                    if (need_min < ref_min) ref_min = need_min;
                    ref_gas +|= cost;
                },
                else => {
                    acc.stepPush(cost);
                    ref_height += 1;
                    if (ref_height > ref_max) ref_max = ref_height;
                    ref_gas +|= cost;
                },
            }
        }
        try std.testing.expectEqual(@as(u16, @intCast(-ref_min)), acc.requiredMinStack());
        try std.testing.expectEqual(@as(u16, @intCast(@max(0, ref_max))), acc.requiredMaxStack());
        try std.testing.expectEqual(@as(u32, @intCast(@min(ref_gas, std.math.maxInt(u32)))), acc.clampedGasU32());

        // bsearchJumpTableU32 against linear scan
        var pcs: [32]u32 = undefined;
        var len: usize = 0;
        var cur: u32 = 0;
        for (input[0..@min(input.len, 32)]) |b| {
            cur +|= @as(u32, b) + 1;
            pcs[len] = cur;
            len += 1;
        }
        for (0..len) |k| {
            try std.testing.expect(verified_ops.bsearchJumpTableU32(&pcs, len, pcs[k]));
            const miss = pcs[k] - 1;
            var linear_found = false;
            for (pcs[0..len]) |p| {
                if (p == miss) linear_found = true;
            }
            try std.testing.expectEqual(linear_found, verified_ops.bsearchJumpTableU32(&pcs, len, miss));
        }
    }

    // 9d. verified_evm.evmRun vs MinimalEvm differential (MCOPY overlap, truncated PUSH32, SDIV/SMOD/SAR/SIGNEXTEND/CLZ)
    {
        var prog = std.ArrayList(u8).empty;
        defer prog.deinit(allocator);

        const x = I64_EDGE_WORDS[input[0] % I64_EDGE_WORDS.len];
        const y = if ((input[1] & 1) == 0) I64_EDGE_WORDS[input[2] % I64_EDGE_WORDS.len] else readU256Be(input, 3);
        const mode = input[5] % 7;
        switch (mode) {
            0 => { // SDIV
                try appendPush32(&prog, allocator, y);
                try appendPush32(&prog, allocator, x);
                try prog.appendSlice(allocator, &.{ 0x05, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3 });
            },
            1 => { // SMOD
                try appendPush32(&prog, allocator, y);
                try appendPush32(&prog, allocator, x);
                try prog.appendSlice(allocator, &.{ 0x07, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3 });
            },
            2 => { // SAR
                try appendPush32(&prog, allocator, x);
                try appendPush1(&prog, allocator, input[2]);
                try prog.appendSlice(allocator, &.{ 0x1d, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3 });
            },
            3 => { // SIGNEXTEND
                try appendPush32(&prog, allocator, x);
                try appendPush1(&prog, allocator, input[2] % 34);
                try prog.appendSlice(allocator, &.{ 0x0b, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3 });
            },
            4 => { // CLZ (EIP-7939 Osaka)
                try appendPush32(&prog, allocator, y);
                try prog.appendSlice(allocator, &.{ 0x1e, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3 });
            },
            5 => { // Overlapping MCOPY (forward & backward overlap)
                const dst: u8 = input[2] & 0x3f;
                const src: u8 = input[3] & 0x3f;
                const sz: u8 = (input[4] & 0x3f) + 1;
                try appendPush32(&prog, allocator, x);
                try prog.appendSlice(allocator, &.{ 0x60, 0x00, 0x52 }); // MSTORE(0)
                try appendPush32(&prog, allocator, y);
                try prog.appendSlice(allocator, &.{ 0x60, 0x20, 0x52 }); // MSTORE(32)
                try prog.appendSlice(allocator, &.{ 0x60, sz, 0x60, src, 0x60, dst, 0x5e }); // MCOPY
                try prog.appendSlice(allocator, &.{ 0x60, 0x60, 0x60, 0x00, 0xf3 }); // RETURN(0, 96)
            },
            else => { // Truncated PUSH32 at end of bytecode (followed by implicit STOP)
                const kept: usize = (input[2] % 31) + 1;
                try prog.append(allocator, 0x7f);
                for (0..kept) |k| try prog.append(allocator, input[k % input.len]);
            },
        }

        const start_gas: u64 = 50_000;
        var regs = [_]u64{ 0, 0, start_gas, 0, 1024, prog.items.len, 0, 0, 0, 0 };
        var stack: [1024]u256 = undefined;
        var mem: [1024]u8 = @splat(0);
        const jd = try allocator.alloc(u8, @max(prog.items.len, 1));
        defer allocator.free(jd);
        var empty: [1]u8 = .{0};
        verified_evm.markJumpDests(prog.items.ptr, prog.items.len, jd.ptr);
        const status = verified_evm.evmRun(&regs, &stack, &mem, prog.items.ptr, jd.ptr, &empty, &empty);

        const minimal = try MinimalEvm.initPtr(allocator);
        defer minimal.deinitPtr(allocator);
        minimal.setHardfork(.OSAKA);
        try minimal.setCode(TARGET, prog.items);
        // MinimalEvm deducts 21_000 intrinsic gas before starting the frame.
        const min_res = try minimal.execute(prog.items, @intCast(start_gas + 21_000), CALLER, TARGET, 0, &.{});

        const verified_ok = (status == verified_evm.Status.stop or status == verified_evm.Status.ret);
        try std.testing.expectEqual(verified_ok, min_res.success);
        try std.testing.expectEqual(regs[verified_evm.reg_gas], min_res.gas_left);
        if (status == verified_evm.Status.ret) {
            const off: usize = @intCast(regs[verified_evm.reg_out_offset]);
            const sz: usize = @intCast(regs[verified_evm.reg_out_size]);
            try std.testing.expectEqualSlices(u8, mem[off .. off + sz], min_res.output);
        }
    }
}

// ============================================================================
// Fuzz test registrations & seed corpora
// ============================================================================

test "fuzz dispatch single-pass vs two-pass and pretty-print" {
    const corpus: []const []const u8 = &.{
        &.{},
        &.{0x00},
        &.{ 0x60, 0x01, 0x60, 0x02, 0x01, 0x5b, 0x00 },
        &.{ 0x60, 0x01, 0x15, 0x61, 0x00, 0x09, 0x57, 0x5f, 0x50, 0x5b, 0x00 },
        &.{ 0x73, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x16, 0x00 },
        &.{ 0x60, 0x05, 0x56, 0x60, 0x5b, 0x5b, 0x00 },
    };
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzDispatchSingleVsTwoPass), .{ .corpus = corpus });
}

test "fuzz JumpTable across u8, u12, u16, u32 PcTypes" {
    const corpus: []const []const u8 = &.{
        &.{ 0, 8, 0, 1, 0, 0, 0, 2, 1, 0, 0, 0, 3, 1, 0, 0, 0 },
        &.{ 1, 12, 0, 0xff, 0x0f, 0, 0, 1, 0xfe, 0x0f, 0, 0, 2, 0xfe, 0x0f, 0, 0 },
        &.{ 2, 16, 0, 0x10, 0x20, 0, 0, 1, 0x10, 0x20, 0, 0, 3, 0x10, 0x20, 0, 0 },
        &.{ 3, 16, 0, 0xff, 0xff, 0xff, 0xff, 1, 0xfe, 0xff, 0xff, 0xff, 2, 0xfe, 0xff, 0xff, 0xff },
    };
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzJumpTableAllPcWidths), .{ .corpus = corpus });
}

test "fuzz Native.StackView ABI stateful model" {
    const corpus: []const []const u8 = &.{
        &.{ 0, 0, 0, 2, 3, 4, 5, 6, 1, 1, 1, 6 },
        &.{ 0, 7, 14, 21, 0x22, 0x33, 4, 6, 1, 5, 6 },
    };
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzStackViewAbiModel), .{ .corpus = corpus });
}

test "fuzz wide_arith and limb-shape-biased handlers_arithmetic" {
    const corpus: []const []const u8 = &.{
        &([_]u8{ 0, 3, 2, 2 } ++ @as([64]u8, @splat(0xff))), // maxInt(u256) mulmod + minInt(i64) SDIV -1
        &([_]u8{ 1, 64, 5, 0 } ++ @as([64]u8, @splat(0xaa))), // 2^k mulmod + MUL
        &([_]u8{ 2, 0, 0, 4 } ++ @as([64]u8, @splat(0x00))), // mod 0 + SMOD
        &([_]u8{ 4, 6, 8, 1 } ++ @as([64]u8, @splat(0x7f))), // 4-limb rem512 + DIV
    };
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzWideArithAndLimbFastPaths), .{ .corpus = corpus });
}

test "fuzz address_utils and EXTCODEHASH including EIP-7702" {
    const corpus: []const []const u8 = &.{
        &.{ 0, 0x12, 0x34, 0x56 }, // nonexistent
        &.{ 1, 0x12, 0x34, 0x56 }, // dead/empty
        &.{ 2, 0x12, 0x34, 0x56 }, // EOA
        &.{ 3, 0x12, 0x34, 0x56 }, // contract
        &.{ 4, 0x12, 0x34, 0x56 }, // EIP-7702 delegated
    };
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzAddressUtilsAndExtcodehash), .{ .corpus = corpus });
}

test "fuzz keccak_cache and native LOG0..LOG4" {
    const corpus: []const []const u8 = &.{
        &.{ 0x03, 0, 32, 0 }, // LOG0, 32B
        &.{ 0x03, 4, 64, 16 }, // LOG4, 64B
        &.{ 0x83, 2, 16, 0 }, // STATICCALL + LOG2 (write protection)
        &.{ 0x00, 3, 96, 32 }, // tight gas OOG during LOG3
    };
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzKeccakCacheAndNativeLog), .{ .corpus = corpus });
}

test "fuzz WarmSlotEntry collisions and TLOAD/TSTORE" {
    const corpus: []const []const u8 = &.{
        &.{ 1, 0, 0x42, 0x99, 4, 0 }, // SSTORE/SLOAD colliding slots, commit
        &.{ 1, 1, 0x42, 0x99, 4, 0 }, // SSTORE/SLOAD colliding slots, revert
        &.{ 2, 2, 0x42, 0x99, 4, 0 }, // STATICCALL write protection
        &.{ 3, 4, 0x55, 0x66, 0, 0 }, // TLOAD/TSTORE 99 gas OOG
        &.{ 3, 4, 0x55, 0x66, 1, 0 }, // TLOAD/TSTORE 100 gas
        &.{ 3, 5, 0x55, 0x66, 4, 0 }, // TLOAD/TSTORE child revert ordering
        &.{ 3, 6, 0x55, 0x66, 4, 0 }, // TLOAD/TSTORE inside STATICCALL
    };
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzWarmSlotsAndTransient), .{ .corpus = corpus });
}

test "fuzz SlabPool, GrowingArenaAllocator, and SafetyCounter" {
    const corpus: []const []const u8 = &.{
        &.{ 5, 3, 0, 4, 1, 6, 2, 0, 3, 0, 4, 0, 0, 1, 4, 0 },
        &.{ 0, 8, 1, 3, 0x82, 0, 3, 0, 4, 0, 5, 0 },
        &.{ 2, 0, 0, 1, 1, 2, 2, 0, 0, 0, 2, 0 },
    };
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzSlabPoolAndArenaAndSafety), .{ .corpus = corpus });
}

test "fuzz EIP-8141 frame opcodes, verified_ops, and verified_evm" {
    const corpus: []const []const u8 = &.{
        &.{ 0, 0, 0, 0, 0, 0 }, // SDIV + APPROVE scope 0
        &.{ 1, 1, 1, 1, 0, 1 }, // SMOD + APPROVE scope 1
        &.{ 2, 2, 2, 2, 1, 2 }, // SAR + APPROVE scope 2
        &.{ 3, 8, 3, 3, 1, 3 }, // SIGNEXTEND + invalid APPROVE scope 3
        &.{ 4, 10, 0, 0, 0, 4 }, // CLZ
        &.{ 5, 6, 16, 8, 32, 5 }, // overlapping MCOPY
        &.{ 6, 7, 15, 0, 0, 6 }, // truncated PUSH32
    };
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzFrameOpcodesAndVerifiedEvm), .{ .corpus = corpus });
}
