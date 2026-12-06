//! C ABI exports for EVM bytecode analysis and JUMPDEST validation.
// ============================================================================
// BYTECODE C API - FFI interface for EVM bytecode analysis and validation
// ============================================================================

const std = @import("std");
const evm = @import("evm");
const Opcode = evm.Opcode;
const BytecodeConfig = evm.BytecodeConfig;
const BytecodeType = evm.Bytecode(BytecodeConfig{});
const bytecodeAnalyze = evm.bytecode_analyze.bytecodeAnalyze;
const opcode_data = evm.OpcodeData;

const allocator = std.heap.c_allocator;
const log = std.log.scoped(.bytecode_c);

// ============================================================================
// ERROR CODES
// ============================================================================

pub const EVM_BYTECODE_SUCCESS: c_int = 0;
pub const EVM_BYTECODE_ERROR_NULL_POINTER: c_int = -1;
pub const EVM_BYTECODE_ERROR_INVALID_BYTECODE: c_int = -2;
pub const EVM_BYTECODE_ERROR_OUT_OF_MEMORY: c_int = -3;
pub const EVM_BYTECODE_ERROR_BYTECODE_TOO_LARGE: c_int = -4;
pub const EVM_BYTECODE_ERROR_INVALID_OPCODE: c_int = -5;
pub const EVM_BYTECODE_ERROR_OUT_OF_BOUNDS: c_int = -6;

// ============================================================================
// OPAQUE HANDLE
// ============================================================================

pub const CBytecodeHandle = struct {
    allocator: std.mem.Allocator,
    raw_data: []u8, // Owned input bytes (may include metadata)
    bytecode: BytecodeType, // Validated runtime bytecode wrapper
};

// ============================================================================
// BYTECODE LIFECYCLE
// ============================================================================

/// The `len` bytes at `ptr`. A NULL pointer is valid only for a length of zero and
/// then yields the empty slice; NULL with a non-zero length yields null.
fn inputSlice(ptr: ?[*]const u8, len: usize) ?[]const u8 {
    if (ptr) |bytes| return bytes[0..len];
    return if (len == 0) &.{} else null;
}

/// Create and analyze bytecode from raw bytes
/// @param data Pointer to bytecode data (may be NULL only when data_len is 0)
/// @param data_len Length of bytecode data
/// @return Opaque bytecode handle, or NULL on failure
pub fn evm_bytecode_create(data: ?[*]const u8, data_len: usize) callconv(.c) ?*CBytecodeHandle {
    return evm_bytecode_create_with_allocator(allocator, data, data_len);
}

pub fn evm_bytecode_create_with_allocator(
    alloc: std.mem.Allocator,
    data: ?[*]const u8,
    data_len: usize,
) ?*CBytecodeHandle {
    const code = inputSlice(data, data_len) orelse return null;
    // `errdefer` does not run on `return null`, so the fallible work lives in
    // `createHandle`, whose errdefers free the handle and the copied input.
    return createHandle(alloc, code) catch |err| {
        log.debug("evm_bytecode_create rejected {d} bytes: {s}", .{ data_len, @errorName(err) });
        return null;
    };
}

/// Copy `data`, validate it, and return an owned handle. On error nothing leaks.
pub fn createHandle(alloc: std.mem.Allocator, data: []const u8) !*CBytecodeHandle {
    const handle = try alloc.create(CBytecodeHandle);
    errdefer alloc.destroy(handle);

    // Copy input (may include Solidity metadata suffix)
    const owned_data = try alloc.dupe(u8, data);
    errdefer alloc.free(owned_data);

    // Validate and build bitmaps against runtime portion
    const bytecode = try BytecodeType.init(alloc, owned_data);

    handle.* = .{
        .allocator = alloc,
        .raw_data = owned_data,
        .bytecode = bytecode,
    };
    return handle;
}

/// Destroy bytecode and free memory
/// @param handle Bytecode handle
pub fn evm_bytecode_destroy(handle: ?*CBytecodeHandle) callconv(.c) void {
    if (handle) |h| {
        h.bytecode.deinit();
        h.allocator.free(h.raw_data);
        h.allocator.destroy(h);
    }
}

// ============================================================================
// BYTECODE INSPECTION
// ============================================================================

/// Get the length of the bytecode
/// @param handle Bytecode handle
/// @return Bytecode length in bytes, or 0 on error
pub fn evm_bytecode_get_length(handle: ?*const CBytecodeHandle) callconv(.c) usize {
    const h = handle orelse return 0;
    // Runtime length (excludes metadata)
    return @intCast(h.bytecode.len());
}

/// Get raw bytecode data (copy to buffer)
/// @param handle Bytecode handle
/// @param buffer Output buffer
/// @param buffer_len Buffer length
/// @return Number of bytes copied, or 0 on error (NULL handle or NULL buffer)
pub fn evm_bytecode_get_data(handle: ?*const CBytecodeHandle, buffer: ?[*]u8, buffer_len: usize) callconv(.c) usize {
    const h = handle orelse return 0;
    const out = buffer orelse return 0;

    const copy_len = @min(h.raw_data.len, buffer_len);
    @memcpy(out[0..copy_len], h.raw_data[0..copy_len]);
    return copy_len;
}

/// Get opcode at specific position
/// @param handle Bytecode handle
/// @param position Position in bytecode
/// @return Opcode value (0-255), or 0xFF if out of bounds
pub fn evm_bytecode_get_opcode_at(handle: ?*const CBytecodeHandle, position: usize) callconv(.c) u8 {
    const h = handle orelse return 0xFF;
    const len: usize = @intCast(h.bytecode.len());
    if (position >= len) return 0xFF;
    const pc: BytecodeType.PcType = @intCast(position);
    return h.bytecode.get(pc) orelse 0xFF;
}

/// Check if position is a valid jump destination (JUMPDEST)
/// @param handle Bytecode handle
/// @param position Position to check
/// @return 1 if valid jump destination, 0 otherwise
pub fn evm_bytecode_is_jump_dest(handle: ?*const CBytecodeHandle, position: usize) callconv(.c) c_int {
    const h = handle orelse return 0;
    const len: usize = @intCast(h.bytecode.len());
    if (position >= len) return 0;
    const pc: BytecodeType.PcType = @intCast(position);
    return if (h.bytecode.isValidJumpDest(pc)) 1 else 0;
}

// ============================================================================
// RUNTIME VS FULL BYTES
// ============================================================================

/// Get the full input length (may include Solidity metadata)
pub fn evm_bytecode_get_full_length(handle: ?*const CBytecodeHandle) callconv(.c) usize {
    const h = handle orelse return 0;
    return h.raw_data.len;
}

/// Copy validated runtime code (excludes metadata) to buffer
/// Returns number of bytes copied, or 0 on error (NULL handle or NULL buffer)
pub fn evm_bytecode_get_runtime_data(
    handle: ?*const CBytecodeHandle,
    buffer: ?[*]u8,
    buffer_len: usize,
) callconv(.c) usize {
    const h = handle orelse return 0;
    const out = buffer orelse return 0;
    const runtime = h.bytecode.raw();
    const copy_len = @min(runtime.len, buffer_len);
    @memcpy(out[0..copy_len], runtime[0..copy_len]);
    return copy_len;
}

// ============================================================================
// BYTECODE VALIDATION
// ============================================================================

/// Find all jump destinations in bytecode
/// @param handle Bytecode handle
/// @param jump_dests Output buffer for jump destinations (may be NULL only when max_dests is 0)
/// @param max_dests Maximum number of destinations to find
/// @param count_out Actual number of destinations found; set to 0 on every error
/// @return Error code: EVM_BYTECODE_ERROR_NULL_POINTER for a NULL handle, a NULL
///         count_out, or a NULL jump_dests with a non-zero max_dests
pub fn evm_bytecode_find_jump_dests(
    handle: ?*const CBytecodeHandle,
    jump_dests: ?[*]u32,
    max_dests: u32,
    count_out: ?*u32,
) callconv(.c) c_int {
    const found = count_out orelse return EVM_BYTECODE_ERROR_NULL_POINTER;
    found.* = 0;
    const h = handle orelse return EVM_BYTECODE_ERROR_NULL_POINTER;
    if (max_dests == 0) return EVM_BYTECODE_SUCCESS;
    const out = jump_dests orelse return EVM_BYTECODE_ERROR_NULL_POINTER;

    var count: u32 = 0;
    var pos: usize = 0;
    const len: usize = @intCast(h.bytecode.len());
    while (pos < len and count < max_dests) : (pos += 1) {
        if (h.bytecode.isValidJumpDest(@intCast(pos))) {
            out[count] = @intCast(pos);
            count += 1;
        }
    }
    found.* = count;
    return EVM_BYTECODE_SUCCESS;
}

// ============================================================================
// BYTECODE ANALYSIS - Advanced fusion and control flow analysis
// ============================================================================

/// C structure for basic block information
pub const CBasicBlock = extern struct {
    start: u32,
    end: u32,
};

/// C structure for fusion information
pub const CFusionInfo = extern struct {
    fusion_type: CFusionType,
    original_length: u32,
    folded_value_low: u64,
    folded_value_high: u64,
    folded_value_extra_high: u64,
    folded_value_top: u64,
    count: u8,
};

/// Fusion type enum for C
pub const CFusionType = enum(u8) {
    constant_fold = 0,
    iszero_jumpi = 3,
};

/// C structure for jump fusion entry
pub const CJumpFusion = extern struct {
    source_pc: u32,
    target_pc: u32,
};

/// C structure for advanced fusion entry
pub const CAdvancedFusion = extern struct {
    pc: u32,
    info: CFusionInfo,
};

/// C structure for bytecode analysis result
pub const CBytecodeAnalysis = extern struct {
    // Arrays of program counters (NULL when count == 0)
    push_pcs: ?[*]u32,
    push_pcs_count: u32,

    jumpdests: ?[*]u32,
    jumpdests_count: u32,

    // Basic blocks
    basic_blocks: ?[*]CBasicBlock,
    basic_blocks_count: u32,

    // Jump fusions
    jump_fusions: ?[*]CJumpFusion,
    jump_fusions_count: u32,

    // Advanced fusions
    advanced_fusions: ?[*]CAdvancedFusion,
    advanced_fusions_count: u32,
};

/// Analyze bytecode for advanced patterns and control flow
/// @param handle Bytecode handle
/// @param analysis_out Output analysis structure
/// @return Error code
pub fn evm_bytecode_analyze(handle: ?*const CBytecodeHandle, analysis_out: ?*CBytecodeAnalysis) callconv(.c) c_int {
    return evm_bytecode_analyze_with_allocator(allocator, handle, analysis_out);
}

fn allocPcSlice(alloc: std.mem.Allocator, pcs: anytype) std.mem.Allocator.Error![]u32 {
    const out = try alloc.alloc(u32, pcs.len);
    for (pcs, 0..) |pc, i| out[i] = @intCast(pc);
    return out;
}

fn marshalBytecodeAnalysis(alloc: std.mem.Allocator, analysis: anytype) std.mem.Allocator.Error!CBytecodeAnalysis {
    const c_push_pcs = try allocPcSlice(alloc, analysis.push_pcs);
    errdefer alloc.free(c_push_pcs);

    const c_jumpdests = try allocPcSlice(alloc, analysis.jumpdests);
    errdefer alloc.free(c_jumpdests);

    const c_blocks = try alloc.alloc(CBasicBlock, analysis.basic_blocks.len);
    errdefer alloc.free(c_blocks);
    for (analysis.basic_blocks, 0..) |block, i| {
        c_blocks[i] = .{ .start = @intCast(block.start), .end = @intCast(block.end) };
    }

    const c_jump_fusions = try alloc.alloc(CJumpFusion, analysis.jump_fusions.count());
    errdefer alloc.free(c_jump_fusions);
    {
        var iter = analysis.jump_fusions.iterator();
        var i: usize = 0;
        while (iter.next()) |entry| : (i += 1) {
            c_jump_fusions[i] = .{ .source_pc = @intCast(entry.key_ptr.*), .target_pc = @intCast(entry.value_ptr.*) };
        }
    }

    const c_advanced = try alloc.alloc(CAdvancedFusion, analysis.advanced_fusions.count());
    errdefer alloc.free(c_advanced);
    {
        var iter = analysis.advanced_fusions.iterator();
        var i: usize = 0;
        while (iter.next()) |entry| : (i += 1) {
            const fusion = entry.value_ptr.*;
            c_advanced[i] = .{
                .pc = @intCast(entry.key_ptr.*),
                .info = .{
                    .fusion_type = switch (fusion.fusion_type) {
                        .constant_fold => CFusionType.constant_fold,
                        .iszero_jumpi => CFusionType.iszero_jumpi,
                    },
                    .original_length = @intCast(fusion.original_length),
                    .folded_value_low = @truncate(fusion.folded_value),
                    .folded_value_high = @truncate(fusion.folded_value >> 64),
                    .folded_value_extra_high = @truncate(fusion.folded_value >> 128),
                    .folded_value_top = @truncate(fusion.folded_value >> 192),
                    .count = fusion.count,
                },
            };
        }
    }

    return .{
        .push_pcs = if (c_push_pcs.len > 0) c_push_pcs.ptr else null,
        .push_pcs_count = @intCast(c_push_pcs.len),
        .jumpdests = if (c_jumpdests.len > 0) c_jumpdests.ptr else null,
        .jumpdests_count = @intCast(c_jumpdests.len),
        .basic_blocks = if (c_blocks.len > 0) c_blocks.ptr else null,
        .basic_blocks_count = @intCast(c_blocks.len),
        .jump_fusions = if (c_jump_fusions.len > 0) c_jump_fusions.ptr else null,
        .jump_fusions_count = @intCast(c_jump_fusions.len),
        .advanced_fusions = if (c_advanced.len > 0) c_advanced.ptr else null,
        .advanced_fusions_count = @intCast(c_advanced.len),
    };
}

pub fn evm_bytecode_analyze_with_allocator(
    alloc: std.mem.Allocator,
    handle: ?*const CBytecodeHandle,
    analysis_out: ?*CBytecodeAnalysis,
) c_int {
    const out = analysis_out orelse return EVM_BYTECODE_ERROR_NULL_POINTER;
    // Zero the output first: on every failure path the caller holds an empty analysis
    // that evm_bytecode_free_analysis accepts, never uninitialized pointers and counts.
    out.* = std.mem.zeroes(CBytecodeAnalysis);
    const h = handle orelse return EVM_BYTECODE_ERROR_NULL_POINTER;

    const BasicBlock = struct {
        start: BytecodeType.PcType,
        end: BytecodeType.PcType,
    };
    const FusionInfo = struct {
        fusion_type: enum { constant_fold, iszero_jumpi },
        original_length: BytecodeType.PcType,
        folded_value: u256 = 0,
        count: u8 = 0,
    };

    var analysis = bytecodeAnalyze(
        BytecodeType.PcType,
        BasicBlock,
        FusionInfo,
        alloc,
        h.bytecode.raw(),
    ) catch |err| return switch (err) {
        error.OutOfMemory => EVM_BYTECODE_ERROR_OUT_OF_MEMORY,
        error.CodeTooLarge => EVM_BYTECODE_ERROR_BYTECODE_TOO_LARGE,
    };
    defer analysis.deinit(alloc);

    out.* = marshalBytecodeAnalysis(alloc, &analysis) catch
        return EVM_BYTECODE_ERROR_OUT_OF_MEMORY;
    return EVM_BYTECODE_SUCCESS;
}

/// Free memory allocated by bytecode analysis
/// @param analysis Analysis structure to free (NULL is a no-op)
pub fn evm_bytecode_free_analysis(analysis: ?*CBytecodeAnalysis) callconv(.c) void {
    return evm_bytecode_free_analysis_with_allocator(allocator, analysis);
}

pub fn evm_bytecode_free_analysis_with_allocator(alloc: std.mem.Allocator, analysis_opt: ?*CBytecodeAnalysis) void {
    const analysis = analysis_opt orelse return;
    if (analysis.push_pcs) |ptr| {
        if (analysis.push_pcs_count > 0) alloc.free(ptr[0..analysis.push_pcs_count]);
    }
    if (analysis.jumpdests) |ptr| {
        if (analysis.jumpdests_count > 0) alloc.free(ptr[0..analysis.jumpdests_count]);
    }
    if (analysis.basic_blocks) |ptr| {
        if (analysis.basic_blocks_count > 0) alloc.free(ptr[0..analysis.basic_blocks_count]);
    }
    if (analysis.jump_fusions) |ptr| {
        if (analysis.jump_fusions_count > 0) alloc.free(ptr[0..analysis.jump_fusions_count]);
    }
    if (analysis.advanced_fusions) |ptr| {
        if (analysis.advanced_fusions_count > 0) alloc.free(ptr[0..analysis.advanced_fusions_count]);
    }
    analysis.* = std.mem.zeroes(CBytecodeAnalysis);
}

// ============================================================================
// BYTECODE UTILITIES
// ============================================================================

/// Get opcode name for a given opcode value
/// @param opcode_value Opcode value (0-255)
/// @return Opcode name, or "INVALID" if not recognized
pub fn evm_bytecode_opcode_name(opcode_value: u8) callconv(.c) [*:0]const u8 {
    const opcode = std.enums.fromInt(Opcode, opcode_value) orelse return "INVALID";
    return @tagName(opcode).ptr;
}

/// Check if an opcode value is valid
/// @param opcode_value Opcode value (0-255)
/// @return 1 if valid opcode, 0 otherwise
pub fn evm_bytecode_is_valid_opcode(opcode_value: u8) callconv(.c) c_int {
    _ = std.enums.fromInt(Opcode, opcode_value) orelse return 0;
    return 1;
}

/// C structure for opcode information
pub const COpcodeInfo = extern struct {
    gas_cost: u16,
    stack_inputs: u8,
    stack_outputs: u8,
};

/// Get opcode information for a given opcode value
/// @param opcode_value Opcode value (0-255)
/// @return Opcode information structure
pub fn evm_bytecode_opcode_info(opcode_value: u8) callconv(.c) COpcodeInfo {
    const info = opcode_data.OPCODE_INFO[opcode_value];
    return COpcodeInfo{
        .gas_cost = info.gas_cost,
        .stack_inputs = info.stack_inputs,
        .stack_outputs = info.stack_outputs,
    };
}

// ============================================================================
// ERROR HANDLING
// ============================================================================

/// Convert error code to human-readable string
pub fn evm_bytecode_error_string(error_code: c_int) callconv(.c) [*:0]const u8 {
    return switch (error_code) {
        EVM_BYTECODE_SUCCESS => "Success",
        EVM_BYTECODE_ERROR_NULL_POINTER => "Null pointer",
        EVM_BYTECODE_ERROR_INVALID_BYTECODE => "Invalid bytecode",
        EVM_BYTECODE_ERROR_OUT_OF_MEMORY => "Out of memory",
        EVM_BYTECODE_ERROR_BYTECODE_TOO_LARGE => "Bytecode too large",
        EVM_BYTECODE_ERROR_INVALID_OPCODE => "Invalid opcode",
        EVM_BYTECODE_ERROR_OUT_OF_BOUNDS => "Out of bounds",
        else => "Unknown error",
    };
}

// ============================================================================
// TESTING
// ============================================================================

/// Pretty print bytecode with human-readable formatting
/// @param data Bytecode data
/// @param data_len Length of the bytecode data
/// @param buffer Buffer to store the output string
/// @param buffer_len Length of the buffer
/// @return Number of bytes written (including null terminator), or 0 on error.
///         A NULL data pointer returns 0. With buffer_len 0 the required size is
///         returned and buffer may be NULL; a NULL buffer with a non-zero
///         buffer_len returns 0.
pub fn evm_bytecode_pretty_print(
    data: ?[*]const u8,
    data_len: usize,
    buffer: ?[*]u8,
    buffer_len: usize,
) callconv(.c) usize {
    return evm_bytecode_pretty_print_with_allocator(allocator, data, data_len, buffer, buffer_len);
}

pub fn evm_bytecode_pretty_print_with_allocator(
    alloc: std.mem.Allocator,
    data: ?[*]const u8,
    data_len: usize,
    buffer: ?[*]u8,
    buffer_len: usize,
) usize {
    if (data_len == 0) return 0;
    const bytecode_slice = (data orelse return 0)[0..data_len];
    if (buffer == null and buffer_len != 0) return 0;

    // Create bytecode instance with wide 32-bit PCs so arbitrarily large inputs
    // (> 65,502 bytes) disassemble cleanly across the C ABI.
    const Printable = evm.Bytecode(.{ .max_initcode_size = std.math.maxInt(u32) });
    var bytecode = Printable.init(alloc, bytecode_slice) catch return 0;
    defer bytecode.deinit(); // CRITICAL: Clean up bytecode resources

    // Call pretty_print
    const output = bytecode.pretty_print(alloc) catch return 0;
    defer alloc.free(output);

    // Copy to buffer
    if (buffer_len == 0) return output.len + 1; // Return required size
    const out = buffer orelse return 0;

    const copy_len = @min(output.len, buffer_len - 1);
    @memcpy(out[0..copy_len], output[0..copy_len]);
    out[copy_len] = 0; // Null terminate

    return copy_len + 1;
}

// ============================================================================

/// Test opcode utilities
pub fn evm_bytecode_test_opcodes() callconv(.c) c_int {
    // Test valid opcodes
    if (evm_bytecode_is_valid_opcode(0x00) != 1) return -1; // STOP
    if (evm_bytecode_is_valid_opcode(0x01) != 1) return -2; // ADD
    if (evm_bytecode_is_valid_opcode(0x60) != 1) return -3; // PUSH1

    // Test invalid opcode
    if (evm_bytecode_is_valid_opcode(0x0C) != 0) return -4; // Invalid opcode

    // Test opcode names
    const stop_name = evm_bytecode_opcode_name(0x00);
    const add_name = evm_bytecode_opcode_name(0x01);

    // Simple check - names should not be "INVALID"
    if (std.mem.eql(u8, std.mem.span(stop_name), "INVALID")) return -5;
    if (std.mem.eql(u8, std.mem.span(add_name), "INVALID")) return -6;

    return 0;
}

test "Bytecode C API compilation" {
    std.testing.refAllDecls(@This());
}

test "Bytecode C API basic getters and data copy" {
    // PUSH1 0x2A PUSH1 0x0A ADD STOP
    const code = [_]u8{ 0x60, 0x2A, 0x60, 0x0A, 0x01, 0x00 };
    const h_opt = evm_bytecode_create(&code, code.len);
    try std.testing.expect(h_opt != null);
    const h = h_opt.?;
    defer evm_bytecode_destroy(h);

    // Lengths
    try std.testing.expectEqual(code.len, evm_bytecode_get_length(h));
    try std.testing.expectEqual(code.len, evm_bytecode_get_full_length(h));

    // Full data copy
    var buf_full: [64]u8 = undefined;
    const copied_full = evm_bytecode_get_data(h, &buf_full, buf_full.len);
    try std.testing.expectEqual(code.len, copied_full);
    try std.testing.expect(std.mem.eql(u8, buf_full[0..copied_full], code[0..]));

    // Runtime data copy
    var buf_runtime: [64]u8 = undefined;
    const copied_runtime = evm_bytecode_get_runtime_data(h, &buf_runtime, buf_runtime.len);
    try std.testing.expectEqual(code.len, copied_runtime);
    try std.testing.expect(std.mem.eql(u8, buf_runtime[0..copied_runtime], code[0..]));
}

test "Bytecode C API opcode/jumpdest/bounds and stats" {
    // JUMPDEST STOP JUMPDEST
    const code = [_]u8{ 0x5b, 0x00, 0x5b };
    const h_opt = evm_bytecode_create(&code, code.len);
    try std.testing.expect(h_opt != null);
    const h = h_opt.?;
    defer evm_bytecode_destroy(h);

    // Opcode at bounds
    try std.testing.expectEqual(@as(u8, 0x5b), evm_bytecode_get_opcode_at(h, 0));
    try std.testing.expectEqual(@as(u8, 0x00), evm_bytecode_get_opcode_at(h, 1));
    try std.testing.expectEqual(@as(u8, 0x5b), evm_bytecode_get_opcode_at(h, 2));
    try std.testing.expectEqual(@as(u8, 0xFF), evm_bytecode_get_opcode_at(h, 3)); // out of bounds
    try std.testing.expectEqual(@as(u8, 0xFF), evm_bytecode_get_opcode_at(h, std.math.maxInt(usize)));

    // Jumpdest queries
    try std.testing.expectEqual(@as(c_int, 1), evm_bytecode_is_jump_dest(h, 0));
    try std.testing.expectEqual(@as(c_int, 0), evm_bytecode_is_jump_dest(h, 1));
    try std.testing.expectEqual(@as(c_int, 1), evm_bytecode_is_jump_dest(h, 2));
    try std.testing.expectEqual(@as(c_int, 0), evm_bytecode_is_jump_dest(h, 3));

    // Find jumpdests
    var out: [8]u32 = undefined;
    var found: u32 = 0;
    const rc = evm_bytecode_find_jump_dests(h, &out, out.len, &found);
    try std.testing.expectEqual(@as(c_int, EVM_BYTECODE_SUCCESS), rc);
    try std.testing.expectEqual(@as(u32, 2), found);
    try std.testing.expectEqual(@as(u32, 0), out[0]);
    try std.testing.expectEqual(@as(u32, 2), out[1]);
}

test "Bytecode C API analysis" {
    // PUSH1 0x05 PUSH1 0x03 ADD (constant folding pattern)
    const code = [_]u8{ 0x60, 0x05, 0x60, 0x03, 0x01 };
    const h_opt = evm_bytecode_create(&code, code.len);
    try std.testing.expect(h_opt != null);
    const h = h_opt.?;
    defer evm_bytecode_destroy(h);

    var analysis: CBytecodeAnalysis = undefined;
    const rc = evm_bytecode_analyze(h, &analysis);
    defer evm_bytecode_free_analysis(&analysis);

    try std.testing.expectEqual(@as(c_int, EVM_BYTECODE_SUCCESS), rc);

    // Should have detected the constant folding fusion
    try std.testing.expectEqual(@as(u32, 1), analysis.advanced_fusions_count);
    const fusions = analysis.advanced_fusions.?;
    try std.testing.expectEqual(@as(u32, 0), fusions[0].pc);
    try std.testing.expectEqual(CFusionType.constant_fold, fusions[0].info.fusion_type);
    try std.testing.expectEqual(@as(u32, 5), fusions[0].info.original_length);

    // Folded value should be 8 (5 + 3)
    try std.testing.expectEqual(@as(u64, 8), fusions[0].info.folded_value_low);
}

test "Bytecode C API getters treat a NULL handle or buffer as an error value" {
    try std.testing.expect(evm_bytecode_create(null, 4) == null);
    evm_bytecode_destroy(null);

    var buffer: [16]u8 = @splat(0xAA);
    try std.testing.expectEqual(@as(usize, 0), evm_bytecode_get_length(null));
    try std.testing.expectEqual(@as(usize, 0), evm_bytecode_get_full_length(null));
    try std.testing.expectEqual(@as(usize, 0), evm_bytecode_get_data(null, &buffer, buffer.len));
    try std.testing.expectEqual(@as(usize, 0), evm_bytecode_get_runtime_data(null, &buffer, buffer.len));
    try std.testing.expectEqual(@as(u8, 0xFF), evm_bytecode_get_opcode_at(null, 0));
    try std.testing.expectEqual(@as(c_int, 0), evm_bytecode_is_jump_dest(null, 0));

    // JUMPDEST STOP
    const code = [_]u8{ 0x5b, 0x00 };
    const handle = evm_bytecode_create(&code, code.len).?;
    defer evm_bytecode_destroy(handle);
    try std.testing.expectEqual(@as(usize, 0), evm_bytecode_get_data(handle, null, buffer.len));
    try std.testing.expectEqual(@as(usize, 0), evm_bytecode_get_runtime_data(handle, null, buffer.len));
    // Nothing was written through the valid buffer by the failed calls.
    for (buffer) |byte| try std.testing.expectEqual(@as(u8, 0xAA), byte);
}

test "evm_bytecode_find_jump_dests reports NULL pointers and zeroes the count" {
    // JUMPDEST STOP JUMPDEST
    const code = [_]u8{ 0x5b, 0x00, 0x5b };
    const handle = evm_bytecode_create(&code, code.len).?;
    defer evm_bytecode_destroy(handle);

    var out: [4]u32 = @splat(0);
    var found: u32 = 99;
    var rc = evm_bytecode_find_jump_dests(null, &out, out.len, &found);
    try std.testing.expectEqual(EVM_BYTECODE_ERROR_NULL_POINTER, rc);
    try std.testing.expectEqual(@as(u32, 0), found);

    rc = evm_bytecode_find_jump_dests(handle, &out, out.len, null);
    try std.testing.expectEqual(EVM_BYTECODE_ERROR_NULL_POINTER, rc);

    found = 99;
    rc = evm_bytecode_find_jump_dests(handle, null, out.len, &found);
    try std.testing.expectEqual(EVM_BYTECODE_ERROR_NULL_POINTER, rc);
    try std.testing.expectEqual(@as(u32, 0), found);

    // A NULL output with room for nothing is a valid request that finds nothing.
    found = 99;
    try std.testing.expectEqual(EVM_BYTECODE_SUCCESS, evm_bytecode_find_jump_dests(handle, null, 0, &found));
    try std.testing.expectEqual(@as(u32, 0), found);

    try std.testing.expectEqual(EVM_BYTECODE_SUCCESS, evm_bytecode_find_jump_dests(handle, &out, out.len, &found));
    try std.testing.expectEqual(@as(u32, 2), found);
}

test "evm_bytecode_analyze and evm_bytecode_free_analysis accept NULL without touching memory" {
    const code = [_]u8{ 0x60, 0x05, 0x60, 0x03, 0x01 };
    const handle = evm_bytecode_create(&code, code.len).?;
    defer evm_bytecode_destroy(handle);

    try std.testing.expectEqual(EVM_BYTECODE_ERROR_NULL_POINTER, evm_bytecode_analyze(handle, null));

    // A NULL handle leaves an empty analysis that the free function accepts.
    var analysis: CBytecodeAnalysis = undefined;
    analysis.push_pcs_count = 7;
    analysis.advanced_fusions_count = 7;
    try std.testing.expectEqual(EVM_BYTECODE_ERROR_NULL_POINTER, evm_bytecode_analyze(null, &analysis));
    try std.testing.expectEqual(@as(u32, 0), analysis.push_pcs_count);
    try std.testing.expectEqual(@as(u32, 0), analysis.jumpdests_count);
    try std.testing.expectEqual(@as(u32, 0), analysis.basic_blocks_count);
    try std.testing.expectEqual(@as(u32, 0), analysis.jump_fusions_count);
    try std.testing.expectEqual(@as(u32, 0), analysis.advanced_fusions_count);
    evm_bytecode_free_analysis(&analysis);
    evm_bytecode_free_analysis(null);
}

test "evm_bytecode_pretty_print rejects NULL data and a NULL buffer with a length" {
    const code = [_]u8{ 0x60, 0x01, 0x00 };
    var buffer: [256]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), evm_bytecode_pretty_print(null, code.len, &buffer, buffer.len));
    try std.testing.expectEqual(@as(usize, 0), evm_bytecode_pretty_print(&code, code.len, null, buffer.len));
    // The size query needs no buffer.
    try std.testing.expect(evm_bytecode_pretty_print(&code, code.len, null, 0) > 0);
}

test "Pretty print basic bytecode" {
    // PUSH1 0x2A PUSH1 0x0A ADD STOP
    const code = [_]u8{ 0x60, 0x2A, 0x60, 0x0A, 0x01, 0x00 };
    // The listing carries ANSI colors and a summary: a few kilobytes for six bytes.
    var buffer: [16384]u8 = undefined;

    const written = evm_bytecode_pretty_print(&code, code.len, &buffer, buffer.len);

    // Should write something
    try std.testing.expect(written > 0);
    try std.testing.expect(written <= buffer.len);

    // Output should be null-terminated
    try std.testing.expectEqual(@as(u8, 0), buffer[written - 1]);

    // Output should contain expected opcodes
    const output = buffer[0 .. written - 1];
    try std.testing.expect(std.mem.indexOf(u8, output, "PUSH1") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "ADD") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "STOP") != null);
}

test "Pretty print with small buffer (size query)" {
    const code = [_]u8{ 0x60, 0x2A, 0x01, 0x00 };
    var dummy_buffer: [1]u8 = undefined;

    // Query required size by passing buffer_len=0
    const required = evm_bytecode_pretty_print(&code, code.len, &dummy_buffer, 0);

    // Should return required size
    try std.testing.expect(required > 0);

    // Now allocate exact size and test
    const test_allocator = std.testing.allocator;
    const buffer = try test_allocator.alloc(u8, required);
    defer test_allocator.free(buffer);

    const written = evm_bytecode_pretty_print(&code, code.len, buffer.ptr, buffer.len);
    try std.testing.expectEqual(required, written);
}

test "Pretty print with insufficient buffer" {
    const code = [_]u8{ 0x60, 0x2A, 0x60, 0x0A, 0x01, 0x00 };
    var small_buffer: [10]u8 = undefined;

    const written = evm_bytecode_pretty_print(&code, code.len, &small_buffer, small_buffer.len);

    // Should write up to buffer size
    try std.testing.expect(written > 0);
    try std.testing.expectEqual(@as(usize, small_buffer.len), written);

    // Last byte should be null terminator
    try std.testing.expectEqual(@as(u8, 0), small_buffer[written - 1]);
}

test "Pretty print empty bytecode" {
    const code = [_]u8{};
    var buffer: [256]u8 = undefined;

    const written = evm_bytecode_pretty_print(&code, code.len, &buffer, buffer.len);

    // Empty bytecode should return 0
    try std.testing.expectEqual(@as(usize, 0), written);
}

test "Pretty print with invalid bytecode" {
    // Invalid opcode (0x0C not defined)
    const code = [_]u8{0x0C};
    var buffer: [256]u8 = undefined;

    const written = evm_bytecode_pretty_print(&code, code.len, &buffer, buffer.len);

    // Should handle gracefully (returns 0 on bytecode init error)
    // Note: 0x0C is actually handled as INVALID opcode, so this might succeed
    // The key is that it doesn't crash
    _ = written;
}

test "Pretty print complex bytecode with jumpdest" {
    // PUSH1 0x05 JUMPI STOP JUMPDEST POP STOP
    const code = [_]u8{ 0x60, 0x05, 0x57, 0x00, 0x5b, 0x50, 0x00 };
    var buffer: [2048]u8 = undefined;

    const written = evm_bytecode_pretty_print(&code, code.len, &buffer, buffer.len);

    try std.testing.expect(written > 0);

    const output = buffer[0 .. written - 1];
    try std.testing.expect(std.mem.indexOf(u8, output, "PUSH1") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "JUMPI") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "JUMPDEST") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "POP") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "STOP") != null);
}

test "Pretty print large bytecode" {
    const test_allocator = std.testing.allocator;

    // Create a large bytecode (1000 STOP instructions)
    const large_code = try test_allocator.alloc(u8, 1000);
    defer test_allocator.free(large_code);
    @memset(large_code, 0x00); // STOP

    // Query required size
    var dummy: [1]u8 = undefined;
    const required = evm_bytecode_pretty_print(large_code.ptr, large_code.len, &dummy, 0);
    try std.testing.expect(required > 0);

    // Allocate and pretty print
    const buffer = try test_allocator.alloc(u8, required);
    defer test_allocator.free(buffer);

    const written = evm_bytecode_pretty_print(large_code.ptr, large_code.len, buffer.ptr, buffer.len);
    try std.testing.expectEqual(required, written);
}

test "Pretty print memory leak detection" {
    const test_allocator = std.testing.allocator;

    // PUSH1 0x2A PUSH1 0x0A ADD STOP
    const code = [_]u8{ 0x60, 0x2A, 0x60, 0x0A, 0x01, 0x00 };

    // Call pretty_print multiple times to detect leaks
    for (0..100) |_| {
        var buffer: [1024]u8 = undefined;
        const written = evm_bytecode_pretty_print_with_allocator(test_allocator, &code, code.len, &buffer, buffer.len);
        try std.testing.expect(written > 0);
    }

    // If there were memory leaks, test_allocator would catch them
}

test "Pretty print with truncated PUSH data" {
    // PUSH2 with one of its two immediate bytes. That is valid code: the missing
    // byte reads as zero (Yellow Paper, PUSH), so the listing is produced.
    const code = [_]u8{ 0x61, 0x2A };
    var buffer: [16384]u8 = undefined;

    const written = evm_bytecode_pretty_print(&code, code.len, &buffer, buffer.len);
    try std.testing.expect(written > 0);
    try std.testing.expect(written < buffer.len);
    try std.testing.expectEqual(@as(u8, 0), buffer[written - 1]);
    try std.testing.expect(std.mem.indexOf(u8, buffer[0 .. written - 1], "PUSH2") != null);
}

test "Pretty print with all PUSH variants" {
    // Test PUSH1 through PUSH4
    const code = [_]u8{
        0x60, 0x01, // PUSH1 0x01
        0x61, 0x01, 0x02, // PUSH2 0x0102
        0x62, 0x01, 0x02, 0x03, // PUSH3 0x010203
        0x63, 0x01, 0x02, 0x03, 0x04, // PUSH4 0x01020304
    };
    var buffer: [2048]u8 = undefined;

    const written = evm_bytecode_pretty_print(&code, code.len, &buffer, buffer.len);
    try std.testing.expect(written > 0);

    const output = buffer[0 .. written - 1];
    try std.testing.expect(std.mem.indexOf(u8, output, "PUSH1") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "PUSH2") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "PUSH3") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "PUSH4") != null);
}
