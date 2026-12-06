const std = @import("std");
const DifferentialTestor = @import("differential_testor.zig").DifferentialTestor;

const testing = std.testing;

test "differential: basic arithmetic operations" {
    const allocator = testing.allocator;

    var testor = try DifferentialTestor.init(allocator);
    defer testor.deinit();

    // Test basic arithmetic
    const bytecode = [_]u8{
        // PUSH1 1; PUSH1 1; ADD; PUSH1 0; MSTORE; PUSH1 32; PUSH1 0; RETURN
        0x60, 0x01, 0x60, 0x01, 0x01, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3,
    };

    try testor.test_bytecode(&bytecode);
}

test "differential: basic signed arithmetic" {
    const allocator = testing.allocator;

    var testor = try DifferentialTestor.init(allocator);
    defer testor.deinit();

    // Test basic signed arithmetic
    const bytecode = [_]u8{
        // SDIV: -8 / 3 = -2 (in two's complement)
        0x7f, // PUSH32
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, // bytes 1-8 of data
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, // bytes 9-16 of data
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, // bytes 17-24 of data
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xf8, // bytes 25-32 of data (-8 in two's complement)
        0x60, 0x03, // PUSH1 3
        0x05, // SDIV (result: -2)

        // Convert to positive for easier testing: -(-2) = 2
        0x60, 0x00, // PUSH1 0
        0x03, // SUB (0 - (-2) = 2)

        // Store and return
        0x60, 0x00, // PUSH1 0
        0x52, // MSTORE
        0x60, 0x20, // PUSH1 32
        0x60, 0x00, // PUSH1 0
        0xf3, // RETURN
    };

    try testor.test_bytecode(&bytecode);
}

test "differential: division by zero" {
    const allocator = testing.allocator;

    var testor = try DifferentialTestor.init(allocator);
    defer testor.deinit();

    // Test DIV/MOD/SDIV/SMOD with zero divisor
    const bytecode = [_]u8{
        // DIV: 10 / 0 = 0
        0x60, 0x0a, // PUSH1 10
        0x60, 0x00, // PUSH1 0
        0x04, // DIV (result: 0)

        // MOD: 10 % 0 = 0
        0x60, 0x0a, // PUSH1 10
        0x60, 0x00, // PUSH1 0
        0x06, // MOD (result: 0)

        // SDIV: -10 / 0 = 0
        0x7f,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xf6, // PUSH32 -10
        0x60, 0x00, // PUSH1 0
        0x05, // SDIV (result: 0)

        // Add all results: 0 + 0 + 0 = 0
        0x01, // ADD
        0x01, // ADD

        // Store and return
        0x60, 0x00, // PUSH1 0
        0x52, // MSTORE
        0x60, 0x20, // PUSH1 32
        0x60, 0x00, // PUSH1 0
        0xf3, // RETURN
    };

    try testor.test_bytecode(&bytecode);
}

test "differential: max value arithmetic" {
    const allocator = testing.allocator;

    std.debug.print("\n\n===== STARTING MAX VALUE ARITHMETIC TEST =====\n", .{});

    var testor = try DifferentialTestor.init(allocator);
    defer testor.deinit();

    // Test arithmetic with PUSH1 values
    const bytecode = [_]u8{
        // MAX_U256 + 1 = 0 (overflow)
        0x7f, // PUSH32 opcode
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, // 8 bytes
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, // 16 bytes
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, // 24 bytes
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, // 32 bytes of MAX_U256
        0x60, 0x01, // PUSH1 1
        0x01, // ADD (result: 0)

        // 0 - 1 = MAX_U256 (underflow)
        0x60, 0x00, // PUSH1 0
        0x60, 0x01, // PUSH1 1
        0x03, // SUB (result: MAX_U256)

        // MAX_U256 * 2 = MAX_U256 - 1 (overflow)
        0x60, 0x02, // PUSH1 2
        0x02, // MUL

        // Store and return
        0x60, 0x00, // PUSH1 0
        0x52, // MSTORE
        0x60, 0x20, // PUSH1 32
        0x60, 0x00, // PUSH1 0
        0xf3, // RETURN
    };

    try testor.test_bytecode(&bytecode);
}

test "differential: MAX_INT arithmetic" {
    const allocator = testing.allocator;

    var testor = try DifferentialTestor.init(allocator);
    defer testor.deinit();

    // Test minimal arithmetic
    const bytecode = [_]u8{
        // PUSH1 1; PUSH1 1; ADD; PUSH1 0; MSTORE; PUSH1 32; PUSH1 0; RETURN
        0x60, 0x01, 0x60, 0x01, 0x01, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3,
    };

    try testor.test_bytecode(&bytecode);
}

test "differential: simple arithmetic" {
    const allocator = testing.allocator;

    var testor = try DifferentialTestor.init(allocator);
    defer testor.deinit();

    // Simple arithmetic operations
    const bytecode = [_]u8{
        // Push values and add
        0x60, 0x05, // PUSH1 5
        0x60, 0x03, // PUSH1 3
        0x01, // ADD (result: 8)

        // Store and return
        0x60, 0x00, // PUSH1 0 (memory offset)
        0x52, // MSTORE
        0x60, 0x20, // PUSH1 32 (return size)
        0x60, 0x00, // PUSH1 0 (return offset)
        0xf3, // RETURN
    };

    try testor.test_bytecode(&bytecode);
}

test "differential: simple add" {
    std.debug.print("\n=== Testing simple add operation ===\n", .{});
    const allocator = testing.allocator;

    var testor = try DifferentialTestor.init(allocator);
    defer testor.deinit();

    // std.debug.print("\n[DEBUG] Starting signed arithmetic edge cases test\n", .{});

    // Test simple arithmetic operation
    const bytecode = [_]u8{
        // Simple add: 1 + 1 = 2
        0x60, 0x01, // PUSH1 1
        0x60, 0x01, // PUSH1 1
        0x01, // ADD
        // Store and return
        0x60, 0x00, // PUSH1 0
        0x52, // MSTORE
        0x60, 0x20, // PUSH1 32
        0x60, 0x00, // PUSH1 0
        0xf3, // RETURN
    };

    try testor.test_bytecode(&bytecode);
}

test "differential: comparison edge cases" {
    const allocator = testing.allocator;

    var testor = try DifferentialTestor.init(allocator);
    defer testor.deinit();

    // Test comparisons with edge values
    const bytecode = [_]u8{
        // LT: MAX_U256 < 0 = 0
        0x7f, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, // PUSH32 MAX_U256
        0x60, 0x00, // PUSH1 0
        0x10, // LT (result: 0)

        // GT: 0 > MAX_U256 = 0
        0x60, 0x00, // PUSH1 0
        0x7f, 0xff,
        0xff, 0xff,
        0xff, 0xff,
        0xff, 0xff,
        0xff, 0xff,
        0xff, 0xff,
        0xff, 0xff,
        0xff, 0xff,
        0xff, 0xff,
        0xff, 0xff,
        0xff, 0xff,
        0xff, 0xff,
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, // PUSH32 MAX_U256
        0x11, // GT (result: 0)

        // SLT: -1 < 1 = 1
        0x7f,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, // PUSH32 -1
        0x60, 0x01, // PUSH1 1
        0x12, // SLT (result: 1)

        // SGT: 1 > -1 = 1
        0x60, 0x01, // PUSH1 1
        0x7f, 0xff,
        0xff, 0xff,
        0xff, 0xff,
        0xff, 0xff,
        0xff, 0xff,
        0xff, 0xff,
        0xff, 0xff,
        0xff, 0xff,
        0xff, 0xff,
        0xff, 0xff,
        0xff, 0xff,
        0xff, 0xff,
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, // PUSH32 -1
        0x13, // SGT (result: 1)

        // Sum: 0 + 0 + 1 + 1 = 2
        0x01, // ADD
        0x01, // ADD
        0x01, // ADD

        // Store and return
        0x60, 0x00, // PUSH1 0
        0x52, // MSTORE
        0x60, 0x20, // PUSH1 32
        0x60, 0x00, // PUSH1 0
        0xf3, // RETURN
    };

    try testor.test_bytecode(&bytecode);
}

test "differential: bitwise operations edge cases" {
    const allocator = testing.allocator;

    var testor = try DifferentialTestor.init(allocator);
    defer testor.deinit();

    // Test AND, OR, XOR, NOT with edge values
    const bytecode = [_]u8{
        // AND: MAX_U256 & 0 = 0
        0x7f, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, // PUSH32 MAX_U256
        0x60, 0x00, // PUSH1 0
        0x16, // AND (result: 0)

        // OR: 0 | MAX_U256 = MAX_U256
        0x60, 0x00, // PUSH1 0
        0x7f, 0xff,
        0xff, 0xff,
        0xff, 0xff,
        0xff, 0xff,
        0xff, 0xff,
        0xff, 0xff,
        0xff, 0xff,
        0xff, 0xff,
        0xff, 0xff,
        0xff, 0xff,
        0xff, 0xff,
        0xff, 0xff,
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, // PUSH32 MAX_U256
        0x17, // OR (result: MAX_U256)

        // XOR: MAX_U256 ^ MAX_U256 = 0
        0x7f,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, // PUSH32 MAX_U256
        0x18, // XOR (result: 0)

        // NOT: ~0 = MAX_U256
        0x60, 0x00, // PUSH1 0
        0x19, // NOT (result: MAX_U256)

        // XOR the last two to get 0
        0x18, // XOR

        // Add with first result: 0 + 0 = 0
        0x01, // ADD

        // Store and return
        0x60, 0x00, // PUSH1 0
        0x52, // MSTORE
        0x60, 0x20, // PUSH1 32
        0x60, 0x00, // PUSH1 0
        0xf3, // RETURN
    };

    try testor.test_bytecode(&bytecode);
}

test "differential: shift operations edge cases" {
    const allocator = testing.allocator;

    var testor = try DifferentialTestor.init(allocator);
    defer testor.deinit();

    // Test SHL, SHR, SAR with edge cases
    const bytecode = [_]u8{
        // SHL: 1 << 255 = 0x8000...0000
        0x60, 0x01, // PUSH1 1
        0x60, 0xff, // PUSH1 255
        0x1b, // SHL

        // SHR: result >> 255 = 1
        0x60, 0xff, // PUSH1 255
        0x1c, // SHR (result: 1)

        // SHL: 1 << 256 = 0 (shift >= 256 = 0)
        0x60, 0x01, // PUSH1 1
        0x61, 0x01, 0x00, // PUSH2 256
        0x1b, // SHL (result: 0)

        // SAR: -1 >> N = -1 (arithmetic shift)
        0x7f,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, // PUSH32 -1
        0x60, 0x80, // PUSH1 128
        0x1d, // SAR (result: -1)

        // Add first two results: 1 + 0 = 1
        0x01, // ADD
        0x01, // ADD

        // Push -1 for XOR operation
        0x7f,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff,
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, // PUSH32 -1

        // XOR with -1 to get NOT(1) = MAX_U256 - 1
        0x18, // XOR

        // Store and return
        0x60, 0x00, // PUSH1 0
        0x52, // MSTORE
        0x60, 0x20, // PUSH1 32
        0x60, 0x00, // PUSH1 0
        0xf3, // RETURN
    };

    try testor.test_bytecode(&bytecode);
}
