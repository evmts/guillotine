//! Core Guillotine EVM execution engine, state orchestration, and call-tree management.
//!
//! `Evm(config)` is parameterized at comptime by `EvmConfig` and coordinates transaction
//! initialization, frame execution, gas accounting, precompiles, journaled state, and tracing.
//!
//! File layout:
//! - Types, caches, and `Evm(config)` state fields
//! - Lifecycle & pooling (`init`, `initInPlace`, `beginBlock`, `deinit`)
//! - Simulation & state dumps (`simulate`, `StateDump`)
//! - Top-level transaction execution (`call`, preflight, fee settlement)
//! - Nested calls & contract creation (`inner_call`, `plainTransfer`, `CALL*`, `CREATE*`)
//! - Bytecode analysis & dispatch cache (`Analysis`, `DispatchCache`)
//! - Frame execution engine (`execute_frame`, Tier 0 / Tier 1 / JIT dispatch)
//! - Host interface & state accessors (`get_balance`, `get_storage`, `set_storage`, refunds)
//! - Inline unit tests
const std = @import("std");
const builtin = @import("builtin");
const log = @import("log.zig");
const primitives = @import("voltaire");
const eips = @import("eips_and_hardforks/eips.zig");
const block_info_mod = @import("block/block_info.zig");
const BlockInfo = block_info_mod.BlockInfo(.{});
const Database = @import("storage/database.zig").Database;
const Account = @import("storage/database_interface_account.zig").Account;
const SelfDestruct = @import("storage/self_destruct.zig").SelfDestruct;
const CreatedContracts = @import("storage/created_contracts.zig").CreatedContracts;
const access_list_mod = @import("storage/access_list.zig");
const slot_hash = @import("storage/slot_hash.zig");
const verified_ops = @import("core/verified_ops.zig");
const Hardfork = @import("eips_and_hardforks/eips.zig").Hardfork;
const precompiles = @import("precompiles");
const crypto = @import("crypto");
const kzg_setup = crypto.kzg_setup;
const evm_config_mod = @import("evm_config.zig");
const EvmConfig = evm_config_mod.EvmConfig;
const StatefulCallKind = evm_config_mod.StatefulCallKind;
const StatefulHost = evm_config_mod.StatefulHost;
const StatefulPrecompileCall = evm_config_mod.StatefulPrecompileCall;
const StatefulPrecompileDispatcher = evm_config_mod.StatefulPrecompileDispatcher;
const StatefulSlotRead = evm_config_mod.StatefulSlotRead;
const StatefulAccountRead = evm_config_mod.StatefulAccountRead;
const StatefulSnapshot = evm_config_mod.StatefulSnapshot;
const TransactionContext = @import("block/transaction_context.zig").TransactionContext;
const AuthorizationProcessorFor = @import("eips_and_hardforks/authorization_processor.zig").AuthorizationProcessorFor;
const GrowingArenaAllocator = @import("evm_arena_allocator.zig").GrowingArenaAllocator;
const SlabPool = @import("internal/slab_pool.zig").SlabPool;
const native_stack = @import("native_stack.zig");
const call_result_module = @import("frame/call_result.zig");
const call_params_module = @import("frame/call_params.zig");
const handler_abi = @import("preprocessor/handler_abi.zig");
const invariant = @import("internal/invariant.zig");
const memory_mod = @import("memory/memory.zig");

/// Number of slots in the direct-mapped warm storage slot cache (must be a power of two).
const evm_warm_slots_bits: u6 = 8;
const evm_warm_slots_len: usize = 1 << evm_warm_slots_bits;

/// Entry in the per-EVM direct-mapped cache of warm storage slots (used by `SLOAD`/`SSTORE`).
///
/// Packed to exactly 128 bytes (2 cache lines, power-of-2 indexing stride) with database
/// pointer identity tracked once on `Evm.warm_slots_db_ptr`. Entries are validated in O(1)
/// against live `journal.version`, `access_list.version`, and non-zero `database.storage_epoch`
/// so rollbacks or map rehashes never require clearing the cache table.
pub const EvmWarmSlotEntry = extern struct {
    /// 256-bit storage slot key as 4 little-endian u64 limbs.
    slot_limbs: [4]u64 = @splat(0),
    /// Transaction-start value of the slot (valid when `has_original` is true).
    original_limbs: [4]u64 = @splat(0),
    /// Journal version when this entry was populated (invalidated on revert/new tx).
    journal_ver: u64 = 0,
    /// Access-list version when this entry was populated (invalidated on frame revert).
    access_ver: u64 = 0,
    /// Database `storage_epoch` when `slot_ptr` was captured (`0` = invalid sentinel).
    db_epoch: u64 = 0,
    /// Database undo-snapshot version when this slot was last logged for rollback dedup.
    undo_snapshot_ver: u64 = 0,
    /// Direct pointer into `Database` storage cell (`*u256`), or `null` for an unallocated zero slot.
    slot_ptr: ?*anyopaque = null,
    /// Contract address owning this storage slot.
    address: [20]u8 = @splat(0),
    /// True if `original_limbs` holds the transaction-start value for EIP-2200/3529 gas rules.
    has_original: bool = false,
    /// True if this slot's original value has already been recorded in the journal.
    original_recorded: bool = false,
    /// True when `slot_ptr` lives in the active write layer and may be overwritten in place.
    /// False for read-only base-layer pointers shadowed by an active ephemeral overlay.
    writable: bool = false,
    _pad: u8 = 0,

    pub inline fn slotU256(self: *const EvmWarmSlotEntry) u256 {
        return @bitCast(self.slot_limbs);
    }

    pub inline fn originalU256(self: *const EvmWarmSlotEntry) u256 {
        return @bitCast(self.original_limbs);
    }

    pub inline fn slotPtr(self: *const EvmWarmSlotEntry) ?*u256 {
        const raw = self.slot_ptr orelse return null;
        return @ptrCast(@alignCast(raw));
    }

    pub inline fn setSlotPtr(self: *EvmWarmSlotEntry, ptr: ?*u256) void {
        self.slot_ptr = if (ptr) |p| @ptrCast(p) else null;
    }

    pub inline fn make(
        slot: u256,
        original_value: u256,
        journal_ver: u64,
        access_ver: u64,
        db_epoch: u64,
        undo_snapshot_ver: u64,
        slot_ptr: ?*u256,
        address: [20]u8,
        has_original: bool,
        original_recorded: bool,
        writable: bool,
    ) EvmWarmSlotEntry {
        return .{
            .slot_limbs = @bitCast(slot),
            .original_limbs = @bitCast(original_value),
            .journal_ver = journal_ver,
            .access_ver = access_ver,
            .db_epoch = db_epoch,
            .undo_snapshot_ver = undo_snapshot_ver,
            .slot_ptr = if (slot_ptr) |p| @ptrCast(p) else null,
            .address = address,
            .has_original = has_original,
            .original_recorded = original_recorded,
            .writable = writable,
        };
    }

    comptime {
        if (@sizeOf(@This()) != 128) @compileError("WarmSlotEntry must stay 128 bytes (2 cache lines)");
    }
};

/// Per-thread free list of page-aligned EVM frame stack chunks (`8 × [1025]u256`) and a
/// single reusable 256-entry `EvmWarmSlotEntry` table (`32 KiB`). Reusing mapped buffers
/// across short-lived `Evm` instances eliminates repeated `mmap`/`munmap` syscalls, minor
/// page faults, and 256-line scrub loops on cold calls while freeing every cached buffer
/// automatically on thread exit via `pthread_key_create`.
const TlsStackCache = struct {
    const is_wasm = builtin.target.cpu.arch.isWasm();
    const supported = !is_wasm and builtin.target.os.tag != .freestanding;
    const use_pthread_cleanup = supported and builtin.link_libc and
        (builtin.target.os.tag.isDarwin() or
            builtin.target.os.tag == .linux or
            builtin.target.os.tag == .freebsd or
            builtin.target.os.tag == .netbsd or
            builtin.target.os.tag == .openbsd);
    const PthreadKey = if (builtin.target.os.tag.isDarwin()) c_ulong else c_uint;

    extern "c" fn pthread_key_create(
        key: *PthreadKey,
        destructor: ?*const fn (?*anyopaque) callconv(.c) void,
    ) c_int;
    extern "c" fn pthread_setspecific(key: PthreadKey, value: ?*const anyopaque) c_int;

    pub const chunk_len = 8;
    pub const max_chunks = 8; // 64 stacks (~2 MiB virtual max per thread)
    pub const Entry = struct {
        words: [1025]u256 align(64),
    };
    pub const Chunk = *align(64) [chunk_len]Entry;

    pub const WarmSlotsTable = *[evm_warm_slots_len]EvmWarmSlotEntry;

    pub const PoppedWarmSlots = struct {
        table: WarmSlotsTable,
        min_journal_ver: u64,
    };

    const Bucket = struct {
        chunks: [max_chunks]Chunk = undefined,
        count: usize = 0,
        warm_slots: ?WarmSlotsTable = null,
        warm_slots_min_journal_ver: u64 = 1,
    };

    var cleanup_key_state: std.atomic.Value(u8) = .init(0);
    var cleanup_key: PthreadKey = 0;
    threadlocal var thread_bucket: ?*Bucket = null;

    fn destroyBucket(raw: ?*anyopaque) callconv(.c) void {
        const ptr = raw orelse return;
        const bucket: *Bucket = @ptrCast(@alignCast(ptr));
        if (thread_bucket == bucket) thread_bucket = null;
        if (bucket.warm_slots) |ws| {
            std.heap.page_allocator.destroy(ws);
            bucket.warm_slots = null;
        }
        for (bucket.chunks[0..bucket.count]) |chunk| {
            std.heap.page_allocator.free(chunk);
        }
        std.heap.page_allocator.destroy(bucket);
    }

    fn ensureCleanupKey() ?PthreadKey {
        if (comptime !use_pthread_cleanup) return null;
        const state = cleanup_key_state.load(.acquire);
        if (state == 2) return cleanup_key;
        if (state == 3) return null;
        if (cleanup_key_state.cmpxchgStrong(0, 1, .acq_rel, .acquire) == null) {
            var key: PthreadKey = 0;
            if (pthread_key_create(&key, destroyBucket) == 0) {
                cleanup_key = key;
                cleanup_key_state.store(2, .release);
                return key;
            }
            cleanup_key_state.store(3, .release);
            return null;
        }
        while (cleanup_key_state.load(.acquire) == 1) std.atomic.spinLoopHint();
        return if (cleanup_key_state.load(.acquire) == 2) cleanup_key else null;
    }

    fn getOrCreateBucket() ?*Bucket {
        if (thread_bucket) |b| return b;
        const bucket = std.heap.page_allocator.create(Bucket) catch return null;
        bucket.* = .{};
        if (comptime use_pthread_cleanup) {
            if (ensureCleanupKey()) |key| {
                _ = pthread_setspecific(key, bucket);
            }
        }
        thread_bucket = bucket;
        return bucket;
    }

    pub fn acquireChunk() error{OutOfMemory}!Chunk {
        if (thread_bucket) |bucket| {
            if (bucket.count > 0) {
                bucket.count -= 1;
                return bucket.chunks[bucket.count];
            }
        }
        const slice = try std.heap.page_allocator.alignedAlloc(Entry, .@"64", chunk_len);
        return slice[0..chunk_len];
    }

    pub fn releaseChunk(chunk: Chunk) void {
        if (getOrCreateBucket()) |bucket| {
            if (bucket.count < max_chunks) {
                bucket.chunks[bucket.count] = chunk;
                bucket.count += 1;
                return;
            }
        }
        std.heap.page_allocator.free(chunk);
    }

    pub fn acquireWarmSlots() error{OutOfMemory}!PoppedWarmSlots {
        if (thread_bucket) |bucket| {
            if (bucket.warm_slots) |ws| {
                bucket.warm_slots = null;
                return .{ .table = ws, .min_journal_ver = bucket.warm_slots_min_journal_ver };
            }
        }
        const ws = try std.heap.page_allocator.create([evm_warm_slots_len]EvmWarmSlotEntry);
        for (ws) |*entry| entry.db_epoch = 0;
        return .{ .table = ws, .min_journal_ver = 1 };
    }

    /// Return a TLS-owned warm-slot table for O(1) reuse by the next `Evm` on this thread.
    /// Every entry written during the finished `Evm`'s lifetime had `journal_ver <= end_journal_ver`
    /// unless `journal.version` wrapped `u64`, in which case we scrub `db_epoch = 0` once.
    pub fn releaseWarmSlots(ws: WarmSlotsTable, start_journal_ver: u64, end_journal_ver: u64) void {
        if (getOrCreateBucket()) |bucket| {
            if (bucket.warm_slots == null) {
                if (end_journal_ver >= start_journal_ver and end_journal_ver < std.math.maxInt(u64)) {
                    bucket.warm_slots_min_journal_ver = end_journal_ver + 1;
                } else {
                    for (ws) |*entry| entry.db_epoch = 0;
                    bucket.warm_slots_min_journal_ver = 1;
                }
                bucket.warm_slots = ws;
                return;
            }
        }
        std.heap.page_allocator.destroy(ws);
    }

    pub fn deinitThread() void {
        const bucket = thread_bucket orelse return;
        thread_bucket = null;
        if (comptime use_pthread_cleanup) {
            if (cleanup_key_state.load(.acquire) == 2) {
                _ = pthread_setspecific(cleanup_key, null);
            }
        }
        if (bucket.warm_slots) |ws| {
            std.heap.page_allocator.destroy(ws);
            bucket.warm_slots = null;
        }
        for (bucket.chunks[0..bucket.count]) |chunk| {
            std.heap.page_allocator.free(chunk);
        }
        std.heap.page_allocator.destroy(bucket);
    }
};

/// Release any EVM frame stack chunks cached for the calling thread.
pub fn deinitThreadStackCache() void {
    TlsStackCache.deinitThread();
}

/// Creates a configured EVM instance type.
pub fn Evm(config: EvmConfig) type {
    return struct {
        const Self = @This();
        /// Number of slots in the direct-mapped warm storage slot cache (must be a power of two).
        pub const warm_slots_bits: u6 = evm_warm_slots_bits;
        pub const warm_slots_len: usize = evm_warm_slots_len;
        pub const WarmSlotEntry = EvmWarmSlotEntry;

        /// Fast 1-multiply Fibonacci bucket index for the per-EVM direct-mapped `warm_slots` cache.
        /// Full `(address, slot)` equality is verified on every hit; `slot_hash.hash` is only needed on misses.
        pub inline fn warmSlotIndex(address: [20]u8, slot: u256) usize {
            const a0 = std.mem.readInt(u64, address[0..8], .little);
            const a1 = std.mem.readInt(u64, address[8..16], .little);
            const a2: u64 = std.mem.readInt(u32, address[16..20], .little);
            const k0: u64 = @truncate(slot);
            const k1: u64 = @truncate(slot >> 64);
            const k2: u64 = @truncate(slot >> 128);
            const k3: u64 = @truncate(slot >> 192);
            const mix = ((k0 +% (k1 << 1) +% (k2 << 2) +% (k3 << 3)) ^ a0 ^ a1 ^ a2) *% 0x9e3779b97f4a7c15;
            const shift: u6 = @intCast(64 - @as(u7, warm_slots_bits));
            return @as(usize, @intCast(mix >> shift));
        }
        pub const Db = config.DatabaseType;
        pub const Inspector = config.InspectorType;
        pub const RuntimePrecompileOverride = @import("evm_config.zig").RuntimePrecompileOverride;

        comptime {
            if (config.max_call_depth >= std.math.maxInt(u11)) {
                @compileError(
                    "max_call_depth must be below 2047 so that depth (max_call_depth + 1 active frames) fits u11",
                );
            }
        }

        pub const tracing_enabled = config.tracer_config.enabled;
        pub const eips_config = config.eips;

        /// Pool of frame memory buffers. See `memory/frame_memory_pool.zig`.
        pub const FrameMemory = @import("memory/frame_memory_pool.zig").FrameMemoryPool(config.memory_limit);

        pub const Frame = @import("frame/frame.zig").Frame(config.frame_config(), Self);
        /// Tier 0, and the driver of Tier 1 by basic block: interprets a block on
        /// its first two visits and runs its published Tier 1 items afterwards.
        pub const Baseline = @import("frame/baseline_interpreter.zig").BaselineInterpreter(Frame, Bytecode);
        /// True when code starts in Tier 0 and reaches Tier 1 one basic block at a
        /// time (`Baseline.Blocks`). The tracer and inspectors follow whole Tier 1
        /// schedules, so builds with either build the whole schedule up front.
        pub const cold_tier0_enabled = config.enable_cold_tier0 and !tracing_enabled and
            config.InspectorType == void and Baseline.supported;
        /// Buffers a block emission uses, lent to every block schedule of this EVM.
        const BlockScratch = if (cold_tier0_enabled) Baseline.Blocks.Scratch else void;
        pub const Bytecode = @import("bytecode/bytecode.zig").Bytecode(.{
            .max_bytecode_size = config.max_bytecode_size,
            .max_initcode_size = config.max_initcode_size,
            .fusions_enabled = config.enable_fusion,
            .fusion_profile = config.fusion_profile,
            .hardfork = config.eips.hardfork,
        });

        /// Tier 2 native execution (`src/jit`); `void` unless `config.enable_jit`.
        pub const JitBridge = if (config.enable_jit)
            @import("jit/evm_bridge.zig").JitBridge(Self, config.tier_policy)
        else
            void;
        pub const PreloadedJitProgram = if (config.enable_jit)
            ?*const @import("jit/root.zig").Program
        else
            ?*const anyopaque;
        pub const jit_audit_enabled = config.enable_jit_audit;
        const jit_audit_mod = @import("jit/audit.zig");
        const jit_cache_mod = @import("jit/jit_cache.zig");

        pub const CallResult = call_result_module.CallResult(config);
        pub const CallParams = call_params_module.CallParams(config);

        pub const Journal: type = @import("storage/journal.zig").Journal(.{
            // One ID per call frame, never reused within a transaction. A 64-bit ID
            // cannot be exhausted: at one frame per nanosecond it lasts centuries.
            .SnapshotIdType = u64,
            .WordType = config.WordType,
            .NonceType = u64,
            .initial_capacity = 128,
        });
        /// Set of storage slots, in first-touch order.
        const TouchedSlots = std.array_hash_map.Auto(u256, void);
        const TouchedStorageRecord = struct {
            address: primitives.Address,
            slots: *TouchedSlots,
            slot: u256,
        };
        /// True when calls record what they touch for `dumpState`.
        pub const state_dump_enabled = config.track_state_dump;
        /// True when EIP-2929 warm/cold access lists are active for this hardfork.
        const eip2929_active = config.eips.is_eip_active(2929);
        /// True when `Db` exposes lazy EVMC transaction/block context loading.
        const has_lazy_evmc_tx_context = @hasDecl(Db, "evmc_get_tx_context");
        /// True when `access_list` can use its zero-allocation inline address fast path
        /// and static precompile warmth (nothing inspects `access_list.addresses` directly).
        pub const fast_access_list = !state_dump_enabled and !tracing_enabled;
        pub const AccessList = access_list_mod.createAccessList(.{
            .cold_account_access_cost = config.cold_account_access_cost,
            .cold_sload_cost = config.cold_sload_cost,
            .inline_fast_addresses = fast_access_list,
        });
        pub const max_call_depth_const = config.max_call_depth;
        /// True when CREATE and CREATE2 halt inside an EIP-7702 delegated account.
        pub const forbid_create_in_delegated = config.forbid_create_in_delegated;
        /// Largest `return_buffer` kept after the data it held is cleared.
        pub const max_retained_return_data: usize = 64 * 1024;
        /// Compact register-returned outcome of a nested readonly call.
        pub const NestedCallOutcome = struct {
            gas_left: u64,
            success: bool,
        };
        const CallStackEntry = struct {
            caller: primitives.Address,
            value: config.WordType,
            is_static: bool, // EIP-214: Track static context per call level
        };
        const inline_call_stack_len: usize = @min(config.max_call_depth + 1, 16);

        pub const Success = enum {
            Stop,
            Return,
            SelfDestruct,
        };

        pub const Error = error{
            InvalidJump,
            OutOfGas,
            StackUnderflow,
            StackOverflow,
            ContractNotFound,
            PrecompileError,
            MemoryError,
            StorageError,
            CallDepthExceeded,
            InsufficientBalance,
            ContractCollision,
            InvalidBytecode,
            StaticCallViolation,
            InvalidOpcode,
            UndefinedOpcode,
            RevertExecution,
            OutOfMemory,
            AllocationError,
            /// The bytecode analysis broke one of its own invariants (not memory pressure).
            AnalysisInvariant,
            AccountNotFound,
            InvalidJumpDestination,
            MissingJumpDestMetadata,
            InitcodeTooLarge,
            TruncatedPush,
            OutOfBounds,
            WriteProtection,
            BytecodeTooLarge,
            DatabaseRequired,
            ReturnDataNotAvailable,
        };

        // Cache line 1 - EXECUTION CONTROL: Accessed frequently during execution
        /// Current call depth (0 = root call) - tracks active stack depth
        /// Number of active frames, 0..max_call_depth + 1.
        depth: u11, // Supports up to 2047 active frames, more than the EVM's 1025

        /// Call stack - tracks caller and value for each call depth.
        /// First `inline_call_stack_len` frames live inline; deeper chains lazily
        /// allocate `call_stack_overflow`, keeping `Evm` compact (~3 KiB).
        call_stack: [inline_call_stack_len]CallStackEntry,
        call_stack_overflow: ?[]CallStackEntry = null,
        /// Current return data from last call (null if no return data available).
        /// A view of the inline storage or the retained heap buffer.
        return_data: ?[]const u8, // 24 bytes (optional adds 8 bytes for tag)
        /// Storage behind `return_data`, owned by `allocator`. Its capacity is kept
        /// across calls and transactions (up to `max_retained_return_data`), so a
        /// call that returns data does not allocate once the buffer is large enough.
        return_buffer: []u8 = &.{},
        suppress_dump: bool = false,
        inline_return: [64]u8 = undefined,
        simulation_return: ?*[64]u8 = null,
        /// Allocator for dynamic memory
        allocator: std.mem.Allocator, // 16 bytes (vtable ptr + context ptr)

        // Cache line 2 - STORAGE OPERATIONS: All accessed together for SLOAD/SSTORE
        /// Database interface for state storage
        database: *Db, // 8 bytes
        /// Access list for tracking warm/cold access (EIP-2929)
        access_list: AccessList, // ~40 bytes (2 hashmaps)
        /// Current snapshot ID for the active call frame
        current_snapshot_id: Journal.SnapshotIdType, // 8 bytes
        /// Set by `call()` after it increments the transaction sender's nonce. A top-level
        /// CREATE transaction must derive its address from the nonce before that increment
        /// and must not increment it again; `beginCreate` consumes the flag.
        tx_sender_nonce_incremented: bool,
        /// Gas refund counter for SSTORE operations
        gas_refund_counter: u64,
        warm_slots: ?*[warm_slots_len]WarmSlotEntry = null,
        /// Pointer identity of the database that owns live pointers in `warm_slots`.
        warm_slots_db_ptr: usize = 0,
        /// `journal.version` when `warm_slots` was acquired (detects u64 wrap before TLS reuse).
        warm_slots_start_journal_ver: u64 = 0,
        /// True when `warm_slots` is borrowed from `TlsStackCache` (page_allocator-owned).
        warm_slots_from_tls: bool = false,

        // Cache line 3+ - STATE TRACKING: Transaction-level state changes
        /// Journal for tracking state changes and snapshots
        journal: Journal, // Variable size
        /// Logs emitted during the current call (compact headers referencing `log_topics`/`log_data`).
        logs: std.ArrayList(call_result_module.StoredLog),
        /// Flat reusable topic buffer backing `logs` (zero per-log allocations).
        log_topics: std.ArrayList(u256),
        /// Flat reusable data buffer backing `logs` (zero per-log allocations).
        log_data: std.ArrayList(u8),
        /// Tracks contracts created in current transaction (EIP-6780)
        created_contracts: CreatedContracts,

        // Cache line 4+ - TRANSACTION CONTEXT: Set once per transaction, rarely accessed
        /// Block information
        block_info: BlockInfo,
        /// Transaction context
        context: TransactionContext,
        /// Gas price for the transaction
        gas_price: u256,
        /// Origin address (sender of the transaction)
        origin: primitives.Address,

        // Cache line 5+ - COLD PATH: Large data structures accessed infrequently
        /// Growing arena allocator for per-call temporary allocations with 50% growth strategy
        call_arena: GrowingArenaAllocator,
        /// Reusable backing buffers for frame memory, one per active call depth.
        frame_memory: FrameMemory,
        /// Reusable frame stacks, one per active call depth. See `FrameStackPool`.
        frame_stacks: FrameStackPool,
        /// Set when the host, not the transaction, failed during the current call:
        /// an allocation, the database, a thread or a missing KZG trusted setup. The
        /// first failure is kept. Every call still running then fails, and `call`
        /// undoes the whole transaction and returns a failed result whose
        /// `error_info` starts with "host failure". The result is not a transaction
        /// outcome: the host must not include the transaction on the strength of it.
        /// The field keeps its value until the next `call` starts.
        host_failure: ?anyerror = null,
        /// While a call runs on the caller's stack: the address below which a nested
        /// call must move to a large stack. Zero when no check applies.
        native_stack_limit: usize = 0,
        /// Thread with a large native stack for call chains too deep for the caller's
        /// stack. Created on first use and kept until `deinit`, so a deep call does not
        /// pay for a thread spawn every time.
        large_stack_worker: ?*native_stack.Worker = null,
        /// Analyzed deployed code by code hash. See `DispatchCache`.
        dispatch_cache: DispatchCache,
        borrowed_dispatch: if (config.borrow_dispatch_cache) ?*DispatchCache else void,
        /// Buffers for publishing one block of a block schedule; see `BlockScratch`.
        block_scratch: BlockScratch,
        /// Contracts marked for self-destruction (cold - only used in old hardforks)
        self_destruct: SelfDestruct,

        // State dump tracking. The sets accumulate over every call made on this
        // EVM, so `dumpState` reports all the state the instance has touched. They
        // grow until the host calls `resetTouched`.
        /// Tracks all addresses that have been touched (for state dump)
        touched_addresses: std.AutoHashMap(primitives.Address, void),
        /// Tracks storage slots that have been modified (address -> list of storage keys)
        touched_storage: std.AutoHashMap(primitives.Address, TouchedSlots),
        /// Addresses that calls, not the host, added to `touched_addresses`.
        /// `resetTouched` removes exactly these.
        transaction_touched: std.ArrayList(primitives.Address) = .empty,
        /// The address `touchAddress` recorded last. Recording it again needs no
        /// lookup. Cleared whenever an address can leave `touched_addresses`.
        last_touched_address: ?primitives.Address = null,
        /// The slot `touchStorageSlot` recorded last, with its address's slot set.
        /// `slots` points into `touched_storage` and stays valid because every
        /// insertion into that map goes through `touchStorageSlot`, which replaces
        /// this record. Cleared with the map.
        last_touched_storage: ?TouchedStorageRecord = null,
        /// EIP-161 (Spurious Dragon+): the accounts the current transaction touched
        /// in the consensus sense: targets of CALL and STATICCALL (zero-value calls
        /// included), SELFDESTRUCT beneficiaries and the block's coinbase. Every one
        /// of them that is empty when the transaction ends is deleted from state.
        ///
        /// The list is an append-only log with one checkpoint per call: a call that
        /// fails truncates it back, so a reverted touch deletes nothing. It is kept
        /// apart from `touched_addresses`, which is diagnostic, never rolls back and
        /// spans transactions. Empty before Spurious Dragon.
        consensus_touched: std.ArrayList(primitives.Address) = .empty,

        // Tracer - at the very bottom of memory layout for minimal impact on cache performance
        /// Tracer for debugging and logging - can be accessed via evm.tracer or frame.evm_ptr.tracer
        tracer: @import("tracer/tracer.zig").Tracer,
        /// Optional per-instance runtime precompile overrides (zero overhead when empty).
        runtime_precompile_overrides: []const RuntimePrecompileOverride = &.{},
        /// Optional per-instance stateful native precompile dispatcher (zero overhead when null).
        stateful_precompile_dispatcher: ?StatefulPrecompileDispatcher = null,
        /// Optional zero-cost comptime execution inspector (0 bytes when `InspectorType == void`).
        inspector: if (config.InspectorType == void) void else ?*config.InspectorType =
            if (config.InspectorType == void) {} else null,
        /// Compiled programs and counters of the native JIT (0 bytes unless owned by this EVM).
        jit_bridge: if (config.enable_jit and !config.borrow_jit_bridge) JitBridge else void =
            if (config.enable_jit and !config.borrow_jit_bridge) .{} else {},
        /// Borrowed native JIT bridge when `config.borrow_jit_bridge` is enabled (null skips JIT).
        borrowed_jit: if (config.enable_jit and config.borrow_jit_bridge) ?*JitBridge else void =
            if (config.enable_jit and config.borrow_jit_bridge) null else {},
        /// Lazy EVMC tx/block context hydration state (0 bytes for non-EVMC databases).
        evmc_tx_context_loaded: if (has_lazy_evmc_tx_context) bool else void =
            if (has_lazy_evmc_tx_context) true else {},
        evmc_tx_context_dirty: if (has_lazy_evmc_tx_context) bool else void =
            if (has_lazy_evmc_tx_context) false else {},
        /// Suppresses a duplicate JIT admission lookup when a nested fast path
        /// already evaluated JIT admission and fell back to `inner_call`.
        skip_next_jit_lookup: if (config.enable_jit) bool else void = if (config.enable_jit) false else {},
        /// Exclusive child gas/tick accumulators for work-budget Ski-Rental JIT admission.
        /// Zero overhead when `jit_uncompiled_ancestors == 0` (compiled steady-state call trees).
        jit_child_gas: if (config.enable_jit) u64 else void = if (config.enable_jit) 0 else {},
        jit_child_ticks: if (config.enable_jit) u64 else void = if (config.enable_jit) 0 else {},
        jit_uncompiled_ancestors: if (config.enable_jit) u16 else void = if (config.enable_jit) 0 else {},
        /// Optional JIT heuristic audit recorder (0 bytes unless `config.enable_jit_audit`).
        jit_audit: if (config.enable_jit_audit) ?*jit_audit_mod.AuditRecorder else void =
            if (config.enable_jit_audit) null else {},
        /// Scoped runtime balance-check bypass (used by `tx_runner` when
        /// `Transaction.disable_balance_check == true` on a normal `Evm`).
        skip_balance_checks: bool = false,
        /// Optional transaction-scoped EIP-8141 Frame Transaction runtime state (null for non-frame txs).
        frame_tx: ?*@import("frame/frame_tx_state.zig").FrameTxState = null,
        /// `kzg_setup.deinitGeneration()` observed when this EVM was initialized.
        /// If the host calls `kzg_setup.deinit()` afterwards, `0x0A` reports
        /// `error.TrustedSetupNotLoaded` instead of silently reloading it.
        kzg_deinit_gen: u64 = 0,
        /// EIP-8037 (Amsterdam+): dedicated state-creation gas reservoir funded when
        /// `tx.gas_limit > EIP8037_RESERVOIR_THRESHOLD`. Drawn before spilling into `gas_left`.
        state_gas_reservoir: u64 = 0,
        /// EIP-8037 (Amsterdam+): state-creation gas spilled from regular `gas_left` after
        /// `state_gas_reservoir` was exhausted (for LIFO refill on slot clears / sub-call reverts).
        state_gas_from_gas_left: u64 = 0,

        pub const eip8037_active = config.eips.is_eip_active(8037);

        pub const StateGasCheckpoint = struct {
            reservoir: u64,
            from_gas_left: u64,
        };

        pub inline fn checkpointStateGas(self: *const Self) StateGasCheckpoint {
            return .{
                .reservoir = self.state_gas_reservoir,
                .from_gas_left = self.state_gas_from_gas_left,
            };
        }

        /// EIP-8037: deduct `amount` state-creation gas from `state_gas_reservoir` first,
        /// spilling any deficit into `gas_left`. Returns false (OOG) without mutating
        /// either counter when `reservoir + gas_left < amount`.
        pub inline fn chargeStateGasSigned(self: *Self, comptime GasT: type, amount: u64, gas_left: *GasT) bool {
            if (comptime !eip8037_active or config.disable_gas_checks) return true;
            if (amount == 0) return true;
            if (self.state_gas_reservoir >= amount) {
                self.state_gas_reservoir -= amount;
                return true;
            }
            const spill = amount - self.state_gas_reservoir;
            const avail: u64 = if (gas_left.* < 0) 0 else @intCast(gas_left.*);
            if (avail < spill) return false;
            self.state_gas_reservoir = 0;
            gas_left.* -= @intCast(spill);
            self.state_gas_from_gas_left +|= spill;
            return true;
        }

        /// EIP-8037: unsigned `u64` state-creation gas deduction for CREATE / code deposit.
        pub inline fn chargeStateGasU64(self: *Self, amount: u64, gas_left: *u64) bool {
            if (comptime !eip8037_active or config.disable_gas_checks) return true;
            if (amount == 0) return true;
            if (self.state_gas_reservoir >= amount) {
                self.state_gas_reservoir -= amount;
                return true;
            }
            const spill = amount - self.state_gas_reservoir;
            if (gas_left.* < spill) return false;
            self.state_gas_reservoir = 0;
            gas_left.* -= spill;
            self.state_gas_from_gas_left +|= spill;
            return true;
        }

        /// EIP-8037: LIFO state-gas refill (`gas_left` spillover first, then `state_gas_reservoir`).
        pub inline fn refundStateGasSigned(self: *Self, comptime GasT: type, amount: u64, gas_left: *GasT) void {
            if (comptime !eip8037_active or config.disable_gas_checks) return;
            if (amount == 0) return;
            const to_gas_left = @min(amount, self.state_gas_from_gas_left);
            self.state_gas_from_gas_left -= to_gas_left;
            gas_left.* += @intCast(to_gas_left);
            self.state_gas_reservoir +|= amount - to_gas_left;
        }

        /// EIP-8037: restore state-gas consumption when a child frame reverts or halts.
        /// REVERT undoes both charges and provisional refunds against execution gas.
        /// Exceptional halts burn execution gas. Both restore the exact state counters.
        pub inline fn restoreStateGasOnRevert(
            self: *Self,
            ckpt: StateGasCheckpoint,
            child_gas_left: *u64,
            is_explicit_revert: bool,
        ) void {
            if (comptime !eip8037_active) return;
            const spill = self.state_gas_from_gas_left;
            self.state_gas_reservoir = ckpt.reservoir;
            self.state_gas_from_gas_left = ckpt.from_gas_left;
            if (is_explicit_revert) {
                if (spill >= ckpt.from_gas_left) {
                    child_gas_left.* +|= spill - ckpt.from_gas_left;
                } else {
                    child_gas_left.* -|= ckpt.from_gas_left - spill;
                }
            }
        }

        // ====================================================================
        // Lifecycle & Pooling
        // ====================================================================

        /// Initialize a new EVM instance.
        ///
        /// Sets up the execution environment with state storage, block context,
        /// and transaction parameters. The planner cache is initialized with
        /// a default size for bytecode optimization.
        /// If `gas_price` is null, the effective EIP-1559 gas price is derived
        /// from the block base fee and transaction fee caps. Returns
        /// error.GasPriceRequired when neither a gas price nor a fee cap exists.
        ///
        /// From Cancun on, with precompiles enabled, `init` loads the process-wide KZG
        /// trusted setup that the point evaluation precompile (0x0A) needs. The load
        /// runs once per process and is thread-safe; a failure is returned.
        pub fn init(
            allocator: std.mem.Allocator,
            database: ?*Db,
            block_info: BlockInfo,
            context: TransactionContext,
            gas_price: ?u256,
            origin: primitives.Address,
        ) !Self {
            var self: Self = undefined;
            try self.initInPlace(allocator, database, block_info, context, gas_price, origin);
            return self;
        }

        /// Initialize an EVM directly into caller-owned storage without copying
        /// the ~72 KiB struct (most of which is the uninitialized `call_stack`).
        pub fn initInPlace(
            self: *Self,
            allocator: std.mem.Allocator,
            database: ?*Db,
            block_info: BlockInfo,
            context: TransactionContext,
            gas_price: ?u256,
            origin: primitives.Address,
        ) !void {
            const db = database orelse return error.DatabaseRequired;
            const effective_gas_price = gas_price orelse config.eips.effective_gas_price(
                block_info.base_fee,
                context.max_fee_per_gas orelse return error.GasPriceRequired,
                context.max_priority_fee_per_gas,
            ).effective_gas_price;

            var access_list = AccessList.init(allocator);
            errdefer access_list.deinit();

            const initial_arena_capacity = @min(initial_call_arena_capacity, config.arena_capacity_limit);
            var arena = try GrowingArenaAllocator.initLazyWithMaxCapacity(
                allocator,
                initial_arena_capacity,
                config.arena_capacity_limit,
            );
            errdefer arena.deinit();

            var journal = Journal.initEmpty(allocator);
            errdefer journal.deinit();

            self.depth = 0;
            self.call_stack_overflow = null;
            self.return_data = null;
            self.return_buffer = &.{};
            self.suppress_dump = false;
            self.simulation_return = null;
            self.allocator = allocator;
            self.database = db;
            self.access_list = access_list;
            self.current_snapshot_id = 0;
            self.tx_sender_nonce_incremented = false;
            self.gas_refund_counter = 0;
            self.warm_slots = null;
            self.warm_slots_db_ptr = 0;
            self.warm_slots_start_journal_ver = 0;
            self.warm_slots_from_tls = false;
            self.journal = journal;
            self.logs = .empty;
            self.log_topics = .empty;
            self.log_data = .empty;
            self.created_contracts = CreatedContracts.init(allocator);
            self.block_info = block_info;
            self.context = context;
            self.gas_price = effective_gas_price;
            self.origin = origin;
            self.call_arena = arena;
            self.frame_memory = FrameMemory.init(allocator);
            self.frame_stacks.initInPlace(allocator);
            self.host_failure = null;
            self.native_stack_limit = 0;
            self.large_stack_worker = null;
            self.dispatch_cache.initInPlace(allocator);
            self.borrowed_dispatch = if (config.borrow_dispatch_cache) null else {};
            self.block_scratch = if (comptime cold_tier0_enabled) BlockScratch.init(allocator) else {};
            self.self_destruct = SelfDestruct.init(allocator);
            self.touched_addresses = std.AutoHashMap(primitives.Address, void).init(allocator);
            self.touched_storage = std.AutoHashMap(primitives.Address, TouchedSlots).init(allocator);
            self.transaction_touched = .empty;
            self.last_touched_address = null;
            self.last_touched_storage = null;
            self.consensus_touched = .empty;
            self.tracer = @import("tracer/tracer.zig").Tracer.init(allocator, config.tracer_config);
            self.runtime_precompile_overrides = &.{};
            self.stateful_precompile_dispatcher = null;
            self.inspector = if (config.InspectorType == void) {} else null;
            self.jit_bridge = if (config.enable_jit and !config.borrow_jit_bridge) .{} else {};
            self.borrowed_jit = if (config.enable_jit and config.borrow_jit_bridge) null else {};
            self.evmc_tx_context_loaded = if (has_lazy_evmc_tx_context) true else {};
            self.evmc_tx_context_dirty = if (has_lazy_evmc_tx_context) false else {};
            self.skip_next_jit_lookup = if (config.enable_jit) false else {};
            self.jit_child_gas = if (config.enable_jit) 0 else {};
            self.jit_child_ticks = if (config.enable_jit) 0 else {};
            self.jit_uncompiled_ancestors = if (config.enable_jit) 0 else {};
            self.jit_audit = if (config.enable_jit_audit) null else {};
            self.skip_balance_checks = false;
            self.frame_tx = null;
            self.kzg_deinit_gen = if (comptime kzg_required) kzg_setup.deinitGeneration() else 0;

            // `self` moves when returned by `init`, so the arena's tracer pointer is set at
            // the start of each call (`callImpl`), when the address is final.
            self.tracer.onArenaInit(initial_arena_capacity, config.arena_capacity_limit);
            self.tracer.onEvmInit(effective_gas_price, origin, @tagName(config.eips.hardfork));
        }

        /// Target retained capacity when an oversized call arena is trimmed back.
        /// Allocation itself is lazy (`initLazyWithMaxCapacity`), so a cold call that
        /// needs no arena memory performs zero heap allocations for the arena.
        const initial_call_arena_capacity = 4096;

        /// True when `address` is explicitly suppressed by `config.disabled_precompiles`.
        /// Compiles away completely when `disabled_precompiles` is empty.
        pub inline fn isDisabledPrecompile(address: primitives.Address) bool {
            if (comptime config.disabled_precompiles.len == 0) return false;
            inline for (config.disabled_precompiles) |disabled| {
                if (address.equals(disabled)) return true;
            }
            return false;
        }

        /// True when `address` is an active built-in precompile for this chain/fork.
        pub inline fn hasComptimePrecompileOverride(address: primitives.Address) bool {
            inline for (config.precompile_overrides) |override| {
                if (address.equals(override.address)) return true;
            }
            return false;
        }

        pub inline fn isBuiltinPrecompileActive(address: primitives.Address) bool {
            if (isDisabledPrecompile(address)) return false;
            const hi = std.mem.readInt(u128, address.bytes[0..16], .big) |
                @as(u128, std.mem.readInt(u16, address.bytes[16..18], .big));
            if (hi != 0) return false;
            const lo = std.mem.readInt(u16, address.bytes[18..20], .big);
            const last: u16 = comptime precompiles.lastContiguousPrecompile(config.eips.hardfork);
            if (lo >= 0x01 and lo <= last) return true;
            return (comptime config.eips.hardfork.isAtLeast(.OSAKA)) and lo == 0x0100;
        }

        /// True when this EVM has the point evaluation precompile (EIP-4844) and the
        /// target can load its trusted setup. The KZG library is not built for
        /// wasm32; there a call to 0x0A is reported as a host failure.
        const kzg_required = config.enable_precompiles and
            config.eips.hardfork.isAtLeast(.CANCUN) and
            config.eips.is_eip_active(4844) and
            !isDisabledPrecompile(precompiles.POINT_EVALUATION_ADDRESS) and
            builtin.target.cpu.arch != .wasm32;

        /// Frame stacks that outlive their frames.
        ///
        /// A frame's stack is 32 KiB. Allocated from the call arena it could not be
        /// freed when the frame ended, because the frame's result is allocated after
        /// it, so every returning call kept 32 KiB until the transaction ended:
        /// gigabytes for a transaction that makes a hundred thousand calls. The pool
        /// hands the same buffers to one frame after another instead. Frames end in
        /// the reverse order they start, so `stacks[0..in_use]` are the live ones.
        ///
        /// `execute_frame` takes a stack before it creates its frame and gives it back
        /// when the frame is gone, on every path out. A nested frame does the same
        /// inside that window, so the stack given back is always the one taken last:
        /// `acquire` and `release` move `in_use` and never search.
        const FrameStackPool = struct {
            /// The whole stack buffer, sentinel word included (`Stack.buffer_len`).
            const Buffer = Frame.StackBuffer;
            /// True when this EVM configuration matches `TlsStackCache`'s standard
            /// `u256`/`1025`-word layout and runs on an OS-backed target.
            const tls_layout_compatible = TlsStackCache.supported and
                Frame.WordType == u256 and Frame.Stack.buffer_len == 1025;
            /// Each chunk entry is 64-byte aligned so every slice in a chunk satisfies
            /// `Frame.StackBuffer` (`*align(64) [Stack.buffer_len]WordType`).
            const ChunkEntry = if (tls_layout_compatible) TlsStackCache.Entry else struct {
                words: [Frame.Stack.buffer_len]Frame.WordType align(64),
            };
            /// Number of stacks allocated per contiguous chunk (8 × 32.8 KiB = 262 KiB).
            const chunk_len = TlsStackCache.chunk_len;
            /// Number of outermost call depths served from caller-owned native-stack buffers.
            const inline_depths = 2;
            /// Free stacks kept after a transaction. Must be a multiple of `chunk_len`.
            pub const max_retained = 64;

            comptime {
                if (max_retained % chunk_len != 0) @compileError("max_retained must be a multiple of chunk_len");
                if (@alignOf(ChunkEntry) < 64) @compileError("ChunkEntry must stay 64-byte aligned");
            }

            allocator: std.mem.Allocator,
            /// Contiguous backing chunks owning the heap stack buffers.
            chunks: std.ArrayList(*align(64) [chunk_len]ChunkEntry) = .empty,
            /// Heap-allocated stacks for frames deeper than `inline_depths` (or depth 0
            /// when no native-stack root buffers are installed).
            stacks: std.ArrayList(Buffer) = .empty,
            in_use: usize = 0,
            /// Peak heap stack count reached during the current transaction.
            /// Mirrors `FrameMemoryPool`'s two-transaction hysteresis: a workload that
            /// repeatedly needs deep call chains reuses its pages without `mmap`/`munmap`
            /// and minor-fault churn, while a one-off spike is reclaimed on the next
            /// smaller transaction.
            recent_peak: usize = 0,
            /// Optional caller-owned stack buffers for depths `0..inline_depths`,
            /// installed on the native stack of `callImpl` / `runInnerWithRoots` so `Evm`
            /// stays compact and shallow calls perform zero heap allocations or `mmap`s.
            roots: ?[inline_depths]Buffer = null,

            inline fn useTlsChunks(self: *const FrameStackPool) bool {
                if (comptime !tls_layout_compatible) return false;
                return self.allocator.vtable == std.heap.smp_allocator.vtable or
                    self.allocator.vtable == std.heap.page_allocator.vtable;
            }

            fn initInPlace(self: *FrameStackPool, allocator: std.mem.Allocator) void {
                self.allocator = allocator;
                self.chunks = .empty;
                self.stacks = .empty;
                self.in_use = 0;
                self.recent_peak = 0;
                self.roots = null;
            }

            fn deinit(self: *FrameStackPool) void {
                if (self.useTlsChunks()) {
                    for (self.chunks.items) |chunk| TlsStackCache.releaseChunk(chunk);
                } else {
                    for (self.chunks.items) |chunk| self.allocator.free(chunk);
                }
                self.chunks.deinit(self.allocator);
                self.stacks.deinit(self.allocator);
                self.in_use = 0;
                self.recent_peak = 0;
                self.roots = null;
            }

            /// Take the next stack, using `roots` for shallow depths when available and
            /// acquiring a chunk (from the thread-local cache or allocator) only when
            /// every retained stack is in use.
            pub fn acquire(self: *FrameStackPool) error{OutOfMemory}!Buffer {
                const depth = self.in_use;
                if (self.roots) |roots| {
                    if (depth < inline_depths) {
                        self.in_use = depth + 1;
                        return roots[depth];
                    }
                }
                const heap_index = if (self.roots != null) depth - inline_depths else depth;
                if (heap_index == self.stacks.items.len) {
                    @branchHint(.unlikely);
                    const chunk_idx = heap_index / chunk_len;
                    const slot_in_chunk = heap_index % chunk_len;
                    try self.stacks.ensureUnusedCapacity(self.allocator, 1);
                    if (chunk_idx == self.chunks.items.len) {
                        try self.chunks.ensureUnusedCapacity(self.allocator, 1);
                        const chunk: *align(64) [chunk_len]ChunkEntry = if (self.useTlsChunks())
                            try TlsStackCache.acquireChunk()
                        else
                            (try self.allocator.alignedAlloc(ChunkEntry, .@"64", chunk_len))[0..chunk_len];
                        self.chunks.appendAssumeCapacity(chunk);
                    }
                    self.stacks.appendAssumeCapacity(&self.chunks.items[chunk_idx][slot_in_chunk].words);
                }
                invariant.assert(heap_index < self.stacks.items.len, "FrameStackPool: acquired index has no stack");
                if (heap_index + 1 > self.recent_peak) self.recent_peak = heap_index + 1;
                const buffer = self.stacks.items[heap_index];
                self.in_use = depth + 1;
                return buffer;
            }

            /// Give back the stack taken last. Every `acquire` is paired with one
            /// `release`; a `release` without one changes nothing.
            pub fn release(self: *FrameStackPool) void {
                invariant.assert(self.in_use > 0, "FrameStackPool: release without a matching acquire");
                self.in_use -|= 1;
            }

            /// Free heap stacks and chunks beyond `max(max_retained, recent_peak)` that no
            /// frame uses, then reset `recent_peak` for the next transaction. Matches
            /// `FrameMemoryPool.trim()`: pages a transaction actually used stay resident for
            /// a matching follow-up transaction and are returned after the next smaller one.
            inline fn trim(self: *FrameStackPool) void {
                if (self.in_use == 0 and self.stacks.items.len <= max_retained and
                    self.chunks.items.len <= (self.stacks.items.len + chunk_len - 1) / chunk_len)
                {
                    self.recent_peak = 0;
                    return;
                }
                self.trimSlow();
            }

            noinline fn trimSlow(self: *FrameStackPool) void {
                const live_heap = if (self.roots != null) self.in_use -| inline_depths else self.in_use;
                invariant.assert(live_heap <= self.stacks.items.len, "FrameStackPool: live heap > stacks");
                const keep = @max(@max(live_heap, max_retained), self.recent_peak);
                self.recent_peak = live_heap;
                if (self.stacks.items.len > keep) {
                    self.stacks.items.len = keep;
                }
                const used_chunks = (self.stacks.items.len + chunk_len - 1) / chunk_len;
                const use_tls = self.useTlsChunks();
                while (self.chunks.items.len > used_chunks) {
                    const chunk = self.chunks.items[self.chunks.items.len - 1];
                    self.chunks.items.len -= 1;
                    if (use_tls) {
                        TlsStackCache.releaseChunk(chunk);
                    } else {
                        self.allocator.free(chunk);
                    }
                }
                invariant.assert(
                    self.stacks.items.len <= self.chunks.items.len * chunk_len,
                    "FrameStackPool: stacks outlive chunks",
                );
            }
        };

        /// Run the block-start system updates enabled in the configuration: the
        /// EIP-4788 beacon root and the EIP-2935 parent block hash. Call it once per
        /// block, before the block's first transaction. `init` does not run it:
        /// creating an EVM must not write state, and a failed update is an error the
        /// host has to see.
        ///
        /// EIP-6110 deposits and EIP-7002 withdrawals have no block-start step and
        /// are not processed here. Both are collected at the end of a block, by the
        /// host: deposits from the receipts' logs (`validator_deposits.zig` parses
        /// them) and withdrawal requests by a system call to the predeploy
        /// (`validator_withdrawals.zig` has the constants).
        ///
        /// The updates are atomic: they run inside one database snapshot, and an
        /// error in any of them takes back every write the others made, so a failed
        /// `beginBlock` leaves the state exactly as it was.
        pub fn beginBlock(self: *Self) !void {
            // Each update applies only from its fork on. The system contracts can be
            // in state earlier (on mainnet both were deployed before activation), and
            // a pre-fork block must not write to them.
            const beacon_roots = config.enable_beacon_roots and comptime config.eips.is_eip_active(4788);
            const block_hashes = config.enable_historical_block_hashes and comptime config.eips.is_eip_active(2935);
            if (!beacon_roots and !block_hashes) return;

            const depth = self.database.snapshot_depth();
            _ = try self.database.create_snapshot();
            errdefer self.database.revert_to_depth(depth);
            if (beacon_roots) try self.updateBeaconRoot();
            if (block_hashes) try self.updateHistoricalBlockHash();
            self.database.commit_to_depth(depth);
        }

        fn updateBeaconRoot(self: *Self) !void {
            const BeaconRootsContract = @import("eips_and_hardforks/beacon_roots.zig").BeaconRootsContract;
            BeaconRootsContract.processBeaconRootUpdate(self.database, &self.block_info) catch |err| {
                self.tracer.onBeaconRootUpdate(false, err);
                return err;
            };
            self.tracer.onBeaconRootUpdate(true, null);
        }

        fn updateHistoricalBlockHash(self: *Self) !void {
            const history = @import("eips_and_hardforks/historical_block_hashes.zig");
            history.HistoricalBlockHashesContract.processBlockHashUpdate(self.database, &self.block_info) catch |err| {
                self.tracer.onHistoricalBlockHashUpdate(false, err);
                return err;
            };
            self.tracer.onHistoricalBlockHashUpdate(true, null);
        }

        /// Get the arena allocator for temporary allocations during the current call.
        /// This allocator is reset after each root call completes. A failed
        /// allocation is recorded as a host failure, so code that turns it into a
        /// frame halt (an opcode handler) cannot hide it from `call`.
        pub fn getCallArenaAllocator(self: *Self) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &call_allocator_vtable };
        }

        const call_allocator_vtable = std.mem.Allocator.VTable{
            .alloc = callAlloc,
            .resize = callResize,
            .remap = callRemap,
            .free = callFree,
        };

        fn callAlloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, return_address: usize) ?[*]u8 {
            const self: *Self = @ptrCast(@alignCast(context));
            return self.call_arena.allocator().rawAlloc(len, alignment, return_address) orelse {
                self.failHost(error.OutOfMemory);
                return null;
            };
        }

        // A refused resize or remap is not a failure: the caller allocates instead.
        fn callResize(
            context: *anyopaque,
            memory: []u8,
            alignment: std.mem.Alignment,
            new_len: usize,
            return_address: usize,
        ) bool {
            const self: *Self = @ptrCast(@alignCast(context));
            return self.call_arena.allocator().rawResize(memory, alignment, new_len, return_address);
        }

        fn callRemap(
            context: *anyopaque,
            memory: []u8,
            alignment: std.mem.Alignment,
            new_len: usize,
            return_address: usize,
        ) ?[*]u8 {
            const self: *Self = @ptrCast(@alignCast(context));
            return self.call_arena.allocator().rawRemap(memory, alignment, new_len, return_address);
        }

        fn callFree(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, return_address: usize) void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.call_arena.allocator().rawFree(memory, alignment, return_address);
        }

        /// Clean up all EVM resources and free allocated memory.
        ///
        /// Deallocates all memory owned by the EVM including:
        /// - Return data buffers
        /// - Journal entries
        /// - Created contracts tracking
        /// - Self-destruct list
        /// - Access lists (EIP-2929)
        /// - Log entries (topics and data)
        /// - Touched addresses and storage
        /// - Call arena allocator
        /// - Tracer state
        ///
        /// MUST be called to prevent memory leaks. The EVM instance
        /// is invalid after calling deinit and must not be used.
        pub fn getOrCreateWarmSlots(self: *Self) error{OutOfMemory}!*[warm_slots_len]WarmSlotEntry {
            return self.getWarmSlotsFor(@intFromPtr(self.database));
        }

        inline fn useTlsWarmSlots(self: *const Self) bool {
            if (comptime !TlsStackCache.supported) return false;
            return self.allocator.vtable == std.heap.smp_allocator.vtable or
                self.allocator.vtable == std.heap.page_allocator.vtable;
        }

        pub fn getWarmSlotsFor(self: *Self, db_ptr: usize) error{OutOfMemory}!*[warm_slots_len]WarmSlotEntry {
            if (self.warm_slots) |ws| {
                if (self.warm_slots_db_ptr != db_ptr) {
                    @branchHint(.cold);
                    for (ws) |*entry| entry.db_epoch = 0;
                    self.warm_slots_db_ptr = db_ptr;
                    self.warm_slots_start_journal_ver = self.journal.version;
                }
                return ws;
            }
            if (self.useTlsWarmSlots()) {
                const popped = try TlsStackCache.acquireWarmSlots();
                if (self.journal.version < popped.min_journal_ver) {
                    self.journal.version = popped.min_journal_ver;
                }
                self.warm_slots = popped.table;
                self.warm_slots_db_ptr = db_ptr;
                self.warm_slots_start_journal_ver = self.journal.version;
                self.warm_slots_from_tls = true;
                return popped.table;
            }
            const ws = try self.allocator.create([warm_slots_len]WarmSlotEntry);
            for (ws) |*entry| entry.db_epoch = 0;
            self.warm_slots = ws;
            self.warm_slots_db_ptr = db_ptr;
            self.warm_slots_start_journal_ver = self.journal.version;
            self.warm_slots_from_tls = false;
            return ws;
        }

        pub fn deinit(self: *Self) void {
            if (self.warm_slots) |ws| {
                if (self.warm_slots_from_tls) {
                    TlsStackCache.releaseWarmSlots(ws, self.warm_slots_start_journal_ver, self.journal.version);
                } else {
                    self.allocator.destroy(ws);
                }
                self.warm_slots = null;
                self.warm_slots_from_tls = false;
            }
            if (self.large_stack_worker) |worker| {
                worker.destroy();
                self.large_stack_worker = null;
            }
            if (comptime config.enable_jit and !config.borrow_jit_bridge) self.jit_bridge.deinit();
            self.dispatch_cache.deinit();
            if (comptime cold_tier0_enabled) self.block_scratch.deinit();
            self.tracer.deinit();
            self.allocator.free(self.return_buffer);
            self.journal.deinit();
            self.created_contracts.deinit();
            self.self_destruct.deinit();
            self.access_list.deinit();
            // Flat log headers, topics, and payload bytes are owned directly by `self.allocator`.
            self.logs.deinit(self.allocator);
            self.log_topics.deinit(self.allocator);
            self.log_data.deinit(self.allocator);
            self.touched_addresses.deinit();
            self.transaction_touched.deinit(self.allocator);
            self.consensus_touched.deinit(self.allocator);
            self.clearTouchedStorage();
            self.touched_storage.deinit();
            self.frame_memory.deinit();
            self.frame_stacks.deinit();
            self.call_arena.deinit();
            if (self.call_stack_overflow) |overflow| self.allocator.free(overflow);
        }

        inline fn callStackAt(self: *const Self, index: usize) ?*const CallStackEntry {
            if (index < inline_call_stack_len) return &self.call_stack[index];
            const overflow = self.call_stack_overflow orelse return null;
            const offset = index - inline_call_stack_len;
            if (offset >= overflow.len) return null;
            return &overflow[offset];
        }

        inline fn setCallStackAt(self: *Self, index: usize, entry: CallStackEntry) !void {
            self.tracer.assert(index <= config.max_call_depth, "setCallStackAt: index beyond max_call_depth");
            if (index < inline_call_stack_len) {
                self.call_stack[index] = entry;
            } else {
                @branchHint(.cold);
                const max_extra = (config.max_call_depth + 1) - inline_call_stack_len;
                const offset = index - inline_call_stack_len;
                if (offset >= max_extra) return error.CallDepthExceeded;
                if (self.call_stack_overflow == null or offset >= self.call_stack_overflow.?.len) {
                    try self.growCallStackOverflow(offset + 1, max_extra);
                }
                self.call_stack_overflow.?[offset] = entry;
            }
        }

        noinline fn growCallStackOverflow(self: *Self, min_len: usize, max_extra: usize) !void {
            const old_len = if (self.call_stack_overflow) |overflow| overflow.len else 0;
            var new_len: usize = if (old_len == 0) 32 else old_len * 2;
            while (new_len < min_len) new_len *= 2;
            if (new_len > max_extra) new_len = max_extra;
            const new_buf = if (self.call_stack_overflow) |overflow|
                self.allocator.realloc(overflow, new_len) catch return error.AllocationError
            else
                self.allocator.alloc(CallStackEntry, new_len) catch return error.AllocationError;
            @memset(new_buf[old_len..new_len], .{ .caller = self.origin, .value = 0, .is_static = false });
            self.call_stack_overflow = new_buf;
        }

        /// Transfer value between accounts with proper balance checks and error handling.
        /// With `disable_balance_checks` an underfunded sender is debited down to zero
        /// and the recipient is still credited `value`: the debit saturates, so it can
        /// neither wrap nor trap.
        fn transferWithBalanceChecks(
            self: *Self,
            from: primitives.Address,
            to: primitives.Address,
            value: u256,
            snapshot_id: Journal.SnapshotIdType,
        ) !void {
            var from_account = try self.database.get_account(from.bytes) orelse Account.zero();
            const bypass = config.disable_balance_checks or self.skip_balance_checks;
            if (!bypass) {
                if (from_account.balance < value) return error.InsufficientBalance;
            }
            if (from.equals(to)) return;
            var to_account = try self.database.get_account(to.bytes) orelse Account.zero();
            // A balance above 2^256 - 1 cannot exist. The transfer fails before it
            // changes anything, and its call fails with it.
            const credited = std.math.add(u256, to_account.balance, value) catch return error.BalanceOverflow;
            try self.journal.record_balance_change(snapshot_id, from, from_account.balance);
            try self.journal.record_balance_change(snapshot_id, to, to_account.balance);

            // Track addresses for state dump and EIP-161 consensus pruning
            try self.touchAddress(from);
            try self.touchAddress(to);
            try self.touchForPruning(from);

            from_account.balance = if (bypass)
                from_account.balance -| value
            else
                from_account.balance - value;
            to_account.balance = credited;
            try self.database.set_account(from.bytes, from_account);
            try self.database.set_account(to.bytes, to_account);
        }

        /// Replace block context in place so callers can reuse `DispatchCache`,
        /// frame pools, and arenas across blocks without re-initializing the EVM.
        pub fn setBlockInfo(self: *Self, block_info: BlockInfo) void {
            self.block_info = block_info;
            self.context.gas_limit = block_info.gas_limit;
            self.context.coinbase = block_info.coinbase;
            self.context.chain_id = block_info.chain_id;
            self.context.blob_base_fee = block_info.blob_base_fee;
        }

        /// Install runtime precompile overrides for subsequent calls on this EVM.
        /// Pass an empty slice to clear overrides.
        pub fn setPrecompileOverrides(self: *Self, overrides: []const RuntimePrecompileOverride) void {
            self.runtime_precompile_overrides = overrides;
        }

        /// Install a stateful native precompile dispatcher (e.g. Base Beryl+ native precompiles).
        /// Pass null to clear.
        pub fn setStatefulPrecompileDispatcher(self: *Self, dispatcher: ?StatefulPrecompileDispatcher) void {
            self.stateful_precompile_dispatcher = dispatcher;
        }

        /// Attach or detach the comptime-configured execution inspector.
        pub fn setInspector(
            self: *Self,
            inspector: if (config.InspectorType == void) void else ?*config.InspectorType,
        ) void {
            self.inspector = inspector;
        }

        /// Reset per-transaction state while retaining `DispatchCache`, pooled frame
        /// stacks/memory, and map capacities for fast multi-transaction replay.
        pub fn resetForTx(self: *Self) void {
            self.resetForTxKeepingTouches();
            if (comptime state_dump_enabled) {
                if (!self.suppress_dump) self.resetTouched();
            }
        }

        /// The serial transaction API accumulates diagnostic state until resetTouched.
        /// Consensus touches, access warmth and transient storage still reset every time.
        pub fn resetForTxKeepingTouches(self: *Self) void {
            self.host_failure = null;
            if (comptime @hasField(Db, "failure")) {
                self.database.failure = null;
            }
            self.discardTransactionState();
        }

        /// Drop transaction-local state once a transaction ends. `host_failure` and
        /// the database's `failure` stay set. The parallel scheduler reads `failure`
        /// after execution to retry a transaction that read stale or pending state.
        pub fn discardTransactionState(self: *Self) void {
            self.tracer.assert(self.frame_stacks.in_use == 0, "resetForTx: frame stacks still in use");
            self.depth = 0;
            self.clear_return_data();
            const kept_precompiles = self.keptWarmPrecompiles();
            if (comptime fast_access_list) {
                const al = &self.access_list;
                const al_empty = kept_precompiles == 0 and self.warm_slots == null and
                    al.inline_state.len == 0 and !al.inline_state.spilled and
                    al.inline_state.slot_len == 0 and !al.inline_state.slot_spilled;
                if (!al_empty) al.clearKeepingAddresses(kept_precompiles);
            } else {
                self.access_list.clearKeepingAddresses(kept_precompiles);
            }
            if (self.journal.entries.items.len != 0 or self.journal.original_storage_dirty or
                self.journal.next_snapshot_id != 0 or self.journal.original_storage.count() != 0)
            {
                self.journal.clear();
            }
            self.gas_refund_counter = 0;
            self.state_gas_reservoir = 0;
            self.state_gas_from_gas_left = 0;
            if (self.logs.items.len != 0) self.clearLogs();
            if (self.created_contracts.count() != 0) self.created_contracts.clear();
            if (self.self_destruct.count() != 0) self.self_destruct.clear();
            if (self.consensus_touched.items.len != 0) self.consensus_touched.clearRetainingCapacity();
            self.database.clear_transient_storage();
            self.current_snapshot_id = 0;
            self.tx_sender_nonce_incremented = false;
            self.frame_tx = null;
            self.frame_memory.trim();
            self.frame_stacks.trim();
            self.call_arena.resetRetainCapacity();
        }

        /// Fast per-message reset for pooled EVMC scratch instances whose database has
        /// already been reset by the caller (`EvmcHostDb.reset(null, null)`).
        pub inline fn resetForEvmcReuse(self: *Self) void {
            self.tracer.assert(self.frame_stacks.in_use == 0, "resetForEvmcReuse: frame stacks still in use");
            self.depth = 0;
            self.clear_return_data();
            self.gas_refund_counter = 0;
            self.state_gas_reservoir = 0;
            self.state_gas_from_gas_left = 0;
            self.current_snapshot_id = 0;
            self.tx_sender_nonce_incremented = false;
            self.frame_tx = null;
            self.host_failure = null;
            if (self.call_arena.dirty) self.call_arena.resetRetainCapacity();
            const al_dirty = if (comptime fast_access_list)
                self.warm_slots != null or self.access_list.inline_state.len != 0 or
                    self.access_list.inline_state.spilled or self.access_list.inline_state.slot_len != 0 or
                    self.access_list.inline_state.slot_spilled
            else
                true;
            const any_dirty = al_dirty or self.journal.entries.items.len != 0 or
                self.journal.original_storage_dirty or self.journal.next_snapshot_id != 0 or
                self.journal.original_storage.count() != 0 or self.logs.items.len != 0 or
                self.created_contracts.count() != 0 or self.self_destruct.count() != 0 or
                self.consensus_touched.items.len != 0 or self.frame_memory.buffers.items.len != 0 or
                self.frame_stacks.chunks.items.len != 0 or self.frame_stacks.stacks.items.len != 0;
            if (any_dirty) {
                @branchHint(.cold);
                self.resetForTx();
            }
        }

        /// Update per-message block and transaction metadata on an already-reset EVM instance.
        pub fn configureForMessage(
            self: *Self,
            block_info: BlockInfo,
            context: TransactionContext,
            gas_price: u256,
            origin: primitives.Address,
        ) void {
            self.block_info = block_info;
            self.context = context;
            self.gas_price = gas_price;
            self.origin = origin;
            if (comptime has_lazy_evmc_tx_context) {
                self.evmc_tx_context_loaded = true;
                self.evmc_tx_context_dirty = true;
            }
            self.kzg_deinit_gen = if (comptime kzg_required) kzg_setup.deinitGeneration() else 0;
            if (comptime config.enable_jit) {
                self.skip_next_jit_lookup = false;
                self.jit_child_gas = 0;
                self.jit_child_ticks = 0;
                self.jit_uncompiled_ancestors = 0;
            }
        }

        /// Lightweight EVMC per-message setup. Defers `host.get_tx_context` until an
        /// instruction actually observes a block or transaction environment field.
        pub fn configureForEvmcMessage(
            self: *Self,
            gas_limit: u64,
            sender: primitives.Address,
            has_host: bool,
        ) void {
            comptime if (!has_lazy_evmc_tx_context) @compileError("configureForEvmcMessage requires evmc_get_tx_context");
            if (has_host) {
                self.evmc_tx_context_loaded = false;
                self.context.gas_limit = gas_limit;
                self.origin = sender;
            } else {
                if (self.evmc_tx_context_dirty) {
                    @branchHint(.cold);
                    self.block_info = BlockInfo.init();
                    self.context = .{
                        .gas_limit = gas_limit,
                        .coinbase = primitives.ZERO_ADDRESS,
                        .chain_id = self.block_info.chain_id,
                    };
                    self.gas_price = 0;
                    self.evmc_tx_context_dirty = false;
                } else {
                    self.context.gas_limit = gas_limit;
                }
                self.origin = sender;
                self.evmc_tx_context_loaded = true;
            }
            self.kzg_deinit_gen = if (comptime kzg_required) kzg_setup.deinitGeneration() else 0;
            if (comptime config.enable_jit) {
                self.skip_next_jit_lookup = false;
                self.jit_child_gas = 0;
                self.jit_child_ticks = 0;
                self.jit_uncompiled_ancestors = 0;
            }
        }

        inline fn ensureEvmcTxContext(self: *Self) void {
            if (comptime !has_lazy_evmc_tx_context) return;
            if (!self.evmc_tx_context_loaded) self.loadEvmcTxContextSlow();
        }

        noinline fn loadEvmcTxContextSlow(self: *Self) void {
            @branchHint(.cold);
            self.evmc_tx_context_loaded = true;
            const tc = self.database.evmc_get_tx_context() orelse return;
            self.evmc_tx_context_dirty = true;
            self.gas_price = memory_mod.loadWordBigEndian(&tc.tx_gas_price.bytes);
            self.origin = .{ .bytes = tc.tx_origin.bytes };
            self.block_info.coinbase = .{ .bytes = tc.block_coinbase.bytes };
            self.block_info.number = if (tc.block_number > 0) @intCast(tc.block_number) else 0;
            self.block_info.timestamp = if (tc.block_timestamp > 0) @intCast(tc.block_timestamp) else 0;
            self.block_info.gas_limit = if (tc.block_gas_limit >= 0) @intCast(tc.block_gas_limit) else 0;
            self.block_info.difficulty = memory_mod.loadWordBigEndian(&tc.block_prev_randao.bytes);
            self.block_info.prev_randao = tc.block_prev_randao.bytes;
            self.block_info.chain_id = @truncate(memory_mod.loadWordBigEndian(&tc.chain_id.bytes));
            self.block_info.base_fee = @truncate(memory_mod.loadWordBigEndian(&tc.block_base_fee.bytes));
            self.block_info.blob_base_fee = @truncate(memory_mod.loadWordBigEndian(&tc.blob_base_fee.bytes));
            self.context.coinbase = self.block_info.coinbase;
            self.context.chain_id = self.block_info.chain_id;
            self.context.blob_base_fee = self.block_info.blob_base_fee;
            if (tc.blob_hashes) |bh_ptr| {
                if (tc.blob_hashes_count > 0) {
                    const raw_ptr: [*]const [32]u8 = @ptrCast(bh_ptr);
                    self.context.blob_versioned_hashes = raw_ptr[0..tc.blob_hashes_count];
                    self.context.is_blob_transaction = true;
                    return;
                }
            }
            self.context.blob_versioned_hashes = &.{};
            self.context.is_blob_transaction = false;
        }

        // ====================================================================
        // Simulation & State Inspection
        // ====================================================================

        /// Simulate an EVM operation without committing state changes.
        ///
        /// Executes exactly like `call()` but reverts all state changes at the end,
        /// returning the result as if the call had been executed. Useful for
        /// gas estimation, testing outcomes, or previewing transaction effects.
        ///
        /// Besides database state, the caller-visible `return_data` and the state
        /// dump tracking (`touched_addresses`, `touched_storage`,
        /// `transaction_touched`) are the same after the call as before it. A
        /// simulation started inside an open ephemeral view leaves that view's
        /// writes in place.
        pub fn simulate(self: *Self, params: CallParams) CallResult {
            // The caller can supply its previous return data as calldata. Keep its
            // bytes intact even while a nested frame publishes a different result.
            var scratch: [64]u8 = undefined;
            const previous_buffer = self.simulation_return;
            self.simulation_return = &scratch;
            defer self.simulation_return = previous_buffer;
            const previous = self.suppress_dump;
            if (config.InspectorType == void and self.runtime_precompile_overrides.len == 0 and
                self.stateful_precompile_dispatcher == null and config.precompile_overrides.len == 0)
                self.suppress_dump = true;
            defer self.suppress_dump = previous;
            var isolation = SimulationIsolation.begin(self) catch |err| {
                @branchHint(.cold);
                return self.hostFailureResult(err);
            };
            defer isolation.end(self);
            // The database overlay does not cover state held by native precompiles.
            const mark = self.statefulSnapshot() catch |err| return self.hostFailureResult(err);
            defer self.statefulRevert(mark);
            if (comptime @hasDecl(Db, "begin_ephemeral_view") and @hasDecl(Db, "discard_ephemeral_view")) {
                // Use database ephemeral overlay to avoid mutating base state
                self.database.begin_ephemeral_view() catch |err| {
                    @branchHint(.cold);
                    return self.hostFailureResult(err);
                };
                defer self.database.discard_ephemeral_view();
                return self.call(params);
            }
            const snap_depth = self.database.snapshot_depth();
            _ = self.database.create_snapshot() catch |err| {
                @branchHint(.cold);
                return self.hostFailureResult(err);
            };
            defer self.database.revert_to_depth(snap_depth);
            return self.call(params);
        }

        /// The EVM state outside the database that `simulate` must hand back
        /// unchanged. `begin` takes it and `end` restores it without allocating, so
        /// the restore cannot fail.
        const SimulationIsolation = struct {
            /// The caller's return data and the buffer behind it. The simulated call
            /// gets a buffer of its own, released in `end`.
            return_data: ?[]const u8,
            return_buffer: []u8,
            /// Length of `transaction_touched`, an append-only log of the addresses
            /// calls add to `touched_addresses`.
            touched_len: usize,
            /// Slots recorded per address in `touched_storage`. The slot sets keep
            /// insertion order, so a count identifies the slots present at `begin`.
            touched_slot_counts: std.AutoHashMapUnmanaged(primitives.Address, usize),

            fn begin(evm: *Self) !SimulationIsolation {
                var counts: std.AutoHashMapUnmanaged(primitives.Address, usize) = .empty;
                errdefer counts.deinit(evm.allocator);
                if (state_dump_enabled and !evm.suppress_dump) {
                    try counts.ensureTotalCapacity(evm.allocator, evm.touched_storage.count());
                    var it = evm.touched_storage.iterator();
                    while (it.next()) |entry| counts.putAssumeCapacity(entry.key_ptr.*, entry.value_ptr.count());
                }
                const isolation = SimulationIsolation{
                    .return_data = evm.return_data,
                    .return_buffer = evm.return_buffer,
                    .touched_len = evm.transaction_touched.items.len,
                    .touched_slot_counts = counts,
                };
                evm.return_data = null;
                evm.return_buffer = &.{};
                return isolation;
            }

            fn end(self: *SimulationIsolation, evm: *Self) void {
                if (evm.return_buffer.len > 0) evm.allocator.free(evm.return_buffer);
                evm.return_buffer = self.return_buffer;
                evm.return_data = self.return_data;
                if (comptime state_dump_enabled) {
                    if (evm.suppress_dump) evm.access_list.clearRecorded() else self.restoreTouched(evm);
                    self.touched_slot_counts.deinit(evm.allocator);
                }
            }

            fn restoreTouched(self: *SimulationIsolation, evm: *Self) void {
                const touched = evm.transaction_touched.items;
                if (touched.len > self.touched_len) {
                    for (touched[self.touched_len..]) |address| _ = evm.touched_addresses.remove(address);
                    evm.transaction_touched.shrinkRetainingCapacity(self.touched_len);
                }
                evm.last_touched_address = null;
                evm.last_touched_storage = null;
                // Removing the current entry leaves a tombstone and moves nothing, so
                // the iteration stays valid.
                var it = evm.touched_storage.iterator();
                while (it.next()) |entry| {
                    if (self.touched_slot_counts.get(entry.key_ptr.*)) |count| {
                        entry.value_ptr.shrinkRetainingCapacity(count);
                        continue;
                    }
                    entry.value_ptr.deinit(evm.allocator);
                    evm.touched_storage.removeByPtr(entry.key_ptr);
                }
                // Entries that are warm right now must be recorded again when accessed.
                evm.access_list.clearRecorded();
            }
        };

        /// State dump structure for post-state validation
        pub const StateDump = struct {
            accounts: std.StringHashMap(AccountState),

            pub const AccountState = struct {
                balance: u256,
                nonce: u64,
                code: []const u8,
                storage: std.AutoHashMap(u256, u256),
            };

            pub fn deinit(self: *StateDump, allocator: std.mem.Allocator) void {
                var it = self.accounts.iterator();
                while (it.next()) |entry| {
                    allocator.free(entry.key_ptr.*);
                    allocator.free(entry.value_ptr.code);
                    entry.value_ptr.storage.deinit();
                }
                self.accounts.deinit();
            }
        };

        /// Dump the current state of all touched accounts in the database.
        ///
        /// Creates a snapshot of all accounts that have been accessed or modified
        /// during execution. Includes balance, nonce, code, and storage for each account.
        ///
        /// Returns:
        ///   StateDump containing all touched accounts and their state
        ///
        /// Errors:
        ///   OutOfMemory: Allocation failed
        ///   AccountNotFound: Referenced account doesn't exist
        ///   CodeNotFound: Code hash doesn't exist
        ///
        /// Usage:
        ///   Primarily used for post-state validation in tests to verify
        ///   expected state changes after transaction execution.
        ///
        /// Note: Caller owns returned StateDump and must call deinit() to free.
        pub fn dumpState(self: *Self, allocator: std.mem.Allocator) !StateDump {
            if (comptime !state_dump_enabled) return error.StateDumpDisabled;
            var state_dump = StateDump{
                .accounts = std.StringHashMap(StateDump.AccountState).init(allocator),
            };
            errdefer state_dump.deinit(allocator);

            var addr_it = self.touched_addresses.keyIterator();
            while (addr_it.next()) |addr| try self.dumpAccount(allocator, &state_dump, addr.*);
            return state_dump;
        }

        /// Add `addr` to `state_dump` unless it does not exist or is empty. An
        /// EIP-7702 delegated EOA is stored without a code hash, so its code, the
        /// 23-byte designator `0xef0100 || delegate`, is rebuilt here. Every
        /// allocation is released if a later one fails.
        fn dumpAccount(
            self: *Self,
            allocator: std.mem.Allocator,
            state_dump: *StateDump,
            addr: primitives.Address,
        ) !void {
            const account = (try self.database.get_account(addr.bytes)) orelse return;
            const has_stored_code = Account.is_code_hash_present(account.code_hash);
            const delegate = if (has_stored_code) null else account.delegated_address;
            if (account.balance == 0 and account.nonce == 0 and !has_stored_code and delegate == null) return;

            const addr_hex = "0x".* ++ std.fmt.bytesToHex(addr.bytes, .lower);
            const addr_str = try allocator.dupe(u8, &addr_hex);
            errdefer allocator.free(addr_str);

            const designator = eips.DELEGATION_PREFIX ++ (delegate orelse primitives.ZERO_ADDRESS).bytes;
            const stored_code: []const u8 = if (delegate != null)
                &designator
            else if (has_stored_code)
                try self.database.get_code(account.code_hash)
            else
                &.{};
            const code = try allocator.dupe(u8, stored_code);
            errdefer allocator.free(code);

            var storage = std.AutoHashMap(u256, u256).init(allocator);
            errdefer storage.deinit();
            if (self.touched_storage.get(addr)) |slots| {
                for (slots.keys()) |slot| {
                    const value = try self.database.get_storage(addr.bytes, slot);
                    if (value != 0) try storage.put(slot, value);
                }
            }

            try state_dump.accounts.put(addr_str, .{
                .balance = account.balance,
                .nonce = account.nonce,
                .code = code,
                .storage = storage,
            });
        }

        // ====================================================================
        // Top-Level Transaction Execution
        // ====================================================================

        /// Execute an EVM operation.
        ///
        /// This is the main entry point that routes to specific handlers based
        /// on the operation type (CALL, CREATE, etc). Manages transaction-level
        /// state including logs and ensures proper cleanup.
        ///
        /// The interpreter recurses once per EVM call depth. When the calling thread's
        /// stack bounds are known and it has room, the call runs on it directly; a nested
        /// call that would come within `native_stack_reserve` of the end of the stack
        /// moves to the large-stack worker. When the bounds are unknown or too small, the
        /// whole call runs on the worker. There is no concurrency: the calling thread
        /// blocks until the worker finishes, so one thread at a time uses the EVM.
        ///
        /// A failed result with `error_info` set did not run to a transaction
        /// outcome: the transaction was invalid, or the host failed (`host_failure`
        /// is then set and `error_info` starts with "host failure"). State is
        /// unchanged in both cases.
        pub fn call(self: *Self, params: CallParams) CallResult {
            self.host_failure = null;
            if (comptime @hasField(Db, "failure")) {
                self.database.failure = null;
            }
            if (comptime native_stack.supported) {
                if (native_stack.lowAddress()) |low| {
                    const here = @frameAddress();
                    if (here > low and here - low >= inline_stack_minimum) {
                        self.native_stack_limit = low + native_stack_reserve;
                        defer self.native_stack_limit = 0;
                        return self.callImpl(params);
                    }
                }
            }

            // A target without threads has no other stack to move to.
            if (comptime !threads_available) return self.callImpl(params);

            const Job = struct {
                evm: *Self,
                params: CallParams,
                result: CallResult,
                fn run(context: *anyopaque) void {
                    const job: *@This() = @ptrCast(@alignCast(context));
                    job.result = job.evm.callImpl(job.params);
                }
            };
            var job = Job{ .evm = self, .params = params, .result = CallResult.failed(0) };
            self.runOnLargeStack(&job, Job.run) catch |err| {
                // Running a call of unknown depth on a stack of unknown size could
                // overflow it. Report the failure to the host instead. Nothing ran,
                // so there is no state to undo.
                log.warn("Cannot run the call on a large stack: {s}", .{@errorName(err)});
                return self.hostFailureResult(err);
            };
            return job.result;
        }

        /// True when the target can run a job on another thread's stack.
        const threads_available = !builtin.single_threaded and !builtin.target.cpu.arch.isWasm();
        /// Native stack size for call chains too deep for the caller's stack.
        const large_stack_size = 64 * 1024 * 1024;
        /// Stack kept free below a nested call for one frame's own work, including the
        /// deepest host calls it can make (precompiles, hashing, database access).
        const native_stack_reserve = 512 * 1024;
        /// Minimum free stack at `call` for running on the caller's stack at all.
        const inline_stack_minimum = 2 * native_stack_reserve;

        /// Run `func(context)` on the large-stack worker and wait for it. The worker
        /// thread is created on first use and reused by every later call.
        fn runOnLargeStack(self: *Self, context: *anyopaque, func: *const fn (*anyopaque) void) !void {
            const worker = self.large_stack_worker orelse created: {
                const worker = try native_stack.Worker.create(self.allocator, large_stack_size);
                self.large_stack_worker = worker;
                break :created worker;
            };
            try worker.run(context, func);
        }

        /// Run a nested call on the large-stack worker. The calling thread blocks until
        /// it finishes, so the EVM is still used by one thread at a time.
        fn innerCallOnLargeStack(self: *Self, params: CallParams) CallResult {
            // Without threads there is no larger stack; the nested call continues here.
            if (comptime !threads_available) {
                const saved_limit = self.native_stack_limit;
                self.native_stack_limit = 0;
                defer self.native_stack_limit = saved_limit;
                return self.inner_call(params);
            }

            const Job = struct {
                evm: *Self,
                params: CallParams,
                result: CallResult,
                fn run(context: *anyopaque) void {
                    const job: *@This() = @ptrCast(@alignCast(context));
                    job.result = job.evm.inner_call(job.params);
                }
            };
            // The large stack fits the deepest possible call chain, so nothing below
            // this call needs to be checked or moved again.
            const saved_limit = self.native_stack_limit;
            self.native_stack_limit = 0;
            defer self.native_stack_limit = saved_limit;

            var job = Job{ .evm = self, .params = params, .result = CallResult.failed(0) };
            self.runOnLargeStack(&job, Job.run) catch |err| {
                // Continuing on the nearly exhausted stack could overflow it. Whether
                // a thread can be created is not a property of the transaction, so
                // the whole transaction is aborted, not just this call.
                log.warn("Cannot run a deep call on a large stack: {s}", .{@errorName(err)});
                self.failHost(err);
                return CallResult.failed(0);
            };
            return job.result;
        }

        /// Largest gas budget a frame can hold: `Frame.GasType` is signed and sized
        /// from `config.block_gas_limit`, and the tracer reports gas as `i64`.
        const max_frame_gas: u64 = @min(std.math.maxInt(Frame.GasType), std.math.maxInt(i64));

        /// Undo every state change of the current transaction after a host failure
        /// (allocation or database error) and report the failure. A host failure is
        /// not a transaction outcome, so no partial state may remain. Logs, refunds
        /// and destruction records are dropped when `callImpl` returns.
        fn abortTransaction(self: *Self, tx_snapshot_depth: usize, err: anyerror) CallResult {
            self.database.revert_to_depth(tx_snapshot_depth);
            return self.hostFailureResult(err);
        }

        /// Record that the host failed. The first failure of a call is kept.
        pub fn failHost(self: *Self, err: anyerror) void {
            if (self.host_failure == null) self.host_failure = err;
        }

        /// Record a host failure when `err` is one. Errors a transaction can cause
        /// (a failed precompile, an invalid jump, a missing balance) are not.
        fn noteHostFailure(self: *Self, err: anyerror) void {
            if (isHostFailure(err)) self.failHost(err);
        }

        /// Pass `result` through and record its error when it is a host failure.
        /// The functions opcode handlers call go through this: a handler turns any
        /// error into a frame halt, which would otherwise hide a host failure.
        inline fn noting(self: *Self, result: anytype) @TypeOf(result) {
            if (result) |_| {} else |err| self.noteHostFailure(err);
            return result;
        }

        /// True for errors that come from the host's resources or state store. A
        /// transaction cannot cause them, so they must not decide its outcome.
        fn isHostFailure(err: anyerror) bool {
            return switch (err) {
                // Memory. `AllocationError` here is a real host allocation failure
                // (frame memory-limit overflows map to `OutOfBounds` before reaching here).
                error.OutOfMemory,
                error.AllocationError,
                // The point evaluation precompile cannot run without its setup.
                error.TrustedSetupNotLoaded,
                // A precompile's backend failed without judging its input.
                error.PrecompileBackendFailure,
                // The database lost or refused data it must have.
                error.CodeNotFound,
                error.StorageNotFound,
                error.SnapshotIdExhausted,
                error.SnapshotNotFound,
                error.InvalidSnapshot,
                error.DatabaseCorrupted,
                error.NetworkError,
                error.PermissionDenied,
                // Broken invariants of the call machinery.
                error.AnalysisInvariant,
                error.GasExceedsFrameCapacity,
                error.TransactionNonceNotIncremented,
                => true,
                else => false,
            };
        }

        /// The failed result of a call the host could not run: records `err` and
        /// describes the first host failure in `error_info`. A host failure reaches
        /// the caller through the result and `host_failure`, so the code that
        /// detects one logs a warning, not an error.
        fn hostFailureResult(self: *Self, err: anyerror) CallResult {
            self.failHost(err);
            var result = CallResult.failed(0);
            result.error_info = std.fmt.allocPrint(
                self.allocator,
                "host failure: {s}",
                .{@errorName(self.host_failure.?)},
            ) catch |format_err| {
                // `host_failure` already reports the failure; only the text is lost.
                log.warn("Cannot describe the host failure: {s}", .{@errorName(format_err)});
                return result;
            };
            return result;
        }

        /// The failed result of a transaction that is invalid and changed no state.
        fn rejectTransaction(self: *Self, comptime reason: []const u8) CallResult {
            log.debug("Transaction rejected: " ++ reason, .{});
            var result = CallResult.failed(0);
            result.error_info = self.allocator.dupe(u8, "invalid transaction: " ++ reason) catch |err| {
                self.failHost(err);
                return result;
            };
            return result;
        }

        /// Copy the transaction's flat-stored logs into `self.allocator` in one aligned slab.
        fn copyLogs(self: *Self) ![]const call_result_module.Log {
            return self.cloneLogsTo(self.allocator);
        }

        /// Deep-clone the accumulated flat logs into `allocator` (free with `call_result.freeLogs`).
        pub fn cloneLogsTo(self: *const Self, allocator: std.mem.Allocator) std.mem.Allocator.Error![]call_result_module.Log {
            return call_result_module.cloneLogsFromFlat(
                allocator,
                self.logs.items,
                self.log_topics.items,
                self.log_data.items,
            );
        }

        /// Materialize `[]const Log` views in `call_arena` for callers that need slice views
        /// without deep-copying payload bytes (valid until the next call-arena reset).
        pub fn materializeLogsInCallArena(self: *Self) error{OutOfMemory}![]const call_result_module.Log {
            if (self.logs.items.len == 0) return &.{};
            const out = try self.getCallArenaAllocator().alloc(call_result_module.Log, self.logs.items.len);
            for (0..self.logs.items.len) |i| {
                out[i] = self.logAt(i);
            }
            return out;
        }

        /// Materialize a single accumulated log as a `Log` view backed by `log_topics`/`log_data`.
        pub inline fn logAt(self: *const Self, index: usize) call_result_module.Log {
            const entry = self.logs.items[index];
            const tlen: usize = entry.topics_len;
            const dlen: usize = entry.data_len;
            return .{
                .address = entry.address,
                .topics = if (tlen == 0) &.{} else self.log_topics.items[entry.topics_start .. entry.topics_start + tlen],
                .data = if (dlen == 0) &.{} else self.log_data.items[entry.data_start .. entry.data_start + dlen],
            };
        }

        /// Roll back accumulated logs (and their flat topic/data tails) to `logs_before`.
        inline fn rollbackLogs(self: *Self, logs_before: usize) void {
            if (self.logs.items.len > logs_before) {
                const first = self.logs.items[logs_before];
                self.log_topics.shrinkRetainingCapacity(first.topics_start);
                self.log_data.shrinkRetainingCapacity(first.data_start);
                self.logs.shrinkRetainingCapacity(logs_before);
            }
        }

        const max_retained_log_entries: usize = 8192;
        const max_retained_log_topics: usize = 32768;
        const max_retained_log_data: usize = 1024 * 1024;

        /// Clear accumulated logs between transactions, retaining buffer capacity up to bounded caps.
        inline fn clearLogs(self: *Self) void {
            if (self.logs.capacity == 0) return;
            if (self.logs.items.len != 0) self.logs.clearRetainingCapacity();
            if (self.log_topics.items.len != 0) self.log_topics.clearRetainingCapacity();
            if (self.log_data.items.len != 0) self.log_data.clearRetainingCapacity();
            if (self.logs.capacity > max_retained_log_entries) {
                self.logs.clearAndFree(self.allocator);
            }
            if (self.log_topics.capacity > max_retained_log_topics) {
                self.log_topics.clearAndFree(self.allocator);
            }
            if (self.log_data.capacity > max_retained_log_data) {
                self.log_data.clearAndFree(self.allocator);
            }
        }

        /// True from Spurious Dragon on: EIP-161 deletes touched empty accounts.
        const eip161_active = config.eips.is_eip_active(161);
        /// RIPEMD-160 precompile. Its touch survives a failed nested call (see `revertTouches`).
        const ripemd160_address = primitives.Address.fromU256(3);

        /// Record `address` as touched by the current transaction for EIP-161. The
        /// record belongs to the innermost running call and is dropped again if that
        /// call fails. Recording an account that is not empty, or does not exist, is
        /// harmless: emptiness is decided when the transaction ends.
        pub fn touchForPruning(self: *Self, address: primitives.Address) !void {
            if (comptime !eip161_active) return;
            const touched = self.consensus_touched.items;
            if (touched.len > 0 and touched[touched.len - 1].equals(address)) return;
            try self.consensus_touched.append(self.allocator, address);
        }

        /// Undo the touches recorded since `mark`: the call that made them failed.
        ///
        /// One touch is exempt. In mainnet block 2,675,119 the empty account at 0x03
        /// (RIPEMD-160) was deleted although the call that touched it ran out of gas,
        /// and every client keeps that behavior: a failed nested call still passes a
        /// touch of 0x03 on to its caller (execution-specs `incorporate_child_on_error`).
        /// A failed transaction keeps no touches at all (`process_message_call`).
        fn revertTouches(self: *Self, mark: usize, nested: bool) void {
            if (comptime !eip161_active) return;
            self.tracer.assert(mark <= self.consensus_touched.items.len, "revertTouches: mark beyond the touch log");
            const reverted = self.consensus_touched.items[mark..];
            if (reverted.len == 0) return;
            var keep_ripemd160 = false;
            if (nested) {
                for (reverted) |address| {
                    if (address.equals(ripemd160_address)) {
                        keep_ripemd160 = true;
                        break;
                    }
                }
            }
            self.consensus_touched.shrinkRetainingCapacity(mark);
            // The slot was in use a moment ago, so the capacity is there.
            if (keep_ripemd160) self.consensus_touched.appendAssumeCapacity(ripemd160_address);
        }

        /// EIP-161 state clearing at the end of a transaction: delete every touched
        /// account that is empty (nonce 0, balance 0, no code). An account that was
        /// never touched, or whose touch was reverted, is kept even when empty.
        /// `call` does this itself; a host that drives `inner_call` directly calls
        /// it once the transaction's fee payments are made.
        pub fn pruneTouchedEmptyAccounts(self: *Self) !void {
            if (comptime !eip161_active) return;
            for (self.consensus_touched.items) |address| {
                const account = (try self.database.get_account(address.bytes)) orelse continue;
                if (account.is_empty()) try self.database.delete_account(address.bytes);
            }
            self.consensus_touched.clearRetainingCapacity();
        }

        /// EIP-3607: true when `account` cannot originate a transaction because it
        /// has code. A delegated EOA (EIP-7702) can from Prague on; before Prague the
        /// 23-byte designator is ordinary code. Shared with `tx_runner` so both
        /// transaction entry points apply the same rule.
        pub fn senderHasCode(account: Account) bool {
            if (Account.is_code_hash_present(account.code_hash)) return true;
            if (account.delegated_address == null) return false;
            return comptime !config.eips.is_eip_active(7702);
        }

        /// Apply the transaction's EIP-7702 authorization list (execution-specs
        /// Prague `set_delegation`) and warm every recovered authority. Invalid tuples
        /// are skipped. Returns the refund for authorities that already existed.
        /// The list's intrinsic gas is already part of the transaction's intrinsic cost.
        fn applyAuthorizationList(self: *Self) !u64 {
            const list = self.context.authorization_list;
            if (list.len == 0) return 0;
            var unmetered: i64 = std.math.maxInt(i64);
            var processor = AuthorizationProcessorFor(Db){
                .db = self.database,
                .chain_id = self.block_info.chain_id,
                .gas_remaining = &unmetered,
                .eips = config.eips,
            };
            var applied = try processor.processAuthorizationListWithResults(self.allocator, list);
            defer applied.deinit(self.allocator);
            for (applied.results) |tuple| {
                const authority = tuple.authority orelse continue;
                try self.access_list.pre_warm_addresses(&[_]primitives.Address{authority});
                try self.touchAddress(authority);
            }
            return std.math.cast(u64, applied.refund) orelse error.AuthorizationRefundOutOfRange;
        }

        fn resetTransactionState(self: *Self) void {
            self.tracer.assert(self.depth == 0, "resetTransactionState: call depth not unwound");
            self.tracer.assert(self.frame_stacks.in_use == 0, "resetTransactionState: frame stacks still in use");
            self.depth = 0;
            self.access_list.clearKeepingAddresses(self.keptWarmPrecompiles());
            if (self.journal.entries.items.len != 0 or self.journal.original_storage_dirty or
                self.journal.next_snapshot_id != 0 or self.journal.original_storage.count() != 0)
            {
                self.journal.clear();
            }
            self.gas_refund_counter = 0;
            self.state_gas_reservoir = 0;
            self.state_gas_from_gas_left = 0;
            self.clearLogs();
            if (self.created_contracts.count() != 0) self.created_contracts.clear();
            self.self_destruct.clear();
            if (self.consensus_touched.items.len != 0) self.consensus_touched.clearRetainingCapacity();
            self.database.clear_transient_storage();
            self.current_snapshot_id = 0;
            self.tx_sender_nonce_incremented = false;
            self.frame_memory.trim();
            self.frame_stacks.trim();
            self.call_arena.resetRetainCapacity();
            if (comptime tracing_enabled) {
                self.tracer.instruction_safety.count = 0;
                self.tracer.instruction_count = 0;
                self.tracer.schedule_index = 0;
                self.tracer.simple_instruction_count = 0;
                self.tracer.fused_instruction_count = 0;
            }
        }

        /// The addresses every transaction starts with warm, apart from its own
        /// (EIP-2929): the fork's precompiles and the configured precompile
        /// overrides. Empty before Berlin. They are the first entries of the access
        /// list, in this order, so that they can stay there between transactions.
        const warm_precompiles: []const primitives.Address = blk: {
            // Comparing every override against the list is quadratic in addresses.
            @setEvalBranchQuota(200_000);
            if (!config.eips.is_eip_active(2929)) break :blk &.{};
            var list: []const primitives.Address = &.{};
            const last = precompiles.lastContiguousPrecompile(config.eips.hardfork);
            var index: u16 = 0x01;
            while (index <= last) : (index += 1) {
                const address = primitives.Address.fromU256(index);
                if (isBuiltinPrecompileActive(address)) list = list ++ [_]primitives.Address{address};
            }
            if (config.eips.hardfork.isAtLeast(.OSAKA) and isBuiltinPrecompileActive(precompiles.P256VERIFY_ADDRESS)) {
                list = list ++ [_]primitives.Address{precompiles.P256VERIFY_ADDRESS};
            }
            if (config.enable_precompiles) {
                for (config.precompile_overrides) |override| {
                    var known = false;
                    for (list) |address| known = known or address.equals(override.address);
                    if (!known) list = list ++ [_]primitives.Address{override.address};
                }
            }
            for (config.stateful_precompile_addresses) |candidate| {
                var known = false;
                for (list) |address| known = known or address.equals(candidate);
                if (!known) list = list ++ [_]primitives.Address{candidate};
            }
            const final = list;
            break :blk final;
        };

        /// O(1) static check for EIP-2929 always-warm precompiles when `fast_access_list`
        /// avoids inserting all 18-19 precompile addresses into `access_list.addresses`.
        inline fn isWarmPrecompile(address: primitives.Address) bool {
            if (comptime !config.eips.is_eip_active(2929)) return false;
            const hi = std.mem.readInt(u128, address.bytes[0..16], .big) | @as(u128, std.mem.readInt(u16, address.bytes[16..18], .big));
            if (hi == 0) {
                @branchHint(.unlikely);
                if (isBuiltinPrecompileActive(address)) return true;
            }
            if (comptime config.enable_precompiles and config.precompile_overrides.len > 0) {
                inline for (config.precompile_overrides) |override| {
                    if (address.equals(override.address)) return true;
                }
            }
            inline for (config.stateful_precompile_addresses) |candidate| {
                if (address.equals(candidate)) return true;
            }
            return false;
        }

        /// Number of leading access-list addresses that are exactly
        /// `warm_precompiles`: all of them, or none. The access list is a public
        /// field, so this is read from its content each time, not remembered.
        fn keptWarmPrecompiles(self: *const Self) usize {
            if (comptime fast_access_list) return 0;
            const keys = self.access_list.addresses.keys();
            if (warm_precompiles.len == 0 or keys.len < warm_precompiles.len) return 0;
            if (!std.mem.eql(
                u8,
                std.mem.sliceAsBytes(warm_precompiles),
                std.mem.sliceAsBytes(keys[0..warm_precompiles.len]),
            )) return 0;
            return warm_precompiles.len;
        }

        /// Warm `warm_precompiles`. A transaction that finds them kept from the one
        /// before (`AccessList.clearKeepingAddresses`) inserts nothing.
        pub fn warmPrecompiles(self: *Self) !void {
            if (comptime fast_access_list) return;
            if (self.keptWarmPrecompiles() == warm_precompiles.len) return;
            try self.access_list.pre_warm_addresses(warm_precompiles);
        }

        pub inline fn prewarmTransactionFast(
            self: *Self,
            from: primitives.Address,
            to: ?primitives.Address,
            coinbase: primitives.Address,
        ) bool {
            if (comptime fast_access_list) {
                if (!self.access_list.inline_state.spilled and
                    self.access_list.inline_state.len == 0)
                {
                    var count: u8 = 1;
                    self.access_list.inline_state.addrs[0] = from;
                    if (to) |target| {
                        if (!target.equals(from)) {
                            self.access_list.inline_state.addrs[count] = target;
                            count += 1;
                        }
                        self.access_list.last_warm_addr = target;
                        self.access_list.last_warm_index = 0;
                    } else {
                        self.access_list.last_warm_addr = from;
                        self.access_list.last_warm_index = 0;
                    }
                    if (comptime config.eips.is_eip_active(3651)) {
                        if (!coinbase.equals(from) and (to == null or !coinbase.equals(to.?))) {
                            self.access_list.inline_state.addrs[count] = coinbase;
                            count += 1;
                        }
                    }
                    self.access_list.inline_state.len = count;
                    return true;
                }
            }
            return false;
        }

        inline fn prewarmTransactionAccessList(self: *Self, params: CallParams) ?CallResult {
            if (self.context.access_list.len == 0 and
                self.prewarmTransactionFast(self.origin, params.get_to(), self.block_info.coinbase))
            {
                return null;
            }
            return self.prewarmTransactionAccessListSlow(params);
        }

        noinline fn prewarmTransactionAccessListSlow(self: *Self, params: CallParams) ?CallResult {
            self.warmPrecompiles() catch |err| {
                @branchHint(.cold);
                log.warn("Failed to pre-warm precompile: {s}", .{@errorName(err)});
                return self.hostFailureResult(err);
            };
            config.eips.pre_warm_transaction_addresses(
                &self.access_list,
                self.origin,
                params.get_to(),
                self.block_info.coinbase,
            ) catch |err| {
                @branchHint(.cold);
                log.warn("Failed to pre-warm addresses: {s}", .{@errorName(err)});
                return self.hostFailureResult(err);
            };
            // EIP-2930: every address and storage key of the access list starts warm.
            for (self.context.access_list) |entry| {
                self.access_list.pre_warm_addresses(&[_]primitives.Address{entry.address}) catch |err| {
                    @branchHint(.cold);
                    log.warn("Failed to pre-warm an access list address: {s}", .{@errorName(err)});
                    return self.hostFailureResult(err);
                };
                for (entry.storage_keys) |key| {
                    _ = self.access_list.access_storage_slot(entry.address, key) catch |err| {
                        @branchHint(.cold);
                        log.warn("Failed to pre-warm an access list storage key: {s}", .{@errorName(err)});
                        return self.hostFailureResult(err);
                    };
                }
            }

            return null;
        }

        const TxPreflight = struct {
            execution_gas_limit: u64,
            floor_gas_cost: u64,
            charged: u256,
            tx_snapshot_depth: usize,
            tx_snapshot: u64,
            tx_snapshot_opened: bool,
        };

        const PreflightOutcome = union(enum) {
            ready: TxPreflight,
            early_exit: CallResult,
        };

        fn validateAndChargeTransaction(self: *Self, params: CallParams, gas_limit: u64) PreflightOutcome {
            const input = params.getInput();
            const is_create = params.isCreate();
            const intrinsic_gas_cost = config.eips.tx_intrinsic_base_gas(
                params.getCaller(),
                params.get_to(),
                params.getValue(),
            );
            var calldata_gas_cost: u64 = 0;
            var floor_gas_cost: u64 = config.eips.tx_floor_gas_cost(
                params.getCaller(),
                params.get_to(),
                params.getValue(),
                0,
            );
            if (input.len != 0) {
                const calldata_tokens = config.eips.tokens_in_calldata(input);
                calldata_gas_cost = config.eips.calldata_gas_cost(calldata_tokens, is_create, input.len);
                floor_gas_cost = config.eips.tx_floor_gas_cost(
                    params.getCaller(),
                    params.get_to(),
                    params.getValue(),
                    calldata_tokens,
                );
            }
            const access_list = self.context.access_list;
            const authorization_list = self.context.authorization_list;
            var access_list_keys: usize = 0;
            for (access_list) |entry| access_list_keys +|= entry.storage_keys.len;
            // 2,400 per access list address, 1,900 per storage key (EIP-2930) and
            // 25,000 per authorization tuple (EIP-7702). The sums saturate: a
            // saturated cost is above every gas limit.
            const list_gas_cost: u64 = if (access_list.len == 0 and authorization_list.len == 0)
                0
            else
                config.eips.access_list_gas_cost(access_list.len, access_list_keys) +|
                    config.eips.authorization_list_gas_cost(authorization_list.len);
            const initial_gas_cost = intrinsic_gas_cost +| calldata_gas_cost +| list_gas_cost;

            if (gas_limit < initial_gas_cost) {
                @branchHint(.cold);
                return .{ .early_exit = self.rejectTransaction("gas limit is below the intrinsic gas cost") };
            }
            if (comptime !config.disable_gas_checks) {
                if (gas_limit < floor_gas_cost) {
                    @branchHint(.cold);
                    return .{ .early_exit = self.rejectTransaction("gas limit is below the EIP-7623 calldata floor") };
                }
                config.eips.validate_transaction_gas_limit(gas_limit) catch |err| {
                    @branchHint(.cold);
                    log.debug("Transaction gas limit refused: {s}", .{@errorName(err)});
                    return .{
                        .early_exit = self.rejectTransaction("gas limit exceeds the EIP-7825 transaction gas cap"),
                    };
                };
            }
            const split = config.eips.eip_8037_split_gas(gas_limit, initial_gas_cost);
            const execution_gas_limit = split.exec_gas;
            self.state_gas_reservoir = split.reservoir;
            self.state_gas_from_gas_left = 0;

            // EIP-1559: a transaction that states its fee caps must be able to pay the
            // base fee, and cannot tip more than its cap. A transaction without caps
            // (legacy, EIP-2930) is priced by its gas price, which from London must
            // cover the base fee as well: the base fee is burned, so a lower price
            // cannot be paid. Only a simulation may opt out, and only explicitly.
            if (comptime !config.disable_gas_checks) {
                if (self.context.max_fee_per_gas) |max_fee_per_gas| {
                    config.eips.validate_fee_caps(
                        self.block_info.base_fee,
                        max_fee_per_gas,
                        self.context.max_priority_fee_per_gas,
                    ) catch |err| switch (err) {
                        error.MaxFeeBelowBaseFee => return .{
                            .early_exit = self.rejectTransaction("max fee per gas is below the block base fee (EIP-1559)"),
                        },
                        error.PriorityFeeAboveMaxFee => return .{
                            .early_exit = self.rejectTransaction("max priority fee per gas exceeds max fee per gas (EIP-1559)"),
                        },
                    };
                } else if (!self.context.allow_gas_price_below_base_fee) {
                    config.eips.validate_gas_price(self.block_info.base_fee, self.gas_price) catch |err| switch (err) {
                        error.GasPriceBelowBaseFee => return .{
                            .early_exit = self.rejectTransaction("gas price is below the block base fee (EIP-1559)"),
                        },
                    };
                }
            }

            const blob_versioned_hashes = self.context.blob_versioned_hashes;
            const blob_count = if (self.context.is_blob_transaction) blob_versioned_hashes.len else 0;
            config.eips.validate_blob_gas(
                self.context.is_blob_transaction,
                blob_versioned_hashes,
                self.context.max_fee_per_blob_gas,
                self.block_info.blob_base_fee,
                params.get_to(),
            ) catch |err| {
                @branchHint(.cold);
                log.debug("Blob transaction validation failed: {s}", .{@errorName(err)});
                return .{ .early_exit = self.rejectTransaction("blob transaction fields are invalid (EIP-4844)") };
            };

            return self.chargeOriginUpfront(params, gas_limit, execution_gas_limit, floor_gas_cost, blob_count);
        }

        fn chargeOriginUpfront(
            self: *Self,
            params: CallParams,
            gas_limit: u64,
            execution_gas_limit: u64,
            floor_gas_cost: u64,
            blob_count: usize,
        ) PreflightOutcome {
            // EIP-4844: `blob_gas * max_fee_per_blob_gas` is what the sender must be
            // able to afford. A product that overflows 256 bits is unpayable, so the
            // transaction is invalid.
            const max_blob_gas_cost: u256 = if (blob_count == 0) 0 else config.eips.max_blob_gas_cost(
                self.context.max_fee_per_blob_gas,
                blob_count,
            ) orelse return .{
                .early_exit = self.rejectTransaction("blob gas times max fee per blob gas overflows (EIP-4844)"),
            };
            const blob_gas_cost: u256 = if (blob_count == 0) 0 else config.eips.blob_gas_cost(
                self.block_info.blob_base_fee,
                blob_count,
            ) orelse return .{
                .early_exit = self.rejectTransaction("blob gas times blob base fee overflows (EIP-4844)"),
            };
            const gas_cost = @mulWithOverflow(@as(u256, gas_limit), self.gas_price);
            const upfront_cost = @addWithOverflow(gas_cost[0], blob_gas_cost);
            if (gas_cost[1] != 0 or upfront_cost[1] != 0) {
                @branchHint(.cold);
                return .{ .early_exit = self.rejectTransaction("gas limit times gas price overflows") };
            }

            const origin_before = self.database.get_account(self.origin.bytes) catch |err| {
                @branchHint(.cold);
                log.warn("Failed to read origin account for upfront balance check: {s}", .{@errorName(err)});
                return .{ .early_exit = self.hostFailureResult(err) };
            } orelse Account.zero();

            if (!config.disable_balance_checks) {
                const gas_fee_cap = self.context.max_fee_per_gas orelse self.gas_price;
                const max_exec = @mulWithOverflow(@as(u256, gas_limit), gas_fee_cap);
                if (max_exec[1] != 0) {
                    return .{
                        .early_exit = self.rejectTransaction("gas limit times max fee per gas overflows"),
                    };
                }
                const exec_val = @addWithOverflow(max_exec[0], params.getValue());
                if (exec_val[1] != 0) {
                    return .{ .early_exit = self.rejectTransaction("gas cost plus value overflows") };
                }
                const required = @addWithOverflow(exec_val[0], max_blob_gas_cost);
                if (required[1] != 0 or origin_before.balance < required[0]) {
                    return .{
                        .early_exit = self.rejectTransaction(
                            "sender balance is below gas limit times max fee per gas plus value",
                        ),
                    };
                }
                if (origin_before.balance < upfront_cost[0]) {
                    return .{ .early_exit = self.rejectTransaction("sender balance is below the up-front gas cost") };
                }
            }
            if (origin_before.nonce == std.math.maxInt(u64)) {
                @branchHint(.cold);
                return .{ .early_exit = self.rejectTransaction("sender nonce is at the EIP-2681 limit") };
            }
            // A transaction is valid only at the sender's current nonce. A context
            // without a nonce is a caller that does not track nonces.
            if (self.context.tx_nonce) |tx_nonce| {
                if (tx_nonce < origin_before.nonce) {
                    return .{
                        .early_exit = self.rejectTransaction("transaction nonce is below the sender nonce"),
                    };
                }
                if (tx_nonce > origin_before.nonce) {
                    return .{
                        .early_exit = self.rejectTransaction("transaction nonce is above the sender nonce"),
                    };
                }
            }
            // EIP-3607: an account with code cannot originate a transaction.
            if (senderHasCode(origin_before)) {
                return .{ .early_exit = self.rejectTransaction("sender has code (EIP-3607)") };
            }

            const tx_snapshot_depth = self.database.snapshot_depth();
            // In an outermost `simulate()` call with no open snapshots, `discard_ephemeral_view`
            // drops the entire overlay on every exit path, so skipping the transaction-level
            // snapshot avoids recording an AccountUndo entry for the origin nonce/gas update.
            const skip_tx_snapshot = self.simulation_return != null and tx_snapshot_depth == 0 and
                (if (comptime @hasDecl(Db, "ephemeral_view_depth")) self.database.ephemeral_view_depth() == 1 else false);
            const tx_snapshot: u64 = if (skip_tx_snapshot) 0 else self.database.create_snapshot() catch |err| {
                @branchHint(.cold);
                log.warn("Failed to open the transaction snapshot: {s}", .{@errorName(err)});
                return .{ .early_exit = self.hostFailureResult(err) };
            };

            const charged: u256 = if (config.disable_balance_checks) @min(origin_before.balance, upfront_cost[0]) else upfront_cost[0];
            if (comptime @hasDecl(Db, "debit_and_bump_nonce")) {
                self.database.debit_and_bump_nonce(self.origin.bytes, charged, origin_before.nonce + 1) catch |err| {
                    @branchHint(.cold);
                    log.warn("Failed to buy gas for the transaction: {s}", .{@errorName(err)});
                    return .{ .early_exit = self.abortTransaction(tx_snapshot_depth, err) };
                };
            } else {
                var origin_account = origin_before;
                origin_account.nonce += 1;
                origin_account.balance -= charged;
                self.database.set_account(self.origin.bytes, origin_account) catch |err| {
                    @branchHint(.cold);
                    log.warn("Failed to buy gas for the transaction: {s}", .{@errorName(err)});
                    return .{ .early_exit = self.abortTransaction(tx_snapshot_depth, err) };
                };
            }
            self.tx_sender_nonce_incremented = true;

            // EIP-7702: apply the authorization list after the sender nonce increment
            // (a self-sponsored tuple sees the new nonce) and before execution. Its
            // changes are part of the transaction even when the call reverts, and its
            // refund counts whatever the outcome: it is in the counter before the
            // call starts, where a failing call's rollback leaves it.
            self.gas_refund_counter = self.applyAuthorizationList() catch |err| {
                @branchHint(.cold);
                log.warn("Failed to apply the authorization list: {s}", .{@errorName(err)});
                return .{ .early_exit = self.abortTransaction(tx_snapshot_depth, err) };
            };

            return .{ .ready = .{
                .execution_gas_limit = execution_gas_limit,
                .floor_gas_cost = floor_gas_cost,
                .charged = charged,
                .tx_snapshot_depth = tx_snapshot_depth,
                .tx_snapshot = tx_snapshot,
                .tx_snapshot_opened = !skip_tx_snapshot,
            } };
        }

        fn settleTransactionFees(self: *Self, result: *CallResult, gas_limit: u64, preflight: TxPreflight) ?CallResult {
            // EIP-8037: return unused state-gas reservoir to transaction gas_left before refund capping.
            if (comptime eip8037_active) {
                result.gas_left = @min(gas_limit, result.gas_left +| self.state_gas_reservoir);
                self.state_gas_reservoir = 0;
                self.state_gas_from_gas_left = 0;
            }
            // Apply the refund counter under the EIP-3529 cap. A call that failed left
            // only what the counter held before it started: the EIP-7702 authorization
            // refund, or nothing.
            result.gas_left = config.eips.eip_3529_apply_gas_refund(
                gas_limit,
                result.gas_left,
                self.gas_refund_counter,
            );
            self.gas_refund_counter = 0;
            var gas_consumed = gas_limit - result.gas_left;
            if (gas_consumed < preflight.floor_gas_cost) {
                gas_consumed = preflight.floor_gas_cost;
                if (comptime !config.disable_gas_checks) {
                    result.gas_left = gas_limit - preflight.floor_gas_cost;
                }
            }

            const unused_gas: u256 = gas_limit -| gas_consumed;
            const refund: u256 = @min(unused_gas * self.gas_price, preflight.charged);
            if (refund > 0) {
                if (comptime @hasDecl(Db, "credit_balance")) {
                    const credited = self.database.credit_balance(self.origin.bytes, refund) catch |err| {
                        @branchHint(.cold);
                        result.deinit(self.allocator);
                        return self.abortTransaction(preflight.tx_snapshot_depth, err);
                    };
                    if (!credited) {
                        @branchHint(.cold);
                        result.deinit(self.allocator);
                        return self.abortTransaction(preflight.tx_snapshot_depth, error.BalanceOverflow);
                    }
                } else {
                    var origin_account = self.database.get_account(self.origin.bytes) catch |err| {
                        @branchHint(.cold);
                        result.deinit(self.allocator);
                        return self.abortTransaction(preflight.tx_snapshot_depth, err);
                    } orelse Account.zero();
                    const refunded = @addWithOverflow(origin_account.balance, refund);
                    if (refunded[1] != 0) {
                        @branchHint(.cold);
                        result.deinit(self.allocator);
                        return self.abortTransaction(preflight.tx_snapshot_depth, error.BalanceOverflow);
                    }
                    origin_account.balance = refunded[0];
                    self.database.set_account(self.origin.bytes, origin_account) catch |err| {
                        @branchHint(.cold);
                        result.deinit(self.allocator);
                        return self.abortTransaction(preflight.tx_snapshot_depth, err);
                    };
                }
            }

            const reward_per_gas: u256 = if (config.eips.eip_1559_is_enabled())
                self.gas_price -| self.block_info.base_fee
            else
                self.gas_price;
            const coinbase_reward = reward_per_gas * @as(u256, gas_consumed);
            // Before EIP-161 the fee payment creates the coinbase account even when it
            // pays nothing (execution-specs frontier `process_transaction`). From
            // Spurious Dragon a zero payment writes nothing, and the coinbase is
            // touched instead: it is deleted below if it is empty.
            if (coinbase_reward > 0 or comptime !eip161_active) {
                if (comptime @hasDecl(Db, "credit_balance")) {
                    const credited = self.database.credit_balance(self.block_info.coinbase.bytes, coinbase_reward) catch |err| {
                        @branchHint(.cold);
                        result.deinit(self.allocator);
                        return self.abortTransaction(preflight.tx_snapshot_depth, err);
                    };
                    if (!credited) {
                        @branchHint(.cold);
                        result.deinit(self.allocator);
                        return self.abortTransaction(preflight.tx_snapshot_depth, error.BalanceOverflow);
                    }
                } else {
                    var coinbase = self.database.get_account(self.block_info.coinbase.bytes) catch |err| {
                        @branchHint(.cold);
                        result.deinit(self.allocator);
                        return self.abortTransaction(preflight.tx_snapshot_depth, err);
                    } orelse Account.zero();
                    const rewarded = @addWithOverflow(coinbase.balance, coinbase_reward);
                    if (rewarded[1] != 0) {
                        @branchHint(.cold);
                        result.deinit(self.allocator);
                        return self.abortTransaction(preflight.tx_snapshot_depth, error.BalanceOverflow);
                    }
                    coinbase.balance = rewarded[0];
                    self.database.set_account(self.block_info.coinbase.bytes, coinbase) catch |err| {
                        @branchHint(.cold);
                        result.deinit(self.allocator);
                        return self.abortTransaction(preflight.tx_snapshot_depth, err);
                    };
                }
                // The fee recipient changed state, so the state dump must list it.
                self.touchAddress(self.block_info.coinbase) catch |err| {
                    @branchHint(.cold);
                    result.deinit(self.allocator);
                    return self.abortTransaction(preflight.tx_snapshot_depth, err);
                };
            }

            if (result.success) {
                self.finalizeDestructions() catch |err| {
                    @branchHint(.cold);
                    log.warn("Failed to finalize selfdestructions: {s}", .{@errorName(err)});
                    result.deinit(self.allocator);
                    return self.abortTransaction(preflight.tx_snapshot_depth, err);
                };
            }
            // EIP-161: the coinbase is touched by every transaction, and every touched
            // account that is empty now is deleted (`destroy_touched_empty_accounts`).
            // A positive reward leaves coinbase non-empty; a zero reward is checked
            // directly without appending to `consensus_touched`.
            if (comptime eip161_active) {
                if (coinbase_reward == 0) {
                    const cb = self.database.get_account(self.block_info.coinbase.bytes) catch |err| {
                        @branchHint(.cold);
                        result.deinit(self.allocator);
                        return self.abortTransaction(preflight.tx_snapshot_depth, err);
                    };
                    if (cb) |acc| {
                        if (acc.is_empty()) {
                            self.database.delete_account(self.block_info.coinbase.bytes) catch |err| {
                                @branchHint(.cold);
                                result.deinit(self.allocator);
                                return self.abortTransaction(preflight.tx_snapshot_depth, err);
                            };
                        }
                    }
                }
                if (self.consensus_touched.items.len > 0) {
                    self.pruneTouchedEmptyAccounts() catch |err| {
                        @branchHint(.cold);
                        log.warn("Failed to delete touched empty accounts: {s}", .{@errorName(err)});
                        result.deinit(self.allocator);
                        return self.abortTransaction(preflight.tx_snapshot_depth, err);
                    };
                }
            }
            return null;
        }

        fn finalizeTransactionResult(self: *Self, result: *CallResult, preflight: TxPreflight) ?CallResult {
            self.tracer.assert(self.depth == 0, "finalizeTransactionResult: call depth not unwound");
            self.tracer.assert(self.frame_stacks.in_use == 0, "finalizeTransactionResult: frame stacks still in use");
            if (self.logs.items.len > 0) {
                const owned_logs = self.copyLogs() catch |err| {
                    @branchHint(.cold);
                    result.deinit(self.allocator);
                    return self.abortTransaction(preflight.tx_snapshot_depth, err);
                };
                call_result_module.freeLogs(self.allocator, result.logs);
                result.logs = owned_logs;
            }
            if (self.self_destruct.count() > 0) {
                const records = self.self_destruct.toOwnedSlice(self.allocator) catch |err| {
                    @branchHint(.cold);
                    result.deinit(self.allocator);
                    return self.abortTransaction(preflight.tx_snapshot_depth, err);
                };
                self.allocator.free(result.selfdestructs);
                result.selfdestructs = records;
            }

            if (comptime state_dump_enabled) {
                const accessed_addresses = self.allocator.dupe(
                    primitives.Address,
                    self.access_list.addresses.keys(),
                ) catch |err| {
                    @branchHint(.cold);
                    result.deinit(self.allocator);
                    return self.abortTransaction(preflight.tx_snapshot_depth, err);
                };
                self.allocator.free(result.accessed_addresses);
                result.accessed_addresses = accessed_addresses;

                const storage_keys = self.access_list.storage_slots.keys();
                const storage_access = self.allocator.alloc(
                    call_result_module.StorageAccess,
                    storage_keys.len,
                ) catch |err| {
                    @branchHint(.cold);
                    result.deinit(self.allocator);
                    return self.abortTransaction(preflight.tx_snapshot_depth, err);
                };
                for (storage_keys, 0..) |key, i| {
                    storage_access[i] = .{ .address = key.address, .slot = key.slot };
                }
                self.allocator.free(result.accessed_storage);
                result.accessed_storage = storage_access;
            }

            if (preflight.tx_snapshot_opened) {
                self.database.commit_snapshot(preflight.tx_snapshot) catch |err| {
                    @branchHint(.cold);
                    result.deinit(self.allocator);
                    return self.abortTransaction(preflight.tx_snapshot_depth, err);
                };
            }
            return null;
        }

        /// Run a top-level inner message (used by `tx_runner`) with native-stack
        /// root stack buffers and stack-overflow guard installed, matching `call()`.
        noinline fn runInnerWithRootsImpl(self: *Self, params: CallParams) CallResult {
            var root_stack0: [Frame.Stack.buffer_len]Frame.WordType align(64) = undefined;
            var root_stack1: [Frame.Stack.buffer_len]Frame.WordType align(64) = undefined;
            const prev_roots = self.frame_stacks.roots;
            self.frame_stacks.roots = .{ &root_stack0, &root_stack1 };
            defer self.frame_stacks.roots = prev_roots;
            return self.inner_call(params);
        }

        /// Execute `inner_call` with root frame stacks on the native stack and the same
        /// native-stack guard as `call`: runs directly on the caller's stack when its
        /// bounds are known and it has at least `inline_stack_minimum` free (spilling
        /// deep nested calls to the reusable large-stack worker), or moves to the
        /// large-stack worker immediately when stack bounds are unknown or too small.
        pub fn runInnerWithRoots(self: *Self, params: CallParams) CallResult {
            if (self.native_stack_limit != 0) {
                return self.runInnerWithRootsImpl(params);
            }
            if (comptime native_stack.supported) {
                if (native_stack.lowAddress()) |low| {
                    const here = @frameAddress();
                    if (here > low and here - low >= inline_stack_minimum) {
                        self.native_stack_limit = low + native_stack_reserve;
                        defer self.native_stack_limit = 0;
                        return self.runInnerWithRootsImpl(params);
                    }
                }
            }
            if (comptime !threads_available) {
                return self.runInnerWithRootsImpl(params);
            }
            const Job = struct {
                evm: *Self,
                params: CallParams,
                result: CallResult,
                fn run(context: *anyopaque) void {
                    const job: *@This() = @ptrCast(@alignCast(context));
                    job.result = job.evm.runInnerWithRootsImpl(job.params);
                }
            };
            var job = Job{ .evm = self, .params = params, .result = CallResult.failed(0) };
            self.runOnLargeStack(&job, Job.run) catch |err| {
                log.warn("Cannot run inner call on a large stack: {s}", .{@errorName(err)});
                self.failHost(err);
                return CallResult.failed(0);
            };
            return job.result;
        }

        fn callImpl(self: *Self, params: CallParams) CallResult {
            self.tracer.assert(self.depth == 0, "call() should only be called at top level");
            var root_stack0: [Frame.Stack.buffer_len]Frame.WordType align(64) = undefined;
            var root_stack1: [Frame.Stack.buffer_len]Frame.WordType align(64) = undefined;
            const prev_roots = self.frame_stacks.roots;
            self.frame_stacks.roots = .{ &root_stack0, &root_stack1 };
            defer self.frame_stacks.roots = prev_roots;
            if (comptime tracing_enabled) {
                self.call_arena.tracer = @as(*anyopaque, @ptrCast(&self.tracer));
            }
            defer if (comptime tracing_enabled) {
                self.call_arena.tracer = null;
            };
            // A trace belongs to the transaction that produced it and stays readable
            // (records, `isTruncated`) until the next transaction starts.
            if (comptime tracing_enabled) {
                self.tracer.clearSteps();
            }

            const gas_limit = params.getGas();
            if (gas_limit > max_frame_gas) {
                @branchHint(.cold);
                log.warn(
                    "Call gas {d} exceeds the configured frame gas capacity {d} (raise EvmConfig.block_gas_limit)",
                    .{ gas_limit, max_frame_gas },
                );
                return self.rejectTransaction("gas limit exceeds the configured frame gas capacity");
            }

            if (comptime tracing_enabled) {
                const to_address = params.get_to() orelse primitives.ZERO_ADDRESS;
                const value = switch (params) {
                    .call => |p| p.value,
                    .callcode => |p| p.value,
                    .delegatecall => 0,
                    .staticcall => 0,
                    .create => |p| p.value,
                    .create2 => |p| p.value,
                };
                self.tracer.onCallStart(@tagName(params), @as(i64, @intCast(gas_limit)), to_address, value);
            }

            if (comptime state_dump_enabled) {
                const to_address = params.get_to() orelse primitives.ZERO_ADDRESS;
                self.touchAddress(self.origin) catch |err| {
                    @branchHint(.cold);
                    return self.hostFailureResult(err);
                };
                if (!to_address.equals(primitives.ZERO_ADDRESS)) {
                    self.touchAddress(to_address) catch |err| {
                        @branchHint(.cold);
                        return self.hostFailureResult(err);
                    };
                }
            }

            params.validateFor(config.eips.hardfork, config.max_initcode_size) catch |err| {
                @branchHint(.cold);
                return switch (err) {
                    error.GasZeroError => self.rejectTransaction("gas limit is zero"),
                    error.InvalidInitCodeSize => self.rejectTransaction("init code exceeds the EIP-3860 size limit"),
                    error.InvalidCreateValue => self.rejectTransaction("creation value is invalid"),
                    error.InvalidStaticCallValue => self.rejectTransaction("a static call cannot carry value"),
                };
            };

            // EIP-2930 and EIP-7702 transaction fields exist only from their forks on.
            // Using one earlier makes the transaction invalid, whatever it would do.
            if (self.context.access_list.len != 0 and comptime !config.eips.is_eip_active(2930)) {
                return self.rejectTransaction("access lists are not available before Berlin (EIP-2930)");
            }
            if (self.context.is_set_code_transaction or self.context.authorization_list.len != 0) {
                if (comptime !config.eips.is_eip_active(7702)) {
                    return self.rejectTransaction("authorization lists are not available before Prague (EIP-7702)");
                }
                if (params.isCreate() or params.get_to() == null) {
                    return self.rejectTransaction("a set-code transaction cannot create a contract (EIP-7702)");
                }
                if (self.context.authorization_list.len == 0) {
                    return self.rejectTransaction("a set-code transaction needs at least one authorization (EIP-7702)");
                }
            }

            defer self.resetTransactionState();

            if (self.prewarmTransactionAccessList(params)) |early| return early;
            const preflight = switch (self.validateAndChargeTransaction(params, gas_limit)) {
                .ready => |p| p,
                .early_exit => |early| return early,
            };

            var modified_params = params;
            modified_params.setGas(preflight.execution_gas_limit);

            var arena_result = message: {
                const target_has_hot_code = if (comptime Db == @import("storage/database.zig").Database)
                    (if (modified_params.get_to()) |to| self.database.cachedCode(to.bytes) != null else false)
                else
                    false;
                if (modified_params == .call and self.context.authorization_list.len == 0 and self.context.access_list.len == 0) {
                    const p = modified_params.call;
                    if (p.input.len == 0 and !target_has_hot_code) {
                        if (self.plainTransfer(p.caller, p.to, p.value, p.gas) catch |err| {
                            return self.abortTransaction(preflight.tx_snapshot_depth, err);
                        }) |result| {
                            self.clear_return_data();
                            break :message result;
                        }
                    }
                    if (p.value == 0) {
                        const hi = std.mem.readInt(u128, p.to.bytes[0..16], .big) | @as(u128, std.mem.readInt(u16, p.to.bytes[16..18], .big));
                        if (hi == 0) {
                            if (self.directPrecompileCall(p.to, p.input, p.gas) catch |err| {
                                return self.abortTransaction(preflight.tx_snapshot_depth, err);
                            }) |result| {
                                break :message result;
                            }
                        }
                    }
                }
                // EIP-7702: the delegate of a delegated transaction target starts warm.
                if (!target_has_hot_code) {
                    self.warmDelegatedTarget(params.get_to()) catch |err| {
                        @branchHint(.cold);
                        log.warn("Failed to pre-warm the delegate of the target: {s}", .{@errorName(err)});
                        return self.abortTransaction(preflight.tx_snapshot_depth, err);
                    };
                }
                break :message self.inner_call(modified_params);
            };
            var trace = arena_result.trace;
            arena_result.trace = null;
            defer if (trace) |*unclaimed| unclaimed.deinit();
            if (self.host_failure) |err| {
                @branchHint(.cold);
                log.warn("Transaction aborted by a host failure: {s}", .{@errorName(err)});
                return self.abortTransaction(preflight.tx_snapshot_depth, err);
            }

            var result: CallResult = if (arena_result.logs.len == 0 and
                arena_result.selfdestructs.len == 0 and
                arena_result.accessed_addresses.len == 0 and
                arena_result.accessed_storage.len == 0 and
                arena_result.error_info == null)
            owned: {
                var out = arena_result;
                out.output = if (arena_result.output.len == 0) &.{} else self.allocator.dupe(u8, arena_result.output) catch |err| {
                    @branchHint(.cold);
                    return self.abortTransaction(preflight.tx_snapshot_depth, err);
                };
                break :owned out;
            } else arena_result.toOwnedResult(self.allocator) catch |err| {
                @branchHint(.cold);
                return self.abortTransaction(preflight.tx_snapshot_depth, err);
            };
            result.trace = trace;
            trace = null;

            if (comptime tracing_enabled) {
                self.tracer.onCallComplete(result.success, @as(i64, @intCast(result.gas_left)), result.output.len);
            }
            if (self.settleTransactionFees(&result, gas_limit, preflight)) |aborted| return aborted;
            if (self.finalizeTransactionResult(&result, preflight)) |aborted| return aborted;
            return result;
        }

        inline fn dispatchInnerCall(self: *Self, params: CallParams, execution_gas: u64) CallResult {
            const state_ckpt = self.checkpointStateGas();
            var result: CallResult = switch (params) {
                .call => |p| blk: {
                    @branchHint(.likely);
                    break :blk self.executeCall(.{
                        .caller = p.caller,
                        .to = p.to,
                        .value = p.value,
                        .input = p.input,
                        .gas = execution_gas,
                    }) catch |err| {
                        self.noteHostFailure(err);
                        break :blk CallResult.failed(0);
                    };
                },
                .staticcall => |p| blk: {
                    @branchHint(.likely);
                    break :blk self.executeStaticcall(.{
                        .caller = p.caller,
                        .to = p.to,
                        .input = p.input,
                        .gas = execution_gas,
                    }) catch |err| {
                        self.noteHostFailure(err);
                        break :blk CallResult.failed(0);
                    };
                },
                .delegatecall => |p| blk: {
                    break :blk self.executeDelegatecall(.{
                        .caller = p.caller,
                        .context_address = p.context_address orelse p.caller,
                        .to = p.to,
                        .input = p.input,
                        .gas = execution_gas,
                    }) catch |err| {
                        self.noteHostFailure(err);
                        break :blk CallResult.failed(0);
                    };
                },
                .create => |p| blk: {
                    break :blk self.executeCreate(.{
                        .caller = p.caller,
                        .value = p.value,
                        .init_code = p.init_code,
                        .gas = execution_gas,
                    }) catch |err| {
                        self.noteHostFailure(err);
                        break :blk CallResult.failed(0);
                    };
                },
                .create2 => |p| blk: {
                    break :blk self.executeCreate2(.{
                        .caller = p.caller,
                        .value = p.value,
                        .init_code = p.init_code,
                        .salt = p.salt,
                        .gas = execution_gas,
                    }) catch |err| {
                        self.noteHostFailure(err);
                        break :blk CallResult.failed(0);
                    };
                },
                .callcode => |p| blk: {
                    @branchHint(.cold);
                    break :blk self.executeCallcode(.{
                        .caller = p.caller,
                        .to = p.to,
                        .value = p.value,
                        .input = p.input,
                        .gas = execution_gas,
                    }) catch |err| {
                        self.noteHostFailure(err);
                        break :blk CallResult.failed(0);
                    };
                },
            };
            if (!result.success) {
                self.restoreStateGasOnRevert(state_ckpt, &result.gas_left, result.reverted);
            }
            return result;
        }

        // ====================================================================
        // Nested Calls & Contract Creation
        // ====================================================================

        /// Execute a nested EVM call - used for calls from within the EVM.
        pub fn inner_call(self: *Self, params: CallParams) CallResult {
            @branchHint(.likely);
            if (self.native_stack_limit != 0 and @frameAddress() < self.native_stack_limit) {
                @branchHint(.cold);
                return self.innerCallOnLargeStack(params);
            }
            const execution_gas = params.getGas();
            if (self.host_failure != null) {
                @branchHint(.cold);
                return CallResult.failed(0);
            }
            if (comptime @hasDecl(Db, "evmc_call")) {
                if (self.database.hasHost()) return self.evmcInnerCall(params);
            }
            if (!params.isCreate() and self.depth > config.max_call_depth) return CallResult.failed(execution_gas);

            const readonly = self.canSkipStaticSnapshot() and switch (params) {
                .staticcall => true,
                .call => |p| p.value == 0 and self.is_static_context(),
                .callcode => |p| p.value == 0 and self.is_static_context(),
                .delegatecall => self.is_static_context(),
                else => false,
            };
            if (readonly) return self.innerReadonly(params);
            const refund_before = self.gas_refund_counter;
            const logs_before = self.logs.items.len;
            const access_mark = self.access_list.checkpoint();
            const destructions_mark = self.self_destruct.checkpoint();
            const created_mark = self.created_contracts.checkpoint();
            // EIP-161: message calls record their target inside executeCall (after
            // balance checks) and executeStaticcall, sitting above touched_mark so
            // failed frames drop their touches (subject to the RIPEMD160 nested-call
            // exception in revertTouches).
            const touched_mark = self.consensus_touched.items.len;
            const journal_mark = self.journal.next_snapshot_id;
            const database_depth = self.database.snapshot_depth();
            const stateful_mark = self.statefulSnapshot() catch |err| {
                @branchHint(.cold);
                self.failHost(err);
                return CallResult.failed(0);
            };

            if (comptime config.InspectorType != void) {
                if (self.inspector) |insp| {
                    if (comptime @hasDecl(config.InspectorType, "onCallEnter")) {
                        insp.onCallEnter(self.depth, params);
                    }
                }
            }

            var result = self.dispatchInnerCall(params, execution_gas);
            if (comptime @hasField(Db, "failure")) {
                if (self.database.failure) |err| self.failHost(err);
            }

            if (comptime config.InspectorType != void) {
                if (self.inspector) |insp| {
                    if (comptime @hasDecl(config.InspectorType, "onCallExit")) {
                        insp.onCallExit(self.depth, params, result);
                    }
                }
            }

            const return_data: []const u8 = if (params.isCreate() and result.success) &.{} else result.output;
            self.set_return_data(return_data) catch |err| {
                @branchHint(.cold);
                log.warn("inner_call: failed to store return data: {s}", .{@errorName(err)});
                self.failHost(err);
                self.clear_return_data();
            };
            if (self.host_failure != null) {
                @branchHint(.cold);
                const trace = result.trace;
                result = CallResult.failed(0);
                result.trace = trace;
            }

            if (result.success) {
                self.database.commit_to_depth(database_depth);
                self.statefulCommit(stateful_mark);
            } else {
                self.journal.revert_to_snapshot(journal_mark);
                self.database.revert_to_depth(database_depth);
                self.statefulRevert(stateful_mark);
                self.gas_refund_counter = refund_before;
                self.rollbackLogs(logs_before);
                self.self_destruct.revert(destructions_mark);
                // EIP-6780: an address whose creation is rolled back was not created in
                // this transaction, whether the CREATE itself or an ancestor call failed.
                self.created_contracts.revert(created_mark);
                self.revertTouches(touched_mark, self.depth > 0);
                if (!params.isCreate()) self.access_list.revert(access_mark);
            }

            result.logs = &.{};
            result.selfdestructs = &.{};
            result.accessed_addresses = &.{};
            result.accessed_storage = &.{};
            return result;
        }

        /// Result of pre-flight checks for call operations
        const PreflightResult = union(enum) {
            precompile_result: CallResult,
            execute_with_code: Code,
            empty_account: u64, // gas remaining
        };

        /// Code to execute, with the hash it is stored under when it has one.
        const Code = struct {
            bytes: []const u8,
            /// Code hash of deployed code (or CREATE2 initcode). Null for code that
            /// is not content-addressed (e.g. an EIP-7702 delegation designator).
            hash: ?[32]u8,
            /// True when `bytes` is followed by `code_pad.len` trailing zero bytes
            /// (Database-stored deployed bytecode). False for raw memory slices like
            /// CREATE/CREATE2 initcode or external pre-funded code buffers.
            has_sentinel: bool = false,
        };

        /// Run a precompile configured in `runtime_precompile_overrides` or
        /// `EvmConfig.precompile_overrides` when `address` names one. Runtime overrides
        /// take precedence over comptime overrides, which take precedence over the fork's
        /// standard precompiles (e.g. Hardhat console.log, Foundry cheatcodes, L2 P256VERIFY).
        fn executePrecompileOverride(
            self: *Self,
            address: primitives.Address,
            input: []const u8,
            gas: u64,
        ) ?CallResult {
            if (comptime !config.enable_precompiles) return null;
            if (self.runtime_precompile_overrides.len > 0) {
                @branchHint(.cold);
                for (self.runtime_precompile_overrides) |override| {
                    if (address.equals(override.address)) {
                        const output = override.execute(
                            override.context,
                            self.getCallArenaAllocator(),
                            input,
                            gas,
                        ) catch |err| {
                            log.debug(
                                "Runtime precompile override at {x} failed: {s}",
                                .{ address.bytes, @errorName(err) },
                            );
                            self.noteHostFailure(err);
                            return CallResult.failed(0);
                        };
                        if (!output.success or output.gas_used > gas) return CallResult.failed(0);
                        return CallResult{
                            .success = true,
                            .gas_left = gas - output.gas_used,
                            .output = output.output,
                        };
                    }
                }
            }
            inline for (config.precompile_overrides) |override| {
                if (address.equals(override.address)) {
                    const output = override.execute(self.getCallArenaAllocator(), input, gas) catch |err| {
                        log.debug("Precompile override at {x} failed: {s}", .{ address.bytes, @errorName(err) });
                        self.noteHostFailure(err);
                        return CallResult.failed(0);
                    };
                    // A failed precompile, or one that reports using more gas than it
                    // was given, consumes all of the gas.
                    if (!output.success or output.gas_used > gas) return CallResult.failed(0);
                    return CallResult{
                        .success = true,
                        .gas_left = gas - output.gas_used,
                        .output = output.output,
                    };
                }
            }
            return null;
        }

        fn statefulHost(self: *Self) StatefulHost {
            const Adapter = struct {
                fn sload(ctx: *anyopaque, address: primitives.Address, slot: u256) anyerror!StatefulSlotRead {
                    const evm_self: *Self = @ptrCast(@alignCast(ctx));
                    const cost = try evm_self.access_list.access_storage_slot(address, slot);
                    const value = evm_self.get_storage(address, slot);
                    const original = evm_self.get_original_storage(address, slot) orelse value;
                    return .{ .value = value, .original = original, .is_cold = cost > 100 };
                }
                fn sstore(ctx: *anyopaque, address: primitives.Address, slot: u256, value: u256) anyerror!void {
                    const evm_self: *Self = @ptrCast(@alignCast(ctx));
                    try evm_self.set_storage(address, slot, value);
                }
                fn tload(ctx: *anyopaque, address: primitives.Address, slot: u256) anyerror!u256 {
                    const evm_self: *Self = @ptrCast(@alignCast(ctx));
                    return evm_self.database.get_transient_storage(address.bytes, slot);
                }
                fn tstore(ctx: *anyopaque, address: primitives.Address, slot: u256, value: u256) anyerror!void {
                    const evm_self: *Self = @ptrCast(@alignCast(ctx));
                    try evm_self.database.set_transient_storage(address.bytes, slot, value);
                }
                fn accountHasCode(ctx: *anyopaque, address: primitives.Address) anyerror!StatefulAccountRead {
                    const evm_self: *Self = @ptrCast(@alignCast(ctx));
                    const cost = try evm_self.access_list.access_address(address);
                    const acc = try evm_self.database.get_account(address.bytes);
                    const has_code = if (acc) |a| a.has_code() else false;
                    return .{ .has_code = has_code, .is_cold = cost > 100 };
                }
                fn installMarker(ctx: *anyopaque, address: primitives.Address, code: []const u8) anyerror!bool {
                    const evm_self: *Self = @ptrCast(@alignCast(ctx));
                    var acc = (try evm_self.database.get_account(address.bytes)) orelse Account.zero();
                    if (acc.has_code()) return false;
                    acc.code_hash = try evm_self.database.set_code(code);
                    try evm_self.database.set_account(address.bytes, acc);
                    try evm_self.touchAddress(address);
                    try evm_self.touchForPruning(address);
                    return true;
                }
                fn emitLog(
                    ctx: *anyopaque,
                    address: primitives.Address,
                    topics: []const u256,
                    data: []const u8,
                ) anyerror!void {
                    const evm_self: *Self = @ptrCast(@alignCast(ctx));
                    try evm_self.emit_log(address, topics, data);
                }
                fn createSnapshot(ctx: *anyopaque) anyerror!StatefulSnapshot {
                    const evm_self: *Self = @ptrCast(@alignCast(ctx));
                    const db_depth = evm_self.database.snapshot_depth();
                    const stateful_mark = try evm_self.statefulSnapshot();
                    errdefer evm_self.statefulRevert(stateful_mark);
                    _ = try evm_self.database.create_snapshot();
                    errdefer evm_self.database.revert_to_depth(db_depth);
                    return .{
                        .journal_id = try evm_self.journal.create_snapshot(),
                        .db_depth = db_depth,
                        .logs_len = evm_self.logs.items.len,
                        .refund = evm_self.gas_refund_counter,
                        .stateful_mark = stateful_mark,
                    };
                }
                fn revertSnapshot(ctx: *anyopaque, snap: StatefulSnapshot) anyerror!void {
                    const evm_self: *Self = @ptrCast(@alignCast(ctx));
                    evm_self.journal.revert_to_snapshot(@intCast(snap.journal_id));
                    evm_self.database.revert_to_depth(snap.db_depth);
                    evm_self.statefulRevert(snap.stateful_mark);
                    evm_self.rollbackLogs(snap.logs_len);
                    evm_self.gas_refund_counter = snap.refund;
                }
            };
            return .{
                .context = @ptrCast(self),
                .sload = Adapter.sload,
                .sstore = Adapter.sstore,
                .tload = Adapter.tload,
                .tstore = Adapter.tstore,
                .account_has_code = Adapter.accountHasCode,
                .install_marker = Adapter.installMarker,
                .emit_log = Adapter.emitLog,
                .create_snapshot = Adapter.createSnapshot,
                .revert_snapshot = Adapter.revertSnapshot,
            };
        }

        /// Pair an outer database scope with a dispatcher checkpoint. Finish it exactly
        /// once before replacing the dispatcher, including on output allocation failure.
        pub inline fn statefulSnapshot(self: *Self) anyerror!?usize {
            if (self.stateful_precompile_dispatcher) |d| {
                if (d.on_snapshot) |snap_fn| return try snap_fn(d.context);
            }
            return null;
        }

        pub inline fn statefulCommit(self: *Self, maybe_mark: ?usize) void {
            if (maybe_mark) |mark| {
                if (self.stateful_precompile_dispatcher) |d| {
                    if (d.on_commit) |commit_fn| commit_fn(d.context, mark);
                }
            }
        }

        pub inline fn statefulRevert(self: *Self, maybe_mark: ?usize) void {
            if (maybe_mark) |mark| {
                if (self.stateful_precompile_dispatcher) |d| {
                    if (d.on_revert) |revert_fn| revert_fn(d.context, mark);
                }
            }
        }

        fn executeStatefulPrecompile(
            self: *Self,
            kind: StatefulCallKind,
            address: primitives.Address,
            caller: primitives.Address,
            value: u256,
            input: []const u8,
            gas: u64,
            is_static: bool,
            delegated: bool,
        ) ?CallResult {
            const dispatcher = self.stateful_precompile_dispatcher orelse return null;
            if (delegated and !dispatcher.handles_delegated) return null;
            const maybe_out = dispatcher.execute(dispatcher.context, .{
                .kind = kind,
                .address = address,
                .caller = caller,
                .origin = self.origin,
                .value = value,
                .is_static = is_static,
                .delegated = delegated,
                .gas_limit = gas,
                .chain_id = self.block_info.chain_id,
                .timestamp = self.block_info.timestamp,
                .input = input,
                .allocator = self.getCallArenaAllocator(),
                .host = self.statefulHost(),
            }) catch |err| {
                log.debug("Stateful precompile at {x} failed: {s}", .{ address.bytes, @errorName(err) });
                self.noteHostFailure(err);
                return CallResult.failed(0);
            };
            const out = maybe_out orelse return null;
            if (out.gas_used > gas) return CallResult.failed(0);
            const gas_left = gas - out.gas_used;
            return switch (out.status) {
                .success => blk: {
                    if (out.refund > 0) {
                        self.gas_refund_counter +|= @intCast(out.refund);
                    } else if (out.refund < 0) {
                        const sub: u64 = @intCast(-out.refund);
                        self.gas_refund_counter -|= sub;
                    }
                    break :blk CallResult{ .success = true, .gas_left = gas_left, .output = out.output };
                },
                .revert => CallResult.revert_adopting(gas_left, out.output),
                .halt => CallResult.failed(0),
            };
        }

        /// The precompile result of a call whose code is at `code_address`, or null when
        /// that address runs ordinary code. `delegated` is true when `code_address` came
        /// from an EIP-7702 delegation: a delegation to a precompile address runs that
        /// account's code (normally empty), never the precompile.
        fn executePrecompileAt(
            self: *Self,
            kind: StatefulCallKind,
            code_address: primitives.Address,
            caller: primitives.Address,
            value: u256,
            delegated: bool,
            input: []const u8,
            gas: u64,
            is_static: bool,
            snapshot_id: Journal.SnapshotIdType,
        ) ?CallResult {
            if (comptime !config.enable_precompiles) return null;
            if (self.executeStatefulPrecompile(
                kind,
                code_address,
                caller,
                value,
                input,
                gas,
                is_static,
                delegated,
            )) |r| {
                return r;
            }
            if (delegated) return null;
            if (self.executePrecompileOverride(code_address, input, gas)) |result| return result;
            if (!isBuiltinPrecompileActive(code_address)) return null;
            return self.executePrecompileInline(code_address, input, gas, is_static, snapshot_id) catch |err| {
                log.debug("Precompile at {x} failed: {s}", .{ code_address.bytes, @errorName(err) });
                self.noteHostFailure(err);
                return CallResult.failed(0);
            };
        }

        /// Perform pre-flight checks common to all call operations.
        ///
        /// The EIP-7702 delegation of `to` is resolved first; the precompile checks then
        /// apply to the resolved code address. System contracts (EIP-4788 beacon roots,
        /// EIP-2935 block hashes) are ordinary accounts: their deployed bytecode runs
        /// from state like any other contract's.
        fn performCallPreflight(
            self: *Self,
            kind: StatefulCallKind,
            to: primitives.Address,
            caller: primitives.Address,
            value: u256,
            input: []const u8,
            gas: u64,
            is_static: bool,
            snapshot_id: Journal.SnapshotIdType,
        ) !PreflightResult {
            if (comptime Db == @import("storage/database.zig").Database) {
                if (self.database.cachedCode(to.bytes)) |hit| {
                    if (self.executePrecompileAt(
                        kind,
                        to,
                        caller,
                        value,
                        false,
                        input,
                        gas,
                        is_static,
                        snapshot_id,
                    )) |result| {
                        return .{ .precompile_result = result };
                    }
                    return .{ .execute_with_code = .{
                        .hash = hit.hash,
                        .bytes = hit.bytes,
                        .has_sentinel = comptime (@hasDecl(Db, "code_has_stop_sentinel") and Db.code_has_stop_sentinel),
                    } };
                }
            }
            const account = try self.database.get_account(to.bytes);

            // Get the effective code address (handles delegation).
            // `is_eip_active` honors `Eips.overrides`; it is decided at compile time,
            // so a call pays nothing for it.
            const code_address = if (comptime config.eips.is_eip_active(7702))
                eips.Eips.delegated_code_address(account, to)
            else
                to;
            const delegated = !code_address.equals(to);

            if (self.executePrecompileAt(
                kind,
                code_address,
                caller,
                value,
                delegated,
                input,
                gas,
                is_static,
                snapshot_id,
            )) |result| {
                return PreflightResult{ .precompile_result = result };
            }

            // Get contract code (from the delegate if applicable). Without delegation
            // the account read above is the one the code belongs to.
            const code = if (delegated) try self.codeAt(code_address) else try self.codeOfAccount(account);
            if (code.bytes.len == 0) {
                return PreflightResult{ .empty_account = gas };
            }

            if (comptime Db == @import("storage/database.zig").Database) {
                if (!delegated) {
                    if (code.hash) |hash| self.database.rememberCode(to.bytes, hash, code.bytes);
                }
            }
            return PreflightResult{ .execute_with_code = code };
        }

        /// Fast path for a top-level zero-value call directly to a standard precompile.
        /// Verifies once that `to` is not EIP-7702 delegated, skips redundant snapshots
        /// and access-list/pruning lookups when `to` does not exist in state.
        fn directPrecompileCall(self: *Self, to: primitives.Address, input: []const u8, gas: u64) !?CallResult {
            if (comptime !config.enable_precompiles or !fast_access_list) return null;
            if (!self.canSkipStaticSnapshot()) return null;
            // All built-in precompiles have upper 18 address bytes equal to zero.
            const hi = std.mem.readInt(u128, to.bytes[0..16], .big) |
                @as(u128, std.mem.readInt(u16, to.bytes[16..18], .big));
            if (hi != 0) return null;
            if (!isBuiltinPrecompileActive(to)) return null;
            const maybe_exists = if (comptime @hasDecl(Db, "hasPrecompileAccount"))
                self.database.hasPrecompileAccount(to.bytes)
            else
                true;
            if (maybe_exists) {
                if (try self.database.get_account(to.bytes)) |acc| {
                    if (comptime config.eips.is_eip_active(7702)) {
                        if (acc.get_effective_code_address() != null) return null;
                    }
                    try self.touchForPruning(to);
                }
            }
            const res = self.executePrecompileInline(to, input, gas, false, 0) catch |err| {
                log.debug("Precompile at {x} failed: {s}", .{ to.bytes, @errorName(err) });
                self.noteHostFailure(err);
                return CallResult.failed(0);
            };
            try self.set_return_data(res.output);
            return res;
        }

        /// Execute the message portion of a plain transfer. The envelope runner
        /// owns nonce, fee settlement, gas floors, and end-of-transaction pruning.
        pub fn plainTransfer(
            self: *Self,
            from: primitives.Address,
            to: primitives.Address,
            value: u256,
            gas: u64,
        ) !?CallResult {
            if (comptime !eip161_active or tracing_enabled or config.InspectorType != void) return null;
            if (self.depth != 0 or
                self.runtime_precompile_overrides.len != 0 or
                self.stateful_precompile_dispatcher != null)
            {
                return null;
            }
            inline for (config.precompile_overrides) |override| if (to.equals(override.address)) return null;
            if (comptime Db == @import("storage/database.zig").Database) {
                if (self.database.cachedCode(to.bytes) != null) return null;
            }
            if (isBuiltinPrecompileActive(to)) return null;
            var recipient = (try self.database.get_account(to.bytes)) orelse Account.zero();
            if (recipient.has_code()) return null;
            const touched = self.consensus_touched.items.len;
            errdefer self.revertTouches(touched, false);
            if (value != 0) {
                var sender = (try self.database.get_account(from.bytes)) orelse Account.zero();
                const check_balance = !(config.disable_balance_checks or self.skip_balance_checks);
                if (check_balance and sender.balance < value) return CallResult.failed(gas);
                if (!from.equals(to)) {
                    recipient.balance = std.math.add(u256, recipient.balance, value) catch return CallResult.failed(0);
                    sender.balance -|= value;
                    try self.touchAddress(from);
                    try self.touchAddress(to);
                    try self.touchForPruning(from);
                    try self.touchForPruning(to);
                    // Either both writes reach the host or neither does.
                    const depth = self.database.snapshot_depth();
                    _ = try self.database.create_snapshot();
                    errdefer self.database.revert_to_depth(depth);
                    try self.database.set_account(from.bytes, sender);
                    try self.database.set_account(to.bytes, recipient);
                    self.database.commit_to_depth(depth);
                    return CallResult.succeeded_empty(gas);
                }
            }
            try self.touchForPruning(to);
            return CallResult.succeeded_empty(gas);
        }

        /// Revert inner-call snapshots before returning to `inner_call` only when an
        /// inspector may observe reverted state inside `onCallExit`. Otherwise `inner_call`
        /// performs the single authoritative journal/database revert on `!result.success`.
        inline fn revertInnerCallForInspector(
            self: *Self,
            snapshot_id: Journal.SnapshotIdType,
            db_snapshot_id: anytype,
        ) !void {
            if (comptime config.InspectorType != void) {
                self.journal.revert_to_snapshot(snapshot_id);
                try self.database.revert_to_snapshot(db_snapshot_id);
            }
        }

        /// Execute CALL operation (inlined from call_handler)
        fn executeCall(self: *Self, params: struct {
            caller: primitives.Address,
            to: primitives.Address,
            value: u256,
            input: []const u8,
            gas: u64,
        }) !CallResult {
            @branchHint(.likely);
            const snapshot_id = try self.journal.create_snapshot();
            const db_snapshot_id = try self.database.create_snapshot();

            if (params.value > 0) {
                self.transferWithBalanceChecks(params.caller, params.to, params.value, snapshot_id) catch |err| {
                    log.debug("Call value transfer failed: {}", .{err});
                    self.noteHostFailure(err);
                    try self.revertInnerCallForInspector(snapshot_id, db_snapshot_id);
                    // execution-specs: a call the sender cannot fund never starts, so the
                    // gas it was given returns to the caller.
                    return CallResult.failed(if (err == error.InsufficientBalance) params.gas else 0);
                };
            }

            // Before EIP-161 (Spurious Dragon) every message call creates its target
            // account if missing (execution-specs frontier `process_message` ->
            // `touch_account`), precompiles included. The database snapshot reverts the
            // creation when the call fails.
            if (comptime !eip161_active) {
                if ((try self.database.get_account(params.to.bytes)) == null) {
                    try self.database.set_account(params.to.bytes, Account.zero());
                    try self.touchAddress(params.to);
                }
            }

            const preflight = self.performCallPreflight(
                .call,
                params.to,
                params.caller,
                params.value,
                params.input,
                params.gas,
                self.is_static_context(),
                snapshot_id,
            ) catch |err| {
                self.tracer.onCallPreflight("CALL", @errorName(err));
                self.noteHostFailure(err);
                try self.revertInnerCallForInspector(snapshot_id, db_snapshot_id);
                return CallResult.failed(0);
            };
            self.tracer.onCallPreflight("CALL", @tagName(preflight));

            switch (preflight) {
                .precompile_result => |result| {
                    // EIP-161: record target touch (including RIPEMD160 0x03) after
                    // balance checks succeeded.
                    try self.touchForPruning(params.to);
                    // A failed precompile call undoes its value transfer, like any failed call.
                    if (!result.success) {
                        try self.revertInnerCallForInspector(snapshot_id, db_snapshot_id);
                    }
                    return result;
                },
                .empty_account => |gas| {
                    try self.touchForPruning(params.to);
                    self.tracer.onCodeRetrieval(params.to, 0, true);
                    return CallResult.succeeded_empty(gas);
                },
                .execute_with_code => |code| {
                    // Non-empty deployed code (`code.hash != null`) cannot become EIP-161
                    // empty (SELFDESTRUCT deletes directly), so only unhashed/delegated
                    // targets need `touchForPruning`.
                    if (code.hash == null) try self.touchForPruning(params.to);
                    self.tracer.onCodeRetrieval(params.to, code.bytes.len, false);
                    const result = self.execute_frame(
                        code,
                        params.input,
                        params.gas,
                        params.to,
                        params.caller,
                        params.value,
                        self.is_static_context(), // EIP-214: inherit parent static context
                        snapshot_id,
                    ) catch |err| {
                        log.debug("EXECUTE_CALL: execute_frame failed with error: {}", .{err});
                        self.noteHostFailure(err);
                        try self.revertInnerCallForInspector(snapshot_id, db_snapshot_id);
                        return CallResult.failed(0);
                    };

                    if (!result.success) {
                        try self.revertInnerCallForInspector(snapshot_id, db_snapshot_id);
                    }
                    return result;
                },
            }
        }

        /// Execute CALLCODE operation (inlined)
        fn executeCallcode(self: *Self, params: struct {
            caller: primitives.Address,
            to: primitives.Address,
            value: u256,
            input: []const u8,
            gas: u64,
        }) !CallResult {
            const snapshot_id = try self.journal.create_snapshot();
            const db_snapshot_id = try self.database.create_snapshot();

            if (params.value > 0) {
                if (!(config.disable_balance_checks or self.skip_balance_checks)) {
                    const caller_account = self.database.get_account(params.caller.bytes) catch |err| {
                        @branchHint(.cold);
                        self.noteHostFailure(err);
                        try self.revertInnerCallForInspector(snapshot_id, db_snapshot_id);
                        return CallResult.failed(0);
                    };
                    if (caller_account == null or caller_account.?.balance < params.value) {
                        @branchHint(.cold);
                        try self.revertInnerCallForInspector(snapshot_id, db_snapshot_id);
                        // A CALLCODE the sender cannot fund never starts: its gas returns.
                        return CallResult.failed(params.gas);
                    }
                }
            }

            // CALLCODE runs the code at `to` in the caller's context. The EIP-7702
            // delegation of `to` is resolved first; when the resolved address is a
            // precompile, that code is the precompile. A failed precompile consumes all
            // of the gas it was given, exactly like CALL.
            const target = try self.database.get_account(params.to.bytes);
            const code_address = if (comptime config.eips.is_eip_active(7702))
                eips.Eips.delegated_code_address(target, params.to)
            else
                params.to;
            const delegated = !code_address.equals(params.to);
            if (self.executePrecompileAt(
                .callcode,
                code_address,
                params.caller,
                params.value,
                delegated,
                params.input,
                params.gas,
                self.is_static_context(),
                snapshot_id,
            )) |result| {
                if (!result.success) {
                    try self.revertInnerCallForInspector(snapshot_id, db_snapshot_id);
                }
                return result;
            }

            const code = if (delegated) try self.codeAt(code_address) else try self.codeOfAccount(target);
            if (code.bytes.len == 0) {
                @branchHint(.unlikely);
                return CallResult.succeeded_empty(params.gas);
            }

            const result = self.execute_frame(
                code,
                params.input,
                params.gas,
                params.caller,
                params.caller,
                params.value,
                self.is_static_context(), // EIP-214: inherit parent static context (CALLCODE)
                snapshot_id,
            ) catch |err| {
                @branchHint(.unlikely);
                self.noteHostFailure(err);
                try self.revertInnerCallForInspector(snapshot_id, db_snapshot_id);
                return CallResult.failed(0);
            };

            if (!result.success) {
                @branchHint(.unlikely);
                try self.revertInnerCallForInspector(snapshot_id, db_snapshot_id);
            }
            return result;
        }
        /// Execute DELEGATECALL operation (inlined)
        fn executeDelegatecall(self: *Self, params: struct {
            caller: primitives.Address,
            /// The delegating contract, whose address and storage the code runs with.
            context_address: primitives.Address,
            to: primitives.Address,
            input: []const u8,
            gas: u64,
        }) !CallResult {
            const snapshot_id = try self.journal.create_snapshot();
            const db_snapshot_id = try self.database.create_snapshot();

            const preflight = self.performCallPreflight(
                .delegatecall,
                params.to,
                params.caller,
                0,
                params.input,
                params.gas,
                self.is_static_context(),
                snapshot_id,
            ) catch |err| {
                @branchHint(.cold);
                log.debug("Delegatecall preflight failed: {}", .{err});
                self.noteHostFailure(err);
                try self.revertInnerCallForInspector(snapshot_id, db_snapshot_id);
                return CallResult.failed(0);
            };

            switch (preflight) {
                .precompile_result => |result| {
                    // A failed precompile call is a failed call: its snapshots revert.
                    if (!result.success) {
                        try self.revertInnerCallForInspector(snapshot_id, db_snapshot_id);
                    }
                    return result;
                },
                .empty_account => |gas| {
                    return CallResult.succeeded_empty(gas);
                },
                .execute_with_code => |code| {
                    const current_value = if (self.depth > 0)
                        (if (self.callStackAt(self.depth - 1)) |e| e.value else 0)
                    else
                        0;
                    const result = self.execute_frame(
                        code,
                        params.input,
                        params.gas,
                        params.context_address,
                        params.caller,
                        current_value,
                        self.is_static_context(), // EIP-214: inherit parent static context (DELEGATECALL)
                        snapshot_id,
                    ) catch |err| {
                        @branchHint(.cold);
                        self.noteHostFailure(err);
                        try self.revertInnerCallForInspector(snapshot_id, db_snapshot_id);
                        return CallResult.failed(0);
                    };

                    if (!result.success) {
                        @branchHint(.unlikely);
                        try self.revertInnerCallForInspector(snapshot_id, db_snapshot_id);
                    }
                    return result;
                },
            }
        }

        /// Build an EVMC v12 `EvmcMessage` from Guillotine `CallParams`.
        fn buildEvmcSubMessage(
            self: *Self,
            params: CallParams,
            caller: primitives.Address,
            value: u256,
            child_gas: u64,
        ) Db.EvmcTypes.EvmcMessage {
            const evmc_types = Db.EvmcTypes;
            const input: []const u8 = switch (params) {
                .call => |p| p.input,
                .callcode => |p| p.input,
                .delegatecall => |p| p.input,
                .staticcall => |p| p.input,
                .create => |p| p.init_code,
                .create2 => |p| p.init_code,
            };
            const recipient_addr: primitives.Address = switch (params) {
                .call => |p| p.to,
                .staticcall => |p| p.to,
                .callcode => |p| p.caller,
                .delegatecall => |p| p.context_address orelse p.caller,
                .create, .create2 => primitives.ZERO_ADDRESS,
            };
            const code_addr: primitives.Address = switch (params) {
                .call => |p| p.to,
                .callcode => |p| p.to,
                .delegatecall => |p| p.to,
                .staticcall => |p| p.to,
                .create, .create2 => primitives.ZERO_ADDRESS,
            };
            var val_be: [32]u8 = @splat(0);
            if (value != 0) memory_mod.storeWordBigEndian(&val_be, value);
            var salt_be: [32]u8 = @splat(0);
            if (params == .create2 and params.create2.salt != 0) {
                memory_mod.storeWordBigEndian(&salt_be, params.create2.salt);
            }
            const flags: u32 = if (params == .staticcall or self.is_static_context()) evmc_types.EVMC_STATIC else 0;
            const kind: evmc_types.EvmcCallKind = switch (params) {
                .call, .staticcall => .call,
                .callcode => .callcode,
                .delegatecall => .delegatecall,
                .create => .create,
                .create2 => .create2,
            };
            return .{
                .kind = kind,
                .flags = flags,
                .depth = @intCast(self.depth),
                .gas = @intCast(@min(child_gas, @as(u64, std.math.maxInt(i64)))),
                .recipient = .{ .bytes = recipient_addr.bytes },
                .sender = .{ .bytes = caller.bytes },
                .input_data = if (input.len > 0) input.ptr else null,
                .input_size = input.len,
                .value = .{ .bytes = val_be },
                .create2_salt = .{ .bytes = salt_be },
                .code_address = .{ .bytes = code_addr.bytes },
                .code = null,
                .code_size = 0,
            };
        }

        fn evmcCreateGasSplit(params: CallParams, available: u64) ?struct { kept: u64, child: u64 } {
            const init_code = switch (params) {
                .create => |p| p.init_code,
                .create2 => |p| p.init_code,
                else => return .{ .kept = 0, .child = available },
            };
            const words: u64 = (@as(u64, @intCast(init_code.len)) + 31) / 32;
            var overhead: u64 = primitives.GasConstants.CreateGas;
            if (comptime config.eips.hardfork.isAtLeast(.SHANGHAI)) {
                overhead +|= words *| primitives.GasConstants.InitcodeWordGas;
            }
            if (params == .create2) overhead +|= words *| primitives.GasConstants.Keccak256WordGas;
            if (available < overhead) return null;
            const after_overhead = available - overhead;
            const child = if (comptime config.eips.hardfork.isAtLeast(.TANGERINE_WHISTLE))
                after_overhead - after_overhead / 64
            else
                after_overhead;
            return .{ .kept = after_overhead - child, .child = child };
        }

        /// Delegate a nested CALL*/CREATE* directly to the attached EVMC v12 host.
        fn evmcInnerCall(self: *Self, params: CallParams) CallResult {
            const is_create = params.isCreate();
            const caller = params.getCaller();
            const value: u256 = switch (params) {
                .call => |p| p.value,
                .callcode => |p| p.value,
                .create => |p| p.value,
                .create2 => |p| p.value,
                .delegatecall => if (self.depth > 0) (if (self.callStackAt(self.depth - 1)) |e| e.value else 0) else 0,
                .staticcall => 0,
            };
            const split = evmcCreateGasSplit(params, params.getGas()) orelse {
                self.clear_return_data();
                return CallResult.failedWithReason(0, .out_of_gas);
            };
            if (self.depth > config.max_call_depth) {
                self.clear_return_data();
                return CallResult.failed(split.kept + split.child);
            }
            if (value != 0 and params != .delegatecall and params != .staticcall) {
                const bal = self.database.get_balance(caller.bytes) catch |err| {
                    self.failHost(err);
                    return CallResult.failedWithReason(0, .out_of_memory);
                };
                if (bal < value) {
                    self.clear_return_data();
                    return CallResult.failed(split.kept + split.child);
                }
            }
            const sub_msg = self.buildEvmcSubMessage(params, caller, value, split.child);
            const res = self.database.evmc_call(&sub_msg).?;
            defer if (res.release) |rel| rel(&res);

            if (res.status_code == .out_of_memory) {
                self.failHost(error.OutOfMemory);
                return CallResult.failedWithReason(0, .out_of_memory);
            }
            if (res.status_code == .internal_error or res.status_code == .rejected) {
                self.failHost(error.DatabaseCorrupted);
                return CallResult.failedWithReason(0, .failure);
            }
            const total_gas_left = split.kept +| (if (res.gas_left > 0) @as(u64, @intCast(res.gas_left)) else 0);
            const raw_out: []const u8 = if (res.output_data) |p| p[0..res.output_size] else &.{};
            const succeeded = res.status_code == .success;
            const reverted = res.status_code == .revert;
            const has_rdata = (succeeded and !is_create) or reverted;
            const out_slice: []const u8 = if (raw_out.len == 0) blk: {
                self.clear_return_data();
                break :blk &.{};
            } else if (raw_out.len <= self.inline_return.len and self.simulation_return == null) blk: {
                @memcpy(self.inline_return[0..raw_out.len], raw_out);
                const inline_out = self.inline_return[0..raw_out.len];
                if (has_rdata) {
                    self.return_data = inline_out;
                } else {
                    self.clear_return_data();
                }
                break :blk inline_out;
            } else blk: {
                const arena_out = self.getCallArenaAllocator().dupe(u8, raw_out) catch |err| {
                    self.failHost(err);
                    return CallResult.failedWithReason(0, .out_of_memory);
                };
                const rdata: []const u8 = if (has_rdata) arena_out else &.{};
                self.set_return_data(rdata) catch |err| {
                    self.failHost(err);
                    self.clear_return_data();
                    return CallResult.failedWithReason(0, .out_of_memory);
                };
                break :blk arena_out;
            };
            if (succeeded) {
                self.database.evmc_add_refund(res.gas_refund);
                var out = CallResult.success_adopting(total_gas_left, out_slice);
                if (is_create) out.created_address = .{ .bytes = res.create_address.bytes };
                return out;
            }
            if (reverted) return CallResult.revert_adopting(total_gas_left, out_slice);
            return CallResult.failed(total_gas_left);
        }

        /// Returns true when a static/read-only call can safely omit creating a
        /// database snapshot (no tracing, inspector, or custom/stateful precompiles).
        pub fn canSkipStaticSnapshot(self: *const Self) bool {
            if (comptime @hasDecl(Db, "evmc_call")) {
                if (self.database.hasHost()) return false;
            }
            return !tracing_enabled and
                eip161_active and
                config.InspectorType == void and
                config.precompile_overrides.len == 0 and
                self.runtime_precompile_overrides.len == 0 and
                self.stateful_precompile_dispatcher == null;
        }

        fn innerReadonly(self: *Self, params: CallParams) CallResult {
            const access = self.access_list.checkpoint();
            const touched = self.consensus_touched.items.len;
            var result = self.readonlyMessage(params) catch |err| failure: {
                self.noteHostFailure(err);
                break :failure CallResult.failed(0);
            };
            if (comptime @hasField(Db, "failure")) {
                if (self.database.failure) |err| self.failHost(err);
            }
            self.set_return_data(result.output) catch |err| {
                self.failHost(err);
                self.clear_return_data();
            };
            if (self.host_failure != null) result = CallResult.failed(0);
            if (!result.success) {
                self.revertTouches(touched, self.depth > 0);
                self.access_list.revert(access);
            }
            return result;
        }

        fn readonlyMessage(self: *Self, params: CallParams) !CallResult {
            const to = params.get_to() orelse return error.InvalidAddress;
            const caller = params.getCaller();
            const address = switch (params) {
                .delegatecall => |p| p.context_address orelse caller,
                .callcode => caller,
                else => to,
            };
            const value = if (params == .delegatecall and self.depth > 0)
                (if (self.callStackAt(self.depth - 1)) |e| e.value else 0)
            else
                0;
            const call_kind: StatefulCallKind = switch (params) {
                .staticcall => .staticcall,
                .delegatecall => .delegatecall,
                .callcode => .callcode,
                else => .call,
            };
            const should_touch = params == .staticcall or params == .call;
            return switch (try self.performCallPreflight(
                call_kind,
                to,
                caller,
                value,
                params.getInput(),
                params.getGas(),
                true,
                self.current_snapshot_id,
            )) {
                .precompile_result => |result| blk: {
                    if (should_touch) try self.touchForPruning(to);
                    break :blk result;
                },
                .empty_account => |remaining| blk: {
                    if (should_touch) try self.touchForPruning(to);
                    break :blk CallResult.succeeded_empty(remaining);
                },
                // Non-empty deployed code executed in a readonly frame cannot become empty
                // for EIP-161 pruning, so skipping `touchForPruning` preserves exact state.
                .execute_with_code => |code| try self.execute_frame(
                    code,
                    params.getInput(),
                    params.getGas(),
                    address,
                    caller,
                    value,
                    true,
                    self.current_snapshot_id,
                ),
            };
        }

        fn runStaticCode(
            self: *Self,
            to: primitives.Address,
            address: primitives.Address,
            caller: primitives.Address,
            value: u256,
            input: []const u8,
            gas: u64,
            snapshot: Journal.SnapshotIdType,
        ) !CallResult {
            return switch (try self.performCallPreflight(.staticcall, to, caller, value, input, gas, true, snapshot)) {
                .precompile_result => |result| result,
                .empty_account => |remaining| CallResult.succeeded_empty(remaining),
                .execute_with_code => |code| try self.execute_frame(
                    code,
                    input,
                    gas,
                    address,
                    caller,
                    value,
                    true,
                    snapshot,
                ),
            };
        }

        fn executeStaticcall(self: *Self, params: struct {
            caller: primitives.Address,
            to: primitives.Address,
            input: []const u8,
            gas: u64,
        }) !CallResult {
            const snapshot = try self.journal.create_snapshot();
            _ = try self.database.create_snapshot();
            try self.touchForPruning(params.to);
            return self.runStaticCode(params.to, params.to, params.caller, 0, params.input, params.gas, snapshot);
        }

        /// True for the transaction's own creation, whose sender nonce `call()` already
        /// incremented and whose intrinsic gas already covered CreateGas and initcode words.
        /// Consumes the flag, so only the first top-level creation qualifies.
        fn takeTransactionCreate(self: *Self, caller: primitives.Address) bool {
            const is_transaction = self.tx_sender_nonce_incremented and self.depth == 0 and
                std.mem.eql(u8, &caller.bytes, &self.origin.bytes);
            self.tx_sender_nonce_incremented = false;
            return is_transaction;
        }

        /// Sender-side steps that precede the creation snapshot (execution-specs
        /// `generic_create`). Returns the nonce that derives the CREATE address, or null
        /// when the creation fails before touching state (insufficient balance, or nonce
        /// at the EIP-2681 limit). `disable_balance_checks` waives the balance condition
        /// here exactly as it does for a value CALL; the endowment transfer then saturates. The increment is
        /// recorded in the caller's snapshot, so
        /// it survives a failed or colliding creation and is undone only if the caller
        /// itself reverts. A creation transaction uses the nonce before `call()`'s
        /// increment and is not incremented again.
        fn beginCreate(self: *Self, caller: primitives.Address, value: u256, is_transaction: bool) !?u64 {
            var account = (try self.database.get_account(caller.bytes)) orelse Account.zero();
            if (is_transaction) {
                if (account.nonce == 0) return error.TransactionNonceNotIncremented;
                return account.nonce - 1;
            }
            if (!(config.disable_balance_checks or self.skip_balance_checks) and account.balance < value) return null;
            if (account.nonce == std.math.maxInt(u64)) return null;
            try self.journal.record_nonce_change(self.current_snapshot_id, caller, account.nonce);
            const creation_nonce = account.nonce;
            account.nonce += 1;
            try self.database.set_account(caller.bytes, account);
            return creation_nonce;
        }

        const CreatePrecheck = struct {
            existing: ?Account,
            collides: bool,
        };

        /// Single-lookup EIP-684 + EIP-7610 collision check returning the existing account
        /// so `executeCreateInternal` avoids redundant `account_exists`/`get_account` probes.
        fn checkCreateCollision(self: *Self, address: primitives.Address) !CreatePrecheck {
            const existing = try self.database.get_account(address.bytes);
            if (existing) |acc| {
                if (acc.nonce != 0 or acc.has_code()) return .{ .existing = existing, .collides = true };
                const zero_root = @as([32]u8, @splat(0));
                const empty_root = [_]u8{
                    0x56, 0xe8, 0x1f, 0x17, 0x1b, 0xcc, 0x55, 0xa6,
                    0xff, 0x83, 0x45, 0xe6, 0x92, 0xc0, 0xf8, 0x6e,
                    0x5b, 0x48, 0xe0, 0x1b, 0x99, 0x6c, 0xad, 0xc0,
                    0x01, 0x62, 0x2f, 0xb5, 0xe3, 0x63, 0xb4, 0x21,
                };
                if (!std.mem.eql(u8, &acc.storage_root, &zero_root) and
                    !std.mem.eql(u8, &acc.storage_root, &empty_root))
                {
                    return .{ .existing = existing, .collides = true };
                }
            }
            const has_slots = if (comptime @hasDecl(Db, "has_storage_slots_only"))
                self.database.has_storage_slots_only(address.bytes)
            else
                try self.database.has_storage(address.bytes);
            return .{ .existing = existing, .collides = has_slots };
        }

        /// Execute CREATE operation (inlined)
        fn executeCreate(self: *Self, params: struct {
            caller: primitives.Address,
            value: u256,
            init_code: []const u8,
            gas: u64,
        }) !CallResult {
            const is_transaction = self.takeTransactionCreate(params.caller);
            const GasConstants = primitives.GasConstants;
            // EIP-3860 (Shanghai+): init code costs 2 gas per 32-byte word, on top of CreateGas.
            const init_words_c: u64 = (@as(u64, @intCast(params.init_code.len)) + 31) / 32;
            const initcode_word_cost_c: u64 = if (comptime config.eips.is_eip_active(3860)) init_words_c * GasConstants.InitcodeWordGas else 0;
            // A CREATE transaction already paid CreateGas and initcode words as intrinsic gas.
            // An opcode CREATE that cannot pay them fails before the sender nonce moves.
            const create_overhead = if (is_transaction) 0 else GasConstants.CreateGas + initcode_word_cost_c;
            if (params.gas < create_overhead) {
                return CallResult.failed(0);
            }
            const remaining_gas: u64 = params.gas - create_overhead;
            // EIP-150 (Tangerine Whistle+): an opcode creation forwards all but 1/64 of the
            // remaining gas; the caller keeps the rest whatever the creation's outcome.
            const retained: u64 = if (!is_transaction and (comptime config.eips.is_eip_active(150))) remaining_gas / 64 else 0;
            const forwarded: u64 = remaining_gas - retained;

            // The address derives from the creator's current nonce; a creation transaction's
            // nonce was already incremented.
            const creator = (try self.database.get_account(params.caller.bytes)) orelse Account.zero();
            if (is_transaction and creator.nonce == 0) return error.TransactionNonceNotIncremented;
            const creation_nonce = if (is_transaction) creator.nonce - 1 else creator.nonce;
            const contract_address = try primitives.Address.getContractAddress(
                self.getCallArenaAllocator(),
                params.caller,
                creation_nonce,
            );
            // execution-specs generic_create: a creation refused for the depth limit, balance
            // or nonce limit returns the gas it would have forwarded; the CREATE charge
            // stays spent.
            if (!is_transaction and self.depth > config.max_call_depth) {
                return CallResult.failed(remaining_gas);
            }
            if ((try self.beginCreate(params.caller, params.value, is_transaction)) == null) {
                return CallResult.failed(remaining_gas);
            }
            // A creation that passes those checks warms its address in the creating frame
            // before the collision check, so it stays warm whatever the outcome.
            try self.access_list.pre_warm_addresses(&.{contract_address});
            const access_mark = self.access_list.checkpoint();

            const snapshot_id = try self.journal.create_snapshot();
            const db_snapshot_id = try self.database.create_snapshot();

            const precheck = try self.checkCreateCollision(contract_address);
            if (precheck.collides) {
                self.journal.revert_to_snapshot(snapshot_id);
                try self.database.revert_to_snapshot(db_snapshot_id);
                return CallResult.failed(retained);
            }
            var result = self.executeCreateInternal(.{
                .caller = params.caller,
                .value = params.value,
                .init_code = params.init_code,
                .gas_left = forwarded,
                .contract_address = contract_address,
                .snapshot_id = snapshot_id,
                .db_snapshot_id = db_snapshot_id,
                .existing = precheck.existing,
            }) catch |err| {
                self.noteHostFailure(err);
                self.journal.revert_to_snapshot(snapshot_id);
                try self.database.revert_to_snapshot(db_snapshot_id);
                self.access_list.revert(access_mark);
                return CallResult.failed(retained);
            };
            if (!result.success) self.access_list.revert(access_mark);

            result.gas_left += retained;
            result.created_address = if (result.success) contract_address else null;
            return result;
        }

        /// Execute CREATE2 operation (inlined)
        fn executeCreate2(self: *Self, params: struct {
            caller: primitives.Address,
            value: u256,
            init_code: []const u8,
            salt: u256,
            gas: u64,
        }) !CallResult {
            log.debug("CREATE2: gas={}, init_len={}, value={}", .{ params.gas, params.init_code.len, params.value });

            const is_transaction = self.takeTransactionCreate(params.caller);
            const GasConstants = primitives.GasConstants;
            // EIP-3860 (Shanghai+): init code costs 2 gas per 32-byte word.
            const init_words_c2: u64 = (@as(u64, @intCast(params.init_code.len)) + 31) / 32;
            const initcode_word_cost_c2: u64 = if (comptime config.eips.is_eip_active(3860)) init_words_c2 * GasConstants.InitcodeWordGas else 0;
            // A creation transaction already paid CreateGas and initcode words as intrinsic gas.
            const create_overhead = if (is_transaction) 0 else GasConstants.CreateGas + initcode_word_cost_c2;
            // EIP-1014: CREATE2 hashes the init code at GAS_KECCAK256_WORD per 32-byte word,
            // rounded UP (ceil(len/32)), not len*word_gas/32 which rounds down.
            const hash_cost = init_words_c2 * GasConstants.Keccak256WordGas;
            const total_overhead = create_overhead + hash_cost;
            // An opcode CREATE2 that cannot pay its charge fails before the sender nonce moves.
            if (params.gas < total_overhead) {
                log.debug("CREATE2: insufficient gas for overhead: need={}, have={}", .{ total_overhead, params.gas });
                return CallResult.failed(0);
            }
            const remaining_gas: u64 = params.gas - total_overhead;
            // EIP-150 (Tangerine Whistle+): an opcode creation forwards all but 1/64 of the
            // remaining gas; the caller keeps the rest whatever the creation's outcome.
            const retained: u64 = if (!is_transaction and (comptime config.eips.is_eip_active(150))) remaining_gas / 64 else 0;
            const forwarded: u64 = remaining_gas - retained;

            const keccak_fast = @import("crypto").keccak_fast;
            var init_code_hash_bytes: [32]u8 = undefined;
            keccak_fast.keccak256Bytes(params.init_code, &init_code_hash_bytes);
            var create2_buf: [85]u8 = undefined;
            create2_buf[0] = 0xff;
            @memcpy(create2_buf[1..21], &params.caller.bytes);
            std.mem.writeInt(u256, create2_buf[21..53], params.salt, .big);
            @memcpy(create2_buf[53..85], &init_code_hash_bytes);
            var addr_hash: [32]u8 = undefined;
            keccak_fast.keccak256Bytes(&create2_buf, &addr_hash);
            var contract_address: primitives.Address = undefined;
            @memcpy(&contract_address.bytes, addr_hash[12..32]);
            // execution-specs generic_create: a creation refused for the depth limit, balance
            // or nonce limit returns the gas it would have forwarded; the CREATE2 charge
            // stays spent.
            if (!is_transaction and self.depth > config.max_call_depth) {
                log.debug("CREATE2: depth exceeded", .{});
                return CallResult.failed(remaining_gas);
            }
            if ((try self.beginCreate(params.caller, params.value, is_transaction)) == null) {
                log.debug("CREATE2: insufficient balance or nonce at its limit", .{});
                return CallResult.failed(remaining_gas);
            }
            // A creation that passes those checks warms its address in the creating frame
            // before the collision check, so it stays warm whatever the outcome.
            try self.access_list.pre_warm_addresses(&.{contract_address});
            const access_mark = self.access_list.checkpoint();

            const snapshot_id = try self.journal.create_snapshot();
            const db_snapshot_id = try self.database.create_snapshot();

            const precheck = try self.checkCreateCollision(contract_address);
            if (precheck.collides) {
                self.journal.revert_to_snapshot(snapshot_id);
                try self.database.revert_to_snapshot(db_snapshot_id);
                return CallResult.failed(retained);
            }

            var result = self.executeCreateInternal(.{
                .caller = params.caller,
                .value = params.value,
                .init_code = params.init_code,
                .init_code_hash = init_code_hash_bytes,
                .gas_left = forwarded,
                .contract_address = contract_address,
                .snapshot_id = snapshot_id,
                .db_snapshot_id = db_snapshot_id,
                .existing = precheck.existing,
            }) catch |err| {
                self.noteHostFailure(err);
                self.journal.revert_to_snapshot(snapshot_id);
                try self.database.revert_to_snapshot(db_snapshot_id);
                self.access_list.revert(access_mark);
                return CallResult.failed(retained);
            };
            if (!result.success) self.access_list.revert(access_mark);

            result.gas_left += retained;
            result.created_address = if (result.success) contract_address else null;
            return result;
        }

        /// A failed result that hands `trace` on to the caller.
        fn failedWithTrace(trace: ?call_result_module.ExecutionTrace) CallResult {
            var failure = CallResult.failed(0);
            failure.trace = trace;
            return failure;
        }

        fn executeCreateInternal(self: *Self, args: struct {
            caller: primitives.Address,
            value: u256,
            init_code: []const u8,
            init_code_hash: ?[32]u8 = null,
            gas_left: u64,
            contract_address: primitives.Address,
            snapshot_id: Journal.SnapshotIdType,
            db_snapshot_id: u64,
            existing: ?Account,
        }) !CallResult {
            try self.created_contracts.mark_created(args.contract_address);
            // execution-specs process_create_message: from Spurious Dragon (EIP-161) the new
            // account's nonce becomes 1 before the value transfer and init code run, so a
            // CREATE inside the init code derives its address from nonce 1 and leaves 2.
            if (comptime eip161_active) {
                var created = args.existing orelse Account.zero();
                try self.journal.record_nonce_change(args.snapshot_id, args.contract_address, created.nonce);
                created.nonce += 1;
                try self.database.set_account(args.contract_address.bytes, created);
            }
            if (args.value > 0) {
                self.transferWithBalanceChecks(
                    args.caller,
                    args.contract_address,
                    args.value,
                    args.snapshot_id,
                ) catch |err| {
                    self.noteHostFailure(err);
                    self.journal.revert_to_snapshot(args.snapshot_id);
                    try self.database.revert_to_snapshot(args.db_snapshot_id);
                    return CallResult.failed(0);
                };
            }
            var init_gas_left = args.gas_left;
            if (comptime eip8037_active) {
                if (!self.chargeStateGasU64(eips.EIP8037_NEW_ACCOUNT_STATE_GAS, &init_gas_left)) {
                    self.journal.revert_to_snapshot(args.snapshot_id);
                    try self.database.revert_to_snapshot(args.db_snapshot_id);
                    return CallResult.failed(0);
                }
            }
            var result = self.execute_init_code(
                args.init_code,
                args.init_code_hash,
                init_gas_left,
                args.contract_address,
                args.caller,
                args.value,
                args.snapshot_id,
            ) catch |err| {
                log.debug("execute_init_code failed with error: {}", .{err});
                self.noteHostFailure(err);
                self.journal.revert_to_snapshot(args.snapshot_id);
                try self.database.revert_to_snapshot(args.db_snapshot_id);
                return CallResult.failed(0);
            };
            // The trace of the init code is allocated with `self.allocator`. Every
            // result returned below carries it; an error frees it.
            errdefer if (result.trace) |*trace| trace.deinit();
            if (!result.success) {
                log.debug("Init code execution failed, success=false", .{});
                self.journal.revert_to_snapshot(args.snapshot_id);
                try self.database.revert_to_snapshot(args.db_snapshot_id);
                return result;
            }
            var contract_account = self.database.get_account(args.contract_address.bytes) catch |err| {
                self.noteHostFailure(err);
                self.journal.revert_to_snapshot(args.snapshot_id);
                try self.database.revert_to_snapshot(args.db_snapshot_id);
                return failedWithTrace(result.trace);
            } orelse Account.zero();
            if (args.existing == null) {
                try self.journal.record_account_created(args.snapshot_id, args.contract_address);
            }
            var deployed_code: ?struct { hash: [32]u8, bytes: []const u8 } = null;
            if (result.output.len > 0) {
                // EIP-3541: Reject new contract code starting with the 0xEF byte
                if (config.eips.eip_3541_should_reject_create_with_ef_bytecode(result.output)) {
                    self.journal.revert_to_snapshot(args.snapshot_id);
                    try self.database.revert_to_snapshot(args.db_snapshot_id);
                    return failedWithTrace(result.trace);
                }
                // EIP-170: reject deployed code exceeding the chain's configured max code size
                // (Spurious Dragon+; defaults to 24 KiB on Ethereum, 32 KiB on Polygon Ahmedabad+,
                // 128 KiB on Monad; unbounded on earlier forks).
                const max_code_size: usize = if (comptime config.eips.is_eip_active(170))
                    config.max_bytecode_size
                else
                    0xFFFFFF;
                if (result.output.len > max_code_size) {
                    self.journal.revert_to_snapshot(args.snapshot_id);
                    try self.database.revert_to_snapshot(args.db_snapshot_id);
                    return failedWithTrace(result.trace);
                }
                // EIP-2 / EIP-8037: charge code-deposit gas (200/byte pre-Amsterdam; 1,530/byte
                // state gas from reservoir first on Amsterdam+). When remaining gas cannot cover
                // it, Homestead+ fails creation; Frontier deploys empty code without charging.
                const deposit_cost: u64 = if (comptime eip8037_active)
                    @as(u64, @intCast(result.output.len)) *| eips.EIP8037_CODE_DEPOSIT_PER_BYTE
                else
                    @as(u64, @intCast(result.output.len)) * primitives.GasConstants.CreateDataGas;
                const deposit_paid = if (comptime eip8037_active)
                    self.chargeStateGasU64(deposit_cost, &result.gas_left)
                else blk: {
                    if (result.gas_left >= deposit_cost) {
                        result.gas_left -= deposit_cost;
                        break :blk true;
                    }
                    break :blk false;
                };
                if (deposit_paid) {
                    const stored_hash = if (comptime @hasDecl(Db, "set_code_and_slice")) blk: {
                        const stored = self.database.set_code_and_slice(result.output) catch |err| {
                            self.noteHostFailure(err);
                            self.journal.revert_to_snapshot(args.snapshot_id);
                            try self.database.revert_to_snapshot(args.db_snapshot_id);
                            return failedWithTrace(result.trace);
                        };
                        deployed_code = .{ .hash = stored.hash, .bytes = stored.bytes };
                        break :blk stored.hash;
                    } else self.database.set_code(result.output) catch |err| {
                        self.noteHostFailure(err);
                        self.journal.revert_to_snapshot(args.snapshot_id);
                        try self.database.revert_to_snapshot(args.db_snapshot_id);
                        return failedWithTrace(result.trace);
                    };
                    try self.journal.record_code_change(
                        args.snapshot_id,
                        args.contract_address,
                        contract_account.code_hash,
                    );
                    contract_account.code_hash = stored_hash;
                } else if (comptime config.eips.is_eip_active(2)) {
                    self.journal.revert_to_snapshot(args.snapshot_id);
                    try self.database.revert_to_snapshot(args.db_snapshot_id);
                    return failedWithTrace(result.trace);
                }
            }
            self.database.set_account(args.contract_address.bytes, contract_account) catch |err| {
                self.noteHostFailure(err);
                self.journal.revert_to_snapshot(args.snapshot_id);
                try self.database.revert_to_snapshot(args.db_snapshot_id);
                return failedWithTrace(result.trace);
            };
            if (comptime @hasDecl(Db, "rememberCode")) {
                if (deployed_code) |dep| {
                    self.database.rememberCode(args.contract_address.bytes, dep.hash, dep.bytes);
                }
            }

            // The creation's snapshot stays open: `inner_call` commits it once the
            // result below exists and the caller's return data is stored, so a
            // failure after this point still undoes the deployment.
            // `result.output` is already allocated in `call_arena`; adopt it directly.
            var final_result = CallResult.success_adopting(result.gas_left, result.output);
            final_result.trace = result.trace;
            return final_result;
        }

        /// The trace of the whole transaction, built when the top-level frame ends. The
        /// tracer accumulates nested frames' steps, so nested frames build none (their
        /// results are consumed by the calling handler and would leak a copy).
        inline fn topLevelTrace(self: *Self) !?@import("frame/call_result.zig").ExecutionTrace {
            if (comptime !tracing_enabled) return null;
            if (self.depth != 1) return null;
            return try convertTracerToExecutionTrace(self.allocator, &self.tracer);
        }

        /// Convert tracer data to ExecutionTrace format
        fn convertTracerToExecutionTrace(
            allocator: std.mem.Allocator,
            tracer: anytype,
        ) !@import("frame/call_result.zig").ExecutionTrace {
            const call_result = @import("frame/call_result.zig");

            if (!@hasField(@TypeOf(tracer.*), "steps")) {
                log.debug("convertTracerToExecutionTrace: No steps field", .{});
                return call_result.ExecutionTrace{
                    .steps = &[_]call_result.TraceStep{},
                    .allocator = allocator,
                };
            }

            const tracer_steps = tracer.steps.items;
            if (tracer_steps.len == 0) {
                return call_result.ExecutionTrace{
                    .steps = &[_]call_result.TraceStep{},
                    .allocator = allocator,
                };
            }
            log.debug("convertTracerToExecutionTrace: Converting {d} tracer steps", .{tracer_steps.len});

            const shared_pool = if (@hasField(@TypeOf(tracer.*), "stack_pool")) tracer.stack_pool else null;
            var owns_steps_slice = true;
            const trace_steps: []call_result.TraceStep = if (shared_pool) |pool| blk: {
                if (pool.count() == 1) {
                    if (pool.trace_steps_buf.len < tracer_steps.len) {
                        const new_buf = try allocator.alloc(call_result.TraceStep, tracer_steps.len);
                        if (pool.trace_steps_buf.len > 0) {
                            (pool.trace_steps_allocator orelse pool.allocator).free(pool.trace_steps_buf);
                        }
                        pool.trace_steps_buf = new_buf;
                        pool.trace_steps_allocator = allocator;
                    }
                    owns_steps_slice = false;
                    break :blk pool.trace_steps_buf[0..tracer_steps.len];
                }
                break :blk try allocator.alloc(call_result.TraceStep, tracer_steps.len);
            } else try allocator.alloc(call_result.TraceStep, tracer_steps.len);

            for (tracer_steps, 0..) |tracer_step, i| {
                trace_steps[i] = call_result.TraceStep{
                    .pc = @intCast(tracer_step.pc),
                    .opcode = tracer_step.opcode,
                    .opcode_name = tracer_step.opcode_name,
                    .gas = @intCast(tracer_step.gas_before),
                    .depth = tracer_step.depth,
                    .mem_size = @intCast(tracer_step.memory_size_before),
                    .gas_cost = tracer_step.gas_cost,
                    .stack = tracer_step.stack_before,
                    .memory = &.{}, // Memory capture omitted for performance - add if debugging requires it
                    .storage_reads = &.{},
                    .storage_writes = &.{},
                };
            }

            if (shared_pool) |pool| pool.retain();

            return call_result.ExecutionTrace{
                .steps = trace_steps,
                .allocator = allocator,
                .shared_stack_pool = shared_pool,
                .flat_backed = true,
                .owns_steps_slice = owns_steps_slice,
            };
        }

        /// Result of analyzing code once: validated bytecode, its dispatch schedule and
        /// the jump table into that schedule. Built in the call arena for one frame, or
        /// owned by the `DispatchCache` and shared by every frame that runs the code.
        /// `AllocationError` is the host running out of memory. `AnalysisInvariant` is a
        /// defect of the analysis itself (a fusion spanning basic blocks, a jump table
        /// that rejects a JUMPDEST, a validation bitmap shorter than the code): the two
        /// are reported apart so that a logic error is never mistaken for memory pressure.
        const AnalysisError = error{
            InvalidOpcode,
            InvalidJumpDestination,
            CodeTooLarge,
            AllocationError,
            AnalysisInvariant,
        };

        const Analysis = struct {
            /// The dispatch schedule, with the jump table into it
            /// (`schedule.jump_table`).
            schedule: Frame.Dispatch.DispatchSchedule,

            /// Analyze `code`. The result keeps pointing at `code`, which must outlive it.
            ///
            /// Validation builds a per-byte bitmap of the code (instruction starts,
            /// JUMPDESTs, fusion candidates). Only schedule construction reads it, so
            /// it is freed before this returns: an analysis holds the schedule and
            /// its jump table, nothing per code byte.
            fn init(allocator: std.mem.Allocator, code: []const u8, tracer: anytype) AnalysisError!Analysis {
                // Without a tracer to report to, the schedule is built from the raw
                // code in one pass: no validation pass and no per-byte bitmap.
                if (comptime @TypeOf(tracer) == @TypeOf(null)) {
                    const schedule = Frame.Dispatch.initFromCode(
                        Bytecode,
                        allocator,
                        code,
                        &Frame.opcode_handlers,
                    ) catch |err| {
                        return switch (err) {
                            // Code too long for the configured program counter fails
                            // its call; it is not a failure of the host.
                            error.CodeTooLarge => error.CodeTooLarge,
                            error.OutOfMemory => error.AllocationError,
                            else => invariant: {
                                log.warn(
                                    "Dispatch.initFromCode failed: {s} (code_len={}, fusion={})",
                                    .{ @errorName(err), code.len, config.enable_fusion },
                                );
                                break :invariant error.AnalysisInvariant;
                            },
                        };
                    };
                    return .{ .schedule = schedule };
                }
                var bytecode = Bytecode.initWithTracer(allocator, code, tracer) catch |e| {
                    return switch (e) {
                        error.InvalidOpcode => error.InvalidOpcode,
                        error.InvalidJumpDestination => error.InvalidJumpDestination,
                        error.TruncatedPush => error.InvalidOpcode,
                        // Code too long for the configured program counter fails
                        // its call; it is not a failure of the host.
                        error.InitcodeTooLarge => error.CodeTooLarge,
                        error.OutOfMemory => error.AllocationError,
                    };
                };
                defer bytecode.deinit();

                const schedule = Frame.Dispatch.DispatchSchedule.init(
                    allocator,
                    bytecode,
                    &Frame.opcode_handlers,
                    tracer,
                ) catch |err| {
                    log.warn(
                        "DispatchSchedule.init failed: {s} (code_len={}, fusion={})",
                        .{ @errorName(err), code.len, config.enable_fusion },
                    );
                    return switch (err) {
                        error.OutOfMemory => error.AllocationError,
                        // Every other failure is a broken invariant of the analysis
                        // itself (a fusion across a block boundary, a jump table that
                        // does not match its code), never memory pressure.
                        else => error.AnalysisInvariant,
                    };
                };
                return .{ .schedule = schedule };
            }

            fn deinit(self: *Analysis) void {
                self.schedule.deinit();
            }
        };

        /// Analyses of deployed code, keyed by code hash.
        ///
        inline fn activeDispatch(self: *Self) *DispatchCache {
            if (comptime config.borrow_dispatch_cache) return self.borrowed_dispatch orelse &self.dispatch_cache;
            return &self.dispatch_cache;
        }

        /// A call to a contract whose code hash is cached skips bytecode validation,
        /// schedule construction and jump table construction entirely. Entries are
        /// allocated from the EVM's general allocator, not the call arena, so they
        /// survive across calls and transactions, and each entry owns a copy of its
        /// code so that it stays valid when the database drops the code (a reverted
        /// deployment, a discarded simulation).
        ///
        /// Init code and code without a stored hash (an EIP-7702 designator) are never
        /// cached.
        ///
        /// The cache holds at most `max_entries` analyses and `max_bytes` bytes of
        /// them. A new analysis that does not fit evicts one entry at a time, never
        /// the whole cache, so code that is called again and again stays cached
        /// while other code passes through:
        /// - A hit marks its entry as referenced.
        /// - Eviction probes random slots. A referenced entry loses its mark and is
        ///   spared by that eviction (second chance); an unreferenced entry that no
        ///   frame runs is the victim. When the probes find none, one sweep takes
        ///   the first evictable entry, sparing referenced entries while it can.
        /// - An entry that a running frame uses (`pins != 0`) is never evicted. When
        ///   every entry is in use, the new code is analyzed in the call arena for
        ///   its one frame.
        ///
        /// Random victims matter for code that is called in a cycle longer than the
        /// cache. Evicting in insertion or least-recently-used order then removes
        /// each entry just before its next call, and every call misses. With random
        /// victims most of the cycle stays cached. The generator has a fixed seed:
        /// the cache changes how fast a call runs, never its result.
        pub const DispatchCache = struct {
            pub const max_entries = config.dispatch_cache_entries;

            /// A slot index, or `no_hint`. Two bytes each, so a new cache clears
            /// 512 bytes of hints instead of 4 KiB.
            const Hint = u16;
            const no_hint = std.math.maxInt(Hint);

            comptime {
                if (max_entries > no_hint) @compileError("dispatch_cache_entries must be below 65536");
            }
            /// Most bytes of code and analysis the cache keeps.
            pub const max_bytes = config.dispatch_cache_bytes;
            /// Random slots probed for a victim before the sweep.
            const eviction_probes = 16;

            /// Table hash of a keccak256 code hash: its first eight bytes. A digest is
            /// uniformly distributed already; equality still compares all 32 bytes.
            pub const CodeHashContext = struct {
                pub fn hash(_: @This(), key: [32]u8) u64 {
                    return std.mem.readInt(u64, key[0..8], .little);
                }
                pub fn eql(_: @This(), a: [32]u8, b: [32]u8) bool {
                    return std.mem.eql(u8, &a, &b);
                }
            };

            /// Set of free slot indexes as 64-bit words: bit `i` of word `w` is slot
            /// `w * 64 + i`. Taking a free slot is one count-trailing-zeros per word
            /// (four words for the default 256 entries).
            pub const FreeSlots = struct {
                pub const word_count = (max_entries + 63) / 64;
                words: [word_count]u64,

                /// Every slot free.
                pub fn initFull() FreeSlots {
                    var words: [word_count]u64 = undefined;
                    for (&words, 0..) |*word, index| word.* = verified_ops.slotBitmapFullWord(max_entries, index);
                    return .{ .words = words };
                }

                /// Lowest free slot, or null when none is free. Does not take it.
                pub fn lowest(self: *const FreeSlots) ?usize {
                    for (self.words, 0..) |word, index| {
                        if (verified_ops.slotBitmapLowest(word)) |bit| return index * 64 + bit;
                    }
                    return null;
                }

                pub fn isFree(self: *const FreeSlots, slot: usize) bool {
                    return self.words[slot / 64] & verified_ops.slotBitmapMask(slot) != 0;
                }

                /// Mark `slot` in use.
                pub fn take(self: *FreeSlots, slot: usize) void {
                    invariant.assert(self.isFree(slot), "FreeSlots: taking a slot that is already in use");
                    self.words[slot / 64] = verified_ops.slotBitmapTake(self.words[slot / 64], slot);
                }

                /// Mark `slot` free.
                pub fn release(self: *FreeSlots, slot: usize) void {
                    invariant.assert(!self.isFree(slot), "FreeSlots: releasing a slot that is already free");
                    self.words[slot / 64] = verified_ops.slotBitmapRelease(self.words[slot / 64], slot);
                }

                /// Number of free slots.
                pub fn count(self: *const FreeSlots) usize {
                    var total: usize = 0;
                    for (self.words) |word| total += @popCount(word);
                    return total;
                }
            };

            pub const Entry = struct {
                /// Copy of the code the analysis points into. Empty for a block
                /// schedule, which stores every operand inline and reads the code
                /// of the frame that publishes a block.
                code: []const u8,
                /// Length of the code the entry was made for.
                code_len: usize,
                /// The whole schedule, in builds that analyze code up front.
                analysis: if (cold_tier0_enabled) void else Analysis,
                /// The schedule built block by block, in builds that start in Tier 0.
                /// It grows while frames run it; `release` accounts for the growth.
                blocks: if (cold_tier0_enabled) Baseline.Blocks else void,
                /// Number of running frames that execute this entry.
                pins: u32,
                /// Hash the entry is stored under.
                hash: [32]u8,
                /// Bytes of code and analysis the entry holds.
                bytes: usize,
                /// Index in `slots`. Null for an analysis that was too large to
                /// cache: `release` destroys it when its last frame ends.
                slot: ?usize,
                /// Set by a hit, cleared when eviction passes the entry over.
                referenced: bool,
                /// Cold Tier 0 executions served through this entry's shared `JumpDests`
                /// bitmap before promoting non-looping contracts into Tier 1 emission.
                tier0_calls: u16 = 0,
                /// Number of the eviction that last cleared `referenced`. That
                /// eviction does not take the entry, however often it probes it.
                spared_by: u64,
            };

            /// Direct-mapped tag filter size for cold calls in Tier 0.
            const seen_cold_len: usize = if (max_entries >= 1024) 8192 else 64;
            /// Number of cold calls before admitting a contract into `DispatchCache`
            /// to share its `JumpDests` bitmap across subsequent calls.
            const cold_admit_calls: u32 = 2;
            /// Additional cached-JumpDests Tier 0 calls in large caches (block replay)
            /// before emitting Tier 1 blocks for non-looping contracts.
            const tier1_admit_calls: u16 = if (max_entries >= 1024) 64 else 0;
            /// Use geometric 32 KiB..2 MiB slabs for large block-replay caches to avoid
            /// SmpAllocator 64 KiB slab trimming churn, while keeping small single-tx
            /// caches on the backing allocator's thread-local freelists (zero mmap per tx).
            const use_slab_pool: bool = cold_tier0_enabled and max_entries >= 1024;

            /// Direct-mapped code-hash hint table length (power of two).
            const hint_len: usize = if (max_entries >= 1024) 2048 else 256;
            inline fn hintIndex(hash: [32]u8) usize {
                return std.mem.readInt(u16, hash[0..2], .little) & (hint_len - 1);
            }

            /// Hints never own a pointer. Eviction clears the authoritative slot,
            /// and slot reuse must match the full hash before a frame can pin it.
            /// Lazily initialized on first cache admission so cold `Evm` construction
            /// skips writing the hint table.
            hints: [hint_len]Hint = undefined,
            hints_initialized: bool = false,

            /// Single-contract fast filter + lazily-initialized direct-mapped table for
            /// cold calls in Tier 0 (top 30 bits = hash tag, low 2 bits = call count).
            seen_first_hash: if (cold_tier0_enabled) u64 else void = if (cold_tier0_enabled) 0 else {},
            seen_first_count: if (cold_tier0_enabled) u8 else void = if (cold_tier0_enabled) 0 else {},
            seen_cold_initialized: if (cold_tier0_enabled) bool else void = if (cold_tier0_enabled) false else {},
            seen_cold: if (cold_tier0_enabled) [seen_cold_len]u32 else void = if (cold_tier0_enabled) undefined else {},

            /// Cached entries by code hash. The key is a keccak256 digest, so its
            /// first eight bytes serve as the table hash (`CodeHashContext`).
            entries: std.HashMapUnmanaged([32]u8, *Entry, CodeHashContext, std.hash_map.default_max_load_percentage),
            /// Every cached entry, at the index its `slot` names. Lazily allocated on
            /// first admission so cold `Evm` construction stays small and skips zeroing it.
            slots: []?*Entry,
            /// One bit per slot, set while the slot is free. Lazily initialized inside
            /// `ensureSlots` on first cache admission.
            free_slots: FreeSlots,
            /// Sum of `bytes` over the cached entries.
            bytes: usize,
            /// Runtime ceiling on retained bytes; defaults to comptime `max_bytes`.
            byte_limit: usize,
            /// State of the xorshift64 generator that picks eviction probes.
            random_state: u64,
            allocator: std.mem.Allocator,
            /// Refcounted bump-slab pool backing cached `BlockSchedule` allocations.
            slab_pool: SlabPool,
            /// Calls served from the cache.
            hits: u64,
            /// Calls that had to analyze their code.
            misses: u64,
            /// Entries removed to make room for another.
            evictions: u64,
            /// Calls of `evictOne`; numbers the evictions for `Entry.spared_by`.
            eviction_attempts: u64,

            pub fn init(allocator: std.mem.Allocator) DispatchCache {
                var cache: DispatchCache = undefined;
                cache.initInPlace(allocator);
                return cache;
            }

            pub fn initInPlace(self: *DispatchCache, allocator: std.mem.Allocator) void {
                self.hints_initialized = false;
                if (comptime cold_tier0_enabled) {
                    self.seen_first_hash = 0;
                    self.seen_first_count = 0;
                    self.seen_cold_initialized = false;
                }
                self.entries = .empty;
                self.slots = &.{};
                self.bytes = 0;
                self.byte_limit = max_bytes;
                self.random_state = 0x9E3779B97F4A7C15;
                self.allocator = allocator;
                self.slab_pool = SlabPool.init(allocator);
                self.hits = 0;
                self.misses = 0;
                self.evictions = 0;
                self.eviction_attempts = 0;
            }

            pub fn deinit(self: *DispatchCache) void {
                var it = self.entries.valueIterator();
                while (it.next()) |entry| self.destroyEntry(entry.*);
                self.entries.deinit(self.allocator);
                if (self.slots.len > 0) self.allocator.free(self.slots);
                self.slab_pool.deinit();
            }

            fn ensureSlotsFor(self: *DispatchCache, needed_slot: usize) AnalysisError!void {
                if (self.slots.len == 0) {
                    const cap = @min(max_entries, @max(@as(usize, 16), needed_slot + 1));
                    const table = self.allocator.alloc(?*Entry, cap) catch return error.AllocationError;
                    @memset(table, null);
                    self.slots = table;
                    self.free_slots = FreeSlots.initFull();
                    @memset(&self.hints, no_hint);
                    self.hints_initialized = true;
                    return;
                }
                if (needed_slot < self.slots.len) return;
                const cap = @min(max_entries, @max(self.slots.len * 2, needed_slot + 1));
                const grown = self.allocator.alloc(?*Entry, cap) catch return error.AllocationError;
                @memcpy(grown[0..self.slots.len], self.slots);
                @memset(grown[self.slots.len..], null);
                self.allocator.free(self.slots);
                self.slots = grown;
            }

            fn destroyEntry(self: *DispatchCache, entry: *Entry) void {
                if (comptime cold_tier0_enabled) entry.blocks.deinit() else entry.analysis.deinit();
                self.allocator.free(entry.code);
                const entry_alloc = if (comptime use_slab_pool) self.slab_pool.allocator() else self.allocator;
                entry_alloc.destroy(entry);
            }

            /// Number of cached analyses.
            pub fn count(self: *const DispatchCache) usize {
                return self.entries.count();
            }

            /// True when an analysis is cached under `hash`.
            pub fn contains(self: *const DispatchCache, hash: [32]u8) bool {
                return self.entries.contains(hash);
            }

            fn nextRandom(self: *DispatchCache) u64 {
                var state = self.random_state;
                state ^= state << 13;
                state ^= state >> 7;
                state ^= state << 17;
                self.random_state = state;
                return state;
            }

            /// Remove the cached entry in `index` from the cache and free it.
            fn evictSlot(self: *DispatchCache, index: usize) void {
                const entry = self.slots[index].?;
                invariant.assert(entry.pins == 0, "DispatchCache: evicting an entry a running frame uses");
                invariant.assert(entry.slot == index, "DispatchCache: entry slot does not match its index");
                invariant.assert(self.bytes >= entry.bytes, "DispatchCache: byte total below an entry's bytes");
                self.slots[index] = null;
                self.free_slots.release(index);
                self.bytes -= entry.bytes;
                self.evictions += 1;
                const removed = self.entries.remove(entry.hash);
                // Every slot's entry is in the map under its own hash.
                if (!removed) log.warn("Dispatch cache: slot {d} held an entry the map did not", .{index});
                self.destroyEntry(entry);
            }

            /// Evict one entry that no running frame uses. Returns false when every
            /// entry is in use.
            fn evictOne(self: *DispatchCache) bool {
                const len = self.slots.len;
                if (len == 0) return false;
                self.eviction_attempts += 1;
                const attempt = self.eviction_attempts;
                var probe: usize = 0;
                while (probe < eviction_probes) : (probe += 1) {
                    const index: usize = @intCast(self.nextRandom() % len);
                    const entry = self.slots[index] orelse continue;
                    if (entry.pins != 0) continue;
                    if (entry.referenced) {
                        entry.referenced = false;
                        entry.spared_by = attempt;
                        continue;
                    }
                    if (entry.spared_by == attempt) continue;
                    self.evictSlot(index);
                    return true;
                }
                // The probes met only empty, pinned or spared slots. Sweep once for
                // an entry this eviction has not spared, then for any entry that is
                // not in use.
                const first: usize = @intCast(self.nextRandom() % len);
                for ([_]bool{ false, true }) |take_spared| {
                    var offset: usize = 0;
                    while (offset < len) : (offset += 1) {
                        const index = (first + offset) % len;
                        const entry = self.slots[index] orelse continue;
                        if (entry.pins != 0) continue;
                        if (!take_spared and (entry.referenced or entry.spared_by == attempt)) continue;
                        self.evictSlot(index);
                        return true;
                    }
                }
                return false;
            }

            /// Lowest free slot, in O(1). Null when every slot holds an entry.
            fn freeSlot(self: *const DispatchCache) ?usize {
                return self.free_slots.lowest();
            }

            /// Bytes `analysis` and its copy of the code hold: the entry, the code,
            /// the schedule (which stores every PUSH operand inline) and the jump
            /// table. The validation bitmap is gone by the time an analysis exists.
            fn analysisBytes(code: []const u8, analysis: *const Analysis) usize {
                return @sizeOf(Entry) + code.len +
                    std.mem.sliceAsBytes(analysis.schedule.items).len +
                    analysis.schedule.jump_table.byteSize();
            }

            /// Look up and pin an already-cached entry without allocating on a miss.
            inline fn lookupOnly(self: *DispatchCache, hash: [32]u8, code_len: usize) ?*Entry {
                if (self.entries.count() == 0) return null;
                const entry = self.entries.get(hash) orelse return null;
                if (entry.code_len != code_len) return null;
                entry.pins += 1;
                entry.referenced = true;
                self.hits += 1;
                return entry;
            }

            /// Returns true once `hash` has reached `cold_admit_calls` cold executions;
            /// otherwise records its tag/count and returns false so 1-shot cold calls
            /// skip `DispatchCache` / `BlockSchedule` allocation and table zeroing.
            inline fn seenColdBefore(self: *DispatchCache, hash: [32]u8) bool {
                const raw = std.mem.readInt(u64, hash[0..8], .little);
                const full_tag = raw | 1;
                if (!self.seen_cold_initialized) {
                    if (self.seen_first_hash == 0) {
                        self.seen_first_hash = full_tag;
                        self.seen_first_count = 1;
                        return false;
                    }
                    if (self.seen_first_hash == full_tag) {
                        self.seen_first_count +|= 1;
                        return self.seen_first_count >= cold_admit_calls;
                    }
                    return self.spillSeenCold(raw);
                }
                return self.probeSeenCold(raw);
            }

            noinline fn spillSeenCold(self: *DispatchCache, raw: u64) bool {
                @memset(&self.seen_cold, 0);
                self.seen_cold_initialized = true;
                const prev = self.seen_first_hash;
                const prev_idx: usize = @intCast(prev & (seen_cold_len - 1));
                const prev_tag: u32 = (@as(u32, @truncate(prev >> 32)) & ~@as(u32, 0xF)) | 0x10;
                self.seen_cold[prev_idx] = prev_tag | @min(@as(u32, self.seen_first_count), 15);
                return self.probeSeenCold(raw);
            }

            inline fn probeSeenCold(self: *DispatchCache, raw: u64) bool {
                const idx: usize = @intCast(raw & (seen_cold_len - 1));
                const tag: u32 = (@as(u32, @truncate(raw >> 32)) & ~@as(u32, 0xF)) | 0x10;
                const prev = self.seen_cold[idx];
                if ((prev & ~@as(u32, 0xF)) == tag) {
                    const count_next = @min((prev & 0xF) + 1, 15);
                    self.seen_cold[idx] = tag | count_next;
                    return count_next >= cold_admit_calls;
                }
                self.seen_cold[idx] = tag | 1;
                return false;
            }

            /// The pinned analysis of `code`, stored under `hash`: the cached one, or a
            /// new one that is cached now. Null when the code cannot be cached at the
            /// moment (the cache is full of entries in use), in which case the caller
            /// analyzes the code itself. Every non-null result needs one `release`.
            fn acquire(self: *DispatchCache, hash: [32]u8, code: []const u8, tracer: anytype) AnalysisError!?*Entry {
                if (self.entries.get(hash)) |entry| {
                    // The database stores code under its keccak256, so equal hashes mean
                    // equal code. A length mismatch means the hash was not derived from
                    // this code; such code is not served from, or added to, the cache.
                    if (entry.code_len != code.len) return null;
                    entry.pins += 1;
                    entry.referenced = true;
                    self.hits += 1;
                    return entry;
                }
                self.misses += 1;

                // One entry makes room for one entry. Evict before analyzing, so that
                // a cache full of entries in use costs no analysis here.
                if (self.entries.count() >= max_entries and !self.evictOne()) return null;
                if (self.slots.len == 0) try self.ensureSlotsFor(0);
                const slot = self.freeSlot() orelse return null;
                try self.ensureSlotsFor(slot);
                invariant.assert(slot < self.slots.len, "DispatchCache: free slot beyond the slot table");

                const entry_alloc = if (comptime use_slab_pool) self.slab_pool.allocator() else self.allocator;
                const entry = entry_alloc.create(Entry) catch return error.AllocationError;
                errdefer entry_alloc.destroy(entry);
                if (comptime cold_tier0_enabled) return self.admitBlocks(entry, hash, code.len, slot);
                const owned_code = self.allocator.dupe(u8, code) catch return error.AllocationError;
                errdefer self.allocator.free(owned_code);
                var analysis = try Analysis.init(self.allocator, owned_code, tracer);
                errdefer analysis.deinit();

                const bytes = analysisBytes(owned_code, &analysis);
                entry.* = .{
                    .code = owned_code,
                    .code_len = owned_code.len,
                    .analysis = analysis,
                    .blocks = {},
                    .pins = 1,
                    .hash = hash,
                    .bytes = bytes,
                    .slot = null,
                    .referenced = false,
                    .spared_by = 0,
                };

                // Keep the cache within its byte budget. An analysis that still does
                // not fit runs its frame uncached and is freed by `release`.
                while (self.bytes + bytes > self.byte_limit) {
                    if (bytes > self.byte_limit or !self.evictOne()) return entry;
                }

                self.entries.put(self.allocator, hash, entry) catch return error.AllocationError;
                entry.slot = slot;
                self.slots[slot] = entry;
                self.free_slots.take(slot);
                self.bytes += bytes;
                invariant.assert(self.entries.count() <= max_entries, "DispatchCache: entry count exceeds max_entries");
                invariant.assert(self.bytes <= max_bytes, "DispatchCache: byte total exceeds max_bytes");
                return entry;
            }

            /// Cache an empty block schedule for code of `code_len` bytes in `slot`,
            /// pinned once. The schedule holds no blocks yet: the frames that run
            /// the code publish them. Takes ownership of `entry`.
            fn admitBlocks(
                self: *DispatchCache,
                entry: *Entry,
                hash: [32]u8,
                code_len: usize,
                slot: usize,
            ) AnalysisError!?*Entry {
                const block_alloc = if (comptime use_slab_pool) self.slab_pool.allocator() else self.allocator;
                var blocks = Baseline.Blocks.init(block_alloc, code_len) catch |err| return switch (err) {
                    error.AllocationError => error.AllocationError,
                    // Code too long for a block table fails its call, like code too
                    // long for the program counter.
                    error.AnalysisInvariant => error.CodeTooLarge,
                };
                errdefer blocks.deinit();
                const bytes = @sizeOf(Entry) + blocks.byteSize();
                entry.* = .{
                    .code = &.{},
                    .code_len = code_len,
                    .analysis = {},
                    .blocks = blocks,
                    .pins = 1,
                    .hash = hash,
                    .bytes = bytes,
                    .slot = slot,
                    .referenced = false,
                    .spared_by = 0,
                };
                self.entries.put(self.allocator, hash, entry) catch return error.AllocationError;
                self.slots[slot] = entry;
                self.free_slots.take(slot);
                self.bytes += bytes;
                invariant.assert(self.entries.count() <= max_entries, "DispatchCache: entry count exceeds max_entries");
                while (self.bytes > self.byte_limit) {
                    if (!self.evictOne()) break;
                }
                return entry;
            }

            /// Unpin an entry returned by `acquire`.
            fn release(self: *DispatchCache, entry: *Entry) void {
                invariant.assert(entry.pins > 0, "DispatchCache: releasing an entry that is not pinned");
                entry.pins -= 1;
                if (entry.pins == 0 and entry.slot == null) {
                    @branchHint(.cold);
                    return self.destroyEntry(entry);
                }
                if (comptime !cold_tier0_enabled) return;
                // The frame may have published blocks. Account for them only on growth.
                const bytes = @sizeOf(Entry) + entry.blocks.byteSize();
                if (bytes != entry.bytes) {
                    @branchHint(.unlikely);
                    self.bytes = self.bytes - entry.bytes + bytes;
                    entry.bytes = bytes;
                    while (self.bytes > self.byte_limit) {
                        if (!self.evictOne()) break;
                    }
                }
            }

            /// Totals over every cached block schedule.
            pub const BlockStats = struct {
                /// Cached codes, and their code bytes.
                codes: usize = 0,
                code_bytes: usize = 0,
                /// Block entries visited at least once, and published blocks.
                seen_blocks: usize = 0,
                ready_blocks: usize = 0,
                /// Code bytes the published blocks cover.
                covered_bytes: usize = 0,
                /// Bytes of published schedule items, and all bytes the schedules hold.
                schedule_bytes: usize = 0,
                retained_bytes: usize = 0,
            };

            /// Walk the cache and total its block schedules. For reports; O(cache).
            pub fn blockStats(self: *const DispatchCache) BlockStats {
                var stats: BlockStats = .{};
                if (comptime !cold_tier0_enabled) return stats;
                for (self.slots) |maybe_entry| {
                    const entry = maybe_entry orelse continue;
                    stats.codes += 1;
                    stats.code_bytes += entry.code_len;
                    stats.seen_blocks += entry.blocks.seenCount();
                    stats.ready_blocks += entry.blocks.readyCount();
                    stats.covered_bytes += entry.blocks.covered_bytes;
                    stats.schedule_bytes += entry.blocks.published_items * @sizeOf(Frame.Dispatch.Item);
                    stats.retained_bytes += @sizeOf(Entry) + entry.blocks.byteSize();
                }
                return stats;
            }
        };

        pub const PromotedSchedule = struct {
            blocks: *Baseline.Blocks,
            cached_entry: ?*anyopaque,
            local_owned: bool,
        };

        /// Lazily promote an uncached cold frame that hit a repeating jump target
        /// into a `BlockSchedule` (`dispatch_cache` when hashed, or `local_blocks`).
        pub fn promoteColdSchedule(
            self: *Self,
            address: primitives.Address,
            code_hash: ?[32]u8,
            code: []const u8,
            local_blocks: *Baseline.Blocks,
            scratch: std.mem.Allocator,
        ) Baseline.Blocks.Error!PromotedSchedule {
            if (comptime cold_tier0_enabled) {
                if (code_hash) |hash| {
                    const entry = self.activeDispatch().acquire(hash, code, null) catch |err| return switch (err) {
                        error.AllocationError => error.AllocationError,
                        else => error.AnalysisInvariant,
                    };
                    if (entry) |hit| {
                        _ = address;
                        self.activeDispatch().hints[DispatchCache.hintIndex(hash)] = if (hit.slot) |slot| @intCast(slot) else DispatchCache.no_hint;
                        return .{ .blocks = &hit.blocks, .cached_entry = @ptrCast(hit), .local_owned = false };
                    }
                }
            }
            local_blocks.* = try Baseline.Blocks.init(scratch, code.len);
            return .{ .blocks = local_blocks, .cached_entry = null, .local_owned = true };
        }

        pub fn releasePromotedSchedule(self: *Self, entry_ptr: *anyopaque) void {
            const entry: *DispatchCache.Entry = @ptrCast(@alignCast(entry_ptr));
            self.activeDispatch().release(entry);
        }

        const FrameTermination = error{ Stop, Return, SelfDestruct };

        /// Copy `frame.output_data` (which points directly into `frame.memory`) out
        /// before the frame is destroyed. Outputs up to 64 bytes go into the inline
        /// return buffer with zero heap or arena allocation; larger outputs live in
        /// `call_arena`.
        inline fn copyFrameOutput(self: *Self, out: []const u8) ![]const u8 {
            if (out.len == 0) return &.{};
            if (out.len <= self.inline_return.len) {
                const buf = self.simulation_return orelse &self.inline_return;
                @memcpy(buf[0..out.len], out);
                return buf[0..out.len];
            }
            return self.getCallArenaAllocator().dupe(u8, out) catch return error.AllocationError;
        }

        fn handleFrameRevert(self: *Self, frame: *const Frame) !CallResult {
            @branchHint(.cold);
            var execution_trace = try self.topLevelTrace();
            errdefer if (execution_trace) |*trace| trace.deinit();

            const gas_left: u64 = @intCast(@max(frame.gas_remaining, 0));
            const output = try self.copyFrameOutput(frame.output_data);
            var result = CallResult.revert_adopting(gas_left, output);
            result.trace = execution_trace;
            return result;
        }

        fn handleFrameHalt(self: *Self, err: anyerror, code_len: usize, gas: u64) !CallResult {
            @branchHint(.cold);
            const reason: call_result_module.HaltReason = switch (err) {
                error.OutOfGas => .out_of_gas,
                error.InvalidOpcode => .invalid_instruction,
                error.UndefinedOpcode => .undefined_instruction,
                error.InvalidJump => .bad_jump_destination,
                error.StackUnderflow => .stack_underflow,
                error.StackOverflow => .stack_overflow,
                error.WriteProtection => .static_mode_violation,
                error.OutOfBounds, error.ReturnDataNotAvailable => .invalid_memory_access,
                error.AllocationError => .out_of_memory,
                else => .failure,
            };
            switch (err) {
                error.InvalidOpcode,
                error.UndefinedOpcode,
                error.InvalidJump,
                error.OutOfGas,
                error.OutOfBounds,
                error.StackUnderflow,
                error.StackOverflow,
                error.ReturnDataNotAvailable,
                error.WriteProtection,
                => log.debug(
                    "Frame execution halted: {s} (code_len={}, gas={}, depth={})",
                    .{ @errorName(err), code_len, gas, self.depth },
                ),
                else => {
                    const is_speculative_abort = if (comptime @hasField(Db, "dependency"))
                        (self.database.dependency != null or
                            if (self.database.failure) |f| (f == error.Dependency or f == error.Stale) else false)
                    else
                        false;
                    if (is_speculative_abort) {
                        log.debug(
                            "Frame execution aborted speculatively: {s} (code_len={}, gas={}, depth={})",
                            .{ @errorName(err), code_len, gas, self.depth },
                        );
                    } else {
                        log.warn(
                            "Frame execution failed with error: {s} (code_len={}, gas={}, depth={})",
                            .{ @errorName(err), code_len, gas, self.depth },
                        );
                    }
                    if (isHostFailure(err)) {
                        self.failHost(if (err == error.AllocationError) error.OutOfMemory else err);
                    } else {
                        self.noteHostFailure(err);
                    }
                },
            }
            var failure = CallResult.failedWithReason(0, reason);
            failure.trace = try self.topLevelTrace();
            return failure;
        }

        /// Run `frame` on `schedule` from its start. Null when the handler chain
        /// returned without an exit value, which no schedule does.
        fn runSchedule(frame: *Frame, schedule: *const Frame.Dispatch.DispatchSchedule, code: []const u8) ?Frame.Error {
            frame.interpret(schedule, &schedule.jump_table, code) catch |err| return err;
            return null;
        }

        /// Execute an EVMC-style pre-funded message frame directly without
        /// re-transferring `value` (per EVMC v12, the host transfers `msg->value`
        /// before calling `vm->execute`). Preserves `is_static`, `value` (even
        /// on DELEGATECALL at depth 0), and initial `depth`.
        pub fn executePreFundedFrame(
            self: *Self,
            code_bytes: []const u8,
            input: []const u8,
            gas: u64,
            address: primitives.Address,
            caller: primitives.Address,
            value: u256,
            is_static: bool,
            initial_depth: u11,
        ) CallResult {
            return self.executePreFundedCode(
                .{ .bytes = code_bytes, .hash = null },
                input,
                gas,
                address,
                caller,
                value,
                is_static,
                initial_depth,
            );
        }

        /// Execute code whose optional hash the caller obtained from the same bytes.
        pub fn executePreFundedCode(
            self: *Self,
            code: Code,
            input: []const u8,
            gas: u64,
            address: primitives.Address,
            caller: primitives.Address,
            value: u256,
            is_static: bool,
            initial_depth: u11,
        ) CallResult {
            if (initial_depth > config.max_call_depth) return CallResult.failed(gas);
            const saved_depth = self.depth;
            self.depth = initial_depth;
            defer self.depth = saved_depth;
            if (comptime @hasDecl(Db, "evmc_call")) {
                if (self.database.hasHost()) {
                    const result = self.execute_frame(
                        code,
                        input,
                        gas,
                        address,
                        caller,
                        value,
                        is_static,
                        0,
                    ) catch |err| {
                        self.noteHostFailure(err);
                        return CallResult.failed(0);
                    };
                    self.tracer.assert(result.gas_left <= gas, "executePreFundedCode: frame returned more gas than it had");
                    return result;
                }
            }
            const snapshot_id = self.journal.create_snapshot() catch |err| {
                self.noteHostFailure(err);
                return CallResult.failed(0);
            };
            const db_snapshot_id = self.database.create_snapshot() catch |err| {
                self.noteHostFailure(err);
                self.journal.revert_to_snapshot(snapshot_id);
                return CallResult.failed(0);
            };
            const result = self.execute_frame(
                code,
                input,
                gas,
                address,
                caller,
                value,
                is_static,
                snapshot_id,
            ) catch |err| {
                self.noteHostFailure(err);
                self.journal.revert_to_snapshot(snapshot_id);
                self.database.revert_to_snapshot(db_snapshot_id) catch |rev_err| self.noteHostFailure(rev_err);
                return CallResult.failed(0);
            };
            self.tracer.assert(result.gas_left <= gas, "executePreFundedCode: frame returned more gas than it had");
            if (result.success) {
                self.database.commit_snapshot(db_snapshot_id) catch |err| {
                    self.noteHostFailure(err);
                    return CallResult.failed(0);
                };
            } else {
                self.journal.revert_to_snapshot(snapshot_id);
                self.database.revert_to_snapshot(db_snapshot_id) catch |err| self.noteHostFailure(err);
            }
            return result;
        }

        /// Execute a frame. Builds that start in Tier 0 (`cold_tier0_enabled`) run
        /// `Baseline.execute` on the code's block schedule: the cached one, or one
        /// in the call arena for code without a hash or a cache full of running
        /// entries. Every other build runs `Frame.interpret` on the whole schedule.
        const JitWorkFrame = struct {
            saved_child_gas: u64 = 0,
            saved_child_ticks: u64 = 0,
            start_ticks: u64 = 0,
            saved: bool = false,
            active_parent: bool = false,
            active_self: bool = false,
            timed: bool = false,
        };

        pub inline fn activeJit(self: *Self) ?*JitBridge {
            if (comptime !config.enable_jit) return null;
            if (comptime config.borrow_jit_bridge) return self.borrowed_jit;
            return &self.jit_bridge;
        }

        inline fn beginJitWorkBeforeLookup(self: *Self) JitWorkFrame {
            if (comptime !config.enable_jit) return .{};
            if (self.jit_uncompiled_ancestors > 0) {
                @branchHint(.unlikely);
                const bridge = self.activeJit() orelse return .{};
                if (!bridge.tracksWork()) return .{};
                const wf_timed = bridge.tracksTicks();
                const wf = JitWorkFrame{
                    .saved_child_gas = self.jit_child_gas,
                    .saved_child_ticks = self.jit_child_ticks,
                    .start_ticks = if (wf_timed) jit_cache_mod.readTicks() else 0,
                    .saved = true,
                    .active_parent = true,
                    .active_self = false,
                    .timed = wf_timed,
                };
                self.jit_child_gas = 0;
                self.jit_child_ticks = 0;
                return wf;
            }
            return .{};
        }

        inline fn enterUncompiledJitWork(self: *Self, wf: *JitWorkFrame, has_hash: bool, code_len: usize) void {
            if (comptime !config.enable_jit) return;
            if (!has_hash) return;
            const bridge = self.activeJit() orelse return;
            if (!bridge.eligibleForWorkTracking(code_len)) return;
            if (!wf.saved) {
                wf.saved_child_gas = self.jit_child_gas;
                wf.saved_child_ticks = self.jit_child_ticks;
                self.jit_child_gas = 0;
                self.jit_child_ticks = 0;
                wf.saved = true;
                if (bridge.tracksTicks()) {
                    wf.timed = true;
                    wf.start_ticks = jit_cache_mod.readTicks();
                }
            }
            self.jit_uncompiled_ancestors += 1;
            wf.active_self = true;
        }

        inline fn finishJitWork(
            self: *Self,
            wf: *JitWorkFrame,
            code_hash: ?[32]u8,
            code_len: usize,
            total_gas: u64,
        ) void {
            if (comptime !config.enable_jit) return;
            if (!wf.saved) return;
            const total_ticks: u64 = if (wf.timed) jit_cache_mod.readTicks() -| wf.start_ticks else 0;
            const self_gas = total_gas -| self.jit_child_gas;
            const self_ticks = total_ticks -| self.jit_child_ticks;
            const record_self = wf.active_self;
            if (record_self) {
                self.tracer.assert(self.jit_uncompiled_ancestors > 0, "finishJitWork: ancestor count underflow");
                self.jit_uncompiled_ancestors -= 1;
                wf.active_self = false;
            }
            if (wf.active_parent) {
                self.jit_child_gas = wf.saved_child_gas +| total_gas;
                self.jit_child_ticks = wf.saved_child_ticks +| total_ticks;
            } else {
                self.jit_child_gas = wf.saved_child_gas;
                self.jit_child_ticks = wf.saved_child_ticks;
            }
            wf.active_parent = false;
            wf.saved = false;
            if (record_self) {
                if (code_hash) |hash| {
                    if (self.activeJit()) |bridge| {
                        bridge.recordInterpretedWork(self.allocator, hash, code_len, self_gas, self_ticks);
                    }
                }
            }
        }

        inline fn abortJitWork(self: *Self, wf: *JitWorkFrame) void {
            if (comptime !config.enable_jit) return;
            if (!wf.saved) return;
            if (wf.active_self) {
                self.tracer.assert(self.jit_uncompiled_ancestors > 0, "abortJitWork: ancestor count underflow");
                self.jit_uncompiled_ancestors -= 1;
                wf.active_self = false;
            }
            self.jit_child_gas = wf.saved_child_gas;
            self.jit_child_ticks = wf.saved_child_ticks;
            wf.active_parent = false;
            wf.saved = false;
        }

        // ====================================================================
        // Frame Execution Engine (Tier 0 / Tier 1 / Native JIT)
        // ====================================================================

        fn execute_frame(
            self: *Self,
            code: Code,
            input: []const u8,
            gas: u64,
            address: primitives.Address,
            caller: primitives.Address,
            value: u256,
            is_static: bool,
            snapshot_id: Journal.SnapshotIdType,
        ) !CallResult {
            log.debug(
                "EVM.execute_frame: Starting frame, code_len={}, gas={}, depth={}",
                .{ code.bytes.len, gas, self.depth },
            );
            const prev_snapshot = self.current_snapshot_id;
            self.current_snapshot_id = snapshot_id;
            defer self.current_snapshot_id = prev_snapshot;

            self.depth += 1;
            defer if (self.depth > 0) {
                self.depth -= 1;
            };
            try self.setCallStackAt(
                self.depth - 1,
                CallStackEntry{ .caller = caller, .value = value, .is_static = is_static },
            );
            self.clear_return_data();

            const gas_cast = std.math.cast(Frame.GasType, gas) orelse return error.GasExceedsFrameCapacity;
            const arena_allocator = self.getCallArenaAllocator();
            const stack_buffer = self.frame_stacks.acquire() catch |err| {
                self.failHost(err);
                return error.AllocationError;
            };
            defer self.frame_stacks.release();
            const evm_ptr: *anyopaque = @ptrCast(self);
            var inline_backing: Frame.Memory.InlineBacking = undefined;
            var frame: Frame = undefined;
            try frame.initBorrowedInPlace(stack_buffer, &inline_backing, gas_cast, caller, value, input, evm_ptr);
            frame.contract_address = address;
            defer frame.deinitBorrowedInPlace(&inline_backing, arena_allocator);

            // The transaction's entry frame warms its own address. A nested frame's
            // address is warm already: CALL-family opcodes access their target before
            // they call, CREATE pre-warms the new address, and DELEGATECALL and
            // CALLCODE run in the address of the frame that is executing.
            // Hosted EVMC delegates all EIP-2929 account warmth to `host.access_account`.
            if (comptime eip2929_active) {
                const evmc_hosted = (comptime @hasDecl(Db, "hasHost")) and self.database.hasHost();
                if (self.depth == 1 and !evmc_hosted) _ = try self.access_list.access_address(address);
            }

            const audit_tok: usize = if (comptime config.enable_jit_audit)
                (if (self.jit_audit) |rec| rec.beginFrame(
                    if (code.bytes.len == 0) null else code.hash,
                    code.bytes.len,
                    address.bytes,
                    gas,
                    @intCast(self.depth),
                ) else 0)
            else
                0;
            var audit_closed: bool = false;
            defer if (comptime config.enable_jit_audit) {
                if (!audit_closed) {
                    if (self.jit_audit) |rec| rec.abortFrame(audit_tok);
                }
            };
            var my_compile_event: jit_audit_mod.CompileEvent = .{};
            var jit_work: JitWorkFrame = if (comptime config.enable_jit) self.beginJitWorkBeforeLookup() else .{};
            defer if (comptime config.enable_jit) self.abortJitWork(&jit_work);

            // Tier 2: hot code runs natively on this frame and ends with the same
            // statuses as `Frame.interpret`.
            if (comptime config.enable_jit) {
                const skip_jit = self.skip_next_jit_lookup;
                self.skip_next_jit_lookup = false;
                if (self.activeJit()) |bridge| {
                    if (!skip_jit) {
                        if (comptime config.enable_jit_audit) {
                            const compiled_opt = bridge.acquireProgram(self.allocator, code.bytes, code.hash);
                            my_compile_event = bridge.last_compile_event;
                            if (compiled_opt) |compiled| {
                                defer bridge.unpin(compiled);
                                const jit_status = bridge.executePinned(compiled, &frame, code.bytes);
                                const rev = jit_status == error.REVERT;
                                const halted = !(jit_status == error.Stop or jit_status == error.SelfDestruct or jit_status == error.Return or rev);
                                const gleft: u64 = if (halted) 0 else @intCast(@max(frame.gas_remaining, 0));
                                self.finishJitWork(&jit_work, null, 0, gas -| gleft);
                                if (self.jit_audit) |rec| {
                                    rec.endFrame(audit_tok, gleft, true, my_compile_event, rev, halted, .general);
                                    audit_closed = true;
                                }
                                switch (jit_status) {
                                    error.REVERT => return self.handleFrameRevert(&frame),
                                    error.Stop, error.SelfDestruct, error.Return => {
                                        const raw: []const u8 = if (jit_status == error.Return) frame.output_data else &.{};
                                        const output = try self.copyFrameOutput(raw);
                                        var native = CallResult.success_adopting(
                                            @intCast(@max(frame.gas_remaining, 0)),
                                            output,
                                        );
                                        native.trace = try self.topLevelTrace();
                                        return native;
                                    },
                                    else => return self.handleFrameHalt(jit_status, code.bytes.len, gas),
                                }
                            }
                        } else {
                            if (bridge.tryExecute(self, &frame, code.bytes, code.hash)) |jit_status| {
                                const halted = !(jit_status == error.Stop or jit_status == error.SelfDestruct or jit_status == error.Return or jit_status == error.REVERT);
                                const gleft: u64 = if (halted) 0 else @intCast(@max(frame.gas_remaining, 0));
                                self.finishJitWork(&jit_work, null, 0, gas -| gleft);
                                switch (jit_status) {
                                    error.REVERT => return self.handleFrameRevert(&frame),
                                    error.Stop, error.SelfDestruct, error.Return => {
                                        const raw: []const u8 = if (jit_status == error.Return) frame.output_data else &.{};
                                        const output = try self.copyFrameOutput(raw);
                                        var native = CallResult.success_adopting(
                                            @intCast(@max(frame.gas_remaining, 0)),
                                            output,
                                        );
                                        native.trace = try self.topLevelTrace();
                                        return native;
                                    },
                                    else => return self.handleFrameHalt(jit_status, code.bytes.len, gas),
                                }
                            }
                        }
                    } else if (comptime config.enable_jit_audit) {
                        my_compile_event = bridge.last_compile_event;
                    }
                    self.enterUncompiledJitWork(&jit_work, code.hash != null, code.bytes.len);
                }
            }

            // Analysis reports to the tracer only in builds that have one. Without it
            // the analysis passes compile their tracer hooks, and the work that only
            // feeds them, away.
            const fits_pc = verified_ops.codeFitsPc(code.bytes.len, std.math.maxInt(Frame.PcType));
            const cached: ?*DispatchCache.Entry = cached: {
                if (comptime tracing_enabled) {
                    if (self.tracer.config.enable_debug_logging) break :cached null;
                }
                if (comptime cold_tier0_enabled) {
                    if (!fits_pc) break :cached null;
                }
                const hash = code.hash orelse break :cached null;
                const index = DispatchCache.hintIndex(hash);
                if (self.activeDispatch().hints_initialized) {
                    const hint = self.activeDispatch().hints[index];
                    if (hint != DispatchCache.no_hint) {
                        if (self.activeDispatch().slots[hint]) |entry| {
                            if (std.mem.eql(u8, &entry.hash, &hash) and entry.code_len == code.bytes.len) {
                                entry.pins += 1;
                                entry.referenced = true;
                                self.activeDispatch().hits += 1;
                                break :cached entry;
                            }
                        }
                    }
                }
                if (comptime cold_tier0_enabled) {
                    if (self.activeDispatch().lookupOnly(hash, code.bytes.len)) |hit| {
                        self.activeDispatch().hints[index] = if (hit.slot) |slot| @intCast(slot) else DispatchCache.no_hint;
                        break :cached hit;
                    }
                    if (!self.activeDispatch().seenColdBefore(hash)) break :cached null;
                }
                // The first call of a code caches its entry: an empty block schedule
                // in builds that start in Tier 0, the whole schedule otherwise.
                const entry = try self.activeDispatch().acquire(hash, code.bytes, null);
                if (entry) |hit| {
                    self.activeDispatch().hints[index] = if (hit.slot) |slot| @intCast(slot) else DispatchCache.no_hint;
                }
                break :cached entry;
            };
            defer if (cached) |entry| self.activeDispatch().release(entry);

            var frame_analysis: ?Analysis = null;
            defer if (frame_analysis) |*owned| owned.deinit();

            var termination_reason: ?FrameTermination = null;
            const status: ?Frame.Error = if (comptime cold_tier0_enabled) blocks: {
                // Warm fast path: when PC 0 is already published in the cached block
                // schedule, jump straight into Tier 1 without setting up `Baseline`'s
                // 3 KiB stack frame or `visit(0)` dispatch.
                if (cached) |entry| {
                    if (entry.blocks.start) |head| {
                        @branchHint(.likely);
                        frame.database = @ptrCast(self.database);
                        frame.code = code.bytes;
                        frame.blocks = @ptrCast(&entry.blocks);
                        const code_exit = handler_abi.enter(Frame, &frame, head);
                        if (entry.blocks.takeExit()) |left| {
                            @branchHint(.cold);
                            switch (Baseline.executeFromWithSentinel(
                                &frame,
                                code.bytes,
                                &entry.blocks,
                                &self.block_scratch,
                                arena_allocator,
                                left,
                                code.has_sentinel,
                            )) {
                                .exit => |exit| break :blocks handler_abi.errorFromExit(Frame.Error, exit),
                                .fault => |err| return err,
                            }
                        }
                        break :blocks handler_abi.errorFromExit(Frame.Error, code_exit);
                    }
                    if (comptime DispatchCache.tier1_admit_calls > 0) {
                        if (entry.blocks.ready == 0 and entry.tier0_calls < DispatchCache.tier1_admit_calls) {
                            entry.tier0_calls += 1;
                            switch (Baseline.executeColdWithSchedule(
                                &frame,
                                code.bytes,
                                &entry.blocks,
                                &self.block_scratch,
                                arena_allocator,
                                code.has_sentinel,
                            )) {
                                .exit => |exit| break :blocks handler_abi.errorFromExit(Frame.Error, exit),
                                .fault => |err| return err,
                            }
                        }
                    }
                    switch (Baseline.executeWithSentinel(&frame, code.bytes, &entry.blocks, &self.block_scratch, arena_allocator, code.has_sentinel)) {
                        .exit => |exit| break :blocks handler_abi.errorFromExit(Frame.Error, exit),
                        .fault => |err| return err,
                    }
                }
                // Uncached 1-shot cold call (or initcode): stay in pure Tier 0 with
                // zero `BlockSchedule` allocation; lazily promote if a loop repeats.
                switch (Baseline.executeCold(
                    &frame,
                    code.bytes,
                    .{
                        .address = address,
                        .code_hash = code.hash,
                        .allow_promote = fits_pc and !tracing_enabled,
                        .has_sentinel = code.has_sentinel,
                    },
                    &self.block_scratch,
                    arena_allocator,
                )) {
                    .exit => |exit| break :blocks handler_abi.errorFromExit(Frame.Error, exit),
                    .fault => |err| return err,
                }
            } else if (cached) |entry|
                runSchedule(&frame, &entry.analysis.schedule, entry.code)
            else uncached: {
                frame_analysis = if (comptime tracing_enabled)
                    try Analysis.init(arena_allocator, code.bytes, @as(?@TypeOf(&self.tracer), &self.tracer))
                else
                    try Analysis.init(arena_allocator, code.bytes, null);
                break :uncached runSchedule(&frame, &frame_analysis.?.schedule, code.bytes);
            };
            const code_bytes: []const u8 = code.bytes;
            if (comptime config.enable_jit) {
                if (self.activeJit()) |bridge| {
                    const burned: u64 = gas -| @as(u64, @intCast(@max(frame.gas_remaining, 0)));
                    bridge.recordGas(code_bytes, code.hash, burned);
                }
            }

            if (comptime config.enable_jit) {
                const halted = if (status) |st| !(st == error.Stop or st == error.Return or st == error.SelfDestruct or st == error.REVERT) else false;
                const gleft: u64 = if (halted) 0 else @intCast(@max(frame.gas_remaining, 0));
                self.finishJitWork(&jit_work, code.hash, code_bytes.len, gas -| gleft);
            }

            if (comptime config.enable_jit_audit) {
                if (self.jit_audit) |rec| {
                    const rev = if (status) |st| st == error.REVERT else false;
                    const halted = if (status) |st| !(st == error.Stop or st == error.Return or st == error.SelfDestruct or rev) else false;
                    const gleft: u64 = if (halted) 0 else @intCast(@max(frame.gas_remaining, 0));
                    rec.endFrame(audit_tok, gleft, false, my_compile_event, rev, halted, .general);
                    audit_closed = true;
                }
            }

            if (status) |err| switch (err) {
                error.Stop => termination_reason = error.Stop,
                error.Return => termination_reason = error.Return,
                error.SelfDestruct => termination_reason = error.SelfDestruct,
                error.REVERT => return self.handleFrameRevert(&frame),
                else => return self.handleFrameHalt(err, code_bytes.len, gas),
            };

            var execution_trace = try self.topLevelTrace();
            errdefer if (execution_trace) |*trace| trace.deinit();

            const gas_left: u64 = @intCast(@max(frame.gas_remaining, 0));
            const raw_out: []const u8 = if (termination_reason) |reason| switch (reason) {
                error.Stop, error.SelfDestruct => &.{},
                error.Return => frame.output_data,
            } else frame.output_data;

            const out_slice = try self.copyFrameOutput(raw_out);
            var result = CallResult.success_adopting(gas_left, out_slice);
            result.trace = execution_trace;
            return result;
        }

        /// Publish `out` directly into EVM return data and parent `out_buf` in a single
        /// pass while `frame.memory` is still live (zero `call_arena` allocation).
        inline fn publishNestedOutput(self: *Self, out: []const u8, out_buf: []u8) void {
            if (out.len == 0) {
                self.clear_return_data();
                return;
            }
            if (out.len <= self.inline_return.len) {
                const buf = self.simulation_return orelse &self.inline_return;
                @memcpy(buf[0..out.len], out);
                self.return_data = buf[0..out.len];
            } else {
                self.set_return_data(out) catch |err| {
                    @branchHint(.cold);
                    self.failHost(err);
                    self.clear_return_data();
                };
            }
            const copy_len = @min(out_buf.len, out.len);
            if (copy_len > 0) @memcpy(out_buf[0..copy_len], out[0..copy_len]);
        }

        /// Look up a cached `DispatchCache.Entry` via the code-hash hint (or map hit)
        /// without admitting new entries (returns null on cold miss). Indexing hints by
        /// `code_hash[0]` instead of execution address avoids proxy/diamond DELEGATECALL
        /// aliasing where multiple facets share the same `context_address`.
        inline fn lookupHintedDispatch(
            self: *Self,
            _: primitives.Address,
            code_hash: [32]u8,
            code_bytes: []const u8,
        ) ?*DispatchCache.Entry {
            const dispatch = self.activeDispatch();
            if (!dispatch.hints_initialized) return null;
            const index = DispatchCache.hintIndex(code_hash);
            const hint = dispatch.hints[index];
            if (hint != DispatchCache.no_hint) {
                if (dispatch.slots[hint]) |entry| {
                    if (std.mem.eql(u8, &entry.hash, &code_hash) and entry.code_len == code_bytes.len) {
                        entry.pins += 1;
                        entry.referenced = true;
                        dispatch.hits += 1;
                        return entry;
                    }
                }
            }
            if (dispatch.lookupOnly(code_hash, code_bytes.len)) |hit| {
                dispatch.hints[index] = if (hit.slot) |slot| @intCast(slot) else DispatchCache.no_hint;
                return hit;
            }
            return null;
        }

        /// Fallback helper for `executeNestedStaticCode` when the target is not yet
        /// warm/published or requires a large native stack.
        noinline fn nestedStaticFallback(
            self: *Self,
            caller: primitives.Address,
            to: primitives.Address,
            input: []const u8,
            gas: u64,
            out_buf: []u8,
            jit_already_checked: bool,
        ) NestedCallOutcome {
            if (comptime config.enable_jit) {
                self.skip_next_jit_lookup = jit_already_checked;
            }
            defer if (comptime config.enable_jit) {
                self.skip_next_jit_lookup = false;
            };
            var res = self.inner_call(.{ .staticcall = .{ .caller = caller, .to = to, .input = input, .gas = gas } });
            defer if (res.trace) |*trace| trace.deinit();
            const copy_len = @min(out_buf.len, res.output.len);
            if (copy_len > 0) @memcpy(out_buf[0..copy_len], res.output[0..copy_len]);
            return .{ .gas_left = res.gas_left, .success = res.success };
        }

        /// Execute a cached `DispatchCache.Entry` inside a nested call frame across
        /// both published Tier 1 schedules (`entry.blocks.start != null`) and cold
        /// Tier 0 schedules (`entry.blocks.start == null`), avoiding fallback through
        /// `inner_call` -> `performCallPreflight` -> `execute_frame` on calls 2..64.
        inline fn runNestedTier0OrTier1(
            self: *Self,
            frame: *Frame,
            code_bytes: []const u8,
            entry: *DispatchCache.Entry,
        ) handler_abi.ExitCode {
            const db_has_sentinel = @hasDecl(Db, "code_has_stop_sentinel") and Db.code_has_stop_sentinel;
            const arena_allocator = self.getCallArenaAllocator();
            if (entry.blocks.start) |head| {
                @branchHint(.likely);
                frame.database = @ptrCast(self.database);
                frame.code = code_bytes;
                frame.blocks = @ptrCast(&entry.blocks);
                const code_exit = handler_abi.enter(Frame, frame, head);
                if (entry.blocks.takeExit()) |left| {
                    @branchHint(.cold);
                    switch (Baseline.executeFromWithSentinel(
                        frame,
                        code_bytes,
                        &entry.blocks,
                        &self.block_scratch,
                        arena_allocator,
                        left,
                        db_has_sentinel,
                    )) {
                        .exit => |exit| return exit,
                        .fault => |err| {
                            self.noteHostFailure(err);
                            return .allocation_error;
                        },
                    }
                }
                return code_exit;
            }
            if (comptime DispatchCache.tier1_admit_calls > 0) {
                if (entry.blocks.ready == 0 and entry.tier0_calls < DispatchCache.tier1_admit_calls) {
                    entry.tier0_calls += 1;
                    switch (Baseline.executeColdWithSchedule(
                        frame,
                        code_bytes,
                        &entry.blocks,
                        &self.block_scratch,
                        arena_allocator,
                        db_has_sentinel,
                    )) {
                        .exit => |exit| return exit,
                        .fault => |err| {
                            self.noteHostFailure(err);
                            return .allocation_error;
                        },
                    }
                }
            }
            switch (Baseline.executeWithSentinel(
                frame,
                code_bytes,
                &entry.blocks,
                &self.block_scratch,
                arena_allocator,
                db_has_sentinel,
            )) {
                .exit => |exit| return exit,
                .fault => |err| {
                    self.noteHostFailure(err);
                    return .allocation_error;
                },
            }
        }

        /// Fast nested STATICCALL execution for warm non-precompile deployed code when
        /// `canSkipStaticSnapshot()` holds. Avoids `CallParams`/`CallResult` marshalling,
        /// `call_arena` output allocation, and duplicate `cachedCode` lookups. Cold
        /// (unpublished) callees fall back to `inner_call` without duplicating Tier 0
        /// or JIT admission checks.
        pub inline fn executeNestedStaticCode(
            self: *Self,
            caller: primitives.Address,
            to: primitives.Address,
            code_hash: [32]u8,
            code_bytes: []const u8,
            input: []const u8,
            gas: u64,
            out_buf: []u8,
        ) NestedCallOutcome {
            return self.executeNestedStaticCodeWithProg(caller, to, code_hash, code_bytes, input, gas, out_buf, null);
        }

        pub noinline fn executeNestedStaticCodeWithProg(
            self: *Self,
            caller: primitives.Address,
            to: primitives.Address,
            code_hash: [32]u8,
            code_bytes: []const u8,
            input: []const u8,
            gas: u64,
            out_buf: []u8,
            preloaded_prog: PreloadedJitProgram,
        ) NestedCallOutcome {
            if (self.native_stack_limit != 0 and @frameAddress() < self.native_stack_limit) {
                @branchHint(.cold);
                return self.nestedStaticFallback(caller, to, input, gas, out_buf, false);
            }
            const audit_tok: usize = if (comptime config.enable_jit_audit)
                (if (self.jit_audit) |rec| rec.beginFrame(
                    code_hash,
                    code_bytes.len,
                    to.bytes,
                    gas,
                    @intCast(self.depth + 1),
                ) else 0)
            else
                0;
            var audit_closed: bool = false;
            defer if (comptime config.enable_jit_audit) {
                if (!audit_closed) {
                    if (self.jit_audit) |rec| rec.abortFrame(audit_tok);
                }
            };
            var jit_work: JitWorkFrame = if (comptime config.enable_jit) self.beginJitWorkBeforeLookup() else .{};
            defer if (comptime config.enable_jit) self.abortJitWork(&jit_work);
            const jit_bridge_opt = self.activeJit();
            const jit_prog = if (comptime config.enable_jit) blk: {
                if (jit_bridge_opt) |bridge| {
                    if (preloaded_prog) |prog| {
                        bridge.pinAndHit(prog);
                        break :blk prog;
                    }
                    break :blk bridge.acquireProgram(self.allocator, code_bytes, code_hash);
                }
                break :blk null;
            } else null;
            const my_compile_event: jit_audit_mod.CompileEvent = if (comptime config.enable_jit and config.enable_jit_audit)
                (if (jit_bridge_opt) |bridge| bridge.last_compile_event else .{})
            else
                .{};
            defer if (comptime config.enable_jit) {
                if (jit_prog) |prog| {
                    if (jit_bridge_opt) |bridge| bridge.unpin(prog);
                }
            };
            const cached: ?*DispatchCache.Entry = if (jit_prog == null) blk: {
                const entry = self.lookupHintedDispatch(to, code_hash, code_bytes) orelse {
                    @branchHint(.cold);
                    if (comptime config.enable_jit) self.abortJitWork(&jit_work);
                    if (comptime config.enable_jit_audit) {
                        if (self.jit_audit) |rec| rec.abortFrame(audit_tok);
                        audit_closed = true;
                    }
                    return self.nestedStaticFallback(caller, to, input, gas, out_buf, true);
                };
                break :blk entry;
            } else null;
            defer if (cached) |entry| self.activeDispatch().release(entry);

            const gas_cast = std.math.cast(Frame.GasType, gas) orelse {
                self.failHost(error.GasExceedsFrameCapacity);
                return .{ .gas_left = 0, .success = false };
            };
            const access_mark = self.access_list.checkpoint();
            const touched_mark = self.consensus_touched.items.len;
            self.depth += 1;
            defer if (self.depth > 0) {
                self.depth -= 1;
            };
            self.setCallStackAt(self.depth - 1, .{ .caller = caller, .value = 0, .is_static = true }) catch |err| {
                self.failHost(err);
                return .{ .gas_left = 0, .success = false };
            };
            self.clear_return_data();
            const stack_buffer = self.frame_stacks.acquire() catch |err| {
                self.failHost(err);
                return .{ .gas_left = 0, .success = false };
            };
            defer self.frame_stacks.release();
            var inline_backing: Frame.Memory.InlineBacking = undefined;
            var frame: Frame = undefined;
            frame.initBorrowedInPlace(
                stack_buffer,
                &inline_backing,
                gas_cast,
                caller,
                0,
                input,
                @ptrCast(self),
            ) catch |err| {
                self.failHost(err);
                return .{ .gas_left = 0, .success = false };
            };
            frame.contract_address = to;
            defer frame.deinitBorrowedInPlace(&inline_backing, self.getCallArenaAllocator());

            const exit_code: handler_abi.ExitCode = exec: {
                if (comptime config.enable_jit) {
                    if (jit_prog) |prog| {
                        const status = jit_bridge_opt.?.executePinned(prog, &frame, code_bytes);
                        break :exec handler_abi.exitFromError(Frame.Error, status);
                    }
                    self.enterUncompiledJitWork(&jit_work, true, code_bytes.len);
                }
                const entry = cached.?;
                if (comptime cold_tier0_enabled) {
                    break :exec self.runNestedTier0OrTier1(&frame, code_bytes, entry);
                }
                const st = runSchedule(&frame, &entry.analysis.schedule, entry.code) orelse break :exec .stop;
                break :exec handler_abi.exitFromError(Frame.Error, st);
            };
            if (comptime config.enable_jit) {
                const halted = !(exit_code == .@"return" or exit_code == .stop or exit_code == .self_destruct or exit_code == .revert);
                const gleft: u64 = if (halted) 0 else @intCast(@max(frame.gas_remaining, 0));
                const burned = gas -| gleft;
                self.finishJitWork(&jit_work, if (jit_prog == null) code_hash else null, code_bytes.len, burned);
                if (jit_prog == null) {
                    if (jit_bridge_opt) |bridge| bridge.recordGas(code_bytes, code_hash, burned);
                }
            }
            if (comptime config.enable_jit_audit) {
                if (self.jit_audit) |rec| {
                    const rev = exit_code == .revert;
                    const halted = !(exit_code == .@"return" or exit_code == .stop or exit_code == .self_destruct or rev);
                    const gleft: u64 = if (halted) 0 else @intCast(@max(frame.gas_remaining, 0));
                    rec.endFrame(audit_tok, gleft, jit_prog != null, my_compile_event, rev, halted, .nested_static);
                    audit_closed = true;
                }
            }
            return self.finishNestedStaticFrame(&frame, exit_code, access_mark, touched_mark, out_buf);
        }

        fn finishNestedStaticFrame(
            self: *Self,
            frame: *const Frame,
            exit_code: handler_abi.ExitCode,
            access_mark: AccessList.Checkpoint,
            touched_mark: usize,
            out_buf: []u8,
        ) NestedCallOutcome {
            if (comptime @hasField(Db, "failure")) {
                if (self.database.failure) |err| self.failHost(err);
            }
            if (self.host_failure != null) {
                @branchHint(.cold);
                self.clear_return_data();
                self.revertTouches(touched_mark, true);
                self.access_list.revert(access_mark);
                return .{ .gas_left = 0, .success = false };
            }
            switch (exit_code) {
                .@"return" => {
                    @branchHint(.likely);
                    self.publishNestedOutput(frame.output_data, out_buf);
                    if (self.host_failure != null) {
                        self.revertTouches(touched_mark, true);
                        self.access_list.revert(access_mark);
                        return .{ .gas_left = 0, .success = false };
                    }
                    return .{ .gas_left = @intCast(@max(frame.gas_remaining, 0)), .success = true };
                },
                .stop, .self_destruct => {
                    self.clear_return_data();
                    return .{ .gas_left = @intCast(@max(frame.gas_remaining, 0)), .success = true };
                },
                .revert => {
                    @branchHint(.cold);
                    self.publishNestedOutput(frame.output_data, out_buf);
                    self.revertTouches(touched_mark, true);
                    self.access_list.revert(access_mark);
                    if (self.host_failure != null) return .{ .gas_left = 0, .success = false };
                    return .{ .gas_left = @intCast(@max(frame.gas_remaining, 0)), .success = false };
                },
                else => {
                    @branchHint(.cold);
                    const err = handler_abi.errorFromExit(Frame.Error, exit_code);
                    if (isHostFailure(err)) {
                        self.failHost(if (err == error.AllocationError) error.OutOfMemory else err);
                    }
                    self.clear_return_data();
                    self.revertTouches(touched_mark, true);
                    self.access_list.revert(access_mark);
                    return .{ .gas_left = 0, .success = false };
                },
            }
        }

        const NestedMutableKind = enum { call, delegatecall };

        const MutableCheckpoints = struct {
            state_gas: if (eip8037_active) StateGasCheckpoint else void,
            refund_before: u64,
            logs_before: usize,
            access_mark: AccessList.Checkpoint,
            destructions_mark: SelfDestruct.Checkpoint,
            created_mark: usize,
            touched_mark: usize,
            journal_mark: Journal.SnapshotIdType,
            database_depth: usize,
            stateful_mark: ?usize,
        };

        inline fn revertNestedMutable(self: *Self, cp: MutableCheckpoints, remaining: ?u64) NestedCallOutcome {
            self.journal.revert_to_snapshot(cp.journal_mark);
            self.database.revert_to_depth(cp.database_depth);
            self.statefulRevert(cp.stateful_mark);
            self.gas_refund_counter = cp.refund_before;
            self.rollbackLogs(cp.logs_before);
            self.self_destruct.revert(cp.destructions_mark);
            self.created_contracts.revert(cp.created_mark);
            self.revertTouches(cp.touched_mark, true);
            self.access_list.revert(cp.access_mark);
            var left: u64 = remaining orelse 0;
            if (comptime eip8037_active) self.restoreStateGasOnRevert(cp.state_gas, &left, remaining != null);
            return .{ .gas_left = left, .success = false };
        }

        noinline fn nestedMutableFallback(
            self: *Self,
            comptime kind: NestedMutableKind,
            caller: primitives.Address,
            exec_addr: primitives.Address,
            code_addr: primitives.Address,
            input: []const u8,
            gas: u64,
            out_buf: []u8,
            jit_already_checked: bool,
        ) NestedCallOutcome {
            if (comptime config.enable_jit) {
                self.skip_next_jit_lookup = jit_already_checked;
            }
            defer if (comptime config.enable_jit) {
                self.skip_next_jit_lookup = false;
            };
            const params: CallParams = switch (kind) {
                .call => .{ .call = .{ .caller = caller, .to = code_addr, .value = 0, .input = input, .gas = gas } },
                .delegatecall => .{ .delegatecall = .{
                    .caller = caller,
                    .to = code_addr,
                    .input = input,
                    .gas = gas,
                    .context_address = exec_addr,
                } },
            };
            var res = self.inner_call(params);
            defer if (res.trace) |*trace| trace.deinit();
            const copy_len = @min(out_buf.len, res.output.len);
            if (copy_len > 0) @memcpy(out_buf[0..copy_len], res.output[0..copy_len]);
            return .{ .gas_left = res.gas_left, .success = res.success };
        }

        fn executeNestedMutableCode(
            self: *Self,
            comptime kind: NestedMutableKind,
            caller: primitives.Address,
            exec_addr: primitives.Address,
            code_addr: primitives.Address,
            value: u256,
            code_hash: [32]u8,
            code_bytes: []const u8,
            input: []const u8,
            gas: u64,
            out_buf: []u8,
            preloaded_prog: PreloadedJitProgram,
        ) NestedCallOutcome {
            if (self.native_stack_limit != 0 and @frameAddress() < self.native_stack_limit) {
                @branchHint(.cold);
                return self.nestedMutableFallback(kind, caller, exec_addr, code_addr, input, gas, out_buf, false);
            }
            const audit_tok: usize = if (comptime config.enable_jit_audit)
                (if (self.jit_audit) |rec| rec.beginFrame(
                    code_hash,
                    code_bytes.len,
                    code_addr.bytes,
                    gas,
                    @intCast(self.depth + 1),
                ) else 0)
            else
                0;
            var audit_closed: bool = false;
            defer if (comptime config.enable_jit_audit) {
                if (!audit_closed) {
                    if (self.jit_audit) |rec| rec.abortFrame(audit_tok);
                }
            };
            var jit_work: JitWorkFrame = if (comptime config.enable_jit) self.beginJitWorkBeforeLookup() else .{};
            defer if (comptime config.enable_jit) self.abortJitWork(&jit_work);
            const jit_bridge_opt = self.activeJit();
            const jit_prog = if (comptime config.enable_jit) blk: {
                if (jit_bridge_opt) |bridge| {
                    if (preloaded_prog) |prog| {
                        bridge.pinAndHit(prog);
                        break :blk prog;
                    }
                    break :blk bridge.acquireProgram(self.allocator, code_bytes, code_hash);
                }
                break :blk null;
            } else null;
            const my_compile_event: jit_audit_mod.CompileEvent = if (comptime config.enable_jit and config.enable_jit_audit)
                (if (jit_bridge_opt) |bridge| bridge.last_compile_event else .{})
            else
                .{};
            defer if (comptime config.enable_jit) {
                if (jit_prog) |prog| {
                    if (jit_bridge_opt) |bridge| bridge.unpin(prog);
                }
            };
            const cached: ?*DispatchCache.Entry = if (jit_prog == null) blk: {
                const entry = self.lookupHintedDispatch(code_addr, code_hash, code_bytes) orelse {
                    @branchHint(.cold);
                    if (comptime config.enable_jit) self.abortJitWork(&jit_work);
                    if (comptime config.enable_jit_audit) {
                        if (self.jit_audit) |rec| rec.abortFrame(audit_tok);
                        audit_closed = true;
                    }
                    return self.nestedMutableFallback(kind, caller, exec_addr, code_addr, input, gas, out_buf, true);
                };
                break :blk entry;
            } else null;
            defer if (cached) |entry| self.activeDispatch().release(entry);

            const gas_cast = std.math.cast(Frame.GasType, gas) orelse {
                self.failHost(error.GasExceedsFrameCapacity);
                return .{ .gas_left = 0, .success = false };
            };

            const is_static = self.is_static_context();

            if (is_static) {
                const access_mark = self.access_list.checkpoint();
                const touched_mark = self.consensus_touched.items.len;
                self.depth += 1;
                defer if (self.depth > 0) {
                    self.depth -= 1;
                };
                self.setCallStackAt(
                    self.depth - 1,
                    .{ .caller = caller, .value = value, .is_static = true },
                ) catch |err| {
                    self.failHost(err);
                    return .{ .gas_left = 0, .success = false };
                };
                self.clear_return_data();
                const stack_buffer = self.frame_stacks.acquire() catch |err| {
                    self.failHost(err);
                    return .{ .gas_left = 0, .success = false };
                };
                defer self.frame_stacks.release();
                var inline_backing: Frame.Memory.InlineBacking = undefined;
                var frame: Frame = undefined;
                frame.initBorrowedInPlace(
                    stack_buffer,
                    &inline_backing,
                    gas_cast,
                    caller,
                    value,
                    input,
                    @ptrCast(self),
                ) catch |err| {
                    self.failHost(err);
                    return .{ .gas_left = 0, .success = false };
                };
                frame.contract_address = exec_addr;
                defer frame.deinitBorrowedInPlace(&inline_backing, self.getCallArenaAllocator());

                const exit_code: handler_abi.ExitCode = exec: {
                    if (comptime config.enable_jit) {
                        if (jit_prog) |prog| {
                            const status = jit_bridge_opt.?.executePinned(prog, &frame, code_bytes);
                            break :exec handler_abi.exitFromError(Frame.Error, status);
                        }
                        self.enterUncompiledJitWork(&jit_work, true, code_bytes.len);
                    }
                    const entry = cached.?;
                    if (comptime cold_tier0_enabled) {
                        break :exec self.runNestedTier0OrTier1(&frame, code_bytes, entry);
                    }
                    const st = runSchedule(&frame, &entry.analysis.schedule, entry.code) orelse break :exec .stop;
                    break :exec handler_abi.exitFromError(Frame.Error, st);
                };
                if (comptime config.enable_jit) {
                    const halted = !(exit_code == .@"return" or exit_code == .stop or exit_code == .self_destruct or exit_code == .revert);
                    const gleft: u64 = if (halted) 0 else @intCast(@max(frame.gas_remaining, 0));
                    const burned = gas -| gleft;
                    self.finishJitWork(&jit_work, if (jit_prog == null) code_hash else null, code_bytes.len, burned);
                    if (jit_prog == null) {
                        if (jit_bridge_opt) |bridge| bridge.recordGas(code_bytes, code_hash, burned);
                    }
                }
                if (comptime config.enable_jit_audit) {
                    if (self.jit_audit) |rec| {
                        const rev = exit_code == .revert;
                        const halted = !(exit_code == .@"return" or exit_code == .stop or exit_code == .self_destruct or rev);
                        const gleft: u64 = if (halted) 0 else @intCast(@max(frame.gas_remaining, 0));
                        rec.endFrame(
                            audit_tok,
                            gleft,
                            jit_prog != null,
                            my_compile_event,
                            rev,
                            halted,
                            .nested_mutable,
                        );
                        audit_closed = true;
                    }
                }
                return self.finishNestedStaticFrame(&frame, exit_code, access_mark, touched_mark, out_buf);
            }

            const stateful_mark = self.statefulSnapshot() catch |err| {
                @branchHint(.cold);
                self.failHost(err);
                return .{ .gas_left = 0, .success = false };
            };
            const cp: MutableCheckpoints = .{
                .state_gas = if (comptime eip8037_active) self.checkpointStateGas() else {},
                .refund_before = self.gas_refund_counter,
                .logs_before = self.logs.items.len,
                .access_mark = self.access_list.checkpoint(),
                .destructions_mark = self.self_destruct.checkpoint(),
                .created_mark = self.created_contracts.checkpoint(),
                .touched_mark = self.consensus_touched.items.len,
                .journal_mark = self.journal.next_snapshot_id,
                .database_depth = self.database.snapshot_depth(),
                .stateful_mark = stateful_mark,
            };
            const snapshot_id = self.journal.create_snapshot() catch |err| {
                self.statefulRevert(cp.stateful_mark);
                self.failHost(err);
                return .{ .gas_left = 0, .success = false };
            };
            _ = self.database.create_snapshot() catch |err| {
                self.journal.revert_to_snapshot(cp.journal_mark);
                self.statefulRevert(cp.stateful_mark);
                self.failHost(err);
                return .{ .gas_left = 0, .success = false };
            };
            const prev_snapshot = self.current_snapshot_id;
            self.current_snapshot_id = snapshot_id;
            defer self.current_snapshot_id = prev_snapshot;

            self.depth += 1;
            defer if (self.depth > 0) {
                self.depth -= 1;
            };
            self.setCallStackAt(self.depth - 1, .{ .caller = caller, .value = value, .is_static = false }) catch |err| {
                self.failHost(err);
                return self.revertNestedMutable(cp, null);
            };
            self.clear_return_data();
            const stack_buffer = self.frame_stacks.acquire() catch |err| {
                self.failHost(err);
                return self.revertNestedMutable(cp, null);
            };
            defer self.frame_stacks.release();
            var inline_backing: Frame.Memory.InlineBacking = undefined;
            var frame: Frame = undefined;
            frame.initBorrowedInPlace(
                stack_buffer,
                &inline_backing,
                gas_cast,
                caller,
                value,
                input,
                @ptrCast(self),
            ) catch |err| {
                self.failHost(err);
                return self.revertNestedMutable(cp, null);
            };
            frame.contract_address = exec_addr;
            defer frame.deinitBorrowedInPlace(&inline_backing, self.getCallArenaAllocator());

            const exit_code: handler_abi.ExitCode = exec: {
                if (comptime config.enable_jit) {
                    if (jit_prog) |prog| {
                        const status = jit_bridge_opt.?.executePinned(prog, &frame, code_bytes);
                        break :exec handler_abi.exitFromError(Frame.Error, status);
                    }
                    self.enterUncompiledJitWork(&jit_work, true, code_bytes.len);
                }
                const entry = cached.?;
                if (comptime cold_tier0_enabled) {
                    break :exec self.runNestedTier0OrTier1(&frame, code_bytes, entry);
                }
                const st = runSchedule(&frame, &entry.analysis.schedule, entry.code) orelse break :exec .stop;
                break :exec handler_abi.exitFromError(Frame.Error, st);
            };
            if (comptime config.enable_jit) {
                const halted = !(exit_code == .@"return" or exit_code == .stop or exit_code == .self_destruct or exit_code == .revert);
                const gleft: u64 = if (halted) 0 else @intCast(@max(frame.gas_remaining, 0));
                const burned = gas -| gleft;
                self.finishJitWork(&jit_work, if (jit_prog == null) code_hash else null, code_bytes.len, burned);
                if (jit_prog == null) {
                    if (jit_bridge_opt) |bridge| bridge.recordGas(code_bytes, code_hash, burned);
                }
            }
            if (comptime config.enable_jit_audit) {
                if (self.jit_audit) |rec| {
                    const rev = exit_code == .revert;
                    const halted = !(exit_code == .@"return" or exit_code == .stop or exit_code == .self_destruct or rev);
                    const gleft: u64 = if (halted) 0 else @intCast(@max(frame.gas_remaining, 0));
                    rec.endFrame(audit_tok, gleft, jit_prog != null, my_compile_event, rev, halted, .nested_mutable);
                    audit_closed = true;
                }
            }
            return self.finishNestedMutableFrame(&frame, exit_code, cp, out_buf);
        }

        fn finishNestedMutableFrame(
            self: *Self,
            frame: *const Frame,
            exit_code: handler_abi.ExitCode,
            cp: MutableCheckpoints,
            out_buf: []u8,
        ) NestedCallOutcome {
            if (comptime @hasField(Db, "failure")) {
                if (self.database.failure) |err| self.failHost(err);
            }
            if (self.host_failure != null) {
                @branchHint(.cold);
                self.clear_return_data();
                return self.revertNestedMutable(cp, null);
            }
            switch (exit_code) {
                .@"return" => {
                    @branchHint(.likely);
                    self.publishNestedOutput(frame.output_data, out_buf);
                    if (self.host_failure != null) {
                        return self.revertNestedMutable(cp, null);
                    }
                    self.database.commit_to_depth(cp.database_depth);
                    self.statefulCommit(cp.stateful_mark);
                    return .{ .gas_left = @intCast(@max(frame.gas_remaining, 0)), .success = true };
                },
                .stop, .self_destruct => {
                    self.clear_return_data();
                    self.database.commit_to_depth(cp.database_depth);
                    self.statefulCommit(cp.stateful_mark);
                    return .{ .gas_left = @intCast(@max(frame.gas_remaining, 0)), .success = true };
                },
                .revert => {
                    @branchHint(.cold);
                    self.publishNestedOutput(frame.output_data, out_buf);
                    const left: ?u64 = if (self.host_failure == null) @intCast(@max(frame.gas_remaining, 0)) else null;
                    return self.revertNestedMutable(cp, left);
                },
                else => {
                    @branchHint(.cold);
                    const err = handler_abi.errorFromExit(Frame.Error, exit_code);
                    if (isHostFailure(err)) {
                        self.failHost(if (err == error.AllocationError) error.OutOfMemory else err);
                    }
                    self.clear_return_data();
                    return self.revertNestedMutable(cp, null);
                },
            }
        }

        /// Fast nested zero-value CALL execution for warm non-precompile deployed code.
        pub inline fn executeNestedCallCode(
            self: *Self,
            caller: primitives.Address,
            to: primitives.Address,
            code_hash: [32]u8,
            code_bytes: []const u8,
            input: []const u8,
            gas: u64,
            out_buf: []u8,
        ) NestedCallOutcome {
            return self.executeNestedCallCodeWithProg(caller, to, code_hash, code_bytes, input, gas, out_buf, null);
        }

        pub noinline fn executeNestedCallCodeWithProg(
            self: *Self,
            caller: primitives.Address,
            to: primitives.Address,
            code_hash: [32]u8,
            code_bytes: []const u8,
            input: []const u8,
            gas: u64,
            out_buf: []u8,
            preloaded_prog: PreloadedJitProgram,
        ) NestedCallOutcome {
            return self.executeNestedMutableCode(.call, caller, to, to, 0, code_hash, code_bytes, input, gas, out_buf, preloaded_prog);
        }

        /// Fast nested DELEGATECALL execution for warm non-precompile deployed code.
        pub inline fn executeNestedDelegateCode(
            self: *Self,
            caller: primitives.Address,
            context_address: primitives.Address,
            to: primitives.Address,
            value: u256,
            code_hash: [32]u8,
            code_bytes: []const u8,
            input: []const u8,
            gas: u64,
            out_buf: []u8,
        ) NestedCallOutcome {
            return self.executeNestedDelegateCodeWithProg(
                caller,
                context_address,
                to,
                value,
                code_hash,
                code_bytes,
                input,
                gas,
                out_buf,
                null,
            );
        }

        pub noinline fn executeNestedDelegateCodeWithProg(
            self: *Self,
            caller: primitives.Address,
            context_address: primitives.Address,
            to: primitives.Address,
            value: u256,
            code_hash: [32]u8,
            code_bytes: []const u8,
            input: []const u8,
            gas: u64,
            out_buf: []u8,
            preloaded_prog: PreloadedJitProgram,
        ) NestedCallOutcome {
            return self.executeNestedMutableCode(
                .delegatecall,
                caller,
                context_address,
                to,
                value,
                code_hash,
                code_bytes,
                input,
                gas,
                out_buf,
                preloaded_prog,
            );
        }

        fn execute_init_code(
            self: *Self,
            code: []const u8,
            init_code_hash: ?[32]u8,
            gas: u64,
            address: primitives.Address,
            caller: primitives.Address,
            value: u256,
            snapshot_id: Journal.SnapshotIdType,
        ) !CallResult {
            // EIP-3860 (Shanghai+) caps init code at `config.max_initcode_size` (48 KiB default).
            // An opcode creation over the cap halts its caller before reaching this point and an
            // oversized creation transaction is invalid, so this is the last line of defense.
            // Earlier forks have no init code limit.
            if (comptime config.eips.is_eip_active(3860)) {
                if (code.len > config.max_initcode_size) {
                    log.debug("Init code too large: {} > {}", .{ code.len, config.max_initcode_size });
                    return CallResult.failed(0);
                }
            }
            const result = self.execute_frame(
                .{ .bytes = code, .hash = init_code_hash, .has_sentinel = false },
                &.{},
                gas,
                address,
                caller,
                value,
                false,
                snapshot_id,
            ) catch |err| {
                log.debug("execute_frame failed with error: {}", .{err});
                return err;
            };
            self.tracer.assert(result.gas_left <= gas, "execute_init_code: frame returned more gas than it had");
            return result;
        }

        /// The host failure behind a standard precompile's error, or null when the
        /// precompile rejected its input or its gas.
        ///
        /// - `OutOfMemory`: the host ran out of memory.
        /// - `TrustedSetupNotLoaded`: the host unloaded the KZG setup after
        ///   `executePrecompileInline` checked it, while the precompile ran.
        /// - `ExecutionError`: the BLS12-381 backend failed (a caught panic or a
        ///   failed allocation, FFI code 4). No standard precompile reports a
        ///   rejected input with this error.
        pub fn precompileHostFailure(err: anyerror) ?anyerror {
            return switch (err) {
                error.OutOfMemory, error.TrustedSetupNotLoaded => err,
                error.ExecutionError => error.PrecompileBackendFailure,
                else => null,
            };
        }

        /// Execute a precompile call (inlined)
        fn executePrecompileInline(
            self: *Self,
            address: primitives.Address,
            input: []const u8,
            gas: u64,
            is_static: bool,
            snapshot_id: Journal.SnapshotIdType,
        ) !CallResult {
            const audit_t0: u64 = if (comptime config.enable_jit_audit)
                (if (self.jit_audit != null) jit_audit_mod.nowNs() else 0)
            else
                0;
            const jit_track_precompile: bool = if (comptime config.enable_jit)
                self.jit_uncompiled_ancestors > 0
            else
                false;
            const jit_track_ticks: bool = if (comptime config.enable_jit)
                jit_track_precompile and (if (self.activeJit()) |bridge| bridge.tracksTicks() else false)
            else
                false;
            const jit_t0: u64 = if (comptime config.enable_jit)
                (if (jit_track_ticks) jit_cache_mod.readTicks() else 0)
            else
                0;
            const res = try self.executePrecompileInlineInner(address, input, gas, is_static, snapshot_id);
            self.tracer.assert(res.gas_left <= gas, "executePrecompileInline: returned gas > input gas");
            if (comptime config.enable_jit) {
                if (jit_track_precompile) {
                    if (jit_track_ticks) self.jit_child_ticks +|= jit_cache_mod.readTicks() -| jit_t0;
                    self.jit_child_gas +|= gas -| res.gas_left;
                }
            }
            if (comptime config.enable_jit_audit) {
                if (self.jit_audit) |rec| {
                    rec.recordPrecompile(jit_audit_mod.nowNs() -| audit_t0, gas -| res.gas_left);
                }
            }
            return res;
        }

        fn executePrecompileInlineInner(
            self: *Self,
            address: primitives.Address,
            input: []const u8,
            gas: u64,
            is_static: bool,
            snapshot_id: Journal.SnapshotIdType,
        ) !CallResult {
            _ = snapshot_id;
            _ = is_static;
            if (!isBuiltinPrecompileActive(address)) return CallResult.failed(0);

            // Without the trusted setup the point evaluation precompile cannot tell a
            // valid proof from an invalid one. Load it lazily on the first 0x0A call
            // unless the host explicitly unloaded it after this EVM was initialized.
            if (comptime config.eips.hardfork.isAtLeast(.CANCUN)) {
                if (address.equals(precompiles.POINT_EVALUATION_ADDRESS) and !kzg_setup.isInitialized()) {
                    if (comptime kzg_required) {
                        if (kzg_setup.deinitGeneration() != self.kzg_deinit_gen) {
                            return error.TrustedSetupNotLoaded;
                        }
                        kzg_setup.initPointEval() catch return error.TrustedSetupNotLoaded;
                    } else {
                        return error.TrustedSetupNotLoaded;
                    }
                }
            }

            if (address.equals(precompiles.ECRECOVER_ADDRESS)) {
                if (gas < precompiles.ecrecover.GAS) return CallResult.failed(0);
                const buf = self.simulation_return orelse &self.inline_return;
                const out = precompiles.ecrecover.executeInto(input, buf[0..32]);
                return CallResult{
                    .success = true,
                    .gas_left = gas - precompiles.ecrecover.GAS,
                    .output = out,
                };
            }

            if (address.equals(precompiles.SHA256_ADDRESS)) {
                const words: u64 = @as(u64, input.len / 32) + @intFromBool(input.len % 32 != 0);
                const gas_cost = precompiles.sha256.BASE_GAS + precompiles.sha256.PER_WORD_GAS * words;
                if (gas < gas_cost) return CallResult.failed(0);
                const buf = self.simulation_return orelse &self.inline_return;
                precompiles.sha256.hash(input, buf[0..32]);
                return CallResult{
                    .success = true,
                    .gas_left = gas - gas_cost,
                    .output = buf[0..32],
                };
            }

            if (address.equals(precompiles.IDENTITY_ADDRESS)) {
                const words: u64 = (@as(u64, input.len) + 31) >> 5;
                const gas_cost = precompiles.identity.BASE_GAS + precompiles.identity.PER_WORD_GAS * words;
                if (gas < gas_cost) return CallResult.failed(0);
                if (input.len == 0) {
                    return CallResult{
                        .success = true,
                        .gas_left = gas - gas_cost,
                        .output = &.{},
                    };
                }
                const dest = try self.acquireReturnSlice(input.len);
                if (input.ptr != dest.ptr) @memmove(dest, input);
                return CallResult{
                    .success = true,
                    .gas_left = gas - gas_cost,
                    .output = dest,
                };
            }

            if (comptime config.eips.hardfork.isAtLeast(.BYZANTIUM)) {
                if (address.equals(precompiles.ECADD_ADDRESS)) {
                    const gas_cost = comptime precompiles.bn254_add.gasCost(config.eips.hardfork);
                    if (gas < gas_cost) return CallResult.failed(0);
                    var input_buf: [128]u8 = undefined;
                    const in_ptr: *const [128]u8 = if (input.len >= 128) input[0..128] else blk: {
                        input_buf = @splat(0);
                        @memcpy(input_buf[0..input.len], input);
                        break :blk &input_buf;
                    };
                    const buf = self.simulation_return orelse &self.inline_return;
                    crypto.bn254.bn254Add(in_ptr, buf[0..64]) catch return CallResult.failed(0);
                    return CallResult{
                        .success = true,
                        .gas_left = gas - gas_cost,
                        .output = buf[0..64],
                    };
                }

                if (address.equals(precompiles.ECMUL_ADDRESS)) {
                    const gas_cost = comptime precompiles.bn254_mul.gasCost(config.eips.hardfork);
                    if (gas < gas_cost) return CallResult.failed(0);
                    var input_buf: [96]u8 = undefined;
                    const in_ptr: *const [96]u8 = if (input.len >= 96) input[0..96] else blk: {
                        input_buf = @splat(0);
                        @memcpy(input_buf[0..input.len], input);
                        break :blk &input_buf;
                    };
                    const buf = self.simulation_return orelse &self.inline_return;
                    crypto.bn254.bn254Mul(in_ptr, buf[0..64]) catch return CallResult.failed(0);
                    return CallResult{
                        .success = true,
                        .gas_left = gas - gas_cost,
                        .output = buf[0..64],
                    };
                }

                if (address.equals(precompiles.ECPAIRING_ADDRESS)) {
                    if (input.len % 192 != 0) return CallResult.failed(0);
                    const num_pairs: u64 = input.len / 192;
                    const base: u64 = comptime if (config.eips.hardfork.isAtLeast(.ISTANBUL))
                        precompiles.bn254_pairing.BASE_GAS
                    else
                        precompiles.bn254_pairing.BASE_GAS_BYZANTIUM;
                    const per_pair: u64 = comptime if (config.eips.hardfork.isAtLeast(.ISTANBUL))
                        precompiles.bn254_pairing.PER_POINT_GAS
                    else
                        precompiles.bn254_pairing.PER_POINT_GAS_BYZANTIUM;
                    const pair_gas = std.math.mul(u64, per_pair, num_pairs) catch return CallResult.failed(0);
                    const gas_cost = std.math.add(u64, base, pair_gas) catch return CallResult.failed(0);
                    if (gas < gas_cost) return CallResult.failed(0);
                    const valid = crypto.bn254.bn254Pairing(input) catch return CallResult.failed(0);
                    const buf = self.simulation_return orelse &self.inline_return;
                    @memset(buf[0..31], 0);
                    buf[31] = @intFromBool(valid);
                    return CallResult{
                        .success = true,
                        .gas_left = gas - gas_cost,
                        .output = buf[0..32],
                    };
                }
            }

            if (comptime config.eips.hardfork.isAtLeast(.ISTANBUL)) {
                if (address.equals(precompiles.BLAKE2F_ADDRESS)) {
                    if (input.len != 213) return CallResult.failed(0);
                    const rounds = std.mem.readInt(u32, input[0..4], .big);
                    const gas_cost: u64 = precompiles.blake2f.PER_ROUND_GAS * rounds;
                    if (gas < gas_cost) return CallResult.failed(0);
                    const buf = self.simulation_return orelse &self.inline_return;
                    crypto.Blake2.compress(input, buf[0..64]) catch return CallResult.failed(0);
                    return CallResult{
                        .success = true,
                        .gas_left = gas - gas_cost,
                        .output = buf[0..64],
                    };
                }
            }

            if (comptime config.eips.hardfork.isAtLeast(.OSAKA)) {
                if (address.equals(precompiles.P256VERIFY_ADDRESS)) {
                    const gas_cost = precompiles.p256verify.GAS_COST_EIP7951;
                    if (gas < gas_cost) return CallResult.failed(0);
                    const valid = input.len == precompiles.p256verify.INPUT_LENGTH and precompiles.p256verify.verify(
                        input[0..32],
                        input[32..64],
                        input[64..96],
                        input[96..128],
                        input[128..160],
                    );
                    if (!valid) {
                        return CallResult{
                            .success = true,
                            .gas_left = gas - gas_cost,
                            .output = &.{},
                        };
                    }
                    const buf = self.simulation_return orelse &self.inline_return;
                    @memset(buf[0..31], 0);
                    buf[31] = 1;
                    return CallResult{
                        .success = true,
                        .gas_left = gas - gas_cost,
                        .output = buf[0..32],
                    };
                }
            }

            const result = precompiles.execute(
                self.getCallArenaAllocator(),
                address,
                input,
                gas,
                config.eips.hardfork,
            ) catch |err| {
                if (precompileHostFailure(err)) |failure| return failure;
                // Every other error is the precompile rejecting its input or its
                // gas: the call fails and consumes all of its gas.
                return CallResult.failed(0);
            };

            // A precompile that reports using more gas than it was given has failed.
            if (result.gas_used > gas) return CallResult.failed(0);

            // Convert PrecompileResult to CallResult
            // Success is indicated by execute() not returning an error
            return CallResult{
                .success = true,
                .gas_left = gas - result.gas_used,
                .output = result.output,
            };
        }

        // ====================================================================
        // Host Interface & State Accessors
        // ====================================================================

        /// Get account balance
        pub fn get_balance(self: *Self, address: primitives.Address) u256 {
            if (config.disable_balance_checks) return 0;
            if (comptime @hasDecl(Db, "defer_code_on_balance") and Db.defer_code_on_balance) {
                return self.database.get_balance(address.bytes) catch |err| {
                    self.failHost(err);
                    return 0;
                };
            }
            const account = if (comptime @hasDecl(Db, "find_account"))
                self.database.find_account(address.bytes) orelse return 0
            else
                (self.database.get_account(address.bytes) catch |err| {
                    self.failHost(err);
                    return 0;
                }) orelse return 0;
            return account.balance;
        }

        /// Check if account exists
        pub fn account_exists(self: *Self, address: primitives.Address) bool {
            return self.database.account_exists(address.bytes);
        }

        /// Get account code as EXTCODESIZE, EXTCODECOPY and EXTCODEHASH see it. A
        /// delegated EOA (EIP-7702) reports its 23-byte delegation designator.
        pub fn get_code(self: *Self, address: primitives.Address) ![]const u8 {
            return (try self.codeAt(address)).bytes;
        }

        /// The code stored at `address`, without following delegation. A delegated EOA
        /// (EIP-7702) has the designator `0xef0100 || delegate` as its code. An account
        /// that does not exist has empty code: calling it succeeds and EXTCODE* see nothing.
        fn codeAt(self: *Self, address: primitives.Address) !Code {
            const maybe_account = self.database.get_account(address.bytes) catch |err| {
                self.failHost(err);
                return err;
            };
            return self.codeOfAccount(maybe_account);
        }

        /// `codeAt` for an account the caller has already read; null is an account
        /// that does not exist.
        fn codeOfAccount(self: *Self, maybe_account: ?Account) !Code {
            const account = maybe_account orelse return .{ .bytes = &.{}, .hash = null };
            if (account.get_effective_code_address()) |delegate| {
                const designator = try self.getCallArenaAllocator().alloc(u8, eips.DELEGATION_DESIGNATOR_LENGTH);
                @memcpy(designator[0..3], &eips.DELEGATION_PREFIX);
                @memcpy(designator[3..], &delegate.bytes);
                return .{ .bytes = designator, .hash = null };
            }
            if (!Account.is_code_hash_present(account.code_hash)) {
                return .{ .bytes = &.{}, .hash = null };
            }
            const bytes = self.database.get_code(account.code_hash) catch |err| {
                self.failHost(err);
                return err;
            };
            return .{
                .bytes = bytes,
                .hash = account.code_hash,
                .has_sentinel = comptime (@hasDecl(Db, "code_has_stop_sentinel") and Db.code_has_stop_sentinel),
            };
        }

        /// Get block information
        pub fn get_block_info(self: *Self) BlockInfo {
            self.ensureEvmcTxContext();
            return self.block_info;
        }

        /// Emit log event
        pub fn emit_log(
            self: *Self,
            contract_address: primitives.Address,
            topics: []const u256,
            data: []const u8,
        ) error{OutOfMemory}!void {
            return self.noting(self.emitLogUnnoted(contract_address, topics, data));
        }

        /// Emit log event when the caller has already verified `!self.is_static_context()`.
        pub inline fn emit_log_unchecked(
            self: *Self,
            contract_address: primitives.Address,
            topics: []const u256,
            data: []const u8,
        ) error{OutOfMemory}!void {
            return self.noting(self.emitLogDirect(contract_address, topics, data));
        }

        fn emitLogUnnoted(
            self: *Self,
            contract_address: primitives.Address,
            topics: []const u256,
            data: []const u8,
        ) error{OutOfMemory}!void {
            // EIP-214: Prevent log emission in static context
            if (!eips.Eips.is_log_emission_allowed(self.is_static_context())) return;
            return self.emitLogDirect(contract_address, topics, data);
        }

        inline fn emitLogDirect(
            self: *Self,
            contract_address: primitives.Address,
            topics: []const u256,
            data: []const u8,
        ) error{OutOfMemory}!void {
            if (comptime @hasDecl(Db, "evmc_emit_log")) {
                if (self.database.evmc_emit_log(contract_address.bytes, topics, data)) return;
            }
            const topics_start = std.math.cast(u32, self.log_topics.items.len) orelse return error.OutOfMemory;
            const topics_len = std.math.cast(u8, topics.len) orelse return error.OutOfMemory;
            const data_start = std.math.cast(u32, self.log_data.items.len) orelse return error.OutOfMemory;
            const data_len = std.math.cast(u32, data.len) orelse return error.OutOfMemory;
            // Verify upper bounds also fit in u32 so `logAt` / `cloneLogsFromFlat` never overflow.
            _ = std.math.add(u32, topics_start, topics_len) catch return error.OutOfMemory;
            _ = std.math.add(u32, data_start, data_len) catch return error.OutOfMemory;

            try self.logs.ensureUnusedCapacity(self.allocator, 1);
            if (topics.len > 0) try self.log_topics.ensureUnusedCapacity(self.allocator, topics.len);
            if (data.len > 0) try self.log_data.ensureUnusedCapacity(self.allocator, data.len);

            if (topics.len > 0) self.log_topics.appendSliceAssumeCapacity(topics);
            if (data.len > 0) self.log_data.appendSliceAssumeCapacity(data);
            self.logs.appendAssumeCapacity(.{
                .address = contract_address,
                .topics_start = topics_start,
                .topics_len = topics_len,
                .data_start = data_start,
                .data_len = data_len,
            });
            if (comptime config.InspectorType != void) {
                if (self.inspector) |insp| {
                    if (comptime @hasDecl(config.InspectorType, "onLog")) {
                        const entry = self.logAt(self.logs.items.len - 1);
                        insp.onLog(self.depth, contract_address, entry.topics, entry.data);
                    }
                }
            }
        }

        /// Take ownership of the accumulated logs and clear internal storage
        pub fn takeLogs(self: *Self) ![]call_result_module.Log {
            const logs = try self.cloneLogsTo(self.allocator);
            self.clearLogs();
            return logs;
        }

        /// Register a contract as created in the current transaction
        pub fn register_created_contract(self: *Self, address: primitives.Address) !void {
            return self.noting(self.registerCreatedContractUnnoted(address));
        }

        fn registerCreatedContractUnnoted(self: *Self, address: primitives.Address) !void {
            try self.created_contracts.mark_created(address);
        }

        /// Check if a contract was created in the current transaction
        pub fn was_created_in_tx(self: *Self, address: primitives.Address) bool {
            return self.created_contracts.was_created_in_tx(address);
        }

        /// Create a new journal snapshot
        pub fn create_snapshot(self: *Self) Journal.Error!Journal.SnapshotIdType {
            return self.journal.create_snapshot();
        }

        /// Record `address` as touched by a call, for the state dump. Recording
        /// the address recorded last costs one comparison.
        pub fn touchAddress(self: *Self, address: primitives.Address) !void {
            if (!state_dump_enabled or self.suppress_dump) return;
            if (self.last_touched_address) |last| {
                if (last.equals(address)) return;
            }
            const entry = try self.touched_addresses.getOrPut(address);
            if (!entry.found_existing) {
                self.transaction_touched.append(self.allocator, address) catch |err| {
                    _ = self.touched_addresses.remove(address);
                    return err;
                };
            }
            // Published only now: the address is in the set.
            self.last_touched_address = address;
        }

        /// Record `slot` of `address` as touched by a call. Recording the slot
        /// recorded last costs one comparison; another slot of the same address
        /// skips the per-address lookup.
        pub fn touchStorageSlot(self: *Self, address: primitives.Address, slot: u256) !void {
            if (!state_dump_enabled or self.suppress_dump) return;
            if (self.last_touched_storage) |*last| {
                if (last.address.equals(address)) {
                    if (last.slot == slot) return;
                    try last.slots.put(self.allocator, slot, {});
                    last.slot = slot;
                    return;
                }
            }
            // An insertion can move the map's values, so the record is dropped first
            // and replaced only once the slot is in its set.
            self.last_touched_storage = null;
            const entry = try self.touched_storage.getOrPut(address);
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            try entry.value_ptr.put(self.allocator, slot, {});
            self.last_touched_storage = .{ .address = address, .slots = entry.value_ptr, .slot = slot };
        }

        /// Forget every address and storage slot that calls have touched so far.
        /// Addresses a host added to `touched_addresses` itself (the C API does, for
        /// state it sets up) are kept. No call does this on its own: the touched sets
        /// accumulate so that `dumpState` covers everything run on this EVM.
        pub fn resetTouched(self: *Self) void {
            for (self.transaction_touched.items) |address| _ = self.touched_addresses.remove(address);
            self.transaction_touched.clearRetainingCapacity();
            self.last_touched_address = null;
            self.clearTouchedStorage();
            // Entries that are warm right now must be recorded again when accessed.
            self.access_list.clearRecorded();
        }

        /// Free every touched-slot set and empty the map.
        fn clearTouchedStorage(self: *Self) void {
            self.last_touched_storage = null;
            var it = self.touched_storage.valueIterator();
            while (it.next()) |slots| slots.deinit(self.allocator);
            self.touched_storage.clearRetainingCapacity();
        }

        /// Record a storage change in the journal
        pub fn record_storage_change(self: *Self, address: primitives.Address, slot: u256, original_value: u256) !void {
            return self.record_storage_change_hashed(
                address,
                slot,
                slot_hash.hash(address.bytes, slot),
                original_value,
            );
        }

        /// `record_storage_change` for a caller that already has the slot's `slot_hash`.
        pub fn record_storage_change_hashed(
            self: *Self,
            address: primitives.Address,
            slot: u256,
            hash: u64,
            original_value: u256,
        ) !void {
            return self.noting(self.recordStorageChangeUnnoted(address, slot, hash, original_value));
        }

        fn recordStorageChangeUnnoted(
            self: *Self,
            address: primitives.Address,
            slot: u256,
            hash: u64,
            original_value: u256,
        ) !void {
            try self.journal.record_storage_change_hashed(
                self.current_snapshot_id,
                address,
                slot,
                hash,
                original_value,
            );
            // Track address and slot for state dump
            try self.touchAddress(address);
            try self.touchStorageSlot(address, slot);
        }

        /// Get the original storage value from the journal
        pub fn get_original_storage(self: *Self, address: primitives.Address, slot: u256) ?u256 {
            return self.journal.get_original_storage(address, slot);
        }

        /// `get_original_storage` for a caller that already has the slot's `slot_hash`.
        pub fn get_original_storage_hashed(self: *Self, address: primitives.Address, slot: u256, hash: u64) ?u256 {
            return self.journal.get_original_storage_hashed(address, slot, hash);
        }

        /// EIP-7702 (Prague+): when the transaction's target is a delegated EOA, its
        /// delegate starts the transaction warm. `call` does this itself. A host
        /// that drives `inner_call` directly calls it after applying the
        /// transaction's authorization list, which can change the delegation.
        pub fn warmDelegatedTarget(self: *Self, target: ?primitives.Address) !void {
            if (comptime !config.eips.is_eip_active(7702)) return;
            const address = target orelse return;
            if (comptime Db == @import("storage/database.zig").Database) {
                if (self.database.cachedCode(address.bytes) != null) return;
            }
            const account = (try self.database.get_account(address.bytes)) orelse return;
            const delegate = account.get_effective_code_address() orelse return;
            try self.access_list.pre_warm_addresses(&[_]primitives.Address{delegate});
        }

        /// Access an address already proven not to be a standard precompile or override.
        pub inline fn accessNonPrecompileAddress(self: *Self, address: primitives.Address) !u64 {
            if (comptime @hasDecl(Db, "evmc_access_account")) {
                if (comptime !config.eips.is_eip_active(2929)) return primitives.GasConstants.WarmStorageReadCost;
                if (self.database.evmc_access_account(address.bytes)) |is_cold| {
                    return if (is_cold) AccessList.COLD_ACCOUNT_ACCESS_COST else AccessList.WARM_ACCOUNT_ACCESS_COST;
                }
            }
            if (comptime fast_access_list) {
                if (comptime !config.eips.is_eip_active(2929)) return primitives.GasConstants.WarmStorageReadCost;
                return self.noting(self.access_list.access_address(address));
            }
            return self.access_address(address);
        }

        /// Access an address and return the gas cost (EIP-2929)
        pub fn access_address(self: *Self, address: primitives.Address) !u64 {
            return self.noting(self.accessAddressUnnoted(address));
        }

        fn accessAddressUnnoted(self: *Self, address: primitives.Address) !u64 {
            if (comptime @hasDecl(Db, "evmc_access_account")) {
                if (comptime !config.eips.is_eip_active(2929)) return primitives.GasConstants.WarmStorageReadCost;
                if (self.database.evmc_access_account(address.bytes)) |is_cold| {
                    return if (is_cold) AccessList.COLD_ACCOUNT_ACCESS_COST else AccessList.WARM_ACCOUNT_ACCESS_COST;
                }
            }
            if (comptime fast_access_list) {
                if (comptime !config.eips.is_eip_active(2929)) return primitives.GasConstants.WarmStorageReadCost;
                if (isWarmPrecompile(address)) return AccessList.WARM_ACCOUNT_ACCESS_COST;
                return self.access_list.access_address(address);
            }
            const access = try self.access_list.accessAddressEntry(address);
            const cost = access.cost;
            // Track address for state dump. The access list entry remembers that the
            // address is recorded, so only its first access in a transaction looks
            // the touched set up.
            if (comptime state_dump_enabled) {
                if (!access.recorded.*) {
                    try self.touchAddress(address);
                    access.recorded.* = true;
                }
            }
            // Before Berlin (EIP-2929) there is no cold surcharge: every access costs the
            // opcode's flat static price. Reporting the warm cost makes callers charge
            // no surcharge.
            if (comptime !config.eips.is_eip_active(2929)) return primitives.GasConstants.WarmStorageReadCost;
            return cost;
        }

        /// Access a storage slot and return the gas cost (EIP-2929)
        pub fn access_storage_slot(self: *Self, contract_address: primitives.Address, slot: u256) !u64 {
            return self.access_storage_slot_hashed(
                contract_address,
                slot,
                slot_hash.hash(contract_address.bytes, slot),
            );
        }

        /// `access_storage_slot` for a caller that already has the slot's `slot_hash`.
        pub fn access_storage_slot_hashed(
            self: *Self,
            contract_address: primitives.Address,
            slot: u256,
            hash: u64,
        ) !u64 {
            return self.noting(self.accessStorageSlotUnnoted(contract_address, slot, hash));
        }

        fn accessStorageSlotUnnoted(self: *Self, contract_address: primitives.Address, slot: u256, hash: u64) !u64 {
            const access = try self.access_list.accessStorageSlotEntry(contract_address, slot, hash);
            const cost = access.cost;
            // Track address and slot for state dump. The access list entry remembers
            // that the slot is recorded, so a warm SLOAD or SSTORE looks nothing up
            // in the touched sets. The mark is set only once both records are made.
            if (comptime state_dump_enabled) {
                if (!access.recorded.*) {
                    try self.touchAddress(contract_address);
                    try self.touchStorageSlot(contract_address, slot);
                    access.recorded.* = true;
                }
            }
            // Before Berlin (EIP-2929) there is no cold surcharge.
            if (comptime !config.eips.is_eip_active(2929)) return primitives.GasConstants.WarmStorageReadCost;
            return cost;
        }

        /// Delete every account the transaction destroyed, with its storage. The
        /// cost is the number of slots those accounts hold, not the size of the state.
        fn finalizeDestructions(self: *Self) !void {
            var destructions = self.self_destruct.iterator();
            while (destructions.next()) |entry| try self.database.delete_account(entry.key_ptr.bytes);
        }

        /// Mark a contract for destruction
        pub fn mark_for_destruction(
            self: *Self,
            contract_address: primitives.Address,
            recipient: primitives.Address,
        ) !void {
            return self.noting(self.markForDestructionUnnoted(contract_address, recipient));
        }

        fn markForDestructionUnnoted(
            self: *Self,
            contract_address: primitives.Address,
            recipient: primitives.Address,
        ) !void {
            // EIP-214: Prevent self-destruction in static context
            if (self.is_static_context()) return error.StaticCallViolation;

            // EIP-161: SELFDESTRUCT touches its beneficiary, even when it sends nothing.
            try self.touchForPruning(recipient);

            // EIP-6780: Handle SELFDESTRUCT based on creation in same transaction
            const created_in_tx = self.created_contracts.was_created_in_tx(contract_address);
            // Before EIP-161 (Spurious Dragon) crediting the beneficiary creates its account,
            // even when there is nothing to credit; the empty account then persists.
            if (comptime !eip161_active) {
                if ((try self.database.get_account(recipient.bytes)) == null) {
                    try self.database.set_account(recipient.bytes, Account.zero());
                }
            }
            // EIP-6780, through `is_eip_active` so that `Eips.overrides` decides it.
            if (created_in_tx or (comptime !config.eips.is_eip_active(6780))) {
                const balance = try self.database.get_balance(contract_address.bytes);
                if (contract_address.equals(recipient)) {
                    try self.journal.record_balance_change(self.current_snapshot_id, contract_address, balance);
                    try self.database.set_balance(contract_address.bytes, 0);
                } else if (balance > 0) {
                    try self.transferWithBalanceChecks(contract_address, recipient, balance, self.current_snapshot_id);
                }
                try self.self_destruct.mark_for_destruction(contract_address, recipient);
                return;
            }
            try config.eips.handle_selfdestruct(
                created_in_tx,
                contract_address,
                recipient,
                &self.self_destruct,
                self.database,
                &self.journal,
                self.current_snapshot_id,
            );
        }

        /// Check if hardfork is at least the target
        pub fn is_hardfork_at_least(_: *Self, target: Hardfork) bool {
            return @backingInt(config.eips.hardfork) >= @backingInt(target);
        }

        /// Get current hardfork (deprecated - use EIPs)
        pub fn get_hardfork(_: *Self) Hardfork {
            return config.eips.hardfork;
        }

        /// Get the call depth for the current frame
        pub fn get_depth(self: *Self) u11 {
            return self.depth;
        }

        /// Get transaction origin (original sender)
        pub fn get_tx_origin(self: *Self) primitives.Address {
            self.ensureEvmcTxContext();
            return self.origin;
        }

        /// Get current caller address
        pub fn get_caller(self: *Self) primitives.Address {
            if (self.depth == 0) return self.origin;
            return (self.callStackAt(self.depth - 1) orelse return self.origin).caller;
        }

        /// Get current call value
        pub fn get_call_value(self: *Self) u256 {
            if (self.depth == 0) return 0;
            return (self.callStackAt(self.depth - 1) orelse return 0).value;
        }

        /// Check if current context is static (EIP-214)
        pub fn is_static_context(self: *Self) bool {
            if (self.depth == 0) return false;
            return (self.callStackAt(self.depth - 1) orelse return false).is_static;
        }

        /// Get storage value
        pub fn get_storage(self: *Self, address: primitives.Address, slot: u256) u256 {
            if (comptime @hasDecl(Db, "read_storage")) {
                return self.database.read_storage(address.bytes, slot);
            }
            return self.database.get_storage(address.bytes, slot) catch |err| {
                self.failHost(err);
                return 0;
            };
        }

        /// `get_storage` for a caller that already has the slot's `slot_hash`. A
        /// database without hashed lookups ignores the hash.
        pub fn get_storage_hashed(self: *Self, address: primitives.Address, slot: u256, hash: u64) u256 {
            if (comptime @hasDecl(Db, "read_storage_hashed")) {
                const loaded = self.database.read_storage_hashed(address.bytes, slot, hash);
                if (comptime !slot_hash.readCanFail(Db)) return loaded;
                return loaded catch |err| {
                    self.failHost(err);
                    return 0;
                };
            }
            return self.get_storage(address, slot);
        }

        /// Set storage value
        pub fn set_storage(self: *Self, address: primitives.Address, slot: u256, value: u256) !void {
            return self.noting(self.setStorageUnnoted(address, slot, value));
        }

        fn setStorageUnnoted(self: *Self, address: primitives.Address, slot: u256, value: u256) !void {
            // In static context, storage writes are not allowed per EIP-214
            // This check is critical for security and cannot be removed
            if (self.is_static_context()) return error.StaticCallViolation;
            const hash = slot_hash.hash(address.bytes, slot);
            const original_value = self.get_storage_hashed(address, slot, hash);
            try self.record_storage_change_hashed(address, slot, hash, original_value);
            if (comptime @hasDecl(Db, "set_storage_hashed")) {
                return self.database.set_storage_hashed(address.bytes, slot, hash, value);
            }
            try self.database.set_storage(address.bytes, slot, value);
        }

        /// Get transaction gas price
        pub fn get_gas_price(self: *Self) u256 {
            self.ensureEvmcTxContext();
            return self.gas_price;
        }

        /// Get return data from last call (returns null if no return data available)
        pub fn get_return_data(self: *const Self) ?[]const u8 {
            return self.return_data;
        }

        /// Set return data from a call. The data is copied into `return_buffer`,
        /// Ensure the EVM's reusable return buffer (or inline buffer for <=64 B) can
        /// hold `len` bytes without allocating from `call_arena`.
        inline fn acquireReturnSlice(self: *Self, len: usize) ![]u8 {
            if (len <= self.inline_return.len) {
                const buffer = self.simulation_return orelse &self.inline_return;
                return buffer[0..len];
            }
            if (len > self.return_buffer.len) {
                const capacity = returnBufferCapacity(len);
                const new_buf = self.allocator.alloc(u8, capacity) catch return error.AllocationError;
                self.allocator.free(self.return_buffer);
                self.return_buffer = new_buf;
            }
            return self.return_buffer[0..len];
        }

        /// True when `address` (already verified to have upper 18 bytes zero) can run on
        /// the zero-allocation direct builtin precompile fast path from T1/JIT call handlers.
        pub inline fn isFastBuiltinPrecompile(self: *const Self, address: primitives.Address) bool {
            if (comptime !config.enable_precompiles or !fast_access_list or
                config.precompile_overrides.len != 0 or config.InspectorType != void or
                config.enable_jit_audit or !config.eips.hardfork.isAtLeast(.BERLIN) or
                !@hasDecl(Db, "hasPrecompileAccount"))
            {
                return false;
            }
            if (comptime config.enable_jit) {
                if (self.jit_uncompiled_ancestors > 0) return false;
            }
            if (self.runtime_precompile_overrides.len != 0 or self.stateful_precompile_dispatcher != null) {
                return false;
            }
            if (self.database.hasPrecompileAccount(address.bytes)) return false;
            if (address.bytes[18] == 0) {
                const b = address.bytes[19];
                if (b == 1 or b == 2 or b == 4 or (b >= 6 and b <= 9)) return isBuiltinPrecompileActive(address);
                return false;
            }
            if (comptime config.eips.hardfork.isAtLeast(.OSAKA)) {
                if (address.bytes[18] == 0x01 and address.bytes[19] == 0x00) {
                    return isBuiltinPrecompileActive(address);
                }
            }
            return false;
        }

        /// Execute a zero-allocation builtin precompile (ECRECOVER, SHA256, IDENTITY, P256VERIFY)
        /// directly into the EVM's reusable return buffer and caller's output slice.
        pub fn executeFastBuiltinPrecompile(
            self: *Self,
            address: primitives.Address,
            input: []const u8,
            forwarded_gas: u64,
            out_buf: []u8,
        ) NestedCallOutcome {
            if (address.bytes[18] == 0) {
                switch (address.bytes[19]) {
                    4 => {
                        const words: u64 = (@as(u64, input.len) + 31) >> 5;
                        const gas_cost = precompiles.identity.BASE_GAS + precompiles.identity.PER_WORD_GAS * words;
                        if (forwarded_gas < gas_cost) {
                            self.clear_return_data();
                            return .{ .success = false, .gas_left = 0 };
                        }
                        if (input.len == 0) {
                            self.clear_return_data();
                            return .{ .success = true, .gas_left = forwarded_gas - gas_cost };
                        }
                        const dest = self.acquireReturnSlice(input.len) catch |err| {
                            self.noteHostFailure(err);
                            self.clear_return_data();
                            return .{ .success = false, .gas_left = 0 };
                        };
                        if (input.ptr != dest.ptr) @memmove(dest, input);
                        self.return_data = dest;
                        const copy_len = @min(dest.len, out_buf.len);
                        if (copy_len > 0) @memcpy(out_buf[0..copy_len], dest[0..copy_len]);
                        return .{ .success = true, .gas_left = forwarded_gas - gas_cost };
                    },
                    1 => {
                        if (forwarded_gas < precompiles.ecrecover.GAS) {
                            self.clear_return_data();
                            return .{ .success = false, .gas_left = 0 };
                        }
                        const buf = self.simulation_return orelse &self.inline_return;
                        const out = precompiles.ecrecover.executeInto(input, buf[0..32]);
                        self.return_data = out;
                        const copy_len = @min(out.len, out_buf.len);
                        if (copy_len > 0) @memcpy(out_buf[0..copy_len], out[0..copy_len]);
                        return .{ .success = true, .gas_left = forwarded_gas - precompiles.ecrecover.GAS };
                    },
                    2 => {
                        const words: u64 = (@as(u64, input.len) + 31) >> 5;
                        const gas_cost = precompiles.sha256.BASE_GAS + precompiles.sha256.PER_WORD_GAS * words;
                        if (forwarded_gas < gas_cost) {
                            self.clear_return_data();
                            return .{ .success = false, .gas_left = 0 };
                        }
                        const buf = self.simulation_return orelse &self.inline_return;
                        precompiles.sha256.hash(input, buf[0..32]);
                        const out = buf[0..32];
                        self.return_data = out;
                        const copy_len = @min(out.len, out_buf.len);
                        if (copy_len > 0) @memcpy(out_buf[0..copy_len], out[0..copy_len]);
                        return .{ .success = true, .gas_left = forwarded_gas - gas_cost };
                    },
                    6 => {
                        const gas_cost = precompiles.bn254_add.GAS;
                        if (forwarded_gas < gas_cost) {
                            self.clear_return_data();
                            return .{ .success = false, .gas_left = 0 };
                        }
                        var input_buf: [128]u8 = undefined;
                        const in_ptr: *const [128]u8 = if (input.len >= 128) input[0..128] else blk: {
                            input_buf = @splat(0);
                            @memcpy(input_buf[0..input.len], input);
                            break :blk &input_buf;
                        };
                        const buf = self.simulation_return orelse &self.inline_return;
                        crypto.bn254.bn254Add(in_ptr, buf[0..64]) catch {
                            self.clear_return_data();
                            return .{ .success = false, .gas_left = 0 };
                        };
                        const out = buf[0..64];
                        self.return_data = out;
                        const copy_len = @min(out.len, out_buf.len);
                        if (copy_len > 0) @memcpy(out_buf[0..copy_len], out[0..copy_len]);
                        return .{ .success = true, .gas_left = forwarded_gas - gas_cost };
                    },
                    7 => {
                        const gas_cost = precompiles.bn254_mul.GAS;
                        if (forwarded_gas < gas_cost) {
                            self.clear_return_data();
                            return .{ .success = false, .gas_left = 0 };
                        }
                        var input_buf: [96]u8 = undefined;
                        const in_ptr: *const [96]u8 = if (input.len >= 96) input[0..96] else blk: {
                            input_buf = @splat(0);
                            @memcpy(input_buf[0..input.len], input);
                            break :blk &input_buf;
                        };
                        const buf = self.simulation_return orelse &self.inline_return;
                        crypto.bn254.bn254Mul(in_ptr, buf[0..64]) catch {
                            self.clear_return_data();
                            return .{ .success = false, .gas_left = 0 };
                        };
                        const out = buf[0..64];
                        self.return_data = out;
                        const copy_len = @min(out.len, out_buf.len);
                        if (copy_len > 0) @memcpy(out_buf[0..copy_len], out[0..copy_len]);
                        return .{ .success = true, .gas_left = forwarded_gas - gas_cost };
                    },
                    8 => {
                        if (input.len % 192 != 0) {
                            self.clear_return_data();
                            return .{ .success = false, .gas_left = 0 };
                        }
                        const num_pairs: u64 = input.len / 192;
                        const pair_gas = std.math.mul(u64, precompiles.bn254_pairing.PER_POINT_GAS, num_pairs) catch {
                            self.clear_return_data();
                            return .{ .success = false, .gas_left = 0 };
                        };
                        const gas_cost = std.math.add(u64, precompiles.bn254_pairing.BASE_GAS, pair_gas) catch {
                            self.clear_return_data();
                            return .{ .success = false, .gas_left = 0 };
                        };
                        if (forwarded_gas < gas_cost) {
                            self.clear_return_data();
                            return .{ .success = false, .gas_left = 0 };
                        }
                        const valid = crypto.bn254.bn254Pairing(input) catch {
                            self.clear_return_data();
                            return .{ .success = false, .gas_left = 0 };
                        };
                        const buf = self.simulation_return orelse &self.inline_return;
                        @memset(buf[0..31], 0);
                        buf[31] = @intFromBool(valid);
                        const out = buf[0..32];
                        self.return_data = out;
                        const copy_len = @min(out.len, out_buf.len);
                        if (copy_len > 0) @memcpy(out_buf[0..copy_len], out[0..copy_len]);
                        return .{ .success = true, .gas_left = forwarded_gas - gas_cost };
                    },
                    9 => {
                        if (input.len != 213) {
                            self.clear_return_data();
                            return .{ .success = false, .gas_left = 0 };
                        }
                        const rounds = std.mem.readInt(u32, input[0..4], .big);
                        const gas_cost: u64 = precompiles.blake2f.PER_ROUND_GAS * rounds;
                        if (forwarded_gas < gas_cost) {
                            self.clear_return_data();
                            return .{ .success = false, .gas_left = 0 };
                        }
                        const buf = self.simulation_return orelse &self.inline_return;
                        crypto.Blake2.compress(input, buf[0..64]) catch {
                            self.clear_return_data();
                            return .{ .success = false, .gas_left = 0 };
                        };
                        const out = buf[0..64];
                        self.return_data = out;
                        const copy_len = @min(out.len, out_buf.len);
                        if (copy_len > 0) @memcpy(out_buf[0..copy_len], out[0..copy_len]);
                        return .{ .success = true, .gas_left = forwarded_gas - gas_cost };
                    },
                    else => {
                        invariant.assert(false, "executeFastBuiltinPrecompile: unexpected low precompile address");
                        self.clear_return_data();
                        return .{ .success = false, .gas_left = 0 };
                    },
                }
            }
            if (comptime config.eips.hardfork.isAtLeast(.OSAKA)) {
                const gas_cost = precompiles.p256verify.GAS_COST_EIP7951;
                if (forwarded_gas < gas_cost) {
                    self.clear_return_data();
                    return .{ .success = false, .gas_left = 0 };
                }
                const valid = input.len == precompiles.p256verify.INPUT_LENGTH and precompiles.p256verify.verify(
                    input[0..32],
                    input[32..64],
                    input[64..96],
                    input[96..128],
                    input[128..160],
                );
                if (!valid) {
                    self.clear_return_data();
                    return .{ .success = true, .gas_left = forwarded_gas - gas_cost };
                }
                const buf = self.simulation_return orelse &self.inline_return;
                @memset(buf[0..31], 0);
                buf[31] = 1;
                const out = buf[0..32];
                self.return_data = out;
                const copy_len = @min(out.len, out_buf.len);
                if (copy_len > 0) @memcpy(out_buf[0..copy_len], out[0..copy_len]);
                return .{ .success = true, .gas_left = forwarded_gas - gas_cost };
            }
            invariant.assert(false, "executeFastBuiltinPrecompile: unexpected precompile address");
            self.clear_return_data();
            return .{ .success = false, .gas_left = 0 };
        }

        /// Copy data into the reusable return data buffer.
        /// which is reused: once the buffer has grown to fit, a call that returns
        /// data performs no host allocation.
        pub fn set_return_data(self: *Self, data: []const u8) !void {
            return self.noting(self.setReturnDataUnnoted(data));
        }

        fn setReturnDataUnnoted(self: *Self, data: []const u8) !void {
            if (data.len == 0) {
                // For empty data, just clear
                self.clear_return_data();
                return;
            }

            if (data.len <= self.inline_return.len) {
                const buffer = self.simulation_return orelse &self.inline_return;
                if (data.ptr != buffer.ptr) @memmove(buffer[0..data.len], data);
                self.return_data = buffer[0..data.len];
                return;
            }
            if (data.len <= self.return_buffer.len) {
                // `data` may overlap this buffer (e.g. a slice of current return data).
                if (data.ptr != self.return_buffer.ptr) @memmove(self.return_buffer[0..data.len], data);
                self.return_data = self.return_buffer[0..data.len];
                return;
            }

            // Copy first: `data` may point into the buffer being replaced.
            const capacity = returnBufferCapacity(data.len);
            self.tracer.assert(capacity >= data.len, "set_return_data: buffer capacity below the data length");
            const new_buf = self.allocator.alloc(u8, capacity) catch return error.AllocationError;
            @memcpy(new_buf[0..data.len], data);
            self.allocator.free(self.return_buffer);
            self.return_buffer = new_buf;
            self.return_data = new_buf[0..data.len];
        }

        /// Capacity to allocate for `len` bytes of return data: the next power of
        /// two up to `max_retained_return_data`, so that return data of varying
        /// small sizes settles on one buffer; larger data gets exactly its size.
        fn returnBufferCapacity(len: usize) usize {
            if (len >= max_retained_return_data) return len;
            return @max(64, std.math.ceilPowerOfTwoAssert(usize, len));
        }

        /// Clear return data buffer (for CREATE/CREATE2 per EIP-211). The buffer's
        /// capacity is kept for the next call unless it is larger than
        /// `max_retained_return_data`, which is released here.
        pub fn clear_return_data(self: *Self) void {
            self.return_data = null;
            if (self.return_buffer.len > max_retained_return_data) {
                @branchHint(.unlikely);
                self.allocator.free(self.return_buffer);
                self.return_buffer = &.{};
            }
        }

        /// Check if returndata should be cleared after CREATE/CREATE2 (EIP-211)
        pub fn should_clear_returndata_on_create(_: *Self) bool {
            return config.eips.eip_211_should_clear_returndata_on_create();
        }

        /// Get chain ID
        pub fn get_chain_id(self: *Self) u64 {
            self.ensureEvmcTxContext();
            return self.block_info.chain_id;
        }
        /// BLOCKHASH: the hash of one of the 256 blocks before the current block, read
        /// from `block_info.block_hashes`. EIP-2935 leaves the opcode unchanged, so it
        /// never reads the history contract.
        pub fn get_block_hash(self: *Self, block_number: u64) ?[32]u8 {
            self.ensureEvmcTxContext();
            if (comptime @hasDecl(@TypeOf(self.database.*), "evmc_get_block_hash")) {
                if (block_number >= self.block_info.number) return null;
                if (self.block_info.number - block_number > 256) return null;
                if (self.database.evmc_get_block_hash(block_number)) |hash| return hash;
            }
            return block_info_mod.recentBlockHash(self.block_info.block_hashes, self.block_info.number, block_number);
        }

        /// Get blob hash for the given index (EIP-4844)
        pub fn get_blob_hash(self: *Self, index: u256) ?[32]u8 {
            self.ensureEvmcTxContext();
            if (index >= self.context.blob_versioned_hashes.len) return null;
            const idx = @as(usize, @intCast(index));
            return self.context.blob_versioned_hashes[idx];
        }

        /// Get blob base fee (EIP-4844)
        pub fn get_blob_base_fee(self: *Self) u256 {
            self.ensureEvmcTxContext();
            return self.block_info.blob_base_fee;
        }

        /// Add gas refund amount for SSTORE operations
        /// This is called by SSTORE when it needs to add refunds
        pub fn add_gas_refund(self: *Self, amount: u64) void {
            self.gas_refund_counter += amount;
        }
    };
}

// ============================================================================
// Inline Unit Tests
// ============================================================================

// All tests should use explicit Evm(.{}) for clarity
test "CallParams and CallResult structures" {
    const TestEvm = Evm(.{});
    const call_params = TestEvm.CallParams{
        .call = .{
            .caller = primitives.ZERO_ADDRESS,
            .to = primitives.ZERO_ADDRESS,
            .value = 0,
            .input = &.{},
            .gas = 1000000,
        },
    };

    const result = TestEvm.CallResult{
        .success = true,
        .gas_left = 900000,
        .output = &.{},
    };

    try std.testing.expect(call_params == .call);
    try std.testing.expect(result.success);
    try std.testing.expectEqual(@as(u64, 900000), result.gas_left);
    try std.testing.expectEqual(@as(usize, 0), result.output.len);
}

test "EVM error type definition" {
    // Test that Error type exists and contains expected error cases
    const TestEvm = Evm(.{});

    // Test that we can create error values
    const err1: TestEvm.Error = error.InvalidJump;
    const err2: TestEvm.Error = error.OutOfGas;

    // Test that different errors are not equal
    try std.testing.expect(err1 != err2);
}

test "EVM call() entry point method" {
    const allocator = std.testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();
    const BerlinEvm = Evm(.{ .eips = eips.Eips{ .hardfork = .BERLIN } });
    const origin = primitives.ZERO_ADDRESS;
    var evm = try BerlinEvm.init(allocator, &db, regression_block_info, regression_context, 0, origin);
    defer evm.deinit();

    // A call to an account without code runs nothing: only the 21000 intrinsic gas is spent.
    var result = evm.call(.{ .call = .{
        .caller = origin,
        .to = origin,
        .value = 0,
        .input = &.{},
        .gas = 1_000_000,
    } });
    defer result.deinit(allocator);
    try std.testing.expect(result.success);
    try std.testing.expect(!result.reverted);
    try std.testing.expectEqual(@as(u64, 979_000), result.gas_left);
    try std.testing.expectEqual(@as(usize, 0), result.output.len);
    try std.testing.expectEqual(@as(u64, 1), ((try db.get_account(origin.bytes)) orelse Account.zero()).nonce);
}

test "outermost frame stack lives in the Evm and follows it when it moves" {
    const allocator = std.testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();
    const BerlinEvm = Evm(.{ .eips = eips.Eips{ .hardfork = .BERLIN } });
    const origin = primitives.ZERO_ADDRESS;
    const target = primitives.Address{ .bytes = @splat(0x42) };
    // PUSH1 1, PUSH1 0, MSTORE, STOP
    const code = [_]u8{ 0x60, 0x01, 0x60, 0x00, 0x52, 0x00 };
    var account = Account.zero();
    account.nonce = 1;
    account.code_hash = try db.set_code(&code);
    try db.set_account(target.bytes, account);

    var first = try BerlinEvm.init(allocator, &db, regression_block_info, regression_context, 0, origin);
    var first_result = first.call(.{ .call = .{
        .caller = origin,
        .to = target,
        .value = 0,
        .input = &.{},
        .gas = 100_000,
    } });
    defer first_result.deinit(allocator);
    try std.testing.expect(first_result.success);
    // One frame ran: its stack came from the native-stack root buffer, so no heap stack was allocated.
    try std.testing.expectEqual(@as(usize, 0), first.frame_stacks.in_use);
    try std.testing.expectEqual(@as(usize, 0), first.frame_stacks.stacks.items.len);

    // An idle Evm may move and continue running cleanly without allocating a heap stack.
    var moved = first;
    defer moved.deinit();
    var moved_result = moved.call(.{ .call = .{
        .caller = origin,
        .to = target,
        .value = 0,
        .input = &.{},
        .gas = 100_000,
    } });
    defer moved_result.deinit(allocator);
    try std.testing.expect(moved_result.success);
    try std.testing.expectEqual(first_result.gas_left, moved_result.gas_left);
    try std.testing.expectEqual(@as(usize, 0), moved.frame_stacks.stacks.items.len);
}

test "EVM call() method routes to different handlers" {
    const allocator = std.testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();
    const BerlinEvm = Evm(.{ .eips = eips.Eips{ .hardfork = .BERLIN } });
    const zero = primitives.ZERO_ADDRESS;
    var evm = try BerlinEvm.init(allocator, &db, regression_block_info, regression_context, 0, zero);
    defer evm.deinit();

    // Every message kind aimed at an account without code runs no instruction, so the
    // transaction pays only its intrinsic gas: 21000, or 53000 for a creation.
    const messages = [_]BerlinEvm.CallParams{
        .{ .call = .{ .caller = zero, .to = zero, .value = 0, .input = &.{}, .gas = 1_000_000 } },
        .{ .delegatecall = .{ .caller = zero, .to = zero, .input = &.{}, .gas = 1_000_000 } },
        .{ .staticcall = .{ .caller = zero, .to = zero, .input = &.{}, .gas = 1_000_000 } },
    };
    for (messages) |message| {
        var result = evm.call(message);
        defer result.deinit(allocator);
        try std.testing.expect(result.success);
        try std.testing.expectEqual(@as(u64, 979_000), result.gas_left);
    }

    // The sender's fourth transaction creates at the address of nonce 3 (Yellow Paper eq. 85).
    var created = evm.call(.{ .create = .{ .caller = zero, .value = 0, .init_code = &.{}, .gas = 1_000_000 } });
    defer created.deinit(allocator);
    try std.testing.expect(created.success);
    try std.testing.expectEqual(@as(u64, 947_000), created.gas_left);
    const create_address = try primitives.Address.fromHex("0x8be503bcded90ed42eff31f56199399b2b0154ca");
    try std.testing.expectEqual(create_address, created.created_address orelse return error.TestExpectedAddress);

    // EIP-1014: keccak256(0xff ++ sender ++ salt ++ keccak256(init code))[12..].
    var created2 = evm.call(.{ .create2 = .{
        .caller = zero,
        .value = 0,
        .init_code = &.{},
        .salt = 0,
        .gas = 1_000_000,
    } });
    defer created2.deinit(allocator);
    try std.testing.expect(created2.success);
    const create2_address = try primitives.Address.fromHex("0xe33c0c7f7df4809055c3eba6c09cfe4baf1bd9e0");
    try std.testing.expectEqual(create2_address, created2.created_address orelse return error.TestExpectedAddress);
    try std.testing.expectEqual(@as(u64, 5), ((try db.get_account(zero.bytes)) orelse Account.zero()).nonce);
}

test "Evm creation with custom config" {
    const CustomEvm = Evm(.{
        .max_call_depth = 512,
        .stack_size = 512,
        .max_bytecode_size = 16384,
    });

    // Create test database
    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    // Database is now used directly

    const block_info = BlockInfo{
        .number = 1,
        .timestamp = 1000,
        .difficulty = 100,
        .gas_limit = 30000000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 1000000000,
        .prev_randao = @as([32]u8, @splat(0)),
    };

    const context = TransactionContext{
        .gas_limit = 1000000,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };

    var evm = try CustomEvm.init(std.testing.allocator, &db, block_info, context, 0, primitives.ZERO_ADDRESS);
    defer evm.deinit();

    try std.testing.expectEqual(@as(u9, 0), evm.depth);
}

test "Evm init derives effective gas price only when requested" {
    var db = Database.init(std.testing.allocator);
    defer db.deinit();

    const block_info = BlockInfo{
        .number = 1,
        .timestamp = 1000,
        .difficulty = 0,
        .gas_limit = 30_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 100,
        .prev_randao = @as([32]u8, @splat(0)),
    };
    const context = TransactionContext{
        .gas_limit = 100_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
        .max_fee_per_gas = 150,
        .max_priority_fee_per_gas = 75,
    };
    const LondonEvm = Evm(.{ .eips = eips.Eips{ .hardfork = .LONDON } });

    {
        var derived = try LondonEvm.init(
            std.testing.allocator,
            &db,
            block_info,
            context,
            null,
            primitives.ZERO_ADDRESS,
        );
        defer derived.deinit();
        try std.testing.expectEqual(@as(u256, 150), derived.gas_price);
    }

    {
        var explicit_zero = try LondonEvm.init(
            std.testing.allocator,
            &db,
            block_info,
            context,
            0,
            primitives.ZERO_ADDRESS,
        );
        defer explicit_zero.deinit();
        try std.testing.expectEqual(@as(u256, 0), explicit_zero.gas_price);
    }

    {
        var legacy_context = context;
        legacy_context.max_fee_per_gas = null;
        try std.testing.expectError(
            error.GasPriceRequired,
            LondonEvm.init(std.testing.allocator, &db, block_info, legacy_context, null, primitives.ZERO_ADDRESS),
        );
    }
}

test "EIP-7623 clamps successful Prague transaction gas to calldata floor" {
    const gas_limit: u64 = 21_011;
    const input = [_]u8{0x00};
    const sender = primitives.Address{ .bytes = [_]u8{0x02} ++ @as([19]u8, @splat(0x00)) };
    const target = primitives.Address{ .bytes = [_]u8{0x01} ++ @as([19]u8, @splat(0x00)) };
    const block_info = BlockInfo{
        .number = 1,
        .timestamp = 1000,
        .difficulty = 0,
        .gas_limit = 30_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 0,
        .prev_randao = @as([32]u8, @splat(0)),
    };
    const context = TransactionContext{
        .gas_limit = gas_limit,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };

    {
        var db = Database.init(std.testing.allocator);
        defer db.deinit();
        var sender_account = Account.zero();
        sender_account.balance = 1_000_000_000;
        try db.set_account(sender.bytes, sender_account);
        const PragueEvm = Evm(.{ .eips = eips.Eips{ .hardfork = .PRAGUE } });
        var evm = try PragueEvm.init(std.testing.allocator, &db, block_info, context, 10, sender);
        defer evm.deinit();

        var result = evm.call(.{ .call = .{
            .caller = sender,
            .to = target,
            .value = 0,
            .input = &input,
            .gas = gas_limit,
        } });
        defer result.deinit(std.testing.allocator);

        try std.testing.expect(result.success);
        try std.testing.expectEqual(@as(u64, 21_010), gas_limit - result.gas_left);
        try std.testing.expectEqual(@as(u256, 999_789_900), (try db.get_account(sender.bytes)).?.balance);
    }

    {
        var db = Database.init(std.testing.allocator);
        defer db.deinit();
        const CancunEvm = Evm(.{ .eips = eips.Eips{ .hardfork = .CANCUN } });
        var evm = try CancunEvm.init(std.testing.allocator, &db, block_info, context, 0, primitives.ZERO_ADDRESS);
        defer evm.deinit();

        var result = evm.call(.{ .call = .{
            .caller = primitives.ZERO_ADDRESS,
            .to = target,
            .value = 0,
            .input = &input,
            .gas = gas_limit,
        } });
        defer result.deinit(std.testing.allocator);

        try std.testing.expect(result.success);
        try std.testing.expectEqual(@as(u64, 21_004), gas_limit - result.gas_left);
    }
}

test "EIP-7825 rejects Osaka transaction above the gas limit cap before nonce increment" {
    const sender = primitives.Address{ .bytes = [_]u8{0x02} ++ @as([19]u8, @splat(0x00)) };
    const target = primitives.Address{ .bytes = [_]u8{0x01} ++ @as([19]u8, @splat(0x00)) };
    const block_info = BlockInfo{
        .number = 1,
        .timestamp = 1000,
        .difficulty = 0,
        .gas_limit = 60_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 0,
        .prev_randao = @as([32]u8, @splat(0)),
    };
    const context = TransactionContext{
        .gas_limit = eips.TX_GAS_LIMIT_CAP + 1,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };

    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    var sender_account = Account.zero();
    sender_account.balance = 1_000_000_000_000;
    try db.set_account(sender.bytes, sender_account);
    const OsakaEvm = Evm(.{ .eips = eips.Eips{ .hardfork = .OSAKA } });
    var evm = try OsakaEvm.init(std.testing.allocator, &db, block_info, context, 1, sender);
    defer evm.deinit();

    var result = evm.call(.{ .call = .{
        .caller = sender,
        .to = target,
        .value = 0,
        .input = &.{},
        .gas = eips.TX_GAS_LIMIT_CAP + 1,
    } });
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.success);
    try std.testing.expectEqual(@as(u64, 0), result.gas_left);
    const after = (try db.get_account(sender.bytes)).?;
    try std.testing.expectEqual(@as(u64, 0), after.nonce);
    try std.testing.expectEqual(@as(u256, 1_000_000_000_000), after.balance);
}

test "EIP-7825 accepts Osaka transaction at exactly the gas limit cap" {
    const sender = primitives.Address{ .bytes = [_]u8{0x02} ++ @as([19]u8, @splat(0x00)) };
    const target = primitives.Address{ .bytes = [_]u8{0x01} ++ @as([19]u8, @splat(0x00)) };
    const block_info = BlockInfo{
        .number = 1,
        .timestamp = 1000,
        .difficulty = 0,
        .gas_limit = 60_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 0,
        .prev_randao = @as([32]u8, @splat(0)),
    };
    const context = TransactionContext{
        .gas_limit = eips.TX_GAS_LIMIT_CAP,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };

    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    var sender_account = Account.zero();
    sender_account.balance = 1_000_000_000_000;
    try db.set_account(sender.bytes, sender_account);
    const OsakaEvm = Evm(.{ .eips = eips.Eips{ .hardfork = .OSAKA } });
    var evm = try OsakaEvm.init(std.testing.allocator, &db, block_info, context, 1, sender);
    defer evm.deinit();

    var result = evm.call(.{ .call = .{
        .caller = sender,
        .to = target,
        .value = 0,
        .input = &.{},
        .gas = eips.TX_GAS_LIMIT_CAP,
    } });
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(result.success);
    try std.testing.expectEqual(@as(u64, eips.TX_GAS_LIMIT_CAP - 21_000), result.gas_left);
    try std.testing.expectEqual(@as(u64, 1), (try db.get_account(sender.bytes)).?.nonce);
}

test "EIP-7825 does not cap Prague transaction gas" {
    const sender = primitives.Address{ .bytes = [_]u8{0x02} ++ @as([19]u8, @splat(0x00)) };
    const target = primitives.Address{ .bytes = [_]u8{0x01} ++ @as([19]u8, @splat(0x00)) };
    const block_info = BlockInfo{
        .number = 1,
        .timestamp = 1000,
        .difficulty = 0,
        .gas_limit = 60_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 0,
        .prev_randao = @as([32]u8, @splat(0)),
    };
    const context = TransactionContext{
        .gas_limit = eips.TX_GAS_LIMIT_CAP + 1,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };

    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    var sender_account = Account.zero();
    sender_account.balance = 1_000_000_000_000;
    try db.set_account(sender.bytes, sender_account);
    const PragueEvm = Evm(.{ .eips = eips.Eips{ .hardfork = .PRAGUE } });
    var evm = try PragueEvm.init(std.testing.allocator, &db, block_info, context, 1, sender);
    defer evm.deinit();

    var result = evm.call(.{ .call = .{
        .caller = sender,
        .to = target,
        .value = 0,
        .input = &.{},
        .gas = eips.TX_GAS_LIMIT_CAP + 1,
    } });
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(result.success);
    try std.testing.expectEqual(@as(u64, eips.TX_GAS_LIMIT_CAP + 1 - 21_000), result.gas_left);
    try std.testing.expectEqual(@as(u64, 1), (try db.get_account(sender.bytes)).?.nonce);
}

test "Evm call depth limit" {
    // Create test database
    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    // Database is now used directly

    const block_info = BlockInfo{
        .number = 1,
        .timestamp = 1000,
        .difficulty = 100,
        .gas_limit = 30000000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 1000000000,
        .prev_randao = @as([32]u8, @splat(0)),
    };

    const context = TransactionContext{
        .gas_limit = 1000000,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };

    var evm = try Evm(.{}).init(std.testing.allocator, &db, block_info, context, 0, primitives.ZERO_ADDRESS);
    defer evm.deinit();

    // `depth` counts active frames. With 1025 active frames the caller runs at
    // 0-based depth 1024, the deepest allowed, and cannot call further.
    evm.depth = 1025;

    const result = evm.inner_call(Evm(.{}).CallParams{
        .call = .{
            .caller = primitives.ZERO_ADDRESS,
            .to = primitives.ZERO_ADDRESS,
            .value = 0,
            .input = &.{},
            .gas = 1000000,
        },
    });

    // A call refused for depth hands back all the gas it was given.
    try std.testing.expect(!result.success);
    try std.testing.expectEqual(@as(u64, 1000000), result.gas_left);
    try std.testing.expectEqual(@as(usize, 0), result.output.len);

    // One level shallower the call is allowed (here: to an account without code).
    evm.depth = 1024;
    const allowed = evm.inner_call(Evm(.{}).CallParams{
        .call = .{
            .caller = primitives.ZERO_ADDRESS,
            .to = primitives.ZERO_ADDRESS,
            .value = 0,
            .input = &.{},
            .gas = 1000000,
        },
    });
    try std.testing.expect(allowed.success);
    try std.testing.expectEqual(@as(u64, 1000000), allowed.gas_left);
    evm.depth = 0;
}

// TDD Tests for call method implementation
test "call method basic functionality - simple STOP" {
    const allocator = std.testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();
    var evm = try Evm(.{}).init(allocator, &db, regression_block_info, regression_context, 0, primitives.ZERO_ADDRESS);
    defer evm.deinit();

    const code_hash = try db.set_code(&[_]u8{0x00});
    try db.set_account(regression_contract.bytes, Account{
        .balance = 0,
        .nonce = 1,
        .code_hash = code_hash,
        .storage_root = @as([32]u8, @splat(0)),
    });

    var result = evm.call(.{ .call = .{
        .caller = primitives.ZERO_ADDRESS,
        .to = regression_contract,
        .value = 0,
        .input = &.{},
        .gas = 100000,
    } });
    defer result.deinit(allocator);

    // STOP costs nothing: the transaction pays the 21000 intrinsic gas.
    try std.testing.expect(result.success);
    try std.testing.expectEqual(@as(u64, 79000), result.gas_left);
    try std.testing.expectEqual(@as(usize, 0), result.output.len);
}

test "call method loads contract code from state" {
    const allocator = std.testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();
    var evm = try Evm(.{}).init(allocator, &db, regression_block_info, regression_context, 0, primitives.ZERO_ADDRESS);
    defer evm.deinit();

    // PUSH1 42, PUSH1 0, MSTORE, PUSH1 32, PUSH1 0, RETURN: 18 gas, returns the word 42.
    const contract_address: primitives.Address = .{ .bytes = [_]u8{
        0x12, 0x34, 0x56, 0x78, 0x90, 0x12, 0x34, 0x56, 0x78, 0x90,
        0x12, 0x34, 0x56, 0x78, 0x90, 0x12, 0x34, 0x56, 0x78, 0x90,
    } };
    const bytecode = [_]u8{ 0x60, 0x2a, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3 };
    const code_hash = try db.set_code(&bytecode);
    try db.set_account(contract_address.bytes, Account{
        .balance = 0,
        .nonce = 1,
        .code_hash = code_hash,
        .storage_root = @as([32]u8, @splat(0)),
    });

    var result = evm.call(.{ .call = .{
        .caller = primitives.ZERO_ADDRESS,
        .to = contract_address,
        .value = 0,
        .input = &.{},
        .gas = 100000,
    } });
    defer result.deinit(allocator);

    try std.testing.expect(result.success);
    try std.testing.expectEqual(@as(u64, 100000 - 21000 - 18), result.gas_left);
    try std.testing.expectEqual(@as(usize, 32), result.output.len);
    try std.testing.expectEqual(@as(u256, 42), std.mem.readInt(u256, result.output[0..32], .big));
}

test "call method handles CREATE operation" {
    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    const origin = primitives.ZERO_ADDRESS;
    var evm = try Evm(.{}).init(std.testing.allocator, &db, regression_block_info, regression_context, 0, origin);
    defer evm.deinit();

    // PUSH1 1, PUSH1 0, MSTORE, PUSH1 1, PUSH1 0, RETURN: deploys the 1-byte code 0x00 (STOP).
    const init_code = [_]u8{ 0x60, 0x01, 0x60, 0x00, 0x52, 0x60, 0x01, 0x60, 0x00, 0xF3 };
    var result = evm.call(.{ .create = .{ .caller = origin, .value = 0, .init_code = &init_code, .gas = 100000 } });
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(result.success);
    // Intrinsic 53000 + calldata 8*16 + 2*4 + 1 initcode word * 2 (EIP-3860), 18 gas of
    // execution and 200 gas of code deposit for 1 byte.
    try std.testing.expectEqual(@as(u64, 100000 - 53138 - 18 - 200), result.gas_left);
    const expected = try primitives.Address.fromHex("0xbd770416a3345f91e4b34576cb804a576fa48eb1");
    const created = result.created_address orelse return error.TestExpectedAddress;
    try std.testing.expectEqual(expected, created);
    try std.testing.expectEqualSlices(u8, &[_]u8{0x00}, try db.get_code_by_address(created.bytes));
    try std.testing.expectEqual(@as(u64, 1), ((try db.get_account(origin.bytes)) orelse Account.zero()).nonce);
}

test "call method handles gas limit properly" {
    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    const origin = primitives.ZERO_ADDRESS;
    var evm = try Evm(.{}).init(std.testing.allocator, &db, regression_block_info, regression_context, 0, origin);
    defer evm.deinit();

    // A gas limit below the 21000 intrinsic gas makes the transaction invalid: it changes
    // no state, not even the sender nonce, and reports why.
    for ([_]u64{ 10, 20999 }) |gas| {
        var refused = evm.call(.{ .call = .{ .caller = origin, .to = origin, .value = 0, .input = &.{}, .gas = gas } });
        defer refused.deinit(std.testing.allocator);
        try std.testing.expect(!refused.success);
        try std.testing.expectEqual(@as(u64, 0), refused.gas_left);
        const info = refused.error_info orelse return error.TestExpectedErrorInfo;
        try std.testing.expectEqualStrings("invalid transaction: gas limit is below the intrinsic gas cost", info);
        try std.testing.expectEqual(@as(u64, 0), ((try db.get_account(origin.bytes)) orelse Account.zero()).nonce);
    }

    // Exactly the intrinsic gas is a valid transaction with no gas left.
    var exact = evm.call(.{ .call = .{ .caller = origin, .to = origin, .value = 0, .input = &.{}, .gas = 21000 } });
    defer exact.deinit(std.testing.allocator);
    try std.testing.expect(exact.success);
    try std.testing.expectEqual(@as(u64, 0), exact.gas_left);
    try std.testing.expectEqual(@as(u64, 1), ((try db.get_account(origin.bytes)) orelse Account.zero()).nonce);
}

test "Journal - snapshot creation and management" {
    const journal_mod = @import("storage/journal.zig");
    const JournalType = journal_mod.Journal(.{});

    var journal = try JournalType.init(std.testing.allocator);
    defer journal.deinit();

    try std.testing.expectEqual(@as(u32, 0), journal.next_snapshot_id);
    try std.testing.expectEqual(@as(usize, 0), journal.entry_count());

    // Create snapshots
    const snapshot1 = try journal.create_snapshot();
    const snapshot2 = try journal.create_snapshot();
    const snapshot3 = try journal.create_snapshot();

    try std.testing.expectEqual(@as(u32, 0), snapshot1);
    try std.testing.expectEqual(@as(u32, 1), snapshot2);
    try std.testing.expectEqual(@as(u32, 2), snapshot3);
    try std.testing.expectEqual(@as(u32, 3), journal.next_snapshot_id);
}

test "Journal - storage change recording" {
    const journal_mod = @import("storage/journal.zig");
    const JournalType = journal_mod.Journal(.{});

    var journal = try JournalType.init(std.testing.allocator);
    defer journal.deinit();

    const snapshot_id = try journal.create_snapshot();
    const address = primitives.ZERO_ADDRESS;
    const key = 42;
    const original_value = 100;

    // Record storage change
    try journal.record_storage_change(snapshot_id, address, key, original_value);

    // Verify entry was recorded
    try std.testing.expectEqual(@as(usize, 1), journal.entry_count());
    const entry = journal.entries.items[0];
    try std.testing.expectEqual(snapshot_id, entry.snapshot_id);

    switch (entry.data) {
        .storage_change => |sc| {
            try std.testing.expectEqual(address, sc.address);
            try std.testing.expectEqual(key, sc.key);
            try std.testing.expectEqual(original_value, sc.original_value);
        },
        else => try std.testing.expect(false), // Should be storage_change
    }

    // Test get_original_storage
    const retrieved = journal.get_original_storage(address, key);
    try std.testing.expect(retrieved != null);
    try std.testing.expectEqual(original_value, retrieved.?);
}

test "Journal - revert to snapshot" {
    const journal_mod = @import("storage/journal.zig");
    const JournalType = journal_mod.Journal(.{});

    var journal = try JournalType.init(std.testing.allocator);
    defer journal.deinit();

    const snapshot1 = try journal.create_snapshot();
    const snapshot2 = try journal.create_snapshot();
    const snapshot3 = try journal.create_snapshot();

    // Add entries with different snapshot IDs
    try journal.record_storage_change(snapshot1, primitives.ZERO_ADDRESS, 1, 10);
    try journal.record_storage_change(snapshot1, primitives.ZERO_ADDRESS, 2, 20);
    try journal.record_storage_change(snapshot2, primitives.ZERO_ADDRESS, 3, 30);
    try journal.record_storage_change(snapshot3, primitives.ZERO_ADDRESS, 4, 40);

    try std.testing.expectEqual(@as(usize, 4), journal.entry_count());

    // Revert to snapshot2 - should remove entries with snapshot_id >= 2
    journal.revert_to_snapshot(snapshot2);

    try std.testing.expectEqual(@as(usize, 2), journal.entry_count());
    // Verify remaining entries are from snapshot1
    for (journal.entries.items) |entry| {
        try std.testing.expect(entry.snapshot_id < snapshot2);
    }
}

test "Journal - multiple entry types" {
    const journal_mod = @import("storage/journal.zig");
    const JournalType = journal_mod.Journal(.{});

    var journal = try JournalType.init(std.testing.allocator);
    defer journal.deinit();

    const snapshot_id = try journal.create_snapshot();
    const address = primitives.ZERO_ADDRESS;
    const code_hash = @as([32]u8, @splat(0xAB));

    // Record different types of changes
    try journal.record_storage_change(snapshot_id, address, 1, 100);
    try journal.record_balance_change(snapshot_id, address, 1000);
    try journal.record_nonce_change(snapshot_id, address, 5);
    try journal.record_code_change(snapshot_id, address, code_hash);

    try std.testing.expectEqual(@as(usize, 4), journal.entry_count());

    // Verify all entry types exist
    var storage_found = false;
    var balance_found = false;
    var nonce_found = false;
    var code_found = false;

    for (journal.entries.items) |entry| {
        switch (entry.data) {
            .storage_change => storage_found = true,
            .balance_change => balance_found = true,
            .nonce_change => nonce_found = true,
            .code_change => code_found = true,
            else => {},
        }
    }

    try std.testing.expect(storage_found);
    try std.testing.expect(balance_found);
    try std.testing.expect(nonce_found);
    try std.testing.expect(code_found);
}

test "Journal - empty revert" {
    const journal_mod = @import("storage/journal.zig");
    const JournalType = journal_mod.Journal(.{});

    var journal = try JournalType.init(std.testing.allocator);
    defer journal.deinit();

    // Reverting an empty journal is a no-op.
    journal.revert_to_snapshot(0);
    try std.testing.expectEqual(@as(usize, 0), journal.entry_count());

    const snapshot = try journal.create_snapshot();
    try journal.record_storage_change(snapshot, primitives.ZERO_ADDRESS, 1, 100);

    // A revert removes the entries recorded at or after its snapshot. A later snapshot
    // than every entry removes nothing; the entry's own snapshot removes it.
    journal.revert_to_snapshot(999);
    try std.testing.expectEqual(@as(usize, 1), journal.entry_count());
    journal.revert_to_snapshot(snapshot);
    try std.testing.expectEqual(@as(usize, 0), journal.entry_count());
}

test "EvmConfig - depth type selection" {
    const config_u8 = EvmConfig{ .max_call_depth = 255 };
    try std.testing.expectEqual(u8, config_u8.get_depth_type());

    const config_u11 = EvmConfig{ .max_call_depth = 1024 };
    try std.testing.expectEqual(u11, config_u11.get_depth_type());

    const config_boundary = EvmConfig{ .max_call_depth = 256 };
    try std.testing.expectEqual(u11, config_boundary.get_depth_type());
}

test "EvmConfig - custom configurations" {
    const custom_config = EvmConfig{
        .max_call_depth = 512,
        .stack_size = 256,
        .max_bytecode_size = 12288,
    };

    const CustomEvm = Evm(custom_config);

    // Create test database and verify custom EVM compiles
    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    // Database is now used directly

    const block_info = BlockInfo{
        .number = 1,
        .timestamp = 1000,
        .difficulty = 100,
        .gas_limit = 30000000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 1000000000,
        .prev_randao = @as([32]u8, @splat(0)),
    };

    const context = TransactionContext{
        .gas_limit = 1000000,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };

    var evm = try CustomEvm.init(std.testing.allocator, &db, block_info, context, 0, primitives.ZERO_ADDRESS);
    defer evm.deinit();

    try std.testing.expectEqual(@as(u10, 0), evm.depth); // Should be u10 for 512 max depth
}

test "TransactionContext creation and fields" {
    const context = TransactionContext{
        .gas_limit = 5000000,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 137, // Polygon
        .allow_gas_price_below_base_fee = true,
    };

    try std.testing.expectEqual(@as(u64, 5000000), context.gas_limit);
    try std.testing.expectEqual(primitives.ZERO_ADDRESS, context.coinbase);
    try std.testing.expectEqual(@as(u64, 137), context.chain_id);
}

test "Evm initialization with all parameters" {
    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    // Database is now used directly

    const block_info = BlockInfo{
        .number = 12345678,
        .timestamp = 1640995200, // 2022-01-01
        .difficulty = 15000000000000000,
        .gas_limit = 15000000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 25000000000, // 25 gwei
        .prev_randao = @as([32]u8, @splat(0xAB)),
    };

    const context = TransactionContext{
        .gas_limit = 300000,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1, // Mainnet
        .allow_gas_price_below_base_fee = true,
    };

    const gas_price: u256 = 30000000000; // 30 gwei
    const origin = primitives.ZERO_ADDRESS;

    const LondonEvm = Evm(.{ .eips = eips.Eips{ .hardfork = .LONDON } });
    var evm = try LondonEvm.init(std.testing.allocator, &db, block_info, context, gas_price, origin);
    defer evm.deinit();

    // Verify all fields were set correctly
    try std.testing.expectEqual(@as(u11, 0), evm.depth);
    try std.testing.expectEqual(block_info.number, evm.block_info.number);
    try std.testing.expectEqual(context.chain_id, evm.context.chain_id);
    try std.testing.expectEqual(gas_price, evm.gas_price);
    try std.testing.expectEqual(origin, evm.origin);
    try std.testing.expectEqual(Hardfork.LONDON, evm.get_hardfork());

    // Verify sub-components initialized
    try std.testing.expectEqual(@as(u32, 0), evm.journal.next_snapshot_id);
    try std.testing.expectEqual(@as(usize, 0), evm.journal.entry_count());
}
// Duplicate test removed - see earlier occurrence

test "Host interface - get_balance functionality" {
    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    // Database is now used directly

    const block_info = BlockInfo{
        .number = 1,
        .timestamp = 1000,
        .difficulty = 100,
        .gas_limit = 30000000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 1000000000,
        .prev_randao = @as([32]u8, @splat(0)),
    };

    const context = TransactionContext{
        .gas_limit = 1000000,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };

    var evm = try Evm(.{}).init(std.testing.allocator, &db, block_info, context, 0, primitives.ZERO_ADDRESS);
    defer evm.deinit();

    const address = primitives.ZERO_ADDRESS;
    const balance: u256 = 1000000000000000000; // 1 ETH

    // Set account balance in database
    const account = @import("storage/database_interface_account.zig").Account{
        .balance = balance,
        .nonce = 0,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    };
    try db.set_account(address.bytes, account);

    const retrieved_balance = evm.get_balance(address);
    try std.testing.expectEqual(balance, retrieved_balance);

    const zero_address: primitives.Address = .{ .bytes = [_]u8{1} ++ @as([19]u8, @splat(0)) };
    const zero_balance = evm.get_balance(zero_address);
    try std.testing.expectEqual(@as(u256, 0), zero_balance);
}

test "Host interface - storage operations" {
    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    // Database is now used directly

    const block_info = BlockInfo{
        .number = 1,
        .timestamp = 1000,
        .difficulty = 100,
        .gas_limit = 30000000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 1000000000,
        .prev_randao = @as([32]u8, @splat(0)),
    };

    const context = TransactionContext{
        .gas_limit = 1000000,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };

    var evm = try Evm(.{}).init(std.testing.allocator, &db, block_info, context, 0, primitives.ZERO_ADDRESS);
    defer evm.deinit();

    const address = primitives.ZERO_ADDRESS;
    const key: u256 = 42;
    const value: u256 = 0xDEADBEEF;

    // Initially should return zero
    const initial_value = evm.get_storage(address, key);
    try std.testing.expectEqual(@as(u256, 0), initial_value);

    // Set storage value
    try evm.set_storage(address, key, value);

    // Retrieve and verify
    const retrieved_value = evm.get_storage(address, key);
    try std.testing.expectEqual(value, retrieved_value);

    const different_key: u256 = 99;
    const different_value = evm.get_storage(address, different_key);
    try std.testing.expectEqual(@as(u256, 0), different_value);
}

test "Host interface - account_exists functionality" {
    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    // Database is now used directly

    const block_info = BlockInfo{
        .number = 1,
        .timestamp = 1000,
        .difficulty = 100,
        .gas_limit = 30000000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 1000000000,
        .prev_randao = @as([32]u8, @splat(0)),
    };

    const context = TransactionContext{
        .gas_limit = 1000000,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };

    var evm = try Evm(.{}).init(std.testing.allocator, &db, block_info, context, 0, primitives.ZERO_ADDRESS);
    defer evm.deinit();

    const address = primitives.ZERO_ADDRESS;
    const account = @import("storage/database_interface_account.zig").Account{
        .balance = 1000,
        .nonce = 1,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    };
    try db.set_account(address.bytes, account);

    const exists = evm.account_exists(address);
    try std.testing.expect(exists);

    const non_existing: primitives.Address = .{ .bytes = [_]u8{1} ++ @as([19]u8, @splat(0)) };
    const does_not_exist = evm.account_exists(non_existing);
    try std.testing.expect(!does_not_exist);
}

test "Host interface - call type differentiation" {
    const allocator = std.testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();
    const sender = regression_sender;
    const target = regression_callee;
    var evm = try Evm(.{}).init(allocator, &db, regression_block_info, regression_context, 0, sender);
    defer evm.deinit();
    try db.set_account(sender.bytes, Account{
        .balance = 1000,
        .nonce = 0,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    });

    // CALL transfers its value to the target.
    var call_result = evm.call(.{ .call = .{
        .caller = sender,
        .to = target,
        .value = 100,
        .input = &.{},
        .gas = 100000,
    } });
    defer call_result.deinit(allocator);
    try std.testing.expect(call_result.success);
    try std.testing.expectEqual(@as(u64, 79000), call_result.gas_left);
    try std.testing.expectEqual(@as(u256, 100), ((try db.get_account(target.bytes)) orelse Account.zero()).balance);
    try std.testing.expectEqual(@as(u256, 900), ((try db.get_account(sender.bytes)) orelse Account.zero()).balance);

    // STATICCALL and DELEGATECALL carry no value: balances do not move.
    var static_result = evm.call(.{ .staticcall = .{ .caller = sender, .to = target, .input = &.{}, .gas = 100000 } });
    defer static_result.deinit(allocator);
    try std.testing.expect(static_result.success);
    try std.testing.expectEqual(@as(u64, 79000), static_result.gas_left);

    var delegate_result = evm.call(.{ .delegatecall = .{
        .caller = sender,
        .to = target,
        .input = &.{},
        .gas = 100000,
    } });
    defer delegate_result.deinit(allocator);
    try std.testing.expect(delegate_result.success);
    try std.testing.expectEqual(@as(u64, 79000), delegate_result.gas_left);
    try std.testing.expectEqual(@as(u256, 100), ((try db.get_account(target.bytes)) orelse Account.zero()).balance);
    try std.testing.expectEqual(@as(u256, 900), ((try db.get_account(sender.bytes)) orelse Account.zero()).balance);
}

test "EVM CREATE operation - basic contract creation" {
    const allocator = std.testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();
    const caller_address: primitives.Address = .{ .bytes = [_]u8{0x01} ++ @as([19]u8, @splat(0)) };
    var evm = try Evm(.{}).init(allocator, &db, regression_block_info, regression_context, 0, caller_address);
    defer evm.deinit();
    try db.set_account(caller_address.bytes, Account{
        .balance = 1000000,
        .nonce = 0,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    });

    // PUSH1 1 (size), PUSH1 0 (offset), PUSH1 0 (value), PUSH1 0 (offset), MSTORE8, RETURN:
    // deploys the 1-byte code 0x00 (STOP).
    const init_code = [_]u8{ 0x60, 0x01, 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x53, 0xF3 };
    var result = evm.call(.{ .create = .{
        .caller = caller_address,
        .value = 0,
        .init_code = &init_code,
        .gas = 100000,
    } });
    defer result.deinit(allocator);

    try std.testing.expect(result.success);
    // Intrinsic 53000 + calldata 7*16 + 3*4 + 1 initcode word * 2 (EIP-3860), 18 gas of
    // execution and 200 gas of code deposit.
    try std.testing.expectEqual(@as(u64, 100000 - 53126 - 18 - 200), result.gas_left);

    // The address of the sender's nonce 0 (Yellow Paper eq. 85).
    const expected = try primitives.Address.fromHex("0x0742cb5613c40c305fdea246be6304dbce829c3c");
    const contract_address = result.created_address orelse return error.TestExpectedAddress;
    try std.testing.expectEqual(expected, contract_address);

    // EIP-161: the new account starts at nonce 1. The transaction incremented the sender nonce.
    const created_account = (try db.get_account(contract_address.bytes)) orelse return error.TestExpectedAccount;
    try std.testing.expectEqual(@as(u64, 1), created_account.nonce);
    try std.testing.expectEqualSlices(u8, &[_]u8{0x00}, try db.get_code_by_address(contract_address.bytes));
    const updated_caller = (try db.get_account(caller_address.bytes)) orelse return error.TestExpectedAccount;
    try std.testing.expectEqual(@as(u64, 1), updated_caller.nonce);
}

test "EVM CREATE operation - with value transfer" {
    const allocator = std.testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();
    const caller_address: primitives.Address = .{ .bytes = [_]u8{0x01} ++ @as([19]u8, @splat(0)) };
    var evm = try Evm(.{}).init(allocator, &db, regression_block_info, regression_context, 0, caller_address);
    defer evm.deinit();
    const initial_balance: u256 = 1000000;
    const transfer_value: u256 = 12345;
    try db.set_account(caller_address.bytes, Account{
        .balance = initial_balance,
        .nonce = 0,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    });

    // STOP STOP RETURN: the init code stops at once and deploys empty code.
    const init_code = [_]u8{ 0x00, 0x00, 0xF3 };
    var result = evm.call(.{ .create = .{
        .caller = caller_address,
        .value = transfer_value,
        .init_code = &init_code,
        .gas = 100000,
    } });
    defer result.deinit(allocator);

    try std.testing.expect(result.success);
    // Intrinsic 53000 + calldata 2*4 + 16 + 1 initcode word * 2.
    try std.testing.expectEqual(@as(u64, 100000 - 53026), result.gas_left);
    const contract_address = result.created_address orelse return error.TestExpectedAddress;
    const expected = try primitives.Address.fromHex("0x0742cb5613c40c305fdea246be6304dbce829c3c");
    try std.testing.expectEqual(expected, contract_address);

    // Gas price 0: the sender pays only the value.
    const caller_after = (try db.get_account(caller_address.bytes)) orelse return error.TestExpectedAccount;
    try std.testing.expectEqual(initial_balance - transfer_value, caller_after.balance);
    const contract_account = (try db.get_account(contract_address.bytes)) orelse return error.TestExpectedAccount;
    try std.testing.expectEqual(transfer_value, contract_account.balance);
    try std.testing.expectEqual(@as(usize, 0), (try db.get_code_by_address(contract_address.bytes)).len);
}

test "EVM CREATE operation - insufficient balance fails" {
    const allocator = std.testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();
    const caller_address: primitives.Address = .{ .bytes = [_]u8{0x01} ++ @as([19]u8, @splat(0)) };
    var evm = try Evm(.{}).init(allocator, &db, regression_block_info, regression_context, 0, caller_address);
    defer evm.deinit();
    try db.set_account(caller_address.bytes, Account{
        .balance = 100,
        .nonce = 0,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    });

    var result = evm.call(.{ .create = .{
        .caller = caller_address,
        .value = 1000,
        .init_code = &.{0x00},
        .gas = 100000,
    } });
    defer result.deinit(allocator);

    // A sender that cannot pay the value makes the transaction invalid: no gas is spent
    // and no state changes, not even the sender nonce.
    try std.testing.expect(!result.success);
    try std.testing.expectEqual(@as(u64, 0), result.gas_left);
    const info = result.error_info orelse return error.TestExpectedErrorInfo;
    try std.testing.expect(std.mem.startsWith(u8, info, "invalid transaction: "));
    const caller_after = (try db.get_account(caller_address.bytes)) orelse return error.TestExpectedAccount;
    try std.testing.expectEqual(@as(u64, 0), caller_after.nonce);
    try std.testing.expectEqual(@as(u256, 100), caller_after.balance);
    const would_be = try primitives.Address.fromHex("0x0742cb5613c40c305fdea246be6304dbce829c3c");
    try std.testing.expect((try db.get_account(would_be.bytes)) == null);
}

test "EVM CREATE2 operation - deterministic address creation" {
    const allocator = std.testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();
    const caller_address: primitives.Address = .{ .bytes = [_]u8{0x01} ++ @as([19]u8, @splat(0)) };
    var evm = try Evm(.{}).init(allocator, &db, regression_block_info, regression_context, 0, caller_address);
    defer evm.deinit();
    try db.set_account(caller_address.bytes, Account{
        .balance = 1000000,
        .nonce = 0,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    });

    // PUSH1 1 (size), PUSH1 0 (offset), RETURN: deploys one zero byte of memory.
    const init_code = [_]u8{ 0x60, 0x01, 0x60, 0x00, 0xF3 };
    var result = evm.call(.{ .create2 = .{
        .caller = caller_address,
        .value = 0,
        .init_code = &init_code,
        .salt = 0x1234567890ABCDEF,
        .gas = 100000,
    } });
    defer result.deinit(allocator);
    try std.testing.expect(result.success);

    // EIP-1014: keccak256(0xff ++ sender ++ salt as 32 big-endian bytes ++ keccak256(init code))[12..].
    const expected_address = try primitives.Address.fromHex("0x4914aef2bca5a5606621889260b7557990c09e41");
    const contract_address = result.created_address orelse return error.TestExpectedAddress;
    try std.testing.expectEqual(expected_address, contract_address);
    const created_account = (try db.get_account(contract_address.bytes)) orelse return error.TestExpectedAccount;
    try std.testing.expectEqual(@as(u64, 1), created_account.nonce);
    try std.testing.expectEqualSlices(u8, &[_]u8{0x00}, try db.get_code_by_address(contract_address.bytes));
}

test "EVM CREATE2 operation - same parameters produce same address" {
    const allocator = std.testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();
    const caller_address: primitives.Address = .{ .bytes = [_]u8{0x01} ++ @as([19]u8, @splat(0)) };
    var evm = try Evm(.{}).init(allocator, &db, regression_block_info, regression_context, 0, caller_address);
    defer evm.deinit();
    try db.set_account(caller_address.bytes, Account{
        .balance = 1000000,
        .nonce = 0,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    });

    // The CREATE2 address ignores the sender nonce (EIP-1014), so a second creation with the
    // same sender, salt and init code targets the account the first one made and collides
    // with it (EIP-684): it fails with all gas consumed and leaves that account untouched.
    const init_code = [_]u8{ 0x00, 0x00, 0xF3 };
    const params = Evm(.{}).CallParams{ .create2 = .{
        .caller = caller_address,
        .value = 0,
        .init_code = &init_code,
        .salt = 0xDEADBEEF,
        .gas = 100000,
    } };
    const expected_address = try primitives.Address.fromHex("0xfcd7da4229fc65d0c80156d0daca37666487b847");

    var first = evm.call(params);
    defer first.deinit(allocator);
    try std.testing.expect(first.success);
    try std.testing.expectEqual(expected_address, first.created_address orelse return error.TestExpectedAddress);

    var second = evm.call(params);
    defer second.deinit(allocator);
    try std.testing.expect(!second.success);
    try std.testing.expect(!second.reverted);
    try std.testing.expectEqual(@as(u64, 0), second.gas_left);
    try std.testing.expect(second.created_address == null);
    const created_account = (try db.get_account(expected_address.bytes)) orelse return error.TestExpectedAccount;
    try std.testing.expectEqual(@as(u64, 1), created_account.nonce);
    const caller_after = (try db.get_account(caller_address.bytes)) orelse return error.TestExpectedAccount;
    try std.testing.expectEqual(@as(u64, 2), caller_after.nonce);
}

test "EVM CREATE operation - collision detection" {
    const allocator = std.testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();
    const caller_address: primitives.Address = .{ .bytes = [_]u8{0x01} ++ @as([19]u8, @splat(0)) };
    var evm = try Evm(.{}).init(allocator, &db, regression_block_info, regression_context, 0, caller_address);
    defer evm.deinit();

    // An account with code and nonce 1 already sits at the address of the sender's nonce 0.
    const expected_address = try primitives.Address.fromHex("0x0742cb5613c40c305fdea246be6304dbce829c3c");
    const existing_code = [_]u8{ 0x60, 0x00 };
    const code_hash = try db.set_code(&existing_code);
    try db.set_account(expected_address.bytes, Account{
        .balance = 0,
        .nonce = 1,
        .code_hash = code_hash,
        .storage_root = @as([32]u8, @splat(0)),
    });
    try db.set_account(caller_address.bytes, Account{
        .balance = 1000000,
        .nonce = 0,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    });

    var result = evm.call(.{ .create = .{
        .caller = caller_address,
        .value = 0,
        .init_code = &.{0x00},
        .gas = 100000,
    } });
    defer result.deinit(allocator);

    // EIP-684: the creation fails as an exceptional halt with all gas consumed. The sender
    // nonce increment of the transaction stays; the existing account is untouched.
    try std.testing.expect(!result.success);
    try std.testing.expect(!result.reverted);
    try std.testing.expectEqual(@as(u64, 0), result.gas_left);
    try std.testing.expect(result.created_address == null);
    const caller_after = (try db.get_account(caller_address.bytes)) orelse return error.TestExpectedAccount;
    try std.testing.expectEqual(@as(u64, 1), caller_after.nonce);
    const existing_after = (try db.get_account(expected_address.bytes)) orelse return error.TestExpectedAccount;
    try std.testing.expectEqual(@as(u64, 1), existing_after.nonce);
    try std.testing.expectEqualSlices(u8, &existing_code, try db.get_code_by_address(expected_address.bytes));
}

test "EVM CREATE operation - init code execution and storage" {
    const allocator = std.testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();
    const caller_address: primitives.Address = .{ .bytes = [_]u8{0x01} ++ @as([19]u8, @splat(0)) };
    var evm = try Evm(.{}).init(allocator, &db, regression_block_info, regression_context, 0, caller_address);
    defer evm.deinit();
    try db.set_account(caller_address.bytes, Account{
        .balance = 1000000,
        .nonce = 0,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    });

    // SSTORE(0, 42); CODECOPY(0, 17, 4); RETURN(0, 4): stores 42 in the new account and
    // deploys the 4 bytes at offset 17 of the init code (PUSH1 1, ADD, STOP).
    const runtime_code = [_]u8{ 0x60, 0x01, 0x01, 0x00 };
    const init_code = [_]u8{
        0x60, 0x2A, 0x60, 0x00, 0x55, // SSTORE(0, 42)
        0x60, 0x04, 0x60, 0x11, 0x60, 0x00, 0x39, // CODECOPY(dest 0, offset 17, size 4)
        0x60, 0x04, 0x60, 0x00, 0xF3, // RETURN(0, 4)
    } ++ runtime_code;

    var result = evm.call(.{ .create = .{
        .caller = caller_address,
        .value = 0,
        .init_code = &init_code,
        .gas = 200000,
    } });
    defer result.deinit(allocator);
    try std.testing.expect(result.success);

    const contract_address = result.created_address orelse return error.TestExpectedAddress;
    const expected = try primitives.Address.fromHex("0x0742cb5613c40c305fdea246be6304dbce829c3c");
    try std.testing.expectEqual(expected, contract_address);
    try std.testing.expectEqual(@as(u256, 42), try db.get_storage(contract_address.bytes, 0));
    try std.testing.expectEqualSlices(u8, &runtime_code, try db.get_code_by_address(contract_address.bytes));
}

test "EVM CREATE/CREATE2 - nested contract creation" {
    const allocator = std.testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();
    const caller_address: primitives.Address = .{ .bytes = [_]u8{0x01} ++ @as([19]u8, @splat(0)) };
    var evm = try Evm(.{}).init(allocator, &db, regression_block_info, regression_context, 0, caller_address);
    defer evm.deinit();

    // Child init code: MSTORE8(0, 0); RETURN(0, 1). It deploys the 1-byte code 0x00.
    const child_init = [_]u8{ 0x60, 0x00, 0x60, 0x00, 0x53, 0x60, 0x01, 0x60, 0x00, 0xF3 };
    // Factory: CODECOPY(0, 22, 10) copies the child init code; CREATE(0, 0, 10); then
    // MSTORE(0, address) and RETURN(0, 32).
    const factory_bytecode = [_]u8{
        0x60, 0x0a, 0x60, 0x16, 0x60, 0x00, 0x39, // CODECOPY(dest 0, offset 22, size 10)
        0x60, 0x0a, 0x60, 0x00, 0x60, 0x00, 0xF0, // CREATE(value 0, offset 0, size 10)
        0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3, // MSTORE(0, address); RETURN(0, 32)
    } ++ child_init;
    const factory_address: primitives.Address = .{ .bytes = [_]u8{0x02} ++ @as([19]u8, @splat(0)) };
    const code_hash = try db.set_code(&factory_bytecode);
    try db.set_account(factory_address.bytes, Account{
        .balance = 0,
        .nonce = 1,
        .code_hash = code_hash,
        .storage_root = @as([32]u8, @splat(0)),
    });
    try db.set_account(caller_address.bytes, Account{
        .balance = 1000000,
        .nonce = 0,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    });

    var result = evm.call(.{ .call = .{
        .caller = caller_address,
        .to = factory_address,
        .value = 0,
        .input = &.{},
        .gas = 500000,
    } });
    defer result.deinit(allocator);
    try std.testing.expect(result.success);
    try std.testing.expectEqual(@as(usize, 32), result.output.len);

    // The returned word holds the address of the factory's nonce 1.
    const expected = try primitives.Address.fromHex("0x09c131eb14678e02bd53736036872aa9995c94d7");
    try std.testing.expectEqualSlices(u8, &@as([12]u8, @splat(0)), result.output[0..12]);
    try std.testing.expectEqualSlices(u8, &expected.bytes, result.output[12..32]);
    const child_account = (try db.get_account(expected.bytes)) orelse return error.TestExpectedAccount;
    try std.testing.expectEqual(@as(u64, 1), child_account.nonce);
    try std.testing.expectEqualSlices(u8, &[_]u8{0x00}, try db.get_code_by_address(expected.bytes));
    const factory_after = (try db.get_account(factory_address.bytes)) orelse return error.TestExpectedAccount;
    try std.testing.expectEqual(@as(u64, 2), factory_after.nonce);
}
test "EVM logs - emit_log functionality" {
    const allocator = std.testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();
    var evm = try Evm(.{}).init(allocator, &db, regression_block_info, regression_context, 0, primitives.ZERO_ADDRESS);
    defer evm.deinit();

    const test_address = primitives.ZERO_ADDRESS;
    const topics = [_]u256{ 0x1234, 0x5678 };
    try evm.emit_log(test_address, &topics, "test log data");

    try std.testing.expectEqual(@as(usize, 1), evm.logs.items.len);
    const event_log = evm.logAt(0);
    try std.testing.expectEqual(test_address, event_log.address);
    try std.testing.expectEqualSlices(u256, &topics, event_log.topics);
    try std.testing.expectEqualStrings("test log data", event_log.data);

    // takeLogs deep-clones topics and data onto evm.allocator so callers can free
    // the returned slice via CallResult.deinitLogsSlice / call_result_module.freeLogs
    // and keep using it safely after the EVM call arena resets.
    const taken_logs = try evm.takeLogs();
    defer call_result_module.freeLogs(evm.allocator, taken_logs);
    try std.testing.expectEqual(@as(usize, 1), taken_logs.len);
    try std.testing.expectEqualSlices(u256, &topics, taken_logs[0].topics);
    try std.testing.expectEqualStrings("test log data", taken_logs[0].data);
    try std.testing.expectEqual(@as(usize, 0), evm.logs.items.len);
}

test "EVM logs - included in CallResult" {
    const allocator = std.testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();
    var evm = try Evm(.{}).init(allocator, &db, regression_block_info, regression_context, 0, primitives.ZERO_ADDRESS);
    defer evm.deinit();

    // PUSH1 5 (size), PUSH1 0 (offset), LOG0, STOP: one log of 5 zero bytes, no topics.
    const bytecode = [_]u8{ 0x60, 0x05, 0x60, 0x00, 0xA0, 0x00 };
    const code_hash = try db.set_code(&bytecode);
    const contract_address: primitives.Address = .{ .bytes = [_]u8{0x12} ++ @as([19]u8, @splat(0)) };
    try db.set_account(contract_address.bytes, Account{
        .balance = 0,
        .nonce = 1,
        .code_hash = code_hash,
        .storage_root = @as([32]u8, @splat(0)),
    });

    var result = evm.call(.{ .call = .{
        .caller = primitives.ZERO_ADDRESS,
        .to = contract_address,
        .value = 0,
        .input = &.{},
        .gas = 100000,
    } });
    defer result.deinit(allocator);

    try std.testing.expect(result.success);
    // 3 + 3 + LOG0 (375 + 8 per byte * 5 + 3 for one memory word).
    try std.testing.expectEqual(@as(u64, 100000 - 21000 - 424), result.gas_left);
    try std.testing.expectEqual(@as(usize, 1), result.logs.len);
    try std.testing.expectEqual(contract_address, result.logs[0].address);
    try std.testing.expectEqual(@as(usize, 0), result.logs[0].topics.len);
    try std.testing.expectEqualSlices(u8, &@as([5]u8, @splat(0)), result.logs[0].data);
}

test "Host interface - hardfork compatibility checks" {
    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    // Database is now used directly

    const block_info = BlockInfo{
        .number = 1,
        .timestamp = 1000,
        .difficulty = 100,
        .gas_limit = 30000000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 1000000000,
        .prev_randao = @as([32]u8, @splat(0)),
    };

    const context = TransactionContext{
        .gas_limit = 1000000,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };

    // Test with different hardfork configurations
    const LondonEvm = Evm(.{ .eips = eips.Eips{ .hardfork = .LONDON } });
    var london_evm = try LondonEvm.init(std.testing.allocator, &db, block_info, context, 0, primitives.ZERO_ADDRESS);
    defer london_evm.deinit();

    try std.testing.expectEqual(Hardfork.LONDON, london_evm.get_hardfork());
    try std.testing.expect(london_evm.is_hardfork_at_least(.HOMESTEAD));
    try std.testing.expect(london_evm.is_hardfork_at_least(.LONDON));
    try std.testing.expect(!london_evm.is_hardfork_at_least(.CANCUN));

    const CancunEvm = Evm(.{ .eips = eips.Eips{ .hardfork = .CANCUN } });
    var cancun_evm = try CancunEvm.init(std.testing.allocator, &db, block_info, context, 0, primitives.ZERO_ADDRESS);
    defer cancun_evm.deinit();

    try std.testing.expectEqual(Hardfork.CANCUN, cancun_evm.get_hardfork());
    try std.testing.expect(cancun_evm.is_hardfork_at_least(.LONDON));
    try std.testing.expect(cancun_evm.is_hardfork_at_least(.CANCUN));
}

test "Host interface - access cost operations" {
    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    // Database is now used directly

    const block_info = BlockInfo{
        .number = 1,
        .timestamp = 1000,
        .difficulty = 100,
        .gas_limit = 30000000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 1000000000,
        .prev_randao = @as([32]u8, @splat(0)),
    };

    const context = TransactionContext{
        .gas_limit = 1000000,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };

    var evm = try Evm(.{}).init(std.testing.allocator, &db, block_info, context, 0, primitives.ZERO_ADDRESS);
    defer evm.deinit();

    const address = primitives.ZERO_ADDRESS;
    const slot: u256 = 42;

    // Test access costs (EIP-2929)
    const address_cost = try evm.access_address(address);
    const storage_cost = try evm.access_storage_slot(address, slot);

    // Cold access costs
    try std.testing.expectEqual(@as(u64, 2600), address_cost);
    try std.testing.expectEqual(@as(u64, 2100), storage_cost);
}

test "Host interface - input size validation" {
    const allocator = std.testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();
    const origin = primitives.ZERO_ADDRESS;
    var evm = try Evm(.{}).init(allocator, &db, regression_block_info, regression_context, 0, origin);
    defer evm.deinit();

    const large_input = try allocator.alloc(u8, 200000);
    defer allocator.free(large_input);
    @memset(large_input, 0xFF);

    // 200000 nonzero calldata bytes cost 3.2M gas, far above the 100000 gas limit: the
    // transaction is invalid and changes no state.
    var result = evm.call(.{ .call = .{
        .caller = origin,
        .to = origin,
        .value = 0,
        .input = large_input,
        .gas = 100000,
    } });
    defer result.deinit(allocator);

    try std.testing.expect(!result.success);
    try std.testing.expectEqual(@as(u64, 0), result.gas_left);
    const info = result.error_info orelse return error.TestExpectedErrorInfo;
    try std.testing.expect(std.mem.startsWith(u8, info, "invalid transaction: "));
    try std.testing.expectEqual(@as(u64, 0), ((try db.get_account(origin.bytes)) orelse Account.zero()).nonce);
}

test "Call types - CREATE2 with salt" {
    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    const origin = primitives.ZERO_ADDRESS;
    var evm = try Evm(.{}).init(std.testing.allocator, &db, regression_block_info, regression_context, 0, origin);
    defer evm.deinit();

    // PUSH1 0, PUSH1 0, RETURN: deploys empty code.
    const init_code = [_]u8{ 0x60, 0x00, 0x60, 0x00, 0xF3 };
    var result = evm.call(.{ .create2 = .{
        .caller = origin,
        .value = 0,
        .init_code = &init_code,
        .salt = 0x1234567890ABCDEF,
        .gas = 100000,
    } });
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(result.success);
    // EIP-1014 address of (sender 0, salt, keccak256(init code)).
    const expected = try primitives.Address.fromHex("0x1c6941e007c71a9a55dfa7ca10b23d787235a940");
    const created = result.created_address orelse return error.TestExpectedAddress;
    try std.testing.expectEqual(expected, created);
    try std.testing.expectEqual(@as(usize, 0), (try db.get_code_by_address(created.bytes)).len);
    const account = (try db.get_account(created.bytes)) orelse return error.TestExpectedAccount;
    try std.testing.expectEqual(@as(u64, 1), account.nonce);
}

test "Error handling - nested call depth tracking" {
    // Use smaller depth limit for testing
    const TestEvm = Evm(.{ .max_call_depth = 3 });

    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    // Database is now used directly

    const block_info = BlockInfo{
        .number = 1,
        .timestamp = 1000,
        .difficulty = 100,
        .gas_limit = 30000000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 1000000000,
        .prev_randao = @as([32]u8, @splat(0)),
    };

    const context = TransactionContext{
        .gas_limit = 1000000,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };

    var evm = try TestEvm.init(std.testing.allocator, &db, block_info, context, 0, primitives.ZERO_ADDRESS);
    defer evm.deinit();

    try std.testing.expectEqual(@as(u2, 0), evm.depth);

    const call_params = TestEvm.CallParams{
        .call = .{
            .caller = primitives.ZERO_ADDRESS,
            .to = primitives.ZERO_ADDRESS,
            .value = 0,
            .input = &.{},
            .gas = 100000,
        },
    };

    // `depth` counts active frames: a frame at 0-based depth d runs with depth d + 1
    // and may call while d < max_call_depth. With max_call_depth = 3, callers at
    // depth 1, 2 and 3 may call.
    evm.depth = 3;
    const result1 = evm.inner_call(call_params);
    try std.testing.expect(result1.success);
    try std.testing.expectEqual(@as(u11, 3), evm.depth); // Should restore depth

    // A caller already at 0-based depth 3 (4 active frames) may not, and gets the
    // call's gas back.
    evm.depth = 4;
    const result2 = evm.inner_call(call_params);
    try std.testing.expect(!result2.success);
    try std.testing.expectEqual(@as(u64, 100000), result2.gas_left);
    evm.depth = 0;
}

test "Error handling - precompile execution" {
    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    const origin = primitives.ZERO_ADDRESS;
    var evm = try Evm(.{}).init(std.testing.allocator, &db, regression_block_info, regression_context, 0, origin);
    defer evm.deinit();

    // ECRECOVER of an all-zero input (v = 0) recovers nothing: the call succeeds with
    // empty output and still costs the 3000 gas of the precompile.
    const input_data = @as([128]u8, @splat(0));
    var result = evm.call(.{ .call = .{
        .caller = origin,
        .to = primitives.Address.fromU256(1),
        .value = 0,
        .input = &input_data,
        .gas = 100000,
    } });
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(result.success);
    try std.testing.expectEqual(@as(usize, 0), result.output.len);
    // 21000 + 128 zero calldata bytes * 4 + 3000.
    try std.testing.expectEqual(@as(u64, 100000 - 21512 - 3000), result.gas_left);
}

test "Error handling - REVERT returns its data and the unused gas with and without step tracing" {
    const allocator = std.testing.allocator;
    // PUSH4 "FAIL", PUSH1 0, MSTORE, PUSH1 4 (size), PUSH1 28 (offset), REVERT: 18 gas.
    const bytecode = [_]u8{ 0x63, 0x46, 0x41, 0x49, 0x4c, 0x60, 0x00, 0x52, 0x60, 0x04, 0x60, 0x1c, 0xfd };
    const TracingEvm = Evm(.{ .tracer_config = .{ .enabled = true, .enable_step_capture = true } });
    inline for (.{ Evm(.{}), TracingEvm }) |E| {
        var db = Database.init(allocator);
        defer db.deinit();
        var vm = try E.init(allocator, &db, regression_block_info, regression_context, 0, primitives.ZERO_ADDRESS);
        defer vm.deinit();

        const code_hash = try db.set_code(&bytecode);
        try db.set_account(regression_contract.bytes, Account{
            .balance = 0,
            .nonce = 1,
            .code_hash = code_hash,
            .storage_root = @as([32]u8, @splat(0)),
        });

        var result = vm.call(.{ .call = .{
            .caller = primitives.ZERO_ADDRESS,
            .to = regression_contract,
            .value = 0,
            .input = &.{},
            .gas = 100_000,
        } });
        defer result.deinit(allocator);

        // A REVERT is a failure flagged as reverted, not an invalid transaction.
        try std.testing.expect(!result.success);
        try std.testing.expect(result.reverted);
        try std.testing.expect(result.error_info == null);
        try std.testing.expectEqualStrings("FAIL", result.output);
        try std.testing.expectEqual(@as(u64, 100_000 - 21000 - 18), result.gas_left);
        if (E.tracing_enabled) {
            const trace = result.trace orelse return error.TestExpectedTrace;
            try std.testing.expect(trace.steps.len > 0);
            try std.testing.expectEqual(@as(u8, 0x63), trace.steps[0].opcode);
            try std.testing.expectEqual(@as(u8, 0xfd), trace.steps[trace.steps.len - 1].opcode);
        }
    }
}

test "Error handling - REVERT with empty data is reported as a revert" {
    const allocator = std.testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();
    var vm = try Evm(.{}).init(allocator, &db, regression_block_info, regression_context, 0, primitives.ZERO_ADDRESS);
    defer vm.deinit();

    // PUSH1 0 (size), PUSH1 0 (offset), REVERT: 6 gas.
    const bytecode = [_]u8{ 0x60, 0x00, 0x60, 0x00, 0xfd };
    const code_hash = try db.set_code(&bytecode);
    try db.set_account(regression_contract.bytes, Account{
        .balance = 0,
        .nonce = 1,
        .code_hash = code_hash,
        .storage_root = @as([32]u8, @splat(0)),
    });

    var result = vm.call(.{ .call = .{
        .caller = primitives.ZERO_ADDRESS,
        .to = regression_contract,
        .value = 0,
        .input = &.{},
        .gas = 100_000,
    } });
    defer result.deinit(allocator);

    // Empty revert data still tells a REVERT apart from an exceptional halt: the flag is
    // set and the unused gas is returned.
    try std.testing.expect(!result.success);
    try std.testing.expect(result.reverted);
    try std.testing.expect(result.isRevert());
    try std.testing.expect(result.error_info == null);
    try std.testing.expectEqual(@as(usize, 0), result.output.len);
    try std.testing.expectEqual(@as(u64, 100_000 - 21000 - 6), result.gas_left);
}

test "Precompiles - IDENTITY precompile (0x04)" {
    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    const origin = primitives.ZERO_ADDRESS;
    var evm = try Evm(.{}).init(std.testing.allocator, &db, regression_block_info, regression_context, 0, origin);
    defer evm.deinit();

    const test_data = "Hello, World!";
    var result = evm.call(.{ .call = .{
        .caller = origin,
        .to = primitives.Address.fromU256(4),
        .value = 0,
        .input = test_data,
        .gas = 100000,
    } });
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(result.success);
    try std.testing.expectEqualStrings(test_data, result.output);
    // Execution costs 21000 + 13 * 16 calldata + 15 + 3 per word = 21226, below the
    // EIP-7623 floor of 21000 + 10 * 4 * 13 = 21520, so the floor is charged.
    try std.testing.expectEqual(@as(u64, 100000 - 21520), result.gas_left);
}

test "Precompiles - SHA256 precompile (0x02)" {
    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    const origin = primitives.ZERO_ADDRESS;
    var evm = try Evm(.{}).init(std.testing.allocator, &db, regression_block_info, regression_context, 0, origin);
    defer evm.deinit();

    var result = evm.call(.{ .call = .{
        .caller = origin,
        .to = primitives.Address.fromU256(2),
        .value = 0,
        .input = "",
        .gas = 100000,
    } });
    defer result.deinit(std.testing.allocator);

    // SHA-256 of the empty string (FIPS 180-4), for the base cost of 60 gas.
    var expected: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected, "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");
    try std.testing.expect(result.success);
    try std.testing.expectEqualSlices(u8, &expected, result.output);
    try std.testing.expectEqual(@as(u64, 100000 - 21000 - 60), result.gas_left);
}

test "Precompiles - disabled configuration" {
    const allocator = std.testing.allocator;
    const NoPrecompileEvm = Evm(.{ .enable_precompiles = false });
    var db = Database.init(allocator);
    defer db.deinit();
    const origin = primitives.ZERO_ADDRESS;
    var evm = try NoPrecompileEvm.init(allocator, &db, regression_block_info, regression_context, 0, origin);
    defer evm.deinit();

    const test_data = "Hello, World!";
    var result = evm.call(.{ .call = .{
        .caller = origin,
        .to = primitives.Address.fromU256(4),
        .value = 0,
        .input = test_data,
        .gas = 100000,
    } });
    defer result.deinit(allocator);

    // Without precompiles, 0x04 is an account without code: no output, and the
    // transaction pays only its calldata, here the EIP-7623 floor of 21000 + 10 * 4 * 13.
    try std.testing.expect(result.success);
    try std.testing.expectEqual(@as(usize, 0), result.output.len);
    try std.testing.expectEqual(@as(u64, 100000 - 21520), result.gas_left);
}
test "Precompiles - invalid precompile addresses" {
    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    const origin = primitives.ZERO_ADDRESS;
    var evm = try Evm(.{}).init(std.testing.allocator, &db, regression_block_info, regression_context, 0, origin);
    defer evm.deinit();

    // 0x12 follows the last Osaka precompile in the 0x01-0x11 range: it is an account
    // without code, and the call pays only the intrinsic gas.
    var plain = evm.call(.{ .call = .{
        .caller = origin,
        .to = primitives.Address.fromU256(0x12),
        .value = 0,
        .input = &.{},
        .gas = 100000,
    } });
    defer plain.deinit(std.testing.allocator);
    try std.testing.expect(plain.success);
    try std.testing.expectEqual(@as(u64, 79000), plain.gas_left);

    // 0x0b is BLS12_G1ADD from Prague (EIP-2537). Its input must be 256 bytes; an empty
    // input is an error that consumes all gas.
    var bls = evm.call(.{ .call = .{
        .caller = origin,
        .to = primitives.Address.fromU256(0x0b),
        .value = 0,
        .input = &.{},
        .gas = 100000,
    } });
    defer bls.deinit(std.testing.allocator);
    try std.testing.expect(!bls.success);
    try std.testing.expect(!bls.reverted);
    try std.testing.expectEqual(@as(u64, 0), bls.gas_left);
}

// ============================================================================
// Minimal Debug Tests for Benchmark Investigation
// ============================================================================

test "Gas limit - an infinite loop is invalid below the intrinsic gas and halts out of gas above it" {
    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    const origin = primitives.ZERO_ADDRESS;
    var evm = try Evm(.{}).init(std.testing.allocator, &db, regression_block_info, regression_context, 0, origin);
    defer evm.deinit();

    // JUMPDEST, PUSH1 0, JUMP: loops until the gas runs out.
    const loop_bytecode = [_]u8{ 0x5b, 0x60, 0x00, 0x56 };
    const code_hash = try db.set_code(&loop_bytecode);
    try db.set_account(regression_contract.bytes, Account{
        .nonce = 1,
        .balance = 0,
        .code_hash = code_hash,
        .storage_root = @as([32]u8, @splat(0)),
    });

    for ([_]u64{ 100, 30_000, 1_000_000 }) |gas| {
        var result = evm.call(.{ .call = .{
            .caller = origin,
            .to = regression_contract,
            .value = 0,
            .input = &.{},
            .gas = gas,
        } });
        defer result.deinit(std.testing.allocator);
        // Below 21000 the transaction is invalid; above, the loop is an exceptional halt
        // that consumes all gas.
        try std.testing.expect(!result.success);
        try std.testing.expect(!result.reverted);
        try std.testing.expectEqual(@as(u64, 0), result.gas_left);
        try std.testing.expectEqual(gas < 21000, result.error_info != null);
    }
    // Only the two valid transactions incremented the sender nonce.
    try std.testing.expectEqual(@as(u64, 2), ((try db.get_account(origin.bytes)) orelse Account.zero()).nonce);
}

test "Gas accounting - calls to an empty account, a STOP and a short program" {
    const allocator = std.testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();
    const origin = primitives.ZERO_ADDRESS;
    var evm = try Evm(.{}).init(allocator, &db, regression_block_info, regression_context, 0, origin);
    defer evm.deinit();

    const stop_address: primitives.Address = .{ .bytes = [_]u8{0x62} ++ @as([19]u8, @splat(0)) };
    const add_address: primitives.Address = .{ .bytes = [_]u8{0x63} ++ @as([19]u8, @splat(0)) };
    // PUSH1 5, PUSH1 3, ADD, PUSH1 0, MSTORE, STOP: 3 + 3 + 3 + 3 + 6 = 18 gas.
    const add_bytecode = [_]u8{ 0x60, 0x05, 0x60, 0x03, 0x01, 0x60, 0x00, 0x52, 0x00 };
    const stop_hash = try db.set_code(&[_]u8{0x00});
    try db.set_account(stop_address.bytes, Account{
        .nonce = 1,
        .balance = 0,
        .code_hash = stop_hash,
        .storage_root = @as([32]u8, @splat(0)),
    });
    const add_hash = try db.set_code(&add_bytecode);
    try db.set_account(add_address.bytes, Account{
        .nonce = 1,
        .balance = 0,
        .code_hash = add_hash,
        .storage_root = @as([32]u8, @splat(0)),
    });

    // Every transaction pays the 21000 intrinsic gas; an empty account and STOP add nothing.
    const empty_address: primitives.Address = .{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{99} };
    const Case = struct { to: primitives.Address, execution_gas: u64 };
    const cases = [_]Case{
        .{ .to = empty_address, .execution_gas = 0 },
        .{ .to = stop_address, .execution_gas = 0 },
        .{ .to = add_address, .execution_gas = 18 },
    };
    for (cases) |case| {
        var result = evm.call(.{ .call = .{
            .caller = origin,
            .to = case.to,
            .value = 0,
            .input = &.{},
            .gas = 100000,
        } });
        defer result.deinit(allocator);
        try std.testing.expect(result.success);
        try std.testing.expectEqual(100000 - 21000 - case.execution_gas, result.gas_left);
    }
}

test "Gas accounting - a 3001-byte program is charged per instruction" {
    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    const origin = primitives.ZERO_ADDRESS;
    var evm = try Evm(.{}).init(std.testing.allocator, &db, regression_block_info, regression_context, 0, origin);
    defer evm.deinit();

    // 1000 * (PUSH1 0x42, POP), STOP: 1000 * (3 + 2) = 5000 gas of execution.
    var large_bytecode: [3001]u8 = undefined;
    for (0..1000) |i| large_bytecode[i * 3 ..][0..3].* = .{ 0x60, 0x42, 0x50 };
    large_bytecode[3000] = 0x00;
    const code_hash = try db.set_code(&large_bytecode);
    try db.set_account(regression_contract.bytes, Account{
        .nonce = 1,
        .balance = 0,
        .code_hash = code_hash,
        .storage_root = @as([32]u8, @splat(0)),
    });

    for ([_]u64{ 10000, 50000, 100000, 500000 }) |gas_limit| {
        var result = evm.call(.{ .call = .{
            .caller = origin,
            .to = regression_contract,
            .value = 0,
            .input = &.{},
            .gas = gas_limit,
        } });
        defer result.deinit(std.testing.allocator);
        if (gas_limit < 21000) {
            // Below the intrinsic gas the transaction is invalid.
            try std.testing.expect(!result.success);
            try std.testing.expectEqual(@as(u64, 0), result.gas_left);
        } else {
            try std.testing.expect(result.success);
            try std.testing.expectEqual(gas_limit - 21000 - 5000, result.gas_left);
        }
    }
}

test "Security - bounds checking and edge cases" {
    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    const origin = primitives.ZERO_ADDRESS;
    var evm = try Evm(.{}).init(std.testing.allocator, &db, regression_block_info, regression_context, 0, origin);
    defer evm.deinit();

    // The largest u64 gas limit exceeds every limit the EVM accepts (frame gas capacity,
    // EIP-7825 cap): the transaction is invalid and returns no gas.
    var max_gas_result = evm.call(.{ .call = .{
        .caller = origin,
        .to = origin,
        .value = 0,
        .input = &.{},
        .gas = std.math.maxInt(u64),
    } });
    defer max_gas_result.deinit(std.testing.allocator);
    try std.testing.expect(!max_gas_result.success);
    try std.testing.expectEqual(@as(u64, 0), max_gas_result.gas_left);
    const info = max_gas_result.error_info orelse return error.TestExpectedErrorInfo;
    try std.testing.expect(std.mem.startsWith(u8, info, "invalid transaction: "));

    const invalid_address: primitives.Address = .{ .bytes = @as([20]u8, @splat(0xFF)) };
    try std.testing.expectEqual(@as(u256, 0), evm.get_balance(invalid_address));
    try std.testing.expect(!evm.account_exists(invalid_address));

    const max_key: u256 = std.math.maxInt(u256);
    const max_value: u256 = std.math.maxInt(u256);
    try evm.set_storage(primitives.ZERO_ADDRESS, max_key, max_value);
    try std.testing.expectEqual(max_value, evm.get_storage(primitives.ZERO_ADDRESS, max_key));
}

test "EVM with fusion disabled - PUSH PUSH ADD returns the sum" {
    const allocator = std.testing.allocator;
    const UnfusedEvm = Evm(.{ .enable_fusion = false });
    var db = Database.init(allocator);
    defer db.deinit();
    const origin = primitives.ZERO_ADDRESS;
    var evm = try UnfusedEvm.init(allocator, &db, regression_block_info, regression_context, 0, origin);
    defer evm.deinit();

    // PUSH1 5, PUSH1 3, ADD, PUSH1 0, MSTORE, PUSH1 32, PUSH1 0, RETURN: 24 gas.
    const bytecode = [_]u8{ 0x60, 0x05, 0x60, 0x03, 0x01, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3 };
    const code_hash = try db.set_code(&bytecode);
    try db.set_account(regression_contract.bytes, Account{
        .balance = 0,
        .nonce = 1,
        .code_hash = code_hash,
        .storage_root = @as([32]u8, @splat(0)),
    });

    var result = evm.call(.{ .call = .{
        .caller = origin,
        .to = regression_contract,
        .value = 0,
        .input = &.{},
        .gas = 100000,
    } });
    defer result.deinit(allocator);
    try std.testing.expect(result.success);
    try std.testing.expectEqual(@as(usize, 32), result.output.len);
    try std.testing.expectEqual(@as(u256, 8), std.mem.readInt(u256, result.output[0..32], .big));
    try std.testing.expectEqual(@as(u64, 100000 - 21000 - 24), result.gas_left);
}

test "EVM with fusion enabled - PUSH PUSH ADD returns the sum" {
    const allocator = std.testing.allocator;
    const FusedEvm = Evm(.{});
    var db = Database.init(allocator);
    defer db.deinit();
    const origin = primitives.ZERO_ADDRESS;
    var evm = try FusedEvm.init(allocator, &db, regression_block_info, regression_context, 0, origin);
    defer evm.deinit();

    // PUSH1 5, PUSH1 3, ADD, PUSH1 0, MSTORE, PUSH1 32, PUSH1 0, RETURN: 24 gas, whether
    // or not pushes are fused with the instructions that consume them.
    const bytecode = [_]u8{ 0x60, 0x05, 0x60, 0x03, 0x01, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3 };
    const code_hash = try db.set_code(&bytecode);
    try db.set_account(regression_contract.bytes, Account{
        .balance = 0,
        .nonce = 1,
        .code_hash = code_hash,
        .storage_root = @as([32]u8, @splat(0)),
    });

    var result = evm.call(.{ .call = .{
        .caller = origin,
        .to = regression_contract,
        .value = 0,
        .input = &.{},
        .gas = 100000,
    } });
    defer result.deinit(allocator);
    try std.testing.expect(result.success);
    try std.testing.expectEqual(@as(usize, 32), result.output.len);
    try std.testing.expectEqual(@as(u256, 8), std.mem.readInt(u256, result.output[0..32], .big));
    try std.testing.expectEqual(@as(u64, 100000 - 21000 - 24), result.gas_left);
}

test "EVM contract execution - MSTORE and RETURN of one word" {
    const allocator = std.testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();
    const origin = primitives.ZERO_ADDRESS;
    var evm = try Evm(.{}).init(allocator, &db, regression_block_info, regression_context, 0, origin);
    defer evm.deinit();

    // PUSH1 0x42, PUSH1 0, MSTORE, PUSH1 32, PUSH1 0, RETURN: 18 gas.
    const test_bytecode = [_]u8{ 0x60, 0x42, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3 };
    const code_hash = try db.set_code(&test_bytecode);
    try db.set_account(regression_contract.bytes, Account{
        .nonce = 1,
        .balance = 0,
        .code_hash = code_hash,
        .storage_root = @as([32]u8, @splat(0)),
    });

    var result = evm.call(.{ .call = .{
        .caller = origin,
        .to = regression_contract,
        .value = 0,
        .input = &.{},
        .gas = 100000,
    } });
    defer result.deinit(allocator);

    try std.testing.expect(result.success);
    try std.testing.expectEqual(@as(u64, 100000 - 21000 - 18), result.gas_left);
    try std.testing.expectEqual(@as(usize, 32), result.output.len);
    try std.testing.expectEqual(@as(u256, 0x42), std.mem.readInt(u256, result.output[0..32], .big));
}

test "Precompile - IDENTITY (0x04) basic functionality" {
    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    const origin = primitives.ZERO_ADDRESS;
    var evm = try Evm(.{}).init(std.testing.allocator, &db, regression_block_info, regression_context, 0, origin);
    defer evm.deinit();

    const input_data = "Hello, World!";
    var result = evm.call(.{ .call = .{
        .caller = origin,
        .to = primitives.Address.fromU256(4),
        .value = 0,
        .input = input_data,
        .gas = 100000,
    } });
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(result.success);
    try std.testing.expectEqualSlices(u8, input_data, result.output);
    // The EIP-7623 calldata floor (21000 + 10 * 4 * 13) exceeds 21000 + 208 + 18.
    try std.testing.expectEqual(@as(u64, 100000 - 21520), result.gas_left);
}

test "Precompile - SHA256 (0x02) basic functionality" {
    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    const origin = primitives.ZERO_ADDRESS;
    var evm = try Evm(.{}).init(std.testing.allocator, &db, regression_block_info, regression_context, 0, origin);
    defer evm.deinit();

    var result = evm.call(.{ .call = .{
        .caller = origin,
        .to = primitives.Address.fromU256(2),
        .value = 0,
        .input = "abc",
        .gas = 100000,
    } });
    defer result.deinit(std.testing.allocator);

    // SHA-256("abc") (FIPS 180-4 example); 21000 + 3 * 16 calldata + 60 + 12 per word.
    const expected = [_]u8{
        0xba, 0x78, 0x16, 0xbf, 0x8f, 0x01, 0xcf, 0xea, 0x41, 0x41, 0x40, 0xde, 0x5d, 0xae, 0x22, 0x23,
        0xb0, 0x03, 0x61, 0xa3, 0x96, 0x17, 0x7a, 0x9c, 0xb4, 0x10, 0xff, 0x61, 0xf2, 0x00, 0x15, 0xad,
    };
    try std.testing.expect(result.success);
    try std.testing.expectEqualSlices(u8, &expected, result.output);
    try std.testing.expectEqual(@as(u64, 100000 - 21048 - 72), result.gas_left);
}

test "Precompile - ECRECOVER (0x01) recovers the signer and returns nothing for an invalid signature" {
    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    const origin = primitives.ZERO_ADDRESS;
    var evm = try Evm(.{}).init(std.testing.allocator, &db, regression_block_info, regression_context, 0, origin);
    defer evm.deinit();

    // geth core/vm/contracts_test.go "ValidKey": hash, v = 28, r, s.
    var valid_input: [128]u8 = undefined;
    _ = try std.fmt.hexToBytes(&valid_input, "18c547e4f7b0f325ad1e56f57e26c745b09a3e503d86e00e5255ff7f715d3d1c" ++
        "000000000000000000000000000000000000000000000000000000000000001c" ++
        "73b1693892219d736caba55bdb67216e485557ea6b6af75f37096c9aa6a5a75f" ++
        "eeb940b1d03b21e36b0e47e79769f095fe2ab855bd91e3a38756b7d75a9c4549");
    var expected: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected, "000000000000000000000000a94f5374fce5edbc8e2a8697c15331677e6ebf0b");
    // An all-zero input has v = 0, which is not 27 or 28: nothing is recovered.
    const invalid_input = @as([128]u8, @splat(0));

    const Case = struct { input: []const u8, output: []const u8, gas_left: u64 };
    const cases = [_]Case{
        // 3000 gas plus calldata: the floor does not apply.
        .{ .input = &valid_input, .output = &expected, .gas_left = 74324 },
        .{ .input = &invalid_input, .output = &.{}, .gas_left = 100000 - 21512 - 3000 },
    };
    for (cases) |case| {
        var result = evm.call(.{ .call = .{
            .caller = origin,
            .to = primitives.Address.fromU256(1),
            .value = 0,
            .input = case.input,
            .gas = 100000,
        } });
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(result.success);
        try std.testing.expectEqualSlices(u8, case.output, result.output);
        try std.testing.expectEqual(case.gas_left, result.gas_left);
    }
}

test "Precompile - RIPEMD160 (0x03) returns the digest left-padded to 32 bytes" {
    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    const origin = primitives.ZERO_ADDRESS;
    var evm = try Evm(.{}).init(std.testing.allocator, &db, regression_block_info, regression_context, 0, origin);
    defer evm.deinit();

    var result = evm.call(.{ .call = .{
        .caller = origin,
        .to = primitives.Address.fromU256(3),
        .value = 0,
        .input = "test data",
        .gas = 100000,
    } });
    defer result.deinit(std.testing.allocator);

    // RIPEMD-160("test data") = feaf1fb8e0a8cd67d52ac4b437cd0660addd947b, after 12 zero bytes.
    var expected = @as([32]u8, @splat(0));
    _ = try std.fmt.hexToBytes(expected[12..], "feaf1fb8e0a8cd67d52ac4b437cd0660addd947b");
    try std.testing.expect(result.success);
    try std.testing.expectEqualSlices(u8, &expected, result.output);
    // 21000 + 9 * 16 calldata + 600 + 120 per word.
    try std.testing.expectEqual(@as(u64, 100000 - 21144 - 720), result.gas_left);
}

test "Precompile - MODEXP (0x05) computes 3^4 mod 5" {
    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    const origin = primitives.ZERO_ADDRESS;
    var evm = try Evm(.{}).init(std.testing.allocator, &db, regression_block_info, regression_context, 0, origin);
    defer evm.deinit();

    // base_len = exp_len = mod_len = 1, base 3, exponent 4, modulus 5 (EIP-198).
    var input: [99]u8 = @as([99]u8, @splat(0));
    input[31] = 1;
    input[63] = 1;
    input[95] = 1;
    input[96] = 3;
    input[97] = 4;
    input[98] = 5;
    var result = evm.call(.{ .call = .{
        .caller = origin,
        .to = primitives.Address.fromU256(5),
        .value = 0,
        .input = &input,
        .gas = 100000,
    } });
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(result.success);
    try std.testing.expectEqualSlices(u8, &[_]u8{1}, result.output);
    // 21000 + 6 * 16 + 93 * 4 + 500 (EIP-7883 minimum) = 21968 is below the EIP-7623 floor
    // of 21000 + 10 * (93 + 4 * 6) = 22170.
    try std.testing.expectEqual(@as(u64, 100000 - 22170), result.gas_left);
}

test "Precompile - BN254 ECADD (0x06) of two points at infinity is the point at infinity" {
    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    const origin = primitives.ZERO_ADDRESS;
    var evm = try Evm(.{}).init(std.testing.allocator, &db, regression_block_info, regression_context, 0, origin);
    defer evm.deinit();

    // (0, 0) encodes the point at infinity (EIP-196).
    const ecadd_input = @as([128]u8, @splat(0));
    var result = evm.call(.{ .call = .{
        .caller = origin,
        .to = primitives.Address.fromU256(6),
        .value = 0,
        .input = &ecadd_input,
        .gas = 100000,
    } });
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(result.success);
    try std.testing.expectEqualSlices(u8, &@as([64]u8, @splat(0)), result.output);
    // 21000 + 128 * 4 + 150 (EIP-1108) is below the EIP-7623 floor of 21000 + 10 * 128.
    try std.testing.expectEqual(@as(u64, 100000 - 22280), result.gas_left);
}

test "Precompile - BLAKE2F (0x09) compresses EIP-152 vectors" {
    const allocator = std.testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();
    const origin = primitives.ZERO_ADDRESS;
    var evm = try Evm(.{}).init(allocator, &db, regression_block_info, regression_context, 0, origin);
    defer evm.deinit();

    // EIP-152 test vector 5: 12 rounds over "abc" with the BLAKE2b-512 parameter block
    // and the final flag set. The output is BLAKE2b-512("abc") (RFC 7693 appendix A).
    var abc_input: [213]u8 = undefined;
    _ = try std.fmt.hexToBytes(&abc_input, "0000000c48c9bdf267e6096a3ba7ca8485ae67bb2bf894fe72f3" ++
        "6e3cf1361d5f3af54fa5d182e6ad7f520e511f6c3e2b8c68059b6bbd41fbabd9831f79217e1319cde05b616263" ++
        "00000000000000000000000000000000000000000000000000" ++
        "0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" ++
        "0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" ++
        "0300000000000000" ++ "0000000000000000" ++ "01");
    var abc_output: [64]u8 = undefined;
    _ = try std.fmt.hexToBytes(&abc_output, "ba80a53f981c4d0d6a2797b69f12f6e94c212f14685ac4b74b12bb6fdbffa2d1" ++
        "7d87c5392aab792dc252d5de4533cc9518d38aa8dbf1925ab92386edd4009923");
    // Zero rounds over a zero state, block and counter: h'[i] = h[i] ^ v[i] ^ v[i + 8] with
    // v = h ++ IV, so the output is the BLAKE2b IV in little-endian words.
    const zero_input = @as([213]u8, @splat(0));
    var iv_output: [64]u8 = undefined;
    _ = try std.fmt.hexToBytes(&iv_output, "08c9bcf367e6096a3ba7ca8485ae67bb2bf894fe72f36e3cf1361d5f3af54fa5" ++
        "d182e6ad7f520e511f6c3e2b8c68059b6bbd41fbabd9831f79217e1319cde05b");

    const Case = struct { input: []const u8, output: []const u8, gas_left: u64 };
    const cases = [_]Case{
        // 1 gas per round; both inputs pay the EIP-7623 calldata floor.
        .{ .input = &abc_input, .output = &abc_output, .gas_left = 74770 },
        .{ .input = &zero_input, .output = &iv_output, .gas_left = 100000 - 21000 - 10 * 213 },
    };
    for (cases) |case| {
        var result = evm.call(.{ .call = .{
            .caller = origin,
            .to = primitives.Address.fromU256(9),
            .value = 0,
            .input = case.input,
            .gas = 100000,
        } });
        defer result.deinit(allocator);
        try std.testing.expect(result.success);
        try std.testing.expectEqualSlices(u8, case.output, result.output);
        try std.testing.expectEqual(case.gas_left, result.gas_left);
    }
}

test "EVM instances sharing one database run calls one after another" {
    const allocator = std.testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();

    const code_hash = try db.set_code(&[_]u8{0x00});
    try db.set_account(regression_contract.bytes, Account{
        .nonce = 1,
        .balance = 0,
        .code_hash = code_hash,
        .storage_root = @as([32]u8, @splat(0)),
    });
    const origin = primitives.ZERO_ADDRESS;
    const call_params = Evm(.{}).CallParams{ .call = .{
        .caller = origin,
        .to = regression_contract,
        .value = 0,
        .input = &[_]u8{0x00},
        .gas = 100000,
    } };

    // One zero calldata byte: the EIP-7623 floor of 21000 + 10 is charged.
    var evm_instance = try Evm(.{}).init(allocator, &db, regression_block_info, regression_context, 0, origin);
    defer evm_instance.deinit();
    var result = evm_instance.call(call_params);
    defer result.deinit(allocator);
    try std.testing.expect(result.success);
    try std.testing.expectEqual(@as(u64, 100000 - 21010), result.gas_left);

    // Short-lived instances on the same database, each destroyed before the next one runs.
    for (0..3) |_| {
        var temp_evm = try Evm(.{}).init(allocator, &db, regression_block_info, regression_context, 0, origin);
        defer temp_evm.deinit();
        var temp_result = temp_evm.call(call_params);
        defer temp_result.deinit(allocator);
        try std.testing.expect(temp_result.success);
        try std.testing.expectEqual(@as(u64, 100000 - 21010), temp_result.gas_left);
    }
    try std.testing.expectEqual(@as(u64, 4), ((try db.get_account(origin.bytes)) orelse Account.zero()).nonce);
}

// ============================================================================
// Cross-Contract CREATE Interaction Tests
// ============================================================================

test "CREATE interaction - deployed contract can be called" {
    const allocator = std.testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();
    const sender: primitives.Address = .{ .bytes = @as([20]u8, @splat(0x01)) };
    const gas_price: u256 = 20_000_000_000;
    var evm_instance = try Evm(.{}).init(allocator, &db, regression_block_info, regression_context, gas_price, sender);
    defer evm_instance.deinit();
    try db.set_account(sender.bytes, Account{
        .balance = 1_000_000_000_000_000_000,
        .nonce = 0,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    });

    // Runtime: MSTORE(0, 42); RETURN(0, 32). The init code CODECOPYs the 10 runtime bytes
    // that follow its 12 bytes and returns them.
    const runtime_code = [_]u8{ 0x60, 0x2A, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3 };
    const init_code = [_]u8{
        0x60, 0x0a, 0x60, 0x0c, 0x60, 0x00, 0x39, 0x60, 0x0a, 0x60, 0x00, 0xF3,
    } ++ runtime_code;

    var create_result = evm_instance.call(.{ .create = .{
        .caller = sender,
        .value = 0,
        .init_code = &init_code,
        .gas = 1_000_000,
    } });
    defer create_result.deinit(allocator);
    try std.testing.expect(create_result.success);
    const contract_address = create_result.created_address orelse return error.TestExpectedAddress;
    const expected = try primitives.Address.fromHex("0x1c81a61a407017c58397a47d2ab28191b9b8ec9b");
    try std.testing.expectEqual(expected, contract_address);
    try std.testing.expectEqualSlices(u8, &runtime_code, try db.get_code_by_address(contract_address.bytes));

    var call_result = evm_instance.call(.{ .call = .{
        .caller = sender,
        .to = contract_address,
        .value = 0,
        .input = &.{},
        .gas = 100_000,
    } });
    defer call_result.deinit(allocator);
    try std.testing.expect(call_result.success);
    try std.testing.expectEqual(@as(usize, 32), call_result.output.len);
    try std.testing.expectEqual(@as(u256, 42), std.mem.readInt(u256, call_result.output[0..32], .big));
}
test "CREATE interaction - factory creates and initializes child contracts" {
    const allocator = std.testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();
    const sender: primitives.Address = .{ .bytes = @as([20]u8, @splat(0x01)) };
    const gas_price: u256 = 20_000_000_000;
    var evm_instance = try Evm(.{}).init(allocator, &db, regression_block_info, regression_context, gas_price, sender);
    defer evm_instance.deinit();
    try db.set_account(sender.bytes, Account{
        .balance = 1_000_000_000_000_000_000,
        .nonce = 0,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    });

    // Child runtime: MSTORE(0, SLOAD(0)); RETURN(0, 32).
    const child_runtime = [_]u8{ 0x60, 0x00, 0x54, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3 };
    // Child init code (36 bytes, then a 32-byte constructor argument): CODECOPY(0, 36, 32)
    // and SSTORE(0, MLOAD(0)) store the argument; CODECOPY(0, 25, 11) and RETURN(0, 11)
    // deploy the runtime.
    const child_init = [_]u8{
        0x60, 0x20, 0x60, 0x24, 0x60, 0x00, 0x39, 0x60, 0x00, 0x51, 0x60, 0x00, 0x55,
        0x60, 0x0b, 0x60, 0x19, 0x60, 0x00, 0x39, 0x60, 0x0b, 0x60, 0x00, 0xF3,
    } ++ child_runtime;
    // Factory: CODECOPY(0, 28, 36) copies the child init code; MSTORE(36, CALLDATALOAD(0))
    // appends the argument; CREATE(0, 0, 68); MSTORE(0, address); RETURN(0, 32).
    const factory_code = [_]u8{
        0x60, 0x24, 0x60, 0x1c, 0x60, 0x00, 0x39, 0x60, 0x00, 0x35, 0x60, 0x24, 0x52, 0x60,
        0x44, 0x60, 0x00, 0x60, 0x00, 0xF0, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3,
    } ++ child_init;
    const factory_address: primitives.Address = .{ .bytes = [_]u8{0x33} ++ @as([19]u8, @splat(0)) };
    const factory_hash = try db.set_code(&factory_code);
    try db.set_account(factory_address.bytes, Account{
        .balance = 0,
        .nonce = 1,
        .code_hash = factory_hash,
        .storage_root = @as([32]u8, @splat(0)),
    });

    // The factory's nonces 1 and 2 give the two children their addresses.
    const Child = struct { value: u256, address: []const u8 };
    const children = [_]Child{
        .{ .value = 123, .address = "0x9d1847504118f4c25bd72278ff21dc73bc2bc4e0" },
        .{ .value = 7, .address = "0xf2e83a7bca0a0b968253f58d3e313c3f1ceb8382" },
    };
    for (children) |child| {
        var argument: [32]u8 = undefined;
        std.mem.writeInt(u256, &argument, child.value, .big);
        var factory_result = evm_instance.call(.{ .call = .{
            .caller = sender,
            .to = factory_address,
            .value = 0,
            .input = &argument,
            .gas = 1_000_000,
        } });
        defer factory_result.deinit(allocator);
        try std.testing.expect(factory_result.success);
        const expected = try primitives.Address.fromHex(child.address);
        const word = std.mem.readInt(u256, factory_result.output[0..32], .big);
        try std.testing.expectEqual(@as(u256, std.mem.readInt(u160, &expected.bytes, .big)), word);
        try std.testing.expectEqual(child.value, try db.get_storage(expected.bytes, 0));

        var verify_result = evm_instance.call(.{ .call = .{
            .caller = sender,
            .to = expected,
            .value = 0,
            .input = &.{},
            .gas = 100_000,
        } });
        defer verify_result.deinit(allocator);
        try std.testing.expect(verify_result.success);
        try std.testing.expectEqual(child.value, std.mem.readInt(u256, verify_result.output[0..32], .big));
    }
}

test "CREATE interaction - contract creates contract that creates contract" {
    const allocator = std.testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();
    const sender: primitives.Address = .{ .bytes = @as([20]u8, @splat(0x01)) };
    const gas_price: u256 = 20_000_000_000;
    var evm_instance = try Evm(.{}).init(allocator, &db, regression_block_info, regression_context, gas_price, sender);
    defer evm_instance.deinit();
    try db.set_account(sender.bytes, Account{
        .balance = 1_000_000_000_000_000_000,
        .nonce = 0,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    });

    // Level 3 runtime returns 99. Its init code CODECOPYs and returns the 10 bytes after it.
    const level3_runtime = [_]u8{ 0x60, 0x63, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3 };
    const level3_init = [_]u8{
        0x60, 0x0a, 0x60, 0x0c, 0x60, 0x00, 0x39, 0x60, 0x0a, 0x60, 0x00, 0xF3,
    } ++ level3_runtime;
    // Level 2 runtime: CODECOPY(0, 22, 22) the level 3 init code, CREATE it and return the
    // address. Its 56-byte init code deploys the 44 bytes after its own 12.
    const level2_runtime = [_]u8{
        0x60, 0x16, 0x60, 0x16, 0x60, 0x00, 0x39, 0x60, 0x16, 0x60, 0x00, 0x60, 0x00, 0xF0,
        0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3,
    } ++ level3_init;
    const level2_init = [_]u8{
        0x60, 0x2c, 0x60, 0x0c, 0x60, 0x00, 0x39, 0x60, 0x2c, 0x60, 0x00, 0xF3,
    } ++ level2_runtime;
    // Level 1 init code: CODECOPY(0, 18, 56) the level 2 init code, CREATE it and store the
    // address in slot 0 of the level 1 account. It deploys empty code.
    const level1_init = [_]u8{
        0x60, 0x38, 0x60, 0x12, 0x60, 0x00, 0x39, 0x60, 0x38, 0x60, 0x00, 0x60, 0x00, 0xF0,
        0x60, 0x00, 0x55, 0x00,
    } ++ level2_init;

    // Each new contract starts at nonce 1 (EIP-161), so its first child uses nonce 1.
    const level1_address = try primitives.Address.fromHex("0x1c81a61a407017c58397a47d2ab28191b9b8ec9b");
    const level2_address = try primitives.Address.fromHex("0x9cb241067a4345ad9587cab95126def624dbaac5");
    const level3_address = try primitives.Address.fromHex("0xbbef949f74f78b8c1695772af658e80c72df836c");

    var result1 = evm_instance.call(.{ .create = .{
        .caller = sender,
        .value = 0,
        .init_code = &level1_init,
        .gas = 10_000_000,
    } });
    defer result1.deinit(allocator);
    try std.testing.expect(result1.success);
    try std.testing.expectEqual(level1_address, result1.created_address orelse return error.TestExpectedAddress);
    const stored = try db.get_storage(level1_address.bytes, 0);
    try std.testing.expectEqual(@as(u256, std.mem.readInt(u160, &level2_address.bytes, .big)), stored);
    try std.testing.expectEqualSlices(u8, &level2_runtime, try db.get_code_by_address(level2_address.bytes));

    var result2 = evm_instance.call(.{ .call = .{
        .caller = sender,
        .to = level2_address,
        .value = 0,
        .input = &.{},
        .gas = 1_000_000,
    } });
    defer result2.deinit(allocator);
    try std.testing.expect(result2.success);
    const returned = std.mem.readInt(u256, result2.output[0..32], .big);
    try std.testing.expectEqual(@as(u256, std.mem.readInt(u160, &level3_address.bytes, .big)), returned);

    var result3 = evm_instance.call(.{ .call = .{
        .caller = sender,
        .to = level3_address,
        .value = 0,
        .input = &.{},
        .gas = 100_000,
    } });
    defer result3.deinit(allocator);
    try std.testing.expect(result3.success);
    try std.testing.expectEqual(@as(u256, 99), std.mem.readInt(u256, result3.output[0..32], .big));
}

test "CREATE interaction - created contract modifies parent storage" {
    const allocator = std.testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();
    const sender: primitives.Address = .{ .bytes = @as([20]u8, @splat(0x01)) };
    const gas_price: u256 = 20_000_000_000;
    var evm_instance = try Evm(.{}).init(allocator, &db, regression_block_info, regression_context, gas_price, sender);
    defer evm_instance.deinit();
    try db.set_account(sender.bytes, Account{
        .balance = 1_000_000_000_000_000_000,
        .nonce = 0,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    });

    // Child runtime: MSTORE(0, 42); CALL(GAS, SLOAD(0), 0, 0, 32, 0, 0) sends the word 42
    // to the address in slot 0; returns the CALL success flag.
    const child_runtime = [_]u8{
        0x60, 0x2A, 0x60, 0x00, 0x52, 0x60, 0x00, 0x60, 0x00, 0x60, 0x20, 0x60, 0x00, 0x60,
        0x00, 0x60, 0x00, 0x54, 0x5A, 0xF1, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3,
    };
    // Child init code: SSTORE(0, CALLER) records the parent; it deploys the 28 bytes at 16.
    const child_init = [_]u8{
        0x33, 0x60, 0x00, 0x55, 0x60, 0x1c, 0x60, 0x10, 0x60, 0x00, 0x39, 0x60, 0x1c, 0x60, 0x00, 0xF3,
    } ++ child_runtime;
    // Parent: with calldata, jump to 22 and SSTORE(0, CALLDATALOAD(0)). Without, CODECOPY
    // the 44-byte child init code at 30, CREATE it and SSTORE(1, address).
    const parent_code = [_]u8{
        0x36, 0x60, 0x16, 0x57, 0x60, 0x2c, 0x60, 0x1e, 0x60, 0x00, 0x39, 0x60, 0x2c, 0x60, 0x00,
        0x60, 0x00, 0xF0, 0x60, 0x01, 0x55, 0x00, 0x5B, 0x60, 0x00, 0x35, 0x60, 0x00, 0x55, 0x00,
    } ++ child_init;
    const parent_address: primitives.Address = .{ .bytes = [_]u8{0x44} ++ @as([19]u8, @splat(0)) };
    const parent_hash = try db.set_code(&parent_code);
    try db.set_account(parent_address.bytes, Account{
        .balance = 0,
        .nonce = 1,
        .code_hash = parent_hash,
        .storage_root = @as([32]u8, @splat(0)),
    });

    var deploy_result = evm_instance.call(.{ .call = .{
        .caller = sender,
        .to = parent_address,
        .value = 0,
        .input = &.{},
        .gas = 1_000_000,
    } });
    defer deploy_result.deinit(allocator);
    try std.testing.expect(deploy_result.success);

    // The child sits at the address of the parent's nonce 1 and knows its parent.
    const child_addr = try primitives.Address.fromHex("0x1e18d485544304672cca3eab70ff0e5304148afd");
    const child_word: u256 = std.mem.readInt(u160, &child_addr.bytes, .big);
    try std.testing.expectEqual(child_word, try db.get_storage(parent_address.bytes, 1));
    const parent_word: u256 = std.mem.readInt(u160, &parent_address.bytes, .big);
    try std.testing.expectEqual(parent_word, try db.get_storage(child_addr.bytes, 0));
    try std.testing.expectEqual(@as(u256, 0), try db.get_storage(parent_address.bytes, 0));

    var call_result = evm_instance.call(.{ .call = .{
        .caller = sender,
        .to = child_addr,
        .value = 0,
        .input = &.{},
        .gas = 1_000_000,
    } });
    defer call_result.deinit(allocator);
    try std.testing.expect(call_result.success);
    try std.testing.expectEqual(@as(u256, 1), std.mem.readInt(u256, call_result.output[0..32], .big));
    try std.testing.expectEqual(@as(u256, 42), try db.get_storage(parent_address.bytes, 0));
}

test "Arena allocator - resets between calls" {
    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    const origin = primitives.ZERO_ADDRESS;
    var evm = try Evm(.{}).init(std.testing.allocator, &db, regression_block_info, regression_context, 0, origin);
    defer evm.deinit();

    // PUSH1 0x20 (size), PUSH1 0 (offset), LOG0, STOP: one log of 32 zero bytes.
    const bytecode = [_]u8{ 0x60, 0x20, 0x60, 0x00, 0xA0, 0x00 };
    const contract_addr: primitives.Address = .{ .bytes = @as([20]u8, @splat(0x01)) };
    const code_hash = try db.set_code(&bytecode);
    try db.set_account(contract_addr.bytes, .{
        .balance = 0,
        .nonce = 1,
        .code_hash = code_hash,
        .storage_root = @as([32]u8, @splat(0)),
    });
    const params = Evm(.{}).CallParams{ .call = .{
        .caller = origin,
        .to = contract_addr,
        .value = 0,
        .input = &.{},
        .gas = 100000,
    } };

    const initial_arena_bytes = evm.call_arena.queryCapacity();
    var result1 = evm.call(params);
    defer result1.deinit(std.testing.allocator);
    try std.testing.expect(result1.success);
    try std.testing.expectEqual(@as(usize, 1), result1.logs.len);
    try std.testing.expectEqualSlices(u8, &@as([32]u8, @splat(0)), result1.logs[0].data);
    const after_first_call = evm.call_arena.queryCapacity();
    try std.testing.expect(after_first_call >= initial_arena_bytes);

    // The second transaction reuses the capacity the first one left in the arena.
    var result2 = evm.call(params);
    defer result2.deinit(std.testing.allocator);
    try std.testing.expect(result2.success);
    try std.testing.expectEqual(@as(usize, 1), result2.logs.len);
    try std.testing.expectEqualSlices(u8, &@as([32]u8, @splat(0)), result2.logs[0].data);
    try std.testing.expectEqual(after_first_call, evm.call_arena.queryCapacity());
}

test "Arena allocator - handles multiple logs efficiently" {
    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    const origin = primitives.ZERO_ADDRESS;
    var evm = try Evm(.{}).init(std.testing.allocator, &db, regression_block_info, regression_context, 0, origin);
    defer evm.deinit();

    // 100 * (PUSH1 0x20, PUSH1 0, LOG0), STOP.
    var bytecode: [501]u8 = undefined;
    for (0..100) |i| bytecode[i * 5 ..][0..5].* = .{ 0x60, 0x20, 0x60, 0x00, 0xA0 };
    bytecode[500] = 0x00;
    const contract_addr: primitives.Address = .{ .bytes = @as([20]u8, @splat(0x02)) };
    const code_hash = try db.set_code(&bytecode);
    try db.set_account(contract_addr.bytes, .{
        .balance = 0,
        .nonce = 1,
        .code_hash = code_hash,
        .storage_root = @as([32]u8, @splat(0)),
    });

    var result = evm.call(.{ .call = .{
        .caller = origin,
        .to = contract_addr,
        .value = 0,
        .input = &.{},
        .gas = 5000000,
    } });
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(result.success);
    try std.testing.expectEqual(@as(usize, 100), result.logs.len);
    for (result.logs) |event_log| {
        try std.testing.expectEqual(contract_addr, event_log.address);
        try std.testing.expectEqual(@as(usize, 0), event_log.topics.len);
        try std.testing.expectEqualSlices(u8, &@as([32]u8, @splat(0)), event_log.data);
    }
    // Each log: 3 + 3 + 375 + 8 * 32; the first also expands memory by one word (3).
    try std.testing.expectEqual(@as(u64, 5000000 - 21000 - 100 * 637 - 3), result.gas_left);
}

test "Arena allocator - precompile outputs use arena" {
    const allocator = std.testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();
    const origin = primitives.ZERO_ADDRESS;
    var evm = try Evm(.{}).init(allocator, &db, regression_block_info, regression_context, 0, origin);
    defer evm.deinit();

    // Two SHA-256 calls in a row: the second result is not affected by the first one's
    // arena memory being reused.
    const Case = struct { input: []const u8, digest: []const u8 };
    const cases = [_]Case{
        .{ .input = "Hello, World!", .digest = "dffd6021bb2bd5b0af676290809ec3a53191dd81c7f70a4b28688a362182986f" },
        .{
            .input = "Another test input",
            .digest = "a1d74ac1c2651901cfc910b734a7dcc3110368ce44b237f9efa7f461f271ad64",
        },
    };
    for (cases) |case| {
        var result = evm.call(.{ .call = .{
            .caller = origin,
            .to = primitives.Address.fromU256(2),
            .value = 0,
            .input = case.input,
            .gas = 100000,
        } });
        defer result.deinit(allocator);
        var expected: [32]u8 = undefined;
        _ = try std.fmt.hexToBytes(&expected, case.digest);
        try std.testing.expect(result.success);
        try std.testing.expectEqualSlices(u8, &expected, result.output);
    }
}
test "Arena allocator - memory efficiency with nested calls" {
    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    const origin = primitives.ZERO_ADDRESS;
    var evm = try Evm(.{}).init(std.testing.allocator, &db, regression_block_info, regression_context, 0, origin);
    defer evm.deinit();

    const child_addr = @as([20]u8, @splat(0x03));
    // Parent: CALL(gas 4096, child, value 0, in 0/0, out 0/0); LOG0(0, 32); STOP. The child
    // needs 3 + 3 + 375 + 8 * 16 + 3 = 512 gas for its log.
    const parent_bytecode = [_]u8{ 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x73 } ++ child_addr ++
        [_]u8{ 0x61, 0x10, 0x00, 0xF1, 0x60, 0x20, 0x60, 0x00, 0xA0, 0x00 };
    const parent_address: primitives.Address = .{ .bytes = @as([20]u8, @splat(0x04)) };
    const parent_code_hash = try db.set_code(&parent_bytecode);
    try db.set_account(parent_address.bytes, .{
        .balance = 0,
        .nonce = 1,
        .code_hash = parent_code_hash,
        .storage_root = @as([32]u8, @splat(0)),
    });
    // Child: PUSH1 0x10, PUSH1 0, LOG0, STOP.
    const child_bytecode = [_]u8{ 0x60, 0x10, 0x60, 0x00, 0xA0, 0x00 };
    const child_code_hash = try db.set_code(&child_bytecode);
    try db.set_account(child_addr, .{
        .balance = 0,
        .nonce = 1,
        .code_hash = child_code_hash,
        .storage_root = @as([32]u8, @splat(0)),
    });
    const params = Evm(.{}).CallParams{ .call = .{
        .caller = origin,
        .to = parent_address,
        .value = 0,
        .input = &.{},
        .gas = 1000000,
    } };

    const initial_capacity = evm.call_arena.queryCapacity();
    var result = evm.call(params);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.success);
    // Logs are in execution order: the child's first, then the parent's.
    try std.testing.expectEqual(@as(usize, 2), result.logs.len);
    try std.testing.expectEqual(primitives.Address{ .bytes = child_addr }, result.logs[0].address);
    try std.testing.expectEqual(@as(usize, 16), result.logs[0].data.len);
    try std.testing.expectEqual(parent_address, result.logs[1].address);
    try std.testing.expectEqual(@as(usize, 32), result.logs[1].data.len);
    const final_capacity = evm.call_arena.queryCapacity();
    try std.testing.expect(final_capacity >= initial_capacity);

    // The second transaction fits in the capacity the first one left.
    var result2 = evm.call(params);
    defer result2.deinit(std.testing.allocator);
    try std.testing.expect(result2.success);
    try std.testing.expectEqual(@as(usize, 2), result2.logs.len);
    try std.testing.expectEqual(final_capacity, evm.call_arena.queryCapacity());
}

test "Call context tracking - get_caller and get_call_value" {
    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    // Database is now used directly

    const origin_addr = try primitives.Address.fromHex("0x1111111111111111111111111111111111111111");
    const contract_a = try primitives.Address.fromHex("0x2222222222222222222222222222222222222222");

    const block_info = BlockInfo.init();
    const tx_context = TransactionContext{
        .gas_limit = 1_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };
    var evm = try Evm(.{}).init(
        std.testing.allocator,
        &db,
        block_info,
        tx_context,
        100,
        origin_addr,
    );
    defer evm.deinit();

    // Test depth 0 - should return origin
    try std.testing.expectEqual(@as(u11, 0), evm.depth);
    try std.testing.expectEqual(origin_addr, evm.get_caller());
    try std.testing.expectEqual(@as(u256, 0), evm.get_call_value());

    // Simulate depth 1 call from origin to contract_a with value 123
    evm.depth = 1;
    evm.call_stack[0] = .{
        .caller = origin_addr,
        .value = 123,
        .is_static = false,
    };

    try std.testing.expectEqual(origin_addr, evm.get_caller());
    try std.testing.expectEqual(@as(u256, 123), evm.get_call_value());

    // Simulate depth 2 call from contract_a to contract_b with value 456
    evm.depth = 2;
    evm.call_stack[1] = .{
        .caller = contract_a,
        .value = 456,
        .is_static = false,
    };

    try std.testing.expectEqual(contract_a, evm.get_caller());
    try std.testing.expectEqual(@as(u256, 456), evm.get_call_value());
}

test "CREATE stores deployed code bytes" {
    const allocator = std.testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();
    const sender = regression_sender;
    var evm = try Evm(.{}).init(allocator, &db, regression_block_info, regression_context, 20_000_000_000, sender);
    defer evm.deinit();
    try db.set_account(sender.bytes, Account{
        .balance = 1_000_000_000_000_000_000,
        .nonce = 0,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    });

    // Runtime returns 42. Its init code CODECOPYs and returns the 10 bytes after its own 12.
    const deployed_runtime = [_]u8{ 0x60, 0x2A, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3 };
    const init_code = [_]u8{
        0x60, 0x0a, 0x60, 0x0c, 0x60, 0x00, 0x39, 0x60, 0x0a, 0x60, 0x00, 0xF3,
    } ++ deployed_runtime;
    // Creator: CODECOPY(0, 22, 22) the init code; CREATE(0, 0, 22); MSTORE(0, address);
    // RETURN(0, 32).
    const creator_bytecode = [_]u8{
        0x60, 0x16, 0x60, 0x16, 0x60, 0x00, 0x39, 0x60, 0x16, 0x60, 0x00, 0x60, 0x00, 0xF0,
        0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3,
    } ++ init_code;
    const creator_address: primitives.Address = .{ .bytes = [_]u8{0x11} ++ @as([19]u8, @splat(0)) };
    const creator_code_hash = try db.set_code(&creator_bytecode);
    try db.set_account(creator_address.bytes, Account{
        .balance = 1_000_000,
        .nonce = 1,
        .code_hash = creator_code_hash,
        .storage_root = @as([32]u8, @splat(0)),
    });

    var result = evm.call(.{ .call = .{
        .caller = sender,
        .to = creator_address,
        .value = 0,
        .input = &.{},
        .gas = 500000,
    } });
    defer result.deinit(allocator);
    try std.testing.expect(result.success);
    try std.testing.expectEqual(@as(usize, 32), result.output.len);

    // The address of the creator's nonce 1.
    const created_address = try primitives.Address.fromHex("0xaf3f93eb45f1088ce7068119e285b1a56ee660a4");
    try std.testing.expectEqualSlices(u8, &@as([12]u8, @splat(0)), result.output[0..12]);
    try std.testing.expectEqualSlices(u8, &created_address.bytes, result.output[12..32]);
    try std.testing.expectEqualSlices(u8, &deployed_runtime, try db.get_code_by_address(created_address.bytes));

    var call_result = evm.call(.{ .call = .{
        .caller = sender,
        .to = created_address,
        .value = 0,
        .input = &.{},
        .gas = 100000,
    } });
    defer call_result.deinit(allocator);
    try std.testing.expect(call_result.success);
    try std.testing.expectEqual(@as(usize, 32), call_result.output.len);
    try std.testing.expectEqual(@as(u256, 42), std.mem.readInt(u256, call_result.output[0..32], .big));
}

test "CREATE2 stores deployed code bytes" {
    const allocator = std.testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();
    const sender = regression_sender;
    var evm = try Evm(.{}).init(allocator, &db, regression_block_info, regression_context, 20_000_000_000, sender);
    defer evm.deinit();
    try db.set_account(sender.bytes, Account{
        .balance = 1_000_000_000_000_000_000,
        .nonce = 0,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    });

    // Runtime returns 99. Its init code CODECOPYs and returns the 10 bytes after its own 12.
    const deployed_runtime = [_]u8{ 0x60, 0x63, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3 };
    const init_code = [_]u8{
        0x60, 0x0a, 0x60, 0x0c, 0x60, 0x00, 0x39, 0x60, 0x0a, 0x60, 0x00, 0xF3,
    } ++ deployed_runtime;
    // Creator: CODECOPY(0, 24, 22) the init code; CREATE2(value 0, offset 0, size 22,
    // salt 0x42); MSTORE(0, address); RETURN(0, 32).
    const creator_bytecode = [_]u8{
        0x60, 0x16, 0x60, 0x18, 0x60, 0x00, 0x39, 0x60, 0x42, 0x60, 0x16, 0x60, 0x00, 0x60, 0x00, 0xF5,
        0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3,
    } ++ init_code;
    const creator_address: primitives.Address = .{ .bytes = [_]u8{0x22} ++ @as([19]u8, @splat(0)) };
    const creator_code_hash = try db.set_code(&creator_bytecode);
    try db.set_account(creator_address.bytes, Account{
        .balance = 1_000_000,
        .nonce = 1,
        .code_hash = creator_code_hash,
        .storage_root = @as([32]u8, @splat(0)),
    });

    var result = evm.call(.{ .call = .{
        .caller = sender,
        .to = creator_address,
        .value = 0,
        .input = &.{},
        .gas = 500000,
    } });
    defer result.deinit(allocator);
    try std.testing.expect(result.success);
    try std.testing.expectEqual(@as(usize, 32), result.output.len);

    // EIP-1014 address of (creator, salt 0x42, keccak256(init code)).
    const created_address = try primitives.Address.fromHex("0xf91f396acc472d9a0eea953b93a094bd4c75e167");
    try std.testing.expectEqualSlices(u8, &@as([12]u8, @splat(0)), result.output[0..12]);
    try std.testing.expectEqualSlices(u8, &created_address.bytes, result.output[12..32]);
    try std.testing.expectEqualSlices(u8, &deployed_runtime, try db.get_code_by_address(created_address.bytes));

    var call_result = evm.call(.{ .call = .{
        .caller = sender,
        .to = created_address,
        .value = 0,
        .input = &.{},
        .gas = 100000,
    } });
    defer call_result.deinit(allocator);
    try std.testing.expect(call_result.success);
    try std.testing.expectEqual(@as(usize, 32), call_result.output.len);
    try std.testing.expectEqual(@as(u256, 99), std.mem.readInt(u256, call_result.output[0..32], .big));
}

test "EVM dispatch execution - simple STOP" {
    const allocator = std.testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();
    const origin = primitives.ZERO_ADDRESS;
    var evm = try Evm(.{}).init(allocator, &db, regression_block_info, regression_context, 0, origin);
    defer evm.deinit();

    const contract_address: primitives.Address = .{ .bytes = [_]u8{0x42} ++ @as([19]u8, @splat(0)) };
    const code_hash = try db.set_code(&[_]u8{0x00});
    try db.set_account(contract_address.bytes, Account{
        .balance = 0,
        .nonce = 1,
        .code_hash = code_hash,
        .storage_root = @as([32]u8, @splat(0)),
    });

    var result = evm.call(.{ .call = .{
        .caller = origin,
        .to = contract_address,
        .value = 0,
        .input = &.{},
        .gas = 100000,
    } });
    defer result.deinit(allocator);
    try std.testing.expect(result.success);
    try std.testing.expectEqual(@as(u64, 100000 - 21000), result.gas_left);
    try std.testing.expectEqual(@as(usize, 0), result.output.len);
}

test "EVM dispatch execution - PUSH and RETURN" {
    const allocator = std.testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();
    const origin = primitives.ZERO_ADDRESS;
    var evm = try Evm(.{}).init(allocator, &db, regression_block_info, regression_context, 0, origin);
    defer evm.deinit();

    // PUSH1 0x42, PUSH1 0, MSTORE, PUSH1 0x20, PUSH1 0, RETURN: 18 gas.
    const return_bytecode = [_]u8{ 0x60, 0x42, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3 };
    const contract_address: primitives.Address = .{ .bytes = [_]u8{0x43} ++ @as([19]u8, @splat(0)) };
    const code_hash = try db.set_code(&return_bytecode);
    try db.set_account(contract_address.bytes, Account{
        .balance = 0,
        .nonce = 1,
        .code_hash = code_hash,
        .storage_root = @as([32]u8, @splat(0)),
    });

    var result = evm.call(.{ .call = .{
        .caller = origin,
        .to = contract_address,
        .value = 0,
        .input = &.{},
        .gas = 100000,
    } });
    defer result.deinit(allocator);
    try std.testing.expect(result.success);
    try std.testing.expectEqual(@as(u64, 100000 - 21000 - 18), result.gas_left);
    try std.testing.expectEqual(@as(usize, 32), result.output.len);
    try std.testing.expectEqual(@as(u256, 0x42), std.mem.readInt(u256, result.output[0..32], .big));
}

test "EVM dispatch execution - handles jumps" {
    const allocator = std.testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();
    const origin = primitives.ZERO_ADDRESS;
    var evm = try Evm(.{}).init(allocator, &db, regression_block_info, regression_context, 0, origin);
    defer evm.deinit();

    // PUSH1 4, JUMP, INVALID, JUMPDEST, STOP: the jump skips the INVALID at pc 3.
    // 3 + 8 + 1 = 12 gas.
    const jump_bytecode = [_]u8{ 0x60, 0x04, 0x56, 0xFE, 0x5B, 0x00 };
    const contract_address: primitives.Address = .{ .bytes = [_]u8{0x44} ++ @as([19]u8, @splat(0)) };
    const code_hash = try db.set_code(&jump_bytecode);
    try db.set_account(contract_address.bytes, Account{
        .balance = 0,
        .nonce = 1,
        .code_hash = code_hash,
        .storage_root = @as([32]u8, @splat(0)),
    });

    var result = evm.call(.{ .call = .{
        .caller = origin,
        .to = contract_address,
        .value = 0,
        .input = &.{},
        .gas = 100000,
    } });
    defer result.deinit(allocator);
    try std.testing.expect(result.success);
    try std.testing.expectEqual(@as(u64, 100000 - 21000 - 12), result.gas_left);
    try std.testing.expectEqual(@as(usize, 0), result.output.len);
}

test "ERC20 deployment - a CREATE transaction stores the runtime code, name and symbol" {
    const allocator = std.testing.allocator;
    var db = Database.init(allocator);
    defer db.deinit();
    const caller_address = primitives.Address{ .bytes = [_]u8{0x10} ++ @as([18]u8, @splat(0)) ++ [_]u8{0x01} };
    var evm = try Evm(.{}).init(allocator, &db, regression_block_info, regression_context, 0, caller_address);
    defer evm.deinit();
    try db.set_account(caller_address.bytes, Account{
        .balance = std.math.maxInt(u256),
        .nonce = 0,
        .code_hash = @as([32]u8, @splat(0)),
        .storage_root = @as([32]u8, @splat(0)),
    });

    const hex = comptime std.mem.trim(u8, @embedFile("solidity/erc20_bytecode.txt"), &std.ascii.whitespace);
    var init_code: [hex.len / 2]u8 = undefined;
    _ = try std.fmt.hexToBytes(&init_code, hex);

    var result = evm.call(.{ .create = .{
        .caller = caller_address,
        .value = 0,
        .init_code = &init_code,
        .gas = 10_000_000,
    } });
    defer result.deinit(allocator);
    try std.testing.expect(result.success);

    const created = result.created_address orelse return error.TestExpectedAddress;
    try std.testing.expectEqual(try primitives.Address.fromHex("0x5dddfce53ee040d9eb21afbc0ae1bb4dbb0ba643"), created);
    // The constructor ends with CODECOPY(0, 0x1d2, 0x90d) and RETURN(0, 0x90d): the runtime
    // is the tail of the init code.
    try std.testing.expectEqual(@as(usize, 0x1d2 + 0x90d), init_code.len);
    try std.testing.expectEqualSlices(u8, init_code[0x1d2..], try db.get_code_by_address(created.bytes));
    // Solidity stores a short string left-aligned with twice its length in the low byte:
    // name "ERC20Mint" in slot 3, symbol "E20M" in slot 4.
    const name_word = "ERC20Mint".* ++ @as([22]u8, @splat(0)) ++ [_]u8{18};
    const symbol_word = "E20M".* ++ @as([27]u8, @splat(0)) ++ [_]u8{8};
    try std.testing.expectEqual(std.mem.readInt(u256, &name_word, .big), try db.get_storage(created.bytes, 3));
    try std.testing.expectEqual(std.mem.readInt(u256, &symbol_word, .big), try db.get_storage(created.bytes, 4));
}

test "SSTORE gas - cold 0->1 via PUSH1 PUSH0 SSTORE costs exactly 22105" {
    var db = Database.init(std.testing.allocator);
    defer db.deinit();

    const block_info = BlockInfo{
        .number = 1,
        .timestamp = 1000,
        .difficulty = 100,
        .gas_limit = 30000000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 0,
        .prev_randao = @as([32]u8, @splat(0)),
    };
    const context = TransactionContext{
        .gas_limit = 1000000,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };

    var evm = try Evm(.{}).init(std.testing.allocator, &db, block_info, context, 0, primitives.ZERO_ADDRESS);
    defer evm.deinit();

    const code = [_]u8{ 0x60, 0x01, 0x5f, 0x55 };
    const contract_address: primitives.Address = .{ .bytes = [_]u8{0x43} ++ @as([19]u8, @splat(0)) };
    const code_hash = try db.set_code(&code);
    try db.set_account(contract_address.bytes, Account{
        .balance = 0,
        .nonce = 0,
        .code_hash = code_hash,
        .storage_root = @as([32]u8, @splat(0)),
    });

    const result = evm.inner_call(.{ .call = .{
        .caller = primitives.ZERO_ADDRESS,
        .to = contract_address,
        .value = 0,
        .input = &.{},
        .gas = 100000,
    } });

    try std.testing.expect(result.success);
    try std.testing.expectEqual(@as(u64, 22105), 100000 - result.gas_left);
    try std.testing.expectEqual(@as(u64, 0), evm.gas_refund_counter);
}

// ============================================================================
// Gas-schedule, call-semantics and analysis regression tests.
//
// Each test runs real bytecode through the Frame interpreter with
// `Evm.inner_call` (the entry point the EEST state-test runner uses), so the
// basic-block gas batching, the dispatch schedule and the handlers are all
// exercised together.
// ============================================================================

const regression_block_info = BlockInfo{
    .number = 1,
    .timestamp = 1000,
    .difficulty = 100,
    .gas_limit = 30000000,
    .coinbase = primitives.ZERO_ADDRESS,
    .base_fee = 0,
    .prev_randao = @as([32]u8, @splat(0)),
};
const regression_context = TransactionContext{
    .gas_limit = 1000000,
    .coinbase = primitives.ZERO_ADDRESS,
    .chain_id = 1,
    .allow_gas_price_below_base_fee = true,
};
const regression_contract: primitives.Address = .{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0x43} };
const regression_callee: primitives.Address = .{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0x44} };
const regression_sender: primitives.Address = .{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0x10} };

test "SSTORE gas and refund - every transition on every metering scheme" {
    // One case: the slot's value at transaction start, the values written in order,
    // and the expected execution gas and refund counter. Each write is
    // PUSH1 value, PUSH1 0, SSTORE (3 + 3 + SSTORE cost).
    const Case = struct { original: u8, writes: []const u8, gas: u64, refund: u64 };
    const Fork = struct { hardfork: Hardfork, cases: []const Case };
    const forks = [_]Fork{
        .{
            .hardfork = .CANCUN,
            .cases = &.{
                .{ .original = 0, .writes = &.{0}, .gas = 6 + 2200, .refund = 0 }, // 0 -> 0 cold
                .{ .original = 0, .writes = &.{1}, .gas = 6 + 22100, .refund = 0 }, // 0 -> 1 cold
                .{ .original = 1, .writes = &.{1}, .gas = 6 + 2200, .refund = 0 }, // 1 -> 1 cold
                .{ .original = 1, .writes = &.{2}, .gas = 6 + 5000, .refund = 0 }, // 1 -> 2 cold
                .{ .original = 1, .writes = &.{0}, .gas = 6 + 5000, .refund = 4800 }, // 1 -> 0 cold
                .{ .original = 1, .writes = &.{ 1, 2 }, .gas = 6 + 2200 + 6 + 2900, .refund = 0 }, // warm reset
                .{ .original = 1, .writes = &.{ 1, 0 }, .gas = 6 + 2200 + 6 + 2900, .refund = 4800 }, // warm clear
                .{ .original = 0, .writes = &.{ 0, 1 }, .gas = 6 + 2200 + 6 + 20000, .refund = 0 }, // warm set
                .{ .original = 0, .writes = &.{ 1, 2 }, .gas = 6 + 22100 + 6 + 100, .refund = 0 }, // dirty
                .{
                    .original = 0,
                    .writes = &.{ 1, 0 },
                    .gas = 6 + 22100 + 6 + 100,
                    .refund = 19900,
                }, // dirty, restore 0
                .{ .original = 1, .writes = &.{ 2, 1 }, .gas = 6 + 5000 + 6 + 100, .refund = 2800 }, // dirty, restore 1
                .{ .original = 1, .writes = &.{ 2, 0 }, .gas = 6 + 5000 + 6 + 100, .refund = 4800 }, // dirty, clear
                .{ .original = 1, .writes = &.{ 0, 2 }, .gas = 6 + 5000 + 6 + 100, .refund = 0 }, // clear undone
                .{
                    .original = 1,
                    .writes = &.{ 0, 1 },
                    .gas = 6 + 5000 + 6 + 100,
                    .refund = 2800,
                }, // clear undone, restored
                .{ .original = 1, .writes = &.{ 0, 2, 0 }, .gas = 6 + 5000 + 2 * (6 + 100), .refund = 4800 },
            },
        },
        .{ .hardfork = .LONDON, .cases = &.{
            .{ .original = 0, .writes = &.{1}, .gas = 6 + 22100, .refund = 0 },
            .{ .original = 1, .writes = &.{2}, .gas = 6 + 5000, .refund = 0 },
            .{ .original = 1, .writes = &.{0}, .gas = 6 + 5000, .refund = 4800 },
            .{ .original = 0, .writes = &.{ 1, 0 }, .gas = 6 + 22100 + 6 + 100, .refund = 19900 },
            .{ .original = 1, .writes = &.{ 0, 1 }, .gas = 6 + 5000 + 6 + 100, .refund = 2800 },
        } },
        .{ .hardfork = .BERLIN, .cases = &.{
            .{ .original = 0, .writes = &.{0}, .gas = 6 + 2200, .refund = 0 },
            .{ .original = 0, .writes = &.{1}, .gas = 6 + 22100, .refund = 0 },
            .{ .original = 1, .writes = &.{2}, .gas = 6 + 5000, .refund = 0 },
            .{ .original = 1, .writes = &.{0}, .gas = 6 + 5000, .refund = 15000 },
            .{ .original = 0, .writes = &.{ 1, 0 }, .gas = 6 + 22100 + 6 + 100, .refund = 19900 },
            .{ .original = 1, .writes = &.{ 2, 1 }, .gas = 6 + 5000 + 6 + 100, .refund = 2800 },
            .{ .original = 1, .writes = &.{ 2, 0 }, .gas = 6 + 5000 + 6 + 100, .refund = 15000 },
            .{ .original = 1, .writes = &.{ 0, 2 }, .gas = 6 + 5000 + 6 + 100, .refund = 0 },
            .{ .original = 1, .writes = &.{ 0, 1 }, .gas = 6 + 5000 + 6 + 100, .refund = 2800 },
        } },
        .{ .hardfork = .ISTANBUL, .cases = &.{
            .{ .original = 0, .writes = &.{0}, .gas = 6 + 800, .refund = 0 },
            .{ .original = 0, .writes = &.{1}, .gas = 6 + 20000, .refund = 0 },
            .{ .original = 1, .writes = &.{1}, .gas = 6 + 800, .refund = 0 },
            .{ .original = 1, .writes = &.{2}, .gas = 6 + 5000, .refund = 0 },
            .{ .original = 1, .writes = &.{0}, .gas = 6 + 5000, .refund = 15000 },
            .{ .original = 0, .writes = &.{ 1, 0 }, .gas = 6 + 20000 + 6 + 800, .refund = 19200 },
            .{ .original = 1, .writes = &.{ 2, 1 }, .gas = 6 + 5000 + 6 + 800, .refund = 4200 },
            .{ .original = 1, .writes = &.{ 0, 2 }, .gas = 6 + 5000 + 6 + 800, .refund = 0 },
            .{ .original = 1, .writes = &.{ 0, 1 }, .gas = 6 + 5000 + 6 + 800, .refund = 4200 },
        } },
        .{ .hardfork = .PETERSBURG, .cases = &.{
            .{ .original = 0, .writes = &.{0}, .gas = 6 + 5000, .refund = 0 },
            .{ .original = 0, .writes = &.{1}, .gas = 6 + 20000, .refund = 0 },
            .{ .original = 1, .writes = &.{1}, .gas = 6 + 5000, .refund = 0 },
            .{ .original = 1, .writes = &.{2}, .gas = 6 + 5000, .refund = 0 },
            .{ .original = 1, .writes = &.{0}, .gas = 6 + 5000, .refund = 15000 },
            .{ .original = 0, .writes = &.{ 1, 0 }, .gas = 6 + 20000 + 6 + 5000, .refund = 15000 },
            .{ .original = 1, .writes = &.{ 0, 1 }, .gas = 6 + 5000 + 6 + 20000, .refund = 15000 },
        } },
        .{ .hardfork = .FRONTIER, .cases = &.{
            .{ .original = 0, .writes = &.{0}, .gas = 6 + 5000, .refund = 0 },
            .{ .original = 0, .writes = &.{1}, .gas = 6 + 20000, .refund = 0 },
            .{ .original = 1, .writes = &.{2}, .gas = 6 + 5000, .refund = 0 },
            .{ .original = 1, .writes = &.{0}, .gas = 6 + 5000, .refund = 15000 },
            .{ .original = 1, .writes = &.{ 2, 1 }, .gas = 2 * (6 + 5000), .refund = 0 },
        } },
    };

    inline for (forks) |fork| {
        const E = Evm(.{ .eips = .{ .hardfork = fork.hardfork } });
        for (fork.cases) |case| {
            var db = Database.init(std.testing.allocator);
            defer db.deinit();
            var evm = try E.init(
                std.testing.allocator,
                &db,
                regression_block_info,
                regression_context,
                0,
                regression_sender,
            );
            defer evm.deinit();

            var code: [5 * 4]u8 = undefined;
            var code_len: usize = 0;
            for (case.writes) |written| {
                const write = [_]u8{ 0x60, written, 0x60, 0x00, 0x55 };
                @memcpy(code[code_len .. code_len + write.len], &write);
                code_len += write.len;
            }
            const code_hash = try db.set_code(code[0..code_len]);
            try db.set_account(
                regression_contract.bytes,
                Account{ .balance = 0, .nonce = 1, .code_hash = code_hash, .storage_root = @as([32]u8, @splat(0)) },
            );
            if (case.original != 0) try db.set_storage(regression_contract.bytes, 0, case.original);

            const result = evm.inner_call(.{ .call = .{
                .caller = regression_sender,
                .to = regression_contract,
                .value = 0,
                .input = &.{},
                .gas = 100000,
            } });
            try std.testing.expect(result.success);
            try std.testing.expectEqual(case.gas, 100000 - result.gas_left);
            try std.testing.expectEqual(case.refund, evm.gas_refund_counter);
            try std.testing.expectEqual(
                @as(u256, case.writes[case.writes.len - 1]),
                try db.get_storage(regression_contract.bytes, 0),
            );
        }
    }
}

test "SSTORE sentry - EIP-2200 sees the exact gas left, not gas minus later instructions" {
    // PUSH1 0, PUSH1 0, SSTORE (0 -> 0 on a cold slot: 2200 gas), then ten
    // PUSH1/POP pairs (50 gas). The trailing 50 gas must not be charged before the
    // SSTORE, or the sentry would see less gas than is really left.
    const code = [_]u8{ 0x60, 0x00, 0x60, 0x00, 0x55 } ++ @as([30]u8, @bitCast(@as([10][3]u8, @splat(.{ 0x60, 0x00, 0x50 }))));
    const Outcome = struct { gas: u64, success: bool, gas_used: u64 };
    const outcomes = [_]Outcome{
        // 2301 gas left at SSTORE: above the sentry.
        .{ .gas = 6 + 2301, .success = true, .gas_used = 6 + 2200 + 50 },
        // 2300 gas left at SSTORE: at the sentry, fails although 2200 would be enough.
        .{ .gas = 6 + 2300, .success = false, .gas_used = 6 + 2300 },
    };
    for (outcomes) |outcome| {
        var db = Database.init(std.testing.allocator);
        defer db.deinit();
        var evm = try Evm(.{ .eips = .{ .hardfork = .CANCUN } }).init(
            std.testing.allocator,
            &db,
            regression_block_info,
            regression_context,
            0,
            regression_sender,
        );
        defer evm.deinit();
        const code_hash = try db.set_code(&code);
        try db.set_account(
            regression_contract.bytes,
            Account{ .balance = 0, .nonce = 1, .code_hash = code_hash, .storage_root = @as([32]u8, @splat(0)) },
        );

        const result = evm.inner_call(.{ .call = .{
            .caller = regression_sender,
            .to = regression_contract,
            .value = 0,
            .input = &.{},
            .gas = outcome.gas,
        } });
        try std.testing.expectEqual(outcome.success, result.success);
        try std.testing.expectEqual(outcome.gas_used, outcome.gas - result.gas_left);
    }
}

test "SSTORE and TSTORE in a static context halt the callee" {
    // Callee writes storage. Caller STATICCALLs it with 50000 gas and stores the
    // success flag in slot 1.
    const callees = [_][]const u8{
        &.{ 0x60, 0x07, 0x60, 0x00, 0x55 }, // SSTORE
        &.{ 0x60, 0x07, 0x60, 0x00, 0x5d }, // TSTORE
    };
    const caller_code = [_]u8{ 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x60, 0x44, 0x61, 0xc3, 0x50, 0xfa, 0x60, 0x01, 0x55 };
    for (callees) |callee_code| {
        var db = Database.init(std.testing.allocator);
        defer db.deinit();
        var evm = try Evm(.{ .eips = .{ .hardfork = .CANCUN } }).init(
            std.testing.allocator,
            &db,
            regression_block_info,
            regression_context,
            0,
            regression_sender,
        );
        defer evm.deinit();
        const caller_hash = try db.set_code(&caller_code);
        try db.set_account(
            regression_contract.bytes,
            Account{ .balance = 0, .nonce = 1, .code_hash = caller_hash, .storage_root = @as([32]u8, @splat(0)) },
        );
        try db.set_storage(regression_contract.bytes, 1, 5);
        const callee_hash = try db.set_code(callee_code);
        try db.set_account(
            regression_callee.bytes,
            Account{ .balance = 0, .nonce = 1, .code_hash = callee_hash, .storage_root = @as([32]u8, @splat(0)) },
        );

        const result = evm.inner_call(.{ .call = .{
            .caller = regression_sender,
            .to = regression_contract,
            .value = 0,
            .input = &.{},
            .gas = 200000,
        } });
        try std.testing.expect(result.success);
        // The static call failed, so the flag written to slot 1 is 0.
        try std.testing.expectEqual(@as(u256, 0), try db.get_storage(regression_contract.bytes, 1));
        try std.testing.expectEqual(@as(u256, 0), try db.get_storage(regression_callee.bytes, 0));
    }
}

test "State-access opcodes use each fork's flat price before Berlin" {
    // PUSH1 0, SLOAD and PUSH1 7, BALANCE against cold state.
    const Expected = struct { hardfork: Hardfork, sload: u64, balance: u64 };
    const expectations = [_]Expected{
        .{ .hardfork = .FRONTIER, .sload = 3 + 50, .balance = 3 + 20 },
        .{ .hardfork = .HOMESTEAD, .sload = 3 + 50, .balance = 3 + 20 },
        .{ .hardfork = .TANGERINE_WHISTLE, .sload = 3 + 200, .balance = 3 + 400 },
        .{ .hardfork = .BYZANTIUM, .sload = 3 + 200, .balance = 3 + 400 },
        .{ .hardfork = .PETERSBURG, .sload = 3 + 200, .balance = 3 + 400 },
        .{ .hardfork = .ISTANBUL, .sload = 3 + 800, .balance = 3 + 700 },
        .{ .hardfork = .BERLIN, .sload = 3 + 2100, .balance = 3 + 2600 },
        .{ .hardfork = .CANCUN, .sload = 3 + 2100, .balance = 3 + 2600 },
    };
    inline for (expectations) |expected| {
        const E = Evm(.{ .eips = .{ .hardfork = expected.hardfork } });
        const programs = [_]struct { code: []const u8, gas: u64 }{
            .{ .code = &.{ 0x60, 0x00, 0x54 }, .gas = expected.sload },
            .{ .code = &.{ 0x60, 0x07, 0x31 }, .gas = expected.balance },
        };
        for (programs) |program| {
            var db = Database.init(std.testing.allocator);
            defer db.deinit();
            var evm = try E.init(
                std.testing.allocator,
                &db,
                regression_block_info,
                regression_context,
                0,
                regression_sender,
            );
            defer evm.deinit();
            const code_hash = try db.set_code(program.code);
            try db.set_account(
                regression_contract.bytes,
                Account{ .balance = 0, .nonce = 1, .code_hash = code_hash, .storage_root = @as([32]u8, @splat(0)) },
            );

            const result = evm.inner_call(.{ .call = .{
                .caller = regression_sender,
                .to = regression_contract,
                .value = 0,
                .input = &.{},
                .gas = 100000,
            } });
            try std.testing.expect(result.success);
            try std.testing.expectEqual(program.gas, 100000 - result.gas_left);
        }
    }
}

test "Warm access is not charged on top of cold access" {
    // SLOAD twice and BALANCE twice on the same key: cold then warm, no double charge.
    const programs = [_]struct { code: []const u8, gas: u64 }{
        .{ .code = &.{ 0x60, 0x00, 0x54, 0x60, 0x00, 0x54 }, .gas = 3 + 2100 + 3 + 100 },
        .{ .code = &.{ 0x60, 0x07, 0x31, 0x60, 0x07, 0x31 }, .gas = 3 + 2600 + 3 + 100 },
        .{ .code = &.{ 0x60, 0x07, 0x3b, 0x60, 0x07, 0x3b }, .gas = 3 + 2600 + 3 + 100 }, // EXTCODESIZE
        .{ .code = &.{ 0x60, 0x07, 0x3f, 0x60, 0x07, 0x3f }, .gas = 3 + 2600 + 3 + 100 }, // EXTCODEHASH
        // SLOAD then SSTORE 0 -> 1 on the now-warm slot: no cold surcharge on the SSTORE.
        .{ .code = &.{ 0x60, 0x00, 0x54, 0x60, 0x01, 0x60, 0x00, 0x55 }, .gas = 3 + 2100 + 6 + 20000 },
        // SELFDESTRUCT to a cold, empty beneficiary with zero balance: 5000 + 2600.
        .{ .code = &.{ 0x60, 0x99, 0xff }, .gas = 3 + 5000 + 2600 },
        // SELFDESTRUCT to self (warm): 5000.
        .{ .code = &.{ 0x30, 0xff }, .gas = 2 + 5000 },
    };
    for (programs) |program| {
        var db = Database.init(std.testing.allocator);
        defer db.deinit();
        var evm = try Evm(.{ .eips = .{ .hardfork = .CANCUN } }).init(
            std.testing.allocator,
            &db,
            regression_block_info,
            regression_context,
            0,
            regression_sender,
        );
        defer evm.deinit();
        const code_hash = try db.set_code(program.code);
        try db.set_account(
            regression_contract.bytes,
            Account{ .balance = 0, .nonce = 1, .code_hash = code_hash, .storage_root = @as([32]u8, @splat(0)) },
        );

        const result = evm.inner_call(.{ .call = .{
            .caller = regression_sender,
            .to = regression_contract,
            .value = 0,
            .input = &.{},
            .gas = 100000,
        } });
        try std.testing.expect(result.success);
        try std.testing.expectEqual(program.gas, 100000 - result.gas_left);
    }
}

test "CALL gas - cold and warm target, value transfer, stipend and refused calls" {
    // Caller: PUSH1 0 x4 (ranges), PUSH1 value, PUSH1 0x44, PUSH2 0xc350 (50000 gas), CALL.
    // 21 gas of pushes. Callee 0x44 is an existing account with code STOP.
    const Case = struct { value: u8, caller_balance: u256, second_call: bool, gas: u64 };
    const cases = [_]Case{
        // Cold target, no value: 100 + 2500.
        .{ .value = 0, .caller_balance = 0, .second_call = false, .gas = 21 + 2600 },
        // Second call to the same target is warm: 100.
        .{ .value = 0, .caller_balance = 0, .second_call = true, .gas = 21 + 2600 + 21 + 100 },
        // Value transfer to an existing account: 9000, and the unused 2300 stipend returns.
        .{ .value = 1, .caller_balance = 10, .second_call = false, .gas = 21 + 2600 + 9000 - 2300 },
        // Caller cannot fund the value: the call is refused, all its gas (and stipend) returns.
        .{ .value = 1, .caller_balance = 0, .second_call = false, .gas = 21 + 2600 + 9000 - 2300 },
    };
    for (cases) |case| {
        var db = Database.init(std.testing.allocator);
        defer db.deinit();
        var evm = try Evm(.{ .eips = .{ .hardfork = .CANCUN } }).init(
            std.testing.allocator,
            &db,
            regression_block_info,
            regression_context,
            0,
            regression_sender,
        );
        defer evm.deinit();

        const one_call = [_]u8{ 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x60, case.value, 0x60, 0x44, 0x61, 0xc3, 0x50, 0xf1 };
        const code = one_call ++ one_call;
        const code_slice: []const u8 = if (case.second_call) &code else &one_call;
        const caller_hash = try db.set_code(code_slice);
        try db.set_account(
            regression_contract.bytes,
            Account{
                .balance = case.caller_balance,
                .nonce = 1,
                .code_hash = caller_hash,
                .storage_root = @as([32]u8, @splat(0)),
            },
        );
        const callee_hash = try db.set_code(&[_]u8{0x00});
        try db.set_account(
            regression_callee.bytes,
            Account{ .balance = 0, .nonce = 1, .code_hash = callee_hash, .storage_root = @as([32]u8, @splat(0)) },
        );

        const result = evm.inner_call(.{ .call = .{
            .caller = regression_sender,
            .to = regression_contract,
            .value = 0,
            .input = &.{},
            .gas = 200000,
        } });
        try std.testing.expect(result.success);
        try std.testing.expectEqual(case.gas, 200000 - result.gas_left);
    }
}

test "CALL with zero gas to an account without code succeeds" {
    // CALL(gas=0, to=0x77) then store the success flag in slot 1.
    const code = [_]u8{ 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x60, 0x77, 0x60, 0x00, 0xf1, 0x60, 0x01, 0x55 };
    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    var evm = try Evm(.{ .eips = .{ .hardfork = .CANCUN } }).init(
        std.testing.allocator,
        &db,
        regression_block_info,
        regression_context,
        0,
        regression_sender,
    );
    defer evm.deinit();
    const code_hash = try db.set_code(&code);
    try db.set_account(
        regression_contract.bytes,
        Account{ .balance = 0, .nonce = 1, .code_hash = code_hash, .storage_root = @as([32]u8, @splat(0)) },
    );

    const result = evm.inner_call(.{ .call = .{
        .caller = regression_sender,
        .to = regression_contract,
        .value = 0,
        .input = &.{},
        .gas = 200000,
    } });
    try std.testing.expect(result.success);
    try std.testing.expectEqual(@as(u256, 1), try db.get_storage(regression_contract.bytes, 1));

    // The same holds for a zero-gas call made directly.
    const direct = evm.inner_call(.{ .call = .{
        .caller = regression_sender,
        .to = .{ .bytes = @as([19]u8, @splat(0)) ++ [_]u8{0x78} },
        .value = 0,
        .input = &.{},
        .gas = 0,
    } });
    try std.testing.expect(direct.success);
}

test "CALL copies revert data to memory and to the return data buffer" {
    // Callee: MSTORE(0, 0x2a); REVERT(0, 32).
    const callee_code = [_]u8{ 0x60, 0x2a, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xfd };
    // Caller: CALL(out = [0, 32)); POP; RETURNDATASIZE; PUSH1 0x20; MSTORE; RETURN(0, 64).
    const caller_code = [_]u8{ 0x60, 0x20, 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x60, 0x44, 0x5a, 0xf1, 0x50, 0x3d, 0x60, 0x20, 0x52, 0x60, 0x40, 0x60, 0x00, 0xf3 };
    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    var evm = try Evm(.{ .eips = .{ .hardfork = .CANCUN } }).init(
        std.testing.allocator,
        &db,
        regression_block_info,
        regression_context,
        0,
        regression_sender,
    );
    defer evm.deinit();
    const caller_hash = try db.set_code(&caller_code);
    try db.set_account(
        regression_contract.bytes,
        Account{ .balance = 0, .nonce = 1, .code_hash = caller_hash, .storage_root = @as([32]u8, @splat(0)) },
    );
    const callee_hash = try db.set_code(&callee_code);
    try db.set_account(
        regression_callee.bytes,
        Account{ .balance = 0, .nonce = 1, .code_hash = callee_hash, .storage_root = @as([32]u8, @splat(0)) },
    );

    const result = evm.inner_call(.{ .call = .{
        .caller = regression_sender,
        .to = regression_contract,
        .value = 0,
        .input = &.{},
        .gas = 200000,
    } });
    try std.testing.expect(result.success);
    try std.testing.expectEqual(@as(usize, 64), result.output.len);
    try std.testing.expectEqual(@as(u8, 0x2a), result.output[31]); // revert data in memory
    try std.testing.expectEqual(@as(u8, 0x20), result.output[63]); // RETURNDATASIZE == 32
}

test "DELEGATECALL runs the callee's code against the caller's storage" {
    // Callee: SSTORE(0, 7). Caller: DELEGATECALL(0x44).
    const callee_code = [_]u8{ 0x60, 0x07, 0x60, 0x00, 0x55 };
    const caller_code = [_]u8{ 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x60, 0x44, 0x5a, 0xf4 };
    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    var evm = try Evm(.{ .eips = .{ .hardfork = .CANCUN } }).init(
        std.testing.allocator,
        &db,
        regression_block_info,
        regression_context,
        0,
        regression_sender,
    );
    defer evm.deinit();
    const caller_hash = try db.set_code(&caller_code);
    try db.set_account(
        regression_contract.bytes,
        Account{ .balance = 0, .nonce = 1, .code_hash = caller_hash, .storage_root = @as([32]u8, @splat(0)) },
    );
    const callee_hash = try db.set_code(&callee_code);
    try db.set_account(
        regression_callee.bytes,
        Account{ .balance = 0, .nonce = 1, .code_hash = callee_hash, .storage_root = @as([32]u8, @splat(0)) },
    );

    const result = evm.inner_call(.{ .call = .{
        .caller = regression_sender,
        .to = regression_contract,
        .value = 0,
        .input = &.{},
        .gas = 200000,
    } });
    try std.testing.expect(result.success);
    try std.testing.expectEqual(@as(u256, 7), try db.get_storage(regression_contract.bytes, 0));
    try std.testing.expectEqual(@as(u256, 0), try db.get_storage(regression_callee.bytes, 0));
    try std.testing.expectEqual(@as(u256, 0), try db.get_storage(regression_sender.bytes, 0));
}

test "Refunds earned by a reverted callee are discarded" {
    // Callee slot 0 holds 1. Callee: SSTORE(0, 0) (4800 refund), then REVERT or STOP.
    const callees = [_]struct { code: []const u8, refund: u64, slot: u256 }{
        .{ .code = &.{ 0x60, 0x00, 0x60, 0x00, 0x55, 0x60, 0x00, 0x60, 0x00, 0xfd }, .refund = 0, .slot = 1 },
        .{ .code = &.{ 0x60, 0x00, 0x60, 0x00, 0x55, 0x00 }, .refund = 4800, .slot = 0 },
    };
    const caller_code = [_]u8{ 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x60, 0x44, 0x5a, 0xf1 };
    for (callees) |callee| {
        var db = Database.init(std.testing.allocator);
        defer db.deinit();
        var evm = try Evm(.{ .eips = .{ .hardfork = .CANCUN } }).init(
            std.testing.allocator,
            &db,
            regression_block_info,
            regression_context,
            0,
            regression_sender,
        );
        defer evm.deinit();
        const caller_hash = try db.set_code(&caller_code);
        try db.set_account(
            regression_contract.bytes,
            Account{ .balance = 0, .nonce = 1, .code_hash = caller_hash, .storage_root = @as([32]u8, @splat(0)) },
        );
        const callee_hash = try db.set_code(callee.code);
        try db.set_account(
            regression_callee.bytes,
            Account{ .balance = 0, .nonce = 1, .code_hash = callee_hash, .storage_root = @as([32]u8, @splat(0)) },
        );
        try db.set_storage(regression_callee.bytes, 0, 1);

        const result = evm.inner_call(.{ .call = .{
            .caller = regression_sender,
            .to = regression_contract,
            .value = 0,
            .input = &.{},
            .gas = 200000,
        } });
        try std.testing.expect(result.success);
        try std.testing.expectEqual(callee.refund, evm.gas_refund_counter);
        try std.testing.expectEqual(callee.slot, try db.get_storage(regression_callee.bytes, 0));
    }
}

test "Call depth limit - frames run at depths 0 through max_call_depth" {
    // SSTORE(0, SLOAD(0) + 1); CALL(self). Slot 0 counts the frames that ran.
    const code = [_]u8{ 0x60, 0x00, 0x54, 0x60, 0x01, 0x01, 0x60, 0x00, 0x55, 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x30, 0x5a, 0xf1 };
    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    var evm = try Evm(.{ .max_call_depth = 3, .eips = .{ .hardfork = .CANCUN } }).init(
        std.testing.allocator,
        &db,
        regression_block_info,
        regression_context,
        0,
        regression_sender,
    );
    defer evm.deinit();
    const code_hash = try db.set_code(&code);
    try db.set_account(
        regression_contract.bytes,
        Account{ .balance = 0, .nonce = 1, .code_hash = code_hash, .storage_root = @as([32]u8, @splat(0)) },
    );

    const result = evm.inner_call(.{ .call = .{
        .caller = regression_sender,
        .to = regression_contract,
        .value = 0,
        .input = &.{},
        .gas = 1000000,
    } });
    try std.testing.expect(result.success);
    try std.testing.expectEqual(@as(u256, 4), try db.get_storage(regression_contract.bytes, 0));
}

test "Truncated PUSH at the end of code executes as a zero-padded push" {
    const programs = [_]struct { code: []const u8, gas: u64 }{
        .{ .code = &.{0x60}, .gas = 3 }, // PUSH1 with no data
        .{ .code = &.{ 0x7f, 0xab, 0xcd }, .gas = 3 }, // PUSH32 with 2 of 32 bytes
        .{ .code = &.{ 0x60, 0x01, 0x61, 0xff }, .gas = 6 }, // PUSH1 1, PUSH2 with 1 of 2 bytes
        .{ .code = &.{ 0x60, 0x01, 0x60, 0x02, 0x01, 0x7f }, .gas = 12 }, // after a fused PUSH+ADD
    };
    for (programs) |program| {
        var db = Database.init(std.testing.allocator);
        defer db.deinit();
        var evm = try Evm(.{ .eips = .{ .hardfork = .CANCUN } }).init(
            std.testing.allocator,
            &db,
            regression_block_info,
            regression_context,
            0,
            regression_sender,
        );
        defer evm.deinit();
        const code_hash = try db.set_code(program.code);
        try db.set_account(
            regression_contract.bytes,
            Account{ .balance = 0, .nonce = 1, .code_hash = code_hash, .storage_root = @as([32]u8, @splat(0)) },
        );

        const result = evm.inner_call(.{ .call = .{
            .caller = regression_sender,
            .to = regression_contract,
            .value = 0,
            .input = &.{},
            .gas = 100000,
        } });
        try std.testing.expect(result.success);
        try std.testing.expectEqual(program.gas, 100000 - result.gas_left);
    }
}

test "Code that looks like trailing compiler metadata is executable" {
    // PUSH1 0x0b, JUMP, then bytes shaped like Solidity CBOR metadata (a2 64 "ipfs" ...)
    // that contain JUMPDEST, SSTORE(0, 1), STOP, then the 2-byte metadata length.
    const code = [_]u8{ 0x60, 0x0b, 0x56, 0xa2, 0x64, 0x69, 0x70, 0x66, 0x73, 0x00, 0x00, 0x5b, 0x60, 0x01, 0x60, 0x00, 0x55, 0x00, 0x00, 0x0f };
    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    var evm = try Evm(.{ .eips = .{ .hardfork = .CANCUN } }).init(
        std.testing.allocator,
        &db,
        regression_block_info,
        regression_context,
        0,
        regression_sender,
    );
    defer evm.deinit();
    const code_hash = try db.set_code(&code);
    try db.set_account(
        regression_contract.bytes,
        Account{ .balance = 0, .nonce = 1, .code_hash = code_hash, .storage_root = @as([32]u8, @splat(0)) },
    );

    const result = evm.inner_call(.{ .call = .{
        .caller = regression_sender,
        .to = regression_contract,
        .value = 0,
        .input = &.{},
        .gas = 100000,
    } });
    try std.testing.expect(result.success);
    try std.testing.expectEqual(@as(u256, 1), try db.get_storage(regression_contract.bytes, 0));
}

test "EIP-3860 - CREATE and CREATE2 with oversized init code halt the creating frame" {
    // PUSH3 size, PUSH1 0 (offset), PUSH1 0 (value), CREATE; then SSTORE(0, 1).
    // CREATE2 pushes a salt first. A halted frame never reaches the SSTORE.
    const Case = struct { hardfork: Hardfork, create2: bool, size: u24, success: bool };
    const cases = [_]Case{
        .{ .hardfork = .SHANGHAI, .create2 = false, .size = 49152, .success = true },
        .{ .hardfork = .SHANGHAI, .create2 = false, .size = 49153, .success = false },
        .{ .hardfork = .CANCUN, .create2 = true, .size = 49152, .success = true },
        .{ .hardfork = .CANCUN, .create2 = true, .size = 49153, .success = false },
        .{ .hardfork = .OSAKA, .create2 = false, .size = 49153, .success = false },
        // Before Shanghai there is no init code limit.
        .{ .hardfork = .LONDON, .create2 = false, .size = 49153, .success = true },
        .{ .hardfork = .LONDON, .create2 = true, .size = 49153, .success = true },
    };
    inline for (cases) |case| {
        const E = Evm(.{ .eips = .{ .hardfork = case.hardfork } });
        var db = Database.init(std.testing.allocator);
        defer db.deinit();
        var evm = try E.init(
            std.testing.allocator,
            &db,
            regression_block_info,
            regression_context,
            0,
            regression_sender,
        );
        defer evm.deinit();

        const size_bytes = [_]u8{ @intCast(case.size >> 16), @intCast((case.size >> 8) & 0xff), @intCast(case.size & 0xff) };
        const create_code = [_]u8{0x62} ++ size_bytes ++ [_]u8{ 0x60, 0x00, 0x60, 0x00, 0xf0, 0x60, 0x01, 0x60, 0x00, 0x55 };
        const create2_code = [_]u8{ 0x60, 0x00, 0x62 } ++ size_bytes ++ [_]u8{ 0x60, 0x00, 0x60, 0x00, 0xf5, 0x60, 0x01, 0x60, 0x00, 0x55 };
        const code: []const u8 = if (case.create2) &create2_code else &create_code;
        const code_hash = try db.set_code(code);
        try db.set_account(
            regression_contract.bytes,
            Account{ .balance = 0, .nonce = 1, .code_hash = code_hash, .storage_root = @as([32]u8, @splat(0)) },
        );

        const result = evm.inner_call(.{ .call = .{
            .caller = regression_sender,
            .to = regression_contract,
            .value = 0,
            .input = &.{},
            .gas = 1000000,
        } });
        try std.testing.expectEqual(case.success, result.success);
        const creator = (try db.get_account(regression_contract.bytes)).?;
        if (case.success) {
            try std.testing.expectEqual(@as(u256, 1), try db.get_storage(regression_contract.bytes, 0));
            try std.testing.expectEqual(@as(u64, 2), creator.nonce);
        } else {
            // Exceptional halt: all gas consumed, no state change, nonce untouched.
            try std.testing.expectEqual(@as(u64, 0), result.gas_left);
            try std.testing.expectEqual(@as(u256, 0), try db.get_storage(regression_contract.bytes, 0));
            try std.testing.expectEqual(@as(u64, 1), creator.nonce);
        }
    }
}

test "CREATE that cannot pay its charge halts instead of pushing zero" {
    // PUSH1 0 x3, CREATE, STOP with 9 + 31999 gas: CREATE needs 32000.
    const code = [_]u8{ 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0xf0, 0x00 };
    const outcomes = [_]struct { gas: u64, success: bool }{
        .{ .gas = 9 + 31999, .success = false },
        .{ .gas = 9 + 32000, .success = true },
    };
    for (outcomes) |outcome| {
        var db = Database.init(std.testing.allocator);
        defer db.deinit();
        var evm = try Evm(.{ .eips = .{ .hardfork = .CANCUN } }).init(
            std.testing.allocator,
            &db,
            regression_block_info,
            regression_context,
            0,
            regression_sender,
        );
        defer evm.deinit();
        const code_hash = try db.set_code(&code);
        try db.set_account(
            regression_contract.bytes,
            Account{ .balance = 0, .nonce = 1, .code_hash = code_hash, .storage_root = @as([32]u8, @splat(0)) },
        );

        const result = evm.inner_call(.{ .call = .{
            .caller = regression_sender,
            .to = regression_contract,
            .value = 0,
            .input = &.{},
            .gas = outcome.gas,
        } });
        try std.testing.expectEqual(outcome.success, result.success);
        if (!outcome.success) try std.testing.expectEqual(@as(u64, 0), result.gas_left);
    }
}

test "CREATE in a static context halts the callee" {
    // Callee: CREATE with empty init code. Caller: STATICCALL it, store the flag in slot 1.
    const callee_code = [_]u8{ 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0xf0, 0x00 };
    const caller_code = [_]u8{ 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x60, 0x44, 0x61, 0xc3, 0x50, 0xfa, 0x60, 0x01, 0x55 };
    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    var evm = try Evm(.{ .eips = .{ .hardfork = .CANCUN } }).init(
        std.testing.allocator,
        &db,
        regression_block_info,
        regression_context,
        0,
        regression_sender,
    );
    defer evm.deinit();
    const caller_hash = try db.set_code(&caller_code);
    try db.set_account(
        regression_contract.bytes,
        Account{ .balance = 0, .nonce = 1, .code_hash = caller_hash, .storage_root = @as([32]u8, @splat(0)) },
    );
    try db.set_storage(regression_contract.bytes, 1, 5);
    const callee_hash = try db.set_code(&callee_code);
    try db.set_account(
        regression_callee.bytes,
        Account{ .balance = 0, .nonce = 1, .code_hash = callee_hash, .storage_root = @as([32]u8, @splat(0)) },
    );

    const result = evm.inner_call(.{ .call = .{
        .caller = regression_sender,
        .to = regression_contract,
        .value = 0,
        .input = &.{},
        .gas = 500000,
    } });
    try std.testing.expect(result.success);
    try std.testing.expectEqual(@as(u256, 0), try db.get_storage(regression_contract.bytes, 1));
    try std.testing.expectEqual(@as(u64, 1), (try db.get_account(regression_callee.bytes)).?.nonce);
}

test "Gas segments - GAS observes exactly the gas left after its own cost" {
    // PUSH1 1 (3), GAS (2), then MSTORE and RETURN. The instructions after GAS must
    // not be charged before GAS runs.
    const code = [_]u8{ 0x60, 0x01, 0x5a, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3 };
    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    var evm = try Evm(.{ .eips = .{ .hardfork = .CANCUN } }).init(
        std.testing.allocator,
        &db,
        regression_block_info,
        regression_context,
        0,
        regression_sender,
    );
    defer evm.deinit();
    const code_hash = try db.set_code(&code);
    try db.set_account(
        regression_contract.bytes,
        Account{ .balance = 0, .nonce = 1, .code_hash = code_hash, .storage_root = @as([32]u8, @splat(0)) },
    );

    const result = evm.inner_call(.{ .call = .{
        .caller = regression_sender,
        .to = regression_contract,
        .value = 0,
        .input = &.{},
        .gas = 100000,
    } });
    try std.testing.expect(result.success);
    try std.testing.expectEqual(@as(usize, 32), result.output.len);
    var observed: u256 = 0;
    for (result.output) |byte| observed = (observed << 8) | byte;
    try std.testing.expectEqual(@as(u256, 100000 - 5), observed);
}

test "Gas segments - a JUMPI charges only the branch that runs" {
    // CALLDATASIZE, PUSH1 8, JUMPI | PUSH1 1, POP, STOP | JUMPDEST, PUSH1 1, PUSH1 2, ADD, POP, STOP
    const code = [_]u8{ 0x36, 0x60, 0x08, 0x57, 0x60, 0x01, 0x50, 0x00, 0x5b, 0x60, 0x01, 0x60, 0x02, 0x01, 0x50, 0x00 };
    const branches = [_]struct { input: []const u8, gas: u64 }{
        .{ .input = &.{}, .gas = 15 + 5 }, // not taken
        .{ .input = &.{0x01}, .gas = 15 + 1 + 11 }, // taken
    };
    for (branches) |branch| {
        var db = Database.init(std.testing.allocator);
        defer db.deinit();
        var evm = try Evm(.{ .eips = .{ .hardfork = .CANCUN } }).init(
            std.testing.allocator,
            &db,
            regression_block_info,
            regression_context,
            0,
            regression_sender,
        );
        defer evm.deinit();
        const code_hash = try db.set_code(&code);
        try db.set_account(
            regression_contract.bytes,
            Account{ .balance = 0, .nonce = 1, .code_hash = code_hash, .storage_root = @as([32]u8, @splat(0)) },
        );

        const result = evm.inner_call(.{ .call = .{
            .caller = regression_sender,
            .to = regression_contract,
            .value = 0,
            .input = branch.input,
            .gas = 100000,
        } });
        try std.testing.expect(result.success);
        try std.testing.expectEqual(branch.gas, 100000 - result.gas_left);

        // With exactly the gas of the branch that runs, execution succeeds: the other
        // branch's gas is never required.
        var db_exact = Database.init(std.testing.allocator);
        defer db_exact.deinit();
        var evm_exact = try Evm(.{ .eips = .{ .hardfork = .CANCUN } }).init(
            std.testing.allocator,
            &db_exact,
            regression_block_info,
            regression_context,
            0,
            regression_sender,
        );
        defer evm_exact.deinit();
        const exact_hash = try db_exact.set_code(&code);
        try db_exact.set_account(
            regression_contract.bytes,
            Account{ .balance = 0, .nonce = 1, .code_hash = exact_hash, .storage_root = @as([32]u8, @splat(0)) },
        );
        const exact = evm_exact.inner_call(.{ .call = .{
            .caller = regression_sender,
            .to = regression_contract,
            .value = 0,
            .input = branch.input,
            .gas = branch.gas,
        } });
        try std.testing.expect(exact.success);
        try std.testing.expectEqual(@as(u64, 0), exact.gas_left);
        const short = evm_exact.inner_call(.{ .call = .{
            .caller = regression_sender,
            .to = regression_contract,
            .value = 0,
            .input = branch.input,
            .gas = branch.gas - 1,
        } });
        try std.testing.expect(!short.success);
    }
}

test "Gas segments - entry block and JUMPDEST block charge the same gas for the same code" {
    // The same instruction sequence costs the same whether it is the entry block or
    // a block headed by a JUMPDEST (which adds only the JUMPDEST's 1 gas).
    const body = [_]u8{ 0x60, 0x01, 0x60, 0x02, 0x01, 0x80, 0x02, 0x50, 0x5f, 0x54, 0x50 }; // 3+3+3+3+5+2+2+2100+2
    const body_gas: u64 = 3 + 3 + 3 + 3 + 5 + 2 + 2 + 2100 + 2;
    const entry_code = body;
    const jumpdest_code = [_]u8{ 0x60, 0x03, 0x56, 0x5b } ++ body; // PUSH1 3, JUMP, JUMPDEST, body
    const programs = [_]struct { code: []const u8, gas: u64 }{
        .{ .code = &entry_code, .gas = body_gas },
        .{ .code = &jumpdest_code, .gas = 3 + 8 + 1 + body_gas },
    };
    for (programs) |program| {
        var db = Database.init(std.testing.allocator);
        defer db.deinit();
        var evm = try Evm(.{ .eips = .{ .hardfork = .CANCUN } }).init(
            std.testing.allocator,
            &db,
            regression_block_info,
            regression_context,
            0,
            regression_sender,
        );
        defer evm.deinit();
        const code_hash = try db.set_code(program.code);
        try db.set_account(
            regression_contract.bytes,
            Account{ .balance = 0, .nonce = 1, .code_hash = code_hash, .storage_root = @as([32]u8, @splat(0)) },
        );

        const result = evm.inner_call(.{ .call = .{
            .caller = regression_sender,
            .to = regression_contract,
            .value = 0,
            .input = &.{},
            .gas = 100000,
        } });
        try std.testing.expect(result.success);
        try std.testing.expectEqual(program.gas, 100000 - result.gas_left);
    }
}

test "Fused PUSH+MSTORE with an unpayable offset halts instead of being skipped" {
    // PUSH1 1, PUSH32 0xff..ff, MSTORE, then SSTORE(0, 1) that must never run.
    const code = [_]u8{ 0x60, 0x01, 0x7f } ++ @as([32]u8, @splat(0xff)) ++ [_]u8{ 0x52, 0x60, 0x01, 0x60, 0x00, 0x55 };
    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    var evm = try Evm(.{ .eips = .{ .hardfork = .CANCUN } }).init(
        std.testing.allocator,
        &db,
        regression_block_info,
        regression_context,
        0,
        regression_sender,
    );
    defer evm.deinit();
    const code_hash = try db.set_code(&code);
    try db.set_account(
        regression_contract.bytes,
        Account{ .balance = 0, .nonce = 1, .code_hash = code_hash, .storage_root = @as([32]u8, @splat(0)) },
    );

    const result = evm.inner_call(.{ .call = .{
        .caller = regression_sender,
        .to = regression_contract,
        .value = 0,
        .input = &.{},
        .gas = 1000000,
    } });
    try std.testing.expect(!result.success);
    try std.testing.expectEqual(@as(u64, 0), result.gas_left);
    try std.testing.expectEqual(@as(u256, 0), try db.get_storage(regression_contract.bytes, 0));
}

test "Fused PUSH+ADD keeps the unfused stack-overflow check" {
    // n x PUSH1 0, then PUSH1 1, PUSH1 2, ADD. Unfused, the second PUSH needs n + 2
    // stack slots even though the fused PUSH+ADD would not grow the stack.
    const tail = [_]u8{ 0x60, 0x01, 0x60, 0x02, 0x01 };
    const fits = @as([2044]u8, @bitCast(@as([1022][2]u8, @splat(.{ 0x60, 0x00 })))) ++ tail;
    const overflows = @as([2046]u8, @bitCast(@as([1023][2]u8, @splat(.{ 0x60, 0x00 })))) ++ tail;
    const programs = [_]struct { code: []const u8, success: bool }{
        .{ .code = &fits, .success = true },
        .{ .code = &overflows, .success = false },
    };
    for (programs) |program| {
        var db = Database.init(std.testing.allocator);
        defer db.deinit();
        var evm = try Evm(.{ .eips = .{ .hardfork = .CANCUN } }).init(
            std.testing.allocator,
            &db,
            regression_block_info,
            regression_context,
            0,
            regression_sender,
        );
        defer evm.deinit();
        const code_hash = try db.set_code(program.code);
        try db.set_account(
            regression_contract.bytes,
            Account{ .balance = 0, .nonce = 1, .code_hash = code_hash, .storage_root = @as([32]u8, @splat(0)) },
        );

        const result = evm.inner_call(.{ .call = .{
            .caller = regression_sender,
            .to = regression_contract,
            .value = 0,
            .input = &.{},
            .gas = 1000000,
        } });
        try std.testing.expectEqual(program.success, result.success);
        if (!program.success) try std.testing.expectEqual(@as(u64, 0), result.gas_left);
    }
}

test "EIP-7702 - EXTCODESIZE sees the designator and a self-delegating EOA halts instead of recursing" {
    // EXTCODESIZE(0x44) -> slot 0; CALL(gas 10000, 0x44) success flag -> slot 1. 0x44
    // delegates to itself. The failing call burns only the 10000 it was given.
    const code = [_]u8{ 0x60, 0x44, 0x3b, 0x60, 0x00, 0x55, 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x60, 0x44, 0x61, 0x27, 0x10, 0xf1, 0x60, 0x01, 0x55, 0x00 };
    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    var evm = try Evm(.{ .eips = .{ .hardfork = .PRAGUE } }).init(
        std.testing.allocator,
        &db,
        regression_block_info,
        regression_context,
        0,
        regression_sender,
    );
    defer evm.deinit();
    const code_hash = try db.set_code(&code);
    try db.set_account(
        regression_contract.bytes,
        Account{ .balance = 0, .nonce = 1, .code_hash = code_hash, .storage_root = @as([32]u8, @splat(0)) },
    );
    try db.set_account(
        regression_callee.bytes,
        Account{
            .balance = 0,
            .nonce = 1,
            .code_hash = @as([32]u8, @splat(0)),
            .storage_root = @as([32]u8, @splat(0)),
            .delegated_address = regression_callee,
        },
    );
    try db.set_storage(regression_contract.bytes, 1, 7);

    const result = evm.inner_call(.{ .call = .{
        .caller = regression_sender,
        .to = regression_contract,
        .value = 0,
        .input = &.{},
        .gas = 200000,
    } });
    try std.testing.expect(result.success);
    try std.testing.expectEqual(@as(u256, 23), try db.get_storage(regression_contract.bytes, 0));
    // The designator's 0xEF byte is an invalid opcode, so the inner CALL fails.
    try std.testing.expectEqual(@as(u256, 0), try db.get_storage(regression_contract.bytes, 1));
}

test "Created contract nonce starts at 1 before init code runs from Spurious Dragon" {
    // Init code: CREATE(value 0, offset 0, size 0), STOP. The deployed account keeps the
    // nonce its init code left: 1 (initial) + 1 (inner CREATE) from Spurious Dragon,
    // 0 + 1 before it.
    const init_code = [_]u8{ 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0xf0, 0x00 };
    const cases = [_]struct { fork: primitives.Hardfork, nonce: u64 }{
        .{ .fork = .HOMESTEAD, .nonce = 1 },
        .{ .fork = .SPURIOUS_DRAGON, .nonce = 2 },
        .{ .fork = .CANCUN, .nonce = 2 },
    };
    inline for (cases) |case| {
        var db = Database.init(std.testing.allocator);
        defer db.deinit();
        var evm = try Evm(.{ .eips = .{ .hardfork = case.fork } }).init(
            std.testing.allocator,
            &db,
            regression_block_info,
            regression_context,
            0,
            regression_sender,
        );
        defer evm.deinit();
        try db.set_account(
            regression_sender.bytes,
            Account{
                .balance = 1000000,
                .nonce = 0,
                .code_hash = @as([32]u8, @splat(0)),
                .storage_root = @as([32]u8, @splat(0)),
            },
        );

        const result = evm.inner_call(.{ .create = .{
            .caller = regression_sender,
            .value = 0,
            .init_code = &init_code,
            .gas = 500000,
        } });
        try std.testing.expect(result.success);
        const created = result.created_address orelse return error.TestExpectedCreatedAddress;
        const account = (try db.get_account(created.bytes)) orelse return error.TestExpectedCreatedAccount;
        try std.testing.expectEqual(case.nonce, account.nonce);
    }
}

test "Transaction creation does not pay CreateGas or EIP-3860 initcode words again" {
    // 33 bytes of STOP: 2 initcode words. Intrinsic gas already covered CreateGas and the
    // words, so a transaction-level creation hands all of its gas back.
    const init_code = @as([33]u8, @splat(0x00));
    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    var evm = try Evm(.{ .eips = .{ .hardfork = .SHANGHAI } }).init(
        std.testing.allocator,
        &db,
        regression_block_info,
        regression_context,
        0,
        regression_sender,
    );
    defer evm.deinit();
    // The transaction already incremented the sender nonce from 0 to 1.
    try db.set_account(
        regression_sender.bytes,
        Account{
            .balance = 1000000,
            .nonce = 1,
            .code_hash = @as([32]u8, @splat(0)),
            .storage_root = @as([32]u8, @splat(0)),
        },
    );
    evm.tx_sender_nonce_incremented = true;

    const result = evm.inner_call(.{ .create = .{
        .caller = regression_sender,
        .value = 0,
        .init_code = &init_code,
        .gas = 100000,
    } });
    try std.testing.expect(result.success);
    try std.testing.expectEqual(@as(u64, 100000), result.gas_left);
    try std.testing.expectEqual(@as(u64, 1), (try db.get_account(regression_sender.bytes)).?.nonce);
}

test "Logs left by inner_call are arena-owned and freed once by deinit" {
    // MSTORE(0, 0xff); LOG1(offset 0, size 32, topic 7); STOP. inner_call keeps the logs
    // for the caller to read; deinit must not free their arena-owned topics and data.
    const code = [_]u8{ 0x60, 0xff, 0x60, 0x00, 0x52, 0x60, 0x07, 0x60, 0x20, 0x60, 0x00, 0xa1, 0x00 };
    var db = Database.init(std.testing.allocator);
    defer db.deinit();
    var evm = try Evm(.{ .eips = .{ .hardfork = .CANCUN } }).init(
        std.testing.allocator,
        &db,
        regression_block_info,
        regression_context,
        0,
        regression_sender,
    );
    defer evm.deinit();
    const code_hash = try db.set_code(&code);
    try db.set_account(
        regression_contract.bytes,
        Account{ .balance = 0, .nonce = 1, .code_hash = code_hash, .storage_root = @as([32]u8, @splat(0)) },
    );

    const result = evm.inner_call(.{ .call = .{
        .caller = regression_sender,
        .to = regression_contract,
        .value = 0,
        .input = &.{},
        .gas = 100000,
    } });
    try std.testing.expect(result.success);
    try std.testing.expectEqual(@as(usize, 1), evm.logs.items.len);
    const first_log = evm.logAt(0);
    try std.testing.expectEqualSlices(u256, &.{7}, first_log.topics);
    try std.testing.expectEqual(@as(usize, 32), first_log.data.len);
}

test "TlsStackCache caches up to max_chunks and deinitThreadStackCache frees all" {
    const testing = std.testing;
    deinitThreadStackCache();
    defer deinitThreadStackCache();

    var chunks: [TlsStackCache.max_chunks + 2]TlsStackCache.Chunk = undefined;
    for (&chunks) |*c| {
        c.* = try TlsStackCache.acquireChunk();
    }
    for (chunks) |c| {
        TlsStackCache.releaseChunk(c);
    }
    try testing.expect(TlsStackCache.thread_bucket != null);
    try testing.expectEqual(TlsStackCache.max_chunks, TlsStackCache.thread_bucket.?.count);

    // Re-acquiring pops from cache instead of returning null/error.
    const recycled = try TlsStackCache.acquireChunk();
    try testing.expectEqual(TlsStackCache.max_chunks - 1, TlsStackCache.thread_bucket.?.count);
    TlsStackCache.releaseChunk(recycled);
    try testing.expectEqual(TlsStackCache.max_chunks, TlsStackCache.thread_bucket.?.count);

    deinitThreadStackCache();
    try testing.expect(TlsStackCache.thread_bucket == null);
}

test "Geometric call_stack_overflow grows incrementally and preserves entries" {
    const testing = std.testing;
    var db = Database.init(testing.allocator);
    defer db.deinit();
    const TestEvm = Evm(.{ .eips = .{ .hardfork = .CANCUN } });
    var evm = try TestEvm.init(
        testing.allocator,
        &db,
        regression_block_info,
        regression_context,
        0,
        regression_sender,
    );
    defer evm.deinit();

    // Depths 0..15 stay inline with zero overflow allocation.
    for (0..16) |d| {
        var addr_bytes: [20]u8 = @splat(0);
        addr_bytes[19] = @intCast(d);
        try evm.setCallStackAt(d, .{ .caller = .{ .bytes = addr_bytes }, .value = d, .is_static = (d & 1) != 0 });
    }
    try testing.expect(evm.call_stack_overflow == null);

    // Depth 16 allocates 32 entries (2 KiB), not the full 1009 entries.
    try evm.setCallStackAt(16, .{ .caller = regression_sender, .value = 16, .is_static = true });
    try testing.expectEqual(@as(usize, 32), evm.call_stack_overflow.?.len);

    // Growing across 48, 80, and up to max_call_depth (1024) preserves every entry.
    var d: usize = 17;
    while (d <= TestEvm.max_call_depth_const) : (d += 1) {
        var addr_bytes: [20]u8 = @splat(0);
        addr_bytes[18] = @intCast(d >> 8);
        addr_bytes[19] = @intCast(d & 0xff);
        try evm.setCallStackAt(d, .{ .caller = .{ .bytes = addr_bytes }, .value = d, .is_static = (d % 3) == 0 });
    }
    try testing.expectEqual(TestEvm.max_call_depth_const + 1 - 16, evm.call_stack_overflow.?.len);
    for (17..TestEvm.max_call_depth_const + 1) |check_d| {
        const entry = evm.callStackAt(check_d).?;
        try testing.expectEqual(@as(u256, check_d), entry.value);
        try testing.expectEqual((check_d % 3) == 0, entry.is_static);
    }
}

test "Flat StoredLog emit, O(1) rollbackLogs, and clearLogs preserve exact state" {
    const testing = std.testing;
    var db = Database.init(testing.allocator);
    defer db.deinit();
    const TestEvm = Evm(.{ .eips = .{ .hardfork = .CANCUN } });
    var evm = try TestEvm.init(
        testing.allocator,
        &db,
        regression_block_info,
        regression_context,
        0,
        regression_sender,
    );
    defer evm.deinit();

    // Fast-path clearLogs on untouched EVM is a no-op.
    evm.clearLogs();
    try testing.expectEqual(@as(usize, 0), evm.logs.capacity);

    try evm.emit_log_unchecked(regression_contract, &.{ 1, 2 }, "alpha");
    try evm.emit_log_unchecked(regression_sender, &.{3}, "beta-two");
    try evm.emit_log_unchecked(regression_contract, &.{}, "gamma");
    try testing.expectEqual(@as(usize, 3), evm.logs.items.len);
    try testing.expectEqual(@as(usize, 3), evm.log_topics.items.len);
    try testing.expectEqual(@as(usize, 5 + 8 + 5), evm.log_data.items.len);

    // Rollback to 3 is a no-op; rollback to 1 truncates topics and data in O(1).
    evm.rollbackLogs(3);
    try testing.expectEqual(@as(usize, 3), evm.logs.items.len);
    evm.rollbackLogs(1);
    try testing.expectEqual(@as(usize, 1), evm.logs.items.len);
    try testing.expectEqual(@as(usize, 2), evm.log_topics.items.len);
    try testing.expectEqual(@as(usize, 5), evm.log_data.items.len);
    const kept = evm.logAt(0);
    try testing.expectEqualSlices(u256, &.{ 1, 2 }, kept.topics);
    try testing.expectEqualSlices(u8, "alpha", kept.data);

    // Re-emitting after rollback reuses flat backing cleanly.
    try evm.emit_log_unchecked(regression_sender, &.{99}, "delta");
    try testing.expectEqual(@as(usize, 2), evm.logs.items.len);
    try testing.expectEqualSlices(u256, &.{99}, evm.logAt(1).topics);
    try testing.expectEqualSlices(u8, "delta", evm.logAt(1).data);

    // Rollback to 0 clears all three buffers.
    evm.rollbackLogs(0);
    try testing.expectEqual(@as(usize, 0), evm.logs.items.len);
    try testing.expectEqual(@as(usize, 0), evm.log_topics.items.len);
    try testing.expectEqual(@as(usize, 0), evm.log_data.items.len);
}

test "TlsStackCache warm_slots reuse invalidates prior journal versions and scrubs on wrap" {
    const testing = std.testing;
    deinitThreadStackCache();
    defer deinitThreadStackCache();

    // First acquire allocates fresh zeroed table with min_journal_ver = 1.
    const first = try TlsStackCache.acquireWarmSlots();
    try testing.expectEqual(@as(u64, 1), first.min_journal_ver);
    for (first.table) |entry| try testing.expectEqual(@as(u64, 0), entry.db_epoch);

    // Populate a slot at journal_ver = 5, release with end_journal_ver = 7.
    first.table[3].db_epoch = 1;
    first.table[3].journal_ver = 5;
    TlsStackCache.releaseWarmSlots(first.table, 1, 7);

    // Re-acquiring returns the same table in O(1) with min_journal_ver = 8 > 5.
    const second = try TlsStackCache.acquireWarmSlots();
    try testing.expectEqual(first.table, second.table);
    try testing.expectEqual(@as(u64, 8), second.min_journal_ver);
    try testing.expect(second.min_journal_ver > second.table[3].journal_ver);

    // Simulate u64 wraparound (end < start) -> release must scrub db_epoch = 0 and reset min_journal_ver = 1.
    TlsStackCache.releaseWarmSlots(second.table, 8, 2);
    const third = try TlsStackCache.acquireWarmSlots();
    try testing.expectEqual(first.table, third.table);
    try testing.expectEqual(@as(u64, 1), third.min_journal_ver);
    for (third.table) |entry| try testing.expectEqual(@as(u64, 0), entry.db_epoch);

    TlsStackCache.releaseWarmSlots(third.table, 1, 1);
    deinitThreadStackCache();
    try testing.expect(TlsStackCache.thread_bucket == null);
}

test "Amsterdam state gas rollback cancels child draws and provisional slot refunds" {
    const Vm = Evm(.{ .eips = .{ .hardfork = .AMSTERDAM } });
    const cost = @import("frame/fork_gas.zig").eip8037_new_slot_state_gas;
    var prng = std.Random.DefaultPrng.init(8037);
    for (0..131) |i| {
        var vm: Vm = undefined;
        vm.state_gas_from_gas_left = 0;
        vm.state_gas_reservoir = switch (i) {
            0 => 0,
            1 => 50_000,
            2 => 150_000,
            else => prng.random().intRangeAtMost(u64, 0, 3 * cost),
        };
        var parent: u64 = 250_000;
        try std.testing.expect(vm.chargeStateGasU64(cost, &parent));
        const before = vm.checkpointStateGas();
        var child: i64 = 20_000;
        vm.refundStateGasSigned(i64, cost, &child);
        var left: u64 = @intCast(child - 17);
        vm.restoreStateGasOnRevert(before, &left, true);
        try std.testing.expectEqual(before, vm.checkpointStateGas());
        try std.testing.expectEqual(@as(u64, 19_983), left);

        // A child that spent the provisional credit cannot return negative gas.
        vm.refundStateGasSigned(i64, cost, &child);
        left = 0;
        vm.restoreStateGasOnRevert(before, &left, true);
        try std.testing.expectEqual(before, vm.checkpointStateGas());
        try std.testing.expectEqual(@as(u64, 0), left);

        inline for (.{ true, false }) |explicit| {
            left = 150_000;
            try std.testing.expect(vm.chargeStateGasU64(cost, &left));
            if (!explicit) left = 0;
            vm.restoreStateGasOnRevert(before, &left, explicit);
            try std.testing.expectEqual(before, vm.checkpointStateGas());
            try std.testing.expectEqual(@as(u64, if (explicit) 150_000 else 0), left);
        }
    }
}

test "Amsterdam state gas rollback agrees across cold and cached CALL and DELEGATECALL" {
    const Vm = Evm(.{ .eips = .{ .hardfork = .AMSTERDAM }, .enable_cold_tier0 = false, .enable_jit = false });
    const allocator = std.testing.allocator;
    const sender = primitives.Address.fromU256(0x1111);
    const parent = primitives.Address.fromU256(0x2222);
    const child = primitives.Address.fromU256(0x3333);
    const cap = @as(u64, 1) << 24;
    const info = BlockInfo{
        .number = 1,
        .timestamp = 1_800_000_000,
        .difficulty = 0,
        .gas_limit = 30_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 1,
        .prev_randao = @splat(0),
    };
    const context = TransactionContext{ .gas_limit = info.gas_limit, .coinbase = info.coinbase, .chain_id = 1 };
    for ([_]bool{ false, true }) |delegate| {
        for ([_]u8{ 0xfd, 0xfe }) |exit| {
            var db = Database.init(allocator);
            defer db.deinit();
            var funded = Account.zero();
            funded.balance = 1_000_000_000;
            try db.set_account(sender.bytes, funded);
            // CALL creates a slot in the child. DELEGATECALL clears a fresh parent slot.
            const call = [_]u8{ 0x5f, 0x5f, 0x5f, 0x5f, 0x5f, 0x61, 0x33, 0x33, 0x62, 7, 0xa1, 0x20, 0xf1, 0x00 };
            const delegated = [_]u8{
                0x60, 1, 0x5f, 0x55, 0x5f, 0x5f, 0x5f, 0x5f, 0x61, 0x33, 0x33, 0x62, 7, 0xa1, 0x20, 0xf4, 0x00,
            };
            var contract = Account.zero();
            contract.code_hash = try db.set_code(if (delegate) &delegated else &call);
            try db.set_account(parent.bytes, contract);
            contract.code_hash = try db.set_code(&.{ 0x60, @intFromBool(!delegate), 0x5f, 0x55, 0x5f, 0x5f, exit });
            try db.set_account(child.bytes, contract);
            var vm = try Vm.init(allocator, &db, info, context, 1, sender);
            defer vm.deinit();
            var cold: ?u64 = null;
            for ([_]u64{ 150_000, 150_000, 0, 50_000 }, 0..) |budget, nonce| {
                if (delegate) try db.set_storage(parent.bytes, 0, 0);
                const before = try db.get_balance(sender.bytes);
                var result = try @import("tx_runner.zig").executeTx(Vm, allocator, &vm, .{
                    .from = sender,
                    .to = parent,
                    .nonce = nonce,
                    .gas_limit = cap + budget,
                    .gas_price = 1,
                });
                defer result.deinit(allocator);
                try std.testing.expect(result.success);
                try std.testing.expectEqual(@as(u256, 0), try db.get_storage(child.bytes, 0));
                try std.testing.expectEqual(@as(u256, @intFromBool(delegate)), try db.get_storage(parent.bytes, 0));
                try std.testing.expectEqual(before - result.gas_used, try db.get_balance(sender.bytes));
                if (exit == 0xfe) {
                    try std.testing.expect(result.gas_used > 500_000);
                } else if (delegate) {
                    try std.testing.expect(result.gas_used > 100_000);
                } else {
                    try std.testing.expect(result.gas_used < 100_000);
                }
                if (cold) |expected| try std.testing.expectEqual(expected, result.gas_used) else cold = result.gas_used;
            }
        }
    }
}

test "Wave 10 zero-alloc precompiles 0x06..0x09 match precompiles.execute on valid, padded, invalid, and OOG inputs" {
    const Vm = Evm(.{ .eips = .{ .hardfork = .OSAKA }, .enable_jit = false, .track_state_dump = false });
    const allocator = std.testing.allocator;
    const sender = primitives.Address.fromU256(0x1111);
    const info = BlockInfo{
        .number = 1,
        .timestamp = 1_800_000_000,
        .difficulty = 0,
        .gas_limit = 30_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 0,
        .prev_randao = @splat(0),
    };
    const context = TransactionContext{ .gas_limit = info.gas_limit, .coinbase = info.coinbase, .chain_id = 1 };
    var db = Database.init(allocator);
    defer db.deinit();
    var vm = try Vm.init(allocator, &db, info, context, 0, sender);
    defer vm.deinit();

    // Valid G1 generator (1, 2) for BN254 add/mul + empty/single-zero pair for pairing + valid/invalid blake2f
    var g1_add_in: [128]u8 = @splat(0);
    g1_add_in[31] = 1;
    g1_add_in[63] = 2;
    g1_add_in[95] = 1;
    g1_add_in[127] = 2;
    var g1_bad_in: [128]u8 = @splat(0);
    g1_bad_in[31] = 1;
    g1_bad_in[63] = 3; // (1, 3) is NOT on y^2 = x^3 + 3

    var g1_mul_in: [96]u8 = @splat(0);
    g1_mul_in[31] = 1;
    g1_mul_in[63] = 2;
    g1_mul_in[95] = 7;

    var pair_zero: [192]u8 = @splat(0);
    var pair_bad_len: [191]u8 = @splat(0);

    var blake_ok: [213]u8 = @splat(0);
    std.mem.writeInt(u32, blake_ok[0..4], 12, .big);
    blake_ok[212] = 1;
    var blake_bad_flag: [213]u8 = blake_ok;
    blake_bad_flag[212] = 2; // invalid final flag

    const Case = struct { addr: primitives.Address, input: []const u8, gas: u64 };
    const cases = [_]Case{
        .{ .addr = precompiles.ECADD_ADDRESS, .input = &g1_add_in, .gas = 150 },
        .{ .addr = precompiles.ECADD_ADDRESS, .input = g1_add_in[0..64], .gas = 150 }, // short padded
        .{ .addr = precompiles.ECADD_ADDRESS, .input = &g1_add_in, .gas = 149 }, // OOG
        .{ .addr = precompiles.ECADD_ADDRESS, .input = &g1_bad_in, .gas = 1000 }, // invalid point
        .{ .addr = precompiles.ECMUL_ADDRESS, .input = &g1_mul_in, .gas = 6000 },
        .{ .addr = precompiles.ECMUL_ADDRESS, .input = g1_mul_in[0..64], .gas = 6000 }, // short padded (scalar=0)
        .{ .addr = precompiles.ECMUL_ADDRESS, .input = &g1_mul_in, .gas = 5999 }, // OOG
        .{ .addr = precompiles.ECMUL_ADDRESS, .input = g1_bad_in[0..96], .gas = 10000 }, // invalid point
        .{ .addr = precompiles.ECPAIRING_ADDRESS, .input = &.{}, .gas = 45000 },
        .{ .addr = precompiles.ECPAIRING_ADDRESS, .input = &pair_zero, .gas = 79000 },
        .{ .addr = precompiles.ECPAIRING_ADDRESS, .input = &pair_zero, .gas = 78999 }, // OOG
        .{ .addr = precompiles.ECPAIRING_ADDRESS, .input = &pair_bad_len, .gas = 100000 }, // bad len
        .{ .addr = precompiles.BLAKE2F_ADDRESS, .input = &blake_ok, .gas = 12 },
        .{ .addr = precompiles.BLAKE2F_ADDRESS, .input = &blake_ok, .gas = 11 }, // OOG
        .{ .addr = precompiles.BLAKE2F_ADDRESS, .input = &blake_bad_flag, .gas = 100 }, // invalid flag
        .{ .addr = precompiles.BLAKE2F_ADDRESS, .input = blake_ok[0..212], .gas = 100 }, // bad len
    };

    for (cases) |c| {
        try std.testing.expect(vm.isFastBuiltinPrecompile(c.addr));
        var out_fast: [64]u8 = @splat(0xCC);
        const fast = vm.executeFastBuiltinPrecompile(c.addr, c.input, c.gas, &out_fast);
        var fast_ret_copy: [64]u8 = undefined;
        const fast_ret_slice = vm.return_data orelse &.{};
        @memcpy(fast_ret_copy[0..fast_ret_slice.len], fast_ret_slice);
        const top = try vm.executePrecompileInlineInner(c.addr, c.input, c.gas, true, 0);
        if (precompiles.execute(allocator, c.addr, c.input, c.gas, .OSAKA)) |ref| {
            defer ref.deinit(allocator);
            try std.testing.expect(fast.success);
            try std.testing.expect(top.success);
            try std.testing.expectEqual(c.gas - ref.gas_used, fast.gas_left);
            try std.testing.expectEqual(c.gas - ref.gas_used, top.gas_left);
            try std.testing.expectEqualSlices(u8, ref.output, fast_ret_copy[0..fast_ret_slice.len]);
            try std.testing.expectEqualSlices(u8, ref.output, out_fast[0..ref.output.len]);
            try std.testing.expectEqualSlices(u8, ref.output, top.output);
        } else |_| {
            try std.testing.expect(!fast.success);
            try std.testing.expect(!top.success);
            try std.testing.expectEqual(@as(u64, 0), fast.gas_left);
            try std.testing.expectEqual(@as(u64, 0), top.gas_left);
            try std.testing.expectEqual(@as(usize, 0), fast_ret_slice.len);
        }
    }
}
