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
const jit_mem = @import("jit_mem.zig");
const options_mod = @import("options.zig");
const audit = @import("audit.zig");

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

pub const AdmissionPolicy = enum {
    /// Legacy invocation-count policy: compile on the hit reaching
    /// `hot_threshold + code.len / bytes_per_hit`.
    call_count,
    /// Deterministic exclusive self-gas Ski-Rental policy: accumulate decayed
    /// exclusive gas executed in Tier 0/1 and compile once
    /// `decayed_self_gas >= gas_min + gas_per_byte * max(code.len, compile_floor_bytes)`.
    self_gas,
    /// Self-calibrating hardware-tick Ski-Rental policy: accumulate decayed
    /// exclusive interpreter ticks (`rdtsc`/`cntvct_el0`) on uncompiled frames
    /// and calibrate `ticks_per_byte` from actual compilation timings on this CPU.
    /// Compiles once `decayed_interp_ticks >= (ski_mult_x10 / 10) * est_compile_ticks(code.len)`.
    ski_rental_ticks,
};

pub const Config = struct {
    capacity: usize = 64,
    hot_threshold: u32 = 2,
    /// Optional bytecode-size cost scaling (call_count mode): when > 0, effective
    /// admission threshold is `hot_threshold + code.len / bytes_per_hit`.
    bytes_per_hit: u32 = 0,
    /// Optional minimum bytecode length for JIT admission (skips tiny forwarding stubs/proxies).
    min_code_bytes: u32 = 0,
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
    options: Options = .{},
    /// The caller guarantees that the hash it presents is a collision-resistant
    /// digest of the code (the EVM stores code under its keccak256). A compiled
    /// hit then checks the length only instead of comparing every byte.
    content_addressed: bool = false,
    /// When true, records `last_compile_ns` around cold compilations (used by JIT audit).
    record_compile_timing: bool = false,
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
};

pub const JitCache = Cache(NativeBackend);
pub const AssemblyCache = Cache(AssemblyBackend);

const none = std.math.maxInt(u32);
/// Per compiled entry: its neighbours in the recency list and its index slot.
const Link = struct { newer: u32, older: u32, slot: u32 };
/// Direct-mapped recent-hit cache slot storing the tag alongside the entry index
/// so misses reject in L1 without dereferencing `entries[idx]`.
const RecentSlot = struct { tag: u64 = 0, idx: u32 = none };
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
    _pad: u8 = 0,
};
comptime {
    if (@sizeOf(HotSlot) != 16) @compileError("HotSlot must remain 16 bytes (4 ways per 64B cache line)");
}
const HotSet = [hot_ways]HotSlot;
/// Number of unpinned entries sampled from the LRU tail during frequency-gated eviction.
const evict_sample_len: usize = 8;

pub fn Cache(comptime Backend: type) type {
    return struct {
        allocator: std.mem.Allocator,
        config: Config,
        /// Per slot: the key tag. Meaningful only where `slots` is nonzero.
        tags: []u64,
        /// Per slot: entry number + 1, or 0 when the slot is empty.
        slots: []u32,
        /// Entries `[0..count)` are live compiled programs.
        entries: []Entry,
        /// Recency list threaded through the compiled entries, and each entry's slot.
        links: []Link,
        /// Separate 4-way set-associative directory for cold/ineligible hit tracking.
        hot_sets: []HotSet,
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
        /// 64-entry direct-mapped fast-hit table indexed by `hash[0] & 63` to
        /// bypass open-addressed probing on repeated and ping-ponging calls.
        recent: [64]RecentSlot = @splat(.{}),
        /// Temporary buffers of one compilation. Reset, with its memory kept,
        /// after each one, so later compilations allocate nothing.
        scratch: std.heap.ArenaAllocator,
        /// Shared executable slab pool for native code allocations.
        exec_pool: jit_mem.ExecPool,
        count: u32 = 0,
        newest: u32 = none,
        oldest: u32 = none,
        compiled_count: usize = 0,
        compiles: u64 = 0,
        evictions: u64 = 0,
        admission_rejects: u64 = 0,
        last_compile_ns: u64 = 0,
        last_native_len: u32 = 0,
        last_mapped_len: u32 = 0,
        /// Self-calibrated EMA of `(compile_ticks >> tick_shift) * 256 / max(code_len, 256)`
        /// for `.ski_rental_ticks` mode (0 until the first native compile completes).
        ticks_per_byte_q8: u64 = 0,
        cal_samples: u32 = 0,

        const Self = @This();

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
        };

        pub fn init(allocator: std.mem.Allocator, config: Config) error{ InvalidConfig, OutOfMemory }!Self {
            if (config.capacity == 0 or config.capacity > max_capacity) return error.InvalidConfig;
            if (config.hot_threshold == 0) return error.InvalidConfig;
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
            const links = try allocator.alloc(Link, config.capacity);
            errdefer allocator.free(links);
            const hot_sets = try allocator.alloc(HotSet, hot_set_count);
            @memset(hot_sets, @as(HotSet, @splat(.{})));
            const decay_interval: u32 = @intCast(@max(hot_set_count * 64, 131_072));
            return .{
                .allocator = allocator,
                .config = config,
                .tags = tags,
                .slots = slots,
                .entries = entries,
                .links = links,
                .hot_sets = hot_sets,
                .scratch = std.heap.ArenaAllocator.init(allocator),
                .exec_pool = jit_mem.ExecPool.init(allocator),
                .home_shift = @intCast(64 - @as(u7, std.math.log2_int(usize, slot_count))),
                .hot_mask = hot_set_count - 1,
                .decay_interval = decay_interval,
                .default_options_bits = config.options.bits(),
                .default_kinds = analysis.kindTable(config.options),
            };
        }

        fn computeHotSetCount(capacity: usize) usize {
            if (capacity <= 8) return 64;
            const desired = @max(capacity * 4, 2048);
            const capped = @min(desired, 16384);
            return std.math.ceilPowerOfTwo(usize, capped) catch 16384;
        }

        pub fn deinit(self: *Self) void {
            for (self.entries[0..self.count]) |*entry| self.release(entry);
            self.exec_pool.deinit();
            self.scratch.deinit();
            self.allocator.free(self.tags);
            self.allocator.free(self.slots);
            self.allocator.free(self.entries);
            self.allocator.free(self.links);
            self.allocator.free(self.hot_sets);
            self.count = 0;
            self.recent = @splat(.{});
        }

        fn release(self: *Self, entry: *Entry) void {
            Backend.destroy(&entry.program, self.allocator);
            if (entry.code.len != 0) self.allocator.free(entry.code);
            entry.code = &.{};
            entry.code_len = 0;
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

        fn findSlot(self: *const Self, tag: u64, hash: *const [32]u8, options_bits: u64) ?usize {
            const mask = self.slots.len - 1;
            var slot = self.home(tag);
            while (self.slots[slot] != 0) : (slot = (slot + 1) & mask) {
                if (self.tags[slot] != tag) continue;
                const entry = &self.entries[self.slots[slot] - 1];
                if (entry.options_bits == options_bits and std.mem.eql(u8, &entry.hash, hash)) return slot;
            }
            return null;
        }

        fn insertSlot(self: *Self, tag: u64, number: u32) void {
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

        fn promote(self: *Self, number: u32, tag: u64) void {
            if (self.newest != number) {
                self.unlink(number);
                self.linkNewest(number);
            }
            self.recent[self.entries[number].hash[0] & 63] = .{ .tag = tag, .idx = number };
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
                const sample_q8 = std.math.clamp(raw_q8, @max(self.ticks_per_byte_q8 >> 1, 1), self.ticks_per_byte_q8 << 1);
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
                    // Prefer evicting non-ineligible cold entries over ineligible markers.
                    const score = slot.hits +| (if (slot.ineligible) @as(u32, 8) else 0);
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

        /// Periodically halves all frequency counters (TinyLFU aging) so workloads
        /// that shift across blocks can displace formerly hot contracts.
        fn maybeDecay(self: *Self) void {
            self.lookups_since_decay += 1;
            if (self.lookups_since_decay >= self.decay_interval) {
                @branchHint(.cold);
                self.lookups_since_decay = 0;
                for (self.entries[0..self.count]) |*entry| entry.hits >>= 1;
                for (self.hot_sets) |*set| {
                    for (set) |*slot| {
                        if (slot.tag != 0) slot.hits >>= 1;
                    }
                }
            }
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
            const victim = &self.entries[number];
            const htag = victim.hot_tag;
            const decayed = victim.hits >> 1;
            const rslot = victim.hash[0] & 63;
            if (self.recent[rslot].idx == number) self.recent[rslot] = .{};
            self.removeSlot(self.links[number].slot);
            self.unlink(number);
            self.release(victim);
            self.evictions += 1;
            self.seedEvictedHot(htag, decayed);
        }

        /// Keeps `program`, a result of `lookup`, alive across later lookups
        /// until the matching `unpin`. A host pins a program for as long as it
        /// runs: a nested call looks up other code, which may evict.
        pub fn pin(self: *Self, program: *const Backend.Program) void {
            _ = self;
            const entry: *Entry = @fieldParentPtr("program", @constCast(program));
            entry.pins +|= 1;
        }

        pub fn unpin(self: *Self, program: *const Backend.Program) void {
            _ = self;
            const entry: *Entry = @fieldParentPtr("program", @constCast(program));
            entry.pins -|= 1;
        }

        fn findCompiled(self: *const Self, tag: u64, hash: *const [32]u8, options_bits: u64) ?u32 {
            const rec = self.recent[hash[0] & 63];
            if (rec.idx != none and rec.tag == tag) {
                const entry = &self.entries[rec.idx];
                if (entry.options_bits == options_bits and std.mem.eql(u8, &entry.hash, hash)) {
                    @branchHint(.likely);
                    return rec.idx;
                }
            }
            const slot = self.findSlot(tag, hash, options_bits) orelse return null;
            return self.slots[slot] - 1;
        }

        /// `lookupWith` under the cache's configured options.
        pub fn lookup(self: *Self, hash: *const [32]u8, code: []const u8) Backend.Error!?*const Backend.Program {
            return self.lookupKeyed(hash, code, self.config.options, self.default_options_bits);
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

        fn lookupKeyed(
            self: *Self,
            hash: *const [32]u8,
            code: []const u8,
            options: Options,
            options_bits: u64,
        ) Backend.Error!?*const Backend.Program {
            if (comptime !Backend.available) return null;
            self.maybeDecay();
            const tag = makeTag(hash, options_bits);
            if (self.findCompiled(tag, hash, options_bits)) |number| {
                @branchHint(.likely);
                self.promote(number, tag);
                const entry = &self.entries[number];
                entry.hits +|= entry.work_per_hit;
                return if (self.sameCode(entry, code)) &entry.program else null;
            }
            return self.lookupMiss(tag, hash, code, options, options_bits);
        }

        fn lookupMiss(
            self: *Self,
            tag: u64,
            hash: *const [32]u8,
            code: []const u8,
            options: Options,
            options_bits: u64,
        ) Backend.Error!?*const Backend.Program {
            if (self.config.min_code_bytes > 0 and code.len < self.config.min_code_bytes) {
                return null;
            }
            const htag = makeHotTag(hash, options_bits);
            const hot_slot: *HotSlot = switch (self.config.admission) {
                .call_count => blk: {
                    const slot = self.touchHot(htag);
                    if (slot.ineligible) return null;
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
                    if (slot.ineligible) return null;
                    const min_prior_calls: u32 = self.config.hot_threshold -| 1;
                    if (slot.calls < min_prior_calls) return null;
                    const eff_len: u64 = @max(code.len, self.config.compile_floor_bytes);
                    const req_work_u64: u64 = (self.config.gas_min + self.config.gas_per_byte * eff_len) >> 3;
                    const req_work: u32 = @intCast(@min(@max(req_work_u64, 1), std.math.maxInt(u32)));
                    if (slot.hits < req_work) return null;
                    break :blk slot;
                },
                .ski_rental_ticks => blk: {
                    const slot = self.findHot(htag) orelse return null;
                    if (slot.ineligible) return null;
                    const min_prior_calls: u32 = self.config.hot_threshold -| 1;
                    if (slot.calls < min_prior_calls) return null;
                    if (self.ticks_per_byte_q8 == 0) {
                        // Cold bootstrap before first calibration compile: admit first
                        // genuinely hot contract (64+ calls or >= 500k single-call gas).
                        if (slot.calls < 64) return null;
                    } else {
                        const eff_len: u64 = @max(code.len, self.config.compile_floor_bytes);
                        const est_comp_units: u64 = (@as(u64, self.ticks_per_byte_q8) * eff_len) >> 8;
                        const req_work_u64: u64 = (est_comp_units * self.config.ski_mult_x10) / 10;
                        const req_work: u32 = @intCast(@min(@max(req_work_u64, 1), std.math.maxInt(u32)));
                        if (slot.hits < req_work) return null;
                    }
                    break :blk slot;
                },
            };
            const candidate_hits = hot_slot.hits;

            const is_full = self.count == self.entries.len;
            const victim_idx: u32 = if (is_full) self.selectVictim(candidate_hits) orelse {
                self.admission_rejects += 1;
                return null;
            } else self.count;

            const compile_t0: u64 = if (self.config.record_compile_timing) audit.nowNs() else 0;
            const compile_tick0: u64 = if (self.config.admission == .ski_rental_ticks) readTicks() else 0;
            var program = (try self.compile(code, options, options_bits)) orelse {
                hot_slot.ineligible = true;
                return null;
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
            const owned_code = if (self.config.content_addressed) &.{} else try self.allocator.dupe(u8, code);

            const work_per_hit: u32 = if (self.config.admission == .call_count)
                1
            else
                @max(candidate_hits / @max(@as(u32, hot_slot.calls), 1), 1);
            hot_slot.hits = 0;
            hot_slot.calls = 0;
            if (is_full) {
                self.evictEntry(victim_idx);
            } else {
                self.count += 1;
            }
            self.entries[victim_idx] = .{
                .hash = hash.*,
                .options_bits = options_bits,
                .hot_tag = htag,
                .hits = candidate_hits,
                .work_per_hit = work_per_hit,
                .program = program,
                .code = owned_code,
                .code_len = code.len,
            };
            self.insertSlot(tag, victim_idx);
            self.linkNewest(victim_idx);
            self.recent[hash[0] & 63] = .{ .tag = tag, .idx = victim_idx };
            self.compiled_count += 1;
            self.compiles += 1;
            return &self.entries[victim_idx].program;
        }

        fn compile(self: *Self, code: []const u8, options: Options, options_bits: u64) Backend.Error!?Backend.Program {
            const use_default = options_bits == self.default_options_bits;
            if (comptime !Backend.scratch_compiles) {
                if (comptime Backend == AssemblyBackend) {
                    if (use_default) return compiler.assembleWithKinds(self.allocator, code, options, &self.default_kinds);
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
            return self.count;
        }

        /// True when the index and the recency list describe exactly the live
        /// compiled entries. For tests.
        pub fn isConsistent(self: *const Self) bool {
            var occupied: usize = 0;
            for (self.slots) |slot| occupied += @intFromBool(slot != 0);
            if (occupied != self.count or self.count != self.compiled_count) return false;
            for (self.recent) |rec| {
                if (rec.idx != none and rec.idx >= self.count) return false;
            }
            for (self.entries[0..self.count], 0..) |*entry, number| {
                const tag = makeTag(&entry.hash, entry.options_bits);
                const slot = self.findSlot(tag, &entry.hash, entry.options_bits) orelse return false;
                if (self.slots[slot] - 1 != number or self.links[number].slot != slot) return false;
            }
            var listed: usize = 0;
            var newer: u32 = none;
            var number = self.newest;
            while (number != none) : (number = self.links[number].older) {
                if (listed == self.count or self.links[number].newer != newer) return false;
                newer = number;
                listed += 1;
            }
            return listed == self.count and newer == self.oldest;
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
