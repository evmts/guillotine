#!/usr/bin/env python3
"""Matched Zig and Blood timings of the same bytecode through each engine's C ABI.

Setup, verification and freeing results are outside the timed region. A wrong result
anywhere stops the run before a report is written.
"""
import argparse
import ctypes
import gc
import hashlib
import json
import math
import os
import platform
import statistics
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "fuzz"))
import cases  # noqa: E402
import engines  # noqa: E402
from cases import MASK, push  # noqa: E402

HARNESS = [Path(module) for module in (__file__, engines.__file__, cases.__file__)]
GAS = 10_000_000
K1 = 0x9E3779B97F4A7C15F39CC0605CEDC8341082276BF3A27251F86C6A11D0C18E95
K2 = 0xC2B2AE3D27D4EB4F165667B19E3779F9D6E8FEB86659FD93A0761D6478BD642F
P = (1 << 255) - 19

LIMITATIONS = [
    "Zig is entered through guillotine_call: a full transaction with nonce, fee settlement, "
    "snapshots and a heap-allocated result. Blood is entered through blood_evm_exec_raw: one "
    "frame writing caller buffers. The `stop` row shows that fixed difference; the ratios do "
    "not isolate interpreter speed. Use them to check overhead; scaling.py is the primary metric.",
    "Both timings include the Python ctypes call.",
    "Freeing the Zig result is outside the timed region. Blood allocates and frees its stack and jump "
    "table inside it.",
    "Zig runs the tiers listed under zig.options with a warm code cache. The run stops before timing "
    "if the handle reports its JIT on. Blood analyzes raw bytecode on every call.",
    "The 95% intervals treat batches as independent. Slow drift in host load makes them too narrow.",
    "Synthetic loops over pure opcodes. They say nothing about storage, calls, precompiles or real blocks.",
    "The build descriptions are what the operator typed; only the artifact hashes are measured.",
]


def loop(n, seed, body):
    """Run `body` for i = n..1 on a stack of [i, acc]; return acc as one word."""
    head = push(seed, 32) + push(n, 2)
    start = len(head)
    code = head + b"\x5b\x90" + body(start + 2) + b"\x90" + push(1, 1) + b"\x90\x03\x80"
    return code + push(start, 2) + b"\x57\x50\x5f\x52" + push(32, 1) + b"\x5f\xf3"


def expected(n, acc, step):
    for i in range(n, 0, -1):
        acc = step(i, acc) & MASK
    return acc.to_bytes(32, "big")


def arithmetic(n=10_000):
    # acc = (acc * K1 + K2) ^ i
    code = push(K1, 32) + b"\x02" + push(K2, 32) + b"\x01\x81\x18"
    return loop(n, 1, lambda at: code), expected(n, 1, lambda i, x: ((x * K1 + K2) & MASK) ^ i)


def branches(n=10_000):
    # Collatz step: one taken jump on either path.
    def body(at):
        even = b"\x80" + push(1, 1) + b"\x16" + push(at + 15, 2) + b"\x57"
        even += push(1, 1) + b"\x1c" + push(at + 22, 2) + b"\x56"
        return even + b"\x5b" + push(3, 1) + b"\x02" + push(1, 1) + b"\x01\x5b"

    return loop(n, K1, body), expected(n, K1, lambda i, x: 3 * x + 1 if x & 1 else x >> 1)


def store_copy_load(n, index):
    # Store acc at the word `index` leaves on the stack, MCOPY it to word 0, load it: acc = 2 * acc + i.
    offset = index + push(5, 1) + b"\x1b"
    code = b"\x80" + offset + b"\x52" + push(32, 1) + offset + b"\x5f\x5e\x5f\x51\x01\x81\x01"
    return loop(n, 1, lambda at: code), expected(n, 1, lambda i, x: 2 * x + i)


def memory_steady(n=1_000):
    # Word i & 255. From n = 256 on, memory is 8 KiB whatever n is, so gas is linear in n.
    return store_copy_load(n, b"\x82" + push(255, 1) + b"\x16")


def memory_expanding(n=1_000):
    # Word n + 1 - i, one further on each pass. Memory grows with n, and its gas quadratically.
    return store_copy_load(n, b"\x82" + push(n + 1, 2) + b"\x03")


def modular(n=1_000):
    # acc = (acc * acc % P + 5) ** 0xffff + i
    code = push(P, 32) + b"\x81\x80\x09\x90\x50" + push(5, 1) + b"\x01"
    code += push(0xFFFF, 2) + b"\x90\x0a\x81\x01"
    return loop(n, 3, lambda at: code), expected(
        n, 3, lambda i, x: pow((x * x % P + 5) & MASK, 0xFFFF, 1 << 256) + i
    )


def workloads():
    return {
        "stop": (b"\x00", b""),
        "arithmetic": arithmetic(),
        "branches": branches(),
        "memory-steady": memory_steady(),
        "memory-expanding": memory_expanding(),
        "mulmod_exp": modular(),
    }


def require_no_jit(name, options):
    """Stop unless the handle's effective options say its JIT is off."""
    if options["enable_jit"]:
        raise SystemExit(
            f"{name}: the handle runs with its JIT on, and background compilation can change the code "
            "between rounds; no timings reported"
        )


def timed(call, argument_lists):
    """Per-call nanoseconds and the raw results of one batch. Identical code for both engines."""
    begin = time.perf_counter_ns()
    results = [call(*arguments) for arguments in argument_lists]
    return (time.perf_counter_ns() - begin) / len(argument_lists), results


def verify(name, engine, got, want):
    if got != want:
        raise SystemExit(f"{name}: {engine} returned {got}, expected {want}; no timings reported")


def zig_batch(zig, name, code, want, size):
    handle, params = zig.prepare(code, b"", GAS)
    ns, results = timed(zig.lib.guillotine_call, [(handle, ctypes.byref(params))] * size)
    for outcome in [zig.take(result) for result in results]:
        verify(name, "Zig", outcome, (True, *want))
    return ns


def blood_batch(blood, name, code, want, size):
    outs = [ctypes.create_string_buffer(32) for _ in range(size)]
    metas = [(ctypes.c_uint64 * 2)(engines.UNWRITTEN, engines.UNWRITTEN) for _ in range(size)]
    calls = [(code, len(code), b"", 0, GAS, out, 32, meta, 2) for out, meta in zip(outs, metas)]
    ns, statuses = timed(blood.exec_raw, calls)
    # The flag covers the last call. An earlier trap returns 0 but leaves `meta` unwritten or
    # zeroed, and neither matches: `measure` requires gas_left > 0.
    blood.check_trap(name)
    left, output = want
    for status, out, meta in zip(statuses, outs, metas):
        # Compare the length itself: slicing 32 bytes to a longer length would hide it.
        got = (status, meta[0], meta[1], out.raw[: meta[0]])
        verify(name, "Blood", got, (0, len(output), left, output))
    return ns


def median_interval(samples):
    """95% confidence interval of the median from order statistics; None below 6 samples."""
    n, tail, rank = len(samples), 0, 0
    for k in range(n // 2):
        tail += math.comb(n, k)
        if 40 * tail > 1 << n:  # more than 2.5% in one tail
            break
        rank = k + 1
    ordered = sorted(samples)
    return [ordered[rank - 1], ordered[n - rank]] if rank else None


def summary(samples, gas):
    p50 = statistics.median(samples)
    p95 = sorted(samples)[-(-95 * len(samples) // 100) - 1]
    q1, _, q3 = statistics.quantiles(samples, n=4, method="inclusive")
    return {
        "ns_per_call_p50": p50,
        "ns_per_call_p50_ci95": median_interval(samples),
        "ns_per_call_iqr": q3 - q1,
        "ns_per_call_p95": p95,
        "mgas_per_s_p50": gas * 1_000 / p50,
        "batch_ns_per_call": samples,
    }


def measure(blood, zig, name, code, output, args):
    # Agreement first: Blood, Zig and the Python integers, on status, gas and output.
    status, left, out = blood.run(code, b"", GAS)
    verify(name, "Blood", (status, out), (0, output))
    verify(name, "Zig", zig.run(code, b"", GAS), (True, left, output))
    if not left:
        raise SystemExit(f"{name}: no gas left, so a trapped call could pass for a result")
    want = (left, output)
    run = {
        "zig": lambda: zig_batch(zig, name, code, want, args.batch),
        "blood": lambda: blood_batch(blood, name, code, want, args.batch),
    }
    for _ in range(args.warmup):
        for batch in run.values():
            batch()
    samples = {"zig": [], "blood": []}
    for i in range(args.rounds):
        for engine in ("zig", "blood") if i % 2 == 0 else ("blood", "zig"):
            samples[engine].append(run[engine]())
    gas = GAS - left
    ratios = [b / z for z, b in zip(samples["zig"], samples["blood"])]
    return {
        "bytecode_hex": code.hex(),
        "bytecode_sha256": hashlib.sha256(code).hexdigest(),
        "gas_limit": GAS,
        "gas_used": gas,
        "output_hex": output.hex(),
        "zig": summary(samples["zig"], gas),
        "blood": summary(samples["blood"], gas),
        "blood_over_zig_time_p50": statistics.median(ratios),
        "blood_over_zig_time_p50_ci95": median_interval(ratios),
    }


def table(report):
    columns = [f"{engine} {q} ns" for engine in ("Zig", "Blood") for q in ("p50", "IQR", "p95")]
    rows = [f"Zig tier: {report['zig']['tier']}", ""]
    rows.append(f"| workload | gas | {' | '.join(columns)} | Blood/Zig time (95% CI) |")
    rows.append("|---|" + "---:|" * (len(columns) + 2))
    for name, w in report["workloads"].items():
        times = [w[e][f"ns_per_call_{q}"] for e in ("zig", "blood") for q in ("p50", "iqr", "p95")]
        cells = " | ".join(f"{t:.0f}" for t in times)
        low, high = w["blood_over_zig_time_p50_ci95"]
        ratio = f"{w['blood_over_zig_time_p50']:.3f} ({low:.3f}-{high:.3f})"
        rows.append(f"| {name} | {w['gas_used']} | {cells} | {ratio} |")
    return "\n".join(rows +["", "Limitations:", *(f"- {line}" for line in report["limitations"])])


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--blood-lib", type=Path, required=True)
    p.add_argument("--zig-lib", type=Path, required=True)
    p.add_argument("--blood-build", required=True, help="compiler version and command that built --blood-lib")
    p.add_argument("--zig-build", required=True, help="compiler version and command that built --zig-lib")
    p.add_argument("--revision", required=True, help="source revision both libraries were built from")
    p.add_argument(
        "--zig-tier",
        choices=("default", "warm"),
        default="default",
        help="default: Tier 0, then Tier 1 by block; warm: Tier 0 off, whole Tier 1 schedules",
    )
    p.add_argument("--rounds", type=int, default=30, help="paired batches per workload")
    p.add_argument("--batch", type=int, default=20, help="calls per batch")
    p.add_argument("--warmup", type=int, default=3, help="untimed batches per engine")
    p.add_argument("--json", type=Path, required=True, help="report path")
    args = p.parse_args()
    if args.rounds < 6 or args.rounds % 2 or args.batch < 1 or args.warmup < 0:
        p.error("--rounds must be even and at least 6, --batch at least 1, --warmup at least 0")

    blood, zig = engines.Blood(args.blood_lib), engines.Zig(args.zig_lib, warm=args.zig_tier == "warm")
    options = zig.options()
    require_no_jit(args.zig_tier, options)
    report = {
        "revision": args.revision,
        "blood": {**engines.artifact(args.blood_lib), "build": args.blood_build},
        "zig": {
            **engines.artifact(args.zig_lib),
            "build": args.zig_build,
            "tier": args.zig_tier,
            "options": options,
        },
        "harness": [engines.artifact(f) for f in HARNESS],
        "host": {"platform": platform.platform(), "machine": platform.machine(), "cpus": os.cpu_count()},
        "python": platform.python_version(),
        "load_average_before": os.getloadavg(),
        "rounds": args.rounds,
        "batch": args.batch,
        "warmup": args.warmup,
        "limitations": LIMITATIONS,
        "workloads": {},
    }
    gc.disable()
    for name, (code, output) in workloads().items():
        report["workloads"][name] = measure(blood, zig, name, code, output, args)
        gc.collect()
    zig.close()
    report["load_average_after"] = os.getloadavg()
    args.json.write_text(json.dumps(report, indent=2) + "\n")
    print(table(report))


if __name__ == "__main__":
    main()
