//! Stateful dispatch for Cronos's Cosmos keeper hooks.

const std = @import("std");
const evm = @import("evm");
const abi = @import("abi.zig");
pub const methods = @import("native_methods.zig");

pub const Request = struct {
    version: methods.Version,
    method: methods.Method,
    args: [3]abi.Argument,
    call: evm.StatefulPrecompileCall,
};

pub const Reply = union(enum) {
    bytes: []const u8,
    boolean: bool,
    uint64: u64,
    uint256: u256,
};

/// Execute against a Cosmos state snapshot. Implementations must authenticate protobuf
/// message signers against call.caller, and journal all writes through call.host.
/// Return NativeRejected for Cosmos transaction errors; propagate infrastructure errors.
pub const Keepers = struct {
    context: ?*anyopaque = null,
    execute: *const fn (context: ?*anyopaque, request: Request) anyerror!Reply,
    /// Decode MsgRecvPacket, its ICS-20 data, and check the denomination source
    /// prefix using the IBC version in request. This method must not mutate state.
    receiver_is_source: *const fn (context: ?*anyopaque, request: Request) anyerror!bool,
};

pub const Dispatcher = struct {
    keepers: ?Keepers = null,
    version: ?methods.Version = null,
    max_callback_gas: u64 = 50_000,
    // Cronos supplies the Cosmos SDK TransientGasConfig to ICA and the rc0 Relayer.
    write_cost_per_byte: u64 = 3,
    /// Public Cronos chains never register the Bank module contract.
    enable_bank: bool = false,

    pub fn runtime(self: *Dispatcher) evm.StatefulPrecompileDispatcher {
        return .{ .context = self, .execute = dispatch };
    }

    fn dispatch(context: ?*anyopaque, call: evm.StatefulPrecompileCall) !?evm.StatefulPrecompileOutput {
        const self: *const Dispatcher = @ptrCast(@alignCast(context orelse return error.MissingNativeContext));
        const version = self.version orelse return null;
        const relay = call.address.eql(methods.relayer);
        const bank = call.address.eql(methods.bank);
        if (!relay and !call.address.eql(methods.ica) and !(bank and self.enable_bank)) return null;

        const failed: evm.StatefulPrecompileOutput = .{ .status = .halt, .gas_used = call.gas_limit };
        if (call.input.len < 4) return failed;
        const method = methods.resolve(call.address, version, call.input[0..4].*) orelse return failed;
        if (call.is_static and !method.readonly) return failed;
        const args: [3]abi.Argument = if (relay and version == .v1_1_rc0)
            .{ .{ .bytes = call.input[4..] }, .none, .none }
        else
            abi.decode(call.input[4..], method.inputs) catch return failed;
        if (bank and !method.readonly and args[method.inputs.len - 1].uint256 == 0) return failed;

        const request: Request = .{ .version = version, .method = method, .args = args, .call = call };
        // Reject short gas before calling a keeper, including when packet repricing applies.
        const repriced_packet = isRepricedPacket(request, relay);
        if (self.gas(request, relay, repriced_packet) > call.gas_limit) return failed;
        const keepers = self.keepers orelse return error.CosmosKeeperRequired;
        const source = repriced_packet and
            (keepers.receiver_is_source(keepers.context, request) catch |err| switch (err) {
                error.NativeRejected => return failed,
                else => return err,
            });
        const required = self.gas(request, relay, source);
        if (required > call.gas_limit) return failed;
        const reply = keepers.execute(keepers.context, request) catch |err| switch (err) {
            error.NativeRejected => return failed,
            else => return err,
        };
        return .{ .status = .success, .gas_used = required, .output = try encodeReply(call, method.output, reply) };
    }

    fn gas(self: *const Dispatcher, request: Request, relay: bool, source: bool) u64 {
        const input = request.call.input;
        var base = if (source) @as(u64, 51_705) else request.method.gas;
        if (!relay and request.version != .v1_1_rc0 and std.mem.eql(u8, request.method.name, "submitMsgs")) {
            base +|= self.max_callback_gas;
        }
        if (!relay or request.version == .v1_1_rc0) return base +| (input.len *| self.write_cost_per_byte);

        var intrinsic: u64 = 21_000;
        for (input) |byte| intrinsic +|= if (byte == 0) @as(u64, 4) else 16;
        return (base +| (input.len *| 10)) -| intrinsic;
    }
};

fn isRepricedPacket(request: Request, relay: bool) bool {
    return relay and (request.version == .v1_4 or request.version == .v1_5) and
        std.mem.eql(u8, request.method.name, "recvPacket");
}

fn stringReply(call: evm.StatefulPrecompileCall, bytes: []const u8) ![]const u8 {
    const aligned = std.math.add(usize, bytes.len, 31) catch return error.InvalidKeeperReply;
    const len = std.math.add(usize, 64, aligned & ~@as(usize, 31)) catch return error.InvalidKeeperReply;
    const out = try call.allocator.alloc(u8, len);
    @memset(out, 0);
    out[31] = 32;
    std.mem.writeInt(u256, out[32..64], bytes.len, .big);
    @memcpy(out[64..][0..bytes.len], bytes);
    return out;
}

fn encodeReply(call: evm.StatefulPrecompileCall, kind: methods.Output, reply: Reply) ![]const u8 {
    const word: u256 = switch (kind) {
        .protobuf => return switch (reply) {
            .bytes => |bytes| call.allocator.dupe(u8, bytes),
            else => error.InvalidKeeperReply,
        },
        .string => return switch (reply) {
            .bytes => |bytes| stringReply(call, bytes),
            else => error.InvalidKeeperReply,
        },
        .boolean => if (reply == .boolean) @intFromBool(reply.boolean) else return error.InvalidKeeperReply,
        .uint64 => if (reply == .uint64) reply.uint64 else return error.InvalidKeeperReply,
        .uint256 => if (reply == .uint256) reply.uint256 else return error.InvalidKeeperReply,
    };
    const out = try call.allocator.alloc(u8, 32);
    std.mem.writeInt(u256, out[0..32], word, .big);
    return out;
}
