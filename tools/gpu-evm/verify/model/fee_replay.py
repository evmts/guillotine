#!/usr/bin/env python3
"""Small independent ledger check of the review fixtures, not Zig/Metal execution."""
import random


def execute(before, txs, beneficiary, maximum):
    state = before.copy()
    for index, (sender, target, value, fee) in enumerate(txs):
        assert state[sender] >= value + fee
        state[sender] -= value + fee
        state[target] = state.get(target, 0) + value
        assert state[target] <= maximum
        credit = state.get(beneficiary, 0) + fee
        if credit > maximum:
            return before.copy(), index
        state[beneficiary] = credit
    return state, None


cases = 0
for bits in (8, 256):
    maximum = 2**bits - 1
    funds = 200 if bits == 8 else 10**19
    fees = (1, 2, 3, 17) if bits == 8 else (1, 21_000, 42_000)
    for fee in fees:
        initial = {"alice": funds, "carol": maximum, "bob": 0, "miner": 0, "other": 0}
        first, refusal = execute(initial, [("alice", "bob", 1, fee)], "miner", maximum)
        assert refusal is None
        # The first flight's deferred fee must be paid before any second-flight undo is kept.
        published = first.copy()
        published["miner"] -= fee
        owed = fee
        published["miner"] += owed
        assert published == first
        second = [("alice", "bob", 2, fee), ("carol", "miner", maximum - 2 * fee, 0),
                  ("alice", "bob", 5, fee)]
        after, refusal = execute(published, second, "miner", maximum)
        assert refusal == 2 and after == first
        after, refusal = execute(after, [("alice", "bob", 3, fee)], "miner", maximum)
        assert refusal is None
        after, refusal = execute(after, [("alice", "bob", 4, fee)], "other", maximum)
        assert refusal is None
        assert after == {"alice": funds - 3 * fee - 8, "carol": maximum,
                         "bob": 8, "miner": 2 * fee, "other": fee}
        cases += 1

# Absolute receipt indices differ from local FeePart indices for [1, 258).
# Nonzero guards on either end make a wrong start/count observable.
seed = 0x98A7CB8E
rng = random.Random(seed)
for iteration in range(32):
    prices = [2**96 + i for i in range(1, 258)] if iteration == 0 else [rng.getrandbits(128) for _ in range(257)]
    fees = [21_000 * price for price in prices]
    receipts = [21_037, *fees, 42_074]
    parts = [sum(receipts[1 + start:1 + min(start + 256, 257)]) for start in (0, 256)]
    middle = 21_000 * sum(prices)
    assert sum(parts) == middle
    assert parts[1] == fees[-1]
    seen = receipts[0] + sum(parts)
    total = seen + receipts[-1]
    assert seen == sum(receipts[:-1]) and total == sum(receipts)
    assert total + 257 < 2**200

print(f"passed {cases} rollback/beneficiary fixtures and 32 partial-range checks; seed {seed:#x}; model only")
