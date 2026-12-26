//! Batch files: a pre-state, a block and transactions as text, and receipts and a post-state as text. The
//! program tools/gpu-evm/revm runs the first and writes the second. The format is described in
//! revm/src/format.rs. A failing case in this form is a reproduction that needs none of this repository's code.

const std = @import("std");
const types = @import("../types.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

/// What a batch file asks for.
pub const Input = struct {
    fork: types.Fork,
    block: types.Block,
    accounts: []const types.Account,
    batches: []const []const types.Transaction,
};

/// What a program answers.
pub const Output = struct {
    /// Receipts of all batches, one after the other.
    receipts: []const types.Receipt,
    state: []const types.Account,
    /// Nanoseconds of every batch.
    ns: []const u64,
};

pub const ParseError = error{ BadBatchFile, OutOfMemory };

/// Writes an input file.
pub fn write(w: *Writer, input: Input) Writer.Error!void {
    try w.print("fork {t}\n", .{input.fork});
    for (input.accounts) |*account| {
        try w.print("account {x} {d} {x} ", .{ &account.address, account.nonce, account.balance });
        try bytes(w, account.code);
        try w.writeAll("\n");
        for (account.storage) |slot| try w.print("slot {x} {x}\n", .{ slot.key, slot.value });
    }
    const block = &input.block;
    try w.print("block {d} {d} {d} {x} {x} {x} {d} {x}\n", .{
        block.number,        block.timestamp,  block.gas_limit, block.base_fee,
        block.blob_base_fee, block.prevrandao, block.chain_id,  &block.coinbase,
    });
    for (block.hashes) |*hash| try w.print("hash {x}\n", .{hash});
    for (input.batches) |txs| {
        for (txs) |*tx| try transaction(w, tx);
        try w.writeAll("run\n");
    }
}

fn transaction(w: *Writer, tx: *const types.Transaction) Writer.Error!void {
    try w.print("tx {d} {x} ", .{ @backingInt(tx.kind), &tx.from });
    if (tx.to) |to| try w.print("{x}", .{&to}) else try w.writeAll("-");
    try w.print(" {d} {d} {x} {x} {x} ", .{ tx.nonce, tx.gas_limit, tx.max_fee, tx.priority_fee, tx.value });
    try bytes(w, tx.data);
    try w.writeAll("\n");
    for (tx.access_list) |entry| {
        try w.print("access {x}\n", .{&entry.address});
        for (entry.keys) |key| try w.print("key {x}\n", .{key});
    }
}

fn bytes(w: *Writer, data: []const u8) Writer.Error!void {
    if (data.len == 0) return w.writeAll("-");
    try w.print("{x}", .{data});
}

/// The fields of one line.
const Fields = struct {
    arena: Allocator,
    items: std.mem.TokenIterator(u8, .scalar),

    fn next(self: *Fields) ParseError![]const u8 {
        return self.items.next() orelse error.BadBatchFile;
    }

    fn decimal(self: *Fields, comptime T: type) ParseError!T {
        return std.fmt.parseInt(T, try self.next(), 10) catch error.BadBatchFile;
    }

    fn word(self: *Fields, comptime T: type) ParseError!T {
        return std.fmt.parseInt(T, try self.next(), 16) catch error.BadBatchFile;
    }

    fn data(self: *Fields) ParseError![]const u8 {
        return self.decode(try self.next());
    }

    fn decode(self: *Fields, text: []const u8) ParseError![]const u8 {
        if (std.mem.eql(u8, text, "-")) return &.{};
        const out = try self.arena.alloc(u8, text.len / 2);
        return std.fmt.hexToBytes(out, text) catch error.BadBatchFile;
    }

    fn array(self: *Fields, comptime size: usize) ParseError![size]u8 {
        const found = try self.data();
        return if (found.len == size) found[0..size].* else error.BadBatchFile;
    }

    fn address(self: *Fields) ParseError!?types.Address {
        const found = try self.data();
        if (found.len == 0) return null;
        return if (found.len == 20) found[0..20].* else error.BadBatchFile;
    }

    fn account(self: *Fields) ParseError!types.Account {
        return .{
            .address = try self.array(20),
            .nonce = try self.decimal(u64),
            .balance = try self.word(u256),
            .code = try self.data(),
        };
    }

    fn end(self: *Fields) ParseError!void {
        if (self.items.next() != null) return error.BadBatchFile;
    }
};

/// Accounts and slots in the order of a file.
const State = struct {
    arena: Allocator,
    accounts: std.ArrayList(types.Account) = .empty,
    slots: std.ArrayList(types.Slot) = .empty,

    fn open(self: *State, account: types.Account) !void {
        try self.close();
        try self.accounts.append(self.arena, account);
    }

    fn slot(self: *State, fields: *Fields) !void {
        if (self.accounts.items.len == 0) return error.BadBatchFile;
        const key = try fields.word(u256);
        try self.slots.append(self.arena, .{ .key = key, .value = try fields.word(u256) });
    }

    fn close(self: *State) !void {
        if (self.accounts.items.len == 0) return;
        self.accounts.items[self.accounts.items.len - 1].storage = try self.slots.toOwnedSlice(self.arena);
    }
};

const Lines = struct {
    arena: Allocator,
    lines: std.mem.TokenIterator(u8, .scalar),

    /// The next record and its fields, without comments and empty lines.
    fn next(self: *Lines) ?struct { []const u8, Fields } {
        while (self.lines.next()) |line| {
            var fields: Fields = .{ .arena = self.arena, .items = std.mem.tokenizeScalar(u8, line, ' ') };
            const record = fields.items.next() orelse continue;
            if (record[0] == '#') continue;
            return .{ record, fields };
        }
        return null;
    }
};

const InputRecord = enum { fork, account, slot, block, hash, tx, access, key, run };

/// Reads an input file. The result lives in `arena`.
pub fn parseInput(arena: Allocator, text: []const u8) ParseError!Input {
    var lines: Lines = .{ .arena = arena, .lines = std.mem.tokenizeScalar(u8, text, '\n') };
    var fork: ?types.Fork = null;
    var block: types.Block = .{};
    var state: State = .{ .arena = arena };
    var hashes: std.ArrayList(types.Hash) = .empty;
    var txs: std.ArrayList(types.Transaction) = .empty;
    var batches: std.ArrayList([]const types.Transaction) = .empty;
    while (lines.next()) |line| {
        const record, var fields = line;
        switch (std.meta.stringToEnum(InputRecord, record) orelse return error.BadBatchFile) {
            .fork => fork = std.meta.stringToEnum(types.Fork, try fields.next()) orelse return error.BadBatchFile,
            .account => try state.open(try fields.account()),
            .slot => try state.slot(&fields),
            .block => block = try parseBlock(&fields),
            .hash => try hashes.append(arena, try fields.array(32)),
            .tx => try txs.append(arena, try parseTransaction(&fields)),
            .access => {
                if (txs.items.len == 0) return error.BadBatchFile;
                const entry: types.Access = .{ .address = try fields.array(20) };
                const list = &txs.items[txs.items.len - 1].access_list;
                list.* = try std.mem.concat(arena, types.Access, &.{ list.*, &.{entry} });
            },
            .key => {
                if (txs.items.len == 0) return error.BadBatchFile;
                const tx = &txs.items[txs.items.len - 1];
                if (tx.access_list.len == 0) return error.BadBatchFile;
                const list = try arena.dupe(types.Access, tx.access_list);
                const entry = &list[list.len - 1];
                entry.keys = try std.mem.concat(arena, u256, &.{ entry.keys, &.{try fields.word(u256)} });
                tx.access_list = list;
            },
            .run => try batches.append(arena, try txs.toOwnedSlice(arena)),
        }
        try fields.end();
    }
    if (txs.items.len > 0) return error.BadBatchFile;
    try state.close();
    block.hashes = hashes.items;
    return .{
        .fork = fork orelse return error.BadBatchFile,
        .block = block,
        .accounts = state.accounts.items,
        .batches = batches.items,
    };
}

fn parseBlock(fields: *Fields) ParseError!types.Block {
    return .{
        .number = try fields.decimal(u64),
        .timestamp = try fields.decimal(u64),
        .gas_limit = try fields.decimal(u64),
        .base_fee = try fields.word(u128),
        .blob_base_fee = try fields.word(u128),
        .prevrandao = try fields.word(u256),
        .chain_id = try fields.decimal(u64),
        .coinbase = try fields.array(20),
    };
}

fn parseTransaction(fields: *Fields) ParseError!types.Transaction {
    return .{
        .kind = std.enums.fromInt(types.Kind, try fields.decimal(u8)) orelse return error.BadBatchFile,
        .from = try fields.array(20),
        .to = try fields.address(),
        .nonce = try fields.decimal(u64),
        .gas_limit = try fields.decimal(u64),
        .max_fee = try fields.word(u256),
        .priority_fee = try fields.word(u256),
        .value = try fields.word(u256),
        .data = try fields.data(),
    };
}

const OutputRecord = enum { receipt, log, ran, account, slot };

/// Reads an output file. The result lives in `arena`.
pub fn parseOutput(arena: Allocator, text: []const u8) ParseError!Output {
    var lines: Lines = .{ .arena = arena, .lines = std.mem.tokenizeScalar(u8, text, '\n') };
    var state: State = .{ .arena = arena };
    var receipts: std.ArrayList(types.Receipt) = .empty;
    var logs: std.ArrayList(types.Log) = .empty;
    var times: std.ArrayList(u64) = .empty;
    while (lines.next()) |line| {
        const record, var fields = line;
        const kind = std.meta.stringToEnum(OutputRecord, record) orelse return error.BadBatchFile;
        if (kind != .log and receipts.items.len > 0 and logs.items.len > 0) {
            receipts.items[receipts.items.len - 1].logs = try logs.toOwnedSlice(arena);
        }
        switch (kind) {
            .receipt => try receipts.append(arena, .{
                .status = @fromBackingInt(try fields.decimal(u32)),
                .gas_used = try fields.decimal(u64),
                .gas_refund = try fields.decimal(u64),
                .created = try fields.address(),
                .output = try fields.data(),
            }),
            .log => {
                if (receipts.items.len == 0) return error.BadBatchFile;
                const address = try fields.array(20);
                const data = try fields.data();
                var topics: std.ArrayList(u256) = .empty;
                while (fields.items.peek() != null) try topics.append(arena, try fields.word(u256));
                try logs.append(arena, .{ .address = address, .data = data, .topics = topics.items });
            },
            .ran => {
                _ = try fields.decimal(u64);
                _ = try fields.decimal(u64);
                try times.append(arena, try fields.decimal(u64));
            },
            .account => try state.open(try fields.account()),
            .slot => try state.slot(&fields),
        }
        try fields.end();
    }
    try state.close();
    return .{ .receipts = receipts.items, .state = state.accounts.items, .ns = times.items };
}
