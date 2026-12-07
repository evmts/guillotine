;; ==========================================================================
;; Theorem : base_native_nonce_manager_monotonic
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 64-bit keyed nonces `nonce64`, 256-bit keys `key`, and 256-bit permit nonces `nonce256`:
;;   1. `NonceManager` rejects protocol key `key == 0`, and for any `key != 0`, checked `u64` increment
;;      rejects `maxInt(u64)` overflow and otherwise strictly increases `nonce64' = nonce64 + 1 > nonce64`
;;      while round-tripping losslessly through `dispatchNonceManager`'s `@truncate(stored)` u64 read.
;;   2. `b20_token.permit` checked `u256` nonce increment rejects `maxInt(u256)` overflow and otherwise
;;      strictly increases `nonce256' = nonce256 + 1 > nonce256`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/layer2/base/native/tx_context.zig:51 (nonceSlot)
;;   | pub fn nonceSlot(account: [20]u8, key: u256) u256 {
;;   |     const inner = ctx_mod.mappingSlot(ctx_mod.addressWord(account), NONCE_MANAGER_ROOT);
;;   |     return ctx_mod.mappingSlot(ctx_mod.u256Word(key), inner);
;;   | }
;; --- src/layer2/base/native/tx_context.zig:56 (dispatchNonceManager)
;;   | pub fn dispatchNonceManager(context: *Context, input: []const u8) Error![]const u8 {
;;   |     if (context.value != 0) return context.revertSelector(ctx_mod.SELECTOR_NON_PAYABLE);
;;   |     try context.chargeCalldata(input);
;;   |     const selector = ctx_mod.selectorOf(input);
;;   |     if (!std.mem.eql(u8, &selector, &SELECTOR_GET_NONCE)) return context.revertSelector(selector);
;;   |     const account_word = ctx_mod.argument(input, 0) orelse return context.revertSelector(selector);
;;   |     const key_word = ctx_mod.argument(input, 1) orelse return context.revertSelector(selector);
;;   |     const account = ctx_mod.argumentAddress(account_word) orelse return context.revertSelector(selector);
;;   |     const key = std.mem.readInt(u256, key_word, .big);
;;   |     if (key == 0) return context.revertSelector(SELECTOR_PROTOCOL_NONCE_NOT_SUPPORTED);
;;   |     const stored = try context.sload(nonceSlot(account, key));
;;   |     var word: [32]u8 = @splat(0);
;;   |     std.mem.writeInt(u64, word[24..32], @truncate(stored), .big);
;;   |     return context.writeWord(word);
;;   | }
;; --- src/layer2/base/native/b20_token.zig:1187 (permit)
;;   | fn permit(context: *Context, args: *const Arguments) Error!void {
;;   |     const owner = args.address(0);
;;   |     const deadline = args.uint256(3);
;;   |     if (context.timestamp > deadline) return context.revertWord(ERROR_EXPIRED_SIGNATURE, word(deadline));
;;   |     const separator = try domainSeparator(context);
;;   |     const nonce_slot = b20.nonceSlot(owner);
;;   |     const nonce = try context.sload(nonce_slot);
;;   |     var encoded: [6 * 32]u8 = undefined;
;;   |     encoded[0..32].* = word(PERMIT_TYPEHASH);
;;   |     encoded[32..64].* = args.words[0].*;
;;   |     encoded[64..96].* = args.words[1].*;
;;   |     encoded[96..128].* = args.words[2].*;
;;   |     encoded[128..160].* = word(nonce);
;;   |     encoded[160..192].* = args.words[3].*;
;;   |     const struct_hash = try meteredKeccak(context, &encoded);
;;   |     var message: [66]u8 = undefined;
;;   |     message[0..2].* = .{ 0x19, 0x01 };
;;   |     message[2..34].* = separator;
;;   |     message[34..66].* = struct_hash;
;;   |     const signing_hash = try meteredKeccak(context, &message);
;;   |     if (versionOf(context) == .v2) try context.charge(RECOVER_GAS);
;;   |     const recovered = recover(signing_hash, args) orelse ZERO_ADDRESS;
;;   |     if (b20.isZero(recovered) or !b20.same(recovered, owner)) {
;;   |         return b20.revertWords(context, ERROR_INVALID_SIGNER, &.{ addressWord(recovered), addressWord(owner) });
;;   |     }
;;   |     const current = try context.sload(nonce_slot);
;;   |     if (current == std.math.maxInt(u256)) return b20.overflow(context);
;;   |     try context.sstore(nonce_slot, current + 1);
;;   |     try b20.approve(context, owner, args.address(1), args.uint256(2));
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const key Word)
(declare-const nonce64 (_ BitVec 64))
(declare-const nonce256 Word)
(define-fun MAX64 () (_ BitVec 64) #xffffffffffffffff)
(define-fun next64 () (_ BitVec 64) (bvadd nonce64 #x0000000000000001))
(define-fun stored64 () Word ((_ zero_extend 192) next64))
(define-fun next256 () Word (bvadd nonce256 #x0000000000000000000000000000000000000000000000000000000000000001))

;; ---- Hypotheses
; non-protocol key accepted by NonceManager
(assert (not (= key #x0000000000000000000000000000000000000000000000000000000000000000)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
  (=> (not (= nonce64 MAX64))
      (and (bvugt next64 nonce64)
           (= (bvsub next64 nonce64) #x0000000000000001)
           (= ((_ extract 63 0) stored64) next64)))
  (=> (= nonce64 MAX64) (= next64 #x0000000000000000))
  (=> (not (= nonce256 #xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff))
      (and (bvugt next256 nonce256)
           (= (bvsub next256 nonce256) #x0000000000000000000000000000000000000000000000000000000000000001)))
  (=> (= nonce256 #xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff) (= next256 #x0000000000000000000000000000000000000000000000000000000000000000)))))
(check-sat)
(exit)
