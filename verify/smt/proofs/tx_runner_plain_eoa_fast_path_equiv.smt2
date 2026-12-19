;; ==========================================================================
;; Theorem : tx_runner_plain_eoa_fast_path_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL address aliasing patterns among (from, to, coinbase), ALL non-negative
;;   256-bit pre-balances, upfront gas cost >= gas_fee + blob_fee, transfer `value`, and
;;   `coinbase_fee <= gas_fee`:
;;   the single-pass balance/pruning transition in `src/storage/database.zig:apply_plain_eoa_tx`
;;   (with `tx.from` having `next_nonce >= 1` and `to` having no code) produces the EXACT same
;;   post-balances and EIP-161 empty-account pruning decisions for every address as the
;;   sequential reference (upfront debit -> value debit/credit -> unused-gas refund ->
;;   coinbase tip -> EIP-161 empty-account pruning).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/storage/database.zig:1268 (apply_plain_eoa_tx)
;;   |     pub fn apply_plain_eoa_tx(
;;   |         self: *Database,
;;   |         from: [20]u8,
;;   |         to: [20]u8,
;;   |         coinbase: [20]u8,
;;   |         gas_plus_blob_fee: u256,
;;   |         value: u256,
;;   |         next_nonce: u64,
;;   |         coinbase_fee: u256,
;;   |     ) Error!bool {
;;   |         errdefer self.noteAllocationFailure();
;;   |         if (self.overlay_active or self.snapshots.items.len != 0) return false;
;;   |         if (self.cachedCode(to) != null) return false;
;;   | 
;;   |         const same_from_to = slot_key.bytesEqual(20, &from, &to);
;;   |         const same_from_cb = slot_key.bytesEqual(20, &from, &coinbase);
;;   |         const same_to_cb = slot_key.bytesEqual(20, &to, &coinbase);
;;   | 
;;   |         var fp_opt = self.lookupHotAccountPtr(from) orelse self.accounts.getPtr(from);
;;   |         var tp_opt = if (same_from_to) fp_opt else (self.lookupHotAccountPtr(to) orelse self.accounts.getPtr(to));
;;   |         if (tp_opt) |tp| {
;;   |             if (tp.has_code()) return false;
;;   |         }
;;   |         var cp_opt = if (same_from_cb) fp_opt else if (same_to_cb) tp_opt else (self.lookupHotAccountPtr(coinbase) orelse self.accounts.getPtr(coinbase));
;;   | 
;;   |         const from_bal = if (fp_opt) |fp| fp.balance else 0;
;;   |         const total_debit = gas_plus_blob_fee + (if (same_from_to) @as(u256, 0) else value);
;;   |         if (from_bal < total_debit) return false;
;;   |         var from_after = from_bal - total_debit;
;;   |         if (same_from_cb and coinbase_fee > 0) {
;;   |             from_after = std.math.add(u256, from_after, coinbase_fee) catch return false;
;;   |         }
;;   | 
;;   |         var to_after: u256 = 0;
;;   |         const touch_to_write = !same_from_to and (value > 0 or (same_to_cb and coinbase_fee > 0));
;;   |         if (touch_to_write) {
;;   |             var tb = if (tp_opt) |tp| tp.balance else 0;
;;   |             if (value > 0) tb = std.math.add(u256, tb, value) catch return false;
;;   |             if (same_to_cb and coinbase_fee > 0) tb = std.math.add(u256, tb, coinbase_fee) catch return false;
;;   |             to_after = tb;
;;   |         }
;;   | 
;;   |         var cb_after: u256 = 0;
;;   |         const touch_cb_write = !same_from_cb and !same_to_cb and coinbase_fee > 0;
;;   |         if (touch_cb_write) {
;;   |             const cbb = if (cp_opt) |cp| cp.balance else 0;
;;   |             cb_after = std.math.add(u256, cbb, coinbase_fee) catch return false;
;;   |         }
;;   |         const delete_to = !same_from_to and !touch_to_write and (tp_opt != null and tp_opt.?.is_empty());
;;   |         const delete_cb = !same_from_cb and !same_to_cb and !touch_cb_write and (cp_opt != null and cp_opt.?.is_empty());
;;   | 
;;   |         const new_entries: u32 = @as(u32, @intFromBool(fp_opt == null)) +
;;   |             @as(u32, @intFromBool(touch_to_write and tp_opt == null)) +
;;   |             @as(u32, @intFromBool(touch_cb_write and cp_opt == null));
;;   |         if (new_entries > 0) {
;;   |             // Only grow when inserting absent accounts; re-fetch interior pointers after potential rehash.
;;   |             const cap = self.accounts.capacity();
;;   |             try self.accounts.ensureUnusedCapacity(new_entries);
;;   |             if (self.accounts.capacity() != cap) self.bumpAccountsEpoch();
;;   |             fp_opt = self.accounts.getPtr(from);
;;   |             tp_opt = if (same_from_to) fp_opt else self.accounts.getPtr(to);
;;   |             cp_opt = if (same_from_cb) fp_opt else if (same_to_cb) tp_opt else self.accounts.getPtr(coinbase);
;;   |         }
;;   | 
;;   |         // All preconditions & overflow checks passed — mutate in place atomically.
;;   |         if (fp_opt) |fp| {
;;   |             fp.balance = from_after;
;;   |             fp.nonce = next_nonce;
;;   |         } else {
;;   |             self.notePrecompileAccount(from);
;;   |             const fe = self.accounts.getOrPutAssumeCapacity(from);
;;   |             var acc = Account.zero();
;;   |             acc.balance = from_after;
;;   |             acc.nonce = next_nonce;
;;   |             fe.value_ptr.* = acc;
;;   |         }
;;   | 
;;   |         if (touch_to_write) {
;;   |             if (tp_opt) |tp| {
;;   |                 tp.balance = to_after;
;;   |             } else {
;;   |                 self.notePrecompileAccount(to);
;;   |                 const te = self.accounts.getOrPutAssumeCapacity(to);
;;   |                 var acc = Account.zero();
;;   |                 acc.balance = to_after;
;;   |                 te.value_ptr.* = acc;
;;   |             }
;;   |         }
;;   | 
;;   |         if (touch_cb_write) {
;;   |             if (cp_opt) |cp| {
;;   |                 cp.balance = cb_after;
;;   |                 self.rememberHotAccount(coinbase, cp);
;;   |             } else {
;;   |                 self.notePrecompileAccount(coinbase);
;;   |                 const ce = self.accounts.getOrPutAssumeCapacity(coinbase);
;;   |                 var acc = Account.zero();
;;   |                 acc.balance = cb_after;
;;   |                 ce.value_ptr.* = acc;
;;   |                 self.rememberHotAccount(coinbase, ce.value_ptr);
;;   |             }
;;   |         }
;;   | 
;;   |         if (delete_to) try self.delete_account(to);
;;   |         if (delete_cb) try self.delete_account(coinbase);
;;   |         return true;
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_LIA)

(declare-const same_ft Bool)
(declare-const same_fc Bool)
(declare-const same_tc Bool)
; Pre-state balances for distinct address slots A=from, B=to (when !same_ft), C=coinbase (when !same_fc && !same_tc)
(declare-const bal_a Int)
(declare-const bal_b Int)
(declare-const bal_c Int)
(declare-const b_empty_pre Bool)
(declare-const c_empty_pre Bool)
(declare-const upfront_gas Int)
(declare-const gas_fee Int)
(declare-const blob_fee Int)
(declare-const value Int)
(declare-const cb_fee Int)
(define-fun U256MAX () Int 115792089237316195423570985008687907853269984665640564039457584007913129639935)
(define-fun refund_gas () Int (- upfront_gas gas_fee))

; Sequential reference execution over distinct slots (A, B, C):
; Step 1: debit upfront_gas + blob_fee from A
(define-fun r1_a () Int (- bal_a (+ upfront_gas blob_fee)))
; Step 2: transfer value A -> to
(define-fun r2_a () Int (ite same_ft r1_a (- r1_a value)))
(define-fun r2_b () Int (ite same_ft bal_b (+ bal_b value)))
; Step 3: refund unused gas to A
(define-fun r3_a () Int (+ r2_a refund_gas))
; Step 4: credit cb_fee to coinbase
(define-fun ref_a () Int (ite same_fc (+ r3_a cb_fee) r3_a))
(define-fun ref_b () Int (ite (and (not same_ft) same_tc) (+ r2_b cb_fee) r2_b))
(define-fun ref_c () Int (ite (and (not same_fc) (not same_tc)) (+ bal_c cb_fee) bal_c))
; EIP-161 pruning: A has next_nonce >= 1 (never empty); B pruned iff !same_ft && b_empty_pre && value==0 && !(same_tc && cb_fee>0);
; C pruned iff !same_fc && !same_tc && c_empty_pre && cb_fee==0.
(define-fun ref_del_b () Bool (and (not same_ft) b_empty_pre (= ref_b 0)))
(define-fun ref_del_c () Bool (and (not same_fc) (not same_tc) c_empty_pre (= ref_c 0)))

; Single-pass apply_plain_eoa_tx:
(define-fun total_debit () Int (+ (+ gas_fee blob_fee) (ite same_ft 0 value)))
(define-fun opt_a () Int (+ (- bal_a total_debit) (ite (and same_fc (> cb_fee 0)) cb_fee 0)))
(define-fun touch_to_write () Bool (and (not same_ft) (or (> value 0) (and same_tc (> cb_fee 0)))))
(define-fun opt_b () Int
  (ite touch_to_write
    (+ (+ bal_b (ite (> value 0) value 0)) (ite (and same_tc (> cb_fee 0)) cb_fee 0))
    bal_b))
(define-fun touch_cb_write () Bool (and (not same_fc) (not same_tc) (> cb_fee 0)))
(define-fun opt_c () Int (ite touch_cb_write (+ bal_c cb_fee) bal_c))
(define-fun opt_del_b () Bool (and (not same_ft) (not touch_to_write) b_empty_pre))
(define-fun opt_del_c () Bool (and (not same_fc) (not same_tc) (not touch_cb_write) c_empty_pre))

;; ---- Hypotheses
; aliasing transitivity
(assert (and (=> (and same_ft same_fc) same_tc) (=> (and same_ft same_tc) same_fc) (=> (and same_fc same_tc) same_ft)))
; non-negative fees, upfront >= gas_fee >= cb_fee, sender covers upfront + blob + value
(assert (and (<= 0 gas_fee) (<= gas_fee upfront_gas) (<= 0 cb_fee) (<= cb_fee gas_fee) (<= 0 blob_fee) (<= 0 value) (<= (+ (+ upfront_gas blob_fee) value) bal_a)))
; pre-balances in [0, U256MAX] and empty accounts have zero balance
(assert (and (<= 0 bal_a) (<= bal_a U256MAX) (<= 0 bal_b) (<= bal_b U256MAX) (<= 0 bal_c) (<= bal_c U256MAX) (=> b_empty_pre (= bal_b 0)) (=> c_empty_pre (= bal_c 0))))
; post-balances do not overflow u256
(assert (and (<= opt_a U256MAX) (<= opt_b U256MAX) (<= opt_c U256MAX)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= opt_a ref_a) (= opt_b ref_b) (= opt_c ref_c) (= opt_del_b ref_del_b) (= opt_del_c ref_del_c))))
(check-sat)
(exit)
