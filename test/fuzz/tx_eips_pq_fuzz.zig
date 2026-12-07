//! EIPs, `tx_runner`, PQ Precompiles, KZG Point Evaluation, and EIP-8141 Frame Tx Fuzz Targets
//!
//! 1. `fuzzBeaconRootsAndBlockHashesParity`: EIP-4788 `BeaconRootsContract` & EIP-2935
//!    `HistoricalBlockHashesContract` differential bytecode oracle vs `tx_runner.runSystemCall`
//!    from `SYSTEM_ADDRESS`, including `timestamp == 0`, `number == 0`, wraparound mod 8191,
//!    query parity, and `FailingAllocator` OOM atomicity.
//! 2. `fuzzValidatorDepositsParser`: EIP-6110 `validator_deposits.isDepositLog` &
//!    `extractDepositData` over arbitrary bytes + mutated 576-byte canonical ABI payloads.
//! 3. `fuzzTxRunnerFullLifecycle`: `tx_runner.executeTx` across tx types `0x00..0x04` and
//!    hardforks (`BERLIN`..`BOGOTA`): EIP-1559 fees/burn/tip, EIP-7623 floor, EIP-7825 16M cap,
//!    EIP-4844 blob fees, EIP-7702 delegation + revert persistence, EIP-161 pruning, and
//!    atomic rollback (`db.snapshot_depth() == 0`) on admission errors.
//! 4. `fuzzFrameTxEip8141`: `tx_runner.executeFrameTx` (`tx_type == 6`), `FrameTxState.applyApprove`,
//!    and `computeFrameSigningHash`: nested `APPROVE` (`call_depth > 0`), unauthorized approver,
//!    double approval, `.verify` revert, gas-limit overflow, and EIP-8250 keyed nonces.
//! 5. `fuzzPqPrecompilesAndKzg`: adversarial/truncated/oversized fuzzing of `pq_precompiles`
//!    (`0x0200..0x0204`) and `precompiles.point_evaluation.execute` (`0x0A`), plus algebraic
//!    NTT roundtrip (`INTT(NTT(poly)) == poly`) and out-of-range `>= q` rejection for Falcon
//!    and ML-DSA rings.

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const precompiles = @import("precompiles");
const crypto = @import("crypto").Crypto;
const fuzz_alloc = @import("fuzz_alloc.zig");

const Address = primitives.Address.Address;
const Authorization = primitives.Authorization.Authorization;
const Database = evm.Database;
const Account = evm.Account;
const Hardfork = evm.Hardfork;
const Eips = evm.Eips;
const BlockInfo = evm.BlockInfo;
const TransactionContext = evm.TransactionContext;
const tx_runner = evm.tx_runner;
const beacon_roots = evm.beacon_roots;
const historical_block_hashes = evm.historical_block_hashes;
const validator_deposits = evm.validator_deposits;
const pq_precompiles = evm.pq_precompiles;

const PragueEvm = evm.Evm(.{ .eips = .{ .hardfork = .PRAGUE }, .track_state_dump = false });
const BogotaEvm = evm.Evm(.{ .eips = .{ .hardfork = .BOGOTA }, .track_state_dump = false });

fn makeAddr(tag: u8) Address {
    var b: [20]u8 = @splat(0);
    b[0] = 0x55;
    b[19] = tag;
    return .{ .bytes = b };
}

fn readU64Le(input: []const u8, offset: usize) u64 {
    var buf: [8]u8 = @splat(0);
    for (0..8) |i| {
        if (offset + i < input.len) buf[i] = input[offset + i];
    }
    return std.mem.readInt(u64, &buf, .little);
}

fn fillRoot(input: []const u8, seed: u8) [32]u8 {
    var out: [32]u8 = undefined;
    for (&out, 0..) |*byte, i| {
        byte.* = input[i % input.len] ^ seed ^ @as(u8, @intCast(i));
    }
    return out;
}

/// 1. EIP-4788 `BeaconRootsContract` & EIP-2935 `HistoricalBlockHashesContract`
/// differential bytecode oracle vs `tx_runner.runSystemCall` from `SYSTEM_ADDRESS`,
/// including `timestamp == 0`, `number == 0`, wraparound mod 8191, query parity,
/// and `FailingAllocator` OOM atomicity.
pub fn fuzzBeaconRootsAndBlockHashesParity(_: void, input: []const u8) anyerror!void {
    if (input.len < 16) return;
    const allocator = fuzz_alloc.get();

    const caller = makeAddr(0x11);
    const coinbase = makeAddr(0xc0);
    const ts_raw = readU64Le(input, 0);
    const ts1: u64 = if ((input[0] & 0x07) == 0) 0 else (ts_raw % 100_000_000);
    const ts2: u64 = ts1 + beacon_roots.HISTORY_BUFFER_LENGTH; // exact mod 8191 wraparound
    const root1 = fillRoot(input, 0x11);
    const root2 = fillRoot(input, 0x22);

    // ---- Part A: EIP-4788 Beacon Roots parity (native vs BEACON_ROOTS_CODE via runSystemCall)
    var native_db = Database.init(allocator);
    defer native_db.deinit();
    var evm_db = Database.init(allocator);
    defer evm_db.deinit();

    for ([_]*Database{ &native_db, &evm_db }) |db| {
        const br_hash = try db.set_code(&beacon_roots.BEACON_ROOTS_CODE);
        try db.set_account(beacon_roots.BEACON_ROOTS_ADDRESS.bytes, .{
            .balance = 0,
            .nonce = 1,
            .code_hash = br_hash,
            .storage_root = primitives.EMPTY_TRIE_ROOT,
        });
        const hb_hash = try db.set_code(&historical_block_hashes.HISTORY_CODE);
        try db.set_account(historical_block_hashes.HISTORY_CONTRACT_ADDRESS.bytes, .{
            .balance = 0,
            .nonce = 1,
            .code_hash = hb_hash,
            .storage_root = primitives.EMPTY_TRIE_ROOT,
        });
        try db.set_balance(caller.bytes, 1_000_000_000);
    }

    var block_info = BlockInfo{
        .chain_id = 1,
        .number = 1,
        .timestamp = ts1,
        .difficulty = 0,
        .prev_randao = @splat(0),
        .gas_limit = 30_000_000,
        .coinbase = coinbase,
        .base_fee = 0,
        .beacon_root = root1,
    };
    const tx_ctx = TransactionContext{ .gas_limit = 1_000_000, .coinbase = coinbase, .chain_id = 1 };

    var vm = try PragueEvm.init(allocator, &evm_db, block_info, tx_ctx, 0, caller);
    defer vm.deinit();

    // Write 1 (including timestamp == 0 edge case)
    try beacon_roots.BeaconRootsContract.processBeaconRootUpdate(&native_db, &block_info);
    try tx_runner.runSystemCall(PragueEvm, &vm, beacon_roots.BEACON_ROOTS_ADDRESS, &root1);
    try std.testing.expectEqualSlices(u8, &(try native_db.get_state_root()), &(try evm_db.get_state_root()));

    // Write 2: wraparound mod 8191 evicts ts1
    block_info.timestamp = ts2;
    block_info.beacon_root = root2;
    vm.block_info.timestamp = ts2;
    try beacon_roots.BeaconRootsContract.processBeaconRootUpdate(&native_db, &block_info);
    try tx_runner.runSystemCall(PragueEvm, &vm, beacon_roots.BEACON_ROOTS_ADDRESS, &root2);
    try std.testing.expectEqualSlices(u8, &(try native_db.get_state_root()), &(try evm_db.get_state_root()));

    // Query parity: native getBeaconRoot vs EVM CALL to BEACON_ROOTS_ADDRESS
    const query_timestamps = [_]u256{ 0, ts1, ts2, ts2 + 1, @as(u256, std.math.maxInt(u64)) + 1 };
    for (query_timestamps) |qts| {
        const native_res = try beacon_roots.BeaconRootsContract.getBeaconRoot(&native_db, qts);
        var calldata: [32]u8 = undefined;
        std.mem.writeInt(u256, &calldata, qts, .big);
        vm.origin = caller;
        var call_res = vm.call(.{ .call = .{
            .caller = caller,
            .to = beacon_roots.BEACON_ROOTS_ADDRESS,
            .value = 0,
            .input = &calldata,
            .gas = 200_000,
        } });
        defer call_res.deinit(allocator);
        if (native_res) |expected_root| {
            try std.testing.expect(call_res.success);
            try std.testing.expectEqualSlices(u8, &expected_root, call_res.output);
        } else {
            try std.testing.expect(!call_res.success);
        }
    }

    // ---- Part B: EIP-2935 Historical Block Hashes parity (native vs HISTORY_CODE via runSystemCall)
    const num_raw = readU64Le(input, 8);
    // Genesis (number == 0): native prologue must be a no-op, getBlockHash must return null.
    block_info.number = 0;
    block_info.parent_hash = root1;
    const root_before_genesis = try native_db.get_state_root();
    try historical_block_hashes.HistoricalBlockHashesContract.processBlockHashUpdate(&native_db, &block_info);
    try std.testing.expectEqualSlices(u8, &root_before_genesis, &(try native_db.get_state_root()));
    try std.testing.expect((try historical_block_hashes.HistoricalBlockHashesContract.getBlockHash(&native_db, 0, 0)) == null);

    // Sync evm_db caller balance back (calls above spent 0 gas_price, nonce bumped on evm_db only;
    // compare contract storage directly and reset caller nonce for clean state-root parity).
    const num1: u64 = 1 + (num_raw % 100_000);
    const num2: u64 = num1 + historical_block_hashes.HISTORY_SERVE_WINDOW; // exact mod 8191 wraparound
    const hash1 = fillRoot(input, 0x33);
    const hash2 = fillRoot(input, 0x44);

    block_info.number = num1;
    block_info.parent_hash = hash1;
    vm.block_info.number = num1;
    try historical_block_hashes.HistoricalBlockHashesContract.processBlockHashUpdate(&native_db, &block_info);
    try tx_runner.runSystemCall(PragueEvm, &vm, historical_block_hashes.HISTORY_CONTRACT_ADDRESS, &hash1);

    const slot1 = historical_block_hashes.computeSlot(num1 - 1);
    try std.testing.expectEqual(
        try native_db.get_storage(historical_block_hashes.HISTORY_CONTRACT_ADDRESS.bytes, slot1),
        try evm_db.get_storage(historical_block_hashes.HISTORY_CONTRACT_ADDRESS.bytes, slot1),
    );

    // Wraparound write at num2 = num1 + 8191
    block_info.number = num2;
    block_info.parent_hash = hash2;
    vm.block_info.number = num2;
    try historical_block_hashes.HistoricalBlockHashesContract.processBlockHashUpdate(&native_db, &block_info);
    try tx_runner.runSystemCall(PragueEvm, &vm, historical_block_hashes.HISTORY_CONTRACT_ADDRESS, &hash2);

    try std.testing.expectEqual(
        try native_db.get_storage(historical_block_hashes.HISTORY_CONTRACT_ADDRESS.bytes, slot1),
        try evm_db.get_storage(historical_block_hashes.HISTORY_CONTRACT_ADDRESS.bytes, slot1),
    );

    // Query parity at block `num2`
    const query_blocks = [_]u256{
        num1 - 1, // evicted (outside 8191 window)
        num2 - historical_block_hashes.HISTORY_SERVE_WINDOW, // oldest in window
        num2 - 1, // parent (newest in window)
        num2, // current block (reverts)
        num2 + 1, // future block (reverts)
    };
    for (query_blocks) |qb| {
        const native_res = try historical_block_hashes.HistoricalBlockHashesContract.getBlockHash(&native_db, qb, num2);
        var calldata: [32]u8 = undefined;
        std.mem.writeInt(u256, &calldata, qb, .big);
        vm.origin = caller;
        var call_res = vm.call(.{ .call = .{
            .caller = caller,
            .to = historical_block_hashes.HISTORY_CONTRACT_ADDRESS,
            .value = 0,
            .input = &calldata,
            .gas = 200_000,
        } });
        defer call_res.deinit(allocator);
        if (native_res) |expected_hash| {
            try std.testing.expect(call_res.success);
            try std.testing.expectEqualSlices(u8, &expected_hash, call_res.output);
        } else {
            try std.testing.expect(!call_res.success);
        }
    }

    // ---- Part C: FailingAllocator OOM atomicity for both system contract prologues
    var failing = std.testing.FailingAllocator.init(allocator, .{});
    var oom_db = Database.init(failing.allocator());
    defer oom_db.deinit();
    const br_code_hash = try oom_db.set_code(&beacon_roots.BEACON_ROOTS_CODE);
    try oom_db.set_account(beacon_roots.BEACON_ROOTS_ADDRESS.bytes, .{
        .balance = 0,
        .nonce = 1,
        .code_hash = br_code_hash,
        .storage_root = primitives.EMPTY_TRIE_ROOT,
    });
    const hb_code_hash = try oom_db.set_code(&historical_block_hashes.HISTORY_CODE);
    try oom_db.set_account(historical_block_hashes.HISTORY_CONTRACT_ADDRESS.bytes, .{
        .balance = 0,
        .nonce = 1,
        .code_hash = hb_code_hash,
        .storage_root = primitives.EMPTY_TRIE_ROOT,
    });
    const oom_root_before = try oom_db.get_state_root();

    block_info.timestamp = ts1 + 5;
    block_info.beacon_root = root1;
    failing.fail_index = failing.alloc_index + @as(usize, input[input.len - 1] % 12);
    const br_oom = beacon_roots.BeaconRootsContract.processBeaconRootUpdate(&oom_db, &block_info);
    failing.fail_index = std.math.maxInt(usize);
    try std.testing.expectEqual(@as(usize, 0), oom_db.snapshot_depth());
    if (br_oom) |_| {
        const s = beacon_roots.computeSlots(block_info.timestamp);
        try std.testing.expectEqual(@as(u256, block_info.timestamp), try oom_db.get_storage(beacon_roots.BEACON_ROOTS_ADDRESS.bytes, s.timestamp_slot));
        try std.testing.expectEqual(std.mem.readInt(u256, &root1, .big), try oom_db.get_storage(beacon_roots.BEACON_ROOTS_ADDRESS.bytes, s.root_slot));
    } else |err| {
        try std.testing.expectEqual(error.OutOfMemory, err);
        try std.testing.expectEqualSlices(u8, &oom_root_before, &(try oom_db.get_state_root()));
    }

    const oom_root_before_hb = try oom_db.get_state_root();
    block_info.number = num1 + 7;
    block_info.parent_hash = hash1;
    failing.fail_index = failing.alloc_index + @as(usize, input[input.len - 2] % 8);
    const hb_oom = historical_block_hashes.HistoricalBlockHashesContract.processBlockHashUpdate(&oom_db, &block_info);
    failing.fail_index = std.math.maxInt(usize);
    try std.testing.expectEqual(@as(usize, 0), oom_db.snapshot_depth());
    if (hb_oom) |_| {
        const s = historical_block_hashes.computeSlot(block_info.number - 1);
        try std.testing.expectEqual(std.mem.readInt(u256, &hash1, .big), try oom_db.get_storage(historical_block_hashes.HISTORY_CONTRACT_ADDRESS.bytes, s));
    } else |err| {
        try std.testing.expectEqual(error.OutOfMemory, err);
        try std.testing.expectEqualSlices(u8, &oom_root_before_hb, &(try oom_db.get_state_root()));
    }
}

/// 2. EIP-6110 `validator_deposits.isDepositLog` & `extractDepositData` over arbitrary
/// bytes + mutated 576-byte canonical ABI payloads.
pub fn fuzzValidatorDepositsParser(_: void, input: []const u8) anyerror!void {
    // 1. Arbitrary input never panics and enforces exact 576-byte length.
    const raw_res = validator_deposits.extractDepositData(input);
    if (input.len != validator_deposits.DEPOSIT_EVENT_LENGTH) {
        try std.testing.expectError(validator_deposits.DepositLogError.InvalidDepositEventLength, raw_res);
    } else if (raw_res) |decoded| {
        try std.testing.expectEqualSlices(u8, input[192..240], decoded[0..48]);
        try std.testing.expectEqualSlices(u8, input[288..320], decoded[48..80]);
        try std.testing.expectEqualSlices(u8, input[352..360], decoded[80..88]);
        try std.testing.expectEqualSlices(u8, input[416..512], decoded[88..184]);
        try std.testing.expectEqualSlices(u8, input[544..552], decoded[184..192]);
    } else |_| {}

    if (input.len < 4) return;

    // 2. Construct a canonical 576-byte ABI payload from fuzz bytes and verify exact roundtrip.
    var payload: [validator_deposits.DEPOSIT_EVENT_LENGTH]u8 = @splat(0);
    std.mem.writeInt(u256, payload[0..32], 160, .big);
    std.mem.writeInt(u256, payload[32..64], 256, .big);
    std.mem.writeInt(u256, payload[64..96], 320, .big);
    std.mem.writeInt(u256, payload[96..128], 384, .big);
    std.mem.writeInt(u256, payload[128..160], 512, .big);
    std.mem.writeInt(u256, payload[160..192], 48, .big);
    std.mem.writeInt(u256, payload[256..288], 32, .big);
    std.mem.writeInt(u256, payload[320..352], 8, .big);
    std.mem.writeInt(u256, payload[384..416], 96, .big);
    std.mem.writeInt(u256, payload[512..544], 8, .big);

    for (payload[192..240], 0..) |*b, i| b.* = input[i % input.len] ^ 0x11;
    for (payload[288..320], 0..) |*b, i| b.* = input[i % input.len] ^ 0x22;
    for (payload[352..360], 0..) |*b, i| b.* = input[i % input.len] ^ 0x33;
    for (payload[416..512], 0..) |*b, i| b.* = input[i % input.len] ^ 0x44;
    for (payload[544..552], 0..) |*b, i| b.* = input[i % input.len] ^ 0x55;

    const extracted = try validator_deposits.extractDepositData(&payload);
    try std.testing.expectEqualSlices(u8, payload[192..240], extracted[0..48]);
    try std.testing.expectEqualSlices(u8, payload[288..320], extracted[48..80]);
    try std.testing.expectEqualSlices(u8, payload[352..360], extracted[80..88]);
    try std.testing.expectEqualSlices(u8, payload[416..512], extracted[88..184]);
    try std.testing.expectEqualSlices(u8, payload[544..552], extracted[184..192]);

    // 3. Mutate one of the 10 canonical offset/size words and verify exact error.
    const word_cases = [_]struct { offset: usize, err: validator_deposits.DepositLogError }{
        .{ .offset = 0, .err = validator_deposits.DepositLogError.InvalidPubkeyOffset },
        .{ .offset = 32, .err = validator_deposits.DepositLogError.InvalidWithdrawalCredentialsOffset },
        .{ .offset = 64, .err = validator_deposits.DepositLogError.InvalidAmountOffset },
        .{ .offset = 96, .err = validator_deposits.DepositLogError.InvalidSignatureOffset },
        .{ .offset = 128, .err = validator_deposits.DepositLogError.InvalidIndexOffset },
        .{ .offset = 160, .err = validator_deposits.DepositLogError.InvalidPubkeySize },
        .{ .offset = 256, .err = validator_deposits.DepositLogError.InvalidWithdrawalCredentialsSize },
        .{ .offset = 320, .err = validator_deposits.DepositLogError.InvalidAmountSize },
        .{ .offset = 384, .err = validator_deposits.DepositLogError.InvalidSignatureSize },
        .{ .offset = 512, .err = validator_deposits.DepositLogError.InvalidIndexSize },
    };
    const chosen = word_cases[input[0] % word_cases.len];
    const byte_pos = chosen.offset + (input[1] % 32);
    const delta: u8 = if (input[2] == 0) 1 else input[2];
    payload[byte_pos] ^= delta;
    try std.testing.expectError(chosen.err, validator_deposits.extractDepositData(&payload));

    // 4. `isDepositLog` checks address and topic[0] strictly.
    const sig_topic = std.mem.readInt(u256, &validator_deposits.DEPOSIT_EVENT_SIGNATURE_HASH, .big);
    const other_topic: u256 = sig_topic ^ (@as(u256, delta) << @intCast(input[3] % 248));
    try std.testing.expect(validator_deposits.isDepositLog(validator_deposits.DEPOSIT_CONTRACT_ADDRESS, &.{sig_topic}));
    try std.testing.expect(validator_deposits.isDepositLog(validator_deposits.DEPOSIT_CONTRACT_ADDRESS, &.{ sig_topic, other_topic }));
    try std.testing.expect(!validator_deposits.isDepositLog(validator_deposits.DEPOSIT_CONTRACT_ADDRESS, &.{}));
    try std.testing.expect(!validator_deposits.isDepositLog(validator_deposits.DEPOSIT_CONTRACT_ADDRESS, &.{other_topic}));
    try std.testing.expect(!validator_deposits.isDepositLog(validator_deposits.DEPOSIT_CONTRACT_ADDRESS, &.{ other_topic, sig_topic }));
    var wrong_addr = validator_deposits.DEPOSIT_CONTRACT_ADDRESS;
    wrong_addr.bytes[input[3] % 20] ^= delta;
    try std.testing.expect(!validator_deposits.isDepositLog(wrong_addr, &.{sig_topic}));
}

fn runTxLifecycleForFork(comptime hardfork: Hardfork, input: []const u8) anyerror!void {
    const allocator = fuzz_alloc.get();
    const Vm = evm.Evm(.{ .eips = .{ .hardfork = hardfork }, .track_state_dump = false });
    const eips = Vm.eips_config;

    const sender = makeAddr(0x01);
    const coinbase = makeAddr(0xc0);
    const empty_target = makeAddr(0xee);
    const revert_target = makeAddr(0xdd);
    const delegate_target = makeAddr(0xde);

    var db = Database.init(allocator);
    defer db.deinit();

    const init_balance: u256 = 1_000_000_000_000_000;
    try db.set_balance(sender.bytes, init_balance);
    // Existing empty target to verify EIP-161 pruning on 0-value call
    try db.set_account(empty_target.bytes, Account.zero());
    // Reverting contract: writes 0x99 to slot 0, then REVERT(0,0)
    const rev_code = [_]u8{ 0x60, 0x99, 0x5f, 0x55, 0x5f, 0x5f, 0xfd };
    try db.set_account(revert_target.bytes, .{
        .balance = 0,
        .nonce = 1,
        .code_hash = try db.set_code(&rev_code),
        .storage_root = primitives.EMPTY_TRIE_ROOT,
    });

    const tx_type: u8 = input[1] % 6; // 0..4 valid types + 5 invalid type
    const base_fee: u256 = if (eips.eip_1559_is_enabled()) ([_]u256{ 0, 5, 10 })[input[2] % 3] else 0;
    const blob_base_fee: u64 = 1 + (input[3] % 5);
    const use_revert_target = (input[4] & 1) != 0;
    const is_create = (input[4] & 2) != 0 and tx_type != 4;
    const trigger_gas_cap = (input[4] & 4) != 0;
    const calldata_len: usize = input[5] % 48;
    const calldata = input[0..@min(calldata_len, input.len)];

    var auth_buf: [1]Authorization = undefined;
    var authority_addr: ?Address = null;
    if (tx_type == 4) {
        const key: crypto.PrivateKey = @splat(0x41 + (input[6] % 32));
        authority_addr = (try crypto.unaudited_getPublicKey(key)).toAddress();
        var auth = try primitives.Authorization.createAuthorization(allocator, 1, delegate_target, 0, key);
        auth.v -= 27;
        auth_buf[0] = auth;
    }

    const blob_hashes = [_][32]u8{[_]u8{0x01} ++ @as([31]u8, @splat(0xab))};
    const priority_fee: u256 = input[7] % 4;
    const max_fee: u256 = if ((input[7] & 0x80) != 0 and base_fee > 0)
        base_fee - 1 // trigger MaxFeeBelowBaseFee
    else
        base_fee + priority_fee + (input[8] % 5);

    const gas_limit: u64 = if (trigger_gas_cap)
        evm.eips.TX_GAS_LIMIT_CAP + 1
    else
        200_000;

    const to_addr: ?Address = if (is_create)
        null
    else if (use_revert_target or tx_type == 4)
        revert_target
    else
        empty_target;

    const tx = tx_runner.Transaction{
        .tx_type = tx_type,
        .from = sender,
        .to = to_addr,
        .nonce = 0,
        .gas_limit = gas_limit,
        .gas_price = max_fee,
        .max_fee_per_gas = if (tx_type >= 2) max_fee else null,
        .max_priority_fee_per_gas = if (tx_type >= 2) priority_fee else 0,
        .value = if (to_addr != null and !use_revert_target and tx_type != 4) 0 else @as(u256, input[9] % 10),
        .input = if (is_create) &[_]u8{0x00} else calldata,
        .blob_hashes = if (tx_type == 3) &blob_hashes else &.{},
        .max_fee_per_blob_gas = if (tx_type == 3) @as(u256, blob_base_fee + (input[10] % 3)) else null,
        .authorizations = if (tx_type == 4) &auth_buf else &.{},
    };

    const block_info = BlockInfo{
        .chain_id = 1,
        .number = 10,
        .timestamp = 1_750_000_000,
        .difficulty = 0,
        .prev_randao = @splat(0),
        .gas_limit = 30_000_000,
        .coinbase = coinbase,
        .base_fee = base_fee,
        .blob_base_fee = blob_base_fee,
    };
    const tx_ctx = TransactionContext{ .gas_limit = gas_limit, .coinbase = coinbase, .chain_id = 1 };

    var vm = try Vm.init(allocator, &db, block_info, tx_ctx, max_fee, sender);
    defer vm.deinit();

    const root_before = try db.get_state_root();
    const res_or_err = tx_runner.executeTx(Vm, allocator, &vm, tx);

    // Always atomic: no leaked snapshots on either success or admission error.
    try std.testing.expectEqual(@as(usize, 0), db.snapshot_depth());

    if (res_or_err) |*res_val| {
        var res = res_val.*;
        defer res.deinit(allocator);

        // Must never accept invalid tx_type or gas_limit > 16M on Osaka (before EIP-8037 reservoir on Amsterdam)
        try std.testing.expect(tx_type <= 4);
        if (comptime hardfork.isAtLeast(.OSAKA) and !hardfork.isAtLeast(.AMSTERDAM)) {
            try std.testing.expect(gas_limit <= evm.eips.TX_GAS_LIMIT_CAP);
        }

        // EIP-7623 calldata floor on Prague+
        const sched = tx_runner.computeGasSchedule(eips, tx);
        try std.testing.expect(res.gas_used >= sched.floor);
        try std.testing.expectEqual(gas_limit - res.gas_used, res.gas_left);

        // EIP-1559 fee accounting: sender deduction, coinbase tip, base fee burn, blob fee
        const blob_fee: u256 = if (tx_type == 3) @as(u256, 131_072) * blob_base_fee else 0;
        const transferred: u256 = if (res.success) tx.value else 0;
        const expected_sender_bal = init_balance - @as(u256, res.gas_used) * res.effective_gas_price - blob_fee - transferred;
        try std.testing.expectEqual(expected_sender_bal, try db.get_balance(sender.bytes));
        try std.testing.expectEqual(@as(u64, 1), try db.get_nonce(sender.bytes));

        const tip: u256 = if (eips.eip_1559_is_enabled()) res.effective_gas_price - base_fee else res.effective_gas_price;
        try std.testing.expectEqual(@as(u256, res.gas_used) * tip, try db.get_balance(coinbase.bytes));

        // EIP-161: coinbase with 0 tip must not exist as an empty account;
        // empty_target called with 0 value must be pruned.
        try std.testing.expectEqual(tip > 0 and res.gas_used > 0, db.account_exists(coinbase.bytes));
        if (to_addr) |to| {
            if (to.equals(empty_target) and tx.value == 0) {
                try std.testing.expect(!db.account_exists(empty_target.bytes));
            }
        }

        // EIP-7702: even when inner call to revert_target reverts, delegation + authority nonce persist!
        if (tx_type == 4) {
            try std.testing.expect(!res.success);
            try std.testing.expectEqual(@as(u256, 0), try db.get_storage(revert_target.bytes, 0));
            const auth_acc = (try db.get_account(authority_addr.?.bytes)) orelse return error.AuthorityMissing;
            try std.testing.expectEqual(@as(u64, 1), auth_acc.nonce);
            try std.testing.expectEqual(@as(?Address, delegate_target), auth_acc.delegated_address);
        }
    } else |err| {
        // Admission error must leave state completely untouched.
        try std.testing.expectEqualSlices(u8, &root_before, &(try db.get_state_root()));
        if (tx_type > 4) {
            try std.testing.expectEqual(tx_runner.TxError.InvalidTransactionType, err);
        } else if (comptime hardfork.isAtLeast(.OSAKA) and !hardfork.isAtLeast(.AMSTERDAM)) {
            if (trigger_gas_cap and tx_type <= 2) {
                try std.testing.expectEqual(tx_runner.TxError.GasLimitExceedsCap, err);
            }
        }
    }
}

/// 3. Fuzz `tx_runner.executeTx` across tx types `0x00..0x04` and 8 hardforks
/// (`BERLIN`, `LONDON`, `SHANGHAI`, `CANCUN`, `PRAGUE`, `OSAKA`, `AMSTERDAM`, `BOGOTA`).
pub fn fuzzTxRunnerFullLifecycle(_: void, input: []const u8) anyerror!void {
    if (input.len < 12) return;
    switch (input[0] % 8) {
        0 => try runTxLifecycleForFork(.BERLIN, input),
        1 => try runTxLifecycleForFork(.LONDON, input),
        2 => try runTxLifecycleForFork(.SHANGHAI, input),
        3 => try runTxLifecycleForFork(.CANCUN, input),
        4 => try runTxLifecycleForFork(.PRAGUE, input),
        5 => try runTxLifecycleForFork(.OSAKA, input),
        6 => try runTxLifecycleForFork(.AMSTERDAM, input),
        else => try runTxLifecycleForFork(.BOGOTA, input),
    }
}

/// 4. Fuzz EIP-8141 `tx_runner.executeFrameTx` (`tx_type == 6`), `FrameTxState.applyApprove`,
/// and `computeFrameSigningHash`: nested `APPROVE` (`call_depth > 0`), wrong `executing_address`,
/// double approval, `.verify` revert, gas-limit overflow, and EIP-8250 keyed nonces.
pub fn fuzzFrameTxEip8141(_: void, input: []const u8) anyerror!void {
    if (input.len < 8) return;
    const allocator = fuzz_alloc.get();

    const sender = makeAddr(0x11);
    const attacker = makeAddr(0xba);
    const helper = makeAddr(0x22);
    const target = makeAddr(0x33);
    const coinbase = makeAddr(0xc0);

    // ---- Part A: FrameTxState.applyApprove invariants
    {
        const frames = [_]tx_runner.TxFrame{
            .{ .mode = .verify, .target = sender, .gas_limit = 50_000, .data = input[0..@min(input.len, 16)] },
            .{ .mode = .verify, .target = attacker, .gas_limit = 50_000, .data = &.{} },
            .{ .mode = .sender, .target = target, .gas_limit = 50_000, .data = &.{} },
        };
        var st = tx_runner.FrameTxState{
            .sender = sender,
            .nonce_key = input[0],
            .nonce_seq = input[1],
            .frames = &frames,
            .current_frame_index = 0,
        };
        const bad_depth: u32 = 1 + (input[2] % 16);
        try std.testing.expectError(error.NestedCallNotAllowed, st.applyApprove(input[3] % 3, sender, bad_depth));
        try std.testing.expectError(error.UnauthorizedApprover, st.applyApprove(input[3] % 3, attacker, 0));
        try std.testing.expectError(error.InvalidScope, st.applyApprove(3 + (input[3] % 200), sender, 0));

        // Scope 0 then double-approve must fail
        try st.applyApprove(0, sender, 0);
        try std.testing.expectError(error.DoubleApproval, st.applyApprove(0, sender, 0));
        try std.testing.expectError(error.DoubleApproval, st.applyApprove(2, sender, 0));

        // Non-sender frame cannot approve scope 0 or 2, can approve scope 1 once
        st.current_frame_index = 1;
        try std.testing.expectError(error.UnauthorizedApprover, st.applyApprove(0, attacker, 0));
        try std.testing.expectError(error.UnauthorizedApprover, st.applyApprove(2, attacker, 0));
        try st.applyApprove(1, attacker, 0);
        try std.testing.expectError(error.DoubleApproval, st.applyApprove(1, attacker, 0));

        // Non-verify mode rejects APPROVE and masks VERIFY calldata
        st.current_frame_index = 2;
        try std.testing.expectError(error.InvalidFrameMode, st.applyApprove(0, target, 0));
        try std.testing.expectEqual(@as(usize, 0), st.readFrameData(0).len);
    }

    // ---- Part B: computeFrameSigningHash determinism & VERIFY calldata masking
    {
        const f1 = [_]tx_runner.TxFrame{
            .{ .mode = .verify, .target = sender, .gas_limit = 50_000, .data = input[0..@min(input.len, 8)] },
            .{ .mode = .sender, .target = target, .gas_limit = 50_000, .data = input[1..@min(input.len, 8)] },
        };
        const f2 = [_]tx_runner.TxFrame{
            .{ .mode = .verify, .target = sender, .gas_limit = 50_000, .data = "completely-different-sig" },
            .{ .mode = .sender, .target = target, .gas_limit = 50_000, .data = input[1..@min(input.len, 8)] },
        };
        const tx1 = tx_runner.Transaction{
            .tx_type = 6,
            .from = sender,
            .nonce_key = input[0],
            .gas_limit = 200_000,
            .max_fee_per_gas = 10,
            .max_priority_fee_per_gas = 1,
            .frames = &f1,
        };
        var tx2 = tx1;
        tx2.frames = &f2;
        const h1 = try tx_runner.computeFrameSigningHash(allocator, 1, tx1, 0, 10);
        const h2 = try tx_runner.computeFrameSigningHash(allocator, 1, tx2, 0, 10);
        // Mutating VERIFY calldata MUST NOT change the signing hash.
        try std.testing.expectEqualSlices(u8, &h1, &h2);

        // Mutating nonce_key, gas_limit, or access_list MUST change the signing hash.
        var tx3 = tx1;
        tx3.nonce_key = @as(u192, input[0]) + 1;
        const h3 = try tx_runner.computeFrameSigningHash(allocator, 1, tx3, 0, 10);
        try std.testing.expect(!std.mem.eql(u8, &h1, &h3));

        var tx4 = tx1;
        tx4.gas_limit = tx1.gas_limit + 1;
        const h4 = try tx_runner.computeFrameSigningHash(allocator, 1, tx4, 0, 10);
        try std.testing.expect(!std.mem.eql(u8, &h1, &h4));

        const al = [_]tx_runner.AccessListEntry{.{ .address = target, .storage_keys = &.{} }};
        var tx5 = tx1;
        tx5.access_list = &al;
        const h5 = try tx_runner.computeFrameSigningHash(allocator, 1, tx5, 0, 10);
        try std.testing.expect(!std.mem.eql(u8, &h1, &h5));
    }

    // ---- Part C: End-to-end executeFrameTx adversarial & happy-path scenarios on BOGOTA
    var db = Database.init(allocator);
    defer db.deinit();

    // Helper contract: APPROVE(2) — if invoked via nested CALL (depth=1), MUST fail!
    const approve2_code = [_]u8{ 0x60, 0x02, 0x60, 0x00, 0x60, 0x00, 0xaa };
    // Approve(1) (payment only)
    const approve1_code = [_]u8{ 0x60, 0x01, 0x60, 0x00, 0x60, 0x00, 0xaa };
    // Nested-call verifier: STATICCALL(gas=20000, to=helper, 0, 0, 0, 0) then STOP
    const nested_code = [_]u8{
        0x5f, 0x5f, 0x5f, 0x5f, // retSize, retOff, argSize, argOff
        0x73,
    } ++ helper.bytes ++ [_]u8{
        0x61, 0x4e, 0x20, // PUSH2 20000
        0xfa, // STATICCALL
        0x50, 0x00, // POP, STOP
    };
    // Reverting verifier: REVERT(0, 0)
    const revert_code = [_]u8{ 0x5f, 0x5f, 0xfd };
    // Target: SSTORE(0, 0xCAFE) STOP
    const target_code = [_]u8{ 0x61, 0xca, 0xfe, 0x5f, 0x55, 0x00 };

    const scenario = input[4] % 6;
    const sender_code: []const u8 = switch (scenario) {
        0 => &nested_code, // nested APPROVE at call_depth > 0
        3 => &revert_code, // .verify reverts
        else => &approve2_code,
    };

    try db.set_account(sender.bytes, .{
        .balance = 10_000_000_000,
        .nonce = 0,
        .code_hash = try db.set_code(sender_code),
        .storage_root = primitives.EMPTY_TRIE_ROOT,
    });
    try db.set_account(helper.bytes, .{
        .balance = 10_000_000_000,
        .nonce = 0,
        .code_hash = try db.set_code(&approve2_code),
        .storage_root = primitives.EMPTY_TRIE_ROOT,
    });
    try db.set_account(attacker.bytes, .{
        .balance = 10_000_000_000,
        .nonce = 0,
        .code_hash = try db.set_code(if (scenario == 2) &approve1_code else &approve2_code),
        .storage_root = primitives.EMPTY_TRIE_ROOT,
    });
    try db.set_account(target.bytes, .{
        .balance = 0,
        .nonce = 1,
        .code_hash = try db.set_code(&target_code),
        .storage_root = primitives.EMPTY_TRIE_ROOT,
    });

    const block_info = BlockInfo{
        .chain_id = 1,
        .number = 1,
        .timestamp = 1_800_000_000,
        .difficulty = 0,
        .prev_randao = @splat(0),
        .gas_limit = 30_000_000,
        .coinbase = coinbase,
        .base_fee = 1,
    };
    const tx_ctx = TransactionContext{ .gas_limit = 1_000_000, .coinbase = coinbase, .chain_id = 1 };
    var vm = try BogotaEvm.init(allocator, &db, block_info, tx_ctx, 10, sender);
    defer vm.deinit();

    const nonce_key: u192 = if ((input[5] & 1) == 0) 0 else @as(u192, input[6]) + 1;
    const root_before = try db.get_state_root();

    switch (scenario) {
        0 => {
            // Nested APPROVE at call_depth > 0 must fail with NotApproved and mutate nothing.
            const frames = [_]tx_runner.TxFrame{
                .{ .mode = .verify, .target = sender, .gas_limit = 100_000 },
                .{ .mode = .sender, .target = target, .gas_limit = 100_000 },
            };
            try std.testing.expectError(error.NotApproved, tx_runner.executeFrameTx(BogotaEvm, allocator, &vm, .{
                .tx_type = 6,
                .from = sender,
                .nonce_key = nonce_key,
                .nonce = 0,
                .gas_limit = 300_000,
                .max_fee_per_gas = 10,
                .max_priority_fee_per_gas = 1,
                .frames = &frames,
            }, .{}));
            try std.testing.expectEqual(@as(usize, 0), db.snapshot_depth());
            try std.testing.expectEqualSlices(u8, &root_before, &(try db.get_state_root()));
        },
        1 => {
            // Wrong executing_address (attacker tries APPROVE(2) for sender) -> NotApproved, zero mutation.
            const frames = [_]tx_runner.TxFrame{
                .{ .mode = .verify, .target = attacker, .gas_limit = 100_000 },
                .{ .mode = .sender, .target = target, .gas_limit = 100_000 },
            };
            try std.testing.expectError(error.NotApproved, tx_runner.executeFrameTx(BogotaEvm, allocator, &vm, .{
                .tx_type = 6,
                .from = sender,
                .nonce_key = nonce_key,
                .nonce = 0,
                .gas_limit = 300_000,
                .max_fee_per_gas = 10,
                .max_priority_fee_per_gas = 1,
                .frames = &frames,
            }, .{}));
            try std.testing.expectEqual(@as(usize, 0), db.snapshot_depth());
            try std.testing.expectEqualSlices(u8, &root_before, &(try db.get_state_root()));
        },
        2 => {
            // Double payment approval across two VERIFY frames -> NotApproved, zero mutation (nonce/balance rolled back!).
            const frames = [_]tx_runner.TxFrame{
                .{ .mode = .verify, .target = sender, .gas_limit = 100_000 },
                .{ .mode = .verify, .target = attacker, .gas_limit = 100_000 },
                .{ .mode = .sender, .target = target, .gas_limit = 100_000 },
            };
            try std.testing.expectError(error.NotApproved, tx_runner.executeFrameTx(BogotaEvm, allocator, &vm, .{
                .tx_type = 6,
                .from = sender,
                .nonce_key = nonce_key,
                .nonce = 0,
                .gas_limit = 400_000,
                .max_fee_per_gas = 10,
                .max_priority_fee_per_gas = 1,
                .frames = &frames,
            }, .{}));
            try std.testing.expectEqual(@as(usize, 0), db.snapshot_depth());
            try std.testing.expectEqualSlices(u8, &root_before, &(try db.get_state_root()));
        },
        3 => {
            // Reverting VERIFY frame -> NotApproved, zero mutation.
            const frames = [_]tx_runner.TxFrame{
                .{ .mode = .verify, .target = sender, .gas_limit = 100_000 },
            };
            try std.testing.expectError(error.NotApproved, tx_runner.executeFrameTx(BogotaEvm, allocator, &vm, .{
                .tx_type = 6,
                .from = sender,
                .nonce_key = nonce_key,
                .nonce = 0,
                .gas_limit = 200_000,
                .max_fee_per_gas = 10,
                .max_priority_fee_per_gas = 1,
                .frames = &frames,
            }, .{}));
            try std.testing.expectEqual(@as(usize, 0), db.snapshot_depth());
            try std.testing.expectEqualSlices(u8, &root_before, &(try db.get_state_root()));
        },
        4 => {
            // Gas-limit overflow / frame-budget violations -> InvalidFrameTransaction, zero mutation.
            const sub = input[7] % 3;
            const frames = [_]tx_runner.TxFrame{
                .{ .mode = .verify, .target = sender, .gas_limit = if (sub == 0) tx_runner.MAX_VERIFY_GAS + 1 else 200_000 },
                .{ .mode = .sender, .target = target, .gas_limit = if (sub == 1) std.math.maxInt(u64) else 200_000 },
            };
            const res = tx_runner.executeFrameTx(BogotaEvm, allocator, &vm, .{
                .tx_type = 6,
                .from = sender,
                .nonce_key = nonce_key,
                .nonce = 0,
                .gas_limit = if (sub == 2) 300_000 else 300_000,
                .max_fee_per_gas = 10,
                .max_priority_fee_per_gas = 1,
                .frames = &frames,
            }, .{});
            try std.testing.expectError(error.InvalidFrameTransaction, res);
            try std.testing.expectEqual(@as(usize, 0), db.snapshot_depth());
            try std.testing.expectEqualSlices(u8, &root_before, &(try db.get_state_root()));
        },
        else => {
            // Valid VERIFY(APPROVE(2)) -> SENDER, then replay must fail with NonceMismatch & zero mutation.
            const frames = [_]tx_runner.TxFrame{
                .{ .mode = .verify, .target = sender, .gas_limit = 100_000, .data = input[0..@min(input.len, 8)] },
                .{ .mode = .sender, .target = target, .gas_limit = 150_000 },
            };
            const valid_tx = tx_runner.Transaction{
                .tx_type = 6,
                .from = sender,
                .nonce_key = nonce_key,
                .nonce = 0,
                .gas_limit = 350_000,
                .max_fee_per_gas = 10,
                .max_priority_fee_per_gas = 1,
                .frames = &frames,
            };
            var res = try tx_runner.executeFrameTx(BogotaEvm, allocator, &vm, valid_tx, .{});
            defer res.deinit(allocator);
            try std.testing.expect(res.success);
            try std.testing.expectEqual(@as(usize, 0), db.snapshot_depth());
            try std.testing.expectEqual(@as(u256, 0xCAFE), try db.get_storage(target.bytes, 0));

            const root_after = try db.get_state_root();
            try std.testing.expectError(error.NonceMismatch, tx_runner.executeFrameTx(BogotaEvm, allocator, &vm, valid_tx, .{}));
            try std.testing.expectEqual(@as(usize, 0), db.snapshot_depth());
            try std.testing.expectEqualSlices(u8, &root_after, &(try db.get_state_root()));
        },
    }
}

/// 5. Adversarial/truncated/oversized fuzzing of `pq_precompiles` (`0x0200..0x0204`)
/// and `precompiles.point_evaluation.execute` (`0x0A`), plus algebraic NTT roundtrip
/// (`INTT(NTT(poly)) == poly`) and out-of-range coeff `>= q` rejection for Falcon
/// (`ring_id = 0`) and ML-DSA (`ring_id = 1`).
pub fn fuzzPqPrecompilesAndKzg(_: void, input: []const u8) anyerror!void {
    const allocator = fuzz_alloc.get();

    // 1. Adversarial/truncated/oversized fuzzing of all 5 PQ precompile overrides (0x0200..0x0204)
    const gas_limit: u64 = if (input.len >= 4)
        @as(u64, std.mem.readInt(u32, input[0..4], .little)) % 200_000
    else
        100_000;

    for (pq_precompiles.all_overrides) |override| {
        const out = try override.execute(allocator, input, gas_limit);
        defer if (out.output.len > 0) allocator.free(out.output);
        try std.testing.expect(out.gas_used <= gas_limit);
    }

    // 2. Adversarial/truncated/oversized fuzzing of 0x0A KZG point_evaluation
    if (!evm.kzg_setup.isInitialized()) {
        try evm.kzg_setup.initPointEval();
    }
    const kzg_res = precompiles.point_evaluation.execute(allocator, input, gas_limit);
    if (kzg_res) |res| {
        defer if (res.output.len > 0) allocator.free(res.output);
        try std.testing.expectEqual(@as(usize, 64), res.output.len);
        try std.testing.expectEqual(precompiles.point_evaluation.GAS, res.gas_used);
    } else |err| {
        if (gas_limit < precompiles.point_evaluation.GAS) {
            try std.testing.expectEqual(error.OutOfGas, err);
        } else {
            try std.testing.expect(err == error.InvalidInput or err == error.TrustedSetupNotLoaded);
        }
    }

    // 3. Algebraic NTT roundtrip INTT(NTT(poly)) == poly for Falcon (ring_id=0) & ML-DSA (ring_id=1)
    if (input.len < 2) return;

    // Falcon: q = 12289, n = 512, 2 bytes/coeff
    {
        const q_falcon: u16 = 12289;
        var fwd_in: [2 + 512 * 2]u8 = undefined;
        fwd_in[0] = 0; // Falcon
        fwd_in[1] = 0; // forward
        for (0..512) |i| {
            const hi: u16 = input[(i * 2) % input.len];
            const lo: u16 = input[(i * 2 + 1) % input.len];
            const coeff: u16 = ((hi << 8) | lo) % q_falcon;
            std.mem.writeInt(u16, fwd_in[2 + i * 2 ..][0..2], coeff, .big);
        }
        const fwd_out = try pq_precompiles.ntt_override.execute(allocator, &fwd_in, 100_000);
        defer if (fwd_out.output.len > 0) allocator.free(fwd_out.output);
        try std.testing.expect(fwd_out.success);
        try std.testing.expectEqual(@as(usize, 512 * 2), fwd_out.output.len);

        var inv_in: [2 + 512 * 2]u8 = undefined;
        inv_in[0] = 0;
        inv_in[1] = 1; // inverse
        @memcpy(inv_in[2..], fwd_out.output);
        const inv_out = try pq_precompiles.ntt_override.execute(allocator, &inv_in, 100_000);
        defer if (inv_out.output.len > 0) allocator.free(inv_out.output);
        try std.testing.expect(inv_out.success);
        try std.testing.expectEqualSlices(u8, fwd_in[2..], inv_out.output);

        // Out-of-range coeff >= q_falcon MUST be rejected
        const bad_idx: usize = @as(usize, input[0]) * 2 % 512;
        const bad_val: u16 = q_falcon + (@as(u16, input[1]) % (std.math.maxInt(u16) - q_falcon));
        std.mem.writeInt(u16, fwd_in[2 + bad_idx * 2 ..][0..2], bad_val, .big);
        const bad_out = try pq_precompiles.ntt_override.execute(allocator, &fwd_in, 100_000);
        defer if (bad_out.output.len > 0) allocator.free(bad_out.output);
        try std.testing.expect(!bad_out.success);
        try std.testing.expectError(error.InvalidInput, precompiles.ntt.execute(allocator, &fwd_in, 100_000));
    }

    // ML-DSA: q = 8380417, n = 256, 4 bytes/coeff
    {
        const q_mldsa: u32 = 8380417;
        var fwd_in: [2 + 256 * 4]u8 = undefined;
        fwd_in[0] = 1; // ML-DSA
        fwd_in[1] = 0; // forward
        for (0..256) |i| {
            const b0: u32 = input[(i * 4) % input.len];
            const b1: u32 = input[(i * 4 + 1) % input.len];
            const b2: u32 = input[(i * 4 + 2) % input.len];
            const b3: u32 = input[(i * 4 + 3) % input.len];
            const coeff: u32 = ((b0 << 24) | (b1 << 16) | (b2 << 8) | b3) % q_mldsa;
            std.mem.writeInt(u32, fwd_in[2 + i * 4 ..][0..4], coeff, .big);
        }
        const fwd_out = try pq_precompiles.ntt_override.execute(allocator, &fwd_in, 100_000);
        defer if (fwd_out.output.len > 0) allocator.free(fwd_out.output);
        try std.testing.expect(fwd_out.success);
        try std.testing.expectEqual(@as(usize, 256 * 4), fwd_out.output.len);

        var inv_in: [2 + 256 * 4]u8 = undefined;
        inv_in[0] = 1;
        inv_in[1] = 1; // inverse
        @memcpy(inv_in[2..], fwd_out.output);
        const inv_out = try pq_precompiles.ntt_override.execute(allocator, &inv_in, 100_000);
        defer if (inv_out.output.len > 0) allocator.free(inv_out.output);
        try std.testing.expect(inv_out.success);
        try std.testing.expectEqualSlices(u8, fwd_in[2..], inv_out.output);

        // Out-of-range coeff >= q_mldsa MUST be rejected
        const bad_idx: usize = input[0];
        const bad_val: u32 = q_mldsa + @as(u32, input[1]);
        std.mem.writeInt(u32, fwd_in[2 + bad_idx * 4 ..][0..4], bad_val, .big);
        const bad_out = try pq_precompiles.ntt_override.execute(allocator, &fwd_in, 100_000);
        defer if (bad_out.output.len > 0) allocator.free(bad_out.output);
        try std.testing.expect(!bad_out.success);
        try std.testing.expectError(error.InvalidInput, precompiles.ntt.execute(allocator, &fwd_in, 100_000));
    }
}

const seed_corpus: []const []const u8 = &.{
    &.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
    &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 },
    &.{ 5, 4, 2, 1, 0, 20, 7, 1, 2, 3, 4, 5, 6, 7, 8, 9 },
    &.{ 7, 3, 1, 2, 4, 10, 3, 0x81, 0, 5, 2, 1, 9, 8, 7, 6 },
    &.{ 6, 4, 2, 0, 5, 32, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 },
    &.{ 0, 5, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
    &.{ 2, 1, 0, 3, 2, 16, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13 },
    &.{ 3, 2, 1, 0, 3, 8, 2, 1, 0, 4, 5, 6, 7, 8, 9, 10 },
};

test "fuzz EIP-4788 beacon roots and EIP-2935 block hashes differential oracle and OOM" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzBeaconRootsAndBlockHashesParity), .{ .corpus = seed_corpus });
}

test "fuzz EIP-6110 validator deposits ABI parser and isDepositLog" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzValidatorDepositsParser), .{ .corpus = seed_corpus });
}

test "fuzz tx_runner full lifecycle across tx types and hardforks" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzTxRunnerFullLifecycle), .{ .corpus = seed_corpus });
}

test "fuzz EIP-8141 frame transactions, APPROVE invariants, and signing hash" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzFrameTxEip8141), .{ .corpus = seed_corpus });
}

test "fuzz PQ precompiles, KZG point evaluation, and NTT Falcon/ML-DSA roundtrip" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzPqPrecompilesAndKzg), .{ .corpus = seed_corpus });
}
