//! Extended EVMC v12, C API Block Parallel, CallbackHostDb, and Execution Tiers Fuzz Tests
//!
//! Covers:
//! 1. `fuzzEvmcExecuteAndRevisions`: All 15 EVMC revisions + out-of-range revisions, all
//!    call kinds, `EVMC_STATIC`, negative gas/depth, depth > 1024, and fusion="1" vs "0" parity.
//! 2. `fuzzEvmcHostDbSnapshots`: Stateful model checker for `EvmcHostDb` (`evmc_set_storage`,
//!    `set_storage`, `set_transient_storage`, snapshots, `flushToHost`, `rollbackAllHostWrites`).
//! 3. `fuzzCApiBlockParallel`: `guillotine_execute_block_parallel` across mixed tx_type 0..4,
//!    malformed pointer/length pairs, and thread counts {1, 2, 4} vs serial parity.
//! 4. `fuzzCallbackHostDbModel`: Stateful model checker for `CallbackHostDb` + C ABI
//!    `guillotine_evm_create_with_host` with snapshots, ephemeral views, adversarial `get_code`,
//!    and injected host I/O failures.
//! 5. `fuzzCApiExtendedTiersAndDump`: `guillotine_evm_create_with_options` tier parity across
//!    `(enable_fusion, enable_cold_tier0, enable_jit)`, `guillotine_execute_tx`,
//!    `guillotine_simulate_tx` isolation, `guillotine_dump_state`, access lists, and blob hashes.

const std = @import("std");
const evm = @import("evm");
const c_api = @import("evm_c_api");
const evmc = @import("evmc_c_api");
const fuzz_alloc = @import("fuzz_alloc.zig");

comptime {
    _ = c_api;
    _ = evmc;
}

const EvmHandle = c_api.EvmHandle;
const BlockInfoFFI = c_api.BlockInfoFFI;
const CallParamsFFI = c_api.CallParams;
const TxParamsFFI = c_api.TxParamsFFI;
const EvmResultFFI = c_api.EvmResult;
const AccessListEntryFFI = c_api.AccessListEntryFFI;
const AuthorizationFFI = c_api.AuthorizationFFI;
const ExecutionOptionsFFI = c_api.ExecutionOptionsFFI;
const BlockTxFFI = c_api.BlockTxFFI;
const BlockResultFFI = c_api.BlockResultFFI;
const StateDumpFFI = c_api.StateDumpFFI;
const GuillotineHostAccount = evm.GuillotineHostAccount;
const GuillotineHostVTable = evm.GuillotineHostVTable;

extern "c" fn guillotine_init() void;
extern "c" fn guillotine_evm_create(block_info: ?*const BlockInfoFFI) ?*EvmHandle;
extern "c" fn guillotine_evm_create_with_host(
    block_info: ?*const BlockInfoFFI,
    vtable: ?*const GuillotineHostVTable,
    user_ctx: ?*anyopaque,
) ?*EvmHandle;
extern "c" fn guillotine_evm_create_with_options(
    block_info: ?*const BlockInfoFFI,
    options: ?*const ExecutionOptionsFFI,
) ?*EvmHandle;
extern "c" fn guillotine_execution_options_default(options: ?*ExecutionOptionsFFI) void;
extern "c" fn guillotine_get_execution_options(handle: ?*EvmHandle, options: ?*ExecutionOptionsFFI) bool;
extern "c" fn guillotine_evm_destroy(handle: ?*EvmHandle) void;
extern "c" fn guillotine_set_balance(handle: ?*EvmHandle, address: ?*const [20]u8, balance: ?*const [32]u8) bool;
extern "c" fn guillotine_get_balance(handle: ?*EvmHandle, address: ?*const [20]u8, balance_out: ?*[32]u8) bool;
extern "c" fn guillotine_set_nonce(handle: ?*EvmHandle, address: ?*const [20]u8, nonce: u64) bool;
extern "c" fn guillotine_get_nonce(handle: ?*EvmHandle, address: ?*const [20]u8, nonce_out: ?*u64) bool;
extern "c" fn guillotine_set_code(handle: ?*EvmHandle, address: ?*const [20]u8, code: ?[*]const u8, code_len: usize) bool;
extern "c" fn guillotine_set_storage(handle: ?*EvmHandle, address: ?*const [20]u8, key: ?*const [32]u8, value: ?*const [32]u8) bool;
extern "c" fn guillotine_get_storage(handle: ?*EvmHandle, address: ?*const [20]u8, key: ?*const [32]u8, value_out: ?*[32]u8) bool;
extern "c" fn guillotine_set_access_list(handle: ?*EvmHandle, entries: ?[*]const AccessListEntryFFI, count: usize) bool;
extern "c" fn guillotine_set_blob_hashes(handle: ?*EvmHandle, hashes: ?[*]const [32]u8, count: usize) bool;
extern "c" fn guillotine_set_blob_base_fee(handle: ?*EvmHandle, blob_base_fee: ?*const [32]u8) bool;
extern "c" fn guillotine_set_max_fee_per_blob_gas(handle: ?*EvmHandle, max_fee: ?*const [32]u8) bool;
extern "c" fn guillotine_call(handle: ?*EvmHandle, params: ?*const CallParamsFFI) ?*EvmResultFFI;
extern "c" fn guillotine_simulate(handle: ?*EvmHandle, params: ?*const CallParamsFFI) ?*EvmResultFFI;
extern "c" fn guillotine_execute_tx(handle: ?*EvmHandle, params: ?*const TxParamsFFI) ?*EvmResultFFI;
extern "c" fn guillotine_simulate_tx(handle: ?*EvmHandle, params: ?*const TxParamsFFI) ?*EvmResultFFI;
extern "c" fn guillotine_free_result(result: ?*EvmResultFFI) void;
extern "c" fn guillotine_execute_block_parallel(
    handle: ?*EvmHandle,
    txs: ?[*]const BlockTxFFI,
    tx_count: usize,
    threads: u32,
) ?*BlockResultFFI;
extern "c" fn guillotine_free_block_result(result: ?*BlockResultFFI) void;
extern "c" fn guillotine_dump_state(handle: ?*EvmHandle) ?*StateDumpFFI;
extern "c" fn guillotine_free_state_dump(dump: ?*StateDumpFFI) void;

// ============================================================================
// 1. EVMC Execute & Revisions Fuzzer
// ============================================================================

const FuzzEvmcHost = struct {
    allocator: std.mem.Allocator,
    storage: std.AutoHashMap(SlotKey, evmc.EvmcBytes32),
    transient: std.AutoHashMap(SlotKey, evmc.EvmcBytes32),
    warm_slots: std.AutoHashMap(SlotKey, void),
    log_count: usize = 0,
    selfdestruct_count: usize = 0,

    const SlotKey = struct { addr: [20]u8, key: [32]u8 };

    fn init(allocator: std.mem.Allocator) FuzzEvmcHost {
        return .{
            .allocator = allocator,
            .storage = std.AutoHashMap(SlotKey, evmc.EvmcBytes32).init(allocator),
            .transient = std.AutoHashMap(SlotKey, evmc.EvmcBytes32).init(allocator),
            .warm_slots = std.AutoHashMap(SlotKey, void).init(allocator),
        };
    }

    fn deinit(self: *FuzzEvmcHost) void {
        self.storage.deinit();
        self.transient.deinit();
        self.warm_slots.deinit();
    }

    fn fromCtx(ctx: ?*evmc.EvmcHostContext) *FuzzEvmcHost {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn accountExists(_: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress) callconv(.c) bool {
        return true;
    }

    fn getStorage(ctx: ?*evmc.EvmcHostContext, addr: *const evmc.EvmcAddress, key: *const evmc.EvmcBytes32) callconv(.c) evmc.EvmcBytes32 {
        const self = fromCtx(ctx);
        return self.storage.get(.{ .addr = addr.bytes, .key = key.bytes }) orelse .{ .bytes = @splat(0) };
    }

    fn setStorage(ctx: ?*evmc.EvmcHostContext, addr: *const evmc.EvmcAddress, key: *const evmc.EvmcBytes32, val: *const evmc.EvmcBytes32) callconv(.c) evmc.EvmcStorageStatus {
        const self = fromCtx(ctx);
        const sk = SlotKey{ .addr = addr.bytes, .key = key.bytes };
        const prev = self.storage.get(sk) orelse evmc.EvmcBytes32{ .bytes = @splat(0) };
        self.storage.put(sk, val.*) catch return .assigned;
        if (std.mem.eql(u8, &prev.bytes, &val.bytes)) return .assigned;
        const zero: [32]u8 = @splat(0);
        if (std.mem.eql(u8, &prev.bytes, &zero)) return .added;
        if (std.mem.eql(u8, &val.bytes, &zero)) return .deleted;
        return .modified;
    }

    fn getBalance(_: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress) callconv(.c) evmc.EvmcBytes32 {
        var bal: evmc.EvmcBytes32 = .{ .bytes = @splat(0) };
        bal.bytes[24] = 0x10;
        return bal;
    }

    fn getCodeSize(_: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress) callconv(.c) usize {
        return 0;
    }

    fn getCodeHash(_: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress) callconv(.c) evmc.EvmcBytes32 {
        return .{ .bytes = @splat(0) };
    }

    fn copyCode(_: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress, _: usize, _: [*]u8, _: usize) callconv(.c) usize {
        return 0;
    }

    fn selfdestruct(ctx: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress, _: *const evmc.EvmcAddress) callconv(.c) bool {
        const self = fromCtx(ctx);
        self.selfdestruct_count += 1;
        return true;
    }

    fn call(_: ?*evmc.EvmcHostContext, _: *const evmc.EvmcMessage) callconv(.c) evmc.EvmcResult {
        return .{
            .status_code = .failure,
            .gas_left = 0,
            .gas_refund = 0,
            .output_data = null,
            .output_size = 0,
            .release = null,
            .create_address = .{ .bytes = @splat(0) },
        };
    }

    fn getTxContext(_: ?*evmc.EvmcHostContext) callconv(.c) evmc.EvmcTxContext {
        var chain_id: evmc.EvmcBytes32 = .{ .bytes = @splat(0) };
        chain_id.bytes[31] = 1;
        var base_fee: evmc.EvmcBytes32 = .{ .bytes = @splat(0) };
        base_fee.bytes[31] = 1;
        return .{
            .tx_gas_price = base_fee,
            .tx_origin = .{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0xaa} },
            .block_coinbase = .{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0xbb} },
            .block_number = 20_000_000,
            .block_timestamp = 1_700_000_000,
            .block_gas_limit = 30_000_000,
            .block_prev_randao = .{ .bytes = @splat(0x11) },
            .chain_id = chain_id,
            .block_base_fee = base_fee,
            .blob_base_fee = base_fee,
            .blob_hashes = null,
            .blob_hashes_count = 0,
            .initcodes = null,
            .initcodes_count = 0,
        };
    }

    fn getBlockHash(_: ?*evmc.EvmcHostContext, number: i64) callconv(.c) evmc.EvmcBytes32 {
        var out: evmc.EvmcBytes32 = .{ .bytes = @splat(0) };
        if (number >= 0) {
            std.mem.writeInt(u64, out.bytes[24..32], @intCast(number), .big);
        }
        return out;
    }

    fn emitLog(ctx: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress, _: ?[*]const u8, _: usize, _: ?[*]const evmc.EvmcBytes32, _: usize) callconv(.c) void {
        const self = fromCtx(ctx);
        self.log_count += 1;
    }

    fn accessAccount(_: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress) callconv(.c) evmc.EvmcAccessStatus {
        return .warm;
    }

    fn accessStorage(ctx: ?*evmc.EvmcHostContext, addr: *const evmc.EvmcAddress, key: *const evmc.EvmcBytes32) callconv(.c) evmc.EvmcAccessStatus {
        const self = fromCtx(ctx);
        const sk = SlotKey{ .addr = addr.bytes, .key = key.bytes };
        const gop = self.warm_slots.getOrPut(sk) catch return .cold;
        return if (gop.found_existing) .warm else .cold;
    }

    fn getTransient(ctx: ?*evmc.EvmcHostContext, addr: *const evmc.EvmcAddress, key: *const evmc.EvmcBytes32) callconv(.c) evmc.EvmcBytes32 {
        const self = fromCtx(ctx);
        return self.transient.get(.{ .addr = addr.bytes, .key = key.bytes }) orelse .{ .bytes = @splat(0) };
    }

    fn setTransient(ctx: ?*evmc.EvmcHostContext, addr: *const evmc.EvmcAddress, key: *const evmc.EvmcBytes32, val: *const evmc.EvmcBytes32) callconv(.c) void {
        const self = fromCtx(ctx);
        self.transient.put(.{ .addr = addr.bytes, .key = key.bytes }, val.*) catch return;
    }

    const vtable = evmc.EvmcHostInterface{
        .account_exists = accountExists,
        .get_storage = getStorage,
        .set_storage = setStorage,
        .get_balance = getBalance,
        .get_code_size = getCodeSize,
        .get_code_hash = getCodeHash,
        .copy_code = copyCode,
        .selfdestruct = selfdestruct,
        .call = call,
        .get_tx_context = getTxContext,
        .get_block_hash = getBlockHash,
        .emit_log = emitLog,
        .access_account = accessAccount,
        .access_storage = accessStorage,
        .get_transient_storage = getTransient,
        .set_transient_storage = setTransient,
    };
};

pub fn fuzzEvmcExecuteAndRevisions(_: void, input: []const u8) anyerror!void {
    if (input.len < 6) return;
    const allocator = fuzz_alloc.get();

    const vm = evmc.evmc_create_guillotine() orelse return error.OutOfMemory;
    defer vm.destroy(vm);
    const set_opt = vm.set_option orelse return error.MissingSetOption;

    // Select revision across all 15 valid revisions (0..14) + out-of-range (-1, 15, 99).
    const rev_raw: c_int = switch (input[0] % 18) {
        0...14 => @intCast(input[0] % 18),
        15 => -1,
        16 => 15,
        else => 99,
    };
    const rev: evmc.EvmcRevision = @fromBackingInt(@intCast(rev_raw));

    // Select call kind across all 5 EVM1 kinds + eofcreate + out-of-range.
    const kind: evmc.EvmcCallKind = switch (input[1] % 7) {
        0 => .call,
        1 => .delegatecall,
        2 => .callcode,
        3 => .create,
        4 => .create2,
        5 => .eofcreate,
        else => @fromBackingInt(@intCast(99)),
    };

    const flags: u32 = if ((input[2] & 1) != 0) evmc.EVMC_STATIC else 0;
    const depth: i32 = switch ((input[2] >> 1) & 0x07) {
        0 => -1,
        1 => 1025,
        2 => 1024,
        3 => 1,
        else => 0,
    };
    const gas: i64 = switch ((input[2] >> 4) & 0x07) {
        0 => -100,
        1 => 0,
        2 => 1_000,
        3 => 50_000,
        else => 300_000,
    };

    const recipient = evmc.EvmcAddress{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0xc0} };
    const sender = evmc.EvmcAddress{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0xa0} };
    const code_addr = evmc.EvmcAddress{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0xc1} };

    const code = input[6..@min(input.len, 6 + 256)];
    const cd_len = @min(input[3] & 0x1f, code.len);
    const calldata = code[0..cd_len];

    var salt: evmc.EvmcBytes32 = .{ .bytes = @splat(0) };
    salt.bytes[31] = input[4];

    const msg = evmc.EvmcMessage{
        .kind = kind,
        .flags = flags,
        .depth = depth,
        .gas = gas,
        .recipient = recipient,
        .sender = sender,
        .input_data = if (calldata.len > 0) calldata.ptr else null,
        .input_size = calldata.len,
        .value = .{ .bytes = @splat(0) },
        .create2_salt = salt,
        .code_address = code_addr,
        .code = null,
        .code_size = 0,
    };

    // Prepare two identical hosts for fusion=1 vs fusion=0 parity.
    var host_on = FuzzEvmcHost.init(allocator);
    defer host_on.deinit();
    var host_off = FuzzEvmcHost.init(allocator);
    defer host_off.deinit();

    if (input[5] != 0) {
        const slot0 = FuzzEvmcHost.SlotKey{ .addr = recipient.bytes, .key = @splat(0) };
        var val: evmc.EvmcBytes32 = .{ .bytes = @splat(0) };
        val.bytes[31] = input[5];
        try host_on.storage.put(slot0, val);
        try host_off.storage.put(slot0, val);
    }

    const code_ptr: ?[*]const u8 = if (code.len > 0) code.ptr else null;

    try std.testing.expectEqual(evmc.EvmcSetOptionResult.success, set_opt(vm, "fusion", "1"));
    const r_on = vm.execute(vm, &FuzzEvmcHost.vtable, @ptrCast(&host_on), rev, &msg, code_ptr, code.len);
    defer if (r_on.release) |rel| rel(&r_on);

    try std.testing.expectEqual(evmc.EvmcSetOptionResult.success, set_opt(vm, "fusion", "0"));
    const r_off = vm.execute(vm, &FuzzEvmcHost.vtable, @ptrCast(&host_off), rev, &msg, code_ptr, code.len);
    defer if (r_off.release) |rel| rel(&r_off);

    // Exact parity between fusion="1" and fusion="0".
    try std.testing.expectEqual(r_on.status_code, r_off.status_code);
    try std.testing.expectEqual(r_on.gas_left, r_off.gas_left);
    try std.testing.expectEqual(r_on.gas_refund, r_off.gas_refund);
    try std.testing.expectEqual(r_on.output_size, r_off.output_size);
    if (r_on.output_size > 0) {
        try std.testing.expectEqualSlices(u8, r_on.output_data.?[0..r_on.output_size], r_off.output_data.?[0..r_off.output_size]);
    }
    try std.testing.expectEqualSlices(u8, &r_on.create_address.bytes, &r_off.create_address.bytes);
    try std.testing.expectEqual(host_on.log_count, host_off.log_count);
    try std.testing.expectEqual(host_on.selfdestruct_count, host_off.selfdestruct_count);

    // Boundary validation assertions.
    if (rev_raw < 0 or rev_raw > 14) {
        try std.testing.expectEqual(evmc.EvmcStatusCode.rejected, r_on.status_code);
    } else if (gas < 0) {
        try std.testing.expectEqual(evmc.EvmcStatusCode.out_of_gas, r_on.status_code);
    } else if (depth < 0) {
        try std.testing.expectEqual(evmc.EvmcStatusCode.rejected, r_on.status_code);
    } else if (depth > 1024) {
        try std.testing.expectEqual(evmc.EvmcStatusCode.call_depth_exceeded, r_on.status_code);
    } else if (kind != .call and kind != .delegatecall and kind != .callcode and kind != .create and kind != .create2) {
        try std.testing.expectEqual(evmc.EvmcStatusCode.rejected, r_on.status_code);
    } else if ((kind == .create or kind == .create2) and (flags & evmc.EVMC_STATIC) != 0) {
        try std.testing.expectEqual(evmc.EvmcStatusCode.static_mode_violation, r_on.status_code);
    }
}

// ============================================================================
// 2. EvmcHostDb Stateful Snapshot & Flush/Rollback Model Checker
// ============================================================================

const EVMC_NUM_ADDRS = 4;
const EVMC_NUM_SLOTS = 4;

fn evmcAddr(idx: usize) [20]u8 {
    var out: [20]u8 = @splat(0);
    out[19] = @intCast((idx % EVMC_NUM_ADDRS) + 1);
    return out;
}

fn slotKeyBytes(slot: usize) [32]u8 {
    var out: [32]u8 = @splat(0);
    out[31] = @intCast(slot);
    return out;
}

pub fn fuzzEvmcHostDbSnapshots(_: void, input: []const u8) anyerror!void {
    if (input.len < 4) return;
    const allocator = fuzz_alloc.get();

    var host = FuzzEvmcHost.init(allocator);
    defer host.deinit();

    // Seed initial host storage and transient storage from first 2 bytes.
    var init_host_storage: [EVMC_NUM_ADDRS][EVMC_NUM_SLOTS]u256 = @splat(@splat(0));
    var init_host_transient: [EVMC_NUM_ADDRS][EVMC_NUM_SLOTS]u256 = @splat(@splat(0));
    for (0..EVMC_NUM_ADDRS) |a| {
        for (0..EVMC_NUM_SLOTS) |s| {
            const sv: u256 = if (((input[0] >> @truncate((a + s) & 7)) & 1) != 0) (@as(u256, a + 1) * 10 + s + 1) else 0;
            if (sv != 0) {
                init_host_storage[a][s] = sv;
                var val_b: evmc.EvmcBytes32 = .{ .bytes = @splat(0) };
                std.mem.writeInt(u256, &val_b.bytes, sv, .big);
                try host.storage.put(.{ .addr = evmcAddr(a), .key = slotKeyBytes(s) }, val_b);
            }
            const tv: u256 = if (((input[1] >> @truncate((a + s) & 7)) & 1) != 0) (@as(u256, a + 1) * 100 + s + 1) else 0;
            if (tv != 0) {
                init_host_transient[a][s] = tv;
                var tval_b: evmc.EvmcBytes32 = .{ .bytes = @splat(0) };
                std.mem.writeInt(u256, &tval_b.bytes, tv, .big);
                try host.transient.put(.{ .addr = evmcAddr(a), .key = slotKeyBytes(s) }, tval_b);
            }
        }
    }

    var db = evmc.EvmcHostDb.init(allocator, &FuzzEvmcHost.vtable, @ptrCast(&host));
    defer db.deinit();

    const ModelState = struct {
        db_storage: [EVMC_NUM_ADDRS][EVMC_NUM_SLOTS]u256,
        db_transient: [EVMC_NUM_ADDRS][EVMC_NUM_SLOTS]u256,
        host_storage: [EVMC_NUM_ADDRS][EVMC_NUM_SLOTS]u256,
        dirty_storage: [EVMC_NUM_ADDRS][EVMC_NUM_SLOTS]bool,
        dirty_transient: [EVMC_NUM_ADDRS][EVMC_NUM_SLOTS]bool,
    };

    var ref = ModelState{
        .db_storage = init_host_storage,
        .db_transient = init_host_transient,
        .host_storage = init_host_storage,
        .dirty_storage = @splat(@splat(false)),
        .dirty_transient = @splat(@splat(false)),
    };

    const SnapEntry = struct { id: u64, state: ModelState };
    var snaps = std.ArrayList(SnapEntry).empty;
    defer snaps.deinit(allocator);

    var i: usize = 2;
    while (i + 3 <= input.len) : (i += 3) {
        const op = input[i];
        const a: usize = input[i + 1] % EVMC_NUM_ADDRS;
        const s: usize = (input[i + 1] >> 4) % EVMC_NUM_SLOTS;
        const val: u256 = if (input[i + 2] < 32) 0 else @as(u256, input[i + 2]);
        const addr = evmcAddr(a);

        switch (op % 7) {
            0 => { // evmc_set_storage (live write to host + inner)
                _ = try db.evmc_set_storage(addr, s, val);
                ref.db_storage[a][s] = val;
                ref.host_storage[a][s] = val;
            },
            1 => { // set_storage (deferred dirty write to inner)
                try db.set_storage(addr, s, val);
                ref.db_storage[a][s] = val;
                ref.dirty_storage[a][s] = true;
            },
            2 => { // set_transient_storage
                try db.set_transient_storage(addr, s, val);
                ref.db_transient[a][s] = val;
                ref.dirty_transient[a][s] = true;
            },
            3 => { // create_snapshot (depth <= 6)
                if (snaps.items.len < 6) {
                    const id = try db.create_snapshot();
                    try snaps.append(allocator, .{ .id = id, .state = ref });
                }
            },
            4 => { // revert_to_snapshot
                if (snaps.items.len > 0) {
                    const pos = input[i + 2] % snaps.items.len;
                    const snap = snaps.items[pos];
                    try db.revert_to_snapshot(snap.id);
                    ref = snap.state;
                    snaps.items.len = pos;
                }
            },
            5 => { // commit_snapshot (topmost)
                if (snaps.items.len > 0) {
                    const snap = snaps.pop().?;
                    try db.commit_snapshot(snap.id);
                }
            },
            else => { // read storage & transient
                try std.testing.expectEqual(ref.db_storage[a][s], try db.get_storage(addr, s));
                try std.testing.expectEqual(ref.db_transient[a][s], try db.get_transient_storage(addr, s));
            },
        }

        // Verify all slots in db match model AND live host storage matches ref.host_storage.
        for (0..EVMC_NUM_ADDRS) |aa| {
            for (0..EVMC_NUM_SLOTS) |ss| {
                try std.testing.expectEqual(ref.db_storage[aa][ss], try db.get_storage(evmcAddr(aa), ss));
                try std.testing.expectEqual(ref.db_transient[aa][ss], try db.get_transient_storage(evmcAddr(aa), ss));
                const h_val = if (host.storage.get(.{ .addr = evmcAddr(aa), .key = slotKeyBytes(ss) })) |b|
                    std.mem.readInt(u256, &b.bytes, .big)
                else
                    0;
                try std.testing.expectEqual(ref.host_storage[aa][ss], h_val);
            }
        }
    }

    // Finalize: either flushToHost (success path) or rollbackAllHostWrites (failure path).
    if ((input[input.len - 1] & 1) == 0) {
        db.flushToHost();
        for (0..EVMC_NUM_ADDRS) |a| {
            for (0..EVMC_NUM_SLOTS) |s| {
                const expected_stor = if (ref.dirty_storage[a][s]) ref.db_storage[a][s] else ref.host_storage[a][s];
                const actual_stor = if (host.storage.get(.{ .addr = evmcAddr(a), .key = slotKeyBytes(s) })) |b|
                    std.mem.readInt(u256, &b.bytes, .big)
                else
                    0;
                try std.testing.expectEqual(expected_stor, actual_stor);

                const expected_tr = if (ref.dirty_transient[a][s]) ref.db_transient[a][s] else init_host_transient[a][s];
                const actual_tr = if (host.transient.get(.{ .addr = evmcAddr(a), .key = slotKeyBytes(s) })) |b|
                    std.mem.readInt(u256, &b.bytes, .big)
                else
                    0;
                try std.testing.expectEqual(expected_tr, actual_tr);
            }
        }
    } else {
        db.rollbackAllHostWrites();
        // After rollbackAllHostWrites, every live host write must be restored to init_host_storage.
        for (0..EVMC_NUM_ADDRS) |a| {
            for (0..EVMC_NUM_SLOTS) |s| {
                const actual_stor = if (host.storage.get(.{ .addr = evmcAddr(a), .key = slotKeyBytes(s) })) |b|
                    std.mem.readInt(u256, &b.bytes, .big)
                else
                    0;
                try std.testing.expectEqual(init_host_storage[a][s], actual_stor);
            }
        }
    }
}

// ============================================================================
// 3. C API Block Parallel Execution Fuzzer
// ============================================================================

fn makeBlockInfo(seed: u8) BlockInfoFFI {
    return .{
        .number = 21_000_000 + @as(u64, seed),
        .timestamp = 1_750_000_000 + @as(u64, seed) * 12,
        .gas_limit = 30_000_000,
        .coinbase = @as([19]u8, @splat(0)) ++ [_]u8{0xbb},
        .base_fee = 1,
        .chain_id = 1,
        .difficulty = 0,
        .prev_randao = @splat(seed),
    };
}

fn u256Be(v: u256) [32]u8 {
    var out: [32]u8 = undefined;
    std.mem.writeInt(u256, &out, v, .big);
    return out;
}

pub fn fuzzCApiBlockParallel(_: void, input: []const u8) anyerror!void {
    if (input.len < 6) return;
    guillotine_init();

    const block = makeBlockInfo(input[0]);
    const senders = [_][20]u8{
        @as([19]u8, @splat(0)) ++ [_]u8{0x11},
        @as([19]u8, @splat(0)) ++ [_]u8{0x12},
        @as([19]u8, @splat(0)) ++ [_]u8{0x13},
    };
    const contract = @as([19]u8, @splat(0)) ++ [_]u8{0xc0};
    // Contract: SLOAD(0), ADD 1, DUP1, SSTORE(0), MSTORE(0), RETURN(0, 32)
    const contract_code = [_]u8{ 0x5f, 0x54, 0x60, 0x01, 0x01, 0x80, 0x5f, 0x55, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 };

    // 1. Malformed boundary checks must return NULL and leave state untouched.
    {
        const h = guillotine_evm_create(&block) orelse return error.EvmCreateFailed;
        defer guillotine_evm_destroy(h);
        const init_bal = u256Be(10_000_000_000_000);
        try std.testing.expect(guillotine_set_balance(h, &senders[0], &init_bal));

        // NULL txs with tx_count > 0
        try std.testing.expect(guillotine_execute_block_parallel(h, null, 1, 1) == null);
        // threads == 0 or threads > 256
        try std.testing.expect(guillotine_execute_block_parallel(h, null, 0, 0) == null);
        try std.testing.expect(guillotine_execute_block_parallel(h, null, 0, 257) == null);

        // Malformed BlockTxFFI variants: NULL ptr with len > 0 or tx_type > 4
        var bad_tx = std.mem.zeroes(BlockTxFFI);
        bad_tx.params.from = senders[0];
        bad_tx.params.to = contract;
        bad_tx.params.has_to = true;
        bad_tx.params.gas_limit = 100_000;
        bad_tx.params.gas_price = u256Be(2);
        switch (input[1] % 5) {
            0 => bad_tx.params.tx_type = 5 + (input[2] % 250),
            1 => {
                bad_tx.params.input = null;
                bad_tx.params.input_len = 4;
            },
            2 => {
                bad_tx.params.tx_type = 1;
                bad_tx.access_list = null;
                bad_tx.access_list_len = 1;
            },
            3 => {
                bad_tx.params.tx_type = 3;
                bad_tx.blob_hashes = null;
                bad_tx.blob_hashes_len = 1;
            },
            else => {
                bad_tx.params.tx_type = 4;
                bad_tx.authorizations = null;
                bad_tx.authorizations_len = 1;
            },
        }
        try std.testing.expect(guillotine_execute_block_parallel(h, @ptrCast(&bad_tx), 1, 2) == null);

        // Verify balance untouched after rejected block.
        var post_bal: [32]u8 = @splat(0);
        try std.testing.expect(guillotine_get_balance(h, &senders[0], &post_bal));
        try std.testing.expectEqualSlices(u8, &init_bal, &post_bal);
    }

    // 2. Build a valid mixed-type block (tx_type 0..4) and compare threads=1 vs threads in {2, 4}.
    const tx_count: usize = 1 + (input[2] % 4);
    var txs: [4]BlockTxFFI = undefined;
    var nonces: [3]u64 = .{ 0, 0, 0 };

    const al_keys = [_][32]u8{@splat(0)};
    const al_entry = [_]AccessListEntryFFI{.{
        .address = contract,
        .storage_keys = &al_keys,
        .storage_keys_len = 1,
    }};
    const blob_hash = [_][32]u8{[_]u8{0x01} ++ @as([31]u8, @splat(0xaa))};
    const blob_cap = u256Be(100);
    const auth_entry = [_]AuthorizationFFI{.{
        .chain_id = 1,
        .address = contract,
        .nonce = 0,
        .y_parity = 0,
        .r = @as([31]u8, @splat(0)) ++ [_]u8{1},
        .s = @as([31]u8, @splat(0)) ++ [_]u8{1},
    }};
    const calldata = [_]u8{ 0xde, 0xad, 0xbe, 0xef };

    for (0..tx_count) |t| {
        const b = input[(3 + t) % input.len];
        const s_idx = b % senders.len;
        const tx_type: u8 = (b >> 2) % 5;

        var tx = std.mem.zeroes(BlockTxFFI);
        tx.params.tx_type = tx_type;
        tx.params.from = senders[s_idx];
        tx.params.to = contract;
        tx.params.has_to = true;
        tx.params.nonce = nonces[s_idx];
        tx.params.has_nonce = true;
        nonces[s_idx] += 1;
        tx.params.gas_limit = 200_000;
        tx.params.value = u256Be(@as(u256, b & 0x0f));
        tx.params.gas_price = u256Be(2);
        tx.params.max_fee_per_gas = u256Be(10);
        tx.params.has_max_fee = tx_type >= 2;
        tx.params.max_priority_fee_per_gas = u256Be(1);
        tx.params.input = &calldata;
        tx.params.input_len = calldata.len;

        if (tx_type == 1) {
            tx.access_list = &al_entry;
            tx.access_list_len = al_entry.len;
        } else if (tx_type == 3) {
            tx.blob_hashes = &blob_hash;
            tx.blob_hashes_len = blob_hash.len;
            tx.max_fee_per_blob_gas = &blob_cap;
        } else if (tx_type == 4) {
            tx.authorizations = &auth_entry;
            tx.authorizations_len = auth_entry.len;
        }
        txs[t] = tx;
    }

    const thread_counts = [_]u32{ 1, 2, 4 };
    var handles: [3]*EvmHandle = undefined;
    var results: [3]*BlockResultFFI = undefined;
    var created: usize = 0;
    defer {
        for (0..created) |k| {
            guillotine_free_block_result(results[k]);
            guillotine_evm_destroy(handles[k]);
        }
    }

    const init_bal = u256Be(100_000_000_000_000);
    const blob_bf = u256Be(1);
    for (thread_counts, 0..) |tc, idx| {
        const h = guillotine_evm_create(&block) orelse return error.EvmCreateFailed;
        errdefer guillotine_evm_destroy(h);
        try std.testing.expect(guillotine_set_blob_base_fee(h, &blob_bf));
        for (senders) |s| try std.testing.expect(guillotine_set_balance(h, &s, &init_bal));
        try std.testing.expect(guillotine_set_code(h, &contract, &contract_code, contract_code.len));
        const res = guillotine_execute_block_parallel(h, &txs, tx_count, tc) orelse return error.ParallelBlockFailed;
        handles[idx] = h;
        results[idx] = res;
        created += 1;
    }

    // Assert exact parity between threads=1 and threads={2, 4}.
    const r0 = results[0];
    for (1..thread_counts.len) |idx| {
        const ri = results[idx];
        try std.testing.expectEqual(r0.results_len, ri.results_len);
        try std.testing.expectEqual(r0.gas_used, ri.gas_used);
        for (0..r0.results_len) |t| {
            const a = r0.results[t];
            const b = ri.results[t];
            try std.testing.expectEqual(a.success, b.success);
            try std.testing.expectEqual(a.gas_used, b.gas_used);
            try std.testing.expectEqual(a.gas_left, b.gas_left);
            try std.testing.expectEqual(a.output_len, b.output_len);
            if (a.output_len > 0) {
                try std.testing.expectEqualSlices(u8, a.output[0..a.output_len], b.output[0..b.output_len]);
            }
            try std.testing.expectEqual(a.logs_len, b.logs_len);
            try std.testing.expectEqual(a.has_created_address, b.has_created_address);
            try std.testing.expectEqualSlices(u8, &a.created_address, &b.created_address);
        }
        // Post-state parity on senders, contract, coinbase, and slot 0.
        for (senders) |s| {
            var b0: [32]u8 = @splat(0);
            var bi: [32]u8 = @splat(0);
            try std.testing.expect(guillotine_get_balance(handles[0], &s, &b0));
            try std.testing.expect(guillotine_get_balance(handles[idx], &s, &bi));
            try std.testing.expectEqualSlices(u8, &b0, &bi);
            var n0: u64 = 0;
            var ni: u64 = 0;
            try std.testing.expect(guillotine_get_nonce(handles[0], &s, &n0));
            try std.testing.expect(guillotine_get_nonce(handles[idx], &s, &ni));
            try std.testing.expectEqual(n0, ni);
        }
        const slot0: [32]u8 = @splat(0);
        var s0: [32]u8 = @splat(0);
        var si: [32]u8 = @splat(0);
        try std.testing.expect(guillotine_get_storage(handles[0], &contract, &slot0, &s0));
        try std.testing.expect(guillotine_get_storage(handles[idx], &contract, &slot0, &si));
        try std.testing.expectEqualSlices(u8, &s0, &si);
    }

    // 3. Atomic rollback when a later tx fails admission (nonce mismatch): state must remain unchanged.
    {
        const h = guillotine_evm_create(&block) orelse return error.EvmCreateFailed;
        defer guillotine_evm_destroy(h);
        try std.testing.expect(guillotine_set_blob_base_fee(h, &blob_bf));
        for (senders) |s| try std.testing.expect(guillotine_set_balance(h, &s, &init_bal));
        try std.testing.expect(guillotine_set_code(h, &contract, &contract_code, contract_code.len));

        var bad_block = [_]BlockTxFFI{ txs[0], txs[0] };
        bad_block[1].params.from = senders[1];
        bad_block[1].params.nonce = 999; // invalid nonce -> fails admission
        try std.testing.expect(guillotine_execute_block_parallel(h, &bad_block, 2, 2) == null);

        var post_s0: [32]u8 = @splat(0);
        const slot0: [32]u8 = @splat(0);
        try std.testing.expect(guillotine_get_storage(h, &contract, &slot0, &post_s0));
        try std.testing.expectEqualSlices(u8, &@as([32]u8, @splat(0)), &post_s0);
    }
}

// ============================================================================
// 4. CallbackHostDb Stateful Model Checker + C ABI Host Fuzzer
// ============================================================================

const CB_NUM_ADDRS = 4;
const CB_NUM_SLOTS = 4;

const FuzzCallbackHost = struct {
    accounts: [CB_NUM_ADDRS]AccountEntry = @splat(.{}),
    storage: [CB_NUM_ADDRS][CB_NUM_SLOTS]u256 = @splat(@splat(0)),
    fail_accounts: bool = false,
    fail_storage: bool = false,
    adversarial_code_mode: u8 = 0, // 0=normal, 1=return shorter copy, 2=return inflated copy len

    const AccountEntry = struct {
        exists: bool = false,
        balance: u256 = 0,
        nonce: u64 = 0,
        code: []const u8 = &.{},
    };

    fn idxFor(addr: [20]u8) ?usize {
        if (addr[19] >= 1 and addr[19] <= CB_NUM_ADDRS) {
            for (addr[0..19]) |b| if (b != 0) return null;
            return addr[19] - 1;
        }
        return null;
    }

    fn fromCtx(ctx: ?*anyopaque) *FuzzCallbackHost {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn getAccount(ctx: ?*anyopaque, address: *const [20]u8, out: *GuillotineHostAccount) callconv(.c) bool {
        const self = fromCtx(ctx);
        if (self.fail_accounts) return false;
        const idx = idxFor(address.*) orelse {
            out.* = .{ .balance = @splat(0), .nonce = 0, .exists = false };
            return true;
        };
        const e = self.accounts[idx];
        out.* = .{
            .balance = u256Be(e.balance),
            .nonce = e.nonce,
            .exists = e.exists,
        };
        return true;
    }

    fn getStorage(ctx: ?*anyopaque, address: *const [20]u8, key: *const [32]u8, val_out: *[32]u8) callconv(.c) bool {
        const self = fromCtx(ctx);
        if (self.fail_storage) return false;
        const idx = idxFor(address.*) orelse {
            val_out.* = @splat(0);
            return true;
        };
        const slot = std.mem.readInt(u256, key, .big);
        if (slot < CB_NUM_SLOTS) {
            val_out.* = u256Be(self.storage[idx][@intCast(slot)]);
        } else {
            val_out.* = @splat(0);
        }
        return true;
    }

    fn getCode(ctx: ?*anyopaque, address: *const [20]u8, buf: ?[*]u8, buf_len: usize) callconv(.c) usize {
        const self = fromCtx(ctx);
        const idx = idxFor(address.*) orelse return 0;
        const code = self.accounts[idx].code;
        if (buf == null or buf_len == 0) return code.len;
        const n = @min(code.len, buf_len);
        @memcpy(buf.?[0..n], code[0..n]);
        return switch (self.adversarial_code_mode) {
            1 => if (n > 1) n - 1 else n, // shorter than queried
            2 => n + 64, // larger than the requested copy, also a host failure
            else => n,
        };
    }

    const vtable = GuillotineHostVTable{
        .get_account = getAccount,
        .get_storage = getStorage,
        .get_code = getCode,
    };
};

pub fn fuzzCallbackHostDbModel(_: void, input: []const u8) anyerror!void {
    if (input.len < 6) return;
    const allocator = fuzz_alloc.get();

    // Base code snippets for accounts
    const sample_code = [_]u8{ 0x60, 0x2a, 0x5f, 0x55, 0x60, 0x2a, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 };

    const copy_mode = input[0] % 3;
    var host = FuzzCallbackHost{};
    for (0..CB_NUM_ADDRS) |a| {
        if (((input[1] >> @truncate(a)) & 1) != 0) {
            host.accounts[a] = .{
                .exists = true,
                .balance = @as(u256, a + 1) * 1_000_000,
                .nonce = a + 1,
                .code = if (a == 0) &sample_code else &.{},
            };
        }
        for (0..CB_NUM_SLOTS) |s| {
            if (((input[2] >> @truncate((a + s) & 7)) & 1) != 0) {
                host.storage[a][s] = @as(u256, a + 1) * 16 + s + 1;
            }
        }
    }

    // Part A: Stateful model checker on CallbackHostDb.
    var db = evm.CallbackHostDb.init(allocator, FuzzCallbackHost.vtable, @ptrCast(&host));
    defer db.deinit();

    const RefAcc = struct { exists: bool, balance: u256, nonce: u64 };
    const RefState = struct {
        accounts: [CB_NUM_ADDRS]RefAcc,
        storage: [CB_NUM_ADDRS][CB_NUM_SLOTS]u256,
    };

    var ref: RefState = undefined;
    for (0..CB_NUM_ADDRS) |a| {
        ref.accounts[a] = .{
            .exists = host.accounts[a].exists,
            .balance = host.accounts[a].balance,
            .nonce = host.accounts[a].nonce,
        };
        ref.storage[a] = host.storage[a];
    }

    const Snap = struct { id: u64, state: RefState };
    var snaps = std.ArrayList(Snap).empty;
    defer snaps.deinit(allocator);

    var i: usize = 3;
    while (i + 3 <= input.len) : (i += 3) {
        const op = input[i];
        const a: usize = input[i + 1] % CB_NUM_ADDRS;
        const s: usize = (input[i + 1] >> 4) % CB_NUM_SLOTS;
        const val_b = input[i + 2];
        const addr = evmcAddr(a);

        switch (op % 9) {
            0 => { // get_account
                const got = try db.get_account(addr);
                if (!ref.accounts[a].exists) {
                    try std.testing.expect(got == null);
                } else {
                    try std.testing.expect(got != null);
                    try std.testing.expectEqual(ref.accounts[a].balance, got.?.balance);
                    try std.testing.expectEqual(ref.accounts[a].nonce, got.?.nonce);
                }
            },
            1 => { // set_account
                const acc = evm.Account{
                    .balance = @as(u256, val_b) * 100,
                    .nonce = val_b,
                    .code_hash = @splat(0),
                    .storage_root = @splat(0),
                };
                try db.set_account(addr, acc);
                ref.accounts[a] = .{ .exists = true, .balance = acc.balance, .nonce = acc.nonce };
            },
            2 => { // delete_account
                try db.delete_account(addr);
                ref.accounts[a] = .{ .exists = false, .balance = 0, .nonce = 0 };
                // Deletion shadows even slots the host hasn't supplied yet.
                try std.testing.expect((try db.get_account(addr)) == null);
                ref.storage[a] = @splat(0);
            },
            3 => { // get_storage
                try std.testing.expectEqual(ref.storage[a][s], try db.get_storage(addr, s));
            },
            4 => { // set_storage
                const v: u256 = if (val_b < 16) 0 else @as(u256, val_b);
                try db.set_storage(addr, s, v);
                ref.storage[a][s] = v;
            },
            5 => { // create_snapshot
                if (snaps.items.len < 5) {
                    const id = try db.create_snapshot();
                    try snaps.append(allocator, .{ .id = id, .state = ref });
                }
            },
            6 => { // revert_to_snapshot
                if (snaps.items.len > 0) {
                    const pos = val_b % snaps.items.len;
                    const snap = snaps.items[pos];
                    try db.revert_to_snapshot(snap.id);
                    ref = snap.state;
                    snaps.items.len = pos;
                }
            },
            7 => { // commit_snapshot
                if (snaps.items.len > 0) {
                    const snap = snaps.pop().?;
                    try db.commit_snapshot(snap.id);
                }
            },
            else => { // ephemeral view isolation
                try db.begin_ephemeral_view();
                try db.set_balance(addr, 0xdeadbeef);
                try db.set_storage(addr, s, 0xcafebabe);
                try std.testing.expectEqual(@as(u256, 0xdeadbeef), try db.get_balance(addr));
                try std.testing.expectEqual(@as(u256, 0xcafebabe), try db.get_storage(addr, s));
                db.discard_ephemeral_view();
            },
        }
    }

    // Verify final state of CallbackHostDb matches ref.
    for (0..CB_NUM_ADDRS) |a| {
        const addr = evmcAddr(a);
        const got = try db.get_account(addr);
        if (!ref.accounts[a].exists) {
            try std.testing.expect(got == null);
        } else {
            try std.testing.expect(got != null);
            try std.testing.expectEqual(ref.accounts[a].balance, got.?.balance);
            try std.testing.expectEqual(ref.accounts[a].nonce, got.?.nonce);
        }
        for (0..CB_NUM_SLOTS) |s| {
            try std.testing.expectEqual(ref.storage[a][s], try db.get_storage(addr, s));
        }
    }

    // Part B: Injected host failures (`false`) must return error.DatabaseCorrupted and record `failure`.
    {
        var fail_host = FuzzCallbackHost{ .fail_accounts = true, .fail_storage = true };
        var fail_db = evm.CallbackHostDb.init(allocator, FuzzCallbackHost.vtable, @ptrCast(&fail_host));
        defer fail_db.deinit();
        try std.testing.expectError(error.DatabaseCorrupted, fail_db.get_account(evmcAddr(0)));
        try std.testing.expectEqual(@as(?evm.Database.Error, error.DatabaseCorrupted), fail_db.failure);
        try std.testing.expectError(error.DatabaseCorrupted, fail_db.get_storage(evmcAddr(0), 0));
    }

    // A length mismatch fails the whole load. A retry on the same database
    // must fetch and install all bytes, even after a balance-only read.
    if (copy_mode != 0) {
        var bad_copy = FuzzCallbackHost{ .adversarial_code_mode = copy_mode };
        bad_copy.accounts[0] = .{ .exists = true, .balance = 123, .code = &sample_code };
        var retry_db = evm.CallbackHostDb.init(allocator, FuzzCallbackHost.vtable, &bad_copy);
        defer retry_db.deinit();
        const addr = evmcAddr(0);
        if (input[1] & 1 != 0) try std.testing.expectEqual(@as(u256, 123), try retry_db.get_balance(addr));
        try std.testing.expectError(error.DatabaseCorrupted, retry_db.get_account(addr));
        try std.testing.expectEqual(@as(?evm.Database.Error, error.DatabaseCorrupted), retry_db.failure);
        bad_copy.adversarial_code_mode = 0;
        retry_db.failure = null;
        const account = (try retry_db.get_account(addr)) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualSlices(u8, &sample_code, try retry_db.get_code(account.code_hash));
    }

    // Part C: C ABI `guillotine_evm_create_with_host` + `guillotine_simulate` isolation + host failure.
    {
        guillotine_init();
        const block = makeBlockInfo(input[0]);
        var c_host = FuzzCallbackHost{ .adversarial_code_mode = copy_mode };
        c_host.accounts[0] = .{ .exists = true, .balance = 10_000_000, .nonce = 1, .code = &sample_code };
        c_host.accounts[1] = .{ .exists = true, .balance = 10_000_000, .nonce = 1, .code = &.{} };

        const h = guillotine_evm_create_with_host(&block, &FuzzCallbackHost.vtable, @ptrCast(&c_host)) orelse return error.EvmCreateFailed;
        defer guillotine_evm_destroy(h);

        var dummy: [1]u8 = .{0};
        const params = CallParamsFFI{
            .caller = evmcAddr(1),
            .to = evmcAddr(0),
            .value = @splat(0),
            .input = &dummy,
            .input_len = 0,
            .gas = 200_000,
            .call_type = 0,
            .salt = @splat(0),
        };
        const sim_res = guillotine_simulate(h, &params);
        defer guillotine_free_result(sim_res);

        // Storage slot 0 must still be 0 after simulate.
        const slot0: [32]u8 = @splat(0);
        var slot_out: [32]u8 = @splat(0);
        try std.testing.expect(guillotine_get_storage(h, &evmcAddr(0), &slot0, &slot_out));
        try std.testing.expectEqualSlices(u8, &@as([32]u8, @splat(0)), &slot_out);

        const call_res = guillotine_call(h, &params);
        defer guillotine_free_result(call_res);
        if (sim_res != null and call_res != null) {
            try std.testing.expectEqual(sim_res.?.success, call_res.?.success);
            try std.testing.expectEqual(sim_res.?.gas_left, call_res.?.gas_left);
        }
    }
}

// ============================================================================
// 5. C API Extended Tiers, Execute/Simulate Tx, and Dump State Fuzzer
// ============================================================================

pub fn fuzzCApiExtendedTiersAndDump(_: void, input: []const u8) anyerror!void {
    if (input.len < 6) return;
    guillotine_init();

    const block = makeBlockInfo(input[0]);
    const caller = @as([19]u8, @splat(0)) ++ [_]u8{0x21};
    const target = @as([19]u8, @splat(0)) ++ [_]u8{0x22};

    // Build a deterministic tier pair: baseline (fusion=false, tier0=false, jit=false) vs fuzzed tier.
    var base_opts: ExecutionOptionsFFI = undefined;
    guillotine_execution_options_default(&base_opts);
    base_opts.enable_fusion = false;
    base_opts.enable_cold_tier0 = false;
    base_opts.enable_jit = false;

    var fuzzed_opts = base_opts;
    fuzzed_opts.enable_fusion = (input[1] & 1) != 0;
    fuzzed_opts.enable_cold_tier0 = (input[1] & 2) != 0;
    fuzzed_opts.enable_jit = (input[1] & 4) != 0;
    fuzzed_opts.jit_hot_threshold = 1;

    const h_base = guillotine_evm_create_with_options(&block, &base_opts) orelse return error.EvmCreateFailed;
    defer guillotine_evm_destroy(h_base);
    const h_tier = guillotine_evm_create_with_options(&block, &fuzzed_opts) orelse return error.EvmCreateFailed;
    defer guillotine_evm_destroy(h_tier);

    // Query effective options on both handles.
    var eff_base: ExecutionOptionsFFI = undefined;
    var eff_tier: ExecutionOptionsFFI = undefined;
    try std.testing.expect(guillotine_get_execution_options(h_base, &eff_base));
    try std.testing.expect(guillotine_get_execution_options(h_tier, &eff_tier));
    try std.testing.expectEqual(false, eff_base.enable_fusion);
    try std.testing.expectEqual(fuzzed_opts.enable_fusion, eff_tier.enable_fusion);

    // Code: exercise SLOAD, SSTORE, BLOBHASH, MSTORE, LOG1, RETURN.
    const code = input[5..@min(input.len, 5 + 160)];
    var sentinel = [_]u8{0};
    const code_ptr: [*]const u8 = if (code.len > 0) code.ptr else &sentinel;

    const init_bal = u256Be(100_000_000_000_000);
    const slot0: [32]u8 = @splat(0);
    const init_slot_val = u256Be(@as(u256, input[2]));
    const al_keys = [_][32]u8{slot0};
    const al = [_]AccessListEntryFFI{.{
        .address = target,
        .storage_keys = &al_keys,
        .storage_keys_len = 1,
    }};
    const blob_hashes = [_][32]u8{[_]u8{0x01} ++ @as([31]u8, @splat(input[3]))};
    const blob_bf = u256Be(1);
    const blob_cap = u256Be(10);

    for ([_]*EvmHandle{ h_base, h_tier }) |h| {
        try std.testing.expect(guillotine_set_balance(h, &caller, &init_bal));
        try std.testing.expect(guillotine_set_nonce(h, &caller, 0));
        try std.testing.expect(guillotine_set_code(h, &target, code_ptr, code.len));
        try std.testing.expect(guillotine_set_storage(h, &target, &slot0, &init_slot_val));
        try std.testing.expect(guillotine_set_blob_base_fee(h, &blob_bf));
        try std.testing.expect(guillotine_set_max_fee_per_blob_gas(h, &blob_cap));
        try std.testing.expect(guillotine_set_access_list(h, &al, al.len));
        if ((input[4] & 1) != 0) {
            try std.testing.expect(guillotine_set_blob_hashes(h, &blob_hashes, blob_hashes.len));
        } else {
            try std.testing.expect(guillotine_set_blob_hashes(h, null, 0));
        }
    }

    const tx_type: u8 = if ((input[4] & 1) != 0) 3 else (input[4] >> 1) % 3;
    const tx = TxParamsFFI{
        .tx_type = tx_type,
        .from = caller,
        .to = target,
        .has_to = true,
        .nonce = 0,
        .has_nonce = true,
        .gas_limit = 300_000,
        .value = u256Be(@as(u256, input[4] & 0x0f)),
        .gas_price = u256Be(2),
        .max_fee_per_gas = u256Be(5),
        .has_max_fee = tx_type >= 2,
        .max_priority_fee_per_gas = u256Be(1),
        .input = code_ptr,
        .input_len = @min(code.len, 32),
        .disable_balance_check = false,
    };

    // 1. simulate_tx must not mutate state on either handle.
    const sim_base = guillotine_simulate_tx(h_base, &tx);
    defer guillotine_free_result(sim_base);
    const sim_tier = guillotine_simulate_tx(h_tier, &tx);
    defer guillotine_free_result(sim_tier);

    var post_sim_bal: [32]u8 = @splat(0);
    var post_sim_slot: [32]u8 = @splat(0);
    var post_sim_nonce: u64 = 99;
    try std.testing.expect(guillotine_get_balance(h_tier, &caller, &post_sim_bal));
    try std.testing.expect(guillotine_get_storage(h_tier, &target, &slot0, &post_sim_slot));
    try std.testing.expect(guillotine_get_nonce(h_tier, &caller, &post_sim_nonce));
    try std.testing.expectEqualSlices(u8, &init_bal, &post_sim_bal);
    try std.testing.expectEqualSlices(u8, &init_slot_val, &post_sim_slot);
    try std.testing.expectEqual(@as(u64, 0), post_sim_nonce);

    // 2. execute_tx must match simulate_tx and match across tiers.
    const exec_base = guillotine_execute_tx(h_base, &tx);
    defer guillotine_free_result(exec_base);
    const exec_tier = guillotine_execute_tx(h_tier, &tx);
    defer guillotine_free_result(exec_tier);

    try std.testing.expectEqual(exec_base != null, exec_tier != null);
    if (exec_base != null and exec_tier != null) {
        const rb = exec_base.?;
        const rt = exec_tier.?;
        try std.testing.expectEqual(rb.success, rt.success);
        try std.testing.expectEqual(rb.gas_left, rt.gas_left);
        try std.testing.expectEqual(rb.output_len, rt.output_len);
        if (rb.output_len > 0) {
            try std.testing.expectEqualSlices(u8, rb.output[0..rb.output_len], rt.output[0..rt.output_len]);
        }
        try std.testing.expectEqual(rb.logs_len, rt.logs_len);

        if (sim_tier) |st| {
            try std.testing.expectEqual(st.success, rt.success);
            try std.testing.expectEqual(st.gas_left, rt.gas_left);
            try std.testing.expectEqual(st.output_len, rt.output_len);
        }
    }

    // 3. dump_state must succeed and agree on account count across tiers.
    const dump_base = guillotine_dump_state(h_base) orelse return error.DumpStateFailed;
    defer guillotine_free_state_dump(dump_base);
    const dump_tier = guillotine_dump_state(h_tier) orelse return error.DumpStateFailed;
    defer guillotine_free_state_dump(dump_tier);
    try std.testing.expectEqual(dump_base.accounts_count, dump_tier.accounts_count);
}

// ============================================================================
// 6. EVMC Code Digest Cache & Trusted-Hash Differential Fuzzer
// ============================================================================

pub fn fuzzEvmcCodeDigestAndTrustedHash(_: void, input: []const u8) anyerror!void {
    if (input.len < 8) return;
    const allocator = fuzz_alloc.get();

    // Shared VM (exercises exact-byte digest cache + pooled FrameScratch across mutations)
    // vs trusted-hash VM vs fresh single-shot oracle VM per step.
    const vm_cached = evmc.evmc_create_guillotine() orelse return error.OutOfMemory;
    defer vm_cached.destroy(vm_cached);
    const vm_hashed = evmc.evmc_create_guillotine() orelse return error.OutOfMemory;
    defer vm_hashed.destroy(vm_hashed);

    const set_h = vm_hashed.set_option orelse return error.MissingSetOption;
    try std.testing.expectEqual(evmc.EvmcSetOptionResult.success, set_h(vm_hashed, "verify_code_hash", "1"));
    if ((input[1] & 0x08) != 0) _ = set_h(vm_hashed, "jit", "1");

    // Mutable single buffer reused at the exact same address & pointer across 4 steps.
    var buf: [320]u8 = @splat(0);
    const base_len: usize = @min(buf.len, 1 + @as(usize, input[0]) + (if ((input[1] & 1) != 0) @as(usize, 64) else 0));
    for (0..base_len) |idx| {
        buf[idx] = input[4 + (idx % (input.len - 4))];
    }

    const rev: evmc.EvmcRevision = switch (input[2] % 5) {
        0 => .london,
        1 => .shanghai,
        2 => .cancun,
        3 => .prague,
        else => .osaka,
    };
    const kind: evmc.EvmcCallKind = switch (input[3] % 5) {
        0 => .call,
        1 => .delegatecall,
        2 => .callcode,
        3 => .create,
        else => .create2,
    };
    const use_host = (input[1] & 2) != 0;

    var host_cached = FuzzEvmcHost.init(allocator);
    defer host_cached.deinit();
    var host_hashed = FuzzEvmcHost.init(allocator);
    defer host_hashed.deinit();
    var host_oracle = FuzzEvmcHost.init(allocator);
    defer host_oracle.deinit();

    const recipient = evmc.EvmcAddress{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0xc0} };
    const sender = evmc.EvmcAddress{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0xa0} };
    const code_addr = evmc.EvmcAddress{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0xc1} };
    const msg = evmc.EvmcMessage{
        .kind = kind,
        .flags = if ((input[1] & 4) != 0) evmc.EVMC_STATIC else 0,
        .depth = @intCast(input[1] & 3),
        .gas = 200_000,
        .recipient = recipient,
        .sender = sender,
        .input_data = input.ptr,
        .input_size = @min(input.len, 32),
        .value = .{ .bytes = @splat(0) },
        .create2_salt = .{ .bytes = @splat(0) },
        .code_address = code_addr,
        .code = null,
        .code_size = 0,
    };

    // Execute 4 steps on the same pointer & recipient, mutating bytes in-place on steps 2 & 3.
    for (0..4) |step| {
        if (step == 2) buf[0] ^= 0x13;
        if (step == 3 and base_len > 140) buf[139] ^= 0x7f;

        var digest: evmc.EvmcBytes32 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(buf[0..base_len], &digest.bytes, .{});

        const h_iface: ?*const evmc.EvmcHostInterface = if (use_host) &FuzzEvmcHost.vtable else null;
        const r_cached = vm_cached.execute(
            vm_cached,
            h_iface,
            if (use_host) @ptrCast(&host_cached) else null,
            rev,
            &msg,
            &buf,
            base_len,
        );
        defer if (r_cached.release) |rel| rel(&r_cached);

        const r_hashed = evmc.guillotine_evmc_execute_with_code_hash(
            vm_hashed,
            h_iface,
            if (use_host) @ptrCast(&host_hashed) else null,
            rev,
            &msg,
            &buf,
            base_len,
            &digest,
        );
        defer if (r_hashed.release) |rel| rel(&r_hashed);

        const vm_oracle = evmc.evmc_create_guillotine() orelse return error.OutOfMemory;
        defer vm_oracle.destroy(vm_oracle);
        const r_oracle = vm_oracle.execute(
            vm_oracle,
            h_iface,
            if (use_host) @ptrCast(&host_oracle) else null,
            rev,
            &msg,
            &buf,
            base_len,
        );
        defer if (r_oracle.release) |rel| rel(&r_oracle);

        for ([_]evmc.EvmcResult{ r_cached, r_hashed }) |cand| {
            try std.testing.expectEqual(r_oracle.status_code, cand.status_code);
            try std.testing.expectEqual(r_oracle.gas_left, cand.gas_left);
            try std.testing.expectEqual(r_oracle.gas_refund, cand.gas_refund);
            try std.testing.expectEqual(r_oracle.output_size, cand.output_size);
            if (r_oracle.output_size > 0) {
                try std.testing.expectEqualSlices(
                    u8,
                    r_oracle.output_data.?[0..r_oracle.output_size],
                    cand.output_data.?[0..cand.output_size],
                );
            }
            try std.testing.expectEqualSlices(u8, &r_oracle.create_address.bytes, &cand.create_address.bytes);
        }
        try std.testing.expectEqual(host_oracle.log_count, host_cached.log_count);
        try std.testing.expectEqual(host_oracle.log_count, host_hashed.log_count);
        try std.testing.expectEqual(host_oracle.selfdestruct_count, host_cached.selfdestruct_count);
        try std.testing.expectEqual(host_oracle.selfdestruct_count, host_hashed.selfdestruct_count);
    }
}

const DynTxHost = struct {
    block_number: i64,
    timestamp: i64,
    origin_byte: u8,
    base_fee_byte: u8,
    tx_ctx_calls: usize = 0,

    fn getTxContext(ctx: ?*evmc.EvmcHostContext) callconv(.c) evmc.EvmcTxContext {
        const self: *DynTxHost = @ptrCast(@alignCast(ctx.?));
        self.tx_ctx_calls += 1;
        var base_fee: evmc.EvmcBytes32 = .{ .bytes = @splat(0) };
        base_fee.bytes[31] = self.base_fee_byte;
        var chain_id: evmc.EvmcBytes32 = .{ .bytes = @splat(0) };
        chain_id.bytes[31] = 1;
        return .{
            .tx_gas_price = base_fee,
            .tx_origin = .{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{self.origin_byte} },
            .block_coinbase = .{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{self.origin_byte ^ 0x55} },
            .block_number = self.block_number,
            .block_timestamp = self.timestamp,
            .block_gas_limit = 30_000_000,
            .block_prev_randao = .{ .bytes = @splat(self.base_fee_byte) },
            .chain_id = chain_id,
            .block_base_fee = base_fee,
            .blob_base_fee = base_fee,
            .blob_hashes = null,
            .blob_hashes_count = 0,
            .initcodes = null,
            .initcodes_count = 0,
        };
    }

    const vtable = evmc.EvmcHostInterface{
        .account_exists = FuzzEvmcHost.accountExists,
        .get_storage = FuzzEvmcHost.getStorage,
        .set_storage = FuzzEvmcHost.setStorage,
        .get_balance = FuzzEvmcHost.getBalance,
        .get_code_size = FuzzEvmcHost.getCodeSize,
        .get_code_hash = FuzzEvmcHost.getCodeHash,
        .copy_code = FuzzEvmcHost.copyCode,
        .selfdestruct = FuzzEvmcHost.selfdestruct,
        .call = FuzzEvmcHost.call,
        .get_tx_context = getTxContext,
        .get_block_hash = FuzzEvmcHost.getBlockHash,
        .emit_log = FuzzEvmcHost.emitLog,
        .access_account = FuzzEvmcHost.accessAccount,
        .access_storage = FuzzEvmcHost.accessStorage,
        .get_transient_storage = FuzzEvmcHost.getTransient,
        .set_transient_storage = FuzzEvmcHost.setTransient,
    };
};

pub fn fuzzEvmcHotPathParity(_: void, input: []const u8) anyerror!void {
    if (input.len < 4) return;
    // 1. Oracle check 4x64 big-endian bytes32ToU256 / u256ToBytes32 on arbitrary input bytes.
    var raw: evmc.EvmcBytes32 = .{ .bytes = @splat(0) };
    const copy_n = @min(input.len, 32);
    @memcpy(raw.bytes[0..copy_n], input[0..copy_n]);
    const ref_word = std.mem.readInt(u256, &raw.bytes, .big);
    try std.testing.expectEqual(ref_word, evmc.bytes32ToU256(raw));
    try std.testing.expectEqualSlices(u8, &raw.bytes, &evmc.u256ToBytes32(ref_word).bytes);

    // 2. Multi-call VM reuse: alternating pure, env-reading, and varied return-size outputs (0..128B).
    const vm_reuse = evmc.evmc_create_guillotine() orelse return error.OutOfMemory;
    defer vm_reuse.destroy(vm_reuse);
    const vm_jit = evmc.evmc_create_guillotine() orelse return error.OutOfMemory;
    defer vm_jit.destroy(vm_jit);
    if (vm_jit.set_option) |set_opt| _ = set_opt(vm_jit, "jit", "1");

    const pure_ret = [_]u8{ 0x60, 0x00, 0x35, 0x5f, 0x52, 0x60, 0x00, 0x35, 0x60, 0x20, 0x52, 0x60, 0x00, 0x35, 0x60, 0x40, 0x52, 0x60, 0x00, 0x35, 0x60, 0x60, 0x52, 0x60, 0x20, 0x35, 0x5f, 0xf3 };
    const env_ret = [_]u8{ 0x43, 0x32, 0x01, 0x48, 0x01, 0x42, 0x01, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 };
    const sizes = [_]u8{ 0, 1, 32, 64, 65, 96, 128 };
    const steps = @min(input.len / 4, 8);
    for (0..steps) |step| {
        const b0 = input[step * 4];
        const b1 = input[step * 4 + 1];
        const b2 = input[step * 4 + 2];
        const b3 = input[step * 4 + 3];
        const use_host = (b0 & 1) != 0;
        const read_env = (b0 & 2) != 0;
        var host_a = DynTxHost{
            .block_number = 1000 + @as(i64, b1),
            .timestamp = 1_700_000_000 + @as(i64, b2),
            .origin_byte = b3,
            .base_fee_byte = b1 ^ b2,
        };
        var host_b = host_a;
        var host_o = host_a;
        var cd: [64]u8 = @splat(0);
        cd[31] = b1;
        cd[63] = sizes[b2 % sizes.len];
        const code: []const u8 = if (read_env) &env_ret else &pure_ret;
        const msg = evmc.EvmcMessage{
            .kind = .call,
            .flags = 0,
            .depth = 0,
            .gas = 100_000,
            .recipient = .{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0xc0} },
            .sender = .{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0xa0} },
            .input_data = &cd,
            .input_size = cd.len,
            .value = .{ .bytes = @splat(0) },
            .create2_salt = .{ .bytes = @splat(0) },
            .code_address = .{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0xc0} },
            .code = null,
            .code_size = 0,
        };
        const h_iface: ?*const evmc.EvmcHostInterface = if (use_host) &DynTxHost.vtable else null;
        const ra = vm_reuse.execute(vm_reuse, h_iface, if (use_host) @ptrCast(&host_a) else null, .osaka, &msg, code.ptr, code.len);
        defer if (ra.release) |rel| rel(&ra);
        const rb = vm_jit.execute(vm_jit, h_iface, if (use_host) @ptrCast(&host_b) else null, .osaka, &msg, code.ptr, code.len);
        defer if (rb.release) |rel| rel(&rb);
        const vm_o = evmc.evmc_create_guillotine() orelse return error.OutOfMemory;
        defer vm_o.destroy(vm_o);
        const ro = vm_o.execute(vm_o, h_iface, if (use_host) @ptrCast(&host_o) else null, .osaka, &msg, code.ptr, code.len);
        defer if (ro.release) |rel| rel(&ro);

        try std.testing.expectEqual(ro.status_code, ra.status_code);
        try std.testing.expectEqual(ro.gas_left, ra.gas_left);
        try std.testing.expectEqual(ro.output_size, ra.output_size);
        try std.testing.expectEqual(ro.status_code, rb.status_code);
        try std.testing.expectEqual(ro.gas_left, rb.gas_left);
        try std.testing.expectEqual(ro.output_size, rb.output_size);
        if (ro.output_size > 0) {
            try std.testing.expectEqualSlices(u8, ro.output_data.?[0..ro.output_size], ra.output_data.?[0..ra.output_size]);
            try std.testing.expectEqualSlices(u8, ro.output_data.?[0..ro.output_size], rb.output_data.?[0..rb.output_size]);
        }
        if (use_host and !read_env) {
            try std.testing.expectEqual(@as(usize, 0), host_a.tx_ctx_calls);
            try std.testing.expectEqual(@as(usize, 0), host_b.tx_ctx_calls);
        }
    }
}

// ============================================================================
// Seed Corpora & std.testing.fuzz Registration
// ============================================================================

const evmc_corpus: []const []const u8 = &.{
    &.{ 14, 0, 0x40, 0, 0, 10, 0x5f, 0x54, 0x60, 0x01, 0x01, 0x5f, 0x55, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 },
    &.{ 11, 0, 0x41, 0, 0, 5, 0x60, 0x01, 0x5f, 0x55 }, // STATIC SSTORE
    &.{ 14, 3, 0x40, 0, 0, 0, 0x60, 0x01, 0x5f, 0x53, 0x60, 0x01, 0x5f, 0xf3 }, // CREATE
    &.{ 14, 4, 0x41, 0, 7, 0, 0x60, 0x01, 0x5f, 0xf3 }, // STATIC CREATE2
    &.{ 16, 0, 0x00, 0, 0, 0, 0x00 }, // out-of-range revision + negative gas
    &.{ 7, 1, 0x42, 4, 0, 3, 0x60, 0x00, 0x54, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3 }, // Istanbul DELEGATECALL
};

const host_db_corpus: []const []const u8 = &.{
    &.{ 0x05, 0x03, 0, 0x00, 42, 3, 0, 0, 0, 0x00, 99, 1, 0x11, 77, 2, 0x22, 55, 4, 0, 0, 0 },
    &.{ 0xff, 0xaa, 3, 0, 0, 0, 0x01, 11, 5, 0, 0, 1, 0x01, 22, 2, 0x10, 33, 1 },
    // Regression: set_storage followed by snapshot + evmc_set_storage + revert must restore host_prev
    &.{ 0x56, 0xe6, 0x0e, 0x99, 0x65, 0x96, 0xe8, 0xb9, 0x46, 0x80, 0x83, 0x32, 0x89, 0x43, 0x83, 0x8c, 0x64, 0xb6, 0xc9, 0x7f, 0x6f, 0x41, 0xa1 },
    // Regression: committing a child snapshot must not discard host_storage_undo before top-level rollbackAllHostWrites
    &.{ 0x01, 0x50, 0x72, 0x1f, 0xd8, 0x9f, 0xad, 0xa4, 0x62, 0xa8, 0x76, 0xa2, 0x36, 0x9a, 0xba, 0xf5, 0x2b, 0x53, 0xe7, 0xb8, 0x52, 0x50, 0x72, 0x1f, 0xd8, 0x9f, 0xad, 0xef, 0xf7, 0xa2, 0x4a, 0x81, 0x53, 0xe7 },
};

const block_corpus: []const []const u8 = &.{
    &.{ 1, 0, 3, 0x00, 0x05, 0x0a, 0x0f, 0x14 },
    &.{ 2, 1, 2, 0x04, 0x08, 0x0c, 0x10 },
    &.{ 3, 4, 1, 0x0c, 0x00, 0x04 },
};

const callback_corpus: []const []const u8 = &.{
    &.{ 0x46, 0xab, 0, 0, 0, 0 }, // short copy, minimized from seed 1797200837559466433
    &.{ 2, 0, 1, 2, 0, 0, 3, 0, 0 }, // oversized copy and deletion of an unseen slot
    &.{ 0, 0x0f, 0x05, 0, 0x00, 0, 1, 0x01, 42, 5, 0, 0, 4, 0x10, 77, 8, 0x00, 0, 6, 0, 0 },
    &.{ 2, 0x05, 0xaa, 3, 0x00, 0, 2, 0x00, 0, 5, 0, 0, 1, 0x00, 99, 7, 0, 0 },
};

const tiers_corpus: []const []const u8 = &.{
    &.{ 1, 0b111, 7, 0xaa, 0x00, 0x5f, 0x54, 0x60, 0x01, 0x01, 0x80, 0x5f, 0x55, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 },
    &.{ 2, 0b011, 0, 0xbb, 0x01, 0x5f, 0x49, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 },
    &.{ 3, 0b101, 5, 0xcc, 0x04, 0x60, 0x05, 0x60, 0x03, 0x01, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 },
};

const digest_corpus: []const []const u8 = &.{
    &.{ 20, 0x02, 4, 0, 0x5f, 0x54, 0x60, 0x01, 0x01, 0x5f, 0x55, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 },
    &.{ 180, 0x03, 4, 1, 0x30, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3, 0x00, 0x00, 0x00 },
    &.{ 160, 0x00, 3, 2, 0x60, 0x42, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 },
    &.{ 24, 0x02, 4, 3, 0x61, 0x60, 0x00, 0x5f, 0x52, 0x60, 0x02, 0x60, 0x1e, 0xf3 },
    &.{ 24, 0x06, 4, 4, 0x60, 0x01, 0x5f, 0xf3 },
    &.{ 23, 0x02, 3, 0, 0xef, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x71 },
    // Hosted JIT=1 parity seed with SLOAD/SSTORE + countdown loop
    &.{ 24, 0x0a, 4, 0, 0x60, 0x04, 0x5b, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x02, 0x57, 0x50, 0x5f, 0x54, 0x60, 0x01, 0x01, 0x5f, 0x55, 0x5f, 0x54, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 },
    // Hosted JIT=1 >=256B stateful direct-trampoline parity (SLOAD/SSTORE/TSTORE/TLOAD/LOG1/BALANCE/SELFBALANCE/EXTCODE*/CALL/STATICCALL)
    &.{ 240, 0x0b, 4, 0, 0x5f, 0x54, 0x60, 0x03, 0x01, 0x5f, 0x55, 0x60, 0x55, 0x60, 0x01, 0x5d, 0x60, 0x01, 0x5c, 0x60, 0xc0, 0x31, 0x01, 0x47, 0x01, 0x60, 0xc0, 0x3b, 0x01, 0x60, 0xc0, 0x3f, 0x18, 0x5f, 0x52, 0x60, 0x77, 0x60, 0x20, 0x5f, 0xa1, 0x5f, 0x5f, 0x5f, 0x5f, 0x60, 0xc1, 0x61, 0x27, 0x10, 0xfa, 0x5f, 0x51, 0x01, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 },
    // Hosted JIT=1 >=256B static-mode write violation parity
    &.{ 240, 0x0f, 4, 0, 0x60, 0x01, 0x5f, 0x55, 0x00, 0x00 },
};

const hot_path_corpus: []const []const u8 = &.{
    &.{ 0x01, 0x11, 0x02, 0xaa, 0x03, 0x22, 0x03, 0xbb, 0x02, 0x33, 0x04, 0xcc, 0x00, 0x44, 0x05, 0xdd },
    &.{ 0x03, 0xff, 0x00, 0x80, 0x01, 0x00, 0x01, 0x01, 0x03, 0x7f, 0x06, 0xfe, 0x02, 0x55, 0x03, 0x00 },
    &.{ 0xff, 0xee, 0xdd, 0xcc, 0xbb, 0xaa, 0x99, 0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11, 0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f, 0x10 },
};

test "fuzz EVMC hot-path bytes32, lazy tx_context, and small output pool parity" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzEvmcHotPathParity), .{ .corpus = hot_path_corpus });
}

test "fuzz EVMC v12 execute across all revisions, call kinds, boundaries, and fusion parity" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzEvmcExecuteAndRevisions), .{ .corpus = evmc_corpus });
}

test "fuzz EVMC code digest cache and trusted-hash differential parity across mutations" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzEvmcCodeDigestAndTrustedHash), .{ .corpus = digest_corpus });
}

test "fuzz EvmcHostDb stateful snapshots, flushToHost, and rollbackAllHostWrites model" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzEvmcHostDbSnapshots), .{ .corpus = host_db_corpus });
}

test "fuzz C API guillotine_execute_block_parallel mixed tx types, malformed inputs, and thread parity" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzCApiBlockParallel), .{ .corpus = block_corpus });
}

test "fuzz CallbackHostDb stateful model, snapshots, ephemeral views, and injected failures" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzCallbackHostDbModel), .{ .corpus = callback_corpus });
}

test "fuzz C API extended execution tiers parity, simulate_tx isolation, and dump_state" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzCApiExtendedTiersAndDump), .{ .corpus = tiers_corpus });
}
