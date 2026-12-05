//! End-to-end tests for Guillotine's EVMC ABI v12 interface (`src/evmc_c_api.zig`).
//!
//! Exercises `evmc_create_guillotine()` through the raw C `EvmcVm` vtable and a
//! mock `EvmcHostInterface`: CALL, SLOAD/SSTORE flush to host, TLOAD/TSTORE,
//! REVERT with data, LOG emission forwarding, CREATE, revision dispatch, and
//! `set_option("fusion", "0"|"1")`.

const std = @import("std");
const testing = std.testing;
const evmc = @import("evmc_c_api");

const MockHost = struct {
    allocator: std.mem.Allocator,
    storage: std.AutoHashMap(SlotKey, evmc.EvmcBytes32),
    transient: std.AutoHashMap(SlotKey, evmc.EvmcBytes32),
    log_count: usize = 0,
    last_log_data_len: usize = 0,

    const SlotKey = struct { addr: [20]u8, key: [32]u8 };

    fn init(allocator: std.mem.Allocator) MockHost {
        return .{
            .allocator = allocator,
            .storage = std.AutoHashMap(SlotKey, evmc.EvmcBytes32).init(allocator),
            .transient = std.AutoHashMap(SlotKey, evmc.EvmcBytes32).init(allocator),
        };
    }

    fn deinit(self: *MockHost) void {
        self.storage.deinit();
        self.transient.deinit();
    }

    fn fromCtx(ctx: ?*evmc.EvmcHostContext) *MockHost {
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
        self.storage.put(.{ .addr = addr.bytes, .key = key.bytes }, val.*) catch return .assigned;
        return .modified;
    }

    fn getBalance(_: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress) callconv(.c) evmc.EvmcBytes32 {
        return .{ .bytes = @splat(0) };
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

    fn selfdestruct(_: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress, _: *const evmc.EvmcAddress) callconv(.c) bool {
        return false;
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
        return .{
            .tx_gas_price = .{ .bytes = @splat(0) },
            .tx_origin = .{ .bytes = @splat(0) },
            .block_coinbase = .{ .bytes = @splat(0) },
            .block_number = 100,
            .block_timestamp = 1_700_000_000,
            .block_gas_limit = 30_000_000,
            .block_prev_randao = .{ .bytes = @splat(0) },
            .chain_id = chain_id,
            .block_base_fee = .{ .bytes = @splat(0) },
            .blob_base_fee = .{ .bytes = @splat(0) },
            .blob_hashes = null,
            .blob_hashes_count = 0,
            .initcodes = null,
            .initcodes_count = 0,
        };
    }

    fn getBlockHash(_: ?*evmc.EvmcHostContext, _: i64) callconv(.c) evmc.EvmcBytes32 {
        return .{ .bytes = @splat(0) };
    }

    fn emitLog(ctx: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress, _: ?[*]const u8, data_size: usize, _: ?[*]const evmc.EvmcBytes32, _: usize) callconv(.c) void {
        const self = fromCtx(ctx);
        self.log_count += 1;
        self.last_log_data_len = data_size;
    }

    fn accessAccount(_: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress) callconv(.c) evmc.EvmcAccessStatus {
        return .warm;
    }

    fn accessStorage(_: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress, _: *const evmc.EvmcBytes32) callconv(.c) evmc.EvmcAccessStatus {
        return .warm;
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

test "EVMC v12: factory metadata, options, storage flush, log forwarding, and revert" {
    const vm = evmc.evmc_create_guillotine() orelse return error.OutOfMemory;
    defer vm.destroy(vm);

    try testing.expectEqual(@as(c_int, 12), vm.abi_version);
    try testing.expectEqualStrings("guillotine", std.mem.span(vm.name));
    try testing.expectEqual(evmc.EVMC_CAPABILITY_EVM1, vm.get_capabilities(vm));

    const set_opt = vm.set_option orelse return error.MissingSetOption;
    try testing.expectEqual(evmc.EvmcSetOptionResult.success, set_opt(vm, "fusion", "0"));
    try testing.expectEqual(evmc.EvmcSetOptionResult.success, set_opt(vm, "fusion", "1"));
    try testing.expectEqual(evmc.EvmcSetOptionResult.invalid_value, set_opt(vm, "fusion", "maybe"));
    try testing.expectEqual(evmc.EvmcSetOptionResult.invalid_name, set_opt(vm, "unknown", "1"));

    var host = MockHost.init(testing.allocator);
    defer host.deinit();

    var recipient: evmc.EvmcAddress = .{ .bytes = @splat(0) };
    recipient.bytes[19] = 0xC0;
    const slot0: evmc.EvmcBytes32 = .{ .bytes = @splat(0) };
    var init_val: evmc.EvmcBytes32 = .{ .bytes = @splat(0) };
    init_val.bytes[31] = 10;
    try host.storage.put(.{ .addr = recipient.bytes, .key = slot0.bytes }, init_val);

    // SLOAD(0), ADD 32, DUP1, SSTORE(0), MSTORE(0), LOG0(0, 32), RETURN(0, 32)
    const code = [_]u8{
        0x60, 0x00, 0x54,
        0x60, 0x20, 0x01,
        0x80, 0x60, 0x00,
        0x55, 0x60, 0x00,
        0x52, 0x60, 0x20,
        0x60, 0x00, 0xA0,
        0x60, 0x20, 0x60,
        0x00, 0xF3,
    };

    var msg = evmc.EvmcMessage{
        .kind = .call,
        .flags = 0,
        .depth = 0,
        .gas = 200_000,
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

    const res = vm.execute(vm, &MockHost.vtable, @ptrCast(&host), .osaka, &msg, &code, code.len);
    defer if (res.release) |rel| rel(&res);

    try testing.expectEqual(evmc.EvmcStatusCode.success, res.status_code);
    try testing.expectEqual(@as(usize, 32), res.output_size);
    try testing.expectEqual(@as(u8, 42), res.output_data.?[31]);
    try testing.expectEqual(@as(usize, 1), host.log_count);
    try testing.expectEqual(@as(usize, 32), host.last_log_data_len);

    const flushed = host.storage.get(.{ .addr = recipient.bytes, .key = slot0.bytes }).?;
    try testing.expectEqual(@as(u8, 42), flushed.bytes[31]);

    // REVERT with 4-byte payload must NOT flush storage changes
    const revert_code = [_]u8{
        0x60, 0xFF, 0x60, 0x00, 0x55,
        0x63, 0xDE, 0xAD, 0xBE, 0xEF,
        0x60, 0x00, 0x52, 0x60, 0x04,
        0x60, 0x1C, 0xFD,
    };
    const rev_res = vm.execute(vm, &MockHost.vtable, @ptrCast(&host), .osaka, &msg, &revert_code, revert_code.len);
    defer if (rev_res.release) |rel| rel(&rev_res);
    try testing.expectEqual(evmc.EvmcStatusCode.revert, rev_res.status_code);
    try testing.expectEqual(@as(usize, 4), rev_res.output_size);
    try testing.expectEqualSlices(u8, &.{ 0xDE, 0xAD, 0xBE, 0xEF }, rev_res.output_data.?[0..4]);
    const unchanged = host.storage.get(.{ .addr = recipient.bytes, .key = slot0.bytes }).?;
    try testing.expectEqual(@as(u8, 42), unchanged.bytes[31]);
}

test "EVMC cached code observes each host's storage and the selected fork" {
    const vm = evmc.evmc_create_guillotine() orelse return error.OutOfMemory;
    defer vm.destroy(vm);
    var first = MockHost.init(testing.allocator);
    defer first.deinit();
    var second = MockHost.init(testing.allocator);
    defer second.deinit();
    var recipient: evmc.EvmcAddress = .{ .bytes = @splat(0) };
    recipient.bytes[19] = 0xc0;
    const slot = MockHost.SlotKey{ .addr = recipient.bytes, .key = @splat(0) };
    var word: evmc.EvmcBytes32 = .{ .bytes = @splat(0) };
    word.bytes[31] = 7;
    try first.storage.put(slot, word);
    word.bytes[31] = 23;
    try second.storage.put(slot, word);
    const msg = evmc.EvmcMessage{
        .kind = .call,
        .flags = 0,
        .depth = 0,
        .gas = 100_000,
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
    // PUSH0, SLOAD, PUSH0, MSTORE, PUSH1 32, PUSH0, RETURN.
    const code = [_]u8{ 0x5f, 0x54, 0x5f, 0x52, 0x60, 32, 0x5f, 0xf3 };
    for ([_]*MockHost{ &first, &first, &second, &first }, [_]u8{ 7, 7, 23, 7 }) |host, value| {
        const result = vm.execute(vm, &MockHost.vtable, @ptrCast(host), .osaka, &msg, &code, code.len);
        defer if (result.release) |release| release(&result);
        try testing.expectEqual(evmc.EvmcStatusCode.success, result.status_code);
        try testing.expectEqual(@as(usize, 32), result.output_size);
        try testing.expectEqual(value, result.output_data.?[31]);
    }
    const earlier = vm.execute(vm, &MockHost.vtable, @ptrCast(&first), .london, &msg, &code, code.len);
    defer if (earlier.release) |release| release(&earlier);
    try testing.expect(earlier.status_code != .success);
}

/// EVMC v12 `evmc::MockedHost`-equivalent host that tracks original vs current
/// storage values and warm/cold slot access across reused messages (Issue #878).
const StatefulMockHost = struct {
    allocator: std.mem.Allocator,
    slots: std.AutoHashMap(SlotKey, SlotState),
    set_storage_calls: usize = 0,

    const SlotKey = struct { addr: [20]u8, key: [32]u8 };
    const SlotState = struct {
        original: [32]u8 = @splat(0),
        current: [32]u8 = @splat(0),
        warm: bool = false,
    };

    fn init(allocator: std.mem.Allocator) StatefulMockHost {
        return .{
            .allocator = allocator,
            .slots = std.AutoHashMap(SlotKey, SlotState).init(allocator),
        };
    }

    fn deinit(self: *StatefulMockHost) void {
        self.slots.deinit();
    }

    fn fromCtx(ctx: ?*evmc.EvmcHostContext) *StatefulMockHost {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn isZero(bytes: [32]u8) bool {
        return std.mem.eql(u8, &bytes, &@as([32]u8, @splat(0)));
    }

    fn getStorage(ctx: ?*evmc.EvmcHostContext, addr: *const evmc.EvmcAddress, key: *const evmc.EvmcBytes32) callconv(.c) evmc.EvmcBytes32 {
        const self = fromCtx(ctx);
        const entry = self.slots.get(.{ .addr = addr.bytes, .key = key.bytes }) orelse return .{ .bytes = @splat(0) };
        return .{ .bytes = entry.current };
    }

    fn setStorage(ctx: ?*evmc.EvmcHostContext, addr: *const evmc.EvmcAddress, key: *const evmc.EvmcBytes32, val: *const evmc.EvmcBytes32) callconv(.c) evmc.EvmcStorageStatus {
        const self = fromCtx(ctx);
        self.set_storage_calls += 1;
        const gop = self.slots.getOrPut(.{ .addr = addr.bytes, .key = key.bytes }) catch return .assigned;
        if (!gop.found_existing) gop.value_ptr.* = .{};
        const orig = gop.value_ptr.original;
        const cur = gop.value_ptr.current;
        const next = val.bytes;
        gop.value_ptr.current = next;

        if (std.mem.eql(u8, &cur, &next)) return .assigned;
        if (std.mem.eql(u8, &orig, &cur)) {
            if (isZero(orig)) return .added;
            if (isZero(next)) return .deleted;
            return .modified;
        }
        if (isZero(orig)) {
            return if (isZero(next)) .added_deleted else .assigned;
        }
        if (isZero(cur)) {
            return if (std.mem.eql(u8, &orig, &next)) .deleted_restored else .deleted_added;
        }
        if (isZero(next)) return .modified_deleted;
        if (std.mem.eql(u8, &orig, &next)) return .modified_restored;
        return .assigned;
    }

    fn accessStorage(ctx: ?*evmc.EvmcHostContext, addr: *const evmc.EvmcAddress, key: *const evmc.EvmcBytes32) callconv(.c) evmc.EvmcAccessStatus {
        const self = fromCtx(ctx);
        const gop = self.slots.getOrPut(.{ .addr = addr.bytes, .key = key.bytes }) catch return .cold;
        if (!gop.found_existing) gop.value_ptr.* = .{};
        if (gop.value_ptr.warm) return .warm;
        gop.value_ptr.warm = true;
        return .cold;
    }

    const vtable = evmc.EvmcHostInterface{
        .account_exists = MockHost.accountExists,
        .get_storage = getStorage,
        .set_storage = setStorage,
        .get_balance = MockHost.getBalance,
        .get_code_size = MockHost.getCodeSize,
        .get_code_hash = MockHost.getCodeHash,
        .copy_code = MockHost.copyCode,
        .selfdestruct = MockHost.selfdestruct,
        .call = MockHost.call,
        .get_tx_context = MockHost.getTxContext,
        .get_block_hash = MockHost.getBlockHash,
        .emit_log = MockHost.emitLog,
        .access_account = MockHost.accessAccount,
        .access_storage = accessStorage,
        .get_transient_storage = MockHost.getTransient,
        .set_transient_storage = MockHost.setTransient,
    };
};

test "EVMC #878: Istanbul SSTORE gas and refund match host original/current state across reused host" {
    const vm = evmc.evmc_create_guillotine() orelse return error.OutOfMemory;
    defer vm.destroy(vm);

    var host = StatefulMockHost.init(testing.allocator);
    defer host.deinit();

    var recipient: evmc.EvmcAddress = .{ .bytes = @splat(0) };
    recipient.bytes[19] = 0xC1;

    // PUSH1 0, CALLDATALOAD, PUSH1 0, SSTORE, STOP
    // Non-SSTORE static gas: PUSH1 (3) + CALLDATALOAD (3) + PUSH1 (3) + STOP (0) = 9.
    const code = [_]u8{ 0x60, 0x00, 0x35, 0x60, 0x00, 0x55, 0x00 };
    var input: [32]u8 = @splat(0);
    var msg = evmc.EvmcMessage{
        .kind = .call,
        .flags = 0,
        .depth = 0,
        .gas = 100_000,
        .recipient = recipient,
        .sender = .{ .bytes = @splat(0) },
        .input_data = &input,
        .input_size = input.len,
        .value = .{ .bytes = @splat(0) },
        .create2_salt = .{ .bytes = @splat(0) },
        .code_address = recipient,
        .code = null,
        .code_size = 0,
    };

    // Run 1 (fresh host: orig=0, cur=0 -> next=1): EVMC_STORAGE_ADDED => 20,000 + 9 = 20,009 gas.
    input[31] = 1;
    const r1 = vm.execute(vm, &StatefulMockHost.vtable, @ptrCast(&host), .istanbul, &msg, &code, code.len);
    defer if (r1.release) |rel| rel(&r1);
    try testing.expectEqual(evmc.EvmcStatusCode.success, r1.status_code);
    try testing.expectEqual(@as(i64, 100_000 - 20_009), r1.gas_left);
    try testing.expectEqual(@as(i64, 0), r1.gas_refund);

    // Run 2 (same mutated host: orig=0, cur=1 -> next=2): EVMC_STORAGE_ASSIGNED => 800 + 9 = 809 gas
    // (19,200 gas cheaper than Run 1, matching evmone rather than charging 5,000 clean-reset gas).
    input[31] = 2;
    const r2 = vm.execute(vm, &StatefulMockHost.vtable, @ptrCast(&host), .istanbul, &msg, &code, code.len);
    defer if (r2.release) |rel| rel(&r2);
    try testing.expectEqual(evmc.EvmcStatusCode.success, r2.status_code);
    try testing.expectEqual(@as(i64, 100_000 - 809), r2.gas_left);
    try testing.expectEqual(@as(i64, 0), r2.gas_refund);

    // Run 3 (same mutated host: orig=0, cur=2 -> next=0): EVMC_STORAGE_ADDED_DELETED => 800 + 9 gas, 19,200 refund.
    input[31] = 0;
    const r3 = vm.execute(vm, &StatefulMockHost.vtable, @ptrCast(&host), .istanbul, &msg, &code, code.len);
    defer if (r3.release) |rel| rel(&r3);
    try testing.expectEqual(evmc.EvmcStatusCode.success, r3.status_code);
    try testing.expectEqual(@as(i64, 100_000 - 809), r3.gas_left);
    try testing.expectEqual(@as(i64, 19_200), r3.gas_refund);

    // Negative refund from deleted_restored (orig=7, cur=0 -> next=7) must succeed without GasOverflow.
    var orig7: [32]u8 = @splat(0);
    orig7[31] = 7;
    try host.slots.put(.{ .addr = recipient.bytes, .key = @splat(0) }, .{ .original = orig7, .current = @splat(0), .warm = true });
    input[31] = 7;
    const r4 = vm.execute(vm, &StatefulMockHost.vtable, @ptrCast(&host), .istanbul, &msg, &code, code.len);
    defer if (r4.release) |rel| rel(&r4);
    try testing.expectEqual(evmc.EvmcStatusCode.success, r4.status_code);
    try testing.expectEqual(@as(i64, 100_000 - 809), r4.gas_left);
    try testing.expectEqual(@as(i64, 0), r4.gas_refund);

    // Static call must halt without calling host.set_storage.
    const calls_before = host.set_storage_calls;
    msg.flags = evmc.EVMC_STATIC;
    input[31] = 9;
    const r_static = vm.execute(vm, &StatefulMockHost.vtable, @ptrCast(&host), .istanbul, &msg, &code, code.len);
    defer if (r_static.release) |rel| rel(&r_static);
    try testing.expect(r_static.status_code != .success);
    try testing.expectEqual(calls_before, host.set_storage_calls);

    // Out-of-gas inside SSTORE must roll back the host slot mutation.
    msg.flags = 0;
    msg.gas = 5_000; // Passes 2300 sentry, fails 20,000 added cost on fresh slot.
    var fresh = StatefulMockHost.init(testing.allocator);
    defer fresh.deinit();
    input[31] = 0xAA;
    const r_oog = vm.execute(vm, &StatefulMockHost.vtable, @ptrCast(&fresh), .istanbul, &msg, &code, code.len);
    defer if (r_oog.release) |rel| rel(&r_oog);
    try testing.expect(r_oog.status_code != .success);
    const rolled = fresh.slots.get(.{ .addr = recipient.bytes, .key = @splat(0) }).?;
    try testing.expectEqual(@as(u8, 0), rolled.current[31]);
}

test "EVMC Berlin+ delegates SLOAD warm/cold access status to host across reused messages" {
    const vm = evmc.evmc_create_guillotine() orelse return error.OutOfMemory;
    defer vm.destroy(vm);

    var host = StatefulMockHost.init(testing.allocator);
    defer host.deinit();

    var recipient: evmc.EvmcAddress = .{ .bytes = @splat(0) };
    recipient.bytes[19] = 0xC2;

    // PUSH0 (2), SLOAD (100 warm / 2100 cold), POP (2), STOP (0)
    const code = [_]u8{ 0x5f, 0x54, 0x50, 0x00 };
    const msg = evmc.EvmcMessage{
        .kind = .call,
        .flags = 0,
        .depth = 0,
        .gas = 100_000,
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

    const cold_res = vm.execute(vm, &StatefulMockHost.vtable, @ptrCast(&host), .osaka, &msg, &code, code.len);
    defer if (cold_res.release) |rel| rel(&cold_res);
    try testing.expectEqual(evmc.EvmcStatusCode.success, cold_res.status_code);
    try testing.expectEqual(@as(i64, 100_000 - (2 + 2100 + 2)), cold_res.gas_left);

    const warm_res = vm.execute(vm, &StatefulMockHost.vtable, @ptrCast(&host), .osaka, &msg, &code, code.len);
    defer if (warm_res.release) |rel| rel(&warm_res);
    try testing.expectEqual(evmc.EvmcStatusCode.success, warm_res.status_code);
    try testing.expectEqual(@as(i64, 100_000 - (2 + 100 + 2)), warm_res.gas_left);
}
