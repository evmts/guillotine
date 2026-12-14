;; ==========================================================================
;; Theorem : eip4895_withdrawal_checked_balance_add
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit (balance, amount_wei):
;;   Both snapshot paths in tx_runner.applyWithdrawals delegate balance changes to creditWithdrawals.
;;   This helper skips zero-amount withdrawals unchanged, and for non-zero withdrawals
;;   uses checked u256 addition that either rejects overflow (`balance + amount >= 2^256`) or yields
;;   an exact wrap-free sum `next_balance > balance` with `next_balance - amount == balance`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/tx_runner.zig:1012 (applyWithdrawals)
;;   | pub fn applyWithdrawals(database: anytype, withdrawals: []const Withdrawal) TxError!void {
;;   |     if (withdrawals.len == 0) return;
;;   |     const DbT = @TypeOf(database.*);
;;   |     const has_snapshots = @hasDecl(DbT, "create_snapshot") and
;;   |         @hasDecl(DbT, "snapshot_depth") and
;;   |         @hasDecl(DbT, "revert_to_depth") and
;;   |         @hasDecl(DbT, "commit_to_depth");
;;   |     if (comptime has_snapshots) {
;;   |         const depth = database.snapshot_depth();
;;   |         _ = database.create_snapshot() catch return error.HostFailure;
;;   |         errdefer database.revert_to_depth(depth);
;;   |         try creditWithdrawals(database, withdrawals);
;;   |         database.commit_to_depth(depth);
;;   |         return;
;;   |     }
;;   |     if (comptime !@hasDecl(DbT, "create_snapshot") or !@hasDecl(DbT, "commit_snapshot") or
;;   |         !@hasDecl(DbT, "revert_to_snapshot")) return error.HostFailure;
;;   |
;;   |     const id = database.create_snapshot() catch return error.HostFailure;
;;   |     errdefer database.revert_to_snapshot(id) catch |err| {
;;   |         @import("log.zig").err("withdrawal rollback failed with {s}", .{@errorName(err)});
;;   |     };
;;   |     try creditWithdrawals(database, withdrawals);
;;   |     database.commit_snapshot(id) catch return error.HostFailure;
;;   | }
;; --- src/tx_runner.zig:1038 (creditWithdrawals)
;;   | fn creditWithdrawals(database: anytype, withdrawals: []const Withdrawal) TxError!void {
;;   |     for (withdrawals) |w| {
;;   |         if (w.amount_wei == 0) continue;
;;   |         var acc = (database.get_account(w.address.bytes) catch return error.HostFailure) orelse Account.zero();
;;   |         acc.balance = std.math.add(u256, acc.balance, w.amount_wei) catch return error.HostFailure;
;;   |         database.set_account(w.address.bytes, acc) catch return error.HostFailure;
;;   |     }
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const bal Word)
(declare-const amt Word)
(define-fun zero256 () Word #x0000000000000000000000000000000000000000000000000000000000000000)
(define-fun sum257 () (_ BitVec 257) (bvadd ((_ zero_extend 1) bal) ((_ zero_extend 1) amt)))
(define-fun ovf () Bool (= ((_ extract 256 256) sum257) #b1))
(define-fun next_bal () Word ((_ extract 255 0) sum257))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (=> (= amt zero256) (and (not ovf) (= next_bal bal)))
     (=> (and (not (= amt zero256)) (not ovf))
         (and (bvugt next_bal bal) (= (bvsub next_bal amt) bal))))))
(check-sat)
(exit)
