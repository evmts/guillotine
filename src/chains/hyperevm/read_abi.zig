//! HyperCore read precompile addresses, gas formulas, and the strict ABI call codec.
//!
//! See `read_precompiles.zig` for the sources of every rule encoded here.

const std = @import("std");
const primitives = @import("voltaire");
const core_state = @import("core_state.zig");
const hardforks = @import("hardforks.zig");

pub const Address = primitives.Address;
pub const CoreState = core_state.CoreState;
pub const HlSpecId = hardforks.HlSpecId;

/// First read precompile address (`0x...0800`).
pub const FIRST_ADDRESS: u16 = 0x800;
/// Highest read precompile address live on mainnet at block 53,151,056.
pub const HIGHEST_ADDRESS: u16 = 0x814;
/// Number of warm read precompile addresses (`0x800..=0x814`).
pub const ADDRESS_COUNT: usize = HIGHEST_ADDRESS - FIRST_ADDRESS + 1;

/// Read precompiles with a modeled result. `0x811`, `0x812` and `0x814` are live but only
/// answer through `CoreState.recorded`.
pub const ReadPrecompile = enum(u16) {
    position = 0x800,
    spot_balance = 0x801,
    vault_equity = 0x802,
    withdrawable = 0x803,
    delegations = 0x804,
    delegator_summary = 0x805,
    mark_px = 0x806,
    oracle_px = 0x807,
    spot_px = 0x808,
    l1_block_number = 0x809,
    perp_asset_info = 0x80a,
    spot_info = 0x80b,
    token_info = 0x80c,
    token_supply = 0x80d,
    bbo = 0x80e,
    account_margin_summary = 0x80f,
    core_user_exists = 0x810,
    position2 = 0x813,

    pub fn address(self: ReadPrecompile) Address {
        return Address.fromU256(@backingInt(self));
    }
};

/// Low 16 bits of `address` when it is a read precompile address, else null.
pub fn precompileIndex(address: Address) ?u16 {
    if (!std.mem.allEqual(u8, address.bytes[0..18], 0)) return null;
    const low = std.mem.readInt(u16, address.bytes[18..20], .big);
    if (low < FIRST_ADDRESS or low > HIGHEST_ADDRESS) return null;
    return low;
}

/// Gas charged by a successful read precompile call.
pub fn gasCost(spec: HlSpecId, input_len: usize, output_len: usize) u64 {
    const len: u64 = @as(u64, input_len) +| @as(u64, output_len);
    return switch (spec) {
        .V1 => 2_000 +| 65 *| len,
        .V2 => 1_000 +| 33 *| len,
    };
}

/// Outcome of a read precompile call.
pub const Outcome = union(enum) {
    /// The call fails and consumes all gas passed to the precompile frame.
    halt,
    /// The call succeeds. `output` is owned by the caller's allocator.
    ok: struct { gas_used: u64, output: []u8 },
};

pub const Error = error{ Invalid, OutOfGas } || std.mem.Allocator.Error;

pub const Call = struct {
    allocator: std.mem.Allocator,
    state: *const CoreState,
    spec: HlSpecId,
    input: []const u8,
    gas_limit: u64,
    out: []u8 = &.{},
    pos: usize = 0,
    gas_used: u64 = 0,

    pub fn arg(self: *const Call, comptime T: type, index: usize) Error!T {
        const end = (index + 1) * 32;
        if (end > self.input.len) return error.Invalid;
        const value = std.mem.readInt(u256, self.input[index * 32 ..][0..32], .big);
        if (T == Address) {
            if (value >> 160 != 0) return error.Invalid;
            return .{ .bytes = self.input[index * 32 + 12 ..][0..20].* };
        }
        return std.math.cast(T, value) orelse error.Invalid;
    }

    /// Charge gas for `words` output words and allocate the zeroed output buffer.
    pub fn begin(self: *Call, words: usize) Error!void {
        const len = words * 32;
        self.gas_used = gasCost(self.spec, self.input.len, len);
        if (self.gas_used > self.gas_limit) return error.OutOfGas;
        self.out = try self.allocator.alloc(u8, len);
        @memset(self.out, 0);
        self.pos = 0;
    }

    pub fn uint(self: *Call, value: u256) void {
        std.mem.writeInt(u256, self.out[self.pos..][0..32], value, .big);
        self.pos += 32;
    }

    pub fn int(self: *Call, value: i64) void {
        self.uint(@bitCast(@as(i256, value)));
    }

    pub fn addr(self: *Call, value: Address) void {
        self.uint(std.mem.readInt(u160, &value.bytes, .big));
    }

    pub fn string(self: *Call, value: []const u8) void {
        self.uint(value.len);
        @memcpy(self.out[self.pos..][0..value.len], value);
        self.pos += stringWords(value) * 32;
    }

    pub fn finish(self: *const Call) Outcome {
        return .{ .ok = .{ .gas_used = self.gas_used, .output = self.out } };
    }
};

pub fn stringWords(value: []const u8) usize {
    return (value.len + 31) / 32;
}

const testing = std.testing;

test "HyperEvm read precompile gas: documented V1 formula and live-measured V2 formula" {
    try testing.expectEqual(@as(u64, 2_000 + 65 * 64), gasCost(.V1, 32, 32));
    // Live mainnet block 53,151,056: l1BlockNumber 2056, oraclePx 3112, spotBalance 6280,
    // tokenInfo(150) 18952, l1BlockNumber with 1/5/31 input bytes 2089/2221/3079.
    try testing.expectEqual(@as(u64, 2_056), gasCost(.V2, 0, 32));
    try testing.expectEqual(@as(u64, 3_112), gasCost(.V2, 32, 32));
    try testing.expectEqual(@as(u64, 6_280), gasCost(.V2, 64, 96));
    try testing.expectEqual(@as(u64, 18_952), gasCost(.V2, 32, 512));
    try testing.expectEqual(@as(u64, 2_089), gasCost(.V2, 1, 32));
    try testing.expectEqual(@as(u64, 2_221), gasCost(.V2, 5, 32));
    try testing.expectEqual(@as(u64, 3_079), gasCost(.V2, 31, 32));
    try testing.expectEqual(std.math.maxInt(u64), gasCost(.V2, std.math.maxInt(usize), 32));
}

test "HyperEvm read precompile address range" {
    try testing.expectEqual(@as(?u16, 0x800), precompileIndex(Address.fromU256(0x800)));
    try testing.expectEqual(@as(?u16, 0x814), precompileIndex(Address.fromU256(0x814)));
    try testing.expect(precompileIndex(Address.fromU256(0x7ff)) == null);
    try testing.expect(precompileIndex(Address.fromU256(0x815)) == null);
    try testing.expect(precompileIndex(Address.fromU256((1 << 150) | 0x800)) == null);
    try testing.expectEqual(@as(usize, 21), ADDRESS_COUNT);
    try testing.expect(ReadPrecompile.oracle_px.address().equals(Address.fromU256(0x807)));
}
