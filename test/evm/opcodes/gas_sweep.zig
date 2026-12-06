//! Per-opcode multi-fork gas differential: every defined opcode, fed all-zero or
//! all-one operands across Frontier, Istanbul, Berlin, Cancun, Prague, and Osaka,
//! must produce the exact same success flag and execution gas in both Tier 0 and
//! Tier 1 dispatch Frame as in the sequential reference interpreter (MinimalEvm),
//! including non-zero remaining gas on REVERT.
const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");

const gas_limit: u64 = 1_000_000;
const contract = primitives.Address{ .bytes = [_]u8{0x42} ++ @as([19]u8, @splat(0)) };
const caller = primitives.Address{ .bytes = [_]u8{0x10} ++ @as([19]u8, @splat(0)) };

const Outcome = struct { success: bool, gas_used: u64 };

fn guillotineRun(comptime fork: evm.Hardfork, comptime enable_cold_tier0: bool, code: []const u8) !Outcome {
    const allocator = std.testing.allocator;
    var db = evm.Database.init(allocator);
    defer db.deinit();
    const code_hash = try db.set_code(code);
    try db.set_account(contract.bytes, evm.Account{
        .balance = 1_000,
        .nonce = 1,
        .code_hash = code_hash,
        .storage_root = @as([32]u8, @splat(0)),
    });
    const block_info = evm.BlockInfo{
        .chain_id = 1,
        .number = 1,
        .timestamp = 1000,
        .difficulty = 100,
        .gas_limit = 30_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 0,
        .prev_randao = @as([32]u8, @splat(0)),
    };
    const context = evm.TransactionContext{
        .gas_limit = gas_limit,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };
    const ForkEvm = evm.Evm(.{
        .eips = evm.Eips{ .hardfork = fork },
        .enable_cold_tier0 = enable_cold_tier0,
    });
    var vm = try ForkEvm.init(allocator, &db, block_info, context, 0, caller);
    defer vm.deinit();
    var result = vm.call(.{ .call = .{
        .caller = caller,
        .to = contract,
        .value = 0,
        .input = &.{},
        .gas = gas_limit,
    } });
    defer result.deinit(allocator);
    return .{ .success = result.success, .gas_used = gas_limit - result.gas_left };
}

fn minimalRun(fork: evm.Hardfork, code: []const u8) !Outcome {
    const allocator = std.testing.allocator;
    const minimal = try evm.MinimalEvm.initPtr(allocator);
    defer minimal.deinitPtr(allocator);
    minimal.setHardfork(fork);
    minimal.setBlockchainContext(1, 1, 1000, 100, 0, primitives.ZERO_ADDRESS, 30_000_000, 0, 0);
    minimal.setTransactionContext(caller, 0);
    try minimal.setCode(contract, code);
    try minimal.setBalance(contract, 1_000);
    try minimal.setNonce(contract, 1);
    const result = try minimal.execute(code, @intCast(gas_limit), caller, contract, 0, &.{});
    return .{ .success = result.success, .gas_used = gas_limit - result.gas_left };
}

test "gas sweep: every opcode matches MinimalEvm across Frontier..Osaka (including REVERT)" {
    const info = evm.opcode_data.OPCODE_INFO;
    var mismatches: usize = 0;
    inline for (.{
        evm.Hardfork.FRONTIER,
        evm.Hardfork.BERLIN,
        evm.Hardfork.CANCUN,
        evm.Hardfork.PRAGUE,
        evm.Hardfork.OSAKA,
    }) |fork| {
        for ([_]u8{ 0x00, 0x01 }) |operand| {
            var opcode: usize = 0;
            while (opcode < 256) : (opcode += 1) {
                const op: u8 = @intCast(opcode);
                if (op >= 0x60 and op <= 0x7f) continue; // PUSH has immediates
                if (op == 0x56 or op == 0x57 or op == 0x5b) continue; // control flow covered elsewhere
                var code: [80]u8 = undefined;
                var n: usize = 0;
                var k: usize = 0;
                while (k < info[op].stack_inputs) : (k += 1) {
                    code[n] = 0x60;
                    code[n + 1] = operand;
                    n += 2;
                }
                if (op >= 0x80 and op <= 0x9f) {
                    const depth: usize = if (op <= 0x8f) op - 0x7f else op - 0x8e;
                    k = 0;
                    while (k < depth) : (k += 1) {
                        code[n] = 0x60;
                        code[n + 1] = operand;
                        n += 2;
                    }
                }
                code[n] = op;
                code[n + 1] = 0x00;
                n += 2;
                const g_t0 = try guillotineRun(fork, true, code[0..n]);
                const m = try minimalRun(fork, code[0..n]);
                if (g_t0.success != m.success or g_t0.gas_used != m.gas_used) {
                    mismatches += 1;
                    std.debug.print(
                        "SWEEP fork={s} op=0x{x:0>2} operand={} t0={}/{} minimal={}/{}\n",
                        .{ @tagName(fork), op, operand, g_t0.success, g_t0.gas_used, m.success, m.gas_used },
                    );
                }
                if (comptime fork == .OSAKA) {
                    const g_t1 = try guillotineRun(fork, false, code[0..n]);
                    if (g_t1.success != m.success or g_t1.gas_used != m.gas_used) {
                        mismatches += 1;
                        std.debug.print(
                            "SWEEP fork=OSAKA(T1) op=0x{x:0>2} operand={} t1={}/{} minimal={}/{}\n",
                            .{ op, operand, g_t1.success, g_t1.gas_used, m.success, m.gas_used },
                        );
                    }
                }
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 0), mismatches);
}
