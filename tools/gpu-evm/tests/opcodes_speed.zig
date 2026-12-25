//! Speed of the interpreter: GPU lane cycles per opcode, measured with loops that every lane runs in
//! lockstep.
//!
//!   GE_LOCK=exclusive tools/gpu-evm/dev.sh run tests/opcodes_speed.zig shaders/exec_interp.metal -- [NAME ...]
//!
//! GE_METALLIB names another metallib, GE_LANES the number of lanes (default 5120).
//! One row: the cycles that one copy of the body costs, and that divided by its opcodes.
const std = @import("std");
const gpu = @import("gpu");
const hosts = @import("opcodes_host.zig");
const c = @import("opcodes_check.zig");
const assemble = @import("opcodes_asm.zig").assemble;
const types = gpu.types;

/// GPU cores times lanes per core times the clock of an M4 Pro.
const lane_cycles_per_ns: f64 = 20.0 * 32.0 * 1.578;

const Row = struct {
    name: []const u8,
    /// Runs once.
    before: []const u8 = "",
    body: []const u8,
    /// Opcodes in the body.
    ops: u32,
    copies: u32 = 16,
};
const word = "PUSH32 0x1111111122222222333333334444444455555555666666667777777788888888 ";
const small = "PUSH3 0x123456 ";

const rows = [_]Row{
    .{ .name = "loop", .body = "", .ops = 0 },
    .{ .name = "push1-pop", .body = "PUSH1 1 POP", .ops = 2 },
    .{ .name = "push4-pop", .body = "PUSH4 1 POP", .ops = 2 },
    .{ .name = "push20-pop", .body = "PUSH20 1 POP", .ops = 2 },
    .{ .name = "push32-pop", .body = "PUSH32 1 POP", .ops = 2 },
    .{ .name = "dup1-pop", .body = "DUP1 POP", .ops = 2 },
    .{ .name = "dup-swap", .before = "3", .body = "DUP1 DUP2 SWAP2 DUP3 SWAP1 POP POP POP", .ops = 8 },
    .{ .name = "add", .before = word, .body = "DUP1 ADD", .ops = 2 },
    .{ .name = "and", .before = word, .body = "DUP1 AND", .ops = 2 },
    .{ .name = "lt", .before = word, .body = "DUP1 LT", .ops = 2 },
    .{ .name = "iszero", .before = word, .body = "ISZERO", .ops = 1 },
    .{ .name = "shl", .before = word, .body = "3 SHL", .ops = 2 },
    .{ .name = "mul", .before = word, .body = "DUP1 MUL", .ops = 2 },
    .{ .name = "div", .before = word, .body = small ++ "DUP2 DIV POP", .ops = 4 },
    .{ .name = "div-large", .before = word, .body = "PUSH16 0x12345678123456781234567812345678 DUP2 DIV POP", .ops = 4 },
    .{ .name = "mulmod", .before = word, .body = "DUP1 PUSH0 NOT SWAP1 DUP3 MULMOD POP", .ops = 7 },
    .{ .name = "exp", .before = "3", .body = "PUSH1 77 DUP2 EXP POP", .ops = 4 },
    .{ .name = "jump", .body = "@a JUMP :a", .ops = 3, .copies = 1 },
    .{ .name = "jumpi", .body = "1 @a JUMPI :a", .ops = 4, .copies = 1 },
    .{ .name = "mload", .before = "1 32 MSTORE", .body = "32 MLOAD POP", .ops = 3 },
    .{ .name = "mstore", .before = "1 32 MSTORE", .body = "1 32 MSTORE", .ops = 3 },
    .{ .name = "mload-odd", .before = "1 64 MSTORE", .body = "33 MLOAD POP", .ops = 3 },
    .{ .name = "mstore-odd", .before = "1 64 MSTORE", .body = "1 36 MSTORE", .ops = 3 },
    .{ .name = "mstore8", .before = "1 64 MSTORE", .body = "1 36 MSTORE8", .ops = 3 },
    .{ .name = "mcopy", .before = "1 256 MSTORE", .body = "32 128 4 MCOPY", .ops = 4 },
    .{ .name = "calldataload", .body = "4 CALLDATALOAD POP", .ops = 3 },
    .{ .name = "caller", .body = "CALLER POP", .ops = 2 },
    .{ .name = "callvalue", .body = "CALLVALUE POP", .ops = 2 },
    .{ .name = "timestamp", .body = "TIMESTAMP POP", .ops = 2 },
    .{ .name = "gas", .body = "GAS POP", .ops = 2 },
    .{ .name = "keccak-32", .before = "1 32 MSTORE", .body = "32 0 KECCAK256 POP", .ops = 4 },
    .{ .name = "keccak-64", .before = "1 32 MSTORE", .body = "64 0 KECCAK256 POP", .ops = 4 },
    .{ .name = "keccak-200", .before = "1 200 MSTORE", .body = "200 0 KECCAK256 POP", .ops = 4 },
    .{ .name = "sload", .before = "7 1 SSTORE", .body = "1 SLOAD POP", .ops = 3 },
    .{ .name = "sload-10", .before = "0 0 SSTORE 1 1 SSTORE 2 2 SSTORE 3 3 SSTORE 4 4 SSTORE 5 5 SSTORE", .body = "1 SLOAD POP", .ops = 3 },
    .{ .name = "sstore-same", .before = "7 1 SSTORE", .body = "7 1 SSTORE", .ops = 3 },
    .{ .name = "tstore-tload", .body = "7 1 TSTORE 1 TLOAD POP", .ops = 6 },
    .{ .name = "log1", .before = "1 32 MSTORE", .body = "9 32 0 LOG1", .ops = 4, .copies = 2 },
    .{ .name = "balance", .body = "ADDRESS BALANCE POP", .ops = 3 },
    .{ .name = "extcodesize", .body = "0xaa EXTCODESIZE POP", .ops = 3 },
    .{ .name = "call-stop", .body = "0 0 0 0 0 0xaa GAS CALL POP", .ops = 10, .copies = 4 },
    .{ .name = "staticcall-ret", .body = "32 0 0 0 0xbb GAS STATICCALL POP", .ops = 14, .copies = 4 },
    .{ .name = "call-identity", .body = "32 0 32 0 0 4 GAS CALL POP", .ops = 9, .copies = 4 },
};

const Setup = struct {
    host: *hosts.Host,
    arena: std.mem.Allocator,
    lanes: u32,

    /// Nanoseconds of one dispatch in which every lane runs `code` twice, once per transaction.
    fn time(self: Setup, code: []const u8, budget: u32) !u64 {
        const count = self.lanes * 2;
        const accounts = try self.arena.alloc(types.Account, count + 3);
        const txs = try self.arena.alloc(types.Transaction, count);
        const groups = try self.arena.alloc(u32, count);
        @memset(groups, 1);
        const at = c.address(c.target_base);
        for (txs, accounts[0..count], 0..) |*tx, *account, i| {
            const from = c.address(c.sender_base + i);
            account.* = .{ .address = from, .balance = 1 << 100 };
            tx.* = .{ .from = from, .to = at, .gas_limit = 1 << 24, .max_fee = c.price };
        }
        accounts[count] = .{ .address = at, .nonce = 1, .code = code };
        accounts[count + 1] = .{ .address = c.address(0xaa), .nonce = 1, .code = &.{0} };
        accounts[count + 2] = .{ .address = c.address(0xbb), .nonce = 1, .code = try assemble(self.arena, "7 RET") };
        try self.host.state.load(accounts);
        const caps: hosts.Caps = .{
            .lanes = self.lanes,
            .stack = 256,
            .memory = 8192,
            .accounts = 16,
            .slots = 32,
            .journal = 512,
            .frames = 8,
            .logs = 1 << 13,
            .code = 1024,
            .budget = budget,
            .flags = 0,
        };
        var best: u64 = std.math.maxInt(u64);
        for (0..3) |_| {
            try self.host.run(.{ .txs = txs, .groups = groups, .block = c.block }, caps);
            best = @min(best, self.host.gpu_ns);
        }
        for (0..count) |i| {
            const r = self.host.raw(i);
            if (r.status != 1) {
                std.debug.print("status {d} detail {x} steps {d}\n", .{ r.status, r.detail, r.steps });
                return error.ProgramFailed;
            }
        }
        return best;
    }

    /// Lane cycles of the whole program per transaction.
    fn cycles(self: Setup, code: []const u8) !f64 {
        const ns: f64 = @floatFromInt(try self.time(code, 1 << 24));
        return ns * lane_cycles_per_ns / @as(f64, @floatFromInt(self.lanes * 2));
    }

    fn program(self: Setup, row: Row, rounds: u32) ![]u8 {
        var text: std.ArrayList(u8) = .empty;
        const a = self.arena;
        try text.appendSlice(a, row.before);
        try text.appendSlice(a, try std.fmt.allocPrint(a, " PUSH2 {d} :loop ", .{rounds}));
        // The counter stays below the operands of the body.
        if (row.before.len != 0 and std.mem.indexOf(u8, row.before, "STORE") == null) {
            return self.program(.{ .name = "", .body = try std.fmt.allocPrint(a, "{s} {s} POP", .{ row.before, try self.repeat(row) }), .ops = 0, .copies = 1 }, rounds);
        }
        try text.appendSlice(a, try self.repeat(row));
        try text.appendSlice(a, " 1 SWAP1 SUB DUP1 @loop JUMPI");
        return assemble(a, text.items);
    }
    fn repeat(self: Setup, row: Row) ![]u8 {
        var text: std.ArrayList(u8) = .empty;
        for (0..row.copies) |_| {
            try text.appendSlice(self.arena, row.body);
            try text.append(self.arena, ' ');
        }
        return text.items;
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const names = (try init.minimal.args.toSlice(arena))[1..];
    const lanes: u32 = if (std.c.getenv("GE_LANES")) |text| try std.fmt.parseInt(u32, std.mem.span(text), 10) else 5120;
    const setup: Setup = .{ .host = try c.hostOf(.osaka), .arena = arena, .lanes = lanes };
    var buffer: [4096]u8 = undefined;
    var file = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &file.interface;
    const stop = try setup.cycles(&.{0});
    try out.print("{s:<16} {d:>9.0} cycles per transaction\n", .{ "envelope", stop });
    const base = try setup.cycles(try setup.program(rows[0], 200)) - stop;
    try out.print("{s:<16} {d:>9.1} cycles per round, {d:>7.1} per opcode\n", .{ "loop", base / 200, base / 200 / 7 });
    try out.flush();
    for (rows[1..]) |row| {
        if (names.len != 0 and !wanted(names, row.name)) continue;
        const rounds: u32 = 40;
        errdefer std.debug.print("{s} failed\n", .{row.name});
        const extra = if (row.before.len != 0 and std.mem.indexOf(u8, row.before, "STORE") == null) 2 * base / 200 / 7 else 0;
        const all = try setup.cycles(try setup.program(row, rounds)) - stop;
        const one = (all / rounds - base / 200 - extra) / @as(f64, @floatFromInt(row.copies));
        try out.print("{s:<16} {d:>9.1} cycles per round, {d:>7.1} per opcode\n", .{ row.name, one, one / @as(f64, @floatFromInt(row.ops)) });
        try out.flush();
    }
    try out.flush();
}

fn wanted(names: []const [:0]const u8, name: []const u8) bool {
    for (names) |prefix| if (std.mem.startsWith(u8, name, prefix)) return true;
    return false;
}
