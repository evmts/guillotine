//! Scripted operations shared by the host tests and shaders/state_unit.metal.
const std = @import("std");
const gpu = @import("gpu");
const abi = gpu.abi;

/// The numbers appear in the switch statements of shaders/state_unit.metal.
pub const Code = enum(u32) {
    /// Reports what tx_begin prepared. `b` selects the part.
    run = 1,
    balance = 2,
    nonce = 3,
    code = 4,
    empty = 5,
    has_storage = 6,
    warm = 7,
    get = 8,
    debit = 9,
    credit = 10,
    set_nonce = 11,
    created = 12,
    mark_created = 13,
    destroy = 14,
    /// Creates `a` code bytes from seed `b` and installs them. An odd seed hashes at once.
    set_code = 15,
    init_begin = 16,
    init_end = 17,
    sload = 18,
    original = 19,
    sstore = 20,
    tload = 21,
    tstore = 22,
    mark = 23,
    revert = 24,
    commit = 25,
    refund = 26,
    log = 27,
    step = 28,
    create_address = 29,
    create2_address = 30,
    output = 31,
    finish = 32,
    fault = 33,
    /// Compares the balance with `value`.
    covers = 34,
};

/// `ScriptOp` of the kernel.
pub const Op = extern struct {
    code: Code,
    a: u32 = 0,
    b: u32 = 0,
    addr: abi.Addr = .{},
    key: abi.U256 = .{},
    value: abi.U256 = .{},
};

/// `ScriptOut` of the kernel.
pub const Out = extern struct {
    a: u32 = 0,
    b: u32 = 0,
    c: u32 = 0,
    d: u32 = 0,
    value: abi.U256 = .{},
};

pub fn toAddr(value: u160) abi.Addr {
    return .{ .w = @bitCast(value) };
}
pub fn toInt(addr: abi.Addr) u160 {
    return @bitCast(addr.w);
}

fn mix(h0: u32, w0: u32) u32 {
    const w = std.math.rotl(u32, w0 *% 0xcc9e2d51, 15) *% 0x1b873593;
    return std.math.rotl(u32, h0 ^ w, 13) *% 5 +% 0xe6546b64;
}
fn fmix(h0: u32) u32 {
    var h = h0;
    h = (h ^ (h >> 16)) *% 0x85ebca6b;
    h = (h ^ (h >> 13)) *% 0xc2b2ae35;
    return h ^ (h >> 16);
}

/// Word `i` of the pseudo-random code with the given seed (`script_word`).
pub fn word(seed: u32, i: u32) u32 {
    const w: [4]u8 = @bitCast(fmix(mix(seed, i)));
    const s = fmix(@as(u32, @bitCast(w)) ^ 0x5bd1e995);
    var out = w;
    for (&out, 0..) |*b, k| {
        switch (@as(u2, @truncate(s >> @intCast(2 * k)))) {
            0 => b.* = 0x5b,
            1 => b.* = 0x60 + (b.* & 31),
            else => {},
        }
    }
    return @bitCast(out);
}

/// The first `len` bytes of that code.
pub fn codeBytes(arena: std.mem.Allocator, seed: u32, len: u32) ![]u8 {
    const out = try arena.alloc(u8, len);
    for (out, 0..) |*b, i| {
        const w: [4]u8 = @bitCast(word(seed, @intCast(i / 4)));
        b.* = w[i % 4];
    }
    return out;
}

/// Word `i` of a byte string in wire order, zero past the end.
pub fn wordAt(bytes: []const u8, i: usize) u32 {
    var w: [4]u8 = @splat(0);
    for (&w, 4 * i..) |*b, at| {
        if (at < bytes.len) b.* = bytes[at];
    }
    return @bitCast(w);
}

/// Bitmap of the JUMPDEST bytes that are not push data, at least one word.
pub fn jumpdests(arena: std.mem.Allocator, bytes: []const u8) ![]u32 {
    const out = try arena.alloc(u32, bytes.len / 32 + 1);
    @memset(out, 0);
    var pc: usize = 0;
    while (pc < bytes.len) : (pc += 1) {
        const op = bytes[pc];
        if (op == 0x5b) out[pc / 32] |= @as(u32, 1) << @intCast(pc % 32);
        if (op >= 0x60 and op <= 0x7f) pc += op - 0x5f;
    }
    return out;
}

pub fn keccak(bytes: []const u8) u256 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(bytes, &out, .{});
    return std.mem.readInt(u256, &out, .big);
}
