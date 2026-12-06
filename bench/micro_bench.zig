//! Component microbenchmarks for hot Guillotine subsystems.
//!
//! Measures small, data-oriented building blocks in isolation (ReleaseFast) so
//! microoptimizations can be evaluated before validating against full EVM
//! workloads (`zig build bench`).
const std = @import("std");
const builtin = @import("builtin");
const evm = @import("guillotine");
const crypto = @import("crypto");
const stats = @import("stats.zig");
const cli = @import("cli.zig");

pub const std_options: std.Options = .{ .log_level = .err };

const Address = evm.Primitives.Address.Address;
const SlotStore = evm.SlotStore;
const SlotKey = evm.SlotKey;
const slot_hash = evm.slot_hash;
const UndoLog = evm.UndoLog;
const JumpTable = evm.dispatch_jump_table.JumpTable;
const AccessList = evm.AccessList;
const Memory = evm.Memory(.{});
const Stack = evm.Stack(.{});
const Bytecode = evm.Bytecode(.{});
const bytecode_analyze = evm.bytecode_analyze;
const verified_ops = evm.verified_ops;
const barrett_mulmod = evm.barrett_mulmod;
const jit = evm.jit;
const Eips = evm.Eips;
const FpMont = crypto.bn254.FpMont;
const keccak_fast = crypto.keccak_fast;
const mv_memory = evm.block.mv_memory;
const MVMemory = mv_memory.MVMemory;

const MockFrame = struct {
    pub const PcType = u32;
};
const MockDispatch = struct {
    cursor: [*]const u64,
};
const BenchJumpTable = JumpTable(MockFrame, MockDispatch);

const Case = struct {
    name: []const u8,
    ops_per_iter: u32,
    runFn: *const fn (allocator: std.mem.Allocator, ops: u32) anyerror!u64,
};

fn makeAddress(seed: u32) Address {
    var bytes: [20]u8 = @splat(0);
    std.mem.writeInt(u32, bytes[16..20], seed, .big);
    bytes[0] = @truncate(seed ^ 0x5a);
    return .{ .bytes = bytes };
}

fn benchSlotHash(allocator: std.mem.Allocator, ops: u32) !u64 {
    _ = allocator;
    const addr = makeAddress(0x1234).bytes;
    var acc: u64 = 0;
    for (0..ops) |i| {
        const key: u256 = (@as(u256, i) << 128) | @as(u256, i *% 0x9e3779b9) | acc;
        acc ^= slot_hash.hash(addr, key);
    }
    std.mem.doNotOptimizeAway(&acc);
    return acc;
}

fn benchAccessListWarmAddr(allocator: std.mem.Allocator, ops: u32) !u64 {
    var al = AccessList.init(allocator);
    defer al.deinit();
    const a0 = makeAddress(1);
    const a1 = makeAddress(2);
    _ = try al.access_address(a0);
    _ = try al.access_address(a1);
    var total: u64 = 0;
    for (0..ops) |i| {
        total += try al.access_address(if (i & 1 == 0) a0 else a1);
    }
    std.mem.doNotOptimizeAway(&total);
    return total;
}

fn benchAccessListWarmTwoSlots(allocator: std.mem.Allocator, ops: u32) !u64 {
    var al = AccessList.init(allocator);
    defer al.deinit();
    const addr = makeAddress(0xdead);
    // Spill inline slots (> 8) to exercise the 2-entry MRU cache in AccessList.
    for (0..12) |k| {
        _ = try al.access_storage_slot(addr, k);
    }
    const s0: u256 = 3;
    const s1: u256 = 7;
    const h0 = slot_hash.hash(addr.bytes, s0);
    const h1 = slot_hash.hash(addr.bytes, s1);
    var total: u64 = 0;
    for (0..ops) |i| {
        const entry = if (i & 1 == 0)
            try al.accessStorageSlotEntry(addr, s0, h0)
        else
            try al.accessStorageSlotEntry(addr, s1, h1);
        total += entry.cost;
    }
    std.mem.doNotOptimizeAway(&total);
    return total;
}

fn benchAccessListColdSpillRevert(allocator: std.mem.Allocator, ops: u32) !u64 {
    var al = AccessList.init(allocator);
    defer al.deinit();
    const addr = makeAddress(0xbeef);
    var total: u64 = 0;
    const rounds = @max(ops / 16, 1);
    for (0..rounds) |r| {
        const mark = al.checkpoint();
        for (0..16) |k| {
            const slot: u256 = @as(u256, r) * 32 + k;
            total += try al.access_storage_slot(addr, slot);
        }
        al.revert(mark);
    }
    std.mem.doNotOptimizeAway(&total);
    return total;
}

fn benchSlotStoreWarmOverwrite(allocator: std.mem.Allocator, ops: u32) !u64 {
    var store = SlotStore.init(allocator);
    defer store.deinit();
    const addr = makeAddress(0x42).bytes;
    const slots = 16;
    var keys: [slots]SlotKey = undefined;
    var hashes: [slots]u64 = undefined;
    for (0..slots) |i| {
        keys[i] = SlotKey.init(addr, @as(u256, i) + 1);
        hashes[i] = keys[i].hash();
        _ = try store.putHashed(keys[i], hashes[i], 100 + i);
    }
    var acc: u64 = 0;
    for (0..ops) |i| {
        const idx = i & (slots - 1);
        const prev = try store.putHashed(keys[idx], hashes[idx], @as(u256, i) + 1);
        acc +%= @truncate(prev orelse 0);
    }
    std.mem.doNotOptimizeAway(&acc);
    return acc;
}

fn benchSlotStoreColdBurst(allocator: std.mem.Allocator, ops: u32) !u64 {
    var store = SlotStore.init(allocator);
    defer store.deinit();
    const addr = makeAddress(0x77).bytes;
    var acc: u64 = 0;
    const batch = 64;
    const rounds = @max(ops / batch, 1);
    for (0..rounds) |r| {
        store.clearRetainingCapacity();
        for (0..batch) |i| {
            const key = SlotKey.init(addr, @as(u256, r) * batch + i);
            const prev = try store.put(key, @as(u256, i) + 1);
            acc +%= if (prev == null) 1 else 0;
        }
    }
    std.mem.doNotOptimizeAway(&acc);
    return acc;
}

fn benchSlotStoreZeroToggleRestore(allocator: std.mem.Allocator, ops: u32) !u64 {
    var store = SlotStore.init(allocator);
    defer store.deinit();
    const addr = makeAddress(0x99).bytes;
    const key = SlotKey.init(addr, 1);
    const h = key.hash();
    _ = try store.putHashed(key, h, 1);
    var acc: u64 = 0;
    for (0..ops) |i| {
        const val: u256 = if (i & 1 == 0) 0 else 42;
        const prev = try store.putHashed(key, h, val);
        store.restore(key, prev);
        acc +%= store.nonZeroCount(addr);
    }
    std.mem.doNotOptimizeAway(&acc);
    return acc;
}

fn benchUndoLogSlotCycle(allocator: std.mem.Allocator, ops: u32) !u64 {
    var log: UndoLog = .empty;
    defer log.deinit(allocator);
    const addr = makeAddress(0xaa).bytes;
    var acc: u64 = 0;
    const batch = 32;
    const rounds = @max(ops / batch, 1);
    for (0..rounds) |_| {
        const start = log.len();
        for (0..batch) |i| {
            const key = SlotKey.init(addr, i);
            if (!log.isTopLiveSlot(start, .storage, .base, key)) {
                try log.reserve(allocator, .storage);
                log.pushSlot(.storage, .base, key, @as(u256, i));
            }
        }
        while (log.len() > start) {
            if (log.pop()) |rec| {
                acc +%= @truncate(rec.storage.previous orelse 0);
            }
        }
    }
    std.mem.doNotOptimizeAway(&acc);
    return acc;
}

fn runJumpTableLookup(allocator: std.mem.Allocator, count: usize, ops: u32) !u64 {
    const schedule = try allocator.alloc(u64, count + 1);
    defer allocator.free(schedule);
    @memset(schedule, 0);
    var table = try BenchJumpTable.create(allocator, count, schedule.ptr);
    defer table.deinit(allocator);
    for (0..count) |i| {
        try table.insert(@intCast(i * 11 + 3), i);
    }
    var acc: u64 = 0;
    for (0..ops) |i| {
        const idx = i % count;
        // 75% hits, 25% misses
        const pc: u32 = @intCast(if (i & 3 == 3) idx * 11 + 4 else idx * 11 + 3);
        acc +%= table.findOffset(pc) orelse 0;
    }
    std.mem.doNotOptimizeAway(&acc);
    return acc;
}

fn benchJumpTableSmall(allocator: std.mem.Allocator, ops: u32) !u64 {
    return runJumpTableLookup(allocator, 8, ops);
}

fn benchJumpTableMedium(allocator: std.mem.Allocator, ops: u32) !u64 {
    return runJumpTableLookup(allocator, 128, ops);
}

fn benchJumpTableLarge(allocator: std.mem.Allocator, ops: u32) !u64 {
    return runJumpTableLookup(allocator, 2048, ops);
}

fn buildRealisticBytecode(allocator: std.mem.Allocator, size: usize) ![]u8 {
    var code: std.ArrayList(u8) = .empty;
    errdefer code.deinit(allocator);
    try code.ensureTotalCapacity(allocator, size + 32);
    // Repeating pattern: JUMPDEST PUSH2 <next_jd> JUMP PUSH1 1 PUSH1 2 ADD DUP1 POP
    while (code.items.len + 16 <= size) {
        const next_jd: u16 = @intCast(code.items.len + 10);
        try code.appendSlice(allocator, &.{
            0x5b, // JUMPDEST
            0x61, @truncate(next_jd >> 8), @truncate(next_jd), // PUSH2 next_jd
            0x56, // JUMP
            0x60, 0x01, // PUSH1 1
            0x60, 0x02, // PUSH1 2
            0x01, // ADD
        });
    }
    try code.append(allocator, 0x5b); // final JUMPDEST
    try code.append(allocator, 0x00); // STOP
    return code.toOwnedSlice(allocator);
}

fn benchBytecodeAnalyze4k(allocator: std.mem.Allocator, ops: u32) !u64 {
    const code = try buildRealisticBytecode(allocator, 4096);
    defer allocator.free(code);
    const BB = struct { start: u16, end: u16 };
    const FI = struct {
        fusion_type: enum { constant_fold, iszero_jumpi },
        original_length: u8,
        folded_value: u256 = 0,
    };
    var acc: u64 = 0;
    for (0..ops) |_| {
        var analysis = try bytecode_analyze.bytecodeAnalyze(u16, BB, FI, allocator, code);
        acc +%= analysis.jumpdests.len + analysis.jump_fusions.count() + analysis.advanced_fusions.count();
        analysis.deinit(allocator);
    }
    std.mem.doNotOptimizeAway(&acc);
    return acc;
}

fn benchBytecodeInit4k(allocator: std.mem.Allocator, ops: u32) !u64 {
    const code = try buildRealisticBytecode(allocator, 4096);
    defer allocator.free(code);
    var acc: u64 = 0;
    for (0..ops) |_| {
        var bc = try Bytecode.init(allocator, code);
        acc +%= bc.len();
        bc.deinit();
    }
    std.mem.doNotOptimizeAway(&acc);
    return acc;
}

fn benchMemoryHotWords(allocator: std.mem.Allocator, ops: u32) !u64 {
    var mem = try Memory.init(allocator);
    defer mem.deinit(allocator);
    try mem.ensure_capacity(allocator, 4096);
    var acc: u256 = 0;
    for (0..ops) |i| {
        const off = (i & 127) * 32;
        try mem.set_u256(allocator, off, @as(u256, i) ^ acc);
        acc +%= try mem.get_u256(off);
    }
    const out: u64 = @truncate(acc);
    std.mem.doNotOptimizeAway(&out);
    return out;
}

fn benchMemoryGasExpansion(allocator: std.mem.Allocator, ops: u32) !u64 {
    var mem = try Memory.init(allocator);
    defer mem.deinit(allocator);
    var acc: u64 = 0;
    for (0..ops) |i| {
        const new_size = ((i & 1023) + 1) * 32;
        acc +%= mem.get_expansion_cost(new_size);
        acc +%= verified_ops.memoryGasCost(verified_ops.memoryWordCountFast(@intCast(new_size)));
    }
    std.mem.doNotOptimizeAway(&acc);
    return acc;
}

fn benchStackOps(allocator: std.mem.Allocator, ops: u32) !u64 {
    var stack = try Stack.init(allocator, null);
    defer stack.deinit(allocator);
    stack.push_unsafe(1);
    stack.push_unsafe(2);
    var acc: u64 = 0;
    for (0..ops) |i| {
        stack.push_unsafe(@as(u256, i));
        stack.dup_n_unsafe(2);
        stack.swap_n_unsafe(1);
        stack.binary_op_unsafe(struct {
            fn add(a: u256, b: u256) u256 {
                return a +% b;
            }
        }.add);
        acc +%= @truncate(stack.pop_unsafe());
    }
    std.mem.doNotOptimizeAway(&acc);
    return acc;
}

fn benchVerifiedOps(allocator: std.mem.Allocator, ops: u32) !u64 {
    _ = allocator;
    var acc: u256 = 0x123456789abcdef;
    const span = verified_ops.blockEntrySpan(2, 4, 1024);
    for (0..ops) |i| {
        const x: u256 = acc ^ (@as(u256, i) << 192) ^ (@as(u256, i) << 64);
        const y: u256 = (@as(u256, i) +% 1) | 1;
        const a = verified_ops.absTwoComp(x);
        const q = verified_ops.sdivFromUnsignedQuotient(x, y, a);
        const s = verified_ops.signextendFast(i & 31, q);
        const sh = verified_ops.sarFast(i & 255, s);
        const b = verified_ops.byteFast(i & 31, sh);
        const c = verified_ops.clzFast(sh);
        const e = verified_ops.expGasByteLenFast(sh);
        const g = verified_ops.blockStackGuardSpan(@intCast(i & 1023), 2, span);
        acc = sh ^ b ^ c ^ e ^ @backingInt(g);
    }
    const out: u64 = @truncate(acc);
    std.mem.doNotOptimizeAway(&out);
    return out;
}

fn benchMvMemoryWritePublishRead(allocator: std.mem.Allocator, ops: u32) !u64 {
    var mv = MVMemory.init(allocator);
    defer mv.deinit();
    try mv.reset(16);
    var ws: mv_memory.WriteSet = .{};
    defer ws.deinit(allocator);
    var affected: [2]u64 = .{ 0, 0 };
    const addr = makeAddress(0x55).bytes;
    var acc: u64 = 0;
    const batch = 16;
    const rounds = @max(ops / batch, 1);
    for (0..rounds) |r| {
        ws.clear();
        for (0..batch) |i| {
            const key: mv_memory.Key = .{ .storage = .{ .addr = addr, .slot = @as(u256, i) } };
            const h = mv_memory.hashKey(key);
            try ws.write(allocator, key, h, .{ .storage = @as(u256, r) + i });
        }
        const tx_idx: u32 = @intCast(r & 7);
        try ws.publish(&mv, .{ .tx_idx = tx_idx, .incarnation = @intCast(r) }, &affected);
        const probe: mv_memory.Key = .{ .storage = .{ .addr = addr, .slot = 3 } };
        const ph = mv_memory.hashKey(probe);
        switch (mv.readHashed(probe, ph, 15)) {
            .value => |v| acc +%= @truncate(v.value.storage),
            else => return error.UnexpectedMvRead,
        }
    }
    std.mem.doNotOptimizeAway(&acc);
    return acc;
}

/// The EVM of `tier1/internal_call_returns_cold`: room for every contract's
/// Tier 1 schedule, so none is evicted and rebuilt inside the measurement.
const ReturnsEvm = evm.Evm(.{
    .dispatch_cache_entries = 2 * returns_contracts,
    .dispatch_cache_bytes = 1024 * 1024 * 1024,
    .tracer_config = .disabled,
});
/// Debug builds (the kernel test below) keep the setup short.
const returns_contracts = if (builtin.mode == .debug) 16 else 2048;
/// Calls of one contract in a row that get all of its blocks published: a
/// replay-sized dispatch cache admits a code on its second call and emits its
/// Tier 1 blocks 64 calls later, and a block is published on its second visit.
const returns_setup_calls = 72;
const returns_calls = 160;
const returns_functions = 4;
const returns_body_steps = 12;
const returns_gas = 1_000_000;

/// Code that makes `returns_calls` internal calls of `returns_functions` shared
/// functions, the way Solidity does: push the return address, jump to the
/// function, and the function returns with a dynamic JUMP to the address on the
/// stack. Few functions and many call sites keep the instructions few and in
/// order, and leave the return targets spread over the whole jump table.
///
///   PUSH4 salt POP PUSH0                               distinct code per contract, [acc]
///   per call:      PUSH2 ret SWAP1 PUSH2 fn JUMP ret: JUMPDEST
///   after them:    POP STOP
///   per function:  JUMPDEST (PUSH1 k ADD DUP1 MUL) x returns_body_steps SWAP1 JUMP
fn buildInternalCallCode(allocator: std.mem.Allocator, salt: u32) ![]u8 {
    const prologue = 7;
    const call_len = 9;
    const function_len = 1 + 5 * returns_body_steps + 2;
    const functions_at = prologue + call_len * returns_calls + 2;
    const code = try allocator.alloc(u8, functions_at + function_len * returns_functions);
    errdefer allocator.free(code);
    code[0] = 0x63;
    std.mem.writeInt(u32, code[1..5], salt, .big);
    code[5] = 0x50;
    code[6] = 0x5F;
    for (0..returns_calls) |index| {
        const at = prologue + call_len * index;
        const ret: u16 = @intCast(at + call_len - 1);
        const function: u16 = @intCast(functions_at + function_len * (index % returns_functions));
        code[at] = 0x61;
        std.mem.writeInt(u16, code[at + 1 ..][0..2], ret, .big);
        code[at + 3] = 0x90;
        code[at + 4] = 0x61;
        std.mem.writeInt(u16, code[at + 5 ..][0..2], function, .big);
        code[at + 7] = 0x56;
        code[at + 8] = 0x5B;
    }
    code[functions_at - 2] = 0x50;
    code[functions_at - 1] = 0x00;
    for (0..returns_functions) |index| {
        var cursor: usize = functions_at + function_len * index;
        code[cursor] = 0x5B;
        cursor += 1;
        for (0..returns_body_steps) |step| {
            const constant: u8 = @truncate(1 + index + step);
            @memcpy(code[cursor..][0..5], &[_]u8{ 0x60, constant, 0x01, 0x80, 0x02 });
            cursor += 5;
        }
        code[cursor] = 0x90;
        code[cursor + 1] = 0x56;
    }
    return code;
}

/// `returns_contracts` contracts with the code above and one EVM that runs
/// each of them in Tier 1. Built by the first sample and kept for the
/// following ones: the benchmark measures schedules that exist but have left
/// the cache.
const ReturnsBench = struct {
    allocator: std.mem.Allocator,
    database: evm.Database,
    machine: ReturnsEvm,
    next: u32 = 0,

    const caller_seed = 0x1000;

    fn contract(index: u32) Address {
        return makeAddress(0x10_0000 + index);
    }

    fn create(allocator: std.mem.Allocator) !*ReturnsBench {
        const self = try allocator.create(ReturnsBench);
        errdefer allocator.destroy(self);
        self.allocator = allocator;
        self.next = 0;
        self.database = evm.Database.init(allocator);
        errdefer self.database.deinit();
        for (0..returns_contracts) |index| {
            const code = try buildInternalCallCode(allocator, @intCast(index));
            defer allocator.free(code);
            var account = evm.Account.zero();
            account.nonce = 1;
            account.code_hash = try self.database.set_code(code);
            try self.database.set_account(contract(@intCast(index)).bytes, account);
        }
        var block = evm.BlockInfo.init();
        block.gas_limit = 30_000_000;
        self.machine = try ReturnsEvm.init(allocator, &self.database, block, .{
            .gas_limit = block.gas_limit,
            .coinbase = block.coinbase,
            .chain_id = 1,
        }, 0, makeAddress(caller_seed));
        errdefer self.machine.deinit();
        // One contract at a time: calls of other codes in between would evict
        // it from the cache's small filter of codes seen once.
        for (0..returns_contracts) |_| {
            for (0..returns_setup_calls) |_| _ = try self.callOne(self.next);
            self.next += 1;
        }
        self.next = 0;
        const cached = self.machine.dispatch_cache.blockStats();
        const published = returns_contracts * (1 + returns_calls + returns_functions);
        if (cached.codes != returns_contracts or cached.ready_blocks < published) return error.Tier1NotReached;
        return self;
    }

    fn destroy(self: *ReturnsBench) void {
        const allocator = self.allocator;
        self.machine.deinit();
        self.database.deinit();
        allocator.destroy(self);
    }

    /// Call the next contract in turn; returns the gas it left.
    fn callNext(self: *ReturnsBench) !u64 {
        const index = self.next;
        self.next = (self.next + 1) % returns_contracts;
        return self.callOne(index);
    }

    fn callOne(self: *ReturnsBench, index: u32) !u64 {
        var result = self.machine.simulate(.{ .call = .{
            .caller = makeAddress(caller_seed),
            .to = contract(index),
            .value = 0,
            .input = &.{},
            .gas = returns_gas,
        } });
        defer result.deinit(self.allocator);
        if (!result.success) return error.ExecutionFailed;
        return result.gas_left;
    }
};

var returns_bench: ?*ReturnsBench = null;

/// Frees what `benchInternalCallReturnsCold` keeps between samples.
fn releaseReturnsBench() void {
    if (returns_bench) |bench| bench.destroy();
    returns_bench = null;
}

/// One op is one call of a contract that makes `returns_calls` internal
/// calls. The contracts take turns, so between two calls of the same contract
/// all the others run and its Tier 1 jump table leaves the cache: the cost of
/// an internal-call return on real blocks, which a loop in one contract hides.
fn benchInternalCallReturnsCold(allocator: std.mem.Allocator, ops: u32) !u64 {
    const bench = returns_bench orelse blk: {
        const created = try ReturnsBench.create(allocator);
        returns_bench = created;
        break :blk created;
    };
    var acc: u64 = 0;
    for (0..ops) |_| acc +%= try bench.callNext();
    std.mem.doNotOptimizeAway(&acc);
    return acc;
}

const BN254_P: u256 = 0x30644e72e131a029b85045b68181585d97816a916871ca8d3c208c16d87cfd47;

fn benchBarrettMulmodCached(allocator: std.mem.Allocator, ops: u32) !u64 {
    _ = allocator;
    var a: u256 = 0x123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef;
    const b: u256 = 0x20644e72e131a029b85045b68181585d97816a916871ca8d3c208c16d87cfd43;
    var acc: u64 = 0;
    for (0..ops) |_| {
        const wide = @as(u512, a) * b;
        a = barrett_mulmod.mulmod4Limbs(a, b, wide, BN254_P);
        acc ^= @truncate(a);
    }
    std.mem.doNotOptimizeAway(&acc);
    return acc;
}

fn benchBarrettMulmodUnreduced(allocator: std.mem.Allocator, ops: u32) !u64 {
    _ = allocator;
    const moduli = [_]u256{
        BN254_P,
        0x30644e72e131a029b85045b68181585d2833e84879b9709143e1f593f0000001,
        0xfffffffffffffffffffffffffffffffffffffffffffffffffffffffefffffc2f,
        (@as(u256, 1) << 255) - 19,
        (@as(u256, 1) << 192) + 0x123456789abcdef,
    };
    var a: u256 = std.math.maxInt(u256) - 37;
    const b: u256 = std.math.maxInt(u256) - 91;
    var acc: u64 = 0;
    for (0..ops) |i| {
        const m = moduli[i % moduli.len];
        const wide = @as(u512, a) * b;
        const r = barrett_mulmod.mulmod4Limbs(a, b, wide, m);
        a = r | (@as(u256, 1) << 255);
        acc +%= @truncate(r);
    }
    std.mem.doNotOptimizeAway(&acc);
    return acc;
}

fn benchKeccakFastFixed(comptime len: usize, ops: u32) u64 {
    var input: [len]u8 = undefined;
    for (&input, 0..) |*byte, i| byte.* = @truncate(i *% 31 +% 7);
    var out: [32]u8 = undefined;
    var acc: u64 = 0;
    for (0..ops) |i| {
        input[0] = @truncate(i);
        input[len - 1] ^= @truncate(acc);
        keccak_fast.keccak256Bytes(&input, &out);
        acc ^= std.mem.readInt(u64, out[0..8], .little);
    }
    std.mem.doNotOptimizeAway(&acc);
    return acc;
}

fn benchKeccakFast32b(allocator: std.mem.Allocator, ops: u32) !u64 {
    _ = allocator;
    return benchKeccakFastFixed(32, ops);
}

fn benchKeccakFast64b(allocator: std.mem.Allocator, ops: u32) !u64 {
    _ = allocator;
    return benchKeccakFastFixed(64, ops);
}

fn benchKeccakFast128b(allocator: std.mem.Allocator, ops: u32) !u64 {
    _ = allocator;
    return benchKeccakFastFixed(128, ops);
}

fn benchBn254FpMontMul(allocator: std.mem.Allocator, ops: u32) !u64 {
    _ = allocator;
    var a = FpMont.init(0x112233445566778899aabbccddeeff00112233445566778899aabbccddeeff01);
    const b = FpMont.init(0x20644e72e131a029b85045b68181585d97816a916871ca8d3c208c16d87cfd41);
    var acc: u64 = 0;
    for (0..ops) |_| {
        a = a.mul(&b);
        acc ^= @truncate(a.value);
    }
    std.mem.doNotOptimizeAway(&acc);
    return acc;
}

fn benchBn254FpReduceSmallMultiple(allocator: std.mem.Allocator, ops: u32) !u64 {
    _ = allocator;
    const p_wide: u320 = FpMont.FP_MOD;
    var acc: u64 = 0;
    for (0..ops) |i| {
        const mult: u320 = @intCast(i % 10);
        const rem: u320 = (@as(u320, i *% 0x9e3779b97f4a7c15) ^ acc) % p_wide;
        const wide: u320 = mult * p_wide + rem;
        const reduced = FpMont.reduceSmallMultiple(wide);
        acc +%= @truncate(reduced.value);
    }
    std.mem.doNotOptimizeAway(&acc);
    return acc;
}

fn benchJitAnalyze4k(allocator: std.mem.Allocator, ops: u32) !u64 {
    const code = try buildRealisticBytecode(allocator, 4096);
    defer allocator.free(code);
    const opts = jit.Options.forFork(.osaka);
    const kinds = jit.analysis.kindTable(opts);
    var acc: u64 = 0;
    for (0..ops) |_| {
        var an: jit.analysis.Analysis = .{};
        defer an.deinit(allocator);
        if (try jit.analysis.analyze(allocator, code, &kinds, &an)) {
            acc +%= an.blocks.items.len + an.dest_map.len;
        }
    }
    std.mem.doNotOptimizeAway(&acc);
    return acc;
}

fn benchJitAssembleDualIsa4k(allocator: std.mem.Allocator, ops: u32) !u64 {
    const code = try buildRealisticBytecode(allocator, 4096);
    defer allocator.free(code);
    var opts = jit.Options.forFork(.osaka);
    opts.inline_return = true;
    var acc: u64 = 0;
    for (0..ops) |_| {
        if (try jit.assemble(allocator, code, opts)) |a64_val| {
            var a64 = a64_val;
            defer a64.deinit(allocator);
            acc +%= a64.words.len;
        }
        if (try jit.assembleX86_64(allocator, code, opts)) |x64_val| {
            var x64 = x64_val;
            defer x64.deinit(allocator);
            acc +%= x64.code.len;
        }
    }
    std.mem.doNotOptimizeAway(&acc);
    return acc;
}

fn benchCalldataZeroCount4k(allocator: std.mem.Allocator, ops: u32) !u64 {
    const buf = try allocator.alloc(u8, 4096);
    defer allocator.free(buf);
    for (buf, 0..) |*byte, i| {
        // Realistic ABI calldata: ~60% zero padding bytes, ~40% non-zero payload.
        byte.* = if ((i & 31) < 20) 0 else @truncate((i *% 17) | 1);
    }
    const eips = Eips{ .hardfork = .OSAKA };
    var acc: u64 = 0;
    for (0..ops) |i| {
        buf[i & 4095] ^= @as(u8, @truncate(i & 1));
        acc +%= eips.tokens_in_calldata(buf);
    }
    std.mem.doNotOptimizeAway(&acc);
    return acc;
}

const cases = [_]Case{
    .{ .name = "slot_hash/hash_52b", .ops_per_iter = 4096, .runFn = benchSlotHash },
    .{ .name = "access_list/addr_warm_hit", .ops_per_iter = 4096, .runFn = benchAccessListWarmAddr },
    .{ .name = "access_list/slot_warm_two_alternating", .ops_per_iter = 4096, .runFn = benchAccessListWarmTwoSlots },
    .{ .name = "access_list/slot_cold_spill_revert", .ops_per_iter = 1024, .runFn = benchAccessListColdSpillRevert },
    .{ .name = "slot_store/put_overwrite_warm", .ops_per_iter = 4096, .runFn = benchSlotStoreWarmOverwrite },
    .{ .name = "slot_store/put_cold_burst_same_addr", .ops_per_iter = 2048, .runFn = benchSlotStoreColdBurst },
    .{ .name = "slot_store/zero_toggle_and_restore", .ops_per_iter = 4096, .runFn = benchSlotStoreZeroToggleRestore },
    .{ .name = "undo_log/reserve_push_pop_slots", .ops_per_iter = 4096, .runFn = benchUndoLogSlotCycle },
    .{ .name = "jump_table/lookup_small_8", .ops_per_iter = 8192, .runFn = benchJumpTableSmall },
    .{ .name = "jump_table/lookup_medium_128", .ops_per_iter = 8192, .runFn = benchJumpTableMedium },
    .{ .name = "jump_table/lookup_large_2048", .ops_per_iter = 8192, .runFn = benchJumpTableLarge },
    .{ .name = "bytecode/analyze_4kb", .ops_per_iter = 64, .runFn = benchBytecodeAnalyze4k },
    .{ .name = "bytecode/init_validate_4kb", .ops_per_iter = 64, .runFn = benchBytecodeInit4k },
    .{ .name = "memory/mload_mstore_hot_4kb", .ops_per_iter = 4096, .runFn = benchMemoryHotWords },
    .{ .name = "memory/expand_gas_calc", .ops_per_iter = 8192, .runFn = benchMemoryGasExpansion },
    .{ .name = "stack/push_dup_swap_add_pop", .ops_per_iter = 8192, .runFn = benchStackOps },
    .{ .name = "verified_ops/branchless_suite", .ops_per_iter = 8192, .runFn = benchVerifiedOps },
    .{ .name = "block_stm/mv_write_publish_read", .ops_per_iter = 512, .runFn = benchMvMemoryWritePublishRead },
    .{ .name = "tier1/internal_call_returns_cold", .ops_per_iter = returns_contracts, .runFn = benchInternalCallReturnsCold },
    .{ .name = "barrett_mulmod/cached_bn254_prime", .ops_per_iter = 4096, .runFn = benchBarrettMulmodCached },
    .{ .name = "barrett_mulmod/unreduced_knuth_precomp", .ops_per_iter = 1024, .runFn = benchBarrettMulmodUnreduced },
    .{ .name = "keccak_fast/hash_32b_storage_slot", .ops_per_iter = 4096, .runFn = benchKeccakFast32b },
    .{ .name = "keccak_fast/hash_64b_mapping_slot", .ops_per_iter = 4096, .runFn = benchKeccakFast64b },
    .{ .name = "keccak_fast/hash_128b_single_block", .ops_per_iter = 4096, .runFn = benchKeccakFast128b },
    .{ .name = "bn254/fp_mont_mul_cios", .ops_per_iter = 4096, .runFn = benchBn254FpMontMul },
    .{ .name = "bn254/fp_reduce_small_multiple", .ops_per_iter = 8192, .runFn = benchBn254FpReduceSmallMultiple },
    .{ .name = "jit/analyze_4kb_static_cfg", .ops_per_iter = 64, .runFn = benchJitAnalyze4k },
    .{ .name = "jit/assemble_dual_isa_4kb", .ops_per_iter = 16, .runFn = benchJitAssembleDualIsa4k },
    .{ .name = "calldata/count_zero_bytes_4kb", .ops_per_iter = 2048, .runFn = benchCalldataZeroCount4k },
};

const MicroRow = struct {
    name: []const u8,
    ops_per_iter: u32,
    median_ns_per_op: f64,
    mean_ns_per_op: f64,
    p95_ns_per_op: f64,
    p99_ns_per_op: f64,
    mad_ns_per_op: f64,
    cv_pct: f64,
    ops_per_sec: f64,
    samples_ns: []const u64,
};

const MicroReport = struct {
    kind: []const u8 = "micro-bench",
    schema_version: u32 = 1,
    timestamp_unix: i64,
    compiler: []const u8 = builtin.zig_version_string,
    architecture: []const u8 = @tagName(builtin.cpu.arch),
    os: []const u8 = @tagName(builtin.os.tag),
    cpu: []const u8 = builtin.cpu.model.name,
    optimize: []const u8 = @tagName(builtin.mode),
    iterations: usize,
    warmup: usize,
    results: []const MicroRow,
};

fn writeMicroJson(io: std.Io, path: []const u8, data: MicroReport) !void {
    var buffer: [16384]u8 = undefined;
    var file = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .make_path = true, .replace = true });
    defer file.deinit(io);
    var file_writer = file.file.writer(io, &buffer);
    try std.json.Stringify.value(data, .{ .whitespace = .indent_2 }, &file_writer.interface);
    try file_writer.interface.writeByte('\n');
    try file_writer.interface.flush();
    try file.replace(io);
}

pub fn main(init: std.process.Init) void {
    run(init.io, init.minimal.args) catch |err| {
        var buf: [1024]u8 = undefined;
        var stderr = std.Io.File.stderr().writer(init.io, &buf);
        stderr.interface.print("guillotine-micro-bench: {s}\n", .{@errorName(err)}) catch std.process.exit(2);
        stderr.interface.flush() catch std.process.exit(2);
        std.process.exit(1);
    };
}

fn run(io: std.Io, process_args: std.process.Args) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    defer releaseReturnsBench();
    const args = try process_args.toSlice(allocator);
    var options = try cli.parse(args[1..]);
    if (args.len == 1) {
        options.iterations = 30;
        options.warmup = 5;
    }
    var buf: [16384]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buf);
    const writer = &stdout.interface;
    if (options.help) {
        try writer.writeAll(
            \\Usage: guillotine-micro-bench [--filter <substring>] [--iterations <N>] [--warmup <N>] [--json <path>] [--help]
            \\
            \\Runs component microbenchmarks for hot Guillotine subsystems in ReleaseFast.
            \\When --json <path> is given, writes atomic JSON with per-iteration samples_ns
            \\for statistical A/B regression gating via scripts/bench-compare.py.
            \\
        );
        try writer.flush();
        return;
    }
    if (builtin.mode != .fast) return error.ReleaseFastRequired;

    try writer.writeAll("| Microbenchmark | Ops/iter | Median ns/op | Mean ns/op | p95 ns/op | MAD ns/op | CV% | Mops/s |\n");
    try writer.writeAll("|---|---:|---:|---:|---:|---:|---:|---:|\n");

    const samples = try allocator.alloc(u64, options.iterations);
    var rows: std.ArrayList(MicroRow) = .empty;
    var matched: usize = 0;
    for (cases) |c| {
        if (!cli.matches(c.name, options.filter)) continue;
        matched += 1;
        for (0..options.warmup) |_| {
            _ = try c.runFn(std.heap.smp_allocator, c.ops_per_iter);
        }
        for (samples) |*sample| {
            const start = std.Io.Timestamp.now(io, .awake);
            const result = try c.runFn(std.heap.smp_allocator, c.ops_per_iter);
            std.mem.doNotOptimizeAway(result);
            const dt = start.durationTo(std.Io.Timestamp.now(io, .awake)).nanoseconds;
            sample.* = @intCast(@max(dt, 0));
        }
        const raw_samples = if (options.json_set) try allocator.dupe(u64, samples) else &.{};
        const s = try stats.summarize(samples, c.ops_per_iter, 0);
        const ops_f: f64 = @floatFromInt(c.ops_per_iter);
        const med = s.median_ns / ops_f;
        const mean = s.mean_ns / ops_f;
        const p95 = @as(f64, @floatFromInt(s.p95_ns)) / ops_f;
        const p99 = @as(f64, @floatFromInt(s.p99_ns)) / ops_f;
        const mad = s.mad_ns / ops_f;
        try writer.print(
            "| {s} | {d} | {d:.2} | {d:.2} | {d:.2} | {d:.2} | {d:.1} | {d:.2} |\n",
            .{
                c.name,
                c.ops_per_iter,
                med,
                mean,
                p95,
                mad,
                s.cv_pct,
                s.ops_per_sec / 1e6,
            },
        );
        if (options.json_set) {
            try rows.append(allocator, .{
                .name = c.name,
                .ops_per_iter = c.ops_per_iter,
                .median_ns_per_op = med,
                .mean_ns_per_op = mean,
                .p95_ns_per_op = p95,
                .p99_ns_per_op = p99,
                .mad_ns_per_op = mad,
                .cv_pct = s.cv_pct,
                .ops_per_sec = s.ops_per_sec,
                .samples_ns = raw_samples,
            });
        }
    }
    if (matched == 0) return error.NoMatchingBenchmarks;
    try writer.flush();
    if (options.json_set) {
        try writeMicroJson(io, options.json, .{
            .timestamp_unix = std.Io.Timestamp.now(io, .real).toSeconds(),
            .iterations = options.iterations,
            .warmup = options.warmup,
            .results = rows.items,
        });
    }
}

test "all microbenchmark kernels run cleanly and deterministically" {
    const allocator = std.testing.allocator;
    defer releaseReturnsBench();
    for (cases) |c| {
        const small_ops: u32 = @min(c.ops_per_iter, 32);
        const a = try c.runFn(allocator, small_ops);
        const b = try c.runFn(allocator, small_ops);
        try std.testing.expectEqual(a, b);
    }
}
