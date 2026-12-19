//! Bounded cache of compiled programs with a separate decaying hotness directory.
//!
//! Key: the caller's 32-byte code hash plus `Options.bits()`. Compiled code
//! embeds its options (opcode set, EXP byte gas), so the same bytecode under
//! two forks is two entries.
//!
//! Separation: cold and ineligible code is tracked in a 4-way set-associative
//! hotness directory sized independently of `capacity`. Only compiled programs
//! occupy the `capacity`-entry compiled cache, so cold scans and ineligible
//! contracts never evict compiled native code.
//!
//! Admission & Eviction: when the compiled cache is not full, eligible code
//! compiles on the hit that reaches `hot_threshold`. When full and
//! `hot_threshold == 1`, the least recently used unpinned entry is replaced.
//! When full and `hot_threshold > 1`, a small LRU-tail sample picks the
//! lowest-frequency unpinned victim and admits the candidate only when its
//! decayed hit count strictly exceeds the victim's, preventing compilation
//! thrashing. Periodic right-shift aging lets newly hot contracts eventually
//! replace stale ones.

const std = @import("std");
const builtin = @import("builtin");
const analysis = @import("analysis.zig");
const compiler = @import("compiler.zig");
const async_compiler = @import("async_compiler.zig");
const jit_mem = @import("jit_mem.zig");
const options_mod = @import("options.zig");
const audit = @import("audit.zig");
const template = @import("template.zig");
const llvm = @import("tier3/root.zig");
const tier_policy = @import("tier_policy.zig");
const invariant = @import("invariant.zig");

const log = std.log.scoped(.jit_cache);
const Options = options_mod.Options;

pub const Program = compiler.Program;

/// Low-overhead unprivileged hardware tick counter for online Ski-Rental JIT
/// admission (no syscall on x86-64 or AArch64).
pub inline fn readTicks() u64 {
    return switch (comptime builtin.cpu.arch) {
        .x86_64 => blk: {
            var lo: u32 = undefined;
            var hi: u32 = undefined;
            asm volatile ("rdtsc"
                : [lo] "={eax}" (lo),
                  [hi] "={edx}" (hi),
            );
            break :blk (@as(u64, hi) << 32) | lo;
        },
        .aarch64 => asm volatile ("mrs %[ret], cntvct_el0"
            : [ret] "=r" (-> u64),
        ),
        else => audit.nowNs(),
    };
}

/// Shift applied to raw hardware ticks before storing in 32-bit `HotSlot.hits`.
/// On x86-64 (~2-5 GHz TSC), shifting by 4 (units of 16 cycles ≈ 5 ns) keeps
/// `u32` range above 20 seconds while preserving sub-10ns precision. On AArch64
/// (24-100 MHz `cntvct_el0`), shift 0 avoids truncating short calls.
pub const tick_shift: u6 = if (builtin.cpu.arch == .x86_64) 4 else 0;

pub const AdmissionPolicy = tier_policy.AdmissionPolicy;
pub const TierPolicy = tier_policy.TierPolicy;

pub const Config = struct {
    capacity: usize = 64,
    hot_threshold: u32 = 2,
    /// Optional bytecode-size cost scaling (call_count mode): when > 0, effective
    /// admission threshold is `hot_threshold + code.len / bytes_per_hit`.
    bytes_per_hit: u32 = 0,
    /// Optional minimum bytecode length for JIT admission (skips tiny forwarding stubs/proxies).
    min_code_bytes: u32 = 0,
    /// Longest bytecode eligible for JIT admission (0 = the backend's limit).
    max_compile_code_bytes: u32 = 0,
    /// Admission policy governing when cold contracts promote to Tier 2 JIT.
    admission: AdmissionPolicy = .call_count,
    /// Minimum cumulative exclusive self-gas before compilation in `.self_gas` mode.
    gas_min: u64 = 500_000,
    /// Additional exclusive self-gas required per bytecode byte in `.self_gas` mode.
    gas_per_byte: u64 = 512,
    /// Break-even Ski-Rental multiplier in tenths for `.ski_rental_ticks` mode
    /// (e.g. `30` = 3.0× estimated compile ticks, 2-competitive for ~1.5× speedup).
    ski_mult_x10: u32 = 30,
    /// Effective bytecode length floor used for compile-cost estimation so tiny
    /// contracts/system contracts cannot compile on trivial accumulated work.
    compile_floor_bytes: u32 = 512,
    /// Budget on total live logical compiled machine-code bytes (0 = unbounded).
    /// When exceeded, coldest unpinned entries are evicted before admitting new
    /// compiled code. Note: on slab-backed platforms `ExecPool` maps executable
    /// memory in fixed 2 MiB slab chunks that unmap once all programs
    /// in a slab are released.
    max_code_bytes: usize = 0,
    /// Background compilation threads (0 = synchronous 1T; 1..8 = async off-thread compile).
    /// Non-zero values require `bg_allocator` (or `allocator` when null) to be thread-safe
    /// (e.g. `smp_allocator`, `c_allocator`, or `std.testing.allocator`).
    bg_workers: usize = 0,
    /// Optional thread-safe allocator dedicated to background worker threads.
    /// Defaults to the cache's `allocator` when null.
    bg_allocator: ?std.mem.Allocator = null,
    /// Bounded pending job queue capacity when `bg_workers > 0` (0 uses default 256).
    bg_queue_capacity: usize = 0,
    /// Optional compute-gas weighting shift for `recordGas`: adds `min(gas >> shift, 1024)`
    /// credits to the contract's hotness counter (0 = disabled, pure call-count admission).
    gas_weight_shift: u6 = 0,
    options: Options = .{},
    /// The caller guarantees that the hash it presents is a collision-resistant
    /// digest of the code (the EVM stores code under its keccak256). A compiled
    /// hit then checks the length only instead of comparing every byte.
    content_addressed: bool = false,
    /// When true, records `last_compile_ns` around cold compilations (used by JIT audit).
    record_compile_timing: bool = false,
    /// When true, detects structural `PUSH32`-immutable / CBOR clone families,
    /// pools their admission work, compiles one shared parameterized template per
    /// family, and binds subsequent clones on call #1 with zero per-clone compiles.
    enable_templates: bool = false,
    /// Aggressive Ski-Rental multiplier in tenths when `bg_workers > 0`
    /// (`2` = 0.2x estimated compile ticks; safe because foreground compile stall is 0).
    async_ski_mult_x10: u32 = 2,
    /// Tier 3 (LLVM) promotion of compiled programs. Ignored unless the build
    /// links LLVM (`llvm.enabled`) and the backend maps native code.
    tier3: llvm.Config = .{},

    /// The cache configuration that enforces `policy`. An eager policy
    /// (`call_threshold <= 1`) counts calls, has no size floor, compiles
    /// synchronously and shares no templates. Background compilation allocates
    /// from `smp_allocator`, which is thread-safe whatever allocator the cache
    /// itself uses.
    pub fn fromPolicy(policy: TierPolicy, options: Options) Config {
        const eager = policy.isEager();
        const workers = policy.effectiveWorkers();
        return .{
            .capacity = policy.cache_capacity,
            .hot_threshold = @max(policy.call_threshold, 1),
            .bytes_per_hit = if (eager) 0 else policy.bytes_per_hit,
            .min_code_bytes = policy.effectiveMinCodeBytes(),
            .max_compile_code_bytes = policy.max_code_bytes,
            .admission = policy.effectiveAdmission(),
            .gas_min = policy.gas_min,
            .gas_per_byte = policy.gas_per_byte,
            .ski_mult_x10 = policy.ski_mult_x10,
            .compile_floor_bytes = policy.compile_floor_bytes,
            .max_code_bytes = policy.max_native_bytes,
            .bg_workers = workers,
            .bg_allocator = if (builtin.single_threaded) null else std.heap.smp_allocator,
            .gas_weight_shift = policy.gas_weight_shift,
            .enable_templates = !eager and policy.enable_templates,
            .async_ski_mult_x10 = policy.async_ski_mult_x10,
            .options = options,
        };
    }
};

/// Where a compiled entry stands with Tier 3.
const Tier3State = enum(u8) {
    /// Running Tier 2 code; not yet hot enough for LLVM.
    cold,
    /// Handed to a background worker.
    queued,
    /// `program.entry` points at LLVM code.
    done,
    /// LLVM could not compile it; it stays on Tier 2.
    failed,
};

pub const Tier3Stats = struct {
    /// Entries whose entry pointer now targets LLVM code.
    installed: u64 = 0,
    /// Compilations that failed or found the code ineligible.
    failed: u64 = 0,
    /// Background results that arrived after their entry was evicted.
    stale: u64 = 0,
    /// Promotions deferred because the worker queue was full.
    deferred: u64 = 0,
};

/// Largest supported `capacity`: entry numbers and slot counts stay in u32.
pub const max_capacity = 1 << 30;

/// Compiles to mapped native code. Available on supported native hosts only.
pub const NativeBackend = struct {
    pub const Program = compiler.Program;
    pub const Error = compiler.CompileError;
    pub const available = compiler.native_supported;
    pub const compile = compiler.compile;
    /// A program owns mapped memory only, so compilation may use the cache's
    /// scratch arena for all of its temporary buffers.
    pub const scratch_compiles = true;

    pub fn destroy(program: *compiler.Program, allocator: std.mem.Allocator) void {
        _ = allocator;
        program.deinit();
    }

    pub fn byteSize(program: *const compiler.Program) usize {
        return program.mem.bytes.len;
    }
};

/// Compiles to unmapped machine code. Available on every host.
pub const AssemblyBackend = struct {
    pub const Program = compiler.Assembly;
    pub const Error = compiler.AssembleError;
    pub const available = true;
    pub const compile = compiler.assemble;
    /// The assembly owns its words, which must outlive the compilation.
    pub const scratch_compiles = false;

    pub fn destroy(program: *compiler.Assembly, allocator: std.mem.Allocator) void {
        program.deinit(allocator);
    }

    pub fn byteSize(program: *const compiler.Assembly) usize {
        return program.bytes().len;
    }
};

pub const JitCache = Cache(NativeBackend);
pub const AssemblyCache = Cache(AssemblyBackend);

const none = std.math.maxInt(u32);
/// Per compiled entry: its neighbours in the recency list and its index slot.
const Link = struct { newer: u32, older: u32, slot: u32 };
/// Direct-mapped recent-hit cache slot storing the tag alongside the entry index
/// (or template alias index when `is_alias` is true) so misses reject in L1
/// without dereferencing `entries[idx]`.
const RecentSlot = struct { tag: u64 = 0, idx: u32 = none, is_alias: bool = false };
/// 4 ways × 16 bytes = one 64-byte cache line per hotness set.
const hot_ways = 4;
const HotSlot = struct {
    tag: u64 = 0,
    /// In `.call_count`: invocation count.
    /// In `.self_gas`: decayed exclusive self-gas >> 3.
    /// In `.ski_rental_ticks`: decayed exclusive interpreter ticks >> tick_shift.
    hits: u32 = 0,
    /// Completed call count (clamped at maxInt(u16)), used in work-budget modes.
    calls: u16 = 0,
    ineligible: bool = false,
    queued: bool = false,
};
comptime {
    if (@sizeOf(HotSlot) != 16) @compileError("HotSlot must remain 16 bytes (4 ways per 64B cache line)");
}
const HotSet = [hot_ways]HotSlot;
/// Number of unpinned entries sampled from the LRU tail during frequency-gated eviction.
const evict_sample_len: usize = 8;
const recent_len: usize = 512;

inline fn recentIndex(hash: *const [32]u8) usize {
    return @as(usize, hash[0]) | (@as(usize, hash[1] & 1) << 8);
}

pub fn Cache(comptime Backend: type) type {
    return struct {
        allocator: std.mem.Allocator,
        config: Config,
        /// Per slot: the key tag. Meaningful only where `slots` is nonzero.
        tags: []u64,
        /// Per slot: entry number + 1, or 0 when the slot is empty.
        slots: []u32,
        /// Entries `[0..count)` hold allocated slots; live compiled programs have `live == true`.
        entries: []Entry,
        /// Per-entry generation counter bumped on eviction for O(1) template alias validation.
        entry_gens: []u32,
        /// Recency list threaded through live compiled entries, and each entry's slot.
        links: []Link,
        /// Separate 4-way set-associative directory for cold/ineligible hit tracking.
        hot_sets: []HotSet,
        /// Optional structural clone template directory and alias table.
        templates: ?template.TemplateStore = null,
        /// 64 minus log2 of the compiled index slot count.
        home_shift: u6,
        /// Mask for `hot_sets` indexing (`hot_sets.len - 1`).
        hot_mask: usize,
        /// Lookups between periodic right-shift aging sweeps.
        decay_interval: u32,
        lookups_since_decay: u32 = 0,
        /// Precomputed options bits and opcode kind table for `config.options`.
        default_options_bits: u64,
        default_kinds: analysis.KindTable,
        /// 512-entry direct-mapped fast-hit table indexed by 9 bits of `hash` to
        /// bypass open-addressed probing on repeated and ping-ponging calls.
        recent: [recent_len]RecentSlot = @splat(.{}),
        /// Temporary buffers of one compilation. Reset, with its memory kept,
        /// after each one, so later compilations allocate nothing.
        scratch: std.heap.ArenaAllocator,
        /// Shared executable slab pool for native code allocations.
        exec_pool: jit_mem.ExecPool,
        /// Optional off-thread compiler pool (NativeBackend only, when `bg_workers > 0`).
        async_pool: ?*async_compiler.AsyncCompiler = null,
        drain_buf: std.ArrayList(async_compiler.Result) = .empty,
        count: u32 = 0,
        /// Intrusive freelist of evicted entry slots (threaded via `links[idx].older`).
        free_head: u32 = none,
        newest: u32 = none,
        oldest: u32 = none,
        compiled_count: usize = 0,
        total_code_bytes: usize = 0,
        compiles: u64 = 0,
        compile_attempts: u64 = 0,
        evictions: u64 = 0,
        admission_rejects: u64 = 0,
        template_compiles: u64 = 0,
        template_binds: u64 = 0,
        template_widens: u64 = 0,
        last_compile_ns: u64 = 0,
        last_native_len: u32 = 0,
        last_mapped_len: u32 = 0,
        /// Self-calibrated EMA of `(compile_ticks >> tick_shift) * 256 / max(code_len, 256)`
        /// for `.ski_rental_ticks` mode (0 until the first native compile completes).
        ticks_per_byte_q8: u64 = 0,
        cal_samples: u32 = 0,
        async_submissions: u64 = 0,
        async_completions: u64 = 0,
        async_compile_failures: u64 = 0,
        active_bg_workers: usize = 0,
        /// Tier 3 compile service; null when Tier 3 is off.
        tier3: ?*llvm.Service = null,
        tier3_stats: Tier3Stats = .{},

        const Self = @This();
        /// True when this cache can run LLVM code: an LLVM build and mapped programs.
        const tiered = llvm.enabled and Backend == NativeBackend;

        const Entry = struct {
            hash: [32]u8,
            options_bits: u64,
            hot_tag: u64,
            hits: u32,
            /// Work credit added to `hits` on each native execution hit so resident
            /// entries accumulate in the same units as warming `HotSlot` candidates.
            work_per_hit: u32 = 1,
            program: Backend.Program,
            /// The bytes `program` was compiled from; owned when `!config.content_addressed`,
            /// empty when `config.content_addressed` (only `code_len` is checked).
            code: []const u8,
            code_len: usize = 0,
            /// Runs of `program` in progress (`pin`). A pinned entry is never
            /// evicted, so its code stays mapped while it executes.
            pins: u32 = 0,
            live: bool = false,
            /// True when this entry's native code is a shared parameterized template.
            is_template: bool = false,
            tier3: Tier3State = .cold,
            /// Recent native runs, halved by every aging sweep, for the Tier 3
            /// threshold. `hits` is in the admission policy's work units.
            runs: u32 = 0,
            /// Tier 3 code `program.entry` points at, once installed. The
            /// Tier 2 mapping in `program.mem` stays alive beside it: a frame
            /// that entered it before the swap is still running there.
            llvm_code: ?llvm.Handle = null,
        };

        pub fn init(allocator: std.mem.Allocator, config: Config) error{ InvalidConfig, OutOfMemory }!Self {
            if (config.capacity == 0 or config.capacity > max_capacity) return error.InvalidConfig;
            if (config.hot_threshold == 0) return error.InvalidConfig;
            if (config.bg_workers > async_compiler.max_workers) return error.InvalidConfig;
            const slot_count = @max(4, std.math.ceilPowerOfTwo(usize, config.capacity * 2) catch
                return error.InvalidConfig);
            const hot_set_count = computeHotSetCount(config.capacity);
            const tags = try allocator.alloc(u64, slot_count);
            errdefer allocator.free(tags);
            const slots = try allocator.alloc(u32, slot_count);
            errdefer allocator.free(slots);
            @memset(slots, 0);
            const entries = try allocator.alloc(Entry, config.capacity);
            errdefer allocator.free(entries);
            const entry_gens = try allocator.alloc(u32, config.capacity);
            errdefer allocator.free(entry_gens);
            @memset(entry_gens, 1);
            const links = try allocator.alloc(Link, config.capacity);
            errdefer allocator.free(links);
            const hot_sets = try allocator.alloc(HotSet, hot_set_count);
            errdefer allocator.free(hot_sets);
            @memset(hot_sets, @as(HotSet, @splat(.{})));
            var templates: ?template.TemplateStore = if (config.enable_templates and comptime Backend == NativeBackend)
                try template.TemplateStore.init(allocator)
            else
                null;
            errdefer if (templates) |*tpl| tpl.deinit();
            // Keep TinyLFU / work-budget aging half-life independent of cache capacity
            // so enlarging `capacity` (e.g. 256 -> 2048) never slows down aging and
            // admits lukewarm contracts that would otherwise have decayed away.
            const decay_interval: u32 = 131_072;
            const tier3 = try startTier3(config);
            errdefer if (comptime tiered) {
                if (tier3) |service| service.destroy();
            };
            var async_init_failures: u64 = 0;
            const pool: ?*async_compiler.AsyncCompiler = if (comptime Backend == NativeBackend and Backend.available and !builtin.single_threaded and builtin.target.os.tag != .freestanding) blk: {
                if (config.bg_workers == 0) break :blk null;
                const bg_alloc = config.bg_allocator orelse allocator;
                break :blk async_compiler.AsyncCompiler.init(
                    bg_alloc,
                    config.bg_workers,
                    config.bg_queue_capacity,
                ) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {
                        log.warn(
                            "async JIT pool init failed ({s}); falling back to synchronous compilation",
                            .{@errorName(err)},
                        );
                        async_init_failures = 1;
                        break :blk null;
                    },
                };
            } else null;
            return .{
                .allocator = allocator,
                .config = config,
                .tags = tags,
                .slots = slots,
                .entries = entries,
                .entry_gens = entry_gens,
                .links = links,
                .hot_sets = hot_sets,
                .templates = templates,
                .scratch = std.heap.ArenaAllocator.init(allocator),
                .exec_pool = jit_mem.ExecPool.init(allocator),
                .async_pool = pool,
                .tier3 = tier3,
                .async_compile_failures = async_init_failures,
                .active_bg_workers = if (pool != null) config.bg_workers else 0,
                .home_shift = @intCast(64 - @as(u7, std.math.log2_int(usize, slot_count))),
                .hot_mask = hot_set_count - 1,
                .decay_interval = decay_interval,
                .default_options_bits = config.options.bits(),
                .default_kinds = analysis.kindTable(config.options),
            };
        }

        fn startTier3(config: Config) error{ InvalidConfig, OutOfMemory }!?*llvm.Service {
            if (comptime !tiered) return null;
            if (config.tier3.mode == .off and !config.tier3.standalone) return null;
            return llvm.Service.create(config.tier3) catch |err| switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.InvalidConfig,
            };
        }

        fn computeHotSetCount(capacity: usize) usize {
            if (capacity <= 8) return 64;
            const desired = @max(capacity * 4, 2048);
            const capped = @min(desired, 16384);
            return std.math.ceilPowerOfTwo(usize, capped) catch 16384;
        }

        pub fn deinit(self: *Self) void {
            if (self.async_pool) |pool| {
                pool.deinit();
                self.async_pool = null;
            }
            const bg_alloc = self.bgAllocator();
            for (self.drain_buf.items) |*res| res.deinit(bg_alloc);
            self.drain_buf.deinit(self.allocator);
            for (self.entries[0..self.count]) |*entry| {
                if (entry.live) self.release(entry);
            }
            invariant.assert(self.compiled_count == 0, "JitCache deinit: compiled_count nonzero");
            invariant.assert(self.total_code_bytes == 0, "JitCache deinit: total_code_bytes nonzero");
            if (self.templates) |*tpl| {
                tpl.deinit();
                self.templates = null;
            }
            if (comptime tiered) {
                if (self.tier3) |service| service.destroy();
                self.tier3 = null;
            }
            self.exec_pool.deinit();
            self.scratch.deinit();
            self.allocator.free(self.tags);
            self.allocator.free(self.slots);
            self.allocator.free(self.entries);
            self.allocator.free(self.entry_gens);
            self.allocator.free(self.links);
            self.allocator.free(self.hot_sets);
            self.count = 0;
            self.free_head = none;
            self.recent = @splat(.{});
        }

        fn release(self: *Self, entry: *Entry) void {
            invariant.assert(entry.live, "JitCache release: entry is not live");
            invariant.assert(self.compiled_count > 0, "JitCache release: compiled_count underflow");
            if (comptime tiered) {
                if (entry.llvm_code) |handle| {
                    if (self.tier3) |service| service.release(handle);
                }
                entry.llvm_code = null;
            }
            self.total_code_bytes -|= Backend.byteSize(&entry.program);
            Backend.destroy(&entry.program, self.allocator);
            if (entry.code.len != 0) self.allocator.free(entry.code);
            entry.code = &.{};
            entry.code_len = 0;
            entry.live = false;
            self.compiled_count -= 1;
        }

        /// Mixes the first 8 hash bytes with the options for index probing.
        fn makeTag(hash: *const [32]u8, options_bits: u64) u64 {
            return std.mem.readInt(u64, hash[0..8], .little) ^ (options_bits *% 0x9E37_79B9_7F4A_7C15);
        }

        /// Non-zero 64-bit fingerprint over all 32 hash bytes and options for the hotness table.
        fn makeHotTag(hash: *const [32]u8, options_bits: u64) u64 {
            const w0 = std.mem.readInt(u64, hash[0..8], .little);
            const w1 = std.mem.readInt(u64, hash[8..16], .little);
            const w2 = std.mem.readInt(u64, hash[16..24], .little);
            const w3 = std.mem.readInt(u64, hash[24..32], .little);
            var h = w0 ^ (w1 *% 0x9E37_79B9_7F4A_7C15);
            h ^= w2 *% 0xBF58_476D_1CE4_E5B9;
            h ^= w3 *% 0x94D0_49BB_1331_11EB;
            h ^= options_bits *% 0xD6E8_FEB8_6659_FD93;
            h ^= h >> 30;
            h *%= 0xBF58_476D_1CE4_E5B9;
            h ^= h >> 27;
            return h | 1;
        }

        fn home(self: *const Self, tag: u64) usize {
            return @intCast((tag *% 0xD6E8_FEB8_6659_FD93) >> self.home_shift);
        }

        inline fn hashEq32(a: *const [32]u8, b: *const [32]u8) bool {
            const a0 = std.mem.readInt(u64, a[0..8], .little);
            const a1 = std.mem.readInt(u64, a[8..16], .little);
            const a2 = std.mem.readInt(u64, a[16..24], .little);
            const a3 = std.mem.readInt(u64, a[24..32], .little);
            const b0 = std.mem.readInt(u64, b[0..8], .little);
            const b1 = std.mem.readInt(u64, b[8..16], .little);
            const b2 = std.mem.readInt(u64, b[16..24], .little);
            const b3 = std.mem.readInt(u64, b[24..32], .little);
            return ((a0 ^ b0) | (a1 ^ b1) | (a2 ^ b2) | (a3 ^ b3)) == 0;
        }

        fn findSlot(self: *const Self, tag: u64, hash: *const [32]u8, options_bits: u64) ?usize {
            const mask = self.slots.len - 1;
            var slot = self.home(tag);
            while (self.slots[slot] != 0) : (slot = (slot + 1) & mask) {
                if (self.tags[slot] != tag) continue;
                const entry = &self.entries[self.slots[slot] - 1];
                if (entry.options_bits == options_bits and hashEq32(&entry.hash, hash)) return slot;
            }
            return null;
        }

        fn insertSlot(self: *Self, tag: u64, number: u32) void {
            invariant.assert(number < self.entries.len, "JitCache insertSlot: entry index out of range");
            const mask = self.slots.len - 1;
            var slot = self.home(tag);
            while (self.slots[slot] != 0) slot = (slot + 1) & mask;
            self.slots[slot] = number + 1;
            self.tags[slot] = tag;
            self.links[number].slot = @intCast(slot);
        }

        /// Empties `slot` and moves back every later slot of the same probe
        /// run that would otherwise be cut off from its home.
        fn removeSlot(self: *Self, slot: usize) void {
            const mask = self.slots.len - 1;
            var hole = slot;
            var next = slot;
            while (true) {
                next = (next + 1) & mask;
                if (self.slots[next] == 0) break;
                const origin = self.home(self.tags[next]);
                const stays = if (hole <= next) hole < origin and origin <= next else hole < origin or origin <= next;
                if (stays) continue;
                self.slots[hole] = self.slots[next];
                self.tags[hole] = self.tags[next];
                self.links[self.slots[hole] - 1].slot = @intCast(hole);
                hole = next;
            }
            self.slots[hole] = 0;
        }

        fn unlink(self: *Self, number: u32) void {
            const link = self.links[number];
            if (link.newer == none) self.newest = link.older else self.links[link.newer].older = link.older;
            if (link.older == none) self.oldest = link.newer else self.links[link.older].newer = link.newer;
        }

        fn linkNewest(self: *Self, number: u32) void {
            self.links[number].newer = none;
            self.links[number].older = self.newest;
            if (self.newest != none) self.links[self.newest].newer = number;
            self.newest = number;
            if (self.oldest == none) self.oldest = number;
        }

        fn promoteRecencyOnly(self: *Self, number: u32) void {
            if (self.newest != number) {
                self.unlink(number);
                self.linkNewest(number);
            }
        }

        fn promote(self: *Self, number: u32, tag: u64) void {
            self.promoteRecencyOnly(number);
            const rec = &self.recent[recentIndex(&self.entries[number].hash)];
            if (rec.is_alias or rec.idx != number or rec.tag != tag) {
                rec.* = .{ .tag = tag, .idx = number, .is_alias = false };
            }
        }

        fn hotSet(self: *Self, htag: u64) *HotSet {
            const idx = @as(usize, @truncate((htag *% 0x9E37_79B9_7F4A_7C15) >> 32)) & self.hot_mask;
            return &self.hot_sets[idx];
        }

        /// Looks up an existing slot in the hotness directory without mutating it.
        fn findHot(self: *Self, htag: u64) ?*HotSlot {
            const set = self.hotSet(htag);
            for (set) |*slot| {
                if (slot.tag == htag) return slot;
            }
            return null;
        }

        /// Records exclusive interpreted work (`self_gas` and `self_ticks`) after an
        /// uncompiled frame finishes in Tier 0/1. Used by `.self_gas` and `.ski_rental_ticks`.
        pub fn recordWork(
            self: *Self,
            hash: *const [32]u8,
            code_len: usize,
            options: Options,
            self_gas: u64,
            self_ticks: u64,
        ) void {
            if (comptime !Backend.available) return;
            if (self.config.admission == .call_count) return;
            if (self.config.min_code_bytes > 0 and code_len < self.config.min_code_bytes) return;
            if (code_len == 0 or code_len > compiler.max_code_size) return;
            if (self.aboveCompileLimit(code_len)) return;

            var work_u64: u64 = switch (self.config.admission) {
                .call_count => return,
                .self_gas => @max(self_gas >> 3, @intFromBool(self_gas > 0)),
                .ski_rental_ticks => @max(self_ticks >> tick_shift, @intFromBool(self_ticks > 0)),
            };
            if (self.config.admission == .ski_rental_ticks and self.ticks_per_byte_q8 > 0) {
                // Bound per-call ticks proportionally to self_gas (0.0625x compile_byte_time
                // per gas ≈ 4-5 ns/gas, above the max ~3 ns/gas of hot mainnet contracts)
                // so OS preemption or host contention stalls cannot trigger spurious compiles.
                const gas_cap = (@as(u128, @max(self_gas, 64)) * self.ticks_per_byte_q8) >> 12;
                work_u64 = @min(work_u64, @as(u64, @intCast(@min(gas_cap, std.math.maxInt(u64)))));
            }
            const work_delta: u32 = @intCast(@min(work_u64, std.math.maxInt(u32)));

            const options_bits = options.bits();
            const htag = makeHotTag(hash, options_bits);
            if (self.templates) |*tpl| {
                tpl.recordWorkByHtag(
                    htag,
                    work_delta,
                    self_gas,
                    self.config.admission == .ski_rental_ticks and self.ticks_per_byte_q8 == 0,
                );
            }
            const set = self.hotSet(htag);
            var victim_way: usize = 0;
            var victim_score: u32 = std.math.maxInt(u32);
            var have_empty = false;
            for (set, 0..) |*slot, way| {
                if (slot.tag == htag) {
                    if (slot.ineligible) return;
                    slot.calls +|= 1;
                    slot.hits +|= work_delta;
                    if (self.config.admission == .ski_rental_ticks and self.ticks_per_byte_q8 == 0 and self_gas >= 500_000) {
                        slot.calls = @max(slot.calls, 64);
                    }
                    return;
                }
                if (slot.tag == 0 and !have_empty) {
                    victim_way = way;
                    have_empty = true;
                } else if (!have_empty) {
                    const score = slot.hits +| (if (slot.ineligible) @as(u32, 1 << 20) else 0);
                    if (score < victim_score) {
                        victim_score = score;
                        victim_way = way;
                    }
                }
            }
            const init_calls: u16 = if (self.config.admission == .ski_rental_ticks and self.ticks_per_byte_q8 == 0 and self_gas >= 500_000)
                64
            else
                1;
            set[victim_way] = .{ .tag = htag, .hits = work_delta, .calls = init_calls, .ineligible = false };
        }

        fn updateCompileCalibration(self: *Self, code_len: usize, compile_ticks: u64) void {
            const eff_len: u64 = @max(code_len, self.config.compile_floor_bytes);
            const scaled_ticks: u64 = compile_ticks >> tick_shift;
            const raw_q8: u64 = @max((scaled_ticks << 8) / eff_len, 1);
            if (self.cal_samples == 0) {
                self.ticks_per_byte_q8 = raw_q8;
            } else if (self.cal_samples < 4) {
                // Fast warmup washes out one-time ExecPool mmap latency on the first compile.
                self.ticks_per_byte_q8 = @max((self.ticks_per_byte_q8 + raw_q8) >> 1, 1);
            } else {
                // Clamp extreme single-sample spikes (e.g. OS preemption) once calibrated.
                const sample_q8 = std.math.clamp(
                    raw_q8,
                    @max(self.ticks_per_byte_q8 >> 1, 1),
                    self.ticks_per_byte_q8 << 1,
                );
                self.ticks_per_byte_q8 = @max((self.ticks_per_byte_q8 * 7 + sample_q8) >> 3, 1);
            }
            self.cal_samples +|= 1;
        }

        /// Records a hit for a non-resident key in the hotness directory and returns
        /// its slot pointer. Never evicts a compiled program.
        fn touchHot(self: *Self, htag: u64) *HotSlot {
            const set = self.hotSet(htag);
            var victim_way: usize = 0;
            var victim_hits: u32 = std.math.maxInt(u32);
            var have_empty = false;
            for (set, 0..) |*slot, way| {
                if (slot.tag == htag) {
                    slot.hits +|= 1;
                    return slot;
                }
                if (slot.tag == 0 and !have_empty) {
                    victim_way = way;
                    have_empty = true;
                } else if (!have_empty) {
                    // Prefer evicting non-ineligible, non-queued cold entries.
                    const score = slot.hits +|
                        (if (slot.ineligible) @as(u32, 8) else 0) +|
                        (if (slot.queued) @as(u32, 16) else 0);
                    if (score < victim_hits) {
                        victim_hits = score;
                        victim_way = way;
                    }
                }
            }
            set[victim_way] = .{ .tag = htag, .hits = 1, .ineligible = false };
            return &set[victim_way];
        }

        /// Seeds the hotness directory with a decayed count for an evicted compiled
        /// program so it neither loses all history nor ping-pongs immediately back in.
        fn seedEvictedHot(self: *Self, htag: u64, decayed_hits: u32) void {
            const set = self.hotSet(htag);
            for (set) |*slot| {
                if (slot.tag == htag) {
                    slot.hits = decayed_hits;
                    slot.calls = 1;
                    slot.ineligible = false;
                    return;
                }
            }
            if (decayed_hits == 0) return;
            var victim_way: usize = 0;
            var victim_hits: u32 = std.math.maxInt(u32);
            for (set, 0..) |*slot, way| {
                if (slot.tag == 0) {
                    victim_way = way;
                    break;
                }
                if (slot.hits < victim_hits) {
                    victim_hits = slot.hits;
                    victim_way = way;
                }
            }
            set[victim_way] = .{ .tag = htag, .hits = decayed_hits, .calls = 1, .ineligible = false };
        }

        fn findHotSlot(self: *Self, htag: u64) ?*HotSlot {
            const set = self.hotSet(htag);
            for (set) |*slot| {
                if (slot.tag == htag) return slot;
            }
            return null;
        }

        /// Periodically halves all frequency counters (TinyLFU aging) so workloads
        /// that shift across blocks can displace formerly hot contracts.
        /// Cold body is `noinline` so `lookup` stays small with zero spills on hits.
        inline fn maybeDecay(self: *Self) void {
            self.lookups_since_decay += 1;
            if (self.lookups_since_decay >= self.decay_interval) {
                @branchHint(.cold);
                self.decayAll();
            }
        }

        noinline fn decayAll(self: *Self) void {
            self.lookups_since_decay = 0;
            for (self.entries[0..self.count]) |*entry| {
                if (!entry.live) continue;
                entry.hits >>= 1;
                // Tier 3 promotes on recent runs, so a contract that was
                // hot once does not drift over the threshold later.
                entry.runs >>= 1;
            }
            for (self.hot_sets) |*set| {
                for (set) |*slot| {
                    if (slot.tag != 0) slot.hits >>= 1;
                }
            }
            if (self.templates) |*tpl| tpl.decay();
        }

        /// Selects an unpinned victim when the compiled cache is full.
        /// For `hot_threshold == 1`, returns the oldest unpinned entry (pure LRU).
        /// For `hot_threshold > 1`, samples up to `evict_sample_len` unpinned tail
        /// entries, picks the coldest, and rejects admission unless `candidate_hits > victim.hits`.
        fn selectVictim(self: *const Self, candidate_hits: u32) ?u32 {
            var cur = self.oldest;
            if (self.config.admission == .call_count and self.config.hot_threshold == 1) {
                while (cur != none and self.entries[cur].pins != 0) cur = self.links[cur].newer;
                return if (cur == none) null else cur;
            }
            var best: u32 = none;
            var best_hits: u32 = std.math.maxInt(u32);
            var sampled: usize = 0;
            while (cur != none and sampled < evict_sample_len) : (cur = self.links[cur].newer) {
                if (self.entries[cur].pins != 0) continue;
                sampled += 1;
                const h = self.entries[cur].hits;
                if (h < best_hits) {
                    best_hits = h;
                    best = cur;
                    if (best_hits == 0) break;
                }
            }
            if (best == none) return null;
            if (candidate_hits <= best_hits) return null;
            return best;
        }

        fn evictEntry(self: *Self, number: u32) void {
            invariant.assert(number < self.count, "JitCache evictEntry: entry index out of range");
            const victim = &self.entries[number];
            invariant.assert(victim.pins == 0, "JitCache evictEntry: evicting pinned entry");
            const htag = victim.hot_tag;
            const decayed = victim.hits >> 1;
            const rslot = recentIndex(&victim.hash);
            if (!self.recent[rslot].is_alias and self.recent[rslot].idx == number) self.recent[rslot] = .{};
            self.entry_gens[number] +%= 1;
            if (self.entry_gens[number] == 0) self.entry_gens[number] = 1;
            self.removeSlot(self.links[number].slot);
            self.unlink(number);
            self.release(victim);
            self.evictions += 1;
            self.seedEvictedHot(htag, decayed);
        }

        fn evictToFreeList(self: *Self, number: u32) void {
            self.evictEntry(number);
            self.links[number] = .{ .newer = none, .older = self.free_head, .slot = 0 };
            self.free_head = number;
        }

        /// Checks whether `est_bytes` can fit within `max_code_bytes` (either directly or
        /// by evicting colder unpinned tail entries) without mutating the cache.
        fn canAdmitBytes(self: *const Self, est_bytes: usize, candidate_hits: u32) bool {
            const budget = self.config.max_code_bytes;
            if (budget == 0) return true;
            if (est_bytes > budget) return false;
            if (self.total_code_bytes + est_bytes <= budget) return true;
            const deficit = (self.total_code_bytes + est_bytes) - budget;
            var freed: usize = 0;
            var cur = self.oldest;
            var sampled: usize = 0;
            while (cur != none and sampled < evict_sample_len) : (cur = self.links[cur].newer) {
                const entry = &self.entries[cur];
                if (entry.pins != 0) continue;
                sampled += 1;
                if (self.config.hot_threshold > 1 and candidate_hits <= entry.hits) continue;
                freed += Backend.byteSize(&entry.program);
                if (freed >= deficit) return true;
            }
            return false;
        }

        /// Atomically evicts coldest unpinned entries until `total_code_bytes + needed <= max_code_bytes`.
        /// Never partially evicts if the sampled victims cannot cover the deficit.
        fn makeByteRoom(self: *Self, needed: usize, candidate_hits: u32) bool {
            const budget = self.config.max_code_bytes;
            if (budget == 0) return true;
            if (needed > budget) return false;
            if (self.total_code_bytes + needed <= budget) return true;
            const deficit = (self.total_code_bytes + needed) - budget;
            var victims: [evict_sample_len]u32 = undefined;
            var victim_count: usize = 0;
            var freed: usize = 0;
            var cur = self.oldest;
            var sampled: usize = 0;
            while (cur != none and sampled < evict_sample_len) : (cur = self.links[cur].newer) {
                const entry = &self.entries[cur];
                if (entry.pins != 0) continue;
                sampled += 1;
                if (self.config.hot_threshold > 1 and candidate_hits <= entry.hits) continue;
                victims[victim_count] = cur;
                victim_count += 1;
                freed += Backend.byteSize(&entry.program);
                if (freed >= deficit) break;
            }
            if (freed < deficit) return false;
            for (victims[0..victim_count]) |v| self.evictToFreeList(v);
            return true;
        }

        fn acquireEntrySlot(self: *Self, candidate_hits: u32) ?u32 {
            if (self.free_head != none) {
                const idx = self.free_head;
                self.free_head = self.links[idx].older;
                return idx;
            }
            if (self.count < self.entries.len) {
                const idx = self.count;
                self.count += 1;
                return idx;
            }
            const victim = self.selectVictim(candidate_hits) orelse return null;
            self.evictEntry(victim);
            return victim;
        }

        /// Keeps `program`, a result of `lookup`, alive across later lookups
        /// until the matching `unpin`. A host pins a program for as long as it
        /// runs: a nested call looks up other code, which may evict.
        pub fn pin(self: *Self, program: *const Backend.Program) void {
            _ = self;
            const entry: *Entry = @fieldParentPtr("program", @constCast(program));
            entry.pins +|= 1;
        }

        pub inline fn pinAndHit(self: *Self, program: *const Backend.Program) void {
            _ = self;
            const entry: *Entry = @fieldParentPtr("program", @constCast(program));
            entry.pins +|= 1;
            entry.hits +|= entry.work_per_hit;
        }

        pub fn unpin(self: *Self, program: *const Backend.Program) void {
            _ = self;
            const entry: *Entry = @fieldParentPtr("program", @constCast(program));
            invariant.assert(entry.pins > 0, "JitCache unpin: pin count underflow");
            entry.pins -|= 1;
        }

        fn findCompiled(self: *const Self, tag: u64, hash: *const [32]u8, options_bits: u64) ?u32 {
            if (self.compiled_count == 0) return null;
            const rec = self.recent[recentIndex(hash)];
            if (!rec.is_alias and rec.idx != none and rec.tag == tag) {
                const entry = &self.entries[rec.idx];
                if (entry.live and entry.options_bits == options_bits and hashEq32(&entry.hash, hash)) {
                    @branchHint(.likely);
                    return rec.idx;
                }
            }
            const slot = self.findSlot(tag, hash, options_bits) orelse return null;
            return self.slots[slot] - 1;
        }

        fn findCompiledAlias(
            self: *const Self,
            tag: u64,
            hash: *const [32]u8,
            options_bits: u64,
            code_len: usize,
        ) ?template.TemplateStore.AliasHit {
            if (self.compiled_count == 0) return null;
            const tpl = if (self.templates) |*t| t else return null;
            if (!tpl.mayHaveAlias(tag)) return null;
            const rec = self.recent[recentIndex(hash)];
            if (rec.is_alias and rec.idx != none and rec.tag == tag) {
                const a = &tpl.aliases[rec.idx];
                if (a.entry_idx != none and a.entry_idx < self.count and
                    self.entries[a.entry_idx].live and
                    a.options_bits == options_bits and a.code_len == code_len and
                    self.entry_gens[a.entry_idx] == a.entry_gen and hashEq32(&a.hash, hash))
                {
                    @branchHint(.likely);
                    return .{
                        .alias_idx = rec.idx,
                        .entry_idx = a.entry_idx,
                        .entry_gen = a.entry_gen,
                        .family_idx = a.family_idx,
                    };
                }
            }
            const hit = tpl.findAlias(hash, options_bits, code_len) orelse return null;
            if (hit.entry_idx >= self.count or !self.entries[hit.entry_idx].live or
                self.entry_gens[hit.entry_idx] != hit.entry_gen)
            {
                return null;
            }
            return hit;
        }

        /// `lookupWith` under the cache's configured options using precomputed `default_options_bits`.
        pub inline fn lookup(self: *Self, hash: *const [32]u8, code: []const u8) Backend.Error!?*const Backend.Program {
            return self.lookupKeyed(hash, code, self.config.options, self.default_options_bits);
        }

        /// Fast zero-maintenance lookup of an already-compiled program by `(hash, code)`.
        /// Probes only the 64-entry direct-mapped `recent` cache without aging, LRU
        /// relinking, or miss insertion. Callers must only use the returned pointer when
        /// execution cannot trigger nested `JitCache` mutations (e.g. pure-leaf callees).
        pub inline fn lookupCompiledFast(self: *const Self, hash: *const [32]u8, code: []const u8) ?*const Backend.Program {
            if (comptime !Backend.available) return null;
            if (comptime tiered) {
                if (self.tier3 != null) return null;
            }
            if (self.compiled_count == 0) return null;
            const tag = makeTag(hash, self.default_options_bits);
            const rec = self.recent[recentIndex(hash)];
            if (!rec.is_alias and rec.idx != none and rec.tag == tag) {
                const entry = &self.entries[rec.idx];
                if (entry.live and entry.options_bits == self.default_options_bits and
                    hashEq32(&entry.hash, hash) and self.sameCode(entry, code))
                {
                    @branchHint(.likely);
                    return &entry.program;
                }
            }
            return null;
        }

        /// Records a hit for `(hash, options)` and returns the compiled
        /// program once the code is hot, admitted, and eligible. A compiled hit
        /// also requires identical bytes (or matching length when
        /// `content_addressed`). The returned pointer is valid until the next
        /// `lookup`, `lookupWith`, or `deinit` unless pinned via `pin`.
        pub fn lookupWith(
            self: *Self,
            hash: *const [32]u8,
            code: []const u8,
            options: Options,
        ) Backend.Error!?*const Backend.Program {
            return self.lookupKeyed(hash, code, options, options.bits());
        }

        inline fn finishCompiledHit(
            self: *Self,
            entry: *Entry,
            code: []const u8,
            options: Options,
        ) ?*const Backend.Program {
            entry.hits +|= entry.work_per_hit;
            if (!self.sameCode(entry, code)) return null;
            if (comptime tiered) {
                if (self.tier3) |service| {
                    entry.runs +|= 1;
                    if (entry.tier3 == .cold and !entry.is_template and entry.runs >= service.config.threshold) {
                        @branchHint(.cold);
                        self.considerTier3(entry, code, options);
                    }
                }
            }
            return &entry.program;
        }

        fn lookupKeyed(
            self: *Self,
            hash: *const [32]u8,
            code: []const u8,
            options: Options,
            options_bits: u64,
        ) Backend.Error!?*const Backend.Program {
            if (comptime !Backend.available) return null;
            self.maybeDecay();
            if (comptime tiered) {
                if (self.tier3) |service| {
                    if (service.ready.load(.acquire) != 0) {
                        @branchHint(.cold);
                        self.installFinished();
                    }
                }
            }
            if (self.async_pool == null) {
                if (self.config.min_code_bytes > 0 and code.len < self.config.min_code_bytes) return null;
                if (self.aboveCompileLimit(code.len)) return null;
            }
            const tag = makeTag(hash, options_bits);
            if (self.compiled_count != 0) {
                const rec = self.recent[recentIndex(hash)];
                if (!rec.is_alias and rec.idx != none and rec.tag == tag) {
                    const entry = &self.entries[rec.idx];
                    if (entry.live and entry.options_bits == options_bits and hashEq32(&entry.hash, hash)) {
                        @branchHint(.likely);
                        if (self.newest != rec.idx) self.promoteRecencyOnly(rec.idx);
                        return self.finishCompiledHit(entry, code, options);
                    }
                }
                if (self.findSlot(tag, hash, options_bits)) |slot| {
                    const number = self.slots[slot] - 1;
                    self.promote(number, tag);
                    return self.finishCompiledHit(&self.entries[number], code, options);
                }
                if (self.findCompiledAlias(tag, hash, options_bits, code.len)) |hit| {
                    @branchHint(.likely);
                    self.promoteRecencyOnly(hit.entry_idx);
                    const rec_alias = &self.recent[recentIndex(hash)];
                    if (!rec_alias.is_alias or rec_alias.idx != hit.alias_idx or rec_alias.tag != tag) {
                        rec_alias.* = .{ .tag = tag, .idx = hit.alias_idx, .is_alias = true };
                    }
                    const entry = &self.entries[hit.entry_idx];
                    entry.hits +|= entry.work_per_hit;
                    return &entry.program;
                }
            }
            return self.lookupMiss(tag, hash, code, options, options_bits);
        }

        /// Records compute gas burned during an interpreted frame for `(hash, code)`
        /// when `gas_weight_shift > 0`. High-gas contracts accumulate admission credits
        /// rapidly and (when `bg_workers > 0`) start background compilation immediately.
        pub fn recordGas(self: *Self, hash: *const [32]u8, code: []const u8, gas_used: u64) void {
            if (comptime !Backend.available) return;
            if (self.config.gas_weight_shift == 0 or gas_used == 0) return;
            const credits: u32 = @intCast(@min(gas_used >> self.config.gas_weight_shift, 1024));
            if (credits == 0) return;
            const htag = makeHotTag(hash, self.default_options_bits);
            const slot = self.findHotSlot(htag) orelse return;
            if (slot.ineligible) return;
            slot.hits +|= credits;
            if (self.async_pool) |pool| {
                if (!slot.queued and slot.hits >= self.effectiveThreshold(code.len)) {
                    const est = estimateCodeBytes(code.len);
                    if (self.config.max_code_bytes == 0 or self.canAdmitBytes(@min(est, self.config.max_code_bytes), slot.hits)) {
                        const tag = makeTag(hash, self.default_options_bits);
                        if (self.findCompiled(tag, hash, self.default_options_bits) == null) {
                            if (pool.submit(hash.*, tag, htag, self.config.options, self.default_options_bits, slot.hits, code)) {
                                slot.queued = true;
                                self.async_submissions += 1;
                            }
                        }
                    }
                }
            }
        }

        /// Blocks until all in-flight background compilations finish and installs them.
        pub fn waitIdle(self: *Self) void {
            if (self.async_pool) |pool| {
                pool.waitIdle();
                if (pool.hasCompleted()) self.drainWith(pool, .wait);
            }
        }

        /// True when `code_len` exceeds the policy's compile size limit.
        inline fn aboveCompileLimit(self: *const Self, code_len: usize) bool {
            const limit = self.config.max_compile_code_bytes;
            return limit != 0 and code_len > limit;
        }

        fn estimateCodeBytes(code_len: usize) usize {
            return if (comptime Backend == NativeBackend) @max(code_len * 16, 4096) else code_len * 4;
        }

        fn effectiveThreshold(self: *const Self, code_len: usize) u32 {
            const size_penalty: u32 = if (self.config.bytes_per_hit > 0)
                @intCast(code_len / self.config.bytes_per_hit)
            else
                0;
            return self.config.hot_threshold +| size_penalty;
        }

        fn bgAllocator(self: *const Self) std.mem.Allocator {
            return self.config.bg_allocator orelse self.allocator;
        }

        fn drainFailed(self: *Self, err: anyerror) void {
            self.async_compile_failures += 1;
            log.warn("async JIT drain failed: {s}", .{@errorName(err)});
        }

        /// Installs finished background compilations on the lookup path. It skips
        /// the drain while a worker holds the queue lock; the next lookup repeats it.
        fn drainCompleted(self: *Self, pool: *async_compiler.AsyncCompiler) void {
            self.drainWith(pool, .poll);
        }

        /// `.wait` is for callers that must see every finished result.
        fn drainWith(self: *Self, pool: *async_compiler.AsyncCompiler, mode: enum { poll, wait }) void {
            if (comptime Backend != NativeBackend) return;
            self.drain_buf.clearRetainingCapacity();
            switch (mode) {
                .poll => _ = pool.tryDrain(self.allocator, &self.drain_buf) catch |err| return self.drainFailed(err),
                .wait => pool.drain(self.allocator, &self.drain_buf) catch |err| return self.drainFailed(err),
            }
            for (self.drain_buf.items) |*res| {
                self.installAsyncResult(res);
            }
            self.drain_buf.clearRetainingCapacity();
        }

        fn makeTemplateHash(fam_key: u64, options_bits: u64) [32]u8 {
            var h: [32]u8 = @splat(0xFF);
            std.mem.writeInt(u64, h[0..8], fam_key, .little);
            std.mem.writeInt(u64, h[8..16], options_bits, .little);
            return h;
        }

        fn installAsyncResult(self: *Self, res: *async_compiler.Result) void {
            if (comptime Backend != NativeBackend) return;
            const bg_alloc = self.bgAllocator();
            self.compile_attempts += 1;
            if (res.is_template) {
                if (self.templates) |*tpl| {
                    if (res.family_idx < tpl.family_count) {
                        const fam = &tpl.families[res.family_idx];
                        fam.queued = false;
                        if (res.failed or res.native == null) {
                            if (res.failed) {
                                self.async_compile_failures += 1;
                                log.warn("async JIT template compilation failed; marking family ineligible", .{});
                            }
                            fam.ineligible = true;
                            res.deinit(bg_alloc);
                            return;
                        }
                        const native = res.native.?;
                        if (self.config.admission == .ski_rental_ticks and res.compile_ticks > 0) {
                            self.updateCompileCalibration(res.code_copy.len, res.compile_ticks);
                        }
                        if (self.config.max_code_bytes > 0 and native.code.len > self.config.max_code_bytes) {
                            fam.ineligible = true;
                            res.deinit(bg_alloc);
                            self.admission_rejects += 1;
                            return;
                        }
                        const resident = fam.entry_idx != template.none_u32 and
                            fam.entry_idx < self.count and
                            self.entries[fam.entry_idx].live and
                            self.entry_gens[fam.entry_idx] == fam.entry_gen;
                        if (resident) {
                            const entry = &self.entries[fam.entry_idx];
                            if (entry.pins != 0) {
                                // A nested frame is executing this template; defer swap until unpinned.
                                fam.pending_widen = true;
                                fam.pending_mask = res.param_mask;
                                res.deinit(bg_alloc);
                                return;
                            }
                            var widened = compiler.mapProgram(
                                native.code,
                                native.built,
                                res.options,
                                &self.exec_pool,
                            ) catch |err| {
                                self.async_compile_failures += 1;
                                log.warn("async JIT template mapProgram failed: {s}", .{@errorName(err)});
                                res.deinit(bg_alloc);
                                return;
                            };
                            const old_bytes = Backend.byteSize(&entry.program);
                            const new_bytes = Backend.byteSize(&widened);
                            if (new_bytes > old_bytes) {
                                entry.pins +|= 1;
                                const room = self.makeByteRoom(new_bytes - old_bytes, entry.hits);
                                entry.pins -|= 1;
                                if (!room) {
                                    Backend.destroy(&widened, self.allocator);
                                    res.deinit(bg_alloc);
                                    self.admission_rejects += 1;
                                    return;
                                }
                            }
                            if (self.config.record_compile_timing) {
                                self.last_compile_ns = res.compile_ns;
                                self.last_native_len = @intCast(@min(widened.native_len, std.math.maxInt(u32)));
                                self.last_mapped_len = @intCast(@min(widened.mem.code_len, std.math.maxInt(u32)));
                            }
                            Backend.destroy(&entry.program, self.allocator);
                            entry.program = widened;
                            self.total_code_bytes = (self.total_code_bytes -| old_bytes) + new_bytes;
                            fam.param_mask = res.param_mask;
                            fam.pending_widen = false;
                            self.compiles += 1;
                            self.template_widens += 1;
                            self.async_completions += 1;
                            res.deinit(bg_alloc);
                            return;
                        }
                        const tpl_hash = makeTemplateHash(fam.key, res.options_bits);
                        const tpl_tag = makeTag(&tpl_hash, res.options_bits);
                        if (self.findCompiled(tpl_tag, &tpl_hash, res.options_bits) != null) {
                            res.deinit(bg_alloc);
                            return;
                        }
                        if (self.config.max_code_bytes > 0 and !self.canAdmitBytes(native.code.len, res.hits)) {
                            res.deinit(bg_alloc);
                            self.admission_rejects += 1;
                            return;
                        }
                        var program = compiler.mapProgram(
                            native.code,
                            native.built,
                            res.options,
                            &self.exec_pool,
                        ) catch |err| {
                            self.async_compile_failures += 1;
                            log.warn("async JIT template mapProgram failed: {s}", .{@errorName(err)});
                            res.deinit(bg_alloc);
                            return;
                        };
                        const prog_bytes = Backend.byteSize(&program);
                        if (!self.makeByteRoom(prog_bytes, res.hits)) {
                            Backend.destroy(&program, self.allocator);
                            if (self.config.max_code_bytes > 0 and prog_bytes > self.config.max_code_bytes) {
                                fam.ineligible = true;
                            }
                            res.deinit(bg_alloc);
                            self.admission_rejects += 1;
                            return;
                        }
                        const idx = self.acquireEntrySlot(res.hits) orelse {
                            Backend.destroy(&program, self.allocator);
                            res.deinit(bg_alloc);
                            self.admission_rejects += 1;
                            return;
                        };
                        if (self.config.record_compile_timing) {
                            self.last_compile_ns = res.compile_ns;
                            self.last_native_len = @intCast(@min(program.native_len, std.math.maxInt(u32)));
                            self.last_mapped_len = @intCast(@min(program.mem.code_len, std.math.maxInt(u32)));
                        }
                        const body_len = res.code_copy.len;
                        res.deinit(bg_alloc);
                        self.commitEntry(
                            idx,
                            tpl_tag,
                            tpl_hash,
                            res.options_bits,
                            res.hot_tag,
                            res.hits,
                            res.work_per_hit,
                            program,
                            &.{},
                            body_len,
                            true,
                        );
                        fam.entry_idx = idx;
                        fam.entry_gen = self.entry_gens[idx];
                        fam.param_mask = res.param_mask;
                        fam.pending_widen = false;
                        self.template_compiles += 1;
                        self.async_completions += 1;
                        return;
                    }
                }
                res.deinit(bg_alloc);
                return;
            }
            if (self.findHotSlot(res.hot_tag)) |slot| {
                slot.queued = false;
                if (res.native == null) slot.ineligible = true;
            }
            if (res.failed) {
                self.async_compile_failures += 1;
                log.warn("async JIT compilation failed; marking bytecode ineligible", .{});
                res.deinit(bg_alloc);
                return;
            }
            const native = res.native orelse {
                res.deinit(bg_alloc);
                return;
            };
            if (self.config.admission == .ski_rental_ticks and res.compile_ticks > 0) {
                self.updateCompileCalibration(res.code_copy.len, res.compile_ticks);
            }
            if (self.findCompiled(res.tag, &res.hash, res.options_bits) != null) {
                res.deinit(bg_alloc);
                return;
            }
            // Reject oversized compiled programs BEFORE mapping executable memory.
            if (self.config.max_code_bytes > 0 and native.code.len > self.config.max_code_bytes) {
                res.deinit(bg_alloc);
                if (self.findHotSlot(res.hot_tag)) |slot| slot.ineligible = true;
                self.admission_rejects += 1;
                return;
            }
            if (self.config.max_code_bytes > 0 and !self.canAdmitBytes(native.code.len, res.hits)) {
                res.deinit(bg_alloc);
                if (self.findHotSlot(res.hot_tag)) |slot| slot.hits >>= 1;
                self.admission_rejects += 1;
                return;
            }
            var program = compiler.mapProgram(native.code, native.built, res.options, &self.exec_pool) catch |err| {
                self.async_compile_failures += 1;
                log.warn("async JIT mapProgram failed: {s}", .{@errorName(err)});
                res.deinit(bg_alloc);
                if (self.findHotSlot(res.hot_tag)) |slot| slot.hits >>= 1;
                return;
            };
            const prog_bytes = Backend.byteSize(&program);
            if (!self.makeByteRoom(prog_bytes, res.hits)) {
                Backend.destroy(&program, self.allocator);
                res.deinit(bg_alloc);
                if (self.findHotSlot(res.hot_tag)) |slot| {
                    if (self.config.max_code_bytes > 0 and prog_bytes > self.config.max_code_bytes) {
                        slot.ineligible = true;
                    } else {
                        slot.hits >>= 1;
                    }
                }
                self.admission_rejects += 1;
                return;
            }
            const idx = self.acquireEntrySlot(res.hits) orelse {
                Backend.destroy(&program, self.allocator);
                res.deinit(bg_alloc);
                if (self.findHotSlot(res.hot_tag)) |slot| slot.hits >>= 1;
                self.admission_rejects += 1;
                return;
            };
            if (self.config.record_compile_timing) {
                self.last_compile_ns = res.compile_ns;
                self.last_native_len = @intCast(@min(program.native_len, std.math.maxInt(u32)));
                self.last_mapped_len = @intCast(@min(program.mem.code_len, std.math.maxInt(u32)));
            }
            const code_len = res.code_copy.len;
            const owned_code: []const u8 = if (self.config.content_addressed) blk: {
                bg_alloc.free(res.code_copy);
                break :blk &.{};
            } else if (self.config.bg_allocator == null) res.code_copy else blk: {
                const duped = self.allocator.dupe(u8, res.code_copy) catch |err| {
                    self.async_compile_failures += 1;
                    log.warn("async JIT code dupe failed: {s}", .{@errorName(err)});
                    Backend.destroy(&program, self.allocator);
                    res.deinit(bg_alloc);
                    self.entries[idx].live = false;
                    self.links[idx].older = self.free_head;
                    self.free_head = idx;
                    return;
                };
                bg_alloc.free(res.code_copy);
                break :blk duped;
            };
            res.code_copy = &.{};
            if (res.native) |*n| n.deinit(bg_alloc);
            res.native = null;
            if (self.findHotSlot(res.hot_tag)) |slot| {
                slot.hits = 0;
                slot.calls = 0;
            }
            self.commitEntry(
                idx,
                res.tag,
                res.hash,
                res.options_bits,
                res.hot_tag,
                res.hits,
                res.work_per_hit,
                program,
                owned_code,
                code_len,
                false,
            );
            self.async_completions += 1;
        }

        fn commitEntry(
            self: *Self,
            idx: u32,
            tag: u64,
            hash: [32]u8,
            options_bits: u64,
            htag: u64,
            hits: u32,
            work_per_hit: u32,
            program: Backend.Program,
            owned_code: []const u8,
            code_len: usize,
            is_template: bool,
        ) void {
            invariant.assert(idx < self.count, "JitCache commitEntry: entry index out of range");
            invariant.assert(self.compiled_count < self.entries.len, "JitCache commitEntry: exceeds capacity");
            self.total_code_bytes += Backend.byteSize(&program);
            self.entries[idx] = .{
                .hash = hash,
                .options_bits = options_bits,
                .hot_tag = htag,
                .hits = hits,
                .work_per_hit = work_per_hit,
                .program = program,
                .code = owned_code,
                .code_len = code_len,
                .live = true,
                .is_template = is_template,
            };
            self.insertSlot(tag, idx);
            self.linkNewest(idx);
            if (!is_template) {
                self.recent[recentIndex(&hash)] = .{ .tag = tag, .idx = idx, .is_alias = false };
            }
            self.compiled_count += 1;
            self.compiles += 1;
        }

        fn pooledWorkMeetsThreshold(self: *const Self, code_len: usize, pooled_hits: u32, pooled_calls: u32) bool {
            const min_prior_calls: u32 = self.config.hot_threshold -| 1;
            const is_async = self.async_pool != null;
            switch (self.config.admission) {
                .call_count => {
                    const size_penalty: u32 = if (self.config.bytes_per_hit > 0)
                        @intCast(code_len / self.config.bytes_per_hit)
                    else
                        0;
                    const eff_threshold: u32 = self.config.hot_threshold +| size_penalty;
                    return pooled_calls >= eff_threshold or pooled_hits >= eff_threshold;
                },
                .self_gas => {
                    if (pooled_calls < min_prior_calls) return false;
                    const eff_len: u64 = @max(code_len, self.config.compile_floor_bytes);
                    const full_req: u64 = (self.config.gas_min + self.config.gas_per_byte * eff_len) >> 3;
                    const req_work_u64: u64 = if (is_async) full_req >> 2 else full_req;
                    const req_work: u32 = @intCast(@min(@max(req_work_u64, 1), std.math.maxInt(u32)));
                    return pooled_hits >= req_work;
                },
                .ski_rental_ticks => {
                    if (pooled_calls < min_prior_calls) return false;
                    if (self.ticks_per_byte_q8 == 0) {
                        return pooled_calls >= (if (is_async) @as(u32, 2) else @as(u32, 64));
                    }
                    const eff_len: u64 = @max(code_len, self.config.compile_floor_bytes);
                    const est_comp_units: u64 = (@as(u64, self.ticks_per_byte_q8) * eff_len) >> 8;
                    // Templates amortize one compile across an entire clone family; in async
                    // mode enqueue eagerly once the family shows real work.
                    const mult_x10: u32 = if (is_async) @max(self.config.async_ski_mult_x10 / 2, 1) else self.config.ski_mult_x10;
                    const req_work_u64: u64 = (est_comp_units * mult_x10) / 10;
                    const req_work: u32 = @intCast(@min(@max(req_work_u64, 1), std.math.maxInt(u32)));
                    return pooled_hits >= req_work;
                },
            }
        }

        fn tryTemplateMiss(
            self: *Self,
            tag: u64,
            htag: u64,
            hash: *const [32]u8,
            code: []const u8,
            options: Options,
            options_bits: u64,
        ) Backend.Error!?*const Backend.Program {
            if (comptime Backend != NativeBackend) return null;
            const tpl = if (self.templates) |*t| t else return null;
            const action = tpl.observeMiss(
                htag,
                code,
                options_bits,
                self.entry_gens,
                self.config.admission == .call_count,
            );
            switch (action) {
                .none => return null,
                .bind_existing => |b| {
                    if (b.entry_idx >= self.count or !self.entries[b.entry_idx].live) return null;
                    if (tpl.bindAlias(
                        tag,
                        hash,
                        options_bits,
                        code.len,
                        b.entry_idx,
                        b.entry_gen,
                        b.family_idx,
                        self.entry_gens,
                    )) |aidx| {
                        self.recent[recentIndex(hash)] = .{ .tag = tag, .idx = aidx, .is_alias = true };
                    }
                    self.promoteRecencyOnly(b.entry_idx);
                    const entry = &self.entries[b.entry_idx];
                    entry.hits +|= entry.work_per_hit;
                    self.template_binds += 1;
                    return &entry.program;
                },
                .widen_existing => |w| {
                    if (w.entry_idx >= self.count or !self.entries[w.entry_idx].live) return null;
                    const fam = &tpl.families[w.family_idx];
                    const entry = &self.entries[w.entry_idx];
                    if (self.async_pool) |pool| {
                        if (fam.queued) return null;
                        fam.pending_widen = true;
                        fam.pending_mask = w.new_mask;
                        if (pool.submitEx(.{
                            .hash = hash.*,
                            .tag = tag,
                            .hot_tag = htag,
                            .options = options,
                            .options_bits = options_bits,
                            .hits = entry.hits,
                            .work_per_hit = entry.work_per_hit,
                            // Prioritize template widenings above cold contracts.
                            .priority = (@as(u64, 1) << 56) | @as(u64, entry.hits),
                            .is_template = true,
                            .family_idx = w.family_idx,
                            .param_mask = w.new_mask,
                            .record_ticks = self.config.admission == .ski_rental_ticks,
                            .record_compile_timing = self.config.record_compile_timing,
                        }, fam.ref_body)) {
                            fam.queued = true;
                            self.async_submissions += 1;
                        }
                        return null;
                    }
                    if (entry.pins != 0) {
                        // A nested frame is currently executing this template; defer
                        // in-place swap until unpinned to preserve memory safety.
                        fam.pending_widen = true;
                        fam.pending_mask = w.new_mask;
                        return null;
                    }
                    self.compile_attempts += 1;
                    const compile_t0: u64 = if (self.config.record_compile_timing) audit.nowNs() else 0;
                    const compile_tick0: u64 = if (self.config.admission == .ski_rental_ticks) readTicks() else 0;
                    var widened_prog = (try self.compileTemplate(
                        fam.ref_body,
                        options,
                        options_bits,
                        &w.new_mask,
                    )) orelse {
                        fam.ineligible = true;
                        return null;
                    };
                    if (self.config.admission == .ski_rental_ticks) {
                        self.updateCompileCalibration(fam.ref_body.len, readTicks() -| compile_tick0);
                    }
                    const old_bytes = Backend.byteSize(&entry.program);
                    const new_bytes = Backend.byteSize(&widened_prog);
                    if (new_bytes > old_bytes) {
                        entry.pins +|= 1;
                        const room = self.makeByteRoom(new_bytes - old_bytes, entry.hits);
                        entry.pins -|= 1;
                        if (!room) {
                            Backend.destroy(&widened_prog, self.allocator);
                            self.admission_rejects += 1;
                            return null;
                        }
                    }
                    if (self.config.record_compile_timing) {
                        self.last_compile_ns = audit.nowNs() -| compile_t0;
                        self.last_native_len = @intCast(@min(widened_prog.native_len, std.math.maxInt(u32)));
                        self.last_mapped_len = @intCast(@min(widened_prog.mem.code_len, std.math.maxInt(u32)));
                    }
                    Backend.destroy(&entry.program, self.allocator);
                    entry.program = widened_prog;
                    self.total_code_bytes = (self.total_code_bytes -| old_bytes) + new_bytes;
                    fam.param_mask = w.new_mask;
                    fam.pending_widen = false;
                    self.compiles += 1;
                    self.template_widens += 1;
                    if (tpl.bindAlias(
                        tag,
                        hash,
                        options_bits,
                        code.len,
                        w.entry_idx,
                        w.entry_gen,
                        w.family_idx,
                        self.entry_gens,
                    )) |aidx| {
                        self.recent[recentIndex(hash)] = .{ .tag = tag, .idx = aidx, .is_alias = true };
                    }
                    self.promoteRecencyOnly(w.entry_idx);
                    entry.hits +|= entry.work_per_hit;
                    self.template_binds += 1;
                    return &entry.program;
                },
                .ready_to_compile => |r| {
                    if (!self.pooledWorkMeetsThreshold(r.body_len, r.pooled_hits, r.pooled_calls)) return null;
                    const fam = &tpl.families[r.family_idx];
                    const work_per_hit: u32 = if (self.config.admission == .call_count)
                        1
                    else
                        @max(r.pooled_hits / @max(r.pooled_calls, 1), 1);
                    if (self.compiled_count == self.entries.len and self.selectVictim(r.pooled_hits) == null) {
                        self.admission_rejects += 1;
                        return null;
                    }
                    const est_bytes = estimateCodeBytes(fam.ref_body.len);
                    if (self.config.max_code_bytes > 0 and !self.canAdmitBytes(
                        @min(est_bytes, self.config.max_code_bytes),
                        r.pooled_hits,
                    )) {
                        self.admission_rejects += 1;
                        return null;
                    }
                    if (self.async_pool) |pool| {
                        if (fam.queued) return null;
                        if (pool.submitEx(.{
                            .hash = hash.*,
                            .tag = tag,
                            .hot_tag = htag,
                            .options = options,
                            .options_bits = options_bits,
                            .hits = r.pooled_hits,
                            .work_per_hit = work_per_hit,
                            // Prioritize clone templates above individual contracts.
                            .priority = (@as(u64, 1) << 56) | ((@as(u64, r.pooled_hits) << 12) / @max(fam.ref_body.len, 256)),
                            .is_template = true,
                            .family_idx = r.family_idx,
                            .param_mask = r.mask,
                            .record_ticks = self.config.admission == .ski_rental_ticks,
                            .record_compile_timing = self.config.record_compile_timing,
                        }, fam.ref_body)) {
                            fam.queued = true;
                            self.async_submissions += 1;
                        }
                        return null;
                    }
                    self.compile_attempts += 1;
                    const compile_t0: u64 = if (self.config.record_compile_timing) audit.nowNs() else 0;
                    const compile_tick0: u64 = if (self.config.admission == .ski_rental_ticks) readTicks() else 0;
                    var program = (try self.compileTemplate(fam.ref_body, options, options_bits, &r.mask)) orelse {
                        fam.ineligible = true;
                        return null;
                    };
                    if (self.config.admission == .ski_rental_ticks) {
                        self.updateCompileCalibration(fam.ref_body.len, readTicks() -| compile_tick0);
                    }
                    if (self.config.record_compile_timing) {
                        self.last_compile_ns = audit.nowNs() -| compile_t0;
                        self.last_native_len = @intCast(@min(program.native_len, std.math.maxInt(u32)));
                        self.last_mapped_len = @intCast(@min(program.mem.code_len, std.math.maxInt(u32)));
                    }
                    errdefer Backend.destroy(&program, self.allocator);
                    const prog_bytes = Backend.byteSize(&program);
                    if (!self.makeByteRoom(prog_bytes, r.pooled_hits)) {
                        Backend.destroy(&program, self.allocator);
                        if (self.config.max_code_bytes > 0 and prog_bytes > self.config.max_code_bytes) {
                            fam.ineligible = true;
                        }
                        self.admission_rejects += 1;
                        return null;
                    }
                    const idx = self.acquireEntrySlot(r.pooled_hits) orelse {
                        Backend.destroy(&program, self.allocator);
                        self.admission_rejects += 1;
                        return null;
                    };
                    if (self.findHot(htag)) |hs| {
                        hs.hits = 0;
                        hs.calls = 0;
                    }
                    const tpl_hash = makeTemplateHash(fam.key, options_bits);
                    const tpl_tag = makeTag(&tpl_hash, options_bits);
                    self.commitEntry(
                        idx,
                        tpl_tag,
                        tpl_hash,
                        options_bits,
                        htag,
                        r.pooled_hits,
                        work_per_hit,
                        program,
                        &.{},
                        fam.ref_body.len,
                        true,
                    );
                    fam.entry_idx = idx;
                    fam.entry_gen = self.entry_gens[idx];
                    fam.pending_widen = false;
                    if (tpl.bindAlias(
                        tag,
                        hash,
                        options_bits,
                        code.len,
                        idx,
                        fam.entry_gen,
                        r.family_idx,
                        self.entry_gens,
                    )) |aidx| {
                        self.recent[recentIndex(hash)] = .{ .tag = tag, .idx = aidx, .is_alias = true };
                    }
                    self.template_compiles += 1;
                    return &self.entries[idx].program;
                },
            }
        }

        noinline fn lookupMiss(
            self: *Self,
            tag: u64,
            hash: *const [32]u8,
            code: []const u8,
            options: Options,
            options_bits: u64,
        ) Backend.Error!?*const Backend.Program {
            if (self.async_pool) |pool| {
                if (pool.hasCompleted()) {
                    self.drainCompleted(pool);
                    if (self.findCompiled(tag, hash, options_bits)) |number| {
                        self.promote(number, tag);
                        const entry = &self.entries[number];
                        entry.hits +|= entry.work_per_hit;
                        return if (self.sameCode(entry, code)) &entry.program else null;
                    }
                    if (self.findCompiledAlias(tag, hash, options_bits, code.len)) |hit| {
                        self.promoteRecencyOnly(hit.entry_idx);
                        self.recent[recentIndex(hash)] = .{ .tag = tag, .idx = hit.alias_idx, .is_alias = true };
                        const entry = &self.entries[hit.entry_idx];
                        entry.hits +|= entry.work_per_hit;
                        return &entry.program;
                    }
                }
            }
            if (self.config.min_code_bytes > 0 and code.len < self.config.min_code_bytes) {
                return null;
            }
            if (self.aboveCompileLimit(code.len)) return null;
            const htag = makeHotTag(hash, options_bits);
            const tier3_standalone = if (comptime tiered)
                (if (self.tier3) |service| service.config.standalone else false)
            else
                false;
            if (comptime Backend == NativeBackend) {
                if (!tier3_standalone and self.templates != null) {
                    if (try self.tryTemplateMiss(tag, htag, hash, code, options, options_bits)) |prog| {
                        return prog;
                    }
                }
            }
            const is_async = !tier3_standalone and self.async_pool != null;
            const hot_slot: *HotSlot = switch (self.config.admission) {
                .call_count => blk: {
                    const slot = self.touchHot(htag);
                    if (slot.ineligible or slot.queued) return null;
                    const size_penalty: u32 = if (self.config.bytes_per_hit > 0)
                        @intCast(code.len / self.config.bytes_per_hit)
                    else
                        0;
                    const eff_threshold: u32 = self.config.hot_threshold +| size_penalty;
                    if (slot.hits < eff_threshold) return null;
                    break :blk slot;
                },
                .self_gas => blk: {
                    const slot = self.findHot(htag) orelse return null;
                    if (slot.ineligible or slot.queued) return null;
                    const min_prior_calls: u32 = self.config.hot_threshold -| 1;
                    if (slot.calls < min_prior_calls) return null;
                    const eff_len: u64 = @max(code.len, self.config.compile_floor_bytes);
                    const full_req: u64 = (self.config.gas_min + self.config.gas_per_byte * eff_len) >> 3;
                    const req_work_u64: u64 = if (is_async) full_req >> 2 else full_req;
                    const req_work: u32 = @intCast(@min(@max(req_work_u64, 1), std.math.maxInt(u32)));
                    if (slot.hits < req_work) return null;
                    break :blk slot;
                },
                .ski_rental_ticks => blk: {
                    const slot = self.findHot(htag) orelse return null;
                    if (slot.ineligible or slot.queued) return null;
                    const min_prior_calls: u32 = self.config.hot_threshold -| 1;
                    if (slot.calls < min_prior_calls) return null;
                    if (self.ticks_per_byte_q8 == 0) {
                        // Cold bootstrap before first calibration compile: admit first
                        // genuinely hot contract (64+ calls sync, 8+ calls async, or >= 500k single-call gas).
                        const boot_calls: u16 = if (is_async) 8 else 64;
                        if (slot.calls < boot_calls) return null;
                    } else {
                        const eff_len: u64 = @max(code.len, self.config.compile_floor_bytes);
                        const est_comp_units: u64 = (@as(u64, self.ticks_per_byte_q8) * eff_len) >> 8;
                        const mult_x10: u32 = if (is_async) self.config.async_ski_mult_x10 else self.config.ski_mult_x10;
                        const req_work_u64: u64 = (est_comp_units * mult_x10) / 10;
                        const req_work: u32 = @intCast(@min(@max(req_work_u64, 1), std.math.maxInt(u32)));
                        if (slot.hits < req_work) return null;
                    }
                    break :blk slot;
                },
            };
            const candidate_hits = hot_slot.hits;
            const work_per_hit: u32 = if (self.config.admission == .call_count)
                1
            else
                @max(candidate_hits / @max(@as(u32, hot_slot.calls), 1), 1);
            if (self.compiled_count == self.entries.len and self.selectVictim(candidate_hits) == null) {
                self.admission_rejects += 1;
                return null;
            }
            const est_bytes = estimateCodeBytes(code.len);
            if (self.config.max_code_bytes > 0 and !self.canAdmitBytes(@min(est_bytes, self.config.max_code_bytes), candidate_hits)) {
                self.admission_rejects += 1;
                return null;
            }
            if (is_async) {
                if (self.async_pool) |pool| {
                    if (!hot_slot.queued) {
                        if (pool.submitEx(.{
                            .hash = hash.*,
                            .tag = tag,
                            .hot_tag = htag,
                            .options = options,
                            .options_bits = options_bits,
                            .hits = candidate_hits,
                            .work_per_hit = work_per_hit,
                            .priority = (@as(u64, candidate_hits) << 12) / @max(code.len, 256),
                            .record_ticks = self.config.admission == .ski_rental_ticks,
                            .record_compile_timing = self.config.record_compile_timing,
                        }, code)) {
                            hot_slot.queued = true;
                            self.async_submissions += 1;
                        }
                    }
                    return null;
                }
            }
            self.compile_attempts += 1;
            const compile_t0: u64 = if (self.config.record_compile_timing) audit.nowNs() else 0;
            const compile_tick0: u64 = if (self.config.admission == .ski_rental_ticks) readTicks() else 0;
            var llvm_code: ?llvm.Handle = null;
            var program = (try self.compileFirst(code, options, options_bits, &llvm_code)) orelse {
                hot_slot.ineligible = true;
                return null;
            };
            errdefer if (comptime tiered) {
                if (llvm_code) |handle| self.tier3.?.release(handle);
            };
            if (self.config.admission == .ski_rental_ticks) {
                self.updateCompileCalibration(code.len, readTicks() -| compile_tick0);
            }
            if (self.config.record_compile_timing) {
                self.last_compile_ns = audit.nowNs() -| compile_t0;
                self.last_native_len = @intCast(@min(program.native_len, std.math.maxInt(u32)));
                self.last_mapped_len = if (comptime Backend == NativeBackend)
                    @intCast(@min(program.mem.code_len, std.math.maxInt(u32)))
                else
                    @intCast(@min(program.words.len * 4, std.math.maxInt(u32)));
            }
            errdefer Backend.destroy(&program, self.allocator);
            const prog_bytes = Backend.byteSize(&program);
            if (!self.makeByteRoom(prog_bytes, candidate_hits)) {
                Backend.destroy(&program, self.allocator);
                self.dropTier3(&llvm_code);
                if (self.config.max_code_bytes > 0 and prog_bytes > self.config.max_code_bytes) {
                    hot_slot.ineligible = true;
                } else {
                    hot_slot.hits >>= 1;
                }
                self.admission_rejects += 1;
                return null;
            }
            const owned_code = if (self.config.content_addressed) &.{} else try self.allocator.dupe(u8, code);
            errdefer if (owned_code.len != 0) self.allocator.free(owned_code);
            const idx = self.acquireEntrySlot(candidate_hits) orelse {
                if (owned_code.len != 0) self.allocator.free(owned_code);
                Backend.destroy(&program, self.allocator);
                self.dropTier3(&llvm_code);
                hot_slot.hits >>= 1;
                self.admission_rejects += 1;
                return null;
            };
            hot_slot.hits = 0;
            hot_slot.calls = 0;
            hot_slot.queued = false;
            self.commitEntry(idx, tag, hash.*, options_bits, htag, candidate_hits, work_per_hit, program, owned_code, code.len, false);
            if (comptime tiered) {
                if (llvm_code) |handle| {
                    self.entries[idx].llvm_code = handle;
                    self.entries[idx].tier3 = .done;
                    self.tier3_stats.installed += 1;
                }
            }
            return &self.entries[idx].program;
        }

        /// Frees LLVM code that was compiled for an entry that was not admitted.
        fn dropTier3(self: *Self, llvm_code: *?llvm.Handle) void {
            if (comptime !tiered) return;
            const handle = llvm_code.* orelse return;
            if (self.tier3) |service| service.release(handle);
            llvm_code.* = null;
        }

        /// The program a newly admitted entry starts with: Tier 2 code, or
        /// LLVM code when Tier 3 is the only native tier (`standalone`).
        fn compileFirst(
            self: *Self,
            code: []const u8,
            options: Options,
            options_bits: u64,
            llvm_code: *?llvm.Handle,
        ) Backend.Error!?Backend.Program {
            if (comptime tiered) {
                const service = self.tier3 orelse return self.compile(code, options, options_bits);
                if (!service.config.standalone) return self.compile(code, options, options_bits);
                const handle = service.compileNow(code, options) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {
                        self.tier3_stats.failed += 1;
                        return null;
                    },
                } orelse return null;
                llvm_code.* = handle;
                return llvm.programOf(handle.code, options.replay_exceptional_halts);
            }
            return self.compile(code, options, options_bits);
        }

        /// Points `entry` at Tier 3 code. One pointer store: frames already
        /// inside the Tier 2 code finish there, later frames enter LLVM code.
        fn installTier3(self: *Self, entry: *Entry, handle: llvm.Handle) void {
            entry.llvm_code = handle;
            entry.program.entry = handle.code.entry;
            entry.tier3 = .done;
            self.tier3_stats.installed += 1;
        }

        /// Promotes a Tier 2 entry once it has run often enough for LLVM.
        noinline fn considerTier3(self: *Self, entry: *Entry, code: []const u8, options: Options) void {
            if (entry.is_template) return;
            const service = self.tier3 orelse return;
            const config = service.config;
            if (config.mode == .off) return;
            const penalty: u32 = if (config.bytes_per_hit > 0) @intCast(code.len / config.bytes_per_hit) else 0;
            if (entry.runs < config.threshold +| penalty) return;
            if (config.mode == .background) {
                const job = llvm.tier.Key{ .hash = entry.hash, .options_bits = entry.options_bits };
                // Out of memory for the job copy defers the promotion, like a full queue.
                const queued = service.submit(job, code, options) catch |err| switch (err) {
                    error.OutOfMemory => false,
                };
                if (queued) entry.tier3 = .queued else self.tier3_stats.deferred += 1;
                return;
            }
            // A failed LLVM compilation leaves the entry on its Tier 2 code for good.
            const handle = service.compileNow(code, options) catch |err| switch (err) {
                error.OutOfMemory, error.LlvmSetup, error.InvalidIr => null,
                error.PassFailure, error.LinkFailure, error.UnsupportedOpcode => null,
            };
            if (handle) |ready| return self.installTier3(entry, ready);
            entry.tier3 = .failed;
            self.tier3_stats.failed += 1;
        }

        /// Installs every background Tier 3 compilation that has finished.
        noinline fn installFinished(self: *Self) void {
            const service = self.tier3 orelse return;
            while (service.take()) |done| {
                const tag = makeTag(&done.key.hash, done.key.options_bits);
                const number = self.findCompiled(tag, &done.key.hash, done.key.options_bits);
                const entry: ?*Entry = if (number) |found| &self.entries[found] else null;
                const handle = done.handle orelse {
                    if (entry) |live| live.tier3 = .failed;
                    self.tier3_stats.failed += 1;
                    continue;
                };
                const live = entry orelse {
                    service.release(handle);
                    self.tier3_stats.stale += 1;
                    continue;
                };
                if (live.llvm_code != null or live.is_template) {
                    service.release(handle);
                    self.tier3_stats.stale += 1;
                    continue;
                }
                self.installTier3(live, handle);
            }
        }

        /// Blocks until no background Tier 3 compilation is in flight, then
        /// installs the results. For tests and benchmarks that need a settled cache.
        pub fn settleTier3(self: *Self) void {
            if (comptime !tiered) return;
            const service = self.tier3 orelse return;
            service.waitIdle();
            self.installFinished();
        }

        fn compileTemplate(
            self: *Self,
            code: []const u8,
            options: Options,
            options_bits: u64,
            mask: *const template.ParamMask,
        ) Backend.Error!?Backend.Program {
            if (comptime Backend != NativeBackend) return null;
            defer _ = self.scratch.reset(.{ .retain_with_limit = 2 * 1024 * 1024 });
            if (options_bits == self.default_options_bits) {
                return compiler.compileTemplateInPoolWithKinds(
                    self.scratch.allocator(),
                    code,
                    options,
                    &self.default_kinds,
                    &self.exec_pool,
                    mask,
                    true,
                );
            }
            const kinds = analysis.kindTable(options);
            return compiler.compileTemplateInPoolWithKinds(
                self.scratch.allocator(),
                code,
                options,
                &kinds,
                &self.exec_pool,
                mask,
                true,
            );
        }
        fn compile(self: *Self, code: []const u8, options: Options, options_bits: u64) Backend.Error!?Backend.Program {
            const use_default = options_bits == self.default_options_bits;
            if (comptime !Backend.scratch_compiles) {
                if (comptime Backend == AssemblyBackend) {
                    if (use_default) return compiler.assembleWithKinds(
                        self.allocator,
                        code,
                        options,
                        &self.default_kinds,
                    );
                }
                return Backend.compile(self.allocator, code, options);
            }
            defer _ = self.scratch.reset(.{ .retain_with_limit = 2 * 1024 * 1024 });
            if (comptime Backend == NativeBackend) {
                if (use_default) {
                    return compiler.compileInPoolWithKinds(
                        self.scratch.allocator(),
                        code,
                        options,
                        &self.default_kinds,
                        &self.exec_pool,
                    );
                }
                return compiler.compileInPool(self.scratch.allocator(), code, options, &self.exec_pool);
            }
            return Backend.compile(self.scratch.allocator(), code, options);
        }

        fn sameCode(self: *const Self, entry: *const Entry, presented: []const u8) bool {
            if (self.config.content_addressed) return entry.code_len == presented.len;
            return std.mem.eql(u8, entry.code, presented);
        }

        pub fn len(self: *const Self) usize {
            return self.compiled_count;
        }

        /// True when the index and the recency list describe exactly the live
        /// compiled entries. For tests.
        pub fn isConsistent(self: *const Self) bool {
            var occupied: usize = 0;
            for (self.slots) |slot| occupied += @intFromBool(slot != 0);
            if (occupied != self.compiled_count) return false;
            for (self.recent) |rec| {
                if (rec.idx != none) {
                    if (rec.is_alias) {
                        if (self.templates == null or rec.idx >= template.TemplateStore.alias_table_len) return false;
                    } else if (rec.idx >= self.count or !self.entries[rec.idx].live) {
                        return false;
                    }
                }
            }
            var live_seen: usize = 0;
            var byte_sum: usize = 0;
            for (self.entries[0..self.count], 0..) |*entry, number| {
                if (!entry.live) continue;
                live_seen += 1;
                byte_sum += Backend.byteSize(&entry.program);
                const tag = makeTag(&entry.hash, entry.options_bits);
                const slot = self.findSlot(tag, &entry.hash, entry.options_bits) orelse return false;
                if (self.slots[slot] - 1 != number or self.links[number].slot != slot) return false;
            }
            if (live_seen != self.compiled_count or byte_sum != self.total_code_bytes) return false;
            var listed: usize = 0;
            var newer: u32 = none;
            var number = self.newest;
            while (number != none) : (number = self.links[number].older) {
                if (listed == self.compiled_count or self.links[number].newer != newer) return false;
                newer = number;
                listed += 1;
            }
            return listed == self.compiled_count and newer == self.oldest;
        }
    };
}

const testing = std.testing;

fn key(first: u64, tail: u8) [32]u8 {
    var hash = @as([32]u8, @splat(tail));
    std.mem.writeInt(u64, hash[0..8], first, .little);
    return hash;
}

test "cold scans and ineligible contracts never evict compiled programs" {
    const allocator = testing.allocator;
    var cache = try AssemblyCache.init(allocator, .{ .capacity = 2, .hot_threshold = 2 });
    defer cache.deinit();

    const stop = [_]u8{0x00};
    const add = [_]u8{ 0x60, 0x01, 0x60, 0x02, 0x01, 0x00 };
    const sload = [_]u8{ 0x60, 0x00, 0x54, 0x00 };
    const h1 = key(1, 1);
    const h2 = key(2, 2);
    const h3 = key(3, 3);

    // Compile h1 and h2 (fill compiled capacity = 2).
    try testing.expect((try cache.lookup(&h1, &stop)) == null);
    const p1 = (try cache.lookup(&h1, &stop)).?;
    try testing.expect((try cache.lookup(&h2, &add)) == null);
    const p2 = (try cache.lookup(&h2, &add)).?;
    try testing.expectEqual(@as(usize, 2), cache.compiled_count);
    try testing.expectEqual(@as(u64, 2), cache.compiles);

    // Repeated ineligible lookups never evict h1 or h2.
    for (0..5) |_| try testing.expect((try cache.lookup(&h3, &sload)) == null);
    try testing.expectEqual(@as(usize, 2), cache.compiled_count);
    try testing.expectEqual(@as(u64, 0), cache.evictions);

    // A wave of one-shot cold contracts never evicts h1 or h2.
    for (10..60) |i| {
        const cold = key(i, @truncate(i));
        try testing.expect((try cache.lookup(&cold, &stop)) == null);
    }
    try testing.expectEqual(@as(usize, 2), cache.compiled_count);
    try testing.expectEqual(@as(u64, 0), cache.evictions);
    try testing.expectEqual(p1, (try cache.lookup(&h1, &stop)).?);
    try testing.expectEqual(p2, (try cache.lookup(&h2, &add)).?);
    try testing.expect(cache.isConsistent());
}

test "frequency-gated admission protects hot compiled programs from low-hit bursts" {
    const allocator = testing.allocator;
    var cache = try AssemblyCache.init(allocator, .{ .capacity = 2, .hot_threshold = 2 });
    defer cache.deinit();

    const stop = [_]u8{0x00};
    const h1 = key(1, 1);
    const h2 = key(2, 2);
    const h3 = key(3, 3);

    // Warm h1 and h2 to 10 hits each.
    for (0..10) |_| _ = try cache.lookup(&h1, &stop);
    for (0..10) |_| _ = try cache.lookup(&h2, &stop);
    try testing.expectEqual(@as(usize, 2), cache.compiled_count);
    try testing.expectEqual(@as(u64, 2), cache.compiles);

    // h3 called 10 times does not evict h1 or h2 (10 <= 10).
    for (0..10) |_| try testing.expect((try cache.lookup(&h3, &stop)) == null);
    try testing.expectEqual(@as(u64, 2), cache.compiles);
    try testing.expectEqual(@as(u64, 0), cache.evictions);
    try testing.expect(cache.admission_rejects > 0);

    // On the 11th hit, h3 beats the coldest victim (11 > 10) and is admitted.
    try testing.expect((try cache.lookup(&h3, &stop)) != null);
    try testing.expectEqual(@as(usize, 2), cache.compiled_count);
    try testing.expectEqual(@as(u64, 3), cache.compiles);
    try testing.expectEqual(@as(u64, 1), cache.evictions);
    try testing.expect(cache.isConsistent());
}

test "a pinned program survives eviction pressure and blocks insertion only when all are pinned" {
    const allocator = testing.allocator;
    var cache = try AssemblyCache.init(allocator, .{ .capacity = 2, .hot_threshold = 1 });
    defer cache.deinit();
    const stop = [_]u8{0x00};
    const h1 = @as([32]u8, @splat(1));
    const h2 = @as([32]u8, @splat(2));
    const h3 = @as([32]u8, @splat(3));
    const h4 = @as([32]u8, @splat(4));

    const first = (try cache.lookup(&h1, &stop)).?;
    cache.pin(first);
    try testing.expect((try cache.lookup(&h2, &stop)) != null);
    // h1 is the least recently used, but it is running: h2 goes instead.
    const third = (try cache.lookup(&h3, &stop)).?;
    try testing.expectEqual(@as(usize, 2), cache.len());
    try testing.expectEqual(first, (try cache.lookup(&h1, &stop)).?);
    try testing.expect(first.words.len > 0);

    // With every entry pinned a new key is refused and nothing changes.
    cache.pin(third);
    try testing.expect((try cache.lookup(&h4, &stop)) == null);
    try testing.expectEqual(@as(usize, 2), cache.compiled_count);
    try testing.expect(cache.isConsistent());

    // Pins nest; the last unpin makes the entry evictable again.
    cache.pin(first);
    cache.unpin(first);
    cache.unpin(first);
    cache.unpin(third);
    try testing.expect((try cache.lookup(&h4, &stop)) != null);
    try testing.expectEqual(@as(usize, 2), cache.len());
    try testing.expect(cache.isConsistent());
}

test "cache rejects a zero threshold and impossible capacities" {
    const allocator = testing.allocator;
    try testing.expectError(error.InvalidConfig, AssemblyCache.init(allocator, .{ .hot_threshold = 0 }));
    try testing.expectError(error.InvalidConfig, AssemblyCache.init(allocator, .{ .capacity = 0 }));
    try testing.expectError(error.InvalidConfig, AssemblyCache.init(allocator, .{ .capacity = max_capacity + 1 }));
    try testing.expectError(error.InvalidConfig, JitCache.init(allocator, .{ .hot_threshold = 0 }));
}

test "a hash hit never returns code compiled from different bytes" {
    var cache = try AssemblyCache.init(testing.allocator, .{});
    defer cache.deinit();
    const hash = @as([32]u8, @splat(3));
    try testing.expectEqual(null, try cache.lookup(&hash, &.{0x00}));
    const first = (try cache.lookup(&hash, &.{0x00})).?;
    try testing.expect((try cache.lookup(&hash, &.{0xfe})) == null);
    try testing.expect((try cache.lookup(&hash, &.{ 0x00, 0x00 })) == null);
    try testing.expect((try cache.lookup(&hash, &.{})) == null);
    try testing.expectEqual(first, (try cache.lookup(&hash, &.{0x00})).?);
    try testing.expectEqual(@as(usize, 1), cache.len());
}

test "keys with a fully equal 64-bit tag stay distinct entries" {
    const allocator = testing.allocator;
    var cache = try AssemblyCache.init(allocator, .{ .capacity = 3, .hot_threshold = 1 });
    defer cache.deinit();
    // Same first 8 bytes and same options: the index tags are identical.
    const a = key(0xDEAD_BEEF, 1);
    const b = key(0xDEAD_BEEF, 2);
    const c = key(0xDEAD_BEEF, 3);
    const d = key(0xDEAD_BEEF, 4);
    const code_a = [_]u8{ 0x60, 0x0A, 0x00 };
    const code_b = [_]u8{ 0x60, 0x0B, 0x00 };
    const code_c = [_]u8{ 0x60, 0x0C, 0x00 };
    const code_d = [_]u8{ 0x60, 0x0D, 0x00 };

    const program_a = (try cache.lookup(&a, &code_a)).?;
    const words_a = try allocator.dupe(u32, program_a.words);
    defer allocator.free(words_a);
    const program_b = (try cache.lookup(&b, &code_b)).?;
    try testing.expect(!std.mem.eql(u32, words_a, program_b.words));
    _ = (try cache.lookup(&c, &code_c)).?;
    try testing.expectEqual(@as(usize, 3), cache.len());
    try testing.expectEqual(@as(usize, 3), cache.compiled_count);
    // Each key still resolves to the program for its own bytes.
    try testing.expectEqualSlices(u32, words_a, (try cache.lookup(&a, &code_a)).?.words);
    try testing.expect((try cache.lookup(&a, &code_b)) == null);
    try testing.expect(cache.isConsistent());

    // A fourth colliding key evicts b, the least recently used.
    _ = (try cache.lookup(&c, &code_c)).?;
    _ = (try cache.lookup(&d, &code_d)).?;
    try testing.expectEqual(@as(usize, 3), cache.len());
    try testing.expect(cache.isConsistent());
    try testing.expectEqualSlices(u32, words_a, (try cache.lookup(&a, &code_a)).?.words);
    _ = (try cache.lookup(&c, &code_c)).?;
    _ = (try cache.lookup(&d, &code_d)).?;
    try testing.expectEqual(@as(usize, 3), cache.compiled_count);
    _ = (try cache.lookup(&b, &code_b)).?;
    try testing.expectEqual(@as(usize, 3), cache.len());
    try testing.expect(cache.isConsistent());
}

test "the same bytecode under two gas schedules is two programs" {
    const allocator = testing.allocator;
    var cache = try AssemblyCache.init(allocator, .{ .hot_threshold = 1 });
    defer cache.deinit();
    // PUSH1 0xFF PUSH1 2 EXP STOP
    const code = [_]u8{ 0x60, 0xFF, 0x60, 0x02, 0x0A, 0x00 };
    const hash = @as([32]u8, @splat(9));
    const old = Options.forFork(.tangerine_whistle);
    const new = Options.forFork(.spurious_dragon);

    const before = (try cache.lookupWith(&hash, &code, old)).?;
    const before_words = try allocator.dupe(u32, before.words);
    defer allocator.free(before_words);
    const after = (try cache.lookupWith(&hash, &code, new)).?;
    try testing.expectEqual(@as(usize, 2), cache.len());
    try testing.expectEqual(before_words.len, after.words.len);
    var differing: usize = 0;
    for (before_words, after.words) |x, y| {
        if (x == y) continue;
        differing += 1;
        try testing.expectEqual(@as(u32, 0xF1002AB5), x);
        try testing.expectEqual(@as(u32, 0xF100CAB5), y);
    }
    try testing.expectEqual(@as(usize, 1), differing);
    try testing.expectEqualSlices(u32, before_words, (try cache.lookupWith(&hash, &code, old)).?.words);
    try testing.expect(cache.isConsistent());
}

test "random lookups preserve invariants and bound capacity under frequency-gated admission" {
    const allocator = testing.allocator;
    const capacity = 5;
    var cache = try AssemblyCache.init(allocator, .{ .capacity = capacity, .hot_threshold = 3 });
    defer cache.deinit();

    var prng = std.Random.DefaultPrng.init(0x1CACE);
    const random = prng.random();
    for (0..4000) |_| {
        // 16 keys over 3 distinct tags; odd ids are ineligible code.
        const id = random.uintLessThan(u8, 16);
        const hash = key(id % 3, id);
        const code = [_]u8{ 0x60, id, if (id % 2 == 1) 0x54 else 0x50, 0x00 };
        const got = try cache.lookup(&hash, &code);
        if (id % 2 == 1) try testing.expect(got == null);
        try testing.expect(cache.len() <= capacity);
        try testing.expectEqual(cache.len(), cache.compiled_count);
        if (!cache.isConsistent()) return error.TestUnexpectedResult;
    }
    try testing.expectEqual(@as(usize, capacity), cache.compiled_count);
}

test "periodic aging lets newly hot contracts displace stale residents" {
    const allocator = testing.allocator;
    var cache = try AssemblyCache.init(allocator, .{ .capacity = 2, .hot_threshold = 2 });
    defer cache.deinit();
    cache.decay_interval = 16;

    const stop = [_]u8{0x00};
    const h1 = key(1, 1);
    const h2 = key(2, 2);
    const h3 = key(3, 3);

    for (0..8) |_| _ = try cache.lookup(&h1, &stop);
    for (0..8) |_| _ = try cache.lookup(&h2, &stop);
    try testing.expectEqual(@as(usize, 2), cache.compiled_count);

    // Repeated hits on h3 trigger aging sweeps until h3 surpasses the stale residents.
    var admitted = false;
    for (0..32) |_| {
        if ((try cache.lookup(&h3, &stop)) != null) {
            admitted = true;
            break;
        }
    }
    try testing.expect(admitted);
    try testing.expect(cache.isConsistent());
}

test "the native cache reports no program where native code cannot run" {
    if (comptime compiler.native_supported) return;
    var cache = try JitCache.init(testing.allocator, .{ .hot_threshold = 1 });
    defer cache.deinit();
    const hash = @as([32]u8, @splat(1));
    try testing.expect((try cache.lookup(&hash, &.{0x00})) == null);
    try testing.expectEqual(@as(usize, 0), cache.len());
}
test "self_gas ski-rental policy skips tiny stubs and promotes by gas proportional to code size" {
    const allocator = testing.allocator;
    var cache = try AssemblyCache.init(allocator, .{
        .capacity = 4,
        .hot_threshold = 2,
        .admission = .self_gas,
        .min_code_bytes = 256,
        .gas_min = 10_000,
        .gas_per_byte = 100,
        .compile_floor_bytes = 256,
    });
    defer cache.deinit();

    // Tiny 4-byte stub never compiles even with huge gas.
    const tiny = [_]u8{ 0x60, 0x01, 0x50, 0x00 };
    const h_tiny = key(10, 1);
    for (0..10) |_| {
        try testing.expect((try cache.lookup(&h_tiny, &tiny)) == null);
        cache.recordWork(&h_tiny, tiny.len, cache.config.options, 1_000_000, 0);
    }
    try testing.expectEqual(@as(u64, 0), cache.compiles);

    // 300-byte contract requires 10_000 + 100*300 = 40_000 self-gas.
    var med: [300]u8 = @splat(0x00);
    med[0] = 0x5B;
    const h_med = key(20, 2);
    // Call 1: never compiles before any work is recorded.
    try testing.expect((try cache.lookup(&h_med, &med)) == null);
    cache.recordWork(&h_med, med.len, cache.config.options, 25_000, 0);
    // Call 2: 25_000 < 40_000, still interprets.
    try testing.expect((try cache.lookup(&h_med, &med)) == null);
    cache.recordWork(&h_med, med.len, cache.config.options, 20_000, 0);
    // Call 3: 45_000 >= 40_000 -> promotes and compiles!
    try testing.expect((try cache.lookup(&h_med, &med)) != null);
    try testing.expectEqual(@as(u64, 1), cache.compiles);
    try testing.expect(cache.isConsistent());
}

test "ski_rental_ticks policy calibrates from compiles and promotes heavy work" {
    const allocator = testing.allocator;
    var cache = try AssemblyCache.init(allocator, .{
        .capacity = 4,
        .hot_threshold = 2,
        .admission = .ski_rental_ticks,
        .min_code_bytes = 256,
        .ski_mult_x10 = 40,
        .compile_floor_bytes = 256,
    });
    defer cache.deinit();

    var code: [300]u8 = @splat(0x00);
    code[0] = 0x5B;
    const h1 = key(30, 1);
    // Single heavy call (>= 500k gas) arms cold bootstrap; call #2 compiles and calibrates.
    try testing.expect((try cache.lookup(&h1, &code)) == null);
    cache.recordWork(&h1, code.len, cache.config.options, 600_000, 100_000);
    try testing.expect((try cache.lookup(&h1, &code)) != null);
    try testing.expectEqual(@as(u64, 1), cache.compiles);
    try testing.expect(cache.ticks_per_byte_q8 > 0);
    try testing.expectEqual(@as(u32, 1), cache.cal_samples);

    // Second contract needs accumulated self ticks >= 4.0 * calibrated compile cost.
    const h2 = key(31, 2);
    try testing.expect((try cache.lookup(&h2, &code)) == null);
    cache.recordWork(&h2, code.len, cache.config.options, 1_000, 1);
    try testing.expect((try cache.lookup(&h2, &code)) == null);
    // Preemption spike on tiny gas (100 gas, 1e9 ticks) is clamped by the gas-proportional
    // cap so OS scheduling stalls cannot trigger spurious compilations.
    cache.recordWork(&h2, code.len, cache.config.options, 100, 1_000_000_000);
    try testing.expect((try cache.lookup(&h2, &code)) == null);
    // Legitimate heavy call (100k gas + high self-ticks) crosses 4.0x threshold cleanly.
    cache.recordWork(&h2, code.len, cache.config.options, 100_000, 1_000_000_000);
    try testing.expect((try cache.lookup(&h2, &code)) != null);
    try testing.expectEqual(@as(u64, 2), cache.compiles);
    try testing.expect(cache.isConsistent());
}

test "max_code_bytes evicts coldest unpinned entries while keeping pinned pointers stable" {
    const allocator = testing.allocator;
    const stop = [_]u8{0x00};
    const add = [_]u8{ 0x60, 0x01, 0x60, 0x02, 0x01, 0x00 };
    var probe = try AssemblyCache.init(allocator, .{ .capacity = 4, .hot_threshold = 1 });
    defer probe.deinit();
    const h0 = key(10, 1);
    const sample = (try probe.lookup(&h0, &add)).?;
    const one_bytes = AssemblyBackend.byteSize(sample);

    // Budget fits at most 2 programs even though capacity is 8.
    var cache = try AssemblyCache.init(allocator, .{
        .capacity = 8,
        .hot_threshold = 1,
        .max_code_bytes = one_bytes * 2,
    });
    defer cache.deinit();

    const h1 = key(1, 1);
    const h2 = key(2, 2);
    const h3 = key(3, 3);
    const p1 = (try cache.lookup(&h1, &add)).?;
    cache.pin(p1);
    defer cache.unpin(p1);
    const p2 = (try cache.lookup(&h2, &add)).?;
    _ = p2;
    try testing.expect(cache.total_code_bytes <= one_bytes * 2);
    try testing.expect(cache.isConsistent());

    // Inserting h3 must evict unpinned h2 (not pinned h1) and keep p1 valid.
    const p3 = (try cache.lookup(&h3, &stop)).?;
    try testing.expect(p3 != p1);
    try testing.expect(cache.total_code_bytes <= one_bytes * 2);
    try testing.expect(cache.isConsistent());
    try testing.expectEqual(p1, (try cache.lookup(&h1, &add)).?);
}

test "max_code_bytes rejects colder candidates in O(1) without redundant compiles" {
    const allocator = testing.allocator;
    const add = [_]u8{ 0x60, 0x01, 0x60, 0x02, 0x01, 0x00 };
    var probe = try AssemblyCache.init(allocator, .{ .capacity = 4, .hot_threshold = 1 });
    defer probe.deinit();
    const sample = (try probe.lookup(&key(1, 0), &add)).?;
    const one_bytes = AssemblyBackend.byteSize(sample);

    // Budget holds exactly 1 compiled program; hot_threshold=2 enables frequency gating.
    var cache = try AssemblyCache.init(allocator, .{
        .capacity = 8,
        .hot_threshold = 2,
        .max_code_bytes = one_bytes,
    });
    defer cache.deinit();

    const hot = key(10, 1);
    const cold = key(20, 2);
    // Warm up `hot` so its hit count is high (20).
    for (0..20) |_| _ = try cache.lookup(&hot, &add);
    try testing.expectEqual(@as(u64, 1), cache.compiles);

    // Calling `cold` 10 times exceeds hot_threshold (2) but stays below hot's hits (20):
    // must reject in O(1) without compiling or evicting `hot`.
    for (0..10) |_| try testing.expect((try cache.lookup(&cold, &add)) == null);
    try testing.expectEqual(@as(u64, 1), cache.compiles);
    try testing.expect(cache.admission_rejects >= 8);
    try testing.expect(cache.isConsistent());
}

test "recordGas promotes compute-heavy contracts ahead of call-count threshold" {
    const allocator = testing.allocator;
    var cache = try AssemblyCache.init(allocator, .{
        .capacity = 4,
        .hot_threshold = 256,
        .gas_weight_shift = 12,
    });
    defer cache.deinit();

    const code = [_]u8{ 0x60, 0x01, 0x60, 0x02, 0x01, 0x00 };
    const heavy = key(42, 1);
    const light = key(43, 2);

    // First call registers both in hot_sets.
    try testing.expect((try cache.lookup(&heavy, &code)) == null);
    try testing.expect((try cache.lookup(&light, &code)) == null);

    // Heavy contract burns 2M gas (~488 credits); light contract burns 2k gas (0 credits).
    cache.recordGas(&heavy, &code, 2_000_000);
    cache.recordGas(&light, &code, 2_000);

    try testing.expect((try cache.lookup(&heavy, &code)) != null);
    try testing.expect((try cache.lookup(&light, &code)) == null);
    try testing.expect(cache.isConsistent());
}

test "async background workers compile native programs off-thread without blocking" {
    if (comptime !compiler.native_supported or @import("builtin").single_threaded) return;
    const allocator = testing.allocator;
    var cache = try JitCache.init(allocator, .{
        .capacity = 16,
        .hot_threshold = 2,
        .bg_workers = 2,
        .content_addressed = true,
    });
    defer cache.deinit();

    const code = [_]u8{ 0x60, 0x07, 0x60, 0x05, 0x01, 0x5F, 0x52, 0x60, 0x20, 0x5F, 0xF3 };
    const h = key(77, 7);
    // Hit 1: cold; Hit 2: submits async job and returns null immediately without stalling.
    try testing.expect((try cache.lookup(&h, &code)) == null);
    try testing.expect((try cache.lookup(&h, &code)) == null);
    try testing.expectEqual(@as(u64, 1), cache.async_submissions);

    cache.waitIdle();
    const prog = (try cache.lookup(&h, &code)).?;
    try testing.expectEqual(@as(u64, 1), cache.async_completions);
    try testing.expect(cache.isConsistent());

    var frame: @import("root.zig").Frame = undefined;
    frame.init(100_000, &.{}, &@import("root.zig").default_helpers);
    defer frame.deinit();
    try testing.expectEqual(@import("root.zig").ExitCode.return_ok, prog.run(&frame.ctx));
    try testing.expectEqual(@as(u256, 12), std.mem.readInt(u256, frame.output()[0..32], .big));
}

test "oversized program larger than max_code_bytes is marked ineligible after one attempt" {
    const allocator = testing.allocator;
    var cache = try AssemblyCache.init(allocator, .{
        .capacity = 4,
        .hot_threshold = 1,
        .max_code_bytes = 1,
    });
    defer cache.deinit();

    const add = [_]u8{ 0x60, 0x01, 0x60, 0x02, 0x01, 0x00 };
    const k = key(99, 1);
    for (0..6) |_| {
        try testing.expect((try cache.lookup(&k, &add)) == null);
    }
    try testing.expectEqual(@as(u64, 1), cache.compile_attempts);
    try testing.expectEqual(@as(u64, 0), cache.compiles);
    try testing.expectEqual(@as(u64, 1), cache.admission_rejects);
    try testing.expect(cache.isConsistent());
}

test "template sharing pools work across PUSH32 clones, binds on call 1, widens safely, and respects pins" {
    if (comptime !compiler.native_supported) return;
    const allocator = testing.allocator;
    var opts: Options = .{};
    opts.stateful = true;
    var cache = try JitCache.init(allocator, .{
        .capacity = 4,
        .hot_threshold = 2,
        .admission = .self_gas,
        .min_code_bytes = 64,
        .gas_min = 10_000,
        .gas_per_byte = 100,
        .compile_floor_bytes = 64,
        .options = opts,
        .content_addressed = true,
        .enable_templates = true,
    });
    defer cache.deinit();

    // 77-byte clone family: PUSH32 imm0 (pc=0), PUSH32 imm1 (pc=33), ADD, CODESIZE, ADD, MSTORE, RETURN.
    const tail = [_]u8{ 0x01, 0x38, 0x01, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3 };
    const makeClone = struct {
        fn build(imm0: u256, imm1: u256) [77]u8 {
            var buf: [77]u8 = undefined;
            buf[0] = 0x7F;
            std.mem.writeInt(u256, buf[1..33], imm0, .big);
            buf[33] = 0x7F;
            std.mem.writeInt(u256, buf[34..66], imm1, .big);
            @memcpy(buf[66..], &tail);
            return buf;
        }
    }.build;

    const c1 = makeClone(0x100, 0x1000);
    const c2 = makeClone(0x200, 0x1000);
    const c3 = makeClone(0x300, 0x1000);
    // c4 differs in imm1 as well (pc=33) -> must trigger template widening!
    const c4 = makeClone(0x400, 0x2000);

    const h1 = key(101, 1);
    const h2 = key(102, 2);
    const h3 = key(103, 3);
    const h4 = key(104, 4);

    // Threshold = 10_000 + 100 * 77 = 17_700 gas. Neither c1 nor c2 reaches it alone,
    // but their pooled work (10_000 + 10_000 = 20_000) crosses threshold!
    try testing.expect((try cache.lookup(&h1, &c1)) == null);
    cache.recordWork(&h1, c1.len, opts, 10_000, 0);
    try testing.expect((try cache.lookup(&h2, &c2)) == null);
    cache.recordWork(&h2, c2.len, opts, 10_000, 0);

    // c1 returns on call 2: diffs against c2 (ref_body), sees pooled 20_000 >= 17_700 -> compiles ONE template!
    const p1 = (try cache.lookup(&h1, &c1)).?;
    try testing.expectEqual(@as(u64, 1), cache.compiles);
    try testing.expectEqual(@as(u64, 1), cache.template_compiles);

    // c3 has NEVER been called before (0 prior calls, 0 gas), yet binds on CALL 1 with ZERO compiles!
    const p3 = (try cache.lookup(&h3, &c3)).?;
    try testing.expectEqual(p1, p3);
    try testing.expectEqual(@as(u64, 1), cache.compiles);
    try testing.expectEqual(@as(u64, 1), cache.template_binds);

    // Execute the ONE shared native template on c1 and c3 and verify exact distinct outputs!
    const runOne = struct {
        fn exec(prog: *const compiler.Program, code: []const u8) !u256 {
            const jit_root = @import("root.zig");
            var frame: jit_root.Frame = undefined;
            frame.init(100_000, &.{}, &jit_root.default_helpers);
            defer frame.deinit();
            frame.ctx.code_ptr = code.ptr;
            frame.ctx.code_len = code.len;
            try testing.expectEqual(jit_root.ExitCode.return_ok, prog.run(&frame.ctx));
            return std.mem.readInt(u256, frame.output()[0..32], .big);
        }
    }.exec;
    try testing.expectEqual(@as(u256, 0x100 + 0x1000 + 77), try runOne(p1, &c1));
    try testing.expectEqual(@as(u256, 0x300 + 0x1000 + 77), try runOne(p3, &c3));

    // Pinned widening safety: pin p1, look up c4 (needs widening at pc=33) -> must defer (return null, no UAF).
    cache.pin(p1);
    try testing.expect((try cache.lookup(&h4, &c4)) == null);
    try testing.expectEqual(@as(u64, 0), cache.template_widens);
    cache.unpin(p1);

    // Once unpinned, c4 triggers in-place widening and all clones execute cleanly with exact values.
    const p4 = (try cache.lookup(&h4, &c4)).?;
    try testing.expectEqual(p1, p4);
    try testing.expectEqual(@as(u64, 1), cache.template_widens);
    try testing.expectEqual(@as(u256, 0x400 + 0x2000 + 77), try runOne(p4, &c4));
    try testing.expectEqual(@as(u256, 0x100 + 0x1000 + 77), try runOne(p4, &c1));
    try testing.expectEqual(@as(u256, 0x300 + 0x1000 + 77), try runOne(p4, &c3));
    try testing.expect(cache.isConsistent());

    // Repeat the pin case, but lose the narrow entry before the widening can
    // be installed. Recompilation must still read both clone-specific values.
    var retry = try JitCache.init(allocator, cache.config);
    defer retry.deinit();
    try testing.expect((try retry.lookup(&h1, &c1)) == null);
    retry.recordWork(&h1, c1.len, opts, 10_000, 0);
    try testing.expect((try retry.lookup(&h2, &c2)) == null);
    retry.recordWork(&h2, c2.len, opts, 10_000, 0);
    const narrow = (try retry.lookup(&h1, &c1)).?;
    retry.pin(narrow);
    try testing.expect((try retry.lookup(&h4, &c4)) == null);
    retry.unpin(narrow);
    try testing.expectEqual(@as(u64, 0), retry.template_widens);
    retry.evictToFreeList(retry.oldest);
    const rebuilt = (try retry.lookup(&h4, &c4)).?;
    try testing.expectEqual(@as(u256, 0x400 + 0x2000 + 77), try runOne(rebuilt, &c4));
    try testing.expectEqual(@as(u256, 0x100 + 0x1000 + 77), try runOne(rebuilt, &c1));
    try testing.expect(retry.isConsistent());
}

test "async template compilation calibrates ticks and binds clones off-thread" {
    if (comptime !compiler.native_supported or builtin.single_threaded) return;
    const allocator = testing.allocator;
    var opts: Options = .{};
    opts.stateful = true;
    var cache = try JitCache.init(allocator, .{
        .capacity = 16,
        .hot_threshold = 2,
        .admission = .ski_rental_ticks,
        .min_code_bytes = 64,
        .compile_floor_bytes = 64,
        .options = opts,
        .content_addressed = true,
        .enable_templates = true,
        .bg_workers = 1,
        .async_ski_mult_x10 = 2,
    });
    defer cache.deinit();

    const tail = [_]u8{ 0x01, 0x38, 0x01, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3 };
    const makeClone = struct {
        fn build(imm0: u256) [77]u8 {
            var buf: [77]u8 = undefined;
            buf[0] = 0x7F;
            std.mem.writeInt(u256, buf[1..33], imm0, .big);
            buf[33] = 0x7F;
            std.mem.writeInt(u256, buf[34..66], 0x1000, .big);
            @memcpy(buf[66..], &tail);
            return buf;
        }
    }.build;

    const c1 = makeClone(0x10);
    const c2 = makeClone(0x20);
    const c3 = makeClone(0x30);
    const h1 = key(201, 1);
    const h2 = key(202, 2);
    const h3 = key(203, 3);

    try testing.expect((try cache.lookup(&h1, &c1)) == null);
    cache.recordWork(&h1, c1.len, opts, 50_000, 5_000);
    try testing.expect((try cache.lookup(&h2, &c2)) == null);
    cache.recordWork(&h2, c2.len, opts, 50_000, 5_000);
    // Pooled calls == 2 meets async cold-bootstrap threshold for templates -> enqueues off-thread!
    try testing.expect((try cache.lookup(&h1, &c1)) == null);
    try testing.expectEqual(@as(u64, 1), cache.async_submissions);

    cache.waitIdle();
    try testing.expectEqual(@as(u64, 1), cache.async_completions);
    try testing.expectEqual(@as(u64, 1), cache.template_compiles);
    try testing.expect(cache.ticks_per_byte_q8 > 0);
    try testing.expect(cache.cal_samples >= 1);

    // c3 binds on its very first lookup with zero extra compiles.
    const p3 = (try cache.lookup(&h3, &c3)).?;
    try testing.expectEqual(@as(u64, 1), cache.compiles);
    try testing.expectEqual(@as(u64, 1), cache.template_binds);
    var frame: @import("root.zig").Frame = undefined;
    frame.init(100_000, &.{}, &@import("root.zig").default_helpers);
    defer frame.deinit();
    frame.ctx.code_ptr = &c3;
    frame.ctx.code_len = c3.len;
    try testing.expectEqual(@import("root.zig").ExitCode.return_ok, p3.run(&frame.ctx));
    try testing.expectEqual(@as(u256, 0x30 + 0x1000 + 77), std.mem.readInt(u256, frame.output()[0..32], .big));
    try testing.expect(cache.isConsistent());
}

test "max_compile_code_bytes keeps longer bytecode interpreted and tracks no work for it" {
    const allocator = testing.allocator;
    var cache = try AssemblyCache.init(allocator, .{
        .capacity = 4,
        .hot_threshold = 1,
        .max_compile_code_bytes = 6,
    });
    defer cache.deinit();

    const fits = [_]u8{ 0x60, 0x01, 0x60, 0x02, 0x01, 0x00 };
    const long = [_]u8{ 0x60, 0x01, 0x60, 0x02, 0x01, 0x50, 0x00 };
    const k_long = key(7, 1);
    for (0..5) |_| try testing.expect((try cache.lookup(&k_long, &long)) == null);
    try testing.expectEqual(@as(u64, 0), cache.compile_attempts);
    try testing.expect((try cache.lookup(&key(8, 1), &fits)) != null);
    try testing.expectEqual(@as(u64, 1), cache.compiles);

    var by_gas = try AssemblyCache.init(allocator, .{
        .capacity = 4,
        .hot_threshold = 2,
        .admission = .self_gas,
        .gas_min = 1,
        .gas_per_byte = 0,
        .compile_floor_bytes = 1,
        .max_compile_code_bytes = 6,
    });
    defer by_gas.deinit();
    for (0..5) |_| {
        try testing.expect((try by_gas.lookup(&k_long, &long)) == null);
        by_gas.recordWork(&k_long, long.len, by_gas.config.options, 1_000_000, 0);
    }
    try testing.expectEqual(@as(u64, 0), by_gas.compile_attempts);
    try testing.expect(by_gas.isConsistent());
}

test "Config.fromPolicy maps every TierPolicy field and normalizes eager policies" {
    const policy: TierPolicy = .{
        .admission = .self_gas,
        .call_threshold = 7,
        .bytes_per_hit = 128,
        .gas_weight_shift = 3,
        .gas_min = 11,
        .gas_per_byte = 13,
        .ski_mult_x10 = 17,
        .compile_floor_bytes = 19,
        .min_code_bytes = 23,
        .max_code_bytes = 29,
        .cache_capacity = 31,
        .max_native_bytes = 37,
        .compile = .sync,
        .enable_templates = true,
        .async_ski_mult_x10 = 41,
    };
    const config = Config.fromPolicy(policy, .{});
    try testing.expectEqual(AdmissionPolicy.self_gas, config.admission);
    try testing.expectEqual(@as(u32, 7), config.hot_threshold);
    try testing.expectEqual(@as(u32, 128), config.bytes_per_hit);
    try testing.expectEqual(@as(u6, 3), config.gas_weight_shift);
    try testing.expectEqual(@as(u64, 11), config.gas_min);
    try testing.expectEqual(@as(u64, 13), config.gas_per_byte);
    try testing.expectEqual(@as(u32, 17), config.ski_mult_x10);
    try testing.expectEqual(@as(u32, 19), config.compile_floor_bytes);
    try testing.expectEqual(@as(u32, 23), config.min_code_bytes);
    try testing.expectEqual(@as(u32, 29), config.max_compile_code_bytes);
    try testing.expectEqual(@as(usize, 31), config.capacity);
    try testing.expectEqual(@as(usize, 37), config.max_code_bytes);
    try testing.expectEqual(@as(usize, 0), config.bg_workers);
    try testing.expectEqual(@as(u32, 41), config.async_ski_mult_x10);
    try testing.expect(config.enable_templates);

    var eager = policy;
    eager.call_threshold = 0;
    const eager_config = Config.fromPolicy(eager, .{});
    try testing.expectEqual(AdmissionPolicy.call_count, eager_config.admission);
    try testing.expectEqual(@as(u32, 1), eager_config.hot_threshold);
    try testing.expectEqual(@as(u32, 0), eager_config.min_code_bytes);
    try testing.expectEqual(@as(u32, 0), eager_config.bytes_per_hit);
    try testing.expect(!eager_config.enable_templates);
    var eager_background = eager;
    eager_background.compile = .{ .background = 2 };
    try testing.expectEqual(@as(usize, 0), Config.fromPolicy(eager_background, .{}).bg_workers);

    if (!builtin.single_threaded) {
        var background = policy;
        background.compile = .{ .background = 2 };
        const background_config = Config.fromPolicy(background, .{});
        try testing.expectEqual(@as(usize, 2), background_config.bg_workers);
        try testing.expect(background_config.bg_allocator != null);
    }
}
