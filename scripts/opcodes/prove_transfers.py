"""Alias partitions, overflow admission, and tracker rollback."""

from prove_admission import U256, WORDS
from prove_paths import required
from prove_words import prove, source


def payments(db, tx, evm):
    required(db, "const total_debit = gas_plus_blob_fee + (if (same_from_to) @as(u256, 0) else value);")
    required(db, "if (same_from_cb and coinbase_fee > 0) { "
                 "from_after = std.math.add(u256, from_after, coinbase_fee) catch return false;")
    required(db, "if (value > 0) tb = std.math.add(u256, tb, value) catch return false; "
                 "if (same_to_cb and coinbase_fee > 0) tb = std.math.add(u256, tb, coinbase_fee) catch return false;")
    required(db, "const touch_cb_write = !same_from_cb and !same_to_cb and coinbase_fee > 0;")
    # x gas fee, y value transferred, z tip already included in x. Compare
    # role deltas after coalescing addresses to a sequential debit and two
    # credits, allowing zero fees and zero value. Overflow checked below.
    scope = f"(and {WORDS} (<= z x) (< (+ x y) {U256}))"
    for to, cb in [(1, 2), (0, 2), (1, 0), (1, 1), (0, 0)]:
        sender = f"(- 0 x {'y' if to else '0'})"
        if cb == 0:
            sender = f"(+ {sender} z)"
        target = ("(+ y z)" if cb == 1 else "y") if to else "0"
        beneficiary = "z" if cb == 2 else "0"
        checks = []
        for i, delta in enumerate((sender, target, beneficiary)):
            sequential = f"(+ {'(- 0 x y)' if i==0 else '0'} {'y' if i==to else '0'} {'z' if i==cb else '0'})"
            checks.append(f"(= {delta} {sequential})")
        checks.append(f"(= (+ {sender} {target} {beneficiary}) (- z x))")
        prove(f"balance deltas for sender 0 target {to} coinbase {cb}",
              f"(and {' '.join(checks)})", scope, integer=True)
    required(tx, "if (!(db.credit_balance(vm.block_info.coinbase.bytes, fee) catch return error.HostFailure)) "
                 "{ return error.HostFailure; }")
    required(tx, "errdefer db.revert_to_depth(depth);")
    required(db, "const next_bal = std.math.add(u256, ptr.balance, delta) catch return false;")
    required(db, "const next_bal = std.math.add(u256, slot.value_ptr.balance, delta) catch return false;")
    required(evm, "if (from.equals(to)) return;")
    required(evm, "const credited = std.math.add(u256, to_account.balance, value) catch return error.BalanceOverflow; "
                  "try self.journal.record_balance_change(snapshot_id, from, from_account.balance);")
    # x beneficiary balance, y prior transfer to that same address, z fee.
    prove("sequential credits admitted exactly when both fit", f"""
        (= (and (< (+ x y) {U256}) (< (+ x y z) {U256}))
           (<= (+ y z) (- {U256-1} x)))""", WORDS, integer=True)
    prove("historical wrapping fee credit", f"(= (mod (+ x y z) {U256}) (+ x y z))",
          f"(and {WORDS} (= x {U256-42007}) (= y 7) (= z 42000))",
          negative=True, integer=True)


def trackers(evm):
    created = source("storage/created_contracts.zig")
    destruct = source("storage/self_destruct.zig")
    required(evm, "self.created_contracts.deinit(); self.self_destruct.deinit();")
    required(created, "self.created.deinit(self.allocator);")
    required(destruct, "self.destructions.deinit(self.allocator); self.replaced.deinit(self.allocator);")
    required(created, "if (mark >= self.created.count()) return; self.created.shrinkRetainingCapacity(mark);")
    required(destruct, "const target_count = @min(mark.count, self.destructions.count());")
    required(destruct, "const entry = self.replaced.items[self.replaced.items.len - 1]; "
                       "self.replaced.items.len -= 1; "
                       "if (entry.index < target_count) self.destructions.values()[entry.index] = entry.recipient;")
    # x checkpoint, y size, z index. The shared retained prefix is exactly
    # the restoration domain, including the defensive out-of-range mark.
    prove("creation and destruction retain the same ordered prefix", """
        (let ((creation (ite (>= x y) y x)) (destruction (ite (< x y) x y)))
          (and (= creation destruction) (= (< z destruction) (and (< z y) (< z x)))))""",
          "(and (<= 0 x) (<= 0 y) (<= 0 z))", integer=True)
    # x original recipient, y and z successive replacements at this key.
    # Use the saved previous value at each step to undo in reverse order.
    required(destruct, "self.replaced.appendAssumeCapacity(.{ .index = slot.index, .recipient = slot.value_ptr.* });")
    required(destruct, "slot.value_ptr.* = recipient;")
    def undo(first, second):
        # Model a change only when two recipient words differ.
        return f"(ite (= {first} {second}) {second} {first})"

    prove("recipient replacement log unwinds in reverse order", f"(= {undo('x', undo('y', 'z'))} x)",
          WORDS, integer=True)
    prove("recipient replacement log unwinds in insertion order", f"(= {undo('y', undo('x', 'z'))} x)",
          WORDS, negative=True, integer=True)


if __name__ == "__main__":
    engine = source("evm.zig")
    payments(source("storage/database.zig"), source("tx_runner.zig"), engine)
    trackers(engine)
