//! Persistent Base Denim host using the OP transaction executor and the shared
//! real-EVM frame implementation. Native Base precompiles run in every frame.
const std = @import("std");
const evm = @import("evm");
const common = @import("chains/host_common.zig");
const profiles = @import("chains/evm_profiles.zig");
const frame = @import("chains/worldchain/host_support.zig");
const op = evm.layer2;
const executor = op.executor;
const Address = common.Address;
const native: op.base.native.Config = .{
    .spec = .DENIM,
    .activation_admin = op.base.BaseChain.mainnet.berylActivationAdmin().bytes,
};

pub const Host = struct {
    const Self = @This();
    pub const Spec = evm.chains.registry.BASE_SPEC;
    pub const Config = config();
    pub const Evm = evm.Evm(Config);
    allocator: std.mem.Allocator,
    database: *evm.Database,
    block: common.Block,
    vm: Evm,
    frame_output: []u8 = &.{},
    frame_created: ?Address = null,
    checkpoint_failure: ?anyerror = null,

    fn config() evm.EvmConfig {
        var cfg = profiles.buildEvmConfig(Spec, .portable);
        cfg.precompile_overrides = op.optimism.precompiles.overrides(evm.PrecompileOverride, .DENIM);
        cfg.stateful_precompile_addresses = op.base.native.warmAddresses(.DENIM);
        return cfg;
    }

    pub fn init(allocator: std.mem.Allocator, database: *evm.Database, block: common.Block) !Self {
        var vm = try Evm.init(allocator, database, frame.makeBlockInfo(block), .{
            .gas_limit = block.gas_limit,
            .coinbase = block.coinbase,
            .chain_id = block.chain_id,
            .allow_gas_price_below_base_fee = true,
        }, 0, Address.ZERO_ADDRESS);
        vm.setStatefulPrecompileDispatcher(@import("layer2/evm_host.zig").baseNativeDispatcher(&native));
        // C ABI handles start with empty state. Callers load predeploy code and
        // storage after creation; fork transitions require an existing prestate.
        return .{ .allocator = allocator, .database = database, .block = block, .vm = vm };
    }

    pub fn setBlock(self: *Self, block: common.Block) void {
        self.block = block;
        self.vm.setBlockInfo(frame.makeBlockInfo(block));
    }

    pub fn deinit(self: *Self) void {
        self.clearFrame();
        self.vm.deinit();
    }

    pub fn clearFrame(self: *Self) void {
        self.allocator.free(self.frame_output);
        self.frame_output = &.{};
        self.frame_created = null;
    }

    pub fn configure(_: *Self, spec: op.OpSpecId) !void {
        if (spec != .DENIM) return error.SpecMismatch;
    }

    pub const Token = u64;
    pub fn checkpoint(self: *Self) !Token {
        return self.database.create_snapshot();
    }
    pub fn rollback(self: *Self, token: Token) void {
        self.database.revert_to_snapshot(token) catch |err| {
            self.checkpoint_failure = err;
        };
    }
    pub fn commit(self: *Self, token: Token) void {
        self.database.commit_snapshot(token) catch |err| {
            self.checkpoint_failure = err;
        };
    }
    pub fn caller(self: *Self, address: Address) !op.optimism.deposit.CallerState {
        const acc = (try self.database.get_account(address.bytes)) orelse evm.Account.zero();
        return .{ .balance = acc.balance, .nonce = acc.nonce };
    }
    pub fn setCaller(self: *Self, address: Address, state: op.optimism.deposit.CallerState) !void {
        var acc = (try self.database.get_account(address.bytes)) orelse evm.Account.zero();
        acc.balance = state.balance;
        acc.nonce = state.nonce;
        try self.database.set_account(address.bytes, acc);
    }
    pub fn credit(self: *Self, address: Address, amount: u256) !void {
        try common.creditAccount(self.database, address, amount);
    }
    pub const Finalization = struct {
        succeeded: bool = false,
        pub fn deinit(_: *@This(), _: std.mem.Allocator) void {}
    };
    pub fn finalize(self: *Self, effects: *const Finalization) !void {
        if (effects.succeeded) {
            var it = self.vm.self_destruct.iterator();
            while (it.next()) |entry| try self.database.delete_account(entry.key_ptr.bytes);
        }
        for (self.vm.consensus_touched.items) |address| {
            if (try self.database.get_account(address.bytes)) |account| {
                if (account.is_empty()) try self.database.delete_account(address.bytes);
            }
        }
    }
    pub fn executeFrame(self: *Self, tx: executor.Transaction) !executor.Result {
        var effects = Finalization{};
        const result = try self.executeFrameBeforeFees(tx, &effects);
        try self.finalize(&effects);
        return result;
    }
    pub fn executeFrameBeforeFees(self: *Self, tx: executor.Transaction, effects: *Finalization) !executor.Result {
        try Spec.validateTxGasLimit(tx.gas_limit);
        return frame.Frame(Self).execute(self, tx, effects);
    }
    pub const Receipt = struct {
        success: bool,
        gas_used: u64,
        created_address: ?Address,
        output: []u8,
        pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
            allocator.free(self.output);
        }
    };
    pub fn execute(self: *Self, info: op.optimism.L1BlockInfo, tx: executor.Transaction) !Receipt {
        self.clearFrame();
        self.checkpoint_failure = null;
        const result = try executor.execute(self, info, .DENIM, tx, self.block.coinbase);
        if (self.checkpoint_failure) |err| return err;
        const output = self.frame_output;
        self.frame_output = &.{};
        return .{
            .success = result.outcome == .success,
            .gas_used = result.gas_used,
            .created_address = self.frame_created,
            .output = output,
        };
    }
};

test "Base adapter pins Denim and canonical chain limits" {
    try std.testing.expectEqual(@as(u32, 24_576), Host.Config.max_bytecode_size);
    try std.testing.expectEqual(evm.Hardfork.OSAKA, Host.Config.eips.hardfork);
}
