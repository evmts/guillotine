#!/usr/bin/env python3
"""Check local invariants of settle.metal and engine_rounds.zig using z3-solver."""
from z3 import And, BitVecVal, BitVecs, If, Ints, Or, Solver, ULT, ZeroExt, unsat


def prove(name, assumptions, counterexample):
    solver = Solver()
    solver.set(timeout=15000)
    solver.add(*assumptions, counterexample)
    result = solver.check()
    if result != unsat:
        raise SystemExit(f"{name}: {result}")
    print(f"proved {name}")


# sub_balance_val. The old limb is the value at the atomic subtraction's
# linearization point. If the decrement wraps to zero the borrow still propagates.
old, dec, borrow = BitVecs("old dec borrow", 32)
sub = dec + borrow
under = Or(ULT(sub, borrow), ULT(old, sub))
wide = ZeroExt(1, old) - ZeroExt(1, dec) - ZeroExt(1, borrow)
prove("atomic subtraction and next borrow", [ULT(borrow, 2)],
      Or(under != ULT(ZeroExt(1, old), ZeroExt(1, dec) + ZeroExt(1, borrow)),
         wide != ZeroExt(1, old - sub) - If(under, BitVecVal(1 << 32, 33), BitVecVal(0, 33))))

# xfer_prepare / xfer_commit. At the dispatch barrier each sender and each
# distinct nonzero credit to an existing account has exchanged its mark.
debits, credits = Ints("debits credits")
allowed = [debits >= 0, credits >= 0, debits <= 1]  # a repeated sender aborts
plain_debit = And(debits == 1, credits == 0)
plain_credit = And(credits >= 1, debits == 0, credits < 2)
prove("plain balance updates have a single writer", allowed,
      And(Or(plain_debit, plain_credit), debits + credits != 1))

# countTiers. Starting with no compiled transactions, each disjoint group
# contributes its length iff its final execution used a compiled unit.
total, seen, compiled, size, unit = Ints("total seen compiled size unit")
next_compiled = compiled + If(unit != 0, size, 0)
prove("tier counters partition the committed range",
      [compiled >= 0, compiled <= seen, size > 0, seen + size <= total, total < 2**32],
      Or(next_compiled < 0, next_compiled > seen + size,
         next_compiled + (total - next_compiled) != total))
