;; ==========================================================================
;; Theorem : eip6780_selfdestruct_balance_conservation
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit (bal_contract, bal_recipient) and Bool same_addr under EIP-6780
;;   when !created_in_tx:
;;   1) Balance overflow is detected iff bal_contract + bal_recipient >= 2^256 (when transferring
;;      a positive balance to a distinct recipient);
;;   2) When no overflow occurs, total wei bal_contract' + bal_recipient' == bal_contract + bal_recipient
;;      is strictly conserved;
;;   3) When same_addr is true, bal_contract is preserved unchanged and no overflow can occur.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/eips_and_hardforks/eips.zig:711 (handle_selfdestruct)
;;   |     pub fn handle_selfdestruct(
;;   |         self: Self,
;;   |         created_in_tx: bool,
;;   |         contract_address: primitives.Address,
;;   |         recipient: primitives.Address,
;;   |         self_destruct: anytype,
;;   |         database: anytype,
;;   |         journal: anytype,
;;   |         snapshot_id: anytype,
;;   |     ) !void {
;;   |         if (!self.is_eip_active(6780)) {
;;   |             // Without EIP-6780 (before Cancun): always mark for full destruction
;;   |             try self_destruct.mark_for_destruction(contract_address, recipient);
;;   |             return;
;;   |         }
;;   | 
;;   |         // EIP-6780: Only destroy if created in same transaction
;;   |         if (created_in_tx) {
;;   |             // Full destruction: transfer balance and mark for deletion
;;   |             try self_destruct.mark_for_destruction(contract_address, recipient);
;;   |         } else {
;;   |             // Only transfer balance, don't destroy the contract
;;   |             const contract_account = try database.get_account(contract_address.bytes);
;;   |             if (contract_account) |account| {
;;   |                 // A contract that names itself keeps its balance: nothing moves.
;;   |                 if (account.balance > 0 and !contract_address.equals(recipient)) {
;;   |                     const Account = @import("../storage/database_interface_account.zig").Account;
;;   |                     var recipient_account = (try database.get_account(recipient.bytes)) orelse Account.zero();
;;   |                     // A balance above 2^256 - 1 cannot exist. The SELFDESTRUCT halts
;;   |                     // its frame before it changes anything.
;;   |                     const credited = std.math.add(u256, recipient_account.balance, account.balance) catch return error.BalanceOverflow;
;;   | 
;;   |                     try journal.record_balance_change(snapshot_id, contract_address, account.balance);
;;   |                     try journal.record_balance_change(snapshot_id, recipient, recipient_account.balance);
;;   | 
;;   |                     var sender_account = account;
;;   |                     sender_account.balance = 0;
;;   |                     try database.set_account(contract_address.bytes, sender_account);
;;   | 
;;   |                     recipient_account.balance = credited;
;;   |                     try database.set_account(recipient.bytes, recipient_account);
;;   |                 }
;;   |             }
;;   |         }
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const bal_c Word)
(declare-const bal_r Word)
(declare-const same_addr Bool)
(define-fun transfers () Bool (and (bvugt bal_c #x0000000000000000000000000000000000000000000000000000000000000000) (not same_addr)))
(define-fun sum257 () (_ BitVec 257)
  (bvadd ((_ zero_extend 1) bal_r) ((_ zero_extend 1) bal_c)))
(define-fun ovf_check () Bool
  (and transfers (bvult (bvadd bal_r bal_c) bal_r)))
(define-fun exact_ovf () Bool
  (and transfers (= ((_ extract 256 256) sum257) #b1)))
(define-fun bal_c_after () Word (ite (and transfers (not ovf_check)) #x0000000000000000000000000000000000000000000000000000000000000000 bal_c))
(define-fun bal_r_after () Word (ite (and transfers (not ovf_check)) (bvadd bal_r bal_c) bal_r))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= ovf_check exact_ovf)
     (=> (not ovf_check)
         (= (bvadd ((_ zero_extend 1) bal_c_after) ((_ zero_extend 1) bal_r_after))
            sum257))
     (=> same_addr (and (not ovf_check) (= bal_c_after bal_c) (= bal_r_after bal_r))))))
(check-sat)
(exit)
