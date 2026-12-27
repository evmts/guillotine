"""EIP-1283/2200 storage status sufficiency and signed refund invariants."""

import re

from prove_paths import required
from prove_state import DOMAIN
from prove_words import prove, source

# Word triples are (original, current, new). Use the EVMC v12 status of
# the host, which supplies only one of nine codes to the client.
STATUS = """
    (ite (= y z) 0
      (ite (= x y) (ite (= x 0) 1 (ite (= z 0) 2 3))
        (ite (= x z) (ite (= x 0) 7 (ite (= y 0) 6 8))
          (ite (= y 0) 4 (ite (and (distinct x 0) (= z 0)) 5 0)))))
"""


def prices(a, b, c, read, reset, credit):
    if read is None:
        return (f"(ite (and (= {b} 0) (distinct {c} 0)) 20000 5000)",
                f"(ite (and (distinct {b} 0) (= {c} 0)) 15000 0)")
    # A dirty restore earns the price of a clean write less one read.
    cost = f"(ite (= {a} 0) 20000 {reset})"
    gas = f"(ite (and (= {a} {b}) (distinct {b} {c})) {cost} {read})"
    refund = f"""(+
        (ite (= {a} 0) 0 (- (ite (= {c} 0) {credit} 0) (ite (= {b} 0) {credit} 0)))
        (ite (and (= {a} {c}) (distinct {a} {b})) (- {cost} {read}) 0))"""
    return gas, refund


def verify():
    source_text = source("frame/fork_gas.zig")
    required(source_text, "if (hardfork == .CONSTANTINOPLE) return .net_metered; return .legacy;")
    required(source_text, "if (current == 0 and new != 0) sstore_set_gas else sstore_reset_gas;")
    required(source_text, "if (current != 0 and new == 0) 15000 else 0;")
    required(source_text, "return sstoreCost(hardfork, triple.original, triple.current, triple.new, is_cold);")
    required(source_text, "return if (hardfork.isAtLeast(.LONDON)) 4800 else 15000;")
    table = re.findall(r"(\d+) => \.\{ \.original = (\d+), \.current = (\d+), \.new = (\d+) \},",
                       source_text.split("pub fn sstoreCostForEvmcStatus", 1)[1].split("else => return null,", 1)[0])
    if [int(row[0]) for row in table] != list(range(9)):
        raise ValueError("review EVMC status table")
    # The surcharge for a cold access is independent of slot values. The
    # same proof therefore applies on both sides of the access boundary.
    for name, read, reset, credit in [
        ("legacy", None, 5000, 15000), ("Constantinople", 200, 5000, 15000),
        ("Istanbul", 800, 5000, 15000), ("Berlin", 100, 2900, 15000),
        ("London", 100, 2900, 4800),
    ]:
        gas, refund = prices("x", "y", "z", read, reset, credit)
        checks = []
        for code, a, b, c in table:
            host_gas, host_refund = prices(a, b, c, read, reset, credit)
            checks.append(f"(=> (= s {code}) (and (= {gas} {host_gas}) (= {refund} {host_refund})))")
        prove(name + " EVMC status is sufficient",
              f"(let ((s {STATUS})) (and (<= 0 s) (<= s 8) {' '.join(checks)}))", DOMAIN, integer=True)
        # This per-slot lower bound starts at zero. Induction on writes
        # gives a nonnegative accumulated counter, even on a negative step.
        before = f"(ite (and (distinct x 0) (= y 0)) {credit} 0)"
        after = f"(ite (and (distinct x 0) (= z 0)) {credit} 0)"
        prove(name + " clear credit invariant", f"(>= (+ {before} {refund}) {after})", DOMAIN, integer=True)
    legacy = prices("x", "y", "z", None, 5000, 15000)[0]
    net = prices("x", "y", "z", 200, 5000, 15000)[0]
    prove("keeping net metering in Petersburg", f"(= {legacy} {net})", DOMAIN, negative=True, integer=True)
    prove("using London credit in Berlin", "(=> (and (distinct x 0) (= x y) (= z 0)) (= 4800 15000))",
          DOMAIN, negative=True, integer=True)


if __name__ == "__main__":
    verify()
