//! EVM bytecode to native code compiler, with an AArch64 and an x86-64
//! backend.
//!
//! Pipeline: split live code into basic blocks with stack bounds
//! (`analysis.zig`) -> emit native code, gas segments and the optional jump
//! table, patch branches (`codegen.zig` for AArch64, `x86_64_codegen.zig` for
//! x86-64) -> map into executable memory.
//!
//! `assemble` (AArch64) and `assembleX86_64` run the pipeline up to the
//! machine code on any host, so both backends are compiled and tested
//! everywhere. `compile` uses the backend of the target CPU, also maps the
//! code, and exists only where it can run (`native_supported`).

const std = @import("std");
const builtin = @import("builtin");
const root = @import("root.zig");
const jit_mem = @import("jit_mem.zig");
const analysis = @import("analysis.zig");
const template = @import("template.zig");
const codegen = @import("codegen.zig");
const x86_64_codegen = @import("x86_64_codegen.zig");
const options_mod = @import("options.zig");
const invariant = @import("invariant.zig");

const JitContext = root.JitContext;
const ExitCode = root.ExitCode;

pub const max_code_size = analysis.max_code_size;
pub const Options = options_mod.Options;
pub const Fork = options_mod.Fork;

/// True when `compile` can produce native code on this target.
pub const native_supported = switch (builtin.cpu.arch) {
    .aarch64, .x86_64 => jit_mem.supported,
    else => false,
};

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
///
/// Exceptional halt contract: when `run` returns an exceptional code,
/// `gas_remaining` is 0 and `stack_ptr` holds its value from entry. The
/// stack items below it and the memory contents are unspecified.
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
        // An exceptional halt discards the stack. Where native code stopped
        // inside a block depends on the backend, so the entry value is
        // restored: both backends then leave the same context.
        if (exit.isExceptional()) ctx.stack_ptr = entry.stack_ptr;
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
    uses_host: bool = true,
    uses_frame_env: bool = true,
    uses_tx_env: bool = true,
    env_mask: analysis.EnvMask = .{},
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

/// Position-independent AArch64 machine code that is not mapped. Its first word
/// is the entry point of an `EntryFn`; requires only 4-byte alignment (`ADR`).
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
        invariant.assert(self.native_len <= self.words.len * 4, "Assembly tableLen: native_len exceeds code");
        return self.words.len * 4 - self.native_len;
    }

    pub fn guard(self: *const Assembly) RunGuard {
        return .{ .uses_keccak = self.uses_keccak, .replay_exceptional_halts = self.replay_exceptional_halts };
    }
};

pub const AssembleError = error{ OutOfMemory, ImmediateOutOfRange, UnsupportedOpcode, UnboundLabel };
pub const CompileError = AssembleError || jit_mem.Error;

pub const Built = struct {
    native_len: usize,
    uses_keccak: bool,
    uses_host: bool,
    uses_frame_env: bool,
    uses_tx_env: bool,
    env_mask: analysis.EnvMask,
};

/// Unmapped machine code produced for the host CPU architecture, ready to be
/// copied into an `ExecPool` on the owning thread.
pub const NativeBytes = struct {
    code: []u8,
    built: Built,

    pub fn deinit(self: *NativeBytes, allocator: std.mem.Allocator) void {
        if (self.code.len != 0) allocator.free(self.code);
        self.code = &.{};
    }
};

/// Analyzes `code` and fills `cg` with machine code. Returns null when the
/// code is ineligible.
fn build(code: []const u8, an: *analysis.Analysis, cg: *codegen.Codegen) AssembleError!?Built {
    if (code.len == 0 or code.len > max_code_size) return null;
    if (!try analysis.analyzeWithParams(cg.allocator, code, cg.kinds, an, cg.param_pushes, true)) return null;
    const native_len = cg.generate() catch |err| switch (err) {
        // Code whose native form outgrows a branch range, or a block that
        // needs more registers than exist, is left to the interpreter.
        error.BranchOutOfRange, error.OutOfRegisters => return null,
        error.ImmediateOutOfRange => return error.ImmediateOutOfRange,
        error.UnsupportedOpcode => return error.UnsupportedOpcode,
        error.UnboundLabel => return error.UnboundLabel,
        error.OutOfMemory => return error.OutOfMemory,
    };
    return .{
        .native_len = native_len,
        .uses_keccak = an.uses_keccak,
        .uses_host = an.uses_host,
        .uses_frame_env = an.uses_frame_env,
        .uses_tx_env = an.uses_tx_env,
        .env_mask = an.env_mask,
    };
}

/// Compiles `code` to AArch64 machine code on any host. Returns null when
/// the code is empty or larger than `max_code_size`, live code uses an
/// unsupported opcode, native code exceeds branch ranges, or a block runs
/// out of registers.
pub fn assemble(allocator: std.mem.Allocator, code: []const u8, options: Options) AssembleError!?Assembly {
    const kinds = analysis.kindTable(options);
    return assembleWithKinds(allocator, code, options, &kinds);
}

pub fn assembleWithKinds(
    allocator: std.mem.Allocator,
    code: []const u8,
    options: Options,
    kinds: *const analysis.KindTable,
) AssembleError!?Assembly {
    var an: analysis.Analysis = .{ .call_scan = options.call_scan };
    defer an.deinit(allocator);
    var cg = codegen.Codegen.init(allocator, code, kinds, &an, options.exp_byte_gas);
    defer cg.deinit();
    cg.count_budget = options.instruction_budget;
    cg.inline_return = options.inline_return;
    cg.trampolines_nonnull = options.trampolines_nonnull;
    const built = (try build(code, &an, &cg)) orelse return null;
    return .{
        .words = try cg.e.words.toOwnedSlice(allocator),
        .native_len = built.native_len,
        .uses_keccak = built.uses_keccak,
        .replay_exceptional_halts = options.replay_exceptional_halts,
    };
}

/// Position-independent x86-64 (System V) machine code that is not mapped.
/// Its first byte is the entry point of a `EntryFn`.
pub const X86_64Assembly = struct {
    /// Native code followed by the jump table, if any.
    code: []u8,
    /// Bytes of native code, excluding the jump table.
    native_len: usize,
    uses_keccak: bool,
    replay_exceptional_halts: bool,

    pub fn deinit(self: *X86_64Assembly, allocator: std.mem.Allocator) void {
        allocator.free(self.code);
        self.code = &.{};
    }

    pub fn bytes(self: *const X86_64Assembly) []const u8 {
        return self.code;
    }

    /// Bytes of the jump table: 0 unless the program has a dynamic jump.
    pub fn tableLen(self: *const X86_64Assembly) usize {
        invariant.assert(self.native_len <= self.code.len, "X86_64Assembly tableLen: native_len exceeds code");
        return self.code.len - self.native_len;
    }

    pub fn guard(self: *const X86_64Assembly) RunGuard {
        return .{ .uses_keccak = self.uses_keccak, .replay_exceptional_halts = self.replay_exceptional_halts };
    }
};

/// Analyzes `code` and fills `cg` with x86-64 machine code. Returns null
/// when the code is ineligible.
fn buildX86_64(code: []const u8, an: *analysis.Analysis, cg: *x86_64_codegen.Codegen) AssembleError!?Built {
    if (code.len == 0 or code.len > max_code_size) return null;
    if (!try analysis.analyzeWithParams(cg.allocator, code, cg.kinds, an, cg.param_pushes, true)) return null;
    const native_len = cg.generate() catch |err| switch (err) {
        // Code whose native form outgrows a rel32 branch is left to the
        // interpreter.
        error.BranchOutOfRange => return null,
        error.UnsupportedOpcode => return error.UnsupportedOpcode,
        error.UnboundLabel => return error.UnboundLabel,
        error.OutOfMemory => return error.OutOfMemory,
    };
    return .{
        .native_len = native_len,
        .uses_keccak = an.uses_keccak,
        .uses_host = an.uses_host,
        .uses_frame_env = an.uses_frame_env,
        .uses_tx_env = an.uses_tx_env,
        .env_mask = an.env_mask,
    };
}

/// Compiles `code` to x86-64 machine code on any host. Returns null when
/// the code is empty or larger than `max_code_size`, or live code uses an
/// unsupported opcode.
pub fn assembleX86_64(allocator: std.mem.Allocator, code: []const u8, options: Options) AssembleError!?X86_64Assembly {
    const kinds = analysis.kindTable(options);
    return assembleX86_64WithKinds(allocator, code, options, &kinds);
}

pub fn assembleX86_64WithKinds(
    allocator: std.mem.Allocator,
    code: []const u8,
    options: Options,
    kinds: *const analysis.KindTable,
) AssembleError!?X86_64Assembly {
    return assembleX86_64WithFeatures(
        allocator,
        code,
        options,
        kinds,
        x86_64_codegen.host_has_movbe,
        x86_64_codegen.host_has_lzcnt,
    );
}

pub fn assembleX86_64WithFeatures(
    allocator: std.mem.Allocator,
    code: []const u8,
    options: Options,
    kinds: *const analysis.KindTable,
    use_movbe: bool,
    use_lzcnt: bool,
) AssembleError!?X86_64Assembly {
    var an: analysis.Analysis = .{ .call_scan = options.call_scan };
    defer an.deinit(allocator);
    var cg = x86_64_codegen.Codegen.init(allocator, code, kinds, &an, options.exp_byte_gas);
    defer cg.deinit();
    cg.count_budget = options.instruction_budget;
    cg.inline_return = options.inline_return;
    cg.inline_storage = options.inline_storage;
    cg.trampolines_nonnull = options.trampolines_nonnull;
    cg.use_movbe = use_movbe;
    cg.use_lzcnt = use_lzcnt;
    const built = (try buildX86_64(code, &an, &cg)) orelse return null;
    return .{
        .code = try cg.e.buf.toOwnedSlice(allocator),
        .native_len = built.native_len,
        .uses_keccak = built.uses_keccak,
        .replay_exceptional_halts = options.replay_exceptional_halts,
    };
}

/// Maps finished machine code and wraps it as a `Program`.
pub fn mapProgram(
    machine_code: []const u8,
    built: Built,
    options: Options,
    pool: ?*jit_mem.ExecPool,
) CompileError!Program {
    invariant.assert(built.native_len <= machine_code.len, "compiler mapProgram: native_len exceeds code");
    var mem = if (pool) |p| try p.create(machine_code) else try jit_mem.ExecMemory.create(machine_code);
    errdefer mem.deinit();
    invariant.assert(mem.code_len == machine_code.len, "compiler mapProgram: ExecMemory code_len mismatch");
    return .{
        .mem = mem,
        .entry = @ptrFromInt(@intFromPtr(mem.ptr())),
        .uses_keccak = built.uses_keccak,
        .uses_host = built.uses_host,
        .uses_frame_env = built.uses_frame_env,
        .uses_tx_env = built.uses_tx_env,
        .env_mask = built.env_mask,
        .native_len = built.native_len,
        .replay_exceptional_halts = options.replay_exceptional_halts,
    };
}

/// Compiles `code` for the host CPU architecture into a heap-owned byte buffer
/// using `scratch` for temporary allocations. Pure CPU work: safe to run on
/// background worker threads without touching executable memory mappings.
pub fn assembleNativeBytes(
    out_allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    code: []const u8,
    options: Options,
) AssembleError!?NativeBytes {
    return assembleTemplateNativeBytes(out_allocator, scratch, code, options, null, false);
}

/// Like `assembleNativeBytes`, compiling a parameterized shared template when
/// `is_template` is set and loading `PUSH32` immediates in `param_pushes` dynamically.
pub fn assembleTemplateNativeBytes(
    out_allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    code: []const u8,
    options: Options,
    param_pushes: ?*const template.ParamMask,
    is_template: bool,
) AssembleError!?NativeBytes {
    if (comptime !native_supported) return null;
    return switch (comptime builtin.cpu.arch) {
        .aarch64 => assembleNativeAarch64(out_allocator, scratch, code, options, param_pushes, is_template),
        .x86_64 => assembleNativeX86_64(out_allocator, scratch, code, options, param_pushes, is_template),
        else => null,
    };
}

fn assembleNativeAarch64(
    out_allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    code: []const u8,
    options: Options,
    param_pushes: ?*const template.ParamMask,
    is_template: bool,
) AssembleError!?NativeBytes {
    const kinds = analysis.kindTable(options);
    var an: analysis.Analysis = .{ .call_scan = options.call_scan };
    defer an.deinit(scratch);
    var cg = codegen.Codegen.init(scratch, code, &kinds, &an, options.exp_byte_gas);
    defer cg.deinit();
    cg.count_budget = options.instruction_budget;
    cg.inline_return = options.inline_return;
    cg.trampolines_nonnull = options.trampolines_nonnull;
    cg.param_pushes = param_pushes;
    cg.is_template = is_template;
    const built = (try build(code, &an, &cg)) orelse return null;
    return .{ .code = try out_allocator.dupe(u8, cg.e.bytes()), .built = built };
}

fn assembleNativeX86_64(
    out_allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    code: []const u8,
    options: Options,
    param_pushes: ?*const template.ParamMask,
    is_template: bool,
) AssembleError!?NativeBytes {
    const kinds = analysis.kindTable(options);
    var an: analysis.Analysis = .{ .call_scan = options.call_scan };
    defer an.deinit(scratch);
    var cg = x86_64_codegen.Codegen.init(scratch, code, &kinds, &an, options.exp_byte_gas);
    defer cg.deinit();
    cg.count_budget = options.instruction_budget;
    cg.inline_return = options.inline_return;
    cg.inline_storage = options.inline_storage;
    cg.trampolines_nonnull = options.trampolines_nonnull;
    cg.param_pushes = param_pushes;
    cg.is_template = is_template;
    const built = (try buildX86_64(code, &an, &cg)) orelse return null;
    return .{ .code = try out_allocator.dupe(u8, cg.e.bytes()), .built = built };
}

fn compileAarch64(
    allocator: std.mem.Allocator,
    code: []const u8,
    options: Options,
    kinds: *const analysis.KindTable,
    pool: ?*jit_mem.ExecPool,
    param_pushes: ?*const template.ParamMask,
    is_template: bool,
) CompileError!?Program {
    var an: analysis.Analysis = .{ .call_scan = options.call_scan };
    defer an.deinit(allocator);
    var cg = codegen.Codegen.init(allocator, code, kinds, &an, options.exp_byte_gas);
    defer cg.deinit();
    cg.count_budget = options.instruction_budget;
    cg.inline_return = options.inline_return;
    cg.trampolines_nonnull = options.trampolines_nonnull;
    cg.param_pushes = param_pushes;
    cg.is_template = is_template;
    const built = (try build(code, &an, &cg)) orelse return null;
    return try mapProgram(cg.e.bytes(), built, options, pool);
}

fn compileX86_64(
    allocator: std.mem.Allocator,
    code: []const u8,
    options: Options,
    kinds: *const analysis.KindTable,
    pool: ?*jit_mem.ExecPool,
    param_pushes: ?*const template.ParamMask,
    is_template: bool,
) CompileError!?Program {
    var an: analysis.Analysis = .{ .call_scan = options.call_scan };
    defer an.deinit(allocator);
    var cg = x86_64_codegen.Codegen.init(allocator, code, kinds, &an, options.exp_byte_gas);
    defer cg.deinit();
    cg.count_budget = options.instruction_budget;
    cg.inline_return = options.inline_return;
    cg.inline_storage = options.inline_storage;
    cg.trampolines_nonnull = options.trampolines_nonnull;
    cg.param_pushes = param_pushes;
    cg.is_template = is_template;
    const built = (try buildX86_64(code, &an, &cg)) orelse return null;
    return try mapProgram(cg.e.bytes(), built, options, pool);
}

/// Compiles `code` with the target CPU's backend and maps it for execution.
/// Returns null when the target has no native backend or the backend's
/// assembler would return null.
pub fn compile(allocator: std.mem.Allocator, code: []const u8, options: Options) CompileError!?Program {
    return compileInPool(allocator, code, options, null);
}

/// Compiles `code` and places its executable machine code into `pool` when provided.
pub fn compileInPool(
    allocator: std.mem.Allocator,
    code: []const u8,
    options: Options,
    pool: ?*jit_mem.ExecPool,
) CompileError!?Program {
    const kinds = analysis.kindTable(options);
    return compileInPoolWithKinds(allocator, code, options, &kinds, pool);
}

/// Like `compileInPool`, reusing a caller-cached `KindTable` for `options`.
pub fn compileInPoolWithKinds(
    allocator: std.mem.Allocator,
    code: []const u8,
    options: Options,
    kinds: *const analysis.KindTable,
    pool: ?*jit_mem.ExecPool,
) CompileError!?Program {
    return compileTemplateInPoolWithKinds(allocator, code, options, kinds, pool, null, false);
}

/// Like `compileInPoolWithKinds`, compiling a shared template that reads
/// `PUSH32` immediates in `param_pushes` from `ctx.code_ptr` and `CODESIZE`
/// from `ctx.code_len` when `is_template` is true.
pub fn compileTemplateInPoolWithKinds(
    allocator: std.mem.Allocator,
    code: []const u8,
    options: Options,
    kinds: *const analysis.KindTable,
    pool: ?*jit_mem.ExecPool,
    param_pushes: ?*const template.ParamMask,
    is_template: bool,
) CompileError!?Program {
    if (comptime !native_supported) return null;
    return switch (comptime builtin.cpu.arch) {
        .aarch64 => compileAarch64(allocator, code, options, kinds, pool, param_pushes, is_template),
        .x86_64 => compileX86_64(allocator, code, options, kinds, pool, param_pushes, is_template),
        else => null,
    };
}

test "block 0 loop header checks underflow and loads carried values on initial entry" {
    if (!native_supported) return;
    const allocator = std.testing.allocator;

    // 1. JUMPDEST, DUP1, PUSH0, MSTORE, PUSH0, PUSH0, JUMPI, PUSH1 32, PUSH0, RETURN
    // Block 0 is a loop header with carry=1, min_stack=1. Empty stack must underflow,
    // never reading host registers (x0 = &ctx) or returning memory.
    const leak_repro = [_]u8{ 0x5B, 0x80, 0x5F, 0x52, 0x5F, 0x5F, 0x57, 0x60, 0x20, 0x5F, 0xF3 };
    var p1 = (try compile(allocator, &leak_repro, .{})).?;
    defer p1.deinit();
    var f1: root.Frame = undefined;
    f1.init(100_000, &.{}, &root.default_helpers);
    defer f1.deinit();
    try std.testing.expectEqual(root.ExitCode.stack_underflow, p1.run(&f1.ctx));
    try std.testing.expectEqual(@as(usize, 0), f1.output().len);

    // 2. JUMPDEST, DUP3, PUSH0, PUSH0, JUMPI, STOP
    // Block 0 has carry=3, min_stack=3. Must underflow without writing past stack_base
    // into JitContext.
    const oob_repro = [_]u8{ 0x5B, 0x82, 0x5F, 0x5F, 0x57, 0x00 };
    var p2 = (try compile(allocator, &oob_repro, .{})).?;
    defer p2.deinit();
    var f2: root.Frame = undefined;
    f2.init(100_000, &.{}, &root.default_helpers);
    defer f2.deinit();
    const saved_base = f2.ctx.stack_base;
    const saved_helpers = f2.ctx.helpers;
    try std.testing.expectEqual(root.ExitCode.stack_underflow, p2.run(&f2.ctx));
    try std.testing.expectEqual(saved_base, f2.ctx.stack_base);
    try std.testing.expectEqual(saved_helpers, f2.ctx.helpers);

    // 3. Same program with 3 pre-pushed items must load them from memory via blockLabel(0).
    var f3: root.Frame = undefined;
    f3.init(100_000, &.{}, &root.default_helpers);
    defer f3.deinit();
    try f3.push(0x1111);
    try f3.push(0x2222);
    try f3.push(0x3333);
    try std.testing.expectEqual(root.ExitCode.stop, p2.run(&f3.ctx));
    try std.testing.expectEqual(@as(usize, 4), f3.stackItems().len);
    try std.testing.expectEqual(@as(u256, 0x1111), f3.stackItems()[0]);
    try std.testing.expectEqual(@as(u256, 0x3333), f3.stackItems()[1]);
}

test "stateful opcodes are fork-gated to invalid before their activating fork" {
    const allocator = std.testing.allocator;
    const berlin_stateful = blk: {
        var opts = Options.forFork(.berlin);
        opts.stateful = true;
        break :blk opts;
    };
    const kinds = analysis.kindTable(berlin_stateful);
    // BASEFEE (0x48) is London+, TLOAD/TSTORE (0x5C/0x5D) are Cancun+.
    try std.testing.expectEqual(analysis.Kind.invalid, kinds[0x48]);
    try std.testing.expectEqual(analysis.Kind.invalid, kinds[0x5C]);
    try std.testing.expectEqual(analysis.Kind.invalid, kinds[0x5D]);
    // CHAINID (0x46) is Istanbul+ so active on Berlin.
    try std.testing.expect(kinds[0x46] != .invalid);

    if (!native_supported) return;
    // Compiling BASEFEE on Berlin (stateful=true) must halt with invalid_opcode.
    var prog = (try compile(allocator, &.{0x48}, berlin_stateful)).?;
    defer prog.deinit();
    var frame: root.Frame = undefined;
    frame.init(100_000, &.{}, &root.default_helpers);
    defer frame.deinit();
    try std.testing.expectEqual(root.ExitCode.invalid_opcode, prog.run(&frame.ctx));
}

test "parameterized template compiles once and executes multiple clones with live PUSH32 and CODESIZE" {
    if (!native_supported) return;
    const allocator = std.testing.allocator;
    // PUSH32 imm0 (pc=0), PUSH32 imm1 (pc=33), ADD (pc=66), CODESIZE (pc=67), ADD (pc=68),
    // PUSH1 0, MSTORE, PUSH1 32, PUSH1 0, RETURN (total 77 bytes executable).
    const tail = [_]u8{ 0x01, 0x38, 0x01, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3 };
    var clone_a: [77]u8 = undefined;
    clone_a[0] = 0x7F;
    std.mem.writeInt(u256, clone_a[1..33], 0x0102030405060708_1112131415161718_2122232425262728_3132333435363738, .big);
    clone_a[33] = 0x7F;
    std.mem.writeInt(
        u256,
        clone_a[34..66],
        0x0000000000000000_0000000000000000_0000000000000000_0000000000001000,
        .big,
    );
    @memcpy(clone_a[66..], &tail);

    // Clone B has a different imm0 AND 3 extra unreachable padding bytes (different CODESIZE = 80).
    var clone_b: [80]u8 = undefined;
    @memcpy(clone_b[0..77], &clone_a);
    std.mem.writeInt(u256, clone_b[1..33], 0x0A0B0C0D0E0F1011_A1A2A3A4A5A6A7A8_B1B2B3B4B5B6B7B8_C1C2C3C4C5C6C7C8, .big);
    clone_b[77] = 0xAA;
    clone_b[78] = 0xBB;
    clone_b[79] = 0xCC;

    var mask: template.ParamMask = .{};
    try std.testing.expect(mask.insert(0));
    var opts: Options = .{};
    opts.stateful = true;
    const kinds = analysis.kindTable(opts);
    // Compile ONE template from clone_a with pc=0 parameterized and pc=33 constant-folded.
    var prog = (try compileTemplateInPoolWithKinds(allocator, &clone_a, opts, &kinds, null, &mask, true)).?;
    defer prog.deinit();

    var fa: root.Frame = undefined;
    fa.init(100_000, &.{}, &root.default_helpers);
    defer fa.deinit();
    fa.ctx.code_ptr = &clone_a;
    fa.ctx.code_len = clone_a.len;
    try std.testing.expectEqual(root.ExitCode.return_ok, prog.run(&fa.ctx));
    const got_a = std.mem.readInt(u256, fa.output()[0..32], .big);
    const exp_a: u256 = 0x0102030405060708_1112131415161718_2122232425262728_3132333435363738 +% 0x1000 +% 77;
    try std.testing.expectEqual(exp_a, got_a);

    var fb: root.Frame = undefined;
    fb.init(100_000, &.{}, &root.default_helpers);
    defer fb.deinit();
    fb.ctx.code_ptr = &clone_b;
    fb.ctx.code_len = clone_b.len;
    try std.testing.expectEqual(root.ExitCode.return_ok, prog.run(&fb.ctx));
    const got_b = std.mem.readInt(u256, fb.output()[0..32], .big);
    const exp_b: u256 = 0x0A0B0C0D0E0F1011_A1A2A3A4A5A6A7A8_B1B2B3B4B5B6B7B8_C1C2C3C4C5C6C7C8 +% 0x1000 +% 80;
    try std.testing.expectEqual(exp_b, got_b);
}
