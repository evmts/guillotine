//! Host mirror of shaders/abi.h. Every field is a 32-bit word, so the layouts match
//! by construction; the tests check the sizes and the device test checks the offsets.
const std = @import("std");

pub const version: u32 = 1;
pub const none: u32 = 0xffff_ffff;

pub const U256 = extern struct {
    l: [8]u32 = @splat(0),

    pub fn from(value: u256) U256 {
        return .{ .l = @bitCast(value) };
    }
    pub fn int(self: U256) u256 {
        return @bitCast(self.l);
    }
};

pub const Addr = extern struct {
    w: [5]u32 = @splat(0),

    /// Converts from the wire order used by `types.Address`.
    pub fn from(bytes: [20]u8) Addr {
        const hi = std.mem.readInt(u64, bytes[0..8], .big);
        const mid = std.mem.readInt(u64, bytes[8..16], .big);
        const lo = std.mem.readInt(u32, bytes[16..20], .big);
        return .{ .w = .{
            lo,
            @truncate(mid),
            @truncate(mid >> 32),
            @truncate(hi),
            @truncate(hi >> 32),
        } };
    }
    pub fn wire(self: Addr) [20]u8 {
        var out: [20]u8 = undefined;
        std.mem.writeInt(u64, out[0..8], @as(u64, self.w[4]) << 32 | self.w[3], .big);
        std.mem.writeInt(u64, out[8..16], @as(u64, self.w[2]) << 32 | self.w[1], .big);
        std.mem.writeInt(u32, out[16..20], self.w[0], .big);
        return out;
    }
};

pub const tx_create: u32 = 0x100;

pub const Tx = extern struct {
    from: Addr,
    to: Addr = .{},
    flags: u32 = 0,
    gas_limit: u32,
    nonce: [2]u32 = @splat(0),
    value: U256 = .{},
    max_fee: [4]u32 = @splat(0),
    tip: [4]u32 = @splat(0),
    data_off: u32 = 0,
    data_len: u32 = 0,
    acl_off: u32 = 0,
    acl_words: u32 = 0,
    reserved: [2]u32 = @splat(0),
};

pub const Group = extern struct { first: u32, count: u32 };

pub const AccountRec = extern struct {
    addr: Addr = .{},
    code: u32 = 0,
    nonce: [2]u32 = @splat(0),
    balance: U256 = .{},
};

pub const SlotRec = extern struct {
    addr: Addr = .{},
    reserved: [3]u32 = @splat(0),
    key: U256 = .{},
    value: U256 = .{},
};

pub const CodeRec = extern struct {
    off: u32 = 0,
    len: u32 = 0,
    jumpdests: u32 = 0,
    jit: u32 = 0,
    hash: U256 = .{},
    flags: u32 = 0,
    reserved: [3]u32 = @splat(0),
};
pub const code_delegation: u32 = 1;
pub const acct_storage: u32 = 0x8000_0000;
pub const code_lane: u32 = 0x4000_0000;
pub const code_mask: u32 = 0x00ff_ffff;

pub const ix_pending: u32 = 0x8000_0000;
pub const ix_id_mask: u32 = 0x00ff_ffff;
pub const probe_max: u32 = 256;

pub const Receipt = extern struct {
    status: u32 = 0,
    gas_used: u32 = 0,
    gas_refund: u32 = 0,
    out_off: u32 = 0,
    out_len: u32 = 0,
    log_off: u32 = 0,
    log_count: u32 = 0,
    log_words: u32 = 0,
    created: Addr = .{},
    steps: u32 = 0,
    detail: u32 = 0,
    group: u32 = 0,
};
pub const rc_coinbase: u32 = 0x8000_0000;
pub const log_header: u32 = 7;

pub const Access = extern struct {
    kind: u32,
    group: u32,
    id: u32,
    addr: Addr,
    key: U256,
    value: U256,
};
pub const acc_slot: u32 = 1;
pub const acc_write: u32 = 2;
pub const acc_bal: u32 = 4;
pub const acc_code: u32 = 8;
pub const acc_code_write: u32 = 16;
pub const acc_new: u32 = 32;
pub const acc_add: u32 = 64;
pub const acc_spend: u32 = 128;
pub const acc_pay: u32 = 256;

/// Word layout of the counter buffer (GE_CT_*).
pub const Counters = extern struct {
    access: u32 = 0,
    log: u32 = 0,
    out: u32 = 0,
    accts: u32 = 0,
    slots: u32 = 0,
    codes: u32 = 0,
    code_bytes: u32 = 0,
    jump_words: u32 = 0,
    conflicts: u32 = 0,
    unsupported: u32 = 0,
    retry: u32 = 0,
    coinbase: u32 = 0,
    fault: u32 = 0,
    committed: u32 = 0,
    next: u32 = 0,
    suspended: u32 = 0,
};

pub const pf_serial: u32 = 1;
pub const pf_resume: u32 = 2;
pub const pf_suspend: u32 = 4;
pub const cell_words: u32 = 1;
pub const cell_acct: u32 = 4;
pub const cell_shift: u5 = 20;
pub const cell_mask: u32 = 0xf_ffff;

pub const Params = extern struct {
    coinbase: Addr = .{},
    fork: u32 = 2,
    number: [2]u32 = @splat(0),
    timestamp: [2]u32 = @splat(0),
    block_gas: [2]u32 = @splat(0),
    chain_id: [2]u32 = @splat(0),
    base_fee: [4]u32 = @splat(0),
    blob_fee: [4]u32 = @splat(0),
    prevrandao: U256 = .{},
    tx_count: u32 = 0,
    group_base: u32 = 0,
    group_count: u32 = 0,
    lanes: u32 = 0,
    epoch: u32 = 0,
    flags: u32 = 0,
    acct_mask: u32 = 0,
    slot_mask: u32 = 0,
    acct_cap: u32 = 0,
    slot_cap: u32 = 0,
    code_cap: u32 = 0,
    code_bytes_cap: u32 = 0,
    jump_words_cap: u32 = 0,
    hash_seed: u32 = 0,
    access_cap: u32 = 0,
    log_cap: u32 = 0,
    out_cap: u32 = 0,
    stack_cap: u32 = 0,
    mem_cap: u32 = 0,
    ov_acct_cap: u32 = 0,
    ov_slot_cap: u32 = 0,
    journal_cap: u32 = 0,
    frame_cap: u32 = 0,
    lane_log_cap: u32 = 0,
    lane_code_cap: u32 = 0,
    step_budget: u32 = 0,
    reserved: [8]u32 = @splat(0),
};

/// GPU addresses bound at buffer(0), in the order of `struct Gpu`.
pub const Gpu = extern struct {
    txs: u64 = 0,
    data: u64 = 0,
    aux: u64 = 0,
    groups: u64 = 0,
    order: u64 = 0,
    accts: u64 = 0,
    slots: u64 = 0,
    acct_index: u64 = 0,
    slot_index: u64 = 0,
    codes: u64 = 0,
    code: u64 = 0,
    jumpdests: u64 = 0,
    blockhashes: u64 = 0,
    receipts: u64 = 0,
    access: u64 = 0,
    logs: u64 = 0,
    out: u64 = 0,
    counters: u64 = 0,
    acct_cells: u64 = 0,
    slot_cells: u64 = 0,
    lane_stack: u64 = 0,
    lane_mem: u64 = 0,
    lane_overlay: u64 = 0,
    lane_journal: u64 = 0,
    lane_frames: u64 = 0,
    lane_logs: u64 = 0,
    lane_code: u64 = 0,
    lane_save: u64 = 0,
    spare: [4]u64 = @splat(0),
};

fn mix(h0: u32, w0: u32) u32 {
    var w = w0 *% 0xcc9e2d51;
    w = std.math.rotl(u32, w, 15);
    w *%= 0x1b873593;
    const h = std.math.rotl(u32, h0 ^ w, 13);
    return h *% 5 +% 0xe6546b64;
}

fn fmix(h0: u32) u32 {
    var h = h0;
    h ^= h >> 16;
    h *%= 0x85ebca6b;
    h ^= h >> 13;
    h *%= 0xc2b2ae35;
    return h ^ (h >> 16);
}

/// Same function as `ge_hash_addr`.
pub fn hashAddr(seed: u32, addr: Addr) u32 {
    var h = seed;
    for (addr.w) |w| h = mix(h, w);
    return fmix(h);
}

/// Same function as `ge_hash_slot`.
pub fn hashSlot(seed: u32, addr: Addr, key: U256) u32 {
    var h = seed;
    for (addr.w) |w| h = mix(h, w);
    for (key.l) |w| h = mix(h, w);
    return fmix(h);
}

comptime {
    std.debug.assert(@sizeOf(Tx) == 144);
    std.debug.assert(@sizeOf(AccountRec) == 64);
    std.debug.assert(@sizeOf(SlotRec) == 96);
    std.debug.assert(@sizeOf(CodeRec) == 64);
    std.debug.assert(@sizeOf(Receipt) == 64);
    std.debug.assert(@sizeOf(Access) == 96);
    std.debug.assert(@sizeOf(Counters) == 64);
    std.debug.assert(@sizeOf(Params) == 256);
    std.debug.assert(@sizeOf(Gpu) == 256);
}

test "address and word conversions round trip" {
    var wire: [20]u8 = undefined;
    for (&wire, 0..) |*b, i| b.* = @intCast(i + 1);
    const addr = Addr.from(wire);
    try std.testing.expectEqual(@as(u32, 0x11121314), addr.w[0]);
    try std.testing.expectEqualSlices(u8, &wire, &addr.wire());
    const n: u256 = 0x0102030405060708_1112131415161718_2122232425262728_3132333435363738;
    try std.testing.expectEqual(n, U256.from(n).int());
    try std.testing.expectEqual(@as(u32, 0x35363738), U256.from(n).l[0]);
}
