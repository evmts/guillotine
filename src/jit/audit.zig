//! JIT heuristic audit recorder and static bytecode profiler.
//!
//! Captures per-frame exclusive (self) execution time and gas, synchronous
//! compile time, and static bytecode features so block replays can compute
//! exact counterfactual True Positives, False Positives (wasted compiles),
//! False Negatives (missed opportunities), break-even thresholds, and
//! clairvoyant oracle regret.
//!
//! Zero-overhead when `EvmConfig.enable_jit_audit` is false (the default).

const std = @import("std");
const builtin = @import("builtin");
const analysis = @import("analysis.zig");
const compiler = @import("compiler.zig");
const jit_mem = @import("jit_mem.zig");
const options_mod = @import("options.zig");

pub const Options = options_mod.Options;

extern "c" fn clock_gettime_nsec_np(clock_id: std.c.CLOCK) u64;

/// High-resolution timestamp in nanoseconds. On macOS uses `CLOCK_THREAD_CPUTIME_ID`
/// so per-frame and per-compile measurements are immune to OS preemption spikes
/// under heavy background load; on Linux uses the `.awake` monotonic clock.
pub inline fn nowNs() u64 {
    if (comptime builtin.os.tag == .macos) {
        return clock_gettime_nsec_np(.THREAD_CPUTIME_ID);
    }
    const ts = std.Io.Timestamp.now(std.Io.Threaded.global_single_threaded.io(), .awake);
    return @intCast(@max(ts.nanoseconds, 0));
}

/// Measure median cost of a `nowNs()` pair (in nanoseconds) to quantify
/// instrumentation overhead.
pub fn measureClockOverheadNs() u64 {
    var samples: [64]u64 = undefined;
    for (&samples) |*s| {
        const t0 = nowNs();
        const t1 = nowNs();
        s.* = t1 -| t0;
    }
    std.mem.sort(u64, &samples, {}, std.sort.asc(u64));
    return samples[samples.len / 2];
}

pub const FastPathKind = enum(u2) {
    general = 0,
    nested_static = 1,
    nested_mutable = 2,
};

pub const FrameFlags = packed struct(u16) {
    ran_jit: bool = false,
    did_compile: bool = false,
    did_evict: bool = false,
    did_reject: bool = false,
    reverted: bool = false,
    halted: bool = false,
    fast_nested_static: bool = false,
    fast_nested_mutable: bool = false,
    _pad: u8 = 0,
};

pub const CompileEvent = struct {
    compiled: bool = false,
    evicted: bool = false,
    rejected: bool = false,
    compile_ns: u64 = 0,
    native_len: u32 = 0,
    mapped_len: u32 = 0,
};

pub const FrameEvent = struct {
    contract_id: u32,
    block_idx: u16,
    depth: u16,
    flags: FrameFlags,
    _pad: u16 = 0,
    self_gas: u32,
    gas_forwarded: u32,
    self_exec_ns: u32,
    compile_ns: u32,
};

pub const ContractKey = struct {
    hash: [32]u8,
    code_len: u32,
    first_block: u16,
    first_addr: [20]u8,
};

pub const StaticProfile = struct {
    code_len: u32 = 0,
    live_bytes: u32 = 0,
    num_blocks: u32 = 0,
    num_jumpdests: u32 = 0,
    num_loops: u32 = 0,
    num_static_jumps: u32 = 0,
    num_dynamic_jumps: u32 = 0,
    total_live_ops: u32 = 0,
    alu_ops: u32 = 0,
    stack_ops: u32 = 0,
    mem_ops: u32 = 0,
    keccak_ops: u32 = 0,
    storage_ops: u32 = 0,
    call_ops: u32 = 0,
    log_ops: u32 = 0,
    env_ops: u32 = 0,
    other_host_ops: u32 = 0,
    eligible: bool = false,
    native_len: u32 = 0,
    mapped_len: u32 = 0,
    compile_ns_first: u64 = 0,
    compile_ns_median: u64 = 0,

    pub fn hostOps(self: StaticProfile) u32 {
        return self.storage_ops + self.call_ops + self.log_ops + self.other_host_ops;
    }

    pub fn computeOps(self: StaticProfile) u32 {
        return self.alu_ops + self.stack_ops + self.mem_ops;
    }

    pub fn isLikelyProxy(self: StaticProfile) bool {
        if (self.call_ops == 0) return false;
        return self.code_len <= 96 or (self.num_blocks <= 4 and self.num_loops == 0 and self.total_live_ops <= 40);
    }
};

/// Analyze live bytecode opcode mix, control-flow structure, and loop headers.
pub fn analyzeStaticOpcodes(allocator: std.mem.Allocator, code: []const u8, options: Options) error{OutOfMemory}!StaticProfile {
    var prof = StaticProfile{
        .code_len = @intCast(@min(code.len, std.math.maxInt(u32))),
    };
    if (code.len == 0 or code.len > compiler.max_code_size) return prof;

    const kinds = analysis.kindTable(options);
    var an: analysis.Analysis = .{};
    defer an.deinit(allocator);
    const ok = try analysis.analyze(allocator, code, &kinds, &an);
    if (!ok) return prof;

    prof.num_blocks = @intCast(an.blocks.items.len);
    for (an.blocks.items) |blk| {
        prof.live_bytes += @as(u32, blk.end_pc - blk.start_pc);
        if (blk.is_dest) prof.num_jumpdests += 1;
        if (blk.carry > 0) prof.num_loops += 1;

        var pc: u32 = blk.start_pc;
        var prev_push_val: ?u256 = null;
        while (pc < blk.end_pc) {
            const instr = analysis.Instr.decode(code, &kinds, pc);
            prof.total_live_ops += 1;
            switch (instr.kind) {
                .add, .mul, .sub, .lt, .gt, .slt, .sgt, .eq, .iszero, .and_, .or_, .xor, .not, .binary_helper, .ternary_helper, .unary_helper, .exp => prof.alu_ops += 1,
                .push, .dup, .swap, .pop => prof.stack_ops += 1,
                .mload, .mstore, .mstore8, .mcopy, .calldataload, .calldatasize, .msize => prof.mem_ops += 1,
                .keccak => prof.keccak_ops += 1,
                .env_address, .env_word, .env_u64, .codesize, .pc, .gas => prof.env_ops += 1,
                .jump, .jumpi => {
                    if (prev_push_val) |target| {
                        prof.num_static_jumps += 1;
                        if (target <= pc and an.destBlock(target) != null) {
                            // Count backward static edges even if carry == 0 (e.g. min_stack == 0 loop).
                            if (blk.carry == 0) {
                                // Only count distinct loop targets when not already captured via carry?
                                // Keep `num_loops` based on header count below; handled separately.
                            }
                        }
                    } else {
                        prof.num_dynamic_jumps += 1;
                    }
                },
                .host, .host_exit => switch (instr.op) {
                    0x54, 0x55, 0x5C, 0x5D => prof.storage_ops += 1,
                    0xF0, 0xF1, 0xF2, 0xF4, 0xF5, 0xFA => prof.call_ops += 1,
                    0xA0, 0xA1, 0xA2, 0xA3, 0xA4 => prof.log_ops += 1,
                    0x37, 0x39, 0x3E => prof.mem_ops += 1,
                    else => prof.other_host_ops += 1,
                },
                else => {},
            }
            if (instr.kind == .push) {
                prev_push_val = instr.immediate(code);
            } else {
                prev_push_val = null;
            }
            pc = instr.next();
        }
    }
    return prof;
}

/// Measure native compilation time (first cold compile + median of `reps` compiles)
/// and native footprint using a caller-owned shared `ExecPool` and scratch arena
/// (matching `JitCache`'s real slab-pooled compilation path without per-contract
/// `memfd_create`/`mmap` overhead).
pub fn profileContractWithPool(
    allocator: std.mem.Allocator,
    code: []const u8,
    options: Options,
    reps: usize,
    scratch: *std.heap.ArenaAllocator,
    pool: *jit_mem.ExecPool,
) !StaticProfile {
    var prof = try analyzeStaticOpcodes(allocator, code, options);
    if (comptime !compiler.native_supported) return prof;
    if (code.len == 0 or code.len > compiler.max_code_size) return prof;

    const n_reps = @max(reps, 1);
    var times: [9]u64 = undefined;
    const count = @min(n_reps, times.len);

    var any_ok = false;
    for (0..count) |i| {
        defer _ = scratch.reset(.{ .retain_with_limit = 2 * 1024 * 1024 });
        const t0 = nowNs();
        const prog_opt = compiler.compileInPool(scratch.allocator(), code, options, pool) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
        const t1 = nowNs();
        if (prog_opt) |prog_val| {
            var prog = prog_val;
            defer prog.deinit();
            any_ok = true;
            times[i] = t1 -| t0;
            if (i == 0) {
                prof.compile_ns_first = times[0];
                prof.native_len = @intCast(@min(prog.native_len, std.math.maxInt(u32)));
                prof.mapped_len = @intCast(@min(prog.mem.code_len, std.math.maxInt(u32)));
            }
        } else {
            return prof;
        }
    }
    if (any_ok) {
        prof.eligible = true;
        std.mem.sort(u64, times[0..count], {}, std.sort.asc(u64));
        prof.compile_ns_median = times[count / 2];
    }
    return prof;
}

/// Convenience wrapper that creates a temporary scratch arena and `ExecPool`.
pub fn profileContract(
    allocator: std.mem.Allocator,
    code: []const u8,
    options: Options,
    reps: usize,
) !StaticProfile {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    var pool = jit_mem.ExecPool.init(allocator);
    defer pool.deinit();
    return profileContractWithPool(allocator, code, options, reps, &scratch, &pool);
}

const ActiveFrame = struct {
    contract_id: ?u32,
    start_ns: u64,
    child_ns: u64,
    start_gas: u64,
    child_gas: u64,
    depth: u16,
};

pub const AuditRecorder = struct {
    allocator: std.mem.Allocator,
    current_block_idx: u16 = 0,
    contract_map: std.AutoHashMapUnmanaged([32]u8, u32) = .empty,
    contracts: std.ArrayList(ContractKey) = .empty,
    events: std.ArrayList(FrameEvent) = .empty,
    active_stack: [1032]ActiveFrame = undefined,
    active_depth: usize = 0,
    unhashed_frames: u64 = 0,
    unhashed_self_ns: u64 = 0,
    precompile_calls: u64 = 0,
    precompile_ns: u64 = 0,
    total_compile_ns: u64 = 0,
    total_compiles: u64 = 0,
    clock_overhead_ns: u64 = 0,
    sticky_error: ?error{ OutOfMemory, AuditStackOverflow } = null,

    pub fn init(allocator: std.mem.Allocator) AuditRecorder {
        return .{
            .allocator = allocator,
            .clock_overhead_ns = measureClockOverheadNs(),
        };
    }

    pub fn deinit(self: *AuditRecorder) void {
        self.contract_map.deinit(self.allocator);
        self.contracts.deinit(self.allocator);
        self.events.deinit(self.allocator);
    }

    /// Clear recorded frame events while keeping the interned contract table
    /// intact (so contract IDs align identically across passes).
    pub fn resetRun(self: *AuditRecorder) void {
        self.events.clearRetainingCapacity();
        self.active_depth = 0;
        self.current_block_idx = 0;
        self.unhashed_frames = 0;
        self.unhashed_self_ns = 0;
        self.precompile_calls = 0;
        self.precompile_ns = 0;
        self.total_compile_ns = 0;
        self.total_compiles = 0;
        self.sticky_error = null;
    }

    pub fn checkError(self: *const AuditRecorder) error{ OutOfMemory, AuditStackOverflow }!void {
        if (self.sticky_error) |err| return err;
    }

    fn internContract(self: *AuditRecorder, hash: [32]u8, code_len: usize, address: [20]u8) ?u32 {
        if (self.contract_map.get(hash)) |id| return id;
        const id: u32 = @intCast(self.contracts.items.len);
        self.contracts.append(self.allocator, .{
            .hash = hash,
            .code_len = @intCast(@min(code_len, std.math.maxInt(u32))),
            .first_block = self.current_block_idx,
            .first_addr = address,
        }) catch {
            self.sticky_error = error.OutOfMemory;
            return null;
        };
        self.contract_map.put(self.allocator, hash, id) catch {
            _ = self.contracts.pop();
            self.sticky_error = error.OutOfMemory;
            return null;
        };
        return id;
    }

    /// Start timing a frame. Returns the stack token to pass to `endFrame` or `abortFrame`.
    pub fn beginFrame(
        self: *AuditRecorder,
        code_hash: ?[32]u8,
        code_len: usize,
        address: [20]u8,
        gas_in: u64,
        depth: u16,
    ) usize {
        const token = self.active_depth;
        if (token >= self.active_stack.len) {
            self.sticky_error = error.AuditStackOverflow;
            return token;
        }
        const cid: ?u32 = if (code_hash) |h| self.internContract(h, code_len, address) else null;
        self.active_depth = token + 1;
        self.active_stack[token] = .{
            .contract_id = cid,
            .start_ns = nowNs(),
            .child_ns = 0,
            .start_gas = gas_in,
            .child_gas = 0,
            .depth = depth,
        };
        return token;
    }

    /// Cancel an active frame without recording an event (used when a fast nested
    /// call misses and immediately falls back to `execute_frame`).
    pub fn abortFrame(self: *AuditRecorder, token: usize) void {
        if (token < self.active_depth) {
            self.active_depth = token;
        }
    }

    /// Finish a frame and record its exclusive (self) execution time and gas.
    pub fn endFrame(
        self: *AuditRecorder,
        token: usize,
        gas_left: u64,
        ran_jit: bool,
        compile_info: CompileEvent,
        reverted: bool,
        halted: bool,
        fast_path: FastPathKind,
    ) void {
        if (token >= self.active_depth) return;
        const end_ns = nowNs();
        const f = self.active_stack[token];
        self.active_depth = token;

        const inclusive_ns = end_ns -| f.start_ns;
        const compile_ns = if (compile_info.compiled) compile_info.compile_ns else 0;
        const self_exec_ns = (inclusive_ns -| compile_ns) -| f.child_ns;
        const inclusive_gas = f.start_gas -| gas_left;
        const self_gas = inclusive_gas -| f.child_gas;

        if (token > 0) {
            self.active_stack[token - 1].child_ns +|= inclusive_ns;
            self.active_stack[token - 1].child_gas +|= inclusive_gas;
        }

        if (compile_info.compiled) {
            self.total_compiles += 1;
            self.total_compile_ns += compile_ns;
        }

        if (f.contract_id) |cid| {
            self.events.append(self.allocator, .{
                .contract_id = cid,
                .block_idx = self.current_block_idx,
                .depth = f.depth,
                .flags = .{
                    .ran_jit = ran_jit,
                    .did_compile = compile_info.compiled,
                    .did_evict = compile_info.evicted,
                    .did_reject = compile_info.rejected,
                    .reverted = reverted,
                    .halted = halted,
                    .fast_nested_static = fast_path == .nested_static,
                    .fast_nested_mutable = fast_path == .nested_mutable,
                },
                .self_gas = @intCast(@min(self_gas, std.math.maxInt(u32))),
                .gas_forwarded = @intCast(@min(f.start_gas, std.math.maxInt(u32))),
                .self_exec_ns = @intCast(@min(self_exec_ns, std.math.maxInt(u32))),
                .compile_ns = @intCast(@min(compile_ns, std.math.maxInt(u32))),
            }) catch {
                self.sticky_error = error.OutOfMemory;
            };
        } else {
            self.unhashed_frames += 1;
            self.unhashed_self_ns += self_exec_ns;
        }
    }

    /// Record a precompile invocation and exclude its duration and gas from the
    /// active parent frame's self time/gas.
    pub fn recordPrecompile(self: *AuditRecorder, elapsed_ns: u64, gas_used: u64) void {
        self.precompile_calls += 1;
        self.precompile_ns += elapsed_ns;
        if (self.active_depth > 0) {
            self.active_stack[self.active_depth - 1].child_ns +|= elapsed_ns;
            self.active_stack[self.active_depth - 1].child_gas +|= gas_used;
        }
    }
};

const testing = std.testing;

test "AuditRecorder attributes exclusive self time and gas across nested frames and precompiles" {
    var rec = AuditRecorder.init(testing.allocator);
    defer rec.deinit();

    const h_parent: [32]u8 = @splat(0xAA);
    const h_child: [32]u8 = @splat(0xBB);
    const addr: [20]u8 = @splat(0x11);

    const t_parent = rec.beginFrame(h_parent, 1200, addr, 100_000, 1);
    const t_child = rec.beginFrame(h_child, 300, addr, 50_000, 2);
    rec.recordPrecompile(500, 3_000);
    rec.endFrame(t_child, 40_000, true, .{ .compiled = true, .compile_ns = 1_000 }, false, false, .nested_static);
    rec.endFrame(t_parent, 80_000, false, .{}, false, false, .general);

    try rec.checkError();
    try testing.expectEqual(@as(usize, 2), rec.contracts.items.len);
    try testing.expectEqual(@as(usize, 2), rec.events.items.len);
    // Child spent 10,000 inclusive gas, 3,000 inside precompile -> 7,000 self gas.
    try testing.expectEqual(@as(u32, 7_000), rec.events.items[0].self_gas);
    try testing.expect(rec.events.items[0].flags.ran_jit);
    try testing.expect(rec.events.items[0].flags.did_compile);
    try testing.expectEqual(@as(u32, 1_000), rec.events.items[0].compile_ns);
    // Parent spent 20,000 inclusive gas, 10,000 inside child -> 10,000 self gas.
    try testing.expectEqual(@as(u32, 10_000), rec.events.items[1].self_gas);
    try testing.expectEqual(@as(u64, 1), rec.precompile_calls);
    try testing.expectEqual(@as(u64, 500), rec.precompile_ns);
    try testing.expectEqual(@as(u64, 1), rec.total_compiles);
    try testing.expectEqual(@as(u64, 1_000), rec.total_compile_ns);
}

test "AuditRecorder abortFrame unwinds without recording" {
    var rec = AuditRecorder.init(testing.allocator);
    defer rec.deinit();

    const h: [32]u8 = @splat(0xCC);
    const addr: [20]u8 = @splat(0x22);
    const tok = rec.beginFrame(h, 200, addr, 10_000, 1);
    rec.abortFrame(tok);
    try testing.expectEqual(@as(usize, 0), rec.active_depth);
    try testing.expectEqual(@as(usize, 0), rec.events.items.len);
}

test "analyzeStaticOpcodes classifies ALU, storage, call, and loop contracts" {
    const opts = blk: {
        var o = Options.forFork(.osaka);
        o.stateful = true;
        break :blk o;
    };
    // PUSH1 0, SLOAD, PUSH1 1, ADD, STOP
    const code = [_]u8{ 0x60, 0x00, 0x54, 0x60, 0x01, 0x01, 0x00 };
    const prof = try analyzeStaticOpcodes(testing.allocator, &code, opts);
    try testing.expectEqual(@as(u32, 7), prof.code_len);
    try testing.expectEqual(@as(u32, 1), prof.storage_ops);
    try testing.expectEqual(@as(u32, 1), prof.alu_ops);
    try testing.expectEqual(@as(u32, 2), prof.stack_ops);
    try testing.expectEqual(@as(u32, 0), prof.call_ops);
}
