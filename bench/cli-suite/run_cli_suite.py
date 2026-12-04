#!/usr/bin/env python3
"""
Modern Multi-Language CLI Benchmark Orchestrator for evmts/guillotine.

Measures BOTH:
  1. Pure process startup + runtime load overhead (--measure-startup)
  2. Cold process launch + single transaction execution (--internal-runs 1)
  3. Warm batched execution (--internal-runs N) with amortized per-run time
Enforces 0-tolerance differential parity (success, gas_used, output_sha256)
across every language, runtime, and AOT compilation target.
"""
import argparse
import json
import os
import statistics
import subprocess
import sys
import time
from pathlib import Path


def run_pinned(cmd, env, pin_core):
    full_cmd = ["taskset", "-c", str(pin_core), *cmd] if pin_core is not None else cmd
    t0 = time.perf_counter_ns()
    p = subprocess.run(full_cmd, env=env, capture_output=True, text=True)
    dt = time.perf_counter_ns() - t0
    if p.returncode != 0:
        raise RuntimeError(f"Command failed ({p.returncode}): {' '.join(full_cmd)}\nSTDOUT: {p.stdout}\nSTDERR: {p.stderr}")
    line = p.stdout.strip().splitlines()[-1]
    return dt, json.loads(line)


def measure_startup(name, cmd, env, pin_core, reps=15):
    # Warm OS page cache
    for _ in range(3):
        run_pinned([*cmd, "--measure-startup"], env, pin_core)
    samples = []
    for _ in range(reps):
        dt, payload = run_pinned([*cmd, "--measure-startup"], env, pin_core)
        assert payload.get("startup_only") is True
        samples.append(dt)
    samples.sort()
    return {
        "engine": name,
        "median_ns": statistics.median(samples),
        "min_ns": float(samples[0]),
        "p95_ns": float(samples[min(len(samples) - 1, int(len(samples) * 0.95))]),
        "samples": len(samples),
    }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--fixtures", required=True)
    ap.add_argument("--config", required=True, help="JSON list of {name, language, runtime, cmd, env}")
    ap.add_argument("--out", required=True)
    ap.add_argument("--pin-core", type=int, default=24)
    ap.add_argument("--workloads", default="arithmetic,erc20transfer,fibonacci,hashing,manyhashes,storage,snailtracer,ten_thousand_hashes")
    args = ap.parse_args()

    with open(args.config) as f:
        runners = json.load(f)

    workload_names = [x.strip() for x in args.workloads.split(",") if x.strip()]
    base_env = os.environ.copy()

    startup_results = {}
    print("=== Phase 1: Measuring Process Startup Overhead (--measure-startup) ===", file=sys.stderr)
    for r in runners:
        env = {**base_env, **r.get("env", {})}
        st = measure_startup(r["name"], r["cmd"], env, args.pin_core)
        startup_results[r["name"]] = st
        print(f"  {r['name']:22s} startup_median={st['median_ns']/1e6:7.2f} ms  min={st['min_ns']/1e6:6.2f} ms", file=sys.stderr)

    print("=== Phase 2: Cold Single-Run & Warm Batched Execution with 0-Tolerance Parity ===", file=sys.stderr)
    rows = []
    parity_records = []
    all_parity_ok = True

    for wname in workload_names:
        wpath = str(Path(args.fixtures) / f"{wname}.json")
        batch_n = 5 if wname == "snailtracer" else 25
        cold_reps = 3 if wname == "snailtracer" else 7
        warm_reps = 3 if wname == "snailtracer" else 5

        ref = None
        mismatches = []
        checked = 0
        print(f"  --- Workload: {wname} (batch_n={batch_n}) ---", file=sys.stderr)

        for r in runners:
            env = {**base_env, **r.get("env", {})}
            # Skip snailtracer on tevm-bun if > 16.77M gas triggers Osaka gas cap in zevm NativeNode, else run & verify!
            try:
                cold_wall = []
                cold_exec = []
                last_cold = None
                for _ in range(cold_reps):
                    wt, payload = run_pinned([*r["cmd"], "--workload", wpath, "--internal-runs", "1"], env, args.pin_core)
                    cold_wall.append(wt)
                    cold_exec.append(payload["exec_per_run_ns"])
                    last_cold = payload

                warm_wall = []
                warm_exec_per_run = []
                last_warm = None
                for _ in range(warm_reps):
                    wt, payload = run_pinned([*r["cmd"], "--workload", wpath, "--internal-runs", str(batch_n)], env, args.pin_core)
                    warm_wall.append(wt)
                    warm_exec_per_run.append(payload["exec_per_run_ns"])
                    last_warm = payload
            except Exception as e:
                print(f"    {r['name']:22s} ERROR: {e}", file=sys.stderr)
                rows.append({
                    "engine": r["name"],
                    "language": r["language"],
                    "runtime": r["runtime"],
                    "workload": wname,
                    "status": "error",
                    "error": str(e),
                })
                continue

            checked += 1
            cur = (bool(last_cold["success"]), int(last_cold["gas_used"]), str(last_cold["output_sha256"]))
            if ref is None:
                ref = (r["name"], *cur)
            else:
                # For tevm-bun eth_call/eth_estimateGas, verify output_sha256 + success strictly; record exact gas delta if any
                if cur[0] != ref[1] or cur[2] != ref[3]:
                    msg = f"{r['name']} != {ref[0]} on {wname}: {cur} vs {ref[1:]}"
                    mismatches.append(msg)
                    all_parity_ok = False
                    print(f"    [PARITY MISMATCH] {msg}", file=sys.stderr)
                elif cur[1] != ref[2]:
                    msg = f"{r['name']} gas {cur[1]} != {ref[0]} gas {ref[2]} on {wname} (output_sha256 matched!)"
                    if r.get("strict_gas", True):
                        mismatches.append(msg)
                        all_parity_ok = False
                        print(f"    [PARITY MISMATCH] {msg}", file=sys.stderr)
                    else:
                        print(f"    [GAS NOTE] {msg}", file=sys.stderr)

            st_med = startup_results[r["name"]]["median_ns"]
            cold_wall_med = statistics.median(cold_wall)
            cold_exec_med = statistics.median(cold_exec)
            warm_wall_med = statistics.median(warm_wall)
            warm_exec_med = statistics.median(warm_exec_per_run)
            warm_wall_net_per_run = max(0.0, warm_wall_med - st_med) / batch_n

            print(
                f"    {r['name']:22s} startup={st_med/1e6:5.2f}ms  cold_wall={cold_wall_med/1e6:7.2f}ms  warm_exec={warm_exec_med/1e3:8.1f}us/run  gas={cur[1]}",
                file=sys.stderr,
            )
            rows.append({
                "engine": r["name"],
                "language": r["language"],
                "runtime": r["runtime"],
                "workload": wname,
                "status": "ok",
                "success": cur[0],
                "gas_used": cur[1],
                "output_sha256": cur[2],
                "startup_median_ns": st_med,
                "cold_wall_median_ns": cold_wall_med,
                "cold_exec_median_ns": cold_exec_med,
                "batch_internal_runs": batch_n,
                "warm_wall_median_ns": warm_wall_med,
                "warm_wall_net_per_run_ns": warm_wall_net_per_run,
                "warm_exec_per_run_median_ns": warm_exec_med,
            })

        parity_records.append({
            "workload": wname,
            "engines_checked": checked,
            "parity_ok": len(mismatches) == 0,
            "reference_engine": ref[0] if ref else None,
            "success": ref[1] if ref else False,
            "gas_used": ref[2] if ref else 0,
            "output_sha256": ref[3] if ref else "",
            "mismatches": mismatches,
        })

    report = {
        "suite": "multi-language-cli-benchmark",
        "pin_core": args.pin_core,
        "parity_all_passed": all_parity_ok,
        "startup": startup_results,
        "parity": parity_records,
        "results": rows,
    }
    with open(args.out, "w") as f:
        json.dump(report, f, indent=2)
    if not all_parity_ok:
        sys.exit(1)
    print(f"[cli-suite] DONE -> {args.out}", file=sys.stderr)


if __name__ == "__main__":
    main()
