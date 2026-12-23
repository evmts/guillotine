#!/usr/bin/env python3
"""Prove that the straight-run driver simulates the one-opcode driver, on a model, with Z3.

The model is written by hand from the Blood sources; DRIVER.md maps it to them and lists
the assumptions. Prints one JSON report to stdout; exits 0 only if every claim is proved,
the example run exists and every mutant has a counterexample.
"""

from __future__ import annotations

import json
import sys
from typing import NamedTuple

import z3

TIMEOUT_MS = 60_000
RUNNING = 255
ACTIONS = ("none", "create", "call", "halt")
NONE, CREATE, CALL, HALT = map(z3.IntVal, range(4))
LOCATIONS = ("enter", "loop", "return", "done", "acted")
ENTER, LOOP, RETURN, DONE, ACTED = map(z3.IntVal, range(5))
VM, CTX, HOST = map(z3.IntVal, range(3))

INT, BYTE = z3.IntSort(), z3.BitVecSort(8)
CODE, MAP, DATA = map(z3.DeclareSort, ("Code", "Map", "Data"))
STORED = z3.Bool("stored")  # code_at != 0
size = z3.Function("size", CODE, INT)
length = z3.Function("length", MAP, INT)
byte = z3.Function("byte", CODE, INT, BYTE)
jumpdests = z3.Function("jumpdests", CODE, MAP)


class Core(NamedTuple):
    """What both drivers share. `data` is everything else a handler reads or writes."""

    code: z3.ExprRef
    map: z3.ExprRef
    pc: z3.ArithRef
    gas: z3.ArithRef
    data: z3.ExprRef
    status: z3.ArithRef


class Old(NamedTuple):
    core: Core
    action: z3.ArithRef


class New(NamedTuple):
    core: Core
    action: z3.ArithRef
    loc: z3.ArithRef
    mapped: z3.BoolRef  # The locals of one `call_run_straight`: the flag and two slices.
    code: z3.ExprRef
    map: z3.ExprRef


# Results of the opaque handlers, as functions of the handler and everything it is given.
AFTER = {
    name: z3.Function(f"{name}_after", INT, BYTE, CODE, MAP, INT, INT, DATA, sort)
    for name, sort in zip(Core._fields, (CODE, MAP, INT, INT, DATA, INT))
}

# Name -> the query that must find a counterexample.
MUTANTS = {
    "an unmapped jump runs": "differs",
    "a call opcode runs as a plain step": "differs",
    "the map is never built": "differs",
    "the second run keeps the old map": "differs",
    "the second run skips the jump": "differs",
    "a halt is reported as running": "differs",
    "a plain step changes the code": "differs",
    "a plain step is free": "loops",
}


def one_of(op, *values):
    return z3.Or(*(op == value for value in values))


def between(op, low, high):
    return z3.And(z3.UGE(op, low), z3.ULE(op, high))


def is_create(op):
    return one_of(op, 0xF0, 0xF5, 0xFF)


def is_call(op):
    return one_of(op, 0x3D, 0x3E, 0xF1, 0xF2, 0xF4, 0xFA)


def is_ctx(op):
    return z3.Or(between(op, 0x30, 0x34), between(op, 0x3A, 0x3C), between(op, 0x3F, 0x4A), between(op, 0xA0, 0xA4))


def is_storage(op):
    return one_of(op, 0x54, 0x55, 0x5C, 0x5D)


def is_jump(op):
    return one_of(op, 0x56, 0x57)


def pick(guard, yes, no):
    if isinstance(yes, tuple):
        return type(yes)(*(pick(guard, a, b) for a, b in zip(yes, no)))
    return z3.If(guard, yes, no)


def same(a, b):
    if isinstance(a, tuple):
        return z3.And(*(same(x, y) for x, y in zip(a, b)))
    return a == b


def fetch(code, pc):
    return z3.If(pc < size(code), byte(code, pc), z3.BitVecVal(0, 8))


def has_map(c: Core):
    return z3.Or(z3.Not(STORED), length(c.map) == size(c.code))


def build(c: Core) -> Core:
    return c._replace(map=z3.If(has_map(c), c.map, jumpdests(c.code)))


def dispatch(c: Core, op, code, jumps, bug="") -> Core:
    route = z3.If(is_ctx(op), CTX, z3.If(is_storage(op), HOST, VM))
    after = Core(*(AFTER[name](route, op, code, jumps, c.pc, c.gas, c.data) for name in Core._fields))
    return after._replace(map=c.map, code=after.code if bug == "a plain step changes the code" else c.code)


def old_input(o: Old):
    op = fetch(o.core.code, o.core.pc)
    ready = pick(is_jump(op), build(o.core), o.core)
    return ready, op, ready.code, ready.map


def old_step(o: Old, bug="") -> Old:
    """One cycle: fetch, then a create, a call, or one plain opcode with its map built first."""
    op = fetch(o.core.code, o.core.pc)
    after = dispatch(*old_input(o), bug)
    plain = Old(after, z3.If(after.status == RUNNING, NONE, HALT))
    cycle = pick(is_create(op), Old(o.core, CREATE), pick(is_call(op), Old(o.core, CALL), plain))
    return pick(o.action == NONE, cycle, o)


def new_input(n: New):
    return n.core, fetch(n.code, n.core.pc), n.code, n.map


def stops(n: New, bug=""):
    op = fetch(n.code, n.core.pc)
    call = z3.BoolVal(False) if bug == "a call opcode runs as a plain step" else is_call(op)
    jump = z3.BoolVal(False) if bug == "an unmapped jump runs" else z3.And(z3.Not(n.mapped), is_jump(op))
    return z3.Or(n.core.status != RUNNING, is_create(op), call, jump)


def new_step(n: New, bug="") -> New:
    """One micro-step of `call_run_plain`, `call_run_straight` or the handler choice after them."""
    c, op = n.core, fetch(n.core.code, n.core.pc)
    running = c.status == RUNNING
    enter = n._replace(loc=LOOP, mapped=has_map(c), code=c.code, map=c.map)
    loop = pick(stops(n, bug), n._replace(loc=RETURN), n._replace(core=dispatch(*new_input(n), bug)))

    built = build(c)
    if bug == "the second run skips the jump":
        built = built._replace(pc=c.pc + 1)
    jumps = c.map if bug == "the second run keeps the old map" else built.map
    again = New(built, n.action, LOOP, z3.BoolVal(True), c.code, jumps)
    done = n._replace(loc=DONE)
    if bug == "a halt is reported as running":
        done = done._replace(core=c._replace(status=z3.IntVal(RUNNING)))
    finished = z3.Or(n.mapped, z3.Not(running), z3.Not(is_jump(op)))
    leave = done if bug == "the map is never built" else pick(finished, done, again)

    acted = n._replace(loc=ACTED, action=z3.If(running, z3.If(is_create(op), CREATE, CALL), HALT))
    after_loop = pick(n.loc == RETURN, leave, pick(n.loc == DONE, acted, n))
    return pick(n.loc == ENTER, enter, pick(n.loc == LOOP, loop, after_loop))


def assume(c: Core, op, code, jumps, bug="") -> list:
    """The assumptions about `vm_jumpdests` and the gas of one plain step, at one handler input."""
    after = dispatch(c, op, code, jumps, bug)
    paid = z3.BoolVal(True) if bug == "a plain step is free" else z3.Implies(after.status == RUNNING, after.gas < c.gas)
    maps = [z3.And(size(x) >= 0, length(jumpdests(x)) == size(x)) for x in (c.code, code)]
    return [*maps, after.pc >= 0, after.gas >= 0, after.gas <= c.gas, paid]


def related(o: Old, n: New):
    """The simulation relation. Only a map that the new driver has just built may differ."""
    c, op = n.core, fetch(n.core.code, n.core.pc)
    running, in_run = c.status == RUNNING, one_of(n.loc, LOOP, RETURN)
    special, waiting = z3.Or(is_create(op), is_call(op)), z3.And(z3.Not(n.mapped), is_jump(op))
    early = z3.And(n.loc == LOOP, running, is_jump(op), z3.Not(has_map(o.core)), c.map == jumpdests(c.code))
    return z3.And(
        same(o.core._replace(map=c.map), c),
        z3.Or(o.core.map == c.map, early),
        z3.Implies(in_run, z3.And(n.mapped == has_map(c), n.code == c.code, n.map == c.map)),
        z3.Implies(n.loc == ENTER, running),
        z3.Implies(z3.And(n.loc == RETURN, running), z3.Or(special, waiting)),
        z3.Implies(z3.And(n.loc == DONE, running), special),
        z3.If(n.loc == ACTED, n.action == o.action, z3.And(n.action == NONE, o.action == z3.If(running, NONE, HALT))),
    )


def rank(n: New):
    running, unmapped = n.core.status == RUNNING, z3.Not(n.mapped)
    loop = z3.If(running, z3.If(unmapped, 6, 4), 3)
    leave = z3.If(z3.And(running, unmapped), 5, 2)
    after_loop = z3.If(n.loc == RETURN, leave, z3.If(n.loc == DONE, 1, 0))
    return z3.If(n.loc == ENTER, 7, z3.If(n.loc == LOOP, loop, after_loop))


def core(tag: str) -> Core:
    return Core(*(z3.Const(f"{name}_{tag}", sort) for name, sort in zip(Core._fields, (CODE, MAP, INT, INT, DATA, INT))))


def new_state(c: Core, loc, action) -> New:
    return New(c, action, loc, z3.Bool("mapped"), z3.Const("code_slice", CODE), z3.Const("map_slice", MAP))


def decide(facts: list) -> tuple[str, z3.ModelRef | None]:
    solver = z3.Solver()
    solver.set("timeout", TIMEOUT_MS)
    solver.add(*facts)
    answer = str(solver.check())
    return answer, solver.model() if answer == "sat" else None


def verdict(facts: list, claim) -> str:
    return {"unsat": "proved", "sat": "refuted"}.get(decide([*facts, z3.Not(claim)])[0], "unknown")


def prove_guards() -> dict[str, str]:
    op = z3.BitVec("op", 8)
    classes = [guard(op) for guard in (is_create, is_call, is_ctx, is_storage, is_jump)]
    ctx_first = z3.If(is_ctx(op), CTX, z3.If(is_storage(op), HOST, VM))
    storage_first = z3.If(is_storage(op), HOST, z3.If(is_ctx(op), CTX, VM))
    return {
        "no opcode is in two classes": verdict([], z3.AtMost(*classes, 1)),
        "dispatch order does not matter": verdict([], ctx_first == storage_first),
    }


def prove_simulation(bug="") -> dict[str, str]:
    """Entry, then one step of the new driver from any related pair that has not acted."""
    c = core("new")
    entry = verdict([c.status == RUNNING], related(Old(c, NONE), new_state(c, ENTER, NONE)))

    o, n = Old(core("old"), z3.Int("old_action")), new_state(c, z3.Int("loc"), z3.Int("new_action"))
    op = fetch(c.code, c.pc)
    plain = z3.And(n.loc == LOOP, z3.Not(stops(n)))
    moves = z3.Or(plain, z3.And(n.loc == DONE, c.status == RUNNING))
    a, b = pick(moves, old_step(o, bug), o), new_step(n, bug)
    facts = [related(o, n), n.loc >= ENTER, n.loc < ACTED, c.pc >= 0, c.gas >= 0, *assume(*new_input(n), bug)]
    acted = b.loc == ACTED
    claims = {
        "the relation is kept": related(a, b),
        "the old driver moves only while running": z3.Implies(moves, o.action == NONE),
        "a stutter changes at most the map": z3.Implies(z3.Not(moves), same(b.core._replace(map=c.map), c)),
        "a jump runs with a complete map": z3.Implies(z3.And(plain, is_jump(op)), z3.And(has_map(c), n.map == c.map)),
        "a missing map interrupts once": z3.Implies(z3.And(one_of(n.loc, LOOP, RETURN), n.mapped), b.mapped),
        "actions agree with equal state": z3.Implies(acted, z3.And(same(a.core, b.core), a.action == b.action)),
        "create and call handlers get their opcodes": z3.Implies(
            acted, z3.And(z3.Implies(b.action == CREATE, is_create(op)), z3.Implies(b.action == CALL, is_call(op)))
        ),
        "gas, then rank, decreases": z3.And(
            b.core.gas >= 0, z3.Or(b.core.gas < c.gas, z3.And(b.core.gas == c.gas, rank(b) < rank(n))), rank(b) >= 0
        ),
    }
    return {"entry is related": entry, **{name: verdict(facts, claim) for name, claim in claims.items()}}


def run(bug="") -> tuple[list, list[Old], list[New]]:
    """Both drivers from one entry state: up to two old cycles and the eight new steps that cover them."""
    c = core("entry")
    olds, news = [Old(c, NONE)], [new_state(c, ENTER, NONE)]
    facts = [c.status == RUNNING, c.pc >= 0, c.gas >= 0, z3.Or(length(c.map) == 0, c.map == jumpdests(c.code))]
    for _ in range(2):
        facts += assume(*old_input(olds[-1]), bug)
        olds.append(old_step(olds[-1], bug))
    for _ in range(8):
        facts += assume(*new_input(news[-1]), bug)
        news.append(new_step(news[-1], bug))
    return facts, olds, news


def describe(model: z3.ModelRef, olds: list[Old], news: list[New]) -> dict:
    def row(state) -> dict:
        c = state.core
        terms = (fetch(c.code, c.pc), c.pc, c.gas, c.status, state.action)
        op, pc, gas, status, action = (model.eval(term, model_completion=True).as_long() for term in terms)
        entry = {"op": f"0x{op:02x}", "pc": pc, "gas": gas, "status": status, "action": ACTIONS[action]}
        if isinstance(state, New):
            entry["at"] = LOCATIONS[model.eval(state.loc, model_completion=True).as_long()]
        return entry

    return {"old": [row(o) for o in olds], "new": [row(n) for n in news]}


def search(query: str, bug="") -> tuple[str, dict | None]:
    facts, olds, news = run(bug)
    o, n = olds[-1], news[-1]
    both = z3.And(o.action != NONE, n.action != NONE)
    goal = {
        "differs": z3.And(both, z3.Not(z3.And(same(o.core, n.core), o.action == n.action))),
        "loops": same(news[1], news[2]),
        # A missing map, then a jump, then a call.
        "example": z3.And(both, z3.Not(has_map(olds[0].core)), is_jump(old_input(olds[0])[1]), n.action == CALL),
    }[query]
    answer, model = decide([*facts, goal])
    return answer, describe(model, olds, news) if model else None


def verify() -> dict:
    guards, simulation = prove_guards(), prove_simulation()
    example, example_run = search("example")
    controls = {query: search(query)[0] for query in ("differs", "loops")}
    mutants = {}
    for bug, query in MUTANTS.items():
        answer, witness = search(query, bug)
        mutants[bug] = {"query": query, "mutant": answer, "control": controls[query], "counterexample": witness}
    return {
        "passed": all(result == "proved" for result in [*guards.values(), *simulation.values()])
        and example == "sat"
        and all((entry["mutant"], entry["control"]) == ("sat", "unsat") for entry in mutants.values()),
        "scope": "handwritten model of the control flow, not a proof of the compiled code; see DRIVER.md",
        "z3": z3.get_version_string(),
        "guards": guards,
        "simulation": simulation,
        "example": {"answer": example, "run": example_run},
        "mutants": mutants,
    }


def main() -> int:
    report = verify()
    print(json.dumps(report, indent=2))
    return int(not report["passed"])


if __name__ == "__main__":
    sys.exit(main())
