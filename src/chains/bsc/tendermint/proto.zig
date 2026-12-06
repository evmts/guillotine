//! gogo/protobuf `Unmarshal` semantics for Tendermint `merkle.Proof` and bnb-chain/ics23
//! v0.1.0 `CommitmentProof`, as zero-copy validators and views.
//!
//! Matches the generated code: 10-byte varint limit (`shift >= 64`), `int32(wire >> 3)`
//! field numbers that must be positive, wire type 4 rejected, lengths as non-negative
//! `int` within the buffer, unknown fields skipped (including nested groups), and packed
//! `int32` reads that may run past the packed length up to the message end.

const std = @import("std");

/// Unmarshal failure (any Go error) or allocation failure.
pub const Error = error{ Invalid, OutOfMemory };

/// gogo varint loop: at most 10 bytes, bits past 64 dropped.
pub fn readVarint(data: []const u8, i: *usize) Error!u64 {
    var x: u64 = 0;
    var shift: u32 = 0;
    while (true) : (shift += 7) {
        if (shift >= 64) return error.Invalid;
        if (i.* >= data.len) return error.Invalid;
        const b = data[i.*];
        i.* += 1;
        x |= @as(u64, b & 0x7f) << @intCast(shift);
        if (b < 0x80) return x;
    }
}

/// A field tag.
pub const Tag = struct { field: i32, wire: u3 };

/// Read a tag; wire type 4 and non-positive `int32` field numbers fail.
pub fn readTag(data: []const u8, i: *usize) Error!Tag {
    const wire = try readVarint(data, i);
    const wire_type: u3 = @truncate(wire);
    if (wire_type == 4) return error.Invalid;
    const field: i32 = @bitCast(@as(u32, @truncate(wire >> 3)));
    if (field <= 0) return error.Invalid;
    return .{ .field = field, .wire = wire_type };
}

/// Read a length-delimited payload.
pub fn readBytes(data: []const u8, i: *usize) Error![]const u8 {
    const len = try readVarint(data, i);
    if (len > std.math.maxInt(i64)) return error.Invalid;
    if (len > data.len - i.*) return error.Invalid;
    const n: usize = @intCast(len);
    const out = data[i.*..][0..n];
    i.* += n;
    return out;
}

/// Skip an unknown field whose tag starts at `start` (`skipProofs` / `skipMerkle`).
pub fn skipField(data: []const u8, start: usize) Error!usize {
    var i = start;
    var depth: u64 = 0;
    while (true) {
        if (i >= data.len) return error.Invalid;
        const wire: u3 = @truncate(try readVarint(data, &i));
        switch (wire) {
            0 => _ = try readVarint(data, &i),
            1 => i = std.math.add(usize, i, 8) catch return error.Invalid,
            2 => {
                const len = try readVarint(data, &i);
                if (len > std.math.maxInt(i64) or len > data.len - i) return error.Invalid;
                i += @intCast(len);
            },
            3 => depth += 1,
            4 => {
                if (depth == 0) return error.Invalid;
                depth -= 1;
            },
            5 => i = std.math.add(usize, i, 4) catch return error.Invalid,
            else => return error.Invalid,
        }
        if (i > data.len) return error.Invalid;
        if (depth == 0) return i;
    }
}

/// Field value shapes in the ics23 schema.
const Kind = enum { bytes, varint, message, packed_int32 };

fn F(comptime num: i32, comptime kind: Kind, comptime Sub: type) type {
    return struct {
        const field = num;
        const shape = kind;
        const Message = Sub;
    };
}

const None = struct {
    const fields = .{};
};

/// ics23 `LeafOp`.
pub const LeafOpMsg = struct {
    const fields = .{
        F(1, .varint, None), F(2, .varint, None), F(3, .varint, None),
        F(4, .varint, None), F(5, .bytes, None),
    };
};
/// ics23 `InnerOp`.
pub const InnerOpMsg = struct {
    const fields = .{ F(1, .varint, None), F(2, .bytes, None), F(3, .bytes, None) };
};
/// ics23 `ExistenceProof`.
pub const ExistenceProofMsg = struct {
    const fields = .{
        F(1, .bytes, None),        F(2, .bytes, None),
        F(3, .message, LeafOpMsg), F(4, .message, InnerOpMsg),
    };
};
const NonExistenceProofMsg = struct {
    const fields = .{
        F(1, .bytes, None), F(2, .message, ExistenceProofMsg), F(3, .message, ExistenceProofMsg),
    };
};
const BatchEntryMsg = struct {
    const fields = .{ F(1, .message, ExistenceProofMsg), F(2, .message, NonExistenceProofMsg) };
};
const BatchProofMsg = struct {
    const fields = .{F(1, .message, BatchEntryMsg)};
};
const CompressedExistenceProofMsg = struct {
    const fields = .{
        F(1, .bytes, None),        F(2, .bytes, None),
        F(3, .message, LeafOpMsg), F(4, .packed_int32, None),
    };
};
const CompressedNonExistenceProofMsg = struct {
    const fields = .{
        F(1, .bytes, None),
        F(2, .message, CompressedExistenceProofMsg),
        F(3, .message, CompressedExistenceProofMsg),
    };
};
const CompressedBatchEntryMsg = struct {
    const fields = .{
        F(1, .message, CompressedExistenceProofMsg),
        F(2, .message, CompressedNonExistenceProofMsg),
    };
};
const CompressedBatchProofMsg = struct {
    const fields = .{ F(1, .message, CompressedBatchEntryMsg), F(2, .message, InnerOpMsg) };
};
/// ics23 `CommitmentProof` (oneof exist/nonexist/batch/compressed).
pub const CommitmentProofMsg = struct {
    const fields = .{
        F(1, .message, ExistenceProofMsg), F(2, .message, NonExistenceProofMsg),
        F(3, .message, BatchProofMsg),     F(4, .message, CompressedBatchProofMsg),
    };
};

fn readPacked(data: []const u8, i: *usize) Error!void {
    const len = try readVarint(data, i);
    if (len > std.math.maxInt(i64) or len > data.len - i.*) return error.Invalid;
    const end = i.* + @as(usize, @intCast(len));
    // The element loop is bounded by the packed length, each varint only by `data.len`.
    while (i.* < end) _ = try readVarint(data, i);
}

fn readValue(comptime f: type, data: []const u8, i: *usize, wire: u3) Error!void {
    switch (f.shape) {
        .bytes => {
            if (wire != 2) return error.Invalid;
            _ = try readBytes(data, i);
        },
        .varint => {
            if (wire != 0) return error.Invalid;
            _ = try readVarint(data, i);
        },
        .message => {
            if (wire != 2) return error.Invalid;
            try validate(f.Message, try readBytes(data, i));
        },
        .packed_int32 => switch (wire) {
            0 => _ = try readVarint(data, i),
            2 => try readPacked(data, i),
            else => return error.Invalid,
        },
    }
}

/// Validate `data` as message `M` exactly as its gogo `Unmarshal` would.
pub fn validate(comptime M: type, data: []const u8) Error!void {
    var i: usize = 0;
    while (i < data.len) {
        const start = i;
        const tag = try readTag(data, &i);
        var known = false;
        inline for (M.fields) |f| {
            if (tag.field == f.field) {
                known = true;
                try readValue(f, data, &i, tag.wire);
            }
        }
        if (!known) i = try skipField(data, start);
    }
}

/// One field occurrence of a message validated with `validate`.
pub const Field = struct { field: i32, wire: u3, value: []const u8, varint: u64 };

/// Iterate the fields of an already validated message (unknown fields are skipped).
pub const FieldIterator = struct {
    data: []const u8,
    i: usize = 0,

    /// Next known-shape field (`bytes`/`message` -> value, `varint` -> varint).
    pub fn next(self: *FieldIterator) Error!?Field {
        while (self.i < self.data.len) {
            const start = self.i;
            const tag = try readTag(self.data, &self.i);
            switch (tag.wire) {
                0 => {
                    const v = try readVarint(self.data, &self.i);
                    return .{ .field = tag.field, .wire = 0, .value = &.{}, .varint = v };
                },
                2 => {
                    const b = try readBytes(self.data, &self.i);
                    return .{ .field = tag.field, .wire = 2, .value = b, .varint = 0 };
                },
                else => self.i = try skipField(self.data, start),
            }
        }
        return null;
    }
};

/// Tendermint `merkle.ProofOp{Type string, Key []byte, Data []byte}`.
pub const ProofOp = struct { type: []const u8 = &.{}, key: []const u8 = &.{}, data: []const u8 = &.{} };

/// `ProofOp.Unmarshal`.
pub fn parseProofOp(data: []const u8) Error!ProofOp {
    var op = ProofOp{};
    var i: usize = 0;
    while (i < data.len) {
        const start = i;
        const tag = try readTag(data, &i);
        if (tag.field >= 1 and tag.field <= 3) {
            if (tag.wire != 2) return error.Invalid;
            const value = try readBytes(data, &i);
            switch (tag.field) {
                1 => op.type = value,
                2 => op.key = value,
                else => op.data = value,
            }
        } else {
            i = try skipField(data, start);
        }
    }
    return op;
}

/// `merkle.Proof.Unmarshal`: returns the first two ops and the total op count.
pub fn parseProof(data: []const u8) Error!struct { ops: [2]ProofOp, count: usize } {
    var ops = [2]ProofOp{ .{}, .{} };
    var count: usize = 0;
    var i: usize = 0;
    while (i < data.len) {
        const start = i;
        const tag = try readTag(data, &i);
        if (tag.field == 1) {
            if (tag.wire != 2) return error.Invalid;
            const op = try parseProofOp(try readBytes(data, &i));
            if (count < 2) ops[count] = op;
            count += 1;
        } else {
            i = try skipField(data, start);
        }
    }
    return .{ .ops = ops, .count = count };
}

/// Unmarshal a `CommitmentProof`; returns the `ExistenceProof` bytes when the final
/// oneof value is `exist`, `null` for nonexist/batch/compressed/unset.
pub fn parseCommitmentProof(data: []const u8) Error!?[]const u8 {
    try validate(CommitmentProofMsg, data);
    var it = FieldIterator{ .data = data };
    var exist: ?[]const u8 = null;
    while (try it.next()) |f| {
        if (f.field < 1 or f.field > 4) continue;
        exist = if (f.field == 1) f.value else null;
    }
    return exist;
}

test "readTag enforces gogo tag rules" {
    var i: usize = 0;
    try std.testing.expectError(error.Invalid, readTag(&.{0x0c}, &i));
    i = 0;
    try std.testing.expectError(error.Invalid, readTag(&.{0x02}, &i));
    i = 0;
    // Field number 2^32 + 1 truncates to int32 1.
    const tag = try readTag(&.{ 0x8a, 0x80, 0x80, 0x80, 0x80, 0x02 }, &i);
    try std.testing.expectEqual(@as(i32, 1), tag.field);
    i = 0;
    try std.testing.expectError(error.Invalid, readVarint(&(@as([10]u8, @splat(0x80)) ++ [_]u8{0}), &i));
}

test "skipField handles groups and rejects overruns" {
    try std.testing.expectEqual(@as(usize, 2), try skipField(&.{ 0x28, 0x01 }, 0));
    try std.testing.expectEqual(@as(usize, 9), try skipField(&.{ 0x29, 1, 2, 3, 4, 5, 6, 7, 8 }, 0));
    try std.testing.expectError(error.Invalid, skipField(&.{ 0x29, 1, 2 }, 0));
    try std.testing.expectEqual(@as(usize, 4), try skipField(&.{ 0x2b, 0x08, 0x01, 0x0c, 0xff }, 0));
    try std.testing.expectError(error.Invalid, skipField(&.{ 0x2b, 0x08, 0x01 }, 0));
    try std.testing.expectError(error.Invalid, skipField(&.{ 0x2e, 0x00 }, 0));
    try std.testing.expectError(error.Invalid, skipField(&.{ 0x2a, 0x05, 0x00 }, 0));
}

test "packed int32 varints may run past the packed length" {
    // CompressedExistenceProof.path packed length 1 holding a 2-byte varint, then key.
    try validate(CompressedExistenceProofMsg, &.{ 0x22, 0x01, 0x80, 0x01, 0x0a, 0x00 });
    try std.testing.expectError(error.Invalid, validate(CompressedExistenceProofMsg, &.{ 0x22, 0x01, 0x80 }));
}

test "parseCommitmentProof keeps the last oneof value" {
    const exist_then_batch = [_]u8{ 0x0a, 0x02, 0x0a, 0x00, 0x1a, 0x00 };
    try std.testing.expect((try parseCommitmentProof(&exist_then_batch)) == null);
    const batch_then_exist = [_]u8{ 0x1a, 0x00, 0x0a, 0x02, 0x0a, 0x00 };
    try std.testing.expectEqualSlices(u8, &.{ 0x0a, 0x00 }, (try parseCommitmentProof(&batch_then_exist)).?);
    // A malformed nonexist entry fails even when a later exist wins.
    try std.testing.expectError(error.Invalid, parseCommitmentProof(&.{ 0x12, 0x02, 0x08, 0x01, 0x0a, 0x00 }));
}
