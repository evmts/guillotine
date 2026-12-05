//! NIST FIPS-204 ML-DSA (Module-Lattice-Based Digital Signature Algorithm)
//!
//! Pure-Zig post-quantum digital signatures backed by Zig's `std.crypto.sign.mldsa`
//! across all three NIST security tiers:
//! - `MLDSA44` (NIST Category 2: pk 1312 B, sk 2560 B, sig 2420 B)
//! - `MLDSA65` (NIST Category 3: pk 1952 B, sk 4032 B, sig 3309 B)
//! - `MLDSA87` (NIST Category 5: pk 2592 B, sk 4896 B, sig 4627 B)
//!
//! Works identically on native x86_64/aarch64 and wasm32 targets with zero C dependencies.

const std = @import("std");
const mldsa_std = std.crypto.sign.mldsa;
const Keccak256 = std.crypto.hash.sha3.Keccak256;

pub const Error = error{
    InvalidPublicKey,
    InvalidSecretKey,
    InvalidSignature,
    ContextTooLong,
    VerificationFailed,
};

pub const Level = enum(u8) {
    mldsa44 = 44,
    mldsa65 = 65,
    mldsa87 = 87,
};

fn Scheme(comptime Impl: type) type {
    return struct {
        pub const public_key_length: usize = Impl.PublicKey.encoded_length;
        pub const secret_key_length: usize = Impl.SecretKey.encoded_length;
        pub const signature_length: usize = Impl.Signature.encoded_length;
        pub const seed_length: usize = Impl.seed_length;
        pub const noise_length: usize = Impl.noise_length;

        pub const KeyPair = struct {
            public_key: [public_key_length]u8,
            secret_key: [secret_key_length]u8,
        };

        /// Deterministically derive an ML-DSA key pair from a 32-byte seed.
        pub fn keyGenFromSeed(seed: [seed_length]u8) KeyPair {
            const keys = Impl.newKeyFromSeed(&seed);
            return .{
                .public_key = keys.pk.toBytes(),
                .secret_key = keys.sk.toBytes(),
            };
        }

        /// Generate a random ML-DSA key pair using the provided `std.Io` CSPRNG.
        pub fn keyGen(io: std.Io) KeyPair {
            var seed: [seed_length]u8 = undefined;
            io.random(&seed);
            return keyGenFromSeed(seed);
        }

        /// Sign `message` with FIPS-204 domain-separated optional `context` (<= 255 bytes).
        /// Pass `noise = null` for deterministic FIPS-204 signing or 32 random bytes for hedged signing.
        pub fn sign(
            message: []const u8,
            secret_key: *const [secret_key_length]u8,
            context: []const u8,
            noise: ?[noise_length]u8,
        ) Error![signature_length]u8 {
            if (context.len > 255) return error.ContextTooLong;
            const sk = Impl.SecretKey.fromBytes(secret_key.*) catch return error.InvalidSecretKey;
            var signer = sk.signerWithContext(noise, context) catch return error.ContextTooLong;
            signer.update(message);
            return signer.finalize().toBytes();
        }

        /// Verify an ML-DSA signature against `message`, `public_key`, and FIPS-204 `context`.
        pub fn verify(
            signature: *const [signature_length]u8,
            message: []const u8,
            public_key: *const [public_key_length]u8,
            context: []const u8,
        ) bool {
            if (context.len > 255) return false;
            const pk = Impl.PublicKey.fromBytes(public_key.*) catch return false;
            const sig = Impl.Signature.fromBytes(signature.*) catch return false;
            sig.verifyWithContext(message, pk, context) catch return false;
            return true;
        }

        /// Slice-based verify helper for precompiles and FFI callers.
        pub fn verifySlices(
            signature: []const u8,
            message: []const u8,
            public_key: []const u8,
            context: []const u8,
        ) bool {
            if (signature.len != signature_length or public_key.len != public_key_length) return false;
            return verify(signature[0..signature_length], message, public_key[0..public_key_length], context);
        }

        /// Derive a 20-byte Ethereum address as `Keccak256(public_key)[12..32]`.
        pub fn deriveAddress(public_key: *const [public_key_length]u8) [20]u8 {
            var digest: [32]u8 = undefined;
            Keccak256.hash(public_key, &digest, .{});
            return digest[12..32].*;
        }
    };
}

pub const MLDSA44 = Scheme(mldsa_std.MLDSA44);
pub const MLDSA65 = Scheme(mldsa_std.MLDSA65);
pub const MLDSA87 = Scheme(mldsa_std.MLDSA87);

test "ML-DSA-44 deterministic keygen, sign, verify, and context isolation" {
    const testing = std.testing;
    const seed: [MLDSA44.seed_length]u8 = @splat(0x42);
    const kp = MLDSA44.keyGenFromSeed(seed);
    try testing.expectEqual(@as(usize, 1312), kp.public_key.len);
    try testing.expectEqual(@as(usize, 2560), kp.secret_key.len);

    const msg = "Authorize EIP-8141 post-quantum frame";
    const ctx = "ethereum-pq-v1";
    const sig = try MLDSA44.sign(msg, &kp.secret_key, ctx, null);
    try testing.expectEqual(@as(usize, 2420), sig.len);

    try testing.expect(MLDSA44.verify(&sig, msg, &kp.public_key, ctx));
    try testing.expect(!MLDSA44.verify(&sig, "tampered", &kp.public_key, ctx));
    try testing.expect(!MLDSA44.verify(&sig, msg, &kp.public_key, "wrong-ctx"));

    var flipped = sig;
    flipped[10] ^= 0x01;
    try testing.expect(!MLDSA44.verify(&flipped, msg, &kp.public_key, ctx));

    const addr1 = MLDSA44.deriveAddress(&kp.public_key);
    const addr2 = MLDSA44.deriveAddress(&kp.public_key);
    try testing.expectEqualSlices(u8, &addr1, &addr2);

    // Cross-language vector verified against @noble/post-quantum ML-DSA-44 (voltaire-ts)
    const expected_pk_prefix = [_]u8{
        0xdf, 0xab, 0x41, 0x58, 0xc8, 0x95, 0x2a, 0x54, 0xf8, 0xbd, 0x01, 0x9a, 0xe3, 0xcc, 0xba, 0x70,
        0x1b, 0xd8, 0xf0, 0xba, 0xf7, 0x8e, 0x30, 0x8d, 0x71, 0xc2, 0xb6, 0xa7, 0xf9, 0x5a, 0x70, 0x66,
    };
    const expected_sig_prefix = [_]u8{
        0x0c, 0xc3, 0x31, 0xfe, 0xa3, 0xa8, 0x39, 0x6e, 0xa1, 0x0d, 0x09, 0xa9, 0xa0, 0xe9, 0xd7, 0xee,
        0xaf, 0x5b, 0xe1, 0xb2, 0x88, 0xa8, 0xe5, 0xd6, 0x3e, 0x54, 0x01, 0x87, 0xb6, 0xa0, 0xee, 0xc3,
    };
    const expected_addr = [_]u8{
        0x93, 0x3e, 0xa8, 0x4f, 0xa7, 0xcb, 0xc1, 0x8a, 0xad, 0x1f,
        0x50, 0x06, 0xca, 0x7b, 0x11, 0xf0, 0xcb, 0x6a, 0x33, 0x57,
    };
    try testing.expectEqualSlices(u8, &expected_pk_prefix, kp.public_key[0..32]);
    try testing.expectEqualSlices(u8, &expected_sig_prefix, sig[0..32]);
    try testing.expectEqualSlices(u8, &expected_addr, &addr1);
}

test "ML-DSA-65 and ML-DSA-87 roundtrip" {
    const testing = std.testing;
    const seed65: [MLDSA65.seed_length]u8 = @splat(0x65);
    const kp65 = MLDSA65.keyGenFromSeed(seed65);
    try testing.expectEqual(@as(usize, 1952), kp65.public_key.len);
    const sig65 = try MLDSA65.sign("ml-dsa-65", &kp65.secret_key, "", null);
    try testing.expectEqual(@as(usize, 3309), sig65.len);
    try testing.expect(MLDSA65.verify(&sig65, "ml-dsa-65", &kp65.public_key, ""));

    const seed87: [MLDSA87.seed_length]u8 = @splat(0x87);
    const kp87 = MLDSA87.keyGenFromSeed(seed87);
    try testing.expectEqual(@as(usize, 2592), kp87.public_key.len);
    const sig87 = try MLDSA87.sign("ml-dsa-87", &kp87.secret_key, "", null);
    try testing.expectEqual(@as(usize, 4627), sig87.len);
    try testing.expect(MLDSA87.verify(&sig87, "ml-dsa-87", &kp87.public_key, ""));
}

test "ML-DSA rejects context > 255 bytes" {
    const testing = std.testing;
    const kp = MLDSA44.keyGenFromSeed(@splat(0x01));
    const long_ctx: [256]u8 = @splat('a');
    try testing.expectError(error.ContextTooLong, MLDSA44.sign("msg", &kp.secret_key, &long_ctx, null));
}
