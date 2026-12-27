#!/usr/bin/env python3
"""Initial sender partition invariants. Abstract model, not a proof of Zig/Metal."""
from z3 import And, Bool, Distinct, If, Ints, IntVector, Not, Or, Solver, Sum, sat, unsat


def check(name, constraints, expected):
    solver = Solver()
    solver.set(timeout=5000)
    solver.add(*constraints)
    result = solver.check()
    if result != expected:
        raise SystemExit(f"failed: {name}: {result}")
    print(f"checked {name}")


# The CPU initial scheduler partitions by sender equality, one group per first occurrence.
# Inductive form for arbitrary prefix lengths. Assume the scheduler counts one
# group per first occurrence. The initial empty prefix has zero groups and no
# duplicate. In the step, a repeated sender cannot be made unique by any suffix.
length, found = Ints("length found")
duplicate, fresh = Bool("duplicate"), Bool("fresh")
invariant = And(length >= 0, found >= 0, found <= length, duplicate == (found < length))
check("empty prefix establishes the sender invariant",
      [length == 0, found == 0, Not(duplicate), Not(invariant)], unsat)
next_found = found + If(fresh, 1, 0)
next_duplicate = Or(duplicate, Not(fresh))
check("each sender preserves the exact group-count criterion",
      [invariant, Or(next_found < 0, next_found > length + 1,
                     (next_found == length + 1) != Not(next_duplicate))], unsat)

# Separately instantiate the first-occurrence rule from raw sender equality.
for count in range(1, 7):
    senders = IntVector(f"sender{count}", count)
    first = [And(*(senders[i] != senders[j] for j in range(i))) for i in range(count)]
    groups = Sum([If(one, 1, 0) for one in first])
    check(f"{count} initial groups prove all {count} senders distinct",
          [groups == count, Not(Distinct(*senders))], unsat)

a, b, c = IntVector("negative_sender", 3)
check("unique prefix cannot certify the suffix", [Distinct(a, b), c == a], sat)
check("same count cannot certify changed input", [Distinct(a, b), c == a, Not(Distinct(a, c))], sat)

# Every chunk compares against the same first transaction; a short selector is a separate fact.
left, right, fits, full_left, full_right = [Bool(name) for name in
    ("left_matches", "right_matches", "fits", "left_full", "right_full")]
uniform = And(fits, Not(Or(Not(left), Not(right))))
check("all chunks must match and fit", [uniform != And(fits, left, right)], unsat)
check("short calls cannot claim a complete selector",
      [And(uniform, full_left, full_right), Not(And(left, right, full_left, full_right))], unsat)
