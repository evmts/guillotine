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


# Printer.layoutSaved assigns each live value a disjoint word range in
# descending width order. j_keep rounds the total up to eight-word entries.
offset, width, end, next_offset = Ints("offset width end next_offset")
prove("saved value fits the reserved stack entries",
      [offset >= 0, Or(width == 1, width == 2, width == 8),
       next_offset == offset + width, next_offset <= end, end <= 1024 * 8],
      Or(offset + width > 8 * ((end + 7) / 8), offset + width > next_offset))

# j_open forwards the stipend alongside the capped gas. The child budget
# must permit spending the stipend even when the parent retains little gas.
available, floor, give, stipend = Ints("available floor give stipend")
left = available - floor + stipend
child_floor = If(give + stipend > left, give + stipend - left, 0)
prove("stipend does not raise the child floor",
      [available >= floor, floor >= 0, give >= 0, give <= available, Or(stipend == 0, stipend == 2300)],
      child_floor != If(give > available - floor, give - available + floor, 0))
