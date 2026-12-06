//! Bogotá (EIP-8141) native JIT vs interpreter differential test.
//!
//! Kept in its own test binary so `jit-differential-tests` does not stack extra
//! full `Evm` specializations into one LLVM compilation unit.

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");

const testing = std.testing;

test "Bogota EIP-8141 opcodes execute identically under native JIT and interpreter" {
    const allocator = testing.allocator;
    const FrameTxState = evm.frame_tx_state.FrameTxState;
    const TxFrame = evm.frame_tx_state.TxFrame;

    const PlainBogota = evm.Evm(.{ .eips = .{ .hardfork = .BOGOTA } });
    const JitBogota = evm.Evm(.{
        .eips = .{ .hardfork = .BOGOTA },
        .enable_jit = true,
        .tier_policy = .eager,
    });

    // Contract exercising TXPARAMSIZE(0xB1), TXPARAMLOAD(0xB0), TXPARAMCOPY(0xB2),
    // FRAMEDATALOAD(0xB3), FRAMEDATACOPY(0xB4), FRAMEPARAM(0xB5), and APPROVE(0xAA).
    const verify_code = [_]u8{
        // TXPARAMLOAD(param_id=0 -> tx type = 6), store at mem[0]
        0x60, 0x00, 0xB0, 0x60, 0x00, 0x52,
        // TXPARAMSIZE(param_id=0 -> 32), store at mem[32]
        0x60, 0x00, 0xB1, 0x60, 0x20, 0x52,
        // TXPARAMCOPY(param_id=0, dest=64, off=0, size=32)
        0x60, 0x20, 0x60, 0x00, 0x60, 0x40,
        0x60, 0x00, 0xB2,
        // FRAMEDATALOAD(frame_idx=0, off=0), store at mem[96]
        0x60, 0x00, 0x60,
        0x00, 0xB3, 0x60, 0x60, 0x52,
        // FRAMEDATACOPY(frame_idx=0, dest=128, off=0, size=4)
        0x60,
        0x04, 0x60, 0x00, 0x60, 0x80, 0x60,
        0x00, 0xB4,
        // FRAMEPARAM(frame_idx=0, field_id=0), store at mem[160]
        0x60, 0x00, 0x60, 0x00,
        0xB5, 0x60, 0xA0, 0x52,
        // APPROVE(offset=0, length=192, scope=0): stack top = offset, second = length, third = scope
        0x60, 0x00,
        0x60, 0xC0, 0x60, 0x00, 0xAA,
    };

    const tx_sender = primitives.Address.fromU256(0x77);
    const block_info = evm.BlockInfo{
        .chain_id = 1,
        .number = 1000,
        .timestamp = 1_700_000_000,
        .difficulty = 0,
        .gas_limit = 30_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 7,
        .prev_randao = @as([32]u8, @splat(0x11)),
    };
    const context = evm.TransactionContext{
        .gas_limit = 30_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };

    var db_p = evm.Database.init(allocator);
    defer db_p.deinit();
    var db_j = evm.Database.init(allocator);
    defer db_j.deinit();
    for ([_]*evm.Database{ &db_p, &db_j }) |db| {
        const h = try db.set_code(&verify_code);
        try db.set_account(tx_sender.bytes, .{ .balance = 1 << 60, .nonce = 1, .code_hash = h, .storage_root = @as([32]u8, @splat(0)) });
    }

    var vm_p = try PlainBogota.init(allocator, &db_p, block_info, context, 0, tx_sender);
    defer vm_p.deinit();
    var vm_j = try JitBogota.init(allocator, &db_j, block_info, context, 0, tx_sender);
    defer vm_j.deinit();

    const frame_data = [_]u8{ 0xDE, 0xAD, 0xBE, 0xEF };
    const frames = [_]TxFrame{.{
        .mode = .verify,
        .target = tx_sender,
        .gas_limit = 100_000,
        .data = &frame_data,
    }};

    // 1. Inside an active EIP-8141 FrameTxState (VERIFY frame via ENTRY_POINT_ADDRESS):
    //    JIT must execute natively and match interpreter bit-for-bit.
    const entry_point = evm.frame_tx_state.ENTRY_POINT_ADDRESS;
    var ftx_p = FrameTxState{ .sender = tx_sender, .frames = &frames, .current_frame_index = 0 };
    var ftx_j = FrameTxState{ .sender = tx_sender, .frames = &frames, .current_frame_index = 0 };
    vm_p.frame_tx = &ftx_p;
    vm_j.frame_tx = &ftx_j;
    var rp = vm_p.runInnerWithRoots(.{ .staticcall = .{ .caller = entry_point, .to = tx_sender, .input = &frame_data, .gas = 100_000 } });
    defer if (rp.trace) |*t| t.deinit();
    var rj = vm_j.runInnerWithRoots(.{ .staticcall = .{ .caller = entry_point, .to = tx_sender, .input = &frame_data, .gas = 100_000 } });
    defer if (rj.trace) |*t| t.deinit();

    try testing.expect(rp.success);
    try testing.expectEqual(rp.success, rj.success);
    try testing.expectEqual(rp.gas_left, rj.gas_left);
    try testing.expectEqualSlices(u8, rp.output, rj.output);
    try testing.expectEqual(@as(usize, 192), rj.output.len);
    // Verify concrete EIP-8141 output words: tx_type=6, param_size=32, copied tx_type=6, frame_data=0xDEADBEEF, mode=1 (verify).
    try testing.expectEqual(@as(u256, 6), std.mem.readInt(u256, rj.output[0..32], .big));
    try testing.expectEqual(@as(u256, 32), std.mem.readInt(u256, rj.output[32..64], .big));
    try testing.expectEqual(@as(u256, 6), std.mem.readInt(u256, rj.output[64..96], .big));
    try testing.expectEqualSlices(u8, &frame_data, rj.output[96..100]);
    try testing.expectEqualSlices(u8, &frame_data, rj.output[128..132]);
    try testing.expectEqual(@as(u256, 1), std.mem.readInt(u256, rj.output[160..192], .big));
    try testing.expectEqual(ftx_p.execution_approved, ftx_j.execution_approved);
    try testing.expect(ftx_j.execution_approved);
    try testing.expect(ftx_j.approved_in_current_frame);
    if (JitBogota.JitBridge.supported) {
        try testing.expect(vm_j.jit_bridge.stats.native_frames >= 1);
    }

    // 2. Outside a FrameTx (frame_tx == null): both must halt with InvalidOpcode (gas_left == 0).
    vm_p.frame_tx = null;
    vm_j.frame_tx = null;
    var rp2 = vm_p.runInnerWithRoots(.{ .staticcall = .{ .caller = entry_point, .to = tx_sender, .input = &.{}, .gas = 100_000 } });
    defer if (rp2.trace) |*t| t.deinit();
    var rj2 = vm_j.runInnerWithRoots(.{ .staticcall = .{ .caller = entry_point, .to = tx_sender, .input = &.{}, .gas = 100_000 } });
    defer if (rj2.trace) |*t| t.deinit();
    try testing.expect(!rp2.success);
    try testing.expectEqual(rp2.success, rj2.success);
    try testing.expectEqual(rp2.gas_left, rj2.gas_left);
    try testing.expectEqual(@as(u64, 0), rj2.gas_left);
}
