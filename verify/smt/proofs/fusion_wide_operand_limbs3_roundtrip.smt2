;; ==========================================================================
;; Theorem : fusion_wide_operand_limbs3_roundtrip
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit operands v that fit 3 limbs (v < 2^192): the 3 inline
;;   64-bit limbs dispatch.zig appendLimbs stores (limb i = @truncate(v >> 64 i)), read back
;;   by handler_abi.zig inlineOperand with the limbs that are not stored taken as zero, give
;;   exactly v. So a PUSH_*_LIMBS3 handler computes on the pushed value, bit for bit.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/preprocessor/dispatch.zig:107 (appendLimbs)
;;   |         fn appendLimbs(schedule_items: anytype, schedule_allocator: std.mem.Allocator, value: u256, limbs: u8) !void {
;;   |             var limb: u8 = 0;
;;   |             while (limb < limbs) : (limb += 1) {
;;   |                 const shift: u8 = @intCast(@as(u16, limb) * 64);
;;   |                 const limb_value: u64 = @truncate(value >> shift);
;;   |                 try schedule_items.append(schedule_allocator, .{ .push_inline = .{ .value = limb_value } });
;;   |             }
;;   |         }
;; --- src/preprocessor/dispatch.zig:1705 (handleFusionOperation)
;;   |         fn handleFusionOperation(
;;   |             schedule_items: anytype,
;;   |             schedule_allocator: std.mem.Allocator,
;;   |             value: FrameType.WordType,
;;   |             fusion_type: ValueFusionType,
;;   |         ) !void {
;;   |             const limbs = operandLimbCount(value);
;;   |             try appendSynthetic(schedule_items, schedule_allocator, getSyntheticOpcode(fusion_type, limbs));
;;   |             try appendLimbs(schedule_items, schedule_allocator, value, limbs);
;;   |         }
;; --- src/preprocessor/handler_abi.zig:304 (inlineOperand)
;;   |         pub inline fn inlineOperand(comptime limbs: u8, cursor: [*]const Item) Word {
;;   |             comptime if (limbs < 1 or limbs > tos_limb_count) {
;;   |                 @compileError("a fused operand occupies 1 to 4 inline limbs");
;;   |             };
;;   |             var parts: [tos_limb_count]u64 = @splat(0);
;;   |             inline for (0..limbs) |index| parts[index] = cursor[1 + index].push_inline.value;
;;   |             return fromLimbs(Word, parts[0], parts[1], parts[2], parts[3]);
;;   |         }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const v Word)
; inlineOperand(3, cursor): parts[0..3] from the schedule, the rest zero; fromLimbs.
(define-fun rebuilt () Word (concat #x0000000000000000 ((_ extract 191 128) v) ((_ extract 127 64) v) ((_ extract 63 0) v)))

;; ---- Hypotheses
; the builder picked 3 limbs: nothing of v lies above them
(assert (bvult v #x0000000000000001000000000000000000000000000000000000000000000000))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (= rebuilt v)))
(check-sat)
(exit)
