#!/usr/bin/env python3
"""Bounded fusion lifecycle model, independent oracle, seed 901258. No GPU claims."""
from itertools import product
from random import Random
from pathlib import Path


def eligible(s):
    return (s["count"] > 0 and s["count"] == s["wanted"] and s["launches"] == 0
            and s["parts"] == s["rounds"] == 1 and not s["profile"] and not s["serial"]
            and not s["xfer"] and not s["after"] and s["flags"] == 0 and not s["resumed"]
            and s["first"] == 0 and s["range"] == s["count"] and s["runs"] > 0
            and s["mode"] == "parallel" and s["round"] == 1 and not s["progress_resumed"]
            and not s["settle_only"] and s["at"] == 0 and s["repairs"] == 0)


def oracle(s):
    # Declarative allowed state: a whole initial parallel attempt with no earlier/future commit.
    required = dict(launches=0, parts=1, rounds=1, profile=False, serial=False,
                    xfer=False, after=False, flags=0, resumed=False, first=0,
                    mode="parallel", round=1, progress_resumed=False,
                    settle_only=False, at=0, repairs=0)
    return (all(s[k] == v for k, v in required.items()) and s["count"] > 0
            and s["wanted"] == s["range"] == s["count"] and s["runs"] > 0)


def gate(committed, used, cap, fault, leaf):
    if committed != 1:
        return (0, 4)  # neutral winner and explicit invalid marker, overwriting old output
    if used > cap or fault:
        return (0, 1)
    return leaf()


def main():
    good = dict(count=257, wanted=257, launches=0, parts=1, rounds=1, profile=False,
                serial=False, xfer=False, after=False, flags=0, resumed=False, first=0,
                range=257, runs=1, mode="parallel", round=1, progress_resumed=False,
                settle_only=False, at=0, repairs=0)
    rng = Random(901258)
    states = [good]
    for _ in range(8192):
        state = good.copy()
        for _ in range(rng.randrange(1, 5)):
            field = rng.choice(list(state))
            value = state[field]
            state[field] = (not value if isinstance(value, bool) else
                            rng.choice(["single", "serial"]) if isinstance(value, str) else
                            rng.choice([0, 1, 2, 256, 257, 65536]))
        states.append(state)
    for state in states:
        assert eligible(state) == oracle(state), state

    cases = 0
    for attached, committed, wait_ok, host_ok, same, fresh, idle, healthy, fold_ok in product([False, True], repeat=9):
        for launches, parts, rounds in product([1, 2], repeat=3):
            accepted = committed and wait_ok and host_ok
            consume = accepted and same and fresh and idle and healthy and fold_ok
            fused = attached and launches == parts == rounds == 1
            # Failure returns no result; retry/partition uses final committed receipts independently.
            result = ("fused" if fused else "standalone") if consume else None
            assert result != "fused" or (committed and wait_ok and host_ok and same and fresh
                                          and idle and healthy and fold_ok and launches == parts == rounds == 1)
            assert accepted or result is None
            cases += 1

    reads = 0
    def leaf():
        nonlocal reads
        reads += 1
        return (7, 0)
    summary = gate(1, 8, 8, 0, leaf)
    assert summary == (7, 0)
    for committed, used, cap, fault in product([0, 1, 2], [0, 7, 8, 9, 2**32-1], [0, 8], [0, 1]):
        before = reads
        summary = gate(committed, used, cap, fault, leaf)
        safe = committed == 1 and used <= cap and fault == 0
        assert reads - before == int(safe)
        assert safe or summary[0] == 0
    # One-shot collection and generation invalidation, including a failed later invocation.
    for intervening in [False, True]:
        accepted, generation, captured = True, 1 + int(intervening), 1
        result = accepted and generation == captured
        accepted = False
        assert result == (not intervening)
        assert not accepted
    # Source correspondence checks are intentionally small; they are not compiler verification.
    root = Path(__file__).resolve().parents[2]
    shader = (root / "shaders/mev_reduce.metal").read_text()
    assert shader.index("if (checked[0] != 0u)") < shader.index("nodes[lane] = qr_leaf")
    launcher = (root / "engine_launch.zig").read_text()
    assert "if (comptime @TypeOf(quote) != @TypeOf(null))" in launcher
    assert launcher.index("self.conclude(&out.main") < launcher.index("request.append(&out.main")
    engine = (root / "engine.zig").read_text()
    assert "try core.rounds.launch(flight, null)" in engine  # retries cannot reattach the request
    assert "try core.pump(null)" in engine
    print(f"PASS: {len(states)} eligibility cases, {cases} completion cases, 60 receipt gates; seed 901258")


if __name__ == "__main__":
    main()
