//! The two block-start contracts share a transaction boundary but not a ring.
const std = @import("std");
const testing = std.testing;
const evm = @import("evm");
const beacon = evm.beacon_roots;
const history = evm.historical_block_hashes;
const roots = beacon.BEACON_ROOTS_ADDRESS.bytes;
const hashes = history.HISTORY_CONTRACT_ADDRESS.bytes;

fn deploy(db: *evm.Database, address: [20]u8, code: []const u8) !void {
    var account = evm.Account.zero();
    account.nonce = 1;
    account.code_hash = try db.set_code(code);
    try db.set_account(address, account);
}

test "block prologue reports the second update failure and retains the outer snapshot" {
    var db = evm.Database.init(testing.allocator);
    defer db.deinit();
    try deploy(&db, roots, &beacon.BEACON_ROOTS_CODE);
    try deploy(&db, hashes, &.{0});
    var block = evm.BlockInfo.init();
    block.number = 8192;
    block.timestamp = 8191;
    block.beacon_root = @as([32]u8, @splat(1));
    block.parent_hash = @splat(2);
    const context = evm.TransactionContext{ .gas_limit = 1000000, .coinbase = block.coinbase, .chain_id = 1 };
    var vm = try evm.Evm(.{ .eips = .{ .hardfork = .PRAGUE } }).init(
        testing.allocator,
        &db,
        block,
        context,
        0,
        block.coinbase,
    );
    defer vm.deinit();
    try testing.expectEqual(@as(u256, 0), try db.get_storage(roots, 0));
    _ = try db.create_snapshot();
    try db.set_storage(roots, 0, 17);
    try db.set_storage(roots, 8191, 19);
    try db.set_storage(hashes, 0, 23);
    try testing.expectError(error.NonCanonicalSystemContractCode, vm.beginBlock());
    try testing.expectEqual(@as(usize, 1), db.snapshot_depth());
    try testing.expectEqual(@as(u256, 17), try db.get_storage(roots, 0));
    try testing.expectEqual(@as(u256, 19), try db.get_storage(roots, 8191));
    try testing.expectEqual(@as(u256, 23), try db.get_storage(hashes, 0));

    try deploy(&db, hashes, &history.HISTORY_CODE);
    var prng = std.Random.DefaultPrng.init(0x47882935);
    for (0..64) |i| {
        const timestamp = 8191 * (i + 1);
        var root: [32]u8 = undefined;
        var parent: [32]u8 = undefined;
        prng.random().bytes(&root);
        prng.random().bytes(&parent);
        vm.block_info.timestamp = timestamp;
        vm.block_info.number = timestamp + 1;
        vm.block_info.beacon_root = root;
        vm.block_info.parent_hash = parent;
        try vm.beginBlock();
        try testing.expectEqual(@as(usize, 1), db.snapshot_depth());
        const read_root = beacon.BeaconRootsContract.getBeaconRoot;
        const read_hash = history.HistoricalBlockHashesContract.getBlockHash;
        try testing.expectEqual(root, (try read_root(&db, timestamp)).?);
        try testing.expectEqual(parent, (try read_hash(&db, timestamp, timestamp + 1)).?);
        try testing.expect(try read_root(&db, timestamp - 8191) == null);
        try testing.expect(try read_hash(&db, timestamp - 8191, timestamp + 1) == null);
    }
    db.revert_to_depth(0);
    try testing.expectEqual(@as(u256, 0), try db.get_storage(roots, 0));
    try testing.expectEqual(@as(u256, 0), try db.get_storage(roots, 8191));
    try testing.expectEqual(@as(u256, 0), try db.get_storage(hashes, 0));
}
