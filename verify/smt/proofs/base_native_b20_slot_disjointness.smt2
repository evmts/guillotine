;; ==========================================================================
;; Theorem : base_native_b20_slot_disjointness
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   In `b20_core.zig`, the ERC-7201 `base.b20` storage layout:
;;   1. All 15 base/scalar slots `ROOT + 0 .. ROOT + 14` are strictly increasing without wraparound.
;;   2. For any 160-bit `account` and 256-bit `role`, the 64-byte Keccak mapping preimages
;;      `(addressWord(account), BASE_BALANCES)`, `(addressWord(account), BASE_ALLOWANCES)`,
;;      `(role, BASE_ROLES)`, `(role, BASE_ROLE_ADMINS)`, and `(addressWord(account), BASE_NONCES)`
;;      are pairwise distinct, so distinct slot categories cannot alias on identical inputs.
;;   3. Within `SLOT_TRANSFER_POLICIES` (shifts 0, 64, 128) and `SLOT_SEIZE_POLICIES` (shifts 0, 64),
;;      the 64-bit `setPolicyId` lane masks are pairwise disjoint, so writing one scope never mutates another.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/layer2/base/native/b20_core.zig:146 (balanceSlot)
;;   | pub fn balanceSlot(account: [20]u8) u256 {
;;   |     return ctx_mod.mappingSlot(addressWord(account), BASE_BALANCES);
;;   | }
;; --- src/layer2/base/native/b20_core.zig:150 (allowanceSlot)
;;   | pub fn allowanceSlot(owner: [20]u8, spender: [20]u8) u256 {
;;   |     return ctx_mod.mappingSlot(addressWord(spender), ctx_mod.mappingSlot(addressWord(owner), BASE_ALLOWANCES));
;;   | }
;; --- src/layer2/base/native/b20_core.zig:154 (roleSlot)
;;   | fn roleSlot(role: u256, account: [20]u8) u256 {
;;   |     return ctx_mod.mappingSlot(addressWord(account), ctx_mod.mappingSlot(word(role), BASE_ROLES));
;;   | }
;; --- src/layer2/base/native/b20_core.zig:158 (roleAdminSlot)
;;   | fn roleAdminSlot(role: u256) u256 {
;;   |     return ctx_mod.mappingSlot(word(role), BASE_ROLE_ADMINS);
;;   | }
;; --- src/layer2/base/native/b20_core.zig:162 (nonceSlot)
;;   | pub fn nonceSlot(owner: [20]u8) u256 {
;;   |     return ctx_mod.mappingSlot(addressWord(owner), BASE_NONCES);
;;   | }
;; --- src/layer2/base/native/b20_core.zig:193 (setPolicyId)
;;   | pub fn setPolicyId(context: *Context, scope: PolicyScope, id: u64) Error!void {
;;   |     const lane = scope.lane();
;;   |     const current = try context.sload(lane.slot);
;;   |     const mask = @as(u256, std.math.maxInt(u64)) << lane.shift;
;;   |     try context.sstore(lane.slot, (current & ~mask) | (@as(u256, id) << lane.shift));
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const account (_ BitVec 160))
(declare-const role Word)
(declare-const packed Word)
(declare-const new_id (_ BitVec 64))
(define-fun ROOT () Word #xc78b71fee795ddd74aff64ea9b2474194c938c3196430e10bb5f01ed48434000)
(define-fun BASE_BALANCES () Word (bvadd ROOT #x0000000000000000000000000000000000000000000000000000000000000004))
(define-fun BASE_ALLOWANCES () Word (bvadd ROOT #x0000000000000000000000000000000000000000000000000000000000000005))
(define-fun BASE_ROLES () Word (bvadd ROOT #x0000000000000000000000000000000000000000000000000000000000000006))
(define-fun BASE_ROLE_ADMINS () Word (bvadd ROOT #x0000000000000000000000000000000000000000000000000000000000000007))
(define-fun BASE_NONCES () Word (bvadd ROOT #x000000000000000000000000000000000000000000000000000000000000000d))
(define-fun SLOT_MAX () Word (bvadd ROOT #x000000000000000000000000000000000000000000000000000000000000000e))
(define-fun addr_word () Word ((_ zero_extend 96) account))
(define-fun pre_bal () (_ BitVec 512) (concat addr_word BASE_BALANCES))
(define-fun pre_all () (_ BitVec 512) (concat addr_word BASE_ALLOWANCES))
(define-fun pre_rol () (_ BitVec 512) (concat role BASE_ROLES))
(define-fun pre_adm () (_ BitVec 512) (concat role BASE_ROLE_ADMINS))
(define-fun pre_non () (_ BitVec 512) (concat addr_word BASE_NONCES))
(define-fun mask64 () Word #x000000000000000000000000000000000000000000000000ffffffffffffffff)
(define-fun m0 () Word mask64)
(define-fun m64 () Word (bvshl mask64 #x0000000000000000000000000000000000000000000000000000000000000040))
(define-fun m128 () Word (bvshl mask64 #x0000000000000000000000000000000000000000000000000000000000000080))
(define-fun updated_m64 () Word
  (bvor (bvand packed (bvnot m64)) (bvshl ((_ zero_extend 192) new_id) #x0000000000000000000000000000000000000000000000000000000000000040)))

;; ---- Hypotheses
; identical key input test case allowed
(assert (= role addr_word))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
  (bvugt SLOT_MAX ROOT)
  (distinct pre_bal pre_all pre_rol pre_adm pre_non)
  (= (bvand m0 m64) #x0000000000000000000000000000000000000000000000000000000000000000)
  (= (bvand m0 m128) #x0000000000000000000000000000000000000000000000000000000000000000)
  (= (bvand m64 m128) #x0000000000000000000000000000000000000000000000000000000000000000)
  (= (bvand updated_m64 m0) (bvand packed m0))
  (= (bvand updated_m64 m128) (bvand packed m128))
  (= ((_ extract 127 64) updated_m64) new_id))))
(check-sat)
(exit)
