//! End-to-end tests of the Arbitrum host: real EVM bytecode calling the eight ArbOS
//! precompiles through CALL and STATICCALL, direct precompile transactions, the
//! retryable lifecycle, and L1-originated transaction types.
const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const host_mod = @import("host.zig");

const testing = std.testing;
const arb = evm.layer2.arbitrum;
const chain_config = arb.chain_config;
const sys = arb.precompiles_sys;
const ops = arb.precompiles_ops;
const table = arb.precompiles_table;
const abi = arb.abi;
const ArbOsState = arb.ArbOsState;
const Address = primitives.Address;
const Database = evm.Database;
const Host = host_mod.Host;
const Outcome = host_mod.Outcome;
const Transaction = host_mod.Transaction;

const ETHER: u256 = 1_000_000_000_000_000_000;
const ZERO32: [32]u8 = @splat(0);
const POSTER: u256 = 0xA4B000000000000000000073657175656e636572;

/// CALLDATACOPY(0, 0, CALLDATASIZE); CALL or STATICCALL(GAS, target, 0, CALLDATASIZE, 0, 32);
/// SSTORE(0, success); SSTORE(1, MLOAD(0)); SSTORE(2, RETURNDATASIZE); STOP.
fn forwarder(target: u8, static: bool) [33]u8 {
    const call = if (static)
        [_]u8{ 0x60, 0x20, 0x60, 0x00, 0x36, 0x60, 0x00, 0x60, target, 0x5a, 0xfa, 0x5b, 0x5b }
    else
        [_]u8{ 0x60, 0x20, 0x60, 0x00, 0x36, 0x60, 0x00, 0x60, 0x00, 0x60, target, 0x5a, 0xf1 };
    return [_]u8{ 0x36, 0x60, 0x00, 0x60, 0x00, 0x37 } ++ call ++
        [_]u8{ 0x60, 0x00, 0x55, 0x60, 0x00, 0x51, 0x60, 0x01, 0x55, 0x3d, 0x60, 0x02, 0x55, 0x00 };
}

test "EVM bytecode reaches all eight ArbOS precompiles through CALL and STATICCALL" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    var arbos = ArbOsState.init(testing.allocator, arb.ArbitrumConfig.ARBITRUM_ONE);
    defer arbos.deinit();
    arbos.network_fee_account = Address.fromU256(0xFEE);
    arbos.l2_block_number = 777;
    const registered = Address.fromU256(0xDEADBEEF);
    _ = try arbos.registerAddress(registered);
    var host = Host.init(testing.allocator, &db, &arbos);
    defer host.deinit();

    const sender = Address.fromU256(0xA11CE);
    const funded = Address.fromU256(0xB0B);
    const contract = Address.fromU256(0xC0DE);
    try db.set_account(sender.bytes, .{ .balance = ETHER, .code_hash = ZERO32, .storage_root = ZERO32, .nonce = 0 });
    try db.set_account(funded.bytes, .{ .balance = 4_242, .code_hash = ZERO32, .storage_root = ZERO32, .nonce = 0 });

    const Case = struct { target: u8, selector: [4]u8, args: []const u256 = &.{}, word: ?u256, size: u256 = 32 };
    const cases = [_]Case{
        .{ .target = 0x64, .selector = sys.SEL_ARB_BLOCK_NUMBER, .word = 777 },
        .{ .target = 0x64, .selector = sys.SEL_ARB_CHAIN_ID, .word = 42_161 },
        .{ .target = 0x64, .selector = sys.SEL_ARBOS_VERSION, .word = 95 },
        .{ .target = 0x64, .selector = sys.SEL_IS_TOP_LEVEL_CALL, .word = 1 },
        .{ .target = 0x64, .selector = sys.SEL_WAS_MY_CALLERS_ADDR_ALIASED, .word = 0 },
        .{ .target = 0x65, .selector = sys.SEL_GET_BALANCE, .args = &.{0xB0B}, .word = 4_242 },
        .{ .target = 0x66, .selector = table.SEL_SIZE, .word = 1 },
        .{ .target = 0x66, .selector = table.SEL_LOOKUP_INDEX, .args = &.{0}, .word = 0xDEADBEEF },
        .{ .target = 0x66, .selector = table.SEL_ADDRESS_EXISTS, .args = &.{0xDEADBEEF}, .word = 1 },
        .{ .target = 0x69, .selector = sys.SEL_BURN_ARB_GAS, .args = &.{1_000}, .word = null, .size = 0 },
        .{ .target = 0x6c, .selector = ops.SEL_GET_MIN_GAS_PRICE, .word = 10_000_000 },
        .{ .target = 0x6c, .selector = ops.SEL_GET_L1_BASE_FEE_EST, .word = 20_000_000_000 },
        .{ .target = 0x6c, .selector = ops.SEL_GET_PRICES_IN_WEI, .word = 20_000_000_000 * 16 * 140, .size = 192 },
        .{ .target = 0x6d, .selector = ops.SEL_GET_DEFAULT_AGGREGATOR, .word = POSTER },
        .{ .target = 0x6e, .selector = ops.SEL_GET_LIFETIME, .word = 604_800 },
        .{ .target = 0x6f, .selector = sys.SEL_GET_STATS, .word = 777, .size = 192 },
    };
    var nonce: u64 = 0;
    for (cases) |case| {
        for ([_]bool{ false, true }) |static| {
            const code = forwarder(case.target, static);
            try db.set_account(contract.bytes, .{
                .balance = 0,
                .code_hash = try db.set_code(&code),
                .storage_root = ZERO32,
                .nonce = 1,
            });
            const input = try abi.encodeCall(testing.allocator, case.selector, case.args);
            defer testing.allocator.free(input);
            const result = try host.execute(.{
                .sender = sender,
                .to = contract,
                .input = input,
                .gas_limit = 300_000,
                .max_fee_per_gas = arbos.l2_base_fee,
                .nonce = nonce,
            });
            nonce += 1;
            try testing.expectEqual(Outcome.success, result.outcome);
            try testing.expectEqual(@as(u256, 1), try db.get_storage(contract.bytes, 0));
            if (case.word) |word| try testing.expectEqual(word, try db.get_storage(contract.bytes, 1));
            try testing.expectEqual(case.size, try db.get_storage(contract.bytes, 2));
        }
    }

    // A contract cannot change ArbOS state through a precompile: `Evm` does not tell the
    // precompile who its caller is, so the nested call fails and nothing moves.
    const writes = [_]Case{
        .{ .target = 0x64, .selector = sys.SEL_WITHDRAW_ETH, .args = &.{0xB0B}, .word = null },
        .{ .target = 0x66, .selector = table.SEL_REGISTER, .args = &.{0x1234}, .word = null },
        .{ .target = 0x6e, .selector = ops.SEL_REDEEM, .args = &.{7}, .word = null },
    };
    for (writes) |case| {
        const code = forwarder(case.target, false);
        try db.set_account(contract.bytes, .{
            .balance = 0,
            .code_hash = try db.set_code(&code),
            .storage_root = ZERO32,
            .nonce = 1,
        });
        const input = try abi.encodeCall(testing.allocator, case.selector, case.args);
        defer testing.allocator.free(input);
        const result = try host.execute(.{
            .sender = sender,
            .to = contract,
            .input = input,
            // A failed precompile call consumes the 63/64 it was given; the remaining
            // 1/64 must still pay for the three SSTOREs.
            .gas_limit = 3_000_000,
            .max_fee_per_gas = arbos.l2_base_fee,
            .nonce = nonce,
        });
        nonce += 1;
        try testing.expectEqual(Outcome.success, result.outcome);
        try testing.expectEqual(@as(u256, 0), try db.get_storage(contract.bytes, 0));
    }
    try testing.expectEqual(@as(usize, 0), arbos.l2_to_l1_sends.items.len);
    try testing.expectEqual(@as(u64, 1), arbos.addressTableSize());
    try testing.expectEqual(@as(usize, 0), db.snapshot_depth());
}

test "direct ArbSys.withdrawEth burns the value and emits L2ToL1Tx; register writes the table" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    var arbos = ArbOsState.init(testing.allocator, arb.ArbitrumConfig.ARBITRUM_SEPOLIA);
    defer arbos.deinit();
    arbos.network_fee_account = Address.fromU256(0xFEE);
    var host = Host.init(testing.allocator, &db, &arbos);
    defer host.deinit();
    const sender = Address.fromU256(0xA11CE);
    const l1_dest = Address.fromU256(0xD057);
    try db.set_account(sender.bytes, .{
        .balance = 3 * ETHER,
        .code_hash = ZERO32,
        .storage_root = ZERO32,
        .nonce = 0,
    });
    const price = arbos.l2_base_fee;

    const withdraw = try abi.encodeCall(testing.allocator, sys.SEL_WITHDRAW_ETH, &.{l1_dest.toU256()});
    defer testing.allocator.free(withdraw);
    const result = try host.execute(.{
        .sender = sender,
        .to = chain_config.ARBSYS_ADDRESS,
        .value = ETHER,
        .input = withdraw,
        .gas_limit = 100_000,
        .max_fee_per_gas = price,
    });
    try testing.expectEqual(Outcome.success, result.outcome);
    // 21000 + calldata + the precompile's 6875 gas (state write, log, three indexed topics).
    try testing.expect(result.gas_used > 21_000 + 6_875 and result.gas_used < 100_000);
    try testing.expectEqual(@as(u256, 0), try db.get_balance(chain_config.ARBSYS_ADDRESS.bytes));
    try testing.expectEqual(3 * ETHER - ETHER - price * result.gas_used, try db.get_balance(sender.bytes));
    try testing.expectEqual(@as(usize, 1), arbos.l2_to_l1_sends.items.len);
    const send = arbos.l2_to_l1_sends.items[0];
    try testing.expect(send.caller.equals(sender));
    try testing.expect(send.destination.equals(l1_dest));
    try testing.expectEqual(ETHER, send.callvalue);
    try testing.expectEqual(@as(usize, 1), host.logs.items.len);
    const log = host.logs.items[0];
    try testing.expect(log.address.equals(chain_config.ARBSYS_ADDRESS));
    try testing.expectEqual(sys.TOPIC_L2_TO_L1_TX, log.topics[0]);
    try testing.expectEqual(l1_dest.toU256(), log.topics[1]);
    try testing.expectEqual(abi.bytes32ToU256(send.leaf_hash), log.topics[2]);
    try testing.expectEqual(ETHER, abi.readWord(log.data, 4).?);

    const register = try abi.encodeCall(testing.allocator, table.SEL_REGISTER, &.{0x1234});
    defer testing.allocator.free(register);
    const registered = try host.execute(.{
        .sender = sender,
        .to = chain_config.ARB_ADDRESS_TABLE_ADDRESS,
        .input = register,
        .gas_limit = 100_000,
        .max_fee_per_gas = price,
        .nonce = 1,
    });
    try testing.expectEqual(Outcome.success, registered.outcome);
    try testing.expectEqual(@as(u64, 0), arbos.lookupAddress(Address.fromU256(0x1234)).?);

    // An unknown selector fails the call: the value comes back, no send is recorded.
    const before = try db.get_balance(sender.bytes);
    const failed = try host.execute(.{
        .sender = sender,
        .to = chain_config.ARBSYS_ADDRESS,
        .value = ETHER,
        .input = &.{ 0xde, 0xad, 0xbe, 0xef },
        .gas_limit = 100_000,
        .max_fee_per_gas = price,
        .nonce = 2,
    });
    try testing.expectEqual(Outcome.halt, failed.outcome);
    try testing.expectEqual(@as(u64, 100_000), failed.gas_used);
    try testing.expectEqual(before - price * 100_000, try db.get_balance(sender.bytes));
    try testing.expectEqual(@as(usize, 1), arbos.l2_to_l1_sends.items.len);
    try testing.expectEqual(@as(usize, 0), host.logs.items.len);
}

test "retryable lifecycle: submit, auto-redeem, failed retry, manual redeem, cancel" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    var arbos = ArbOsState.init(testing.allocator, arb.ArbitrumConfig.ARBITRUM_ONE);
    defer arbos.deinit();
    const network = Address.fromU256(0xFEE);
    arbos.network_fee_account = network;
    var host = Host.init(testing.allocator, &db, &arbos);
    defer host.deinit();
    const price = arbos.l2_base_fee;
    const submission_fee: u256 = 1_400 * arbos.l1_base_fee_estimate;

    // CALLVALUE PUSH1 0 SSTORE STOP: 21000 + 2 + 3 + 22100 gas.
    const good = [_]u8{ 0x34, 0x60, 0x00, 0x55, 0x00 };
    const target = Address.fromU256(0xC0DE);
    try db.set_account(target.bytes, .{
        .balance = 0,
        .code_hash = try db.set_code(&good),
        .storage_root = ZERO32,
        .nonce = 1,
    });
    const l1_sender = chain_config.applyL1ToL2Alias(Address.fromU256(0x1111));
    const beneficiary = Address.fromU256(0xBEEF);
    const refund_to = Address.fromU256(0xCAFE);

    // 1. Submission with gas: the ticket is created and redeemed in the same call.
    const first: [32]u8 = @splat(0x11);
    const submit = Transaction{
        .arb_type = .submit_retryable,
        .sender = l1_sender,
        .to = target,
        .value = 500,
        .gas_limit = 100_000,
        .max_fee_per_gas = price,
        .ticket_id = first,
        .deposit_value = ETHER,
        .max_submission_fee = 2 * submission_fee,
        .beneficiary = beneficiary,
        .refund_to = refund_to,
    };
    const submitted = try host.execute(submit);
    try testing.expectEqual(Outcome.success, submitted.outcome);
    try testing.expectEqual(@as(u32, 1), submitted.retries_succeeded);
    try testing.expectEqual(@as(u256, 500), try db.get_storage(target.bytes, 0));
    try testing.expectEqual(@as(u256, 500), try db.get_balance(target.bytes));
    try testing.expect(arbos.getActiveTicket(first) == null);
    try testing.expectEqual(@as(u256, 0), try db.get_balance(chain_config.retryableEscrowAddress(first).bytes));
    try testing.expectEqual(ETHER - 2 * submission_fee - 500 - price * 100_000, try db.get_balance(l1_sender.bytes));
    try testing.expectEqual(submission_fee + price * 43_105, try db.get_balance(network.bytes));
    try testing.expectEqual(submission_fee + price * (100_000 - 43_105), try db.get_balance(refund_to.bytes));
    try testing.expectEqual(@as(usize, 2), host.logs.items.len);
    try testing.expectEqual(ops.TOPIC_TICKET_CREATED, host.logs.items[0].topics[0]);
    try testing.expectEqual(ops.TOPIC_REDEEM_SCHEDULED, host.logs.items[1].topics[0]);

    // A submission whose fee cap is under the submission fee halts and keeps the deposit.
    var cheap = submit;
    cheap.ticket_id = @splat(0x12);
    cheap.max_submission_fee = submission_fee - 1;
    const sender_before = try db.get_balance(l1_sender.bytes);
    try testing.expectEqual(Outcome.halt, (try host.execute(cheap)).outcome);
    try testing.expectEqual(sender_before + ETHER, try db.get_balance(l1_sender.bytes));
    try testing.expect(arbos.getActiveTicket(cheap.ticket_id) == null);

    // 2. The auto-redeem fails (INVALID): the ticket and its escrowed value survive.
    const bad = [_]u8{0xfe};
    const flaky = Address.fromU256(0xF1A2);
    try db.set_account(flaky.bytes, .{
        .balance = 0,
        .code_hash = try db.set_code(&bad),
        .storage_root = ZERO32,
        .nonce = 1,
    });
    const second: [32]u8 = @splat(0x22);
    var retried = submit;
    retried.ticket_id = second;
    retried.to = flaky;
    retried.deposit_value = 0;
    const failing = try host.execute(retried);
    try testing.expectEqual(Outcome.success, failing.outcome);
    try testing.expectEqual(@as(u32, 1), failing.retries);
    try testing.expectEqual(@as(u32, 0), failing.retries_succeeded);
    try testing.expect(arbos.getActiveTicket(second) != null);
    try testing.expectEqual(@as(u256, 500), try db.get_balance(chain_config.retryableEscrowAddress(second).bytes));
    try testing.expectEqual(@as(u256, 0), try db.get_balance(flaky.bytes));

    // 3. Once the target works, anyone redeems through ArbRetryableTx.redeem. The redeem
    // call donates its remaining gas to the retry and is refunded what the retry leaves.
    try db.set_account(flaky.bytes, .{
        .balance = 0,
        .code_hash = try db.set_code(&good),
        .storage_root = ZERO32,
        .nonce = 1,
    });
    const redeemer = Address.fromU256(0x4EDE);
    try db.set_account(redeemer.bytes, .{ .balance = ETHER, .code_hash = ZERO32, .storage_root = ZERO32, .nonce = 0 });
    const redeem = try abi.encodeCall(testing.allocator, ops.SEL_REDEEM, &.{abi.bytes32ToU256(second)});
    defer testing.allocator.free(redeem);
    const redeemed = try host.execute(.{
        .sender = redeemer,
        .to = chain_config.ARB_RETRYABLE_TX_ADDRESS,
        .input = redeem,
        .gas_limit = 200_000,
        .max_fee_per_gas = price,
    });
    try testing.expectEqual(Outcome.success, redeemed.outcome);
    try testing.expectEqual(@as(u64, 200_000), redeemed.gas_used);
    try testing.expectEqual(@as(u32, 1), redeemed.retries_succeeded);
    try testing.expectEqual(@as(u256, 500), try db.get_storage(flaky.bytes, 0));
    try testing.expect(arbos.getActiveTicket(second) == null);
    const redeem_cost = ETHER - try db.get_balance(redeemer.bytes);
    try testing.expect(redeem_cost > price * 43_105 and redeem_cost < price * 200_000);

    // 4. A ticket submitted without gas is not redeemed; its beneficiary cancels it and
    // receives the escrowed value.
    const third: [32]u8 = @splat(0x33);
    var parked = submit;
    parked.ticket_id = third;
    parked.gas_limit = 0;
    parked.deposit_value = 0;
    const waiting = try host.execute(parked);
    try testing.expectEqual(@as(u32, 0), waiting.retries);
    try testing.expect(arbos.getActiveTicket(third) != null);
    try db.set_account(beneficiary.bytes, .{
        .balance = ETHER,
        .code_hash = ZERO32,
        .storage_root = ZERO32,
        .nonce = 0,
    });
    const cancel = try abi.encodeCall(testing.allocator, ops.SEL_CANCEL, &.{abi.bytes32ToU256(third)});
    defer testing.allocator.free(cancel);
    // Only the beneficiary may cancel.
    const stranger = try host.execute(.{
        .sender = redeemer,
        .to = chain_config.ARB_RETRYABLE_TX_ADDRESS,
        .input = cancel,
        .gas_limit = 100_000,
        .max_fee_per_gas = price,
        .nonce = 1,
    });
    try testing.expectEqual(Outcome.halt, stranger.outcome);
    try testing.expect(arbos.getActiveTicket(third) != null);
    const cancelled = try host.execute(.{
        .sender = beneficiary,
        .to = chain_config.ARB_RETRYABLE_TX_ADDRESS,
        .input = cancel,
        .gas_limit = 100_000,
        .max_fee_per_gas = price,
    });
    try testing.expectEqual(Outcome.success, cancelled.outcome);
    try testing.expect(arbos.getActiveTicket(third) == null);
    try testing.expectEqual(@as(u256, 0), try db.get_balance(chain_config.retryableEscrowAddress(third).bytes));
    try testing.expectEqual(ETHER + 500 - price * cancelled.gas_used, try db.get_balance(beneficiary.bytes));
    try testing.expectEqual(@as(usize, 0), db.snapshot_depth());
}

test "deposit, contract and internal transactions: mint, sender aliasing, startBlock" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    var arbos = ArbOsState.init(testing.allocator, arb.ArbitrumConfig.ARBITRUM_NOVA);
    defer arbos.deinit();
    arbos.network_fee_account = Address.fromU256(0xFEE);
    var host = Host.init(testing.allocator, &db, &arbos);
    defer host.deinit();
    const price = arbos.l2_base_fee;

    // Deposit: no gas, no nonce, the value lands on `to`.
    const l1_user = Address.fromU256(0x1111);
    const recipient = Address.fromU256(0x2222);
    const minted = try host.execute(.{ .arb_type = .deposit, .sender = l1_user, .to = recipient, .value = 2 * ETHER });
    try testing.expectEqual(Outcome.success, minted.outcome);
    try testing.expectEqual(@as(u64, 0), minted.gas_used);
    try testing.expectEqual(2 * ETHER, try db.get_balance(recipient.bytes));
    try testing.expectEqual(@as(u256, 0), try db.get_balance(l1_user.bytes));
    try testing.expectEqual(@as(u64, 0), try db.get_nonce(l1_user.bytes));

    // A contract transaction's sender is an aliased L1 contract: ArbSys reports the
    // aliasing and recovers the L1 address.
    const l1_contract = Address.fromU256(0x72Ce9c846789fdB6fC1f34aC4AD25Dd9ef7031ef);
    const aliased = chain_config.applyL1ToL2Alias(l1_contract);
    _ = try host.execute(.{ .arb_type = .deposit, .sender = l1_user, .to = aliased, .value = ETHER });
    const contract = Address.fromU256(0xC0DE);
    const code = forwarder(0x64, true);
    try db.set_account(contract.bytes, .{
        .balance = 0,
        .code_hash = try db.set_code(&code),
        .storage_root = ZERO32,
        .nonce = 1,
    });
    const expectations = [_]struct { selector: [4]u8, word: u256 }{
        .{ .selector = sys.SEL_WAS_MY_CALLERS_ADDR_ALIASED, .word = 1 },
        .{ .selector = sys.SEL_MY_CALLERS_ADDR_WITHOUT_ALIAS, .word = l1_contract.toU256() },
    };
    for (expectations) |expected| {
        const result = try host.execute(.{
            .arb_type = .contract,
            .sender = aliased,
            .to = contract,
            .input = &expected.selector,
            .gas_limit = 200_000,
            .max_fee_per_gas = price,
        });
        try testing.expectEqual(Outcome.success, result.outcome);
        try testing.expectEqual(@as(u64, 0), result.poster_gas);
        try testing.expectEqual(@as(u256, 1), try db.get_storage(contract.bytes, 0));
        try testing.expectEqual(expected.word, try db.get_storage(contract.bytes, 1));
    }
    // An unsigned transaction checks its nonce; the two contract transactions used 0 and 1.
    const unsigned = Transaction{
        .arb_type = .unsigned,
        .sender = aliased,
        .to = recipient,
        .value = 1,
        .gas_limit = 21_000,
        .max_fee_per_gas = price,
        .nonce = 1,
    };
    try testing.expectError(error.NonceTooLow, host.execute(unsigned));
    var next = unsigned;
    next.nonce = 2;
    try testing.expectEqual(@as(u64, 21_000), (try host.execute(next)).gas_used);

    // Internal startBlock: only ArbOS may send it. It advances the block numbers and
    // time, and drains the gas backlog at the speed limit.
    const start = try abi.encodeCall(testing.allocator, abi.selector("startBlock(uint256,uint64,uint64,uint64)"), &.{
        0,
        900,
        55,
        12,
    });
    defer testing.allocator.free(start);
    try testing.expectError(error.InternalTxNotFromArbOs, host.execute(.{
        .arb_type = .internal,
        .sender = l1_user,
        .input = start,
    }));
    const timestamp = arbos.timestamp;
    try testing.expect(arbos.gas_backlog > 0);
    _ = try host.execute(.{ .arb_type = .internal, .sender = chain_config.ARBOS_ADDRESS, .input = start });
    try testing.expectEqual(@as(u64, 900), arbos.l1_block_number);
    try testing.expectEqual(@as(u64, 55), arbos.l2_block_number);
    try testing.expectEqual(timestamp + 12, arbos.timestamp);
    try testing.expectEqual(@as(u64, 0), arbos.gas_backlog);
    try testing.expectEqual(arbos.min_l2_base_fee, arbos.l2_base_fee);
    try testing.expectError(error.UnsupportedInternalTx, host.execute(.{
        .arb_type = .internal,
        .sender = chain_config.ARBOS_ADDRESS,
        .input = &.{ 1, 2, 3, 4 },
    }));
}
