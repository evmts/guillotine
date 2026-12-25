//! Reference model of lane.h, state.h and tx.h: hash maps, and a full copy of everything at each
//! mark. The transaction rules are written from src/tx_runner.zig, not from the shaders.
const std = @import("std");
const gpu = @import("gpu");
const abi = gpu.abi;
const script = @import("txstate_script.zig");
const envelope = @import("txstate_envelope.zig");
const Allocator = std.mem.Allocator;
const Op = script.Op;
const Out = script.Out;

pub const Address = u160;
pub const SlotKey = struct { addr: Address, key: u256 };
pub const Code = struct { bytes: []const u8, hash: u256, jumps: []const u32, delegation: bool = false };

pub const Account = struct {
    nonce: u64 = 0,
    balance: u256 = 0,
    /// Index into World.codes. 0 is the empty code.
    code: u32 = 0,
    /// GE_ACCT_STORAGE: storage without code and nonce.
    storage: bool = false,
};

pub const Set = std.AutoArrayHashMapUnmanaged(Address, void);
pub const SlotSet = std.AutoArrayHashMapUnmanaged(SlotKey, void);

pub const State = struct {
    accounts: std.AutoArrayHashMapUnmanaged(Address, Account) = .empty,
    slots: std.AutoArrayHashMapUnmanaged(SlotKey, u256) = .empty,

    pub fn clone(self: State, arena: Allocator) !State {
        return .{ .accounts = try self.accounts.clone(arena), .slots = try self.slots.clone(arena) };
    }
    pub fn account(self: *const State, addr: Address) Account {
        return self.accounts.get(addr) orelse .{};
    }
    pub fn slot(self: *const State, key: SlotKey) u256 {
        return self.slots.get(key) orelse 0;
    }
};

/// Base state and every code that exists, created ones included.
pub const World = struct {
    arena: Allocator,
    base: State = .{},
    codes: std.ArrayList(Code) = .empty,

    pub fn init(arena: Allocator) !World {
        var self: World = .{ .arena = arena };
        _ = try self.addCode(&.{});
        return self;
    }
    pub fn addCode(self: *World, bytes: []const u8) !u32 {
        try self.codes.append(self.arena, .{
            .bytes = bytes,
            .hash = script.keccak(bytes),
            .jumps = try script.jumpdests(self.arena, bytes),
            .delegation = bytes.len == 23 and std.mem.startsWith(u8, bytes, &.{ 0xef, 0x01, 0x00 }),
        });
        return @intCast(self.codes.items.len - 1);
    }
};

pub const Env = struct {
    fork: u32 = 2,
    base_fee: u128 = 0,
    block_gas: u64 = 60_000_000,
    coinbase: Address = 0xc0ffee,
    serial: bool = false,

    pub fn precompile(self: Env, addr: Address) bool {
        const last: Address = if (self.fork >= 1) 0x11 else 0x0a;
        return (addr >= 1 and addr <= last) or (self.fork >= 2 and addr == 0x100);
    }
};

pub const Log = struct { addr: Address, topics: []const u256, len: u32, words: []const u32 };
pub const Fault = struct { status: u32, detail: u32 };
pub const Receipt = struct {
    status: u32,
    gas_used: u32 = 0,
    gas_refund: u32 = 0,
    out: []const u32 = &.{},
    out_len: u32 = 0,
    logs: []const Log = &.{},
    created: Address = 0,
    steps: u32 = 0,
    detail: u32 = 0,
    /// GE_RC_COINBASE: the transaction observed the coinbase.
    coinbase: bool = false,
};

/// Everything a revert restores besides the state itself.
const Frame = struct {
    warm: Set = .empty,
    warm_slots: SlotSet = .empty,
    transient: std.AutoArrayHashMapUnmanaged(SlotKey, u256) = .empty,
    created: Set = .empty,
    destroyed: Set = .empty,
    logs: std.ArrayList(Log) = .empty,
    refund: i32 = 0,

    fn clone(self: Frame, arena: Allocator) !Frame {
        return .{
            .warm = try self.warm.clone(arena),
            .warm_slots = try self.warm_slots.clone(arena),
            .transient = try self.transient.clone(arena),
            .created = try self.created.clone(arena),
            .destroyed = try self.destroyed.clone(arena),
            .logs = try self.logs.clone(arena),
            .refund = self.refund,
        };
    }
};
pub const Scope = union(enum) { frame: struct { now: State, frame: Frame }, init: u32 };

/// The part of the running transaction that the script and tx_end need.
pub const Run = struct {
    tx: envelope.Tx,
    target: Address,
    code: u32,
    price: u256,
    gas: u32,
    floor: u32,
    status: u32 = abi_success,
    gas_left: u32 = 0,
    detail: u32 = 0,
    steps: u32 = 0,
    out: []const u32 = &.{},
    out_len: u32 = 0,
};
pub const abi_success: u32 = 1;

/// One group of transactions on top of the base state.
pub const Group = struct {
    arena: Allocator,
    world: *World,
    env: Env,
    now: State,
    start: State,
    frame: Frame = .{},
    scopes: std.ArrayList(Scope) = .empty,
    /// GE_ACC_* flags per observed location.
    seen: std.AutoArrayHashMapUnmanaged(Address, u32) = .empty,
    seen_slots: std.AutoArrayHashMapUnmanaged(SlotKey, u32) = .empty,
    /// Largest need per payer in wei (DESIGN.md, rule 13). A rollback does not undo it.
    needs: std.AutoArrayHashMapUnmanaged(Address, u256) = .empty,
    run: Run = undefined,
    fault: ?Fault = null,
    /// The running transaction, or any transaction, observed the coinbase.
    coinbase: bool = false,
    coinbase_ever: bool = false,

    pub fn init(arena: Allocator, world: *World, env: Env) !Group {
        return .{
            .arena = arena,
            .world = world,
            .env = env,
            .now = try world.base.clone(arena),
            .start = try world.base.clone(arena),
        };
    }

    // ------------------------------------------------------------ helpers
    pub fn see(self: *Group, addr: Address, bits: u32) !void {
        const entry = try self.seen.getOrPutValue(self.arena, addr, 0);
        entry.value_ptr.* |= bits;
        if (bits & abi.acc_bal != 0 and addr == self.env.coinbase and !self.env.serial) {
            self.coinbase = true;
            self.coinbase_ever = true;
        }
    }
    fn marks(self: *const Group, addr: Address) u32 {
        return self.seen.get(addr) orelse 0;
    }

    // Balances, DESIGN.md rules 10, 11 and 13.
    /// The nonce was read, or the base balance was large enough.
    pub fn seeSpend(self: *Group, addr: Address) !void {
        const big = self.now.account(addr).balance >= 1 << 255;
        try self.see(addr, if (big) abi.acc_bal else abi.acc_spend);
    }
    pub fn covers(self: *Group, addr: Address, amount: u256) !bool {
        if (amount == 0) return true;
        const have = self.now.account(addr).balance;
        if (have < amount) {
            try self.see(addr, abi.acc_bal);
            return false;
        }
        if (self.marks(addr) & (abi.acc_bal | abi.acc_spend) != 0) return true;
        // Money that this group has added before does not depend on the base state.
        const base = self.world.base.account(addr).balance;
        const need = @as(i512, amount) - (@as(i512, have) - @as(i512, base));
        if (need <= 0) return true;
        if (base >= 1 << 96 or self.now.account(addr).code == 0) {
            try self.seeSpend(addr);
            return true;
        }
        try self.see(addr, abi.acc_code);
        const entry = try self.needs.getOrPutValue(self.arena, addr, 0);
        entry.value_ptr.* = @max(entry.value_ptr.*, @as(u256, @intCast(need)));
        return true;
    }
    /// Adds wei. False when the sum exceeds 256 bits.
    pub fn credit(self: *Group, addr: Address, amount: u256) !bool {
        if (amount == 0) return true;
        const acct = try self.account(addr);
        const sum = @addWithOverflow(acct.balance, amount);
        const blind = sum[1] == 0 and amount < 1 << 192 and sum[0] < 1 << 255;
        try self.see(addr, if (blind) abi.acc_code else abi.acc_bal);
        if (sum[1] != 0) return false;
        acct.balance = sum[0];
        return true;
    }
    fn isEmpty(self: *Group, addr: Address) !bool {
        const acct = self.now.account(addr);
        try self.see(addr, abi.acc_code);
        const empty = acct.balance == 0 and acct.nonce == 0 and acct.code == 0;
        if (empty) try self.see(addr, abi.acc_bal);
        return empty;
    }
    /// EIP-6780 deletion. A group that saw the account "not empty" depends on it through the code.
    pub fn delete(self: *Group, addr: Address) !void {
        const changed = self.marks(addr) & abi.acc_write != 0;
        try self.see(addr, abi.acc_bal | abi.acc_code);
        if (changed or self.start.account(addr).balance != 0) try self.see(addr, abi.acc_code_write);
        (try self.account(addr)).* = .{};
        for (self.now.slots.keys(), self.now.slots.values()) |key, *value| {
            if (key.addr == addr) value.* = 0;
        }
    }
    pub fn seeSlot(self: *Group, key: SlotKey, bits: u32) !void {
        const entry = try self.seen_slots.getOrPutValue(self.arena, key, 0);
        entry.value_ptr.* |= bits;
    }
    pub fn account(self: *Group, addr: Address) !*Account {
        const entry = try self.now.accounts.getOrPutValue(self.arena, addr, .{});
        return entry.value_ptr;
    }
    pub fn hot(self: *const Group, addr: Address) bool {
        return addr == self.env.coinbase or self.env.precompile(addr);
    }
    fn view(self: *const Group, code: u32, at: u32) Out {
        const c = self.world.codes.items[code];
        const words = (c.bytes.len + 3) / 4;
        return .{
            .a = @intCast(c.bytes.len),
            .b = script.wordAt(c.bytes, @min(at, words)),
            .c = c.jumps[@min(at / 8, c.bytes.len / 32)],
            .value = .from(c.hash),
        };
    }

    // ------------------------------------------------------------ transactions
    /// Validation, gas purchase and plain transfers. Null: a script runs next.
    pub fn begin(self: *Group, tx: envelope.Tx) !?Receipt {
        self.start = try self.now.clone(self.arena);
        self.frame = .{};
        self.coinbase = false;
        self.scopes.clearRetainingCapacity();
        var receipt = try envelope.begin(self, tx) orelse return null;
        if (self.fault == null and receipt.status < 32) try self.written();
        receipt.coinbase = self.coinbase;
        return receipt;
    }

    /// Settles the transaction whose script ran.
    pub fn end(self: *Group) !Receipt {
        var receipt = try envelope.end(self);
        if (self.fault == null) try self.written();
        receipt.coinbase = self.coinbase;
        return receipt;
    }

    /// DESIGN.md, rule 2: a location is written when this transaction left another value.
    fn written(self: *Group) !void {
        for (self.now.accounts.keys(), self.now.accounts.values()) |addr, now| {
            const was = self.start.account(addr);
            if (now.balance != was.balance or now.nonce != was.nonce) {
                if (!self.seen.contains(addr)) return error.WriteWithoutObservation;
                try self.see(addr, abi.acc_write);
            }
            if (now.code != was.code or now.storage != was.storage) {
                if (!self.seen.contains(addr)) return error.WriteWithoutObservation;
                try self.see(addr, abi.acc_code_write);
            }
        }
        for (self.now.slots.keys(), self.now.slots.values()) |key, now| {
            if (now == self.start.slot(key)) continue;
            if (!self.seen_slots.contains(key)) return error.WriteWithoutObservation;
            try self.seeSlot(key, abi.acc_write);
        }
    }

    // ------------------------------------------------------------ script
    /// Applies one operation and returns what the device must report.
    pub fn step(self: *Group, op: Op) !Out {
        return switch (op.code) {
            .run => self.info(op),
            .balance, .nonce, .code, .empty, .has_storage, .warm, .get, .created, .covers => self.query(op),
            .debit, .credit, .set_nonce, .mark_created, .destroy, .set_code => self.change(op),
            .sload, .original, .sstore, .tload, .tstore => self.slotOp(op),
            .init_begin, .init_end, .mark, .revert, .commit => self.scope(op),
            else => self.misc(op),
        };
    }

    fn info(self: *Group, op: Op) Out {
        const r = self.run;
        const flags = @as(u32, r.tx.kind) | (if (r.tx.to == null) abi.tx_create else 0);
        const len: u32 = if (r.tx.to == null) 0 else @intCast(r.tx.data.len);
        return switch (op.b) {
            0 => self.view(r.code, op.a),
            1 => .{ .a = r.gas, .b = r.floor, .c = len, .d = flags, .value = .from(r.price) },
            2 => .{ .a = 0, .b = 1, .value = .from(r.tx.value) },
            else => .{ .value = .from(r.target) },
        };
    }

    fn query(self: *Group, op: Op) !Out {
        const addr = script.toInt(op.addr);
        const acct = self.now.account(addr);
        switch (op.code) {
            .balance => {
                try self.see(addr, abi.acc_bal);
                return .{ .value = .from(acct.balance) };
            },
            .nonce => {
                if (self.marks(addr) & (abi.acc_bal | abi.acc_spend) == 0) try self.seeSpend(addr);
                return .{ .value = .from(acct.nonce) };
            },
            .code => {
                try self.see(addr, abi.acc_code);
                return self.view(acct.code, op.a);
            },
            .empty => return .{ .a = @intFromBool(try self.isEmpty(addr)) },
            .covers => return .{ .a = @intFromBool(try self.covers(addr, op.value.int())) },
            .has_storage => {
                try self.see(addr, abi.acc_code);
                return .{ .a = @intFromBool(acct.storage) };
            },
            .warm => {
                const cold = !self.hot(addr) and !self.frame.warm.contains(addr);
                if (cold) try self.frame.warm.put(self.arena, addr, {});
                return .{ .a = @intFromBool(cold) };
            },
            .created => return .{ .a = @intFromBool(self.frame.created.contains(addr)) },
            else => return .{ .a = 1 },
        }
    }

    fn change(self: *Group, op: Op) !Out {
        const addr = script.toInt(op.addr);
        const value = op.value.int();
        const acct = try self.account(addr);
        switch (op.code) {
            .debit => {
                if (!try self.covers(addr, value)) return .{};
                acct.balance -= value;
                return .{ .a = 1 };
            },
            .credit => return .{ .a = @intFromBool(try self.credit(addr, value)) },
            .set_nonce => {
                if (self.marks(addr) & (abi.acc_bal | abi.acc_spend) == 0) try self.seeSpend(addr);
                acct.nonce = @intCast(value);
            },
            .mark_created => try self.frame.created.put(self.arena, addr, {}),
            .destroy => try self.frame.destroyed.put(self.arena, addr, {}),
            else => {
                try self.see(addr, abi.acc_code);
                const bytes = try script.codeBytes(self.world.arena, op.b, op.a);
                acct.code = if (op.a == 0) 0 else try self.world.addCode(bytes);
                acct.storage = false;
            },
        }
        return .{};
    }

    fn slotOp(self: *Group, op: Op) !Out {
        const key: SlotKey = .{ .addr = script.toInt(op.addr), .key = op.key.int() };
        if (op.code == .tload) return .{ .value = .from(self.frame.transient.get(key) orelse 0) };
        if (op.code == .tstore) {
            try self.frame.transient.put(self.arena, key, op.value.int());
            return .{};
        }
        var out: Out = .{ .a = @intFromBool(!self.frame.warm_slots.contains(key)) };
        try self.frame.warm_slots.put(self.arena, key, {});
        try self.seeSlot(key, abi.acc_bal);
        switch (op.code) {
            .sload => out.value = .from(self.now.slot(key)),
            .original => out.value = .from(self.start.slot(key)),
            else => try self.now.slots.put(self.arena, key, op.value.int()),
        }
        return out;
    }

    fn scope(self: *Group, op: Op) !Out {
        switch (op.code) {
            .mark => try self.scopes.append(self.arena, .{ .frame = .{
                .now = try self.now.clone(self.arena),
                .frame = try self.frame.clone(self.arena),
            } }),
            .init_begin => {
                const code = try self.world.addCode(try script.codeBytes(self.world.arena, op.b, op.a));
                try self.scopes.append(self.arena, .{ .init = code });
                return .{ .value = .from(self.world.codes.items[code].hash) };
            },
            else => {
                const last = self.scopes.pop() orelse return error.UnbalancedScript;
                if (op.code == .init_end) return self.view(last.init, op.a);
                if (op.code == .revert) {
                    self.now = last.frame.now;
                    self.frame = last.frame.frame;
                }
            },
        }
        return .{};
    }

    fn misc(self: *Group, op: Op) !Out {
        switch (op.code) {
            .refund => self.frame.refund +%= @bitCast(op.a),
            .step => self.run.steps += op.a,
            .log => try self.log(op),
            .create_address => return .{ .value = .from(envelope.createAddress(script.toInt(op.addr), op.key.l)) },
            .create2_address => return .{ .value = .from(envelope.create2Address(op)) },
            .output => {
                const words = try self.arena.alloc(u32, (op.a + 3) / 4);
                const bytes = try script.codeBytes(self.arena, op.b, op.a);
                for (words, 0..) |*w, i| w.* = script.wordAt(bytes, i);
                self.run.out = words;
                self.run.out_len = op.a;
            },
            .finish => {
                self.run.status = op.a;
                self.run.gas_left = op.b;
                self.run.detail = op.key.l[0];
            },
            .fault => self.fault = .{ .status = op.a, .detail = op.b },
            else => return error.UnknownOperation,
        }
        return .{};
    }

    fn log(self: *Group, op: Op) !void {
        const topics = try self.arena.alloc(u256, op.a);
        for (topics, 0..) |*t, i| t.* = op.key.int() +% i;
        const words = try self.arena.alloc(u32, (op.b + 3) / 4);
        for (words, 0..) |*w, i| {
            const raw: [4]u8 = @bitCast(op.value.l[i % 8] +% @as(u32, @intCast(i)));
            w.* = script.wordAt(raw[0..@min(4, op.b - 4 * i)], 0);
        }
        try self.frame.logs.append(self.arena, .{
            .addr = script.toInt(op.addr),
            .topics = topics,
            .len = op.b,
            .words = words,
        });
    }
};
