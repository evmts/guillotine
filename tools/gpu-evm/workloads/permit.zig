//! ERC-2612 permits: a relayer submits an approval that the holder signed off chain. The token
//! recovers the signer with the ecrecover precompile.
const std = @import("std");
const world = @import("world.zig");
const tokens = @import("tokens.zig");
const calldata = @import("calldata.zig");
const Batch = @import("batch.zig").Batch;
const World = world.World;
const word = world.word;
const Curve = std.crypto.ecc.Secp256k1;
const Scalar = Curve.scalar.Scalar;

pub const Signature = struct { v: u8, r: u256, s: u256 };

/// Test keys only: consecutive secrets and consecutive nonces, so that each signature costs two
/// point additions instead of two multiplications.
pub const Signer = struct {
    secret: Scalar,
    public: Curve,
    nonce: Scalar,
    point: Curve,

    pub fn init(seed: u64) !Signer {
        const secret = try scalar(world.keccakPair(seed, 1) >> 1);
        const nonce = try scalar(world.keccakPair(seed, 2) >> 1);
        return .{
            .secret = secret,
            .public = try Curve.basePoint.mul(secret.toBytes(.big), .big),
            .nonce = nonce,
            .point = try Curve.basePoint.mul(nonce.toBytes(.big), .big),
        };
    }

    /// Moves on to the next key.
    pub fn next(self: *Signer) void {
        self.secret = self.secret.add(.one);
        self.public = self.public.add(.basePoint);
    }

    pub fn address(self: *const Signer) world.Address {
        const key = self.public.toUncompressedSec1();
        return world.addressOf(world.keccak(key[1..]));
    }

    pub fn sign(self: *Signer, digest: u256) !Signature {
        self.nonce = self.nonce.add(.one);
        self.point = self.point.add(.basePoint);
        const affine = self.point.affineCoordinates();
        const r = try Scalar.fromBytes(affine.x.toBytes(.big), .big);
        const sum = (try scalar(digest)).add(r.mul(self.secret));
        const s = number(sum.mul(self.nonce.invert()));
        const high = s > Curve.scalar.field_order / 2;
        const odd = affine.y.isOdd();
        return .{
            .v = if (odd != high) 28 else 27,
            .r = number(r),
            .s = if (high) Curve.scalar.field_order - s else s,
        };
    }

    fn scalar(value: u256) !Scalar {
        var bytes: [32]u8 = undefined;
        std.mem.writeInt(u256, &bytes, value, .big);
        return Scalar.fromBytes(bytes, .big);
    }
    fn number(value: Scalar) u256 {
        return std.mem.readInt(u256, &value.toBytes(.big), .big);
    }
};

/// Every transaction carries the permit of another holder, so nothing conflicts.
pub const Permit = struct {
    token: tokens.Token,
    signer: Signer,
    domain: u256,

    pub fn init(w: *World) !*Permit {
        const self = try w.arena.create(Permit);
        const token = try tokens.token(w, 3, w.users[1].address);
        self.* = .{
            .token = token,
            .signer = try .init(w.options.seed),
            .domain = calldata.hash(5, .{
                world.keccak("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                world.keccak("Bench Token"),
                world.keccak("1"),
                w.block.chain_id,
                word(token.address()),
            }),
        };
        return self;
    }

    pub fn emit(self: *Permit, b: *Batch) !void {
        self.signer.next();
        const holder = self.signer.address();
        const spender = world.named("spender", @intCast(b.world.below(16)));
        const value = 1 + b.world.below(1 << 60);
        const deadline = b.block.timestamp + 3600;
        const permit = calldata.hash(6, .{
            world.keccak("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"),
            word(holder),
            word(spender),
            value,
            0,
            deadline,
        });
        var message: [66]u8 = undefined;
        message[0..2].* = .{ 0x19, 0x01 };
        std.mem.writeInt(u256, message[2..34], self.domain, .big);
        std.mem.writeInt(u256, message[34..66], permit, .big);
        const signed = try self.signer.sign(world.keccak(&message));
        const data = try calldata.call(
            b.arena,
            "permit(address,address,uint256,uint256,uint8,bytes32,bytes32)",
            &.{ word(holder), word(spender), value, deadline, signed.v, signed.r, signed.s },
        );
        try b.send("permit", b.world.turn(), self.token.address(), .{ .gas = 150_000, .data = data });
        try self.token.contract.set(world.mapped(4, word(holder)), 1);
        try self.token.approve(holder, spender, value);
    }
};

test "signatures verify with the standard library" {
    const Ecdsa = std.crypto.sign.ecdsa.EcdsaSecp256k1Sha256;
    var signer: Signer = try .init(7);
    for (0..8) |i| {
        signer.next();
        const digest = world.keccakPair(i, 99);
        const signed = try signer.sign(digest);
        var bytes: [64]u8 = undefined;
        std.mem.writeInt(u256, bytes[0..32], signed.r, .big);
        std.mem.writeInt(u256, bytes[32..64], signed.s, .big);
        var hash: [32]u8 = undefined;
        std.mem.writeInt(u256, &hash, digest, .big);
        const key = try Ecdsa.PublicKey.fromSec1(&signer.public.toUncompressedSec1());
        try Ecdsa.Signature.fromBytes(bytes).verifyPrehashed(hash, key);
    }
}
