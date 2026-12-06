//! Base Native Stateful Precompiles (`src/layer2/base/native/*.zig`) Fuzzing Suite.
//!
//! 1. `fuzzBaseNativeAbiCodec`: Arbitrary/malformed/huge-offset ABI decoding, `writeTupleHex`,
//!    and canonical encode -> decode roundtrips across static and dynamic types.
//! 2. `fuzzBaseNativeActivationAndRouting`: Spec gating (`JOVIAN`..`DENIM`), `warmAddresses`,
//!    `lookup`, `DELEGATECALL`/`CALLCODE` rejection, `is_static` immutability, admin auth,
//!    and `ActivationRegistry` state transitions.
//! 3. `fuzzBaseNativeB20TokenModel`: Stateful reference-model fuzzer creating B20 `.asset` and
//!    `.stablecoin` tokens via `B20Factory` on a real `evm_host.Host` + `Database`, asserting
//!    exact total supply conservation, balance/allowance parity, and clean reverts on every step.
//! 4. `fuzzBaseNativeB20AdversarialCalldata`: Arbitrary & selector-mutated calldata across
//!    `BERYL`/`COBALT`/`DENIM` into `B20Factory` and B20 tokens with random `is_static`, `value`,
//!    and `gas_limit`.
//! 5. `fuzzBaseNativePolicyRegistryV3`: Stateful + adversarial fuzzer for `PolicyRegistry`
//!    V1 (Beryl), V2 composite (Cobalt), and V3 inverted IDs (Denim).
//! 6. `fuzzBaseNativeTxContextAndNonceManager`: Stateful + adversarial fuzzer for `TxContext`
//!    and `NonceManager` (keyed nonce monotonicity, `is_static`, `COBALT`/`DENIM` gating).

const std = @import("std");
const evm = @import("evm");
const layer2_pkg = @import("layer2");
const primitives = @import("voltaire");
const fuzz_alloc = @import("fuzz_alloc.zig");

const evm_host = layer2_pkg.evm_host;
const native = evm.layer2.base.native;

const abi = native.abi;
const ctx_mod = native.context;
const activation = native.activation;
const policy = native.policy;
const tx_context = native.tx_context;
const b20_core = native.b20_core;
const b20_factory = native.b20_factory;
const b20_token = native.b20_token;

const OpSpecId = evm.layer2.optimism.OpSpecId;
const executor = evm.layer2.executor;
const deposits = evm.layer2.optimism.deposit;
const constants = evm.layer2.optimism.constants;
const hardforks = evm.layer2.base.hardforks;
const predeploys = evm.layer2.base.predeploys;
const Address = primitives.Address;
const Database = evm.Database;
const Account = evm.Account;

const ZERO_ADDR: [20]u8 = @splat(0);
const ZERO32: [32]u8 = @splat(0);
const ETHER: u256 = 1_000_000_000_000_000_000;

const ALL_SPECS = [_]OpSpecId{ .JOVIAN, .AZUL, .BERYL, .COBALT, .DENIM };
const NATIVE_SPECS = [_]OpSpecId{ .BERYL, .COBALT, .DENIM };
const COBALT_SPECS = [_]OpSpecId{ .COBALT, .DENIM };

const ALL_KINDS = [_]abi.Kind{
    .address,
    .uint64,
    .bool,
    .enumeration,
    .address_array,
    .uint64_array,
    .bytes32,
    .uint256,
    .uint8,
    .bytes4,
    .uint48,
    .uint16,
    .string,
    .bytes,
    .enumeration_array,
    .uint256_array,
    .bytes_array,
};

fn readIntAt(comptime T: type, input: []const u8, offset: usize) T {
    const size = @sizeOf(T);
    var buf: [size]u8 = @splat(0);
    if (offset < input.len) {
        const avail = @min(size, input.len - offset);
        @memcpy(buf[0..avail], input[offset .. offset + avail]);
    }
    return std.mem.readInt(T, &buf, .big);
}

fn makeAddr(tag: u8, idx: u8) [20]u8 {
    var out: [20]u8 = @splat(0);
    out[0] = tag;
    out[19] = idx;
    return out;
}

fn isAllZero(bytes: []const u8) bool {
    for (bytes) |b| {
        if (b != 0) return false;
    }
    return true;
}

/// Lightweight `Database`-backed `StatefulHost` for direct `native.execute` fuzzing.
/// Tracks `writes_attempted` so `is_static == true` immutability can be asserted strictly.
const DbStatefulHost = struct {
    db: *Database,
    writes_attempted: usize = 0,
    logs_emitted: usize = 0,

    fn statefulHost(self: *DbStatefulHost) ctx_mod.StatefulHost {
        return .{
            .context = @ptrCast(self),
            .sload = sload,
            .sstore = sstore,
            .tload = tload,
            .tstore = tstore,
            .account_has_code = accountHasCode,
            .install_marker = installMarker,
            .emit_log = emitLog,
            .create_snapshot = createSnapshot,
            .revert_snapshot = revertSnapshot,
        };
    }

    fn sload(ptr: *anyopaque, address: [20]u8, slot: u256) anyerror!ctx_mod.SlotRead {
        const self: *DbStatefulHost = @ptrCast(@alignCast(ptr));
        const val = try self.db.get_storage(address, slot);
        return .{ .value = val, .original = val, .is_cold = false };
    }

    fn sstore(ptr: *anyopaque, address: [20]u8, slot: u256, value: u256) anyerror!void {
        const self: *DbStatefulHost = @ptrCast(@alignCast(ptr));
        self.writes_attempted += 1;
        try self.db.set_storage(address, slot, value);
    }

    fn tload(ptr: *anyopaque, address: [20]u8, slot: u256) anyerror!u256 {
        const self: *DbStatefulHost = @ptrCast(@alignCast(ptr));
        return self.db.get_transient_storage(address, slot);
    }

    fn tstore(ptr: *anyopaque, address: [20]u8, slot: u256, value: u256) anyerror!void {
        const self: *DbStatefulHost = @ptrCast(@alignCast(ptr));
        self.writes_attempted += 1;
        try self.db.set_transient_storage(address, slot, value);
    }

    fn accountHasCode(ptr: *anyopaque, address: [20]u8) anyerror!ctx_mod.AccountRead {
        const self: *DbStatefulHost = @ptrCast(@alignCast(ptr));
        const code_hash = try self.db.get_code_hash(address);
        const has_code = !std.mem.eql(u8, &code_hash, &ZERO32);
        return .{ .has_code = has_code, .is_cold = false };
    }

    fn installMarker(ptr: *anyopaque, address: [20]u8, code: []const u8) anyerror!bool {
        const self: *DbStatefulHost = @ptrCast(@alignCast(ptr));
        self.writes_attempted += 1;
        const prev_hash = try self.db.get_code_hash(address);
        if (!std.mem.eql(u8, &prev_hash, &ZERO32)) return false;
        const hash = try self.db.set_code(code);
        try self.db.set_account(address, .{
            .balance = try self.db.get_balance(address),
            .nonce = try self.db.get_nonce(address),
            .code_hash = hash,
            .storage_root = ZERO32,
        });
        return true;
    }

    fn emitLog(ptr: *anyopaque, _: [20]u8, _: []const u256, _: []const u8) anyerror!void {
        const self: *DbStatefulHost = @ptrCast(@alignCast(ptr));
        self.writes_attempted += 1;
        self.logs_emitted += 1;
    }

    fn createSnapshot(ptr: *anyopaque) anyerror!ctx_mod.Snapshot {
        const self: *DbStatefulHost = @ptrCast(@alignCast(ptr));
        const depth = self.db.snapshot_depth();
        const id = try self.db.create_snapshot();
        return .{ .journal_id = id, .db_depth = depth, .logs_len = self.logs_emitted, .refund = 0 };
    }

    fn revertSnapshot(ptr: *anyopaque, snap: ctx_mod.Snapshot) anyerror!void {
        const self: *DbStatefulHost = @ptrCast(@alignCast(ptr));
        self.db.revert_to_depth(snap.db_depth);
        self.logs_emitted = snap.logs_len;
    }
};

/// Execute a native precompile call with EVM-equivalent snapshot rollback on non-success
/// (and strict zero-write + state-root verification when `is_static == true`).
fn execChecked(
    allocator: std.mem.Allocator,
    db_host: *DbStatefulHost,
    cfg: *const native.Config,
    call_in: ctx_mod.Call,
) !?ctx_mod.Output {
    const writes_before = db_host.writes_attempted;
    const root_before: ?[32]u8 = if (call_in.is_static) try db_host.db.get_state_root() else null;
    const depth_before = db_host.db.snapshot_depth();
    const snap_id: ?u64 = if (!call_in.is_static) try db_host.db.create_snapshot() else null;

    const maybe_out = try native.execute(cfg, call_in);
    if (maybe_out) |out| {
        try std.testing.expect(out.gas_used <= call_in.gas_limit);
        if (call_in.is_static) {
            try std.testing.expectEqual(writes_before, db_host.writes_attempted);
            const root_after = try db_host.db.get_state_root();
            try std.testing.expectEqualSlices(u8, &root_before.?, &root_after);
        } else if (snap_id) |sid| {
            if (out.status == .success) {
                try db_host.db.commit_snapshot(sid);
            } else {
                try db_host.db.revert_to_snapshot(sid);
            }
        }
    } else if (snap_id) |sid| {
        try db_host.db.commit_snapshot(sid);
    }
    try std.testing.expectEqual(depth_before, db_host.db.snapshot_depth());
    _ = allocator;
    return maybe_out;
}

fn freeOutput(allocator: std.mem.Allocator, out: ctx_mod.Output) void {
    if (out.output.len > 0) allocator.free(out.output);
}

fn encodeCreateB20Asset(
    allocator: std.mem.Allocator,
    salt: [32]u8,
    name: []const u8,
    symbol: []const u8,
    initial_admin: [20]u8,
    decimals: u8,
) ![]u8 {
    // Inner B20AssetCreateParams: offset(0x20), version(1), name_off, sym_off, admin, decimals, name, sym
    const name_pad = std.mem.alignForward(usize, name.len, 32);
    const sym_pad = std.mem.alignForward(usize, symbol.len, 32);
    const name_off: u64 = 5 * 32;
    const sym_off: u64 = name_off + 32 + name_pad;
    const params_len: usize = 32 + @as(usize, @intCast(sym_off)) + 32 + sym_pad;

    const params = try allocator.alloc(u8, params_len);
    defer allocator.free(params);
    @memset(params, 0);
    params[31] = 0x20;
    params[32 + 31] = 1; // version
    std.mem.writeInt(u64, params[64 + 24 .. 64 + 32], name_off, .big);
    std.mem.writeInt(u64, params[96 + 24 .. 96 + 32], sym_off, .big);
    params[128 + 12 .. 128 + 32].* = initial_admin;
    params[160 + 31] = decimals;
    const n_pos: usize = 32 + @as(usize, @intCast(name_off));
    std.mem.writeInt(u64, params[n_pos + 24 ..][0..8], name.len, .big);
    @memcpy(params[n_pos + 32 ..][0..name.len], name);
    const s_pos: usize = 32 + @as(usize, @intCast(sym_off));
    std.mem.writeInt(u64, params[s_pos + 24 ..][0..8], symbol.len, .big);
    @memcpy(params[s_pos + 32 ..][0..symbol.len], symbol);

    return wrapCreateB20(allocator, 0, salt, params);
}

fn encodeCreateB20Stablecoin(
    allocator: std.mem.Allocator,
    salt: [32]u8,
    name: []const u8,
    symbol: []const u8,
    initial_admin: [20]u8,
    currency: []const u8,
) ![]u8 {
    // Inner B20StablecoinCreateParams: offset(0x20), version(1), name_off, sym_off, admin, cur_off, name, sym, cur
    const name_pad = std.mem.alignForward(usize, name.len, 32);
    const sym_pad = std.mem.alignForward(usize, symbol.len, 32);
    const cur_pad = std.mem.alignForward(usize, currency.len, 32);
    const name_off: u64 = 5 * 32;
    const sym_off: u64 = name_off + 32 + name_pad;
    const cur_off: u64 = sym_off + 32 + sym_pad;
    const params_len: usize = 32 + @as(usize, @intCast(cur_off)) + 32 + cur_pad;

    const params = try allocator.alloc(u8, params_len);
    defer allocator.free(params);
    @memset(params, 0);
    params[31] = 0x20;
    params[32 + 31] = 1; // version
    std.mem.writeInt(u64, params[64 + 24 .. 64 + 32], name_off, .big);
    std.mem.writeInt(u64, params[96 + 24 .. 96 + 32], sym_off, .big);
    params[128 + 12 .. 128 + 32].* = initial_admin;
    std.mem.writeInt(u64, params[160 + 24 .. 160 + 32], cur_off, .big);
    const n_pos: usize = 32 + @as(usize, @intCast(name_off));
    std.mem.writeInt(u64, params[n_pos + 24 ..][0..8], name.len, .big);
    @memcpy(params[n_pos + 32 ..][0..name.len], name);
    const s_pos: usize = 32 + @as(usize, @intCast(sym_off));
    std.mem.writeInt(u64, params[s_pos + 24 ..][0..8], symbol.len, .big);
    @memcpy(params[s_pos + 32 ..][0..symbol.len], symbol);
    const c_pos: usize = 32 + @as(usize, @intCast(cur_off));
    std.mem.writeInt(u64, params[c_pos + 24 ..][0..8], currency.len, .big);
    @memcpy(params[c_pos + 32 ..][0..currency.len], currency);

    return wrapCreateB20(allocator, 1, salt, params);
}

fn wrapCreateB20(allocator: std.mem.Allocator, variant: u8, salt: [32]u8, params: []const u8) ![]u8 {
    const params_pad = std.mem.alignForward(usize, params.len, 32);
    const total = 4 + 4 * 32 + 32 + params_pad + 32;
    const cd = try allocator.alloc(u8, total);
    @memset(cd, 0);
    cd[0..4].* = b20_factory.selectorOf(.create_b20);
    cd[4 + 31] = variant;
    cd[4 + 32 .. 4 + 64].* = salt;
    cd[4 + 64 + 31] = 0x80;
    std.mem.writeInt(u64, cd[4 + 96 + 24 .. 4 + 128], 0x80 + 32 + params_pad, .big);
    std.mem.writeInt(u64, cd[4 + 128 + 24 .. 4 + 160], params.len, .big);
    @memcpy(cd[4 + 160 .. 4 + 160 + params.len], params);
    return cd;
}

// ============================================================================
// 1. Base Native ABI Codec Fuzzer
// ============================================================================

pub fn fuzzBaseNativeAbiCodec(_: void, input: []const u8) anyerror!void {
    // Part A: Adversarial decoding with fuzzed kind lists (including > ARGUMENTS_MAX) & writeTupleHex.
    const kind_count: usize = if (input.len > 0) input[0] % (abi.ARGUMENTS_MAX + 2) else 0;
    var kinds_buf: [abi.ARGUMENTS_MAX + 1]abi.Kind = undefined;
    for (0..kind_count) |i| {
        const sel: u8 = if (i + 1 < input.len) input[i + 1] else @truncate(i);
        kinds_buf[i] = ALL_KINDS[sel % ALL_KINDS.len];
    }
    const kinds = kinds_buf[0..kind_count];
    const enum_max: u8 = if (input.len > 1) input[1] % 8 else 3;

    const payloads = [_][]const u8{
        input,
        if (input.len >= 4) input[4..] else &.{},
    };
    for (payloads) |payload| {
        var failure: abi.DecodeFailure = .overrun;
        if (abi.decodeArguments(payload, kinds, enum_max, &failure)) |args| {
            try std.testing.expect(kinds.len <= abi.ARGUMENTS_MAX);
            for (kinds, 0..) |kind, i| {
                switch (kind) {
                    .address => {
                        try std.testing.expect(isAllZero(args.words[i][0..12]));
                        _ = args.address(i);
                    },
                    .uint64 => {
                        try std.testing.expect(isAllZero(args.words[i][0..24]));
                        _ = args.uint64(i);
                    },
                    .bool => {
                        try std.testing.expect(isAllZero(args.words[i][0..31]));
                        _ = args.flag(i);
                    },
                    .enumeration => {
                        try std.testing.expect(isAllZero(args.words[i][0..31]));
                        try std.testing.expect(args.small(i) <= enum_max);
                    },
                    .uint8 => try std.testing.expect(isAllZero(args.words[i][0..31])),
                    .uint16 => try std.testing.expect(isAllZero(args.words[i][0..30])),
                    .uint48 => try std.testing.expect(isAllZero(args.words[i][0..26])),
                    .bytes4 => try std.testing.expect(isAllZero(args.words[i][4..32])),
                    .bytes32, .uint256 => _ = args.uint256(i),
                    .bytes => try std.testing.expect(args.bytes(i).len <= payload.len),
                    .string => {
                        const s = args.bytes(i);
                        try std.testing.expect(s.len <= payload.len);
                        try std.testing.expect(std.unicode.utf8ValidateSlice(s));
                    },
                    .address_array, .uint64_array, .enumeration_array, .uint256_array => {
                        const arr = args.list(i);
                        try std.testing.expect(@as(usize, arr.count()) * 32 <= payload.len);
                        if (arr.count() > 0) {
                            _ = arr.word(0);
                            _ = arr.uint64(arr.count() - 1);
                        }
                    },
                    .bytes_array => {
                        const cnt = args.bytesCount(i);
                        try std.testing.expect(@as(usize, cnt) * 32 <= payload.len);
                        for (0..@min(cnt, 16)) |item| {
                            const elem = args.bytesItem(i, @intCast(item));
                            try std.testing.expect(elem.len <= payload.len);
                        }
                    },
                }
            }
        } else if (kinds.len > abi.ARGUMENTS_MAX) {
            try std.testing.expectEqual(abi.DecodeFailure.overrun, failure);
        }

        // Exercise writeTupleHex into a bounded fixed buffer (must never panic or OOB).
        var hex_buf: [1024]u8 = undefined;
        var writer = std.Io.Writer.fixed(&hex_buf);
        abi.writeTupleHex(&writer, payload, kinds) catch |err| switch (err) {
            error.WriteFailed => {},
        };
    }

    // Part B: Explicit huge-offset / overflow rejection across all dynamic kinds.
    const dyn_kinds = [_]abi.Kind{ .bytes, .string, .address_array, .uint64_array, .uint256_array, .bytes_array };
    var huge_buf: [96]u8 = @splat(0xff);
    for (dyn_kinds) |dk| {
        var fail: abi.DecodeFailure = .short;
        // All-0xff offset -> offset failure
        try std.testing.expect(abi.decodeArguments(&huge_buf, &.{dk}, 1, &fail) == null);
        // Offset = maxInt(u64) -> overrun
        var max_u64_off: [96]u8 = @splat(0);
        std.mem.writeInt(u64, max_u64_off[24..32], std.math.maxInt(u64), .big);
        try std.testing.expect(abi.decodeArguments(&max_u64_off, &.{dk}, 1, &fail) == null);
        try std.testing.expectEqual(abi.DecodeFailure.overrun, fail);
        // Valid offset 32, huge length maxInt(u64) -> overrun
        var huge_len: [96]u8 = @splat(0);
        huge_len[31] = 32;
        std.mem.writeInt(u64, huge_len[56..64], std.math.maxInt(u64), .big);
        try std.testing.expect(abi.decodeArguments(&huge_len, &.{dk}, 1, &fail) == null);
        try std.testing.expectEqual(abi.DecodeFailure.overrun, fail);
    }

    // Part C: Canonical encode -> decode roundtrip for (address, uint256, uint64, bool, bytes, string).
    var addr_val: [20]u8 = @splat(0x42);
    if (input.len >= 20) @memcpy(&addr_val, input[0..20]);
    const u256_val = readIntAt(u256, input, 4);
    const u64_val = readIntAt(u64, input, 36);
    const bool_val: bool = (readIntAt(u8, input, 44) & 1) != 0;
    const raw_bytes_len: usize = if (input.len > 45) @min(input.len - 45, 64) else 0;
    const raw_bytes = if (raw_bytes_len > 0) input[45 .. 45 + raw_bytes_len] else "";
    // Build a guaranteed-valid UTF-8 ASCII string from input bytes.
    var str_buf: [64]u8 = undefined;
    const str_len: usize = if (input.len > 0) @min(input.len, 48) else 5;
    for (0..str_len) |i| {
        const b: u8 = if (i < input.len) input[i] else @truncate('a' + i);
        str_buf[i] = 0x20 + (b % 95);
    }
    const str_slice = str_buf[0..str_len];

    const bytes_pad = std.mem.alignForward(usize, raw_bytes.len, 32);
    const str_pad = std.mem.alignForward(usize, str_slice.len, 32);
    const bytes_off: u64 = 6 * 32;
    const str_off: u64 = bytes_off + 32 + bytes_pad;
    const total_len: usize = @intCast(str_off + 32 + str_pad);

    const allocator = fuzz_alloc.get();
    const encoded = try allocator.alloc(u8, total_len);
    defer allocator.free(encoded);
    @memset(encoded, 0);

    encoded[12..32].* = addr_val;
    std.mem.writeInt(u256, encoded[32..64], u256_val, .big);
    std.mem.writeInt(u64, encoded[64 + 24 .. 64 + 32], u64_val, .big);
    encoded[96 + 31] = @intFromBool(bool_val);
    std.mem.writeInt(u64, encoded[128 + 24 .. 128 + 32], bytes_off, .big);
    std.mem.writeInt(u64, encoded[160 + 24 .. 160 + 32], str_off, .big);
    const b_pos: usize = @intCast(bytes_off);
    std.mem.writeInt(u64, encoded[b_pos + 24 ..][0..8], raw_bytes.len, .big);
    @memcpy(encoded[b_pos + 32 ..][0..raw_bytes.len], raw_bytes);
    const s_pos: usize = @intCast(str_off);
    std.mem.writeInt(u64, encoded[s_pos + 24 ..][0..8], str_slice.len, .big);
    @memcpy(encoded[s_pos + 32 ..][0..str_slice.len], str_slice);

    const rt_kinds = [_]abi.Kind{ .address, .uint256, .uint64, .bool, .bytes, .string };
    var rt_fail: abi.DecodeFailure = .overrun;
    const dec = abi.decodeArguments(encoded, &rt_kinds, 0, &rt_fail) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualSlices(u8, &addr_val, &dec.address(0));
    try std.testing.expectEqual(u256_val, dec.uint256(1));
    try std.testing.expectEqual(u64_val, dec.uint64(2));
    try std.testing.expectEqual(bool_val, dec.flag(3));
    try std.testing.expectEqualSlices(u8, raw_bytes, dec.bytes(4));
    try std.testing.expectEqualSlices(u8, str_slice, dec.bytes(5));

    // Corrupting high padding byte of address must fail with .type_check.
    encoded[0] = 0x01;
    try std.testing.expect(abi.decodeArguments(encoded, &rt_kinds, 0, &rt_fail) == null);
    try std.testing.expectEqual(abi.DecodeFailure.type_check, rt_fail);
}

// ============================================================================
// 2. Base Native Activation & Routing Fuzzer
// ============================================================================

pub fn fuzzBaseNativeActivationAndRouting(_: void, input: []const u8) anyerror!void {
    const allocator = fuzz_alloc.get();
    const admin_addr = makeAddr(0xAD, 1);
    const other_addr = makeAddr(0xB0, 2);
    const new_admin = makeAddr(0xAD, 3);
    const b20_asset_addr = b20_factory.tokenAddress(.asset, admin_addr, &@as([32]u8, @splat(0x11)));
    const b20_stable_addr = b20_factory.tokenAddress(.stablecoin, admin_addr, &@as([32]u8, @splat(0x22)));
    var bad_b20_addr = b20_asset_addr;
    bad_b20_addr[10] = 2; // invalid variant byte

    // 1. warmAddresses & lookup invariants across JOVIAN..DENIM.
    for (ALL_SPECS) |spec| {
        const warm = native.warmAddresses(spec);
        if (spec.isBefore(.BERYL)) {
            try std.testing.expectEqual(@as(usize, 0), warm.len);
            try std.testing.expect(native.lookup(spec, activation.ADDRESS) == null);
            try std.testing.expect(native.lookup(spec, policy.ADDRESS) == null);
            try std.testing.expect(native.lookup(spec, b20_factory.ADDRESS) == null);
            try std.testing.expect(native.lookup(spec, b20_asset_addr) == null);
            try std.testing.expect(native.lookup(spec, tx_context.TX_CONTEXT_ADDRESS) == null);
            try std.testing.expect(native.lookup(spec, tx_context.NONCE_MANAGER_ADDRESS) == null);
        } else if (spec.isBefore(.COBALT)) {
            try std.testing.expectEqual(@as(usize, 3), warm.len);
            try std.testing.expect(native.lookup(spec, activation.ADDRESS) != null);
            try std.testing.expect(native.lookup(spec, policy.ADDRESS) != null);
            try std.testing.expect(native.lookup(spec, b20_factory.ADDRESS) != null);
            try std.testing.expect(native.lookup(spec, b20_asset_addr) != null);
            try std.testing.expect(native.lookup(spec, b20_stable_addr) != null);
            try std.testing.expect(native.lookup(spec, bad_b20_addr) == null);
            try std.testing.expect(native.lookup(spec, tx_context.TX_CONTEXT_ADDRESS) == null);
            try std.testing.expect(native.lookup(spec, tx_context.NONCE_MANAGER_ADDRESS) == null);
        } else {
            try std.testing.expectEqual(@as(usize, 5), warm.len);
            try std.testing.expect(native.lookup(spec, activation.ADDRESS) != null);
            try std.testing.expect(native.lookup(spec, policy.ADDRESS) != null);
            try std.testing.expect(native.lookup(spec, b20_factory.ADDRESS) != null);
            try std.testing.expect(native.lookup(spec, b20_asset_addr) != null);
            try std.testing.expect(native.lookup(spec, b20_stable_addr) != null);
            try std.testing.expect(native.lookup(spec, bad_b20_addr) == null);
            try std.testing.expect(native.lookup(spec, tx_context.TX_CONTEXT_ADDRESS) != null);
            try std.testing.expect(native.lookup(spec, tx_context.NONCE_MANAGER_ADDRESS) != null);
        }
        try std.testing.expect(native.lookup(spec, other_addr) == null);
    }

    var db = Database.init(allocator);
    defer db.deinit();
    var db_host = DbStatefulHost{ .db = &db };

    const spec = ALL_SPECS[readIntAt(u8, input, 0) % ALL_SPECS.len];
    const cfg = native.Config{ .spec = spec, .activation_admin = admin_addr };

    // 2. Pre-Beryl execute returns null; Beryl+ DELEGATECALL & CALLCODE always revert with SELECTOR_DELEGATE_CALL_NOT_ALLOWED.
    const routed_targets = [_][20]u8{
        activation.ADDRESS,
        policy.ADDRESS,
        b20_factory.ADDRESS,
        b20_asset_addr,
        tx_context.TX_CONTEXT_ADDRESS,
        tx_context.NONCE_MANAGER_ADDRESS,
    };
    for (routed_targets) |target| {
        const expected_routed = native.lookup(spec, target) != null;
        for ([_]ctx_mod.CallKind{ .delegatecall, .callcode }) |bad_kind| {
            const writes_before = db_host.writes_attempted;
            const res = try execChecked(allocator, &db_host, &cfg, .{
                .kind = bad_kind,
                .address = target,
                .caller = admin_addr,
                .origin = admin_addr,
                .value = 0,
                .is_static = false,
                .gas_limit = 100_000,
                .chain_id = 8453,
                .timestamp = 1_750_000_000,
                .input = input,
                .allocator = allocator,
                .host = db_host.statefulHost(),
            });
            if (!expected_routed) {
                try std.testing.expect(res == null);
            } else {
                const out = res.?;
                defer freeOutput(allocator, out);
                try std.testing.expectEqual(ctx_mod.Status.revert, out.status);
                try std.testing.expectEqual(@as(u64, 0), out.gas_used);
                try std.testing.expectEqualSlices(u8, &ctx_mod.SELECTOR_DELEGATE_CALL_NOT_ALLOWED, out.output);
                try std.testing.expectEqual(writes_before, db_host.writes_attempted);
            }
        }
    }

    if (spec.isBefore(.BERYL)) return;

    // 3. ActivationRegistry stateful invariants: non-admin rejected, is_static immutable, activate/deactivate lifecycle, setAdmin gating.
    const feature_val = readIntAt(u256, input, 1) | 1;
    var act_cd: [36]u8 = undefined;
    act_cd[0..4].* = activation.SELECTOR_ACTIVATE;
    std.mem.writeInt(u256, act_cd[4..36], feature_val, .big);

    // Non-admin activate -> Unauthorized
    {
        const out = (try execChecked(allocator, &db_host, &cfg, .{
            .kind = .call,
            .address = activation.ADDRESS,
            .caller = other_addr,
            .origin = other_addr,
            .value = 0,
            .is_static = false,
            .gas_limit = 200_000,
            .chain_id = 8453,
            .timestamp = 1_750_000_000,
            .input = &act_cd,
            .allocator = allocator,
            .host = db_host.statefulHost(),
        })).?;
        defer freeOutput(allocator, out);
        try std.testing.expectEqual(ctx_mod.Status.revert, out.status);
        try std.testing.expect(out.output.len >= 4);
        try std.testing.expectEqualSlices(u8, &activation.ERROR_UNAUTHORIZED, out.output[0..4]);
    }

    // Staticcall activate by admin -> StaticCallNotAllowed, zero writes
    {
        const out = (try execChecked(allocator, &db_host, &cfg, .{
            .kind = .staticcall,
            .address = activation.ADDRESS,
            .caller = admin_addr,
            .origin = admin_addr,
            .value = 0,
            .is_static = true,
            .gas_limit = 200_000,
            .chain_id = 8453,
            .timestamp = 1_750_000_000,
            .input = &act_cd,
            .allocator = allocator,
            .host = db_host.statefulHost(),
        })).?;
        defer freeOutput(allocator, out);
        try std.testing.expectEqual(ctx_mod.Status.revert, out.status);
        try std.testing.expectEqualSlices(u8, &activation.ERROR_STATIC_CALL_NOT_ALLOWED, out.output);
    }

    // Admin activate -> succeeds, second activate -> AlreadyActivated, deactivate -> succeeds
    {
        const out1 = (try execChecked(allocator, &db_host, &cfg, .{
            .kind = .call,
            .address = activation.ADDRESS,
            .caller = admin_addr,
            .origin = admin_addr,
            .value = 0,
            .is_static = false,
            .gas_limit = 200_000,
            .chain_id = 8453,
            .timestamp = 1_750_000_000,
            .input = &act_cd,
            .allocator = allocator,
            .host = db_host.statefulHost(),
        })).?;
        defer freeOutput(allocator, out1);
        try std.testing.expectEqual(ctx_mod.Status.success, out1.status);

        const out2 = (try execChecked(allocator, &db_host, &cfg, .{
            .kind = .call,
            .address = activation.ADDRESS,
            .caller = admin_addr,
            .origin = admin_addr,
            .value = 0,
            .is_static = false,
            .gas_limit = 200_000,
            .chain_id = 8453,
            .timestamp = 1_750_000_000,
            .input = &act_cd,
            .allocator = allocator,
            .host = db_host.statefulHost(),
        })).?;
        defer freeOutput(allocator, out2);
        try std.testing.expectEqual(ctx_mod.Status.revert, out2.status);
        try std.testing.expectEqualSlices(u8, &activation.ERROR_ALREADY_ACTIVATED, out2.output[0..4]);

        var is_act_cd = act_cd;
        is_act_cd[0..4].* = activation.SELECTOR_IS_ACTIVATED;
        const out_q = (try execChecked(allocator, &db_host, &cfg, .{
            .kind = .staticcall,
            .address = activation.ADDRESS,
            .caller = other_addr,
            .origin = other_addr,
            .value = 0,
            .is_static = true,
            .gas_limit = 200_000,
            .chain_id = 8453,
            .timestamp = 1_750_000_000,
            .input = &is_act_cd,
            .allocator = allocator,
            .host = db_host.statefulHost(),
        })).?;
        defer freeOutput(allocator, out_q);
        try std.testing.expectEqual(ctx_mod.Status.success, out_q.status);
        try std.testing.expectEqual(@as(usize, 32), out_q.output.len);
        try std.testing.expectEqual(@as(u8, 1), out_q.output[31]);

        var deact_cd = act_cd;
        deact_cd[0..4].* = activation.SELECTOR_DEACTIVATE;
        const out_d = (try execChecked(allocator, &db_host, &cfg, .{
            .kind = .call,
            .address = activation.ADDRESS,
            .caller = admin_addr,
            .origin = admin_addr,
            .value = 0,
            .is_static = false,
            .gas_limit = 200_000,
            .chain_id = 8453,
            .timestamp = 1_750_000_000,
            .input = &deact_cd,
            .allocator = allocator,
            .host = db_host.statefulHost(),
        })).?;
        defer freeOutput(allocator, out_d);
        try std.testing.expectEqual(ctx_mod.Status.success, out_d.status);
    }

    // setAdmin gating (BERYL rejects; COBALT+ rotates admin)
    var set_admin_cd: [36]u8 = @splat(0);
    set_admin_cd[0..4].* = activation.SELECTOR_SET_ADMIN;
    set_admin_cd[16..36].* = new_admin;
    {
        const out = (try execChecked(allocator, &db_host, &cfg, .{
            .kind = .call,
            .address = activation.ADDRESS,
            .caller = admin_addr,
            .origin = admin_addr,
            .value = 0,
            .is_static = false,
            .gas_limit = 200_000,
            .chain_id = 8453,
            .timestamp = 1_750_000_000,
            .input = &set_admin_cd,
            .allocator = allocator,
            .host = db_host.statefulHost(),
        })).?;
        defer freeOutput(allocator, out);
        if (spec.isBefore(.COBALT)) {
            try std.testing.expectEqual(ctx_mod.Status.revert, out.status);
        } else {
            try std.testing.expectEqual(ctx_mod.Status.success, out.status);
        }
    }

    // 4. Arbitrary calldata into ActivationRegistry (both static and non-static).
    const is_static = (readIntAt(u8, input, 33) & 1) != 0;
    const val: u256 = if ((readIntAt(u8, input, 33) & 2) != 0) 1 else 0;
    const gas_lim: u64 = readIntAt(u32, input, 34) % 300_000;
    const fuzz_out = (try execChecked(allocator, &db_host, &cfg, .{
        .kind = if (is_static) .staticcall else .call,
        .address = activation.ADDRESS,
        .caller = if ((readIntAt(u8, input, 33) & 4) != 0) admin_addr else other_addr,
        .origin = admin_addr,
        .value = val,
        .is_static = is_static,
        .gas_limit = gas_lim,
        .chain_id = 8453,
        .timestamp = 1_750_000_000,
        .input = input,
        .allocator = allocator,
        .host = db_host.statefulHost(),
    })).?;
    defer freeOutput(allocator, fuzz_out);
}

// ============================================================================
// 3. Base Native B20 Token Stateful Model Fuzzer
// ============================================================================

const B20Model = struct {
    balances: [4]u256 = .{ 0, 0, 0, 0 },
    allowances: [4][4]u256 = .{
        .{ 0, 0, 0, 0 },
        .{ 0, 0, 0, 0 },
        .{ 0, 0, 0, 0 },
        .{ 0, 0, 0, 0 },
    },
    total_supply: u256 = 0,
    has_admin: [4]bool = .{ true, false, false, false },
    has_mint: [4]bool = .{ false, false, false, false },
    has_burn: [4]bool = .{ false, false, false, false },
    has_pause: [4]bool = .{ false, false, false, false },
    has_unpause: [4]bool = .{ false, false, false, false },
    admin_count: u8 = 1,
    paused_transfer: bool = false,
    paused_mint: bool = false,
    paused_burn: bool = false,

    fn roleSlice(self: *B20Model, role_idx: u8) *[4]bool {
        return switch (role_idx) {
            0 => &self.has_mint,
            1 => &self.has_burn,
            2 => &self.has_pause,
            3 => &self.has_unpause,
            else => &self.has_admin,
        };
    }

    fn roleId(role_idx: u8) u256 {
        return switch (role_idx) {
            0 => b20_core.ROLE_MINT,
            1 => b20_core.ROLE_BURN,
            2 => b20_core.ROLE_PAUSE,
            3 => b20_core.ROLE_UNPAUSE,
            else => b20_core.ROLE_DEFAULT_ADMIN,
        };
    }
};

pub fn fuzzBaseNativeB20TokenModel(_: void, input: []const u8) anyerror!void {
    if (input.len < 4) return;
    const allocator = fuzz_alloc.get();
    const ts = hardforks.MAINNET.denim.?;
    const activation_admin = predeploys.MAINNET_BERYL_ACTIVATION_ADMIN;
    const is_stablecoin = (input[0] & 1) != 0;

    const accts = [4]Address{
        Address{ .bytes = makeAddr(0xA1, 1) },
        Address{ .bytes = makeAddr(0xA1, 2) },
        Address{ .bytes = makeAddr(0xA1, 3) },
        Address{ .bytes = makeAddr(0xA1, 4) },
    };

    var db = Database.init(allocator);
    defer db.deinit();
    try db.set_balance(activation_admin.bytes, ETHER);
    for (accts) |a| try db.set_balance(a.bytes, ETHER);

    var host = evm_host.Host.init(allocator, &db, .{
        .chain_id = 8453,
        .number = 55_000_010,
        .timestamp = ts,
        .gas_limit = 30_000_000,
        .coinbase = constants.SEQUENCER_FEE_VAULT_ADDRESS,
        .base_fee = 0,
    });
    defer host.deinit();

    // 1. Activate B20 feature (asset or stablecoin).
    var activate_cd: [36]u8 = undefined;
    activate_cd[0..4].* = activation.SELECTOR_ACTIVATE;
    std.mem.writeInt(
        u256,
        activate_cd[4..36],
        if (is_stablecoin) activation.FEATURE_B20_STABLECOIN else activation.FEATURE_B20_ASSET,
        .big,
    );
    const act_res = try executor.executeBaseFromState(&host, &db, 55_000_010, 8453, ts, .{
        .sender = activation_admin,
        .envelope = &.{ 0x01, 0x10 },
        .gas_limit = 300_000,
        .base_fee = 0,
        .nonce = 0,
        .to = Address{ .bytes = activation.ADDRESS },
        .input = &activate_cd,
    }, constants.SEQUENCER_FEE_VAULT_ADDRESS);
    try std.testing.expectEqual(deposits.Outcome.success, act_res.outcome);

    // 2. Create B20 token via B20Factory with accts[0] as initial_admin.
    const salt: [32]u8 = @splat(if (is_stablecoin) @as(u8, 0x22) else @as(u8, 0x11));
    const variant: ctx_mod.B20Variant = if (is_stablecoin) .stablecoin else .asset;
    const token_addr = Address{ .bytes = b20_factory.tokenAddress(variant, accts[0].bytes, &salt) };

    const create_cd = if (is_stablecoin)
        try encodeCreateB20Stablecoin(allocator, salt, "FuzzUSD", "FUSD", accts[0].bytes, "USD")
    else
        try encodeCreateB20Asset(allocator, salt, "FuzzAsset", "FAST", accts[0].bytes, 6);
    defer allocator.free(create_cd);

    var nonces = [4]u64{ 0, 0, 0, 0 };
    const create_res = try executor.executeBaseFromState(&host, &db, 55_000_010, 8453, ts, .{
        .sender = accts[0],
        .envelope = &.{ 0x01, 0x11 },
        .gas_limit = 600_000,
        .base_fee = 0,
        .nonce = nonces[0],
        .to = Address{ .bytes = b20_factory.ADDRESS },
        .input = create_cd,
    }, constants.SEQUENCER_FEE_VAULT_ADDRESS);
    try std.testing.expectEqual(deposits.Outcome.success, create_res.outcome);
    nonces[0] += 1;

    // 3. Drive random stateful operations against the reference model.
    var model = B20Model{};
    var idx: usize = 1;
    var step: usize = 0;
    while (idx + 4 <= input.len and step < 16) : ({
        idx += 4;
        step += 1;
    }) {
        const op = input[idx] % 9;
        const caller_i: usize = input[idx + 1] % 4;
        const arg_a: usize = (input[idx + 1] >> 2) % 6; // 0..3 = accts, 4 = token_addr (self), 5 = ZERO_ADDR
        const arg_b: usize = (input[idx + 1] >> 5) % 4;
        const raw_amt: u256 = @as(u256, input[idx + 2]) * 10 + @as(u256, input[idx + 3] & 0x0f);
        const role_idx: u8 = input[idx + 2] % 5;
        const feat_idx: u8 = input[idx + 2] % 3; // 0=transfer, 1=mint, 2=burn
        const env_buf = [2]u8{ 0x01, @truncate(step + 0x20) };

        var cd_buf: [4 + 96]u8 = @splat(0);
        var cd_len: usize = 0;
        var expect_ok: bool = false;

        switch (op) {
            0 => {
                // grantRole(role, target)
                const target_i = arg_a % 4;
                cd_buf[0..4].* = b20_token.selectorOf(.grant_role);
                std.mem.writeInt(u256, cd_buf[4..36], B20Model.roleId(role_idx), .big);
                cd_buf[36 + 12 .. 36 + 32].* = accts[target_i].bytes;
                cd_len = 68;
                expect_ok = model.admin_count > 0 and model.has_admin[caller_i];
            },
            1 => {
                // revokeRole(role, target)
                const target_i = arg_a % 4;
                cd_buf[0..4].* = b20_token.selectorOf(.revoke_role);
                std.mem.writeInt(u256, cd_buf[4..36], B20Model.roleId(role_idx), .big);
                cd_buf[36 + 12 .. 36 + 32].* = accts[target_i].bytes;
                cd_len = 68;
                const is_last_admin = (role_idx == 4 and model.has_admin[target_i] and model.admin_count == 1);
                expect_ok = model.admin_count > 0 and model.has_admin[caller_i] and !is_last_admin;
            },
            2 => {
                // mint(to, amount)
                const to_bytes: [20]u8 = if (arg_a < 4) accts[arg_a].bytes else if (arg_a == 4) token_addr.bytes else ZERO_ADDR;
                cd_buf[0..4].* = b20_token.selectorOf(.mint);
                cd_buf[4 + 12 .. 4 + 32].* = to_bytes;
                std.mem.writeInt(u256, cd_buf[36..68], raw_amt, .big);
                cd_len = 68;
                expect_ok = !model.paused_mint and model.has_mint[caller_i] and arg_a < 4;
            },
            3 => {
                // burn(amount)
                cd_buf[0..4].* = b20_token.selectorOf(.burn);
                std.mem.writeInt(u256, cd_buf[4..36], raw_amt, .big);
                cd_len = 36;
                expect_ok = !model.paused_burn and model.has_burn[caller_i] and model.balances[caller_i] >= raw_amt;
            },
            4 => {
                // transfer(to, amount)
                const to_bytes: [20]u8 = if (arg_a < 4) accts[arg_a].bytes else if (arg_a == 4) token_addr.bytes else ZERO_ADDR;
                cd_buf[0..4].* = b20_token.selectorOf(.transfer);
                cd_buf[4 + 12 .. 4 + 32].* = to_bytes;
                std.mem.writeInt(u256, cd_buf[36..68], raw_amt, .big);
                cd_len = 68;
                expect_ok = !model.paused_transfer and arg_a < 4 and model.balances[caller_i] >= raw_amt;
            },
            5 => {
                // approve(spender, amount)
                const spender_bytes: [20]u8 = if (arg_a < 4) accts[arg_a].bytes else ZERO_ADDR;
                const approve_amt: u256 = if ((input[idx + 3] & 0x80) != 0) std.math.maxInt(u256) else raw_amt;
                cd_buf[0..4].* = b20_token.selectorOf(.approve);
                cd_buf[4 + 12 .. 4 + 32].* = spender_bytes;
                std.mem.writeInt(u256, cd_buf[36..68], approve_amt, .big);
                cd_len = 68;
                expect_ok = arg_a < 4;
            },
            6 => {
                // transferFrom(from, to, amount)
                const from_i = arg_b;
                const to_bytes: [20]u8 = if (arg_a < 4) accts[arg_a].bytes else if (arg_a == 4) token_addr.bytes else ZERO_ADDR;
                cd_buf[0..4].* = b20_token.selectorOf(.transfer_from);
                cd_buf[4 + 12 .. 4 + 32].* = accts[from_i].bytes;
                cd_buf[36 + 12 .. 36 + 32].* = to_bytes;
                std.mem.writeInt(u256, cd_buf[68..100], raw_amt, .big);
                cd_len = 100;
                const allow = model.allowances[from_i][caller_i];
                const allow_ok = allow == std.math.maxInt(u256) or allow >= raw_amt;
                expect_ok = !model.paused_transfer and arg_a < 4 and allow_ok and model.balances[from_i] >= raw_amt;
            },
            7 => {
                // pause([feat_idx])
                cd_buf[0..4].* = b20_token.selectorOf(.pause);
                cd_buf[4 + 31] = 0x20;
                cd_buf[36 + 31] = 1;
                cd_buf[68 + 31] = feat_idx;
                cd_len = 100;
                expect_ok = model.has_pause[caller_i];
            },
            else => {
                // unpause([feat_idx])
                cd_buf[0..4].* = b20_token.selectorOf(.unpause);
                cd_buf[4 + 31] = 0x20;
                cd_buf[36 + 31] = 1;
                cd_buf[68 + 31] = feat_idx;
                cd_len = 100;
                expect_ok = model.has_unpause[caller_i];
            },
        }

        const res = try executor.executeBaseFromState(&host, &db, 55_000_010, 8453, ts, .{
            .sender = accts[caller_i],
            .envelope = &env_buf,
            .gas_limit = 300_000,
            .base_fee = 0,
            .nonce = nonces[caller_i],
            .to = token_addr,
            .input = cd_buf[0..cd_len],
        }, constants.SEQUENCER_FEE_VAULT_ADDRESS);
        nonces[caller_i] += 1;

        const expected_outcome: deposits.Outcome = if (expect_ok) .success else .revert;
        try std.testing.expectEqual(expected_outcome, res.outcome);

        // Apply state transition to reference model only on success.
        if (expect_ok) {
            switch (op) {
                0 => {
                    const target_i = arg_a % 4;
                    const slice = model.roleSlice(role_idx);
                    if (!slice[target_i]) {
                        slice[target_i] = true;
                        if (role_idx == 4) model.admin_count += 1;
                    }
                },
                1 => {
                    const target_i = arg_a % 4;
                    const slice = model.roleSlice(role_idx);
                    if (slice[target_i]) {
                        slice[target_i] = false;
                        if (role_idx == 4) model.admin_count -= 1;
                    }
                },
                2 => {
                    model.balances[arg_a] += raw_amt;
                    model.total_supply += raw_amt;
                },
                3 => {
                    model.balances[caller_i] -= raw_amt;
                    model.total_supply -= raw_amt;
                },
                4 => {
                    model.balances[caller_i] -= raw_amt;
                    model.balances[arg_a] += raw_amt;
                },
                5 => {
                    const approve_amt: u256 = if ((input[idx + 3] & 0x80) != 0) std.math.maxInt(u256) else raw_amt;
                    model.allowances[caller_i][arg_a] = approve_amt;
                },
                6 => {
                    const from_i = arg_b;
                    model.balances[from_i] -= raw_amt;
                    model.balances[arg_a] += raw_amt;
                    if (model.allowances[from_i][caller_i] != std.math.maxInt(u256)) {
                        model.allowances[from_i][caller_i] -= raw_amt;
                    }
                },
                7 => switch (feat_idx) {
                    0 => model.paused_transfer = true,
                    1 => model.paused_mint = true,
                    else => model.paused_burn = true,
                },
                else => switch (feat_idx) {
                    0 => model.paused_transfer = false,
                    1 => model.paused_mint = false,
                    else => model.paused_burn = false,
                },
            }
        }

        // Assert exact total supply conservation & full balance/allowance parity after EVERY step!
        var sum_balances: u256 = 0;
        for (0..4) |i| {
            const db_bal = try db.get_storage(token_addr.bytes, b20_core.balanceSlot(accts[i].bytes));
            try std.testing.expectEqual(model.balances[i], db_bal);
            sum_balances += db_bal;
            for (0..4) |j| {
                const db_allow = try db.get_storage(token_addr.bytes, b20_core.allowanceSlot(accts[i].bytes, accts[j].bytes));
                try std.testing.expectEqual(model.allowances[i][j], db_allow);
            }
        }
        const self_bal = try db.get_storage(token_addr.bytes, b20_core.balanceSlot(token_addr.bytes));
        try std.testing.expectEqual(@as(u256, 0), self_bal);
        const db_supply = try db.get_storage(token_addr.bytes, b20_core.SLOT_TOTAL_SUPPLY);
        try std.testing.expectEqual(model.total_supply, db_supply);
        try std.testing.expectEqual(db_supply, sum_balances);
        try std.testing.expectEqual(@as(usize, 0), db.snapshot_depth());
    }
}

// ============================================================================
// 4. Base Native B20 Adversarial Calldata Fuzzer
// ============================================================================

pub fn fuzzBaseNativeB20AdversarialCalldata(_: void, input: []const u8) anyerror!void {
    const allocator = fuzz_alloc.get();
    var db = Database.init(allocator);
    defer db.deinit();
    var db_host = DbStatefulHost{ .db = &db };

    const admin_addr = makeAddr(0xAD, 1);
    const spec = NATIVE_SPECS[readIntAt(u8, input, 0) % NATIVE_SPECS.len];
    const cfg = native.Config{ .spec = spec, .activation_admin = admin_addr };

    // Pre-activate both B20 variants and initialize one asset + one stablecoin token so token dispatch runs deeply.
    try db.set_storage(activation.ADDRESS, activation.featureSlot(ctx_mod.u256Word(activation.FEATURE_B20_ASSET)), 1);
    try db.set_storage(activation.ADDRESS, activation.featureSlot(ctx_mod.u256Word(activation.FEATURE_B20_STABLECOIN)), 1);

    const salt_a: [32]u8 = @splat(0x31);
    const salt_s: [32]u8 = @splat(0x32);
    const asset_addr = b20_factory.tokenAddress(.asset, admin_addr, &salt_a);
    const stable_addr = b20_factory.tokenAddress(.stablecoin, admin_addr, &salt_s);
    const uninit_addr = b20_factory.tokenAddress(.asset, admin_addr, &@as([32]u8, @splat(0x99)));

    const create_a = try encodeCreateB20Asset(allocator, salt_a, "AdvAsset", "AADV", admin_addr, 8);
    defer allocator.free(create_a);
    const ca_out = (try execChecked(allocator, &db_host, &cfg, .{
        .kind = .call,
        .address = b20_factory.ADDRESS,
        .caller = admin_addr,
        .origin = admin_addr,
        .value = 0,
        .is_static = false,
        .gas_limit = 500_000,
        .chain_id = 8453,
        .timestamp = 1_750_000_000,
        .input = create_a,
        .allocator = allocator,
        .host = db_host.statefulHost(),
    })).?;
    defer freeOutput(allocator, ca_out);
    try std.testing.expectEqual(ctx_mod.Status.success, ca_out.status);

    const create_s = try encodeCreateB20Stablecoin(allocator, salt_s, "AdvUSD", "AUSD", admin_addr, "USD");
    defer allocator.free(create_s);
    const cs_out = (try execChecked(allocator, &db_host, &cfg, .{
        .kind = .call,
        .address = b20_factory.ADDRESS,
        .caller = admin_addr,
        .origin = admin_addr,
        .value = 0,
        .is_static = false,
        .gas_limit = 500_000,
        .chain_id = 8453,
        .timestamp = 1_750_000_000,
        .input = create_s,
        .allocator = allocator,
        .host = db_host.statefulHost(),
    })).?;
    defer freeOutput(allocator, cs_out);
    try std.testing.expectEqual(ctx_mod.Status.success, cs_out.status);

    const flags = readIntAt(u8, input, 1);
    const is_static = (flags & 1) != 0;
    const value: u256 = if ((flags & 2) != 0) readIntAt(u64, input, 2) | 1 else 0;
    const gas_limit: u64 = readIntAt(u32, input, 10) % 400_000;
    const target_idx = (flags >> 2) % 4;
    const target = switch (target_idx) {
        0 => b20_factory.ADDRESS,
        1 => asset_addr,
        2 => stable_addr,
        else => uninit_addr,
    };

    // 1. Raw adversarial calldata directly.
    const raw_out = (try execChecked(allocator, &db_host, &cfg, .{
        .kind = if (is_static) .staticcall else .call,
        .address = target,
        .caller = admin_addr,
        .origin = admin_addr,
        .value = value,
        .is_static = is_static,
        .gas_limit = gas_limit,
        .chain_id = 8453,
        .timestamp = 1_750_000_000,
        .input = input,
        .allocator = allocator,
        .host = db_host.statefulHost(),
    })).?;
    defer freeOutput(allocator, raw_out);

    // 2. Selector-prefixed mutated calldata (valid factory or token selector + arbitrary tail).
    const tail = if (input.len > 4) input[4..] else input;
    var mutated = std.ArrayList(u8).empty;
    defer mutated.deinit(allocator);
    const sel: [4]u8 = if (target_idx == 0)
        b20_factory.FUNCTIONS[readIntAt(u8, input, 14) % b20_factory.FUNCTIONS.len].selector
    else
        b20_token.FUNCTIONS[readIntAt(u8, input, 14) % b20_token.FUNCTIONS.len].selector;
    try mutated.appendSlice(allocator, &sel);
    try mutated.appendSlice(allocator, tail);

    const mut_out = (try execChecked(allocator, &db_host, &cfg, .{
        .kind = if (is_static) .staticcall else .call,
        .address = target,
        .caller = admin_addr,
        .origin = admin_addr,
        .value = 0,
        .is_static = is_static,
        .gas_limit = gas_limit,
        .chain_id = 8453,
        .timestamp = 1_750_000_000,
        .input = mutated.items,
        .allocator = allocator,
        .host = db_host.statefulHost(),
    })).?;
    defer freeOutput(allocator, mut_out);
}

// ============================================================================
// 5. Base Native PolicyRegistry V1/V2/V3 Fuzzer
// ============================================================================

fn policySelector(tag: policy.Tag) [4]u8 {
    for (&policy.FUNCTIONS) |*f| {
        if (f.tag == tag) return f.selector;
    }
    unreachable;
}

pub fn fuzzBaseNativePolicyRegistryV3(_: void, input: []const u8) anyerror!void {
    const allocator = fuzz_alloc.get();
    var db = Database.init(allocator);
    defer db.deinit();
    var db_host = DbStatefulHost{ .db = &db };

    const spec = NATIVE_SPECS[readIntAt(u8, input, 0) % NATIVE_SPECS.len];
    const admin_a = makeAddr(0xCA, 1);
    const admin_b = makeAddr(0xCA, 2);
    const user_a = makeAddr(0xCB, 1);
    const user_b = makeAddr(0xCB, 2);
    const cfg = native.Config{ .spec = spec, .activation_admin = admin_a };

    // Activate FEATURE_POLICY_REGISTRY in storage.
    try db.set_storage(activation.ADDRESS, activation.featureSlot(ctx_mod.u256Word(activation.FEATURE_POLICY_REGISTRY)), 1);

    // 1. Built-in policies ALWAYS_ALLOW_ID (0) and ALWAYS_BLOCK_ID ((1<<56)|1).
    for ([_]struct { id: u64, auth: bool }{
        .{ .id = policy.ALWAYS_ALLOW_ID, .auth = true },
        .{ .id = policy.ALWAYS_BLOCK_ID, .auth = false },
    }) |b| {
        var q_cd: [4 + 64]u8 = @splat(0);
        q_cd[0..4].* = policySelector(.is_authorized);
        std.mem.writeInt(u64, q_cd[4 + 24 .. 4 + 32], b.id, .big);
        q_cd[36 + 12 .. 36 + 32].* = user_a;
        const out = (try execChecked(allocator, &db_host, &cfg, .{
            .kind = .staticcall,
            .address = policy.ADDRESS,
            .caller = user_a,
            .origin = user_a,
            .value = 0,
            .is_static = true,
            .gas_limit = 100_000,
            .chain_id = 8453,
            .timestamp = 1_750_000_000,
            .input = &q_cd,
            .allocator = allocator,
            .host = db_host.statefulHost(),
        })).?;
        defer freeOutput(allocator, out);
        try std.testing.expectEqual(ctx_mod.Status.success, out.status);
        try std.testing.expectEqual(@as(u8, @intFromBool(b.auth)), out.output[31]);
    }

    // 2. Create allowlist policy (id_allow) and blocklist policy (id_block).
    var cp_cd: [4 + 64]u8 = @splat(0);
    cp_cd[0..4].* = policySelector(.create_policy);
    cp_cd[4 + 12 .. 4 + 32].* = admin_a;
    cp_cd[36 + 31] = policy.TYPE_ALLOWLIST;
    const allow_out = (try execChecked(allocator, &db_host, &cfg, .{
        .kind = .call,
        .address = policy.ADDRESS,
        .caller = admin_a,
        .origin = admin_a,
        .value = 0,
        .is_static = false,
        .gas_limit = 300_000,
        .chain_id = 8453,
        .timestamp = 1_750_000_000,
        .input = &cp_cd,
        .allocator = allocator,
        .host = db_host.statefulHost(),
    })).?;
    defer freeOutput(allocator, allow_out);
    try std.testing.expectEqual(ctx_mod.Status.success, allow_out.status);
    const id_allow = std.mem.readInt(u64, allow_out.output[24..32], .big);

    cp_cd[36 + 31] = policy.TYPE_BLOCKLIST;
    const block_out = (try execChecked(allocator, &db_host, &cfg, .{
        .kind = .call,
        .address = policy.ADDRESS,
        .caller = admin_a,
        .origin = admin_a,
        .value = 0,
        .is_static = false,
        .gas_limit = 300_000,
        .chain_id = 8453,
        .timestamp = 1_750_000_000,
        .input = &cp_cd,
        .allocator = allocator,
        .host = db_host.statefulHost(),
    })).?;
    defer freeOutput(allocator, block_out);
    try std.testing.expectEqual(ctx_mod.Status.success, block_out.status);
    const id_block = std.mem.readInt(u64, block_out.output[24..32], .big);

    // Add user_a to allowlist and user_b to blocklist.
    const in_allow_a = (readIntAt(u8, input, 1) & 1) != 0;
    const in_block_a = (readIntAt(u8, input, 1) & 2) != 0;
    if (in_allow_a) {
        var upd_cd: [4 + 5 * 32]u8 = @splat(0);
        upd_cd[0..4].* = policySelector(.update_allowlist);
        std.mem.writeInt(u64, upd_cd[4 + 24 .. 4 + 32], id_allow, .big);
        upd_cd[36 + 31] = 1; // add = true
        upd_cd[68 + 31] = 0x60;
        upd_cd[100 + 31] = 1;
        upd_cd[132 + 12 .. 132 + 32].* = user_a;
        const u_out = (try execChecked(allocator, &db_host, &cfg, .{
            .kind = .call,
            .address = policy.ADDRESS,
            .caller = admin_a,
            .origin = admin_a,
            .value = 0,
            .is_static = false,
            .gas_limit = 300_000,
            .chain_id = 8453,
            .timestamp = 1_750_000_000,
            .input = &upd_cd,
            .allocator = allocator,
            .host = db_host.statefulHost(),
        })).?;
        defer freeOutput(allocator, u_out);
        try std.testing.expectEqual(ctx_mod.Status.success, u_out.status);
    }
    if (in_block_a) {
        var upd_cd: [4 + 5 * 32]u8 = @splat(0);
        upd_cd[0..4].* = policySelector(.update_blocklist);
        std.mem.writeInt(u64, upd_cd[4 + 24 .. 4 + 32], id_block, .big);
        upd_cd[36 + 31] = 1; // add = true
        upd_cd[68 + 31] = 0x60;
        upd_cd[100 + 31] = 1;
        upd_cd[132 + 12 .. 132 + 32].* = user_a;
        const u_out = (try execChecked(allocator, &db_host, &cfg, .{
            .kind = .call,
            .address = policy.ADDRESS,
            .caller = admin_a,
            .origin = admin_a,
            .value = 0,
            .is_static = false,
            .gas_limit = 300_000,
            .chain_id = 8453,
            .timestamp = 1_750_000_000,
            .input = &upd_cd,
            .allocator = allocator,
            .host = db_host.statefulHost(),
        })).?;
        defer freeOutput(allocator, u_out);
        try std.testing.expectEqual(ctx_mod.Status.success, u_out.status);
    }

    // 3. Cobalt V2 composite (UNION/INTERSECT) and Denim V3 inverted policy IDs.
    const use_union = (readIntAt(u8, input, 1) & 4) != 0;
    const invert_first = spec.isAtLeast(.DENIM) and (readIntAt(u8, input, 1) & 8) != 0;
    var child0 = id_allow;
    if (invert_first) {
        var inv_cd: [36]u8 = @splat(0);
        inv_cd[0..4].* = policySelector(.inverted_policy_id);
        std.mem.writeInt(u64, inv_cd[4 + 24 .. 4 + 32], id_allow, .big);
        const inv_out = (try execChecked(allocator, &db_host, &cfg, .{
            .kind = .staticcall,
            .address = policy.ADDRESS,
            .caller = admin_a,
            .origin = admin_a,
            .value = 0,
            .is_static = true,
            .gas_limit = 100_000,
            .chain_id = 8453,
            .timestamp = 1_750_000_000,
            .input = &inv_cd,
            .allocator = allocator,
            .host = db_host.statefulHost(),
        })).?;
        defer freeOutput(allocator, inv_out);
        try std.testing.expectEqual(ctx_mod.Status.success, inv_out.status);
        child0 = std.mem.readInt(u64, inv_out.output[24..32], .big);
        try std.testing.expectEqual(id_allow ^ (@as(u64, 1) << 63), child0);
    } else if (spec.isBefore(.DENIM)) {
        // Pre-Denim must reject invertedPolicyId.
        var inv_cd: [36]u8 = @splat(0);
        inv_cd[0..4].* = policySelector(.inverted_policy_id);
        std.mem.writeInt(u64, inv_cd[4 + 24 .. 4 + 32], id_allow, .big);
        const inv_out = (try execChecked(allocator, &db_host, &cfg, .{
            .kind = .staticcall,
            .address = policy.ADDRESS,
            .caller = admin_a,
            .origin = admin_a,
            .value = 0,
            .is_static = true,
            .gas_limit = 100_000,
            .chain_id = 8453,
            .timestamp = 1_750_000_000,
            .input = &inv_cd,
            .allocator = allocator,
            .host = db_host.statefulHost(),
        })).?;
        defer freeOutput(allocator, inv_out);
        try std.testing.expectEqual(ctx_mod.Status.revert, inv_out.status);
    }

    var comp_cd: [4 + 6 * 32]u8 = @splat(0);
    comp_cd[0..4].* = policySelector(.create_composite_policy);
    comp_cd[4 + 12 .. 4 + 32].* = admin_b;
    comp_cd[36 + 31] = if (use_union) policy.TYPE_UNION else policy.TYPE_INTERSECT;
    comp_cd[68 + 31] = 0x60;
    comp_cd[100 + 31] = 2;
    std.mem.writeInt(u64, comp_cd[132 + 24 .. 132 + 32], child0, .big);
    std.mem.writeInt(u64, comp_cd[164 + 24 .. 164 + 32], id_block, .big);

    const comp_out = (try execChecked(allocator, &db_host, &cfg, .{
        .kind = .call,
        .address = policy.ADDRESS,
        .caller = admin_a,
        .origin = admin_a,
        .value = 0,
        .is_static = false,
        .gas_limit = 400_000,
        .chain_id = 8453,
        .timestamp = 1_750_000_000,
        .input = &comp_cd,
        .allocator = allocator,
        .host = db_host.statefulHost(),
    })).?;
    defer freeOutput(allocator, comp_out);

    if (spec.isBefore(.COBALT)) {
        try std.testing.expectEqual(ctx_mod.Status.revert, comp_out.status);
    } else {
        try std.testing.expectEqual(ctx_mod.Status.success, comp_out.status);
        const comp_id = std.mem.readInt(u64, comp_out.output[24..32], .big);

        const auth0 = if (invert_first) !in_allow_a else in_allow_a;
        const auth1 = !in_block_a;
        const expected_comp_auth = if (use_union) (auth0 or auth1) else (auth0 and auth1);

        var q_cd: [4 + 64]u8 = @splat(0);
        q_cd[0..4].* = policySelector(.is_authorized);
        std.mem.writeInt(u64, q_cd[4 + 24 .. 4 + 32], comp_id, .big);
        q_cd[36 + 12 .. 36 + 32].* = user_a;
        const q_out = (try execChecked(allocator, &db_host, &cfg, .{
            .kind = .staticcall,
            .address = policy.ADDRESS,
            .caller = user_b,
            .origin = user_b,
            .value = 0,
            .is_static = true,
            .gas_limit = 100_000,
            .chain_id = 8453,
            .timestamp = 1_750_000_000,
            .input = &q_cd,
            .allocator = allocator,
            .host = db_host.statefulHost(),
        })).?;
        defer freeOutput(allocator, q_out);
        try std.testing.expectEqual(ctx_mod.Status.success, q_out.status);
        try std.testing.expectEqual(@as(u8, @intFromBool(expected_comp_auth)), q_out.output[31]);
    }

    // 4. Adversarial raw & selector-mutated calldata into PolicyRegistry.
    const is_static = (readIntAt(u8, input, 2) & 1) != 0;
    const value: u256 = if ((readIntAt(u8, input, 2) & 2) != 0) 1 else 0;
    const gas_limit: u64 = readIntAt(u32, input, 3) % 300_000;

    const raw_out = (try execChecked(allocator, &db_host, &cfg, .{
        .kind = if (is_static) .staticcall else .call,
        .address = policy.ADDRESS,
        .caller = admin_a,
        .origin = admin_a,
        .value = value,
        .is_static = is_static,
        .gas_limit = gas_limit,
        .chain_id = 8453,
        .timestamp = 1_750_000_000,
        .input = input,
        .allocator = allocator,
        .host = db_host.statefulHost(),
    })).?;
    defer freeOutput(allocator, raw_out);

    var mutated = std.ArrayList(u8).empty;
    defer mutated.deinit(allocator);
    const sel = policy.FUNCTIONS[readIntAt(u8, input, 7) % policy.FUNCTIONS.len].selector;
    try mutated.appendSlice(allocator, &sel);
    try mutated.appendSlice(allocator, if (input.len > 4) input[4..] else input);
    const mut_out = (try execChecked(allocator, &db_host, &cfg, .{
        .kind = if (is_static) .staticcall else .call,
        .address = policy.ADDRESS,
        .caller = admin_a,
        .origin = admin_a,
        .value = 0,
        .is_static = is_static,
        .gas_limit = gas_limit,
        .chain_id = 8453,
        .timestamp = 1_750_000_000,
        .input = mutated.items,
        .allocator = allocator,
        .host = db_host.statefulHost(),
    })).?;
    defer freeOutput(allocator, mut_out);
}

// ============================================================================
// 6. Base Native TxContext & NonceManager Fuzzer
// ============================================================================

pub fn fuzzBaseNativeTxContextAndNonceManager(_: void, input: []const u8) anyerror!void {
    const allocator = fuzz_alloc.get();
    var db = Database.init(allocator);
    defer db.deinit();
    var db_host = DbStatefulHost{ .db = &db };

    const origin = makeAddr(0x09, readIntAt(u8, input, 0) | 1);
    const acct_a = makeAddr(0x11, 1);
    const acct_b = makeAddr(0x11, 2);

    // 1. Pre-Cobalt specs (JOVIAN, AZUL, BERYL) return null for both precompiles.
    for ([_]OpSpecId{ .JOVIAN, .AZUL, .BERYL }) |pre_spec| {
        const pre_cfg = native.Config{ .spec = pre_spec };
        try std.testing.expect((try execChecked(allocator, &db_host, &pre_cfg, .{
            .kind = .staticcall,
            .address = tx_context.TX_CONTEXT_ADDRESS,
            .caller = origin,
            .origin = origin,
            .value = 0,
            .is_static = true,
            .gas_limit = 50_000,
            .chain_id = 8453,
            .timestamp = 1_750_000_000,
            .input = &tx_context.SELECTOR_GET_TRANSACTION_SENDER,
            .allocator = allocator,
            .host = db_host.statefulHost(),
        })) == null);
        try std.testing.expect((try execChecked(allocator, &db_host, &pre_cfg, .{
            .kind = .staticcall,
            .address = tx_context.NONCE_MANAGER_ADDRESS,
            .caller = origin,
            .origin = origin,
            .value = 0,
            .is_static = true,
            .gas_limit = 50_000,
            .chain_id = 8453,
            .timestamp = 1_750_000_000,
            .input = &tx_context.SELECTOR_GET_NONCE,
            .allocator = allocator,
            .host = db_host.statefulHost(),
        })) == null);
    }

    const spec = COBALT_SPECS[readIntAt(u8, input, 1) % COBALT_SPECS.len];
    const cfg = native.Config{ .spec = spec };

    // 2. TxContext: fallback to origin when transient slots are 0, then custom transient values.
    const txc_sels = [_][4]u8{
        tx_context.SELECTOR_GET_TRANSACTION_SENDER,
        tx_context.SELECTOR_GET_TRANSACTION_PAYER,
        tx_context.SELECTOR_GET_TRANSACTION_SENDER_ACTOR_ID,
    };
    for (txc_sels, 0..) |sel, slot_i| {
        const out_zero = (try execChecked(allocator, &db_host, &cfg, .{
            .kind = .staticcall,
            .address = tx_context.TX_CONTEXT_ADDRESS,
            .caller = acct_a,
            .origin = origin,
            .value = 0,
            .is_static = true,
            .gas_limit = 50_000,
            .chain_id = 8453,
            .timestamp = 1_750_000_000,
            .input = &sel,
            .allocator = allocator,
            .host = db_host.statefulHost(),
        })).?;
        defer freeOutput(allocator, out_zero);
        try std.testing.expectEqual(ctx_mod.Status.success, out_zero.status);
        try std.testing.expectEqual(@as(u64, 3), out_zero.gas_used);
        try std.testing.expectEqualSlices(u8, &ctx_mod.addressWord(origin), out_zero.output);

        const raw_val = readIntAt(u256, input, 2 + slot_i * 8) | 1;
        try db.set_transient_storage(tx_context.TX_CONTEXT_ADDRESS, @intCast(slot_i), raw_val);
        const out_set = (try execChecked(allocator, &db_host, &cfg, .{
            .kind = .staticcall,
            .address = tx_context.TX_CONTEXT_ADDRESS,
            .caller = acct_a,
            .origin = origin,
            .value = 0,
            .is_static = true,
            .gas_limit = 50_000,
            .chain_id = 8453,
            .timestamp = 1_750_000_000,
            .input = &sel,
            .allocator = allocator,
            .host = db_host.statefulHost(),
        })).?;
        defer freeOutput(allocator, out_set);
        try std.testing.expectEqual(ctx_mod.Status.success, out_set.status);
        const expected_word = if (slot_i == 2)
            ctx_mod.u256Word(raw_val)
        else
            ctx_mod.u256Word(raw_val & std.math.maxInt(u160));
        try std.testing.expectEqualSlices(u8, &expected_word, out_set.output);
    }

    // 3. NonceManager: key=0 always reverts with SELECTOR_PROTOCOL_NONCE_NOT_SUPPORTED.
    var nm_cd: [4 + 64]u8 = @splat(0);
    nm_cd[0..4].* = tx_context.SELECTOR_GET_NONCE;
    nm_cd[4 + 12 .. 4 + 32].* = acct_a;
    {
        const out_k0 = (try execChecked(allocator, &db_host, &cfg, .{
            .kind = .staticcall,
            .address = tx_context.NONCE_MANAGER_ADDRESS,
            .caller = origin,
            .origin = origin,
            .value = 0,
            .is_static = true,
            .gas_limit = 50_000,
            .chain_id = 8453,
            .timestamp = 1_750_000_000,
            .input = &nm_cd,
            .allocator = allocator,
            .host = db_host.statefulHost(),
        })).?;
        defer freeOutput(allocator, out_k0);
        try std.testing.expectEqual(ctx_mod.Status.revert, out_k0.status);
        try std.testing.expectEqualSlices(u8, &tx_context.SELECTOR_PROTOCOL_NONCE_NOT_SUPPORTED, out_k0.output);
    }

    // Keyed nonce monotonicity across steps and isolation between accounts & keys.
    const key1: u256 = readIntAt(u64, input, 26) | 1;
    const key2: u256 = key1 +% 1 + @as(u256, if (key1 == std.math.maxInt(u256)) 1 else 0);
    var expected_nonce: u64 = 0;
    for (0..4) |s| {
        const delta: u64 = @as(u64, readIntAt(u8, input, 34 + s) % 17) + 1;
        expected_nonce +|= delta;
        try db.set_storage(tx_context.NONCE_MANAGER_ADDRESS, tx_context.nonceSlot(acct_a, key1), expected_nonce);

        std.mem.writeInt(u256, nm_cd[36..68], key1, .big);
        const out_n = (try execChecked(allocator, &db_host, &cfg, .{
            .kind = .staticcall,
            .address = tx_context.NONCE_MANAGER_ADDRESS,
            .caller = origin,
            .origin = origin,
            .value = 0,
            .is_static = true,
            .gas_limit = 50_000,
            .chain_id = 8453,
            .timestamp = 1_750_000_000,
            .input = &nm_cd,
            .allocator = allocator,
            .host = db_host.statefulHost(),
        })).?;
        defer freeOutput(allocator, out_n);
        try std.testing.expectEqual(ctx_mod.Status.success, out_n.status);
        try std.testing.expectEqual(expected_nonce, std.mem.readInt(u64, out_n.output[24..32], .big));
    }

    // Distinct account/key remains 0 (no slot collision).
    nm_cd[4 + 12 .. 4 + 32].* = acct_b;
    std.mem.writeInt(u256, nm_cd[36..68], key2, .big);
    {
        const out_other = (try execChecked(allocator, &db_host, &cfg, .{
            .kind = .staticcall,
            .address = tx_context.NONCE_MANAGER_ADDRESS,
            .caller = origin,
            .origin = origin,
            .value = 0,
            .is_static = true,
            .gas_limit = 50_000,
            .chain_id = 8453,
            .timestamp = 1_750_000_000,
            .input = &nm_cd,
            .allocator = allocator,
            .host = db_host.statefulHost(),
        })).?;
        defer freeOutput(allocator, out_other);
        try std.testing.expectEqual(ctx_mod.Status.success, out_other.status);
        try std.testing.expectEqual(@as(u64, 0), std.mem.readInt(u64, out_other.output[24..32], .big));
    }

    // 4. Adversarial calldata into both TxContext and NonceManager.
    const is_static = (readIntAt(u8, input, 38) & 1) != 0;
    const value: u256 = if ((readIntAt(u8, input, 38) & 2) != 0) 1 else 0;
    const gas_limit: u64 = readIntAt(u16, input, 39);
    for ([_][20]u8{ tx_context.TX_CONTEXT_ADDRESS, tx_context.NONCE_MANAGER_ADDRESS }) |target| {
        const out = (try execChecked(allocator, &db_host, &cfg, .{
            .kind = if (is_static) .staticcall else .call,
            .address = target,
            .caller = origin,
            .origin = origin,
            .value = value,
            .is_static = is_static,
            .gas_limit = gas_limit,
            .chain_id = 8453,
            .timestamp = 1_750_000_000,
            .input = input,
            .allocator = allocator,
            .host = db_host.statefulHost(),
        })).?;
        defer freeOutput(allocator, out);
    }
}

// ============================================================================
// Corpus Test Blocks
// ============================================================================

test "fuzz Base native ABI codec" {
    const z64: [64]u8 = @splat(0);
    const ff64: [64]u8 = @splat(0xff);
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzBaseNativeAbiCodec), .{
        .corpus = &.{
            "",
            "\x04\x02\x00\x01\x0c\x0d",
            &z64,
            &ff64,
            "\x09\x03\x00\x01\x02\x03\x04\x05\x06\x07\x08\x09\x0a\x0b\x0c\x0d\x0e\x0f\x10",
        },
    });
}

test "fuzz Base native activation and routing" {
    const z40: [40]u8 = @splat(0);
    const beryl_seed = [_]u8{ 0x02, 0x11, 0x22, 0x33 } ++ @as([36]u8, @splat(0x05));
    const cobalt_seed = [_]u8{ 0x03, 0xaa, 0xbb, 0xcc } ++ @as([36]u8, @splat(0x07));
    const denim_seed = [_]u8{ 0x04, 0x01, 0x02, 0x03 } ++ @as([36]u8, @splat(0x03));
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzBaseNativeActivationAndRouting), .{
        .corpus = &.{
            "",
            &z40,
            &beryl_seed,
            &cobalt_seed,
            &denim_seed,
        },
    });
}

test "fuzz Base native B20 token stateful model" {
    // Seed 0: asset token: grant MINT/BURN/PAUSE/UNPAUSE -> mint -> transfer -> self-transfer -> approve -> transferFrom -> burn -> pause/unpause
    const asset_seq = [_]u8{
        0x00, // asset variant
        0x00, 0x00, 0x00, 0x00, // grantRole(MINT, acct0) by acct0
        0x00, 0x00, 0x01, 0x00, // grantRole(BURN, acct0) by acct0
        0x00, 0x00, 0x02, 0x00, // grantRole(PAUSE, acct0) by acct0
        0x00, 0x00, 0x03, 0x00, // grantRole(UNPAUSE, acct0) by acct0
        0x02, 0x00, 0x50, 0x05, // mint(acct0, 805) by acct0
        0x04, 0x04, 0x10, 0x00, // transfer(acct1, 160) by acct0
        0x04, 0x10, 0x05, 0x00, // transfer(token_addr, 50) -> V3 self-receiver revert
        0x05, 0x04, 0x20, 0x00, // approve(acct1, 320) by acct0
        0x06, 0x09, 0x0a, 0x00, // transferFrom(acct0, acct2, 100) by acct1
        0x03, 0x00, 0x05, 0x00, // burn(50) by acct0
        0x07, 0x00, 0x00, 0x00, // pause(transfer) by acct0
        0x04, 0x04, 0x01, 0x00, // transfer while paused -> revert
        0x08, 0x00, 0x00, 0x00, // unpause(transfer) by acct0
        0x01, 0x00, 0x04, 0x00, // revokeRole(DEFAULT_ADMIN, acct0) -> last admin revert
    };
    // Seed 1: stablecoin variant with same sequence
    var stable_seq = asset_seq;
    stable_seq[0] = 0x01;
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzBaseNativeB20TokenModel), .{
        .corpus = &.{
            "",
            &asset_seq,
            &stable_seq,
            "\x00\x02\x01\x10\x05\x04\x05\x20\x00\x05\x00\xff\xff",
        },
    });
}

test "fuzz Base native B20 adversarial calldata" {
    const z32: [32]u8 = @splat(0);
    const ff32: [32]u8 = @splat(0xff);
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzBaseNativeB20AdversarialCalldata), .{
        .corpus = &.{
            "",
            &z32,
            &ff32,
            "\x02\x05\x00\x00\x00\x00\x00\x00\x00\x00\x00\x05\x00\x00\x0f\xaa\xbb\xcc",
            "\x01\x09\x00\x00\x00\x00\x00\x00\x00\x00\x00\x05\x00\x00\x1d\x00\x00\x00",
        },
    });
}

test "fuzz Base native PolicyRegistry V3" {
    const beryl_p = [_]u8{ 0x00, 0x03, 0x00, 0x00, 0x04, 0x00, 0x00, 0x05, 0xaa, 0xbb };
    const cobalt_p = [_]u8{ 0x01, 0x05, 0x01, 0x00, 0x04, 0x00, 0x00, 0x0b, 0x00, 0x00 };
    const denim_p = [_]u8{ 0x02, 0x0f, 0x00, 0x00, 0x04, 0x00, 0x00, 0x10, 0xff, 0xff };
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzBaseNativePolicyRegistryV3), .{
        .corpus = &.{
            "",
            &beryl_p,
            &cobalt_p,
            &denim_p,
        },
    });
}

test "fuzz Base native TxContext and NonceManager" {
    const z48: [48]u8 = @splat(0);
    const s48: [48]u8 = @splat(0x03);
    const ff48: [48]u8 = @splat(0xff);
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzBaseNativeTxContextAndNonceManager), .{
        .corpus = &.{
            "",
            &z48,
            &s48,
            &ff48,
        },
    });
}
