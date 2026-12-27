"""Ring separation, read windows, and rollback at the block boundary."""

import re

from prove_paths import required
from prove_words import prove, source
from test_block_prologue import BEACON, HISTORY, WINDOW


def deployment(module, name, expected):
    text = module.split(f"pub const {name} = decodeHex(", 1)[1].split(");", 1)[0]
    if bytes.fromhex("".join(re.findall(r'"([a-f0-9]+)"', text))) != expected:
        raise ValueError(f"{name} deployment changed")


def rings():
    beacon = source("eips_and_hardforks/beacon_roots.zig")
    history = source("eips_and_hardforks/historical_block_hashes.zig")
    deployment(beacon, "BEACON_ROOTS_CODE", BEACON)
    deployment(history, "HISTORY_CODE", HISTORY)
    required(beacon, f"pub const HISTORY_BUFFER_LENGTH: u64 = {WINDOW};")
    required(history, f"pub const HISTORY_SERVE_WINDOW: u64 = {WINDOW};")
    required(beacon, "const timestamp_slot = timestamp % HISTORY_BUFFER_LENGTH; "
                     "const root_slot = timestamp_slot + HISTORY_BUFFER_LENGTH;")
    required(beacon, "if (stored_timestamp != timestamp) return null;")
    required(history, "const parent_number = block_info.number - 1; const slot = computeSlot(parent_number);")
    required(history, "return block_number % HISTORY_SERVE_WINDOW;")
    required(history, "if (requested > current - 1) return null; "
                      "if (current - requested > HISTORY_SERVE_WINDOW) return null;")
    prove("beacon timestamps and roots occupy disjoint ranges", f"""
        (let ((slot (mod x {WINDOW})) (root (+ {WINDOW} (mod y {WINDOW}))))
          (and (<= 0 slot) (< slot root) (< root {2*WINDOW})))""",
          "(and (<= 0 x) (<= 0 y))", integer=True)
    domain = f"(and (< 0 x) (<= 0 y) (< y x) (<= (- x y) {WINDOW}))"
    # x current block, y and z distinct requests in its served window.
    prove("distinct live block numbers cannot alias", f"(distinct (mod y {WINDOW}) (mod z {WINDOW}))",
          f"(and {domain} (< y z x))", integer=True)
    prove("one extra served block aliases a live entry", f"(distinct (mod y {WINDOW}) (mod z {WINDOW}))",
          f"(and (<= 0 y) (< y z x) (<= (- x y) {WINDOW+1}))", integer=True, negative=True)
    prove("reusing the parent slot expires its previous block", f"""
        (let ((old (- x 1 {WINDOW})))
          (and (= (mod old {WINDOW}) (mod (- x 1) {WINDOW}))
               (> (- x old) {WINDOW})))""", f"(> x {WINDOW})", integer=True)


def atomicity():
    required(source("evm.zig"), """
        const depth = self.database.snapshot_depth();
        _ = try self.database.create_snapshot();
        errdefer self.database.revert_to_depth(depth);
        if (beacon_roots) try self.updateBeaconRoot();
        if (block_hashes) try self.updateHistoricalBlockHash();
        self.database.commit_to_depth(depth);
    """)
    db = source("storage/database.zig")
    required(db, "const undo_len = self.snapshots.items[depth].undo_len;")
    required(db, "while (self.undo_log.len() > undo_len) { "
                 "if (self.undo_log.pop()) |record| self.applyUndo(record); }")
    # x undo mark at beginBlock, y records from the first update, z
    # records from the second. Restoring a suffix pops one record at a
    # time. Use a separate one-step invariant and the zero suffix base.
    domain = "(and (<= 0 x) (<= 0 y) (<= 0 z) (< (+ x y z) 18446744073709551616))"
    prove("undo pops stop at the outer mark", """
        (let ((end (+ x y z)))
          (and (= (= end x) (= (+ y z) 0))
               (=> (> end x) (and (>= (- end 1) x) (< (- end 1) end)))))""",
          domain, integer=True)
    prove("rolling back only the second update leaves beacon records",
          "(= (- (+ x y z) z) x)", domain, integer=True, negative=True)


if __name__ == "__main__":
    rings()
    atomicity()
