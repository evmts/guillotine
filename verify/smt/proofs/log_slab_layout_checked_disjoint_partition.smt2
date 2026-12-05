;; ==========================================================================
;; Theorem : log_slab_layout_checked_disjoint_partition
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 64-bit (logs_bytes, topics_bytes, total_data) when checked layout succeeds:
;;   1) topics_off = alignForwardChecked(logs_bytes, 32) satisfies logs_bytes <= topics_off and topics_off % 32 == 0;
;;   2) [0, logs_bytes), [topics_off, data_off), [data_off, total_bytes) are pairwise disjoint and fit in total_bytes.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/frame/call_result.zig:235 (alignForwardChecked)
;;   | fn alignForwardChecked(addr: usize, alignment: usize) std.mem.Allocator.Error!usize {
;;   |     const mask = alignment - 1;
;;   |     const sum = std.math.add(usize, addr, mask) catch return error.OutOfMemory;
;;   |     return sum & ~mask;
;;   | }
;; --- src/frame/call_result.zig:241 (logSlabLayout)
;;   | fn logSlabLayout(logs: []const Log) std.mem.Allocator.Error!LogSlabLayout {
;;   |     var total_topics: usize = 0;
;;   |     var total_data: usize = 0;
;;   |     for (logs) |entry| {
;;   |         total_topics = std.math.add(usize, total_topics, entry.topics.len) catch return error.OutOfMemory;
;;   |         total_data = std.math.add(usize, total_data, entry.data.len) catch return error.OutOfMemory;
;;   |     }
;;   |     const logs_bytes = std.math.mul(usize, logs.len, @sizeOf(Log)) catch return error.OutOfMemory;
;;   |     const topics_off = try alignForwardChecked(logs_bytes, @alignOf(u256));
;;   |     const topics_bytes = std.math.mul(usize, total_topics, @sizeOf(u256)) catch return error.OutOfMemory;
;;   |     const data_off = std.math.add(usize, topics_off, topics_bytes) catch return error.OutOfMemory;
;;   |     const total_bytes = std.math.add(usize, data_off, total_data) catch return error.OutOfMemory;
;;   |     return .{
;;   |         .topics_off = topics_off,
;;   |         .data_off = data_off,
;;   |         .total_bytes = total_bytes,
;;   |     };
;;   | }
;; --- src/frame/call_result.zig:262 (cloneLogs)
;;   | pub fn cloneLogs(allocator: std.mem.Allocator, logs: []const Log) std.mem.Allocator.Error![]Log {
;;   |     if (logs.len == 0) return &.{};
;;   |     const layout = try logSlabLayout(logs);
;;   |     const raw = try allocator.alignedAlloc(u8, .fromByteUnits(log_slab_align), layout.total_bytes);
;;   |     const copies: []Log = @as([*]Log, @ptrCast(@alignCast(raw.ptr)))[0..logs.len];
;;   |     const topics_base: [*]u256 = @ptrCast(@alignCast(raw.ptr + layout.topics_off));
;;   |     var topics_cursor: usize = 0;
;;   |     var data_cursor: usize = layout.data_off;
;;   |     for (logs, 0..) |entry, i| {
;;   |         const topics_slice: []const u256 = if (entry.topics.len == 0) &.{} else blk: {
;;   |             const dst = topics_base[topics_cursor .. topics_cursor + entry.topics.len];
;;   |             @memcpy(dst, entry.topics);
;;   |             topics_cursor += entry.topics.len;
;;   |             break :blk dst;
;;   |         };
;;   |         const data_slice: []const u8 = if (entry.data.len == 0) &.{} else blk: {
;;   |             const dst = raw[data_cursor .. data_cursor + entry.data.len];
;;   |             @memcpy(dst, entry.data);
;;   |             data_cursor += entry.data.len;
;;   |             break :blk dst;
;;   |         };
;;   |         copies[i] = .{ .address = entry.address, .topics = topics_slice, .data = data_slice };
;;   |     }
;;   |     return copies;
;;   | }
;; --- src/frame/call_result.zig:289 (freeLogs)
;;   | pub fn freeLogs(allocator: std.mem.Allocator, logs: []const Log) void {
;;   |     if (logs.len == 0) return;
;;   |     const layout = logSlabLayout(logs) catch return;
;;   |     const raw: [*]align(log_slab_align) u8 = @ptrCast(@alignCast(@constCast(logs.ptr)));
;;   |     allocator.free(raw[0..layout.total_bytes]);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const logs_bytes (_ BitVec 64))
(declare-const topics_bytes (_ BitVec 64))
(declare-const total_data (_ BitVec 64))
(define-fun sum_align () (_ BitVec 64) (bvadd logs_bytes #x000000000000001f))
(define-fun topics_off () (_ BitVec 64) (bvand sum_align (bvnot #x000000000000001f)))
(define-fun data_off () (_ BitVec 64) (bvadd topics_off topics_bytes))
(define-fun total_bytes () (_ BitVec 64) (bvadd data_off total_data))

;; ---- Hypotheses
; no overflow on alignment
(assert (bvuge sum_align logs_bytes))
; no overflow on data_off
(assert (bvuge data_off topics_off))
; no overflow on total_bytes
(assert (bvuge total_bytes data_off))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvule logs_bytes topics_off)
     (= (bvand topics_off #x000000000000001f) #x0000000000000000)
     (bvule topics_off data_off)
     (bvule data_off total_bytes))))
(check-sat)
(exit)
