//! Native Foundry cheatcodes, served at Foundry's cheatcode address through the
//! EVM's stateful precompile dispatcher.
//!
//! Implemented: `assume`, `assertTrue`/`assertFalse`, `assertEq`/`assertNotEq`
//! for `uint256`, `int256`, `address`, `bool` and `bytes32`, `assertLt`/`Le`/
//! `Gt`/`Ge` for `uint256` and `int256` (each with an optional message), `load`
//! and `store`. Every other selector reverts and marks the run unsupported, so
//! a test that needs it is reported as unsupported instead of passing or failing.
const std = @import("std");
const evm = @import("evm");
const abi = @import("abi.zig");

const Address = evm.Primitives.Address;
const Output = evm.StatefulPrecompileOutput;

/// Foundry's cheatcode address, `address(uint160(uint256(keccak256("hevm cheat code"))))`.
pub const address = Address.fromU256(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);

/// Slot of the cheatcode account that ds-test's `fail()` sets: `bytes32("failed")`.
const failed_slot: u256 = @as(u256, 0x6661696c6564) << 208;

const Op = enum { assume, is_true, is_false, eq, ne, lt, le, gt, ge, load, store };
const Format = enum { uint, int, address, boolean, bytes32 };

const Entry = struct {
    signature: []const u8,
    op: Op,
    format: Format = .uint,
    /// Index of the trailing `string` message argument, when the overload has one.
    message: ?u8 = null,
};

const entries: []const Entry = blk: {
    var list: []const Entry = &.{
        .{ .signature = "assume(bool)", .op = .assume },
        .{ .signature = "assertTrue(bool)", .op = .is_true },
        .{ .signature = "assertTrue(bool,string)", .op = .is_true, .message = 1 },
        .{ .signature = "assertFalse(bool)", .op = .is_false },
        .{ .signature = "assertFalse(bool,string)", .op = .is_false, .message = 1 },
        .{ .signature = "load(address,bytes32)", .op = .load },
        .{ .signature = "store(address,bytes32,bytes32)", .op = .store },
    };
    const Typed = struct { name: []const u8, format: Format };
    const Named = struct { name: []const u8, op: Op };
    const all = [_]Typed{
        .{ .name = "uint256", .format = .uint },
        .{ .name = "int256", .format = .int },
        .{ .name = "address", .format = .address },
        .{ .name = "bool", .format = .boolean },
        .{ .name = "bytes32", .format = .bytes32 },
    };
    const equality = [_]Named{ .{ .name = "assertEq", .op = .eq }, .{ .name = "assertNotEq", .op = .ne } };
    const ordering = [_]Named{
        .{ .name = "assertLt", .op = .lt },
        .{ .name = "assertLe", .op = .le },
        .{ .name = "assertGt", .op = .gt },
        .{ .name = "assertGe", .op = .ge },
    };
    for (all, 0..) |t, index| {
        const named = if (index < 2) equality ++ ordering else equality;
        for (named) |n| {
            const plain = n.name ++ "(" ++ t.name ++ "," ++ t.name ++ ")";
            const messaged = n.name ++ "(" ++ t.name ++ "," ++ t.name ++ ",string)";
            list = list ++ &[_]Entry{
                .{ .signature = plain, .op = n.op, .format = t.format },
                .{ .signature = messaged, .op = n.op, .format = t.format, .message = 2 },
            };
        }
    }
    break :blk list;
};

const selectors: [entries.len][4]u8 = blk: {
    @setEvalBranchQuota(20_000_000);
    var table: [entries.len][4]u8 = undefined;
    for (entries, 0..) |entry, index| table[index] = abi.selector(entry.signature);
    break :blk table;
};

/// Flags a run reads after each top-level call. One per engine, never shared
/// between threads.
pub const State = struct {
    /// `vm.assume(false)` was called: the input must be discarded, not counted.
    assume_rejected: bool = false,
    /// ds-test's `fail()` stored a non-zero value into the `failed` slot.
    failed: bool = false,
    /// Selector of the first cheatcode this module does not implement.
    unsupported: ?[4]u8 = null,

    pub fn reset(self: *State) void {
        self.* = .{};
    }

    pub fn dispatcher(self: *State) evm.StatefulPrecompileDispatcher {
        return .{ .context = self, .execute = execute };
    }
};

fn execute(context: ?*anyopaque, call: evm.StatefulPrecompileCall) anyerror!?Output {
    if (!std.mem.eql(u8, &call.address.bytes, &address.bytes)) return null;
    const state: *State = @ptrCast(@alignCast(context orelse return error.MissingCheatcodeState));
    if (call.input.len < 4) return try revertWith(call.allocator, "cheatcode call without a selector");
    const sel = call.input[0..4].*;
    const entry = for (selectors, entries) |candidate, entry| {
        if (std.mem.eql(u8, &candidate, &sel)) break entry;
    } else {
        if (state.unsupported == null) state.unsupported = sel;
        return try revertWith(call.allocator, "unsupported cheatcode");
    };
    const left = word(call.input, 0) orelse return try revertWith(call.allocator, "malformed cheatcode calldata");
    switch (entry.op) {
        .assume => {
            if (left != 0) return success(&.{});
            state.assume_rejected = true;
            return try revertWith(call.allocator, "FOUNDRY::ASSUME");
        },
        .is_true, .is_false => {
            if ((left != 0) == (entry.op == .is_true)) return success(&.{});
            return try assertionFailure(call, entry, "assertion failed");
        },
        .load => return try load(call, left),
        .store => return try store(state, call, left),
        .eq, .ne, .lt, .le, .gt, .ge => return try compare(call, entry, left),
    }
}

fn load(call: evm.StatefulPrecompileCall, target: u256) !Output {
    const slot = word(call.input, 1) orelse return try revertWith(call.allocator, "malformed cheatcode calldata");
    const read = try call.host.sload(call.host.context, Address.fromU256(target), slot);
    const out = try call.allocator.alloc(u8, 32);
    std.mem.writeInt(u256, out[0..32], read.value, .big);
    return success(out);
}

fn store(state: *State, call: evm.StatefulPrecompileCall, target: u256) !Output {
    const slot = word(call.input, 1) orelse return try revertWith(call.allocator, "malformed cheatcode calldata");
    const value = word(call.input, 2) orelse return try revertWith(call.allocator, "malformed cheatcode calldata");
    if (call.is_static) return try revertWith(call.allocator, "vm.store in a static call");
    const account = Address.fromU256(target & ((@as(u256, 1) << 160) - 1));
    try call.host.sstore(call.host.context, account, slot, value);
    if (std.mem.eql(u8, &account.bytes, &address.bytes) and slot == failed_slot and value != 0) state.failed = true;
    return success(&.{});
}

fn compare(call: evm.StatefulPrecompileCall, entry: Entry, left: u256) !Output {
    const right = word(call.input, 1) orelse return try revertWith(call.allocator, "malformed cheatcode calldata");
    const order: std.math.Order = if (entry.format == .int)
        std.math.order(@as(i256, @bitCast(left)), @as(i256, @bitCast(right)))
    else
        std.math.order(left, right);
    const holds = switch (entry.op) {
        .eq => order == .eq,
        .ne => order != .eq,
        .lt => order == .lt,
        .le => order != .gt,
        .gt => order == .gt,
        .ge => order != .lt,
        else => return error.NotAComparison,
    };
    if (holds) return success(&.{});
    // The message states the relation that held instead, as `forge test` does.
    const violated = switch (entry.op) {
        .eq => "!=",
        .ne => "==",
        .lt => ">=",
        .le => ">",
        .gt => "<=",
        else => "<",
    };
    var buffer: [200]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try writer.writeAll("assertion failed: ");
    try formatOperand(&writer, entry.format, left);
    try writer.print(" {s} ", .{violated});
    try formatOperand(&writer, entry.format, right);
    return try assertionFailure(call, entry, writer.buffered());
}

fn formatOperand(writer: *std.Io.Writer, format: Format, value: u256) !void {
    switch (format) {
        .uint => try writer.print("{d}", .{value}),
        .int => try writer.print("{d}", .{@as(i256, @bitCast(value))}),
        .boolean => try writer.writeAll(if (value != 0) "true" else "false"),
        .address => try writer.print("0x{x:0>40}", .{value & ((@as(u256, 1) << 160) - 1)}),
        .bytes32 => try writer.print("0x{x:0>64}", .{value}),
    }
}

/// Revert with `detail`, prefixed by the caller's message when the overload has one.
fn assertionFailure(call: evm.StatefulPrecompileCall, entry: Entry, detail: []const u8) !Output {
    const index = entry.message orelse return try revertWith(call.allocator, detail);
    const message = string(call.input, index) orelse return try revertWith(call.allocator, detail);
    const text = try std.fmt.allocPrint(call.allocator, "{s}: {s}", .{ message, detail });
    return try revertWith(call.allocator, text);
}

/// Argument `index` of the calldata as a 32-byte word, or null when it is absent.
fn word(input: []const u8, index: usize) ?u256 {
    const start = 4 + 32 * index;
    if (input.len < start + 32) return null;
    return std.mem.readInt(u256, input[start..][0..32], .big);
}

/// The dynamic `string` whose head is argument `index`, or null when it is malformed.
fn string(input: []const u8, index: usize) ?[]const u8 {
    const offset = word(input, index) orelse return null;
    const body = input[4..];
    if (offset > body.len or body.len - offset < 32) return null;
    const start: usize = @intCast(offset);
    const len = std.mem.readInt(u256, body[start..][0..32], .big);
    if (len > body.len - start - 32) return null;
    return body[start + 32 ..][0..@intCast(len)];
}

fn success(output: []const u8) Output {
    return .{ .status = .success, .gas_used = 0, .output = output };
}

/// A revert carrying `Error(string)`, allocated in the call arena.
fn revertWith(allocator: std.mem.Allocator, text: []const u8) !Output {
    const padded = std.mem.alignForward(usize, text.len, 32);
    const out = try allocator.alloc(u8, 4 + 64 + padded);
    @memset(out, 0);
    out[0..4].* = .{ 0x08, 0xc3, 0x79, 0xa0 };
    out[35] = 0x20;
    std.mem.writeInt(u256, out[36..68], text.len, .big);
    @memcpy(out[68..][0..text.len], text);
    return .{ .status = .revert, .gas_used = 0, .output = out };
}

/// Decode revert data into a reason. `buffer` backs the text of the non-string cases.
pub fn revertReason(output: []const u8, buffer: []u8) []const u8 {
    if (output.len == 0) return "reverted without data";
    if (output.len >= 4 and std.mem.eql(u8, output[0..4], &.{ 0x08, 0xc3, 0x79, 0xa0 })) {
        if (string(output, 0)) |text| return text;
    }
    if (output.len >= 36 and std.mem.eql(u8, output[0..4], &.{ 0x4e, 0x48, 0x7b, 0x71 })) {
        const code = std.mem.readInt(u256, output[4..36], .big);
        return std.fmt.bufPrint(buffer, "panic 0x{x:0>2}", .{code}) catch "panic";
    }
    if (output.len < 4) return "reverted with malformed data";
    return std.fmt.bufPrint(buffer, "custom error 0x{x:0>8}", .{std.mem.readInt(u32, output[0..4], .big)}) catch
        "custom error";
}

const testing = std.testing;

fn failingHost() evm.StatefulHost {
    const Fns = struct {
        fn sload(_: *anyopaque, _: Address, _: u256) anyerror!evm.StatefulSlotRead {
            return .{ .value = 0x2a, .original = 0, .is_cold = false };
        }
        fn sstore(_: *anyopaque, _: Address, _: u256, _: u256) anyerror!void {}
        fn tload(_: *anyopaque, _: Address, _: u256) anyerror!u256 {
            return error.Unused;
        }
        fn accountHasCode(_: *anyopaque, _: Address) anyerror!evm.StatefulAccountRead {
            return error.Unused;
        }
        fn installMarker(_: *anyopaque, _: Address, _: []const u8) anyerror!bool {
            return error.Unused;
        }
        fn emitLog(_: *anyopaque, _: Address, _: []const u256, _: []const u8) anyerror!void {
            return error.Unused;
        }
        fn createSnapshot(_: *anyopaque) anyerror!evm.StatefulSnapshot {
            return error.Unused;
        }
        fn revertSnapshot(_: *anyopaque, _: evm.StatefulSnapshot) anyerror!void {
            return error.Unused;
        }
    };
    const Anchor = struct {
        var byte: u8 = 0;
    };
    return .{
        .context = &Anchor.byte,
        .sload = Fns.sload,
        .sstore = Fns.sstore,
        .tload = Fns.tload,
        .tstore = Fns.sstore,
        .account_has_code = Fns.accountHasCode,
        .install_marker = Fns.installMarker,
        .emit_log = Fns.emitLog,
        .create_snapshot = Fns.createSnapshot,
        .revert_snapshot = Fns.revertSnapshot,
    };
}

fn invoke(state: *State, arena: std.mem.Allocator, signature: []const u8, args: []const u256, static: bool) !Output {
    var input: std.ArrayList(u8) = .empty;
    try input.appendSlice(arena, &abi.selector(signature));
    for (args) |arg| {
        var buffer: [32]u8 = undefined;
        std.mem.writeInt(u256, &buffer, arg, .big);
        try input.appendSlice(arena, &buffer);
    }
    const out = try execute(state, .{
        .kind = if (static) .staticcall else .call,
        .address = address,
        .caller = Address.fromU256(1),
        .origin = Address.fromU256(1),
        .value = 0,
        .is_static = static,
        .gas_limit = 1_000_000,
        .chain_id = 1,
        .timestamp = 0,
        .input = input.items,
        .allocator = arena,
        .host = failingHost(),
    });
    return out orelse error.NotACheatcode;
}

test "assume rejects false, assertions revert with forge-style reasons" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var state = State{};
    try testing.expectEqual(.success, (try invoke(&state, arena.allocator(), "assume(bool)", &.{1}, true)).status);
    try testing.expect(!state.assume_rejected);
    try testing.expectEqual(.revert, (try invoke(&state, arena.allocator(), "assume(bool)", &.{0}, true)).status);
    try testing.expect(state.assume_rejected);

    var buffer: [64]u8 = undefined;
    const eq = try invoke(&state, arena.allocator(), "assertEq(uint256,uint256)", &.{ 1, 2 }, true);
    try testing.expectEqualStrings("assertion failed: 1 != 2", revertReason(eq.output, &buffer));
    const minus_one = std.math.maxInt(u256);
    const lt = try invoke(&state, arena.allocator(), "assertLt(int256,int256)", &.{ 3, minus_one }, true);
    try testing.expectEqualStrings("assertion failed: 3 >= -1", revertReason(lt.output, &buffer));
    const le = try invoke(&state, arena.allocator(), "assertLe(int256,int256)", &.{ minus_one, 3 }, true);
    try testing.expectEqual(.success, le.status);
    const flag = try invoke(&state, arena.allocator(), "assertFalse(bool)", &.{1}, true);
    try testing.expectEqualStrings("assertion failed", revertReason(flag.output, &buffer));
}

test "message overloads prefix the caller's message" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var state = State{};
    const text: u256 = @as(u256, 0x626164) << 232; // "bad"
    const sig = "assertEq(uint256,uint256,string)";
    const out = try invoke(&state, arena.allocator(), sig, &.{ 4, 5, 0x60, 3, text }, true);
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("bad: assertion failed: 4 != 5", revertReason(out.output, &buffer));
}

test "load reads through the host, store refuses static calls and flags ds-test failure" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var state = State{};
    const read = try invoke(&state, arena.allocator(), "load(address,bytes32)", &.{ 9, 1 }, true);
    try testing.expectEqual(@as(u256, 0x2a), std.mem.readInt(u256, read.output[0..32], .big));
    const cheat = address.toU256();
    const sig = "store(address,bytes32,bytes32)";
    const static = try invoke(&state, arena.allocator(), sig, &.{ cheat, failed_slot, 1 }, true);
    try testing.expectEqual(.revert, static.status);
    try testing.expect(!state.failed);
    const stored = try invoke(&state, arena.allocator(), sig, &.{ cheat, failed_slot, 1 }, false);
    try testing.expectEqual(.success, stored.status);
    try testing.expect(state.failed);
}

test "an unknown selector marks the run unsupported and other addresses are ignored" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var state = State{};
    const out = try invoke(&state, arena.allocator(), "prank(address)", &.{1}, false);
    try testing.expectEqual(.revert, out.status);
    try testing.expectEqualSlices(u8, &abi.selector("prank(address)"), &state.unsupported.?);
    try testing.expectEqual(@as(?Output, null), try execute(&state, .{
        .kind = .call,
        .address = Address.fromU256(5),
        .caller = Address.fromU256(1),
        .origin = Address.fromU256(1),
        .value = 0,
        .is_static = false,
        .gas_limit = 0,
        .chain_id = 1,
        .timestamp = 0,
        .input = &.{},
        .allocator = arena.allocator(),
        .host = failingHost(),
    }));
}

test "revertReason decodes panics, custom errors and empty data" {
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("reverted without data", revertReason(&.{}, &buffer));
    var panic_data: [36]u8 = @splat(0);
    panic_data[0..4].* = .{ 0x4e, 0x48, 0x7b, 0x71 };
    panic_data[35] = 0x11;
    try testing.expectEqualStrings("panic 0x11", revertReason(&panic_data, &buffer));
    try testing.expectEqualStrings("custom error 0xdeadbeef", revertReason(&.{ 0xde, 0xad, 0xbe, 0xef }, &buffer));
}
