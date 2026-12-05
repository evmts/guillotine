//! Memory Safety Audit & Exhaustive OOM Fuzz Targets
//!
//! Directly stress-tests every memory-safety boundary audited in `MEMORY.md` under
//! `std.testing.FailingAllocator` sweeps and `std.testing.allocator` leak detection:
//!
//! 1. `fuzzAllocatorOomAndReclamation`: `SlabPool` zero-len alloc/resize/overflow +
//!    `FailingAllocator` sweep + exact slab reclamation, `GrowingArenaAllocator` OOM,
//!    and `keccak_cache.deinitThread()` cross-thread lifecycle.
//! 2. `fuzzTrieHashBuilderOomNoDoubleFree`: exhaustive `FailingAllocator` sweeps across
//!    `HashBuilder.{insert,delete,iterator}`, `ProofNodes.to_node_list`, and
//!    `CompactBranchNode.to_branch_node` (regression for all 5 double-free/UAF fixes).
//! 3. `fuzzStorageStateRootAndJournalOom`: `state_root.trieRoot` with duplicate keys,
//!    `Database.simulate()` EIP-7702 `delegation_targets` boundedness, stale-checkpoint
//!    `AccessList.revert`/`SelfDestruct.revert`, and `Journal.get_snapshot_entries` OOM.
//! 4. `fuzzProviderPoolAndJsonRpcOom`: `ConnectionPool` pointer stability across
//!    `cleanup_idle` + OOM deadlock/leak sweep, `ProviderConfig.initWithOptions` OOM,
//!    `BoundedAllocatingWriter` strict ceiling, `computeBackoffMs` overflow bounds,
//!    and `json_rpc` malformed/non-object/NaN/overflow parsing.
//! 5. `fuzzBaseNativeAndBytecodeTracerOom`: Base native `Context` disjoint `inline_out` /
//!    `dyn_out` / `scratch` buffers across >64 KiB payloads + OOM sweep,
//!    `BytecodeStats.analyze` & `dispatch_pretty_print.getDebugInfo` OOM sweeps, and
//!    `CallTracer` nested `skipped_depth` OOM synchronization.
//! 6. `fuzzJitAndBlockStmMemoryGuards`: `jit.analysis.analyze` oversized bytecode rejection,
//!    `MVMemory.reset` overflow rejection & post-OOM shard arena reset, and
//!    `FrameTxState.readFrameParam` out-of-bounds guard.

const std = @import("std");
const evm = @import("evm");
const Provider = @import("provider");
const primitives = @import("voltaire");
const fuzz_alloc = @import("fuzz_alloc.zig");

const Tier2JitVm = evm.Evm(.{ .enable_jit = true, .jit_hot_threshold = 0, .eips = .{ .hardfork = .OSAKA } });
const jit = Tier2JitVm.JitBridge.jit;

const Address = primitives.Address.Address;
const SlabPool = evm.slab_pool.SlabPool;
const GrowingArenaAllocator = evm.GrowingArenaAllocator;
const keccak_cache = evm.keccak_cache;
const HashBuilder = evm.trie.HashBuilder;
const ProofNodes = evm.trie.ProofNodes;
const CompactBranchNode = evm.trie.CompactBranchNode;
const Database = evm.Database;
const Account = evm.Account;
const AccessList = evm.AccessList;
const SelfDestruct = evm.SelfDestruct;
const state_root = evm.state_root;
const CallTracer = evm.CallTracer;
const BaseNative = evm.layer2.base.native;
const MVMemory = evm.block.MVMemory;
const FrameTxState = evm.frame_tx_state.FrameTxState;
const TxFrame = evm.frame_tx_state.TxFrame;

// ============================================================================
// 1. Allocator OOM, Zero-Length, Overflow & Thread-Local Cache Reclamation
// ============================================================================

pub fn fuzzAllocatorOomAndReclamation(_: void, input: []const u8) anyerror!void {
    if (input.len < 4) return;
    const base_alloc = fuzz_alloc.get();

    // 1a. SlabPool zero-len alloc, resize-to-zero rejection, overflow rejection, OOM sweep.
    {
        var fail_idx: usize = 0;
        while (fail_idx < 12) : (fail_idx += 1) {
            var fa = std.testing.FailingAllocator.init(base_alloc, .{ .fail_index = fail_idx });
            var pool = SlabPool.init(fa.allocator());
            defer pool.deinit();
            const a = pool.allocator();

            // Overflow sizes must return null cleanly without panicking or allocating.
            try std.testing.expectEqual(@as(?[*]u8, null), a.rawAlloc(std.math.maxInt(usize), .@"8", @returnAddress()));
            try std.testing.expectEqual(@as(?[*]u8, null), a.rawAlloc(std.math.maxInt(usize) - 7, .@"64", @returnAddress()));

            // Zero-length allocation must succeed without bumping slab refcount.
            const zero_p = a.rawAlloc(0, .@"16", @returnAddress()) orelse return error.ZeroAllocFailed;
            try std.testing.expectEqual(@as(usize, 0), @intFromPtr(zero_p) % 16);
            a.rawFree(zero_p[0..0], .@"16", @returnAddress());

            const sz1: usize = (@as(usize, input[0]) + 1) * 16;
            const sz2: usize = (@as(usize, input[1]) + 1) * 128;
            const p1 = a.rawAlloc(sz1, .@"8", @returnAddress());
            const p2 = a.rawAlloc(sz2, .@"32", @returnAddress());
            if (p1) |ptr| {
                // Non-zero -> 0 resize must be rejected so live refcount cannot leak.
                try std.testing.expect(!a.rawResize(ptr[0..sz1], .@"8", 0, @returnAddress()));
                a.rawFree(ptr[0..sz1], .@"8", @returnAddress());
            }
            if (p2) |ptr| {
                a.rawFree(ptr[0..sz2], .@"32", @returnAddress());
            }
            try std.testing.expectEqual(pool.slabs, pool.current);
            if (pool.current) |cur| {
                try std.testing.expectEqual(@as(usize, 0), cur.live);
                try std.testing.expect(cur.next == null);
            }
            if (!fa.has_induced_failure) break;
        }
    }

    // 1b. GrowingArenaAllocator OOM sweep across init, alloc, and trimToInitialCapacity.
    {
        var fail_idx: usize = 0;
        while (fail_idx < 10) : (fail_idx += 1) {
            var fa = std.testing.FailingAllocator.init(base_alloc, .{ .fail_index = fail_idx });
            var arena = GrowingArenaAllocator.initLazyWithMaxCapacity(fa.allocator(), 128, 512) catch |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                continue;
            };
            defer arena.deinit();
            const a = arena.allocator();
            const n1: usize = (@as(usize, input[2]) + 1) * 8;
            if (a.alloc(u8, n1)) |s| {
                @memset(s, input[2]);
            } else |_| {}
            if (a.alloc(u8, 1024)) |big| {
                @memset(big, input[3]);
            } else |_| {}
            arena.resetRetainCapacity();
            try std.testing.expectEqual(@as(usize, 0), arena.used);
            if (!fa.has_induced_failure) break;
        }
    }

    // 1c. keccak_cache thread-local deinitThread() lifecycle.
    {
        const slice = input[0..@min(input.len, 88)];
        const h1 = keccak_cache.keccak256Word(slice);
        keccak_cache.deinitThread();
        const h2 = keccak_cache.keccak256Word(slice);
        try std.testing.expectEqual(h1, h2);
        keccak_cache.deinitThread();
    }
}

// ============================================================================
// 2. Merkle Patricia Trie HashBuilder / ProofNodes / CompactBranch OOM Fuzzing
// ============================================================================

pub fn fuzzTrieHashBuilderOomNoDoubleFree(_: void, input: []const u8) anyerror!void {
    if (input.len < 6) return;
    const base_alloc = fuzz_alloc.get();

    // Build 4..6 keys with shared prefixes to force leaf split, extension split,
    // branch collapse, and unwind_delete_extension/branch paths.
    const key_count: usize = 4 + (input[0] % 3);
    var keys: [6][4]u8 = undefined;
    var vals: [6][8]u8 = undefined;
    const prefix0 = input[1] & 0xf0;
    for (0..key_count) |k| {
        keys[k] = .{
            prefix0 | (input[(k + 2) % input.len] & 0x0f),
            if (k < 2) input[2] else input[(k + 3) % input.len],
            input[(k * 2 + 1) % input.len],
            @truncate(k),
        };
        for (0..8) |j| vals[k][j] = input[(k + j) % input.len] ^ @as(u8, @truncate(k * 17 + j));
    }

    // 2a. Exhaustive OOM sweep over insert + delete + iterator.
    var fail_idx: usize = 0;
    while (fail_idx < 48) : (fail_idx += 1) {
        var fa = std.testing.FailingAllocator.init(base_alloc, .{ .fail_index = fail_idx });
        var hb = HashBuilder.init(fa.allocator());
        defer hb.deinit();

        var inserted: usize = 0;
        for (0..key_count) |k| {
            const vlen: usize = (input[k % input.len] % 8) + 1;
            hb.insert(&keys[k], vals[k][0..vlen]) catch |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                break;
            };
            inserted += 1;
        }

        if (inserted > 0) {
            if (hb.iterator(fa.allocator())) |iter_val| {
                var iter = iter_val;
                defer iter.deinit();
                while (iter.next() catch null) |kv| {
                    fa.allocator().free(kv.key);
                    fa.allocator().free(kv.value);
                }
            } else |_| {}

            // Delete half the keys in reverse to trigger collapse_branch & unwind_delete_*.
            for (0..inserted) |k| {
                if ((k & 1) == 0) {
                    hb.delete(&keys[inserted - 1 - k]) catch |err| {
                        try std.testing.expectEqual(error.OutOfMemory, err);
                        break;
                    };
                }
            }
        }
        if (!fa.has_induced_failure) break;
    }

    // 2b. ProofNodes.to_node_list and CompactBranchNode.to_branch_node OOM sweeps.
    {
        var pn = ProofNodes.init(base_alloc);
        defer pn.deinit();
        var hash_a: [32]u8 = @splat(input[0]);
        var hash_b: [32]u8 = @splat(input[1] ^ 0xff);
        try pn.add_node(hash_a, input[0..@min(input.len, 16)]);
        try pn.add_node(hash_b, input[1..@min(input.len, 16)]);
        _ = &hash_a;
        _ = &hash_b;

        var fail_pn: usize = 0;
        while (fail_pn < 8) : (fail_pn += 1) {
            var fa = std.testing.FailingAllocator.init(base_alloc, .{ .fail_index = fail_pn });
            if (pn.to_node_list(fa.allocator())) |list| {
                for (list) |item| fa.allocator().free(item);
                fa.allocator().free(list);
            } else |_| {}
            if (!fa.has_induced_failure) break;
        }

        var compact = CompactBranchNode.init(base_alloc);
        defer compact.deinit();
        try compact.add_child(@truncate(input[2] & 0x0f), .{ .Raw = try base_alloc.dupe(u8, input[0..@min(input.len, 8)]) }, false, false);
        try compact.add_child(@truncate((input[2] +% 1) & 0x0f), .{ .Hash = @splat(input[3]) }, false, true);
        compact.value = .{ .Raw = try base_alloc.dupe(u8, input[0..@min(input.len, 6)]) };

        var fail_cb: usize = 0;
        while (fail_cb < 10) : (fail_cb += 1) {
            var fa = std.testing.FailingAllocator.init(base_alloc, .{ .fail_index = fail_cb });
            if (compact.to_branch_node(fa.allocator())) |branch_val| {
                var branch = branch_val;
                branch.deinit(fa.allocator());
            } else |_| {}
            if (!fa.has_induced_failure) break;
        }
    }
}

// ============================================================================
// 3. Storage State Root Duplicates, EIP-7702 Overlay Bound & Journal OOM
// ============================================================================

pub fn fuzzStorageStateRootAndJournalOom(_: void, input: []const u8) anyerror!void {
    if (input.len < 6) return;
    const base_alloc = fuzz_alloc.get();

    // 3a. state_root.trieRoot with intentional duplicate 32-byte keys (must never OOB key[32]).
    {
        const dup_key = state_root.keccak(input[0..@min(input.len, 8)]);
        const alt_key = state_root.keccak(input[1..@min(input.len, 9)]);
        var entries = [_]state_root.TrieEntry{
            .{ .key = dup_key, .value = input[0..@min(input.len, 6)] },
            .{ .key = dup_key, .value = input[1..@min(input.len, 6)] },
            .{ .key = alt_key, .value = input[2..@min(input.len, 6)] },
            .{ .key = dup_key, .value = input[0..@min(input.len, 4)] },
        };
        var fail_idx: usize = 0;
        while (fail_idx < 16) : (fail_idx += 1) {
            var fa = std.testing.FailingAllocator.init(base_alloc, .{ .fail_index = fail_idx });
            var arena = std.heap.ArenaAllocator.init(fa.allocator());
            defer arena.deinit();
            _ = state_root.trieRoot(arena.allocator(), &entries) catch |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                continue;
            };
            if (!fa.has_induced_failure) break;
        }
    }

    // 3b. Database ephemeral simulate() view with EIP-7702 delegations must not grow delegation_targets.
    {
        var db = Database.init(base_alloc);
        defer db.deinit();
        const baseline = db.delegation_targets.count();

        for (0..4) |round| {
            try db.begin_ephemeral_view();
            var target: [20]u8 = @splat(0);
            target[19] = input[round % input.len] ^ @as(u8, @truncate(round + 1));
            var del_code: [23]u8 = undefined;
            del_code[0] = 0xef;
            del_code[1] = 0x01;
            del_code[2] = 0x00;
            @memcpy(del_code[3..23], &target);
            const code_hash = try db.set_code(&del_code);
            var acc_addr: [20]u8 = @splat(0);
            acc_addr[18] = @truncate(round + 1);
            acc_addr[19] = input[(round + 1) % input.len];
            try db.set_account(acc_addr, Account{
                .balance = 1,
                .nonce = 1,
                .code_hash = code_hash,
                .storage_root = @splat(0),
            });
            try std.testing.expectEqual(baseline, db.delegation_targets.count());
            db.discard_ephemeral_view();
        }
        try std.testing.expectEqual(baseline, db.delegation_targets.count());
    }

    // 3c. AccessList & SelfDestruct stale-checkpoint revert safety (must not underflow/OOB).
    {
        var al = AccessList.init(base_alloc);
        defer al.deinit();
        const addr = Address{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{input[0] | 1} };
        _ = try al.access_address(addr);
        _ = try al.access_storage_slot(addr, input[1]);
        al.revert(.{
            .addresses = std.math.maxInt(usize),
            .storage_slots = std.math.maxInt(usize),
        });
        try std.testing.expect(al.is_address_warm(addr));

        var sd = SelfDestruct.init(base_alloc);
        defer sd.deinit();
        try sd.mark_for_destruction(addr, addr);
        sd.revert(.{
            .count = std.math.maxInt(usize),
            .replaced = std.math.maxInt(usize),
        });
        try std.testing.expect(sd.is_marked_for_destruction(addr));
    }

    // 3d. Journal.get_snapshot_entries OOM sweep.
    {
        const JournalType = evm.MainnetEvm.Journal;
        var j = try JournalType.init(base_alloc);
        defer j.deinit();
        const snap = try j.create_snapshot();
        const addr = Address{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{input[2] | 1} };
        try j.record_storage_change(snap, addr, input[3], 0);
        try j.record_balance_change(snap, addr, 100);
        try j.record_nonce_change(snap, addr, 1);

        var fail_idx: usize = 0;
        while (fail_idx < 8) : (fail_idx += 1) {
            var fa = std.testing.FailingAllocator.init(base_alloc, .{ .fail_index = fail_idx });
            if (j.get_snapshot_entries(snap, fa.allocator())) |entries| {
                fa.allocator().free(entries);
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
            }
            if (!fa.has_induced_failure) break;
        }
    }
}

// ============================================================================
// 4. Provider ConnectionPool, ProviderConfig, BoundedWriter & JSON-RPC OOM
// ============================================================================

pub fn fuzzProviderPoolAndJsonRpcOom(_: void, input: []const u8) anyerror!void {
    if (input.len < 4) return;
    const base_alloc = fuzz_alloc.get();

    // 4a. ConnectionPool pointer stability across cleanup_idle + OOM deadlock/leak sweep.
    {
        var pool = Provider.ConnectionPool.init(base_alloc, .{
            .max_connections = 4,
            .idle_timeout_ms = 0,
            .acquire_timeout_ms = 5,
        });
        defer pool.deinit();
        const c1 = try pool.acquire();
        const c2 = try pool.acquire();
        pool.release(c1);
        try pool.cleanup_idle();
        // c2 must still point to a valid live PooledConnection after c1 was removed.
        pool.release(c2);

        var fail_idx: usize = 0;
        while (fail_idx < 6) : (fail_idx += 1) {
            var fa = std.testing.FailingAllocator.init(base_alloc, .{ .fail_index = fail_idx });
            var fail_pool = Provider.ConnectionPool.init(fa.allocator(), .{
                .max_connections = 2,
                .idle_timeout_ms = 1000,
                .acquire_timeout_ms = 1,
            });
            defer fail_pool.deinit();
            if (fail_pool.acquire()) |client| {
                fail_pool.release(client);
            } else |_| {}
            if (!fa.has_induced_failure) break;
        }
    }

    // 4b. ProviderConfig.initWithOptions OOM sweep (partial custom_headers cleanup).
    {
        const headers = [_]Provider.CustomHeader{
            .{ .name = "X-Audit-One", .value = "alpha" },
            .{ .name = "X-Audit-Two", .value = "beta" },
        };
        var fail_idx: usize = 0;
        while (fail_idx < 12) : (fail_idx += 1) {
            var fa = std.testing.FailingAllocator.init(base_alloc, .{ .fail_index = fail_idx });
            if (Provider.ProviderConfig.initWithOptions(
                fa.allocator(),
                "https://rpc.example.invalid",
                null,
                null,
                null,
                null,
                null,
                null,
                null,
                null,
                null,
                "Guillotine-Audit/1.0",
                &headers,
            )) |cfg_val| {
                var cfg = cfg_val;
                cfg.deinit(fa.allocator());
            } else |_| {}
            if (!fa.has_induced_failure) break;
        }
    }

    // 4c. BoundedAllocatingWriter ceiling & computeBackoffMs overflow safety.
    {
        const max_bytes: usize = (input[0] % 64) + 1;
        var bw = Provider.transport.BoundedAllocatingWriter.init(base_alloc, max_bytes);
        defer bw.deinit();
        _ = bw.writer.writeAll(input) catch {};
        try std.testing.expect(bw.written().len <= max_bytes);
        if (input.len > max_bytes) {
            try std.testing.expect(bw.exceeded);
        }

        const base_delay: u32 = if ((input[0] & 1) == 0) std.math.maxInt(u32) else @as(u32, input[1]) * 1000;
        const delay = Provider.transport.computeBackoffMs(base_delay, input[2]);
        try std.testing.expect(delay >= base_delay);
        if (input[2] <= 1) {
            try std.testing.expectEqual(@as(u64, base_delay), delay);
        }
    }

    // 4d. json_rpc request/response parser on arbitrary bytes + OOM.
    {
        if (Provider.transport.json_rpc.JsonRpcRequest.from_json(base_alloc, input)) |req| {
            req.deinit(base_alloc);
        } else |_| {}
        if (Provider.transport.json_rpc.JsonRpcResponse.from_json(base_alloc, input)) |resp| {
            resp.deinit(base_alloc);
        } else |_| {}
    }
}

// ============================================================================
// 5. Base Native Disjoint Buffers, BytecodeStats, PrettyPrint & CallTracer OOM
// ============================================================================

fn noopSload(_: *anyopaque, _: [20]u8, _: u256) anyerror!BaseNative.context.SlotRead {
    return .{ .value = 0, .original = 0, .is_cold = false };
}
fn noopSstore(_: *anyopaque, _: [20]u8, _: u256, _: u256) anyerror!void {}
fn noopTload(_: *anyopaque, _: [20]u8, _: u256) anyerror!u256 {
    return 0;
}
fn noopTstore(_: *anyopaque, _: [20]u8, _: u256, _: u256) anyerror!void {}
fn noopHasCode(_: *anyopaque, _: [20]u8) anyerror!BaseNative.context.AccountRead {
    return .{ .has_code = false, .is_cold = false };
}
fn noopInstallMarker(_: *anyopaque, _: [20]u8, _: []const u8) anyerror!bool {
    return true;
}
fn noopEmitLog(_: *anyopaque, _: [20]u8, _: []const u256, _: []const u8) anyerror!void {}
fn noopSnap(_: *anyopaque) anyerror!BaseNative.context.Snapshot {
    return .{ .journal_id = 0, .db_depth = 0, .logs_len = 0, .refund = 0 };
}
fn noopRevert(_: *anyopaque, _: BaseNative.context.Snapshot) anyerror!void {}

pub fn fuzzBaseNativeAndBytecodeTracerOom(_: void, input: []const u8) anyerror!void {
    if (input.len < 4) return;
    const base_alloc = fuzz_alloc.get();

    // 5a. Base native Context disjoint inline_out / dyn_out / scratch across >64 KiB + OOM.
    {
        var dummy: u8 = 0;
        const host = BaseNative.context.StatefulHost{
            .context = &dummy,
            .sload = noopSload,
            .sstore = noopSstore,
            .tload = noopTload,
            .tstore = noopTstore,
            .account_has_code = noopHasCode,
            .install_marker = noopInstallMarker,
            .emit_log = noopEmitLog,
            .create_snapshot = noopSnap,
            .revert_snapshot = noopRevert,
        };
        const out_len: usize = switch (input[0] % 4) {
            0 => 32,
            1 => 256,
            2 => 2048,
            else => 70_000, // exceeds old 64 KiB fixed limit
        };
        const scratch_len: usize = (@as(usize, input[1]) + 1) * 32;

        var fail_idx: usize = 0;
        while (fail_idx < 6) : (fail_idx += 1) {
            var fa = std.testing.FailingAllocator.init(base_alloc, .{ .fail_index = fail_idx });
            var ctx = BaseNative.context.Context{
                .host = host,
                .spec = .DENIM,
                .address = @splat(0),
                .caller = @splat(0),
                .origin = @splat(0),
                .value = 0,
                .is_static = false,
                .gas_limit = 10_000_000,
                .chain_id = 8453,
                .timestamp = 1_700_000_000,
                .allocator = fa.allocator(),
            };
            defer ctx.deinit();

            if (ctx.ensureScratch(scratch_len)) |sc| {
                @memset(sc, 0xaa);
                if (ctx.ensureOut(out_len)) |out| {
                    @memset(out, 0x55);
                    // Scratch and out must be strictly disjoint in memory.
                    try std.testing.expectEqual(@as(u8, 0xaa), sc[0]);
                    try std.testing.expectEqual(@as(u8, 0xaa), sc[sc.len - 1]);
                    try std.testing.expectEqual(@as(u8, 0x55), out[0]);
                    try std.testing.expectEqual(@as(u8, 0x55), out[out.len - 1]);
                } else |_| {}
            } else |_| {}
            if (!fa.has_induced_failure) break;
        }
    }

    // 5b. BytecodeStats.analyze & dispatch_pretty_print.getDebugInfo OOM sweeps.
    {
        const code = input[0..@min(input.len, 96)];
        var fail_idx: usize = 0;
        while (fail_idx < 16) : (fail_idx += 1) {
            var fa = std.testing.FailingAllocator.init(base_alloc, .{ .fail_index = fail_idx });
            if (evm.BytecodeStats.analyze(fa.allocator(), code)) |stats_val| {
                var stats = stats_val;
                stats.deinit(fa.allocator());
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
            }
            if (!fa.has_induced_failure) break;
        }

        const FusedFrame = evm.MainnetEvm.Frame;
        const FusedBc = evm.Bytecode(.{
            .max_bytecode_size = FusedFrame.config.max_bytecode_size,
            .max_initcode_size = FusedFrame.config.max_initcode_size,
            .fusions_enabled = true,
            .hardfork = FusedFrame.config.hardfork,
        });
        var bc = try FusedBc.init(base_alloc, code);
        defer bc.deinit();
        var sched = try FusedFrame.Dispatch.DispatchSchedule.init(base_alloc, &bc, &FusedFrame.opcode_handlers, null);
        defer sched.deinit();

        var fail_pp: usize = 0;
        while (fail_pp < 12) : (fail_pp += 1) {
            var fa = std.testing.FailingAllocator.init(base_alloc, .{ .fail_index = fail_pp });
            if (evm.dispatch_pretty_print.getDebugInfo(fa.allocator(), sched.items, &bc, FusedFrame, FusedFrame.Dispatch.Item)) |info_val| {
                var info = info_val;
                info.deinit();
            } else |_| {}
            if (!fa.has_induced_failure) break;
        }
    }

    // 5c. CallTracer nested OOM skipped_depth balance sweep.
    {
        const MockResult = struct {
            success: bool,
            gas_left: u64,
            output: []const u8,
            created_address: ?Address = null,
        };
        const params = evm.CallParams{ .call = .{
            .caller = .{ .bytes = @splat(0x11) },
            .to = .{ .bytes = @splat(0x22) },
            .value = 0,
            .input = input[0..@min(input.len, 16)],
            .gas = 100_000,
        } };
        const res = MockResult{
            .success = true,
            .gas_left = 50_000,
            .output = input[0..@min(input.len, 8)],
        };

        var fail_idx: usize = 0;
        while (fail_idx < 16) : (fail_idx += 1) {
            var fa = std.testing.FailingAllocator.init(base_alloc, .{ .fail_index = fail_idx });
            var ct = CallTracer.init(fa.allocator());
            defer ct.deinit();
            ct.onCallEnter(0, params);
            ct.onCallEnter(1, params);
            ct.onCallEnter(2, params);
            ct.onCallExit(2, params, res);
            ct.onCallExit(1, params, res);
            ct.onCallExit(0, params, res);
            try std.testing.expectEqual(@as(usize, 0), ct.skipped_depth);
            try std.testing.expectEqual(@as(usize, 0), ct.active_stack.items.len);
            if (!fa.has_induced_failure) break;
        }
    }
}

// ============================================================================
// 6. JIT Analysis Bound, MVMemory Checked Reset & FrameTxState OOB Guard
// ============================================================================

pub fn fuzzJitAndBlockStmMemoryGuards(_: void, input: []const u8) anyerror!void {
    if (input.len < 4) return;
    const base_alloc = fuzz_alloc.get();

    // 6a. jit.analysis.analyze must reject code.len > max_code_size cleanly without OOB.
    {
        const huge_len: usize = jit.analysis.max_code_size + 1 + @as(usize, input[0] % 32);
        const huge_code = try base_alloc.alloc(u8, huge_len);
        defer base_alloc.free(huge_code);
        @memset(huge_code, 0x00);
        const kinds = jit.analysis.kindTable(.{});
        var info: jit.analysis.Analysis = undefined;
        try std.testing.expect(!try jit.analysis.analyze(base_alloc, huge_code, &kinds, &info));
    }

    // 6b. MVMemory.reset overflow rejection + post-OOM shard arena reset.
    {
        var mv = MVMemory.init(base_alloc);
        defer mv.deinit();
        try std.testing.expectError(error.OutOfMemory, mv.reset(std.math.maxInt(usize)));
        try std.testing.expectError(error.OutOfMemory, mv.reset(std.math.maxInt(usize) - 10));
        const rows: usize = (@as(usize, input[1]) % 64) + 1;
        try mv.reset(rows);
        try mv.reset(rows + 64);
    }

    // 6c. FrameTxState.readFrameParam OOB frame_idx guard (>64 frames vs [64]u8 frame_statuses).
    {
        const frames: [66]TxFrame = @splat(.{
            .mode = .verify,
            .target = .{ .bytes = @splat(0x11) },
            .gas_limit = 100_000,
            .data = input,
        });
        const ftx = FrameTxState{
            .sender = .{ .bytes = @splat(0x22) },
            .frames = &frames,
            .current_frame_index = 0,
        };
        // field 3 = status; frame_idx >= 64 exceeds fixed [64]u8 frame_statuses and must return 0 safely.
        try std.testing.expectEqual(@as(u256, 0), ftx.readFrameParam(64, 3));
        try std.testing.expectEqual(@as(u256, 0), ftx.readFrameParam(65, 3));
        try std.testing.expectEqual(@as(u256, 0), ftx.readFrameParam(66 + @as(usize, input[2]), input[3] % 6));
    }
}

// ============================================================================
// Fuzz Test Registrations & Seed Corpora
// ============================================================================

test "fuzz audit allocators OOM, zero-len, overflow and reclamation" {
    const corpus: []const []const u8 = &.{
        &.{ 0, 0, 0, 0 },
        &.{ 15, 31, 64, 128, 0xde, 0xad, 0xbe, 0xef },
        &.{ 255, 255, 255, 255, 1, 2, 3, 4 },
    };
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzAllocatorOomAndReclamation), .{ .corpus = corpus });
}

test "fuzz audit HashBuilder, ProofNodes and CompactBranch OOM (no double-free)" {
    const corpus: []const []const u8 = &.{
        &.{ 0, 0x10, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66 },
        &.{ 2, 0xa0, 0xa1, 0xa2, 0xa3, 0xa4, 0xa5, 0xa6 },
        &.{ 1, 0x00, 0x00, 0x00, 0x00, 0x01, 0x02, 0x03 },
    };
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzTrieHashBuilderOomNoDoubleFree), .{ .corpus = corpus });
}

test "fuzz audit stateRoot duplicates, EIP-7702 overlay bound and Journal OOM" {
    const corpus: []const []const u8 = &.{
        &.{ 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09 },
        &.{ 0xff, 0x00, 0xaa, 0x55, 0x11, 0x22, 0x33, 0x44, 0x55 },
    };
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzStorageStateRootAndJournalOom), .{ .corpus = corpus });
}

test "fuzz audit Provider ConnectionPool, Config, BoundedWriter and JsonRpc OOM" {
    const corpus: []const []const u8 = &.{
        "{\"jsonrpc\":\"2.0\",\"method\":\"eth_call\",\"params\":[],\"id\":1}",
        "{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32000,\"message\":\"boom\"},\"id\":1.5}",
        "[1,2,3,4,5,6,7,8]",
        "{\"jsonrpc\":\"2.0\",\"result\":\"0x1\",\"id\":-1}",
    };
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzProviderPoolAndJsonRpcOom), .{ .corpus = corpus });
}

test "fuzz audit Base native disjoint buffers, BytecodeStats, PrettyPrint and CallTracer OOM" {
    const corpus: []const []const u8 = &.{
        &.{ 0, 1, 0x60, 0x01, 0x60, 0x02, 0x01, 0x5b, 0x00 },
        &.{ 3, 8, 0x60, 0x01, 0x15, 0x61, 0x00, 0x09, 0x57, 0x5b, 0x00 },
    };
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzBaseNativeAndBytecodeTracerOom), .{ .corpus = corpus });
}

test "fuzz audit JIT analysis bound, MVMemory reset overflow and FrameTxState OOB" {
    const corpus: []const []const u8 = &.{
        &.{ 0, 1, 0, 4 },
        &.{ 15, 63, 7, 2 },
    };
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzJitAndBlockStmMemoryGuards), .{ .corpus = corpus });
}
