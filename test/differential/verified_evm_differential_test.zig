//! Differential tests cross-checking Guillotine's Zean-verified non-JIT EVM
//! (`src/core/verified_evm.zig`, formally proved against `ethereum/EthLib`
//! `EthLib.Execution.Evm.step .fusaka` in `verify/lean/GuillotineEthLib/`)
//! against Guillotine's production `DefaultEvm` and `MinimalEvm` reference
//! interpreter across all verified Fusaka/Osaka opcode families.

const std = @import("std");
const primitives = @import("voltaire");
const evm = @import("evm");
const verified_evm = evm.verified_evm;
const testing = std.testing;

const DifferentialResult = struct {
    success: bool,
    gas_left: u64,
    output: []u8,

    fn deinit(self: *DifferentialResult, allocator: std.mem.Allocator) void {
        allocator.free(self.output);
    }
};

fn runVerifiedEvm(
    allocator: std.mem.Allocator,
    code: []const u8,
    calldata: []const u8,
    gas_limit: u64,
) !DifferentialResult {
    const mem_cap: usize = 64 * 1024;
    var regs = [_]u64{ 0, 0, gas_limit, 0, mem_cap, code.len, calldata.len, 0, 0, 0 };
    var stack: [1024]u256 = undefined;
    const mem = try allocator.alloc(u8, mem_cap);
    defer allocator.free(mem);
    @memset(mem, 0);

    const jd_len = if (code.len == 0) 1 else code.len;
    const valid_jd = try allocator.alloc(u8, jd_len);
    defer allocator.free(valid_jd);
    var dummy: [1]u8 = .{0};
    const code_ptr: [*]const u8 = if (code.len == 0) &dummy else code.ptr;
    const cd_ptr: [*]const u8 = if (calldata.len == 0) &dummy else calldata.ptr;
    verified_evm.markJumpDests(code_ptr, code.len, valid_jd.ptr);

    const status = verified_evm.evmRun(&regs, &stack, mem.ptr, code_ptr, valid_jd.ptr, cd_ptr, &dummy);
    const success = (status == verified_evm.Status.stop or status == verified_evm.Status.ret);
    const out_slice: []const u8 = if (status == verified_evm.Status.ret or status == verified_evm.Status.revert) blk: {
        const off: usize = @intCast(regs[verified_evm.reg_out_offset]);
        const sz: usize = @intCast(regs[verified_evm.reg_out_size]);
        break :blk mem[off .. off + sz];
    } else &.{};
    const out_copy = try allocator.dupe(u8, out_slice);
    return .{
        .success = success,
        .gas_left = regs[verified_evm.reg_gas],
        .output = out_copy,
    };
}

fn checkAgainstMinimalAndDefault(
    allocator: std.mem.Allocator,
    code: []const u8,
    calldata: []const u8,
    frame_gas: u64,
) !void {
    const caller = primitives.Address.ZERO_ADDRESS;
    const contract = try primitives.Address.fromHex("0xc0de000000000000000000000000000000000000");

    // Top-level `MinimalEvm.execute` and `DefaultEvm.call` deduct 21_000 base intrinsic gas
    // (plus EIP-2028 calldata gas on `DefaultEvm`), whereas `verified_evm.evmRun` executes
    // a single frame starting with `frame_gas`.
    const base_intrinsic: u64 = 21_000;
    var calldata_gas: u64 = 0;
    var calldata_tokens: u64 = 0;
    for (calldata) |byte| {
        calldata_gas += if (byte == 0) 4 else 16;
        calldata_tokens += if (byte == 0) 1 else 4;
    }

    // 1. Zean-verified EVM (formally proved against EthLib .fusaka)
    var vres = try runVerifiedEvm(allocator, code, calldata, frame_gas);
    defer vres.deinit(allocator);

    // 2. MinimalEvm reference interpreter (deducts base 21_000 intrinsic gas)
    const minimal = try evm.tracer.MinimalEvm.initPtr(allocator);
    defer minimal.deinitPtr(allocator);
    try minimal.setBalance(caller, 10_000_000);
    try minimal.setCode(contract, code);
    const mres = try minimal.execute(code, @intCast(frame_gas + base_intrinsic), caller, contract, 0, calldata);

    try testing.expectEqual(mres.success, vres.success);
    try testing.expectEqual(mres.gas_left, vres.gas_left);
    try testing.expectEqualSlices(u8, mres.output, vres.output);

    // 3. Production DefaultEvm (Tier 1 TCO fused dispatch)
    var db = evm.Database.init(allocator);
    defer db.deinit();
    const code_hash = try db.set_code(code);
    try db.set_account(caller.bytes, .{
        .balance = 10_000_000,
        .nonce = 0,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    });
    try db.set_account(contract.bytes, .{
        .balance = 0,
        .nonce = 1,
        .code_hash = code_hash,
        .storage_root = @as([32]u8, @splat(0)),
    });
    const block_info = evm.BlockInfo{
        .chain_id = 1,
        .number = 1,
        .timestamp = 0,
        .gas_limit = 10_000_000,
        .coinbase = primitives.Address.ZERO_ADDRESS,
        .difficulty = 0,
        .base_fee = 0,
        .prev_randao = @as([32]u8, @splat(0)),
        .blob_base_fee = 0,
        .blob_versioned_hashes = &.{},
    };
    const tx_ctx = evm.TransactionContext{
        .gas_limit = 10_000_000,
        .coinbase = primitives.Address.ZERO_ADDRESS,
        .chain_id = 1,
    };
    var default_evm = try evm.DefaultEvm.init(allocator, &db, block_info, tx_ctx, 0, caller);
    defer default_evm.deinit();
    const tx_gas = frame_gas + base_intrinsic + calldata_gas;
    var dres = default_evm.call(.{
        .call = .{
            .caller = caller,
            .to = contract,
            .value = 0,
            .input = calldata,
            .gas = tx_gas,
        },
    });
    defer dres.deinit(allocator);

    try testing.expectEqual(dres.success, vres.success);
    // DefaultEvm applies Osaka/Fusaka EIP-7623 transaction-level calldata floor gas
    // (`21_000 + 10 * tokens`) when frame execution uses less gas than the floor.
    const frame_gas_used = frame_gas - vres.gas_left;
    const expected_default_gas_used = @max(
        base_intrinsic + calldata_gas + frame_gas_used,
        base_intrinsic + 10 * calldata_tokens,
    );
    const expected_default_gas_left = if (expected_default_gas_used >= tx_gas)
        0
    else
        tx_gas - expected_default_gas_used;
    try testing.expectEqual(expected_default_gas_left, dres.gas_left);
    try testing.expectEqualSlices(u8, dres.output, vres.output);
}

test "verified_evm differential: arithmetic, signed div/mod, addmod, mulmod, exp, signextend" {
    const code = [_]u8{
        // ADDMOD(2^256 - 1, 5, 7) -> (max_u256 + 5) % 7
        0x60, 0x07, // PUSH1 7
        0x60, 0x05, // PUSH1 5
        0x5f, 0x19, // PUSH0, NOT (= max_u256)
        0x08, // ADDMOD
        // MULMOD(max_u256, max_u256, 97)
        0x60, 0x61, // PUSH1 97
        0x5f, 0x19, // max_u256
        0x80, // DUP1
        0x09, // MULMOD
        0x01, // ADD
        // EXP(3, 0x0102) -> exercises multi-byte Fusaka EXP gas (50 * 2 + 10)
        0x61, 0x01, 0x02, // PUSH2 0x0102
        0x60, 0x03, // PUSH1 3
        0x0a, // EXP
        0x01, // ADD
        // SIGNEXTEND(0, 0x80) = -128
        0x60, 0x80, // PUSH1 0x80
        0x5f, // PUSH0
        0x0b, // SIGNEXTEND
        // SDIV(-128, 7)
        0x60, 0x07, // PUSH1 7
        0x90, // SWAP1 (-128 on top)
        0x05, // SDIV
        0x01, // ADD
        // SMOD(-10, 3)
        0x60, 0x03, // PUSH1 3
        0x60, 0x09, 0x19, // NOT(9) = -10
        0x07, // SMOD
        0x01, // ADD
        // DIV & MOD by zero -> 0
        0x5f, 0x60, 0x2a, 0x04, // DIV(42, 0) = 0
        0x01,
        0x5f, 0x60, 0x2a, 0x06, // MOD(42, 0) = 0
        0x01,
        // Return 32-byte result
        0x5f, 0x52, // MSTORE(0, res)
        0x60, 0x20, 0x5f, 0xf3, // RETURN(0, 32)
    };
    try checkAgainstMinimalAndDefault(testing.allocator, &code, &.{}, 100_000);
}

test "verified_evm differential: comparison, bitwise, shifts, SAR, BYTE, and EIP-7939 CLZ" {
    const code = [_]u8{
        // CLZ(0) = 256, CLZ(1) = 255, CLZ(0x80 << 248) = 0
        0x5f, 0x1e, // CLZ(0) = 256
        0x60, 0x01, 0x1e, // CLZ(1) = 255
        0x01, // ADD = 511
        // SHL(248, 0x80) then CLZ -> 0
        0x60,
        0x80,
        0x60,
        0xf8,
        0x1b,
        0x1e,
        0x01,
        // SAR(4, -16) = -1
        0x60, 0x0f, 0x19, // NOT(15) = -16
        0x60, 0x04, 0x1d, // SAR(4, -16) = -1
        0x01,
        // SLT(-1, 1) = 1, SGT(1, -1) = 1
        0x60, 0x01, 0x5f, 0x19, 0x12, // SLT(-1, 1) = 1
        0x01,
        0x5f, 0x19, 0x60, 0x01, 0x13, // SGT(1, -1) = 1
        0x01,
        // BYTE(31, 0xabcd) = 0xcd
        0x61, 0xab, 0xcd, 0x60,
        0x1f, 0x1a, 0x01,
        // SHR(8, 0xabcd) = 0xab
        0x61, 0xab,
        0xcd, 0x60, 0x08, 0x1c, 0x01,
        // Return 32-byte result
        0x5f, 0x52, 0x60, 0x20, 0x5f,
        0xf3,
    };
    try checkAgainstMinimalAndDefault(testing.allocator, &code, &.{}, 100_000);
}

test "verified_evm differential: control flow loop, JUMPDEST, PC, MSIZE, GAS" {
    // Sum 1..10 using JUMPDEST + JUMPI loop, then mix in PC, MSIZE, and GAS
    const code = [_]u8{
        0x5f, // 0: acc = 0
        0x60, 0x0a, // 1..2: i = 10
        0x5b, // 3: JUMPDEST (loop)
        0x80, // 4: DUP1 (i)
        0x91, // 5: SWAP2 (acc, i, i)
        0x01, // 6: ADD (acc+i)
        0x90, // 7: SWAP1 (i, acc+i)
        0x60, 0x01, // 8..9: PUSH1 1
        0x90, // 10: SWAP1
        0x03, // 11: SUB (i-1)
        0x80, // 12: DUP1
        0x60, 0x03, // 13..14: PUSH1 3 (loop target)
        0x57, // 15: JUMPI
        0x50, // 16: POP (0)
        0x58, // 17: PC (= 17)
        0x01, // 18: ADD
        0x59, // 19: MSIZE (= 0)
        0x01, // 20: ADD
        0x5a, // 21: GAS
        0x01, // 22: ADD
        0x5f, 0x52, // 23..24: MSTORE(0, res)
        0x59, // 25: MSIZE (= 32)
        0x5f, 0x51, // 26..27: MLOAD(0)
        0x01, // 28: ADD
        0x5f, 0x52, // 29..30: MSTORE(0, res + 32)
        0x60, 0x20, 0x5f, 0xf3, // 31..34: RETURN(0, 32)
    };
    try checkAgainstMinimalAndDefault(testing.allocator, &code, &.{}, 100_000);
}

test "verified_evm differential: MSTORE8, overlapping MCOPY (forward & backward), and REVERT" {
    const code = [_]u8{
        // Write 0x01020304... at offset 0 via MSTORE8 & MSTORE
        0x63, 0x11, 0x22, 0x33, 0x44,
        0x5f, 0x52, // MSTORE(0, 0x00..11223344) -> bytes 28..31 = 11 22 33 44
        0x60, 0xaa, 0x60, 0x1b, 0x53, // MSTORE8(27, 0xaa)
        // Backward overlapping MCOPY: dst=29, src=27, len=5
        0x60, 0x05, 0x60, 0x1b, 0x60,
        0x1d, 0x5e,
        // Forward overlapping MCOPY: dst=26, src=28, len=6
        0x60, 0x06, 0x60,
        0x1c, 0x60, 0x1a, 0x5e,
        // REVERT(0, 40) returning exact expanded memory bytes
        0x60,
        0x28, 0x5f, 0xfd,
    };
    try checkAgainstMinimalAndDefault(testing.allocator, &code, &.{}, 100_000);
}

test "verified_evm differential: CALLDATALOAD, CALLDATASIZE, CALLDATACOPY, CODESIZE, CODECOPY, RETURNDATASIZE" {
    const calldata = [_]u8{ 0xde, 0xad, 0xbe, 0xef, 0x01, 0x02, 0x03 };
    const code = [_]u8{
        // CALLDATALOAD(2) -> zero-padded past end of calldata
        0x60, 0x02, 0x35,
        0x5f, 0x52, // MSTORE(0, ...)
        // CALLDATACOPY(32, 3, 10) -> 4 bytes from calldata + 6 zero bytes
        0x60, 0x0a,
        0x60, 0x03,
        0x60, 0x20,
        0x37,
        // CODECOPY(48, 0, 16)
        0x60,
        0x10, 0x5f,
        0x60, 0x30,
        0x39,
        // MSTORE(64, CALLDATASIZE + CODESIZE + RETURNDATASIZE)
        0x36,
        0x38, 0x01,
        0x3d, 0x01,
        0x60, 0x40,
        0x52,
        // RETURN(0, 96)
        0x60,
        0x60, 0x5f,
        0xf3,
    };
    try checkAgainstMinimalAndDefault(testing.allocator, &code, &calldata, 100_000);
}

test "verified_evm differential: exceptional halts (OOG, underflow, invalid jump, invalid opcode, RETURNDATACOPY OOB)" {
    // 1. Out of gas
    const oog_code = [_]u8{ 0x60, 0x01, 0x60, 0x02, 0x01, 0x00 };
    try checkAgainstMinimalAndDefault(testing.allocator, &oog_code, &.{}, 7);

    // 2. Stack underflow
    const underflow_code = [_]u8{ 0x60, 0x01, 0x01 };
    try checkAgainstMinimalAndDefault(testing.allocator, &underflow_code, &.{}, 10_000);

    // 3. Invalid jump into PUSH1 immediate byte (0x5b inside PUSH1 data!)
    const bad_jump_code = [_]u8{ 0x60, 0x05, 0x56, 0x00, 0x60, 0x5b, 0x00 };
    try checkAgainstMinimalAndDefault(testing.allocator, &bad_jump_code, &.{}, 10_000);

    // 4. Invalid opcode (0xfe)
    const invalid_op_code = [_]u8{ 0x60, 0x01, 0xfe };
    try checkAgainstMinimalAndDefault(testing.allocator, &invalid_op_code, &.{}, 10_000);

    // 5. EIP-211 RETURNDATACOPY out of bounds (returndata_len == 0, size == 1)
    const rdc_oob_code = [_]u8{ 0x60, 0x01, 0x5f, 0x5f, 0x3e, 0x00 };
    try checkAgainstMinimalAndDefault(testing.allocator, &rdc_oob_code, &.{}, 10_000);
}

test "verified_evm: host opcode boundary yields Status.host_op without mutating state" {
    const code = [_]u8{
        0x60, 0x20, // PUSH1 32
        0x5f, // PUSH0
        0x20, // KECCAK256 (host-delegated opcode)
    };
    var regs = [_]u64{ 0, 0, 10_000, 0, 1024, code.len, 0, 0, 0, 0 };
    var stack: [1024]u256 = undefined;
    var mem: [1024]u8 = @splat(0);
    var jd: [code.len]u8 = undefined;
    var empty: [1]u8 = .{0};
    verified_evm.markJumpDests(&code, code.len, &jd);

    const status = verified_evm.evmRun(&regs, &stack, &mem, &code, &jd, &empty, &empty);
    try testing.expectEqual(verified_evm.Status.host_op, status);
    try testing.expectEqual(@as(u64, 3), regs[verified_evm.reg_pc]);
    try testing.expectEqual(@as(u64, 2), regs[verified_evm.reg_sp]);
    try testing.expectEqual(@as(u64, 10_000 - 3 - 2), regs[verified_evm.reg_gas]);
    try testing.expectEqual(@as(u256, 32), stack[0]);
    try testing.expectEqual(@as(u256, 0), stack[1]);
}
