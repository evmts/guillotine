//! Guillotine native JIT: compiles hot EVM bytecode into AArch64 or x86-64
//! (System V) machine code.
//!
//! Scope: without `Options.stateful` the supported opcode set is pure
//! computation, memory, calldata reads, control flow, and RETURN/REVERT, so a
//! run changes nothing but its own `JitContext` (stack, memory, gas, output).
//! With `Options.stateful` every opcode compiles: storage, environment, logs,
//! calls and creates go through the host trampolines of
//! `host_trampolines.zig`.
//!
//! A host that gets a `null` program interprets the code. A host that gets
//! `ExitCode.fallback` from a pure program re-executes the call in the
//! interpreter; `RunGuard` in `compiler.zig` states exactly what the context
//! holds at that point. A stateful program cannot be replayed after a side
//! effect, so its host makes every trampoline complete or halt.
//!
//! Compiled code embeds its fork: the opcode set and the EXP byte gas come
//! from `Options` (`Options.forFork`), and `JitCache` keys on them.
//!
//! Everything here except `evm_bridge.zig` depends only on `std` and
//! `builtin`. `evm_bridge.zig` wires the JIT into `Evm` when
//! `EvmConfig.enable_jit` is set; it is compiled only as part of the EVM.

const std = @import("std");
const builtin = @import("builtin");

pub const jit_mem = @import("jit_mem.zig");
pub const arm64 = @import("arm64_emitter.zig");
pub const x86_64 = @import("x86_64_emitter.zig");
pub const options = @import("options.zig");
pub const analysis = @import("analysis.zig");
pub const vstack = @import("vstack.zig");
pub const lower = @import("lower.zig");
pub const fast_paths = @import("fast_paths.zig");
pub const ops = @import("ops.zig");
pub const arm64_fast = @import("arm64_fast.zig");
pub const codegen = @import("codegen.zig");
pub const x86_64_lower = @import("x86_64_lower.zig");
pub const x86_64_fast = @import("x86_64_fast.zig");
pub const x86_64_codegen = @import("x86_64_codegen.zig");
pub const compiler = @import("compiler.zig");
pub const async_compiler = @import("async_compiler.zig");
pub const jit_cache = @import("jit_cache.zig");
pub const tier_policy = @import("tier_policy.zig");
pub const host_trampolines = @import("host_trampolines.zig");
pub const audit = @import("audit.zig");
pub const template = @import("template.zig");
/// Tier 3, the LLVM backend; `llvm.enabled` is false unless the build links LLVM.
pub const llvm = @import("tier3/root.zig");
const invariant = @import("invariant.zig");

pub const Program = compiler.Program;
pub const Assembly = compiler.Assembly;
pub const X86_64Assembly = compiler.X86_64Assembly;
pub const RunGuard = compiler.RunGuard;
pub const Options = options.Options;
pub const Fork = options.Fork;
pub const compile = compiler.compile;
pub const assemble = compiler.assemble;
pub const assembleX86_64 = compiler.assembleX86_64;
pub const assembleX86_64WithFeatures = compiler.assembleX86_64WithFeatures;
pub const JitCache = jit_cache.JitCache;
pub const AdmissionPolicy = tier_policy.AdmissionPolicy;
pub const TierPolicy = tier_policy.TierPolicy;
pub const CompileMode = tier_policy.CompileMode;

pub const stack_capacity = 1024;
pub const instruction_limit = 300_000_000;

pub const ExitCode = enum(u32) {
    stop = 0,
    return_ok = 1,
    revert = 2,
    out_of_gas = 3,
    stack_underflow = 4,
    stack_overflow = 5,
    invalid_jump = 6,
    invalid_opcode = 7,
    out_of_bounds = 8,
    /// The JIT cannot finish this call (the host refused to grow memory, the
    /// instruction budget ran out, the KECCAK256 helper is missing, or the
    /// program replays exceptional halts). Re-run it in the interpreter; see
    /// `RunGuard` for the state of the context.
    fallback = 9,

    /// True for halts that consume all gas and discard output.
    pub fn isExceptional(self: ExitCode) bool {
        return switch (self) {
            .stop, .return_ok, .revert => false,
            else => true,
        };
    }
};

pub const JitContext = extern struct {
    /// Top of the downward-growing stack. Equals `stack_base` when empty.
    stack_ptr: [*]align(32) u256,
    /// One past the deepest slot: `buf + 1024`.
    stack_base: [*]align(32) u256,
    /// Lowest slot: `buf`.
    stack_limit: [*]align(32) u256,
    gas_remaining: i64,
    memory_ptr: ?[*]u8,
    /// Active EVM memory size in bytes, always a multiple of 32.
    memory_len: usize,
    /// Allocated bytes at `memory_ptr`.
    memory_cap: usize,
    /// Total memory expansion gas already paid for `memory_len`.
    memory_cost: u64,
    calldata_ptr: [*]const u8,
    calldata_len: usize,
    output_offset: usize,
    output_len: usize,
    exit_code: u32,
    _pad: u32 = 0,
    helpers: *const RuntimeHelpers,
    host_ctx: ?*anyopaque,
    /// Maximum active memory in bytes, independent of allocated capacity.
    memory_limit: usize = std.math.maxInt(usize),
    /// Safety counter budget per run. Native code decrements it at block entry.
    instruction_budget: u64 = instruction_limit,
    /// Byte length of the latest child call/create return data buffer,
    /// refreshed after every call/create trampoline so RETURNDATASIZE is inline.
    /// Packed into cache line 2 alongside `instruction_budget` and template `code_*`.
    returndata_len: usize = 0,
    /// Live bytecode pointer and length of the executing frame, used by
    /// parameterized template programs (`PUSH32` immutable loads and `CODESIZE`).
    code_ptr: ?[*]const u8 = null,
    code_len: usize = 0,
    /// ADDRESS, CALLER and CALLVALUE of the frame as 64-bit limbs, least
    /// significant first. Stateful code reads them inline. The two addresses
    /// are 160-bit values: limb 3 must be zero.
    address: [4]u64 = @splat(0),
    caller: [4]u64 = @splat(0),
    callvalue: [4]u64 = @splat(0),
    /// Frame and block constants loaded inline by stateful native code.
    /// `timestamp`, `number`, `gaslimit` and `chainid` are 64-bit scalars;
    /// addresses (`origin`, `coinbase`) have limb 3 = 0.
    timestamp: u64 = 0,
    number: u64 = 0,
    gaslimit: u64 = 0,
    chainid: u64 = 0,
    origin: [4]u64 = @splat(0),
    coinbase: [4]u64 = @splat(0),
    gasprice: [4]u64 = @splat(0),
    prevrandao: [4]u64 = @splat(0),
    basefee: [4]u64 = @splat(0),
    blobbasefee: [4]u64 = @splat(0),
    /// EIP-7843 consensus slot number (Amsterdam+).
    slotnum: u64 = 0,
    /// Inline storage / transient-storage fast-path state (after `blobbasefee`,
    /// outside the AArch64 LDP +504 range; null disables inline probes).
    transient_cache: ?[*]const u8 = null,
    transient_epoch_ptr: ?*const u64 = null,
    snapshot_epoch_ptr: ?*const u64 = null,
    warm_slots: ?[*]const u8 = null,
    journal_ver_ptr: ?*const u64 = null,
    access_ver_ptr: ?*const u64 = null,
    db_epoch_ptr: ?*const u64 = null,
    /// Raw 20-byte contract address packed as little-endian words (matching
    /// `Database.TransientCacheEntry.address` and `EvmWarmSlotEntry.address`).
    raw_addr_lo: u64 = 0,
    raw_addr_mid: u64 = 0,
    /// Bytes 16..20 of `contract_address` as a zero-extended little-endian u64.
    /// Byte +3 (`raw_addr_hi` offset +3) holds `address[19]` for `transientCacheIndex`.
    raw_addr_hi: u64 = 0,
    /// Pre-XORed address words (`a0 ^ a1 ^ a2`) for `Evm.warmSlotIndex`.
    warm_addr_xor: u64 = 0,
    /// Bit 0 = is_static_context.
    storage_flags: u32 = 0,
    _storage_pad: u32 = 0,
};

/// ABI-pinned 80-byte layout matching `Database.TransientCacheEntry` (verified by
/// comptime assertions in `evm_bridge.zig`).
pub const TransientCacheEntryAbi = extern struct {
    key_limbs: [4]u64 = @splat(0),
    epoch: u64 = 0,
    undo_snap_ver: u64 = 0,
    value_ptr: ?*anyopaque = null,
    address: [20]u8 = @splat(0),
    is_overlay: bool = false,
    _pad: [3]u8 = @splat(0),

    comptime {
        if (@sizeOf(@This()) != 80) @compileError("TransientCacheEntryAbi must be 80 bytes");
    }
};

/// ABI-pinned 128-byte layout matching `EvmWarmSlotEntry` (verified by comptime
/// assertions in `evm_bridge.zig`).
pub const WarmSlotEntryAbi = extern struct {
    slot_limbs: [4]u64 = @splat(0),
    original_limbs: [4]u64 = @splat(0),
    journal_ver: u64 = 0,
    access_ver: u64 = 0,
    db_epoch: u64 = 0,
    undo_snapshot_ver: u64 = 0,
    slot_ptr: ?*anyopaque = null,
    address: [20]u8 = @splat(0),
    has_original: bool = false,
    original_recorded: bool = false,
    writable: bool = false,
    _pad: u8 = 0,

    comptime {
        if (@sizeOf(@This()) != 128) @compileError("WarmSlotEntryAbi must be 128 bytes");
    }
};

comptime {
    // Hot frame fields (`returndata_len`, `code_ptr`, `code_len`) live in cache line 2 (< 192B).
    if (@offsetOf(JitContext, "code_len") >= 160) {
        @compileError("JitContext hot frame fields drifted past cache line 2");
    }
    // AArch64 `ldp` signed 7-bit scaled-by-8 immediate caps at +504 bytes.
    if (@offsetOf(JitContext, "blobbasefee") + 16 > 504) {
        @compileError("JitContext inline env fields exceed AArch64 LDP immediate range");
    }
}

/// `out = op(a, b)` where `a` is the top of stack. `out` may alias `b`.
pub const BinaryFn = *const fn (a: *const u256, b: *const u256, out: *u256) callconv(.c) void;
/// `out = op(a, b, n)` where `a` is the top of stack. `out` may alias `n`.
pub const TernaryFn = *const fn (a: *const u256, b: *const u256, n: *const u256, out: *u256) callconv(.c) void;
/// `out = op(a)`. `out` may alias `a`.
pub const UnaryFn = *const fn (a: *const u256, out: *u256) callconv(.c) void;
/// Reads and writes the stack through `ctx`; returns 0 or an `ExitCode`.
pub const CtxFn = *const fn (ctx: *JitContext) callconv(.c) u32;
/// EXP: charges `byte_gas` per exponent byte, then computes. Returns 0 or an
/// `ExitCode`.
pub const ExpFn = *const fn (ctx: *JitContext, byte_gas: u32) callconv(.c) u32;
pub const CtxVoidFn = *const fn (ctx: *JitContext) callconv(.c) void;
pub const RetFn = *const fn (ctx: *JitContext, is_revert: u32) callconv(.c) u32;
/// Makes `memory_cap >= new_len`, preserving the first `memory_len` bytes.
/// Returns 0 or an exceptional exit or fallback code.
pub const GrowFn = *const fn (ctx: *JitContext, new_len: usize) callconv(.c) u32;
/// Direct fixed-width Keccak-256 helper writing the big-endian word into `out` and returning 0.
pub const KeccakWord32Fn = *const fn (input: *const [32]u8, out: *u256) callconv(.c) u32;
pub const KeccakWord64Fn = *const fn (input: *const [64]u8, out: *u256) callconv(.c) u32;

pub const RuntimeHelpers = extern struct {
    div: BinaryFn,
    sdiv: BinaryFn,
    mod: BinaryFn,
    smod: BinaryFn,
    addmod: TernaryFn,
    mulmod: TernaryFn,
    exp: ExpFn,
    signextend: BinaryFn,
    byte: BinaryFn,
    shl: BinaryFn,
    shr: BinaryFn,
    sar: BinaryFn,
    clz: UnaryFn,
    mload: CtxFn,
    mstore: CtxFn,
    mstore8: CtxFn,
    mcopy: CtxFn,
    calldataload: CtxVoidFn,
    ret: RetFn,
    /// Null makes KECCAK256 ineligible for compilation.
    keccak256: ?CtxFn,
    memory_grow: GrowFn,
    memory_free: CtxVoidFn,
    /// Optional host-owned resize, called for every expansion. Must update
    /// memory_ptr, memory_cap and memory_len, and zero the newly active bytes.
    memory_resize: ?GrowFn = null,
    /// Optional direct 32-byte and 64-byte Keccak-256 helpers used by inline
    /// register-preserving fast paths when the keccak cache is disabled.
    keccak_word32: ?KeccakWord32Fn = null,
    keccak_word64: ?KeccakWord64Fn = null,
    /// Trampolines of the stateful opcodes; see `host_trampolines.zig`. Each
    /// has the signature of `CtxFn`.
    host: host_trampolines.HostHelpers = .{},
};

pub const HostHelpers = host_trampolines.HostHelpers;

pub const default_helpers = RuntimeHelpers{
    .div = &helpers.div,
    .sdiv = &helpers.sdiv,
    .mod = &helpers.mod,
    .smod = &helpers.smod,
    .addmod = &helpers.addmod,
    .mulmod = &helpers.mulmod,
    .exp = &helpers.exp,
    .signextend = &helpers.signextend,
    .byte = &helpers.byte,
    .shl = &helpers.shl,
    .shr = &helpers.shr,
    .sar = &helpers.sar,
    .clz = &helpers.clz,
    .mload = &helpers.mload,
    .mstore = &helpers.mstore,
    .mstore8 = &helpers.mstore8,
    .mcopy = &helpers.mcopy,
    .calldataload = &helpers.calldataload,
    .ret = &helpers.ret,
    .keccak256 = &helpers.keccak256,
    .memory_grow = &helpers.memoryGrow,
    .memory_free = &helpers.memoryFree,
};

pub const helpers = @import("runtime_helpers.zig");

/// A stack buffer plus context. Pointers in `ctx` refer into `self`, so a
/// Frame must not move after `init`.
pub const Frame = struct {
    stack: [stack_capacity]u256 align(32),
    ctx: JitContext,

    pub fn init(self: *Frame, gas: i64, calldata: []const u8, runtime: *const RuntimeHelpers) void {
        const buf: [*]align(32) u256 = &self.stack;
        self.ctx = .{
            .stack_ptr = buf + stack_capacity,
            .stack_base = buf + stack_capacity,
            .stack_limit = buf,
            .gas_remaining = gas,
            .memory_ptr = null,
            .memory_len = 0,
            .memory_cap = 0,
            .memory_cost = 0,
            .calldata_ptr = calldata.ptr,
            .calldata_len = calldata.len,
            .output_offset = 0,
            .output_len = 0,
            .exit_code = 0,
            .helpers = runtime,
            .host_ctx = null,
        };
    }

    pub fn deinit(self: *Frame) void {
        self.ctx.helpers.memory_free(&self.ctx);
    }

    /// Stack items, top first.
    pub fn stackItems(self: *const Frame) []const u256 {
        invariant.assert(@intFromPtr(self.ctx.stack_ptr) <= @intFromPtr(self.ctx.stack_base), "Frame: sp past base");
        const n = (@intFromPtr(self.ctx.stack_base) - @intFromPtr(self.ctx.stack_ptr)) / 32;
        return self.ctx.stack_ptr[0..n];
    }

    pub fn push(self: *Frame, value: u256) error{StackOverflow}!void {
        if (self.ctx.stack_ptr == self.ctx.stack_limit) return error.StackOverflow;
        self.ctx.stack_ptr -= 1;
        self.ctx.stack_ptr[0] = value;
    }

    pub fn memory(self: *const Frame) []const u8 {
        const ptr = self.ctx.memory_ptr orelse return &.{};
        return ptr[0..self.ctx.memory_len];
    }

    pub fn output(self: *const Frame) []const u8 {
        if (self.ctx.output_len == 0) return &.{};
        const ptr = self.ctx.memory_ptr orelse return &.{};
        return ptr[self.ctx.output_offset .. self.ctx.output_offset + self.ctx.output_len];
    }
};

test {
    _ = jit_mem;
    _ = arm64;
    _ = x86_64;
    _ = options;
    _ = analysis;
    _ = vstack;
    _ = lower;
    _ = fast_paths;
    _ = @import("arm64_fast.zig");
    _ = ops;
    _ = codegen;
    _ = x86_64_lower;
    _ = @import("x86_64_fast.zig");
    _ = x86_64_codegen;
    _ = compiler;
    _ = async_compiler;
    _ = jit_cache;
    _ = tier_policy;
    _ = host_trampolines;
    _ = helpers;
    _ = audit;
    _ = template;
    _ = llvm;
    _ = @import("invariant.zig");
}
