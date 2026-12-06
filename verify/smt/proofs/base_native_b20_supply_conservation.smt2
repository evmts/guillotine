;; ==========================================================================
;; Theorem : base_native_b20_supply_conservation
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit balances `(bal_a, bal_b, rest)` and `total_supply = bal_a + bal_b + rest`
;;   (without wraparound) and any 256-bit `amount`, `cap`:
;;   1. `b20_token.mint` checked addition (`supply + amount <= cap` without overflow, `bal_a + amount` without overflow)
;;      preserves `bal_a' + bal_b + rest == total_supply'` with zero wraparound.
;;   2. `b20_core.burnInner` checked subtraction (`bal_a >= amount` and `total_supply >= amount`)
;;      preserves `bal_a' + bal_b + rest == total_supply'` with zero underflow.
;;   3. `b20_core.moveBalance` for distinct accounts (`bal_a >= amount`, `bal_b + amount` without overflow)
;;      preserves `bal_a' + bal_b' + rest == total_supply` with zero wraparound, and self-transfer (`from == to`)
;;      preserves `bal_a` identically without overflow.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/layer2/base/native/b20_token.zig:645 (mint)
;;   | fn mint(context: *Context, to: [20]u8, amount: u256) Error!void {
;;   |     if (b20.receiverRejected(context, to)) return context.revertWord(b20.ERROR_INVALID_RECEIVER, addressWord(to));
;;   |     try b20.ensurePolicy(context, .mint_receiver, to);
;;   |     const supply = try context.sload(b20.SLOT_TOTAL_SUPPLY);
;;   |     const cap = try context.sload(b20.SLOT_SUPPLY_CAP);
;;   |     const attempted = std.math.add(u256, supply, amount) catch return b20.overflow(context);
;;   |     if (attempted > cap) return b20.revertWords(context, ERROR_SUPPLY_CAP_EXCEEDED, &.{ word(cap), word(attempted) });
;;   |     try context.sstore(b20.SLOT_TOTAL_SUPPLY, attempted);
;;   |     const balance = try b20.balanceOf(context, to);
;;   |     const updated = std.math.add(u256, balance, amount) catch return b20.overflow(context);
;;   |     try context.sstore(b20.balanceSlot(to), updated);
;;   |     try b20.emitTransfer(context, ZERO_ADDRESS, to, amount);
;;   | }
;; --- src/layer2/base/native/b20_core.zig:347 (burnInner)
;;   | pub fn burnInner(context: *Context, from: [20]u8, amount: u256) Error!void {
;;   |     const balance = try balanceOf(context, from);
;;   |     if (balance < amount) {
;;   |         return revertWords(context, ERROR_INSUFFICIENT_BALANCE, &.{ addressWord(from), word(balance), word(amount) });
;;   |     }
;;   |     try context.sstore(balanceSlot(from), balance - amount);
;;   |     const supply = try context.sload(SLOT_TOTAL_SUPPLY);
;;   |     if (supply < amount) return overflow(context);
;;   |     try context.sstore(SLOT_TOTAL_SUPPLY, supply - amount);
;;   |     try emitTransfer(context, from, ZERO_ADDRESS, amount);
;;   | }
;; --- src/layer2/base/native/b20_core.zig:277 (moveBalance)
;;   | pub fn moveBalance(context: *Context, from: [20]u8, to: [20]u8, amount: u256) Error!void {
;;   |     const from_balance = try balanceOf(context, from);
;;   |     if (from_balance < amount) {
;;   |         return revertWords(context, ERROR_INSUFFICIENT_BALANCE, &.{ addressWord(from), word(from_balance), word(amount) });
;;   |     }
;;   |     try context.sstore(balanceSlot(from), from_balance - amount);
;;   |     const to_balance = try balanceOf(context, to);
;;   |     const sum = @addWithOverflow(to_balance, amount);
;;   |     if (sum[1] != 0) return overflow(context);
;;   |     try context.sstore(balanceSlot(to), sum[0]);
;;   |     try emitTransfer(context, from, to, amount);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_LIA)

(declare-const bal_a Int)
(declare-const bal_b Int)
(declare-const rest Int)
(declare-const total_supply Int)
(declare-const amount Int)
(declare-const cap Int)
(define-fun U256_LIMIT () Int 115792089237316195423570985008687907853269984665640564039457584007913129639936)
(define-fun supply_m () Int (+ total_supply amount))
(define-fun bal_a_m () Int (+ bal_a amount))
(define-fun mint_ok () Bool
  (and (< supply_m U256_LIMIT)
       (<= supply_m cap)
       (< bal_a_m U256_LIMIT)))
(define-fun bal_a_b () Int (- bal_a amount))
(define-fun supply_b () Int (- total_supply amount))
(define-fun burn_ok () Bool
  (and (>= bal_a amount)
       (>= total_supply amount)))
(define-fun bal_a_t () Int (- bal_a amount))
(define-fun bal_b_t () Int (+ bal_b amount))
(define-fun transfer_ok () Bool
  (and (>= bal_a amount)
       (< bal_b_t U256_LIMIT)))
(define-fun self_after () Int (+ bal_a_t amount))

;; ---- Hypotheses
; all values in u256 range [0, 2^256)
(assert (and (<= 0 bal_a) (< bal_a 115792089237316195423570985008687907853269984665640564039457584007913129639936) (<= 0 bal_b) (< bal_b 115792089237316195423570985008687907853269984665640564039457584007913129639936) (<= 0 rest) (< rest 115792089237316195423570985008687907853269984665640564039457584007913129639936) (<= 0 total_supply) (< total_supply 115792089237316195423570985008687907853269984665640564039457584007913129639936) (<= 0 amount) (< amount 115792089237316195423570985008687907853269984665640564039457584007913129639936) (<= 0 cap) (< cap 115792089237316195423570985008687907853269984665640564039457584007913129639936)))
; supply conservation invariant
(assert (= total_supply (+ (+ bal_a bal_b) rest)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
  (=> mint_ok
      (and (<= 0 bal_a_m) (< bal_a_m U256_LIMIT)
           (<= 0 supply_m) (< supply_m U256_LIMIT)
           (>= bal_a_m bal_a)
           (>= supply_m total_supply)
           (= (+ (+ bal_a_m bal_b) rest) supply_m)))
  (=> burn_ok
      (and (<= 0 bal_a_b) (<= bal_a_b bal_a)
           (<= 0 supply_b) (<= supply_b total_supply)
           (= (+ (+ bal_a_b bal_b) rest) supply_b)))
  (=> transfer_ok
      (and (<= 0 bal_a_t) (<= bal_a_t bal_a)
           (<= 0 bal_b_t) (< bal_b_t U256_LIMIT) (>= bal_b_t bal_b)
           (= (+ (+ bal_a_t bal_b_t) rest) total_supply)))
  (=> (>= bal_a amount)
      (and (<= 0 bal_a_t)
           (< self_after U256_LIMIT)
           (= self_after bal_a))))))
(check-sat)
(exit)
