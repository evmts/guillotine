//! ECRECOVER and P256VERIFY against std.crypto.ecc and Zig integers.
const std = @import("std");
const h = @import("precompiles_harness.zig");
const Harness = h.Harness;
const Call = h.Call;
const K1 = std.crypto.ecc.Secp256k1;
const R1 = std.crypto.ecc.P256;

/// Arithmetic modulo the group order n of the curve C.
fn Mod(comptime C: type, comptime n: u256) type {
    return struct {
        const Scalar = C.scalar.Scalar;
        fn of(a: u256) Scalar {
            return Scalar.fromBytes(bytes(a % n), .big) catch Scalar.zero;
        }
        fn mul(a: u256, b: u256) u256 {
            return number(of(a).mul(of(b)).toBytes(.big));
        }
        fn add(a: u256, b: u256) u256 {
            return number(of(a).add(of(b)).toBytes(.big));
        }
        fn neg(a: u256) u256 {
            return (n - a % n) % n;
        }
        fn inv(a: u256) u256 {
            return number(of(a).invert().toBytes(.big));
        }
    };
}
const kn: u256 = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;
const kp: u256 = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEFFFFFC2F;
const rn: u256 = 0xffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551;
const rp: u256 = 0xffffffff00000001000000000000000000000000ffffffffffffffffffffffff;
const KN = Mod(K1, kn);
const RN = Mod(R1, rn);

fn bytes(x: u256) [32]u8 {
    var out: [32]u8 = undefined;
    std.mem.writeInt(u256, &out, x, .big);
    return out;
}
fn number(x: [32]u8) u256 {
    return std.mem.readInt(u256, &x, .big);
}
/// k P for any k, null for the point at infinity.
fn times(comptime C: type, comptime n: u256, p: C, k: u256) ?C {
    if (k % n == 0) return null;
    return C.mulPublic(p, bytes(k % n), .big) catch null;
}
fn sum(comptime C: type, a: ?C, b: ?C) ?C {
    const p = a orelse return b;
    const q = b orelse return p;
    const r = p.add(q);
    r.rejectIdentity() catch return null;
    return r;
}

/// The ECRECOVER output of a well-formed input, null when no key exists.
fn recover(z: u256, odd: bool, r: u256, s: u256) ?[32]u8 {
    if (r == 0 or s == 0 or r >= kn or s >= kn) return null;
    const x = K1.Fe.fromBytes(bytes(r), .big) catch return null;
    const y = K1.recoverY(x, odd) catch return null;
    const nonce = K1.fromAffineCoordinates(.{ .x = x, .y = y }) catch return null;
    const w = KN.inv(r);
    const left = times(K1, kn, K1.basePoint, KN.mul(KN.neg(z), w));
    const q = (sum(K1, left, times(K1, kn, nonce, KN.mul(s, w))) orelse return null).affineCoordinates();
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(&(q.x.toBytes(.big) ++ q.y.toBytes(.big)), &hash, .{});
    @memset(hash[0..12], 0);
    return hash;
}
fn recoverInput(arena: std.mem.Allocator, z: u256, v: u256, r: u256, s: u256) ![]const u8 {
    return arena.dupe(u8, &(bytes(z) ++ bytes(v) ++ bytes(r) ++ bytes(s)));
}

const Suite = h.Suite;
const mode: h.Mode = .{ .threads = 4096 };

fn addRecover(suite: *Suite, z: u256, v: u256, r: u256, s: u256) !void {
    const input = bytes(z) ++ bytes(v) ++ bytes(r) ++ bytes(s);
    const want: ?[32]u8 = if (v == 27 or v == 28) recover(z, v == 28, r, s) else null;
    const output: []const u8 = if (want) |*x| x else &.{};
    try suite.add(.{ .id = 1, .input = &input, .gas = 3000 }, .{ .gas = 3000, .output = output });
}

test "ECRECOVER of random signatures and random numbers" {
    var suite = try Suite.init();
    defer suite.deinit();
    var prng = std.Random.DefaultPrng.init(0x7365637031);
    const random = prng.random();
    for (0..1500) |i| {
        const d = random.int(u256) % (kn - 1) + 1;
        const k = random.int(u256) % (kn - 1) + 1;
        const z = if (i % 16 == 0) random.int(u2) else random.int(u256);
        const nonce = times(K1, kn, K1.basePoint, k).?.affineCoordinates();
        const r = number(nonce.x.toBytes(.big)) % kn;
        var s = KN.mul(KN.inv(k), KN.add(z % kn, KN.mul(r, d)));
        var v: u256 = 27 + @as(u256, @intFromBool(nonce.y.isOdd()));
        if (random.boolean()) {
            s = kn - s;
            v = 55 - v;
        }
        try addRecover(&suite, z, v, r, s);
        try addRecover(&suite, random.int(u256), 27 + @as(u256, random.int(u1)), random.int(u256), random.int(u256));
    }
    const keys = try suite.check(mode);
    try std.testing.expect(keys > 2000 and keys < 2600);
}

test "ECRECOVER of numbers at the borders" {
    var suite = try Suite.init();
    defer suite.deinit();
    const edges = [_]u256{
        0,      1,      2,  3,      4,      7,  1 << 128, kn / 2,                kn / 2 + 1,
        kn - 2, kn - 1, kn, kn + 1, kp - 1, kp, kp + 1,   std.math.maxInt(u256),
    };
    for (edges) |z| {
        for (edges) |r| {
            for (edges) |s| {
                for ([_]u256{ 27, 28 }) |v| try addRecover(&suite, z, v, r, s);
            }
        }
    }
    try std.testing.expect(try suite.check(mode) > 500);
}

test "ECRECOVER when sums meet equal, opposite and infinite points" {
    var suite = try Suite.init();
    defer suite.deinit();
    // The key is u1 G + u2 (k G) with small factors, so the partial sums hit multiples in the tables.
    const factors = [_]u256{
        0, 1, 2, 3, 5, 8, 15, 16, 17, 31, 32, 33, 1 << 32, kn - 1, kn - 2, kn - 31, kn - 32, kn - 33,
    };
    for ([_]u256{ 1, 2, 3, 31, 32, 1 << 32, kn - 1 }) |k| {
        const nonce = times(K1, kn, K1.basePoint, k).?.affineCoordinates();
        const r = number(nonce.x.toBytes(.big)) % kn;
        for (factors) |a| {
            for (factors) |b| {
                for ([_]u256{ 27, 28 }) |v| try addRecover(&suite, KN.mul(KN.neg(a), r), v, r, KN.mul(b, r));
            }
        }
    }
    _ = try suite.check(mode);
}

test "ECRECOVER input rules: v, short and long input, gas" {
    var suite = try Suite.init();
    defer suite.deinit();
    const arena = suite.memory.allocator();
    const z: u256 = 0x18c547e4f7b0f325ad1e56f57e26c745b09a3e503d86e00e5255ff7f715d3d1c;
    const r: u256 = 0x73b1693892219d736caba55bdb67216e485557ea6b6af75f37096c9aa6a5a75f;
    const s: u256 = 0xeeb940b1d03b21e36b0e47e79769f095fe2ab855bd91e3a38756b7d75a9c4549;
    // geth core/vm/testdata/precompiles/ecRecover.json, "ValidKey".
    const address = try h.hex(arena, "000000000000000000000000a94f5374fce5edbc8e2a8697c15331677e6ebf0b");
    const valid = try recoverInput(arena, z, 28, r, s);
    try suite.add(.{ .id = 1, .input = valid, .gas = 3000 }, .{ .gas = 3000, .output = address });
    for ([_]u256{ 0, 1, 26, 29, 27 << 8, 28 + 256, 28 + (1 << 32), 28 + (1 << 255), 27 << 248 }) |v| {
        try addRecover(&suite, z, v, r, s);
    }
    const twice = try std.mem.concat(arena, u8, &.{ valid, valid });
    try suite.add(.{ .id = 1, .input = twice, .gas = 3000 }, .{ .gas = 3000, .output = address });
    for (0..128) |n| {
        // The missing bytes count as zero, so an s that ends in zeros keeps its meaning.
        var padded: [128]u8 = @splat(0);
        @memcpy(padded[0..n], valid[0..n]);
        const v = number(padded[32..64].*);
        const words: [4]u256 = .{ number(padded[0..32].*), v, number(padded[64..96].*), number(padded[96..].*) };
        const want = if (v == 28) recover(words[0], true, words[2], words[3]) else null;
        const output: []const u8 = if (want) |*x| x else &.{};
        try suite.add(.{ .id = 1, .input = valid[0..n], .gas = 3000 }, .{ .gas = 3000, .output = output });
    }
    _ = try suite.check(mode);
    const poor = try suite.harness.run(arena, .{}, &.{.{ .id = 1, .input = valid, .gas = 2999 }});
    try std.testing.expectEqual(h.Status.out_of_gas, poor[0].status);
    // The light kernel answers what needs no curve arithmetic and asks for the heavy one otherwise.
    const wrong = try recoverInput(arena, z, 29, r, s);
    const light = try suite.harness.run(arena, .{ .heavy = false }, &.{
        .{ .id = 1, .input = valid },
        .{ .id = 1, .input = wrong },
        .{ .id = 1, .input = valid, .gas = 1 },
    });
    for (light, [_]h.Status{ h.retry, .success, .out_of_gas }) |result, status| {
        try std.testing.expectEqual(status, result.status);
    }
}

const Signature = struct { hash: u256, r: u256, s: u256, x: u256, y: u256 };

/// The rule of EIP-7951.
fn verify(sig: Signature) bool {
    if (sig.r == 0 or sig.s == 0 or sig.r >= rn or sig.s >= rn or sig.x >= rp or sig.y >= rp) return false;
    const key = R1.fromSerializedAffineCoordinates(bytes(sig.x), bytes(sig.y), .big) catch return false;
    const w = RN.inv(sig.s);
    const left = times(R1, rn, R1.basePoint, RN.mul(sig.hash % rn, w));
    const point = sum(R1, left, times(R1, rn, key, RN.mul(sig.r, w))) orelse return false;
    return number(point.affineCoordinates().x.toBytes(.big)) % rn == sig.r;
}
fn addVerify(suite: *Suite, sig: Signature) !void {
    const input = bytes(sig.hash) ++ bytes(sig.r) ++ bytes(sig.s) ++ bytes(sig.x) ++ bytes(sig.y);
    const want = bytes(@intFromBool(verify(sig)));
    const output: []const u8 = if (want[31] == 1) &want else &.{};
    try suite.add(.{ .id = 0x100, .input = &input, .gas = 6900 }, .{ .gas = 6900, .output = output });
}
fn sign(d: u256, k: u256, hash: u256) Signature {
    const key = times(R1, rn, R1.basePoint, d).?.affineCoordinates();
    const nonce = times(R1, rn, R1.basePoint, k).?.affineCoordinates();
    const r = number(nonce.x.toBytes(.big)) % rn;
    const s = RN.mul(RN.inv(k), RN.add(hash % rn, RN.mul(r, d)));
    return .{ .hash = hash, .r = r, .s = s, .x = number(key.x.toBytes(.big)), .y = number(key.y.toBytes(.big)) };
}

test "P256VERIFY of random signatures and damaged signatures" {
    var suite = try Suite.init();
    defer suite.deinit();
    var prng = std.Random.DefaultPrng.init(0x70323536);
    const random = prng.random();
    for (0..1200) |i| {
        const hash = if (i % 16 == 0) random.int(u2) else random.int(u256);
        const sig = sign(random.int(u256) % (rn - 1) + 1, random.int(u256) % (rn - 1) + 1, hash);
        try addVerify(&suite, sig);
        var other = sig;
        other.s = rn - sig.s; // also valid
        try addVerify(&suite, other);
        const field = random.uintLessThan(usize, 5);
        const words: *[5]u256 = @ptrCast(&other);
        words[field] ^= @as(u256, 1) << random.int(u8);
        try addVerify(&suite, other);
        words[field] = random.int(u256);
        try addVerify(&suite, other);
    }
    const valid = try suite.check(mode);
    try std.testing.expect(valid >= 2400 and valid < 2410);
}

test "P256VERIFY at the borders and with sums of special points" {
    var suite = try Suite.init();
    defer suite.deinit();
    const base = sign(3, 5, 7);
    const edges = [_]u256{ 0, 1, 2, rn - 1, rn, rn + 1, rp - 1, rp, rp + 1, std.math.maxInt(u256) };
    for (0..5) |field| {
        for (edges) |value| {
            var sig = base;
            const words: *[5]u256 = @ptrCast(&sig);
            words[field] = value;
            try addVerify(&suite, sig);
        }
    }
    const factors = [_]u256{ 0, 1, 2, 3, 15, 31, 32, 33, rn - 1, rn - 2, rn - 31, rn - 32 };
    for ([_]u256{ 1, 2, 31, 32, rn - 1 }) |d| {
        const key = times(R1, rn, R1.basePoint, d).?;
        for (factors) |a| {
            for (factors) |b| {
                // u1 = a and u2 = b, whatever the nonce point turns out to be.
                const point = sum(R1, times(R1, rn, R1.basePoint, a), times(R1, rn, key, b));
                const r = if (point) |p| number(p.affineCoordinates().x.toBytes(.big)) % rn else 5;
                if (b == 0 or r == 0) continue;
                const s = RN.mul(r, RN.inv(b));
                const xy = key.affineCoordinates();
                try addVerify(&suite, .{
                    .hash = RN.mul(a, s),
                    .r = r,
                    .s = s,
                    .x = number(xy.x.toBytes(.big)),
                    .y = number(xy.y.toBytes(.big)),
                });
            }
        }
    }
    try std.testing.expect(try suite.check(mode) > 500);
}

test "P256VERIFY accepts a nonce point whose x coordinate is above the group order" {
    var suite = try Suite.init();
    defer suite.deinit();
    var found: usize = 0;
    var x: u256 = rn;
    while (found < 24) : (x += 1) {
        const fx = try R1.Fe.fromBytes(bytes(x), .big);
        const fy = R1.recoverY(fx, found % 2 == 1) catch continue;
        const nonce = try R1.fromAffineCoordinates(.{ .x = fx, .y = fy });
        found += 1;
        if (x == rn) continue; // r = 0
        // Choose u1 = 9 and u2 = 11 and solve for the key: Q = (R - u1 G) / u2.
        const key = times(R1, rn, sum(R1, nonce, times(R1, rn, R1.basePoint, rn - 9)).?, RN.inv(11)).?;
        const xy = key.affineCoordinates();
        const s = RN.mul(x - rn, RN.inv(11));
        const sig: Signature = .{
            .hash = RN.mul(9, s),
            .r = x - rn,
            .s = s,
            .x = number(xy.x.toBytes(.big)),
            .y = number(xy.y.toBytes(.big)),
        };
        try std.testing.expect(verify(sig));
        try addVerify(&suite, sig);
    }
    try std.testing.expect(try suite.check(mode) >= 23);
}

test "P256VERIFY returns nothing for a wrong length and exists only from Osaka" {
    var suite = try Suite.init();
    defer suite.deinit();
    const arena = suite.memory.allocator();
    try addVerify(&suite, sign(3, 5, 7));
    const input = suite.calls.items[0].input;
    try suite.add(.{ .id = 0x100, .input = &.{}, .gas = 6900 }, .{ .gas = 6900, .output = &.{} });
    try suite.add(.{ .id = 0x100, .input = input[0..159], .gas = 6900 }, .{ .gas = 6900, .output = &.{} });
    const longer = try std.mem.concat(arena, u8, &.{ input, &.{0} });
    try suite.add(.{ .id = 0x100, .input = longer, .gas = 6900 }, .{ .gas = 6900 });
    try std.testing.expectEqual(1, try suite.check(mode));
    const poor = try suite.harness.run(arena, .{}, &.{.{ .id = 0x100, .input = input, .gas = 6899 }});
    try std.testing.expectEqual(h.Status.out_of_gas, poor[0].status);
    // The unit kernel reports status 0 for a precompile that is not active.
    const early = try suite.harness.run(arena, .{ .fork = .prague, .heavy = false }, &.{suite.calls.items[0]});
    try std.testing.expectEqual(0, @backingInt(early[0].status));
}
