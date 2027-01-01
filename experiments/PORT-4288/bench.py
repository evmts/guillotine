"""Warm-cache launch-to-render benchmark; all modes get the same file and windows."""
import json
import math
import platform
import statistics
import tempfile
from pathlib import Path
from time import perf_counter_ns

from snapshot import MODES, WORD, ZIG_INPUT_CAP, fixture, render, sample, snapshot

REPS = 21


def run(path, mode, windows):
    start = perf_counter_ns()
    with snapshot(path, mode) as snap:
        result = render(snap, windows)
        read = snap.bytes_read
    return (perf_counter_ns()-start)/1e6, read, result


def bench(root, label, n, windows):
    path = root / label
    fixture(path, n)
    size = path.stat().st_size
    modes = MODES if size <= ZIG_INPUT_CAP else MODES[1:]
    if "model" not in modes:
        try:
            with snapshot(path, "model"):
                raise AssertionError("model limit was not applied")
        except ValueError as exc:
            if str(exc) != "snapshot file kind or size out of range":
                raise
        print(f"{label} model rejected: {size} bytes vs {ZIG_INPUT_CAP} limit")
    oracle = {
        "total": n,
        "pages": [
            {"start": first, "balances": [str(sample(i)) for i in range(first, first+count)]}
            for first, count in windows
        ],
    }
    runs = {mode: [] for mode in modes}
    for i in range(-len(modes), REPS):  # untimed warm-up rounds, then rotate order
        for j in range(len(modes)):
            mode = modes[(i+j) % len(modes)]
            ms, read, out = run(path, mode, windows)
            assert json.loads(out) == oracle
            assert read == (64 + WORD*sum(k for _, k in windows) if mode == "paged" else size)
            if i >= 0:
                runs[mode].append(ms)
    for mode, times in runs.items():
        read = 64 + WORD*sum(k for _, k in windows) if mode == "paged" else size
        print(f"{label} {size} {mode} {statistics.median(times):.3f} "
              f"{sorted(times)[math.ceil(.95*len(times))-1]:.3f} {read}")


if __name__ == "__main__":
    print(f"{platform.machine()} Python {platform.python_version()}, n={REPS}, warm filesystem cache")
    print("case file_B mode p50_ms p95_ms userspace_read_B")
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        for label, n in (("viewport", 131072), ("large", 1048576)):
            bench(root, label, n, [(0, 24), (n//2-11, 24), (n-24, 24)])
        bench(root, "dense", 4096, [(i, 64) for i in range(0, 4096, 64)])
        bench(root, "tiny", 3, [(0, 3)])
