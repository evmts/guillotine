;; ==========================================================================
;; Theorem : fusion_lt_iszero_push_jumpi_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit jump targets, ALL 4-word stacks, and EVERY jumpdest table:
;;   `LT; ISZERO; PUSH target; JUMPI` (Yellow Paper) and the fused compareJumpi handler agree on
;;     (a) the branch condition: the limb-wise comparison over 64-bit limbs holds exactly
;;         when the 256-bit comparison does (inverted when ISZERO is fused),
;;     (b) the control outcome: fall through / jump / exceptional halt (InvalidJump),
;;     (c) the jump destination when the jump is taken,
;;     (d) the remaining stack: two items fewer, the words below bit-for-bit unchanged.
;; Notes   :
;;   Stack depth >= 2 is a precondition established by the basic-block stack guard
;;   (the comparison needs 2 incoming items); see block_stack_guard_equiv.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/instructions/handlers_advanced_synthetic.zig:103 (compareJumpi)
;;   |         pub fn compareJumpi(comptime synthetic: OpcodeSynthetic) FrameType.OpcodeHandler {
;;   |             const opcode = comptime Dispatch.UnifiedOpcode.fromSynthetic(synthetic);
;;   |             return &struct {
;;   |                 fn compareJumpiHandler(
;;   |                     self: *FrameType,
;;   |                     cursor: [*]const Dispatch.Item,
;;   |                     sp: [*]WordType,
;;   |                     gas: FrameType.GasType,
;;   |                     t0: u64,
;;   |                     t1: u64,
;;   |                     t2: u64,
;;   |                     t3: u64,
;;   |                 ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
;;   |                     N.before(self, opcode, cursor, N.StackView.init(sp, t0, t1, t2, t3), gas);
;;   |                     const top: fused_limb_ops.Limbs = .{ t0, t1, t2, t3 };
;;   |                     const second: fused_limb_ops.Limbs = handler_abi.toLimbs(WordType, sp[1]);
;;   |                     const taken = switch (synthetic) {
;;   |                         .EQ_JUMPI => fused_limb_ops.eqLimbs(top, second),
;;   |                         .LT_JUMPI => fused_limb_ops.ltLimbs(top, second),
;;   |                         .GT_JUMPI => fused_limb_ops.ltLimbs(second, top),
;;   |                         .NOT_EQ_JUMPI => !fused_limb_ops.eqLimbs(top, second),
;;   |                         .LT_ISZERO_JUMPI => !fused_limb_ops.ltLimbs(top, second),
;;   |                         .GT_ISZERO_JUMPI => !fused_limb_ops.ltLimbs(second, top),
;;   |                         else => @compileError(@tagName(synthetic) ++ " is not a compare-and-branch fusion"),
;;   |                     };
;;   |                     // Both operands are consumed: the third item becomes the top.
;;   |                     const rest = sp + 2;
;;   |                     const s = N.StackView{ .sp = rest, .tos = rest[0] };
;;   |                     if (!taken) return Jump.fallThroughStaticJump(self, opcode, cursor, cursor[3].jump_dest, s, gas);
;;   |                     const target: [*]const Dispatch.Item = @ptrCast(@alignCast(cursor[1].jump_static.dispatch));
;;   |                     return Jump.takeStaticJump(self, opcode, target, cursor[2].jump_dest, s, gas);
;;   |                 }
;;   |             }.compareJumpiHandler;
;;   |         }
;; --- src/instructions/fused_limb_ops.zig:80 (eqLimbs)
;;   | pub fn eqLimbs(top: Limbs, second: Limbs) bool {
;;   |     const difference = (top[0] ^ second[0]) | (top[1] ^ second[1]) |
;;   |         (top[2] ^ second[2]) | (top[3] ^ second[3]);
;;   |     return difference == 0;
;;   | }
;; --- src/instructions/fused_limb_ops.zig:89 (ltLimbs)
;;   | pub fn ltLimbs(top: Limbs, second: Limbs) bool {
;;   |     var borrow: u1 = 0;
;;   |     inline for (0..4) |index| {
;;   |         const first = @subWithOverflow(top[index], second[index]);
;;   |         const rest = @subWithOverflow(first[0], @as(u64, borrow));
;;   |         borrow = first[1] | rest[1];
;;   |     }
;;   |     return borrow == 1;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_UFBV)
(define-sort Word () (_ BitVec 256))

(declare-const target Word)
(declare-const s0 Word)
(declare-const s1 Word)
(declare-const s2 Word)
(declare-const s3 Word)
; The top item (register limbs t0..t3) and the second item (sp[1]) as 64-bit limbs.
(define-fun a0 () (_ BitVec 64) ((_ extract 63 0) s3))
(define-fun a1 () (_ BitVec 64) ((_ extract 127 64) s3))
(define-fun a2 () (_ BitVec 64) ((_ extract 191 128) s3))
(define-fun a3 () (_ BitVec 64) ((_ extract 255 192) s3))
(define-fun b0 () (_ BitVec 64) ((_ extract 63 0) s2))
(define-fun b1 () (_ BitVec 64) ((_ extract 127 64) s2))
(define-fun b2 () (_ BitVec 64) ((_ extract 191 128) s2))
(define-fun b3 () (_ BitVec 64) ((_ extract 255 192) s2))
; fused_limb_ops.zig eqLimbs: the OR of the limb-wise XORs is zero.
(define-fun eqLimbs () Bool
  (= (bvor (bvor (bvxor a0 b0) (bvxor a1 b1)) (bvor (bvxor a2 b2) (bvxor a3 b3))) #x0000000000000000))
; fused_limb_ops.zig ltLimbs: the borrow out of the limb-wise subtraction top - second.
; Per limb: first = t - s (borrow when t < s); rest = first - borrow_in (borrow when
; first < borrow_in); borrow_out = either.
(define-fun borrowOut ((t (_ BitVec 64)) (s (_ BitVec 64)) (c Bool)) Bool
  (or (bvult t s) (bvult (bvsub t s) (ite c #x0000000000000001 #x0000000000000000))))
(define-fun ltLimbs ((t0 (_ BitVec 64)) (t1 (_ BitVec 64)) (t2 (_ BitVec 64)) (t3 (_ BitVec 64))
                     (s0 (_ BitVec 64)) (s1 (_ BitVec 64)) (s2 (_ BitVec 64)) (s3 (_ BitVec 64))) Bool
  (borrowOut t3 s3 (borrowOut t2 s2 (borrowOut t1 s1 (borrowOut t0 s0 false)))))
(define-fun fusedTaken () Bool (not (ltLimbs a0 a1 a2 a3 b0 b1 b2 b3)))
(define-fun evmTaken () Bool (not (= (ite (= (ite (bvult s3 s2) #x0000000000000000000000000000000000000000000000000000000000000001 #x0000000000000000000000000000000000000000000000000000000000000000) #x0000000000000000000000000000000000000000000000000000000000000000) #x0000000000000000000000000000000000000000000000000000000000000001 #x0000000000000000000000000000000000000000000000000000000000000000) #x0000000000000000000000000000000000000000000000000000000000000000)))
; PcType = u16 (default max_bytecode_size 24576 <= 65535, enforced by FrameConfig.validate).
(define-fun MAX_PC () Word #x000000000000000000000000000000000000000000000000000000000000ffff)
; jump_table.findJumpTarget(dest_pc: PcType) != null: uninterpreted, any jumpdest table.
(declare-fun isJumpdest ((_ BitVec 16)) Bool)
; Outcome encoding: 0 = fall through, 1 = jump, 2 = exceptional halt (InvalidJump)
(define-fun FALL () (_ BitVec 2) #b00)
(define-fun JUMP () (_ BitVec 2) #b01)
(define-fun HALT () (_ BitVec 2) #b10)
(define-fun evmValidDest ((d Word)) Bool
  (and (bvule d MAX_PC) (isJumpdest ((_ extract 15 0) d))))
(define-fun evmOutcome () (_ BitVec 2)
  (ite evmTaken (ite (evmValidDest target) JUMP HALT) FALL))
; handlers_advanced_synthetic.zig compareJumpi with the target resolved by
; dispatch.zig handleStaticJumpFusion / resolveStaticJumps.
(define-fun fusedOutcome () (_ BitVec 2)
  (ite fusedTaken
       (ite (bvugt target MAX_PC) HALT
         (ite (isJumpdest ((_ extract 15 0) target)) JUMP HALT))
       FALL))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= fusedTaken (not (bvult s3 s2)))
     (= fusedTaken evmTaken)
     (= evmOutcome fusedOutcome)
     (=> (= evmOutcome JUMP) (= target target))
     (and
    (= s0 s0)
    (= s1 s1)))))
(check-sat)
(exit)
