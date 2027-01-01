//! Memory accesses. Bytes at constant offsets are values. They reach lane memory when an access
//! with a computed offset may see them.
const std = @import("std");
const ir = @import("ir.zig");
const fold = @import("fold.zig");
const ranges = @import("range.zig");
const machine = @import("machine.zig");

const Id = ir.Id;
const no = ir.no;
const Machine = machine.Machine;
const Piece = machine.Piece;
const State = machine.State;
const Values = ir.Values;
const mask = ranges.mask;

/// Constant accesses that end above this offset are treated as computed ones.
pub const top: u32 = 1 << 16;
const far: u32 = 0xffff_ffff;

/// Gas of a memory of this size.
pub fn cost(words: u64) u64 {
    return 3 * words + words * words / 512;
}

/// The value when it is a constant offset or size that is tracked.
pub fn small(m: *const Machine, id: Id) ?u32 {
    const value = m.v.constant(id) orelse return null;
    return if (value <= top) @intCast(value) else null;
}

// ------------------------------------------------------------------ size

/// Pays for memory up to the constant offset `end`.
pub fn touch(m: *Machine, end: u32) !void {
    const want = (end + 31) / 32;
    const have = m.v.range(m.s.words);
    if (want <= have.min) return;
    const words = try m.int(want);
    if (have.single()) |old| {
        m.gas += cost(want) - cost(@intCast(old));
        if (m.s.real) _ = try m.effect(.{ .tag = .extend, .block = 0, .a = m.s.words, .b = words });
        m.s.words = words;
        return;
    }
    try m.settle();
    m.s.words = try m.effect(.{
        .tag = .grow,
        .block = 0,
        .a = m.s.words,
        .b = try m.int(0),
        .c = try m.int(end),
        .imm = @intFromBool(m.s.real),
        .range = .{ .min = want, .max = @max(want, have.max) },
    });
}

/// Pays for `len` bytes at a computed offset. Starts to use lane memory.
pub fn grow(m: *Machine, off: Id, len: Id) !void {
    try open(m);
    const at = m.v.range(off);
    const n = m.v.range(len);
    if (n.max == 0) return;
    const have = m.v.range(m.s.words);
    if (at.max < 1 << 32 and n.max < 1 << 32 and at.max + n.max <= have.min * 32) return;
    try m.settle();
    const limit = 1 << 26;
    const least = if (n.min == 0 or at.min > limit or n.min > limit) 0 else (at.min + n.min + 31) / 32;
    m.s.words = try m.effect(.{
        .tag = .grow,
        .block = 0,
        .a = m.s.words,
        .b = off,
        .c = len,
        .imm = 1,
        .range = .{ .min = @max(have.min, least), .max = 1 << 21 },
    });
    // Nobody can pay for more.
    try m.v.learn(len, .{ .max = limit });
    if (n.min > 0) try m.v.learn(off, .{ .max = limit });
}

/// Starts to use lane memory: clears the words that no piece covers.
pub fn open(m: *Machine) !void {
    if (m.s.real) return;
    m.s.real = true;
    for (m.s.pieces.items) |*piece| piece.dirty = true;
    _ = try m.effect(.{ .tag = .open, .block = 0, .a = m.s.words });
    const known: u32 = @intCast(@min(m.v.range(m.s.words).min, top / 32));
    var word: u32 = 0;
    while (word < known) : (word += 1) {
        if (covered(m.s, 32 * word, 32)) continue;
        const first = word;
        while (word < known and !covered(m.s, 32 * word, 32)) word += 1;
        _ = try m.effect(.{ .tag = .zero, .block = 0, .a = try m.int(first), .b = try m.int(word) });
    }
    // Every piece is dirty here, so clearing words that a piece covers loses nothing.
    if (m.v.constant(m.s.words)) |words| {
        if (words == known) return;
    }
    _ = try m.effect(.{ .tag = .zero, .block = 0, .a = try m.int(known), .b = m.s.words });
}

// ------------------------------------------------------------------ pieces

pub fn covered(s: *const State, at: u32, len: u32) bool {
    var next = at;
    for (s.pieces.items) |piece| {
        if (piece.end() <= next) continue;
        if (piece.at > next) break;
        next = piece.end();
        if (next >= at + len) return true;
    }
    return next >= at + len;
}

/// Shifts by whole bytes.
pub fn shift(v: *Values, op: @import("op.zig").Op, bytes: u32, id: Id) !Id {
    return fold.make(v, op, try v.int(8 * bytes), id, no);
}

/// The output of a call without the old bytes, once the output is known to be long enough.
fn settled(v: *Values, id: Id) !Id {
    const n = v.node(id);
    if (n.tag != .returned_over) return id;
    const size = try v.share(.{ .tag = .returndatasize, .block = 0, .range = .below(31) }, &.{});
    if (v.range(size).min < 32 * (n.imm + 1)) return id;
    return v.share(.{ .tag = .returned, .block = 0, .imm = n.imm }, &.{});
}

/// Bytes [from, to) of a piece as a number.
fn extract(v: *Values, piece: Piece, from: u32, to: u32) !Id {
    const low = try shift(v, .shr, piece.end() - to, try settled(v, piece.value));
    return fold.make(v, .@"and", low, try v.int(mask(@intCast(8 * (to - from)))), no);
}

/// Bytes [at, at + len) as a number, or null when lane memory has to be read. `len` is 1 to 32.
pub fn peek(v: *Values, s: *const State, at: u32, len: u32) !?Id {
    const end = at + len;
    var sum = try v.int(0);
    var next = at;
    for (s.pieces.items) |piece| {
        if (piece.end() <= at) continue;
        if (piece.at >= end) break;
        if (piece.at > next and s.real) return null;
        const from = @max(piece.at, at);
        const to = @min(piece.end(), end);
        const part = try extract(v, piece, from, to);
        sum = try fold.make(v, .@"or", try shift(v, .shl, end - to, part), sum, no);
        next = to;
    }
    return if (next < end and s.real) null else sum;
}

/// Bytes [at, at + len) as a number.
pub fn read(m: *Machine, at: u32, len: u32) !Id {
    if (try peek(m.v, m.s, at, len)) |id| return id;
    try flush(m, at, at + len);
    const word = try m.effect(.{ .tag = .mload, .block = 0, .a = try m.int(at) });
    const value = try shift(m.v, .shr, 32 - len, word);
    try put(m, .{ .at = at, .len = len, .value = value, .dirty = false });
    return value;
}

/// Removes what is known about [at, end).
fn cut(m: *Machine, at: u32, end: u32) !void {
    var out: std.ArrayList(Piece) = .empty;
    for (m.s.pieces.items) |piece| {
        if (piece.end() <= at or piece.at >= end) {
            try out.append(m.v.arena, piece);
            continue;
        }
        if (piece.at < at) try out.append(m.v.arena, .{
            .at = piece.at,
            .len = at - piece.at,
            .value = try extract(m.v, piece, piece.at, at),
            .dirty = piece.dirty,
        });
        if (piece.end() > end) try out.append(m.v.arena, .{
            .at = end,
            .len = piece.end() - end,
            .value = try extract(m.v, piece, end, piece.end()),
            .dirty = piece.dirty,
        });
    }
    m.s.pieces = out;
}

/// Replaces bytes by a piece.
pub fn put(m: *Machine, piece: Piece) !void {
    try cut(m, piece.at, piece.end());
    var i: usize = 0;
    while (i < m.s.pieces.items.len and m.s.pieces.items[i].at < piece.at) i += 1;
    try m.s.pieces.insert(m.v.arena, i, piece);
}

/// Brings lane memory up to date in every word with a dirty piece that overlaps [from, to).
pub fn flush(m: *Machine, from: u32, to: u32) !void {
    var next: u32 = 0;
    for (m.s.pieces.items) |*piece| {
        if (!piece.dirty or piece.end() <= from or piece.at >= to) continue;
        next = @max(next, piece.at / 32);
        while (next * 32 < piece.end()) : (next += 1) try store(m, next);
        piece.dirty = false;
    }
}

/// Stores the known bytes of an aligned word.
fn store(m: *Machine, word: u32) !void {
    const at = word * 32;
    var value = try m.int(0);
    var have: u32 = 0;
    for (m.s.pieces.items) |piece| {
        if (piece.end() <= at) continue;
        if (piece.at >= at + 32) break;
        const from = @max(piece.at, at);
        const to = @min(piece.end(), at + 32);
        const part = try shift(m.v, .shl, at + 32 - to, try extract(m.v, piece, from, to));
        value = try fold.make(m.v, .@"or", part, value, no);
        for (from - at..to - at) |i| have |= @as(u32, 1) << @intCast(i);
    }
    const bytes = if (have == far) no else try m.int(have);
    _ = try m.effect(.{ .tag = .put, .block = 0, .a = value, .b = bytes, .imm = word });
}

/// The bytes that an access can reach.
const Span = struct { from: u32, to: u32 };

fn span(m: *const Machine, off: Id, len: Id) Span {
    const at = m.v.range(off);
    const n = m.v.range(len);
    if (n.max == 0) return .{ .from = 0, .to = 0 };
    if (at.max >= far or n.max >= far or at.max + n.max >= far) {
        return .{ .from = @intCast(@min(at.min, far)), .to = far };
    }
    return .{ .from = @intCast(at.min), .to = @intCast(at.max + n.max) };
}

/// Checks that a computed offset leaves the reserved low memory alone.
pub fn guard(m: *Machine, off: Id) !void {
    const at = m.v.range(off);
    if (m.low == 0 or at.min >= m.low or at.max < m.low) return;
    try m.settle();
    _ = try m.effect(.{ .tag = .guard, .block = 0, .a = off, .imm = m.low });
    try m.v.learn(off, .{ .min = m.low });
}

/// Makes lane memory hold the current bytes of a computed range.
pub fn sync(m: *Machine, off: Id, len: Id) !void {
    try grow(m, off, len);
    const s = span(m, off, len);
    try flush(m, s.from, s.to);
}

/// Prepares a store to a computed range.
pub fn spill(m: *Machine, off: Id, len: Id) !void {
    try sync(m, off, len);
    const s = span(m, off, len);
    try cut(m, s.from, s.to);
}

// ------------------------------------------------------------------ opcodes

pub fn load(m: *Machine, off: Id) !Id {
    if (small(m, off)) |at| {
        try touch(m, at + 32);
        return read(m, at, 32);
    }
    try guard(m, off);
    try sync(m, off, try m.int(32));
    return m.effect(.{ .tag = .mload, .block = 0, .a = off });
}

/// MSTORE with len 32, MSTORE8 with len 1.
pub fn mstore(m: *Machine, off: Id, word: Id, len: u32) !void {
    const value = if (len == 32) word else try m.make(.@"and", word, try m.int(255));
    if (small(m, off)) |at| {
        try touch(m, at + len);
        return put(m, .{ .at = at, .len = len, .value = value, .dirty = true });
    }
    try guard(m, off);
    try spill(m, off, try m.int(len));
    _ = try m.effect(.{ .tag = if (len == 32) .mstore else .mstore8, .block = 0, .a = off, .b = value });
}

pub const Source = enum { calldata, code, memory, returndata };

fn perWord(m: *Machine, len: Id, rate: u32) !void {
    if (m.v.constant(len)) |n| {
        if (n <= 1 << 32) {
            m.gas += @as(u64, @intCast((n + 31) / 32)) * rate;
            return;
        }
    }
    try m.settle();
    _ = try m.effect(.{ .tag = .charge_words, .block = 0, .a = len, .imm = rate });
}

/// Word i of a source when it is a value, otherwise null.
fn sourceWord(m: *Machine, source: Source, code: anytype, src: Id, i: u32, len: u32) !?Id {
    const left = len - 32 * i;
    const n: u32 = @min(left, 32);
    switch (source) {
        .calldata => {
            const at = try m.make(.add, src, try m.int(32 * i));
            return try shift(m.v, .shr, 32 - n, try calldata(m, at));
        },
        .code => {
            const at = m.v.constant(src) orelse return null;
            const word = if (at > top) 0 else code.word(@as(u32, @intCast(at)) + 32 * i);
            return try m.int(word >> @intCast(8 * (32 - n)));
        },
        .memory => return try read(m, small(m, src).? + 32 * i, n),
        .returndata => {
            if (m.v.constant(src) != 0) return null;
            const word = try m.leaf(.returned, i, .{});
            return try shift(m.v, .shr, 32 - n, word);
        },
    }
}

/// 32 bytes of calldata.
pub fn calldata(m: *Machine, off: Id) !Id {
    return m.v.share(.{ .tag = .calldata, .block = 0, .a = off }, &.{});
}

/// Copies of constant size become values when they are short.
fn copyWords(m: *Machine, source: Source, code: anytype, dst: u32, src: Id, len: u32) !bool {
    const limit: u32 = if (source == .returndata) 128 else 256;
    if (len > limit) return false;
    switch (source) {
        .calldata => if (@addWithOverflow(m.v.range(src).max, 256)[1] != 0) return false,
        .code => if (m.v.constant(src) == null) return false,
        .memory => {
            const from = small(m, src) orelse return false;
            try touch(m, from + len);
        },
        .returndata => if (m.v.constant(src) != 0) return false,
    }
    try touch(m, dst + len);
    var values: [8]Id = undefined;
    const count = (len + 31) / 32;
    for (values[0..count], 0..) |*value, i| {
        value.* = (try sourceWord(m, source, code, src, @intCast(i), len)).?;
    }
    for (values[0..count], 0..) |value, i| {
        const at: u32 = @intCast(32 * i);
        try put(m, .{ .at = dst + at, .len = @min(len - at, 32), .value = value, .dirty = true });
    }
    return true;
}

pub fn copy(m: *Machine, source: Source, code: anytype, dst: Id, src: Id, len: Id) !void {
    try perWord(m, len, 3);
    if (m.v.range(len).max == 0) return;
    if (small(m, len)) |n| if (small(m, dst)) |at| {
        if (try copyWords(m, source, code, at, src, n)) return;
    };
    if (m.v.constant(dst) == null) try guard(m, dst);
    if (source == .memory) {
        if (m.v.constant(src) == null) try guard(m, src);
        try sync(m, src, len);
    }
    try spill(m, dst, len);
    const tag: ir.Tag = switch (source) {
        .calldata => .copy_calldata,
        .code => .copy_code,
        .memory => .copy_memory,
        .returndata => .copy_returndata,
    };
    _ = try m.effect(.{ .tag = tag, .block = 0, .a = dst, .b = src, .c = len });
}

/// The words of a constant range, the last one filled with zeros, or null when they are not all
/// known.
pub fn message(m: *Machine, at: u32, len: u32) !?[]Id {
    if (m.s.real and !covered(m.s, at, len)) return null;
    const out = try m.v.arena.alloc(Id, (len + 31) / 32);
    for (out, 0..) |*word, i| {
        const off: u32 = @intCast(32 * i);
        const n: u32 = @min(len - off, 32);
        word.* = try shift(m.v, .shl, 32 - n, (try peek(m.v, m.s, at + off, n)).?);
    }
    return out;
}

/// Longest message whose words are hashed as values.
const hash_limit = 512;

pub fn keccak(m: *Machine, off: Id, len: Id) !Id {
    try perWord(m, len, 6);
    if (small(m, len)) |n| {
        const at = small(m, off) orelse if (n == 0) 0 else far;
        if (at <= top and n <= hash_limit) {
            if (n > 0) try touch(m, at + n);
            if (try message(m, at, n)) |list| return hash(m, list, n);
        }
    }
    if (m.v.constant(off) == null) try guard(m, off);
    try sync(m, off, len);
    return m.effect(.{ .tag = .hash_memory, .block = 0, .a = off, .b = len });
}

fn hash(m: *Machine, list: []const Id, len: u32) !Id {
    var bytes: [hash_limit]u8 = undefined;
    const known = for (list, 0..) |id, i| {
        const value = m.v.constant(id) orelse break false;
        std.mem.writeInt(u256, bytes[32 * i ..][0..32], value, .big);
    } else true;
    if (!known) return m.v.share(.{ .tag = .hash, .block = 0, .imm = len }, list);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(bytes[0..len], &digest, .{});
    return m.int(std.mem.readInt(u256, &digest, .big));
}
