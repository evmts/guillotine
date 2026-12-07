//! Real-EVM execution host for Tempo.
//!
//! Owned by the `chains` package module (`src/chains_package.zig`). Wraps
//! `host_common.ChainHost` with the Tempo rules `ChainSpec` cannot state:
//! - gas is paid in a TIP-20 stablecoin through the fee manager, never in native balance;
//! - TIP-20, fee manager and nonce manager run as stateful native precompiles;
//! - type `0x76` transactions batch calls atomically, use 2D nonces and may be sponsored.
//! End-to-end tests are in `host_test.zig`.

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const host_common = @import("../host_common.zig");

const tempo = evm.chains.tempo;
const storage = tempo.storage;
pub const TempoChain = tempo.TempoChain;
pub const TempoSpecId = tempo.TempoSpecId;
pub const TempoTx = tempo.tx.TempoTx;
pub const Call = tempo.tx.Call;
pub const EvmProfile = host_common.EvmProfile;
pub const Block = host_common.Block;
pub const Transaction = host_common.Transaction;
pub const ExecutionReceipt = host_common.ExecutionReceipt;
pub const Address = primitives.Address;
pub const Database = evm.Database;
pub const Account = evm.Account;

const support = @import("host_support.zig");
pub const TempoReceipt = support.TempoReceipt;
const Request = support.Request;
const rollback = support.rollback;

/// Comptime-specialized Tempo execution host over Guillotine's real `Evm`.
pub fn TempoHost(
    comptime chain: TempoChain,
    comptime tempo_spec: TempoSpecId,
    comptime profile: EvmProfile,
) type {
    if (!tempo_spec.isExecutable()) {
        @compileError("TempoHost executes T0 only: T1 reprices SSTORE, CREATE and code deposit " ++
            "(TIP-1000), which EvmConfig cannot express");
    }
    const spec = comptime tempo.chainSpec(chain, tempo_spec);
    const BaseHost = host_common.ChainHost(spec, profile);
    const Vm = support.VmState(BaseHost.Evm);

    return struct {
        const Self = @This();
        pub const Chain = chain;
        pub const TempoSpec = tempo_spec;
        pub const Profile = profile;
        pub const Spec = spec;
        pub const Inner = BaseHost;

        inner: BaseHost,

        pub fn init(allocator: std.mem.Allocator, database: *Database, block: Block) !Self {
            var inner = try BaseHost.init(allocator, database, block);
            inner.setStatefulPrecompileDispatcher(.{ .execute = dispatchPrecompile });
            return .{ .inner = inner };
        }

        pub fn deinit(self: *Self) void {
            self.inner.deinit();
        }

        pub fn setBlock(self: *Self, block: Block) void {
            self.inner.setBlock(block);
        }

        /// Unmetered protocol context over the current transaction's state.
        fn protocolCtx(self: *Self) storage.Ctx {
            return .{
                .state = Vm.state(&self.inner.vm),
                .spec = tempo_spec,
                .metered = false,
                .beneficiary = self.inner.block.coinbase,
                .timestamp = self.inner.block.timestamp,
            };
        }

        /// `TempoPrecompiles::execute`: run a Tempo native precompile inside an EVM call.
        fn dispatchPrecompile(
            _: ?*anyopaque,
            call: evm.StatefulPrecompileCall,
        ) anyerror!?evm.StatefulPrecompileOutput {
            if (!tempo.system_contracts.isTempoPrecompile(call.address, tempo_spec)) return null;
            const vm: *BaseHost.Evm = @ptrCast(@alignCast(call.host.context));
            var ctx = storage.Ctx{
                .state = Vm.state(vm),
                .spec = tempo_spec,
                .is_static = call.is_static,
                .gas_left = call.gas_limit,
                .beneficiary = vm.context.coinbase,
                .timestamp = call.timestamp,
            };
            const kind: tempo.precompiles.CallKind = switch (call.kind) {
                .call => .call,
                .staticcall => .staticcall,
                .delegatecall => .delegatecall,
                .callcode => .callcode,
            };
            const handled = tempo.precompiles.dispatch(&ctx, kind, call.address, call.caller, call.input) catch |err| {
                switch (err) {
                    error.Revert => return .{
                        .status = .revert,
                        .gas_used = call.gas_limit - ctx.gas_left,
                        .output = try call.allocator.dupe(u8, ctx.revertData()),
                    },
                    error.OutOfGas, error.Halt => return .{ .status = .halt, .gas_used = call.gas_limit },
                    else => {
                        // Upstream defines behavior this host does not model: fail the
                        // transaction as a host failure instead of a guessed EVM outcome.
                        if (err == error.Unmodeled and vm.host_failure == null) vm.host_failure = err;
                        return err;
                    },
                }
            };
            if (!handled) return null;
            return .{
                .status = .success,
                .gas_used = call.gas_limit - ctx.gas_left,
                .output = try call.allocator.dupe(u8, ctx.output()),
            };
        }

        /// Execute a legacy, EIP-2930 or EIP-1559 transaction. The sender pays the fee
        /// in its fee token; `tx.value` must be zero.
        pub fn execute(self: *Self, tx: Transaction) !TempoReceipt {
            if (tx.kind == .eip4844) return error.TxTypeNotSupported;
            if (tx.kind == .eip7702 or tx.authorization_list.len != 0) return error.AuthorizationListNotModeled;
            if (tx.value != 0) return error.ValueTransferNotAllowed;
            if (tx.fee == .legacy and tx.kind == .eip1559) return error.FeeTypeMismatch;
            if (tx.fee == .dynamic and tx.kind != .eip1559) return error.FeeTypeMismatch;
            if (tx.kind == .legacy and tx.access_list.len != 0) return error.AccessListUnsupported;
            const calls = [_]Call{.{ .to = tx.to, .input = tx.input }};
            var intrinsic = tempo.tx.intrinsicGas(.{
                .chain_id = self.inner.block.chain_id,
                .max_fee_per_gas = 0,
                .gas_limit = tx.gas_limit,
                .calls = &calls,
                .signature = .{ .secp256k1 = .{ .r = 0, .s = 0, .y_parity = 0 } },
            }, tempo_spec, false);
            intrinsic.gas +|= std.math.cast(u64, host_common.tx_types.listIntrinsicGas(tx)) orelse
                return error.IntrinsicGasTooLow;
            const priority: u256 = switch (tx.fee) {
                .legacy => |price| price,
                .dynamic => |d| d.max_priority_fee_per_gas,
            };
            if (priority > tx.fee.cap()) return error.PriorityFeeGreaterThanMaxFee;
            return self.run(.{
                .sender = tx.sender,
                .fee_payer = tx.sender,
                .calls = &calls,
                .gas_limit = tx.gas_limit,
                .max_fee = tx.fee.cap(),
                .priority_fee = priority,
                .nonce_key = 0,
                .nonce = tx.nonce,
                .fee_token = null,
                .intrinsic = intrinsic,
                .is_tempo_tx = false,
                .payment = tempo.tx.isPaymentTarget(tx.to),
            }, tx.access_list);
        }

        /// Verify the signatures of a type `0x76` transaction and execute it.
        pub fn executeTempo(self: *Self, tx: TempoTx) !TempoReceipt {
            const signers = try tempo.tx.recoverSigners(tx);
            return self.executeTempoRecovered(tx, signers.sender, signers.fee_payer);
        }

        /// Execute a type `0x76` transaction whose signers a transaction pool already
        /// recovered. `fee_payer` equals `sender` without a sponsor.
        pub fn executeTempoRecovered(self: *Self, tx: TempoTx, sender: Address, fee_payer: Address) !TempoReceipt {
            try tempo.tx.validate(tx, self.inner.block.chain_id, self.inner.block.timestamp);
            const sender_acc = (try self.inner.database.get_account(sender.bytes)) orelse Account.zero();
            return self.run(.{
                .sender = sender,
                .fee_payer = fee_payer,
                .calls = tx.calls,
                .gas_limit = tx.gas_limit,
                .max_fee = tx.max_fee_per_gas,
                .priority_fee = tx.max_priority_fee_per_gas,
                .nonce_key = tx.nonce_key,
                .nonce = tx.nonce,
                .fee_token = tx.fee_token,
                .intrinsic = tempo.tx.intrinsicGas(tx, tempo_spec, sender_acc.nonce == 0),
                .is_tempo_tx = true,
                .payment = tempo.tx.isPayment(tx),
            }, tx.access_list);
        }

        fn effectivePrice(self: *const Self, req: Request) !u256 {
            const base_fee = self.inner.block.base_fee;
            if (req.max_fee < base_fee) return error.GasPriceBelowBaseFee;
            return @min(req.max_fee, base_fee +| req.priority_fee);
        }

        /// Gas-limit, intrinsic-gas, initcode-size, sender-code and protocol-nonce checks.
        fn validateRequest(self: *const Self, req: Request) !Account {
            try spec.validateTxGasLimit(req.gas_limit);
            if (req.gas_limit > self.inner.block.gas_limit) return error.GasLimitExceedsBlockLimit;
            if (req.gas_limit < req.intrinsic.gas or req.gas_limit < req.intrinsic.floor) {
                return error.IntrinsicGasTooLow;
            }
            for (req.calls) |call| {
                if (call.to == null and call.input.len > spec.max_initcode_size) {
                    return error.CreateInitCodeSizeLimit;
                }
                if (call.to) |to| {
                    if (to.equals(tempo.system_contracts.STABLECOIN_DEX)) return error.Unmodeled;
                }
            }
            const db = self.inner.database;
            const acc = (try db.get_account(req.sender.bytes)) orelse Account.zero();
            if (support.hasNonEmptyCode(acc)) {
                const code = try db.get_code(acc.code_hash);
                _ = evm.AuthorizationProcessor.parseDelegationDesignator(code) catch return error.SenderHasCode;
            }
            if (req.nonce == std.math.maxInt(u64)) return error.NonceOverflow;
            if (req.nonce_key == 0 and acc.nonce != req.nonce) return error.NonceMismatch;
            return acc;
        }

        /// Warm the sender, every call target, the coinbase, precompiles and the access list.
        fn warmAccess(self: *Self, req: Request, access_list: anytype) !void {
            try self.inner.warmTransactionAccess(.{
                .sender = req.sender,
                .to = req.calls[0].to,
                .gas_limit = req.gas_limit,
            });
            const vm = &self.inner.vm;
            for (req.calls) |call| {
                const to = call.to orelse continue;
                try vm.access_list.pre_warm_addresses(&[_]Address{to});
                try vm.warmDelegatedTarget(to);
            }
            for (access_list) |entry| {
                try vm.access_list.pre_warm_addresses(&[_]Address{entry.address});
                for (entry.storage_keys) |slot| _ = try vm.access_list.access_storage_slot(entry.address, slot);
            }
        }

        /// Consume the nonce: the account nonce for key 0, the nonce manager otherwise.
        fn applyNonce(self: *Self, req: Request, sender_acc: Account) !void {
            if (req.nonce_key == 0) {
                var acc = sender_acc;
                acc.nonce += 1;
                try self.inner.database.set_account(req.sender.bytes, acc);
                if (req.calls[0].to == null) self.inner.vm.tx_sender_nonce_incremented = true;
                return;
            }
            var ctx = self.protocolCtx();
            const current = tempo.nonce.getNonce(&ctx, req.sender, req.nonce_key) catch |err| {
                return if (err == error.Revert) error.NonceMismatch else err;
            };
            if (current != req.nonce) return error.NonceMismatch;
            _ = tempo.nonce.incrementNonce(&ctx, req.sender, req.nonce_key) catch |err| {
                return if (err == error.Revert) error.NonceOverflow else err;
            };
        }

        /// `resolve_fee_token` at T0, then the TIP-20, USD and balance checks.
        fn resolveFeeToken(self: *Self, req: Request) !Address {
            var ctx = self.protocolCtx();
            const token = blk: {
                if (req.fee_token) |explicit| break :blk explicit;
                const first = req.calls[0];
                const sets_token = !req.is_tempo_tx and first.to != null and
                    first.to.?.equals(tempo.system_contracts.TIP_FEE_MANAGER) and first.input.len >= 36 and
                    std.mem.eql(u8, first.input[0..4], &tempo.abi.fee_manager.set_user_token);
                if (sets_token) break :blk storage.wordAddress(std.mem.readInt(u256, first.input[4..36], .big));
                const stored = try tempo.fee_manager.userToken(&ctx, req.fee_payer);
                if (!stored.equals(primitives.ZERO_ADDRESS)) break :blk stored;
                if (req.fee_payer.equals(req.sender)) {
                    if (support.inferredFeeToken(req.calls)) |inferred| {
                        const usd = try storage.stringEquals(&ctx, inferred, tempo.tip20.slots.CURRENCY, "USD");
                        if (usd) break :blk inferred;
                    }
                }
                break :blk tempo.system_contracts.DEFAULT_FEE_TOKEN;
            };
            if (!tempo.system_contracts.isTip20(token)) return error.FeeTokenNotTip20;
            if (req.max_fee != 0) {
                const usd = try storage.stringEquals(&ctx, token, tempo.tip20.slots.CURRENCY, "USD");
                if (!usd) return error.FeeTokenNotUsd;
            }
            const balance = try tempo.tip20.balanceOf(&ctx, token, req.fee_payer);
            if (balance < tempo.fees.feeAmount(req.gas_limit, req.max_fee)) return error.InsufficientFeeTokenBalance;
            return token;
        }

        const BatchResult = struct {
            success: bool,
            gas_left: u64,
            created_address: ?Address,
            output: []u8,
        };

        /// `execute_batch`: run the calls in order, each with all remaining gas. Any
        /// failure rolls back every call; the result is the failing (or last) call's.
        fn executeBatch(self: *Self, req: Request, execution_gas: u64) !BatchResult {
            const db = self.inner.database;
            const vm = &self.inner.vm;
            const snap = try db.create_snapshot();
            var settled = false;
            errdefer if (!settled) rollback(db, snap);
            const logs_len = vm.logs.items.len;
            const touched_len = vm.consensus_touched.items.len;
            const sd_mark = vm.self_destruct.checkpoint();
            var out = BatchResult{
                .success = true,
                .gas_left = execution_gas,
                .created_address = null,
                .output = &.{},
            };
            for (req.calls, 0..) |call, idx| {
                const params: evm.CallParams = if (call.to) |to| .{ .call = .{
                    .caller = req.sender,
                    .to = to,
                    .value = 0,
                    .input = call.input,
                    .gas = out.gas_left,
                } } else .{ .create = .{
                    .caller = req.sender,
                    .value = 0,
                    .init_code = call.input,
                    .gas = out.gas_left,
                } };
                var res = try self.inner.runFrameChecked(params, out.gas_left);
                defer if (res.trace) |*t| t.deinit();
                out.gas_left = res.gas_left;
                out.success = res.success;
                if (res.created_address) |created| out.created_address = created;
                const last = !res.success or idx + 1 == req.calls.len;
                if (last and res.output.len > 0) out.output = try self.inner.allocator.dupe(u8, res.output);
                if (!res.success) break;
            }
            errdefer if (out.output.len > 0) self.inner.allocator.free(out.output);
            settled = true;
            if (out.success) {
                try db.commit_snapshot(snap);
            } else {
                try db.revert_to_snapshot(snap);
                vm.logs.shrinkRetainingCapacity(logs_len);
                vm.consensus_touched.shrinkRetainingCapacity(touched_len);
                vm.self_destruct.revert(sd_mark);
                out.created_address = null;
            }
            return out;
        }

        /// Delete self-destructed accounts and prune touched empty ones.
        fn prune(self: *Self, succeeded: bool) !void {
            const db = self.inner.database;
            if (succeeded) {
                var iter = self.inner.vm.self_destruct.iterator();
                while (iter.next()) |entry| try db.delete_account(entry.key_ptr.bytes);
            }
            for (self.inner.vm.consensus_touched.items) |addr| {
                if (try db.get_account(addr.bytes)) |acc| {
                    if (acc.is_empty()) try db.delete_account(addr.bytes);
                }
            }
        }

        /// The transaction pipeline: validate, charge the maximum fee, run the batch,
        /// refund, credit the validator. Fee-collection failures make the transaction
        /// invalid and leave no state change.
        fn run(self: *Self, req: Request, access_list: anytype) !TempoReceipt {
            const price = try self.effectivePrice(req);
            const sender_acc = try self.validateRequest(req);
            const db = self.inner.database;
            const vm = &self.inner.vm;
            const tx_snap = try db.create_snapshot();
            var committed = false;
            errdefer if (!committed) rollback(db, tx_snap);
            defer db.clear_transient_storage();

            vm.resetForTx();
            vm.origin = req.sender;
            vm.gas_price = price;
            vm.context.gas_limit = req.gas_limit;
            try self.warmAccess(req, access_list);
            try self.applyNonce(req, sender_acc);

            const fee_token = try self.resolveFeeToken(req);
            const collected = tempo.fees.feeAmount(req.gas_limit, price);
            const beneficiary = self.inner.block.coinbase;
            var ctx = self.protocolCtx();
            if (collected != 0) {
                tempo.fee_manager.collectFeePreTx(&ctx, req.fee_payer, fee_token, collected, beneficiary) catch |err| {
                    return if (err == error.Revert) error.FeeCollectionFailed else err;
                };
            }

            const batch = try self.executeBatch(req, req.gas_limit - req.intrinsic.gas);
            errdefer if (batch.output.len > 0) self.inner.allocator.free(batch.output);
            const raw_used = req.gas_limit - batch.gas_left;
            const refund: u64 = if (batch.success) vm.gas_refund_counter else 0;
            const capped = BaseHost.Config.eips.eip_3529_gas_refund_cap(raw_used, refund);
            const gas_used = @max(raw_used - capped, req.intrinsic.floor);

            const spent = tempo.fees.feeAmount(gas_used, price);
            var credit: u256 = 0;
            if (collected != 0) {
                credit = tempo.fee_manager.collectFeePostTx(
                    &ctx,
                    req.fee_payer,
                    spent,
                    collected - spent,
                    fee_token,
                    beneficiary,
                ) catch |err| return if (err == error.Revert) error.FeeSettlementFailed else err;
            }
            try self.prune(batch.success);
            try db.commit_snapshot(tx_snap);
            committed = true;
            const base_fee = self.inner.block.base_fee;
            return .{
                .receipt = .{
                    .success = batch.success,
                    .gas_used = gas_used,
                    .gas_billed = gas_used,
                    .effective_gas_price = price,
                    .base_fee_paid = @as(u256, gas_used) * base_fee,
                    .priority_fee_paid = @as(u256, gas_used) * (price - base_fee),
                    .created_address = batch.created_address,
                    .output = batch.output,
                },
                .fee_payer = req.fee_payer,
                .fee_token = fee_token,
                .fee_collected = collected,
                .fee_spent = if (collected != 0) spent else 0,
                .validator_credit = credit,
                .payment = req.payment,
            };
        }
    };
}

test {
    _ = @import("host_test.zig");
}
