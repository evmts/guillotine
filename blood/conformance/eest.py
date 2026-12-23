#!/usr/bin/env python3
"""Runs the official Osaka state tests (EEST) through blood_evm_exec_tx.

The expected state root and logs hash come from the fixtures. This file computes the actual
ones from Blood's output with Python packages, not with Blood or Zig code. See README.md.
"""
import argparse
import collections
import ctypes
import importlib.metadata
import json
import platform
import re
import sys
import time
from collections import namedtuple
from pathlib import Path

import rlp
from eth_hash.auto import keccak
from eth_keys import keys
from eth_keys.exceptions import BadSignature
from rlp.exceptions import DecodingError
from trie import HexaryTrie

HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent
sys.path.insert(0, str(HERE.parent / "fuzz"))

import engines  # noqa: E402
import tx_engines as te  # noqa: E402
from call_engines import SLOT_BYTES  # noqa: E402
from ctx_engines import Account, Log, World, word  # noqa: E402

FETCH = REPO / "scripts" / "fetch-eest-fixtures.sh"
FIXTURES = REPO / ".cache" / "eest-fixtures" / "current" / "fixtures" / "state_tests"
PACKAGES = ("eth-hash", "eth-keys", "eth-utils", "pycryptodome", "rlp", "trie")

FORK = "Osaka"
UPDATE_FRACTION = 5_007_716  # EIP-7691, still in force when Osaka activates
PRECOMPILES = frozenset((*range(1, 0x12), 0x100))
SECP256K1_N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141
EMPTY = Account(0, 0, b"")

PASSED, FAILED, UNSUPPORTED, NOT_APPLICABLE = KINDS = ("passed", "failed", "unsupported", "not_applicable")
EMPTY_BY_FIXTURE = "the fixture decided whether an untouched empty account remains"
Verdict = namedtuple("Verdict", "kind reason detail", defaults=("", ""))


class FixtureError(Exception):
    """The fixture is malformed, contradicts itself or needs something this adapter lacks."""


class NotEncodable(Exception):
    """The signed transaction does not decode, or a field does not fit the Blood ABI."""


# ------------------------------------------------------------------------------- hashes


def trie_root(pairs):
    """The Merkle Patricia root of `pairs`, whose keys are used as they are."""
    trie = HexaryTrie({})
    for key, value in pairs.items():
        trie.set(key, value)
    return trie.root_hash


def state_root(accounts, slots):
    """The root of a state that holds exactly `accounts`. Zero slots are not in it."""
    storage = {address: {} for address in accounts}
    for (address, key), value in slots.items():
        if value:
            storage[address][keccak(word(key))] = rlp.encode(value)
    return trie_root({
        keccak(address): rlp.encode([x.nonce, x.balance, trie_root(storage[address]), keccak(x.code)])
        for address, x in accounts.items()
    })


def logs_hash(logs):
    return keccak(rlp.encode([[log.address, list(log.topics), log.data] for log in logs]))


def blob_base_fee(excess, fraction):
    """EIP-4844's fake_exponential(1, excess, fraction)."""
    total, term, i = 0, fraction, 1
    while term:
        total += term
        term = term * excess // (fraction * i)
        i += 1
    return total // fraction


def block_hashes(number):
    """State tests have no ancestors: by convention block n hashes to keccak256 of n in decimal."""
    return tuple(keccak(str(n).encode()) for n in range(number - 1, max(number - 257, -1), -1))


# ------------------------------------------------------------------------- transactions

FIELDS = {
    0: "nonce cap gas to value data v r s",
    1: "chain nonce cap gas to value data access v r s",
    2: "chain nonce tip cap gas to value data access v r s",
    3: "chain nonce tip cap gas to value data access blob_cap blobs v r s",
    4: "chain nonce tip cap gas to value data access authorizations v r s",
}
# `tx.sender` is None. `parity` is None when `v` is not a valid one.
Signed = namedtuple("Signed", "tx digest parity r s")


def integer(name, item, bits=None):
    if not isinstance(item, bytes) or item[:1] == b"\x00":
        raise NotEncodable(f"{name} is not an RLP integer")
    value = int.from_bytes(item, "big")
    if bits and value.bit_length() > bits:
        raise NotEncodable(f"{name} is wider than {bits} bits")
    return value


def raw_bytes(name, item, *sizes):
    if not isinstance(item, bytes) or (sizes and len(item) not in sizes):
        raise NotEncodable(f"{name} has the wrong shape")
    return item


def access_entries(items):
    entries = []
    if not isinstance(items, list):
        raise NotEncodable("access list has the wrong shape")
    for item in items:
        if not isinstance(item, list) or len(item) != 2 or not isinstance(item[1], list):
            raise NotEncodable("access list has the wrong shape")
        listed = tuple(int.from_bytes(raw_bytes("storage key", key, 32), "big") for key in item[1])
        entries.append((raw_bytes("listed address", item[0], 20), listed))
    return tuple(entries)


def decode_tx(raw):
    """Decode a signed transaction of type 0 to 4."""
    kind = 0 if raw[:1] >= b"\xc0" else raw[0] if raw else None
    if kind not in FIELDS or (kind == 0 and raw[0] == 0):
        raise NotEncodable("unknown transaction type")
    try:
        items = rlp.decode(raw[1:] if kind else raw)
    except DecodingError as error:
        raise NotEncodable("transaction is not valid RLP") from error
    names = FIELDS[kind].split()
    if not isinstance(items, list) or len(items) != len(names):
        raise NotEncodable("transaction has the wrong number of fields")
    f = dict(zip(names, items))
    v, r, s = (integer(name, f[name]) for name in "vrs")
    if kind:
        chain_id, parity = integer("chain id", f["chain"], 64), v if v < 2 else None
        digest = keccak(raw[:1] + rlp.encode(items[:-3]))
    elif v >= 35:  # EIP-155
        chain_id, parity = (v - 35) // 2, (v - 35) % 2
        digest = keccak(rlp.encode([*items[:-3], chain_id, 0, 0]))
        if chain_id >> 64:
            raise NotEncodable("chain id is wider than 64 bits")
    else:
        chain_id, parity = None, v - 27 if v in (27, 28) else None
        digest = keccak(rlp.encode(items[:-3]))
    to = raw_bytes("recipient", f["to"], 0, 20)
    cap = integer("fee cap", f["cap"], 256)
    tx = te.Tx(
        kind=kind, create=not to, sender=None, to=to, nonce=integer("nonce", f["nonce"], 64),
        gas_limit=integer("gas limit", f["gas"], 64), chain_id=chain_id, value=integer("value", f["value"], 256),
        max_fee=cap, max_priority=integer("tip cap", f["tip"], 256) if "tip" in f else cap,
        data=raw_bytes("data", f["data"]), access_list=access_entries(f.get("access", [])),
    )
    return Signed(tx, digest, parity, r, s)


def recover(signed):
    """The sender's address, or None if the signature is invalid (EIP-2 included)."""
    if signed.parity not in (0, 1) or not 0 < signed.r < SECP256K1_N or not 0 < signed.s <= SECP256K1_N // 2:
        return None
    try:
        signature = keys.Signature(vrs=(signed.parity, signed.r, signed.s))
        return signature.recover_public_key_from_msg_hash(signed.digest).to_canonical_address()
    except BadSignature:
        return None


def sign(key, kind, fields, chain_id):
    """Encode and sign `fields`, everything before the signature. For the self-check and tests."""
    prefix = bytes([kind]) if kind else b""
    replay = [chain_id, 0, 0] if kind == 0 and chain_id is not None else []
    signature = keys.PrivateKey(key).sign_msg_hash(keccak(prefix + rlp.encode([*fields, *replay])))
    v = signature.v if kind else signature.v + (27 if chain_id is None else 35 + 2 * chain_id)
    return prefix + rlp.encode([*fields, v, signature.r, signature.s])


# ----------------------------------------------------------------------------- fixtures


def digits(text):
    if not isinstance(text, str) or text[:2] != "0x":
        raise FixtureError(f"{text!r} is not a 0x string")
    return text[2:]


def number(text):
    return int(digits(text) or "0", 16)


def unhex(text, size=None):
    raw = bytes.fromhex(digits(text))
    if size is not None and len(raw) != size:
        raise FixtureError(f"{text} is not {size} bytes")
    return raw


def parse_state(state):
    """(accounts, nonzero slots) of a fixture's `pre` or `state` object."""
    accounts, slots = {}, {}
    for name, x in state.items():
        address = unhex(name, 20)
        accounts[address] = Account(number(x["balance"]), number(x["nonce"]), unhex(x["code"]))
        slots.update({(address, number(key)): number(value) for key, value in x["storage"].items()})
    return accounts, te.nonzero(slots)


def parse_world(env, config):
    block = number(env["currentNumber"])
    fraction = config.get("blobSchedule", {}).get(FORK, {}).get("baseFeeUpdateFraction", hex(UPDATE_FRACTION))
    return World(
        number=block, timestamp=number(env["currentTimestamp"]), gas_limit=number(env["currentGasLimit"]),
        chain_id=number(config["chainid"]), coinbase=unhex(env["currentCoinbase"], 20),
        base_fee=number(env["currentBaseFee"]), prev_randao=number(env["currentRandom"]),
        blob_base_fee=blob_base_fee(number(env["currentExcessBlobGas"]), number(fraction)),
        block_hashes=block_hashes(block), blob_hashes=(), gas_price=None,  # those two belong to frames
    )


def check_template(tx, sender, template, indexes):
    """The JSON fields must describe the transaction that was signed."""
    at = indexes["data"]
    listed = (template.get("accessLists") or [None] * (at + 1))[at] or []
    want = {
        "nonce": number(template["nonce"]),
        "gas_limit": number(template["gasLimit"][indexes["gas"]]),
        "value": number(template["value"][indexes["value"]]),
        "data": unhex(template["data"][at]),
        "to": unhex(template["to"], 20) if template["to"] else b"",
        "access_list": tuple(
            (unhex(x["address"], 20), tuple(number(key) for key in x["storageKeys"])) for x in listed),
    }
    if tx.kind < 2:
        want["max_fee"] = number(template["gasPrice"])
    else:
        want["max_fee"] = number(template["maxFeePerGas"])
        want["max_priority"] = number(template["maxPriorityFeePerGas"])
    wrong = [name for name, value in want.items() if getattr(tx, name) != value]
    if "sender" in template and unhex(template["sender"], 20) != sender:
        wrong.append("sender")
    if wrong:
        raise FixtureError(f"txbytes and the JSON transaction disagree on: {', '.join(wrong)}")


# ------------------------------------------------------------------------------ judging


class Blood(te.Blood):
    """`tx_engines.Blood` with state buffers that also hold a large prestate."""

    def execute(self, sent, seed):
        sizes = (SLOT_BYTES * len(sent.slots), sum(64 + len(x.code) for x in sent.accounts.values()))
        for i, size in enumerate(sizes):  # slots_out, then accounts_out
            if self.buffers[i][1] < size + SPARE:
                cap = 2 * (size + SPARE)
                self.buffers[i] = ctypes.create_string_buffer(cap + len(te.GUARD)), cap
        return super().execute(sent, seed)


# Room for new records. One transaction has at most 2^24 gas, a new slot costs 20,000 of it
# for 84 bytes, and deployed code 200 a byte, so either kind stays below 100 KB.
SPARE = 1 << 19


def surviving(sent, ran, post):
    """(accounts in the state trie after the transaction, whether the fixture had to decide one).

    An empty account leaves the trie when a transaction touches it (EIP-161). Blood reports
    contents, not touches. That matters only for an account that was empty and still is, and
    there the fixture's own poststate says whether it remains.
    """
    holders = {address for (address, _), value in ran.slots.items() if value}
    kept = {a: x for a, x in ran.accounts.items() if x != EMPTY}
    kept.update({a: ran.accounts.get(a, EMPTY) for a in holders})
    unsure = [a for a, x in sent.accounts.items() if x == EMPTY and a not in kept]
    if unsure:
        if "state" not in post:
            raise FixtureError("an empty account may remain, and the fixture has no `state` to tell")
        listed = {unhex(name, 20) for name in post["state"]}
        kept.update({a: EMPTY for a in unsure if a in listed})
    return kept, bool(unsure)


def differences(accounts, slots, post, limit=5):
    """The first differences from the fixture's `state`, for people. The root decides."""
    if "state" not in post:
        return []
    want, want_slots = parse_state(post["state"])
    found = []
    for a in sorted({*want, *accounts}):
        if a not in want or a not in accounts:
            found.append(f"0x{a.hex()} {'is missing' if a in want else 'should not exist'}")
            continue
        for name in Account._fields:
            got, expected = getattr(accounts[a], name), getattr(want[a], name)
            if got != expected:
                show = (lambda x: f"{len(x)} bytes 0x{x[:32].hex()}") if name == "code" else str
                found.append(f"0x{a.hex()} {name} is {show(got)}, expected {show(expected)}")
    for a, key in sorted({*want_slots, *te.nonzero(slots)}):
        got, expected = slots.get((a, key), 0), want_slots.get((a, key), 0)
        if got != expected:
            found.append(f"0x{a.hex()} slot {key:#x} is {got:#x}, expected {expected:#x}")
    return found[:limit]


def judge_state(accounts, slots, logs, post):
    """What differs from the fixture's state root and logs hash."""
    wrong = []
    root, logged = state_root(accounts, slots), logs_hash(logs)
    if root != unhex(post["hash"], 32):
        wrong += [f"state root 0x{root.hex()}, expected {post['hash']}", *differences(accounts, slots, post)]
    if logged != unhex(post["logs"], 32):
        wrong.append(f"logs hash 0x{logged.hex()}, expected {post['logs']}")
    return wrong


def judge_receipt(ran, receipt):
    wrong = []
    if "status" in receipt:
        status = receipt["status"]
        success = status if isinstance(status, bool) else number(status) != 0
        if success != (ran.status == 0):
            wrong.append(f"status {ran.status}, expected {'success' if success else 'failure'}")
    if "cumulativeGasUsed" in receipt and number(receipt["cumulativeGasUsed"]) != ran.used:
        wrong.append(f"gas used {ran.used}, expected {number(receipt['cumulativeGasUsed'])}")
    return wrong


def why_unsupported(sent):
    def delegated(address):
        code = sent.accounts.get(address, EMPTY).code
        return len(code) == 23 and code.startswith(b"\xef\x01\x00")

    tx = sent.tx
    if tx.kind > 2:
        return f"type {tx.kind}"
    if delegated(tx.sender):
        return "delegated sender"
    if not tx.create and int.from_bytes(tx.to, "big") in PRECOMPILES:
        return "precompile recipient"
    if not tx.create and delegated(tx.to):
        return "delegated recipient"
    return "during execution"


def judge(blood, test, post, seed):
    """Run one Osaka `post` entry. Raises for a bad fixture or an engine fault."""
    expected = post.get("expectException")
    try:
        signed = decode_tx(unhex(post["txbytes"]))
    except NotEncodable as error:
        if not expected:
            raise FixtureError(f"a valid transaction cannot be sent: {error}") from error
        return Verdict(NOT_APPLICABLE, f"{error} ({expected})")
    sender = recover(signed)
    if sender is None:
        if "TransactionException.INVALID_SIGNATURE_VRS" not in (expected or "").split("|"):
            raise FixtureError(f"the signature is invalid, but the fixture expects {expected or 'success'}")
        return Verdict(NOT_APPLICABLE, f"invalid signature ({expected})")
    check_template(signed.tx, sender, test["transaction"], post["indexes"])
    world = parse_world(test["env"], test["config"])
    sent = te.Sent(signed.tx._replace(sender=sender), world, *parse_state(test["pre"]))
    ran = blood.execute(sent, seed)

    if sent.tx.kind > 2 or (ran.status == 9 and not expected):
        if ran.status != 9:
            return Verdict(FAILED, "wrong verdict", f"status {ran.status} for type {sent.tx.kind}, expected 9")
        return Verdict(UNSUPPORTED, why_unsupported(sent))
    if expected:
        if ran.status != te.INVALID:
            return Verdict(FAILED, "invalid transaction accepted", f"status {ran.status}, expected {expected}")
        wrong = judge_state(sent.accounts, sent.slots, (), post)
        return Verdict(FAILED, "wrong result", "; ".join(wrong)) if wrong else Verdict(PASSED)
    if ran.status not in te.RESULTS:
        return Verdict(FAILED, "valid transaction refused", f"status {ran.status}")
    accounts, by_fixture = surviving(sent, ran, post)
    wrong = judge_receipt(ran, post.get("receipt") or {}) + judge_state(accounts, ran.slots, ran.logs, post)
    if wrong:
        return Verdict(FAILED, "wrong result", "; ".join(wrong))
    return Verdict(PASSED, EMPTY_BY_FIXTURE if by_fixture else "")


# --------------------------------------------------------------------------- self-check

WITNESS_KEY = b"\x45" * 32
WITNESS_SENDER = keys.PrivateKey(WITNESS_KEY).public_key.to_canonical_address()
WITNESS_TARGET, WITNESS_COINBASE = b"\xaa" * 20, b"\xcc" * 20
# PUSH1 1, PUSH0, SSTORE, PUSH0, PUSH0, LOG0, STOP: 3 + 2 + 22,100 + 2 + 2 + 375 gas.
WITNESS_CODE = bytes.fromhex("60015f555f5fa000")
WITNESS_GAS = 21_000 + 22_484
WITNESS_FUNDS = 10**18


def as_json(accounts, slots):
    return {
        "0x" + a.hex(): {
            "nonce": hex(x.nonce), "balance": hex(x.balance), "code": "0x" + x.code.hex(),
            "storage": {hex(key): hex(value) for (owner, key), value in slots.items() if owner == a},
        }
        for a, x in accounts.items()
    }


def witness_poststate(sender):
    """(accounts, slots, logs) after `witness`: price 9 is base fee 7 plus tip 2, and value is 5."""
    accounts = {
        sender: Account(WITNESS_FUNDS - 9 * WITNESS_GAS - 5, 1, b""),
        WITNESS_TARGET: Account(5, 1, WITNESS_CODE),
        WITNESS_COINBASE: Account(2 * WITNESS_GAS, 0, b""),
    }
    return accounts, {(WITNESS_TARGET, 0): 1}, (Log(WITNESS_TARGET, (), b""),)


def witness(to=WITNESS_TARGET, nonce=0):
    """A fixture whose result is worked out by hand: a type 2 call that stores and logs."""
    pre = {WITNESS_SENDER: Account(WITNESS_FUNDS, 0, b""), WITNESS_TARGET: Account(0, 1, WITNESS_CODE)}
    accounts, slots, logs = witness_poststate(WITNESS_SENDER)
    raw = sign(WITNESS_KEY, 2, [1, nonce, 2, 20, 100_000, to, 5, b"", []], 1)
    return {
        "env": {
            "currentCoinbase": "0x" + WITNESS_COINBASE.hex(), "currentGasLimit": "0x1c9c380",
            "currentNumber": "0x1", "currentTimestamp": "0x3e8", "currentBaseFee": "0x7",
            "currentRandom": "0x" + word(0x20000).hex(), "currentExcessBlobGas": "0x0",
        },
        "config": {"chainid": "0x1"},
        "pre": as_json(pre, {}),
        "transaction": {
            "nonce": hex(nonce), "maxPriorityFeePerGas": "0x2", "maxFeePerGas": "0x14", "gasLimit": ["0x186a0"],
            "to": "0x" + to.hex(), "value": ["0x5"], "data": ["0x"], "accessLists": [[]],
            "sender": "0x" + WITNESS_SENDER.hex(),
        },
        "post": {FORK: [{
            "hash": "0x" + state_root(accounts, slots).hex(), "logs": "0x" + logs_hash(logs).hex(),
            "txbytes": "0x" + raw.hex(), "indexes": {"data": 0, "gas": 0, "value": 0},
            "state": as_json(accounts, slots),
            "receipt": {"status": True, "cumulativeGasUsed": hex(WITNESS_GAS)},
        }]},
    }


def invalid_witness():
    """The same call with a nonce one too high, which must leave the prestate alone."""
    fixture = witness(nonce=1)
    accounts, slots = parse_state(fixture["pre"])
    entry = fixture["post"][FORK][0]
    del entry["receipt"]
    entry.update({
        "hash": "0x" + state_root(accounts, slots).hex(), "logs": "0x" + logs_hash(()).hex(),
        "state": fixture["pre"], "expectException": "TransactionException.NONCE_MISMATCH_TOO_HIGH",
    })
    return fixture


def self_check(blood):
    """Prove on the real library that right expectations pass and wrong ones do not."""
    problems, bad = [], "0x" + "11" * 32

    def expect(what, kind, fixture, **change):
        entry = {**fixture["post"][FORK][0], **change}
        try:
            got = judge(blood, fixture, entry, bytes(16))
        except Exception as error:  # reported below, and any problem stops the run
            got = Verdict(type(error).__name__, detail=str(error))
        if got.kind != kind:
            problems.append(f"{what}: {kind} expected, got {got.kind} {got.reason} {got.detail}")

    good, late = witness(), invalid_witness()
    expect("a call", PASSED, good)
    expect("a call with another state root", FAILED, good, hash=bad)
    expect("a call with another logs hash", FAILED, good, logs=bad)
    expect("a call with another gas", FAILED, good, receipt={"cumulativeGasUsed": hex(WITNESS_GAS - 1)})
    expect("a call that should be invalid", FAILED, good, expectException="TransactionException.NONCE_IS_MAX")
    expect("an invalid nonce", PASSED, late)
    expect("an invalid nonce with another state root", FAILED, late, hash=bad)
    expect("an invalid nonce that should be valid", FAILED, late, expectException=None)
    expect("a call to a precompile", UNSUPPORTED, witness(to=word(4)[12:]))
    return problems


# --------------------------------------------------------------------------------- runs


def pinned_release():
    """(tag, SHA-256) that scripts/fetch-eest-fixtures.sh pins."""
    text = FETCH.read_text()
    found = [re.search(rf'^{name}="([^"]+)"$', text, re.MULTILINE) for name in ("PINNED_TAG", "PINNED_SHA256")]
    if not all(found):
        raise RuntimeError(f"{FETCH} does not define PINNED_TAG and PINNED_SHA256")
    return tuple(match[1] for match in found)


def read_stamp(root):
    """What the fetch script recorded beside `fixtures/state_tests`, or None."""
    path = root.parent.parent / "STAMP"
    if not path.is_file():
        return None
    return dict(line.split("=", 1) for line in path.read_text().splitlines() if "=" in line)


def select(root, paths):
    """The sorted fixture files below `paths`, which are relative to `root`."""
    files = set()
    for name in paths:
        path = (root / name).resolve()
        if not path.is_relative_to(root):
            raise ValueError(f"{name} is outside {root}")
        found = [path] if path.is_file() and path.suffix == ".json" else list(path.rglob("*.json"))
        if not found:
            raise ValueError(f"{name} has no JSON fixture below {root}")
        files.update(found)
    return sorted(files)


Entry = namedtuple("Entry", "case fork test post")


def read_entries(file, name):
    """Every (test, fork, index) of a fixture file. A part that cannot be read is an Exception."""
    try:
        tests = json.loads(file.read_text())
        if not isinstance(tests, dict) or not tests:
            raise FixtureError("the file is not an object of tests")
    except (ValueError, FixtureError) as error:
        yield Entry(name, FORK, None, error)
        return
    for title, test in tests.items():
        case = f"{name}::{title}"
        forks = test.get("post") if isinstance(test, dict) else None
        if not isinstance(forks, dict) or not forks:
            yield Entry(case, FORK, None, FixtureError("the test has no `post` object"))
            continue
        for fork, posts in forks.items():
            if not isinstance(posts, list) or not posts:
                yield Entry(f"{case}[{fork}]", FORK, None, FixtureError(f"`post.{fork}` has no entries"))
                continue
            for i, post in enumerate(posts):
                yield Entry(f"{case}[{fork}/{i}]", fork, test, post)


class Tally:
    def __init__(self):
        self.directories = {}
        self.reasons = {kind: collections.Counter() for kind in KINDS}
        self.rejections = collections.Counter()
        self.failures = []
        self.deselected = self.osaka = 0
        self.complete = True

    def add(self, directory, entry, verdict):
        counts = self.directories.setdefault(directory, dict.fromkeys(KINDS, 0))
        counts[verdict.kind] += 1
        if verdict.reason:
            self.reasons[verdict.kind][verdict.reason] += 1
        if verdict.kind == FAILED:
            self.failures.append({"case": entry.case, "reason": verdict.reason, "detail": verdict.detail})
        elif verdict.kind == PASSED and entry.post.get("expectException"):
            self.rejections[entry.post["expectException"]] += 1

    def totals(self):
        return {kind: sum(counts[kind] for counts in self.directories.values()) for kind in KINDS}


def verdict_of(blood, entry, flight):
    if entry.fork != FORK:
        return Verdict(NOT_APPLICABLE, f"fork {entry.fork}")
    # A native crash ends this process, so the case in flight is on disk before it runs.
    flight.write_text(entry.case + "\n")
    try:
        if isinstance(entry.post, Exception):
            raise entry.post
        return judge(blood, entry.test, entry.post, keccak(entry.case.encode())[:16])
    except Exception as error:  # one bad case must neither end the run nor go uncounted
        return Verdict(FAILED, type(error).__name__, str(error))


def campaign(blood, root, files, match, limit, flight):
    tally = Tally()
    for file in files:
        name = file.relative_to(root)
        for entry in read_entries(file, name.as_posix()):
            if match and match not in entry.case:
                tally.deselected += 1
                continue
            if entry.fork == FORK:
                if limit and tally.osaka == limit:
                    tally.complete = False
                    return tally
                tally.osaka += 1
            tally.add(name.parent.as_posix(), entry, verdict_of(blood, entry, flight))
    return tally


def show(report):
    rows = [*report["directories"].items(), ("TOTAL", report["totals"])]
    width = max(len(name) for name, _ in rows)
    print(f"{'directory':{width}}" + "".join(f" {kind:>14}" for kind in KINDS))
    for name, counts in rows:
        print(f"{name:{width}}" + "".join(f" {counts[kind]:>14}" for kind in KINDS))
    for failure in report["failures"][:20]:
        print(f"FAILED {failure['case']}: {failure['reason']}: {failure['detail']}")
    if len(report["failures"]) > 20:
        print(f"... and {len(report['failures']) - 20} more failures in the report")
    if not report["complete"]:
        print("INCOMPLETE: --limit stopped this run")
    if not report["totals"][PASSED]:
        print("NOT OK: nothing passed")


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("paths", nargs="*", default=["."], help="directories or files below --fixtures (default: all)")
    p.add_argument("--blood-lib", type=Path, required=True)
    p.add_argument("--revision", required=True, help="source revision of the library, recorded in the report")
    p.add_argument("--report", type=Path, required=True, help="JSON report to write")
    p.add_argument("--fixtures", type=Path, default=FIXTURES, help="the state_tests directory")
    p.add_argument("--match", help="run only cases whose <file>::<test>[<fork>/<index>] contains this text")
    p.add_argument("--limit", type=int, help="stop after this many Osaka cases")
    p.add_argument("--allow-unpinned", action="store_true", help="accept fixtures of another release")
    args = p.parse_args(argv)
    if args.limit is not None and args.limit < 1:
        p.error("--limit must be at least 1")
    root = args.fixtures.resolve()
    if not root.is_dir():
        p.error(f"{args.fixtures} is not a directory; run scripts/fetch-eest-fixtures.sh")
    release = read_stamp(root)
    pinned = release is not None and (release.get("tag"), release.get("sha256")) == pinned_release()
    if not pinned and not args.allow_unpinned:
        p.error(f"{root} is not the release that {FETCH.name} pins (its STAMP: {release})")
    try:
        files = select(root, args.paths)
    except ValueError as error:
        p.error(str(error))

    started = time.monotonic()
    blood = Blood(args.blood_lib)
    problems = self_check(blood)
    if problems:
        for problem in problems:
            print(f"SELF-CHECK {problem}", file=sys.stderr)
        return 1
    flight = Path(f"{args.report}.inflight")
    tally = campaign(blood, root, files, args.match, args.limit, flight)
    flight.unlink(missing_ok=True)

    totals = tally.totals()
    report = {
        # Nothing failed and something passed. The gate in README.md asks for more.
        "ok": totals[FAILED] == 0 and totals[PASSED] > 0,
        "complete": tally.complete,
        "whole_tree": len(files) == len(select(root, ["."])) and not args.match,
        "pinned": pinned,
        "release": release,
        "fork": FORK,
        "paths": args.paths,
        "match": args.match,
        "limit": args.limit,
        "files": len(files),
        "deselected": tally.deselected,
        "totals": totals,
        "directories": dict(sorted(tally.directories.items())),
        "reasons": {kind: dict(counts.most_common()) for kind, counts in tally.reasons.items()},
        "rejections": dict(tally.rejections.most_common()),
        "failures": tally.failures,
        "seconds": round(time.monotonic() - started, 1),
        "revision": args.revision,
        "command": sys.argv if argv is None else argv,
        "blood_lib": engines.artifact(args.blood_lib),
        "packages": {name: importlib.metadata.version(name) for name in PACKAGES},
        "python": platform.python_version(),
        "platform": platform.platform(),
    }
    args.report.write_text(json.dumps(report, indent=2) + "\n")
    show(report)
    return 0 if report["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
