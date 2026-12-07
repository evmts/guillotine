//! Standard EVMC ABI v12 shared library implementation for Guillotine.
//!
//! Exports `evmc_create_guillotine()`, allowing any EVMC-compatible Ethereum client
//! or test runner (Erigon, Nethermind, Silkworm, Besu, evmc-vmtester) to load
//! `libguillotine_evmc` dynamically and execute EVM bytecode through Guillotine's
//! `preserve_none` tailcall dispatch engine.

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const types = @import("evmc_types.zig");

pub const guillotine_embedded = true;

pub const EVMC_ABI_VERSION = types.EVMC_ABI_VERSION;
pub const EVMC_CAPABILITY_EVM1 = types.EVMC_CAPABILITY_EVM1;
pub const EVMC_STATIC = types.EVMC_STATIC;
pub const EvmcBytes32 = types.EvmcBytes32;
pub const EvmcAddress = types.EvmcAddress;
pub const EvmcCallKind = types.EvmcCallKind;
pub const EvmcStatusCode = types.EvmcStatusCode;
pub const EvmcRevision = types.EvmcRevision;
pub const EvmcSetOptionResult = types.EvmcSetOptionResult;
pub const EvmcStorageStatus = types.EvmcStorageStatus;
pub const EvmcAccessStatus = types.EvmcAccessStatus;
pub const EvmcMessage = types.EvmcMessage;
pub const EvmcTxContext = types.EvmcTxContext;
pub const EvmcHostContext = types.EvmcHostContext;
pub const EvmcReleaseResultFn = types.EvmcReleaseResultFn;
pub const EvmcResult = types.EvmcResult;
pub const EvmcHostInterface = types.EvmcHostInterface;
pub const EvmcVm = types.EvmcVm;

/// Each EVMC message gets fresh host-backed execution state. A VM instance can
/// retain one bounded dispatch cache for a particular hardfork and fusion mode.
const cold_tier0 = true;
const jit = false;

const GuillotineEvmcInstance = struct {
    vm: EvmcVm,
    enable_fusion: bool = true,
    lock: std.atomic.Mutex = .unlocked,
    cache: ?Cache = null,

    const Cache = struct {
        fork: evm.Hardfork,
        fusion: bool,
        data: *anyopaque,
        destroy: *const fn (*anyopaque) void,
    };

    fn acquire(
        self: *GuillotineEvmcInstance,
        comptime Vm: type,
        comptime fork: evm.Hardfork,
        comptime fusion: bool,
    ) !*Vm.DispatchCache {
        if (self.cache) |cached| {
            if (cached.fork == fork and cached.fusion == fusion) return @ptrCast(@alignCast(cached.data));
            cached.destroy(cached.data);
            self.cache = null;
        }
        const saved = try c_alloc.create(Vm.DispatchCache);
        saved.initInPlace(c_alloc);
        self.cache = .{ .fork = fork, .fusion = fusion, .data = saved, .destroy = struct {
            fn destroy(data: *anyopaque) void {
                const cache: *Vm.DispatchCache = @ptrCast(@alignCast(data));
                cache.deinit();
                c_alloc.destroy(cache);
            }
        }.destroy };
        return saved;
    }
};

const host_db = @import("evmc_host_db.zig");
pub const EvmcHostDb = host_db.EvmcHostDb;
const bytes32ToU256 = host_db.bytes32ToU256;
const u256ToBytes32 = host_db.u256ToBytes32;

const c_alloc = std.heap.c_allocator;

fn releaseOutput(res: *const EvmcResult) callconv(.c) void {
    if (res.output_data) |ptr| {
        if (res.output_size > 0) c_alloc.free(ptr[0..res.output_size]);
    }
}

fn emptyResult(status: EvmcStatusCode, gas_left: i64) EvmcResult {
    return .{
        .status_code = status,
        .gas_left = gas_left,
        .gas_refund = 0,
        .output_data = null,
        .output_size = 0,
        .release = null,
        .create_address = .{ .bytes = @splat(0) },
    };
}

fn buildBlockAndTx(host: ?*const EvmcHostInterface, ctx: ?*EvmcHostContext, msg: *const EvmcMessage) struct {
    block: evm.BlockInfo,
    tx: evm.TransactionContext,
    gas_price: u256,
    origin: primitives.Address,
} {
    var block = evm.BlockInfo.init();
    var origin = primitives.Address{ .bytes = msg.sender.bytes };
    var gas_price: u256 = 0;
    var blob_hashes: []const [32]u8 = &.{};
    if (host) |h| {
        const tc = h.get_tx_context(ctx);
        gas_price = bytes32ToU256(tc.tx_gas_price);
        origin = .{ .bytes = tc.tx_origin.bytes };
        block.coinbase = .{ .bytes = tc.block_coinbase.bytes };
        block.number = if (tc.block_number > 0) @intCast(tc.block_number) else 0;
        block.timestamp = if (tc.block_timestamp > 0) @intCast(tc.block_timestamp) else 0;
        block.gas_limit = if (tc.block_gas_limit >= 0) @intCast(tc.block_gas_limit) else 0;
        block.difficulty = bytes32ToU256(tc.block_prev_randao);
        block.prev_randao = tc.block_prev_randao.bytes;
        block.chain_id = @truncate(bytes32ToU256(tc.chain_id));
        block.base_fee = @truncate(bytes32ToU256(tc.block_base_fee));
        block.blob_base_fee = @truncate(bytes32ToU256(tc.blob_base_fee));
        if (tc.blob_hashes) |bh_ptr| {
            if (tc.blob_hashes_count > 0) {
                const raw_ptr: [*]const [32]u8 = @ptrCast(bh_ptr);
                blob_hashes = raw_ptr[0..tc.blob_hashes_count];
            }
        }
    }
    const tx = evm.TransactionContext{
        .gas_limit = if (msg.gas > 0) @intCast(msg.gas) else 0,
        .coinbase = block.coinbase,
        .chain_id = block.chain_id,
        .blob_base_fee = block.blob_base_fee,
        .blob_versioned_hashes = blob_hashes,
        .is_blob_transaction = blob_hashes.len > 0,
    };
    return .{ .block = block, .tx = tx, .gas_price = gas_price, .origin = origin };
}

fn statusFromCallResult(call_res: anytype) EvmcStatusCode {
    if (call_res.success) return .success;
    if (call_res.reverted) return .revert;
    return switch (call_res.halt_reason) {
        .out_of_gas => .out_of_gas,
        .invalid_instruction => .invalid_instruction,
        .undefined_instruction => .undefined_instruction,
        .bad_jump_destination => .bad_jump_destination,
        .stack_underflow => .stack_underflow,
        .stack_overflow => .stack_overflow,
        .static_mode_violation => .static_mode_violation,
        .invalid_memory_access => .invalid_memory_access,
        .out_of_memory => .out_of_memory,
        .none, .failure => .failure,
    };
}

fn finalizeCreateCode(comptime hardfork: evm.Hardfork, call_res: anytype) ?EvmcStatusCode {
    const out = call_res.output;
    if (comptime hardfork.isAtLeast(.LONDON)) {
        if (out.len > 0 and out[0] == 0xEF) return .contract_validation_failure;
    }
    if (comptime hardfork.isAtLeast(.SPURIOUS_DRAGON)) {
        const eip170_max_code_size: usize = 24_576;
        if (out.len > eip170_max_code_size) return .out_of_gas;
    }
    const deposit_gas: u64 = @as(u64, out.len) *| primitives.GasConstants.CreateDataGas;
    if (deposit_gas > call_res.gas_left) {
        if (comptime hardfork.isAtLeast(.HOMESTEAD)) return .out_of_gas;
        call_res.output = &.{};
        return null;
    }
    call_res.gas_left -= deposit_gas;
    return null;
}

fn packEvmcResult(call_res: anytype, gas_refund: i64, status_override: ?EvmcStatusCode, out_dup: ?[]const u8) EvmcResult {
    evm.invariant.assert(call_res.gas_left <= @as(u64, std.math.maxInt(i64)), "packEvmcResult: gas_left overflows i64");
    const status = status_override orelse statusFromCallResult(call_res);
    const out_ptr: ?[*]const u8 = if (out_dup) |buf| buf.ptr else null;
    const out_len: usize = if (out_dup) |buf| buf.len else 0;
    return EvmcResult{
        .status_code = status,
        .gas_left = @intCast(call_res.gas_left),
        .gas_refund = if (status == .success) gas_refund else 0,
        .output_data = out_ptr,
        .output_size = out_len,
        .release = if (out_ptr != null) releaseOutput else null,
        .create_address = if (call_res.created_address) |ca| .{ .bytes = ca.bytes } else .{ .bytes = @splat(0) },
    };
}

fn MessageVm(comptime hardfork: evm.Hardfork, comptime enable_fusion: bool) type {
    return evm.Evm(.{
        .eips = .{ .hardfork = hardfork },
        .enable_fusion = enable_fusion,
        .enable_cold_tier0 = cold_tier0,
        .DatabaseType = EvmcHostDb,
        .borrow_dispatch_cache = true,
        .enable_beacon_roots = false,
        .enable_historical_block_hashes = false,
    });
}

fn executeForFork(
    comptime hardfork: evm.Hardfork,
    comptime enable_fusion: bool,
    inst: *GuillotineEvmcInstance,
    host: ?*const EvmcHostInterface,
    ctx: ?*EvmcHostContext,
    msg: *const EvmcMessage,
    code_ptr: ?[*]const u8,
    code_size: usize,
) EvmcResult {
    if (msg.gas < 0) return emptyResult(.out_of_gas, 0);
    if (msg.depth < 0) return emptyResult(.rejected, msg.gas);
    if (msg.depth > 1024) return emptyResult(.call_depth_exceeded, 0);
    if (code_ptr == null and code_size > 0) return emptyResult(.rejected, msg.gas);
    if (msg.input_data == null and msg.input_size > 0) return emptyResult(.rejected, msg.gas);
    switch (msg.kind) {
        .call, .delegatecall, .callcode, .create, .create2 => {},
        else => return emptyResult(.rejected, msg.gas),
    }

    const EvmType = MessageVm(hardfork, enable_fusion);

    var db = EvmcHostDb.init(c_alloc, host, ctx);
    defer db.deinit();

    const code_slice: []const u8 = if (code_ptr) |p| p[0..code_size] else &.{};
    const input_slice: []const u8 = if (msg.input_data) |p| p[0..msg.input_size] else &.{};
    const is_create = msg.kind == .create or msg.kind == .create2;
    const is_static = (msg.flags & EVMC_STATIC) != 0;
    if (is_create and is_static) return emptyResult(.static_mode_violation, 0);

    var code_hash: ?[32]u8 = null;
    if (code_slice.len > 0 and !is_create) {
        const hash = db.set_code(code_slice) catch return emptyResult(.out_of_memory, 0);
        code_hash = hash;
        if (host == null) {
            const target_addr = if (msg.kind == .delegatecall or msg.kind == .callcode) msg.code_address else msg.recipient;
            const existing = db.get_account(target_addr.bytes) catch return emptyResult(.out_of_memory, 0);
            var acc = existing orelse evm.Account.zero();
            acc.code_hash = hash;
            db.set_account(target_addr.bytes, acc) catch return emptyResult(.out_of_memory, 0);
        }
    }

    const env = buildBlockAndTx(host, ctx, msg);
    var vm = EvmType.init(c_alloc, &db, env.block, env.tx, env.gas_price, env.origin) catch {
        return emptyResult(.internal_error, 0);
    };
    defer vm.deinit();
    // Host callbacks may reenter this instance. Contending executions use
    // their own bounded cache and never wait on an outer message.
    const locked = inst.lock.tryLock();
    defer if (locked) inst.lock.unlock();
    if (locked) vm.borrowed_dispatch = inst.acquire(EvmType, hardfork, enable_fusion) catch return emptyResult(.out_of_memory, 0);

    var call_res = vm.executePreFundedCode(
        .{ .bytes = code_slice, .hash = code_hash },
        if (is_create) &.{} else input_slice,
        @intCast(msg.gas),
        primitives.Address{ .bytes = msg.recipient.bytes },
        primitives.Address{ .bytes = msg.sender.bytes },
        bytes32ToU256(msg.value),
        is_static,
        @intCast(msg.depth),
    );
    if (vm.host_failure != null or db.failure != null) {
        db.rollbackAllHostWrites();
        const vm_oom = if (vm.host_failure) |err| err == error.OutOfMemory else false;
        const db_oom = if (db.failure) |err| err == error.OutOfMemory else false;
        return emptyResult(if (vm_oom or db_oom) .out_of_memory else .internal_error, 0);
    }

    if (is_create and call_res.success) {
        if (finalizeCreateCode(hardfork, &call_res)) |create_err| {
            db.rollbackAllHostWrites();
            return emptyResult(create_err, 0);
        }
    }

    const out_dup: ?[]const u8 = if (call_res.output.len > 0)
        (c_alloc.dupe(u8, call_res.output) catch {
            db.rollbackAllHostWrites();
            return emptyResult(.out_of_memory, 0);
        })
    else
        null;

    if (call_res.success) {
        db.flushToHost();
    } else {
        db.rollbackAllHostWrites();
    }
    const total_refund: i64 = db.host_refund +| @as(i64, @intCast(vm.gas_refund_counter));
    return packEvmcResult(call_res, total_refund, null, out_dup);
}

fn dispatchRevision(
    comptime enable_fusion: bool,
    inst: *GuillotineEvmcInstance,
    host: ?*const EvmcHostInterface,
    ctx: ?*EvmcHostContext,
    rev: EvmcRevision,
    msg: *const EvmcMessage,
    code: ?[*]const u8,
    code_size: usize,
) EvmcResult {
    return switch (rev) {
        .frontier => executeForFork(.FRONTIER, enable_fusion, inst, host, ctx, msg, code, code_size),
        .homestead => executeForFork(.HOMESTEAD, enable_fusion, inst, host, ctx, msg, code, code_size),
        .tangerine_whistle => executeForFork(.TANGERINE_WHISTLE, enable_fusion, inst, host, ctx, msg, code, code_size),
        .spurious_dragon => executeForFork(.SPURIOUS_DRAGON, enable_fusion, inst, host, ctx, msg, code, code_size),
        .byzantium => executeForFork(.BYZANTIUM, enable_fusion, inst, host, ctx, msg, code, code_size),
        .constantinople => executeForFork(.CONSTANTINOPLE, enable_fusion, inst, host, ctx, msg, code, code_size),
        .petersburg => executeForFork(.PETERSBURG, enable_fusion, inst, host, ctx, msg, code, code_size),
        .istanbul => executeForFork(.ISTANBUL, enable_fusion, inst, host, ctx, msg, code, code_size),
        .berlin => executeForFork(.BERLIN, enable_fusion, inst, host, ctx, msg, code, code_size),
        .london => executeForFork(.LONDON, enable_fusion, inst, host, ctx, msg, code, code_size),
        .paris => executeForFork(.MERGE, enable_fusion, inst, host, ctx, msg, code, code_size),
        .shanghai => executeForFork(.SHANGHAI, enable_fusion, inst, host, ctx, msg, code, code_size),
        .cancun => executeForFork(.CANCUN, enable_fusion, inst, host, ctx, msg, code, code_size),
        .prague => executeForFork(.PRAGUE, enable_fusion, inst, host, ctx, msg, code, code_size),
        .osaka => executeForFork(.OSAKA, enable_fusion, inst, host, ctx, msg, code, code_size),
        _ => emptyResult(.rejected, msg.gas),
    };
}

fn evmcDestroy(vm_ptr: *EvmcVm) callconv(.c) void {
    const inst: *GuillotineEvmcInstance = @fieldParentPtr("vm", vm_ptr);
    while (!inst.lock.tryLock()) std.atomic.spinLoopHint();
    if (inst.cache) |cache| {
        cache.destroy(cache.data);
        inst.cache = null;
    }
    inst.lock.unlock();
    c_alloc.destroy(inst);
}

fn evmcGetCapabilities(_: *EvmcVm) callconv(.c) u32 {
    return EVMC_CAPABILITY_EVM1;
}

fn evmcSetOption(vm_ptr: *EvmcVm, name_z: [*:0]const u8, value_z: [*:0]const u8) callconv(.c) EvmcSetOptionResult {
    const inst: *GuillotineEvmcInstance = @fieldParentPtr("vm", vm_ptr);
    const name = std.mem.span(name_z);
    const value = std.mem.span(value_z);
    if (std.mem.eql(u8, name, "fusion")) {
        @atomicStore(bool, &inst.enable_fusion, parseSwitch(value) orelse return .invalid_value, .monotonic);
        return .success;
    }
    // The fixed tiers accept the value they have, so a host can assert its setup.
    if (std.mem.eql(u8, name, "cold_tier0")) return fixedSwitch(value, cold_tier0);
    if (std.mem.eql(u8, name, "jit")) return fixedSwitch(value, jit);
    return .invalid_name;
}

/// Result of setting an option whose value is `fixed` in this library.
fn fixedSwitch(value: []const u8, fixed: bool) EvmcSetOptionResult {
    const wanted = parseSwitch(value) orelse return .invalid_value;
    return if (wanted == fixed) .success else .invalid_value;
}

/// "1" or "true" is on, "0" or "false" is off, anything else is invalid.
fn parseSwitch(value: []const u8) ?bool {
    if (std.mem.eql(u8, value, "1") or std.mem.eql(u8, value, "true")) return true;
    if (std.mem.eql(u8, value, "0") or std.mem.eql(u8, value, "false")) return false;
    return null;
}

fn evmcExecute(
    vm_ptr: *EvmcVm,
    host: ?*const EvmcHostInterface,
    ctx: ?*EvmcHostContext,
    rev: EvmcRevision,
    msg: *const EvmcMessage,
    code: ?[*]const u8,
    code_size: usize,
) callconv(.c) EvmcResult {
    const inst: *GuillotineEvmcInstance = @fieldParentPtr("vm", vm_ptr);
    if (@atomicLoad(bool, &inst.enable_fusion, .monotonic)) {
        return dispatchRevision(true, inst, host, ctx, rev, msg, code, code_size);
    }
    return dispatchRevision(false, inst, host, ctx, rev, msg, code, code_size);
}

/// EVMC loaders derive this symbol from the installed libguillotine_evmc filename.
pub export fn evmc_create_guillotine_evmc() callconv(.c) ?*EvmcVm {
    return evmc_create_guillotine();
}

/// Factory for clients linking Guillotine directly.
pub export fn evmc_create_guillotine() callconv(.c) ?*EvmcVm {
    const inst = c_alloc.create(GuillotineEvmcInstance) catch return null;
    inst.* = .{
        .vm = .{
            .abi_version = EVMC_ABI_VERSION,
            .name = "guillotine",
            .version = "0.1.1",
            .destroy = evmcDestroy,
            .execute = evmcExecute,
            .get_capabilities = evmcGetCapabilities,
            .set_option = evmcSetOption,
        },
        .enable_fusion = true,
    };
    return &inst.vm;
}

test "EVMC set_option switches fusion and reports the fixed Tier 0 and JIT settings" {
    const vm = evmc_create_guillotine() orelse return error.OutOfMemory;
    defer vm.destroy(vm);
    const set = vm.set_option orelse return error.MissingSetOption;
    const inst: *GuillotineEvmcInstance = @fieldParentPtr("vm", vm);

    try std.testing.expect(inst.enable_fusion);
    try std.testing.expectEqual(EvmcSetOptionResult.success, set(vm, "fusion", "false"));
    try std.testing.expect(!inst.enable_fusion);
    try std.testing.expectEqual(EvmcSetOptionResult.success, set(vm, "fusion", "1"));
    try std.testing.expect(inst.enable_fusion);
    // Tier 0 is always on and the JIT always off: only those values are accepted.
    try std.testing.expectEqual(EvmcSetOptionResult.success, set(vm, "cold_tier0", "1"));
    try std.testing.expectEqual(EvmcSetOptionResult.success, set(vm, "cold_tier0", "true"));
    try std.testing.expectEqual(EvmcSetOptionResult.invalid_value, set(vm, "cold_tier0", "0"));
    try std.testing.expectEqual(EvmcSetOptionResult.invalid_value, set(vm, "cold_tier0", "2"));
    try std.testing.expectEqual(EvmcSetOptionResult.success, set(vm, "jit", "0"));
    try std.testing.expectEqual(EvmcSetOptionResult.invalid_value, set(vm, "jit", "1"));
    try std.testing.expectEqual(EvmcSetOptionResult.invalid_value, set(vm, "jit", "on"));
    try std.testing.expectEqual(EvmcSetOptionResult.invalid_name, set(vm, "tier9", "1"));
}

test "EVMC execute promotes a hot Tier 0 loop and charges exact gas with and without fusion" {
    const vm = evmc_create_guillotine() orelse return error.OutOfMemory;
    defer vm.destroy(vm);
    const set = vm.set_option orelse return error.MissingSetOption;

    // Counts 4096 down to 0, which is 106496 static gas and so crosses the Tier 0
    // promotion threshold of 50000, then returns the word 7:
    // PUSH2 0x1000, JUMPDEST, PUSH1 1, SWAP1, SUB, DUP1, PUSH1 3, JUMPI,
    // PUSH1 7, PUSH1 0, MSTORE, PUSH1 32, PUSH1 0, RETURN.
    const code = [_]u8{
        0x61, 0x10, 0x00, 0x5b, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x03, 0x57,
        0x60, 0x07, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3,
    };
    var recipient: EvmcAddress = .{ .bytes = @splat(0) };
    recipient.bytes[19] = 0xc0;
    const msg = EvmcMessage{
        .kind = .call,
        .flags = 0,
        .depth = 0,
        .gas = 500_000,
        .recipient = recipient,
        .sender = .{ .bytes = @splat(0) },
        .input_data = null,
        .input_size = 0,
        .value = .{ .bytes = @splat(0) },
        .create2_salt = .{ .bytes = @splat(0) },
        .code_address = recipient,
        .code = null,
        .code_size = 0,
    };

    for ([_][*:0]const u8{ "1", "0" }) |fusion| {
        try std.testing.expectEqual(EvmcSetOptionResult.success, set(vm, "fusion", fusion));
        const res = vm.execute(vm, null, null, .osaka, &msg, &code, code.len);
        defer if (res.release) |release| release(&res);
        try std.testing.expectEqual(EvmcStatusCode.success, res.status_code);
        try std.testing.expectEqual(@as(usize, 32), res.output_size);
        try std.testing.expectEqual(@as(u8, 7), res.output_data.?[31]);
        // PUSH2 (3), 4096 loop passes of 26, four PUSH1 (12), MSTORE (3) and its
        // first memory word (3).
        try std.testing.expectEqual(@as(i64, 500_000 - 3 - 4096 * 26 - 12 - 6), res.gas_left);
    }
}

test "EVMC repeated messages reuse analysis and read the current calldata" {
    const vm = evmc_create_guillotine_evmc() orelse return error.OutOfMemory;
    defer vm.destroy(vm);
    const inst: *GuillotineEvmcInstance = @fieldParentPtr("vm", vm);
    // Return CALLDATALOAD(0) from a different message on each invocation.
    var code = [_]u8{ 0x60, 0, 0x35, 0x60, 0, 0x52, 0x60, 32, 0x60, 0, 0xf3 };
    var recipient: EvmcAddress = .{ .bytes = @splat(0) };
    recipient.bytes[19] = 0xc0;
    var msg = EvmcMessage{
        .kind = .call,
        .flags = 0,
        .depth = 0,
        .gas = 500_000,
        .recipient = recipient,
        .sender = .{ .bytes = @splat(0) },
        .input_data = null,
        .input_size = 0,
        .value = .{ .bytes = @splat(0) },
        .create2_salt = .{ .bytes = @splat(0) },
        .code_address = recipient,
        .code = null,
        .code_size = 0,
    };

    var input: [32]u8 = @splat(0);
    msg.input_data = &input;
    msg.input_size = input.len;
    for (1..4) |n| {
        input[31] = @intCast(n);
        const res = vm.execute(vm, null, null, .osaka, &msg, &code, code.len);
        defer if (res.release) |release| release(&res);
        try std.testing.expectEqual(EvmcStatusCode.success, res.status_code);
        try std.testing.expectEqualSlices(u8, &input, res.output_data.?[0..res.output_size]);
        try std.testing.expectEqual(msg.gas - 21, res.gas_left);
    }
    const cached: *MessageVm(.OSAKA, true).DispatchCache = @ptrCast(@alignCast(inst.cache.?.data));
    try std.testing.expectEqual(@as(u64, 1), cached.hits);
    // A host callback can execute another revision while its caller owns the cache.
    {
        try std.testing.expect(inst.lock.tryLock());
        defer inst.lock.unlock();
        const nested = vm.execute(vm, null, null, .london, &msg, &code, code.len);
        defer if (nested.release) |release| release(&nested);
        try std.testing.expectEqual(EvmcStatusCode.success, nested.status_code);
        try std.testing.expectEqualSlices(u8, &input, nested.output_data.?[0..nested.output_size]);
        try std.testing.expectEqual(@as(u64, 1), cached.hits);
        try std.testing.expectEqual(evm.Hardfork.OSAKA, inst.cache.?.fork);
    }
    // Same recipient and buffer address, different bytecode contents.
    code[2] = 0x15; // ISZERO(0)
    const changed = vm.execute(vm, null, null, .osaka, &msg, &code, code.len);
    defer if (changed.release) |release| release(&changed);
    try std.testing.expectEqual(EvmcStatusCode.success, changed.status_code);
    try std.testing.expectEqual(@as(u8, 1), changed.output_data.?[31]);
}

test "evmc_c_api bytes32 u256 roundtrip" {
    const val: u256 = 0x1234_5678_9abc_def0;
    try std.testing.expectEqual(val, bytes32ToU256(u256ToBytes32(val)));
}
