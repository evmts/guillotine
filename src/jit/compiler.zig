//! EVM bytecode to AArch64 compiler.
//!
//! Pipeline: split live code into basic blocks with stack bounds
//! (`analysis.zig`) -> emit native code, gas segments and the optional jump
//! table, patch branches (`codegen.zig`) -> map into executable memory.
//!
//! `assemble` runs the pipeline up to the machine code on any host. `compile`
//! also maps the code and exists only where it can run (`native_supported`).

const std = @import("std");
const builtin = @import("builtin");
const root = @import("root.zig");
const jit_mem = @import("jit_mem.zig");
const analysis = @import("analysis.zig");
const codegen = @import("codegen.zig");
const options_mod = @import("options.zig");

const JitContext = root.JitContext;
const ExitCode = root.ExitCode;

pub const max_code_size = analysis.max_code_size;
pub const Options = options_mod.Options;
pub const Fork = options_mod.Fork;

/// True when `compile` can produce native code on this target.
pub const native_supported = builtin.cpu.arch == .aarch64 and jit_mem.supported;

pub const EntryFn = *const fn (ctx: *JitContext) callconv(.c) u32;

pub const RunError = error{ InvalidContext, InvalidExitCode };

/// The checks around one execution of compiled code, shared by every way of
/// executing it (mapped native code, or an instruction-level simulator).
///
/// Fallback contract: when `run` returns `.fallback`, `gas_remaining`,
/// `stack_ptr`, `memory_len` and `memory_cost` hold their values from entry,
/// the output range is empty, and `exit_code` is `.fallback`. A run entered
/// with an empty stack and `memory_len == 0` (a whole call) is therefore
/// unobservable: the host re-executes the call in the interpreter from the
/// same context. A run entered with stack items or active memory may have
/// overwritten those items and the first `memory_len` bytes; such a host must
/// snapshot them itself. `memory_ptr` and `memory_cap` may have grown; bytes
/// past `memory_len` are zeroed again by the next expansion.
pub const RunGuard = struct {
    uses_keccak: bool,
    replay_exceptional_halts: bool,

    const Entry = struct {
        gas: i64,
        stack_ptr: [*]align(32) u256,
        memory_len: usize,
        memory_cost: u64,
    };

    fn validate(ctx: *const JitContext) RunError!void {
        const limit = @intFromPtr(ctx.stack_limit);
        const base = @intFromPtr(ctx.stack_base);
        const top = @intFromPtr(ctx.stack_ptr);
        if (base < limit or base - limit != root.stack_capacity * 32) return error.InvalidContext;
        if (top < limit or top > base or (top - limit) % 32 != 0) return error.InvalidContext;
        if (ctx.memory_len % 32 != 0 or ctx.memory_len > ctx.memory_cap or ctx.memory_len > ctx.memory_limit) {
            return error.InvalidContext;
        }
        if (ctx.memory_cost != root.helpers.memoryCost(ctx.memory_len / 32)) return error.InvalidContext;
        if (ctx.memory_cap > 0 and ctx.memory_ptr == null) return error.InvalidContext;
    }

    fn fallback(ctx: *JitContext, entry: Entry) ExitCode {
        ctx.gas_remaining = entry.gas;
        ctx.stack_ptr = entry.stack_ptr;
        ctx.memory_len = entry.memory_len;
        ctx.memory_cost = entry.memory_cost;
        ctx.output_offset = 0;
        ctx.output_len = 0;
        ctx.exit_code = @backingInt(ExitCode.fallback);
        return .fallback;
    }

    /// Validates `ctx`, runs `engine.enter(ctx)` (which returns the native
    /// function's result), and applies the fallback contract. The context
    /// must describe a 1024-slot stack, gas, memory, and calldata.
    pub fn run(self: RunGuard, ctx: *JitContext, engine: anytype) !ExitCode {
        try validate(ctx);
        const entry = Entry{
            .gas = ctx.gas_remaining,
            .stack_ptr = ctx.stack_ptr,
            .memory_len = ctx.memory_len,
            .memory_cost = ctx.memory_cost,
        };
        ctx.output_offset = 0;
        ctx.output_len = 0;
        if (ctx.gas_remaining < 0) {
            if (self.replay_exceptional_halts) return fallback(ctx, entry);
            ctx.gas_remaining = 0;
            ctx.exit_code = @backingInt(ExitCode.out_of_gas);
            return .out_of_gas;
        }
        if (self.uses_keccak and ctx.helpers.keccak256 == null) return fallback(ctx, entry);
        const rc: u32 = try engine.enter(ctx);
        const exit = std.enums.fromInt(ExitCode, rc) orelse return error.InvalidExitCode;
        if (exit == .fallback) return fallback(ctx, entry);
        if (self.replay_exceptional_halts and exit.isExceptional()) return fallback(ctx, entry);
        return exit;
    }
};

const NativeEngine = struct {
    entry: EntryFn,

    pub fn enter(self: NativeEngine, ctx: *JitContext) error{}!u32 {
        return self.entry(ctx);
    }
};

/// Native code mapped into executable memory.
pub const Program = struct {
    mem: jit_mem.ExecMemory,
    entry: EntryFn,
    uses_keccak: bool,
    /// Bytes of native code, excluding the jump table.
    native_len: usize,
    replay_exceptional_halts: bool = false,

    pub fn deinit(self: *Program) void {
        self.mem.deinit();
    }

    pub fn guard(self: *const Program) RunGuard {
        return .{ .uses_keccak = self.uses_keccak, .replay_exceptional_halts = self.replay_exceptional_halts };
    }

    /// Runs the program; see `RunGuard` for the context requirements and the
    /// fallback contract. Output bounds are valid for RETURN and REVERT.
    pub fn run(self: *const Program, ctx: *JitContext) RunError!ExitCode {
        return self.guard().run(ctx, NativeEngine{ .entry = self.entry });
    }
};

/// Position-independent machine code that is not mapped. Its first word is
/// the entry point of a `EntryFn`; it must be loaded at a 4 KiB boundary.
pub const Assembly = struct {
    /// Native code followed by the jump table, if any.
    words: []u32,
    /// Bytes of native code, excluding the jump table.
    native_len: usize,
    uses_keccak: bool,
    replay_exceptional_halts: bool,

    pub fn deinit(self: *Assembly, allocator: std.mem.Allocator) void {
        allocator.free(self.words);
        self.words = &.{};
    }

    pub fn bytes(self: *const Assembly) []const u8 {
        return std.mem.sliceAsBytes(self.words);
    }

    /// Bytes of the jump table: 0 unless the program has a dynamic jump.
    pub fn tableLen(self: *const Assembly) usize {
        return self.words.len * 4 - self.native_len;
    }

    pub fn guard(self: *const Assembly) RunGuard {
        return .{ .uses_keccak = self.uses_keccak, .replay_exceptional_halts = self.replay_exceptional_halts };
    }
};

pub const AssembleError = error{ OutOfMemory, ImmediateOutOfRange, UnsupportedOpcode, UnboundLabel };
pub const CompileError = AssembleError || jit_mem.Error;

const Built = struct { native_len: usize, uses_keccak: bool };

/// Analyzes `code` and fills `cg` with machine code. Returns null when the
/// code is ineligible.
fn build(code: []const u8, an: *analysis.Analysis, cg: *codegen.Codegen) AssembleError!?Built {
    if (code.len == 0 or code.len > max_code_size) return null;
    if (!try analysis.analyze(cg.allocator, code, cg.kinds, an)) return null;
    const native_len = cg.generate() catch |err| switch (err) {
        // Code whose native form outgrows a branch range, or a block that
        // needs more registers than exist, is left to the interpreter.
        error.BranchOutOfRange, error.OutOfRegisters => return null,
        error.ImmediateOutOfRange => return error.ImmediateOutOfRange,
        error.UnsupportedOpcode => return error.UnsupportedOpcode,
        error.UnboundLabel => return error.UnboundLabel,
        error.OutOfMemory => return error.OutOfMemory,
    };
    return .{ .native_len = native_len, .uses_keccak = an.uses_keccak };
}

/// Compiles `code` to AArch64 machine code on any host. Returns null when
/// the code is empty or larger than `max_code_size`, live code uses an
/// unsupported opcode, native code exceeds branch ranges, or a block runs
/// out of registers.
pub fn assemble(allocator: std.mem.Allocator, code: []const u8, options: Options) AssembleError!?Assembly {
    const kinds = analysis.kindTable(options);
    var an: analysis.Analysis = .{};
    defer an.deinit(allocator);
    var cg = codegen.Codegen.init(allocator, code, &kinds, &an, options.exp_byte_gas);
    defer cg.deinit();
    cg.count_budget = options.instruction_budget;
    const built = (try build(code, &an, &cg)) orelse return null;
    return .{
        .words = try cg.e.words.toOwnedSlice(allocator),
        .native_len = built.native_len,
        .uses_keccak = built.uses_keccak,
        .replay_exceptional_halts = options.replay_exceptional_halts,
    };
}

/// Compiles `code` and maps it for execution. Returns null when the target
/// has no native backend or `assemble` would return null.
pub fn compile(allocator: std.mem.Allocator, code: []const u8, options: Options) CompileError!?Program {
    if (comptime !native_supported) return null;
    const kinds = analysis.kindTable(options);
    var an: analysis.Analysis = .{};
    defer an.deinit(allocator);
    var cg = codegen.Codegen.init(allocator, code, &kinds, &an, options.exp_byte_gas);
    defer cg.deinit();
    cg.count_budget = options.instruction_budget;
    const built = (try build(code, &an, &cg)) orelse return null;

    var mem = try jit_mem.ExecMemory.create(cg.e.bytes());
    errdefer mem.deinit();
    return .{
        .mem = mem,
        .entry = @ptrFromInt(@intFromPtr(mem.ptr())),
        .uses_keccak = built.uses_keccak,
        .native_len = built.native_len,
        .replay_exceptional_halts = options.replay_exceptional_halts,
    };
}
