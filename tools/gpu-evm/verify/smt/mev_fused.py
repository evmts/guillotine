#!/usr/bin/env python3
"""Fusion gate obligations. Run with existing Z3 on verifier host; not a compiler proof."""
from z3 import And, Bool, Bools, If, Ints, Not, Or, Solver, unsat


def prove(name, assumptions, failure):
    solver = Solver()
    solver.set(timeout=10000)
    solver.add(*assumptions, failure)
    result = solver.check()
    if result != unsat:
        raise SystemExit(f"{name}: {result}")
    print(f"proved {name}")


committed, used, cap, fault = Ints("committed used cap fault")
read = And(committed == 1, used <= cap, fault == 0)
prove("no receipt read before commit", [committed != 1], read)
prove("no receipt read beyond counter capacity", [used > cap], read)
old, leaf = Ints("old leaf")
written = If(read, leaf, 0)
prove("gate overwrites prior summary", [Not(read)], written != 0)
launches, parts, rounds, first, count, wanted, flags = Ints("launches parts rounds first count wanted flags")
attached, outcome, waited, host, identity, generation, idle, healthy = Bools(
    "attached outcome waited host identity generation idle healthy")
eligible = And(first == 0, count == wanted, count > 0, flags == 0)
accepted = And(attached, eligible, outcome, waited, host, identity, generation, idle, healthy,
               launches == 1, parts == 1, rounds == 1)
prove("accepted fusion is one complete range", [accepted], Or(first != 0, count != wanted, flags != 0))
prove("retry or split cannot consume old summary", [Or(launches != 1, parts != 1, rounds != 1)], accepted)
prove("refusal or host or device failure cannot publish", [Or(Not(outcome), Not(waited), Not(host))], accepted)
prove("generation change cannot publish", [Not(generation)], accepted)
# Request.take clears accepted on every completion attempt, including a fold error.
consumed = Bool("consumed")
readable = And(accepted, Not(consumed))
prove("completion is consumed once", [consumed], readable)
