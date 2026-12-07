;; ==========================================================================
;; Theorem : base_native_b20_allowance_no_underflow
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit `allowance` and `amount`:
;;   In `b20_core.transferFrom` / `transferFromV2` (dispatched by `b20_token.movement`):
;;   1. Unlimited approval (`allowance == maxInt(u256)`) is never rejected and remains `maxInt(u256)`.
;;   2. Finite approval with `allowance >= amount` is accepted and decrements without underflow
;;      (`allowance' == allowance - amount <= allowance` and `allowance' + amount == allowance`).
;;   3. Finite approval with `allowance < amount` is strictly rejected (`ERROR_INSUFFICIENT_ALLOWANCE`).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/layer2/base/native/b20_token.zig:821 (movement)
;;   | fn movement(context: *Context, tag: Tag, args: *const Arguments, privileged: bool) Error!?[]const u8 {
;;   |     const caller = context.caller;
;;   |     switch (tag) {
;;   |         .transfer, .transfer_with_memo => {
;;   |             if (versionOf(context) == .v1) {
;;   |                 try b20.ensureNotPaused(context, .transfer);
;;   |                 try b20.transferInner(context, caller, args.address(0), args.uint256(1), privileged);
;;   |             } else {
;;   |                 try b20.transferV2(context, args.address(0), args.uint256(1), privileged);
;;   |             }
;;   |             if (tag == .transfer_with_memo) try emitMemo(context, args.words[2]);
;;   |             return writeBool(context, true);
;;   |         },
;;   |         .transfer_from, .transfer_from_with_memo => {
;;   |             if (versionOf(context) == .v1) {
;;   |                 try b20.transferFrom(context, args.address(0), args.address(1), args.uint256(2), privileged);
;;   |             } else {
;;   |                 try b20.transferFromV2(context, args.address(0), args.address(1), args.uint256(2), privileged);
;;   |             }
;;   |             if (tag == .transfer_from_with_memo) try emitMemo(context, args.words[3]);
;;   |             return writeBool(context, true);
;;   |         },
;;   |         .approve => {
;;   |             try b20.approve(context, caller, args.address(0), args.uint256(1));
;;   |             return writeBool(context, true);
;;   |         },
;;   |         .mint, .mint_with_memo => {
;;   |             try b20.ensureNotPaused(context, .mint);
;;   |             if (!privileged) try b20.ensureRole(context, caller, b20.ROLE_MINT);
;;   |             try mint(context, args.address(0), args.uint256(1));
;;   |             if (tag == .mint_with_memo) try emitMemo(context, args.words[2]);
;;   |         },
;;   |         .burn, .burn_with_memo => {
;;   |             try b20.ensureNotPaused(context, .burn);
;;   |             try b20.ensureRole(context, caller, b20.ROLE_BURN);
;;   |             try b20.burnInner(context, caller, args.uint256(0));
;;   |             if (tag == .burn_with_memo) try emitMemo(context, args.words[1]);
;;   |         },
;;   |         .burn_blocked => {
;;   |             try b20.ensureNotPaused(context, .burn);
;;   |             if (!privileged) try b20.ensureRole(context, caller, b20.ROLE_BURN_BLOCKED);
;;   |             try b20.ensureBlocked(context, args.address(0));
;;   |             try b20.burnInner(context, args.address(0), args.uint256(1));
;;   |             const topics = [3][32]u8{ EVENT_BURNED_BLOCKED, addressWord(caller), addressWord(args.address(0)) };
;;   |             try context.emit(&topics, &word(args.uint256(1)));
;;   |         },
;;   |         .batch_mint => try batchMint(context, args, privileged),
;;   |         .seize_with_memo => try seize(context, args),
;;   |         else => return null,
;;   |     }
;;   |     return &.{};
;;   | }
;; --- src/layer2/base/native/b20_core.zig:329 (transferFrom)
;;   | pub fn transferFrom(context: *Context, from: [20]u8, to: [20]u8, amount: u256, privileged: bool) Error!void {
;;   |     try ensureNotPaused(context, .transfer);
;;   |     if (isZero(to)) return context.revertWord(ERROR_INVALID_RECEIVER, addressWord(to));
;;   |     if (isZero(from)) return context.revertWord(ERROR_INVALID_SENDER, addressWord(from));
;;   |     const caller = context.caller;
;;   |     const allowance = try context.sload(allowanceSlot(from, caller));
;;   |     const is_infinite = allowance == std.math.maxInt(u256);
;;   |     if (!is_infinite and allowance < amount) {
;;   |         return revertWords(context, ERROR_INSUFFICIENT_ALLOWANCE, &.{ addressWord(caller), word(allowance), word(amount) });
;;   |     }
;;   |     if (!privileged and !same(caller, from)) try ensurePolicy(context, .transfer_executor, caller);
;;   |     try transferInner(context, from, to, amount, privileged);
;;   |     if (!is_infinite) try context.sstore(allowanceSlot(from, caller), allowance - amount);
;;   | }
;; --- src/layer2/base/native/b20_core.zig:314 (transferFromV2)
;;   | pub fn transferFromV2(context: *Context, from: [20]u8, to: [20]u8, amount: u256, privileged: bool) Error!void {
;;   |     try ensureNotPaused(context, .transfer);
;;   |     if (receiverRejected(context, to)) return context.revertWord(ERROR_INVALID_RECEIVER, addressWord(to));
;;   |     if (isZero(from)) return context.revertWord(ERROR_INVALID_SENDER, addressWord(from));
;;   |     const caller = context.caller;
;;   |     const allowance = try context.sload(allowanceSlot(from, caller));
;;   |     const is_infinite = allowance == std.math.maxInt(u256);
;;   |     if (!is_infinite and allowance < amount) {
;;   |         return revertWords(context, ERROR_INSUFFICIENT_ALLOWANCE, &.{ addressWord(caller), word(allowance), word(amount) });
;;   |     }
;;   |     if (!privileged) try ensureTransferPolicies(context, from, to);
;;   |     try moveBalance(context, from, to, amount);
;;   |     if (!is_infinite) try context.sstore(allowanceSlot(from, caller), allowance - amount);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_LIA)

(declare-const allowance Int)
(declare-const amount Int)
(declare-const accepted Bool)
(declare-const allowance_next Int)
(define-fun MAX_U256 () Int 115792089237316195423570985008687907853269984665640564039457584007913129639935)
(define-fun is_infinite () Bool (= allowance MAX_U256))
(define-fun rejected () Bool (and (not is_infinite) (< allowance amount)))

;; ---- Hypotheses
; allowance and amount in u256 range
(assert (and (<= 0 allowance) (< allowance 115792089237316195423570985008687907853269984665640564039457584007913129639936) (<= 0 amount) (< amount 115792089237316195423570985008687907853269984665640564039457584007913129639936)))
; acceptance matches guard
(assert (= accepted (not rejected)))
; allowance transition on acceptance
(assert (=> accepted (= allowance_next (ite is_infinite allowance (- allowance amount)))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
  (=> is_infinite (and accepted (= allowance_next MAX_U256)))
  (=> (and (not is_infinite) (>= allowance amount))
      (and accepted
           (<= 0 allowance_next)
           (= allowance_next (- allowance amount))
           (<= allowance_next allowance)
           (= (+ allowance_next amount) allowance)))
  (=> (and (not is_infinite) (< allowance amount))
      (not accepted)))))
(check-sat)
(exit)
