#!/usr/bin/env python3
"""Statistically gated A/B benchmark comparator for Guillotine.

Supports JSON reports from:
  - `zig build bench-micro -- --json <path>` (includes per-iteration `samples_ns`)
  - `zig build bench -- --json <path>` (`bench/report.zig` schema v1)
  - `zig build bench-blocks` JSON summary lines (`warm_median_ms`, `cold_ms`, ...)

When raw `samples_ns` are present on both baseline and candidate, computes:
  - Two-sided Mann-Whitney U p-value (with tie correction, zero external deps)
  - Deterministic percentile bootstrap 95% CI on `median(candidate) / median(baseline)`

Exits 0 when no confirmed regressions exceed `--max-regression-pct`, 1 when a
confirmed regression is detected, and 2 on invalid input.
"""

from __future__ import annotations

import argparse
import json
import math
import random
import statistics
import sys
from collections import Counter
from dataclasses import asdict, dataclass
from fractions import Fraction
from pathlib import Path
from typing import Any, Union


@dataclass(frozen=True)
class BenchSeries:
    name: str
    unit: str
    median: float | Fraction
    mean: float
    p95: float | None = None
    mad: float | None = None
    cv_pct: float | None = None
    samples: tuple[float, ...] = ()

    def exact_median(self) -> Fraction:
        # Preserve decimal report values and any exact per-operation division.
        return self.median if isinstance(self.median, Fraction) else Fraction(str(self.median))


# A v1 row's identity is independent of how many other modes completed.
SeriesKey = Union[str, tuple[str, str, str]]
Report = dict[SeriesKey, BenchSeries]


@dataclass(frozen=True)
class CompareRow:
    name: str
    unit: str
    base_median: float
    cand_median: float
    delta_pct: float
    speedup: float
    p_value: float | None
    ci_low_pct: float | None
    ci_high_pct: float | None
    base_cv_pct: float | None
    cand_cv_pct: float | None
    status: str


def _median_sorted(xs: list[float]) -> float:
    n = len(xs)
    mid = n // 2
    if n % 2 == 0:
        return 0.5 * (xs[mid - 1] + xs[mid])
    return xs[mid]


def mann_whitney_u_pvalue(xs: tuple[float, ...], ys: tuple[float, ...]) -> float:
    """Two-sided Mann-Whitney U p-value with tie correction (normal approx)."""
    n1 = len(xs)
    n2 = len(ys)
    if n1 == 0 or n2 == 0:
        return 1.0
    combined: list[tuple[float, int]] = [(v, 0) for v in xs] + [(v, 1) for v in ys]
    combined.sort(key=lambda item: item[0])

    n = n1 + n2
    rank_sum_x = 0.0
    tie_term = 0.0
    i = 0
    while i < n:
        j = i + 1
        while j < n and combined[j][0] == combined[i][0]:
            j += 1
        count = j - i
        # Average 1-based rank across [i, j)
        avg_rank = 0.5 * ((i + 1) + j)
        x_in_group = sum(1 for k in range(i, j) if combined[k][1] == 0)
        rank_sum_x += x_in_group * avg_rank
        if count > 1:
            tie_term += count * (count * count - 1)
        i = j

    u1 = rank_sum_x - (n1 * (n1 + 1)) / 2.0
    mean_u = (n1 * n2) / 2.0
    if n <= 1:
        return 1.0
    var_u = (n1 * n2 / 12.0) * ((n + 1.0) - tie_term / (n * (n - 1.0)))
    if var_u <= 0.0:
        return 1.0
    # Continuity correction
    diff = abs(u1 - mean_u)
    z = max(0.0, diff - 0.5) / math.sqrt(var_u)
    return max(0.0, min(1.0, math.erfc(z / math.sqrt(2.0))))


def bootstrap_median_ratio_ci(
    base: tuple[float, ...],
    cand: tuple[float, ...],
    resamples: int = 1000,
    seed: int = 0x5EED1234,
) -> tuple[float, float]:
    """Deterministic 95% percentile bootstrap CI for (median(cand)/median(base) - 1) * 100."""
    if not base or not cand or resamples <= 0:
        return (0.0, 0.0)
    rng = random.Random(seed)
    n_b = len(base)
    n_c = len(cand)
    deltas: list[float] = []
    for _ in range(resamples):
        b_draw = sorted(base[rng.randrange(n_b)] for _ in range(n_b))
        c_draw = sorted(cand[rng.randrange(n_c)] for _ in range(n_c))
        b_med = _median_sorted(b_draw)
        c_med = _median_sorted(c_draw)
        if b_med <= 0.0:
            deltas.append(0.0)
        else:
            deltas.append(((c_med / b_med) - 1.0) * 100.0)
    deltas.sort()
    lo_idx = max(0, int(math.floor(0.025 * (len(deltas) - 1))))
    hi_idx = min(len(deltas) - 1, int(math.ceil(0.975 * (len(deltas) - 1))))
    return (deltas[lo_idx], deltas[hi_idx])


def _extract_series(payload: dict[str, Any]) -> Report:
    out: Report = {}
    # Format 1: guillotine-micro-bench --json
    if payload.get("kind") == "micro-bench" and isinstance(payload.get("results"), list):
        for row in payload["results"]:
            name = str(row["name"])
            if name in out:
                raise ValueError(f"duplicate micro-benchmark: {name}")
            ops = float(row.get("ops_per_iter") or 1.0)
            raw_samples = row.get("samples_ns") or []
            per_op_samples = tuple(float(s) / ops for s in raw_samples if float(s) > 0.0)
            median = Fraction(str(row["median_ns_per_op"]))
            mean = float(row.get("mean_ns_per_op", median))
            p95 = float(row["p95_ns_per_op"]) if row.get("p95_ns_per_op") is not None else None
            mad = float(row["mad_ns_per_op"]) if row.get("mad_ns_per_op") is not None else None
            cv_pct = float(row["cv_pct"]) if row.get("cv_pct") is not None else None
            out[name] = BenchSeries(
                name=name,
                unit="ns/op",
                median=median,
                mean=mean,
                p95=p95,
                mad=mad,
                cv_pct=cv_pct,
                samples=per_op_samples,
            )
        return out

    # Format 2: guillotine-bench (bench/report.zig schema v1)
    if isinstance(payload.get("results"), list):
        for r in payload["results"]:
            if r.get("status") != "ok" or not isinstance(r.get("statistics"), dict):
                continue
            name = str(r["name"])
            key = (name, r.get("mode", "?"), r.get("hardfork", "?"))
            if key in out:
                raise ValueError(f"duplicate benchmark: {name} [{key[1]}/{key[2]}]")
            st = r["statistics"]
            ops = float(r.get("operations_per_call") or 1.0)
            med = Fraction(str(st["median_ns"])) / Fraction(str(ops))
            mean = float(st.get("mean_ns", st["median_ns"])) / ops
            p95 = float(st["p95_ns"]) / ops if st.get("p95_ns") is not None else None
            mad = float(st["mad_ns"]) / ops if st.get("mad_ns") is not None else None
            cv_pct = float(st["cv_pct"]) if st.get("cv_pct") is not None else None
            raw_samples = r.get("samples_ns") or []
            per_op_samples = tuple(float(s) / ops for s in raw_samples if float(s) > 0.0)
            out[key] = BenchSeries(
                name=name,
                unit="ns/op",
                median=med,
                mean=mean,
                p95=p95,
                mad=mad,
                cv_pct=cv_pct,
                samples=per_op_samples,
            )
        return out

    # Format 3: guillotine-bench-blocks JSON summary
    if "warm_median_ms" in payload and "blocks" in payload:
        for field, label in (
            ("warm_median_ms", "blocks/warm_median"),
            ("warm_mean_ms", "blocks/warm_mean"),
            ("warm_min_ms", "blocks/warm_min"),
            ("cold_ms", "blocks/cold"),
            ("realistic_warm_ms", "blocks/realistic_warm"),
        ):
            val = payload.get(field)
            if isinstance(val, (int, float)) and val > 0:
                out[label] = BenchSeries(
                    name=label,
                    unit="ms",
                    median=Fraction(str(val)),
                    mean=float(val),
                )
        return out

    raise ValueError("Unrecognized benchmark JSON schema")


def load_report(path: Path) -> Report:
    text = path.read_text(encoding="utf-8").strip()
    # Support single JSON doc or JSONL (take the last JSON object, e.g. blocks_bench output).
    try:
        payload = json.loads(text)
    except json.JSONDecodeError:
        lines = [ln.strip() for ln in text.splitlines() if ln.strip().startswith("{")]
        if not lines:
            raise
        payload = json.loads(lines[-1])
    if not isinstance(payload, dict):
        raise ValueError(f"Expected JSON object in {path}")
    return _extract_series(payload)


def compare_series(
    baseline: Report,
    candidate: Report,
    *,
    max_regression_pct: float = 5.0,
    min_improvement_pct: float = 3.0,
    alpha: float = 0.05,
    bootstrap_resamples: int = 1000,
    max_cv_pct: float = 15.0,
    name_filter: str = "",
) -> tuple[list[CompareRow], float]:
    # Qualify display names when either side has multiple variants. Filtering
    # uses that same label, while matching always uses the full identity.
    variants = Counter(key[0] for key in baseline.keys() | candidate.keys() if isinstance(key, tuple))
    matches = []
    for key in baseline.keys() & candidate.keys():
        name = baseline[key].name
        if isinstance(key, tuple) and variants[name] > 1:
            name = f"{name} [{key[1]}/{key[2]}]"
        if not name_filter or name_filter.lower() in name.lower():
            matches.append((name, key))
    rows: list[CompareRow] = []
    log_speedups: list[float] = []

    for name, key in sorted(matches):
        b = baseline[key]
        c = candidate[key]
        if b.median <= 0.0 or c.median <= 0.0:
            continue
        # Round only the final percentage. Binary subtraction after division
        # would turn an exact 100 -> 105 into 5.000000000000004%.
        ratio = c.exact_median() / b.exact_median()
        delta_pct = float((ratio - 1) * 100)
        speedup = float(1 / ratio)
        log_speedups.append(math.log(speedup))

        p_value: float | None = None
        ci_low: float | None = None
        ci_high: float | None = None
        has_samples = len(b.samples) >= 3 and len(c.samples) >= 3
        if has_samples:
            p_value = mann_whitney_u_pvalue(b.samples, c.samples)
            ci_low, ci_high = bootstrap_median_ratio_ci(
                b.samples, c.samples, resamples=bootstrap_resamples
            )

        worst_cv = max(
            v for v in (b.cv_pct, c.cv_pct, 0.0) if v is not None
        )

        if has_samples:
            assert p_value is not None and ci_low is not None and ci_high is not None
            stat_sig_reg = delta_pct > max_regression_pct and p_value < alpha and ci_low > 0.0
            stat_sig_imp = delta_pct < -min_improvement_pct and p_value < alpha and ci_high < 0.0
            if stat_sig_reg:
                status = "REGRESSED"
            elif stat_sig_imp:
                status = "IMPROVED"
            elif abs(delta_pct) > max_regression_pct:
                status = "NOISY"
            elif worst_cv > max_cv_pct:
                status = "NOISY"
            else:
                status = "UNCHANGED"
        else:
            if delta_pct > max_regression_pct:
                status = "REGRESSED"
            elif delta_pct < -min_improvement_pct:
                status = "IMPROVED"
            elif worst_cv > max_cv_pct:
                status = "NOISY"
            else:
                status = "UNCHANGED"

        rows.append(
            CompareRow(
                name=name,
                unit=b.unit,
                base_median=float(b.median),
                cand_median=float(c.median),
                delta_pct=delta_pct,
                speedup=speedup,
                p_value=p_value,
                ci_low_pct=ci_low,
                ci_high_pct=ci_high,
                base_cv_pct=b.cv_pct,
                cand_cv_pct=c.cv_pct,
                status=status,
            )
        )

    geomean_speedup = math.exp(statistics.fmean(log_speedups)) if log_speedups else 1.0
    return rows, geomean_speedup


def format_markdown(rows: list[CompareRow], geomean_speedup: float) -> str:
    lines = [
        "| Benchmark | Baseline | Candidate | Delta | Speedup | 95% CI | p-value | CV% (B/C) | Status |",
        "|:--|--:|--:|--:|--:|:--:|--:|:--:|:--|",
    ]
    for r in rows:
        ci = (
            f"[{r.ci_low_pct:+.1f}%, {r.ci_high_pct:+.1f}%]"
            if r.ci_low_pct is not None and r.ci_high_pct is not None
            else "—"
        )
        pv = f"{r.p_value:.4f}" if r.p_value is not None else "—"
        cv = (
            f"{r.base_cv_pct:.1f}/{r.cand_cv_pct:.1f}"
            if r.base_cv_pct is not None and r.cand_cv_pct is not None
            else "—"
        )
        lines.append(
            f"| {r.name} | {r.base_median:.2f} {r.unit} | {r.cand_median:.2f} {r.unit} | "
            f"{r.delta_pct:+.2f}% | {r.speedup:.2f}x | {ci} | {pv} | {cv} | {r.status} |"
        )

    counts = {s: sum(1 for r in rows if r.status == s) for s in ("IMPROVED", "REGRESSED", "NOISY", "UNCHANGED")}
    lines.append("")
    lines.append(
        f"**Summary**: {len(rows)} matched | geomean speedup **{geomean_speedup:.3f}x** | "
        f"improved={counts['IMPROVED']} regressed={counts['REGRESSED']} "
        f"noisy={counts['NOISY']} unchanged={counts['UNCHANGED']}"
    )
    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("baseline", type=Path, help="Baseline benchmark JSON file")
    ap.add_argument("candidate", type=Path, help="Candidate benchmark JSON file")
    ap.add_argument("--max-regression-pct", type=float, default=5.0)
    ap.add_argument("--min-improvement-pct", type=float, default=3.0)
    ap.add_argument("--alpha", type=float, default=0.05)
    ap.add_argument("--bootstrap", type=int, default=1000)
    ap.add_argument("--max-cv-pct", type=float, default=15.0)
    ap.add_argument("--filter", default="")
    ap.add_argument("--fail-on-noisy", action="store_true")
    ap.add_argument("--json-out", type=Path, default=None)
    args = ap.parse_args(argv)

    try:
        base = load_report(args.baseline)
        cand = load_report(args.candidate)
    except Exception as exc:
        sys.stderr.write(f"bench-compare: failed to load reports: {exc}\n")
        return 2

    rows, geomean = compare_series(
        base,
        cand,
        max_regression_pct=args.max_regression_pct,
        min_improvement_pct=args.min_improvement_pct,
        alpha=args.alpha,
        bootstrap_resamples=args.bootstrap,
        max_cv_pct=args.max_cv_pct,
        name_filter=args.filter,
    )
    if not rows:
        sys.stderr.write("bench-compare: no matching benchmarks between baseline and candidate\n")
        return 2

    print(format_markdown(rows, geomean))

    if args.json_out is not None:
        args.json_out.parent.mkdir(parents=True, exist_ok=True)
        args.json_out.write_text(
            json.dumps(
                {
                    "geomean_speedup": geomean,
                    "matched": len(rows),
                    "regressed": sum(1 for r in rows if r.status == "REGRESSED"),
                    "improved": sum(1 for r in rows if r.status == "IMPROVED"),
                    "noisy": sum(1 for r in rows if r.status == "NOISY"),
                    "rows": [asdict(r) for r in rows],
                },
                indent=2,
            )
            + "\n",
            encoding="utf-8",
        )

    has_reg = any(r.status == "REGRESSED" for r in rows)
    has_noisy = any(r.status == "NOISY" for r in rows)
    if has_reg or (args.fail_on_noisy and has_noisy):
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
