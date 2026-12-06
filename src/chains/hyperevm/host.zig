//! Real-EVM execution host and E2E test suite for HyperEVM (Hyperliquid).
//!
//! Owned by the `chains` package module (`src/chains_package.zig`). Wraps
//! `host_common.ChainHost` with dual-block header checks, the zero-address coinbase, CoreWriter
//! deployment, HyperCore read precompiles backed by a `CoreState`, zero-gas-price system calls,
//! and `RawAction` log extraction.

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const host_common = @import("../host_common.zig");

const hyper = evm.chains.hyperevm;
pub const HyperEvmChain = hyper.HyperEvmChain;
pub const HlSpecId = hyper.HlSpecId;
pub const DualBlockKind = hyper.DualBlockKind;
pub const CoreState = hyper.CoreState;
pub const RawAction = hyper.core_writer.RawAction;
pub const EvmProfile = host_common.EvmProfile;
pub const Block = host_common.Block;
pub const Transaction = host_common.Transaction;
pub const ExecutionReceipt = host_common.ExecutionReceipt;
pub const Address = primitives.Address;
pub const Database = evm.Database;
pub const Account = evm.Account;

pub const BlockError = error{
    ChainIdMismatch,
    CoinbaseNotZero,
    BaseFeeBelowFloor,
    BaseFeeSinkOverride,
} || hyper.dual_block.HeaderError;

/// Validate a HyperEVM block header and classify it as a small or big block.
pub fn checkBlock(chain: HyperEvmChain, block: Block) BlockError!DualBlockKind {
    if (block.chain_id != chain.chainId()) return error.ChainIdMismatch;
    if (!block.coinbase.equals(hyper.system_contracts.COINBASE)) return error.CoinbaseNotZero;
    if (block.base_fee < hyper.eip1559.MIN_BASE_FEE) return error.BaseFeeBelowFloor;
    if (block.base_fee_sink_override) |sink| {
        if (sink != .burn) return error.BaseFeeSinkOverride;
    }
    return hyper.dual_block.verifyHeaderGas(chain, block.number, block.gas_limit, 0);
}

fn installCode(database: *Database, address: Address, code: []const u8) !void {
    const hash = try database.set_code(code);
    var account = (try database.get_account(address.bytes)) orelse Account.zero();
    account.code_hash = hash;
    try database.set_account(address.bytes, account);
}

/// Install the CoreWriter runtime bytecode at `0x3333...3333`, keeping balance and nonce.
pub fn installCoreWriter(database: *Database) !void {
    try installCode(database, hyper.core_writer.ADDRESS, &hyper.core_writer.RUNTIME_CODE);
}

/// Install the HYPE bridge system contract at `0x2222...2222`, keeping balance and nonce.
pub fn installHypeSystemContract(database: *Database) !void {
    const contracts = hyper.system_contracts;
    try installCode(database, contracts.HYPE_SYSTEM_ADDRESS, &contracts.HYPE_SYSTEM_CODE);
}

/// Iterator over the CoreWriter `RawAction` events of the last executed transaction.
pub fn RawActionIterator(comptime Log: type) type {
    return struct {
        logs: []const Log,
        index: usize = 0,

        pub fn next(self: *@This()) ?RawAction {
            while (self.index < self.logs.len) {
                const log = self.logs[self.index];
                self.index += 1;
                if (hyper.core_writer.parseRawActionLog(log.address, log.topics, log.data)) |action| {
                    return action;
                }
            }
            return null;
        }
    };
}

fn readDispatcher(comptime hl_spec: HlSpecId) type {
    return struct {
        fn execute(ctx: ?*anyopaque, call: evm.StatefulPrecompileCall) anyerror!?evm.StatefulPrecompileOutput {
            const index = hyper.read_abi.precompileIndex(call.address) orelse return null;
            const state: *const CoreState = @ptrCast(@alignCast(ctx orelse return null));
            const read = hyper.read_precompiles;
            return switch (try read.execute(call.allocator, state, hl_spec, index, call.input, call.gas_limit)) {
                .halt => .{ .status = .halt, .gas_used = call.gas_limit },
                .ok => |ok| .{ .status = .success, .gas_used = ok.gas_used, .output = ok.output },
            };
        }
    };
}

/// Comptime-specialized HyperEVM execution host over Guillotine's real `Evm`.
pub fn HyperEvmHost(
    comptime chain: HyperEvmChain,
    comptime hl_spec: HlSpecId,
    comptime profile: EvmProfile,
) type {
    const spec = comptime hyper.chainSpec(chain, hl_spec);
    const BaseHost = host_common.ChainHost(spec, profile);
    const LogSlice = @FieldType(@FieldType(BaseHost.Evm, "logs"), "items");
    const Log = @typeInfo(LogSlice).pointer.child;

    return struct {
        const Self = @This();
        pub const Chain = chain;
        pub const HlSpec = hl_spec;
        pub const Profile = profile;
        pub const Spec = spec;
        pub const Inner = BaseHost;
        pub const RawActions = RawActionIterator(Log);

        inner: BaseHost,

        pub fn init(allocator: std.mem.Allocator, database: *Database, block: Block) !Self {
            _ = try checkBlock(chain, block);
            return .{ .inner = try BaseHost.init(allocator, database, block) };
        }

        pub fn deinit(self: *Self) void {
            self.inner.deinit();
        }

        pub fn setBlock(self: *Self, block: Block) BlockError!void {
            _ = try checkBlock(chain, block);
            self.inner.setBlock(block);
        }

        /// Dual-block kind of the current block.
        pub fn blockKind(self: *const Self) BlockError!DualBlockKind {
            return checkBlock(chain, self.inner.block);
        }

        /// Attach the HyperCore state the read precompiles observe for this block. `state`
        /// must outlive every call executed while attached. Null detaches: read precompile
        /// calls then burn their gas, as calls a block did not record do.
        pub fn setCoreState(self: *Self, state: ?*const CoreState) void {
            const core = state orelse return self.inner.setStatefulPrecompileDispatcher(null);
            self.inner.setStatefulPrecompileDispatcher(.{
                .context = @constCast(core),
                .execute = readDispatcher(hl_spec).execute,
            });
        }

        /// Block pre-execution changes: installs CoreWriter at its activation block.
        pub fn applyPreExecutionChanges(self: *Self) !void {
            if (self.inner.block.number != chain.schedule().core_writer) return;
            try installCoreWriter(self.inner.database);
        }

        /// Execute a user transaction: base fee burned, priority fee to the zero address.
        pub fn execute(self: *Self, tx: Transaction) !ExecutionReceipt {
            return self.inner.execute(tx);
        }

        /// Execute a HyperCore system call (zero gas price, `BASEFEE` observes 0) from a system
        /// sender such as a token system address calling the linked ERC-20.
        pub fn executeSystemCall(
            self: *Self,
            sender: Address,
            target: Address,
            input: []const u8,
            gas_limit: u64,
        ) !ExecutionReceipt {
            if (!hyper.system_contracts.isSystemSender(sender)) return error.NotSystemSender;
            if (gas_limit > self.inner.block.gas_limit) return error.GasLimitExceedsBlockLimit;
            const block = self.inner.block;
            var zero_fee = block;
            zero_fee.base_fee = 0;
            self.inner.setBlock(zero_fee);
            defer self.inner.setBlock(block);
            return self.inner.executeSystemCall(sender, target, input, gas_limit);
        }

        /// CoreWriter `RawAction` events emitted by the last executed transaction. The
        /// iterator borrows the EVM's log buffer and is invalidated by the next execution.
        pub fn rawActions(self: *const Self) RawActions {
            return .{ .logs = self.inner.vm.logs.items };
        }
    };
}

// ============================================================================
// End-to-End Tests (Real Guillotine EVM + HyperEVM Consensus Rules)
// ============================================================================

const testing = std.testing;
const SENDER = Address.fromU256(0xA11CE);
const RECIPIENT = Address.fromU256(0xB0B);
const CONTRACT = Address.fromU256(0xC0DE);
const ETHER: u256 = 1_000_000_000_000_000_000;
const GWEI: u64 = 1_000_000_000;
const MRB_BLOCK: u64 = hyper.hardforks.MAINNET.mrb;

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

fn blockOf(kind: DualBlockKind, number: u64, base_fee: u64) Block {
    return .{
        .chain_id = 999,
        .number = number,
        .timestamp = 1_796_536_860,
        .gas_limit = kind.gasLimit(.mainnet, number),
        .coinbase = hyper.system_contracts.COINBASE,
        .base_fee = base_fee,
    };
}

fn balanceOf(db: *Database, addr: Address) !u256 {
    return if (try db.get_account(addr.bytes)) |acc| acc.balance else 0;
}

test "E2E HyperEvm: HYPE transfer burns base fee and sends priority fee to the zero address" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, 10 * ETHER, 0);

    const Host = HyperEvmHost(.mainnet, .V2, .optimized);
    var host = try Host.init(testing.allocator, &db, blockOf(.small, MRB_BLOCK, GWEI / 10));
    defer host.deinit();
    try testing.expectEqual(DualBlockKind.small, try host.blockKind());

    var receipt = try host.execute(.{
        .kind = .eip1559,
        .sender = SENDER,
        .to = RECIPIENT,
        .nonce = 0,
        .gas_limit = 50_000,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = GWEI, .max_priority_fee_per_gas = GWEI / 20 } },
        .value = ETHER,
    });
    defer receipt.deinit(testing.allocator);

    try testing.expect(receipt.success);
    try testing.expectEqual(@as(u64, 21_000), receipt.gas_used);
    try testing.expectEqual(@as(u256, 150_000_000), receipt.effective_gas_price);
    try testing.expectEqual(@as(u256, 21_000 * 100_000_000), receipt.base_fee_paid);
    try testing.expectEqual(@as(u256, 21_000 * 50_000_000), receipt.priority_fee_paid);

    const sender_bal = try balanceOf(&db, SENDER);
    const recip_bal = try balanceOf(&db, RECIPIENT);
    const zero_bal = try balanceOf(&db, primitives.ZERO_ADDRESS);
    try testing.expectEqual(ETHER, recip_bal);
    try testing.expectEqual(receipt.priority_fee_paid, zero_bal);
    // The base fee leaves the EVM supply; the priority fee stays in the zero address balance.
    try testing.expectEqual(10 * ETHER - receipt.base_fee_paid, sender_bal + recip_bal + zero_bal);
    const model = try hyper.fees.settle(50_000, receipt.gas_used, GWEI / 10, receipt.effective_gas_price);
    try testing.expectEqual(model.base_fee_burned, receipt.base_fee_paid);
    try testing.expectEqual(model.zero_address_credit, zero_bal);
}

test "E2E HyperEvm: dual-block gas limits gate transactions and headers are validated" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, 100 * ETHER, 0);
    // Infinite loop: JUMPDEST; PUSH1 0; JUMP.
    try seedContract(&db, CONTRACT, &.{ 0x5b, 0x60, 0x00, 0x56 });

    const Host = HyperEvmHost(.mainnet, .V2, .optimized);
    var bad = blockOf(.small, MRB_BLOCK, GWEI / 10);
    bad.gas_limit = 2_000_000;
    try testing.expectError(error.GasLimitMismatch, Host.init(testing.allocator, &db, bad));
    bad = blockOf(.small, MRB_BLOCK, GWEI / 10);
    bad.coinbase = RECIPIENT;
    try testing.expectError(error.CoinbaseNotZero, Host.init(testing.allocator, &db, bad));
    try testing.expectError(error.BaseFeeBelowFloor, Host.init(
        testing.allocator,
        &db,
        blockOf(.small, MRB_BLOCK, GWEI / 10 - 1),
    ));
    bad = blockOf(.small, MRB_BLOCK, GWEI / 10);
    bad.chain_id = 998;
    try testing.expectError(error.ChainIdMismatch, Host.init(testing.allocator, &db, bad));

    var host = try Host.init(testing.allocator, &db, blockOf(.small, MRB_BLOCK, GWEI / 10));
    defer host.deinit();
    const heavy = Transaction{
        .kind = .eip1559,
        .sender = SENDER,
        .to = CONTRACT,
        .nonce = 0,
        .gas_limit = 5_000_000,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = GWEI, .max_priority_fee_per_gas = 0 } },
    };
    // A 5M gas transaction does not fit a 3M small block.
    try testing.expectError(error.GasLimitExceedsBlockLimit, host.execute(heavy));

    // The same transaction fits the next big block and burns its whole gas limit.
    try host.setBlock(blockOf(.big, MRB_BLOCK + 1, GWEI / 10));
    try testing.expectEqual(DualBlockKind.big, try host.blockKind());
    var receipt = try host.execute(heavy);
    defer receipt.deinit(testing.allocator);
    try testing.expect(!receipt.success);
    try testing.expectEqual(@as(u64, 5_000_000), receipt.gas_used);
    try testing.expectEqual(@as(u256, 0), try balanceOf(&db, primitives.ZERO_ADDRESS));
}

test "E2E HyperEvm: CoreWriter deploys at its activation block and emits RawAction" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, 10 * ETHER, 0);
    const deploy_block = hyper.hardforks.MAINNET.core_writer;

    var action_buf: [128]u8 = undefined;
    const action = try hyper.core_writer.encodeAction(
        .{ .usd_class_transfer = .{ .ntl = 1_000_000, .to_perp = true } },
        &action_buf,
    );
    var calldata_buf: [256]u8 = undefined;
    const calldata = try hyper.core_writer.encodeSendRawAction(action, &calldata_buf);
    const fee = host_common.Fee{ .dynamic = .{ .max_fee_per_gas = GWEI, .max_priority_fee_per_gas = 0 } };

    const Host = HyperEvmHost(.mainnet, .V1, .optimized);
    var host = try Host.init(testing.allocator, &db, blockOf(.small, deploy_block - 1, GWEI / 10));
    defer host.deinit();

    // Before activation `0x3333...3333` is an empty account: the call succeeds and logs nothing.
    try host.applyPreExecutionChanges();
    var before = try host.execute(.{
        .sender = SENDER,
        .to = hyper.core_writer.ADDRESS,
        .nonce = 0,
        .gas_limit = 200_000,
        .fee = fee,
        .input = calldata,
    });
    defer before.deinit(testing.allocator);
    try testing.expect(before.success);
    var no_actions = host.rawActions();
    try testing.expect(no_actions.next() == null);

    try host.setBlock(blockOf(.small, deploy_block, GWEI / 10));
    try host.applyPreExecutionChanges();
    var after = try host.execute(.{
        .sender = SENDER,
        .to = hyper.core_writer.ADDRESS,
        .nonce = 1,
        .gas_limit = 200_000,
        .fee = fee,
        .input = calldata,
    });
    defer after.deinit(testing.allocator);
    try testing.expect(after.success);
    // Docs: "In practice the gas usage for a basic call will be ~47000."
    try testing.expect(after.gas_used > 45_000 and after.gas_used < 49_000);
    try testing.expect(after.gas_used > before.gas_used + 20_000);

    var actions = host.rawActions();
    const raw = actions.next() orelse return error.MissingRawAction;
    try testing.expect(raw.user.equals(SENDER));
    try testing.expectEqualSlices(u8, action, raw.data);
    const decoded = try hyper.core_writer.decodeAction(raw.data);
    try testing.expectEqual(@as(u64, 1_000_000), decoded.usd_class_transfer.ntl);
    try testing.expect(decoded.usd_class_transfer.to_perp);
    try testing.expect(actions.next() == null);
}
