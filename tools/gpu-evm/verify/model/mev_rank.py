#!/usr/bin/env python3
"""Bounded translation check; does not compile or execute the production Zig."""
import random

UNIT, BILLION = 10**18 // 4, 10**9
U32, U64, U128, U256 = (2**bits - 1 for bits in (32, 64, 128, 256))


def oracle(sizes, gwei, rows):
    count, winner = 0, None
    for index, (used, word) in enumerate(rows):
        output = int.from_bytes(word, "big")
        amount = (index % sizes + 1) * UNIT
        gas = used * gwei * BILLION
        if output <= amount + gas:
            continue
        count += 1
        net = output - amount - gas
        if winner is None or net > winner[1]:
            winner = (index, net, output, gas)
    return count, winner


def candidate(sizes, gwei, rows):
    if gwei > U32:
        return oracle(sizes, gwei, rows)
    price = gwei * BILLION
    count, winner, peak, amount, left = 0, None, 0, 0, 0
    for index, (used, word) in enumerate(rows):
        if left == 0:
            left, amount = sizes, 0
        left -= 1
        amount = (amount + UNIT) & U128
        gas = used * price & U128
        high = int.from_bytes(word[:16], "big")
        low = int.from_bytes(word[16:], "big")
        if high:
            output = (high << 128) | low
            if output > amount + gas:
                count += 1
                net = output - amount - gas
                if winner is None or net > winner[1]:
                    winner = (index, net, output, gas)
            if winner is not None:
                peak = min(winner[1], U128)
            continue
        cost = (amount + gas) & U128
        if low <= cost:
            continue
        count += 1
        net = low - cost
        if net > peak:
            peak, winner = net, (index, net, low, gas)
    return count, winner


assert U64 * UNIT < 2**122
assert U64 * U32 * BILLION < 2**126
assert U64 * UNIT + U64 * U32 * BILLION < 2**127
cases = total = 0
for seed in (901, 0x72616E6B):
    rng = random.Random(seed)
    for sizes in range(1, 513):
        gwei = (0, 10000, U32, U32 + 1, U64, rng.randrange(10001))[sizes % 6]
        rows = []
        for index in range(2 * sizes):
            used = rng.getrandbits(64)
            cost = (index % sizes + 1) * UNIT + used * gwei * BILLION
            output = rng.choice((rng.getrandbits(256), rng.getrandbits(128), U256,
                                 cost - 1, cost, cost + 1, 2**128, rng.getrandbits(64)))
            rows.append((used, output.to_bytes(32, "big")))
        assert candidate(sizes, gwei, rows) == oracle(sizes, gwei, rows), (seed, sizes, gwei)
        cases += 1
        total += len(rows)
print(f"PASS: Python translation only; {cases} cases, {total} receipts; seeds 901, 0x72616e6b")
