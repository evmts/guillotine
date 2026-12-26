//! Compilation manager for the GPU JIT tier.
//!
//! - `.compiled`: eagerly compiles loaded contracts into a shared GPU unit on the first idle batch.
//! - `.interpreter`: keeps small/cold workloads on the interpreter with zero compile latency, and
//!   adaptively compiles active contracts once call volume crosses a hotness threshold.
//!
//! When no contract in a unit contains external call opcodes (`CALL`, `CALLCODE`, `DELEGATECALL`,
//! `STATICCALL`) and a contract is called with a small set of 4-byte selectors, it is specialized
//! to those selectors for smaller shaders and lower register pressure. If a later batch introduces
//! an unseen selector, the contract upgrades to full compilation (`selectors = &.{}`).
const std = @import("std");
const abi = @import("abi.zig");
const types = @import("types.zig");
const device = @import("device.zig");
const state = @import("state.zig");
const programs = @import("engine_programs.zig");
const jit = @import("jit.zig");

pub const Mode = enum { interpreter, compiled };

/// Adaptive hotness thresholds for `.interpreter` mode.
pub const hot_contract_calls: u32 = 128;
pub const hot_total_calls: u64 = 256;

/// Compiling large multi-contract units can block the first batch for minutes.
/// This heuristic bounds input size for automatic promotion, not compilation time.
fn allowsUnit(mode: Mode, bytes: u64) bool {
    return mode == .compiled or bytes <= 8 * 1024;
}
const max_filtered_selectors: usize = 16;

const CompileState = enum(u8) { none, filtered, full, failed };

const Record = struct {
    calls: u32 = 0,
    state: CompileState = .none,
    short_call: bool = false,
    many_selectors: bool = false,
    selector_count: u8 = 0,
    selectors: [max_filtered_selectors]u32 = @splat(0),

    fn addSelector(self: *Record, sel: u32) void {
        for (self.selectors[0..self.selector_count]) |existing| {
            if (existing == sel) return;
        }
        if (self.selector_count < max_filtered_selectors) {
            self.selectors[self.selector_count] = sel;
            self.selector_count += 1;
        } else {
            self.many_selectors = true;
        }
    }

    fn hasSelector(self: *const Record, sel: u32) bool {
        for (self.selectors[0..self.selector_count]) |existing| {
            if (existing == sel) return true;
        }
        return false;
    }
};

pub const Manager = struct {
    allocator: std.mem.Allocator,
    mode: Mode,
    compiler: jit.Compiler,
    /// Per-CodeRec tracking, indexed by CodeRec id. Cleared on `reset()`.
    records: std.ArrayList(Record) = .empty,
    /// Cumulative contract calls observed since `reset()`.
    total_calls: u64 = 0,
    /// `world.code.used.codes` as of the last check.
    checked_codes: u32 = 0,
    /// `known.list.items.len` as of the last check.
    checked_known: usize = 0,
    /// True when at least one compiled contract is currently selector-filtered.
    any_filtered: bool = false,
    /// True when at least one valid contract in `world.code` was not yet compiled.
    any_uncompiled: bool = false,
    /// True once the current set of contracts has been compiled or skipped.
    settled: bool = false,

    pub fn init(allocator: std.mem.Allocator, dev: device.Device, fork: types.Fork, mode: Mode) Manager {
        return .{
            .allocator = allocator,
            .mode = mode,
            .compiler = .init(allocator, dev, fork),
        };
    }

    pub fn deinit(self: *Manager) void {
        self.records.deinit(self.allocator);
        self.compiler.deinit();
        self.* = undefined;
    }

    /// Resets per-state tracking after `Engine.load()`. Compiled GPU units remain cached in `compiler`.
    pub fn reset(self: *Manager) void {
        self.records.clearRetainingCapacity();
        self.total_calls = 0;
        self.checked_codes = 0;
        self.checked_known = 0;
        self.any_filtered = false;
        self.any_uncompiled = false;
        self.settled = false;
    }

    /// Compiles or upgrades contracts when the device is idle. Steady-state batches exit in O(1).
    pub fn prepare(
        self: *Manager,
        world: *state.State,
        known: *programs.Programs,
        txs: []const abi.Tx,
        data: []const u8,
        all_plain_xfer: bool,
        uniform_min4: bool,
    ) !void {
        if (all_plain_xfer or world.code.used.codes <= 1) return;
        const codes_used = world.code.used.codes;
        const known_len = known.list.items.len;
        if (self.settled and codes_used == self.checked_codes and known_len == self.checked_known) {
            return;
        }

        try self.syncRecords(codes_used);

        // If already settled, only upgrade if a newly discovered program hits an uncompiled contract
        // or an unseen selector on a selector-filtered contract.
        if (self.settled) {
            var need_upgrade = false;
            if ((self.any_filtered or self.any_uncompiled) and known_len != self.checked_known) {
                const start = if (known_len < self.checked_known)
                    @min(programs.creation + 1, known_len)
                else
                    self.checked_known;
                for (known.list.items[start..known_len]) |prog| {
                    const acct = world.findAccount(prog.to) orelse continue;
                    const cid = acct.code & abi.code_mask;
                    if (cid == 0 or cid >= self.records.items.len) continue;
                    const rec = &self.records.items[cid];
                    if (rec.state == .none) {
                        rec.calls +|= 1;
                        need_upgrade = true;
                    } else if (rec.state == .filtered) {
                        const sel = std.mem.bigToNative(u32, prog.selector);
                        if (!rec.hasSelector(sel)) {
                            rec.many_selectors = true;
                            need_upgrade = true;
                        }
                    }
                }
            }
            self.checked_codes = codes_used;
            self.checked_known = known_len;
            if (!need_upgrade) return;
            try self.compileAll(world, known, codes_used);
            return;
        }

        // Scan the batch to count contract calls and collect observed selectors.
        var has_last = false;
        var last_to: abi.Addr = .{};
        var last_code: u32 = 0;
        var max_calls: u32 = 0;
        var batch_calls: u32 = 0;
        // When the encoder verified a common destination and a complete
        // selector, all calls update the same record and selector set.
        const uniform = uniform_min4 and txs.len != 0;
        const calls: u32 = if (uniform) @intCast(txs.len) else 1;
        for (if (uniform) txs[0..1] else txs) |*tx| {
            if (tx.flags & abi.tx_create != 0 or tx.data_len == 0) continue;
            const cid = if (has_last and addrEq(&tx.to, &last_to)) last_code else blk: {
                const acct = world.findAccount(tx.to);
                const found: u32 = if (acct) |a| (a.code & abi.code_mask) else 0;
                last_to = tx.to;
                last_code = found;
                has_last = true;
                break :blk found;
            };
            if (cid == 0 or cid >= self.records.items.len) continue;
            const rec = &self.records.items[cid];
            rec.calls +|= calls;
            self.total_calls +|= calls;
            batch_calls += calls;
            if (rec.calls > max_calls) max_calls = rec.calls;
            if (selectorOf(tx, data)) |sel| {
                rec.addSelector(sel);
            } else {
                rec.short_call = true;
            }
        }

        self.checked_codes = codes_used;
        self.checked_known = known_len;
        if (batch_calls == 0) return;
        if (self.mode == .interpreter and max_calls < hot_contract_calls and self.total_calls < hot_total_calls) {
            return;
        }
        try self.compileAll(world, known, codes_used);
    }

    fn syncRecords(self: *Manager, codes_used: u32) !void {
        if (self.records.items.len > codes_used) {
            self.records.shrinkRetainingCapacity(codes_used);
        } else if (self.records.items.len < codes_used) {
            const old = self.records.items.len;
            try self.records.resize(self.allocator, codes_used);
            @memset(self.records.items[old..], .{});
            self.settled = false;
        }
    }

    fn compileAll(self: *Manager, world: *state.State, known: *programs.Programs, codes_used: u32) !void {
        var any_calls = false;
        for (1..codes_used) |i| {
            const cid: u32 = @intCast(i);
            const rec = &self.records.items[cid];
            if (rec.state == .failed) continue;
            const code_rec = world.code.record(cid);
            if (code_rec.len == 0 or (code_rec.flags & abi.code_delegation) != 0) {
                rec.state = .failed;
                continue;
            }
            if (hasExternalCall(world.code.read(cid))) {
                any_calls = true;
                break;
            }
        }

        var cids: [jit.max_contracts]u32 = undefined;
        var count: usize = 0;
        var any_uncompiled = false;
        var code_bytes: u64 = 0;
        for (1..codes_used) |i| {
            const cid: u32 = @intCast(i);
            const rec = &self.records.items[cid];
            if (rec.state == .failed) continue;
            const code_rec = world.code.record(cid);
            if (code_rec.len == 0 or (code_rec.flags & abi.code_delegation) != 0) {
                rec.state = .failed;
                continue;
            }
            if (!any_calls and rec.state == .none and rec.calls == 0) {
                any_uncompiled = true;
                continue;
            }
            if (count == jit.max_contracts) {
                if (rec.state == .none) any_uncompiled = true;
                break;
            }
            code_bytes += code_rec.len;
            if (!allowsUnit(self.mode, code_bytes)) {
                // Keep any old units intact. New programs use the interpreter.
                self.settled = true;
                self.any_uncompiled = true;
                return;
            }
            cids[count] = cid;
            count += 1;
        }
        if (count == 0) {
            self.settled = true;
            self.any_filtered = false;
            self.any_uncompiled = any_uncompiled;
            return;
        }

        var sources: [jit.max_contracts]jit.Source = undefined;
        for (cids[0..count], sources[0..count]) |cid, *src| {
            const rec = &self.records.items[cid];
            const filter = !any_calls and
                rec.state != .full and
                rec.calls > 0 and
                !rec.short_call and
                !rec.many_selectors and
                rec.selector_count > 0;
            if (filter) {
                const sels = rec.selectors[0..rec.selector_count];
                std.sort.pdq(u32, sels, {}, std.sort.asc(u32));
                src.* = .{ .code = cid, .bytes = world.code.read(cid), .selectors = sels };
            } else {
                src.* = .{ .code = cid, .bytes = world.code.read(cid), .selectors = &.{} };
            }
        }

        const unit = self.compiler.compile(sources[0..count]) catch |err| {
            if (err == error.OutOfMemory) return err;
            for (cids[0..count]) |cid| {
                if (self.records.items[cid].state == .none) self.records.items[cid].state = .failed;
            }
            self.settled = true;
            self.any_uncompiled = any_uncompiled;
            return;
        };

        var any_filtered = false;
        for (unit.entries, sources[0..count]) |entry, src| {
            world.code.record(entry.code).jit = entry.jit;
            const rec = &self.records.items[entry.code];
            if (entry.jit == 0) {
                rec.state = .failed;
            } else if (src.selectors.len > 0) {
                rec.state = .filtered;
                any_filtered = true;
            } else {
                rec.state = .full;
            }
        }
        known.refresh(world);
        self.any_filtered = any_filtered;
        self.any_uncompiled = any_uncompiled;
        self.settled = true;
        self.checked_codes = codes_used;
        self.checked_known = known.list.items.len;
    }
};

fn addrEq(a: *const abi.Addr, b: *const abi.Addr) bool {
    return ((a.w[0] ^ b.w[0]) | (a.w[1] ^ b.w[1]) | (a.w[2] ^ b.w[2]) | (a.w[3] ^ b.w[3]) | (a.w[4] ^ b.w[4])) == 0;
}

/// Extracts the big-endian 4-byte EVM function selector from a non-creation transaction with >= 4 bytes
/// of calldata, reading directly from the calldata arena so it works for both `encode` and `encodeAbi`.
pub fn selectorOf(tx: *const abi.Tx, data: []const u8) ?u32 {
    if (tx.flags & abi.tx_create != 0 or tx.data_len < 4) return null;
    const off: usize = tx.data_off;
    if (off + 4 <= data.len) return std.mem.readInt(u32, data[off..][0..4], .big);
    return std.mem.bigToNative(u32, tx.reserved[0]);
}

/// True when `code` contains an external call opcode (`CALL`, `CALLCODE`, `DELEGATECALL`, `STATICCALL`)
/// outside `PUSH` immediate bytes.
pub fn hasExternalCall(code: []const u8) bool {
    var pc: usize = 0;
    while (pc < code.len) : (pc += 1) {
        const op = code[pc];
        switch (op) {
            0xf1, 0xf2, 0xf4, 0xfa => return true,
            0x60...0x7f => pc += op - 0x5f,
            else => {},
        }
    }
    return false;
}

test "hasExternalCall ignores call opcodes inside push data and catches real calls" {
    // PUSH4 0xf1f2f4fa STOP -> no real external call.
    const push_only = [_]u8{ 0x63, 0xf1, 0xf2, 0xf4, 0xfa, 0x00 };
    try std.testing.expect(!hasExternalCall(&push_only));
    // Truncated PUSH32 at end of bytecode stays safe.
    const truncated = [_]u8{ 0x7f, 0xf1, 0xf4 };
    try std.testing.expect(!hasExternalCall(&truncated));
    // Real CALL / CALLCODE / DELEGATECALL / STATICCALL outside PUSH data.
    for ([_]u8{ 0xf1, 0xf2, 0xf4, 0xfa }) |op| {
        const real = [_]u8{ 0x60, 0x00, op, 0x00 };
        try std.testing.expect(hasExternalCall(&real));
    }
}

test "selectorOf decodes big-endian 4-byte selectors from calldata and reserved fallback" {
    const data = [_]u8{ 0xa9, 0x05, 0x9c, 0xbb, 0x00, 0x01 };
    const tx: abi.Tx = .{ .from = .{}, .gas_limit = 100000, .data_off = 0, .data_len = 6, .reserved = .{ @bitCast(data[0..4].*), 0 } };
    try std.testing.expectEqual(@as(?u32, 0xa9059cbb), selectorOf(&tx, &data));
    // Fallback when data slice is empty still matches big-endian selector.
    try std.testing.expectEqual(@as(?u32, 0xa9059cbb), selectorOf(&tx, &.{}));
    // Short calldata and contract creations have no 4-byte selector.
    const short: abi.Tx = .{ .from = .{}, .gas_limit = 100000, .data_off = 0, .data_len = 3 };
    try std.testing.expectEqual(@as(?u32, null), selectorOf(&short, &data));
    const create: abi.Tx = .{ .from = .{}, .gas_limit = 100000, .flags = abi.tx_create, .data_off = 0, .data_len = 6 };
    try std.testing.expectEqual(@as(?u32, null), selectorOf(&create, &data));
}

test "the adaptive compilation limit is inclusive and does not cap eager compilation" {
    try std.testing.expect(allowsUnit(.interpreter, 8192));
    try std.testing.expect(!allowsUnit(.interpreter, 8193));
    try std.testing.expect(allowsUnit(.compiled, 8193));
}
