//! Nitro's persisted transaction-hash filter and filtered deposit recipient.
const std = @import("std");
const evm = @import("evm");
const Address = @import("voltaire").Address;
const arb = evm.layer2.arbitrum;
const Version = evm.chains.robinhood.hardforks.Version;

pub const FILTER_STATE = Address.fromU256(0xa4b0500000000000000000000000000000000001);

/// Nitro Storage.mapAddress hashes the first 31 bytes and preserves the page offset.
pub fn filterSlot(hash: [32]u8) u256 {
    var page: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(hash[0..31], &page, .{});
    page[31] = hash[31];
    return std.mem.readInt(u256, &page, .big);
}

/// RevertedTxHook looks up the transaction hash without charging EVM gas.
/// Before ArbOS 60 the filtered-transactions store did not exist.
pub fn isFiltered(db: *evm.Database, version: Version, hash: [32]u8) !bool {
    if (version == .v51) return false;
    return try db.get_storage(FILTER_STATE.bytes, filterSlot(hash)) == 1;
}

/// Destination for a filtered deposit, or both refund roles on a filtered retryable submission.
pub fn filteredRecipient(db: *evm.Database) !Address {
    const system = arb.chain_config.ARBOS_ADDRESS.bytes;
    const designated = Address.fromU256(try db.get_storage(system, arb.storage_layout.slot(.root, 10)));
    if (designated.toU256() != 0) return designated;
    return Address.fromU256(try db.get_storage(system, arb.storage_layout.slot(.root, 3)));
}

test "Robinhood Chain on-chain transaction hash filtering follows persisted Nitro markers" {
    var db = evm.Database.init(std.testing.allocator);
    defer db.deinit();
    const transaction: u256 = 0x7b07ced140e366f8d6bcc2d620d97b119c96e4ad63d2ad33f567ad19dc8bbc9a;
    const hash = std.mem.toBytes(std.mem.nativeToBig(u256, transaction));
    const key: u256 = 0x0da82ed6033177fbd4b6e5865085ab7214643ce215d2bd5b3881578a7c735f9a;
    try std.testing.expectEqual(key, filterSlot(hash));
    try std.testing.expect(!try isFiltered(&db, .v61, hash));
    try db.set_storage(FILTER_STATE.bytes, key, 1);
    try std.testing.expect(!try isFiltered(&db, .v51, hash));
    try std.testing.expect(try isFiltered(&db, .v60, hash));
    try std.testing.expect(try isFiltered(&db, .v61, hash));
    try db.set_storage(FILTER_STATE.bytes, key, 2);
    try std.testing.expect(!try isFiltered(&db, .v61, hash));
    const system = arb.chain_config.ARBOS_ADDRESS.bytes;
    try db.set_storage(system, arb.storage_layout.slot(.root, 3), 0x1234);
    try std.testing.expectEqual(@as(u256, 0x1234), (try filteredRecipient(&db)).toU256());
    try db.set_storage(system, arb.storage_layout.slot(.root, 10), 0x5678);
    try std.testing.expectEqual(@as(u256, 0x5678), (try filteredRecipient(&db)).toU256());
}
