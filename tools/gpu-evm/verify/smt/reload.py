"""Bit-vector obligations for the host state loader. Run with Python Z3."""
from z3 import (And, BitVec, BitVecs, Concat, Extract, If, LShR, Or, SolverFor,
                ULE, ULT, ZeroExt, sat, unsat)


def check(name, assumptions, counterexample, expected=unsat):
    solver = SolverFor("QF_BV")
    solver.set(timeout=10000)
    solver.add(*assumptions, counterexample)
    result = solver.check()
    if result != expected:
        raise SystemExit(f"{name} expected {expected}, got {result}")
    print(name, result)


def address(wire):
    # First byte occupies the highest bits of wire, per abi.Addr.from.
    hi, mid, lo = Extract(159, 96, wire), Extract(95, 32, wire), Extract(31, 0, wire)
    return [lo, Extract(31, 0, mid), Extract(63, 32, mid),
            Extract(31, 0, hi), Extract(63, 32, hi)]


left, right = BitVecs("left right", 160)
check("address round trip", [], Concat(*reversed(address(left))) != left)
same = [a == b for a, b in zip(address(left), address(right))]
check("all five words identify the account", same, left != right)
for omitted in range(5):
    check(f"mutant omitting word {omitted}", same[:omitted] + same[omitted + 1:],
          left != right, sat)

mask = 0x00ffffff
limit = mask - 1
pos, tag = BitVecs("pos tag", 32)
entry = ((tag & 127) << 24) | (pos + 1)
check("index marker, pending bit, tag and row position", [ULT(pos, limit)],
      Or(entry == 0, (entry & 0x80000000) != 0, LShR(entry, 24) != tag & 127,
         (entry & mask) - 1 != pos))

# Prefix induction. The host counts every storage slice, including duplicate
# slots and zero values. The record writer inserts at most one row per slot.
used, length, inserted = BitVecs("used length inserted", 64)
guard = ULE(length, limit - used)
wide = ZeroExt(1, used) + ZeroExt(1, length)
check("pre-addition guard is exact", [ULE(used, limit)], guard != ULE(wide, limit))
check("accepted prefix cannot wrap", [ULE(used, limit), guard],
      Or(ULT(used + length, used), ULT(limit, used + length)))
check("post-addition guard mutant wraps", [ULE(used, limit), ULE(used + length, limit)],
      ULT(limit, wide), sat)
cap = BitVec("cap", 32)
check("one more nonzero slot fits the reservation",
      [ULE(used, limit), guard, ULE(used + length, ZeroExt(32, cap)), ULE(cap, limit),
       ULT(inserted, used + length)],
      Or(ULT(ZeroExt(32, cap), inserted + 1), ULT(limit, inserted + 1),
         ZeroExt(32, Extract(31, 0, inserted + 1)) != inserted + 1))

# One growth attempt, starting with any cached generation <= the current
# generation. Each allocation replaces its buffer immediately. An unsuccessful
# attempt can therefore leave a prefix of new addresses. A skipped widen at
# the index limit can only reduce this set. Exclude u64 generation exhaustion.
cached, current = BitVecs("cached current", 64)
prefix = BitVec("prefix", 8)
for label, count in (("access/pairs/fresh", 3), ("account/slot index", 2)):
    domain = [ULE(cached, current), ULT(current, (1 << 64) - 1), ULE(prefix, count)]
    old, new = (BitVecs(" ".join(f"{kind}{i}" for i in range(count)), 64)
                for kind in ("old", "new"))
    after = [If(ULT(i, prefix), new[i], old[i]) for i in range(count)]
    changed = Or(*(a != b for a, b in zip(old, after)))
    for when, bump, expected in (("first", prefix != 0, unsat), ("last mutant", prefix == count, sat)):
        rebound = If(bump, current + 1, current)
        check(f"{label}: stale binding on {when} replacement", domain,
              And(changed, rebound == cached), expected)
