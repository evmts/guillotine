//! The world state in memory that the host and the kernels share: open-addressing tables for
//! accounts and storage slots, the code arena and the settle cells. Table layout: shaders/abi.h.
const std = @import("std");
const abi = @import("abi.zig");
const types = @import("types.zig");
const device = @import("device.zig");
const mem = @import("engine_mem.zig");
pub const codes = @import("engine_code.zig");
const dumper = @import("engine_dump.zig");

/// An index entry holds id + 1 in 24 bits.
pub const max_records: u32 = abi.ix_id_mask - 1;

pub const Options = struct {
    accounts: u32 = 1 << 12,
    slots: u32 = 1 << 12,
    codes: u32 = 1 << 10,
    code_bytes: u32 = 1 << 22,
    seed: u32 = 0,
};

fn hashOf(seed: u32, rec: anytype) u32 {
    return switch (@TypeOf(rec.*)) {
        abi.AccountRec => abi.hashAddr(seed, rec.addr),
        abi.SlotRec => abi.hashSlot(seed, rec.addr, rec.key),
        else => @compileError("no table of this type"),
    };
}

fn sameKey(comptime Rec: type, a: *const Rec, b: *const Rec) bool {
    if (!std.mem.eql(u32, &a.addr.w, &b.addr.w)) return false;
    if (Rec == abi.AccountRec) return true;
    return std.mem.eql(u32, &a.key.l, &b.key.l);
}

/// Records and an index over them. The index has at least twice as many entries as the records.
pub fn Table(comptime Rec: type, comptime cells_per_record: u32) type {
    return struct {
        const Self = @This();

        records: device.Buffer,
        index: device.Buffer,
        cells: device.Buffer,
        cap: u32,
        /// Index entries - 1.
        mask: u32,
        count: u32 = 0,

        fn init(dev: *device.Device, cap: u32) !Self {
            const entries = try std.math.ceilPowerOfTwo(u32, cap * 2);
            var records = try dev.buffer(@as(usize, cap) * @sizeOf(Rec));
            errdefer records.deinit();
            var index = try dev.buffer(@as(usize, entries) * 4);
            errdefer index.deinit();
            const cells = try dev.buffer(@as(usize, cap) * cells_per_record * 4);
            return .{ .records = records, .index = index, .cells = cells, .cap = cap, .mask = entries - 1 };
        }

        fn deinit(self: *Self) void {
            self.records.deinit();
            self.index.deinit();
            self.cells.deinit();
            self.* = undefined;
        }

        /// The records in use, in the order of their ids.
        pub fn list(self: *const Self) []Rec {
            return self.records.slice(Rec)[0..self.count];
        }

        /// The id of the record with the key of `key`.
        pub fn find(self: *const Self, seed: u32, key: *const Rec) ?u32 {
            const index = self.index.slice(u32);
            const records = self.records.slice(Rec);
            const hash = hashOf(seed, key);
            for (0..abi.probe_max) |n| {
                const entry = index[(hash +% @as(u32, @intCast(n))) & self.mask];
                if (entry == 0) return null;
                if (entry >> 24 != (hash >> 24) & 127) continue;
                const id = (entry & abi.ix_id_mask) - 1;
                if (sameKey(Rec, &records[id], key)) return id;
            }
            return null;
        }

        /// Appends a record. The caller has made room for it.
        fn insert(self: *Self, seed: u32, rec: Rec) error{ ProbeLimit, Duplicate }!u32 {
            const id = self.count;
            self.records.slice(Rec)[id] = rec;
            try self.enter(seed, id);
            self.count += 1;
            return id;
        }

        fn enter(self: *Self, seed: u32, id: u32) error{ ProbeLimit, Duplicate }!void {
            const index = self.index.slice(u32);
            const records = self.records.slice(Rec);
            const hash = hashOf(seed, &records[id]);
            const tag = (hash >> 24) & 127;
            for (0..abi.probe_max) |n| {
                const entry = &index[(hash +% @as(u32, @intCast(n))) & self.mask];
                if (entry.* == 0) {
                    entry.* = tag << 24 | (id + 1);
                    return;
                }
                if (entry.* >> 24 != tag) continue;
                const other = &records[(entry.* & abi.ix_id_mask) - 1];
                if (sameKey(Rec, other, &records[id])) return error.Duplicate;
            }
            return error.ProbeLimit;
        }

        /// Builds the index again. Entries that a failed settle pass left behind disappear.
        fn reindex(self: *Self, seed: u32) error{ ProbeLimit, Duplicate }!void {
            @memset(self.index.slice(u32), 0);
            for (0..self.count) |id| try self.enter(seed, @intCast(id));
        }

        fn widen(self: *Self, dev: *device.Device) !void {
            if (self.mask >= 1 << 27) return;
            const entries = (@as(usize, self.mask) + 1) * 2;
            var bigger = try dev.buffer(entries * 4);
            std.mem.swap(device.Buffer, &bigger, &self.index);
            bigger.deinit();
            self.mask = @intCast(entries - 1);
        }

        /// Moves the records to a larger table with an empty index.
        fn grow(self: *Self, dev: *device.Device, cap: u32) !void {
            var bigger = try init(dev, cap);
            bigger.count = self.count;
            @memcpy(bigger.list(), self.list());
            self.deinit();
            self.* = bigger;
        }
    };
}

pub const Accounts = Table(abi.AccountRec, abi.cell_acct);
pub const Slots = Table(abi.SlotRec, abi.cell_words);

pub const State = struct {
    dev: device.Device,
    seed: u32,
    /// Seeds given up because a cluster passed the probe limit.
    strain: u32 = 0,
    accts: Accounts,
    slots: Slots,
    code: codes.Arena,
    /// Bumped whenever an account or slot backing buffer is reallocated.
    layout_gen: u64 = 1,
    /// Cached account id for repeated coinbase fee credits.
    credit_id: u32 = abi.none,

    pub fn init(allocator: std.mem.Allocator, dev: device.Device, options: Options) !State {
        var handle = dev;
        const accts = try mem.capacity(16, options.accounts, max_records);
        const slots = try mem.capacity(16, options.slots, max_records);
        const caps: codes.Used = .{
            .codes = @max(options.codes, 16),
            .bytes = @max(options.code_bytes, 1 << 12),
            .words = @max(options.code_bytes / 32, 1 << 8),
        };
        var code = try codes.Arena.init(allocator, dev, caps);
        errdefer code.deinit();
        var table = try Accounts.init(&handle, accts);
        errdefer table.deinit();
        const storage = try Slots.init(&handle, slots);
        return .{ .dev = dev, .seed = options.seed, .accts = table, .slots = storage, .code = code };
    }

    pub fn deinit(self: *State) void {
        self.accts.deinit();
        self.slots.deinit();
        self.code.deinit();
        self.* = undefined;
    }

    /// Rebuild both indexes. Safe after any failed load or device error.
    pub fn load(self: *State, accounts: []const types.Account) !void {
        try self.replace(accounts, false);
    }

    /// Requires a valid idle world. The account index maps addresses to
    /// positions, so it is reusable exactly when the ordered addresses match.
    /// All values, storage, code and fee metadata are replaced on either path.
    pub fn reload(self: *State, accounts: []const types.Account) !void {
        try self.replace(accounts, self.accts.count == accounts.len and accounts.len != 0);
    }

    fn replace(self: *State, accounts: []const types.Account, may_retain: bool) !void {
        if (accounts.len > max_records) return error.TableFull;
        var slots: usize = 0;
        var retain = may_retain;
        // Validate keys while updating plain payloads in place. No address
        // changes. A later mismatch discards the entire prefix by resetting
        // both counts and reindexing before inserting any incoming records.
        // No device work may observe an intermediate state.
        var first: usize = accounts.len;
        var end: usize = 0;
        for (accounts, 0..) |*account, i| {
            if (account.storage.len > max_records - slots) return error.TableFull;
            slots += account.storage.len;
            if (!retain) continue;
            const rec = &self.accts.list()[i];
            const addr = abi.Addr.from(account.address);
            if (!std.mem.eql(u32, &addr.w, &rec.addr.w)) {
                retain = false;
                continue;
            }
            if (account.storage.len == 0 and account.code.len == 0) {
                rec.nonce = @bitCast(account.nonce);
                rec.balance = .from(account.balance);
                rec.code = 0;
            } else {
                first = @min(first, i);
                end = i + 1;
            }
        }
        if (!retain) self.accts.count = 0;
        self.slots.count = 0;
        self.credit_id = abi.none;
        self.code.clear();
        // Slot count includes zeros, so neither loop can outgrow the reservation.
        // A probe failure may still widen and rebuild the indexes.
        try self.reserve(if (retain) 0 else accounts.len, slots);
        if (retain) {
            try self.slots.reindex(self.seed);
            // The non-plain records lie in [first, end). Materialize them
            // in input order so code IDs and storage order match a fresh load.
            if (first >= end) return;
            for (accounts[first..end], self.accts.list()[first..end]) |*account, *rec| {
                if (account.storage.len != 0 or account.code.len != 0)
                    rec.* = try self.record(account, rec.addr);
            }
        } else {
            try self.reindex();
            for (accounts) |*account| {
                const rec = try self.record(account, .from(account.address));
                _ = try self.place(&self.accts, rec);
            }
        }
    }

    fn record(self: *State, account: *const types.Account, addr: abi.Addr) !abi.AccountRec {
        var stored = false;
        for (account.storage) |slot| {
            if (slot.value == 0) continue;
            stored = true;
            _ = try self.place(&self.slots, abi.SlotRec{ .addr = addr, .key = .from(slot.key), .value = .from(slot.value) });
        }
        var code = try self.code.add(account.code);
        if (stored and code == 0 and account.nonce == 0) code = abi.acct_storage;
        return .{
            .addr = addr,
            .code = code,
            .nonce = @bitCast(account.nonce),
            .balance = .from(account.balance),
        };
    }

    pub fn addAccount(self: *State, rec: abi.AccountRec) !u32 {
        try self.reserve(1, 0);
        return self.place(&self.accts, rec);
    }

    pub fn addSlot(self: *State, rec: abi.SlotRec) !u32 {
        try self.reserve(0, 1);
        return self.place(&self.slots, rec);
    }

    fn place(self: *State, table: anytype, rec: anytype) !u32 {
        for (0..64) |_| {
            return table.insert(self.seed, rec) catch |err| {
                if (err != error.ProbeLimit) return err;
                try self.relax();
                continue;
            };
        }
        return error.ProbeLimit;
    }

    /// Makes room for this many more records. Ids stay valid, buffers may move.
    pub fn reserve(self: *State, accts: usize, slots: usize) !void {
        const acct_cap = try mem.capacity(self.accts.cap, self.accts.count + accts, max_records);
        const slot_cap = try mem.capacity(self.slots.cap, self.slots.count + slots, max_records);
        if (acct_cap == self.accts.cap and slot_cap == self.slots.cap) return;
        if (acct_cap != self.accts.cap) {
            try self.accts.grow(&self.dev, acct_cap);
            self.layout_gen += 1;
        }
        if (slot_cap != self.slots.cap) {
            try self.slots.grow(&self.dev, slot_cap);
            self.layout_gen += 1;
        }
        try self.reindex();
    }

    /// Builds both indexes from the records, with another seed when a cluster is too long.
    pub fn reindex(self: *State) !void {
        for (0..64) |_| {
            const failed = self.tryIndex();
            return failed catch |err| {
                if (err != error.ProbeLimit) return err;
                try self.nextSeed();
                continue;
            };
        }
        return error.ProbeLimit;
    }

    fn tryIndex(self: *State) !void {
        try self.accts.reindex(self.seed);
        try self.slots.reindex(self.seed);
    }

    /// Answers a probe limit: another seed, and every fourth time a larger index.
    pub fn relax(self: *State) !void {
        try self.nextSeed();
        try self.reindex();
    }

    fn nextSeed(self: *State) !void {
        self.strain += 1;
        self.seed = abi.hashAddr(self.seed, .{ .w = .{ self.strain, 0x67652d65, 0x766d2d73, 0x65656420, self.seed } });
        if (self.strain % 4 != 0) return;
        try self.accts.widen(&self.dev);
        // Invalidate bindings now. A later allocation can fail before reload.
        self.layout_gen += 1;
        try self.slots.widen(&self.dev);
    }

    /// Drops empty accounts and zero slots. Ids change, so no Access record may be in use.
    pub fn compact(self: *State) !void {
        var kept: u32 = 0;
        for (self.accts.list()) |rec| {
            if (rec.code == 0 and @as(u64, @bitCast(rec.nonce)) == 0 and rec.balance.int() == 0) continue;
            self.accts.records.slice(abi.AccountRec)[kept] = rec;
            kept += 1;
        }
        self.accts.count = kept;
        self.credit_id = abi.none;
        kept = 0;
        for (self.slots.list()) |rec| {
            if (rec.value.int() == 0) continue;
            self.slots.records.slice(abi.SlotRec)[kept] = rec;
            kept += 1;
        }
        self.slots.count = kept;
        try self.reindex();
    }

    /// Clears the settle cells before epochs start again at 1.
    pub fn clearCells(self: *State) void {
        @memset(self.accts.cells.slice(u32), 0);
        @memset(self.slots.cells.slice(u32), 0);
    }

    pub fn findAccount(self: *const State, addr: abi.Addr) ?*abi.AccountRec {
        const id = self.accts.find(self.seed, &.{ .addr = addr }) orelse return null;
        return &self.accts.records.slice(abi.AccountRec)[id];
    }

    pub fn findSlot(self: *const State, addr: abi.Addr, key: abi.U256) ?*abi.SlotRec {
        const id = self.slots.find(self.seed, &.{ .addr = addr, .key = key }) orelse return null;
        return &self.slots.records.slice(abi.SlotRec)[id];
    }

    /// Adds to a balance and creates the account when it is missing.
    pub fn credit(self: *State, addr: abi.Addr, amount: u256) !void {
        if (amount == 0) return;
        const recs = self.accts.records.slice(abi.AccountRec);
        const rec: *abi.AccountRec = if (self.credit_id < self.accts.count and
            std.mem.eql(u32, &recs[self.credit_id].addr.w, &addr.w))
            &recs[self.credit_id]
        else blk: {
            const id = self.accts.find(self.seed, &.{ .addr = addr }) orelse {
                const new_id = try self.addAccount(.{ .addr = addr, .balance = .from(amount) });
                self.credit_id = new_id;
                return;
            };
            self.credit_id = id;
            break :blk &recs[id];
        };
        rec.balance = .from(std.math.add(u256, rec.balance.int(), amount) catch return error.BalanceOverflow);
    }

    /// Accounts sorted by address with sorted storage. Everything is allocated in `allocator`,
    /// best an arena. Accounts without nonce, balance, code and storage are left out.
    pub fn dump(self: *const State, allocator: std.mem.Allocator) ![]types.Account {
        return dumper.dump(self, allocator);
    }

    /// Writes the addresses of the state buffers into an address table.
    pub fn bind(self: *const State, table: *abi.Gpu) void {
        table.accts = self.accts.records.address;
        table.slots = self.slots.records.address;
        table.acct_index = self.accts.index.address;
        table.slot_index = self.slots.index.address;
        table.acct_cells = self.accts.cells.address;
        table.slot_cells = self.slots.cells.address;
        table.codes = self.code.records.address;
        table.code = self.code.bytes.address;
        table.jumpdests = self.code.words.address;
    }

    /// Writes the table limits into the parameters of a dispatch.
    pub fn limits(self: *const State, params: *abi.Params) void {
        params.acct_mask = self.accts.mask;
        params.slot_mask = self.slots.mask;
        params.acct_cap = self.accts.cap;
        params.slot_cap = self.slots.cap;
        params.code_cap = self.code.caps.codes;
        params.code_bytes_cap = self.code.caps.bytes;
        params.jump_words_cap = self.code.caps.words;
        params.hash_seed = self.seed;
    }
};
