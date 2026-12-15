//! Standard EVMC ABI v12 shared library implementation for Guillotine.
//!
//! Exports `evmc_create_guillotine()`, allowing any EVMC-compatible Ethereum client
//! or test runner (Erigon, Nethermind, Silkworm, Besu, evmc-vmtester) to load
//! `libguillotine_evmc` dynamically and execute EVM bytecode through Guillotine's
//! `preserve_none` tailcall dispatch engine.

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const crypto = @import("crypto");
const types = @import("evmc_types.zig");
const code_digest = @import("evmc_code_digest.zig");

pub const guillotine_embedded = true;
pub const CodeDigestCache = code_digest.CodeDigestCache;

pub const EVMC_ABI_VERSION = types.EVMC_ABI_VERSION;
pub const EVMC_CAPABILITY_EVM1 = types.EVMC_CAPABILITY_EVM1;
pub const EVMC_STATIC = types.EVMC_STATIC;
pub const EvmcBytes32 = types.EvmcBytes32;
pub const EvmcAddress = types.EvmcAddress;
pub const EvmcCallKind = types.EvmcCallKind;
pub const EvmcStatusCode = types.EvmcStatusCode;
pub const EvmcRevision = types.EvmcRevision;
pub const EvmcSetOptionResult = types.EvmcSetOptionResult;
pub const EvmcStorageStatus = types.EvmcStorageStatus;
pub const EvmcAccessStatus = types.EvmcAccessStatus;
pub const EvmcMessage = types.EvmcMessage;
pub const EvmcTxContext = types.EvmcTxContext;
pub const EvmcHostContext = types.EvmcHostContext;
pub const EvmcReleaseResultFn = types.EvmcReleaseResultFn;
pub const EvmcResult = types.EvmcResult;
pub const EvmcHostInterface = types.EvmcHostInterface;
pub const EvmcVm = types.EvmcVm;

/// Each EVMC message gets fresh host-backed execution state. A VM instance can
/// retain one bounded dispatch cache, exact-byte code digest cache, and bounded
/// reusable frame scratch pool for a particular hardfork and fusion mode.
const cold_tier0 = true;
const jit_supported = MessageVm(.OSAKA, true).JitBridge.supported;

const zero_code_hash: [32]u8 = @splat(0);
const empty_code_hash = [32]u8{
    0xc5, 0xd2, 0x46, 0x01, 0x86, 0xf7, 0x23, 0x3c,
    0x92, 0x7e, 0x7d, 0xb2, 0xdc, 0xc7, 0x03, 0xc0,
    0xe5, 0x00, 0xb6, 0x53, 0xca, 0x82, 0x27, 0x3b,
    0x7b, 0xfa, 0xd8, 0x04, 0x5d, 0x85, 0xa4, 0x70,
};

threadlocal var active_owner: ?*GuillotineEvmcInstance = null;

fn fullDigest(code: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    crypto.keccak_fast.keccak256Bytes(code, &out);
    return out;
}

inline fn isSentinelHash(hash: [32]u8) bool {
    const w0 = std.mem.readInt(u64, hash[0..8], .little);
    const w1 = std.mem.readInt(u64, hash[8..16], .little);
    const w2 = std.mem.readInt(u64, hash[16..24], .little);
    const w3 = std.mem.readInt(u64, hash[24..32], .little);
    if ((w0 | w1 | w2 | w3) == 0) return true;
    const e0 = comptime std.mem.readInt(u64, empty_code_hash[0..8], .little);
    const e1 = comptime std.mem.readInt(u64, empty_code_hash[8..16], .little);
    const e2 = comptime std.mem.readInt(u64, empty_code_hash[16..24], .little);
    const e3 = comptime std.mem.readInt(u64, empty_code_hash[24..32], .little);
    return ((w0 ^ e0) | (w1 ^ e1) | (w2 ^ e2) | (w3 ^ e3)) == 0;
}

fn SavedState(comptime Vm: type) type {
    return struct {
        const Self = @This();
        const max_pooled_scratch: usize = 8;

        pub const FrameScratch = struct {
            next: ?*FrameScratch = null,
            db: EvmcHostDb,
            vm: Vm,
            roots: [2]struct {
                words: [Vm.Frame.Stack.buffer_len]Vm.Frame.WordType align(64),
            },
        };

        dispatch: Vm.DispatchCache,
        digests: CodeDigestCache,
        jit_bridge: Vm.JitBridge = .{},
        scratch_free: ?*FrameScratch = null,
        scratch_pooled: usize = 0,

        fn initInPlace(self: *Self) void {
            self.dispatch.initInPlace(c_alloc);
            self.digests = CodeDigestCache.init(c_alloc);
            self.jit_bridge = .{};
            self.scratch_free = null;
            self.scratch_pooled = 0;
        }

        fn createScratch() !*FrameScratch {
            const node = try c_alloc.create(FrameScratch);
            errdefer c_alloc.destroy(node);
            node.next = null;
            node.db = EvmcHostDb.init(c_alloc, null, null);
            errdefer node.db.deinit();
            const empty_tx = evm.TransactionContext{
                .gas_limit = 0,
                .coinbase = primitives.ZERO_ADDRESS,
                .chain_id = 1,
            };
            try node.vm.initInPlace(c_alloc, &node.db, evm.BlockInfo.init(), empty_tx, 0, primitives.ZERO_ADDRESS);
            node.vm.frame_stacks.roots = .{ &node.roots[0].words, &node.roots[1].words };
            return node;
        }

        fn destroyScratch(node: *FrameScratch) void {
            node.vm.deinit();
            node.db.deinit();
            c_alloc.destroy(node);
        }

        fn deinit(self: *Self) void {
            while (self.scratch_free) |node| {
                self.scratch_free = node.next;
                destroyScratch(node);
            }
            self.scratch_pooled = 0;
            self.jit_bridge.deinit();
            self.digests.deinit();
            self.dispatch.deinit();
        }

        fn takeScratch(self: *Self) !*FrameScratch {
            if (self.scratch_free) |node| {
                self.scratch_free = node.next;
                self.scratch_pooled -= 1;
                node.next = null;
                return node;
            }
            return createScratch();
        }

        fn returnScratch(self: *Self, node: *FrameScratch) void {
            if (self.scratch_pooled < max_pooled_scratch) {
                node.next = self.scratch_free;
                self.scratch_free = node;
                self.scratch_pooled += 1;
                return;
            }
            destroyScratch(node);
        }
    };
}

const GuillotineEvmcInstance = struct {
    vm: EvmcVm,
    enable_fusion: bool = true,
    enable_jit: bool = false,
    verify_code_hash: bool = false,
    lock: std.atomic.Mutex = .unlocked,
    cache: ?Cache = null,

    const Cache = struct {
        fork: evm.Hardfork,
        fusion: bool,
        data: *anyopaque,
        destroy: *const fn (*anyopaque) void,
    };

    fn cachedState(
        self: *GuillotineEvmcInstance,
        comptime Vm: type,
        comptime fork: evm.Hardfork,
        comptime fusion: bool,
    ) ?*SavedState(Vm) {
        const cached = self.cache orelse return null;
        if (cached.fork != fork or cached.fusion != fusion) return null;
        return @ptrCast(@alignCast(cached.data));
    }

    fn acquire(
        self: *GuillotineEvmcInstance,
        comptime Vm: type,
        comptime fork: evm.Hardfork,
        comptime fusion: bool,
    ) !*SavedState(Vm) {
        if (self.cachedState(Vm, fork, fusion)) |existing| return existing;
        if (self.cache) |cached| {
            cached.destroy(cached.data);
            self.cache = null;
        }
        const Saved = SavedState(Vm);
        const saved = try c_alloc.create(Saved);
        saved.initInPlace();
        self.cache = .{ .fork = fork, .fusion = fusion, .data = saved, .destroy = struct {
            fn destroy(data: *anyopaque) void {
                const state: *Saved = @ptrCast(@alignCast(data));
                state.deinit();
                c_alloc.destroy(state);
            }
        }.destroy };
        return saved;
    }
};

const host_db = @import("evmc_host_db.zig");
pub const EvmcHostDb = host_db.EvmcHostDb;
pub const bytes32ToU256 = host_db.bytes32ToU256;
pub const u256ToBytes32 = host_db.u256ToBytes32;

const c_alloc = std.heap.c_allocator;

/// Lock-free static pool of 256 × 64-byte output slots for common small EVMC returns
/// (uint256, bool, address, pair). Avoids malloc/free on hot frames while remaining
/// thread-safe across arbitrary release threads and safe after `vm->destroy`.
const SmallOutputPool = struct {
    const slot_size: usize = 64;
    const lane_bits: usize = 64;
    const num_lanes: usize = 4;
    const num_slots: usize = num_lanes * lane_bits;
    const all_free: u64 = std.math.maxInt(u64);

    var slots: [num_slots][slot_size]u8 align(64) = @splat(@splat(0));
    var free_masks: [num_lanes]std.atomic.Value(u64) = .{
        .init(all_free),
        .init(all_free),
        .init(all_free),
        .init(all_free),
    };

    fn copySmall(src: []const u8) ?[]const u8 {
        if (src.len == 0 or src.len > slot_size) return null;
        for (0..num_lanes) |lane| {
            var mask = free_masks[lane].load(.monotonic);
            while (mask != 0) {
                const bit_idx: u6 = @intCast(@ctz(mask));
                const bit: u64 = @as(u64, 1) << bit_idx;
                if (free_masks[lane].cmpxchgWeak(mask, mask & ~bit, .acquire, .monotonic)) |actual| {
                    mask = actual;
                } else {
                    const slot_idx = lane * lane_bits + bit_idx;
                    const dst = slots[slot_idx][0..src.len];
                    @memcpy(dst, src);
                    return dst;
                }
            }
        }
        return null;
    }

    fn release(res: *const EvmcResult) callconv(.c) void {
        const ptr = res.output_data orelse return;
        const base = @intFromPtr(&slots[0]);
        const addr = @intFromPtr(ptr);
        const total_bytes = num_slots * slot_size;
        if (addr < base or addr >= base + total_bytes) {
            evm.invariant.assert(false, "SmallOutputPool.release: pointer outside pool");
            return;
        }
        const offset = addr - base;
        if ((offset & (slot_size - 1)) != 0) {
            evm.invariant.assert(false, "SmallOutputPool.release: misaligned slot pointer");
            return;
        }
        const slot_idx = offset / slot_size;
        const lane = slot_idx / lane_bits;
        const bit: u64 = @as(u64, 1) << @as(u6, @intCast(slot_idx % lane_bits));
        const prev = free_masks[lane].fetchOr(bit, .release);
        evm.invariant.assert((prev & bit) == 0, "SmallOutputPool.release: double free");
    }
};

fn releaseOutput(res: *const EvmcResult) callconv(.c) void {
    if (res.output_data) |ptr| {
        if (res.output_size > 0) c_alloc.free(ptr[0..res.output_size]);
    }
}

// EVMC v12 permits gas_left only for SUCCESS and REVERT. Rejected
// messages, including unsupported revisions, are failures at this boundary.
fn failedResult(status: EvmcStatusCode) EvmcResult {
    return .{
        .status_code = status,
        .gas_left = 0,
        .gas_refund = 0,
        .output_data = null,
        .output_size = 0,
        .release = null,
        .create_address = .{ .bytes = @splat(0) },
    };
}

fn statusFromCallResult(call_res: anytype) EvmcStatusCode {
    if (call_res.success) return .success;
    if (call_res.reverted) return .revert;
    return switch (call_res.halt_reason) {
        .out_of_gas => .out_of_gas,
        .invalid_instruction => .invalid_instruction,
        .undefined_instruction => .undefined_instruction,
        .bad_jump_destination => .bad_jump_destination,
        .stack_underflow => .stack_underflow,
        .stack_overflow => .stack_overflow,
        .static_mode_violation => .static_mode_violation,
        .invalid_memory_access => .invalid_memory_access,
        .out_of_memory => .out_of_memory,
        .none, .failure => .failure,
    };
}

fn finalizeCreateCode(comptime hardfork: evm.Hardfork, call_res: anytype) ?EvmcStatusCode {
    const out = call_res.output;
    if (comptime hardfork.isAtLeast(.LONDON)) {
        if (out.len > 0 and out[0] == 0xEF) return .contract_validation_failure;
    }
    if (comptime hardfork.isAtLeast(.SPURIOUS_DRAGON)) {
        const eip170_max_code_size: usize = 24_576;
        if (out.len > eip170_max_code_size) return .out_of_gas;
    }
    const deposit_gas: u64 = @as(u64, out.len) *| primitives.GasConstants.CreateDataGas;
    if (deposit_gas > call_res.gas_left) {
        if (comptime hardfork.isAtLeast(.HOMESTEAD)) return .out_of_gas;
        call_res.output = &.{};
        return null;
    }
    call_res.gas_left -= deposit_gas;
    return null;
}

fn packEvmcResult(
    call_res: anytype,
    gas_refund: i64,
    status_override: ?EvmcStatusCode,
    out_dup: ?[]const u8,
    out_release: ?EvmcReleaseResultFn,
) EvmcResult {
    evm.invariant.assert(call_res.gas_left <= @as(u64, std.math.maxInt(i64)), "packEvmcResult: gas_left overflows i64");
    const status = status_override orelse statusFromCallResult(call_res);
    const out_ptr: ?[*]const u8 = if (out_dup) |buf| buf.ptr else null;
    const out_len: usize = if (out_dup) |buf| buf.len else 0;
    return EvmcResult{
        .status_code = status,
        .gas_left = if (status == .success or status == .revert) @intCast(call_res.gas_left) else 0,
        .gas_refund = if (status == .success) gas_refund else 0,
        .output_data = out_ptr,
        .output_size = out_len,
        .release = if (out_ptr != null) out_release else null,
        .create_address = if (call_res.created_address) |ca| .{ .bytes = ca.bytes } else .{ .bytes = @splat(0) },
    };
}

fn MessageVm(comptime hardfork: evm.Hardfork, comptime enable_fusion: bool) type {
    return evm.Evm(.{
        .eips = .{ .hardfork = hardfork },
        .enable_fusion = enable_fusion,
        .enable_cold_tier0 = cold_tier0,
        .enable_jit = true,
        .borrow_jit_bridge = true,
        .track_state_dump = false,
        .arena_capacity_limit = 256 * 1024,
        .DatabaseType = EvmcHostDb,
        .borrow_dispatch_cache = true,
        .enable_beacon_roots = false,
        .enable_historical_block_hashes = false,
    });
}

fn selectJitBridge(comptime Bridge: type, enabled: bool, supported: bool, bridge: ?*Bridge) ?*Bridge {
    if (!enabled or !supported) return null;
    return bridge;
}

const DigestResolution = union(enum) {
    ok: struct {
        hash: [32]u8,
        padded: ?[:0]const u8 = null,
    },
    mismatch,
};

fn validateMessage(msg: *const EvmcMessage, code_ptr: ?[*]const u8, code_size: usize) ?EvmcResult {
    if (msg.gas < 0) return failedResult(.out_of_gas);
    if (msg.depth < 0) return failedResult(.rejected);
    if (msg.depth > 1024) return failedResult(.call_depth_exceeded);
    if (code_ptr == null and code_size > 0) return failedResult(.rejected);
    if (msg.input_data == null and msg.input_size > 0) return failedResult(.rejected);
    switch (msg.kind) {
        .call, .delegatecall, .callcode, .create, .create2 => {},
        else => return failedResult(.rejected),
    }
    const is_create = msg.kind == .create or msg.kind == .create2;
    if (is_create and (msg.flags & EVMC_STATIC) != 0) return failedResult(.static_mode_violation);
    return null;
}

fn resolveCodeHash(
    code_slice: []const u8,
    supplied_hash: ?[32]u8,
    verify_supplied: bool,
    digests: ?*CodeDigestCache,
) DigestResolution {
    if (supplied_hash) |hash| {
        if (!isSentinelHash(hash)) {
            if (verify_supplied) {
                const actual = fullDigest(code_slice);
                if (!std.mem.eql(u8, &actual, &hash)) return .mismatch;
            }
            return .{ .ok = .{ .hash = hash } };
        }
    }
    if (digests) |cache| {
        const resolved = cache.resolve(code_slice, fullDigest);
        return .{ .ok = .{ .hash = resolved.digest, .padded = resolved.padded } };
    }
    return .{ .ok = .{ .hash = fullDigest(code_slice) } };
}

fn prepareStatelessCode(
    db: *EvmcHostDb,
    msg: *const EvmcMessage,
    code_slice: []const u8,
    hash: [32]u8,
    padded: ?[:0]const u8,
) EvmcHostDb.Error!struct { bytes: []const u8, has_sentinel: bool } {
    const exec_bytes: []const u8 = if (padded) |cached_padded| blk: {
        try db.set_code_borrowed_hashed(hash, cached_padded);
        break :blk cached_padded;
    } else try db.set_code_hashed(hash, code_slice);

    const target_addr = if (msg.kind == .delegatecall or msg.kind == .callcode) msg.code_address else msg.recipient;
    const existing = try db.get_account(target_addr.bytes);
    var acc = existing orelse evm.Account.zero();
    acc.code_hash = hash;
    try db.set_account(target_addr.bytes, acc);
    return .{ .bytes = exec_bytes, .has_sentinel = true };
}

fn finishExecution(
    comptime hardfork: evm.Hardfork,
    db: *EvmcHostDb,
    vm_host_failure: ?anyerror,
    vm_gas_refund: u64,
    is_create: bool,
    call_res_in: anytype,
) EvmcResult {
    var call_res = call_res_in;
    if (vm_host_failure != null or db.failure != null) {
        db.rollbackAllHostWrites();
        const vm_oom = if (vm_host_failure) |err| err == error.OutOfMemory else false;
        const db_oom = if (db.failure) |err| err == error.OutOfMemory else false;
        return failedResult(if (vm_oom or db_oom) .out_of_memory else .internal_error);
    }
    if (is_create and call_res.success) {
        if (finalizeCreateCode(hardfork, &call_res)) |create_err| {
            db.rollbackAllHostWrites();
            return failedResult(create_err);
        }
    }
    var out_dup: ?[]const u8 = null;
    var out_release: ?EvmcReleaseResultFn = null;
    if (call_res.output.len > 0) {
        if (SmallOutputPool.copySmall(call_res.output)) |pooled| {
            out_dup = pooled;
            out_release = SmallOutputPool.release;
        } else {
            out_dup = c_alloc.dupe(u8, call_res.output) catch {
                db.rollbackAllHostWrites();
                return failedResult(.out_of_memory);
            };
            out_release = releaseOutput;
        }
    }

    if (call_res.success) {
        db.flushToHost();
    } else {
        db.rollbackAllHostWrites();
    }
    const total_refund: i64 = db.host_refund +| @as(i64, @intCast(vm_gas_refund));
    return packEvmcResult(call_res, total_refund, null, out_dup, out_release);
}

noinline fn executeForFork(
    comptime hardfork: evm.Hardfork,
    comptime enable_fusion: bool,
    inst: *GuillotineEvmcInstance,
    host: ?*const EvmcHostInterface,
    ctx: ?*EvmcHostContext,
    msg: *const EvmcMessage,
    code_ptr: ?[*]const u8,
    code_size: usize,
    supplied_hash: ?[32]u8,
) EvmcResult {
    if (validateMessage(msg, code_ptr, code_size)) |rejected| return rejected;

    const EvmType = MessageVm(hardfork, enable_fusion);
    const Saved = SavedState(EvmType);
    const code_slice: []const u8 = if (code_ptr) |p| p[0..code_size] else &.{};
    const input_slice: []const u8 = if (msg.input_data) |p| p[0..msg.input_size] else &.{};
    const is_create = msg.kind == .create or msg.kind == .create2;
    const is_static = (msg.flags & EVMC_STATIC) != 0;

    // Acquire instance lock for top-level execution; allow same-thread synchronous
    // host reentry to reuse the active `(fork, fusion)` cache while contending
    // threads or cross-fork/fusion nested calls isolate cleanly.
    const locked = inst.lock.tryLock();
    defer if (locked) inst.lock.unlock();
    const prior_owner = active_owner;
    if (locked) active_owner = inst;
    defer if (locked) {
        active_owner = prior_owner;
    };

    const saved_opt: ?*Saved = if (locked)
        (inst.acquire(EvmType, hardfork, enable_fusion) catch return failedResult(.out_of_memory))
    else if (active_owner == inst)
        inst.cachedState(EvmType, hardfork, enable_fusion)
    else
        null;

    const scratch = if (saved_opt) |saved|
        (saved.takeScratch() catch return failedResult(.out_of_memory))
    else
        (Saved.createScratch() catch return failedResult(.out_of_memory));
    defer {
        scratch.db.reset(null, null);
        scratch.vm.borrowed_dispatch = null;
        scratch.vm.borrowed_jit = null;
        scratch.vm.context.blob_versioned_hashes = &.{};
        scratch.vm.context.is_blob_transaction = false;
        scratch.vm.resetForEvmcReuse();
        if (saved_opt) |saved| saved.returnScratch(scratch) else Saved.destroyScratch(scratch);
    }
    scratch.db.attachHost(host, ctx);

    var code_hash: ?[32]u8 = null;
    var exec_bytes: []const u8 = code_slice;
    var has_sentinel = false;
    if (code_slice.len > 0 and !is_create) {
        const verify_hash = @atomicLoad(bool, &inst.verify_code_hash, .monotonic);
        const digests = if (saved_opt) |saved| &saved.digests else null;
        const resolved = switch (resolveCodeHash(code_slice, supplied_hash, verify_hash, digests)) {
            .ok => |ok| ok,
            .mismatch => return failedResult(.rejected),
        };
        code_hash = resolved.hash;
        if (host == null) {
            const prepared = prepareStatelessCode(&scratch.db, msg, code_slice, resolved.hash, resolved.padded) catch {
                return failedResult(.out_of_memory);
            };
            exec_bytes = prepared.bytes;
            has_sentinel = prepared.has_sentinel;
        }
    }

    const vm = &scratch.vm;
    const msg_gas: u64 = @intCast(msg.gas);
    vm.configureForEvmcMessage(msg_gas, .{ .bytes = msg.sender.bytes }, host != null);
    if (saved_opt) |saved| {
        vm.borrowed_dispatch = &saved.dispatch;
        vm.borrowed_jit = selectJitBridge(
            EvmType.JitBridge,
            @atomicLoad(bool, &inst.enable_jit, .monotonic),
            jit_supported,
            &saved.jit_bridge,
        );
    }

    const call_res = vm.executePreFundedCode(
        .{ .bytes = exec_bytes, .hash = code_hash, .has_sentinel = has_sentinel },
        if (is_create) &.{} else input_slice,
        msg_gas,
        primitives.Address{ .bytes = msg.recipient.bytes },
        primitives.Address{ .bytes = msg.sender.bytes },
        bytes32ToU256(msg.value),
        is_static,
        @intCast(msg.depth),
    );
    return finishExecution(hardfork, &scratch.db, vm.host_failure, vm.gas_refund_counter, is_create, call_res);
}

fn dispatchRevision(
    comptime enable_fusion: bool,
    inst: *GuillotineEvmcInstance,
    host: ?*const EvmcHostInterface,
    ctx: ?*EvmcHostContext,
    rev: EvmcRevision,
    msg: *const EvmcMessage,
    code: ?[*]const u8,
    code_size: usize,
    supplied_hash: ?[32]u8,
) EvmcResult {
    return switch (rev) {
        .frontier => executeForFork(.FRONTIER, enable_fusion, inst, host, ctx, msg, code, code_size, supplied_hash),
        .homestead => executeForFork(.HOMESTEAD, enable_fusion, inst, host, ctx, msg, code, code_size, supplied_hash),
        .tangerine_whistle => executeForFork(.TANGERINE_WHISTLE, enable_fusion, inst, host, ctx, msg, code, code_size, supplied_hash),
        .spurious_dragon => executeForFork(.SPURIOUS_DRAGON, enable_fusion, inst, host, ctx, msg, code, code_size, supplied_hash),
        .byzantium => executeForFork(.BYZANTIUM, enable_fusion, inst, host, ctx, msg, code, code_size, supplied_hash),
        .constantinople => executeForFork(.CONSTANTINOPLE, enable_fusion, inst, host, ctx, msg, code, code_size, supplied_hash),
        .petersburg => executeForFork(.PETERSBURG, enable_fusion, inst, host, ctx, msg, code, code_size, supplied_hash),
        .istanbul => executeForFork(.ISTANBUL, enable_fusion, inst, host, ctx, msg, code, code_size, supplied_hash),
        .berlin => executeForFork(.BERLIN, enable_fusion, inst, host, ctx, msg, code, code_size, supplied_hash),
        .london => executeForFork(.LONDON, enable_fusion, inst, host, ctx, msg, code, code_size, supplied_hash),
        .paris => executeForFork(.MERGE, enable_fusion, inst, host, ctx, msg, code, code_size, supplied_hash),
        .shanghai => executeForFork(.SHANGHAI, enable_fusion, inst, host, ctx, msg, code, code_size, supplied_hash),
        .cancun => executeForFork(.CANCUN, enable_fusion, inst, host, ctx, msg, code, code_size, supplied_hash),
        .prague => executeForFork(.PRAGUE, enable_fusion, inst, host, ctx, msg, code, code_size, supplied_hash),
        .osaka => executeForFork(.OSAKA, enable_fusion, inst, host, ctx, msg, code, code_size, supplied_hash),
        _ => failedResult(.rejected),
    };
}

fn evmcDestroy(vm_ptr: *EvmcVm) callconv(.c) void {
    const inst: *GuillotineEvmcInstance = @fieldParentPtr("vm", vm_ptr);
    while (!inst.lock.tryLock()) std.atomic.spinLoopHint();
    if (inst.cache) |cache| {
        cache.destroy(cache.data);
        inst.cache = null;
    }
    inst.lock.unlock();
    c_alloc.destroy(inst);
}

fn evmcGetCapabilities(_: *EvmcVm) callconv(.c) u32 {
    return EVMC_CAPABILITY_EVM1;
}

fn evmcSetOption(vm_ptr: *EvmcVm, name_z: [*:0]const u8, value_z: ?[*:0]const u8) callconv(.c) EvmcSetOptionResult {
    const inst: *GuillotineEvmcInstance = @fieldParentPtr("vm", vm_ptr);
    const name = std.mem.span(name_z);
    // EVMC vmtester supplies null for an omitted option value.
    const value = if (value_z) |v| std.mem.span(v) else "";
    if (std.mem.eql(u8, name, "fusion")) {
        @atomicStore(bool, &inst.enable_fusion, parseSwitch(value) orelse return .invalid_value, .monotonic);
        return .success;
    }
    if (std.mem.eql(u8, name, "verify_code_hash")) {
        @atomicStore(bool, &inst.verify_code_hash, parseSwitch(value) orelse return .invalid_value, .monotonic);
        return .success;
    }
    if (std.mem.eql(u8, name, "jit")) {
        const wanted = parseSwitch(value) orelse return .invalid_value;
        if (wanted and !jit_supported) return .invalid_value;
        @atomicStore(bool, &inst.enable_jit, wanted, .monotonic);
        return .success;
    }
    // Tier 0 is always on; accept its fixed value so hosts can assert their setup.
    if (std.mem.eql(u8, name, "cold_tier0")) return fixedSwitch(value, cold_tier0);
    return .invalid_name;
}

/// Result of setting an option whose value is `fixed` in this library.
fn fixedSwitch(value: []const u8, fixed: bool) EvmcSetOptionResult {
    const wanted = parseSwitch(value) orelse return .invalid_value;
    return if (wanted == fixed) .success else .invalid_value;
}

/// "1" or "true" is on, "0" or "false" is off, anything else is invalid.
fn parseSwitch(value: []const u8) ?bool {
    if (std.mem.eql(u8, value, "1") or std.mem.eql(u8, value, "true")) return true;
    if (std.mem.eql(u8, value, "0") or std.mem.eql(u8, value, "false")) return false;
    return null;
}

fn executeWithOptionalHash(
    inst: *GuillotineEvmcInstance,
    host: ?*const EvmcHostInterface,
    ctx: ?*EvmcHostContext,
    rev: EvmcRevision,
    msg: *const EvmcMessage,
    code: ?[*]const u8,
    code_size: usize,
    supplied_hash: ?[32]u8,
) EvmcResult {
    if (@atomicLoad(bool, &inst.enable_fusion, .monotonic)) {
        return dispatchRevision(true, inst, host, ctx, rev, msg, code, code_size, supplied_hash);
    }
    return dispatchRevision(false, inst, host, ctx, rev, msg, code, code_size, supplied_hash);
}

fn evmcExecute(
    vm_ptr: *EvmcVm,
    host: ?*const EvmcHostInterface,
    ctx: ?*EvmcHostContext,
    rev: EvmcRevision,
    msg: *const EvmcMessage,
    code: ?[*]const u8,
    code_size: usize,
) callconv(.c) EvmcResult {
    const inst: *GuillotineEvmcInstance = @fieldParentPtr("vm", vm_ptr);
    return executeWithOptionalHash(inst, host, ctx, rev, msg, code, code_size, null);
}

/// Execute an EVMC v12 message using a caller-verified canonical Keccak-256 digest
/// of `code[0..code_size]`. See `sdks/c/include/evmc_guillotine.h` for preconditions.
pub export fn guillotine_evmc_execute_with_code_hash(
    vm_ptr: ?*EvmcVm,
    host: ?*const EvmcHostInterface,
    ctx: ?*EvmcHostContext,
    rev: EvmcRevision,
    msg: ?*const EvmcMessage,
    code: ?[*]const u8,
    code_size: usize,
    code_hash: ?*const EvmcBytes32,
) callconv(.c) EvmcResult {
    const vm = vm_ptr orelse return failedResult(.rejected);
    const message = msg orelse return failedResult(.rejected);
    if (vm.execute != evmcExecute) return failedResult(.rejected);
    const inst: *GuillotineEvmcInstance = @fieldParentPtr("vm", vm);
    const supplied: ?[32]u8 = if (code_hash) |h| h.bytes else null;
    return executeWithOptionalHash(inst, host, ctx, rev, message, code, code_size, supplied);
}

/// EVMC loaders derive this symbol from the installed libguillotine_evmc filename.
pub export fn evmc_create_guillotine_evmc() callconv(.c) ?*EvmcVm {
    return evmc_create_guillotine();
}

/// Factory for clients linking Guillotine directly.
pub export fn evmc_create_guillotine() callconv(.c) ?*EvmcVm {
    const inst = c_alloc.create(GuillotineEvmcInstance) catch return null;
    inst.* = .{
        .vm = .{
            .abi_version = EVMC_ABI_VERSION,
            .name = "guillotine",
            .version = "0.1.1",
            .destroy = evmcDestroy,
            .execute = evmcExecute,
            .get_capabilities = evmcGetCapabilities,
            .set_option = evmcSetOption,
        },
        .enable_fusion = true,
    };
    return &inst.vm;
}

test "EVMC set_option switches fusion and reports the fixed Tier 0 and JIT settings" {
    const vm = evmc_create_guillotine() orelse return error.OutOfMemory;
    defer vm.destroy(vm);
    const set = vm.set_option orelse return error.MissingSetOption;
    const inst: *GuillotineEvmcInstance = @fieldParentPtr("vm", vm);

    try std.testing.expect(inst.enable_fusion);
    try std.testing.expectEqual(EvmcSetOptionResult.success, set(vm, "fusion", "false"));
    try std.testing.expect(!inst.enable_fusion);
    try std.testing.expectEqual(EvmcSetOptionResult.success, set(vm, "fusion", "1"));
    try std.testing.expect(inst.enable_fusion);
    // Tier 0 is always on and the JIT always off: only those values are accepted.
    try std.testing.expectEqual(EvmcSetOptionResult.success, set(vm, "cold_tier0", "1"));
    try std.testing.expectEqual(EvmcSetOptionResult.success, set(vm, "cold_tier0", "true"));
    try std.testing.expectEqual(EvmcSetOptionResult.invalid_value, set(vm, "cold_tier0", "0"));
    try std.testing.expectEqual(EvmcSetOptionResult.invalid_value, set(vm, "cold_tier0", "2"));
    try std.testing.expect(!inst.enable_jit);
    try std.testing.expectEqual(EvmcSetOptionResult.success, set(vm, "jit", "0"));
    try std.testing.expectEqual(
        if (jit_supported) EvmcSetOptionResult.success else EvmcSetOptionResult.invalid_value,
        set(vm, "jit", "1"),
    );
    try std.testing.expectEqual(jit_supported, inst.enable_jit);
    try std.testing.expectEqual(EvmcSetOptionResult.success, set(vm, "jit", "false"));
    try std.testing.expect(!inst.enable_jit);
    try std.testing.expectEqual(EvmcSetOptionResult.invalid_value, set(vm, "jit", "on"));
    try std.testing.expectEqual(EvmcSetOptionResult.invalid_name, set(vm, "tier9", "1"));
}

test "EVMC execute promotes a hot Tier 0 loop and charges exact gas with and without fusion" {
    const vm = evmc_create_guillotine() orelse return error.OutOfMemory;
    defer vm.destroy(vm);
    const set = vm.set_option orelse return error.MissingSetOption;

    // Counts 4096 down to 0, which is 106496 static gas and so crosses the Tier 0
    // promotion threshold of 50000, then returns the word 7:
    // PUSH2 0x1000, JUMPDEST, PUSH1 1, SWAP1, SUB, DUP1, PUSH1 3, JUMPI,
    // PUSH1 7, PUSH1 0, MSTORE, PUSH1 32, PUSH1 0, RETURN.
    const code = [_]u8{
        0x61, 0x10, 0x00, 0x5b, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x03, 0x57,
        0x60, 0x07, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3,
    };
    var recipient: EvmcAddress = .{ .bytes = @splat(0) };
    recipient.bytes[19] = 0xc0;
    const msg = EvmcMessage{
        .kind = .call,
        .flags = 0,
        .depth = 0,
        .gas = 500_000,
        .recipient = recipient,
        .sender = .{ .bytes = @splat(0) },
        .input_data = null,
        .input_size = 0,
        .value = .{ .bytes = @splat(0) },
        .create2_salt = .{ .bytes = @splat(0) },
        .code_address = recipient,
        .code = null,
        .code_size = 0,
    };

    for ([_][*:0]const u8{ "1", "0" }) |fusion| {
        try std.testing.expectEqual(EvmcSetOptionResult.success, set(vm, "fusion", fusion));
        const res = vm.execute(vm, null, null, .osaka, &msg, &code, code.len);
        defer if (res.release) |release| release(&res);
        try std.testing.expectEqual(EvmcStatusCode.success, res.status_code);
        try std.testing.expectEqual(@as(usize, 32), res.output_size);
        try std.testing.expectEqual(@as(u8, 7), res.output_data.?[31]);
        // PUSH2 (3), 4096 loop passes of 26, four PUSH1 (12), MSTORE (3) and its
        // first memory word (3).
        try std.testing.expectEqual(@as(i64, 500_000 - 3 - 4096 * 26 - 12 - 6), res.gas_left);
    }
}

test "EVMC repeated messages reuse analysis and read the current calldata" {
    const vm = evmc_create_guillotine_evmc() orelse return error.OutOfMemory;
    defer vm.destroy(vm);
    const inst: *GuillotineEvmcInstance = @fieldParentPtr("vm", vm);
    // Return CALLDATALOAD(0) from a different message on each invocation.
    var code = [_]u8{ 0x60, 0, 0x35, 0x60, 0, 0x52, 0x60, 32, 0x60, 0, 0xf3 };
    var recipient: EvmcAddress = .{ .bytes = @splat(0) };
    recipient.bytes[19] = 0xc0;
    var msg = EvmcMessage{
        .kind = .call,
        .flags = 0,
        .depth = 0,
        .gas = 500_000,
        .recipient = recipient,
        .sender = .{ .bytes = @splat(0) },
        .input_data = null,
        .input_size = 0,
        .value = .{ .bytes = @splat(0) },
        .create2_salt = .{ .bytes = @splat(0) },
        .code_address = recipient,
        .code = null,
        .code_size = 0,
    };

    var input: [32]u8 = @splat(0);
    msg.input_data = &input;
    msg.input_size = input.len;
    for (1..4) |n| {
        input[31] = @intCast(n);
        const res = vm.execute(vm, null, null, .osaka, &msg, &code, code.len);
        defer if (res.release) |release| release(&res);
        try std.testing.expectEqual(EvmcStatusCode.success, res.status_code);
        try std.testing.expectEqualSlices(u8, &input, res.output_data.?[0..res.output_size]);
        try std.testing.expectEqual(msg.gas - 21, res.gas_left);
    }
    const saved = inst.cachedState(MessageVm(.OSAKA, true), .OSAKA, true).?;
    const cached = &saved.dispatch;
    try std.testing.expectEqual(@as(u64, 1), cached.hits);
    try std.testing.expectEqual(@as(u64, 2), saved.digests.hits);
    // A host callback can execute another revision while its caller owns the cache.
    {
        try std.testing.expect(inst.lock.tryLock());
        defer inst.lock.unlock();
        const nested = vm.execute(vm, null, null, .london, &msg, &code, code.len);
        defer if (nested.release) |release| release(&nested);
        try std.testing.expectEqual(EvmcStatusCode.success, nested.status_code);
        try std.testing.expectEqualSlices(u8, &input, nested.output_data.?[0..nested.output_size]);
        try std.testing.expectEqual(@as(u64, 1), cached.hits);
        try std.testing.expectEqual(evm.Hardfork.OSAKA, inst.cache.?.fork);
    }
    // Same recipient and buffer address, different bytecode contents.
    code[2] = 0x15; // ISZERO(0)
    const changed = vm.execute(vm, null, null, .osaka, &msg, &code, code.len);
    defer if (changed.release) |release| release(&changed);
    try std.testing.expectEqual(EvmcStatusCode.success, changed.status_code);
    try std.testing.expectEqual(@as(u8, 1), changed.output_data.?[31]);
}

test "evmc_c_api bytes32 u256 roundtrip and sentinel digest constants" {
    const val: u256 = 0x1234_5678_9abc_def0;
    try std.testing.expectEqual(val, bytes32ToU256(u256ToBytes32(val)));
    try std.testing.expectEqual(empty_code_hash, fullDigest(&.{}));
    try std.testing.expect(isSentinelHash(zero_code_hash));
    try std.testing.expect(isSentinelHash(empty_code_hash));
    try std.testing.expect(!isSentinelHash(fullDigest(&.{0x00})));
}

test "guillotine_evmc_execute_with_code_hash validates handles, sentinels, and verify_code_hash option" {
    const vm = evmc_create_guillotine() orelse return error.OutOfMemory;
    defer vm.destroy(vm);
    const set = vm.set_option orelse return error.MissingSetOption;

    // NULL vm or NULL msg fails closed with EVMC_REJECTED.
    const r_null_vm = guillotine_evmc_execute_with_code_hash(null, null, null, .osaka, null, null, 0, null);
    try std.testing.expectEqual(EvmcStatusCode.rejected, r_null_vm.status_code);
    const r_null_msg = guillotine_evmc_execute_with_code_hash(vm, null, null, .osaka, null, null, 0, null);
    try std.testing.expectEqual(EvmcStatusCode.rejected, r_null_msg.status_code);

    const code = [_]u8{ 0x60, 0x2a, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 };
    const true_hash = EvmcBytes32{ .bytes = fullDigest(&code) };
    var wrong_hash = true_hash;
    wrong_hash.bytes[0] ^= 0xff;
    const zero_hash = EvmcBytes32{ .bytes = zero_code_hash };
    const empty_hash = EvmcBytes32{ .bytes = empty_code_hash };

    var recipient: EvmcAddress = .{ .bytes = @splat(0) };
    recipient.bytes[19] = 0xc5;
    const msg = EvmcMessage{
        .kind = .call,
        .flags = 0,
        .depth = 0,
        .gas = 100_000,
        .recipient = recipient,
        .sender = .{ .bytes = @splat(0) },
        .input_data = null,
        .input_size = 0,
        .value = .{ .bytes = @splat(0) },
        .create2_salt = .{ .bytes = @splat(0) },
        .code_address = recipient,
        .code = null,
        .code_size = 0,
    };

    // Foreign EvmcVm with different execute pointer is rejected safely without UB.
    var foreign = vm.*;
    foreign.execute = struct {
        fn fake(
            _: *EvmcVm,
            _: ?*const EvmcHostInterface,
            _: ?*EvmcHostContext,
            _: EvmcRevision,
            _: *const EvmcMessage,
            _: ?[*]const u8,
            _: usize,
        ) callconv(.c) EvmcResult {
            return failedResult(.failure);
        }
    }.fake;
    const r_foreign = guillotine_evmc_execute_with_code_hash(&foreign, null, null, .osaka, &msg, &code, code.len, &true_hash);
    try std.testing.expectEqual(EvmcStatusCode.rejected, r_foreign.status_code);

    // Valid hash succeeds without allocating the exact-byte fallback digest cache sets.
    const inst: *GuillotineEvmcInstance = @fieldParentPtr("vm", vm);
    const r_ok = guillotine_evmc_execute_with_code_hash(vm, null, null, .osaka, &msg, &code, code.len, &true_hash);
    defer if (r_ok.release) |rel| rel(&r_ok);
    try std.testing.expectEqual(EvmcStatusCode.success, r_ok.status_code);
    try std.testing.expectEqual(@as(u8, 0x2a), r_ok.output_data.?[31]);
    const saved = inst.cachedState(MessageVm(.OSAKA, true), .OSAKA, true).?;
    try std.testing.expect(saved.digests.sets == null);

    // Zero and KECCAK_EMPTY sentinels fall back safely to exact-byte verification cache.
    for ([_]EvmcBytes32{ zero_hash, empty_hash }) |sentinel| {
        const r_sent = guillotine_evmc_execute_with_code_hash(vm, null, null, .osaka, &msg, &code, code.len, &sentinel);
        defer if (r_sent.release) |rel| rel(&r_sent);
        try std.testing.expectEqual(EvmcStatusCode.success, r_sent.status_code);
        try std.testing.expectEqual(@as(u8, 0x2a), r_sent.output_data.?[31]);
    }
    try std.testing.expect(saved.digests.sets != null);
    try std.testing.expectEqual(@as(u64, 1), saved.digests.hits);

    // verify_code_hash=1 accepts matching hash and rejects mismatched hash.
    try std.testing.expectEqual(EvmcSetOptionResult.success, set(vm, "verify_code_hash", "1"));
    const r_verified = guillotine_evmc_execute_with_code_hash(vm, null, null, .osaka, &msg, &code, code.len, &true_hash);
    defer if (r_verified.release) |rel| rel(&r_verified);
    try std.testing.expectEqual(EvmcStatusCode.success, r_verified.status_code);
    const r_bad = guillotine_evmc_execute_with_code_hash(vm, null, null, .osaka, &msg, &code, code.len, &wrong_hash);
    try std.testing.expectEqual(EvmcStatusCode.rejected, r_bad.status_code);
    try std.testing.expectEqual(EvmcSetOptionResult.success, set(vm, "verify_code_hash", "0"));
    try std.testing.expectEqual(EvmcSetOptionResult.invalid_value, set(vm, "verify_code_hash", "maybe"));
}

test "EVMC set_option jit=1 promotes hot loops to native Tier 2 with exact gas parity and zero alloc when off" {
    const vm_off = evmc_create_guillotine() orelse return error.OutOfMemory;
    defer vm_off.destroy(vm_off);
    const vm_on = evmc_create_guillotine() orelse return error.OutOfMemory;
    defer vm_on.destroy(vm_on);
    const set_on = vm_on.set_option orelse return error.MissingSetOption;

    if (jit_supported) {
        try std.testing.expectEqual(EvmcSetOptionResult.success, set_on(vm_on, "jit", "1"));
    }

    // Hot countdown loop (~26 gas/iter * 16_000 = ~416k self-gas/call; 2 calls > 762k Tier 2 self_gas threshold),
    // padded to 300 bytes (>= min_code_bytes = 256) so default TierPolicy promotes it on call #3.
    var code: [300]u8 = @splat(0x00);
    const loop_prog = [_]u8{
        0x61, 0x3e, 0x80, // PUSH2 16000
        0x5b, // JUMPDEST (pc=3)
        0x60, 0x01, 0x90, 0x03, // n - 1
        0x80, 0x60, 0x03, 0x57, // DUP1; PUSH1 3; JUMPI
        0x60, 0x42, 0x5f, 0x52, // MSTORE(0, 0x42)
        0x60, 0x20, 0x5f, 0xf3, // RETURN(0, 32)
    };
    @memcpy(code[0..loop_prog.len], &loop_prog);
    const code_hash = EvmcBytes32{ .bytes = fullDigest(&code) };

    var recipient: EvmcAddress = .{ .bytes = @splat(0) };
    recipient.bytes[19] = 0xd2;
    const msg = EvmcMessage{
        .kind = .call,
        .flags = 0,
        .depth = 0,
        .gas = 1_000_000,
        .recipient = recipient,
        .sender = .{ .bytes = @splat(0) },
        .input_data = null,
        .input_size = 0,
        .value = .{ .bytes = @splat(0) },
        .create2_salt = .{ .bytes = @splat(0) },
        .code_address = recipient,
        .code = null,
        .code_size = 0,
    };

    for (0..4) |_| {
        const r_off = guillotine_evmc_execute_with_code_hash(vm_off, null, null, .osaka, &msg, &code, code.len, &code_hash);
        defer if (r_off.release) |rel| rel(&r_off);
        const r_on = guillotine_evmc_execute_with_code_hash(vm_on, null, null, .osaka, &msg, &code, code.len, &code_hash);
        defer if (r_on.release) |rel| rel(&r_on);
        try std.testing.expectEqual(EvmcStatusCode.success, r_off.status_code);
        try std.testing.expectEqual(r_off.status_code, r_on.status_code);
        try std.testing.expectEqual(r_off.gas_left, r_on.gas_left);
        try std.testing.expectEqual(r_off.output_size, r_on.output_size);
        try std.testing.expectEqual(@as(u8, 0x42), r_on.output_data.?[31]);
    }

    const inst_off: *GuillotineEvmcInstance = @fieldParentPtr("vm", vm_off);
    const saved_off = inst_off.cachedState(MessageVm(.OSAKA, true), .OSAKA, true).?;
    try std.testing.expect(saved_off.jit_bridge.cache == null);
    try std.testing.expectEqual(@as(u64, 0), saved_off.jit_bridge.stats.native_frames);

    if (jit_supported) {
        const inst_on: *GuillotineEvmcInstance = @fieldParentPtr("vm", vm_on);
        const saved_on = inst_on.cachedState(MessageVm(.OSAKA, true), .OSAKA, true).?;
        try std.testing.expect(saved_on.jit_bridge.stats.native_frames > 0);
    }
}

test "SmallOutputPool handles boundaries, >256 simultaneous live fallback, release-after-destroy, and concurrency" {
    // 1) Boundary sizes: 0 returns null, 1..64 uses pool, 65 returns null (falls back to c_alloc).
    try std.testing.expect(SmallOutputPool.copySmall(&.{}) == null);
    var big: [65]u8 = @splat(0xab);
    try std.testing.expect(SmallOutputPool.copySmall(&big) == null);

    // 2) Exhaust all 256 pool slots simultaneously via real EVMC calls; call #257..#264 must
    //    transparently fall back to c_alloc, and releasing all results AFTER vm.destroy must succeed.
    const vm = evmc_create_guillotine() orelse return error.OutOfMemory;
    const code_small = [_]u8{ 0x5f, 0x35, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 }; // RETURN(CALLDATALOAD(0))
    const code_large = [_]u8{ 0x60, 0x55, 0x60, 0x40, 0x52, 0x60, 0x60, 0x5f, 0xf3 }; // RETURN 96 bytes
    var recipient: EvmcAddress = .{ .bytes = @splat(0) };
    recipient.bytes[19] = 0xee;

    var live: [270]EvmcResult = undefined;
    var cd: [32]u8 = @splat(0);
    for (0..live.len) |i| {
        std.mem.writeInt(u32, cd[28..32], @intCast(i + 1), .big);
        const msg = EvmcMessage{
            .kind = .call,
            .flags = 0,
            .depth = 0,
            .gas = 100_000,
            .recipient = recipient,
            .sender = .{ .bytes = @splat(0) },
            .input_data = &cd,
            .input_size = cd.len,
            .value = .{ .bytes = @splat(0) },
            .create2_salt = .{ .bytes = @splat(0) },
            .code_address = recipient,
            .code = null,
            .code_size = 0,
        };
        live[i] = vm.execute(vm, null, null, .osaka, &msg, &code_small, code_small.len);
        try std.testing.expectEqual(EvmcStatusCode.success, live[i].status_code);
        try std.testing.expectEqual(@as(usize, 32), live[i].output_size);
    }
    // 96-byte output always uses heap releaseOutput.
    const msg_lg = EvmcMessage{
        .kind = .call,
        .flags = 0,
        .depth = 0,
        .gas = 100_000,
        .recipient = recipient,
        .sender = .{ .bytes = @splat(0) },
        .input_data = null,
        .input_size = 0,
        .value = .{ .bytes = @splat(0) },
        .create2_salt = .{ .bytes = @splat(0) },
        .code_address = recipient,
        .code = null,
        .code_size = 0,
    };
    const r_lg = vm.execute(vm, null, null, .osaka, &msg_lg, &code_large, code_large.len);
    try std.testing.expectEqual(EvmcStatusCode.success, r_lg.status_code);
    try std.testing.expectEqual(@as(usize, 96), r_lg.output_size);
    try std.testing.expectEqual(@as(u8, 0x55), r_lg.output_data.?[95]);

    // Destroy the VM BEFORE releasing any results (EVMC v12 requires release to remain valid).
    vm.destroy(vm);
    if (r_lg.release) |rel| rel(&r_lg);
    var pooled_seen: usize = 0;
    var fallback_seen: usize = 0;
    for (&live, 0..) |*r, i| {
        const got = std.mem.readInt(u32, r.output_data.?[28..32], .big);
        try std.testing.expectEqual(@as(u32, @intCast(i + 1)), got);
        if (r.release.? == SmallOutputPool.release) pooled_seen += 1 else fallback_seen += 1;
        r.release.?(r);
    }
    try std.testing.expect(pooled_seen > 0);
    try std.testing.expect(fallback_seen > 0);

    // 3) Multi-threaded concurrent claim/release integrity check.
    const Worker = struct {
        fn run(tid: usize, mismatches: *std.atomic.Value(usize)) void {
            var payload: [64]u8 = undefined;
            for (0..400) |iter| {
                const len = 1 + ((tid * 17 + iter) % 64);
                const expected: u8 = @truncate(tid * 31 + iter);
                @memset(payload[0..len], expected);
                if (SmallOutputPool.copySmall(payload[0..len])) |buf| {
                    for (buf) |b| {
                        if (b != expected) _ = mismatches.fetchAdd(1, .monotonic);
                    }
                    const fake = EvmcResult{
                        .status_code = .success,
                        .gas_left = 0,
                        .gas_refund = 0,
                        .output_data = buf.ptr,
                        .output_size = buf.len,
                        .release = SmallOutputPool.release,
                        .create_address = .{ .bytes = @splat(0) },
                    };
                    SmallOutputPool.release(&fake);
                }
            }
        }
    };
    var mismatches = std.atomic.Value(usize).init(0);
    var threads: [4]std.Thread = undefined;
    for (&threads, 0..) |*t, tid| t.* = try std.Thread.spawn(.{}, Worker.run, .{ tid, &mismatches });
    for (&threads) |*t| t.join();
    try std.testing.expectEqual(@as(usize, 0), mismatches.load(.monotonic));
}

test {
    _ = @import("evmc_code_digest.zig");
}
