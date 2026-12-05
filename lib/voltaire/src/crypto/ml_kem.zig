//! NIST FIPS-203 ML-KEM (Module-Lattice-Based Key-Encapsulation Mechanism)
//!
//! Pure-Zig post-quantum key encapsulation backed by Zig's `std.crypto.kem.ml_kem`:
//! - `MLKem512`  (NIST Category 1: pk 800 B, sk 1632 B, ct 768 B, ss 32 B)
//! - `MLKem768`  (NIST Category 3: pk 1184 B, sk 2400 B, ct 1088 B, ss 32 B)
//! - `MLKem1024` (NIST Category 5: pk 1568 B, sk 3168 B, ct 1568 B, ss 32 B)

const std = @import("std");
const ml_kem_std = std.crypto.kem.ml_kem;

pub const Error = error{
    NonCanonicalKey,
    DecapsulationFailed,
};

fn Scheme(comptime Impl: type) type {
    return struct {
        pub const public_key_length: usize = Impl.PublicKey.encoded_length;
        pub const secret_key_length: usize = Impl.SecretKey.encoded_length;
        pub const ciphertext_length: usize = Impl.ciphertext_length;
        pub const shared_secret_length: usize = Impl.shared_length;
        pub const seed_length: usize = Impl.seed_length;
        pub const encaps_seed_length: usize = Impl.encaps_seed_length;

        pub const KeyPair = struct {
            public_key: [public_key_length]u8,
            secret_key: [secret_key_length]u8,
        };

        pub const Encapsulation = struct {
            ciphertext: [ciphertext_length]u8,
            shared_secret: [shared_secret_length]u8,
        };

        /// Deterministically derive an ML-KEM key pair from a 64-byte seed `(d || z)`.
        pub fn keyGenFromSeed(seed: [seed_length]u8) Error!KeyPair {
            const kp = Impl.KeyPair.generateDeterministic(seed) catch return error.NonCanonicalKey;
            return .{
                .public_key = kp.public_key.toBytes(),
                .secret_key = kp.secret_key.toBytes(),
            };
        }

        /// Generate a random ML-KEM key pair using `std.Io`.
        pub fn keyGen(io: std.Io) KeyPair {
            const kp = Impl.KeyPair.generate(io);
            return .{
                .public_key = kp.public_key.toBytes(),
                .secret_key = kp.secret_key.toBytes(),
            };
        }

        /// Encapsulate a fresh shared secret to `public_key` using `std.Io`.
        pub fn encaps(public_key: *const [public_key_length]u8, io: std.Io) Error!Encapsulation {
            const pk = Impl.PublicKey.fromBytes(public_key) catch return error.NonCanonicalKey;
            const res = pk.encaps(io);
            return .{
                .ciphertext = res.ciphertext,
                .shared_secret = res.shared_secret,
            };
        }

        /// Deterministically encapsulate a shared secret using a 32-byte seed `m`.
        pub fn encapsDeterministic(
            public_key: *const [public_key_length]u8,
            seed: *const [encaps_seed_length]u8,
        ) Error!Encapsulation {
            const pk = Impl.PublicKey.fromBytes(public_key) catch return error.NonCanonicalKey;
            const res = pk.encapsDeterministic(seed);
            return .{
                .ciphertext = res.ciphertext,
                .shared_secret = res.shared_secret,
            };
        }

        /// Decapsulate `ciphertext` using `secret_key` (implicit rejection on tampered ct per FIPS-203).
        pub fn decaps(
            ciphertext: *const [ciphertext_length]u8,
            secret_key: *const [secret_key_length]u8,
        ) Error![shared_secret_length]u8 {
            const sk = Impl.SecretKey.fromBytes(secret_key) catch return error.NonCanonicalKey;
            return sk.decaps(ciphertext) catch return error.DecapsulationFailed;
        }
    };
}

pub const MLKem512 = Scheme(ml_kem_std.MLKem512);
pub const MLKem768 = Scheme(ml_kem_std.MLKem768);
pub const MLKem1024 = Scheme(ml_kem_std.MLKem1024);

test "ML-KEM-512, 768, 1024 deterministic encaps/decaps roundtrip" {
    const testing = std.testing;
    inline for (.{ MLKem512, MLKem768, MLKem1024 }) |Kem| {
        const seed: [Kem.seed_length]u8 = @splat(0x55);
        const kp = try Kem.keyGenFromSeed(seed);
        const m: [Kem.encaps_seed_length]u8 = @splat(0xAA);
        const enc = try Kem.encapsDeterministic(&kp.public_key, &m);
        const dec = try Kem.decaps(&enc.ciphertext, &kp.secret_key);
        try testing.expectEqualSlices(u8, &enc.shared_secret, &dec);

        var bad_ct = enc.ciphertext;
        bad_ct[0] ^= 0xff;
        const bad_dec = try Kem.decaps(&bad_ct, &kp.secret_key);
        try testing.expect(!std.mem.eql(u8, &enc.shared_secret, &bad_dec));
    }
}
