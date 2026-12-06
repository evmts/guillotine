;; ==========================================================================
;; Theorem : jit_cache_remove_slot_and_options_bits
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   1) For ALL distinct slots (hole != next) and ALL home indices `origin` in a
;;      power-of-two circular table (size 16): jit_cache.removeSlot's wraparound predicate
;;      `stays` is false iff `hole` lies strictly on the linear probe chain `[origin, next)`
;;      (i.e. circular_dist(origin, hole) < circular_dist(origin, next)), so shifting `next`
;;      into `hole` strictly reduces probe distance and preserves reachability.
;;   2) jit/options.zig `Options.bits()` is strictly injective over all 16 bools + u8 exp_byte_gas
;;      (24 bits total < 64, including `inline_return`).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/jit_cache.zig:546 (removeSlot)
;;   |         fn removeSlot(self: *Self, slot: usize) void {
;;   |             const mask = self.slots.len - 1;
;;   |             var hole = slot;
;;   |             var next = slot;
;;   |             while (true) {
;;   |                 next = (next + 1) & mask;
;;   |                 if (self.slots[next] == 0) break;
;;   |                 const origin = self.home(self.tags[next]);
;;   |                 const stays = if (hole <= next) hole < origin and origin <= next else hole < origin or origin <= next;
;;   |                 if (stays) continue;
;;   |                 self.slots[hole] = self.slots[next];
;;   |                 self.tags[hole] = self.tags[next];
;;   |                 self.links[self.slots[hole] - 1].slot = @intCast(hole);
;;   |                 hole = next;
;;   |             }
;;   |             self.slots[hole] = 0;
;;   |         }
;; --- src/jit/options.zig:116 (bits)
;;   |     pub fn bits(self: Options) u64 {
;;   |         var packed_bits: u64 = 0;
;;   |         comptime var used: u16 = 0;
;;   |         const info = @typeInfo(Options).@"struct";
;;   |         inline for (info.field_names, info.field_types) |name, Field| {
;;   |             const width = @bitSizeOf(Field);
;;   |             const value: u64 = switch (Field) {
;;   |                 bool => @intFromBool(@field(self, name)),
;;   |                 else => @field(self, name),
;;   |             };
;;   |             packed_bits = (packed_bits << width) | value;
;;   |             used += width;
;;   |         }
;;   |         comptime {
;;   |             if (used > 64) @compileError("Options no longer fits the 64-bit cache key");
;;   |         }
;;   |         return packed_bits;
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const hole (_ BitVec 4))
(declare-const next (_ BitVec 4))
(declare-const origin (_ BitVec 4))
(define-fun stays () Bool
  (ite (bvule hole next)
    (and (bvult hole origin) (bvule origin next))
    (or (bvult hole origin) (bvule origin next))))
(define-fun dist_hole () (_ BitVec 4) (bvsub hole origin))
(define-fun dist_next () (_ BitVec 4) (bvsub next origin))

; Options.bits(): 16 bools (1 bit each, incl. inline_return) followed by exp_byte_gas (8 bits)
(declare-const a_flags (_ BitVec 16))
(declare-const a_exp (_ BitVec 8))
(declare-const b_flags (_ BitVec 16))
(declare-const b_exp (_ BitVec 8))
(define-fun pack_opts ((flags (_ BitVec 16)) (exp (_ BitVec 8))) (_ BitVec 64)
  (bvor (bvshl ((_ zero_extend 48) flags) #x0000000000000008)
        ((_ zero_extend 56) exp)))

;; ---- Hypotheses
; hole and next are distinct slots
(assert (not (= hole next)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= (not stays) (bvult dist_hole dist_next))
     (=> stays (bvult dist_next dist_hole))
     (=> (= (pack_opts a_flags a_exp) (pack_opts b_flags b_exp))
         (and (= a_flags b_flags) (= a_exp b_exp)))
     (bvult (pack_opts a_flags a_exp) #x0000000001000000))))
(check-sat)
(exit)
