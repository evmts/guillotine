//! JIT & Tier 0 Comprehensive Fuzzing Suite
//!
//! Covers:
//!   1. `fuzzFiveWayTierDifferential`: 5-way differential parity across Tier 0, Tier 1
//!      (fusion ON & OFF), Tier 2 JIT, and Traced EVM (MinimalEvm sync).
//!   2. `fuzzJitStatefulTrampolines`: Stateful JIT vs non-JIT across SLOAD/SSTORE/TLOAD/
//!      TSTORE/EXTCODE*/BALANCE/SELFBALANCE/KECCAK256/MCOPY/LOG0..2/CALL/STATICCALL/DELEGATECALL.
//!   3. `fuzzJitCachePinEvictDecay`: `jit.jit_cache.Cache` pin/unpin/evict/decay/collision
//!      and `isConsistent()` invariants.
//!   4. `fuzzJitExecPoolSlabs`: `jit.jit_mem.ExecPool` slab allocation, retirement,
//!      out-of-order `ExecMemory.deinit`, and `pool.deinit` before `ExecMemory.deinit`.
//!   5. `fuzzJumpDestsAndBlockSchedule`: `JumpDests` + `ColdJumpState` vs linear oracle,
//!      plus `BlockSchedule` (`visit`/`visitEager`/`publish`/`link`) invariants.
//!   6. `fuzzTcoTier0FastPaths`: `TcoTier0` fast paths (`fitsI64Limbs`, `PUSH1..32` near
//!      `code.len`, inline copies, `SLOAD`/`SSTORE`) comparing `ColdVm` vs `WarmVm`.
//!   7. `fuzzJitFastPathsAndProjectedShift`: JIT projected shifts (`MLOAD`/`CALLDATALOAD` +
//!      `PUSH(192..255)` + `SHR`/`SAR`), constant `DIV`/`MOD`/`SDIV` divisors, sequential
//!      `MSTORE` bump writes across `memory_cap`, and mid-block `GAS` with tight budgets.
//!   8. `fuzzJitKeccakAndCopyDirect`: `KECCAK256` (`enable_keccak_cache` true/false),
//!      `CALLDATACOPY`, `CODECOPY`, `RETURNDATACOPY` at boundary lengths and huge offsets.
//!   9. `fuzzJitRunGuardFallback`: `RunGuard` / `JitContext` with random `instruction_budget`,
//!      `replay_exceptional_halts`, and nulled `keccak256`/`HostHelpers` verifying exact
//!      `.fallback` state restoration.
//!  10. `fuzzJitSkiRentalAdmission`: `jit.jit_cache.Cache` online Ski-Rental admission
//!      (`.self_gas` and `.ski_rental_ticks`), `recordWork`, pins/unpins, evictions, decay,
//!      hash collisions, and EVM differential parity across repeated calls.
//!  11. `fuzzJitAuditRecorderAndStaticProfile`: `jit.audit` (`StaticProfile`,
//!      `analyzeStaticOpcodes`, `profileContractWithPool`, `AuditRecorder`) invariants plus
//!      `enable_jit_audit = true` vs `false` EVM differential parity.

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const fuzz_alloc = @import("fuzz_alloc.zig");

const Address = primitives.Address.Address;
const Database = evm.Database;
const Account = evm.Account;
const BlockInfo = evm.BlockInfo;
const TransactionContext = evm.TransactionContext;

const CALLER = Address{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0xaa} };
const CONTRACT_A = Address{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0xc1} };
const CONTRACT_B = Address{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0xc2} };
const BENEFICIARY = Address{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0xbb} };

const Tier0Vm = evm.Evm(.{ .enable_cold_tier0 = true, .enable_jit = false, .eips = .{ .hardfork = .OSAKA } });
const Tier1FusionOnVm = evm.Evm(.{ .enable_cold_tier0 = false, .enable_fusion = true, .enable_jit = false, .eips = .{ .hardfork = .OSAKA } });
const Tier1FusionOffVm = evm.Evm(.{ .enable_cold_tier0 = false, .enable_fusion = false, .enable_jit = false, .eips = .{ .hardfork = .OSAKA } });
const Tier2JitVm = evm.Evm(.{ .enable_jit = true, .tier_policy = .eager, .eips = .{ .hardfork = .OSAKA } });
const jit = Tier2JitVm.JitBridge.jit;
const Tier2JitKeccakCacheVm = evm.Evm(.{ .enable_jit = true, .tier_policy = .eager, .enable_keccak_cache = true, .eips = .{ .hardfork = .OSAKA } });
const Tier2SkiGasVm = evm.Evm(.{
    .enable_jit = true,
    .tier_policy = .{
        .call_threshold = 2,
        .admission = .self_gas,
        .min_code_bytes = 16,
        .gas_min = 500,
        .gas_per_byte = 4,
        .compile_floor_bytes = 16,
    },
    .eips = .{ .hardfork = .OSAKA },
});
const Tier2SkiTicksVm = evm.Evm(.{
    .enable_jit = true,
    .tier_policy = .{
        .call_threshold = 2,
        .admission = .ski_rental_ticks,
        .min_code_bytes = 16,
        .ski_mult_x10 = 10,
        .compile_floor_bytes = 16,
    },
    .eips = .{ .hardfork = .OSAKA },
});
const Tier2JitAuditOnVm = evm.Evm(.{
    .enable_jit = true,
    .tier_policy = .eager,
    .enable_jit_audit = true,
    .eips = .{ .hardfork = .OSAKA },
});
const TracedVm = evm.Evm(.{
    .enable_cold_tier0 = false,
    .enable_fusion = false,
    .enable_jit = false,
    .eips = .{ .hardfork = .OSAKA },
    .tracer_config = .{
        .enabled = true,
        .enable_validation = true,
        .enable_pc_tracking = true,
        .enable_gas_tracking = true,
    },
});

const Snapshot = struct {
    success: bool,
    reverted: bool,
    gas_left: u64,
    output: []u8,
    log_count: usize,
    slots_a: [4]u256,
    slots_b: [4]u256,
    state_root: [32]u8,

    fn deinit(self: *Snapshot, allocator: std.mem.Allocator) void {
        allocator.free(self.output);
    }

    fn expectEqual(expected: Snapshot, actual: Snapshot) !void {
        try std.testing.expectEqual(expected.success, actual.success);
        try std.testing.expectEqual(expected.reverted, actual.reverted);
        try std.testing.expectEqual(expected.gas_left, actual.gas_left);
        try std.testing.expectEqualSlices(u8, expected.output, actual.output);
        try std.testing.expectEqual(expected.log_count, actual.log_count);
        try std.testing.expectEqualSlices(u256, &expected.slots_a, &actual.slots_a);
        try std.testing.expectEqualSlices(u256, &expected.slots_b, &actual.slots_b);
        try std.testing.expectEqualSlices(u8, &expected.state_root, &actual.state_root);
    }
};

fn makeBlockInfo(seed_byte: u8) BlockInfo {
    var randao = @as([32]u8, @splat(0));
    randao[31] = seed_byte;
    return BlockInfo{
        .chain_id = 1,
        .number = 21_000_000 + @as(u64, seed_byte),
        .timestamp = 1_720_000_000 + @as(u64, seed_byte) * 12,
        .difficulty = 0,
        .prev_randao = randao,
        .gas_limit = 30_000_000,
        .coinbase = BENEFICIARY,
        .base_fee = 1 + @as(u64, seed_byte % 10),
        .blob_base_fee = 1,
        .blob_versioned_hashes = &.{},
    };
}

fn setupWorld(db: *Database, code_a: []const u8, code_b: []const u8, init_slot0: u256) !void {
    try db.set_account(CALLER.bytes, Account{
        .balance = 10_000_000_000_000_000_000,
        .nonce = 1,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    });
    const hash_a = try db.set_code(code_a);
    try db.set_account(CONTRACT_A.bytes, Account{
        .balance = 1_000_000_000_000,
        .nonce = 1,
        .code_hash = hash_a,
        .storage_root = @as([32]u8, @splat(0)),
    });
    const hash_b = try db.set_code(code_b);
    try db.set_account(CONTRACT_B.bytes, Account{
        .balance = 500_000_000_000,
        .nonce = 1,
        .code_hash = hash_b,
        .storage_root = @as([32]u8, @splat(0)),
    });
    if (init_slot0 != 0) {
        try db.set_storage(CONTRACT_A.bytes, 0, init_slot0);
        try db.set_storage(CONTRACT_B.bytes, 0, init_slot0);
    }
    try db.set_storage(CONTRACT_A.bytes, 1, 0x1111);
}

fn runVm(
    comptime Vm: type,
    allocator: std.mem.Allocator,
    code_a: []const u8,
    code_b: []const u8,
    calldata: []const u8,
    gas_limit: u64,
    value: u256,
    seed_byte: u8,
    repeat_calls: usize,
) !Snapshot {
    var db = Database.init(allocator);
    defer db.deinit();
    const init_slot0: u256 = if ((seed_byte & 1) == 1) @as(u256, seed_byte) + 1 else 0;
    try setupWorld(&db, code_a, code_b, init_slot0);

    const block_info = makeBlockInfo(seed_byte);
    const tx_ctx = TransactionContext{
        .gas_limit = @max(gas_limit, 100_000),
        .coinbase = BENEFICIARY,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };
    var vm = try Vm.init(allocator, &db, block_info, tx_ctx, 1, CALLER);
    defer vm.deinit();

    const params = Vm.CallParams{
        .call = .{
            .caller = CALLER,
            .to = CONTRACT_A,
            .value = value,
            .input = calldata,
            .gas = gas_limit,
        },
    };

    var last_snap: ?Snapshot = null;
    errdefer if (last_snap) |*s| s.deinit(allocator);

    const runs = @max(repeat_calls, 1);
    for (0..runs) |_| {
        if (last_snap) |*prev| prev.deinit(allocator);
        last_snap = null;
        var res = vm.call(params);
        defer res.deinit(allocator);

        var snap = Snapshot{
            .success = res.success,
            .reverted = res.reverted,
            .gas_left = res.gas_left,
            .output = try allocator.dupe(u8, res.output),
            .log_count = res.logs.len,
            .slots_a = undefined,
            .slots_b = undefined,
            .state_root = try db.get_state_root(),
        };
        errdefer snap.deinit(allocator);
        for (0..4) |k| {
            snap.slots_a[k] = try db.get_storage(CONTRACT_A.bytes, k);
            snap.slots_b[k] = try db.get_storage(CONTRACT_B.bytes, k);
        }
        if (comptime Vm == TracedVm) {
            try std.testing.expectEqual(@as(u64, 0), vm.tracer.failed_checks);
        }
        last_snap = snap;
    }
    return last_snap.?;
}

fn runVmWithAudit(
    allocator: std.mem.Allocator,
    recorder: *jit.audit.AuditRecorder,
    code_a: []const u8,
    code_b: []const u8,
    calldata: []const u8,
    gas_limit: u64,
    value: u256,
    seed_byte: u8,
    repeat_calls: usize,
) !Snapshot {
    var db = Database.init(allocator);
    defer db.deinit();
    const init_slot0: u256 = if ((seed_byte & 1) == 1) @as(u256, seed_byte) + 1 else 0;
    try setupWorld(&db, code_a, code_b, init_slot0);

    const block_info = makeBlockInfo(seed_byte);
    const tx_ctx = TransactionContext{
        .gas_limit = @max(gas_limit, 100_000),
        .coinbase = BENEFICIARY,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };
    var vm = try Tier2JitAuditOnVm.init(allocator, &db, block_info, tx_ctx, 1, CALLER);
    defer vm.deinit();
    vm.jit_audit = recorder;

    const params = Tier2JitAuditOnVm.CallParams{
        .call = .{
            .caller = CALLER,
            .to = CONTRACT_A,
            .value = value,
            .input = calldata,
            .gas = gas_limit,
        },
    };

    var last_snap: ?Snapshot = null;
    errdefer if (last_snap) |*s| s.deinit(allocator);

    const runs = @max(repeat_calls, 1);
    for (0..runs) |_| {
        if (last_snap) |*prev| prev.deinit(allocator);
        last_snap = null;
        var res = vm.call(params);
        defer res.deinit(allocator);

        var snap = Snapshot{
            .success = res.success,
            .reverted = res.reverted,
            .gas_left = res.gas_left,
            .output = try allocator.dupe(u8, res.output),
            .log_count = res.logs.len,
            .slots_a = undefined,
            .slots_b = undefined,
            .state_root = try db.get_state_root(),
        };
        errdefer snap.deinit(allocator);
        for (0..4) |k| {
            snap.slots_a[k] = try db.get_storage(CONTRACT_A.bytes, k);
            snap.slots_b[k] = try db.get_storage(CONTRACT_B.bytes, k);
        }
        last_snap = snap;
    }
    return last_snap.?;
}

fn appendPushU256(allocator: std.mem.Allocator, out: *std.ArrayList(u8), val: u256) !void {
    if (val == 0) {
        try out.append(allocator, 0x5F); // PUSH0
        return;
    }
    var buf: [32]u8 = undefined;
    std.mem.writeInt(u256, &buf, val, .big);
    var start: usize = 0;
    while (start < 31 and buf[start] == 0) : (start += 1) {}
    const len = 32 - start;
    try out.append(allocator, @intCast(0x5F + len));
    try out.appendSlice(allocator, buf[start..32]);
}

// =============================================================================
// 1. 5-Way Tier Differential Fuzzer
// =============================================================================

pub fn fuzzFiveWayTierDifferential(_: void, input: []const u8) anyerror!void {
    if (input.len < 4) return;
    const allocator = fuzz_alloc.get();

    const mode = input[0] % 5;
    const seed_byte = input[1];
    const gas_sel = input[2];
    const gas_limit: u64 = switch (gas_sel % 5) {
        0 => 22_000 + @as(u64, input[3]) * 16,
        1 => 30_000 + @as(u64, input[3]) * 64,
        2 => 80_000 + @as(u64, input[3]) * 256,
        3 => 300_000,
        else => 1_000_000,
    };

    const payload = input[4..];
    var code_a = std.ArrayList(u8).empty;
    defer code_a.deinit(allocator);
    var code_b = std.ArrayList(u8).empty;
    defer code_b.deinit(allocator);

    // Callee B: mutates slot 0, returns 32 bytes (or reverts on low bit)
    try code_b.appendSlice(allocator, &.{
        0x60, 0x00, 0x54, // SLOAD(0)
        0x60, 0x01, 0x01, // + 1
        0x80, 0x60, 0x00, 0x55, // SSTORE(0, v)
        0x60, 0x00,                                                          0x52, // MSTORE(0, v)
        0x60, 0x20,                                                          0x60,
        0x00, if ((seed_byte & 0x08) != 0) @as(u8, 0xFD) else @as(u8, 0xF3),
    });

    switch (mode) {
        0 => { // Arithmetic, bitwise, comparison, CLZ, shifts
            const bin_ops = [_]u8{ 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x0A, 0x0B, 0x10, 0x11, 0x12, 0x13, 0x14, 0x16, 0x17, 0x18, 0x1A, 0x1B, 0x1C, 0x1D };
            for (0..4) |k| {
                const v: u8 = if (k < payload.len) payload[k] else @truncate(k + 3);
                try code_a.appendSlice(allocator, &.{ 0x60, v });
            }
            var i: usize = 0;
            while (i + 1 < payload.len and code_a.items.len < 300) : (i += 2) {
                const sel = payload[i];
                const imm = payload[i + 1];
                switch (sel % 4) {
                    0, 1 => try code_a.appendSlice(allocator, &.{ 0x60, imm, bin_ops[sel % bin_ops.len] }),
                    2 => try code_a.appendSlice(allocator, &.{ 0x80, 0x1E, 0x01 }), // CLZ + ADD
                    else => try code_a.appendSlice(allocator, &.{ 0x60, imm, 0x60, sel | 1, if ((imm & 1) == 0) @as(u8, 0x08) else @as(u8, 0x09) }),
                }
            }
            try code_a.appendSlice(allocator, &.{ 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3 });
        },
        1 => { // Bounded loop + control flow + JUMPDEST + PC + GAS
            const iters: u8 = 1 + (if (payload.len > 0) payload[0] % 12 else 4);
            // acc = 1; n = iters; loop: if (n == 0) goto done; acc = (acc + n) ^ (n << 1); n -= 1; goto loop;
            try code_a.appendSlice(allocator, &.{
                0x60, 0x01, // acc
                0x60, iters, // n
                0x5B, // pc=4: JUMPDEST
                0x80, 0x15, // ISZERO(n)
                0x60, 0x1A, 0x57, // PUSH1 26; JUMPI
                0x80, 0x82, 0x01, // acc + n
                0x81, 0x60, 0x01, 0x1B, // n << 1
                0x18, // XOR
                0x91, 0x50, // replace acc
                0x60, 0x01, 0x90, 0x03, // n - 1
                0x60, 0x04, 0x56, // JUMP 4
                0x5B, // pc=26: JUMPDEST
                0x50, // pop n
                0x60,
                0x00,
                0x52,
                0x60,
                0x20,
                0x60,
                0x00,
                0xF3,
            });
        },
        2 => { // Memory, MCOPY, CALLDATACOPY, CODECOPY, MSTORE8
            var i: usize = 0;
            while (i + 2 < payload.len and code_a.items.len < 280) : (i += 3) {
                const op = payload[i];
                const off = payload[i + 1] & 0x7F;
                const sz = payload[i + 2] & 0x3F;
                switch (op % 6) {
                    0 => try code_a.appendSlice(allocator, &.{ 0x60, op, 0x60, off, 0x52 }),
                    1 => try code_a.appendSlice(allocator, &.{ 0x60, op, 0x60, off, 0x53 }),
                    2 => try code_a.appendSlice(allocator, &.{ 0x60, sz, 0x60, off, 0x60, (off +% 7) & 0x7F, 0x5E }),
                    3 => try code_a.appendSlice(allocator, &.{ 0x60, sz, 0x60, off, 0x60, 0x00, 0x37 }),
                    4 => try code_a.appendSlice(allocator, &.{ 0x60, sz, 0x60, off, 0x60, 0x10, 0x39 }),
                    else => try code_a.appendSlice(allocator, &.{ 0x60, off, 0x51, 0x59, 0x01, 0x60, 0x00, 0x52 }),
                }
            }
            try code_a.appendSlice(allocator, &.{ 0x60, 0x40, 0x60, 0x00, 0xF3 });
        },
        3 => { // Storage + transient storage + logs
            var i: usize = 0;
            while (i + 2 < payload.len and code_a.items.len < 280) : (i += 3) {
                const op = payload[i];
                const slot = payload[i + 1] & 0x03;
                const val = payload[i + 2];
                switch (op % 5) {
                    0 => try code_a.appendSlice(allocator, &.{ 0x60, val, 0x60, slot, 0x55 }),
                    1 => try code_a.appendSlice(allocator, &.{ 0x60, slot, 0x54, 0x60, 0x00, 0x52 }),
                    2 => try code_a.appendSlice(allocator, &.{ 0x60, val, 0x60, slot, 0x5D }),
                    3 => try code_a.appendSlice(allocator, &.{ 0x60, slot, 0x5C, 0x60, 0x20, 0x52 }),
                    else => try code_a.appendSlice(allocator, &.{ 0x60, val, 0x60, 0x20, 0x60, 0x00, 0xA1 }),
                }
            }
            try code_a.appendSlice(allocator, &.{ 0x60, 0x40, 0x60, 0x00, if ((seed_byte & 0x04) != 0) @as(u8, 0xFD) else @as(u8, 0xF3) });
        },
        else => { // Nested CALL / STATICCALL / DELEGATECALL to CONTRACT_B
            const call_op: u8 = switch (seed_byte % 3) {
                0 => 0xF1, // CALL
                1 => 0xFA, // STATICCALL
                else => 0xF4, // DELEGATECALL
            };
            try code_a.appendSlice(allocator, &.{ 0x60, 0x20, 0x60, 0x00, 0x60, 0x04, 0x60, 0x00 });
            if (call_op == 0xF1) try code_a.appendSlice(allocator, &.{ 0x60, seed_byte & 0x0F });
            try code_a.appendSlice(allocator, &.{
                0x60, CONTRACT_B.bytes[19],
                0x61,    0xC3, 0x50, // gas = 50000
                call_op,
                0x60, 0x20, 0x52, // mem[32] = status
                0x3D, 0x60, 0x40, 0x52, // mem[64] = RETURNDATASIZE
                0x60, 0x60, 0x60, 0x00,
                0xF3,
            });
        },
    }

    const calldata = if (payload.len > 64) payload[0..64] else payload;
    const repeat_calls: usize = if ((seed_byte & 0x10) != 0) 2 else 1;

    var s_tier0 = try runVm(Tier0Vm, allocator, code_a.items, code_b.items, calldata, gas_limit, 0, seed_byte, repeat_calls);
    defer s_tier0.deinit(allocator);
    var s_t1_on = try runVm(Tier1FusionOnVm, allocator, code_a.items, code_b.items, calldata, gas_limit, 0, seed_byte, repeat_calls);
    defer s_t1_on.deinit(allocator);
    var s_t1_off = try runVm(Tier1FusionOffVm, allocator, code_a.items, code_b.items, calldata, gas_limit, 0, seed_byte, repeat_calls);
    defer s_t1_off.deinit(allocator);
    var s_jit = try runVm(Tier2JitVm, allocator, code_a.items, code_b.items, calldata, gas_limit, 0, seed_byte, repeat_calls);
    defer s_jit.deinit(allocator);
    var s_traced = try runVm(TracedVm, allocator, code_a.items, code_b.items, calldata, gas_limit, 0, seed_byte, repeat_calls);
    defer s_traced.deinit(allocator);

    try Snapshot.expectEqual(s_traced, s_tier0);
    try Snapshot.expectEqual(s_traced, s_t1_on);
    try Snapshot.expectEqual(s_traced, s_t1_off);
    try Snapshot.expectEqual(s_traced, s_jit);
}

// =============================================================================
// 2. Stateful JIT Trampolines Fuzzer
// =============================================================================

pub fn fuzzJitStatefulTrampolines(_: void, input: []const u8) anyerror!void {
    if (input.len < 4) return;
    const allocator = fuzz_alloc.get();

    const seed_byte = input[0];
    const gas_limit: u64 = 25_000 + @as(u64, input[1]) * 1_500;
    const callee_reverts = (input[2] & 1) != 0;
    const payload = input[3..];

    var code_b = std.ArrayList(u8).empty;
    defer code_b.deinit(allocator);
    // Callee B writes slot 0 & transient slot 0, emits LOG1, then either RETURN or REVERT.
    try code_b.appendSlice(allocator, &.{
        0x60, 0x00, 0x35, // CALLDATALOAD(0)
        0x80, 0x60, 0x00, 0x55, // SSTORE(0, x)
        0x80, 0x60, 0x00, 0x5D, // TSTORE(0, x)
        0x60, 0x00, 0x52, // MSTORE(0, x)
        0x60, 0xAA, 0x60, 0x20, 0x60,                                                 0x00, 0xA1, // LOG1
        0x60, 0x20, 0x60, 0x00, if (callee_reverts) @as(u8, 0xFD) else @as(u8, 0xF3),
    });

    var code_a = std.ArrayList(u8).empty;
    defer code_a.deinit(allocator);

    var i: usize = 0;
    while (i + 2 < payload.len and code_a.items.len < 360) : (i += 3) {
        const op = payload[i];
        const a = payload[i + 1];
        const b = payload[i + 2];
        const slot = a & 0x03;
        switch (op % 13) {
            0 => try code_a.appendSlice(allocator, &.{ 0x60, b, 0x60, slot, 0x55 }), // SSTORE (set/dirty/zero)
            1 => try code_a.appendSlice(allocator, &.{ 0x60, 0x00, 0x60, slot, 0x55 }), // SSTORE zero clear
            2 => try code_a.appendSlice(allocator, &.{ 0x60, slot, 0x54, 0x60, 0x00, 0x52 }), // SLOAD
            3 => try code_a.appendSlice(allocator, &.{ 0x60, b, 0x60, slot, 0x5D }), // TSTORE
            4 => try code_a.appendSlice(allocator, &.{ 0x60, slot, 0x5C, 0x60, 0x20, 0x52 }), // TLOAD
            5 => { // EXTCODESIZE / EXTCODEHASH / BALANCE / SELFBALANCE
                const addr_b: u8 = if ((a & 1) == 0) CONTRACT_B.bytes[19] else CONTRACT_A.bytes[19];
                try code_a.appendSlice(allocator, &.{
                    0x60, addr_b, 0x3B, // EXTCODESIZE
                    0x60, addr_b, 0x3F, 0x18, // ^ EXTCODEHASH
                    0x60, addr_b, 0x31, 0x18, // ^ BALANCE
                    0x47, 0x18, // ^ SELFBALANCE
                    0x60, 0x40,
                    0x52,
                });
            },
            6 => { // KECCAK256 (0, 32, 64, unaligned)
                const klen: u8 = switch (a % 4) {
                    0 => 0,
                    1 => 32,
                    2 => 64,
                    else => 37,
                };
                const koff: u8 = b & 0x3F;
                try code_a.appendSlice(allocator, &.{ 0x60, klen, 0x60, koff, 0x20, 0x60, 0x00, 0x52 });
            },
            7 => { // MCOPY (overlapping & edge lengths)
                const mlen: u8 = if ((a & 0x80) != 0) 0 else (b & 0x3F);
                const src: u8 = a & 0x3F;
                const dst: u8 = (src +% 5) & 0x3F;
                try code_a.appendSlice(allocator, &.{ 0x60, mlen, 0x60, src, 0x60, dst, 0x5E });
            },
            8 => try code_a.appendSlice(allocator, &.{ 0x60, 0x20, 0x60, 0x00, 0xA0 }), // LOG0
            9 => try code_a.appendSlice(allocator, &.{ 0x60, a, 0x60, 0x20, 0x60, 0x00, 0xA1 }), // LOG1
            10 => try code_a.appendSlice(allocator, &.{ 0x60, b, 0x60, a, 0x60, 0x20, 0x60, 0x00, 0xA2 }), // LOG2
            11 => { // Nested CALL to CONTRACT_B (with optional revert)
                try code_a.appendSlice(allocator, &.{
                    0x60, 0x20,     0x60, 0x00,                 0x60, 0x20, 0x60, 0x00,
                    0x60, b & 0x07, 0x60, CONTRACT_B.bytes[19],
                    0x61, 0x9C, 0x40, // gas = 40000
                    0xF1, 0x60, 0x60,
                    0x52,
                });
            },
            else => { // STATICCALL or DELEGATECALL to CONTRACT_B
                const call_op: u8 = if ((a & 1) == 0) 0xFA else 0xF4;
                try code_a.appendSlice(allocator, &.{
                    0x60, 0x20,                 0x60, 0x00, 0x60, 0x20,    0x60, 0x00,
                    0x60, CONTRACT_B.bytes[19], 0x61, 0x9C, 0x40, call_op, 0x60, 0x60,
                    0x52,
                });
            },
        }
    }
    try code_a.appendSlice(allocator, &.{ 0x60, 0x80, 0x60, 0x00, 0xF3 });

    const calldata = if (payload.len > 64) payload[0..64] else payload;
    var s_plain = try runVm(Tier1FusionOnVm, allocator, code_a.items, code_b.items, calldata, gas_limit, 10, seed_byte, 1);
    defer s_plain.deinit(allocator);
    var s_jit = try runVm(Tier2JitVm, allocator, code_a.items, code_b.items, calldata, gas_limit, 10, seed_byte, 1);
    defer s_jit.deinit(allocator);
    try Snapshot.expectEqual(s_plain, s_jit);
}

// =============================================================================
// 3. JitCache Pin / Evict / Decay / Collision Fuzzer
// =============================================================================

pub fn fuzzJitCachePinEvictDecay(_: void, input: []const u8) anyerror!void {
    if (input.len < 4) return;
    const allocator = fuzz_alloc.get();

    const capacity: usize = 1 + @as(usize, input[0] % 8);
    const hot_threshold: u32 = 1 + @as(u32, input[1] % 4);
    const content_addressed: bool = (input[2] & 1) != 0;
    const decay_interval: u32 = 4 + @as(u32, input[3] % 24);

    var cache = try jit.jit_cache.AssemblyCache.init(allocator, .{
        .capacity = capacity,
        .hot_threshold = hot_threshold,
        .content_addressed = content_addressed,
    });
    defer cache.deinit();
    cache.decay_interval = decay_interval;

    const forks = [_]jit.Options{
        jit.Options.forFork(.tangerine_whistle),
        jit.Options.forFork(.spurious_dragon),
        jit.Options.forFork(.cancun),
        jit.Options.forFork(.osaka),
    };

    const PinRec = struct {
        prog: *const jit.Assembly,
        hash: [32]u8,
        code: [4]u8,
        code_len: usize,
        opts: jit.Options,
    };
    var pinned: [8]?PinRec = @splat(null);
    defer {
        for (&pinned) |*slot| {
            if (slot.*) |rec| {
                cache.unpin(rec.prog);
                slot.* = null;
            }
        }
    }

    var i: usize = 4;
    while (i + 1 < input.len and i < 512) : (i += 2) {
        const op = input[i];
        const arg = input[i + 1];

        // Construct key with intentional 64-bit tag collisions (id % 3 shares prefix).
        const id: u8 = arg % 16;
        var hash: [32]u8 = @splat(id);
        std.mem.writeInt(u64, hash[0..8], @as(u64, id % 3), .little);
        const opts = forks[(op >> 4) % forks.len];

        // Ineligible code when id == 15 (SLOAD without stateful=true).
        var code_buf = [_]u8{ 0x60, id, 0x50, 0x00 };
        var code_len: usize = 4;
        if (id == 15) {
            code_buf = .{ 0x60, 0x00, 0x54, 0x00 };
            code_len = 4;
        } else if (id == 14) {
            code_buf = .{ 0x00, 0x00, 0x00, 0x00 };
            code_len = 1;
        }
        const code = code_buf[0..code_len];

        switch (op & 0x03) {
            0, 1 => { // lookupWith
                const got = try cache.lookupWith(&hash, code, opts);
                if (id == 15) try std.testing.expect(got == null);
                if (got) |prog| {
                    // Optionally pin into an empty pin slot.
                    if ((op & 0x04) != 0) {
                        for (&pinned) |*slot| {
                            if (slot.* == null) {
                                cache.pin(prog);
                                slot.* = .{
                                    .prog = prog,
                                    .hash = hash,
                                    .code = code_buf,
                                    .code_len = code_len,
                                    .opts = opts,
                                };
                                break;
                            }
                        }
                    }
                }
            },
            2 => { // Verify a pinned entry was never evicted!
                const p_idx = arg % pinned.len;
                if (pinned[p_idx]) |rec| {
                    const again = try cache.lookupWith(&rec.hash, rec.code[0..rec.code_len], rec.opts);
                    try std.testing.expect(again != null);
                    try std.testing.expectEqual(rec.prog, again.?);
                }
            },
            else => { // Unpin a slot
                const p_idx = arg % pinned.len;
                if (pinned[p_idx]) |rec| {
                    cache.unpin(rec.prog);
                    pinned[p_idx] = null;
                }
            },
        }

        try std.testing.expect(cache.isConsistent());
        try std.testing.expect(cache.compiled_count <= capacity);
        try std.testing.expectEqual(cache.len(), cache.compiled_count);
    }
}

// =============================================================================
// 4. Jit ExecPool Slab Allocation & Lifetime Fuzzer
// =============================================================================

pub fn fuzzJitExecPoolSlabs(_: void, input: []const u8) anyerror!void {
    if (comptime !jit.jit_mem.supported) return;
    if (input.len < 2) return;
    const allocator = fuzz_alloc.get();

    // Reusable dummy code buffer (300 KiB) on heap so stack stays small.
    const max_sz: usize = 300 * 1024;
    const scratch = try allocator.alloc(u8, max_sz);
    defer allocator.free(scratch);
    @memset(scratch, 0x90);

    var pool = jit.jit_mem.ExecPool.init(allocator);
    var pool_alive = true;
    defer if (pool_alive) pool.deinit();

    var handles: [12]?jit.jit_mem.ExecMemory = @splat(null);
    defer {
        for (&handles) |*slot| {
            if (slot.*) |*mem| {
                mem.deinit();
                slot.* = null;
            }
        }
    }

    // Empty code must return error.EmptyCode.
    try std.testing.expectError(error.EmptyCode, pool.create(&.{}));

    const sizes = [_]usize{
        1,          4,          63,             64,         65,
        4095,       4096,       4097,           16 * 1024,  64 * 1024,
        128 * 1024, 256 * 1024, 256 * 1024 + 1, 300 * 1024,
    };

    var i: usize = 0;
    while (i + 1 < input.len and i < 64) : (i += 2) {
        const op = input[i];
        const arg = input[i + 1];
        const slot_idx = arg % handles.len;

        switch (op % 4) {
            0, 1 => { // Allocate in pool (re-init pool if retired earlier)
                if (!pool_alive) {
                    pool = jit.jit_mem.ExecPool.init(allocator);
                    pool_alive = true;
                }
                if (handles[slot_idx]) |*old| {
                    old.deinit();
                    handles[slot_idx] = null;
                }
                const sz = sizes[(op >> 2) % sizes.len];
                const mem = try pool.create(scratch[0..sz]);
                try std.testing.expectEqual(sz, mem.code_len);
                handles[slot_idx] = mem;
            },
            2 => { // Out-of-order deinit + idempotent second deinit
                if (handles[slot_idx]) |*mem| {
                    mem.deinit();
                    mem.deinit();
                    handles[slot_idx] = null;
                }
            },
            else => { // Retire pool BEFORE remaining ExecMemory.deinit() calls
                if (pool_alive) {
                    pool.deinit();
                    pool_alive = false;
                }
            },
        }
    }
}

// =============================================================================
// 5. JumpDests + ColdJumpState + BlockSchedule Invariants Fuzzer
// =============================================================================

pub fn fuzzJumpDestsAndBlockSchedule(_: void, input: []const u8) anyerror!void {
    if (input.len < 4) return;
    const allocator = fuzz_alloc.get();

    // Build bytecode with dense PUSH32 chains containing 0x5B + >8 real JUMPDESTs.
    var code = std.ArrayList(u8).empty;
    defer code.deinit(allocator);

    const mode = input[0] % 3;
    const body = input[1..];
    switch (mode) {
        0 => { // Raw fuzzer bytes (capped to 1024)
            const n = @min(body.len, 1024);
            try code.appendSlice(allocator, body[0..n]);
        },
        1 => { // Dense PUSH32 chains with embedded 0x5B + interspersed real JUMPDESTs
            var i: usize = 0;
            while (i < body.len and code.items.len < 1024) : (i += 1) {
                const b = body[i];
                switch (b % 4) {
                    0 => { // PUSH32 filled with 0x5B (fake JUMPDESTs!)
                        try code.append(allocator, 0x7F);
                        for (0..32) |_| try code.append(allocator, 0x5B);
                        try code.append(allocator, 0x50); // POP
                    },
                    1 => try code.appendSlice(allocator, &.{ 0x5B, 0x5F, 0x50 }), // Real JUMPDEST + PUSH0 + POP
                    2 => { // PUSH1..PUSH16 with 0x5B payload
                        const width: u8 = 1 + (b % 16);
                        try code.append(allocator, 0x5F + width);
                        for (0..width) |_| try code.append(allocator, 0x5B);
                        try code.append(allocator, 0x50);
                    },
                    else => try code.appendSlice(allocator, &.{ 0x5B, 0x58, 0x50 }), // Real JUMPDEST + PC + POP
                }
            }
        },
        else => { // Control-flow blocks with >12 real JUMPDESTs for BlockSchedule testing
            for (0..14) |k| {
                const b = if (k < body.len) body[k] else @as(u8, @truncate(k));
                try code.appendSlice(allocator, &.{ 0x5B, 0x60, b, 0x50 });
                if ((b & 1) != 0) {
                    try code.appendSlice(allocator, &.{ 0x60, 0x00, 0x60, 0x00, 0x57 }); // PUSH0 PUSH0 JUMPI
                }
            }
            try code.append(allocator, 0x00);
        },
    }

    if (code.items.len == 0) return;

    // Linear reference oracle for valid JUMPDESTs and instruction boundaries.
    const valid_jd = try allocator.alloc(bool, code.items.len);
    defer allocator.free(valid_jd);
    @memset(valid_jd, false);
    var inst_pcs = std.ArrayList(usize).empty;
    defer inst_pcs.deinit(allocator);

    var pc: usize = 0;
    while (pc < code.items.len) {
        try inst_pcs.append(allocator, pc);
        const op = code.items[pc];
        if (op == 0x5B) valid_jd[pc] = true;
        pc += if (op >= 0x60 and op <= 0x7F) @as(usize, op - 0x5F) + 1 else 1;
    }

    // Part A: JumpDests + ColdJumpState differential check vs linear oracle.
    const Baseline = Tier0Vm.Baseline;
    const Blocks = Baseline.Blocks;
    const JumpDestsType = @TypeOf(@as(Blocks, undefined).jumpdests);

    const bits = try allocator.alloc(u8, JumpDestsType.bitmapLen(code.items.len));
    defer allocator.free(bits);
    var jd = JumpDestsType.init(code.items.len, bits);

    var cold = Baseline.ColdJumpState{};
    defer if (cold.own_jumpdests) |*own| allocator.free(own.bits);
    var looping = false;

    // Query in fuzzer order (including OOB targets, back-jumps, and >8 valid JDs).
    for (body, 0..) |b, idx| {
        const target: usize = if (idx % 7 == 0)
            code.items.len + @as(usize, b & 7)
        else
            (@as(usize, b) * 13 + idx * 7) % code.items.len;
        const expected_valid = target < code.items.len and valid_jd[target];

        try std.testing.expectEqual(expected_valid, jd.contains(code.items, target));
        const local_res = JumpDestsType.validateLocal(code.items, target);
        if (local_res != .need_scan) {
            try std.testing.expectEqual(expected_valid, local_res == .valid);
        }
        const fake_pc = if (target < code.items.len) @min(code.items.len - 1, target + (b & 3)) else 0;
        const cold_res = cold.validate(code.items, target, fake_pc, allocator, &looping);
        try std.testing.expect(cold_res != .allocation_error);
        try std.testing.expectEqual(expected_valid, cold_res == .valid);
    }

    // Also probe every real JUMPDEST to force >8 inline JD spill to bitmap.
    for (valid_jd, 0..) |is_jd, t| {
        if (!is_jd) continue;
        try std.testing.expect(jd.contains(code.items, t));
        const cold_res = cold.validate(code.items, t, t, allocator, &looping);
        try std.testing.expectEqual(.valid, cold_res);
    }

    // Part B: BlockSchedule visit / visitEager / publish / link invariants.
    var blocks = try Blocks.init(allocator, code.items.len);
    defer blocks.deinit();
    var scratch = Blocks.Scratch.init(allocator);
    defer scratch.deinit();

    for (body, 0..) |b, idx| {
        if (inst_pcs.items.len == 0) break;
        const entry_pc = inst_pcs.items[(@as(usize, b) + idx) % inst_pcs.items.len];
        const was_ready = blocks.isReady(entry_pc);
        const head = if ((b & 1) == 0)
            try blocks.visit(&scratch, code.items, entry_pc)
        else
            try blocks.visitEager(&scratch, code.items, entry_pc);
        if (was_ready) {
            try std.testing.expect(blocks.isReady(entry_pc));
        }
        if (head) |h| {
            try std.testing.expect(blocks.isReady(entry_pc));
            if (code.items[entry_pc] == 0x5B) {
                try std.testing.expectEqual(h, blocks.readyJumpTarget(entry_pc).?);
            } else {
                try std.testing.expect(blocks.readyJumpTarget(entry_pc) == null);
            }
            // Exercise `link` on a no-op/dynamic exit (never corrupts state).
            blocks.link(.{ .kind = .dynamic, .pc = entry_pc, .stub = null }, h);
        }
        try std.testing.expect(blocks.readyCount() <= inst_pcs.items.len);
        try std.testing.expect(blocks.seenCount() >= blocks.readyCount());
        try std.testing.expect(blocks.byteSize() > 0);
    }
}

// =============================================================================
// 6. TcoTier0 Fast Paths Fuzzer (ColdVm vs WarmVm)
// =============================================================================

pub fn fuzzTcoTier0FastPaths(_: void, input: []const u8) anyerror!void {
    if (input.len < 4) return;
    const allocator = fuzz_alloc.get();

    const mode = input[0] % 4;
    const seed_byte = input[1];
    const gas_limit: u64 = 30_000 + @as(u64, input[2]) * 1_000;
    const payload = input[3..];

    var code = std.ArrayList(u8).empty;
    defer code.deinit(allocator);

    const i64_edges = [_]u256{
        0,
        1,
        (@as(u256, 1) << 63) - 1,
        @as(u256, 1) << 63,
        (@as(u256, 1) << 64) - 1,
        @as(u256, 1) << 64,
        std.math.maxInt(u256),
        std.math.maxInt(u256) - 1,
        @bitCast(@as(i256, std.math.minInt(i64))),
        @bitCast(@as(i256, std.math.minInt(i64)) - 1),
        @as(u256, 1) << 255,
    };

    switch (mode) {
        0 => { // fitsI64Limbs boundaries across ADD/SUB/MUL/LT/GT/SLT/SGT/EQ/SHL/SHR/SAR
            const ops = [_]u8{ 0x01, 0x02, 0x03, 0x10, 0x11, 0x12, 0x13, 0x14, 0x1B, 0x1C, 0x1D };
            var i: usize = 0;
            while (i + 2 < payload.len and code.items.len < 360) : (i += 3) {
                const a = i64_edges[payload[i] % i64_edges.len];
                const b = i64_edges[payload[i + 1] % i64_edges.len];
                const op = ops[payload[i + 2] % ops.len];
                try appendPushU256(allocator, &code, b);
                try appendPushU256(allocator, &code, a);
                try code.append(allocator, op);
                try code.appendSlice(allocator, &.{ 0x60, 0x00, 0x52 });
            }
            try code.appendSlice(allocator, &.{ 0x60, 0x20, 0x60, 0x00, 0xF3 });
        },
        1 => { // PUSH1..PUSH32 near code.len sentinel (truncated PUSH at end of code!)
            const width: u8 = 1 + (seed_byte % 32);
            const trunc: u8 = if (payload.len > 0) payload[0] % (width + 1) else 0;
            // Prefix with a few normal ops, then truncated PUSH at very end of bytecode.
            try code.appendSlice(allocator, &.{ 0x60, 0x01, 0x60, 0x02, 0x01, 0x50 });
            try code.append(allocator, 0x5F + width);
            for (0..trunc) |k| {
                const byte: u8 = if (k < payload.len) payload[k] else @truncate(k + 1);
                try code.append(allocator, byte);
            }
        },
        2 => { // mcopyInline / calldatacopyInline / returndatacopyInline
            // Call CONTRACT_B first to populate returndata (32 bytes).
            try code.appendSlice(allocator, &.{
                0x60, 0x20,                 0x60, 0x00, 0x60, 0x00, 0x60, 0x00,
                0x60, CONTRACT_B.bytes[19], 0x61, 0x75, 0x30, 0xFA, 0x50,
            });
            var i: usize = 0;
            while (i + 2 < payload.len and code.items.len < 300) : (i += 3) {
                const sel = payload[i];
                const off = payload[i + 1] & 0x3F;
                const sz = payload[i + 2] & 0x3F;
                switch (sel % 3) {
                    0 => try code.appendSlice(allocator, &.{ 0x60, sz, 0x60, off, 0x60, (off +% 3) & 0x3F, 0x5E }), // MCOPY
                    1 => try code.appendSlice(allocator, &.{ 0x60, sz, 0x60, off, 0x60, 0x00, 0x37 }), // CALLDATACOPY
                    else => try code.appendSlice(allocator, &.{ 0x60, sz & 0x1F, 0x60, off & 0x1F, 0x60, 0x20, 0x3E }), // RETURNDATACOPY
                }
            }
            try code.appendSlice(allocator, &.{ 0x60, 0x60, 0x60, 0x00, 0xF3 });
        },
        else => { // opSload / opSstore fast paths
            var i: usize = 0;
            while (i + 2 < payload.len and code.items.len < 300) : (i += 3) {
                const op = payload[i];
                const slot = payload[i + 1] & 0x03;
                const val = payload[i + 2];
                if ((op & 1) == 0) {
                    try code.appendSlice(allocator, &.{ 0x60, val, 0x60, slot, 0x55 });
                } else {
                    try code.appendSlice(allocator, &.{ 0x60, slot, 0x54, 0x60, 0x00, 0x52 });
                }
            }
            try code.appendSlice(allocator, &.{ 0x60, 0x20, 0x60, 0x00, 0xF3 });
        },
    }

    const code_b = [_]u8{ 0x60, 0x42, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3 };
    const calldata = if (payload.len > 64) payload[0..64] else payload;

    var s_cold = try runVm(Tier0Vm, allocator, code.items, &code_b, calldata, gas_limit, 0, seed_byte, 1);
    defer s_cold.deinit(allocator);
    var s_warm = try runVm(Tier1FusionOnVm, allocator, code.items, &code_b, calldata, gas_limit, 0, seed_byte, 1);
    defer s_warm.deinit(allocator);
    try Snapshot.expectEqual(s_warm, s_cold);
}

// =============================================================================
// 7. JIT Fast Paths & Projected Shift Fuzzer
// =============================================================================

pub fn fuzzJitFastPathsAndProjectedShift(_: void, input: []const u8) anyerror!void {
    if (input.len < 4) return;
    const allocator = fuzz_alloc.get();

    const mode = input[0] % 4;
    const seed_byte = input[1];
    const gas_limit: u64 = switch (input[2] % 4) {
        0 => 21_100 + @as(u64, input[3]) * 4, // tight gas budget
        1 => 22_000 + @as(u64, input[3]) * 32,
        2 => 60_000,
        else => 500_000,
    };
    const payload = input[3..];

    var code = std.ArrayList(u8).empty;
    defer code.deinit(allocator);

    switch (mode) {
        0 => { // MLOAD / CALLDATALOAD + PUSH1(192..255) + SHR / SAR
            try code.appendSlice(allocator, &.{ 0x60, 0x00, 0x35, 0x60, 0x00, 0x52 });
            var i: usize = 0;
            while (i + 1 < payload.len and code.items.len < 300) : (i += 2) {
                const shift: u8 = 192 + (payload[i] % 64);
                const use_mload = (payload[i + 1] & 1) != 0;
                const shift_op: u8 = if ((payload[i + 1] & 2) != 0) 0x1D else 0x1C; // SAR or SHR
                const off: u8 = (payload[i + 1] >> 2) & 0x1F;
                try code.appendSlice(allocator, &.{
                    0x60, off,   if (use_mload) @as(u8, 0x51) else @as(u8, 0x35),
                    0x60, shift, shift_op,
                    0x60, 0x20,  0x52,
                });
            }
            try code.appendSlice(allocator, &.{ 0x60, 0x40, 0x60, 0x00, 0xF3 });
        },
        1 => { // Constant DIV / MOD / SDIV with non-power-of-two and d >= 2^63
            const divisors = [_]u256{
                3,
                7,
                10,
                1_000_000_007,
                (@as(u256, 1) << 63) + 1,
                0xFFFF_FFFF_FFFF_FFFB,
                (@as(u256, 1) << 64) + 3,
                (@as(u256, 1) << 127) + 9,
            };
            const div_ops = [_]u8{ 0x04, 0x05, 0x06, 0x07 };
            var i: usize = 0;
            while (i + 1 < payload.len and code.items.len < 320) : (i += 2) {
                const d = divisors[payload[i] % divisors.len];
                const op = div_ops[payload[i + 1] % div_ops.len];
                try appendPushU256(allocator, &code, d);
                try code.appendSlice(allocator, &.{ 0x60, (payload[i + 1] & 0x1F), 0x35, op, 0x60, 0x00, 0x52 });
            }
            try code.appendSlice(allocator, &.{ 0x60, 0x20, 0x60, 0x00, 0xF3 });
        },
        2 => { // Sequential MSTORE bump writes crossing initial memory_cap (4096 bytes)
            // Loop writing 160 words (5120 bytes > 4096 initial cap)
            const words: u16 = 128 + @as(u16, seed_byte % 48);
            try code.appendSlice(allocator, &.{ 0x60, 0x00 }); // off = 0
            const loop_pc = code.items.len;
            try code.appendSlice(allocator, &.{
                0x5B, // JUMPDEST
                0x80, 0x61, @truncate((words * 32) >> 8), @truncate(words * 32), 0x11, 0x15, // !(off < limit)
                0x60, @intCast(loop_pc + 20), 0x57, // JUMPI done
                0x80, 0x80, 0x52, // MSTORE(off, off)
                0x60, 0x20, 0x01, // off += 32
                0x60, @intCast(loop_pc), 0x56, // JUMP loop
                0x5B, // done
                0x59, 0x60, 0x00, 0x52, // MSTORE(0, MSIZE)
                0x60, 0x20, 0x60, 0x00,
                0xF3,
            });
        },
        else => { // GAS mid-block interleaved with MLOAD/MSTORE/ISZERO/JUMPI at tight budgets
            try code.appendSlice(allocator, &.{
                0x60, 0x00, 0x35, // x = calldata[0]
                0x5A, 0x60, 0x00, 0x52, // MSTORE(0, GAS)
                0x60, 0x00, 0x51, // MLOAD(0)
                0x01, // x + gas
                0x80, 0x60, 0x20, 0x52, // MSTORE(32, x + gas)
                0x5A, 0x01, // + GAS
                0x80, 0x15, // ISZERO
                0x60, 0x1F, 0x57, // JUMPI 31
                0x5A, 0x60, 0x40, 0x52, // MSTORE(64, GAS)
                0x60, 0x60, 0x60, 0x00,
                0xF3,
                0x5B, // pc=31
                0x5A,
                0x60,
                0x00,
                0x52,
                0x60,
                0x20,
                0x60,
                0x00,
                0xF3,
            });
        },
    }

    const calldata = if (payload.len > 64) payload[0..64] else payload;
    var s_plain = try runVm(Tier1FusionOnVm, allocator, code.items, &.{0x00}, calldata, gas_limit, 0, seed_byte, 1);
    defer s_plain.deinit(allocator);
    var s_jit = try runVm(Tier2JitVm, allocator, code.items, &.{0x00}, calldata, gas_limit, 0, seed_byte, 1);
    defer s_jit.deinit(allocator);
    try Snapshot.expectEqual(s_plain, s_jit);
}

// =============================================================================
// 8. JIT Keccak & Copy Direct Fuzzer
// =============================================================================

pub fn fuzzJitKeccakAndCopyDirect(_: void, input: []const u8) anyerror!void {
    if (input.len < 4) return;
    const allocator = fuzz_alloc.get();

    const seed_byte = input[0];
    const gas_limit: u64 = 25_000 + @as(u64, input[1]) * 2_000;
    const ret_len_idx = input[2] % 6;
    const payload = input[3..];

    const lens = [_]u256{ 0, 1, 31, 32, 33, 64, 65, 1024 };
    const huge_offsets = [_]u256{ 0, 1, 31, 32, 64, @as(u256, 1) << 40, @as(u256, 1) << 64, std.math.maxInt(u256) };

    // Callee B returns `ret_sz` bytes so RETURNDATACOPY has real data.
    const ret_sz: u8 = switch (ret_len_idx) {
        0 => 0,
        1 => 1,
        2 => 31,
        3 => 32,
        4 => 64,
        else => 65,
    };
    const code_b = [_]u8{
        0x60, 0xAB,   0x60, 0x00, 0x52,
        0x60, 0xCD,   0x60, 0x20, 0x52,
        0x60, ret_sz, 0x60, 0x00, 0xF3,
    };

    var code_a = std.ArrayList(u8).empty;
    defer code_a.deinit(allocator);

    // Populate memory & returndata first.
    try code_a.appendSlice(allocator, &.{
        0x60, 0x55, 0x60, 0x00, 0x52,
        0x60, 0x00, 0x60, 0x00, 0x60,
        0x00, 0x60, 0x00, 0x60, CONTRACT_B.bytes[19],
        0x61, 0x75, 0x30, 0xFA, 0x50,
    });

    var i: usize = 0;
    while (i + 2 < payload.len and code_a.items.len < 340) : (i += 3) {
        const op = payload[i];
        const sz = lens[payload[i + 1] % lens.len];
        const src_off = huge_offsets[payload[i + 2] % huge_offsets.len];
        const dst_off: u256 = (payload[i + 2] >> 3) & 0x3F;
        switch (op % 4) {
            0 => { // KECCAK256
                const k_off: u256 = if (sz == 0) src_off else dst_off;
                try appendPushU256(allocator, &code_a, sz);
                try appendPushU256(allocator, &code_a, k_off);
                try code_a.appendSlice(allocator, &.{ 0x20, 0x60, 0x00, 0x52 });
            },
            1 => { // CALLDATACOPY
                try appendPushU256(allocator, &code_a, sz);
                try appendPushU256(allocator, &code_a, src_off);
                try appendPushU256(allocator, &code_a, dst_off);
                try code_a.append(allocator, 0x37);
            },
            2 => { // CODECOPY
                try appendPushU256(allocator, &code_a, sz);
                try appendPushU256(allocator, &code_a, src_off);
                try appendPushU256(allocator, &code_a, dst_off);
                try code_a.append(allocator, 0x39);
            },
            else => { // RETURNDATACOPY
                try appendPushU256(allocator, &code_a, sz);
                try appendPushU256(allocator, &code_a, src_off);
                try appendPushU256(allocator, &code_a, dst_off);
                try code_a.append(allocator, 0x3E);
            },
        }
    }
    try code_a.appendSlice(allocator, &.{ 0x60, 0x60, 0x60, 0x00, 0xF3 });

    const calldata = if (payload.len > 96) payload[0..96] else payload;
    var s_plain = try runVm(Tier1FusionOnVm, allocator, code_a.items, &code_b, calldata, gas_limit, 0, seed_byte, 2);
    defer s_plain.deinit(allocator);
    var s_jit_nocache = try runVm(Tier2JitVm, allocator, code_a.items, &code_b, calldata, gas_limit, 0, seed_byte, 2);
    defer s_jit_nocache.deinit(allocator);
    var s_jit_cache = try runVm(Tier2JitKeccakCacheVm, allocator, code_a.items, &code_b, calldata, gas_limit, 0, seed_byte, 2);
    defer s_jit_cache.deinit(allocator);

    try Snapshot.expectEqual(s_plain, s_jit_nocache);
    try Snapshot.expectEqual(s_plain, s_jit_cache);
}

// =============================================================================
// 9. JIT RunGuard Fallback Fuzzer
// =============================================================================

const FallbackRefusingHost = struct {
    fn grow(ctx: *jit.JitContext, new_len: usize) callconv(.c) u32 {
        if (new_len > 64) return @backingInt(jit.ExitCode.fallback);
        return jit.helpers.memoryGrow(ctx, new_len);
    }
};

pub fn fuzzJitRunGuardFallback(_: void, input: []const u8) anyerror!void {
    if (input.len < 4) return;
    const allocator = fuzz_alloc.get();

    const budget: u64 = input[0];
    const flags = input[1];
    const gas_in: i64 = if ((flags & 0x01) != 0) -1 else 100 + @as(i64, input[2]) * 100;
    const replay_halts = (flags & 0x02) != 0;
    const null_keccak = (flags & 0x04) != 0;
    const refuse_grow = (flags & 0x08) != 0;
    const prog_sel = input[3] % 4;

    // 1. Validate RunGuard error paths with malformed JitContext.
    {
        const frame = try allocator.create(jit.Frame);
        defer allocator.destroy(frame);
        frame.init(1000, &.{}, &jit.default_helpers);
        defer frame.deinit();

        const guard = jit.RunGuard{ .uses_keccak = false, .replay_exceptional_halts = replay_halts };
        const DummyEngine = struct {
            pub fn enter(_: @This(), _: *jit.JitContext) error{}!u32 {
                return @backingInt(jit.ExitCode.fallback);
            }
        };

        // Misaligned memory_len -> InvalidContext
        frame.ctx.memory_len = 13;
        try std.testing.expectError(error.InvalidContext, guard.run(&frame.ctx, DummyEngine{}));
        frame.ctx.memory_len = 0;

        // Wrong memory_cost -> InvalidContext
        frame.ctx.memory_cost = 999;
        try std.testing.expectError(error.InvalidContext, guard.run(&frame.ctx, DummyEngine{}));
        frame.ctx.memory_cost = 0;

        // Valid context returning .fallback restores entry state cleanly.
        const exit = try guard.run(&frame.ctx, DummyEngine{});
        try std.testing.expectEqual(jit.ExitCode.fallback, exit);
        try std.testing.expectEqual(@as(i64, 1000), frame.ctx.gas_remaining);
        try std.testing.expectEqual(frame.ctx.stack_base, frame.ctx.stack_ptr);
        try std.testing.expectEqual(@as(usize, 0), frame.ctx.memory_len);
        try std.testing.expectEqual(@as(u64, 0), frame.ctx.memory_cost);
        try std.testing.expectEqual(@as(usize, 0), frame.ctx.output_len);
    }

    // 2. Native execution through Program.run with random budget & nulled helpers.
    if (comptime !jit.compiler.native_supported) return;

    const programs = [_][]const u8{
        // Loop writing memory and computing fibonacci-like sum
        &.{ 0x60, 0x00, 0x60, 0x01, 0x60, 0x10, 0x5B, 0x80, 0x15, 0x60, 0x18, 0x57, 0x60, 0x01, 0x90, 0x03, 0x91, 0x81, 0x01, 0x90, 0x91, 0x60, 0x06, 0x56, 0x5B, 0x50, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3 },
        // KECCAK256 after MSTORE
        &.{ 0x60, 0x01, 0x5F, 0x52, 0x60, 0x20, 0x5F, 0x20, 0x5F, 0x52, 0x60, 0x20, 0x5F, 0xF3 },
        // Large memory growth MSTORE(0x200, 9)
        &.{ 0x60, 0x07, 0x5F, 0x52, 0x60, 0x09, 0x61, 0x02, 0x00, 0x52, 0x00 },
        // Exceptional halt after MSTORE (INVALID opcode 0xFE)
        &.{ 0x60, 0x01, 0x5F, 0x52, 0xFE },
    };

    var opts = jit.Options.forFork(.osaka);
    opts.instruction_budget = true;
    opts.replay_exceptional_halts = replay_halts;

    var prog = (try jit.compile(allocator, programs[prog_sel], opts)) orelse return;
    defer prog.deinit();

    var helpers = jit.default_helpers;
    helpers.host = .{}; // All HostHelpers nulled
    if (null_keccak) helpers.keccak256 = null;
    if (refuse_grow) helpers.memory_grow = &FallbackRefusingHost.grow;

    const frame = try allocator.create(jit.Frame);
    defer allocator.destroy(frame);
    frame.init(gas_in, &.{}, &helpers);
    defer frame.deinit();
    frame.ctx.instruction_budget = budget;

    const entry_gas = frame.ctx.gas_remaining;
    const entry_sp = frame.ctx.stack_ptr;
    const entry_mem_len = frame.ctx.memory_len;
    const entry_mem_cost = frame.ctx.memory_cost;

    const exit = try prog.run(&frame.ctx);
    if (exit == .fallback) {
        try std.testing.expectEqual(entry_gas, frame.ctx.gas_remaining);
        try std.testing.expectEqual(entry_sp, frame.ctx.stack_ptr);
        try std.testing.expectEqual(entry_mem_len, frame.ctx.memory_len);
        try std.testing.expectEqual(entry_mem_cost, frame.ctx.memory_cost);
        try std.testing.expectEqual(@as(usize, 0), frame.ctx.output_offset);
        try std.testing.expectEqual(@as(usize, 0), frame.ctx.output_len);
        try std.testing.expectEqual(@backingInt(jit.ExitCode.fallback), frame.ctx.exit_code);
    }
}

// =============================================================================
// 10. JIT Ski-Rental Admission Fuzzer
// =============================================================================

pub fn fuzzJitSkiRentalAdmission(_: void, input: []const u8) anyerror!void {
    if (input.len < 6) return;
    const allocator = fuzz_alloc.get();

    // Part A: Fuzz jit.jit_cache.Cache with online Ski-Rental admission (.self_gas / .ski_rental_ticks).
    const capacity: usize = 1 + @as(usize, input[0] % 8);
    const hot_threshold: u32 = 1 + @as(u32, input[1] % 4);
    const admission: jit.AdmissionPolicy = if ((input[2] & 1) == 0) .self_gas else .ski_rental_ticks;
    const content_addressed: bool = (input[2] & 2) != 0;
    const record_compile_timing: bool = (input[2] & 4) != 0;
    const min_code_bytes: u32 = switch ((input[2] >> 3) & 3) {
        0 => 0,
        1 => 16,
        2 => 32,
        else => 64,
    };
    const gas_min: u64 = 256 + @as(u64, input[3]) * 64;
    const gas_per_byte: u64 = @as(u64, input[4] & 0x3F);
    const ski_mult_x10: u32 = 1 + @as(u32, input[4] >> 2);
    const compile_floor_bytes: u32 = 16 + @as(u32, input[5] & 0x3F) * 4;
    const decay_interval: u32 = 4 + @as(u32, input[5] >> 2);

    var cache = try jit.jit_cache.AssemblyCache.init(allocator, .{
        .capacity = capacity,
        .hot_threshold = hot_threshold,
        .admission = admission,
        .min_code_bytes = min_code_bytes,
        .gas_min = gas_min,
        .gas_per_byte = gas_per_byte,
        .ski_mult_x10 = ski_mult_x10,
        .compile_floor_bytes = compile_floor_bytes,
        .content_addressed = content_addressed,
        .record_compile_timing = record_compile_timing,
    });
    defer cache.deinit();
    cache.decay_interval = decay_interval;

    const forks = [_]jit.Options{
        jit.Options.forFork(.tangerine_whistle),
        jit.Options.forFork(.spurious_dragon),
        jit.Options.forFork(.cancun),
        jit.Options.forFork(.osaka),
    };

    const PinRec = struct {
        prog: *const jit.Assembly,
        hash: [32]u8,
        code: [80]u8,
        code_len: usize,
        opts: jit.Options,
    };
    var pinned: [8]?PinRec = @splat(null);
    defer {
        for (&pinned) |*slot| {
            if (slot.*) |rec| {
                cache.unpin(rec.prog);
                slot.* = null;
            }
        }
    }

    var i: usize = 6;
    while (i + 2 < input.len and i < 512) : (i += 3) {
        const op = input[i];
        const arg = input[i + 1];
        const work_arg = input[i + 2];

        // Intentional 64-bit tag collisions (id % 3 shares prefix).
        const id: u8 = arg % 16;
        var hash: [32]u8 = @splat(id);
        std.mem.writeInt(u64, hash[0..8], @as(u64, id % 3), .little);
        const opts = forks[(op >> 5) % forks.len];

        var code_buf: [80]u8 = @splat(0x00);
        var code_len: usize = 16 + @as(usize, id % 5) * 16;
        if (id == 15) {
            // Ineligible code (SLOAD without stateful=true) above max min_code_bytes.
            code_buf[0] = 0x60;
            code_buf[1] = 0x00;
            code_buf[2] = 0x54;
            code_buf[3] = 0x00;
            code_len = 72;
        } else if (id == 14) {
            // Tiny stub below min_code_bytes when min_code_bytes >= 16.
            code_buf[0] = 0x60;
            code_buf[1] = 0x01;
            code_buf[2] = 0x50;
            code_buf[3] = 0x00;
            code_len = 4;
        } else {
            code_buf[0] = 0x60;
            code_buf[1] = id;
            code_buf[2] = 0x50;
            code_buf[3] = 0x00;
        }
        const code = code_buf[0..code_len];

        switch (op & 0x07) {
            0, 1 => { // lookupWith
                const prev_compiles = cache.compiles;
                const got = try cache.lookupWith(&hash, code, opts);
                if (id == 15) try std.testing.expect(got == null);
                if (min_code_bytes > 0 and code_len < min_code_bytes) {
                    try std.testing.expect(got == null);
                }
                if (cache.compiles > prev_compiles and min_code_bytes > 0) {
                    try std.testing.expect(code_len >= min_code_bytes);
                }
                if (got) |prog| {
                    if ((op & 0x08) != 0) {
                        for (&pinned) |*slot| {
                            if (slot.* == null) {
                                cache.pin(prog);
                                slot.* = .{
                                    .prog = prog,
                                    .hash = hash,
                                    .code = code_buf,
                                    .code_len = code_len,
                                    .opts = opts,
                                };
                                break;
                            }
                        }
                    }
                }
            },
            2, 3, 4 => { // recordWork (normal, preemption spike, saturation boundaries)
                const self_gas: u64 = switch (work_arg % 6) {
                    0 => 0,
                    1 => 100 + @as(u64, work_arg) * 8,
                    2 => 5_000 + @as(u64, work_arg) * 256,
                    3 => 550_000, // crosses cold bootstrap 500k gas threshold
                    4 => 10, // tiny gas paired with huge ticks (preemption spike)
                    else => std.math.maxInt(u64), // saturation / no-wrap test
                };
                const self_ticks: u64 = switch ((work_arg >> 2) % 5) {
                    0 => 0,
                    1 => 1 + @as(u64, work_arg) * 32,
                    2 => 10_000 + @as(u64, work_arg) * 4_096,
                    3 => 1_000_000_000,
                    else => std.math.maxInt(u64), // saturation / no-wrap test
                };
                cache.recordWork(&hash, code.len, opts, self_gas, self_ticks);
            },
            5 => { // Verify a pinned entry was never evicted
                const p_idx = arg % pinned.len;
                if (pinned[p_idx]) |rec| {
                    const again = try cache.lookupWith(&rec.hash, rec.code[0..rec.code_len], rec.opts);
                    try std.testing.expect(again != null);
                    try std.testing.expectEqual(rec.prog, again.?);
                }
            },
            6 => { // Unpin a slot
                const p_idx = arg % pinned.len;
                if (pinned[p_idx]) |rec| {
                    cache.unpin(rec.prog);
                    pinned[p_idx] = null;
                }
            },
            else => { // Hash collision with different bytes / length
                var alt_code: [20]u8 = @splat(0x00);
                alt_code[0] = 0x60;
                alt_code[1] = id ^ 0xFF;
                alt_code[2] = 0x50;
                alt_code[3] = 0x00;
                _ = try cache.lookupWith(&hash, &alt_code, opts);
            },
        }

        // Core cache & Ski-Rental invariants after every operation.
        try std.testing.expect(cache.isConsistent());
        try std.testing.expect(cache.compiled_count <= capacity);
        try std.testing.expectEqual(cache.len(), cache.compiled_count);
        try std.testing.expect(cache.compiles >= cache.evictions);
        try std.testing.expectEqual(cache.compiled_count, cache.compiles - cache.evictions);
        if (admission == .ski_rental_ticks and cache.compiles > 0) {
            try std.testing.expect(cache.ticks_per_byte_q8 > 0);
            try std.testing.expectEqual(@as(u32, @intCast(cache.compiles)), cache.cal_samples);
        }
        for (cache.entries[0..cache.count]) |entry| {
            try std.testing.expect(entry.work_per_hit >= 1);
            if (min_code_bytes > 0) {
                try std.testing.expect(entry.code_len >= min_code_bytes);
            }
        }
    }

    // Part B: EVM differential check (enable_jit=true with Ski-Rental vs enable_jit=false)
    // across repeated calls to looping & straight-line contracts.
    const seed_byte = input[0];
    const gas_limit: u64 = 50_000 + @as(u64, input[1]) * 1_000;
    const is_loop = (input[2] & 0x20) != 0;
    const repeat_calls: usize = 3 + @as(usize, input[3] % 4); // 3..6 calls to trigger promotion

    var code_a = std.ArrayList(u8).empty;
    defer code_a.deinit(allocator);
    if (is_loop) {
        // Bounded loop + storage update (length > 16 bytes so eligible under tier_policy.min_code_bytes=16).
        const iters: u8 = 4 + (input[4] % 16);
        try code_a.appendSlice(allocator, &.{
            0x60, 0x00, 0x54, // acc = SLOAD(0)
            0x60, iters, // n = iters
            0x5B, // pc=5: JUMPDEST
            0x80, 0x15, // ISZERO(n)
            0x60, 0x18, 0x57, // PUSH1 24; JUMPI done
            0x80, 0x82, 0x01, // acc + n
            0x91, 0x50, // replace acc
            0x60, 0x01, 0x90, 0x03, // n - 1
            0x60, 0x05, 0x56, // JUMP 5
            0x5B, // pc=24: done
            0x50, // pop n
            0x80, 0x60, 0x00, 0x55, // SSTORE(0, acc)
            0x60, 0x00, 0x52, // MSTORE(0, acc)
            0x60, 0x20, 0x60, 0x00, 0xF3, // RETURN(0, 32)
        });
    } else {
        // Straight-line arithmetic + storage + memory contract (>= 24 bytes).
        const imm1 = input[4];
        const imm2 = input[5];
        try code_a.appendSlice(allocator, &.{
            0x60, 0x00, 0x54, // SLOAD(0)
            0x60, imm1, 0x01, // + imm1
            0x60, imm2 | 1, 0x02, // * (imm2 | 1)
            0x60, 0x00, 0x35, 0x18, // ^ CALLDATALOAD(0)
            0x80, 0x60, 0x00, 0x55, // SSTORE(0, v)
            0x60, 0x00, 0x52, // MSTORE(0, v)
            0x60, 0x20, 0x60, 0x00, 0xF3, // RETURN(0, 32)
        });
    }
    const code_b = [_]u8{ 0x60, 0x01, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3 };
    const calldata = if (input.len > 32) input[0..32] else input;

    var s_plain = try runVm(Tier1FusionOnVm, allocator, code_a.items, &code_b, calldata, gas_limit, 0, seed_byte, repeat_calls);
    defer s_plain.deinit(allocator);
    var s_ski_gas = try runVm(Tier2SkiGasVm, allocator, code_a.items, &code_b, calldata, gas_limit, 0, seed_byte, repeat_calls);
    defer s_ski_gas.deinit(allocator);
    var s_ski_ticks = try runVm(Tier2SkiTicksVm, allocator, code_a.items, &code_b, calldata, gas_limit, 0, seed_byte, repeat_calls);
    defer s_ski_ticks.deinit(allocator);

    try Snapshot.expectEqual(s_plain, s_ski_gas);
    try Snapshot.expectEqual(s_plain, s_ski_ticks);
}

// =============================================================================
// 11. JIT Audit Recorder & Static Profile Fuzzer
// =============================================================================

pub fn fuzzJitAuditRecorderAndStaticProfile(_: void, input: []const u8) anyerror!void {
    if (input.len < 4) return;
    const allocator = fuzz_alloc.get();

    const mode = input[0] % 4;
    const seed_byte = input[1];
    const fork_sel = input[2] % 3;
    const payload = input[3..];

    // Part A: Fuzz StaticProfile / analyzeStaticOpcodes / profileContractWithPool
    // on arbitrary random and structured bytecodes (truncated pushes, loops, dynamic jumps, host ops).
    var code = std.ArrayList(u8).empty;
    defer code.deinit(allocator);

    switch (mode) {
        0 => { // Raw arbitrary bytes (including truncated pushes, invalid opcodes)
            const n = @min(payload.len, 512);
            try code.appendSlice(allocator, payload[0..n]);
        },
        1 => { // Structured loop with JUMPDEST, ALU, memory, and backward JUMP
            const iters: u8 = 1 + (if (payload.len > 0) payload[0] % 10 else 3);
            try code.appendSlice(allocator, &.{
                0x60, 0x01, 0x60, iters,
                0x5B, // pc=4
                0x80,
                0x15,
                0x60,
                0x17,
                0x57,
                0x80,
                0x82,
                0x01,
                0x80,
                0x60,
                0x00,
                0x52,
                0x91,
                0x50,
                0x60,
                0x01,
                0x90,
                0x03,
                0x60,
                0x04,
                0x56,
                0x5B, // pc=26 (intentionally reachable or target)
                0x50,
                0x60,
                0x20,
                0x60,
                0x00,
                0xF3,
            });
            // Append fuzzer tail to exercise dead/reachable blocks.
            const tail_len = @min(payload.len, 64);
            try code.appendSlice(allocator, payload[0..tail_len]);
        },
        2 => { // Dynamic jumps + host ops (SLOAD, SSTORE, TLOAD, TSTORE, LOG, CALL, KECCAK, ENV)
            try code.appendSlice(allocator, &.{
                0x30, 0x50, // ADDRESS POP
                0x38, 0x50, // CODESIZE POP
                0x58, 0x50, // PC POP
                0x5A, 0x50, // GAS POP
                0x60, 0x00, 0x54, 0x60, 0x00, 0x55, // SLOAD SSTORE
                0x60, 0x00, 0x5C, 0x60, 0x00, 0x5D, // TLOAD TSTORE
                0x60, 0x20, 0x60, 0x00, 0x20, 0x50, // KECCAK256 POP
                0x60, 0x20, 0x60, 0x00, 0xA0, // LOG0
                0x60, 0x00, 0x35, 0x56, // CALLDATALOAD(0) -> dynamic JUMP
                0x5B, // JUMPDEST
                0x60,
                0x00,
                0x60,
                0x00,
                0x60,
                0x00,
                0x60,
                0x00,
                0x60, CONTRACT_B.bytes[19], 0x61, 0x75, 0x30, 0xFA, 0x50, // STATICCALL
                0x00,
            });
        },
        else => { // Truncated PUSH1..PUSH32 near end of code mixed with 0x5B
            const width: u8 = 1 + (seed_byte % 32);
            const trunc: u8 = if (payload.len > 0) payload[0] % (width + 1) else 0;
            try code.appendSlice(allocator, &.{ 0x5B, 0x60, 0x01, 0x60, 0x02, 0x01, 0x50 });
            try code.append(allocator, 0x5F + width);
            for (0..trunc) |k| {
                const byte: u8 = if (k < payload.len) payload[k] else 0x5B;
                try code.append(allocator, byte);
            }
        },
    }

    const base_fork: jit.Fork = switch (fork_sel) {
        0 => .shanghai,
        1 => .cancun,
        else => .osaka,
    };

    for ([_]bool{ false, true }) |stateful| {
        var opts = jit.Options.forFork(base_fork);
        opts.stateful = stateful;
        const prof = try jit.audit.analyzeStaticOpcodes(allocator, code.items, opts);

        try std.testing.expectEqual(@as(u32, @intCast(@min(code.items.len, std.math.maxInt(u32)))), prof.code_len);
        try std.testing.expect(prof.live_bytes <= prof.code_len);
        try std.testing.expect(prof.num_jumpdests <= prof.num_blocks);
        try std.testing.expect(prof.num_loops <= prof.num_blocks);
        const accounted: u32 = prof.alu_ops + prof.stack_ops + prof.mem_ops + prof.keccak_ops +
            prof.env_ops + prof.hostOps() + prof.num_static_jumps + prof.num_dynamic_jumps;
        try std.testing.expect(prof.total_live_ops >= accounted);
        try std.testing.expectEqual(prof.alu_ops + prof.stack_ops + prof.mem_ops, prof.computeOps());
        try std.testing.expectEqual(prof.storage_ops + prof.call_ops + prof.log_ops + prof.other_host_ops, prof.hostOps());
        if (prof.call_ops == 0) try std.testing.expect(!prof.isLikelyProxy());
    }

    // Exercise profileContractWithPool on the generated bytecode (1 rep to stay fast).
    {
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        var pool = jit.jit_mem.ExecPool.init(allocator);
        defer pool.deinit();
        var opts = jit.Options.forFork(base_fork);
        opts.stateful = (seed_byte & 1) != 0;
        const prof = try jit.audit.profileContractWithPool(allocator, code.items, opts, 1, &scratch, &pool);
        const accounted: u32 = prof.alu_ops + prof.stack_ops + prof.mem_ops + prof.keccak_ops +
            prof.env_ops + prof.hostOps() + prof.num_static_jumps + prof.num_dynamic_jumps;
        try std.testing.expect(prof.total_live_ops >= accounted);
        if (prof.eligible) {
            try std.testing.expect(prof.native_len > 0);
            try std.testing.expect(prof.mapped_len >= prof.native_len);
        }
    }

    // Part B: Direct AuditRecorder state-machine fuzzing (nested frames, aborts, precompiles, resets).
    {
        var rec = jit.audit.AuditRecorder.init(allocator);
        defer rec.deinit();

        var tokens: [32]usize = undefined;
        var open_count: usize = 0;

        var i: usize = 0;
        while (i + 2 < payload.len and i < 192) : (i += 3) {
            const op = payload[i];
            const a = payload[i + 1];
            const b = payload[i + 2];
            switch (op % 5) {
                0, 1 => { // beginFrame
                    if (open_count < tokens.len) {
                        const hash: ?[32]u8 = if ((a & 0x0F) == 0) null else @as([32]u8, @splat(a));
                        const addr: [20]u8 = @splat(b);
                        const gas_in: u64 = 1_000 + @as(u64, b) * 500;
                        const tok = rec.beginFrame(hash, 32 + @as(usize, a), addr, gas_in, @intCast(open_count));
                        tokens[open_count] = tok;
                        open_count += 1;
                    }
                },
                2 => { // endFrame
                    if (open_count > 0) {
                        open_count -= 1;
                        const tok = tokens[open_count];
                        const gas_left: u64 = @as(u64, b) * 200;
                        const compile_info = jit.audit.CompileEvent{
                            .compiled = (a & 1) != 0,
                            .evicted = (a & 2) != 0,
                            .rejected = (a & 4) != 0,
                            .compile_ns = @as(u64, b) * 10,
                            .native_len = 64,
                            .mapped_len = 64,
                        };
                        const fast_path: jit.audit.FastPathKind = switch ((a >> 3) % 3) {
                            0 => .general,
                            1 => .nested_static,
                            else => .nested_mutable,
                        };
                        rec.endFrame(tok, gas_left, (a & 8) != 0, compile_info, (a & 16) != 0, (a & 32) != 0, fast_path);
                    }
                },
                3 => { // abortFrame
                    if (open_count > 0) {
                        open_count -= 1;
                        const prev_events = rec.events.items.len;
                        rec.abortFrame(tokens[open_count]);
                        try std.testing.expectEqual(prev_events, rec.events.items.len);
                    }
                },
                else => { // recordPrecompile
                    rec.recordPrecompile(@as(u64, a) * 10, @as(u64, b) * 100);
                },
            }
            try std.testing.expectEqual(open_count, rec.active_depth);
            try std.testing.expectEqual(rec.contracts.items.len, rec.contract_map.count());
        }
        // Unwind any remaining open frames.
        while (open_count > 0) {
            open_count -= 1;
            rec.endFrame(tokens[open_count], 0, false, .{}, false, false, .general);
        }
        try rec.checkError();
        try std.testing.expectEqual(@as(usize, 0), rec.active_depth);
        for (rec.events.items) |ev| {
            try std.testing.expect(ev.contract_id < rec.contracts.items.len);
            try std.testing.expect(ev.self_gas <= ev.gas_forwarded);
        }
        // resetRun clears events while keeping interned contracts intact.
        const saved_contracts = rec.contracts.items.len;
        rec.resetRun();
        try std.testing.expectEqual(@as(usize, 0), rec.events.items.len);
        try std.testing.expectEqual(@as(usize, 0), rec.active_depth);
        try std.testing.expectEqual(saved_contracts, rec.contracts.items.len);
    }

    // Part C: EVM differential check with enable_jit_audit = true vs false.
    {
        var exec_a = std.ArrayList(u8).empty;
        defer exec_a.deinit(allocator);
        // Contract A: SLOAD(0), ADD seed, SSTORE(0), STATICCALL to CONTRACT_B,
        // optional IDENTITY precompile (0x04), RETURN 32 bytes.
        try exec_a.appendSlice(allocator, &.{
            0x60, 0x00, 0x54, // SLOAD(0)
            0x60, seed_byte | 1, 0x01, // + (seed_byte | 1)
            0x80, 0x60, 0x00, 0x55, // SSTORE(0, v)
            0x60,                 0x00, 0x52, // MSTORE(0, v)
            // STATICCALL CONTRACT_B (ret 32 bytes at mem[32])
            0x60,                 0x20, 0x60,
            0x20,                 0x60, 0x20,
            0x60,                 0x00, 0x60,
            CONTRACT_B.bytes[19], 0x61, 0xC3,
            0x50,                 0xFA, 0x50,
        });
        if ((seed_byte & 2) != 0) {
            // STATICCALL IDENTITY precompile (0x04)
            try exec_a.appendSlice(allocator, &.{
                0x60, 0x20, 0x60, 0x40, 0x60, 0x20, 0x60, 0x00,
                0x60, 0x04, 0x61, 0x75, 0x30, 0xFA, 0x50,
            });
        }
        try exec_a.appendSlice(allocator, &.{ 0x60, 0x60, 0x60, 0x00, 0xF3 });

        const exec_b = [_]u8{
            0x60, 0x00, 0x35, // CALLDATALOAD(0)
            0x60, 0x07, 0x01, // + 7
            0x60, 0x00, 0x52, // MSTORE(0, v)
            0x60, 0x20, 0x60, 0x00, 0xF3, // RETURN(0, 32)
        };

        const gas_limit: u64 = 150_000;
        const calldata = if (payload.len > 32) payload[0..32] else payload;

        var s_audit_off = try runVm(Tier2JitVm, allocator, exec_a.items, &exec_b, calldata, gas_limit, 0, seed_byte, 2);
        defer s_audit_off.deinit(allocator);

        var recorder = jit.audit.AuditRecorder.init(allocator);
        defer recorder.deinit();
        var s_audit_on = try runVmWithAudit(allocator, &recorder, exec_a.items, &exec_b, calldata, gas_limit, 0, seed_byte, 2);
        defer s_audit_on.deinit(allocator);

        try Snapshot.expectEqual(s_audit_off, s_audit_on);
        try recorder.checkError();
        try std.testing.expectEqual(@as(usize, 0), recorder.active_depth);
        try std.testing.expect(recorder.events.items.len > 0);
        try std.testing.expect(recorder.contracts.items.len > 0);
        for (recorder.events.items) |ev| {
            try std.testing.expect(ev.contract_id < recorder.contracts.items.len);
        }
    }
}

// =============================================================================
// Zig std.testing.fuzz test blocks
// =============================================================================

test "fuzz five-way tier differential" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzFiveWayTierDifferential), .{
        .corpus = &.{
            &.{ 0, 1, 4, 10, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06 },
            &.{ 1, 2, 4, 8, 0x06, 0x10 },
            &.{ 2, 3, 4, 12, 0x00, 0x10, 0x20, 0x02, 0x05, 0x1F },
            &.{ 3, 4, 4, 16, 0x00, 0x01, 0x42, 0x02, 0x01, 0x99 },
            &.{ 4, 0, 4, 20, 0xAA, 0xBB },
        },
    });
}

test "fuzz jit stateful trampolines" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzJitStatefulTrampolines), .{
        .corpus = &.{
            &.{ 1, 50, 0, 0, 0, 7, 2, 0, 0, 3, 1, 9, 4, 1, 0, 5, 0, 0, 6, 1, 0, 7, 2, 16, 11, 0, 1 },
            &.{ 2, 80, 1, 0, 0, 5, 11, 0, 2, 12, 0, 0, 12, 1, 0, 8, 0, 0, 9, 3, 0, 10, 4, 5 },
        },
    });
}

test "fuzz jit cache pin evict decay" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzJitCachePinEvictDecay), .{
        .corpus = &.{
            &.{ 2, 1, 0, 4, 0x04, 0, 0x04, 1, 0x00, 2, 0x02, 0, 0x03, 0, 0x00, 15 },
            &.{ 1, 2, 1, 0, 0x14, 0, 0x14, 0, 0x24, 1, 0x24, 1, 0x00, 2, 0x00, 2, 0x02, 0 },
        },
    });
}

test "fuzz jit exec pool slabs" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzJitExecPoolSlabs), .{
        .corpus = &.{
            &.{ 0, 0, 4, 1, 8, 2, 48, 3, 52, 4, 2, 1, 3, 0, 0, 5, 2, 0 },
        },
    });
}

test "fuzz jumpdests and block schedule" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzJumpDestsAndBlockSchedule), .{
        .corpus = &.{
            &.{ 1, 0, 1, 0, 1, 2, 3, 0, 1, 1, 1, 1, 1, 1, 1, 1, 1 },
            &.{ 2, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13 },
            &.{ 0, 0x7F, 0x5B, 0x5B, 0x5B, 0x5B, 0x5B, 0x00 },
        },
    });
}

test "fuzz tco tier0 fast paths" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzTcoTier0FastPaths), .{
        .corpus = &.{
            &.{ 0, 1, 20, 0, 1, 0, 2, 3, 1, 4, 5, 5, 6, 7, 8 },
            &.{ 1, 31, 10, 5, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE },
            &.{ 2, 2, 30, 0, 4, 16, 1, 0, 32, 2, 0, 16 },
            &.{ 3, 3, 40, 0, 0, 7, 1, 0, 0, 0, 1, 0 },
        },
    });
}

test "fuzz jit fast paths and projected shift" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzJitFastPathsAndProjectedShift), .{
        .corpus = &.{
            &.{ 0, 1, 3, 0, 0, 10, 1, 20, 2, 63, 3 },
            &.{ 1, 2, 3, 0, 0, 1, 1, 4, 2, 5, 3, 6, 0 },
            &.{ 2, 4, 3, 1, 2, 3, 4 },
            &.{ 3, 5, 0, 4, 0x11, 0x22, 0x33 },
        },
    });
}

test "fuzz jit keccak and copy direct" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzJitKeccakAndCopyDirect), .{
        .corpus = &.{
            &.{ 1, 40, 4, 0, 0, 0, 0, 3, 1, 1, 4, 2, 2, 5, 3, 3, 2, 0 },
            &.{ 2, 60, 5, 0, 7, 0, 1, 0, 7, 2, 0, 6, 3, 0, 7 },
        },
    });
}

test "fuzz jit run guard fallback" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzJitRunGuardFallback), .{
        .corpus = &.{
            &.{ 5, 0, 10, 0 },
            &.{ 0, 0x04, 10, 1 },
            &.{ 100, 0x08, 50, 2 },
            &.{ 100, 0x02, 10, 3 },
            &.{ 10, 0x03, 10, 0 },
        },
    });
}

test "fuzz jit ski-rental admission" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzJitSkiRentalAdmission), .{
        .corpus = &.{
            // .self_gas mode with min_code_bytes=16, recordWork, lookup, pin, evict, loop EVM diff
            &.{ 2, 1, 0x28, 4, 8, 8, 2, 0, 2, 0x08, 0, 0, 2, 1, 3, 0x08, 1, 0, 2, 2, 5, 0, 2, 0, 5, 0, 0, 6, 0, 0, 0, 14, 0, 0, 15, 0 },
            // .ski_rental_ticks mode with calibration, preemption spike, saturation, straight-line EVM diff
            &.{ 3, 2, 0x15, 8, 12, 16, 2, 0, 3, 0x08, 0, 0, 2, 1, 4, 0, 1, 0, 2, 1, 5, 0, 1, 0, 7, 1, 0, 5, 0, 0, 6, 0, 0 },
        },
    });
}

test "fuzz jit audit recorder and static profile" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzJitAuditRecorderAndStaticProfile), .{
        .corpus = &.{
            // Mode 0: raw bytecode with truncated PUSH32 + AuditRecorder nested ops
            &.{ 0, 3, 2, 0, 1, 20, 0, 2, 10, 4, 5, 6, 2, 1, 5, 2, 0, 10, 0x7F, 0x5B, 0x5B },
            // Mode 1: structured loop + AuditRecorder abort + precompile
            &.{ 1, 2, 1, 4, 1, 15, 3, 0, 0, 0, 5, 20, 4, 3, 10, 2, 9, 5 },
            // Mode 2: dynamic jump + host ops
            &.{ 2, 1, 2, 0, 7, 30, 0, 8, 20, 2, 1, 10, 2, 0, 5 },
            // Mode 3: truncated PUSH near end of bytecode
            &.{ 3, 31, 0, 5, 0x5B, 0xAA, 0xBB, 0xCC, 0xDD },
        },
    });
}

// =============================================================================
// 12. Tier 0 Large-Bytecode OSR & Truncated PUSH1..PUSH32 Boundary Fuzzer
// =============================================================================

/// Exercises Tier 0 cold interpreter + BlockSchedule OSR promotion across large
/// jump-padded bytecodes (up to >24 KiB, hitting u16/u32 jumpdest bitmaps and
/// multi-block schedules) AND truncated PUSH1..PUSH32 opcodes at EOF.
pub fn fuzzTier0OsrAndPushBoundary(_: void, input: []const u8) anyerror!void {
    if (input.len < 4) return;
    const allocator = fuzz_alloc.get();

    const mode = input[0] % 3;
    const seed_byte = input[1];
    const gas_limit: u64 = 150_000 + @as(u64, input[2]) * 1_024;
    const iters: u8 = 1 + (input[3] % 8);

    var code = std.ArrayList(u8).empty;
    defer code.deinit(allocator);

    switch (mode) {
        0 => {
            // Large padded contract (>20 KiB) with a jump over a huge JUMPDEST/PUSH32 sled
            // into a loop that triggers Tier 0 -> BlockSchedule OSR promotion.
            const pad_len: usize = 4096 + (@as(usize, seed_byte) * 80); // 4 KiB .. 24.4 KiB
            // PUSH2 target_pc; JUMP
            const target_pc: u16 = @intCast(4 + pad_len);
            try code.appendSlice(allocator, &.{ 0x61, @intCast(target_pc >> 8), @intCast(target_pc & 0xff), 0x56 });
            // Fill dead zone with alternating PUSH32 + 0x5b bytes (testing JUMPDEST bitmap scanning).
            try code.appendNTimes(allocator, if ((seed_byte & 1) == 0) 0x5b else 0x7f, pad_len);
            // Hot loop at target_pc: JUMPDEST; PUSH1 iters; JUMPDEST; DUP1; ISZERO; PUSH2 done; JUMPI; ...
            const loop_head: u16 = @intCast(code.items.len + 3);
            const done_pc: u16 = loop_head + 15;
            try code.appendSlice(allocator, &.{
                0x5b, // target_pc
                0x60,
                iters,
                0x5b, // loop_head
                0x80, 0x15, // DUP1; ISZERO
                0x61, @intCast(done_pc >> 8), @intCast(done_pc & 0xff), 0x57, // JUMPI done
                0x60, 0x01, 0x90, 0x03, // n - 1
                0x61, @intCast(loop_head >> 8), @intCast(loop_head & 0xff), 0x56, // JUMP loop_head
                0x5b, // done_pc
                0x5f,
                0x52,
                0x60,
                0x20,
                0x5f,
                0xf3,
            });
        },
        1 => {
            // Truncated PUSH1..PUSH32 at EOF (1..32 bytes requested, 0..k-1 bytes present).
            const push_n: u8 = 1 + (seed_byte % 32);
            const avail: usize = input[3] % push_n;
            // Prefix with an arithmetic op or storage write so post-state differs if truncated push misreads.
            try code.appendSlice(allocator, &.{ 0x60, 0x07, 0x5f, 0x55 });
            try code.append(allocator, 0x5f + push_n); // PUSH1..PUSH32
            for (0..avail) |k| {
                try code.append(allocator, input[(4 + k) % input.len]);
            }
        },
        else => {
            // Multi-block jump fan-out (16 distinct JUMPDESTs) forcing BlockSchedule bucket rehash.
            const targets: usize = 16;
            const stride: usize = 8;
            // Jump directly into block (seed_byte % targets).
            const start_block: usize = seed_byte % targets;
            const entry_pc: u16 = @intCast(4 + start_block * stride);
            try code.appendSlice(allocator, &.{ 0x61, @intCast(entry_pc >> 8), @intCast(entry_pc & 0xff), 0x56 });
            for (0..targets) |b| {
                const next_pc: u16 = if (b + 1 < targets) @intCast(4 + (b + 1) * stride) else @intCast(4 + targets * stride);
                // 8 bytes per block: JUMPDEST (1) + PUSH1 b (2) + POP (1) + PUSH2 next (3) + JUMP (1)
                try code.appendSlice(allocator, &.{ 0x5b, 0x60, @intCast(b), 0x50, 0x61, @intCast(next_pc >> 8), @intCast(next_pc & 0xff), 0x56 });
            }
            // Exit block: JUMPDEST; PUSH1 seed_byte; MSTORE(0); RETURN(0,32)
            try code.appendSlice(allocator, &.{ 0x5b, 0x60, seed_byte, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 });
        },
    }

    var s_t0 = try runVm(Tier0Vm, allocator, code.items, &.{0x00}, &.{}, gas_limit, 0, seed_byte, 2);
    defer s_t0.deinit(allocator);
    var s_t1f = try runVm(Tier1FusionOnVm, allocator, code.items, &.{0x00}, &.{}, gas_limit, 0, seed_byte, 2);
    defer s_t1f.deinit(allocator);
    var s_t1u = try runVm(Tier1FusionOffVm, allocator, code.items, &.{0x00}, &.{}, gas_limit, 0, seed_byte, 2);
    defer s_t1u.deinit(allocator);
    var s_jit = try runVm(Tier2JitVm, allocator, code.items, &.{0x00}, &.{}, gas_limit, 0, seed_byte, 2);
    defer s_jit.deinit(allocator);

    try Snapshot.expectEqual(s_t1u, s_t0);
    try Snapshot.expectEqual(s_t1u, s_t1f);
    try Snapshot.expectEqual(s_t1u, s_jit);
}

test "fuzz tier0 large bytecode OSR and truncated PUSH boundary" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzTier0OsrAndPushBoundary), .{
        .corpus = &.{
            &.{ 0, 10, 4, 5 },
            &.{ 0, 200, 10, 6 },
            &.{ 1, 31, 1, 17, 0xaa, 0xbb, 0xcc },
            &.{ 1, 0, 1, 0 },
            &.{ 2, 0, 5, 3 },
            &.{ 2, 13, 5, 3 },
        },
    });
}
