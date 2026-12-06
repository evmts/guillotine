//! Transaction-local Warp dispatcher. Output and event buffers live in the
//! VM call arena. The host copies return data before resetting that arena.
const std = @import("std");
const evm = @import("evm");
const ava = evm.chains.avalanche;
const warp = ava.precompiles;
const Call = evm.StatefulPrecompileCall;
const Output = evm.StatefulPrecompileOutput;

pub const Context = struct {
    network: u32,
    source: [32]u8,
    granite: bool,
    predicates: []const warp.Predicate,

    pub fn dispatch(ptr: ?*anyopaque, call: Call) anyerror!?Output {
        if (!call.address.eql(warp.WARP)) return null;
        const ctx: *const Context = @ptrCast(@alignCast(ptr orelse return error.MissingWarpContext));
        if (call.kind == .delegatecall or call.kind == .callcode) {
            if (ctx.granite) return .{ .status = .revert, .gas_used = call.gas_limit };
            if (call.timestamp >= 1754107200) return error.InvalidWarpDelegate;
        }
        const gas = warp.Gas.schedule(ctx.granite);
        const method = warp.decode(call.input) catch return halt(call);
        switch (method) {
            .id => {
                if (gas.id > call.gas_limit) return halt(call);
                const result = try call.allocator.dupe(u8, &ctx.source);
                return .{ .status = .success, .gas_used = gas.id, .output = result };
            },
            .send => |data| return try send(ctx, call, data),
            .message, .hash => |index| {
                const pred = if (index < ctx.predicates.len and ctx.predicates[index].valid)
                    ctx.predicates[index]
                else
                    null;
                const cost = gas.read +| if (pred) |p| gas.chunk *| p.chunks else 0;
                if (cost > call.gas_limit) return halt(call);
                if (pred) |p| if (p.is_hash != (method == .hash)) return halt(call);
                const out = try pack(call.allocator, pred, method == .hash);
                return .{ .status = .success, .gas_used = cost, .output = out };
            },
        }
    }

    fn send(ctx: *const Context, call: Call, data: []const u8) !Output {
        const cost = warp.Gas.send(call.input.len - 4);
        if (call.is_static or cost > call.gas_limit) return halt(call);
        const n = 76 + data.len;
        const event = try call.allocator.alloc(u8, 64 + std.mem.alignForward(usize, n, 32));
        @memset(event, 0);
        event[31] = 32;
        std.mem.writeInt(u256, event[32..64], n, .big);
        const msg = event[64..][0..n];
        try warp.unsignedFrom(msg, ctx.network, ctx.source, call.caller, data);
        const id = try call.allocator.create([32]u8);
        std.crypto.hash.sha2.Sha256.hash(msg, id, .{});
        const topics = [_]u256{
            std.mem.readInt(u256, &warp.event, .big),
            call.caller.toU256(),
            std.mem.readInt(u256, id, .big),
        };
        try call.host.emit_log(call.host.context, warp.WARP, &topics, event);
        return .{ .status = .success, .gas_used = cost, .output = id };
    }
};

fn halt(call: Call) Output {
    return .{ .status = .halt, .gas_used = call.gas_limit };
}

fn pack(arena: std.mem.Allocator, pred: ?warp.Predicate, hash: bool) ![]u8 {
    const length = if (pred) |p| p.data.len else 0;
    const out = try arena.alloc(u8, if (hash) 96 else 192 + std.mem.alignForward(usize, length, 32));
    @memset(out, 0);
    if (hash) {
        if (pred) |p| {
            out[0..32].* = p.source;
            @memcpy(out[32..64], p.data);
            out[95] = 1;
        }
        return out;
    }
    out[31] = 64;
    out[159] = 96;
    if (pred) |p| {
        out[63] = 1;
        out[64..96].* = p.source;
        out[108..128].* = p.sender.bytes;
        std.mem.writeInt(u256, out[160..192], length, .big);
        @memcpy(out[192..][0..length], p.data);
    }
    return out;
}
