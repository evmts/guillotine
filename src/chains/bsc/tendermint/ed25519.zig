//! Ed25519 verification with Go `crypto/ed25519` (`golang.org/x/crypto/ed25519`) semantics.
//!
//! Go rejects a non-canonical `S` (>= L), decodes `A` accepting non-canonical encodings of
//! valid points (y >= p, and x = 0 with the sign bit set), computes R' = [S]B - [k]A with
//! k = SHA-512(R || A || M) mod L, and accepts iff `encode(R')` equals `sig[0..32]`.
//! There is no identity or small-order rejection. Zig's `std.crypto.sign.Ed25519` differs,
//! so this builds the check from `std.crypto.ecc.Edwards25519` primitives.

const std = @import("std");

const Edwards25519 = std.crypto.ecc.Edwards25519;
const scalar = Edwards25519.scalar;
const Sha512 = std.crypto.hash.sha2.Sha512;

/// Decode `A` like filippo.io/edwards25519 `Point.SetBytes`.
fn decodePoint(bytes: [32]u8) ?Edwards25519 {
    if (Edwards25519.fromBytes(bytes)) |p| {
        return p;
    } else |err| switch (err) {
        error.InvalidEncoding => {
            // Zig rejects x = 0 with the sign bit set; Go accepts it as x = 0.
            var cleared = bytes;
            cleared[31] &= 0x7f;
            const p = Edwards25519.fromBytes(cleared) catch return null;
            if (!p.x.isZero()) return null;
            return p;
        },
    }
}

/// Variable-time double-and-add, valid for any point including small-order ones.
fn mulVartime(p: Edwards25519, s: [32]u8) Edwards25519 {
    var q = Edwards25519.identityElement;
    var i: usize = 256;
    while (i > 0) {
        i -= 1;
        q = q.dbl();
        if ((s[i / 8] >> @intCast(i % 8)) & 1 == 1) q = q.add(p);
    }
    return q;
}

/// Compute [s]B + [k]P.
fn doubleBase(s: [32]u8, p: Edwards25519, k: [32]u8) Edwards25519 {
    return Edwards25519.mulDoubleBasePublic(Edwards25519.basePoint, s, p, k) catch |err| switch (err) {
        // `P` generates a group of order dividing 4; Go still computes the sum.
        error.WeakPublicKey => mulVartime(Edwards25519.basePoint, s).add(mulVartime(p, k)),
    };
}

/// Go `ed25519.Verify(publicKey, message, sig)` for a 32-byte public key.
pub fn verify(public_key: [32]u8, msg: []const u8, sig: []const u8) bool {
    if (sig.len != 64) return false;
    const s: [32]u8 = sig[32..64].*;
    scalar.rejectNonCanonical(s) catch return false;
    const a = decodePoint(public_key) orelse return false;
    var h = Sha512.init(.{});
    h.update(sig[0..32]);
    h.update(&public_key);
    h.update(msg);
    var digest: [64]u8 = undefined;
    h.final(&digest);
    const k = scalar.reduce64(digest);
    const r = doubleBase(s, a.neg(), k);
    return std.mem.eql(u8, &r.toBytes(), sig[0..32]);
}

test "ed25519 accepts an RFC 8032 test vector" {
    var pk: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&pk, "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a");
    var sig: [64]u8 = undefined;
    _ = try std.fmt.hexToBytes(&sig, "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e06522490155" ++
        "5fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b");
    try std.testing.expect(verify(pk, "", &sig));
    var bad = sig;
    bad[0] ^= 1;
    try std.testing.expect(!verify(pk, "", &bad));
    try std.testing.expect(!verify(pk, "x", &sig));
    try std.testing.expect(!verify(pk, "", sig[0..63]));
}

test "ed25519 rejects non-canonical S like Go" {
    var pk: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&pk, "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a");
    var sig: [64]u8 = undefined;
    _ = try std.fmt.hexToBytes(&sig, "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e06522490155" ++
        "5fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b");
    // S + L is the same scalar mod L but non-canonical: Go rejects it.
    var s = std.mem.readInt(u256, sig[32..64], .little);
    s += 0x1000000000000000000000000000000014def9dea2f79cd65812631a5cf5d3ed;
    std.mem.writeInt(u256, sig[32..64], s, .little);
    try std.testing.expect(!verify(pk, "", &sig));
}

test "ed25519 accepts small-order and non-canonical keys like Go" {
    // A = identity, S = 0, R = identity: R' = [0]B - [k]O = O for every message.
    var identity = @as([32]u8, @splat(0));
    identity[0] = 1;
    const sig = identity ++ @as([32]u8, @splat(0));
    try std.testing.expect(verify(identity, "any message", &sig));
    // "-0": identity with the sign bit set decodes to the identity in Go.
    var neg_zero = identity;
    neg_zero[31] |= 0x80;
    try std.testing.expect(verify(neg_zero, "m", &sig));
    // y = p + 1 is a non-canonical encoding of the identity, accepted by Go.
    var y_noncanon = @as([32]u8, @splat(0xff));
    y_noncanon[0] = 0xee;
    y_noncanon[31] = 0x7f;
    try std.testing.expect(verify(y_noncanon, "m", &sig));
    // R must be the canonical encoding of R': the non-canonical identity never matches.
    const bad_r = y_noncanon ++ @as([32]u8, @splat(0));
    try std.testing.expect(!verify(identity, "m", &bad_r));
    // Order-2 point (0, -1): R' = -[k]A is O for even k and A for odd k.
    var order2 = @as([32]u8, @splat(0xff));
    order2[0] = 0xec;
    order2[31] = 0x7f;
    for ([_][32]u8{ identity, order2 }) |r| {
        var h = Sha512.init(.{});
        h.update(&r);
        h.update(&order2);
        h.update("m");
        var digest: [64]u8 = undefined;
        h.final(&digest);
        const odd = scalar.reduce64(digest)[0] & 1 == 1;
        const want = if (std.mem.eql(u8, &r, &identity)) !odd else odd;
        try std.testing.expectEqual(want, verify(order2, "m", &(r ++ @as([32]u8, @splat(0)))));
    }
    // A y with no matching x is rejected.
    var y: u8 = 2;
    while (true) : (y += 1) {
        var off = @as([32]u8, @splat(0));
        off[0] = y;
        if (Edwards25519.fromBytes(off)) |_| continue else |_| {
            try std.testing.expect(!verify(off, "m", &sig));
            break;
        }
    }
}
