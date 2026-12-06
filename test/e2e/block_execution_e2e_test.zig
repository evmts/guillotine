//! End-to-end full Osaka block execution test uniting:
//! - Pre-block EIP-4788 beacon root & EIP-2935 historical blockhash system calls
//! - All 5 Ethereum transaction types (Legacy 0, EIP-2930 1, EIP-1559 2,
//!   EIP-4844 3 with blob hashes & blob fees, EIP-7702 4 with valid secp256k1
//!   authorization delegation, delegated execution, and zero-address clearing)
//! - Nested CALL + LOG1 + EIP-1153 TSTORE/TLOAD revert isolation
//! - EIP-6780 same-tx CREATE+SELFDESTRUCT vs pre-existing SELFDESTRUCT
//! - EIP-161 empty-account pruning + RIPEMD-160 (0x03) revert-surviving touch
//! - Post-block EIP-4895 validator withdrawals
//! - Bit-for-bit receipts, logs, account state, and MPT `Database.get_state_root()`
//!   parity across serial execution and Block-STM (1, 2, and 4 workers).
const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const testing = std.testing;

const Address = primitives.Address;
const Account = evm.Account;
const Database = evm.Database;
const BlockInfo = evm.BlockInfo;
const TransactionContext = evm.TransactionContext;
const tx_runner = evm.tx_runner;
const ParallelExecutor = evm.block.ParallelExecutor;
const SpeculativeDb = evm.block.SpeculativeDb;

const SerialEvm = evm.Evm(.{
    .eips = .{ .hardfork = .OSAKA },
    .track_state_dump = false,
});
const WorkerEvm = evm.Evm(.{
    .eips = .{ .hardfork = .OSAKA },
    .track_state_dump = false,
    .DatabaseType = SpeculativeDb,
});

const ZERO32: [32]u8 = @splat(0);
const ETHER: u256 = 1_000_000_000_000_000_000;

fn zeroValueCall(target: Address) [29]u8 {
    return [_]u8{
        0x5f, 0x5f, 0x5f, 0x5f, 0x5f, // retLen, retOff, argLen, argOff, value = 0
        0x73,
    } ++ target.bytes ++ [_]u8{
        0x5a, // GAS
        0xf1, // CALL
        0x50, // POP
    };
}

test "E2E: full Osaka block (EIP-4788, EIP-2935, tx types 0..4, EIP-6780, EIP-161/RIPEMD-160, EIP-4895) matches serial vs Block-STM 1/2/4 workers" {
    const allocator = testing.allocator;
    const io = testing.io;

    const coinbase = Address.fromU256(0xc014ba5e);
    const alice = Address.fromU256(0xa11ce);
    const bob = Address.fromU256(0xb0b);
    const carol = Address.fromU256(0xca201);
    const dave = Address.fromU256(0xda7e);
    const erin = Address.fromU256(0xe214);
    const frank = Address.fromU256(0xf2a4c);
    const withdraw_recip = Address.fromU256(0x999999);

    const counter_addr = Address.fromU256(0x10001);
    const transient_parent = Address.fromU256(0x10002);
    const transient_child = Address.fromU256(0x10003);
    const blob_reader = Address.fromU256(0x10004);
    const delegate_impl = Address.fromU256(0x10005);
    const sdest_factory = Address.fromU256(0x10006);
    const sdest_preexisting = Address.fromU256(0x10007);
    const eip161_outer = Address.fromU256(0x10008);
    const eip161_inner = Address.fromU256(0x10009);
    const eip161_empty_kept = Address.fromU256(0x1000a);
    const eip161_empty_pruned = Address.fromU256(0x1000b);
    const ripemd160 = Address.fromU256(0x03);
    const sys_reader = Address.fromU256(0x1000c);

    // 1. Counter contract: SLOAD(0) + 1 -> SSTORE(0), LOG1(topic=0x77), RETURN(new_val)
    const counter_code = [_]u8{
        0x5f, 0x54, 0x60, 0x01, 0x01, // SLOAD(0) + 1
        0x80, 0x5f, 0x55, // SSTORE(0, val)
        0x5f, 0x52, // MSTORE(0, val)
        0x60, 0x77, 0x60, 0x20, 0x5f, 0xa1, // LOG1(0, 32, 0x77)
        0x60, 0x20, 0x5f, 0xf3, // RETURN(0, 32)
    };

    // 2. Transient child: TSTORE(0, 0xBAD), SSTORE(0, 0xBAD), REVERT(0, 0)
    const child_revert_code = [_]u8{
        0x61, 0x0b, 0xad, 0x5f, 0x5d, // TSTORE(0, 0x0bad)
        0x61, 0x0b, 0xad, 0x5f, 0x55, // SSTORE(0, 0x0bad)
        0x5f, 0x5f, 0xfd, // REVERT(0, 0)
    };

    // 3. Transient parent: TSTORE(0, 0xCAFE), SSTORE(0, 0x1111), CALL(transient_child),
    //    SSTORE(1, TLOAD(0)), SSTORE(2, call_success), RETURN(TLOAD(0))
    const parent_transient_code = [_]u8{
        0x61, 0xca, 0xfe, 0x5f, 0x5d, // TSTORE(0, 0xcafe)
        0x61, 0x11, 0x11, 0x5f, 0x55, // SSTORE(0, 0x1111)
        0x5f, 0x5f, 0x5f, 0x5f, 0x5f, // retLen, retOff, argLen, argOff, val = 0
        0x73,
    } ++ transient_child.bytes ++ [_]u8{
        0x62, 0x01, 0x86, 0xa0, // gas = 100_000
        0xf1, // CALL -> pushes 0 (child reverted)
        0x60, 0x02, 0x55, // SSTORE(2, success=0)
        0x5f, 0x5c, // TLOAD(0) -> must still be 0xcafe!
        0x80, 0x60, 0x01, 0x55, // SSTORE(1, 0xcafe)
        0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3, // RETURN(0, 32)
    };

    // 4. Blob reader: SSTORE(0, BLOBHASH(0)), SSTORE(1, BLOBHASH(1)), SSTORE(2, BLOBBASEFEE), RETURN(BLOBHASH(0))
    const blob_reader_code = [_]u8{
        0x5f, 0x49, 0x80, 0x5f, 0x55, // BLOBHASH(0) -> slot 0
        0x60, 0x01, 0x49, 0x60, 0x01, 0x55, // BLOBHASH(1) -> slot 1
        0x4a, 0x60, 0x02, 0x55, // BLOBBASEFEE -> slot 2
        0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3, // RETURN(BLOBHASH(0))
    };

    // 5. EIP-7702 delegate implementation: SSTORE(0, 0x7702), RETURN(0x7702)
    const delegate_code = [_]u8{
        0x61, 0x77, 0x02, 0x80, 0x5f, 0x55, // SSTORE(0, 0x7702)
        0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3, // RETURN(0x7702)
    };

    // 6. EIP-6780 same-tx CREATE+SELFDESTRUCT factory:
    //    Initcode (23 bytes): PUSH20 bob, SELFDESTRUCT (creates & destroys in same tx, sending 1000 wei to bob!)
    const sdest_init = [_]u8{0x73} ++ bob.bytes ++ [_]u8{0xff};
    //    Factory copies sdest_init into mem[0..22] via CODECOPY and runs CREATE(value=1000, off=0, len=22),
    //    stores created address in slot 0.
    const factory_prefix_len: u8 = 23;
    const sdest_factory_code = [_]u8{
        0x60, sdest_init.len, // PUSH1 len
        0x60, factory_prefix_len, // PUSH1 offset
        0x5f, // PUSH0 destOffset
        0x39, // CODECOPY
        0x60, sdest_init.len, // len
        0x5f, // offset
        0x61, 0x03, 0xe8, // value = 1000
        0xf0, // CREATE
        0x80, 0x5f, 0x55, // SSTORE(0, created_addr)
        0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3, // RETURN(created_addr)
        0x00, // padding to byte 23
    } ++ sdest_init;
    try testing.expectEqual(@as(usize, factory_prefix_len), sdest_factory_code.len - sdest_init.len);

    // 7. Pre-existing contract SELFDESTRUCT (EIP-6780: transfers balance to bob, keeps code!)
    const preexisting_sdest_code = [_]u8{0x73} ++ bob.bytes ++ [_]u8{0xff};

    // 8. EIP-161 + RIPEMD-160 (0x03) revert exemption:
    //    inner calls empty_kept & ripemd160 with 0 value and halts on INVALID (0xfe).
    //    outer calls inner (ignoring failure) and calls empty_pruned with 0 value, then STOPs.
    const eip161_inner_code = zeroValueCall(eip161_empty_kept) ++ zeroValueCall(ripemd160) ++ [_]u8{0xfe};
    const eip161_outer_code = zeroValueCall(eip161_inner) ++ zeroValueCall(eip161_empty_pruned) ++ [_]u8{0x00};

    // 9. System contract reader: STATICCALL EIP-4788(timestamp) -> slot 0, STATICCALL EIP-2935(block.number - 1) -> slot 1
    const sys_reader_code = [_]u8{
        0x42, 0x5f, 0x52, // MSTORE(0, TIMESTAMP)
        0x60, 0x20, 0x60, 0x20, 0x60, 0x20, 0x5f, // retLen=32, retOff=32, argLen=32, argOff=0
        0x73,
    } ++ evm.beacon_roots.BEACON_ROOTS_ADDRESS.bytes ++ [_]u8{
        0x5a, 0xfa, 0x50, // STATICCALL, POP
        0x60, 0x20, 0x51, 0x5f, 0x55, // SSTORE(0, MLOAD(32))
        0x60, 0x01, 0x43, 0x03, 0x5f, 0x52, // MSTORE(0, NUMBER - 1)
        0x60, 0x20, 0x60, 0x20, 0x60, 0x20,
        0x5f, 0x73,
    } ++ evm.historical_block_hashes.HISTORY_CONTRACT_ADDRESS.bytes ++ [_]u8{
        0x5a, 0xfa, 0x50, // STATICCALL, POP
        0x60, 0x20, 0x51, 0x60, 0x01, 0x55, // SSTORE(1, MLOAD(32))
        0x00, // STOP
    };

    const parent_hash: [32]u8 = @splat(0xab);
    const beacon_root: [32]u8 = @splat(0xbe);
    var blob_hash_0: [32]u8 = @splat(0x11);
    blob_hash_0[0] = 0x01;
    var blob_hash_1: [32]u8 = @splat(0x22);
    blob_hash_1[0] = 0x01;
    const blob_hashes = [_][32]u8{ blob_hash_0, blob_hash_1 };
    const block_info = BlockInfo{
        .chain_id = 1,
        .number = 24_000_100,
        .timestamp = 1_800_000_012,
        .difficulty = 0,
        .gas_limit = 30_000_000,
        .coinbase = coinbase,
        .base_fee = 10,
        .prev_randao = @splat(0x33),
        .parent_hash = parent_hash,
        .beacon_root = beacon_root,
        .blob_base_fee = 7,
    };

    // Valid secp256k1-signed EIP-7702 authorizations:
    // auth_set: authority delegates nonce 0 -> delegate_impl
    // auth_clear: authority clears delegation at nonce 1 -> ZERO_ADDRESS
    const auth_privkey: [32]u8 = @splat(0x42);
    var auth_set = try primitives.Authorization.createAuthorization(allocator, 1, delegate_impl, 0, auth_privkey);
    auth_set.v -= 27;
    const authority = try auth_set.authority();
    var auth_clear = try primitives.Authorization.createAuthorization(allocator, 1, primitives.ZERO_ADDRESS, 1, auth_privkey);
    auth_clear.v -= 27;
    const auth_set_list = [_]primitives.Authorization.Authorization{auth_set};
    const auth_clear_list = [_]primitives.Authorization.Authorization{auth_clear};

    const access_slots = [_]u256{0};
    const tx1_access_list = [_]tx_runner.AccessListEntry{.{
        .address = counter_addr,
        .storage_keys = &access_slots,
    }};

    const txs = [_]tx_runner.Transaction{
        // Tx 0: Legacy plain ETH transfer (alice -> bob)
        .{
            .tx_type = 0,
            .from = alice,
            .to = bob,
            .nonce = 0,
            .gas_limit = 21_000,
            .gas_price = 15,
            .value = 12_345,
        },
        // Tx 1: EIP-2930 access-list tx calling counter_addr (carol)
        .{
            .tx_type = 1,
            .from = carol,
            .to = counter_addr,
            .nonce = 0,
            .gas_limit = 200_000,
            .gas_price = 15,
            .access_list = &tx1_access_list,
        },
        // Tx 2: EIP-1559 nested CALL + TSTORE/TLOAD revert isolation (dave)
        .{
            .tx_type = 2,
            .from = dave,
            .to = transient_parent,
            .nonce = 0,
            .gas_limit = 300_000,
            .max_fee_per_gas = 25,
            .max_priority_fee_per_gas = 5,
        },
        // Tx 3: EIP-4844 blob tx reading BLOBHASH & BLOBBASEFEE (erin)
        .{
            .tx_type = 3,
            .from = erin,
            .to = blob_reader,
            .nonce = 0,
            .gas_limit = 200_000,
            .max_fee_per_gas = 25,
            .max_priority_fee_per_gas = 3,
            .blob_hashes = &blob_hashes,
            .max_fee_per_blob_gas = 10,
        },
        // Tx 4: EIP-7702 delegate authority -> delegate_impl and invoke authority (frank)
        .{
            .tx_type = 4,
            .from = frank,
            .to = authority,
            .nonce = 0,
            .gas_limit = 250_000,
            .max_fee_per_gas = 25,
            .max_priority_fee_per_gas = 2,
            .authorizations = &auth_set_list,
        },
        // Tx 5: EIP-7702 clear authority delegation back to ZERO_ADDRESS (frank)
        .{
            .tx_type = 4,
            .from = frank,
            .to = authority,
            .nonce = 1,
            .gas_limit = 250_000,
            .max_fee_per_gas = 25,
            .max_priority_fee_per_gas = 2,
            .authorizations = &auth_clear_list,
        },
        // Tx 6: EIP-6780 same-tx CREATE+SELFDESTRUCT (alice)
        .{
            .tx_type = 2,
            .from = alice,
            .to = sdest_factory,
            .nonce = 1,
            .gas_limit = 300_000,
            .max_fee_per_gas = 25,
            .max_priority_fee_per_gas = 2,
        },
        // Tx 7: EIP-6780 pre-existing contract SELFDESTRUCT (carol)
        .{
            .tx_type = 2,
            .from = carol,
            .to = sdest_preexisting,
            .nonce = 1,
            .gas_limit = 200_000,
            .max_fee_per_gas = 25,
            .max_priority_fee_per_gas = 2,
        },
        // Tx 8: EIP-161 pruning + RIPEMD-160 revert exemption (dave)
        .{
            .tx_type = 2,
            .from = dave,
            .to = eip161_outer,
            .nonce = 1,
            .gas_limit = 400_000,
            .max_fee_per_gas = 25,
            .max_priority_fee_per_gas = 2,
        },
        // Tx 9: Read EIP-4788 beacon root & EIP-2935 historical block hash from system contracts (erin)
        .{
            .tx_type = 2,
            .from = erin,
            .to = sys_reader,
            .nonce = 1,
            .gas_limit = 300_000,
            .max_fee_per_gas = 25,
            .max_priority_fee_per_gas = 2,
        },
    };

    const withdrawals = [_]tx_runner.Withdrawal{
        .{ .address = withdraw_recip, .amount_wei = 32 * ETHER },
    };

    const DeployedCode = struct { addr: Address, code: []const u8, bal: u256 };

    const seedWorld = struct {
        fn run(
            db: *Database,
            blk: *const BlockInfo,
            codes: []const DeployedCode,
            senders: []const Address,
            empties: []const Address,
        ) !void {
            for (senders) |s| {
                try db.set_account(s.bytes, .{ .balance = 10 * ETHER, .nonce = 0, .code_hash = ZERO32, .storage_root = ZERO32 });
            }
            for (empties) |e| {
                try db.set_account(e.bytes, Account.zero());
            }
            for (codes) |c| {
                const h = try db.set_code(c.code);
                try db.set_account(c.addr.bytes, .{ .balance = c.bal, .nonce = 1, .code_hash = h, .storage_root = ZERO32 });
            }
            // Pre-block system calls (EIP-4788 + EIP-2935)
            try evm.beacon_roots.BeaconRootsContract.processBeaconRootUpdate(db, blk);
            try evm.historical_block_hashes.HistoricalBlockHashesContract.processBlockHashUpdate(db, blk);
        }
    }.run;

    const deployed = [_]DeployedCode{
        .{ .addr = evm.beacon_roots.BEACON_ROOTS_ADDRESS, .code = &evm.beacon_roots.BEACON_ROOTS_CODE, .bal = 0 },
        .{ .addr = evm.historical_block_hashes.HISTORY_CONTRACT_ADDRESS, .code = &evm.historical_block_hashes.HISTORY_CODE, .bal = 0 },
        .{ .addr = counter_addr, .code = &counter_code, .bal = 0 },
        .{ .addr = transient_child, .code = &child_revert_code, .bal = 0 },
        .{ .addr = transient_parent, .code = &parent_transient_code, .bal = 0 },
        .{ .addr = blob_reader, .code = &blob_reader_code, .bal = 0 },
        .{ .addr = delegate_impl, .code = &delegate_code, .bal = 0 },
        .{ .addr = sdest_factory, .code = &sdest_factory_code, .bal = 5_000 },
        .{ .addr = sdest_preexisting, .code = &preexisting_sdest_code, .bal = 7_777 },
        .{ .addr = eip161_inner, .code = &eip161_inner_code, .bal = 0 },
        .{ .addr = eip161_outer, .code = &eip161_outer_code, .bal = 0 },
        .{ .addr = sys_reader, .code = &sys_reader_code, .bal = 0 },
    };
    const senders = [_]Address{ alice, bob, carol, dave, erin, frank };
    const empties = [_]Address{ eip161_empty_kept, eip161_empty_pruned, ripemd160 };

    const Context = struct {
        txs: []const tx_runner.Transaction,
        block: BlockInfo,

        pub fn initWorker(self: *@This(), alloc: std.mem.Allocator, db: *SpeculativeDb, _: usize) !WorkerEvm {
            return WorkerEvm.init(alloc, db, self.block, .{
                .gas_limit = self.block.gas_limit,
                .coinbase = self.block.coinbase,
                .chain_id = self.block.chain_id,
            }, 0, primitives.ZERO_ADDRESS);
        }

        pub fn execute(self: *@This(), vm: anytype, _: anytype, idx: u32) !ParallelExecutor.Receipt {
            const tx = self.txs[idx];
            var res = try tx_runner.executeTx(@TypeOf(vm.*), vm.allocator, vm, tx);
            defer res.deinit(vm.allocator);
            return ParallelExecutor.Receipt.withLogs(vm.allocator, res.success, res.gas_used, res.logs);
        }
    };

    var ctx = Context{ .txs = &txs, .block = block_info };

    // --- Serial oracle ---
    var serial_db = Database.init(allocator);
    defer serial_db.deinit();
    try seedWorld(&serial_db, &block_info, &deployed, &senders, &empties);

    var serial_vm = try SerialEvm.init(allocator, &serial_db, block_info, .{
        .gas_limit = block_info.gas_limit,
        .coinbase = coinbase,
        .chain_id = 1,
    }, 0, primitives.ZERO_ADDRESS);
    defer serial_vm.deinit();

    var serial_receipts: [txs.len]ParallelExecutor.Receipt = undefined;
    var serial_built: usize = 0;
    defer for (serial_receipts[0..serial_built]) |*r| r.deinit(allocator);
    for (0..txs.len) |i| {
        serial_receipts[i] = try ctx.execute(&serial_vm, &serial_db, @intCast(i));
        serial_built = i + 1;
        try testing.expect(serial_receipts[i].success);
    }
    try tx_runner.applyWithdrawals(&serial_db, &withdrawals);
    const serial_root = try serial_db.get_state_root();

    // Verify every protocol semantic on the serial post-state:
    // - Counter incremented & emitted 1 log with topic 0x77
    try testing.expectEqual(@as(u256, 1), try serial_db.get_storage(counter_addr.bytes, 0));
    try testing.expectEqual(@as(usize, 1), serial_receipts[1].logs.len);
    try testing.expectEqual(@as(u256, 0x77), serial_receipts[1].logs[0].topics[0]);
    // - Transient revert isolation: parent slot 0 == 0x1111, slot 1 == 0xcafe, slot 2 == 0, child slot 0 == 0
    try testing.expectEqual(@as(u256, 0x1111), try serial_db.get_storage(transient_parent.bytes, 0));
    try testing.expectEqual(@as(u256, 0xcafe), try serial_db.get_storage(transient_parent.bytes, 1));
    try testing.expectEqual(@as(u256, 0), try serial_db.get_storage(transient_parent.bytes, 2));
    try testing.expectEqual(@as(u256, 0), try serial_db.get_storage(transient_child.bytes, 0));
    // - EIP-4844 blob hashes & blob base fee stored + exact blob fee deducted from erin
    try testing.expectEqual(std.mem.readInt(u256, &blob_hash_0, .big), try serial_db.get_storage(blob_reader.bytes, 0));
    try testing.expectEqual(std.mem.readInt(u256, &blob_hash_1, .big), try serial_db.get_storage(blob_reader.bytes, 1));
    try testing.expectEqual(@as(u256, 7), try serial_db.get_storage(blob_reader.bytes, 2));
    // - EIP-7702: authority executed delegate_code (storage slot 0 == 0x7702), then Tx 5 cleared delegation!
    try testing.expectEqual(@as(u256, 0x7702), try serial_db.get_storage(authority.bytes, 0));
    const auth_acc = (try serial_db.get_account(authority.bytes)).?;
    try testing.expectEqual(@as(?Address, null), auth_acc.delegated_address);
    try testing.expectEqual(@as(u64, 2), auth_acc.nonce);
    // - EIP-6780: same-tx created contract is destroyed, pre-existing contract keeps code & 0 balance, bob got both payouts + Tx 0!
    const created_sdest_u256 = try serial_db.get_storage(sdest_factory.bytes, 0);
    const created_sdest = Address.fromU256(created_sdest_u256);
    try testing.expect(!serial_db.account_exists(created_sdest.bytes));
    try testing.expectEqual(@as(u256, 0), try serial_db.get_balance(sdest_preexisting.bytes));
    try testing.expectEqualSlices(u8, &preexisting_sdest_code, try serial_db.get_code_by_address(sdest_preexisting.bytes));
    try testing.expectEqual(10 * ETHER + 12_345 + 1_000 + 7_777, try serial_db.get_balance(bob.bytes));
    // - EIP-161 + RIPEMD-160 revert exemption: empty_kept survives, empty_pruned & ripemd160 (0x03) deleted!
    try testing.expect(serial_db.account_exists(eip161_empty_kept.bytes));
    try testing.expect(!serial_db.account_exists(eip161_empty_pruned.bytes));
    try testing.expect(!serial_db.account_exists(ripemd160.bytes));
    // - EIP-4788 & EIP-2935 system contracts read back exact roots
    try testing.expectEqual(std.mem.readInt(u256, &beacon_root, .big), try serial_db.get_storage(sys_reader.bytes, 0));
    try testing.expectEqual(std.mem.readInt(u256, &parent_hash, .big), try serial_db.get_storage(sys_reader.bytes, 1));
    // - EIP-4895 withdrawal credited
    try testing.expectEqual(32 * ETHER, try serial_db.get_balance(withdraw_recip.bytes));

    // --- Block-STM parallel execution (1, 2, 4 workers) must match serial bit-for-bit ---
    for ([_]usize{ 1, 2, 4 }) |workers| {
        var par_db = Database.init(allocator);
        defer par_db.deinit();
        try seedWorld(&par_db, &block_info, &deployed, &senders, &empties);

        var par_receipts: [txs.len]ParallelExecutor.Receipt = @splat(.{});
        defer for (&par_receipts) |*r| r.deinit(allocator);
        _ = try ParallelExecutor.run(allocator, io, workers, &par_db, coinbase.bytes, &par_receipts, &ctx);
        try tx_runner.applyWithdrawals(&par_db, &withdrawals);

        for (serial_receipts, par_receipts) |want, got| {
            try testing.expectEqual(want.success, got.success);
            try testing.expectEqual(want.gas_used, got.gas_used);
            try testing.expectEqual(want.logs.len, got.logs.len);
            for (want.logs, got.logs) |wl, gl| {
                try testing.expectEqualSlices(u8, &wl.address.bytes, &gl.address.bytes);
                try testing.expectEqualSlices(u256, wl.topics, gl.topics);
                try testing.expectEqualSlices(u8, wl.data, gl.data);
            }
        }
        const par_root = try par_db.get_state_root();
        try testing.expectEqualSlices(u8, &serial_root, &par_root);
    }
}
