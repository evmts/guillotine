//! PBH external nullifier, date marker and signal hashing.
//!
//! Sources (`worldcoin/world-chain`):
//! - `pkg/contracts/src/lib/PBHExternalNullifier.sol` (`encode`, `decode`, `verify`)
//! - `pkg/contracts/src/lib/ByteHasher.sol` (`hashToField`)
//! - `crates/pbh/src/external_nullifier.rs`, `crates/pbh/src/date_marker.rs`
//!
//! Encoding (48 bits): `year << 32 | month << 24 | pbhNonce << 8 | version`.
//! A World ID may use nonces `0 .. numPbhPerMonth - 1` in each calendar month, so
//! the external nullifier is the per-human monthly PBH transaction quota.

const std = @import("std");

/// The only external nullifier version (`PBHExternalNullifier.V1`).
pub const VERSION_V1: u8 = 1;
/// Largest encoded value `verify` accepts (`type(uint48).max`).
pub const MAX_ENCODED: u256 = std.math.maxInt(u48);

pub const Error = error{
    /// Bits above bit 47 are set ("Leading zeros").
    LeadingBits,
    /// The version byte is not `V1`.
    InvalidVersion,
    /// Year or month differs from the block's UTC year and month.
    InvalidPeriod,
    /// `pbhNonce >= numPbhPerMonth`.
    NonceOverQuota,
    /// `encode` called with a month outside `1..12`.
    InvalidMonth,
};

/// UTC year and month of a block timestamp.
pub const DateMarker = struct {
    year: u64,
    month: u8,

    /// Civil year and month of `timestamp` (seconds since the Unix epoch) in the
    /// proleptic Gregorian calendar, as `BokkyPooBahsDateTimeLibrary.getYear`/`getMonth`.
    pub fn fromTimestamp(timestamp: u64) DateMarker {
        const days = timestamp / 86_400;
        const z = days + 719_468;
        const era = z / 146_097;
        const day_of_era = z - era * 146_097;
        const year_of_era = (day_of_era - day_of_era / 1_460 + day_of_era / 36_524 - day_of_era / 146_096) / 365;
        const day_of_year = day_of_era - (365 * year_of_era + year_of_era / 4 - year_of_era / 100);
        const month_index = (5 * day_of_year + 2) / 153;
        const month: u8 = @intCast(if (month_index < 10) month_index + 3 else month_index - 9);
        const year = year_of_era + era * 400 + @intFromBool(month <= 2);
        return .{ .year = year, .month = month };
    }
};

/// Decoded PBH external nullifier.
pub const ExternalNullifier = struct {
    version: u8 = VERSION_V1,
    year: u16,
    month: u8,
    nonce: u16,

    /// `PBHExternalNullifier.encode`: rejects a month outside `1..12`.
    pub fn encode(self: ExternalNullifier) error{InvalidMonth}!u256 {
        if (self.month == 0 or self.month > 12) return error.InvalidMonth;
        return (@as(u256, self.year) << 32) | (@as(u256, self.month) << 24) |
            (@as(u256, self.nonce) << 8) | self.version;
    }

    /// Decode with the structural checks of `verify`: at most 48 bits, version `V1`.
    pub fn decode(word: u256) error{ LeadingBits, InvalidVersion }!ExternalNullifier {
        if (word > MAX_ENCODED) return error.LeadingBits;
        const version: u8 = @truncate(word);
        if (version != VERSION_V1) return error.InvalidVersion;
        return .{
            .version = version,
            .year = @truncate(word >> 32),
            .month = @truncate(word >> 24),
            .nonce = @truncate(word >> 8),
        };
    }
};

/// `PBHExternalNullifier.verify` at block `timestamp`: structure, then year, month
/// and `pbhNonce < num_pbh_per_month`.
pub fn verify(word: u256, num_pbh_per_month: u16, timestamp: u64) Error!ExternalNullifier {
    const decoded = try ExternalNullifier.decode(word);
    const now = DateMarker.fromTimestamp(timestamp);
    if (decoded.year != now.year or decoded.month != now.month) return error.InvalidPeriod;
    if (decoded.nonce >= num_pbh_per_month) return error.NonceOverQuota;
    return decoded;
}

/// PBH transactions a World ID has left this month after using `nonce`.
pub fn remainingQuota(nonce: u16, num_pbh_per_month: u16) u16 {
    if (nonce >= num_pbh_per_month) return 0;
    return num_pbh_per_month - nonce - 1;
}

/// `ByteHasher.hashToField`: `keccak256(value) >> 8`, always below the BN254 scalar field.
pub fn hashToField(value: []const u8) u256 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(value, &digest, .{});
    return std.mem.readInt(u256, &digest, .big) >> 8;
}

/// Signal hash of a PBH UserOp: `abi.encodePacked(sender, nonce, callData).hashToField()`.
pub fn userOpSignalHash(sender: [20]u8, nonce: u256, call_data: []const u8) u256 {
    var hasher = std.crypto.hash.sha3.Keccak256.init(.{});
    hasher.update(&sender);
    var nonce_word: [32]u8 = undefined;
    std.mem.writeInt(u256, &nonce_word, nonce, .big);
    hasher.update(&nonce_word);
    hasher.update(call_data);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return std.mem.readInt(u256, &digest, .big) >> 8;
}

const testing = std.testing;

test "PBH external nullifier encodes year, month, nonce and version in 48 bits" {
    const en = ExternalNullifier{ .year = 2026, .month = 5, .nonce = 0 };
    try testing.expectEqual(@as(u256, 0x07ea05000001), try en.encode());
    const second = ExternalNullifier{ .year = 2026, .month = 5, .nonce = 1 };
    try testing.expectEqual(@as(u256, 0x07ea05000101), try second.encode());
    // world-chain `external_nullifier.rs` roundtrip cases.
    for ([_]ExternalNullifier{
        .{ .year = 2025, .month = 1, .nonce = 11 },
        .{ .year = 3078, .month = 12, .nonce = 19 },
        .{ .year = 65_535, .month = 12, .nonce = 65_535 },
    }) |case| {
        try testing.expectEqual(case, try ExternalNullifier.decode(try case.encode()));
    }
    try testing.expectError(error.InvalidMonth, (ExternalNullifier{ .year = 2026, .month = 0, .nonce = 0 }).encode());
    try testing.expectError(error.InvalidMonth, (ExternalNullifier{ .year = 2026, .month = 13, .nonce = 0 }).encode());
    try testing.expectError(error.LeadingBits, ExternalNullifier.decode(MAX_ENCODED + 1));
    try testing.expectError(error.LeadingBits, ExternalNullifier.decode(std.math.maxInt(u256)));
    try testing.expectError(error.InvalidVersion, ExternalNullifier.decode(0x07ea05000000));
    try testing.expectError(error.InvalidVersion, ExternalNullifier.decode(0x07ea05000002));
}

test "PBH date marker follows the Gregorian calendar across month, year and leap boundaries" {
    const cases = [_]struct { ts: u64, year: u64, month: u8 }{
        .{ .ts = 0, .year = 1970, .month = 1 },
        .{ .ts = 951_782_399, .year = 2000, .month = 2 }, // 2000-02-28 23:59:59
        .{ .ts = 951_868_799, .year = 2000, .month = 2 }, // 2000-02-29 23:59:59 (leap day)
        .{ .ts = 951_868_800, .year = 2000, .month = 3 },
        .{ .ts = 1_735_689_599, .year = 2024, .month = 12 }, // 2024-12-31 23:59:59
        .{ .ts = 1_735_689_600, .year = 2025, .month = 1 },
        .{ .ts = 1_740_787_199, .year = 2025, .month = 2 }, // 2025-02-28 23:59:59 (no leap day)
        .{ .ts = 1_740_787_200, .year = 2025, .month = 3 },
        .{ .ts = 1_777_593_599, .year = 2026, .month = 4 }, // one second before Jovian on Mainnet
        .{ .ts = 1_777_593_600, .year = 2026, .month = 5 }, // Jovian activation, 2026-05-01
        .{ .ts = 4_102_444_800, .year = 2100, .month = 1 },
        .{ .ts = 4_107_542_400, .year = 2100, .month = 3 }, // 2100 is not a leap year
    };
    for (cases) |case| {
        const marker = DateMarker.fromTimestamp(case.ts);
        try testing.expectEqual(case.year, marker.year);
        try testing.expectEqual(case.month, marker.month);
    }
    // The far future does not overflow and never matches a 16-bit year.
    try testing.expect(DateMarker.fromTimestamp(std.math.maxInt(u64)).year > 65_535);
}

test "PBH external nullifier verify enforces the period and the monthly quota" {
    const jovian: u64 = 1_777_593_600; // 2026-05-01T00:00:00Z
    const ok = try verify(0x07ea05000001, 30, jovian);
    try testing.expectEqual(@as(u16, 0), ok.nonce);
    try testing.expectEqual(@as(u16, 29), (try verify(0x07ea05001d01, 30, jovian)).nonce);
    try testing.expectError(error.NonceOverQuota, verify(0x07ea05001e01, 30, jovian));
    // World Chain Mainnet sets numPbhPerMonth to 65,535: nonce 65,535 is the first over quota.
    try testing.expectEqual(@as(u16, 65_534), (try verify(0x07ea05fffe01, 65_535, jovian)).nonce);
    try testing.expectError(error.NonceOverQuota, verify(0x07ea05ffff01, 65_535, jovian));
    try testing.expectError(error.NonceOverQuota, verify(0x07ea05000001, 0, jovian));
    // One second earlier it is still April; one month later it is June.
    try testing.expectError(error.InvalidPeriod, verify(0x07ea05000001, 30, jovian - 1));
    try testing.expectError(error.InvalidPeriod, verify(0x07ea05000001, 30, jovian + 31 * 86_400));
    try testing.expectError(error.InvalidPeriod, verify(0x07e905000001, 30, jovian));
    try testing.expectError(error.InvalidPeriod, verify(0x07ea0d000001, 30, jovian));
    try testing.expectError(error.LeadingBits, verify(@as(u256, 1) << 48 | 0x07ea05000001, 30, jovian));
    try testing.expectError(error.InvalidVersion, verify(0x07ea05000000, 30, jovian));
    try testing.expectEqual(@as(u16, 29), remainingQuota(0, 30));
    try testing.expectEqual(@as(u16, 0), remainingQuota(29, 30));
    try testing.expectEqual(@as(u16, 0), remainingQuota(30, 30));
}

test "PBH signal hash is keccak256 shifted into the scalar field" {
    // keccak256("") = c5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470.
    try testing.expectEqual(
        @as(u256, 0x00c5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a4),
        hashToField(""),
    );
    // Matches `semaphore_rs::hash_to_field` over `abi.encodePacked(sender, nonce, callData)`.
    var sender: [20]u8 = @splat(0);
    sender[17] = 0x0a;
    sender[18] = 0x11;
    sender[19] = 0xce;
    try testing.expectEqual(
        @as(u256, 0x00714c1c6e6361f46cb2705e1f05844c08ac60368b924c0ec5e05ca1231202c0),
        userOpSignalHash(sender, 7, &.{ 0xde, 0xad, 0xbe, 0xef }),
    );
    try testing.expectEqual(
        @as(u256, 0x006c217c1316e532154b13ce68e57a638b551da1cca21179bd9d34f7ddd28e10),
        userOpSignalHash(sender, 8, &.{ 0xca, 0xfe }),
    );
    var packed_op: [56]u8 = @splat(0);
    @memcpy(packed_op[0..20], &sender);
    packed_op[51] = 7;
    @memcpy(packed_op[52..56], &[_]u8{ 0xde, 0xad, 0xbe, 0xef });
    try testing.expectEqual(hashToField(&packed_op), userOpSignalHash(sender, 7, &.{ 0xde, 0xad, 0xbe, 0xef }));
}
