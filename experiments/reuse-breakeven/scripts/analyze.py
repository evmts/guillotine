#!/usr/bin/env python3
"""Turn session samples into flips, break-even counts and a go/kill verdict.

    analyze.py --sessions DIR --check check.jsonl --revm revm.jsonl --out results.json

The rules below were fixed before the first measured session (README.md).
"""
import argparse, json, math, pathlib, statistics as st

COUNTS = [2**i for i in range(11)]
CONTRACTS, SESSIONS = 100, 5
GAP = 0.15  # the slower engine takes at least 15% longer
MIN_FLIPS, MAX_NOISE, MAX_FAILED = 20, 0.05, 0.10


def load(folder: pathlib.Path):
    """[{(contract, engine, n): [ns]}] per session, and contracts with a bad sample."""
    sessions, bad = [], {}
    for path in sorted(folder.glob("session-*.jsonl")):
        cells = {}
        for line in path.read_text().splitlines():
            r = json.loads(line)
            cells.setdefault((r["c"], r["e"], r["n"]), []).append(r["ns"])
            if not r["ok"]:
                bad[r["c"]] = "output changed between calls or engines"
            elif r["e"] == "jit" and (r["int"] or not r["nat"]):
                bad[r["c"]] = "jit session interpreted deployed code"
        sessions.append(cells)
    return sessions, bad


def output_failures(check, revm):
    """Contracts whose two engines disagree with each other or with revm."""
    truth = {r["workload"]: r for r in revm}
    failed = {}
    for r in check:
        want = truth.get(r["name"])
        if want is None or want.get("status") != "ok":
            failed[r["name"]] = "revm did not succeed"
        elif not r["success"] or not r["stable"]:
            failed[r["name"]] = f"{r['engine']} failed or was not repeatable"
        elif r["output"] != want["output_hex"]:
            failed[r["name"]] = f"{r['engine']} output differs from revm"
        elif r["gas"] != want["gas_used"]:
            failed[r["name"]] = f"{r['engine']} gas differs from revm"
        elif r["engine"] == "jit" and (r["interpreted"] or not r["native"]):
            failed[r["name"]] = "jit fell back to the interpreter"
    return failed


def crossover(ratios):
    """Reuse count where interp/jit first stays >= 1, log-log interpolated."""
    last = None
    for i, r in enumerate(ratios):
        if r < 1:
            last = i
    if last is None:
        return 1.0
    if last == len(ratios) - 1:
        return None
    lo, hi = math.log2(ratios[last]), math.log2(ratios[last + 1])
    return 2 ** (last + (-lo / (hi - lo) if hi > lo else 1.0))


def flips(ratios):
    """interp wins by GAP at some n and jit wins by GAP at a larger n."""
    early = [i for i, r in enumerate(ratios) if r <= 1 / (1 + GAP)]
    late = [i for i, r in enumerate(ratios) if r >= 1 + GAP]
    return bool(early and late and early[0] < late[-1])


def quantile(values, q):
    ordered = sorted(values)
    return ordered[min(len(ordered) - 1, max(0, math.ceil(q * len(ordered)) - 1))]


def cv(values):
    return st.stdev(values) / st.mean(values) if len(values) > 1 else None


def analyze(sessions, failures, names, statistic=st.median):
    per_session = [{k: statistic(v) for k, v in s.items()} for s in sessions]
    keys = [(c, e, n) for c in names for e in ("interp", "jit") for n in COUNTS]
    missing = [k for k in keys if any(k not in s for s in per_session)]
    if missing:
        raise SystemExit(f"{len(missing)} cells lack a session, first {missing[0]}")
    if len(sessions) < 2:
        raise SystemExit("rerun noise needs at least two sessions")
    noise = {k: cv([s[k] for s in per_session]) for k in keys}
    contracts, ratio_noise = [], []
    for c in names:
        by_session = [[s[c, "interp", n] / s[c, "jit", n] for n in COUNTS] for s in per_session]
        ratios = [st.median(r[i] for r in by_session) for i in range(len(COUNTS))]
        ratio_noise += [cv([r[i] for r in by_session]) for i in range(len(COUNTS))]
        points = [crossover(r) for r in by_session]
        valid = c not in failures
        contracts.append({
            "name": c, "valid": valid, "failure": failures.get(c),
            "flip": valid and flips(ratios),
            "flip_in_every_session": valid and all(flips(r) for r in by_session),
            "break_even": crossover(ratios),
            "break_even_range": None if None in points else [min(points), max(points)],
            "interp_ns_1": st.median(s[c, "interp", 1] for s in per_session),
            "jit_ns_1": st.median(s[c, "jit", 1] for s in per_session),
            "interp_ns_1024": st.median(s[c, "interp", 1024] for s in per_session),
            "jit_ns_1024": st.median(s[c, "jit", 1024] for s in per_session),
            "interp_over_jit": [round(r, 4) for r in ratios],
        })
    crossed = [c["break_even"] for c in contracts if c["valid"] and c["break_even"] is not None]
    summary = {
        "contracts": len(names), "sessions": len(sessions),
        "samples": sum(len(v) for s in sessions for v in s.values()),
        "failed_contracts": len([c for c in contracts if not c["valid"]]),
        "noise_median_cv": st.median(noise.values()),
        "noise_p90_cv": quantile(noise.values(), 0.9),
        "noise_max_cv": max(noise.values()),
        "noise_rms_cv": math.sqrt(st.mean(v * v for v in noise.values())),
        "noise_cells_over_limit": sum(v > MAX_NOISE for v in noise.values()) / len(noise),
        "noise_median_cv_by_reuse": {n: st.median(v for k, v in noise.items() if k[2] == n) for n in COUNTS},
        "ratio_noise_median_cv": st.median(ratio_noise),
        "flips": sum(c["flip"] for c in contracts),
        "flips_in_every_session": sum(c["flip_in_every_session"] for c in contracts),
        "jit_faster_at_1": sum(c["valid"] and c["interp_over_jit"][0] >= 1 for c in contracts),
        "jit_ahead_at_1024": sum(c["valid"] and c["interp_over_jit"][-1] >= 1 for c in contracts),
        "never_pays_by_1024": sum(c["valid"] and c["break_even"] is None for c in contracts),
        "break_even_quantiles": {q: quantile(crossed, q) for q in (0.1, 0.25, 0.5, 0.75, 0.9)} if crossed else {},
        "paid_back_by": {n: sum(x <= n for x in crossed) for n in COUNTS},
    }
    return {"verdict": verdict(summary), "summary": summary, "contracts": contracts}


def verdict(s):
    complete = s["contracts"] == CONTRACTS and s["sessions"] == SESSIONS
    if not complete:
        return {"decision": "INCOMPLETE", "reasons": [f"need {CONTRACTS} contracts in {SESSIONS} sessions"]}
    reasons = []
    if s["noise_median_cv"] > MAX_NOISE:
        reasons.append(f"rerun noise {s['noise_median_cv']:.1%} exceeds {MAX_NOISE:.0%}")
    if s["failed_contracts"] > MAX_FAILED * s["contracts"]:
        reasons.append(f"{s['failed_contracts']} contracts fail the output check")
    if reasons:
        return {"decision": "KILL", "reasons": reasons}
    count = s["flips_in_every_session"]
    return {"decision": "GO" if count >= MIN_FLIPS else "NO_GO",
            "reasons": [f"{count} contracts flip with at least {GAP:.0%} on both sides in every session, need {MIN_FLIPS}"]}


def rows(path):
    return [json.loads(line) for line in path.read_text().splitlines()]


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    for flag in ("sessions", "check", "revm", "out"):
        parser.add_argument("--" + flag, type=pathlib.Path, required=True)
    args = parser.parse_args()
    sessions, bad = load(args.sessions)
    if not sessions:
        raise SystemExit("no session files")
    check = rows(args.check)
    failures = {**bad, **output_failures(check, rows(args.revm))}
    names = list(dict.fromkeys(r["name"] for r in check))
    result = analyze(sessions, failures, names)
    # Not part of the decision: the fastest round of each cell sheds host slowdowns.
    fastest = analyze(sessions, failures, names, min)["summary"]
    result["exploratory_fastest_round"] = {k: fastest[k] for k in (
        "noise_median_cv", "ratio_noise_median_cv", "flips", "flips_in_every_session", "jit_ahead_at_1024",
        "never_pays_by_1024", "break_even_quantiles")}
    args.out.write_text(json.dumps(result, indent=1) + "\n")
    print(json.dumps({"verdict": result["verdict"], "summary": result["summary"],
                      "exploratory_fastest_round": result["exploratory_fastest_round"]}, indent=1))


if __name__ == "__main__":
    main()
