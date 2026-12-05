//! Base / OP Stack irregular fork transitions and Denim subsecond timestamp schedule.
//!
//! Mirrors base/base `crates/common/evm2/src/canyon.rs`, `crates/common/genesis/src/schedule.rs`,
//! and needlefish `src/execution/evm/op.zig` + `src/execution/node/base_time.zig`.

const std = @import("std");
const predeploys = @import("predeploys.zig");
const hardforks = @import("hardforks.zig");

/// Canyon: CREATE2 deployer address force-deployed on the Canyon activation block.
pub const CREATE2_DEPLOYER = predeploys.CREATE2_DEPLOYER;

/// Canonical 1584-byte runtime bytecode of the Canyon CREATE2 deployer.
pub const CREATE2_DEPLOYER_CODE: [1584]u8 = decodeHex(&create2_deployer_hex);

const create2_deployer_hex = [_][]const u8{
    "6080604052600436106100435760003560e01c8063076c37b21461004f578063481286e61461007157806356",
    "299481146100ba57806366cfa057146100da57600080fd5b3661004a57005b600080fd5b34801561005b5760",
    "0080fd5b5061006f61006a366004610327565b6100fa565b005b34801561007d57600080fd5b506100916100",
    "8c366004610327565b61014a565b60405173ffffffffffffffffffffffffffffffffffffffff909116815260",
    "200160405180910390f35b3480156100c657600080fd5b506100916100d5366004610349565b61015d565b34",
    "80156100e657600080fd5b5061006f6100f53660046103ca565b610172565b61014582826040518060200161",
    "010f9061031a565b7fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffe0828203",
    "81018352601f90910116604052610183565b505050565b600061015683836102e7565b9392505050565b6000",
    "61016a8484846102f0565b949350505050565b61017d838383610183565b50505050565b6000834710156101",
    "f4576040517f08c379a000000000000000000000000000000000000000000000000000000000815260206004",
    "820152601d60248201527f437265617465323a20696e73756666696369656e742062616c616e636500000060",
    "448201526064015b60405180910390fd5b815160000361025f576040517f08c379a000000000000000000000",
    "000000000000000000000000000000000000815260206004820181905260248201527f437265617465323a20",
    "62797465636f6465206c656e677468206973207a65726f60448201526064016101eb565b8282516020840186",
    "f5905073ffffffffffffffffffffffffffffffffffffffff8116610156576040517f08c379a0000000000000",
    "00000000000000000000000000000000000000000000815260206004820152601960248201527f4372656174",
    "65323a204661696c6564206f6e206465706c6f790000000000000060448201526064016101eb565b60006101",
    "568383305b6000604051836040820152846020820152828152600b8101905060ff8153605590209493505050",
    "50565b61014e806104ad83390190565b6000806040838503121561033a57600080fd5b505080359260209091",
    "01359150565b60008060006060848603121561035e57600080fd5b8335925060208401359150604084013573",
    "ffffffffffffffffffffffffffffffffffffffff8116811461039057600080fd5b809150509250925092565b",
    "7f4e487b71000000000000000000000000000000000000000000000000000000006000526041600452602460",
    "00fd5b6000806000606084860312156103df57600080fd5b8335925060208401359150604084013567ffffff",
    "ffffffffff8082111561040557600080fd5b818601915086601f83011261041957600080fd5b813581811115",
    "61042b5761042b61039b565b604051601f82017fffffffffffffffffffffffffffffffffffffffffffffffff",
    "ffffffffffffffe0908116603f011681019083821181831017156104715761047161039b565b816040528281",
    "5289602084870101111561048a57600080fd5b82602086016020830137600060208483010152809550505050",
    "5050925092509256fe608060405234801561001057600080fd5b5061012e806100206000396000f3fe608060",
    "4052348015600f57600080fd5b506004361060285760003560e01c8063249cb3fa14602d575b600080fd5b60",
    "3c603836600460b1565b604e565b60405190815260200160405180910390f35b600082815260208181526040",
    "80832073ffffffffffffffffffffffffffffffffffffffff8516845290915281205460ff16608857600060aa",
    "565b7fa2ef4600d742022d532d4747cb3547474667d6f13804902513b2ec01c848f4b45b9392505050565b60",
    "00806040838503121560c357600080fd5b82359150602083013573ffffffffffffffffffffffffffffffffff",
    "ffffff8116811460ed57600080fd5b80915050925092905056fea26469706673582212205ffd4e6cede7d06a",
    "5daf93d48d0541fc68189eeb16608c1999a82063b666eb1164736f6c63430008130033a26469706673582212",
    "20fdc4a0fe96e3b21c108ca155438d37c9143fb01278a3c1d274948bad89c564ba64736f6c63430008130033",
};

fn hexLength(comptime chunks: []const []const u8) usize {
    var total: usize = 0;
    for (chunks) |chunk| total += chunk.len;
    return total;
}

fn decodeHex(comptime chunks: []const []const u8) [hexLength(chunks) / 2]u8 {
    @setEvalBranchQuota(100_000);
    var out: [hexLength(chunks) / 2]u8 = undefined;
    var offset: usize = 0;
    for (chunks) |chunk| {
        _ = std.fmt.hexToBytes(out[offset..][0 .. chunk.len / 2], chunk) catch @compileError("invalid hex");
        offset += chunk.len / 2;
    }
    return out;
}

/// True on the first block where Canyon is active (base/base's "active now, not at
/// `timestamp -| 2`" heuristic).
pub fn isCanyonActivationBlock(schedule: hardforks.Schedule, timestamp: u64) bool {
    return schedule.isActive(.CANYON, timestamp) and !schedule.isActive(.CANYON, timestamp -| 2);
}

/// Force-deploy the Canyon CREATE2 deployer bytecode into `db`.
/// `db` must expose `get_account([20]u8)`, `set_code([]const u8)`, and `set_account([20]u8, Account)`.
pub fn applyCanyonCreate2Deployer(db: anytype, comptime Account: type) !void {
    const code_hash = try db.set_code(&CREATE2_DEPLOYER_CODE);
    var account = (try db.get_account(CREATE2_DEPLOYER.bytes)) orelse Account.zero();
    account.code_hash = code_hash;
    try db.set_account(CREATE2_DEPLOYER.bytes, account);
}

/// Denim subsecond block interval (200 ms).
pub const DENIM_BLOCK_INTERVAL_MS: u64 = 200;

/// EIP-1967 proxy storage slots for BaseTime (0x4200...0030).
pub const BASE_TIME_IMPLEMENTATION_SLOT: u256 =
    0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
pub const BASE_TIME_ADMIN_SLOT: u256 =
    0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103;
pub const BASE_TIME_MILLIS_PART_SLOT: u256 = 0;

const base_time_hex = @embedFile("base_time.hex");
/// Canonical BaseTime implementation runtime bytecode (base/base `bytecode/base-time.hex`).
pub const BASE_TIME_IMPLEMENTATION_CODE: [base_time_hex.len / 2]u8 = blk: {
    @setEvalBranchQuota(100_000);
    var out: [base_time_hex.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, base_time_hex) catch @compileError("invalid base_time.hex");
    break :blk out;
};

pub const BaseTimeTransitionError = error{
    BaseTimeMissingProxy,
    BaseTimeCodelessProxy,
    BaseTimeUnexpectedProxyAdmin,
};

fn addressWord(bytes: [20]u8) u256 {
    return std.mem.readInt(u160, &bytes, .big);
}

/// Denim pre-block transition: install BaseTime implementation at `0xc0d3...0030` and
/// link the proxy at `0x4200...0030` once (idempotent if already linked).
pub fn ensureBaseTimePredeploy(db: anytype, comptime Account: type) !void {
    const proxy_bytes = predeploys.BASE_TIME.bytes;
    if ((try db.get_storage(proxy_bytes, BASE_TIME_IMPLEMENTATION_SLOT)) != 0) return;
    const proxy = (try db.get_account(proxy_bytes)) orelse return error.BaseTimeMissingProxy;
    if (!proxy.has_code()) return error.BaseTimeCodelessProxy;
    const admin = try db.get_storage(proxy_bytes, BASE_TIME_ADMIN_SLOT);
    if (admin != addressWord(predeploys.PROXY_ADMIN.bytes)) return error.BaseTimeUnexpectedProxyAdmin;
    const impl_bytes = predeploys.BASE_TIME_IMPLEMENTATION.bytes;
    var impl = (try db.get_account(impl_bytes)) orelse Account.zero();
    impl.code_hash = try db.set_code(&BASE_TIME_IMPLEMENTATION_CODE);
    try db.set_account(impl_bytes, impl);
    try db.set_storage(proxy_bytes, BASE_TIME_IMPLEMENTATION_SLOT, addressWord(impl_bytes));
}

/// Legacy-to-Denim deterministic timestamp schedule for a Base chain.
pub const BaseTimeSchedule = struct {
    genesis_block_number: u64,
    genesis_timestamp: u64,
    legacy_interval_seconds: u64 = 2,
    denim_activation_timestamp: u64,

    /// Block offset from genesis of the first Denim block: the first legacy slot at or
    /// after `denim_activation_timestamp`.
    pub fn activationOffset(self: BaseTimeSchedule) error{ZeroLegacyInterval}!u64 {
        if (self.legacy_interval_seconds == 0) return error.ZeroLegacyInterval;
        const since = self.denim_activation_timestamp -| self.genesis_timestamp;
        return std.math.divCeil(u64, since, self.legacy_interval_seconds) catch return error.ZeroLegacyInterval;
    }

    pub fn subsecondAt(self: BaseTimeSchedule, number: u64) error{ZeroLegacyInterval}!bool {
        return (number -| self.genesis_block_number) >= try self.activationOffset();
    }

    /// Deterministic timestamp of `number` in milliseconds.
    pub fn timestampMs(self: BaseTimeSchedule, number: u64) error{ZeroLegacyInterval}!u64 {
        const offset = number -| self.genesis_block_number;
        const interval = self.legacy_interval_seconds;
        const activation = try self.activationOffset();
        if (offset < activation) {
            return (self.genesis_timestamp +| offset *| interval) *| 1_000;
        }
        const activation_ms = (self.genesis_timestamp +| activation *| interval) *| 1_000;
        return activation_ms +| (offset - activation) *| DENIM_BLOCK_INTERVAL_MS;
    }

    pub const Parts = struct { seconds: u64, millis_part: u16 };

    pub fn parts(self: BaseTimeSchedule, number: u64) error{ZeroLegacyInterval}!Parts {
        const millis = try self.timestampMs(number);
        return .{ .seconds = millis / 1_000, .millis_part = @intCast(millis % 1_000) };
    }
};

const testing = std.testing;

test "Canyon CREATE2 deployer bytecode length and hash" {
    try testing.expectEqual(@as(usize, 1584), CREATE2_DEPLOYER_CODE.len);
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(&CREATE2_DEPLOYER_CODE, &hash, .{});
    var expected: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected, "b0550b5b431e30d38000efb7107aaa0ade03d48a7198a140edda9d27134468b2");
    try testing.expectEqualSlices(u8, &expected, &hash);
}

test "isCanyonActivationBlock fires only on the activation window" {
    const s = hardforks.MAINNET;
    try testing.expect(!isCanyonActivationBlock(s, s.canyon - 1));
    try testing.expect(isCanyonActivationBlock(s, s.canyon));
    try testing.expect(isCanyonActivationBlock(s, s.canyon + 1));
    try testing.expect(!isCanyonActivationBlock(s, s.canyon + 2));
}

test "BaseTimeSchedule transitions from 2s to 200ms cadence at Denim" {
    const schedule = BaseTimeSchedule{
        .genesis_block_number = 10,
        .genesis_timestamp = 1_000,
        .legacy_interval_seconds = 2,
        .denim_activation_timestamp = 1_005, // ceil(5 / 2) = 3 -> block 13 at t = 1006s
    };
    try testing.expectEqual(@as(u64, 3), try schedule.activationOffset());
    try testing.expect(!try schedule.subsecondAt(12));
    try testing.expect(try schedule.subsecondAt(13));
    try testing.expectEqual(@as(u64, 1_004_000), try schedule.timestampMs(12));
    try testing.expectEqual(@as(u64, 1_006_000), try schedule.timestampMs(13));
    try testing.expectEqual(@as(u64, 1_006_200), try schedule.timestampMs(14));
    try testing.expectEqual(@as(u64, 1_006_800), try schedule.timestampMs(17));
    try testing.expectEqual(@as(u64, 1_007_000), try schedule.timestampMs(18));
    const p14 = try schedule.parts(14);
    try testing.expectEqual(@as(u64, 1_006), p14.seconds);
    try testing.expectEqual(@as(u16, 200), p14.millis_part);
    const bad = BaseTimeSchedule{
        .genesis_block_number = 0,
        .genesis_timestamp = 0,
        .legacy_interval_seconds = 0,
        .denim_activation_timestamp = 10,
    };
    try testing.expectError(error.ZeroLegacyInterval, bad.activationOffset());
}

test "BaseTime implementation bytecode hash matches base/base" {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(&BASE_TIME_IMPLEMENTATION_CODE, &hash, .{});
    var expected: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected, "9c4c8a497a69d0b8f2ba67be0bee7a1373186055978c3be6ec3068e0ec27f32a");
    try testing.expectEqualSlices(u8, &expected, &hash);
}
