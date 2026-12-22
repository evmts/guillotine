#!/usr/bin/env python3
"""Differential fuzzer for blood_evm_exec_storage against the Zig C ABI.

Compares SLOAD, SSTORE, TLOAD, TSTORE and KECCAK256 programs: success, the frame's gas,
the refund before its cap, returned bytes and storage. See STORAGE.md.
"""
import argparse
import ctypes
import itertools
import json
import os
import platform
import sys
from pathlib import Path

import engines
import fuzz
import storage_cases as cases
import storage_engines as se

SEEDS = (bytes(16), bytes(range(1, 17)))  # hash map seeds, which must not change a result
REFUSED = "Blood returned non-result status"
RESULTS = (*range(8), 10)


def describe(outcome):
    slots = {hex(k): hex(v) for k, v in outcome.slots.items()}
    return f"{outcome._replace(slots=slots)}"


def malformed(ran, pre):
    """Rules every engine-independent result obeys."""
    failures = []
    if ran.status != 0 and (ran.refund or ran.slots != pre):
        failures.append(f"Blood failed but kept a refund or a write: {describe(ran)}")
    if ran.status > 1 and (ran.left or ran.out):
        failures.append(f"Blood halted but kept gas or output: {describe(ran)}")
    return failures


def against_zig(ran, frame, pre, zig, fork):
    """Compare one Blood result with Zig: (failures, keys Zig wrote that `pre` lacks)."""
    code, data, gas, read_only = frame
    ok, used, failures = ran.status == 0, gas - ran.left, []
    nested = zig.nested(fork, code, data, gas, read_only, pre)
    extra = set(nested.extra)
    if (nested.success, nested.used, nested.slots) != (ok, used, ran.slots):
        failures.append(f"fork {fork}: Blood {describe(ran)} used {used}, Zig nested {nested}")
    base, floor = se.base_gas(data, 0), se.floor_gas(fork, data)
    for pads in (0, se.padding(base, used, ran.refund, floor)):
        total = se.base_gas(data, pads) + gas
        if total > engines.TX_GAS_CAP:
            failures.append(f"exposing a refund of {ran.refund} needs more than the transaction gas cap")
            continue
        if total < floor:  # not a valid transaction; the padded one is
            continue
        want = (ok, se.settle(total, ran.left, ran.refund, floor), ran.out, ran.slots)
        got = zig.direct(fork, code, data, gas, read_only, pre, pads)
        extra |= got.extra
        if tuple(got[:4]) != want:
            failures.append(f"fork {fork}, {pads} decoys: Blood {describe(ran)} settles to {want}, Zig {got}")
    return failures, extra


def attempt(case, frame, pre, blood, zig):
    ran = blood.execute(*frame, SEEDS[0], pre)
    if ran.status not in RESULTS:
        return [f"{REFUSED} {ran.status}"], set()
    failures = malformed(ran, pre)
    other = blood.execute(*frame, SEEDS[1], pre)
    if other != ran:
        failures.append(f"the result depends on the seed: {describe(ran)} and {describe(other)}")
    forks = (engines.OSAKA,)
    if "expect" in case:
        want = cases.expected(case)
        if ran != want:
            failures.append(f"Blood {describe(ran)} != expected {describe(want)}")
        forks = (engines.OSAKA, engines.CANCUN)
    extra = set()
    for fork in forks:
        found, more = against_zig(ran, frame, pre, zig, fork)
        failures += found
        extra |= more
    return failures, extra


def check(case, blood, zig):
    """Run one case on both engines and return what disagrees.

    Blood reports only the keys it is given, so keys that Zig turns out to write are
    added with a zero prestate and the case runs again.
    """
    code, data = bytes.fromhex(case["bytecode_hex"]), bytes.fromhex(case["calldata_hex"])
    frame = (code, data, case["gas_limit"], case["read_only"])
    pre = cases.slots_of(case["slots"])
    for _ in range(3):
        failures, extra = attempt(case, frame, pre, blood, zig)
        if not extra:
            return failures
        pre.update(dict.fromkeys(sorted(extra), 0))
    return [*failures, "Zig wrote different keys on every run"]


def shrink(case, check_case):
    """Delete code while the engines still disagree about a program both accept."""

    def fails(code):
        if code[:1] == b"\xef":  # guillotine_set_code may read this as an EIP-7702 designator
            return False
        try:
            failures = check_case({**case, "bytecode_hex": code.hex()})
        except (RuntimeError, ValueError):  # a different fault than the one being shrunk
            return False
        return bool(failures) and not any(f.startswith(REFUSED) for f in failures)

    code = bytes.fromhex(case["bytecode_hex"])
    if "expect" in case or not fails(code):
        return case
    size = max(1, len(code) // 2)
    while size:
        at = 0
        while at < len(code):
            shorter = code[:at] + code[at + size :]
            if fails(shorter):
                code = shorter
            else:
                at += size
        size //= 2
    return {**case, "bytecode_hex": code.hex(), "original_bytecode_hex": case["bytecode_hex"]}


# ------------------------------------------------------------------------ before fuzzing


def mutants(good):
    """Wrong versions of a successful result. The last pair cancels in a transaction's gas_left."""
    key = next(iter(good.slots))
    return {
        "status": good._replace(status=1),
        "refund + 1": good._replace(refund=good.refund + 1),
        "refund - 1": good._replace(refund=good.refund - 1),
        "gas + 1": good._replace(left=good.left + 1),
        "gas - 1": good._replace(left=good.left - 1),
        "output": good._replace(out=good.out + b"\x00"),
        "storage": good._replace(slots={**good.slots, key: good.slots[key] ^ 1}),
        "gas + 1, refund - 1": good._replace(left=good.left + 1, refund=good.refund - 1),
        "gas - 1, refund + 1": good._replace(left=good.left - 1, refund=good.refund + 1),
    }


def calibrate(blood, zig):
    """Prove on the real libraries that the wrapper measures gas and that faults are visible."""
    failures = []
    for fork in (engines.OSAKA, engines.CANCUN):
        for static in (0, 1):
            for code, data, used in (("", b"", 0), ("00", b"", 0), ("5f50", b"\x01" * 65, 4)):
                got = zig.nested(fork, bytes.fromhex(code), data, 1_000, static, {})
                if (got.success, got.used) != (True, used):
                    failures.append(f"the wrapper measured {got} for {code!r}, which uses {used} gas")
        pre = {1: 7}
        frame = (cases.encode([("sstore", 1, 0)], "stop"), b"", 100_000, 0)
        good = blood.execute(*frame, SEEDS[0], pre)
        found, _ = against_zig(good, frame, pre, zig, fork)
        failures += found
        if good.status != 0 or good.refund == 0:
            failures.append(f"clearing a slot gave {describe(good)}, so no fault could be injected")
            continue
        for name, bad in mutants(good).items():
            if not against_zig(bad, frame, pre, zig, fork)[0]:
                failures.append(f"an injected fault went unnoticed on fork {fork}: {name}")
    return failures


def contract(blood):
    """Refusals that only the Blood ABI defines. Returns what is wrong."""
    failures = []
    record = lambda key, value: key.to_bytes(32, "big") + value.to_bytes(32, "big")
    one = record(1, 7)
    clear_return = cases.encode([("sstore", 1, 0)], "stop")[:-1] + bytes.fromhex("60205ff3")

    def refuse(what, code=b"\x00", seed=bytes(16), slots=one, cap=64, meta_len=3, static=0, want=8):
        buffer = ctypes.create_string_buffer(slots + se.GUARD, len(slots) + len(se.GUARD))
        out = ctypes.create_string_buffer(b"\xa5" * 64, 64)
        meta = (ctypes.c_uint64 * 4)(*[engines.UNWRITTEN] * 4)
        status = blood.exec_storage(
            code, len(code), b"", 0, 100_000, static, seed, len(seed),
            buffer, len(slots), out, cap, meta, meta_len,
        )
        failures.extend(fuzz.status_failures(blood, what, status, want))
        if buffer.raw != slots + se.GUARD or out.raw != b"\xa5" * 64:
            failures.append(f"{what}: changed `slots` or `out`")
        cleared = [0] * 3 if meta_len == 3 else [engines.UNWRITTEN] * 3
        if list(meta) != [*cleared, engines.UNWRITTEN]:
            failures.append(f"{what}: left meta {list(meta)}")

    refuse("a 15-byte seed", seed=bytes(15))
    refuse("a 17-byte seed", seed=bytes(17))
    refuse("an empty seed", seed=b"")
    refuse("63 bytes of slots", slots=one[:63])
    refuse("65 bytes of slots", slots=one + b"\x00")
    refuse("a repeated key", slots=one + record(2, 0) + record(1, 7))
    refuse("a repeated key with zero values", slots=record(5, 0) * 2)
    refuse("meta of length 2", meta_len=2)
    refuse("meta of length 4", meta_len=4)
    refuse("read_only = 2", static=2)
    refuse("32 bytes of output into 31 after a write", code=clear_return, cap=31)
    refuse("ADDRESS, valid but unsupported", code=b"\x30", want=9)
    refuse("SSTORE in a static frame", code=cases.encode([("sstore", 1, 0)], "stop"), static=1, want=10)
    return failures


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--blood-lib", type=Path, required=True)
    p.add_argument("--zig-lib", type=Path, required=True)
    p.add_argument("--seed", type=int, default=20261222)
    p.add_argument("--start", type=int, default=0, help="first seeded case index")
    p.add_argument("--count", type=int, default=25_000, help="seeded cases to run after the fixed ones")
    p.add_argument("--replay", type=Path, help="run the cases in this JSONL file and nothing else")
    p.add_argument("--out", type=Path, default=Path("blood-storage-failures.jsonl"))
    p.add_argument("--max-failures", type=int, default=10)
    args = p.parse_args()
    if args.count < 1 or args.max_failures < 1 or args.start < 0:
        p.error("--count and --max-failures must be at least 1, --start at least 0")
    # A native crash ends this process, so the case in flight is on disk before it runs.
    flight = Path(f"{args.out}.inflight")
    if args.replay and args.replay.resolve() in (args.out.resolve(), flight.resolve()):
        p.error("--out would overwrite the --replay file")
    if args.replay:
        stream = [json.loads(line) for line in args.replay.read_text().splitlines() if line.strip()]
        if not stream or any(case.get("kind") != "storage" for case in stream):
            p.error(f"{args.replay} must hold storage cases and nothing else")
    else:
        seeded = (cases.generate(args.seed, i) for i in range(args.start, args.start + args.count))
        stream = itertools.chain(cases.fixed(), seeded)

    blood, zig = se.Blood(args.blood_lib), se.Zig(args.zig_lib)
    problems = contract(blood) + calibrate(blood, zig)
    for problem in problems:
        print(f"CONTRACT {problem}", file=sys.stderr)

    def check_case(case):
        return check(case, blood, zig)

    with open(args.out, "w") as log, open(flight, "wb", buffering=0) as current:

        def progress(case):
            line = json.dumps(case).encode() + b"\n"
            os.pwrite(current.fileno(), line, 0)
            os.ftruncate(current.fileno(), len(line))

        ran, failed = fuzz.campaign(
            stream, check_case, lambda case: shrink(case, check_case), log, args.max_failures, progress
        )
    flight.unlink()
    zig.close()

    ok = not failed and not problems
    summary = {
        "ok": ok,
        "mode": "storage",
        "seed": None if args.replay else args.seed,
        "start": None if args.replay else args.start,
        "replay": str(args.replay) if args.replay else None,
        "cases_run": ran,
        "cases_failed": failed,
        "contract_failures": problems,
        "blood_lib": engines.artifact(args.blood_lib),
        "zig_lib": engines.artifact(args.zig_lib),
        "python": platform.python_version(),
        "platform": platform.platform(),
    }
    print(json.dumps(summary, indent=2))
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
