//! Acceptance tests for the compiled GPU contract tier: token-like storage/log/return execution,
//! selector specialization & automatic upgrade, multi-contract compiled units, guarded fallback
//! via GE_ST_RETRY_JIT, suspension/resume, depth-2 pipelining, and adaptive hot-contract tiering.
const std = @import("std");
const gpu = @import("gpu");
const h = @import("acceptance_host.zig");
const types = gpu.types;
const testing = std.testing;

const alice = h.alice;
const bob = h.bob;
const carol = h.carol;
const cell = h.cell;
const door_a = h.door_a;
const door_b = h.door_b;
const factory = h.factory;
const address = h.address;
const number = h.number;
const cell_code = h.cell_code;
const factory_code = h.factory_code;
const door = h.door;
const undo = h.undo;
const word = h.word;
const person = h.person;
const contract = h.contract;
const call = h.call;
const madeAddress = h.madeAddress;

const token_addr = address(0x50);
const dual_addr = address(0x51);

/// Standalone 2-selector dispatcher without external calls:
///   0x11111111 -> slot[0] += 1; return slot[0]
///   0x22222222 -> slot[0] += 10; return slot[0]
///   otherwise  -> revert(0, 0)
const dual_selector_code = [_]u8{
    0x60, 0x04, 0x36, 0x10, 0x60, 0x3f, 0x57, // 0x00..0x06: calldatasize < 4 -> 0x3f
    0x5f, 0x35, 0x60, 0xe0, 0x1c, 0x80, // 0x07..0x0c: sel = calldata[0..4]; dup1
    0x63, 0x11, 0x11, 0x11, 0x11, 0x14, 0x60, 0x22, 0x57, // 0x0d..0x15: sel == 0x11111111 -> 0x22
    0x63, 0x22, 0x22, 0x22, 0x22, 0x14, 0x60, 0x2f, 0x57, // 0x16..0x1e: sel == 0x22222222 -> 0x2f
    0x60, 0x3f, 0x56, // 0x1f..0x21: jump 0x3f
    0x5b, 0x50, 0x5f, 0x54, 0x60, 0x01, 0x01, 0x80, 0x5f, 0x55, 0x60, 0x38, 0x56, // 0x22..0x2e: += 1 -> 0x38
    0x5b, 0x5f, 0x54, 0x60, 0x0a, 0x01, 0x80, 0x5f, 0x55, // 0x2f..0x37: += 10
    0x5b, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3, // 0x38..0x3e: return 32B
    0x5b, 0x5f, 0x5f, 0xfd, // 0x3f..0x42: revert
};

/// Mini ERC-20 transfer(address,uint256) (selector 0xa9059cbb) using keccak256(addr, 0) slots,
/// SLOAD/SSTORE, LOG3(topic0=0xddf252ad, caller, to, data=amount), and 32-byte RETURN(1).
const token_transfer_code = [_]u8{
    0x60, 0x44, 0x36, 0x10, 0x60, 0x56, 0x57, // 0x00..0x06: calldatasize < 68 -> 0x56
    0x5f, 0x35, 0x60, 0xe0, 0x1c, // 0x07..0x0b: sel = calldata[0..4]
    0x63, 0xa9, 0x05, 0x9c, 0xbb, 0x14, 0x15, 0x60, 0x56, 0x57, // 0x0c..0x15: sel != 0xa9059cbb -> 0x56
    0x33, 0x5f, 0x52, 0x5f, 0x60, 0x20, 0x52, 0x60, 0x40, 0x5f, 0x20, // 0x16..0x20: k_from = keccak256(caller, 0)
    0x80, 0x54, 0x60, 0x24, 0x35, 0x80, 0x82, 0x10, 0x60, 0x56, 0x57, // 0x21..0x2b: bal_from < amt -> 0x56
    0x80, 0x82, 0x03, 0x83, 0x55, // 0x2c..0x30: sstore(k_from, bal_from - amt)
    0x60, 0x04, 0x35, 0x80, 0x5f, 0x52, 0x60, 0x40, 0x5f, 0x20, // 0x31..0x3a: k_to = keccak256(to, 0)
    0x80, 0x54, 0x83, 0x01, 0x90, 0x55, // 0x3b..0x40: sstore(k_to, bal_to + amt)
    0x81, 0x5f, 0x52, 0x33, 0x63, 0xdd, 0xf2, 0x52, 0xad, 0x60, 0x20, 0x5f, 0xa3, // 0x41..0x4d: LOG3
    0x60, 0x01, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3, // 0x4e..0x55: return 1
    0x5b, 0x5f, 0x5f, 0xfd, // 0x56..0x59: revert
};

comptime {
    std.debug.assert(dual_selector_code[0x22] == 0x5b);
    std.debug.assert(dual_selector_code[0x2f] == 0x5b);
    std.debug.assert(dual_selector_code[0x38] == 0x5b);
    std.debug.assert(dual_selector_code[0x3f] == 0x5b);
    std.debug.assert(token_transfer_code[0x56] == 0x5b);
}

fn mappingSlot(addr: types.Address) u256 {
    var input: [64]u8 = @splat(0);
    @memcpy(input[12..32], &addr);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(&input, &digest, .{});
    return std.mem.readInt(u256, &digest, .big);
}

fn encodeTransfer(to: types.Address, amount: u256) [68]u8 {
    var out: [68]u8 = @splat(0);
    out[0..4].* = .{ 0xa9, 0x05, 0x9c, 0xbb };
    @memcpy(out[16..36], &to);
    std.mem.writeInt(u256, out[36..68], amount, .big);
    return out;
}

fn newCompiledEngine(classes: ?[gpu.engine.lanes.count]gpu.engine.lanes.Class) !gpu.engine.Engine {
    var opts: gpu.engine.Options = .{
        .accounts = 512,
        .slots = 512,
        .max_txs = 256,
        .data_bytes = 1 << 16,
        .tier = .compiled,
    };
    if (classes) |c| opts.classes = c;
    return .init(testing.allocator, opts);
}

fn findSlot(accounts: []const types.Account, addr: types.Address, key: u256) u256 {
    for (accounts) |acct| {
        if (!std.mem.eql(u8, &acct.address, &addr)) continue;
        for (acct.storage) |slot| if (slot.key == key) return slot.value;
    }
    return 0;
}

test "compiled tier executes token transfers with keccak slots, logs, 32-byte return, revert and conflicts" {
    var engine = try newCompiledEngine(null);
    defer engine.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var token = contract(token_addr, &token_transfer_code);
    const init_slots = [_]types.Slot{
        .{ .key = mappingSlot(alice), .value = 1000 },
        .{ .key = mappingSlot(bob), .value = 500 },
    };
    token.storage = &init_slots;
    const pre = [_]types.Account{ person(alice), person(bob), person(carol), token };
    try engine.load(&pre);

    // Parallel transfers plus an insufficient-balance revert.
    const d0 = encodeTransfer(carol, 250);
    const d1 = encodeTransfer(address(0x60), 100);
    const d2 = encodeTransfer(alice, 999); // carol has 250 after tx0, so 999 reverts
    const outcome1 = try engine.execute(try engine.encode(&.{
        call(alice, 0, token_addr, 0, &d0),
        call(bob, 0, token_addr, 0, &d1),
        call(carol, 0, token_addr, 0, &d2),
    }), h.block);
    try testing.expect(outcome1 == .committed);
    try testing.expectEqual(@as(u32, 3), outcome1.committed.compiled);
    try testing.expectEqual(@as(u32, 0), outcome1.committed.interpreted);

    const r1 = try engine.receipts(arena.allocator(), outcome1);
    try testing.expectEqual(types.Status.success, r1[0].status);
    try testing.expectEqual(@as(usize, 32), r1[0].output.len);
    try testing.expectEqual(@as(u256, 1), std.mem.readInt(u256, r1[0].output[0..32], .big));
    try testing.expectEqual(@as(usize, 1), r1[0].logs.len);
    try testing.expectEqual(@as(usize, 3), r1[0].logs[0].topics.len);
    try testing.expectEqual(@as(u256, 0xddf252ad), r1[0].logs[0].topics[0]);
    try testing.expectEqual(number(alice), r1[0].logs[0].topics[1]);
    try testing.expectEqual(number(carol), r1[0].logs[0].topics[2]);
    try testing.expectEqual(@as(u256, 250), std.mem.readInt(u256, r1[0].logs[0].data[0..32], .big));

    try testing.expectEqual(types.Status.success, r1[1].status);
    try testing.expectEqual(types.Status.revert, r1[2].status);
    try testing.expectEqual(@as(usize, 0), r1[2].logs.len);

    // Conflicting transfers to the same recipient must merge and preserve exact totals.
    const c0 = encodeTransfer(carol, 100);
    const c1 = encodeTransfer(carol, 50);
    const outcome2 = try engine.execute(try engine.encode(&.{
        call(alice, 1, token_addr, 0, &c0),
        call(bob, 1, token_addr, 0, &c1),
    }), h.block);
    try testing.expect(outcome2 == .committed);
    try testing.expectEqual(@as(u32, 2), outcome2.committed.compiled);
    try testing.expect(outcome2.committed.conflicts > 0);

    const post = try engine.dump(arena.allocator());
    try testing.expectEqual(@as(u256, 650), findSlot(post, token_addr, mappingSlot(alice)));
    try testing.expectEqual(@as(u256, 350), findSlot(post, token_addr, mappingSlot(bob)));
    try testing.expectEqual(@as(u256, 400), findSlot(post, token_addr, mappingSlot(carol)));
    try testing.expectEqual(@as(u256, 100), findSlot(post, token_addr, mappingSlot(address(0x60))));
}

test "compiled tier upgrades selector-filtered standalone contract when a new selector arrives" {
    var engine = try newCompiledEngine(null);
    defer engine.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const pre = [_]types.Account{ person(alice), person(bob), contract(dual_addr, &dual_selector_code) };
    try engine.load(&pre);

    const sel1 = [_]u8{ 0x11, 0x11, 0x11, 0x11 };
    const sel2 = [_]u8{ 0x22, 0x22, 0x22, 0x22 };

    // Batch 1: only selector 1 -> compiled selector-filtered unit.
    const out1 = try engine.execute(try engine.encode(&.{
        call(alice, 0, dual_addr, 0, &sel1),
        call(alice, 1, dual_addr, 0, &sel1),
    }), h.block);
    try testing.expect(out1 == .committed);
    try testing.expectEqual(@as(u32, 2), out1.committed.compiled);
    try testing.expectEqual(@as(u32, 0), out1.committed.interpreted);
    const r1 = try engine.receipts(arena.allocator(), out1);
    try testing.expectEqual(@as(u256, 2), std.mem.readInt(u256, r1[1].output[0..32], .big));

    // Batch 2: unseen selector 2 -> j_cold falls back cleanly to interpreter and registers new selector.
    const out2 = try engine.execute(try engine.encode(&.{
        call(bob, 0, dual_addr, 0, &sel2),
    }), h.block);
    try testing.expect(out2 == .committed);
    try testing.expectEqual(@as(u32, 0), out2.committed.compiled);
    try testing.expectEqual(@as(u32, 1), out2.committed.interpreted);
    const r2 = try engine.receipts(arena.allocator(), out2);
    try testing.expectEqual(@as(u256, 12), std.mem.readInt(u256, r2[0].output[0..32], .big));

    // Batch 3: manager upgrades the contract to full compilation -> both selectors run compiled.
    const out3 = try engine.execute(try engine.encode(&.{
        call(alice, 2, dual_addr, 0, &sel1),
        call(bob, 1, dual_addr, 0, &sel2),
    }), h.block);
    try testing.expect(out3 == .committed);
    try testing.expectEqual(@as(u32, 2), out3.committed.compiled);
    try testing.expectEqual(@as(u32, 0), out3.committed.interpreted);
    const post = try engine.dump(arena.allocator());
    try testing.expectEqual(@as(u256, 23), findSlot(post, dual_addr, 0));
}

test "compiled tier runs multi-contract CALL chains in one unit and rolls back inner reverts" {
    var engine = try newCompiledEngine(null);
    defer engine.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var one = contract(cell, cell_code);
    one.storage = &.{.{ .key = 0, .value = 5 }};
    const pre = [_]types.Account{
        person(alice),                person(bob),                  person(carol), one,
        contract(door_a, door(cell)), contract(door_b, undo(cell)),
    };
    try engine.load(&pre);

    const w7 = word(7);
    const w9 = word(9);
    const out = try engine.execute(try engine.encode(&.{
        call(bob, 0, door_b, 0, &w9), // inner call writes 9 then reverts
        call(alice, 0, door_a, 0, &w7), // writes 7
    }), h.block);
    try testing.expect(out == .committed);
    try testing.expectEqual(@as(u32, 2), out.committed.compiled);
    try testing.expectEqual(@as(u32, 0), out.committed.interpreted);
    const receipts = try engine.receipts(arena.allocator(), out);
    try testing.expectEqual(types.Status.revert, receipts[0].status);
    try testing.expectEqual(types.Status.success, receipts[1].status);
    const post = try engine.dump(arena.allocator());
    try testing.expectEqual(@as(u256, 7), findSlot(post, cell, 0));
}

test "compiled tier falls back cleanly on CREATE2 and counts retries as interpreted" {
    var engine = try newCompiledEngine(null);
    defer engine.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const made = madeAddress();
    const pre = [_]types.Account{ person(alice), contract(factory, factory_code) };
    try engine.load(&pre);

    const w1 = word(1);
    const out = try engine.execute(try engine.encode(&.{
        call(alice, 0, factory, 0, &w1),
    }), h.block);
    try testing.expect(out == .committed);
    try testing.expectEqual(@as(u32, 0), out.committed.compiled);
    try testing.expectEqual(@as(u32, 1), out.committed.interpreted);
    const receipts = try engine.receipts(arena.allocator(), out);
    try testing.expectEqual(types.Status.success, receipts[0].status);
    try testing.expectEqual(number(made), std.mem.readInt(u256, receipts[0].output[0..32], .big));
}

test "compiled tier suspends/resumes multi-tx groups and pipelines at depth 2" {
    var classes = gpu.engine.lanes.default;
    classes[0].lanes = 32;
    classes[0].budget = 140; // forces j_suspend after 2 transactions in the same-sender group
    var engine = try newCompiledEngine(classes);
    defer engine.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const pre = [_]types.Account{ person(alice), person(bob), contract(dual_addr, &dual_selector_code) };
    try engine.load(&pre);

    const sel1 = [_]u8{ 0x11, 0x11, 0x11, 0x11 };
    var b1_txs: [6]types.Transaction = undefined;
    for (&b1_txs, 0..) |*tx, i| tx.* = call(alice, i, dual_addr, 0, &sel1);
    const b2_txs = [_]types.Transaction{
        call(bob, 0, dual_addr, 0, &sel1),
        call(bob, 1, dual_addr, 0, &sel1),
    };

    const enc1 = try engine.encode(&b1_txs);
    const enc2 = try engine.encode(&b2_txs);
    try engine.submit(enc1, h.block);
    try engine.submit(enc2, h.block);
    const out1 = try engine.finish();
    try testing.expect(out1 == .committed);
    try testing.expectEqual(@as(u32, 6), out1.committed.compiled);
    try testing.expect(out1.committed.launches > 1);
    const out2 = try engine.finish();
    try testing.expect(out2 == .committed);
    try testing.expectEqual(@as(u32, 2), out2.committed.compiled);

    const post = try engine.dump(arena.allocator());
    try testing.expectEqual(@as(u256, 8), findSlot(post, dual_addr, 0));
}

test "adaptive interpreter tier stays cold on tiny batches and compiles hot contracts" {
    var engine: gpu.engine.Engine = try .init(testing.allocator, .{
        .accounts = 512,
        .slots = 512,
        .max_txs = 256,
        .data_bytes = 1 << 16,
        .tier = .interpreter,
    });
    defer engine.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var pre: [129]types.Account = undefined;
    for (0..128) |i| {
        var sender: types.Address = @splat(0xb0);
        sender[19] = @intCast(i);
        pre[i] = person(sender);
    }
    pre[128] = contract(dual_addr, &dual_selector_code);
    try engine.load(&pre);

    const sel1 = [_]u8{ 0x11, 0x11, 0x11, 0x11 };
    // Cold batch (2 calls < threshold): remains on interpreter with zero compile cost.
    const cold_out = try engine.execute(try engine.encode(&.{
        call(pre[0].address, 0, dual_addr, 0, &sel1),
        call(pre[0].address, 1, dual_addr, 0, &sel1),
    }), h.block);
    try testing.expect(cold_out == .committed);
    try testing.expectEqual(@as(u32, 0), cold_out.committed.compiled);
    try testing.expectEqual(@as(u32, 2), cold_out.committed.interpreted);

    // Hot batch (128 calls): adaptively compiles and runs on the compiled tier.
    var hot_txs: [128]types.Transaction = undefined;
    for (&hot_txs, 0..) |*tx, i| {
        const nonce: u64 = if (i == 0) 2 else 0;
        tx.* = call(pre[i].address, nonce, dual_addr, 0, &sel1);
    }
    const hot_out = try engine.execute(try engine.encode(&hot_txs), h.block);
    try testing.expect(hot_out == .committed);
    try testing.expectEqual(@as(u32, 128), hot_out.committed.compiled);
    try testing.expectEqual(@as(u32, 0), hot_out.committed.interpreted);
    const post = try engine.dump(arena.allocator());
    try testing.expectEqual(@as(u256, 130), findSlot(post, dual_addr, 0));

    // Differential callers can request the interpreter even for a hot contract.
    var strict: gpu.engine.Engine = try .init(testing.allocator, .{
        .accounts = 512,
        .slots = 512,
        .max_txs = 256,
        .data_bytes = 1 << 16,
        .promote_hot_contracts = false,
    });
    defer strict.deinit();
    try strict.load(&pre);
    hot_txs[0].nonce = 0;
    const interp = try strict.execute(try strict.encode(&hot_txs), h.block);
    try testing.expect(interp == .committed);
    try testing.expectEqual(@as(u32, 0), interp.committed.compiled);
    try testing.expectEqual(@as(u32, 128), interp.committed.interpreted);
    try testing.expectEqual(@as(u256, 128), findSlot(try strict.dump(arena.allocator()), dual_addr, 0));

    // The same hot calls must execute immediately through the interpreter
    // when the candidate unit exceeds the automatic compilation limit.
    var large: [8193]u8 = @splat(0);
    @memcpy(large[0..dual_selector_code.len], &dual_selector_code);
    pre[128] = contract(dual_addr, &large);
    try engine.load(&pre);
    const skipped = try engine.execute(try engine.encode(&hot_txs), h.block);
    try testing.expect(skipped == .committed);
    try testing.expectEqual(@as(u32, 0), skipped.committed.compiled);
    try testing.expectEqual(@as(u32, 128), skipped.committed.interpreted);
    try testing.expectEqual(@as(u256, 128), findSlot(try engine.dump(arena.allocator()), dual_addr, 0));
}

const asm_code = @import("acceptance_asm.zig").code;

/// Calls `first` then `second`, carrying the first call's status across the second call,
/// and returns `second_ok (32B) || first_ok (32B)`.
fn twoCallsCode(comptime first: types.Address, comptime second: types.Address) []const u8 {
    return comptime asm_code(
        "0 0 0 0 0" ++ h.lit(first) ++ "gas call " ++
            "0 0 0 0 0" ++ h.lit(second) ++ "gas call " ++
            "0 mstore 32 mstore 64 0 return",
    );
}

/// Calls `target` `calldataload(0)` times in a loop, carrying the loop counter across each
/// external CALL, and returns the count of successful calls.
fn loopCallCode(comptime target: types.Address) []const u8 {
    return comptime asm_code(
        "0 loop: dup1 0 calldataload eq @done jumpi " ++
            "0 0 0 0 0" ++ h.lit(target) ++ "gas call " ++
            "0 sload add 0 sstore " ++
            "1 add @loop jump " ++
            "done: pop 0 sload 0 mstore 32 0 return",
    );
}

test "compiled tier preserves live values across sequential calls and calls inside loops" {
    var engine = try newCompiledEngine(null);
    defer engine.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const seq_addr = address(0x52);
    const loop_addr = address(0x53);
    const ok_target = comptime address(0x54);
    const rev_target = comptime address(0x55);
    const pre = [_]types.Account{
        person(alice),
        person(bob),
        contract(ok_target, comptime asm_code("stop")),
        contract(rev_target, comptime asm_code("0 0 revert")),
        contract(seq_addr, comptime twoCallsCode(ok_target, rev_target)),
        contract(loop_addr, comptime loopCallCode(ok_target)),
    };
    try engine.load(&pre);

    const w4 = word(4);
    const out = try engine.execute(try engine.encode(&.{
        call(alice, 0, seq_addr, 0, &w4),
        call(bob, 0, loop_addr, 0, &w4),
    }), h.block);
    try testing.expect(out == .committed);
    try testing.expectEqual(@as(u32, 2), out.committed.compiled);
    try testing.expectEqual(@as(u32, 0), out.committed.interpreted);

    const receipts = try engine.receipts(arena.allocator(), out);
    // Sequential calls: word 0 = second_ok (0), word 1 = first_ok (1).
    try testing.expectEqual(types.Status.success, receipts[0].status);
    try testing.expectEqual(@as(usize, 64), receipts[0].output.len);
    try testing.expectEqual(@as(u256, 0), std.mem.readInt(u256, receipts[0].output[0..32], .big));
    try testing.expectEqual(@as(u256, 1), std.mem.readInt(u256, receipts[0].output[32..64], .big));

    // Loop with CALL inside: executes exactly 4 iterations without OOG and returns 4.
    try testing.expectEqual(types.Status.success, receipts[1].status);
    try testing.expectEqual(@as(usize, 32), receipts[1].output.len);
    try testing.expectEqual(@as(u256, 4), std.mem.readInt(u256, receipts[1].output[0..32], .big));
    const post = try engine.dump(arena.allocator());
    try testing.expectEqual(@as(u256, 4), findSlot(post, loop_addr, 0));
}

test "reuse runs resident calldata against new state and consumes only finished handles" {
    var engine = try h.newEngine();
    defer engine.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var input = word(number(bob));
    var pre = [_]types.Account{ person(alice), person(bob), contract(h.reader, h.reader_code) };
    try engine.load(&pre);
    var batch = try engine.encode(&.{call(alice, 0, h.reader, 0, &input)});
    try testing.expectError(error.StaleBatch, engine.reuse(batch));
    input = word(number(carol));
    var random = std.Random.DefaultPrng.init(55831);
    for (0..12) |_| {
        pre[1].balance = random.random().int(u128);
        try engine.load(&pre);
        const old = batch;
        try engine.submit(old, h.block);
        try testing.expectError(error.StaleBatch, engine.reuse(old));
        const result = try engine.finish();
        const receipts = try engine.receipts(arena.allocator(), result);
        try testing.expectEqualSlices(u8, &word(pre[1].balance), receipts[0].output);
        batch = try engine.reuse(old);
        try testing.expectError(error.StaleBatch, engine.reuse(old));
        try testing.expectError(error.StaleBatch, engine.view(result));
    }
    try engine.load(&pre);
    _ = try engine.execute(batch, h.block);
    _ = try engine.map(1, 64, 0);
    try testing.expectError(error.StaleBatch, engine.reuse(batch));
}

test "uniform calls promote at the exact threshold and reload with the correct selector" {
    var engine = try gpu.engine.Engine.init(testing.allocator, .{
        .accounts = 512,
        .slots = 128,
        .max_txs = 256,
        .data_bytes = 1 << 16,
        .tier = .interpreter,
        .profile = true,
    });
    defer engine.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var pre: [129]types.Account = undefined;
    var txs_sel1: [128]types.Transaction = undefined;
    var txs_sel2: [128]types.Transaction = undefined;
    const sel1 = [_]u8{ 0x11, 0x11, 0x11, 0x11 };
    const sel2 = [_]u8{ 0x22, 0x22, 0x22, 0x22 };
    for (0..128) |i| {
        const sender = address(@intCast(0x70 + i));
        pre[i] = person(sender);
        txs_sel1[i] = call(sender, 0, dual_addr, 0, &sel1);
        txs_sel2[i] = call(sender, 0, dual_addr, 0, &sel2);
    }
    pre[128] = contract(dual_addr, &dual_selector_code);

    // Both loads must count 128 calls even though the selector is read once.
    for (0..2) |_| {
        try engine.load(&pre);
        const out = try engine.execute(try engine.encode(&txs_sel1), h.block);
        try testing.expect(out == .committed);
        try testing.expectEqual(@as(u32, 128), out.committed.compiled);
        try testing.expectEqual(@as(u32, 0), out.committed.interpreted);
        try testing.expect(out.committed.exec_ns > 0 and out.committed.gpu_ns >= out.committed.exec_ns);
        try testing.expectEqual(@as(u256, 128), findSlot(try engine.dump(arena.allocator()), dual_addr, 0));
    }

    // Changing the selector on reload must still select the second branch.
    try engine.load(&pre);
    const out2 = try engine.execute(try engine.encode(&txs_sel2), h.block);
    try testing.expect(out2 == .committed);
    try testing.expectEqual(@as(u32, 128), out2.committed.compiled);
    try testing.expectEqual(@as(u32, 0), out2.committed.interpreted);
    try testing.expectEqual(@as(u256, 1280), findSlot(try engine.dump(arena.allocator()), dual_addr, 0));
}

test "resident inputs reject a foreign engine and recheck the current block after refusal" {
    const options: gpu.engine.Options = .{ .fork = .cancun, .blocking_wait = true, .accounts = 8, .slots = 8, .max_txs = 1, .data_bytes = 0 };
    var a = try gpu.engine.Engine.init(testing.allocator, options);
    defer a.deinit();
    var b = try gpu.engine.Engine.init(testing.allocator, options);
    defer b.deinit();
    const pre = [_]types.Account{person(alice)};
    try a.load(&pre);
    try b.load(&pre);
    var tx = call(alice, 0, bob, 1, &.{});
    tx.gas_limit = 1 << 32;
    const batch = try a.encode(&.{tx});
    const other = try b.encode(&.{tx});
    try testing.expectError(error.StaleBatch, b.submit(batch, h.block));
    const high: types.Block = .{ .gas_limit = 1 << 33 };
    const refused = try a.execute(batch, high);
    try testing.expect(refused == .refused);
    try testing.expectEqual(@as(u32, @backingInt(gpu.batch.Reason.gas_limit)), refused.refused.detail);
    _ = try b.execute(other, high);
    try testing.expectError(error.StaleBatch, b.reuse(batch));
    const replay = try a.execute(try a.reuse(batch), h.block);
    const fresh = try b.execute(try b.encode(&.{tx}), h.block);
    try testing.expect(replay == .committed and fresh == .committed);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try testing.expectEqualDeep(try b.receipts(alloc, fresh), try a.receipts(alloc, replay));
    try testing.expectEqualDeep(try b.dump(alloc), try a.dump(alloc));
}

test "checkedView preserves borrowed receipts, split fallback and batch lifetimes" {
    var engine = try h.newEngine();
    defer engine.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // Increment slot 0, emit LOG1(7, value), and return the value; calldata selects REVERT.
    const code = [_]u8{
        0x5f, 0x54, 0x60, 0x01, 0x01, 0x80, 0x5f, 0x55, 0x5f, 0x52,
        0x60, 0x07, 0x60, 0x20, 0x5f, 0xa1, 0x36, 0x60, 0x18, 0x57,
        0x60, 0x20, 0x5f, 0xf3, 0x5b, 0x60, 0x20, 0x5f, 0xfd,
    };
    const pre = [_]types.Account{
        person(alice), person(bob), person(carol), contract(cell, &code), contract(h.reader, h.reader_code),
    };
    for ([_]bool{ false, true }) |split| {
        _ = arena.reset(.retain_capacity);
        try engine.load(&pre);
        const input = word(number(if (split) h.miner else bob));
        const batch = try engine.encode(&.{
            call(alice, 0, cell, 0, &.{}),
            call(bob, 0, h.reader, 0, &input),
            call(carol, 0, cell, 0, &.{1}),
        });
        const outcome = try engine.execute(batch, h.block);
        try testing.expect(outcome == .committed);
        try testing.expectEqual(split, outcome.committed.parts > 1);
        const before = try engine.dump(arena.allocator());
        const raw = try engine.view(outcome);
        const borrowed = try engine.checkedView(outcome);
        const decoded = try engine.receipts(arena.allocator(), outcome);
        inline for (.{ "receipts", "logs", "out" }) |field| {
            try testing.expect(@field(raw, field).ptr == @field(borrowed, field).ptr);
            try testing.expectEqual(@field(raw, field).len, @field(borrowed, field).len);
        }
        for (borrowed.receipts, decoded, 0..) |receipt, copied, i| {
            try testing.expectEqual(@backingInt(copied.status), receipt.status);
            try testing.expectEqual(copied.gas_used, receipt.gas_used);
            try testing.expectEqual(copied.gas_refund, receipt.gas_refund);
            try testing.expectEqual(copied.logs.len, receipt.log_count);
            var it = try borrowed.logIterator(i);
            for (copied.logs) |expected| {
                const event = (try it.next()).?;
                try testing.expectEqual(expected.address, event.address);
                try testing.expectEqual(expected.topics.len, event.topics.len);
                for (expected.topics, event.topics) |a, b| try testing.expectEqual(a, b);
                try testing.expectEqualSlices(u8, expected.data, event.data);
            }
            try testing.expect(try it.next() == null);
            const bytes = std.mem.sliceAsBytes(borrowed.out);
            try testing.expectEqualSlices(u8, copied.output, bytes[receipt.out_off * 4 ..][0..receipt.out_len]);
        }
        try testing.expectEqual(types.Status.success, decoded[0].status);
        try testing.expectEqual(types.Status.revert, decoded[2].status);
        try testing.expectEqualSlices(u8, &word(1), decoded[0].output);
        try testing.expectEqualSlices(u8, &word(2), decoded[2].output);
        try testing.expectEqual(@as(usize, 1), decoded[0].logs.len);
        try testing.expectEqualSlices(u256, &.{7}, decoded[0].logs[0].topics);
        try testing.expectEqualSlices(u8, &word(1), decoded[0].logs[0].data);
        try testing.expectEqual(@as(usize, 0), decoded[2].logs.len);
        try testing.expectEqual(@as(u256, 1), findSlot(before, cell, 0));
        try testing.expectEqualDeep(before, try engine.dump(arena.allocator()));

        const flight = engine.core.flights[outcome.committed.flight].?;
        const parts = flight.parts.slice(gpu.engine.kernels.FeePart);
        const saved = parts[0];
        parts[0].bytes += 1;
        if (split) {
            _ = try engine.checkedView(outcome);
            _ = try engine.receipts(arena.allocator(), outcome);
        } else {
            try testing.expectError(error.CorruptReceipt, engine.checkedView(outcome));
            try testing.expectError(error.CorruptReceipt, engine.receipts(arena.allocator(), outcome));
        }
        parts[0].corrupt = 1;
        _ = try engine.checkedView(outcome);
        _ = try engine.receipts(arena.allocator(), outcome);
        parts[0] = saved;
        const receipts = flight.receipts.slice(gpu.abi.Receipt);
        const status = receipts[1].status;
        receipts[1].status = 0;
        _ = try engine.view(outcome);
        try testing.expectError(error.CorruptReceipt, engine.checkedView(outcome));
        try testing.expectError(error.CorruptReceipt, engine.receipts(arena.allocator(), outcome));
        receipts[1].status = status;
        _ = try engine.reuse(batch);
        try testing.expectError(error.StaleBatch, engine.checkedView(outcome));
        try testing.expectError(error.StaleBatch, engine.view(outcome));
        try testing.expectError(error.StaleBatch, engine.receipts(arena.allocator(), outcome));
    }
    const before = try engine.dump(arena.allocator());
    var invalid = call(alice, 1, cell, 0, &.{});
    invalid.kind = .blob;
    const refused = try engine.execute(try engine.encode(&.{invalid}), h.block);
    try testing.expect(refused == .refused);
    try testing.expectError(error.BatchRefused, engine.checkedView(refused));
    try testing.expectError(error.BatchRefused, engine.view(refused));
    try testing.expectError(error.BatchRefused, engine.receipts(arena.allocator(), refused));
    try testing.expectEqualDeep(before, try engine.dump(arena.allocator()));
    const empty = try engine.execute(try engine.encode(&.{}), h.block);
    try testing.expectEqual(@as(usize, 0), (try engine.checkedView(empty)).receipts.len);
}
