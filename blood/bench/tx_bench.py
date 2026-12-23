#!/usr/bin/env python3
"""Times whole transactions through `blood_evm_exec_tx` and `guillotine_execute_tx`.

Every result, timed or not, must equal one computed here from the EIPs: status, gas, output,
logs and the whole poststate. A wrong result ends the run without a report. See TX_BENCH.md.
"""
import argparse
import ctypes
import gc
import hashlib
import json
import os
import platform
import resource
import statistics
import sys
import time
from collections import namedtuple
from pathlib import Path

import bench  # also puts ../fuzz on the path
import scaling
from bench import engines
from cases import push

import call_cases as cc
import call_engines as ke
import ctx_cases
import ctx_engines as ce
import storage_cases as sc
import storage_engines as se
import tx_engines as te
from ctx_engines import ORIGIN, TARGET, Account, Log, word

FACTOR = scaling.FACTOR
SEED = bytes(range(16))
GAS_LIMIT = engines.TX_GAS_CAP
BASE_FEE, FEE, TIP = 10, 12, 1
RICH = 1 << 100
COINBASE = ctx_cases.COINBASE
WORLD = ce.World(1_000_000, 1_700_000_000, 30_000_000, 1, COINBASE, BASE_FEE, 7, 1, (), (), 0)
MAX_ROUNDS, MAX_WARMUP = 1_000, 100
SECOND = 1_000_000_000

MODULES = (bench, scaling, engines, bench.cases, cc, ke, ctx_cases, ce, sc, se, te)
HARNESS = [Path(__file__).resolve(), *(Path(module.__file__).resolve() for module in MODULES)]

LIMITATIONS = [
    "Both entry points admit, run and settle one transaction. They differ in where state lives. Blood parses "
    "the prestate buffers and writes poststate buffers inside the timed call. Zig keeps state, code and "
    "schedules on a warm handle, and allocates its result inside the timed call.",
    "guillotine_execute_tx copies the handle's account and storage maps for each transaction, so Zig's time "
    "also grows with the state on the handle. `create-10k-slots` includes that copy.",
    "Restoring Zig's prestate, packing Blood's buffers, checking results and freeing Zig's result are "
    "outside the timed region. They run between calls and leave the CPU caches in different states.",
    "Timings include the Python ctypes call. It cancels in the marginal columns, not in the time per transaction.",
    "Marginal cost still contains costs that grow with the loop, such as the accounts that `create` adds.",
    "Zig runs the tiers under zig.options with the JIT off.",
    "`erc20-transfer` is a short handwritten token, not a deployed contract. The loops are synthetic.",
    "The probe is a few runs of one transaction. It has no confidence interval.",
    "The 95% intervals treat rounds as independent and are not corrected for the number of rows.",
    "The build descriptions are what the operator typed; only the artifact hashes are measured.",
]

# ------------------------------------------------------------------------------ workloads

# `make(n)` returns (Sent, the Outcome it must have). `sizes` holds one n, or N and 5N.
# A sample is the mean of `batch` calls.
Work = namedtuple("Work", "make sizes batch")

PASS = 26  # what `loop` adds to each pass
LOOP_BASE = 21_000 + 3  # the transaction and the PUSH3


def loop(n, body, end=b"\x00"):
    """Run `body` for i = n..1 with i on the stack, which `body` keeps. `end` finds a zero there."""
    return push(n, 3) + b"\x5b" + body + bytes.fromhex("6001900380" "61000457") + end


def expect(
    used, code=None, to=TARGET, value=0, data=b"", out=b"", logs=(), others=(), slots=(), slots_after=None, changed=(),
):
    """A type 2 call from ORIGIN and its Outcome, whose accounts and slots omit empty records.

    `others` are accounts from before the transaction, `changed` the accounts it leaves
    different, apart from the sender and the coinbase.
    """
    before = {ORIGIN: Account(RICH, 1, b""), **dict(others)}
    if code is not None:
        before[TARGET] = Account(0, 1, code)
    tx = te.Tx(2, False, ORIGIN, to, 1, GAS_LIMIT, 1, value, FEE, TIP, data, ())
    sent = te.Sent(tx, WORLD, {**before, COINBASE: Account(0, 0, b"")}, dict(slots))
    after = {
        **before,
        ORIGIN: Account(RICH - value - used * (BASE_FEE + TIP), 2, b""),
        COINBASE: Account(used * TIP, 0, b""),
        **dict(changed),
    }
    post = dict(slots if slots_after is None else slots_after)
    return sent, te.Outcome(0, used, GAS_LIMIT - used, 0, out, tuple(logs), post, after, None)


def transfer(_):
    return expect(21_000, to=cc.FUNDED, value=5, others={cc.FUNDED: Account(9, 0, b"")},
                  changed={cc.FUNDED: Account(14, 0, b"")})


def erc20(_):
    """transfer(FUNDED, 1000) on a token that keeps balances in the mapping at slot 0."""
    selector = sc.keccak256(b"transfer(address,uint256)")[:4]
    topic = sc.keccak256(b"Transfer(address,address,uint256)")
    amount = 1_000
    # 30 gas: jump to 19 if the selector matches, or fall into the revert at 15.
    code = bytes.fromhex("5f3560e01c63") + selector + bytes.fromhex("1461001357" "5b5f5ffd" "5b")
    # 75: JUMPDEST, the amount, and the sender's balance slot from 64 bytes of fresh memory.
    code += bytes.fromhex("602435") + cc.mapped(0)
    # 2,125: load the balance and revert if it is below the amount.
    code += bytes.fromhex("8054" "82811061000f57")
    # 2,912: store the balance less the amount.
    code += bytes.fromhex("829003" "9055")
    # 58: the recipient's balance slot. The mapping's slot number is still in memory.
    code += bytes.fromhex("6004355f52" "60405f20")
    # 5,012: add the amount to a balance that is not zero.
    code += bytes.fromhex("8054" "8201" "9055")
    # 1,777: MSTORE(0, amount) LOG3(0, 32, topic, CALLER, recipient).
    code += bytes.fromhex("5f52" "60043533") + b"\x7f" + topic + bytes.fromhex("60205fa3")
    # 13: return true.
    code += bytes.fromhex("60015f5260205ff3")
    data = selector + word(int.from_bytes(cc.FUNDED, "big")) + word(amount)
    calldata = 16 * 26 + 4 * 42  # nonzero and zero bytes
    slot = lambda owner: (TARGET, int.from_bytes(sc.keccak256(bytes(12) + owner + bytes(32)), "big"))
    return expect(
        21_000 + calldata + 30 + 75 + 2_125 + 2_912 + 58 + 5_012 + 1_777 + 13, code, data=data, out=word(1),
        logs=[Log(TARGET, (topic, bytes(12) + ORIGIN, bytes(12) + cc.FUNDED), word(amount))],
        slots={slot(ORIGIN): 1_000_000, slot(cc.FUNDED): 5},
        slots_after={slot(ORIGIN): 999_000, slot(cc.FUNDED): 1_005},
    )


def storage_loop(n):
    """Add 1 to slot i & 255 of 256 listed slots, which all start nonzero. Needs n >= 256."""
    if n < 256:
        raise ValueError("every slot must be visited, so that the cold cost does not depend on n")
    slots = {(TARGET, key): key + 1 for key in range(256)}
    after = dict(slots)
    for i in range(1, n + 1):
        after[TARGET, i & 255] += 1
    code = loop(n, bytes.fromhex("8060ff16" "8054" "6001019055"))
    # Seven opcodes of 3 gas. A slot costs 2,100 + 2,900 on its first visit, then 100 + 100.
    return expect(LOOP_BASE + (PASS + 21 + 200) * n + 256 * 4_800, code, slots=slots, slots_after=after)


TINY = b"\x00"
# Stops at once too. The JUMPDESTs after the STOP are what a scan of the code has to record.
BIG = b"\x00" + b"\x5b" * 24_575
CALL_PASS = PASS + 117  # 15 of operands, 100 for a warm account, 2 for POP
CALL_BASE = LOOP_BASE + 2_500  # the first call finds the account cold
FULL_CALLS = (GAS_LIMIT - CALL_BASE) // CALL_PASS


def call_loop(n, callee):
    """Call a contract that stops at once."""
    code = loop(n, cc.invoke(cc.CALL, cc.A) + b"\x50")
    return expect(CALL_BASE + CALL_PASS * n, code, others={cc.A: Account(0, 1, callee)})


def create_loop(n, loaded):
    """Create empty contracts while another account has `loaded` nonzero slots."""
    code = loop(n, bytes.fromhex("5f5f5ff050"))
    made = {cc.create_address(TARGET, 1 + i): Account(0, 1, b"") for i in range(n)}
    return expect(
        LOOP_BASE + (PASS + 32_008) * n, code, others={cc.B: Account(0, 1, b"")},
        slots={(cc.B, key): 1 for key in range(loaded)}, changed={TARGET: Account(0, 1 + n, code), **made})


def keccak_loop(n):
    """x = keccak256(x . 0), n times from x = 0. Returns x."""
    x = bytes(32)
    for _ in range(n):
        x = sc.keccak256(x + bytes(32))
    # A pass: PUSH1, PUSH0, 42 for two words, PUSH0, MSTORE. Two words of memory, then the return.
    code = loop(n, bytes.fromhex("60405f205f52"), bytes.fromhex("60205ff3"))
    return expect(LOOP_BASE + (PASS + 52) * n + 6 + 5, code, out=x)


WORKLOADS = {
    "transfer": Work(transfer, (1,), 20),
    "erc20-transfer": Work(erc20, (1,), 20),
    "storage": Work(storage_loop, (1_000, 5_000), 1),
    "call-tiny": Work(lambda n: call_loop(n, TINY), (200, 1_000), 1),
    "call-24k": Work(lambda n: call_loop(n, BIG), (200, 1_000), 1),
    "create": Work(lambda n: create_loop(n, 0), (20, 100), 1),
    "create-10k-slots": Work(lambda n: create_loop(n, 10_000), (20, 100), 1),
    "keccak": Work(keccak_loop, (500, 2_500), 1),
}


def input_digest(sent):
    """Identifies the block, the transaction and its prestate."""
    state = ce.pack_accounts(sent.accounts), ke.pack_slots(sent.slots)
    parts = te.pack_block(sent.world, SEED), te.pack_tx(sent.tx), *state
    return hashlib.sha256(b"".join(len(raw).to_bytes(8, "big") + raw for raw in parts)).hexdigest()


# --------------------------------------------------------------------------- verification


def difference(got, want):
    """What differs, in at most 300 characters: an account can hold 24 KiB of code."""
    if isinstance(got, dict) and isinstance(want, dict):
        at = [key for key in {**want, **got} if got.get(key) != want.get(key)]
        found, stated = (str(records.get(at[0]))[:80] for records in (got, want))
        return f"{len(at)} records, first {at[0]}: {found}, expected {stated}"[:300]
    return f"{str(got)[:140]}, expected {str(want)[:140]}"


def verify(name, engine, got, want):
    wrong = [f for f in want._fields if getattr(got, f) != getattr(want, f)]
    if wrong:
        first = difference(getattr(got, wrong[0]), getattr(want, wrong[0]))
        raise SystemExit(f"{name}: {engine} is wrong in {', '.join(wrong)}; {wrong[0]}: {first}; no timings reported")


def zig_wanted(want):
    """`want` in the form tx_engines.Zig returns. It reports no refund, which shows in the gas left."""
    return te.Settled(None, True, want.left, want.out, want.logs, want.created, want.slots, want.accounts)


# -------------------------------------------------------------------------------- engines


class Clock:
    """Stands in for a native function. Keeps the nanoseconds of each call."""

    def __init__(self, function):
        self.function, self.ns = function, []

    def __call__(self, *arguments):
        begin = time.perf_counter_ns()
        result = self.function(*arguments)
        self.ns.append(time.perf_counter_ns() - begin)
        return result


class Engine:
    """`execute(sent, want)` restores, runs and reads back one transaction, through `clock` once."""

    def __init__(self, name, clock, execute, wanted):
        self.name, self.clock, self.execute, self.wanted = name, clock, execute, wanted

    def run(self, name, sent, want):
        """Nanoseconds inside the native call, after checking its whole result."""
        self.clock.ns.clear()
        got = self.execute(sent, want)
        if len(self.clock.ns) != 1:
            raise RuntimeError(f"{name}: {self.name} timed {len(self.clock.ns)} native calls, not one")
        verify(name, self.name, got, self.wanted(want))
        return self.clock.ns[0]


def blood_engine(name, blood):
    clock = blood.exec_tx = Clock(blood.exec_tx)

    def execute(sent, want):
        ran = blood.execute(sent, SEED)
        return ran._replace(slots=ke.nonzero(ran.slots), accounts=ke.nonempty(ran.accounts))

    return Engine(name, clock, execute, lambda want: want)


def zig_engine(zig):
    clock = zig.lib.guillotine_execute_tx = Clock(zig.lib.guillotine_execute_tx)
    return Engine("zig", clock, zig.execute, zig_wanted)


def require_distinct(one, other):
    """The loader may return one image for two paths, which would compare a library with itself."""
    if ctypes.cast(one, ctypes.c_void_p).value == ctypes.cast(other, ctypes.c_void_p).value:
        raise SystemExit("both Blood paths loaded the same library; no timings reported")


def open_engines(args):
    """The engines in report order, and the Zig binding."""
    zig = te.Zig(args.zig_lib)
    zig.recycle = 1 << 62  # recreating the handle would drop its warm code between rounds
    blood = te.Blood(args.blood_lib)
    opened = [zig_engine(zig)]
    if args.blood_base_lib:
        base = te.Blood(args.blood_base_lib)
        require_distinct(blood.exec_tx, base.exec_tx)
        opened += [blood_engine("blood", blood), blood_engine("blood-base", base)]
    else:
        opened.append(blood_engine("blood", blood))
    return opened, zig


# ------------------------------------------------------------------------------ measuring


def ratio(name, top, bottom):
    """`top` over `bottom` round by round. `name` is the engine in `top`."""
    result = {"p50": None, "ci95": None}
    if min(*top, *bottom) <= 0:
        return {**result, "verdict": f"inconclusive: a round did not take longer at {FACTOR}N"}
    ratios = [a / b for a, b in zip(top, bottom, strict=True)]
    interval = bench.median_interval(ratios)
    result = {"p50": statistics.median(ratios), "ci95": interval}
    if interval is None:
        return {**result, "verdict": "inconclusive: fewer than 6 rounds"}
    if interval[1] < 1:
        return {**result, "verdict": f"{name} costs less"}
    if interval[0] > 1:
        return {**result, "verdict": f"{name} costs more"}
    return {**result, "verdict": "inconclusive: the interval includes 1"}


def ratios(times):
    """Each Blood over Zig, and the new Blood over the old one. `times` maps engines to rounds."""
    pairs = [(name, "zig") for name in times if name != "zig"]
    if "blood-base" in times:
        pairs.append(("blood", "blood-base"))
    return {f"{a}/{b}": ratio(a, times[a], times[b]) for a, b in pairs}


def marginal(samples, passes, gas):
    """The cost of the added passes. Costs that do not depend on N cancel."""
    grown = {name: scaling.growth(*by_size.values(), gas) for name, by_size in samples.items()}
    for x in grown.values():
        x["ns_per_pass_p50"] = statistics.median(x["paired_growth_ns"]) / passes
    paired = {name: x["paired_growth_ns"] for name, x in grown.items()}
    return {"gas": gas, "passes": passes, "engines": grown, "ratios": ratios(paired)}


def peak_rss():
    """The most memory this process has held, in bytes."""
    peak = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
    return peak if sys.platform == "darwin" else 1024 * peak


def rotated(items, by):
    by %= len(items)
    return items[by:] + items[:by]


def measure(opened, name, work, args):
    """Time every engine at every size in each round, until `args.rounds` or the budget is spent."""
    inputs = {n: work.make(n) for n in work.sizes}
    gas = [want.used for _, want in inputs.values()]
    if gas != sorted(set(gas)):
        raise SystemExit(f"{name}: gas does not grow with n: {gas}")
    samples = {engine.name: {n: [] for n in inputs} for engine in opened}
    began, calls, native = time.monotonic(), 0, 0

    def sample(engine, n):
        nonlocal calls, native
        ns = sum(engine.run(f"{name} n={n}", *inputs[n]) for _ in range(work.batch))
        calls, native = calls + work.batch, native + ns
        return ns / work.batch

    for n in inputs:
        for engine in opened:
            for _ in range(args.warmup):
                sample(engine, n)
    # In one block every engine goes first once with each order of the sizes.
    done, block = 0, 2 * len(opened)
    stopped = False
    while done < args.rounds:
        if done and done % block == 0 and time.monotonic() - began >= args.budget:
            stopped = True
            break
        backwards = done // len(opened) % 2
        for n in reversed(work.sizes) if backwards else work.sizes:
            for engine in rotated(opened, done):
                samples[engine.name][n].append(sample(engine, n))
        done += 1

    runs = [
        {
            "n": n,
            "gas_used": want.used,
            "input_sha256": input_digest(sent),
            "engines": {engine: bench.summary(by_size[n], want.used) for engine, by_size in samples.items()},
            "ratios": ratios({engine: by_size[n] for engine, by_size in samples.items()}),
        }
        for n, (sent, want) in inputs.items()
    ]
    grown = marginal(samples, work.sizes[1] - work.sizes[0], gas[1] - gas[0]) if len(gas) == 2 else None
    wall = time.monotonic() - began
    return {
        "batch": work.batch,
        "runs": runs,
        "marginal": grown,
        "instrumentation": {
            "rounds": done, "stopped_early": stopped, "calls": calls, "wall_s": wall, "native_s": native / SECOND,
            "peak_rss_bytes": peak_rss(),
        },
    }


def probe(opened, rounds):
    """The heaviest case first: one transaction that spends the gas cap on calls to 24 KiB of code."""
    sent, want = call_loop(FULL_CALLS, BIG)
    times = {engine.name: [engine.run("probe", sent, want) for _ in range(rounds)] for engine in opened}
    return {
        "gas_used": want.used,
        "calls": FULL_CALLS,
        "input_sha256": input_digest(sent),
        "ns": times,
        "next": "P2 before P1" if statistics.median(times["blood"]) > SECOND else "P1 before P2",
    }


def callee_size_ratio(workloads):
    """How much longer a call takes when the callee has 24 KiB of code. P2 wants 1.5 or less."""
    big, tiny = (workloads[name]["marginal"]["engines"] for name in ("call-24k", "call-tiny"))
    cost = lambda engines_, name: engines_[name]["ns_per_pass_p50"]
    return {name: cost(big, name) / cost(tiny, name) if cost(tiny, name) > 0 else None for name in big}


# ------------------------------------------------------------------------------ reporting


def probe_text(got):
    lines = [f"Probe: one transaction, {got['gas_used']:,} gas, {got['calls']:,} calls to 24 KiB of code"]
    lines += [f"  {name}: {statistics.median(ns) / SECOND:.3f} s, {len(ns)} run(s)" for name, ns in got["ns"].items()]
    return "\n".join([*lines, f"  Next: {got['next']}"])


def table(report):
    workloads = report["workloads"]
    lines = []
    if workloads:
        names = list(next(iter(workloads.values()))["runs"][0]["engines"])
        pairs = list(next(iter(workloads.values()))["runs"][0]["ratios"])
        heads = [*(f"{name} us/tx" for name in names), *pairs]
        lines += [f"| workload | n | gas | {' | '.join(heads)} |", "|---|" + "---:|" * (2 + len(heads))]
        for name, w in workloads.items():
            for run in w["runs"]:
                cells = [f"{run['engines'][e]['ns_per_call_p50'] / 1_000:.1f}" for e in names]
                cells += [scaling.spread(run["ratios"][p]["p50"], run["ratios"][p]["ci95"]) for p in pairs]
                lines.append(f"| {name} | {run['n']} | {run['gas_used']} | {' | '.join(cells)} |")
        heads = [*(f"{name} ns/gas" for name in names), *(x for pair in pairs for x in (pair, "verdict"))]
        lines += ["", f"| workload, added cost | gas | {' | '.join(heads)} |"]
        lines.append("|---|---:|" + "---:|" * len(names) + "---:|---|" * len(pairs))
        for name, w in workloads.items():
            if (grown := w["marginal"]) is None:
                continue
            cells = [scaling.spread(grown["engines"][e]["ns_per_gas_p50"], grown["engines"][e]["ns_per_gas_ci95"])
                     for e in names]
            for pair in pairs:
                got = grown["ratios"][pair]
                cells += [scaling.spread(got["p50"], got["ci95"]), got["verdict"]]
            lines.append(f"| {name} | {grown['gas']} | {' | '.join(cells)} |")
        lines += ["", "Medians, 95% CI in parentheses. Ratios are paired by round."]
        early = [name for name, w in workloads.items() if w["instrumentation"]["stopped_early"]]
        if early:
            lines.append(f"The time budget cut these short: {', '.join(early)}.")
    if "callee_size_ratio" in report:
        shown = ", ".join(f"{name} {x:.2f}" if x else f"{name} n/a" for name, x in report["callee_size_ratio"].items())
        lines.append(f"Time per call, 24 KiB callee over 1 byte callee: {shown}.")
    return "\n".join([*lines, "", "Limitations:", *(f"- {line}" for line in report["limitations"])])


def parse():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--blood-lib", type=Path, required=True)
    p.add_argument("--zig-lib", type=Path, required=True)
    p.add_argument("--blood-build", required=True, help="compiler version and command that built --blood-lib")
    p.add_argument("--zig-build", required=True, help="compiler version and command that built --zig-lib")
    p.add_argument("--revision", required=True, help="source revision of --blood-lib and --zig-lib")
    p.add_argument("--blood-base-lib", type=Path, help="an older Blood library to time in the same rounds")
    p.add_argument("--blood-base-build", help="revision, compiler version and command of --blood-base-lib")
    p.add_argument("--workload", action="append", choices=WORKLOADS, help="time only this one; may be repeated")
    p.add_argument("--probe-only", action="store_true", help="stop after the probe")
    p.add_argument("--probe-rounds", type=int, default=1, help="runs of the probe per engine")
    p.add_argument("--rounds", type=int, default=24, help="most rounds per workload")
    p.add_argument("--warmup", type=int, default=3, help="untimed batches per engine and size")
    p.add_argument("--budget", type=float, default=120, help="seconds per workload after which no block starts")
    p.add_argument("--json", type=Path, required=True, help="report path")
    args = p.parse_args()
    if bool(args.blood_base_lib) != bool(args.blood_base_build):
        p.error("--blood-base-lib and --blood-base-build go together")
    block = 2 * (3 if args.blood_base_lib else 2)
    if args.rounds < 1 or args.rounds > MAX_ROUNDS or args.rounds % block:
        p.error(f"--rounds must be a multiple of {block} from {block} to {MAX_ROUNDS}")
    if not 1 <= args.warmup <= MAX_WARMUP or not 1 <= args.probe_rounds <= MAX_WARMUP:
        p.error(f"--warmup and --probe-rounds must be from 1 to {MAX_WARMUP}")
    if not args.budget >= 0:
        p.error("--budget must be at least 0")
    return args


def main():
    args = parse()
    opened, zig = open_engines(args)
    options = zig.options()
    bench.require_no_jit("default", options)
    report = {
        "revision": args.revision,
        "blood": {**engines.artifact(args.blood_lib), "build": args.blood_build},
        "zig": {**engines.artifact(args.zig_lib), "build": args.zig_build, "options": options},
        "harness": [engines.artifact(path) for path in HARNESS],
        "host": {"platform": platform.platform(), "machine": platform.machine(), "cpus": os.cpu_count()},
        "python": platform.python_version(),
        "load_average_before": os.getloadavg(),
        "warmup": args.warmup,
        "rounds_requested": args.rounds,
        "budget_s": args.budget,
        "limitations": LIMITATIONS,
        "workloads": {},
    }
    if args.blood_base_lib:
        report["blood_base"] = {**engines.artifact(args.blood_base_lib), "build": args.blood_base_build}
    gc.disable()
    report["probe"] = probe(opened, args.probe_rounds)
    print(probe_text(report["probe"]), flush=True)
    for name in [] if args.probe_only else dict.fromkeys(args.workload or WORKLOADS):
        gc.collect()
        report["workloads"][name] = measure(opened, name, WORKLOADS[name], args)
    if {"call-tiny", "call-24k"} <= report["workloads"].keys():
        report["callee_size_ratio"] = callee_size_ratio(report["workloads"])
    zig.close()
    report["load_average_after"] = os.getloadavg()
    args.json.write_text(json.dumps(report, indent=2) + "\n")
    print(table(report))


if __name__ == "__main__":
    main()
