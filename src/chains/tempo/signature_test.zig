//! Unit tests and signing helpers for Tempo signatures.

const std = @import("std");
const primitives = @import("voltaire");
const signature = @import("signature.zig");

const testing = std.testing;
const Address = primitives.Address;
const Keccak256 = std.crypto.hash.sha3.Keccak256;
const Sha256 = std.crypto.hash.sha2.Sha256;
const K1 = std.crypto.sign.ecdsa.EcdsaSecp256k1Sha256;
const R1 = std.crypto.sign.ecdsa.EcdsaP256Sha256;

const SECP256K1_N: u256 = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;
const P256_N: u256 = 0xFFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551;

fn addressOf(uncompressed: [65]u8) Address {
    var hash: [32]u8 = undefined;
    Keccak256.hash(uncompressed[1..], &hash, .{});
    var out: Address = undefined;
    @memcpy(&out.bytes, hash[12..]);
    return out;
}

fn lowS(s: [32]u8, order: u256) [32]u8 {
    const value = std.mem.readInt(u256, &s, .big);
    var out: [32]u8 = undefined;
    std.mem.writeInt(u256, &out, if (value > order / 2) order - value else value, .big);
    return out;
}

pub const Secp256k1Signer = struct {
    key: K1.KeyPair,
    address: Address,

    pub fn init(seed: u8) !Secp256k1Signer {
        const key = try K1.KeyPair.generateDeterministic(@splat(seed));
        return .{ .key = key, .address = addressOf(key.public_key.toUncompressedSec1()) };
    }

    pub fn sign(self: Secp256k1Signer, hash: [32]u8) !signature.Secp256k1 {
        const raw = (try self.key.signPrehashed(hash, null)).toBytes();
        const s = lowS(raw[32..64].*, SECP256K1_N);
        var sig = signature.Secp256k1{
            .r = std.mem.readInt(u256, raw[0..32], .big),
            .s = std.mem.readInt(u256, &s, .big),
            .y_parity = 0,
        };
        const recovered = signature.recoverSecp256k1(sig, hash) catch null;
        if (recovered == null or !recovered.?.equals(self.address)) sig.y_parity = 1;
        return sig;
    }
};

pub const P256Signer = struct {
    key: R1.KeyPair,
    x: [32]u8,
    y: [32]u8,
    address: Address,

    pub fn init(seed: u8) !P256Signer {
        const key = try R1.KeyPair.generateDeterministic(@splat(seed));
        const point = key.public_key.toUncompressedSec1();
        return .{ .key = key, .x = point[1..33].*, .y = point[33..65].*, .address = addressOf(point) };
    }

    /// Sign `sha256(message)`.
    fn signMessage(self: P256Signer, message: []const u8) ![64]u8 {
        var raw = (try self.key.sign(message, null)).toBytes();
        raw[32..64].* = lowS(raw[32..64].*, P256_N);
        return raw;
    }

    pub fn sign(self: P256Signer, hash: [32]u8) !signature.P256 {
        const raw = try self.signMessage(&hash);
        return .{ .r = raw[0..32].*, .s = raw[32..64].*, .x = self.x, .y = self.y, .pre_hash = true };
    }

    /// Build WebAuthn data for `hash` into `buf` and sign it.
    pub fn signWebAuthn(self: P256Signer, hash: [32]u8, buf: *[256]u8) !signature.WebAuthn {
        var auth_data: [37]u8 = @splat(0x11);
        auth_data[32] = 0x05;
        var challenge: [43]u8 = undefined;
        _ = std.base64.url_safe_no_pad.Encoder.encode(&challenge, &hash);
        const json = try std.fmt.bufPrint(
            buf[37..],
            "{{\"type\":\"webauthn.get\",\"challenge\":\"{s}\",\"origin\":\"https://tempo.xyz\"}}",
            .{&challenge},
        );
        @memcpy(buf[0..37], &auth_data);
        var message: [69]u8 = undefined;
        @memcpy(message[0..37], &auth_data);
        Sha256.hash(json, message[37..69], .{});
        const raw = try self.signMessage(&message);
        return .{
            .data = buf[0 .. 37 + json.len],
            .r = raw[0..32].*,
            .s = raw[32..64].*,
            .x = self.x,
            .y = self.y,
        };
    }
};

test "secp256k1 recovery returns the signer and rejects high s and bad parity" {
    const signer = try Secp256k1Signer.init(7);
    const hash: [32]u8 = @splat(0x42);
    var sig = try signer.sign(hash);
    try testing.expect((try signature.recover(.{ .secp256k1 = sig }, hash)).equals(signer.address));
    try testing.expectEqual(@as(u64, 0), signature.verificationSurcharge(.{ .secp256k1 = sig }));

    const other: [32]u8 = @splat(0x43);
    const wrong = signature.recover(.{ .secp256k1 = sig }, other) catch null;
    try testing.expect(wrong == null or !wrong.?.equals(signer.address));

    sig.y_parity += 27;
    try testing.expect((try signature.recoverSecp256k1(sig, hash)).equals(signer.address));
    sig.y_parity = 2;
    try testing.expectError(error.InvalidSignature, signature.recoverSecp256k1(sig, hash));
    sig.y_parity = 0;
    sig.s = SECP256K1_N - sig.s;
    try testing.expectError(error.InvalidSignature, signature.recoverSecp256k1(sig, hash));
}

test "P256 signatures verify with pre-hash, derive keccak(x‖y) and reject high s" {
    const signer = try P256Signer.init(9);
    const hash: [32]u8 = @splat(0x55);
    var sig = try signer.sign(hash);
    try testing.expect((try signature.recover(.{ .p256 = sig }, hash)).equals(signer.address));
    try testing.expectEqual(@as(u64, 5_000), signature.verificationSurcharge(.{ .p256 = sig }));

    sig.pre_hash = false;
    try testing.expectError(error.InvalidSignature, signature.recover(.{ .p256 = sig }, hash));
    sig.pre_hash = true;
    var high: [32]u8 = undefined;
    std.mem.writeInt(u256, &high, P256_N - std.mem.readInt(u256, &sig.s, .big), .big);
    sig.s = high;
    try testing.expectError(error.InvalidSignature, signature.recover(.{ .p256 = sig }, hash));
}

test "WebAuthn verifies flags, type and challenge before the P256 signature" {
    const signer = try P256Signer.init(11);
    const hash: [32]u8 = @splat(0x66);
    var buf: [256]u8 = undefined;
    const sig = try signer.signWebAuthn(hash, &buf);
    try testing.expect((try signature.recover(.{ .webauthn = sig }, hash)).equals(signer.address));
    var tokens: u64 = 0;
    for (sig.data) |byte| tokens += if (byte == 0) 1 else 4;
    try testing.expectEqual(5_000 + tokens * 4, signature.verificationSurcharge(.{ .webauthn = sig }));

    // A different transaction hash fails the challenge check.
    const other: [32]u8 = @splat(0x67);
    try testing.expectError(error.InvalidWebAuthnData, signature.recover(.{ .webauthn = sig }, other));

    var copy: [256]u8 = undefined;
    @memcpy(copy[0..sig.data.len], sig.data);
    var bad = sig;
    bad.data = copy[0..sig.data.len];
    // Neither user-present nor user-verified.
    copy[32] = 0x00;
    try testing.expectError(error.InvalidWebAuthnData, signature.recover(.{ .webauthn = bad }, hash));
    // Attested credential data flag is refused.
    copy[32] = 0x45;
    try testing.expectError(error.InvalidWebAuthnData, signature.recover(.{ .webauthn = bad }, hash));
    // Valid flags but a different authenticatorData byte: the signature no longer matches.
    copy[32] = 0x05;
    copy[0] ^= 0xff;
    try testing.expectError(error.InvalidSignature, signature.recover(.{ .webauthn = bad }, hash));
    // "webauthn.create" is not an assertion.
    copy[0] ^= 0xff;
    const at = std.mem.indexOf(u8, copy[0..sig.data.len], "webauthn.get").?;
    @memcpy(copy[at .. at + 12], "webauthn.set");
    try testing.expectError(error.InvalidWebAuthnData, signature.recover(.{ .webauthn = bad }, hash));
    bad.data = copy[0..40];
    try testing.expectError(error.InvalidWebAuthnData, signature.recover(.{ .webauthn = bad }, hash));
}
