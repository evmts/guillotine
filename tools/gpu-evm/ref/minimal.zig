//! MinimalEvm (src/tracer/minimal_evm.zig) as an oracle: the repository's second interpreter. It executes one
//! opcode after the other and shares neither dispatch nor gas accounting nor journal with the EVM itself.
//!
//! MinimalEvm runs messages. The transaction envelope is in this file, written from the specifications and on
//! purpose not on top of `tx_runner`.
//!
//! Limits: receipts have no logs, because MinimalEvm keeps none. `load` refuses a state with delegated accounts
//! (EIP-7702), because MinimalEvm would run the designator as code, and a state with a balance of 2^255 or more,
//! because MinimalEvm wraps where the other executors let a transfer fail. A CREATE at an address that only holds
//! storage is not refused (EIP-7610), except for creation transactions.

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const api = @import("api.zig");
const config = @import("config.zig");
const convert = @import("convert.zig");

const Allocator = std.mem.Allocator;
const Address = primitives.Address;
const Vm = evm.MinimalEvm;
const Reader = @typeInfo(@FieldType(Vm, "state_reader")).optional.child;
const FramePointer = std.meta.Elem(@FieldType(@FieldType(Vm, "frames"), "items"));

/// MinimalEvm recurses for every call depth. The pages of this stack are only used when a call goes deep.
const stack_size = 512 * 1024 * 1024;

const Entry = struct {
    nonce: u64 = 0,
    balance: u256 = 0,
    code: []const u8 = &.{},
    storage: std.AutoHashMapUnmanaged(u256, u256) = .empty,

    fn isEmpty(self: *const Entry) bool {
        return self.nonce == 0 and self.balance == 0 and self.code.len == 0;
    }
};

/// The state between transactions. Everything lives in the arena until the next load.
const State = struct {
    arena: std.heap.ArenaAllocator,
    accounts: std.AutoHashMapUnmanaged([20]u8, Entry) = .empty,

    fn put(self: *State, source: *const api.Account) !void {
        const arena = self.arena.allocator();
        const account = try self.entry(source.address);
        account.* = .{
            .nonce = source.nonce,
            .balance = api.int(source.balance),
            .code = try arena.dupe(u8, source.code.get()),
        };
        for (api.slice(api.Slot, source.slots, source.slot_count)) |slot| {
            try account.storage.put(arena, api.int(slot.key), api.int(slot.value));
        }
    }

    fn entry(self: *State, address: [20]u8) !*Entry {
        const found = try self.accounts.getOrPut(self.arena.allocator(), address);
        if (!found.found_existing) found.value_ptr.* = .{};
        return found.value_ptr;
    }

    fn get(self: *const State, address: [20]u8) Entry {
        return self.accounts.get(address) orelse .{};
    }

    /// Takes over what a transaction wrote, then deletes the contracts that it created and destroyed
    /// (EIP-6780).
    fn apply(self: *State, vm: *Vm) !void {
        const arena = self.arena.allocator();
        var balances = vm.balances.iterator();
        while (balances.next()) |item| (try self.entry(item.key_ptr.bytes)).balance = item.value_ptr.*;
        var nonces = vm.nonces.iterator();
        while (nonces.next()) |item| (try self.entry(item.key_ptr.bytes)).nonce = item.value_ptr.*;
        var codes = vm.code.iterator();
        while (codes.next()) |item| {
            (try self.entry(item.key_ptr.bytes)).code = try arena.dupe(u8, item.value_ptr.*);
        }
        var slots = vm.storage.iterator();
        while (slots.next()) |item| {
            const account = try self.entry(item.key_ptr.address.bytes);
            try account.storage.put(arena, item.key_ptr.slot, item.value_ptr.*);
        }
        var destroyed = vm.selfdestructed_accounts.keyIterator();
        while (destroyed.next()) |address| {
            if (vm.created_accounts.contains(address.*)) _ = self.accounts.remove(address.bytes);
        }
    }

    fn reader(self: *State) Reader {
        return .{ .ptr = self, .vtable = &.{
            .get_balance = readBalance,
            .get_nonce = readNonce,
            .get_code = readCode,
            .get_storage = readStorage,
            .account_exists = exists,
        } };
    }

    fn of(ptr: *anyopaque) *State {
        return @ptrCast(@alignCast(ptr));
    }
    fn readBalance(ptr: *anyopaque, address: Address) u256 {
        return of(ptr).get(address.bytes).balance;
    }
    fn readNonce(ptr: *anyopaque, address: Address) u64 {
        return of(ptr).get(address.bytes).nonce;
    }
    fn readCode(ptr: *anyopaque, address: Address) []const u8 {
        return of(ptr).get(address.bytes).code;
    }
    fn readStorage(ptr: *anyopaque, address: Address, slot: u256) u256 {
        return of(ptr).get(address.bytes).storage.get(slot) orelse 0;
    }
    fn exists(ptr: *anyopaque, address: Address) bool {
        return !of(ptr).get(address.bytes).isEmpty();
    }
};

/// What validation found out about a transaction.
const Verdict = union(enum) { refused: api.Status, terms: Terms };

/// Price per gas, the part of it that the coinbase gets, gas before the first opcode and least gas (EIP-7623).
const Terms = struct { price: u256, tip: u256, intrinsic: u64, floor: u64 };

/// How the message of a transaction ended.
const Message = struct { status: api.Status, gas_left: u64 = 0, output: []const u8 = &.{}, created: ?[20]u8 = null };

pub fn Minimal(comptime fork: api.Fork) type {
    return struct {
        const Self = @This();
        const gpa = std.heap.smp_allocator;

        state: State,
        flags: u32,
        /// Owns what the last call returned.
        results: std.heap.ArenaAllocator,
        /// Memory of the current transaction.
        scratch: std.heap.ArenaAllocator,

        pub fn create(settings: *const api.Config) !*Self {
            const self = try gpa.create(Self);
            self.* = .{
                .state = .{ .arena = .init(gpa) },
                .flags = settings.flags,
                .results = .init(gpa),
                .scratch = .init(gpa),
            };
            return self;
        }

        pub fn destroy(self: *Self) void {
            self.state.arena.deinit();
            self.results.deinit();
            self.scratch.deinit();
            gpa.destroy(self);
        }

        pub fn load(self: *Self, accounts: []const api.Account) !void {
            for (accounts) |*account| {
                if (fork != .cancun and isDesignator(account.code.get())) return error.DelegationUnsupported;
                if (account.balance[3] >> 63 != 0) return error.BalanceUnsupported;
            }
            self.state.accounts = .empty;
            _ = self.state.arena.reset(.retain_capacity);
            for (accounts) |*account| try self.state.put(account);
        }

        pub fn execute(self: *Self, batch: *const api.Batch, out: *api.Outcome) !void {
            var job: Job = .{ .self = self, .batch = batch, .out = out };
            const thread = try std.Thread.spawn(.{ .stack_size = stack_size }, Job.run, .{&job});
            thread.join();
            return job.result;
        }

        const Job = struct {
            self: *Self,
            batch: *const api.Batch,
            out: *api.Outcome,
            result: anyerror!void = {},

            fn run(job: *Job) void {
                job.result = job.self.sequence(job.batch, job.out);
            }
        };

        fn sequence(self: *Self, batch: *const api.Batch, out: *api.Outcome) !void {
            _ = self.results.reset(.retain_capacity);
            const arena = self.results.allocator();
            const txs = api.slice(api.Transaction, batch.transactions, batch.count);
            const endings = try arena.alloc(convert.Ending, txs.len);
            var clock = config.Clock.start();
            for (txs, endings) |*tx, *ending| {
                _ = self.scratch.reset(.retain_capacity);
                ending.* = switch (self.validate(&batch.block, tx)) {
                    .refused => |status| .{ .status = status },
                    .terms => |terms| try self.run(arena, &batch.block, tx, terms),
                };
            }
            out.* = .{
                .stats = .{ .ns = clock.stop(), .gas = convert.totalGas(endings), .threads = 1, .executions = txs.len },
                .receipts = (try convert.receipts(arena, endings)).ptr,
            };
        }

        /// The checks in the order that ref.zig documents.
        fn validate(self: *Self, block: *const api.Block, tx: *const api.Transaction) Verdict {
            const max_fee = api.int(tx.max_fee);
            const base_fee = api.int(block.base_fee);
            const dynamic = tx.kind == @backingInt(api.TransactionKind.dynamic_fee);
            const priority = api.int(tx.priority_fee);
            if (tx.kind > @backingInt(api.TransactionKind.dynamic_fee)) return .{ .refused = .unsupported_tx };
            if (tx.kind == 0 and tx.access_count > 0) return .{ .refused = .bad_type };
            if (fork == .osaka and tx.gas_limit > 1 << 24) return .{ .refused = .bad_gas_cap };
            if (tx.creates != 0 and tx.data.len > 49_152) return .{ .refused = .bad_initcode };
            if (tx.gas_limit > block.gas_limit) return .{ .refused = .bad_block_gas };
            if (dynamic and priority > max_fee) return .{ .refused = .bad_tip };
            if (max_fee < base_fee) return .{ .refused = .bad_fee };
            const gas = messageGas(tx);
            if (tx.gas_limit < @max(gas.intrinsic, gas.floor)) return .{ .refused = .bad_intrinsic };
            const sender = self.state.get(tx.from);
            if (sender.code.len > 0) return .{ .refused = .bad_sender };
            if (sender.nonce != tx.nonce) return .{ .refused = .bad_nonce };
            if (sender.nonce == std.math.maxInt(u64)) return .{ .refused = .bad_nonce_max };
            const most = @as(u512, tx.gas_limit) * max_fee + api.int(tx.value);
            if (sender.balance < most) return .{ .refused = .bad_balance };
            const tip = if (dynamic) @min(priority, max_fee - base_fee) else max_fee - base_fee;
            return .{ .terms = .{
                .price = base_fee + tip,
                .tip = tip,
                .intrinsic = gas.intrinsic,
                .floor = gas.floor,
            } };
        }

        /// Gas before the first opcode, and the least gas of the transaction.
        fn messageGas(tx: *const api.Transaction) struct { intrinsic: u64, floor: u64 } {
            var tokens: u64 = 0;
            for (tx.data.get()) |byte| tokens += if (byte == 0) 1 else 4;
            var gas: u64 = 21_000 + 4 * tokens;
            if (tx.creates != 0) gas += 32_000 + 2 * ((tx.data.len + 31) / 32);
            for (api.slice(api.Access, tx.accesses, tx.access_count)) |access| gas += 2400 + 1900 * access.key_count;
            return .{ .intrinsic = gas, .floor = if (fork == .cancun) 0 else 21_000 + 10 * tokens };
        }

        fn run(
            self: *Self,
            arena: Allocator,
            block: *const api.Block,
            tx: *const api.Transaction,
            terms: Terms,
        ) !convert.Ending {
            const scratch = self.scratch.allocator();
            const vm = try scratch.create(Vm);
            vm.* = try Vm.init(scratch);
            try self.prepare(vm, block, tx, terms.price);
            const gas = tx.gas_limit - terms.intrinsic;
            const message = if (tx.creates != 0) try self.creation(vm, tx, gas) else try calling(vm, tx, gas);
            const spent = tx.gas_limit - message.gas_left;
            const refund = if (message.status == .success) @min(vm.gas_refund, spent / 5) else 0;
            const used = @max(spent - refund, terms.floor);
            const from: Address = .{ .bytes = tx.from };
            const coinbase: Address = .{ .bytes = block.coinbase };
            try vm.setBalance(from, vm.get_balance(from) + terms.price * (tx.gas_limit - used));
            try vm.setBalance(coinbase, vm.get_balance(coinbase) + terms.tip * used);
            try self.state.apply(vm);
            return .{
                .status = message.status,
                .gas_used = used,
                .gas_refund = refund,
                .output = if (self.flags & api.flag_outputs != 0) try arena.dupe(u8, message.output) else &.{},
                .created = message.created,
            };
        }

        /// Sets the environment, buys the gas and warms what the transaction starts with.
        fn prepare(
            self: *Self,
            vm: *Vm,
            block: *const api.Block,
            tx: *const api.Transaction,
            price: u256,
        ) !void {
            const from: Address = .{ .bytes = tx.from };
            const coinbase: Address = .{ .bytes = block.coinbase };
            vm.setStateReader(self.state.reader());
            vm.setHardfork(config.hardfork(fork));
            vm.setBlockchainContext(
                block.chain_id,
                block.number,
                block.timestamp,
                0,
                api.int(block.prevrandao),
                coinbase,
                block.gas_limit,
                api.int(block.base_fee),
                api.int(block.blob_base_fee),
            );
            vm.setBlockHashes(api.slice([32]u8, block.hashes, block.hash_count));
            vm.setTransactionContext(from, price);
            try vm.setBalance(from, vm.get_balance(from) - price * tx.gas_limit);
            _ = try vm.access_address(from);
            _ = try vm.access_address(coinbase);
            if (tx.creates == 0) _ = try vm.access_address(.{ .bytes = tx.to });
            const last: u8 = if (fork == .cancun) 0x0a else 0x11;
            for (1..@as(usize, last) + 1) |number| {
                var address: Address = .{ .bytes = @splat(0) };
                address.bytes[19] = @intCast(number);
                _ = try vm.access_address(address);
            }
            if (fork == .osaka) _ = try vm.access_address(.{ .bytes = @as([18]u8, @splat(0)) ++ [2]u8{ 1, 0 } });
            for (api.slice(api.Access, tx.accesses, tx.access_count)) |access| {
                const address: Address = .{ .bytes = access.address };
                _ = try vm.access_address(address);
                for (api.slice(api.Word, access.keys, access.key_count)) |key| {
                    _ = try vm.access_storage_slot(address, api.int(key));
                }
            }
        }

        /// The message of a transaction with a recipient. The sender is `vm.origin`.
        fn calling(vm: *Vm, tx: *const api.Transaction, gas: u64) !Message {
            try vm.setNonce(vm.origin, tx.nonce + 1);
            vm.frames.allocatedSlice()[0] = no_frame;
            const result = try vm.call(.{
                .kind = .call,
                .target = .{ .bytes = tx.to },
                .value = api.int(tx.value),
                .input = tx.data.get(),
                .gas = gas,
            });
            const status: api.Status = if (result.success) .success else if (rootReverted(vm)) .revert else .halt;
            return .{ .status = status, .gas_left = result.gas_left, .output = result.output };
        }

        /// The message of a creation. `vm.create` counts the nonce up.
        fn creation(self: *Self, vm: *Vm, tx: *const api.Transaction, gas: u64) !Message {
            const place = self.state.get(createdBy(tx.from, tx.nonce));
            if (holdsStorage(&place)) {
                try vm.setNonce(vm.origin, tx.nonce + 1);
                return .{ .status = .halt };
            }
            vm.frames.allocatedSlice()[0] = no_frame;
            const result = try vm.create(.{ .value = api.int(tx.value), .init_code = tx.data.get(), .gas = gas });
            if (result.address) |address| {
                const code = vm.get_code(address);
                return .{ .status = .success, .gas_left = result.gas_left, .output = code, .created = address.bytes };
            }
            const status: api.Status = if (rootReverted(vm)) .revert else .halt;
            return .{ .status = status, .gas_left = result.gas_left, .output = result.output };
        }

        pub fn dump(self: *Self) ![]const api.Account {
            _ = self.results.reset(.retain_capacity);
            const arena = self.results.allocator();
            var out: std.ArrayList(api.Account) = .empty;
            var accounts = self.state.accounts.iterator();
            while (accounts.next()) |item| {
                const slots = try sortedSlots(arena, item.value_ptr);
                if (item.value_ptr.isEmpty() and slots.len == 0) continue;
                try out.append(arena, .{
                    .address = item.key_ptr.*,
                    .nonce = item.value_ptr.nonce,
                    .balance = api.word(item.value_ptr.balance),
                    .code = .from(item.value_ptr.code),
                    .slots = slots.ptr,
                    .slot_count = slots.len,
                });
            }
            std.mem.sort(api.Account, out.items, {}, accountBefore);
            return out.items;
        }
    };
}

const no_frame: FramePointer = @ptrFromInt(@alignOf(std.meta.Child(FramePointer)));

/// Whether the outermost frame ended with REVERT. MinimalEvm takes it off the stack before it returns, but its
/// memory stays until the transaction is over. A message without code has no frame.
fn rootReverted(vm: *Vm) bool {
    const root = vm.frames.allocatedSlice()[0];
    return root != no_frame and root.reverted;
}

fn isDesignator(code: []const u8) bool {
    return code.len == 23 and std.mem.startsWith(u8, code, &.{ 0xef, 0x01, 0x00 });
}

fn holdsStorage(account: *const Entry) bool {
    var values = account.storage.valueIterator();
    while (values.next()) |value| if (value.* != 0) return true;
    return false;
}

/// Address of a contract that a transaction creates: the hash of the RLP list of sender and nonce.
fn createdBy(sender: [20]u8, nonce: u64) [20]u8 {
    var list: [31]u8 = undefined;
    list[1] = 0x80 + 20;
    list[2..22].* = sender;
    var len: usize = 23;
    if (nonce >= 1 and nonce < 0x80) {
        list[22] = @intCast(nonce);
    } else {
        var big: [8]u8 = undefined;
        std.mem.writeInt(u64, &big, nonce, .big);
        const digits = big[@clz(nonce) / 8 ..];
        list[22] = 0x80 + @as(u8, @intCast(digits.len));
        @memcpy(list[23..][0..digits.len], digits);
        len += digits.len;
    }
    list[0] = 0xc0 + @as(u8, @intCast(len - 1));
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(list[0..len], &hash, .{});
    return hash[12..].*;
}

fn sortedSlots(arena: Allocator, account: *const Entry) ![]api.Slot {
    var keys: std.ArrayList(u256) = .empty;
    var storage = account.storage.iterator();
    while (storage.next()) |slot| if (slot.value_ptr.* != 0) try keys.append(arena, slot.key_ptr.*);
    std.mem.sort(u256, keys.items, {}, std.sort.asc(u256));
    const out = try arena.alloc(api.Slot, keys.items.len);
    for (out, keys.items) |*slot, key| {
        slot.* = .{ .key = api.word(key), .value = api.word(account.storage.get(key) orelse 0) };
    }
    return out;
}

fn accountBefore(_: void, a: api.Account, b: api.Account) bool {
    return std.mem.lessThan(u8, &a.address, &b.address);
}
