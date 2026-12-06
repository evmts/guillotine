//! Archive Nitro traces. Fields consumed by the oracle stay separate from execution inputs.
const std = @import("std");
const evm = @import("evm");
const Address = @import("voltaire").Address;
const Json = std.json.Value;

pub const Workload = enum {
    native_transfer,
    stock_transfer,
    arbsys,
    amm_swap,

    pub fn bytes(self: Workload) []const u8 {
        return switch (self) {
            .native_transfer => @embedFile("fixtures/native-transfer.json"),
            .stock_transfer => @embedFile("fixtures/stock-transfer.json"),
            .arbsys => @embedFile("fixtures/arbsys.json"),
            .amm_swap => @embedFile("fixtures/amm-swap.json"),
        };
    }
};

pub fn field(obj: Json, key: []const u8) !Json {
    if (obj != .object) return error.ExpectedObject;
    return obj.object.get(key) orelse error.MissingField;
}

fn hex(comptime T: type, str: []const u8) !T {
    if (!std.mem.startsWith(u8, str, "0x")) return error.InvalidHex;
    return std.fmt.parseInt(T, str[2..], 16);
}

fn quantity(comptime T: type, obj: Json, key: []const u8) !T {
    const value = try field(obj, key);
    return switch (value) {
        .integer => |n| std.math.cast(T, n) orelse error.InvalidQuantity,
        .string => |str| try hex(T, str),
        else => error.InvalidQuantity,
    };
}

fn bytes(alloc: std.mem.Allocator, str: []const u8) ![]const u8 {
    if (!std.mem.startsWith(u8, str, "0x") or str.len % 2 != 0) return error.InvalidHex;
    const output = try alloc.alloc(u8, str.len / 2 - 1);
    errdefer alloc.free(output);
    return std.fmt.hexToBytes(output, str[2..]);
}

fn addr(str: []const u8) !Address {
    return Address.fromU256(try hex(u160, str));
}

pub const Fixture = struct {
    pre: Json,
    diff: Json,
    block: evm.BlockInfo,
    number: u64,
    sender: Address,
    to: Address,
    input: []const u8,
    value: u256,
    gas_limit: u64,
    gas_price: u256,
    envelope: []const u8,
    estimate: bool,
    output: []const u8,
    gas_used: u64,
    transfers: Json,

    /// All parsed fields and decoded byte strings share the caller's fixture arena.
    pub fn parse(alloc: std.mem.Allocator, workload: Workload) !Fixture {
        const doc = try std.json.parseFromSliceLeaky(Json, alloc, workload.bytes(), .{});
        const header = try field(doc, "header");
        const call = try field(doc, "call");
        const request = try field(doc, "request");
        const input = request.object.get("input") orelse request.object.get("data");
        return .{
            .pre = try field(doc, "prestate"),
            .diff = try field(doc, "diff"),
            .block = .{
                .chain_id = try quantity(u64, doc, "chainId"),
                .number = try quantity(u64, header, "l1BlockNumber"),
                .timestamp = try quantity(u64, header, "timestamp"),
                .gas_limit = try quantity(u64, header, "gasLimit"),
                .base_fee = try quantity(u64, header, "baseFeePerGas"),
                .coinbase = try addr((try field(header, "miner")).string),
                .difficulty = try quantity(u64, header, "difficulty"),
                .prev_randao = @splat(0),
            },
            .number = try quantity(u64, header, "number"),
            .sender = if (request.object.get("from")) |from| try addr(from.string) else Address.fromU256(0),
            .to = try addr((try field(request, "to")).string),
            .input = if (input) |v| try bytes(alloc, v.string) else &.{},
            .value = if (request.object.get("value")) |v| try hex(u256, v.string) else 0,
            .gas_limit = try quantity(u64, request, "gas"),
            .gas_price = if (request.object.get("gasPrice")) |v| try hex(u256, v.string) else 0,
            .envelope = try bytes(alloc, (doc.object.get("envelope") orelse try field(doc, "estimationEnvelope")).string),
            .estimate = !doc.object.contains("envelope"),
            .output = if (call.object.get("output")) |v| try bytes(alloc, v.string) else &.{},
            .gas_used = try quantity(u64, call, "gasUsed"),
            .transfers = try field(call, "afterEVMTransfers"),
        };
    }

    pub fn seed(self: Fixture, alloc: std.mem.Allocator, db: *evm.Database) !void {
        var entries = self.pre.object.iterator();
        while (entries.next()) |entry| {
            const address = try addr(entry.key_ptr.*);
            const row = entry.value_ptr.*;
            var account = evm.Account.zero();
            if (row.object.contains("balance")) account.balance = try quantity(u256, row, "balance");
            if (row.object.contains("nonce")) account.nonce = try quantity(u64, row, "nonce");
            if (row.object.get("code")) |code| account.code_hash = try db.set_code(try bytes(alloc, code.string));
            try db.set_account(address.bytes, account);
            if (row.object.get("storage")) |slots| {
                var iter = slots.object.iterator();
                while (iter.next()) |slot| {
                    try db.set_storage(address.bytes, try hex(u256, slot.key_ptr.*), try hex(u256, slot.value_ptr.string));
                }
            }
        }
    }

    /// Materialize Nitro's independent poststate, including reserve accounts omitted by prestateTracer.
    pub fn seedExpected(self: Fixture, alloc: std.mem.Allocator, db: *evm.Database) !void {
        try self.seed(alloc, db);
        const before = try field(self.diff, "pre");
        const after = try field(self.diff, "post");
        var removed = before.object.iterator();
        while (removed.next()) |entry| {
            const address = try addr(entry.key_ptr.*);
            if (!after.object.contains(entry.key_ptr.*)) {
                try db.delete_account(address.bytes);
                continue;
            }
            const slots = entry.value_ptr.object.get("storage") orelse continue;
            var old = slots.object.iterator();
            while (old.next()) |slot| try db.set_storage(address.bytes, try hex(u256, slot.key_ptr.*), 0);
        }
        var entries = after.object.iterator();
        while (entries.next()) |entry| {
            const address = try addr(entry.key_ptr.*);
            const row = entry.value_ptr.*;
            var account = (try db.get_account(address.bytes)) orelse evm.Account.zero();
            if (row.object.contains("balance")) account.balance = try quantity(u256, row, "balance");
            if (row.object.contains("nonce")) account.nonce = try quantity(u64, row, "nonce");
            if (row.object.get("code")) |code| account.code_hash = try db.set_code(try bytes(alloc, code.string));
            try db.set_account(address.bytes, account);
            if (row.object.get("storage")) |slots| {
                var writes = slots.object.iterator();
                while (writes.next()) |slot| {
                    try db.set_storage(address.bytes, try hex(u256, slot.key_ptr.*), try hex(u256, slot.value_ptr.string));
                }
            }
        }
        for (self.transfers.array.items) |item| {
            if (!std.mem.eql(u8, (try field(item, "purpose")).string, "feeCollection")) continue;
            const to = (try field(item, "to")).string;
            var lower: [42]u8 = undefined;
            if (to.len != lower.len) return error.InvalidAddress;
            if (after.object.get(std.ascii.lowerString(&lower, to))) |row| {
                if (row.object.contains("balance")) continue;
            }
            const address = try addr(to);
            var account = (try db.get_account(address.bytes)) orelse evm.Account.zero();
            account.balance += try quantity(u256, item, "value");
            try db.set_account(address.bytes, account);
        }
    }

    /// Check both directions so a write outside the oracle's touched set also fails parity.
    pub fn checkState(actual: *evm.Database, expected: *evm.Database) !void {
        for ([2]*evm.Database{ actual, expected }, [2]*evm.Database{ expected, actual }) |left, right| {
            var accounts = left.accounts.iterator();
            while (accounts.next()) |entry| {
                const rhs = (try right.get_account(entry.key_ptr.*)) orelse evm.Account.zero();
                const lhs = entry.value_ptr.*;
                if (lhs.balance != rhs.balance or lhs.nonce != rhs.nonce) return error.AccountMismatch;
                if (lhs.has_code() != rhs.has_code() or
                    (lhs.has_code() and !std.mem.eql(u8, &lhs.code_hash, &rhs.code_hash))) return error.CodeMismatch;
            }
            var slots = left.storage.iterator();
            while (slots.next()) |entry| {
                if (entry.value_ptr.* != try right.get_storage(entry.key_ptr.address, entry.key_ptr.key))
                    return error.StorageMismatch;
            }
        }
    }

    pub fn feeCredit(self: Fixture, address: Address) !u256 {
        var total: u256 = 0;
        for (self.transfers.array.items) |item| {
            if (!std.mem.eql(u8, (try field(item, "purpose")).string, "feeCollection")) continue;
            if (address.equals(try addr((try field(item, "to")).string))) total += try quantity(u256, item, "value");
        }
        return total;
    }
};
