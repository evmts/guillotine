"""Synthetic report replay and benchmark; never builds or runs a subject."""
from dataclasses import asdict, replace
import json
from statistics import median
from time import perf_counter_ns

from audit import BASE, MANIFEST, Case, Receipt, index, reduce_json, scan


def demo():
    harness = Case(BASE, MANIFEST + "#bn254_bls_ffi", "x86_64-unknown-linux-gnu",
                   "demo", "fixtures-demo")
    wasm = Case(BASE, "lib/voltaire/Cargo.toml#crypto_wrappers", "wasm32-unknown-unknown",
                "release-portable", "fixtures-demo")
    parent = replace(harness, entrypoint="lib/ark/Cargo.toml#bn254_wrapper")
    doc = {
        "cases": [asdict(c) for c in (parent, harness, wasm)],
        "receipts": [asdict(Receipt(parent, "pass", "pass")),
                     asdict(Receipt(harness, "pass", "unrecorded"))],
    }
    result = reduce_json(doc)
    assert result == ["FIXTURE_PASS_REPORTED", "BUILT_ONLY", "UNRECORDED"], result
    print(json.dumps({"synthetic": True, "cases": ["parent", "harness", "wasm"],
                      "reported_statuses": result}))


def benchmark(label, n_cases, n_rows, repeats=7):
    cases = [Case("a" * 40, "demo/manifest#app", "wasm32-demo", "release",
                  "published-suite-" + str(i)) for i in range(n_cases)]
    expected = []
    rows = []
    for i, case in enumerate(cases):
        kind = i % 5
        if kind == 0:
            rows.append(Receipt(case, "pass", "pass"))
            expected.append("FIXTURE_PASS_REPORTED")
        elif kind == 1:
            rows.append(Receipt(case, "pass", "unrecorded"))
            expected.append("BUILT_ONLY")
        elif kind == 2:
            rows.append(Receipt(case, "pass", "fail"))
            expected.append("FIXTURE_FAILED_REPORTED")
        elif kind == 3:
            rows.extend((Receipt(case, "pass", "pass"), Receipt(case, "pass", "fail")))
            expected.append("CONFLICT")
        else:
            expected.append("UNRECORDED")
    # Mostly plausible but stale reports (same suite and subject, wrong revision).
    noise = [Receipt(replace(cases[i % n_cases], revision=f"{i+1:040x}"),
                     "pass", "pass") for i in range(n_rows - len(rows))]
    rows = noise + rows
    timings = {"scan": [], "index": []}
    for rep in range(repeats):
        order = (scan, index) if rep % 2 == 0 else (index, scan)
        for fn in order:
            start = perf_counter_ns()
            actual = fn(cases, rows)
            elapsed = perf_counter_ns() - start
            assert actual == expected, (label, fn.__name__)
            timings[fn.__name__].append(elapsed / 1e6)
    print(json.dumps({"synthetic": True, "condition": label, "cases": n_cases,
                      "reports": len(rows), "samples_per_method": repeats,
                      "median_ms": {k: round(median(v), 3) for k, v in timings.items()}}))


if __name__ == "__main__":
    demo()
    benchmark("batch", 32, 4096)
    benchmark("stale_archive", 128, 65536)
