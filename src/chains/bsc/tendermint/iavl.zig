//! BSC `iavlMerkleProofValidatePlato` core: `DecodeKeyValueMerkleProof` and
//! `KeyValueMerkleProof.Validate` with `Ics23ProofRuntime`, `keyVerifier` and
//! `proofOpsVerifier`.
//!
//! `Ics23ProofRuntime` only decodes `ics23:iavl` and `ics23:simple`, so the per-op
//! verifiers (absence, single value, multistore, simple value) never match and an empty
//! value always fails (`VerifyAbsence` runs `CommitmentOp.Run` with no args or indexes
//! `args[0]` of nil). A proof is valid iff it has exactly the ops `[ics23:iavl,
//! ics23:simple]` whose keys consume the key path `/store/key` and whose chained roots
//! end at `appHash`.

const std = @import("std");
const ics23 = @import("ics23.zig");
const proto = @import("proto.zig");

const Error = proto.Error;

const store_name_length = 32;
const length_prefix = 32;
const app_hash_length = 32;

/// Decoded `KeyValueMerkleProof` (zero-copy views into the payload).
pub const KeyValueMerkleProof = struct {
    store_name: []const u8,
    key: []const u8,
    value: []const u8,
    app_hash: []const u8,
    proof: []const u8,
};

fn readLength(payload: []const u8, at: usize) u64 {
    return std.mem.readInt(u64, payload[at + 24 ..][0..8], .big);
}

/// `DecodeKeyValueMerkleProof` framing: store name | key len | key | value len | value |
/// app hash | proof, with Go's wrapping-overflow guards.
pub fn decode(payload: []const u8) Error!KeyValueMerkleProof {
    const len: u64 = payload.len;
    const fixed: u64 = store_name_length + length_prefix + length_prefix + app_hash_length;
    if (len <= fixed) return error.Invalid;
    const store_name = std.mem.trim(u8, payload[0..store_name_length], &.{0});
    const key_length = readLength(payload, store_name_length);
    const key_end = (store_name_length + length_prefix + length_prefix) +% key_length;
    if (len <= key_end or key_end < store_name_length + 2 * length_prefix) return error.Invalid;
    const key_start = store_name_length + length_prefix;
    const key = payload[key_start..][0..@intCast(key_length)];
    const value_pos: usize = @intCast(key_start + key_length);
    const value_length = readLength(payload, value_pos);
    const head = fixed +% key_length;
    const total = head +% value_length;
    if (len <= total or head < fixed or total < value_length) return error.Invalid;
    const value_start = value_pos + length_prefix;
    const value = payload[value_start..][0..@intCast(value_length)];
    const hash_start = value_start + @as(usize, @intCast(value_length));
    return .{
        .store_name = store_name,
        .key = key,
        .value = value,
        .app_hash = payload[hash_start..][0..app_hash_length],
        .proof = payload[hash_start + app_hash_length ..],
    };
}

/// `keyVerifier`: `url.PathEscape(key)` starts with `x:` iff `key` does.
fn checkKey(key: []const u8) Error!void {
    if (std.mem.startsWith(u8, key, "x:")) return error.Invalid;
}

/// `KeyValueMerkleProof.Validate()` under the Plato runtime and verifiers.
pub fn validate(kvmp: KeyValueMerkleProof) Error!void {
    const parsed = try proto.parseProof(kvmp.proof);
    try checkKey(kvmp.store_name);
    try checkKey(kvmp.key);
    if (kvmp.value.len == 0) return error.Invalid;
    if (parsed.count != 2) return error.Invalid;
    const ops = parsed.ops;
    if (!std.mem.eql(u8, ops[0].type, "ics23:iavl")) return error.Invalid;
    if (!std.mem.eql(u8, ops[1].type, "ics23:simple")) return error.Invalid;
    // DecodeProof unmarshals both ops before any is run.
    for (ops) |op| _ = try proto.parseCommitmentProof(op.data);
    // url.PathUnescape(url.PathEscape(s)) == s and "/" is escaped, so the key path
    // `/store/key` decodes back to exactly these two keys.
    const keys = [2][]const u8{ kvmp.store_name, kvmp.key };
    var remaining: usize = 2;
    var arg: []const u8 = kvmp.value;
    var root: [32]u8 = undefined;
    const specs = [2]ics23.Spec{ .iavl, .tendermint };
    for (ops, specs) |op, spec| {
        if (op.key.len != 0) {
            if (remaining == 0) return error.Invalid;
            if (!std.mem.eql(u8, keys[remaining - 1], op.key)) return error.Invalid;
            remaining -= 1;
        }
        root = try ics23.runCommitmentOp(spec, op.key, op.data, arg);
        arg = &root;
    }
    if (!std.mem.eql(u8, kvmp.app_hash, &root)) return error.Invalid;
    if (remaining != 0) return error.Invalid;
}

test "decode rejects every truncated framing boundary" {
    var buf: [200]u8 = undefined;
    @memset(&buf, 0);
    @memcpy(buf[0..3], "ibc");
    buf[63] = 4; // key length
    @memcpy(buf[64..68], "wind");
    buf[99] = 5; // value length
    @memcpy(buf[100..105], "blows");
    const full = buf[0 .. 105 + 32 + 1];
    const kv = try decode(full);
    try std.testing.expectEqualSlices(u8, "ibc", kv.store_name);
    try std.testing.expectEqualSlices(u8, "wind", kv.key);
    try std.testing.expectEqualSlices(u8, "blows", kv.value);
    try std.testing.expectEqual(@as(usize, 1), kv.proof.len);
    var cut: usize = 0;
    while (cut < full.len) : (cut += 1) {
        try std.testing.expectError(error.Invalid, decode(full[0..cut]));
    }
    var huge = buf;
    std.mem.writeInt(u64, huge[56..64], std.math.maxInt(u64) - 50, .big);
    try std.testing.expectError(error.Invalid, decode(huge[0 .. 105 + 33]));
    huge = buf;
    std.mem.writeInt(u64, huge[92..100], std.math.maxInt(u64) - 100, .big);
    try std.testing.expectError(error.Invalid, decode(huge[0 .. 105 + 33]));
}

test "keyVerifier rejects keys starting with x:" {
    try std.testing.expectError(error.Invalid, checkKey("x:sdfdfdsd"));
    try checkKey("sdfxdfxs");
    try checkKey("x");
}
