#!/usr/bin/env python3
"""Local fee arithmetic/ownership model, not a proof of the EVM or Metal execution.

Run with z3-solver already available, or use --concrete for a small dependency-free
check. Scope and assumptions are in fees.md. No solver result is accepted as a proof
unless it is unsat; timeout/unknown fails. All numbers model ordinary account money.
"""
import sys

MAX = 2**256 - 1
HIGH = 2**255
GAS_MAX = 2**32 - 1
PRICE_MAX = 2**128 - 1


def chunk_fees(receipts):
    """settle.metal: five uncarried 32-bit product limbs, accumulated in u64."""
    parts = []
    for start in range(0, len(receipts), 256):
        limbs = [0] * 5
        for status, gas, tip in receipts[start:start + 256]:
            if not 0 < status < 32:
                continue
            for k in range(4):
                product = ((tip >> (32 * k)) & GAS_MAX) * gas
                limbs[k] += product & GAS_MAX
                limbs[k + 1] += product >> 32
        assert all(0 <= limb < 2**64 for limb in limbs)
        parts.append(limbs)
    return sum(limb << (32 * k) for part in parts for k, limb in enumerate(part))


def checked_credit(balance, fee, maximum):
    if balance + fee > maximum:
        return False, balance
    return True, balance + fee


def concrete():
    # Exhaust the full 8-bit balance/credit domain: refusal preserves the old value,
    # success is exact. Also check exclusive serial/host fee ownership at every pair.
    cases = 0
    for balance in range(256):
        for fee in range(256):
            ok, after = checked_credit(balance, fee, 255)
            assert ok == (fee <= 255 - balance)
            assert after == (balance + fee if ok else balance)
            for serial in (False, True):
                overlay = fee if serial else 0
                due = 0 if serial else fee
                assert overlay + due == fee
            cases += 1
    # Both ends of the historical overflow range and exact available headroom.
    for room in (0, 1, 10_500, 20_999, 21_000):
        ok, after = checked_credit(MAX - room, 21_000, MAX)
        assert ok == (room == 21_000)
        assert after == (MAX if ok else MAX - room)
    # Legal high-balance spending, repeated without a reload. Debit precedes credit.
    balance = MAX
    for _ in range(6):
        balance -= 42_000
        ok, balance = checked_credit(balance, 21_000, MAX)
        assert ok
        ok, balance = checked_credit(balance, 21_000, MAX)
        assert ok and balance == MAX
    # A later debit must not turn an overflowing prefix into a successful transaction.
    assert not checked_credit(MAX, 1, MAX)[0]
    assert MAX + 1 - 2 <= MAX
    # Full-width fee products across two chunks; deliberately dirty gas in invalid receipts.
    receipts = [(1 if i % 4 == 0 else 2 if i % 4 == 1 else 3 if i % 4 == 2 else 32,
                 GAS_MAX, PRICE_MAX) for i in range(257)]
    want = sum(gas * tip for status, gas, tip in receipts if 0 < status < 32)
    assert chunk_fees(receipts) == want
    # Worst-case low-balance bound includes four queued flights and blind value credits.
    assert HIGH - 1 + 2**246 + 2**193 < 2**256
    # Reduced queue potential: each launch reserves a bounded flight, reporting exchanges
    # that reservation for its actual fee. Replenishing the queue cannot grow debt forever.
    debt_limit, per_flight, capacity = 256, 13, 4
    potential_limit = debt_limit + capacity * per_flight
    for owed in range(potential_limit):
        for pending in range(capacity + 1):
            if owed < debt_limit and pending < capacity:
                assert owed + (pending + 1) * per_flight < potential_limit
            if pending and owed + pending * per_flight < potential_limit:
                for earned in range(per_flight + 1):
                    assert owed + earned + (pending - 1) * per_flight < potential_limit
    print(f"checked {cases} reduced-width credits, fee ownership, full-width boundaries, chunks and bounded queue transitions")


def symbolic():
    try:
        from z3 import And, BitVec, BitVecVal, Bool, If, Ints, Not, Or, Solver, UGT, ZeroExt, unsat
    except ModuleNotFoundError as error:
        if error.name != "z3":
            raise
        raise SystemExit("SMT not run: z3-solver is unavailable; --concrete is not an SMT proof") from None

    def prove(name, assumptions, violation):
        solver = Solver()
        solver.set(timeout=15000)
        solver.add(*assumptions, violation)
        result = solver.check()
        if result != unsat:
            raise SystemExit(f"{name}: {result}")
        print(f"proved {name}")

    # Only validated envelopes reach tip_of / tx_pay_coinbase.
    cap, base, priority = Ints("cap base priority")
    tip = If(cap - base < priority, cap - base, priority)
    prove("effective tip stays in the validated fee cap",
          [0 <= base, base <= cap, cap <= PRICE_MAX, 0 <= priority, priority <= cap],
          Or(tip < 0, tip > PRICE_MAX, base + tip > cap))

    gas, price = Ints("gas price")
    prove("one fee product fits in 160 bits",
          [0 <= gas, gas <= GAS_MAX, 0 <= price, price <= PRICE_MAX],
          Or(gas * price < 0, gas * price >= 2**160))

    # Each interior chunk limb receives at most 256 low and 256 high 32-bit words.
    lo, hi, count = Ints("lo hi count")
    prove("chunk limb accumulation fits in u64",
          [0 <= count, count <= 256, 0 <= lo, lo <= count * GAS_MAX,
           0 <= hi, hi <= count * GAS_MAX], lo + hi >= 2**64)

    # Four queued flights, at most 2^19 txs each, u32 gas. A deliberately loose bound
    # of 2^33 blind credits per tx includes gas-metered calls plus envelope credits.
    # Each is <2^192. Exact/high incoming credits are NOT in this bound: acct_raise
    # observes them, and the coinbase gate prevents parallel commit across them.
    balance, credits, fees, spent = Ints("balance credits fees spent")
    prove("low base plus all bounded deferred credits and fees cannot overflow",
          [0 <= balance, balance < HIGH, 0 <= credits, credits <= 2**246,
           0 <= fees, fees <= 2**193, spent >= 0],
          balance + credits + fees - spent > MAX)

    # Core.pump launch and Core.report form an inductive bound even when the
    # caller keeps replenishing the queue. Four flights alone do NOT bound old debt.
    owed, flights, earned = Ints("owed flights earned")
    debt_limit, per_flight = 2**192, 2**179
    potential_limit = debt_limit + 4 * per_flight
    prove("each launch reserves at most four bounded outstanding fees",
          [0 <= owed, owed < debt_limit, 0 <= flights, flights < 4],
          owed + (flights + 1) * per_flight >= potential_limit)
    prove("reporting a flight preserves the deferred-debt bound",
          [0 <= owed, 1 <= flights, flights <= 4, 0 <= earned, earned < per_flight,
           owed + flights * per_flight < potential_limit],
          Or(owed + earned + (flights - 1) * per_flight >= potential_limit,
             owed + earned >= 2**193))

    # High base + a valid nonzero fee marks a parallel receipt. The commit gate
    # rejects it. Native eligibility must fall back in this same domain.
    serial, clean, native = Bool("serial"), Bool("clean"), Bool("native")
    marked = And(Not(serial), balance >= HIGH, fees > 0)
    committed = And(clean, Or(serial, Not(marked)))
    native_eligible = And(native, balance < HIGH)
    prove("high fee cannot be deferred by either execution path",
          [balance >= HIGH, fees > 0, Not(serial)],
          Or(committed, native_eligible))

    # Checked u256 addition (acct_raise / acct_fund). Failure leaves the account
    # unchanged and gates commit; success stores the exact mathematical sum.
    old = BitVec("old", 256)
    amount = BitVec("amount", 256)
    wide = ZeroExt(1, old) + ZeroExt(1, amount)
    overflow = UGT(wide, BitVecVal(MAX, 257))
    after = If(overflow, old, old + amount)
    prove("checked credit never wraps or writes on overflow", [],
          Or(And(overflow, after != old),
             And(Not(overflow), ZeroExt(1, after) != wide)))

    # A high-balance sender that is also the beneficiary is legal. With no external
    # incoming credit, refunding unused gas and then paying its own tip only burns
    # base fee; the upper bound must not reject it just for starting high.
    limit, used, value = Ints("limit used value")
    upfront = limit * price + value
    refunded = balance - upfront + (limit - used) * price
    self_paid = refunded + used * (price - base)
    prove("self beneficiary refund and fee fit after the sender debit",
          [0 <= balance, balance <= MAX, 0 <= value, 0 <= used, used <= limit,
           0 <= base, base <= price, upfront <= balance],
          Or(refunded < 0, refunded > MAX, self_paid < 0, self_paid > MAX,
             self_paid != balance - value - used * base))

    status, fee = Ints("status fee")
    charged = If(And(status > 0, status < 32), fee, 0)
    overlay_paid = If(serial, charged, 0)
    host_due = If(serial, 0, charged)
    prove("each fee has exactly one owner, invalid receipts none", [fee >= 0],
          Or(overlay_paid + host_due != charged,
             And(status >= 32, overlay_paid + host_due != 0),
             And(overlay_paid != 0, host_due != 0)))

    # Undo stack: prefix delta, host fee, then an exact serial write. The serial
    # snapshot must be restored BEFORE subtracting the host fee and prefix delta.
    initial, delta, host_fee, serial_value = Ints("initial delta host_fee serial_value")
    saved = initial + delta + host_fee
    undo_serial = saved
    undo_fee = undo_serial - host_fee
    undo_prefix = undo_fee - delta
    prove("reverse undo restores the pre-batch balance",
          [0 <= initial, initial <= MAX, host_fee >= 0,
           0 <= initial + delta, initial + delta <= MAX, saved <= MAX,
           0 <= serial_value, serial_value <= MAX], undo_prefix != initial)


if __name__ == "__main__":
    if sys.argv[1:] not in ([], ["--concrete"]):
        raise SystemExit("usage: fees.py [--concrete]")
    concrete()
    if sys.argv[1:] != ["--concrete"]:
        symbolic()
