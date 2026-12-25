#!/usr/bin/env python3
"""Referee: is engine B faster than engine A on this transaction, and how sure are we?

The referee alternates the engines on one core (ABBA or BAAB, chosen at random), so a slow spell of
the machine hits both, and starts new processes for every generation, because heap and address-space
layout give one process a constant bias that repetition inside it cannot remove. The generation is
the unit of evidence. There are two kinds of competitor:

  --kind runner   an existing bench/compare runner, unmodified; four short processes per generation
  --kind lane     a persistent process (lanes/); short blocks alternate every half millisecond

Verdicts use a margin M (default 1%):
  B_FASTER / B_SLOWER   the whole confidence interval lies beyond the margin
  EQUIVALENT            the whole confidence interval lies inside the margin
  INCONCLUSIVE          the budget ran out first; nothing is claimed
  MISMATCH              the engines disagree on status, gas or output; nothing is timed

The interval is an order-statistic interval for the median, so it assumes no noise distribution.
Looking repeatedly is paid for: each of the six possible looks may spend one sixth of alpha.

Exit codes: 0 a verdict, 1 a lane failed, 2 bad usage, 3 INCONCLUSIVE, 4 MISMATCH.
"""

from __future__ import annotations

import argparse
import json
import math
import os
import random
import selectors
import statistics
import subprocess
import sys
import tempfile
import time

LOOKS = (8, 16, 32, 64, 128, 256)  # generations at which a verdict may be given
EXIT = {"B_FASTER": 0, "B_SLOWER": 0, "EQUIVALENT": 0, "INCONCLUSIVE": 3, "MISMATCH": 4}


class LaneError(Exception):
    pass


# ---- statistics ----------------------------------------------------------------------------------


def median_interval(values: list[float], alpha: float) -> tuple[float, float]:
    """Order-statistic interval that misses the true median with probability <= alpha."""
    xs, n = sorted(values), len(values)
    tail, k = 0.0, -1
    while k + 1 < n // 2:
        tail += math.comb(n, k + 1) / 2**n
        if 2 * tail > alpha:
            break
        k += 1
    return (-math.inf, math.inf) if k < 0 else (xs[k], xs[n - 1 - k])


def judge(lo: float, hi: float, margin: float) -> str | None:
    """Values are log(time B / time A)."""
    slow, fast = math.log1p(margin), -math.log1p(margin)
    if lo > slow:
        return "B_SLOWER"
    if hi < fast:
        return "B_FASTER"
    if lo > fast and hi < slow:
        return "EQUIVALENT"
    return None


# ---- lanes ---------------------------------------------------------------------------------------


class Lane:
    """One engine process speaking the line protocol described in lanes/common/lane.rs."""

    def __init__(self, command: list[str], workload: str, core: int | None, timeout: float):
        self.command, self.timeout, self.pending = command, timeout, b""
        pin = (lambda: os.sched_setaffinity(0, {core})) if core is not None else None
        self.proc = subprocess.Popen(
            [command[0], workload, *command[1:]], stdin=subprocess.PIPE, stdout=subprocess.PIPE, preexec_fn=pin
        )
        self.ready_by = selectors.DefaultSelector()
        self.ready_by.register(self.proc.stdout, selectors.EVENT_READ)

    def read(self) -> dict:
        end = time.monotonic() + self.timeout
        while b"\n" not in self.pending:
            if not self.ready_by.select(max(0.0, end - time.monotonic())):
                raise LaneError(f"{self.command[0]}: no answer within {self.timeout:g} s")
            chunk = os.read(self.proc.stdout.fileno(), 1 << 16)
            if not chunk:
                raise LaneError(f"{self.command[0]}: exited with status {self.proc.wait()} without an answer")
            self.pending += chunk
        line, self.pending = self.pending.split(b"\n", 1)
        try:
            message = json.loads(line)
        except ValueError as error:
            raise LaneError(f"{self.command[0]}: not JSON: {line[:80]!r}") from error
        if "error" in message:
            raise LaneError(f"{self.command[0]}: {message['error']}")
        return message

    def run(self, calls: int, settle: int) -> dict:
        try:
            self.proc.stdin.write(b"run %d %d\n" % (calls, settle))
            self.proc.stdin.flush()
        except BrokenPipeError as error:
            raise LaneError(f"{self.command[0]}: process is gone") from error
        got = self.read()
        if got.get("calls") != calls or not got.get("cpu_ns", 0) > 0 or not got.get("wall_ns", 0) > 0:
            raise LaneError(f"{self.command[0]}: bad block receipt {got}")
        return got

    def close(self) -> None:
        self.ready_by.close()
        self.proc.kill()
        self.proc.wait()
        self.proc.stdin.close()
        self.proc.stdout.close()


def calibrate(lane: Lane, clock: str, block_ns: float) -> int:
    """Calls per block, after the lane has run for at least three blocks' worth of time."""
    calls, spent = 1, 0.0
    while True:
        ns = lane.run(calls, 0)[clock]
        spent += ns
        if ns >= block_ns / 2 and spent >= 3 * block_ns:
            return max(1, round(calls * block_ns / ns))
        if ns < block_ns / 2:
            calls = max(calls + 1, min(calls * 8, round(calls * block_ns / ns)))


def generation(cmd_a, cmd_b, workload, core, clock, block_ns, quads, timeout, rng) -> dict:
    lanes: list[Lane] = []
    try:
        hello = []
        for command in (cmd_a, cmd_b):
            lanes.append(Lane(command, workload, core, timeout))
            hello.append(lanes[-1].read())
        facts = [{k: h.get(k) for k in ("success", "gas", "output")} for h in hello]
        if facts[0] != facts[1]:
            return {"mismatch": [k for k in facts[0] if facts[0][k] != facts[1][k]], "answers": facts}
        calls = [calibrate(lane, clock, block_ns) for lane in lanes]
        ratios, per_call = [], ([], [])
        for _ in range(quads):
            order = rng.choice(((0, 1, 1, 0), (1, 0, 0, 1)))
            logs = [0.0, 0.0]
            for i in order:
                # A few untimed calls refill the caches that the other lane just evicted.
                ns = lanes[i].run(calls[i], max(1, calls[i] // 16))[clock] / calls[i]
                logs[i] += math.log(ns)
                per_call[i].append(ns)
            ratios.append((logs[1] - logs[0]) / 2)
        return {
            "log_ratio": statistics.median(ratios),
            "ns": [statistics.median(p) for p in per_call],
            "engines": [h.get("engine") for h in hello],
            "gas": facts[0]["gas"],
            "success": facts[0]["success"],
        }
    finally:
        for lane in lanes:
            lane.close()


# ---- unmodified bench/compare runners ------------------------------------------------------------

RUNNER_FLAGS = ["--mode", "warm", "--warmup", "200", "--min-samples", "15", "--max-samples", "3000", "--target-ms", "60"]


def run_runner(command: list[str], workload: str, flags: list[str], core: int | None, timeout: float) -> dict:
    pin = (lambda: os.sched_setaffinity(0, {core})) if core is not None else None
    try:
        done = subprocess.run([*command, "--workload", workload, *flags], stdout=subprocess.PIPE, timeout=timeout, preexec_fn=pin)
        row = json.loads(done.stdout.splitlines()[-1])
    except subprocess.TimeoutExpired as error:
        raise LaneError(f"{command[0]}: no answer within {timeout:g} s") from error
    except (IndexError, ValueError) as error:
        raise LaneError(f"{command[0]}: status {done.returncode} without a JSON answer") from error
    if done.returncode or row.get("status") != "ok" or not row.get("median_ns", 0) > 0:
        raise LaneError(f"{command[0]}: {row.get('reason', row.get('status'))} (status {done.returncode})")
    return row


def runner_generation(cmd_a, cmd_b, workload, core, timeout, rng) -> dict:
    logs, times, rows = [0.0, 0.0], ([], []), {}
    for i in rng.choice(((0, 1, 1, 0), (1, 0, 0, 1))):
        row = rows[i] = run_runner((cmd_a, cmd_b)[i], workload, RUNNER_FLAGS, core, timeout)
        times[i].append(row["median_ns"])
        logs[i] += math.log(row["median_ns"])
        if len(rows) == 2:
            # Some runners cannot expose return data and omit the field; then only status and gas count.
            keys = [k for k in ("success", "gas_used", "output_hex") if all(k in x for x in rows.values())]
            facts = [{k: rows[j][k] for k in keys} for j in (0, 1)]
            if facts[0] != facts[1]:
                return {"mismatch": [k for k in keys if facts[0][k] != facts[1][k]], "answers": facts}
    return {"log_ratio": (logs[1] - logs[0]) / 2, "ns": [statistics.mean(t) for t in times],
            "engines": [rows[0]["engine"], rows[1]["engine"]], "gas": rows[0]["gas_used"], "success": rows[0]["success"]}


# ---- experiment ----------------------------------------------------------------------------------


def sequential(sample, *, margin: float, alpha: float, budget_s: float) -> dict:
    """Calls sample() until the interval settles or the budget ends. sample() returns a log ratio."""
    start, values, look, lo, hi = time.monotonic(), [], 0, -math.inf, math.inf
    verdict = None
    while verdict is None and look < len(LOOKS) and time.monotonic() - start < budget_s:
        value = sample()
        if value is None:
            verdict = "MISMATCH"
            break
        values.append(value)
        if len(values) == LOOKS[look]:
            look += 1
            lo, hi = median_interval(values, alpha / len(LOOKS))
            verdict = judge(lo, hi, margin)
    return {
        "verdict": verdict or "INCONCLUSIVE",
        "ratio": math.exp(statistics.median(values)) if values else None,
        "interval": [math.exp(lo), math.exp(hi)] if math.isfinite(lo) else None,
        "samples": len(values),
        "seconds": round(time.monotonic() - start, 3),
    }


def duel(cmd_a, cmd_b, workload, *, margin=0.01, alpha=0.05, budget_s=20.0, core=None, clock="cpu_ns",
         kind="lane", block_ms=0.5, quads=5, timeout=60.0, seed=None) -> dict:
    rng, last = random.Random(seed), {}
    times: tuple[list, list] = ([], [])

    def sample():
        last.clear()
        if kind == "runner":
            last.update(runner_generation(cmd_a, cmd_b, workload, core, timeout, rng))
        else:
            last.update(generation(cmd_a, cmd_b, workload, core, clock, block_ms * 1e6, quads, timeout, rng))
        if "mismatch" in last:
            return None
        for i in (0, 1):
            times[i].append(last["ns"][i])
        return last["log_ratio"]

    result = sequential(sample, margin=margin, alpha=alpha, budget_s=budget_s)
    if result["verdict"] == "MISMATCH":
        return {**result, "ratio": None, "interval": None, "differs": last["mismatch"], "answers": last["answers"]}
    if last:
        result.update({k: last[k] for k in ("engines", "gas", "success")})
        result["ns"] = [statistics.median(t) for t in times]
    return result


def workload_for(code: str, calldata: str, hardfork: str) -> dict:
    """A minimal pre-state for a contract given as runtime bytecode."""
    caller, target = "0x" + "11" * 20, "0x" + "cc" * 20
    code, calldata = ("0x" + s.strip().removeprefix("0x") for s in (code, calldata))
    bytes.fromhex(code[2:]), bytes.fromhex(calldata[2:])
    zero = "0x" + "00" * 32
    return {
        "name": "ad-hoc", "hardfork": hardfork,
        "block": {"number": "0x1", "timestamp": "0x1", "coinbase": "0x" + "00" * 20, "basefee": "0x0",
                  "prevrandao": zero, "gas_limit": "0x7fffffffffffffff", "chain_id": "0x1"},
        "accounts": [
            {"address": caller, "balance": "0x" + "7f" + "ff" * 31, "nonce": 0, "code": "0x", "storage": []},
            {"address": target, "balance": "0x0", "nonce": 1, "code": code, "storage": []},
        ],
        "tx": {"caller": caller, "to": target, "value": "0x0", "input": calldata, "gas_limit": "0x1000000",
               "gas_price": "0x0", "nonce": 0},
    }


def sentence(r: dict, a: str, b: str, margin: float) -> str:
    if r["verdict"] == "MISMATCH":
        return f"MISMATCH: {a} and {b} disagree on {', '.join(r['differs'])}. No timing is reported."
    if not r["interval"]:
        return f"INCONCLUSIVE after {r['samples']} generations: too few to bound the error."
    lo, hi = r["interval"]
    claim = {
        "B_FASTER": f"{b} is faster than {a}", "B_SLOWER": f"{b} is slower than {a}",
        "EQUIVALENT": f"{a} and {b} are within {margin:.1%} of each other",
        "INCONCLUSIVE": f"INCONCLUSIVE: cannot separate {a} and {b} at a {margin:.1%} margin",
    }[r["verdict"]]
    # A verb phrase alone: the program's words, not a colour or a symbol, carry the verdict.
    return (f"{claim}. {b} takes {r['ratio']:.3f}x the time of {a} (interval {lo:.3f} to {hi:.3f}); "
            f"{r['ns'][0]:.0f} ns against {r['ns'][1]:.0f} ns, {r['samples']} generations, {r['seconds']:.1f} s.")


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--a", required=True, help="command, e.g. 'out/lane-evm2' or 'compare-evm2 --engine evm2'")
    p.add_argument("--b", required=True, help="command, e.g. 'out/lane-revm'")
    p.add_argument("--kind", choices=("runner", "lane"), default="lane")
    p.add_argument("--workload", help="bench/compare workload JSON")
    p.add_argument("--code", help="file holding runtime bytecode as hex, instead of --workload")
    p.add_argument("--calldata", default="0x")
    p.add_argument("--hardfork", default="OSAKA")
    p.add_argument("--margin", type=float, default=0.01)
    p.add_argument("--alpha", type=float, default=0.05)
    p.add_argument("--budget", type=float, default=20.0, help="seconds")
    p.add_argument("--core", type=int, help="pin both lanes to this CPU (Linux)")
    p.add_argument("--clock", choices=("cpu", "wall"), default="cpu", help="lanes only; runners time the wall clock")
    p.add_argument("--json", action="store_true")
    o = p.parse_args(argv)
    if (o.workload is None) == (o.code is None):
        p.error("give exactly one of --workload and --code")
    if not (0 < o.margin < 1 and 0 < o.alpha < 1 and o.budget > 0):
        p.error("--margin and --alpha must lie in (0, 1) and --budget must be positive")
    with tempfile.TemporaryDirectory() as scratch:
        path = o.workload
        if o.code:
            try:
                with open(o.code, encoding="ascii") as handle:
                    spec = workload_for(handle.read(), o.calldata, o.hardfork)
            except (OSError, ValueError) as error:
                p.error(f"--code/--calldata: {error}")
            path = os.path.join(scratch, "ad-hoc.json")
            with open(path, "w", encoding="utf-8") as handle:
                json.dump(spec, handle)
        try:
            r = duel(o.a.split(), o.b.split(), path, margin=o.margin, alpha=o.alpha, budget_s=o.budget,
                     core=o.core, clock=f"{o.clock}_ns", kind=o.kind)
        except (LaneError, OSError) as error:
            print(f"duel: {error}", file=sys.stderr)
            return 1
    names = [os.path.basename(c.split()[0]) + (" (handicapped)" if "--handicap-permille" in c else "") for c in (o.a, o.b)]
    if names[0] == names[1]:
        names = [names[0] + " [A]", names[1] + " [B]"]
    print(json.dumps(r) if o.json else sentence(r, *names, o.margin))
    return EXIT[r["verdict"]]


if __name__ == "__main__":
    sys.exit(main())
