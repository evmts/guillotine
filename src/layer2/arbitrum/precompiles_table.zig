//! ArbAddressTable (0x66): the address registry and its RLP compression.

const std = @import("std");
const primitives = @import("voltaire");
const Address = primitives.Address;
const abi = @import("abi.zig");
const sys = @import("precompiles_sys.zig");

const Result = sys.Result;
const PrecompileContext = sys.PrecompileContext;
const GAS_TABLE_LOOKUP = sys.GAS_TABLE_LOOKUP;
const GAS_STATE_WRITE = sys.GAS_STATE_WRITE;

pub const SEL_ADDRESS_EXISTS = abi.selector("addressExists(address)");
pub const SEL_COMPRESS = abi.selector("compress(address)");
pub const SEL_DECOMPRESS = abi.selector("decompress(bytes,uint256)");
pub const SEL_LOOKUP = abi.selector("lookup(address)");
pub const SEL_LOOKUP_INDEX = abi.selector("lookupIndex(uint256)");
pub const SEL_REGISTER = abi.selector("register(address)");
pub const SEL_SIZE = abi.selector("size()");

// ---------------------------------------------------------------------------
// ArbAddressTable (0x66)
// ---------------------------------------------------------------------------

pub fn executeArbAddressTable(
    ctx: *PrecompileContext,
    allocator: std.mem.Allocator,
    input: []const u8,
    gas_limit: u64,
) anyerror!Result {
    const sel = abi.readSelector(input) orelse return Result.fail(gas_limit);
    const args = input[4..];

    if (std.mem.eql(u8, &sel, &SEL_REGISTER)) {
        return handleAddressRegister(ctx, allocator, args, gas_limit);
    }
    if (std.mem.eql(u8, &sel, &SEL_COMPRESS)) {
        return handleAddressCompress(ctx, allocator, args, gas_limit);
    }
    if (std.mem.eql(u8, &sel, &SEL_DECOMPRESS)) {
        return handleAddressDecompress(ctx, allocator, args, gas_limit);
    }
    if (gas_limit < GAS_TABLE_LOOKUP) return Result.fail(gas_limit);

    if (std.mem.eql(u8, &sel, &SEL_ADDRESS_EXISTS)) {
        const addr = abi.readAddress(args, 0) orelse return Result.fail(gas_limit);
        return Result.ok(try abi.encodeBool(allocator, ctx.arbos.addressExists(addr)), GAS_TABLE_LOOKUP);
    }
    if (std.mem.eql(u8, &sel, &SEL_LOOKUP)) {
        const addr = abi.readAddress(args, 0) orelse return Result.fail(gas_limit);
        const idx = ctx.arbos.lookupAddress(addr) orelse return Result.fail(gas_limit);
        return Result.ok(try abi.encodeU256(allocator, idx), GAS_TABLE_LOOKUP);
    }
    if (std.mem.eql(u8, &sel, &SEL_LOOKUP_INDEX)) {
        const idx = abi.readU64(args, 0) orelse return Result.fail(gas_limit);
        const addr = ctx.arbos.lookupAddressIndex(idx) orelse return Result.fail(gas_limit);
        return Result.ok(try abi.encodeAddress(allocator, addr), GAS_TABLE_LOOKUP);
    }
    if (std.mem.eql(u8, &sel, &SEL_SIZE)) {
        return Result.ok(try abi.encodeU256(allocator, ctx.arbos.addressTableSize()), GAS_TABLE_LOOKUP);
    }
    return Result.fail(gas_limit);
}

fn handleAddressRegister(
    ctx: *PrecompileContext,
    allocator: std.mem.Allocator,
    args: []const u8,
    gas_limit: u64,
) anyerror!Result {
    const frame = ctx.currentFrame();
    if (frame.is_static or !frame.caller_known) return Result.fail(gas_limit);
    const addr = abi.readAddress(args, 0) orelse return Result.fail(gas_limit);
    const cost: u64 = if (ctx.arbos.addressExists(addr)) GAS_TABLE_LOOKUP else GAS_STATE_WRITE;
    if (gas_limit < cost) return Result.fail(gas_limit);
    const idx = try ctx.arbos.registerAddress(addr);
    return Result.ok(try abi.encodeU256(allocator, idx), cost);
}

/// RLP-compress an address matching Nitro `addressTable.Compress`:
/// - registered index `i`: RLP uint64 (`0x80` for 0, `[i]` for 1..127, `[0x80+len, be(i)]`)
/// - unregistered: `[0x94] ++ addr.bytes` (21 bytes)
fn handleAddressCompress(
    ctx: *PrecompileContext,
    allocator: std.mem.Allocator,
    args: []const u8,
    gas_limit: u64,
) anyerror!Result {
    if (gas_limit < GAS_TABLE_LOOKUP) return Result.fail(gas_limit);
    const addr = abi.readAddress(args, 0) orelse return Result.fail(gas_limit);
    var buf: [21]u8 = undefined;
    var len: usize = 0;
    if (ctx.arbos.lookupAddress(addr)) |idx| {
        len = encodeRlpU64(&buf, idx);
    } else {
        buf[0] = 0x94;
        @memcpy(buf[1..21], &addr.bytes);
        len = 21;
    }
    const encoded = abi.encodeDynamicBytes(allocator, buf[0..len]) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.Overflow => return Result.fail(gas_limit),
    };
    return Result.ok(encoded, GAS_TABLE_LOOKUP);
}

fn handleAddressDecompress(
    ctx: *PrecompileContext,
    allocator: std.mem.Allocator,
    args: []const u8,
    gas_limit: u64,
) anyerror!Result {
    if (gas_limit < GAS_TABLE_LOOKUP) return Result.fail(gas_limit);
    const buf = abi.readDynamicBytes(args, 0) orelse return Result.fail(gas_limit);
    const offset_u64 = abi.readU64(args, 1) orelse return Result.fail(gas_limit);
    const offset = std.math.cast(usize, offset_u64) orelse return Result.fail(gas_limit);
    if (offset >= buf.len) return Result.fail(gas_limit);

    const tag = buf[offset];
    if (tag == 0x94) {
        if (offset + 21 > buf.len) return Result.fail(gas_limit);
        const addr = Address{ .bytes = buf[offset + 1 .. offset + 21][0..20].* };
        return Result.ok(try abi.encodeWords(allocator, &.{ addr.toU256(), offset + 21 }), GAS_TABLE_LOOKUP);
    }
    const decoded = decodeRlpU64(buf, offset) orelse return Result.fail(gas_limit);
    const addr = ctx.arbos.lookupAddressIndex(decoded.value) orelse return Result.fail(gas_limit);
    return Result.ok(try abi.encodeWords(allocator, &.{ addr.toU256(), decoded.next_offset }), GAS_TABLE_LOOKUP);
}

pub fn encodeRlpU64(out: *[21]u8, value: u64) usize {
    if (value == 0) {
        out[0] = 0x80;
        return 1;
    }
    if (value < 0x80) {
        out[0] = @intCast(value);
        return 1;
    }
    var be: [8]u8 = undefined;
    std.mem.writeInt(u64, &be, value, .big);
    var start: usize = 0;
    while (start < 8 and be[start] == 0) : (start += 1) {}
    const n = 8 - start;
    out[0] = @intCast(0x80 + n);
    @memcpy(out[1 .. 1 + n], be[start..8]);
    return 1 + n;
}

pub fn decodeRlpU64(buf: []const u8, offset: usize) ?struct { value: u64, next_offset: usize } {
    if (offset >= buf.len) return null;
    const tag = buf[offset];
    if (tag == 0x80) return .{ .value = 0, .next_offset = offset + 1 };
    if (tag == 0x00) return null;
    if (tag < 0x80) return .{ .value = tag, .next_offset = offset + 1 };
    if (tag > 0x88) return null;
    const n: usize = tag - 0x80;
    if (offset + 1 + n > buf.len) return null;
    const first = buf[offset + 1];
    // Canonical RLP rejects leading zeros and single-byte encodings < 0x80.
    if (first == 0 or (n == 1 and first < 0x80)) return null;
    var val: u64 = 0;
    for (buf[offset + 1 .. offset + 1 + n]) |byte| {
        val = (val << 8) | byte;
    }
    return .{ .value = val, .next_offset = offset + 1 + n };
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;
const chain_config = @import("chain_config.zig");
const ArbOsState = @import("arbos_state.zig").ArbOsState;

fn noBalance(_: ?*anyopaque, _: Address) anyerror!u256 {
    return error.HostNotUsed;
}
fn noCode(_: ?*anyopaque, _: std.mem.Allocator, _: Address) anyerror![]u8 {
    return error.HostNotUsed;
}
fn noLog(_: ?*anyopaque, _: Address, _: []const u256, _: []const u8) anyerror!void {
    return error.HostNotUsed;
}
fn noAmount(_: ?*anyopaque, _: Address, _: u256) anyerror!void {
    return error.HostNotUsed;
}
/// The address table never reaches the host.
const NO_HOST = sys.HostCallbacks{
    .get_balance = noBalance,
    .get_code = noCode,
    .emit_log = noLog,
    .burn_balance = noAmount,
    .credit_balance = noAmount,
};

test "ArbAddressTable register, compress, and decompress RLP roundtrip" {
    var arbos = ArbOsState.init(testing.allocator, chain_config.ArbitrumConfig.ARBITRUM_ONE);
    defer arbos.deinit();
    var ctx = PrecompileContext{ .arbos = &arbos, .host = NO_HOST };
    const addr = Address.fromU256(0xDEADBEEF);

    // Unregistered compress yields 21-byte [0x94 || addr].
    const comp_call = try abi.encodeCall(testing.allocator, SEL_COMPRESS, &.{addr.toU256()});
    defer testing.allocator.free(comp_call);
    const unreg = try executeArbAddressTable(&ctx, testing.allocator, comp_call, 50_000);
    defer testing.allocator.free(unreg.output);
    const unreg_bytes = abi.readDynamicBytes(unreg.output, 0).?;
    try testing.expectEqual(@as(usize, 21), unreg_bytes.len);
    try testing.expectEqual(@as(u8, 0x94), unreg_bytes[0]);

    // Register -> index 0 -> compress yields 1-byte [0x80].
    const reg_call = try abi.encodeCall(testing.allocator, SEL_REGISTER, &.{addr.toU256()});
    defer testing.allocator.free(reg_call);
    const reg = try executeArbAddressTable(&ctx, testing.allocator, reg_call, 50_000);
    defer testing.allocator.free(reg.output);
    try testing.expectEqual(@as(u256, 0), abi.readWord(reg.output, 0).?);

    const comp2 = try executeArbAddressTable(&ctx, testing.allocator, comp_call, 50_000);
    defer testing.allocator.free(comp2.output);
    const comp2_bytes = abi.readDynamicBytes(comp2.output, 0).?;
    try testing.expectEqualSlices(u8, &.{0x80}, comp2_bytes);

    // Decompress recovers `addr` and advances offset by 1.
    const dec_args = try abi.encodeDynamicBytes(testing.allocator, comp2_bytes);
    defer testing.allocator.free(dec_args);
    const dec_call = try testing.allocator.alloc(u8, 4 + 32 + 32 + 64);
    defer testing.allocator.free(dec_call);
    @memset(dec_call, 0);
    @memcpy(dec_call[0..4], &SEL_DECOMPRESS);
    abi.writeWord(dec_call[4..36], 64); // offset to bytes
    abi.writeWord(dec_call[36..68], 0); // start index 0
    abi.writeWord(dec_call[68..100], 1); // bytes length
    dec_call[100] = 0x80;
    const dec = try executeArbAddressTable(&ctx, testing.allocator, dec_call, 50_000);
    defer testing.allocator.free(dec.output);
    try testing.expect(dec.success);
    try testing.expectEqual(addr.toU256(), abi.readWord(dec.output, 0).?);
    try testing.expectEqual(@as(u256, 1), abi.readWord(dec.output, 1).?);
}
