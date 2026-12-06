//! Canonical sponsor sign-data construction for historical Mantle dynamic-fee transactions.
const std = @import("std");
const Address = @import("voltaire").Address;
const rlp = @import("../bsc/rlp_view.zig");
const secp = @import("../bsc/secp256k1.zig");

const prefix = @as([14]u8, @splat(0)) ++ "MantleMetaTxPrefix".*;

pub const Sponsor = struct {
    address: Address,
    percent: u64,
    payload: []const u8,

    pub fn share(s: Sponsor, amount: u256) u256 {
        return (amount *% s.percent) / 100;
    }
};

fn word(item: rlp.Item) !u256 {
    const digits = try item.bigInt();
    if (digits.len > 32) return error.InvalidSponsorSignature;
    var bytes: [32]u8 = @splat(0);
    @memcpy(bytes[32 - digits.len ..], digits);
    return std.mem.readInt(u256, &bytes, .big);
}

fn signer(fields: [12]rlp.Item, meta: [7]rlp.Item, from: Address, v2: bool) !Address {
    const address = [_]u8{0x94} ++ from.bytes;
    const chunks = [_][]const u8{
        if (v2) &address else &.{}, fields[0].raw, fields[1].raw, fields[2].raw, fields[3].raw,
        fields[4].raw,              fields[5].raw, fields[6].raw, meta[2].raw,   fields[8].raw,
        meta[0].raw,                meta[1].raw,
    };
    var size: usize = 0;
    for (chunks) |chunk| size = try std.math.add(usize, size, chunk.len);
    var header: [9]u8 = undefined;
    var hash = std.crypto.hash.sha3.Keccak256.init(.{});
    hash.update(rlp.writeHeader(&header, size, true));
    for (chunks) |chunk| hash.update(chunk);
    var digest: [32]u8 = undefined;
    hash.final(&digest);
    const v = try meta[4].uint64();
    const r = try word(meta[5]);
    const s = try word(meta[6]);
    if ((v != 27 and v != 28) or s > secp.HALF_N) return error.InvalidSponsorSignature;
    const key = secp.recoverPublicKey(&digest, r, s, @intCast(v - 27)) orelse return error.InvalidSponsorSignature;
    std.crypto.hash.sha3.Keccak256.hash(&key, &digest, .{});
    return .{ .bytes = digest[12..].* };
}

/// Bind the authenticated sponsor terms to the message the host will execute.
pub fn validateMessage(tx: anytype, chain: u64, encoded: []const u8) !void {
    var fields: [12]rlp.Item = undefined;
    if (encoded.len == 0 or encoded[0] != 2 or tx.fee != .dynamic) return error.WrongEnvelope;
    if (try rlp.listItems(try rlp.decodeExact(encoded[1..]), &fields) != fields.len) return error.InvalidRlp;
    if (try fields[0].uint64() != chain or try fields[1].uint64() != tx.nonce or
        try word(fields[2]) != tx.fee.dynamic.max_priority_fee_per_gas or
        try word(fields[3]) != tx.fee.dynamic.max_fee_per_gas or try fields[4].uint64() != tx.gas_limit or
        try word(fields[6]) != tx.value) return error.WrongEnvelope;
    const to = try fields[5].bytes();
    if (tx.to) |recipient| {
        if (!std.mem.eql(u8, to, &recipient.bytes)) return error.WrongEnvelope;
    } else if (to.len != 0) return error.WrongEnvelope;
    if (!fields[8].is_list) return error.InvalidRlp;
    var entries = fields[8].payload;
    for (tx.access_list) |entry| {
        const next = try rlp.readItem(entries);
        var tuple: [2]rlp.Item = undefined;
        if (try rlp.listItems(next.item, &tuple) != 2 or !tuple[1].is_list) return error.InvalidRlp;
        if (!std.mem.eql(u8, try tuple[0].bytes(), &entry.address.bytes)) return error.WrongEnvelope;
        var keys = tuple[1].payload;
        for (entry.storage_keys) |slot| {
            const key = try rlp.readItem(keys);
            if (std.mem.readInt(u256, try key.item.fixed(32), .big) != slot) return error.WrongEnvelope;
            keys = key.rest;
        }
        if (keys.len != 0) return error.WrongEnvelope;
        entries = next.rest;
    }
    if (entries.len != 0) return error.WrongEnvelope;
}

pub fn decode(
    from: Address,
    input: []const u8,
    encoded: []const u8,
    height: u64,
    everest: bool,
    v2: bool,
    v3: bool,
) !?Sponsor {
    if (input.len <= prefix.len or !std.mem.startsWith(u8, input, &prefix)) return null;
    if (everest) return error.MetaTxDisabled;
    if (encoded.len == 0 or encoded[0] != 2) return error.WrongEnvelope;
    var fields: [12]rlp.Item = undefined;
    if (try rlp.listItems(try rlp.decodeExact(encoded[1..]), &fields) != fields.len) return error.InvalidRlp;
    if (!std.mem.eql(u8, try fields[7].bytes(), input)) return error.WrongEnvelope;
    var meta: [7]rlp.Item = undefined;
    if (try rlp.listItems(try rlp.decodeExact(input[prefix.len..]), &meta) != meta.len) return error.InvalidRlp;
    if (try meta[0].uint64() < height) return error.ExpiredMetaTx;
    const percent = try meta[1].uint64();
    if (percent == 0 or percent > 100) return error.InvalidSponsorPercent;
    const sponsor = Address{ .bytes = (try meta[3].fixed(20)).* };
    if (!(try signer(fields, meta, from, v2)).eql(sponsor)) return error.InvalidSponsorSignature;
    if (v3 and sponsor.eql(from)) return error.InvalidSponsor;
    return .{ .address = sponsor, .percent = percent, .payload = try meta[2].bytes() };
}

test "Mantle Everest rejects historical sponsor envelopes before decoding" {
    const from = Address.fromU256(21);
    try std.testing.expectError(error.MetaTxDisabled, decode(from, &(prefix ++ .{0xc0}), &.{2}, 1, true, true, true));
    try std.testing.expectEqual(@as(?Sponsor, null), try decode(from, &prefix, &.{2}, 1, true, true, true));
}
