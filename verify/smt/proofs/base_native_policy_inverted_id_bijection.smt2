;; ==========================================================================
;; Theorem : base_native_policy_inverted_id_bijection
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 64-bit policy IDs `id`, `id1`, `id2` and well-formed Denim V3 normal IDs `n1`, `n2`
;;   (`idType(n) <= TYPE_INTERSECT = 3`):
;;   1. `inv(x) = x ^ (1 << 63)` is an involution (`inv(inv(id)) == id`) and bijection (`inv(id1) == inv(id2) => id1 == id2`).
;;   2. `inv(n1)` never collides with any well-formed normal ID `n2` (`inv(n1) != n2`), because `n2` has bit 63 clear
;;      while `inv(n1)` has bit 63 set.
;;   3. `baseId(.v3, inv(n1)) == n1` and `baseId(.v3, n1) == n1`, preserving `idType` exactly.
;;   4. Builtins `ALWAYS_ALLOW_ID` and `ALWAYS_BLOCK_ID` and their inversions are all 4 pairwise distinct.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/layer2/base/native/policy.zig:319 (idType)
;;   | fn idType(id: u64) u8 {
;;   |     return @intCast(id >> 56);
;;   | }
;; --- src/layer2/base/native/policy.zig:323 (baseId)
;;   | fn baseId(version: Version, id: u64) u64 {
;;   |     return if (version == .v3) id & ~INVERTED_BIT else id;
;;   | }
;; --- src/layer2/base/native/policy.zig:327 (isWellFormed)
;;   | fn isWellFormed(version: Version, id: u64) bool {
;;   |     const type_max = if (version == .v1) TYPE_ALLOWLIST else TYPE_INTERSECT;
;;   |     return idType(id) <= type_max;
;;   | }
;; --- src/layer2/base/native/policy.zig:262 (route)
;;   | fn route(context: *Context, tag: Tag, args: *const Arguments) Error![]const u8 {
;;   |     const id = args.uint64(0);
;;   |     const version = versionOf(context);
;;   |     switch (tag) {
;;   |         .create_policy, .create_policy_with_accounts, .create_composite_policy => {
;;   |             const created = try createPolicy(context, tag, args);
;;   |             return context.writeWord(ctx_mod.u256Word(created));
;;   |         },
;;   |         .stage_update_admin => try stageUpdateAdmin(context, id, args.address(1)),
;;   |         .finalize_update_admin => try finalizeUpdateAdmin(context, id),
;;   |         .renounce_admin => try renounceAdmin(context, id),
;;   |         .update_allowlist => try updateMembership(context, id, TYPE_ALLOWLIST, args),
;;   |         .update_blocklist => try updateMembership(context, id, TYPE_BLOCKLIST, args),
;;   |         .update_composite => try updateComposite(context, id, args.array),
;;   |         .is_authorized => return context.writeWord(ctx_mod.u256Word(@intFromBool(try isAuthorized(context, id, args.address(1))))),
;;   |         .policy_exists => return context.writeWord(ctx_mod.u256Word(@intFromBool(try policyExists(context, version, id)))),
;;   |         .policy_admin => return context.writeWord(ctx_mod.addressWord(try policyAdmin(context, version, id))),
;;   |         .pending_policy_admin => return context.writeWord(ctx_mod.addressWord(try pendingPolicyAdmin(context, version, id))),
;;   |         .min_composite_child_policies => return context.writeWord(ctx_mod.u256Word(CHILDREN_MIN)),
;;   |         .max_composite_child_policies => return context.writeWord(ctx_mod.u256Word(CHILDREN_MAX)),
;;   |         .composite_policy_child_ids => return compositePolicyChildIds(context, version, id),
;;   |         .inverted_policy_id => return context.writeWord(ctx_mod.u256Word(id ^ INVERTED_BIT)),
;;   |     }
;;   |     return &.{};
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const id (_ BitVec 64))
(declare-const id1 (_ BitVec 64))
(declare-const id2 (_ BitVec 64))
(declare-const n1 (_ BitVec 64))
(declare-const n2 (_ BitVec 64))
(define-fun INVERTED_BIT () (_ BitVec 64) #x8000000000000000)
(define-fun ALWAYS_ALLOW () (_ BitVec 64) #x0000000000000000)
(define-fun ALWAYS_BLOCK () (_ BitVec 64) #x0100000000000001)
(define-fun inv ((x (_ BitVec 64))) (_ BitVec 64) (bvxor x INVERTED_BIT))
(define-fun base_v3 ((x (_ BitVec 64))) (_ BitVec 64) (bvand x (bvnot INVERTED_BIT)))
(define-fun id_type ((x (_ BitVec 64))) (_ BitVec 8) ((_ extract 63 56) x))
(define-fun well_formed ((x (_ BitVec 64))) Bool (bvule (id_type x) #x03))

;; ---- Hypotheses
; n1 and n2 are well-formed normal policy IDs
(assert (and (well_formed n1) (well_formed n2)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
  (= (inv (inv id)) id)
  (=> (= (inv id1) (inv id2)) (= id1 id2))
  (not (= (inv n1) n2))
  (= (bvand n1 INVERTED_BIT) #x0000000000000000)
  (= (bvand (inv n1) INVERTED_BIT) INVERTED_BIT)
  (= (base_v3 n1) n1)
  (= (base_v3 (inv n1)) n1)
  (= (id_type (base_v3 (inv n1))) (id_type n1))
  (distinct ALWAYS_ALLOW ALWAYS_BLOCK (inv ALWAYS_ALLOW) (inv ALWAYS_BLOCK)))))
(check-sat)
(exit)
