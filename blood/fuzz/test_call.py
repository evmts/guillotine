#!/usr/bin/env python3
"""Checks of the nested call harness itself. No native library is needed.

Every test asks one question: would the harness notice if an engine were wrong?
"""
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
import call_fuzz as kf
import cases
import engines
import storage_engines as se
from ctx_engines import ORIGIN, TARGET, WRAPPER, Account, Log, word


def truth(frame):
    """What the witness really does to `frame`: a value call that clears a slot and logs, a
    CREATE whose init code writes a slot, and a payment to an address nobody listed."""
    accounts = dict(frame.accounts)
    accounts[TARGET] = accounts[TARGET]._replace(balance=accounts[TARGET].balance - 15, nonce=2)
    accounts[cc.A] = accounts[cc.A]._replace(balance=accounts[cc.A].balance + 7)
    made = cc.create_address(TARGET, 1)
    accounts[made], accounts[cc.ABSENT] = Account(5, 1, b"\x00"), Account(3, 0, b"")
    slots = {**frame.slots, (cc.A, 1): 0, (made, 2): 6}
    logs = (Log(cc.A, (), b""),)
    return ke.Outcome(
        0, frame.gas - 50_000, 4_800, word(1), logs, slots, accounts, (made, cc.ABSENT), ((made, 2),))


def failed(status=1, left=5, refund=0, out=b"", logs=(), slots=None, accounts=None):
    return lambda frame: ke.Outcome(status, left, refund, out, logs, slots or {}, accounts or {}, (), ())


class FakeBlood:
    def __init__(self, result=truth, other_seed=None):
        self.result, self.other_seed = result, other_seed

    def execute(self, frame, seed):
        ran = self.result(frame)
        return self.other_seed(ran) if self.other_seed and seed != kf.SEEDS[0] else ran


class FakeZig:
    """Settles transactions whose frame really did `result`. `change` edits the final State."""

    def __init__(self, result=truth, change=lambda state: state, floor=None):
        self.result, self.change, self.floor = result, change, floor

    def state(self, frame):
        ran = self.result(frame)
        return ran, self.change(ke.settled(frame, ran))

    def nested(self, frame):
        ran, state = self.state(frame)
        return ke.ce.Nested(ran.status == 0, frame.gas - ran.left, ran.out, ran.logs, state, ())

    def direct(self, frame, pads):
        ran, state = self.state(frame)
        total = se.base_gas(frame.data, pads) + frame.gas
        floor = se.floor_gas(engines.OSAKA, frame.data) if self.floor is None else self.floor
        left = se.settle(total, ran.left, ran.refund, floor)
        return ke.ce.Direct(ran.status == 0, left, ran.out, ran.logs, state, ())


class Addresses(unittest.TestCase):
    def test_published_create_vector(self):
        sender = bytes.fromhex("6ac7ea33f8831ea9dcc53393aaa88b25a785dbf0")
        want = ("cd234a471b72ba2f1ccf0a70fcaba648a5eecd8d", "343c43a37d37dff08ae8c4a11544c718abb4fcf8")
        self.assertEqual(tuple(cc.create_address(sender, n).hex() for n in (0, 1)), want)

    def test_eip_1014_vectors(self):
        self.assertEqual(
            cc.create2_address(bytes(20), 0, b"\x00").hex(), "4d1a2e2bb4f88f0250f26ffff098b0b30b26bf38")
        self.assertEqual(
            cc.create2_address(bytes.fromhex("deadbeef" + "00" * 16), 0, b"\x00").hex(),
            "b928f69bb1d91cd65274e3c79d8986362984fda3")


class Programs(unittest.TestCase):
    def test_deployer_bytes(self):
        self.assertEqual(cc.deployer(b"\x00").hex(), "61000180600a5f395ff3" + "00")

    def test_store_covers_partial_words(self):
        self.assertEqual(cc.store(b"\xab", 0).hex(), "7fab" + "00" * 31 + "5f52")

    def test_push_order_of_a_call(self):
        code = cc.invoke(0xF1, cc.A, 7, (1, 2), (3, 4))
        self.assertEqual(code.hex(), "6004600360026001600773" + cc.A.hex() + "5af1")
        self.assertNotIn(b"\x60\x07", cc.invoke(0xFA, cc.A, 7))

    def test_mapping_slot_bytes(self):
        # MSTORE(0, CALLER) MSTORE(32, 2) KECCAK256(0, 64)
        self.assertEqual(cc.mapped(2).hex(), "335f52" "6002602052" "60405f20")

    def test_no_fixed_or_seeded_case_names_a_precompile(self):
        # A run that reaches one is refused with status 9, which fails the case.
        for case in (*cc.fixed(), *cc.depths(), *(cc.generate(3, i) for i in range(300))):
            for address, *_ in case["accounts"]:
                self.assertGreater(int(address, 16), 0x100)

    def test_names_are_unique(self):
        names = [case["name"] for case in (*cc.fixed(), *cc.depths())]
        self.assertEqual(len(names), len(set(names)))

    def test_seeded_cases_replay_alone_and_cover_the_opcodes(self):
        first = [cc.generate(7, i) for i in range(400)]
        self.assertEqual(first, [cc.generate(7, i) for i in range(400)])
        self.assertNotEqual(first, [cc.generate(8, i) for i in range(400)])
        found = {
            op for case in first for row in ([0, 0, 0, case["bytecode_hex"]], *case["accounts"])
            for op in cases.opcodes(bytes.fromhex(row[3]))
        }
        want = {0x20, 0x3D, 0x3E, 0x54, 0x55, 0x5C, 0x5D, 0xF0, 0xF1, 0xF2, 0xF3, 0xF4, 0xF5, 0xFA, 0xFD, 0xFE, 0xFF}
        self.assertLessEqual(want, found)
        self.assertEqual({case["read_only"] for case in first}, {0, 1})

    def test_the_frame_sees_received_value_and_the_wrapper_as_caller(self):
        case = cc.make(b"\x00", value=9)
        for nested, caller in ((False, ORIGIN), (True, WRAPPER)):
            frame = cc.frame(case, nested)
            self.assertEqual(frame.caller, caller)
            self.assertEqual(frame.accounts[TARGET].balance, cc.ACCOUNTS[TARGET].balance + 9)
            back = ke.rolled_back(frame)
            self.assertEqual(back[TARGET].balance, cc.ACCOUNTS[TARGET].balance)
            self.assertEqual(back[caller].balance, frame.accounts[caller].balance + 9)
            self.assertEqual(back[ORIGIN].nonce, frame.accounts[ORIGIN].nonce)

    def test_unlisted_cases_leave_their_results_unlisted(self):
        touched = 0
        for case in cc.unlisted():
            listed = {row[0] for row in case["accounts"]}
            slots = {(row[0], row[1]) for row in case["slots"]}
            want = case.get("expect", {})
            for address, *_ in want.get("accounts", ()):
                touched += address not in listed
            for address, key, _ in want.get("slots", ()):
                touched += (address, key) not in slots
        self.assertGreaterEqual(touched, 6)


class Depth(unittest.TestCase):
    def test_the_countdown_jumps_to_its_jumpdest(self):
        for case in cc.depths():
            code = bytes.fromhex(case["bytecode_hex"])
            if code[:4] == bytes.fromhex("5f358061"):
                self.assertEqual(code[int.from_bytes(code[4:6], "big")], 0x5B)

    def test_both_sides_of_the_limit_are_asked_of_every_opcode(self):
        rows = [case for case in cc.depths() if case["calldata_hex"]]
        for refused, calls in ((0, 1_023), (1, 1_024)):
            found = [case for case in rows if int(case["calldata_hex"], 16) == calls]
            self.assertEqual(len(found), 6)
            for case in found:
                self.assertEqual(int(case["expect"]["output_hex"], 16), 0x100 if refused else 0x101)

    def test_gas_reaches_the_deepest_frame(self):
        # Under the 63/64 rule, with more gas spent per frame than any chain here spends.
        for case in cc.depths():
            gas = case["gas_limit"]
            for _ in range(1_024):
                gas = (gas - 300) * 63 // 64
            self.assertGreater(gas, 80_000)

    def count(self, frames):
        """The frame counter's result if `frames` may be active."""
        def run(frame):
            left = frame.gas - 140 * frames
            return ke.Outcome(0, left, 0, word(frames), (), dict(frame.slots), dict(frame.accounts), (), ())
        return run

    def test_an_early_or_late_limit_is_reported(self):
        first = [next(iter(cc.depths()))]
        with mock.patch.object(cc, "depths", lambda: first):
            zig = FakeZig(self.count(1_025), floor=0)
            self.assertEqual(kf.depth(FakeBlood(self.count(1_025)), zig), [])
            for frames in (1_024, 1_026):
                failures = kf.depth(FakeBlood(self.count(frames)), zig)
                self.assertTrue(any("expected" in f for f in failures))
                self.assertTrue(any("Zig" in f for f in failures))
                # Agreement between two wrong engines is not enough.
                wrong = FakeZig(self.count(frames), floor=0)
                self.assertTrue(kf.depth(FakeBlood(self.count(frames)), wrong))


class Detection(unittest.TestCase):
    def failures(self, blood=truth, real=truth, **zig):
        return kf.check(kf.witness(), FakeBlood(blood), FakeZig(real, **zig))

    def test_agreement_passes(self):
        self.assertEqual(self.failures(), [])

    def test_every_injected_fault_is_reported(self):
        good = truth(cc.frame(kf.witness(), False))
        self.assertGreaterEqual(len(kf.mutants(good)), 28)
        for make in (kf.mutants, kf.misreports):
            for name in make(good):
                with self.subTest(fault=name):
                    self.assertTrue(self.failures(lambda frame: make(truth(frame))[name]))

    def test_state_that_only_zig_holds_is_reported(self):
        # Nobody listed these, so only Blood's own report can account for them.
        for change in (
            lambda s: s._replace(slots={**s.slots, (cc.B, 99): 1}),
            lambda s: s._replace(accounts={**s.accounts, cc.FUNDED[::-1]: Account(1, 0, b"")}),
        ):
            self.assertTrue(any("Zig" in f for f in self.failures(change=change)))

    def test_refusals_never_pass(self):
        for status in (8, 9, 11, 255):
            bad = failed(status, 0)
            self.assertTrue(any(f.startswith(kf.REFUSED) for f in self.failures(bad, bad)))

    def test_a_failed_frame_may_keep_nothing(self):
        self.assertEqual(self.failures(failed(), failed()), [])
        for bad in (
            failed(refund=1), failed(logs=(Log(cc.A, (), b""),)), failed(slots={(cc.A, 1): 0}),
            failed(accounts={cc.A: Account(1, 1, b"")}), failed(status=2), failed(status=6, left=0, out=b"x"),
        ):
            self.assertTrue(self.failures(bad, bad))

    def test_a_result_that_depends_on_the_seed_is_reported(self):
        for change in (
            lambda ran: ran._replace(left=ran.left - 1),
            lambda ran: ran._replace(new_accounts=ran.new_accounts[::-1]),  # same state, other byte order
        ):
            blood = FakeBlood(other_seed=change)
            self.assertTrue(any("seed" in f for f in kf.check(kf.witness(), blood, FakeZig())))

    def test_a_result_that_depends_on_what_is_listed_is_reported(self):
        # Blood drops every record that the input did not list, once the input lists little.
        case = {**kf.witness(), "slots": [*kf.witness()["slots"], [cc.B.hex(), "0x1", "0x0"]]}

        def forgetful(frame):
            ran = truth(frame)
            if (cc.B, 1) in frame.slots:
                return ran
            return ran._replace(slots={k: v for k, v in ran.slots.items() if k in frame.slots}, new_slots=())

        self.assertEqual(kf.check(case, FakeBlood(), FakeZig()), [])
        self.assertTrue(any("listed" in f for f in kf.check(case, FakeBlood(forgetful), FakeZig())))

    def test_an_expectation_catches_engines_that_agree(self):
        case = {**kf.witness(), "expect": {"status": 0, "used": 49_999}}
        self.assertTrue(any("expected" in f for f in kf.check(case, FakeBlood(), FakeZig())))
        case["expect"] = {"used": 50_000, "slots": [[cc.C.hex(), "0x9", "0x0"]]}
        self.assertEqual(kf.check(case, FakeBlood(), FakeZig()), [])
        case["expect"]["slots"] = [[cc.C.hex(), "0x9", "0x1"]]
        self.assertTrue(any("expected" in f for f in kf.check(case, FakeBlood(), FakeZig())))


class Binding(unittest.TestCase):
    frame = cc.frame(cc.make(b"\x00", slots={(cc.A, 1): 7}), False)
    ACCOUNTS_IN, SLOTS_IN, SLOTS_OUT, ACCOUNTS_OUT, LOGS_OUT, OUT, META = 7, 9, 11, 13, 15, 17, 19

    def execute(self, status=0, trap=0, meta=None, accounts=None, slots=None, stray=()):
        """`stray` lists (argument, offset) bytes that the native function changes on top."""
        packed = ke.ce.pack_accounts(self.frame.accounts) if accounts is None else accounts
        records = ke.pack_slots(self.frame.slots) if slots is None else slots
        words = (0, 60, 5, 0, 0, len(packed), len(records)) if meta is None else meta
        library = mock.MagicMock()
        library.blood_cdylib_last_trap = lambda: trap

        def native(*args):
            self.assertEqual(len(args), 21)
            self.assertEqual((args[10], args[20]), (84, 7))
            self.assertEqual(args[self.SLOTS_IN][:84], ke.pack_slots(self.frame.slots))
            if status == 0:
                args[self.SLOTS_OUT][: len(records)] = records
                args[self.ACCOUNTS_OUT][: len(packed)] = packed
            for i, x in enumerate(words):
                args[self.META][i] = x
            for index, at in stray:
                args[index][at] = 0
            return status

        library.blood_evm_exec_tx_frame = native
        with mock.patch.object(engines.ctypes, "CDLL", return_value=library):
            return ke.Blood("fake").execute(self.frame, bytes(16))

    def test_a_result_is_decoded(self):
        packed = ke.ce.pack_accounts(self.frame.accounts)
        made = ke.ce.pack_account(cc.ABSENT, Account(3, 1, b"\x5b"))
        slots = {(cc.A, 1): 0, (cc.ABSENT, 1 << 255): 9}
        ran = self.execute(accounts=packed + made, slots=ke.pack_slots(slots))
        self.assertEqual((ran.status, ran.left, ran.refund, ran.slots), (0, 60, 5, slots))
        self.assertEqual((ran.new_accounts, ran.new_slots), ((cc.ABSENT,), ((cc.ABSENT, 1 << 255),)))
        self.assertEqual(ran.accounts[cc.ABSENT], Account(3, 1, b"\x5b"))

    def test_a_failure_reports_no_state(self):
        for status, meta in ((1, (0, 60, 0, 0, 0, 0, 0)), (2, (0,) * 7)):
            ran = self.execute(status, meta=meta)
            self.assertEqual((ran.slots, ran.accounts, ran.new_accounts, ran.new_slots), ({}, {}, (), ()))

    def test_impossible_results_are_refused(self):
        packed, records = ke.ce.pack_accounts(self.frame.accounts), ke.pack_slots(self.frame.slots)
        sizes = (len(packed), len(records))
        other = ke.pack_slots({(cc.A, 2): 7})
        for fault in (
            {"trap": 1},
            # Listed records missing, cut, repeated or out of order.
            {"accounts": b""}, {"accounts": packed[:-1]}, {"accounts": packed * 2},
            {"slots": b""}, {"slots": records[:-1]}, {"slots": records * 2}, {"slots": other}, {"slots": other + records},
            # Meta words that no run can have.
            {"meta": (0, self.frame.gas + 1, 0, 0, 0, *sizes)}, {"meta": (0, 0, 0, 5, 0, *sizes)},
            {"meta": (0, 0, 0, 0, 0, sizes[0], ke.SLOTS_CAP + 84)}, {"meta": (0, 60, 5, 0, 0, sizes[0])},
            {"status": 9, "meta": (0, 5, 0, 0, 0, 0, 0)}, {"status": 1, "meta": (0, 5, 0, 0, 0, 0, 84)},
            {"status": 1, "meta": (0, 5, 0, 0, 0, 7, 0)},
        ):
            with self.subTest(fault=fault), self.assertRaises(RuntimeError):
                self.execute(**fault)

    def test_stray_writes_are_refused(self):
        packed = len(ke.ce.pack_accounts(self.frame.accounts))
        quiet = {"status": 2, "meta": (0,) * 7}
        for fault in (
            # Inputs, one byte past what was reported, and one byte past each buffer.
            {"stray": [(self.SLOTS_IN, 83)]}, {"stray": [(self.SLOTS_IN, 84)]}, {"stray": [(self.ACCOUNTS_IN, 0)]},
            {"stray": [(self.SLOTS_OUT, 84)]}, {"stray": [(self.ACCOUNTS_OUT, packed)]},
            {"stray": [(self.LOGS_OUT, 0)]}, {"stray": [(self.OUT, 0)]}, {"stray": [(self.META, 7)]},
            {"stray": [(self.SLOTS_OUT, ke.SLOTS_CAP)]}, {"stray": [(self.ACCOUNTS_OUT, ke.ACCOUNTS_CAP)]},
            {"stray": [(self.LOGS_OUT, ke.LOGS_CAP)]}, {"stray": [(self.OUT, engines.OUT_CAP)]},
            # A failed run may write nothing at all.
            {**quiet, "stray": [(self.SLOTS_OUT, 0)]}, {**quiet, "stray": [(self.ACCOUNTS_OUT, 0)]},
        ):
            with self.subTest(fault=fault), self.assertRaises(RuntimeError):
                self.execute(**fault)

    def test_a_buffer_is_clean_again_after_a_fault(self):
        output = ke.Output(256)
        output.raw[10] = 0
        self.assertEqual(output.take(10), (b"\xa5" * 10, False))
        self.assertEqual(output.take(10), (b"\xa5" * 10, True))
        output.raw[256] = 0
        self.assertFalse(output.take(0)[1])
        self.assertTrue(output.take(256)[1])


class Reading(unittest.TestCase):
    """How Zig's state is collected. A slot or account it misses is a difference it hides."""

    def zig(self, slots, accounts, dumped=None, accessed=((), ())):
        zig = ke.Zig.__new__(ke.Zig)
        zig.known, zig.filled, zig.accessed = set(), set(), accessed
        zig.dumped = lambda handle: dumped or ({}, {})
        zig.account = lambda handle, address: accounts.get(address, Account(0, 0, b""))
        zig.slot = lambda handle, at: slots.get(at, 0)
        return zig

    frame = cc.frame(cc.make(b"\x00", slots={(cc.A, 1): 7}), False)

    def test_accesses_that_the_dump_omits_are_read(self):
        # The dump skips an empty account together with its storage.
        slots, accounts = {(cc.ABSENT, 5): 9}, {cc.C: Account(1, 0, b""), cc.FUNDED: Account(9, 0, b"")}
        zig = self.zig(slots, accounts, accessed=((cc.C,), ((cc.ABSENT, 5), (cc.B, 3))))
        self.assertEqual(zig.poststate(None, self.frame), ke.State(slots, accounts))
        # What was found must be cleared before the next transaction on this handle.
        self.assertLessEqual(set(accounts), zig.known)
        self.assertEqual(zig.filled, {(cc.ABSENT, 5)})

    def test_dumped_state_is_read(self):
        slots, accounts = {(cc.ABSENT, 5): 9}, {cc.ABSENT: Account(1, 0, b"")}
        zig = self.zig(slots, accounts, dumped=(accounts, slots))
        self.assertEqual(zig.poststate(None, self.frame), ke.State(slots, accounts))

    def test_a_dump_that_contradicts_the_getters_is_refused(self):
        for dumped in (({cc.C: Account(1, 0, b"")}, {}), ({}, {(cc.C, 1): 1})):
            with self.assertRaises(RuntimeError):
                self.zig({}, {}, dumped=dumped).poststate(None, self.frame)

    def test_the_access_lists_of_a_result_are_decoded(self):
        addresses = ctypes.create_string_buffer(cc.A + cc.B, 40)
        records = ctypes.create_string_buffer(cc.A + word(1) + cc.C + word(1 << 200), 104)
        result = engines.EvmResult(success=True, gas_left=3)
        result.accessed_addresses, result.accessed_addresses_len = ctypes.addressof(addresses), 2
        result.accessed_storage, result.accessed_storage_len = ctypes.addressof(records), 2
        zig = self.zig({}, {})
        zig.lib = mock.MagicMock()
        self.assertEqual(zig.take_logs(ctypes.pointer(result)), (True, 3, b"", ()))
        self.assertEqual(zig.accessed, ([cc.A, cc.B], [(cc.A, 1), (cc.C, 1 << 200)]))
        zig.lib.guillotine_free_result.assert_called_once()

    def test_the_gas_cap_binds_on_osaka_only(self):
        for fork, error in ((engines.OSAKA, ValueError), (engines.CANCUN, LookupError)):
            zig = self.zig({}, {})
            zig.fork, zig.runs = fork, 0
            zig.handle = mock.MagicMock(side_effect=LookupError)
            with self.assertRaises(error):
                zig.transact(self.frame, TARGET, engines.TX_GAS_CAP + 1, 0, 0, 0)


class CommandLine(unittest.TestCase):
    def main(self, zig, case, depth=()):
        zig.close = lambda: None
        with tempfile.TemporaryDirectory() as directory:
            library, log, replay = (Path(directory, name) for name in ("lib", "out.jsonl", "replay.jsonl"))
            library.write_bytes(b"fake")
            replay.write_text(json.dumps(case) + "\n")
            argv = ["call_fuzz.py", "--blood-lib", str(library), "--zig-lib", str(library)]
            stdout = io.StringIO()
            with (
                mock.patch("sys.argv", [*argv, "--out", str(log), "--replay", str(replay)]),
                mock.patch.object(ke, "Blood", return_value=FakeBlood()),
                mock.patch.object(ke, "Zig", return_value=zig),
                mock.patch.object(kf, "contract", return_value=[]),
                mock.patch.object(kf, "calibrate", return_value=[]),
                mock.patch.object(kf, "depth", return_value=list(depth)),
                mock.patch("sys.stdout", stdout),
                redirect_stderr(io.StringIO()),
            ):
                code = kf.main()
            return code, json.loads(stdout.getvalue()), log.read_text()

    def test_exit_code_follows_the_comparison(self):
        code, summary, log = self.main(FakeZig(), kf.witness())
        self.assertEqual((code, summary["cases_run"], log), (0, 1, ""))
        wrong = FakeZig(lambda frame: truth(frame)._replace(refund=0))
        code, summary, log = self.main(wrong, kf.witness())
        self.assertEqual((code, summary["cases_failed"]), (1, 1))
        self.assertTrue(json.loads(log)["failures"])

    def test_a_depth_failure_fails_the_run(self):
        code, summary, _ = self.main(FakeZig(), kf.witness(), ["too shallow"])
        self.assertEqual((code, summary["contract_failures"]), (1, ["too shallow"]))


if __name__ == "__main__":
    unittest.main()
