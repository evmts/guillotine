#!/usr/bin/env python3
"""A/B perf gate: turn a pinned A/B report into KEEP, DISCARD or INCONCLUSIVE, and log every discard.

Input is the `ab.json` written by `scripts/bench-pinned.sh ab` (interleaved, core-swapped, parity-
checked pairs). The gate applies one fixed rule so that no experiment is kept on a hunch or dropped
without a record:

  PARITY     any parity failure                                        -> DISCARD
  EVIDENCE   incomplete requested rounds or too few clean pairs         -> INCONCLUSIVE
  CONTROL    A/A control drifts by half the required gain or more       -> INCONCLUSIVE
  GAIN       primary metric median gain >= --min-gain-pct
             and (when set) best-of-N gain >= --min-gain-ms
             and the mean gain also clears that gate and exceeds twice its standard error
  NO HARM    every other metric regresses by at most --max-regress-pct
  GAIN and NO HARM                                                      -> KEEP, else DISCARD

A DISCARD appends a numbered entry to docs/research/failed-experiments.md. The entry needs the
hypothesis, the root cause and the lesson: a discard with no stated lesson gets repeated.

Usage:
  python3 scripts/ab-perf-gate.py decide --ab /tmp/ab/ab.json [--aa /tmp/aa/ab.json] \\
      --title "Epoch-stamped SlotStore entry" --who Fable --hypothesis "..." \\
      [--metric cold_ms] [--min-gain-pct 1.0] [--min-gain-ms 350] [--max-regress-pct 0.5] \\
      [--location "patch and report paths"] [--root-cause "..."] [--lesson "..."] [--json]
  python3 scripts/ab-perf-gate.py check-log [--log docs/research/failed-experiments.md]

Exit codes of `decide`: 0 KEEP, 1 DISCARD (logged), 3 INCONCLUSIVE (measure again), 2 usage error
(including a DISCARD that lacks --root-cause or --lesson: nothing is logged and nothing is decided).
"""

from __future__ import annotations

import argparse
import datetime
import fcntl
import json
import math
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DEFAULT_LOG = ROOT / "docs" / "research" / "failed-experiments.md"
METRIC_LABEL = {"cold_ms": "Cold", "realistic_warm_ms": "Realistic Warm"}
REQUIRED_FIELDS = ("Location", "Hypothesis", "Measured Result", "Root Cause", "Lesson Learned")
HEADING = re.compile(r"^## (\d+)\. (.+) \((.+), (\d{4}-\d{2}-\d{2})\)\s*$")

EXIT_KEEP, EXIT_DISCARD, EXIT_USAGE, EXIT_INCONCLUSIVE = 0, 1, 2, 3


def incomplete(report: dict, minimum: int) -> str | None:
    # bench-pinned writes the partial summary even when it exits EXIT_NOISY.
    # Older summaries omit rounds_wanted, so keep the gate's own minimum.
    clean = report.get("clean_pairs")
    wanted = report.get("rounds_wanted", minimum)
    if type(clean) is not int or clean < 0 or type(wanted) is not int or wanted < 1 or minimum < 1:
        return "invalid clean_pairs or rounds_wanted"
    required = max(minimum, wanted)
    if clean < required:
        return f"{clean} clean pairs, need {required} (rejected as noisy: {report.get('rejected_pairs', 0)})"
    return None


def finite(value) -> bool:
    return (type(value) is int and abs(value) <= sys.float_info.max) or (type(value) is float and math.isfinite(value))


def decide(
    ab: dict,
    *,
    aa: dict | None = None,
    metric: str = "cold_ms",
    min_gain_pct: float = 1.0,
    min_gain_ms: float = 0.0,
    max_regress_pct: float = 0.5,
    min_pairs: int = 5,
) -> dict:
    """Apply the gate. Returns {verdict, reasons, primary, others}. Gains are positive when faster."""
    reasons: list[str] = []
    if ab.get("parity") is not True:
        return {"verdict": "DISCARD", "reasons": ["parity failure: " + "; ".join(ab.get("errors", ["not exact"]))], "primary": None, "others": {}}
    if problem := incomplete(ab, min_pairs):
        return {"verdict": "INCONCLUSIVE", "reasons": ["A/B: " + problem], "primary": None, "others": {}}
    pairs = ab["clean_pairs"]
    metrics = ab.get("metrics")
    if not isinstance(metrics, dict) or metric not in metrics:
        return {"verdict": "INCONCLUSIVE", "reasons": [f"missing metric {metric}"], "primary": None, "others": {}}
    # Both metrics and every number the rule reads must be present and finite: a missing guard
    # metric or a NaN would otherwise fall through every comparison and read as KEEP.
    needed = ("median_delta_pct", "mean_delta_pct", "pair_sd_pct", "stderr_pct", "min_delta_ms", "base_min_ms", "cand_min_ms", "cand_wins")
    for name in sorted(metrics.keys() | METRIC_LABEL.keys()):
        fields = metrics.get(name)
        required = needed if name in METRIC_LABEL else ("median_delta_pct",)
        bad = [k for k in required if not isinstance(fields, dict) or not finite(fields.get(k))]
        if bad:
            return {
                "verdict": "INCONCLUSIVE",
                "reasons": [f"report lacks finite `{name}` evidence ({', '.join(bad)})"],
                "primary": None,
                "others": {},
            }
    m = metrics[metric]
    gain_pct = -m["median_delta_pct"]
    mean_gain_pct = -m["mean_delta_pct"]
    gain_ms = -m["min_delta_ms"]
    primary = {
        "metric": metric,
        "gain_pct": round(gain_pct, 3),
        "mean_gain_pct": round(mean_gain_pct, 3),
        "gain_ms": round(gain_ms, 2),
        "stderr_pct": m["stderr_pct"],
        "pair_sd_pct": m["pair_sd_pct"],
        "wins": m["cand_wins"],
        "pairs": pairs,
        "base_min_ms": m["base_min_ms"],
        "cand_min_ms": m["cand_min_ms"],
    }
    others = {k: v["median_delta_pct"] for k, v in metrics.items() if k != metric}

    if aa is not None:
        problem = incomplete(aa, 3)
        control = aa.get("metrics")
        fields = control.get(metric) if isinstance(control, dict) else None
        delta = fields.get("median_delta_pct") if isinstance(fields, dict) else None
        if aa.get("parity") is not True:
            problem = "parity check failed"
        elif not problem and not finite(delta):
            problem = f"missing or non-finite {metric} median_delta_pct"
        if problem:
            return {"verdict": "INCONCLUSIVE", "reasons": ["A/A: " + problem], "primary": primary, "others": others}
        drift = abs(delta)
        primary["aa_drift_pct"] = round(drift, 3)
        if drift >= min_gain_pct / 2.0:
            return {
                "verdict": "INCONCLUSIVE",
                "reasons": [f"A/A control drifts {drift:.2f}%, at least half the {min_gain_pct:.2f}% gate: the harness cannot resolve this gain"],
                "primary": primary,
                "others": others,
            }

    label = METRIC_LABEL.get(metric, metric)
    if gain_pct < min_gain_pct:
        reasons.append(f"{label} median gain {gain_pct:+.2f}% is under the {min_gain_pct:.2f}% gate")
    if min_gain_ms > 0 and gain_ms < min_gain_ms:
        reasons.append(f"{label} best-of-{pairs} gain {gain_ms:+.0f} ms is under the {min_gain_ms:.0f} ms gate")
    if mean_gain_pct < min_gain_pct:
        reasons.append(f"{label} mean gain {mean_gain_pct:+.2f}% is under the {min_gain_pct:.2f}% gate (a few outlier pairs carry the median)")
    if mean_gain_pct <= 2.0 * m["stderr_pct"]:
        reasons.append(f"{label} mean gain {mean_gain_pct:+.2f}% is within twice its standard error ({m['stderr_pct']:.2f}%)")
    for other, delta in others.items():
        if delta > max_regress_pct:
            reasons.append(f"{METRIC_LABEL.get(other, other)} regresses {delta:+.2f}% (limit {max_regress_pct:.2f}%)")
    return {"verdict": "DISCARD" if reasons else "KEEP", "reasons": reasons, "primary": primary, "others": others}


def measured_line(ab: dict, decision: dict) -> str:
    p = decision["primary"]
    if p is None:
        return "Parity failed: " + "; ".join(decision["reasons"]) + "."
    label = METRIC_LABEL.get(p["metric"], p["metric"])
    txs = ab.get("expected_transactions", 298346)
    parts = [
        f"Exact (`{txs:,}/{txs:,}` in every run). {label}, {p['pairs']} interleaved core-swapped pairs on {ab.get('host', 'unknown host')}: "
        f"`{p['base_min_ms']:,.0f} → {p['cand_min_ms']:,.0f} ms` best-of-N (`{-p['gain_ms']:+,.0f} ms`), "
        f"median `{-p['gain_pct']:+.2f}%`, pair sd `{p['pair_sd_pct']:.2f}%`, candidate won {p['wins']} of {p['pairs']}."
    ]
    for other, delta in decision["others"].items():
        parts.append(f"{METRIC_LABEL.get(other, other)} median `{delta:+.2f}%`.")
    if "aa_drift_pct" in p:
        parts.append(f"A/A control drift `{p['aa_drift_pct']:.2f}%`.")
    parts.append("Gate: " + "; ".join(decision["reasons"]) + ".")
    return " ".join(parts)


def parse_log(text: str) -> tuple[list[dict], list[str]]:
    """Entries and format errors of a failed-experiments log."""
    entries: list[dict] = []
    errors: list[str] = []
    current: dict | None = None
    lines = text.splitlines()
    for lineno, line in enumerate(lines, 1):
        if line.startswith("## "):
            match = HEADING.match(line)
            if not match:
                errors.append(f"line {lineno}: heading is not `## N. Title (Who — Status, YYYY-MM-DD)`: {line}")
                current = None
                continue
            current = {"n": int(match.group(1)), "title": match.group(2), "date": match.group(4), "line": lineno, "fields": set()}
            entries.append(current)
        elif current is not None:
            field = re.match(r"^- \*\*([^*:]+?)(?: &[^*:]*)?:\*\*\s*(\S.*)?$", line)
            if field:
                nested = lineno < len(lines) and re.match(r"^\s+(-|\d+\.) \S", lines[lineno])
                if not field.group(2) and not nested:
                    errors.append(f"line {lineno}: field `{field.group(1)}` of entry {current['n']} is empty")
                current["fields"].add(field.group(1))
    for i, entry in enumerate(entries, 1):
        if entry["n"] != i:
            errors.append(f"line {entry['line']}: entry is numbered {entry['n']}, expected {i}")
        for field in REQUIRED_FIELDS:
            if field not in entry["fields"]:
                errors.append(f"line {entry['line']}: entry {entry['n']} ({entry['title']}) has no **{field}:** bullet")
    if not entries:
        errors.append("log has no entries")
    return entries, errors


def render_entry(n: int, *, title: str, who: str, date: str, location: str, hypothesis: str, measured: str, root_cause: str, lesson: str) -> str:
    return (
        f"\n---\n\n## {n}. {title} ({who} — Discarded, {date})\n\n"
        f"- **Location:** {location}\n"
        f"- **Hypothesis:** {hypothesis}\n"
        f"- **Measured Result:** {measured}\n"
        f"- **Root Cause:** {root_cause}\n"
        f"- **Lesson Learned:** {lesson}\n"
    )


def append_entry(log: Path, **fields: str) -> int | None:
    """Append one entry. Returns its number, or None when the same title and date are already logged."""
    # Hold a lock across read, number and write: two gates finishing together must not both take N.
    with open(log, "r+", encoding="utf-8") as handle:
        fcntl.flock(handle, fcntl.LOCK_EX)
        text = handle.read()
        entries, errors = parse_log(text)
        if errors:
            raise ValueError(f"{log} is malformed, fix it before appending: " + "; ".join(errors[:3]))
        for entry in entries:
            if entry["title"] == fields["title"] and entry["date"] == fields["date"]:
                return None
        n = len(entries) + 1
        handle.seek(0)
        handle.write(text.rstrip("\n") + "\n" + render_entry(n, **fields))
        handle.truncate()
    return n


def cmd_decide(args) -> int:
    ab = json.loads(Path(args.ab).read_text())
    aa = json.loads(Path(args.aa).read_text()) if args.aa else None
    decision = decide(
        ab, aa=aa, metric=args.metric, min_gain_pct=args.min_gain_pct, min_gain_ms=args.min_gain_ms,
        max_regress_pct=args.max_regress_pct, min_pairs=args.min_pairs,
    )
    verdict = decision["verdict"]
    logged = None
    if verdict == "DISCARD" and not args.no_log:
        missing = [f"--{k.replace('_', '-')}" for k in ("root_cause", "lesson") if not getattr(args, k)]
        if missing:
            print(
                f"ab-perf-gate: verdict is DISCARD ({'; '.join(decision['reasons'])}).\n"
                f"ab-perf-gate: rerun with {' and '.join(missing)} so the dead end is logged; nothing was written.",
                file=sys.stderr,
            )
            return EXIT_USAGE
        logged = append_entry(
            Path(args.log), title=args.title, who=args.who, date=args.date or datetime.date.today().isoformat(),
            location=args.location or f"`{args.ab}`", hypothesis=args.hypothesis,
            measured=measured_line(ab, decision), root_cause=args.root_cause, lesson=args.lesson,
        )
    decision["logged_entry"] = logged
    if args.json:
        print(json.dumps(decision, indent=1))
    else:
        print(f"ab-perf-gate: {verdict} — {args.title}")
        if decision["primary"]:
            p = decision["primary"]
            print(f"  {METRIC_LABEL.get(p['metric'], p['metric'])}: gain {p['gain_pct']:+.2f}% ({p['gain_ms']:+.0f} ms best-of-N), "
                  f"{p['wins']}/{p['pairs']} pairs won, pair sd {p['pair_sd_pct']:.2f}%")
        for other, delta in decision["others"].items():
            print(f"  {METRIC_LABEL.get(other, other)}: median {delta:+.2f}%")
        for reason in decision["reasons"]:
            print(f"  - {reason}")
        if logged:
            print(f"  logged as entry {logged} in {args.log}")
        elif verdict == "DISCARD" and not args.no_log:
            print(f"  already logged in {args.log} (same title and date)")
    return {"KEEP": EXIT_KEEP, "DISCARD": EXIT_DISCARD, "INCONCLUSIVE": EXIT_INCONCLUSIVE}[verdict]


def cmd_check_log(args) -> int:
    log = Path(args.log)
    if not log.is_file():
        print(f"ab-perf-gate: {log} is missing", file=sys.stderr)
        return 1
    entries, errors = parse_log(log.read_text(encoding="utf-8"))
    for error in errors:
        print(f"  [FAIL] {error}", file=sys.stderr)
    if errors:
        print(f"ab-perf-gate: {log.name} has {len(errors)} format error(s)", file=sys.stderr)
        return 1
    print(f"ab-perf-gate: {log.name} OK ({len(entries)} entries, every one has {', '.join(REQUIRED_FIELDS)})")
    return 0


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="mode", required=True)
    d = sub.add_parser("decide")
    d.add_argument("--ab", required=True, help="ab.json from `scripts/bench-pinned.sh ab`")
    d.add_argument("--aa", help="ab.json of an A/A control (same binary twice) from the same session")
    d.add_argument("--title", required=True)
    d.add_argument("--hypothesis", required=True)
    d.add_argument("--who", default="Agent")
    d.add_argument("--date", help="YYYY-MM-DD (default: today)")
    d.add_argument("--location")
    d.add_argument("--root-cause")
    d.add_argument("--lesson")
    d.add_argument("--metric", default="cold_ms", choices=sorted(METRIC_LABEL))
    d.add_argument("--min-gain-pct", type=float, default=1.0)
    d.add_argument("--min-gain-ms", type=float, default=0.0)
    d.add_argument("--max-regress-pct", type=float, default=0.5)
    d.add_argument("--min-pairs", type=int, default=5)
    d.add_argument("--log", default=str(DEFAULT_LOG))
    d.add_argument("--no-log", action="store_true", help="decide only; never write the log")
    d.add_argument("--json", action="store_true")
    c = sub.add_parser("check-log")
    c.add_argument("--log", default=str(DEFAULT_LOG))
    args = ap.parse_args(argv)
    return cmd_decide(args) if args.mode == "decide" else cmd_check_log(args)


if __name__ == "__main__":
    raise SystemExit(main())
