//! EIP-8141 Frame Transaction Opcode Handlers (Bogotá / Hegotá).
//!
//! Implements:
//! - `0xAA` APPROVE       (stack 3 -> 0): offset, length, scope
//! - `0xB0` TXPARAMLOAD   (stack 1 -> 1): param_id -> value
//! - `0xB1` TXPARAMSIZE   (stack 1 -> 1): param_id -> size
//! - `0xB2` TXPARAMCOPY   (stack 4 -> 0): param_id, dest_offset, offset, size
//! - `0xB3` FRAMEDATALOAD (stack 2 -> 1): frame_idx, offset -> word
//! - `0xB4` FRAMEDATACOPY (stack 4 -> 0): frame_idx, dest_offset, offset, size
//! - `0xB5` FRAMEPARAM    (stack 2 -> 1): frame_idx, field_id -> value
//!
//! All 7 opcodes halt with `Error.InvalidOpcode` when executed outside an active
//! EIP-8141 Type 0x06 frame transaction (`evm.frame_tx == null`), maintaining
//! strict lockstep parity with `MinimalFrame`.

const std = @import("std");
const GasConstants = @import("voltaire").GasConstants;
const dispatch_opcode_data = @import("../preprocessor/dispatch_opcode_data.zig");

pub fn Handlers(FrameType: type) type {
    return struct {
        pub const Error = FrameType.Error;
        pub const Dispatch = FrameType.Dispatch;
        pub const WordType = FrameType.WordType;

        fn memoryEnd(offset: WordType, size: WordType) ?u32 {
            if (size == 0) return 0;
            const limit: u64 = @min(FrameType.Memory.MEMORY_LIMIT, std.math.maxInt(u32));
            if (offset > limit or size > limit) return null;
            const end: u64 = @as(u64, @intCast(offset)) + @as(u64, @intCast(size));
            if (end > limit) return null;
            return @intCast(end);
        }

        fn readWordFromSlice(slice: []const u8, offset_word: WordType) WordType {
            var buf: [32]u8 = @splat(0);
            if (offset_word < slice.len) {
                const off: usize = @intCast(offset_word);
                const avail = @min(@as(usize, 32), slice.len - off);
                @memcpy(buf[0..avail], slice[off .. off + avail]);
            }
            return @truncate(std.mem.readInt(u256, &buf, .big));
        }

        fn copySliceToMemory(
            self: *FrameType,
            comptime opcode: Dispatch.UnifiedOpcode,
            dest_offset: WordType,
            src_offset: WordType,
            size_word: WordType,
            src: []const u8,
        ) Error!void {
            if (size_word == 0) return;
            const end = memoryEnd(dest_offset, size_word) orelse {
                self.afterComplete(opcode);
                return Error.OutOfGas;
            };
            const size: usize = @intCast(size_word);
            const dest: usize = @intCast(dest_offset);
            const words = (size + 31) / 32;
            const copy_gas = @as(u64, words) * GasConstants.CopyGas;
            const mem_gas = self.memory.get_expansion_cost(end);
            if (!self.chargeDynamicGas(copy_gas +| mem_gas)) {
                self.afterComplete(opcode);
                return Error.OutOfGas;
            }
            self.memory.ensure_capacity(self.getEvm().getCallArenaAllocator(), end) catch {
                self.afterComplete(opcode);
                return Error.AllocationError;
            };
            const base: usize = self.memory.checkpoint;
            const bytes = self.memory.get_buffer_ref().items;
            const start = std.math.add(usize, base, dest) catch {
                self.afterComplete(opcode);
                return Error.OutOfBounds;
            };
            const stop = std.math.add(usize, start, size) catch {
                self.afterComplete(opcode);
                return Error.OutOfBounds;
            };
            if (stop > bytes.len) {
                self.afterComplete(opcode);
                return Error.OutOfBounds;
            }
            const dst = bytes[start..stop];
            const copied = if (src_offset < src.len) blk: {
                const off: usize = @intCast(src_offset);
                const copy_len = @min(size, src.len - off);
                @memmove(dst[0..copy_len], src[off .. off + copy_len]);
                break :blk copy_len;
            } else 0;
            @memset(dst[copied..], 0);
        }

        /// APPROVE (0xAA): stack [offset, length, scope] -> [] (terminates VERIFY frame)
        pub fn approve(self: *FrameType, cursor: [*]const Dispatch.Item) Error![*]const Dispatch.Item {
            self.beforeInstruction(.APPROVE, cursor);
            self.validateOpcodeHandler(.APPROVE, cursor);

            const offset = self.stack.pop_unsafe();
            const length = self.stack.pop_unsafe();
            const scope_word = self.stack.pop_unsafe();

            const evm = self.getEvm();
            const frame_tx = evm.frame_tx orelse {
                self.afterComplete(.APPROVE);
                return Error.InvalidOpcode;
            };
            if (scope_word > 2) {
                self.afterComplete(.APPROVE);
                return Error.InvalidOpcode;
            }
            const scope: u8 = @intCast(scope_word);

            // Charge memory expansion for return slice before mutating approval flags.
            if (length > 0) {
                const end = memoryEnd(offset, length) orelse {
                    self.afterComplete(.APPROVE);
                    return Error.OutOfGas;
                };
                const mem_gas = self.memory.get_expansion_cost(end);
                if (!self.chargeDynamicGas(mem_gas)) {
                    self.afterComplete(.APPROVE);
                    return Error.OutOfGas;
                }
                self.memory.ensure_capacity(evm.getCallArenaAllocator(), end) catch {
                    self.afterComplete(.APPROVE);
                    return Error.AllocationError;
                };
                const slice = self.memory.get_slice(@intCast(offset), @intCast(length)) catch {
                    self.afterComplete(.APPROVE);
                    return Error.OutOfBounds;
                };
                self.output_data = slice;
            } else {
                self.output_data = &.{};
            }

            // `evm.depth` counts active frames starting at 1 for the root frame of the call.
            const call_depth: u32 = evm.depth -| 1;
            frame_tx.applyApprove(scope, self.contract_address, call_depth) catch {
                self.afterComplete(.APPROVE);
                return Error.InvalidOpcode;
            };

            self.afterComplete(.APPROVE);
            return Error.Stop;
        }

        /// TXPARAMLOAD (0xB0): stack [param_id] -> [value]
        pub fn txparamload(self: *FrameType, cursor: [*]const Dispatch.Item) Error![*]const Dispatch.Item {
            self.beforeInstruction(.TXPARAMLOAD, cursor);
            self.validateOpcodeHandler(.TXPARAMLOAD, cursor);

            const param_id = self.stack.pop_unsafe();
            const evm = self.getEvm();
            const ftx = evm.frame_tx orelse {
                self.afterComplete(.TXPARAMLOAD);
                return Error.InvalidOpcode;
            };
            self.stack.push_unsafe(@truncate(ftx.readTxParam(param_id)));

            const op_data = dispatch_opcode_data.getOpData(.TXPARAMLOAD, Dispatch, Dispatch.Item, cursor);
            self.afterInstruction(.TXPARAMLOAD, op_data.next_handler, op_data.next_cursor.cursor);
            return op_data.next_cursor.cursor;
        }

        /// TXPARAMSIZE (0xB1): stack [param_id] -> [size]
        pub fn txparamsize(self: *FrameType, cursor: [*]const Dispatch.Item) Error![*]const Dispatch.Item {
            self.beforeInstruction(.TXPARAMSIZE, cursor);
            self.validateOpcodeHandler(.TXPARAMSIZE, cursor);

            const param_id = self.stack.pop_unsafe();
            const evm = self.getEvm();
            const ftx = evm.frame_tx orelse {
                self.afterComplete(.TXPARAMSIZE);
                return Error.InvalidOpcode;
            };
            self.stack.push_unsafe(@truncate(ftx.readTxParamSize(param_id)));

            const op_data = dispatch_opcode_data.getOpData(.TXPARAMSIZE, Dispatch, Dispatch.Item, cursor);
            self.afterInstruction(.TXPARAMSIZE, op_data.next_handler, op_data.next_cursor.cursor);
            return op_data.next_cursor.cursor;
        }

        /// TXPARAMCOPY (0xB2): stack [param_id, dest_offset, offset, size] -> []
        pub fn txparamcopy(self: *FrameType, cursor: [*]const Dispatch.Item) Error![*]const Dispatch.Item {
            self.beforeInstruction(.TXPARAMCOPY, cursor);
            self.validateOpcodeHandler(.TXPARAMCOPY, cursor);

            const param_id = self.stack.pop_unsafe();
            const dest_offset = self.stack.pop_unsafe();
            const offset = self.stack.pop_unsafe();
            const size_word = self.stack.pop_unsafe();

            const evm = self.getEvm();
            const ftx = evm.frame_tx orelse {
                self.afterComplete(.TXPARAMCOPY);
                return Error.InvalidOpcode;
            };
            var param_buf: [32]u8 = @splat(0);
            const src: []const u8 = if (ftx.readTxParamSize(param_id) == 0)
                &.{}
            else blk: {
                std.mem.writeInt(u256, &param_buf, ftx.readTxParam(param_id), .big);
                break :blk &param_buf;
            };

            try copySliceToMemory(self, .TXPARAMCOPY, dest_offset, offset, size_word, src);

            const op_data = dispatch_opcode_data.getOpData(.TXPARAMCOPY, Dispatch, Dispatch.Item, cursor);
            self.afterInstruction(.TXPARAMCOPY, op_data.next_handler, op_data.next_cursor.cursor);
            return op_data.next_cursor.cursor;
        }

        /// FRAMEDATALOAD (0xB3): stack [frame_idx, offset] -> [word]
        pub fn framedataload(self: *FrameType, cursor: [*]const Dispatch.Item) Error![*]const Dispatch.Item {
            self.beforeInstruction(.FRAMEDATALOAD, cursor);
            self.validateOpcodeHandler(.FRAMEDATALOAD, cursor);

            const frame_idx_word = self.stack.pop_unsafe();
            const offset_word = self.stack.pop_unsafe();
            const evm = self.getEvm();
            const ftx = evm.frame_tx orelse {
                self.afterComplete(.FRAMEDATALOAD);
                return Error.InvalidOpcode;
            };
            const data: []const u8 = if (frame_idx_word <= std.math.maxInt(usize))
                ftx.readFrameData(@intCast(frame_idx_word))
            else
                &.{};
            self.stack.push_unsafe(readWordFromSlice(data, offset_word));

            const op_data = dispatch_opcode_data.getOpData(.FRAMEDATALOAD, Dispatch, Dispatch.Item, cursor);
            self.afterInstruction(.FRAMEDATALOAD, op_data.next_handler, op_data.next_cursor.cursor);
            return op_data.next_cursor.cursor;
        }

        /// FRAMEDATACOPY (0xB4): stack [frame_idx, dest_offset, offset, size] -> []
        pub fn framedatacopy(self: *FrameType, cursor: [*]const Dispatch.Item) Error![*]const Dispatch.Item {
            self.beforeInstruction(.FRAMEDATACOPY, cursor);
            self.validateOpcodeHandler(.FRAMEDATACOPY, cursor);

            const frame_idx_word = self.stack.pop_unsafe();
            const dest_offset = self.stack.pop_unsafe();
            const offset = self.stack.pop_unsafe();
            const size_word = self.stack.pop_unsafe();

            const evm = self.getEvm();
            const ftx = evm.frame_tx orelse {
                self.afterComplete(.FRAMEDATACOPY);
                return Error.InvalidOpcode;
            };
            const data: []const u8 = if (frame_idx_word <= std.math.maxInt(usize))
                ftx.readFrameData(@intCast(frame_idx_word))
            else
                &.{};

            try copySliceToMemory(self, .FRAMEDATACOPY, dest_offset, offset, size_word, data);

            const op_data = dispatch_opcode_data.getOpData(.FRAMEDATACOPY, Dispatch, Dispatch.Item, cursor);
            self.afterInstruction(.FRAMEDATACOPY, op_data.next_handler, op_data.next_cursor.cursor);
            return op_data.next_cursor.cursor;
        }

        /// FRAMEPARAM (0xB5): stack [frame_idx, field_id] -> [value]
        pub fn frameparam(self: *FrameType, cursor: [*]const Dispatch.Item) Error![*]const Dispatch.Item {
            self.beforeInstruction(.FRAMEPARAM, cursor);
            self.validateOpcodeHandler(.FRAMEPARAM, cursor);

            const frame_idx_word = self.stack.pop_unsafe();
            const field_id = self.stack.pop_unsafe();
            const evm = self.getEvm();
            const ftx = evm.frame_tx orelse {
                self.afterComplete(.FRAMEPARAM);
                return Error.InvalidOpcode;
            };
            const val: u256 = if (frame_idx_word <= std.math.maxInt(usize))
                ftx.readFrameParam(@intCast(frame_idx_word), field_id)
            else
                0;
            self.stack.push_unsafe(@truncate(val));

            const op_data = dispatch_opcode_data.getOpData(.FRAMEPARAM, Dispatch, Dispatch.Item, cursor);
            self.afterInstruction(.FRAMEPARAM, op_data.next_handler, op_data.next_cursor.cursor);
            return op_data.next_cursor.cursor;
        }
    };
}

test "handlers_frame: memoryEnd bounds & overflow and readWordFromSlice zero-padding" {
    const FrameType = @import("../evm.zig").Evm(.{}).Frame;
    const H = Handlers(FrameType);
    const testing = std.testing;

    // size == 0 always returns 0 regardless of huge offset.
    try testing.expectEqual(@as(?u32, 0), H.memoryEnd(std.math.maxInt(u256), 0));
    try testing.expectEqual(@as(?u32, 64), H.memoryEnd(32, 32));
    // Exceeding MEMORY_LIMIT or overflowing u64 returns null.
    const limit: u256 = @min(FrameType.Memory.MEMORY_LIMIT, std.math.maxInt(u32));
    try testing.expectEqual(@as(?u32, @intCast(limit)), H.memoryEnd(limit - 1, 1));
    try testing.expectEqual(@as(?u32, null), H.memoryEnd(limit, 1));
    try testing.expectEqual(@as(?u32, null), H.memoryEnd(std.math.maxInt(u256), 1));
    try testing.expectEqual(@as(?u32, null), H.memoryEnd(0, limit + 1));

    // readWordFromSlice: exact, partial tail zero-padded, and out-of-bounds.
    const payload = [_]u8{ 0xde, 0xad, 0xbe, 0xef };
    try testing.expectEqual(@as(u256, 0xdeadbeef) << (28 * 8), H.readWordFromSlice(&payload, 0));
    try testing.expectEqual(@as(u256, 0xbeef) << (30 * 8), H.readWordFromSlice(&payload, 2));
    try testing.expectEqual(@as(u256, 0), H.readWordFromSlice(&payload, 4));
    try testing.expectEqual(@as(u256, 0), H.readWordFromSlice(&payload, std.math.maxInt(u256)));
}
