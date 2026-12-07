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
//!   whole schedule looks it up in its jump table. A miss leaves to Tier 0. The
//!   table entry of a target is rarely in the cache when the jump needs it, so a
//!   PUSH of a JUMPDEST's PC (the return address of an internal call) uses a fused
//!   PUSH+prefetch handler (`prefetchTarget`) that prefetches the entry and executes
//!   the PUSH in one dispatch step: on the 1,000-block mainnet replay each dynamic
//!   JUMP otherwise waited about 100 cycles for that one load.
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
const invariant = @import("../internal/invariant.zig");
const fusion_trace = @import("../internal/fusion_trace.zig");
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
        /// `jump_pc` equals `pc` iff the block starts with a JUMPDEST and has a
        /// non-null head cursor; otherwise `empty_pc`. That lets dynamic JUMP/JUMPI
        /// validate and dispatch in one 32-bit compare on probe 0.
        pub const Bucket = struct {
            pc: u32,
            jump_pc: u32,
            cursor: ?[*]const Item,
        };
        const empty_pc: u32 = std.math.maxInt(u32);
        const hash_mult: u32 = 0x9E3779B1;

        /// PC a static stub carries for a pushed target no code can hold.
        const invalid_target: u64 = std.math.maxInt(u32);

        /// Intrusive header stored at the start of every block or stub chunk so
        /// schedules need no separate chunk-pointer `ArrayList` allocations.
        const ChunkHeader = struct {
            next: ?*ChunkHeader,
            cap: u32,
        };
        const header_items: usize = (@sizeOf(ChunkHeader) + @sizeOf(Item) - 1) / @sizeOf(Item);

        comptime {
            if (@alignOf(Item) < @alignOf(ChunkHeader)) @compileError("Item alignment < ChunkHeader");
        }

        /// Items of a fall-through stub and of a block head: one replaces the other.
        const stub_items = 2;
        /// Items of a static stub: handler, target PC, the jump item to patch.
        const static_stub_items = 3;
        /// Total chunk sizes (`48 -> 96 -> 192 -> 384 -> 512` items = `384 B .. 4 KiB`)
        /// match exact `SlabPool` size-class bins with minimal tail slack.
        const first_chunk_total = 48;
        const max_chunk_total = 512;
        /// `header_items(2) + STOP(1) + 3*3 = 12` items (`96 B`, exact `SlabPool` bin).
        const stub_chunk_stubs = 3;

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

        /// Ready blocks by entry PC: open addressing, linear probing, a power of
        /// two of buckets at <= 50% load. Kept at the top of the struct (cache line 0)
        /// alongside `code_len` and `shift` for dynamic JUMP/JUMPI 1-probe dispatch.
        buckets: []Bucket = &.{},
        code_len: usize,
        shift: u5 = 0,
        ready: u32 = 0,
        /// Head of the block at PC 0 once it is ready: every call starts there.
        start: ?[*]const Item = null,
        allocator: std.mem.Allocator,
        /// One bit per code byte, set when the block entered at that PC was visited.
        /// Allocated lazily on first Tier 1 `visit` so Tier 0 cached-JumpDests calls
        /// pay for only a single bitmap.
        seen: []u8 = &.{},
        /// The code's JUMPDESTs, validated lazily and kept for every frame.
        jumpdests: baseline.JumpDests,
        /// Intrusive list of published block chunks (newest at head). Chunks never move.
        chunks_head: ?*ChunkHeader = null,
        /// Items used of the newest block chunk.
        tip_len: u32 = 0,
        tip_stub: ?TipStub = null,
        /// Intrusive list of static stub chunks (newest at head); `stub_len` items used.
        stub_head: ?*ChunkHeader = null,
        stub_len: u32 = 0,
        /// Freelist of static stubs reclaimed once `link(.static)` patches their site.
        free_stub: ?[*]Item = null,
        free_stub_count: u32 = 0,
        /// Set by a handler that leaves Tier 1, taken by the frame's driver at once.
        exit: Exit = .{},
        /// Bytes of code the published blocks cover.
        covered_bytes: usize = 0,
        /// Items the published blocks occupy, dead stubs included.
        published_items: usize = 0,
        /// Bytes of bitmaps, table and chunks the schedule holds.
        retained: usize,
        /// Calls `admitTier0Call` kept in pure Tier 0 so far.
        tier0_calls: u8 = 0,

        /// Calls of a cached code that run in pure Tier 0, sharing the schedule's
        /// JUMPDEST bitmap, before a call may visit and publish blocks. Deriving a
        /// block costs about as much as interpreting it twenty times, so code a
        /// transaction calls a few times is cheaper left unpublished; a loop that
        /// repeats inside one call still promotes at once. Zero where the EVM's
        /// dispatch cache already defers Tier 1 itself (`tier1_admit_calls` there).
        pub const tier0_admit_calls: u8 = if (@hasDecl(FrameType.Evm, "DispatchCache") and
            FrameType.Evm.DispatchCache.max_entries >= 1024) 0 else 8;

        pub fn init(allocator: std.mem.Allocator, code_len: usize) Error!Self {
            if (code_len >= empty_pc) return error.AnalysisInvariant;
            const bitmap = baseline.JumpDests.bitmapLen(code_len);
            const jd_bits = allocator.alloc(u8, bitmap) catch return error.AllocationError;
            @memset(jd_bits, 0);
            return .{
                .allocator = allocator,
                .code_len = code_len,
                .jumpdests = .{ .bits = jd_bits },
                .retained = jd_bits.len,
            };
        }

        inline fn chunkItems(header: *ChunkHeader) [*]Item {
            return @as([*]Item, @ptrCast(@alignCast(header))) + header_items;
        }

        inline fn chunkTotalItems(header: *const ChunkHeader) usize {
            return header_items + @as(usize, header.cap);
        }

        fn freeChunkList(self: *Self, head: ?*ChunkHeader) void {
            var cur = head;
            while (cur) |header| {
                const next = header.next;
                const raw: [*]Item = @ptrCast(@alignCast(header));
                self.allocator.free(raw[0..chunkTotalItems(header)]);
                cur = next;
            }
        }

        pub fn deinit(self: *Self) void {
            self.freeChunkList(self.chunks_head);
            self.freeChunkList(self.stub_head);
            self.allocator.free(self.buckets);
            if (self.seen.len != 0) self.allocator.free(self.seen);
            self.allocator.free(self.jumpdests.bits);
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
            if (bucket.jump_pc == empty_pc) return null;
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
            // Ends at an unused bucket: `reserveBucket` keeps half of them unused.
            while (true) : (index = (index + 1) & mask) {
                const bucket = &self.buckets[index];
                if (bucket.pc == key) return bucket;
                if (bucket.pc == empty_pc) return null;
            }
        }

        fn insertAssumeCapacity(buckets: []Bucket, shift: u5, entry: Bucket) void {
            const mask = buckets.len - 1;
            var index: usize = @intCast((entry.pc *% hash_mult) >> shift);
            var placing = entry;
            // Prioritize JUMPDEST blocks for their home slot by pushing any
            // non-JUMPDEST block occupying it forward along the probe chain.
            if (placing.jump_pc != empty_pc and buckets[index].pc != empty_pc and buckets[index].jump_pc == empty_pc) {
                const displaced = buckets[index];
                buckets[index] = placing;
                placing = displaced;
                index = (index + 1) & mask;
            }
            while (buckets[index].pc != empty_pc) index = (index + 1) & mask;
            buckets[index] = placing;
        }

        /// Make room for one more ready block at <= 50% load factor.
        fn reserveBucket(self: *Self) Error!void {
            if ((@as(usize, self.ready) + 1) * 2 <= self.buckets.len) return;
            const initial: usize = 16;
            const doubled = std.math.mul(usize, self.buckets.len, 2) catch return error.AllocationError;
            const capacity = @max(initial, doubled);
            if (capacity > (@as(usize, 1) << 31)) return error.AllocationError;
            const grown = self.allocator.alloc(Bucket, capacity) catch return error.AllocationError;
            @memset(grown, .{ .pc = empty_pc, .jump_pc = empty_pc, .cursor = null });
            const shift: u5 = @intCast(32 - @as(u6, @intCast(@ctz(capacity))));
            // Insert JUMPDEST blocks first so they claim their home slots cleanly.
            for (self.buckets) |bucket| {
                if (bucket.pc != empty_pc and bucket.jump_pc != empty_pc) insertAssumeCapacity(grown, shift, bucket);
            }
            for (self.buckets) |bucket| {
                if (bucket.pc != empty_pc and bucket.jump_pc == empty_pc) insertAssumeCapacity(grown, shift, bucket);
            }
            self.retained += std.mem.sliceAsBytes(grown).len - std.mem.sliceAsBytes(self.buckets).len;
            self.allocator.free(self.buckets);
            self.buckets = grown;
            self.shift = shift;
        }

        noinline fn ensureSeen(self: *Self) Error!void {
            const bitmap = baseline.JumpDests.bitmapLen(self.code_len);
            const bits = self.allocator.alloc(u8, bitmap) catch return error.AllocationError;
            @memset(bits, 0);
            self.seen = bits;
            self.retained += bits.len;
        }

        /// Count a visit of the block entered at `pc`, which is below the code
        /// length and starts an instruction. Returns the block's head when it is
        /// ready to run in Tier 1. Null means Tier 0 interprets this visit: it is
        /// the first, or the second (the block was published just now), or the
        /// block has no head of its own.
        pub inline fn visit(self: *Self, scratch: *Scratch, code: []const u8, pc: usize) Error!?[*]const Item {
            if (self.seen.len == 0) try self.ensureSeen();
            const byte = &self.seen[pc >> 3];
            const mask = @as(u8, 1) << @as(u3, @intCast(pc & 7));
            if (byte.* & mask == 0) {
                byte.* |= mask;
                return null;
            }
            return self.revisit(scratch, code, pc);
        }

        /// True when this call of the code should stay in pure Tier 0: nothing is
        /// published yet and fewer than `tier0_admit_calls` calls have. Counts the call.
        pub inline fn admitTier0Call(self: *Self) bool {
            if (self.ready != 0 or self.tier0_calls >= tier0_admit_calls) return false;
            self.tier0_calls += 1;
            return true;
        }

        /// Record the first visit of the block entered at `pc` for a caller that
        /// interprets it in Tier 0 without `visit`. True when this visit is the
        /// block's first, so the block is not published and Tier 0 runs it. False
        /// when the block was visited before, or the visit bitmap is not allocated
        /// yet: `visit` then decides.
        pub inline fn noteFirstVisit(self: *Self, pc: usize) bool {
            if (self.seen.len == 0) return false;
            const byte = &self.seen[pc >> 3];
            const mask = @as(u8, 1) << @as(u3, @intCast(pc & 7));
            if (byte.* & mask != 0) return false;
            byte.* |= mask;
            return true;
        }

        /// Publish `pc` immediately (used after OSR promotion from a loop already hot in Tier 0).
        pub inline fn visitEager(self: *Self, scratch: *Scratch, code: []const u8, pc: usize) Error!?[*]const Item {
            if (self.seen.len == 0) try self.ensureSeen();
            const byte = &self.seen[pc >> 3];
            const mask = @as(u8, 1) << @as(u3, @intCast(pc & 7));
            byte.* |= mask;
            return self.revisit(scratch, code, pc);
        }

        fn revisit(self: *Self, scratch: *Scratch, code: []const u8, pc: usize) Error!?[*]const Item {
            invariant.assert(code.len == self.code_len, "BlockSchedule.revisit: code length mismatch");
            invariant.assert(pc < code.len, "BlockSchedule.revisit: pc out of bytecode bounds");
            if (pc == 0) {
                if (self.start) |head| return head;
            }
            if (self.find(pc)) |bucket| return bucket.cursor;
            return try self.publish(scratch, code, pc);
        }

        /// The newest chunk with room for `count` more items.
        fn reserveItems(self: *Self, count: usize) Error!void {
            if (self.chunks_head) |tip| {
                invariant.assert(self.tip_len <= tip.cap, "BlockSchedule.reserveItems: tip_len exceeds chunk length");
                if (tip.cap - self.tip_len >= count) return;
            }
            const prev_total: usize = if (self.chunks_head) |tip| chunkTotalItems(tip) else 0;
            const need_total = std.math.add(usize, header_items, count) catch return error.AllocationError;
            const target_total = @max(need_total, @min(max_chunk_total, @max(first_chunk_total, prev_total * 2)));
            const cap = target_total - header_items;
            if (cap > std.math.maxInt(u32)) return error.AllocationError;
            const raw = self.allocator.alloc(Item, target_total) catch return error.AllocationError;
            const header: *ChunkHeader = @ptrCast(@alignCast(raw.ptr));
            header.* = .{ .next = self.chunks_head, .cap = @intCast(cap) };
            self.chunks_head = header;
            self.retained += std.mem.sliceAsBytes(raw).len;
            self.tip_len = 0;
            self.tip_stub = null;
        }

        /// Room for `count` static stubs, preferring recycled stubs before allocating.
        /// A stub chunk starts with a STOP handler that never runs: builds with
        /// instruction hooks read the tag of the item before a static jump's target
        /// (`Jump.takeStaticJump`), and a stub must not follow block metadata.
        fn reserveStubs(self: *Self, count: usize) Error!void {
            if (count <= self.free_stub_count) return;
            const extra = count - self.free_stub_count;
            const needed = extra * static_stub_items;
            if (self.stub_head) |tip| {
                invariant.assert(self.stub_len <= tip.cap, "BlockSchedule.reserveStubs: stub_len exceeds chunk length");
                if (tip.cap - self.stub_len >= needed) return;
            }
            const body_items = 1 + @max(needed, stub_chunk_stubs * static_stub_items);
            const total = std.math.add(usize, header_items, body_items) catch return error.AllocationError;
            if (body_items > std.math.maxInt(u32)) return error.AllocationError;
            const raw = self.allocator.alloc(Item, total) catch return error.AllocationError;
            const header: *ChunkHeader = @ptrCast(@alignCast(raw.ptr));
            header.* = .{ .next = self.stub_head, .cap = @intCast(body_items) };
            raw[header_items] = .{ .opcode_handler = FrameType.opcode_handlers[@backingInt(opcode_data.Opcode.STOP)] };
            self.stub_head = header;
            self.retained += std.mem.sliceAsBytes(raw).len;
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
                .{ .jump = &jump, .jumpi = &jumpi, .prefetch_target = prefetch_target_handlers },
            ) catch |err| return switch (err) {
                error.OutOfMemory => error.AllocationError,
                else => error.AnalysisInvariant,
            };
            // Where the block continues at the next instruction, a stub leaves to
            // Tier 0 there; past the end of the code that instruction is a STOP.
            var next: ?TipStub = null;
            const covered = switch (exit) {
                .closed => |end_pc| end_pc - pc,
                .fallthrough => |follow| follow.pc - pc,
            };
            if (comptime FrameType.config.fusion_trace) {
                const counter = fusion_trace.recordBlockPublish(code, @intCast(pc), @intCast(pc + covered));
                scratch.items.ensureUnusedCapacity(scratch.allocator, 2) catch return error.AllocationError;
                const old_len = scratch.items.items.len;
                scratch.items.items.len = old_len + 2;
                std.mem.copyBackwards(Item, scratch.items.items[4 .. old_len + 2], scratch.items.items[2..old_len]);
                scratch.items.items[2] = .{ .opcode_handler = &traceBlockEnter };
                scratch.items.items[3] = .{ .push_inline = .{ .value = @intFromPtr(counter) } };
                for (scratch.jumps.items) |*unresolved| unresolved.schedule_index += 2;
            }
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
                const tip = self.chunks_head.?;
                if (waiting.pc == pc and tip.cap - (self.tip_len - stub_items) >= source.len) {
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
            var unresolved_stubs: usize = 0;
            for (scratch.jumps.items) |unresolved| {
                const target: u64 = if (unresolved.target_pc) |target_pc| target_pc else invalid_target;
                if (target < code.len and self.readyJumpTarget(@intCast(target)) != null) continue;
                unresolved_stubs += 1;
            }
            if (!extend) try self.reserveItems(source.len);
            try self.reserveStubs(unresolved_stubs);
            try self.reserveBucket();

            // Nothing below fails.
            const tip = self.chunks_head.?;
            if (extend) self.tip_len -= stub_items;
            const placed: [*]Item = chunkItems(tip) + self.tip_len;
            if (fold) |slot_item| slot_item.* = scratch.items.items[1];
            @memcpy(placed[0..source.len], source);
            self.tip_len += @intCast(source.len);
            // The replaced stub was counted when its block was published. A folded
            // block can be shorter than the stub, so add before subtracting.
            self.published_items += source.len;
            if (extend) self.published_items -= stub_items;
            self.covered_bytes += covered;

            const head: ?[*]const Item = if (fold == null) placed else null;
            const starts_with_jumpdest = code[pc] == @backingInt(opcode_data.Opcode.JUMPDEST);
            const jump_pc: u32 = if (starts_with_jumpdest and head != null) @intCast(pc) else empty_pc;
            insertAssumeCapacity(self.buckets, self.shift, .{ .pc = @intCast(pc), .jump_pc = jump_pc, .cursor = head });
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
                const stub: [*]Item = if (self.free_stub) |recycled| blk: {
                    self.free_stub = @ptrFromInt(@as(usize, @intCast(recycled[1].push_inline.value)));
                    self.free_stub_count -= 1;
                    break :blk recycled;
                } else blk: {
                    const ptr = chunkItems(self.stub_head.?) + self.stub_len;
                    self.stub_len += static_stub_items;
                    self.published_items += static_stub_items;
                    break :blk ptr;
                };
                stub[0] = .{ .opcode_handler = &leaveStatic };
                stub[1] = .{ .push_inline = .{ .value = target } };
                stub[2] = .{ .jump_static = .{ .dispatch = @ptrCast(site) } };
                site[0] = .{ .jump_static = .{ .dispatch = @ptrCast(stub) } };
            }

            self.tip_stub = if (next) |stub| .{
                .pc = stub.pc,
                .fold = if (exit.fallthrough.folded) &placed[source.len - stub_items - 1] else null,
            } else null;
            return head;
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
            invariant.assert(taken.pc < self.code_len, "BlockSchedule.link: exit pc out of bytecode bounds");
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
                    if (site[0].jump_static.dispatch != @as(*const anyopaque, @ptrCast(stub))) return;
                    linkSite(site, head);
                    // Recycle the stub onto the freelist while keeping `stub[2]` non-metadata.
                    stub[1] = .{ .push_inline = .{ .value = @intFromPtr(self.free_stub) } };
                    self.free_stub = stub;
                    self.free_stub_count += 1;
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

        /// Comptime-gated Tier 1 block-entry counter hook (`-Devm-fusion-trace=true`).
        fn traceBlockEnter(
            frame: *FrameType,
            cursor: [*]const Item,
            sp: [*]Word,
            gas: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const counter: *u64 = @ptrFromInt(@as(usize, @intCast(cursor[1].push_inline.value)));
            counter.* += 1;
            const next = cursor + 2;
            return @call(handler_abi.tail_mod, next[0].opcode_handler, .{ frame, next, sp, gas, t0, t1, t2, t3 });
        }

        /// Fall-through stub: leave to Tier 0 at the PC in `cursor[1]`.
        fn leaveFall(
            frame: *FrameType,
            cursor: [*]const Item,
            sp: [*]Word,
            gas: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            flush(frame, sp, gas, t0, t1, t2, t3);
            of(frame).exit = .{ .kind = .fall, .pc = cursor[1].push_inline.value, .stub = cursor };
            return .stop;
        }

        /// Static stub: leave to Tier 0 at the jump target in `cursor[1]`.
        fn leaveStatic(
            frame: *FrameType,
            cursor: [*]const Item,
            sp: [*]Word,
            gas: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            flush(frame, sp, gas, t0, t1, t2, t3);
            of(frame).exit = .{ .kind = .static, .pc = cursor[1].push_inline.value, .stub = cursor };
            return .stop;
        }

        /// Linked fall-through stub: enter the target block directly, skipping the
        /// block-head handler dispatch when block entry succeeds.
        fn goto(
            frame: *FrameType,
            cursor: [*]const Item,
            sp: [*]Word,
            gas: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const head: [*]const Item = @ptrCast(@alignCast(cursor[1].jump_static.dispatch));
            if (comptime !N.traced) {
                const s = N.StackView.init(sp, t0, t1, t2, t3);
                switch (FrameType.JumpHandlers.checkBlock(frame, head[1].jump_dest, s, gas)) {
                    .ok => |next_gas| {
                        const target = head + Dispatch.jumpdest_items;
                        return @call(
                            handler_abi.tail_mod,
                            target[0].opcode_handler,
                            .{ frame, target, sp, next_gas, t0, t1, t2, t3 },
                        );
                    },
                    .halt => {},
                }
            }
            return @call(handler_abi.tail_mod, head[0].opcode_handler, .{ frame, head, sp, gas, t0, t1, t2, t3 });
        }

        /// Slow path when the 1-probe bucket lookup misses on a dynamic JUMP.
        fn jumpToMiss(
            frame: *FrameType,
            cursor: [*]const Item,
            sp: [*]Word,
            gas: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            @branchHint(.cold);
            _ = cursor;
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            const dest = s.pop_unsafe();
            return jumpToSlow(frame, s, gas, dest);
        }

        fn jumpiToMiss(
            frame: *FrameType,
            cursor: [*]const Item,
            sp: [*]Word,
            gas: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            @branchHint(.cold);
            _ = cursor;
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            const dest = s.pop_unsafe();
            _ = s.pop_unsafe();
            return jumpToSlow(frame, s, gas, dest);
        }

        inline fn jumpToSlow(
            frame: *FrameType,
            s: N.StackView,
            gas: Gas,
            dest: Word,
        ) ExitCode {
            const self = of(frame);
            if (dest >= self.code_len) {
                N.flush(frame, s, gas);
                return .invalid_jump;
            }
            const dest_usize: usize = @intCast(dest);
            const target = self.readyJumpTarget(dest_usize) orelse {
                N.flush(frame, s, gas);
                self.exit = .{ .kind = .dynamic, .pc = dest_usize, .stub = null };
                return .stop;
            };
            const tos = handler_abi.toLimbs(Word, s.tos);
            return @call(
                handler_abi.tail_mod,
                target[0].opcode_handler,
                .{ frame, target, s.sp, gas, tos[0], tos[1], tos[2], tos[3] },
            );
        }

        inline fn dispatchJumpHead(frame: *FrameType, head: [*]const Item, next_sp: [*]Word, gas: Gas) ExitCode {
            const next_tos = next_sp[0];
            const tos = handler_abi.toLimbs(Word, next_tos);
            if (comptime !N.traced) {
                const s = N.StackView{ .sp = next_sp, .tos = next_tos };
                switch (FrameType.JumpHandlers.checkBlock(frame, head[1].jump_dest, s, gas)) {
                    .ok => |next_gas| {
                        const target = head + Dispatch.jumpdest_items;
                        return @call(
                            handler_abi.tail_mod,
                            target[0].opcode_handler,
                            .{ frame, target, next_sp, next_gas, tos[0], tos[1], tos[2], tos[3] },
                        );
                    },
                    .halt => {},
                }
            }
            return @call(
                handler_abi.tail_mod,
                head[0].opcode_handler,
                .{ frame, head, next_sp, gas, tos[0], tos[1], tos[2], tos[3] },
            );
        }

        /// Dynamic JUMP in a published block: 1-probe `buckets` lookup handles
        /// arbitrary polymorphic return sites without dirty writes to the schedule.
        /// Block entry validated its stack input. Since `code_len < empty_pc` and
        /// `publish` always allocates `buckets`, `bucket.jump_pc == key` proves
        /// `t0 < code_len` and `bucket.cursor != null` without loading `code_len`.
        fn jump(
            frame: *FrameType,
            cursor: [*]const Item,
            sp: [*]Word,
            gas: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            if ((t1 | t2 | t3) == 0 and t0 < empty_pc) {
                const self = of(frame);
                const key: u32 = @truncate(t0);
                const bucket = &self.buckets.ptr[(key *% hash_mult) >> self.shift];
                if (bucket.jump_pc == key) {
                    @branchHint(.likely);
                    if (bucket.cursor) |head| return dispatchJumpHead(frame, head, sp + 1, gas);
                }
            }
            return @call(handler_abi.tail_mod, N.outlined(&jumpToMiss), .{ frame, cursor, sp, gas, t0, t1, t2, t3 });
        }

        /// Dynamic JUMPI in a published block: not taken continues at `cursor + 1`;
        /// taken does a 1-probe `buckets` lookup.
        fn jumpi(
            frame: *FrameType,
            cursor: [*]const Item,
            sp: [*]Word,
            gas: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            const cond = sp[1];
            const next_sp = sp + 2;
            if (cond == 0) {
                const next = cursor + 1;
                const tos = handler_abi.toLimbs(Word, next_sp[0]);
                return @call(
                    handler_abi.tail_mod,
                    next[0].opcode_handler,
                    .{ frame, next, next_sp, gas, tos[0], tos[1], tos[2], tos[3] },
                );
            }
            if ((t1 | t2 | t3) == 0 and t0 < empty_pc) {
                const self = of(frame);
                const key: u32 = @truncate(t0);
                const bucket = &self.buckets.ptr[(key *% hash_mult) >> self.shift];
                if (bucket.jump_pc == key) {
                    @branchHint(.likely);
                    if (bucket.cursor) |head| return dispatchJumpHead(frame, head, next_sp, gas);
                }
            }
            return @call(handler_abi.tail_mod, N.outlined(&jumpiToMiss), .{ frame, cursor, sp, gas, t0, t1, t2, t3 });
        }

        /// Fused `PUSH1..PUSH4` + bucket prefetch when the pushed immediate is the PC
        /// of a JUMPDEST byte (almost always an internal-call return address). Runs the
        /// `PUSHn` inline and tail-calls directly to `cursor + 2`, eliminating the extra
        /// indirect tail-call hop, BTB slot, and 8-byte dispatch item. Shared across all
        /// `PUSH1..PUSH4` (all 1 inline limb) so only one BTB entry and I-cache slot are
        /// used. `BlockSchedule` runs only when `!tracing_enabled`, matching `jump`/`jumpi`.
        fn prefetchTarget(
            frame: *FrameType,
            cursor: [*]const Item,
            sp: [*]Word,
            gas: Gas,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) ExitCode {
            // `emitBlock` emits this handler for a 1..4-byte PUSH whose value
            // is below `code_len` (so it fits in 1 limb), and a published block has buckets.
            const self = of(frame);
            const value = cursor[1].push_inline.value;
            const key: u32 = @truncate(value);
            @prefetch(&self.buckets.ptr[(key *% hash_mult) >> self.shift], .{});
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            s.push_unsafe(@as(Word, @truncate(value)));
            const next = cursor + 2;
            const tos = handler_abi.toLimbs(Word, s.tos);
            return @call(
                handler_abi.tail_mod,
                next[0].opcode_handler,
                .{ frame, next, s.sp, gas, tos[0], tos[1], tos[2], tos[3] },
            );
        }

        const prefetch_target_handlers: [Dispatch.push_target_sizes]FrameType.OpcodeHandler =
            @splat(&prefetchTarget);

        /// What an item of a published block is, for tests that walk blocks.
        pub const ItemKind = enum { leave_fall, leave_static, goto, jump, jumpi, prefetch_target, other };

        pub fn kindOf(handler: FrameType.OpcodeHandler) ItemKind {
            if (handler == &leaveFall) return .leave_fall;
            if (handler == &leaveStatic) return .leave_static;
            if (handler == &goto) return .goto;
            if (handler == &jump) return .jump;
            if (handler == &jumpi) return .jumpi;
            for (prefetch_target_handlers) |prefetch_target| {
                if (handler == prefetch_target) return .prefetch_target;
            }
            return .other;
        }
    };
}

test "BlockSchedule keeps the first calls of a code in Tier 0 until a block is published" {
    const allocator = std.testing.allocator;
    const EvmType = @import("../evm.zig").Evm(.{});
    const Schedule = EvmType.Baseline.Blocks;

    // Bytecode: PUSH1 0x04 JUMP INVALID JUMPDEST STOP
    const code = [_]u8{ 0x60, 0x04, 0x56, 0xfe, 0x5b, 0x00 };
    var sched = try Schedule.init(allocator, code.len);
    defer sched.deinit();
    var scratch = Schedule.Scratch.init(allocator);
    defer scratch.deinit();

    // The default EVM has a small dispatch cache, which does not defer Tier 1 itself.
    try std.testing.expect(Schedule.tier0_admit_calls > 0);
    var admitted: usize = 0;
    while (sched.admitTier0Call()) admitted += 1;
    try std.testing.expectEqual(@as(usize, Schedule.tier0_admit_calls), admitted);
    try std.testing.expect(!sched.admitTier0Call());
    try std.testing.expectEqual(@as(u32, 0), sched.readyCount());

    // A schedule with a published block (a loop promoted it) admits no Tier 0 call.
    var promoted = try Schedule.init(allocator, code.len);
    defer promoted.deinit();
    try std.testing.expect(promoted.admitTier0Call());
    try std.testing.expect(try promoted.visitEager(&scratch, &code, 4) != null);
    try std.testing.expect(!promoted.admitTier0Call());
    try std.testing.expectEqual(@as(u8, 1), promoted.tier0_calls);
}

test "BlockSchedule noteFirstVisit records exactly the visit that visit would" {
    const allocator = std.testing.allocator;
    const EvmType = @import("../evm.zig").Evm(.{});
    const Schedule = EvmType.Baseline.Blocks;

    const code = [_]u8{ 0x60, 0x04, 0x56, 0xfe, 0x5b, 0x00 };
    var sched = try Schedule.init(allocator, code.len);
    defer sched.deinit();
    var scratch = Schedule.Scratch.init(allocator);
    defer scratch.deinit();

    // Without the visit bitmap nothing is recorded: `visit` allocates it and decides.
    try std.testing.expect(!sched.noteFirstVisit(4));
    try std.testing.expectEqual(@as(usize, 0), sched.seenCount());
    try std.testing.expect(try sched.visit(&scratch, &code, 0) == null);

    // A first visit is recorded once; the block is then due at its next `visit`.
    try std.testing.expect(sched.noteFirstVisit(4));
    try std.testing.expectEqual(@as(usize, 2), sched.seenCount());
    try std.testing.expect(!sched.noteFirstVisit(4));
    try std.testing.expect(!sched.noteFirstVisit(0));
    try std.testing.expectEqual(@as(u32, 0), sched.readyCount());
    const head = try sched.visit(&scratch, &code, 4);
    try std.testing.expect(head != null);
    try std.testing.expectEqual(head, sched.readyJumpTarget(4));
    // A published block is never a first visit.
    try std.testing.expect(!sched.noteFirstVisit(4));
}

test "BlockSchedule init, visit, visitEager, jump target lookup, and exit clearing" {
    const allocator = std.testing.allocator;
    const EvmType = @import("../evm.zig").Evm(.{});
    const Schedule = EvmType.Baseline.Blocks;

    // Reject impossible code lengths >= empty_pc.
    try std.testing.expectError(error.AnalysisInvariant, Schedule.init(allocator, std.math.maxInt(u32)));

    // Bytecode: PUSH1 0x05 JUMP INVALID JUMPDEST STOP
    const code = [_]u8{ 0x60, 0x04, 0x56, 0xfe, 0x5b, 0x00 };
    var sched = try Schedule.init(allocator, code.len);
    defer sched.deinit();
    var scratch = Schedule.Scratch.init(allocator);
    defer scratch.deinit();

    try std.testing.expectEqual(@as(usize, 0), sched.seenCount());
    try std.testing.expectEqual(@as(u32, 0), sched.readyCount());
    try std.testing.expect(!sched.isReady(0));
    try std.testing.expect(sched.readyHead(0) == null);
    try std.testing.expect(sched.readyJumpTarget(4) == null);
    try std.testing.expect(sched.takeExit() == null);
    try std.testing.expect(sched.byteSize() > 0);

    // First visit marks PC 0 seen without publishing yet; second visit publishes block 0.
    try std.testing.expect(try sched.visit(&scratch, &code, 0) == null);
    try std.testing.expectEqual(@as(usize, 1), sched.seenCount());
    try std.testing.expectEqual(@as(u32, 0), sched.readyCount());

    const head0 = try sched.visit(&scratch, &code, 0);
    try std.testing.expect(head0 != null);
    try std.testing.expect(sched.isReady(0));
    try std.testing.expectEqual(head0, sched.readyHead(0));
    // PC 0 does not start with JUMPDEST so readyJumpTarget(0) must be null.
    try std.testing.expect(sched.readyJumpTarget(0) == null);

    // Eagerly publish the JUMPDEST block at PC 4 and verify readyJumpTarget hits it.
    const head4 = try sched.visitEager(&scratch, &code, 4);
    try std.testing.expect(head4 != null);
    try std.testing.expectEqual(head4, sched.readyHead(4));
    try std.testing.expectEqual(head4, sched.readyJumpTarget(4));
    try std.testing.expectEqual(@as(u32, 2), sched.readyCount());

    // takeExit returns a pending exit once and resets it to .none.
    sched.exit = .{ .kind = .fall, .pc = 4 };
    const taken = sched.takeExit();
    try std.testing.expect(taken != null);
    try std.testing.expectEqual(Schedule.Exit.Kind.fall, taken.?.kind);
    try std.testing.expectEqual(@as(u64, 4), taken.?.pc);
    try std.testing.expect(sched.takeExit() == null);
}

test "BlockSchedule bucket rehash across 40+ JUMPDESTs, chunk growth, kindOf, and OOM cleanup" {
    const allocator = std.testing.allocator;
    const EvmType = @import("../evm.zig").Evm(.{});
    const Schedule = EvmType.Baseline.Blocks;

    // Build bytecode with 48 distinct JUMPDEST basic blocks (forces multiple bucket table rehashes + chunk growth).
    var code_list = std.ArrayList(u8).empty;
    defer code_list.deinit(allocator);
    var pcs: [48]usize = undefined;
    for (0..48) |i| {
        pcs[i] = code_list.items.len;
        // JUMPDEST; PUSH1 i; POP; STOP
        try code_list.appendSlice(allocator, &[_]u8{ 0x5b, 0x60, @intCast(i), 0x50, 0x00 });
    }

    var sched = try Schedule.init(allocator, code_list.items.len);
    defer sched.deinit();
    var scratch = Schedule.Scratch.init(allocator);
    defer scratch.deinit();

    var heads: [48]?[*]const Schedule.Item = @splat(null);
    for (pcs, 0..) |pc, i| {
        heads[i] = try sched.visitEager(&scratch, code_list.items, pc);
        try std.testing.expect(heads[i] != null);
    }
    try std.testing.expectEqual(@as(u32, 48), sched.readyCount());
    // Every published JUMPDEST must remain reachable after rehashes.
    for (pcs, 0..) |pc, i| {
        try std.testing.expectEqual(heads[i], sched.readyJumpTarget(pc));
        try std.testing.expectEqual(heads[i], sched.readyHead(pc));
    }
    // Non-JUMPDEST PCs must never hit readyJumpTarget.
    try std.testing.expect(sched.readyJumpTarget(pcs[0] + 1) == null);
    try std.testing.expect(sched.readyJumpTarget(code_list.items.len) == null);

    // kindOf classifies internal bridge handlers cleanly.
    try std.testing.expectEqual(Schedule.ItemKind.leave_fall, Schedule.kindOf(&Schedule.leaveFall));
    try std.testing.expectEqual(Schedule.ItemKind.leave_static, Schedule.kindOf(&Schedule.leaveStatic));
    try std.testing.expectEqual(Schedule.ItemKind.goto, Schedule.kindOf(&Schedule.goto));
    try std.testing.expectEqual(Schedule.ItemKind.jump, Schedule.kindOf(&Schedule.jump));
    try std.testing.expectEqual(Schedule.ItemKind.jumpi, Schedule.kindOf(&Schedule.jumpi));

    // FailingAllocator on init returns AllocationError cleanly with zero leaks.
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.AllocationError, Schedule.init(failing.allocator(), code_list.items.len));
}

test "BlockSchedule prefetches the bucket of a pushed JUMPDEST PC and of nothing else" {
    const allocator = std.testing.allocator;
    const EvmType = @import("../evm.zig").Evm(.{});
    const Schedule = EvmType.Baseline.Blocks;

    const code = [_]u8{
        0x60, 0x08, //                   00 PUSH1 8: the PC of the JUMPDEST
        0x60, 0x09, //                   02 PUSH1 9: the PC of the STOP
        0x50, 0x50, //                   04 POP POP
        0x5F, 0x50, //                   06 PUSH0 POP
        0x5B, //                         08 JUMPDEST
        0x00, //                         09 STOP
    };
    var sched = try Schedule.init(allocator, code.len);
    defer sched.deinit();
    var scratch = Schedule.Scratch.init(allocator);
    defer scratch.deinit();

    // Head (2 items), fused prefetch+PUSH1 (handler + inline limb), then plain PUSH1 (handler + inline limb).
    const head = (try sched.visitEager(&scratch, &code, 0)).?;
    try std.testing.expectEqual(Schedule.ItemKind.prefetch_target, Schedule.kindOf(head[2].opcode_handler));
    try std.testing.expectEqual(@as(u64, 8), head[3].push_inline.value);
    try std.testing.expectEqual(Schedule.ItemKind.other, Schedule.kindOf(head[4].opcode_handler));
    try std.testing.expectEqual(@as(u64, 9), head[5].push_inline.value);
    // POP2, PUSH0, POP and the fall-through stub (2 items) follow: no other prefetch.
    try std.testing.expectEqual(@as(usize, 6 + 3 + 2), sched.published_items);
}
