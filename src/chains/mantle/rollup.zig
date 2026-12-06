//! Mantle rollup derivation and L1 proof deployment parameters.
const std = @import("std");
const Address = @import("voltaire").Address;
const op = @import("../../layer2/optimism/da_footprint.zig");

pub const MAINNET = struct {
    pub const batch_inbox = Address.fromU256(0xffeeddccbbaa0000000000000000000000000000);
    pub const system_config = Address.fromU256(0x427ea0710fa5252057f0d88274f7aeb308386caf);
    pub const eigenda_service_manager = Address.fromU256(0x5bd63a7ecc13b955c4f57e3f12a64c10263c14c1);
    pub const eigenda_registry = Address.fromU256(0x1ed35b793d887e028493dac4a11aa5feb811dd67);
    pub const pubkey_compendium = Address.fromU256(0x92986cd63c3409b7da2882624b6d6e7cf660707a);
    pub const deposit_contract = Address.fromU256(0xc54cb22944f2be476e02decfcd7e3e7d3e15a8fb);
    pub const l1_origin: u64 = 19_437_305;
    pub const output_oracle = Address.fromU256(0x31d543e7be1da6efdc2206ef7822879045b9f481);
    /// Ethereum block containing the OP Succinct oracle implementation upgrade.
    pub const succinct_l1_block: u64 = 23_373_925;
    pub const succinct_l1_time: u64 = 1_758_005_207;
    pub const max_sequencer_drift: u64 = 600;
    pub const sequencer_window: u64 = 3600;
    pub const channel_timeout: u64 = 300;
};

pub const BatchSource = enum { calldata, mantle_blob, op_blob };

/// The node resets the blob format flag on an L1 derivation reset.
pub fn batchSource(net: @import("hardforks.zig").Network, origin_time: u64, standard_blobs_seen: bool) BatchSource {
    const times = net.schedule();
    if (origin_time >= times.arsia and standard_blobs_seen) return .op_blob;
    if (origin_time >= times.everest) return .mantle_blob;
    return .calldata;
}

test "Mantle batch source follows the L1 origin and observed blob format" {
    const s = @import("hardforks.zig").MAINNET;
    try std.testing.expectEqual(.calldata, batchSource(.mainnet, s.everest - 1, false));
    try std.testing.expectEqual(.mantle_blob, batchSource(.mainnet, s.everest, true));
    try std.testing.expectEqual(.mantle_blob, batchSource(.mainnet, s.arsia, false));
    try std.testing.expectEqual(.op_blob, batchSource(.mainnet, s.arsia, true));
}

/// Extract the scalar from the L1 attributes deposit calldata. The initial Arsia
/// block retains the 260-byte Bedrock attributes and permits only deposits.
pub fn footprint(attributes: []const u8, encoded: []const []const u8, gas_limit: u64) !u64 {
    if (encoded.len == 0 or encoded[0].len == 0 or encoded[0][0] != 0x7e) return error.MissingAttributesDeposit;
    const activation = attributes.len == 260;
    const scalar: u16 = if (activation) 0 else blk: {
        if (attributes.len < 178) return error.ShortAttributes;
        if (!std.mem.eql(u8, attributes[0..4], &.{ 0x49, 0xe7, 0x23, 0x83 })) return error.InvalidArsiaSelector;
        break :blk std.mem.readInt(u16, attributes[176..178], .big);
    };
    var total: u64 = 0;
    for (encoded) |tx| {
        if (tx.len == 0) return error.EmptyEnvelope;
        if (tx[0] == 0x7e) continue;
        if (activation) return error.UserInActivationBlock;
        total = try std.math.add(u64, total, op.txDaFootprint(tx, scalar));
    }
    try op.validateBlockDaFootprint(total, gas_limit);
    return total;
}

test "Mantle DA footprint boundary and deposit-only Arsia activation" {
    var attr: [178]u8 = @splat(0);
    attr[0..4].* = .{ 0x49, 0xe7, 0x23, 0x83 };
    std.mem.writeInt(u16, attr[176..178], 400, .big);
    const txs: []const []const u8 = &.{ &.{0x7e}, &.{2} };
    try std.testing.expectEqual(@as(u64, 40_000), try footprint(&attr, txs, 40_000));
    try std.testing.expectError(error.DaFootprintExceedsGasLimit, footprint(&attr, txs, 39_999));
    try std.testing.expectError(error.UserInActivationBlock, footprint(&@as([260]u8, @splat(0)), txs, 40_000));
    try std.testing.expectError(error.MissingAttributesDeposit, footprint(&attr, txs[1..], 40_000));
}

/// L1 oracle state at finalized Ethereum block 26,570,698. These fields can
/// change through L1 governance independently of the L2 execution schedule.
pub const ProofConfig = struct {
    l1_block: u64,
    verifier: Address,
    aggregation_vkey: u256,
    range_commitment: u256,
    rollup_config_hash: u256,
    interval: u64,
    finalization_seconds: u64,
    optimistic: bool,
};

pub const MAINNET_PROOF = ProofConfig{
    .l1_block = 26_570_698,
    .verifier = Address.fromU256(0x3b6041173b80e77f038f3f2c0f9744f04837185e),
    .aggregation_vkey = 0x00ad69c41ea30e42363b0b3660ab7193e17d7ecc506a1f633cce64c91bea83d8,
    .range_commitment = 0x070da4015402eaf744e6a7850d00a99c36150b297974545624d78df46bf2c9f0,
    .rollup_config_hash = 0x40d5353fb8c9257f03461070a2bfc2b18f2f822b69c64f0c467402c2fc422ecb,
    .interval = 1800,
    .finalization_seconds = 43_200,
    .optimistic = false,
};
