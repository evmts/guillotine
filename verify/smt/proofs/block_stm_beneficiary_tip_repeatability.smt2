;; ==========================================================================
;; Theorem : block_stm_beneficiary_tip_repeatability
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For any one earlier writer in the prefix, each accepted read includes exactly its
;;   final contribution. A nonzero late tip omitted from the first scan invalidates the attempt.
;; Notes   :
;;   get_account stores sumTips once per attempt and reset drops it. Model one writer
;;   at a time, excluding the transaction's own reward and local account writes. Assume
;;   stable account origin, no checked-add overflow, no pending estimates, and that each
;;   published nonzero reward marks its writer bit before final validation. For a visited
;;   writer check compares the observed value. For an unvisited marked writer validate
;;   rejects a nonzero contribution. Since a later balance read cannot add to the set,
;;   these two cases exhaust the prefix. This does not model scheduler liveness.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/block/speculative_db.zig:191 (get_account)
;;   |     pub fn get_account(self: *Self, addr: Addr) Error!?Account {
;;   |         const key: mv.Key = .{ .account = addr };
;;   |         const hash = mv.hashKey(key);
;;   |         const beneficiary = std.mem.eql(u8, &self.coinbase, &addr);
;;   |         if (beneficiary) self.read_coinbase_balance = true;
;;   |         const own = self.overlay.local(key, hash);
;;   |         var account: ?Account = null;
;;   |         var rewards = self.coinbase_reward;
;;   |         if (own) |v| {
;;   |             account = v.account;
;;   |         } else {
;;   |             const seen = try self.observeHashed(key, hash);
;;   |             account = if (seen.value) |v| v.account else self.baseAccount(addr);
;;   |             if (beneficiary) {
;;   |                 const tips = self.coinbase_tips orelse try self.sumTips(if (seen.origin) |v| v.tx_idx else 0);
;;   |                 self.coinbase_tips = tips;
;;   |                 rewards = std.math.add(u256, rewards, tips) catch {
;;   |                     self.note(error.DatabaseCorrupted);
;;   |                     return error.DatabaseCorrupted;
;;   |                 };
;;   |             }
;;   |         }
;;   |         if (beneficiary and rewards != 0) {
;;   |             var cb = account orelse Account.zero();
;;   |             cb.balance = std.math.add(u256, cb.balance, rewards) catch {
;;   |                 self.note(error.DatabaseCorrupted);
;;   |                 return error.DatabaseCorrupted;
;;   |             };
;;   |             return cb;
;;   |         }
;;   |         return account;
;;   |     }
;; --- src/block/speculative_db.zig:225 (sumTips)
;;   |     fn sumTips(self: *Self, from_tx: u32) Error!u256 {
;;   |         var tips: u256 = 0;
;;   |         if (from_tx >= self.tx_idx) return tips;
;;   |         if (self.tx_idx / 64 >= self.memory.stride) {
;;   |             var i: u32 = from_tx;
;;   |             while (i < self.tx_idx) : (i += 1) tips = try self.addTip(tips, i);
;;   |             return tips;
;;   |         }
;;   |         self.coinbase_reward_since = @min(self.coinbase_reward_since, from_tx);
;;   |         self.memory.note(mv.reward_scan, self.tx_idx);
;;   |         var word_idx: usize = from_tx / 64;
;;   |         const end_word: usize = (self.tx_idx - 1) / 64;
;;   |         while (word_idx <= end_word) : (word_idx += 1) {
;;   |             var bits = self.memory.reward_writers[word_idx].load(.seq_cst);
;;   |             if (word_idx == from_tx / 64) {
;;   |                 bits &= (~@as(u64, 0)) << @intCast(from_tx % 64);
;;   |             }
;;   |             if (word_idx == end_word and (self.tx_idx % 64) != 0) {
;;   |                 bits &= (@as(u64, 1) << @intCast(self.tx_idx % 64)) - 1;
;;   |             }
;;   |             while (bits != 0) {
;;   |                 const bit: u6 = @intCast(@ctz(bits));
;;   |                 bits &= bits - 1;
;;   |                 tips = try self.addTip(tips, @intCast(word_idx * 64 + bit));
;;   |             }
;;   |         }
;;   |         return tips;
;;   |     }
;; --- src/block/speculative_db.zig:80 (reset)
;;   |     pub fn reset(self: *Self, memory: *mv.MVMemory, base: *const Database, tx_idx: u32, coinbase: Addr) void {
;;   |         self.root_accounts.clearRetainingCapacity();
;;   |         self.scanned_storage_addrs.clearRetainingCapacity();
;;   |         self.designators.clearRetainingCapacity();
;;   |         self.reads.clearRetainingCapacity();
;;   |         self.overlay.clear();
;;   |         self.transient.clearRetainingCapacity();
;;   |         self.transient_index.clearRetainingCapacity();
;;   |         self.snapshots.clearRetainingCapacity();
;;   |         self.views.clearRetainingCapacity();
;;   |         _ = self.arena.reset(.retain_capacity);
;;   |         self.memory = memory;
;;   |         self.base = base;
;;   |         self.tx_idx = tx_idx;
;;   |         self.coinbase = coinbase;
;;   |         self.failure = null;
;;   |         self.dependency = null;
;;   |         self.alarm = null;
;;   |         self.incarnation = 0;
;;   |         self.read_coinbase_balance = false;
;;   |         self.coinbase_reward_since = std.math.maxInt(u32);
;;   |         self.coinbase_reward = 0;
;;   |         self.coinbase_tips = null;
;;   |         self.transient_start = 0;
;;   |         self.next_id = 1;
;;   |         self.scanned_accounts = false;
;;   |         self.wipe_seen = null;
;;   |     }
;; --- src/block/read_set.zig:13 (validate)
;;   | pub fn validate(db: *SpeculativeDb) !Verdict {
;;   |     if (db.scanned_accounts and
;;   |         !try db.memory.accountsUnchanged(db.allocator, db.tx_idx, &db.root_accounts)) return .invalid;
;;   |     var verdict: Verdict = .valid;
;;   |     var reads = db.reads.iterator();
;;   |     while (reads.next()) |r| switch (check(db, r.key_ptr.*, r.value_ptr.*)) {
;;   |         .valid => {},
;;   |         .pending => |writer| verdict = .{ .pending = writer },
;;   |         .invalid => return .invalid,
;;   |     };
;;   |     if (db.tx_idx / 64 < db.memory.stride) {
;;   |         if (db.coinbase_reward_since < db.tx_idx) {
;;   |             const start = db.coinbase_reward_since;
;;   |             var word_idx: usize = start / 64;
;;   |             const end_word: usize = (db.tx_idx - 1) / 64;
;;   |             while (word_idx <= end_word) : (word_idx += 1) {
;;   |                 var bits = db.memory.reward_writers[word_idx].load(.seq_cst);
;;   |                 if (word_idx == start / 64) {
;;   |                     bits &= (~@as(u64, 0)) << @intCast(start % 64);
;;   |                 }
;;   |                 if (word_idx == end_word and (db.tx_idx % 64) != 0) {
;;   |                     bits &= (@as(u64, 1) << @intCast(db.tx_idx % 64)) - 1;
;;   |                 }
;;   |                 while (bits != 0) {
;;   |                     const bit: u6 = @intCast(@ctz(bits));
;;   |                     bits &= bits - 1;
;;   |                     const i: u32 = @intCast(word_idx * 64 + bit);
;;   |                     const key: mv.Key = .{ .reward = i };
;;   |                     if (db.reads.contains(key)) continue;
;;   |                     switch (db.memory.read(key, db.tx_idx)) {
;;   |                         .base => {},
;;   |                         .estimate => |version| verdict = .{ .pending = version.tx_idx },
;;   |                         .value => |item| if (item.value.reward != 0) return .invalid,
;;   |                     }
;;   |                 }
;;   |             }
;;   |         }
;;   |     }
;;   |     // Existing ranges (including withdrawn histories) validate through their
;;   |     // individual observations above. Only new list entries can be phantoms.
;;   |     var scans = db.scanned_storage_addrs.iterator();
;;   |     while (scans.next()) |scan| {
;;   |         const addr = scan.key_ptr.*;
;;   |         var head = db.memory.storageWriters(addr);
;;   |         while (head) |writer| : (head = writer.previous) {
;;   |             if (writer == scan.value_ptr.*) break;
;;   |             if (writer.tx_idx >= db.tx_idx) continue;
;;   |             const key: mv.Key = .{ .storage_keys = .{ .addr = addr, .tx_idx = writer.tx_idx } };
;;   |             switch (db.memory.read(key, db.tx_idx)) {
;;   |                 .base => {},
;;   |                 .estimate => |version| verdict = .{ .pending = version.tx_idx },
;;   |                 .value => return .invalid,
;;   |             }
;;   |         }
;;   |     }
;;   |     return verdict;
;;   | }
;; --- src/block/read_set.zig:85 (same)
;;   | fn same(db: *const SpeculativeDb, key: mv.Key, before: ?mv.Value, after: ?mv.Value) bool {
;;   |     switch (key) {
;;   |         .account => |addr| {
;;   |             // An account write to the beneficiary absorbs the tips below it, so
;;   |             // the writer's index decides which tips a reader still adds.
;;   |             if (std.mem.eql(u8, &addr, &db.coinbase)) return false;
;;   |             const old: ?Account = if (before) |v| v.account else db.baseAccount(addr);
;;   |             const new: ?Account = if (after) |v| v.account else db.baseAccount(addr);
;;   |             return std.meta.eql(old, new);
;;   |         },
;;   |         .storage => |slot| {
;;   |             if (!unwiped(db, slot.addr)) return false;
;;   |             const old = if (before) |v| v.storage else db.baseStorage(slot.addr, slot.slot);
;;   |             const new = if (after) |v| v.storage else db.baseStorage(slot.addr, slot.slot);
;;   |             return old == new;
;;   |         },
;;   |         .reward => return (if (before) |v| v.reward else 0) == (if (after) |v| v.reward else 0),
;;   |         .designator => {
;;   |             const old = (before orelse return false).designator;
;;   |             const new = (after orelse return false).designator;
;;   |             return std.mem.eql(u8, &old, &new);
;;   |         },
;;   |         .code, .cleared, .storage_keys => return false,
;;   |     }
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const visited Bool)
(declare-const marked Bool)
(declare-const seen Word)
(declare-const finalTip Word)
(define-fun first () Word (ite visited seen (_ bv0 256)))
(define-fun accepted () Bool
  (ite visited (= seen finalTip) (or (not marked) (= finalTip (_ bv0 256)))))

;; ---- Hypotheses
; Nonzero final tips have a writer bit
(assert (or marked (= finalTip (_ bv0 256))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (=> accepted (= first finalTip))
     (=> (and (not visited) (distinct finalTip (_ bv0 256))) (not accepted)))))
(check-sat)
(exit)
