//! Tier 2 versus Tier 3 (LLVM) microbenchmark.
//!
//! Runs the contract workloads of `workloads.zig` (Fibonacci, Factorial,
//! BubbleSort, Keccak-loop, Uniswap-like-swap, ERC20 mint and transfer,
//! ten-thousand-hashes, SnailTracer) on one `Evm` per native tier and
//! prints, per workload and tier: the first call (compile plus run), the
//! median steady-state call, and what the compiler spent.
//!
//!   zig build bench-tier3 -Dllvm-jit=true -Dllvm-prefix=<LLVM 23> -- [--iterations N]
//!       [--filter text] [--variants tier1,tier2,fast,o1,o2,o3] [--codegen less|default|aggressive]
//!       [--no-call-scan]
//!
//! Every tier must return the interpreter's gas and output for a workload,
//! or the run fails.

const std = @import("std");
const builtin = @import("builtin");
const evm = @import("guillotine");
const workloads = @import("workloads.zig");
const paths = @import("bench_options");

const Variant = enum { tier1, tier2, fast, o1, o2, o3 };

const Options = struct {
    iterations: usize = 21,
    filter: ?[]const u8 = null,
    variants: []const u8 = "tier1,tier2,fast,o1,o2,o3",
    codegen: []const u8 = "default",
    carry: u8 = 32,
    pipeline: ?[]const u8 = null,
    guess: bool = false,
    call_scan: bool = true,
};

const Measured = struct {
    gas_used: u64,
    output_hash: u64,
    first_ns: u64,
    median_ns: u64,
    compile: ?CompileStats = null,
};

const CompileStats = struct { emit_ns: u64, opt_ns: u64, codegen_ns: u64, object_bytes: u64, installed: u64 };

fn Runner(comptime profile: workloads.Profile) type {
    return struct {
        const gas_limit: u64 = if (profile == .suite) paths.gas_limit else workloads.uncapped_gas_limit;
        const fork_name = if (profile == .suite) paths.hardfork else "PRAGUE";
        const hardfork = std.meta.stringToEnum(evm.Hardfork, fork_name) orelse @compileError("unknown benchmark hardfork");
        const Plain = evm.Evm(.{ .eips = .{ .hardfork = hardfork }, .block_gas_limit = gas_limit });
        const Jitted = evm.Evm(.{
            .eips = .{ .hardfork = hardfork },
            .block_gas_limit = gas_limit,
            .enable_jit = true,
            .tier_policy = .eager,
        });
        const Address = evm.Primitives.Address;
        const caller = Address.fromU256(0x1000);
        const contract = Address.fromU256(0x1001);
        const child = Address.fromU256(0x2000);

        fn loadFixture(io: std.Io, allocator: std.mem.Allocator, name: []const u8, file: []const u8) ![]u8 {
            const path = try std.Io.Dir.path.join(allocator, &.{ paths.fixture_directory, name, file });
            defer allocator.free(path);
            const hex = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(2 * 1024 * 1024));
            defer allocator.free(hex);
            return workloads.decodeHex(allocator, hex);
        }

        fn blockInfo() evm.BlockInfo {
            var block = evm.BlockInfo.init();
            block.gas_limit = gas_limit;
            block.number = 24_000_000;
            block.timestamp = 1_800_000_000;
            return block;
        }

        const Setup = struct { target: Address, input: []const u8 };

        /// Installs the workload's contract in `database`; deployment runs untimed in the interpreter.
        fn setup(io: std.Io, allocator: std.mem.Allocator, database: *evm.Database, workload: workloads.Workload) !Setup {
            try database.set_account(caller.bytes, .{
                .balance = std.math.maxInt(u256),
                .nonce = 0,
                .code_hash = @as([32]u8, @splat(0)),
                .storage_root = @as([32]u8, @splat(0)),
            });
            const child_hash = try database.set_code(&.{ 0x60, 42, 0x60, 0, 0x52, 0x60, 32, 0x60, 0, 0xf3 });
            try database.set_account(child.bytes, .{
                .balance = 0,
                .nonce = 1,
                .code_hash = child_hash,
                .storage_root = @as([32]u8, @splat(0)),
            });
            switch (workload.source) {
                .bytecode => |code| {
                    const hash = try database.set_code(code);
                    try database.set_account(contract.bytes, .{
                        .balance = 0,
                        .nonce = 1,
                        .code_hash = hash,
                        .storage_root = @as([32]u8, @splat(0)),
                    });
                    return .{ .target = contract, .input = workload.input };
                },
                .fixture => |name| {
                    const initcode = try loadFixture(io, allocator, name, "bytecode.txt");
                    const deployer = try allocator.create(Plain);
                    const block = blockInfo();
                    deployer.* = try Plain.init(allocator, database, block, .{
                        .gas_limit = gas_limit,
                        .coinbase = block.coinbase,
                        .chain_id = 1,
                    }, 0, caller);
                    defer deployer.deinit();
                    var deployment = deployer.call(.{ .create = .{
                        .caller = caller,
                        .value = 0,
                        .init_code = initcode,
                        .gas = gas_limit,
                    } });
                    defer deployment.deinit(allocator);
                    if (!deployment.success) return error.DeploymentFailed;
                    const target = deployment.created_address orelse return error.MissingCreatedAddress;
                    return .{ .target = target, .input = try loadFixture(io, allocator, name, "calldata.txt") };
                },
                else => return error.UnsupportedWorkload,
            }
        }

        fn tier3Config(variant: Variant, options: Options) !Jitted.JitBridge.jit.llvm.Config {
            const llvm = Jitted.JitBridge.jit.llvm;
            const opt: llvm.OptLevel = switch (variant) {
                .fast => .fast,
                .o1 => .o1,
                .o2 => .o2,
                .o3 => .o3,
                else => return .{},
            };
            if (!llvm.enabled) return error.LlvmJitNotBuilt;
            const Codegen = @TypeOf(@as(llvm.engine.Config, .{}).codegen);
            const codegen = std.meta.stringToEnum(Codegen, options.codegen) orelse return error.UnknownCodegenLevel;
            const pipeline: ?[:0]const u8 = if (options.pipeline) |text|
                try std.heap.c_allocator.dupeSentinel(u8, text, 0)
            else
                null;
            return .{ .standalone = true, .engine = .{
                .opt = opt,
                .pipeline = pipeline,
                .codegen = codegen,
                .preserve_stack = false,
                .carry_depth = options.carry,
                .guess_jumps = options.guess,
                .call_scan = options.call_scan,
            } };
        }

        fn measure(
            comptime Vm: type,
            io: std.Io,
            allocator: std.mem.Allocator,
            workload: workloads.Workload,
            variant: Variant,
            options: Options,
        ) !Measured {
            const database = try allocator.create(evm.Database);
            database.* = evm.Database.init(allocator);
            defer database.deinit();
            const ready = try setup(io, allocator, database, workload);
            const machine = try allocator.create(Vm);
            const block = blockInfo();
            machine.* = try Vm.init(allocator, database, block, .{
                .gas_limit = gas_limit,
                .coinbase = block.coinbase,
                .chain_id = 1,
            }, 0, caller);
            defer machine.deinit();
            if (comptime Vm.JitBridge != void) {
                const Bridge = Vm.JitBridge;
                machine.jit_bridge.deinit();
                machine.jit_bridge.cache = try Bridge.jit.JitCache.init(allocator, .{
                    .capacity = 64,
                    .hot_threshold = 1,
                    .options = Bridge.options,
                    .content_addressed = true,
                    .tier3 = try tier3Config(variant, options),
                });
            }
            const params = Vm.CallParams{ .call = .{
                .caller = caller,
                .to = ready.target,
                .value = 0,
                .input = ready.input,
                .gas = gas_limit,
            } };
            const samples = try allocator.alloc(u64, options.iterations);
            var first_ns: u64 = 0;
            var gas_used: u64 = 0;
            var output_hash: u64 = 0;
            for (0..options.iterations + 1) |index| {
                const start = std.Io.Timestamp.now(io, .awake);
                var result = machine.simulate(params);
                const elapsed: u64 = @intCast(start.durationTo(std.Io.Timestamp.now(io, .awake)).nanoseconds);
                defer result.deinit(allocator);
                if (!result.success) return error.ExecutionFailed;
                const hash = std.hash.Wyhash.hash(0, result.output);
                if (index == 0) {
                    first_ns = elapsed;
                    gas_used = gas_limit - result.gas_left;
                    output_hash = hash;
                    continue;
                }
                if (gas_limit - result.gas_left != gas_used or hash != output_hash) return error.NonDeterministicExecution;
                samples[index - 1] = elapsed;
            }
            std.mem.sort(u64, samples, {}, std.sort.asc(u64));
            var measured = Measured{
                .gas_used = gas_used,
                .output_hash = output_hash,
                .first_ns = first_ns,
                .median_ns = samples[samples.len / 2],
            };
            if (comptime Vm.JitBridge != void) {
                if (machine.jit_bridge.stats.native_frames == 0) return error.NothingRanNatively;
                if (machine.jit_bridge.cache) |*cache| {
                    if (cache.tier3) |service| {
                        const stats = service.stats();
                        measured.compile = .{
                            .emit_ns = stats.emit_ns,
                            .opt_ns = stats.opt_ns,
                            .codegen_ns = stats.codegen_ns,
                            .object_bytes = stats.object_bytes,
                            .installed = cache.tier3_stats.installed,
                        };
                    }
                }
            }
            return measured;
        }

        fn run(io: std.Io, out: *std.Io.Writer, workload: workloads.Workload, variants: []const Variant, options: Options) !void {
            var reference: ?Measured = null;
            var tier2_ns: u64 = 0;
            for (variants) |variant| {
                var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
                defer arena.deinit();
                const allocator = arena.allocator();
                const measured = if (variant == .tier1)
                    try measure(Plain, io, allocator, workload, variant, options)
                else
                    try measure(Jitted, io, allocator, workload, variant, options);
                if (reference) |want| {
                    if (want.gas_used != measured.gas_used or want.output_hash != measured.output_hash) return error.TierMismatch;
                } else reference = measured;
                if (variant == .tier2) tier2_ns = measured.median_ns;
                const ms = @as(f64, @floatFromInt(measured.median_ns)) / 1e6;
                const mgas = @as(f64, @floatFromInt(measured.gas_used)) * 1e3 / @as(f64, @floatFromInt(measured.median_ns));
                const versus: f64 = if (tier2_ns == 0)
                    0
                else
                    @as(f64, @floatFromInt(tier2_ns)) / @as(f64, @floatFromInt(measured.median_ns));
                try out.print("{s:<28} {s:<6} gas={d:<11} median_ms={d:<10.4} mgas_s={d:<9.1} x_tier2={d:<6.3} first_ms={d:<10.3}", .{
                    workload.name,
                    @tagName(variant),
                    measured.gas_used,
                    ms,
                    mgas,
                    versus,
                    @as(f64, @floatFromInt(measured.first_ns)) / 1e6,
                });
                if (measured.compile) |compile| {
                    try out.print(" emit_ms={d:.2} opt_ms={d:.2} codegen_ms={d:.2} object_bytes={d} programs={d}", .{
                        @as(f64, @floatFromInt(compile.emit_ns)) / 1e6,
                        @as(f64, @floatFromInt(compile.opt_ns)) / 1e6,
                        @as(f64, @floatFromInt(compile.codegen_ns)) / 1e6,
                        compile.object_bytes,
                        compile.installed,
                    });
                }
                try out.writeAll("\n");
                try out.flush();
            }
        }
    };
}

fn parse(args: []const []const u8) !Options {
    var options = Options{};
    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        const has_value = index + 1 < args.len;
        if (std.mem.eql(u8, arg, "--iterations") and has_value) {
            index += 1;
            options.iterations = try std.fmt.parseInt(usize, args[index], 10);
        } else if (std.mem.eql(u8, arg, "--filter") and has_value) {
            index += 1;
            options.filter = args[index];
        } else if (std.mem.eql(u8, arg, "--variants") and has_value) {
            index += 1;
            options.variants = args[index];
        } else if (std.mem.eql(u8, arg, "--codegen") and has_value) {
            index += 1;
            options.codegen = args[index];
        } else if (std.mem.eql(u8, arg, "--guess")) {
            options.guess = true;
        } else if (std.mem.eql(u8, arg, "--no-call-scan")) {
            options.call_scan = false;
        } else if (std.mem.eql(u8, arg, "--carry") and has_value) {
            index += 1;
            options.carry = try std.fmt.parseInt(u8, args[index], 10);
        } else if (std.mem.eql(u8, arg, "--pipeline") and has_value) {
            index += 1;
            options.pipeline = args[index];
        } else return error.UnknownArgument;
    }
    if (options.iterations == 0) return error.NoIterations;
    return options;
}

fn runAll(io: std.Io, process_args: std.process.Args) !void {
    if (builtin.mode != .fast) return error.ReleaseFastRequired;
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const options = try parse(try process_args.toSlice(allocator));
    var variants: std.ArrayList(Variant) = .empty;
    var names = std.mem.tokenizeScalar(u8, options.variants, ',');
    while (names.next()) |name| {
        try variants.append(allocator, std.meta.stringToEnum(Variant, name) orelse return error.UnknownVariant);
    }
    var buffer: [8192]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buffer);
    const out = &stdout.interface;
    for (try workloads.build(allocator)) |workload| {
        if (!std.mem.eql(u8, workload.category, "contract")) continue;
        if (options.filter) |text| {
            if (std.mem.indexOf(u8, workload.name, text) == null) continue;
        }
        switch (workload.profile) {
            .suite => try Runner(.suite).run(io, out, workload, variants.items, options),
            .uncapped => try Runner(.uncapped).run(io, out, workload, variants.items, options),
        }
    }
}

const Context = struct { io: std.Io, args: std.process.Args, err: ?anyerror = null };

fn entry(context: *Context) void {
    runAll(context.io, context.args) catch |err| {
        context.err = err;
    };
}

pub fn main(init: std.process.Init) void {
    var context = Context{ .io = init.io, .args = init.minimal.args };
    // The EVM recurses natively through nested calls, so it runs on a large stack.
    const thread = std.Thread.spawn(.{ .stack_size = 256 * 1024 * 1024 }, entry, .{&context}) catch std.process.exit(2);
    thread.join();
    if (evm.Evm(.{ .enable_jit = true }).JitBridge.jit.llvm.enabled and init.environ_map.get("GUILLOTINE_LLVM_ARGS") != null) {
        evm.Evm(.{ .enable_jit = true }).JitBridge.jit.llvm.engine.shutdown();
    }
    const err = context.err orelse return;
    var buffer: [512]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(init.io, &buffer);
    stderr.interface.print("guillotine-bench-tier3: {s}\n", .{@errorName(err)}) catch std.process.exit(2);
    stderr.interface.flush() catch std.process.exit(2);
    std.process.exit(1);
}
