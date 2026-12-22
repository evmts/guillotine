#!/usr/bin/env python3
"""Seeded fuzzer for Blood.

With --zig-lib: a differential run against the Zig C ABI and Python integers.
With --u256-only: a diagnostic of blood_u256_op against Python integers. It runs no
bytecode and no Zig, so it does not replace the differential run.
"""
import argparse
import itertools
import json
import os
import platform
import sys
from pathlib import Path

import cases
import engines


def describe(outcome):
    kind, gas, out = outcome
    return f"({kind}, gas_left={gas}, output={out.hex()})"


def compare(blood, zig):
    """The C ABI reports success or failure, not why, so halts and reverts share a class."""
    status, gas, out = blood
    if status > 7:
        return [f"Blood returned non-result status {status}"]
    failures = []
    if status >= 2 and (gas or out):
        failures.append(f"Blood halt {status} kept gas_left={gas} output={out.hex()}")
    if (status == 0, gas, out) != zig:
        failures.append(f"Blood {describe(blood)} != Zig {describe(zig)}")
    return failures


def operands(case):
    return case["op"], [int(case[k], 16) for k in "abc"]


def check_word(case, blood):
    """blood_u256_op against Python integers."""
    op, args = operands(case)
    want = cases.OPS[op][2](*args).to_bytes(32, "big")
    status, got = blood.op(op, *args)
    if (status, got) == (0, want):
        return []
    return [f"blood_u256_op returned {status} {got.hex()}, integers give {want.hex()}"]


def check_op(case, blood, zig):
    op, args = operands(case)
    want = cases.OPS[op][2](*args).to_bytes(32, "big")
    failures = check_word(case, blood)
    code, left = cases.op_program(op, *args)
    ran = blood.run(code, b"", cases.OP_GAS)
    if ran != (0, left, want):
        failures.append(f"Blood VM {describe(ran)} != expected {describe((0, left, want))}")
    reference = zig.run(code, b"", cases.OP_GAS)
    if reference != (True, left, want):
        failures.append(f"Zig {describe(reference)} != expected {describe((0, left, want))}")
    return failures


def check(case, blood, zig):
    """Run one case on every engine and return what disagrees."""
    if case["kind"] == "op":
        return check_op(case, blood, zig)
    code, data = bytes.fromhex(case["bytecode_hex"]), bytes.fromhex(case["calldata_hex"])
    ran = blood.run(code, data, case["gas_limit"])
    failures = compare(ran, zig.run(code, data, case["gas_limit"], case.get("osaka", False)))
    if "expect" in case:
        want = case["expect"]
        expected = (want["status"], want["gas_left"], bytes.fromhex(want["output_hex"]))
        if ran != expected:
            failures.append(f"Blood {describe(ran)} != expected {describe(expected)}")
    return failures


def shrink(case, blood, zig):
    """Delete code while the engines still disagree about a program in scope."""

    def fails(code):
        if code[:1] == b"\xef":  # guillotine_set_code may read this as an EIP-7702 designator
            return False
        if not cases.comparable(code, data):  # deleting a PUSH can turn its data into CLZ
            return False
        ran = blood.run(code, data, gas)
        return ran[0] <= 7 and bool(compare(ran, zig.run(code, data, gas)))

    if case["kind"] != "bytecode" or "expect" in case:
        return case
    code, data = bytes.fromhex(case["bytecode_hex"]), bytes.fromhex(case["calldata_hex"])
    gas, size = case["gas_limit"], len(case["bytecode_hex"]) // 4
    if not fails(code):
        return case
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


def status_failures(blood, what, got, want):
    """Judge the call that just returned `got`. A trapped call returns 0."""
    trap = blood.last_trap()
    if trap:
        return [f"{what}: trapped, blood_cdylib_last_trap() = {trap}"]
    return [] if got == want else [f"{what}: status {got}, expected {want}"]


def word_contract(blood):
    """Statuses of blood_u256_op, and proof that a trap is visible. Returns what is wrong."""
    failures = []

    def expect(what, got, want):
        failures.extend(status_failures(blood, what, got, want))

    def op(code, sizes=(32, 32, 32, 32), a=bytes(32)):
        out = engines.ctypes.create_string_buffer(32)
        return blood.u256_op(code, a, sizes[0], bytes(32), sizes[1], bytes(32), sizes[2], out, sizes[3])

    for i, name in enumerate(("a", "b", "c", "out")):
        sizes = [32] * 4
        sizes[i] = 31
        expect(f"u256_op with a 31-byte {name}", op(0x01, sizes), 8)
    for code in (0x00, 0x0C, 0x0F, 0x1F, 0x20, 0xFF):
        expect(f"u256_op {code:#04x}", op(code), 6)
    # Blood traps on a NULL slice of nonzero length. Without this, a flag that never
    # changes would make every later trap check pass.
    op(0x01, a=None)
    if not blood.last_trap():
        failures.append("a NULL operand did not set blood_cdylib_last_trap()")
    expect("u256_op after a trap", op(0x01), 0)
    return failures


def vm_contract(blood):
    """Statuses that only blood_evm_exec_raw defines. Returns what is wrong."""
    failures = []

    def expect(what, got, want):
        failures.extend(status_failures(blood, what, got, want))

    def run(code, cap, meta_len=2, gas=100, empty_left=None):
        """Status of one call. `empty_left` is the gas a call with no output must leave."""
        out = engines.ctypes.create_string_buffer(b"\xa5" * 64, 64)
        meta = (engines.c_uint64 * 3)(*[engines.UNWRITTEN] * 3)
        status = blood.exec_raw(code, len(code), b"", 0, gas, out, cap, meta, meta_len)
        call = f"exec_raw({code.hex()}, cap={cap}, meta_len={meta_len})"
        if out.raw[cap:] != b"\xa5" * (64 - cap) or any(x != engines.UNWRITTEN for x in meta[meta_len:]):
            failures.append(f"{call} wrote outside its buffers")
        if meta_len == 2 and status > 1 and (meta[0] or meta[1]):
            failures.append(f"{call} returned {status} with out_len={meta[0]} gas_left={meta[1]}")
        if empty_left is not None and tuple(meta[:2]) != (0, empty_left):
            failures.append(f"{call} set out_len={meta[0]} gas_left={meta[1]}, expected 0 and {empty_left}")
        return status

    returns = bytes.fromhex("60015f5260205ff3")
    expect("output of 32 bytes into 32", run(returns, 32), 0)
    expect("output of 32 bytes into 31", run(returns, 31), 8)
    expect("output of 32 bytes into 0", run(returns, 0), 8)
    for name, code, want, left in (
        ("empty code", "", 0, 100),
        ("STOP", "00", 0, 100),
        ("empty RETURN", "5f5ff3", 0, 96),
        ("empty REVERT", "5f5ffd", 1, 96),
    ):
        expect(f"{name} into 0 bytes", run(bytes.fromhex(code), 0, empty_left=left), want)
    meta = (engines.c_uint64 * 2)(*[engines.UNWRITTEN] * 2)
    expect("NULL empty buffers", blood.exec_raw(None, 0, None, 0, 100, None, 0, meta, 2), 0)
    if tuple(meta) != (0, 100):
        failures.append(f"NULL empty buffers set out_len={meta[0]} gas_left={meta[1]}, expected 0 and 100")
    expect("meta of length 1", run(b"\x00", 32, meta_len=1), 8)
    expect("ADDRESS is valid but unsupported", run(b"\x30", 32), 9)
    # MSTORE at 16 MiB costs about 538M gas, so 1G gas reaches the memory limit.
    expect("memory limit", run(bytes.fromhex("5f630100000052"), 32, gas=10**9), 7)
    return failures


def campaign(stream, check_case, shrink_case, log, max_failures, progress=lambda case: None):
    ran = failed = 0
    for case in stream:
        progress(case)
        failures = check_case(case)
        ran += 1
        if not failures:
            continue
        failed += 1
        small = shrink_case(case)
        record = {**small, "failures": check_case(small) or failures}
        log.write(json.dumps(record) + "\n")
        log.flush()
        print(f"MISMATCH {json.dumps(record)}", file=sys.stderr)
        if failed >= max_failures:
            break
    return ran, failed


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--blood-lib", type=Path, required=True)
    mode = p.add_mutually_exclusive_group(required=True)
    mode.add_argument("--zig-lib", type=Path, help="run the differential fuzzer against this library")
    mode.add_argument("--u256-only", action="store_true", help="check only blood_u256_op, without Zig")
    p.add_argument("--seed", type=int, default=1)
    p.add_argument("--start", type=int, default=0, help="first case index")
    p.add_argument("--count", type=int, default=100_000, help="seeded cases to run")
    p.add_argument("--replay", type=Path, help="run the cases in this JSONL file and nothing else")
    p.add_argument("--out", type=Path, help="default: blood-fuzz-failures.jsonl or blood-u256-failures.jsonl")
    p.add_argument("--max-failures", type=int, default=10)
    args = p.parse_args()
    if args.count < 1 or args.max_failures < 1 or args.start < 0:
        p.error("--count and --max-failures must be at least 1, --start at least 0")
    if args.out is None:
        args.out = Path("blood-u256-failures.jsonl" if args.u256_only else "blood-fuzz-failures.jsonl")
    # A native crash ends this process, so the case in flight is on disk before it runs.
    flight = Path(f"{args.out}.inflight")
    if args.replay and args.replay.resolve() in (args.out.resolve(), flight.resolve()):
        p.error("--out would overwrite the --replay file")

    stream, problems = [], []
    if args.replay:
        lines = args.replay.read_text().splitlines()
        stream = [json.loads(line) for line in lines if line.strip()]
        if not stream:
            p.error(f"{args.replay} holds no cases")
        if args.u256_only and any(case["kind"] != "op" for case in stream):
            p.error(f"{args.replay} holds bytecode cases, which need --zig-lib")

    blood = engines.Blood(args.blood_lib)
    zig = None if args.u256_only else engines.Zig(args.zig_lib)

    def check_case(case):
        return check_word(case, blood) if args.u256_only else check(case, blood, zig)

    def shrink_case(case):
        return case if args.u256_only else shrink(case, blood, zig)

    if not args.replay:
        problems = word_contract(blood)
        if args.u256_only:
            stream = itertools.chain(cases.boundaries(), cases.operations(args.seed, args.start, args.count))
        else:
            problems += vm_contract(blood)
            seeded = (cases.generate(args.seed, i) for i in range(args.start, args.start + args.count))
            stream = itertools.chain(cases.fixed(), cases.boundaries(), seeded)
        for problem in problems:
            print(f"CONTRACT {problem}", file=sys.stderr)

    with open(args.out, "w") as log, open(flight, "wb", buffering=0) as current:

        def progress(case):
            line = json.dumps(case).encode() + b"\n"
            os.pwrite(current.fileno(), line, 0)
            os.ftruncate(current.fileno(), len(line))

        ran, failed = campaign(stream, check_case, shrink_case, log, args.max_failures, progress)
    flight.unlink()
    if zig:
        zig.close()

    ok = not failed and not problems
    summary = {
        "ok": ok,
        "mode": "u256-only" if args.u256_only else "differential",
        "checked_against": "Python integers" if args.u256_only else "Zig C ABI and Python integers",
        "seed": None if args.replay else args.seed,
        "start": None if args.replay else args.start,
        "replay": str(args.replay) if args.replay else None,
        "cases_run": ran,
        "cases_failed": failed,
        "contract_failures": problems,
        "blood_lib": engines.artifact(args.blood_lib),
        "zig_lib": engines.artifact(args.zig_lib) if zig else None,
        "python": platform.python_version(),
        "platform": platform.platform(),
    }
    print(json.dumps(summary, indent=2))
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
