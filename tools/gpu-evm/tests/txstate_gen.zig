//! Random worlds, transactions and scripts. The model runs while a script is generated, so every
//! operation is chosen with the current state in view and its expected result is stored with it.
const std = @import("std");
const gpu = @import("gpu");
const script = @import("txstate_script.zig");
const model = @import("txstate_model.zig");
const envelope = @import("txstate_envelope.zig");
const Address = model.Address;
const Op = script.Op;

/// Size of a generated batch.
pub const Shape = struct {
    groups: u32 = 256,
    txs: u32 = 4,
    ops: u32 = 48,
    /// Extra random addresses and keys, for long groups.
    addresses: u32 = 0,
    keys: u32 = 0,
    depth: u32 = 8,
    code_bytes: u32 = 100_000,
};

pub const TxCase = struct {
    tx: envelope.Tx,
    ops: []const Op = &.{},
    outs: []const script.Out = &.{},
    /// Null when the group ended before this transaction.
    receipt: ?model.Receipt = null,
};
pub const GroupCase = struct { txs: []const TxCase, end: model.Group };
pub const Batch = struct { world: *model.World, base_codes: u32, groups: []const GroupCase, env: model.Env };

pub const Gen = struct {
    arena: std.mem.Allocator,
    r: std.Random,
    shape: Shape,
    env: model.Env,
    world: *model.World,
    funded: std.ArrayList(Address) = .empty,
    contracts: std.ArrayList(Address) = .empty,
    all: std.ArrayList(Address) = .empty,
    keys: std.ArrayList(u256) = .empty,
    code_bytes: u32 = 0,

    pub fn init(arena: std.mem.Allocator, r: std.Random, shape: Shape, env: model.Env) !Gen {
        const world = try arena.create(model.World);
        world.* = try .init(arena);
        var self: Gen = .{ .arena = arena, .r = r, .shape = shape, .env = env, .world = world };
        try self.populate();
        return self;
    }

    pub fn batch(self: *Gen) !Batch {
        const base: u32 = @intCast(self.world.codes.items.len);
        const groups = try self.arena.alloc(GroupCase, self.shape.groups);
        for (groups) |*group| group.* = try self.makeGroup();
        return .{ .world = self.world, .base_codes = base, .groups = groups, .env = self.env };
    }

    // ------------------------------------------------------------ world
    fn put(self: *Gen, addr: Address, account: model.Account) !void {
        try self.world.base.accounts.put(self.arena, addr, account);
    }

    fn populate(self: *Gen) !void {
        const r = self.r;
        for ([_]u256{ 0, 1, 2, 1 << 32, 1 << 255, (1 << 32) + 1 }) |key| try self.keys.append(self.arena, key);
        for (0..self.shape.keys) |_| try self.keys.append(self.arena, r.int(u256));
        const near = r.int(Address);
        for (0..6) |i| {
            // Neighbours differ in one word only.
            const addr = if (i < 3) near ^ (@as(Address, 1) << @intCast(32 * i + 7)) else r.int(Address);
            const nonce: u64 = switch (r.uintLessThan(u32, 12)) {
                0 => std.math.maxInt(u64),
                1 => std.math.maxInt(u64) - 1,
                2 => 0xffff_ffff,
                else => r.uintLessThan(u64, 300),
            };
            try self.put(addr, .{ .nonce = nonce, .balance = self.wealth() });
            try self.funded.append(self.arena, addr);
        }
        for (0..5) |_| try self.contracts.append(self.arena, try self.contract());
        for (0..self.shape.addresses) |_| try self.contracts.append(self.arena, try self.contract());
        try self.all.appendSlice(self.arena, self.funded.items);
        try self.all.appendSlice(self.arena, self.contracts.items);
        try self.oddAccounts(near);
    }

    fn wealth(self: *Gen) u256 {
        return switch (self.r.uintLessThan(u32, 8)) {
            0 => 0,
            1 => std.math.maxInt(u256),
            2 => self.r.int(u128),
            3 => 21_000,
            else => (@as(u256, 1) << 200) + self.r.int(u64),
        };
    }

    /// Half of the contracts can have several payers: every size around the limit of 2^96.
    fn purse(self: *Gen) u256 {
        if (self.r.boolean()) return self.wealth() >> 1;
        return self.r.int(u97) >> self.r.uintLessThan(u7, 97);
    }

    fn contract(self: *Gen) !Address {
        const r = self.r;
        const addr = r.int(Address);
        const bytes = try script.codeBytes(self.arena, r.int(u32), r.intRangeAtMost(u32, 1, 100));
        const code = try self.world.addCode(bytes);
        try self.put(addr, .{ .nonce = 1, .balance = self.purse(), .code = code });
        for (self.keys.items) |key| {
            if (r.boolean()) continue;
            const value: u256 = switch (r.uintLessThan(u32, 4)) {
                0 => 0,
                1 => 1,
                2 => 7,
                else => r.int(u256),
            };
            try self.world.base.slots.put(self.arena, .{ .addr = addr, .key = key }, value);
        }
        return addr;
    }

    fn oddAccounts(self: *Gen, near: Address) !void {
        const r = self.r;
        const a = self.arena;
        const delegated = r.int(Address);
        const designator = try a.alloc(u8, 23);
        designator[0..3].* = .{ 0xef, 0x01, 0x00 };
        r.bytes(designator[3..]);
        try self.put(delegated, .{ .balance = 1 << 200, .code = try self.world.addCode(designator) });
        try self.funded.append(a, delegated);
        const stored = r.int(Address);
        try self.put(stored, .{ .storage = true });
        try self.world.base.slots.put(a, .{ .addr = stored, .key = 1 }, 5);
        const blank = r.int(Address);
        try self.put(blank, .{});
        if (r.boolean()) try self.put(self.env.coinbase, .{ .balance = self.wealth(), .nonce = 3 });
        if (r.boolean()) try self.put(2, .{ .balance = 9 });
        const fixed = [_]Address{
            delegated, stored, blank, self.env.coinbase, near,  0,     1,       2,
            0x0a,      0x0b,   0x11,  0x12,              0x100, 0x101, 1 << 32, r.int(Address),
        };
        try self.all.appendSlice(a, &fixed);
        for (0..3) |_| try self.all.append(a, r.int(Address));
    }

    // ------------------------------------------------------------ choices
    fn pick(self: *Gen, comptime T: type, items: []const T) T {
        return items[self.r.uintLessThan(usize, items.len)];
    }
    fn chance(self: *Gen, percent: u32) bool {
        return self.r.uintLessThan(u32, 100) < percent;
    }
    fn address(self: *Gen, g: *const model.Group) Address {
        return switch (self.r.uintLessThan(u32, 10)) {
            0...3 => g.run.target,
            4 => g.run.tx.from,
            5, 6 => self.pick(Address, self.contracts.items),
            else => self.pick(Address, self.all.items),
        };
    }

    // ------------------------------------------------------------ transactions
    fn makeGroup(self: *Gen) !GroupCase {
        var g: model.Group = try .init(self.arena, self.world, self.env);
        self.code_bytes = 0;
        const txs = try self.arena.alloc(TxCase, self.r.intRangeAtMost(u32, 0, self.shape.txs));
        for (txs) |*case| {
            case.* = .{ .tx = try self.makeTx(&g) };
            if (g.fault != null) continue;
            case.receipt = try g.begin(case.tx);
            if (case.receipt == null) try self.makeScript(&g, case);
        }
        return .{ .txs = txs, .end = g };
    }

    fn makeTx(self: *Gen, g: *const model.Group) !envelope.Tx {
        const r = self.r;
        const from = self.pick(Address, if (self.chance(92)) self.funded.items else self.all.items);
        const sender = g.now.account(from);
        var tx: envelope.Tx = .{ .from = from, .to = null, .nonce = sender.nonce, .gas_limit = 0 };
        tx.kind = switch (r.uintLessThan(u32, 200)) {
            0 => 3,
            1 => 4,
            2 => r.intRangeAtMost(u8, 5, 255),
            3...79 => 0,
            80...119 => 1,
            else => 2,
        };
        if (!self.chance(10)) tx.to = self.pick(Address, if (self.chance(65)) self.contracts.items else self.all.items);
        if (self.chance(4)) tx.nonce = if (r.boolean()) sender.nonce +% 1 else r.int(u64);
        const data = try self.arena.alloc(u8, if (r.boolean()) 0 else r.uintLessThan(usize, 150));
        for (data) |*b| b.* = if (r.boolean()) 0 else r.int(u8);
        tx.data = data;
        if (self.chance(if (tx.kind == 0) 2 else 40)) tx.list = try self.makeList();
        self.setFees(&tx);
        self.setGas(&tx);
        self.setValue(&tx, sender.balance);
        return tx;
    }

    fn makeList(self: *Gen) ![]envelope.Entry {
        const list = try self.arena.alloc(envelope.Entry, self.r.uintLessThan(usize, 4));
        for (list) |*entry| {
            const keys = try self.arena.alloc(u256, self.r.uintLessThan(usize, 4));
            for (keys) |*key| key.* = self.pick(u256, self.keys.items);
            entry.* = .{ .addr = self.pick(Address, self.all.items), .keys = keys };
        }
        return list;
    }

    fn setFees(self: *Gen, tx: *envelope.Tx) void {
        const base = self.env.base_fee;
        const r = self.r;
        tx.max_fee = switch (r.uintLessThan(u32, 20)) {
            0 => base -| 1,
            1 => std.math.maxInt(u128),
            2, 3, 4 => base,
            else => base +| r.uintLessThan(u32, 100),
        };
        tx.tip = switch (r.uintLessThan(u32, 12)) {
            0 => tx.max_fee +| 1,
            1 => tx.max_fee,
            2, 3 => 0,
            else => @min(tx.max_fee, r.uintLessThan(u32, 100)),
        };
        if (tx.kind < 2) tx.tip = tx.max_fee;
    }

    fn setGas(self: *Gen, tx: *envelope.Tx) void {
        const r = self.r;
        const gas = envelope.schedule(self.env.fork, tx.*);
        const need: u32 = @intCast(@max(gas.intrinsic, gas.floor));
        tx.gas_limit = switch (r.uintLessThan(u32, 40)) {
            0, 1 => need - 1,
            2...7 => need,
            8 => (1 << 24),
            9 => (1 << 24) + 1,
            10 => @truncate(self.env.block_gas),
            11 => @truncate(self.env.block_gas + 1),
            12 => std.math.maxInt(u32),
            13 => r.uintLessThan(u32, 21_000),
            else => need + r.uintLessThan(u32, 200_000),
        };
    }

    fn setValue(self: *Gen, tx: *envelope.Tx, balance: u256) void {
        const r = self.r;
        const cost = @as(u512, tx.gas_limit) * tx.max_fee;
        const rest: u256 = if (cost <= balance) @intCast(balance - cost) else 0;
        tx.value = switch (r.uintLessThan(u32, 20)) {
            0...5 => 0,
            6, 7 => rest,
            8 => rest +| 1,
            9 => std.math.maxInt(u256),
            10, 11 => rest / 2,
            else => @min(rest, r.uintLessThan(u32, 1000)),
        };
    }

    // ------------------------------------------------------------ scripts
    const Lists = struct { ops: std.ArrayList(Op) = .empty, outs: std.ArrayList(script.Out) = .empty };

    fn emit(self: *Gen, g: *model.Group, lists: *Lists, op: Op) !void {
        try lists.ops.append(self.arena, op);
        try lists.outs.append(self.arena, try g.step(op));
    }

    fn makeScript(self: *Gen, g: *model.Group, case: *TxCase) !void {
        const r = self.r;
        var lists: Lists = .{};
        for (0..4) |part| {
            try self.emit(g, &lists, .{ .code = .run, .a = r.uintLessThan(u32, 30), .b = @intCast(part) });
        }
        try self.emit(g, &lists, .{ .code = .mark });
        const count = r.uintAtMost(u32, self.shape.ops);
        for (0..count) |_| {
            if (try self.makeOp(g)) |op| try self.emit(g, &lists, op);
            if (g.fault != null) break;
        }
        if (g.fault == null) try self.finish(g, &lists);
        case.ops = lists.ops.items;
        case.outs = lists.outs.items;
        if (g.fault) |fault| {
            // The sender has paid for its gas, so it counts as written.
            try g.see(case.tx.from, gpu.abi.acc_write);
            case.receipt = .{ .status = fault.status, .detail = fault.detail, .coinbase = g.coinbase };
        } else {
            case.receipt = try g.end();
        }
    }

    fn finish(self: *Gen, g: *model.Group, lists: *Lists) !void {
        const r = self.r;
        const status: u32 = switch (r.uintLessThan(u32, 20)) {
            0...2 => 2,
            3 => 3,
            4 => 7,
            else => 1,
        };
        while (g.scopes.items.len > 1) try self.emit(g, lists, self.close(g));
        const last: script.Code = if (status == 1) .commit else .revert;
        try self.emit(g, lists, .{ .code = last });
        if (status < 3 and r.boolean()) {
            try self.emit(g, lists, .{ .code = .output, .a = r.uintLessThan(u32, 100), .b = r.int(u32) });
        }
        const left = if (status > 2) 0 else switch (r.uintLessThan(u32, 4)) {
            0 => g.run.gas,
            1 => 0,
            else => r.uintAtMost(u32, g.run.gas),
        };
        const detail: gpu.abi.U256 = .from(if (status == 1) 0 else r.int(u8));
        try self.emit(g, lists, .{ .code = .finish, .a = status, .b = left, .key = detail });
    }

    fn close(self: *Gen, g: *const model.Group) Op {
        const last = g.scopes.items[g.scopes.items.len - 1];
        if (last == .init) return .{ .code = .init_end, .a = self.r.uintLessThan(u32, 30) };
        return .{ .code = if (self.r.uintLessThan(u32, 3) == 0) .commit else .revert };
    }

    fn makeOp(self: *Gen, g: *model.Group) !?Op {
        const r = self.r;
        const addr = self.address(g);
        const at = script.toAddr(addr);
        return switch (r.uintLessThan(u32, 100)) {
            0...39 => self.slotStep(g, addr),
            40...47 => self.accountRead(at),
            48...62 => self.accountWrite(g, addr),
            63...70 => if (g.scopes.items.len < self.shape.depth) .{ .code = .mark } else null,
            71...80 => if (g.scopes.items.len > 1) self.close(g) else null,
            81, 82 => self.makeCode(g, at, .init_begin),
            83, 84 => self.makeCode(g, at, .set_code),
            85...88 => .{ .code = .refund, .a = @bitCast(self.pick(i32, &.{ 4800, 19_900, -4800, 2800, 0 })) },
            89...92 => if (g.frame.logs.items.len < 10) .{
                .code = .log,
                .a = r.uintAtMost(u32, 4),
                .b = r.uintLessThan(u32, 100),
                .addr = at,
                .key = .from(r.int(u256)),
                .value = .from(r.int(u256)),
            } else null,
            93...95 => .{ .code = .step, .a = r.uintLessThan(u32, 100) },
            96, 97 => .{ .code = .create_address, .addr = at, .key = .from(r.int(u64) >> r.int(u6)) },
            98 => .{ .code = .create2_address, .addr = at, .key = .from(r.int(u256)), .value = .from(r.int(u256)) },
            else => if (self.chance(4)) .{
                .code = .fault,
                .a = self.pick(u32, &.{ 64, 65, 96, 100, 105 }),
                .b = r.int(u8),
            } else null,
        };
    }

    fn slotStep(self: *Gen, g: *const model.Group, addr: Address) Op {
        const r = self.r;
        const key = self.pick(u256, self.keys.items);
        const at: model.SlotKey = .{ .addr = addr, .key = key };
        const value: u256 = switch (r.uintLessThan(u32, 8)) {
            0, 1 => 0,
            2 => g.start.slot(at),
            3 => g.world.base.slot(at),
            4 => g.now.slot(at),
            5 => 1,
            6 => 7,
            else => r.int(u256),
        };
        const code: script.Code = switch (r.uintLessThan(u32, 10)) {
            0...2 => .sload,
            3 => .original,
            4...6 => .sstore,
            7 => .tload,
            else => .tstore,
        };
        return .{ .code = code, .addr = script.toAddr(addr), .key = .from(key), .value = .from(value) };
    }

    fn accountRead(self: *Gen, at: gpu.abi.Addr) Op {
        const code = self.pick(script.Code, &.{
            .balance, .nonce, .code, .empty, .has_storage, .warm, .warm, .warm, .get, .created,
        });
        return .{ .code = code, .addr = at, .a = self.r.uintLessThan(u32, 30) };
    }

    fn accountWrite(self: *Gen, g: *model.Group, addr: Address) ?Op {
        const r = self.r;
        const at = script.toAddr(addr);
        const now = g.now.account(addr);
        const was = g.start.account(addr);
        const base = g.world.base.account(addr).balance;
        const amount: u256 = switch (r.uintLessThan(u32, 12)) {
            0 => 0,
            1 => now.balance,
            2 => now.balance +| 1,
            3 => std.math.maxInt(u256) - now.balance,
            4 => if (now.balance > was.balance) now.balance - was.balance else was.balance - now.balance,
            // What the group itself has added, and one more.
            5 => now.balance -| base,
            6 => (now.balance -| base) +| 1,
            7 => (@as(u256, 1) << if (r.boolean()) 192 else 255) - r.uintLessThan(u32, 2),
            else => r.uintLessThan(u32, 1000),
        };
        switch (r.uintLessThan(u32, 14)) {
            0...3 => return .{ .code = .credit, .addr = at, .value = .from(amount) },
            4...7 => return .{ .code = .debit, .addr = at, .value = .from(amount) },
            8, 9 => {
                // The nonce of a sender never goes back.
                const back = r.boolean() and addr != g.run.tx.from;
                const nonce = if (back) was.nonce else now.nonce +| 1;
                return .{ .code = .set_nonce, .addr = at, .value = .from(nonce) };
            },
            10, 11 => return .{ .code = .covers, .addr = at, .value = .from(amount) },
            12 => return if (fresh(g, addr)) .{ .code = .mark_created, .addr = at } else null,
            else => return if (g.frame.created.contains(addr)) .{ .code = .destroy, .addr = at } else null,
        }
    }

    /// A creation needs an address without storage, as EIP-7610 guarantees.
    fn fresh(g: *const model.Group, addr: Address) bool {
        if (g.now.account(addr).storage or g.start.account(addr).storage) return false;
        for ([_]*const model.State{ &g.now, &g.start }) |state| {
            for (state.slots.keys(), state.slots.values()) |key, value| {
                if (key.addr == addr and value != 0) return false;
            }
        }
        return true;
    }

    fn makeCode(self: *Gen, g: *const model.Group, at: gpu.abi.Addr, code: script.Code) ?Op {
        if (code == .init_begin and g.scopes.items.len >= self.shape.depth) return null;
        const edge = self.pick(u32, &.{ 0, 1, 3, 4, 31, 32, 33 });
        const len = if (self.chance(60)) edge else self.r.uintLessThan(u32, 700);
        // Header, padding and bitmap of a code take less than 200 bytes besides the code itself.
        if (self.code_bytes + 2 * len + 200 > self.shape.code_bytes) return null;
        self.code_bytes += 2 * len + 200;
        return .{ .code = code, .addr = at, .a = len, .b = self.r.int(u32) };
    }
};
