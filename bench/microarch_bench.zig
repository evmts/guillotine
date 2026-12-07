//! Architecture-aware CPU cache pressure, branch prediction, and struct layout
//! microbenchmark & regression suite for Guillotine EVM.
//!
//! Specifically measures what wall-clock macro-benchmarks hide:
//!   1. `comptime` hot-struct cache-line layout regression gates (64B x86 / 128B Apple Silicon).
//!   2. CPU cache working-set ladders (L1d -> L2 -> L3/DRAM) with knee-ratio isolation
//!      across SlotStore, JumpTable, EVM Memory, and Dispatch schedules.
//!   3. Branch-prediction sensitivity probes (Predictable vs High-Entropy 50/50 PRNG)
//!      isolating exact branch-misprediction penalty (ns/op) on JumpTable, AccessList,
//!      real EVM `JUMPI` execution, polymorphic indirect tail-call dispatch (BTB pressure),
//!      and branchless `verified_ops` (which MUST stay near-zero penalty!).
//!   4. Direct Linux `perf_event_open(2)` HW PMU counters + macOS `rusage`/`CNTVCT_EL0`.
//!
//! Usage:
//!   zig build bench-microarch -- [--filter <sub_str>] [--iterations <N>] [--warmup <N>] [--json <path>] [--check-invariants]
//!   zig build test-microarch

const std = @import("std");
const builtin = @import("builtin");
const evm = @import("guillotine");
const pmu = @import("pmu.zig");
const stats = @import("stats.zig");

pub const std_options: std.Options = .{ .log_level = .err };

const Address = evm.Primitives.Address;
const SlotStore = evm.SlotStore;
const SlotKey = evm.SlotKey;
const slot_hash = evm.slot_hash;
const AccessList = evm.AccessList;
const Memory = evm.Memory(.{});
const JumpTable = evm.dispatch_jump_table.JumpTable;
const verified_ops = evm.verified_ops;
const Account = evm.Account;
const undo_log = evm.undo_log;
const CallParams = evm.CallParams;
const CallResult = evm.CallResult;

const BenchEvm = evm.Evm(.{
    .eips = .{ .hardfork = .OSAKA },
    .block_gas_limit = 16_777_216,
    .enable_fusion = true,
    .loop_quota = 50_000_000,
    .tracer_config = .disabled,
});

const MockFrame = struct {
    pub const PcType = u32;
};
const MockDispatch = struct {
    cursor: [*]const u64,
};
const BenchJumpTable = JumpTable(MockFrame, MockDispatch);

// ---------------------------------------------------------------------------
// 1. Hot-struct cache-line & alignment budgets (compile-time + JSON telemetry)
// ---------------------------------------------------------------------------
pub const StructBudget = struct {
    name: []const u8,
    size_bytes: usize,
    align_bytes: usize,
    max_bytes: usize,
    lines_64b: usize,
    lines_128b: usize,
};

fn makeBudget(comptime T: type, comptime name: []const u8, comptime max_bytes: usize) StructBudget {
    const sz = @sizeOf(T);
    return .{
        .name = name,
        .size_bytes = sz,
        .align_bytes = @alignOf(T),
        .max_bytes = max_bytes,
        .lines_64b = (sz + 63) / 64,
        .lines_128b = (sz + 127) / 128,
    };
}

pub const hot_struct_budgets = [_]StructBudget{
    makeBudget(SlotKey, "SlotKey", 64),
    makeBudget(Account, "Account", 128),
    makeBudget(BenchEvm.Frame.Dispatch.Item, "Dispatch.Item", 16),
    makeBudget(undo_log.SlotUndo, "undo_log.SlotUndo", 128),
    makeBudget(undo_log.AccountUndo, "undo_log.AccountUndo", 192),
    makeBudget(CallParams, "CallParams", 192),
    makeBudget(CallResult, "CallResult", 192),
};

comptime {
    for (hot_struct_budgets) |b| {
        if (b.size_bytes > b.max_bytes) {
            @compileError(std.fmt.comptimePrint(
                "Cache-line layout regression: {s} grew to {d} bytes (budget: <= {d} bytes)",
                .{ b.name, b.size_bytes, b.max_bytes },
            ));
        }
    }
}

// ---------------------------------------------------------------------------
// Deterministic SplitMix64 PRNG (zero allocation, reproducible across arches)
// ---------------------------------------------------------------------------
fn splitmix64(state: *u64) u64 {
    state.* +%= 0x9e3779b97f4a7c15;
    var z = state.*;
    z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
    z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
    return z ^ (z >> 31);
}

fn makeAddress(seed: u32) Address.Address {
    var bytes: [20]u8 = @splat(0);
    std.mem.writeInt(u32, bytes[16..20], seed, .big);
    bytes[0] = @truncate(seed ^ 0x5a);
    return .{ .bytes = bytes };
}

// ---------------------------------------------------------------------------
// 2. CPU Cache Pressure Probes (Working-Set Ladders: L1d -> L2 -> L3/DRAM)
const ProbeTimer = struct {
    io: std.Io,
    col: *pmu.Collector,
    warmup: usize,
    iterations: usize,
    raw_samples: []u64,
    sorted_samples: []u64,
    pmu_acc: pmu.Sample = .{},

    fn measure(
        self: ?*ProbeTimer,
        ctx: anytype,
        comptime hotLoop: fn (@TypeOf(ctx)) anyerror!u64,
    ) !u64 {
        const pt = self orelse return hotLoop(ctx);
        for (0..pt.warmup) |_| {
            var sink = try hotLoop(ctx);
            std.mem.doNotOptimizeAway(&sink);
        }
        var last: u64 = 0;
        for (0..pt.iterations) |s_idx| {
            pt.col.start();
            const start_ts = std.Io.Timestamp.now(pt.io, .awake);
            last = try hotLoop(ctx);
            const dt = start_ts.durationTo(std.Io.Timestamp.now(pt.io, .awake)).nanoseconds;
            const ps = pt.col.stop();
            std.mem.doNotOptimizeAway(&last);
            const ns: u64 = @intCast(@max(dt, 1));
            pt.raw_samples[s_idx] = ns;
            pt.sorted_samples[s_idx] = ns;
            if (s_idx == pt.iterations / 2) pt.pmu_acc = ps;
        }
        return last;
    }
};

// ---------------------------------------------------------------------------
fn runSlotStoreWorkingSet(allocator: std.mem.Allocator, slot_count: usize, ops: u32, timer: ?*ProbeTimer) !u64 {
    var store = SlotStore.init(allocator);
    defer store.deinit();
    const addr = makeAddress(0x42).bytes;
    const keys = try allocator.alloc(SlotKey, slot_count);
    defer allocator.free(keys);
    const hashes = try allocator.alloc(u64, slot_count);
    defer allocator.free(hashes);

    for (0..slot_count) |i| {
        keys[i] = SlotKey.init(addr, @as(u256, i) + 1);
        hashes[i] = keys[i].hash();
        _ = try store.putHashed(keys[i], hashes[i], @as(u256, i) ^ 0xabcdef);
    }

    const Ctx = struct { store: *const SlotStore, keys: []const SlotKey, hashes: []const u64, mask: usize, ops: u32 };
    return ProbeTimer.measure(timer, Ctx{ .store = &store, .keys = keys, .hashes = hashes, .mask = slot_count - 1, .ops = ops }, struct {
        fn loop(c: Ctx) !u64 {
            // Dependent pseudo-random index walk defeats hardware stride prefetcher
            // so cache hierarchy latency (L1d vs L2 vs L3) is exposed cleanly.
            var acc: u64 = 0x13579bdf;
            for (0..c.ops) |i| {
                const idx = @as(usize, @truncate((acc ^ (@as(u64, i) *% 0x9e3779b97f4a7c15)) & c.mask));
                const val = c.store.getHashed(c.keys[idx], c.hashes[idx]) orelse 0;
                acc +%= @truncate(val ^ (@as(u64, i) +% 1));
            }
            return acc;
        }
    }.loop);
}

fn benchCacheSlotStoreL1(allocator: std.mem.Allocator, ops: u32, timer: ?*ProbeTimer) !u64 {
    return runSlotStoreWorkingSet(allocator, 64, ops, timer); // ~8 KiB (L1d resident)
}

fn benchCacheSlotStoreL2(allocator: std.mem.Allocator, ops: u32, timer: ?*ProbeTimer) !u64 {
    return runSlotStoreWorkingSet(allocator, 4096, ops, timer); // ~512 KiB (L2 resident)
}

fn benchCacheSlotStoreL3(allocator: std.mem.Allocator, ops: u32, timer: ?*ProbeTimer) !u64 {
    return runSlotStoreWorkingSet(allocator, 65536, ops, timer); // ~8+ MiB (L3 / DRAM pressure)
}

fn runJumpTableWorkingSet(allocator: std.mem.Allocator, count: usize, ops: u32, timer: ?*ProbeTimer) !u64 {
    const schedule = try allocator.alloc(u64, count + 1);
    defer allocator.free(schedule);
    @memset(schedule, 0);
    var table = try BenchJumpTable.create(allocator, count, schedule.ptr);
    defer table.deinit(allocator);
    for (0..count) |i| {
        try table.insert(@intCast(i * 7 + 3), i);
    }
    const Ctx = struct { table: *const BenchJumpTable, mask: usize, ops: u32 };
    return ProbeTimer.measure(timer, Ctx{ .table = &table, .mask = count - 1, .ops = ops }, struct {
        fn loop(c: Ctx) !u64 {
            // Dependent index chain defeats hardware stride prefetch and MLP so
            // L1 vs L2 vs L3/DRAM latency is cleanly exposed.
            var acc: u64 = 0xdeadbeefcafe0001;
            for (0..c.ops) |i| {
                const idx = @as(usize, @truncate((acc ^ (@as(u64, i) *% 0x9e3779b97f4a7c15)) & c.mask));
                const pc: u32 = @intCast(idx * 7 + 3);
                acc +%= (c.table.findOffset(pc) orelse 0) +% 1;
            }
            return acc;
        }
    }.loop);
}

fn benchCacheJumpTableL1(allocator: std.mem.Allocator, ops: u32, timer: ?*ProbeTimer) !u64 {
    return runJumpTableWorkingSet(allocator, 16, ops, timer);
}

fn benchCacheJumpTableL2(allocator: std.mem.Allocator, ops: u32, timer: ?*ProbeTimer) !u64 {
    return runJumpTableWorkingSet(allocator, 512, ops, timer);
}

fn benchCacheJumpTableL3(allocator: std.mem.Allocator, ops: u32, timer: ?*ProbeTimer) !u64 {
    // 2,097,152 entries -> 4M buckets x 8B = 32 MiB (exceeds Apple Silicon 16 MiB L2).
    return runJumpTableWorkingSet(allocator, 2_097_152, ops, timer);
}

fn runMemoryPointerChase(allocator: std.mem.Allocator, size_bytes: usize, ops: u32, timer: ?*ProbeTimer) !u64 {
    var mem = try Memory.init(allocator);
    defer mem.deinit(allocator);
    try mem.ensure_capacity(allocator, size_bytes);

    const words = size_bytes / 32;
    const mask = words - 1;
    // Build a single Hamiltonian-like dependent random cycle over 32B EVM words
    var perm = try allocator.alloc(usize, words);
    defer allocator.free(perm);
    for (0..words) |i| perm[i] = i;
    var rng: u64 = 0x51a7c0ffee123456;
    var i = words;
    while (i > 1) {
        i -= 1;
        const j = @as(usize, @truncate(splitmix64(&rng))) % (i + 1);
        std.mem.swap(usize, &perm[i], &perm[j]);
    }
    for (0..words) |k| {
        const cur = perm[k];
        const nxt = perm[(k + 1) & mask];
        try mem.set_u256(allocator, cur * 32, @as(u256, nxt));
    }

    const Ctx = struct { mem: *Memory, mask: usize, ops: u32 };
    return ProbeTimer.measure(timer, Ctx{ .mem = &mem, .mask = mask, .ops = ops }, struct {
        fn loop(c: Ctx) !u64 {
            var idx: usize = 0;
            var acc: u64 = 0;
            for (0..c.ops) |_| {
                const next_word = try c.mem.get_u256(idx * 32);
                idx = @as(usize, @truncate(next_word)) & c.mask;
                acc +%= @as(u64, idx);
            }
            return acc;
        }
    }.loop);
}

fn benchCacheMemoryL1_16KB(allocator: std.mem.Allocator, ops: u32, timer: ?*ProbeTimer) !u64 {
    return runMemoryPointerChase(allocator, 16 * 1024, ops, timer);
}

fn benchCacheMemoryL2_256KB(allocator: std.mem.Allocator, ops: u32, timer: ?*ProbeTimer) !u64 {
    return runMemoryPointerChase(allocator, 256 * 1024, ops, timer);
}

fn benchCacheMemoryL3_4MB(allocator: std.mem.Allocator, ops: u32, timer: ?*ProbeTimer) !u64 {
    return runMemoryPointerChase(allocator, 4 * 1024 * 1024, ops, timer);
}

// ---------------------------------------------------------------------------
// 3. Branch Prediction Sensitivity Probes (Predictable vs Chaotic 50/50)
// ---------------------------------------------------------------------------
fn runJumpTableBranchProbe(allocator: std.mem.Allocator, chaotic: bool, ops: u32, timer: ?*ProbeTimer) !u64 {
    const count: usize = 512;
    const schedule = try allocator.alloc(u64, count + 1);
    defer allocator.free(schedule);
    @memset(schedule, 0);
    var table = try BenchJumpTable.create(allocator, count, schedule.ptr);
    defer table.deinit(allocator);
    for (0..count) |i| {
        try table.insert(@intCast(i * 11 + 3), i);
    }
    var queries = try allocator.alloc(u32, ops);
    defer allocator.free(queries);
    var rng: u64 = 0xfeedface12345678;
    for (0..ops) |i| {
        const idx = i & (count - 1);
        const miss = if (chaotic) (splitmix64(&rng) & 1) == 1 else (i < ops / 2);
        queries[i] = @intCast(if (miss) idx * 11 + 4 else idx * 11 + 3);
    }
    const Ctx = struct { table: *const BenchJumpTable, queries: []const u32 };
    return ProbeTimer.measure(timer, Ctx{ .table = &table, .queries = queries }, struct {
        fn loop(c: Ctx) !u64 {
            // Identical number of hits (50%) and misses (50%) in both modes!
            var acc: u64 = 0;
            for (c.queries) |pc| {
                if (c.table.findOffset(pc)) |off| {
                    acc +%= off +% 1;
                } else {
                    acc ^= 0x9e3779b9;
                }
            }
            return acc;
        }
    }.loop);
}

fn benchBranchJumpTablePredictable(allocator: std.mem.Allocator, ops: u32, timer: ?*ProbeTimer) !u64 {
    return runJumpTableBranchProbe(allocator, false, ops, timer);
}

fn benchBranchJumpTableChaotic(allocator: std.mem.Allocator, ops: u32, timer: ?*ProbeTimer) !u64 {
    return runJumpTableBranchProbe(allocator, true, ops, timer);
}

fn runAccessListBranchProbe(allocator: std.mem.Allocator, chaotic: bool, ops: u32, timer: ?*ProbeTimer) !u64 {
    var al = AccessList.init(allocator);
    defer al.deinit();
    const addr = makeAddress(0x7777);
    const total_slots: usize = 64;
    for (0..32) |s| {
        _ = try al.access_storage_slot(addr, @as(u256, s));
    }
    var order = try allocator.alloc(u32, total_slots);
    defer allocator.free(order);
    for (0..total_slots) |i| order[i] = @intCast(i);
    if (chaotic) {
        var rng: u64 = 0xcafebabe87654321;
        var i = total_slots;
        while (i > 1) {
            i -= 1;
            const j = @as(usize, @truncate(splitmix64(&rng))) % (i + 1);
            std.mem.swap(u32, &order[i], &order[j]);
        }
    }
    const rounds = @max(ops / total_slots, 1);
    const Ctx = struct { al: *AccessList, addr: Address, order: []const u32, rounds: usize };
    return ProbeTimer.measure(timer, Ctx{ .al = &al, .addr = addr, .order = order, .rounds = rounds }, struct {
        fn loop(c: Ctx) !u64 {
            var acc: u64 = 0;
            for (0..c.rounds) |_| {
                const mark = c.al.checkpoint();
                for (c.order) |slot| {
                    acc +%= try c.al.access_storage_slot(c.addr, @as(u256, slot));
                }
                c.al.revert(mark);
            }
            return acc;
        }
    }.loop);
}

fn benchBranchAccessListPredictable(allocator: std.mem.Allocator, ops: u32, timer: ?*ProbeTimer) !u64 {
    return runAccessListBranchProbe(allocator, false, ops, timer);
}

fn benchBranchAccessListChaotic(allocator: std.mem.Allocator, ops: u32, timer: ?*ProbeTimer) !u64 {
    return runAccessListBranchProbe(allocator, true, ops, timer);
}

fn runVerifiedOpsBranchProbe(allocator: std.mem.Allocator, chaotic: bool, ops: u32, timer: ?*ProbeTimer) !u64 {
    const inputs = try allocator.alloc(u256, ops);
    defer allocator.free(inputs);
    var rng: u64 = 0xabcdef0123456789;
    for (0..ops) |i| {
        const neg = if (chaotic) (splitmix64(&rng) & 1) == 1 else (i < ops / 2);
        const mag: u256 = (@as(u256, i) << 64) | (@as(u256, i) +% 7);
        inputs[i] = if (neg) (~mag +% 1) | (@as(u256, 1) << 255) else mag & ~(@as(u256, 1) << 255);
    }
    const Ctx = struct { inputs: []const u256 };
    return ProbeTimer.measure(timer, Ctx{ .inputs = inputs }, struct {
        fn loop(c: Ctx) !u64 {
            var acc: u256 = 0;
            for (c.inputs, 0..) |x, i| {
                const abs_x = verified_ops.absTwoComp(x);
                const q = verified_ops.sdivFromUnsignedQuotient(x, 17, abs_x);
                const s = verified_ops.signextendFast(i & 31, q);
                const sh = verified_ops.sarFast(i & 127, s);
                const b = verified_ops.byteFast(i & 31, sh);
                const cl = verified_ops.clzFast(sh);
                acc ^= sh ^ b ^ cl;
            }
            return @truncate(acc);
        }
    }.loop);
}

fn benchBranchVerifiedOpsPredictable(allocator: std.mem.Allocator, ops: u32, timer: ?*ProbeTimer) !u64 {
    return runVerifiedOpsBranchProbe(allocator, false, ops, timer);
}

fn benchBranchVerifiedOpsChaotic(allocator: std.mem.Allocator, ops: u32, timer: ?*ProbeTimer) !u64 {
    return runVerifiedOpsBranchProbe(allocator, true, ops, timer);
}

// ---------------------------------------------------------------------------
// 4. Real Guillotine EVM Execution Probes: JUMPI Branch Predictor & BTB/I-Cache
// ---------------------------------------------------------------------------
fn buildJumpiLoopBytecode(allocator: std.mem.Allocator) ![]u8 {
    // Single 128-iteration EVM loop with ONE dynamic JUMPI branch site (PC 13)
    // reading 1 bit per step from CALLDATALOAD(0). Both predictable and chaotic
    // probes execute the exact same 49-byte bytecode; only the per-round 32-byte
    // calldata entropy differs (64 ones then 64 zeros vs fresh SplitMix64 bits),
    // defeating TAGE static-PC memorization so real JUMPI misprediction cost is measured.
    const code = [_]u8{
        0x60, 0x01, //       00: PUSH1 1          [acc=1]
        0x60, 0x80, //       02: PUSH1 128        [rem=128, acc]
        0x5f, 0x35, //       04: PUSH0 CALLDATALOAD [word, rem, acc]
        0x5b, //             06: JUMPDEST (loop)
        0x80, //             07: DUP1
        0x60, 0x01, //       08: PUSH1 1
        0x16, //             10: AND              [bit, word, rem, acc]
        0x60, 22, //         11: PUSH1 22 (taken)
        0x57, //             13: JUMPI            <-- single JUMPI site!
        0x91, //             14: SWAP2            [acc, rem, word]
        0x60, 0x03, //       15: PUSH1 3
        0x01, //             17: ADD
        0x91, //             18: SWAP2            [word, rem, acc+3]
        0x60, 28, //         19: PUSH1 28 (join)
        0x56, //             21: JUMP
        0x5b, //             22: JUMPDEST (taken)
        0x91, //             23: SWAP2
        0x60, 0x05, //       24: PUSH1 5
        0x01, //             26: ADD
        0x91, //             27: SWAP2            [word, rem, acc+5]
        0x5b, //             28: JUMPDEST (join)
        0x60, 0x01, //       29: PUSH1 1
        0x1c, //             31: SHR              [word >> 1, rem, acc]
        0x90, //             32: SWAP1            [rem, word', acc]
        0x60, 0x01, //       33: PUSH1 1
        0x90, //             35: SWAP1
        0x03, //             36: SUB              [rem-1, word', acc]
        0x90, //             37: SWAP1            [word', rem', acc]
        0x81, //             38: DUP2             [rem', word', rem', acc]
        0x60, 0x06, //       39: PUSH1 6 (loop)
        0x57, //             41: JUMPI
        0x50, 0x50, //       42: POP POP          [acc]
        0x5f, 0x52, //       44: PUSH0 MSTORE
        0x60, 0x20, 0x5f, 0xf3, // 46: PUSH1 32 PUSH0 RETURN
    };
    return allocator.dupe(u8, &code);
}

fn buildDispatchProbeBytecode(allocator: std.mem.Allocator, polymorphic: bool, steps: usize) ![]u8 {
    // Compares monomorphic tail-call chain (ADD repeated — BTB hits ~100%)
    // against polymorphic indirect tail-call chain (pseudo-random mix of
    // ADD, SUB, XOR, OR, AND, LT, GT, EQ — stresses indirect branch predictor + I-cache).
    var code: std.ArrayList(u8) = .empty;
    errdefer code.deinit(allocator);
    try code.appendSlice(allocator, &.{ 0x60, 0x07, 0x60, 0x03 }); // seed stack (2 items)
    const poly_ops = [_]u8{ 0x01, 0x03, 0x16, 0x17, 0x18, 0x10, 0x11, 0x14 }; // ADD,SUB,AND,OR,XOR,LT,GT,EQ
    var rng: u64 = 0x777788889999aaaa;
    for (0..steps) |_| {
        const op: u8 = if (polymorphic)
            poly_ops[@as(usize, @truncate(splitmix64(&rng))) & 7]
        else
            0x01; // monomorphic ADD
        // DUP2, <op> keeps stack depth constant at 2 words!
        try code.appendSlice(allocator, &.{ 0x81, op });
    }
    try code.appendSlice(allocator, &.{ 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3 });
    return code.toOwnedSlice(allocator);
}

fn runEvmBytecode(allocator: std.mem.Allocator, code: []const u8, rounds: u32, timer: ?*ProbeTimer) !u64 {
    var database = evm.Database.init(allocator);
    defer database.deinit();
    const caller = Address.fromU256(0x1000);
    const target = Address.fromU256(0x1001);
    try database.set_account(caller.bytes, .{
        .balance = std.math.maxInt(u256),
        .nonce = 0,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    });
    const code_hash = try database.set_code(code);
    try database.set_account(target.bytes, .{
        .balance = 0,
        .nonce = 1,
        .code_hash = code_hash,
        .storage_root = @as([32]u8, @splat(0)),
    });

    var block = evm.BlockInfo.init();
    block.gas_limit = 16_777_216;
    block.number = 24_000_000;
    block.timestamp = 1_800_000_000;

    var machine = try BenchEvm.init(allocator, &database, block, .{
        .gas_limit = 16_777_216,
        .coinbase = block.coinbase,
        .chain_id = 1,
    }, 0, caller);
    defer machine.deinit();

    const Ctx = struct {
        allocator: std.mem.Allocator,
        machine: *BenchEvm,
        caller: Address,
        target: Address,
        rounds: u32,
        chaotic_calldata: ?bool,
    };
    return ProbeTimer.measure(
        timer,
        Ctx{
            .allocator = allocator,
            .machine = &machine,
            .caller = caller,
            .target = target,
            .rounds = rounds,
            .chaotic_calldata = null,
        },
        struct {
            fn loop(c: Ctx) !u64 {
                var acc: u64 = 0;
                for (0..c.rounds) |_| {
                    var res = c.machine.call(.{ .call = .{
                        .caller = c.caller,
                        .to = c.target,
                        .value = 0,
                        .input = &.{},
                        .gas = 16_000_000,
                    } });
                    defer res.deinit(c.allocator);
                    if (!res.success) return error.EvmProbeFailed;
                    if (res.output.len >= 32) {
                        acc +%= std.mem.readInt(u64, res.output[24..32], .big);
                    }
                }
                return acc;
            }
        }.loop,
    );
}

fn runEvmJumpiLoop(allocator: std.mem.Allocator, chaotic: bool, rounds: u32, timer: ?*ProbeTimer) !u64 {
    const code = try buildJumpiLoopBytecode(allocator);
    defer allocator.free(code);

    var database = evm.Database.init(allocator);
    defer database.deinit();

    const caller = Address.fromU256(0x1000);
    const target = Address.fromU256(0x1001);
    const code_hash = try database.set_code(code);
    try database.set_account(caller.bytes, .{
        .balance = std.math.maxInt(u256),
        .nonce = 0,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    });
    try database.set_account(target.bytes, .{
        .balance = 0,
        .nonce = 1,
        .code_hash = code_hash,
        .storage_root = @as([32]u8, @splat(0)),
    });

    var block = evm.BlockInfo.init();
    block.gas_limit = 16_777_216;
    block.number = 24_000_000;
    block.timestamp = 1_800_000_000;

    var machine = try BenchEvm.init(allocator, &database, block, .{
        .gas_limit = 16_777_216,
        .coinbase = block.coinbase,
        .chain_id = 1,
    }, 0, caller);
    defer machine.deinit();

    const Ctx = struct {
        allocator: std.mem.Allocator,
        machine: *BenchEvm,
        caller: Address,
        target: Address,
        rounds: u32,
        chaotic: bool,
    };
    return ProbeTimer.measure(
        timer,
        Ctx{
            .allocator = allocator,
            .machine = &machine,
            .caller = caller,
            .target = target,
            .rounds = rounds,
            .chaotic = chaotic,
        },
        struct {
            fn loop(c: Ctx) !u64 {
                var acc: u64 = 0;
                var rng: u64 = 0x2468ace013579bdf;
                var input: [32]u8 = @splat(0);
                // Predictable word: 64 low ones followed by 64 zeros (1 flip per 128 steps).
                std.mem.writeInt(u64, input[24..32], std.math.maxInt(u64), .big);
                for (0..c.rounds) |_| {
                    if (c.chaotic) {
                        // Fresh 128 random bits per round prevent TAGE pattern memorization.
                        std.mem.writeInt(u64, input[16..24], splitmix64(&rng), .big);
                        std.mem.writeInt(u64, input[24..32], splitmix64(&rng), .big);
                    }
                    var res = c.machine.call(.{ .call = .{
                        .caller = c.caller,
                        .to = c.target,
                        .value = 0,
                        .input = &input,
                        .gas = 16_000_000,
                    } });
                    defer res.deinit(c.allocator);
                    if (!res.success) return error.EvmProbeFailed;
                    if (res.output.len >= 32) {
                        acc +%= std.mem.readInt(u64, res.output[24..32], .big);
                    }
                }
                return acc;
            }
        }.loop,
    );
}

fn benchEvmJumpiPredictable(allocator: std.mem.Allocator, ops: u32, timer: ?*ProbeTimer) !u64 {
    return runEvmJumpiLoop(allocator, false, @max(ops / 128, 1), timer);
}

fn benchEvmJumpiChaotic(allocator: std.mem.Allocator, ops: u32, timer: ?*ProbeTimer) !u64 {
    return runEvmJumpiLoop(allocator, true, @max(ops / 128, 1), timer);
}

fn benchEvmDispatchMonomorphic(allocator: std.mem.Allocator, ops: u32, timer: ?*ProbeTimer) !u64 {
    const code = try buildDispatchProbeBytecode(allocator, false, 512);
    defer allocator.free(code);
    return runEvmBytecode(allocator, code, @max(ops / 512, 1), timer);
}

fn benchEvmDispatchPolymorphic(allocator: std.mem.Allocator, ops: u32, timer: ?*ProbeTimer) !u64 {
    const code = try buildDispatchProbeBytecode(allocator, true, 512);
    defer allocator.free(code);
    return runEvmBytecode(allocator, code, @max(ops / 512, 1), timer);
}

// ---------------------------------------------------------------------------
// Case registry & derived microarchitectural diagnostic pairs
// ---------------------------------------------------------------------------
const Case = struct {
    name: []const u8,
    category: []const u8,
    ops_per_iter: u32,
    working_set_bytes: u64,
    runFn: *const fn (allocator: std.mem.Allocator, ops: u32, timer: ?*ProbeTimer) anyerror!u64,
};

const DerivedPair = struct {
    name: []const u8,
    kind: []const u8, // "cache_knee" or "branch_penalty"
    base_case: []const u8,
    stress_case: []const u8,
    /// Optional regression guard ceiling (ratio for cache_knee / branchless check).
    max_ratio_warn: f64,
};

const cases = [_]Case{
    // Cache working-set ladders (L1d -> L2 -> L3/DRAM)
    .{ .name = "cache/slot_store_l1_64", .category = "cache", .ops_per_iter = 4096, .working_set_bytes = 8 * 1024, .runFn = benchCacheSlotStoreL1 },
    .{ .name = "cache/slot_store_l2_4096", .category = "cache", .ops_per_iter = 4096, .working_set_bytes = 512 * 1024, .runFn = benchCacheSlotStoreL2 },
    .{ .name = "cache/slot_store_l3_65536", .category = "cache", .ops_per_iter = 4096, .working_set_bytes = 8 * 1024 * 1024, .runFn = benchCacheSlotStoreL3 },
    .{ .name = "cache/jump_table_l1_16", .category = "cache", .ops_per_iter = 8192, .working_set_bytes = 256, .runFn = benchCacheJumpTableL1 },
    .{ .name = "cache/jump_table_l2_512", .category = "cache", .ops_per_iter = 8192, .working_set_bytes = 8 * 1024, .runFn = benchCacheJumpTableL2 },
    .{ .name = "cache/jump_table_l3_32mb", .category = "cache", .ops_per_iter = 8192, .working_set_bytes = 32 * 1024 * 1024, .runFn = benchCacheJumpTableL3 },
    .{ .name = "cache/memory_chase_16kb", .category = "cache", .ops_per_iter = 8192, .working_set_bytes = 16 * 1024, .runFn = benchCacheMemoryL1_16KB },
    .{ .name = "cache/memory_chase_256kb", .category = "cache", .ops_per_iter = 8192, .working_set_bytes = 256 * 1024, .runFn = benchCacheMemoryL2_256KB },
    .{ .name = "cache/memory_chase_4mb", .category = "cache", .ops_per_iter = 8192, .working_set_bytes = 4 * 1024 * 1024, .runFn = benchCacheMemoryL3_4MB },

    // Branch prediction sensitivity pairs
    .{ .name = "branch/jump_table_predictable", .category = "branch", .ops_per_iter = 8192, .working_set_bytes = 32 * 1024, .runFn = benchBranchJumpTablePredictable },
    .{ .name = "branch/jump_table_chaotic", .category = "branch", .ops_per_iter = 8192, .working_set_bytes = 32 * 1024, .runFn = benchBranchJumpTableChaotic },
    .{ .name = "branch/access_list_predictable", .category = "branch", .ops_per_iter = 4096, .working_set_bytes = 8 * 1024, .runFn = benchBranchAccessListPredictable },
    .{ .name = "branch/access_list_chaotic", .category = "branch", .ops_per_iter = 4096, .working_set_bytes = 8 * 1024, .runFn = benchBranchAccessListChaotic },
    .{ .name = "branch/verified_ops_predictable", .category = "branch", .ops_per_iter = 8192, .working_set_bytes = 256 * 1024, .runFn = benchBranchVerifiedOpsPredictable },
    .{ .name = "branch/verified_ops_chaotic", .category = "branch", .ops_per_iter = 8192, .working_set_bytes = 256 * 1024, .runFn = benchBranchVerifiedOpsChaotic },
    .{ .name = "branch/evm_jumpi_predictable", .category = "branch", .ops_per_iter = 1024, .working_set_bytes = 16 * 1024, .runFn = benchEvmJumpiPredictable },
    .{ .name = "branch/evm_jumpi_chaotic", .category = "branch", .ops_per_iter = 1024, .working_set_bytes = 16 * 1024, .runFn = benchEvmJumpiChaotic },
    .{ .name = "branch/evm_dispatch_monomorphic", .category = "branch", .ops_per_iter = 4096, .working_set_bytes = 16 * 1024, .runFn = benchEvmDispatchMonomorphic },
    .{ .name = "branch/evm_dispatch_polymorphic", .category = "branch", .ops_per_iter = 4096, .working_set_bytes = 16 * 1024, .runFn = benchEvmDispatchPolymorphic },
};

const derived_pairs = [_]DerivedPair{
    .{ .name = "knee/slot_store_l3_vs_l1", .kind = "cache_knee", .base_case = "cache/slot_store_l1_64", .stress_case = "cache/slot_store_l3_65536", .max_ratio_warn = 12.0 },
    .{ .name = "knee/jump_table_l3_vs_l1", .kind = "cache_knee", .base_case = "cache/jump_table_l1_16", .stress_case = "cache/jump_table_l3_32mb", .max_ratio_warn = 8.0 },
    .{ .name = "knee/memory_chase_4mb_vs_16kb", .kind = "cache_knee", .base_case = "cache/memory_chase_16kb", .stress_case = "cache/memory_chase_4mb", .max_ratio_warn = 15.0 },
    .{ .name = "penalty/jump_table_branch_mispredict", .kind = "branch_penalty", .base_case = "branch/jump_table_predictable", .stress_case = "branch/jump_table_chaotic", .max_ratio_warn = 6.0 },
    .{ .name = "penalty/access_list_branch_mispredict", .kind = "branch_penalty", .base_case = "branch/access_list_predictable", .stress_case = "branch/access_list_chaotic", .max_ratio_warn = 4.0 },
    .{ .name = "penalty/verified_ops_branchless_invariant", .kind = "branch_penalty", .base_case = "branch/verified_ops_predictable", .stress_case = "branch/verified_ops_chaotic", .max_ratio_warn = 1.25 },
    .{ .name = "penalty/evm_jumpi_branch_mispredict", .kind = "branch_penalty", .base_case = "branch/evm_jumpi_predictable", .stress_case = "branch/evm_jumpi_chaotic", .max_ratio_warn = 3.0 },
    .{ .name = "penalty/evm_dispatch_btb_polymorphic", .kind = "branch_penalty", .base_case = "branch/evm_dispatch_monomorphic", .stress_case = "branch/evm_dispatch_polymorphic", .max_ratio_warn = 4.0 },
};

const CaseResult = struct {
    name: []const u8,
    category: []const u8,
    ops_per_iter: u32,
    working_set_bytes: u64,
    median_ns_per_op: f64,
    mean_ns_per_op: f64,
    p95_ns_per_op: f64,
    cv_pct: f64,
    samples_ns: []const u64,
    pmu_sample: pmu.Sample,
};

const Options = struct {
    filter: ?[]const u8 = null,
    json_path: ?[]const u8 = null,
    iterations: usize = 25,
    warmup: usize = 5,
    check_invariants: bool = false,
    help: bool = false,
};

fn parseArgs(args: []const []const u8) !Options {
    var opts = Options{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            opts.help = true;
        } else if (std.mem.eql(u8, a, "--check-invariants")) {
            opts.check_invariants = true;
        } else if (std.mem.eql(u8, a, "--filter")) {
            i += 1;
            if (i >= args.len) return error.MissingArgValue;
            opts.filter = args[i];
        } else if (std.mem.eql(u8, a, "--json")) {
            i += 1;
            if (i >= args.len) return error.MissingArgValue;
            opts.json_path = args[i];
        } else if (std.mem.eql(u8, a, "--iterations")) {
            i += 1;
            if (i >= args.len) return error.MissingArgValue;
            opts.iterations = @max(1, try std.fmt.parseInt(usize, args[i], 10));
        } else if (std.mem.eql(u8, a, "--warmup")) {
            i += 1;
            if (i >= args.len) return error.MissingArgValue;
            opts.warmup = try std.fmt.parseInt(usize, args[i], 10);
        } else if (std.mem.startsWith(u8, a, "--iterations=")) {
            opts.iterations = @max(1, try std.fmt.parseInt(usize, a["--iterations=".len..], 10));
        } else if (std.mem.startsWith(u8, a, "--warmup=")) {
            opts.warmup = try std.fmt.parseInt(usize, a["--warmup=".len..], 10);
        } else if (std.mem.startsWith(u8, a, "--filter=")) {
            opts.filter = a["--filter=".len..];
        } else if (std.mem.startsWith(u8, a, "--json=")) {
            opts.json_path = a["--json=".len..];
        } else {
            return error.UnknownArgument;
        }
    }
    return opts;
}

fn computeCvPct(samples: []const u64, mean: f64) f64 {
    if (samples.len <= 1 or mean <= 0) return 0.0;
    var sq: f64 = 0.0;
    for (samples) |v| {
        const d = @as(f64, @floatFromInt(v)) - mean;
        sq += d * d;
    }
    const sd = @sqrt(sq / @as(f64, @floatFromInt(samples.len - 1)));
    return (sd / mean) * 100.0;
}

fn findResult(results: []const CaseResult, name: []const u8) ?CaseResult {
    for (results) |r| {
        if (std.mem.eql(u8, r.name, name)) return r;
    }
    return null;
}

fn writeJsonString(w: anytype, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |ch| {
        switch (ch) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            else => try w.writeByte(ch),
        }
    }
    try w.writeByte('"');
}

fn writeOptU64(w: anytype, val: ?u64) !void {
    if (val) |v| try w.print("{d}", .{v}) else try w.writeAll("null");
}

fn writeOptF64(w: anytype, val: ?f64) !void {
    if (val) |v| try w.print("{d:.4}", .{v}) else try w.writeAll("null");
}

fn writeJsonReport(
    io: std.Io,
    path: []const u8,
    col: *const pmu.Collector,
    results: []const CaseResult,
) !void {
    const file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
    defer file.close(io);
    var out_buf: [32768]u8 = undefined;
    var fw = file.writer(io, &out_buf);
    const w = &fw.interface;

    try w.writeAll("{\n  \"schema_version\": \"guillotine-microarch.v1\",\n  \"kind\": \"micro-bench\",\n");
    try w.print("  \"arch\": \"{s}\",\n  \"os\": \"{s}\",\n  \"optimize\": \"{s}\",\n  \"zig_version\": \"{s}\",\n", .{
        @tagName(builtin.cpu.arch),
        @tagName(builtin.os.tag),
        @tagName(builtin.mode),
        builtin.zig_version_string,
    });
    try w.print("  \"pmu_backend\": \"{s}\",\n  \"pmu_note\": ", .{col.backend.name()});
    try writeJsonString(w, col.status_note);
    try w.writeAll(",\n  \"struct_layouts\": [\n");
    for (hot_struct_budgets, 0..) |b, idx| {
        try w.print(
            "    {{\"name\": \"{s}\", \"size_bytes\": {d}, \"align_bytes\": {d}, \"max_bytes\": {d}, \"lines_64b\": {d}, \"lines_128b\": {d}}}{s}\n",
            .{ b.name, b.size_bytes, b.align_bytes, b.max_bytes, b.lines_64b, b.lines_128b, if (idx + 1 < hot_struct_budgets.len) "," else "" },
        );
    }
    try w.writeAll("  ],\n  \"results\": [\n");
    for (results, 0..) |r, idx| {
        try w.writeAll("    {\n      \"name\": ");
        try writeJsonString(w, r.name);
        try w.print(
            ",\n      \"category\": \"{s}\",\n      \"ops_per_iter\": {d},\n      \"working_set_bytes\": {d},\n      \"median_ns_per_op\": {d:.4},\n      \"mean_ns_per_op\": {d:.4},\n      \"p95_ns_per_op\": {d:.4},\n      \"cv_pct\": {d:.2},\n      \"samples_ns\": [",
            .{ r.category, r.ops_per_iter, r.working_set_bytes, r.median_ns_per_op, r.mean_ns_per_op, r.p95_ns_per_op, r.cv_pct },
        );
        for (r.samples_ns, 0..) |s, si| {
            if (si > 0) try w.writeAll(", ");
            try w.print("{d}", .{s});
        }
        try w.writeAll("],\n      \"pmu\": {\n");
        try w.print("        \"hw_ticks\": {d},\n        \"cycles\": ", .{r.pmu_sample.hw_ticks});
        try writeOptU64(w, r.pmu_sample.cycles);
        try w.writeAll(",\n        \"instructions\": ");
        try writeOptU64(w, r.pmu_sample.instructions);
        try w.writeAll(",\n        \"ipc\": ");
        try writeOptF64(w, r.pmu_sample.ipc());
        try w.writeAll(",\n        \"branches\": ");
        try writeOptU64(w, r.pmu_sample.branches);
        try w.writeAll(",\n        \"branch_misses\": ");
        try writeOptU64(w, r.pmu_sample.branch_misses);
        try w.writeAll(",\n        \"branch_miss_rate_pct\": ");
        try writeOptF64(w, r.pmu_sample.branchMissRatePct());
        try w.writeAll(",\n        \"cache_references\": ");
        try writeOptU64(w, r.pmu_sample.cache_references);
        try w.writeAll(",\n        \"cache_misses\": ");
        try writeOptU64(w, r.pmu_sample.cache_misses);
        try w.writeAll(",\n        \"llc_miss_rate_pct\": ");
        try writeOptF64(w, r.pmu_sample.llcMissRatePct());
        try w.writeAll(",\n        \"l1d_loads\": ");
        try writeOptU64(w, r.pmu_sample.l1d_loads);
        try w.writeAll(",\n        \"l1d_load_misses\": ");
        try writeOptU64(w, r.pmu_sample.l1d_load_misses);
        try w.writeAll(",\n        \"l1d_miss_rate_pct\": ");
        try writeOptF64(w, r.pmu_sample.l1dMissRatePct());
        try w.writeAll(",\n        \"l1i_load_misses\": ");
        try writeOptU64(w, r.pmu_sample.l1i_load_misses);
        try w.writeAll(",\n        \"dtlb_load_misses\": ");
        try writeOptU64(w, r.pmu_sample.dtlb_load_misses);
        try w.print(
            ",\n        \"minor_faults\": {d},\n        \"major_faults\": {d},\n        \"voluntary_csw\": {d},\n        \"involuntary_csw\": {d}\n      }}\n    }}{s}\n",
            .{
                r.pmu_sample.minor_faults,
                r.pmu_sample.major_faults,
                r.pmu_sample.voluntary_csw,
                r.pmu_sample.involuntary_csw,
                if (idx + 1 < results.len) "," else "",
            },
        );
    }
    try w.writeAll("  ],\n  \"derived_pairs\": [\n");
    var written_pairs: usize = 0;
    for (derived_pairs) |dp| {
        const base_r = findResult(results, dp.base_case) orelse continue;
        const stress_r = findResult(results, dp.stress_case) orelse continue;
        if (written_pairs > 0) try w.writeAll(",\n");
        const ratio = if (base_r.median_ns_per_op > 0) stress_r.median_ns_per_op / base_r.median_ns_per_op else 0.0;
        const penalty_ns = stress_r.median_ns_per_op - base_r.median_ns_per_op;
        try w.print(
            "    {{\"name\": \"{s}\", \"kind\": \"{s}\", \"base_ns_per_op\": {d:.4}, \"stress_ns_per_op\": {d:.4}, \"penalty_ns_per_op\": {d:.4}, \"ratio\": {d:.4}, \"max_ratio_warn\": {d:.2}}}",
            .{ dp.name, dp.kind, base_r.median_ns_per_op, stress_r.median_ns_per_op, penalty_ns, ratio, dp.max_ratio_warn },
        );
        written_pairs += 1;
    }
    try w.writeAll("\n  ]\n}\n");
    try w.flush();
}

pub fn main(init: std.process.Init) void {
    run(init.io, init.minimal.args) catch |err| {
        var buf: [1024]u8 = undefined;
        var stderr = std.Io.File.stderr().writer(init.io, &buf);
        stderr.interface.print("guillotine-microarch-bench: {s}\n", .{@errorName(err)}) catch std.process.exit(2);
        stderr.interface.flush() catch std.process.exit(2);
        std.process.exit(1);
    };
}

fn run(io: std.Io, process_args: std.process.Args) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const args = try process_args.toSlice(allocator);
    const opts = try parseArgs(args[1..]);

    var out_buf: [32768]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &out_buf);
    const w = &stdout.interface;

    if (opts.help) {
        try w.writeAll(
            \\Usage: guillotine-microarch-bench [--filter <substring>] [--iterations <N>] [--warmup <N>] [--json <path>] [--check-invariants] [--help]
            \\
            \\Measures CPU cache pressure (L1d/L2/L3 working-set ladders), branch prediction
            \\sensitivity (predictable vs high-entropy chaotic), hot-struct cache-line layouts,
            \\and Linux perf_event_open / macOS rusage hardware telemetry.
            \\
        );
        try w.flush();
        return;
    }

    var col = pmu.Collector.init();
    defer col.deinit();

    try w.print("=== Guillotine Microarchitecture Suite ({s}-{s}, {s}, pmu={s}) ===\n", .{
        @tagName(builtin.cpu.arch),
        @tagName(builtin.os.tag),
        @tagName(builtin.mode),
        col.backend.name(),
    });
    try w.print("PMU note: {s}\n\n", .{col.status_note});

    try w.writeAll("| Hot Struct | Size (B) | Align (B) | Budget (B) | 64B Lines | 128B Lines |\n");
    try w.writeAll("|---|---:|---:|---:|---:|---:|\n");
    for (hot_struct_budgets) |b| {
        try w.print("| {s} | {d} | {d} | <= {d} | {d} | {d} |\n", .{
            b.name, b.size_bytes, b.align_bytes, b.max_bytes, b.lines_64b, b.lines_128b,
        });
    }
    try w.writeAll("\n| Microarch Probe | Working Set | Median ns/op | p95 ns/op | CV% | IPC | BrMiss% | L1dMiss% |\n");
    try w.writeAll("|---|---:|---:|---:|---:|---:|---:|---:|\n");

    var results: std.ArrayList(CaseResult) = .empty;
    for (cases) |c| {
        if (opts.filter) |flt| {
            if (std.mem.indexOf(u8, c.name, flt) == null) continue;
        }
        const raw_samples = try allocator.alloc(u64, opts.iterations);
        const sorted_samples = try allocator.alloc(u64, opts.iterations);
        var pt = ProbeTimer{
            .io = io,
            .col = &col,
            .warmup = opts.warmup,
            .iterations = opts.iterations,
            .raw_samples = raw_samples,
            .sorted_samples = sorted_samples,
        };
        _ = try c.runFn(std.heap.smp_allocator, c.ops_per_iter, &pt);
        const pmu_acc = pt.pmu_acc;

        const st = try stats.summarize(sorted_samples, c.ops_per_iter, 0);
        const ops_f: f64 = @floatFromInt(c.ops_per_iter);
        const cv = computeCvPct(raw_samples, st.mean_ns);
        const res = CaseResult{
            .name = c.name,
            .category = c.category,
            .ops_per_iter = c.ops_per_iter,
            .working_set_bytes = c.working_set_bytes,
            .median_ns_per_op = st.median_ns / ops_f,
            .mean_ns_per_op = st.mean_ns / ops_f,
            .p95_ns_per_op = @as(f64, @floatFromInt(st.p95_ns)) / ops_f,
            .cv_pct = cv,
            .samples_ns = raw_samples,
            .pmu_sample = pmu_acc,
        };
        try results.append(allocator, res);

        try w.print("| {s} | {d} KiB | {d:.2} | {d:.2} | {d:.1}% | ", .{
            c.name,
            @max(@as(u64, 1), c.working_set_bytes / 1024),
            res.median_ns_per_op,
            res.p95_ns_per_op,
            res.cv_pct,
        });
        if (psVal(pmu_acc.ipc())) |v| try w.print("{d:.2} | ", .{v}) else try w.writeAll("n/a | ");
        if (psVal(pmu_acc.branchMissRatePct())) |v| try w.print("{d:.2}% | ", .{v}) else try w.writeAll("n/a | ");
        if (psVal(pmu_acc.l1dMissRatePct())) |v| try w.print("{d:.2}% |\n", .{v}) else try w.writeAll("n/a |\n");
    }

    if (results.items.len == 0) return error.NoMatchingBenchmarks;

    try w.writeAll("\n| Derived Microarch Metric | Kind | Base ns/op | Stress ns/op | Penalty ns/op | Ratio | Status |\n");
    try w.writeAll("|---|---|---:|---:|---:|---:|---|\n");
    var invariant_failures: usize = 0;
    for (derived_pairs) |dp| {
        const base_r = findResult(results.items, dp.base_case) orelse continue;
        const stress_r = findResult(results.items, dp.stress_case) orelse continue;
        const ratio = if (base_r.median_ns_per_op > 0) stress_r.median_ns_per_op / base_r.median_ns_per_op else 0.0;
        const penalty_ns = stress_r.median_ns_per_op - base_r.median_ns_per_op;
        const status = if (ratio > dp.max_ratio_warn) "WARN" else "OK";
        if (opts.check_invariants and std.mem.eql(u8, dp.name, "penalty/verified_ops_branchless_invariant") and ratio > dp.max_ratio_warn) {
            invariant_failures += 1;
        }
        const sign = if (penalty_ns >= 0) "+" else "";
        try w.print("| {s} | {s} | {d:.2} | {d:.2} | {s}{d:.2} | {d:.2}x | {s} |\n", .{
            dp.name, dp.kind, base_r.median_ns_per_op, stress_r.median_ns_per_op, sign, penalty_ns, ratio, status,
        });
    }
    try w.flush();

    if (opts.json_path) |jp| {
        try writeJsonReport(io, jp, &col, results.items);
    }
    if (invariant_failures > 0) {
        return error.MicroarchInvariantViolated;
    }
}

fn psVal(v: ?f64) ?f64 {
    return v;
}

test "all microarch probes are deterministic and leak-free" {
    const allocator = std.testing.allocator;
    for (cases) |c| {
        const small_ops: u32 = @min(c.ops_per_iter, 64);
        const a = try c.runFn(allocator, small_ops, null);
        const b = try c.runFn(allocator, small_ops, null);
        try std.testing.expectEqual(a, b);
    }
}

test "hot struct cache-line budgets hold" {
    for (hot_struct_budgets) |b| {
        try std.testing.expect(b.size_bytes <= b.max_bytes);
        try std.testing.expect(b.size_bytes > 0);
    }
}
