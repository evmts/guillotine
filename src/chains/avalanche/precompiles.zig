//! Coreth precompile/contracts/warp. The first five addresses are optional
//! Subnet-EVM modules, not enabled on either public C-Chain.
const std = @import("std");
const Address = @import("voltaire").Address;
const Network = @import("hardforks.zig").Network;
const base = 0x0200000000000000000000000000000000000000;
pub const CONTRACT_DEPLOYER_ALLOW_LIST = Address.fromU256(base);
pub const NATIVE_MINTER = Address.fromU256(base + 1);
pub const TX_ALLOW_LIST = Address.fromU256(base + 2);
pub const FEE_MANAGER = Address.fromU256(base + 3);
pub const REWARD_MANAGER = Address.fromU256(base + 4);
pub const WARP = Address.fromU256(base + 5);

fn signature(comptime name: []const u8) [32]u8 {
    @setEvalBranchQuota(100000);
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(name, &hash, .{});
    return hash;
}
pub const get_id = signature("getBlockchainID()")[0..4].*;
pub const get_message = signature("getVerifiedWarpMessage(uint32)")[0..4].*;
pub const get_hash = signature("getVerifiedWarpBlockHash(uint32)")[0..4].*;
pub const send_message = signature("sendWarpMessage(bytes)")[0..4].*;
pub const event = signature("SendWarpMessage(address,bytes32,bytes)");

/// CB58-decoded genesis IDs from AvalancheGo genesis/genesis_test.go.
pub fn blockchainId(net: Network) [32]u8 {
    var id: [32]u8 = undefined;
    std.mem.writeInt(u256, &id, if (net == .mainnet)
        0x0427d4b22a2a78bcddd456742caf91b56badbff985ee19aef14573e7343fd652
    else
        0x7fc93d85c6d62c5b2ac0b519c87010ea5294012d1e407030d6acd0021cac10d5, .big);
    return id;
}

pub const Method = union(enum) {
    id,
    message: u32,
    hash: u32,
    send: []const u8,
};

fn word(data: []const u8) !usize {
    if (data.len < 32) return error.InvalidAbi;
    return std.math.cast(usize, std.mem.readInt(u256, data[0..32], .big)) orelse error.InvalidAbi;
}

/// Non-strict ABI decoding since Durango permits trailing data.
pub fn decode(input: []const u8) !Method {
    if (input.len < 4) return error.InvalidAbi;
    const sel = input[0..4];
    const args = input[4..];
    if (std.mem.eql(u8, sel, &get_id)) return .id;
    const value = try word(args);
    if (std.mem.eql(u8, sel, &send_message)) {
        if (value > args.len) return error.InvalidAbi;
        const tail = args[value..];
        const size = try word(tail);
        if (size > tail.len - 32 or size > 24576 - 34) return error.InvalidAbi;
        return .{ .send = tail[32..][0..size] };
    }
    if (value > std.math.maxInt(i32)) return error.InvalidAbi;
    if (std.mem.eql(u8, sel, &get_hash)) return .{ .hash = @intCast(value) };
    if (std.mem.eql(u8, sel, &get_message)) return .{ .message = @intCast(value) };
    return error.InvalidAbi;
}

pub const Gas = struct {
    id: u64,
    read: u64,
    chunk: u64,
    verify: u64,
    signer: u64,
    pub fn schedule(granite: bool) Gas {
        return if (granite) .{
            .id = 200,
            .read = 750,
            .chunk = 512,
            .verify = 125000,
            .signer = 250,
        } else .{
            .id = 2,
            .read = 2,
            .chunk = 3200,
            .verify = 200000,
            .signer = 500,
        };
    }
    pub fn send(args: usize) u64 {
        return 41500 +| (@as(u64, args) *| 8);
    }
};

pub const Predicate = struct {
    source: [32]u8,
    sender: Address,
    data: []const u8,
    is_hash: bool,
    chunks: usize,
    signers: u64,
    valid: bool,

    pub fn intrinsic(p: Predicate, gas: Gas) u64 {
        return gas.verify +| gas.chunk *| p.chunks +| gas.signer *| p.signers;
    }

    /// Decode a signed Warp message, including the access-list delimiter.
    /// The block verifier supplies the predicate result separately.
    pub fn parse(padded: []const u8, valid: bool) !Predicate {
        const trimmed = std.mem.trimEnd(u8, padded, "\x00");
        if (padded.len % 32 != 0 or trimmed.len < 147 or padded.len - trimmed.len >= 32 or
            trimmed[trimmed.len - 1] != 0xff) return error.InvalidPredicate;
        const raw = trimmed[0 .. trimmed.len - 1];
        if (std.mem.readInt(u16, raw[0..2], .big) != 0) return error.InvalidPredicate;
        const len = std.mem.readInt(u32, raw[38..42], .big);
        if (len > 24576 or len < 6 or len > raw.len - 146) return error.InvalidPredicate;
        const payload = raw[42..][0..len];
        const sig = raw[42 + len ..];
        if (std.mem.readInt(u32, sig[0..4], .big) != 0 or
            std.mem.readInt(u32, sig[4..8], .big) != sig.len - 104) return error.InvalidPredicate;
        const bits = sig[8 .. sig.len - 96];
        if (bits.len != 0 and bits[0] == 0) return error.InvalidPredicate;
        var count: u64 = 0;
        for (bits) |byte| count += @popCount(byte);
        var result = Predicate{
            .source = raw[6..38].*,
            .sender = Address.fromU256(0),
            .data = payload[6..],
            .is_hash = false,
            .chunks = padded.len / 32,
            .signers = count,
            .valid = valid,
        };
        const tag = std.mem.readInt(u48, payload[0..6], .big);
        if (tag == 0 and len == 38) {
            result.is_hash = true;
            return result;
        }
        if (tag != 1 or len < 14) return error.InvalidPredicate;
        const n = std.mem.readInt(u32, payload[6..10], .big);
        if (n > len - 14) return error.InvalidPredicate;
        const used = @min(n, 20);
        @memcpy(result.sender.bytes[20 - used ..], payload[10 + n - used .. 10 + n]);
        const tail = payload[10 + n ..];
        if (std.mem.readInt(u32, tail[0..4], .big) != tail.len - 4) return error.InvalidPredicate;
        result.data = tail[4..];
        return result;
    }
};

/// Avalanche linear codec v0, payload type 1 (AddressedCall).
pub fn unsigned(buf: []u8, net: Network, caller: Address, data: []const u8) !void {
    return unsignedFrom(buf, if (net == .mainnet) 1 else 5, blockchainId(net), caller, data);
}

pub fn unsignedFrom(buf: []u8, network: u32, source: [32]u8, caller: Address, data: []const u8) !void {
    if (data.len > 24576 - 34 or buf.len != 76 + data.len) return error.InvalidPayload;
    @memset(buf, 0);
    std.mem.writeInt(u32, buf[2..6], network, .big);
    buf[6..38].* = source;
    std.mem.writeInt(u32, buf[38..42], @intCast(data.len + 34), .big);
    buf[47] = 1;
    buf[51] = 20;
    buf[52..72].* = caller.bytes;
    std.mem.writeInt(u32, buf[72..76], @intCast(data.len), .big);
    @memcpy(buf[76..], data);
}

test "Avalanche Warp rejects oversized ABI offsets and invalid indices" {
    var input: [36]u8 = @splat(255);
    input[0..4].* = send_message;
    try std.testing.expectError(error.InvalidAbi, decode(&input));
    input[0..4].* = get_message;
    @memset(input[4..], 0);
    input[32] = 128;
    try std.testing.expectError(error.InvalidAbi, decode(&input));
    try std.testing.expectEqual(42268, Gas.send(96));
}
