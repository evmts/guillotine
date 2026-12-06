//! secp256k1 helpers with the exact accept/reject rules BSC precompiles rely on.
//!
//! - `recoverPublicKey` mirrors libsecp256k1 `secp256k1_ecdsa_recover` as called by
//!   go-ethereum `secp256k1.RecoverPubkey`: recovery ids `0..3`, `r` and `s` in
//!   `[1, n-1]`, no low-s rule, ids `2` and `3` select `x = r + n`.
//! - `parseCompressed` and `verify` mirror `decred/dcrd/dcrec/secp256k1/v4`
//!   (`ParsePubKey`, `ecdsa.Signature.Verify`) as called by Tendermint's
//!   `PubKeySecp256k1.VerifyBytesWithMsgHash`.

const std = @import("std");
const crypto = @import("crypto");

const curve = crypto.secp256k1;
const Point = curve.AffinePoint;
const P = curve.SECP256K1_P;
const N = curve.SECP256K1_N;
const SQRT_EXPONENT: u256 = (P + 1) / 4;

/// Half of the group order; signatures with `s > HALF_N` are malleable.
pub const HALF_N: u256 = N / 2;

fn liftX(x: u256, odd: bool) ?Point {
    if (x >= P) return null;
    const x3 = curve.unauditedMulmod(curve.unauditedMulmod(x, x, P), x, P);
    const rhs = curve.unauditedAddmod(x3, curve.SECP256K1_B, P);
    var y = curve.unauditedPowmod(rhs, SQRT_EXPONENT, P);
    if (curve.unauditedMulmod(y, y, P) != rhs) return null;
    if ((y & 1 == 1) != odd) y = if (y == 0) 0 else P - y;
    return .{ .x = x, .y = y, .infinity = false };
}

/// Recover the 64-byte public key `x || y` from a 32-byte message hash and a
/// recoverable signature. Returns null wherever libsecp256k1 reports failure.
pub fn recoverPublicKey(hash: *const [32]u8, r: u256, s: u256, recovery_id: u8) ?[64]u8 {
    if (recovery_id > 3) return null;
    if (r == 0 or r >= N or s == 0 or s >= N) return null;
    var x = r;
    if (recovery_id & 2 != 0) {
        if (r >= P - N) return null;
        x = r + N;
    }
    const point_r = liftX(x, recovery_id & 1 == 1) orelse return null;
    const e = std.mem.readInt(u256, hash, .big) % N;
    const r_inv = curve.unauditedInvmod(r, N) orelse return null;
    const scalar_g = curve.unauditedMulmod(if (e == 0) 0 else N - e, r_inv, N);
    const scalar_r = curve.unauditedMulmod(s, r_inv, N);
    const key = Point.generator().scalarMul(scalar_g).add(point_r.scalarMul(scalar_r));
    if (key.infinity) return null;
    var out: [64]u8 = undefined;
    std.mem.writeInt(u256, out[0..32], key.x, .big);
    std.mem.writeInt(u256, out[32..64], key.y, .big);
    return out;
}

/// Parse a 33-byte compressed public key (`0x02`/`0x03` prefix, `x < p`, on curve).
pub fn parseCompressed(bytes: *const [33]u8) ?Point {
    if (bytes[0] != 0x02 and bytes[0] != 0x03) return null;
    const x = std.mem.readInt(u256, bytes[1..33], .big);
    return liftX(x, bytes[0] == 0x03);
}

/// ECDSA verification of `(r, s)` over a 32-byte `hash`. Rejects `r` or `s` outside `[1, n-1]`.
pub fn verify(public_key: Point, hash: *const [32]u8, r: u256, s: u256) bool {
    if (r == 0 or r >= N or s == 0 or s >= N) return false;
    const e = std.mem.readInt(u256, hash, .big) % N;
    const w = curve.unauditedInvmod(s, N) orelse return false;
    const scalar_g = curve.unauditedMulmod(e, w, N);
    const scalar_q = curve.unauditedMulmod(r, w, N);
    const point = Point.generator().scalarMul(scalar_g).add(public_key.scalarMul(scalar_q));
    if (point.infinity) return false;
    return point.x % N == r;
}

const testing = std.testing;

fn hex32(comptime hex: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, hex) catch @compileError("bad hex");
    return out;
}

test "recoverPublicKey matches the ECRECOVER reference vector and the library fast path" {
    // go-ethereum `core/vm/testdata/precompiles/ecRecover.json` ValidKey vector.
    const hash = comptime hex32("18c547e4f7b0f325ad1e56f57e26c745b09a3e503d86e00e5255ff7f715d3d1c");
    const r = std.mem.readInt(
        u256,
        &comptime hex32("73b1693892219d736caba55bdb67216e485557ea6b6af75f37096c9aa6a5a75f"),
        .big,
    );
    const s = std.mem.readInt(
        u256,
        &comptime hex32("eeb940b1d03b21e36b0e47e79769f095fe2ab855bd91e3a38756b7d75a9c4549"),
        .big,
    );
    const key = recoverPublicKey(&hash, r, s, 1).?;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(&key, &digest, .{});
    var expected: [20]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected, "a94f5374fce5edbc8e2a8697c15331677e6ebf0b");
    try testing.expectEqualSlices(u8, &expected, digest[12..]);

    const fast = try curve.recoverPubkeyPrecompile(&hash, r, s, 1);
    try testing.expectEqualSlices(u8, &fast, &key);
    const other = recoverPublicKey(&hash, r, s, 0).?;
    try testing.expect(!std.mem.eql(u8, &other, &key));
    try testing.expectEqualSlices(u8, &(try curve.recoverPubkeyPrecompile(&hash, r, s, 0)), &other);

    // The recovered key verifies the signature it came from.
    const point = Point{
        .x = std.mem.readInt(u256, key[0..32], .big),
        .y = std.mem.readInt(u256, key[32..64], .big),
        .infinity = false,
    };
    try testing.expect(verify(point, &hash, r, s));
    try testing.expect(!verify(point, &hash, r, s ^ 1));
}

test "recoverPublicKey rejects out-of-range scalars and handles x = r + n ids" {
    const hash: [32]u8 = @splat(0x11);
    try testing.expect(recoverPublicKey(&hash, 0, 1, 0) == null);
    try testing.expect(recoverPublicKey(&hash, 1, 0, 0) == null);
    try testing.expect(recoverPublicKey(&hash, N, 1, 0) == null);
    try testing.expect(recoverPublicKey(&hash, 1, N, 0) == null);
    try testing.expect(recoverPublicKey(&hash, 1, 1, 4) == null);
    // Ids 2 and 3 need r < p - n.
    try testing.expect(recoverPublicKey(&hash, P - N, 1, 2) == null);
    // Small r with id 2 or 3 uses x = r + n; whenever a key comes back it lies on the curve.
    var r: u256 = 1;
    var found: usize = 0;
    while (r < 40) : (r += 1) {
        for ([_]u8{ 2, 3 }) |id| {
            const key = recoverPublicKey(&hash, r, 7, id) orelse continue;
            const point = Point{
                .x = std.mem.readInt(u256, key[0..32], .big),
                .y = std.mem.readInt(u256, key[32..64], .big),
                .infinity = false,
            };
            try testing.expect(point.isOnCurve());
            found += 1;
        }
    }
    try testing.expect(found > 0);
}

test "parseCompressed accepts the generator and rejects bad prefixes and off-curve x" {
    var gen: [33]u8 = undefined;
    gen[0] = 0x02;
    std.mem.writeInt(u256, gen[1..33], curve.SECP256K1_GX, .big);
    const point = parseCompressed(&gen).?;
    try testing.expectEqual(curve.SECP256K1_GY, point.y);
    gen[0] = 0x03;
    try testing.expectEqual(P - curve.SECP256K1_GY, parseCompressed(&gen).?.y);
    gen[0] = 0x04;
    try testing.expect(parseCompressed(&gen) == null);
    var bad: [33]u8 = @splat(0xff);
    bad[0] = 0x02;
    try testing.expect(parseCompressed(&bad) == null);
    // x = 5 is not on secp256k1 (5^3 + 7 = 132 is a non-residue).
    var off: [33]u8 = @splat(0);
    off[0] = 0x02;
    off[32] = 5;
    try testing.expect(parseCompressed(&off) == null);
}
