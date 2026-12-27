"""Arithmetic models for the revm adapter. Run with Python Z3.

The debit model starts with balances at frame entry. The payment arithmetic
uses distinct accounts. The guard model also checks same-account and
apparent-value calls. Neither model executes Rust or the EVM.
"""
from z3 import (And, BitVec, BitVecs, Bools, Extract, If, Int, Ints, Not, Or,
                Solver, UGE, ULT, ZeroExt, sat, unsat)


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

# Model the override on a CALL frame. Depth and funding failures take
# precedence even if the proposed recipient credit would also overflow.
depth = Int("depth")
same, actual = Bools("same actual")
frame = [depth >= 0, 0 <= sender, sender <= limit, 0 <= target, target <= limit,
         0 <= amount, amount <= limit, Or(Not(same), sender == target)]
transfer = If(actual, amount, 0)
guard = And(transfer != 0, Not(same), depth <= 1024,
            target + transfer > limit, sender >= transfer)
can_pay = And(depth <= 1024, actual, Not(same), sender >= amount)
check("only an otherwise funded overflowing transfer is intercepted", frame,
      guard != And(can_pay, amount > limit - target))
check("insufficient-funds mutant changes child gas treatment", frame,
      And(depth <= 1024, actual, Not(same), target + amount > limit,
          sender < amount, Not(guard)), sat)
check("depth 1024 may still intercept overflow", frame, And(depth == 1024, guard), sat)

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

# EIP-1559 on an admitted transaction, after refund and floor. The balance
# here is live, so the beneficiary may also be the reimbursed sender.
cap, priority, base, used, live = Ints("cap priority base used live")
fees = [0 <= base, base <= cap, cap < 2**128, 0 <= priority, priority <= cap,
        0 <= used, used < 2**64, 0 <= live, live <= limit]
price = If(cap < base + priority, cap, base + priority)
tip = If(price >= base, price - base, 0)
reward = tip * used
check("reward is representable and gas charge splits into burn and tip", fees,
      Or(reward < 0, reward >= 2**192, price * used != base * used + reward))
check("a reimbursed sender paying itself burns only the base fee",
      fees + [live + price * used <= limit],
      Or(live + reward > limit, live + reward + base * used != live + price * used))
check("saturating a 128-bit product underpays the miner", fees,
      And(reward > 2**128 - 1, live + reward <= limit), sat)
check("crediting the whole price spuriously refuses a legal tip", fees,
      And(live + reward <= limit, live + price * used > limit), sat)

gas_limit, payment, funds = Ints("gas_limit payment funds")
admission = fees + [used <= gas_limit, gas_limit < 2**64, 0 <= payment,
                    0 <= funds, funds <= limit, gas_limit * cap + payment <= funds]
debit = gas_limit * price
returned = (gas_limit - used) * price
check("funded cap covers payment and full debit", admission,
      Or(debit > funds - payment, debit >= 2**192, returned < 0, returned > debit))
check("sender recovers unused gas including the capped refund", admission,
      funds - debit + returned != funds - used * price)
check("narrow prepayment can reject an affordable transfer", admission,
      gas_limit * cap >= 2**128, sat)
check("saturated reimbursement can leave a funded sender short", admission,
      returned >= 2**128, sat)
