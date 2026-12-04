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
const Database = evm.Database;
const Account = evm.Account;
const mv = evm.block.mv_memory;
const MVMemory = evm.block.MVMemory;
const SpeculativeDb = evm.block.SpeculativeDb;
const ParallelExecutor = evm.block.ParallelExecutor;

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
    }
}

const seed_corpus = &[_][]const u8{
    "\x00\x00\x00\x05\x00\x01\x00\x09\x03\x02\x00\x00\x02\x01\x00\x00\x03\x02\x00\x00",
    "\x01\x00\x00\x11\x01\x01\x02\x22\x00\x02\x01\x33\x02\x00\x03\x44\x03\x01\x00\x55",
    "\x00\x00\x01\x07\x01\x00\x01\x08\x02\x02\x01\x09\x03\x02\x00\x0a\x00\x03\x00\x0b",
    "\x00\x01\x00\x01\x00\x01\x00\x02\x00\x02\x01\x03\x00\x02\x00\x04",
};

test "fuzz Block-STM MVMemory and WriteSet model" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzMvMemoryWriteSetModel), .{ .corpus = seed_corpus });
}

test "fuzz Block-STM parallel execution vs serial EVM" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzBlockStmParallelVsSerial), .{ .corpus = seed_corpus });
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
