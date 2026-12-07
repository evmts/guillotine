//! Receipt types and frame execution shared by `WorldChainHost` (`host.zig`).
//!
//! `Frame(Host)` is one transaction's EVM execution over the host's persistent `Evm`:
//! intrinsic gas, EIP-3607 sender check, nonce, EIP-2929 warm set, EIP-7702
//! authorizations, the call or create frame, EIP-3529 refunds and the EIP-7623 floor.
//! It moves no gas money; `evm.layer2.executor.execute` debits and settles fees.

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const tx_types = @import("../tx_types.zig");

const executor = evm.layer2.executor;
const deposits = evm.layer2.optimism.deposit;
const op_host = @import("../op_host_common.zig");

pub const Block = tx_types.Block;
pub const Transaction = executor.Transaction;
pub const Outcome = deposits.Outcome;
pub const Address = primitives.Address;
pub const Account = evm.Account;

/// Outcome and exact fee breakdown of one World Chain transaction.
pub const WorldChainReceipt = struct {
    success: bool,
    outcome: Outcome,
    gas_used: u64,
    effective_gas_price: u256,
    /// Credited to `BaseFeeVault`.
    base_fee_paid: u256,
    /// Credited to `SequencerFeeVault`.
    priority_fee_paid: u256,
    /// Credited to `L1FeeVault`.
    l1_fee_paid: u256,
    /// Credited to `OperatorFeeVault`.
    operator_fee_paid: u256,
    created_address: ?Address = null,
    output: []u8 = &.{},

    pub fn deinit(self: *WorldChainReceipt, allocator: std.mem.Allocator) void {
        if (self.output.len > 0) allocator.free(self.output);
        self.output = &.{};
    }
};

/// A transaction the builder included, with its PBH standing.
pub const Inclusion = struct {
    receipt: WorldChainReceipt,
    /// True when the transaction was a valid PBH bundle and used verified blockspace.
    is_pbh: bool,
    /// PBH payloads (one per UserOp) whose nullifier hashes the block must spend.
    payload_count: usize,
};

/// Fields of the `spendNullifierHashes` transaction that closes a block with PBH
/// transactions (`spend_nullifiers_tx`): type 2, both fee fields at the base fee.
pub const SpendCall = struct {
    to: Address,
    gas_limit: u64,
    max_fee_per_gas: u256,
    max_priority_fee_per_gas: u256,
    input: []const u8,
};

pub const hasNonEmptyCode = op_host.hasNonEmptyCode;
pub const listIntrinsicGas = op_host.listIntrinsicGas;

pub fn makeBlockInfo(block: Block) evm.BlockInfo {
    return .{
        .chain_id = block.chain_id,
        .number = block.number,
        .timestamp = block.timestamp,
        .difficulty = 0,
        .gas_limit = block.gas_limit,
        .coinbase = block.coinbase,
        .base_fee = block.base_fee,
        .prev_randao = block.prev_randao,
        .blob_base_fee = block.blob_base_fee,
        .excess_blob_gas = block.excess_blob_gas,
        .block_hashes = block.block_hashes,
    };
}

/// Frame execution for a host type exposing `Config`, `Spec`, `Evm`, `Finalization`,
/// and the fields `allocator`, `database`, `block`, `vm`, `frame_output`, `frame_created`.
pub fn Frame(comptime Host: type) type {
    return struct {
        /// One transaction's EVM execution in execution-specs `process_transaction`
        /// order, delegated to `op_host_common`. Moves no gas money.
        pub fn execute(self: *Host, tx: Transaction, effects: *Host.Finalization) !executor.Result {
            return op_host.executeFrameBeforeFees(Host, .{}, self, tx, effects, self.block.chain_id);
        }
    };
}

const testing = std.testing;

test "listIntrinsicGas charges every access list entry and authorization" {
    try testing.expectEqual(@as(u128, 0), listIntrinsicGas(.{
        .sender = Address.fromU256(1),
        .envelope = &.{0x02},
        .gas_limit = 0,
        .base_fee = 0,
    }));
    try testing.expectEqual(@as(u128, 2 * 2_400 + 3 * 1_900), listIntrinsicGas(.{
        .sender = Address.fromU256(1),
        .envelope = &.{0x01},
        .gas_limit = 0,
        .base_fee = 0,
        .access_list = &.{
            .{ .address = Address.fromU256(2), .storage_keys = &.{ 1, 2 } },
            .{ .address = Address.fromU256(2), .storage_keys = &.{1} },
        },
    }));
}

test "WorldChainReceipt.deinit frees the output once" {
    var receipt = WorldChainReceipt{
        .success = true,
        .outcome = .success,
        .gas_used = 21_000,
        .effective_gas_price = 1,
        .base_fee_paid = 0,
        .priority_fee_paid = 0,
        .l1_fee_paid = 0,
        .operator_fee_paid = 0,
        .output = try testing.allocator.dupe(u8, "ok"),
    };
    receipt.deinit(testing.allocator);
    receipt.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), receipt.output.len);
    const info = makeBlockInfo(.{
        .chain_id = 480,
        .number = 9,
        .timestamp = 1_777_593_601,
        .gas_limit = 100_000_000,
        .coinbase = Address.fromU256(0x4200000000000000000000000000000000000011),
        .base_fee = 500_000,
        .blob_base_fee = 1,
    });
    try testing.expectEqual(@as(u64, 480), info.chain_id);
    try testing.expectEqual(@as(u256, 1), info.blob_base_fee);
    try testing.expect(!hasNonEmptyCode(Account.zero()));
}
