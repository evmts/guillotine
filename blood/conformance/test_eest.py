#!/usr/bin/env python3
"""Checks of the EEST adapter itself. No native library or fixture download is needed.

The published vectors test the hash, trie, RLP and signature code. The other tests ask one
question: would the adapter notice if Blood, a fixture or the selection were wrong?
"""
import contextlib
import copy
import ctypes
import io
import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import rlp

import eest
import storage_cases as sc  # a second, separately written Keccak-256
import tx_engines as te
from eest import FAILED, NOT_APPLICABLE, PASSED, UNSUPPORTED, Account

EMPTY_TRIE = "56e81f171bcc55a6ff8345e692c0f86e5b48e01b996cadc001622fb5e363b421"
SEED = bytes(16)


def truth(sent):
    """What Osaka makes of the witness, worked out by hand in `eest.witness`."""
    if sent.tx.kind > 2 or int.from_bytes(sent.tx.to, "big") in eest.PRECOMPILES:
        return te.refused(9)
    if sent.tx.nonce != 0:
        return te.refused(te.INVALID)
    accounts, slots, logs = eest.witness_poststate(sent.tx.sender)
    return te.Outcome(0, eest.WITNESS_GAS, sent.tx.gas_limit - eest.WITNESS_GAS, 0, b"", logs, slots, accounts, None)


class FakeBlood:
    def __init__(self, result=truth):
        self.result, self.sent = result, []

    def execute(self, sent, seed):
        self.sent.append(sent)
        return self.result(sent)


def parts(fixture):
    return fixture, fixture["post"]["Osaka"][0]


def judge(fixture, result=truth):
    return eest.judge(FakeBlood(result), *parts(fixture), SEED)


def resign(fixture, kind, fields, chain_id=1):
    """Put another signed transaction in a fixture, leaving the JSON fields alone."""
    fixture["post"]["Osaka"][0]["txbytes"] = "0x" + eest.sign(eest.WITNESS_KEY, kind, fields, chain_id).hex()
    return fixture


class Oracles(unittest.TestCase):
    def test_keccak_matches_a_second_implementation(self):
        empty = "c5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470"
        self.assertEqual(eest.keccak(b"").hex(), empty)
        for size in (*range(0, 300), 1_000):
            data = bytes(i * 7 % 256 for i in range(size))
            self.assertEqual(eest.keccak(data), sc.keccak256(data), size)

    def test_published_trie_roots(self):
        """From ethereum/tests, TrieTests/trieanyorder.json."""
        self.assertEqual(eest.trie_root({}).hex(), EMPTY_TRIE)
        dogs = {b"doe": b"reindeer", b"dog": b"puppy", b"dogglesworth": b"cat"}
        puppy = {b"do": b"verb", b"horse": b"stallion", b"doge": b"coin", b"dog": b"puppy"}
        for pairs, root in (
            (dogs, "8aad789dff2f538bca5d8ea56e8abe10f4c7ba3a5dea95fea4cd6e7c3a1168d3"),
            (puppy, "5991bb8c6514148a29db676a14ac506cd2cd5775ace63c30a4fe457715e9ac84"),
        ):
            self.assertEqual(eest.trie_root(pairs).hex(), root)
            self.assertEqual(eest.trie_root(dict(reversed(pairs.items()))).hex(), root)

    def test_state_root_of_one_account_by_hand(self):
        """A trie with one key is one leaf: [0x20 then the path, value]."""

        def leaf(key, value):
            return eest.keccak(rlp.encode([b"\x20" + eest.keccak(key), value]))

        address, code = b"\x42" * 20, b"\x5f"
        storage = leaf((3).to_bytes(32, "big"), rlp.encode(0x1234))
        account = rlp.encode([7, 1_000, storage, eest.keccak(code)])
        got = eest.state_root({address: Account(1_000, 7, code)}, {(address, 3): 0x1234, (address, 4): 0})
        self.assertEqual(got, leaf(address, account))

    def test_logs_hash(self):
        empty = "1dcc4de8dec75d7aab85b567b6ccd41ad312451b948a7413f0a142fd40d49347"
        self.assertEqual(eest.logs_hash(()).hex(), empty)
        log = eest.Log(b"\x01" * 20, (b"\x02" * 32,), b"\x03")
        payload = b"\x94" + b"\x01" * 20 + b"\xe1\xa0" + b"\x02" * 32 + b"\x03"
        by_hand = b"\xf8\x3a\xf8\x38" + payload
        self.assertEqual(len(payload), 0x38)
        self.assertEqual(eest.logs_hash((log,)), eest.keccak(by_hand))

    def test_blob_base_fee_reference_points(self):
        for excess, fee in ((0, 1), (2_314_057, 1), (2_314_058, 2), (10 << 20, 23)):
            self.assertEqual(eest.blob_base_fee(excess, 3_338_477), fee)

    def test_block_hashes_are_newest_first(self):
        self.assertEqual(eest.block_hashes(0), ())
        self.assertEqual(
            eest.block_hashes(1)[0].hex(), "044852b2a670ade5407e78fb2863c51de9fcb96542a07186fe3aeda6bb8a116d")
        many = eest.block_hashes(1_000)
        self.assertEqual((len(many), many[0], many[255]), (256, eest.keccak(b"999"), eest.keccak(b"744")))


class Transactions(unittest.TestCase):
    TO = b"\x35" * 20

    def test_eip_155_example(self):
        raw = bytes.fromhex(
            "f86c098504a817c800825208943535353535353535353535353535353535353535880de0b6b3a764000080"
            "25a028ef61340bd939bc2195fe537567866003e1a15d3c71ff63e1590620aa636276"
            "a067cbe9d8997f761aecb703304b3800ccf555c9f3dc64214b297fb1966a3b6d83")
        got = eest.decode_tx(raw)
        self.assertEqual(
            got.digest.hex(), "daf5a779ae972f972197303d7b574746c7ef83eadac0f2791ad23db92e4c8e53")
        self.assertEqual(eest.recover(got).hex(), "9d8a62f656a8d1615c1294fd71e9cfb3e4855a4f")
        price = 20 * 10**9
        self.assertEqual(
            got.tx, te.Tx(0, False, None, self.TO, 9, 21_000, 1, 10**18, price, price, b"", ()))

    def test_every_type_round_trips(self):
        access = [[self.TO, [bytes(31) + b"\x07", bytes(31) + b"\x07"]], [b"\x36" * 20, []]]
        listed = ((self.TO, (7, 7)), (b"\x36" * 20, ()))
        body = [90_000, self.TO, 5, b"\x01\x02"]
        cases = {
            0: ([4, 11, *body], 11, 11, ()),
            1: ([1, 4, 11, *body, access], 11, 11, listed),
            2: ([1, 4, 3, 11, *body, access], 11, 3, listed),
            3: ([1, 4, 3, 11, *body, access, 9, [b"\x01" * 32]], 11, 3, listed),
            4: ([1, 4, 3, 11, *body, access, [[1, self.TO, 0, 0, 5, 6]]], 11, 3, listed),
        }
        for kind, (fields, cap, tip, entries) in cases.items():
            with self.subTest(kind=kind):
                got = eest.decode_tx(eest.sign(eest.WITNESS_KEY, kind, fields, 1))
                self.assertEqual(
                    got.tx,
                    te.Tx(kind, False, None, self.TO, 4, 90_000, 1, 5, cap, tip, b"\x01\x02", entries))
                self.assertEqual(eest.recover(got), eest.WITNESS_SENDER)

    def test_legacy_without_a_chain_id_and_creation(self):
        got = eest.decode_tx(eest.sign(eest.WITNESS_KEY, 0, [0, 1, 60_000, b"", 0, b"\xfe"], None))
        self.assertIsNone(got.tx.chain_id)
        self.assertTrue(got.tx.create)
        self.assertEqual(eest.recover(got), eest.WITNESS_SENDER)

    def test_what_the_abi_cannot_carry_is_refused(self):
        plain = [0, 1, 21_000, self.TO, 0, b""]
        for what, kind, fields in (
            ("a 65-bit nonce", 0, [1 << 64, *plain[1:]]),
            ("a 65-bit gas limit", 0, [0, 1, 1 << 64, *plain[3:]]),
            ("a 257-bit value", 0, [*plain[:4], 1 << 256, b""]),
            ("a 65-bit chain id", 1, [1 << 64, *plain, []]),
            ("a leading zero", 0, [b"\x00\x01", *plain[1:]]),
            ("a 19-byte recipient", 0, [0, 1, 21_000, bytes(19), 0, b""]),
            ("a missing field", 0, plain[:-1]),
            ("a 31-byte storage key", 1, [1, *plain, [[self.TO, [bytes(31)]]]]),
            ("a 19-byte listed address", 1, [1, *plain, [[bytes(19), []]]]),
        ):
            with self.subTest(what), self.assertRaises(eest.NotEncodable):
                eest.decode_tx(eest.sign(eest.WITNESS_KEY, kind, fields, 1))
        good = eest.sign(eest.WITNESS_KEY, 0, plain, 1)
        for raw in (b"", good[:-1], good + b"\x00", b"\x00" + good, b"\x05" + good, b"\x7f", b"\xc0"):
            with self.subTest(raw=raw[:4].hex()), self.assertRaises(eest.NotEncodable):
                eest.decode_tx(raw)

    def test_bad_signatures(self):
        good = eest.decode_tx(eest.sign(eest.WITNESS_KEY, 0, [0, 1, 21_000, self.TO, 0, b""], 1))
        for change in (
            {"r": 0}, {"s": 0}, {"r": eest.SECP256K1_N}, {"s": eest.SECP256K1_N - good.s}, {"r": 1 << 256},
            {"r": 5},  # 5^3 + 7 is not a square, so no point has this x
            {"parity": None}, {"parity": 2},
        ):
            with self.subTest(change):
                self.assertIsNone(eest.recover(good._replace(**change)))


class Judging(unittest.TestCase):
    def test_the_right_result_passes(self):
        blood = FakeBlood()
        fixture = eest.witness()
        self.assertEqual(eest.judge(blood, *parts(fixture), SEED).kind, PASSED)
        [sent] = blood.sent
        self.assertEqual((sent.world.number, len(sent.world.block_hashes)), (1, 1))
        self.assertEqual((sent.world.base_fee, sent.world.blob_base_fee, sent.world.chain_id), (7, 1, 1))
        self.assertEqual(sent.world.prev_randao, 0x20000)

    def test_every_wrong_result_fails(self):
        def edit(**change):
            return lambda sent: truth(sent)._replace(**change)

        def account(address, **change):
            def result(sent):
                good = truth(sent)
                return good._replace(accounts={
                    **good.accounts, address: good.accounts[address]._replace(**change)})
            return result

        target, coinbase = eest.WITNESS_TARGET, eest.WITNESS_COINBASE
        log = eest.Log(target, (), b"")
        for what, result in {
            "reverted": edit(status=1),
            "halted": edit(status=2),
            "refused": lambda sent: te.refused(8),
            "rejected": lambda sent: te.refused(te.INVALID),
            "gas": edit(used=eest.WITNESS_GAS + 1),
            "no log": edit(logs=()),
            "two logs": edit(logs=(log, log)),
            "log data": edit(logs=(log._replace(data=b"\x00"),)),
            "lost write": edit(slots={}),
            "wrong write": edit(slots={(target, 0): 2}),
            "invented write": edit(slots={(target, 0): 1, (coinbase, 0): 1}),
            "sender balance": account(eest.WITNESS_SENDER, balance=1),
            "sender nonce": account(eest.WITNESS_SENDER, nonce=0),
            "target code": account(target, code=b""),
            "unpaid coinbase": account(coinbase, balance=0),
            "invented account": lambda sent: truth(sent)._replace(
                accounts={**truth(sent).accounts, b"\x09" * 20: Account(1, 0, b"")}),
        }.items():
            with self.subTest(what):
                self.assertEqual(judge(eest.witness(), result).kind, FAILED)

    def test_a_mismatch_names_the_difference(self):
        def result(sent):
            return truth(sent)._replace(slots={(eest.WITNESS_TARGET, 0): 2})

        self.assertIn(f"0x{eest.WITNESS_TARGET.hex()} slot 0x0", judge(eest.witness(), result).detail)

    def test_an_invalid_transaction(self):
        fixture = eest.invalid_witness()
        self.assertEqual(judge(fixture).kind, PASSED)
        accepted = lambda sent: truth(sent._replace(tx=sent.tx._replace(nonce=0)))
        self.assertEqual(judge(fixture, accepted).kind, FAILED)
        for status in (1, 2, 8, 9):
            with self.subTest(status):
                self.assertEqual(judge(fixture, lambda sent: te.refused(status)).kind, FAILED)
        wrong_root = copy.deepcopy(fixture)
        wrong_root["post"]["Osaka"][0]["hash"] = "0x" + "11" * 32
        self.assertEqual(judge(wrong_root).kind, FAILED)
        unexpected = copy.deepcopy(fixture)
        del unexpected["post"]["Osaka"][0]["expectException"]
        self.assertEqual(judge(unexpected).kind, FAILED)

    def test_status_9_is_unsupported_and_never_passed(self):
        refuse = lambda sent: te.refused(9)
        verdict = judge(eest.witness(), refuse)
        self.assertEqual((verdict.kind, verdict.reason), (UNSUPPORTED, "during execution"))
        verdict = judge(eest.witness(to=(4).to_bytes(20, "big")), refuse)
        self.assertEqual((verdict.kind, verdict.reason), (UNSUPPORTED, "precompile recipient"))
        delegated = eest.witness()
        delegated["pre"]["0x" + eest.WITNESS_TARGET.hex()]["code"] = "0xef0100" + "11" * 20
        verdict = judge(delegated, refuse)
        self.assertEqual((verdict.kind, verdict.reason), (UNSUPPORTED, "delegated recipient"))

    def test_types_3_and_4_must_be_refused(self):
        body = [1, 0, 2, 20, 100_000, eest.WITNESS_TARGET, 5, b"", []]
        for kind, extra in ((3, [1, [b"\x01" * 32]]), (4, [[]])):
            for expected in (None, "TransactionException.TYPE_3_TX_ZERO_BLOBS"):
                fixture = resign(eest.witness(), kind, body + extra)
                if expected:
                    fixture["post"]["Osaka"][0]["expectException"] = expected
                with self.subTest(kind=kind, expected=expected):
                    verdict = judge(fixture)
                    self.assertEqual((verdict.kind, verdict.reason), (UNSUPPORTED, f"type {kind}"))
                    ran_anyway = lambda sent: truth(sent._replace(tx=sent.tx._replace(kind=2)))
                    self.assertEqual(judge(fixture, ran_anyway).kind, FAILED)

    def test_only_expected_exceptions_leave_the_scope(self):
        """A signature or field the ABI does not carry is out of scope if the fixture is about it."""
        bad = eest.witness()
        entry = bad["post"]["Osaka"][0]
        raw = bytes.fromhex(entry["txbytes"][2:])
        fields = rlp.decode(raw[1:])
        entry["txbytes"] = "0x" + (raw[:1] + rlp.encode([*fields[:-2], b"\x05", fields[-1]])).hex()
        with self.assertRaises(eest.FixtureError):
            judge(bad)
        entry["expectException"] = "TransactionException.NONCE_IS_MAX"
        with self.assertRaises(eest.FixtureError):
            judge(bad)
        entry["expectException"] = "TransactionException.NONCE_IS_MAX|TransactionException.INVALID_SIGNATURE_VRS"
        self.assertEqual(judge(bad).kind, NOT_APPLICABLE)

        wide = resign(eest.witness(), 2, [1, 1 << 64, 2, 20, 100_000, eest.WITNESS_TARGET, 5, b"", []])
        with self.assertRaises(eest.FixtureError):
            judge(wide)
        wide["post"]["Osaka"][0]["expectException"] = "TransactionException.NONCE_IS_MAX"
        verdict = judge(wide)
        self.assertEqual(verdict.kind, NOT_APPLICABLE)
        self.assertIn("NONCE_IS_MAX", verdict.reason)

    def test_json_fields_must_agree_with_the_signed_transaction(self):
        for field, value in (
            ("nonce", "0x1"), ("gasLimit", ["0x5208"]), ("value", ["0x6"]), ("data", ["0x00"]),
            ("to", "0x" + "77" * 20), ("maxFeePerGas", "0x15"), ("maxPriorityFeePerGas", "0x3"),
            ("sender", "0x" + "77" * 20),
            ("accessLists", [[{"address": "0x" + "77" * 20, "storageKeys": []}]]),
        ):
            fixture = eest.witness()
            fixture["transaction"][field] = value
            with self.subTest(field), self.assertRaises(eest.FixtureError):
                judge(fixture)

    def test_empty_accounts_follow_the_fixture(self):
        """Blood cannot say whether an account that is empty before and after was touched."""
        idle = b"\x66" * 20
        for survives in (True, False):
            fixture = eest.witness()
            fixture["pre"]["0x" + idle.hex()] = {"nonce": "0x00", "balance": "0x00", "code": "0x", "storage": {}}
            accounts, slots, _ = eest.witness_poststate(eest.WITNESS_SENDER)
            if survives:
                accounts[idle] = eest.EMPTY
            entry = fixture["post"]["Osaka"][0]
            entry["hash"] = "0x" + eest.state_root(accounts, slots).hex()
            entry["state"] = eest.as_json(accounts, slots)

            def result(sent):
                good = truth(sent)
                return good._replace(accounts={**good.accounts, idle: eest.EMPTY})

            with self.subTest(survives=survives):
                verdict = judge(fixture, result)
                self.assertEqual((verdict.kind, verdict.reason), (PASSED, eest.EMPTY_BY_FIXTURE))
                del entry["state"]
                with self.assertRaises(eest.FixtureError):
                    judge(fixture, result)

    def test_an_emptied_account_is_gone(self):
        """The fixture cannot keep an account that was not empty before."""
        fixture = eest.witness()
        gone = eest.WITNESS_TARGET
        accounts, _, _ = eest.witness_poststate(eest.WITNESS_SENDER)
        accounts[gone] = eest.EMPTY
        entry = fixture["post"]["Osaka"][0]
        entry["hash"] = "0x" + eest.state_root(accounts, {}).hex()
        entry["state"] = eest.as_json(accounts, {})
        self.assertEqual(judge(fixture, lambda sent: truth(sent)._replace(accounts=accounts, slots={})).kind, FAILED)

    def test_storage_keeps_an_empty_account(self):
        a = b"\x55" * 20
        ran = te.Outcome(0, 0, 0, 0, b"", (), {(a, 1): 1}, {a: eest.EMPTY}, None)
        sent = te.Sent(None, None, {a: eest.EMPTY}, {(a, 1): 1})
        self.assertEqual(eest.surviving(sent, ran, {}), ({a: eest.EMPTY}, False))

    def test_receipt(self):
        for field, value in (("cumulativeGasUsed", hex(eest.WITNESS_GAS + 1)), ("status", False)):
            fixture = eest.witness()
            fixture["post"]["Osaka"][0]["receipt"][field] = value
            with self.subTest(field):
                self.assertEqual(judge(fixture).kind, FAILED)


class SelfCheck(unittest.TestCase):
    def test_a_correct_engine_has_no_problems(self):
        self.assertEqual(eest.self_check(FakeBlood()), [])

    def test_a_wrong_engine_is_caught(self):
        for what, result in (
            ("wrong gas", lambda sent: truth(sent)._replace(used=1) if truth(sent).status == 0 else truth(sent)),
            ("accepts anything", lambda sent: truth(sent._replace(tx=sent.tx._replace(nonce=0)))),
            ("refuses everything", lambda sent: te.refused(9)),
        ):
            with self.subTest(what):
                self.assertTrue(eest.self_check(FakeBlood(result)))

    def test_a_trap_is_a_problem(self):
        def trap(sent):
            raise RuntimeError("Blood trapped")

        self.assertTrue(eest.self_check(FakeBlood(trap)))


class Buffers(unittest.TestCase):
    def test_outputs_grow_with_the_prestate(self):
        blood = object.__new__(eest.Blood)
        blood.buffers = [(ctypes.create_string_buffer(1), 1) for _ in range(5)]
        code = bytes(3 << 20)
        sent = te.Sent(None, None, {b"\x01" * 20: Account(0, 0, code)}, {(b"\x01" * 20, 1): 1})
        with mock.patch.object(te.Blood, "execute", return_value="ran") as execute:
            self.assertEqual(blood.execute(sent, SEED), "ran")
        execute.assert_called_once_with(sent, SEED)
        (slots, slots_cap), (accounts, accounts_cap), *rest = blood.buffers
        self.assertGreaterEqual(slots_cap, 84 + eest.SPARE)
        self.assertGreaterEqual(accounts_cap, 64 + len(code) + eest.SPARE)
        self.assertEqual(len(slots), slots_cap + len(te.GUARD))
        self.assertEqual(len(accounts), accounts_cap + len(te.GUARD))
        self.assertEqual([cap for _, cap in rest], [1, 1, 1])


class Runs(unittest.TestCase):
    """Whole runs of `main` over fixture trees on disk."""

    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.top = Path(scratch.name).resolve()
        self.root = self.top / "release" / "fixtures" / "state_tests"
        self.report = self.top / "report.json"
        self.library = self.top / "lib"
        self.library.write_bytes(b"library")
        prague = eest.witness()
        prague["post"] = {"Prague": prague["post"]["Osaka"] * 3}
        self.write("osaka/good/a.json", {"one": eest.witness(), "two": eest.invalid_witness()})
        self.write("osaka/pre/b.json", {"call": eest.witness(to=(1).to_bytes(20, "big"))})
        self.write("prague/c.json", {"old": prague})

    def write(self, name, content):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content if isinstance(content, str) else json.dumps(content))

    def run_main(self, *arguments, result=truth, unpinned=True):
        """(exit code, report or None, standard error)."""
        self.report.unlink(missing_ok=True)
        argv = ["--blood-lib", str(self.library), "--revision", "test", "--fixtures", str(self.root)]
        argv += ["--report", str(self.report), *(["--allow-unpinned"] if unpinned else []), *arguments]
        out, err = io.StringIO(), io.StringIO()
        with mock.patch.object(eest, "Blood", lambda path: FakeBlood(result)):
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                try:
                    code = eest.main(argv)
                except SystemExit as stop:
                    code = stop.code
        report = json.loads(self.report.read_text()) if self.report.exists() else None
        return code, report, err.getvalue()

    def test_four_counts_by_directory(self):
        code, report, _ = self.run_main()
        self.assertEqual(code, 0)
        self.assertEqual(report["directories"], {
            "osaka/good": {PASSED: 2, FAILED: 0, UNSUPPORTED: 0, NOT_APPLICABLE: 0},
            "osaka/pre": {PASSED: 0, FAILED: 0, UNSUPPORTED: 1, NOT_APPLICABLE: 0},
            "prague": {PASSED: 0, FAILED: 0, UNSUPPORTED: 0, NOT_APPLICABLE: 3},
        })
        self.assertEqual(report["totals"], {PASSED: 2, FAILED: 0, UNSUPPORTED: 1, NOT_APPLICABLE: 3})
        self.assertEqual(report["reasons"][NOT_APPLICABLE], {"fork Prague": 3})
        self.assertEqual(report["reasons"][UNSUPPORTED], {"precompile recipient": 1})
        self.assertEqual(report["rejections"], {"TransactionException.NONCE_MISMATCH_TOO_HIGH": 1})
        self.assertTrue(report["ok"] and report["complete"] and report["whole_tree"])
        self.assertFalse(report["pinned"])
        self.assertEqual(report["blood_lib"]["bytes"], 7)
        self.assertFalse(Path(f"{self.report}.inflight").exists())

    def test_a_directory_or_a_file_restricts_the_run(self):
        code, report, _ = self.run_main("osaka/good")
        self.assertEqual((code, report["files"], report["whole_tree"]), (0, 1, False))
        self.assertEqual(list(report["directories"]), ["osaka/good"])
        code, report, _ = self.run_main("osaka/good/a.json", "osaka")
        self.assertEqual((code, report["files"], report["totals"][PASSED]), (0, 2, 2))

    def test_bad_selections_are_usage_errors(self):
        (self.root / "empty").mkdir()
        (self.top / "outside.json").write_text("{}")
        for selection in ("missing", "empty", "../../../outside.json", str(self.top)):
            with self.subTest(selection):
                code, report, _ = self.run_main(selection)
                self.assertEqual((code, report), (2, None))
        for option in (["--limit", "0"], ["--match", "no such test"]):
            with self.subTest(option):
                self.assertNotEqual(self.run_main(*option)[0], 0)

    def test_match_counts_what_it_leaves_out(self):
        code, report, _ = self.run_main("--match", "::one")
        self.assertEqual((code, report["totals"][PASSED], report["deselected"]), (0, 1, 5))
        self.assertFalse(report["whole_tree"])

    def test_a_limited_run_says_so(self):
        code, report, _ = self.run_main("--limit", "1")
        self.assertEqual((code, report["complete"], report["totals"][PASSED]), (0, False, 1))
        code, report, _ = self.run_main("--limit", "3")
        self.assertEqual((code, report["complete"]), (0, True))

    def test_failures_set_the_exit_code_and_name_the_case(self):
        fixture = eest.witness()
        fixture["post"]["Osaka"][0]["hash"] = "0x" + "00" * 32
        self.write("osaka/good/z.json", {"broken": fixture})
        code, report, _ = self.run_main()
        self.assertEqual((code, report["ok"], report["totals"][FAILED]), (1, False, 1))
        self.assertEqual(report["failures"][0]["case"], "osaka/good/z.json::broken[Osaka/0]")

    def test_unreadable_fixtures_fail(self):
        missing = eest.witness()
        del missing["env"]["currentBaseFee"]
        for what, content in (
            ("not JSON", "{"), ("a list", []), ("no post", {"x": {}}), ("post is a list", {"x": {"post": []}}),
            ("entries are an object", {"x": {"post": {"Osaka": {}}}}), ("no base fee", {"x": missing}),
            ("no entries", {"x": {"post": {"Osaka": []}}}), ("no tests", {}), ("no forks", {"x": {"post": {}}}),
        ):
            with self.subTest(what):
                self.write("osaka/good/z.json", content)
                code, report, _ = self.run_main()
                self.assertEqual((code, report["totals"][FAILED]), (1, 1))

    def test_an_engine_fault_fails_its_case_and_the_run_goes_on(self):
        calls = []

        def fragile(sent):
            calls.append(sent)
            if len(calls) == checks + 1:
                raise RuntimeError("Blood trapped")
            return truth(sent)

        counter = FakeBlood()
        eest.self_check(counter)
        checks = len(counter.sent)
        code, report, _ = self.run_main(result=fragile)
        self.assertEqual((code, report["totals"][FAILED], report["totals"][PASSED]), (1, 1, 1))
        self.assertIn("Blood trapped", report["failures"][0]["detail"])

    def test_a_run_that_passes_nothing_is_not_ok(self):
        for selection in ("prague", "osaka/pre"):
            with self.subTest(selection):
                code, report, _ = self.run_main(selection)
                self.assertEqual((code, report["ok"], report["totals"][FAILED]), (1, False, 0))

    def test_a_failed_self_check_stops_the_run(self):
        code, report, err = self.run_main(result=lambda sent: te.refused(9))
        self.assertEqual((code, report), (1, None))
        self.assertIn("SELF-CHECK", err)

    def test_fixtures_must_be_the_pinned_release(self):
        self.assertEqual(self.run_main(unpinned=False)[0], 2)
        tag, sha256 = eest.pinned_release()
        self.assertRegex(sha256, "^[0-9a-f]{64}$")
        stamp = self.root.parent.parent / "STAMP"
        stamp.write_text(f"tag={tag}\nasset=fixtures.tar.gz\nsha256={sha256}\n")
        code, report, _ = self.run_main(unpinned=False)
        self.assertEqual((code, report["pinned"], report["release"]["tag"]), (0, True, tag))
        stamp.write_text(f"tag={tag}\nasset=fixtures.tar.gz\nsha256={'0' * 64}\n")
        self.assertEqual(self.run_main(unpinned=False)[0], 2)


if __name__ == "__main__":
    sys.exit(unittest.main())
