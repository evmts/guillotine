//! Tier 1 built one basic block at a time.
//!
//! A `BlockSchedule` belongs to one code. It records, per block entry PC, how often
//! the code reached that block, and holds the Tier 1 items of the blocks that were
//! reached at least twice:
//!
//! 1. The first visit of a block marks it seen. Tier 0 interprets it.
//! 2. The second visit derives the block's Tier 1 items from its opcodes
//!    (`Dispatch.emitBlock`) and publishes them. Tier 0 interprets the block this one
//!    more time; no effect is replayed.
//! 3. Every later visit runs the published items.
//!
//! Visits count wherever they come from: a loop reaches its blocks again inside one
//! call. A block that is never reached twice is never translated.
//!
//! A block is the unit Tier 1 charges at once (`Iterator.blockInfoIn`). Entry PCs are
//! PC 0, every JUMPDEST that is reached, and the instruction after a JUMPI that was
//! not taken or a gas-observing instruction. Blocks never overlap, so the published
//! blocks of a code are a subset of the blocks of its whole schedule
//! (`Dispatch.initFromCode`), item for item.
//!
//! ## Published blocks and their exits
//!
//! A block is published complete or not at all: its head (`JUMPDEST` or
//! `BLOCK_BEGIN` handler and the block's gas and stack metadata), every instruction
//! and its exits. The instruction items of a published block never change. Only its
//! exits do, each once, from "leave to Tier 0" to "linked":
//!
//! - A block that continues at the next instruction ends with a fall-through stub,
//!   `[leaveFall][pc]`. When the block at `pc` is published next and fits behind it,
//!   that block's head replaces the stub and the two run as in a whole schedule.
//!   Otherwise the first exit that finds the target ready turns the stub into
//!   `[goto][target]`.
//! - A static jump (`PUSH; JUMP`, `PUSH; JUMPI` and the compare fusions) to a block
//!   that is not ready points at a static stub, `[leaveStatic][pc][site]`, in a pool
//!   of its own. The first exit that finds the target ready writes the target's
//!   cursor and block metadata into the jump item, as `resolveStaticJumps` does.
//! - A dynamic JUMP or JUMPI looks its target up in the table of ready blocks, as the
//!   whole schedule looks it up in its jump table. A miss leaves to Tier 0.
//!
//! A linked path therefore counts nothing: the seen bit and the table are read only
//! on an exit that is not linked yet. Leaving is always sound, because Tier 0 can
//! interpret any block at any time; nothing is charged twice, since a block's static
//! gas is charged by whichever tier enters it.
//!
//! ## Ownership
//!
//! One EVM runs one frame at a time, so a schedule has one writer. Frames further up
//! the call stack may be suspended inside a published block (in a CALL): chunks never
//! move, and an exit is rewritten as a whole before any handler runs again. The owner
//! (`Evm.DispatchCache`, or the call arena for code without a hash) keeps the
//! schedule alive while a frame runs it.
const std = @import("std");
const handler_abi = @import("../preprocessor/handler_abi.zig");
const opcode_data = @import("../opcodes/opcode_data.zig");
const baseline = @import("baseline_interpreter.zig");

pub fn BlockSchedule(comptime FrameType: type, comptime BytecodeType: type) type {
    return struct {
        const Self = @This();
        const Dispatch = FrameType.Dispatch;
        pub const Item = Dispatch.Item;
        const Word = FrameType.WordType;
        const Gas = FrameType.GasType;
        const ExitCode = handler_abi.ExitCode;
        const N = handler_abi.Native(FrameType);
        const ItemList = std.ArrayListAligned(Item, null);
        const JumpList = std.ArrayListAligned(Dispatch.UnresolvedJump, null);

        pub const Error = error{ AllocationError, AnalysisInvariant };

        /// One ready block: its entry PC and the cursor of its head. A null cursor
        /// is a block without a head of its own: it was folded into the static
        /// conditional jump before it and is entered only through that jump.
        pub const Bucket = struct {
            pc: u32,
            /// The block starts with a JUMPDEST: only such a block is a jump target.
            jumpdest: bool,
            cursor: ?[*]const Item,
        };
        const empty_pc: u32 = std.math.maxInt(u32);
        const hash_mult: u32 = 0x9E3779B1;

        /// PC a static stub carries for a pushed target no code can hold.
        const invalid_target: u64 = std.math.maxInt(u32);

        /// Items of a fall-through stub and of a block head: one replaces the other.
        const stub_items = 2;
        /// Items of a static stub: handler, target PC, the jump item to patch.
        const static_stub_items = 3;
        const first_chunk_items = 64;
        const max_chunk_items = 2048;
        const stub_chunk_stubs = 16;

        /// Buffers one emission needs. The EVM owns one and lends it to every
        /// schedule, so a schedule retains nothing but its published blocks.
        pub const Scratch = struct {
            allocator: std.mem.Allocator,
            items: ItemList = .empty,
            jumps: JumpList = .empty,

            pub fn init(allocator: std.mem.Allocator) Scratch {
                return .{ .allocator = allocator };
            }

            pub fn deinit(self: *Scratch) void {
                self.items.deinit(self.allocator);
                self.jumps.deinit(self.allocator);
            }
        };

        /// How the handler chain left Tier 1 without ending the frame.
        pub const Exit = struct {
            kind: Kind = .none,
            /// PC at which execution continues.
            pc: u64 = 0,
            /// The stub that left, for `.fall` and `.static`.
            stub: ?[*]const Item = null,

            pub const Kind = enum {
                /// The frame ended; the chain's exit code stands.
                none,
                /// A fall-through stub: `pc` starts a block.
                fall,
                /// A static jump to a block that was not ready: `pc` is not validated.
                static,
                /// A dynamic jump to a block that was not ready: `pc` is not validated.
                dynamic,
            };
        };

        /// The fall-through stub at the very end of the newest chunk, which the
        /// block at `pc` may replace.
        const TipStub = struct {
            pc: usize,
            /// The fall-through metadata item of the static conditional jump the
            /// stub follows, when it follows one.
            fold: ?*Item,
        };

        allocator: std.mem.Allocator,
        code_len: usize,
        /// One bit per code byte, set when the block entered at that PC was visited.
        seen: []u8,
        /// The code's JUMPDESTs, validated lazily and kept for every frame.
        jumpdests: baseline.JumpDests,
        /// Head of the block at PC 0 once it is ready: every call starts there.
        start: ?[*]const Item = null,
        /// Ready blocks by entry PC: open addressing, linear probing, a power of
        /// two of buckets of which at most two thirds are used.
        buckets: []Bucket = &.{},
        shift: u5 = 0,
        ready: u32 = 0,
        /// Every chunk of published blocks. Chunks never move or shrink.
        chunks: std.ArrayListAligned([]Item, null) = .empty,
        /// Items used of the newest chunk.
        tip_len: usize = 0,
        tip_stub: ?TipStub = null,
        /// Chunks of static stubs; `stub_len` items of the newest are used.
        stub_chunks: std.ArrayListAligned([]Item, null) = .empty,
        stub_len: usize = 0,
        /// Set by a handler that leaves Tier 1, taken by the frame's driver at once.
        exit: Exit = .{},
        /// Bytes of code the published blocks cover.
        covered_bytes: usize = 0,
        /// Items the published blocks occupy, dead stubs included.
        published_items: usize = 0,
        /// Bytes of bitmaps, table and chunks the schedule holds.
        retained: usize,

        pub fn init(allocator: std.mem.Allocator, code_len: usize) Error!Self {
            if (code_len >= empty_pc) return error.AnalysisInvariant;
            const bitmap = baseline.JumpDests.bitmapLen(code_len);
            const bits = allocator.alloc(u8, 2 * bitmap) catch return error.AllocationError;
            @memset(bits, 0);
            return .{
                .allocator = allocator,
                .code_len = code_len,
                .seen = bits[0..bitmap],
                .jumpdests = .{ .bits = bits[bitmap..] },
                .retained = bits.len,
            };
        }

        pub fn deinit(self: *Self) void {
            for (self.chunks.items) |chunk| self.allocator.free(chunk);
            self.chunks.deinit(self.allocator);
            for (self.stub_chunks.items) |chunk| self.allocator.free(chunk);
            self.stub_chunks.deinit(self.allocator);
            self.allocator.free(self.buckets);
            const bits: []u8 = self.seen.ptr[0 .. 2 * self.seen.len];
            self.allocator.free(bits);
            self.* = undefined;
        }

        /// Bytes the schedule holds: bitmaps, table, block chunks and stub chunks.
        /// Constant time: the owner reads it whenever a frame ends.
        pub fn byteSize(self: *const Self) usize {
            return self.retained;
        }

        /// Number of block entries visited at least once.
        pub fn seenCount(self: *const Self) usize {
            var total: usize = 0;
            for (self.seen) |byte| total += @popCount(byte);
            return total;
        }

        /// Number of published blocks.
        pub fn readyCount(self: *const Self) usize {
            return self.ready;
        }

        /// True when the block entered at `pc` is published.
        pub fn isReady(self: *const Self, pc: usize) bool {
            return self.find(pc) != null;
        }

        /// Head of the published block entered at `pc`. Null when the block is not
        /// published or has no head of its own.
        pub fn readyHead(self: *const Self, pc: usize) ?[*]const Item {
            const bucket = self.find(pc) orelse return null;
            return bucket.cursor;
        }

        /// Head of the published block that starts with the JUMPDEST at `pc`: the
        /// only blocks a jump may enter. A published block entered by falling
        /// through is not a jump target, whatever PC it starts at.
        pub inline fn readyJumpTarget(self: *const Self, pc: usize) ?[*]const Item {
            const bucket = self.find(pc) orelse return null;
            if (!bucket.jumpdest) return null;
            return bucket.cursor;
        }

        inline fn slot(self: *const Self, key: u32) usize {
            return @intCast((key *% hash_mult) >> self.shift);
        }

        inline fn find(self: *const Self, pc: usize) ?*const Bucket {
            if (self.buckets.len == 0) return null;
            const key: u32 = @intCast(pc);
            const mask = self.buckets.len - 1;
            var index = self.slot(key);
            // Ends at an unused bucket: `reserveBucket` keeps a third of them unused.
            while (true) : (index = (index + 1) & mask) {
                const bucket = &self.buckets[index];
                if (bucket.pc == key) return bucket;
                if (bucket.pc == empty_pc) return null;
            }
        }

        fn insertAssumeCapacity(buckets: []Bucket, shift: u5, entry: Bucket) void {
            const mask = buckets.len - 1;
            var index: usize = @intCast((entry.pc *% hash_mult) >> shift);
            while (buckets[index].pc != empty_pc) index = (index + 1) & mask;
            buckets[index] = entry;
        }

        /// Make room for one more ready block.
        fn reserveBucket(self: *Self) Error!void {
            if ((@as(usize, self.ready) + 1) * 3 <= self.buckets.len * 2) return;
            const capacity = @max(8, self.buckets.len * 2);
            const grown = self.allocator.alloc(Bucket, capacity) catch return error.AllocationError;
            @memset(grown, .{ .pc = empty_pc, .jumpdest = false, .cursor = null });
            const shift: u5 = @intCast(32 - @as(u6, @intCast(@ctz(capacity))));
            for (self.buckets) |bucket| {
                if (bucket.pc != empty_pc) insertAssumeCapacity(grown, shift, bucket);
            }
            self.retained += std.mem.sliceAsBytes(grown).len - std.mem.sliceAsBytes(self.buckets).len;
            self.allocator.free(self.buckets);
            self.buckets = grown;
            self.shift = shift;
        }

        /// Count a visit of the block entered at `pc`, which is below the code
        /// length and starts an instruction. Returns the block's head when it is
        /// ready to run in Tier 1. Null means Tier 0 interprets this visit: it is
        /// the first, or the second (the block was published just now), or the
        /// block has no head of its own.
        pub inline fn visit(self: *Self, scratch: *Scratch, code: []const u8, pc: usize) Error!?[*]const Item {
            const byte = &self.seen[pc >> 3];
            const mask = @as(u8, 1) << @as(u3, @intCast(pc & 7));
            if (byte.* & mask == 0) {
                byte.* |= mask;
                return null;
            }
            return self.revisit(scratch, code, pc);
        }

        /// Publish `pc` immediately (used after OSR promotion from a loop already hot in Tier 0).
        pub inline fn visitEager(self: *Self, scratch: *Scratch, code: []const u8, pc: usize) Error!?[*]const Item {
            const byte = &self.seen[pc >> 3];
            const mask = @as(u8, 1) << @as(u3, @intCast(pc & 7));
            byte.* |= mask;
            return self.revisit(scratch, code, pc);
        }

        fn revisit(self: *Self, scratch: *Scratch, code: []const u8, pc: usize) Error!?[*]const Item {
            if (pc == 0) {
                if (self.start) |head| return head;
            }
            if (self.find(pc)) |bucket| return bucket.cursor;
            return try self.publish(scratch, code, pc);
        }

        /// The newest chunk with room for `count` more items.
        fn reserveItems(self: *Self, count: usize) Error!void {
            if (self.chunks.items.len > 0) {
                const tip = self.chunks.items[self.chunks.items.len - 1];
                if (tip.len - self.tip_len >= count) return;
            }
            const previous = if (self.chunks.items.len > 0) self.chunks.items[self.chunks.items.len - 1].len else 0;
            const size = @max(count, @min(max_chunk_items, @max(first_chunk_items, previous * 2)));
            self.chunks.ensureUnusedCapacity(self.allocator, 1) catch return error.AllocationError;
            const chunk = self.allocator.alloc(Item, size) catch return error.AllocationError;
            self.chunks.appendAssumeCapacity(chunk);
            self.retained += std.mem.sliceAsBytes(chunk).len;
            self.tip_len = 0;
            self.tip_stub = null;
        }

        /// Room for `count` static stubs. A stub chunk starts with a STOP handler
        /// that never runs: builds with instruction hooks read the tag of the item
        /// before a static jump's target (`Jump.takeStaticJump`), and a stub must
        /// not follow block metadata.
        fn reserveStubs(self: *Self, count: usize) Error!void {
            const needed = count * static_stub_items;
            if (needed == 0) return;
            if (self.stub_chunks.items.len > 0) {
                const tip = self.stub_chunks.items[self.stub_chunks.items.len - 1];
                if (tip.len - self.stub_len >= needed) return;
            }
            const size = 1 + @max(needed, stub_chunk_stubs * static_stub_items);
            self.stub_chunks.ensureUnusedCapacity(self.allocator, 1) catch return error.AllocationError;
            const chunk = self.allocator.alloc(Item, size) catch return error.AllocationError;
            chunk[0] = .{ .opcode_handler = FrameType.opcode_handlers[@backingInt(opcode_data.Opcode.STOP)] };
            self.stub_chunks.appendAssumeCapacity(chunk);
            self.retained += std.mem.sliceAsBytes(chunk).len;
            self.stub_len = 1;
        }

        /// Derive the block entered at `pc` from its opcodes and publish it.
        ///
        /// Every step that can fail runs before the first published item is
        /// written, so a failure publishes nothing. Returns the block's head (null
        /// when folded into a preceding static conditional jump).
        fn publish(self: *Self, scratch: *Scratch, code: []const u8, pc: usize) Error!?[*]const Item {
            scratch.items.clearRetainingCapacity();
            scratch.jumps.clearRetainingCapacity();
            const exit = Dispatch.emitBlock(
                BytecodeType,
                scratch.allocator,
                &scratch.items,
                &scratch.jumps,
                code,
                pc,
                &FrameType.opcode_handlers,
                .{ .jump = &jump, .jumpi = &jumpi },
            ) catch |err| return switch (err) {
                error.OutOfMemory => error.AllocationError,
                else => error.AnalysisInvariant,
            };
            // Where the block continues at the next instruction, a stub leaves to
            // Tier 0 there; past the end of the code that instruction is a STOP.
            var next: ?TipStub = null;
            const covered = switch (exit) {
                .closed => closedLength(code, pc),
                .fallthrough => |follow| follow.pc - pc,
            };
            switch (exit) {
                .closed => {},
                .fallthrough => |follow| {
                    scratch.items.ensureUnusedCapacity(scratch.allocator, stub_items) catch return error.AllocationError;
                    if (follow.pc >= code.len) {
                        scratch.items.appendAssumeCapacity(.{ .opcode_handler = FrameType.opcode_handlers[@backingInt(opcode_data.Opcode.STOP)] });
                    } else {
                        scratch.items.appendAssumeCapacity(.{ .opcode_handler = &leaveFall });
                        scratch.items.appendAssumeCapacity(.{ .push_inline = .{ .value = follow.pc } });
                        next = .{ .pc = follow.pc, .fold = null };
                    }
                },
            }

            // The block replaces the fall-through stub that waits for it when the
            // stub is the last thing published and the chunk has room behind it.
            var source: []const Item = scratch.items.items;
            var skipped: usize = 0;
            var fold: ?*Item = null;
            var extend = false;
            if (self.tip_stub) |waiting| {
                const tip = self.chunks.items[self.chunks.items.len - 1];
                if (waiting.pc == pc and tip.len - (self.tip_len - stub_items) >= source.len) {
                    extend = true;
                    // After a static conditional jump a block without a JUMPDEST
                    // needs no head: the jump charges it from its own last item.
                    if (waiting.fold != null and code[pc] != @backingInt(opcode_data.Opcode.JUMPDEST)) {
                        fold = waiting.fold;
                        skipped = stub_items;
                        source = source[stub_items..];
                    }
                }
            }
            if (!extend) try self.reserveItems(source.len);
            try self.reserveStubs(scratch.jumps.items.len);
            try self.reserveBucket();

            // Nothing below fails.
            const tip = self.chunks.items[self.chunks.items.len - 1];
            if (extend) self.tip_len -= stub_items;
            const placed: [*]Item = tip.ptr + self.tip_len;
            if (fold) |slot_item| slot_item.* = scratch.items.items[1];
            @memcpy(placed[0..source.len], source);
            self.tip_len += source.len;
            // The replaced stub was counted when its block was published. A folded
            // block can be shorter than the stub, so add before subtracting.
            self.published_items += source.len;
            if (extend) self.published_items -= stub_items;
            self.covered_bytes += covered;

            const head: ?[*]const Item = if (fold == null) placed else null;
            const starts_with_jumpdest = code[pc] == @backingInt(opcode_data.Opcode.JUMPDEST);
            insertAssumeCapacity(self.buckets, self.shift, .{ .pc = @intCast(pc), .jumpdest = starts_with_jumpdest, .cursor = head });
            self.ready += 1;
            if (pc == 0) self.start = head;

            for (scratch.jumps.items) |unresolved| {
                const site: [*]Item = placed + (unresolved.schedule_index - skipped);
                const target: u64 = if (unresolved.target_pc) |target_pc| target_pc else invalid_target;
                if (target < code.len) {
                    if (self.readyJumpTarget(@intCast(target))) |ready_head| {
                        linkSite(site, ready_head);
                        continue;
                    }
                }
                const stubs = self.stub_chunks.items[self.stub_chunks.items.len - 1];
                const stub: [*]Item = stubs.ptr + self.stub_len;
                stub[0] = .{ .opcode_handler = &leaveStatic };
                stub[1] = .{ .push_inline = .{ .value = target } };
                stub[2] = .{ .jump_static = .{ .dispatch = @ptrCast(site) } };
                self.stub_len += static_stub_items;
                self.published_items += static_stub_items;
                site[0] = .{ .jump_static = .{ .dispatch = @ptrCast(stub) } };
            }

            self.tip_stub = if (next) |stub| .{
                .pc = stub.pc,
                .fold = if (exit.fallthrough.folded) &placed[source.len - stub_items - 1] else null,
            } else null;
            return head;
        }

        /// Bytes of code a block that starts at `pc` and does not fall through
        /// covers: up to and including its last instruction.
        fn closedLength(code: []const u8, pc: usize) usize {
            const Iterator = BytecodeType.Iterator;
            var end = pc;
            if (code[end] == @backingInt(opcode_data.Opcode.JUMPDEST)) end += 1;
            while (end < code.len) {
                const opcode = code[end];
                if (opcode == @backingInt(opcode_data.Opcode.JUMPDEST)) break;
                end = @min(end + Iterator.instructionLen(opcode), code.len);
                if (Iterator.halts_as_invalid[opcode] or Iterator.endsBlockWithoutFallthrough(opcode)) break;
            }
            return end - pc;
        }

        /// Point the static jump whose `jump_static` item is `site` at the block
        /// with `head`: the first instruction after the head and a copy of the
        /// block's metadata, which the jump handler charges itself.
        fn linkSite(site: [*]Item, head: [*]const Item) void {
            site[1] = .{ .jump_dest = head[1].jump_dest };
            site[0] = .{ .jump_static = .{ .dispatch = @ptrCast(head + Dispatch.jumpdest_items) } };
        }

        /// Take the exit a handler recorded, leaving none behind.
        pub inline fn takeExit(self: *Self) ?Exit {
            if (self.exit.kind == .none) return null;
            const taken = self.exit;
            self.exit = .{};
            return taken;
        }

        /// Link the exit `taken` left through to the block with `head`, which is
        /// ready and entered at `taken.pc`. Later runs go there directly.
        pub fn link(self: *Self, taken: Exit, head: [*]const Item) void {
            const stub: [*]Item = @constCast(taken.stub orelse return);
            switch (taken.kind) {
                .none, .dynamic => {},
                .fall => {
                    // When `publish` just extended the tip stub in-place, `stub == head`
                    // and the block head already occupies `stub[0..2]`.
                    if (@as([*]const Item, stub) == head) return;
                    stub[1] = .{ .jump_static = .{ .dispatch = @ptrCast(head) } };
                    stub[0] = .{ .opcode_handler = &goto };
                    // The stub no longer waits for a block to replace it.
                    if (self.tip_stub) |waiting| {
                        if (waiting.pc == taken.pc) self.tip_stub = null;
                    }
                },
                .static => {
                    const site: [*]Item = @constCast(@as([*]const Item, @ptrCast(@alignCast(stub[2].jump_static.dispatch))));
                    linkSite(site, head);
                },
            }
        }

        inline fn of(frame: *FrameType) *Self {
            return @ptrCast(@alignCast(frame.blocks.?));
        }

        inline fn flush(frame: *FrameType, sp: [*]Word, gas: Gas, t0: u64, t1: u64, t2: u64, t3: u64) void {
            handler_abi.spill(Word, &sp[0], handler_abi.fromLimbs(Word, t0, t1, t2, t3));
            frame.stack.stack_ptr = sp;
            frame.gas_remaining = gas;
        }

        /// Fall-through stub: leave to Tier 0 at the PC in `cursor[1]`.
        fn leaveFall(frame: *FrameType, cursor: [*]const Item, sp: [*]Word, gas: Gas, t0: u64, t1: u64, t2: u64, t3: u64) callconv(handler_abi.handler_cc) ExitCode {
            flush(frame, sp, gas, t0, t1, t2, t3);
            of(frame).exit = .{ .kind = .fall, .pc = cursor[1].push_inline.value, .stub = cursor };
            return .stop;
        }

        /// Static stub: leave to Tier 0 at the jump target in `cursor[1]`.
        fn leaveStatic(frame: *FrameType, cursor: [*]const Item, sp: [*]Word, gas: Gas, t0: u64, t1: u64, t2: u64, t3: u64) callconv(handler_abi.handler_cc) ExitCode {
            flush(frame, sp, gas, t0, t1, t2, t3);
            of(frame).exit = .{ .kind = .static, .pc = cursor[1].push_inline.value, .stub = cursor };
            return .stop;
        }

        /// Linked fall-through stub: continue at the head in `cursor[1]`.
        fn goto(frame: *FrameType, cursor: [*]const Item, sp: [*]Word, gas: Gas, t0: u64, t1: u64, t2: u64, t3: u64) callconv(handler_abi.handler_cc) ExitCode {
            const target: [*]const Item = @ptrCast(@alignCast(cursor[1].jump_static.dispatch));
            return @call(handler_abi.tail_mod, target[0].opcode_handler, .{ frame, target, sp, gas, t0, t1, t2, t3 });
        }

        /// Continue a dynamic jump to `dest`: at the target block's head when it
        /// is ready, otherwise in Tier 0, which validates the target.
        inline fn jumpTo(frame: *FrameType, s: N.StackView, gas: Gas, dest: Word) ExitCode {
            const self = of(frame);
            if (dest >= self.code_len) {
                N.flush(frame, s, gas);
                return .invalid_jump;
            }
            const target = self.readyJumpTarget(@intCast(dest)) orelse {
                N.flush(frame, s, gas);
                self.exit = .{ .kind = .dynamic, .pc = @intCast(dest), .stub = null };
                return .stop;
            };
            const tos = handler_abi.toLimbs(Word, s.tos);
            return @call(handler_abi.tail_mod, target[0].opcode_handler, .{ frame, target, s.sp, gas, tos[0], tos[1], tos[2], tos[3] });
        }

        /// JUMP in a published block. Block entry validated its stack input.
        fn jump(frame: *FrameType, cursor: [*]const Item, sp: [*]Word, gas: Gas, t0: u64, t1: u64, t2: u64, t3: u64) callconv(handler_abi.handler_cc) ExitCode {
            _ = cursor;
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            const dest = s.pop_unsafe();
            return jumpTo(frame, s, gas, dest);
        }

        /// JUMPI in a published block. Not taken, it continues at the next item,
        /// the block's fall-through exit.
        fn jumpi(frame: *FrameType, cursor: [*]const Item, sp: [*]Word, gas: Gas, t0: u64, t1: u64, t2: u64, t3: u64) callconv(handler_abi.handler_cc) ExitCode {
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            const dest = s.pop_unsafe();
            const condition = s.pop_unsafe();
            if (condition != 0) return jumpTo(frame, s, gas, dest);
            const next = cursor + 1;
            const tos = handler_abi.toLimbs(Word, s.tos);
            return @call(handler_abi.tail_mod, next[0].opcode_handler, .{ frame, next, s.sp, gas, tos[0], tos[1], tos[2], tos[3] });
        }

        /// What an item of a published block is, for tests that walk blocks.
        pub const ItemKind = enum { leave_fall, leave_static, goto, jump, jumpi, other };

        pub fn kindOf(handler: FrameType.OpcodeHandler) ItemKind {
            if (handler == &leaveFall) return .leave_fall;
            if (handler == &leaveStatic) return .leave_static;
            if (handler == &goto) return .goto;
            if (handler == &jump) return .jump;
            if (handler == &jumpi) return .jumpi;
            return .other;
        }
    };
}
