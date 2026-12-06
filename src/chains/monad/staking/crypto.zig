//! Key and signature checks for `addValidator`.
//!
//! Mirrors `category/execution/monad/staking/util/secp256k1.{hpp,cpp}` (libsecp256k1)
//! and `util/bls.{hpp,cpp}` (blst, min-pk: pubkey in G1, signature in G2).
//!
//! secp256k1 reproduces libsecp256k1 exactly:
//! - `secp256k1_ec_pubkey_parse` (33 bytes): prefix 0x02/0x03, x < p, x on the curve.
//! - `secp256k1_ecdsa_signature_parse_compact`: fails iff r >= n or s >= n.
//! - `secp256k1_ecdsa_verify` over `blake3(message)`: fails for high-S (s > n/2), r == 0,
//!   s == 0, or a point mismatch. The digest is reduced mod n and may be zero.
//! BLS uses the blst C library linked through the `crypto` module.

const std = @import("std");
const crypto_module = @import("crypto");
const Address = @import("voltaire").Address;

const Secp256k1 = std.crypto.ecc.Secp256k1;
const Scalar = Secp256k1.scalar.Scalar;

comptime {
    // blst is linked into every binary that links the `crypto` module.
    _ = crypto_module;
}

/// secp256k1 group order n.
const ORDER: u256 = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;
/// floor(n / 2): libsecp256k1 `secp256k1_scalar_is_high` threshold.
const HALF_ORDER: u256 = ORDER >> 1;

pub fn keccak256(data: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(data, &out, .{});
    return out;
}

/// `Secp256k1Pubkey`: a parsed compressed public key.
pub const SecpPubkey = struct {
    point: Secp256k1,

    /// `null` when `secp256k1_ec_pubkey_parse` would fail.
    pub fn parse(compressed: [33]u8) ?SecpPubkey {
        if (compressed[0] != 0x02 and compressed[0] != 0x03) return null;
        const point = Secp256k1.fromSec1(&compressed) catch |err| switch (err) {
            error.InvalidEncoding, error.NotSquare, error.NonCanonical => return null,
        };
        return .{ .point = point };
    }

    /// `serialize()` (`SECP256K1_EC_UNCOMPRESSED`): 0x04 || x || y.
    pub fn serializeUncompressed(self: SecpPubkey) [65]u8 {
        return self.point.toUncompressedSec1();
    }
};

/// `address_from_secpkey`: keccak256(x || y)[12..].
pub fn addressFromSecpKey(uncompressed: [65]u8) Address {
    const hash = keccak256(uncompressed[1..65]);
    return .{ .bytes = hash[12..32].* };
}

/// `Secp256k1Signature`: compact 64-byte (r || s) signature.
pub const SecpSignature = struct {
    r: u256,
    s: u256,

    /// `null` when `secp256k1_ecdsa_signature_parse_compact` would fail (r or s >= n).
    pub fn parse(compact: [64]u8) ?SecpSignature {
        const r = std.mem.readInt(u256, compact[0..32], .big);
        const s = std.mem.readInt(u256, compact[32..64], .big);
        if (r >= ORDER or s >= ORDER) return null;
        return .{ .r = r, .s = s };
    }

    /// `verify(pubkey, message)`: `secp256k1_ecdsa_verify(sig, blake3(message), pubkey)`.
    pub fn verify(self: SecpSignature, pubkey: SecpPubkey, message: []const u8) bool {
        var digest: [32]u8 = undefined;
        std.crypto.hash.Blake3.hash(message, &digest, .{});
        return self.verifyDigest(pubkey, digest);
    }

    /// `secp256k1_ecdsa_verify` on a 32-byte digest.
    pub fn verifyDigest(self: SecpSignature, pubkey: SecpPubkey, digest: [32]u8) bool {
        if (self.s > HALF_ORDER) return false;
        if (self.r == 0 or self.s == 0) return false;
        var r_bytes: [32]u8 = undefined;
        var s_bytes: [32]u8 = undefined;
        std.mem.writeInt(u256, &r_bytes, self.r, .big);
        std.mem.writeInt(u256, &s_bytes, self.s, .big);
        const r = Scalar.fromBytes(r_bytes, .big) catch |err| switch (err) {
            error.NonCanonical => return false,
        };
        const s = Scalar.fromBytes(s_bytes, .big) catch |err| switch (err) {
            error.NonCanonical => return false,
        };
        // `secp256k1_scalar_set_b32(&m, msghash32, NULL)`: reduce mod n.
        var wide: [48]u8 = @splat(0);
        wide[16..48].* = digest;
        const z = Scalar.fromBytes48(wide, .big);
        const s_inv = s.invert();
        const u1_bytes = z.mul(s_inv).toBytes(.little);
        const u2_bytes = r.mul(s_inv).toBytes(.little);
        const point = Secp256k1.mulDoubleBasePublic(
            Secp256k1.basePoint,
            u1_bytes,
            pubkey.point,
            u2_bytes,
            .little,
        ) catch |err| switch (err) {
            error.IdentityElement => return false,
        };
        return xMatchesR(point, self.r);
    }
};

/// Projective x-coordinate check of `secp256k1_ecdsa_sig_verify`: x == r, or
/// x == r + n when r + n < p.
fn xMatchesR(point: Secp256k1, r: u256) bool {
    const Fe = Secp256k1.Fe;
    var r_bytes: [32]u8 = undefined;
    std.mem.writeInt(u256, &r_bytes, r, .big);
    const r_fe = Fe.fromBytes(r_bytes, .big) catch |err| switch (err) {
        error.NonCanonical => return false,
    };
    if (point.x.equivalent(r_fe.mul(point.z))) return true;
    const p = Fe.field_order;
    if (r >= p - ORDER) return false;
    var rn_bytes: [32]u8 = undefined;
    std.mem.writeInt(u256, &rn_bytes, r + ORDER, .big);
    const rn_fe = Fe.fromBytes(rn_bytes, .big) catch |err| switch (err) {
        error.NonCanonical => return false,
    };
    return point.x.equivalent(rn_fe.mul(point.z));
}

/// blst `blst_fp` (6 x 64-bit limbs).
pub const blst_fp = extern struct { l: [6]u64 };
/// blst `blst_fp2`.
pub const blst_fp2 = extern struct { fp: [2]blst_fp };
/// blst `blst_p1_affine`: `{ blst_fp x, y; }`.
pub const blst_p1_affine = extern struct { x: blst_fp, y: blst_fp };
/// blst `blst_p2_affine`: `{ blst_fp2 x, y; }`.
pub const blst_p2_affine = extern struct { x: blst_fp2, y: blst_fp2 };

/// `BLST_SUCCESS`.
pub const BLST_SUCCESS: c_int = 0;

extern fn blst_p1_uncompress(out: *blst_p1_affine, in: *const [48]u8) c_int;
extern fn blst_p1_affine_in_g1(p: *const blst_p1_affine) bool;
extern fn blst_p1_affine_is_inf(p: *const blst_p1_affine) bool;
extern fn blst_p1_affine_serialize(out: *[96]u8, in: *const blst_p1_affine) void;
extern fn blst_p2_uncompress(out: *blst_p2_affine, in: *const [96]u8) c_int;
extern fn blst_p2_affine_in_g2(p: *const blst_p2_affine) bool;
extern fn blst_p2_affine_is_inf(p: *const blst_p2_affine) bool;
extern fn blst_core_verify_pk_in_g1(
    pk: *const blst_p1_affine,
    signature: *const blst_p2_affine,
    hash_or_encode: bool,
    msg: [*]const u8,
    msg_len: usize,
    dst: [*]const u8,
    dst_len: usize,
    aug: ?[*]const u8,
    aug_len: usize,
) c_int;

/// `BLS_SIGNATURE_DST`.
pub const BLS_SIGNATURE_DST = "BLS_SIG_BLS12381G2_XMD:SHA-256_SSWU_RO_POP_";

/// `BlsPubkey`: compressed G1 public key.
pub const BlsPubkey = struct {
    point: blst_p1_affine,

    /// `null` unless uncompress succeeds, the point is in G1 and not infinity.
    pub fn parse(compressed: [48]u8) ?BlsPubkey {
        var point: blst_p1_affine = undefined;
        if (blst_p1_uncompress(&point, &compressed) != BLST_SUCCESS) return null;
        if (!blst_p1_affine_in_g1(&point) or blst_p1_affine_is_inf(&point)) return null;
        return .{ .point = point };
    }

    /// `serialize()`: 96-byte uncompressed encoding.
    pub fn serialize(self: BlsPubkey) [96]u8 {
        var out: [96]u8 = undefined;
        blst_p1_affine_serialize(&out, &self.point);
        return out;
    }
};

/// `address_from_bls_key`: keccak256(serialized pubkey)[12..].
pub fn addressFromBlsKey(serialized: [96]u8) Address {
    const hash = keccak256(&serialized);
    return .{ .bytes = hash[12..32].* };
}

/// `BlsSignature`: compressed G2 signature.
pub const BlsSignature = struct {
    point: blst_p2_affine,

    /// `null` unless uncompress succeeds, the point is in G2 and not infinity.
    pub fn parse(compressed: [96]u8) ?BlsSignature {
        var point: blst_p2_affine = undefined;
        if (blst_p2_uncompress(&point, &compressed) != BLST_SUCCESS) return null;
        if (!blst_p2_affine_in_g2(&point) or blst_p2_affine_is_inf(&point)) return null;
        return .{ .point = point };
    }

    /// `verify(pubkey, message)`: hash-to-curve, no augmentation.
    pub fn verify(self: BlsSignature, pubkey: BlsPubkey, message: []const u8) bool {
        const rc = blst_core_verify_pk_in_g1(
            &pubkey.point,
            &self.point,
            true,
            message.ptr,
            message.len,
            BLS_SIGNATURE_DST.ptr,
            BLS_SIGNATURE_DST.len,
            null,
            0,
        );
        return rc == BLST_SUCCESS;
    }
};

const testing = std.testing;

test "Monad staking: secp parse rejects r or s >= n and verify rejects high-S" {
    var compact: [64]u8 = @splat(0);
    std.mem.writeInt(u256, compact[0..32], ORDER, .big);
    try testing.expect(SecpSignature.parse(compact) == null);
    std.mem.writeInt(u256, compact[0..32], 1, .big);
    std.mem.writeInt(u256, compact[32..64], ORDER - 1, .big);
    const high = SecpSignature.parse(compact) orelse return error.TestUnexpectedResult;
    var pk_bytes: [33]u8 = @splat(0);
    pk_bytes[0] = 0x02;
    pk_bytes[32] = 0x01;
    const pk = SecpPubkey.parse(pk_bytes) orelse return error.TestUnexpectedResult;
    try testing.expect(!high.verifyDigest(pk, @splat(1)));
    // x = p is non-canonical; prefix 0x04 is not a 33-byte encoding.
    var bad: [33]u8 = @splat(0xff);
    bad[0] = 0x02;
    try testing.expect(SecpPubkey.parse(bad) == null);
    pk_bytes[0] = 0x04;
    try testing.expect(SecpPubkey.parse(pk_bytes) == null);
    try testing.expect(BlsPubkey.parse(@splat(0)) == null);
    try testing.expect(BlsSignature.parse(@splat(0)) == null);
}
