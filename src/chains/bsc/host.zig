//! Real-EVM execution host and E2E test suite for BNB Smart Chain.
//!
//! Owned by the `chains` package module (`src/chains_package.zig`). Wraps
//! `host_common.ChainHost` with the BSC rules that live outside the interpreter:
//! - BEP-226: the block base fee must be zero.
//! - Every transaction fee is credited to Parlia's `SystemAddress`, not the coinbase.
//! - `distributeIncoming` sweeps `SystemAddress` into the zero-gas-price system
//!   transaction `BSCValidatorSet.deposit(validator)`, where BEP-95 burns part of it.
//! - Precompiles `0x66` and `0x68` keep geth's revert-versus-halt gas semantics.

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const host_common = @import("../host_common.zig");

const bsc = evm.chains.bsc;
pub const BscChain = bsc.BscChain;
pub const BscSpecId = bsc.BscSpecId;
pub const EvmProfile = host_common.EvmProfile;
pub const Block = host_common.Block;
pub const Transaction = host_common.Transaction;
pub const ExecutionReceipt = host_common.ExecutionReceipt;
pub const Address = primitives.Address;
pub const Database = evm.Database;
pub const Account = evm.Account;

/// Gas limit of a Parlia system transaction (`math.MaxUint64 / 2`).
pub const SYSTEM_TX_GAS: u64 = std.math.maxInt(u64) / 2;

/// Outcome of one `distributeIncoming` sweep.
pub const Distribution = struct {
    /// Wei moved from `SystemAddress` into `BSCValidatorSet.deposit`; `0` means no system transaction ran.
    amount: u256 = 0,
    /// Gas the system transaction used (added to the block's gas used, never billed).
    gas_used: u64 = 0,
};

fn dispatchRevertible(_: ?*anyopaque, call: evm.StatefulPrecompileCall) anyerror!?evm.StatefulPrecompileOutput {
    const result = (try bsc.precompiles.runRevertible(call.allocator, call.address, call.input, call.gas_limit)) orelse
        return null;
    return .{
        .status = switch (result.status) {
            .success => .success,
            .revert => .revert,
            .halt => .halt,
        },
        .gas_used = result.gas_used,
        .output = result.output,
    };
}

fn applyBscBlockDefaults(block: *Block) error{NonZeroBaseFee}!void {
    if (block.base_fee != 0) return error.NonZeroBaseFee;
    // `core/state_transition.go` credits the fee to SystemAddress unconditionally on BSC.
    block.fee_recipient_override = bsc.system_contracts.SYSTEM_ADDRESS;
}

fn isEmptyAccount(acc: Account) bool {
    return acc.balance == 0 and acc.nonce == 0 and
        (std.mem.allEqual(u8, &acc.code_hash, 0) or std.mem.eql(u8, &acc.code_hash, &primitives.EMPTY_CODE_HASH));
}

/// Comptime-specialized BSC execution host over Guillotine's real `Evm`.
pub fn BscHost(
    comptime chain: BscChain,
    comptime bsc_spec: BscSpecId,
    comptime profile: EvmProfile,
) type {
    const spec = comptime bsc.chainSpec(chain, bsc_spec);
    const BaseHost = host_common.ChainHost(spec, profile);

    return struct {
        const Self = @This();
        pub const Chain = chain;
        pub const BscSpec = bsc_spec;
        pub const Profile = profile;
        pub const Spec = spec;
        pub const Inner = BaseHost;

        inner: BaseHost,

        pub fn init(allocator: std.mem.Allocator, database: *Database, block: Block) !Self {
            var resolved = block;
            try applyBscBlockDefaults(&resolved);
            var self = Self{ .inner = try BaseHost.init(allocator, database, resolved) };
            self.inner.setStatefulPrecompileDispatcher(.{ .execute = &dispatchRevertible });
            return self;
        }

        pub fn deinit(self: *Self) void {
            self.inner.deinit();
        }

        pub fn setBlock(self: *Self, block: Block) error{NonZeroBaseFee}!void {
            var resolved = block;
            try applyBscBlockDefaults(&resolved);
            self.inner.setBlock(resolved);
        }

        /// Execute a user transaction; its fee (including Cancun+ blob fee) is credited
        /// to `SystemAddress`, enforcing the BEP-657 blob-eligible block interval from Mendel.
        pub fn execute(self: *Self, tx: Transaction) !ExecutionReceipt {
            if (tx.kind == .eip4844) {
                if (comptime bsc_spec.blobEligibleBlockInterval()) |interval| {
                    if (self.inner.block.number % interval != 0) return error.BlobTxNotAllowedInBlock;
                }
            }
            return self.inner.execute(tx);
        }

        /// Parlia `distributeIncoming` (post-Kepler): move the whole `SystemAddress`
        /// balance to the block coinbase and deposit it into `BSCValidatorSet` for
        /// `validator` with a zero-gas-price system transaction from the coinbase.
        /// Returns the swept amount and the gas the system transaction used.
        /// A reverting deposit makes the block invalid: state is rolled back and
        /// `error.SystemTransactionFailed` is returned.
        pub fn distributeIncoming(self: *Self, validator: Address) !Distribution {
            const db = self.inner.database;
            const system = bsc.system_contracts.SYSTEM_ADDRESS;
            const coinbase = self.inner.block.coinbase;
            const system_acc = (try db.get_account(system.bytes)) orelse return .{};
            const amount = system_acc.balance;
            if (amount == 0) return .{};

            const snap = try db.create_snapshot();
            errdefer db.revert_to_snapshot(snap) catch |err| {
                evm.log.err("bsc host: rollback of snapshot {d} failed: {s}", .{ snap, @errorName(err) });
            };
            var drained = system_acc;
            drained.balance = 0;
            if (isEmptyAccount(drained)) try db.delete_account(system.bytes) else try db.set_account(system.bytes, drained);
            var payer = (try db.get_account(coinbase.bytes)) orelse Account.zero();
            payer.balance = std.math.add(u256, payer.balance, amount) catch return error.BalanceOverflow;
            // Parlia increments the coinbase nonce when the system transaction starts (rolled back on failure).
            payer.nonce = std.math.add(u64, payer.nonce, 1) catch return error.NonceOverflow;
            try db.set_account(coinbase.bytes, payer);

            const calldata = bsc.system_contracts.encodeDeposit(validator);
            var receipt = try self.inner.executeSystemCallWithValue(
                coinbase,
                bsc.system_contracts.VALIDATOR_SET,
                &calldata,
                SYSTEM_TX_GAS,
                amount,
            );
            defer receipt.deinit(self.inner.allocator);
            if (!receipt.success) return error.SystemTransactionFailed;

            try db.commit_snapshot(snap);
            return .{ .amount = amount, .gas_used = receipt.gas_used };
        }
    };
}

// ============================================================================
// End-to-End Tests (Real Guillotine EVM + BSC Consensus Rules)
// ============================================================================

const testing = std.testing;
const SENDER = Address.fromU256(0xA11CE);
const RECIPIENT = Address.fromU256(0xB0B);
const CONTRACT = Address.fromU256(0xC0DE);
const VALIDATOR = Address.fromU256(0x7A11D);
const ETHER: u256 = 1_000_000_000_000_000_000;
const GWEI: u256 = 1_000_000_000;

/// Test double of `BSCValidatorSet.deposit` with the contract's initial ratios:
/// sends `value * 625 / 10000` to SystemReward (`0x1002`), `value * 1000 / 10000` to
/// `0x...dEaD`, stores the validator income in slot 0 and the validator in slot 1.
const VALIDATOR_SET_DOUBLE = [_]u8{
    0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, // CALL ret/args = 0
    0x61, 0x27, 0x10, 0x61, 0x02, 0x71, 0x34, 0x02, 0x04, // callvalue * 625 / 10000
    0x61, 0x10, 0x02, 0x5a, 0xf1, 0x50, // CALL(gas, 0x1002, toSystemReward); POP
    0x60, 0x00, 0x60, 0x00, 0x60, 0x00,
    0x60, 0x00,
    0x61, 0x27, 0x10, 0x61, 0x03, 0xe8, 0x34, 0x02, 0x04, // callvalue * 1000 / 10000
    0x61, 0xde, 0xad, 0x5a, 0xf1, 0x50, // CALL(gas, 0xdead, toBurn); POP
    0x61, 0x27, 0x10, 0x61, 0x03, 0xe8, 0x34, 0x02, 0x04, // burn
    0x61, 0x27, 0x10, 0x61, 0x02, 0x71, 0x34, 0x02, 0x04, // system reward
    0x01, 0x34, 0x03, 0x60, 0x00, 0x55, // SSTORE(0, callvalue - burn - reward)
    0x60, 0x04, 0x35, 0x60, 0x01, 0x55, // SSTORE(1, validator)
    0x00,
};

fn seedEoa(db: *Database, addr: Address, balance: u256, nonce: u64) !void {
    try db.set_account(addr.bytes, .{
        .balance = balance,
        .nonce = nonce,
        .code_hash = primitives.EMPTY_CODE_HASH,
        .storage_root = @splat(0),
    });
}

fn seedContract(db: *Database, addr: Address, code: []const u8) !void {
    const hash = try db.set_code(code);
    try db.set_account(addr.bytes, .{
        .balance = 0,
        .nonce = 1,
        .code_hash = hash,
        .storage_root = @splat(0),
    });
}

fn balanceOf(db: *Database, addr: Address) !u256 {
    return if (try db.get_account(addr.bytes)) |acc| acc.balance else 0;
}

fn blockAt(timestamp: u64) Block {
    return .{
        .chain_id = 56,
        .number = 60_000_000,
        .timestamp = timestamp,
        .gas_limit = 55_000_000,
        .coinbase = VALIDATOR,
        .base_fee = 0,
    };
}

fn legacyCall(to: Address, nonce: u64, gas_limit: u64, input: []const u8) Transaction {
    return .{
        .kind = .legacy,
        .sender = SENDER,
        .to = to,
        .nonce = nonce,
        .gas_limit = gas_limit,
        .fee = .{ .legacy = GWEI },
        .input = input,
    };
}

test "E2E BSC: BNB transfer credits the whole fee to SystemAddress and conserves wei" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, 10 * ETHER, 0);

    const blk = blockAt(bsc.hardforks.MAINNET.pasteur_time);
    var host = try BscHost(.mainnet, .PASTEUR, .optimized).init(testing.allocator, &db, blk);
    defer host.deinit();

    var receipt = try host.execute(.{
        .kind = .eip1559,
        .sender = SENDER,
        .to = RECIPIENT,
        .nonce = 0,
        .gas_limit = 50_000,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = 3 * GWEI, .max_priority_fee_per_gas = GWEI } },
        .value = ETHER,
    });
    defer receipt.deinit(testing.allocator);

    try testing.expect(receipt.success);
    try testing.expectEqual(@as(u64, 21_000), receipt.gas_used);
    // BEP-226: base fee 0, so the effective price is the priority fee and nothing burns.
    try testing.expectEqual(GWEI, receipt.effective_gas_price);
    try testing.expectEqual(@as(u256, 0), receipt.base_fee_paid);
    try testing.expectEqual(21_000 * GWEI, receipt.priority_fee_paid);

    const system_bal = try balanceOf(&db, bsc.system_contracts.SYSTEM_ADDRESS);
    try testing.expectEqual(21_000 * GWEI, system_bal);
    try testing.expectEqual(@as(u256, 0), try balanceOf(&db, VALIDATOR));
    try testing.expectEqual(ETHER, try balanceOf(&db, RECIPIENT));
    try testing.expectEqual(10 * ETHER, (try balanceOf(&db, SENDER)) + ETHER + system_bal);

    const expected = try bsc.fees.settle(50_000, 21_000, 0, GWEI, 0, 0);
    try testing.expectEqual(expected.system_address_credit, system_bal);

    // A caller-supplied fee recipient cannot divert fees away from SystemAddress.
    var diverted = blk;
    diverted.fee_recipient_override = VALIDATOR;
    try host.setBlock(diverted);
    var second = try host.execute(legacyCall(RECIPIENT, 1, 21_000, &.{}));
    defer second.deinit(testing.allocator);
    try testing.expectEqual(@as(u256, 0), try balanceOf(&db, VALIDATOR));
    try testing.expectEqual(2 * 21_000 * GWEI, try balanceOf(&db, bsc.system_contracts.SYSTEM_ADDRESS));

    var nonzero = blk;
    nonzero.base_fee = 1;
    try testing.expectError(error.NonZeroBaseFee, host.setBlock(nonzero));
    try testing.expectError(
        error.NonZeroBaseFee,
        BscHost(.mainnet, .PASTEUR, .optimized).init(testing.allocator, &db, nonzero),
    );
}

test "E2E BSC: distributeIncoming deposits fees and BEP-95 burns 10% to 0xdEaD" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, 100 * ETHER, 0);
    try seedContract(&db, bsc.system_contracts.VALIDATOR_SET, &VALIDATOR_SET_DOUBLE);

    var host = try BscHost(.mainnet, .PASTEUR, .optimized).init(
        testing.allocator,
        &db,
        blockAt(bsc.hardforks.MAINNET.pasteur_time),
    );
    defer host.deinit();

    // Nothing collected yet: no system transaction, no nonce bump.
    try testing.expectEqual(@as(u256, 0), (try host.distributeIncoming(VALIDATOR)).amount);
    try testing.expect((try db.get_account(VALIDATOR.bytes)) == null);

    var nonce: u64 = 0;
    while (nonce < 3) : (nonce += 1) {
        var tx = legacyCall(RECIPIENT, nonce, 50_000, &.{});
        tx.fee = .{ .legacy = 5 * GWEI };
        var receipt = try host.execute(tx);
        defer receipt.deinit(testing.allocator);
        try testing.expect(receipt.success);
    }
    const collected: u256 = 3 * 21_000 * 5 * GWEI;
    try testing.expectEqual(collected, try balanceOf(&db, bsc.system_contracts.SYSTEM_ADDRESS));

    const distribution = try host.distributeIncoming(VALIDATOR);
    try testing.expectEqual(collected, distribution.amount);
    try testing.expect(distribution.gas_used > 21_000 and distribution.gas_used < 200_000);
    const split = try bsc.fees.splitBlockFees(collected, 60_000_000, bsc.fees.BlockFeeRatios.INIT);
    try testing.expectEqual(collected / 10, split.to_burn);
    try testing.expectEqual(split.to_burn, try balanceOf(&db, bsc.system_contracts.BURN_ADDRESS));
    try testing.expectEqual(split.to_system_reward, try balanceOf(&db, bsc.system_contracts.SYSTEM_REWARD));
    try testing.expectEqual(split.to_validator, try balanceOf(&db, bsc.system_contracts.VALIDATOR_SET));
    try testing.expectEqual(split.to_validator, try db.get_storage(bsc.system_contracts.VALIDATOR_SET.bytes, 0));
    try testing.expectEqual(
        @as(u256, 0x7A11D),
        try db.get_storage(bsc.system_contracts.VALIDATOR_SET.bytes, 1),
    );
    // SystemAddress is drained and pruned; the coinbase keeps nothing but its bumped nonce.
    try testing.expect((try db.get_account(bsc.system_contracts.SYSTEM_ADDRESS.bytes)) == null);
    const signer = (try db.get_account(VALIDATOR.bytes)).?;
    try testing.expectEqual(@as(u256, 0), signer.balance);
    try testing.expectEqual(@as(u64, 1), signer.nonce);
    try testing.expectEqual(@as(u256, 0), (try host.distributeIncoming(VALIDATOR)).amount);
}

test "E2E BSC: a reverting BSCValidatorSet.deposit rolls the sweep back" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, 10 * ETHER, 0);
    // PUSH1 0; PUSH1 0; REVERT
    try seedContract(&db, bsc.system_contracts.VALIDATOR_SET, &.{ 0x60, 0x00, 0x60, 0x00, 0xfd });

    var host = try BscHost(.mainnet, .PASTEUR, .optimized).init(
        testing.allocator,
        &db,
        blockAt(bsc.hardforks.MAINNET.pasteur_time),
    );
    defer host.deinit();
    var receipt = try host.execute(legacyCall(RECIPIENT, 0, 21_000, &.{}));
    defer receipt.deinit(testing.allocator);

    const depth = db.snapshot_depth();
    try testing.expectError(error.SystemTransactionFailed, host.distributeIncoming(VALIDATOR));
    try testing.expectEqual(depth, db.snapshot_depth());
    try testing.expectEqual(21_000 * GWEI, try balanceOf(&db, bsc.system_contracts.SYSTEM_ADDRESS));
    try testing.expectEqual(@as(u256, 0), try balanceOf(&db, VALIDATOR));
}

test "E2E BSC: 0x66 BLS verify succeeds, and 0x66/0x68 reverts keep unused gas" {
    const bls = bsc.precompiles.bls_signature.backend;
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, 10 * ETHER, 0);
    var host = try BscHost(.mainnet, .PASTEUR, .optimized).init(
        testing.allocator,
        &db,
        blockAt(bsc.hardforks.MAINNET.pasteur_time),
    );
    defer host.deinit();

    const msg: [32]u8 = @splat(0x42);
    const secret = bls.SecretKey.fromSeed(&@as([32]u8, @splat(9)));
    var input: [176]u8 = undefined;
    @memcpy(input[0..32], &msg);
    @memcpy(input[32..128], &secret.sign(&msg));
    @memcpy(input[128..176], &secret.publicKeyBytes());
    var zero_bytes: u64 = 0;
    for (input) |byte| zero_bytes += @intFromBool(byte == 0);
    const intrinsic = 21_000 + zero_bytes * 4 + (input.len - zero_bytes) * 16;

    var ok = try host.execute(legacyCall(bsc.precompiles.BLS_SIGNATURE_VERIFY_ADDRESS, 0, 100_000, &input));
    defer ok.deinit(testing.allocator);
    try testing.expect(ok.success);
    try testing.expectEqualSlices(u8, &.{0x01}, ok.output);
    try testing.expectEqual(intrinsic + 4_500, ok.gas_used);

    // Malformed input: ErrExecutionReverted charges RequiredGas (1000) and returns the rest.
    var bad_bls = try host.execute(legacyCall(bsc.precompiles.BLS_SIGNATURE_VERIFY_ADDRESS, 1, 100_000, &.{}));
    defer bad_bls.deinit(testing.allocator);
    try testing.expect(!bad_bls.success);
    try testing.expectEqual(@as(u64, 22_000), bad_bls.gas_used);

    // Undecodable evidence: ErrExecutionReverted charges 10000.
    var bad_ds = try host.execute(legacyCall(bsc.precompiles.DOUBLE_SIGN_EVIDENCE_ADDRESS, 2, 100_000, &.{}));
    defer bad_ds.deinit(testing.allocator);
    try testing.expect(!bad_ds.success);
    try testing.expectEqual(@as(u64, 31_000), bad_ds.gas_used);

    // Pasteur deprecates 0x64: a plain error burns all gas of the call.
    var dead = try host.execute(legacyCall(bsc.precompiles.TM_HEADER_VALIDATE_ADDRESS, 3, 100_000, &.{}));
    defer dead.deinit(testing.allocator);
    try testing.expect(!dead.success);
    try testing.expectEqual(@as(u64, 100_000), dead.gas_used);
}

test "E2E BSC: P256VERIFY reprices 3450 (Fermi) to 6900 (Pasteur); CLZ and EIP-7825 arrive with Osaka" {
    var vec: [160]u8 = undefined;
    _ = try std.fmt.hexToBytes(&vec, "4cee90eb86eaa050036147a12d49004b6b9c72bd725d39d4785011fe190f0b4d" ++
        "a73bd4903f0ce3b639bbbf6e8e80d16931ff4bcf5993d58468e8fb19086e8cac" ++
        "36dbcd03009df8c59286b162af3bd7fcc0450c9aa81be5d10d312af6c66b1d60" ++
        "4aebd3099c618202fcfe16ae7770b0c49ab5eadf74b754204a3bb6060e44eff3" ++
        "7618b065f9832de4ca6ca971a7a1adc826d0f7c00181a5fb2ddf79ae00b4e10e");
    // Contract: PUSH1 1; CLZ (0x1e); PUSH1 0; SSTORE; STOP.
    const clz_code = [_]u8{ 0x60, 0x01, 0x1e, 0x60, 0x00, 0x55, 0x00 };

    var db_fermi = Database.init(testing.allocator);
    defer db_fermi.deinit();
    try seedEoa(&db_fermi, SENDER, 10 * ETHER, 0);
    try seedContract(&db_fermi, CONTRACT, &clz_code);
    var fermi = try BscHost(.mainnet, .FERMI, .optimized).init(
        testing.allocator,
        &db_fermi,
        blockAt(bsc.hardforks.MAINNET.fermi_time),
    );
    defer fermi.deinit();
    var p_fermi = try fermi.execute(legacyCall(bsc.precompiles.P256_VERIFY_ADDRESS, 0, 100_000, &vec));
    defer p_fermi.deinit(testing.allocator);
    try testing.expect(p_fermi.success);
    try testing.expectEqual(@as(u8, 1), p_fermi.output[31]);
    // Fermi has no EIP-7825 cap and no CLZ opcode.
    var big = try fermi.execute(legacyCall(RECIPIENT, 1, 16_777_217, &.{}));
    defer big.deinit(testing.allocator);
    try testing.expect(big.success);
    var clz_fermi = try fermi.execute(legacyCall(CONTRACT, 2, 100_000, &.{}));
    defer clz_fermi.deinit(testing.allocator);
    try testing.expect(!clz_fermi.success);

    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, 10 * ETHER, 0);
    try seedContract(&db, CONTRACT, &clz_code);
    var pasteur = try BscHost(.mainnet, .PASTEUR, .optimized).init(
        testing.allocator,
        &db,
        blockAt(bsc.hardforks.MAINNET.pasteur_time),
    );
    defer pasteur.deinit();
    var p_pasteur = try pasteur.execute(legacyCall(bsc.precompiles.P256_VERIFY_ADDRESS, 0, 100_000, &vec));
    defer p_pasteur.deinit(testing.allocator);
    try testing.expect(p_pasteur.success);
    try testing.expectEqual(@as(u8, 1), p_pasteur.output[31]);
    // The vector has 3 zero and 157 nonzero bytes: intrinsic 23524, EIP-7623 floor 27310.
    // Fermi: 23524 + 3450 = 26974 is below the floor, so the floor is charged.
    try testing.expectEqual(@as(u64, 27_310), p_fermi.gas_used);
    // Pasteur: 23524 + 6900 = 30424 is above the floor.
    try testing.expectEqual(@as(u64, 30_424), p_pasteur.gas_used);

    try testing.expectError(error.GasLimitExceedsCap, pasteur.execute(legacyCall(RECIPIENT, 1, 16_777_217, &.{})));
    var clz = try pasteur.execute(legacyCall(CONTRACT, 1, 100_000, &.{}));
    defer clz.deinit(testing.allocator);
    try testing.expect(clz.success);
    try testing.expectEqual(@as(u256, 255), try db.get_storage(CONTRACT.bytes, 0));
}

test "E2E BSC: portable, optimized, and JIT EvmProfiles produce bit-identical parity" {
    // Compute loop summing 1..50 and storing the checksum into slot 0.
    const loop_code = [_]u8{
        0x60, 0x00, 0x60, 0x32, 0x5b, 0x80, 0x91, 0x01,
        0x90, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x04,
        0x57, 0x50, 0x60, 0x00, 0x55, 0x00,
    };
    var baseline_gas: ?u64 = null;
    var baseline_burn: ?u256 = null;

    // All 7 profiles are parity-checked in bench/chains/bsc/bench_bsc.zig.
    const ci_profiles = [_]EvmProfile{ .portable, .optimized, .jit_aggressive };
    inline for (ci_profiles) |profile| {
        var db = Database.init(testing.allocator);
        defer db.deinit();
        try seedEoa(&db, SENDER, 10 * ETHER, 0);
        try seedContract(&db, CONTRACT, &loop_code);
        try seedContract(&db, bsc.system_contracts.VALIDATOR_SET, &VALIDATOR_SET_DOUBLE);

        var host = try BscHost(.mainnet, .PASTEUR, profile).init(
            testing.allocator,
            &db,
            blockAt(bsc.hardforks.MAINNET.pasteur_time),
        );
        defer host.deinit();

        // 4 sequential txs also exercise Tier 1 promotion and JIT admission (threshold 2).
        var nonce: u64 = 0;
        var first_gas: u64 = 0;
        while (nonce < 4) : (nonce += 1) {
            var res = try host.execute(legacyCall(CONTRACT, nonce, 500_000, &.{}));
            defer res.deinit(testing.allocator);
            try testing.expect(res.success);
            try testing.expectEqual(@as(u256, 1275), try db.get_storage(CONTRACT.bytes, 0));
            if (nonce == 0) first_gas = res.gas_used;
        }
        _ = try host.distributeIncoming(VALIDATOR);
        const burned = try balanceOf(&db, bsc.system_contracts.BURN_ADDRESS);
        if (baseline_gas) |gas| {
            try testing.expectEqual(gas, first_gas);
            try testing.expectEqual(baseline_burn.?, burned);
        } else {
            baseline_gas = first_gas;
            baseline_burn = burned;
        }
    }
}

test "E2E BSC: opcode 0x44 returns the Parlia header difficulty in every execution tier" {
    // DIFFICULTY; MSTORE(0); RETURN(0, 32)
    const code = [_]u8{ 0x44, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3 };
    inline for ([_]EvmProfile{ .portable, .optimized, .jit_aggressive }) |profile| {
        var db = Database.init(testing.allocator);
        defer db.deinit();
        try seedEoa(&db, SENDER, 10 * ETHER, 0);
        try seedContract(&db, CONTRACT, &code);
        var blk = blockAt(bsc.hardforks.MAINNET.pasteur_time);
        blk.difficulty = 2;
        // BEP-520 stores the millisecond part of the block time in the mix digest.
        std.mem.writeInt(u256, &blk.prev_randao, 450, .big);
        var host = try BscHost(.mainnet, .PASTEUR, profile).init(testing.allocator, &db, blk);
        defer host.deinit();
        var nonce: u64 = 0;
        while (nonce < 6) : (nonce += 1) {
            if (nonce == 4) {
                blk.difficulty = 1;
                try host.setBlock(blk);
            }
            var receipt = try host.execute(legacyCall(CONTRACT, nonce, 100_000, &.{}));
            defer receipt.deinit(testing.allocator);
            try testing.expect(receipt.success);
            const expected: u256 = if (nonce < 4) 2 else 1;
            try testing.expectEqual(expected, std.mem.readInt(u256, receipt.output[0..32], .big));
        }
    }
}
