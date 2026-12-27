"""Overlay precedence, account presence and spill preservation models."""

from prove_paths import required
from prove_words import prove, source


def reads(db):
    required(db, "return self.find_account(address);")
    required(db, "if (self.overlay_active and self.overlay_dirty.accounts) { "
                 "if (self.getOverlayAccount(address)) |maybe_acc| { return maybe_acc;")
    required(db, "if (self.overlay_active and self.overlay_dirty.accounts) { "
                 "if (self.getOverlayAccount(address)) |maybe_acc| { return maybe_acc != null;")
    required(db, "return self.writeOverlayAccount(address, null);")
    required(source("evm.zig"), "defer self.database.discard_ephemeral_view(); return self.call(params);")
    for field, bits in [("balance", 256), ("nonce", 64)]:
        required(db, "const account = (try self.get_account(address)) orelse return 0; "
                     f"return account.{field};")
        # -2 = no entry in this layer, -1 = absent account or deletion.
        # Zero is an existing account with a zero-valued field.
        domain = f"""(and (<= (- 1) x) (< x {1<<bits})
                          (<= (- 2) y) (< y {1<<bits})
                          (<= (- 2) z) (< z {1<<bits}))"""
        before = "(ite (= y (- 2)) x y)"
        merged = "(ite (= z (- 2)) y z)"
        view = f"(ite (= {merged} (- 2)) x {merged})"
        after = f"(ite (= z (- 2)) {before} z)"
        exists = f"(ite (= {merged} (- 2)) (>= x 0) (distinct {merged} (- 1)))"
        prove(field + " nested presence and value", f"""
            (and (= {exists} (>= {after} 0))
                 (= (ite {exists} {view} 0) (ite (< {after} 0) 0 {after}))
                 (=> (= z (- 1)) (not {exists}))
                 (=> (= z 0) {exists}))""", domain, integer=True)
        prove(field + " stale base on updated account", f"(=> (>= y 0) (= x {before}))",
              domain, negative=True, integer=True)
    prove("treating deletion as an overlay miss", "(=> (and (>= x 0) (= y (- 1))) (= x y))",
          domain, negative=True, integer=True)


def spill(db):
    required(db, "try self.overlay_accounts.put(self.overlay_single_addr, self.overlay_single_val); "
                 "self.overlay_single_active = false; self.overlay_single_spilled = true;")
    required(db, "self.recordAccountUndo(.overlay, address, previous); slot.value_ptr.* = value;")
    required(db, "self.freeAllCodeInMap(&self.overlay_code); self.overlay_code.clearRetainingCapacity();")
    # x first key, y second key, z arbitrary observed key. Use disjoint
    # tags for the first and second writes and the inherited entry. The
    # same-key path overwrites in place. Different keys force a spill.
    domain = "(and " + " ".join(f"(<= 0 {v}) (< {v} {1<<160})" for v in "xyz") + ")"
    first = "(ite (= z x) 1 0)"
    spilled = f"(ite (= z y) 2 {first})"
    inline = "(ite (= z x) 2 0)"
    spec = "(ite (= z y) 2 (ite (= z x) 1 0))"
    prove("inline write or spill keeps last writer", f"(= (ite (= x y) {inline} {spilled}) {spec})",
          domain, integer=True)
    prove("forgetting first key during spill", f"(= (ite (= z y) 2 0) {spec})",
          domain, negative=True, integer=True)
    # Outer code cleanup assumes a stable iterator yields every owned
    # allocation once. No map clear may run before iteration terminates.
    required(db, "var it = code_map.iterator(); while (it.next()) |entry| { "
                 "code_pad.free(self.allocator, entry.value_ptr.*); }")


if __name__ == "__main__":
    database = source("storage/database.zig")
    reads(database)
    spill(database)
