//! OP Stack execution host backed by Guillotine's EVM and in-memory `Database`.
//!
//! Implements the host contract documented in executor.zig: `executor.execute(&host, ...)`
//! runs deposits and user transactions with OP Stack fee rules, and this host runs the
//! EVM frame (`Evm.call`) against `database`.
//!
//! Module layout: this file is the root of its own test artifact
//! (`layer2-evm-host-tests`, run by `zig build test-layer2`). It imports only `std`,
//! `voltaire`, and `evm`, and reaches the layer 2 code through `evm.layer2`, because the
//! `evm` module already owns src/layer2/mod.zig and a file may belong to one module only.
//!
//! | Concern                         | Handling                                                    |
//! |---------------------------------|-------------------------------------------------------------|
//! | Specs                           | Bedrock through Azul. One comptime `Evm` per `OpSpecId`:    |
//! |                                 | specs that share an Ethereum fork (Fjord and Granite on     |
//! |                                 | CANCUN, Isthmus and Jovian on PRAGUE) differ in precompiles |
//! | Ethereum fork                   | `spec.toEthHardfork()`: MERGE, SHANGHAI, CANCUN, PRAGUE,    |
//! |                                 | OSAKA (Azul: EIP-7825 user tx gas cap, EIP-7951 6900 gas)   |
//! | OP precompiles (Fjord+:         | `optimism/precompiles.zig` `overrides(spec)` installed as   |
//! | P256VERIFY, BN254/BLS limits)   | `EvmConfig.precompile_overrides`; `Evm` consults them       |
//! |                                 | before its fork's own set in every frame, nested included   |
//! | Invalid deposit                 | `Result.invalid`: the executor includes a failed deposit    |
//! | Checkpoints                     | `Database` snapshots (O(1) to open, rollback costs the      |
//! |                                 | writes undone); refused over foreign snapshots              |
//! | Fees                            | settled by the executor; the frame runs through             |
//! |                                 | `Evm.inner_call`, which moves no gas money                  |
//! | Transaction processing          | `runFrame`: intrinsic gas, nonce, EIP-2929/2930 warm set,   |
//! |                                 | EIP-7702 authorizations, refunds, EIP-7623 floor            |
//! | Block system calls (4788, 2935) | disabled here; they belong to block processing              |
//!
//! During execution BALANCE(origin) reads the balance after the executor's up-front
//! debit of gas_limit * price and the L1 and operator fees.
const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");

const layer2 = evm.layer2;
const executor = layer2.executor;
const deposits = layer2.optimism.deposit;
const precompiles = layer2.optimism.precompiles;
const OpSpecId = layer2.OpSpecId;
const Address = primitives.Address;
const Database = evm.Database;
const Account = evm.Account;
const Hardfork = evm.Hardfork;
/// `PrecompileOverride` from src/evm_config.zig, the element type of
/// `EvmConfig.precompile_overrides`.
const PrecompileOverride = @typeInfo(@FieldType(evm.EvmConfig, "precompile_overrides")).pointer.child;

/// Block fields the EVM reads (opcodes BLOCKHASH..BLOBBASEFEE).
pub const Block = struct {
    /// CHAINID. A u64: Base Sepolia is 84532.
    chain_id: u64,
    number: u64,
    timestamp: u64,
    gas_limit: u64,
    coinbase: Address,
    base_fee: u256,
    prev_randao: [32]u8 = @as([32]u8, @splat(0)),
    /// BLOBBASEFEE. Null selects the spec default: 1 from Ecotone on (an L2 block has
    /// no blob gas, so its blob base fee is MIN_BASE_FEE_PER_BLOB_GAS), else 0.
    blob_base_fee: ?u64 = null,
    /// Hashes of recent ancestors, newest first (see BlockInfo.block_hashes).
    block_hashes: []const [32]u8 = &.{},
};

/// EIP-3860 MAX_INITCODE_SIZE. Enforced from Shanghai (OP Stack Canyon) on only.
const MAX_INITCODE_SIZE: usize = 49_152;
/// Frame gas capacity: `block_gas_limit` sizes `Frame.GasType` (i64 above 2^31-1).
const EVM_GAS_CAPACITY: u64 = std.math.maxInt(i64);
// Native stack protection for top-level frames is provided by `Evm.runInnerWithRoots`.

/// EIP-2930 and EIP-7702 intrinsic gas. Every listed address, storage key and
/// authorization tuple is charged, duplicates included. Saturating: a list whose
/// cost does not fit is above every gas limit.
fn listIntrinsicGas(tx: executor.Transaction) u128 {
    var gas: u128 = 0;
    for (tx.access_list) |entry| {
        gas +|= executor.ACCESS_LIST_ADDRESS_COST;
        gas +|= @as(u128, executor.ACCESS_LIST_STORAGE_KEY_COST) *| entry.storage_keys.len;
    }
    gas +|= @as(u128, executor.AUTHORIZATION_COST) *| tx.authorization_list.len;
    return gas;
}

/// Run `instance.inner_call(params)` with the same native-stack protection as
/// `Evm.call`: directly on the caller's stack when its bounds are known and it has
/// room (spilling deep call chains to the EVM's reusable large-stack worker), or on
/// the large-stack worker immediately when stack bounds are unknown or too small.
pub fn innerCallOnFrameStack(
    allocator: std.mem.Allocator,
    comptime Evm: type,
    instance: *Evm,
    params: anytype,
) !@typeInfo(@TypeOf(Evm.inner_call)).@"fn".return_type.? {
    _ = allocator;
    return instance.runInnerWithRoots(params);
}

pub fn baseNativeDispatcher(cfg: *const layer2.base.native.Config) evm.StatefulPrecompileDispatcher {
    const Adapter = struct {
        fn bridgeHost(h: *const evm.StatefulHost) layer2.base.native.context.StatefulHost {
            const Inner = struct {
                fn sload(ctx: *anyopaque, addr: [20]u8, slot: u256) anyerror!layer2.base.native.context.SlotRead {
                    const host_ptr: *const evm.StatefulHost = @ptrCast(@alignCast(ctx));
                    const r = try host_ptr.sload(host_ptr.context, Address{ .bytes = addr }, slot);
                    return .{ .value = r.value, .original = r.original, .is_cold = r.is_cold };
                }
                fn sstore(ctx: *anyopaque, addr: [20]u8, slot: u256, value: u256) anyerror!void {
                    const host_ptr: *const evm.StatefulHost = @ptrCast(@alignCast(ctx));
                    try host_ptr.sstore(host_ptr.context, Address{ .bytes = addr }, slot, value);
                }
                fn tload(ctx: *anyopaque, addr: [20]u8, slot: u256) anyerror!u256 {
                    const host_ptr: *const evm.StatefulHost = @ptrCast(@alignCast(ctx));
                    return host_ptr.tload(host_ptr.context, Address{ .bytes = addr }, slot);
                }
                fn tstore(ctx: *anyopaque, addr: [20]u8, slot: u256, value: u256) anyerror!void {
                    const host_ptr: *const evm.StatefulHost = @ptrCast(@alignCast(ctx));
                    try host_ptr.tstore(host_ptr.context, Address{ .bytes = addr }, slot, value);
                }
                fn accountHasCode(ctx: *anyopaque, addr: [20]u8) anyerror!layer2.base.native.context.AccountRead {
                    const host_ptr: *const evm.StatefulHost = @ptrCast(@alignCast(ctx));
                    const r = try host_ptr.account_has_code(host_ptr.context, Address{ .bytes = addr });
                    return .{ .has_code = r.has_code, .is_cold = r.is_cold };
                }
                fn installMarker(ctx: *anyopaque, addr: [20]u8, code: []const u8) anyerror!bool {
                    const host_ptr: *const evm.StatefulHost = @ptrCast(@alignCast(ctx));
                    return host_ptr.install_marker(host_ptr.context, Address{ .bytes = addr }, code);
                }
                fn emitLog(ctx: *anyopaque, addr: [20]u8, topics: []const u256, data: []const u8) anyerror!void {
                    const host_ptr: *const evm.StatefulHost = @ptrCast(@alignCast(ctx));
                    try host_ptr.emit_log(host_ptr.context, Address{ .bytes = addr }, topics, data);
                }
                fn createSnapshot(ctx: *anyopaque) anyerror!layer2.base.native.context.Snapshot {
                    const host_ptr: *const evm.StatefulHost = @ptrCast(@alignCast(ctx));
                    const s = try host_ptr.create_snapshot(host_ptr.context);
                    return .{
                        .journal_id = s.journal_id,
                        .db_depth = s.db_depth,
                        .logs_len = s.logs_len,
                        .refund = s.refund,
                    };
                }
                fn revertSnapshot(ctx: *anyopaque, snap: layer2.base.native.context.Snapshot) anyerror!void {
                    const host_ptr: *const evm.StatefulHost = @ptrCast(@alignCast(ctx));
                    try host_ptr.revert_snapshot(host_ptr.context, .{
                        .journal_id = snap.journal_id,
                        .db_depth = snap.db_depth,
                        .logs_len = snap.logs_len,
                        .refund = snap.refund,
                    });
                }
            };
            return .{
                .context = @ptrCast(@constCast(h)),
                .sload = Inner.sload,
                .sstore = Inner.sstore,
                .tload = Inner.tload,
                .tstore = Inner.tstore,
                .account_has_code = Inner.accountHasCode,
                .install_marker = Inner.installMarker,
                .emit_log = Inner.emitLog,
                .create_snapshot = Inner.createSnapshot,
                .revert_snapshot = Inner.revertSnapshot,
            };
        }

        fn execute(ctx_ptr: ?*anyopaque, call: evm.StatefulPrecompileCall) anyerror!?evm.StatefulPrecompileOutput {
            const config_ptr: *const layer2.base.native.Config = @ptrCast(@alignCast(ctx_ptr orelse return null));
            const host_copy = call.host;
            const kind: layer2.base.native.context.CallKind = switch (call.kind) {
                .call => .call,
                .staticcall => .staticcall,
                .delegatecall => .delegatecall,
                .callcode => .callcode,
            };
            const maybe_out = try layer2.base.native.execute(config_ptr, .{
                .kind = kind,
                .address = call.address.bytes,
                .caller = call.caller.bytes,
                .origin = call.origin.bytes,
                .value = call.value,
                .is_static = call.is_static,
                .gas_limit = call.gas_limit,
                .chain_id = call.chain_id,
                .timestamp = call.timestamp,
                .input = call.input,
                .allocator = call.allocator,
                .host = bridgeHost(&host_copy),
            });
            const out = maybe_out orelse return null;
            return .{
                .status = switch (out.status) {
                    .success => .success,
                    .revert => .revert,
                    .halt => .halt,
                },
                .gas_used = out.gas_used,
                .refund = out.refund,
                .output = out.output,
            };
        }
    };
    return .{
        .context = @ptrCast(@constCast(cfg)),
        .execute = Adapter.execute,
    };
}

fn evmConfig(comptime spec: OpSpecId) evm.EvmConfig {
    return .{
        .eips = .{ .hardfork = spec.toEthHardfork() },
        .block_gas_limit = EVM_GAS_CAPACITY,
        .precompile_overrides = precompiles.overrides(PrecompileOverride, spec),
        .enable_beacon_roots = false,
        .enable_historical_block_hashes = false,
        .enable_validator_deposits = false,
        .enable_validator_withdrawals = false,
    };
}

pub const Host = struct {
    allocator: std.mem.Allocator,
    database: *Database,
    block: Block,
    spec: ?OpSpecId = null,
    /// Database snapshot IDs of the open checkpoints, oldest first. Checkpoint i is
    /// the database snapshot at depth i: no foreign snapshot sits below or between them.
    saved: std.ArrayList(u64) = .empty,
    /// First checkpoint rollback/commit failure recorded during host operation.
    checkpoint_failure: ?anyerror = null,

    /// Opaque checkpoint handle. Valid until it or an older checkpoint is committed
    /// or rolled back.
    pub const Token = struct { index: usize };

    pub fn init(allocator: std.mem.Allocator, database: *Database, block: Block) Host {
        return .{ .allocator = allocator, .database = database, .block = block };
    }

    /// Free the checkpoint list. Checkpoints still open stay open in `database`.
    pub fn deinit(self: *Host) void {
        self.saved.deinit(self.allocator);
    }

    /// Select the spec for the next transaction. Every OpSpecId has its own `Evm`
    /// instantiation with the spec's Ethereum fork and OP precompile overrides.
    pub fn configure(self: *Host, spec: OpSpecId) !void {
        self.spec = spec;
    }

    /// Force-deploy the Canyon CREATE2 deployer bytecode (`0x13b0d85c...ef2`) into
    /// `self.database` (irregular Canyon activation-block transition).
    pub fn applyCanyonTransition(self: *Host) !void {
        try layer2.base.transitions.applyCanyonCreate2Deployer(self.database, Account);
    }

    /// Install the Denim BaseTime implementation (`0xc0d3...0030`) and link the proxy
    /// (`0x4200...0030`) once (idempotent if already linked).
    pub fn ensureBaseTimePredeploy(self: *Host) !void {
        try layer2.base.transitions.ensureBaseTimePredeploy(self.database, Account);
    }

    /// True when the database's open snapshots are exactly this host's checkpoints.
    fn ownsSnapshots(self: *const Host) bool {
        const open = self.database.snapshots.items;
        if (open.len != self.saved.items.len) return false;
        for (open, self.saved.items) |snapshot, id| {
            if (snapshot.id != id) return false;
        }
        return true;
    }

    /// Open a database snapshot: O(1), no copy of state. Refused while any snapshot
    /// other than this host's own is open, or an ephemeral view is active: a
    /// rollback here would undo, or be undone by, that work.
    pub fn checkpoint(self: *Host) !Token {
        if (self.checkpoint_failure) |err| return err;
        const db = self.database;
        if (db.overlay_active or !self.ownsSnapshots()) return error.DatabaseBusy;
        try self.saved.ensureUnusedCapacity(self.allocator, 1);
        const id = try db.create_snapshot();
        self.saved.appendAssumeCapacity(id);
        evm.invariant.assert(
            db.snapshots.items.len == self.saved.items.len,
            "layer2 Host.checkpoint: snapshot count out of sync",
        );
        return .{ .index = self.saved.items.len - 1 };
    }

    /// Surface any recorded checkpoint rollback or commit error to callers.
    pub fn checkFailure(self: *const Host) !void {
        if (self.checkpoint_failure) |err| return err;
    }

    /// Restore the state saved by `token` and drop it and every newer checkpoint.
    /// Restores accounts, storage (with its non-zero slot counts), transient storage
    /// and code; never allocates.
    pub fn rollback(self: *Host, token: Token) void {
        if (token.index >= self.saved.items.len) {
            evm.log.err("layer2 host: rollback of a released checkpoint {d}", .{token.index});
            if (self.checkpoint_failure == null) self.checkpoint_failure = error.InvalidCheckpoint;
            return;
        }
        if (!self.ownsSnapshots()) {
            evm.log.err(
                "layer2 host: database snapshots changed under checkpoint {d}; not rolled back",
                .{token.index},
            );
            if (self.checkpoint_failure == null) self.checkpoint_failure = error.SnapshotOutOfSync;
            return;
        }
        self.database.revert_to_depth(token.index);
        self.saved.shrinkRetainingCapacity(token.index);
        evm.invariant.assert(
            self.database.snapshots.items.len == self.saved.items.len,
            "layer2 Host.rollback: snapshot count out of sync",
        );
    }

    /// Keep the current state and drop `token` and every newer checkpoint.
    pub fn commit(self: *Host, token: Token) void {
        if (token.index >= self.saved.items.len) {
            evm.log.err("layer2 host: commit of a released checkpoint {d}", .{token.index});
            if (self.checkpoint_failure == null) self.checkpoint_failure = error.InvalidCheckpoint;
            return;
        }
        if (!self.ownsSnapshots()) {
            evm.log.err("layer2 host: database snapshots changed under checkpoint {d}; not committed", .{token.index});
            if (self.checkpoint_failure == null) self.checkpoint_failure = error.SnapshotOutOfSync;
            return;
        }
        // Newest first, so each commit closes the top snapshot. `ownsSnapshots` proved
        // every ID is open, so `commit_snapshot` (whose only error is an unknown ID)
        // succeeds.
        while (self.saved.items.len > token.index) {
            const id = self.saved.items[self.saved.items.len - 1];
            self.database.commit_snapshot(id) catch |err| {
                evm.log.err("layer2 host: commit of checkpoint {d} failed: {s}", .{ token.index, @errorName(err) });
                if (self.checkpoint_failure == null) self.checkpoint_failure = err;
                return;
            };
            self.saved.items.len -= 1;
        }
        evm.invariant.assert(
            self.saved.items.len == token.index and self.database.snapshots.items.len == token.index,
            "layer2 Host.commit: snapshot depth mismatch after commit",
        );
    }

    pub fn caller(self: *Host, address: Address) !deposits.CallerState {
        const account = (try self.database.get_account(address.bytes)) orelse Account.zero();
        return .{ .balance = account.balance, .nonce = account.nonce };
    }

    pub fn setCaller(self: *Host, address: Address, state: deposits.CallerState) !void {
        var account = (try self.database.get_account(address.bytes)) orelse Account.zero();
        account.balance = state.balance;
        account.nonce = state.nonce;
        try self.database.set_account(address.bytes, account);
    }

    /// Add `amount` wei. A zero credit leaves no account behind (EIP-161 removes a
    /// touched empty account at the end of the transaction).
    pub fn credit(self: *Host, address: Address, amount: u256) !void {
        if (amount == 0) return;
        var account = (try self.database.get_account(address.bytes)) orelse Account.zero();
        account.balance = std.math.add(u256, account.balance, amount) catch return error.BalanceOverflow;
        try self.database.set_account(address.bytes, account);
    }

    /// Account destructions and EIP-161 empty-account pruning must observe
    /// post-fee balances after the executor credits fee vaults and coinbase.
    pub const Finalization = struct {
        touches: std.ArrayList(Address) = .empty,
        destructions: std.ArrayList(Address) = .empty,

        pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
            self.touches.deinit(allocator);
            self.destructions.deinit(allocator);
        }
    };

    pub fn finalize(self: *Host, effects: *const Finalization) !void {
        for (effects.destructions.items) |addr| {
            try self.database.delete_account(addr.bytes);
        }
        // Every OP Stack spec (Bedrock onward) is past Spurious Dragon (EIP-161).
        for (effects.touches.items) |addr| {
            if (try self.database.get_account(addr.bytes)) |account| {
                if (account.is_empty()) {
                    try self.database.delete_account(addr.bytes);
                }
            }
        }
    }

    pub fn executeFrame(self: *Host, tx: executor.Transaction) !executor.Result {
        var effects = Finalization{};
        defer effects.deinit(self.allocator);
        const result = try self.executeFrameBeforeFees(tx, &effects);
        try self.finalize(&effects);
        return result;
    }

    pub fn executeFrameBeforeFees(self: *Host, tx: executor.Transaction, effects: *Finalization) !executor.Result {
        const spec = self.spec orelse return error.NotConfigured;
        switch (spec) {
            inline else => |comptime_spec| return self.runFrame(comptime_spec, tx, effects),
        }
    }

    /// Apply an EIP-7702 authorization list (execution-specs Prague `set_delegation`)
    /// and warm every recovered authority. Invalid tuples are skipped. Returns the
    /// refund for authorities that already existed.
    fn applyAuthorizations(
        self: *Host,
        comptime hardfork: Hardfork,
        access_list: anytype,
        list: []const executor.Authorization,
    ) !u64 {
        // The intrinsic gas check already paid for the list.
        var unmetered: i64 = std.math.maxInt(i64);
        var processor = evm.AuthorizationProcessor{
            .db = self.database,
            .chain_id = self.block.chain_id,
            .gas_remaining = &unmetered,
            .eips = .{ .hardfork = hardfork },
        };
        var applied = try processor.processAuthorizationListWithResults(self.allocator, list);
        defer applied.deinit(self.allocator);
        for (applied.results) |tuple| {
            if (tuple.authority) |authority| try access_list.pre_warm_addresses(&[_]Address{authority});
        }
        return std.math.cast(u64, applied.refund) orelse error.AuthorizationRefundOutOfRange;
    }

    /// One transaction's EVM execution, in the order of execution-specs
    /// `process_transaction`: intrinsic checks, sender nonce, warm set, authorization
    /// list, message call, refunds and the EIP-7623 floor. The authorization list is
    /// applied outside the message call's snapshot, so a reverting call keeps it.
    fn runFrame(
        self: *Host,
        comptime spec: OpSpecId,
        tx: executor.Transaction,
        effects: *Finalization,
    ) !executor.Result {
        const hardfork = comptime spec.toEthHardfork();
        const config = comptime evmConfig(spec);
        const Evm = evm.Evm(config);
        const eips = evm.Eips{ .hardfork = hardfork };
        const is_deposit = tx.deposit != null;
        const is_create = !tx.is_call;
        const price = try executor.gasPrice(tx);
        if (tx.base_fee != self.block.base_fee) return error.BaseFeeMismatch;
        if (tx.gas_limit > EVM_GAS_CAPACITY) return error.GasLimitExceedsEvmCapacity;
        // EIP-7825 (Osaka / Base Azul): per-transaction gas limit cap applies to user
        // transactions only; L1-originated deposits are exempt (base/base handler).
        if (!is_deposit) try eips.validate_transaction_gas_limit(tx.gas_limit);
        if (tx.is_call != (tx.to != null)) return error.CallTargetMismatch;
        if (tx.authorization_list.len != 0 and (comptime !hardfork.isAtLeast(.PRAGUE))) {
            return error.AuthorizationListUnsupported;
        }

        var origin = (try self.database.get_account(tx.sender.bytes)) orelse Account.zero();
        // Transaction validity. For a user transaction it is a rejection (revm
        // `InvalidTransaction`); for a deposit it is a failed deposit on every spec
        // (op-revm `catch_error_failed_deposit`).
        const tokens = eips.tokens_in_calldata(tx.input);
        const calldata_gas = eips.calldata_gas_cost(tokens, is_create, tx.input.len);
        const intrinsic_wide = @as(u128, eips.intrinsic_gas_cost(is_create)) + calldata_gas +| listIntrinsicGas(tx);
        const floor = eips.floor_gas_cost(tokens);
        const below_intrinsic = tx.gas_limit < intrinsic_wide or tx.gas_limit < floor;
        // EIP-3860 from Shanghai (Canyon) on; Bedrock and Regolith have no init code limit.
        const has_shanghai = comptime hardfork.isAtLeast(.SHANGHAI);
        const initcode_too_large = has_shanghai and is_create and tx.input.len > MAX_INITCODE_SIZE;
        if (is_deposit) {
            const nonce_overflow = !tx.is_call and origin.nonce == std.math.maxInt(u64);
            if (below_intrinsic or initcode_too_large or tx.value > origin.balance or nonce_overflow) {
                return .{ .outcome = .halt, .gas_used = tx.gas_limit, .invalid = true };
            }
        } else {
            if (below_intrinsic) return error.IntrinsicGasTooLow;
            if (initcode_too_large) return error.CreateInitCodeSizeLimit;
            // EIP-3607 (revm `RejectCallerWithCode`): a sender with code cannot originate,
            // except an EIP-7702 delegated EOA on Prague+.
            const has_non_empty_code = !std.mem.allEqual(u8, &origin.code_hash, 0) and
                !std.mem.eql(u8, &origin.code_hash, &primitives.EMPTY_CODE_HASH);
            if (has_non_empty_code or origin.delegated_address != null) {
                if (comptime !hardfork.isAtLeast(.PRAGUE)) return error.SenderHasCode;
                if (origin.delegated_address == null) {
                    const code = try self.database.get_code(origin.code_hash);
                    _ = evm.AuthorizationProcessor.parseDelegationDesignator(code) catch return error.SenderHasCode;
                }
            }
        }
        const intrinsic: u64 = @intCast(intrinsic_wide);
        const execution_gas = tx.gas_limit - intrinsic;

        // Every executed transaction increments the sender nonce once, before the
        // authorization list (a self-sponsored authorization sees the new nonce). The
        // executor already did so for a CALL deposit.
        if (!(is_deposit and tx.is_call)) {
            if (origin.nonce == std.math.maxInt(u64)) return error.NonceOverflow;
            origin.nonce += 1;
            try self.database.set_account(tx.sender.bytes, origin);
        }

        const block_info = evm.BlockInfo{
            .chain_id = self.block.chain_id,
            .number = self.block.number,
            .timestamp = self.block.timestamp,
            .difficulty = 0,
            .gas_limit = self.block.gas_limit,
            .coinbase = self.block.coinbase,
            .base_fee = self.block.base_fee,
            .prev_randao = self.block.prev_randao,
            .blob_base_fee = self.block.blob_base_fee orelse if (comptime spec.isAtLeast(.ECOTONE)) 1 else 0,
            .block_hashes = self.block.block_hashes,
        };
        const context = evm.TransactionContext{
            .gas_limit = tx.gas_limit,
            .coinbase = self.block.coinbase,
            // Not read during execution: CHAINID reads BlockInfo.chain_id (u64). Set only
            // when the field is wide enough for every chain ID.
            .chain_id = if (comptime std.math.maxInt(@FieldType(evm.TransactionContext, "chain_id")) >=
                std.math.maxInt(u64)) self.block.chain_id else 0,
            .allow_gas_price_below_base_fee = true,
        };
        var instance = try Evm.init(self.allocator, self.database, block_info, context, price, tx.sender);
        defer instance.deinit();
        // EIP-1153: transient storage lives in the database and ends with the transaction.
        defer self.database.clear_transient_storage();

        const native_cfg: layer2.base.native.Config = .{
            .spec = spec,
            .activation_admin = if (layer2.base.BaseChain.fromChainId(self.block.chain_id)) |chain|
                chain.berylActivationAdmin().bytes
            else
                null,
        };
        if (comptime spec.isAtLeast(.BERYL)) {
            instance.setStatefulPrecompileDispatcher(baseNativeDispatcher(&native_cfg));
        }

        // EIP-2929 warm set: sender, destination, coinbase (EIP-3651), this spec's
        // precompiles including the OP overrides and Base native singletons, then the EIP-2930 access list.
        try eips.pre_warm_transaction_addresses(&instance.access_list, tx.sender, tx.to, self.block.coinbase);
        const last_precompile = comptime evm.precompiles.lastContiguousPrecompile(hardfork);
        var precompile: u16 = 0x01;
        while (precompile <= last_precompile) : (precompile += 1) {
            try instance.access_list.pre_warm_addresses(&[_]Address{Address.fromU256(precompile)});
        }
        if (comptime hardfork.isAtLeast(.OSAKA)) {
            try instance.access_list.pre_warm_addresses(&[_]Address{evm.precompiles.P256VERIFY_ADDRESS});
        }
        if (comptime spec.isAtLeast(.BERYL)) {
            try instance.access_list.pre_warm_addresses(layer2.base.native.warmAddresses(spec));
        }
        if (comptime config.enable_precompiles) {
            inline for (config.precompile_overrides) |override| {
                try instance.access_list.pre_warm_addresses(&[_]Address{override.address});
            }
        }
        for (tx.access_list) |entry| {
            try instance.access_list.pre_warm_addresses(&[_]Address{entry.address});
            for (entry.storage_keys) |key| _ = try instance.access_list.access_storage_slot(entry.address, key);
        }

        var authorization_refund: u64 = 0;
        if (tx.authorization_list.len != 0) {
            authorization_refund = try self.applyAuthorizations(hardfork, &instance.access_list, tx.authorization_list);
        }
        // EIP-7702: the delegate of a delegated destination starts warm. After the
        // authorization list, which can change the delegation.
        try instance.warmDelegatedTarget(tx.to);

        const params: evm.CallParams = if (tx.to) |to|
            .{ .call = .{ .caller = tx.sender, .to = to, .value = tx.value, .input = tx.input, .gas = execution_gas } }
        else
            .{ .create = .{ .caller = tx.sender, .value = tx.value, .init_code = tx.input, .gas = execution_gas } };
        // The creation transaction's nonce is already incremented and its intrinsic
        // gas paid CreateGas and the init code words.
        if (is_create) instance.tx_sender_nonce_incremented = true;
        self.database.failure = null;
        const depth = self.database.snapshot_depth();
        var result = try innerCallOnFrameStack(self.allocator, Evm, &instance, params);
        defer if (result.trace) |*trace| trace.deinit();
        if (instance.host_failure) |err| {
            // Not a transaction outcome. The executor rolls back its checkpoint, which
            // needs every snapshot the frame opened closed first.
            if (self.database.snapshot_depth() > depth) self.database.revert_to_depth(depth);
            return err;
        }
        if (self.database.snapshot_depth() != depth) {
            if (self.database.snapshot_depth() > depth) self.database.revert_to_depth(depth);
            return error.FrameSnapshotImbalance;
        }
        if (result.gas_left > execution_gas) return error.GasAccountingMismatch;

        if (result.success) {
            // SELFDESTRUCT records the account; deferred to `finalize` after fee settlement.
            var destructions = instance.self_destruct.iterator();
            while (destructions.next()) |entry| {
                try effects.destructions.append(self.allocator, entry.key_ptr.*);
            }
        }
        // EIP-161 (every OP Stack spec is past Spurious Dragon): defer empty-account
        // pruning until after fee settlement so touched fee recipients / coinbase observe
        // their credited balances (preserving storage when credited, pruning when 0).
        try instance.touchForPruning(self.block.coinbase);
        std.mem.swap(std.ArrayList(Address), &effects.touches, &instance.consensus_touched);

        // EIP-3529 refund cap on the whole transaction's gas. The authorization refund
        // counts whatever the outcome; execution refunds only on success.
        const used_before_refund = tx.gas_limit - result.gas_left;
        const refund_counter = authorization_refund +| (if (result.success) instance.gas_refund_counter else 0);
        const refund_cap = eips.eip_3529_gas_refund_cap(used_before_refund, refund_counter);
        const gas_used = @max(used_before_refund - refund_cap, floor);

        // REVERT and an exceptional halt are told apart by what the frame did, never by
        // the gas it left: `REVERT(0, 0)` can end with no gas at all, and that is
        // still a revert.
        const outcome: deposits.Outcome = if (result.success) .success else if (result.reverted) .revert else .halt;
        return .{ .outcome = outcome, .gas_used = gas_used };
    }
};

// ============================================================================
// End-to-end tests: executor.execute / executeBase over the real EVM.
// ============================================================================

const testing = std.testing;
const constants = layer2.optimism.constants;
const hardforks = layer2.base.hardforks;
const L1BlockInfo = layer2.optimism.L1BlockInfo;
const DepositTransactionParts = layer2.optimism.DepositTransactionParts;

const ETHER: u256 = 1_000_000_000_000_000_000;
const GWEI: u256 = 1_000_000_000;

test "REVERT(0, 0) with exactly zero gas left is a revert; out-of-gas and INVALID are halts" {
    // PUSH1 0, PUSH1 0, REVERT costs 6 gas. A gas limit of 21,006 leaves the frame
    // with nothing when REVERT runs, which a gas-based guess reads as a halt.
    const revert_code = [_]u8{ 0x60, 0x00, 0x60, 0x00, 0xfd };
    // PUSH1 1, PUSH1 0, SSTORE, then the same REVERT with data left to spare.
    const store_then_revert = [_]u8{ 0x60, 0x01, 0x60, 0x00, 0x55, 0x60, 0x00, 0x60, 0x00, 0xfd };
    const cases = [_]struct { code: []const u8, gas_limit: u64, outcome: deposits.Outcome }{
        .{ .code = &revert_code, .gas_limit = 21_006, .outcome = .revert },
        .{ .code = &revert_code, .gas_limit = 60_000, .outcome = .revert },
        .{ .code = &store_then_revert, .gas_limit = 100_000, .outcome = .revert },
        // One gas short of the block: out of gas before REVERT runs.
        .{ .code = &revert_code, .gas_limit = 21_005, .outcome = .halt },
        .{ .code = &revert_code, .gas_limit = 21_000, .outcome = .halt },
        // INVALID and a stack underflow consume everything: halts.
        .{ .code = &.{0xfe}, .gas_limit = 60_000, .outcome = .halt },
        .{ .code = &.{0x01}, .gas_limit = 60_000, .outcome = .halt },
        // SSTORE without its 20,000 gas: out of gas, a halt with gas spent.
        .{ .code = &store_then_revert, .gas_limit = 30_000, .outcome = .halt },
        .{ .code = &.{0x00}, .gas_limit = 21_000, .outcome = .success },
    };
    for (cases) |case| {
        var db = Database.init(testing.allocator);
        defer db.deinit();
        const target = Address.fromU256(0xC0DE);
        try db.set_account(
            target.bytes,
            .{
                .balance = 0,
                .code_hash = try db.set_code(case.code),
                .storage_root = @as([32]u8, @splat(0)),
                .nonce = 1,
            },
        );
        var host = Host.init(
            testing.allocator,
            &db,
            .{
                .chain_id = 8453,
                .number = 1,
                .timestamp = hardforks.MAINNET.ecotone,
                .gas_limit = 30_000_000,
                .coinbase = constants.SEQUENCER_FEE_VAULT_ADDRESS,
                .base_fee = 1_000_000,
            },
        );
        defer host.deinit();

        const sender = Address.fromU256(0xA11CE);
        const tx = executor.Transaction{
            .sender = sender,
            .envelope = &.{ 0x7e, 0x01 },
            .gas_limit = case.gas_limit,
            .base_fee = 1_000_000,
            .value = 0,
            .to = target,
            .deposit = DepositTransactionParts.deposit(@as([32]u8, @splat(7)), @intCast(ETHER), false),
        };
        const result = try executor.executeBase(
            &host,
            L1BlockInfo.empty(),
            8453,
            hardforks.MAINNET.ecotone,
            tx,
            constants.SEQUENCER_FEE_VAULT_ADDRESS,
        );
        try testing.expectEqual(case.outcome, result.outcome);
        // A revert and a halt both undo the frame's storage writes.
        try testing.expectEqual(@as(u256, 0), try db.get_storage(target.bytes, 0));
        // The deposit is included either way: its mint stays and the nonce moves.
        try testing.expectEqual(ETHER, try db.get_balance(sender.bytes));
        try testing.expectEqual(@as(u64, 1), try db.get_nonce(sender.bytes));
        try testing.expectEqual(@as(usize, 0), db.snapshot_depth());
    }
}

test "EIP-161 on the OP Stack: an empty account touched by a deposit's call is deleted" {
    // PUSH1 0 (x5), PUSH20 empty, PUSH2 0xffff, CALL, POP, STOP: a zero-value call.
    const empty = Address{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0xE0} };
    const code = [_]u8{ 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x73 } ++ empty.bytes ++ [_]u8{ 0x61, 0xff, 0xff, 0xf1, 0x50, 0x00 };
    const untouched = Address.fromU256(0xE1E1);
    for ([_]bool{ true, false }) |call_succeeds| {
        var db = Database.init(testing.allocator);
        defer db.deinit();
        const target = Address.fromU256(0xC0DE);
        // The failing variant ends in INVALID instead of STOP.
        var variant = code;
        if (!call_succeeds) variant[variant.len - 1] = 0xfe;
        try db.set_account(
            target.bytes,
            .{
                .balance = 0,
                .code_hash = try db.set_code(&variant),
                .storage_root = @as([32]u8, @splat(0)),
                .nonce = 1,
            },
        );
        try db.set_account(empty.bytes, Account.zero());
        try db.set_account(untouched.bytes, Account.zero());
        var host = Host.init(
            testing.allocator,
            &db,
            .{
                .chain_id = 8453,
                .number = 1,
                .timestamp = hardforks.MAINNET.ecotone,
                .gas_limit = 30_000_000,
                .coinbase = constants.SEQUENCER_FEE_VAULT_ADDRESS,
                .base_fee = 1_000_000,
            },
        );
        defer host.deinit();

        const tx = executor.Transaction{
            .sender = Address.fromU256(0xA11CE),
            .envelope = &.{ 0x7e, 0x01 },
            .gas_limit = 200_000,
            .base_fee = 1_000_000,
            .value = 0,
            .to = target,
            .deposit = DepositTransactionParts.deposit(@as([32]u8, @splat(7)), @intCast(ETHER), false),
        };
        const result = try executor.executeBase(
            &host,
            L1BlockInfo.empty(),
            8453,
            hardforks.MAINNET.ecotone,
            tx,
            constants.SEQUENCER_FEE_VAULT_ADDRESS,
        );
        try testing.expectEqual(if (call_succeeds) deposits.Outcome.success else deposits.Outcome.halt, result.outcome);
        // Touched and empty: deleted, unless the touching frame failed.
        try testing.expectEqual(!call_succeeds, db.account_exists(empty.bytes));
        try testing.expect(db.account_exists(untouched.bytes));
    }
}

test "Base Mainnet and Sepolia deposit: mint, value transfer, CALL, CHAINID as u64" {
    const cases = [_]struct { chain_id: u64, timestamp: u64 }{
        .{ .chain_id = 8453, .timestamp = hardforks.MAINNET.ecotone },
        .{ .chain_id = 84532, .timestamp = hardforks.SEPOLIA.ecotone },
    };
    for (cases) |case| {
        var db = Database.init(testing.allocator);
        defer db.deinit();
        // CALLVALUE PUSH1 0 SSTORE CHAINID PUSH1 1 SSTORE STOP
        const code = [_]u8{ 0x34, 0x60, 0x00, 0x55, 0x46, 0x60, 0x01, 0x55, 0x00 };
        const target = Address.fromU256(0xC0DE);
        try db.set_account(
            target.bytes,
            .{ .balance = 0, .code_hash = try db.set_code(&code), .storage_root = @as([32]u8, @splat(0)), .nonce = 1 },
        );
        var host = Host.init(
            testing.allocator,
            &db,
            .{
                .chain_id = case.chain_id,
                .number = 1,
                .timestamp = case.timestamp,
                .gas_limit = 30_000_000,
                .coinbase = constants.SEQUENCER_FEE_VAULT_ADDRESS,
                .base_fee = 1_000_000,
            },
        );
        defer host.deinit();

        const sender = Address.fromU256(0xA11CE);
        const tx = executor.Transaction{
            .sender = sender,
            .envelope = &.{ 0x7e, 0x01 },
            .gas_limit = 100_000,
            .base_fee = 1_000_000,
            .value = ETHER / 10,
            .to = target,
            .deposit = DepositTransactionParts.deposit(@as([32]u8, @splat(7)), @intCast(ETHER), false),
        };
        const result = try executor.executeBase(
            &host,
            L1BlockInfo.empty(),
            case.chain_id,
            case.timestamp,
            tx,
            constants.SEQUENCER_FEE_VAULT_ADDRESS,
        );
        try testing.expectEqual(deposits.Outcome.success, result.outcome);
        // 21000 + CALLVALUE 2 + PUSH1 3 + SSTORE 22100 + CHAINID 2 + PUSH1 3 + SSTORE 22100.
        try testing.expectEqual(@as(u64, 65_210), result.gas_used);
        try testing.expectEqual(ETHER - ETHER / 10, try db.get_balance(sender.bytes));
        try testing.expectEqual(@as(u64, 1), try db.get_nonce(sender.bytes));
        try testing.expectEqual(ETHER / 10, try db.get_balance(target.bytes));
        try testing.expectEqual(ETHER / 10, try db.get_storage(target.bytes, 0));
        try testing.expectEqual(@as(u256, case.chain_id), try db.get_storage(target.bytes, 1));
        // Deposits pay no fees.
        for ([_]Address{ constants.SEQUENCER_FEE_VAULT_ADDRESS, constants.BASE_FEE_VAULT_ADDRESS, constants.L1_FEE_VAULT_ADDRESS, constants.OPERATOR_FEE_VAULT_ADDRESS }) |vault| {
            try testing.expect(!db.account_exists(vault.bytes));
        }
    }
}

test "deposit that halts is a failed deposit: mint and nonce kept, frame effects and value discarded" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    // PUSH1 1 PUSH1 0 SSTORE INVALID
    const code = [_]u8{ 0x60, 0x01, 0x60, 0x00, 0x55, 0xfe };
    const target = Address.fromU256(0xBAD);
    try db.set_account(
        target.bytes,
        .{ .balance = 0, .code_hash = try db.set_code(&code), .storage_root = @as([32]u8, @splat(0)), .nonce = 1 },
    );
    const sender = Address.fromU256(0xA11CE);
    try db.set_account(
        sender.bytes,
        .{ .balance = 5, .code_hash = @as([32]u8, @splat(0)), .storage_root = @as([32]u8, @splat(0)), .nonce = 3 },
    );
    var host = Host.init(
        testing.allocator,
        &db,
        .{
            .chain_id = 8453,
            .number = 1,
            .timestamp = hardforks.MAINNET.ecotone,
            .gas_limit = 30_000_000,
            .coinbase = constants.SEQUENCER_FEE_VAULT_ADDRESS,
            .base_fee = 7,
        },
    );
    defer host.deinit();
    const tx = executor.Transaction{
        .sender = sender,
        .envelope = &.{0x7e},
        .gas_limit = 80_000,
        .base_fee = 7,
        .value = 1_000,
        .to = target,
        .deposit = DepositTransactionParts.deposit(@as([32]u8, @splat(8)), 2_000, false),
    };
    const result = try executor.executeBase(
        &host,
        L1BlockInfo.empty(),
        8453,
        hardforks.MAINNET.ecotone,
        tx,
        constants.SEQUENCER_FEE_VAULT_ADDRESS,
    );
    try testing.expectEqual(deposits.Outcome.halt, result.outcome);
    try testing.expectEqual(@as(u64, 80_000), result.gas_used);
    try testing.expectEqual(@as(u256, 2_005), try db.get_balance(sender.bytes));
    try testing.expectEqual(@as(u64, 4), try db.get_nonce(sender.bytes));
    try testing.expectEqual(@as(u256, 0), try db.get_balance(target.bytes));
    try testing.expectEqual(@as(u256, 0), try db.get_storage(target.bytes, 0));

    // A deposit below intrinsic gas is also a failed deposit, without running the EVM.
    var short = tx;
    short.gas_limit = 20_000;
    const failed = try executor.executeBase(
        &host,
        L1BlockInfo.empty(),
        8453,
        hardforks.MAINNET.ecotone,
        short,
        constants.SEQUENCER_FEE_VAULT_ADDRESS,
    );
    try testing.expectEqual(@as(u64, 20_000), failed.gas_used);
    try testing.expectEqual(@as(u256, 4_005), try db.get_balance(sender.bytes));
    try testing.expectEqual(@as(u64, 5), try db.get_nonce(sender.bytes));
}

test "EIP-1559 user transaction: L1 data fee and vault routing with exact balances" {
    const cases = [_]struct { chain_id: u64, timestamp: u64 }{
        .{ .chain_id = 8453, .timestamp = hardforks.MAINNET.ecotone },
        .{ .chain_id = 84532, .timestamp = hardforks.SEPOLIA.ecotone },
    };
    for (cases) |case| {
        var db = Database.init(testing.allocator);
        defer db.deinit();
        // GASPRICE PUSH1 0 SSTORE STOP
        const code = [_]u8{ 0x3a, 0x60, 0x00, 0x55, 0x00 };
        const target = Address.fromU256(0xC0DE);
        try db.set_account(
            target.bytes,
            .{ .balance = 0, .code_hash = try db.set_code(&code), .storage_root = @as([32]u8, @splat(0)), .nonce = 1 },
        );
        const sender = Address.fromU256(0xA11CE);
        const funded = ETHER;
        try db.set_account(
            sender.bytes,
            .{
                .balance = funded,
                .code_hash = @as([32]u8, @splat(0)),
                .storage_root = @as([32]u8, @splat(0)),
                .nonce = 9,
            },
        );
        const coinbase = constants.SEQUENCER_FEE_VAULT_ADDRESS;
        const base_fee: u64 = 1_000_000_000;
        var host = Host.init(
            testing.allocator,
            &db,
            .{
                .chain_id = case.chain_id,
                .number = 12,
                .timestamp = case.timestamp,
                .gas_limit = 30_000_000,
                .coinbase = coinbase,
                .base_fee = base_fee,
            },
        );
        defer host.deinit();

        var info = L1BlockInfo.empty();
        info.l1_base_fee = 30 * GWEI;
        info.l1_base_fee_scalar = 1_368;
        info.l1_blob_base_fee = 1;
        info.l1_blob_base_fee_scalar = 810_949;
        const envelope = [_]u8{0x02} ++ @as([100]u8, @splat(0x5a));
        var cost_info = info;
        const l1_fee = cost_info.calculateTxL1Cost(&envelope, .ECOTONE);
        try testing.expect(l1_fee > 0);

        const tx = executor.Transaction{
            .sender = sender,
            .envelope = &envelope,
            .gas_limit = 60_000,
            .fee = .{ .dynamic = .{ .max_fee_per_gas = 5 * GWEI, .max_priority_fee_per_gas = GWEI / 2 } },
            .base_fee = base_fee,
            .value = 12_345,
            .nonce = 9,
            .to = target,
        };
        const result = try executor.executeBase(&host, info, case.chain_id, case.timestamp, tx, coinbase);
        try testing.expectEqual(deposits.Outcome.success, result.outcome);
        // 21000 + GASPRICE 2 + PUSH1 3 + SSTORE 22100.
        const gas_used: u256 = 43_105;
        try testing.expectEqual(@as(u64, 43_105), result.gas_used);
        const price = base_fee + GWEI / 2;
        try testing.expectEqual(price, try db.get_storage(target.bytes, 0));
        try testing.expectEqual(funded - 12_345 - gas_used * price - l1_fee, try db.get_balance(sender.bytes));
        try testing.expectEqual(@as(u64, 10), try db.get_nonce(sender.bytes));
        try testing.expectEqual(@as(u256, 12_345), try db.get_balance(target.bytes));
        try testing.expectEqual(gas_used * (GWEI / 2), try db.get_balance(coinbase.bytes));
        try testing.expectEqual(gas_used * base_fee, try db.get_balance(constants.BASE_FEE_VAULT_ADDRESS.bytes));
        try testing.expectEqual(l1_fee, try db.get_balance(constants.L1_FEE_VAULT_ADDRESS.bytes));
        // Ecotone has no operator fee: no OperatorFeeVault account is created.
        try testing.expect(!db.account_exists(constants.OPERATOR_FEE_VAULT_ADDRESS.bytes));
    }
}

test "user transaction rejections leave state untouched" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    const sender = Address.fromU256(0xA11CE);
    try db.set_account(
        sender.bytes,
        .{ .balance = ETHER, .code_hash = @as([32]u8, @splat(0)), .storage_root = @as([32]u8, @splat(0)), .nonce = 2 },
    );
    var host = Host.init(
        testing.allocator,
        &db,
        .{
            .chain_id = 8453,
            .number = 1,
            .timestamp = hardforks.MAINNET.canyon,
            .gas_limit = 30_000_000,
            .coinbase = constants.SEQUENCER_FEE_VAULT_ADDRESS,
            .base_fee = 100,
        },
    );
    defer host.deinit();
    var tx = executor.Transaction{
        .sender = sender,
        .envelope = &.{ 0x01, 0x01 },
        .gas_limit = 21_000,
        .fee = .{ .legacy = 100 },
        .base_fee = 100,
        .nonce = 1,
        .to = Address.fromU256(0xB0B),
    };
    try testing.expectError(
        error.NonceTooLow,
        executor.executeBase(
            &host,
            L1BlockInfo.empty(),
            8453,
            hardforks.MAINNET.canyon,
            tx,
            constants.SEQUENCER_FEE_VAULT_ADDRESS,
        ),
    );
    tx.nonce = 2;
    tx.gas_limit = 20_999;
    try testing.expectError(
        error.IntrinsicGasTooLow,
        executor.executeBase(
            &host,
            L1BlockInfo.empty(),
            8453,
            hardforks.MAINNET.canyon,
            tx,
            constants.SEQUENCER_FEE_VAULT_ADDRESS,
        ),
    );
    tx.gas_limit = 21_000;
    tx.value = ETHER;
    try testing.expectError(
        error.InsufficientBalance,
        executor.executeBase(
            &host,
            L1BlockInfo.empty(),
            8453,
            hardforks.MAINNET.canyon,
            tx,
            constants.SEQUENCER_FEE_VAULT_ADDRESS,
        ),
    );
    try testing.expectEqual(ETHER, try db.get_balance(sender.bytes));
    try testing.expectEqual(@as(u64, 2), try db.get_nonce(sender.bytes));
    try testing.expect(!db.account_exists(constants.SEQUENCER_FEE_VAULT_ADDRESS.bytes));
    try testing.expectEqual(@as(usize, 0), host.saved.items.len);

    // A plain transfer then succeeds and pays exactly 21000 gas.
    tx.value = 1;
    const result = try executor.executeBase(
        &host,
        L1BlockInfo.empty(),
        8453,
        hardforks.MAINNET.canyon,
        tx,
        constants.SEQUENCER_FEE_VAULT_ADDRESS,
    );
    try testing.expectEqual(@as(u64, 21_000), result.gas_used);
    try testing.expectEqual(ETHER - 1 - 21_000 * 100, try db.get_balance(sender.bytes));
    try testing.expectEqual(@as(u256, 21_000 * 100), try db.get_balance(constants.BASE_FEE_VAULT_ADDRESS.bytes));
    try testing.expectEqual(@as(u64, 3), try db.get_nonce(sender.bytes));
}

test "CREATE user transaction increments the sender nonce once" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    const sender = Address.fromU256(0xA11CE);
    try db.set_account(
        sender.bytes,
        .{ .balance = ETHER, .code_hash = @as([32]u8, @splat(0)), .storage_root = @as([32]u8, @splat(0)), .nonce = 0 },
    );
    var host = Host.init(
        testing.allocator,
        &db,
        .{
            .chain_id = 8453,
            .number = 1,
            .timestamp = hardforks.MAINNET.ecotone,
            .gas_limit = 30_000_000,
            .coinbase = constants.SEQUENCER_FEE_VAULT_ADDRESS,
            .base_fee = 0,
        },
    );
    defer host.deinit();
    // PUSH1 0 PUSH1 0 RETURN: deploys empty code.
    const tx = executor.Transaction{
        .sender = sender,
        .envelope = &.{ 0x01, 0x02 },
        .gas_limit = 100_000,
        .fee = .{ .legacy = 0 },
        .base_fee = 0,
        .is_call = false,
        .input = &.{ 0x60, 0x00, 0x60, 0x00, 0xf3 },
    };
    const result = try executor.executeBase(
        &host,
        L1BlockInfo.empty(),
        8453,
        hardforks.MAINNET.ecotone,
        tx,
        constants.SEQUENCER_FEE_VAULT_ADDRESS,
    );
    try testing.expectEqual(deposits.Outcome.success, result.outcome);
    try testing.expectEqual(@as(u64, 1), try db.get_nonce(sender.bytes));
}

test "Fjord P256VERIFY at 0x100: nested STATICCALL verifies the RIP-7212 vector; before Fjord 0x100 is empty" {
    // RIP-7212 reference vector (go-ethereum p256Verify.json "CallP256Verify").
    var input: [160]u8 = undefined;
    _ = try std.fmt.hexToBytes(&input, "4cee90eb86eaa050036147a12d49004b6b9c72bd725d39d4785011fe190f0b4d" ++
        "a73bd4903f0ce3b639bbbf6e8e80d16931ff4bcf5993d58468e8fb19086e8cac" ++
        "36dbcd03009df8c59286b162af3bd7fcc0450c9aa81be5d10d312af6c66b1d60" ++
        "4aebd3099c618202fcfe16ae7770b0c49ab5eadf74b754204a3bb6060e44eff3" ++
        "7618b065f9832de4ca6ca971a7a1adc826d0f7c00181a5fb2ddf79ae00b4e10e");
    // CALLDATACOPY(0x40, 0, CALLDATASIZE)
    // STATICCALL(GAS, 0x100, 0x40, CALLDATASIZE, 0, 32)
    // SSTORE(0, success) SSTORE(1, MLOAD(0)) SSTORE(2, RETURNDATASIZE) SSTORE(3, 0xff) STOP
    const code = [_]u8{
        0x36, 0x60, 0x00, 0x60, 0x40, 0x37,
        0x60, 0x20, 0x60, 0x00, 0x36, 0x60,
        0x40, 0x61, 0x01, 0x00, 0x5a, 0xfa,
        0x60, 0x00, 0x55, 0x60, 0x00, 0x51,
        0x60, 0x01, 0x55, 0x3d, 0x60, 0x02,
        0x55, 0x60, 0xff, 0x60, 0x03, 0x55,
        0x00,
    };
    const schedule = hardforks.MAINNET;
    const cases = [_]struct { timestamp: u64, spec: OpSpecId, verifies: bool }{
        .{ .timestamp = schedule.regolith, .spec = .REGOLITH, .verifies = false },
        .{ .timestamp = schedule.canyon, .spec = .CANYON, .verifies = false },
        .{ .timestamp = schedule.ecotone, .spec = .ECOTONE, .verifies = false },
        .{ .timestamp = schedule.fjord, .spec = .FJORD, .verifies = true },
        .{ .timestamp = schedule.granite, .spec = .GRANITE, .verifies = true },
        .{ .timestamp = schedule.holocene, .spec = .HOLOCENE, .verifies = true },
        .{ .timestamp = schedule.isthmus, .spec = .ISTHMUS, .verifies = true },
        .{ .timestamp = schedule.jovian, .spec = .JOVIAN, .verifies = true },
    };
    for (cases) |case| {
        try testing.expectEqual(case.spec, try schedule.specAt(case.timestamp));
        var db = Database.init(testing.allocator);
        defer db.deinit();
        const target = Address.fromU256(0xC0DE);
        try db.set_account(
            target.bytes,
            .{ .balance = 0, .code_hash = try db.set_code(&code), .storage_root = @as([32]u8, @splat(0)), .nonce = 1 },
        );
        const sender = Address.fromU256(0xA11CE);
        try db.set_account(
            sender.bytes,
            .{
                .balance = ETHER,
                .code_hash = @as([32]u8, @splat(0)),
                .storage_root = @as([32]u8, @splat(0)),
                .nonce = 0,
            },
        );
        var host = Host.init(
            testing.allocator,
            &db,
            .{
                .chain_id = 8453,
                .number = 1,
                .timestamp = case.timestamp,
                .gas_limit = 30_000_000,
                .coinbase = constants.SEQUENCER_FEE_VAULT_ADDRESS,
                .base_fee = 0,
            },
        );
        defer host.deinit();
        var info = L1BlockInfo.empty();
        info.operator_fee_scalar = 0;
        info.operator_fee_constant = 0;
        const tx = executor.Transaction{
            .sender = sender,
            .envelope = &.{ 0x01, 0x04 },
            .gas_limit = 200_000,
            .base_fee = 0,
            .to = target,
            .input = &input,
        };
        const result = try executor.executeBase(
            &host,
            info,
            8453,
            case.timestamp,
            tx,
            constants.SEQUENCER_FEE_VAULT_ADDRESS,
        );
        try testing.expectEqual(deposits.Outcome.success, result.outcome);
        try testing.expectEqual(@as(u256, 0xff), try db.get_storage(target.bytes, 3));
        // A call to a precompile and a call to an empty account both succeed.
        try testing.expectEqual(@as(u256, 1), try db.get_storage(target.bytes, 0));
        try testing.expectEqual(@as(u256, if (case.verifies) 1 else 0), try db.get_storage(target.bytes, 1));
        try testing.expectEqual(@as(u256, if (case.verifies) 32 else 0), try db.get_storage(target.bytes, 2));
        try testing.expectEqual(@as(u64, 1), try db.get_nonce(sender.bytes));
        try testing.expectEqual(@as(usize, 0), db.snapshot_depth());
    }
}

test "Granite and Jovian BN254 pairing input limits halt a nested CALL; Fjord has no limit" {
    // CALLDATACOPY(0x40, 0, CALLDATASIZE)
    // CALL(GAS, 0x08, 0, 0x40, CALLDATASIZE, 0, 32)
    // SSTORE(0, success) SSTORE(1, MLOAD(0)) SSTORE(2, RETURNDATASIZE) SSTORE(3, 0xff) STOP
    const code = [_]u8{
        0x36, 0x60, 0x00, 0x60, 0x40, 0x37,
        0x60, 0x20, 0x60, 0x00, 0x36, 0x60,
        0x40, 0x60, 0x00, 0x60, 0x08, 0x5a,
        0xf1, 0x60, 0x00, 0x55, 0x60, 0x00,
        0x51, 0x60, 0x01, 0x55, 0x3d, 0x60,
        0x02, 0x55, 0x60, 0xff, 0x60, 0x03,
        0x55, 0x00,
    };
    // Pairing input is whole 192-byte pairs. 112,687 is not a multiple of 192, so the
    // largest input Granite accepts is 586 pairs (112,512 bytes) and 587 pairs
    // (112,704 bytes) is the smallest it rejects. Jovian's 81,984 is exactly 427 pairs.
    try testing.expectEqual(@as(usize, 112_687), precompiles.BN254_PAIRING_MAX_INPUT_GRANITE);
    try testing.expectEqual(@as(usize, 81_984), precompiles.BN254_PAIRING_MAX_INPUT_JOVIAN);
    try testing.expect(586 * 192 <= precompiles.BN254_PAIRING_MAX_INPUT_GRANITE and 587 * 192 > precompiles.BN254_PAIRING_MAX_INPUT_GRANITE);
    try testing.expectEqual(@as(usize, 427 * 192), precompiles.BN254_PAIRING_MAX_INPUT_JOVIAN);
    const schedule = hardforks.MAINNET;
    const cases = [_]struct { timestamp: u64, spec: OpSpecId, pairs: usize, accepted: bool }{
        // Above the Granite limit: Fjord runs the L1 Cancun precompile, which has none.
        .{ .timestamp = schedule.fjord, .spec = .FJORD, .pairs = 587, .accepted = true },
        .{ .timestamp = schedule.granite, .spec = .GRANITE, .pairs = 586, .accepted = true },
        .{ .timestamp = schedule.granite, .spec = .GRANITE, .pairs = 587, .accepted = false },
        // Between the Jovian and Granite limits: Granite through Isthmus accept it.
        .{ .timestamp = schedule.isthmus, .spec = .ISTHMUS, .pairs = 428, .accepted = true },
        .{ .timestamp = schedule.isthmus, .spec = .ISTHMUS, .pairs = 587, .accepted = false },
        .{ .timestamp = schedule.jovian, .spec = .JOVIAN, .pairs = 427, .accepted = true },
        .{ .timestamp = schedule.jovian, .spec = .JOVIAN, .pairs = 428, .accepted = false },
    };
    for (cases) |case| {
        try testing.expectEqual(case.spec, try schedule.specAt(case.timestamp));
        // Points at infinity: a valid pairing input whose check returns 1.
        const input = try testing.allocator.alloc(u8, case.pairs * 192);
        defer testing.allocator.free(input);
        @memset(input, 0);
        var db = Database.init(testing.allocator);
        defer db.deinit();
        const target = Address.fromU256(0xC0DE);
        try db.set_account(
            target.bytes,
            .{ .balance = 0, .code_hash = try db.set_code(&code), .storage_root = @as([32]u8, @splat(0)), .nonce = 1 },
        );
        const sender = Address.fromU256(0xA11CE);
        try db.set_account(
            sender.bytes,
            .{
                .balance = ETHER,
                .code_hash = @as([32]u8, @splat(0)),
                .storage_root = @as([32]u8, @splat(0)),
                .nonce = 0,
            },
        );
        var host = Host.init(
            testing.allocator,
            &db,
            .{
                .chain_id = 8453,
                .number = 1,
                .timestamp = case.timestamp,
                .gas_limit = 30_000_000,
                .coinbase = constants.SEQUENCER_FEE_VAULT_ADDRESS,
                .base_fee = 0,
            },
        );
        defer host.deinit();
        var info = L1BlockInfo.empty();
        info.operator_fee_scalar = 0;
        info.operator_fee_constant = 0;
        // 587 pairs cost 45,000 + 34,000 * 587 = 20,003,000 gas inside the CALL.
        const tx = executor.Transaction{
            .sender = sender,
            .envelope = &.{ 0x01, 0x05 },
            .gas_limit = 25_000_000,
            .base_fee = 0,
            .to = target,
            .input = input,
        };
        const result = try executor.executeBase(
            &host,
            info,
            8453,
            case.timestamp,
            tx,
            constants.SEQUENCER_FEE_VAULT_ADDRESS,
        );
        try testing.expectEqual(deposits.Outcome.success, result.outcome);
        try testing.expectEqual(@as(u256, 0xff), try db.get_storage(target.bytes, 3));
        try testing.expectEqual(@as(u256, if (case.accepted) 1 else 0), try db.get_storage(target.bytes, 0));
        try testing.expectEqual(@as(u256, if (case.accepted) 1 else 0), try db.get_storage(target.bytes, 1));
        try testing.expectEqual(@as(u256, if (case.accepted) 32 else 0), try db.get_storage(target.bytes, 2));
        if (case.accepted) {
            try testing.expect(result.gas_used > 45_000 + 34_000 * @as(u64, case.pairs));
            try testing.expect(result.gas_used < 24_000_000);
        } else {
            // A halted precompile consumes all gas the CALL forwarded: 63/64 of the
            // roughly 24.5M left after the intrinsic and memory costs.
            try testing.expect(result.gas_used > 24_000_000);
        }
    }
}

test "Isthmus and Jovian operator fee: OperatorFeeVault receives the fee on gas used, exact balances" {
    const schedule = hardforks.MAINNET;
    // 21000 + GASPRICE 2 + PUSH1 3 + SSTORE 22100.
    const gas_used: u256 = 43_105;
    const cases = [_]struct { timestamp: u64, spec: OpSpecId, scalar: u256, constant: u256, operator_fee: u256 }{
        // Isthmus: gas_used * scalar / 1e6 + constant = 43,105 * 2,500,000 / 1e6 + 1,000.
        .{
            .timestamp = schedule.isthmus,
            .spec = .ISTHMUS,
            .scalar = 2_500_000,
            .constant = 1_000,
            .operator_fee = 107_762 + 1_000,
        },
        // Jovian: gas_used * scalar * 100 + constant = 43,105 * 3 * 100 + 1,000.
        .{
            .timestamp = schedule.jovian,
            .spec = .JOVIAN,
            .scalar = 3,
            .constant = 1_000,
            .operator_fee = 12_931_500 + 1_000,
        },
    };
    for (cases) |case| {
        try testing.expectEqual(case.spec, try schedule.specAt(case.timestamp));
        var db = Database.init(testing.allocator);
        defer db.deinit();
        // GASPRICE PUSH1 0 SSTORE STOP
        const code = [_]u8{ 0x3a, 0x60, 0x00, 0x55, 0x00 };
        const target = Address.fromU256(0xC0DE);
        try db.set_account(
            target.bytes,
            .{ .balance = 0, .code_hash = try db.set_code(&code), .storage_root = @as([32]u8, @splat(0)), .nonce = 1 },
        );
        const sender = Address.fromU256(0xA11CE);
        const funded = ETHER;
        try db.set_account(
            sender.bytes,
            .{
                .balance = funded,
                .code_hash = @as([32]u8, @splat(0)),
                .storage_root = @as([32]u8, @splat(0)),
                .nonce = 4,
            },
        );
        const coinbase = constants.SEQUENCER_FEE_VAULT_ADDRESS;
        const base_fee: u64 = 1_000_000_000;
        var host = Host.init(
            testing.allocator,
            &db,
            .{
                .chain_id = 8453,
                .number = 12,
                .timestamp = case.timestamp,
                .gas_limit = 30_000_000,
                .coinbase = coinbase,
                .base_fee = base_fee,
            },
        );
        defer host.deinit();

        var info = L1BlockInfo.empty();
        info.l1_base_fee = 30 * GWEI;
        info.l1_base_fee_scalar = 1_368;
        info.l1_blob_base_fee = 1;
        info.l1_blob_base_fee_scalar = 810_949;
        info.operator_fee_scalar = case.scalar;
        info.operator_fee_constant = case.constant;
        const envelope = [_]u8{0x02} ++ @as([100]u8, @splat(0x5a));
        var cost_info = info;
        const l1_fee = cost_info.calculateTxL1Cost(&envelope, case.spec);
        try testing.expect(l1_fee > 0);

        const tx = executor.Transaction{
            .sender = sender,
            .envelope = &envelope,
            .gas_limit = 60_000,
            .fee = .{ .dynamic = .{ .max_fee_per_gas = 5 * GWEI, .max_priority_fee_per_gas = GWEI / 2 } },
            .base_fee = base_fee,
            .value = 777,
            .nonce = 4,
            .to = target,
        };
        const result = try executor.executeBase(&host, info, 8453, case.timestamp, tx, coinbase);
        try testing.expectEqual(deposits.Outcome.success, result.outcome);
        try testing.expectEqual(@as(u64, 43_105), result.gas_used);
        const price = base_fee + GWEI / 2;
        try testing.expectEqual(price, try db.get_storage(target.bytes, 0));
        try testing.expectEqual(case.operator_fee, try db.get_balance(constants.OPERATOR_FEE_VAULT_ADDRESS.bytes));
        try testing.expectEqual(
            funded - 777 - gas_used * price - l1_fee - case.operator_fee,
            try db.get_balance(sender.bytes),
        );
        try testing.expectEqual(@as(u64, 5), try db.get_nonce(sender.bytes));
        try testing.expectEqual(@as(u256, 777), try db.get_balance(target.bytes));
        try testing.expectEqual(gas_used * (GWEI / 2), try db.get_balance(coinbase.bytes));
        try testing.expectEqual(gas_used * base_fee, try db.get_balance(constants.BASE_FEE_VAULT_ADDRESS.bytes));
        try testing.expectEqual(l1_fee, try db.get_balance(constants.L1_FEE_VAULT_ADDRESS.bytes));
    }
}

test "Bedrock on the MERGE EVM: Bedrock L1 fee, free system deposit, invalid deposits are failed deposits" {
    const coinbase = constants.SEQUENCER_FEE_VAULT_ADDRESS;
    // GASPRICE PUSH1 0 SSTORE STOP
    const code = [_]u8{ 0x3a, 0x60, 0x00, 0x55, 0x00 };
    const target = Address.fromU256(0xC0DE);
    const sender = Address.fromU256(0xA11CE);

    // User transaction: (dataGas + overhead) * l1BaseFee * l1Scalar / 1e6, with the
    // 1,088 pre-Regolith data gas overhead.
    {
        var db = Database.init(testing.allocator);
        defer db.deinit();
        try db.set_account(
            target.bytes,
            .{ .balance = 0, .code_hash = try db.set_code(&code), .storage_root = @as([32]u8, @splat(0)), .nonce = 1 },
        );
        try db.set_account(
            sender.bytes,
            .{
                .balance = ETHER,
                .code_hash = @as([32]u8, @splat(0)),
                .storage_root = @as([32]u8, @splat(0)),
                .nonce = 0,
            },
        );
        const base_fee: u64 = 1_000;
        var host = Host.init(
            testing.allocator,
            &db,
            .{
                .chain_id = 10,
                .number = 1,
                .timestamp = 1,
                .gas_limit = 30_000_000,
                .coinbase = coinbase,
                .base_fee = base_fee,
            },
        );
        defer host.deinit();
        var info = L1BlockInfo.empty();
        info.l1_base_fee = 30 * GWEI;
        info.l1_fee_overhead = 188;
        info.l1_base_fee_scalar = 684_000;
        const envelope = [_]u8{0x02} ++ @as([40]u8, @splat(0x11));
        // 41 non-zero bytes * 16 + 1,088 + 188 = 1,932 gas; * 30 gwei * 0.684.
        const l1_fee: u256 = 1_932 * 30 * GWEI * 684_000 / 1_000_000;
        var cost_info = info;
        try testing.expectEqual(l1_fee, cost_info.calculateTxL1Cost(&envelope, .BEDROCK));
        const tx = executor.Transaction{
            .sender = sender,
            .envelope = &envelope,
            .gas_limit = 50_000,
            .fee = .{ .dynamic = .{ .max_fee_per_gas = 3_000, .max_priority_fee_per_gas = 500 } },
            .base_fee = base_fee,
            .to = target,
        };
        const result = try executor.execute(&host, info, .BEDROCK, tx, coinbase);
        try testing.expectEqual(deposits.Outcome.success, result.outcome);
        // Berlin cold SSTORE: 21000 + 2 + 3 + 22100.
        try testing.expectEqual(@as(u64, 43_105), result.gas_used);
        try testing.expectEqual(@as(u256, 1_500), try db.get_storage(target.bytes, 0));
        try testing.expectEqual(ETHER - 43_105 * 1_500 - l1_fee, try db.get_balance(sender.bytes));
        try testing.expectEqual(@as(u256, 43_105 * 500), try db.get_balance(coinbase.bytes));
        try testing.expectEqual(@as(u256, 43_105 * 1_000), try db.get_balance(constants.BASE_FEE_VAULT_ADDRESS.bytes));
        try testing.expectEqual(l1_fee, try db.get_balance(constants.L1_FEE_VAULT_ADDRESS.bytes));
        try testing.expect(!db.account_exists(constants.OPERATOR_FEE_VAULT_ADDRESS.bytes));
    }

    // A successful system deposit executes and uses no gas.
    {
        var db = Database.init(testing.allocator);
        defer db.deinit();
        // PUSH1 1 PUSH1 0 SSTORE STOP
        const store_one = [_]u8{ 0x60, 0x01, 0x60, 0x00, 0x55, 0x00 };
        try db.set_account(
            target.bytes,
            .{
                .balance = 0,
                .code_hash = try db.set_code(&store_one),
                .storage_root = @as([32]u8, @splat(0)),
                .nonce = 1,
            },
        );
        var host = Host.init(
            testing.allocator,
            &db,
            .{
                .chain_id = 10,
                .number = 1,
                .timestamp = 1,
                .gas_limit = 30_000_000,
                .coinbase = coinbase,
                .base_fee = 0,
            },
        );
        defer host.deinit();
        const tx = executor.Transaction{
            .sender = sender,
            .envelope = &.{0x7e},
            .gas_limit = 100_000,
            .base_fee = 0,
            .to = target,
            .deposit = DepositTransactionParts.deposit(@as([32]u8, @splat(9)), 10, true),
        };
        const result = try executor.execute(&host, L1BlockInfo.empty(), .BEDROCK, tx, coinbase);
        try testing.expectEqual(deposits.Outcome.success, result.outcome);
        try testing.expectEqual(@as(u64, 0), result.gas_used);
        try testing.expectEqual(@as(u256, 1), try db.get_storage(target.bytes, 0));
        try testing.expectEqual(@as(u256, 10), try db.get_balance(sender.bytes));
        try testing.expectEqual(@as(u64, 1), try db.get_nonce(sender.bytes));
    }

    // Deposits that fail validation (below intrinsic gas) never execute and are
    // failed deposits, unlike a Bedrock frame halt: a CREATE deposit's nonce is still
    // bumped, and a failed system deposit is free.
    for ([_]bool{ false, true }) |system| {
        var db = Database.init(testing.allocator);
        defer db.deinit();
        try db.set_account(
            sender.bytes,
            .{ .balance = 5, .code_hash = @as([32]u8, @splat(0)), .storage_root = @as([32]u8, @splat(0)), .nonce = 3 },
        );
        var host = Host.init(
            testing.allocator,
            &db,
            .{
                .chain_id = 10,
                .number = 1,
                .timestamp = 1,
                .gas_limit = 30_000_000,
                .coinbase = coinbase,
                .base_fee = 0,
            },
        );
        defer host.deinit();
        // PUSH1 0 PUSH1 0 RETURN; a CREATE needs 53,000 intrinsic gas.
        const tx = executor.Transaction{
            .sender = sender,
            .envelope = &.{0x7e},
            .gas_limit = 30_000,
            .base_fee = 0,
            .is_call = false,
            .input = &.{ 0x60, 0x00, 0x60, 0x00, 0xf3 },
            .deposit = DepositTransactionParts.deposit(@as([32]u8, @splat(10)), 1_000, system),
        };
        const result = try executor.execute(&host, L1BlockInfo.empty(), .BEDROCK, tx, coinbase);
        try testing.expectEqual(deposits.Outcome.halt, result.outcome);
        try testing.expectEqual(@as(u64, if (system) 0 else 30_000), result.gas_used);
        try testing.expectEqual(@as(u256, 1_005), try db.get_balance(sender.bytes));
        try testing.expectEqual(@as(u64, 4), try db.get_nonce(sender.bytes));
        try testing.expectEqual(@as(usize, 0), db.snapshot_depth());
    }
}

test "checkpoint composes with Evm.call snapshots and refuses foreign snapshots" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    const address = Address.fromU256(0x1234);
    try db.set_account(
        address.bytes,
        .{ .balance = 10, .code_hash = @as([32]u8, @splat(0)), .storage_root = @as([32]u8, @splat(0)), .nonce = 1 },
    );
    var host = Host.init(
        testing.allocator,
        &db,
        .{
            .chain_id = 8453,
            .number = 1,
            .timestamp = 0,
            .gas_limit = 30_000_000,
            .coinbase = constants.SEQUENCER_FEE_VAULT_ADDRESS,
            .base_fee = 0,
        },
    );
    defer host.deinit();

    // A snapshot the host did not open blocks a checkpoint.
    const foreign = try db.create_snapshot();
    try testing.expectError(error.DatabaseBusy, host.checkpoint());
    try db.commit_snapshot(foreign);

    // The host's own checkpoints nest.
    const outer = try host.checkpoint();
    const inner = try host.checkpoint();
    try testing.expectEqual(@as(usize, 2), db.snapshot_depth());
    try testing.expectEqual(@as(usize, 1), inner.index);
    // A foreign snapshot opened over them blocks a new checkpoint.
    const above = try db.create_snapshot();
    try testing.expectError(error.DatabaseBusy, host.checkpoint());
    try db.revert_to_snapshot(above);
    try testing.expectEqual(@as(usize, 2), db.snapshot_depth());
    // Committing the outer checkpoint drops the newer one too.
    try host.credit(address, 5);
    host.commit(outer);
    try testing.expectEqual(@as(usize, 0), db.snapshot_depth());
    try testing.expectEqual(@as(usize, 0), host.saved.items.len);
    try testing.expectEqual(@as(u256, 15), try db.get_balance(address.bytes));

    // A frame that reverts inside a host checkpoint: Evm.call opens and closes its
    // own snapshots above the host's, and the host rollback undoes the whole frame.
    // PUSH1 1 PUSH1 0 SSTORE STOP
    const code = [_]u8{ 0x60, 0x01, 0x60, 0x00, 0x55, 0x00 };
    const target = Address.fromU256(0xC0DE);
    try db.set_account(
        target.bytes,
        .{ .balance = 0, .code_hash = try db.set_code(&code), .storage_root = @as([32]u8, @splat(0)), .nonce = 1 },
    );
    const sender = Address.fromU256(0xA11CE);
    try db.set_account(
        sender.bytes,
        .{ .balance = ETHER, .code_hash = @as([32]u8, @splat(0)), .storage_root = @as([32]u8, @splat(0)), .nonce = 0 },
    );
    try host.configure(.JOVIAN);
    const token = try host.checkpoint();
    const result = try host.executeFrame(.{
        .sender = sender,
        .envelope = &.{ 0x01, 0x06 },
        .gas_limit = 100_000,
        .base_fee = 0,
        .to = target,
    });
    try testing.expectEqual(deposits.Outcome.success, result.outcome);
    try testing.expectEqual(@as(usize, 1), db.snapshot_depth());
    try testing.expectEqual(@as(u256, 1), try db.get_storage(target.bytes, 0));
    try testing.expectEqual(@as(usize, 1), db.storage.nonZeroCount(target.bytes));
    host.rollback(token);
    try testing.expectEqual(@as(usize, 0), db.snapshot_depth());
    try testing.expectEqual(@as(u256, 0), try db.get_storage(target.bytes, 0));
    try testing.expectEqual(@as(usize, 0), db.storage.nonZeroCount(target.bytes));
    try testing.expectEqual(@as(u64, 0), try db.get_nonce(sender.bytes));
    try testing.expectEqual(ETHER, try db.get_balance(sender.bytes));
}

test "checkpoint rollback restores accounts and storage; commit keeps them" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    const address = Address.fromU256(0x1234);
    try db.set_account(
        address.bytes,
        .{ .balance = 10, .code_hash = @as([32]u8, @splat(0)), .storage_root = @as([32]u8, @splat(0)), .nonce = 1 },
    );
    try db.set_storage(address.bytes, 5, 50);
    var host = Host.init(
        testing.allocator,
        &db,
        .{
            .chain_id = 8453,
            .number = 1,
            .timestamp = 0,
            .gas_limit = 30_000_000,
            .coinbase = constants.SEQUENCER_FEE_VAULT_ADDRESS,
            .base_fee = 0,
        },
    );
    defer host.deinit();

    const outer = try host.checkpoint();
    try host.credit(address, 5);
    try db.set_storage(address.bytes, 5, 51);
    const inner = try host.checkpoint();
    try host.setCaller(address, .{ .balance = 1, .nonce = 9 });
    host.commit(inner);
    try testing.expectEqual(@as(u64, 9), try db.get_nonce(address.bytes));
    host.rollback(outer);
    try testing.expectEqual(@as(u256, 10), try db.get_balance(address.bytes));
    try testing.expectEqual(@as(u64, 1), try db.get_nonce(address.bytes));
    try testing.expectEqual(@as(u256, 50), try db.get_storage(address.bytes, 5));
    try testing.expectEqual(@as(usize, 0), host.saved.items.len);

    const kept = try host.checkpoint();
    try host.credit(address, 5);
    host.commit(kept);
    try testing.expectEqual(@as(u256, 15), try db.get_balance(address.bytes));
    try testing.expectError(error.BalanceOverflow, host.credit(address, std.math.maxInt(u256)));
}

test "rollback restores storage slot counts: re-set and clear after rollback does not underflow" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    const address = Address.fromU256(0x5107);
    try db.set_account(
        address.bytes,
        .{ .balance = 1, .code_hash = @as([32]u8, @splat(0)), .storage_root = @as([32]u8, @splat(0)), .nonce = 1 },
    );
    var host = Host.init(
        testing.allocator,
        &db,
        .{
            .chain_id = 8453,
            .number = 1,
            .timestamp = 0,
            .gas_limit = 30_000_000,
            .coinbase = constants.SEQUENCER_FEE_VAULT_ADDRESS,
            .base_fee = 0,
        },
    );
    defer host.deinit();

    // (1) Set slot 1 non-zero under a checkpoint.
    const first = try host.checkpoint();
    try db.set_storage(address.bytes, 1, 11);
    try testing.expectEqual(@as(usize, 1), db.storage.nonZeroCount(address.bytes));
    // (2) Roll back: the slot and its count return to zero.
    host.rollback(first);
    try testing.expectEqual(@as(u256, 0), try db.get_storage(address.bytes, 1));
    try testing.expect(!(try db.has_storage(address.bytes)));
    // (3) Set the same slot non-zero again.
    try db.set_storage(address.bytes, 1, 12);
    try testing.expectEqual(@as(usize, 1), db.storage.nonZeroCount(address.bytes));
    // (4) Clear it to zero.
    try db.set_storage(address.bytes, 1, 0);
    // (5) Count and state agree.
    try testing.expectEqual(@as(usize, 0), db.storage.nonZeroCount(address.bytes));
    try testing.expect(!(try db.has_storage(address.bytes)));

    // A slot that was non-zero before the checkpoint and cleared under it: the
    // rollback must restore its count, or clearing it again underflows the count.
    try db.set_storage(address.bytes, 2, 22);
    try testing.expectEqual(@as(usize, 1), db.storage.nonZeroCount(address.bytes));
    const second = try host.checkpoint();
    try db.set_storage(address.bytes, 2, 0);
    try testing.expectEqual(@as(usize, 0), db.storage.nonZeroCount(address.bytes));
    host.rollback(second);
    try testing.expectEqual(@as(u256, 22), try db.get_storage(address.bytes, 2));
    try testing.expectEqual(@as(usize, 1), db.storage.nonZeroCount(address.bytes));
    try db.set_storage(address.bytes, 2, 23);
    try db.set_storage(address.bytes, 2, 0);
    try testing.expectEqual(@as(usize, 0), db.storage.nonZeroCount(address.bytes));
    try testing.expect(!(try db.has_storage(address.bytes)));
    try testing.expectEqual(@as(usize, 0), db.snapshot_depth());
}

test "EIP-2930 type-1 access list: 2,400 per address, 1,900 per key, duplicates charged, listed slot warm" {
    const schedule = hardforks.MAINNET;
    const timestamp = schedule.ecotone;
    const sender = Address.fromU256(0xA11CE);
    const listed = Address.fromU256(0x1157);
    // PUSH1 0 SLOAD STOP
    const sload = [_]u8{ 0x60, 0x00, 0x54, 0x00 };
    const reader = Address.fromU256(0xC0DE);

    const keys = [_]u256{ 0, 0 };
    const one_key = [_]u256{0};
    const unused = [_]executor.AccessListEntry{.{ .address = listed }};
    const reader_slot = [_]executor.AccessListEntry{.{ .address = reader, .storage_keys = &one_key }};
    const duplicates = [_]executor.AccessListEntry{
        .{ .address = listed, .storage_keys = &keys },
        .{ .address = listed, .storage_keys = &one_key },
    };
    const cases = [_]struct { to: Address, list: []const executor.AccessListEntry, gas_used: u64 }{
        // a. One listed address the transaction never touches: 21,000 + 2,400.
        .{ .to = listed, .list = &unused, .gas_used = 23_400 },
        // b. SLOAD of a listed slot is warm: 21,000 + 2,400 + 1,900 + PUSH1 3 + SLOAD 100.
        .{ .to = reader, .list = &reader_slot, .gas_used = 25_403 },
        // Without the list the same SLOAD is cold: 21,000 + 3 + 2,100.
        .{ .to = reader, .list = &.{}, .gas_used = 23_103 },
        // c. Duplicate entries and keys are each charged: 21,000 + 2 * 2,400 + 3 * 1,900.
        .{ .to = listed, .list = &duplicates, .gas_used = 31_500 },
    };
    for (cases) |case| {
        var db = Database.init(testing.allocator);
        defer db.deinit();
        try db.set_account(
            reader.bytes,
            .{ .balance = 0, .code_hash = try db.set_code(&sload), .storage_root = @as([32]u8, @splat(0)), .nonce = 1 },
        );
        try db.set_account(
            sender.bytes,
            .{
                .balance = ETHER,
                .code_hash = @as([32]u8, @splat(0)),
                .storage_root = @as([32]u8, @splat(0)),
                .nonce = 0,
            },
        );
        var host = Host.init(
            testing.allocator,
            &db,
            .{
                .chain_id = 8453,
                .number = 1,
                .timestamp = timestamp,
                .gas_limit = 30_000_000,
                .coinbase = constants.SEQUENCER_FEE_VAULT_ADDRESS,
                .base_fee = 0,
            },
        );
        defer host.deinit();
        const tx = executor.Transaction{
            .sender = sender,
            .envelope = &.{ 0x01, 0x07 },
            .gas_limit = 100_000,
            .base_fee = 0,
            .to = case.to,
            .access_list = case.list,
        };
        const result = try executor.executeBase(
            &host,
            L1BlockInfo.empty(),
            8453,
            timestamp,
            tx,
            constants.SEQUENCER_FEE_VAULT_ADDRESS,
        );
        try testing.expectEqual(deposits.Outcome.success, result.outcome);
        try testing.expectEqual(case.gas_used, result.gas_used);
        try testing.expectEqual(@as(u64, 1), try db.get_nonce(sender.bytes));

        // One gas below the intrinsic cost is a rejection that changes nothing.
        var short = tx;
        short.nonce = 1;
        short.gas_limit = 21_000 + 2_400 * @as(u64, case.list.len) - 1;
        for (case.list) |entry| short.gas_limit += 1_900 * @as(u64, entry.storage_keys.len);
        if (case.list.len == 0) continue;
        try testing.expectError(
            error.IntrinsicGasTooLow,
            executor.executeBase(
                &host,
                L1BlockInfo.empty(),
                8453,
                timestamp,
                short,
                constants.SEQUENCER_FEE_VAULT_ADDRESS,
            ),
        );
        try testing.expectEqual(@as(u64, 1), try db.get_nonce(sender.bytes));
        try testing.expectEqual(@as(usize, 0), db.snapshot_depth());
    }
}

test "EIP-2930 access list on a type-2 transaction: charged, warmed and paid at the effective price" {
    const schedule = hardforks.MAINNET;
    const sender = Address.fromU256(0xA11CE);
    // PUSH1 0 SLOAD STOP
    const sload = [_]u8{ 0x60, 0x00, 0x54, 0x00 };
    const reader = Address.fromU256(0xC0DE);
    const one_key = [_]u256{0};
    const list = [_]executor.AccessListEntry{.{ .address = reader, .storage_keys = &one_key }};
    const cases = [_]struct { timestamp: u64, spec: OpSpecId }{
        .{ .timestamp = schedule.canyon, .spec = .CANYON },
        .{ .timestamp = schedule.ecotone, .spec = .ECOTONE },
        .{ .timestamp = schedule.isthmus, .spec = .ISTHMUS },
        .{ .timestamp = schedule.jovian, .spec = .JOVIAN },
    };
    for (cases) |case| {
        try testing.expectEqual(case.spec, try schedule.specAt(case.timestamp));
        var db = Database.init(testing.allocator);
        defer db.deinit();
        try db.set_account(
            reader.bytes,
            .{ .balance = 0, .code_hash = try db.set_code(&sload), .storage_root = @as([32]u8, @splat(0)), .nonce = 1 },
        );
        try db.set_account(
            sender.bytes,
            .{
                .balance = ETHER,
                .code_hash = @as([32]u8, @splat(0)),
                .storage_root = @as([32]u8, @splat(0)),
                .nonce = 0,
            },
        );
        const base_fee: u64 = 1_000;
        var host = Host.init(
            testing.allocator,
            &db,
            .{
                .chain_id = 8453,
                .number = 1,
                .timestamp = case.timestamp,
                .gas_limit = 30_000_000,
                .coinbase = constants.SEQUENCER_FEE_VAULT_ADDRESS,
                .base_fee = base_fee,
            },
        );
        defer host.deinit();
        var info = L1BlockInfo.empty();
        info.operator_fee_scalar = 0;
        info.operator_fee_constant = 0;
        const tx = executor.Transaction{
            .sender = sender,
            .envelope = &.{ 0x02, 0x08 },
            .gas_limit = 100_000,
            .fee = .{ .dynamic = .{ .max_fee_per_gas = 5_000, .max_priority_fee_per_gas = 500 } },
            .base_fee = base_fee,
            .to = reader,
            .access_list = &list,
        };
        const result = try executor.executeBase(
            &host,
            info,
            8453,
            case.timestamp,
            tx,
            constants.SEQUENCER_FEE_VAULT_ADDRESS,
        );
        try testing.expectEqual(deposits.Outcome.success, result.outcome);
        // 21,000 + 2,400 + 1,900 + PUSH1 3 + warm SLOAD 100.
        try testing.expectEqual(@as(u64, 25_403), result.gas_used);
        try testing.expectEqual(ETHER - 25_403 * 1_500, try db.get_balance(sender.bytes));
        try testing.expectEqual(
            @as(u256, 25_403 * 500),
            try db.get_balance(constants.SEQUENCER_FEE_VAULT_ADDRESS.bytes),
        );
        try testing.expectEqual(@as(u256, 25_403 * 1_000), try db.get_balance(constants.BASE_FEE_VAULT_ADDRESS.bytes));
    }
}

test "EIP-7702 type-4 on Isthmus and Jovian: delegation applied, delegated code runs, refund for an existing authority" {
    const crypto = primitives.crypto.Crypto;
    const schedule = hardforks.MAINNET;
    const key: crypto.PrivateKey = @as([32]u8, @splat(0x42));
    const authority = (try crypto.unaudited_getPublicKey(key)).toAddress();
    const sponsor = Address.fromU256(0xA11CE);
    // PUSH1 1 PUSH1 0 SSTORE STOP
    const store_one = [_]u8{ 0x60, 0x01, 0x60, 0x00, 0x55, 0x00 };
    const delegate = Address.fromU256(0xDE1E);
    const cases = [_]struct { timestamp: u64, spec: OpSpecId }{
        .{ .timestamp = schedule.isthmus, .spec = .ISTHMUS },
        .{ .timestamp = schedule.jovian, .spec = .JOVIAN },
    };
    for (cases) |case| {
        try testing.expectEqual(case.spec, try schedule.specAt(case.timestamp));
        var db = Database.init(testing.allocator);
        defer db.deinit();
        try db.set_account(
            delegate.bytes,
            .{
                .balance = 0,
                .code_hash = try db.set_code(&store_one),
                .storage_root = @as([32]u8, @splat(0)),
                .nonce = 1,
            },
        );
        try db.set_account(
            sponsor.bytes,
            .{
                .balance = ETHER,
                .code_hash = @as([32]u8, @splat(0)),
                .storage_root = @as([32]u8, @splat(0)),
                .nonce = 0,
            },
        );
        // The authority exists, so its tuple earns PER_EMPTY_ACCOUNT_COST - PER_AUTH_BASE_COST.
        try db.set_account(
            authority.bytes,
            .{ .balance = 1, .code_hash = @as([32]u8, @splat(0)), .storage_root = @as([32]u8, @splat(0)), .nonce = 3 },
        );
        var host = Host.init(
            testing.allocator,
            &db,
            .{
                .chain_id = 8453,
                .number = 1,
                .timestamp = case.timestamp,
                .gas_limit = 30_000_000,
                .coinbase = constants.SEQUENCER_FEE_VAULT_ADDRESS,
                .base_fee = 0,
            },
        );
        defer host.deinit();
        var info = L1BlockInfo.empty();
        info.operator_fee_scalar = 0;
        info.operator_fee_constant = 0;
        var auth = try primitives.Authorization.createAuthorization(testing.allocator, 8453, delegate, 3, key);
        auth.v -= 27; // voltaire signs with v = 27 + y_parity; the tuple carries y_parity
        const auths = [_]executor.Authorization{auth};
        const tx = executor.Transaction{
            .sender = sponsor,
            .envelope = &.{ 0x04, 0x09 },
            .gas_limit = 200_000,
            .fee = .{ .dynamic = .{ .max_fee_per_gas = 0, .max_priority_fee_per_gas = 0 } },
            .base_fee = 0,
            .to = authority,
            .authorization_list = &auths,
        };
        const result = try executor.executeBase(
            &host,
            info,
            8453,
            case.timestamp,
            tx,
            constants.SEQUENCER_FEE_VAULT_ADDRESS,
        );
        try testing.expectEqual(deposits.Outcome.success, result.outcome);
        // 21,000 + 25,000 + PUSH1 3 + PUSH1 3 + SSTORE 22,100 = 68,106, less the
        // 12,500 authorization refund (below the 68,106 / 5 cap).
        try testing.expectEqual(@as(u64, 68_106 - 12_500), result.gas_used);
        const account = (try db.get_account(authority.bytes)).?;
        try testing.expectEqual(@as(u64, 4), account.nonce);
        try testing.expectEqual(delegate, account.delegated_address.?);
        try testing.expectEqual(@as(u256, 1), try db.get_storage(authority.bytes, 0));
        try testing.expectEqual(@as(u256, 0), try db.get_storage(delegate.bytes, 0));
        try testing.expectEqual(@as(u64, 1), try db.get_nonce(sponsor.bytes));
        try testing.expectEqual(@as(usize, 0), db.snapshot_depth());
    }
}

test "EIP-7702 self-sponsored authorization sees the incremented sender nonce" {
    const crypto = primitives.crypto.Crypto;
    const schedule = hardforks.MAINNET;
    const key: crypto.PrivateKey = @as([32]u8, @splat(0x44));
    const sender = (try crypto.unaudited_getPublicKey(key)).toAddress();
    // PUSH1 1 PUSH1 0 SSTORE STOP
    const store_one = [_]u8{ 0x60, 0x01, 0x60, 0x00, 0x55, 0x00 };
    const delegate = Address.fromU256(0xDE1E);
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try db.set_account(
        delegate.bytes,
        .{ .balance = 0, .code_hash = try db.set_code(&store_one), .storage_root = @as([32]u8, @splat(0)), .nonce = 1 },
    );
    try db.set_account(
        sender.bytes,
        .{ .balance = ETHER, .code_hash = @as([32]u8, @splat(0)), .storage_root = @as([32]u8, @splat(0)), .nonce = 5 },
    );
    var host = Host.init(
        testing.allocator,
        &db,
        .{
            .chain_id = 8453,
            .number = 1,
            .timestamp = schedule.isthmus,
            .gas_limit = 30_000_000,
            .coinbase = constants.SEQUENCER_FEE_VAULT_ADDRESS,
            .base_fee = 0,
        },
    );
    defer host.deinit();
    var info = L1BlockInfo.empty();
    info.operator_fee_scalar = 0;
    info.operator_fee_constant = 0;
    // Chain ID 0 is valid on every chain. Tuple nonce 6 = transaction nonce 5 + 1.
    var auth = try primitives.Authorization.createAuthorization(testing.allocator, 0, delegate, 6, key);
    auth.v -= 27;
    const auths = [_]executor.Authorization{auth};
    const tx = executor.Transaction{
        .sender = sender,
        .envelope = &.{ 0x04, 0x0a },
        .gas_limit = 200_000,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = 0, .max_priority_fee_per_gas = 0 } },
        .base_fee = 0,
        .nonce = 5,
        .to = sender,
        .authorization_list = &auths,
    };
    const result = try executor.executeBase(
        &host,
        info,
        8453,
        schedule.isthmus,
        tx,
        constants.SEQUENCER_FEE_VAULT_ADDRESS,
    );
    try testing.expectEqual(deposits.Outcome.success, result.outcome);
    try testing.expectEqual(@as(u64, 68_106 - 12_500), result.gas_used);
    const account = (try db.get_account(sender.bytes)).?;
    try testing.expectEqual(@as(u64, 7), account.nonce);
    try testing.expectEqual(delegate, account.delegated_address.?);
    try testing.expectEqual(@as(u256, 1), try db.get_storage(sender.bytes, 0));
}

test "EIP-7702 invalid authorizations are skipped but still pay intrinsic gas" {
    const crypto = primitives.crypto.Crypto;
    const schedule = hardforks.MAINNET;
    const key: crypto.PrivateKey = @as([32]u8, @splat(0x42));
    const authority = (try crypto.unaudited_getPublicKey(key)).toAddress();
    const sponsor = Address.fromU256(0xA11CE);
    const delegate = Address.fromU256(0xDE1E);
    const target = Address.fromU256(0xB0B);
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try db.set_account(
        sponsor.bytes,
        .{ .balance = ETHER, .code_hash = @as([32]u8, @splat(0)), .storage_root = @as([32]u8, @splat(0)), .nonce = 0 },
    );
    try db.set_account(
        authority.bytes,
        .{ .balance = 1, .code_hash = @as([32]u8, @splat(0)), .storage_root = @as([32]u8, @splat(0)), .nonce = 3 },
    );
    var host = Host.init(
        testing.allocator,
        &db,
        .{
            .chain_id = 8453,
            .number = 1,
            .timestamp = schedule.jovian,
            .gas_limit = 30_000_000,
            .coinbase = constants.SEQUENCER_FEE_VAULT_ADDRESS,
            .base_fee = 0,
        },
    );
    defer host.deinit();
    var info = L1BlockInfo.empty();
    info.operator_fee_scalar = 0;
    info.operator_fee_constant = 0;
    // Wrong chain ID, then a nonce the authority does not have.
    var wrong_chain = try primitives.Authorization.createAuthorization(testing.allocator, 999, delegate, 3, key);
    wrong_chain.v -= 27;
    var wrong_nonce = try primitives.Authorization.createAuthorization(testing.allocator, 8453, delegate, 4, key);
    wrong_nonce.v -= 27;
    const auths = [_]executor.Authorization{ wrong_chain, wrong_nonce };
    const tx = executor.Transaction{
        .sender = sponsor,
        .envelope = &.{ 0x04, 0x0b },
        .gas_limit = 100_000,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = 0, .max_priority_fee_per_gas = 0 } },
        .base_fee = 0,
        .to = target,
        .authorization_list = &auths,
    };
    const result = try executor.executeBase(
        &host,
        info,
        8453,
        schedule.jovian,
        tx,
        constants.SEQUENCER_FEE_VAULT_ADDRESS,
    );
    try testing.expectEqual(deposits.Outcome.success, result.outcome);
    // 21,000 + 2 * 25,000; a skipped tuple earns no refund.
    try testing.expectEqual(@as(u64, 71_000), result.gas_used);
    const account = (try db.get_account(authority.bytes)).?;
    try testing.expectEqual(@as(u64, 3), account.nonce);
    try testing.expect(account.delegated_address == null);
    try testing.expectEqual(@as(u64, 1), try db.get_nonce(sponsor.bytes));

    // One gas below 21,000 + 2 * 25,000 is a rejection.
    var short = tx;
    short.nonce = 1;
    short.gas_limit = 70_999;
    try testing.expectError(
        error.IntrinsicGasTooLow,
        executor.executeBase(&host, info, 8453, schedule.jovian, short, constants.SEQUENCER_FEE_VAULT_ADDRESS),
    );
    try testing.expectEqual(@as(u64, 1), try db.get_nonce(sponsor.bytes));
}

test "EIP-7702 delegation and authority nonce persist when the execution reverts" {
    const crypto = primitives.crypto.Crypto;
    const schedule = hardforks.MAINNET;
    const key: crypto.PrivateKey = @as([32]u8, @splat(0x42));
    const authority = (try crypto.unaudited_getPublicKey(key)).toAddress();
    const sponsor = Address.fromU256(0xA11CE);
    // PUSH1 1 PUSH1 0 SSTORE PUSH1 0 PUSH1 0 REVERT
    const store_then_revert = [_]u8{ 0x60, 0x01, 0x60, 0x00, 0x55, 0x60, 0x00, 0x60, 0x00, 0xfd };
    const delegate = Address.fromU256(0xDE1E);
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try db.set_account(
        delegate.bytes,
        .{
            .balance = 0,
            .code_hash = try db.set_code(&store_then_revert),
            .storage_root = @as([32]u8, @splat(0)),
            .nonce = 1,
        },
    );
    try db.set_account(
        sponsor.bytes,
        .{ .balance = ETHER, .code_hash = @as([32]u8, @splat(0)), .storage_root = @as([32]u8, @splat(0)), .nonce = 0 },
    );
    try db.set_account(
        authority.bytes,
        .{ .balance = 1, .code_hash = @as([32]u8, @splat(0)), .storage_root = @as([32]u8, @splat(0)), .nonce = 3 },
    );
    var host = Host.init(
        testing.allocator,
        &db,
        .{
            .chain_id = 8453,
            .number = 1,
            .timestamp = schedule.isthmus,
            .gas_limit = 30_000_000,
            .coinbase = constants.SEQUENCER_FEE_VAULT_ADDRESS,
            .base_fee = 0,
        },
    );
    defer host.deinit();
    var info = L1BlockInfo.empty();
    info.operator_fee_scalar = 0;
    info.operator_fee_constant = 0;
    var auth = try primitives.Authorization.createAuthorization(testing.allocator, 8453, delegate, 3, key);
    auth.v -= 27;
    const auths = [_]executor.Authorization{auth};
    const tx = executor.Transaction{
        .sender = sponsor,
        .envelope = &.{ 0x04, 0x0c },
        .gas_limit = 200_000,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = 0, .max_priority_fee_per_gas = 0 } },
        .base_fee = 0,
        .value = 7,
        .to = authority,
        .authorization_list = &auths,
    };
    const result = try executor.executeBase(
        &host,
        info,
        8453,
        schedule.isthmus,
        tx,
        constants.SEQUENCER_FEE_VAULT_ADDRESS,
    );
    try testing.expectEqual(deposits.Outcome.revert, result.outcome);
    // 21,000 + 25,000 + 3 + 3 + 22,100 + 3 + 3 = 68,112. The authorization refund
    // applies to a reverted transaction too.
    try testing.expectEqual(@as(u64, 68_112 - 12_500), result.gas_used);
    const account = (try db.get_account(authority.bytes)).?;
    try testing.expectEqual(@as(u64, 4), account.nonce);
    try testing.expectEqual(delegate, account.delegated_address.?);
    // The frame's storage write and value transfer are undone.
    try testing.expectEqual(@as(u256, 0), try db.get_storage(authority.bytes, 0));
    try testing.expectEqual(@as(u256, 1), account.balance);
    try testing.expectEqual(ETHER, try db.get_balance(sponsor.bytes));
    try testing.expectEqual(@as(u64, 1), try db.get_nonce(sponsor.bytes));
    try testing.expectEqual(@as(usize, 0), db.snapshot_depth());
}

test "EIP-7702 type-4 is rejected before Isthmus without touching state" {
    const crypto = primitives.crypto.Crypto;
    const schedule = hardforks.MAINNET;
    const key: crypto.PrivateKey = @as([32]u8, @splat(0x42));
    const authority = (try crypto.unaudited_getPublicKey(key)).toAddress();
    const sponsor = Address.fromU256(0xA11CE);
    const delegate = Address.fromU256(0xDE1E);
    var auth = try primitives.Authorization.createAuthorization(testing.allocator, 8453, delegate, 0, key);
    auth.v -= 27;
    const auths = [_]executor.Authorization{auth};
    const cases = [_]struct { timestamp: u64, spec: OpSpecId }{
        .{ .timestamp = schedule.ecotone, .spec = .ECOTONE },
        .{ .timestamp = schedule.fjord, .spec = .FJORD },
        .{ .timestamp = schedule.granite, .spec = .GRANITE },
        .{ .timestamp = schedule.holocene, .spec = .HOLOCENE },
    };
    for (cases) |case| {
        try testing.expectEqual(case.spec, try schedule.specAt(case.timestamp));
        var db = Database.init(testing.allocator);
        defer db.deinit();
        try db.set_account(
            sponsor.bytes,
            .{
                .balance = ETHER,
                .code_hash = @as([32]u8, @splat(0)),
                .storage_root = @as([32]u8, @splat(0)),
                .nonce = 0,
            },
        );
        var host = Host.init(
            testing.allocator,
            &db,
            .{
                .chain_id = 8453,
                .number = 1,
                .timestamp = case.timestamp,
                .gas_limit = 30_000_000,
                .coinbase = constants.SEQUENCER_FEE_VAULT_ADDRESS,
                .base_fee = 0,
            },
        );
        defer host.deinit();
        const tx = executor.Transaction{
            .sender = sponsor,
            .envelope = &.{ 0x04, 0x0d },
            .gas_limit = 200_000,
            .fee = .{ .dynamic = .{ .max_fee_per_gas = 0, .max_priority_fee_per_gas = 0 } },
            .base_fee = 0,
            .to = authority,
            .authorization_list = &auths,
        };
        try testing.expectError(
            error.TxTypeNotSupported,
            executor.executeBase(
                &host,
                L1BlockInfo.empty(),
                8453,
                case.timestamp,
                tx,
                constants.SEQUENCER_FEE_VAULT_ADDRESS,
            ),
        );
        try testing.expect(!db.account_exists(authority.bytes));
        try testing.expectEqual(@as(u64, 0), try db.get_nonce(sponsor.bytes));
        try testing.expectEqual(@as(usize, 0), db.snapshot_depth());
    }
}

test "EIP-3860 init code limit applies from Canyon only; calldata has no size cap" {
    const sender = Address.fromU256(0xA11CE);
    // 49,153 zero bytes: STOP at once, deploying empty code.
    const oversized = try testing.allocator.alloc(u8, 49_153);
    defer testing.allocator.free(oversized);
    @memset(oversized, 0);
    const cases = [_]struct { spec: OpSpecId, len: usize, gas_used: ?u64 }{
        // Regolith (Ethereum MERGE) has no init code limit or word cost:
        // 53,000 + 49,153 * 4.
        .{ .spec = .REGOLITH, .len = 49_153, .gas_used = 249_612 },
        .{ .spec = .CANYON, .len = 49_153, .gas_used = null },
        // Jovian (Prague) checks the limit, not just the 21,000 + 49,153 * 10 floor.
        .{ .spec = .JOVIAN, .len = 49_153, .gas_used = null },
        // At the limit Canyon pays the EIP-3860 words: 53,000 + 49,152 * 4 + 1,536 * 2.
        .{ .spec = .CANYON, .len = 49_152, .gas_used = 252_680 },
    };
    for (cases) |case| {
        var db = Database.init(testing.allocator);
        defer db.deinit();
        try db.set_account(
            sender.bytes,
            .{
                .balance = ETHER,
                .code_hash = @as([32]u8, @splat(0)),
                .storage_root = @as([32]u8, @splat(0)),
                .nonce = 0,
            },
        );
        var host = Host.init(
            testing.allocator,
            &db,
            .{
                .chain_id = 10,
                .number = 1,
                .timestamp = 1,
                .gas_limit = 30_000_000,
                .coinbase = constants.SEQUENCER_FEE_VAULT_ADDRESS,
                .base_fee = 0,
            },
        );
        defer host.deinit();
        var info = L1BlockInfo.empty();
        info.operator_fee_scalar = 0;
        info.operator_fee_constant = 0;
        const tx = executor.Transaction{
            .sender = sender,
            .envelope = &.{ 0x01, 0x0e },
            .gas_limit = 600_000,
            .base_fee = 0,
            .is_call = false,
            .input = oversized[0..case.len],
        };
        if (case.gas_used) |gas_used| {
            const result = try executor.execute(&host, info, case.spec, tx, constants.SEQUENCER_FEE_VAULT_ADDRESS);
            try testing.expectEqual(deposits.Outcome.success, result.outcome);
            try testing.expectEqual(gas_used, result.gas_used);
            try testing.expectEqual(@as(u64, 1), try db.get_nonce(sender.bytes));
        } else {
            try testing.expectError(
                error.CreateInitCodeSizeLimit,
                executor.execute(&host, info, case.spec, tx, constants.SEQUENCER_FEE_VAULT_ADDRESS),
            );
            try testing.expectEqual(@as(u64, 0), try db.get_nonce(sender.bytes));
        }
        try testing.expectEqual(@as(usize, 0), db.snapshot_depth());
    }

    // Calldata above 4 MiB executes: 21,000 + 4,194,305 * 4 (no EIP-7623 floor on Ecotone).
    const calldata = try testing.allocator.alloc(u8, 4 * 1024 * 1024 + 1);
    defer testing.allocator.free(calldata);
    @memset(calldata, 0);
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try db.set_account(
        sender.bytes,
        .{ .balance = ETHER, .code_hash = @as([32]u8, @splat(0)), .storage_root = @as([32]u8, @splat(0)), .nonce = 0 },
    );
    var host = Host.init(
        testing.allocator,
        &db,
        .{
            .chain_id = 10,
            .number = 1,
            .timestamp = 1,
            .gas_limit = 30_000_000,
            .coinbase = constants.SEQUENCER_FEE_VAULT_ADDRESS,
            .base_fee = 0,
        },
    );
    defer host.deinit();
    const tx = executor.Transaction{
        .sender = sender,
        .envelope = &.{ 0x01, 0x0f },
        .gas_limit = 17_000_000,
        .base_fee = 0,
        .to = Address.fromU256(0xB0B),
        .input = calldata,
    };
    const result = try executor.execute(
        &host,
        L1BlockInfo.empty(),
        .ECOTONE,
        tx,
        constants.SEQUENCER_FEE_VAULT_ADDRESS,
    );
    try testing.expectEqual(deposits.Outcome.success, result.outcome);
    try testing.expectEqual(@as(u64, 21_000 + 4_194_305 * 4), result.gas_used);
}

test "BLOBBASEFEE defaults to 1 from Ecotone on; an explicit block value wins" {
    const schedule = hardforks.MAINNET;
    // BLOBBASEFEE PUSH1 0 SSTORE STOP
    const code = [_]u8{ 0x4a, 0x60, 0x00, 0x55, 0x00 };
    const target = Address.fromU256(0xC0DE);
    const sender = Address.fromU256(0xA11CE);
    const cases = [_]struct { timestamp: u64, spec: OpSpecId, block_value: ?u64, expected: u256 }{
        .{ .timestamp = schedule.ecotone, .spec = .ECOTONE, .block_value = null, .expected = 1 },
        .{ .timestamp = schedule.fjord, .spec = .FJORD, .block_value = null, .expected = 1 },
        .{ .timestamp = schedule.isthmus, .spec = .ISTHMUS, .block_value = null, .expected = 1 },
        .{ .timestamp = schedule.jovian, .spec = .JOVIAN, .block_value = null, .expected = 1 },
        .{ .timestamp = schedule.jovian, .spec = .JOVIAN, .block_value = 7, .expected = 7 },
    };
    for (cases) |case| {
        try testing.expectEqual(case.spec, try schedule.specAt(case.timestamp));
        var db = Database.init(testing.allocator);
        defer db.deinit();
        try db.set_account(
            target.bytes,
            .{ .balance = 0, .code_hash = try db.set_code(&code), .storage_root = @as([32]u8, @splat(0)), .nonce = 1 },
        );
        try db.set_account(
            sender.bytes,
            .{
                .balance = ETHER,
                .code_hash = @as([32]u8, @splat(0)),
                .storage_root = @as([32]u8, @splat(0)),
                .nonce = 0,
            },
        );
        var host = Host.init(
            testing.allocator,
            &db,
            .{
                .chain_id = 8453,
                .number = 1,
                .timestamp = case.timestamp,
                .gas_limit = 30_000_000,
                .coinbase = constants.SEQUENCER_FEE_VAULT_ADDRESS,
                .base_fee = 0,
                .blob_base_fee = case.block_value,
            },
        );
        defer host.deinit();
        var info = L1BlockInfo.empty();
        info.operator_fee_scalar = 0;
        info.operator_fee_constant = 0;
        const tx = executor.Transaction{
            .sender = sender,
            .envelope = &.{ 0x01, 0x10 },
            .gas_limit = 100_000,
            .base_fee = 0,
            .to = target,
        };
        const result = try executor.executeBase(
            &host,
            info,
            8453,
            case.timestamp,
            tx,
            constants.SEQUENCER_FEE_VAULT_ADDRESS,
        );
        try testing.expectEqual(deposits.Outcome.success, result.outcome);
        try testing.expectEqual(case.expected, try db.get_storage(target.bytes, 0));
    }
}

test "a recursive call chain runs on the frame stack and keeps every frame's write" {
    // SLOAD(0) + 1 -> SSTORE(0); CALL(GAS, ADDRESS, 0, 0, 0, 0, 0); STOP
    const code = [_]u8{
        0x60, 0x00, 0x54, 0x60, 0x01, 0x01, 0x60, 0x00, 0x55,
        0x60, 0x00, 0x80, 0x80, 0x80, 0x80, 0x30, 0x5a, 0xf1,
        0x00,
    };
    const target = Address.fromU256(0xC0DE);
    const sender = Address.fromU256(0xA11CE);
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try db.set_account(
        target.bytes,
        .{ .balance = 0, .code_hash = try db.set_code(&code), .storage_root = @as([32]u8, @splat(0)), .nonce = 1 },
    );
    try db.set_account(
        sender.bytes,
        .{ .balance = ETHER, .code_hash = @as([32]u8, @splat(0)), .storage_root = @as([32]u8, @splat(0)), .nonce = 0 },
    );
    var host = Host.init(
        testing.allocator,
        &db,
        .{
            .chain_id = 10,
            .number = 1,
            .timestamp = 1,
            .gas_limit = 30_000_000,
            .coinbase = constants.SEQUENCER_FEE_VAULT_ADDRESS,
            .base_fee = 0,
        },
    );
    defer host.deinit();
    // Each frame reserves its EVM memory buffer; the Debug test allocator commits all
    // of it, so the chain is kept short here.
    const tx = executor.Transaction{
        .sender = sender,
        .envelope = &.{ 0x01, 0x11 },
        .gas_limit = 60_000,
        .base_fee = 0,
        .to = target,
    };
    const result = try executor.execute(
        &host,
        L1BlockInfo.empty(),
        .ECOTONE,
        tx,
        constants.SEQUENCER_FEE_VAULT_ADDRESS,
    );
    try testing.expectEqual(deposits.Outcome.success, result.outcome);
    // EIP-150 forwards 63/64 of the gas at each level; 60,000 gas runs out after
    // 32 frames, each of which incremented the counter.
    try testing.expectEqual(@as(u256, 32), try db.get_storage(target.bytes, 0));
    try testing.expectEqual(@as(usize, 0), db.snapshot_depth());
}

test "touched empty fee recipient is pruned only after OP fee settlement" {
    const timestamp = hardforks.MAINNET.ecotone;
    const miner = constants.SEQUENCER_FEE_VAULT_ADDRESS;
    const sender = Address.fromU256(256);
    for ([_]u64{ 0, 1 }) |tip| {
        var db = Database.init(testing.allocator);
        defer db.deinit();
        try db.set_balance(sender.bytes, ETHER);
        try db.set_account(miner.bytes, Account.zero());
        try db.set_storage(miner.bytes, 1, 17);
        var host = Host.init(
            testing.allocator,
            &db,
            .{
                .chain_id = 8453,
                .number = 1,
                .timestamp = timestamp,
                .gas_limit = 1_000_000,
                .coinbase = miner,
                .base_fee = 0,
            },
        );
        defer host.deinit();
        const tx = executor.Transaction{
            .sender = sender,
            .envelope = &.{1},
            .gas_limit = 21_000,
            .fee = .{ .legacy = tip },
            .base_fee = 0,
            .to = miner,
        };
        const result = try executor.executeBase(&host, L1BlockInfo.empty(), 8453, timestamp, tx, miner);
        try testing.expectEqual(deposits.Outcome.success, result.outcome);
        try testing.expectEqual(tip != 0, db.account_exists(miner.bytes));
        try testing.expectEqual(@as(u256, 21_000) * tip, try db.get_balance(miner.bytes));
        try testing.expectEqual(@as(u256, if (tip == 0) 0 else 17), try db.get_storage(miner.bytes, 1));
    }
}

test "Base Azul: EIP-7951 reprices P256VERIFY from 3450 (Jovian) to 6900 gas (Azul)" {
    const schedule = hardforks.MAINNET;
    const sender = Address.fromU256(0xA11CE);
    var p256_input: [160]u8 = undefined;
    _ = try std.fmt.hexToBytes(&p256_input, "4cee90eb86eaa050036147a12d49004b6b9c72bd725d39d4785011fe190f0b4d" ++
        "a73bd4903f0ce3b639bbbf6e8e80d16931ff4bcf5993d58468e8fb19086e8cac" ++
        "36dbcd03009df8c59286b162af3bd7fcc0450c9aa81be5d10d312af6c66b1d60" ++
        "4aebd3099c618202fcfe16ae7770b0c49ab5eadf74b754204a3bb6060e44eff3" ++
        "7618b065f9832de4ca6ca971a7a1adc826d0f7c00181a5fb2ddf79ae00b4e10e");
    // Contract calls P256VERIFY(0x100) with CALLDATA and stores the 32-byte result at slot 0.
    // CALLDATASIZE PUSH1 0 PUSH1 0 CALLDATACOPY
    // PUSH1 32 PUSH1 0 CALLDATASIZE PUSH1 0 PUSH2 0x0100 GAS STATICCALL
    // PUSH1 0 MLOAD PUSH1 0 SSTORE STOP
    const caller_code = [_]u8{
        0x36, 0x60, 0x00, 0x60, 0x00, 0x37,
        0x60, 0x20, 0x60, 0x00, 0x36, 0x60,
        0x00, 0x61, 0x01, 0x00, 0x5a, 0xfa,
        0x60, 0x00, 0x51, 0x60, 0x00, 0x55,
        0x00,
    };
    const target = Address.fromU256(0xC0DE);
    var info = L1BlockInfo.empty();
    info.operator_fee_scalar = 0;
    info.operator_fee_constant = 0;

    var jovian_gas: u64 = 0;
    var azul_gas: u64 = 0;
    for ([_]struct { ts: u64, out: *u64 }{
        .{ .ts = schedule.jovian, .out = &jovian_gas },
        .{ .ts = schedule.azul.?, .out = &azul_gas },
    }) |case| {
        var db = Database.init(testing.allocator);
        defer db.deinit();
        try db.set_account(
            target.bytes,
            .{
                .balance = 0,
                .code_hash = try db.set_code(&caller_code),
                .storage_root = @as([32]u8, @splat(0)),
                .nonce = 1,
            },
        );
        try db.set_balance(sender.bytes, ETHER);
        var host = Host.init(testing.allocator, &db, .{
            .chain_id = 8453,
            .number = 1,
            .timestamp = case.ts,
            .gas_limit = 30_000_000,
            .coinbase = constants.SEQUENCER_FEE_VAULT_ADDRESS,
            .base_fee = 0,
        });
        defer host.deinit();
        const tx = executor.Transaction{
            .sender = sender,
            .envelope = &.{ 0x01, 0x20 },
            .gas_limit = 100_000,
            .base_fee = 0,
            .to = target,
            .input = &p256_input,
        };
        const result = try executor.executeBase(&host, info, 8453, case.ts, tx, constants.SEQUENCER_FEE_VAULT_ADDRESS);
        try testing.expectEqual(deposits.Outcome.success, result.outcome);
        try testing.expectEqual(@as(u256, 1), try db.get_storage(target.bytes, 0));
        case.out.* = result.gas_used;
    }
    try testing.expectEqual(jovian_gas + 3450, azul_gas);
}

test "Base Azul: EIP-7825 caps user txs at 16,777,216 gas while exempting deposits" {
    const schedule = hardforks.MAINNET;
    const sender = Address.fromU256(0xA11CE);
    const receiver = Address.fromU256(0xB0B);
    const cap: u64 = 1 << 24; // EIP-7825 TX_GAS_LIMIT_CAP (16,777,216)
    var info = L1BlockInfo.empty();
    info.operator_fee_scalar = 0;
    info.operator_fee_constant = 0;

    var db = Database.init(testing.allocator);
    defer db.deinit();
    try db.set_balance(sender.bytes, ETHER);
    var host = Host.init(testing.allocator, &db, .{
        .chain_id = 8453,
        .number = 1,
        .timestamp = schedule.azul.?,
        .gas_limit = 30_000_000,
        .coinbase = constants.SEQUENCER_FEE_VAULT_ADDRESS,
        .base_fee = 1,
    });
    defer host.deinit();

    // Above cap: user tx rejected and rolled back cleanly.
    const over_cap = executor.Transaction{
        .sender = sender,
        .envelope = &.{ 0x01, 0x21 },
        .gas_limit = cap + 1,
        .fee = .{ .legacy = 1 },
        .base_fee = 1,
        .to = receiver,
    };
    try testing.expectError(
        error.GasLimitExceedsCap,
        executor.executeBase(&host, info, 8453, schedule.azul.?, over_cap, constants.SEQUENCER_FEE_VAULT_ADDRESS),
    );
    try testing.expectEqual(ETHER, try db.get_balance(sender.bytes));
    try testing.expectEqual(@as(u64, 0), try db.get_nonce(sender.bytes));
    try testing.expectEqual(@as(usize, 0), db.snapshot_depth());

    // At cap: user tx succeeds on Azul.
    var at_cap = over_cap;
    at_cap.gas_limit = cap;
    const ok = try executor.executeBase(
        &host,
        info,
        8453,
        schedule.azul.?,
        at_cap,
        constants.SEQUENCER_FEE_VAULT_ADDRESS,
    );
    try testing.expectEqual(deposits.Outcome.success, ok.outcome);
    try testing.expectEqual(@as(u64, 21_000), ok.gas_used);

    // Above cap: deposit tx is exempt from EIP-7825 and succeeds on Azul.
    const big_deposit = executor.Transaction{
        .sender = sender,
        .envelope = &.{ 0x7E, 0x22 },
        .gas_limit = cap + 1,
        .base_fee = 1,
        .to = receiver,
        .value = 5,
        .deposit = layer2.optimism.transaction.DepositTransactionParts.deposit(@splat(0x55), 10, false),
    };
    const dep_res = try executor.executeBase(
        &host,
        info,
        8453,
        schedule.azul.?,
        big_deposit,
        constants.SEQUENCER_FEE_VAULT_ADDRESS,
    );
    try testing.expectEqual(deposits.Outcome.success, dep_res.outcome);
    try testing.expectEqual(@as(u256, 5), try db.get_balance(receiver.bytes));
}

test "Base Azul: EIP-7939 CLZ opcode executes on Azul and halts on Jovian" {
    const schedule = hardforks.MAINNET;
    // PUSH1 0x01, CLZ (0x1e), PUSH1 0x00, SSTORE, STOP
    const code = [_]u8{ 0x60, 0x01, 0x1e, 0x60, 0x00, 0x55, 0x00 };
    const sender = Address.fromU256(0xA11CE);
    const target = Address.fromU256(0xC0DE);
    var info = L1BlockInfo.empty();
    info.operator_fee_scalar = 0;
    info.operator_fee_constant = 0;

    for ([_]struct { ts: u64, expect_ok: bool }{
        .{ .ts = schedule.jovian, .expect_ok = false },
        .{ .ts = schedule.azul.?, .expect_ok = true },
    }) |case| {
        var db = Database.init(testing.allocator);
        defer db.deinit();
        try db.set_account(
            target.bytes,
            .{ .balance = 0, .code_hash = try db.set_code(&code), .storage_root = @as([32]u8, @splat(0)), .nonce = 1 },
        );
        try db.set_balance(sender.bytes, ETHER);
        var host = Host.init(testing.allocator, &db, .{
            .chain_id = 8453,
            .number = 1,
            .timestamp = case.ts,
            .gas_limit = 30_000_000,
            .coinbase = constants.SEQUENCER_FEE_VAULT_ADDRESS,
            .base_fee = 0,
        });
        defer host.deinit();
        const tx = executor.Transaction{
            .sender = sender,
            .envelope = &.{ 0x01, 0x23 },
            .gas_limit = 100_000,
            .base_fee = 0,
            .to = target,
        };
        const result = try executor.executeBase(&host, info, 8453, case.ts, tx, constants.SEQUENCER_FEE_VAULT_ADDRESS);
        if (case.expect_ok) {
            try testing.expectEqual(deposits.Outcome.success, result.outcome);
            try testing.expectEqual(@as(u256, 255), try db.get_storage(target.bytes, 0));
        } else {
            try testing.expectEqual(deposits.Outcome.halt, result.outcome);
            try testing.expectEqual(@as(u256, 0), try db.get_storage(target.bytes, 0));
        }
    }
}

test "Base Sepolia block 57122811 tx 2 regression: deposit value above balance + mint fails with full gas" {
    // Regression from needlefish op_test.zig: a deposit whose value exceeds balance + mint
    // halts, consumes its entire gas limit, keeps the mint and nonce bump, and transfers 0.
    const ts = hardforks.SEPOLIA.jovian;
    const depositor = Address.fromU256(0xDE9051);
    const target = Address.fromU256(0x7A9E7);
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try db.set_account(depositor.bytes, .{
        .balance = 3,
        .nonce = 7,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    });
    var host = Host.init(testing.allocator, &db, .{
        .chain_id = 84532,
        .number = 57_122_811,
        .timestamp = ts,
        .gas_limit = 30_000_000,
        .coinbase = constants.SEQUENCER_FEE_VAULT_ADDRESS,
        .base_fee = 0,
    });
    defer host.deinit();

    var tx = executor.Transaction{
        .sender = depositor,
        .envelope = &.{ 0x7E, 0x01 },
        .gas_limit = 100_000,
        .base_fee = 0,
        .to = target,
        .value = 5,
        .deposit = layer2.optimism.transaction.DepositTransactionParts.deposit(@splat(0x11), 1, false),
    };
    const failed = try executor.executeBaseFromState(
        &host,
        &db,
        57_122_811,
        84532,
        ts,
        tx,
        constants.SEQUENCER_FEE_VAULT_ADDRESS,
    );
    try testing.expectEqual(deposits.Outcome.halt, failed.outcome);
    try testing.expectEqual(@as(u64, 100_000), failed.gas_used);
    try testing.expectEqual(@as(u256, 4), try db.get_balance(depositor.bytes));
    try testing.expectEqual(@as(u64, 8), try db.get_nonce(depositor.bytes));
    try testing.expectEqual(@as(u256, 0), try db.get_balance(target.bytes));

    // A second deposit minting 1 brings balance to 5 == value, so the transfer succeeds at 21,000 gas.
    tx.deposit = layer2.optimism.transaction.DepositTransactionParts.deposit(@splat(0x22), 1, false);
    const paid = try executor.executeBaseFromState(
        &host,
        &db,
        57_122_811,
        84532,
        ts,
        tx,
        constants.SEQUENCER_FEE_VAULT_ADDRESS,
    );
    try testing.expectEqual(deposits.Outcome.success, paid.outcome);
    try testing.expectEqual(@as(u64, 21_000), paid.gas_used);
    try testing.expectEqual(@as(u256, 0), try db.get_balance(depositor.bytes));
    try testing.expectEqual(@as(u64, 9), try db.get_nonce(depositor.bytes));
    try testing.expectEqual(@as(u256, 5), try db.get_balance(target.bytes));
}

test "Base block sequence: L1 attributes deposit updates L1Block storage read by executeBaseFromState" {
    const ts = hardforks.MAINNET.azul.?;
    const l1_block = layer2.base.predeploys.L1_BLOCK_INFO;
    const depositor = layer2.base.predeploys.DEPOSITOR_ACCOUNT;
    const sender = Address.fromU256(0xA11CE);
    const receiver = Address.fromU256(0xB0B);

    // Minimal L1Block updater: reads 4 words from calldata into slots 1, 3, 7, 8.
    // PUSH1 0 CALLDATALOAD PUSH1 1 SSTORE
    // PUSH1 32 CALLDATALOAD PUSH1 3 SSTORE
    // PUSH1 64 CALLDATALOAD PUSH1 7 SSTORE
    // PUSH1 96 CALLDATALOAD PUSH1 8 SSTORE STOP
    const l1_updater = [_]u8{
        0x60, 0x00, 0x35, 0x60, 0x01, 0x55,
        0x60, 0x20, 0x35, 0x60, 0x03, 0x55,
        0x60, 0x40, 0x35, 0x60, 0x07, 0x55,
        0x60, 0x60, 0x35, 0x60, 0x08, 0x55,
        0x00,
    };
    var calldata: [128]u8 = @splat(0);
    // Slot 1: l1_base_fee = 1_000_000_000 (1 gwei)
    std.mem.writeInt(u256, calldata[0..32], 1_000_000_000, .big);
    // Slot 3: base_fee_scalar = 2_000 at [16..20), blob_base_fee_scalar = 1_000_000 at [20..24)
    const slot3: u256 = (@as(u256, 2_000) << (12 * 8)) | (@as(u256, 1_000_000) << (8 * 8));
    std.mem.writeInt(u256, calldata[32..64], slot3, .big);
    // Slot 7: l1_blob_base_fee = 1
    std.mem.writeInt(u256, calldata[64..96], 1, .big);
    // Slot 8: da_footprint_scalar = 400 at [18..20), operator_scalar = 3 at [20..24), operator_constant = 500
    // at [24..32)
    const slot8: u256 = (@as(u256, 400) << (12 * 8)) | (@as(u256, 3) << (8 * 8)) | 500;
    std.mem.writeInt(u256, calldata[96..128], slot8, .big);

    var db = Database.init(testing.allocator);
    defer db.deinit();
    try db.set_account(
        l1_block.bytes,
        .{
            .balance = 0,
            .code_hash = try db.set_code(&l1_updater),
            .storage_root = @as([32]u8, @splat(0)),
            .nonce = 1,
        },
    );
    try db.set_balance(sender.bytes, ETHER);
    var host = Host.init(testing.allocator, &db, .{
        .chain_id = 8453,
        .number = 50_000_000,
        .timestamp = ts,
        .gas_limit = 30_000_000,
        .coinbase = constants.SEQUENCER_FEE_VAULT_ADDRESS,
        .base_fee = 100,
    });
    defer host.deinit();

    // Tx 0: L1 attributes deposit updates L1Block storage.
    const l1_tx = executor.Transaction{
        .sender = depositor,
        .envelope = &.{ 0x7E, 0x00 },
        .gas_limit = 1_000_000,
        .base_fee = 100,
        .to = l1_block,
        .input = &calldata,
        .deposit = layer2.optimism.transaction.DepositTransactionParts.deposit(@splat(0xAA), 0, false),
    };
    const l1_res = try executor.executeBaseFromState(
        &host,
        &db,
        50_000_000,
        8453,
        ts,
        l1_tx,
        constants.SEQUENCER_FEE_VAULT_ADDRESS,
    );
    try testing.expectEqual(deposits.Outcome.success, l1_res.outcome);

    // Tx 1: User EIP-1559 tx reads the updated L1Block slots automatically and settles all four vaults.
    const user_env = [_]u8{0x02} ++ @as([110]u8, @splat(0x42));
    const user_tx = executor.Transaction{
        .sender = sender,
        .envelope = &user_env,
        .gas_limit = 50_000,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = 150, .max_priority_fee_per_gas = 50 } },
        .base_fee = 100,
        .value = 123,
        .to = receiver,
    };
    const user_res = try executor.executeBaseFromState(
        &host,
        &db,
        50_000_000,
        8453,
        ts,
        user_tx,
        constants.SEQUENCER_FEE_VAULT_ADDRESS,
    );
    try testing.expectEqual(deposits.Outcome.success, user_res.outcome);
    try testing.expectEqual(@as(u64, 21_000), user_res.gas_used);
    try testing.expectEqual(@as(u256, 21_000 * 50), try db.get_balance(constants.SEQUENCER_FEE_VAULT_ADDRESS.bytes));
    try testing.expectEqual(@as(u256, 21_000 * 100), try db.get_balance(constants.BASE_FEE_VAULT_ADDRESS.bytes));
    try testing.expect((try db.get_balance(constants.L1_FEE_VAULT_ADDRESS.bytes)) > 0);
    // Jovian/Azul operator fee: 21_000 * 3 * 100 + 500
    try testing.expectEqual(
        @as(u256, 21_000 * 3 * 100 + 500),
        try db.get_balance(constants.OPERATOR_FEE_VAULT_ADDRESS.bytes),
    );
    try testing.expectEqual(@as(u256, 123), try db.get_balance(receiver.bytes));
}

test "Canyon irregular transition deploys canonical CREATE2 deployer executable on real EVM" {
    const ts = hardforks.MAINNET.canyon;
    const sender = Address.fromU256(0xA11CE);
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try db.set_balance(sender.bytes, ETHER);
    var host = Host.init(testing.allocator, &db, .{
        .chain_id = 8453,
        .number = 9_101_527,
        .timestamp = ts,
        .gas_limit = 30_000_000,
        .coinbase = constants.SEQUENCER_FEE_VAULT_ADDRESS,
        .base_fee = 0,
    });
    defer host.deinit();

    try testing.expect(layer2.base.transitions.isCanyonActivationBlock(hardforks.MAINNET, ts));
    try host.applyCanyonTransition();
    // Calling the CREATE2 deployer with empty calldata executes its receive() path cleanly.
    const tx = executor.Transaction{
        .sender = sender,
        .envelope = &.{ 0x01, 0x30 },
        .gas_limit = 100_000,
        .base_fee = 0,
        .to = layer2.base.predeploys.CREATE2_DEPLOYER,
    };
    const result = try executor.executeBaseFromState(
        &host,
        &db,
        9_101_527,
        8453,
        ts,
        tx,
        constants.SEQUENCER_FEE_VAULT_ADDRESS,
    );
    try testing.expectEqual(deposits.Outcome.success, result.outcome);
    try testing.expect(result.gas_used > 21_000);
}

test "E2E multi-block OP Stack/Base lifecycle: L1Block slots 0..8, tryFetch, Jovian DA footprint, and Holocene->Isthmus->Jovian extraData chaining" {
    const schedule = hardforks.MAINNET;
    const e1559 = layer2.optimism.eip1559;
    const daf = layer2.optimism.da_footprint;
    const base_chain = layer2.base.BaseChain.mainnet;
    const l1_block = constants.L1_BLOCK_ADDRESS;
    const depositor = layer2.base.predeploys.DEPOSITOR_ACCOUNT;
    const sender = Address.fromU256(0xA11CE);
    const receiver = Address.fromU256(0xB0B);

    // L1Block updater writing slots 0..8 from 9 32-byte calldata words.
    const l1_updater = [_]u8{
        0x60, 0x00, 0x35, 0x60, 0x00, 0x55,
        0x60, 0x20, 0x35, 0x60, 0x01, 0x55,
        0x60, 0x40, 0x35, 0x60, 0x02, 0x55,
        0x60, 0x60, 0x35, 0x60, 0x03, 0x55,
        0x60, 0x80, 0x35, 0x60, 0x04, 0x55,
        0x60, 0xa0, 0x35, 0x60, 0x05, 0x55,
        0x60, 0xc0, 0x35, 0x60, 0x06, 0x55,
        0x60, 0xe0, 0x35, 0x60, 0x07, 0x55,
        0x61, 0x01, 0x00, 0x35, 0x60, 0x08,
        0x55, 0x00,
    };

    var db = Database.init(testing.allocator);
    defer db.deinit();
    try db.set_account(l1_block.bytes, .{
        .balance = 0,
        .code_hash = try db.set_code(&l1_updater),
        .storage_root = @as([32]u8, @splat(0)),
        .nonce = 1,
    });
    try db.set_balance(sender.bytes, 10 * ETHER);

    // Block 1 (Holocene) -> Block 2 (Isthmus) -> Block 3 (Jovian)
    const block_gas_limit: u64 = 30_000_000;
    var holo_extra_buf: [e1559.JOVIAN_EXTRA_DATA_LEN]u8 = undefined;
    const holo_extra = e1559.encodeExtraData(&holo_extra_buf, .{ .denominator = 250, .elasticity = 6 });
    var jov_extra_buf: [e1559.JOVIAN_EXTRA_DATA_LEN]u8 = undefined;
    const jov_extra = e1559.encodeExtraData(
        &jov_extra_buf,
        .{ .denominator = 250, .elasticity = 6, .min_base_fee = 50_000_000 },
    );

    const BlockStep = struct {
        number: u64,
        ts: u64,
        spec: OpSpecId,
        l1_base_fee: u64,
        base_scalar: u32,
        blob_scalar: u32,
        blob_base_fee: u64,
        op_scalar: u32,
        op_const: u64,
        da_scalar: u16,
    };
    const steps = [_]BlockStep{
        .{
            .number = 100,
            .ts = schedule.holocene,
            .spec = .HOLOCENE,
            .l1_base_fee = 1_000_000_000,
            .base_scalar = 1_500,
            .blob_scalar = 800_000,
            .blob_base_fee = 10,
            .op_scalar = 0,
            .op_const = 0,
            .da_scalar = 0,
        },
        .{
            .number = 101,
            .ts = schedule.isthmus,
            .spec = .ISTHMUS,
            .l1_base_fee = 1_200_000_000,
            .base_scalar = 1_800,
            .blob_scalar = 900_000,
            .blob_base_fee = 20,
            .op_scalar = 2_000_000,
            .op_const = 500,
            .da_scalar = 0,
        },
        .{
            .number = 102,
            .ts = schedule.jovian,
            .spec = .JOVIAN,
            .l1_base_fee = 1_500_000_000,
            .base_scalar = 2_200,
            .blob_scalar = 1_000_000,
            .blob_base_fee = 30,
            .op_scalar = 4,
            .op_const = 750,
            .da_scalar = 400,
        },
    };

    var cur_base_fee: u256 = 1_000_000_000;
    var prev_ts: ?u64 = null;
    var prev_parent: ?e1559.Parent = null;
    var sender_nonce: u64 = 0;

    for (steps) |st| {
        if (prev_ts) |p_ts| {
            cur_base_fee = try base_chain.nextBaseFee(p_ts, st.ts, prev_parent.?);
        }
        try testing.expectEqual(st.spec, try schedule.specAt(st.ts));

        var calldata: [9 * 32]u8 = @splat(0);
        // Slot 0: number/timestamp packed marker
        std.mem.writeInt(u256, calldata[0..32], (@as(u256, st.ts) << 64) | st.number, .big);
        // Slot 1: l1_base_fee
        std.mem.writeInt(u256, calldata[32..64], st.l1_base_fee, .big);
        // Slot 2: l1_block_hash marker
        std.mem.writeInt(u256, calldata[64..96], 0xdeadbeef0000 + st.number, .big);
        // Slot 3: base_fee_scalar at [16..20), blob_base_fee_scalar at [20..24)
        var s3: [32]u8 = @splat(0);
        std.mem.writeInt(u32, s3[constants.BASE_FEE_SCALAR_OFFSET..][0..4], st.base_scalar, .big);
        std.mem.writeInt(u32, s3[constants.BLOB_BASE_FEE_SCALAR_OFFSET..][0..4], st.blob_scalar, .big);
        @memcpy(calldata[96..128], &s3);
        // Slot 4..6: sequence number, overhead, scalar
        std.mem.writeInt(u256, calldata[128..160], st.number, .big);
        std.mem.writeInt(u256, calldata[160..192], 188, .big);
        std.mem.writeInt(u256, calldata[192..224], 1_000, .big);
        // Slot 7: l1_blob_base_fee
        std.mem.writeInt(u256, calldata[224..256], st.blob_base_fee, .big);
        // Slot 8: da_footprint_scalar at [18..20), operator_scalar at [20..24), operator_constant at [24..32)
        var s8: [32]u8 = @splat(0);
        std.mem.writeInt(u16, s8[constants.DA_FOOTPRINT_GAS_SCALAR_OFFSET..][0..2], st.da_scalar, .big);
        std.mem.writeInt(u32, s8[constants.OPERATOR_FEE_SCALAR_OFFSET..][0..4], st.op_scalar, .big);
        std.mem.writeInt(u64, s8[constants.OPERATOR_FEE_CONSTANT_OFFSET..][0..8], st.op_const, .big);
        @memcpy(calldata[256..288], &s8);

        var host = Host.init(testing.allocator, &db, .{
            .chain_id = 8453,
            .number = st.number,
            .timestamp = st.ts,
            .gas_limit = block_gas_limit,
            .coinbase = constants.SEQUENCER_FEE_VAULT_ADDRESS,
            .base_fee = @intCast(cur_base_fee),
        });
        defer host.deinit();

        const l1_env = [_]u8{ 0x7E, @truncate(st.number) };
        const l1_res = try executor.executeBaseFromState(&host, &db, st.number, 8453, st.ts, .{
            .sender = depositor,
            .envelope = &l1_env,
            .gas_limit = 1_000_000,
            .base_fee = cur_base_fee,
            .to = l1_block,
            .input = &calldata,
            .deposit = layer2.optimism.transaction.DepositTransactionParts.deposit(@splat(@truncate(st.number)), 0, false),
        }, constants.SEQUENCER_FEE_VAULT_ADDRESS);
        try testing.expectEqual(deposits.Outcome.success, l1_res.outcome);

        // Verify L1BlockInfo.tryFetch reads back every slot written to evm.Database.
        const fetched = try L1BlockInfo.tryFetch(Database, &db, st.number, st.spec);
        try testing.expectEqual(@as(u256, st.l1_base_fee), fetched.l1_base_fee);
        try testing.expectEqual(@as(u256, st.base_scalar), fetched.l1_base_fee_scalar);
        try testing.expectEqual(@as(?u256, st.blob_scalar), fetched.l1_blob_base_fee_scalar);
        try testing.expectEqual(@as(?u256, st.blob_base_fee), fetched.l1_blob_base_fee);
        if (st.spec.isAtLeast(.ISTHMUS)) {
            try testing.expectEqual(@as(?u256, st.op_scalar), fetched.operator_fee_scalar);
            try testing.expectEqual(@as(?u256, st.op_const), fetched.operator_fee_constant);
        }
        if (st.spec.isAtLeast(.JOVIAN)) {
            try testing.expectEqual(@as(?u16, st.da_scalar), fetched.da_footprint_gas_scalar);
        }

        // Execute user EIP-1559 tx in this block.
        const user_env = [_]u8{0x02} ++ @as([120]u8, @splat(@truncate(st.number)));
        const user_res = try executor.executeBaseFromState(&host, &db, st.number, 8453, st.ts, .{
            .sender = sender,
            .envelope = &user_env,
            .gas_limit = 100_000,
            .fee = .{ .dynamic = .{ .max_fee_per_gas = cur_base_fee + 50, .max_priority_fee_per_gas = 50 } },
            .base_fee = cur_base_fee,
            .value = 100,
            .nonce = sender_nonce,
            .to = receiver,
        }, constants.SEQUENCER_FEE_VAULT_ADDRESS);
        try testing.expectEqual(deposits.Outcome.success, user_res.outcome);
        sender_nonce += 1;

        const block_txs = [_][]const u8{ &l1_env, &user_env };
        const block_fp: ?u64 = if (st.spec.isAtLeast(.JOVIAN)) blk: {
            const fp = daf.blockDaFootprint(&block_txs, fetched.da_footprint_gas_scalar.?);
            try testing.expectEqual(@as(u64, 100 * 400), fp);
            try daf.validateBlockDaFootprint(fp, block_gas_limit);
            break :blk fp;
        } else null;

        prev_ts = st.ts;
        prev_parent = .{
            .gas_limit = block_gas_limit,
            .gas_used = l1_res.gas_used + user_res.gas_used,
            .blob_gas_used = block_fp,
            .base_fee = cur_base_fee,
            .extra_data = if (st.spec.isAtLeast(.JOVIAN)) jov_extra else holo_extra,
        };
    }

    // Chain one more Jovian child block to verify Jovian min_base_fee floor and blob_gas_used metering.
    const next_jovian_base_fee = try base_chain.nextBaseFee(schedule.jovian, schedule.jovian + 2, prev_parent.?);
    try testing.expect(next_jovian_base_fee >= 50_000_000);
    try testing.expectEqual(@as(u256, 300), try db.get_balance(receiver.bytes));
    try testing.expectEqual(@as(usize, 0), db.snapshot_depth());
}

test "E2E OP Stack EIP-7702 + P256VERIFY (3450 gas) + SELFDESTRUCT targeting SEQUENCER_FEE_VAULT" {
    const crypto = primitives.crypto.Crypto;
    const schedule = hardforks.MAINNET;
    const ts = schedule.jovian;
    try testing.expectEqual(OpSpecId.JOVIAN, try schedule.specAt(ts));

    // RIP-7212 reference vector.
    var p256_in: [160]u8 = undefined;
    _ = try std.fmt.hexToBytes(&p256_in, "4cee90eb86eaa050036147a12d49004b6b9c72bd725d39d4785011fe190f0b4d" ++
        "a73bd4903f0ce3b639bbbf6e8e80d16931ff4bcf5993d58468e8fb19086e8cac" ++
        "36dbcd03009df8c59286b162af3bd7fcc0450c9aa81be5d10d312af6c66b1d60" ++
        "4aebd3099c618202fcfe16ae7770b0c49ab5eadf74b754204a3bb6060e44eff3" ++
        "7618b065f9832de4ca6ca971a7a1adc826d0f7c00181a5fb2ddf79ae00b4e10e");

    // Delegate bytecode:
    //   CALLDATACOPY(0x40, 0, CALLDATASIZE)
    //   STATICCALL(3450, 0x100, 0x40, CALLDATASIZE, 0, 32)
    //   SSTORE(0, success)
    //   SSTORE(1, MLOAD(0))
    //   PUSH20 SEQUENCER_FEE_VAULT_ADDRESS
    //   SELFDESTRUCT
    const seq_bytes = constants.SEQUENCER_FEE_VAULT_ADDRESS.bytes;
    const delegate_code = [_]u8{
        0x36, 0x60, 0x00, 0x60, 0x40, 0x37,
        0x60, 0x20, 0x60, 0x00, 0x36, 0x60,
        0x40,
        0x61, 0x01, 0x00, // PUSH2 0x0100 (P256VERIFY)
        0x61, 0x0d, 0x7a, // PUSH2 3450 (exact RIP-7212 gas)
        0xfa, // STATICCALL
        0x60, 0x00, 0x55, // SSTORE(0, success)
        0x60, 0x00, 0x51, 0x60, 0x01, 0x55, // SSTORE(1, result)
        0x73, // PUSH20 SEQUENCER_FEE_VAULT_ADDRESS
    } ++ seq_bytes ++ [_]u8{
        0xff, // SELFDESTRUCT
    };

    const key: crypto.PrivateKey = @splat(0x77);
    const authority = (try crypto.unaudited_getPublicKey(key)).toAddress();
    const sponsor = Address.fromU256(0xA11CE);
    const delegate = Address.fromU256(0xDE1E);

    var db = Database.init(testing.allocator);
    defer db.deinit();
    try db.set_account(delegate.bytes, .{
        .balance = 0,
        .code_hash = try db.set_code(&delegate_code),
        .storage_root = @as([32]u8, @splat(0)),
        .nonce = 1,
    });
    const sponsor_init: u256 = 2 * ETHER;
    const auth_init: u256 = 50_000;
    try db.set_account(sponsor.bytes, .{
        .balance = sponsor_init,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
        .nonce = 0,
    });
    try db.set_account(authority.bytes, .{
        .balance = auth_init,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
        .nonce = 2,
    });

    const base_fee: u64 = 100;
    const priority_fee: u64 = 25;
    var host = Host.init(testing.allocator, &db, .{
        .chain_id = 8453,
        .number = 500,
        .timestamp = ts,
        .gas_limit = 30_000_000,
        .coinbase = constants.SEQUENCER_FEE_VAULT_ADDRESS,
        .base_fee = base_fee,
    });
    defer host.deinit();

    var info = L1BlockInfo.empty();
    info.l1_base_fee = 1_000_000_000;
    info.l1_base_fee_scalar = 2_000;
    info.l1_blob_base_fee = 10;
    info.l1_blob_base_fee_scalar = 1_000_000;
    info.operator_fee_scalar = 3;
    info.operator_fee_constant = 200;
    info.da_footprint_gas_scalar = 400;

    var auth = try primitives.Authorization.createAuthorization(testing.allocator, 8453, delegate, 2, key);
    auth.v -= 27;
    const auths = [_]executor.Authorization{auth};
    const env = [_]u8{0x04} ++ @as([80]u8, @splat(0x55));
    const tx_value: u256 = 12_345;
    const tx = executor.Transaction{
        .sender = sponsor,
        .envelope = &env,
        .gas_limit = 300_000,
        .fee = .{ .dynamic = .{
            .max_fee_per_gas = base_fee + priority_fee,
            .max_priority_fee_per_gas = priority_fee,
        } },
        .base_fee = base_fee,
        .value = tx_value,
        .to = authority,
        .input = &p256_in,
        .authorization_list = &auths,
    };

    const total_before = sponsor_init + auth_init;
    const result = try executor.executeBase(&host, info, 8453, ts, tx, constants.SEQUENCER_FEE_VAULT_ADDRESS);
    try testing.expectEqual(deposits.Outcome.success, result.outcome);

    // P256VERIFY verified at exact 3450 gas inside EIP-7702 delegated code.
    try testing.expectEqual(@as(u256, 1), try db.get_storage(authority.bytes, 0));
    try testing.expectEqual(@as(u256, 1), try db.get_storage(authority.bytes, 1));

    // SELFDESTRUCT swept authority's balance + tx_value into SEQUENCER_FEE_VAULT,
    // and deferred fee finalization credited priority fee on top of it.
    try testing.expectEqual(@as(u256, 0), try db.get_balance(authority.bytes));
    const seq_bal = try db.get_balance(constants.SEQUENCER_FEE_VAULT_ADDRESS.bytes);
    const base_bal = try db.get_balance(constants.BASE_FEE_VAULT_ADDRESS.bytes);
    const l1_bal = try db.get_balance(constants.L1_FEE_VAULT_ADDRESS.bytes);
    const op_bal = try db.get_balance(constants.OPERATOR_FEE_VAULT_ADDRESS.bytes);
    try testing.expectEqual(auth_init + tx_value + @as(u256, result.gas_used) * priority_fee, seq_bal);
    try testing.expectEqual(@as(u256, result.gas_used) * base_fee, base_bal);
    try testing.expect(l1_bal > 0);
    try testing.expectEqual(@as(u256, result.gas_used) * 3 * 100 + 200, op_bal);

    // Exact total ETH conservation across all accounts + 4 vaults.
    const total_after = (try db.get_balance(sponsor.bytes)) +
        (try db.get_balance(authority.bytes)) +
        (try db.get_balance(delegate.bytes)) +
        seq_bal + base_bal + l1_bal + op_bal;
    try testing.expectEqual(total_before, total_after);
    try testing.expectEqual(@as(usize, 0), db.snapshot_depth());
}

test "Base Denim: ActivationRegistry activates features, rejects non-admin, value, and DELEGATECALL" {
    const ts = hardforks.MAINNET.denim.?;
    const admin = layer2.base.predeploys.MAINNET_BERYL_ACTIVATION_ADMIN;
    const other = Address.fromU256(0xA11CE);
    const act = layer2.base.native.activation;
    const act_addr = Address{ .bytes = act.ADDRESS };
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try db.set_balance(admin.bytes, ETHER);
    try db.set_balance(other.bytes, ETHER);
    var host = Host.init(testing.allocator, &db, .{
        .chain_id = 8453,
        .number = 55_000_000,
        .timestamp = ts,
        .gas_limit = 30_000_000,
        .coinbase = constants.SEQUENCER_FEE_VAULT_ADDRESS,
        .base_fee = 0,
    });
    defer host.deinit();

    // activate(FEATURE_POLICY_REGISTRY)
    var activate_cd: [36]u8 = undefined;
    activate_cd[0..4].* = act.SELECTOR_ACTIVATE;
    std.mem.writeInt(u256, activate_cd[4..36], act.FEATURE_POLICY_REGISTRY, .big);

    // Non-admin reverts.
    const bad = try executor.executeBaseFromState(&host, &db, 55_000_000, 8453, ts, .{
        .sender = other,
        .envelope = &.{ 0x01, 0x40 },
        .gas_limit = 200_000,
        .base_fee = 0,
        .to = act_addr,
        .input = &activate_cd,
    }, constants.SEQUENCER_FEE_VAULT_ADDRESS);
    try testing.expectEqual(deposits.Outcome.revert, bad.outcome);

    // Admin with non-zero ETH value reverts on Cobalt/Denim (NonPayable).
    const payable = try executor.executeBaseFromState(&host, &db, 55_000_000, 8453, ts, .{
        .sender = admin,
        .envelope = &.{ 0x01, 0x41 },
        .gas_limit = 200_000,
        .base_fee = 0,
        .value = 1,
        .to = act_addr,
        .input = &activate_cd,
    }, constants.SEQUENCER_FEE_VAULT_ADDRESS);
    try testing.expectEqual(deposits.Outcome.revert, payable.outcome);

    // Admin with 0 value succeeds, installs 0xef marker, and activates the feature.
    const ok = try executor.executeBaseFromState(&host, &db, 55_000_000, 8453, ts, .{
        .sender = admin,
        .envelope = &.{ 0x01, 0x42 },
        .gas_limit = 200_000,
        .base_fee = 0,
        .nonce = 1,
        .to = act_addr,
        .input = &activate_cd,
    }, constants.SEQUENCER_FEE_VAULT_ADDRESS);
    try testing.expectEqual(deposits.Outcome.success, ok.outcome);
    const feat_slot = act.featureSlot(layer2.base.native.context.u256Word(act.FEATURE_POLICY_REGISTRY));
    try testing.expectEqual(@as(u256, 1), try db.get_storage(act.ADDRESS, feat_slot));

    // Contract doing DELEGATECALL into ActivationRegistry must observe revert (success=0) and DelegateCallNotAllowed().
    // PUSH1 4 PUSH1 0 PUSH1 0 PUSH1 0 PUSH20 <act> GAS DELEGATECALL PUSH1 0 SSTORE
    // PUSH1 4 PUSH1 0 PUSH1 0 RETURNDATACOPY PUSH1 0 MLOAD PUSH1 1 SSTORE STOP
    var dcall_code: [54]u8 = undefined;
    var p: usize = 0;
    const prefix = [_]u8{ 0x60, 0x04, 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x73 };
    @memcpy(dcall_code[p..][0..prefix.len], &prefix);
    p += prefix.len;
    @memcpy(dcall_code[p..][0..20], &act.ADDRESS);
    p += 20;
    const suffix = [_]u8{
        0x5a, 0xf4, 0x60, 0x00, 0x55,
        0x60, 0x04, 0x60, 0x00, 0x60,
        0x00, 0x3e, 0x60, 0x00, 0x51,
        0x60, 0x01, 0x55, 0x00,
    };
    @memcpy(dcall_code[p..][0..suffix.len], &suffix);
    p += suffix.len;
    const caller_contract = Address.fromU256(0xDCA11);
    try db.set_account(
        caller_contract.bytes,
        .{
            .balance = 0,
            .code_hash = try db.set_code(dcall_code[0..p]),
            .storage_root = @as([32]u8, @splat(0)),
            .nonce = 1,
        },
    );
    const dcall_res = try executor.executeBaseFromState(&host, &db, 55_000_000, 8453, ts, .{
        .sender = other,
        .envelope = &.{ 0x01, 0x43 },
        .gas_limit = 200_000,
        .base_fee = 0,
        .nonce = 1,
        .to = caller_contract,
    }, constants.SEQUENCER_FEE_VAULT_ADDRESS);
    try testing.expectEqual(deposits.Outcome.success, dcall_res.outcome);
    try testing.expectEqual(@as(u256, 0), try db.get_storage(caller_contract.bytes, 0));
    const expected_err = @as(u256, std.mem.readInt(
        u32,
        &layer2.base.native.context.SELECTOR_DELEGATE_CALL_NOT_ALLOWED,
        .big,
    )) << (28 * 8);
    try testing.expectEqual(expected_err, try db.get_storage(caller_contract.bytes, 1));
}

test "Base Denim: PolicyRegistry V3, TxContext, NonceManager, and BaseTime predeploy work end-to-end" {
    const ts = hardforks.MAINNET.denim.?;
    const admin = layer2.base.predeploys.MAINNET_BERYL_ACTIVATION_ADMIN;
    const user = Address.fromU256(0xA11CE);
    const act = layer2.base.native.activation;
    const pol = layer2.base.native.policy;
    const txc = layer2.base.native.tx_context;

    var db = Database.init(testing.allocator);
    defer db.deinit();
    try db.set_balance(admin.bytes, ETHER);
    try db.set_balance(user.bytes, ETHER);
    // Seed BaseTime proxy so ensureBaseTimePredeploy can install and link it.
    const bt_proxy = layer2.base.predeploys.BASE_TIME.bytes;
    try db.set_account(
        bt_proxy,
        .{ .balance = 0, .code_hash = try db.set_code(&.{0x00}), .storage_root = @as([32]u8, @splat(0)), .nonce = 1 },
    );
    try db.set_storage(
        bt_proxy,
        layer2.base.transitions.BASE_TIME_ADMIN_SLOT,
        std.mem.readInt(u160, &layer2.base.predeploys.PROXY_ADMIN.bytes, .big),
    );
    // Seed a 2D nonce for (user, key=7) -> 42 in NonceManager storage.
    try db.set_storage(txc.NONCE_MANAGER_ADDRESS, txc.nonceSlot(user.bytes, 7), 42);

    var host = Host.init(testing.allocator, &db, .{
        .chain_id = 8453,
        .number = 55_000_001,
        .timestamp = ts,
        .gas_limit = 30_000_000,
        .coinbase = constants.SEQUENCER_FEE_VAULT_ADDRESS,
        .base_fee = 0,
    });
    defer host.deinit();

    // Denim pre-block BaseTime install is idempotent.
    try host.ensureBaseTimePredeploy();
    try host.ensureBaseTimePredeploy();
    const impl_addr = layer2.base.predeploys.BASE_TIME_IMPLEMENTATION.bytes;
    try testing.expectEqual(
        @as(u256, std.mem.readInt(u160, &impl_addr, .big)),
        try db.get_storage(bt_proxy, layer2.base.transitions.BASE_TIME_IMPLEMENTATION_SLOT),
    );

    // Activate PolicyRegistry, then create an allowlist policy (id = (1 << 56) | 2).
    var activate_cd: [36]u8 = undefined;
    activate_cd[0..4].* = act.SELECTOR_ACTIVATE;
    std.mem.writeInt(u256, activate_cd[4..36], act.FEATURE_POLICY_REGISTRY, .big);
    try testing.expectEqual(deposits.Outcome.success, (try executor.executeBaseFromState(&host, &db, 55_000_001, 8453, ts, .{
        .sender = admin,
        .envelope = &.{ 0x01, 0x50 },
        .gas_limit = 300_000,
        .base_fee = 0,
        .to = Address{ .bytes = act.ADDRESS },
        .input = &activate_cd,
    }, constants.SEQUENCER_FEE_VAULT_ADDRESS)).outcome);

    var create_pol_cd: [4 + 64]u8 = @splat(0);
    create_pol_cd[0..4].* = pol.FUNCTIONS[0].selector; // createPolicy(address,uint8)
    create_pol_cd[4 + 12 .. 4 + 32].* = user.bytes;
    create_pol_cd[4 + 63] = pol.TYPE_ALLOWLIST;
    try testing.expectEqual(deposits.Outcome.success, (try executor.executeBaseFromState(&host, &db, 55_000_001, 8453, ts, .{
        .sender = user,
        .envelope = &.{ 0x01, 0x51 },
        .gas_limit = 300_000,
        .base_fee = 0,
        .to = Address{ .bytes = pol.ADDRESS },
        .input = &create_pol_cd,
    }, constants.SEQUENCER_FEE_VAULT_ADDRESS)).outcome);

    // Verify NonceManager.getNonce(user, 7) returns 42 and TxContext.getTransactionSender() returns user via
    // a probe contract.
    // Probe contract: calls target = calldata[0..20] with calldata[20..], stores 32-byte returndata in slot 0.
    // CALLDATASIZE PUSH1 20 SWAP1 SUB DUP1 PUSH1 20 PUSH1 0 CALLDATACOPY
    // PUSH1 32 PUSH1 0 DUP3 PUSH1 0 PUSH1 0 CALLDATALOAD PUSH1 96 SHR GAS STATICCALL
    // POP PUSH1 0 MLOAD PUSH1 0 SSTORE STOP
    const probe_code = [_]u8{
        0x36, 0x60, 0x14, 0x90, 0x03, 0x80, 0x60, 0x14, 0x60, 0x00, 0x37,
        0x60, 0x20, 0x60, 0x00, 0x82, 0x60, 0x00, 0x60, 0x00, 0x35, 0x60,
        0x60, 0x1c, 0x5a, 0xfa, 0x50, 0x60, 0x00, 0x51, 0x60, 0x00, 0x55,
        0x00,
    };
    const probe = Address.fromU256(0x9808E);
    try db.set_account(
        probe.bytes,
        .{
            .balance = 0,
            .code_hash = try db.set_code(&probe_code),
            .storage_root = @as([32]u8, @splat(0)),
            .nonce = 1,
        },
    );

    // 1. TxContext.getTransactionSender() -> user
    var txc_call: [24]u8 = undefined;
    txc_call[0..20].* = txc.TX_CONTEXT_ADDRESS;
    txc_call[20..24].* = txc.SELECTOR_GET_TRANSACTION_SENDER;
    try testing.expectEqual(deposits.Outcome.success, (try executor.executeBaseFromState(&host, &db, 55_000_001, 8453, ts, .{
        .sender = user,
        .envelope = &.{ 0x01, 0x52 },
        .gas_limit = 200_000,
        .base_fee = 0,
        .nonce = 1,
        .to = probe,
        .input = &txc_call,
    }, constants.SEQUENCER_FEE_VAULT_ADDRESS)).outcome);
    try testing.expectEqual(@as(u256, std.mem.readInt(u160, &user.bytes, .big)), try db.get_storage(probe.bytes, 0));

    // 2. NonceManager.getNonce(user, 7) -> 42
    var nm_call: [20 + 68]u8 = @splat(0);
    nm_call[0..20].* = txc.NONCE_MANAGER_ADDRESS;
    nm_call[20..24].* = txc.SELECTOR_GET_NONCE;
    nm_call[24 + 12 .. 24 + 32].* = user.bytes;
    nm_call[24 + 63] = 7;
    try testing.expectEqual(deposits.Outcome.success, (try executor.executeBaseFromState(&host, &db, 55_000_001, 8453, ts, .{
        .sender = user,
        .envelope = &.{ 0x01, 0x53 },
        .gas_limit = 200_000,
        .base_fee = 0,
        .nonce = 2,
        .to = probe,
        .input = &nm_call,
    }, constants.SEQUENCER_FEE_VAULT_ADDRESS)).outcome);
    try testing.expectEqual(@as(u256, 42), try db.get_storage(probe.bytes, 0));
}

test "Base Denim: B20Factory creates Asset token, mints, transfers, and rejects V3 self-receiver" {
    const ts = hardforks.MAINNET.denim.?;
    const admin = layer2.base.predeploys.MAINNET_BERYL_ACTIVATION_ADMIN;
    const creator = Address.fromU256(0xA11CE);
    const bob = Address.fromU256(0xB0B);
    const act = layer2.base.native.activation;
    const factory = layer2.base.native.b20_factory;
    const token_mod = layer2.base.native.b20_token;
    const b20 = layer2.base.native.b20_core;

    var db = Database.init(testing.allocator);
    defer db.deinit();
    try db.set_balance(admin.bytes, ETHER);
    try db.set_balance(creator.bytes, ETHER);
    var host = Host.init(testing.allocator, &db, .{
        .chain_id = 8453,
        .number = 55_000_002,
        .timestamp = ts,
        .gas_limit = 30_000_000,
        .coinbase = constants.SEQUENCER_FEE_VAULT_ADDRESS,
        .base_fee = 0,
    });
    defer host.deinit();

    // Activate FEATURE_B20_ASSET.
    var activate_cd: [36]u8 = undefined;
    activate_cd[0..4].* = act.SELECTOR_ACTIVATE;
    std.mem.writeInt(u256, activate_cd[4..36], act.FEATURE_B20_ASSET, .big);
    try testing.expectEqual(deposits.Outcome.success, (try executor.executeBaseFromState(&host, &db, 55_000_002, 8453, ts, .{
        .sender = admin,
        .envelope = &.{ 0x01, 0x60 },
        .gas_limit = 300_000,
        .base_fee = 0,
        .to = Address{ .bytes = act.ADDRESS },
        .input = &activate_cd,
    }, constants.SEQUENCER_FEE_VAULT_ADDRESS)).outcome);

    // Build createB20(variant=0 (asset), salt=0x01..,
    // params=abi.encode(B20AssetCreateParams{1,"BaseUSD","BUSD",creator,6}), initCalls=[])
    const salt: [32]u8 = @splat(0x01);
    const token_addr = Address{ .bytes = factory.tokenAddress(.asset, creator.bytes, &salt) };
    // Inner params: offset(0x20), version(1), name_off(0xa0), sym_off(0xe0), admin(creator), decimals(6),
    // name("BaseUSD"), sym("BUSD")
    var params_bytes: [10 * 32]u8 = @splat(0);
    params_bytes[31] = 0x20;
    params_bytes[32 + 31] = 1; // version
    params_bytes[64 + 31] = 0xa0; // name offset in tuple
    params_bytes[96 + 31] = 0xe0; // symbol offset in tuple
    params_bytes[128 + 12 .. 128 + 32].* = creator.bytes;
    params_bytes[160 + 31] = 6; // decimals
    params_bytes[192 + 31] = 7; // "BaseUSD".len
    params_bytes[224 .. 224 + 7].* = "BaseUSD".*;
    params_bytes[256 + 31] = 4; // "BUSD".len
    params_bytes[288 .. 288 + 4].* = "BUSD".*;

    var create_cd: [4 + 4 * 32 + 32 + params_bytes.len + 32]u8 = @splat(0);
    create_cd[0..4].* = factory.selectorOf(.create_b20);
    // arg 0: variant = 0 (asset)
    // arg 1: salt
    create_cd[4 + 32 .. 4 + 64].* = salt;
    // arg 2: params offset = 0x80
    create_cd[4 + 64 + 31] = 0x80;
    // arg 3: initCalls offset = 0x80 + 32 + params_bytes.len = 480 (0x1e0)
    std.mem.writeInt(u64, create_cd[4 + 96 + 24 .. 4 + 128], 0x80 + 32 + params_bytes.len, .big);
    // params length + bytes
    std.mem.writeInt(u64, create_cd[4 + 128 + 24 .. 4 + 160], params_bytes.len, .big);
    @memcpy(create_cd[4 + 160 .. 4 + 160 + params_bytes.len], &params_bytes);
    // initCalls length = 0 (already zeroed)

    try testing.expectEqual(deposits.Outcome.success, (try executor.executeBaseFromState(&host, &db, 55_000_002, 8453, ts, .{
        .sender = creator,
        .envelope = &.{ 0x01, 0x61 },
        .gas_limit = 500_000,
        .base_fee = 0,
        .to = Address{ .bytes = factory.ADDRESS },
        .input = &create_cd,
    }, constants.SEQUENCER_FEE_VAULT_ADDRESS)).outcome);

    // Grant MINT_ROLE to creator, then mint 1000 to creator.
    var grant_cd: [4 + 64]u8 = @splat(0);
    grant_cd[0..4].* = token_mod.selectorOf(.grant_role);
    std.mem.writeInt(u256, grant_cd[4..36], b20.ROLE_MINT, .big);
    grant_cd[36 + 12 .. 36 + 32].* = creator.bytes;
    try testing.expectEqual(deposits.Outcome.success, (try executor.executeBaseFromState(&host, &db, 55_000_002, 8453, ts, .{
        .sender = creator,
        .envelope = &.{ 0x01, 0x62 },
        .gas_limit = 200_000,
        .base_fee = 0,
        .nonce = 1,
        .to = token_addr,
        .input = &grant_cd,
    }, constants.SEQUENCER_FEE_VAULT_ADDRESS)).outcome);

    var mint_cd: [4 + 64]u8 = @splat(0);
    mint_cd[0..4].* = token_mod.selectorOf(.mint);
    mint_cd[4 + 12 .. 4 + 32].* = creator.bytes;
    std.mem.writeInt(u256, mint_cd[36..68], 1_000, .big);
    try testing.expectEqual(deposits.Outcome.success, (try executor.executeBaseFromState(&host, &db, 55_000_002, 8453, ts, .{
        .sender = creator,
        .envelope = &.{ 0x01, 0x63 },
        .gas_limit = 200_000,
        .base_fee = 0,
        .nonce = 2,
        .to = token_addr,
        .input = &mint_cd,
    }, constants.SEQUENCER_FEE_VAULT_ADDRESS)).outcome);

    // Transfer 250 to bob -> succeeds.
    var xfer_cd: [4 + 64]u8 = @splat(0);
    xfer_cd[0..4].* = token_mod.selectorOf(.transfer);
    xfer_cd[4 + 12 .. 4 + 32].* = bob.bytes;
    std.mem.writeInt(u256, xfer_cd[36..68], 250, .big);
    try testing.expectEqual(deposits.Outcome.success, (try executor.executeBaseFromState(&host, &db, 55_000_002, 8453, ts, .{
        .sender = creator,
        .envelope = &.{ 0x01, 0x64 },
        .gas_limit = 200_000,
        .base_fee = 0,
        .nonce = 3,
        .to = token_addr,
        .input = &xfer_cd,
    }, constants.SEQUENCER_FEE_VAULT_ADDRESS)).outcome);
    try testing.expectEqual(@as(u256, 750), try db.get_storage(token_addr.bytes, b20.balanceSlot(creator.bytes)));
    try testing.expectEqual(@as(u256, 250), try db.get_storage(token_addr.bytes, b20.balanceSlot(bob.bytes)));

    // Denim V3: transferring to the token's own address reverts with InvalidReceiver.
    xfer_cd[4 + 12 .. 4 + 32].* = token_addr.bytes;
    const self_xfer = try executor.executeBaseFromState(&host, &db, 55_000_002, 8453, ts, .{
        .sender = creator,
        .envelope = &.{ 0x01, 0x65 },
        .gas_limit = 200_000,
        .base_fee = 0,
        .nonce = 4,
        .to = token_addr,
        .input = &xfer_cd,
    }, constants.SEQUENCER_FEE_VAULT_ADDRESS);
    try testing.expectEqual(deposits.Outcome.revert, self_xfer.outcome);
    try testing.expectEqual(@as(u256, 750), try db.get_storage(token_addr.bytes, b20.balanceSlot(creator.bytes)));
}

/// Arbitrum host over the same EVM (`Host`, `Transaction`, `Result`); see arbitrum/host.zig.
pub const arbitrum_host = @import("arbitrum/host.zig");
/// Real-EVM frame bridge of the Arbitrum host (`evmConfig`, `Bridge`), for hosts that own their `Evm`.
pub const arbitrum_host_frame = @import("arbitrum/host_frame.zig");

comptime {
    _ = arbitrum_host;
}
