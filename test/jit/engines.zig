//! Runs one program in three independent implementations and compares the
//! externally visible result (status, gas left, output bytes):
//!
//! - the JIT: machine code from `jit.assemble`, executed by the AArch64
//!   simulator (and natively where the host can);
//! - `Frame`: Guillotine's dispatch interpreter, through `Evm.inner_call`;
//! - `MinimalEvm`: the sequential reference interpreter.
//!
//! The three share no opcode, gas or memory code. `Frame` selects its fork at
//! comptime, so every entry point takes the fork as a comptime parameter.

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const jit = @import("jit_evm.zig").jit;
const support = @import("support.zig").Support(jit);

const testing = std.testing;

pub const Hardfork = evm.Hardfork;

/// Forks chosen so that every fork-dependent feature of the JIT subset is
/// seen both absent and present: EXP byte gas 10 then 50 (Tangerine Whistle,
/// Spurious Dragon), REVERT and the shifts (Constantinople), PUSH0 and MCOPY
/// (Cancun), CLZ (Osaka). Each fork instantiates one `Evm`.
pub const forks = [_]Hardfork{
    .TANGERINE_WHISTLE,
    .SPURIOUS_DRAGON,
    .CONSTANTINOPLE,
    .CANCUN,
    .OSAKA,
};

pub const Status = enum { success, revert, halt };

pub const Result = struct {
    status: Status,
    gas_left: u64,
    output: []u8,

    pub fn deinit(self: *Result, allocator: std.mem.Allocator) void {
        allocator.free(self.output);
    }
};

const contract = primitives.Address{ .bytes = [_]u8{0x42} ++ @as([19]u8, @splat(0)) };
const caller = primitives.Address{ .bytes = [_]u8{0x10} ++ @as([19]u8, @splat(0)) };

/// MinimalEvm.execute charges the transaction's intrinsic gas first.
const intrinsic_gas = 21_000;

pub fn optionsFor(fork: Hardfork) jit.Options {
    const jit_fork: jit.Fork = if (fork.isAtLeast(.OSAKA))
        .osaka
    else if (fork.isAtLeast(.CANCUN))
        .cancun
    else if (fork.isAtLeast(.SHANGHAI))
        .shanghai
    else if (fork.isAtLeast(.CONSTANTINOPLE))
        .constantinople
    else if (fork.isAtLeast(.BYZANTIUM))
        .byzantium
    else if (fork.isAtLeast(.SPURIOUS_DRAGON))
        .spurious_dragon
    else if (fork.isAtLeast(.TANGERINE_WHISTLE))
        .tangerine_whistle
    else
        .frontier;
    return jit.Options.forFork(jit_fork);
}

/// Runs loaded JIT code on a fresh frame. `error.Fallback` reports a
/// fallback after checking that the context was restored.
pub fn runJit(allocator: std.mem.Allocator, loaded: *const support.Loaded, gas: u64, calldata: []const u8) !Result {
    const frame = try allocator.create(jit.Frame);
    defer allocator.destroy(frame);
    frame.init(@intCast(gas), calldata, &jit.default_helpers);
    defer frame.deinit();
    const exit = try loaded.run(&frame.ctx);
    if (exit == .fallback) {
        try testing.expectEqual(@as(i64, @intCast(gas)), frame.ctx.gas_remaining);
        try testing.expectEqual(frame.ctx.stack_base, frame.ctx.stack_ptr);
        try testing.expectEqual(@as(usize, 0), frame.ctx.memory_len);
        return error.Fallback;
    }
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

pub fn runFrame(
    comptime fork: Hardfork,
    allocator: std.mem.Allocator,
    code: []const u8,
    gas: u64,
    calldata: []const u8,
) !Result {
    var db = evm.Database.init(allocator);
    defer db.deinit();
    const code_hash = try db.set_code(code);
    try db.set_account(contract.bytes, evm.Account{
        .balance = 0,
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
        .gas_limit = 30_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };
    const Vm = evm.Evm(.{ .eips = .{ .hardfork = fork } });
    var vm = try Vm.init(allocator, &db, block_info, context, 0, caller);
    defer vm.deinit();
    const result = vm.inner_call(.{ .call = .{
        .caller = caller,
        .to = contract,
        .value = 0,
        .input = calldata,
        .gas = gas,
    } });
    const status: Status = if (result.success) .success else if (result.reverted) .revert else .halt;
    return .{ .status = status, .gas_left = result.gas_left, .output = try allocator.dupe(u8, result.output) };
}

pub fn runMinimal(
    fork: Hardfork,
    allocator: std.mem.Allocator,
    code: []const u8,
    gas: u64,
    calldata: []const u8,
) !Result {
    const minimal = try evm.MinimalEvm.initPtr(allocator);
    defer minimal.deinitPtr(allocator);
    minimal.setHardfork(fork);
    try minimal.setCode(contract, code);
    const result = try minimal.execute(code, @intCast(gas + intrinsic_gas), caller, contract, 0, calldata);
    // MinimalEvm reports REVERT as a failure that keeps gas or output; an
    // exceptional halt keeps neither.
    const status: Status = if (result.success)
        .success
    else if (result.gas_left != 0 or result.output.len != 0)
        .revert
    else
        .halt;
    return .{ .status = status, .gas_left = result.gas_left, .output = try allocator.dupe(u8, result.output) };
}

fn report(comptime fork: Hardfork, code: []const u8, gas: u64, name: []const u8, got: Result, want: Result) void {
    std.log.err(
        "{s} disagrees with Frame on {s} gas={d}\n  code={x}\n  {s}: {s} gas_left={d} output={x}\n" ++
            "  Frame: {s} gas_left={d} output={x}",
        .{
            name,                  @tagName(fork),       gas,          code,
            name,                  @tagName(got.status), got.gas_left, got.output,
            @tagName(want.status), want.gas_left,        want.output,
        },
    );
}

fn same(a: Result, b: Result) bool {
    return a.status == b.status and a.gas_left == b.gas_left and std.mem.eql(u8, a.output, b.output);
}

/// Requires the JIT, Frame and MinimalEvm to agree on `code` and returns the
/// common status. A REVERT with no gas left and no output is reported by
/// MinimalEvm as a halt; Frame and the JIT must still agree on it.
pub fn expectAgreement(
    comptime fork: Hardfork,
    allocator: std.mem.Allocator,
    loaded: *const support.Loaded,
    code: []const u8,
    gas: u64,
    calldata: []const u8,
) !Status {
    var frame_result = try runFrame(fork, allocator, code, gas, calldata);
    defer frame_result.deinit(allocator);
    var jit_result = try runJit(allocator, loaded, gas, calldata);
    defer jit_result.deinit(allocator);
    var minimal_result = try runMinimal(fork, allocator, code, gas, calldata);
    defer minimal_result.deinit(allocator);

    if (frame_result.status == .revert and frame_result.gas_left == 0 and frame_result.output.len == 0 and minimal_result.status == .halt) {
        minimal_result.status = .revert;
    }
    if (!same(jit_result, frame_result)) {
        report(fork, code, gas, "JIT", jit_result, frame_result);
        return error.JitDisagreesWithFrame;
    }
    if (!same(minimal_result, frame_result)) {
        report(fork, code, gas, "MinimalEvm", minimal_result, frame_result);
        return error.MinimalEvmDisagreesWithFrame;
    }
    return frame_result.status;
}

/// Assembles `code` for `fork` and requires the three engines to agree.
pub fn expectAgreementOnCode(
    comptime fork: Hardfork,
    allocator: std.mem.Allocator,
    code: []const u8,
    gas: u64,
    calldata: []const u8,
) !Status {
    var loaded = (try support.Loaded.init(allocator, code, optionsFor(fork))) orelse return error.NotCompiled;
    defer loaded.deinit();
    return expectAgreement(fork, allocator, &loaded, code, gas, calldata);
}
