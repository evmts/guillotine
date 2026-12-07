//! Real-EVM execution host for Plasma.
//!
//! Owned by the `chains` package module (`src/chains_package.zig`). Wraps
//! `host_common.ChainHost` with three fee lanes:
//! - `execute`: standard EIP-1559 XPL transaction, base fee burned.
//! - `executeSponsored`: zero-fee USDT0 call. The paymaster account pays the XPL
//!   gas and the sender is charged exactly zero.
//! - `executeWithGasToken`: the paymaster pays the XPL gas and charges the sender
//!   in an ERC-20 at a validated exchange rate, refunding the unused prepayment.
//!
//! Plasma itself is stock Reth; the two paymaster lanes model the Plasma
//! Foundation relayer and the documented custom-gas-token paymaster. Their
//! accounts and limits are host configuration, not consensus constants.
//! E2E tests live in `host_e2e.zig`.

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const host_common = @import("../host_common.zig");

const plasma = evm.chains.plasma;
const pm = plasma.paymaster;
const gt = plasma.gas_token;
pub const PlasmaChain = plasma.PlasmaChain;
pub const EvmProfile = host_common.EvmProfile;
pub const Block = host_common.Block;
pub const Transaction = host_common.Transaction;
pub const ExecutionReceipt = host_common.ExecutionReceipt;
pub const Address = primitives.Address;
pub const Database = evm.Database;
pub const Account = evm.Account;

/// Gas forwarded to each paymaster token call (`transferFrom` pull, `transfer` refund).
pub const TOKEN_CALL_GAS: u64 = 100_000;

/// Sponsored zero-fee lane configuration.
pub const SponsorConfig = struct {
    /// Account that pays XPL gas and stores the per-sender rate ledger.
    paymaster: Address,
    /// Token whose calls are sponsored (USDT0 on mainnet).
    token: Address = plasma.system_contracts.USDT0,
    policy: pm.Policy,
};

/// Custom gas token lane configuration.
pub const GasTokenConfig = struct {
    /// Account that pays XPL gas and collects the token charge.
    paymaster: Address,
    /// ERC-20 the sender pays in (USDT0 on mainnet).
    token: Address = plasma.system_contracts.USDT0,
    limits: gt.Limits,
};

/// Outcome of one sponsored call.
pub const SponsoredReceipt = struct {
    receipt: ExecutionReceipt,
    call: pm.SponsoredCall,
    settlement: plasma.fees.Settlement,
    window: pm.RateWindow,

    pub fn deinit(self: *SponsoredReceipt, allocator: std.mem.Allocator) void {
        self.receipt.deinit(allocator);
    }
};

/// Outcome of one transaction whose gas was paid in a token.
pub const GasTokenReceipt = struct {
    receipt: ExecutionReceipt,
    settlement: gt.Settlement,

    pub fn deinit(self: *GasTokenReceipt, allocator: std.mem.Allocator) void {
        self.receipt.deinit(allocator);
    }
};

fn resolveBlock(comptime chain: PlasmaChain, header: Block) error{WrongChain}!Block {
    if (header.chain_id != chain.chainId()) return error.WrongChain;
    var block = header;
    // The blob schedule is zero, so excess blob gas stays zero and BLOBBASEFEE is the minimum.
    if (block.blob_base_fee == 0) block.blob_base_fee = 1;
    return block;
}

fn moveBalance(db: *Database, from: Address, to: Address, amount: u256) !void {
    if (amount == 0 or from.equals(to)) return;
    var source = (try db.get_account(from.bytes)) orelse Account.zero();
    if (source.balance < amount) return error.InsufficientBalance;
    source.balance -= amount;
    try db.set_account(from.bytes, source);
    var target = (try db.get_account(to.bytes)) orelse Account.zero();
    target.balance = std.math.add(u256, target.balance, amount) catch return error.BalanceOverflow;
    try db.set_account(to.bytes, target);
}

fn abiCall(selector: u32, comptime words: usize, args: [words]u256) [4 + 32 * words]u8 {
    var out: [4 + 32 * words]u8 = undefined;
    std.mem.writeInt(u32, out[0..4], selector, .big);
    for (args, 0..) |arg, i| std.mem.writeInt(u256, out[4 + 32 * i ..][0..32], arg, .big);
    return out;
}

fn addressWord(address: Address) u256 {
    return std.mem.readInt(u160, &address.bytes, .big);
}

/// Comptime-specialized Plasma execution host over Guillotine's real `Evm`.
pub fn PlasmaHost(comptime chain: PlasmaChain, comptime profile: EvmProfile) type {
    const spec = comptime plasma.chainSpec(chain, plasma.PlasmaSpecId.DEFAULT);
    const BaseHost = host_common.ChainHost(spec, profile);

    return struct {
        const Self = @This();
        pub const Chain = chain;
        pub const Profile = profile;
        pub const Spec = spec;
        pub const Inner = BaseHost;

        inner: BaseHost,
        sponsor: ?SponsorConfig = null,
        gas_token: ?GasTokenConfig = null,

        pub fn init(allocator: std.mem.Allocator, database: *Database, block: Block) !Self {
            return .{ .inner = try BaseHost.init(allocator, database, try resolveBlock(chain, block)) };
        }

        pub fn deinit(self: *Self) void {
            self.inner.deinit();
        }

        pub fn setBlock(self: *Self, block: Block) error{WrongChain}!void {
            self.inner.setBlock(try resolveBlock(chain, block));
        }

        /// Execute a standard-lane transaction: the sender pays XPL, the base fee is burned.
        pub fn execute(self: *Self, tx: Transaction) !ExecutionReceipt {
            return self.inner.execute(tx);
        }

        /// Execute a zero-fee USDT0 call. `tx.fee` is ignored: the paymaster pays
        /// `base_fee + policy.priority_fee_per_gas` per gas and the sender pays zero XPL.
        pub fn executeSponsored(self: *Self, tx: Transaction) !SponsoredReceipt {
            const cfg = self.sponsor orelse return error.PaymasterNotConfigured;
            if (tx.sender.equals(cfg.paymaster)) return error.PaymasterCannotSelfSponsor;
            const call = try pm.validate(cfg.policy, cfg.token, .{
                .to = tx.to orelse return error.NotSponsoredToken,
                .value = tx.value,
                .gas_limit = tx.gas_limit,
                .input = tx.input,
            });
            const db = self.inner.database;
            const block = self.inner.block;
            const slot = pm.ledgerSlot(tx.sender);
            const used = pm.RateWindow.unpack(try db.get_storage(cfg.paymaster.bytes, slot));
            const window = try pm.admit(cfg.policy, used, block.timestamp);
            const tip = cfg.policy.priority_fee_per_gas;
            const price = std.math.add(u256, block.base_fee, tip) catch return error.FeeOverflow;
            const prefund = std.math.mul(u256, @as(u256, tx.gas_limit), price) catch return error.FeeOverflow;

            const depth = db.snapshot_depth();
            const snap = try db.create_snapshot();
            errdefer db.revert_to_depth(depth);
            moveBalance(db, cfg.paymaster, tx.sender, prefund) catch |err| switch (err) {
                error.InsufficientBalance => return error.PaymasterInsufficientBalance,
                else => return err,
            };
            var sponsored = tx;
            sponsored.kind = .eip1559;
            sponsored.fee = .{ .dynamic = .{ .max_fee_per_gas = price, .max_priority_fee_per_gas = tip } };
            var receipt = try self.inner.execute(sponsored);
            errdefer receipt.deinit(self.inner.allocator);

            const settlement = try plasma.fees.settle(
                .sponsored_zero,
                tx.gas_limit,
                receipt.gas_billed,
                block.base_fee,
                price,
            );
            try moveBalance(db, tx.sender, cfg.paymaster, settlement.payer_refund);
            try db.set_storage(cfg.paymaster.bytes, slot, window.pack());
            try db.commit_snapshot(snap);
            return .{ .receipt = receipt, .call = call, .settlement = settlement, .window = window };
        }

        fn tokenCall(self: *Self, cfg: GasTokenConfig, input: []const u8) !void {
            var result = try self.inner.executeSystemCall(cfg.paymaster, cfg.token, input, TOKEN_CALL_GAS);
            defer result.deinit(self.inner.allocator);
            if (!result.success) return error.GasTokenTransferFailed;
            // ERC-20 tokens return either nothing (USDT style) or an ABI `true`.
            if (result.output.len == 0) return;
            if (result.output.len != 32) return error.GasTokenTransferFailed;
            if (std.mem.readInt(u256, result.output[0..32], .big) != 1) return error.GasTokenTransferFailed;
        }

        /// Execute `tx` with XPL gas paid by the paymaster and charged to the sender in
        /// the configured token at `quote`. The sender must have approved the paymaster.
        /// The two token calls run as zero-gas system calls and are not billed.
        pub fn executeWithGasToken(self: *Self, tx: Transaction, quote: gt.Quote) !GasTokenReceipt {
            const cfg = self.gas_token orelse return error.GasTokenNotConfigured;
            if (tx.sender.equals(cfg.paymaster)) return error.PaymasterCannotSelfSponsor;
            const db = self.inner.database;
            const now = self.inner.block.timestamp;
            const max_fee = tx.fee.cap();
            const effective_price = try tx.fee.effectiveGasPrice(self.inner.block.base_fee);
            try gt.validateQuote(cfg.limits, quote, now);
            const token_prepay = try gt.prepay(quote, tx.gas_limit, max_fee);
            // Prefund only `gas_limit * effective_price` (the exact upfront deduction) so
            // `tx.sender` never observes inflated XPL balance from `(max_fee - effective_price)` mid-tx.
            const upfront = std.math.mul(u256, @as(u256, tx.gas_limit), effective_price) catch return error.FeeOverflow;
            const sender_word = addressWord(tx.sender);

            const depth = db.snapshot_depth();
            const snap = try db.create_snapshot();
            errdefer db.revert_to_depth(depth);
            const collector = addressWord(cfg.paymaster);
            const pull = abiCall(pm.SELECTOR_TRANSFER_FROM, 3, .{ sender_word, collector, token_prepay });
            try self.tokenCall(cfg, &pull);
            moveBalance(db, cfg.paymaster, tx.sender, upfront) catch |err| switch (err) {
                error.InsufficientBalance => return error.PaymasterInsufficientBalance,
                else => return err,
            };
            var exec_tx = tx;
            exec_tx.fee = switch (tx.fee) {
                .legacy => .{ .legacy = effective_price },
                .dynamic => |d| .{ .dynamic = .{
                    .max_fee_per_gas = effective_price,
                    .max_priority_fee_per_gas = @min(d.max_priority_fee_per_gas, effective_price),
                } },
            };
            var receipt = try self.inner.execute(exec_tx);
            errdefer receipt.deinit(self.inner.allocator);

            const settlement = try gt.settle(
                cfg.limits,
                quote,
                now,
                tx.gas_limit,
                receipt.gas_billed,
                max_fee,
                receipt.effective_gas_price,
            );
            moveBalance(db, tx.sender, cfg.paymaster, upfront - settlement.xpl_spent) catch |err| switch (err) {
                error.InsufficientBalance => return error.SenderSpentGasReserve,
                else => return err,
            };
            if (settlement.token_refund != 0) {
                const refund = abiCall(pm.SELECTOR_TRANSFER, 2, .{ sender_word, settlement.token_refund });
                try self.tokenCall(cfg, &refund);
            }
            try db.commit_snapshot(snap);
            return .{ .receipt = receipt, .settlement = settlement };
        }
    };
}

const testing = std.testing;

test "Plasma host resolves block defaults and rejects a foreign chain id" {
    const header = Block{
        .chain_id = 9_745,
        .number = 1,
        .timestamp = 1_756_928_217,
        .gas_limit = 36_000_000,
        .coinbase = plasma.system_contracts.MAINNET_BENEFICIARY,
        .base_fee = 875_000_000,
    };
    const resolved = try resolveBlock(.mainnet, header);
    try testing.expectEqual(@as(u256, 1), resolved.blob_base_fee);
    try testing.expect(resolved.base_fee_sink_override == null);
    try testing.expectError(error.WrongChain, resolveBlock(.testnet, header));
}

test "Plasma host moveBalance conserves wei and rejects overdraft" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    const from = Address.fromU256(0xA);
    const to = Address.fromU256(0xB);
    try db.set_account(from.bytes, .{
        .balance = 100,
        .nonce = 0,
        .code_hash = primitives.EMPTY_CODE_HASH,
        .storage_root = @splat(0),
    });
    try moveBalance(&db, from, to, 60);
    try testing.expectEqual(@as(u256, 40), (try db.get_account(from.bytes)).?.balance);
    try testing.expectEqual(@as(u256, 60), (try db.get_account(to.bytes)).?.balance);
    try testing.expectError(error.InsufficientBalance, moveBalance(&db, from, to, 41));
    try moveBalance(&db, from, from, 1_000);
    try testing.expectEqual(@as(u256, 40), (try db.get_account(from.bytes)).?.balance);
}

test "Plasma host abiCall encodes selector and words big-endian" {
    const data = abiCall(pm.SELECTOR_TRANSFER, 2, .{ addressWord(Address.fromU256(0xB0B)), 7 });
    try testing.expectEqualSlices(u8, &.{ 0xa9, 0x05, 0x9c, 0xbb }, data[0..4]);
    try testing.expectEqual(@as(u8, 0x0b), data[34]);
    try testing.expectEqual(@as(u8, 0x0b), data[35]);
    try testing.expectEqual(@as(u8, 7), data[67]);
    try testing.expectEqual(pm.SponsoredCall.transfer, try pm.classify(&data));
}
