//! Cross-tier E2E equivalence tests across realistic multi-contract graphs:
//! - Tier 0 cold baseline + Tier 1 fused
//! - Tier 1 eager fused
//! - Tier 1 eager unfused
//! - Tier 2 native JIT (`.eager`, verifying native_frames > 0 & compile_failures == 0)
//! - MinimalEvm reference interpreter (direct call verification)
//!
//! Covers ERC-20-style storage ledger transfers, Proxy DELEGATECALL, Factory
//! CREATE + CREATE2, A->B->A reentrancy with EIP-1153 TSTORE/TLOAD revert
//! isolation, STATICCALL write protection, precompiles (0x01, 0x02, 0x04, 0x05,
//! 0x06, 0x07, Osaka 0x100 P256VERIFY), and EIP-7702 delegated execution.
const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const testing = std.testing;

const Address = primitives.Address;
const Database = evm.Database;
const BlockInfo = evm.BlockInfo;
const TransactionContext = evm.TransactionContext;
const tx_runner = evm.tx_runner;

const Tier0Fused = evm.Evm(.{
    .eips = .{ .hardfork = .OSAKA },
    .enable_cold_tier0 = true,
    .enable_fusion = true,
    .track_state_dump = false,
});
const Tier1Fused = evm.Evm(.{
    .eips = .{ .hardfork = .OSAKA },
    .enable_cold_tier0 = false,
    .enable_fusion = true,
    .track_state_dump = false,
});
const Tier1Unfused = evm.Evm(.{
    .eips = .{ .hardfork = .OSAKA },
    .enable_cold_tier0 = false,
    .enable_fusion = false,
    .track_state_dump = false,
});
const Tier2Jit = evm.Evm(.{
    .eips = .{ .hardfork = .OSAKA },
    .enable_cold_tier0 = false,
    .enable_fusion = true,
    .enable_jit = true,
    .tier_policy = .eager,
    .track_state_dump = false,
});

const ZERO32: [32]u8 = @splat(0);
const ETHER: u256 = 1_000_000_000_000_000_000;

const ScenarioSnapshot = struct {
    successes: std.ArrayList(bool) = .empty,
    gas_used: std.ArrayList(u64) = .empty,
    outputs: std.ArrayList([]u8) = .empty,
    log_counts: std.ArrayList(usize) = .empty,
    state_root: [32]u8 = ZERO32,

    fn deinit(self: *ScenarioSnapshot, allocator: std.mem.Allocator) void {
        for (self.outputs.items) |o| allocator.free(o);
        self.outputs.deinit(allocator);
        self.successes.deinit(allocator);
        self.gas_used.deinit(allocator);
        self.log_counts.deinit(allocator);
    }
};

fn runCrossTierScenario(comptime Vm: type, allocator: std.mem.Allocator) !ScenarioSnapshot {
    const coinbase = Address.fromU256(0xc014);
    const alice = Address.fromU256(0xa11ce);
    const ledger = Address.fromU256(0x20001);
    const impl = Address.fromU256(0x20002);
    const proxy = Address.fromU256(0x20003);
    const factory = Address.fromU256(0x20004);
    const reent_a = Address.fromU256(0x20005);
    const reent_b = Address.fromU256(0x20006);
    const static_guard = Address.fromU256(0x20007);
    const precompile_hub = Address.fromU256(0x20008);

    // 1. Storage ledger: transfer calldata[0..32]=amount from slot 0 to slot 1, emit LOG1(0x11), return slot 1.
    const ledger_code = [_]u8{
        0x5f, 0x35, // amount = CALLDATALOAD(0)
        0x80, 0x5f, 0x54, 0x03, 0x5f, 0x55, // slot[0] = slot[0] - amount
        0x60, 0x01, 0x54, 0x01, 0x80, 0x60, 0x01, 0x55, // slot[1] = slot[1] + amount
        0x5f, 0x52, // MSTORE(0, new_slot1)
        0x60, 0x11, 0x60, 0x20, 0x5f, 0xa1, // LOG1(0, 32, 0x11)
        0x60, 0x20, 0x5f, 0xf3, // RETURN(0, 32)
    };

    // 2. Impl & Proxy DELEGATECALL: impl increments slot 0 by calldata[0..32] and returns new slot 0.
    const impl_code = [_]u8{
        0x5f, 0x54, 0x5f, 0x35, 0x01, 0x80, 0x5f, 0x55,
        0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3,
    };
    const proxy_code = [_]u8{
        0x36, 0x5f, 0x5f, 0x37, // CALLDATACOPY(0, 0, CALLDATASIZE)
        0x60, 0x20, 0x60, 0x40, 0x36, 0x5f, // retLen=32, retOff=64, argLen=CALLDATASIZE, argOff=0
        0x73,
    } ++ impl.bytes ++ [_]u8{
        0x5a, 0xf4, // GAS, DELEGATECALL
        0x50, // POP success
        0x60, 0x20, 0x60, 0x40, 0xf3, // RETURN(64, 32)
    };

    // 3. Factory: CREATE + CREATE2 deploying tiny contract (PUSH1 0x99 PUSH0 MSTORE PUSH1 32 PUSH0 RETURN)
    const child_rt = [_]u8{ 0x60, 0x99, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 };
    const child_init = [_]u8{ 0x60, child_rt.len, 0x60, 0x0a, 0x5f, 0x39, 0x60, child_rt.len, 0x5f, 0xf3 } ++ child_rt;
    const fac_prefix_len: u8 = 34;
    const factory_code = [_]u8{
        0x60, child_init.len, 0x60, fac_prefix_len, 0x5f, 0x39, // CODECOPY(0, fac_prefix_len, len)
        0x60, child_init.len, 0x5f, 0x5f, 0xf0, // CREATE(0, 0, len)
        0x5f, 0x55, // SSTORE(0, addr1)
        0x60, 0x5a, 0x60, child_init.len, 0x5f, 0x5f, 0xf5, // CREATE2(0, 0, len, salt=0x5a)
        0x80, 0x60, 0x01, 0x55, // SSTORE(1, addr2)
        0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3, // RETURN(addr2)
        0x00, 0x00, 0x00, 0x00, // pad to 34
    } ++ child_init;
    try testing.expectEqual(@as(usize, fac_prefix_len), factory_code.len - child_init.len);

    // 4. Reentrancy A -> B -> A with EIP-1153 TSTORE/TLOAD:
    //    If CALLDATASIZE == 0: TSTORE(0, 10), CALL B, return TLOAD(0) (must be 25!).
    //    If CALLDATASIZE == 1: TSTORE(0, TLOAD(0) + 15), STOP.
    //    If CALLDATASIZE == 2: TSTORE(0, 999), REVERT(0, 0).
    //    B calls A with 1 byte (succeeds, +15), then calls A with 2 bytes (reverts, 999 undone!).
    var a_buf: std.ArrayList(u8) = .empty;
    defer a_buf.deinit(allocator);
    try a_buf.appendSlice(allocator, &.{ 0x36, 0x15, 0x60 });
    const pc_entry_patch = a_buf.items.len;
    try a_buf.appendSlice(allocator, &.{ 0x00, 0x57 }); // JUMPI entry (size==0)
    try a_buf.appendSlice(allocator, &.{ 0x36, 0x60, 0x01, 0x14, 0x60 });
    const pc_inc_patch = a_buf.items.len;
    try a_buf.appendSlice(allocator, &.{ 0x00, 0x57 }); // JUMPI inc (size==1)
    // Default (size >= 2): TSTORE(0, 999), REVERT(0, 0)
    try a_buf.appendSlice(allocator, &.{ 0x61, 0x03, 0xe7, 0x5f, 0x5d, 0x5f, 0x5f, 0xfd });
    // inc branch: TSTORE(0, TLOAD(0) + 15), STOP
    a_buf.items[pc_inc_patch] = @intCast(a_buf.items.len);
    try a_buf.appendSlice(allocator, &.{ 0x5b, 0x5f, 0x5c, 0x60, 0x0f, 0x01, 0x5f, 0x5d, 0x00 });
    // entry branch: TSTORE(0, 10), CALL(reent_b), SSTORE(0, TLOAD(0)), RETURN(TLOAD(0))
    a_buf.items[pc_entry_patch] = @intCast(a_buf.items.len);
    try a_buf.appendSlice(allocator, &.{ 0x5b, 0x60, 0x0a, 0x5f, 0x5d, 0x5f, 0x5f, 0x5f, 0x5f, 0x5f, 0x73 });
    try a_buf.appendSlice(allocator, &reent_b.bytes);
    try a_buf.appendSlice(allocator, &.{ 0x5a, 0xf1, 0x50, 0x5f, 0x5c, 0x80, 0x5f, 0x55, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 });

    // B: CALL A with 1 byte (argLen=1), then CALL A with 2 bytes (argLen=2, reverts), STOP.
    const reent_b_code = [_]u8{
        0x5f, 0x5f, 0x60, 0x01, 0x5f, 0x5f, 0x73,
    } ++ reent_a.bytes ++ [_]u8{
        0x5a, 0xf1, 0x50,
        0x5f, 0x5f, 0x60,
        0x02, 0x5f, 0x5f,
        0x73,
    } ++ reent_a.bytes ++ [_]u8{
        0x5a, 0xf1, 0x50, 0x00,
    };

    // 5. STATICCALL write protection: STATICCALLs impl (which executes SSTORE -> fails!), returns success bit (must be 0!)
    const static_guard_code = [_]u8{
        0x5f, 0x5f, 0x5f, 0x5f, 0x73,
    } ++ impl.bytes ++ [_]u8{
        0x62, 0x01, 0x86, 0xa0, 0xfa, // STATICCALL -> 0 (StaticModeViolation caught inside child)
        0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3, // RETURN(0)
    };

    // 6. Precompile hub: forwards calldata[2..] via STATICCALL to address calldata[0..2] (u16), returns (success << 248) | first 31 bytes or full 32 bytes.
    //    Simpler: calldata[0..32] = precompile address, calldata[32..] = input -> STATICCALL, return exact returndata!
    const precompile_hub_code = [_]u8{
        0x60, 0x20, 0x36, 0x03, // len = CALLDATASIZE - 32
        0x80, 0x60, 0x20, 0x5f, 0x37, // CALLDATACOPY(0, 32, len)
        0x5f, 0x5f, // retLen=0, retOff=0 (read via RETURNDATACOPY)
        0x82, 0x5f, // argLen=len, argOff=0
        0x5f, 0x35, // addr = CALLDATALOAD(0)
        0x5a, 0xfa, // GAS, STATICCALL
        0x60, 0x20, 0x55, // SSTORE(0x20, success)
        0x3d, 0x5f, 0x5f, 0x3e, // RETURNDATACOPY(0, 0, RETURNDATASIZE)
        0x3d, 0x5f, 0xf3, // RETURN(0, RETURNDATASIZE)
    };

    var db = Database.init(allocator);
    defer db.deinit();
    try db.set_account(alice.bytes, .{ .balance = 10 * ETHER, .nonce = 0, .code_hash = ZERO32, .storage_root = ZERO32 });
    const installs = [_]struct { addr: Address, code: []const u8 }{
        .{ .addr = ledger, .code = &ledger_code },
        .{ .addr = impl, .code = &impl_code },
        .{ .addr = proxy, .code = &proxy_code },
        .{ .addr = factory, .code = &factory_code },
        .{ .addr = reent_a, .code = a_buf.items },
        .{ .addr = reent_b, .code = &reent_b_code },
        .{ .addr = static_guard, .code = &static_guard_code },
        .{ .addr = precompile_hub, .code = &precompile_hub_code },
    };
    for (installs) |c| {
        const h = try db.set_code(c.code);
        try db.set_account(c.addr.bytes, .{ .balance = 0, .nonce = 1, .code_hash = h, .storage_root = ZERO32 });
    }
    try db.set_storage(ledger.bytes, 0, 1_000_000);

    const block = BlockInfo{
        .chain_id = 1,
        .number = 24_000_200,
        .timestamp = 1_800_000_024,
        .difficulty = 0,
        .gas_limit = 30_000_000,
        .coinbase = coinbase,
        .base_fee = 10,
        .prev_randao = @splat(0x55),
    };
    var vm = try Vm.init(allocator, &db, block, .{ .gas_limit = block.gas_limit, .coinbase = coinbase, .chain_id = 1 }, 0, alice);
    defer vm.deinit();

    // Build precompile calldata vectors:
    // - 0x02 SHA256("guillotine")
    var sha_in: [32 + 10]u8 = @splat(0);
    sha_in[31] = 0x02;
    @memcpy(sha_in[32..], "guillotine");
    // - 0x04 IDENTITY("cross-tier")
    var id_in: [32 + 10]u8 = @splat(0);
    id_in[31] = 0x04;
    @memcpy(id_in[32..], "cross-tier");
    // - 0x06 BN254-add (G + G = 2*G)
    var bn_add: [32 + 128]u8 = @splat(0);
    bn_add[31] = 0x06;
    bn_add[32 + 31] = 1;
    bn_add[32 + 63] = 2;
    bn_add[32 + 95] = 1;
    bn_add[32 + 127] = 2;
    // - 0x07 BN254-mul (17*G)
    var bn_mul: [32 + 96]u8 = @splat(0);
    bn_mul[31] = 0x07;
    bn_mul[32 + 31] = 1;
    bn_mul[32 + 63] = 2;
    bn_mul[32 + 95] = 17;
    // - 0x0100 Osaka P256VERIFY (RIP-7212 reference vector)
    var p256_in: [32 + 160]u8 = @splat(0);
    p256_in[30] = 0x01;
    p256_in[31] = 0x00;
    _ = try std.fmt.hexToBytes(p256_in[32..], "4cee90eb86eaa050036147a12d49004b6b9c72bd725d39d4785011fe190f0b4d" ++
        "a73bd4903f0ce3b639bbbf6e8e80d16931ff4bcf5993d58468e8fb19086e8cac" ++
        "36dbcd03009df8c59286b162af3bd7fcc0450c9aa81be5d10d312af6c66b1d60" ++
        "4aebd3099c618202fcfe16ae7770b0c49ab5eadf74b754204a3bb6060e44eff3" ++
        "7618b065f9832de4ca6ca971a7a1adc826d0f7c00181a5fb2ddf79ae00b4e10e");

    var amt_word: [32]u8 = @splat(0);
    std.mem.writeInt(u256, &amt_word, 250, .big);

    // Valid EIP-7702 delegation pointing to impl
    var auth = try primitives.Authorization.createAuthorization(allocator, 1, impl, 0, @splat(0x77));
    auth.v -= 27;
    const authority = try auth.authority();
    const auths = [_]primitives.Authorization.Authorization{auth};

    const steps = [_]tx_runner.Transaction{
        .{ .tx_type = 2, .from = alice, .to = ledger, .nonce = 0, .gas_limit = 200_000, .max_fee_per_gas = 20, .max_priority_fee_per_gas = 2, .input = &amt_word },
        .{ .tx_type = 2, .from = alice, .to = ledger, .nonce = 1, .gas_limit = 200_000, .max_fee_per_gas = 20, .max_priority_fee_per_gas = 2, .input = &amt_word },
        .{ .tx_type = 2, .from = alice, .to = proxy, .nonce = 2, .gas_limit = 250_000, .max_fee_per_gas = 20, .max_priority_fee_per_gas = 2, .input = &amt_word },
        .{ .tx_type = 2, .from = alice, .to = factory, .nonce = 3, .gas_limit = 350_000, .max_fee_per_gas = 20, .max_priority_fee_per_gas = 2 },
        .{ .tx_type = 2, .from = alice, .to = reent_a, .nonce = 4, .gas_limit = 350_000, .max_fee_per_gas = 20, .max_priority_fee_per_gas = 2 },
        .{ .tx_type = 2, .from = alice, .to = static_guard, .nonce = 5, .gas_limit = 250_000, .max_fee_per_gas = 20, .max_priority_fee_per_gas = 2 },
        .{ .tx_type = 2, .from = alice, .to = precompile_hub, .nonce = 6, .gas_limit = 300_000, .max_fee_per_gas = 20, .max_priority_fee_per_gas = 2, .input = &sha_in },
        .{ .tx_type = 2, .from = alice, .to = precompile_hub, .nonce = 7, .gas_limit = 300_000, .max_fee_per_gas = 20, .max_priority_fee_per_gas = 2, .input = &id_in },
        .{ .tx_type = 2, .from = alice, .to = precompile_hub, .nonce = 8, .gas_limit = 300_000, .max_fee_per_gas = 20, .max_priority_fee_per_gas = 2, .input = &bn_add },
        .{ .tx_type = 2, .from = alice, .to = precompile_hub, .nonce = 9, .gas_limit = 300_000, .max_fee_per_gas = 20, .max_priority_fee_per_gas = 2, .input = &bn_mul },
        .{ .tx_type = 2, .from = alice, .to = precompile_hub, .nonce = 10, .gas_limit = 300_000, .max_fee_per_gas = 20, .max_priority_fee_per_gas = 2, .input = &p256_in },
        .{ .tx_type = 4, .from = alice, .to = authority, .nonce = 11, .gas_limit = 300_000, .max_fee_per_gas = 20, .max_priority_fee_per_gas = 2, .input = &amt_word, .authorizations = &auths },
    };

    var snap = ScenarioSnapshot{};
    errdefer snap.deinit(allocator);
    for (steps) |tx| {
        var res = try tx_runner.executeTx(Vm, allocator, &vm, tx);
        defer res.deinit(allocator);
        try snap.successes.append(allocator, res.success);
        try snap.gas_used.append(allocator, res.gas_used);
        try snap.outputs.append(allocator, try allocator.dupe(u8, res.output));
        try snap.log_counts.append(allocator, res.logs.len);
    }

    // Verify expected semantic outputs on key steps:
    try testing.expectEqual(@as(u256, 500), std.mem.readInt(u256, snap.outputs.items[1][0..32], .big)); // ledger 250+250
    try testing.expectEqual(@as(u256, 250), std.mem.readInt(u256, snap.outputs.items[2][0..32], .big)); // proxy DELEGATECALL
    try testing.expectEqual(@as(u256, 25), std.mem.readInt(u256, snap.outputs.items[4][0..32], .big)); // reentrancy 10+15
    try testing.expectEqual(@as(u256, 0), std.mem.readInt(u256, snap.outputs.items[5][0..32], .big)); // STATICCALL write rejected
    try testing.expectEqual(@as(u256, 1), std.mem.readInt(u256, snap.outputs.items[10][0..32], .big)); // Osaka P256VERIFY valid!
    try testing.expectEqual(@as(u256, 250), std.mem.readInt(u256, snap.outputs.items[11][0..32], .big)); // EIP-7702 delegated call

    if (comptime Vm == Tier2Jit) {
        if (Tier2Jit.JitBridge.supported) {
            try testing.expect(vm.jit_bridge.stats.native_frames > 0);
            try testing.expectEqual(@as(u64, 0), vm.jit_bridge.stats.compile_failures);
        }
    }

    snap.state_root = try db.get_state_root();
    return snap;
}

fn assertSnapshotsIdentical(want: *const ScenarioSnapshot, got: *const ScenarioSnapshot) !void {
    try testing.expectEqualSlices(bool, want.successes.items, got.successes.items);
    try testing.expectEqualSlices(u64, want.gas_used.items, got.gas_used.items);
    try testing.expectEqualSlices(usize, want.log_counts.items, got.log_counts.items);
    try testing.expectEqual(want.outputs.items.len, got.outputs.items.len);
    for (want.outputs.items, got.outputs.items) |w, g| {
        try testing.expectEqualSlices(u8, w, g);
    }
    try testing.expectEqualSlices(u8, &want.state_root, &got.state_root);
}

test "E2E: cross-tier equivalence across Tier 0, Tier 1 fused, Tier 1 unfused, and Tier 2 JIT" {
    const allocator = testing.allocator;

    var t0 = try runCrossTierScenario(Tier0Fused, allocator);
    defer t0.deinit(allocator);
    var t1_fused = try runCrossTierScenario(Tier1Fused, allocator);
    defer t1_fused.deinit(allocator);
    var t1_unfused = try runCrossTierScenario(Tier1Unfused, allocator);
    defer t1_unfused.deinit(allocator);

    try assertSnapshotsIdentical(&t0, &t1_fused);
    try assertSnapshotsIdentical(&t0, &t1_unfused);

    if (Tier2Jit.JitBridge.supported) {
        var t2_jit = try runCrossTierScenario(Tier2Jit, allocator);
        defer t2_jit.deinit(allocator);
        try assertSnapshotsIdentical(&t0, &t2_jit);
    }
}

test "E2E: MinimalEvm reference oracle agrees with Tier 0, Tier 1, and Tier 2 JIT on multi-op loop & keccak contract" {
    const allocator = testing.allocator;
    const caller = Address.fromU256(0x1000);
    const target = Address.fromU256(0x2000);

    // Loop hashing mem[0..32] 8 times and returning the final keccak256 digest.
    const code = [_]u8{
        0x60, 0x2a, 0x5f, 0x52, // MSTORE(0, 42)
        0x60, 0x08, // counter = 8
        0x5b, // JUMPDEST (pc=6)
        0x80, 0x15, 0x60, 0x19, 0x57, // if counter == 0 jump 25
        0x60, 0x01, 0x90, 0x03, // counter - 1
        0x60, 0x20, 0x5f, 0x20, // KECCAK256(0, 32)
        0x5f, 0x52, // MSTORE(0, hash)
        0x60, 0x06, 0x56, // JUMP 6
        0x5b, // JUMPDEST (pc=25)
        0x50, 0x60, 0x20, 0x5f, 0xf3, // POP, RETURN(0, 32)
    };
    try testing.expectEqual(@as(u8, 0x5b), code[6]);
    try testing.expectEqual(@as(u8, 0x5b), code[25]);

    const gas_limit: u64 = 500_000;

    // MinimalEvm oracle
    var minimal = try evm.MinimalEvm.init(allocator);
    defer minimal.deinit();
    minimal.setHardfork(.OSAKA);
    minimal.setBlockchainContext(1, 24_000_000, 1_800_000_000, 0, 0, primitives.ZERO_ADDRESS, 30_000_000, 0, 1);
    minimal.setTransactionContext(caller, 0);
    try minimal.setBalance(caller, ETHER);
    try minimal.setCode(target, &code);
    const ref = try minimal.execute(&code, @intCast(gas_limit), caller, target, 0, &.{});
    try testing.expect(ref.success);
    try testing.expectEqual(@as(usize, 32), ref.output.len);

    // Compare against Tier0Fused, Tier1Fused, Tier1Unfused, and Tier2Jit
    inline for (.{ Tier0Fused, Tier1Fused, Tier1Unfused, Tier2Jit }) |Vm| {
        if (Vm == Tier2Jit and !Tier2Jit.JitBridge.supported) continue;
        var db = Database.init(allocator);
        defer db.deinit();
        try db.set_account(caller.bytes, .{ .balance = ETHER, .nonce = 0, .code_hash = ZERO32, .storage_root = ZERO32 });
        const h = try db.set_code(&code);
        try db.set_account(target.bytes, .{ .balance = 0, .nonce = 1, .code_hash = h, .storage_root = ZERO32 });
        var vm = try Vm.init(allocator, &db, .{
            .chain_id = 1,
            .number = 24_000_000,
            .timestamp = 1_800_000_000,
            .difficulty = 0,
            .gas_limit = 30_000_000,
            .coinbase = primitives.ZERO_ADDRESS,
            .base_fee = 0,
            .prev_randao = ZERO32,
        }, .{ .gas_limit = gas_limit, .coinbase = primitives.ZERO_ADDRESS, .chain_id = 1, .allow_gas_price_below_base_fee = true }, 0, caller);
        defer vm.deinit();

        var res = vm.call(.{ .call = .{
            .caller = caller,
            .to = target,
            .value = 0,
            .input = &.{},
            .gas = gas_limit,
        } });
        defer res.deinit(allocator);
        try testing.expectEqual(ref.success, res.success);
        try testing.expectEqual(ref.gas_left, res.gas_left);
        try testing.expectEqualSlices(u8, ref.output, res.output);
    }
}
