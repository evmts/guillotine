#!/usr/bin/env python3
"""Reduction algebra over exact integers. Requires existing z3-solver; run on verifier host.

Models qr_join and the compact host fold, not the Metal compiler or engine.
The bounded limb/endianness model lives in verify/model/mev_reduce.py.
"""
from z3 import And, Bool, If, Ints, Not, Or, Solver, unsat


def prove(name, assumptions, failure):
    solver = Solver()
    solver.set(timeout=10000)
    solver.add(*assumptions, failure)
    result = solver.check()
    if result != unsat:
        raise SystemExit(f'{name}: {result}')
    print(f'proved {name}')


def best(left, right):
    take = Or(left[0] < right[0], And(left[0] == right[0], right[1] < left[1]))
    return If(take, right[0], left[0]), If(take, right[1], left[1])


def differs(left, right):
    return Or(left[0] != right[0], left[1] != right[1])


a, b, c, i, j, k = Ints('a b c i j k')
x, y, z = (a, i), (b, j), (c, k)
prove('winner associative', [], differs(best(best(x, y), z), best(x, best(y, z))))
prove('winner commutative', [], differs(best(x, y), best(y, x)))
prove('lowest original index wins a tie', [a == b, i < j], differs(best(x, y), x))
none = 2**32 - 1
# Identity domain includes exactly the neutral (0, NONE) plus positive candidates.
valid = [Or(And(a == 0, i == none), And(a > 0, i >= 0, i < 65536))]
prove('padding is neutral', valid, differs(best(x, (0, none)), x))
input_value, gas, output = Ints('input gas output')
maximum = 2**256 - 1
bounds = [input_value >= 0, gas >= 0, output >= 0, output <= maximum, input_value + gas <= maximum]
prove('strict profit predicate', bounds, (output > input_value + gas) != (output - input_value - gas > 0))
prove('positive net fits u256', bounds + [output > input_value + gas],
      Or(output - input_value - gas < 1, output - input_value - gas > maximum))
prove('count additions cannot overflow u32', [a >= 0, b >= 0, c >= 0, a + b + c <= 65536],
      Or(a + b >= 2**32, a + b + c >= 2**32))
ea, eb, ec = Bool('ea'), Bool('eb'), Bool('ec')
prove('invalid losing candidates propagate', [ea], Not(Or(Or(ea, eb), ec)))
offset, words = Ints('offset words')
prove('checked offset has eight readable words', [offset >= 0, words >= 0],
      And(offset <= words, words - offset >= 8) != (offset + 8 <= words))
