//! Ed25519 verification matching Go 1.25 `crypto/ed25519.Verify`, which
//! greenfield-cometbft v1.3.2 uses through `golang.org/x/crypto/ed25519`:
//! - A is decoded permissively (non-reduced y and x = 0 with the sign bit set
//!   are accepted; small-order keys are accepted).
//! - S must be canonical (S < L).
//! - k = SHA-512(R || A || M) mod L, R' = [S]B - [k]A, and the signature is
//!   valid iff the canonical encoding of R' equals the 32 signature bytes R
//!   (cofactorless; a non-canonical R never matches).
//! `std.crypto.sign.Ed25519` rejects identity/weak keys and x = 0 with the sign
//! bit set, so this module builds the check from Edwards25519 primitives.

const std = @import("std");

const Edwards25519 = std.crypto.ecc.Edwards25519;
const Fe = Edwards25519.Fe;
const Sha512 = std.crypto.hash.sha2.Sha512;

/// Signature rejected.
pub const Error = error{InvalidSignature};

/// Decode a point like Go `edwards25519.Point.SetBytes`.
pub fn decodePoint(s: [32]u8) Error!Edwards25519 {
    const z = Fe.one;
    const y = Fe.fromBytes(s);
    var u = y.sq();
    var v = u.mul(Fe.edwards25519d);
    u = u.sub(z);
    v = v.add(z);
    var x = u.mul(v).pow2523().mul(u);
    const vxx = x.sq().mul(v);
    const has_m_root = vxx.sub(u).isZero();
    const has_p_root = vxx.add(u).isZero();
    if (!has_m_root and !has_p_root) return error.InvalidSignature;
    x.cMov(x.mul(Fe.sqrtm1), 1 - @as(u64, @intFromBool(has_m_root)));
    x.cMov(x.neg(), @as(u64, @intFromBool(x.isNegative())) ^ @as(u64, s[31] >> 7));
    return .{ .x = x, .y = y, .z = z, .t = x.mul(y) };
}

fn bit(s: [32]u8, i: usize) bool {
    return (s[i >> 3] >> @as(u3, @truncate(i))) & 1 == 1;
}

/// Variable-time [a]P + [b]Q with complete formulas (no identity rejection).
fn doubleScalarMul(p: Edwards25519, a: [32]u8, q: Edwards25519, b: [32]u8) Edwards25519 {
    const pq = p.add(q);
    var acc = Edwards25519.identityElement;
    var i: usize = 256;
    while (i > 0) {
        i -= 1;
        acc = acc.dbl();
        const bit_a = bit(a, i);
        const bit_b = bit(b, i);
        if (bit_a and bit_b) {
            acc = acc.add(pq);
        } else if (bit_a) {
            acc = acc.add(p);
        } else if (bit_b) {
            acc = acc.add(q);
        }
    }
    return acc;
}

/// Verify `sig` over `msg` with the 32-byte public key `pub_key` (Go semantics).
pub fn verify(pub_key: *const [32]u8, msg: []const u8, sig: []const u8) Error!void {
    const a = try decodePoint(pub_key.*);
    if (sig.len != 64) return error.InvalidSignature;
    const r_bytes = sig[0..32].*;
    const s_bytes = sig[32..64].*;
    Edwards25519.scalar.rejectNonCanonical(s_bytes) catch return error.InvalidSignature;

    var h = Sha512.init(.{});
    h.update(&r_bytes);
    h.update(pub_key);
    h.update(msg);
    const k = Edwards25519.scalar.reduce64(h.finalResult());

    const r_check = doubleScalarMul(Edwards25519.basePoint, s_bytes, a.neg(), k);
    if (!std.mem.eql(u8, &r_check.toBytes(), &r_bytes)) return error.InvalidSignature;
}

const testing = std.testing;

fn hex32(s: []const u8) ![32]u8 {
    var out: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&out, s);
    return out;
}

test "ed25519 verifies RFC 8032 test 1 and rejects tampering" {
    const pk = try hex32("d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a");
    var sig: [64]u8 = undefined;
    _ = try std.fmt.hexToBytes(&sig, "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e06522490155" ++
        "5fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b");
    try verify(&pk, "", &sig);

    var bad = sig;
    bad[0] ^= 1;
    try testing.expectError(error.InvalidSignature, verify(&pk, "", &bad));
    try testing.expectError(error.InvalidSignature, verify(&pk, "x", &sig));
    try testing.expectError(error.InvalidSignature, verify(&pk, "", sig[0..63]));
}

test "ed25519 rejects non-canonical S like Go (S + L)" {
    const pk = try hex32("d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a");
    var sig: [64]u8 = undefined;
    _ = try std.fmt.hexToBytes(&sig, "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e06522490155" ++
        "5fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b");
    const l_bytes = try hex32("edd3f55c1a631258d69cf7a2def9de1400000000000000000000000000000010");
    var s = std.mem.readInt(u256, sig[32..64], .little);
    s += std.mem.readInt(u256, &l_bytes, .little);
    std.mem.writeInt(u256, sig[32..64], s, .little);
    try testing.expectError(error.InvalidSignature, verify(&pk, "", &sig));
}

test "ed25519 accepts identity key and x=0 sign-bit key like Go, unlike std" {
    // A = identity, R = identity, S = 0: [0]B - [k]O = O, encoded 01 00..00 == R.
    var identity: [32]u8 = @splat(0);
    identity[0] = 1;
    var sig: [64]u8 = @splat(0);
    sig[0] = 1;
    try verify(&identity, "any message", &sig);

    // Same point encoded with the sign bit set (x = 0, "negative zero").
    var neg_zero = identity;
    neg_zero[31] |= 0x80;
    _ = try decodePoint(neg_zero);
    try testing.expectError(error.InvalidEncoding, Edwards25519.fromBytes(neg_zero));
    try verify(&neg_zero, "any message", &sig);

    // Non-reduced y = p + 1 also decodes to the identity.
    const p_plus_one = try hex32("eeffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f");
    try verify(&p_plus_one, "m", &sig);

    // R must be the canonical encoding: non-reduced identity R is rejected.
    var sig_noncanonical_r = sig;
    sig_noncanonical_r[0..32].* = p_plus_one;
    try testing.expectError(error.InvalidSignature, verify(&identity, "m", &sig_noncanonical_r));
}

test "ed25519 rejects undecodable public key" {
    // y = 2 is not on the curve.
    var pk: [32]u8 = @splat(0);
    pk[0] = 2;
    const sig: [64]u8 = @splat(0);
    try testing.expectError(error.InvalidSignature, verify(&pk, "", &sig));
}
