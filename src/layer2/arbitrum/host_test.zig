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

    // Nested contract calls (depth > 0) now receive real caller, value, and static context:
    // - STATICCALL into stateful ArbOS methods MUST fail (write protection).
    // - CALL into ArbAddressTable.register succeeds and updates ArbOsState.
    // - CALL with value into ArbSys.withdrawEth burns ETH and records send.caller == contract.
    // - CALL with non-zero value into non-payable ArbAddressTable.register MUST fail.
    const static_writes = [_]Case{
        .{ .target = 0x64, .selector = sys.SEL_WITHDRAW_ETH, .args = &.{0xB0B}, .word = null },
        .{ .target = 0x66, .selector = table.SEL_REGISTER, .args = &.{0x1234}, .word = null },
        .{ .target = 0x6e, .selector = ops.SEL_REDEEM, .args = &.{7}, .word = null },
    };
    for (static_writes) |case| {
        const code = forwarder(case.target, true);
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

    // Mutable nested CALL into ArbAddressTable.register(0x1234) succeeds at depth > 0!
    {
        const code = forwarder(0x66, false);
        try db.set_account(contract.bytes, .{
            .balance = 0,
            .code_hash = try db.set_code(&code),
            .storage_root = ZERO32,
            .nonce = 1,
        });
        const input = try abi.encodeCall(testing.allocator, table.SEL_REGISTER, &.{0x1234});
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
        try testing.expectEqual(@as(u256, 1), try db.get_storage(contract.bytes, 1));
        try testing.expectEqual(@as(u64, 2), arbos.addressTableSize());
        try testing.expectEqual(@as(u64, 1), arbos.lookupAddress(Address.fromU256(0x1234)).?);
    }

    // Nested CALL with CALLVALUE forwarded into ArbSys.withdrawEth(0xB0B) burns value and sets caller == contract.
    // CALLDATACOPY(0, 0, CALLDATASIZE); CALL(GAS, target, CALLVALUE, 0, CALLDATASIZE, 0, 32); SSTORE(0, ok); STOP.
    const payable_forwarder = struct {
        fn build(target: u8) [23]u8 {
            return .{
                0x36, 0x60, 0x00, 0x60,   0x00, 0x37,
                0x60, 0x20, 0x60, 0x00,   0x36, 0x60,
                0x00, 0x34, 0x60, target, 0x5a, 0xf1,
                0x60, 0x00, 0x55, 0x00,   0x00,
            };
        }
    };
    {
        const code = payable_forwarder.build(0x64);
        try db.set_account(contract.bytes, .{
            .balance = 0,
            .code_hash = try db.set_code(&code),
            .storage_root = ZERO32,
            .nonce = 1,
        });
        const input = try abi.encodeCall(testing.allocator, sys.SEL_WITHDRAW_ETH, &.{0xB0B});
        defer testing.allocator.free(input);
        const result = try host.execute(.{
            .sender = sender,
            .to = contract,
            .value = 1_000,
            .input = input,
            .gas_limit = 300_000,
            .max_fee_per_gas = arbos.l2_base_fee,
            .nonce = nonce,
        });
        nonce += 1;
        try testing.expectEqual(Outcome.success, result.outcome);
        try testing.expectEqual(@as(u256, 1), try db.get_storage(contract.bytes, 0));
        try testing.expectEqual(@as(usize, 1), arbos.l2_to_l1_sends.items.len);
        try testing.expect(arbos.l2_to_l1_sends.items[0].caller.equals(contract));
        try testing.expectEqual(@as(u256, 1_000), arbos.l2_to_l1_sends.items[0].callvalue);
        try testing.expectEqual(@as(u256, 0), try db.get_balance(chain_config.ARBSYS_ADDRESS.bytes));
    }

    // Nested CALL with value > 0 into non-payable ArbAddressTable MUST fail and keep value on contract.
    {
        const code = payable_forwarder.build(0x66);
        try db.set_account(contract.bytes, .{
            .balance = 0,
            .code_hash = try db.set_code(&code),
            .storage_root = ZERO32,
            .nonce = 1,
        });
        const input = try abi.encodeCall(testing.allocator, table.SEL_REGISTER, &.{0x9999});
        defer testing.allocator.free(input);
        const result = try host.execute(.{
            .sender = sender,
            .to = contract,
            .value = 77,
            .input = input,
            .gas_limit = 3_000_000,
            .max_fee_per_gas = arbos.l2_base_fee,
            .nonce = nonce,
        });
        nonce += 1;
        try testing.expectEqual(Outcome.success, result.outcome);
        try testing.expectEqual(@as(u256, 0), try db.get_storage(contract.bytes, 0));
        try testing.expect(!arbos.addressExists(Address.fromU256(0x9999)));
        try testing.expectEqual(@as(u256, 77), try db.get_balance(contract.bytes));
    }
    try testing.expectEqual(@as(usize, 0), db.snapshot_depth());
}

test "Arbitrum nested subcall revert rolls back ArbOsState, submitRetryable honors min base fee, EIP-7623 floor after refund, EIP-3607" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    var arbos = ArbOsState.init(testing.allocator, arb.ArbitrumConfig.ARBITRUM_ONE);
    defer arbos.deinit();
    arbos.network_fee_account = Address.fromU256(0xFEE);
    var host = Host.init(testing.allocator, &db, &arbos);
    defer host.deinit();

    const sender = Address.fromU256(0xA11CE);
    const parent = Address.fromU256(0xC100);
    const child = Address.fromU256(0xC200);
    try db.set_account(sender.bytes, .{ .balance = 10 * ETHER, .code_hash = ZERO32, .storage_root = ZERO32, .nonce = 0 });

    // Child registers address from calldata into ArbAddressTable (0x66), then REVERT(0, 0).
    // CALLDATACOPY(0, 0, CALLDATASIZE); CALL(GAS, 0x66, 0, 0, CALLDATASIZE, 0, 32); POP; REVERT(0, 0).
    const child_code = [_]u8{
        0x36, 0x60, 0x00, 0x60, 0x00, 0x37,
        0x60, 0x20, 0x60, 0x00, 0x36, 0x60,
        0x00, 0x60, 0x00, 0x60, 0x66, 0x5a,
        0xf1, 0x50, 0x5f, 0x5f, 0xfd,
    };
    try db.set_account(child.bytes, .{ .balance = 0, .code_hash = try db.set_code(&child_code), .storage_root = ZERO32, .nonce = 1 });

    // Parent forwards calldata to child (0xC200), catches revert, stores ok in slot 0, and checks
    // ArbAddressTable.size() in slot 1 (must still be 0 inside the SAME transaction!).
    // CALLDATACOPY(0, 0, CALLDATASIZE); CALL(GAS, 0xC200, 0, 0, CALLDATASIZE, 0, 0); SSTORE(0, ok);
    // MSTORE(0, SEL_SIZE << 224); STATICCALL(GAS, 0x66, 0, 4, 0, 32); POP; SSTORE(1, MLOAD(0)); STOP.
    const sel_size = table.SEL_SIZE;
    const parent_code = [_]u8{
        0x36, 0x60,        0x00,        0x60,        0x00,        0x37,
        0x5f, 0x5f,        0x36,        0x5f,        0x5f,        0x61,
        0xc2, 0x00,        0x5a,        0xf1,        0x5f,        0x55,
        0x63, sel_size[0], sel_size[1], sel_size[2], sel_size[3], 0x60,
        0xe0, 0x1b,        0x5f,        0x52,        0x60,        0x20,
        0x5f, 0x60,        0x04,        0x5f,        0x60,        0x66,
        0x5a, 0xfa,        0x50,        0x5f,        0x51,        0x60,
        0x01, 0x55,        0x00,
    };
    try db.set_account(parent.bytes, .{ .balance = 0, .code_hash = try db.set_code(&parent_code), .storage_root = ZERO32, .nonce = 1 });

    const reg_input = try abi.encodeCall(testing.allocator, table.SEL_REGISTER, &.{0x5555});
    defer testing.allocator.free(reg_input);
    const sub_res = try host.execute(.{
        .sender = sender,
        .to = parent,
        .input = reg_input,
        .gas_limit = 500_000,
        .max_fee_per_gas = arbos.l2_base_fee,
        .nonce = 0,
    });
    try testing.expectEqual(Outcome.success, sub_res.outcome);
    try testing.expectEqual(@as(u256, 0), try db.get_storage(parent.bytes, 0)); // child reverted
    try testing.expectEqual(@as(u256, 0), try db.get_storage(parent.bytes, 1)); // ArbOsState rolled back BEFORE parent read!
    try testing.expectEqual(@as(u64, 0), arbos.addressTableSize());
    try testing.expect(!arbos.addressExists(Address.fromU256(0x5555)));

    // 2. EIP-3607: signed user tx from a contract address MUST fail with SenderHasCode.
    try db.set_account(parent.bytes, .{ .balance = ETHER, .code_hash = try db.set_code(&parent_code), .storage_root = ZERO32, .nonce = 1 });
    try testing.expectError(error.SenderHasCode, host.execute(.{
        .sender = parent,
        .to = sender,
        .gas_limit = 50_000,
        .max_fee_per_gas = arbos.l2_base_fee,
        .nonce = 1,
    }));

    // 3. submitRetryable uses @max(l2_base_fee, min_l2_base_fee) matching retry().
    arbos.l2_base_fee = arbos.min_l2_base_fee / 2;
    const floor_price = arbos.min_l2_base_fee;
    const tid: [32]u8 = @splat(0x88);
    const sub_fee: u256 = 1_400 * arbos.l1_base_fee_estimate;
    const l1_sender = chain_config.applyL1ToL2Alias(Address.fromU256(0x4444));
    const refund_to = Address.fromU256(0x5555);
    const net_before = try db.get_balance(arbos.network_fee_account.bytes);
    const retry_out = try host.execute(.{
        .arb_type = .submit_retryable,
        .sender = l1_sender,
        .to = sender,
        .value = 10,
        .gas_limit = 50_000,
        .max_fee_per_gas = floor_price,
        .ticket_id = tid,
        .deposit_value = ETHER,
        .max_submission_fee = sub_fee,
        .refund_to = refund_to,
    });
    try testing.expectEqual(Outcome.success, retry_out.outcome);
    try testing.expectEqual(@as(u32, 1), retry_out.retries_succeeded);
    // Exact wei conservation at min_l2_base_fee floor (no over-refund from network fee account).
    try testing.expectEqual(floor_price * (50_000 - 21_000), try db.get_balance(refund_to.bytes));
    try testing.expectEqual(net_before + sub_fee + floor_price * 21_000, try db.get_balance(arbos.network_fee_account.bytes));

    // 4. EIP-7623 calldata floor applies AFTER EIP-3529 refund on ArbOS 40 (Prague).
    var p_db = Database.init(testing.allocator);
    defer p_db.deinit();
    var p_arbos = ArbOsState.init(testing.allocator, .{ .chain = .arbitrum_one, .arbos_version = .arbos_40_callisto });
    defer p_arbos.deinit();
    p_arbos.network_fee_account = Address.fromU256(0xFEE);
    var p_host = Host.init(testing.allocator, &p_db, &p_arbos);
    defer p_host.deinit();
    try p_db.set_account(sender.bytes, .{ .balance = ETHER, .code_hash = ZERO32, .storage_root = ZERO32, .nonce = 0 });
    const clearer = Address.fromU256(0xC300);
    // SSTORE(0, 0); STOP -> triggers 4800 gas EIP-3529 refund!
    const clear_code = [_]u8{ 0x5f, 0x5f, 0x55, 0x00 };
    try p_db.set_account(clearer.bytes, .{ .balance = 0, .code_hash = try p_db.set_code(&clear_code), .storage_root = ZERO32, .nonce = 1 });
    try p_db.set_storage(clearer.bytes, 0, 1);
    const big_nonzero: [640]u8 = @splat(0xff); // 640 * 4 = 2560 tokens -> floor = 21000 + 2560*10 = 46600; intrinsic = 21000 + 10240 = 31240
    const floor_res = try p_host.execute(.{
        .sender = sender,
        .to = clearer,
        .input = &big_nonzero,
        .gas_limit = 100_000,
        .max_fee_per_gas = p_arbos.l2_base_fee,
        .nonce = 0,
    });
    try testing.expectEqual(Outcome.success, floor_res.outcome);
    // Even after the 4800 SSTORE refund, gas_used must never drop below EIP-7623 floor (46600).
    try testing.expect(floor_res.gas_used >= 46_600);
    try testing.expectEqual(@as(usize, 0), p_db.snapshot_depth());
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

test "E2E multi-block Arbitrum congestion pricing, retryable + ArbSys.sendTxToL1, and atomic rollback" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    var arbos = ArbOsState.init(testing.allocator, arb.ArbitrumConfig.ARBITRUM_ONE);
    defer arbos.deinit();
    arbos.network_fee_account = Address.fromU256(0xFEE);
    // Use a modest speed limit & tolerance so a few high-gas blocks trigger congestion pricing.
    arbos.speed_limit_per_second = 100_000;
    arbos.backlog_tolerance = 1;
    arbos.pricing_inertia = 2;
    arbos.l2_base_fee = arbos.min_l2_base_fee;
    var host = Host.init(testing.allocator, &db, &arbos);
    defer host.deinit();

    const sender = Address.fromU256(0xA11CE);
    const l1_dest = Address.fromU256(0xD057);
    try db.set_account(
        sender.bytes,
        .{ .balance = 10 * ETHER, .code_hash = ZERO32, .storage_root = ZERO32, .nonce = 0 },
    );

    // Contract that burns ~300,000 gas via ArbosTest.burnArbGas(300_000) to push gas_backlog above tolerance.
    const gas_burner = Address.fromU256(0xB001);
    const burn_code = forwarder(0x69, false);
    try db.set_account(
        gas_burner.bytes,
        .{ .balance = 0, .code_hash = try db.set_code(&burn_code), .storage_root = ZERO32, .nonce = 1 },
    );

    const gas_info_reader = Address.fromU256(0xB002);
    // CALLDATACOPY(0, 0, CALLDATASIZE); STATICCALL(GAS, 0x6c, 0, CALLDATASIZE, 0, 192);
    // SSTORE(0, success); SSTORE(1, MLOAD(160)) (6th word of getPricesInWei = l2_base_fee); STOP.
    const prices_reader_code = [_]u8{
        0x36, 0x60, 0x00, 0x60, 0x00, 0x37,
        0x60, 0xc0, 0x60, 0x00, 0x36, 0x60,
        0x00, 0x60, 0x6c, 0x5a, 0xfa, 0x60,
        0x00, 0x55, 0x60, 0xa0, 0x51, 0x60,
        0x01, 0x55, 0x00,
    };
    try db.set_account(
        gas_info_reader.bytes,
        .{ .balance = 0, .code_hash = try db.set_code(&prices_reader_code), .storage_root = ZERO32, .nonce = 1 },
    );

    // 1. High-gas block: burn 400k gas so backlog > tolerance * speed_limit (100k).
    const burn_call = try abi.encodeCall(testing.allocator, sys.SEL_BURN_ARB_GAS, &.{400_000});
    defer testing.allocator.free(burn_call);
    const burn_res = try host.execute(.{
        .sender = sender,
        .to = gas_burner,
        .input = burn_call,
        .gas_limit = 800_000,
        .max_fee_per_gas = arbos.l2_base_fee * 10,
        .nonce = 0,
    });
    try testing.expectEqual(Outcome.success, burn_res.outcome);
    try testing.expect(arbos.gas_backlog > arbos.backlog_tolerance * arbos.speed_limit_per_second);

    // 2. startBlock(0x6a) with 1s elapsed raises l2_base_fee above min_l2_base_fee.
    const start_congested = try abi.encodeCall(
        testing.allocator,
        abi.selector("startBlock(uint256,uint64,uint64,uint64)"),
        &.{ 20_000_000_000, 2, 2, 1 },
    );
    defer testing.allocator.free(start_congested);
    _ = try host.execute(.{ .arb_type = .internal, .sender = chain_config.ARBOS_ADDRESS, .input = start_congested });
    const raised_base_fee = arbos.l2_base_fee;
    try testing.expect(raised_base_fee > arbos.min_l2_base_fee);

    // 3. ArbGasInfo.getPricesInWei() reflects the increased l2_base_fee in word 5.
    const prices_res = try host.execute(.{
        .sender = sender,
        .to = gas_info_reader,
        .input = &ops.SEL_GET_PRICES_IN_WEI,
        .gas_limit = 200_000,
        .max_fee_per_gas = raised_base_fee,
        .nonce = 1,
    });
    try testing.expectEqual(Outcome.success, prices_res.outcome);
    try testing.expectEqual(@as(u256, 1), try db.get_storage(gas_info_reader.bytes, 0));
    try testing.expectEqual(raised_base_fee, try db.get_storage(gas_info_reader.bytes, 1));

    // 4. Idle block (100s elapsed) drains gas_backlog to 0 and returns l2_base_fee to min_l2_base_fee.
    const start_idle = try abi.encodeCall(
        testing.allocator,
        abi.selector("startBlock(uint256,uint64,uint64,uint64)"),
        &.{ 20_000_000_000, 3, 3, 100 },
    );
    defer testing.allocator.free(start_idle);
    _ = try host.execute(.{ .arb_type = .internal, .sender = chain_config.ARBOS_ADDRESS, .input = start_idle });
    try testing.expectEqual(@as(u64, 0), arbos.gas_backlog);
    try testing.expectEqual(arbos.min_l2_base_fee, arbos.l2_base_fee);

    // 5. Retryable submit + auto-redeem + direct ArbSys.sendTxToL1.
    const target = Address.fromU256(0xB003);
    const store_val = [_]u8{ 0x34, 0x60, 0x00, 0x55, 0x00 };
    try db.set_account(
        target.bytes,
        .{ .balance = 0, .code_hash = try db.set_code(&store_val), .storage_root = ZERO32, .nonce = 1 },
    );
    const tid: [32]u8 = @splat(0x77);
    const sub_fee: u256 = 1_400 * arbos.l1_base_fee_estimate;
    const retry_res = try host.execute(.{
        .arb_type = .submit_retryable,
        .sender = chain_config.applyL1ToL2Alias(Address.fromU256(0x9999)),
        .to = target,
        .value = 123,
        .gas_limit = 100_000,
        .max_fee_per_gas = arbos.l2_base_fee,
        .ticket_id = tid,
        .deposit_value = ETHER,
        .max_submission_fee = 2 * sub_fee,
    });
    try testing.expectEqual(Outcome.success, retry_res.outcome);
    try testing.expectEqual(@as(u32, 1), retry_res.retries_succeeded);
    try testing.expectEqual(@as(u256, 123), try db.get_storage(target.bytes, 0));

    const send_args = try abi.encodeHeadAndBytes(testing.allocator, &.{l1_dest.toU256()}, "bridge-msg");
    defer testing.allocator.free(send_args);
    const send_call = try testing.allocator.alloc(u8, 4 + send_args.len);
    defer testing.allocator.free(send_call);
    @memcpy(send_call[0..4], &sys.SEL_SEND_TX_TO_L1);
    @memcpy(send_call[4..], send_args);
    const send_res = try host.execute(.{
        .sender = sender,
        .to = chain_config.ARBSYS_ADDRESS,
        .value = 500,
        .input = send_call,
        .gas_limit = 150_000,
        .max_fee_per_gas = arbos.l2_base_fee,
        .nonce = 2,
    });
    try testing.expectEqual(Outcome.success, send_res.outcome);
    try testing.expectEqual(@as(usize, 1), arbos.l2_to_l1_sends.items.len);

    // 6. Reverted / halted direct precompile call rolls back ArbOsState atomically (unknown selector or
    // insufficient gas).
    const sends_before = arbos.l2_to_l1_sends.items.len;
    const bad_send = try host.execute(.{
        .sender = sender,
        .to = chain_config.ARBSYS_ADDRESS,
        .value = 500,
        .input = &.{ 0xde, 0xad, 0xbe, 0xef },
        .gas_limit = 100_000,
        .max_fee_per_gas = arbos.l2_base_fee,
        .nonce = 3,
    });
    try testing.expectEqual(Outcome.halt, bad_send.outcome);
    try testing.expectEqual(sends_before, arbos.l2_to_l1_sends.items.len);
    try testing.expectEqual(@as(usize, 0), db.snapshot_depth());
}

test "E2E ArbOS version progression (arbos_11..arbos_40_callisto): ArbSys.arbOSVersion and P256VERIFY activation at arbos_31_bianca" {
    // RIP-7212 reference vector.
    var p256_in: [160]u8 = undefined;
    _ = try std.fmt.hexToBytes(&p256_in, "4cee90eb86eaa050036147a12d49004b6b9c72bd725d39d4785011fe190f0b4d" ++
        "a73bd4903f0ce3b639bbbf6e8e80d16931ff4bcf5993d58468e8fb19086e8cac" ++
        "36dbcd03009df8c59286b162af3bd7fcc0450c9aa81be5d10d312af6c66b1d60" ++
        "4aebd3099c618202fcfe16ae7770b0c49ab5eadf74b754204a3bb6060e44eff3" ++
        "7618b065f9832de4ca6ca971a7a1adc826d0f7c00181a5fb2ddf79ae00b4e10e");

    // Contract that STATICCALLs 0x100 (P256VERIFY) and stores success, word0, returndatasize.
    const p256_caller = [_]u8{
        0x36, 0x60, 0x00, 0x60, 0x40, 0x37,
        0x60, 0x20, 0x60, 0x00, 0x36, 0x60,
        0x40, 0x61, 0x01, 0x00, 0x5a, 0xfa,
        0x60, 0x00, 0x55, 0x60, 0x00, 0x51,
        0x60, 0x01, 0x55, 0x3d, 0x60, 0x02,
        0x55, 0x00,
    };

    const arbsys_reader = forwarder(0x64, true);

    for (arb.ArbOsVersion.ALL) |ver| {
        var db = Database.init(testing.allocator);
        defer db.deinit();
        var arbos = ArbOsState.init(testing.allocator, .{
            .chain = .arbitrum_one,
            .arbos_version = ver,
        });
        defer arbos.deinit();
        arbos.network_fee_account = Address.fromU256(0xFEE);
        var host = Host.init(testing.allocator, &db, &arbos);
        defer host.deinit();

        const sender = Address.fromU256(0xA11CE);
        const sys_contract = Address.fromU256(0xC001);
        const p256_contract = Address.fromU256(0xC002);
        try db.set_account(
            sender.bytes,
            .{ .balance = ETHER, .code_hash = ZERO32, .storage_root = ZERO32, .nonce = 0 },
        );
        try db.set_account(
            sys_contract.bytes,
            .{ .balance = 0, .code_hash = try db.set_code(&arbsys_reader), .storage_root = ZERO32, .nonce = 1 },
        );
        try db.set_account(
            p256_contract.bytes,
            .{ .balance = 0, .code_hash = try db.set_code(&p256_caller), .storage_root = ZERO32, .nonce = 1 },
        );

        // 1. ArbSys.arbOSVersion() returns 55 + versionNumber.
        const ver_res = try host.execute(.{
            .sender = sender,
            .to = sys_contract,
            .input = &sys.SEL_ARBOS_VERSION,
            .gas_limit = 200_000,
            .max_fee_per_gas = arbos.l2_base_fee,
            .nonce = 0,
        });
        try testing.expectEqual(Outcome.success, ver_res.outcome);
        try testing.expectEqual(@as(u256, 1), try db.get_storage(sys_contract.bytes, 0));
        try testing.expectEqual(@as(u256, ver.arbSysVersion()), try db.get_storage(sys_contract.bytes, 1));

        // 2. P256VERIFY (0x100) activates at arbos_31_bianca.
        const p256_res = try host.execute(.{
            .sender = sender,
            .to = p256_contract,
            .input = &p256_in,
            .gas_limit = 200_000,
            .max_fee_per_gas = arbos.l2_base_fee,
            .nonce = 1,
        });
        try testing.expectEqual(Outcome.success, p256_res.outcome);
        try testing.expectEqual(@as(u256, 1), try db.get_storage(p256_contract.bytes, 0));
        if (ver.hasP256Verify()) {
            try testing.expectEqual(@as(u256, 1), try db.get_storage(p256_contract.bytes, 1));
            try testing.expectEqual(@as(u256, 32), try db.get_storage(p256_contract.bytes, 2));
        } else {
            try testing.expectEqual(@as(u256, 0), try db.get_storage(p256_contract.bytes, 1));
            try testing.expectEqual(@as(u256, 0), try db.get_storage(p256_contract.bytes, 2));
        }
        try testing.expectEqual(@as(usize, 0), db.snapshot_depth());
    }
}
