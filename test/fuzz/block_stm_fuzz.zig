//! Block-STM parallel execution & multi-version memory fuzz targets.
//!
//! 1. `fuzzMvMemoryWriteSetModel`: stateful differential model checker for
//!    `MVMemory` and `WriteSet` (writes, reverts, storage wipes, estimates,
//!    multi-incarnation publishes, and visibility across tx indices).
//! 2. `fuzzBlockStmParallelVsSerial`: executes randomly constructed multi-tx
//!    blocks with conflicting storage writes, transfers, reverts, and coinbase
//!    reads under 1, 2, and 4 parallel workers and asserts exact parity with
//!    serial EVM execution (receipts, gas used, balances, and storage).

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const fuzz_alloc = @import("fuzz_alloc.zig");

const Address = primitives.Address.Address;
const Authorization = primitives.Authorization.Authorization;
const Database = evm.Database;
const Account = evm.Account;
const Eips = evm.Eips;
const mv = evm.block.mv_memory;
const MVMemory = evm.block.MVMemory;
const SpeculativeDb = evm.block.SpeculativeDb;
const ParallelExecutor = evm.block.ParallelExecutor;
const WorkerPool = evm.block.WorkerPool;
const AuthorizationProcessor = evm.AuthorizationProcessor;
const crypto = @import("crypto").Crypto;

const SerialEvm = evm.Evm(.{ .eips = .{ .hardfork = .OSAKA }, .track_state_dump = false });
const WorkerEvm = evm.Evm(.{ .eips = .{ .hardfork = .OSAKA }, .track_state_dump = false, .DatabaseType = SpeculativeDb });

fn makeAddr(idx: u8) [20]u8 {
    var a: [20]u8 = @splat(0);
    a[0] = 0xbb;
    a[19] = idx + 1;
    return a;
}

/// Fuzz MVMemory + WriteSet visibility, re-publication, and estimate marking
/// across up to 6 transaction indices and 4 storage slots.
pub fn fuzzMvMemoryWriteSetModel(_: void, input: []const u8) !void {
    if (input.len < 4) return;
    const allocator = fuzz_alloc.get();
    const num_txs = 6;
    const num_slots = 4;

    var mem = MVMemory.init(allocator);
    defer mem.deinit();
    try mem.reset(num_txs);

    const ModelEntry = union(enum) {
        none,
        estimate: u32,
        value: struct { inc: u32, val: u256 },
    };
    var published = @as([num_txs][num_slots]ModelEntry, @splat(@as([num_slots]ModelEntry, @splat(.none))));
    var inc = @as([num_txs]u32, @splat(0));

    var ws: mv.WriteSet = .{};
    defer ws.deinit(allocator);
    var affected: [1]u64 = .{0};
    const addr = makeAddr(0);

    var i: usize = 0;
    while (i + 4 <= input.len) : (i += 4) {
        const op = input[i] % 4;
        const tx: u32 = input[i + 1] % num_txs;
        const slot: u8 = input[i + 2] % num_slots;
        const val: u256 = @as(u256, input[i + 3]) + 1;
        const key: mv.Key = .{ .storage = .{ .addr = addr, .slot = slot } };
        const hash = mv.hashKey(key);

        switch (op) {
            0, 1 => { // write (possibly with revert) and publish new incarnation
                ws.clear();
                try ws.write(allocator, key, hash, .{ .storage = val });
                const mark = ws.writes.items.len;
                if (input[i] & 0x10 != 0) {
                    const other: mv.Key = .{ .storage = .{ .addr = addr, .slot = (slot + 1) % num_slots } };
                    try ws.write(allocator, other, mv.hashKey(other), .{ .storage = 999 });
                    ws.revert(mark);
                }
                const cur_inc = inc[tx];
                inc[tx] += 1;
                affected[0] = 0;
                try ws.publish(&mem, .{ .tx_idx = tx, .incarnation = cur_inc }, &affected);
                published[tx][slot] = .{ .value = .{ .inc = cur_inc, .val = val } };
            },
            2 => { // mark an already published value as an estimate
                if (published[tx][slot] == .value) {
                    const cur_inc = published[tx][slot].value.inc;
                    mem.estimate(key, .{ .tx_idx = tx, .incarnation = cur_inc });
                    published[tx][slot] = .{ .estimate = cur_inc };
                }
            },
            else => { // readHashed from tx and verify against serial lower-tx oracle
                const got = mem.readHashed(key, hash, tx);
                var expected_tx: ?u32 = null;
                var t: u32 = tx;
                while (t > 0) {
                    t -= 1;
                    if (published[t][slot] != .none) {
                        expected_tx = t;
                        break;
                    }
                }
                if (expected_tx) |etx| {
                    switch (published[etx][slot]) {
                        .none => unreachable,
                        .estimate => |einc| {
                            try std.testing.expect(got == .estimate);
                            try std.testing.expectEqual(etx, got.estimate.tx_idx);
                            try std.testing.expectEqual(einc, got.estimate.incarnation);
                        },
                        .value => |v| {
                            try std.testing.expect(got == .value);
                            try std.testing.expectEqual(etx, got.value.version.tx_idx);
                            try std.testing.expectEqual(v.inc, got.value.version.incarnation);
                            try std.testing.expectEqual(v.val, got.value.value.storage);
                        },
                    }
                } else {
                    try std.testing.expect(got == .base);
                }
            },
        }
    }
}

/// Fuzz parallel Block-STM EVM execution (1, 2, 4 workers) vs serial EVM execution
/// over randomly constructed blocks with conflicting storage, value transfers,
/// reverting branches, and coinbase reads.
pub fn fuzzBlockStmParallelVsSerial(_: void, input: []const u8) !void {
    if (input.len < 8) return;
    const allocator = fuzz_alloc.get();

    const TxSpec = struct {
        sender_idx: u8,
        target_idx: u8,
        value: u256,
        arg0: u8,
        arg1: u8,
    };

    const max_txs = 10;
    const tx_count = @min(max_txs, @max(@as(usize, 2), input.len / 4));
    var txs_buf: [max_txs]TxSpec = undefined;
    for (0..tx_count) |idx| {
        const off = idx * 4;
        txs_buf[idx] = .{
            .sender_idx = input[off] % 4,
            .target_idx = input[off + 1] % 6,
            .value = @as(u256, input[off + 2] & 0x3f) * 10,
            .arg0 = input[off + 2],
            .arg1 = input[off + 3],
        };
    }
    const txs = txs_buf[0..tx_count];

    const coinbase = Address{ .bytes = @splat(0xc0) };
    const senders = [_]Address{
        .{ .bytes = makeAddr(0) },
        .{ .bytes = makeAddr(1) },
        .{ .bytes = makeAddr(2) },
        .{ .bytes = makeAddr(3) },
    };
    const contract_rw = Address{ .bytes = makeAddr(10) };
    const contract_revert = Address{ .bytes = makeAddr(11) };

    // Contract RW: slot = calldata[0] & 3; old = SLOAD(slot); SSTORE(slot, old + calldata[1] + 1); STOP
    // 0: PUSH0 CALLDATALOAD PUSH1 248 SHR PUSH1 3 AND (slot)
    //    DUP1 SLOAD PUSH1 1 CALLDATALOAD PUSH1 248 SHR ADD PUSH1 1 ADD SWAP1 SSTORE STOP
    const rw_code = [_]u8{
        0x5f, 0x35, 0x60, 0xf8, 0x1c, 0x60, 0x03, 0x16,
        0x80, 0x54, 0x60, 0x01, 0x35, 0x60, 0xf8, 0x1c,
        0x01, 0x60, 0x01, 0x01, 0x90, 0x55, 0x00,
    };
    // Contract Revert: writes calldata[1] to slot 0, then if (calldata[0] & 1) == 1 REVERT else STOP.
    const rev_code = [_]u8{
        0x60, 0x01, 0x35, 0x60, 0xf8, 0x1c, 0x5f, 0x55,
        0x5f, 0x35, 0x60, 0xf8, 0x1c, 0x60, 0x01, 0x16,
        0x60, 0x15, 0x57, 0x00, 0x5b, 0x5f, 0x5f, 0xfd,
    };

    const gas_limit: u64 = 200_000;
    const gas_price: u256 = 1;
    const block_info = evm.BlockInfo{
        .number = 1,
        .timestamp = 1_700_000_000,
        .difficulty = 0,
        .gas_limit = 30_000_000,
        .coinbase = coinbase,
        .base_fee = 0,
        .prev_randao = @splat(0),
    };

    const Context = struct {
        txs: []const TxSpec,
        senders: [4]Address,
        contract_rw: Address,
        contract_revert: Address,
        coinbase: Address,
        block_info: evm.BlockInfo,

        fn resolveTarget(self: *const @This(), idx: u8) Address {
            return switch (idx) {
                0, 1 => self.contract_rw,
                2 => self.contract_revert,
                3 => self.coinbase,
                4 => self.senders[0],
                else => self.senders[1],
            };
        }

        pub fn initWorker(self: *@This(), alloc: std.mem.Allocator, db: *SpeculativeDb, _: usize) !WorkerEvm {
            return WorkerEvm.init(alloc, db, self.block_info, .{ .gas_limit = gas_limit, .coinbase = self.coinbase, .chain_id = 1 }, gas_price, self.senders[0]);
        }

        pub fn execute(self: *@This(), vm: anytype, _: anytype, idx: u32) !ParallelExecutor.Receipt {
            const tx = self.txs[idx];
            const sender = self.senders[tx.sender_idx];
            const to = self.resolveTarget(tx.target_idx);
            const calldata = [_]u8{ tx.arg0, tx.arg1 };
            vm.origin = sender;
            var result = vm.call(.{ .call = .{
                .caller = sender,
                .to = to,
                .value = tx.value,
                .input = &calldata,
                .gas = gas_limit,
            } });
            defer result.deinit(vm.allocator);
            if (vm.host_failure) |err| return err;
            return .{ .success = result.success, .gas_used = gas_limit - result.gas_left };
        }
    };

    var ctx = Context{
        .txs = txs,
        .senders = senders,
        .contract_rw = contract_rw,
        .contract_revert = contract_revert,
        .coinbase = coinbase,
        .block_info = block_info,
    };

    var serial_db = Database.init(allocator);
    defer serial_db.deinit();
    for (senders) |s| try serial_db.set_balance(s.bytes, 100_000_000);
    {
        var acc1 = Account.zero();
        acc1.nonce = 1;
        acc1.code_hash = try serial_db.set_code(&rw_code);
        try serial_db.set_account(contract_rw.bytes, acc1);

        var acc2 = Account.zero();
        acc2.nonce = 1;
        acc2.code_hash = try serial_db.set_code(&rev_code);
        try serial_db.set_account(contract_revert.bytes, acc2);
    }

    var expected: [max_txs]ParallelExecutor.Receipt = undefined;
    {
        var vm = try SerialEvm.init(allocator, &serial_db, block_info, .{ .gas_limit = gas_limit, .coinbase = coinbase, .chain_id = 1 }, gas_price, senders[0]);
        defer vm.deinit();
        for (0..tx_count) |idx| {
            expected[idx] = try ctx.execute(&vm, &serial_db, @intCast(idx));
        }
    }

    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    for ([_]usize{ 1, 2, 4 }) |threads| {
        var par_db = Database.init(allocator);
        defer par_db.deinit();
        for (senders) |s| try par_db.set_balance(s.bytes, 100_000_000);
        {
            var acc1 = Account.zero();
            acc1.nonce = 1;
            acc1.code_hash = try par_db.set_code(&rw_code);
            try par_db.set_account(contract_rw.bytes, acc1);

            var acc2 = Account.zero();
            acc2.nonce = 1;
            acc2.code_hash = try par_db.set_code(&rev_code);
            try par_db.set_account(contract_revert.bytes, acc2);
        }

        var receipts: [max_txs]ParallelExecutor.Receipt = undefined;
        @memset(receipts[0..tx_count], .{});
        _ = try ParallelExecutor.run(allocator, io, threads, &par_db, coinbase.bytes, receipts[0..tx_count], &ctx);
        defer for (receipts[0..tx_count]) |*r| r.deinit(allocator);

        for (0..tx_count) |idx| {
            try std.testing.expectEqual(expected[idx].success, receipts[idx].success);
            try std.testing.expectEqual(expected[idx].gas_used, receipts[idx].gas_used);
            try std.testing.expectEqual(expected[idx].logs.len, receipts[idx].logs.len);
            for (expected[idx].logs, receipts[idx].logs) |el, al| {
                try std.testing.expectEqualSlices(u8, &el.address.bytes, &al.address.bytes);
                try std.testing.expectEqualSlices(u256, el.topics, al.topics);
                try std.testing.expectEqualSlices(u8, el.data, al.data);
            }
        }
        for (senders) |s| {
            try std.testing.expectEqual(try serial_db.get_balance(s.bytes), try par_db.get_balance(s.bytes));
            try std.testing.expectEqual(try serial_db.get_nonce(s.bytes), try par_db.get_nonce(s.bytes));
        }
        try std.testing.expectEqual(try serial_db.get_balance(coinbase.bytes), try par_db.get_balance(coinbase.bytes));
        for (0..4) |slot| {
            try std.testing.expectEqual(try serial_db.get_storage(contract_rw.bytes, slot), try par_db.get_storage(contract_rw.bytes, slot));
        }
        try std.testing.expectEqual(try serial_db.get_storage(contract_revert.bytes, 0), try par_db.get_storage(contract_revert.bytes, 0));
        try std.testing.expectEqualSlices(u8, &(try serial_db.get_state_root()), &(try par_db.get_state_root()));
    }
}

/// Stateful model checker comparing `SpeculativeDb` (snapshots, `revert_to_depth`,
/// `commit_to_depth`, ephemeral views, `clear_transient_storage`, `clear_account_storage`,
/// `delete_account`, `set_code`, `set_delegation`, `commit` + `commitTransient`,
/// `get_state_root`) against plain `Database`.
pub fn fuzzSpeculativeDbFullModel(_: void, input: []const u8) anyerror!void {
    if (input.len < 6) return;
    const allocator = fuzz_alloc.get();

    const addrs = [_][20]u8{
        makeAddr(0),
        makeAddr(1),
        makeAddr(2),
        makeAddr(3), // coinbase
    };
    const coinbase = addrs[3];

    var base = Database.init(allocator);
    defer base.deinit();
    var oracle = Database.init(allocator);
    defer oracle.deinit();

    // Seed identical base state so SpeculativeDb exercises reading through to base.
    for (addrs[0..3], 0..) |addr, idx| {
        const init_bal: u256 = (@as(u256, input[idx]) + 1) * 1000;
        try base.set_balance(addr, init_bal);
        try oracle.set_balance(addr, init_bal);
        try base.set_storage(addr, idx, @as(u256, input[idx]) + 7);
        try oracle.set_storage(addr, idx, @as(u256, input[idx]) + 7);
    }

    var memory = MVMemory.init(allocator);
    defer memory.deinit();
    try memory.reset(2);

    var spec = SpeculativeDb.start(allocator, &memory, &base, 0, coinbase);
    defer spec.deinit();

    var spec_view_floors: [4]usize = @splat(0);
    var oracle_view_floors: [4]usize = @splat(0);
    var view_count: usize = 0;

    var i: usize = 3;
    while (i + 3 <= input.len) : (i += 3) {
        const op = input[i] % 14;
        const addr = addrs[input[i + 1] % addrs.len];
        const target = addrs[(input[i + 1] >> 4) % addrs.len];
        const val = input[i + 2];
        const slot: u256 = val % 4;

        switch (op) {
            0 => {
                const bal: u256 = @as(u256, val) * 100;
                try spec.set_balance(addr, bal);
                try oracle.set_balance(addr, bal);
            },
            1 => {
                try spec.set_nonce(addr, val);
                try oracle.set_nonce(addr, val);
            },
            2 => {
                const sval: u256 = @as(u256, val) * 17;
                try spec.set_storage(addr, slot, sval);
                try oracle.set_storage(addr, slot, sval);
            },
            3 => {
                const tval: u256 = @as(u256, val) + 1;
                try spec.set_transient_storage(addr, slot, tval);
                try oracle.set_transient_storage(addr, slot, tval);
            },
            4 => {
                spec.clear_transient_storage();
                oracle.clear_transient_storage();
            },
            5 => {
                try spec.clear_account_storage(addr);
                try oracle.clear_account_storage(addr);
            },
            6 => {
                try spec.delete_account(addr);
                try oracle.delete_account(addr);
            },
            7 => {
                const code = [_]u8{ 0x60, val, 0x00 };
                const sh = try spec.set_code(&code);
                const oh = try oracle.set_code(&code);
                try std.testing.expectEqualSlices(u8, &oh, &sh);
                var s_acc = (try spec.get_account(addr)) orelse Account.zero();
                var o_acc = (try oracle.get_account(addr)) orelse Account.zero();
                s_acc.code_hash = sh;
                o_acc.code_hash = oh;
                try spec.set_account(addr, s_acc);
                try oracle.set_account(addr, o_acc);
            },
            8 => {
                // 23-byte EIP-7702 delegation designator code
                var desig: [23]u8 = undefined;
                desig[0] = 0xef;
                desig[1] = 0x01;
                desig[2] = 0x00;
                @memcpy(desig[3..23], &target);
                const sh = try spec.set_code(&desig);
                const oh = try oracle.set_code(&desig);
                try std.testing.expectEqualSlices(u8, &oh, &sh);
                var s_acc = (try spec.get_account(addr)) orelse Account.zero();
                var o_acc = (try oracle.get_account(addr)) orelse Account.zero();
                s_acc.code_hash = sh;
                o_acc.code_hash = oh;
                try spec.set_account(addr, s_acc);
                try oracle.set_account(addr, o_acc);
            },
            9 => {
                const sr = spec.set_delegation(addr, target);
                const or_res = oracle.set_delegation(addr, target);
                if (or_res) |_| {
                    try sr;
                } else |err| {
                    try std.testing.expectError(err, sr);
                }
            },
            10 => {
                try spec.clear_delegation(addr);
                try oracle.clear_delegation(addr);
            },
            11 => {
                if (spec.snapshot_depth() < 6) {
                    _ = try spec.create_snapshot();
                    _ = try oracle.create_snapshot();
                }
            },
            12 => {
                const spec_floor = if (view_count > 0) spec_view_floors[view_count - 1] else 0;
                const oracle_floor = if (view_count > 0) oracle_view_floors[view_count - 1] else 0;
                const rel_depth = spec.snapshot_depth() - spec_floor;
                if (rel_depth > 0) {
                    const rel_target = val % rel_depth;
                    if ((val & 1) == 0) {
                        spec.revert_to_depth(spec_floor + rel_target);
                        oracle.revert_to_depth(oracle_floor + rel_target);
                    } else {
                        spec.commit_to_depth(spec_floor + rel_target);
                        oracle.commit_to_depth(oracle_floor + rel_target);
                    }
                }
            },
            else => {
                if ((val & 1) == 0 and view_count < spec_view_floors.len and spec.snapshot_depth() < 6) {
                    try spec.begin_ephemeral_view();
                    try oracle.begin_ephemeral_view();
                    spec_view_floors[view_count] = spec.snapshot_depth();
                    oracle_view_floors[view_count] = oracle.snapshot_depth();
                    view_count += 1;
                } else if (view_count > 0) {
                    const sf = spec_view_floors[view_count - 1];
                    const of = oracle_view_floors[view_count - 1];
                    // Close snapshots opened inside the view before discarding it (LIFO EVM frame nesting):
                    // Database's outermost view preserves outer snapshots across discard, whereas SpeculativeDb
                    // marks every view with a snapshot and unwinds to it.
                    if ((val & 2) == 0) {
                        spec.revert_to_depth(sf);
                        oracle.revert_to_depth(of);
                    } else {
                        spec.commit_to_depth(sf);
                        oracle.commit_to_depth(of);
                    }
                    spec.discard_ephemeral_view();
                    oracle.discard_ephemeral_view();
                    view_count -= 1;
                }
            },
        }

        // Stepwise parity checks
        const spec_floor = if (view_count > 0) spec_view_floors[view_count - 1] else 0;
        const oracle_floor = if (view_count > 0) oracle_view_floors[view_count - 1] else 0;
        try std.testing.expectEqual(oracle.snapshot_depth() - oracle_floor, spec.snapshot_depth() - spec_floor);
        try std.testing.expectEqual(oracle.ephemeral_view_depth(), spec.ephemeral_view_depth());
        try std.testing.expectEqual(oracle.account_exists(addr), spec.account_exists(addr));
        try std.testing.expectEqualDeep(try oracle.get_account(addr), try spec.get_account(addr));
        try std.testing.expectEqual(try oracle.has_delegation(addr), try spec.has_delegation(addr));
        try std.testing.expectEqual(try oracle.get_storage(addr, slot), try spec.get_storage(addr, slot));
        try std.testing.expectEqual(try oracle.get_transient_storage(addr, slot), try spec.get_transient_storage(addr, slot));
        try std.testing.expectEqual(try oracle.has_storage(addr), try spec.has_storage(addr));
    }

    // Close any open ephemeral views and snapshots before settling.
    while (view_count > 0) {
        spec.revert_to_depth(spec_view_floors[view_count - 1]);
        oracle.revert_to_depth(oracle_view_floors[view_count - 1]);
        spec.discard_ephemeral_view();
        oracle.discard_ephemeral_view();
        view_count -= 1;
    }
    spec.commit_to_depth(0);
    oracle.commit_to_depth(0);

    // State root parity before commit.
    const spec_root = try spec.get_state_root();
    const oracle_root = try oracle.get_state_root();
    try std.testing.expectEqualSlices(u8, &oracle_root, &spec_root);

    // Settle writes + transient storage into base and verify full parity with oracle.
    try spec.commit(&base);
    try spec.commitTransient(&base);
    const base_root = try base.get_state_root();
    try std.testing.expectEqualSlices(u8, &oracle_root, &base_root);
    for (addrs) |addr| {
        try std.testing.expectEqualDeep(try oracle.get_account(addr), try base.get_account(addr));
        for (0..4) |s| {
            try std.testing.expectEqual(try oracle.get_storage(addr, s), try base.get_storage(addr, s));
            try std.testing.expectEqual(try oracle.get_transient_storage(addr, s), try base.get_transient_storage(addr, s));
        }
    }
}

/// Multi-block sequences on a persistent `WorkerPool` with varying thread counts (1..4),
/// varying block sizes (1..16), adversarial `hint(idx)` functions, `deferReward` +
/// `BALANCE(coinbase)`, `SELFDESTRUCT`, `REVERT`, and `TLOAD`/`TSTORE`, verifying
/// exact parity with serial `Database` (including `get_state_root()`).
pub fn fuzzBlockStmSchedulerAndWorkerPool(_: void, input: []const u8) anyerror!void {
    if (input.len < 8) return;
    const allocator = fuzz_alloc.get();

    const threads: usize = 1 + (input[0] % 4);
    const hint_mode: u8 = input[1] % 5;
    const num_blocks: usize = 2 + (input[2] % 3); // 2..4 blocks on same pool

    const coinbase = Address{ .bytes = @splat(0xc0) };
    const senders = [_]Address{
        .{ .bytes = makeAddr(0) },
        .{ .bytes = makeAddr(1) },
        .{ .bytes = makeAddr(2) },
        .{ .bytes = makeAddr(3) },
    };
    const contract_cb = Address{ .bytes = makeAddr(20) };
    const contract_tstore = Address{ .bytes = makeAddr(21) };
    const contract_sd = Address{ .bytes = makeAddr(22) };

    // Reads COINBASE BALANCE, adds calldata[0], stores in slot (calldata[1] & 3).
    const cb_code = [_]u8{
        0x41, 0x31, // COINBASE, BALANCE
        0x5f, 0x35, 0x60, 0xf8, 0x1c, // calldata[0]
        0x01, // ADD
        0x60, 0x01, 0x35, 0x60, 0xf8, 0x1c, 0x60, 0x03, 0x16, // calldata[1] & 3
        0x55, 0x00, // SSTORE, STOP
    };
    // TSTORE(0, calldata[0]+1); SSTORE(calldata[1]&3, TLOAD(0)); if (calldata[0]&1) REVERT else STOP.
    const tstore_code = [_]u8{
        0x5f, 0x35, 0x60, 0xf8, 0x1c, 0x60, 0x01, 0x01, // 0..7
        0x5f, 0x5d, // 8..9: TSTORE(0, ...)
        0x5f, 0x5c, // 10..11: TLOAD(0)
        0x60, 0x01, 0x35, 0x60, 0xf8, 0x1c, 0x60, 0x03, 0x16, // 12..20: slot
        0x55, // 21: SSTORE
        0x5f, 0x35, 0x60, 0xf8, 0x1c, 0x60, 0x01, 0x16, // 22..29: revert flag
        0x60, 0x22, 0x57, // 30..32: JUMPI to 34
        0x00, // 33: STOP
        0x5b, 0x5f, 0x5f, 0xfd, // 34..37: JUMPDEST, REVERT(0,0)
    };
    // SELFDESTRUCT to senders[0]
    const sd_code = [_]u8{0x73} ++ senders[0].bytes ++ [_]u8{0xff};

    const gas_limit: u64 = 250_000;
    const gas_price: u256 = 2;
    const block_info = evm.BlockInfo{
        .number = 1,
        .timestamp = 1_700_000_000,
        .difficulty = 0,
        .gas_limit = 30_000_000,
        .coinbase = coinbase,
        .base_fee = 0,
        .prev_randao = @splat(0),
    };

    const TxSpec = struct {
        sender_idx: u8,
        target_idx: u8,
        value: u256,
        arg0: u8,
        arg1: u8,
    };

    const Context = struct {
        txs: []const TxSpec = &.{},
        hint_mode: u8,
        senders: [4]Address,
        contract_cb: Address,
        contract_tstore: Address,
        contract_sd: Address,
        coinbase: Address,
        block_info: evm.BlockInfo,

        pub fn hint(self: *const @This(), idx: u32) ?u32 {
            return switch (self.hint_mode) {
                0 => idx, // adversarial self-hint
                1 => idx + 1, // adversarial higher-tx hint
                2 => if (idx > 0) (idx * 7 + 3) % idx else null, // wrong lower hint
                3 => 999, // out-of-range hint
                else => if (idx >= 4) idx - 4 else null, // sender-chain hint
            };
        }

        pub fn initWorker(self: *@This(), alloc: std.mem.Allocator, db: *SpeculativeDb, _: usize) !WorkerEvm {
            return WorkerEvm.init(alloc, db, self.block_info, .{ .gas_limit = gas_limit, .coinbase = self.coinbase, .chain_id = 1 }, gas_price, self.senders[0]);
        }

        pub fn execute(self: *@This(), vm: anytype, _: anytype, idx: u32) !ParallelExecutor.Receipt {
            const tx = self.txs[idx];
            const sender = self.senders[tx.sender_idx];
            const to: Address = switch (tx.target_idx) {
                0, 1 => self.contract_cb,
                2, 3 => self.contract_tstore,
                4 => self.contract_sd,
                else => self.coinbase,
            };
            const calldata = [_]u8{ tx.arg0, tx.arg1 };
            vm.origin = sender;
            var result = vm.call(.{ .call = .{
                .caller = sender,
                .to = to,
                .value = tx.value,
                .input = &calldata,
                .gas = gas_limit,
            } });
            defer result.deinit(vm.allocator);
            if (vm.host_failure) |err| return err;
            return .{ .success = result.success, .gas_used = gas_limit - result.gas_left };
        }
    };

    var serial_db = Database.init(allocator);
    defer serial_db.deinit();
    var par_db = Database.init(allocator);
    defer par_db.deinit();

    for ([_]*Database{ &serial_db, &par_db }) |db| {
        for (senders) |s| try db.set_balance(s.bytes, 500_000_000);
        var a1 = Account.zero();
        a1.nonce = 1;
        a1.code_hash = try db.set_code(&cb_code);
        try db.set_account(contract_cb.bytes, a1);

        var a2 = Account.zero();
        a2.nonce = 1;
        a2.code_hash = try db.set_code(&tstore_code);
        try db.set_account(contract_tstore.bytes, a2);

        var a3 = Account.zero();
        a3.nonce = 1;
        a3.balance = 500;
        a3.code_hash = try db.set_code(&sd_code);
        try db.set_account(contract_sd.bytes, a3);
    }

    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const pool = try WorkerPool.init(allocator, io, threads);
    defer pool.deinit();

    var ctx = Context{
        .hint_mode = hint_mode,
        .senders = senders,
        .contract_cb = contract_cb,
        .contract_tstore = contract_tstore,
        .contract_sd = contract_sd,
        .coinbase = coinbase,
        .block_info = block_info,
    };

    var serial_vm = try SerialEvm.init(allocator, &serial_db, block_info, .{ .gas_limit = gas_limit, .coinbase = coinbase, .chain_id = 1 }, gas_price, senders[0]);
    defer serial_vm.deinit();

    var cursor: usize = 3;
    var txs_buf: [16]TxSpec = undefined;
    var expected: [16]ParallelExecutor.Receipt = undefined;
    var receipts: [16]ParallelExecutor.Receipt = undefined;

    for (0..num_blocks) |blk| {
        const size_byte = input[cursor % input.len];
        cursor += 1;
        const tx_count: usize = 1 + (size_byte % 16);

        for (0..tx_count) |idx| {
            const b0 = input[(cursor + idx * 3) % input.len];
            const b1 = input[(cursor + idx * 3 + 1) % input.len];
            const b2 = input[(cursor + idx * 3 + 2) % input.len];
            txs_buf[idx] = .{
                .sender_idx = b0 % 4,
                .target_idx = (b0 >> 4) % 6,
                .value = @as(u256, b1 & 0x1f) * 10,
                .arg0 = b1,
                .arg1 = b2,
            };
        }
        cursor += tx_count * 3;
        ctx.txs = txs_buf[0..tx_count];
        ctx.block_info.number = @intCast(blk + 1);
        serial_vm.block_info.number = ctx.block_info.number;

        for (0..tx_count) |idx| {
            expected[idx] = try ctx.execute(&serial_vm, &serial_db, @intCast(idx));
        }

        @memset(receipts[0..tx_count], .{});
        const stats = try ParallelExecutor.runWithPool(pool, &par_db, coinbase.bytes, receipts[0..tx_count], &ctx);
        defer for (receipts[0..tx_count]) |*r| r.deinit(allocator);

        try std.testing.expectEqual(tx_count + stats.reexecutions, stats.executions);
        for (0..tx_count) |idx| {
            try std.testing.expectEqual(expected[idx].success, receipts[idx].success);
            try std.testing.expectEqual(expected[idx].gas_used, receipts[idx].gas_used);
        }
        try std.testing.expectEqualSlices(u8, &(try serial_db.get_state_root()), &(try par_db.get_state_root()));
    }
}

/// Parallel EIP-7702 `ParallelExecutor.recover` + `applyAuthorizations` vs
/// single-threaded `AuthorizationProcessor.processAuthorizationListWithResults`
/// across threads `{1, 2, 4}`, plus `FailingAllocator` OOM rollback verifying
/// `base.get_state_root()` is untouched.
pub fn fuzzBlockStmParallelAuthAndOom(_: void, input: []const u8) anyerror!void {
    if (input.len < 6) return;
    const allocator = fuzz_alloc.get();
    const chain_id: u64 = 1;
    const eips = Eips{ .hardfork = .OSAKA };

    const count: usize = 1 + (input[0] % 6);
    var tuples_buf: [6]Authorization = undefined;
    var authorities_expected: [6]Address = undefined;

    for (0..count) |idx| {
        const b = input[(1 + idx) % input.len];
        const key_seed: u8 = 0x21 + @as(u8, @intCast(idx % 4)); // allow duplicate authorities when count > 4
        const key: crypto.PrivateKey = @splat(key_seed);
        authorities_expected[idx] = (try crypto.unaudited_getPublicKey(key)).toAddress();

        const target: Address = if ((b & 0x01) == 0)
            Address.ZERO
        else
            Address{ .bytes = makeAddr(10 + (b & 0x03)) };
        const auth_chain: u64 = switch ((b >> 1) & 0x03) {
            0 => 0, // wildcard
            1 => chain_id,
            else => 999, // mismatch
        };
        const auth_nonce: u64 = switch ((b >> 3) & 0x03) {
            0 => 0,
            1 => 1,
            2 => std.math.maxInt(u64),
            else => 2,
        };
        var tuple = try primitives.Authorization.createAuthorization(allocator, auth_chain, target, auth_nonce, key);
        tuple.v -= 27;
        // Optionally corrupt signature fields
        if ((b >> 5) == 1) tuple.v = 2;
        if ((b >> 5) == 2) tuple.r = @splat(0);
        if ((b >> 5) == 3) tuple.s = @splat(0xff);
        tuples_buf[idx] = tuple;
    }
    const tuples = tuples_buf[0..count];

    const seedState = struct {
        fn init(db: *Database, addrs: []const Address, flags: u8) !void {
            if (addrs.len > 0 and (flags & 1) != 0) {
                // Existing EOA (triggers refund)
                try db.set_balance(addrs[0].bytes, 500);
            }
            if (addrs.len > 1 and (flags & 2) != 0) {
                // Code-bearing contract (NotEOA)
                var acc = Account.zero();
                acc.code_hash = try db.set_code(&.{ 0x60, 0x00, 0x00 });
                try db.set_account(addrs[1].bytes, acc);
            }
        }
    }.init;

    const block_info = evm.BlockInfo{
        .number = 1,
        .timestamp = 1_700_000_000,
        .difficulty = 0,
        .gas_limit = 30_000_000,
        .coinbase = Address{ .bytes = @splat(0xc0) },
        .base_fee = 0,
        .prev_randao = @splat(0),
    };
    const tx_ctx = evm.TransactionContext{ .gas_limit = 1_000_000, .coinbase = block_info.coinbase, .chain_id = chain_id };

    // Reference: single-threaded AuthorizationProcessor
    var serial_db = Database.init(allocator);
    defer serial_db.deinit();
    try seedState(&serial_db, authorities_expected[0..count], input[1]);
    var serial_vm = try SerialEvm.init(allocator, &serial_db, block_info, tx_ctx, 0, Address{ .bytes = makeAddr(0) });
    defer serial_vm.deinit();

    var serial_gas: i64 = std.math.maxInt(i64);
    var serial_proc = AuthorizationProcessor{
        .db = &serial_db,
        .chain_id = chain_id,
        .gas_remaining = &serial_gas,
        .eips = eips,
    };
    var serial_res = try serial_proc.processAuthorizationListWithResults(allocator, tuples);
    defer serial_res.deinit(allocator);
    for (serial_res.results) |r| {
        if (r.authority) |auth| try serial_vm.access_list.pre_warm_addresses(&.{auth});
    }
    const serial_refund: u64 = if (serial_res.refund > 0) @intCast(serial_res.refund) else 0;
    const serial_root = try serial_db.get_state_root();

    // Parallel recover + applyAuthorizations across 1, 2, 4 threads
    for ([_]usize{ 1, 2, 4 }) |threads| {
        var par_db = Database.init(allocator);
        defer par_db.deinit();
        try seedState(&par_db, authorities_expected[0..count], input[1]);
        var par_vm = try SerialEvm.init(allocator, &par_db, block_info, tx_ctx, 0, Address{ .bytes = makeAddr(0) });
        defer par_vm.deinit();

        var recovered: [6]?Address = @splat(null);
        try ParallelExecutor.recover(allocator, threads, chain_id, tuples, recovered[0..count]);
        const par_refund = try ParallelExecutor.applyAuthorizations(&par_vm, &par_db, eips, chain_id, tuples, recovered[0..count]);

        try std.testing.expectEqual(serial_refund, par_refund);
        try std.testing.expectEqualSlices(u8, &serial_root, &(try par_db.get_state_root()));
        for (authorities_expected[0..count]) |auth| {
            try std.testing.expectEqual(
                serial_vm.access_list.is_address_warm(auth),
                par_vm.access_list.is_address_warm(auth),
            );
        }
    }

    // Part B: FailingAllocator OOM rollback on ParallelExecutor.run (single-threaded for thread safety)
    var failing = std.testing.FailingAllocator.init(allocator, .{});
    var oom_db = Database.init(failing.allocator());
    defer oom_db.deinit();
    try oom_db.set_balance(makeAddr(0), 10_000);
    try oom_db.set_storage(makeAddr(0), 1, 42);
    const root_before = try oom_db.get_state_root();

    const OomCtx = struct {
        const Worker = struct {
            pub fn deinit(_: *@This()) void {}
        };
        pub fn initWorker(_: *@This(), _: std.mem.Allocator, _: *SpeculativeDb, _: usize) !Worker {
            return .{};
        }
        pub fn execute(_: *@This(), _: *Worker, db: anytype, idx: u32) !ParallelExecutor.Receipt {
            const addr = makeAddr(@intCast(idx));
            try db.set_balance(addr, (try db.get_balance(addr)) + 100);
            try db.set_storage(addr, idx, idx + 1);
            return .{ .success = true, .gas_used = 21_000 };
        }
    };
    var oom_ctx: OomCtx = .{};
    var oom_receipts: [3]ParallelExecutor.Receipt = @splat(.{});

    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    failing.fail_index = failing.alloc_index + @as(usize, input[input.len - 1] % 32);
    const oom_res = ParallelExecutor.run(failing.allocator(), io, 1, &oom_db, @splat(0xc0), &oom_receipts, &oom_ctx);
    failing.fail_index = std.math.maxInt(usize);
    defer for (&oom_receipts) |*r| r.deinit(failing.allocator());

    if (oom_res) |_| {
        try std.testing.expectEqual(@as(usize, 0), oom_db.snapshot_depth());
        try std.testing.expectEqual(@as(u256, 10_100), try oom_db.get_balance(makeAddr(0)));
    } else |err| {
        try std.testing.expectEqual(error.OutOfMemory, err);
        try std.testing.expectEqual(@as(usize, 0), oom_db.snapshot_depth());
        try std.testing.expectEqualSlices(u8, &root_before, &(try oom_db.get_state_root()));
    }
}

const seed_corpus = &[_][]const u8{
    "\x00\x00\x00\x05\x00\x01\x00\x09\x03\x02\x00\x00\x02\x01\x00\x00\x03\x02\x00\x00",
    "\x01\x00\x00\x11\x01\x01\x02\x22\x00\x02\x01\x33\x02\x00\x03\x44\x03\x01\x00\x55",
    "\x00\x00\x01\x07\x01\x00\x01\x08\x02\x02\x01\x09\x03\x02\x00\x0a\x00\x03\x00\x0b",
    "\x00\x01\x00\x01\x00\x01\x00\x02\x00\x02\x01\x03\x00\x02\x00\x04",
    "\x03\x02\x01\x04\x05\x06\x07\x08\x09\x0a\x0b\x0c\x0d\x0e\x0f\x10\x11\x12\x13\x14",
    "\x02\x03\x00\x0b\x00\x01\x0c\x01\x00\x0d\x02\x00\x08\x13\x05\x09\x20\x02\x05\x00\x01",
    // Regression: SpeculativeDb.begin_ephemeral_view must inherit transient storage like Database
    "\x86\x7e\x07\x96\x14\xff\x18\x5c\x7c\xca\x9f\xe8\xb4\x1d\xbe\x68\xf2\x7d\x11\xc6\x5e\x86\xf3\xe3\x1b\x30\xea\x80\x7f\x64\x2f\x34\x8e\xbf\xdd\x6e\x98\x06\xda\xd6\x93\xa5\xcb\xa5\xcd\x2f\x4c\x9d\x2d\x30\xea\xa0\x7f\x64\x2f\x34\x8e\xa5\xcd\x2f\x4c\x9d\x2d\x30\xea\xa0\x7f\x64\x2f",
    // Regression: Database.clear_transient_storage inside ephemeral view must shadow base transient slots
    "\xf9\x37\x4f\x74\xb6\xb9\x98\xfb\xb2\x5b\x8d\xa8\xfe\xb0\xfe\xe5\xbc\x27\xdb\xa4\x8c\xec\x1b\xb5\xeb\x74\x61\x45\xf0\x91\xb9\xe1\xdf\x7e\x2b\xa8\xb9\x25\x80\x1b\xef\x01\xdf\xf3\x0a\x22\x44\xa5\xc0\x0f\xdb\xa4\x3b\xf2\x76\x49\x87\xe8\x80\x68\x34\x82\x83\x0c\xea\xb1\xe5\x99\xad\xda\xa4\x39\xf2\x76\x73\x64\xfd\x11\x95\x26\xf3\x16\xa7\x30\x82\x83\x5e\xea\xb1\xe5\x9f\xad\x9b\x7a\x3b\xf2\xde\x56\xd7\x49\x9b\xf3\x0a\x22\x44\xa5\xa7\x30\x82\x83\x5e\xea\xb1\xe5\x9f\xf2\xde\x56\xd7\x49\x9b",
    // Regression: SpeculativeDb vs Database snapshot created inside outermost ephemeral view before discard
    "\x97\x2f\x65\xf1\xf2\xa9\x62\xc2\x21\x04\xb3\x5e\x18\x47\x18\x91\x33\xc1\xe8\x20\x54\x24\xc6\xcd\xc0\x08\xd7\xcc\xa2\xa7\x4e\x99\x4d\x4f\x82\x07\x52\x47\x86\xab\x18\x6b\xe6\x50\xde\xb7\xb1\x60\x70\x51\x0e\x01\xaf\x95\x10\x85\x28\x7f\x47\x94\xa0\x35\x05\x76\x3e\x40\x2c\x85\x6d\x7d\xe9\xcb\xcc\x85\x54\x2e\x95\x84\xb4\xa0\x82\x84\x40\xaf\xb8\xdd\xcf\xf7\x1a\xee\xd7\x3e\xae\xa9\x75\x0d\xf1\xbc\x9c\xa1\x11\x66\xe8\xb1\xa6\xc3\xc8\x70\x7e\x9f\xb2\x97\x30\x1c\x1b\xf1\x8b\x04\x9f\x09\x52\x7c\xcf\xa7\xb8\x9b\xc2\x3e",
};

test "fuzz Block-STM MVMemory and WriteSet model" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzMvMemoryWriteSetModel), .{ .corpus = seed_corpus });
}

test "fuzz Block-STM parallel execution vs serial EVM" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzBlockStmParallelVsSerial), .{ .corpus = seed_corpus });
}

test "fuzz Block-STM SpeculativeDb full stateful model vs Database" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzSpeculativeDbFullModel), .{ .corpus = seed_corpus });
}

test "fuzz Block-STM persistent WorkerPool scheduler with adversarial hints" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzBlockStmSchedulerAndWorkerPool), .{ .corpus = seed_corpus });
}

test "fuzz Block-STM parallel EIP-7702 authorizations and OOM rollback" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzBlockStmParallelAuthAndOom), .{ .corpus = seed_corpus });
}

test "block_stm_fuzz: pseudo-random stress over conflicting blocks" {
    var prng = std.Random.DefaultPrng.init(0x5b10c57a);
    const rng = prng.random();
    var buf: [40]u8 = undefined;
    for (0..8) |_| {
        rng.bytes(&buf);
        try fuzzMvMemoryWriteSetModel({}, &buf);
        try fuzzBlockStmParallelVsSerial({}, &buf);
    }
}
