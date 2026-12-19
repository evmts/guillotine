;; ==========================================================================
;; Theorem : database_hot_code_way_invalidation_exact
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 2-way `Database.hot_code` set states `(v0, a0, v1, a1)` with distinct live addresses
;;   and any target address `addr`:
;;   `invalidateHotCode` removes every matching entry in the set, preserves any distinct surviving
;;   entry, and never leaves a duplicate or stale match for `addr`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/storage/database.zig:354 (invalidateHotCode)
;;   |     inline fn invalidateHotCode(self: *Database, address: [20]u8) void {
;;   |         const set = &self.hot_code[codeSetIndex(address)];
;;   |         if (set[0]) |w0| {
;;   |             if (slot_key.bytesEqual(20, &w0.address, &address)) {
;;   |                 set[0] = set[1];
;;   |                 set[1] = null;
;;   |                 return;
;;   |             }
;;   |         }
;;   |         if (set[1]) |w1| {
;;   |             if (slot_key.bytesEqual(20, &w1.address, &address)) {
;;   |                 set[1] = null;
;;   |             }
;;   |         }
;;   |     }
;; --- src/storage/database.zig:374 (lookupHotAccountPtr)
;;   |     inline fn lookupHotAccountPtr(self: *const Database, address: [20]u8) ?*Account {
;;   |         const ep = self.accounts_epoch;
;;   |         if (self.hot_accounts[0].epoch == ep and slot_key.bytesEqual(20, &self.hot_accounts[0].address, &address)) {
;;   |             return self.hot_accounts[0].ptr;
;;   |         }
;;   |         if (self.hot_accounts[1].epoch == ep and slot_key.bytesEqual(20, &self.hot_accounts[1].address, &address)) {
;;   |             return self.hot_accounts[1].ptr;
;;   |         }
;;   |         return null;
;;   |     }
;; --- src/storage/database.zig:385 (rememberHotAccount)
;;   |     inline fn rememberHotAccount(self: *Database, address: [20]u8, ptr: *Account) void {
;;   |         const ep = self.accounts_epoch;
;;   |         if (self.hot_accounts[0].epoch == ep and slot_key.bytesEqual(20, &self.hot_accounts[0].address, &address)) {
;;   |             self.hot_accounts[0].ptr = ptr;
;;   |             return;
;;   |         }
;;   |         self.hot_accounts[1] = self.hot_accounts[0];
;;   |         self.hot_accounts[0] = .{ .address = address, .ptr = ptr, .epoch = ep };
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const v0 Bool)
(declare-const v1 Bool)
(declare-const a0 (_ BitVec 160))
(declare-const a1 (_ BitVec 160))
(declare-const addr (_ BitVec 160))
(define-fun hit0 () Bool (and v0 (= a0 addr)))
(define-fun hit1 () Bool (and (not hit0) v1 (= a1 addr)))
(define-fun v0_out () Bool (ite hit0 v1 v0))
(define-fun a0_out () (_ BitVec 160) (ite hit0 a1 a0))
(define-fun v1_out () Bool (ite (or hit0 hit1) false v1))
(define-fun a1_out () (_ BitVec 160) a1)

;; ---- Hypotheses
; distinct addresses when both ways are live
(assert (=> (and v0 v1) (not (= a0 a1))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
     (not (and v0_out (= a0_out addr)))
     (not (and v1_out (= a1_out addr)))
     (=> (and v0 (not (= a0 addr))) (or (and v0_out (= a0_out a0)) (and v1_out (= a1_out a0))))
     (=> (and v1 (not (= a1 addr))) (or (and v0_out (= a0_out a1)) (and v1_out (= a1_out a1)))))))
(check-sat)
(exit)
