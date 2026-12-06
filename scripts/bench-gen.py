#!/usr/bin/env python3
"""Deterministic seeded procedural/random EVM workload & microarch benchmark generator.

Eliminates benchmark overfitting by letting agents generate fresh, reproducible,
valid EVM bytecode workloads targeting specific microarchitectural stress regimes:

  - chaotic-jumpi        : 50/50 high-entropy JUMPI diamond chain (conditional branch predictor)
  - polymorphic-dispatch : pseudo-random multi-opcode stream (indirect BTB + I-cache pressure)
  - cache-thrash-memory  : large strided/random MSTORE/MLOAD sweep (L1d/L2/L3 cache pressure)
  - zipf-storage         : hot/cold Zipfian vs Uniform SSTORE/SLOAD pressure
  - icache-bloat-blocks  : many distinct JUMPDEST basic blocks (I-cache & schedule size)
  - crypto-mix           : randomized KECCAK256 / MULMOD / ADDMOD / SIGNEXTEND stream

Every generated workload is valid self-contained runtime bytecode returning a 32-byte
deterministic checksum word (so it can be differentially verified AND benchmarked!).

Usage:
  python3 scripts/bench-gen.py --seed 42 --count 12 --out bench/generated/seed-42.json
  python3 scripts/bench-gen.py --seed 42 --family chaotic-jumpi --steps 256 --emit-hex
"""

from __future__ import annotations

import argparse
import hashlib
import json
import random
import sys
from pathlib import Path
from typing import Any

FAMILIES = (
    "chaotic-jumpi",
    "polymorphic-dispatch",
    "cache-thrash-memory",
    "zipf-storage",
    "icache-bloat-blocks",
    "crypto-mix",
)

RETURN_TOP_32 = bytes([0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3])


def _push_u16(val: int) -> bytes:
    return bytes([0x61, (val >> 8) & 0xFF, val & 0xFF])


def gen_chaotic_jumpi(rng: random.Random, steps: int) -> dict[str, Any]:
    code = bytearray([0x60, 0x01])  # initial accumulator
    taken_count = 0
    for _ in range(steps):
        take = rng.randint(0, 1)
        taken_count += take
        taken_pc = len(code) + 2 + 3 + 1 + 2 + 1 + 3 + 1
        join_pc = taken_pc + 1 + 2 + 1
        c1 = rng.randint(1, 250)
        c2 = rng.randint(1, 250)
        code.extend([0x60, take])
        code.extend(_push_u16(taken_pc))
        code.append(0x57)  # JUMPI
        code.extend([0x60, c1, 0x01])  # ADD
        code.extend(_push_u16(join_pc))
        code.append(0x56)  # JUMP
        code.append(0x5B)  # JUMPDEST taken
        code.extend([0x60, c2, 0x01])  # ADD
        code.append(0x5B)  # JUMPDEST join
    code.extend(RETURN_TOP_32)
    return {
        "family": "chaotic-jumpi",
        "steps": steps,
        "taken_ratio": round(taken_count / max(steps, 1), 4),
        "stress_target": "conditional_branch_predictor",
        "bytecode": "0x" + code.hex(),
        "bytecode_bytes": len(code),
    }


def gen_polymorphic_dispatch(rng: random.Random, steps: int) -> dict[str, Any]:
    # Stack-neutral binary ops preceded by DUP2 keep stack depth invariant at 2.
    bin_ops = (0x01, 0x02, 0x03, 0x10, 0x11, 0x14, 0x16, 0x17, 0x18, 0x1B, 0x1C)
    code = bytearray([0x60, rng.randint(3, 251), 0x60, rng.randint(5, 251)])
    for _ in range(steps):
        op = rng.choice(bin_ops)
        code.extend([0x81, op])  # DUP2, <bin_op>
    code.extend(RETURN_TOP_32)
    return {
        "family": "polymorphic-dispatch",
        "steps": steps,
        "unique_opcodes": len(bin_ops),
        "stress_target": "indirect_btb_and_icache",
        "bytecode": "0x" + code.hex(),
        "bytecode_bytes": len(code),
    }


def gen_cache_thrash_memory(rng: random.Random, steps: int) -> dict[str, Any]:
    # Randomize 32B word offsets across a 16 KiB - 64 KiB EVM memory arena.
    arena_words = min(2048, max(128, steps * 4))
    code = bytearray([0x60, 0x01])  # acc
    for _ in range(steps):
        off = rng.randrange(arena_words) * 32
        val = rng.randint(1, 255)
        code.extend([0x60, val])
        code.extend(_push_u16(off))
        code.append(0x52)  # MSTORE
        read_off = rng.randrange(arena_words) * 32
        code.extend(_push_u16(read_off))
        code.append(0x51)  # MLOAD
        code.append(0x01)  # ADD into acc
    code.extend(RETURN_TOP_32)
    return {
        "family": "cache-thrash-memory",
        "steps": steps,
        "arena_bytes": arena_words * 32,
        "stress_target": "l1d_l2_dcache_pressure",
        "bytecode": "0x" + code.hex(),
        "bytecode_bytes": len(code),
    }


def gen_zipf_storage(rng: random.Random, steps: int) -> dict[str, Any]:
    # Zipf-like skewed slot distribution (80% hot slots 0..7, 20% cold slots 8..255)
    code = bytearray([0x60, 0x00])  # acc
    for i in range(steps):
        slot = rng.randint(0, 7) if rng.random() < 0.8 else rng.randint(8, 255)
        if i % 3 == 0:
            code.extend([0x60, (i & 0xFF) | 1, 0x60, slot, 0x55])  # SSTORE
        code.extend([0x60, slot, 0x54, 0x01])  # SLOAD, ADD
    code.extend(RETURN_TOP_32)
    return {
        "family": "zipf-storage",
        "steps": steps,
        "stress_target": "storage_access_list_and_slot_cache",
        "bytecode": "0x" + code.hex(),
        "bytecode_bytes": len(code),
    }


def gen_icache_bloat_blocks(rng: random.Random, steps: int) -> dict[str, Any]:
    # Chains many distinct basic blocks (each with JUMPDEST + unique immediate math)
    code = bytearray([0x60, 0x07])
    for _ in range(steps):
        next_pc = len(code) + 1 + 2 + 1 + 2 + 1 + 3 + 1
        code.append(0x5B)  # JUMPDEST
        code.extend([0x60, rng.randint(1, 255), 0x01])  # PUSH1, ADD
        code.extend([0x60, rng.randint(1, 255), 0x18])  # PUSH1, XOR
        code.extend(_push_u16(next_pc))
        code.append(0x56)  # JUMP
    code.append(0x5B)  # final JUMPDEST
    code.extend(RETURN_TOP_32)
    return {
        "family": "icache-bloat-blocks",
        "steps": steps,
        "basic_blocks": steps + 1,
        "stress_target": "icache_and_jump_schedule",
        "bytecode": "0x" + code.hex(),
        "bytecode_bytes": len(code),
    }


def gen_crypto_mix(rng: random.Random, steps: int) -> dict[str, Any]:
    # Mixes KECCAK256 (64B), MULMOD, ADDMOD, SIGNEXTEND with randomized non-zero moduli
    code = bytearray([0x60, 0x2A, 0x60, 0x00, 0x52, 0x60, 0x13, 0x60, 0x20, 0x52, 0x60, 0x01])
    for _ in range(steps):
        pick = rng.randrange(4)
        if pick == 0:
            # KECCAK256(0, 64), XOR into acc, write back to mem[0]
            code.extend([0x60, 0x40, 0x60, 0x00, 0x20, 0x18, 0x80, 0x60, 0x00, 0x52])
        elif pick == 1:
            # MULMOD(acc, a, mod)
            code.extend([0x60, rng.randint(3, 251), 0x60, rng.randint(2, 250), 0x91, 0x09])
        elif pick == 2:
            # ADDMOD(acc, a, mod)
            code.extend([0x60, rng.randint(3, 251), 0x60, rng.randint(2, 250), 0x91, 0x08])
        else:
            # SIGNEXTEND(byte_idx, acc)
            code.extend([0x60, rng.randint(0, 31), 0x0B])
    code.extend(RETURN_TOP_32)
    return {
        "family": "crypto-mix",
        "steps": steps,
        "stress_target": "keccak_barrett_and_branchless_ops",
        "bytecode": "0x" + code.hex(),
        "bytecode_bytes": len(code),
    }


GENERATORS = {
    "chaotic-jumpi": gen_chaotic_jumpi,
    "polymorphic-dispatch": gen_polymorphic_dispatch,
    "cache-thrash-memory": gen_cache_thrash_memory,
    "zipf-storage": gen_zipf_storage,
    "icache-bloat-blocks": gen_icache_bloat_blocks,
    "crypto-mix": gen_crypto_mix,
}


def generate_suite(seed: int, count: int, families: list[str], steps: int) -> dict[str, Any]:
    rng = random.Random(seed)
    workloads: list[dict[str, Any]] = []
    for idx in range(count):
        fam = families[idx % len(families)]
        w_seed = rng.randrange(1 << 63)
        w_rng = random.Random(w_seed)
        w = GENERATORS[fam](w_rng, steps)
        w["id"] = f"{fam}-{seed}-{idx:03d}"
        w["seed"] = w_seed
        w["sha256"] = hashlib.sha256(bytes.fromhex(w["bytecode"][2:])).hexdigest()[:16]
        workloads.append(w)
    return {
        "schema_version": "evm-procedural-bench.v1",
        "seed": seed,
        "count": len(workloads),
        "steps": steps,
        "families": families,
        "workloads": workloads,
    }


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--seed", type=int, default=42)
    ap.add_argument("--count", type=int, default=len(FAMILIES))
    ap.add_argument("--steps", type=int, default=128)
    ap.add_argument("--family", action="append", choices=FAMILIES, default=None)
    ap.add_argument("--out", type=Path, default=None)
    ap.add_argument("--emit-hex", action="store_true", help="Print first generated bytecode hex to stdout")
    args = ap.parse_args(argv)

    families = args.family if args.family else list(FAMILIES)
    suite = generate_suite(args.seed, args.count, families, args.steps)

    if args.emit_hex:
        print(suite["workloads"][0]["bytecode"])
        return 0

    rendered = json.dumps(suite, indent=2) + "\n"
    if args.out:
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_text(rendered, encoding="utf-8")
        print(
            f"generated {suite['count']} procedural workloads (seed={args.seed}, steps={args.steps}) -> {args.out}"
        )
    else:
        sys.stdout.write(rendered)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
