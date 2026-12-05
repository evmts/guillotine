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
    host_steps: usize = 0,
    mem_grows: usize = 0,

    fn deinit(self: *DifferentialResult, allocator: std.mem.Allocator) void {
        allocator.free(self.output);
    }
};

const HostConfig = struct {
    caller: primitives.Address,
    contract: primitives.Address,
    value: u256 = 0,
    initial_mem_cap: usize = 64 * 1024,
    max_mem_cap: usize = 0xFFFFE0,
};

const HostState = struct {
    storage: std.AutoHashMap(u256, u256),
    transient: std.AutoHashMap(u256, u256),
    warm_slots: std.AutoHashMap(u256, void),

    fn init(allocator: std.mem.Allocator) HostState {
        return .{
            .storage = std.AutoHashMap(u256, u256).init(allocator),
            .transient = std.AutoHashMap(u256, u256).init(allocator),
            .warm_slots = std.AutoHashMap(u256, void).init(allocator),
        };
    }

    fn deinit(self: *HostState) void {
        self.storage.deinit();
        self.transient.deinit();
        self.warm_slots.deinit();
    }
};

fn addressToU256(addr: primitives.Address) u256 {
    var result: u256 = 0;
    for (addr.bytes) |b| {
        result = (result << 8) | @as(u256, b);
    }
    return result;
}

fn memGasCost(byte_len: u64) u64 {
    const words = (byte_len + 31) / 32;
    return words * 3 + (words * words) / 512;
}

fn growMemBuffer(
    allocator: std.mem.Allocator,
    mem: *[]u8,
    regs: *[verified_evm.reg_count]u64,
    needed_cap: usize,
    max_cap: usize,
) !bool {
    if (needed_cap > max_cap) return false;
    var next_cap = mem.*.len;
    while (next_cap < needed_cap) {
        next_cap = @min(max_cap, @max(next_cap * 2, 64));
    }
    next_cap = (next_cap + 31) & ~@as(usize, 31);
    if (next_cap > max_cap) next_cap = max_cap;
    const grown = try allocator.alloc(u8, next_cap);
    @memcpy(grown[0..mem.*.len], mem.*);
    @memset(grown[mem.*.len..], 0);
    allocator.free(mem.*);
    mem.* = grown;
    regs[verified_evm.reg_mem_cap] = @intCast(next_cap);
    return true;
}

fn chargeAndExpandHostMem(
    allocator: std.mem.Allocator,
    regs: *[verified_evm.reg_count]u64,
    mem: *[]u8,
    max_cap: usize,
    offset: u256,
    size: u256,
    base_cost: u64,
) !bool {
    if (size == 0) {
        if (regs[verified_evm.reg_gas] < base_cost) return false;
        regs[verified_evm.reg_gas] -= base_cost;
        return true;
    }
    const end_res = @addWithOverflow(offset, size);
    if (end_res[1] != 0 or end_res[0] > max_cap) return false;
    const end_u64: u64 = @intCast(end_res[0]);
    const aligned_end = ((end_u64 + 31) / 32) * 32;
    const old_len = regs[verified_evm.reg_mem_len];
    const exp_cost: u64 = if (aligned_end > old_len) memGasCost(aligned_end) - memGasCost(old_len) else 0;
    const total = base_cost + exp_cost;
    if (regs[verified_evm.reg_gas] < total) return false;
    if (aligned_end > mem.*.len) {
        const ok = try growMemBuffer(allocator, mem, regs, @intCast(aligned_end), max_cap);
        if (!ok) return false;
    }
    regs[verified_evm.reg_gas] -= total;
    if (aligned_end > old_len) regs[verified_evm.reg_mem_len] = aligned_end;
    return true;
}

fn pushHostWord(regs: *[verified_evm.reg_count]u64, stack: *[1024]u256, cost: u64, val: u256) u8 {
    const sp = regs[verified_evm.reg_sp];
    if (sp >= 1024) {
        regs[verified_evm.reg_gas] = 0;
        return verified_evm.Status.stack_overflow;
    }
    if (regs[verified_evm.reg_gas] < cost) {
        regs[verified_evm.reg_gas] = 0;
        return verified_evm.Status.out_of_gas;
    }
    regs[verified_evm.reg_gas] -= cost;
    stack[@intCast(sp)] = val;
    regs[verified_evm.reg_sp] = sp + 1;
    regs[verified_evm.reg_pc] += 1;
    return verified_evm.Status.running;
}

fn stepHostStorageOp(
    op: u8,
    regs: *[verified_evm.reg_count]u64,
    stack: *[1024]u256,
    host: *HostState,
) !u8 {
    const sp = regs[verified_evm.reg_sp];
    switch (op) {
        0x54 => {
            if (sp < 1) {
                regs[verified_evm.reg_gas] = 0;
                return verified_evm.Status.stack_underflow;
            }
            const key = stack[@intCast(sp - 1)];
            const warm = host.warm_slots.contains(key);
            const cost: u64 = if (warm) 100 else 2100;
            if (regs[verified_evm.reg_gas] < cost) {
                regs[verified_evm.reg_gas] = 0;
                return verified_evm.Status.out_of_gas;
            }
            regs[verified_evm.reg_gas] -= cost;
            try host.warm_slots.put(key, {});
            stack[@intCast(sp - 1)] = host.storage.get(key) orelse 0;
            regs[verified_evm.reg_pc] += 1;
            return verified_evm.Status.running;
        },
        0x55 => {
            if (sp < 2) {
                regs[verified_evm.reg_gas] = 0;
                return verified_evm.Status.stack_underflow;
            }
            if (regs[verified_evm.reg_gas] <= 2300) {
                regs[verified_evm.reg_gas] = 0;
                return verified_evm.Status.out_of_gas;
            }
            const key = stack[@intCast(sp - 1)];
            const val = stack[@intCast(sp - 2)];
            const warm = host.warm_slots.contains(key);
            const current = host.storage.get(key) orelse 0;
            const access_cost: u64 = if (warm) 0 else 2100;
            const write_cost: u64 = if (current == val) 100 else if (current == 0) 20_000 else 2900;
            const total = access_cost + write_cost;
            if (regs[verified_evm.reg_gas] < total) {
                regs[verified_evm.reg_gas] = 0;
                return verified_evm.Status.out_of_gas;
            }
            regs[verified_evm.reg_gas] -= total;
            try host.warm_slots.put(key, {});
            try host.storage.put(key, val);
            regs[verified_evm.reg_sp] = sp - 2;
            regs[verified_evm.reg_pc] += 1;
            return verified_evm.Status.running;
        },
        0x5c => {
            if (sp < 1) {
                regs[verified_evm.reg_gas] = 0;
                return verified_evm.Status.stack_underflow;
            }
            if (regs[verified_evm.reg_gas] < 100) {
                regs[verified_evm.reg_gas] = 0;
                return verified_evm.Status.out_of_gas;
            }
            regs[verified_evm.reg_gas] -= 100;
            const key = stack[@intCast(sp - 1)];
            stack[@intCast(sp - 1)] = host.transient.get(key) orelse 0;
            regs[verified_evm.reg_pc] += 1;
            return verified_evm.Status.running;
        },
        0x5d => {
            if (sp < 2) {
                regs[verified_evm.reg_gas] = 0;
                return verified_evm.Status.stack_underflow;
            }
            if (regs[verified_evm.reg_gas] < 100) {
                regs[verified_evm.reg_gas] = 0;
                return verified_evm.Status.out_of_gas;
            }
            regs[verified_evm.reg_gas] -= 100;
            try host.transient.put(stack[@intCast(sp - 1)], stack[@intCast(sp - 2)]);
            regs[verified_evm.reg_sp] = sp - 2;
            regs[verified_evm.reg_pc] += 1;
            return verified_evm.Status.running;
        },
        else => return error.UnsupportedTestHostOpcode,
    }
}

fn stepHostOp(
    allocator: std.mem.Allocator,
    op: u8,
    regs: *[verified_evm.reg_count]u64,
    stack: *[1024]u256,
    mem: *[]u8,
    cfg: HostConfig,
    host: *HostState,
) !u8 {
    return switch (op) {
        0x30 => pushHostWord(regs, stack, 2, addressToU256(cfg.contract)),
        0x33 => pushHostWord(regs, stack, 2, addressToU256(cfg.caller)),
        0x34 => pushHostWord(regs, stack, 2, cfg.value),
        0x20 => blk: {
            const sp = regs[verified_evm.reg_sp];
            if (sp < 2) {
                regs[verified_evm.reg_gas] = 0;
                break :blk verified_evm.Status.stack_underflow;
            }
            const off = stack[@intCast(sp - 1)];
            const sz = stack[@intCast(sp - 2)];
            if (sz > cfg.max_mem_cap) {
                regs[verified_evm.reg_gas] = 0;
                break :blk verified_evm.Status.out_of_gas;
            }
            const sz_u64: u64 = @intCast(sz);
            const word_cost: u64 = 6 * ((sz_u64 + 31) / 32);
            const ok = try chargeAndExpandHostMem(allocator, regs, mem, cfg.max_mem_cap, off, sz, 30 + word_cost);
            if (!ok) {
                regs[verified_evm.reg_gas] = 0;
                break :blk verified_evm.Status.out_of_gas;
            }
            var digest: [32]u8 = undefined;
            const off_usize: usize = if (sz_u64 == 0) 0 else @intCast(off);
            const sz_usize: usize = @intCast(sz_u64);
            std.crypto.hash.sha3.Keccak256.hash(mem.*[off_usize .. off_usize + sz_usize], &digest, .{});
            stack[@intCast(sp - 2)] = std.mem.readInt(u256, &digest, .big);
            regs[verified_evm.reg_sp] = sp - 1;
            regs[verified_evm.reg_pc] += 1;
            break :blk verified_evm.Status.running;
        },
        0x54, 0x55, 0x5c, 0x5d => try stepHostStorageOp(op, regs, stack, host),
        else => error.UnsupportedTestHostOpcode,
    };
}

fn runVerifiedEvmComposed(
    allocator: std.mem.Allocator,
    code: []const u8,
    calldata: []const u8,
    gas_limit: u64,
    cfg: HostConfig,
) !DifferentialResult {
    var mem = try allocator.alloc(u8, cfg.initial_mem_cap);
    defer allocator.free(mem);
    @memset(mem, 0);
    var regs = [_]u64{ 0, 0, gas_limit, 0, cfg.initial_mem_cap, code.len, calldata.len, 0, 0, 0 };
    var stack: [1024]u256 = undefined;
    var host = HostState.init(allocator);
    defer host.deinit();

    const jd_len = if (code.len == 0) 1 else code.len;
    const valid_jd = try allocator.alloc(u8, jd_len);
    defer allocator.free(valid_jd);
    var dummy: [1]u8 = .{0};
    const code_ptr: [*]const u8 = if (code.len == 0) &dummy else code.ptr;
    const cd_ptr: [*]const u8 = if (calldata.len == 0) &dummy else calldata.ptr;
    verified_evm.markJumpDests(code_ptr, code.len, valid_jd.ptr);

    var host_steps: usize = 0;
    var mem_grows: usize = 0;
    var status: u8 = verified_evm.Status.running;
    while (status == verified_evm.Status.running) {
        status = verified_evm.evmRun(&regs, &stack, mem.ptr, code_ptr, valid_jd.ptr, cd_ptr, &dummy);
        if (status == verified_evm.Status.host_op) {
            const pc: usize = @intCast(regs[verified_evm.reg_pc]);
            status = try stepHostOp(allocator, code[pc], &regs, &stack, &mem, cfg, &host);
            host_steps += 1;
        } else if (status == verified_evm.Status.mem_cap_exceeded) {
            if (mem.len >= cfg.max_mem_cap) {
                regs[verified_evm.reg_gas] = 0;
                status = verified_evm.Status.out_of_gas;
            } else {
                const next_cap = @min(cfg.max_mem_cap, @max(mem.len * 2, 64));
                const ok = try growMemBuffer(allocator, &mem, &regs, next_cap, cfg.max_mem_cap);
                if (!ok) {
                    regs[verified_evm.reg_gas] = 0;
                    status = verified_evm.Status.out_of_gas;
                } else {
                    mem_grows += 1;
                    status = verified_evm.Status.running;
                }
            }
        }
    }

    const success = (status == verified_evm.Status.stop or status == verified_evm.Status.ret);
    const out_slice: []const u8 = if (status == verified_evm.Status.ret or status == verified_evm.Status.revert) blk: {
        const off: usize = @intCast(regs[verified_evm.reg_out_offset]);
        const sz: usize = @intCast(regs[verified_evm.reg_out_size]);
        break :blk mem[off .. off + sz];
    } else &.{};
    return .{
        .success = success,
        .gas_left = regs[verified_evm.reg_gas],
        .output = try allocator.dupe(u8, out_slice),
        .host_steps = host_steps,
        .mem_grows = mem_grows,
    };
}

fn checkAgainstMinimalAndDefaultWithConfig(
    allocator: std.mem.Allocator,
    code: []const u8,
    calldata: []const u8,
    frame_gas: u64,
    cfg: HostConfig,
) !DifferentialResult {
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

    // 1. Zean-verified EVM composed with concrete host + dynamic memory grower
    var vres = try runVerifiedEvmComposed(allocator, code, calldata, frame_gas, cfg);
    errdefer vres.deinit(allocator);

    // 2. MinimalEvm reference interpreter (deducts base 21_000 intrinsic gas)
    const minimal = try evm.tracer.MinimalEvm.initPtr(allocator);
    defer minimal.deinitPtr(allocator);
    try minimal.setBalance(cfg.caller, 10_000_000);
    try minimal.setCode(cfg.contract, code);
    const mres = try minimal.execute(
        code,
        @intCast(frame_gas + base_intrinsic),
        cfg.caller,
        cfg.contract,
        cfg.value,
        calldata,
    );

    try testing.expectEqual(mres.success, vres.success);
    try testing.expectEqual(mres.gas_left, vres.gas_left);
    try testing.expectEqualSlices(u8, mres.output, vres.output);

    // 3. Production DefaultEvm (Tier 1 TCO fused dispatch)
    var db = evm.Database.init(allocator);
    defer db.deinit();
    const code_hash = try db.set_code(code);
    try db.set_account(cfg.caller.bytes, .{
        .balance = 10_000_000,
        .nonce = 0,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    });
    try db.set_account(cfg.contract.bytes, .{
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
    var default_evm = try evm.DefaultEvm.init(allocator, &db, block_info, tx_ctx, 0, cfg.caller);
    defer default_evm.deinit();
    const tx_gas = frame_gas + base_intrinsic + calldata_gas;
    var dres = default_evm.call(.{
        .call = .{
            .caller = cfg.caller,
            .to = cfg.contract,
            .value = cfg.value,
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
    return vres;
}

fn checkAgainstMinimalAndDefault(
    allocator: std.mem.Allocator,
    code: []const u8,
    calldata: []const u8,
    frame_gas: u64,
) !void {
    const caller = primitives.Address.ZERO_ADDRESS;
    const contract = try primitives.Address.fromHex("0xc0de000000000000000000000000000000000000");
    var vres = try checkAgainstMinimalAndDefaultWithConfig(allocator, code, calldata, frame_gas, .{
        .caller = caller,
        .contract = contract,
    });
    defer vres.deinit(allocator);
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

test "verified_evm differential: Lean NonVacuity E2E witness (CALLVALUE + ADD + MSTORE + RETURN)" {
    // Exact bytecode from `GuillotineEthLib.NonVacuity.demoCode`:
    // CALLVALUE(100); PUSH1 42; ADD; PUSH0; MSTORE; PUSH1 32; PUSH0; RETURN
    const code = [_]u8{ 0x34, 0x60, 0x2a, 0x01, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 };
    const caller = try primitives.Address.fromHex("0x0000000000000000000000000000000000000000");
    const contract = try primitives.Address.fromHex("0x0101010101010101010101010101010101010101");
    var res = try checkAgainstMinimalAndDefaultWithConfig(testing.allocator, &code, &.{}, 1000, .{
        .caller = caller,
        .contract = contract,
        .value = 100,
    });
    defer res.deinit(testing.allocator);
    try testing.expect(res.success);
    try testing.expectEqual(@as(u64, 979), res.gas_left);
    try testing.expectEqual(@as(usize, 1), res.host_steps);
    try testing.expectEqual(@as(usize, 32), res.output.len);
    try testing.expectEqual(@as(u8, 0x8e), res.output[31]);
}

test "verified_evm differential: host-interleaved ADDRESS, CALLER, CALLVALUE, KECCAK256, SSTORE/SLOAD, TSTORE/TLOAD" {
    const code = [_]u8{
        // Mix ADDRESS + CALLER + CALLVALUE
        0x30, // ADDRESS
        0x33, // CALLER
        0x01, // ADD
        0x34, // CALLVALUE
        0x01, // ADD
        // Store into persistent slot 1 (cold SSTORE 0 -> nonzero: 22_100 gas)
        0x60, 0x01, // key = 1
        0x55, // SSTORE
        // Read slot 1 back (warm SLOAD: 100 gas) + cold slot 2 (2_100 gas)
        0x60,
        0x01,
        0x54,
        0x60,
        0x02,
        0x54,
        0x01, // ADD
        // Store into transient slot 7 (TSTORE: 100 gas), load back (TLOAD: 100 gas)
        0x60,
        0x07,
        0x5d,
        0x60,
        0x07,
        0x5c,
        // Write to memory[0..32] and hash with KECCAK256(0, 32)
        0x5f, 0x52, // MSTORE(0, val)
        0x60, 0x20, 0x5f, 0x20, // KECCAK256(0, 32)
        // Return 32-byte digest
        0x5f, 0x52, 0x60, 0x20,
        0x5f, 0xf3,
    };
    const caller = try primitives.Address.fromHex("0x1111111111111111111111111111111111111111");
    const contract = try primitives.Address.fromHex("0x2222222222222222222222222222222222222222");
    var res = try checkAgainstMinimalAndDefaultWithConfig(testing.allocator, &code, &.{}, 100_000, .{
        .caller = caller,
        .contract = contract,
        .value = 777,
    });
    defer res.deinit(testing.allocator);
    try testing.expect(res.success);
    try testing.expectEqual(@as(usize, 9), res.host_steps);
    try testing.expectEqual(@as(usize, 32), res.output.len);
}

test "verified_evm differential: Status.mem_cap_exceeded dynamic growth (64 B -> 1024 B)" {
    const code = [_]u8{
        // MSTORE(512, 0xdeadbeef) exceeds initial_mem_cap = 64
        0x63, 0xde, 0xad, 0xbe, 0xef,
        0x61, 0x02, 0x00, 0x52,
        // MCOPY(dst=640, src=512, len=32) triggers further growth
        0x60,
        0x20, 0x61, 0x02, 0x00, 0x61,
        0x02, 0x80, 0x5e,
        // RETURN(640, 32)
        0x60, 0x20,
        0x61, 0x02, 0x80, 0xf3,
    };
    const caller = primitives.Address.ZERO_ADDRESS;
    const contract = try primitives.Address.fromHex("0xc0de000000000000000000000000000000000000");
    var res = try checkAgainstMinimalAndDefaultWithConfig(testing.allocator, &code, &.{}, 100_000, .{
        .caller = caller,
        .contract = contract,
        .initial_mem_cap = 64,
        .max_mem_cap = 4096,
    });
    defer res.deinit(testing.allocator);
    try testing.expect(res.success);
    try testing.expect(res.mem_grows >= 1);
    try testing.expectEqual(@as(usize, 32), res.output.len);
    try testing.expectEqual(@as(u8, 0xef), res.output[31]);
}

test "verified_evm differential: Status.mem_cap_exceeded past 16 MiB cap & huge-offset OOG" {
    const caller = primitives.Address.ZERO_ADDRESS;
    const contract = try primitives.Address.fromHex("0xc0de000000000000000000000000000000000000");

    // 1. MLOAD(2^200): huge offset -> MemNeedsGrowth past 0xFFFFE0 -> OOG in all 3 EVMs
    const huge_mload = [_]u8{
        0x60, 0x01, 0x60, 0xc8, 0x1b, // PUSH1 1; PUSH1 200; SHL (= 2^200)
        0x51, // MLOAD
        0x00,
    };
    var r1 = try checkAgainstMinimalAndDefaultWithConfig(testing.allocator, &huge_mload, &.{}, 100_000, .{
        .caller = caller,
        .contract = contract,
        .initial_mem_cap = 1024,
        .max_mem_cap = 0xFFFFE0,
    });
    defer r1.deinit(testing.allocator);
    try testing.expect(!r1.success);
    try testing.expectEqual(@as(u64, 0), r1.gas_left);

    // 2. MSTORE(0x1000000, 1): immediately past 16 MiB (0xFFFFE0) -> OOG in all 3 EVMs
    const past_16mb = [_]u8{
        0x60, 0x01,
        0x63, 0x01, 0x00, 0x00, 0x00, // offset = 16 MiB
        0x52, // MSTORE
        0x00,
    };
    var r2 = try checkAgainstMinimalAndDefaultWithConfig(testing.allocator, &past_16mb, &.{}, 100_000, .{
        .caller = caller,
        .contract = contract,
        .initial_mem_cap = 1024,
        .max_mem_cap = 0xFFFFE0,
    });
    defer r2.deinit(testing.allocator);
    try testing.expect(!r2.success);
    try testing.expectEqual(@as(u64, 0), r2.gas_left);
}
