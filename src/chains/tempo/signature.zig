//! Tempo transaction signatures: secp256k1, P256 (passkey) and WebAuthn.
//!
//! Mirrors `tempoxyz/tempo` `crates/primitives/src/transaction/tt_signature.rs` and
//! `crates/primitives/src/crypto/{p256,webauthn}.rs`.
//! - secp256k1: 65 bytes `r ‖ s ‖ v`; the signer is the recovered address.
//! - P256: `0x01 ‖ r ‖ s ‖ x ‖ y ‖ pre_hash`; high `s` is rejected; the signer is
//!   `keccak256(x ‖ y)[12..]`. With `pre_hash` the digest is `sha256(hash)`.
//! - WebAuthn: `0x02 ‖ authenticatorData(37) ‖ clientDataJSON ‖ r ‖ s ‖ x ‖ y`; the
//!   digest is `sha256(authenticatorData ‖ sha256(clientDataJSON))`.
//! Keychain signatures (`0x03`, `0x04`) are not modeled.

const std = @import("std");
const primitives = @import("voltaire");
const precompiles = @import("precompiles");
const crypto = @import("crypto");

pub const Address = primitives.Address;
const Keccak256 = std.crypto.hash.sha3.Keccak256;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const SECP256K1_VERIFY_GAS: u64 = 3_000;
pub const P256_VERIFY_GAS: u64 = 8_000;
pub const WEBAUTHN_VERIFY_GAS: u64 = 8_000;
/// `MAX_WEBAUTHN_SIGNATURE_LENGTH`: payload bytes after the type byte.
pub const WEBAUTHN_MAX_PAYLOAD: usize = 2_048;
pub const WEBAUTHN_MIN_PAYLOAD: usize = 128;
pub const AUTHENTICATOR_DATA_LEN: usize = 37;
/// Half the P-256 group order; a larger `s` is malleable and rejected.
pub const P256N_HALF: u256 = 0x7FFFFFFF800000007FFFFFFFFFFFFFFFDE737D56D38BCF4279DCE5617E3192A8;
const SECP256K1_N_HALF: u256 = 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0;

const FLAG_UP: u8 = 0x01;
const FLAG_UV: u8 = 0x04;
const FLAG_AT: u8 = 0x40;
const FLAG_ED: u8 = 0x80;

pub const Secp256k1 = struct {
    r: u256,
    s: u256,
    /// Recovery id: 0 or 1 (27 and 28 are accepted too).
    y_parity: u8,
};

pub const P256 = struct {
    r: [32]u8,
    s: [32]u8,
    x: [32]u8,
    y: [32]u8,
    pre_hash: bool = false,
};

pub const WebAuthn = struct {
    /// `authenticatorData(37) ‖ clientDataJSON`.
    data: []const u8,
    r: [32]u8,
    s: [32]u8,
    x: [32]u8,
    y: [32]u8,
};

pub const Signature = union(enum) {
    secp256k1: Secp256k1,
    p256: P256,
    webauthn: WebAuthn,
};

pub const Error = error{ InvalidSignature, InvalidWebAuthnData };

/// Intrinsic gas a signature adds beyond the secp256k1 baseline already in the
/// 21,000 base: 5,000 for P256, plus calldata pricing of the WebAuthn data.
pub fn verificationSurcharge(sig: Signature) u64 {
    return switch (sig) {
        .secp256k1 => 0,
        .p256 => P256_VERIFY_GAS - SECP256K1_VERIFY_GAS,
        .webauthn => |w| blk: {
            var tokens: u64 = 0;
            for (w.data) |byte| tokens += if (byte == 0) 1 else 4;
            break :blk WEBAUTHN_VERIFY_GAS - SECP256K1_VERIFY_GAS + tokens * 4;
        },
    };
}

fn keccakAddress(public_key: []const u8) Address {
    var hash: [32]u8 = undefined;
    Keccak256.hash(public_key, &hash, .{});
    var out: Address = undefined;
    @memcpy(&out.bytes, hash[12..32]);
    return out;
}

/// Recover the secp256k1 signer of `hash`. Rejects `s` above half the group order.
pub fn recoverSecp256k1(sig: Secp256k1, hash: [32]u8) Error!Address {
    if (sig.s > SECP256K1_N_HALF) return error.InvalidSignature;
    const parity: u1 = switch (sig.y_parity) {
        0, 27 => 0,
        1, 28 => 1,
        else => return error.InvalidSignature,
    };
    const public_key = crypto.secp256k1.recoverPubkeyPrecompile(&hash, sig.r, sig.s, parity) catch
        return error.InvalidSignature;
    return keccakAddress(&public_key);
}

fn verifyP256(digest: [32]u8, r: [32]u8, s: [32]u8, x: [32]u8, y: [32]u8) Error!Address {
    if (std.mem.readInt(u256, &s, .big) > P256N_HALF) return error.InvalidSignature;
    if (!precompiles.p256verify.verify(&digest, &r, &s, &x, &y)) return error.InvalidSignature;
    var public_key: [64]u8 = undefined;
    @memcpy(public_key[0..32], &x);
    @memcpy(public_key[32..64], &y);
    return keccakAddress(&public_key);
}

const ClientData = struct {
    type: []const u8,
    challenge: []const u8,
};

fn borrowed(slice: []const u8, input: []const u8) bool {
    const start = @intFromPtr(slice.ptr);
    const base = @intFromPtr(input.ptr);
    return start >= base and start + slice.len <= base + input.len;
}

/// `verify_webauthn_data_internal`: check flags, `type` and `challenge`, and return
/// the digest the authenticator signed.
fn webauthnDigest(data: []const u8, hash: [32]u8) Error![32]u8 {
    if (data.len < AUTHENTICATOR_DATA_LEN + 32) return error.InvalidWebAuthnData;
    const flags = data[32];
    if (flags & (FLAG_UP | FLAG_UV) == 0) return error.InvalidWebAuthnData;
    if (flags & (FLAG_AT | FLAG_ED) != 0) return error.InvalidWebAuthnData;
    const auth_data = data[0..AUTHENTICATOR_DATA_LEN];
    const client_json = data[AUTHENTICATOR_DATA_LEN..];

    // serde borrows both fields, so any escape sequence or duplicate key is an error.
    var scratch: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&scratch);
    const parsed = std.json.parseFromSliceLeaky(ClientData, fba.allocator(), client_json, .{
        .ignore_unknown_fields = true,
        .duplicate_field_behavior = .@"error",
    }) catch return error.InvalidWebAuthnData;
    if (!borrowed(parsed.type, client_json) or !borrowed(parsed.challenge, client_json)) {
        return error.InvalidWebAuthnData;
    }
    if (!std.mem.eql(u8, parsed.type, "webauthn.get")) return error.InvalidWebAuthnData;
    var challenge: [43]u8 = undefined;
    const expected = std.base64.url_safe_no_pad.Encoder.encode(&challenge, &hash);
    if (!std.mem.eql(u8, parsed.challenge, expected)) return error.InvalidWebAuthnData;

    var client_hash: [32]u8 = undefined;
    Sha256.hash(client_json, &client_hash, .{});
    var hasher = Sha256.init(.{});
    hasher.update(auth_data);
    hasher.update(&client_hash);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return digest;
}

/// Verify `sig` over the transaction signing `hash` and return the signer address.
pub fn recover(sig: Signature, hash: [32]u8) Error!Address {
    switch (sig) {
        .secp256k1 => |s| return recoverSecp256k1(s, hash),
        .p256 => |p| {
            var digest = hash;
            if (p.pre_hash) Sha256.hash(&hash, &digest, .{});
            return verifyP256(digest, p.r, p.s, p.x, p.y);
        },
        .webauthn => |w| {
            if (w.data.len + 128 < WEBAUTHN_MIN_PAYLOAD or w.data.len + 128 > WEBAUTHN_MAX_PAYLOAD) {
                return error.InvalidWebAuthnData;
            }
            const digest = try webauthnDigest(w.data, hash);
            return verifyP256(digest, w.r, w.s, w.x, w.y);
        },
    }
}

test {
    _ = @import("signature_test.zig");
}
