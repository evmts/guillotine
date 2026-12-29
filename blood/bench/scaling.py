#!/usr/bin/env python3
"""Marginal cost per gas: how much longer each engine takes when a loop runs 5N passes, not N.

Subtracting the two times cancels per-call costs that do not depend on N. `bench.measure`
does the timing and the parity checks, and any wrong result ends the run without a report.
"""
import argparse
import ctypes
import gc
import json
import os
import platform
import statistics
import types
from pathlib import Path

import bench
from bench import engines

FACTOR = 5
WORKLOADS = {
    "arithmetic": (bench.arithmetic, 10_000),
    "branches": (bench.branches, 10_000),
    "memory-steady": (bench.memory_steady, 1_000),
    "memory-expanding": (bench.memory_expanding, 1_000),
    "mulmod_exp": (bench.modular, 1_000),
}
# Changes to the library's default options. No reference stays in Tier 0: see LIMITATIONS.
REFERENCES = {
    "tier0-start-unfused": {"enable_cold_tier0": True, "enable_fusion": False, "enable_jit": False},
    "tier1-fused": {"enable_cold_tier0": False, "enable_fusion": True, "enable_jit": False},
    "default": {},
}
LIMITATIONS = [
    "This is marginal cost per gas through each C ABI, not pure interpreter speed. Costs that grow "
    "with the loop, such as memory expansion, stay in.",
    "`memory-expanding` touches 32 KiB at N and 160 KiB at 5N, so its added gas includes quadratic "
    "expansion gas and its ns/gas is not a cost per pass. `memory-steady` uses 8 KiB at both sizes.",
    "Every reference runs with the JIT off. The run stops before any timing if a handle reports it on.",
    "`tier0-start-unfused` is not a Tier 0 measurement. A block runs in Tier 1 from its second counted visit, "
    "and the handle keeps its schedule between calls, so these loops run mostly in Tier 1.",
    "The effective tiers are the options the handle reports. The C ABI does not say which tier ran a block.",
    "The library ignores cold_tier0_osr_gas; the report lists it only because the options struct has it.",
    "Each reference is timed against its own Blood batches at a different time. Compare Blood with Zig "
    "inside a row, not Zig rows with each other.",
    "The 95% intervals treat rounds as independent and are not corrected for the number of rows.",
    "Synthetic loops over pure opcodes. They say nothing about storage, calls, precompiles or real blocks.",
    "The build descriptions are what the operator typed; only the artifact hashes are measured.",
]


class TierZig(engines.Zig):
    recycle = 1 << 62  # recreating the handle would drop its warm code between rounds

    def __init__(self, path, changes):
        super().__init__(path)
        self.requested = engines.ExecutionOptions()
        self.lib.guillotine_execution_options_default(ctypes.byref(self.requested))
        for name, value in changes.items():
            setattr(self.requested, name, value)

    def create(self, fork):
        if fork != engines.OSAKA:
            raise ValueError("the C ABI selects tiers only for Osaka")
        block = engines.BlockInfo(number=1, timestamp=1, gas_limit=30_000_000, chain_id=1)
        return self.lib.guillotine_evm_create_with_options(ctypes.byref(block), ctypes.byref(self.requested))

    def tiers(self):
        configured = {name: getattr(self.requested, name) for name, _ in self.requested._fields_}
        effective = self.options()
        if effective != configured:
            raise RuntimeError(f"asked for {configured}, the handle runs {effective}")
        return {"configured": configured, "effective": effective}


def open_reference(path, reference):
    """A handle for `reference` and its tiers, refused if its JIT is on."""
    zig = TierZig(path, REFERENCES[reference])
    tiers = zig.tiers()
    bench.require_no_jit(reference, tiers["effective"])
    return zig, tiers


def growth(small, large, gas):
    paired = [after - before for before, after in zip(small, large)]
    interval = bench.median_interval(paired)
    return {
        "median_time_growth_ns": statistics.median(large) - statistics.median(small),
        "paired_growth_ns": paired,
        "ns_per_gas_p50": statistics.median(paired) / gas,
        "ns_per_gas_ci95": interval and [ns / gas for ns in interval],
    }


def compare(times, gas):
    """Cost per added gas of each engine, and Blood over Zig round by round."""
    result = {engine: growth(*times[engine], gas) for engine in ("zig", "blood")}
    zig, blood = (result[engine]["paired_growth_ns"] for engine in ("zig", "blood"))
    result.update(blood_over_zig_p50=None, blood_over_zig_ci95=None)
    if min(zig + blood) <= 0:
        return {**result, "verdict": f"inconclusive: a round did not take longer at {FACTOR}N"}
    ratios = [b / z for z, b in zip(zig, blood)]
    interval = bench.median_interval(ratios)
    result.update(blood_over_zig_p50=statistics.median(ratios), blood_over_zig_ci95=interval)
    if interval is None:
        return {**result, "verdict": "inconclusive: fewer than 6 rounds"}
    if interval[1] < 1:
        return {**result, "verdict": "Blood costs less"}
    if interval[0] > 1:
        return {**result, "verdict": "Blood costs more"}
    return {**result, "verdict": "inconclusive: the interval includes 1"}


def scale(blood, zig, name, make, n, args):
    sizes = (n, FACTOR * n)
    programs = {size: make(size) for size in sizes}
    if len({len(code) for code, _ in programs.values()}) != 1:
        raise SystemExit(f"{name}: the two programs differ in length, so code analysis would not cancel")
    samples = {(engine, size): [] for engine in ("zig", "blood") for size in sizes}
    gas, digests = {}, {}
    # Blocks of two rounds: `measure` alternates the engines, this loop alternates the sizes.
    for block in range(args.rounds // 2):
        step = types.SimpleNamespace(rounds=2, batch=args.batch, warmup=0 if block else args.warmup)
        for size in reversed(sizes) if block % 2 else sizes:
            got = bench.measure(blood, zig, f"{name} n={size}", *programs[size], step)
            gas[size], digests[size] = got["gas_used"], got["bytecode_sha256"]
            for engine in ("zig", "blood"):
                samples[engine, size] += got[engine]["batch_ns_per_call"]
    added = gas[sizes[1]] - gas[n]
    if added <= 0:
        raise SystemExit(f"{name}: gas did not grow from n={n} to n={sizes[1]}")
    times = {engine: [samples[engine, size] for size in sizes] for engine in ("zig", "blood")}
    runs = [
        {
            "n": size,
            "gas_used": gas[size],
            "bytecode_sha256": digests[size],
            **{f"{engine}_batch_ns_per_call": samples[engine, size] for engine in ("zig", "blood")},
        }
        for size in sizes
    ]
    return {"runs": runs, "gas_growth": added, **compare(times, added)}


def spread(value, interval):
    if value is None:
        return "n/a"
    return f"{value:.3f} ({interval[0]:.3f}-{interval[1]:.3f})" if interval else f"{value:.3f} (no CI)"


def table(report):
    rows = ["| Zig reference | workload | added gas | Zig ns/gas | Blood ns/gas | Blood/Zig | verdict |"]
    rows.append("|---|---|---:|---:|---:|---:|---|")
    for reference, entry in report["references"].items():
        for name, w in entry["workloads"].items():
            costs = [spread(w[e]["ns_per_gas_p50"], w[e]["ns_per_gas_ci95"]) for e in ("zig", "blood")]
            cells = [*costs, spread(w["blood_over_zig_p50"], w["blood_over_zig_ci95"]), w["verdict"]]
            rows.append(f"| {reference} | {name} | {w['gas_growth']} | {' | '.join(cells)} |")
    rows += ["", "Medians of paired rounds, 95% CI in parentheses.", "", "Limitations:"]
    return "\n".join(rows + [f"- {line}" for line in report["limitations"]])


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--blood-lib", type=Path, required=True)
    p.add_argument("--zig-lib", type=Path, required=True)
    p.add_argument("--blood-build", required=True, help="compiler version and command that built --blood-lib")
    p.add_argument("--zig-build", required=True, help="compiler version and command that built --zig-lib")
    p.add_argument("--revision", required=True, help="source revision both libraries were built from")
    p.add_argument("--rounds", type=int, default=30, help="paired rounds per workload and reference")
    p.add_argument("--batch", type=int, default=2, help="calls per batch")
    p.add_argument("--warmup", type=int, default=3, help="untimed batches per engine and size")
    p.add_argument("--json", type=Path, required=True, help="report path")
    args = p.parse_args()
    if args.rounds < 2 or args.rounds % 2 or args.batch < 1 or args.warmup < 0:
        p.error("--rounds must be even and at least 2, --batch at least 1, --warmup at least 0")

    blood = engines.Blood(args.blood_lib)
    # Check every reference before timing the first one.
    for reference in REFERENCES:
        open_reference(args.zig_lib, reference)[0].close()
    report = {
        "revision": args.revision,
        "blood": {**engines.artifact(args.blood_lib), "build": args.blood_build},
        "zig": {**engines.artifact(args.zig_lib), "build": args.zig_build},
        "harness": [engines.artifact(path) for path in (*bench.HARNESS, Path(__file__))],
        "host": {"platform": platform.platform(), "machine": platform.machine(), "cpus": os.cpu_count()},
        "python": platform.python_version(),
        "load_average_before": os.getloadavg(),
        "rounds": args.rounds,
        "batch": args.batch,
        "warmup": args.warmup,
        "limitations": LIMITATIONS,
        "references": {},
    }
    gc.disable()
    for reference in REFERENCES:
        zig, tiers = open_reference(args.zig_lib, reference)
        entry = report["references"][reference] = {"tiers": tiers, "workloads": {}}
        for name, (make, n) in WORKLOADS.items():
            entry["workloads"][name] = scale(blood, zig, name, make, n, args)
            gc.collect()
        zig.close()
    report["load_average_after"] = os.getloadavg()
    args.json.write_text(json.dumps(report, indent=2) + "\n")
    print(table(report))


if __name__ == "__main__":
    main()
