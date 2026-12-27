"""Compare CPU, standalone and fused ranking on real Metal across deterministic grids."""
import argparse
import json
from pathlib import Path
from random import Random
import subprocess

from mev_compare import compare, require, validate


def grids(seed, extra):
    # markets, sizes, gas price, seed, warmup, reuse, blocking
    yield from (
        (1, 1, 0, 2**64 - 1, 0, 0, 0),
        (1, 15, 10000, 0, 1, 1, 1),
        (1, 16, 0, 1, 1, 1, 0),
        (1, 17, 20, 901, 0, 1, 0),
        (1, 127, 20, 321, 1, 0, 1),
        (1, 128, 0, 901, 1, 1, 1),
        (1, 129, 10000, 2**63, 1, 1, 1),
        (1, 512, 20, 2**64 - 2, 0, 1, 0),
        (513, 16, 20, 77, 1, 1, 1),
        (1024, 32, 0, 2784, 1, 1, 1),
    )
    rng = Random(seed)
    for _ in range(extra):
        sizes = rng.randint(1, 512)
        markets = rng.randint(1, min(1024, 32768 // sizes))
        yield (markets, sizes, rng.choice((0, 1, 20, rng.randint(2, 10000))),
               rng.getrandbits(64), rng.randrange(2), rng.randrange(2), rng.randrange(2))


def exercise(binary, grid):
    markets, sizes, gas, seed, warm, reuse, block = grid
    count = 2 * markets * sizes
    runs = []
    for mode, reduce, fuse, compact in (("cpu", 0, 0, 0), ("standalone", 1, 0, 0),
                                        ("fused", 1, 1, 1)):
        cfg = dict(markets=markets, sizes=sizes, gas_gwei=gas, seed=seed, rounds=3,
                   warmup=warm, reuse_input=reuse, blocking_wait=block, gpu_reduce=reduce,
                   fuse_reduce=fuse, compact_lanes=compact)
        args = [str(binary)]
        for key, value in cfg.items():
            args.extend(["--" + key.replace("_", "-"), str(value)])
        result = subprocess.run(args, check=True, stdout=subprocess.PIPE,
                                text=True, timeout=600)
        records = [json.loads(line) for line in result.stdout.splitlines() if line.strip()]
        validate(records)
        for record in records:
            actual = dict(record["config"])
            actual["seed"] = int(actual["seed"])
            actual.setdefault("profile", False)
            require(actual == dict(cfg, profile=False), "wrong configuration")
            require(record["reduction_mode"] == mode, "requested path did not run")
            if compact:
                lanes = min(16384, (count + 31) // 32 * 32)
                require(record["first_class"]["lanes"] == lanes, "unexpected lane count")
        runs.append(records)
    for run in runs[1:]:
        list(compare([(runs[0], run)], allow_strategy_change=True))
    return count * 2 * 3 * len(runs)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("--seed", type=int, default=901259)
    parser.add_argument("--extra", type=int, default=0, help="additional random grids")
    args = parser.parse_args()
    if args.extra < 0:
        parser.error("--extra must be nonnegative")
    total = 0
    for i, grid in enumerate(grids(args.seed, args.extra), 1):
        print(f"grid {i} {grid}", flush=True)
        total += exercise(args.binary.resolve(), grid)
    print(f"PASS {i} grids, {total} measured candidates across all three paths")


if __name__ == "__main__":
    main()
