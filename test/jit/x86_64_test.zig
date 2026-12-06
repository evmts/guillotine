//! x86-64 backend execution tests.
//!
//! The machine code from `jit.assembleX86_64` runs in the x86-64 simulator
//! (`x86_64_sim.zig`) on every host. Each run is compared with the reference
//! interpreter of `support.zig` and with the AArch64 backend (simulated, and
//! native where the host can run native code: on an x86-64 host that native
//! run is this backend on the real CPU).
//!
//! The backend keeps PUSH constants as immediates, so every operator test
//! runs with each operand both as a constant and as a value the compiler
//! cannot know (read from calldata).

const std = @import("std");
const jit = @import("jit");
const support = @import("support.zig").Support(jit);
const sim = @import("x86_64_sim.zig");

const testing = std.testing;
const ExitCode = jit.ExitCode;
const Options = jit.Options;
const Frame = jit.Frame;
const JitContext = jit.JitContext;
const Emitter = jit.x86_64.Emitter;
const Loaded = sim.Loaded(jit);
const Outcome = support.Outcome;

fn runX86(allocator: std.mem.Allocator, code: []const u8, gas: i64, calldata: []const u8, options: Options) !Outcome {
    var loaded = (try Loaded.init(allocator, code, options)) orelse return error.NotCompiled;
    defer loaded.deinit();
    const frame = try allocator.create(Frame);
    defer allocator.destroy(frame);
    frame.init(gas, calldata, &support.default_helpers);
    defer frame.deinit();
    const exit = try loaded.run(&frame.ctx);
    try testing.expectEqual(@backingInt(exit), frame.ctx.exit_code);
    return Outcome.capture(allocator, frame, exit);
}

fn expectEqualOutcome(want: Outcome, got: Outcome) !void {
    try testing.expectEqual(want.code, got.code);
    try testing.expectEqual(want.gas, got.gas);
    if (want.code.isExceptional()) return;
    try testing.expectEqualSlices(u256, want.stack, got.stack);
    try testing.expectEqualSlices(u8, want.memory, got.memory);
    try testing.expectEqualSlices(u8, want.output, got.output);
}

/// Runs `code` on the x86-64 backend and requires the reference interpreter
/// and the AArch64 backend to agree. Exceptional halts must agree with the
/// reference in class (all gas consumed); the reason may differ because the
/// JIT checks stack bounds per block. Both backends check in the same
/// order, so they agree on the reason too.
fn expectSame(allocator: std.mem.Allocator, code: []const u8, gas: i64, calldata: []const u8, options: Options) !Outcome {
    var compiled = try runX86(allocator, code, gas, calldata, options);
    errdefer compiled.deinit(allocator);
    var ref = try support.runReference(allocator, code, gas, calldata, options);
    defer ref.deinit(allocator);
    try testing.expectEqual(ref.code.isExceptional(), compiled.code.isExceptional());
    try testing.expectEqual(ref.gas, compiled.gas);
    if (ref.code.isExceptional()) {
        try testing.expectEqual(@as(i64, 0), compiled.gas);
    } else {
        try expectEqualOutcome(ref, compiled);
    }
    var a64 = try support.runJit(allocator, code, gas, calldata, options);
    defer a64.deinit(allocator);
    try expectEqualOutcome(a64, compiled);
    return compiled;
}

/// Runs `op` on `args` (first is the top of stack) once for every way of
/// making each operand a PUSH32 constant or a CALLDATALOAD, requires all of
/// them to agree, and returns the single resulting stack item.
fn evalOp(op: u8, args: []const u256, options: Options) !u256 {
    const allocator = testing.allocator;
    var calldata: [96]u8 = undefined;
    for (args, 0..) |arg, index| std.mem.writeInt(u256, calldata[index * 32 ..][0..32], arg, .big);
    var result: ?u256 = null;
    for (0..@as(usize, 1) << @intCast(args.len)) |mask| {
        var code: std.ArrayList(u8) = .empty;
        defer code.deinit(allocator);
        var k = args.len;
        while (k > 0) : (k -= 1) {
            if (mask >> @intCast(k - 1) & 1 == 1) {
                try support.push32(&code, allocator, args[k - 1]);
            } else {
                try code.appendSlice(allocator, &.{ 0x60, @intCast((k - 1) * 32), 0x35 });
            }
        }
        try code.appendSlice(allocator, &.{ op, 0x00 });
        var out = try expectSame(allocator, code.items, 1_000_000, calldata[0 .. args.len * 32], options);
        defer out.deinit(allocator);
        try testing.expectEqual(ExitCode.stop, out.code);
        try testing.expectEqual(@as(usize, 1), out.stack.len);
        if (result) |previous| try testing.expectEqual(previous, out.stack[0]);
        result = out.stack[0];
    }
    return result orelse error.NoOperands;
}

fn simulate(e: *const Emitter, arg0: u64) sim.Error!u64 {
    return sim.call(e.bytes(), arg0, 1000, null);
}

fn probe(a: u64, b: u64, c: u64, d: u64) callconv(.c) u64 {
    return a +% 2 *% b +% 3 *% c +% 4 *% d;
}

test "simulator: carry chains, borrows, conditions and byte operations" {
    var e = Emitter.init(testing.allocator);
    defer e.deinit();
    // rax = (2^64 - 1) + 1 carries into 5 + 0 + carry = 6; rcx = 0 - 1 borrows
    // into 9 - 2 - borrow = 6; rdx = (6 == 6); result = rax + rcx + rdx.
    try e.movImm(.rax, std.math.maxInt(u64));
    try e.aluRI(.add, .rax, 1);
    try e.movImm(.rax, 5);
    try e.aluRI(.adc, .rax, 0);
    try e.movImm(.rcx, 0);
    try e.aluRI(.sub, .rcx, 1);
    try e.movImm(.rcx, 9);
    try e.aluRI(.sbb, .rcx, 2);
    try e.aluRR(.cmp, .rax, .rcx);
    try e.movImm(.rdx, 0xFFFF_FF00);
    try e.setcc(.e, .rdx);
    try e.movzxByte(.rdx, .rdx);
    try e.aluRR(.add, .rax, .rcx);
    try e.aluRR(.add, .rax, .rdx);
    try e.ret();
    try testing.expectEqual(@as(u64, 13), try simulate(&e, 0));
}

test "simulator: mul, div, bsr, bswap and signed conditions" {
    var e = Emitter.init(testing.allocator);
    defer e.deinit();
    // rdx:rax = rdi * 2^32 * 2^32 puts rdi in rdx; (rdx:rax) / 7 keeps the
    // remainder in rdx; bsr(0x100) = 8; bswap(1) has bit 56 set.
    try e.movImm(.rax, 1 << 32);
    try e.movImm(.rcx, 1 << 32);
    try e.imulRR(.rax, .rdi);
    try e.mul(.rcx);
    try e.movRR(.r8, .rdx);
    try e.movImm(.rdx, 0);
    try e.movImm(.rax, 100);
    try e.movImm(.rcx, 7);
    try e.div(.rcx);
    try e.aluRR(.add, .r8, .rax);
    try e.aluRR(.add, .r8, .rdx);
    try e.movImm(.rax, 0x100);
    try e.bsr(.rax, .rax);
    try e.aluRR(.add, .r8, .rax);
    try e.movImm(.rax, 1);
    try e.bswap(.rax);
    try e.movImm(.rcx, 56);
    try e.bsr(.rax, .rax);
    try e.aluRR(.cmp, .rax, .rcx);
    const skip = try e.jccPlaceholder(.ne);
    // -1 < 1 signed but not unsigned.
    try e.movImm(.rax, std.math.maxInt(u64));
    try e.aluRI(.cmp, .rax, 1);
    try e.setcc(.l, .rax);
    try e.movzxByte(.rax, .rax);
    try e.aluRR(.add, .r8, .rax);
    try e.patchRel32(skip, e.offset());
    try e.movRR(.rax, .r8);
    try e.ret();
    // 5 + 14 + 2 + 8 + 1
    try testing.expectEqual(@as(u64, 30), try simulate(&e, 5));
}

test "simulator: memory forms, RIP-relative tables and indirect jumps" {
    var e = Emitter.init(testing.allocator);
    defer e.deinit();
    var words = [_]u64{ 0x1111, 0x2222, 0, 0 };
    // words[2] = words[0] + words[1] in place; words[3] gets a byte, a dword
    // and a sign-extended immediate; then jump through a table entry.
    try e.load(.rax, .rdi, 0);
    try e.store(.rdi, 16, .rax);
    try e.load(.rax, .rdi, 8);
    try e.aluMR(.add, .rdi, 16, .rax);
    try e.storeImm32(.rdi, 24, -1);
    try e.movImm(.rcx, 0x1234_5678_9ABC_DEF0);
    try e.store32(.rdi, 24, .rcx);
    try e.movImm(.rsi, 0xAB);
    try e.store8(.rdi, 31, .rsi);
    try e.notMem(.rdi, 0);
    const table_ref = try e.leaRipPlaceholder(.rcx);
    try e.movImm(.rax, 1);
    try e.movsxdIndexed(.rdx, .rcx, .rax);
    try e.aluRR(.add, .rcx, .rdx);
    try e.jmpReg(.rcx);
    const wrong = e.offset();
    try e.movImm(.rax, 0);
    try e.ret();
    const right = e.offset();
    try e.movImm(.rax, 77);
    try e.ret();
    const table = e.offset();
    try e.patchRel32(table_ref, table);
    for ([_]u32{ wrong, right }) |target| {
        var entry: [4]u8 = undefined;
        std.mem.writeInt(i32, &entry, @as(i32, @intCast(target)) - @as(i32, @intCast(table)), .little);
        try e.buf.appendSlice(testing.allocator, &entry);
    }
    try testing.expectEqual(@as(u64, 77), try simulate(&e, @intFromPtr(&words)));
    try testing.expectEqual(~@as(u64, 0x1111), words[0]);
    try testing.expectEqual(@as(u64, 0x3333), words[2]);
    try testing.expectEqual(@as(u64, 0xABFF_FFFF_9ABC_DEF0), words[3]);
}

test "simulator: helper calls pass rdi, rsi, rdx, rcx and poison scratch registers" {
    var e = Emitter.init(testing.allocator);
    defer e.deinit();
    try e.aluRI(.sub, .rsp, 8);
    try e.movImm(.rsi, 20);
    try e.movImm(.rdx, 300);
    try e.movImm(.rcx, 4000);
    try e.movImm(.rax, @intFromPtr(&probe));
    try e.callReg(.rax);
    try e.aluRI(.add, .rsp, 8);
    try e.ret();
    var stats: sim.Stats = .{};
    const result = try sim.call(e.bytes(), 1, 100, &stats);
    try testing.expectEqual(@as(u64, 1 + 40 + 900 + 16000), result & 0xFFFF_FFFF);
    // Only the low 32 bits of a helper's result are defined.
    try testing.expect(result >> 32 != 0);
    try testing.expectEqual(@as(u64, 1), stats.host_calls);
    try testing.expectEqual(@as(u64, 8), stats.steps);
}

test "simulator: ABI and decoding violations are errors" {
    const allocator = testing.allocator;
    {
        // A call with rsp 8 off a 16-byte boundary.
        var e = Emitter.init(allocator);
        defer e.deinit();
        try e.movImm(.rax, @intFromPtr(&probe));
        try e.callReg(.rax);
        try e.ret();
        try testing.expectError(error.MisalignedCall, simulate(&e, 0));
    }
    {
        // A flag read after MUL left the flags undefined.
        var e = Emitter.init(allocator);
        defer e.deinit();
        try e.movImm(.rax, 3);
        try e.mul(.rax);
        _ = try e.jccPlaceholder(.e);
        try e.ret();
        try testing.expectError(error.UndefinedFlags, simulate(&e, 0));
    }
    {
        // A scratch register read after a helper call is poisoned: adc sees
        // undefined flags.
        var e = Emitter.init(allocator);
        defer e.deinit();
        try e.aluRI(.sub, .rsp, 8);
        try e.movImm(.rax, @intFromPtr(&probe));
        try e.callReg(.rax);
        try e.aluRI(.adc, .rax, 0);
        try e.ret();
        try testing.expectError(error.UndefinedFlags, simulate(&e, 0));
    }
    {
        var e = Emitter.init(allocator);
        defer e.deinit();
        try e.movImm(.rbx, 1);
        try e.ret();
        try testing.expectError(error.CalleeSavedClobbered, simulate(&e, 0));
    }
    {
        var e = Emitter.init(allocator);
        defer e.deinit();
        try e.push(.rax);
        try e.ret();
        try testing.expectError(error.PcOutOfRange, simulate(&e, 0));
    }
    {
        var e = Emitter.init(allocator);
        defer e.deinit();
        try e.movImm(.rdx, 0);
        try e.movImm(.rcx, 0);
        try e.div(.rcx);
        try e.ret();
        try testing.expectError(error.DivideError, simulate(&e, 0));
    }
    {
        var e = Emitter.init(allocator);
        defer e.deinit();
        const loop = try e.jmpPlaceholder();
        try e.patchRel32(loop, 0);
        try testing.expectError(error.StepLimit, simulate(&e, 0));
    }
    // int3, a 32-bit register move, and running off the end.
    try testing.expectError(error.UnsupportedInstruction, sim.call(&.{0xCC}, 0, 10, null));
    try testing.expectError(error.UnsupportedInstruction, sim.call(&.{ 0x89, 0xC8, 0xC3 }, 0, 10, null));
    try testing.expectError(error.PcOutOfRange, sim.call(&.{ 0x48, 0x89, 0xC8 }, 0, 10, null));
}

test "x86_64: arithmetic, comparison and bitwise ops match u256 math" {
    var prng = std.Random.DefaultPrng.init(0x8664);
    const random = prng.random();
    const edges = [_]u256{ 0, 1, 2, support.max_u256, support.max_u256 - 1, support.min_i256, support.min_i256 - 1, 1 << 64, (1 << 64) - 1, 1 << 128, (1 << 192) - 1 };
    for (0..180) |round| {
        var a = random.int(u256);
        var b = random.int(u256);
        if (round < edges.len * edges.len) {
            a = edges[round % edges.len];
            b = edges[round / edges.len];
        } else if (round % 3 == 0) {
            a >>= random.int(u8);
            b >>= random.int(u8);
        }
        const sa: i256 = @bitCast(a);
        const sb: i256 = @bitCast(b);
        try testing.expectEqual(a +% b, try evalOp(0x01, &.{ a, b }, .{}));
        try testing.expectEqual(a *% b, try evalOp(0x02, &.{ a, b }, .{}));
        try testing.expectEqual(a -% b, try evalOp(0x03, &.{ a, b }, .{}));
        try testing.expectEqual(@as(u256, @intFromBool(a < b)), try evalOp(0x10, &.{ a, b }, .{}));
        try testing.expectEqual(@as(u256, @intFromBool(a > b)), try evalOp(0x11, &.{ a, b }, .{}));
        try testing.expectEqual(@as(u256, @intFromBool(sa < sb)), try evalOp(0x12, &.{ a, b }, .{}));
        try testing.expectEqual(@as(u256, @intFromBool(sa > sb)), try evalOp(0x13, &.{ a, b }, .{}));
        try testing.expectEqual(@as(u256, @intFromBool(a == b)), try evalOp(0x14, &.{ a, b }, .{}));
        try testing.expectEqual(@as(u256, 1), try evalOp(0x14, &.{ a, a }, .{}));
        try testing.expectEqual(@as(u256, @intFromBool(a == 0)), try evalOp(0x15, &.{a}, .{}));
        try testing.expectEqual(a & b, try evalOp(0x16, &.{ a, b }, .{}));
        try testing.expectEqual(a | b, try evalOp(0x17, &.{ a, b }, .{}));
        try testing.expectEqual(a ^ b, try evalOp(0x18, &.{ a, b }, .{}));
        try testing.expectEqual(~a, try evalOp(0x19, &.{a}, .{}));
    }
}

test "x86_64: DIV and MOD take the 64-bit divide and the helper" {
    var prng = std.Random.DefaultPrng.init(0xD1F);
    const random = prng.random();
    const edges = [_]u256{ 0, 1, 2, 3, 7, (1 << 63) - 1, 1 << 63, (1 << 64) - 1, 1 << 64, (1 << 64) + 1, 1 << 200, support.max_u256 };
    for (0..220) |round| {
        var a: u256 = random.int(u64);
        var b: u256 = random.int(u64) >> random.int(u6);
        if (round < edges.len * edges.len) {
            a = edges[round % edges.len];
            b = edges[round / edges.len];
        } else if (round % 4 == 0) {
            a = random.int(u256) >> random.int(u8);
            b = random.int(u256) >> random.int(u8);
        }
        try testing.expectEqual(if (b == 0) 0 else a / b, try evalOp(0x04, &.{ a, b }, .{}));
        try testing.expectEqual(if (b == 0) 0 else a % b, try evalOp(0x06, &.{ a, b }, .{}));
    }
}

test "x86_64: helper-backed ops produce spec values" {
    const clz_on = Options{ .clz = true };
    const neg = support.neg;
    try testing.expectEqual(neg(3), try evalOp(0x05, &.{ neg(10), 3 }, .{}));
    try testing.expectEqual(support.min_i256, try evalOp(0x05, &.{ support.min_i256, support.max_u256 }, .{}));
    try testing.expectEqual(@as(u256, 0), try evalOp(0x05, &.{ 7, 0 }, .{}));
    try testing.expectEqual(neg(1), try evalOp(0x07, &.{ neg(10), 3 }, .{}));
    try testing.expectEqual(@as(u256, 1), try evalOp(0x07, &.{ 10, neg(3) }, .{}));
    try testing.expectEqual(@as(u256, 0), try evalOp(0x07, &.{ support.min_i256, support.max_u256 }, .{}));
    try testing.expectEqual(@as(u256, 7), try evalOp(0x08, &.{ support.max_u256, 2, 10 }, .{}));
    try testing.expectEqual(@as(u256, 0), try evalOp(0x08, &.{ 5, 6, 0 }, .{}));
    try testing.expectEqual(@as(u256, 9), try evalOp(0x09, &.{ support.max_u256, support.max_u256, 12 }, .{}));
    try testing.expectEqual(@as(u256, 0), try evalOp(0x09, &.{ 5, 6, 0 }, .{}));
    try testing.expectEqual(@as(u256, 1) << 255, try evalOp(0x0A, &.{ 2, 255 }, .{}));
    try testing.expectEqual(@as(u256, 1), try evalOp(0x0A, &.{ 3, 0 }, .{}));
    try testing.expectEqual(@as(u256, 0), try evalOp(0x0A, &.{ 2, 256 }, .{}));
    try testing.expectEqual(support.max_u256, try evalOp(0x0B, &.{ 0, 0xFF }, .{}));
    try testing.expectEqual(@as(u256, 0x7F), try evalOp(0x0B, &.{ 0, 0x7F }, .{}));
    try testing.expectEqual(@as(u256, 0x12FF), try evalOp(0x0B, &.{ 31, 0x12FF }, .{}));
    try testing.expectEqual(@as(u256, 0x34), try evalOp(0x1A, &.{ 31, 0x1234 }, .{}));
    try testing.expectEqual(@as(u256, 0x12), try evalOp(0x1A, &.{ 30, 0x1234 }, .{}));
    try testing.expectEqual(@as(u256, 0), try evalOp(0x1A, &.{ 32, support.max_u256 }, .{}));
    try testing.expectEqual(@as(u256, 16), try evalOp(0x1B, &.{ 4, 1 }, .{}));
    try testing.expectEqual(@as(u256, 0), try evalOp(0x1B, &.{ 256, 1 }, .{}));
    try testing.expectEqual(@as(u256, 1) << 255, try evalOp(0x1B, &.{ 255, 1 }, .{}));
    try testing.expectEqual(@as(u256, 16), try evalOp(0x1C, &.{ 4, 256 }, .{}));
    try testing.expectEqual(@as(u256, 1), try evalOp(0x1C, &.{ 255, support.min_i256 }, .{}));
    try testing.expectEqual(support.max_u256, try evalOp(0x1D, &.{ 4, neg(16) }, .{}));
    try testing.expectEqual(support.max_u256, try evalOp(0x1D, &.{ 300, support.min_i256 }, .{}));
    try testing.expectEqual(@as(u256, 0), try evalOp(0x1D, &.{ 300, 5 }, .{}));
    const empty_hash: u256 = 0xc5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470;
    try testing.expectEqual(empty_hash, try evalOp(0x20, &.{ 0, 0 }, .{}));
    // CLZ: every bit position, in every limb.
    try testing.expectEqual(@as(u256, 256), try evalOp(0x1E, &.{0}, clz_on));
    for (0..256) |bit| {
        const value = (@as(u256, 1) << @intCast(bit)) | (@as(u256, 1) << @intCast(bit / 3));
        try testing.expectEqual(@as(u256, 255 - bit), try evalOp(0x1E, &.{value}, clz_on));
    }
}

test "x86_64: fork-gated opcodes halt when their fork is off" {
    const allocator = testing.allocator;
    const Case = struct { code: []const u8, on: Options, off: Options };
    const cases = [_]Case{
        .{ .code = &.{ 0x60, 1, 0x60, 1, 0x1B, 0x00 }, .on = .{}, .off = .{ .shifts = false } },
        .{ .code = &.{ 0x60, 1, 0x1E, 0x00 }, .on = .{ .clz = true }, .off = .{} },
        .{ .code = &.{ 0x5F, 0x00 }, .on = .{}, .off = .{ .push0 = false } },
        .{ .code = &.{ 0x5F, 0x5F, 0x5F, 0x5E, 0x00 }, .on = .{}, .off = .{ .mcopy = false } },
        .{ .code = &.{ 0x5F, 0x5F, 0xFD }, .on = .{}, .off = .{ .revert = false } },
    };
    for (cases) |case| {
        var on = try expectSame(allocator, case.code, 1000, &.{}, case.on);
        defer on.deinit(allocator);
        try testing.expect(!on.code.isExceptional());
        var off = try expectSame(allocator, case.code, 1000, &.{}, case.off);
        defer off.deinit(allocator);
        try testing.expectEqual(ExitCode.invalid_opcode, off.code);
    }
    // EXP byte gas follows the option: 10 + 2 * 10 before EIP-160.
    var cheap = try expectSame(allocator, &.{ 0x61, 0x01, 0x00, 0x60, 0x02, 0x0A, 0x00 }, 1000, &.{}, .{ .exp_byte_gas = 10 });
    defer cheap.deinit(allocator);
    try testing.expectEqual(@as(i64, 1000 - 36), cheap.gas);
    var dear = try expectSame(allocator, &.{ 0x61, 0x01, 0x00, 0x60, 0x02, 0x0A, 0x00 }, 1000, &.{}, .{});
    defer dear.deinit(allocator);
    try testing.expectEqual(@as(i64, 1000 - 116), dear.gas);
}

test "x86_64: a comparison fused into JUMPI branches like the boolean would" {
    const allocator = testing.allocator;
    const values = [_]u256{ 0, 1, 5, 1 << 64, support.min_i256, support.max_u256 };
    var calldata: [64]u8 = undefined;
    for ([_]u8{ 0x10, 0x11, 0x12, 0x13, 0x14, 0x15 }) |op| {
        for (values) |a| {
            for (values) |b| {
                std.mem.writeInt(u256, calldata[0..32], a, .big);
                std.mem.writeInt(u256, calldata[32..64], b, .big);
                for (0..3) |negations| {
                    for (0..2) |constant_second| {
                        var program = support.Asm{ .allocator = allocator };
                        defer program.deinit();
                        if (op != 0x15) {
                            if (constant_second == 1) try program.push(b) else try program.op(&.{ 0x60, 32, 0x35 });
                        }
                        try program.op(&.{ 0x5F, 0x35, op });
                        for (0..negations) |_| try program.op(&.{0x15});
                        try program.pushLabel(0);
                        try program.op(&.{ 0x57, 0x60, 1, 0x00 });
                        try program.mark(0);
                        try program.op(&.{ 0x60, 2, 0x00 });
                        var out = try expectSame(allocator, try program.finish(), 10_000, &calldata, .{});
                        defer out.deinit(allocator);
                        const truth = jit.lower.fold(op, a, b) orelse return error.NoFold;
                        const taken = (truth != 0) != (negations % 2 == 1);
                        try testing.expectEqualSlices(u256, &.{if (taken) 2 else 1}, out.stack);
                    }
                }
            }
        }
    }
}

test "x86_64: dynamic JUMP and JUMPI" {
    const allocator = testing.allocator;
    // 0: PUSH1 3 PUSH1 5 ADD JUMP(8) INVALID INVALID
    // 8: JUMPDEST PUSH1 1 PUSH1 17 DUP1 POP JUMPI(taken) INVALID
    // 17: JUMPDEST PUSH1 0 PUSH1 28 DUP1 POP JUMPI(not taken) PUSH1 42 STOP
    // 28: JUMPDEST
    const folded = [_]u8{ 0x60, 0x03, 0x60, 0x05, 0x01, 0x56, 0xFE, 0xFE, 0x5B, 0x60, 0x01, 0x60, 0x11, 0x80, 0x50, 0x57, 0xFE, 0x5B, 0x60, 0x00, 0x60, 0x1C, 0x80, 0x50, 0x57, 0x60, 0x2A, 0x00, 0x5B };
    var static_out = try expectSame(allocator, &folded, 1000, &.{}, .{});
    defer static_out.deinit(allocator);
    try testing.expectEqualSlices(u256, &.{42}, static_out.stack);

    // The destination and the condition come from calldata: a real table jump.
    // 0: PUSH0 CALLDATALOAD JUMP
    // 3: JUMPDEST PUSH1 64 CALLDATALOAD PUSH1 32 CALLDATALOAD JUMPI PUSH1 7 STOP
    // 13: JUMPDEST PUSH1 9 STOP
    const dispatch = [_]u8{ 0x5F, 0x35, 0x56, 0x5B, 0x60, 64, 0x35, 0x60, 32, 0x35, 0x57, 0x60, 7, 0x00, 0x5B, 0x60, 9, 0x00 };
    const Case = struct { first: u256, second: u256, condition: u256, code: ExitCode, top: u256 = 0 };
    const cases = [_]Case{
        .{ .first = 3, .second = 14, .condition = 1, .code = .stop, .top = 9 },
        .{ .first = 3, .second = 14, .condition = 1 << 200, .code = .stop, .top = 9 },
        .{ .first = 3, .second = 14, .condition = 0, .code = .stop, .top = 7 },
        .{ .first = 3, .second = 999, .condition = 0, .code = .stop, .top = 7 },
        .{ .first = 14, .second = 0, .condition = 0, .code = .stop, .top = 9 },
        .{ .first = 3, .second = 13, .condition = 1, .code = .invalid_jump },
        .{ .first = 3, .second = 18, .condition = 1, .code = .invalid_jump },
        .{ .first = 3, .second = (1 << 64) + 14, .condition = 1, .code = .invalid_jump },
        .{ .first = 3, .second = (1 << 255) + 14, .condition = 1, .code = .invalid_jump },
        .{ .first = 0, .second = 14, .condition = 1, .code = .invalid_jump },
        .{ .first = 4, .second = 14, .condition = 1, .code = .invalid_jump },
        .{ .first = support.max_u256, .second = 14, .condition = 1, .code = .invalid_jump },
    };
    for (cases) |case| {
        var calldata: [96]u8 = undefined;
        std.mem.writeInt(u256, calldata[0..32], case.first, .big);
        std.mem.writeInt(u256, calldata[32..64], case.second, .big);
        std.mem.writeInt(u256, calldata[64..96], case.condition, .big);
        var out = try expectSame(allocator, &dispatch, 1000, &calldata, .{});
        defer out.deinit(allocator);
        try testing.expectEqual(case.code, out.code);
        if (case.code == .stop) try testing.expectEqualSlices(u256, &.{case.top}, out.stack);
    }
}

test "x86_64: invalid jumps: non-JUMPDEST, push data, out of range, huge" {
    const allocator = testing.allocator;
    const cases = [_][]const u8{
        &.{ 0x60, 0x02, 0x56, 0x00 }, // static to STOP
        &.{ 0x60, 0x5B, 0x60, 0x01, 0x56 }, // into push data that reads 0x5B
        &.{ 0x61, 0x10, 0x00, 0x56, 0x5B }, // past the end
        &.{ 0x36, 0x56, 0x00 }, // dynamic, no JUMPDEST at all
        &.{ 0x36, 0x56, 0x5B, 0x00 }, // dynamic to pc 0
        &.{ 0x60, 0x01, 0x60, 0x06, 0x57, 0x00, 0x00 }, // static JUMPI taken, invalid target
    };
    for (cases) |code| {
        var out = try expectSame(allocator, code, 1000, &.{}, .{});
        defer out.deinit(allocator);
        try testing.expectEqual(ExitCode.invalid_jump, out.code);
        try testing.expectEqual(@as(i64, 0), out.gas);
    }
    // JUMPI with a zero condition ignores an invalid target.
    var ok = try expectSame(allocator, &.{ 0x60, 0x00, 0x60, 0x63, 0x57, 0x60, 0x09, 0x00 }, 1000, &.{}, .{});
    defer ok.deinit(allocator);
    try testing.expectEqualSlices(u256, &.{9}, ok.stack);
}

const fibonacci = [_]u8{ 0x60, 0x00, 0x60, 0x01, 0x60, 0x20, 0x5B, 0x80, 0x15, 0x60, 0x18, 0x57, 0x60, 0x01, 0x90, 0x03, 0x91, 0x81, 0x01, 0x90, 0x91, 0x60, 0x06, 0x56, 0x5B, 0x50, 0x50, 0x00 };

test "x86_64: fibonacci and factorial loops" {
    const allocator = testing.allocator;
    var fib = try expectSame(allocator, &fibonacci, 100_000, &.{}, .{});
    defer fib.deinit(allocator);
    try testing.expectEqual(ExitCode.stop, fib.code);
    try testing.expectEqualSlices(u256, &.{2178309}, fib.stack);

    // acc = 1; n = calldata[0]; while (n != 0) { acc *= n; n -= 1 }
    var program = support.Asm{ .allocator = allocator };
    defer program.deinit();
    try program.op(&.{ 0x60, 1, 0x5F, 0x35 });
    try program.mark(0);
    try program.op(&.{ 0x80, 0x15 });
    try program.pushLabel(1);
    try program.op(&.{ 0x57, 0x80, 0x91, 0x02, 0x90, 0x60, 1, 0x90, 0x03 });
    try program.pushLabel(0);
    try program.op(&.{0x56});
    try program.mark(1);
    try program.op(&.{ 0x50, 0x00 });
    const code = try program.finish();
    for ([_]u256{ 0, 1, 5, 20, 34, 57, 100 }) |n| {
        var want: u256 = 1;
        var k: u256 = n;
        while (k != 0) : (k -= 1) want *%= k;
        var calldata: [32]u8 = undefined;
        std.mem.writeInt(u256, &calldata, n, .big);
        var out = try expectSame(allocator, code, 1_000_000, &calldata, .{});
        defer out.deinit(allocator);
        try testing.expectEqualSlices(u256, &.{want}, out.stack);
    }
}

test "x86_64: a loop agrees at every gas value" {
    const allocator = testing.allocator;
    // The loop of `fibonacci` with 3 iterations: every block runs out of gas
    // at some value below the full cost.
    var code = fibonacci;
    code[5] = 3;
    var full = try expectSame(allocator, &code, 10_000, &.{}, .{});
    defer full.deinit(allocator);
    const cost: usize = @intCast(10_000 - full.gas);
    for (0..cost + 2) |gas| {
        var out = try expectSame(allocator, &code, @intCast(gas), &.{}, .{});
        defer out.deinit(allocator);
        try testing.expectEqual(if (gas >= cost) ExitCode.stop else ExitCode.out_of_gas, out.code);
    }
}

test "x86_64: out of gas, stack underflow, stack overflow, invalid opcode" {
    const allocator = testing.allocator;
    var exact = try expectSame(allocator, &.{ 0x60, 0x01, 0x5F, 0x35, 0x01, 0x00 }, 11, &.{}, .{});
    defer exact.deinit(allocator);
    try testing.expectEqual(ExitCode.stop, exact.code);
    try testing.expectEqual(@as(i64, 0), exact.gas);
    var short = try expectSame(allocator, &.{ 0x60, 0x01, 0x5F, 0x35, 0x01, 0x00 }, 10, &.{}, .{});
    defer short.deinit(allocator);
    try testing.expectEqual(ExitCode.out_of_gas, short.code);

    var under = try expectSame(allocator, &.{ 0x60, 0x01, 0x01, 0x00 }, 1000, &.{}, .{});
    defer under.deinit(allocator);
    try testing.expectEqual(ExitCode.stack_underflow, under.code);

    // JUMPDEST PUSH1 1 PUSH1 0 JUMP: grows until the 1025th push.
    var over = try expectSame(allocator, &.{ 0x5B, 0x60, 0x01, 0x60, 0x00, 0x56 }, 1_000_000, &.{}, .{});
    defer over.deinit(allocator);
    try testing.expectEqual(ExitCode.stack_overflow, over.code);

    // One block that pushes exactly 1024 items fits; one more does not.
    var pushes: [1026]u8 = @splat(0x36);
    pushes[1024] = 0x00;
    var fill = try expectSame(allocator, pushes[0..1025], 1_000_000, &.{}, .{});
    defer fill.deinit(allocator);
    try testing.expectEqual(ExitCode.stop, fill.code);
    try testing.expectEqual(@as(usize, 1024), fill.stack.len);
    pushes[1024] = 0x36;
    pushes[1025] = 0x00;
    var spill = try expectSame(allocator, &pushes, 1_000_000, &.{}, .{});
    defer spill.deinit(allocator);
    try testing.expectEqual(ExitCode.stack_overflow, spill.code);

    var invalid = try expectSame(allocator, &.{ 0x60, 0x01, 0xFE }, 1000, &.{}, .{});
    defer invalid.deinit(allocator);
    try testing.expectEqual(ExitCode.invalid_opcode, invalid.code);
    var unassigned = try expectSame(allocator, &.{ 0x60, 0x01, 0xFE, 0x0C }, 1000, &.{}, .{});
    defer unassigned.deinit(allocator);
    try testing.expectEqual(ExitCode.invalid_opcode, unassigned.code);
}

test "x86_64: GAS, PC, CALLDATASIZE and MSIZE read exact values mid-block" {
    const allocator = testing.allocator;
    // PUSH1 1 POP GAS PUSH1 1 ADD STOP: GAS sees 100 - 3 - 2 - 2 = 93
    var gas = try expectSame(allocator, &.{ 0x60, 0x01, 0x50, 0x5A, 0x60, 0x01, 0x01, 0x00 }, 100, &.{}, .{});
    defer gas.deinit(allocator);
    try testing.expectEqualSlices(u256, &.{94}, gas.stack);
    try testing.expectEqual(@as(i64, 87), gas.gas);

    // MSIZE PC CALLDATASIZE PUSH1 0x21 MLOAD POP MSIZE GAS STOP
    var words = try expectSame(allocator, &.{ 0x59, 0x58, 0x36, 0x60, 0x21, 0x51, 0x50, 0x59, 0x5A, 0x00 }, 1000, &.{ 1, 2, 3 }, .{});
    defer words.deinit(allocator);
    // 2 + 2 + 2 + 3 + 3 + 9 (bytes 33..65 need three words) + 2 + 2 + 2
    try testing.expectEqualSlices(u256, &.{ 1000 - 27, 96, 3, 1, 0 }, words.stack);
}

test "x86_64: PUSH sizes, truncated PUSH, and every DUP and SWAP over constants and slots" {
    const allocator = testing.allocator;
    var sizes: std.ArrayList(u8) = .empty;
    defer sizes.deinit(allocator);
    for (1..33) |n| {
        try sizes.append(allocator, @intCast(0x5F + n));
        for (0..n) |k| try sizes.append(allocator, @intCast(0xF0 ^ (n * 7 + k)));
    }
    try sizes.appendSlice(allocator, &.{ 0x5F, 0x7F, 0xAB, 0xCD }); // PUSH0, truncated PUSH32
    var pushed = try expectSame(allocator, sizes.items, 10_000, &.{}, .{});
    defer pushed.deinit(allocator);
    try testing.expectEqual(@as(usize, 34), pushed.stack.len);
    try testing.expectEqual(@as(u256, 0xABCD) << 240, pushed.stack[0]);
    try testing.expectEqual(@as(u256, 0), pushed.stack[1]);

    var calldata: [32]u8 = undefined;
    std.mem.writeInt(u256, &calldata, 0xC0FFEE << 200 | 0xBEEF, .big);
    for (1..17) |n| {
        for (0..4) |layout| {
            var code: std.ArrayList(u8) = .empty;
            defer code.deinit(allocator);
            // 17 items; `layout` decides which are constants.
            for (0..17) |k| {
                const constant = switch (layout) {
                    0 => true,
                    1 => false,
                    2 => k % 2 == 0,
                    else => k % 3 == 0,
                };
                if (constant) {
                    try code.appendSlice(allocator, &.{ 0x61, @intCast(k), 0x77 });
                } else {
                    try code.appendSlice(allocator, &.{ 0x5F, 0x35, 0x60, @intCast(k), 0x01 });
                }
            }
            try code.appendSlice(allocator, &.{ @intCast(0x8F + n), @intCast(0x7F + n), @intCast(0x8F + n), 0x00 });
            var out = try expectSame(allocator, code.items, 100_000, &calldata, .{});
            defer out.deinit(allocator);
            try testing.expectEqual(@as(usize, 18), out.stack.len);
        }
    }
}

test "x86_64: memory stores, loads, MSIZE, MCOPY, hashing and both return paths" {
    const allocator = testing.allocator;
    var program = support.Asm{ .allocator = allocator };
    defer program.deinit();
    // mem[0..32] = calldata word; mem[64..96] = constant; mem[95] = 0xEE;
    // mem[100..132] = mload(31) (helper, then inline); mcopy(7, 60, 40);
    // mem[160..192] = keccak(mem[0..100]); mem[192..224] = msize.
    try program.op(&.{ 0x5F, 0x35, 0x5F, 0x52 });
    try program.push(0x1122334455667788_99AABBCCDDEEFF00_0123456789ABCDEF_FEDCBA9876543210);
    try program.op(&.{ 0x60, 64, 0x52 });
    try program.op(&.{ 0x60, 0xEE, 0x60, 95, 0x53 });
    try program.op(&.{ 0x60, 31, 0x51, 0x60, 100, 0x52 });
    try program.op(&.{ 0x60, 40, 0x60, 60, 0x60, 7, 0x5E });
    try program.op(&.{ 0x60, 100, 0x5F, 0x20, 0x60, 160, 0x52 });
    try program.op(&.{ 0x59, 0x60, 192, 0x52 });
    // The same again with offsets the compiler cannot know.
    try program.op(&.{ 0x60, 32, 0x35, 0x80, 0x51, 0x90, 0x60, 1, 0x01, 0x52 });
    try program.op(&.{ 0x60, 0x7A, 0x60, 32, 0x35, 0x53 });
    try program.op(&.{ 0x59, 0x5F, 0xF3 });
    const code = try program.finish();
    var calldata: [64]u8 = undefined;
    std.mem.writeInt(u256, calldata[0..32], 0xA1A2A3A4_B1B2B3B4 << 190 | 0x7788, .big);
    for ([_]u256{ 0, 5, 64, 191, 192, 193, 224, 1000, 1 << 32, 1 << 64, support.max_u256 }) |offset| {
        std.mem.writeInt(u256, calldata[32..64], offset, .big);
        var out = try expectSame(allocator, code, 1_000_000, &calldata, .{});
        defer out.deinit(allocator);
        if (offset <= 1000) {
            try testing.expectEqual(ExitCode.return_ok, out.code);
            try testing.expectEqual(out.memory.len, out.output.len);
            try testing.expect(out.memory.len >= 224);
        } else {
            try testing.expect(out.code.isExceptional());
        }
    }
    // REVERT keeps gas and returns the bytes.
    var reverted = try expectSame(allocator, &.{ 0x60, 0xAA, 0x5F, 0x53, 0x60, 1, 0x5F, 0xFD }, 1000, &.{}, .{});
    defer reverted.deinit(allocator);
    try testing.expectEqual(ExitCode.revert, reverted.code);
    try testing.expectEqualSlices(u8, &.{0xAA}, reverted.output);
    try testing.expectEqual(@as(i64, 1000 - 3 - 2 - 3 - 3 - 3 - 2), reverted.gas);
    // An empty RETURN at a huge offset expands nothing.
    var empty = try expectSame(allocator, &.{ 0x5F, 0x5F, 0x19, 0xF3 }, 1000, &.{}, .{});
    defer empty.deinit(allocator);
    try testing.expectEqual(ExitCode.return_ok, empty.code);
    try testing.expectEqual(@as(usize, 0), empty.output.len);
}

test "x86_64: CALLDATALOAD in bounds, across the end, past the end and huge" {
    const allocator = testing.allocator;
    var calldata: [70]u8 = undefined;
    for (&calldata, 0..) |*byte, index| byte.* = @intCast(index + 1);
    for ([_]u256{ 0, 1, 37, 38, 39, 69, 70, 71, 1 << 32, (1 << 64) - 1, 1 << 64, 1 << 128, support.max_u256 }) |offset| {
        var buf: [32]u8 = @splat(0);
        if (offset < calldata.len) {
            const start: usize = @intCast(offset);
            const count = @min(32, calldata.len - start);
            @memcpy(buf[0..count], calldata[start..][0..count]);
        }
        const want = std.mem.readInt(u256, &buf, .big);
        // Constant offset, then an offset computed at run time.
        var constant: std.ArrayList(u8) = .empty;
        defer constant.deinit(allocator);
        try support.push32(&constant, allocator, offset);
        try constant.appendSlice(allocator, &.{ 0x35, 0x00 });
        var first = try expectSame(allocator, constant.items, 1000, &calldata, .{});
        defer first.deinit(allocator);
        try testing.expectEqualSlices(u256, &.{want}, first.stack);

        var dynamic: std.ArrayList(u8) = .empty;
        defer dynamic.deinit(allocator);
        try support.push32(&dynamic, allocator, offset);
        try dynamic.appendSlice(allocator, &.{ 0x36, 0x01, 0x36, 0x90, 0x03, 0x35, 0x00 });
        var second = try expectSame(allocator, dynamic.items, 1000, &calldata, .{});
        defer second.deinit(allocator);
        try testing.expectEqualSlices(u256, &.{want}, second.stack);
    }
    // No calldata at all.
    var none = try expectSame(allocator, &.{ 0x5F, 0x35, 0x00 }, 1000, &.{}, .{});
    defer none.deinit(allocator);
    try testing.expectEqualSlices(u256, &.{0}, none.stack);
}

test "x86_64: memory expansion gas is exact and unaffordable expansion halts" {
    const allocator = testing.allocator;
    // PUSH1 1 PUSH2 0x1000 MSTORE STOP: 129 words cost 3 * 129 + 129^2 / 512.
    const code = [_]u8{ 0x60, 0x01, 0x61, 0x10, 0x00, 0x52, 0x00 };
    const cost = 3 + 3 + 3 + 3 * 129 + 129 * 129 / 512;
    var exact = try expectSame(allocator, &code, cost, &.{}, .{});
    defer exact.deinit(allocator);
    try testing.expectEqual(ExitCode.stop, exact.code);
    try testing.expectEqual(@as(i64, 0), exact.gas);
    try testing.expectEqual(@as(usize, 129 * 32), exact.memory.len);
    var short = try expectSame(allocator, &code, cost - 1, &.{}, .{});
    defer short.deinit(allocator);
    try testing.expectEqual(ExitCode.out_of_gas, short.code);

    // Offsets that cannot be paid for or represented, constant and dynamic.
    for ([_]u8{ 0x51, 0x52, 0x53 }) |op| {
        for ([_]u256{ 1 << 30, (1 << 64) - 32, (1 << 64) - 1, 1 << 64, support.max_u256 }) |offset| {
            for (0..2) |dynamic| {
                var program: std.ArrayList(u8) = .empty;
                defer program.deinit(allocator);
                try program.appendSlice(allocator, &.{ 0x60, 0x01 });
                try support.push32(&program, allocator, offset);
                if (dynamic == 1) try program.appendSlice(allocator, &.{ 0x36, 0x01 });
                try program.appendSlice(allocator, &.{ op, 0x00 });
                var out = try expectSame(allocator, program.items, 1_000_000, &.{}, .{});
                defer out.deinit(allocator);
                try testing.expect(out.code.isExceptional());
                try testing.expectEqual(@as(i64, 0), out.gas);
            }
        }
    }
}

test "x86_64: the instruction budget ends a run with a clean fallback" {
    const allocator = testing.allocator;
    var loaded = (try Loaded.init(allocator, &fibonacci, .{})) orelse return error.NotCompiled;
    defer loaded.deinit();
    const frame = try allocator.create(Frame);
    defer allocator.destroy(frame);
    frame.init(100_000, &.{}, &support.default_helpers);
    defer frame.deinit();
    frame.ctx.instruction_budget = 40;
    try testing.expectEqual(ExitCode.fallback, try loaded.run(&frame.ctx));
    try testing.expectEqual(@as(i64, 100_000), frame.ctx.gas_remaining);
    try testing.expectEqual(frame.ctx.stack_base, frame.ctx.stack_ptr);
    try testing.expectEqual(@backingInt(ExitCode.fallback), frame.ctx.exit_code);

    // With enough budget the same context finishes.
    frame.ctx.instruction_budget = jit.instruction_limit;
    try testing.expectEqual(ExitCode.stop, try loaded.run(&frame.ctx));
    try testing.expectEqualSlices(u256, &.{2178309}, frame.stackItems());

    // Without budget counting, only gas bounds the loop.
    var uncounted = (try Loaded.init(allocator, &fibonacci, .{ .instruction_budget = false })) orelse return error.NotCompiled;
    defer uncounted.deinit();
    try testing.expect(uncounted.assembly.code.len < loaded.assembly.code.len);
    const second = try allocator.create(Frame);
    defer allocator.destroy(second);
    second.init(100_000, &.{}, &support.default_helpers);
    defer second.deinit();
    second.ctx.instruction_budget = 0;
    try testing.expectEqual(ExitCode.stop, try uncounted.run(&second.ctx));
}

test "x86_64: ineligible code and the fallback guard" {
    const allocator = testing.allocator;
    try testing.expectEqual(@as(?jit.X86_64Assembly, null), try jit.assembleX86_64(allocator, &.{}, .{}));
    // SLOAD without `stateful`, and KECCAK256 without a helper.
    try testing.expectEqual(@as(?jit.X86_64Assembly, null), try jit.assembleX86_64(allocator, &.{ 0x5F, 0x54, 0x00 }, .{}));
    try testing.expectEqual(@as(?jit.X86_64Assembly, null), try jit.assembleX86_64(allocator, &.{ 0x5F, 0x5F, 0x20, 0x00 }, .{ .keccak256 = false }));
    // Dead unsupported code does not matter.
    var dead = (try jit.assembleX86_64(allocator, &.{ 0x00, 0x54 }, .{})) orelse return error.NotCompiled;
    defer dead.deinit(allocator);
    try testing.expectEqual(@as(usize, 0), dead.tableLen());
    try testing.expectEqual(dead.code.len, dead.bytes().len);

    // Exceptional halts replay through the guard when asked.
    var loaded = (try Loaded.init(allocator, &.{ 0x60, 1, 0xFE }, .{ .replay_exceptional_halts = true })) orelse return error.NotCompiled;
    defer loaded.deinit();
    const frame = try allocator.create(Frame);
    defer allocator.destroy(frame);
    frame.init(500, &.{}, &support.default_helpers);
    defer frame.deinit();
    try testing.expectEqual(ExitCode.fallback, try loaded.run(&frame.ctx));
    try testing.expectEqual(@as(i64, 500), frame.ctx.gas_remaining);
}

/// A host for the stateful opcodes: eight storage and eight transient slots,
/// a log digest, and a static flag that rejects writes.
const MockHost = struct {
    storage: [8]u256 = @splat(0),
    transient: [8]u256 = @splat(0),
    logs: u64 = 0,
    topic_sum: u256 = 0,
    calls: u64 = 0,
    destroyed: bool = false,
    is_static: bool = false,

    const ok: u32 = 0;
    const oog: u32 = @backingInt(ExitCode.out_of_gas);
    const rejected: u32 = @backingInt(ExitCode.invalid_opcode);

    fn context(raw: *anyopaque) *JitContext {
        return @ptrCast(@alignCast(raw));
    }

    fn host(ctx: *JitContext) *MockHost {
        return @ptrCast(@alignCast(ctx.host_ctx.?));
    }

    fn charge(ctx: *JitContext, amount: i64) bool {
        if (ctx.gas_remaining < amount) return false;
        ctx.gas_remaining -= amount;
        return true;
    }

    fn sload(raw: *anyopaque) callconv(.c) u32 {
        const ctx = context(raw);
        if (!charge(ctx, 100)) return oog;
        ctx.stack_ptr[0] = host(ctx).storage[@intCast(ctx.stack_ptr[0] & 7)];
        return ok;
    }

    fn sstore(raw: *anyopaque) callconv(.c) u32 {
        const ctx = context(raw);
        if (host(ctx).is_static) return rejected;
        if (!charge(ctx, 5000)) return oog;
        host(ctx).storage[@intCast(ctx.stack_ptr[0] & 7)] = ctx.stack_ptr[1];
        ctx.stack_ptr += 2;
        return ok;
    }

    fn tload(raw: *anyopaque) callconv(.c) u32 {
        const ctx = context(raw);
        if (!charge(ctx, 100)) return oog;
        ctx.stack_ptr[0] = host(ctx).transient[@intCast(ctx.stack_ptr[0] & 7)];
        return ok;
    }

    fn tstore(raw: *anyopaque) callconv(.c) u32 {
        const ctx = context(raw);
        if (host(ctx).is_static) return rejected;
        if (!charge(ctx, 100)) return oog;
        host(ctx).transient[@intCast(ctx.stack_ptr[0] & 7)] = ctx.stack_ptr[1];
        ctx.stack_ptr += 2;
        return ok;
    }

    fn log2(raw: *anyopaque) callconv(.c) u32 {
        const ctx = context(raw);
        if (host(ctx).is_static) return rejected;
        if (!charge(ctx, 375 * 3)) return oog;
        host(ctx).logs += 1;
        host(ctx).topic_sum +%= ctx.stack_ptr[2] +% ctx.stack_ptr[3] *% 3;
        ctx.stack_ptr += 4;
        return ok;
    }

    fn timestamp(raw: *anyopaque) callconv(.c) u32 {
        const ctx = context(raw);
        if (!charge(ctx, 2)) return oog;
        ctx.stack_ptr -= 1;
        ctx.stack_ptr[0] = 1_700_000_000;
        return ok;
    }

    /// Pops six items and pushes the callee's address as the "success" word,
    /// so the test sees which operand order the trampoline received.
    fn staticcall(raw: *anyopaque) callconv(.c) u32 {
        const ctx = context(raw);
        if (!charge(ctx, 100)) return oog;
        host(ctx).calls += 1;
        const callee = ctx.stack_ptr[1];
        ctx.stack_ptr += 5;
        ctx.stack_ptr[0] = callee;
        return ok;
    }

    fn selfdestruct(raw: *anyopaque) callconv(.c) u32 {
        const ctx = context(raw);
        if (host(ctx).is_static) return rejected;
        host(ctx).destroyed = true;
        ctx.stack_ptr += 1;
        return ok;
    }

    fn helpers() jit.RuntimeHelpers {
        var table = jit.default_helpers;
        table.host = .{
            .sload = &sload,
            .sstore = &sstore,
            .tload = &tload,
            .tstore = &tstore,
            .log2 = &log2,
            .timestamp = &timestamp,
            .staticcall = &staticcall,
            .selfdestruct = &selfdestruct,
        };
        return table;
    }
};

const stateful = Options{ .stateful = true };

/// Runs `loaded` (either backend) against a fresh mock host.
fn runStateful(allocator: std.mem.Allocator, loaded: anytype, mock: *MockHost, gas: i64, calldata: []const u8) !Outcome {
    const table = MockHost.helpers();
    const frame = try allocator.create(Frame);
    defer allocator.destroy(frame);
    frame.init(gas, calldata, &table);
    defer frame.deinit();
    frame.ctx.host_ctx = mock;
    frame.ctx.address = .{ 0xA1, 0xA2, 0xA3, 0 };
    frame.ctx.caller = .{ 0xC1, 0xC2, 0xC3, 0 };
    frame.ctx.callvalue = .{ 1, 2, 3, 4 };
    frame.ctx.timestamp = 1_700_000_000;
    frame.ctx.number = 19_000_000;
    frame.ctx.gaslimit = 30_000_000;
    frame.ctx.chainid = 1;
    frame.ctx.origin = .{ 0xE1, 0xE2, 0xE3, 0 };
    frame.ctx.coinbase = .{ 0xB1, 0xB2, 0xB3, 0 };
    frame.ctx.gasprice = .{ 20_000_000_000, 0, 0, 0 };
    frame.ctx.prevrandao = .{ 0x11, 0x22, 0x33, 0x44 };
    frame.ctx.basefee = .{ 15_000_000_000, 0, 0, 0 };
    frame.ctx.blobbasefee = .{ 7, 0, 0, 0 };
    const exit = try loaded.run(&frame.ctx);
    return Outcome.capture(allocator, frame, exit);
}

/// Runs stateful `code` on both backends, each with its own host, and
/// requires the same outcome and the same host state. Returns the x86-64
/// outcome and writes its host to `mock`.
fn expectStateful(allocator: std.mem.Allocator, code: []const u8, mock: *MockHost, gas: i64, calldata: []const u8) !Outcome {
    var x86_loaded = (try Loaded.init(allocator, code, stateful)) orelse return error.NotCompiled;
    defer x86_loaded.deinit();
    var a64_loaded = (try support.Loaded.init(allocator, code, stateful)) orelse return error.NotCompiled;
    defer a64_loaded.deinit();
    var a64_mock = mock.*;
    var a64 = try runStateful(allocator, &a64_loaded, &a64_mock, gas, calldata);
    defer a64.deinit(allocator);
    var got = try runStateful(allocator, &x86_loaded, mock, gas, calldata);
    errdefer got.deinit(allocator);
    try expectEqualOutcome(a64, got);
    try testing.expectEqual(a64_mock, mock.*);
    return got;
}

test "x86_64 stateful: storage, transient storage, logs and environment through trampolines" {
    const allocator = testing.allocator;
    var program = support.Asm{ .allocator = allocator };
    defer program.deinit();
    // sstore(1, 7 + calldata); tstore(2, sload(1) * 3); log2(0, 0, t1, t2)
    try program.op(&.{ 0x5F, 0x35, 0x60, 7, 0x01, 0x60, 1, 0x55 });
    try program.op(&.{ 0x60, 3, 0x60, 1, 0x54, 0x02, 0x60, 2, 0x5D });
    try program.op(&.{ 0x60, 0x22, 0x60, 0x11, 0x5F, 0x5F, 0xA2 });
    // mem[0] = tload(2) + timestamp; mem[32] = address; mem[64] = caller;
    // mem[96] = callvalue; mem[128] = codesize; return all.
    try program.op(&.{ 0x60, 2, 0x5C, 0x42, 0x01, 0x5F, 0x52 });
    try program.op(&.{ 0x30, 0x60, 32, 0x52, 0x33, 0x60, 64, 0x52, 0x34, 0x60, 96, 0x52, 0x38, 0x60, 128, 0x52 });
    try program.op(&.{ 0x60, 160, 0x5F, 0xF3 });
    const code = try program.finish();
    var calldata: [32]u8 = undefined;
    std.mem.writeInt(u256, &calldata, 35, .big);

    var mock: MockHost = .{};
    var out = try expectStateful(allocator, code, &mock, 100_000, &calldata);
    defer out.deinit(allocator);
    try testing.expectEqual(ExitCode.return_ok, out.code);
    try testing.expectEqual(@as(u256, 42), mock.storage[1]);
    try testing.expectEqual(@as(u256, 126), mock.transient[2]);
    try testing.expectEqual(@as(u64, 1), mock.logs);
    try testing.expectEqual(@as(u256, 0x11 + 3 * 0x22), mock.topic_sum);
    try testing.expectEqual(@as(u256, 126 + 1_700_000_000), std.mem.readInt(u256, out.output[0..32], .big));
    try testing.expectEqual(@as(u256, 0xA3 << 128 | 0xA2 << 64 | 0xA1), std.mem.readInt(u256, out.output[32..64], .big));
    try testing.expectEqual(@as(u256, 0xC3 << 128 | 0xC2 << 64 | 0xC1), std.mem.readInt(u256, out.output[64..96], .big));
    try testing.expectEqual(@as(u256, 4 << 192 | 3 << 128 | 2 << 64 | 1), std.mem.readInt(u256, out.output[96..128], .big));
    try testing.expectEqual(@as(u256, code.len), std.mem.readInt(u256, out.output[128..160], .big));

    // Out of gas inside a trampoline is exceptional and writes nothing more.
    var poor: MockHost = .{};
    var short = try expectStateful(allocator, code, &poor, 5_000, &calldata);
    defer short.deinit(allocator);
    try testing.expectEqual(ExitCode.out_of_gas, short.code);
    try testing.expectEqual(@as(i64, 0), short.gas);
    try testing.expectEqual(@as(u256, 0), poor.storage[1]);
}

test "x86_64 stateful: all inline environment opcodes match AArch64" {
    const allocator = testing.allocator;
    var program = support.Asm{ .allocator = allocator };
    defer program.deinit();
    // ORIGIN, GASPRICE, COINBASE, TIMESTAMP, NUMBER, PREVRANDAO, GASLIMIT, CHAINID, BASEFEE, BLOBBASEFEE
    const ops = [_]u8{ 0x32, 0x3A, 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x48, 0x4A };
    for (ops, 0..) |op, i| {
        const off: u16 = @intCast(i * 32);
        try program.op(&.{op});
        try program.op(&.{ 0x61, @intCast(off >> 8), @intCast(off & 0xFF), 0x52 });
    }
    try program.op(&.{ 0x61, 0x01, 0x40, 0x5F, 0xF3 }); // RETURN(0, 320)
    const code = try program.finish();

    var mock: MockHost = .{};
    var out = try expectStateful(allocator, code, &mock, 100_000, &.{});
    defer out.deinit(allocator);
    try testing.expectEqual(ExitCode.return_ok, out.code);
    const want = [_]u256{
        @as(u256, 0xE3) << 128 | @as(u256, 0xE2) << 64 | 0xE1,
        20_000_000_000,
        @as(u256, 0xB3) << 128 | @as(u256, 0xB2) << 64 | 0xB1,
        1_700_000_000,
        19_000_000,
        @as(u256, 0x44) << 192 | @as(u256, 0x33) << 128 | @as(u256, 0x22) << 64 | 0x11,
        30_000_000,
        1,
        15_000_000_000,
        7,
    };
    for (want, 0..) |expected, i| {
        try testing.expectEqual(expected, std.mem.readInt(u256, out.output[i * 32 ..][0..32], .big));
    }
}

test "x86_64 stateful: STATICCALL operands, is_static rejection, SELFDESTRUCT and null trampolines" {
    const allocator = testing.allocator;
    // staticcall(gas, 0xCA11, 0, 0, 0, 0) then sstore(3, result)
    const call_code = [_]u8{ 0x5F, 0x5F, 0x5F, 0x5F, 0x61, 0xCA, 0x11, 0x5A, 0xFA, 0x60, 3, 0x55, 0x00 };
    var mock: MockHost = .{};
    var called = try expectStateful(allocator, &call_code, &mock, 100_000, &.{});
    defer called.deinit(allocator);
    try testing.expectEqual(ExitCode.stop, called.code);
    try testing.expectEqual(@as(u64, 1), mock.calls);
    try testing.expectEqual(@as(u256, 0xCA11), mock.storage[3]);
    try testing.expectEqual(@as(usize, 0), called.stack.len);

    // In a static frame the read still works and every write is rejected.
    for ([_][]const u8{
        &.{ 0x60, 1, 0x60, 1, 0x55, 0x00 },
        &.{ 0x60, 1, 0x60, 1, 0x5D, 0x00 },
        &.{ 0x5F, 0x5F, 0x5F, 0x5F, 0xA2, 0x00 },
        &.{ 0x5F, 0xFF },
    }) |code| {
        var static_host: MockHost = .{ .is_static = true };
        var out = try expectStateful(allocator, code, &static_host, 100_000, &.{});
        defer out.deinit(allocator);
        try testing.expectEqual(ExitCode.invalid_opcode, out.code);
        try testing.expectEqual(@as(i64, 0), out.gas);
        try testing.expectEqual(MockHost{ .is_static = true }, static_host);
    }
    var reader: MockHost = .{ .is_static = true };
    reader.storage[5] = 99;
    var read = try expectStateful(allocator, &.{ 0x60, 5, 0x54, 0x00 }, &reader, 1000, &.{});
    defer read.deinit(allocator);
    try testing.expectEqualSlices(u256, &.{99}, read.stack);
    try testing.expectEqual(@as(i64, 1000 - 3 - 100), read.gas);

    // SELFDESTRUCT ends the frame; the code after it is dead.
    var doomed: MockHost = .{};
    var destroyed = try expectStateful(allocator, &.{ 0x60, 9, 0x5F, 0xFF, 0xFE }, &doomed, 1000, &.{});
    defer destroyed.deinit(allocator);
    try testing.expectEqual(ExitCode.stop, destroyed.code);
    try testing.expect(doomed.destroyed);
    try testing.expectEqualSlices(u256, &.{9}, destroyed.stack);

    // BALANCE has no trampoline in this host: the run falls back untouched.
    var absent: MockHost = .{};
    var fell = try expectStateful(allocator, &.{ 0x60, 7, 0x60, 1, 0x55, 0x5F, 0x31, 0x00 }, &absent, 100_000, &.{});
    defer fell.deinit(allocator);
    try testing.expectEqual(ExitCode.fallback, fell.code);
    try testing.expectEqual(@as(i64, 100_000), fell.gas);
    // Under `stateful`, an unassigned opcode is an exceptional halt.
    var unassigned: MockHost = .{};
    var halted = try expectStateful(allocator, &.{ 0x60, 1, 0x0C }, &unassigned, 1000, &.{});
    defer halted.deinit(allocator);
    try testing.expectEqual(ExitCode.invalid_opcode, halted.code);
}

test "x86_64: random straight-line programs match the reference and the AArch64 backend" {
    const allocator = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0xB2_8664);
    const random = prng.random();
    const binary = [_]u8{ 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x0B, 0x10, 0x11, 0x12, 0x13, 0x14, 0x16, 0x17, 0x18, 0x1A, 0x1B, 0x1C, 0x1D };
    var calldata: [128]u8 = undefined;
    for (0..300) |_| {
        random.bytes(&calldata);
        if (random.boolean()) @memset(calldata[0..24], 0);
        var code: std.ArrayList(u8) = .empty;
        defer code.deinit(allocator);
        var height: usize = 0;
        for (0..random.intRangeAtMost(usize, 4, 60)) |_| {
            const choice = random.uintLessThan(u8, 100);
            if (height < 2 or choice < 25) {
                // A constant of a random width, or a calldata word.
                if (random.boolean()) {
                    const width = random.intRangeAtMost(u8, 1, 32);
                    try code.append(allocator, 0x5F + width);
                    for (0..width) |_| try code.append(allocator, random.int(u8));
                } else {
                    try code.appendSlice(allocator, &.{ 0x60, random.uintLessThan(u8, 4) * 32, 0x35 });
                }
                height += 1;
            } else if (choice < 60) {
                try code.append(allocator, binary[random.uintLessThan(usize, binary.len)]);
                height -= 1;
            } else if (choice < 70) {
                try code.append(allocator, if (random.boolean()) 0x15 else 0x19);
            } else if (choice < 80 and height < 40) {
                try code.append(allocator, 0x80 + random.uintLessThan(u8, @intCast(@min(height, 16))));
                height += 1;
            } else if (choice < 90) {
                try code.append(allocator, 0x90 + random.uintLessThan(u8, @intCast(@min(height - 1, 16))));
            } else if (choice < 95 and height >= 3) {
                try code.append(allocator, if (random.boolean()) 0x08 else 0x09);
                height -= 2;
            } else {
                // Through memory at a small offset and back.
                try code.appendSlice(allocator, &.{ 0x60, random.uintLessThan(u8, 70), 0x52, 0x60, random.uintLessThan(u8, 70), 0x51 });
            }
        }
        try code.append(allocator, 0x00);
        var out = try expectSame(allocator, code.items, 1_000_000, &calldata, .{});
        defer out.deinit(allocator);
        try testing.expectEqual(ExitCode.stop, out.code);
        try testing.expectEqual(height, out.stack.len);
    }
}

test "x86_64: inline emitMemFastGrow expands MSTORE and MLOAD within capacity without C helpers" {
    const allocator = testing.allocator;
    // MSTORE(0, 0xCAFE), MSTORE(0x40, 0xBEEF), unaligned MSTORE(0x55, 0x1234), MLOAD(0xA0), MSIZE, STOP.
    const code = [_]u8{
        0x61, 0xCA, 0xFE, 0x5F, 0x52, // PUSH2 0xCAFE; PUSH0; MSTORE
        0x61, 0xBE, 0xEF, 0x60, 0x40, 0x52, // PUSH2 0xBEEF; PUSH1 0x40; MSTORE
        0x61, 0x12, 0x34, 0x60, 0x55, 0x52, // PUSH2 0x1234; PUSH1 0x55; MSTORE
        0x60, 0xA0, 0x51, // PUSH1 0xA0; MLOAD (expands to 0xC0)
        0x59, 0x00, // MSIZE; STOP
    };
    var out = try expectSame(allocator, &code, 100_000, &.{}, .{});
    defer out.deinit(allocator);
    try testing.expectEqual(ExitCode.stop, out.code);
    try testing.expectEqualSlices(u256, &.{ 0xC0, 0 }, out.stack);

    // Run directly with poisoned backing memory and trap helpers to prove zero C-helper calls and exact zero-fill.
    const Trap = struct {
        fn boom(_: *JitContext) callconv(.c) u32 {
            return @backingInt(ExitCode.invalid_opcode);
        }
        fn noop(_: *JitContext) callconv(.c) void {}
    };
    var loaded = (try Loaded.init(allocator, &code, .{})).?;
    defer loaded.deinit();
    var helpers = support.default_helpers;
    helpers.mload = &Trap.boom;
    helpers.mstore = &Trap.boom;
    helpers.memory_resize = null;
    helpers.memory_free = &Trap.noop;
    var mem_buf: [512]u8 align(32) = @splat(0xCC);
    const frame = try allocator.create(Frame);
    defer allocator.destroy(frame);
    frame.init(100_000, &.{}, &helpers);
    defer frame.deinit();
    frame.ctx.memory_ptr = &mem_buf;
    frame.ctx.memory_cap = mem_buf.len;
    const exit = try loaded.run(&frame.ctx);
    try testing.expectEqual(ExitCode.stop, exit);
    try testing.expectEqual(@as(usize, 0xC0), frame.ctx.memory_len);
    try testing.expectEqual(out.gas, frame.ctx.gas_remaining);
    try testing.expectEqualSlices(u8, out.memory, mem_buf[0..frame.ctx.memory_len]);
}

test "x86_64: inline dynamic SHL/SHR/SAR and SIGNEXTEND across all limb boundaries" {
    const allocator = testing.allocator;
    const vals = [_]u256{
        0x8000_0000_0000_0000_FEDC_BA98_7654_3210_0123_4567_89AB_CDEF_8080_7F7F_00FF_AA55,
        0x7FFF_FFFF_FFFF_FFFF_1122_3344_5566_7788_99AA_BBCC_DDEE_FF00_0001_0002_0003_0004,
        std.math.maxInt(u256),
        0,
    };
    const shifts = [_]u256{ 0, 1, 7, 31, 63, 64, 65, 127, 128, 129, 191, 192, 193, 255, 256, 512, std.math.maxInt(u256) };
    for ([_]u8{ 0x1B, 0x1C, 0x1D }) |op| {
        for (vals) |v| {
            for (shifts) |sh| {
                // Force both shift and value dynamic via CALLDATALOAD.
                var calldata: [64]u8 = undefined;
                std.mem.writeInt(u256, calldata[0..32], sh, .big);
                std.mem.writeInt(u256, calldata[32..64], v, .big);
                const code = [_]u8{ 0x60, 32, 0x35, 0x5F, 0x35, op, 0x00 };
                var out = try expectSame(allocator, &code, 100_000, &calldata, .{});
                defer out.deinit(allocator);
                try testing.expectEqual(ExitCode.stop, out.code);
            }
        }
    }
    const sext_bs = [_]u256{ 0, 1, 7, 8, 15, 16, 23, 24, 30, 31, 32, std.math.maxInt(u256) };
    for (vals) |v| {
        for (sext_bs) |b| {
            var calldata: [64]u8 = undefined;
            std.mem.writeInt(u256, calldata[0..32], b, .big);
            std.mem.writeInt(u256, calldata[32..64], v, .big);
            const code = [_]u8{ 0x60, 32, 0x35, 0x5F, 0x35, 0x0B, 0x00 };
            var out = try expectSame(allocator, &code, 100_000, &calldata, .{});
            defer out.deinit(allocator);
            try testing.expectEqual(ExitCode.stop, out.code);
        }
    }
    // Constant SIGNEXTEND at limb boundaries (b = 7, 15, 23 -> bit_in_limb = 64) on runtime values.
    const limb_vals = [_]u256{
        @as(u256, 1) << 63,
        @as(u256, 1) << 127,
        @as(u256, 1) << 191,
        0x8000_0000_0000_0000_8000_0000_0000_0000_8000_0000_0000_0000_8000_0000_0000_0000,
        0x7FFF_FFFF_FFFF_FFFF_7FFF_FFFF_FFFF_FFFF_7FFF_FFFF_FFFF_FFFF_7FFF_FFFF_FFFF_FFFF,
    };
    for ([_]u8{ 7, 15, 23 }) |b_const| {
        const code = [_]u8{ 0x5F, 0x35, 0x60, b_const, 0x0B, 0x00 };
        for (limb_vals) |v| {
            var calldata: [32]u8 = undefined;
            std.mem.writeInt(u256, &calldata, v, .big);
            var out = try expectSame(allocator, &code, 100_000, &calldata, .{});
            defer out.deinit(allocator);
            try testing.expectEqual(ExitCode.stop, out.code);
        }
    }
}

test "x86_64: inline RETURN and REVERT fast paths match reference" {
    const allocator = testing.allocator;
    const cases = [_][]const u8{
        // size == 0 constant (keeps stack item below)
        &.{ 0x60, 0x77, 0x5F, 0x60, 0x40, 0xF3 },
        &.{ 0x60, 0x77, 0x5F, 0x60, 0x40, 0xFD },
        // known_mem_bound in-bounds constant RETURN / REVERT
        &.{ 0x60, 0xAA, 0x5F, 0x52, 0x60, 0x20, 0x5F, 0xF3 },
        &.{ 0x60, 0xBB, 0x5F, 0x52, 0x60, 0x20, 0x5F, 0xFD },
        // dynamic in-bounds RETURN / REVERT
        &.{ 0x60, 0xCC, 0x5F, 0x52, 0x60, 0x20, 0x35, 0x5F, 0x35, 0xF3 },
        &.{ 0x60, 0xDD, 0x5F, 0x52, 0x60, 0x20, 0x35, 0x5F, 0x35, 0xFD },
        // expanding RETURN (falls back to ret helper and charges expansion gas)
        &.{ 0x60, 0x40, 0x60, 0x20, 0xF3 },
    };
    var calldata: [64]u8 = @splat(0);
    calldata[31] = 0x04; // off = 4
    calldata[63] = 0x10; // size = 16
    for ([_]bool{ false, true }) |inline_ret| {
        for (cases) |code| {
            var out = try expectSame(allocator, code, 100_000, &calldata, .{ .inline_return = inline_ret });
            defer out.deinit(allocator);
        }
    }
    // Custom ret callback must still be invoked when `inline_return == false`.
    const Counter = struct {
        var calls: u32 = 0;
        fn customRet(ctx: *jit.JitContext, is_revert: u32) callconv(.c) u32 {
            calls += 1;
            return jit.helpers.ret(ctx, is_revert);
        }
    };
    Counter.calls = 0;
    var custom_helpers = jit.default_helpers;
    custom_helpers.ret = &Counter.customRet;
    const ret_code = [_]u8{ 0x60, 0xAA, 0x5F, 0x52, 0x60, 0x20, 0x5F, 0xF3 };
    var loaded = (try Loaded.init(allocator, &ret_code, .{ .inline_return = false })) orelse return error.NotCompiled;
    defer loaded.deinit();
    const frame = try allocator.create(Frame);
    defer allocator.destroy(frame);
    frame.init(100_000, &.{}, &custom_helpers);
    defer frame.deinit();
    const exit = try loaded.run(&frame.ctx);
    try testing.expectEqual(ExitCode.return_ok, exit);
    // An LLVM build also runs the program as Tier 3 code on a shadow frame that
    // shares this helper table, and Tier 3 honors `inline_return == false` too.
    const expected_calls: u32 = if (jit.llvm.enabled) 2 else 1;
    try testing.expectEqual(expected_calls, Counter.calls);
}

test "x86_64: wide MUL unsigned-first, 1x4, 4x1, signed i64, 4x4 and factorial loop match reference" {
    const allocator = testing.allocator;
    const max_u64: u256 = std.math.maxInt(u64);
    const neg_one: u256 = std.math.maxInt(u256);
    const neg_small: u256 = 0 -% @as(u256, 37);
    const min_i64_u256: u256 = 0 -% (@as(u256, 1) << 63);
    const max_i64_u256: u256 = (@as(u256, 1) << 63) - 1;
    const wide_2limb: u256 = (@as(u256, 0x1234_5678_9ABC_DEF0) << 64) | 0xFEDC_BA98_7654_3211;
    const wide_4limb: u256 = 0xDEAD_BEEF_CAFE_BABE_1122_3344_5566_7788_99AA_BBCC_DDEE_FF00_0123_4567_89AB_CDEF;
    const values = [_]u256{
        0,
        1,
        42,
        max_i64_u256,
        @as(u256, 1) << 63,
        max_u64,
        neg_one,
        neg_small,
        min_i64_u256,
        min_i64_u256 - 1, // -2^63 - 1: fails i64 check
        wide_2limb,
        wide_4limb,
    };

    // Dynamic wide MUL with free registers (exercises dest_regs path) and under register
    // pressure (loads two extra live words first so free_mask < 4, exercising mem dest path).
    const code_regs = [_]u8{ 0x60, 32, 0x35, 0x5F, 0x35, 0x02, 0x00 };
    const code_mem = [_]u8{
        0x5F, 0x35, // a
        0x60, 32, 0x35, // b
        0x81, 0x81, 0x02, // DUP2 DUP2 MUL (under pressure with a, b live below)
        0x90, 0x50, 0x90, 0x50, // drop a, b leaving product
        0x00,
    };
    const code_dup_sq = [_]u8{ 0x5F, 0x35, 0x80, 0x02, 0x00 }; // a * a (aliased)

    for (values) |a| {
        var cd_sq: [32]u8 = undefined;
        std.mem.writeInt(u256, &cd_sq, a, .big);
        var sq = try expectSame(allocator, &code_dup_sq, 100_000, &cd_sq, .{});
        defer sq.deinit(allocator);
        try testing.expectEqualSlices(u256, &.{a *% a}, sq.stack);

        for (values) |b| {
            var calldata: [64]u8 = undefined;
            std.mem.writeInt(u256, calldata[0..32], a, .big);
            std.mem.writeInt(u256, calldata[32..64], b, .big);
            for ([_][]const u8{ &code_regs, &code_mem }) |code| {
                var out = try expectSame(allocator, code, 100_000, &calldata, .{});
                defer out.deinit(allocator);
                try testing.expectEqual(ExitCode.stop, out.code);
                try testing.expectEqualSlices(u256, &.{a *% b}, out.stack);
            }
        }
    }

    // Factorial(57) loop: transitions from u64*u64 (1..20!) to wide*u64 (21!..57!).
    var prog = support.Asm{ .allocator = allocator };
    defer prog.deinit();
    const loop: u8 = 0;
    const done: u8 = 1;
    // Stack: acc=1, i=57
    try prog.op(&.{ 0x60, 1, 0x60, 57 });
    try prog.mark(loop);
    try prog.op(&.{ 0x80, 0x15 }); // DUP1 ISZERO
    try prog.pushLabel(done);
    try prog.op(&.{0x57}); // JUMPI done
    try prog.op(&.{ 0x90, 0x81, 0x02, 0x90 }); // SWAP1 DUP2 MUL SWAP1 (acc*=i)
    try prog.op(&.{ 0x60, 1, 0x90, 0x03 }); // PUSH1 1 SWAP1 SUB (i-=1)
    try prog.pushLabel(loop);
    try prog.op(&.{0x56}); // JUMP loop
    try prog.mark(done);
    try prog.op(&.{ 0x50, 0x00 }); // POP STOP -> leaves 57!
    const fact_code = try prog.finish();
    var fact_out = try expectSame(allocator, fact_code, 100_000, &.{}, .{});
    defer fact_out.deinit(allocator);
    var expected_fact: u256 = 1;
    for (1..58) |k| expected_fact *%= k;
    try testing.expectEqual(ExitCode.stop, fact_out.code);
    try testing.expectEqualSlices(u256, &.{expected_fact}, fact_out.stack);
}

test "x86_64: branchless dynamic SHR/SAR and BYTE on reg64 match reference across all boundaries" {
    const allocator = testing.allocator;
    // Construct a known .reg64 value via `CALLDATALOAD(0) & max_u64` (keeps value in .reg64!).
    // Then test BOTH narrow index (`CALLDATALOAD(32) & max_u64`) and full 256-bit index (`CALLDATALOAD(32)`),
    // and BOTH reuse (`val` single-ref) and non-reuse (`DUP` retains `val` across op).
    const u64_mask_push = [_]u8{ 0x67, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF };
    const ops = [_]u8{ 0x1A, 0x1C, 0x1D }; // BYTE, SHR, SAR
    const test_vals = [_]u64{
        0,
        1,
        0x0123_4567_89AB_CDEF,
        0x8000_0000_0000_0000,
        0xFEDC_BA98_7654_3210,
        std.math.maxInt(u64),
    };
    const test_indices = [_]u256{
        0,
        1,
        7,
        22,
        23,
        24,
        25,
        26,
        27,
        28,
        29,
        30,
        31,
        32,
        33,
        63,
        64,
        65,
        255,
        256,
        std.math.maxInt(u64),
        (@as(u256, 1) << 64) | 24,
        (@as(u256, 1) << 64) | 31,
        (@as(u256, 1) << 128) | 1,
        (@as(u256, 1) << 192) | 30,
        std.math.maxInt(u256),
    };

    for (ops) |op| {
        for ([_]bool{ false, true }) |narrow_idx| {
            for ([_]bool{ false, true }) |dup_val| {
                var code: std.ArrayList(u8) = .empty;
                defer code.deinit(allocator);
                // val64 = CALLDATALOAD(0) & max_u64
                try code.appendSlice(allocator, &.{ 0x5F, 0x35 });
                try code.appendSlice(allocator, &u64_mask_push);
                try code.append(allocator, 0x16); // AND -> .reg64
                if (dup_val) try code.append(allocator, 0x80); // DUP1 -> refs == 2 (non-reuse path)
                // idx = CALLDATALOAD(32) [& max_u64 if narrow_idx]
                try code.appendSlice(allocator, &.{ 0x60, 32, 0x35 });
                if (narrow_idx) {
                    try code.appendSlice(allocator, &u64_mask_push);
                    try code.append(allocator, 0x16);
                }
                try code.appendSlice(allocator, &.{ op, 0x00 });

                for (test_vals) |v| {
                    for (test_indices) |idx| {
                        var cd: [64]u8 = undefined;
                        std.mem.writeInt(u256, cd[0..32], v, .big);
                        std.mem.writeInt(u256, cd[32..64], idx, .big);
                        var out = try expectSame(allocator, code.items, 100_000, &cd, .{});
                        defer out.deinit(allocator);
                        try testing.expectEqual(ExitCode.stop, out.code);
                    }
                }
            }
        }
    }
}

fn runX86Features(
    allocator: std.mem.Allocator,
    code: []const u8,
    gas: i64,
    calldata: []const u8,
    options: Options,
    use_movbe: bool,
    use_lzcnt: bool,
) !Outcome {
    var loaded = (try Loaded.initWithFeatures(allocator, code, options, use_movbe, use_lzcnt)) orelse return error.NotCompiled;
    defer loaded.deinit();
    const frame = try allocator.create(Frame);
    defer allocator.destroy(frame);
    frame.init(gas, calldata, &support.default_helpers);
    defer frame.deinit();
    const exit = try loaded.run(&frame.ctx);
    try testing.expectEqual(@backingInt(exit), frame.ctx.exit_code);
    return Outcome.capture(allocator, frame, exit);
}

test "simulator: MOVBE, LZCNT, and XORPS instructions" {
    var buf: [2]u64 align(16) = .{ 0x0102_0304_0506_0708, 0xAABB_CCDD_EEFF_0011 };
    var e = Emitter.init(testing.allocator);
    defer e.deinit();
    // Load 64-bit byte-swapped from [rdi+0], store byte-swapped back to [rdi+8],
    // load 32-bit byte-swapped from [rdi+8] (zero-extended), combine with lzcnt(0)=64 and lzcnt(1<<40)=23,
    // and zero xmm0 via xorps + store to [rdi+0] (16 bytes) after checking loaded value.
    try e.movbeLoad(.r8, .rdi, 0);
    try e.movbeStore(.rdi, 8, .r8);
    // [rdi+8] holds little-endian u64 0x0102_0304_0506_0708, whose first 4 bytes in memory
    // are [0x08, 0x07, 0x06, 0x05], so movbeLoad32 yields 0x0807_0605 (zero-extended to u64).
    try e.movbeLoad32(.r9, .rdi, 8);
    try e.movImm(.rax, 0);
    try e.lzcnt(.rcx, .rax); // 64
    try e.movImm(.rax, @as(u64, 1) << 40);
    try e.lzcnt(.rdx, .rax); // 23
    try e.aluRR(.add, .r9, .rcx);
    try e.aluRR(.add, .r9, .rdx);
    try e.xorpsRR(0, 0);
    try e.movdquStore(.rdi, 0, 0);
    try e.movRR(.rax, .r9);
    try e.ret();

    const got = try simulate(&e, @intFromPtr(&buf));
    try testing.expectEqual(@as(u64, 0x0807_0605 + 64 + 23), got);
    try testing.expectEqual(@as(u64, 0), buf[0]);
    try testing.expectEqual(@as(u64, 0), buf[1]);
}

test "x86_64 Wave 7: MOVBE, LZCNT (.reg64 & 256-bit), MSTORE8 fast grow, and register pushEnv match reference" {
    const allocator = testing.allocator;
    const osaka = Options.forFork(.osaka);

    // 1. CLZ on .reg64 (single-ref reuse & DUP1 non-reuse) and full 256-bit words under BOTH LZCNT=false and LZCNT=true.
    const u64_mask = [_]u8{ 0x67, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF };
    const clz_cases = [_]u256{
        0,
        1,
        2,
        0x00FF_0000_0000_0000,
        @as(u256, 1) << 63,
        std.math.maxInt(u64),
        @as(u256, 1) << 64,
        @as(u256, 1) << 127,
        @as(u256, 1) << 192,
        @as(u256, 1) << 255,
        std.math.maxInt(u256),
    };
    for ([_]bool{ false, true }) |narrow| {
        for ([_]bool{ false, true }) |dup_keep| {
            var code: std.ArrayList(u8) = .empty;
            defer code.deinit(allocator);
            try code.appendSlice(allocator, &.{ 0x5F, 0x35 }); // PUSH0 CALLDATALOAD
            if (narrow) {
                try code.appendSlice(allocator, &u64_mask);
                try code.append(allocator, 0x16); // AND -> .reg64
            }
            if (dup_keep) try code.append(allocator, 0x80); // DUP1
            try code.appendSlice(allocator, &.{ 0x1E, 0x00 }); // CLZ STOP

            for (clz_cases) |v| {
                var cd: [32]u8 = undefined;
                std.mem.writeInt(u256, &cd, v, .big);
                var ref = try support.runReference(allocator, code.items, 100_000, &cd, osaka);
                defer ref.deinit(allocator);
                for ([_]bool{ false, true }) |feat| {
                    var got = try runX86Features(allocator, code.items, 100_000, &cd, osaka, feat, feat);
                    defer got.deinit(allocator);
                    try expectEqualOutcome(ref, got);
                }
            }
        }
    }

    // 2. MOVBE across MLOAD, CALLDATALOAD, projected SHR(224)/SHR(192), masked AND(u64),
    //    fused MLOAD+ADD/XOR into .reg256, and MSTORE (.reg64, .reg256, .mem, .constant).
    {
        var code: std.ArrayList(u8) = .empty;
        defer code.deinit(allocator);
        // Store calldata[0..32] (.reg256) to mem[0], calldata[32..64] & u64_max (.reg64) to mem[32],
        // projected 32-bit SHR 224 & 64-bit SHR 192, masked MLOAD(0) & 0xFFFF_FFFF_FFFF,
        // fused MLOAD(0) + CALLDATALOAD(0) into .reg256, and RETURN 128 bytes.
        try code.appendSlice(allocator, &.{
            0x5F, 0x35, 0x5F, 0x52, // MSTORE(0, CALLDATALOAD(0)) [.reg256]
            0x60, 32,   0x35,
        });
        try code.appendSlice(allocator, &u64_mask);
        try code.appendSlice(allocator, &.{
            0x16, 0x60, 32, 0x52, // MSTORE(32, CALLDATALOAD(32) & u64_max) [.reg64]
            0x5F, 0x35, 0x60, 224, 0x1C, // CALLDATALOAD(0) >> 224 (narrow32 movbeLoad32)
            0x60, 64,   0x52,
            0x5F, 0x51, // MLOAD(0) (.reg256)
            0x60, 32, 0x51, 0x01, // MLOAD(32) + prev (fused accum)
            0x60, 32, 0x51, 0x18, // MLOAD(32) ^ prev (fused accum)
            0x60, 96, 0x52,
            0x60, 128, 0x5F, 0xF3, // RETURN(0, 128)
        });
        var cd: [64]u8 = undefined;
        for (&cd, 0..) |*b, i| b.* = @truncate(i *% 37 +% 0xA5);
        var ref = try support.runReference(allocator, code.items, 100_000, &cd, osaka);
        defer ref.deinit(allocator);
        for ([_]bool{ false, true }) |feat| {
            var got = try runX86Features(allocator, code.items, 100_000, &cd, osaka, feat, feat);
            defer got.deinit(allocator);
            try expectEqualOutcome(ref, got);
        }
    }

    // 3. MSTORE8 inline routine_mem_grow (SSE2 zeroing + last_byte rounding) across
    //    exact word boundaries (0, 31, 32, 33, 63, 64, 512, 4096) and dynamic u64 wrap guard!
    const mstore8_offsets = [_]u256{ 0, 1, 31, 32, 33, 63, 64, 127, 512, 4095, 4096 };
    for (mstore8_offsets) |off| {
        // Dynamic offset MSTORE8 + MSIZE + RETURN entire grown memory (verifies SSE2 zero-fill!)
        const dyn_code = [_]u8{
            0x60, 0xAB, // PUSH1 0xAB (val)
            0x5F, 0x35, // CALLDATALOAD(0) (off)
            0x53, // MSTORE8
            0x59, // MSIZE
            0x5F, // PUSH0
            0xF3, // RETURN(0, MSIZE)
        };
        var cd: [32]u8 = undefined;
        std.mem.writeInt(u256, &cd, off, .big);
        var ref = try support.runReference(allocator, &dyn_code, 200_000, &cd, osaka);
        defer ref.deinit(allocator);
        var got = try runX86Features(allocator, &dyn_code, 200_000, &cd, osaka, true, true);
        defer got.deinit(allocator);
        try expectEqualOutcome(ref, got);
        // Tight OOG check: force MSTORE8 fast grow to fail gas check and halt with 0 gas.
        var ref_oog = try support.runReference(allocator, &dyn_code, 10, &cd, osaka);
        defer ref_oog.deinit(allocator);
        var got_oog = try runX86Features(allocator, &dyn_code, 10, &cd, osaka, true, true);
        defer got_oog.deinit(allocator);
        try testing.expectEqual(ref_oog.code.isExceptional(), got_oog.code.isExceptional());
        try testing.expectEqual(@as(i64, 0), got_oog.gas);
    }
    // Dynamic wraparound guard: MSTORE at offset = maxInt(u64) - 5 MUST NOT wrap `off + 31` into fast grow!
    {
        const wrap_code = [_]u8{ 0x60, 0x42, 0x5F, 0x35, 0x52, 0x00 };
        var cd: [32]u8 = undefined;
        std.mem.writeInt(u256, &cd, std.math.maxInt(u64) - 5, .big);
        var ref = try support.runReference(allocator, &wrap_code, 100_000, &cd, osaka);
        defer ref.deinit(allocator);
        var got = try runX86Features(allocator, &wrap_code, 100_000, &cd, osaka, true, true);
        defer got.deinit(allocator);
        try testing.expect(got.code.isExceptional());
        try testing.expectEqual(@as(i64, 0), got.gas);
    }

    // 4. Register-backed pushEnv (ADDRESS, CALLER, CALLVALUE) with stateful=true
    {
        var stateful_opts = osaka;
        stateful_opts.stateful = true;
        // Push CALLVALUE, ADDRESS, CALLER (all into registers when free_mask permits),
        // write them to memory via MOVBE MSTORE and also test CALLVALUE; DUP1; ISZERO.
        const env_code = [_]u8{
            0x34, // CALLVALUE
            0x80, 0x15, // DUP1, ISZERO
            0x60, 96, 0x52, // MSTORE(96, iszero(callvalue))
            0x5F, 0x52, // MSTORE(0, callvalue)
            0x30, 0x60, 32, 0x52, // MSTORE(32, ADDRESS)
            0x33, 0x60, 64, 0x52, // MSTORE(64, CALLER)
            0x60, 128, 0x5F, 0xF3, // RETURN(0, 128)
        };
        const kinds = jit.analysis.kindTable(stateful_opts);
        var assembly = (try jit.assembleX86_64WithFeatures(allocator, &env_code, stateful_opts, &kinds, true, true)) orelse return error.NotCompiled;
        defer assembly.deinit(allocator);
        const frame = try allocator.create(Frame);
        defer allocator.destroy(frame);
        frame.init(100_000, &.{}, &support.default_helpers);
        defer frame.deinit();
        frame.ctx.address = .{ 0x1111_2222_3333_4444, 0x5555_6666_7777_8888, 0x0000_0000_99AA_BBCC, 0 };
        frame.ctx.caller = .{ 0xDEAD_BEEF_CAFE_BABE, 0x0123_4567_89AB_CDEF, 0x0000_0000_1234_5678, 0 };
        frame.ctx.callvalue = .{ 0x100, 0x200, 0x300, 0x400 };
        const Engine = struct {
            code_bytes: []const u8,
            pub fn enter(self: *const @This(), ctx: *JitContext) sim.Error!u32 {
                return @truncate(try sim.call(self.code_bytes, @intFromPtr(ctx), 1 << 24, null));
            }
        };
        const exit = try assembly.guard().run(&frame.ctx, Engine{ .code_bytes = assembly.code });
        try testing.expectEqual(ExitCode.return_ok, exit);
        const out = frame.output();
        try testing.expectEqual(@as(usize, 128), out.len);
        const want_val: u256 = 0x100 | (@as(u256, 0x200) << 64) | (@as(u256, 0x300) << 128) | (@as(u256, 0x400) << 192);
        const want_addr: u256 = 0x1111_2222_3333_4444 | (@as(u256, 0x5555_6666_7777_8888) << 64) | (@as(u256, 0x99AA_BBCC) << 128);
        const want_caller: u256 = 0xDEAD_BEEF_CAFE_BABE | (@as(u256, 0x0123_4567_89AB_CDEF) << 64) | (@as(u256, 0x1234_5678) << 128);
        try testing.expectEqual(want_val, std.mem.readInt(u256, out[0..32], .big));
        try testing.expectEqual(want_addr, std.mem.readInt(u256, out[32..64], .big));
        try testing.expectEqual(want_caller, std.mem.readInt(u256, out[64..96], .big));
        try testing.expectEqual(@as(u256, 0), std.mem.readInt(u256, out[96..128], .big));
    }
}

test "x86-64: cross-block hoisted constant propagation (Blake2b shifts/masks, dynamic jump, diamond merge)" {
    const allocator = testing.allocator;
    const osaka = Options.forFork(.osaka);

    // 1. Blake2b-style loop: entry block computes mask64 = (1 << 64) - 1 and pushes
    //    shift counts 32 and 16 below loop-carried (v0, v1, count). Inside the loop
    //    header JUMPDEST, DUP fetches those hoisted constants for SHR/SHL/AND.
    {
        var code: std.ArrayList(u8) = .empty;
        defer code.deinit(allocator);
        // Entry stack bottom-to-top: mask64, 32, 16, v1, v0, count
        try code.appendSlice(allocator, &.{
            0x60, 0x01, 0x60, 0x40, 0x1B, // 1 << 64
            0x60, 0x01, 0x90, 0x03, // (1 << 64) - 1 = 0xFFFF_FFFF_FFFF_FFFF (mask64)
            0x60, 0x20, // shift 32
            0x60, 0x10, // shift 16
            0x60, 0x20, 0x35, // v1 = CALLDATALOAD(32)
            0x5F, 0x35, // v0 = CALLDATALOAD(0)
            0x60, 0x06, // count = 6
        });
        const loop_pc: u8 = @intCast(code.items.len);
        // Loop body (stack top->bottom: [count, v0, v1, 16, 32, mask64]):
        //   v0 = (((v0 >> 32) | (v0 << 32)) ^ v1) & mask64
        //   v1 = (((v1 >> 16) ^ v0) + 1) & mask64
        //   count -= 1; if (count != 0) goto loop_pc
        try code.appendSlice(allocator, &.{
            0x5B, // JUMPDEST (loop_pc)
            // Compute rot32(v0): [count, v0, v1, 16, 32, mask64]
            0x81, // DUP2 -> [v0, count, v0, v1, 16, 32, mask64]
            0x85, // DUP6 -> [32, v0, count, v0, v1, 16, 32, mask64]
            0x1C, // SHR  -> [v0>>32, count, v0, v1, 16, 32, mask64]
            0x82, // DUP3 -> [v0, v0>>32, count, v0, v1, 16, 32, mask64]
            0x86, // DUP7 -> [32, v0, v0>>32, count, v0, v1, 16, 32, mask64]
            0x1B, // SHL  -> [v0<<32, v0>>32, count, v0, v1, 16, 32, mask64]
            0x17, // OR   -> [rot, count, v0, v1, 16, 32, mask64]
            0x83, // DUP4 -> [v1, rot, count, v0, v1, 16, 32, mask64]
            0x18, // XOR  -> [rot^v1, count, v0, v1, 16, 32, mask64]
            0x86, // DUP7 -> [mask64, rot^v1, count, v0, v1, 16, 32, mask64]
            0x16, // AND  -> [new_v0, count, v0, v1, 16, 32, mask64]
            0x91, // SWAP2 -> [v0, count, new_v0, v1, 16, 32, mask64]
            0x50, // POP   -> [count, new_v0, v1, 16, 32, mask64]
            // Compute new_v1 = (((v1 >> 16) ^ new_v0) + 1) & mask64
            0x82, // DUP3 -> [v1, count, new_v0, v1, 16, 32, mask64]
            0x84, // DUP5 -> [16, v1, count, new_v0, v1, 16, 32, mask64]
            0x1C, // SHR  -> [v1>>16, count, new_v0, v1, 16, 32, mask64]
            0x82, // DUP3 -> [new_v0, v1>>16, count, new_v0, v1, 16, 32, mask64]
            0x18, // XOR  -> [t, count, new_v0, v1, 16, 32, mask64]
            0x60, 0x01, 0x01, // ADD 1
            0x86, // DUP7 -> [mask64, t+1, count, new_v0, v1, 16, 32, mask64]
            0x16, // AND  -> [new_v1, count, new_v0, v1, 16, 32, mask64]
            0x92, // SWAP3 -> [v1, count, new_v0, new_v1, 16, 32, mask64]
            0x50, // POP   -> [count, new_v0, new_v1, 16, 32, mask64]
            // count = count - 1; if (count != 0) goto loop_pc
            0x60, 0x01, 0x90, 0x03, // SUB(count, 1)
            0x80, // DUP1
            0x60, loop_pc, 0x57, // JUMPI(loop_pc, count)
            // Epilogue: pop count, store v0 at mem[0], v1 at mem[32], return 64 bytes
            0x50, // POP count
            0x5F, 0x52, // MSTORE(0, v0)
            0x60, 0x20, 0x52, // MSTORE(32, v1)
            0x60, 0x40, 0x5F, 0xF3, // RETURN(0, 64)
        });

        var cd: [64]u8 = undefined;
        std.mem.writeInt(u256, cd[0..32], 0x0123_4567_89AB_CDEF_FEDC_BA98_7654_3210, .big);
        std.mem.writeInt(u256, cd[32..64], 0xDEAD_BEEF_CAFE_BABE_1122_3344_5566_7788, .big);
        var out = try expectSame(allocator, code.items, 100_000, &cd, osaka);
        defer out.deinit(allocator);
        try testing.expectEqual(ExitCode.return_ok, out.code);
        try testing.expectEqual(@as(usize, 64), out.output.len);

        // Verify hoisted SHL/SHR inside the loop are lowered inline (zero shift helper calls!).
        const Counter = struct {
            var shift_calls: usize = 0;
            fn shlTrap(a: *const u256, b: *const u256, out_word: *u256) callconv(.c) void {
                shift_calls += 1;
                jit.helpers.shl(a, b, out_word);
            }
            fn shrTrap(a: *const u256, b: *const u256, out_word: *u256) callconv(.c) void {
                shift_calls += 1;
                jit.helpers.shr(a, b, out_word);
            }
        };
        Counter.shift_calls = 0;
        var counting_helpers = support.default_helpers;
        counting_helpers.shl = &Counter.shlTrap;
        counting_helpers.shr = &Counter.shrTrap;

        var loaded = (try Loaded.init(allocator, code.items, osaka)) orelse return error.NotCompiled;
        defer loaded.deinit();
        const frame = try allocator.create(Frame);
        defer allocator.destroy(frame);
        frame.init(100_000, &cd, &counting_helpers);
        defer frame.deinit();
        const exit = try loaded.run(&frame.ctx);
        try testing.expectEqual(ExitCode.return_ok, exit);
        try testing.expectEqualSlices(u8, out.output, frame.output());
        try testing.expectEqual(@as(usize, 0), Counter.shift_calls);
    }

    // 2. Diamond merge with conflicting constants must NOT specialize to either constant.
    {
        var code: std.ArrayList(u8) = .empty;
        defer code.deinit(allocator);
        // Entry: if (CALLDATALOAD(0) != 0) goto right_pc else fallthrough to left
        try code.appendSlice(allocator, &.{ 0x5F, 0x35, 0x60, 0x00, 0x57 });
        const right_patch_idx = code.items.len - 2;
        // Left branch: push 0xAA, jump to merge_pc
        try code.appendSlice(allocator, &.{ 0x60, 0xAA, 0x60, 0x00, 0x56 });
        const merge_patch_idx = code.items.len - 2;
        // Right branch: JUMPDEST, push 0xBB, fallthrough to merge_pc
        code.items[right_patch_idx] = @intCast(code.items.len);
        try code.appendSlice(allocator, &.{ 0x5B, 0x60, 0xBB });
        // Merge: JUMPDEST, ADD(val, 1), MSTORE(0), RETURN(0, 32)
        code.items[merge_patch_idx] = @intCast(code.items.len);
        try code.appendSlice(allocator, &.{ 0x5B, 0x60, 0x01, 0x01, 0x5F, 0x52, 0x60, 0x20, 0x5F, 0xF3 });

        for ([_]u256{ 0, 1 }) |sel| {
            var cd: [32]u8 = undefined;
            std.mem.writeInt(u256, &cd, sel, .big);
            var out = try expectSame(allocator, code.items, 100_000, &cd, osaka);
            defer out.deinit(allocator);
            try testing.expectEqual(ExitCode.return_ok, out.code);
            const want: u256 = if (sel == 0) 0xAB else 0xBC;
            try testing.expectEqual(want, std.mem.readInt(u256, out.output[0..32], .big));
        }
    }

    // 3. Dynamic JUMP destination must clear entry constants even if static path pushed one.
    {
        var code: std.ArrayList(u8) = .empty;
        defer code.deinit(allocator);
        // Push calldata[0] (value), push calldata[32] (target pc), JUMP
        try code.appendSlice(allocator, &.{ 0x5F, 0x35, 0x60, 0x20, 0x35, 0x56 });
        const target_pc: u8 = @intCast(code.items.len);
        // JUMPDEST, XOR with 0x55, MSTORE(0), RETURN(0, 32)
        try code.appendSlice(allocator, &.{ 0x5B, 0x60, 0x55, 0x18, 0x5F, 0x52, 0x60, 0x20, 0x5F, 0xF3 });

        for ([_]u256{ 0x11, 0x99 }) |val| {
            var cd: [64]u8 = undefined;
            std.mem.writeInt(u256, cd[0..32], val, .big);
            std.mem.writeInt(u256, cd[32..64], target_pc, .big);
            var out = try expectSame(allocator, code.items, 100_000, &cd, osaka);
            defer out.deinit(allocator);
            try testing.expectEqual(ExitCode.return_ok, out.code);
            try testing.expectEqual(val ^ 0x55, std.mem.readInt(u256, out.output[0..32], .big));
        }
    }

    // 4. MUL by (2^64 + 1) across extreme carry cases (0, maxU256, maxU64, mixed limbs)
    //    and hoisted constants surviving a ctxCall (EXP) inside a loop!
    {
        const cases = [_]u256{
            0,
            1,
            std.math.maxInt(u64),
            (@as(u256, 1) << 64) - 1,
            (@as(u256, 1) << 128) - 1,
            std.math.maxInt(u256),
            0xFFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_0000_0000_0000_0000_FFFF_FFFF_FFFF_FFFF,
            0x0123_4567_89AB_CDEF_FEDC_BA98_7654_3210_DEAD_BEEF_CAFE_BABE_1122_3344_5566_7788,
        };
        var code: std.ArrayList(u8) = .empty;
        defer code.deinit(allocator);
        // Entry pushes hoisted constants: (2^64 + 1) and shift 24, then dynamic input + EXP (ctxCall!)
        // to force flush/sync/afterCall, then multiplies by hoisted (2^64 + 1) and shifts by hoisted 24.
        try code.appendSlice(allocator, &.{
            0x68, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, // PUSH9 (2^64 + 1)
            0x60, 0x18, // PUSH1 24
            0x5F, 0x35, // x = CALLDATALOAD(0)
            0x80, 0x60, 0x01, 0x16, 0x60, 0x02, 0x0A, // EXP(2, x & 1) -> forces dynamic ctxCall flush/afterCall!
            0x01, // x + (1 << (x & 1))
            0x82, 0x02, // DUP3 (2^64 + 1), MUL
            0x81, 0x1C, // DUP2 (24), SHR
            0x5F, 0x52,
            0x60, 0x20,
            0x5F, 0xF3,
        });
        for (cases) |v| {
            var cd: [32]u8 = undefined;
            std.mem.writeInt(u256, &cd, v, .big);
            var out = try expectSame(allocator, code.items, 100_000, &cd, osaka);
            defer out.deinit(allocator);
            try testing.expectEqual(ExitCode.return_ok, out.code);
            const exp_val: u256 = if ((v & 1) == 1) 2 else 1;
            const want = ((v +% exp_val) *% ((@as(u256, 1) << 64) + 1)) >> 24;
            try testing.expectEqual(want, std.mem.readInt(u256, out.output[0..32], .big));
        }
    }
}

test "x86-64: register-resident constant DIV/MOD across DUP, carry-loop, and register-pressure shapes" {
    const allocator = testing.allocator;
    const Helper = struct {
        fn push32(code: *std.ArrayList(u8), a: std.mem.Allocator, value: u256) !void {
            var buf: [33]u8 = undefined;
            buf[0] = 0x7F;
            std.mem.writeInt(u256, buf[1..33], value, .big);
            try code.appendSlice(a, &buf);
        }
        fn push64(code: *std.ArrayList(u8), a: std.mem.Allocator, value: u64) !void {
            var buf: [9]u8 = undefined;
            buf[0] = 0x67;
            std.mem.writeInt(u64, buf[1..9], value, .big);
            try code.appendSlice(a, &buf);
        }
        fn loadCd(code: *std.ArrayList(u8), a: std.mem.Allocator, index: u8) !void {
            try code.appendSlice(a, &.{ 0x60, index * 32, 0x35 });
        }
        fn buildShape(code: *std.ArrayList(u8), a: std.mem.Allocator, shape: usize, c: u64, op: u8) !void {
            switch (shape) {
                0 => {
                    try push64(code, a, c);
                    try loadCd(code, a, 0);
                    try code.append(a, op);
                },
                1 => {
                    try loadCd(code, a, 0);
                    try code.append(a, 0x80);
                    try push64(code, a, c);
                    try code.appendSlice(a, &.{ 0x90, op, 0x18 });
                },
                2 => {
                    try loadCd(code, a, 0);
                    try loadCd(code, a, 1);
                    try code.append(a, 0x01);
                    try push64(code, a, c);
                    try code.appendSlice(a, &.{ 0x90, op });
                },
                3 => {
                    try loadCd(code, a, 1);
                    try loadCd(code, a, 2);
                    try code.append(a, 0x01);
                    try loadCd(code, a, 0);
                    try loadCd(code, a, 1);
                    try code.appendSlice(a, &.{ 0x18, 0x80 });
                    try push64(code, a, c);
                    try code.appendSlice(a, &.{ 0x90, op, 0x01, 0x01 });
                },
                4 => {
                    try loadCd(code, a, 0);
                    try code.append(a, 0x80);
                    try push64(code, a, 0x9e3779b97f4a7c15);
                    try code.append(a, 0x02);
                    try push32(code, a, 0x010000000000000001);
                    try code.appendSlice(a, &.{ 0x01, 0x80 });
                    try push64(code, a, c);
                    try code.appendSlice(a, &.{ 0x90, op, 0x18, 0x18 });
                },
                5, 6, 7 => {
                    try loadCd(code, a, 0);
                    try code.appendSlice(a, &.{ 0x60, @intCast(64 * (shape - 4)), 0x1C });
                    if (shape == 6) try code.append(a, 0x80);
                    try push64(code, a, c);
                    try code.appendSlice(a, &.{ 0x90, op });
                    if (shape == 6) try code.append(a, 0x01);
                },
                8 => {
                    try loadCd(code, a, 0);
                    try push32(code, a, (@as(u256, 1) << 128) - 1);
                    try code.appendSlice(a, &.{ 0x16, 0x80 });
                    try push64(code, a, c);
                    try code.appendSlice(a, &.{ 0x90, op, 0x03 });
                },
                9 => {
                    for (0..3) |i| {
                        try loadCd(code, a, @intCast(i));
                        try loadCd(code, a, @intCast((i + 1) % 3));
                        try code.append(a, 0x01);
                    }
                    try code.append(a, 0x82);
                    try push64(code, a, c);
                    try code.appendSlice(a, &.{ 0x90, op });
                    try push64(code, a, c | 1);
                    try code.appendSlice(a, &.{ 0x90, op, 0x01, 0x18, 0x18 });
                },
                10 => {
                    try loadCd(code, a, 0);
                    try loadCd(code, a, 1);
                    try code.appendSlice(a, &.{ 0x18, 0x80, 0x80 });
                    try push64(code, a, c);
                    try code.appendSlice(a, &.{ 0x90, op, 0x01, 0x18 });
                },
                11 => {
                    try loadCd(code, a, 0);
                    try loadCd(code, a, 1);
                    try code.appendSlice(a, &.{ 0x01, 0x80 });
                    try push64(code, a, c);
                    try code.appendSlice(a, &.{ 0x02, 0x80, 0x80 });
                    try push64(code, a, c ^ 0x55);
                    try code.appendSlice(a, &.{ 0x02, 0x01, 0x18, 0x18 });
                },
                12 => {
                    try loadCd(code, a, 0);
                    try code.appendSlice(a, &.{ 0x60, 0x05, 0x5B });
                    const head: u8 = @intCast(code.items.len - 1);
                    try code.append(a, 0x81);
                    try push64(code, a, 0x9e3779b97f4a7c15);
                    try code.append(a, 0x02);
                    try loadCd(code, a, 1);
                    try code.appendSlice(a, &.{ 0x01, 0x80 });
                    try push64(code, a, c);
                    try code.appendSlice(a, &.{ 0x90, op, 0x18, 0x91, 0x50, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, head, 0x57 });
                },
                14, 15 => {
                    for (0..3) |i| try loadCd(code, a, @intCast(i));
                    const dest: u8 = @intCast(code.items.len + 3);
                    try code.appendSlice(a, &.{ 0x60, dest, 0x56, 0x5B });
                    try loadCd(code, a, 0);
                    try loadCd(code, a, 1);
                    try code.append(a, 0x01);
                    try loadCd(code, a, 1);
                    try loadCd(code, a, 2);
                    try code.appendSlice(a, &.{ 0x18, 0x91 });
                    if (shape == 15) try code.append(a, 0x80);
                    try push64(code, a, c);
                    try code.appendSlice(a, &.{ 0x90, op });
                    if (shape == 15) try code.append(a, 0x18);
                    try code.appendSlice(a, &.{ 0x01, 0x01, 0x01, 0x01 });
                },
                else => {
                    try loadCd(code, a, 0);
                    try loadCd(code, a, 1);
                    try code.append(a, 0x81);
                    try push64(code, a, c);
                    try code.appendSlice(a, &.{ 0x90, op, 0x01, 0x01 });
                },
            }
            try code.append(a, 0x00);
        }
        fn randWord(r: std.Random) u256 {
            const bits = r.uintLessThan(u16, 257);
            const v = r.int(u256);
            if (bits == 0) return 0;
            if (bits == 256) return v;
            const top = @as(u256, 1) << @intCast(bits - 1);
            return (v & (top - 1)) | top;
        }
    };

    var prng = std.Random.DefaultPrng.init(0xD1C0FFEE);
    const r = prng.random();
    const fixed_divisors = [_]u64{
        3,
        5,
        0x61,
        10,
        1000,
        0xFFFF_FFFF,
        0x1_0000_0001,
        (@as(u64, 1) << 63) | 1,
        std.math.maxInt(u64) - 1,
        std.math.maxInt(u64),
        1_000_000_000_000_000_000,
    };
    const configs = [_]Options{ .{}, .{ .instruction_budget = false, .stateful = true, .inline_return = true } };
    for (fixed_divisors) |c| {
        var calldata: [96]u8 = undefined;
        for (0..3) |i| std.mem.writeInt(u256, calldata[i * 32 ..][0..32], Helper.randWord(r), .big);
        for (0..16) |shape| {
            for ([_]u8{ 0x04, 0x06 }) |op| {
                var code: std.ArrayList(u8) = .empty;
                defer code.deinit(allocator);
                try Helper.buildShape(&code, allocator, shape, c, op);
                for (configs) |cfg| {
                    var got = try runX86(allocator, code.items, 10_000_000, &calldata, cfg);
                    defer got.deinit(allocator);
                    var ref = try support.runReference(allocator, code.items, 10_000_000, &calldata, cfg);
                    defer ref.deinit(allocator);
                    try expectEqualOutcome(ref, got);
                }
            }
        }
    }
}
