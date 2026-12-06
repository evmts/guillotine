#!/usr/bin/env python3
"""Tune Tier 1 offline from one or more bench/blocks/fetch.mjs bundles.

Default objective: maximize eliminated dispatches across distinct sampled bytecode
minus --handler-cost per retained variant. Each distinct bytecode contributes its static sites once. Overlapping alternatives compete at each site.
Use --replay for the repository Osaka mainnet runner, or --measure EXECUTABLE
for a chain-specific replay adapter. The executable receives
an absolute path to a Zig mask expression followed by the frozen bundle paths.
It must compile that mask, replay and verify the bundles, then print elapsed
cycles as a single positive integer. Bootstrap legacy, empty and static masks
and compare median paired replay cycles. Keep timed evaluation blocks separate.
"""
import argparse
from collections import Counter
from hashlib import sha256
from itertools import combinations
import json
import platform
from pathlib import Path
from statistics import median
import re
import subprocess
import tempfile

FORKS = "FRONTIER HOMESTEAD DAO TANGERINE_WHISTLE SPURIOUS_DRAGON BYZANTIUM CONSTANTINOPLE PETERSBURG ISTANBUL MUIR_GLACIER BERLIN LONDON ARROW_GLACIER GRAY_GLACIER MERGE PARIS SHANGHAI CANCUN PRAGUE OSAKA AMSTERDAM BOGOTA".split()
VALUE = {1: "ADD", 2: "MUL", 3: "SUB", 4: "DIV", 22: "AND", 23: "OR", 24: "XOR"}
MEMORY = {81: "MLOAD", 82: "MSTORE", 83: "MSTORE8"}
BRANCH = {16: "LT", 17: "GT", 20: "EQ", 21: "ISZERO"}


def sites(code, fork):
    ops = []
    pc = 0
    while pc < len(code):
        op = code[pc]
        size = max(0, op - 95) if op <= 127 else 0
        end = pc + 1 + size
        if end > len(code):
            break
        value = int.from_bytes(code[pc + 1:end], "big")
        ops.append((op, value))
        pc = end
    for i, ((push, value), (op, _)) in enumerate(zip(ops, ops[1:])):
        if not (96 <= push <= 127 or push == 95 and fork >= FORKS.index("SHANGHAI")):
            continue
        limbs = max(1, (value.bit_length() + 63) // 64)
        suffix = "INLINE" if limbs == 1 else f"LIMBS{limbs}"
        if op in VALUE:
            tag = f"PUSH_{VALUE[op]}_{suffix}"
            if op == 1 and i + 2 < len(ops) and ops[i + 2][0] == 128:
                yield ((tag, 1), (f"PUSH_ADD_DUP1_{suffix}", 2))
            elif op == 22 and value == 2**160 - 1:
                yield ((tag, 1), ("AND_MASK160", 1))
            else:
                yield ((tag, 1),)
        elif op in MEMORY:
            yield ((f"PUSH_{MEMORY[op]}_INLINE" if limbs == 1 else "PUSH_MEMORY_OUT_OF_BOUNDS", 1),)
        elif op in (86, 87):
            tag = ("JUMP" if op == 86 else "JUMPI") + "_TO_STATIC_LOCATION"
            if op == 87 and i and ops[i - 1][0] in BRANCH:
                yield ((tag, 1), (BRANCH[ops[i - 1][0]] + "_JUMPI", 2))
            else:
                yield ((tag, 1),)
        elif op in (27, 28) and push <= 96 and fork >= FORKS.index("CONSTANTINOPLE"):
            yield (("PUSH_SHL_INLINE" if op == 27 else "PUSH_SHR_INLINE", 1),)


def optimize(counts, cost):
    # Each component shares a prefix or a suffix. The largest has five tags.
    groups = []
    for site in counts:
        group = {tag for tag, _ in site}
        for other in groups.copy():
            if group & other:
                group.update(other)
                groups.remove(other)
        groups.append(group)
    selected = set()
    for group in groups:
        relevant = [(s, n) for s, n in counts.items() if s[0][0] in group]
        best = (0, 0)
        winner = ()
        for k in range(1, len(group) + 1):
            for mask in combinations(sorted(group), k):
                saved = sum(n * max((v for tag, v in s if tag in mask), default=0) for s, n in relevant)
                score = (saved - cost * k, -k)
                if score > best:
                    best, winner = score, mask
        selected.update(winner)
    if not selected:
        return "FusionMask.empty"
    return "FusionMask.initMany(&.{ " + ", ".join("." + t for t in sorted(selected)) + " })"


def build_option(mask):
    if mask == "FusionMask.full":
        return "all"
    return ",".join(re.findall(r"\.([A-Z][A-Z0-9_]+)", mask)) or "none"


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("bundles", type=Path, nargs="+")
    parser.add_argument("--handler-cost", type=int, default=0, help="equivalent dispatch slots per handler")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--measure", type=Path)
    mode.add_argument("--replay", action="store_true", help="rank finalists by verified warm median replay time")
    parser.add_argument("--zig", default="zig", help="compiler used for --replay")
    parser.add_argument("--repeats", type=int, default=5)
    args = parser.parse_args()
    if args.handler_cost < 0 or args.repeats < 1:
        parser.error("cost must be nonnegative and repeats positive")
    counts = Counter()
    seen = set()
    chain = None
    for path in sorted(args.bundles):
        raw = path.read_bytes()
        bundle = json.loads(raw)
        if chain is not None and chain != bundle["chain_id"]:
            parser.error("training bundles must share a chain ID")
        chain = bundle["chain_id"]
        fork = FORKS.index(bundle["hardfork"].upper())
        if args.replay and (chain != 1 or bundle["hardfork"].upper() != "OSAKA"):
            parser.error("the built-in replay runner requires Osaka mainnet bundles")
        for encoded in bundle["codes"]:
            code = bytes.fromhex(encoded.removeprefix("0x"))
            if (fork, code) not in seen:
                counts.update(sites(code, fork))
                seen.add((fork, code))
        print(f"// chain {chain}, blocks {bundle['start_block']}..{bundle['end_block']}, sha256 {sha256(raw).hexdigest()}")
    winner = optimize(counts, args.handler_cost)
    print(f"// {len(seen)} distinct (fork, code) pairs, {sum(counts.values())} candidate sites, "
          f"cost {args.handler_cost} dispatches per retained handler")
    if args.measure or args.replay:
        print(f"// target {platform.system()} {platform.machine()}, repeats {args.repeats}")
        if args.replay:
            version = subprocess.check_output([args.zig, "version"], text=True).strip()
            print(f"// Zig {version}, serial warm replay, one warmup, JIT disabled")
        else:
            digest = sha256(args.measure.read_bytes()).hexdigest()
            print(f"// replay adapter sha256 {digest}")
        # Increasing the footprint penalty explores narrower schedules, including
        # fallback to shorter rules at overlapping sites. Deduplicate finalists.
        candidates = list(dict.fromkeys([winner, "FusionMask.full", "FusionMask.empty",
                                         *(optimize(counts, cost) for cost in (1, 16, 256))]))
        samples = {mask: [] for mask in candidates}
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "mask.zig"
            binaries = {}
            if args.replay:
                for index, mask in enumerate(candidates):
                    prefix = Path(directory) / str(index)
                    names = build_option(mask)
                    subprocess.run([args.zig, "build", "bench-blocks-build", "-Doptimize=ReleaseFast",
                                    "--prefix", prefix, "-Devm-fusion-mask=" + names], check=True)
                    binaries[mask] = prefix / "bin" / "guillotine-bench-blocks"
            for i in range(args.repeats):
                for mask in candidates[i % len(candidates):] + candidates[:i % len(candidates)]:
                    path.write_text(mask + "\n")
                    if args.replay:
                        elapsed = 0
                        for bundle_path in sorted(args.bundles):
                            report = Path(directory) / "result.json"
                            subprocess.run([binaries[mask], "--bundle", bundle_path, "--iterations", "1",
                                            "--threads", "1", "--warmup", "1", "--json", report],
                                           check=True, stdout=subprocess.DEVNULL)
                            result = json.loads(report.read_text())
                            if result["exact_matches"] != result["transactions"]:
                                parser.error("receipt mismatch in replay")
                            elapsed += round(result["warm_median_ms"] * 1_000_000)
                    else:
                        elapsed = int(subprocess.check_output([args.measure.resolve(), path, *sorted(args.bundles)], text=True))
                    if elapsed <= 0:
                        parser.error("replay measurement must be positive")
                    samples[mask].append(elapsed)
        for mask, cycles in samples.items():
            print(f"// {mask} {'ns' if args.replay else 'cycles'} {cycles}")
        winner = min(candidates, key=lambda m: median(samples[m]))
    print("// -Devm-fusion-mask=" + build_option(winner))
    print(winner)


if __name__ == "__main__":
    main()
