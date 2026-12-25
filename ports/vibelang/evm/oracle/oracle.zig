//! Differential oracle: runs a case file of the VibeLang engine through the
//! original Zig MinimalEvm and prints the same lines. See ../engine.vibe for the
//! format. Lines with whole transactions run through tx_runner.executeTx on
//! Guillotine's main Evm and its Database instead. Usage: oracle run <case> | oracle bench <case> <rounds>.
const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const MinimalEvm = evm.MinimalEvm;
const Address = primitives.Address.Address;
const Hardfork = primitives.Hardfork;
const tx_runner = evm.tx_runner;

const Context = struct { io: std.Io, args: std.process.Args, failed: bool = false };

pub fn main(init: std.process.Init) void {
    var context = Context{ .io = init.io, .args = init.minimal.args };
    // MinimalEvm recurses natively, 1024 calls deep.
    const thread = std.Thread.spawn(.{ .stack_size = 1024 * 1024 * 1024 }, entry, .{&context}) catch std.process.exit(2);
    thread.join();
    if (context.failed) std.process.exit(1);
}

fn entry(context: *Context) void {
    run(context.io, context.args) catch |err| {
        std.debug.print("oracle: {s}\n", .{@errorName(err)});
        context.failed = true;
    };
}

fn number(comptime T: type, text: []const u8) !T {
    return std.fmt.parseInt(T, text, 16);
}

fn addressOf(text: []const u8) !Address {
    return Address.fromU256(try number(u256, text));
}

fn bytesOf(a: std.mem.Allocator, text: []const u8) ![]u8 {
    if (std.mem.eql(u8, text, "-")) return a.alloc(u8, 0);
    const out = try a.alloc(u8, text.len / 2);
    return std.fmt.hexToBytes(out, text);
}

fn hexOf(a: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    if (bytes.len == 0) return "-";
    return std.fmt.allocPrint(a, "{x}", .{bytes});
}

fn keccak(bytes: []const u8) [32]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(bytes, &hash, .{});
    return hash;
}

fn find(nodes: []const []const u8, hash: *const [32]u8) ?[]const u8 {
    for (nodes) |n| if (std.mem.eql(u8, &keccak(n), hash)) return n;
    return null;
}

fn less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn dump(a: std.mem.Allocator, vm: *MinimalEvm, out: *std.Io.Writer) !void {
    var addresses = std.AutoHashMap(Address, void).init(a);
    var b = vm.balances.keyIterator();
    while (b.next()) |k| try addresses.put(k.*, {});
    var n = vm.nonces.keyIterator();
    while (n.next()) |k| try addresses.put(k.*, {});
    var c = vm.code.keyIterator();
    while (c.next()) |k| try addresses.put(k.*, {});
    var lines = std.ArrayList([]const u8).empty;
    var it = addresses.keyIterator();
    while (it.next()) |k| {
        const balance = vm.balances.get(k.*) orelse 0;
        const nonce = vm.nonces.get(k.*) orelse 0;
        const code = vm.code.get(k.*) orelse &.{};
        if (balance == 0 and nonce == 0 and code.len == 0) continue;
        try lines.append(a, try std.fmt.allocPrint(a, "acct {x} {x} {x} {s}", .{ &k.bytes, balance, nonce, try hexOf(a, code) }));
    }
    var s = vm.storage.iterator();
    while (s.next()) |e| {
        if (e.value_ptr.* == 0) continue;
        try lines.append(a, try std.fmt.allocPrint(a, "slot {x} {x:0>64} {x}", .{ &e.key_ptr.address.bytes, e.key_ptr.slot, e.value_ptr.* }));
    }
    std.mem.sort([]const u8, lines.items, {}, less);
    for (lines.items) |line| try out.print("{s}\n", .{line});
}

fn hashes(a: std.mem.Allocator, f: []const []const u8) ![]const [32]u8 {
    const out = try a.alloc([32]u8, f.len - 1);
    for (out, f[1..]) |*h, text| std.mem.writeInt(u256, h, try number(u256, text), .big);
    return out;
}

/// The forks whole transactions are compared on: one Evm type each.
const chain_forks = [_]Hardfork{ .FRONTIER, .HOMESTEAD, .TANGERINE_WHISTLE, .SPURIOUS_DRAGON, .BYZANTIUM, .ISTANBUL, .BERLIN, .LONDON, .SHANGHAI, .CANCUN, .PRAGUE, .OSAKA, .AMSTERDAM, .BOGOTA };

fn MainEvm(comptime fork: Hardfork) type {
    return evm.Evm(.{ .eips = .{ .hardfork = fork } });
}

/// The world of whole transactions: a Database and one Evm that lives until the
/// fork changes, as in a block executor.
const Chain = struct {
    gpa: std.mem.Allocator,
    db: evm.Database,
    vm: ?*anyopaque = null,
    vm_fork: Hardfork = .OSAKA,
    fork: Hardfork = .OSAKA,
    info: evm.BlockInfo = .{ .number = 0, .timestamp = 0, .difficulty = 0, .gas_limit = 30_000_000, .coinbase = Address.zero(), .base_fee = 0, .prev_randao = @splat(0) },
    used: bool = false,

    fn deinit(self: *Chain) void {
        self.close();
        self.db.deinit();
    }

    fn close(self: *Chain) void {
        const vm = self.vm orelse return;
        inline for (chain_forks) |fork| if (fork == self.vm_fork) {
            const typed: *MainEvm(fork) = @ptrCast(@alignCast(vm));
            typed.deinit();
            self.gpa.destroy(typed);
        };
        self.vm = null;
    }

    fn open(self: *Chain, comptime fork: Hardfork) !*MainEvm(fork) {
        if (self.vm != null and self.vm_fork != fork) self.close();
        self.used = true;
        if (self.vm == null) {
            const vm = try self.gpa.create(MainEvm(fork));
            errdefer self.gpa.destroy(vm);
            try vm.initInPlace(self.gpa, &self.db, self.info, .{ .gas_limit = self.info.gas_limit, .coinbase = self.info.coinbase, .chain_id = @intCast(self.info.chain_id) }, 0, Address.zero());
            self.vm = vm;
            self.vm_fork = fork;
        }
        const vm: *MainEvm(fork) = @ptrCast(@alignCast(self.vm.?));
        vm.block_info = self.info;
        vm.context.coinbase = self.info.coinbase;
        vm.context.chain_id = @intCast(self.info.chain_id);
        return vm;
    }

    /// Runs one transaction, prints its outcome and returns the time it took.
    fn transact(self: *Chain, a: std.mem.Allocator, io: std.Io, tx: tx_runner.Transaction, simulated: bool, out: ?*std.Io.Writer) !u64 {
        inline for (chain_forks) |fork| if (fork == self.fork) {
            const vm = try self.open(fork);
            const start = std.Io.Clock.awake.now(io);
            const outcome = if (simulated)
                tx_runner.simulateTx(MainEvm(fork), self.gpa, vm, tx, .{})
            else
                tx_runner.executeTx(MainEvm(fork), self.gpa, vm, tx);
            const spent: u64 = @intCast(start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds);
            var r = outcome catch |err| {
                if (out) |w| try w.print("rejected {s}\n", .{@errorName(err)});
                return spent;
            };
            defer r.deinit(self.gpa);
            const w = out orelse return spent;
            const created = if (r.created_address) |c| try hexOf(a, &c.bytes) else "-";
            try w.print("tx {d} {x} {x} {s} {s}\n", .{ @intFromBool(r.success), r.gas_used, r.refund, created, try hexOf(a, r.output) });
            for (r.logs) |log| {
                try w.print("log {x}", .{&log.address.bytes});
                for (log.topics) |topic| try w.print(" {x}", .{topic});
                try w.print(" {s}\n", .{try hexOf(a, log.data)});
            }
            return spent;
        };
        return error.ForkNotCompared;
    }

    fn systemCall(self: *Chain, a: std.mem.Allocator, io: std.Io, target: Address, input: []const u8, out: ?*std.Io.Writer) !u64 {
        inline for (chain_forks) |fork| if (fork == self.fork) {
            const vm = try self.open(fork);
            // `Evm` keeps the precompiles warm for the next transaction, unless the last
            // one warmed over 32 other addresses (AccessList.clearKeepingAddresses). A
            // system call does not warm them itself, so its gas would depend on that. By
            // the specification it starts with an empty list.
            vm.access_list.clear();
            // `runSystemCall` also leaves the last transaction's blob hashes to BLOBHASH.
            vm.context.blob_versioned_hashes = &.{};
            const start = std.Io.Clock.awake.now(io);
            const outcome = tx_runner.runSystemCallWithOutput(MainEvm(fork), a, vm, target, input);
            const spent: u64 = @intCast(start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds);
            if (outcome) |output| {
                if (out) |w| try w.print("system {s}\n", .{try hexOf(a, output)});
            } else |err| if (out) |w| try w.print("rejected {s}\n", .{@errorName(err)});
            return spent;
        };
        return error.ForkNotCompared;
    }

    fn dump(self: *Chain, a: std.mem.Allocator, out: *std.Io.Writer) !void {
        var lines = std.ArrayList([]const u8).empty;
        var accounts = self.db.accounts.iterator();
        while (accounts.next()) |e| {
            const account = (try self.db.get_account(e.key_ptr.*)) orelse continue;
            var designator: [23]u8 = undefined;
            const code: []const u8 = if (account.get_effective_code_address()) |d| blk: {
                designator = .{ 0xef, 1, 0 } ++ d.bytes;
                break :blk &designator;
            } else try self.db.get_code_by_address(e.key_ptr.*);
            if (account.balance == 0 and account.nonce == 0 and code.len == 0) continue;
            try lines.append(a, try std.fmt.allocPrint(a, "acct {x} {x} {x} {s}", .{ e.key_ptr, account.balance, account.nonce, try hexOf(a, code) }));
        }
        var slots = self.db.storage.iterator();
        while (slots.next()) |e| {
            if (e.value_ptr.* == 0) continue;
            try lines.append(a, try std.fmt.allocPrint(a, "slot {x} {x:0>64} {x}", .{ &e.key_ptr.address, e.key_ptr.key, e.value_ptr.* }));
        }
        std.mem.sort([]const u8, lines.items, {}, less);
        for (lines.items) |line| try out.print("{s}\n", .{line});
    }
};

fn optional(comptime T: type, text: []const u8) !?T {
    return if (std.mem.eql(u8, text, "-")) null else try number(T, text);
}

fn word(text: []const u8) ![32]u8 {
    var out: [32]u8 = undefined;
    std.mem.writeInt(u256, &out, try number(u256, text), .big);
    return out;
}

fn printItem(a: std.mem.Allocator, w: *std.Io.Writer, item: primitives.Rlp.Data) !void {
    switch (item) {
        .String => |s| try w.writeAll(try hexOf(a, s)),
        .List => |items| {
            try w.writeAll("(");
            for (items, 0..) |inner, i| {
                if (i > 0) try w.writeAll(" ");
                try printItem(a, w, inner);
            }
            try w.writeAll(")");
        },
    }
}

/// Plays the case once. Returns the nanoseconds spent inside `execute`.
fn play(backing: std.mem.Allocator, io: std.Io, text: []const u8, out: ?*std.Io.Writer) !u64 {
    var arena = std.heap.ArenaAllocator.init(backing);
    defer arena.deinit();
    const a = arena.allocator();
    var vm = try MinimalEvm.init(backing);
    defer vm.deinit();
    var chain = Chain{ .gpa = backing, .db = evm.Database.init(backing) };
    defer chain.deinit();
    var access = std.ArrayList(tx_runner.AccessListEntry).empty;
    var auths = std.ArrayList(primitives.Authorization.Authorization).empty;
    var frames = std.ArrayList(tx_runner.TxFrame).empty;
    var nonce_key: u192 = 0;
    var blobs: []const [32]u8 = &.{};
    var spent: u64 = 0;
    var staged = true;
    var schedule: @TypeOf(@as(evm.Eips, undefined).blob_schedule_override) = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var fields = std.ArrayList([]const u8).empty;
        var parts = std.mem.tokenizeScalar(u8, line, ' ');
        while (parts.next()) |p| try fields.append(a, p);
        const f = fields.items;
        if (f.len == 0 or f[0][0] == '#') continue;
        const kind = f[0];
        if (std.mem.eql(u8, kind, "run") or std.mem.eql(u8, kind, "code")) {
            const own = kind[0] == 'c';
            const target = try addressOf(f[3]);
            const code = if (own) try bytesOf(a, f[6]) else vm.code.get(target) orelse &.{};
            const input = try bytesOf(a, f[5]);
            const caller = try addressOf(f[2]);
            const value = try number(u256, f[4]);
            const gas = try number(i64, f[1]);
            // Staged state is not part of the transaction's journal.
            if (staged) vm.journal.clearRetainingCapacity();
            staged = false;
            const start = std.Io.Clock.awake.now(io);
            const r = try vm.execute(code, gas, caller, target, value, input);
            spent += @intCast(start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds);
            if (out) |w| try w.print("{d} {x} {s}\n", .{ @intFromBool(r.success), r.gas_left, try hexOf(a, r.output) });
        } else if (std.mem.eql(u8, kind, "frame")) {
            if (f.len != 5) return error.InvalidFrame;
            try frames.append(a, .{
                .mode = std.enums.fromInt(tx_runner.FrameMode, try number(u8, f[1])) orelse return error.InvalidFrame,
                .target = try addressOf(f[2]),
                .gas_limit = try number(u64, f[3]),
                .data = try bytesOf(a, f[4]),
            });
        } else if (std.mem.eql(u8, kind, "noncekey")) {
            if (f.len != 2) return error.InvalidKey;
            nonce_key = try number(u192, f[1]);
        } else if (std.mem.eql(u8, kind, "access")) {
            const keys = try a.alloc(u256, f.len - 2);
            for (keys, f[2..]) |*k, text_| k.* = try number(u256, text_);
            try access.append(a, .{ .address = try addressOf(f[1]), .storage_keys = keys });
        } else if (std.mem.eql(u8, kind, "auth")) {
            try auths.append(a, .{ .chain_id = try number(u64, f[1]), .address = try addressOf(f[2]), .nonce = try number(u64, f[3]), .v = try number(u64, f[4]), .r = try word(f[5]), .s = try word(f[6]) });
        } else if (std.mem.eql(u8, kind, "txn") or std.mem.eql(u8, kind, "sim") or std.mem.eql(u8, kind, "simfree")) {
            const tip = try optional(u256, f[7]);
            const price = try number(u256, f[6]);
            spent += try chain.transact(a, io, .{
                .tx_type = try number(u8, f[1]),
                .from = try addressOf(f[2]),
                .to = if (std.mem.eql(u8, f[3], "-")) null else try addressOf(f[3]),
                .nonce = try optional(u64, f[4]),
                .gas_limit = try number(u64, f[5]),
                .gas_price = if (tip == null) price else 0,
                .max_fee_per_gas = if (tip == null) null else price,
                .max_priority_fee_per_gas = tip orelse 0,
                .value = try number(u256, f[8]),
                .max_fee_per_blob_gas = try optional(u256, f[9]),
                .input = try bytesOf(a, f[10]),
                .frames = frames.items,
                .nonce_key = nonce_key,
                .access_list = access.items,
                .authorizations = auths.items,
                .blob_hashes = blobs,
                .disable_balance_check = std.mem.eql(u8, kind, "simfree"),
            }, !std.mem.eql(u8, kind, "txn"), out);
            frames = .empty;
            nonce_key = 0;
            access = .empty;
            auths = .empty;
        } else if (std.mem.eql(u8, kind, "system")) {
            spent += try chain.systemCall(a, io, try addressOf(f[1]), try bytesOf(a, f[2]), out);
        } else if (std.mem.eql(u8, kind, "withdraw")) {
            chain.used = true;
            const batch = try a.alloc(tx_runner.Withdrawal, f.len / 2);
            for (batch, 0..) |*w, i| w.* = .{ .address = try addressOf(f[1 + 2 * i]), .amount_wei = try number(u256, f[2 + 2 * i]) };
            const start = std.Io.Clock.awake.now(io);
            const outcome = tx_runner.applyWithdrawals(&chain.db, batch);
            spent += @intCast(start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds);
            outcome catch |err| if (out) |w| try w.print("rejected {s}\n", .{@errorName(err)});
        } else if (std.mem.eql(u8, kind, "bpo")) {
            const Schedule = @TypeOf(@as(evm.Eips, undefined).blob_schedule_override);
            schedule = switch (try number(u8, f[1])) {
                0 => null,
                1 => @typeInfo(Schedule).optional.child.BPO1,
                2 => @typeInfo(Schedule).optional.child.BPO2,
                else => return error.UnknownDirective,
            };
        } else if (std.mem.eql(u8, kind, "excess")) {
            const eips = evm.Eips{ .hardfork = chain.fork, .blob_schedule_override = schedule };
            const next = eips.excess_blob_gas(try number(u64, f[1]), try number(u64, f[2]), try number(u256, f[3]));
            if (out) |w| try w.print("excess {x} {x}\n", .{ next, eips.blob_gas_price_wide(next) });
        } else if (std.mem.eql(u8, kind, "rlp")) {
            const w = out orelse continue;
            try w.writeAll("rlp ");
            const decoded = primitives.Rlp.decode(a, try bytesOf(a, f[1]), false);
            if (decoded) |d| try printItem(a, w, d.data) else |err| try w.writeAll(@errorName(err));
            try w.writeAll("\n");
        } else if (std.mem.eql(u8, kind, "prove")) {
            const w = out orelse continue;
            var t = evm.trie.MerkleTrie.init(a);
            var i: usize = 2;
            while (i < f.len) : (i += 2) try t.put(try bytesOf(a, f[i]), try bytesOf(a, f[i + 1]));
            // An empty trie has no root here.
            const empty = [_]u8{0x80};
            var hash = t.root_hash() orelse keccak(&empty);
            try w.print("prove {x}", .{&hash});
            // The nodes come in no order: print them from the root down.
            const nodes = try t.prove(try bytesOf(a, f[1]));
            var node = find(nodes, &hash);
            while (node) |n| {
                try w.print(" {x}", .{n});
                node = null;
                for (nodes) |other| {
                    hash = keccak(other);
                    if (std.mem.indexOf(u8, n, &hash) != null) node = other;
                }
            }
            try w.writeAll("\n");
        } else if (std.mem.eql(u8, kind, "proof")) {
            const w = out orelse continue;
            var nodes = evm.trie.ProofNodes.init(a);
            for (f[4..]) |node| {
                const b = try bytesOf(a, node);
                try nodes.add_node(keccak(b), b);
            }
            const root = try number(u256, f[1]);
            var hash: [32]u8 = undefined;
            std.mem.writeInt(u256, &hash, root, .big);
            const value: ?[]const u8 = if (std.mem.eql(u8, f[3], "none")) null else try bytesOf(a, f[3]);
            if (nodes.verify(a, hash, try bytesOf(a, f[2]), value)) |yes| {
                try w.print("proof {}\n", .{yes});
            } else |err| try w.print("proof {s}\n", .{@errorName(err)});
        } else if (std.mem.eql(u8, kind, "root")) {
            chain.used = true;
            const root = try chain.db.get_state_root();
            if (out) |w| try w.print("root {x}\n", .{&root});
        } else if (std.mem.eql(u8, kind, "reset")) {
            chain.deinit();
            chain = .{ .gpa = backing, .db = evm.Database.init(backing) };
            frames = .empty;
            nonce_key = 0;
            access = .empty;
            auths = .empty;
            blobs = &.{};
            vm.deinit();
            vm = try MinimalEvm.init(backing);
            staged = true;
        } else if (std.mem.eql(u8, kind, "state")) {
            if (out) |w| if (chain.used) try chain.dump(a, w) else try dump(a, &vm, w);
        } else if (std.mem.eql(u8, kind, "fork")) {
            vm.setHardfork(std.enums.fromInt(Hardfork, try number(u8, f[1])) orelse return error.BadFork);
            chain.fork = vm.hardfork;
        } else if (std.mem.eql(u8, kind, "chain")) {
            vm.chain_id = try number(u64, f[1]);
            chain.info.chain_id = @intCast(vm.chain_id);
        } else if (std.mem.eql(u8, kind, "block")) {
            vm.block_number = try number(u64, f[1]);
            vm.block_timestamp = try number(u64, f[2]);
            vm.block_difficulty = try number(u256, f[3]);
            vm.block_prevrandao = try number(u256, f[4]);
            vm.block_coinbase = try addressOf(f[5]);
            vm.block_gas_limit = try number(u64, f[6]);
            vm.block_base_fee = try number(u256, f[7]);
            vm.blob_base_fee = try number(u256, f[8]);
            vm.slot_number = try number(u64, f[9]);
            chain.info.number = vm.block_number;
            chain.info.timestamp = vm.block_timestamp;
            chain.info.difficulty = vm.block_difficulty;
            chain.info.prev_randao = try word(f[4]);
            chain.info.coinbase = vm.block_coinbase;
            chain.info.gas_limit = vm.block_gas_limit;
            chain.info.base_fee = vm.block_base_fee;
            chain.info.blob_base_fee = vm.blob_base_fee;
            chain.info.slot_number = vm.slot_number;
        } else if (std.mem.eql(u8, kind, "tx")) {
            vm.setTransactionContext(try addressOf(f[1]), try number(u256, f[2]));
        } else if (std.mem.eql(u8, kind, "bhash")) {
            chain.info.block_hashes = try hashes(a, f);
            vm.setBlockHashes(chain.info.block_hashes);
        } else if (std.mem.eql(u8, kind, "blob")) {
            blobs = try hashes(a, f);
            vm.setBlobVersionedHashes(blobs);
        } else if (std.mem.eql(u8, kind, "reservoir")) {
            vm.state_gas_reservoir = try number(u64, f[1]);
            vm.state_gas_from_gas_left = 0;
        } else if (std.mem.eql(u8, kind, "acct")) {
            const address = try addressOf(f[1]);
            try vm.setBalance(address, try number(u256, f[2]));
            try vm.setNonce(address, try number(u64, f[3]));
            const code = try bytesOf(a, f[4]);
            if (code.len > 0) try vm.setCode(address, code);
            // Since EIP-161 a database holds no account without balance, nonce and code.
            const empty = code.len == 0 and try number(u256, f[2]) == 0 and try number(u64, f[3]) == 0;
            if (!empty or chain.fork.isBefore(.SPURIOUS_DRAGON)) try chain.db.set_account(address.bytes, .{ .balance = try number(u256, f[2]), .nonce = try number(u64, f[3]), .code_hash = if (code.len > 0) try chain.db.set_code(code) else @splat(0), .storage_root = @splat(0) });
            staged = true;
        } else if (std.mem.eql(u8, kind, "slot")) {
            try vm.setStorage(try addressOf(f[1]), try number(u256, f[2]), try number(u256, f[3]));
            try chain.db.set_storage((try addressOf(f[1])).bytes, try number(u256, f[2]), try number(u256, f[3]));
            staged = true;
        } else return error.UnknownDirective;
    }
    return spent;
}

fn run(io: std.Io, process_args: std.process.Args) !void {
    const gpa = std.heap.c_allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const args = try process_args.toSlice(arena.allocator());
    if (args.len < 3) return error.Usage;
    const text = try std.Io.Dir.cwd().readFileAlloc(io, args[2], arena.allocator(), .limited(1 << 30));
    var buffer: [65536]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buffer);
    const out = &stdout.interface;
    if (std.mem.eql(u8, args[1], "run")) {
        _ = try play(gpa, io, text, out);
    } else {
        const rounds = try std.fmt.parseInt(usize, args[3], 10);
        for (0..rounds) |i| try out.print("{s}{d}", .{ if (i == 0) "" else " ", try play(gpa, io, text, null) });
        try out.print("\n", .{});
    }
    try out.flush();
}
