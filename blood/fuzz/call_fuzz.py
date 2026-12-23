#!/usr/bin/env python3
"""Differential fuzzer for blood_evm_exec_tx_frame against the Zig C ABI.

Compares nested calls, creations and SELFDESTRUCT: success, gas, the refund before its
cap, returned bytes, logs, and every balance, nonce, code and slot either engine holds
afterwards, whether or not the caller listed it. See CALLS.md.
"""
import argparse
import ctypes
import itertools
import json
import os
import platform
import sys
from pathlib import Path

import call_cases as cases
import call_engines as ke
import ctx_engines as ce
import engines
import fuzz
import storage_engines as se
from ctx_engines import TARGET, Account
from storage_fuzz import REFUSED, RESULTS, SEEDS, shrink

OSAKA = engines.OSAKA


def plain(x):
    """`x` with hex in place of raw bytes, ready for JSON."""
    if isinstance(x, bytes):
        return x.hex()
    if isinstance(x, dict):
        return {f"{k[0].hex()}:{k[1]:#x}" if isinstance(k, tuple) else k.hex(): plain(v) for k, v in x.items()}
    if isinstance(x, (tuple, list, set, frozenset)):
        return [plain(y) for y in x]
    return x


def describe(result):
    return f"{type(result).__name__} {json.dumps({k: plain(v) for k, v in result._asdict().items()})}"


def malformed(ran, frame):
    """Rules every engine-independent result obeys."""
    failures = []
    if ran.status != 0 and (ran.refund or ran.logs or ran.accounts or ran.slots):
        failures.append(f"Blood failed but kept an effect: {describe(ran)}")
    if ran.status > 1 and (ran.left or ran.out):
        failures.append(f"Blood halted but kept gas or output: {describe(ran)}")
    if any(ran.accounts[a] == (0, 0, b"") for a in ran.new_accounts):
        failures.append(f"Blood reported an unlisted account that is empty: {describe(ran)}")
    if any(ran.slots[at] == 0 for at in ran.new_slots):
        failures.append(f"Blood reported an unlisted slot that is zero: {describe(ran)}")
    return failures


def differences(where, want, got):
    """Name the fields that differ. Both are (success, gas, output, logs, State)."""
    names = ("success", "gas", "output", "logs")
    failures = [f"{where} {name}: Blood {plain(a)}, Zig {plain(b)}" for name, a, b in zip(names, want, got) if a != b]
    for name, a, b in zip(("storage", "accounts"), want[4], got[4]):
        if a != b:
            only = lambda x, y: plain({k: v for k, v in x.items() if y.get(k) != v})
            failures.append(f"{where} {name}: only Blood has {only(a, b)}, only Zig has {only(b, a)}")
    return failures


def compare_nested(ran, frame, zig):
    want = (ran.status == 0, frame.gas - ran.left, ran.out, ran.logs, ke.settled(frame, ran))
    return differences("nested", want, zig.nested(frame))


def compare_direct(ran, frame, zig):
    """As `compare_nested`, for the settled transaction, with and without refund padding."""
    failures = []
    base, floor = se.base_gas(frame.data, 0), se.floor_gas(OSAKA, frame.data)
    for pads in (0, se.padding(base, frame.gas - ran.left, ran.refund, floor)):
        total = se.base_gas(frame.data, pads) + frame.gas
        if total > engines.TX_GAS_CAP:
            failures.append(f"exposing a refund of {ran.refund} needs more than the transaction gas cap")
            continue
        if total < floor:  # not a valid transaction; the padded one is
            continue
        left = se.settle(total, ran.left, ran.refund, floor)
        want = (ran.status == 0, left, ran.out, ran.logs, ke.settled(frame, ran))
        failures += differences(f"direct with {pads} decoys", want, zig.direct(frame, pads))
    return failures


def against_expectation(want, ran, frame):
    """Compare the direct frame with the fields a fixed case states."""
    got = {"status": ran.status, "used": frame.gas - ran.left, "refund": ran.refund, "output_hex": ran.out.hex()}
    failures = [
        f"Blood {name} {got[name]} != expected {want[name]}" for name in got if name in want and got[name] != want[name]
    ]
    for address, key, value in want.get("slots", ()):
        found = ran.slots.get((bytes.fromhex(address), int(key, 16)), 0)
        if found != int(value, 16):
            failures.append(f"Blood slot {address}:{key} is {found} != expected {value}")
    for address, balance, nonce, code in want.get("accounts", ()):
        found = ran.accounts.get(bytes.fromhex(address), Account(0, 0, b""))
        if found != (balance, nonce, bytes.fromhex(code)):
            failures.append(f"Blood account {address} is {plain(found)} != expected {[balance, nonce, code]}")
    return failures


def against_sparse(ran, frame, blood):
    """Listing a zero slot or an empty account must change what is reported first, not the state."""
    sparse = frame._replace(slots=ke.nonzero(frame.slots), accounts=ke.nonempty(frame.accounts))
    other = blood.execute(sparse, SEEDS[0])
    failures = malformed(other, sparse)
    if other[:5] != ran[:5] or ke.settled(sparse, other) != ke.settled(frame, ran):
        failures.append(f"the result depends on what is listed: {describe(ran)} and {describe(other)}")
    return failures


def check(case, blood, zig):
    """Run one case on both engines, called directly and through a contract."""
    failures = []
    for nested in (False, True):
        frame = cases.frame(case, nested)
        ran = blood.execute(frame, SEEDS[0])
        if ran.status not in RESULTS:
            return [f"{REFUSED} {ran.status}"]
        failures += malformed(ran, frame)
        other = blood.execute(frame, SEEDS[1])
        if other != ran:
            failures.append(f"the result depends on the seed: {describe(ran)} and {describe(other)}")
        failures += against_sparse(ran, frame, blood)
        if "expect" in case and not nested:
            failures += against_expectation(case["expect"], ran, frame)
        failures += (compare_nested if nested else compare_direct)(ran, frame, zig)
    return failures


# ------------------------------------------------------------------------- before fuzzing


def witness():
    """A value call that clears a slot of A and logs, a CREATE whose init code writes a slot, and
    a payment to ABSENT. Returns the first call's flag. Only the slot of A is listed."""
    body = cases.sstore(1, 0) + b"\x5f\x5f\xa0"
    init = cases.sstore(2, 6) + bytes.fromhex("60015ff3")  # deploys one zero byte
    code = cases.invoke(cases.CALL, cases.A, 7) + cases.create(init, 5) + b"\x50"
    code += cases.invoke(cases.CALL, cases.ABSENT, 3) + b"\x50"
    return cases.make(code + cases.RETURN_TOP, slots={(cases.A, 1): 7}, accounts=cases.coded(A=body))


def mutants(good):
    """Wrong versions of the witness's result. The comparison with Zig must notice each."""
    log, (made, paid), (fresh,) = good.logs[0], good.new_accounts, good.new_slots
    key = (cases.A, 1)

    def account(address, **change):
        return good._replace(accounts={**good.accounts, address: good.accounts[address]._replace(**change)})

    def without(address):
        kept = {a: x for a, x in good.accounts.items() if a != address}
        return good._replace(accounts=kept, new_accounts=tuple(a for a in good.new_accounts if a != address))

    def slot(at, value):
        new = good.new_slots if at in good.slots else (*good.new_slots, at)
        return good._replace(slots={**good.slots, at: value}, new_slots=new)

    invented = {**good.accounts, cases.ABSENT[::-1]: Account(1, 0, b"")}
    return {
        "status": good._replace(status=1),
        "gas + 1": good._replace(left=good.left + 1),
        "gas - 1": good._replace(left=good.left - 1),
        "refund + 1": good._replace(refund=good.refund + 1),
        "refund - 1": good._replace(refund=good.refund - 1),
        "gas + 1, refund - 1": good._replace(left=good.left + 1, refund=good.refund - 1),
        "gas - 1, refund + 1": good._replace(left=good.left - 1, refund=good.refund + 1),
        "output": good._replace(out=bytes(32)),
        "output length": good._replace(out=good.out + b"\x00"),
        "log dropped": good._replace(logs=()),
        "log repeated": good._replace(logs=(log, log)),
        "log from the caller": good._replace(logs=(log._replace(address=TARGET),)),
        "nested write lost": slot(key, 7),
        "nested write wrong": slot(key, 1),
        "caller balance": account(TARGET, balance=good.accounts[TARGET].balance + 1),
        "callee balance": account(cases.A, balance=good.accounts[cases.A].balance - 1),
        "creator nonce": account(TARGET, nonce=1),
        "callee code": account(cases.A, code=b""),
        "created balance": account(made, balance=0),
        "created nonce": account(made, nonce=2),
        "created code": account(made, code=b""),
        "created account missing": without(made),
        "unlisted recipient missing": without(paid),
        "unlisted recipient balance": account(paid, balance=4),
        "account invented": good._replace(
            accounts=invented, new_accounts=(*good.new_accounts, cases.ABSENT[::-1])),
        "unlisted write missing": good._replace(
            slots={at: x for at, x in good.slots.items() if at != fresh}, new_slots=()),
        "unlisted write wrong": slot(fresh, 7),
        "unlisted write invented": slot((cases.B, 1 << 200), 1),
        "unlisted write to the wrong account": good._replace(
            slots={(TARGET if at == fresh else at[0], at[1]): x for at, x in good.slots.items()},
            new_slots=((TARGET, fresh[1]),)),
    }


def misreports(good):
    """Records that change no state but that the ABI must leave out. `malformed` must notice each."""
    nobody, nowhere = cases.ABSENT[::-1], (cases.B, 1 << 200)
    return {
        "unlisted empty account": good._replace(
            accounts={**good.accounts, nobody: Account(0, 0, b"")}, new_accounts=(*good.new_accounts, nobody)),
        "unlisted zero slot": good._replace(slots={**good.slots, nowhere: 0}, new_slots=(*good.new_slots, nowhere)),
    }


def calibrate(blood, zig):
    """Prove on the real libraries that the right result passes and wrong ones do not."""
    case = witness()
    frames = [cases.frame(case, nested) for nested in (False, True)]
    good = [blood.execute(frame, SEEDS[0]) for frame in frames]
    for ran in good:
        counts = len(ran.logs), len(ran.new_accounts), len(ran.new_slots)
        if ran.status != 0 or not ran.refund or counts != (1, 2, 1):
            return [f"witness: Blood gave {describe(ran)}, so no fault could be injected"]
    compare = lambda results: compare_direct(results[0], frames[0], zig) + compare_nested(results[1], frames[1], zig)
    shape = lambda results: [f for ran, frame in zip(results, frames) for f in malformed(ran, frame)]
    failures = [f"witness: {f}" for f in compare(good) + shape(good)]
    for make, judge in ((mutants, compare), (misreports, shape)):
        wrong = [make(ran) for ran in good]
        failures += [
            f"an injected fault went unnoticed: {name}" for name in wrong[0] if not judge([w[name] for w in wrong])
        ]
    return failures


def depth(blood, zig):
    """The call depth limit. `zig` runs Cancun, where a transaction can carry enough gas.

    Cancun and Osaka price every opcode used here the same, and no case earns a refund.
    """
    failures = []
    for case in cases.depths():
        frame = cases.frame(case, False)
        ran = blood.execute(frame, SEEDS[0])
        left = se.settle(se.base_gas(frame.data, 0) + frame.gas, ran.left, ran.refund, 0)
        want = (ran.status == 0, left, ran.out, ran.logs, ke.settled(frame, ran))
        found = malformed(ran, frame) + against_expectation(case["expect"], ran, frame)
        found += differences("Cancun", want, zig.direct(frame, 0))
        failures += [f"{case['name']}: {f}" for f in found]
    return failures


def contract(blood):
    """Refusals and limits that only the Blood ABI defines. Returns what is wrong."""
    failures, fill = [], b"\xa5" * 1024
    writes = cases.sstore(1, 0)
    base = cases.frame(cases.make(b"\x00"), False)
    config = ce.pack_config(base, SEEDS[0])
    one = ke.pack_slots({(TARGET, 1): 7})
    size = len(ce.pack_accounts(base.accounts))

    def call(
        what, want, code=b"\x00", config=config, accounts=None, slots=one, caps=(1024, 1024, 64, 64), words=7, gas=400_000,
    ):
        """One call. `caps` are those of slots_out, accounts_out, logs_out and out.

        A refusal must change nothing but `meta`, and a revert nothing but `out` and `meta`.
        """
        packed = accounts if isinstance(accounts, bytes) else ce.pack_accounts({**base.accounts, **(accounts or {})})
        records = ctypes.create_string_buffer(slots + se.GUARD, len(slots) + len(se.GUARD))
        buffers = [ctypes.create_string_buffer(fill, 1024) for _ in caps]
        meta = (ctypes.c_uint64 * 9)(*[engines.UNWRITTEN] * 9)
        pairs = [x for buffer, cap in zip(buffers, caps) for x in (buffer, cap)]
        status = blood.exec_frame(
            code, len(code), b"", 0, gas, config, len(config), packed, len(packed),
            records, len(slots), *pairs, meta, words,
        )
        failures.extend(fuzz.status_failures(blood, what, status, want))
        if records.raw != slots + se.GUARD:
            failures.append(f"{what}: changed its input slots")
        if any(buffer.raw[cap:] != fill[cap:] for buffer, cap in zip(buffers, caps)):
            failures.append(f"{what}: wrote past the end of a buffer")
        kept = {0: [], 1: buffers[:3]}.get(want, buffers)
        if any(buffer.raw != fill for buffer in kept):
            failures.append(f"{what}: changed a buffer")
        if want == 1 and any(meta[2:7]):
            failures.append(f"{what}: left meta {list(meta)}")
        if want > 1:
            cleared = [0] * 7 if words == 7 else [engines.UNWRITTEN] * 7
            if list(meta) != [*cleared, engines.UNWRITTEN, engines.UNWRITTEN]:
                failures.append(f"{what}: left meta {list(meta)}")

    call("a plain STOP", 0)
    call("a revert after a write", 1, code=writes + cases.REVERT_WORD)
    call("a short config", 8, config=config[:-1])
    call("read_only = 2", 8, config=config[:16] + b"\x02" + config[17:])
    call("83 bytes of slots", 8, slots=one[:-1])
    call("a repeated slot", 8, slots=one + one)
    call("a repeated zero slot", 8, slots=ke.pack_slots({(TARGET, 2): 0}) * 2)
    call("one key of two accounts", 0, slots=one + ke.pack_slots({(cases.A, 1): 7}))
    call("a repeated account", 8, accounts=ce.pack_account(cases.A, Account(1, 1, b"")) * 2)
    call("a cut account", 8, accounts=ce.pack_account(cases.A, Account(1, 1, b""))[:-1])
    call("meta of length 6", 8, words=6)
    call("meta of length 8", 8, words=8)
    # SSTORE(1, 0) LOG0(0, 0) RETURN(0, 32): 25 bytes of logs and 32 of output.
    busy = writes + bytes.fromhex("5f5fa060205ff3")
    # The same after SSTORE(2, 5) and a payment to ABSENT: one unlisted record of each kind.
    wide = cases.sstore(2, 5) + cases.invoke(cases.CALL, cases.ABSENT, 1) + busy
    names = ("slots", "accounts", "logs", "output")
    for title, code, caps in (
        ("listed", busy, (84, size, 25, 32)), ("unlisted", wide, (168, size + 64, 25, 32)),
    ):
        call(f"{title} results that fit exactly", 0, code=code, caps=caps)
        for i, name in enumerate(names):
            short = tuple(cap - (i == j) for j, cap in enumerate(caps))
            call(f"{title} {name} one byte short", 8, code=code, caps=short)
    call("SSTORE in a static root", 10, code=writes, config=config[:16] + b"\x01" + config[17:])

    # Known unsupported targets end the whole run, from the root and from a nested frame,
    # and undo a write made before. The addresses just outside the ranges do not.
    designator = b"\xef\x01\x00" + cases.B
    refused = {f"precompile {n:#x}": n.to_bytes(20, "big") for n in (*range(1, 0x12), 0x100)}
    refused["delegated code"] = cases.C
    plain_targets = {f"address {n:#x}": n.to_bytes(20, "big") for n in (0, 0x12, 0xFF, 0x101)}
    for op in cases.CALL_OPS:
        for targets, want in ((refused, 9), (plain_targets, 0)):
            for name, target in targets.items():
                inner = writes + cases.invoke(op, target)
                listed = {cases.C: Account(0, 1, designator)}
                call(f"{op:#04x} to {name}", want, code=inner, accounts=listed)
                if want == 9:  # refused before its gas, which Blood cannot price in full
                    call(f"{op:#04x} to {name} with 20 gas", 9, code=cases.invoke(op, target), accounts=listed, gas=20)
                listed[cases.A] = Account(0, 1, inner)
                call(f"nested {op:#04x} to {name}", want, code=cases.invoke(cases.CALL, cases.A), accounts=listed)
    call("a delegated root", 9, accounts={TARGET: Account(0, 1, designator)})
    call("a designator as root code", 9, code=designator)
    for n in (1, 0x11, 0x100):
        call(f"root at precompile {n:#x}", 9, config=config[:17] + ce.word(n) + config[49:])
    return failures


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--blood-lib", type=Path, required=True)
    p.add_argument("--zig-lib", type=Path, required=True)
    p.add_argument("--seed", type=int, default=20261222)
    p.add_argument("--start", type=int, default=0, help="first seeded case index")
    p.add_argument("--count", type=int, default=10_000, help="seeded cases to run after the fixed ones")
    p.add_argument("--replay", type=Path, help="run the cases in this JSONL file and nothing else")
    p.add_argument("--out", type=Path, default=Path("blood-call-failures.jsonl"))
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
        if not stream or any(case.get("kind") != "call" for case in stream):
            p.error(f"{args.replay} must hold call cases and nothing else")
    else:
        seeded = (cases.generate(args.seed, i) for i in range(args.start, args.start + args.count))
        stream = itertools.chain(cases.fixed(), seeded)

    blood, zig, deep = ke.Blood(args.blood_lib), ke.Zig(args.zig_lib), ke.Zig(args.zig_lib, engines.CANCUN)
    problems = contract(blood) + calibrate(blood, zig) + depth(blood, deep)
    deep.close()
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
        "mode": "call",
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
