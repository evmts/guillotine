//! Metered storage context shared by the Tempo native precompiles.
//!
//! Mirrors `tempoxyz/tempo` `crates/precompiles/src/storage/evm.rs`
//! (`EvmPrecompileStorageProvider`) at T0: every storage read, write, transient
//! access, account load and log is charged at the Osaka EVM price, and native
//! precompile writes surface no refund before T4. Slot derivation follows the
//! Solidity layout the upstream `#[contract]` macro generates
//! (`crates/precompiles/tests/storage_tests/solidity/testdata/*.layout.json`).

const std = @import("std");
const primitives = @import("voltaire");
const hardforks = @import("hardforks.zig");

pub const Address = primitives.Address;
pub const TempoSpecId = hardforks.TempoSpecId;
const Keccak256 = std.crypto.hash.sha3.Keccak256;

pub const WARM_READ_GAS: u64 = 100;
pub const COLD_SLOAD_EXTRA_GAS: u64 = 2_000;
pub const COLD_ACCOUNT_EXTRA_GAS: u64 = 2_500;
pub const SSTORE_SET_EXTRA_GAS: u64 = 19_900;
pub const SSTORE_RESET_EXTRA_GAS: u64 = 2_800;
pub const COLD_SSTORE_EXTRA_GAS: u64 = 2_100;
pub const LOG_GAS: u64 = 375;
pub const LOG_TOPIC_GAS: u64 = 375;
pub const LOG_DATA_GAS: u64 = 8;
/// Longest revert payload a modeled precompile produces: selector + 3 words.
pub const REVERT_MAX: usize = 100;
/// Longest return payload a modeled precompile produces (two ABI words).
pub const OUT_MAX: usize = 64;

pub const SlotRead = struct { value: u256, original: u256, is_cold: bool };
pub const AccountRead = struct { has_code: bool, is_cold: bool };

/// State a precompile runs against. Reads report EIP-2929 warmth; writes are journaled
/// by the implementation, so a reverted call leaves no trace.
pub const State = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        sload: *const fn (ctx: *anyopaque, address: Address, slot: u256) anyerror!SlotRead,
        sstore: *const fn (ctx: *anyopaque, address: Address, slot: u256, value: u256) anyerror!void,
        emit_log: *const fn (ctx: *anyopaque, address: Address, topics: []const u256, data: []const u8) anyerror!void,
        account: *const fn (ctx: *anyopaque, address: Address) anyerror!AccountRead,
    };
};

/// Failures of a metered precompile call. `Revert` carries `Ctx.revert_data`;
/// `Unmodeled` means upstream defines behavior this module does not implement, and
/// the host must abort the transaction instead of guessing.
pub const Error = error{ OutOfGas, Revert, Halt, Unmodeled };

/// One precompile invocation: state handle, fork, gas meter and revert payload.
pub const Ctx = struct {
    state: State,
    spec: TempoSpecId = TempoSpecId.HOST,
    /// Protocol-level calls (fee collection, nonce bump) run unmetered.
    metered: bool = true,
    is_static: bool = false,
    gas_left: u64 = 0,
    /// Block beneficiary, read by `setValidatorToken`.
    beneficiary: Address = primitives.ZERO_ADDRESS,
    timestamp: u64 = 0,
    revert_data: [REVERT_MAX]u8 = undefined,
    revert_len: usize = 0,
    /// ABI return data of a successful call.
    out: [OUT_MAX]u8 = undefined,
    out_len: usize = 0,

    pub fn charge(self: *Ctx, gas: u64) Error!void {
        if (!self.metered) return;
        if (self.gas_left < gas) {
            self.gas_left = 0;
            return error.OutOfGas;
        }
        self.gas_left -= gas;
    }

    /// `input_cost`: per 32-byte calldata word.
    pub fn chargeInput(self: *Ctx, len: usize) Error!void {
        const words: u64 = (@as(u64, len) + 31) / 32;
        try self.charge(words *| self.spec.precompileInputWordCost());
    }

    /// `sload_inner`: warm read plus the cold surcharge on first access.
    pub fn sload(self: *Ctx, address: Address, slot: u256) anyerror!u256 {
        const read = try self.state.vtable.sload(self.state.ctx, address, slot);
        try self.charge(WARM_READ_GAS);
        if (read.is_cold) try self.charge(COLD_SLOAD_EXTRA_GAS);
        return read.value;
    }

    /// `sstore_inner`: static cost plus the EIP-2200/2929 dynamic cost, no refund.
    pub fn sstore(self: *Ctx, address: Address, slot: u256, value: u256) anyerror!void {
        if (self.is_static) return error.Halt;
        const read = try self.state.vtable.sload(self.state.ctx, address, slot);
        try self.state.vtable.sstore(self.state.ctx, address, slot, value);
        try self.charge(WARM_READ_GAS);
        try self.charge(sstoreDynamicGas(read, value));
    }

    /// `tload` / `tstore` cost. The modeled precompiles keep no transient state of
    /// their own; this prices the upstream keychain probe on every transfer.
    pub fn chargeTransientAccess(self: *Ctx) Error!void {
        try self.charge(WARM_READ_GAS);
    }

    /// `with_account_info`: warm read plus the cold account surcharge.
    pub fn hasCode(self: *Ctx, address: Address) anyerror!bool {
        const read = try self.state.vtable.account(self.state.ctx, address);
        try self.charge(WARM_READ_GAS);
        if (read.is_cold) try self.charge(COLD_ACCOUNT_EXTRA_GAS);
        return read.has_code;
    }

    /// `emit_event`: `LOG` base, per-topic and per-byte cost.
    pub fn emit(self: *Ctx, address: Address, topics: []const u256, data: []const u8) anyerror!void {
        if (self.is_static) return error.Halt;
        const data_gas = @as(u64, data.len) *| LOG_DATA_GAS;
        try self.charge(LOG_GAS +| LOG_TOPIC_GAS *| @as(u64, topics.len) +| data_gas);
        try self.state.vtable.emit_log(self.state.ctx, address, topics, data);
    }

    /// Revert with a bare 4-byte custom error.
    pub fn revert(self: *Ctx, sel: [4]u8) Error {
        return self.revertWords(sel, &.{});
    }

    /// Revert with a custom error and up to three ABI words.
    pub fn revertWords(self: *Ctx, sel: [4]u8, words: []const u256) Error {
        const count: usize = @min(words.len, 3);
        @memcpy(self.revert_data[0..4], &sel);
        for (words[0..count], 0..) |word, idx| {
            std.mem.writeInt(u256, self.revert_data[4 + idx * 32 ..][0..32], word, .big);
        }
        self.revert_len = 4 + count * 32;
        return error.Revert;
    }

    /// Revert with empty data (ABI decode failure).
    pub fn revertEmpty(self: *Ctx) Error {
        self.revert_len = 0;
        return error.Revert;
    }

    /// Set the return data to `words`, ABI-encoded.
    pub fn ret(self: *Ctx, words: []const u256) void {
        const count: usize = @min(words.len, OUT_MAX / 32);
        for (words[0..count], 0..) |word, idx| {
            std.mem.writeInt(u256, self.out[idx * 32 ..][0..32], word, .big);
        }
        self.out_len = count * 32;
    }

    pub fn output(self: *const Ctx) []const u8 {
        return self.out[0..self.out_len];
    }

    pub fn revertData(self: *const Ctx) []const u8 {
        return self.revert_data[0..self.revert_len];
    }
};

/// `sstore_dynamic_gas` for Istanbul and later.
pub fn sstoreDynamicGas(read: SlotRead, new: u256) u64 {
    var gas: u64 = if (read.is_cold) COLD_SSTORE_EXTRA_GAS else 0;
    if (new == read.value or read.original != read.value) return gas;
    gas += if (read.original == 0) SSTORE_SET_EXTRA_GAS else SSTORE_RESET_EXTRA_GAS;
    return gas;
}

pub fn addressWord(address: Address) u256 {
    return std.mem.readInt(u160, &address.bytes, .big);
}

pub fn wordAddress(word: u256) Address {
    var out: Address = undefined;
    std.mem.writeInt(u160, &out.bytes, @truncate(word), .big);
    return out;
}

pub fn keccakWords(words: []const u256) u256 {
    var hasher = Keccak256.init(.{});
    for (words) |word| {
        var buf: [32]u8 = undefined;
        std.mem.writeInt(u256, &buf, word, .big);
        hasher.update(&buf);
    }
    var out: [32]u8 = undefined;
    hasher.final(&out);
    return std.mem.readInt(u256, &out, .big);
}

/// Solidity mapping slot: `keccak256(pad32(key) ++ pad32(base))`.
pub fn mapSlot(key: u256, base: u256) u256 {
    return keccakWords(&.{ key, base });
}

/// Nested mapping slot `base[outer][inner]`.
pub fn mapSlot2(outer: u256, inner: u256, base: u256) u256 {
    return mapSlot(inner, mapSlot(outer, base));
}

/// Read a Solidity `string` and report whether it equals `expected`. Charges one
/// `SLOAD` for a short string and one per data word for a long one, as upstream does.
pub fn stringEquals(ctx: *Ctx, address: Address, slot: u256, expected: []const u8) anyerror!bool {
    const head = try ctx.sload(address, slot);
    if (head & 1 == 0) {
        const len: usize = @intCast((head & 0xff) / 2);
        if (len > 31) return false;
        var buf: [32]u8 = undefined;
        std.mem.writeInt(u256, &buf, head, .big);
        return std.mem.eql(u8, buf[0..len], expected);
    }
    const len = (head - 1) / 2;
    const data_slot = keccakWords(&.{slot});
    var equal = len == expected.len;
    var offset: u256 = 0;
    var idx: u256 = 0;
    while (offset < len) : ({
        offset += 32;
        idx += 1;
    }) {
        const word = try ctx.sload(address, data_slot +% idx);
        if (!equal) continue;
        var buf: [32]u8 = undefined;
        std.mem.writeInt(u256, &buf, word, .big);
        const start: usize = @intCast(offset);
        const take = @min(32, expected.len - start);
        equal = std.mem.eql(u8, buf[0..take], expected[start .. start + take]);
    }
    return equal;
}

/// Encode a short (at most 31 byte) Solidity string slot value.
pub fn shortString(comptime text: []const u8) u256 {
    if (text.len > 31) @compileError("short string holds at most 31 bytes");
    var buf: [32]u8 = @splat(0);
    @memcpy(buf[0..text.len], text);
    buf[31] = @intCast(text.len * 2);
    return std.mem.readInt(u256, &buf, .big);
}

const testing = std.testing;
const MemState = @import("mem_state_test.zig").MemState;

test "Ctx meters SLOAD, SSTORE, account loads and logs at Osaka prices" {
    var mem = MemState.init(testing.allocator);
    defer mem.deinit();
    const token = Address.fromU256(0x20C0);
    try mem.set(token, 7, 5);
    var ctx = Ctx{ .state = mem.state(), .gas_left = 1_000_000 };

    try testing.expectEqual(@as(u256, 5), try ctx.sload(token, 7));
    try testing.expectEqual(@as(u64, 1_000_000 - 2_100), ctx.gas_left);
    _ = try ctx.sload(token, 7);
    try testing.expectEqual(@as(u64, 1_000_000 - 2_200), ctx.gas_left);

    // Warm reset (5 -> 9): 100 + 2,800. Dirty rewrite: 100. Cold set (0 -> 1): 100 + 19,900 + 2,100.
    ctx.gas_left = 100_000;
    try ctx.sstore(token, 7, 9);
    try testing.expectEqual(@as(u64, 100_000 - 2_900), ctx.gas_left);
    try ctx.sstore(token, 7, 11);
    try testing.expectEqual(@as(u64, 100_000 - 3_000), ctx.gas_left);
    try ctx.sstore(token, 8, 1);
    try testing.expectEqual(@as(u64, 100_000 - 3_000 - 22_100), ctx.gas_left);

    ctx.gas_left = 10_000;
    try testing.expect(!try ctx.hasCode(token));
    try testing.expectEqual(@as(u64, 10_000 - 2_600), ctx.gas_left);
    try ctx.emit(token, &.{ 1, 2, 3 }, &(@as([32]u8, @splat(0))));
    try testing.expectEqual(@as(u64, 10_000 - 2_600 - 1_756), ctx.gas_left);
    try ctx.chargeInput(68);
    try testing.expectEqual(@as(u64, 10_000 - 2_600 - 1_756 - 18), ctx.gas_left);

    ctx.gas_left = 99;
    try testing.expectError(error.OutOfGas, ctx.sload(token, 7));
    try testing.expectEqual(@as(u64, 0), ctx.gas_left);

    ctx.is_static = true;
    try testing.expectError(error.Halt, ctx.sstore(token, 7, 1));
    ctx.metered = false;
    try ctx.charge(std.math.maxInt(u64));
}

test "mapping slots, strings and revert payloads" {
    // keccak256(abi.encode(uint256(1), uint256(0))): the canonical Solidity mapping example.
    try testing.expectEqual(
        @as(u256, 0xada5013122d395ba3c54772283fb069b10426056ef8ca54750cb9bb552a59e7d),
        mapSlot(1, 0),
    );
    try testing.expectEqual(mapSlot(2, mapSlot(1, 5)), mapSlot2(1, 2, 5));
    const a = Address.fromU256(0xA11CE);
    try testing.expect(wordAddress(addressWord(a)).equals(a));

    var mem = MemState.init(testing.allocator);
    defer mem.deinit();
    const token = Address.fromU256(0x20C0);
    try mem.set(token, 4, shortString("USD"));
    var ctx = Ctx{ .state = mem.state(), .gas_left = 1_000_000 };
    try testing.expect(try stringEquals(&ctx, token, 4, "USD"));
    try testing.expect(!try stringEquals(&ctx, token, 4, "EUR"));
    try testing.expect(!try stringEquals(&ctx, token, 5, "USD"));

    // A 40-byte long string: head = 2 * 40 + 1, data at keccak256(slot).
    const long = "0123456789012345678901234567890123456789";
    try mem.set(token, 6, 81);
    var word: [32]u8 = undefined;
    @memcpy(&word, long[0..32]);
    try mem.set(token, keccakWords(&.{6}), std.mem.readInt(u256, &word, .big));
    word = @splat(0);
    @memcpy(word[0..8], long[32..40]);
    try mem.set(token, keccakWords(&.{6}) + 1, std.mem.readInt(u256, &word, .big));
    try testing.expect(try stringEquals(&ctx, token, 6, long));
    try testing.expect(!try stringEquals(&ctx, token, 6, "0123456789"));

    try testing.expectEqual(error.Revert, ctx.revertWords(.{ 1, 2, 3, 4 }, &.{ 7, 8 }));
    try testing.expectEqual(@as(usize, 68), ctx.revertData().len);
    try testing.expectEqual(@as(u8, 8), ctx.revertData()[67]);
    try testing.expectEqual(error.Revert, ctx.revertEmpty());
    try testing.expectEqual(@as(usize, 0), ctx.revertData().len);
}
