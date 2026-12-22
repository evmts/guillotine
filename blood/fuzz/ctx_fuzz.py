#!/usr/bin/env python3
"""Differential fuzzer for blood_evm_exec_ctx against the Zig C ABI.

Compares programs that read the frame, block and accounts and emit logs: success, gas,
the refund before its cap, returned bytes, logs and storage. See CONTEXT.md.
"""
import argparse
import ctypes
import itertools
import json
import os
import platform
import sys
from pathlib import Path

import ctx_cases as cases
import ctx_engines as ce
import engines
import fuzz
import storage_cases as sc
import storage_engines as se
from storage_fuzz import REFUSED, RESULTS, SEEDS, shrink

OSAKA = engines.OSAKA


def describe(result):
    """A result with hex in place of raw bytes."""

    def plain(x):
        if isinstance(x, bytes):
            return x.hex()
        if isinstance(x, dict):
            return {hex(k): hex(v) for k, v in x.items()}
        if isinstance(x, ce.Log):
            return {k: plain(v) for k, v in x._asdict().items()}
        return [plain(y) for y in x] if isinstance(x, (tuple, list, set)) else x

    return f"{type(result).__name__} {json.dumps({k: plain(v) for k, v in result._asdict().items()})}"


def malformed(ran, slots):
    """Rules every engine-independent result obeys."""
    failures = []
    if ran.status != 0 and (ran.refund or ran.logs or ran.slots != slots):
        failures.append(f"Blood failed but kept a refund, a log or a write: {describe(ran)}")
    if ran.status > 1 and (ran.left or ran.out):
        failures.append(f"Blood halted but kept gas or output: {describe(ran)}")
    return failures


def compare_nested(ran, frame, zig):
    """(failures, storage keys Zig wrote that the frame does not list)."""
    got = zig.nested(frame)
    want = (ran.status == 0, frame.gas - ran.left, ran.out, ran.logs, ran.slots)
    failures = [] if tuple(got[:5]) == want else [f"nested: Blood {describe(ran)}, Zig {describe(got)}"]
    return failures, set(got.extra)


def compare_direct(ran, frame, zig):
    """As `compare_nested`, for the settled transaction, with and without refund padding."""
    failures, extra = [], set()
    base, floor = se.base_gas(frame.data, 0), se.floor_gas(OSAKA, frame.data)
    for pads in (0, se.padding(base, frame.gas - ran.left, ran.refund, floor)):
        total = se.base_gas(frame.data, pads) + frame.gas
        if total > engines.TX_GAS_CAP:
            failures.append(f"exposing a refund of {ran.refund} needs more than the transaction gas cap")
            continue
        if total < floor:  # not a valid transaction; the padded one is
            continue
        want = (ran.status == 0, se.settle(total, ran.left, ran.refund, floor), ran.out, ran.logs, ran.slots)
        got = zig.direct(frame, pads)
        extra |= set(got.extra)
        if tuple(got[:5]) != want:
            failures.append(f"direct, {pads} decoys: Blood {describe(ran)} settles to {want[1]} gas, Zig {describe(got)}")
    return failures, extra


def attempt(case, slots, blood, zig):
    failures, extra = [], set()
    for nested in (False, True):
        frame = cases.frame(case, nested, slots)
        ran = blood.execute(frame, SEEDS[0])
        if ran.status not in RESULTS:
            return [f"{REFUSED} {ran.status}"], set()
        failures += malformed(ran, slots)
        other = blood.execute(frame, SEEDS[1])
        if other != ran:
            failures.append(f"the result depends on the seed: {describe(ran)} and {describe(other)}")
        if "expect" in case and not nested:
            want = cases.expected(case)
            if ran != want:
                failures.append(f"Blood {describe(ran)} != expected {describe(want)}")
        found, more = (compare_nested if nested else compare_direct)(ran, frame, zig)
        failures += found
        extra |= more
    return failures, extra


def check(case, blood, zig):
    """Run one case on both engines, called directly and through a contract.

    Blood reports only the storage keys it is given, so keys that Zig turns out to write
    are added with a zero prestate and the case runs again.
    """
    slots = sc.slots_of(case["slots"])
    for _ in range(3):
        failures, extra = attempt(case, slots, blood, zig)
        if not extra:
            return failures
        slots.update(dict.fromkeys(sorted(extra), 0))
    return [*failures, "Zig wrote different keys on every run"]


# ------------------------------------------------------------------------ before fuzzing


def witness():
    """A program that clears a slot, emits two different logs and returns a word."""
    first, _ = cases.call(0xA2, 0, 32, 5, 6)
    second, _ = cases.call(0xA1, 1, 3, 7)
    code = bytes.fromhex("602a5f525f600155") + first + second + bytes.fromhex("60205ff3")
    return cases.make(code, slots={1: 7})


def mutants(good):
    """Wrong versions of a successful result. The gas and refund pairs cancel in gas_left."""
    one, two = good.logs
    logs = {
        "logs dropped": (),
        "first log dropped": (two,),
        "last log dropped": (one,),
        "log repeated": (one, one, two),
        "logs swapped": (two, one),
        "log address": (one._replace(address=ce.WRAPPER), two),
        "topics swapped": (one._replace(topics=one.topics[::-1]), two),
        "topic missing": (one._replace(topics=one.topics[:1]), two),
        "topic added": (one, two._replace(topics=(*two.topics, bytes(32)))),
        "topic bit": (one._replace(topics=(one.topics[0], bytes(31) + b"\x07")), two),
        "log data bit": (one._replace(data=one.data[:-1] + b"\x2b"), two),
        "log data short": (one._replace(data=one.data[:-1]), two),
        "log data long": (one, two._replace(data=two.data + b"\x00")),
    }
    key = next(iter(good.slots))
    return {
        "status": good._replace(status=1),
        "gas + 1": good._replace(left=good.left + 1),
        "gas - 1": good._replace(left=good.left - 1),
        "refund + 1": good._replace(refund=good.refund + 1),
        "refund - 1": good._replace(refund=good.refund - 1),
        "gas + 1, refund - 1": good._replace(left=good.left + 1, refund=good.refund - 1),
        "gas - 1, refund + 1": good._replace(left=good.left - 1, refund=good.refund + 1),
        "output": good._replace(out=good.out[:-1] + b"\x2b"),
        "output length": good._replace(out=good.out + b"\x00"),
        "storage": good._replace(slots={**good.slots, key: good.slots[key] ^ 1}),
        **{name: good._replace(logs=wrong) for name, wrong in logs.items()},
    }


def observer():
    """A program that returns every context word, two hashes and three account queries."""
    number = cases.WORLD["number"]
    reads = [(bytes([op]), 0) for op in cases.ENVIRONMENT]
    reads += [
        cases.call(op, x)
        for op, x in (
            (0x40, number - 1), (0x49, 0), (0x31, cases.number(cases.RICH)),
            (0x3F, cases.number(cases.CODED)), (0x3F, cases.number(cases.NONCED)),
        )
    ]
    code = b"".join(read + cases.push(32 * i, 2) + b"\x52" for i, (read, _) in enumerate(reads))
    return cases.make(code + cases.push(32 * len(reads), 2) + b"\x5f\xf3", value=1 << 90)


def misreadings(frame):
    """Frames that differ from `frame` in one input `observer` returns."""
    w, accounts = frame.world, frame.accounts
    worlds = {name: getattr(w, name) + 1 for name in ("timestamp", "gas_limit", "chain_id", "base_fee")}
    worlds |= {name: getattr(w, name) + (1 << 64) for name in ("prev_randao", "blob_base_fee", "gas_price")}
    worlds |= {
        "number": w.number + 1,
        "coinbase": cases.ABSENT,
        "block_hashes": w.block_hashes[1:],
        "blob_hashes": w.blob_hashes[1:],
    }
    out = {name: frame._replace(world=w._replace(**{name: x})) for name, x in worlds.items()}

    def account(address, **change):
        return frame._replace(accounts={**accounts, address: accounts[address]._replace(**change)})

    out["value"] = frame._replace(value=frame.value + 1)
    out["caller"] = frame._replace(caller=cases.ABSENT)
    out["own balance"] = account(ce.TARGET, balance=accounts[ce.TARGET].balance + 1)
    out["another balance"] = account(cases.RICH, balance=1)
    out["another nonce"] = account(cases.NONCED, nonce=0)
    out["another code"] = account(cases.CODED, code=cases.STORED[:-1])
    return out


def measurements(zig):
    """Prove that `Zig.nested` reports the gas of programs whose gas is known."""
    failures = []
    for code, data, used in (("", b"", 0), ("00", b"", 0), ("5f50", b"\x01" * 65, 4)):
        for static, value, coinbase in itertools.product((0, 1), (0, 1 << 200), (cases.COINBASE, ce.TARGET)):
            if static and value:
                continue
            world = {**cases.WORLD, "coinbase": coinbase.hex()}
            case = cases.make(bytes.fromhex(code), data, 5_000, static, value, world=world)
            got = zig.nested(cases.frame(case, True, {}))
            if (got.success, got.used) != (True, used):
                failures.append(f"the wrapper measured {got.used} gas for {code!r}, which uses {used}: {describe(got)}")
    return failures


def calibrate(blood, zig):
    """Prove on the real libraries that wrong results and wrong inputs are visible."""
    failures = measurements(zig)
    for name, case in (("witness", witness()), ("observer", observer())):
        slots = sc.slots_of(case["slots"])
        frame = cases.frame(case, False, slots)
        good = blood.execute(frame, SEEDS[0])
        found, _ = compare_direct(good, frame, zig)
        failures += [f"{name}: {f}" for f in found]
        if good.status != 0:
            failures.append(f"{name}: Blood gave {describe(good)}, so no fault could be injected")
            continue
        if name == "observer":
            faults = {k: blood.execute(wrong, SEEDS[0]) for k, wrong in misreadings(frame).items()}
        elif good.refund and len(good.logs) == 2:
            # The witness is independent of CALLER. Its nested frame exposes
            # compensating gas and refund errors that settle to the same total.
            nested = cases.frame(case, True, slots)
            unmutated, _ = compare_nested(good, nested, zig)
            failures += [f"witness: {f}" for f in unmutated]
            faults = mutants(good)
        else:
            failures.append(f"{name}: expected a refund and two logs, Blood gave {describe(good)}")
            continue
        for fault, bad in faults.items():
            if compare_direct(bad, frame, zig)[0]:
                continue
            if name != "witness" or not compare_nested(bad, nested, zig)[0]:
                failures.append(f"{name}: an injected fault went unnoticed: {fault}")
    return failures


def contract(blood):
    """Refusals and limits that only the Blood ABI defines. Returns what is wrong."""
    failures = []
    base = cases.frame(cases.make(b"\x00"), False, {})
    config, one = ce.pack_config(base, SEEDS[0]), ce.pack_slots({1: 7})
    listed = ce.pack_account(cases.CODED, ce.Account(1, 1, b"\x00"))
    nothing = ce.pack_account(cases.EMPTY, ce.Account(0, 0, b""))
    fill = b"\xa5" * 128

    def call(what, want, code=b"\x00", config=config, accounts=b"", slots=one, logs=64, cap=64, meta_len=5):
        """One call with 100,000 gas. A refusal must change nothing but `meta`."""
        records = ctypes.create_string_buffer(slots + se.GUARD, len(slots) + len(se.GUARD))
        log_buffer, out = ctypes.create_string_buffer(fill, 128), ctypes.create_string_buffer(fill, 128)
        meta = (ctypes.c_uint64 * 7)(*[engines.UNWRITTEN] * 7)
        status = blood.exec_ctx(
            code, len(code), b"", 0, 100_000, config, len(config), accounts, len(accounts),
            records, len(slots), log_buffer, logs, out, cap, meta, meta_len,
        )
        failures.extend(fuzz.status_failures(blood, what, status, want))
        if log_buffer.raw[logs:] != fill[logs:] or out.raw[cap:] != fill[cap:]:
            failures.append(f"{what}: wrote past the end of `logs_out` or `out`")
        if want > 1:
            if records.raw != slots + se.GUARD or log_buffer.raw != fill or out.raw != fill:
                failures.append(f"{what}: changed `slots`, `logs_out` or `out`")
            cleared = [0] * 5 if meta_len == 5 else [engines.UNWRITTEN] * 5
            if list(meta) != [*cleared, engines.UNWRITTEN, engines.UNWRITTEN]:
                failures.append(f"{what}: left meta {list(meta)}")

    def patched(at, raw):
        return config[:at] + raw + config[at + len(raw) :]

    call("a plain STOP", 0)
    for size in (0, 15, 16, 17, 336, 337, 338, 339, len(config) - 1):
        call(f"a config cut to {size} bytes", 8, config=config[:size])
    call("a config with a trailing byte", 8, config=config + b"\x00")
    call("read_only = 2", 8, config=patched(16, b"\x02"))
    for name, at in (("address", 17), ("caller", 49), ("origin", 81), ("coinbase", 209)):
        call(f"{name} above 160 bits", 8, config=patched(at + 11, b"\x01"))
        call(f"{name} with its top bit set", 8, config=patched(at, b"\x80"))
    many = base._replace(world=base.world._replace(block_hashes=(bytes(32),) * 257))
    call("257 block hashes", 8, config=ce.pack_config(many, SEEDS[0]))
    call("one account", 0, accounts=listed)
    for size in (1, 19, 20, 52, 60, 63, len(listed) - 1):
        call(f"an account cut to {size} bytes", 8, accounts=listed[:size])
    call("a trailing byte after an account", 8, accounts=listed + b"\x00")
    call("a repeated account", 8, accounts=listed + listed)
    call("a repeated empty account", 8, accounts=nothing + listed + nothing)
    call("63 bytes of slots", 8, slots=one[:63])
    call("a repeated slot", 8, slots=one + ce.pack_slots({2: 0}) + one)
    call("meta of length 4", 8, meta_len=4)
    call("meta of length 6", 8, meta_len=6)
    # SSTORE(1, 0) LOG0(0, 0) RETURN(0, 32): 25 bytes of logs and 32 of output.
    writes = bytes.fromhex("5f600155" "5f5fa0" "60205ff3")
    call("logs and output that fit exactly", 0, code=writes, logs=25, cap=32)
    call("25 bytes of logs into 24", 8, code=writes, logs=24)
    call("32 bytes of output into 31", 8, code=writes, cap=31)
    for op in (0x3D, 0x3E, 0xF0, 0xF1, 0xFA, 0xFF):
        call(f"{op:#04x}, valid but unsupported", 9, code=bytes([op]))
    call("SLOTNUM, not an Osaka opcode", 6, code=b"\x4b")
    static = patched(16, b"\x01")
    call("LOG0 in a static frame", 10, code=b"\x5f\x5f\xa0", config=static)
    call("SSTORE in a static frame", 10, code=writes, config=static)
    return failures


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--blood-lib", type=Path, required=True)
    p.add_argument("--zig-lib", type=Path, required=True)
    p.add_argument("--seed", type=int, default=20261222)
    p.add_argument("--start", type=int, default=0, help="first seeded case index")
    p.add_argument("--count", type=int, default=10_000, help="seeded cases to run after the fixed ones")
    p.add_argument("--replay", type=Path, help="run the cases in this JSONL file and nothing else")
    p.add_argument("--out", type=Path, default=Path("blood-context-failures.jsonl"))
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
        if not stream or any(case.get("kind") != "context" for case in stream):
            p.error(f"{args.replay} must hold context cases and nothing else")
    else:
        seeded = (cases.generate(args.seed, i) for i in range(args.start, args.start + args.count))
        stream = itertools.chain(cases.fixed(), seeded)

    blood, zig = ce.Blood(args.blood_lib), ce.Zig(args.zig_lib)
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
        "mode": "context",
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
