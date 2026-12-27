#!/usr/bin/env python3
"""Exhaustive check of the grouped algorithm against sequential execution.

  check.py            every batch of three programs, every batch of four and of five from
                      smaller sets, all groupings, two base states, then random long batches
  check.py --mutants  switches single rules off and shows a batch that goes wrong for each

The random part takes its seed from --seed, so a failure replays. Exit status 0 means that the
rules of DESIGN.md gave the sequential result everywhere and every mutant was caught.
"""

import argparse
import concurrent.futures
import itertools
import random
import sys
import time

from engine import Engine, groupings, sequential
from lane import PROGRAMS

NAMES = tuple(PROGRAMS)
# Writes, restores, conditional chains, a rollback, blind credits, an unsupported transaction.
FOUR = ("a?", "a=1", "a=0", "b=a", "if a b=1", "if b a=1", "[b?;a=1]revert", "nonce a 0",
        "unsupported if !b", "x+1", "x?", "[x+1;x?]revert", "if x a=1", "coinbase?")
FIVE = ("a=1", "a=0", "b=a", "if b a=1", "x+1", "if x a=1")
BASES = ((0, 0, 0, 0), (1, 0, 1, 1))

# Rule that is switched off -> what goes wrong.
MUTANTS = {
    "final_value": "written = final value differs from the base state (rule 2, not sticky)",
    "revert_unsees": "a rollback removes the observed flag",
    "refuse_clean_group": "refuse when only the unsupported group is free of conflicts (rule 7)",
    "check_new_only": "records of kept groups take no part in the next check",
    "append_members": "a merged group appends its parts instead of keeping the block order",
    "restore_sum": "undo of a blind credit restores the old word instead of subtracting",
    "merge_forgets": "merging a sum into the observed value forgets the written flag (rule 10)",
    "ignore_credits": "blind credits are not compared with observers (rule 10)",
    "ignore_coinbase": "a transaction that observes the coinbase does not split the batch (rule 5)",
}


def compare(engine, names, groups, base, want):
    batch = (names, [PROGRAMS[n] for n in names])
    got = engine.execute(batch, groups, base)
    return None if got == want else got


def sweep(job):
    """All batches that start with one program. Returns the number of runs and the failures."""
    first, names, length, base, bugs, stop_early = job
    engine, runs, bad = Engine(bugs), 0, []
    all_groups = list(groupings(length))
    rounds = 0
    for rest in itertools.product(names, repeat=length - 1):
        batch = (first,) + rest
        want = sequential([PROGRAMS[n] for n in batch], base)
        for groups in all_groups:
            runs += 1
            got = compare(engine, batch, groups, base, want)
            rounds = max(rounds, engine.rounds)
            if got is not None:
                bad.append((batch, groups, base, want, got))
                if stop_early:
                    return runs, rounds, bad
    return runs, rounds, bad


def random_batches(job):
    seed, count = job
    rng = random.Random(seed)
    engine, runs, bad, rounds = Engine(), 0, [], 0
    for _ in range(count):
        if len(engine.lanes) > 200_000:
            engine.lanes.clear()
        length = rng.randint(6, 10)
        batch = tuple(rng.choice(NAMES) for _ in range(length))
        base = tuple(rng.randint(0, 1) for _ in range(4))
        where = [rng.randrange(length) for _ in range(length)]
        groups = [tuple(i for i in range(length) if where[i] == k) for k in sorted(set(where))]
        want = sequential([PROGRAMS[n] for n in batch], base)
        got = compare(engine, batch, groups, base, want)
        rounds = max(rounds, engine.rounds)
        runs += 1
        if got is not None:
            bad.append((batch, groups, base, want, got))
    return runs, rounds, bad


def show(failure):
    batch, groups, base, want, got = failure
    print(f"    batch   {list(batch)}")
    print(f"    groups  {groups}   base state {base}")
    print(f"    want    {want}")
    print(f"    got     {got}")


def report(title, results, started):
    runs = sum(r[0] for r in results)
    rounds = max(r[1] for r in results)
    bad = [f for r in results for f in r[2]]
    print(f"{title}: {runs} runs, at most {rounds} failing rounds, {len(bad)} differences, "
          f"{time.monotonic() - started:.1f} s", flush=True)
    for failure in bad[:3]:
        show(failure)
    return not bad


def random_jobs(seed, count):
    """Keep the twelve reproducible streams and distribute any remainder."""
    per_stream, extra = divmod(count, 12)
    return [(seed + k, per_stream + int(k < extra)) for k in range(12)]


def check(pool, seed, count):
    good = True
    plan = (("three transactions", NAMES, 3, BASES), ("four transactions", FOUR, 4, BASES[:1]),
            ("five transactions", FIVE, 5, BASES[:1]))
    for title, names, length, bases in plan:
        started = time.monotonic()
        jobs = [(first, names, length, base, frozenset(), False) for base in bases for first in names]
        good &= report(f"{title}, {len(names)} programs", list(pool.map(sweep, jobs)), started)
    started = time.monotonic()
    results = list(pool.map(random_batches, random_jobs(seed, count)))
    good &= report(f"random batches of 6 to 10, seed {seed}", results, started)
    if sum(runs for runs, _, _ in results) != count:
        print(f"incomplete random campaign: expected {count} runs")
        return False
    return good


def mutants(pool):
    good = True
    for bug, meaning in MUTANTS.items():
        failure = None
        for length, names in ((2, NAMES), (3, NAMES)):
            jobs = [(first, names, length, base, frozenset([bug]), True) for base in BASES for first in names]
            found = [f for _, _, bad in pool.map(sweep, jobs) for f in bad]
            if found:
                failure = found[0]
                break
        print(f"mutant {bug}: {meaning}")
        if failure is None:
            print("    NOT CAUGHT")
            good = False
        else:
            show(failure)
    return good


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--mutants", action="store_true")
    parser.add_argument("--seed", type=int, default=20261224)
    parser.add_argument("--random", type=int, default=60_000, help="number of random batches")
    parser.add_argument("--jobs", type=int, default=3)
    args = parser.parse_args()
    if args.random < 0:
        parser.error("--random must be nonnegative")
    with concurrent.futures.ProcessPoolExecutor(args.jobs) as pool:
        good = mutants(pool) if args.mutants else check(pool, args.seed, args.random)
    print("model: OK" if good else "model: FAILED")
    return 0 if good else 1


if __name__ == "__main__":
    sys.exit(main())
