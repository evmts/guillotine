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

    // Negative refund from deleted_restored (orig=7, cur=0 -> next=7) must succeed and
    // propagate the exact signed EIP-2200 delta (-15,000 + 4,200 = -10,800 on Istanbul)
    // without clamping to zero.
    var orig7: [32]u8 = @splat(0);
    orig7[31] = 7;
    try host.slots.put(.{ .addr = recipient.bytes, .key = @splat(0) }, .{ .original = orig7, .current = @splat(0), .warm = true });
    input[31] = 7;
    const r4 = vm.execute(vm, &StatefulMockHost.vtable, @ptrCast(&host), .istanbul, &msg, &code, code.len);
    defer if (r4.release) |rel| rel(&r4);
    try testing.expectEqual(evmc.EvmcStatusCode.success, r4.status_code);
    try testing.expectEqual(@as(i64, 100_000 - 809), r4.gas_left);
    try testing.expectEqual(@as(i64, -10_800), r4.gas_refund);

    // Negative refund from deleted_added (orig=7, cur=0 -> next=8) must propagate -15,000.
    try host.slots.put(.{ .addr = recipient.bytes, .key = @splat(0) }, .{ .original = orig7, .current = @splat(0), .warm = true });
    input[31] = 8;
    const r4b = vm.execute(vm, &StatefulMockHost.vtable, @ptrCast(&host), .istanbul, &msg, &code, code.len);
    defer if (r4b.release) |rel| rel(&r4b);
    try testing.expectEqual(evmc.EvmcStatusCode.success, r4b.status_code);
    try testing.expectEqual(@as(i64, 100_000 - 809), r4b.gas_left);
    try testing.expectEqual(@as(i64, -15_000), r4b.gas_refund);

    // Static call must halt with static_mode_violation without calling host.set_storage.
    const calls_before = host.set_storage_calls;
    msg.flags = evmc.EVMC_STATIC;
    input[31] = 9;
    const r_static = vm.execute(vm, &StatefulMockHost.vtable, @ptrCast(&host), .istanbul, &msg, &code, code.len);
    defer if (r_static.release) |rel| rel(&r_static);
    try testing.expectEqual(evmc.EvmcStatusCode.static_mode_violation, r_static.status_code);
    try testing.expectEqual(calls_before, host.set_storage_calls);

    // Out-of-gas inside SSTORE must return out_of_gas and roll back the host slot mutation.
    msg.flags = 0;
    msg.gas = 5_000; // Passes 2300 sentry, fails 20,000 added cost on fresh slot.
    var fresh = StatefulMockHost.init(testing.allocator);
    defer fresh.deinit();
    input[31] = 0xAA;
    const r_oog = vm.execute(vm, &StatefulMockHost.vtable, @ptrCast(&fresh), .istanbul, &msg, &code, code.len);
    defer if (r_oog.release) |rel| rel(&r_oog);
    try testing.expectEqual(evmc.EvmcStatusCode.out_of_gas, r_oog.status_code);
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

/// Full-featured EVMC v12 mock host for E2E roundtrip tests: tracks selfdestructs,
/// block hashes, custom tx context, and storage writes.
const FullRoundtripHost = struct {
    allocator: std.mem.Allocator,
    storage: std.AutoHashMap(MockHost.SlotKey, evmc.EvmcBytes32),
    selfdestruct_count: usize = 0,
    last_sd_contract: evmc.EvmcAddress = .{ .bytes = @splat(0) },
    last_sd_beneficiary: evmc.EvmcAddress = .{ .bytes = @splat(0) },
    block_hash_queries: usize = 0,

    fn init(allocator: std.mem.Allocator) FullRoundtripHost {
        return .{
            .allocator = allocator,
            .storage = std.AutoHashMap(MockHost.SlotKey, evmc.EvmcBytes32).init(allocator),
        };
    }

    fn deinit(self: *FullRoundtripHost) void {
        self.storage.deinit();
    }

    fn fromCtx(ctx: ?*evmc.EvmcHostContext) *FullRoundtripHost {
        return @ptrCast(@alignCast(ctx.?));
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

    fn selfdestruct(ctx: ?*evmc.EvmcHostContext, addr: *const evmc.EvmcAddress, beneficiary: *const evmc.EvmcAddress) callconv(.c) bool {
        const self = fromCtx(ctx);
        self.selfdestruct_count += 1;
        self.last_sd_contract = addr.*;
        self.last_sd_beneficiary = beneficiary.*;
        return true;
    }

    fn getTxContext(_: ?*evmc.EvmcHostContext) callconv(.c) evmc.EvmcTxContext {
        var gas_price: evmc.EvmcBytes32 = .{ .bytes = @splat(0) };
        gas_price.bytes[31] = 0x15;
        var chain_id: evmc.EvmcBytes32 = .{ .bytes = @splat(0) };
        chain_id.bytes[31] = 0x05;
        var base_fee: evmc.EvmcBytes32 = .{ .bytes = @splat(0) };
        base_fee.bytes[31] = 0x07;
        var blob_base_fee: evmc.EvmcBytes32 = .{ .bytes = @splat(0) };
        blob_base_fee.bytes[31] = 0x09;
        var randao: evmc.EvmcBytes32 = .{ .bytes = @splat(0) };
        randao.bytes[31] = 0x42;
        return .{
            .tx_gas_price = gas_price,
            .tx_origin = .{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0xAA} },
            .block_coinbase = .{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0xBB} },
            .block_number = 500,
            .block_timestamp = 1_700_000_123,
            .block_gas_limit = 30_000_000,
            .block_prev_randao = randao,
            .chain_id = chain_id,
            .block_base_fee = base_fee,
            .blob_base_fee = blob_base_fee,
            .blob_hashes = null,
            .blob_hashes_count = 0,
            .initcodes = null,
            .initcodes_count = 0,
        };
    }

    fn getBlockHash(ctx: ?*evmc.EvmcHostContext, number: i64) callconv(.c) evmc.EvmcBytes32 {
        const self = fromCtx(ctx);
        self.block_hash_queries += 1;
        var out: evmc.EvmcBytes32 = .{ .bytes = @splat(0) };
        if (number >= 0) {
            out.bytes[0] = 0xB1;
            std.mem.writeInt(u64, out.bytes[24..32], @intCast(number), .big);
        }
        return out;
    }

    const vtable = evmc.EvmcHostInterface{
        .account_exists = MockHost.accountExists,
        .get_storage = getStorage,
        .set_storage = setStorage,
        .get_balance = MockHost.getBalance,
        .get_code_size = MockHost.getCodeSize,
        .get_code_hash = MockHost.getCodeHash,
        .copy_code = MockHost.copyCode,
        .selfdestruct = selfdestruct,
        .call = MockHost.call,
        .get_tx_context = getTxContext,
        .get_block_hash = getBlockHash,
        .emit_log = MockHost.emitLog,
        .access_account = MockHost.accessAccount,
        .access_storage = MockHost.accessStorage,
        .get_transient_storage = MockHost.getTransient,
        .set_transient_storage = MockHost.setTransient,
    };
};

test "EVMC v12 E2E: top-level CREATE/CREATE2 initcode deposit gas, EIP-3541, and EVMC_STATIC" {
    const vm = evmc.evmc_create_guillotine() orelse return error.OutOfMemory;
    defer vm.destroy(vm);

    var host = FullRoundtripHost.init(testing.allocator);
    defer host.deinit();

    var sender: evmc.EvmcAddress = .{ .bytes = @splat(0) };
    sender.bytes[19] = 0xA1;
    var recipient: evmc.EvmcAddress = .{ .bytes = @splat(0) };
    recipient.bytes[19] = 0xCC;
    var salt: evmc.EvmcBytes32 = .{ .bytes = @splat(0) };
    salt.bytes[31] = 0x77;

    // Initcode returning 2-byte runtime code [0x60, 0x00] (PUSH1 0):
    // PUSH2 0x6000 (3), PUSH0 (2), MSTORE (3+3), PUSH1 2 (3), PUSH1 30 (3), RETURN (0) => 17 exec gas + 400 deposit gas.
    const initcode = [_]u8{ 0x61, 0x60, 0x00, 0x5f, 0x52, 0x60, 0x02, 0x60, 0x1e, 0xf3 };

    var msg = evmc.EvmcMessage{
        .kind = .create,
        .flags = 0,
        .depth = 0,
        .gas = 200_000,
        .recipient = recipient,
        .sender = sender,
        .input_data = null,
        .input_size = 0,
        .value = .{ .bytes = @splat(0) },
        .create2_salt = salt,
        .code_address = recipient,
        .code = null,
        .code_size = 0,
    };

    // 1. Top-level EVMC_CREATE executes initcode at host-supplied msg.recipient, returns runtime code,
    // and deducts 200 * len deposit gas without re-charging 32,000 CREATE opcode gas.
    const r_create = vm.execute(vm, &FullRoundtripHost.vtable, @ptrCast(&host), .osaka, &msg, &initcode, initcode.len);
    defer if (r_create.release) |rel| rel(&r_create);
    try testing.expectEqual(evmc.EvmcStatusCode.success, r_create.status_code);
    try testing.expectEqual(@as(usize, 2), r_create.output_size);
    try testing.expectEqualSlices(u8, &.{ 0x60, 0x00 }, r_create.output_data.?[0..2]);
    try testing.expectEqual(@as(i64, 200_000 - 17 - 400), r_create.gas_left);

    // 2. Top-level EVMC_CREATE2 behaves identically on the initcode frame.
    msg.kind = .create2;
    const r_create2 = vm.execute(vm, &FullRoundtripHost.vtable, @ptrCast(&host), .osaka, &msg, &initcode, initcode.len);
    defer if (r_create2.release) |rel| rel(&r_create2);
    try testing.expectEqual(evmc.EvmcStatusCode.success, r_create2.status_code);
    try testing.expectEqualSlices(u8, &.{ 0x60, 0x00 }, r_create2.output_data.?[0..2]);

    // 3. EIP-3541: runtime bytecode starting with 0xEF fails with contract_validation_failure on London+.
    const ef_initcode = [_]u8{ 0x60, 0xef, 0x5f, 0x53, 0x60, 0x01, 0x5f, 0xf3 };
    const r_ef = vm.execute(vm, &FullRoundtripHost.vtable, @ptrCast(&host), .osaka, &msg, &ef_initcode, ef_initcode.len);
    defer if (r_ef.release) |rel| rel(&r_ef);
    try testing.expectEqual(evmc.EvmcStatusCode.contract_validation_failure, r_ef.status_code);
    try testing.expectEqual(@as(i64, 0), r_ef.gas_left);

    // 4. EVMC_STATIC rejects both CREATE and CREATE2 with static_mode_violation.
    msg.flags = evmc.EVMC_STATIC;
    msg.kind = .create;
    const r_static_c = vm.execute(vm, &FullRoundtripHost.vtable, @ptrCast(&host), .osaka, &msg, &initcode, initcode.len);
    defer if (r_static_c.release) |rel| rel(&r_static_c);
    try testing.expectEqual(evmc.EvmcStatusCode.static_mode_violation, r_static_c.status_code);

    msg.kind = .create2;
    const r_static_c2 = vm.execute(vm, &FullRoundtripHost.vtable, @ptrCast(&host), .osaka, &msg, &initcode, initcode.len);
    defer if (r_static_c2.release) |rel| rel(&r_static_c2);
    try testing.expectEqual(evmc.EvmcStatusCode.static_mode_violation, r_static_c2.status_code);
}

test "EVMC v12 E2E: DELEGATECALL and CALLCODE context and storage flushing" {
    const vm = evmc.evmc_create_guillotine() orelse return error.OutOfMemory;
    defer vm.destroy(vm);

    var host = FullRoundtripHost.init(testing.allocator);
    defer host.deinit();

    var recipient: evmc.EvmcAddress = .{ .bytes = @splat(0) };
    recipient.bytes[19] = 0xD1;
    var code_addr: evmc.EvmcAddress = .{ .bytes = @splat(0) };
    code_addr.bytes[19] = 0xD2;
    var sender: evmc.EvmcAddress = .{ .bytes = @splat(0) };
    sender.bytes[19] = 0xD3;

    // ADDRESS -> MSTORE(0), CALLER -> MSTORE(32), PUSH1 0x55, PUSH0, SSTORE, RETURN(0, 64)
    const code = [_]u8{
        0x30, 0x5f, 0x52,
        0x33, 0x60, 0x20,
        0x52, 0x60, 0x55,
        0x5f, 0x55, 0x60,
        0x40, 0x5f, 0xf3,
    };

    for ([_]evmc.EvmcCallKind{ .delegatecall, .callcode }) |kind| {
        host.storage.clearRetainingCapacity();
        const msg = evmc.EvmcMessage{
            .kind = kind,
            .flags = 0,
            .depth = 1,
            .gas = 200_000,
            .recipient = recipient,
            .sender = sender,
            .input_data = null,
            .input_size = 0,
            .value = .{ .bytes = @splat(0) },
            .create2_salt = .{ .bytes = @splat(0) },
            .code_address = code_addr,
            .code = null,
            .code_size = 0,
        };
        const res = vm.execute(vm, &FullRoundtripHost.vtable, @ptrCast(&host), .osaka, &msg, &code, code.len);
        defer if (res.release) |rel| rel(&res);

        try testing.expectEqual(evmc.EvmcStatusCode.success, res.status_code);
        try testing.expectEqual(@as(usize, 64), res.output_size);
        // ADDRESS must be recipient (0xD1), CALLER must be sender (0xD3).
        try testing.expectEqual(@as(u8, 0xD1), res.output_data.?[31]);
        try testing.expectEqual(@as(u8, 0xD3), res.output_data.?[63]);
        // Storage write must land on recipient (0xD1), not code_addr (0xD2).
        const written = host.storage.get(.{ .addr = recipient.bytes, .key = @splat(0) });
        try testing.expect(written != null);
        try testing.expectEqual(@as(u8, 0x55), written.?.bytes[31]);
        try testing.expect(host.storage.get(.{ .addr = code_addr.bytes, .key = @splat(0) }) == null);
    }
}

test "EVMC v12 E2E: SELFDESTRUCT forwarding on success and suppression on revert" {
    const vm = evmc.evmc_create_guillotine() orelse return error.OutOfMemory;
    defer vm.destroy(vm);

    var host = FullRoundtripHost.init(testing.allocator);
    defer host.deinit();

    var recipient: evmc.EvmcAddress = .{ .bytes = @splat(0) };
    recipient.bytes[19] = 0xE1;

    // PUSH1 0xEE, SELFDESTRUCT
    const sd_code = [_]u8{ 0x60, 0xEE, 0xFF };
    const msg = evmc.EvmcMessage{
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

    const res = vm.execute(vm, &FullRoundtripHost.vtable, @ptrCast(&host), .shanghai, &msg, &sd_code, sd_code.len);
    defer if (res.release) |rel| rel(&res);
    try testing.expectEqual(evmc.EvmcStatusCode.success, res.status_code);
    try testing.expectEqual(@as(usize, 1), host.selfdestruct_count);
    try testing.expectEqual(@as(u8, 0xE1), host.last_sd_contract.bytes[19]);
    try testing.expectEqual(@as(u8, 0xEE), host.last_sd_beneficiary.bytes[19]);

    // Static mode must reject SELFDESTRUCT without invoking host.selfdestruct.
    var static_msg = msg;
    static_msg.flags = evmc.EVMC_STATIC;
    const res_static = vm.execute(vm, &FullRoundtripHost.vtable, @ptrCast(&host), .shanghai, &static_msg, &sd_code, sd_code.len);
    defer if (res_static.release) |rel| rel(&res_static);
    try testing.expect(res_static.status_code != .success);
    try testing.expectEqual(@as(usize, 1), host.selfdestruct_count);
}

test "EVMC v12 E2E: BLOCKHASH and tx context propagation" {
    const vm = evmc.evmc_create_guillotine() orelse return error.OutOfMemory;
    defer vm.destroy(vm);

    var host = FullRoundtripHost.init(testing.allocator);
    defer host.deinit();

    var recipient: evmc.EvmcAddress = .{ .bytes = @splat(0) };
    recipient.bytes[19] = 0xF1;

    // Pack tx context + block hashes into memory[0..352]:
    // [0]   ORIGIN (0x32)
    // [32]  GASPRICE (0x3a)
    // [64]  COINBASE (0x41)
    // [96]  TIMESTAMP (0x42)
    // [128] NUMBER (0x43)
    // [160] PREVRANDAO (0x44)
    // [192] GASLIMIT (0x45)
    // [224] CHAINID (0x46)
    // [256] BASEFEE (0x48)
    // [288] BLOBBASEFEE (0x4a)
    // [320] BLOCKHASH(499) -> valid recent ancestor
    // [352] BLOCKHASH(500) -> current block, must be 0
    // [384] BLOCKHASH(200) -> >256 blocks ago, must be 0
    const code = [_]u8{
        0x32, 0x60, 0x00, 0x52,
        0x3a, 0x60, 0x20, 0x52,
        0x41, 0x60, 0x40, 0x52,
        0x42, 0x60, 0x60, 0x52,
        0x43, 0x60, 0x80, 0x52,
        0x44, 0x60, 0xa0, 0x52,
        0x45, 0x60, 0xc0, 0x52,
        0x46, 0x60, 0xe0, 0x52,
        0x48, 0x61, 0x01, 0x00,
        0x52, 0x4a, 0x61, 0x01,
        0x20, 0x52,
        0x61, 0x01, 0xf3, 0x40, 0x61, 0x01, 0x40, 0x52, // BLOCKHASH(499)
        0x61, 0x01, 0xf4, 0x40, 0x61, 0x01, 0x60, 0x52, // BLOCKHASH(500)
        0x60, 0xc8, 0x40, 0x61, 0x01, 0x80, 0x52, // BLOCKHASH(200)
        0x61, 0x01, 0xa0, 0x5f, 0xf3, // RETURN(0, 416)
    };

    const msg = evmc.EvmcMessage{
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

    const res = vm.execute(vm, &FullRoundtripHost.vtable, @ptrCast(&host), .osaka, &msg, &code, code.len);
    defer if (res.release) |rel| rel(&res);

    try testing.expectEqual(evmc.EvmcStatusCode.success, res.status_code);
    try testing.expectEqual(@as(usize, 416), res.output_size);
    const out = res.output_data.?[0..416];

    try testing.expectEqual(@as(u8, 0xAA), out[31]); // ORIGIN
    try testing.expectEqual(@as(u8, 0x15), out[63]); // GASPRICE
    try testing.expectEqual(@as(u8, 0xBB), out[95]); // COINBASE
    try testing.expectEqual(@as(u64, 1_700_000_123), std.mem.readInt(u64, out[120..128], .big)); // TIMESTAMP
    try testing.expectEqual(@as(u64, 500), std.mem.readInt(u64, out[152..160], .big)); // NUMBER
    try testing.expectEqual(@as(u8, 0x42), out[191]); // PREVRANDAO
    try testing.expectEqual(@as(u64, 30_000_000), std.mem.readInt(u64, out[216..224], .big)); // GASLIMIT
    try testing.expectEqual(@as(u8, 0x05), out[255]); // CHAINID
    try testing.expectEqual(@as(u8, 0x07), out[287]); // BASEFEE
    try testing.expectEqual(@as(u8, 0x09), out[319]); // BLOBBASEFEE

    // BLOCKHASH(499): returned from host (0xB1 ... 499)
    try testing.expectEqual(@as(u8, 0xB1), out[320]);
    try testing.expectEqual(@as(u64, 499), std.mem.readInt(u64, out[344..352], .big));
    // BLOCKHASH(500) and BLOCKHASH(200): out of range -> 0
    try testing.expectEqualSlices(u8, &@as([32]u8, @splat(0)), out[352..384]);
    try testing.expectEqualSlices(u8, &@as([32]u8, @splat(0)), out[384..416]);
    try testing.expectEqual(@as(usize, 1), host.block_hash_queries);
}

test "borrowed DispatchCache releases nested mutable code entries on activeDispatch without underflow" {
    const evm = @import("evm");
    const primitives = @import("voltaire");
    const allocator = testing.allocator;
    const BorrowedEvm = evm.Evm(.{
        .eips = .{ .hardfork = .OSAKA },
        .borrow_dispatch_cache = true,
        .enable_cold_tier0 = true,
    });

    const tx_sender = primitives.Address.fromU256(0x10);
    const caller_addr = primitives.Address.fromU256(0x20);
    const callee_addr = primitives.Address.fromU256(0x30);

    // Callee: PUSH1 0x42 PUSH1 0 MSTORE PUSH1 32 PUSH1 0 RETURN
    const callee_code = [_]u8{ 0x60, 0x42, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3 };
    // Caller: CALL(gas=50000, addr=0x30, value=0, in=0, insize=0, out=0, outsize=32) + RETURN(0, 32)
    const caller_code = [_]u8{
        0x60, 0x20, 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x60, 0x30, 0x61, 0xC3, 0x50, 0xF1,
        0x50, 0x60, 0x20, 0x60, 0x00, 0xF3,
    };

    var db = evm.Database.init(allocator);
    defer db.deinit();
    const h_caller = try db.set_code(&caller_code);
    const h_callee = try db.set_code(&callee_code);
    try db.set_account(tx_sender.bytes, .{ .balance = 1 << 60, .nonce = 0, .code_hash = @as([32]u8, @splat(0)), .storage_root = @as([32]u8, @splat(0)) });
    try db.set_account(caller_addr.bytes, .{ .balance = 0, .nonce = 1, .code_hash = h_caller, .storage_root = @as([32]u8, @splat(0)) });
    try db.set_account(callee_addr.bytes, .{ .balance = 0, .nonce = 1, .code_hash = h_callee, .storage_root = @as([32]u8, @splat(0)) });

    const block_info = evm.BlockInfo{
        .chain_id = 1,
        .number = 1000,
        .timestamp = 1_700_000_000,
        .difficulty = 0,
        .gas_limit = 30_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 7,
        .prev_randao = @as([32]u8, @splat(0x22)),
    };
    const context = evm.TransactionContext{
        .gas_limit = 30_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };

    var shared_cache = BorrowedEvm.DispatchCache.init(allocator);
    defer shared_cache.deinit();

    var vm = try BorrowedEvm.init(allocator, &db, block_info, context, 0, tx_sender);
    defer vm.deinit();
    vm.borrowed_dispatch = &shared_cache;

    for (0..8) |_| {
        var res = vm.call(.{ .call = .{ .caller = tx_sender, .to = caller_addr, .value = 0, .input = &.{}, .gas = 200_000 } });
        defer res.deinit(allocator);
        try testing.expect(res.success);
        try testing.expectEqual(@as(usize, 32), res.output.len);
        try testing.expectEqual(@as(u8, 0x42), res.output[31]);
    }
    try testing.expect(shared_cache.bytes > 0);
    try testing.expectEqual(@as(usize, 0), vm.dispatch_cache.bytes);
}

test "EVMC v12 compliance: exact status codes, depth/null guards, pre-Paris DIFFICULTY, zero gas_limit, and live host delegation" {
    const vm = evmc.evmc_create_guillotine() orelse return error.OutOfMemory;
    defer vm.destroy(vm);

    const ProbeHost = struct {
        call_count: usize = 0,
        last_call_kind: evmc.EvmcCallKind = .call,
        last_call_depth: i32 = -1,
        last_call_value: u8 = 0,
        access_account_calls: usize = 0,
        code_size_calls: usize = 0,
        code_hash_calls: usize = 0,
        copy_code_calls: usize = 0,
        selfdestruct_calls: usize = 0,
        difficulty_byte: u8 = 0x99,
        gas_limit: i64 = 0,

        fn fromCtx(ctx: ?*evmc.EvmcHostContext) *@This() {
            return @ptrCast(@alignCast(ctx.?));
        }
        fn accountExists(_: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress) callconv(.c) bool {
            return true;
        }
        fn getStorage(_: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress, _: *const evmc.EvmcBytes32) callconv(.c) evmc.EvmcBytes32 {
            return .{ .bytes = @splat(0) };
        }
        fn setStorage(_: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress, _: *const evmc.EvmcBytes32, _: *const evmc.EvmcBytes32) callconv(.c) evmc.EvmcStorageStatus {
            return .modified;
        }
        fn getBalance(_: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress) callconv(.c) evmc.EvmcBytes32 {
            var b: evmc.EvmcBytes32 = .{ .bytes = @splat(0) };
            b.bytes[31] = 0xFA;
            return b;
        }
        fn getCodeSize(ctx: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress) callconv(.c) usize {
            fromCtx(ctx).code_size_calls += 1;
            return 4;
        }
        fn getCodeHash(ctx: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress) callconv(.c) evmc.EvmcBytes32 {
            fromCtx(ctx).code_hash_calls += 1;
            var h: evmc.EvmcBytes32 = .{ .bytes = @splat(0) };
            h.bytes[31] = 0xAB;
            return h;
        }
        fn copyCode(ctx: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress, off: usize, out: [*]u8, size: usize) callconv(.c) usize {
            fromCtx(ctx).copy_code_calls += 1;
            const src = [_]u8{ 0x11, 0x22, 0x33, 0x44 };
            if (off >= src.len) return 0;
            const n = @min(size, src.len - off);
            @memcpy(out[0..n], src[off .. off + n]);
            return n;
        }
        fn selfdestruct(ctx: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress, _: *const evmc.EvmcAddress) callconv(.c) bool {
            fromCtx(ctx).selfdestruct_calls += 1;
            return true;
        }
        fn call(ctx: ?*evmc.EvmcHostContext, msg: *const evmc.EvmcMessage) callconv(.c) evmc.EvmcResult {
            const self = fromCtx(ctx);
            self.call_count += 1;
            self.last_call_kind = msg.kind;
            self.last_call_depth = msg.depth;
            self.last_call_value = msg.value.bytes[31];
            var created: evmc.EvmcAddress = .{ .bytes = @splat(0) };
            if (msg.kind == .create2) created.bytes[19] = 0x7E;
            return .{
                .status_code = .success,
                .gas_left = msg.gas,
                .gas_refund = 0,
                .output_data = null,
                .output_size = 0,
                .release = null,
                .create_address = created,
            };
        }
        fn getTxContext(ctx: ?*evmc.EvmcHostContext) callconv(.c) evmc.EvmcTxContext {
            const self = fromCtx(ctx);
            var tc = std.mem.zeroes(evmc.EvmcTxContext);
            tc.block_prev_randao.bytes[31] = self.difficulty_byte;
            tc.block_gas_limit = self.gas_limit;
            return tc;
        }
        fn getBlockHash(_: ?*evmc.EvmcHostContext, _: i64) callconv(.c) evmc.EvmcBytes32 {
            return .{ .bytes = @splat(0) };
        }
        fn emitLog(_: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress, _: ?[*]const u8, _: usize, _: ?[*]const evmc.EvmcBytes32, _: usize) callconv(.c) void {}
        fn accessAccount(ctx: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress) callconv(.c) evmc.EvmcAccessStatus {
            fromCtx(ctx).access_account_calls += 1;
            return .warm;
        }
        fn accessStorage(_: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress, _: *const evmc.EvmcBytes32) callconv(.c) evmc.EvmcAccessStatus {
            return .warm;
        }
        fn getTransient(_: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress, _: *const evmc.EvmcBytes32) callconv(.c) evmc.EvmcBytes32 {
            return .{ .bytes = @splat(0) };
        }
        fn setTransient(_: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress, _: *const evmc.EvmcBytes32, _: *const evmc.EvmcBytes32) callconv(.c) void {}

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

    var host = ProbeHost{};
    var recipient: evmc.EvmcAddress = .{ .bytes = @splat(0) };
    recipient.bytes[19] = 0x55;
    var base_msg = evmc.EvmcMessage{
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

    // 1. depth > 1024 returns call_depth_exceeded with gas_left == 0.
    var deep = base_msg;
    deep.depth = 1025;
    const r_deep = vm.execute(vm, &ProbeHost.vtable, @ptrCast(&host), .osaka, &deep, &.{0x00}, 1);
    try testing.expectEqual(evmc.EvmcStatusCode.call_depth_exceeded, r_deep.status_code);
    try testing.expectEqual(@as(i64, 0), r_deep.gas_left);

    // 2. (NULL, nonzero) code or input is rejected.
    const r_null_code = vm.execute(vm, &ProbeHost.vtable, @ptrCast(&host), .osaka, &base_msg, null, 4);
    try testing.expectEqual(evmc.EvmcStatusCode.rejected, r_null_code.status_code);
    var null_in = base_msg;
    null_in.input_size = 4;
    const r_null_in = vm.execute(vm, &ProbeHost.vtable, @ptrCast(&host), .osaka, &null_in, &.{0x00}, 1);
    try testing.expectEqual(evmc.EvmcStatusCode.rejected, r_null_in.status_code);

    try testing.expectEqual(@as(i64, 0), r_null_code.gas_left);
    try testing.expectEqual(@as(i64, 0), r_null_in.gas_left);

    const set_option = vm.set_option orelse return error.MissingSetOption;
    try testing.expectEqual(evmc.EvmcSetOptionResult.invalid_name, set_option(vm, "unknown", null));
    try testing.expectEqual(evmc.EvmcSetOptionResult.invalid_value, set_option(vm, "fusion", null));

    var create = base_msg;
    create.kind = .create;
    create.gas = 65536;
    // EVMC v12.1 vmtester passes revision 15 for the experimental fork.
    for ([_]c_int{ 15, 999 }) |revision| {
        const unsupported = vm.execute(vm, &ProbeHost.vtable, @ptrCast(&host), @fromBackingInt(revision), &create, &.{ 0xfe, 0 }, 2);
        try testing.expectEqual(evmc.EvmcStatusCode.rejected, unsupported.status_code);
        try testing.expectEqual(@as(i64, 0), unsupported.gas_left);
    }

    // 3. Pre-Paris DIFFICULTY reads block_prev_randao and preserves block_gas_limit == 0.
    // DIFFICULTY (0x44) -> MSTORE(0); GASLIMIT (0x45) -> MSTORE(32); RETURN(0, 64)
    const london_code = [_]u8{ 0x44, 0x60, 0x00, 0x52, 0x45, 0x60, 0x20, 0x52, 0x60, 0x40, 0x60, 0x00, 0xf3 };
    const r_lon = vm.execute(vm, &ProbeHost.vtable, @ptrCast(&host), .london, &base_msg, &london_code, london_code.len);
    defer if (r_lon.release) |rel| rel(&r_lon);
    try testing.expectEqual(evmc.EvmcStatusCode.success, r_lon.status_code);
    try testing.expectEqual(@as(u8, 0x99), r_lon.output_data.?[31]);
    try testing.expectEqual(@as(u64, 0), std.mem.readInt(u64, r_lon.output_data.?[56..64], .big));

    // 4. Exact EVMC status codes for 0xFE, undefined 0x0C, bad jump, stack underflow, returndatacopy OOB.
    const cases = [_]struct { code: []const u8, expected: evmc.EvmcStatusCode }{
        .{ .code = &.{0xfe}, .expected = .invalid_instruction },
        .{ .code = &.{0x0c}, .expected = .undefined_instruction },
        .{ .code = &.{ 0x60, 0x05, 0x56 }, .expected = .bad_jump_destination },
        .{ .code = &.{0x01}, .expected = .stack_underflow },
        .{ .code = &.{ 0x60, 0x01, 0x5f, 0x5f, 0x3e }, .expected = .invalid_memory_access },
    };
    for (cases) |tc| {
        const r = vm.execute(vm, &ProbeHost.vtable, @ptrCast(&host), .osaka, &base_msg, tc.code.ptr, tc.code.len);
        defer if (r.release) |rel| rel(&r);
        try testing.expectEqual(tc.expected, r.status_code);
        try testing.expectEqual(@as(i64, 0), r.gas_left);
    }

    // 5. Direct host delegation for EXTCODESIZE, EXTCODEHASH, EXTCODECOPY, nested CALL with value, nested CREATE2.
    // EXTCODESIZE(0x77) POP; EXTCODEHASH(0x77) POP; EXTCODECOPY(0x77, 0, 0, 4);
    // CALL(50000, 0x88, value=7, 0, 0, 0, 0) POP; CREATE2(value=0, 0, 0, salt=1) MSTORE(0) RETURN(0, 32)
    const delegate_code = [_]u8{
        0x60, 0x77, 0x3b, 0x50,
        0x60, 0x77, 0x3f, 0x50,
        0x60, 0x04, 0x5f, 0x5f,
        0x60, 0x77, 0x3c, 0x5f,
        0x5f, 0x5f, 0x5f, 0x60,
        0x07, 0x60, 0x88, 0x61,
        0xc3, 0x50, 0xf1, 0x50,
        0x60, 0x01, 0x5f, 0x5f,
        0x5f, 0xf5, 0x5f, 0x52,
        0x60, 0x20, 0x5f, 0xf3,
    };
    const r_del = vm.execute(vm, &ProbeHost.vtable, @ptrCast(&host), .osaka, &base_msg, &delegate_code, delegate_code.len);
    defer if (r_del.release) |rel| rel(&r_del);
    try testing.expectEqual(evmc.EvmcStatusCode.success, r_del.status_code);
    try testing.expect(host.access_account_calls >= 4);
    try testing.expect(host.code_size_calls >= 1);
    try testing.expect(host.code_hash_calls >= 1);
    try testing.expect(host.copy_code_calls >= 1);
    try testing.expectEqual(@as(usize, 2), host.call_count);
    try testing.expectEqual(evmc.EvmcCallKind.create2, host.last_call_kind);
    try testing.expectEqual(@as(i32, 1), host.last_call_depth);
    try testing.expectEqual(@as(u8, 0x7E), r_del.output_data.?[31]);

    // 6. EIP-6780 SELFDESTRUCT on Osaka invokes host.selfdestruct live.
    const sd_code = [_]u8{ 0x60, 0xee, 0xff };
    const r_sd = vm.execute(vm, &ProbeHost.vtable, @ptrCast(&host), .osaka, &base_msg, &sd_code, sd_code.len);
    defer if (r_sd.release) |rel| rel(&r_sd);
    try testing.expectEqual(evmc.EvmcStatusCode.success, r_sd.status_code);
    try testing.expectEqual(@as(usize, 1), host.selfdestruct_calls);
}

fn keccak256Bytes(bytes: []const u8) evmc.EvmcBytes32 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(bytes, &out, .{});
    return .{ .bytes = out };
}

test "EVMC v12 E2E: EIP-7702 delegation, re-delegation, DELEGATECALL, and verify_code_hash mismatch rejection" {
    const vm = evmc.evmc_create_guillotine() orelse return error.OutOfMemory;
    defer vm.destroy(vm);
    const set = vm.set_option orelse return error.MissingSetOption;

    // Two distinct >1 KiB delegate implementations that return distinct words (0x11 vs 0x22)
    // and write ADDRESS into storage slot 0.
    var delegate_a: [1200]u8 = @splat(0x00);
    var delegate_b: [1200]u8 = @splat(0x00);
    // ADDRESS -> PUSH0 -> SSTORE -> PUSH1 val -> PUSH0 -> MSTORE -> PUSH1 32 -> PUSH0 -> RETURN
    const prog_a = [_]u8{ 0x30, 0x5f, 0x55, 0x60, 0x11, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 };
    const prog_b = [_]u8{ 0x30, 0x5f, 0x55, 0x60, 0x22, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 };
    @memcpy(delegate_a[0..prog_a.len], &prog_a);
    @memcpy(delegate_b[0..prog_b.len], &prog_b);
    // Shared header/trailer padding; differ also at unsampled interior offset 211.
    delegate_a[211] = 0xAA;
    delegate_b[211] = 0xBB;

    const eoa_addr: [20]u8 = @as([19]u8, @splat(0)) ++ [_]u8{0x70};
    const del_a_addr: [20]u8 = @as([19]u8, @splat(0)) ++ [_]u8{0x71};
    const del_b_addr: [20]u8 = @as([19]u8, @splat(0)) ++ [_]u8{0x72};
    const caller_addr: [20]u8 = @as([19]u8, @splat(0)) ++ [_]u8{0x79};

    const DelegatingHost = struct {
        vm: *evmc.EvmcVm,
        storage: std.AutoHashMap(MockHost.SlotKey, evmc.EvmcBytes32),
        active_delegate: [20]u8,
        delegate_a_code: []const u8,
        delegate_b_code: []const u8,
        use_hashed: bool = false,
        pass_wrong_authority_hash: bool = false,
        warm_addrs: std.AutoHashMap([20]u8, void),
        call_count: usize = 0,

        fn fromCtx(ctx: ?*evmc.EvmcHostContext) *@This() {
            return @ptrCast(@alignCast(ctx.?));
        }
        fn designatorBytes(self: *const @This()) [23]u8 {
            return [_]u8{ 0xef, 0x01, 0x00 } ++ self.active_delegate;
        }
        fn codeFor(self: *const @This(), addr: [20]u8) ?[]const u8 {
            if (std.mem.eql(u8, &addr, &del_a_addr)) return self.delegate_a_code;
            if (std.mem.eql(u8, &addr, &del_b_addr)) return self.delegate_b_code;
            return null;
        }
        fn accountExists(_: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress) callconv(.c) bool {
            return true;
        }
        fn getStorage(ctx: ?*evmc.EvmcHostContext, addr: *const evmc.EvmcAddress, key: *const evmc.EvmcBytes32) callconv(.c) evmc.EvmcBytes32 {
            return fromCtx(ctx).storage.get(.{ .addr = addr.bytes, .key = key.bytes }) orelse .{ .bytes = @splat(0) };
        }
        fn setStorage(ctx: ?*evmc.EvmcHostContext, addr: *const evmc.EvmcAddress, key: *const evmc.EvmcBytes32, val: *const evmc.EvmcBytes32) callconv(.c) evmc.EvmcStorageStatus {
            fromCtx(ctx).storage.put(.{ .addr = addr.bytes, .key = key.bytes }, val.*) catch return .assigned;
            return .modified;
        }
        fn getBalance(_: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress) callconv(.c) evmc.EvmcBytes32 {
            return .{ .bytes = @splat(0) };
        }
        fn getCodeSize(ctx: ?*evmc.EvmcHostContext, addr: *const evmc.EvmcAddress) callconv(.c) usize {
            const self = fromCtx(ctx);
            if (std.mem.eql(u8, &addr.bytes, &eoa_addr)) return 23;
            if (self.codeFor(addr.bytes)) |c| return c.len;
            return 0;
        }
        fn getCodeHash(ctx: ?*evmc.EvmcHostContext, addr: *const evmc.EvmcAddress) callconv(.c) evmc.EvmcBytes32 {
            const self = fromCtx(ctx);
            if (std.mem.eql(u8, &addr.bytes, &eoa_addr)) {
                const d = self.designatorBytes();
                return keccak256Bytes(&d);
            }
            if (self.codeFor(addr.bytes)) |c| return keccak256Bytes(c);
            return .{ .bytes = @splat(0) };
        }
        fn copyCode(ctx: ?*evmc.EvmcHostContext, addr: *const evmc.EvmcAddress, off: usize, out: [*]u8, sz: usize) callconv(.c) usize {
            const self = fromCtx(ctx);
            if (std.mem.eql(u8, &addr.bytes, &eoa_addr)) {
                const d = self.designatorBytes();
                if (off >= d.len) return 0;
                const n = @min(sz, d.len - off);
                @memcpy(out[0..n], d[off .. off + n]);
                return n;
            }
            if (self.codeFor(addr.bytes)) |c| {
                if (off >= c.len) return 0;
                const n = @min(sz, c.len - off);
                @memcpy(out[0..n], c[off .. off + n]);
                return n;
            }
            return 0;
        }
        fn accessAccount(ctx: ?*evmc.EvmcHostContext, addr: *const evmc.EvmcAddress) callconv(.c) evmc.EvmcAccessStatus {
            const self = fromCtx(ctx);
            const gop = self.warm_addrs.getOrPut(addr.bytes) catch return .cold;
            return if (gop.found_existing) .warm else .cold;
        }
        fn call(ctx: ?*evmc.EvmcHostContext, msg: *const evmc.EvmcMessage) callconv(.c) evmc.EvmcResult {
            const self = fromCtx(ctx);
            self.call_count += 1;
            const target_code = if (std.mem.eql(u8, &msg.code_address.bytes, &eoa_addr))
                (self.codeFor(self.active_delegate) orelse &.{})
            else
                (self.codeFor(msg.code_address.bytes) orelse &.{});
            if (self.use_hashed) {
                const h = if (self.pass_wrong_authority_hash) blk: {
                    const d = self.designatorBytes();
                    break :blk keccak256Bytes(&d);
                } else keccak256Bytes(target_code);
                return evmc.guillotine_evmc_execute_with_code_hash(
                    self.vm,
                    &vtable,
                    ctx,
                    .osaka,
                    msg,
                    target_code.ptr,
                    target_code.len,
                    &h,
                );
            }
            return self.vm.execute(self.vm, &vtable, ctx, .osaka, msg, target_code.ptr, target_code.len);
        }

        const vtable = evmc.EvmcHostInterface{
            .account_exists = accountExists,
            .get_storage = getStorage,
            .set_storage = setStorage,
            .get_balance = getBalance,
            .get_code_size = getCodeSize,
            .get_code_hash = getCodeHash,
            .copy_code = copyCode,
            .selfdestruct = MockHost.selfdestruct,
            .call = call,
            .get_tx_context = MockHost.getTxContext,
            .get_block_hash = MockHost.getBlockHash,
            .emit_log = MockHost.emitLog,
            .access_account = accessAccount,
            .access_storage = MockHost.accessStorage,
            .get_transient_storage = MockHost.getTransient,
            .set_transient_storage = MockHost.setTransient,
        };
    };

    // Caller executes CALL(gas=100000, addr=0x70, val=0, 0, 0, 0, 32) and returns the 32-byte result.
    const caller_call = [_]u8{
        0x60, 0x20, 0x5f, 0x5f, 0x5f, 0x5f, 0x60, 0x70, 0x62, 0x01, 0x86, 0xa0, 0xf1,
        0x50, 0x60, 0x20, 0x5f, 0xf3,
    };
    // Caller executes DELEGATECALL(gas=100000, addr=0x70, 0, 0, 0, 32) and returns the 32-byte result.
    const caller_delegatecall = [_]u8{
        0x60, 0x20, 0x5f, 0x5f, 0x5f, 0x60, 0x70, 0x62, 0x01, 0x86, 0xa0, 0xf4,
        0x50, 0x60, 0x20, 0x5f, 0xf3,
    };

    const root_msg = evmc.EvmcMessage{
        .kind = .call,
        .flags = 0,
        .depth = 0,
        .gas = 400_000,
        .recipient = .{ .bytes = caller_addr },
        .sender = .{ .bytes = @splat(0) },
        .input_data = null,
        .input_size = 0,
        .value = .{ .bytes = @splat(0) },
        .create2_salt = .{ .bytes = @splat(0) },
        .code_address = .{ .bytes = caller_addr },
        .code = null,
        .code_size = 0,
    };

    var gas_standard_a: i64 = 0;
    var gas_standard_b: i64 = 0;
    for ([_]bool{ false, true }) |use_hashed| {
        var host = DelegatingHost{
            .vm = vm,
            .storage = std.AutoHashMap(MockHost.SlotKey, evmc.EvmcBytes32).init(testing.allocator),
            .active_delegate = del_a_addr,
            .delegate_a_code = &delegate_a,
            .delegate_b_code = &delegate_b,
            .use_hashed = use_hashed,
            .warm_addrs = std.AutoHashMap([20]u8, void).init(testing.allocator),
        };
        defer host.storage.deinit();
        defer host.warm_addrs.deinit();

        const caller_hash = keccak256Bytes(&caller_call);
        const r_a = if (use_hashed)
            evmc.guillotine_evmc_execute_with_code_hash(vm, &DelegatingHost.vtable, @ptrCast(&host), .osaka, &root_msg, &caller_call, caller_call.len, &caller_hash)
        else
            vm.execute(vm, &DelegatingHost.vtable, @ptrCast(&host), .osaka, &root_msg, &caller_call, caller_call.len);
        defer if (r_a.release) |rel| rel(&r_a);
        try testing.expectEqual(evmc.EvmcStatusCode.success, r_a.status_code);
        try testing.expectEqual(@as(u8, 0x11), r_a.output_data.?[31]);
        try testing.expectEqual(@as(u8, 0x70), host.storage.get(.{ .addr = eoa_addr, .key = @splat(0) }).?.bytes[31]);

        // Re-delegate the SAME EOA address 0x70 to delegate B (same address, new code!).
        host.active_delegate = del_b_addr;
        const r_b = if (use_hashed)
            evmc.guillotine_evmc_execute_with_code_hash(vm, &DelegatingHost.vtable, @ptrCast(&host), .osaka, &root_msg, &caller_call, caller_call.len, &caller_hash)
        else
            vm.execute(vm, &DelegatingHost.vtable, @ptrCast(&host), .osaka, &root_msg, &caller_call, caller_call.len);
        defer if (r_b.release) |rel| rel(&r_b);
        try testing.expectEqual(evmc.EvmcStatusCode.success, r_b.status_code);
        try testing.expectEqual(@as(u8, 0x22), r_b.output_data.?[31]);

        // DELEGATECALL into delegated EOA 0x70 executes delegate B in caller_addr (0x79) storage!
        const dc_hash = keccak256Bytes(&caller_delegatecall);
        const r_dc = if (use_hashed)
            evmc.guillotine_evmc_execute_with_code_hash(vm, &DelegatingHost.vtable, @ptrCast(&host), .osaka, &root_msg, &caller_delegatecall, caller_delegatecall.len, &dc_hash)
        else
            vm.execute(vm, &DelegatingHost.vtable, @ptrCast(&host), .osaka, &root_msg, &caller_delegatecall, caller_delegatecall.len);
        defer if (r_dc.release) |rel| rel(&r_dc);
        try testing.expectEqual(evmc.EvmcStatusCode.success, r_dc.status_code);
        try testing.expectEqual(@as(u8, 0x22), r_dc.output_data.?[31]);
        try testing.expectEqual(@as(u8, 0x79), host.storage.get(.{ .addr = caller_addr, .key = @splat(0) }).?.bytes[31]);

        if (!use_hashed) {
            gas_standard_a = r_a.gas_left;
            gas_standard_b = r_b.gas_left;
        } else {
            try testing.expectEqual(gas_standard_a, r_a.gas_left);
            try testing.expectEqual(gas_standard_b, r_b.gas_left);
        }
    }

    // With verify_code_hash=1, mistakenly passing the EOA's 23-byte designator hash for
    // the delegate bytecode must fail closed inside the nested call.
    try testing.expectEqual(evmc.EvmcSetOptionResult.success, set(vm, "verify_code_hash", "1"));
    defer _ = set(vm, "verify_code_hash", "0");
    var bad_host = DelegatingHost{
        .vm = vm,
        .storage = std.AutoHashMap(MockHost.SlotKey, evmc.EvmcBytes32).init(testing.allocator),
        .active_delegate = del_a_addr,
        .delegate_a_code = &delegate_a,
        .delegate_b_code = &delegate_b,
        .use_hashed = true,
        .pass_wrong_authority_hash = true,
        .warm_addrs = std.AutoHashMap([20]u8, void).init(testing.allocator),
    };
    defer bad_host.storage.deinit();
    defer bad_host.warm_addrs.deinit();
    const caller_hash = keccak256Bytes(&caller_call);
    const r_rejected = evmc.guillotine_evmc_execute_with_code_hash(
        vm,
        &DelegatingHost.vtable,
        @ptrCast(&bad_host),
        .osaka,
        &root_msg,
        &caller_call,
        caller_call.len,
        &caller_hash,
    );
    defer if (r_rejected.release) |rel| rel(&r_rejected);
    try testing.expectEqual(evmc.EvmcStatusCode.internal_error, r_rejected.status_code);
}

test "EVMC v12 E2E: CREATE/CREATE2 ignore supplied code_hash even under verify_code_hash=1" {
    const vm = evmc.evmc_create_guillotine() orelse return error.OutOfMemory;
    defer vm.destroy(vm);
    const set = vm.set_option orelse return error.MissingSetOption;
    try testing.expectEqual(evmc.EvmcSetOptionResult.success, set(vm, "verify_code_hash", "1"));
    defer _ = set(vm, "verify_code_hash", "0");

    const initcode = [_]u8{ 0x61, 0x60, 0x00, 0x5f, 0x52, 0x60, 0x02, 0x60, 0x1e, 0xf3 };
    const bogus_hash = evmc.EvmcBytes32{ .bytes = @splat(0xab) };
    var recipient: evmc.EvmcAddress = .{ .bytes = @splat(0) };
    recipient.bytes[19] = 0xcd;

    for ([_]evmc.EvmcCallKind{ .create, .create2 }) |kind| {
        const msg = evmc.EvmcMessage{
            .kind = kind,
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
        const r = evmc.guillotine_evmc_execute_with_code_hash(vm, null, null, .osaka, &msg, &initcode, initcode.len, &bogus_hash);
        defer if (r.release) |rel| rel(&r);
        try testing.expectEqual(evmc.EvmcStatusCode.success, r.status_code);
        try testing.expectEqual(@as(usize, 2), r.output_size);
        try testing.expectEqualSlices(u8, &.{ 0x60, 0x00 }, r.output_data.?[0..2]);
        try testing.expectEqual(@as(i64, 100_000 - 17 - 400), r.gas_left);
    }
}

test "EVMC v12 E2E: deep reentrancy, cross-fork/fusion isolation, rollback, in-place byte mutation, and concurrency" {
    const vm = evmc.evmc_create_guillotine() orelse return error.OutOfMemory;
    defer vm.destroy(vm);

    // 1. In-place mutation of a >1 KiB buffer at the exact same address & pointer,
    //    including an interior byte outside the 4-window fingerprint.
    var mutable_code: [1500]u8 = @splat(0x00);
    // PUSH1 0x01, PUSH0, MSTORE, PUSH1 32, PUSH0, RETURN (10 bytes), plus reachable JUMPDEST at offset 300.
    // Let's jump to PC 300 where the returned constant lives (outside 0..32, q1=489..521, q2=978..1010, 1468..1500)!
    const stub = [_]u8{ 0x61, 0x01, 0x2c, 0x56 }; // PUSH2 300; JUMP
    @memcpy(mutable_code[0..stub.len], &stub);
    const tail_prog = [_]u8{ 0x5b, 0x60, 0x33, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 }; // JUMPDEST; PUSH1 0x33; MSTORE(0); RETURN(0,32)
    @memcpy(mutable_code[300 .. 300 + tail_prog.len], &tail_prog);

    var host = MockHost.init(testing.allocator);
    defer host.deinit();
    var recipient: evmc.EvmcAddress = .{ .bytes = @splat(0) };
    recipient.bytes[19] = 0xe5;
    const base_msg = evmc.EvmcMessage{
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
    const r_m1 = vm.execute(vm, &MockHost.vtable, @ptrCast(&host), .osaka, &base_msg, &mutable_code, mutable_code.len);
    defer if (r_m1.release) |rel| rel(&r_m1);
    try testing.expectEqual(evmc.EvmcStatusCode.success, r_m1.status_code);
    try testing.expectEqual(@as(u8, 0x33), r_m1.output_data.?[31]);

    // Flip only byte 302 (the PUSH1 immediate at an unsampled interior offset!).
    mutable_code[302] = 0x77;
    const r_m2 = vm.execute(vm, &MockHost.vtable, @ptrCast(&host), .osaka, &base_msg, &mutable_code, mutable_code.len);
    defer if (r_m2.release) |rel| rel(&r_m2);
    try testing.expectEqual(evmc.EvmcStatusCode.success, r_m2.status_code);
    try testing.expectEqual(@as(u8, 0x77), r_m2.output_data.?[31]);
    try testing.expectEqual(r_m1.gas_left, r_m2.gas_left);

    // 2. Deep synchronous reentrancy (depth 0..10 > scratch pool cap 8), rollback on child revert,
    //    and cross-fork/cross-fusion nested reentry on the SAME evmc_vm!
    const ReentrantHost = struct {
        vm: *evmc.EvmcVm,
        storage: std.AutoHashMap(MockHost.SlotKey, evmc.EvmcBytes32),
        code: []const u8,
        max_depth_seen: i32 = 0,
        switch_fork_at_depth: i32 = -1,
        toggle_fusion_at_depth: i32 = -1,

        fn fromCtx(ctx: ?*evmc.EvmcHostContext) *@This() {
            return @ptrCast(@alignCast(ctx.?));
        }
        fn getStorage(ctx: ?*evmc.EvmcHostContext, addr: *const evmc.EvmcAddress, key: *const evmc.EvmcBytes32) callconv(.c) evmc.EvmcBytes32 {
            return fromCtx(ctx).storage.get(.{ .addr = addr.bytes, .key = key.bytes }) orelse .{ .bytes = @splat(0) };
        }
        fn setStorage(ctx: ?*evmc.EvmcHostContext, addr: *const evmc.EvmcAddress, key: *const evmc.EvmcBytes32, val: *const evmc.EvmcBytes32) callconv(.c) evmc.EvmcStorageStatus {
            fromCtx(ctx).storage.put(.{ .addr = addr.bytes, .key = key.bytes }, val.*) catch return .assigned;
            return .modified;
        }
        fn call(ctx: ?*evmc.EvmcHostContext, msg: *const evmc.EvmcMessage) callconv(.c) evmc.EvmcResult {
            const self = fromCtx(ctx);
            if (msg.depth > self.max_depth_seen) self.max_depth_seen = msg.depth;
            const rev: evmc.EvmcRevision = if (msg.depth == self.switch_fork_at_depth) .london else .osaka;
            const toggled = msg.depth == self.toggle_fusion_at_depth;
            if (toggled) _ = self.vm.set_option.?(self.vm, "fusion", "0");
            defer if (toggled) {
                _ = self.vm.set_option.?(self.vm, "fusion", "1");
            };
            return self.vm.execute(self.vm, &vtable, ctx, rev, msg, self.code.ptr, self.code.len);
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
            .call = call,
            .get_tx_context = MockHost.getTxContext,
            .get_block_hash = MockHost.getBlockHash,
            .emit_log = MockHost.emitLog,
            .access_account = MockHost.accessAccount,
            .access_storage = MockHost.accessStorage,
            .get_transient_storage = MockHost.getTransient,
            .set_transient_storage = MockHost.setTransient,
        };
    };

    // Compatible with London+ (uses PUSH1 0 instead of PUSH0):
    // If CALLDATALOAD(0) == 0 -> write slot 0 = 0x99; if CALLDATALOAD(32) != 0 -> REVERT; else return 1.
    // Else -> recurse with (n-1, revert_flag) and return child_ret + ok.
    const rec_exact = [_]u8{
        0x60, 0x00, 0x35, // 0x00: n
        0x80, 0x60, 0x22, 0x57, // 0x03: if n != 0 goto 0x22
        0x60, 0x99, 0x60, 0x00, 0x55, // 0x07: SSTORE(0, 0x99)
        0x60, 0x20, 0x35, 0x60, 0x1c, 0x57, // 0x0c: if flag != 0 goto 0x1c
        0x60, 0x01, 0x60, 0x00, 0x52, // 0x12: MSTORE(0, 1)
        0x60, 0x20, 0x60, 0x00, 0xf3, // 0x17: RETURN(0, 32)
        0x5b, 0x60, 0x00, 0x60, 0x00, 0xfd, // 0x1c: JUMPDEST; REVERT(0, 0)
        0x5b, // 0x22: JUMPDEST (n > 0)
        0x60, 0x01, 0x90, 0x03, // 0x23: n - 1
        0x60, 0x00, 0x52, // 0x27: MSTORE(0, n - 1)
        0x60, 0x20, 0x35, 0x60, 0x20, 0x52, // 0x2a: MSTORE(32, flag)
        0x60, 0x20, 0x60, 0x40, // 0x30: retSize=32, retOff=64
        0x60, 0x40, 0x60, 0x00, // 0x34: argSize=64, argOff=0
        0x60, 0x00, 0x60, 0xe5, // 0x38: value=0, addr=0xe5
        0x62, 0x01, 0x86, 0xa0, // 0x3c: gas=100000
        0xf1, // 0x40: CALL -> [ok]
        0x60, 0x40, 0x51, 0x01, // 0x41: MLOAD(64) + ok
        0x60, 0x00, 0x52, // 0x45: MSTORE(0, sum)
        0x60, 0x20, 0x60, 0x00, 0xf3, // 0x48: RETURN(0, 32)
    };

    var rhost = ReentrantHost{
        .vm = vm,
        .storage = std.AutoHashMap(MockHost.SlotKey, evmc.EvmcBytes32).init(testing.allocator),
        .code = &rec_exact,
        .switch_fork_at_depth = 3,
        .toggle_fusion_at_depth = 5,
    };
    defer rhost.storage.deinit();

    var cd: [64]u8 = @splat(0);
    cd[31] = 10; // depth 0..10 (11 nested frames > 8 scratch pool cap)
    var rmsg = base_msg;
    rmsg.gas = 1_000_000;
    rmsg.input_data = &cd;
    rmsg.input_size = cd.len;
    const r_rec = vm.execute(vm, &ReentrantHost.vtable, @ptrCast(&rhost), .osaka, &rmsg, &rec_exact, rec_exact.len);
    defer if (r_rec.release) |rel| rel(&r_rec);
    try testing.expectEqual(evmc.EvmcStatusCode.success, r_rec.status_code);
    try testing.expectEqual(@as(i32, 10), rhost.max_depth_seen);
    try testing.expectEqual(@as(u8, 11), r_rec.output_data.?[31]);
    try testing.expectEqual(@as(u8, 0x99), rhost.storage.get(.{ .addr = recipient.bytes, .key = @splat(0) }).?.bytes[31]);

    // Now set revert_flag = 1 at leaf depth 10: leaf SSTORE(0, 0x99) must roll back!
    rhost.storage.clearRetainingCapacity();
    cd[63] = 1;
    const r_rev = vm.execute(vm, &ReentrantHost.vtable, @ptrCast(&rhost), .osaka, &rmsg, &rec_exact, rec_exact.len);
    defer if (r_rev.release) |rel| rel(&r_rev);
    try testing.expectEqual(evmc.EvmcStatusCode.success, r_rev.status_code);
    const rolled = rhost.storage.get(.{ .addr = recipient.bytes, .key = @splat(0) });
    try testing.expect(rolled == null or rolled.?.bytes[31] == 0);

    // 3. Concurrent multi-thread execution on the SAME evmc_vm instance (contending threads safely isolate).
    var failed = std.atomic.Value(bool).init(false);
    const Worker = struct {
        fn run(shared_vm: *evmc.EvmcVm, id: u8, err_flag: *std.atomic.Value(bool)) void {
            var code_buf: [256]u8 = @splat(0x00);
            const body = [_]u8{ 0x60, id, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 };
            @memcpy(code_buf[0..body.len], &body);
            var rec: evmc.EvmcAddress = .{ .bytes = @splat(0) };
            rec.bytes[19] = id;
            const m = evmc.EvmcMessage{
                .kind = .call,
                .flags = 0,
                .depth = 0,
                .gas = 100_000,
                .recipient = rec,
                .sender = .{ .bytes = @splat(0) },
                .input_data = null,
                .input_size = 0,
                .value = .{ .bytes = @splat(0) },
                .create2_salt = .{ .bytes = @splat(0) },
                .code_address = rec,
                .code = null,
                .code_size = 0,
            };
            const h = keccak256Bytes(&code_buf);
            for (0..64) |iter| {
                const res = if ((iter & 1) == 0)
                    shared_vm.execute(shared_vm, null, null, .osaka, &m, &code_buf, code_buf.len)
                else
                    evmc.guillotine_evmc_execute_with_code_hash(shared_vm, null, null, .osaka, &m, &code_buf, code_buf.len, &h);
                defer if (res.release) |rel| rel(&res);
                if (res.status_code != .success or res.output_size != 32 or res.output_data.?[31] != id) {
                    err_flag.store(true, .release);
                    return;
                }
            }
        }
    };
    var threads: [4]std.Thread = undefined;
    for (&threads, 0..) |*t, idx| {
        t.* = try std.Thread.spawn(.{}, Worker.run, .{ vm, @as(u8, @intCast(0x40 + idx)), &failed });
    }
    for (&threads) |*t| t.join();
    try testing.expect(!failed.load(.acquire));
}

test "EVMC v12 E2E: host digest consistency across address/code swaps, stale host get_code_hash, and cross-host scratch reuse" {
    const vm = evmc.evmc_create_guillotine() orelse return error.OutOfMemory;
    defer vm.destroy(vm);
    const set = vm.set_option orelse return error.MissingSetOption;

    // 1536-byte program that jumps to offset 300 (outside 0..32, q1=501..533, q2=1002..1034, 1504..1536):
    //   MSTORE(0, <tag byte at offset 302>);
    //   MSTORE(32, EXTCODEHASH(ADDRESS));
    //   MSTORE(64, SLOAD(0));
    //   RETURN(0, 96);
    var shared_buf: [1536]u8 = @splat(0x00);
    const jump_hdr = [_]u8{ 0x61, 0x01, 0x2c, 0x56 }; // PUSH2 300; JUMP
    @memcpy(shared_buf[0..jump_hdr.len], &jump_hdr);
    const body = [_]u8{
        0x5b, // 300: JUMPDEST
        0x60, 0x11, // 301..302: PUSH1 <tag>
        0x5f, 0x52, // MSTORE(0, tag)
        0x30, 0x3f, // ADDRESS; EXTCODEHASH
        0x60, 0x20, 0x52, // MSTORE(32, extcodehash)
        0x5f, 0x54, // SLOAD(0)
        0x60, 0x40, 0x52, // MSTORE(64, sload(0))
        0x60, 0x60, 0x5f, 0xf3, // RETURN(0, 96)
    };
    @memcpy(shared_buf[300 .. 300 + body.len], &body);

    const hash_alpha = keccak256Bytes(&shared_buf);
    var buf_beta = shared_buf;
    buf_beta[302] = 0x22;
    const hash_beta = keccak256Bytes(&buf_beta);
    try testing.expect(!std.mem.eql(u8, &hash_alpha.bytes, &hash_beta.bytes));

    const SwapHost = struct {
        hash_a: evmc.EvmcBytes32,
        hash_b: evmc.EvmcBytes32,
        slot0_a: evmc.EvmcBytes32 = .{ .bytes = @splat(0) },
        slot0_b: evmc.EvmcBytes32 = .{ .bytes = @splat(0) },

        const addr_a: [20]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xaa };
        const addr_b: [20]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xbb };

        fn fromCtx(ctx: ?*evmc.EvmcHostContext) *@This() {
            return @ptrCast(@alignCast(ctx.?));
        }
        fn accountExists(_: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress) callconv(.c) bool {
            return true;
        }
        fn getStorage(ctx: ?*evmc.EvmcHostContext, addr: *const evmc.EvmcAddress, _: *const evmc.EvmcBytes32) callconv(.c) evmc.EvmcBytes32 {
            const self = fromCtx(ctx);
            if (std.mem.eql(u8, &addr.bytes, &addr_a)) return self.slot0_a;
            if (std.mem.eql(u8, &addr.bytes, &addr_b)) return self.slot0_b;
            return .{ .bytes = @splat(0) };
        }
        fn setStorage(ctx: ?*evmc.EvmcHostContext, addr: *const evmc.EvmcAddress, _: *const evmc.EvmcBytes32, val: *const evmc.EvmcBytes32) callconv(.c) evmc.EvmcStorageStatus {
            const self = fromCtx(ctx);
            if (std.mem.eql(u8, &addr.bytes, &addr_a)) self.slot0_a = val.*;
            if (std.mem.eql(u8, &addr.bytes, &addr_b)) self.slot0_b = val.*;
            return .modified;
        }
        fn getCodeHash(ctx: ?*evmc.EvmcHostContext, addr: *const evmc.EvmcAddress) callconv(.c) evmc.EvmcBytes32 {
            const self = fromCtx(ctx);
            if (std.mem.eql(u8, &addr.bytes, &addr_a)) return self.hash_a;
            if (std.mem.eql(u8, &addr.bytes, &addr_b)) return self.hash_b;
            return .{ .bytes = @splat(0) };
        }
        fn getCodeSize(_: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress) callconv(.c) usize {
            return 1536;
        }

        const vtable = evmc.EvmcHostInterface{
            .account_exists = accountExists,
            .get_storage = getStorage,
            .set_storage = setStorage,
            .get_balance = MockHost.getBalance,
            .get_code_size = getCodeSize,
            .get_code_hash = getCodeHash,
            .copy_code = MockHost.copyCode,
            .selfdestruct = MockHost.selfdestruct,
            .call = MockHost.call,
            .get_tx_context = MockHost.getTxContext,
            .get_block_hash = MockHost.getBlockHash,
            .emit_log = MockHost.emitLog,
            .access_account = MockHost.accessAccount,
            .access_storage = MockHost.accessStorage,
            .get_transient_storage = MockHost.getTransient,
            .set_transient_storage = MockHost.setTransient,
        };
    };

    var host1 = SwapHost{ .hash_a = hash_alpha, .hash_b = hash_beta };
    host1.slot0_a.bytes[31] = 0xa1;
    host1.slot0_b.bytes[31] = 0xb1;

    var msg = evmc.EvmcMessage{
        .kind = .call,
        .flags = 0,
        .depth = 0,
        .gas = 200_000,
        .recipient = .{ .bytes = SwapHost.addr_a },
        .sender = .{ .bytes = @splat(0) },
        .input_data = null,
        .input_size = 0,
        .value = .{ .bytes = @splat(0) },
        .create2_salt = .{ .bytes = @splat(0) },
        .code_address = .{ .bytes = SwapHost.addr_a },
        .code = null,
        .code_size = 0,
    };

    // Warm both CodeDigestCache and DispatchCache on addr_a -> code_alpha.
    var baseline_gas: i64 = 0;
    for (0..3) |_| {
        const r = vm.execute(vm, &SwapHost.vtable, @ptrCast(&host1), .osaka, &msg, &shared_buf, shared_buf.len);
        defer if (r.release) |rel| rel(&r);
        try testing.expectEqual(evmc.EvmcStatusCode.success, r.status_code);
        try testing.expectEqual(@as(usize, 96), r.output_size);
        try testing.expectEqual(@as(u8, 0x11), r.output_data.?[31]);
        try testing.expectEqualSlices(u8, &hash_alpha.bytes, r.output_data.?[32..64]);
        try testing.expectEqual(@as(u8, 0xa1), r.output_data.?[95]);
        baseline_gas = r.gas_left;
    }

    // 1. In-place equal-length swap at the SAME address & pointer while host.get_code_hash
    //    remains STALE (still returns hash_alpha!). vm->execute MUST NOT trust host.get_code_hash.
    shared_buf[302] = 0x22;
    const r_stale = vm.execute(vm, &SwapHost.vtable, @ptrCast(&host1), .osaka, &msg, &shared_buf, shared_buf.len);
    defer if (r_stale.release) |rel| rel(&r_stale);
    try testing.expectEqual(evmc.EvmcStatusCode.success, r_stale.status_code);
    try testing.expectEqual(baseline_gas, r_stale.gas_left);
    try testing.expectEqual(@as(u8, 0x22), r_stale.output_data.?[31]);
    try testing.expectEqualSlices(u8, &hash_alpha.bytes, r_stale.output_data.?[32..64]);

    // 2. Swap host digests across addr_a and addr_b and run DELEGATECALL (recipient=addr_a, code_address=addr_b)
    //    via both standard vm->execute and guillotine_evmc_execute_with_code_hash.
    host1.hash_a = hash_beta;
    host1.hash_b = hash_alpha;
    var dc_msg = msg;
    dc_msg.kind = .delegatecall;
    dc_msg.recipient = .{ .bytes = SwapHost.addr_a };
    dc_msg.code_address = .{ .bytes = SwapHost.addr_b };
    shared_buf[302] = 0x11; // addr_b now holds alpha!
    const r_dc_std = vm.execute(vm, &SwapHost.vtable, @ptrCast(&host1), .osaka, &dc_msg, &shared_buf, shared_buf.len);
    defer if (r_dc_std.release) |rel| rel(&r_dc_std);
    const r_dc_hash = evmc.guillotine_evmc_execute_with_code_hash(
        vm,
        &SwapHost.vtable,
        @ptrCast(&host1),
        .osaka,
        &dc_msg,
        &shared_buf,
        shared_buf.len,
        &hash_alpha,
    );
    defer if (r_dc_hash.release) |rel| rel(&r_dc_hash);
    try testing.expectEqual(evmc.EvmcStatusCode.success, r_dc_std.status_code);
    try testing.expectEqual(r_dc_std.status_code, r_dc_hash.status_code);
    try testing.expectEqual(r_dc_std.gas_left, r_dc_hash.gas_left);
    try testing.expectEqualSlices(u8, r_dc_std.output_data.?[0..96], r_dc_hash.output_data.?[0..96]);
    try testing.expectEqual(@as(u8, 0x11), r_dc_hash.output_data.?[31]);
    // ADDRESS inside DELEGATECALL is recipient (addr_a), whose host hash is now hash_beta.
    try testing.expectEqualSlices(u8, &hash_beta.bytes, r_dc_hash.output_data.?[32..64]);
    try testing.expectEqual(@as(u8, 0xa1), r_dc_hash.output_data.?[95]);

    // 3. Under verify_code_hash=1, passing stale equal-length swap hash_alpha for code_beta
    //    must fail closed with EVMC_REJECTED and full gas_left, even with DispatchCache hot.
    try testing.expectEqual(evmc.EvmcSetOptionResult.success, set(vm, "verify_code_hash", "1"));
    defer _ = set(vm, "verify_code_hash", "0");
    shared_buf[302] = 0x22;
    const r_bad = evmc.guillotine_evmc_execute_with_code_hash(
        vm,
        &SwapHost.vtable,
        @ptrCast(&host1),
        .osaka,
        &msg,
        &shared_buf,
        shared_buf.len,
        &hash_alpha,
    );
    defer if (r_bad.release) |rel| rel(&r_bad);
    try testing.expectEqual(evmc.EvmcStatusCode.rejected, r_bad.status_code);
    try testing.expectEqual(@as(i64, 0), r_bad.gas_left);

    // 4. Cross-host pooled FrameScratch reuse: a completely separate host with distinct storage
    //    and distinct EXTCODEHASH sees zero stale host state from host1.
    var host2 = SwapHost{ .hash_a = hash_alpha, .hash_b = hash_beta };
    host2.slot0_a.bytes[31] = 0xf9;
    const r_h2 = evmc.guillotine_evmc_execute_with_code_hash(
        vm,
        &SwapHost.vtable,
        @ptrCast(&host2),
        .osaka,
        &msg,
        &shared_buf,
        shared_buf.len,
        &hash_beta,
    );
    defer if (r_h2.release) |rel| rel(&r_h2);
    try testing.expectEqual(evmc.EvmcStatusCode.success, r_h2.status_code);
    try testing.expectEqual(@as(u8, 0x22), r_h2.output_data.?[31]);
    try testing.expectEqualSlices(u8, &hash_alpha.bytes, r_h2.output_data.?[32..64]);
    try testing.expectEqual(@as(u8, 0xf9), r_h2.output_data.?[95]);
}

test "EVMC v12 E2E: hosted Tier 2 JIT parity across stateful host ops, static violation, revert rollback, and code swaps" {
    const vm_interp = evmc.evmc_create_guillotine() orelse return error.OutOfMemory;
    defer vm_interp.destroy(vm_interp);
    const vm_jit = evmc.evmc_create_guillotine() orelse return error.OutOfMemory;
    defer vm_jit.destroy(vm_jit);
    const set_jit = vm_jit.set_option orelse return error.MissingSetOption;
    const jit_res = set_jit(vm_jit, "jit", "1");
    if (jit_res == .invalid_value) return; // Target without native JIT backend.
    try testing.expectEqual(evmc.EvmcSetOptionResult.success, jit_res);

    // 512-byte stateful hot contract (size >= 256 so default TierPolicy promotes after 2 calls of >400k self-gas):
    //   1. Burn ~416k self-gas in a 16_000-iteration countdown loop
    //   2. slot0 = SLOAD(0) + 1; SSTORE(0, slot0)
    //   3. TSTORE(1, slot0 + 10); tval = TLOAD(1)
    //   4. LOG1(0, 0, tval)
    //   5. If CALLDATALOAD(0) != 0 -> REVERT(0, 32) (must roll back host SSTORE & TSTORE!)
    //   6. Return (tag << 8) | tval, plus EXTCODEHASH(ADDRESS)
    var code: [512]u8 = @splat(0x00);
    const prog = [_]u8{
        0x61, 0x3e, 0x80, // 00: PUSH2 16000
        0x5b, // 03: JUMPDEST
        0x60, 0x01, 0x90, 0x03, // 04: n - 1
        0x80, 0x60, 0x03, 0x57, // 08: DUP1; PUSH1 3; JUMPI
        0x50, // 0c: POP (0)
        0x5f, 0x54, 0x60, 0x01, 0x01, // 0d: slot0 = SLOAD(0) + 1
        0x80, 0x5f, 0x55, // 12: DUP1; SSTORE(0, slot0)
        0x60, 0x0a, 0x01, // 15: slot0 + 10
        0x60, 0x01, 0x5d, // 18: TSTORE(1, slot0 + 10)
        0x60, 0x01, 0x5c, // 1b: tval = TLOAD(1)
        0x80, 0x5f, 0x5f, 0xa1, // 1e: LOG1(0, 0, topic=tval)
        0x60, 0x11, 0x61, 0x01, 0x00, 0x02, 0x17, // 22: (0x11 * 256) | tval -> tag byte is at offset 0x23!
        0x5f, 0x52, // 29: MSTORE(0, tagged)
        0x30, 0x3f, 0x60, 0x20, 0x52, // 2b: MSTORE(32, EXTCODEHASH(ADDRESS))
        0x5f, 0x35, 0x60, 0x39, 0x57, // 30: if CALLDATALOAD(0) != 0 goto 0x39 (REVERT)
        0x60, 0x40, 0x5f, 0xf3, // 35: RETURN(0, 64)
        0x5b, 0x60, 0x20, 0x5f, 0xfd, // 39: JUMPDEST; REVERT(0, 32)
    };
    @memcpy(code[0..prog.len], &prog);

    var host_i = MockHost.init(testing.allocator);
    defer host_i.deinit();
    var host_j = MockHost.init(testing.allocator);
    defer host_j.deinit();

    var recipient: evmc.EvmcAddress = .{ .bytes = @splat(0) };
    recipient.bytes[19] = 0x91;
    var cd: [32]u8 = @splat(0);
    var msg = evmc.EvmcMessage{
        .kind = .call,
        .flags = 0,
        .depth = 0,
        .gas = 1_500_000,
        .recipient = recipient,
        .sender = .{ .bytes = @splat(0) },
        .input_data = &cd,
        .input_size = cd.len,
        .value = .{ .bytes = @splat(0) },
        .create2_salt = .{ .bytes = @splat(0) },
        .code_address = recipient,
        .code = null,
        .code_size = 0,
    };

    // 4 calls: calls 1-2 interpret and warm self_gas; calls 3-4 execute natively in Tier 2 JIT!
    for (1..5) |step| {
        const ri = vm_interp.execute(vm_interp, &MockHost.vtable, @ptrCast(&host_i), .osaka, &msg, &code, code.len);
        defer if (ri.release) |rel| rel(&ri);
        const rj = vm_jit.execute(vm_jit, &MockHost.vtable, @ptrCast(&host_j), .osaka, &msg, &code, code.len);
        defer if (rj.release) |rel| rel(&rj);
        try testing.expectEqual(evmc.EvmcStatusCode.success, ri.status_code);
        try testing.expectEqual(ri.status_code, rj.status_code);
        try testing.expectEqual(ri.gas_left, rj.gas_left);
        try testing.expectEqual(ri.gas_refund, rj.gas_refund);
        try testing.expectEqual(@as(usize, 64), rj.output_size);
        try testing.expectEqualSlices(u8, ri.output_data.?[0..64], rj.output_data.?[0..64]);
        try testing.expectEqual(@as(u8, 0x11), rj.output_data.?[30]);
        try testing.expectEqual(@as(u8, @intCast(step + 10)), rj.output_data.?[31]);
        try testing.expectEqual(host_i.log_count, host_j.log_count);
        try testing.expectEqual(step, host_j.log_count);
    }

    // Revert call while JIT-compiled: live host SSTORE and TSTORE must roll back identically!
    cd[31] = 1;
    const ri_rev = vm_interp.execute(vm_interp, &MockHost.vtable, @ptrCast(&host_i), .osaka, &msg, &code, code.len);
    defer if (ri_rev.release) |rel| rel(&ri_rev);
    const rj_rev = vm_jit.execute(vm_jit, &MockHost.vtable, @ptrCast(&host_j), .osaka, &msg, &code, code.len);
    defer if (rj_rev.release) |rel| rel(&rj_rev);
    try testing.expectEqual(evmc.EvmcStatusCode.revert, rj_rev.status_code);
    try testing.expectEqual(ri_rev.gas_left, rj_rev.gas_left);
    const slot0_key = MockHost.SlotKey{ .addr = recipient.bytes, .key = @splat(0) };
    try testing.expectEqual(@as(u8, 4), host_j.storage.get(slot0_key).?.bytes[31]);
    try testing.expectEqual(host_i.storage.get(slot0_key).?.bytes[31], host_j.storage.get(slot0_key).?.bytes[31]);

    // Static-mode SSTORE violation while JIT-compiled must return exact EVMC_STATIC_MODE_VIOLATION!
    cd[31] = 0;
    var static_msg = msg;
    static_msg.flags = evmc.EVMC_STATIC;
    const ri_st = vm_interp.execute(vm_interp, &MockHost.vtable, @ptrCast(&host_i), .osaka, &static_msg, &code, code.len);
    defer if (ri_st.release) |rel| rel(&ri_st);
    const rj_st = vm_jit.execute(vm_jit, &MockHost.vtable, @ptrCast(&host_j), .osaka, &static_msg, &code, code.len);
    defer if (rj_st.release) |rel| rel(&rj_st);
    try testing.expectEqual(evmc.EvmcStatusCode.static_mode_violation, rj_st.status_code);
    try testing.expectEqual(ri_st.gas_left, rj_st.gas_left);
    try testing.expectEqual(@as(u8, 4), host_j.storage.get(slot0_key).?.bytes[31]);

    // In-place equal-length code swap at the SAME address & buffer pointer while JIT cache is hot!
    code[0x23] = 0x22;
    const ri_sw = vm_interp.execute(vm_interp, &MockHost.vtable, @ptrCast(&host_i), .osaka, &msg, &code, code.len);
    defer if (ri_sw.release) |rel| rel(&ri_sw);
    const rj_sw = vm_jit.execute(vm_jit, &MockHost.vtable, @ptrCast(&host_j), .osaka, &msg, &code, code.len);
    defer if (rj_sw.release) |rel| rel(&rj_sw);
    try testing.expectEqual(evmc.EvmcStatusCode.success, rj_sw.status_code);
    try testing.expectEqual(ri_sw.gas_left, rj_sw.gas_left);
    try testing.expectEqual(@as(u8, 0x22), rj_sw.output_data.?[30]);
}

test "EVMC lazy get_tx_context skips unused frames, reloads on host mutation, isolates stateless calls, and matches JIT" {
    const EnvHost = struct {
        tx_ctx_calls: usize = 0,
        block_number: i64 = 20_000_000,
        block_timestamp: i64 = 1_750_000_000,
        block_gas_limit: i64 = 30_000_000,
        gas_price_lo: u8 = 7,
        base_fee_lo: u8 = 3,
        blob_base_fee_lo: u8 = 5,
        chain_id_lo: u8 = 1,
        origin_lo: u8 = 0xaa,
        coinbase_lo: u8 = 0xbb,
        randao_lo: u8 = 0xcc,
        blob_hashes: [2]evmc.EvmcBytes32 = .{
            .{ .bytes = [_]u8{0x01} ++ @as([30]u8, @splat(0)) ++ [_]u8{0x77} },
            .{ .bytes = [_]u8{0x01} ++ @as([30]u8, @splat(0)) ++ [_]u8{0x88} },
        },
        nested_vm: ?*evmc.EvmcVm = null,
        nested_code: []const u8 = &.{},

        const Self = @This();
        fn fromCtx(ctx: ?*evmc.EvmcHostContext) *Self {
            return @ptrCast(@alignCast(ctx.?));
        }
        fn accountExists(_: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress) callconv(.c) bool {
            return true;
        }
        fn getStorage(_: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress, _: *const evmc.EvmcBytes32) callconv(.c) evmc.EvmcBytes32 {
            return .{ .bytes = @splat(0) };
        }
        fn setStorage(_: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress, _: *const evmc.EvmcBytes32, _: *const evmc.EvmcBytes32) callconv(.c) evmc.EvmcStorageStatus {
            return .assigned;
        }
        fn getBalance(_: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress) callconv(.c) evmc.EvmcBytes32 {
            return .{ .bytes = @splat(0) };
        }
        fn getCodeSize(ctx: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress) callconv(.c) usize {
            return fromCtx(ctx).nested_code.len;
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
        fn call(ctx: ?*evmc.EvmcHostContext, msg: *const evmc.EvmcMessage) callconv(.c) evmc.EvmcResult {
            const self = fromCtx(ctx);
            const vm = self.nested_vm.?;
            return vm.execute(vm, &vtable, ctx, .osaka, msg, self.nested_code.ptr, self.nested_code.len);
        }
        fn getTxContext(ctx: ?*evmc.EvmcHostContext) callconv(.c) evmc.EvmcTxContext {
            const self = fromCtx(ctx);
            self.tx_ctx_calls += 1;
            var gas_price: evmc.EvmcBytes32 = .{ .bytes = @splat(0) };
            gas_price.bytes[31] = self.gas_price_lo;
            var base_fee: evmc.EvmcBytes32 = .{ .bytes = @splat(0) };
            base_fee.bytes[31] = self.base_fee_lo;
            var blob_fee: evmc.EvmcBytes32 = .{ .bytes = @splat(0) };
            blob_fee.bytes[31] = self.blob_base_fee_lo;
            var chain_id: evmc.EvmcBytes32 = .{ .bytes = @splat(0) };
            chain_id.bytes[31] = self.chain_id_lo;
            var randao: evmc.EvmcBytes32 = .{ .bytes = @splat(0) };
            randao.bytes[31] = self.randao_lo;
            var origin: evmc.EvmcAddress = .{ .bytes = @splat(0) };
            origin.bytes[19] = self.origin_lo;
            var coinbase: evmc.EvmcAddress = .{ .bytes = @splat(0) };
            coinbase.bytes[19] = self.coinbase_lo;
            return .{
                .tx_gas_price = gas_price,
                .tx_origin = origin,
                .block_coinbase = coinbase,
                .block_number = self.block_number,
                .block_timestamp = self.block_timestamp,
                .block_gas_limit = self.block_gas_limit,
                .block_prev_randao = randao,
                .chain_id = chain_id,
                .block_base_fee = base_fee,
                .blob_base_fee = blob_fee,
                .blob_hashes = &self.blob_hashes,
                .blob_hashes_count = self.blob_hashes.len,
                .initcodes = null,
                .initcodes_count = 0,
            };
        }
        fn getBlockHash(_: ?*evmc.EvmcHostContext, n: i64) callconv(.c) evmc.EvmcBytes32 {
            var out: evmc.EvmcBytes32 = .{ .bytes = @splat(0) };
            std.mem.writeInt(u64, out.bytes[24..32], @intCast(n), .big);
            return out;
        }
        fn emitLog(_: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress, _: ?[*]const u8, _: usize, _: ?[*]const evmc.EvmcBytes32, _: usize) callconv(.c) void {}
        fn accessAccount(_: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress) callconv(.c) evmc.EvmcAccessStatus {
            return .warm;
        }
        fn accessStorage(_: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress, _: *const evmc.EvmcBytes32) callconv(.c) evmc.EvmcAccessStatus {
            return .warm;
        }
        fn getTransient(_: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress, _: *const evmc.EvmcBytes32) callconv(.c) evmc.EvmcBytes32 {
            return .{ .bytes = @splat(0) };
        }
        fn setTransient(_: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress, _: *const evmc.EvmcBytes32, _: *const evmc.EvmcBytes32) callconv(.c) void {}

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

    const vm = evmc.evmc_create_guillotine() orelse return error.OutOfMemory;
    defer vm.destroy(vm);
    const set_opt = vm.set_option orelse return error.MissingSetOption;

    // 1) Pure frame reading zero tx/block env fields must trigger 0 get_tx_context calls.
    const pure_code = [_]u8{ 0x60, 0x07, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 };
    var host = EnvHost{ .nested_vm = vm };
    var recipient: evmc.EvmcAddress = .{ .bytes = @splat(0) };
    recipient.bytes[19] = 0xc1;
    var sender: evmc.EvmcAddress = .{ .bytes = @splat(0) };
    sender.bytes[19] = 0x55;
    const msg = evmc.EvmcMessage{
        .kind = .call,
        .flags = 0,
        .depth = 0,
        .gas = 1_500_000,
        .recipient = recipient,
        .sender = sender,
        .input_data = null,
        .input_size = 0,
        .value = .{ .bytes = @splat(0) },
        .create2_salt = .{ .bytes = @splat(0) },
        .code_address = recipient,
        .code = null,
        .code_size = 0,
    };

    const r_pure = vm.execute(vm, &EnvHost.vtable, @ptrCast(&host), .osaka, &msg, &pure_code, pure_code.len);
    defer if (r_pure.release) |rel| rel(&r_pure);
    try testing.expectEqual(evmc.EvmcStatusCode.success, r_pure.status_code);
    try testing.expectEqual(@as(usize, 0), host.tx_ctx_calls);

    // 2) Contract reading ALL 12 block/tx env opcodes (padded >= 256B with loop so JIT also promotes!).
    //    Returns XOR of: ORIGIN, GASPRICE, COINBASE, TIMESTAMP, NUMBER, PREVRANDAO, GASLIMIT,
    //    CHAINID, BASEFEE, BLOBBASEFEE, BLOBHASH(0), BLOCKHASH(NUMBER - 1).
    var env_code: [320]u8 = @splat(0x00);
    const env_prog = [_]u8{
        0x61, 0x3e, 0x80, 0x5b, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x03, 0x57, 0x50,
        0x32, // ORIGIN
        0x3a, 0x18, // ^ GASPRICE
        0x41, 0x18, // ^ COINBASE
        0x42, 0x18, // ^ TIMESTAMP
        0x43, 0x18, // ^ NUMBER
        0x44, 0x18, // ^ PREVRANDAO
        0x45, 0x18, // ^ GASLIMIT
        0x46, 0x18, // ^ CHAINID
        0x48, 0x18, // ^ BASEFEE
        0x4a, 0x18, // ^ BLOBBASEFEE
        0x5f, 0x49, 0x18, // ^ BLOBHASH(0)
        0x60, 0x01, 0x43, 0x03, 0x40, 0x18, // ^ BLOCKHASH(NUMBER - 1)
        0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3,
    };
    @memcpy(env_code[0..env_prog.len], &env_prog);

    const expectedXor = struct {
        fn calc(h: *const EnvHost) u256 {
            const bh0 = std.mem.readInt(u256, &h.blob_hashes[0].bytes, .big);
            const prev_num: u256 = @intCast(h.block_number - 1);
            return @as(u256, h.origin_lo) ^ @as(u256, h.gas_price_lo) ^ @as(u256, h.coinbase_lo) ^
                @as(u256, @intCast(h.block_timestamp)) ^ @as(u256, @intCast(h.block_number)) ^
                @as(u256, h.randao_lo) ^ @as(u256, @intCast(h.block_gas_limit)) ^
                @as(u256, h.chain_id_lo) ^ @as(u256, h.base_fee_lo) ^ @as(u256, h.blob_base_fee_lo) ^
                bh0 ^ prev_num;
        }
    }.calc;

    // Run across both jit=0 and jit=1 (if supported), mutating host tx_context every call.
    const jit_modes = [_][*:0]const u8{ "0", "1" };
    for (jit_modes) |jm| {
        const sr = set_opt(vm, "jit", jm);
        if (sr == .invalid_value) continue;
        for (0..4) |step| {
            host.block_number = 20_000_000 + @as(i64, @intCast(step));
            host.block_timestamp = 1_750_000_000 + @as(i64, @intCast(step * 12));
            host.origin_lo = @intCast(0xa0 + step);
            host.blob_hashes[0].bytes[31] = @intCast(0x70 + step);
            const calls_before = host.tx_ctx_calls;
            const res = vm.execute(vm, &EnvHost.vtable, @ptrCast(&host), .osaka, &msg, &env_code, env_code.len);
            defer if (res.release) |rel| rel(&res);
            try testing.expectEqual(evmc.EvmcStatusCode.success, res.status_code);
            try testing.expectEqual(calls_before + 1, host.tx_ctx_calls);
            const got = std.mem.readInt(u256, res.output_data.?[0..32], .big);
            try testing.expectEqual(expectedXor(&host), got);
        }
    }

    // 3) Stateless (host == null) call immediately after hosted call on same VM must NOT leak
    //    hosted block_number, origin, or blob_hashes!
    const stateless_check = [_]u8{
        0x32, // ORIGIN (must equal msg.sender = 0x55, not hosted 0xa3!)
        0x43, 0x18, // ^ NUMBER (must be 0, not 20_000_003!)
        0x5f, 0x49, 0x18, // ^ BLOBHASH(0) (must be 0, not hosted blob_hash!)
        0x5f, 0x52, 0x60,
        0x20, 0x5f, 0xf3,
    };
    const r_stateless = vm.execute(vm, null, null, .osaka, &msg, &stateless_check, stateless_check.len);
    defer if (r_stateless.release) |rel| rel(&r_stateless);
    try testing.expectEqual(evmc.EvmcStatusCode.success, r_stateless.status_code);
    try testing.expectEqual(@as(u256, 0x55), std.mem.readInt(u256, r_stateless.output_data.?[0..32], .big));

    // 4) Nested evmcInnerCall small (32B inline_return) AND large (96B call_arena) outputs.
    const child_32 = [_]u8{ 0x60, 0x99, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 };
    const child_96 = [_]u8{ 0x60, 0x77, 0x60, 0x40, 0x52, 0x60, 0x60, 0x5f, 0xf3 };
    const parent = [_]u8{
        // CALL(gas=50000, addr=0xc1, val=0, in=0..0, out=0..0); RETURNDATASIZE -> copy -> RETURN
        0x5f, 0x5f, 0x5f, 0x5f, 0x5f, 0x60, 0xc1, 0x61, 0xc3, 0x50, 0xf1, 0x50,
        0x3d, 0x5f, 0x5f, 0x3e, 0x3d, 0x5f, 0xf3,
    };
    host.nested_code = &child_32;
    const r_p32 = vm.execute(vm, &EnvHost.vtable, @ptrCast(&host), .osaka, &msg, &parent, parent.len);
    defer if (r_p32.release) |rel| rel(&r_p32);
    try testing.expectEqual(evmc.EvmcStatusCode.success, r_p32.status_code);
    try testing.expectEqual(@as(usize, 32), r_p32.output_size);
    try testing.expectEqual(@as(u8, 0x99), r_p32.output_data.?[31]);

    host.nested_code = &child_96;
    const r_p96 = vm.execute(vm, &EnvHost.vtable, @ptrCast(&host), .osaka, &msg, &parent, parent.len);
    defer if (r_p96.release) |rel| rel(&r_p96);
    try testing.expectEqual(evmc.EvmcStatusCode.success, r_p96.status_code);
    try testing.expectEqual(@as(usize, 96), r_p96.output_size);
    try testing.expectEqual(@as(u8, 0x77), r_p96.output_data.?[95]);
}

test "EVMC v12 E2E: Tier 2 direct EVMC trampolines match jit=0 on storage, logs, extcode, balance, calls, EIP-7702, static/sentry" {
    const DirectHost = struct {
        vm: *evmc.EvmcVm,
        storage: std.AutoHashMap([52]u8, evmc.EvmcBytes32),
        transient: std.AutoHashMap([52]u8, evmc.EvmcBytes32),
        warm_accts: std.AutoHashMap([20]u8, void),
        warm_slots: std.AutoHashMap([52]u8, void),
        logs: usize = 0,
        log_hash: u64 = 0,
        call_count: usize = 0,
        child_96: []const u8,
        delegate_designator: [23]u8,

        fn sk(addr: [20]u8, key: [32]u8) [52]u8 {
            var out: [52]u8 = undefined;
            @memcpy(out[0..20], &addr);
            @memcpy(out[20..52], &key);
            return out;
        }
        fn fromCtx(ctx: ?*evmc.EvmcHostContext) *@This() {
            return @ptrCast(@alignCast(ctx.?));
        }
        fn accountExists(_: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress) callconv(.c) bool {
            return true;
        }
        fn getStorage(ctx: ?*evmc.EvmcHostContext, addr: *const evmc.EvmcAddress, key: *const evmc.EvmcBytes32) callconv(.c) evmc.EvmcBytes32 {
            return fromCtx(ctx).storage.get(sk(addr.bytes, key.bytes)) orelse .{ .bytes = @splat(0) };
        }
        fn setStorage(ctx: ?*evmc.EvmcHostContext, addr: *const evmc.EvmcAddress, key: *const evmc.EvmcBytes32, val: *const evmc.EvmcBytes32) callconv(.c) evmc.EvmcStorageStatus {
            const self = fromCtx(ctx);
            const k = sk(addr.bytes, key.bytes);
            const prev = self.storage.get(k) orelse evmc.EvmcBytes32{ .bytes = @splat(0) };
            self.storage.put(k, val.*) catch return .assigned;
            if (std.mem.eql(u8, &prev.bytes, &val.bytes)) return .assigned;
            const zero: [32]u8 = @splat(0);
            if (std.mem.eql(u8, &prev.bytes, &zero)) return .added;
            if (std.mem.eql(u8, &val.bytes, &zero)) return .deleted;
            return .modified;
        }
        fn getBalance(_: ?*evmc.EvmcHostContext, addr: *const evmc.EvmcAddress) callconv(.c) evmc.EvmcBytes32 {
            var b: evmc.EvmcBytes32 = .{ .bytes = @splat(0) };
            b.bytes[30] = 0x10;
            b.bytes[31] = addr.bytes[19];
            return b;
        }
        fn getCodeSize(ctx: ?*evmc.EvmcHostContext, addr: *const evmc.EvmcAddress) callconv(.c) usize {
            const self = fromCtx(ctx);
            if (addr.bytes[19] == 0xd7) return self.delegate_designator.len;
            if (addr.bytes[19] == 0xc2) return self.child_96.len;
            return 0;
        }
        fn getCodeHash(_: ?*evmc.EvmcHostContext, addr: *const evmc.EvmcAddress) callconv(.c) evmc.EvmcBytes32 {
            var h: evmc.EvmcBytes32 = .{ .bytes = @splat(0) };
            h.bytes[31] = addr.bytes[19] ^ 0x5a;
            return h;
        }
        fn copyCode(ctx: ?*evmc.EvmcHostContext, addr: *const evmc.EvmcAddress, off: usize, dst: [*]u8, size: usize) callconv(.c) usize {
            const self = fromCtx(ctx);
            const src: []const u8 = if (addr.bytes[19] == 0xd7)
                &self.delegate_designator
            else if (addr.bytes[19] == 0xc2)
                self.child_96
            else
                &.{};
            if (off >= src.len) return 0;
            const n = @min(size, src.len - off);
            @memcpy(dst[0..n], src[off .. off + n]);
            return n;
        }
        fn selfdestruct(_: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress, _: *const evmc.EvmcAddress) callconv(.c) bool {
            return false;
        }
        fn call(ctx: ?*evmc.EvmcHostContext, sub: *const evmc.EvmcMessage) callconv(.c) evmc.EvmcResult {
            const self = fromCtx(ctx);
            self.call_count += 1;
            const code: []const u8 = if (sub.code_address.bytes[19] == 0xc2 or sub.code_address.bytes[19] == 0xd7)
                self.child_96
            else
                &.{};
            return self.vm.execute(self.vm, &vtable, ctx, .osaka, sub, if (code.len > 0) code.ptr else null, code.len);
        }
        fn getTxContext(_: ?*evmc.EvmcHostContext) callconv(.c) evmc.EvmcTxContext {
            return std.mem.zeroes(evmc.EvmcTxContext);
        }
        fn getBlockHash(_: ?*evmc.EvmcHostContext, num: i64) callconv(.c) evmc.EvmcBytes32 {
            var h: evmc.EvmcBytes32 = .{ .bytes = @splat(0) };
            if (num >= 0) std.mem.writeInt(u64, h.bytes[24..32], @intCast(num), .big);
            return h;
        }
        fn emitLog(ctx: ?*evmc.EvmcHostContext, _: *const evmc.EvmcAddress, data: ?[*]const u8, data_len: usize, topics: ?[*]const evmc.EvmcBytes32, n: usize) callconv(.c) void {
            const self = fromCtx(ctx);
            self.logs += 1;
            self.log_hash = self.log_hash *% 131 +% @as(u64, n) *% 17 +% @as(u64, data_len);
            if (data) |p| {
                for (p[0..data_len]) |b| self.log_hash = self.log_hash *% 31 +% b;
            }
            if (topics) |t| {
                for (t[0..n]) |tp| self.log_hash ^= std.mem.readInt(u64, tp.bytes[24..32], .big);
            }
        }
        fn accessAccount(ctx: ?*evmc.EvmcHostContext, addr: *const evmc.EvmcAddress) callconv(.c) evmc.EvmcAccessStatus {
            const self = fromCtx(ctx);
            const gop = self.warm_accts.getOrPut(addr.bytes) catch return .cold;
            return if (gop.found_existing) .warm else .cold;
        }
        fn accessStorage(ctx: ?*evmc.EvmcHostContext, addr: *const evmc.EvmcAddress, key: *const evmc.EvmcBytes32) callconv(.c) evmc.EvmcAccessStatus {
            const self = fromCtx(ctx);
            const gop = self.warm_slots.getOrPut(sk(addr.bytes, key.bytes)) catch return .cold;
            return if (gop.found_existing) .warm else .cold;
        }
        fn getTransient(ctx: ?*evmc.EvmcHostContext, addr: *const evmc.EvmcAddress, key: *const evmc.EvmcBytes32) callconv(.c) evmc.EvmcBytes32 {
            return fromCtx(ctx).transient.get(sk(addr.bytes, key.bytes)) orelse .{ .bytes = @splat(0) };
        }
        fn setTransient(ctx: ?*evmc.EvmcHostContext, addr: *const evmc.EvmcAddress, key: *const evmc.EvmcBytes32, val: *const evmc.EvmcBytes32) callconv(.c) void {
            fromCtx(ctx).transient.put(sk(addr.bytes, key.bytes), val.*) catch {};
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

    // Child returns 96B (>64B inline_return) with CALLVALUE in word 0, and reverts when CALLDATALOAD(0) == 1.
    const child_96 = [_]u8{
        0x34, 0x5f, 0x52, // 0..2: MSTORE(0, CALLVALUE)
        0x60, 0x77, 0x60, 0x40, 0x52, // 3..7: MSTORE(64, 0x77)
        0x5f, 0x35, 0x60, 0x01, 0x14, 0x60, 0x14, 0x57, // 8..15: if calldata[0]==1 goto 0x14 (revert)
        0x60, 0x60, 0x5f, 0xf3, // 16..19: RETURN(0, 96)
        0x5b, 0x60, 0x60, 0x5f, 0xfd, // 20 (0x14): REVERT(0, 96)
    };
    var del_code: [23]u8 = @splat(0);
    del_code[0] = 0xef;
    del_code[1] = 0x01;
    del_code[2] = 0x00;
    del_code[22] = 0xc2;

    // Main contract (>= 300B + loop so Tier 2 JIT promotes cleanly on call #3):
    // Exercises SLOAD, SSTORE (add/modify/delete), TSTORE/TLOAD, LOG0..LOG2, BALANCE, SELFBALANCE,
    // EXTCODESIZE, EXTCODEHASH, EXTCODECOPY (normal + high-offset zero pad),
    // STATICCALL(0xc2), DELEGATECALL(0xd7 EIP-7702!), CALL(0xc2 revert with 96B returndata).
    var main_code: [384]u8 = @splat(0x00);
    const prog = [_]u8{
        // Countdown 16000 iters (~416k self-gas/call -> promotes to Tier 2 JIT on call #3)
        0x61, 0x3e, 0x80, 0x5b, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x03, 0x57, 0x50,
        // SLOAD(1) -> SSTORE(1, v+5) -> SSTORE(2, 9) -> SSTORE(2, 0) [refund!]
        0x60, 0x01, 0x54, 0x60, 0x05, 0x01, 0x60, 0x01, 0x55, 0x60, 0x09, 0x60, 0x02,
        0x55, 0x5f, 0x60, 0x02, 0x55,
        // TSTORE(3, 0xaa) -> TLOAD(3)
        0x60, 0xaa, 0x60, 0x03, 0x5d, 0x60, 0x03, 0x5c,
        // + BALANCE(0xc2) + SELFBALANCE + EXTCODESIZE(0xc2) + EXTCODEHASH(0xc2)
        0x60, 0xc2, 0x31, 0x01, 0x47, 0x01, 0x60, 0xc2, 0x3b, 0x01, 0x60, 0xc2, 0x3f,
        0x18,
        0x5f, 0x52, // MSTORE(0, acc)
        // EXTCODECOPY(0xc2, dest=32, off=0, len=16) & EXTCODECOPY(0xc2, dest=48, off=999, len=16)
        0x60, 0x10,
        0x5f, 0x60,
        0x20, 0x60,
        0xc2, 0x3c,
        0x60, 0x10,
        0x61, 0x03,
        0xe7, 0x60,
        0x30, 0x60,
        0xc2, 0x3c,
        // LOG0(0, 32), LOG2(0, 64, 0x11, 0x22)
        0x60, 0x20,
        0x5f, 0xa0,
        0x60, 0x22,
        0x60, 0x11,
        0x60, 0x40,
        0x5f, 0xa2,
        // STATICCALL(gas=50000, addr=0xc2, in=0..0, out=64..96)
        0x60, 0x60,
        0x60, 0x40,
        0x5f, 0x5f,
        0x60, 0xc2,
        0x61, 0xc3,
        0x50, 0xfa,
        // DELEGATECALL(gas=50000, addr=0xd7 [EIP-7702], in=0..0, out=160..32)
        0x60, 0x20,
        0x60, 0xa0,
        0x5f, 0x5f,
        0x60, 0xd7,
        0x61, 0xc3,
        0x50, 0xf4,
        0x01,
        // CALL(gas=50000, addr=0xc2, val=0, in=256..32 [word=1 -> revert 96B], out=192..96)
        0x60,
        0x01, 0x61,
        0x01, 0x00,
        0x52, 0x60,
        0x60, 0x60,
        0xc0, 0x60,
        0x20, 0x61,
        0x01, 0x00,
        0x5f, 0x60,
        0xc2, 0x61,
        0xc3, 0x50,
        0xf1, 0x01,
        // XOR with MLOAD(0), MLOAD(32), MLOAD(64), MLOAD(160), MLOAD(192), MLOAD(256) -> MSTORE(0); MSTORE(32, RETURNDATASIZE) -> RETURN(0, 64)
        0x5f, 0x51,
        0x18, 0x60,
        0x20, 0x51,
        0x18, 0x60,
        0x40, 0x51,
        0x18, 0x60,
        0xa0, 0x51,
        0x18, 0x60,
        0xc0, 0x51,
        0x18, 0x61,
        0x01, 0x00,
        0x51, 0x18,
        0x5f, 0x52,
        0x3d, 0x60,
        0x20, 0x52,
        0x60, 0x40,
        0x5f, 0xf3,
    };
    @memcpy(main_code[0..prog.len], &prog);

    const vm_ref = evmc.evmc_create_guillotine() orelse return error.OutOfMemory;
    defer vm_ref.destroy(vm_ref);
    const vm_jit = evmc.evmc_create_guillotine() orelse return error.OutOfMemory;
    defer vm_jit.destroy(vm_jit);
    if (vm_jit.set_option) |set_opt| {
        const sr = set_opt(vm_jit, "jit", "1");
        if (sr == .invalid_value) return;
    }

    var recipient: evmc.EvmcAddress = .{ .bytes = @splat(0) };
    recipient.bytes[19] = 0xc1;
    var val_msg: evmc.EvmcBytes32 = .{ .bytes = @splat(0) };
    val_msg.bytes[31] = 0x33;
    const msg = evmc.EvmcMessage{
        .kind = .call,
        .flags = 0,
        .depth = 0,
        .gas = 2_000_000,
        .recipient = recipient,
        .sender = .{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0xaa} },
        .input_data = null,
        .input_size = 0,
        .value = val_msg,
        .create2_salt = .{ .bytes = @splat(0) },
        .code_address = recipient,
        .code = null,
        .code_size = 0,
    };
    const hash = keccak256Bytes(&main_code);

    for (0..4) |_| {
        var h_ref = DirectHost{
            .vm = vm_ref,
            .storage = std.AutoHashMap([52]u8, evmc.EvmcBytes32).init(testing.allocator),
            .transient = std.AutoHashMap([52]u8, evmc.EvmcBytes32).init(testing.allocator),
            .warm_accts = std.AutoHashMap([20]u8, void).init(testing.allocator),
            .warm_slots = std.AutoHashMap([52]u8, void).init(testing.allocator),
            .child_96 = &child_96,
            .delegate_designator = del_code,
        };
        defer {
            h_ref.storage.deinit();
            h_ref.transient.deinit();
            h_ref.warm_accts.deinit();
            h_ref.warm_slots.deinit();
        }
        var h_jit = DirectHost{
            .vm = vm_jit,
            .storage = std.AutoHashMap([52]u8, evmc.EvmcBytes32).init(testing.allocator),
            .transient = std.AutoHashMap([52]u8, evmc.EvmcBytes32).init(testing.allocator),
            .warm_accts = std.AutoHashMap([20]u8, void).init(testing.allocator),
            .warm_slots = std.AutoHashMap([52]u8, void).init(testing.allocator),
            .child_96 = &child_96,
            .delegate_designator = del_code,
        };
        defer {
            h_jit.storage.deinit();
            h_jit.transient.deinit();
            h_jit.warm_accts.deinit();
            h_jit.warm_slots.deinit();
        }

        const r_ref = evmc.guillotine_evmc_execute_with_code_hash(vm_ref, &DirectHost.vtable, @ptrCast(&h_ref), .osaka, &msg, &main_code, main_code.len, &hash);
        defer if (r_ref.release) |rel| rel(&r_ref);
        const r_jit = evmc.guillotine_evmc_execute_with_code_hash(vm_jit, &DirectHost.vtable, @ptrCast(&h_jit), .osaka, &msg, &main_code, main_code.len, &hash);
        defer if (r_jit.release) |rel| rel(&r_jit);

        try testing.expectEqual(evmc.EvmcStatusCode.success, r_ref.status_code);
        try testing.expectEqual(r_ref.status_code, r_jit.status_code);
        try testing.expectEqual(r_ref.gas_left, r_jit.gas_left);
        try testing.expectEqual(r_ref.gas_refund, r_jit.gas_refund);
        try testing.expect(r_ref.gas_refund > 0);
        try testing.expectEqual(@as(usize, 64), r_ref.output_size);
        try testing.expectEqual(r_ref.output_size, r_jit.output_size);
        try testing.expectEqual(@as(u8, 96), r_ref.output_data.?[63]);
        try testing.expectEqualSlices(u8, r_ref.output_data.?[0..r_ref.output_size], r_jit.output_data.?[0..r_jit.output_size]);
        try testing.expectEqual(@as(usize, 2), h_ref.logs);
        try testing.expectEqual(h_ref.logs, h_jit.logs);
        try testing.expectEqual(h_ref.log_hash, h_jit.log_hash);
        try testing.expectEqual(@as(usize, 3), h_ref.call_count);
        try testing.expectEqual(h_ref.call_count, h_jit.call_count);
    }

    // EIP-214 static-write precedence over EIP-2200 sentry (gas=2000 <= 2300) AND sentry OOG (gas=2300)
    // directly inside compiled Tier 2 native code (`sstoreEvmcDirect`)!
    // If CALLDATALOAD(0) == 0 -> countdown 16000 iters (promotes to Tier 2 JIT) & STOP;
    // else -> SSTORE(0, 1).
    var static_sstore: [300]u8 = @splat(0x00);
    const ss_prog = [_]u8{
        0x5f, 0x35, 0x60, 0x13, 0x57, // 0..4: if calldata[0] != 0 goto 0x13
        0x61, 0x3e, 0x80, 0x5b, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x08, 0x57, 0x50, 0x00, // 5..18: loop & STOP
        0x5b, 0x60, 0x01, 0x5f, 0x55, // 19 (0x13): JUMPDEST; SSTORE(0, 1)
    };
    @memcpy(static_sstore[0..ss_prog.len], &ss_prog);
    const ss_hash = keccak256Bytes(&static_sstore);
    var h_st = DirectHost{
        .vm = vm_jit,
        .storage = std.AutoHashMap([52]u8, evmc.EvmcBytes32).init(testing.allocator),
        .transient = std.AutoHashMap([52]u8, evmc.EvmcBytes32).init(testing.allocator),
        .warm_accts = std.AutoHashMap([20]u8, void).init(testing.allocator),
        .warm_slots = std.AutoHashMap([52]u8, void).init(testing.allocator),
        .child_96 = &child_96,
        .delegate_designator = del_code,
    };
    defer {
        h_st.storage.deinit();
        h_st.transient.deinit();
        h_st.warm_accts.deinit();
        h_st.warm_slots.deinit();
    }
    // Warm onto Tier 2 JIT (3 calls with calldata[0]=0).
    for (0..3) |_| {
        const rw = evmc.guillotine_evmc_execute_with_code_hash(vm_jit, &DirectHost.vtable, @ptrCast(&h_st), .osaka, &msg, &static_sstore, static_sstore.len, &ss_hash);
        defer if (rw.release) |rel| rel(&rw);
        try testing.expectEqual(evmc.EvmcStatusCode.success, rw.status_code);
    }
    var cd_one: [32]u8 = @splat(0);
    cd_one[31] = 1;
    var msg_static = msg;
    msg_static.input_data = &cd_one;
    msg_static.input_size = cd_one.len;
    msg_static.flags = evmc.EVMC_STATIC;
    msg_static.gas = 2000;
    const r_st_ref = evmc.guillotine_evmc_execute_with_code_hash(vm_ref, &DirectHost.vtable, @ptrCast(&h_st), .osaka, &msg_static, &static_sstore, static_sstore.len, &ss_hash);
    defer if (r_st_ref.release) |rel| rel(&r_st_ref);
    const r_st_jit = evmc.guillotine_evmc_execute_with_code_hash(vm_jit, &DirectHost.vtable, @ptrCast(&h_st), .osaka, &msg_static, &static_sstore, static_sstore.len, &ss_hash);
    defer if (r_st_jit.release) |rel| rel(&r_st_jit);
    try testing.expectEqual(evmc.EvmcStatusCode.static_mode_violation, r_st_ref.status_code);
    try testing.expectEqual(evmc.EvmcStatusCode.static_mode_violation, r_st_jit.status_code);
    // Non-static with gas=2300 must hit EIP-2200 sentry OOG without mutating host storage.
    msg_static.flags = 0;
    msg_static.gas = 2300;
    const r_sen_ref = evmc.guillotine_evmc_execute_with_code_hash(vm_ref, &DirectHost.vtable, @ptrCast(&h_st), .osaka, &msg_static, &static_sstore, static_sstore.len, &ss_hash);
    defer if (r_sen_ref.release) |rel| rel(&r_sen_ref);
    const r_sen_jit = evmc.guillotine_evmc_execute_with_code_hash(vm_jit, &DirectHost.vtable, @ptrCast(&h_st), .osaka, &msg_static, &static_sstore, static_sstore.len, &ss_hash);
    defer if (r_sen_jit.release) |rel| rel(&r_sen_jit);
    try testing.expectEqual(evmc.EvmcStatusCode.out_of_gas, r_sen_ref.status_code);
    try testing.expectEqual(evmc.EvmcStatusCode.out_of_gas, r_sen_jit.status_code);
    try testing.expectEqual(@as(usize, 0), h_st.storage.count());
}

test "EVMC balance opcodes see the live host after nested value transfers" {
    const Transfer = struct {
        funds: u256,
        rollback: bool,
        calls: usize = 0,

        fn get(ctx: ?*evmc.EvmcHostContext, addr: *const evmc.EvmcAddress) callconv(.c) evmc.EvmcBytes32 {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            var result: evmc.EvmcBytes32 = .{ .bytes = @splat(0) };
            if (addr.bytes[19] == 0xc0) std.mem.writeInt(u256, &result.bytes, self.funds, .big);
            return result;
        }

        fn call(ctx: ?*evmc.EvmcHostContext, msg: *const evmc.EvmcMessage) callconv(.c) evmc.EvmcResult {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            const value = std.mem.readInt(u256, &msg.value.bytes, .big);
            if (!self.rollback) self.funds -= value;
            return .{
                .status_code = if (self.rollback) .revert else .success,
                .gas_left = msg.gas,
                .gas_refund = 0,
                .output_data = null,
                .output_size = 0,
                .release = null,
                .create_address = .{ .bytes = @splat(0) },
            };
        }
    };
    var interface = MockHost.vtable;
    interface.get_balance = Transfer.get;
    interface.call = Transfer.call;
    const vm = evmc.evmc_create_guillotine() orelse return error.OutOfMemory;
    defer vm.destroy(vm);

    var recipient: evmc.EvmcAddress = .{ .bytes = @splat(0) };
    recipient.bytes[19] = 0xc0;
    const msg = evmc.EvmcMessage{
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
    const code = [_]u8{
        0x47, 0x5f, 0x52, // save starting SELFBALANCE
        0x5f, 0x5f, 0x5f, 0x5f, 0x60, 0x01, 0x60, 0xc1, 0x61, 0x40, 0x00, 0xf1, 0x50, // CALL with 1 wei
        0x47, 0x60, 0x20, 0x52, // SELFBALANCE
        0x30, 0x31, 0x60, 0x40, 0x52, // BALANCE(ADDRESS)
        0x60, 0x60, 0x5f, 0xf3,
    };
    for ([_]u256{ 1000, 1, 0, 1 << 192 }) |initial| {
        for ([_]bool{ false, true }) |rollback| {
            var host = Transfer{ .funds = initial, .rollback = rollback };
            const result = vm.execute(vm, &interface, @ptrCast(&host), .osaka, &msg, &code, code.len);
            defer if (result.release) |rel| rel(&result);
            try testing.expectEqual(evmc.EvmcStatusCode.success, result.status_code);
            try testing.expectEqual(@as(usize, @intFromBool(initial != 0)), host.calls);
            try testing.expectEqual(@as(usize, 96), result.output_size);
            const out = result.output_data.?;
            const expected = if (rollback or initial == 0) initial else initial - 1;
            try testing.expectEqual(initial, std.mem.readInt(u256, out[0..32], .big));
            try testing.expectEqual(expected, host.funds);
            try testing.expectEqual(expected, std.mem.readInt(u256, out[32..64], .big));
            try testing.expectEqual(expected, std.mem.readInt(u256, out[64..96], .big));
        }
    }
}
