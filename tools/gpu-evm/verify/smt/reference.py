"""Arithmetic models for the revm adapter. Run with Python Z3.

The debit model starts after transaction admission, with fees reserved and
distinct sender/recipient accounts. It covers the top-level transfer guard,
not nested CALL, the Rust implementation or the rest of revm.
"""
from z3 import And, BitVec, BitVecs, Extract, If, Ints, Or, Solver, UGE, ULT, ZeroExt, sat, unsat


def check(name, assumptions, witness, expected=unsat):
    solver = Solver()
    solver.set(timeout=10000)
    solver.add(*assumptions, witness)
    result = solver.check()
    if result != expected:
        raise SystemExit(f"{name}: expected {expected}, got {result}")
    print(name, result)


balance, value = BitVecs("balance value", 256)
wide = ZeroExt(1, balance) + ZeroExt(1, value)
overflow = Extract(256, 256, wide) == 1
check("recipient overflow exactly matches insufficient headroom", [],
      overflow != ULT(~balance, value))
check("exact destination fill is legal", [value == ~balance], overflow)
check("zero transfers need no guard", [value == 0], overflow)

sender, target, amount = Ints("sender target amount")
limit = 2**256 - 1
valid = [0 <= amount, amount <= sender, sender <= limit, 0 <= target, target <= limit]
paid = If(amount > limit - target, 0, amount)
check("guarded transfer conserves value without wrapping", valid,
      Or(sender - paid < 0, target + paid > limit, sender - paid + target + paid != sender + target))
check("debit-before-credit mutant loses funds", valid,
      And(amount > limit - target, sender - amount + target < sender + target), sat)

nonce = BitVec("nonce", 64)
check("an admitted nonce increments strictly", [nonce != (1 << 64) - 1],
      UGE(nonce, nonce + 1))

spent, capped, floor, bound = Ints("spent capped floor bound")
gas = [0 <= spent, spent <= bound, 0 <= floor, floor <= bound,
       0 <= capped, 5 * capped <= spent]
# revm's floor branch zeroes its refund counter. Capturing the earlier
# value for the receipt must not apply the refund a second time.
active = spent - capped < floor
billed = If(active, floor, spent - capped)
check("floor preserves gas bounds and never increases the refund", gas,
      Or(billed < floor, billed > bound, billed < spent - capped))
check("post-floor receipt loses the capped refund", gas,
      And(active, If(active, 0, capped) != capped), sat)
