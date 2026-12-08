//! Deterministic, zero-flake performance regression gates.
//!
//! Rather than asserting brittle wall-clock timings on shared CI runners, these
//! tests enforce exact structural performance invariants using a counting
//! allocator and Guillotine's internal cache/JIT/Block-STM counters:
//!   1. `plainTransfer` fast path: 0 heap allocations and 0 dispatch misses.
//!   2. Warm storage counter & Fibonacci loops: 0 heap allocations and 0 cache
//!      misses per steady-state call.
//!   3. Warm nested `STATICCALL`: 0 heap allocations and 0 cache misses for both
//!      parent and child frames.
//!   4. Cold Tier 0 single-shot contract: avoids eager Tier 1 schedule build.
//!   5. Tier 2 native JIT (`.eager`): 0 interpreter fallbacks and 0 compile
//!      failures, with exact gas/output parity against the interpreter.
//!   6. `DispatchCache` memory & entry caps: strictly bounded under code churn.
//!   7. Block-STM disjoint multi-sender block: 0 re-executions across 1/2/4
//!      workers and exact MPT state-root parity with serial execution.
const std = @import("std");
const evm = @import("guillotine");
const voltaire = @import("voltaire");
const Address = voltaire.Address.Address;

const CountingAllocator = struct {
    parent: std.mem.Allocator,
    allocs: usize = 0,
    resizes: usize = 0,
    remaps: usize = 0,
    frees: usize = 0,
    bytes_allocated: usize = 0,

    fn reset(self: *CountingAllocator) void {
        self.allocs = 0;
        self.resizes = 0;
        self.remaps = 0;
        self.frees = 0;
        self.bytes_allocated = 0;
    }

    fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable = std.mem.Allocator.VTable{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, return_address: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        const ptr = self.parent.rawAlloc(len, alignment, return_address);
        if (ptr != null) {
            self.allocs += 1;
            self.bytes_allocated += len;
        }
        return ptr;
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, return_address: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        const ok = self.parent.rawResize(memory, alignment, new_len, return_address);
        if (ok) self.resizes += 1;
        return ok;
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, return_address: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        const ptr = self.parent.rawRemap(memory, alignment, new_len, return_address);
        if (ptr != null) {
            self.remaps += 1;
            if (new_len > memory.len) self.bytes_allocated += new_len - memory.len;
        }
        return ptr;
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, return_address: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        self.frees += 1;
        self.parent.rawFree(memory, alignment, return_address);
    }
};

fn defaultBlock() evm.BlockInfo {
    var block = evm.BlockInfo.init();
    block.chain_id = 1;
    block.number = 24_000_000;
    block.timestamp = 1_800_000_000;
    block.gas_limit = 30_000_000;
    block.base_fee = 0;
    return block;
}

fn defaultTxCtx(gas_limit: u64) evm.TransactionContext {
    return .{
        .gas_limit = gas_limit,
        .coinbase = voltaire.ZERO_ADDRESS,
        .chain_id = 1,
    };
}

/// Increment storage slot 0 by 1 and STOP (empty output => 0 CallResult output allocs).
const counter_code = [_]u8{
    0x5f, // PUSH0
    0x54, // SLOAD
    0x60, 0x01, // PUSH1 1
    0x01, // ADD
    0x5f, // PUSH0
    0x55, // SSTORE
    0x00, // STOP
};

/// Compute fib(32) in a loop and either STOP (silent) or RETURN 32 bytes.
fn buildFibonacciBytecode(allocator: std.mem.Allocator, return_word: bool) ![]u8 {
    var code: std.ArrayList(u8) = .empty;
    errdefer code.deinit(allocator);
    // a=0 -> mem[0], b=1 -> mem[32], stack = [32]
    try code.appendSlice(allocator, &.{
        0x5f, 0x5f, 0x52, // MSTORE(0, 0)
        0x60, 0x01, 0x60, 0x20, 0x52, // MSTORE(32, 1)
        0x60, 0x20, // PUSH1 32 (counter)
    });
    const start_pc: u8 = @intCast(code.items.len);
    try code.append(allocator, 0x5b); // JUMPDEST
    try code.appendSlice(allocator, &.{ 0x80, 0x15, 0x60 });
    const patch_pos = code.items.len;
    try code.appendSlice(allocator, &.{ 0x00, 0x57 }); // JUMPI end
    try code.appendSlice(allocator, &.{
        0x60, 0x01, 0x90, 0x03, // counter - 1
        0x5f, 0x51, // a = MLOAD(0)
        0x60, 0x20, 0x51, // b = MLOAD(32)
        0x80, 0x5f, 0x52, // MSTORE(0, b)
        0x01, 0x60, 0x20, 0x52, // MSTORE(32, a + b)
        0x60, start_pc, 0x56, // JUMP start
    });
    const end_pc: u8 = @intCast(code.items.len);
    code.items[patch_pos] = end_pc;
    try code.append(allocator, 0x5b); // JUMPDEST end
    try code.append(allocator, 0x50); // POP counter
    if (return_word) {
        try code.appendSlice(allocator, &.{ 0x60, 0x20, 0x5f, 0xf3 }); // RETURN(0, 32) -> fib(32)
    } else {
        try code.append(allocator, 0x00); // STOP
    }
    return code.toOwnedSlice(allocator);
}

test "perf budget: plainTransfer fast path makes zero heap allocations and zero dispatch misses" {
    const FastEvm = evm.Evm(.{
        .eips = .{ .hardfork = .OSAKA },
        .track_state_dump = false,
    });
    const alice = Address.fromU256(0xa11ce);
    const bob = Address.fromU256(0xb0b);

    var counting = CountingAllocator{ .parent = std.testing.allocator };
    const alloc = counting.allocator();

    var db = evm.Database.init(alloc);
    defer db.deinit();
    try db.set_account(alice.bytes, .{ .balance = 1_000_000_000, .nonce = 0, .code_hash = @splat(0), .storage_root = @splat(0) });
    try db.set_account(bob.bytes, .{ .balance = 100, .nonce = 0, .code_hash = @splat(0), .storage_root = @splat(0) });

    var vm = try FastEvm.init(alloc, &db, defaultBlock(), defaultTxCtx(1_000_000), 0, alice);
    defer vm.deinit();

    // Warm up account map & DB structures once.
    {
        var warm = vm.call(.{ .call = .{ .caller = alice, .to = bob, .value = 1, .input = &.{}, .gas = 21_000 } });
        defer warm.deinit(alloc);
        try std.testing.expect(warm.success);
    }

    counting.reset();
    const n_transfers: usize = 32;
    for (0..n_transfers) |_| {
        var res = vm.call(.{ .call = .{ .caller = alice, .to = bob, .value = 1, .input = &.{}, .gas = 21_000 } });
        defer res.deinit(alloc);
        try std.testing.expect(res.success);
        try std.testing.expectEqual(@as(u64, 0), res.gas_left);
    }

    try std.testing.expectEqual(@as(usize, 0), counting.allocs);
    try std.testing.expectEqual(@as(usize, 0), counting.remaps);
    try std.testing.expectEqual(@as(u64, 0), vm.dispatch_cache.misses);
    try std.testing.expectEqual(@as(usize, 0), vm.dispatch_cache.entries.count());
    try std.testing.expectEqual(@as(u256, 100 + 1 + n_transfers), try db.get_balance(bob.bytes));
}

test "perf budget: warm storage counter and Fibonacci loop hit zero heap allocations and zero dispatch misses" {
    const FastEvm = evm.Evm(.{
        .eips = .{ .hardfork = .OSAKA },
        .track_state_dump = false,
    });
    const caller = Address.fromU256(0x1000);
    const counter_addr = Address.fromU256(0x2001);
    const fib_addr = Address.fromU256(0x2002);

    const fib_code = try buildFibonacciBytecode(std.testing.allocator, false);
    defer std.testing.allocator.free(fib_code);

    var counting = CountingAllocator{ .parent = std.testing.allocator };
    const alloc = counting.allocator();

    var db = evm.Database.init(alloc);
    defer db.deinit();
    try db.set_account(caller.bytes, .{ .balance = 1_000_000_000, .nonce = 0, .code_hash = @splat(0), .storage_root = @splat(0) });
    const counter_hash = try db.set_code(&counter_code);
    try db.set_account(counter_addr.bytes, .{ .balance = 0, .nonce = 1, .code_hash = counter_hash, .storage_root = @splat(0) });
    const fib_hash = try db.set_code(fib_code);
    try db.set_account(fib_addr.bytes, .{ .balance = 0, .nonce = 1, .code_hash = fib_hash, .storage_root = @splat(0) });

    var vm = try FastEvm.init(alloc, &db, defaultBlock(), defaultTxCtx(1_000_000), 0, caller);
    defer vm.deinit();

    // Warm up both contracts past Tier 0 promotion & settle call arena / storage bucket.
    // A cached code runs two uncached calls and `tier0_admit_calls` pure Tier 0
    // calls before a call visits and publishes its blocks, which allocates.
    const warmup_calls: usize = 2 + @as(usize, FastEvm.Baseline.Blocks.tier0_admit_calls) + 4;
    for (0..warmup_calls) |_| {
        var r1 = vm.call(.{ .call = .{ .caller = caller, .to = counter_addr, .value = 0, .input = &.{}, .gas = 500_000 } });
        defer r1.deinit(alloc);
        try std.testing.expect(r1.success);

        var r2 = vm.call(.{ .call = .{ .caller = caller, .to = fib_addr, .value = 0, .input = &.{}, .gas = 500_000 } });
        defer r2.deinit(alloc);
        try std.testing.expect(r2.success);
    }

    counting.reset();
    const hits_before = vm.dispatch_cache.hits;
    const misses_before = vm.dispatch_cache.misses;
    const steady_calls: usize = 20;
    for (0..steady_calls) |_| {
        var r1 = vm.call(.{ .call = .{ .caller = caller, .to = counter_addr, .value = 0, .input = &.{}, .gas = 500_000 } });
        defer r1.deinit(alloc);
        try std.testing.expect(r1.success);

        var r2 = vm.call(.{ .call = .{ .caller = caller, .to = fib_addr, .value = 0, .input = &.{}, .gas = 500_000 } });
        defer r2.deinit(alloc);
        try std.testing.expect(r2.success);
    }

    try std.testing.expectEqual(@as(usize, 0), counting.allocs);
    try std.testing.expectEqual(@as(usize, 0), counting.remaps);
    try std.testing.expectEqual(misses_before, vm.dispatch_cache.misses);
    try std.testing.expect(vm.dispatch_cache.hits >= hits_before + steady_calls * 2);
    try std.testing.expectEqual(@as(u256, warmup_calls + steady_calls), try db.get_storage(counter_addr.bytes, 0));
}

test "perf budget: warm nested STATICCALL makes zero heap allocations and zero dispatch misses" {
    const FastEvm = evm.Evm(.{
        .eips = .{ .hardfork = .OSAKA },
        .track_state_dump = false,
    });
    const caller = Address.fromU256(0x1000);
    const parent = Address.fromU256(0x3001);
    const child = Address.fromU256(0x3002);

    // Child returns 42 (32 bytes); parent STATICCALLs child, verifies result == 42, and STOPs.
    const child_code = [_]u8{ 0x60, 0x2a, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 };
    const parent_code = [_]u8{
        0x60, 0x20, // 0..1: retSize = 32
        0x5f, // 2: retOffset = 0
        0x5f, // 3: argsSize = 0
        0x5f, // 4: argsOffset = 0
        0x61, 0x30, 0x02, // 5..7: addr = 0x3002
        0x62, 0x01, 0x86, 0xa0, // 8..11: gas = 100_000
        0xfa, // 12: STATICCALL
        0x50, // 13: POP success
        0x5f, 0x51, // 14..15: MLOAD(0)
        0x60, 0x2a, // 16..17: PUSH1 42
        0x14, // 18: EQ
        0x60, 25, // 19..20: PUSH1 25 (JUMPDEST)
        0x57, // 21: JUMPI
        0x5f, 0x5f, 0xfd, // 22..24: REVERT(0, 0)
        0x5b, // 25: JUMPDEST
        0x00, // 26: STOP
    };
    try std.testing.expectEqual(@as(u8, 0x5b), parent_code[25]);

    var counting = CountingAllocator{ .parent = std.testing.allocator };
    const alloc = counting.allocator();

    var db = evm.Database.init(alloc);
    defer db.deinit();
    try db.set_account(caller.bytes, .{ .balance = 1_000_000_000, .nonce = 0, .code_hash = @splat(0), .storage_root = @splat(0) });
    const child_hash = try db.set_code(&child_code);
    try db.set_account(child.bytes, .{ .balance = 0, .nonce = 1, .code_hash = child_hash, .storage_root = @splat(0) });
    const parent_hash = try db.set_code(&parent_code);
    try db.set_account(parent.bytes, .{ .balance = 0, .nonce = 1, .code_hash = parent_hash, .storage_root = @splat(0) });

    var vm = try FastEvm.init(alloc, &db, defaultBlock(), defaultTxCtx(1_000_000), 0, caller);
    defer vm.deinit();

    // Parent and child both publish their blocks before counting starts; see
    // the warm-up of the storage counter test.
    const warmup_calls: usize = 2 + @as(usize, FastEvm.Baseline.Blocks.tier0_admit_calls) + 4;
    for (0..warmup_calls) |_| {
        var r = vm.call(.{ .call = .{ .caller = caller, .to = parent, .value = 0, .input = &.{}, .gas = 500_000 } });
        defer r.deinit(alloc);
        try std.testing.expect(r.success);
    }

    counting.reset();
    const hits_before = vm.dispatch_cache.hits;
    const misses_before = vm.dispatch_cache.misses;
    const steady: usize = 16;
    for (0..steady) |_| {
        var r = vm.call(.{ .call = .{ .caller = caller, .to = parent, .value = 0, .input = &.{}, .gas = 500_000 } });
        defer r.deinit(alloc);
        try std.testing.expect(r.success);
    }

    try std.testing.expectEqual(@as(usize, 0), counting.allocs);
    try std.testing.expectEqual(@as(usize, 0), counting.remaps);
    try std.testing.expectEqual(misses_before, vm.dispatch_cache.misses);
    try std.testing.expect(vm.dispatch_cache.hits >= hits_before + steady * 2);
}

test "perf budget: cold Tier 0 single-shot contract skips eager Tier 1 dispatch build" {
    const ColdEvm = evm.Evm(.{
        .eips = .{ .hardfork = .OSAKA },
        .enable_cold_tier0 = true,
        .track_state_dump = false,
    });
    const EagerEvm = evm.Evm(.{
        .eips = .{ .hardfork = .OSAKA },
        .enable_cold_tier0 = false,
        .track_state_dump = false,
    });
    const allocator = std.testing.allocator;
    const caller = Address.fromU256(0x1000);
    const contract = Address.fromU256(0x4001);
    // Straight-line arithmetic returning (19 + 23) * 2 = 84.
    const code = [_]u8{ 0x60, 19, 0x60, 23, 0x01, 0x60, 2, 0x02, 0x5f, 0x52, 0x60, 32, 0x5f, 0xf3 };

    var cold_db = evm.Database.init(allocator);
    defer cold_db.deinit();
    var eager_db = evm.Database.init(allocator);
    defer eager_db.deinit();
    for ([_]*evm.Database{ &cold_db, &eager_db }) |db| {
        try db.set_account(caller.bytes, .{ .balance = 1_000_000_000, .nonce = 0, .code_hash = @splat(0), .storage_root = @splat(0) });
        const hash = try db.set_code(&code);
        try db.set_account(contract.bytes, .{ .balance = 0, .nonce = 1, .code_hash = hash, .storage_root = @splat(0) });
    }

    var cold_vm = try ColdEvm.init(allocator, &cold_db, defaultBlock(), defaultTxCtx(1_000_000), 0, caller);
    defer cold_vm.deinit();
    var eager_vm = try EagerEvm.init(allocator, &eager_db, defaultBlock(), defaultTxCtx(1_000_000), 0, caller);
    defer eager_vm.deinit();

    var cold_res = cold_vm.call(.{ .call = .{ .caller = caller, .to = contract, .value = 0, .input = &.{}, .gas = 500_000 } });
    defer cold_res.deinit(allocator);
    var eager_res = eager_vm.call(.{ .call = .{ .caller = caller, .to = contract, .value = 0, .input = &.{}, .gas = 500_000 } });
    defer eager_res.deinit(allocator);

    try std.testing.expect(cold_res.success);
    try std.testing.expectEqual(eager_res.success, cold_res.success);
    try std.testing.expectEqual(eager_res.gas_left, cold_res.gas_left);
    try std.testing.expectEqualSlices(u8, eager_res.output, cold_res.output);
    try std.testing.expectEqual(@as(u256, 84), std.mem.readInt(u256, cold_res.output[0..32], .big));
    // Cold Tier 0 must NOT allocate a Tier 1 DispatchCache entry for a single-shot call.
    try std.testing.expectEqual(@as(usize, 0), cold_vm.dispatch_cache.entries.count());
    try std.testing.expectEqual(@as(usize, 1), eager_vm.dispatch_cache.entries.count());
}

test "perf budget: Tier 2 JIT eager policy executes natively with zero interpreter fallbacks" {
    const JitEvm = evm.Evm(.{
        .eips = .{ .hardfork = .OSAKA },
        .enable_jit = true,
        .tier_policy = .eager,
        .track_state_dump = false,
    });
    if (!JitEvm.JitBridge.supported) return;

    const RefEvm = evm.Evm(.{
        .eips = .{ .hardfork = .OSAKA },
        .enable_jit = false,
        .enable_cold_tier0 = false,
        .track_state_dump = false,
    });

    const allocator = std.testing.allocator;
    const caller = Address.fromU256(0x1000);
    const contract = Address.fromU256(0x5001);
    const fib_code = try buildFibonacciBytecode(allocator, true);
    defer allocator.free(fib_code);

    var jit_db = evm.Database.init(allocator);
    defer jit_db.deinit();
    var ref_db = evm.Database.init(allocator);
    defer ref_db.deinit();
    for ([_]*evm.Database{ &jit_db, &ref_db }) |db| {
        try db.set_account(caller.bytes, .{ .balance = 1_000_000_000, .nonce = 0, .code_hash = @splat(0), .storage_root = @splat(0) });
        const hash = try db.set_code(fib_code);
        try db.set_account(contract.bytes, .{ .balance = 0, .nonce = 1, .code_hash = hash, .storage_root = @splat(0) });
    }

    var ref_vm = try RefEvm.init(allocator, &ref_db, defaultBlock(), defaultTxCtx(1_000_000), 0, caller);
    defer ref_vm.deinit();
    var ref_res = ref_vm.call(.{ .call = .{ .caller = caller, .to = contract, .value = 0, .input = &.{}, .gas = 500_000 } });
    defer ref_res.deinit(allocator);
    try std.testing.expect(ref_res.success);
    try std.testing.expectEqual(@as(u256, 2_178_309), std.mem.readInt(u256, ref_res.output[0..32], .big));

    var jit_vm = try JitEvm.init(allocator, &jit_db, defaultBlock(), defaultTxCtx(1_000_000), 0, caller);
    defer jit_vm.deinit();

    const n_calls: u64 = 8;
    for (0..n_calls) |_| {
        var res = jit_vm.call(.{ .call = .{ .caller = caller, .to = contract, .value = 0, .input = &.{}, .gas = 500_000 } });
        defer res.deinit(allocator);
        try std.testing.expect(res.success);
        try std.testing.expectEqual(ref_res.gas_left, res.gas_left);
        try std.testing.expectEqualSlices(u8, ref_res.output, res.output);
    }

    try std.testing.expectEqual(n_calls, jit_vm.jit_bridge.stats.native_frames);
    try std.testing.expectEqual(@as(u64, 0), jit_vm.jit_bridge.stats.interpreted_frames);
    try std.testing.expectEqual(@as(u64, 0), jit_vm.jit_bridge.stats.compile_failures);
}

test "perf budget: DispatchCache strictly enforces entry and byte ceilings under churn" {
    const max_entries: usize = 8;
    const max_bytes: usize = 64 * 1024;
    const BoundedEvm = evm.Evm(.{
        .eips = .{ .hardfork = .OSAKA },
        .enable_cold_tier0 = false,
        .dispatch_cache_entries = max_entries,
        .dispatch_cache_bytes = max_bytes,
        .track_state_dump = false,
    });
    const allocator = std.testing.allocator;
    const caller = Address.fromU256(0x1000);

    var db = evm.Database.init(allocator);
    defer db.deinit();
    try db.set_account(caller.bytes, .{ .balance = 1_000_000_000, .nonce = 0, .code_hash = @splat(0), .storage_root = @splat(0) });

    const n_contracts: usize = 24;
    var addrs: [n_contracts]Address = undefined;
    for (0..n_contracts) |i| {
        addrs[i] = Address.fromU256(0x6000 + i);
        // Unique bytecode per contract: PUSH2 <i+1>, PUSH1 7, ADD, POP, STOP
        const id: u16 = @intCast(i + 1);
        const code = [_]u8{ 0x61, @truncate(id >> 8), @truncate(id), 0x60, 0x07, 0x01, 0x50, 0x00 };
        const hash = try db.set_code(&code);
        try db.set_account(addrs[i].bytes, .{ .balance = 0, .nonce = 1, .code_hash = hash, .storage_root = @splat(0) });
    }

    var vm = try BoundedEvm.init(allocator, &db, defaultBlock(), defaultTxCtx(1_000_000), 0, caller);
    defer vm.deinit();

    for (0..2) |_| {
        for (addrs) |addr| {
            var res = vm.call(.{ .call = .{ .caller = caller, .to = addr, .value = 0, .input = &.{}, .gas = 200_000 } });
            defer res.deinit(allocator);
            try std.testing.expect(res.success);
            try std.testing.expect(vm.dispatch_cache.entries.count() <= max_entries);
            try std.testing.expect(vm.dispatch_cache.bytes <= max_bytes);
        }
    }

    try std.testing.expect(vm.dispatch_cache.evictions > 0);
}

test "perf budget: Block-STM disjoint multi-sender block incurs zero re-executions and matches serial state root" {
    const Serial = evm.Evm(.{
        .eips = .{ .hardfork = .OSAKA },
        .track_state_dump = false,
    });
    const SpeculativeDb = evm.block.SpeculativeDb;
    const Worker = evm.Evm(.{
        .eips = .{ .hardfork = .OSAKA },
        .track_state_dump = false,
        .DatabaseType = SpeculativeDb,
    });
    const ParallelExecutor = evm.block.ParallelExecutor;

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const n_txs: usize = 16;
    const gas: u64 = 200_000;

    const Tx = struct { sender: Address, to: Address };
    var txs: [n_txs]Tx = undefined;
    for (0..n_txs) |i| {
        txs[i] = .{
            .sender = Address.fromU256(0x10_000 + i),
            .to = Address.fromU256(0x20_000 + i),
        };
    }

    const Context = struct {
        txs: []const Tx,

        pub fn initWorker(_: *@This(), alloc: std.mem.Allocator, db: *SpeculativeDb, _: usize) !Worker {
            return Worker.init(alloc, db, defaultBlock(), defaultTxCtx(gas), 0, voltaire.ZERO_ADDRESS);
        }

        pub fn execute(self: *@This(), vm: anytype, _: anytype, idx: u32) !ParallelExecutor.Receipt {
            const tx = self.txs[idx];
            vm.origin = tx.sender;
            var res = vm.call(.{ .call = .{
                .caller = tx.sender,
                .to = tx.to,
                .value = 0,
                .input = &.{},
                .gas = gas,
            } });
            defer res.deinit(vm.allocator);
            if (vm.host_failure) |err| return err;
            return .{ .success = res.success, .gas_used = gas - res.gas_left };
        }
    };

    const seedDb = struct {
        fn run(db: *evm.Database, items: []const Tx) !void {
            const hash = try db.set_code(&counter_code);
            for (items) |tx| {
                try db.set_account(tx.sender.bytes, .{ .balance = 1_000_000_000, .nonce = 0, .code_hash = @splat(0), .storage_root = @splat(0) });
                try db.set_account(tx.to.bytes, .{ .balance = 0, .nonce = 1, .code_hash = hash, .storage_root = @splat(0) });
            }
        }
    }.run;

    var ctx = Context{ .txs = &txs };

    // Serial oracle
    var serial_db = evm.Database.init(allocator);
    defer serial_db.deinit();
    try seedDb(&serial_db, &txs);
    var serial_vm = try Serial.init(allocator, &serial_db, defaultBlock(), defaultTxCtx(gas), 0, voltaire.ZERO_ADDRESS);
    defer serial_vm.deinit();
    var expected: [n_txs]ParallelExecutor.Receipt = undefined;
    for (0..n_txs) |i| {
        expected[i] = try ctx.execute(&serial_vm, &serial_db, @intCast(i));
        try std.testing.expect(expected[i].success);
    }
    const serial_root = try serial_db.get_state_root();

    // Parallel with 1, 2, 4 workers: strictly 0 re-executions and bit-exact state root.
    for ([_]usize{ 1, 2, 4 }) |workers| {
        var par_db = evm.Database.init(allocator);
        defer par_db.deinit();
        try seedDb(&par_db, &txs);

        var receipts: [n_txs]ParallelExecutor.Receipt = undefined;
        const stats = try ParallelExecutor.run(allocator, io, workers, &par_db, voltaire.ZERO_ADDRESS.bytes, &receipts, &ctx);
        try std.testing.expectEqual(@as(u64, 0), stats.reexecutions);
        try std.testing.expectEqual(@as(u64, n_txs), stats.executions);
        for (expected, receipts) |exp, got| {
            try std.testing.expectEqual(exp.success, got.success);
            try std.testing.expectEqual(exp.gas_used, got.gas_used);
        }
        const par_root = try par_db.get_state_root();
        try std.testing.expectEqualSlices(u8, &serial_root, &par_root);
    }
}
