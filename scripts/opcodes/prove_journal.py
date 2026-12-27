"""Snapshot identifier, prefix and stable-filter properties of the rollback model."""

import re

from prove_paths import required
from prove_words import prove, source


def allocation(evm, journal):
    required(journal, """if (self.next_snapshot_id == std.math.maxInt(SnapshotIdType)) {
        return error.SnapshotIdExhausted;
    }
    const id = self.next_snapshot_id;
    self.next_snapshot_id += 1;
    return id;""")
    required(journal, "self.next_snapshot_id = 0; self.version +%= 1;")
    declaration = evm.split("pub const Journal: type =", 1)[1].split("});", 1)[0]
    bits = int(re.search(r"\.SnapshotIdType = u(\d+)", declaration)[1])
    maximum = (1 << bits)-1
    scope = f"(and (<= 0 x) (<= x {maximum}) (<= 0 y) (< y x))"
    # x next, y any previously issued ID, -1 denotes refusal. At x=0
    # the same step also serves as the base case with no earlier ID.
    step = f"""(let ((result (ite (= x {maximum}) (- 1) x))
                     (next (ite (= x {maximum}) x (+ x 1))))
                  (and (<= x next) (<= next {maximum})
                       (=> (< x {maximum}) (and (= result x) (< result next)))
                       (=> (= x {maximum}) (and (= result (- 1)) (= next x)))))"""
    prove("snapshot allocation monotonic and absorbing at exhaustion", step,
          f"(and (<= 0 x) (<= x {maximum}))", integer=True)
    prove("snapshot never reissues an earlier ID",
          f"(distinct (ite (= x {maximum}) (- 1) x) y)", scope, integer=True)
    prove("wrapping snapshot counter", f"(> (mod (+ x 1) {maximum+1}) y)",
          scope, negative=True, integer=True)
    # Source check the propagation obligations on the pre-funded entry.
    frame = evm.split("pub fn executePreFundedCode(", 1)[1].split("const db_snapshot_id", 1)[0]
    required(frame, "const snapshot_id = self.journal.create_snapshot() catch |err| { "
                    "self.noteHostFailure(err); return CallResult.failed(0); };")
    classifier = evm.split("fn isHostFailure(err: anyerror)", 1)[1].split("=> true,", 1)[0]
    required(classifier, "error.SnapshotIdExhausted,")
    required(evm, "if (isHostFailure(err)) self.failHost(err);")
    required(evm, "if (self.host_failure == null) self.host_failure = err;")


def rollback(journal):
    required(journal, "self.prefix_max.appendAssumeCapacity(@max(previous, entry.snapshot_id));")
    required(journal, "while (new_len > 0 and self.entries.items[new_len - 1].snapshot_id >= snapshot_id) new_len -= 1;")
    required(journal, "const tail_is_everything = self.prefixMaxIsCurrent() and "
                      "(new_len == 0 or self.prefix_max.items[new_len - 1] < snapshot_id);")
    required(journal, "if (entry.snapshot_id < snapshot_id) { self.entries.items[write_idx] = entry; write_idx += 1; }")
    # x prefix maximum, y appended ID, z threshold. The first singleton
    # establishes the base case. The induction step licenses truncation
    # exactly when every ID remaining in the prefix is below threshold.
    domain = "(and (<= 0 x) (<= 0 y) (<= 0 z))"
    prove("prefix maximum base", "(= (< (ite (> 0 y) 0 y) z) (< y z))", domain, integer=True)
    prove("prefix maximum extension", "(= (< (ite (> x y) x y) z) (and (< x z) (< y z)))",
          domain, integer=True)
    prove("tail-only rollback on interleaved IDs", "(=> (< y z) (< x z))",
          domain, negative=True, integer=True)
    # x write cursor, y read cursor, z keep flag. No filter iteration
    # can overwrite a future entry or move the write cursor backwards.
    prove("stable filter preserves unread entries", """
        (and (<= x (+ x z)) (<= (+ x z) (+ y 1))
             (=> (= z 1) (and (< x (+ y 1)) (< x (+ x z)))))""",
          "(and (<= 0 x) (<= x y) (<= 0 z) (<= z 1))", integer=True)
    # Per-key original storage in a retained prefix. x earliest index,
    # y any later index of that slot, z truncation position.
    prove("tail truncation cannot reveal a later first write", """
        (and (=> (>= x z) (>= y z)) (=> (< y z) (< x z)))""",
          "(and (<= 0 x) (< x y) (<= 0 z))", integer=True)


if __name__ == "__main__":
    implementation = source("storage/journal.zig")
    allocation(source("evm.zig"), implementation)
    rollback(implementation)
