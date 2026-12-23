#!/usr/bin/env python3
"""Prove the code store and lazy jump map invariant by induction, on a model, with Z3.

The model is written by hand from the Blood sources. It is not derived from the
sources or the compiled IR. CACHE.md maps each step to production code and lists
what remains unproved. Prints one JSON report to stdout; exits 0 only if every
claim is proved and every mutant has a counterexample.

No query has a quantifier. A claim is refuted at fresh constants, and the invariant
is assumed only at chosen terms. That is sound: fewer assumptions cannot help a proof.
"""

from __future__ import annotations

import itertools
import json
import sys
from typing import Callable, NamedTuple

import z3

TIMEOUT_MS = 60_000

INT = z3.IntSort()
CODE = z3.DeclareSort("Code")
MAP = z3.DeclareSort("Map")
# Address key to code position. 0 means no entry, as `ctx_code_at` reports it.
LOOKUPS = z3.ArraySort(INT, INT)

KEYS = z3.Int("keys")  # Addresses are 0..keys - 1, for any number of keys.
EMPTY = z3.Const("empty_code", CODE)
NONE = z3.Const("no_map", MAP)
size = z3.Function("size", CODE, INT)
length = z3.Function("length", MAP, INT)
jumpdests = z3.Function("jumpdests", CODE, MAP)


class State(NamedTuple):
    codes: z3.ArrayRef
    dests: z3.ArrayRef
    clen: z3.ArithRef
    dlen: z3.ArithRef
    index: z3.ArrayRef
    ulen: z3.ArithRef
    ukey: z3.ArrayRef
    uold: z3.ArrayRef
    depth: z3.ArithRef
    f_at: z3.ArrayRef
    f_len: z3.ArrayRef  # CallSnapshot.codes_len
    f_undo: z3.ArrayRef  # CallSnapshot.code_undo
    # Ghosts, which production does not store.
    hist: z3.ArrayRef  # hist[n] is `index` when the undo log had n entries.
    f_index: z3.ArrayRef  # `index` when the frame's snapshot was taken.
    f_codes: z3.ArrayRef  # `codes` when the frame's snapshot was taken.


SORTS = {
    "codes": z3.ArraySort(INT, CODE),
    "dests": z3.ArraySort(INT, MAP),
    "clen": INT,
    "dlen": INT,
    "index": LOOKUPS,
    "ulen": INT,
    "ukey": LOOKUPS,
    "uold": LOOKUPS,
    "depth": INT,
    "f_at": LOOKUPS,
    "f_len": LOOKUPS,
    "f_undo": LOOKUPS,
    "hist": z3.ArraySort(INT, LOOKUPS),
    "f_index": z3.ArraySort(INT, LOOKUPS),
    "f_codes": z3.ArraySort(INT, z3.ArraySort(INT, CODE)),
}


class Params(NamedTuple):
    """The free inputs of one step. A step reads only those it lists in `uses`."""

    key: z3.ArithRef
    code: z3.ExprRef
    at: z3.ArithRef
    to: z3.ArithRef  # The frame whose snapshot is reverted to.
    stored: z3.BoolRef  # Whether the new frame runs stored code.


class Claim(NamedTuple):
    """A statement for all indexes. `kinds` has one letter for each: i code, k key, u undo entry, f frame."""

    kinds: str
    holds: Callable


class Step(NamedTuple):
    uses: tuple[str, ...]
    guard: Callable  # (before, params)
    apply: Callable  # (before, params) -> after
    claims: dict[str, Claim]  # holds(before, after, params, *indexes)


class Mutant(NamedTuple):
    step: str
    apply: Callable
    trace: tuple[str, ...]  # From the initial state. Every use of `step` is mutated.
    breaks: str  # The claim that fails after the last step.


def within(x, end):
    return z3.And(x >= 0, x < end)


def least(x, y):
    return z3.If(x < y, x, y)


def symbolic() -> State:
    return State(**{name: z3.Const(name, SORTS[name]) for name in State._fields})


def params(tag) -> Params:
    return Params(
        key=z3.Int(f"key_{tag}"),
        code=z3.Const(f"code_{tag}", CODE),
        at=z3.Int(f"at_{tag}"),
        to=z3.Int(f"to_{tag}"),
        stored=z3.Bool(f"stored_{tag}"),
    )


def axioms(codes, maps=()) -> list:
    """What the model knows about `vm_jumpdests`: a map is as long as its code, and only one map is empty.

    Given at the listed terms only. A model extends to every other code (size 0, no map) and
    every other map (length 1), so a `sat` answer is not an artifact of the missing instances.
    """
    codes = [EMPTY, *codes]
    facts = [KEYS >= 1, size(EMPTY) == 0, length(NONE) == 0]
    for code in codes:
        facts += [size(code) >= 0, length(jumpdests(code)) == size(code)]
    for item in [*maps, *(jumpdests(code) for code in codes)]:
        facts += [length(item) >= 0, (length(item) == 0) == (item == NONE)]
    return facts


# The inductive invariant.
INVARIANT = {
    "paired lengths": Claim("", lambda s: z3.And(s.clen >= 1, s.dlen == s.clen, s.ulen >= 0, s.depth >= 0)),
    "position 0 is empty": Claim("", lambda s: z3.And(s.codes[0] == EMPTY, s.dests[0] == NONE)),
    "maps match code": Claim(
        "i",
        lambda s, i: z3.Implies(within(i, s.clen), z3.Or(s.dests[i] == NONE, s.dests[i] == jumpdests(s.codes[i]))),
    ),
    "lookups are in bounds": Claim("k", lambda s, k: z3.Implies(within(k, KEYS), within(s.index[k], s.clen))),
    "undo log head": Claim("", lambda s: s.hist[s.ulen] == s.index),
    "undo log": Claim(
        "u",
        lambda s, u: z3.Implies(within(u, s.ulen), s.hist[u] == z3.Store(s.hist[u + 1], s.ukey[u], s.uold[u])),
    ),
    "frame code is older than its snapshot": Claim(
        "f",
        lambda s, f: z3.Implies(
            within(f, s.depth),
            z3.And(
                within(s.f_at[f], s.f_len[f]),
                s.f_len[f] <= s.clen,
                s.f_undo[f] >= 0,
                s.f_undo[f] <= s.ulen,
                s.f_index[f] == s.hist[s.f_undo[f]],
            ),
        ),
    ),
    "snapshots are nested": Claim(
        "ff",
        lambda s, f, g: z3.Implies(
            z3.And(f >= 0, f <= g, g < s.depth), z3.And(s.f_len[f] <= s.f_len[g], s.f_undo[f] <= s.f_undo[g])
        ),
    ),
    "snapshot code is intact": Claim(
        "fi",
        lambda s, f, i: z3.Implies(z3.And(within(f, s.depth), within(i, s.f_len[f])), s.codes[i] == s.f_codes[f][i]),
    ),
    "snapshot lookups are in bounds": Claim(
        "fk",
        lambda s, f, k: z3.Implies(z3.And(within(f, s.depth), within(k, KEYS)), within(s.f_index[f][k], s.f_len[f])),
    ),
}

# What every step guarantees, besides keeping the invariant.
EVERY_STEP = {
    "stored code is immutable": Claim(
        "i", lambda s, a, p, i: z3.Implies(within(i, least(s.clen, a.clen)), a.codes[i] == s.codes[i])
    ),
    "surviving frames keep their code": Claim(
        "f",
        lambda s, a, p, f: z3.Implies(
            within(f, least(s.depth, a.depth)),
            z3.And(
                a.f_at[f] == s.f_at[f],
                within(a.f_at[f], a.clen),
                a.f_at[f] < a.dlen,
                a.codes[a.f_at[f]] == s.codes[s.f_at[f]],
            ),
        ),
    ),
    "frames read the code they entered with": Claim(
        "f", lambda s, a, p, f: z3.Implies(within(f, a.depth), a.codes[a.f_at[f]] == a.f_codes[f][a.f_at[f]])
    ),
}


def initial() -> State:
    """`ctx_codes` and `call_journal_new`."""
    s = symbolic()
    lookups = z3.K(INT, z3.IntVal(0))
    return s._replace(
        codes=z3.K(INT, EMPTY),
        dests=z3.K(INT, NONE),
        clen=z3.IntVal(1),
        dlen=z3.IntVal(1),
        index=lookups,
        ulen=z3.IntVal(0),
        depth=z3.IntVal(0),
        hist=z3.Store(s.hist, 0, lookups),
    )


def store_code(s: State, code) -> State:
    return s._replace(
        codes=z3.Store(s.codes, s.clen, code),
        dests=z3.Store(s.dests, s.dlen, NONE),
        clen=s.clen + 1,
        dlen=s.dlen + 1,
    )


def preload(s: State, p: Params) -> State:
    index = z3.Store(s.index, p.key, s.clen)
    return store_code(s, p.code)._replace(index=index, hist=z3.Store(s.hist, s.ulen, index))


def set_code(s: State, p: Params) -> State:
    index = z3.Store(s.index, p.key, s.clen)
    return store_code(s, p.code)._replace(
        index=index,
        ukey=z3.Store(s.ukey, s.ulen, p.key),
        uold=z3.Store(s.uold, s.ulen, s.index[p.key]),
        ulen=s.ulen + 1,
        hist=z3.Store(s.hist, s.ulen + 1, index),
    )


def map_code(s: State, p: Params) -> State:
    built = z3.Store(s.dests, p.at, jumpdests(s.codes[p.at]))
    return s._replace(dests=z3.If(length(s.dests[p.at]) == size(s.codes[p.at]), s.dests, built))


def enter(s: State, p: Params) -> State:
    return s._replace(
        f_at=z3.Store(s.f_at, s.depth, z3.If(p.stored, s.index[p.key], 0)),
        f_len=z3.Store(s.f_len, s.depth, s.clen),
        f_undo=z3.Store(s.f_undo, s.depth, s.ulen),
        f_index=z3.Store(s.f_index, s.depth, s.index),
        f_codes=z3.Store(s.f_codes, s.depth, s.codes),
        depth=s.depth + 1,
    )


def revert(s: State, p: Params) -> State:
    """`call_revert_codes`. `loop_lemma` proves that its loop ends with the index used here."""
    return s._replace(
        clen=least(s.clen, s.f_len[p.to]),
        dlen=least(s.dlen, s.f_len[p.to]),
        ulen=s.f_undo[p.to],
        index=s.hist[s.f_undo[p.to]],
        depth=p.to,
    )


def commit(s: State, p: Params) -> State:
    return s._replace(depth=s.depth - 1)


def clear_undo(s: State, p: Params) -> State:
    return s._replace(ulen=z3.IntVal(0), hist=z3.Store(s.hist, 0, s.index))


def destroy(s: State, p: Params) -> State:
    index = z3.Store(s.index, p.key, 0)
    return s._replace(index=index, hist=z3.Store(s.hist, 0, index))


def between_transactions(s: State):
    return z3.And(s.depth == 0, s.ulen == 0)


NEW_CODE = {
    "new code is found and has no map": Claim(
        "", lambda s, a, p: z3.And(a.codes[a.index[p.key]] == p.code, a.dests[a.index[p.key]] == NONE)
    ),
    "other addresses keep their code": Claim(
        "k",
        lambda s, a, p, k: z3.Implies(
            z3.And(within(k, KEYS), k != p.key),
            z3.And(a.index[k] == s.index[k], a.codes[a.index[k]] == s.codes[s.index[k]]),
        ),
    ),
}

STEPS = {
    "preload": Step(
        ("key", "code"),
        lambda s, p: z3.And(between_transactions(s), within(p.key, KEYS), s.index[p.key] == 0),
        preload,
        NEW_CODE,
    ),
    "set_code": Step(("key", "code"), lambda s, p: within(p.key, KEYS), set_code, NEW_CODE),
    "map": Step(
        ("at",),
        lambda s, p: within(p.at, s.clen),
        map_code,
        {
            "the jump map is exact": Claim("", lambda s, a, p: a.dests[p.at] == jumpdests(a.codes[p.at])),
            "other maps are unchanged": Claim("i", lambda s, a, p, i: z3.Implies(i != p.at, a.dests[i] == s.dests[i])),
        },
    ),
    "enter": Step(("key", "stored"), lambda s, p: within(p.key, KEYS), enter, {}),
    "revert": Step(
        ("to",),
        lambda s, p: within(p.to, s.depth),
        revert,
        {
            "the snapshot fits": Claim(
                "", lambda s, a, p: z3.And(s.f_len[p.to] <= s.clen, s.f_undo[p.to] <= s.ulen)
            ),
            "the snapshot's lookups are back": Claim("", lambda s, a, p: a.index == s.f_index[p.to]),
            "the snapshot's code is back": Claim(
                "i",
                lambda s, a, p, i: z3.And(
                    a.clen == s.f_len[p.to], z3.Implies(within(i, a.clen), a.codes[i] == s.f_codes[p.to][i])
                ),
            ),
        },
    ),
    "commit": Step((), lambda s, p: s.depth > 0, commit, {}),
    "clear_undo": Step((), lambda s, p: s.depth == 0, clear_undo, {}),
    "destroy": Step(
        ("key",),
        lambda s, p: z3.And(between_transactions(s), within(p.key, KEYS)),
        destroy,
        {"a destroyed account has no code": Claim("", lambda s, a, p: a.codes[a.index[p.key]] == EMPTY)},
    ),
}


def mutant_oldest_first(s: State, p: Params) -> State:
    """Undoes exactly two entries, in the wrong order."""
    first = s.f_undo[p.to]
    index = z3.Store(s.index, s.ukey[first], s.uold[first])
    return revert(s, p)._replace(index=z3.Store(index, s.ukey[first + 1], s.uold[first + 1]))


def mutant_drops_one_more(s: State, p: Params) -> State:
    a = revert(s, p)
    return a._replace(clen=a.clen - 1, dlen=a.dlen - 1)


MUTANTS = {
    "revert keeps the old maps": Mutant(
        "revert",
        lambda s, p: revert(s, p)._replace(dlen=s.dlen),
        ("enter", "set_code", "map", "revert", "set_code", "map"),
        "the jump map is exact",
    ),
    "new code gets no map slot": Mutant(
        "set_code", lambda s, p: set_code(s, p)._replace(dests=s.dests, dlen=s.dlen), ("set_code",), "paired lengths"
    ),
    "the map is never built": Mutant("map", lambda s, p: s, ("set_code", "map"), "the jump map is exact"),
    "the map goes to the next position": Mutant(
        "map",
        lambda s, p: s._replace(dests=z3.Store(s.dests, p.at + 1, jumpdests(s.codes[p.at]))),
        ("set_code", "set_code", "map"),
        "maps match code",
    ),
    "code is replaced in place": Mutant(
        "set_code",
        lambda s, p: s._replace(codes=z3.Store(s.codes, s.index[p.key], p.code)),
        ("preload", "enter", "set_code"),
        "surviving frames keep their code",
    ),
    "revert leaves the index": Mutant(
        "revert",
        lambda s, p: revert(s, p)._replace(index=s.index),
        ("enter", "set_code", "revert"),
        "lookups are in bounds",
    ),
    "revert undoes the oldest change first": Mutant(
        "revert", mutant_oldest_first, ("enter", "set_code", "set_code", "revert"), "lookups are in bounds"
    ),
    "revert stops one change early": Mutant(
        "revert",
        lambda s, p: revert(s, p)._replace(index=s.hist[s.f_undo[p.to] + 1]),
        ("enter", "set_code", "revert"),
        "lookups are in bounds",
    ),
    "revert drops one code too many": Mutant(
        "revert", mutant_drops_one_more, ("preload", "enter", "enter", "revert"), "surviving frames keep their code"
    ),
    "the snapshot misses the frame's code": Mutant(
        "enter",
        lambda s, p: enter(s, p)._replace(f_len=z3.Store(s.f_len, s.depth, s.clen - 1)),
        ("preload", "enter"),
        "frame code is older than its snapshot",
    ),
}

# Uses every step, so no guard or invariant is unsatisfiable.
FULL_TRACE = (
    "preload", "enter", "enter", "set_code", "map", "revert", "set_code", "map", "commit", "clear_undo", "destroy",
)  # fmt: skip


def decide(facts: list) -> tuple[str, z3.ModelRef | None]:
    solver = z3.Solver()
    solver.set("timeout", TIMEOUT_MS)
    solver.add(*facts)
    answer = str(solver.check())
    return answer, solver.model() if answer == "sat" else None


def verdict(facts: list, claim) -> str:
    """`refuted` may be a state that cannot occur: the proof assumes the invariant at chosen terms only."""
    return {"unsat": "proved", "sat": "refuted"}.get(decide([*facts, z3.Not(claim)])[0], "unknown")


def witnesses(kinds: str) -> list:
    return [z3.Int(f"any_{kind}{n}") for n, kind in enumerate(kinds)]


def assume(s: State, p: Params, kinds: str = "", at: list = (), codes: list = ()) -> list:
    """The invariant and axioms at `at`, whose index kinds are `kinds`, and at the terms every step needs."""
    given = {kind: [term for k, term in zip(kinds, at) if k == kind] for kind in "ikuf"}
    frames = [*given["f"], p.to, s.depth - 1]
    terms = {
        "i": [*given["i"], z3.IntVal(0), p.at, *(s.f_at[f] for f in frames)],
        "k": [*given["k"], p.key],
        "u": given["u"],
        "f": frames,
    }
    facts = axioms([p.code, *codes, *(s.codes[i] for i in terms["i"])], [s.dests[i] for i in terms["i"]])
    for claim in INVARIANT.values():
        for args in itertools.product(*(terms[kind] for kind in claim.kinds)):
            facts.append(claim.holds(s, *args))
    return facts


def after_step(step: Step) -> dict[str, Claim]:
    """Every claim about a step, as holds(before, after, params, *indexes)."""
    kept = {
        name: Claim(claim.kinds, lambda s, a, p, *at, holds=claim.holds: holds(a, *at))
        for name, claim in INVARIANT.items()
    }
    return {**kept, **EVERY_STEP, **step.claims}


def prove_initial() -> dict[str, str]:
    s = initial()
    return {
        name: verdict(axioms([]), claim.holds(s, *witnesses(claim.kinds))) for name, claim in INVARIANT.items()
    }


def prove_step(name: str, apply: Callable | None = None) -> dict[str, str]:
    """The induction step, from any state where the invariant holds."""
    step, s, p = STEPS[name], symbolic(), params("step")
    after = (apply or step.apply)(s, p)
    results = {}
    for title, claim in after_step(step).items():
        at = witnesses(claim.kinds)
        facts = [*assume(s, p, claim.kinds, at), step.guard(s, p)]
        results[title] = verdict(facts, claim.holds(s, after, p, *at))
    return results


def loop_lemma() -> dict[str, str]:
    """The loop of `call_revert_codes` keeps `index == hist[i]`, so it ends at `hist[to.code_undo]`."""
    s, p = symbolic(), params("loop")
    i, index = z3.Int("i"), z3.Const("loop_index", LOOKUPS)
    end = s.f_undo[p.to]
    facts = [*assume(s, p, "u", [i - 1]), within(p.to, s.depth)]
    body = [*facts, end < i, i <= s.ulen, index == s.hist[i]]
    undone = z3.Store(index, s.ukey[i - 1], s.uold[i - 1])
    return {
        "undo loop starts": verdict(facts, z3.And(end <= s.ulen, s.index == s.hist[s.ulen])),
        "undo loop reads a logged entry": verdict(body, within(i - 1, s.ulen)),
        "undo loop takes one step back": verdict(body, undone == s.hist[i - 1]),
    }


def reuse_lemma() -> dict[str, str]:
    """Revert, then store and map new code: it lands on the first dropped position with its own map."""
    s, p, q = symbolic(), params("revert"), params("store")
    at = s.f_len[p.to]
    a = set_code(revert(s, p), q)
    b = map_code(a, q._replace(at=at))
    facts = [*assume(s, p, codes=[q.code]), within(p.to, s.depth), within(q.key, KEYS)]
    return {
        "reused position holds the new code": verdict(facts, z3.And(a.index[q.key] == at, b.codes[at] == q.code)),
        "reused position has no old map": verdict(facts, a.dests[at] == NONE),
        "reused position gets the new map": verdict(facts, b.dests[at] == jumpdests(q.code)),
    }


class Run(NamedTuple):
    facts: list
    before: State
    after: State
    inputs: list[Params]


def run(trace: tuple[str, ...], mutant: Mutant | None = None) -> Run:
    """Every run of `trace` from the initial state, with free inputs."""
    before = after = initial()
    inputs = [params(n) for n in range(len(trace))]
    facts = axioms([p.code for p in inputs])
    for name, p in zip(trace, inputs):
        before = after
        facts.append(STEPS[name].guard(before, p))
        mutated = mutant is not None and mutant.step == name
        after = (mutant.apply if mutated else STEPS[name].apply)(before, p)
    return Run(facts, before, after, inputs)


def describe(model: z3.ModelRef, trace: tuple[str, ...], inputs: list[Params], at: list = ()) -> dict:
    def value(term) -> str:
        return str(model.eval(term, model_completion=True))

    steps = []
    for name, p in zip(trace, inputs):
        entry = {"step": name, **{use: value(getattr(p, use)) for use in STEPS[name].uses}}
        if "code" in entry:
            entry["code_size"] = value(size(p.code))
        steps.append(entry)
    return {"trace": steps, "at": {str(term): value(term) for term in at}}


def check_trace() -> dict:
    result = run(FULL_TRACE)
    answer, model = decide(result.facts)
    return {"answer": answer, "example": describe(model, FULL_TRACE, result.inputs) if model else None}


def check_mutant(mutant: Mutant) -> dict:
    """Requires a run that breaks the claim with the mutant and none with the real step."""
    claim = after_step(STEPS[mutant.trace[-1]])[mutant.breaks]
    at = witnesses(claim.kinds)

    def search(applied: Mutant | None):
        found = run(mutant.trace, applied)
        broken = z3.Not(claim.holds(found.before, found.after, found.inputs[-1], *at))
        return found, *decide([*found.facts, broken])

    _, control, _ = search(None)
    found, answer, model = search(mutant)
    return {
        "breaks": mutant.breaks,
        "mutant": answer,
        "control": control,
        "counterexample": describe(model, mutant.trace, found.inputs, at) if model else None,
    }


def verify() -> dict:
    proofs = {"initial": prove_initial(), **{name: prove_step(name) for name in STEPS}}
    lemmas = {**loop_lemma(), **reuse_lemma()}
    trace = check_trace()
    mutants = {name: check_mutant(mutant) for name, mutant in MUTANTS.items()}
    results = [*lemmas.values(), *(result for group in proofs.values() for result in group.values())]
    return {
        "passed": all(result == "proved" for result in results)
        and trace["answer"] == "sat"
        and all(entry["mutant"] == "sat" and entry["control"] == "unsat" for entry in mutants.values()),
        "scope": "handwritten model of the Blood sources, not a proof of the compiled code; see CACHE.md",
        "z3": z3.get_version_string(),
        "proofs": proofs,
        "lemmas": lemmas,
        "reachable": trace,
        "mutants": mutants,
    }


def main() -> int:
    report = verify()
    print(json.dumps(report, indent=2))
    return int(not report["passed"])


if __name__ == "__main__":
    sys.exit(main())
