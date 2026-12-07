//! Additive chain registry ABI. All metadata comes from registry.ChainId.ALL.
//! Output records own their inline names; these functions allocate no memory.
const std = @import("std");
const api = @import("evm_c_api.zig");
pub const registry = @import("evm").chains.registry;

pub const ChainInfoFFI = extern struct {
    chain_id: u64,
    name: [32]u8,
    name_len: usize,
    max_bytecode_size: u32,
    max_initcode_size: u32,
    block_gas_limit: u64,
    base_fee_collector: [20]u8,
    family: u8,
    base_fee_sink: u8,
    gas_accounting_model: u8,
    default_hardfork: u8,
    is_supported: bool,
};

comptime {
    if (@sizeOf(usize) == 8 and @sizeOf(ChainInfoFFI) != 96) @compileError("ChainInfoFFI layout changed");
    for (registry.ChainId.ALL) |chain| {
        if (chain.name().len >= 32) @compileError("ChainInfoFFI name capacity exceeded");
    }
}

export fn guillotine_chain_count() usize {
    return registry.ChainId.ALL.len;
}

export fn guillotine_get_chain_id(handle: ?*api.EvmHandle, chain_id_out: ?*u64) bool {
    const out = chain_id_out orelse {
        api.setError("chain ID output is NULL", .{});
        return false;
    };
    out.* = api.readChainId(handle) orelse return false;
    return true;
}

fn writeInfo(comptime chain: registry.ChainId, out: *ChainInfoFFI) void {
    const spec = comptime registry.specFor(chain);
    @memset(std.mem.asBytes(out), 0);
    out.chain_id = spec.chain_id;
    @memcpy(out.name[0..spec.name.len], spec.name);
    out.name_len = spec.name.len;
    out.max_bytecode_size = spec.max_bytecode_size;
    out.max_initcode_size = spec.max_initcode_size;
    out.block_gas_limit = spec.block_gas_limit;
    out.family = switch (spec.family) {
        .ethereum_l1 => 0,
        .op_stack => 1,
        .arbitrum_orbit => 2,
        .custom_l1 => 3,
    };
    out.base_fee_sink = switch (spec.base_fee_sink) {
        .burn => 0,
        .collector => 1,
        .sponsored_zero => 2,
    };
    if (spec.base_fee_sink == .collector) out.base_fee_collector = spec.base_fee_sink.collector.bytes;
    out.gas_accounting_model = switch (spec.gas_accounting) {
        .gas_used => 0,
        .gas_limit_upfront => 1,
        .op_stack_l1_da => 2,
        .cosmos_ethermint => 3,
        .arbitrum_2d => 4,
    };
    out.default_hardfork = @backingInt(spec.hardfork);
    out.is_supported = true;
}

export fn guillotine_chain_info(chain_id: u64, out: ?*ChainInfoFFI) bool {
    const target = out orelse {
        api.setError("chain info output is NULL", .{});
        return false;
    };
    inline for (registry.ChainId.ALL) |chain| {
        if (chain_id == chain.numericId()) {
            writeInfo(chain, target);
            return true;
        }
    }
    api.setError("Chain ID {d} is not registered", .{chain_id});
    return false;
}

export fn guillotine_chain_info_at(index: usize, out: ?*ChainInfoFFI) bool {
    if (index >= registry.ChainId.ALL.len) {
        api.setError("Chain index {d} is outside the registry", .{index});
        return false;
    }
    return guillotine_chain_info(registry.ChainId.ALL[index].numericId(), out);
}

export fn guillotine_chain_id_from_name(name: ?[*]const u8, name_len: usize, chain_id_out: ?*u64) bool {
    const out = chain_id_out orelse {
        api.setError("chain ID output is NULL", .{});
        return false;
    };
    const bytes = api.inputSlice(name, name_len, "chain name") orelse return false;
    const canonical = if (std.mem.eql(u8, bytes, "optimism") or std.mem.eql(u8, bytes, "op_mainnet"))
        "op-mainnet"
    else if (std.mem.eql(u8, bytes, "arbitrum")) "arbitrum-one" else bytes;
    for (registry.ChainId.ALL) |chain| {
        if (std.mem.eql(u8, canonical, chain.name())) {
            out.* = chain.numericId();
            return true;
        }
    }
    api.setError("Chain name is not registered", .{});
    return false;
}

test "chain ABI registry mirrors every canonical specification" {
    try std.testing.expectEqual(registry.ChainId.ALL.len, guillotine_chain_count());
    inline for (registry.ChainId.ALL, 0..) |chain, index| {
        var info: ChainInfoFFI = undefined;
        try std.testing.expect(guillotine_chain_info_at(index, &info));
        const spec = comptime registry.specFor(chain);
        try std.testing.expectEqual(spec.chain_id, info.chain_id);
        try std.testing.expectEqualStrings(spec.name, info.name[0..info.name_len]);
        try std.testing.expectEqual(spec.max_bytecode_size, info.max_bytecode_size);
        try std.testing.expectEqual(spec.max_initcode_size, info.max_initcode_size);
        try std.testing.expectEqual(spec.block_gas_limit, info.block_gas_limit);
        try std.testing.expectEqual(@backingInt(spec.hardfork), info.default_hardfork);
    }
}

pub const ChainTxMeta = @import("evm_c_api_chain_execution.zig").Meta;
const execution = @import("evm_c_api_chain_execution.zig");

export fn guillotine_evm_create_for_chain(
    block_info: ?*const api.BlockInfoFFI,
    chain_id: u64,
    options: ?*const api.ExecutionOptionsFFI,
) ?*api.EvmHandle {
    const info = block_info orelse {
        api.setError("block_info is NULL", .{});
        return null;
    };
    const chain = registry.ChainId.fromNumericId(chain_id) orelse {
        api.setError("Chain ID {d} is not registered", .{chain_id});
        return null;
    };
    const chosen = api.readOptions(options) orelse return null;
    if (!chosen.enable_cold_tier0 or !chosen.enable_fusion or chosen.enable_jit) {
        api.setError("Chain hosts require fusion and cold Tier 0 with JIT disabled", .{});
        return null;
    }
    const Job = struct {
        chain: registry.ChainId,
        info: *const api.BlockInfoFFI,
        result: anyerror!*api.HandleBox = error.CreateDidNotRun,
        fn work(self: *@This()) void {
            switch (self.chain) {
                inline else => |cid| self.result = execution.create(cid, self.info),
            }
        }
    };
    var job = Job{ .chain = chain, .info = info };
    const thread = std.Thread.spawn(.{ .stack_size = 32 * 1024 * 1024 }, Job.work, .{&job}) catch |err| {
        api.setError("Chain creation failed: {s}", .{@errorName(err)});
        return null;
    };
    thread.join();
    const box = job.result catch |err| {
        api.setError("Chain creation failed: {s}", .{@errorName(err)});
        return null;
    };
    return api.registerBox(box);
}

pub fn run(
    box: *api.HandleBox,
    params: *const api.TxParamsFFI,
    meta: ?*const ChainTxMeta,
    simulate: bool,
) ?*api.EvmResult {
    const chain = box.chain_id orelse {
        api.setError("execute_chain_tx requires a create_for_chain handle", .{});
        return null;
    };
    const fields = if (meta) |ptr| ptr.* else std.mem.zeroes(ChainTxMeta);
    switch (chain) {
        inline else => |cid| {
            const hosts = @import("evm_c_api_chain_hosts.zig");
            const host: *hosts.Host(cid) = @ptrCast(@alignCast(box.chain_host.?));
            const vm = hosts.vm(host);
            var committed = false;
            var mark = execution.HostCheckpoint(hosts.Host(cid)).init(host) catch |err| {
                api.setError("Chain host checkpoint failed: {s}", .{@errorName(err)});
                return null;
            };
            defer mark.finish(committed);
            const depth = vm.database.snapshot_depth();
            const snapshot = vm.database.create_snapshot() catch |err| {
                api.setError("Chain snapshot failed: {s}", .{@errorName(err)});
                return null;
            };
            const origin = vm.origin;
            const price = vm.gas_price;
            const context = vm.context;
            defer {
                vm.origin = origin;
                vm.gas_price = price;
                vm.context = context;
                vm.database.revert_to_depth(depth);
            }
            const result = execution.execute(cid, box, params, fields) catch |err| {
                api.setError("Chain transaction failed: {s}", .{@errorName(err)});
                return null;
            };
            if (!simulate) vm.database.commit_snapshot(snapshot) catch |err| {
                api.freeResult(result);
                api.setError("Chain commit failed: {s}", .{@errorName(err)});
                return null;
            };
            committed = !simulate;
            return result;
        },
    }
}

export fn guillotine_execute_chain_tx(
    handle: ?*api.EvmHandle,
    params: ?*const api.TxParamsFFI,
    meta: ?*const ChainTxMeta,
) ?*api.EvmResult {
    const box = api.acquireHandle(handle) orelse return null;
    defer api.releaseHandle(box);
    const p = params orelse {
        api.setError("params is NULL", .{});
        return null;
    };
    return run(box, p, meta, false);
}

pub fn setBlock(box: *api.HandleBox, info: *const api.BlockInfoFFI) bool {
    const chain = box.chain_id orelse return false;
    if (info.chain_id != chain.numericId()) {
        api.setError("A chain handle cannot change chain ID", .{});
        return false;
    }
    switch (chain) {
        inline else => |cid| {
            const hosts = @import("evm_c_api_chain_hosts.zig");
            const host: *hosts.Host(cid) = @ptrCast(@alignCast(box.chain_host.?));
            const result = if (comptime cid == .robinhood or cid == .robinhood_testnet)
                host.setBlock(execution.blockFor(cid, info), info.number)
            else
                host.setBlock(execution.blockFor(cid, info));
            if (@typeInfo(@TypeOf(result)) == .error_union) result catch |err| {
                api.setError("Chain block rejected: {s}", .{@errorName(err)});
                return false;
            };
        },
    }
    api.ffi_allocator.free(box.ext.block_hashes);
    box.ext.block_hashes = &.{};
    return true;
}

pub fn prepareCall(box: *api.HandleBox, params: *const api.CallParams) void {
    const chain = box.chain_id orelse return;
    switch (chain) {
        inline else => |cid| {
            const hosts = @import("evm_c_api_chain_hosts.zig");
            const host: *hosts.Host(cid) = @ptrCast(@alignCast(box.chain_host.?));
            if (@hasDecl(hosts.Host(cid), "attachPrecompiles")) host.attachPrecompiles();
            if (comptime cid == .cronos or cid == .cronos_testnet) {
                if (host.dispatcher.version != null) {
                    host.inner.setStatefulPrecompileDispatcher(host.dispatcher.runtime());
                }
            }
            if (comptime cid == .arbitrum_one or cid == .arbitrum_nova) {
                host.prepareCall(.{ .bytes = params.caller }, std.mem.readInt(u256, &params.value, .big));
            }
        },
    }
}

pub fn callArbitrum(
    box: *api.HandleBox,
    p: *const api.CallParams,
    input: []const u8,
    mode: api.ExecMode,
) ?*api.EvmResult {
    const hosts = @import("evm_c_api_chain_hosts.zig");
    inline for (.{ registry.ChainId.arbitrum_one, registry.ChainId.arbitrum_nova }) |cid| {
        if (box.chain_id == cid) {
            const host: *hosts.Host(cid) = @ptrCast(@alignCast(box.chain_host.?));
            const mark = host.state.snapshot() catch |err| {
                api.setError("ArbOS snapshot failed: {s}", .{@errorName(err)});
                return null;
            };
            const result = api.execute(&host.vm, p, input, mode, false, null, &box.ext);
            if (mode == .simulate or result == null or !result.?.success) {
                host.state.rollback(mark);
            } else host.state.commit(mark);
            return result;
        }
    }
    api.setError("Expected Arbitrum handle", .{});
    return null;
}

/// Native hosts also write protocol accounts directly, outside EVM frame hooks.
/// Include those owned database records when exporting a chain state dump.
pub fn trackState(box: *api.HandleBox) !void {
    const chain = box.chain_id orelse return;
    switch (chain) {
        inline else => |cid| {
            const hosts = @import("evm_c_api_chain_hosts.zig");
            const host: *hosts.Host(cid) = @ptrCast(@alignCast(box.chain_host.?));
            const vm = hosts.vm(host);
            var accounts = vm.database.accounts.keyIterator();
            while (accounts.next()) |address| try vm.touchAddress(.{ .bytes = address.* });
            var slots = vm.database.storage.iterator();
            while (slots.next()) |entry| {
                try vm.touchAddress(.{ .bytes = entry.key_ptr.address });
                try vm.touchStorageSlot(.{ .bytes = entry.key_ptr.address }, entry.key_ptr.key);
            }
        },
    }
}
