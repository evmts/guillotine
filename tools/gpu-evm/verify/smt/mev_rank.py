#!/usr/bin/env python3
"""Exact arithmetic/loop obligations for mev_model.rank; requires z3-solver.

Mapping: price/input/cost use unsigned integers proved not to wrap below;
remaining/input advance once per receipt; peak = min(best.net, 2**128 - 1).
The unchanged rankWide/Ranking.offer is the executable differential oracle.
Assumptions: usize <= 64 bits, representable cfg.count(), immutable receipts,
and std.mem.readInt's big-endian semantics. No bound on the u256 output.
"""
from z3 import And, If, Ints, Or, Solver, unsat


def prove(name, assumptions, violation):
    solver = Solver()
    solver.set(timeout=10000)
    solver.add(*assumptions, violation)
    result = solver.check()
    if result != unsat:
        detail = solver.model() if str(result) == "sat" else solver.reason_unknown()
        raise SystemExit(f"{name}: {result} {detail}")
    print(f"proved {name}")


unit, billion = 10**18 // 4, 10**9
u32, u64, u128, u256 = (2**bits - 1 for bits in (32, 64, 128, 256))
size, gas, gwei, price, amount, cost, output = Ints("size gas gwei price amount cost output")
prove("price fits u64", [0 <= gwei, gwei <= u32], gwei * billion >= 2**62)
prove("input fits u128", [0 <= size, size <= u64], size * unit >= 2**122)
prove("gas product fits u128", [0 <= gas, gas <= u64, 0 <= price, price < 2**62],
      Or(gas * price < 0, gas * price >= 2**126))
prove("input plus gas fits u128", [0 <= amount, amount < 2**122, 0 <= cost, cost < 2**126],
      amount + cost >= 2**127)
prove("hoisted gas multiplication is exact", [],
      gas * gwei * billion != gas * (gwei * billion))
prove("narrow and full-width arithmetic agree", [0 <= cost, cost < 2**127],
      cost % 2**128 != cost % 2**256)
prove("narrow profitability preserves the count increment",
      [0 <= amount, 0 <= cost, amount + cost < 2**127, 0 <= output, output <= u128],
      (output > (amount + cost) % 2**128) != (output > amount + cost))
prove("narrow profitable net is exact",
      [0 <= amount, 0 <= cost, amount + cost < output, output <= u128],
      Or(output - amount - cost != output - (amount + cost),
         output - (amount + cost) <= 0, output - (amount + cost) > u128))
prove("big-endian halves reconstruct arbitrary u256", [0 <= output, output <= u256],
      output != (output / 2**128) * 2**128 + output % 2**128)
prove("wide output is profitable", [2**128 <= output, output <= u256, 0 <= cost, cost < 2**127],
      output <= cost)

# rank starts with remaining = input = 0. Each subsequent pre-iteration state
# has remaining = 0 at a route boundary, otherwise size - offset, and input =
# offset * unit. Boundary input may contain the prior route's final amount.
offset, remaining, prior = Ints("offset remaining prior")
state = [1 <= size, size <= u64, 0 <= offset, offset < size,
         remaining == If(offset == 0, 0, size - offset),
         Or(offset == 0, prior == offset * unit)]
current = If(remaining == 0, unit, prior + unit)
left = If(remaining == 0, size, remaining) - 1
following = If(offset + 1 == size, 0, offset + 1)
prove("input induction starts at candidate zero", [size > 0, remaining == 0, prior == 0],
      Or(current != unit, left != size - 1))
prove("input induction matches candidate size", state, current != (offset + 1) * unit)
prove("remaining induction preserves route boundaries", state,
      Or(left < 0, left != If(following == 0, 0, size - following),
         And(following != 0, current != following * unit)))
# Characterize index % size by Euclidean division instead of making the
# solver discover a nonlinear variable-modulus lemma. At index zero both
# quotient and remainder are zero. The next quotient increases only on wrap.
quotient = Ints("quotient")[0]
index = quotient * size + offset
next_quotient = If(offset + 1 == size, quotient + 1, quotient)
prove("route offset is the unique Euclidean remainder after advancing",
      [quotient >= 0, size > 0, 0 <= offset, offset < size],
      Or(following < 0, following >= size, next_quotient < 0,
         index + 1 != next_quotient * size + following))

# A saturated cached maximum is only used to compare positive u128 nets.
# Strict > leaves the first winner (and all its original money fields) intact.
best, net = Ints("best net")
peak = If(best > u128, u128, best)
valid = [0 <= best, best <= u256, 0 < net, net <= u128]
prove("saturated maximum cast fits u128", [0 <= best, best <= u256], Or(peak < 0, peak > u128))
prove("saturated maximum preserves strict comparison and ties", valid,
      (net > peak) != (net > best))
updated = If(net > peak, net, best)
cache = If(net > peak, net, peak)
prove("narrow winner preserves cached maximum invariant", valid,
      cache != If(updated > u128, u128, updated))
# The wide branch applies the unchanged offer, then saturates its actual winner.
prove("wide winner preserves cached maximum invariant",
      [0 <= best, best <= u256, 0 < net, net <= u256],
      If(If(net > best, net, best) > u128, u128, If(net > best, net, best)) !=
      If(net > u128, u128, If(net > peak, net, peak)))

# mev_compare.validate_winner decodes the input and gas by divmod. Given a
# nonnegative dividend and positive divisor, Python supplies quotient and
# remainder satisfying these equations. Zero price is checked separately.
sizes, units, rest, charge = Ints("sizes units rest charge")
prove("input divmod accepts exactly the advertised steps",
      [1 <= sizes, sizes <= 512, 0 <= rest, rest < unit, amount == units * unit + rest],
      (And(rest == 0, 1 <= units, units <= sizes)) !=
      And(amount % unit == 0, unit <= amount, amount <= sizes * unit))
prove("an accepted nonzero-price charge reconstructs an integral gas amount",
      [0 < price, price <= 10000 * billion, 21000 <= units, units <= 100000,
       charge == units * price + rest, rest == 0],
      Or(charge < 21000 * price, charge > 100000 * price, charge != units * price))
prove("reported profit cannot rely on wrapping",
      [0 <= cost, 0 < amount, 0 <= output, output <= u256, 0 < net,
       output == amount + cost + net],
      Or(amount + cost >= output, net > u256, net != output - amount - cost))
