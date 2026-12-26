#!/usr/bin/env python3
"""Algebraic checks for mev_model.zig. Run with python3 and z3-solver."""
from z3 import If, Ints, Solver, unsat


def prove(name, assumptions, counterexample):
    solver = Solver()
    solver.set(timeout=10000)
    solver.add(*assumptions, counterexample)
    result = solver.check()
    if result != unsat:
        raise SystemExit(f"{name}: {result} {solver.model() if str(result) == 'sat' else solver.reason_unknown()}")
    print(f"proved {name}")


def floor_quote(amount, x, y, output):
    # quote and the two DIV instructions in mev.zig use the lower integer.
    denominator = 1000 * x + 997 * amount
    numerator = 997 * amount * y
    return [output >= 0, output * denominator <= numerator, (output + 1) * denominator > numerator]


ether = 10**18
a, b, x, y, tokens, out = Ints("a b x y tokens out")
# A quote can never exhaust the other reserve. This bounds the second input too.
bounds = [a >= 0, a < 2**83, x > 0, x < 2**83, y > 0, y < 2**83]
prove("product fits in 176 bits", bounds, 997 * a * y >= 2**176)
prove("output below reserve", bounds + floor_quote(a, x, y, out), out >= y)

# At equal prices the floors and price impact can only reduce the fee-only output.
prove("first leg cap", [a > 0, x > 0] + floor_quote(a, x, 2000*x, tokens),
      1000*tokens > 997*a*2000)
prove("return leg cap", [tokens >= 0, x > 0] + floor_quote(tokens, 2000*x, x, out),
      1000*2000*out > 997*tokens)
prove("balanced round trip loses", [a > 0, 1000*tokens <= 997*a*2000,
                                    1000*2000*out <= 997*tokens], out >= a)

# Zero-gas positive control. The more generous venue offers at least 2,016
# tokens per native unit. Both native reserves are at least 500 units.
small = ether // 4
minimum_tokens = 502 * ether
prove("minimum premium leg", [x >= 500*ether, y >= 2016*x] + floor_quote(small, x, y, tokens),
      tokens < minimum_tokens)
prove("zero-gas profit", [x >= 500*ether, tokens >= minimum_tokens] +
      floor_quote(tokens, 2000*x, x, out), out <= small)

# Ranking.offer uses zero for the empty maximum and never replaces on a tie.
best, gas = Ints("best gas")
net = b - a - gas
updated = If(b > a + gas, If(net > best, net, best), best)
prove("max net induction step", [a >= 0, b >= 0, gas >= 0, best >= 0],
      updated != If(net > best, net, best))
