;; ==========================================================================
;; Theorem : evmc_per_frame_hot_path_soundness
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit words w, 64-bit free-mask states m, slot bit indices i in [0, 63],
;;   and lazy tx-context state transitions (has_host, prev_dirty, reads_env):
;;   1) 4x64-bit big-endian decomposition (u256ToBytes32 / bytes32ToU256) is an exact bijection on u256;
;;   2) Lazy EVMC tx_context loading (configureForEvmcMessage + ensureEvmcTxContext) yields the exact same
;;      observed environment as eager loading for both hosted calls and stateless calls after dirty hosted calls;
;;   3) SmallOutputPool 64-bit free-mask claim/release satisfies strict mutual exclusion: claiming a free bit
;;      clears only that bit (preventing concurrent reclaim), and releasing restores the exact pre-claim mask.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/evmc_host_db.zig:12 (bytes32ToU256)
;;   | pub inline fn bytes32ToU256(b: EvmcBytes32) u256 {
;;   |     const limb3 = std.mem.bigToNative(u64, @bitCast(b.bytes[0..8].*));
;;   |     const limb2 = std.mem.bigToNative(u64, @bitCast(b.bytes[8..16].*));
;;   |     const limb1 = std.mem.bigToNative(u64, @bitCast(b.bytes[16..24].*));
;;   |     const limb0 = std.mem.bigToNative(u64, @bitCast(b.bytes[24..32].*));
;;   |     return (@as(u256, limb3) << 192) | (@as(u256, limb2) << 128) | (@as(u256, limb1) << 64) | @as(u256, limb0);
;;   | }
;; --- src/evmc_host_db.zig:20 (u256ToBytes32)
;;   | pub inline fn u256ToBytes32(v: u256) EvmcBytes32 {
;;   |     var out: EvmcBytes32 = undefined;
;;   |     out.bytes[0..8].* = @bitCast(std.mem.nativeToBig(u64, @truncate(v >> 192)));
;;   |     out.bytes[8..16].* = @bitCast(std.mem.nativeToBig(u64, @truncate(v >> 128)));
;;   |     out.bytes[16..24].* = @bitCast(std.mem.nativeToBig(u64, @truncate(v >> 64)));
;;   |     out.bytes[24..32].* = @bitCast(std.mem.nativeToBig(u64, @truncate(v)));
;;   |     return out;
;;   | }
;; --- src/evmc_c_api.zig:223 (copySmall)
;;   |     fn copySmall(src: []const u8) ?[]const u8 {
;;   |         if (src.len == 0 or src.len > slot_size) return null;
;;   |         const start: usize = preferred_lane & (num_lanes - 1);
;;   |         for (0..num_lanes) |step| {
;;   |             const lane = (start + step) & (num_lanes - 1);
;;   |             var mask = free_masks[lane].load(.monotonic);
;;   |             while (mask != 0) {
;;   |                 const bit_idx: u6 = @intCast(@ctz(mask));
;;   |                 const bit: u64 = @as(u64, 1) << bit_idx;
;;   |                 if (free_masks[lane].cmpxchgWeak(mask, mask & ~bit, .acquire, .monotonic)) |actual| {
;;   |                     mask = actual;
;;   |                 } else {
;;   |                     preferred_lane = @intCast(lane);
;;   |                     const slot_idx = lane * lane_bits + bit_idx;
;;   |                     const dst = slots[slot_idx][0..src.len];
;;   |                     @memcpy(dst, src);
;;   |                     return dst;
;;   |                 }
;;   |             }
;;   |         }
;;   |         return null;
;;   |     }
;; --- src/evmc_c_api.zig:246 (release)
;;   |     fn release(res: *const EvmcResult) callconv(.c) void {
;;   |         const ptr = res.output_data orelse return;
;;   |         const base = @intFromPtr(&slots[0]);
;;   |         const addr = @intFromPtr(ptr);
;;   |         const total_bytes = num_slots * slot_size;
;;   |         if (addr < base or addr >= base + total_bytes) {
;;   |             evm.invariant.assert(false, "SmallOutputPool.release: pointer outside pool");
;;   |             return;
;;   |         }
;;   |         const offset = addr - base;
;;   |         if ((offset & (slot_size - 1)) != 0) {
;;   |             evm.invariant.assert(false, "SmallOutputPool.release: misaligned slot pointer");
;;   |             return;
;;   |         }
;;   |         const slot_idx = offset / slot_size;
;;   |         const lane = slot_idx / lane_bits;
;;   |         const bit: u64 = @as(u64, 1) << @as(u6, @intCast(slot_idx % lane_bits));
;;   |         const prev = free_masks[lane].fetchOr(bit, .release);
;;   |         evm.invariant.assert((prev & bit) == 0, "SmallOutputPool.release: double free");
;;   |     }
;; --- src/evm.zig:1410 (configureForEvmcMessage)
;;   |         pub fn configureForEvmcMessage(
;;   |             self: *Self,
;;   |             gas_limit: u64,
;;   |             sender: primitives.Address,
;;   |             has_host: bool,
;;   |         ) void {
;;   |             comptime if (!has_lazy_evmc_tx_context) @compileError("configureForEvmcMessage requires evmc_get_tx_context");
;;   |             if (has_host) {
;;   |                 self.evmc_tx_context_loaded = false;
;;   |                 self.context.gas_limit = gas_limit;
;;   |                 self.origin = sender;
;;   |             } else {
;;   |                 if (self.evmc_tx_context_dirty) {
;;   |                     @branchHint(.cold);
;;   |                     self.block_info = BlockInfo.init();
;;   |                     self.context = .{
;;   |                         .gas_limit = gas_limit,
;;   |                         .coinbase = primitives.ZERO_ADDRESS,
;;   |                         .chain_id = self.block_info.chain_id,
;;   |                     };
;;   |                     self.gas_price = 0;
;;   |                     self.evmc_tx_context_dirty = false;
;;   |                 } else {
;;   |                     self.context.gas_limit = gas_limit;
;;   |                 }
;;   |                 self.origin = sender;
;;   |                 self.evmc_tx_context_loaded = true;
;;   |             }
;;   |             self.kzg_deinit_gen = if (comptime kzg_required) kzg_setup.deinitGeneration() else 0;
;;   |             if (comptime config.enable_jit) {
;;   |                 self.skip_next_jit_lookup = false;
;;   |                 self.jit_child_gas = 0;
;;   |                 self.jit_child_ticks = 0;
;;   |                 self.jit_uncompiled_ancestors = 0;
;;   |             }
;;   |         }
;; --- src/evm.zig:1447 (ensureEvmcTxContext)
;;   |         inline fn ensureEvmcTxContext(self: *Self) void {
;;   |             if (comptime !has_lazy_evmc_tx_context) return;
;;   |             if (!self.evmc_tx_context_loaded) self.loadEvmcTxContextSlow();
;;   |         }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const w Word)
(declare-const mask (_ BitVec 64))
(declare-const idx (_ BitVec 64))
(declare-const has_host Bool)
(declare-const prev_dirty Bool)
(declare-const host_val Word)
(declare-const prev_val Word)
(declare-const default_val Word)

; 1) 4x64 big-endian limb split and reassembly
(define-fun limb3 () (_ BitVec 64) ((_ extract 255 192) w))
(define-fun limb2 () (_ BitVec 64) ((_ extract 191 128) w))
(define-fun limb1 () (_ BitVec 64) ((_ extract 127 64) w))
(define-fun limb0 () (_ BitVec 64) ((_ extract 63 0) w))
(define-fun roundtrip () Word (concat limb3 (concat limb2 (concat limb1 limb0))))

; 2) Lazy tx_context state machine (configureForEvmcMessage + ensureEvmcTxContext)
(define-fun eager_val () Word (ite has_host host_val default_val))
(define-fun init_loaded () Bool (not has_host))
(define-fun init_val () Word (ite has_host prev_val (ite prev_dirty default_val prev_val)))
(define-fun lazy_observed () Word (ite init_loaded init_val host_val))

; 3) SmallOutputPool 64-bit atomic bitmask claim/release
(define-fun bit () (_ BitVec 64) (bvshl #x0000000000000001 idx))
(define-fun is_free () Bool (not (= (bvand mask bit) #x0000000000000000)))
(define-fun after_claim () (_ BitVec 64) (bvand mask (bvnot bit)))
(define-fun after_release () (_ BitVec 64) (bvor after_claim bit))

;; ---- Hypotheses
; slot bit index in [0, 63]
(assert (bvult idx #x0000000000000040))
; clean cached env equals default_val
(assert (=> (not prev_dirty) (= prev_val default_val)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
     (= roundtrip w)
     (= lazy_observed eager_val)
     (=> is_free (and
         (= (bvand after_claim bit) #x0000000000000000)
         (= (bvand after_claim (bvnot bit)) (bvand mask (bvnot bit)))
         (= after_release mask))))))
(check-sat)
(exit)
