const std = @import("std");
const testing = std.testing;
const evm_mod = @import("evm");
const primitives = @import("voltaire");
const log = evm_mod.log;

// Import specific types we need
const bytecode_mod = evm_mod.bytecode;
const MemoryDatabase = evm_mod.MemoryDatabase;
const Address = primitives.Address.Address;
const Evm = evm_mod.Evm;

// Test that verifies both fusion detection AND execution
test "fusion: PUSH+ADD fusion detection and execution" {
    log.info("Testing PUSH+ADD fusion detection and execution", .{});
    const allocator = testing.allocator;

    // Simple bytecode with PUSH+ADD that should be fused
    // This pushes 10, then PUSH1 5 + ADD should fuse, leaving 15 on stack
    const bytecode = [_]u8{
        0x60, 0x0A, // PUSH1 10
        0x60, 0x05, // PUSH1 5
        0x01, // ADD (should fuse with previous PUSH1)
        0x60, 0x00, // PUSH1 0
        0x52, // MSTORE (store result at memory[0])
        0x60, 0x20, // PUSH1 32
        0x60, 0x00, // PUSH1 0
        0xF3, // RETURN (return memory[0:32])
    };

    // First verify fusion detection
    const Bytecode = evm_mod.Bytecode(.{
        .max_bytecode_size = 1024,
        .fusions_enabled = true, // Enable fusion detection
    });

    var bc = try Bytecode.init(allocator, &bytecode);
    defer bc.deinit();

    // Iterate through opcodes and check for fusion
    var iter = bc.createIterator();
    var found_fusion = false;

    while (try iter.next()) |op_data| {
        switch (op_data) {
            .push_add_fusion => |data| {
                found_fusion = true;
                try testing.expectEqual(@as(u256, 5), data.value);
                log.info("Found PUSH_ADD fusion with value {}", .{data.value});
            },
            else => {},
        }
    }

    try testing.expect(found_fusion);
    log.info("Fusion detection verified, now testing execution", .{});

    // Now test execution with fusion enabled
    const Database = @import("evm").Database;
    const BlockInfo = @import("evm").BlockInfo;
    const TransactionContext = @import("evm").TransactionContext;
    const DefaultEvm = @import("evm").DefaultEvm;

    var db = Database.init(allocator);
    defer db.deinit();

    const block_info = BlockInfo{
        .chain_id = 1,
        .number = 1,
        .timestamp = 1000,
        .difficulty = 100,
        .gas_limit = 30000000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 0,
        .blob_base_fee = 0,
        .prev_randao = @as([32]u8, @splat(0)),
        .blob_versioned_hashes = &.{},
    };

    const tx_context = TransactionContext{
        .gas_limit = 1000000,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };

    var evm = try DefaultEvm.init(allocator, &db, block_info, tx_context, 0, primitives.ZERO_ADDRESS);
    defer evm.deinit();

    // Create contract with our bytecode
    const create_params = DefaultEvm.CallParams{
        .create = .{
            .caller = primitives.ZERO_ADDRESS,
            .value = 0,
            .init_code = &bytecode,
            .gas = 100000,
        },
    };

    var result = evm.call(create_params);
    defer result.deinit(allocator);

    // Check execution succeeded
    try testing.expect(result.success);

    // The output should be the deployed contract code that returns 15
    // Our bytecode stores 15 at memory[0] and returns it
    try testing.expect(result.gas_left > 0);
    log.info("Execution succeeded with gas_left: {}", .{result.gas_left});
}

test "fusion: Bytecode analysis detects PUSH+SUB fusion" {
    log.info("Testing PUSH+SUB fusion detection", .{});
    const allocator = testing.allocator;

    const bytecode = [_]u8{
        0x60, 0x03, // PUSH1 3
        0x03, // SUB
        0x00, // STOP
    };

    const Bytecode = evm_mod.Bytecode(.{
        .max_bytecode_size = 1024,
        .fusions_enabled = true,
        .fusion_profile = .all,
    });

    var bc = try Bytecode.init(allocator, &bytecode);
    defer bc.deinit();

    var iter = bc.createIterator();
    var found_fusion = false;

    while (try iter.next()) |op_data| {
        switch (op_data) {
            .push_sub_fusion => |data| {
                found_fusion = true;
                try testing.expectEqual(@as(u256, 3), data.value);
                log.info("Found PUSH_SUB fusion with value {}", .{data.value});
            },
            else => {},
        }
    }

    try testing.expect(found_fusion);
}

test "fusion: Bytecode analysis detects PUSH+MUL fusion" {
    log.info("Testing PUSH+MUL fusion detection", .{});
    const allocator = testing.allocator;

    const bytecode = [_]u8{
        0x60, 0x02, // PUSH1 2
        0x02, // MUL
        0x00, // STOP
    };

    const Bytecode = evm_mod.Bytecode(.{
        .max_bytecode_size = 1024,
        .fusions_enabled = true,
        .fusion_profile = .all,
    });

    var bc = try Bytecode.init(allocator, &bytecode);
    defer bc.deinit();

    var iter = bc.createIterator();
    var found_fusion = false;

    while (try iter.next()) |op_data| {
        switch (op_data) {
            .push_mul_fusion => |data| {
                found_fusion = true;
                try testing.expectEqual(@as(u256, 2), data.value);
                log.info("Found PUSH_MUL fusion with value {}", .{data.value});
            },
            else => {},
        }
    }

    try testing.expect(found_fusion);
}

test "fusion: Bytecode analysis detects PUSH+DIV fusion" {
    log.info("Testing PUSH+DIV fusion detection", .{});
    const allocator = testing.allocator;

    const bytecode = [_]u8{
        0x60, 0x04, // PUSH1 4
        0x04, // DIV
        0x00, // STOP
    };

    const Bytecode = evm_mod.Bytecode(.{
        .max_bytecode_size = 1024,
        .fusions_enabled = true,
        .fusion_profile = .all,
    });

    var bc = try Bytecode.init(allocator, &bytecode);
    defer bc.deinit();

    var iter = bc.createIterator();
    var found_fusion = false;

    while (try iter.next()) |op_data| {
        switch (op_data) {
            .push_div_fusion => |data| {
                found_fusion = true;
                try testing.expectEqual(@as(u256, 4), data.value);
                log.info("Found PUSH_DIV fusion with value {}", .{data.value});
            },
            else => {},
        }
    }

    try testing.expect(found_fusion);
}

test "fusion: Bytecode analysis detects PUSH+AND fusion" {
    log.info("Testing PUSH+AND fusion detection", .{});
    const allocator = testing.allocator;

    const bytecode = [_]u8{
        0x60, 0xFF, // PUSH1 0xFF
        0x16, // AND
        0x00, // STOP
    };

    const Bytecode = evm_mod.Bytecode(.{
        .max_bytecode_size = 1024,
        .fusions_enabled = true,
    });

    var bc = try Bytecode.init(allocator, &bytecode);
    defer bc.deinit();

    var iter = bc.createIterator();
    var found_fusion = false;

    while (try iter.next()) |op_data| {
        switch (op_data) {
            .push_and_fusion => |data| {
                found_fusion = true;
                try testing.expectEqual(@as(u256, 0xFF), data.value);
                log.info("Found PUSH_AND fusion with value {}", .{data.value});
            },
            else => {},
        }
    }

    try testing.expect(found_fusion);
}

test "fusion: Bytecode analysis detects PUSH+OR fusion" {
    log.info("Testing PUSH+OR fusion detection", .{});
    const allocator = testing.allocator;

    const bytecode = [_]u8{
        0x60, 0x0F, // PUSH1 0x0F
        0x17, // OR
        0x00, // STOP
    };

    const Bytecode = evm_mod.Bytecode(.{
        .max_bytecode_size = 1024,
        .fusions_enabled = true,
        .fusion_profile = .all,
    });

    var bc = try Bytecode.init(allocator, &bytecode);
    defer bc.deinit();

    var iter = bc.createIterator();
    var found_fusion = false;

    while (try iter.next()) |op_data| {
        switch (op_data) {
            .push_or_fusion => |data| {
                found_fusion = true;
                try testing.expectEqual(@as(u256, 0x0F), data.value);
                log.info("Found PUSH_OR fusion with value {}", .{data.value});
            },
            else => {},
        }
    }

    try testing.expect(found_fusion);
}

test "fusion: Bytecode analysis detects PUSH+XOR fusion" {
    log.info("Testing PUSH+XOR fusion detection", .{});
    const allocator = testing.allocator;

    const bytecode = [_]u8{
        0x60, 0xAA, // PUSH1 0xAA
        0x18, // XOR
        0x00, // STOP
    };

    const Bytecode = evm_mod.Bytecode(.{
        .max_bytecode_size = 1024,
        .fusions_enabled = true,
        .fusion_profile = .all,
    });

    var bc = try Bytecode.init(allocator, &bytecode);
    defer bc.deinit();

    var iter = bc.createIterator();
    var found_fusion = false;

    while (try iter.next()) |op_data| {
        switch (op_data) {
            .push_xor_fusion => |data| {
                found_fusion = true;
                try testing.expectEqual(@as(u256, 0xAA), data.value);
                log.info("Found PUSH_XOR fusion with value {}", .{data.value});
            },
            else => {},
        }
    }

    try testing.expect(found_fusion);
}

test "fusion: Bytecode analysis detects PUSH+JUMP fusion" {
    log.info("Testing PUSH+JUMP fusion detection", .{});
    const allocator = testing.allocator;

    // Bytecode with PUSH+JUMP
    const bytecode = [_]u8{
        0x60, 0x05, // PUSH1 5 (jump destination)
        0x56, // JUMP
        0xFE, // INVALID
        0xFE, // INVALID
        0x5B, // JUMPDEST at position 5
        0x00, // STOP
    };

    const Bytecode = evm_mod.Bytecode(.{
        .max_bytecode_size = 1024,
        .fusions_enabled = true,
    });

    var bc = try Bytecode.init(allocator, &bytecode);
    defer bc.deinit();

    var iter = bc.createIterator();
    var found_fusion = false;

    while (try iter.next()) |op_data| {
        switch (op_data) {
            .push_jump_fusion => |data| {
                found_fusion = true;
                try testing.expectEqual(@as(u256, 5), data.value);
                log.info("Found PUSH_JUMP fusion with value {}", .{data.value});
            },
            else => {},
        }
    }

    try testing.expect(found_fusion);
}

test "fusion: Bytecode analysis detects PUSH+JUMPI fusion" {
    log.info("Testing PUSH+JUMPI fusion detection", .{});
    const allocator = testing.allocator;

    // Bytecode with PUSH+JUMPI (note: condition is separate)
    const bytecode = [_]u8{
        0x60, 0x01, // PUSH1 1 (condition)
        0x60, 0x07, // PUSH1 7 (jump destination)
        0x57, // JUMPI
        0xFE, // INVALID
        0xFE, // INVALID
        0x5B, // JUMPDEST at position 7
        0x00, // STOP
    };

    const Bytecode = evm_mod.Bytecode(.{
        .max_bytecode_size = 1024,
        .fusions_enabled = true,
    });

    var bc = try Bytecode.init(allocator, &bytecode);
    defer bc.deinit();

    var iter = bc.createIterator();
    var found_fusion = false;

    while (try iter.next()) |op_data| {
        switch (op_data) {
            .push_jumpi_fusion => |data| {
                found_fusion = true;
                try testing.expectEqual(@as(u256, 7), data.value);
                log.info("Found PUSH_JUMPI fusion with value {}", .{data.value});
            },
            else => {},
        }
    }

    try testing.expect(found_fusion);
}

test "fusion: Large PUSH32+ADD fusion" {
    log.info("Testing large PUSH32+ADD fusion", .{});
    const allocator = testing.allocator;

    // Bytecode with PUSH32+ADD (tests pointer-based metadata)
    const bytecode = [_]u8{
        0x7F, // PUSH32
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0x01, // ADD
        0x00, // STOP
    };

    const Bytecode = evm_mod.Bytecode(.{
        .max_bytecode_size = 1024,
        .fusions_enabled = true,
        .fusion_profile = .all,
    });

    var bc = try Bytecode.init(allocator, &bytecode);
    defer bc.deinit();

    var iter = bc.createIterator();
    var found_fusion = false;

    while (try iter.next()) |op_data| {
        switch (op_data) {
            .push_add_fusion => |data| {
                found_fusion = true;
                const expected_value = std.math.maxInt(u256);
                try testing.expectEqual(expected_value, data.value);
                log.info("Found PUSH32_ADD fusion", .{});
            },
            else => {},
        }
    }

    try testing.expect(found_fusion);
}

test "fusion: Multiple fusions in sequence" {
    log.info("Testing multiple sequential fusions", .{});
    const allocator = testing.allocator;

    // Bytecode with multiple fusion opportunities
    const bytecode = [_]u8{
        0x60, 0x05, // PUSH1 5
        0x01, // ADD
        0x60, 0x03, // PUSH1 3
        0x02, // MUL
        0x60, 0x02, // PUSH1 2
        0x04, // DIV
        0x00, // STOP
    };

    const Bytecode = evm_mod.Bytecode(.{
        .max_bytecode_size = 1024,
        .fusions_enabled = true,
        .fusion_profile = .all,
    });

    var bc = try Bytecode.init(allocator, &bytecode);
    defer bc.deinit();

    var iter = bc.createIterator();
    var fusion_count: u32 = 0;

    while (try iter.next()) |op_data| {
        switch (op_data) {
            .push_add_fusion => {
                fusion_count += 1;
                log.info("Found PUSH_ADD fusion", .{});
            },
            .push_mul_fusion => {
                fusion_count += 1;
                log.info("Found PUSH_MUL fusion", .{});
            },
            .push_div_fusion => {
                fusion_count += 1;
                log.info("Found PUSH_DIV fusion", .{});
            },
            .push_sub_fusion, .push_and_fusion, .push_or_fusion, .push_xor_fusion, .push_jump_fusion, .push_jumpi_fusion => {
                fusion_count += 1;
            },
            else => {},
        }
    }

    // Should detect 3 fusions
    try testing.expectEqual(@as(u32, 3), fusion_count);
    log.info("Detected {} fusions in sequence", .{fusion_count});
}

test "fusion: ten-thousand-hashes bytecode with PUSH+JUMP fusion" {
    std.testing.log_level = .err;
    log.info("Testing ten-thousand-hashes bytecode with fusion", .{});
    const allocator = testing.allocator;

    // The ten-thousand-hashes DEPLOYMENT bytecode from bench/official/cases/ten-thousand-hashes/bytecode.txt
    const deployment_hex = "6080604052348015600e575f5ffd5b50609780601a5f395ff3fe6080604052348015600e575f5ffd5b50600436106026575f3560e01c806330627b7c14602a575b5f5ffd5b60306032565b005b5f5b614e20811015605e5760408051602081018390520160408051601f19818403019052526001016034565b5056fea26469706673582212202c247f39d615d7f66942cd6ed505d8ea34fbfcbe16ac875ed08c4a9c229325f364736f6c634300081e0033";

    // Convert hex to bytes
    var deployment_buf: [512]u8 = undefined;
    const deployment_len = deployment_hex.len / 2;
    for (0..deployment_len) |i| {
        const byte_str = deployment_hex[i * 2 .. i * 2 + 2];
        deployment_buf[i] = std.fmt.parseInt(u8, byte_str, 16) catch unreachable;
    }
    const deployment_bytecode = deployment_buf[0..deployment_len];

    log.info("Deployment bytecode is {} bytes", .{deployment_bytecode.len});

    // Extract the runtime code (after position 0x1a)
    // The init code at 0x13 does PUSH1 0x1a (position 26) for CODECOPY
    const runtime_start = 0x1a;
    const runtime_bytecode = deployment_bytecode[runtime_start..];

    log.info("Runtime bytecode starts at 0x{x}, is {} bytes", .{ runtime_start, runtime_bytecode.len });

    // Analyze the RUNTIME bytecode for fusion detection
    const Bytecode = evm_mod.Bytecode(.{
        .max_bytecode_size = 1024,
        .fusions_enabled = true,
    });

    var bc = try Bytecode.init(allocator, runtime_bytecode);
    defer bc.deinit();

    // Pretty print the runtime bytecode to verify correct PCs
    const pretty = try bc.pretty_print(allocator);
    defer allocator.free(pretty);
    log.info("Runtime bytecode analysis (first 2000 chars):\n{s}", .{pretty[0..@min(pretty.len, 2000)]});

    // Count fusions detected
    var iter = bc.createIterator();
    var fusion_count: u32 = 0;
    var push_jump_count: u32 = 0;

    while (try iter.next()) |op_data| {
        switch (op_data) {
            .push_jump_fusion => |data| {
                push_jump_count += 1;
                log.info("Found PUSH_JUMP fusion with value 0x{x}", .{data.value});
            },
            .push_jumpi_fusion => |data| {
                fusion_count += 1;
                log.info("Found PUSH_JUMPI fusion with value 0x{x}", .{data.value});
            },
            .push_add_fusion, .push_sub_fusion, .push_mul_fusion, .push_div_fusion, .push_and_fusion, .push_or_fusion, .push_xor_fusion => {
                fusion_count += 1;
            },
            else => {},
        }
    }

    // We expect to find some PUSH+JUMP fusions in this bytecode
    log.info("Found {} PUSH_JUMP fusions and {} other fusions", .{ push_jump_count, fusion_count });
    try testing.expect(push_jump_count > 0 or fusion_count > 0);

    // Now test execution with proper deployment and call flow
    const Database = evm_mod.Database;
    var db = Database.init(allocator);
    defer db.deinit();

    const BlockInfo = evm_mod.BlockInfo;
    const TransactionContext = evm_mod.TransactionContext;
    const DefaultEvm = evm_mod.DefaultEvm;

    const block_info = BlockInfo{
        .chain_id = 1,
        .number = 1,
        .timestamp = 1000,
        .difficulty = 100,
        .gas_limit = 30000000,
        .coinbase = Address.ZERO,
        .base_fee = 0,
        .blob_base_fee = 0,
        .prev_randao = @as([32]u8, @splat(0)),
        .blob_versioned_hashes = &.{},
    };

    const tx_context = TransactionContext{
        .gas_limit = 10000000,
        .coinbase = Address.ZERO,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };

    var evm = try DefaultEvm.init(allocator, &db, block_info, tx_context, 0, Address.ZERO);
    defer evm.deinit();

    // Step 1: Deploy the contract using CREATE (deployment bytecode)
    log.info("Deploying contract with deployment bytecode...", .{});
    const create_params = DefaultEvm.CallParams{
        .create = .{
            .caller = Address.ZERO,
            .value = 0,
            .init_code = deployment_bytecode, // Use the full deployment bytecode as bytes
            .gas = 1000000,
        },
    };

    var deploy_result = evm.call(create_params);
    defer deploy_result.deinit(allocator);

    // Deployment should succeed
    try testing.expect(deploy_result.success);

    // Prefer created_address if available; older path used output[0..20]
    const contract_address = if (deploy_result.created_address) |addr| addr else blk: {
        try testing.expect(deploy_result.output.len == 20);
        break :blk Address{ .bytes = deploy_result.output[0..20].* };
    };

    // Step 2: Call the deployed contract function. 20,000 iterations of
    // keccak256(abi.encodePacked(i)) grow memory by 64 bytes each, so the call
    // needs about 5.45M gas (quadratic memory expansion); 5M runs out of gas.
    const calldata = [_]u8{ 0x30, 0x62, 0x7b, 0x7c }; // Function selector as bytes

    const call_params = DefaultEvm.CallParams{
        .call = .{
            .caller = Address.ZERO,
            .to = contract_address,
            .value = 0,
            .input = &calldata,
            .gas = 6000000,
        },
    };

    var call_result = evm.call(call_params);
    defer call_result.deinit(allocator);
    try testing.expect(call_result.success);
    try testing.expect(call_result.gas_left < 1000000);

    // Differential: the same deployment and call without fusion must succeed
    // with identical remaining gas. Fusion must never change gas accounting.
    const UnfusedEvm = evm_mod.Evm(.{ .enable_fusion = false });
    var unfused_db = Database.init(allocator);
    defer unfused_db.deinit();
    var unfused_evm = try UnfusedEvm.init(allocator, &unfused_db, block_info, tx_context, 0, Address.ZERO);
    defer unfused_evm.deinit();

    var unfused_deploy = unfused_evm.call(UnfusedEvm.CallParams{
        .create = .{
            .caller = Address.ZERO,
            .value = 0,
            .init_code = deployment_bytecode,
            .gas = 1000000,
        },
    });
    defer unfused_deploy.deinit(allocator);
    try testing.expect(unfused_deploy.success);
    try testing.expectEqual(deploy_result.gas_left, unfused_deploy.gas_left);
    try testing.expect(unfused_deploy.created_address != null);
    try testing.expectEqual(contract_address, unfused_deploy.created_address.?);

    var unfused_call = unfused_evm.call(UnfusedEvm.CallParams{
        .call = .{
            .caller = Address.ZERO,
            .to = contract_address,
            .value = 0,
            .input = &calldata,
            .gas = 6000000,
        },
    });
    defer unfused_call.deinit(allocator);
    try testing.expect(unfused_call.success);
    try testing.expectEqual(call_result.gas_left, unfused_call.gas_left);
}

test "fusion: No fusion when disabled" {
    log.info("Testing that fusion doesn't occur when disabled", .{});
    const allocator = testing.allocator;

    const bytecode = [_]u8{
        0x60, 0x05, // PUSH1 5
        0x01, // ADD
        0x00, // STOP
    };

    // Create bytecode analyzer with fusion DISABLED
    const Bytecode = evm_mod.Bytecode(.{
        .max_bytecode_size = 1024,
        .fusions_enabled = false, // Disable fusion
    });

    var bc = try Bytecode.init(allocator, &bytecode);
    defer bc.deinit();

    var iter = bc.createIterator();
    var found_fusion = false;
    var found_regular_push = false;
    var found_regular_add = false;

    while (try iter.next()) |op_data| {
        switch (op_data) {
            .push_add_fusion => {
                found_fusion = true;
            },
            .push => |data| {
                found_regular_push = true;
                try testing.expectEqual(@as(u8, 1), data.size);
                try testing.expectEqual(@as(u256, 5), data.value);
            },
            .regular => |data| {
                if (data.opcode == 0x01) { // ADD
                    found_regular_add = true;
                }
            },
            else => {},
        }
    }

    // Should NOT find fusion, but should find regular opcodes
    try testing.expect(!found_fusion);
    try testing.expect(found_regular_push);
    try testing.expect(found_regular_add);

    log.info("Confirmed: no fusion when disabled", .{});
}

test {
    _ = @import("fusion/superinstruction_detection_test.zig");
    _ = @import("fusion/superinstruction_execution_test.zig");
    _ = @import("fusion/superinstruction_bounds_test.zig");
}

test "selective fusion falls back by prefix and significant width" {
    const B = evm_mod.Bytecode(.{ .fusion_profile = .{ .mask = evm_mod.FusionMask.initMany(&.{
        .PUSH_ADD_INLINE, .PUSH_DIV_LIMBS2, .AND_MASK160, .EQ_JUMPI,
    }) } });
    const add = [_]u8{ 0x68, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 0x80 };
    try testing.expect(B.fusionAt(&add, 0).? == .push_add_fusion);
    const div = [_]u8{ 0x68, 1, 0, 0, 0, 0, 0, 0, 0, 0, 4 };
    try testing.expect(B.fusionAt(&div, 0).? == .push_div_fusion);
    try testing.expect(B.fusionAt(&.{ 0x60, 4, 4 }, 0) == null);
    const mask = [_]u8{0x73} ++ @as([20]u8, @splat(0xff)) ++ [_]u8{0x16};
    try testing.expect(B.fusionAt(&mask, 0).? == .push_and_fusion);
    try testing.expect(B.fusionAt(&.{ 0x14, 0x60, 0, 0x57 }, 0).? == .compare_jumpi);
    try testing.expect(B.fusionAt(&.{ 0x10, 0x60, 0, 0x57 }, 0) == null);
}

test "all selective and disabled Tier 1 schedules return identical gas and output" {
    const allocator = testing.allocator;
    const contract = Address{ .bytes = @splat(0x42) };
    const selected = comptime evm_mod.FusionProfile{ .mask = evm_mod.FusionMask.initOne(.PUSH_ADD_INLINE) };
    var expected_gas: ?u64 = null;
    inline for (.{ evm_mod.FusionProfile.off, selected, evm_mod.FusionProfile.legacy }) |profile| {
        const Vm = Evm(.{ .enable_cold_tier0 = false, .fusion_profile = profile });
        var db = evm_mod.Database.init(allocator);
        defer db.deinit();
        // PUSH 3, PUSH 5, ADD, DUP1, MUL, PUSH0, MSTORE, return word 64.
        const hash = try db.set_code(&.{ 0x60, 3, 0x60, 5, 1, 0x80, 2, 0x5f, 0x52, 0x60, 32, 0x5f, 0xf3 });
        try db.set_account(contract.bytes, .{ .balance = 0, .nonce = 1, .code_hash = hash, .storage_root = @splat(0) });
        var vm = try Vm.init(allocator, &db, evm_mod.BlockInfo.init(), .{
            .gas_limit = 100000,
            .chain_id = 1,
            .coinbase = Address.ZERO,
            .allow_gas_price_below_base_fee = true,
        }, 0, Address.ZERO);
        defer vm.deinit();
        var result = vm.call(.{ .call = .{ .caller = Address.ZERO, .to = contract, .input = &.{}, .gas = 100000, .value = 0 } });
        defer result.deinit(allocator);
        try testing.expect(result.success);
        try testing.expectEqualSlices(u8, &(@as([31]u8, @splat(0)) ++ [_]u8{64}), result.output);
        if (expected_gas) |gas| try testing.expectEqual(gas, result.gas_left);
        expected_gas = result.gas_left;

        var exhausted = vm.call(.{ .call = .{ .caller = Address.ZERO, .to = contract, .input = &.{}, .gas = 1, .value = 0 } });
        defer exhausted.deinit(allocator);
        try testing.expect(!exhausted.success);
        try testing.expectEqual(@as(u64, 0), exhausted.gas_left);
        try testing.expectEqual(@as(usize, 0), exhausted.output.len);
    }
}

test "lazy and whole builders agree on each profile's PUSH ADD DUP1 schedule" {
    const allocator = testing.allocator;
    const profiles = comptime .{
        evm_mod.FusionProfile.off,
        evm_mod.FusionProfile{ .mask = evm_mod.FusionMask.initOne(.PUSH_ADD_INLINE) },
        evm_mod.FusionProfile.legacy,
    };
    inline for (profiles, .{ 5, 4, 3 }) |profile, slots| {
        const Vm = Evm(.{ .fusion_profile = profile });
        const Frame = Vm.Frame;
        const D = Frame.Dispatch;
        const code = [_]u8{ 0x60, 5, 1, 0x80, 0 };
        var whole = try D.initFromCode(Vm.Bytecode, allocator, &code, &Frame.opcode_handlers);
        defer whole.deinit();
        var items: std.ArrayList(D.Item) = .empty;
        defer items.deinit(allocator);
        var jumps: std.ArrayList(D.UnresolvedJump) = .empty;
        defer jumps.deinit(allocator);
        const exit = try D.emitBlock(Vm.Bytecode, allocator, &items, &jumps, &code, 0, &Frame.opcode_handlers, .{
            .jump = Frame.opcode_handlers[0x56],
            .jumpi = Frame.opcode_handlers[0x57],
            // Never emitted here: no PUSH of this code holds the PC of a JUMPDEST.
            .prefetch_target = @splat(Frame.opcode_handlers[0x5B]),
        });
        try testing.expectEqual(code.len, exit.closed);
        try testing.expectEqual(slots + 2, items.items.len);
        try testing.expectEqual(whole.items[0].first_block_gas.gas, items.items[1].jump_dest.gas);
        for (items.items[2..], whole.items[1..][0..slots], 0..) |lazy, eager, i| {
            if (i == 1) {
                try testing.expectEqual(@as(u64, 5), lazy.push_inline.value);
                try testing.expectEqual(lazy.push_inline.value, eager.push_inline.value);
            } else {
                try testing.expectEqual(lazy.opcode_handler, eager.opcode_handler);
            }
        }
    }
}

test "default 32-fusion profile executes all 7 Wave 5 superinstructions identically to unfused and MinimalEvm" {
    const allocator = testing.allocator;
    const contract = Address{ .bytes = @splat(0x55) };
    // Exercises: PUSH_DUP1_INLINE, PUSH_DUP2_INLINE, SWAP2_SWAP1, DUP_AND,
    // CONST_FOLD5_WIDE ((1 << 128) - 1), CONST_FOLD5_AND_MASK160 ((1 << 160) - 1 & tos),
    // and DUP1_PUSH_EQ_JUMPI (both fallthrough and taken).
    const code = [_]u8{
        0x60, 0x07, 0x80, // PUSH1 7; DUP1 -> PUSH_DUP1_INLINE -> [7, 7]
        0x60, 0x03, 0x81, // PUSH1 3; DUP2 -> PUSH_DUP2_INLINE -> [7, 3, 7, 7]
        0x91, 0x90, // SWAP2; SWAP1 -> SWAP2_SWAP1 -> [3, 7, 7, 7]
        0x81, 0x16, // DUP2; AND -> DUP_AND -> [3, 7, 7, 7]
        0x60, 0x01, 0x60, 0x01, 0x60, 0x80, 0x1b, 0x03, // CONST_FOLD5_WIDE -> [2^128-1, 3, 7, 7, 7]
        0x01, // ADD -> [2^128+2, 7, 7, 7]
        0x60, 0x01, 0x60, 0x01, 0x60, 0xa0, 0x1b, 0x03, 0x16, // CONST_FOLD5_AND_MASK160 -> [2^128+2, 7, 7, 7]
        0x80, 0x60, 0x05, 0x14, 0x60, 0x2c, 0x57, // DUP1_PUSH_EQ_JUMPI (not taken)
        0x50, // POP -> [7, 7, 7]
        0x80, 0x60, 0x07, 0x14, 0x60, 0x2c, 0x57, // DUP1_PUSH_EQ_JUMPI (taken -> pc 0x2c = 44)
        0xfe, // INVALID (skipped when jump taken)
        0x5b, // JUMPDEST (pc = 44 = 0x2c)
        0x5f, 0x52, // PUSH0; MSTORE
        0x60, 0x20, 0x5f, 0xf3, // RETURN(0, 32)
    };
    try testing.expectEqual(@as(u8, 0x5b), code[0x2c]);
    const B = evm_mod.Bytecode(.{ .fusion_profile = .default });
    try testing.expect(B.fusionAt(&code, 0).? == .push_dup1_inline);
    try testing.expect(B.fusionAt(&code, 3).? == .push_dup2_inline);
    try testing.expect(B.fusionAt(&code, 6).? == .swap2_swap1);
    try testing.expect(B.fusionAt(&code, 8).? == .dup_and);
    try testing.expect(B.fusionAt(&code, 10).? == .const_fold5);
    try testing.expect(B.fusionAt(&code, 19).? == .const_fold5_and_mask160);
    try testing.expect(B.fusionAt(&code, 28).? == .dup1_push_eq_jumpi);

    const validating: evm_mod.TracerConfig = .{ .enabled = true, .enable_validation = true };
    const VmDefault = Evm(.{ .enable_cold_tier0 = false, .fusion_profile = .default });
    const VmOff = Evm(.{ .enable_cold_tier0 = false, .fusion_profile = .off });
    const VmTraced = Evm(.{ .enable_cold_tier0 = false, .fusion_profile = .default, .tracer_config = validating });

    var expected_gas: ?u64 = null;
    inline for (.{ VmOff, VmDefault, VmTraced }) |Vm| {
        var db = evm_mod.Database.init(allocator);
        defer db.deinit();
        const hash = try db.set_code(&code);
        try db.set_account(contract.bytes, .{ .balance = 0, .nonce = 1, .code_hash = hash, .storage_root = @splat(0) });
        var vm = try Vm.init(allocator, &db, evm_mod.BlockInfo.init(), .{
            .gas_limit = 100000,
            .chain_id = 1,
            .coinbase = Address.ZERO,
            .allow_gas_price_below_base_fee = true,
        }, 0, Address.ZERO);
        defer vm.deinit();
        var result = vm.call(.{ .call = .{ .caller = Address.ZERO, .to = contract, .input = &.{}, .gas = 100000, .value = 0 } });
        defer result.deinit(allocator);
        try testing.expect(result.success);
        try testing.expectEqualSlices(u8, &(@as([31]u8, @splat(0)) ++ [_]u8{7}), result.output);
        if (expected_gas) |g| try testing.expectEqual(g, result.gas_left);
        expected_gas = result.gas_left;
        if (Vm == VmTraced) {
            try testing.expectEqual(@as(u64, 0), vm.tracer.failed_checks);
        }
    }
}
