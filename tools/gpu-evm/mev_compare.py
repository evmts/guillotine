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


STRATEGY = ("gpu_reduce", "fuse_reduce", "compact_lanes")


def unsigned(value, bits, name):
    """Zig quotes integers outside JSON's portable range. Never coerce floats or flags."""
    if isinstance(value, str):
        require(value.isascii() and value.isdecimal() and len(value) <= len(str(1 << bits)),
                f"invalid {name}")
        value = int(value)
    require(type(value) is int and 0 <= value < 1 << bits, f"invalid {name}")
    return value


def validate_grid(cfg):
    require(isinstance(cfg, dict), "invalid configuration")
    for key, low, high in (("markets", 1, 1024), ("sizes", 1, 512), ("rounds", 1, 100),
                           ("warmup", 0, 20), ("gas_gwei", 0, 10000)):
        value = cfg.get(key, 0)
        require(type(value) is int and low <= value <= high, f"invalid {key}")
    for k in STRATEGY + ("reuse_input", "blocking_wait", "profile"):
        require(type(cfg.get(k, False)) is bool, f"invalid {k}")
    require(cfg["markets"] * cfg["sizes"] * 2 <= 65536, "oversized grid")
    unsigned(cfg["seed"], 64, "seed")


def validate_winner(winner, cfg):
    require(isinstance(winner, dict), "invalid winner")
    market = winner.get("market")
    require(type(market) is int and 0 <= market < cfg["markets"], "invalid market")
    require(winner.get("direction") in ("A-B", "B-A"), "invalid direction")
    amount, output, gas, net = (unsigned(winner.get(k), 256, k)
                                for k in ("input_wei", "output_wei", "gas_wei", "net_wei"))
    size, remainder = divmod(amount, 10**18 // 4)
    require(remainder == 0 and 1 <= size <= cfg["sizes"], "input outside quote grid")
    require(net > 0 and output == amount + gas + net, "wrong net profit")
    price = cfg["gas_gwei"] * 10**9
    if price:
        units, remainder = divmod(gas, price)
        require(remainder == 0 and 21_000 <= units <= 100_000, "invalid gas cost")
    else:
        require(gas == 0, "gas cost at zero price")


def validate_counters(sample):
    require(isinstance(sample, dict), "invalid sample")
    for key, value in sample.items():
        if key.endswith("_ns"):
            require(type(value) is int and 0 <= value < 1 << 64, f"invalid {key}")
    for k in ("compiled", "interpreted", "profitable", "reduction_groups",
              "parts", "rounds", "launches"):
        value = sample.get(k, 0)
        require(type(value) is int and value >= 0, f"invalid {k}")


def strategy(records):
    cfg = records[0]["config"]
    return (tuple(cfg.get(k, False) for k in STRATEGY),
            tuple(r.get("reduction_mode", "cpu") for r in records))


def validate_reduction(record, n):
    cfg = record["config"]
    requested = cfg.get("gpu_reduce", False)
    attach = cfg.get("fuse_reduce", False)
    require(not attach or requested, "fusion without reduction")
    samples = record["samples"]
    mode = record.get("reduction_mode", "cpu")
    reduced = requested and mode != "cpu_unsupported_group"
    fused = appended = 0
    for s in samples:
        used = s.get("reduction_fused", False)
        encoded = s.get("reduction_appended", False)
        require(isinstance(used, bool) and isinstance(encoded, bool), "bad reduction markers")
        require(not encoded or (reduced and attach), "unexpected append")
        if used:
            require(encoded and s["launches"] == s["parts"] == s["rounds"] == 1,
                    "fused a partial, retried or unattached launch")
        fused += used
        appended += encoded
        if reduced:
            require(s["reduction_groups"] == (n + 255) // 256, "missing summaries")
            require(s["reduction_ns"] > 0 and s["reduced_search_ns"] ==
                    s["encode_ns"] + s["execute_ns"] + s["reduction_ns"], "bad reduction time")
            device = s["reduction_device_ns"]
            require(device == 0 if used else device > 0, "bad reduction device time")
        else:
            require(all(s.get(k, 0) == 0 for k in ("reduction_ns", "reduced_search_ns",
                    "reduction_device_ns", "reduction_groups")), "unexpected reduction")
    require(record.get("fused_samples", 0) == fused and
            record.get("appended_samples", 0) == appended, "bad reduction counts")
    if not requested:
        expected = "cpu"
    elif not reduced:
        expected = "cpu_unsupported_group"
    elif not attach:
        expected = "standalone"
    else:
        expected = "fused" if fused == len(samples) else "mixed" if fused else "standalone_fallback"
    require(mode == expected, "wrong reduction mode")


def validate(records):
    """Return the hardware, settings and checked results that must match across runs."""
    require([r["scenario"] for r in records] == ["dislocated", "balanced"], "missing scenario")
    config = records[0]["config"]
    for r in records:
        validate_grid(r["config"])
        require(isinstance(r["samples"], list), "invalid snapshots")
        for sample in r["samples"]:
            validate_counters(sample)
    seed = int(config["seed"])
    profile = config.get("profile", False)
    require(not (profile and config.get("fuse_reduce")), "profiling disables fusion")
    signature = []
    timed = any("gpu_state_load_ns" in r or any("state_load_ns" in s for s in r["samples"])
                for r in records)
    for r in records:
        scenario = r["scenario"]
        n = config["markets"] * config["sizes"] * 2
        require(r["verified"] is True, "unverified search")
        require(type(r["busy"]) is bool and type(r["candidates"]) is int, "invalid metadata")
        for k in ("appended_samples", "fused_samples"):
            require(type(r.get(k, 0)) is int, f"invalid {k}")
        require(r["config"] == config and r["candidates"] == n > 0, "grid changed")
        require(len(r["samples"]) == config["rounds"] > 0, "missing snapshots")
        require(isinstance(r["host"], dict), "invalid host")
        host = {k: v for k, v in r["host"].items() if k not in ("revision", "date")}
        if timed:
            require(all(type(s.get("state_load_ns")) is int and s["state_load_ns"] >= 0
                        for s in r["samples"]), "invalid or missing snapshot time")
        validate_reduction(r, n)
        workload = {k: v for k, v in config.items() if k not in STRATEGY}
        # An old binary without this option always used a single command.
        workload.setdefault("profile", False)
        signature.append((workload, r["fork"], host, scenario))
        for i, s in enumerate(r["samples"]):
            require(unsigned(s["seed"], 64, "sample seed") == (seed + i) % 2**64, "wrong seed")
            require(s["reused_input"] is (config["reuse_input"] and i > 0), "wrong reuse")
            require(s["compiled"] + s["interpreted"] == n, "missing candidates")
            require(min(s["gpu_ns"], s["device_ns"], s["serial_ns"]) > 0, "missing times")
            execution = s.get("device_exec_ns", 0)
            settlement = s.get("device_settle_ns", 0)
            if profile:
                require(min(execution, settlement) > 0 and
                        execution + settlement == s["device_ns"], "bad device split")
            else:
                require(execution == settlement == 0, "unexpected device split")
            phases = ("encode_ns", "execute_ns", "decode_ns", "rank_ns")
            require(sum(s[k] for k in phases) + s.get("reduction_ns", 0) == s["gpu_ns"],
                    "unaccounted search time")
            require(0 <= s["profitable"] <= n, "bad profitable count")
            require((s["winner"] is None) == (s["profitable"] == 0), "inconsistent winner")
            require(scenario != "balanced" or s["winner"] is None, "balanced winner")
            if scenario == "dislocated" and config.get("gas_gwei") == 0:
                require(s["winner"] is not None, "missing profit at zero gas price")
            if s["winner"] is not None:
                validate_winner(s["winner"], config)
            signature.append((s["seed"], s["compiled"], s["interpreted"],
                              s["winner"], s["profitable"]))
    return signature


def compare(pairs, allow_strategy_change=False):
    expected = strategies = None
    for i, pair in enumerate(pairs, 1):
        for run in pair:
            actual = validate(run)
            if expected is None:
                expected = actual
            require(actual == expected, f"pair {i} changed hardware, settings or results")
        current = tuple(map(strategy, pair))
        if strategies is None:
            strategies = current
        require(current == strategies, "strategy drift across pairs")
        require(allow_strategy_change or current[0] == current[1], "strategy changed")
        for base, new in zip(*pair):
            row = dict(pair=i, scenario=base["scenario"], candidates=base["candidates"],
                       reuse=int(base["config"]["reuse_input"]), rounds=len(base["samples"]))
            for label, record in (("base_", base), ("new_", new)):
                samples = record["samples"]
                row[label + "busy"] = int(record["busy"])
                row[label + "mode"] = record.get("reduction_mode", "cpu")
                row[label + "compact"] = int(record["config"].get("compact_lanes", False))
                profile = record["config"].get("profile", False)
                row[label + "profile"] = int(profile)
                for k in ("device_exec_ns", "device_settle_ns"):
                    row[label + k] = statistics.median(s[k] for s in samples) if profile else None
                search = [s.get("reduced_search_ns") or s["gpu_ns"] for s in samples]
                row[label + "search_ns"] = statistics.median(search)
                row[label + "search_total_ns"] = sum(search)
                loads = [s.get("state_load_ns") for s in samples]
                full = [s["gpu_ns"] for s in samples]
                row[label + "total_ns"] = sum(full)
                timed = loads[0] is not None
                row[label + "state_load_ns"] = statistics.median(loads) if timed else None
                for name, times in (("loaded_search", search), ("loaded_full", full)):
                    # Pair within a snapshot before taking the median. Totals
                    # include the first encode even when later rounds reuse it.
                    wall = [a + b for a, b in zip(loads, times)] if timed else []
                    row[label + name + "_ns"] = statistics.median(wall) if timed else None
                    row[label + name + "_total_ns"] = sum(wall) if timed else None
                for k in ("gpu_ns", "submit_thread_ns", "device_ns", "encode_ns", "execute_ns",
                          "decode_ns", "rank_ns", "serial_ns"):
                    row[label + k] = statistics.median(s[k] for s in samples)
            yield row


def read(path):
    return [json.loads(line) for line in path.read_text().splitlines() if line.strip()]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("paths", type=Path, nargs="+", help="base1 new1 base2 new2 ...")
    parser.add_argument("--allow-strategy-change", action="store_true",
                        help="permit a fixed A/B difference in reduction and compact lanes only")
    args = parser.parse_args()
    paths = args.paths
    if len(paths) % 2:
        parser.error("expected pairs of baseline and candidate files")
    try:
        rows = list(compare(((read(a), read(b)) for a, b in zip(paths[::2], paths[1::2])),
                            allow_strategy_change=args.allow_strategy_change))
    except (OSError, ValueError, KeyError, TypeError) as exc:
        parser.error(str(exc))
    writer = csv.DictWriter(sys.stdout, fieldnames=list(rows[0]), lineterminator="\n")
    writer.writeheader()
    writer.writerows(rows)


if __name__ == "__main__":
    main()
