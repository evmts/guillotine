//! ABI signatures and RequiredGas schedules from the Cronos Bank, Relayer and ICA contracts.

const std = @import("std");
const abi = @import("abi.zig");
const Address = @import("voltaire").Address;

pub const bank = Address.fromU256(0x64);
pub const relayer = Address.fromU256(0x65);
pub const ica = Address.fromU256(0x66);

pub const Version = enum { v1_1_rc0, v1_1, v1_4, v1_5 };
pub const Output = enum { protobuf, string, boolean, uint64, uint256 };

pub const Method = struct {
    name: []const u8,
    selector: [4]u8,
    inputs: []const abi.Kind,
    output: Output,
    gas: u64,
    readonly: bool = false,
};

fn method(comptime signature: []const u8, inputs: []const abi.Kind, output: Output, gas: u64) Method {
    const end = comptime std.mem.indexOfScalar(u8, signature, '(').?;
    return .{
        .name = signature[0..end],
        .selector = abi.selector(signature),
        .inputs = inputs,
        .output = output,
        .gas = gas,
    };
}

fn relay(comptime name: []const u8, gas: u64) Method {
    return method(name ++ "(bytes)", &.{.bytes}, .protobuf, gas);
}

fn combined(comptime name: []const u8, gas: u64) Method {
    return method(name ++ "(bytes,bytes)", &.{ .bytes, .bytes }, .boolean, gas);
}

const packet_methods = [_]Method{
    relay("createClient", 117_462),
    relay("updateClient", 111_894),
    relay("upgradeClient", 400_000),
    relay("submitMisbehaviour", 100_000),
    relay("connectionOpenInit", 19_755),
    relay("connectionOpenTry", 38_468),
    relay("connectionOpenAck", 29_603),
    relay("connectionOpenConfirm", 12_865),
    relay("channelOpenInit", 68_701),
    relay("channelOpenTry", 70_562),
    relay("channelOpenAck", 22_127),
    relay("channelOpenConfirm", 21_190),
    relay("channelCloseInit", 100_000),
    relay("channelCloseConfirm", 31_199),
    relay("recvPacket", 144_025),
    relay("acknowledgement", 61_781),
    relay("timeout", 104_283),
    relay("timeoutOnClose", 100_000),
};

const combined_methods = [_]Method{
    combined("updateClientAndConnectionOpenInit", 131_649),
    combined("updateClientAndConnectionOpenTry", 150_362),
    combined("updateClientAndConnectionOpenAck", 141_558),
    combined("updateClientAndConnectionOpenConfirm", 124_820),
    combined("updateClientAndChannelOpenInit", 180_815),
    combined("updateClientAndChannelOpenTry", 182_676),
    combined("updateClientAndChannelOpenAck", 133_834),
    combined("updateClientAndChannelOpenConfirm", 132_734),
    combined("updateClientAndRecvPacket", 257_120),
    combined("updateClientAndAcknowledgement", 174_785),
    combined("updateClientAndTimeout", 230_638),
    combined("updateClientAndChannelCloseInit", 100_000),
    combined("updateClientAndChannelCloseConfirm", 143_366),
};

const payee_methods = [_]Method{
    method("registerPayee(string,string,address)", &.{ .bytes, .bytes, .address }, .boolean, 38_000),
    method("registerCounterpartyPayee(string,string,string)", &.{ .bytes, .bytes, .bytes }, .boolean, 37_000),
};

const ica_methods = [_]Method{
    method("registerAccount(string,string)", &.{ .bytes, .bytes }, .boolean, 300_000),
    method("registerAccount(string,string,int32)", &.{ .bytes, .bytes, .int32 }, .boolean, 300_000),
    query: {
        var entry = method("queryAccount(string,address)", &.{ .bytes, .address }, .string, 100_000);
        entry.readonly = true;
        break :query entry;
    },
    method("submitMsgs(string,bytes,uint256)", &.{ .bytes, .bytes, .uint256 }, .uint64, 300_000),
};

const bank_methods = [_]Method{
    method("mint(address,uint256)", &.{ .address, .uint256 }, .boolean, 200_000),
    method("burn(address,uint256)", &.{ .address, .uint256 }, .boolean, 200_000),
    method("transfer(address,address,uint256)", &.{ .address, .address, .uint256 }, .boolean, 150_000),
    balance: {
        var entry = method("balanceOf(address,address)", &.{ .address, .address }, .uint256, 10_000);
        entry.readonly = true;
        break :balance entry;
    },
};

fn find(entries: []const Method, selector: [4]u8) ?Method {
    for (entries) |entry| {
        if (std.mem.eql(u8, &entry.selector, &selector)) return entry;
    }
    return null;
}

pub fn resolve(address: Address, version: Version, selector: [4]u8) ?Method {
    if (address.eql(bank)) return find(&bank_methods, selector);
    if (address.eql(ica)) {
        if (@backingInt(version) < @backingInt(Version.v1_4)) {
            return find(ica_methods[0..1], selector) orelse find(ica_methods[2..], selector);
        }
        return find(ica_methods[1..], selector);
    }
    if (!address.eql(relayer)) return null;
    if (version == .v1_1_rc0) return legacyRelay(selector);

    const entry = find(&packet_methods, selector) orelse {
        if (version == .v1_4) return find(&payee_methods, selector);
        if (version == .v1_1) return find(&combined_methods, selector);
        return null;
    };
    if (@backingInt(version) >= @backingInt(Version.v1_4) and
        std.mem.eql(u8, entry.name, "submitMisbehaviour")) return null;
    // The v1.1 through v1.3 switch has no explicit channelCloseInit gas case.
    return entry;
}

fn legacyRelay(selector: [4]u8) ?Method {
    // rc0 uses little-endian Go iota prefixes (the first request is 2).
    const prefix = std.mem.readInt(u32, &selector, .little);
    if (prefix < 2 or prefix >= packet_methods.len + 2 or prefix == 14 or prefix == 15) return null;
    var entry = packet_methods[prefix - 2];
    entry.gas = switch (prefix) {
        2 => 200_000,
        3, 4 => 400_000,
        16, 17 => 250_000,
        else => 100_000,
    };
    return entry;
}

test "Cronos precompiles select the upstream ABI by version" {
    const register = abi.selector("registerAccount(string,string,int32)");
    const payee = abi.selector("registerPayee(string,string,address)");
    try std.testing.expectEqual(@as(?Method, null), resolve(ica, .v1_1, register));
    try std.testing.expectEqual(@as(u64, 300_000), resolve(ica, .v1_4, register).?.gas);
    try std.testing.expectEqual(@as(u64, 38_000), resolve(relayer, .v1_4, payee).?.gas);
    try std.testing.expectEqual(@as(?Method, null), resolve(relayer, .v1_5, payee));
    try std.testing.expectEqualStrings("createClient", resolve(relayer, .v1_1_rc0, .{ 2, 0, 0, 0 }).?.name);
}
