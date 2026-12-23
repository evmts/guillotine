#!/usr/bin/env python3
"""Differential fuzzer for blood_evm_exec_tx against guillotine_execute_tx in the Zig C ABI.

Compares whole transactions of type 0, 1 and 2: admission, success, gas, returned bytes,
logs, the created address, storage, balances, nonces and code. See TX.md.
"""
import argparse
import collections
import ctypes
import itertools
import json
import os
import platform
import sys
from pathlib import Path

import call_cases as cc
import call_engines as ke
import call_fuzz as kf
import ctx_engines as ce
import engines
import fuzz
import tx_cases as cases
import tx_engines as te
from ctx_engines import ORIGIN, TARGET, Account
from storage_fuzz import SEEDS

UNJUDGED = "Blood refused a transaction it should run: status"


def describe(result):
    return f"{type(result).__name__} {json.dumps({k: kf.plain(v) for k, v in result._asdict().items()})}"


# ------------------------------------------------------------------------------- judging


def may_burn(sent):
    """Whether a SELFDESTRUCT can destroy wei: a contract from this transaction naming itself."""
    codes = [x.code for x in sent.accounts.values()] + [sent.tx.data]
    return any(b"\xff" in code for code in codes)


def malformed(ran, sent):
    """Rules every admitted transaction obeys, whatever Zig says."""
    failures, tx = [], sent.tx

    def rule(holds, what):
        if not holds:
            failures.append(f"{what}: {describe(ran)}")

    least = cases.floor(tx.data)
    rule(ran.used + ran.left == tx.gas_limit, "gas used and left do not add up to the limit")
    rule(ran.used >= least, f"gas used is below the calldata floor {least}")
    rule(ran.refund * 5 <= ran.used + ran.refund, "the refund exceeds a fifth of the gas spent")
    # Every EIP-3529 refund is a multiple of 100, so any other amount has to be the cap.
    capped = ran.refund == (ran.used + ran.refund) // 5
    rule(ran.refund % 100 == 0 or capped or ran.used == least, "the refund is neither whole nor capped")
    if ran.status != 0:
        rule(not ran.refund and not ran.logs and ran.created is None, "a failure kept an effect")
        changed = any(value != sent.slots.get(at, 0) for at, value in ran.slots.items())
        rule(not changed, "a failure changed storage")
    if ran.status > 1:
        rule(ran.left == 0 and not ran.out, "a halt kept gas or output")
    made = cases.create_address(tx.sender, tx.nonce) if tx.create and ran.status == 0 else None
    rule(ran.created == made, f"the created address should be {made.hex() if made else None}")
    rule(made is None or not ran.out, "a creation returned output")
    sender = ran.accounts.get(tx.sender, Account(0, 0, b""))
    rule(sender.nonce == tx.nonce + 1, "the sender's nonce did not rise by one")
    # The base fee is burned, and nothing else disappears unless a contract burns it.
    total = lambda accounts: sum(x.balance for x in accounts.values())
    lost = total(sent.accounts) - ran.used * sent.world.base_fee - total(ran.accounts)
    rule(lost == 0 or (lost > 0 and may_burn(sent)), f"{lost} wei are unaccounted for")
    return failures


def against_zig(ran, got):
    """Name the fields that differ. `ran` is a result or status 11."""
    if got.error or ran.status == te.INVALID:
        if got.error and ran.status == te.INVALID:
            return []
        return [f"Blood returned status {ran.status}, Zig {'rejected it: ' + got.error if got.error else 'ran it'}"]
    want = (ran.status == 0, ran.left, ran.out, ran.logs, ran.created, te.nonzero(ran.slots), ke.nonempty(ran.accounts))
    names = te.Settled._fields[1:]
    return [
        f"{name}: Blood {kf.plain(a)}, Zig {kf.plain(b)}"
        for name, a, b in zip(names, want, got[1:])
        # Zig returns the deployed code of a creation. The accounts compare it.
        if a != b and not (name == "out" and ran.created and got.created)
    ]


def against_expectation(want, ran):
    """Compare with the fields a case states."""
    got = {
        "status": ran.status, "used": ran.used, "refund": ran.refund, "output_hex": ran.out.hex(),
        "created": ran.created.hex() if ran.created else None,
    }
    failures = [f"Blood {k} {got[k]} != expected {want[k]}" for k in got if k in want and got[k] != want[k]]
    for address, key, value in want.get("slots", ()):
        found = ran.slots.get((bytes.fromhex(address), int(key, 16)), 0)
        if found != int(value, 16):
            failures.append(f"Blood slot {address}:{key} is {found:#x} != expected {value}")
    for address, balance, nonce, code in want.get("accounts", ()):
        found = ran.accounts.get(bytes.fromhex(address), Account(0, 0, b""))
        if found != (int(balance, 16), nonce, bytes.fromhex(code)):
            failures.append(f"Blood account {address} is {kf.plain(found)} != expected {[balance, nonce, code]}")
    return failures


def check(case, blood, zig, tally=None):
    """Run one case on both engines and return what disagrees.

    A status 8 or 9 passes only in a case that names it. Such a case never counts as compared.
    """
    tally = collections.Counter() if tally is None else tally
    sent, want = cases.sent(case), case.get("expect", {})
    ran = blood.execute(sent, SEEDS[0])
    failures = against_expectation(want, ran)
    other = blood.execute(sent, SEEDS[1])
    if other != ran:
        failures.append(f"the result depends on the seed: {describe(ran)} and {describe(other)}")
    if "blood_only" in case:
        if want.get("status") not in te.REFUSALS:
            failures.append("a case that Zig cannot judge must expect a refusal")
        tally[f"blood_only_status_{ran.status}"] += 1
        return failures
    if ran.status not in te.RESULTS and ran.status != te.INVALID:
        tally["refused"] += 1
        return [*failures, f"{UNJUDGED} {ran.status}"]
    if ran.status in te.RESULTS:
        failures += malformed(ran, sent)
    got = zig.execute(sent, ran)
    if "zig_error" in case and got.error != case["zig_error"]:
        failures.append(f"Zig gave {got.error} != expected {case['zig_error']}")
    tally["compared_invalid" if got.error else "compared_success" if got.success else "compared_failure"] += 1
    return failures + against_zig(ran, got)


# ----------------------------------------------------------------------------- shrinking


def programs(case):
    """(hex program, function that puts another in its place) for the data and every code."""

    def data(code):
        return {**case, "tx": {**case["tx"], "data_hex": code}}

    def account(i, code):
        rows = list(case["accounts"])
        rows[i] = [*rows[i][:3], code]
        return {**case, "accounts": rows}

    yield case["tx"]["data_hex"], data
    for i, row in enumerate(case["accounts"]):
        yield row[3], lambda code, i=i: account(i, code)


def shrink(case, check_case):
    """Delete calldata and code while the engines still disagree about a transaction both accept."""

    def fails(smaller):
        if any(row[3].startswith("ef") for row in smaller["accounts"]):  # could become a delegation
            return False
        try:
            failures = check_case(smaller)
        except (RuntimeError, ValueError):  # a different fault than the one being shrunk
            return False
        return bool(failures) and not any(f.startswith(UNJUDGED) for f in failures)

    if "expect" in case or not fails(case):
        return case
    small = case
    for n in range(len(case["accounts"]) + 1):
        code = bytes.fromhex(list(programs(small))[n][0])
        size = max(1, len(code) // 2) if code else 0
        while size:
            at = 0
            while at < len(code):
                shorter = code[:at] + code[at + size :]
                candidate = list(programs(small))[n][1](shorter.hex())
                if fails(candidate):
                    small, code = candidate, shorter
                else:
                    at += size
            size //= 2
    return small if small is case else {**small, "original": case}


# ------------------------------------------------------------------------- before fuzzing


def witness(kind=2):
    """A value call that clears a slot and logs, a CREATE that writes one, and a payment to ABSENT."""
    return cases.from_call(kf.witness(), kind=kind, tip=1)


def mutants(good, sent):
    """Wrong versions of the witness's result."""
    made = next(a for a in good.accounts if a not in sent.accounts and good.accounts[a].code)
    log, key, coinbase = good.logs[0], (cc.A, 1), sent.world.coinbase

    def account(address, **change):
        return good._replace(accounts={**good.accounts, address: good.accounts[address]._replace(**change)})

    def paid(address, amount):
        return account(address, balance=good.accounts[address].balance + amount)

    without = lambda gone: {a: x for a, x in good.accounts.items() if a != gone}
    swapped = paid(coinbase, -1).accounts
    return {
        "reverted": good._replace(status=1),
        "halted": good._replace(status=2),
        "rejected": te.refused(te.INVALID),
        "gas + 1": good._replace(used=good.used + 1, left=good.left - 1),
        "gas - 1": good._replace(used=good.used - 1, left=good.left + 1),
        "gas used alone": good._replace(used=good.used + 1),
        "refund + 1": good._replace(refund=good.refund + 1),
        "refund - 1": good._replace(refund=good.refund - 1),
        "output": good._replace(out=bytes(32)),
        "output length": good._replace(out=good.out + b"\x00"),
        "log dropped": good._replace(logs=()),
        "log repeated": good._replace(logs=(log, log)),
        "log address": good._replace(logs=(log._replace(address=TARGET),)),
        "write lost": good._replace(slots={**good.slots, key: 7}),
        "write invented": good._replace(slots={**good.slots, (cc.B, 1): 1}),
        "sender overcharged": paid(ORIGIN, -1),
        "sender undercharged": paid(ORIGIN, 1),
        "sender nonce": account(ORIGIN, nonce=good.accounts[ORIGIN].nonce - 1),
        "coinbase not paid": good._replace(accounts=without(coinbase)),
        "coinbase paid the base fee": paid(coinbase, good.used * sent.world.base_fee),
        "tip paid to the sender": good._replace(
            accounts={**swapped, ORIGIN: swapped[ORIGIN]._replace(balance=swapped[ORIGIN].balance + 1)}),
        "callee balance": paid(cc.A, 1),
        "callee code": account(cc.A, code=b""),
        "created account missing": good._replace(accounts=without(made)),
        "created nonce": account(made, nonce=2),
        "created code": account(made, code=b""),
        "created address reported": good._replace(created=made),
        "created slot missing": good._replace(slots={at: x for at, x in good.slots.items() if at[0] != made}),
        "unlisted recipient missing": good._replace(accounts=without(cc.ABSENT)),
        "account invented": good._replace(accounts={**good.accounts, cc.ABSENT[::-1]: Account(0, 1, b"")}),
    }


def calibrate(blood, zig):
    """Prove on the real libraries that the right result passes and wrong ones do not."""
    failures = []
    for kind in (0, 1, 2):
        sent = cases.sent(witness(kind))
        good = blood.execute(sent, SEEDS[0])
        if good.status != 0 or not good.refund or len(good.logs) != 1 or sent.world.coinbase not in good.accounts:
            failures.append(f"type {kind} witness: Blood gave {describe(good)}, so no fault could be injected")
            continue

        def judge(ran):
            bad = malformed(ran, sent) if ran.status in te.RESULTS else []
            return bad + against_zig(ran, zig.execute(sent, ran))

        failures += [f"type {kind} witness: {f}" for f in judge(good)]
        failures += [
            f"an injected fault went unnoticed, type {kind}: {name}"
            for name, wrong in mutants(good, sent).items() if not judge(wrong)
        ]
    return failures


def splice(raw, at, new):
    return raw[:at] + new + raw[at + len(new) :]


def contract(blood):
    """Refusals, limits and traps that only the Blood ABI defines. Returns what is wrong."""
    failures = []
    fill = b"\xa5" * 1024
    # SSTORE(5, 0) LOG0(0, 0) RETURN(0, 32): 25 bytes of logs and 32 of output.
    code = cases.CLEAR_LOG + bytes.fromhex("60205ff3")
    case = cases.make(0, slots={(TARGET, 5): 3}, accounts=cases.with_code({TARGET: code}), access=())
    sent = cases.sent(case)
    good = {
        "block": te.pack_block(sent.world, SEEDS[0]), "tx": te.pack_tx(sent.tx),
        "accounts": ce.pack_accounts(sent.accounts), "slots": ke.pack_slots(sent.slots),
    }
    # The coinbase is not listed, so its tip adds one record.
    exact = {"slots_out": 84, "accounts_out": len(good["accounts"]) + 64, "logs_out": 25, "out": 32, "created_out": 20}
    roomy = {"slots_out": 1024, "accounts_out": 1024, "logs_out": 1024, "out": 1024, "created_out": 20}

    def call(what, want, room=roomy, words=9, null=None, **changed):
        """One call. A refusal must change nothing but `meta`."""
        inputs = []
        for name, raw in {**good, **changed}.items():
            inputs += [None if name == null else raw, len(raw)]
        buffers = {name: ctypes.create_string_buffer(fill, 1024) for name in roomy}
        meta = (ctypes.c_uint64 * 12)(*[engines.UNWRITTEN] * 12)
        pairs = [x for name in roomy for x in (buffers[name], room[name])]
        status = blood.exec_tx(*inputs, *pairs, meta, words)
        if null:
            return blood.last_trap()
        failures.extend(fuzz.status_failures(blood, what, status, want))
        if any(buffers[name].raw[room[name] :] != fill[room[name] :] for name in roomy):
            failures.append(f"{what}: wrote past the end of a buffer")
        if want in te.REFUSALS:
            if any(buffer.raw != fill for buffer in buffers.values()):
                failures.append(f"{what}: changed a buffer")
            head = [0] * 9 if words == 9 else [engines.UNWRITTEN] * 9
            if list(meta) != head + [engines.UNWRITTEN] * 3:
                failures.append(f"{what}: left meta {list(meta)}")
        elif buffers["created_out"].raw != fill and not meta[8]:
            failures.append(f"{what}: wrote an address without a creation")
        return None

    def tx(**changed):
        return te.pack_tx(sent.tx._replace(**changed))

    call("a plain call", 0)
    call("results that fit exactly", 0, room=exact)
    for name, size in exact.items():
        call(f"{name} one byte short", 8, room={**exact, name: size - 1})
    call("created_out of 21 bytes", 8, room={**exact, "created_out": 21})
    call("created_out of 0 bytes", 8, room={**exact, "created_out": 0})
    reverts = ce.pack_accounts(cases.with_code({TARGET: cases.CLEAR_LOG + bytes.fromhex("60205ffd")}))
    halts = ce.pack_accounts(cases.with_code({TARGET: cases.CLEAR_LOG + b"\xfe"}))
    for name, accounts, status, out in (("revert", reverts, 1, 32), ("halt", halts, 6, 0)):
        room = {**exact, "accounts_out": len(accounts) + 64, "logs_out": 0, "out": out}
        call(f"a {name} that fits exactly", status, room=room, accounts=accounts)
        for buffer in ("slots_out", "accounts_out", *(["out"] if out else [])):
            short = {**room, buffer: room[buffer] - 1}
            call(f"a {name} with {buffer} one byte short", 8, room=short, accounts=accounts)
    for words in (0, 8, 10):
        call(f"meta of {words} words", 8, words=words)

    block, plain = good["block"], good["tx"]
    call("an empty block", 8, block=b"")
    call("a cut block", 8, block=block[:-1])
    call("a long block", 8, block=block + b"\x00")
    call("257 block hashes", 8, block=splice(block, 164, b"\x01\x01") + bytes(32))
    call("no block hashes", 0, block=block[:164] + bytes(2))

    listed = te.pack_tx(sent.tx._replace(kind=1, access_list=((TARGET, (5, 5)), (TARGET, ()))))
    call("an access list with repeats", 0, tx=listed)
    call("an empty tx", 8, tx=b"")
    for size in range(1, len(listed)):
        call(f"a type 1 tx cut to {size} bytes", 8, tx=listed[:size])
    call("a long tx", 8, tx=plain + b"\x00")
    for at in (162, 166, 190):
        call(f"a huge count at {at}", 8, tx=splice(listed, at, b"\xff" * 4))
    for bit in range(2, 8):
        call(f"flag bit {bit}", 8, tx=splice(plain, 1, bytes([2 | 1 << bit])))
    call("a creation with a recipient", 8, tx=splice(plain, 1, b"\x03"))
    call("a chain id without its flag", 8, tx=splice(plain, 1, b"\x00"))
    call("a legacy access list", 8, tx=splice(listed, 0, b"\x00"))
    for kind in (0, 1):
        call(f"type {kind} with another tip cap", 8, tx=tx(kind=kind, max_priority=11))
    for kind in (1, 2):
        call(f"type {kind} without a chain id", 8, tx=tx(kind=kind, chain_id=None))
    for kind in (3, 4):
        call(f"type {kind}", 9, tx=tx(kind=kind))
        call(f"type {kind} and nothing else", 9, tx=bytes([kind]))
    for kind in (5, 0x7F, 0x80, 0xFF):
        call(f"type {kind}", 8, tx=tx(kind=kind))

    # The order of TX.md: malformed state before an invalid transaction, invalid before unsupported.
    late, precompile = tx(nonce=2), (1).to_bytes(20, "big")
    call("an invalid nonce", 11, tx=late)
    for what, changed in (
        ("a cut account", {"accounts": good["accounts"][:-1]}),
        ("a repeated account", {"accounts": good["accounts"] + ce.pack_account(TARGET, Account(0, 0, b""))}),
        ("a cut slot", {"slots": good["slots"][:-1]}),
        ("a repeated slot", {"slots": good["slots"] * 2}),
        ("a repeated zero slot", {"slots": ke.pack_slots({(TARGET, 2): 0}) * 2}),
    ):
        call(what, 8, **changed)
        call(f"{what} and an invalid nonce", 8, tx=late, **changed)
    call("a precompile", 9, tx=tx(to=precompile))
    call("a precompile and an invalid nonce", 11, tx=tx(to=precompile, nonce=2))

    # A NULL slice with a length traps, and a trapped export returns 0. If the flag never
    # changed, every trap check in the campaign would pass.
    for name in good:
        if not call(f"a NULL {name}", None, null=name):
            failures.append(f"a NULL {name} did not set blood_cdylib_last_trap()")
        call(f"a plain call after a NULL {name}", 0)
    return failures


def replayable(case):
    return isinstance(case, dict) and case.get("kind") == "tx"


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--blood-lib", type=Path, required=True)
    p.add_argument("--zig-lib", type=Path, required=True)
    p.add_argument("--seed", type=int, default=20261222)
    p.add_argument("--start", type=int, default=0, help="first seeded case index")
    p.add_argument("--count", type=int, default=10_000, help="seeded cases to run after the fixed ones")
    p.add_argument("--replay", type=Path, help="run the cases in this JSONL file and nothing else")
    p.add_argument("--out", type=Path, default=Path("blood-tx-failures.jsonl"))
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
        if not stream or not all(replayable(case) for case in stream):
            p.error(f"{args.replay} must hold tx cases and nothing else")
    else:
        seeded = (cases.generate(args.seed, i) for i in range(args.start, args.start + args.count))
        stream = itertools.chain(cases.fixed(), seeded)

    blood, zig = te.Blood(args.blood_lib), te.Zig(args.zig_lib)
    problems = contract(blood) + calibrate(blood, zig)
    for problem in problems:
        print(f"CONTRACT {problem}", file=sys.stderr)

    tally = collections.Counter()
    with open(args.out, "w") as log, open(flight, "wb", buffering=0) as current:

        def progress(case):
            line = json.dumps(case).encode() + b"\n"
            os.pwrite(current.fileno(), line, 0)
            os.ftruncate(current.fileno(), len(line))

        ran, failed = fuzz.campaign(
            stream,
            lambda case: check(case, blood, zig, tally),
            lambda case: shrink(case, lambda smaller: check(smaller, blood, zig)),
            log, args.max_failures, progress,
        )
    flight.unlink()
    zig.close()

    ok = not failed and not problems
    summary = {
        "ok": ok,
        "mode": "tx",
        "seed": None if args.replay else args.seed,
        "start": None if args.replay else args.start,
        "replay": str(args.replay) if args.replay else None,
        "cases_run": ran,
        "cases_failed": failed,
        # Runs by verdict. `blood_only` runs were not compared with Zig. A failing case adds one.
        "verdicts": dict(sorted(tally.items())),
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
