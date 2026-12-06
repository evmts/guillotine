//! `PubKeySecp256k1.VerifyBytes` from bnb-chain/tendermint v0.31.17 (btcec/v2, decred v4).
//!
//! The signature is 64 bytes `R || S`; R and S must be in [1, N-1] and S <= N/2 (low-S).
//! The key is a SEC1 compressed (02/03), uncompressed (04) or hybrid (06/07) encoding.
//! The message is hashed with SHA-256 and verified with standard ECDSA; unlike Zig's
//! `Ecdsa.verify`, a hash that reduces to zero is not rejected.

const std = @import("std");

const Curve = std.crypto.ecc.Secp256k1;
const Scalar = Curve.scalar.Scalar;
const Sha256 = std.crypto.hash.sha2.Sha256;

const half_order: u256 = Curve.scalar.field_order / 2;

/// btcec/v2 `ParsePubKey`.
fn parsePubKey(key: []const u8) ?Curve {
    if (key.len == 33) {
        if (key[0] != 2 and key[0] != 3) return null;
        return Curve.fromSec1(key) catch return null;
    }
    if (key.len != 65) return null;
    switch (key[0]) {
        4 => return Curve.fromSec1(key) catch return null,
        6, 7 => {
            if ((key[64] & 1) != (key[0] & 1)) return null;
            var sec1: [65]u8 = key[0..65].*;
            sec1[0] = 4;
            return Curve.fromSec1(&sec1) catch return null;
        },
        else => return null,
    }
}

/// `PubKeySecp256k1.VerifyBytes(msg, sig)`.
pub fn verify(key: []const u8, msg: []const u8, sig: []const u8) bool {
    if (sig.len != 64) return false;
    const point = parsePubKey(key) orelse return false;
    const r = Scalar.fromBytes(sig[0..32].*, .big) catch return false;
    const s = Scalar.fromBytes(sig[32..64].*, .big) catch return false;
    if (r.isZero() or s.isZero()) return false;
    if (std.mem.readInt(u256, sig[32..64], .big) > half_order) return false;
    var digest: [32]u8 = undefined;
    Sha256.hash(msg, &digest, .{});
    var wide: [48]u8 = @splat(0);
    @memcpy(wide[16..], &digest);
    const e = Scalar.fromBytes48(wide, .big);
    const s_inv = s.invert();
    const u_1 = e.mul(s_inv).toBytes(.little);
    const u_2 = r.mul(s_inv).toBytes(.little);
    const v = Curve.mulDoubleBasePublic(Curve.basePoint, u_1, point, u_2, .little) catch |err| switch (err) {
        error.IdentityElement => return false,
    };
    const Fe = Curve.Fe;
    const r_fe = Fe.fromBytes(r.toBytes(.little), .little) catch return false;
    if (v.x.equivalent(r_fe.mul(v.z))) return true;
    const n = Curve.scalar.field_order;
    if (r_fe.toInt() < Fe.field_order - n) {
        const n_fe = Fe.fromInt(n) catch return false;
        if (v.x.equivalent(r_fe.add(n_fe).mul(v.z))) return true;
    }
    return false;
}

test "secp256k1 verifies low-S signatures and rejects malleated ones" {
    const Ecdsa = std.crypto.sign.ecdsa.EcdsaSecp256k1Sha256;
    const kp = try Ecdsa.KeyPair.generateDeterministic(@as([32]u8, @splat(7)));
    const msg = "tendermint vote";
    var sig = (try kp.sign(msg, null)).toBytes();
    var s = std.mem.readInt(u256, sig[32..64], .big);
    if (s > half_order) {
        s = Curve.scalar.field_order - s;
        std.mem.writeInt(u256, sig[32..64], s, .big);
    }
    const compressed = kp.public_key.toCompressedSec1();
    const uncompressed = kp.public_key.toUncompressedSec1();
    try std.testing.expect(verify(&compressed, msg, &sig));
    try std.testing.expect(verify(&uncompressed, msg, &sig));
    var hybrid = uncompressed;
    hybrid[0] = 6 | (uncompressed[64] & 1);
    try std.testing.expect(verify(&hybrid, msg, &sig));
    hybrid[0] ^= 1;
    try std.testing.expect(!verify(&hybrid, msg, &sig));
    try std.testing.expect(!verify(&compressed, "other", &sig));
    var high = sig;
    std.mem.writeInt(u256, high[32..64], Curve.scalar.field_order - s, .big);
    try std.testing.expect(!verify(&compressed, msg, &high));
    try std.testing.expect(!verify(compressed[0..32], msg, &sig));
    try std.testing.expect(!verify(&compressed, msg, sig[0..63]));
    var zero_r = sig;
    @memset(zero_r[0..32], 0);
    try std.testing.expect(!verify(&compressed, msg, &zero_r));
}
