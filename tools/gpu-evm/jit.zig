//! The compiled tier: contract code becomes Metal source, the source becomes a pipeline of the kernel
//! `exec_unit`, and the engine dispatches it for groups that call compiled code.
//!
//!     var compiler: Compiler = .init(allocator, dev, .osaka);
//!     const unit = try compiler.compile(&.{.{ .code = id, .bytes = code }});
//!     // unit.entries[0].jit goes into CodeRec.jit; 0 means that only the interpreter runs the code.
//!
//! A unit holds all contracts that call each other. A transaction that leaves the compiled subset ends its
//! group with GE_ST_RETRY_JIT, and the engine runs the group again on the interpreter.
const std = @import("std");
const types = @import("types.zig");
const device = @import("device.zig");
const now = @import("engine_pool.zig").now;
pub const source = @import("jit/unit.zig");

const Allocator = std.mem.Allocator;

/// CodeRec.jit holds the unit id above the number of the contract in its unit.
pub const unit_shift = 8;
pub const max_contracts = 255;
const max_units = std.math.maxInt(u16);

pub const Source = struct {
    /// CodeRec id.
    code: u32,
    bytes: []const u8,
    /// Functions to compile, all when empty. A call of another function leaves the compiled subset.
    selectors: []const u32 = &.{},
};

/// What became of a source.
pub const Entry = struct {
    code: u32,
    /// Belongs into CodeRec.jit. 0: only the interpreter runs the code.
    jit: u32 = 0,
    /// Why the code was not compiled.
    reason: ?[]const u8 = null,
    shape: source.Shape = .{},
};

pub const Stats = struct {
    /// Bytes of Metal source, headers included.
    source_bytes: usize = 0,
    /// Bytecode to source.
    emit_ns: u64 = 0,
    /// Source to library, then library to pipeline.
    library_ns: u64 = 0,
    pipeline_ns: u64 = 0,
};

pub const Unit = struct {
    id: u32,
    /// Kernel `exec_unit`. Null when nothing was compiled.
    pipeline: ?device.Pipeline = null,
    entries: []Entry,
    stats: Stats = .{},
    /// What the Metal compiler said when it failed.
    diagnostics: []const u8 = "",
    key: Key,
};

const Key = [32]u8;

pub const Options = struct {
    /// See build.zig. The generated code checks the assumption.
    speculate: bool = true,
};

pub const Compiler = struct {
    allocator: Allocator,
    dev: device.Device,
    fork: types.Fork,
    options: Options = .{},
    units: std.ArrayList(*Unit) = .empty,

    pub fn init(allocator: Allocator, dev: device.Device, fork: types.Fork) Compiler {
        return .{ .allocator = allocator, .dev = dev, .fork = fork };
    }

    /// Releases all units. No kernel may be running.
    pub fn deinit(self: *Compiler) void {
        for (self.units.items) |unit| self.release(unit);
        self.units.deinit(self.allocator);
        self.* = undefined;
    }

    fn release(self: *Compiler, unit: *Unit) void {
        if (unit.pipeline) |*pipeline| pipeline.deinit();
        self.allocator.free(unit.entries);
        self.allocator.free(unit.diagnostics);
        self.allocator.destroy(unit);
    }

    /// The unit with this id. Ids start at 1.
    pub fn find(self: *const Compiler, id: u32) ?*const Unit {
        return if (id == 0 or id > self.units.items.len) null else self.units.items[id - 1];
    }

    /// Compiles codes into one unit. The same codes and selectors give the same unit again. A code that
    /// cannot be compiled is reported in its entry and does not disturb the others.
    pub fn compile(self: *Compiler, sources: []const Source) !*const Unit {
        if (sources.len > max_contracts) return error.TooManyContracts;
        const key = keyOf(sources, self.options);
        for (self.units.items) |unit| {
            if (!std.mem.eql(u8, &unit.key, &key)) continue;
            for (unit.entries, sources) |*entry, item| entry.code = item.code;
            return unit;
        }
        if (self.units.items.len == max_units) return error.TooManyUnits;
        try self.units.ensureUnusedCapacity(self.allocator, 1);
        const entries = try self.allocator.alloc(Entry, sources.len);
        const unit = self.allocator.create(Unit) catch |err| {
            self.allocator.free(entries);
            return err;
        };
        unit.* = .{ .id = @intCast(self.units.items.len + 1), .entries = entries, .key = key };
        errdefer self.release(unit);
        var text: std.Io.Writer.Allocating = .init(self.allocator);
        defer text.deinit();
        const count = try self.emit(sources, unit, &text.writer);
        if (count > 0) try self.build(unit, text.written());
        self.units.appendAssumeCapacity(unit);
        return unit;
    }

    /// Writes the source of the unit and returns the number of contracts in it.
    fn emit(self: *Compiler, sources: []const Source, unit: *Unit, out: *std.Io.Writer) !u32 {
        const started = now();
        try source.begin(out);
        var count: u32 = 0;
        var has_calls = false;
        for (sources, unit.entries) |item, *entry| {
            entry.* = .{ .code = item.code };
            var part: std.Io.Writer.Allocating = .init(self.allocator);
            defer part.deinit();
            var buffer: [16]u8 = undefined;
            const name = try std.fmt.bufPrint(&buffer, "jc{d}", .{count});
            entry.shape = source.contract(self.allocator, &part.writer, item.bytes, name, .{
                .fork = self.fork,
                .speculate = self.options.speculate,
                .selectors = item.selectors,
            }) catch |err| {
                if (err == error.OutOfMemory) return err;
                entry.reason = @errorName(err);
                continue;
            };
            try out.writeAll(part.written());
            count += 1;
            if (entry.shape.calls != 0) has_calls = true;
            entry.jit = unit.id << unit_shift | count;
        }
        try source.finishWith(out, count, has_calls);
        unit.stats.emit_ns = now() - started;
        return count;
    }

    fn build(self: *Compiler, unit: *Unit, text: []const u8) !void {
        unit.stats.source_bytes = text.len;
        const started = now();
        var library = self.dev.compile(text) catch return self.refuse(unit, "the Metal compiler rejected the source");
        defer library.deinit();
        const compiled = now();
        unit.stats.library_ns = compiled - started;
        unit.pipeline = self.dev.pipeline(library, "exec_unit", &.{ @backingInt(self.fork), 0, unit.id }) catch {
            return self.refuse(unit, "the Metal compiler cannot build the pipeline");
        };
        unit.stats.pipeline_ns = now() - compiled;
    }

    fn refuse(self: *Compiler, unit: *Unit, reason: []const u8) !void {
        unit.diagnostics = try self.allocator.dupe(u8, self.dev.diagnostics());
        for (unit.entries) |*entry| {
            if (entry.jit == 0) continue;
            entry.jit = 0;
            entry.reason = reason;
        }
    }
};

fn keyOf(sources: []const Source, options: Options) Key {
    var hash: std.crypto.hash.Blake3 = .init(.{});
    hash.update(&.{@intFromBool(options.speculate)});
    for (sources) |item| {
        const sizes = [2]u64{ item.bytes.len, item.selectors.len };
        hash.update(std.mem.asBytes(&sizes));
        hash.update(item.bytes);
        hash.update(std.mem.sliceAsBytes(item.selectors));
    }
    var key: Key = undefined;
    hash.final(&key);
    return key;
}

test "equal sources have equal keys" {
    const a = keyOf(&.{.{ .code = 1, .bytes = &.{ 1, 2 } }}, .{});
    const b = keyOf(&.{.{ .code = 9, .bytes = &.{ 1, 2 } }}, .{});
    const c = keyOf(&.{ .{ .code = 1, .bytes = &.{1} }, .{ .code = 1, .bytes = &.{2} } }, .{});
    const d = keyOf(&.{.{ .code = 1, .bytes = &.{ 1, 2 }, .selectors = &.{7} }}, .{});
    try std.testing.expectEqual(a, b);
    try std.testing.expect(!std.mem.eql(u8, &a, &c) and !std.mem.eql(u8, &a, &d));
}

test {
    _ = @import("jit/op.zig");
    _ = @import("jit/code.zig");
    _ = @import("jit/eval.zig");
    _ = @import("jit/flow_test.zig");
    _ = @import("jit/order.zig");
    _ = @import("jit/range.zig");
    _ = @import("jit/ir.zig");
    _ = @import("jit/fold.zig");
    _ = @import("jit/print.zig");
}
