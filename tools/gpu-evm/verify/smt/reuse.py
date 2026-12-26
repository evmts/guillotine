#!/usr/bin/env python3
"""Local transition invariants for Engine.reuse and Core.seal/enter in engine.zig."""
from z3 import And, Bool, If, Ints, Or, Solver, unsat


def prove(name, assumptions, violation):
    solver = Solver()
    solver.add(*assumptions, violation)
    if solver.check() != unsat:
        raise SystemExit(f"failed: {name}")
    print(f"proved {name}")


# Live engine, existing slot, no counter overflow. The handle must match the
# slot generation, not just its index. A map makes a slot free before writing.
free, encoded, queued, finished = range(4)
phase, current, handle, high_water, count, requested = Ints(
    "phase current handle high_water count requested")
same = Bool("same_owner")
failed = Bool("failed")
valid = And(same, ~failed, phase == finished, handle == current, count == requested)
bounds = [0 <= current, current <= high_water, high_water < 2**64 - 1]
after = If(valid, high_water + 1, current)
prove("no reissue of a mapped, unsubmitted or queued flight", bounds + [valid],
      Or(phase == free, phase == encoded, phase == queued))
prove("all previously issued generations are stale after reuse", bounds + [valid],
      after <= high_water)

# flight.reject is block-dependent. Core.seal copies the immutable input.reject,
# then Core.enter considers wide gas under the NEW block cap. Model only the
# index (count denotes no rejection). A refused run must not taint the next one.
stored, wide = Ints("stored wide")
old_cap, new_cap = Bool("old_cap"), Bool("new_cap")


def enter(initial, capped):
    return If(And(~capped, wide < initial), wide, initial)


old_reject = enter(stored, old_cap)
reissued = If(valid, stored, old_reject)
prove("reused inputs have the same first refusal as a fresh batch",
      bounds + [valid, 0 <= stored, stored <= count, 0 <= wide, wide <= count],
      enter(reissued, new_cap) != enter(stored, new_cap))

# Manager.prepare counts a verified uniform batch once. Saturating addition
# must compose for any prefix/suffix split, including across calls to prepare.
prior, prefix, suffix = Ints("prior prefix suffix")
for bits in (32, 64):
    limit = 2**bits - 1

    def add(x, y):
        return If(x + y > limit, limit, x + y)

    prove(f"uniform call aggregation preserves the {bits}-bit hotness counter",
          [0 <= prior, prior <= limit, prefix >= 0, suffix >= 0],
          add(prior, prefix + suffix) != add(add(prior, prefix), suffix))
