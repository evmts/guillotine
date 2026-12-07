#!/usr/bin/env python3
"""Real-benchmark, trace-driven Tier 1 & Tier 0 fusion optimizer for Guillotine EVM.

Replaces the legacy static `scripts/tune-fusions.py` script.

Architecture (synthesized from Astra + Fable + Neon):
  1. Dynamic Tier 1 census (`-Devm-fusion-trace=true` + `--dump-fusion-trace`) records exact
     per-basic-block emissions and Tier 1 executions across large out-of-sample block corpora.
  2. Exact Zig offline rematcher (`guillotine-fusion-sim`) mirrors `Bytecode.fusionAt` and
     `Dispatch.quickPlainTables` bit-for-bit to compute exact dynamic hit counts, eliminated
     tailcalls, decode slow-path probes, and schedule item counts for any candidate mask.
  3. Anchors + Resolution IV fractional factorial (2^(16-11) = 32 runs) over 16 coupled
     fusion clusters (aligned with `quickPlainTables` starter classes, overlap conflicts,
     and operand-width families) averages out CPU binary code-layout noise across 16 vs 16
     builds while isolating every cluster main effect cleanly from 2-factor interactions.
  4. Ridge regression (with leave-one-out CV) fits hardware cycle weights to measured Cold
     and Realistic Warm timings, then proposes refined masks (including individual-fusion
     pruning and conflict-cluster swaps) for paired A/B confirmation via `bench-pinned.py`.
  5. Mechanical out-of-sample guard refuses any training/search bundle overlapping the
     sealed canonical benchmark window (`26498000..26498999`).
"""
from __future__ import annotations

import argparse
import json
import math
import random
import subprocess
import sys
from pathlib import Path
from typing import Any

SEALED_RANGES: dict[int, list[tuple[int, int]]] = {
    1: [(26498000, 26498999)],
}

# 16 cohesive clusters partitioning all 66 selectable OpcodeSynthetic tags.
# Aligned with `Dispatch.quickPlainTables` starter classes, overlap conflicts, and limb widths.
CLUSTERS: list[tuple[str, list[str]]] = [
    ("C01_PUSH_ARITH_INLINE", [
        "PUSH_ADD_INLINE", "PUSH_SUB_INLINE", "PUSH_MUL_INLINE", "PUSH_DIV_INLINE",
    ]),
    ("C02_PUSH_BITWISE_INLINE", [
        "PUSH_AND_INLINE", "PUSH_OR_INLINE", "PUSH_XOR_INLINE",
    ]),
    ("C03_AND_MASK160", [
        "AND_MASK160",
    ]),
    ("C04_SHIFTS", [
        "PUSH_SHL_INLINE", "PUSH_SHR_INLINE", "PUSH_SAR_INLINE",
    ]),
    ("C05_PUSH_MEM", [
        "PUSH_MLOAD_INLINE", "PUSH_MSTORE_INLINE", "PUSH_MSTORE8_INLINE",
        "PUSH_MEMORY_OUT_OF_BOUNDS",
    ]),
    ("C06_STATIC_JUMPS", [
        "JUMP_TO_STATIC_LOCATION", "JUMPI_TO_STATIC_LOCATION",
    ]),
    ("C07_CMP_JUMPI", [
        "ISZERO_JUMPI", "EQ_JUMPI", "LT_JUMPI", "GT_JUMPI",
    ]),
    ("C08_CMP_INV_JUMPI", [
        "NOT_EQ_JUMPI", "LT_ISZERO_JUMPI", "GT_ISZERO_JUMPI",
    ]),
    ("C09_DUP_ISZERO_JUMPI", [
        "DUP1_ISZERO_JUMPI", "DUPN_ISZERO_JUMPI",
    ]),
    ("C10_PUSH_ADD_DUP1", [
        "PUSH_ADD_DUP1_INLINE",
    ]),
    ("C11_PUSH_SWAP1_OPS", [
        "COUNTDOWN_JUMPI", "PUSH_SWAP1_SUB_INLINE",
        "PUSH_SWAP1_DIV_INLINE", "PUSH_SWAP1_MOD_INLINE",
    ]),
    ("C12_POP_CLEANUP", [
        "SWAP1_POP", "SWAP2_POP", "POP2", "POP3",
    ]),
    ("C13_DUP_ADD_MSTORE", [
        "DUP_ADD", "DUP2_MSTORE", "ADD_MSTORE",
    ]),
    ("C14_PUSH_PUSH_FOLD", [
        "PUSH_PUSH_INLINE", "CONST_FOLD3_INLINE", "CONST_FOLD3_WIDE", "ISZERO_ISZERO",
    ]),
    ("C15_WIDE_LIMBS2", [
        "PUSH_ADD_LIMBS2", "PUSH_MUL_LIMBS2", "PUSH_DIV_LIMBS2", "PUSH_SUB_LIMBS2",
        "PUSH_AND_LIMBS2", "PUSH_OR_LIMBS2", "PUSH_XOR_LIMBS2", "PUSH_ADD_DUP1_LIMBS2",
    ]),
    ("C16_WIDE_LIMBS34", [
        "PUSH_ADD_LIMBS3", "PUSH_ADD_LIMBS4", "PUSH_MUL_LIMBS3", "PUSH_MUL_LIMBS4",
        "PUSH_DIV_LIMBS3", "PUSH_DIV_LIMBS4", "PUSH_SUB_LIMBS3", "PUSH_SUB_LIMBS4",
        "PUSH_AND_LIMBS3", "PUSH_AND_LIMBS4", "PUSH_OR_LIMBS3", "PUSH_OR_LIMBS4",
        "PUSH_XOR_LIMBS3", "PUSH_XOR_LIMBS4", "PUSH_ADD_DUP1_LIMBS3", "PUSH_ADD_DUP1_LIMBS4",
    ]),
]

ALL_FUSIONS: list[str] = [tag for _, tags in CLUSTERS for tag in tags]
assert len(ALL_FUSIONS) == 66 and len(set(ALL_FUSIONS)) == 66

PRE_WAVE4_45: list[str] = [
    t for name, tags in CLUSTERS
    if name in {
        "C01_PUSH_ARITH_INLINE", "C02_PUSH_BITWISE_INLINE", "C03_AND_MASK160",
        "C05_PUSH_MEM", "C06_STATIC_JUMPS", "C07_CMP_JUMPI",
        "C10_PUSH_ADD_DUP1", "C15_WIDE_LIMBS2", "C16_WIDE_LIMBS34",
    }
    for t in tags
] + ["PUSH_SHL_INLINE", "PUSH_SHR_INLINE"]


def mask_from_clusters(bits: list[int]) -> list[str]:
    tags: list[str] = []
    for bit, (_, ctags) in zip(bits, CLUSTERS):
        if bit:
            tags.extend(ctags)
    return sorted(tags)


def mask_csv(tags: list[str]) -> str:
    if not tags:
        return "none"
    if len(tags) == len(ALL_FUSIONS):
        return "all"
    return ",".join(sorted(tags))


def hadamard_res4_design() -> list[list[int]]:
    """Generate a 32-run Resolution IV 2^(16-11) fractional factorial design.

    Constructed as the exact foldover of the 16-run Sylvester-Hadamard saturated design
    over 16 binary factors:
      - Every factor is +1 in exactly 16 runs and 0 in exactly 16 runs.
      - Every pair of factors is orthogonal (8,8,8,8 across the 4 combinations).
      - Foldover guarantees Resolution IV: zero aliasing between any main effect and any
        two-factor interaction.
    """
    # 16x16 Sylvester Hadamard matrix (entries in {0, 1} representing {-1, +1})
    H: list[list[int]] = [[1]]
    while len(H) < 16:
        n = len(H)
        top = [row + row for row in H]
        bot = [row + [1 - v for v in row] for row in H]
        H = top + bot
    # First 16 runs + exact foldover (complement) = 32 Resolution IV runs.
    # Drop all-1s column 0? Keep column 0 as factor 0: in foldover, col 0 is 16 ones then 16 zeros,
    # orthogonal to all other 15 columns (which have 8 ones/8 zeros in each half).
    runs = [row[:] for row in H] + [[1 - v for v in row] for row in H]
    # Verify orthogonality & balance mathematically
    assert len(runs) == 32
    for j in range(16):
        assert sum(r[j] for r in runs) == 16
        for k in range(j + 1, 16):
            both = sum(1 for r in runs if r[j] == 1 and r[k] == 1)
            assert both == 8, f"non-orthogonal cols {j},{k}: {both}"
    return runs


def generate_screening_design() -> list[dict[str, Any]]:
    """Build anchors + 32-run Resolution IV factorial design (skipping exact duplicates)."""
    specs: list[dict[str, Any]] = []
    seen: set[tuple[str, bool, bool]] = set()

    def add(name: str, tags: list[str], t0_jumps: bool = True, prefer_add_dup1: bool = True, kind: str = "anchor") -> None:
        csv = mask_csv(tags)
        key = (csv, t0_jumps, prefer_add_dup1)
        if key in seen:
            return
        seen.add(key)
        specs.append({
            "name": name,
            "kind": kind,
            "mask": csv,
            "count": len(tags),
            "tier0_jumps": t0_jumps,
            "prefer_add_dup1": prefer_add_dup1,
        })

    # Core anchors
    add("anchor_full_66", ALL_FUSIONS, True, True)
    add("anchor_empty_t0on", [], True, True)
    add("anchor_off_t0off", [], False, True)
    add("anchor_full_t0off", ALL_FUSIONS, False, True)
    add("anchor_full_no_prefer_add_dup1", ALL_FUSIONS, True, False)
    add("anchor_pre_wave4_45", PRE_WAVE4_45, True, True)
    add(
        "anchor_no_wide_limbs",
        [t for name, tags in CLUSTERS if name not in {"C15_WIDE_LIMBS2", "C16_WIDE_LIMBS34"} for t in tags],
        True, True,
    )
    add(
        "anchor_push_starts_only",
        [t for name, tags in CLUSTERS if name in {
            "C01_PUSH_ARITH_INLINE", "C02_PUSH_BITWISE_INLINE", "C03_AND_MASK160",
            "C04_SHIFTS", "C05_PUSH_MEM", "C06_STATIC_JUMPS", "C10_PUSH_ADD_DUP1",
            "C11_PUSH_SWAP1_OPS",
        } for t in tags] + ["PUSH_PUSH_INLINE", "CONST_FOLD3_INLINE", "CONST_FOLD3_WIDE"],
        True, True,
    )

    # 32-run Resolution IV fractional factorial (rows 0 and 16 are all-1 and all-0, deduplicated automatically)
    for idx, bits in enumerate(hadamard_res4_design()):
        tags = mask_from_clusters(bits)
        add(f"fact_{idx:02d}", tags, True, True, kind="factorial")

    return specs


def check_out_of_sample(bundle_paths: list[Path]) -> list[dict[str, Any]]:
    """Mechanically verify zero overlap with sealed canonical benchmark blocks."""
    meta: list[dict[str, Any]] = []
    for p in bundle_paths:
        # Read lightweight header/metadata without holding huge bundles unnecessarily
        raw = json.loads(p.read_text())
        chain_id = int(raw.get("chain_id", 1))
        blocks = raw.get("blocks", [])
        if blocks:
            nums = [int(b["number"]) for b in blocks]
            lo, hi = min(nums), max(nums)
        else:
            lo = int(raw.get("start_block", 0))
            hi = int(raw.get("end_block", 0))
            nums = list(range(lo, hi + 1))
        sealed = SEALED_RANGES.get(chain_id, [])
        for s_lo, s_hi in sealed:
            overlap = [n for n in nums if s_lo <= n <= s_hi]
            if overlap:
                raise SystemExit(
                    f"ERROR: out-of-sample violation in {p}: chain {chain_id} overlaps sealed range "
                    f"{s_lo}..{s_hi} ({len(overlap)} blocks, first={overlap[0]})"
                )
        meta.append({"path": str(p), "chain_id": chain_id, "start_block": lo, "end_block": hi, "blocks": len(nums)})
    return meta


def solve_linear_system(A: list[list[float]], b: list[float]) -> list[float]:
    """Pure-Python Gaussian elimination with partial pivoting (zero external deps)."""
    n = len(b)
    M = [row[:] + [rhs] for row, rhs in zip(A, b)]
    for col in range(n):
        pivot = max(range(col, n), key=lambda r: abs(M[r][col]))
        M[col], M[pivot] = M[pivot], M[col]
        diag = M[col][col]
        if abs(diag) < 1e-12:
            M[col][col] = 1e-12
            diag = 1e-12
        for j in range(col, n + 1):
            M[col][j] /= diag
        for r in range(n):
            if r == col:
                continue
            factor = M[r][col]
            if factor == 0.0:
                continue
            for j in range(col, n + 1):
                M[r][j] -= factor * M[col][j]
    return [M[i][n] for i in range(n)]


def fit_ridge(X: list[list[float]], y: list[float], lam: float) -> tuple[float, list[float]]:
    """Fit intercept + ridge weights: minimize ||y - (b0 + X w)||^2 + lam ||w||^2."""
    n = len(X)
    p = len(X[0])
    y_mean = sum(y) / n
    x_means = [sum(X[i][j] for i in range(n)) / n for j in range(p)]
    Xc = [[X[i][j] - x_means[j] for j in range(p)] for i in range(n)]
    yc = [y[i] - y_mean for i in range(n)]

    XtX = [[0.0] * p for _ in range(p)]
    Xty = [0.0] * p
    for i in range(n):
        row = Xc[i]
        yi = yc[i]
        for j in range(p):
            Xty[j] += row[j] * yi
            rj = row[j]
            for k in range(j, p):
                XtX[j][k] += rj * row[k]
    for j in range(p):
        XtX[j][j] += lam
        for k in range(j + 1, p):
            XtX[k][j] = XtX[j][k]
    w = solve_linear_system(XtX, Xty)
    b0 = y_mean - sum(x_means[j] * w[j] for j in range(p))
    return b0, w


def fit_ridge_loocv(X: list[list[float]], y: list[float]) -> tuple[float, list[float], float, float]:
    """Select ridge lambda by leave-one-out cross-validation; return (b0, w, best_lam, loocv_r2)."""
    n = len(X)
    y_mean = sum(y) / n
    ss_tot = sum((yi - y_mean) ** 2 for yi in y) or 1e-12
    best = (float("inf"), 1.0)
    for lam in (0.01, 0.05, 0.2, 0.5, 1.0, 2.0, 5.0, 15.0, 50.0):
        se = 0.0
        for i in range(n):
            Xtr = X[:i] + X[i + 1 :]
            ytr = y[:i] + y[i + 1 :]
            b0, w = fit_ridge(Xtr, ytr, lam)
            pred = b0 + sum(X[i][j] * w[j] for j in range(len(w)))
            se += (y[i] - pred) ** 2
        if se < best[0]:
            best = (se, lam)
    best_se, best_lam = best
    b0, w = fit_ridge(X, y, best_lam)
    return b0, w, best_lam, 1.0 - best_se / ss_tot


def analyze_factorial(records: list[dict[str, Any]], metric: str = "cold_ms") -> dict[str, Any]:
    """Analyze measured factorial + anchor runs and rank every cluster's real speedup effect."""
    base_rec = next((r for r in records if r["name"] == "anchor_full_66"), records[0])
    base_t = float(base_rec[metric])

    X: list[list[float]] = []
    y: list[float] = []
    used: list[dict[str, Any]] = []
    for r in records:
        if r.get("tier0_jumps", True) is False or r.get("prefer_add_dup1", True) is False:
            continue
        if metric not in r or r[metric] is None or float(r[metric]) <= 0:
            continue
        mask_set = set(ALL_FUSIONS) if r["mask"] == "all" else (set() if r["mask"] == "none" else set(r["mask"].split(",")))
        row = [
            sum(1 for t in tags if t in mask_set) / len(tags)
            for _, tags in CLUSTERS
        ]
        # Positive log_gain means faster than anchor_full_66
        log_gain = math.log(base_t / float(r[metric]))
        X.append(row)
        y.append(log_gain)
        used.append(r)

    b0, w, best_lam, loocv_r2 = fit_ridge_loocv(X, y)

    # Also compute direct factorial contrast (mean(ON) - mean(OFF)) over balanced factorial rows
    fact_rows = [
        (row, yi)
        for row, yi, rec in zip(X, y, used)
        if rec.get("kind") == "factorial" or rec["name"] in ("anchor_full_66", "anchor_empty_t0on")
    ]
    effects = []
    for j, (cname, tags) in enumerate(CLUSTERS):
        on_vals = [yi for row, yi in fact_rows if row[j] > 0.5]
        off_vals = [yi for row, yi in fact_rows if row[j] <= 0.5]
        contrast = (sum(on_vals) / len(on_vals) - sum(off_vals) / len(off_vals)) if (on_vals and off_vals) else w[j]
        # Bootstrap SE of the factorial contrast
        rng = random.Random(20261206 + j)
        boots = []
        if len(on_vals) >= 2 and len(off_vals) >= 2:
            for _ in range(400):
                b_on = sum(rng.choice(on_vals) for _ in range(len(on_vals))) / len(on_vals)
                b_off = sum(rng.choice(off_vals) for _ in range(len(off_vals))) / len(off_vals)
                boots.append(b_on - b_off)
            boots.sort()
            ci_lo, ci_hi = boots[int(0.05 * len(boots))], boots[int(0.95 * len(boots))]
        else:
            ci_lo = ci_hi = contrast
        effects.append({
            "cluster": cname,
            "tags": tags,
            "ridge_pct": round(100.0 * w[j], 3),
            "contrast_pct": round(100.0 * contrast, 3),
            "ci90_lo_pct": round(100.0 * ci_lo, 3),
            "ci90_hi_pct": round(100.0 * ci_hi, 3),
            "n_on": len(on_vals),
            "n_off": len(off_vals),
        })

    effects.sort(key=lambda e: e["ridge_pct"], reverse=True)

    # Propose top candidate subsets from the fitted model (sweeping positive thresholds)
    proposals = []
    seen_csvs: set[str] = set()
    for name, thresh in [
        ("prop_pos_ridge", 0.0),
        ("prop_gt_0p1pct", 0.1),
        ("prop_gt_0p25pct", 0.25),
        ("prop_gt_0p5pct", 0.5),
        ("prop_ci90_positive", None),
        ("prop_drop_neg_0p1", -0.1),
    ]:
        if thresh is None:
            chosen = [t for e in effects if e["ci90_lo_pct"] > 0.0 for t in e["tags"]]
        else:
            chosen = [t for e in effects if e["ridge_pct"] > thresh for t in e["tags"]]
        csv = mask_csv(chosen)
        if csv not in seen_csvs:
            seen_csvs.add(csv)
            pred_pct = 100.0 * (b0 + sum(
                w[j] for j, (_, tags) in enumerate(CLUSTERS)
                if all(t in chosen for t in tags)
            ))
            proposals.append({"name": name, "count": len(chosen), "pred_gain_pct": round(pred_pct, 3), "mask": csv})

    return {
        "metric": metric,
        "baseline_ms": base_t,
        "samples": len(used),
        "ridge_lambda": best_lam,
        "loocv_r2": round(loocv_r2, 4),
        "cluster_effects": effects,
        "proposals": proposals,
    }


def emit_zig_mask(name: str, mask_str: str) -> str:
    if mask_str == "all":
        return f"pub const {name} = FusionMask.full;"
    if mask_str == "none" or not mask_str:
        return f"pub const {name} = FusionMask.empty;"
    tags = sorted(t.strip() for t in mask_str.split(",") if t.strip())
    body = ",\n    ".join(f".{t}" for t in tags)
    return f"pub const {name} = FusionMask.initMany(&.{{\n    {body},\n}});"


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_des = sub.add_parser("design", help="Emit anchors + 32-run Resolution IV fractional factorial build matrix")
    p_des.add_argument("--out", type=Path, default=None)
    p_des.add_argument("--format", choices=("json", "tsv"), default="json")

    p_guard = sub.add_parser("guard", help="Verify zero overlap with sealed canonical benchmark blocks")
    p_guard.add_argument("bundles", type=Path, nargs="+")

    p_ana = sub.add_parser("analyze", help="Fit ridge + factorial contrasts to measured replay results")
    p_ana.add_argument("results_json", type=Path)
    p_ana.add_argument("--metric", default="cold_ms")
    p_ana.add_argument("--out", type=Path, default=None)

    p_emit = sub.add_parser("emit", help="Emit Zig FusionMask declaration from a comma-separated mask")
    p_emit.add_argument("--name", default="optimized_default")
    p_emit.add_argument("--mask", required=True)

    args = parser.parse_args()
    if args.cmd == "design":
        specs = generate_screening_design()
        if args.format == "tsv":
            lines = [f"{s['name']}\t{s['mask']}\t{1 if s['prefer_add_dup1'] else 0}" for s in specs]
            text = "\n".join(lines) + "\n"
        else:
            text = json.dumps(specs, indent=2) + "\n"
        if args.out:
            args.out.write_text(text)
        else:
            sys.stdout.write(text)
    elif args.cmd == "guard":
        meta = check_out_of_sample(args.bundles)
        print(json.dumps({"ok": True, "bundles": meta}, indent=2))
    elif args.cmd == "analyze":
        records = json.loads(args.results_json.read_text())
        summary = analyze_factorial(records, metric=args.metric)
        text = json.dumps(summary, indent=2) + "\n"
        if args.out:
            args.out.write_text(text)
        else:
            sys.stdout.write(text)
    elif args.cmd == "emit":
        print(emit_zig_mask(args.name, args.mask))


if __name__ == "__main__":
    main()
