#!/usr/bin/env python3
"""Checks of the transaction harness itself. No native library is needed.

Every test asks one question: would the harness notice if an engine were wrong?
"""
import collections
import ctypes
import io
import json
import tempfile
import unittest
from contextlib import redirect_stderr
from pathlib import Path
from unittest import mock

import call_cases as cc
import call_engines as ke
import engines
import tx_cases as tc
import tx_engines as te
import tx_fuzz as tf
from ctx_engines import ORIGIN, TARGET, Account, Log, pack_accounts

USED = 80_000


def truth(sent):
    """The witness's effects with made-up gas: two payments, a cleared slot, a log, a CREATE, the fees."""
    tx, world = sent.tx, sent.world
    price = tc.price_of(tx.kind, world.base_fee, tx.max_fee, tx.max_priority)
    accounts = dict(sent.accounts)

    def change(address, amount, **more):
        old = accounts.get(address, Account(0, 0, b""))
        accounts[address] = old._replace(balance=old.balance + amount, **more)

    change(ORIGIN, -USED * price, nonce=tx.nonce + 1)
    change(TARGET, -15, nonce=2)
    change(cc.A, 7)
    change(cc.ABSENT, 3)
    made = cc.create_address(TARGET, 1)
    accounts[made] = Account(5, 1, b"\x00")
    change(world.coinbase, USED * (price - world.base_fee))
    slots = {**sent.slots, (cc.A, 1): 0, (made, 2): 6}
    logs = (Log(cc.A, (), b""),)
    return te.Outcome(0, USED, tx.gas_limit - USED, 4_800, bytes(31) + b"\x01", logs, slots, accounts, None)


class FakeBlood:
    def __init__(self, result=truth, other_seed=None):
        self.result, self.other_seed = result, other_seed

    def execute(self, sent, seed):
        ran = self.result(sent)
        return self.other_seed(ran) if self.other_seed and seed != tf.SEEDS[0] else ran


class FakeZig:
    def __init__(self, result=truth, error=None):
        self.result, self.error, self.runs = result, error, 0

    def execute(self, sent, reported):
        self.runs += 1
        if self.error:
            return te.rejected(self.error)
        ran = self.result(sent)
        return te.Settled(
            None, ran.status == 0, ran.left, ran.out, ran.logs, ran.created, te.nonzero(ran.slots),
            ke.nonempty(ran.accounts))

    def close(self):
        pass


class Layout(unittest.TestCase):
    def test_zig_struct_matches_the_pinned_abi(self):
        # src/evm_c_api.zig pins TxParamsFFI to 232 bytes with its last field at 224.
        self.assertEqual(ctypes.sizeof(te.TxParams), 232)
        self.assertEqual(te.TxParams.disable_balance_check.offset, 224)
        self.assertEqual((te.TxParams.nonce.offset, te.TxParams.input.offset), (48, 208))

    def test_tx_bytes(self):
        case = tc.make(1, value=5, data=b"\x01\x02", access=[(cc.A, [7, 8]), (cc.B, [])])
        raw = te.pack_tx(tc.sent(case).tx)
        self.assertEqual(raw[:2], b"\x01\x02")
        self.assertEqual((raw[2:22], raw[22:42]), (ORIGIN, TARGET))
        number = lambda a, b: int.from_bytes(raw[a:b], "big")
        self.assertEqual((number(42, 50), number(50, 58), number(58, 66)), (1, tc.GAS, 1))
        self.assertEqual((number(66, 98), number(98, 130), number(130, 162)), (5, tc.FEE, tc.FEE))
        self.assertEqual((number(162, 166), raw[166:168], number(168, 172)), (2, b"\x01\x02", 2))
        self.assertEqual((raw[172:192], number(192, 196), number(196, 228), number(228, 260)), (cc.A, 2, 7, 8))
        self.assertEqual((raw[260:280], raw[280:]), (cc.B, bytes(4)))

    def test_creation_and_missing_chain_id_flags(self):
        raw = te.pack_tx(tc.sent(tc.make(0, create=True, chain=None)).tx)
        self.assertEqual((raw[1], raw[22:42], raw[58:66]), (1, bytes(20), bytes(8)))

    def test_block_bytes(self):
        world = tc.sent(tc.make()).world
        raw = te.pack_block(world, bytes(range(16)))
        self.assertEqual(len(raw), 166 + 32 * 256)
        self.assertEqual((raw[:16], raw[48:68]), (bytes(range(16)), tc.COINBASE))
        self.assertEqual(int.from_bytes(raw[32:40], "big"), 30_000_000)
        self.assertEqual(int.from_bytes(raw[40:48], "big"), 1)
        self.assertEqual(int.from_bytes(raw[68:100], "big"), tc.BASE_FEE)
        self.assertEqual((raw[164:166], raw[166:198]), (b"\x01\x00", world.block_hashes[0]))

    def test_zig_fee_fields_follow_the_type(self):
        for kind in (0, 1, 2):
            params = te.tx_params(tc.sent(tc.make(kind)).tx)
            legacy, dynamic = params.gas_price[31], (params.max_fee_per_gas[31], params.max_priority_fee_per_gas[31])
            self.assertEqual((params.has_max_fee, legacy, dynamic), (
                (True, 0, (12, 1)) if kind == 2 else (False, 12, (0, 0))))
        with self.assertRaises(ValueError):
            te.tx_params(tc.sent(tc.make(3)).tx)


class Cases(unittest.TestCase):
    def test_gas_oracle(self):
        self.assertEqual(tc.intrinsic(False, b"\x00\x01"), 21_020)
        self.assertEqual(tc.intrinsic(True, bytes.fromhex("60015ff3")), 53_066)
        self.assertEqual(tc.intrinsic(False, b"", [(cc.A, [1, 1]), (cc.A, [])]), 29_600)
        self.assertEqual(tc.floor(b"\x00\x01"), 21_050)

    def test_names_are_unique(self):
        names = [case["name"] for case in tc.fixed()]
        self.assertEqual(len(names), len(set(names)))

    def test_hand_computed_cases_obey_the_general_rules(self):
        # A wrong number in an expectation would usually break one of these.
        # Only this case burns more than the base fee: its whole tip, at 1 wei a gas.
        burns = {"coinbase destroys itself": 58_036}
        self.assertLessEqual(burns.keys(), {case["name"] for case in tc.handmade()})
        for case in tc.handmade():
            want = case["expect"]
            if "used" not in want:
                continue
            sent = tc.sent(case)
            with self.subTest(case=case["name"]):
                gas = sent.tx.gas_limit
                self.assertLessEqual(tc.intrinsic(sent.tx.create, sent.tx.data, sent.tx.access_list), gas)
                self.assertTrue(tc.floor(sent.tx.data) <= want["used"] <= gas)
                self.assertLessEqual(want["refund"] * 5, want["used"] + want["refund"])
                if want["status"] > 1:
                    self.assertEqual(want["used"], gas)
                rows = {bytes.fromhex(a): int(b, 16) for a, b, *_ in want["accounts"]}
                after = {**{a: x.balance for a, x in sent.accounts.items()}, **rows}
                lost = sum(x.balance for x in sent.accounts.values()) - sum(after.values())
                burned = want["used"] * sent.world.base_fee
                if case["name"] in burns:
                    self.assertEqual(lost - burned, burns[case["name"]])
                    continue
                # Cases that leave out the recipient do so with a value the sender row shows.
                self.assertIn(lost - burned, (0, sent.tx.value if want["status"] == 0 else 0))

    def test_every_rule_and_status_has_a_case(self):
        rows = list(tc.handmade())
        self.assertEqual({c["zig_error"] for c in rows if "zig_error" in c}, set(te.VERDICTS))
        self.assertEqual({c["expect"]["status"] for c in rows}, {0, 1, 2, 3, 4, 5, 6, 8, 9, 11})

    def test_cases_zig_cannot_judge_expect_a_refusal(self):
        for case in tc.handmade():
            if "blood_only" in case:
                self.assertIn(case["expect"]["status"], te.REFUSALS)
            else:
                self.assertLessEqual(case["tx"]["type"], 2)
                self.assertNotIn(case["expect"]["status"], (8, 9))

    def test_seeded_cases_replay_alone_and_vary(self):
        # The rarest fault comes about once in 190 cases.
        first = [tc.generate(7, i) for i in range(3_000)]
        self.assertEqual(first[:200], [tc.generate(7, i) for i in range(200)])
        self.assertNotEqual(first[:200], [tc.generate(8, i) for i in range(200)])
        self.assertEqual({(c["tx"]["type"], c["tx"]["create"]) for c in first},
                         {(k, create) for k in (0, 1, 2) for create in (False, True)})
        self.assertEqual({c["fault"] for c in first if "fault" in c}, set(tc.FAULTS))
        self.assertTrue(any(c["tx"]["access_list"] for c in first))
        json.dumps(first)

    def test_a_seeded_case_without_a_fault_is_admissible(self):
        for i in range(400):
            case = tc.generate(3, i)
            sent = tc.sent(case)
            tx, origin = sent.tx, sent.accounts[ORIGIN]
            valid = (
                tx.nonce == origin.nonce and not origin.code
                and origin.balance >= tx.gas_limit * tx.max_fee + tx.value
                and sent.world.base_fee <= tx.max_fee and (tx.kind < 2 or tx.max_priority <= tx.max_fee)
                and tx.gas_limit <= min(tc.GAS_CAP, sent.world.gas_limit)
                and tx.gas_limit >= max(tc.intrinsic(tx.create, tx.data, tx.access_list), tc.floor(tx.data))
            )
            self.assertEqual(valid, "fault" not in case, case.get("fault"))

    def test_seeded_cases_never_ask_zig_for_what_it_ignores(self):
        for i in range(400):
            sent = tc.sent(tc.generate(5, i))
            self.assertFalse(sent.tx.kind == 0 and sent.tx.access_list)
            self.assertLess(sent.world.base_fee, 1 << 64)


class Detection(unittest.TestCase):
    def failures(self, blood=truth, real=truth, case=None, tally=None, **zig):
        return tf.check(case or tf.witness(), FakeBlood(blood), FakeZig(real, **zig), tally)

    def test_agreement_passes(self):
        for kind in (0, 1, 2):
            self.assertEqual(self.failures(case=tf.witness(kind)), [])

    def test_every_injected_fault_is_reported(self):
        sent = tc.sent(tf.witness())
        names = tf.mutants(truth(sent), sent)
        self.assertGreaterEqual(len(names), 25)
        for name in names:
            with self.subTest(fault=name):
                self.assertTrue(self.failures(lambda s: tf.mutants(truth(s), s)[name]))

    def test_engines_that_agree_on_a_wrong_rule_are_reported(self):
        for name in ("gas used alone", "refund + 1", "sender overcharged", "sender nonce", "halted"):
            wrong = lambda s: tf.mutants(truth(s), s)[name]
            with self.subTest(fault=name):
                self.assertTrue(self.failures(wrong, wrong))

    def test_admission_must_agree(self):
        invalid = lambda sent: te.refused(te.INVALID)
        self.assertEqual(self.failures(invalid, error="NonceMismatch"), [])
        self.assertTrue(self.failures(invalid))
        self.assertTrue(self.failures(error="NonceMismatch"))

    def test_the_rule_that_rejects_must_be_the_expected_one(self):
        case = {**tf.witness(), "zig_error": "NonceMismatch", "expect": {"status": te.INVALID}}
        invalid = lambda sent: te.refused(te.INVALID)
        self.assertEqual(self.failures(invalid, case=case, error="NonceMismatch"), [])
        self.assertTrue(self.failures(invalid, case=case, error="InsufficientBalance"))

    def test_an_unexpected_refusal_never_passes(self):
        for status in (8, 9, 12, 255):
            tally = collections.Counter()
            bad = lambda sent: te.refused(status)
            self.assertTrue(any(f.startswith(tf.UNJUDGED) for f in self.failures(bad, bad, tally=tally)))
            self.assertEqual(dict(tally), {"refused": 1})

    def test_an_unsupported_case_is_not_counted_as_compared(self):
        case = {**tf.witness(), "blood_only": "why", "expect": {"status": 9}}
        zig, tally = FakeZig(), collections.Counter()
        self.assertEqual(tf.check(case, FakeBlood(lambda sent: te.refused(9)), zig, tally), [])
        self.assertEqual((zig.runs, dict(tally)), (0, {"blood_only_status_9": 1}))
        # Running it after all is a failure, and so is a case that expects a result.
        self.assertTrue(tf.check(case, FakeBlood(), zig))
        case["expect"] = {"status": 0}
        self.assertTrue(tf.check(case, FakeBlood(), zig))

    def test_a_result_that_depends_on_the_seed_is_reported(self):
        blood = FakeBlood(other_seed=lambda ran: ran._replace(logs=()))
        self.assertTrue(any("seed" in f for f in tf.check(tf.witness(), blood, FakeZig())))

    def test_an_expectation_catches_engines_that_agree(self):
        for want, right in (
            ({"used": USED - 1}, {"used": USED}), ({"refund": 0}, {"refund": 4_800}),
            ({"slots": [[cc.A.hex(), "0x1", "0x7"]]}, {"slots": [[cc.A.hex(), "0x1", "0x0"]]}),
            ({"accounts": [[cc.A.hex(), "0x0", 1, ""]]}, {"accounts": [[cc.ABSENT[::-1].hex(), "0x0", 0, ""]]}),
        ):
            self.assertTrue(self.failures(case={**tf.witness(), "expect": want}))
            self.assertEqual(self.failures(case={**tf.witness(), "expect": right}), [])

    def test_deployed_code_that_zig_returns_is_not_a_difference(self):
        ran = truth(tc.sent(tf.witness()))._replace(created=cc.A, out=b"")
        zig = FakeZig(lambda sent: ran).execute(None, None)._replace(out=b"\x5b")
        self.assertEqual(tf.against_zig(ran, zig), [])
        self.assertTrue(tf.against_zig(ran._replace(created=None), zig))

    def test_shrinking_keeps_the_failure_and_removes_the_rest(self):
        accounts = {TARGET: Account(0, 1, b"\x5b\x5b\x30\x5b"), cc.A: Account(0, 1, b"\x00\x00")}
        case = tc.make(accounts=accounts, data=b"\x01\x02")
        blames = lambda c: ["bad"] if "30" in "".join(row[3] for row in c["accounts"]) else []
        small = tf.shrink(case, blames)
        self.assertEqual([code for code, _ in tf.programs(small) if code], ["30"])
        self.assertEqual(small["original"], case)
        self.assertIs(tf.shrink(case, lambda c: [f"{tf.UNJUDGED} 9"]), case)


class Binding(unittest.TestCase):
    sent = tc.sent(tc.make(accounts={ORIGIN: Account(tc.RICH, 1, b"")}, slots={(cc.A, 1): 7}))
    slot = ke.pack_slots({(cc.A, 1): 7})
    account = pack_accounts({ORIGIN: Account(5, 2, b"")})

    def execute(self, status=0, slots=slot, accounts=account, logs=b"", out=b"", created=b"", meta=None, trap=0,
                past_end=None, silent=None):
        gas = self.sent.tx.gas_limit
        written = (slots, accounts, logs, out, created)
        if meta is None:
            meta = (len(out), 60, gas - 60, 0, len(logs), 0, len(accounts), len(slots), int(bool(created)))
        library = mock.MagicMock()
        library.blood_cdylib_last_trap = lambda: trap

        def native(*args):
            self.assertEqual(len(args), 20)
            self.assertEqual((args[17], args[19]), (20, 9))
            for i, raw in enumerate(written):
                ctypes.memmove(args[8 + 2 * i], raw, len(raw))
            if past_end is not None:
                args[8 + 2 * past_end][args[9 + 2 * past_end]] = 0
            if silent is not None:
                args[8 + 2 * silent][0] = 0
            for i, x in enumerate(meta):
                args[18][i] = x
            return status

        library.blood_evm_exec_tx = native
        with mock.patch.object(engines.ctypes, "CDLL", return_value=library):
            return te.Blood("fake").execute(self.sent, bytes(16))

    def refusal(self, **changed):
        return self.execute(**{"status": 9, "slots": b"", "accounts": b"", "meta": (0,) * 9, **changed})

    def test_a_result_is_decoded(self):
        extra = pack_accounts({cc.B: Account(3, 0, b"")})
        ran = self.execute(accounts=self.account + extra, slots=self.slot + ke.pack_slots({(cc.B, 2): 9}), out=b"hi",
                           created=cc.C)
        self.assertEqual((ran.status, ran.used, ran.out, ran.created), (0, 60, b"hi", cc.C))
        self.assertEqual(ran.slots, {(cc.A, 1): 7, (cc.B, 2): 9})
        self.assertEqual(ran.accounts, {ORIGIN: Account(5, 2, b""), cc.B: Account(3, 0, b"")})

    def test_a_refusal_is_decoded(self):
        self.assertEqual(self.refusal(), te.refused(9))

    def test_impossible_results_are_refused(self):
        empty = pack_accounts({cc.B: Account(0, 0, b"")})
        gas = self.sent.tx.gas_limit
        base = (0, 60, gas - 60, 0, 0, 0, len(self.account), len(self.slot), 0)
        change = lambda i, x: {"meta": (*base[:i], x, *base[i + 1 :])}
        for fault in (
            {"trap": 1}, *({"past_end": i} for i in range(5)), *({"silent": i} for i in (2, 3, 4)),
            {"accounts": b""}, {"slots": b""}, {"accounts": self.account * 2}, {"slots": self.slot * 2},
            {"accounts": self.account + empty}, {"slots": self.slot + ke.pack_slots({(cc.B, 2): 0})},
            {"accounts": self.account[:-1]}, {"slots": self.slot[:-1]}, {"logs": b"\x00"},
            change(2, gas), change(4, te.LOGS_CAP + 1), change(6, te.ACCOUNTS_CAP + 1), change(8, 2),
            change(8, engines.UNWRITTEN), change(3, engines.UNWRITTEN) | {"status": 9},
        ):
            with self.subTest(fault=fault), self.assertRaises(RuntimeError):
                self.execute(**fault)
        for fault in ({"meta": base}, *({"silent": i} for i in range(5))):
            with self.subTest(refusal=fault), self.assertRaises(RuntimeError):
                self.refusal(**fault)

    def zig(self, message):
        zig = te.Zig.__new__(te.Zig)
        zig.lib = mock.MagicMock()
        zig.lib.guillotine_get_last_error.return_value = message
        return zig

    def test_only_a_verdict_counts_as_a_rejection(self):
        self.assertEqual(self.zig(b"Transaction failed: NonceMismatch").verdict(), "NonceMismatch")
        for message in (b"Transaction failed: HostFailure", b"Transaction failed: OutOfMemory", b"NonceMismatch", b""):
            with self.assertRaises(RuntimeError):
                self.zig(message).verdict()

    def test_a_result_is_read_and_freed(self):
        pairs, output = ctypes.create_string_buffer(cc.B + te.word(3), 52), ctypes.create_string_buffer(b"hi", 2)
        native = engines.EvmResult(
            success=True, gas_left=9, output=ctypes.addressof(output), output_len=2,
            accessed_storage=ctypes.addressof(pairs), accessed_storage_len=1)
        zig, pointer = self.zig(b""), ctypes.pointer(native)
        self.assertEqual(zig.receipt(pointer), ((True, 9, b"hi", (), None), set(), {(cc.B, 3)}))
        zig.lib.guillotine_free_result.assert_called_once_with(pointer)

    def test_missing_created_account_fails_on_the_creation_transaction(self):
        # The engine's receipt can be the only evidence of a new address:
        # no listed prestate, storage write or account in the state dump.
        for direct in (True, False):
            with self.subTest(direct=direct):
                sent = tc.sent(tc.make(create=direct, accounts={}))
                made = cc.create_address(ORIGIN if direct else TARGET, 1)
                record = ctypes.create_string_buffer(cc.A + made, 40)
                native = engines.EvmResult(success=True, gas_left=9)
                if direct:
                    native.has_created_address = True
                    native.created_address[:] = made
                else:
                    native.accessed_addresses = ctypes.addressof(record)
                    native.accessed_addresses_len = 2
                zig = self.zig(b"")
                zig.known, zig.filled, zig.runs = set(), set(), 0
                zig.handle = lambda fork: 1
                zig.install_world = zig.install_state = zig.install_access_list = mock.Mock()
                zig.lib.guillotine_execute_tx.return_value = ctypes.pointer(native)
                zig.dumped = lambda handle: ({}, {})
                contract = Account(0, 1, b"\x00")
                zig.account = lambda handle, address: contract if address == made else Account(0, 0, b"")
                missing = te.Outcome(0, sent.tx.gas_limit - 9, 9, 0, b"", (), {}, {}, made if direct else None)
                got = zig.execute(sent, missing)
                failures = tf.against_zig(missing, got)
                self.assertEqual([x.split(":")[0] for x in failures], ["accounts"])
                self.assertEqual(tf.against_zig(missing._replace(accounts={made: contract}), got), [])
                self.assertIn(made, zig.known)  # the next transaction must clear it

    def test_storage_that_only_the_access_record_names_is_read(self):
        zig = self.zig(b"")
        zig.known, zig.filled = set(), set()
        zig.dumped = lambda handle: ({}, {})
        zig.account = lambda handle, address: Account(0, 0, b"")

        def storage(handle, address, key, value):
            value.raw = te.word(8 if (address, key) == (cc.B, te.word(3)) else 0)
            return True

        zig.lib.guillotine_get_storage = storage
        slots, accounts = zig.after(1, self.sent, te.refused(te.INVALID), set(), {(cc.B, 3)})
        self.assertEqual((slots, accounts), ({(cc.B, 3): 8}, {}))
        self.assertIn((cc.B, 3), zig.filled)  # so the next case clears it

    def test_the_access_list_reaches_zig(self):
        zig, seen = self.zig(b""), []

        def install(handle, entries, count):
            for e in entries[:count] if count else ():
                seen.append((bytes(e.address), ctypes.string_at(e.storage_keys, 32 * e.storage_keys_len)
                             if e.storage_keys_len else b""))
            return True

        zig.lib.guillotine_set_access_list = install
        zig.install_access_list(1, ((cc.A, (1, 2)), (cc.B, ())))
        self.assertEqual(seen, [(cc.A, te.word(1) + te.word(2)), (cc.B, b"")])
        zig.install_access_list(1, ())
        self.assertEqual(len(seen), 2)


class CommandLine(unittest.TestCase):
    def main(self, zig, case, problems=()):
        with tempfile.TemporaryDirectory() as directory:
            library, log, replay = (Path(directory, name) for name in ("lib", "out.jsonl", "replay.jsonl"))
            library.write_bytes(b"fake")
            replay.write_text(json.dumps(case) + "\n")
            argv = ["tx_fuzz.py", "--blood-lib", str(library), "--zig-lib", str(library)]
            stdout = io.StringIO()
            with (
                mock.patch("sys.argv", [*argv, "--out", str(log), "--replay", str(replay)]),
                mock.patch.object(te, "Blood", return_value=FakeBlood()),
                mock.patch.object(te, "Zig", return_value=zig),
                mock.patch.object(tf, "contract", return_value=list(problems)),
                mock.patch.object(tf, "calibrate", return_value=[]),
                mock.patch("sys.stdout", stdout),
                redirect_stderr(io.StringIO()),
            ):
                code = tf.main()
            return code, json.loads(stdout.getvalue()), log.read_text()

    def test_exit_code_follows_the_comparison(self):
        code, summary, log = self.main(FakeZig(), tf.witness())
        self.assertEqual((code, summary["cases_run"], log), (0, 1, ""))
        self.assertEqual(summary["verdicts"], {"compared_success": 1})
        wrong = FakeZig(lambda sent: truth(sent)._replace(logs=()))
        code, summary, log = self.main(wrong, tf.witness())
        self.assertEqual((code, summary["cases_failed"]), (1, 1))
        self.assertTrue(json.loads(log)["failures"])

    def test_a_contract_failure_fails_the_run(self):
        code, summary, _ = self.main(FakeZig(), tf.witness(), ["broken"])
        self.assertEqual((code, summary["ok"], summary["contract_failures"]), (1, False, ["broken"]))


if __name__ == "__main__":
    unittest.main()
