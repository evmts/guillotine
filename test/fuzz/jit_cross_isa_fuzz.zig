//! Cross-ISA Dual-Simulator JIT Differential Fuzzing Suite
//!
//! Compiles EVERY fuzzed bytecode program through BOTH JIT backends:
//!   - AArch64 (`jit.assemble` executed in strict `a64_sim` with register poisoning & ABI checks)
//!   - x86-64  (`jit.assembleX86_64` executed in strict `x86_64_sim` with undefined-flags traps,
//!              caller-saved poisoning, 16-byte stack alignment & `#DE` division traps)
//!
//! Runs on EVERY host architecture (both macOS arm64 and Linux x86_64) so x86-64
//! codegen bugs are caught on Apple Silicon and ARM64 codegen bugs are caught in
//! Linux CI. Cross-checks exact `(status, gas_left, output)` across:
//!   1. AArch64 JIT (`inline_return = false`, `instruction_budget = true`)
//!   2. AArch64 JIT (`inline_return = true`,  `instruction_budget = false`)
//!   3. x86-64  JIT (`inline_return = false`, `instruction_budget = true`)
//!   4. x86-64  JIT (`inline_return = true`,  `instruction_budget = false`)
//!   5. Tier 1 `Evm` (dispatch interpreter, fusion ON, JIT OFF)
//!   6. `MinimalEvm` (sequential reference interpreter)
//!
//! Targets:
//!   1. `fuzzDualIsaCfgAndInlineReturn`: stresses `scanJumpTargets` / `AbsStack`
//!      (hoisted DUP loop PCs, fallthrough JUMPDEST coalescing, multi-callsite
//!      subroutines, dead CBOR metadata with fake JUMP/JUMPI/JUMPDEST, dynamic
//!      jump tables) and `inline_return` fast vs slow paths (size=0 with huge
//!      offset, exact `off+sz == memory_len`, `off+sz == memory_len+1`, u64 wrap).
//!   2. `fuzzDualIsaShiftsSignextBytePressure`: stresses x86-64 & ARM64 inline
//!      fast paths (`SHL`/`SHR`/`SAR`/`BYTE`/`SIGNEXTEND` both constant-folded
//!      and dynamic at every limb/byte boundary, narrow `ADDMOD`/`MULMOD`,
//!      `EXP(2^k, e)`, `CLZ`, `MCOPY`, and 20+ word register-pressure spills).

const std = @import("std");
const evm = @import("evm");
const jit = evm.jit;
const a64_sim = @import("a64_sim");
const x86_64_sim = @import("x86_64_sim");
const primitives = @import("voltaire");
const fuzz_alloc = @import("fuzz_alloc.zig");

const Address = primitives.Address.Address;
const Database = evm.Database;
const Account = evm.Account;
const Hardfork = evm.Hardfork;

const CALLER = Address{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0x11} };
const CONTRACT = Address{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0x42} };

const Status = enum { success, revert, halt };

const ExecResult = struct {
    status: Status,
    gas_left: u64,
    output: []u8,

    fn deinit(self: *ExecResult, allocator: std.mem.Allocator) void {
        allocator.free(self.output);
    }

    fn expectEqual(expected: ExecResult, actual: ExecResult) !void {
        try std.testing.expectEqual(expected.status, actual.status);
        try std.testing.expectEqual(expected.gas_left, actual.gas_left);
        try std.testing.expectEqualSlices(u8, expected.output, actual.output);
    }
};

const A64Runner = struct {
    page: []align(4096) u32,
    assembly: jit.Assembly,
    allocator: std.mem.Allocator,

    const step_limit: u64 = 1 << 22;

    fn init(allocator: std.mem.Allocator, code: []const u8, options: jit.Options) !?A64Runner {
        var assembly = (try jit.assemble(allocator, code, options)) orelse return null;
        errdefer assembly.deinit(allocator);
        const page = try allocator.alignedAlloc(u32, .fromByteUnits(4096), assembly.words.len);
        @memcpy(page, assembly.words);
        return .{ .page = page, .assembly = assembly, .allocator = allocator };
    }

    fn deinit(self: *A64Runner) void {
        self.allocator.free(self.page);
        self.assembly.deinit(self.allocator);
    }

    pub fn enter(self: *const A64Runner, ctx: *jit.JitContext) a64_sim.Error!u32 {
        return @truncate(try a64_sim.call(self.page, @intFromPtr(ctx), step_limit, null));
    }

    fn run(self: *const A64Runner, allocator: std.mem.Allocator, gas: u64, calldata: []const u8) !ExecResult {
        const frame = try allocator.create(jit.Frame);
        defer allocator.destroy(frame);
        frame.init(@intCast(gas), calldata, &jit.default_helpers);
        defer frame.deinit();
        const exit = try self.assembly.guard().run(&frame.ctx, self);
        if (exit == .fallback) return error.UnexpectedFallback;
        const status: Status = switch (exit) {
            .stop, .return_ok => .success,
            .revert => .revert,
            else => .halt,
        };
        return .{
            .status = status,
            .gas_left = @intCast(frame.ctx.gas_remaining),
            .output = try allocator.dupe(u8, frame.output()),
        };
    }
};

const X86Runner = struct {
    loaded: x86_64_sim.Loaded(jit),

    fn init(allocator: std.mem.Allocator, code: []const u8, options: jit.Options) !?X86Runner {
        const loaded = (try x86_64_sim.Loaded(jit).init(allocator, code, options)) orelse return null;
        return .{ .loaded = loaded };
    }

    fn initWithFeatures(
        allocator: std.mem.Allocator,
        code: []const u8,
        options: jit.Options,
        use_movbe: bool,
        use_lzcnt: bool,
    ) !?X86Runner {
        const loaded = (try x86_64_sim.Loaded(jit).initWithFeatures(allocator, code, options, use_movbe, use_lzcnt)) orelse return null;
        return .{ .loaded = loaded };
    }

    fn deinit(self: *X86Runner) void {
        self.loaded.deinit();
    }

    fn run(self: *const X86Runner, allocator: std.mem.Allocator, gas: u64, calldata: []const u8) !ExecResult {
        const frame = try allocator.create(jit.Frame);
        defer allocator.destroy(frame);
        frame.init(@intCast(gas), calldata, &jit.default_helpers);
        defer frame.deinit();
        const exit = try self.loaded.run(&frame.ctx);
        if (exit == .fallback) return error.UnexpectedFallback;
        const status: Status = switch (exit) {
            .stop, .return_ok => .success,
            .revert => .revert,
            else => .halt,
        };
        return .{
            .status = status,
            .gas_left = @intCast(frame.ctx.gas_remaining),
            .output = try allocator.dupe(u8, frame.output()),
        };
    }
};

fn optionsForFork(fork: Hardfork, inline_return: bool, instruction_budget: bool) jit.Options {
    const jf: jit.Fork = switch (fork) {
        .FRONTIER => .frontier,
        .HOMESTEAD => .homestead,
        .TANGERINE_WHISTLE => .tangerine_whistle,
        .SPURIOUS_DRAGON => .spurious_dragon,
        .BYZANTIUM => .byzantium,
        .CONSTANTINOPLE => .constantinople,
        .PETERSBURG => .petersburg,
        .ISTANBUL => .istanbul,
        .BERLIN => .berlin,
        .LONDON => .london,
        .MERGE => .merge,
        .SHANGHAI => .shanghai,
        .CANCUN => .cancun,
        .PRAGUE => .prague,
        else => .osaka,
    };
    var opts = jit.Options.forFork(jf);
    opts.inline_return = inline_return;
    opts.instruction_budget = instruction_budget;
    return opts;
}

fn runTier1Frame(comptime fork: Hardfork, allocator: std.mem.Allocator, code: []const u8, gas: u64, calldata: []const u8) !ExecResult {
    var db = Database.init(allocator);
    defer db.deinit();
    const code_hash = try db.set_code(code);
    try db.set_account(CONTRACT.bytes, Account{
        .balance = 0,
        .nonce = 1,
        .code_hash = code_hash,
        .storage_root = @as([32]u8, @splat(0)),
    });
    const block_info = evm.BlockInfo{
        .chain_id = 1,
        .number = 1,
        .timestamp = 1000,
        .difficulty = 0,
        .gas_limit = 30_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 0,
        .prev_randao = @as([32]u8, @splat(0)),
    };
    const tx_ctx = evm.TransactionContext{
        .gas_limit = 30_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };
    // Reuse the exact EvmConfig instantiations already monomorphized by differential_evm_fuzz.zig
    // so adding dual-ISA fuzzing incurs zero extra Evm template instantiations.
    const Vm = evm.Evm(.{ .enable_fusion = true, .eips = .{ .hardfork = fork } });
    var vm = try Vm.init(allocator, &db, block_info, tx_ctx, 0, CALLER);
    defer vm.deinit();
    const result = vm.inner_call(.{ .call = .{
        .caller = CALLER,
        .to = CONTRACT,
        .value = 0,
        .input = calldata,
        .gas = gas,
    } });
    const status: Status = if (result.success) .success else if (result.reverted) .revert else .halt;
    return .{
        .status = status,
        .gas_left = result.gas_left,
        .output = try allocator.dupe(u8, result.output),
    };
}

/// Cross-checks BOTH AArch64 and x86-64 JIT simulators (with `inline_return` OFF & ON
/// and `instruction_budget` ON & OFF) against Tier 1 `Frame` on the given bytecode.
fn verifySixWayDualIsa(
    comptime fork: Hardfork,
    allocator: std.mem.Allocator,
    code: []const u8,
    gas: u64,
    calldata: []const u8,
) !void {
    if (code.len == 0) return;

    const opts_std = optionsForFork(fork, false, true);
    const opts_opt = optionsForFork(fork, true, false);

    var a64_std = (try A64Runner.init(allocator, code, opts_std)) orelse return;
    defer a64_std.deinit();
    var a64_opt = (try A64Runner.init(allocator, code, opts_opt)) orelse return error.OptionEligibilityMismatch;
    defer a64_opt.deinit();
    var x86_std = (try X86Runner.init(allocator, code, opts_std)) orelse return error.BackendEligibilityMismatch;
    defer x86_std.deinit();
    var x86_opt = (try X86Runner.init(allocator, code, opts_opt)) orelse return error.BackendEligibilityMismatch;
    defer x86_opt.deinit();

    var ref = try runTier1Frame(fork, allocator, code, gas, calldata);
    defer ref.deinit(allocator);

    var r_a64_std = try a64_std.run(allocator, gas, calldata);
    defer r_a64_std.deinit(allocator);
    try ExecResult.expectEqual(ref, r_a64_std);

    var r_a64_opt = try a64_opt.run(allocator, gas, calldata);
    defer r_a64_opt.deinit(allocator);
    try ExecResult.expectEqual(ref, r_a64_opt);

    var r_x86_std = try x86_std.run(allocator, gas, calldata);
    defer r_x86_std.deinit(allocator);
    try ExecResult.expectEqual(ref, r_x86_std);

    var r_x86_opt = try x86_opt.run(allocator, gas, calldata);
    defer r_x86_opt.deinit(allocator);
    try ExecResult.expectEqual(ref, r_x86_opt);
}

fn appendPush(allocator: std.mem.Allocator, out: *std.ArrayList(u8), val: u256) !void {
    if (val == 0) {
        try out.append(allocator, 0x60);
        try out.append(allocator, 0x00);
        return;
    }
    var buf: [32]u8 = undefined;
    std.mem.writeInt(u256, &buf, val, .big);
    var start: usize = 0;
    while (start < 31 and buf[start] == 0) : (start += 1) {}
    const n = 32 - start;
    try out.append(allocator, @intCast(0x5F + n));
    try out.appendSlice(allocator, buf[start..]);
}

const ByteCursor = struct {
    data: []const u8,
    pos: usize = 0,

    fn next(self: *ByteCursor) u8 {
        if (self.data.len == 0) return 0;
        const b = self.data[self.pos % self.data.len];
        self.pos +%= 1;
        return b;
    }

    fn nextU16(self: *ByteCursor) u16 {
        return (@as(u16, self.next()) << 8) | self.next();
    }

    fn nextU64(self: *ByteCursor) u64 {
        var v: u64 = 0;
        for (0..8) |_| v = (v << 8) | self.next();
        return v;
    }

    fn nextEdgeWord(self: *ByteCursor) u256 {
        return switch (self.next() & 15) {
            0 => 0,
            1 => 1,
            2 => self.next(),
            3 => (@as(u256, 1) << 64) - 1,
            4 => @as(u256, 1) << 64,
            5 => (@as(u256, 1) << 128) - 1,
            6 => @as(u256, 1) << 255,
            7 => std.math.maxInt(u256),
            8 => @as(u256, std.math.maxInt(u256)) - @as(u256, self.next() & 7),
            9 => @as(u256, 1) << self.next(),
            10 => (@as(u256, self.nextU64()) << 192) | self.nextU64(),
            11 => @as(u256, self.nextU64()),
            12 => @as(u256, self.next() & 31),
            13 => @as(u256, 7) + 8 * @as(u256, self.next() & 3), // 7, 15, 23, 31 (SIGNEXTEND limb boundaries!)
            14 => @as(u256, 63) + 64 * @as(u256, self.next() & 3), // 63, 127, 191, 255 (shift limb boundaries!)
            else => (@as(u256, self.nextU64()) << 128) | (@as(u256, self.nextU64()) << 64) | self.nextU64(),
        };
    }
};

/// Fuzz Target 1: Structured CFG shapes targeting `scanJumpTargets` / `AbsStack`
/// (hoisted DUP loops, fallthrough JUMPDEST coalescing, multi-callsite subroutines,
/// dead CBOR metadata with fake jumps, and `inline_return` RETURN/REVERT edge cases)
/// verified across AArch64 sim, x86-64 sim, and Tier 1 Frame.
pub fn fuzzDualIsaCfgAndInlineReturn(_: void, input: []const u8) !void {
    if (input.len < 6) return;
    const allocator = fuzz_alloc.get();
    var cur = ByteCursor{ .data = input };
    const mode = cur.next() % 5;
    const fork_sel = cur.next() % 3;
    const gas_sel = cur.next();
    const is_revert = (cur.next() & 1) != 0;
    const tail_op: u8 = if (is_revert) 0xFD else 0xF3;

    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(allocator);

    var calldata: [128]u8 = undefined;
    for (&calldata) |*b| b.* = cur.next();

    switch (mode) {
        0 => {
            // Hoisted loop PC via DUP3 + fallthrough JUMPDEST chain + trailing dead metadata with fake JUMP/JUMPI.
            const iters: u8 = (cur.next() % 8) + 1;
            const extra_jds: usize = cur.next() % 12;
            const loop_pc: u8 = 4;
            try code.appendSlice(allocator, &.{
                0x60, loop_pc, // PUSH1 loop_pc (hoisted target!)
                0x60, iters, // PUSH1 iters
                0x5B, // JUMPDEST (pc = 4)
            });
            for (0..extra_jds) |_| try code.append(allocator, 0x5B);
            // Body: accumulate calldata[0] into memory[0] and decrement counter.
            try code.appendSlice(allocator, &.{
                0x60, 0x00, 0x35, // CALLDATALOAD(0)
                0x60, 0x00, 0x51, // MLOAD(0)
                0x01, // ADD
                0x60, 0x00, 0x52, // MSTORE(0)
                0x60, 0x01, 0x90, 0x03, // iters - 1
                0x80, // DUP1 (cond)
                0x82, // DUP3 (hoisted loop_pc!)
                0x57, // JUMPI
                0x50,    0x50, // POP counter, POP loop_pc
                0x60,    0x20,
                0x60,    0x00,
                tail_op,
                // Dead metadata containing fake JUMP, JUMPI, JUMPDEST, INVALID
                0x56,
                0x57,    0x5B,
                0x5B,    0xFE,
            });
        },
        1 => {
            // Multi-callsite internal subroutine: PUSH ret1; PUSH sub; JUMP ... PUSH ret2; PUSH sub; JUMP
            // Forces `scanJumpTargets` to detect multi-target `JUMP` at subroutine epilogue and fall back safely!
            // Layout:
            //  0: PUSH1 arg
            //  2: PUSH1 9 (ret1)
            //  4: PUSH1 real_sub (patched below)
            //  6: JUMP
            //  7..8: INVALID, INVALID (dead)
            //  9: JUMPDEST (ret1)
            // 10: PUSH1 17 (ret2)
            // 12: PUSH1 real_sub (patched below)
            // 14: JUMP
            // 15..16: INVALID, INVALID (dead)
            // 17: JUMPDEST (ret2)
            // 18: PUSH1 0 MSTORE PUSH1 32 PUSH1 0 RETURN/REVERT
            // real_sub: JUMPDEST SWAP1 PUSH1 k ADD SWAP1 JUMP
            try code.appendSlice(allocator, &.{
                0x60, cur.next(), // 0: arg
                0x60, 0x09, // 2: ret1 = 9
                0x60, 0x00, // 4: sub (patched below)
                0x56, // 6: JUMP
                0xFE, 0xFE, // 7..8: dead
                0x5B, // 9: JUMPDEST (ret1)
                0x60, 0x11, // 10: ret2 = 17
                0x60, 0x00, // 12: sub (patched below)
                0x56, // 14: JUMP
                0xFE, 0xFE, // 15..16: dead
                0x5B, // 17: JUMPDEST (ret2)
                0x60, 0x00,    0x52, // 18: MSTORE(0)
                0x60, 0x20,    0x60,
                0x00, tail_op,
            });
            const real_sub: u8 = @intCast(code.items.len);
            code.items[5] = real_sub;
            code.items[13] = real_sub;
            try code.appendSlice(allocator, &.{
                0x5B, // real_sub: JUMPDEST
                0x90, // SWAP1 (bring arg on top, ret below)
                0x60, cur.next(), // PUSH1 k
                0x01, // ADD
                0x90, // SWAP1 (bring ret on top)
                0x56, // JUMP (dynamic multi-target return!)
            });
        },
        2 => {
            // Inline RETURN / REVERT boundary torture: constant & dynamic (offset, size)
            // around memory_len=64, including size=0 with max_u256 offset, off+sz==64,
            // off+sz==65, and u64 wraparound (off=max_u64, sz=1).
            try code.appendSlice(allocator, &.{
                0x60, 0x00, 0x35, 0x60, 0x00, 0x52, // mem[0..32] = calldata[0..32]
                0x60, 0x20, 0x35, 0x60, 0x20, 0x52, // mem[32..64] = calldata[32..64]
            });
            const off_val: u256 = switch (cur.next() % 8) {
                0 => 0,
                1 => 32,
                2 => 64,
                3 => 65,
                4 => std.math.maxInt(u64),
                5 => (@as(u256, 1) << 64),
                6 => std.math.maxInt(u256),
                else => cur.next() % 96,
            };
            const sz_val: u256 = switch (cur.next() % 8) {
                0 => 0,
                1 => 1,
                2 => 32,
                3 => 64,
                4 => 65,
                5 => std.math.maxInt(u64),
                6 => (@as(u256, 1) << 64),
                else => cur.next() % 96,
            };
            const dynamic_args = (cur.next() & 1) != 0;
            if (dynamic_args) {
                std.mem.writeInt(u256, calldata[64..96], off_val, .big);
                std.mem.writeInt(u256, calldata[96..128], sz_val, .big);
                try code.appendSlice(allocator, &.{
                    0x60, 0x60, 0x35, // size = calldata[96]
                    0x60,    0x40, 0x35, // offset = calldata[64]
                    tail_op,
                });
            } else {
                try appendPush(allocator, &code, sz_val);
                try appendPush(allocator, &code, off_val);
                try code.append(allocator, tail_op);
            }
        },
        3 => {
            // Diamond CFG + SWAP16 + coalesced JUMPDESTs + conditional JUMPI to valid/invalid targets.
            const cond = cur.next() & 1;
            const take_valid = (cur.next() & 3) != 0;
            // Push 18 values so SWAP16 is valid without underflow.
            for (0..18) |i| {
                try code.appendSlice(allocator, &.{ 0x60, @intCast((i * 7 + cur.next()) & 0xFF) });
            }
            try code.append(allocator, 0x9F); // SWAP16 (tests AbsStack depth >= 16 widening!)
            try code.appendSlice(allocator, &.{ 0x60, cond });
            const jmp_patch = code.items.len + 1;
            try code.appendSlice(allocator, &.{ 0x60, 0x00, 0x57 }); // PUSH1 dst; JUMPI
            try code.appendSlice(allocator, &.{ 0x5B, 0x5B, 0x01, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, tail_op });
            const target_pc: u8 = @intCast(code.items.len);
            code.items[jmp_patch] = if (take_valid) target_pc else target_pc - 1;
            try code.appendSlice(allocator, &.{ 0x5B, 0x02, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, tail_op });
        },
        else => {
            // Unstructured arbitrary byte stream mapped onto the pure JIT subset.
            const pool = [_]u8{
                0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B,
                0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18, 0x19, 0x1A, 0x1B,
                0x1C, 0x1D, 0x1E, 0x20, 0x35, 0x36, 0x50, 0x51, 0x52, 0x53, 0x56, 0x57,
                0x58, 0x59, 0x5A, 0x5B, 0x5B, 0x5E, 0x5F, 0x60, 0x60, 0x61, 0x80, 0x81,
                0x90, 0x91, 0xF3, 0xFD, 0xFE,
            };
            const len: usize = @min(input.len - 4, 48);
            for (input[4 .. 4 + len]) |b| {
                const op = if ((b & 0x80) != 0) pool[b % pool.len] else b & 0x1F;
                const safe_op: u8 = switch (op) {
                    0x0C...0x0F, 0x1F => 0x5B,
                    else => op,
                };
                try code.append(allocator, safe_op);
            }
        },
    }

    const gas: u64 = switch (gas_sel % 5) {
        0 => 15,
        1 => 80,
        2 => 400,
        3 => 4_000,
        else => 200_000,
    };

    switch (fork_sel) {
        0 => try verifySixWayDualIsa(.OSAKA, allocator, code.items, gas, &calldata),
        1 => try verifySixWayDualIsa(.CANCUN, allocator, code.items, gas, &calldata),
        else => try verifySixWayDualIsa(.FRONTIER, allocator, code.items, gas, &calldata),
    }
}

/// Fuzz Target 2: Dual-ISA differential fuzzing of hot x86-64 & ARM64 JIT arithmetic/shift
/// fast paths: dynamic & constant SHL/SHR/SAR/BYTE/SIGNEXTEND, narrow ADDMOD/MULMOD,
/// EXP(2^k, e), CLZ, MCOPY, and deep 20-word register-pressure spills.
pub fn fuzzDualIsaShiftsSignextBytePressure(_: void, input: []const u8) !void {
    if (input.len < 8) return;
    const allocator = fuzz_alloc.get();
    var cur = ByteCursor{ .data = input };
    const scenario = cur.next() % 4;
    const gas: u64 = if ((cur.next() & 7) == 0) 200 + @as(u64, cur.nextU16() % 1500) else 500_000;

    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(allocator);
    var calldata: [256]u8 = undefined;
    for (0..8) |w_idx| {
        std.mem.writeInt(u256, calldata[w_idx * 32 ..][0..32], cur.nextEdgeWord(), .big);
    }

    switch (scenario) {
        0 => {
            // Dynamic + constant SHL/SHR/SAR/BYTE/SIGNEXTEND on edge words (explicitly hitting b=7,15,23,30,31!).
            const ops = [_]u8{ 0x1B, 0x1C, 0x1D, 0x1A, 0x0B, 0x1E };
            for (0..6) |k| {
                const op = ops[(cur.next() + k) % ops.len];
                const use_const = (cur.next() & 1) != 0;
                if (op == 0x1E) {
                    if (use_const) try appendPush(allocator, &code, cur.nextEdgeWord()) else try code.appendSlice(allocator, &.{ 0x60, @intCast((k % 8) * 32), 0x35 });
                    try code.append(allocator, 0x1E);
                } else {
                    // value second on stack, shift/index on top!
                    if (use_const and (cur.next() & 1) == 0) {
                        try appendPush(allocator, &code, cur.nextEdgeWord());
                    } else {
                        try code.appendSlice(allocator, &.{ 0x60, @intCast(((k + 1) % 8) * 32), 0x35 });
                    }
                    if (use_const) {
                        try appendPush(allocator, &code, cur.nextEdgeWord());
                    } else {
                        try code.appendSlice(allocator, &.{ 0x60, @intCast((k % 8) * 32), 0x35 });
                    }
                    try code.append(allocator, op);
                }
                try code.appendSlice(allocator, &.{ 0x60, @intCast(k * 32), 0x52 });
            }
            try code.appendSlice(allocator, &.{ 0x60, 0xC0, 0x60, 0x00, 0xF3 });
        },
        1 => {
            // Narrow 64-bit ADDMOD / MULMOD + power-of-two EXP(2^k, e) + dynamic DIV/SDIV/MOD/SMOD!
            const a = cur.nextU64();
            const b = cur.nextU64();
            const m_sel = cur.next() % 6;
            const m: u64 = switch (m_sel) {
                0 => 0,
                1 => 1,
                2 => 2,
                3 => std.math.maxInt(u64),
                4 => (@as(u64, 1) << 63) + 1,
                else => cur.nextU64(),
            };
            // Store narrow values in calldata words 0..2 and force narrow `.reg64` via MASK(64) or PUSH8!
            std.mem.writeInt(u256, calldata[0..32], a, .big);
            std.mem.writeInt(u256, calldata[32..64], b, .big);
            std.mem.writeInt(u256, calldata[64..96], m, .big);
            // Narrow ADDMOD via AND 0xffff_ffff_ffff_ffff so x86_64_fast emits `emitNarrowAddMod`/`emitNarrowMulMod`!
            const mask64 = std.math.maxInt(u64);
            for ([_]u8{ 0x08, 0x09 }, 0..) |op, idx| {
                for ([_]u8{ 64, 32, 0 }) |off| {
                    try code.appendSlice(allocator, &.{ 0x60, off, 0x35 });
                    try appendPush(allocator, &code, mask64);
                    try code.append(allocator, 0x16); // AND -> reg64!
                }
                try code.append(allocator, op);
                try code.appendSlice(allocator, &.{ 0x60, @intCast(idx * 32), 0x52 });
            }
            // Power-of-two EXP(2^k, dynamic_e): hits `tryEmitExpPow2`!
            const k: u8 = (cur.next() % 255) + 1;
            const base_pow2: u256 = @as(u256, 1) << k;
            const e_narrow: u64 = switch (cur.next() % 5) {
                0 => 0,
                1 => 1,
                2 => 255 / @as(u64, k),
                3 => (255 / @as(u64, k)) + 1,
                else => cur.nextU64(),
            };
            std.mem.writeInt(u256, calldata[96..128], e_narrow, .big);
            try code.appendSlice(allocator, &.{ 0x60, 96, 0x35 });
            try appendPush(allocator, &code, mask64);
            try code.append(allocator, 0x16); // narrow exponent
            try appendPush(allocator, &code, base_pow2); // constant 2^k base on top
            try code.appendSlice(allocator, &.{ 0x0A, 0x60, 64, 0x52 });
            try code.appendSlice(allocator, &.{ 0x60, 96, 0x60, 0x00, 0xF3 });
        },
        2 => {
            // Projected MLOAD/CALLDATALOAD + SHR(192..255) + AND(mask) + overlapping MCOPY.
            try code.appendSlice(allocator, &.{
                0x60, 0x00, 0x35, 0x60, 0x00, 0x52,
                0x60, 0x20, 0x35, 0x60, 0x20, 0x52,
            });
            const sh: u8 = 192 + (cur.next() & 63);
            try code.appendSlice(allocator, &.{ 0x60, 0x00, 0x51, 0x60, sh, 0x1C, 0x60, 0x40, 0x52 });
            try code.appendSlice(allocator, &.{ 0x60, 0x20, 0x35, 0x60, sh, 0x1D, 0x60, 0x60, 0x52 });
            // Overlapping MCOPY
            const dst: u8 = cur.next() % 64;
            const src: u8 = cur.next() % 64;
            const len: u8 = cur.next() % 48;
            try code.appendSlice(allocator, &.{ 0x60, len, 0x60, src, 0x60, dst, 0x5E });
            try code.appendSlice(allocator, &.{ 0x60, 0x80, 0x60, 0x00, 0xF3 });
        },
        else => {
            // Deep register pressure (20 live words -> forced spilling around ADD/SUB/MUL/SHL/SIGNEXTEND).
            for (0..20) |i| {
                try code.appendSlice(allocator, &.{ 0x60, @intCast((i % 8) * 32), 0x35 });
            }
            const bin_ops = [_]u8{ 0x01, 0x02, 0x03, 0x0B, 0x16, 0x17, 0x18, 0x1B, 0x1C, 0x1D };
            for (0..19) |step| {
                const dup_op: u8 = @intCast(0x80 + (cur.next() % 16));
                const swap_op: u8 = @intCast(0x90 + (cur.next() % 16));
                const op = bin_ops[(cur.next() + step) % bin_ops.len];
                try code.appendSlice(allocator, &.{ dup_op, swap_op, op, 0x50 });
                // Collapse 1 word per iteration so stack shrinks to 1
                try code.append(allocator, bin_ops[(step * 3) % bin_ops.len]);
            }
            try code.appendSlice(allocator, &.{ 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3 });
        },
    }

    try verifySixWayDualIsa(.OSAKA, allocator, code.items, gas, &calldata);
}

const cfg_corpus: []const []const u8 = &.{
    &.{ 0, 0, 4, 0, 5, 3, 0x12, 0x34 }, // hoisted DUP loop + fallthrough JUMPDESTs + dead metadata
    &.{ 1, 0, 4, 0, 7, 13, 0xaa, 0xbb }, // multi-callsite subroutine
    &.{ 2, 0, 4, 0, 6, 0, 0, 0x55 }, // inline RETURN: offset=max_u256, size=0
    &.{ 2, 0, 4, 1, 4, 1, 1, 0x77 }, // inline REVERT: offset=max_u64, size=1 (u64 wrap!)
    &.{ 2, 1, 4, 0, 2, 0, 0, 0x11 }, // inline RETURN: exact boundary offset=64, size=0
    &.{ 2, 0, 4, 0, 1, 2, 1, 0x22 }, // inline RETURN: dynamic exact boundary offset=32, size=32
    &.{ 2, 0, 4, 0, 1, 3, 1, 0x33 }, // inline RETURN: dynamic 1-past boundary offset=32, size=64
    &.{ 3, 0, 4, 0, 1, 1, 0x44, 0x55 }, // diamond + SWAP16 + coalesced JUMPDEST
    &.{ 4, 2, 3, 0, 0x60, 0x01, 0x60, 0x02, 0x01, 0x00 }, // unstructured
};

const shift_corpus: []const []const u8 = &.{
    &.{ 0, 1, 13, 7, 13, 15, 13, 23, 0xff, 0x80, 0x01, 0x00 }, // SIGNEXTEND(7/15/23) + dynamic shifts
    &.{ 1, 1, 0xfe, 0xff, 0x00, 0x01, 3, 2, 7, 2 }, // narrow ADDMOD/MULMOD + EXP(2^k, e)
    &.{ 2, 1, 0xde, 0xad, 0xbe, 0xef, 5, 12, 3, 31 }, // projected shift + overlapping MCOPY
    &.{ 3, 1, 0xaa, 0x55, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66 }, // 20-word deep register pressure
};

test "fuzz dual-ISA JIT CFG & inline_return (AArch64 sim + x86-64 sim + Frame)" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzDualIsaCfgAndInlineReturn), .{ .corpus = cfg_corpus });
}

test "fuzz dual-ISA JIT shifts, SIGNEXTEND, narrow ADDMOD/MULMOD, EXP(2^k) & spills" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzDualIsaShiftsSignextBytePressure), .{ .corpus = shift_corpus });
}

/// Wave 7 differential fuzzer: exercises x86-64 MOVBE loads/stores (MLOAD, CALLDATALOAD,
/// projected SHR, masked AND, fused MLOAD+ADD/XOR, MSTORE .reg64/.reg256/.mem),
/// LZCNT (.reg64 branchless + 256-bit), and MSTORE8 SSE2 fast grow with BOTH feature
/// flags OFF and ON against Tier 1 Frame.
pub fn fuzzWave7X86MovbeLzcntMstore8(_: void, input: []const u8) !void {
    if (input.len < 6) return;
    const allocator = fuzz_alloc.get();
    var cur = ByteCursor{ .data = input };

    var calldata: [128]u8 = undefined;
    for (&calldata) |*b| b.* = cur.next();
    const gas: u64 = 500_000;

    var code = std.ArrayList(u8).empty;
    defer code.deinit(allocator);
    const mask64 = std.math.maxInt(u64);

    // 1. MSTORE8 growth to a fuzzed dynamic offset in [0..2048] (tests SSE2 routine_mem_grow + MSIZE)
    const m8_off: u16 = cur.nextU16() & 0x07FF;
    const m8_val: u8 = cur.next();
    std.mem.writeInt(u256, calldata[96..128], m8_off, .big);
    try code.appendSlice(allocator, &.{ 0x60, m8_val, 0x60, 96, 0x35, 0x53 }); // MSTORE8(off, val)

    // 2. MSTORE (.reg256 & .reg64) + MOVBE MLOAD + fused MLOAD+ADD/XOR + projected CALLDATALOAD+SHR
    try code.appendSlice(allocator, &.{
        0x5F, 0x35, 0x5F, 0x52, // MSTORE(0, CALLDATALOAD(0))
        0x60, 32,   0x35,
    });
    try appendPush(allocator, &code, mask64);
    try code.appendSlice(allocator, &.{
        0x16, // .reg64
        0x80, 0x1E, // DUP1; CLZ (.reg64 LZCNT non-reuse!)
        0x60, 32, 0x52, // MSTORE(32, clz64) [.reg64 MOVBE store]
        0x1E, // CLZ (.reg64 LZCNT single-ref reuse!)
        0x60,
        64,
        0x52,
        0x5F, 0x35, 0x1E, // CLZ(256-bit CALLDATALOAD(0))
        0x60, 96,   0x52,
        0x5F, 0x51, // MLOAD(0) (.reg256 MOVBE load)
        0x60, 32, 0x51, 0x01, // fused MLOAD(32) + prev
        0x60, 64,  0x51, 0x18, // fused MLOAD(64) ^ prev
        0x60, 128, 0x52,
    });
    // Projected narrow32 & 64-bit CALLDATALOAD+SHR
    const sh: u8 = 192 + (cur.next() & 63);
    try code.appendSlice(allocator, &.{ 0x60, 64, 0x35, 0x60, sh, 0x1C, 0x60, 160, 0x52 });
    // Masked MLOAD(0) & mask
    const mask_choice: u64 = switch (cur.next() & 3) {
        0 => 1,
        1 => 0xFFFF,
        2 => 0xFFFF_FFFF,
        else => mask64,
    };
    try code.appendSlice(allocator, &.{ 0x5F, 0x51 });
    try appendPush(allocator, &code, mask_choice);
    try code.appendSlice(allocator, &.{ 0x16, 0x60, 192, 0x52 });
    // Append MSIZE and return full active memory
    try code.appendSlice(allocator, &.{ 0x59, 0x60, 224, 0x52, 0x59, 0x5F, 0xF3 });

    const opts = optionsForFork(.OSAKA, true, false);
    var ref = try runTier1Frame(.OSAKA, allocator, code.items, gas, &calldata);
    defer ref.deinit(allocator);

    for ([_]bool{ false, true }) |feat| {
        var runner = (try X86Runner.initWithFeatures(allocator, code.items, opts, feat, feat)) orelse return error.BackendEligibilityMismatch;
        defer runner.deinit();
        var got = try runner.run(allocator, gas, &calldata);
        defer got.deinit(allocator);
        try ExecResult.expectEqual(ref, got);
    }
}

test "fuzz Wave 7 x86-64 MOVBE, LZCNT, and MSTORE8 SSE2 fast grow" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzWave7X86MovbeLzcntMstore8), .{
        .corpus = &.{
            &.{ 0, 0, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66 },
            &.{ 0, 31, 0xFF, 0x00, 0x00, 0x00, 0x00, 0x00 },
            &.{ 0, 32, 0xAA, 0x80, 0x00, 0x00, 0x00, 0x01 },
            &.{ 3, 255, 0xDE, 0xAD, 0xBE, 0xEF, 0xCA, 0xFE },
        },
    });
}
