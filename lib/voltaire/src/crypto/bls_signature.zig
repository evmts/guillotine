//! Ethereum consensus BLS signatures on `blst` (min-pk: 48-byte compressed G1
//! public keys, 96-byte compressed G2 signatures, proof-of-possession scheme).
//!
//! The accept/reject rules follow `prysmaticlabs/prysm` `crypto/bls/blst`, which
//! BSC's `blsSignatureVerify` precompile (`0x66`) calls:
//!
//! | Step                    | Rule                                                        |
//! | ----------------------- | ----------------------------------------------------------- |
//! | `PublicKey.fromBytes`   | valid compressed G1 point, not infinity, in the G1 subgroup |
//! | `Signature.fromBytes`   | valid compressed G2 point in the G2 subgroup (infinity ok)  |
//! | `verify`                | `blst` CoreVerify with `DST_POP`                            |
//! | `fastAggregateVerify`   | sum the keys, reject an infinite sum, then CoreVerify       |
//!
//! Inputs are public, so nothing here needs to run in constant time.
const std = @import("std");
const blst = @import("c_kzg").blst;

/// Domain separation tag of the Ethereum proof-of-possession ciphersuite.
pub const DST_POP = "BLS_SIG_BLS12381G2_XMD:SHA-256_SSWU_RO_POP_";
/// Compressed G1 public key length in bytes.
pub const PUBLIC_KEY_LENGTH = 48;
/// Compressed G2 signature length in bytes.
pub const SIGNATURE_LENGTH = 96;

pub const Error = error{ InvalidPublicKey, InvalidSignature };

/// Validated BLS public key (G1 affine point, never infinity, always in the subgroup).
pub const PublicKey = struct {
    point: blst.blst_p1_affine,

    /// Decompress and validate a 48-byte public key (`blst` `KeyValidate`).
    pub fn fromBytes(bytes: *const [PUBLIC_KEY_LENGTH]u8) Error!PublicKey {
        if (bytes[0] & 0x80 == 0) return error.InvalidPublicKey;
        var point: blst.blst_p1_affine = undefined;
        if (blst.blst_p1_uncompress(&point, bytes) != blst.BLST_SUCCESS) return error.InvalidPublicKey;
        if (blst.blst_p1_affine_is_inf(&point)) return error.InvalidPublicKey;
        if (!blst.blst_p1_affine_in_g1(&point)) return error.InvalidPublicKey;
        return .{ .point = point };
    }
};

/// Validated BLS signature (G2 affine point in the subgroup; may be infinity).
pub const Signature = struct {
    point: blst.blst_p2_affine,

    /// Decompress and group-check a 96-byte signature (`blst` `SigValidate(false)`).
    pub fn fromBytes(bytes: *const [SIGNATURE_LENGTH]u8) Error!Signature {
        if (bytes[0] & 0x80 == 0) return error.InvalidSignature;
        var point: blst.blst_p2_affine = undefined;
        if (blst.blst_p2_uncompress(&point, bytes) != blst.BLST_SUCCESS) return error.InvalidSignature;
        if (!blst.blst_p2_affine_in_g2(&point)) return error.InvalidSignature;
        return .{ .point = point };
    }

    /// Verify this signature over `msg` under one public key.
    pub fn verify(self: *const Signature, public_key: *const PublicKey, msg: []const u8) bool {
        return coreVerify(&public_key.point, &self.point, msg);
    }

    /// Verify this signature over `msg` under the sum of `public_keys`.
    /// Returns false for an empty key list and when the keys sum to infinity.
    pub fn fastAggregateVerify(self: *const Signature, public_keys: []const PublicKey, msg: []const u8) bool {
        if (public_keys.len == 0) return false;
        var sum: blst.blst_p1 = undefined;
        blst.blst_p1_from_affine(&sum, &public_keys[0].point);
        for (public_keys[1..]) |*key| {
            blst.blst_p1_add_or_double_affine(&sum, &sum, &key.point);
        }
        var aggregate: blst.blst_p1_affine = undefined;
        blst.blst_p1_to_affine(&aggregate, &sum);
        return coreVerify(&aggregate, &self.point, msg);
    }
};

fn coreVerify(public_key: *const blst.blst_p1_affine, signature: *const blst.blst_p2_affine, msg: []const u8) bool {
    const result = blst.blst_core_verify_pk_in_g1(
        public_key,
        signature,
        true,
        msg.ptr,
        msg.len,
        DST_POP.ptr,
        DST_POP.len,
        null,
        0,
    );
    return result == blst.BLST_SUCCESS;
}

/// BLS secret key for the proof-of-possession ciphersuite.
pub const SecretKey = struct {
    scalar: blst.blst_scalar,

    /// Derive a secret key from at least 32 bytes of seed material (IETF `KeyGen`).
    pub fn fromSeed(seed: *const [32]u8) SecretKey {
        var scalar: blst.blst_scalar = undefined;
        blst.blst_keygen(&scalar, seed, seed.len, null, 0);
        return .{ .scalar = scalar };
    }

    /// Compressed 48-byte public key of this secret key.
    pub fn publicKeyBytes(self: *const SecretKey) [PUBLIC_KEY_LENGTH]u8 {
        var point: blst.blst_p1 = undefined;
        blst.blst_sk_to_pk_in_g1(&point, &self.scalar);
        var out: [PUBLIC_KEY_LENGTH]u8 = undefined;
        blst.blst_p1_compress(&out, &point);
        return out;
    }

    /// Sign `msg`, returning the compressed 96-byte signature.
    pub fn sign(self: *const SecretKey, msg: []const u8) [SIGNATURE_LENGTH]u8 {
        var hash: blst.blst_p2 = undefined;
        blst.blst_hash_to_g2(&hash, msg.ptr, msg.len, DST_POP.ptr, DST_POP.len, null, 0);
        var point: blst.blst_p2 = undefined;
        blst.blst_sign_pk_in_g1(&point, &hash, &self.scalar);
        var out: [SIGNATURE_LENGTH]u8 = undefined;
        blst.blst_p2_compress(&out, &point);
        return out;
    }
};

/// Sum compressed signatures into one aggregate signature.
pub fn aggregateSignatures(signatures: []const [SIGNATURE_LENGTH]u8) Error![SIGNATURE_LENGTH]u8 {
    if (signatures.len == 0) return error.InvalidSignature;
    const first = try Signature.fromBytes(&signatures[0]);
    var sum: blst.blst_p2 = undefined;
    blst.blst_p2_from_affine(&sum, &first.point);
    for (signatures[1..]) |*bytes| {
        const next = try Signature.fromBytes(bytes);
        blst.blst_p2_add_or_double_affine(&sum, &sum, &next.point);
    }
    var out: [SIGNATURE_LENGTH]u8 = undefined;
    blst.blst_p2_compress(&out, &sum);
    return out;
}

const testing = std.testing;

// Ethereum consensus-spec BLS vector (`bls/verify`), plus keys signed in-test with `blst`.
const PK_1 = "a491d1b0ecd9bb917989f0e74f0dea0422eac4a873e5e2644f368dffb9a6e20fd6e10c1b77654d067c0618f6e5a7f79a";
const PK_2 = "b301803f8b5ac4a1133581fc676dfedc60d891dd5fa99028805e5ea5b08d3491af75d0707adab3b70c6a6a580217bf81";
const PK_3 = "b53d21a4cfd562c469cc81514d4ce5a6b577d8403d32a394dc265dd190b47fa9f829fdd7963afdf972e5e77854051f6f";
const MSG_AB = "abababababababababababababababababababababababababababababababab";
const SIG_PK1_AB = "91347bccf740d859038fcdcaf233eeceb2a436bcaaee9b2aa3bfb70efe29dfb2677562ccbea1c8e061fb9971b0753c24" ++
    "0622fab78489ce96768259fc01360346da5b9f579e5da0d941e4c6ba18a0e64906082375394f337fa1af2b7127b0d121";
fn hexArray(comptime n: usize, comptime hex: []const u8) [n]u8 {
    var out: [n]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, hex) catch @compileError("bad hex");
    return out;
}

test "BLS min-pk signature verifies the consensus-spec single-key vector" {
    const pk_bytes = comptime hexArray(48, PK_1);
    const sig_bytes = comptime hexArray(96, SIG_PK1_AB);
    const msg = comptime hexArray(32, MSG_AB);
    const pk = try PublicKey.fromBytes(&pk_bytes);
    const sig = try Signature.fromBytes(&sig_bytes);
    try testing.expect(sig.verify(&pk, &msg));

    var wrong_msg = msg;
    wrong_msg[0] ^= 1;
    try testing.expect(!sig.verify(&pk, &wrong_msg));

    const other_bytes = comptime hexArray(48, PK_2);
    const other = try PublicKey.fromBytes(&other_bytes);
    try testing.expect(!sig.verify(&other, &msg));
    try testing.expect(sig.fastAggregateVerify(&.{pk}, &msg));
    try testing.expect(!sig.fastAggregateVerify(&.{}, &msg));
    try testing.expect(!sig.fastAggregateVerify(&.{ pk, other }, &msg));
}

test "BLS decoding rejects infinity keys, uncompressed flags, and off-curve points" {
    var inf_pk: [48]u8 = @splat(0);
    inf_pk[0] = 0xc0;
    try testing.expectError(error.InvalidPublicKey, PublicKey.fromBytes(&inf_pk));
    const zero_pk: [48]u8 = @splat(0);
    try testing.expectError(error.InvalidPublicKey, PublicKey.fromBytes(&zero_pk));
    var bad_pk = comptime hexArray(48, PK_3);
    bad_pk[47] ^= 0xff;
    bad_pk[46] ^= 0x55;
    if (PublicKey.fromBytes(&bad_pk)) |key| {
        // A random x has a 50% chance of lying on the curve; it then fails the subgroup check
        // with overwhelming probability. If it decodes, it must at least differ from PK_3.
        const original = try PublicKey.fromBytes(&comptime hexArray(48, PK_3));
        try testing.expect(!std.meta.eql(key.point, original.point));
    } else |err| try testing.expectEqual(error.InvalidPublicKey, err);

    var inf_sig: [96]u8 = @splat(0);
    inf_sig[0] = 0xc0;
    const infinite = try Signature.fromBytes(&inf_sig);
    const pk = try PublicKey.fromBytes(&comptime hexArray(48, PK_1));
    const msg = comptime hexArray(32, MSG_AB);
    try testing.expect(!infinite.verify(&pk, &msg));
    const zero_sig: [96]u8 = @splat(0);
    try testing.expectError(error.InvalidSignature, Signature.fromBytes(&zero_sig));
}

test "BLS fastAggregateVerify accepts an aggregate of three signers and rejects a missing key" {
    const msg: [32]u8 = @splat(0x5a);
    var public_keys: [3]PublicKey = undefined;
    var signatures: [3][SIGNATURE_LENGTH]u8 = undefined;
    for (0..3) |i| {
        const seed: [32]u8 = @splat(@intCast(i + 1));
        const secret = SecretKey.fromSeed(&seed);
        public_keys[i] = try PublicKey.fromBytes(&secret.publicKeyBytes());
        signatures[i] = secret.sign(&msg);
        const single = try Signature.fromBytes(&signatures[i]);
        try testing.expect(single.verify(&public_keys[i], &msg));
    }
    const aggregate = try Signature.fromBytes(&try aggregateSignatures(&signatures));
    try testing.expect(aggregate.fastAggregateVerify(&public_keys, &msg));
    try testing.expect(!aggregate.fastAggregateVerify(public_keys[0..2], &msg));
    try testing.expect(!aggregate.verify(&public_keys[0], &msg));
    try testing.expectError(error.InvalidSignature, aggregateSignatures(&.{}));
}
