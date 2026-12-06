//! Differential verification of benchmark contract & opcode fixtures across
//! Tier 0 cold baseline + Tier 1 fused, Tier 1 eager fused, and Tier 1 unfused.
//! Verifies identical deployment/execution success, gas_left, output bytes, and
//! final MPT state root (`Database.get_state_root`).
const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const testing = std.testing;

const gas_budget: u64 = 16_777_216;

const Tier0FusedEvm = evm.Evm(.{
    .eips = .{ .hardfork = .OSAKA },
    .enable_cold_tier0 = true,
    .enable_fusion = true,
    .block_gas_limit = gas_budget,
    .tracer_config = .disabled,
});
const Tier1FusedEvm = evm.Evm(.{
    .eips = .{ .hardfork = .OSAKA },
    .enable_cold_tier0 = false,
    .enable_fusion = true,
    .block_gas_limit = gas_budget,
    .tracer_config = .disabled,
});
const Tier1UnfusedEvm = evm.Evm(.{
    .eips = .{ .hardfork = .OSAKA },
    .enable_cold_tier0 = false,
    .enable_fusion = false,
    .block_gas_limit = gas_budget,
    .tracer_config = .disabled,
});

const FixtureOutcome = struct {
    deploy_gas_left: u64,
    created_address: primitives.Address.Address,
    call_success: bool,
    call_gas_left: u64,
    output: []u8,
    state_root: [32]u8,

    fn deinit(self: *FixtureOutcome, allocator: std.mem.Allocator) void {
        allocator.free(self.output);
    }
};

fn parseHexAlloc(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var count: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c == '0' and i + 1 < text.len and (text[i + 1] == 'x' or text[i + 1] == 'X')) {
            i += 1;
            continue;
        }
        if (std.ascii.isWhitespace(c)) continue;
        count += 1;
    }
    if (count == 0) return allocator.alloc(u8, 0);
    if (count % 2 != 0) return error.InvalidHex;

    const out = try allocator.alloc(u8, count / 2);
    errdefer allocator.free(out);

    var idx: usize = 0;
    i = 0;
    var hi_digit: ?u8 = null;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c == '0' and i + 1 < text.len and (text[i + 1] == 'x' or text[i + 1] == 'X')) {
            i += 1;
            continue;
        }
        if (std.ascii.isWhitespace(c)) continue;
        const d = std.fmt.charToDigit(c, 16) catch return error.InvalidHex;
        if (hi_digit == null) {
            hi_digit = d;
        } else {
            out[idx] = @intCast((hi_digit.? << 4) | d);
            idx += 1;
            hi_digit = null;
        }
    }
    return out;
}

fn executeFixtureWith(comptime EvmType: type, allocator: std.mem.Allocator, bytecode: []const u8, calldata: []const u8, is_deploy: bool) !FixtureOutcome {
    const caller = try primitives.Address.fromHex("0x1000000000000000000000000000000000000001");
    var database = evm.Database.init(allocator);
    defer database.deinit();

    try database.set_account(caller.bytes, .{
        .balance = std.math.maxInt(u256),
        .nonce = 0,
        .code_hash = @splat(0),
        .storage_root = @splat(0),
    });

    const block_info = evm.BlockInfo{
        .chain_id = 1,
        .number = 24_000_000,
        .timestamp = 1_800_000_000,
        .difficulty = 0,
        .gas_limit = gas_budget,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 7,
        .prev_randao = @splat(0),
        .blob_base_fee = 1_000_000_000,
        .blob_versioned_hashes = &.{},
    };
    const tx_context = evm.TransactionContext{
        .gas_limit = gas_budget,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };

    var instance = try EvmType.init(allocator, &database, block_info, tx_context, 0, caller);
    defer instance.deinit();

    var deploy_gas_left: u64 = gas_budget;
    var contract_address: primitives.Address.Address = undefined;
    if (is_deploy) {
        var deploy_res = instance.call(.{ .create = .{
            .caller = caller,
            .value = 0,
            .init_code = bytecode,
            .gas = gas_budget,
        } });
        defer deploy_res.deinit(allocator);
        if (!deploy_res.success) return error.DeploymentFailed;
        deploy_gas_left = deploy_res.gas_left;
        contract_address = deploy_res.created_address orelse return error.MissingCreatedAddress;
    } else {
        contract_address = try primitives.Address.fromHex("0xc0de000000000000000000000000000000000001");
        const code_hash = try database.set_code(bytecode);
        try database.set_account(contract_address.bytes, .{
            .balance = 0,
            .nonce = 1,
            .code_hash = code_hash,
            .storage_root = @splat(0),
        });
    }

    var call_res = instance.call(.{ .call = .{
        .caller = caller,
        .to = contract_address,
        .value = 0,
        .input = calldata,
        .gas = gas_budget,
    } });
    defer call_res.deinit(allocator);

    const output_copy = try allocator.dupe(u8, call_res.output);
    errdefer allocator.free(output_copy);
    const root = try database.get_state_root();

    return .{
        .deploy_gas_left = deploy_gas_left,
        .created_address = contract_address,
        .call_success = call_res.success,
        .call_gas_left = call_res.gas_left,
        .output = output_copy,
        .state_root = root,
    };
}

fn runFixtureDifferential(allocator: std.mem.Allocator, fixture_dir: []const u8, is_deploy: bool, require_success: bool) !void {
    const io = testing.io;
    const cwd = std.Io.Dir.cwd();

    const bc_path = try std.fmt.allocPrint(allocator, "{s}/bytecode.txt", .{fixture_dir});
    defer allocator.free(bc_path);
    const cd_path = try std.fmt.allocPrint(allocator, "{s}/calldata.txt", .{fixture_dir});
    defer allocator.free(cd_path);

    const bc_text = try cwd.readFileAlloc(io, bc_path, allocator, .limited(2 * 1024 * 1024));
    defer allocator.free(bc_text);
    const cd_text = try cwd.readFileAlloc(io, cd_path, allocator, .limited(2 * 1024 * 1024));
    defer allocator.free(cd_text);

    const bytecode = try parseHexAlloc(allocator, bc_text);
    defer allocator.free(bytecode);
    const calldata = try parseHexAlloc(allocator, cd_text);
    defer allocator.free(calldata);

    var tier0 = try executeFixtureWith(Tier0FusedEvm, allocator, bytecode, calldata, is_deploy);
    defer tier0.deinit(allocator);
    var tier1_fused = try executeFixtureWith(Tier1FusedEvm, allocator, bytecode, calldata, is_deploy);
    defer tier1_fused.deinit(allocator);
    var tier1_unfused = try executeFixtureWith(Tier1UnfusedEvm, allocator, bytecode, calldata, is_deploy);
    defer tier1_unfused.deinit(allocator);

    if (require_success and !tier0.call_success) {
        evm.log.err("fixture {s}: expected success, got call_success=false (gas_left={})", .{ fixture_dir, tier0.call_gas_left });
        return error.ExpectedFixtureSuccess;
    }
    if (tier0.call_gas_left >= gas_budget) {
        evm.log.err("fixture {s}: consumed zero gas (gas_left={})", .{ fixture_dir, tier0.call_gas_left });
        return error.NoGasConsumed;
    }

    const names = [_][]const u8{ "tier1_fused", "tier1_unfused" };
    for ([_]FixtureOutcome{ tier1_fused, tier1_unfused }, names) |other, name| {
        if (tier0.deploy_gas_left != other.deploy_gas_left or
            !std.mem.eql(u8, &tier0.created_address.bytes, &other.created_address.bytes) or
            tier0.call_success != other.call_success or
            tier0.call_gas_left != other.call_gas_left or
            !std.mem.eql(u8, tier0.output, other.output) or
            !std.mem.eql(u8, &tier0.state_root, &other.state_root))
        {
            evm.log.err("fixture {s} diverged vs {s}: tier0(ok={}, gas={}, out={}) vs {s}(ok={}, gas={}, out={})", .{
                fixture_dir,
                name,
                tier0.call_success,
                tier0.call_gas_left,
                tier0.output.len,
                name,
                other.call_success,
                other.call_gas_left,
                other.output.len,
            });
        }
        try testing.expectEqual(tier0.deploy_gas_left, other.deploy_gas_left);
        try testing.expectEqualSlices(u8, &tier0.created_address.bytes, &other.created_address.bytes);
        try testing.expectEqual(tier0.call_success, other.call_success);
        try testing.expectEqual(tier0.call_gas_left, other.call_gas_left);
        try testing.expectEqualSlices(u8, tier0.output, other.output);
        try testing.expectEqualSlices(u8, &tier0.state_root, &other.state_root);
    }
}

test "differential: erc20-transfer fixture across Tier 0, Tier 1 fused, and Tier 1 unfused" {
    try runFixtureDifferential(testing.allocator, "fixtures/erc20-transfer", true, true);
}

test "differential: erc20-mint fixture across Tier 0, Tier 1 fused, and Tier 1 unfused" {
    try runFixtureDifferential(testing.allocator, "fixtures/erc20-mint", true, true);
}

test "differential: erc20-approval-transfer fixture across Tier 0, Tier 1 fused, and Tier 1 unfused" {
    try runFixtureDifferential(testing.allocator, "fixtures/erc20-approval-transfer", true, true);
}

test "differential: ten-thousand-hashes fixture across Tier 0, Tier 1 fused, and Tier 1 unfused" {
    try runFixtureDifferential(testing.allocator, "fixtures/ten-thousand-hashes", true, true);
}

test "differential: mainnet runtime and precompile fixtures across Tier 0, Tier 1 fused, and Tier 1 unfused" {
    const runtime_success_dirs = [_][]const u8{
        "fixtures/weth-mainnet",
        "fixtures/opcodes-log",
        "fixtures/precompile-bn256add",
        "fixtures/precompile-bn256mul",
        "fixtures/precompile-bn256pairing",
        "fixtures/precompile-modexp",
    };
    for (runtime_success_dirs) |dir| {
        try runFixtureDifferential(testing.allocator, dir, false, true);
    }

    // Mainnet proxy/protocol contracts with empty storage (and edge fixtures
    // that revert or trap) must still agree bit-for-bit across all 3 tiers on
    // status, gas, output, and state root.
    const parity_dirs = [_][]const u8{
        "fixtures/aave-v3-pool",
        "fixtures/compound-cusdc",
        "fixtures/uniswap-v2-router",
        "fixtures/uniswap-v3-pool-eth-usdc",
    };
    for (parity_dirs) |dir| {
        try runFixtureDifferential(testing.allocator, dir, false, false);
    }
}
