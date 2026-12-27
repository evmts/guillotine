"""Validate paired guillotine-gpu-mev JSONL and emit one CSV row per scenario and pair."""
import argparse
import csv
import json
import statistics
import sys
from pathlib import Path


def require(ok, message):
    if not ok:
        raise ValueError(message)


def validate(records):
    """Return the hardware, settings and checked results that must match across runs."""
    require([r["scenario"] for r in records] == ["dislocated", "balanced"], "missing scenario")
    config = records[0]["config"]
    signature = []
    for r in records:
        scenario = r["scenario"]
        n = config["markets"] * config["sizes"] * 2
        require(r["verified"] is True, "unverified search")
        require(r["config"] == config and r["candidates"] == n > 0, "grid changed")
        require(len(r["samples"]) == config["rounds"] > 0, "missing snapshots")
        host = {k: v for k, v in r["host"].items() if k not in ("revision", "date")}
        signature.append((config, r["fork"], host, scenario))
        for i, s in enumerate(r["samples"]):
            require(int(s["seed"]) == config["seed"] + i, "wrong seed")
            require(s["reused_input"] is (config["reuse_input"] and i > 0), "wrong reuse")
            require(s["compiled"] + s["interpreted"] == n, "missing candidates")
            require(min(s["gpu_ns"], s["device_ns"], s["serial_ns"]) > 0, "missing times")
            phases = ("encode_ns", "execute_ns", "decode_ns", "rank_ns")
            require(sum(s[k] for k in phases) == s["gpu_ns"], "unaccounted search time")
            require(0 <= s["profitable"] <= n, "bad profitable count")
            require((s["winner"] is None) == (s["profitable"] == 0), "inconsistent winner")
            require(scenario != "balanced" or s["winner"] is None, "balanced winner")
            signature.append((s["seed"], s["compiled"], s["interpreted"],
                              s["winner"], s["profitable"]))
    return signature


def compare(pairs):
    expected = None
    for i, pair in enumerate(pairs, 1):
        for run in pair:
            actual = validate(run)
            if expected is None:
                expected = actual
            require(actual == expected, f"pair {i} changed hardware, settings or results")
        for base, new in zip(*pair):
            row = dict(pair=i, scenario=base["scenario"], candidates=base["candidates"],
                       reuse=int(base["config"]["reuse_input"]), rounds=len(base["samples"]))
            for label, record in (("base_", base), ("new_", new)):
                samples = record["samples"]
                row[label + "busy"] = int(record["busy"])
                row[label + "total_ns"] = sum(s["gpu_ns"] for s in samples)
                for k in ("gpu_ns", "submit_thread_ns", "device_ns", "encode_ns", "execute_ns",
                          "decode_ns", "rank_ns", "serial_ns"):
                    row[label + k] = statistics.median(s[k] for s in samples)
            yield row


def read(path):
    return [json.loads(line) for line in path.read_text().splitlines() if line.strip()]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("paths", type=Path, nargs="+", help="base1 new1 base2 new2 ...")
    paths = parser.parse_args().paths
    if len(paths) % 2:
        parser.error("expected pairs of baseline and candidate files")
    try:
        rows = list(compare((read(a), read(b)) for a, b in zip(paths[::2], paths[1::2])))
    except (OSError, ValueError, KeyError, TypeError) as exc:
        parser.error(str(exc))
    writer = csv.DictWriter(sys.stdout, fieldnames=list(rows[0]), lineterminator="\n")
    writer.writeheader()
    writer.writerows(rows)


if __name__ == "__main__":
    main()
