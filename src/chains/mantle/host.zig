//! Mantle chain execution host integrating deposits, fee settlement, and EVM execution.
const std = @import("std");
const evm = @import("evm");
const m = evm.chains.mantle;
pub const deposits = @import("deposit.zig");
test {
    _ = deposits;
}
const common = @import("../host_common.zig");
const Address = common.Address;

test "Mantle Arsia MNT transfer charges sender and credits the four vaults" {
    const alloc = std.testing.allocator;
    var db = evm.Database.init(alloc);
    defer db.deinit();
    const sender = Address.fromU256(0xaa01);
    const recipient = Address.fromU256(0xaa02);
    try db.set_balance(sender.bytes, 1_000_000_000);
    try db.set_storage(m.system_contracts.ORACLE.bytes, 0, 10);
    try db.set_storage(m.system_contracts.L1_BLOCK.bytes, 1, 100);
    try db.set_storage(m.system_contracts.L1_BLOCK.bytes, 3, @as(u256, 1_000_000) << 96);
    try db.set_storage(m.system_contracts.L1_BLOCK.bytes, 8, (@as(u256, 1) << 64) + 7);
    var host = try MantleHost(.mainnet, .arsia, .portable).init(alloc, &db, .{
        .chain_id = 5000,
        .number = 100_000_000,
        .timestamp = m.hardforks.MAINNET.arsia + 2,
        .gas_limit = 200_000_000,
        .coinbase = m.system_contracts.SEQUENCER,
        .base_fee = 2,
    });
    defer host.deinit();
    var r = try host.execute(.{
        .sender = sender,
        .to = recipient,
        .gas_limit = 50_000,
        .value = 123,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = 5, .max_priority_fee_per_gas = 1 } },
    }, &.{ 2, 0xc0 });
    defer r.deinit(alloc);
    try std.testing.expect(r.success);
    try std.testing.expectEqual(@as(u64, 21_000), r.gas_used);
    try std.testing.expectEqual(@as(u256, 42_000), try db.get_balance(m.system_contracts.BASE.bytes));
    try std.testing.expectEqual(@as(u256, 21_000), try db.get_balance(m.system_contracts.SEQUENCER.bytes));
    try std.testing.expectEqual(@as(u256, 1_600_000), try db.get_balance(m.system_contracts.L1.bytes));
    try std.testing.expectEqual(@as(u256, 2_100_007), try db.get_balance(m.system_contracts.OPERATOR.bytes));
    try std.testing.expectEqual(@as(u256, 123), try db.get_balance(recipient.bytes));
    try std.testing.expectEqual(@as(u256, 996_236_870), try db.get_balance(sender.bytes));
    try db.set_storage(m.system_contracts.ORACLE.bytes, 0, 12);
    try db.set_storage(m.system_contracts.L1_BLOCK.bytes, 1, 500);
    var next = common.Transaction{
        .nonce = 2,
        .sender = sender,
        .to = recipient,
        .gas_limit = 50_000,
        .fee = .{ .legacy = 3 },
        .kind = .legacy,
    };
    try std.testing.expectError(error.NonceMismatch, host.execute(next, &.{0xc0}));
    try std.testing.expectEqual(@as(u256, 996_236_870), try db.get_balance(sender.bytes));
    next.nonce = 1;
    var second = try host.execute(next, &.{0xc0});
    defer second.deinit(alloc);
    try std.testing.expectEqual(@as(u256, 1_920_000), second.l1_fee_paid);
    try host.setBlock(host.inner.block);
    next.nonce = 2;
    var third = try host.execute(next, &.{0xc0});
    defer third.deinit(alloc);
    try std.testing.expectEqual(@as(u256, 9_600_000), third.l1_fee_paid);
}

fn Historical(comptime fork: m.hardforks.Fork) type {
    return struct {
        pub const State = struct {
            gas: m.fees.LegacyGas = .{},
            input: ?[]const u8 = null,
        };

        pub fn intrinsicInput(h: anytype, tx: common.Transaction) []const u8 {
            return h.hook_state.input orelse tx.input;
        }

        pub fn gasBudget(h: anytype, limit: u64, intrinsic: u64, floor: u64) !u64 {
            return h.hook_state.gas.budget(limit, intrinsic, floor);
        }

        pub fn gasUsed(h: anytype, limit: u64, left: u64, refund: u64, floor: u64) u64 {
            return h.hook_state.gas.used(fork, limit, left, refund, floor);
        }
    };
}

/// The caller supplies the signed wire envelope associated with its decoded transaction.
pub fn MantleHost(
    comptime network: m.hardforks.Network,
    comptime fork: m.hardforks.Fork,
    comptime profile: common.EvmProfile,
) type {
    const spec = m.chainSpec(network, fork);
    const Hooks = if (fork == .arsia) common.NoHooks else Historical(fork);
    const Inner = common.ChainHostWith(spec, profile, Hooks);
    return struct {
        const Self = @This();
        pub const Spec = spec;
        inner: Inner,
        cached: ?m.fees.Prices = null,

        pub fn init(alloc: std.mem.Allocator, db: *evm.Database, block: common.Block) !Self {
            return .{ .inner = try Inner.init(alloc, db, try header(block)) };
        }

        fn header(block: common.Block) !common.Block {
            if (block.chain_id != network.id()) return error.WrongChain;
            if (block.number < network.schedule().block) return error.BeforeBedrock;
            if (try network.schedule().at(block.timestamp) != fork) return error.WrongFork;
            if (block.base_fee_sink_override != null or block.fee_recipient_override != null)
                return error.InvalidFeeRecipient;
            if (block.excess_blob_gas != 0) return error.InvalidExcessBlobGas;
            var result = block;
            result.blob_base_fee = if (fork.ethereum().isAtLeast(.CANCUN)) 1 else 0;
            return result;
        }

        pub fn setBlock(self: *Self, block: common.Block) !void {
            self.inner.setBlock(try header(block));
            self.cached = null;
        }

        /// Apply pre-transaction system calls once, including in empty blocks.
        pub fn beginBlock(self: *Self, parent: [32]u8, beacon: ?[32]u8) !void {
            self.inner.vm.block_info.parent_hash = parent;
            self.inner.vm.block_info.beacon_root = beacon;
            try self.inner.vm.beginBlock();
        }

        pub fn executeDeposit(self: *Self, tx: deposits.Deposit) !common.ExecutionReceipt {
            return deposits.execute(network, &self.inner, tx);
        }

        pub fn deinit(self: *Self) void {
            self.inner.deinit();
        }

        pub fn execute(self: *Self, tx: common.Transaction, encoded: []const u8) !common.ExecutionReceipt {
            return executeUser(self, network, fork, tx, encoded);
        }
    };
}

fn pricesForTx(self: anytype, comptime fork: m.hardforks.Fork) !m.fees.Prices {
    const db = self.inner.database;
    if (fork != .arsia) return m.fees.Prices.read(db, fork);
    if (self.cached) |cached| {
        var p = cached;
        if (p.fjord(.arsia)) {
            p.ratio = try db.get_storage(m.system_contracts.ORACLE.bytes, 0);
        } else {
            // The first-Arsia-block closure re-reads legacy pricing slots per transaction.
            const legacy = try m.fees.Prices.read(db, .limb);
            p.base = legacy.base;
            p.scalar = legacy.scalar;
            p.overhead = legacy.overhead;
            p.ratio = legacy.ratio;
        }
        return p;
    }
    return m.fees.Prices.read(db, fork);
}

fn executeUser(
    self: anytype,
    comptime network: m.hardforks.Network,
    comptime fork: m.hardforks.Fork,
    tx: common.Transaction,
    encoded: []const u8,
) !common.ExecutionReceipt {
    if (encoded.len == 0) return error.EmptyEnvelope;
    if (tx.kind == .eip4844) return error.TxTypeNotSupported;
    if (tx.kind == .legacy and encoded[0] < 0xc0) return error.WrongEnvelope;
    if (tx.kind != .legacy and encoded[0] != @backingInt(tx.kind)) return error.WrongEnvelope;
    if (tx.kind == .eip1559 and tx.fee != .dynamic) return error.FeeTypeMismatch;
    const db = self.inner.database;
    const prices = try pricesForTx(self, fork);
    const l1 = try prices.dataFee(fork, encoded);
    const time = self.inner.block.timestamp;
    const v2 = network == .mainnet or time >= 1_720_594_800;
    const v3 = if (network == .mainnet) time >= network.schedule().everest else time >= 1_720_594_800;
    const sponsor = if (tx.kind == .eip1559) try m.meta.decode(
        tx.sender,
        tx.input,
        encoded,
        self.inner.block.number,
        time >= network.schedule().everest,
        v2,
        v3,
    ) else null;
    if (sponsor != null) try m.meta.validateMessage(tx, network.id(), encoded);
    if (fork != .arsia) return executeLegacy(self, network, tx, prices, l1, sponsor, v3);
    const limit = prices.operatorFee(tx.gas_limit);
    const reserve = try std.math.add(u256, l1, limit);
    const depth = db.snapshot_depth();
    const snapshot = try db.create_snapshot();
    errdefer db.revert_to_depth(depth);
    if (reserve != 0) {
        const balance = try db.get_balance(tx.sender.bytes);
        if (balance < reserve) return error.InsufficientBalance;
        try db.set_balance(tx.sender.bytes, balance - reserve);
    }
    var receipt = try self.inner.execute(tx);
    errdefer receipt.deinit(self.inner.allocator);
    const operator = prices.operatorFee(receipt.gas_used);
    try common.creditAccount(db, tx.sender, limit - operator);
    try common.creditAccount(db, m.system_contracts.L1, l1);
    try common.creditAccount(db, m.system_contracts.OPERATOR, operator);
    try db.commit_snapshot(snapshot);
    self.cached = prices;
    receipt.l1_fee_paid = l1;
    receipt.operator_fee_paid = operator;
    return receipt;
}
fn executeLegacy(
    self: anytype,
    comptime network: m.hardforks.Network,
    tx: common.Transaction,
    p: m.fees.Prices,
    l1: u256,
    sponsor: ?m.meta.Sponsor,
    v3: bool,
) !common.ExecutionReceipt {
    const db = self.inner.database;
    const price = try tx.fee.effectiveGasPrice(self.inner.block.base_fee);
    const ratio_u64 = std.math.cast(u64, p.ratio) orelse return error.FeeOverflow;
    const l1_gas_u64: u64 = if (price == 0) 0 else (std.math.cast(u64, l1 / price) orelse return error.FeeOverflow);
    self.inner.hook_state = .{
        .gas = .{ .ratio = ratio_u64, .l1 = l1_gas_u64 },
        .input = if (sponsor != null and v3) tx.input else null,
    };
    defer self.inner.hook_state.input = null;
    const depth = db.snapshot_depth();
    const snapshot = try db.create_snapshot();
    errdefer db.revert_to_depth(depth);
    try m.system_contracts.upgradeOwner(network, db, self.inner.block.timestamp);
    var message = tx;
    if (sponsor) |sp| {
        if (message.fee != .dynamic) return error.FeeTypeMismatch;
        const cap = try std.math.mul(u256, tx.gas_limit, tx.fee.cap());
        const contribution = sp.share(cap);
        const sender = try db.get_balance(tx.sender.bytes);
        if (sender < try std.math.add(u256, cap - contribution, tx.value)) return error.InsufficientBalance;
        if (try db.get_balance(sp.address.bytes) < contribution) return error.InsufficientSponsorBalance;
        if (sp.address.eql(tx.sender) and sender < cap) return error.InsufficientBalance;
        try move(db, sp.address, tx.sender, sp.share(try std.math.mul(u256, tx.gas_limit, price)));
        message.input = sp.payload;
        message.fee.dynamic.max_fee_per_gas = price;
    }
    var receipt = try self.inner.execute(message);
    errdefer receipt.deinit(self.inner.allocator);
    if (sponsor) |sp| {
        const refund = sp.share(try std.math.mul(u256, tx.gas_limit - receipt.gas_used, price));
        try move(db, tx.sender, sp.address, refund);
        if (try db.get_account(sp.address.bytes)) |sp_acc| {
            if (sp_acc.is_empty()) try db.delete_account(sp.address.bytes);
        }
        if (v3) {
            const paid = sp.share(try std.math.mul(u256, tx.gas_limit, price)) -% refund;
            var bytes: [32]u8 = undefined;
            std.mem.writeInt(u256, &bytes, paid, .big);
            const topic = 0xe57e5af44e0b977ac446043abcb6b8958c04a1004c91d7342e2870761b21af95;
            const addr = Address.fromU256(0xdeaddeaddeaddeaddeaddeaddeaddeaddead0000);
            try self.inner.vm.emit_log(addr, &.{ topic, sp.address.toU256(), tx.sender.toU256() }, &bytes);
        }
    }
    try db.commit_snapshot(snapshot);
    return receipt;
}

fn move(db: *evm.Database, from: Address, to: Address, amount: u256) !void {
    if (from.eql(to) or amount == 0) return;
    const balance = try db.get_balance(from.bytes);
    if (balance < amount) return error.InsufficientBalance;
    try db.set_balance(from.bytes, balance - amount);
    try common.creditAccount(db, to, amount);
}

test "Mantle before Everest verifies the sponsor and splits MNT debits and refunds" {
    const alloc = std.testing.allocator;
    var db = evm.Database.init(alloc);
    defer db.deinit();
    const sender = Address.fromU256(0x7e5f4552091a69125d5dfcb7b8c2659029395bdf);
    const sponsor = Address.fromU256(0x2b5ad5c4795c026514f8317c7a215e218dccd6cf);
    const to = Address.fromU256(0xc0de);
    try db.set_balance(sender.bytes, 1_000_000);
    try db.set_balance(sponsor.bytes, 500_000);
    try db.set_storage(m.system_contracts.ORACLE.bytes, 0, 3);
    var h = try MantleHost(.mainnet, .base_fee, .optimized).init(alloc, &db, .{
        .chain_id = 5000,
        .number = 70_000_000,
        .timestamp = m.hardforks.MAINNET.everest - 1,
        .gas_limit = 10_000_000,
        .coinbase = m.system_contracts.SEQUENCER,
        .base_fee = 1,
    });
    defer h.deinit();
    const wire =
        "02f8e7821388800105830320c894000000000000000000000000000000000000c0de03b88100" ++
        "000000000000000000000000004d616e746c654d6574615478507265666978f85f8405f5e100" ++
        "1980942b5ad5c4795c026514f8317c7a215e218dccd6cf1ca02f861523ae08169d06cfa4ebaa" ++
        "5226f0fa4b5f59384b1aeefdf11d113a7f8d77a07a7248370847b67225c58ed26015c1dc4c2a" ++
        "b75e038c9937ebc50d5d6e138680c080a099c56917987543b224c1f184e52b7049ee6f0202da" ++
        "355f107bfce4420813fb08a05e7bff5296fed72032aaa80d61803cf19f44ad42b04030547277" ++
        "d40ed84cde3e";
    var bytes: [wire.len / 2]u8 = undefined;
    _ = try std.fmt.hexToBytes(&bytes, wire);
    const payload = bytes[37..][0..129];
    const tx = common.Transaction{
        .sender = sender,
        .to = to,
        .value = 3,
        .gas_limit = 205_000,
        .input = payload,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = 5, .max_priority_fee_per_gas = 1 } },
    };
    var mismatch = tx;
    mismatch.value += 1;
    try std.testing.expectError(error.WrongEnvelope, h.execute(mismatch, &bytes));
    var r = try h.execute(tx, &bytes);
    defer r.deinit(alloc);
    try std.testing.expect(r.success);
    const used: u64 = 205_000 - ((205_000 - 63_000) / 3) * 3;
    try std.testing.expectEqual(used, r.gas_used);
    const refund = (205_000 - used) * 2;
    const sponsored = 410_000 / 4 - refund / 4;
    try std.testing.expectEqual(@as(u256, 500_000 - sponsored), try db.get_balance(sponsor.bytes));
    try std.testing.expectEqual(@as(u256, 1_000_000 - 3 - used * 2 + sponsored), try db.get_balance(sender.bytes));
    try std.testing.expectEqual(@as(u256, 3), try db.get_balance(to.bytes));
}

test "Mantle P256 call switches from RIP-7212 gas to EIP-7951 gas at Limb" {
    const alloc = std.testing.allocator;
    inline for (.{ m.hardforks.Fork.everest, m.hardforks.Fork.limb }, .{ 3450, 6900 }) |fork, gas| {
        var db = evm.Database.init(alloc);
        defer db.deinit();
        const sender = Address.fromU256(0xaa01);
        try db.set_balance(sender.bytes, 100_000);
        try db.set_storage(m.system_contracts.ORACLE.bytes, 0, 1);
        var h = try MantleHost(.mainnet, fork, .portable).init(alloc, &db, .{
            .chain_id = 5000,
            .number = 90_000_000,
            .timestamp = @field(m.hardforks.MAINNET, @tagName(fork)) + 2,
            .gas_limit = 100_000_000,
            .coinbase = m.system_contracts.SEQUENCER,
            .base_fee = 1,
        });
        defer h.deinit();
        var r = try h.execute(.{
            .kind = .legacy,
            .sender = sender,
            .to = Address.fromU256(0x100),
            .gas_limit = 80_000,
            .fee = .{ .legacy = 1 },
        }, &.{0xc0});
        defer r.deinit(alloc);
        try std.testing.expect(r.success);
        try std.testing.expectEqual(@as(u64, 21_000 + gas), r.gas_used);
        try std.testing.expectEqual(@as(usize, 0), r.output.len);
    }
}

test "Mantle Skadi block start stores both canonical roots in an empty block" {
    const alloc = std.testing.allocator;
    var db = evm.Database.init(alloc);
    defer db.deinit();
    const history = evm.historical_block_hashes;
    const beacon = evm.beacon_roots;
    var account = evm.Account.zero();
    account.nonce = 1;
    account.code_hash = try db.set_code(&history.HISTORY_CODE);
    try db.set_account(history.HISTORY_CONTRACT_ADDRESS.bytes, account);
    account.code_hash = try db.set_code(&beacon.BEACON_ROOTS_CODE);
    try db.set_account(beacon.BEACON_ROOTS_ADDRESS.bytes, account);
    const height = 90_000_000;
    const time = m.hardforks.MAINNET.skadi;
    var h = try MantleHost(.mainnet, .skadi, .portable).init(alloc, &db, .{
        .chain_id = 5000,
        .number = height,
        .timestamp = time,
        .gas_limit = 100_000_000,
        .base_fee = 1,
        .coinbase = m.system_contracts.SEQUENCER,
    });
    defer h.deinit();
    const parent: [32]u8 = @splat(0xac);
    const root: [32]u8 = @splat(0xbd);
    try h.beginBlock(parent, root);
    const stored = try db.get_storage(history.HISTORY_CONTRACT_ADDRESS.bytes, (height - 1) % 8191);
    try std.testing.expectEqual(std.mem.readInt(u256, &parent, .big), stored);
    const addr = beacon.BEACON_ROOTS_ADDRESS.bytes;
    try std.testing.expectEqual(@as(u256, time), try db.get_storage(addr, time % 8191));
    try std.testing.expectEqual(std.mem.readInt(u256, &root, .big), try db.get_storage(addr, time % 8191 + 8191));
}

test "Mantle mainnet block 104212666 reproduces the archived transfer and MNT fees" {
    const alloc = std.testing.allocator;
    var db = evm.Database.init(alloc);
    defer db.deinit();
    const sender = Address.fromU256(0x8bbafc8834800eb5e0572e6f41000f4ac60e09f7);
    const to = Address.fromU256(0xd2b5729f5b00102f184180c21417ace50536a2fe);
    try db.set_balance(sender.bytes, 0x19e687eefdc910438d);
    try db.set_nonce(sender.bytes, 41);
    const l1 = m.system_contracts.L1_BLOCK.bytes;
    try db.set_storage(m.system_contracts.ORACLE.bytes, 0, 0x14aa);
    try db.set_storage(l1, 1, 0xf268a85);
    try db.set_storage(l1, 3, @as(u256, 0x2943b) << 96);
    try db.set_storage(l1, 7, 0xa5bf694787817e);
    try db.set_storage(l1, 8, @as(u256, 100_000_000) << 64);
    var h = try MantleHost(.mainnet, .arsia, .portable).init(alloc, &db, .{
        .chain_id = 5000,
        .number = 104_212_666,
        .timestamp = 1_796_555_644,
        .gas_limit = 60_000_000,
        .base_fee = 0xba43b7400,
        .coinbase = m.system_contracts.SEQUENCER,
    });
    defer h.deinit();
    const wire =
        "02f874821388298401312d008545d964b80082520894d2b5729f5b00102f184180c21417ace50536a2fe" ++
        "87ca8132b032800080c001a0c877d08fca79c620ec545035f554d961768f7394a563284fd238a96c46b3" ++
        "2420a0047c19bf454fe2f3c6927185b1995cc59417555d131d87d8eaef124458309591";
    var bytes: [wire.len / 2]u8 = undefined;
    const raw = try std.fmt.hexToBytes(&bytes, wire);
    var r = try h.execute(.{
        .sender = sender,
        .to = to,
        .nonce = 41,
        .gas_limit = 21_000,
        .value = 0xca8132b0328000,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = 0x45d964b800, .max_priority_fee_per_gas = 0x1312d00 } },
    }, raw);
    defer r.deinit(alloc);
    try std.testing.expect(r.success);
    try std.testing.expectEqual(@as(u64, 21_000), r.gas_used);
    try std.testing.expectEqual(@as(u256, 0xba56ca100), r.effective_gas_price);
    try std.testing.expectEqual(@as(u256, 363_629_836_106_370), r.l1_fee_paid);
    try std.testing.expectEqual(@as(u256, 210_000_000_000_000), r.operator_fee_paid);
    try std.testing.expectEqual(@as(u256, 0x19e5b7a8ba8749a10b), try db.get_balance(sender.bytes));
    try std.testing.expectEqual(@as(u256, 0xca8132b0328000), try db.get_balance(to.bytes));
}
