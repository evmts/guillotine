//! One Tier 3 compile engine: an ORC LLJIT with its own TargetMachine.
//!
//! An engine is owned by one thread at a time: every LLVM call it makes
//! happens on the thread that calls `compile`. The only call another thread
//! may make is `release`, which queues a code handle for the owner to free
//! before its next compilation. Each compiled contract is its own module
//! under its own resource tracker, so freeing one contract returns its code
//! and data pages without touching any other.
//!
//! Compiled code calls nothing by name: helpers are reached through the
//! `RuntimeHelpers` table in the `JitContext`, exactly as Tier 2 does, so
//! the JIT linker resolves no external symbol for it.

const std = @import("std");
const builtin = @import("builtin");
const root = @import("../root.zig");
const analysis = @import("../analysis.zig");
const options_mod = @import("../options.zig");
const c = @import("c.zig");
const ir_mod = @import("ir.zig");
const prepass = @import("prepass.zig");
const emit_mod = @import("emit.zig");

const log = std.log.scoped(.jit_tier3);

pub const EntryFn = *const fn (ctx: *root.JitContext) callconv(.c) u32;

/// How much LLVM optimizes one contract; see `pipelineOf`.
pub const OptLevel = enum(u8) { none, fast, o1, o2, o3 };

pub const Config = struct {
    opt: OptLevel = .fast,
    /// A new-pass-manager pipeline that replaces the one `opt` selects.
    pipeline: ?[:0]const u8 = null,
    codegen: c.CodeGenOptLevel = .default,
    /// Run the IR verifier on every module before optimizing it.
    verify: bool = builtin.mode != .fast,
    /// See `emit.Config.preserve_stack`.
    preserve_stack: bool = true,
    /// Stack items a block may receive as SSA values (`prepass.Plan.carry`):
    /// entry items at this depth or deeper stay in the in-memory stack.
    carry_depth: u8 = prepass.max_carry_depth,
    /// Test the destination of a dynamic JUMP against the return addresses
    /// that reach it before using the dispatch block (`guess.zig`). Off by
    /// default: on ERC20 transfer and SnailTracer it adds 12% to 16% compile
    /// time for no measurable run time, because their hot internal functions
    /// have more callers than a compare chain covers.
    guess_jumps: bool = false,
    /// Resolve jumps per site through internal calls (`jump_scan.zig`): only
    /// the proven destinations of polymorphic jumps get a dispatch entry. The
    /// scan costs about a millisecond on SnailTracer.
    call_scan: bool = true,
};

pub const Error = error{ OutOfMemory, LlvmSetup, InvalidIr, PassFailure, LinkFailure, UnsupportedOpcode };

pub const Stats = struct {
    compiles: u64 = 0,
    failures: u64 = 0,
    /// Nanoseconds building IR, running IR passes, and generating machine code.
    emit_ns: u64 = 0,
    opt_ns: u64 = 0,
    codegen_ns: u64 = 0,
    /// Bytes of the relocatable objects LLVM produced.
    object_bytes: u64 = 0,
    bytecode_bytes: u64 = 0,
};

/// Native code of one contract, owned until `Engine.release`.
pub const Code = struct {
    entry: EntryFn,
    tracker: c.OrcResourceTrackerRef,
    uses_keccak: bool,
    uses_frame_env: bool,
    uses_tx_env: bool,
    env_mask: analysis.EnvMask,
};

const fast_pipeline =
    "always-inline,function(sroa,early-cse,simplifycfg,instcombine<no-verify-fixpoint>,jump-threading," ++
    "correlated-propagation,simplifycfg,instcombine<no-verify-fixpoint>,early-cse,sccp," ++
    "instcombine<no-verify-fixpoint>,dse,simplifycfg)";

fn pipelineOf(config: Config) [:0]const u8 {
    if (config.pipeline) |text| return text;
    return switch (config.opt) {
        .none => "function(mem2reg)",
        .fast => fast_pipeline,
        .o1 => "default<O1>",
        .o2 => "default<O2>",
        .o3 => "default<O3>",
    };
}

const max_llvm_args = 32;
/// Process-wide LLVM options. Measured on ERC20 transfer and SnailTracer
/// (EPYC 7443P), the code generator flags after the first cut machine-code
/// generation time by 27% to 40% with run time unchanged within noise:
/// the function-wide dispatch loop makes machine LICM, sinking, CSE and both
/// schedulers expensive, and they find little in straight-line 256-bit code.
const default_llvm_args = [_][*:0]const u8{
    "guillotine",
    "-disable-block-placement",
    "-post-RA-scheduler=false",
    "-enable-misched=false",
    "-disable-machine-licm",
    "-disable-postra-machine-licm",
    "-disable-machine-sink",
    "-disable-machine-cse",
    "-huge-size-for-split=64",
    "-sink-insts-to-avoid-spills",
};

/// Holds the text of GUILLOTINE_LLVM_ARGS: LLVM keeps the pointers.
var env_args: [2048]u8 = @splat(0);

/// Appends the space-separated LLVM command-line options in the
/// GUILLOTINE_LLVM_ARGS environment variable, for tuning experiments.
/// Options beyond the buffer or the argument limit are dropped.
fn appendEnvArgs(args: *[max_llvm_args][*:0]const u8, initial: usize) usize {
    var count = initial;
    const extra = std.c.getenv("GUILLOTINE_LLVM_ARGS") orelse return count;
    const text = std.mem.span(extra);
    const len = @min(text.len, env_args.len - 1);
    @memcpy(env_args[0..len], text[0..len]);
    var start: usize = 0;
    for (0..len + 1) |index| {
        if (index < len and env_args[index] != ' ') continue;
        env_args[index] = 0;
        if (index > start and count < max_llvm_args) {
            args[count] = @ptrCast(&env_args[start]);
            count += 1;
        }
        start = index + 1;
    }
    return count;
}

var global_lock: std.atomic.Mutex = .unlocked;
var global_ready = false;

/// Registers the native target and sets the process-wide LLVM options once.
fn initGlobal() void {
    while (!global_lock.tryLock()) std.atomic.spinLoopHint();
    defer global_lock.unlock();
    if (global_ready) return;
    switch (builtin.cpu.arch) {
        .x86_64 => {
            c.LLVMInitializeX86TargetInfo();
            c.LLVMInitializeX86Target();
            c.LLVMInitializeX86TargetMC();
            c.LLVMInitializeX86AsmPrinter();
        },
        .aarch64 => {
            c.LLVMInitializeAArch64TargetInfo();
            c.LLVMInitializeAArch64Target();
            c.LLVMInitializeAArch64TargetMC();
            c.LLVMInitializeAArch64AsmPrinter();
        },
        else => {},
    }
    // Block placement is off: it recurses on deeply nested loops, which
    // hostile bytecode can build, and the dispatch loop makes it expensive.
    var args: [max_llvm_args][*:0]const u8 = undefined;
    var count: usize = 0;
    for (default_llvm_args) |arg| {
        args[count] = arg;
        count += 1;
    }
    count = appendEnvArgs(&args, count);
    c.LLVMParseCommandLineOptions(@intCast(count), &args, null);
    global_ready = true;
}

/// Releases LLVM's process-wide state, which also prints the reports of
/// diagnostic options such as `-time-passes`. Call once, at process exit,
/// after every engine is destroyed; LLVM is unusable afterwards.
pub fn shutdown() void {
    c.LLVMShutdown();
}

fn nowNs() u64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &ts) != 0) return 0;
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// Logs and frees an LLVM error.
fn report(what: []const u8, err: c.ErrorRef) void {
    const message = c.LLVMGetErrorMessage(err);
    defer c.LLVMDisposeErrorMessage(message);
    log.warn("{s}: {s}", .{ what, std.mem.span(message) });
}

pub const Engine = struct {
    allocator: std.mem.Allocator,
    config: Config,
    jit: c.OrcLLJITRef,
    dylib: c.OrcJITDylibRef,
    machine: c.TargetMachineRef,
    layout: c.TargetDataRef,
    triple: [*:0]u8,
    pass_options: c.PassBuilderOptionsRef,
    stats: Stats = .{},
    serial: u64 = 0,
    last_object: usize = 0,
    free_lock: std.atomic.Mutex = .unlocked,
    /// Trackers released by any thread, removed by the owner.
    pending: std.ArrayList(c.OrcResourceTrackerRef) = .empty,

    fn machineFor(triple: [*:0]const u8, level: c.CodeGenOptLevel) Error!c.TargetMachineRef {
        var target: ?c.TargetRef = null;
        var message: ?[*:0]u8 = null;
        if (c.LLVMGetTargetFromTriple(triple, &target, &message) != 0) {
            if (message) |text| {
                log.warn("no LLVM target: {s}", .{std.mem.span(text)});
                c.LLVMDisposeMessage(text);
            }
            return error.LlvmSetup;
        }
        const cpu = c.LLVMGetHostCPUName();
        defer c.LLVMDisposeMessage(cpu);
        const features = c.LLVMGetHostCPUFeatures();
        defer c.LLVMDisposeMessage(features);
        return c.LLVMCreateTargetMachine(target.?, triple, cpu, features, level, .default, .jit_default) orelse
            error.LlvmSetup;
    }

    /// The engine lives on the heap: LLVM keeps its address for callbacks.
    pub fn create(allocator: std.mem.Allocator, config: Config) Error!*Engine {
        initGlobal();
        const self = try allocator.create(Engine);
        errdefer allocator.destroy(self);
        const triple = c.LLVMGetDefaultTargetTriple();
        errdefer c.LLVMDisposeMessage(triple);
        const machine = try machineFor(triple, config.codegen);
        errdefer c.LLVMDisposeTargetMachine(machine);
        const layout = c.LLVMCreateTargetDataLayout(machine);
        errdefer c.LLVMDisposeTargetData(layout);

        const jit_machine = try machineFor(triple, config.codegen);
        const builder = c.LLVMOrcCreateLLJITBuilder();
        const jtmb = c.LLVMOrcJITTargetMachineBuilderCreateFromTargetMachine(jit_machine);
        c.LLVMOrcLLJITBuilderSetJITTargetMachineBuilder(builder, jtmb);
        var jit: ?c.OrcLLJITRef = null;
        if (c.LLVMOrcCreateLLJIT(&jit, builder)) |err| {
            report("LLJIT creation failed", err);
            return error.LlvmSetup;
        }
        self.* = .{
            .allocator = allocator,
            .config = config,
            .jit = jit.?,
            .dylib = c.LLVMOrcLLJITGetMainJITDylib(jit.?),
            .machine = machine,
            .layout = layout,
            .triple = triple,
            .pass_options = c.LLVMCreatePassBuilderOptions(),
        };
        c.LLVMOrcObjectTransformLayerSetTransform(c.LLVMOrcLLJITGetObjTransformLayer(jit.?), &noteObject, self);
        return self;
    }

    pub fn destroy(self: *Engine) void {
        self.drain();
        self.pending.deinit(self.allocator);
        if (c.LLVMOrcDisposeLLJIT(self.jit)) |err| report("LLJIT teardown failed", err);
        c.LLVMDisposePassBuilderOptions(self.pass_options);
        c.LLVMDisposeTargetData(self.layout);
        c.LLVMDisposeTargetMachine(self.machine);
        c.LLVMDisposeMessage(self.triple);
        self.allocator.destroy(self);
    }

    fn noteObject(raw: ?*anyopaque, object: *c.MemoryBufferRef) callconv(.c) ?c.ErrorRef {
        const self: *Engine = @ptrCast(@alignCast(raw orelse return null));
        self.last_object = c.LLVMGetBufferSize(object.*);
        return null;
    }

    /// Queues `code` to be freed. Callable from any thread; `code.entry`
    /// must no longer be running or reachable.
    pub fn release(self: *Engine, code: Code) error{OutOfMemory}!void {
        while (!self.free_lock.tryLock()) std.atomic.spinLoopHint();
        defer self.free_lock.unlock();
        try self.pending.append(self.allocator, code.tracker);
    }

    /// Frees `code` now. Owner thread only; `code.entry` must not be running.
    pub fn free(self: *Engine, code: Code) void {
        _ = self;
        if (c.LLVMOrcResourceTrackerRemove(code.tracker)) |err| report("code removal failed", err);
        c.LLVMOrcReleaseResourceTracker(code.tracker);
    }

    /// Frees everything queued by `release`. Owner thread only.
    pub fn drain(self: *Engine) void {
        while (true) {
            while (!self.free_lock.tryLock()) std.atomic.spinLoopHint();
            const tracker = self.pending.pop();
            self.free_lock.unlock();
            const live = tracker orelse return;
            if (c.LLVMOrcResourceTrackerRemove(live)) |err| report("code removal failed", err);
            c.LLVMOrcReleaseResourceTracker(live);
        }
    }

    /// Compiles `code` to native code. Returns null when the code is
    /// ineligible: empty, too large, or using an opcode the options leave
    /// unsupported. Owner thread only.
    pub fn compile(self: *Engine, code: []const u8, options: options_mod.Options) Error!?Code {
        self.drain();
        if (code.len == 0 or code.len > analysis.max_code_size) return null;
        const result = self.build(code, options) catch |err| {
            self.stats.failures += 1;
            return err;
        };
        if (result != null) {
            self.stats.compiles += 1;
            self.stats.bytecode_bytes += code.len;
        }
        return result;
    }

    /// A module holding the unoptimized function for one contract.
    const Lowered = struct {
        ctx: c.ContextRef,
        module: c.ModuleRef,
        name: [32]u8,
        uses_keccak: bool,
        uses_frame_env: bool,
        uses_tx_env: bool,
        env_mask: analysis.EnvMask,

        fn dispose(self: Lowered) void {
            c.LLVMDisposeModule(self.module);
            c.LLVMContextDispose(self.ctx);
        }

        fn symbol(self: *const Lowered) [*:0]const u8 {
            return @ptrCast(&self.name);
        }
    };

    /// Analyzes `code` and emits its IR. Null when the code is ineligible.
    fn lower(self: *Engine, code: []const u8, options: options_mod.Options) Error!?Lowered {
        const kinds = analysis.kindTable(options);
        var an: analysis.Analysis = .{ .call_scan = self.config.call_scan };
        defer an.deinit(self.allocator);
        if (!try analysis.analyze(self.allocator, code, &kinds, &an)) return null;
        var plans = prepass.plan(self.allocator, code, &kinds, &an, .{
            .carry_depth = self.config.carry_depth,
            .guess_jumps = self.config.guess_jumps,
        }) catch |err| switch (err) {
            error.Layout => return error.InvalidIr,
            error.OutOfMemory => return error.OutOfMemory,
        };
        defer plans.deinit(self.allocator);

        self.serial += 1;
        var lowered = Lowered{
            .ctx = undefined,
            .module = undefined,
            .name = @splat(0),
            .uses_keccak = an.uses_keccak,
            .uses_frame_env = an.uses_frame_env,
            .uses_tx_env = an.uses_tx_env,
            .env_mask = an.env_mask,
        };
        _ = std.fmt.bufPrint(lowered.name[0..31], "g{d}", .{self.serial}) catch return error.InvalidIr;
        lowered.ctx = c.LLVMContextCreate();
        lowered.module = c.LLVMModuleCreateWithNameInContext(lowered.symbol(), lowered.ctx);
        errdefer lowered.dispose();
        c.LLVMSetTarget(lowered.module, self.triple);
        c.LLVMSetModuleDataLayout(lowered.module, self.layout);
        try self.emitFunction(lowered.ctx, lowered.module, lowered.symbol(), code, &kinds, &an, &plans, options);
        return lowered;
    }

    fn build(self: *Engine, code: []const u8, options: options_mod.Options) Error!?Code {
        const started = nowNs();
        const lowered = (try self.lower(code, options)) orelse return null;
        var owned = true;
        defer if (owned) lowered.dispose();
        const emitted = nowNs();
        try self.optimize(lowered.module);
        const optimized = nowNs();
        self.dumpForDiagnostics(lowered.module);

        const safe_ctx = c.LLVMOrcCreateNewThreadSafeContextFromLLVMContext(lowered.ctx);
        const safe_module = c.LLVMOrcCreateNewThreadSafeModule(lowered.module, safe_ctx);
        c.LLVMOrcDisposeThreadSafeContext(safe_ctx);
        owned = false;
        const entry = try self.link(safe_module, lowered.symbol());
        self.stats.emit_ns += emitted - started;
        self.stats.opt_ns += optimized - emitted;
        self.stats.codegen_ns += nowNs() - optimized;
        self.stats.object_bytes += self.last_object;
        return .{
            .entry = entry.entry,
            .tracker = entry.tracker,
            .uses_keccak = lowered.uses_keccak,
            .uses_frame_env = lowered.uses_frame_env,
            .uses_tx_env = lowered.uses_tx_env,
            .env_mask = lowered.env_mask,
        };
    }

    /// Writes the optimized module to `$GUILLOTINE_LLVM_DUMP.<serial>.ll`
    /// when that environment variable is set. A tuning aid.
    fn dumpForDiagnostics(self: *Engine, module: c.ModuleRef) void {
        const prefix = std.c.getenv("GUILLOTINE_LLVM_DUMP") orelse return;
        var path: [512]u8 = @splat(0);
        _ = std.fmt.bufPrint(path[0..511], "{s}.{d}.ll", .{ std.mem.span(prefix), self.serial }) catch return;
        var message: ?[*:0]u8 = null;
        if (c.LLVMPrintModuleToFile(module, @ptrCast(&path), &message) != 0) log.warn("IR dump failed", .{});
        if (message) |text| c.LLVMDisposeMessage(text);
    }

    /// The textual IR of `code`, before or after the pass pipeline, owned by
    /// `allocator`. Null when the code is ineligible. For tests and tuning.
    pub fn printIr(
        self: *Engine,
        allocator: std.mem.Allocator,
        code: []const u8,
        options: options_mod.Options,
        optimized: bool,
    ) Error!?[]u8 {
        const lowered = (try self.lower(code, options)) orelse return null;
        defer lowered.dispose();
        if (optimized) try self.optimize(lowered.module);
        const text = c.LLVMPrintModuleToString(lowered.module);
        defer c.LLVMDisposeMessage(text);
        return try allocator.dupe(u8, std.mem.span(text));
    }

    fn emitFunction(
        self: *Engine,
        ctx: c.ContextRef,
        module: c.ModuleRef,
        name: [*:0]const u8,
        code: []const u8,
        kinds: *const analysis.KindTable,
        an: *const analysis.Analysis,
        plans: *const prepass.Plans,
        options: options_mod.Options,
    ) Error!void {
        const builder = c.LLVMCreateBuilderInContext(ctx);
        defer c.LLVMDisposeBuilder(builder);
        const ptr = c.LLVMPointerTypeInContext(ctx, 0);
        const params = [_]c.TypeRef{ptr};
        const fn_ty = c.LLVMFunctionType(c.LLVMIntTypeInContext(ctx, 32), &params, 1, 0);
        const func = c.LLVMAddFunction(module, name, fn_ty);
        var emitter = emit_mod.Emitter{
            .allocator = self.allocator,
            .ir = ir_mod.Ir.init(ctx, module, builder, func),
            .code = code,
            .kinds = kinds,
            .an = an,
            .plans = plans,
            .config = .{
                .count_budget = options.instruction_budget,
                .exp_byte_gas = options.exp_byte_gas,
                .preserve_stack = self.config.preserve_stack,
                .inline_return = options.inline_return,
            },
        };
        defer emitter.deinit();
        const ir = &emitter.ir;
        c.LLVMAddAttributeAtIndex(func, c.attribute_function_index, ir.enumAttr("nounwind", 0));
        for ([_][]const u8{ "noalias", "nonnull", "noundef" }) |attr| {
            c.LLVMAddAttributeAtIndex(func, 1, ir.enumAttr(attr, 0));
        }
        c.LLVMAddAttributeAtIndex(func, 1, ir.enumAttr("dereferenceable", @sizeOf(root.JitContext)));
        c.LLVMAddAttributeAtIndex(func, 1, ir.enumAttr("align", @alignOf(root.JitContext)));
        emitter.generate() catch |err| switch (err) {
            error.Layout => return error.InvalidIr,
            error.OutOfMemory => return error.OutOfMemory,
            error.UnsupportedOpcode => return error.UnsupportedOpcode,
        };
        if (!self.config.verify) return;
        var message: ?[*:0]u8 = null;
        const broken = c.LLVMVerifyModule(module, .return_status, &message) != 0;
        if (message) |text| {
            if (broken) log.err("Tier 3 emitted invalid IR: {s}", .{std.mem.span(text)});
            c.LLVMDisposeMessage(text);
        }
        if (broken) return error.InvalidIr;
    }

    fn optimize(self: *Engine, module: c.ModuleRef) Error!void {
        const pipeline = pipelineOf(self.config);
        if (c.LLVMRunPasses(module, pipeline, self.machine, self.pass_options)) |err| {
            report("pass pipeline failed", err);
            return error.PassFailure;
        }
    }

    const Linked = struct { entry: EntryFn, tracker: c.OrcResourceTrackerRef };

    fn link(self: *Engine, module: c.OrcThreadSafeModuleRef, name: [*:0]const u8) Error!Linked {
        const tracker = c.LLVMOrcJITDylibCreateResourceTracker(self.dylib);
        if (c.LLVMOrcLLJITAddLLVMIRModuleWithRT(self.jit, tracker, module)) |err| {
            report("adding the module failed", err);
            c.LLVMOrcDisposeThreadSafeModule(module);
            c.LLVMOrcReleaseResourceTracker(tracker);
            return error.LinkFailure;
        }
        var address: c.OrcExecutorAddress = 0;
        self.last_object = 0;
        if (c.LLVMOrcLLJITLookup(self.jit, &address, name)) |err| {
            report("code generation failed", err);
            if (c.LLVMOrcResourceTrackerRemove(tracker)) |remove_err| report("code removal failed", remove_err);
            c.LLVMOrcReleaseResourceTracker(tracker);
            return error.LinkFailure;
        }
        if (address == 0) {
            if (c.LLVMOrcResourceTrackerRemove(tracker)) |remove_err| report("code removal failed", remove_err);
            c.LLVMOrcReleaseResourceTracker(tracker);
            return error.LinkFailure;
        }
        return .{ .entry = @ptrFromInt(@as(usize, @intCast(address))), .tracker = tracker };
    }
};
