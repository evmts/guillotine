const std = @import("std");
const Bytecode = @import("bytecode.zig").Bytecode;
const BytecodeConfig = @import("bytecode_config.zig").BytecodeConfig;

const default_config = BytecodeConfig{};
const BytecodeDefault = Bytecode(default_config);

// Test that immediate jump validation happens during buildBitmapsAndValidate
// not as a separate pass
test "immediate jump validation integrated into main validation" {
    const allocator = std.testing.allocator;

    // Test 1: a PUSH + JUMP whose target is not a JUMPDEST is still valid code. The
    // jump fails when it executes (Yellow Paper, exceptional halting: JUMP to a
    // destination outside the valid set), so analysis accepts the code and only
    // reports the target as not a jump destination.
    {
        // PUSH1 0x10 JUMP but no JUMPDEST at 0x10
        const code = [_]u8{ 0x60, 0x10, 0x56, 0x00 };
        var bytecode = try BytecodeDefault.init(allocator, &code);
        defer bytecode.deinit();
        try std.testing.expect(!bytecode.isValidJumpDest(0x10));
        try std.testing.expect(!bytecode.isValidJumpDest(3));
    }

    // Test 2: Valid PUSH + JUMP pattern should succeed
    {
        // PUSH1 0x04 JUMP JUMPDEST STOP
        const code = [_]u8{ 0x60, 0x04, 0x56, 0x00, 0x5b, 0x00 };
        var bytecode = try BytecodeDefault.init(allocator, &code);
        defer bytecode.deinit();

        // Should have validated during init without separate pass
        try std.testing.expect(bytecode.isValidJumpDest(4));
    }

    // Test 3: PUSH + PUSH + JUMPI pattern validation
    {
        // PUSH1 0x08 (jump dest) PUSH1 0x01 (condition) JUMPI, padding, JUMPDEST
        const code = [_]u8{ 0x60, 0x08, 0x60, 0x01, 0x57, 0x00, 0x00, 0x00, 0x5b };
        var bytecode = try BytecodeDefault.init(allocator, &code);
        defer bytecode.deinit();

        try std.testing.expect(bytecode.isValidJumpDest(8));
    }

    // Test 4: a PUSH + PUSH + JUMPI whose target is not a JUMPDEST is valid code too.
    {
        // PUSH1 0x10 PUSH1 0x01 JUMPI but no JUMPDEST at 0x10
        const code = [_]u8{ 0x60, 0x10, 0x60, 0x01, 0x57 };
        var bytecode = try BytecodeDefault.init(allocator, &code);
        defer bytecode.deinit();
        try std.testing.expect(!bytecode.isValidJumpDest(0x10));
    }
}

// Test that validation correctly identifies fusion opportunities during the main pass
test "fusion detection during validation pass" {
    const allocator = std.testing.allocator;

    // Test various PUSH + OP patterns
    const code = [_]u8{
        0x60, 0x01, 0x01, // PUSH1 1 ADD (fusion candidate)
        0x60, 0x02, 0x02, // PUSH1 2 MUL (fusion candidate)
        0x60, 0x0C, 0x56, // PUSH1 12 JUMP (fusion candidate, valid dest)
        0x60, 0x03, // PUSH1 3 (no fusion - end of bytecode)
        0x5b, // JUMPDEST at 12
        0x00, // STOP
    };

    const AllFusionBytecode = Bytecode(.{ .fusion_profile = .all });
    var bytecode = try AllFusionBytecode.init(allocator, &code);
    defer bytecode.deinit();

    // Check that fusion candidates were marked during validation
    try std.testing.expect(bytecode.packed_bitmap[0].is_fusion_candidate); // PUSH + ADD
    try std.testing.expect(bytecode.packed_bitmap[3].is_fusion_candidate); // PUSH + MUL
    try std.testing.expect(bytecode.packed_bitmap[6].is_fusion_candidate); // PUSH + JUMP
    try std.testing.expect(!bytecode.packed_bitmap[9].is_fusion_candidate); // PUSH alone
}

// Test edge cases for jump validation
test "jump validation edge cases" {
    const allocator = std.testing.allocator;

    // Test 1: JUMPI without proper PUSH pattern should succeed (not immediate jump)
    {
        const code = [_]u8{
            0x60, 0x05, // PUSH1 5
            0x80, // DUP1
            0x57, // JUMPI (not immediate pattern)
            0x00, // STOP
            0x5b, // JUMPDEST at 5
        };
        var bytecode = try BytecodeDefault.init(allocator, &code);
        defer bytecode.deinit();

        // Should succeed because it's not an immediate jump pattern
        try std.testing.expect(bytecode.isValidJumpDest(5));
    }

    // Test 2: Interleaved operations break immediate pattern
    {
        const code = [_]u8{
            0x60, 0x08, // PUSH1 8
            0x50, // POP
            0x60, 0x01, // PUSH1 1
            0x57, // JUMPI (not immediate PUSH+PUSH+JUMPI)
            0x00, 0x00, // padding
            0x5b, // JUMPDEST at 8
        };
        var bytecode = try BytecodeDefault.init(allocator, &code);
        defer bytecode.deinit();

        // Should succeed - not immediate pattern due to POP
        try std.testing.expect(bytecode.isValidJumpDest(8));
    }

    // Test 3: Jump to position 0 (edge case)
    {
        const code = [_]u8{
            0x5b, // JUMPDEST at 0
            0x60, 0x00, // PUSH1 0
            0x56, // JUMP (back to start)
        };
        var bytecode = try BytecodeDefault.init(allocator, &code);
        defer bytecode.deinit();

        try std.testing.expect(bytecode.isValidJumpDest(0));
    }
}

// Test performance characteristics - validation should be single pass
test "validation is single pass O(n)" {
    const allocator = std.testing.allocator;

    // Create bytecode with many jump patterns to test O(n) behavior
    var code = try allocator.alloc(u8, 1000);
    defer allocator.free(code);

    var pos: usize = 0;

    // Add many JUMPDEST + PUSH2 + JUMP groups, each jumping to the next group.
    var groups: u32 = 0;
    while (pos + 10 < code.len) {
        const next_group: u16 = @intCast(pos + 5);
        code[pos] = 0x5b; // JUMPDEST
        code[pos + 1] = 0x61; // PUSH2
        code[pos + 2] = @intCast(next_group >> 8);
        code[pos + 3] = @intCast(next_group & 0xff);
        code[pos + 4] = 0x56; // JUMP
        pos += 5;
        groups += 1;
    }

    // Fill rest with STOP
    while (pos < code.len) : (pos += 1) {
        code[pos] = 0x00;
    }

    // This should complete quickly even with many jumps
    // because validation is O(n), not O(n²)
    var bytecode = try BytecodeDefault.init(allocator, code);
    defer bytecode.deinit();

    // Verify some jumpdests were found
    var jumpdest_count: u32 = 0;
    for (0..code.len) |i| {
        if (bytecode.isValidJumpDest(@intCast(i))) {
            jumpdest_count += 1;
        }
    }
    // Each group starts with exactly one JUMPDEST; PUSH2 immediates never count.
    try std.testing.expectEqual(groups, jumpdest_count);
    try std.testing.expect(groups > 10);
}

// Test that iterator is only used for analysis, not execution
test "iterator usage patterns" {
    const allocator = std.testing.allocator;

    // Create some bytecode
    const code = [_]u8{
        0x60, 0x01, // PUSH1 1
        0x60, 0x02, // PUSH1 2
        0x01, // ADD
        0x60, 0x08, // PUSH1 8
        0x56, // JUMP
        0x00, // STOP
        0x5b, // JUMPDEST at 8
        0x00, // STOP
    };

    var bytecode = try BytecodeDefault.init(allocator, &code);
    defer bytecode.deinit();

    // The iterator should only be used for analysis tools like getStats
    var stats = try BytecodeDefault.Stats.analyze(allocator, bytecode.raw());
    defer stats.deinit(allocator);

    // Verify stats were collected correctly
    try std.testing.expect(stats.push_values.len > 0);
    try std.testing.expect(stats.jumpdests.len == 1);
    try std.testing.expect(stats.jumps.len == 1);

    // The iterator should NOT be needed for execution
    // (This test documents the intended usage pattern)
}

// Test that we don't need readImmediateJumpTarget anymore
test "no backward scanning needed" {
    const allocator = std.testing.allocator;

    // Complex pattern that would require backward scanning in old approach
    const code = [_]u8{
        0x60, 0x10, // PUSH1 16
        0x60, 0x0C, // PUSH1 12
        0x56, // JUMP
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // padding to 12
        0x5b, // JUMPDEST at 12
        0x60, 0x01, // PUSH1 1
        0x57, // JUMPI (should jump to 16 from earlier push)
        0x5b, // JUMPDEST at 16
    };

    var bytecode = try BytecodeDefault.init(allocator, &code);
    defer bytecode.deinit();

    // Both jumpdests should be valid
    try std.testing.expect(bytecode.isValidJumpDest(12));
    try std.testing.expect(bytecode.isValidJumpDest(16));

    // The validation should have been done in a single forward pass
    // without needing to scan backward to find PUSH instructions
}
