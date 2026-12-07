//! Shared execution context, Osaka gas metering, and ABI/storage helpers for Base
//! native stateful precompiles (Beryl, Cobalt, Denim).
//!
//! Mirrors needlefish `src/execution/evm/native.zig` and base/base `precompile-storage`.

const std = @import("std");
const OpSpecId = @import("../../optimism/spec.zig").OpSpecId;
const abi = @import("abi.zig");

pub const DecodeFailure = abi.DecodeFailure;
pub const Error = anyerror;

pub const CallKind = enum { call, staticcall, delegatecall, callcode };
pub const Status = enum { success, revert, halt };

pub const Output = struct {
    status: Status,
    gas_used: u64,
    refund: i64 = 0,
    output: []const u8 = &.{},
};

pub const SlotRead = struct {
    value: u256,
    original: u256,
    is_cold: bool,
};

pub const AccountRead = struct {
    has_code: bool,
    is_cold: bool,
};

pub const Snapshot = struct {
    journal_id: u64,
    db_depth: usize,
    logs_len: usize,
    refund: u64,
};

pub const StatefulHost = struct {
    context: *anyopaque,
    sload: *const fn (ctx: *anyopaque, address: [20]u8, slot: u256) anyerror!SlotRead,
    sstore: *const fn (ctx: *anyopaque, address: [20]u8, slot: u256, value: u256) anyerror!void,
    tload: *const fn (ctx: *anyopaque, address: [20]u8, slot: u256) anyerror!u256,
    tstore: *const fn (ctx: *anyopaque, address: [20]u8, slot: u256, value: u256) anyerror!void,
    account_has_code: *const fn (ctx: *anyopaque, address: [20]u8) anyerror!AccountRead,
    install_marker: *const fn (ctx: *anyopaque, address: [20]u8, code: []const u8) anyerror!bool,
    emit_log: *const fn (ctx: *anyopaque, address: [20]u8, topics: []const u256, data: []const u8) anyerror!void,
    create_snapshot: *const fn (ctx: *anyopaque) anyerror!Snapshot,
    revert_snapshot: *const fn (ctx: *anyopaque, snap: Snapshot) anyerror!void,
};

pub const Call = struct {
    kind: CallKind,
    address: [20]u8,
    caller: [20]u8,
    origin: [20]u8,
    value: u256,
    is_static: bool,
    gas_limit: u64,
    chain_id: u64,
    timestamp: u64,
    input: []const u8,
    allocator: std.mem.Allocator,
    host: StatefulHost,
};

pub const CALLDATA_WORD_GAS: u64 = 6;
pub const MARKER_CODE = [_]u8{0xef};
pub const KECCAK256_GAS: u64 = 30;
pub const KECCAK256_WORD_GAS: u64 = 6;
pub const WARM_STORAGE_READ_GAS: u64 = 100;
pub const COLD_SLOAD_GAS: u64 = 2_100;
pub const COLD_ACCOUNT_ACCESS_EXTRA_GAS: u64 = 2_500;
pub const CALL_STIPEND_GAS: u64 = 2_300;
pub const SSTORE_SET_GAS: u64 = 20_000;
pub const SSTORE_RESET_GAS: u64 = 2_900;
pub const SSTORE_CLEARS_REFUND: i64 = 4_800;
pub const CODE_DEPOSIT_BYTE_GAS: u64 = 200;
pub const CREATE_GAS: u64 = 32_000;
pub const LOG_GAS: u64 = 375;
pub const LOG_TOPIC_GAS: u64 = 375;
pub const LOG_DATA_BYTE_GAS: u64 = 8;

pub const SELECTOR_DELEGATE_CALL_NOT_ALLOWED = [4]u8{ 0x0d, 0x89, 0x43, 0x8e };
pub const SELECTOR_NON_PAYABLE = [4]u8{ 0x6f, 0xb1, 0xb0, 0xe9 };
pub const ERROR_PANIC = [4]u8{ 0x4e, 0x48, 0x7b, 0x71 };

pub const B20Variant = enum(u8) { asset = 0, stablecoin = 1 };

pub fn b20Variant(address: [20]u8) ?B20Variant {
    if (address[0] != 0xb2) return null;
    for (address[1..10]) |byte| {
        if (byte != 0) return null;
    }
    return switch (address[10]) {
        0 => .asset,
        1 => .stablecoin,
        else => null,
    };
}

pub fn keccak256(data: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(data, &out, .{});
    return out;
}

pub fn u256Word(value: u256) [32]u8 {
    var word: [32]u8 = undefined;
    std.mem.writeInt(u256, &word, value, .big);
    return word;
}

pub fn addressWord(address: [20]u8) [32]u8 {
    var word: [32]u8 = @splat(0);
    word[12..32].* = address;
    return word;
}

pub fn mappingSlot(key: [32]u8, base: u256) u256 {
    var buffer: [64]u8 = undefined;
    buffer[0..32].* = key;
    std.mem.writeInt(u256, buffer[32..64], base, .big);
    return std.mem.readInt(u256, &keccak256(&buffer), .big);
}

pub fn selectorOf(input: []const u8) [4]u8 {
    if (input.len < 4) return @splat(0);
    return input[0..4].*;
}

pub fn argument(input: []const u8, index: usize) ?*const [32]u8 {
    const start = 4 + 32 * index;
    if (input.len < start + 32) return null;
    return input[start..][0..32];
}

pub fn argumentAddress(word: *const [32]u8) ?[20]u8 {
    for (word[0..12]) |byte| {
        if (byte != 0) return null;
    }
    return word[12..32].*;
}

/// EIP-2200 / EIP-2929 / EIP-3529 SSTORE gas and refund (Osaka schedule).
pub fn sstoreGas(original: u256, present: u256, next: u256, is_cold: bool) struct { cost: u64, refund: i64 } {
    const cold: u64 = if (is_cold) COLD_SLOAD_GAS else 0;
    if (present == next) return .{ .cost = cold + WARM_STORAGE_READ_GAS, .refund = 0 };
    if (original == present) {
        if (original == 0) return .{ .cost = cold + SSTORE_SET_GAS, .refund = 0 };
        const refund: i64 = if (next == 0) SSTORE_CLEARS_REFUND else 0;
        return .{ .cost = cold + SSTORE_RESET_GAS, .refund = refund };
    }
    var refund: i64 = 0;
    if (original != 0) {
        if (present == 0) refund -= SSTORE_CLEARS_REFUND;
        if (next == 0) refund += SSTORE_CLEARS_REFUND;
    }
    if (original == next) {
        refund += if (original == 0)
            @as(i64, SSTORE_SET_GAS - WARM_STORAGE_READ_GAS)
        else
            @as(i64, SSTORE_RESET_GAS - WARM_STORAGE_READ_GAS);
    }
    return .{ .cost = cold + WARM_STORAGE_READ_GAS, .refund = refund };
}

pub const Context = struct {
    host: StatefulHost,
    spec: OpSpecId,
    activation_admin: ?[20]u8 = null,
    address: [20]u8,
    caller: [20]u8,
    origin: [20]u8,
    value: u256,
    is_static: bool,
    gas_limit: u64,
    chain_id: u64,
    timestamp: u64,
    gas_used: u64 = 0,
    refund: i64 = 0,
    allocator: std.mem.Allocator,
    inline_out: [256]u8 = undefined,
    dyn_out: std.ArrayList(u8) = .empty,
    scratch: std.ArrayList(u8) = .empty,
    revert_len: usize = 0,
    revert_in_dyn: bool = false,
    revert_custom: bool = true,

    pub fn deinit(self: *Context) void {
        self.dyn_out.deinit(self.allocator);
        self.scratch.deinit(self.allocator);
    }

    pub fn ensureOut(self: *Context, len: usize) error{OutOfMemory}![]u8 {
        if (len <= self.inline_out.len) return self.inline_out[0..len];
        try self.dyn_out.resize(self.allocator, len);
        return self.dyn_out.items[0..len];
    }

    pub fn ensureScratch(self: *Context, len: usize) error{OutOfMemory}![]u8 {
        try self.scratch.resize(self.allocator, len);
        return self.scratch.items[0..len];
    }

    pub fn revertBuffer(self: *const Context) []const u8 {
        if (self.revert_in_dyn) return self.dyn_out.items[0..self.revert_len];
        return self.inline_out[0..self.revert_len];
    }

    pub fn isCobalt(self: *const Context) bool {
        return self.spec.isAtLeast(.COBALT);
    }

    pub fn isDenim(self: *const Context) bool {
        return self.spec.isAtLeast(.DENIM);
    }

    pub fn charge(self: *Context, cost: u64) error{OutOfGas}!void {
        if (cost > self.gas_limit - self.gas_used) return error.OutOfGas;
        self.gas_used += cost;
    }

    pub fn chargeCalldata(self: *Context, input: []const u8) error{OutOfGas}!void {
        const words = (@as(u64, input.len) + 31) / 32;
        try self.charge(words * CALLDATA_WORD_GAS);
    }

    pub fn meteredKeccak(self: *Context, data: []const u8) error{OutOfGas}![32]u8 {
        const words = (@as(u64, data.len) + 31) / 32;
        try self.charge(KECCAK256_GAS + words * KECCAK256_WORD_GAS);
        return keccak256(data);
    }

    pub fn writeWord(self: *Context, word: [32]u8) []const u8 {
        self.inline_out[0..32].* = word;
        return self.inline_out[0..32];
    }

    pub fn revert(self: *Context, data: []const u8) error{ Revert, OutOfMemory } {
        if (self.dyn_out.items.len > 0 and data.ptr == self.dyn_out.items.ptr and data.len <= self.dyn_out.items.len) {
            self.revert_in_dyn = true;
            self.revert_len = data.len;
            self.revert_custom = true;
            return error.Revert;
        }
        if (data.len <= self.inline_out.len) {
            if (data.ptr != &self.inline_out) @memmove(self.inline_out[0..data.len], data);
            self.revert_in_dyn = false;
            self.revert_len = data.len;
            self.revert_custom = true;
            return error.Revert;
        }
        try self.dyn_out.resize(self.allocator, data.len);
        @memcpy(self.dyn_out.items[0..data.len], data);
        self.revert_in_dyn = true;
        self.revert_len = data.len;
        self.revert_custom = true;
        return error.Revert;
    }

    pub fn revertSelector(self: *Context, selector: [4]u8) error{Revert} {
        self.inline_out[0..4].* = selector;
        self.revert_in_dyn = false;
        self.revert_len = 4;
        self.revert_custom = true;
        return error.Revert;
    }

    pub fn revertWord(self: *Context, selector: [4]u8, word: [32]u8) error{Revert} {
        self.inline_out[0..4].* = selector;
        self.inline_out[4..36].* = word;
        self.revert_in_dyn = false;
        self.revert_len = 36;
        self.revert_custom = !std.mem.eql(u8, &selector, &ERROR_PANIC);
        return error.Revert;
    }

    pub fn revertUnknown(self: *Context, selector: [4]u8) error{Revert} {
        self.inline_out[0..4].* = selector;
        self.revert_in_dyn = false;
        self.revert_len = 4;
        self.revert_custom = false;
        return error.Revert;
    }

    pub fn panicked(self: *const Context) bool {
        if (self.revert_custom or self.revert_in_dyn or self.revert_len != 36) return false;
        return std.mem.eql(u8, self.inline_out[0..4], &ERROR_PANIC);
    }

    pub fn revertDecode(
        self: *Context,
        selector: [4]u8,
        parameters: []const u8,
        failure: DecodeFailure,
        data: []const u8,
        kinds: []const abi.Kind,
    ) error{ Revert, OutOfMemory } {
        if (self.isCobalt()) return self.revertSelector(selector);
        var buf: [4096]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buf);
        writeDecodeMessage(&writer, selector, parameters, failure, data, kinds) catch |err| switch (err) {
            error.WriteFailed => {},
        };
        const written = writer.buffered();
        if (written.len <= self.inline_out.len) {
            @memcpy(self.inline_out[0..written.len], written);
            self.revert_in_dyn = false;
            self.revert_len = written.len;
        } else {
            try self.dyn_out.resize(self.allocator, written.len);
            @memcpy(self.dyn_out.items[0..written.len], written);
            self.revert_in_dyn = true;
            self.revert_len = written.len;
        }
        self.revert_custom = false;
        return error.Revert;
    }

    pub fn sload(self: *Context, slot: u256) Error!u256 {
        return self.sloadAt(self.address, slot);
    }

    pub fn sloadAt(self: *Context, address: [20]u8, slot: u256) Error!u256 {
        const read = try self.host.sload(self.host.context, address, slot);
        try self.charge(if (read.is_cold) COLD_SLOAD_GAS else WARM_STORAGE_READ_GAS);
        return read.value;
    }

    pub fn sstore(self: *Context, slot: u256, value: u256) Error!void {
        if (self.is_static) return error.WriteProtection;
        if (self.gas_limit - self.gas_used <= CALL_STIPEND_GAS) return error.OutOfGas;
        const read = try self.host.sload(self.host.context, self.address, slot);
        const cost = sstoreGas(read.original, read.value, value, read.is_cold);
        try self.charge(cost.cost);
        self.refund += cost.refund;
        try self.host.sstore(self.host.context, self.address, slot, value);
    }

    pub fn tloadUnmetered(self: *Context, slot: u256) Error!u256 {
        return self.host.tload(self.host.context, self.address, slot);
    }

    pub fn tstore(self: *Context, slot: u256, value: u256) Error!void {
        if (self.is_static) return error.WriteProtection;
        try self.charge(WARM_STORAGE_READ_GAS);
        try self.host.tstore(self.host.context, self.address, slot, value);
    }

    pub fn accountHasCode(self: *Context, address: [20]u8) Error!bool {
        const read = try self.host.account_has_code(self.host.context, address);
        try self.charge(WARM_STORAGE_READ_GAS);
        if (read.is_cold) try self.charge(COLD_ACCOUNT_ACCESS_EXTRA_GAS);
        return read.has_code;
    }

    pub fn installMarker(self: *Context) Error!void {
        return self.installMarkerAt(self.address);
    }

    pub fn installMarkerAt(self: *Context, address: [20]u8) Error!void {
        if (self.is_static) return error.WriteProtection;
        try self.charge(CODE_DEPOSIT_BYTE_GAS);
        const installed = try self.host.install_marker(self.host.context, address, &MARKER_CODE);
        if (installed) {
            try self.charge(CREATE_GAS + KECCAK256_GAS + KECCAK256_WORD_GAS);
        }
    }

    pub fn emit(self: *Context, topics: []const [32]u8, data: []const u8) Error!void {
        if (self.is_static) return error.WriteProtection;
        const cost = LOG_GAS + LOG_TOPIC_GAS * @as(u64, topics.len) + LOG_DATA_BYTE_GAS * @as(u64, data.len);
        try self.charge(cost);
        var topic_words: [4]u256 = undefined;
        const count = @min(topics.len, 4);
        for (0..count) |i| topic_words[i] = std.mem.readInt(u256, &topics[i], .big);
        try self.host.emit_log(self.host.context, self.address, topic_words[0..count], data);
    }

    pub fn createSnapshot(self: *Context) Error!Snapshot {
        return self.host.create_snapshot(self.host.context);
    }

    pub fn revertSnapshot(self: *Context, snap: Snapshot) Error!void {
        return self.host.revert_snapshot(self.host.context, snap);
    }
};

fn writeDecodeMessage(
    writer: *std.Io.Writer,
    selector: [4]u8,
    parameters: []const u8,
    failure: DecodeFailure,
    data: []const u8,
    kinds: []const abi.Kind,
) std.Io.Writer.Error!void {
    try writer.writeAll(&selector);
    switch (failure) {
        .overrun => try writer.writeAll("ABI decoding failed: buffer overrun while deserializing"),
        .type_check => {
            try writer.print("type check failed for \"{s}\" with data: ", .{parameters});
            try abi.writeTupleHex(writer, data, kinds);
        },
        .short => try writer.print("type check failed for \"{s}\" with data: {x}", .{ parameters, data }),
        .offset => |word| try writer.print("type check failed for \"offset (usize)\" with data: {x}", .{&word}),
    }
}

const testing = std.testing;

test "native context: sstoreGas matches EIP-2200/2929/3529" {
    try testing.expectEqual(@as(u64, 22_100), sstoreGas(0, 0, 1, true).cost);
    try testing.expectEqual(@as(i64, 0), sstoreGas(0, 0, 1, true).refund);
    try testing.expectEqual(@as(u64, 2_900), sstoreGas(1, 1, 0, false).cost);
    try testing.expectEqual(@as(i64, 4_800), sstoreGas(1, 1, 0, false).refund);
    try testing.expectEqual(@as(u64, 100), sstoreGas(0, 1, 0, false).cost);
    try testing.expectEqual(@as(i64, 19_900), sstoreGas(0, 1, 0, false).refund);
}

test "native context: B20 variant address decoding" {
    var addr: [20]u8 = @splat(0);
    addr[0] = 0xb2;
    try testing.expectEqual(B20Variant.asset, b20Variant(addr).?);
    addr[10] = 1;
    try testing.expectEqual(B20Variant.stablecoin, b20Variant(addr).?);
    addr[10] = 2;
    try testing.expect(b20Variant(addr) == null);
    addr[10] = 0;
    addr[1] = 1;
    try testing.expect(b20Variant(addr) == null);
}
