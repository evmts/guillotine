#!/usr/bin/env python3
"""Checks of the storage harness itself. No native library is needed.

Every test asks one question: would the harness notice if an engine were wrong?
"""
import ctypes
import hashlib
import io
import json
import tempfile
import unittest
from contextlib import redirect_stderr
from pathlib import Path
from unittest import mock

import cases
import engines
import storage_cases as sc
import storage_engines as se
import storage_fuzz as sf

ETHER_EMPTY = "c5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470"
ABC = "4e03657aea45a94fc7d47ba826c8d667c0d1e6e33a64a036ec44f58fa12d6c45"


class FakeBlood:
    """Returns `outcome`, or the case's own expectation."""

    def __init__(self, outcome=None, other_seed=None):
        self.outcome, self.other_seed = outcome, other_seed

    def execute(self, code, data, gas, read_only, seed, pre):
        if self.other_seed and seed != sf.SEEDS[0]:
            return self.other_seed
        return self.outcome


class FakeZig:
    """Settles a transaction whose frame really did `truth`."""

    def __init__(self, truth, extra=()):
        self.truth, self.extra, self.pads = truth, set(extra), []

    def nested(self, fork, code, data, gas, read_only, pre):
        t = self.truth
        return se.Nested(t.status == 0, gas - t.left, dict(t.slots), self.extra - set(pre))

    def direct(self, fork, code, data, gas, read_only, pre, pads):
        self.pads.append(pads)
        t = self.truth
        total = se.base_gas(data, pads) + gas
        left = se.settle(total, t.left, t.refund, se.floor_gas(fork, data))
        return se.Direct(t.status == 0, left, t.out, dict(t.slots), self.extra - set(pre))


def clear_case():
    """Clears a slot: 5,005 gas and a 4,800 refund."""
    return sc.scripted("clear", [("sstore", 1, 0)], "stop", 100_000, {1: 7})


class Pricing(unittest.TestCase):
    def test_every_sstore_branch_against_the_eip_tables(self):
        # (original, current, new): (warm gas, refund), from EIP-2200 with EIP-2929 and EIP-3529 prices.
        table = {
            (0, 0, 0): (100, 0), (0, 0, 1): (20_000, 0), (0, 1, 0): (100, 19_900),
            (0, 1, 2): (100, 0), (0, 1, 1): (100, 0), (1, 0, 0): (100, 0),
            (1, 0, 1): (100, -2_000), (1, 0, 2): (100, -4_800), (1, 2, 0): (100, 4_800),
            (1, 2, 3): (100, 0), (1, 2, 1): (100, 2_800), (1, 2, 2): (100, 0),
            (1, 1, 0): (2_900, 4_800), (1, 1, 2): (2_900, 0), (1, 1, 1): (100, 0),
        }
        for key, (gas, refund) in table.items():
            with self.subTest(key=key):
                self.assertEqual(sc.sstore_price(*key, cold=False), (gas, refund))
                self.assertEqual(sc.sstore_price(*key, cold=True), (gas + 2_100, refund))

    def test_hand_worked_scripts(self):
        rows = [
            ([("sstore", 1, 0)], "stop", 10_000, 0, (0, 4_995, 4_800, b"", {1: 0})),
            ([("sstore", 1, 0)], "revert", 10_000, 0, (1, 4_991, 0, b"", {1: 7})),
            ([("sstore", 1, 0)], "invalid", 10_000, 0, (6, 0, 0, b"", {1: 7})),
            ([("sstore", 1, 0)], "stop", 10_000, 1, (10, 0, 0, b"", {1: 7})),
            ([("sstore", 1, 7)], "stop", 2_306, 0, (2, 0, 0, b"", {1: 7})),
            ([("sstore", 1, 7)], "stop", 2_307, 0, (0, 101, 0, b"", {1: 7})),
            ([("tstore", 1, 9)], ("tload", 1), 1_000, 0, (0, 778, 0, (9).to_bytes(32, "big"), {1: 7})),
        ]
        for steps, end, gas, static, want in rows:
            with self.subTest(steps=steps, end=end, gas=gas, static=static):
                self.assertEqual(tuple(sc.simulate(steps, end, gas, static, {1: 7})), want)


class Keccak(unittest.TestCase):
    def test_known_digests(self):
        self.assertEqual(sc.keccak256(b"").hex(), ETHER_EMPTY)
        self.assertEqual(sc.keccak256(b"abc").hex(), ABC)

    def test_the_permutation_against_hashlib(self):
        # SHA3-256 is the same sponge with another padding byte.
        for n in (0, 1, 134, 135, 136, 137, 271, 272, 273, 1024):
            data = bytes(i * 7 & 0xFF for i in range(n))
            self.assertEqual(sc.sponge(data, 0x06), hashlib.sha3_256(data).digest(), n)


class Settlement(unittest.TestCase):
    def test_cap_floor_and_plain_refund(self):
        self.assertEqual(se.settle(100_000, 40_000, 4_800, 0), 44_800)
        self.assertEqual(se.settle(100_000, 70_000, 19_900, 0), 76_000)  # 30,000 used: at most 6,000
        self.assertEqual(se.settle(100_000, 78_000, 4_000, 21_000), 79_000)  # the floor hides 3,000

    def test_calldata_prices(self):
        self.assertEqual(se.base_gas(b"\x00\x01", 2), 21_000 + 4 + 16 + 4_800)
        self.assertEqual(se.floor_gas(engines.OSAKA, b"\x00\x01"), 21_000 + 10 + 40)
        self.assertEqual(se.floor_gas(engines.CANCUN, b"\x00\x01"), 0)

    def test_padding_is_the_least_that_exposes_the_refund(self):
        for refund in (0, 1, 4_800, 19_900, 250_000):
            for data in (b"", b"\x01" * 100):
                for used in (0, 5_005, 300_000):
                    base, floor = se.base_gas(data, 0), se.floor_gas(engines.OSAKA, data)

                    def exposed(n):
                        u = base + used + n * se.ADDRESS_GAS
                        return u // 5 > refund and u - refund > floor

                    n = se.padding(base, used, refund, floor)
                    self.assertTrue(exposed(n))
                    self.assertTrue(n == 1 or not exposed(n - 1))


class Wrapper(unittest.TestCase):
    def test_bytes(self):
        head = "365f5f375a5f5f365f"
        tail = "5a905f52900360205260405ff3"
        self.assertEqual(se.wrapper(5, False).hex(), head + "5f6112346300000005f1" + tail)
        self.assertEqual(se.wrapper(5, True).hex(), head + "6112346300000005fa" + tail)

    def test_the_call_can_forward_all_the_gas(self):
        for gas in (0, 1, 62, 63, 64, 1_000, 1_000_000, 15_999_999):
            have = se.forwarding(gas)
            self.assertGreaterEqual(have - have // 64, gas)


class Detection(unittest.TestCase):
    def failures(self, blood, truth=None, case=None, **zig):
        case = case or clear_case()
        truth = truth or sc.expected(case)
        return sf.check(case, FakeBlood(blood), FakeZig(truth, **zig))

    def test_agreement_passes(self):
        for case in (clear_case(), *list(sc.matrix())[::50]):
            self.assertEqual(self.failures(sc.expected(case), case=case), [])

    def test_every_wrong_field_is_reported_without_an_expectation(self):
        case = clear_case()
        good = sc.expected(case)
        del case["expect"]
        self.assertEqual(self.failures(good, good, case), [])
        for name, bad in sf.mutants(good).items():
            with self.subTest(mutant=name):
                self.assertTrue(self.failures(bad, good, case))

    def test_an_expectation_catches_engines_that_agree_on_a_wrong_result(self):
        good = sc.expected(clear_case())
        for name, bad in sf.mutants(good).items():
            with self.subTest(mutant=name):
                self.assertTrue(self.failures(bad, bad))

    def test_a_failed_frame_may_keep_nothing(self):
        case = clear_case()
        del case["expect"]
        for bad in (
            se.Outcome(1, 5, 4_800, b"", {1: 7}),
            se.Outcome(1, 5, 0, b"", {1: 0}),
            se.Outcome(2, 5, 0, b"", {1: 7}),
            se.Outcome(10, 0, 0, b"x", {1: 7}),
        ):
            with self.subTest(bad=bad):
                self.assertTrue(self.failures(bad, bad, case))

    def test_refusals_never_pass(self):
        for status in (8, 9, 11, 255):
            bad = se.Outcome(status, 0, 0, b"", {1: 7})
            self.assertTrue(self.failures(bad, bad))

    def test_a_result_that_depends_on_the_seed_is_reported(self):
        case = clear_case()
        good = sc.expected(case)
        blood = FakeBlood(good, other_seed=good._replace(left=good.left - 1))
        self.assertTrue(any("seed" in f for f in sf.check(case, blood, FakeZig(good))))

    def test_a_key_only_zig_reports_is_added_and_compared(self):
        case = clear_case()
        del case["expect"]

        class Blood:
            seen = []

            def execute(self, code, data, gas, read_only, seed, pre):
                self.seen.append(set(pre))
                return se.Outcome(0, 94_995, 4_800, b"", {**pre, 1: 0})

        class Zig(FakeZig):
            def nested(self, fork, code, data, gas, read_only, pre):
                return super().nested(fork, code, data, gas, read_only, pre)._replace(slots=self.post(pre))

            def direct(self, fork, code, data, gas, read_only, pre, pads):
                return super().direct(fork, code, data, gas, read_only, pre, pads)._replace(slots=self.post(pre))

            def post(self, pre):
                return {**pre, 1: 0, **({99: 5} if 99 in pre else {})}

        blood = Blood()
        failures = sf.check(case, blood, Zig(se.Outcome(0, 94_995, 4_800, b"", {}), extra={99}))
        self.assertTrue(failures)
        self.assertIn({1, 99}, blood.seen)

    def test_a_refund_no_transaction_can_settle_is_reported(self):
        case = clear_case()
        good = sc.expected(case)
        self.assertTrue(any("cap" in f for f in self.failures(good._replace(refund=1 << 40), good)))


class BloodBinding(unittest.TestCase):
    def execute(self, status=0, meta=(0, 100, 0), trap=0, edit=None, pre=None):
        library = mock.MagicMock()
        library.blood_cdylib_last_trap = lambda: trap

        def native(code, cl, data, dl, gas, static, seed, sl, slots, slots_len, out, cap, words, wl):
            self.assertEqual((sl, slots_len % 64, wl), (16, 0, 3))
            if meta is not None:
                words[0], words[1], words[2] = meta
            if edit:
                edit(slots)
            return status

        library.blood_evm_exec_storage = native
        with mock.patch.object(engines.ctypes, "CDLL", return_value=library):
            blood = se.Blood("fake")
        return blood.execute(b"\x00", b"", 100, 0, bytes(16), {1: 7} if pre is None else pre)

    def test_a_result_is_decoded(self):
        def store(slots):
            slots[63] = b"\x09"

        self.assertEqual(self.execute(meta=(0, 60, 5), edit=store), (0, 60, 5, b"", {1: 9}))
        self.assertEqual(self.execute(pre={}), (0, 100, 0, b"", {}))

    def test_traps_and_impossible_results_are_refused(self):
        def key(slots):
            slots[0] = b"\x01"

        def past(slots):
            slots[64] = b"\x00"

        for fault in (
            {"trap": 1}, {"meta": None}, {"meta": (0, 101, 0)}, {"meta": (engines.OUT_CAP + 1, 0, 0)},
            {"status": 8, "meta": (0, 5, 0)}, {"status": 9, "meta": (0, 0, 5)}, {"edit": key}, {"edit": past},
        ):
            with self.subTest(fault=fault), self.assertRaises(RuntimeError):
                self.execute(**fault)


class Cases(unittest.TestCase):
    def test_expectations_only_name_listed_keys(self):
        for case in sc.fixed():
            pre = sc.slots_of(case["slots"])
            self.assertEqual(set(sc.expected(case).slots), set(pre), case["name"])

    def test_names_are_unique(self):
        names = [case["name"] for case in sc.fixed()]
        self.assertEqual(len(names), len(set(names)))

    def test_the_matrix_reaches_every_price(self):
        found = set()
        for original in sc.MATRIX_VALUES:
            for current in sc.MATRIX_VALUES:
                for new in sc.MATRIX_VALUES:
                    found.add(sc.sstore_price(original, current, new, cold=False))
        self.assertEqual(found, {
            (100, 0), (20_000, 0), (2_900, 0), (2_900, 4_800), (100, 19_900),
            (100, 2_800), (100, 4_800), (100, -4_800), (100, -2_000),
        })

    def test_the_sentry_cases_straddle_2300(self):
        statuses = {}
        for case in sc.boundaries():
            if "sentry" in case["name"]:
                statuses.setdefault(case["name"].rsplit(" ", 1)[1], set()).add(case["expect"]["status"])
        self.assertEqual(statuses["2299"], {2})
        self.assertEqual(statuses["2300"], {2})
        self.assertIn(0, statuses["2301"])

    def test_keccak_covers_the_rate_boundaries(self):
        sizes = {len(case["calldata_hex"]) // 2 for case in sc.keccaks()}
        self.assertEqual(sizes, set(range(1025)))

    def test_seeded_cases_replay_alone_and_cover_the_new_opcodes(self):
        first = [sc.generate(7, i) for i in range(400)]
        self.assertEqual(first, [sc.generate(7, i) for i in range(400)])
        self.assertNotEqual(first, [sc.generate(8, i) for i in range(400)])
        found = {op for case in first for op in cases.opcodes(bytes.fromhex(case["bytecode_hex"]))}
        self.assertLessEqual({0x20, 0x54, 0x55, 0x5C, 0x5D, 0xF3, 0xFD}, found)
        self.assertLessEqual(found, set(cases.SUPPORTED) | set(cases.UNDEFINED) | set(sc.STATE_OPS))
        self.assertEqual({case["read_only"] for case in first}, {0, 1})


class Shrinking(unittest.TestCase):
    case = {
        "kind": "storage", "bytecode_hex": "0101015b0101", "calldata_hex": "",
        "gas_limit": 9, "read_only": 0, "slots": [],
    }

    def test_only_the_failing_byte_is_kept(self):
        def check(case):
            return ["bad"] if "5b" in case["bytecode_hex"] else []

        self.assertEqual(sf.shrink(self.case, check)["bytecode_hex"], "5b")

    def test_a_shorter_program_that_is_refused_or_crashes_is_not_a_reproducer(self):
        def check(case):
            if len(case["bytecode_hex"]) < 12:
                raise RuntimeError("trap")
            return ["bad"]

        self.assertEqual(sf.shrink(self.case, check)["bytecode_hex"], self.case["bytecode_hex"])
        refused = lambda case: [sf.REFUSED + " 9"] if len(case["bytecode_hex"]) < 12 else ["bad"]
        self.assertEqual(sf.shrink(self.case, refused)["bytecode_hex"], self.case["bytecode_hex"])


class CommandLine(unittest.TestCase):
    def main(self, truth, *arguments, replay=None):
        with tempfile.TemporaryDirectory() as directory:
            library, log = Path(directory, "lib"), Path(directory, "failures.jsonl")
            library.write_bytes(b"fake")
            argv = ["storage_fuzz.py", "--blood-lib", str(library), "--zig-lib", str(library), "--out", str(log)]
            if replay:
                path = Path(directory, "replay.jsonl")
                path.write_text("".join(json.dumps(case) + "\n" for case in replay))
                argv += ["--replay", str(path)]
            stdout = io.StringIO()
            zig = FakeZig(truth)
            zig.close = lambda: None
            with (
                mock.patch("sys.argv", argv + list(arguments)),
                mock.patch.object(se, "Blood", return_value=FakeBlood(sc.expected(clear_case()))),
                mock.patch.object(se, "Zig", return_value=zig),
                mock.patch.object(sf, "contract", return_value=[]),
                mock.patch.object(sf, "calibrate", return_value=[]),
                mock.patch("sys.stdout", stdout),
                redirect_stderr(io.StringIO()),
            ):
                code = sf.main()
            return code, json.loads(stdout.getvalue()), log.read_text()

    def test_replay_reports_agreement_and_mismatch(self):
        good = sc.expected(clear_case())
        code, summary, log = self.main(good, replay=[clear_case()])
        self.assertEqual((code, summary["cases_run"], log), (0, 1, ""))
        code, summary, log = self.main(good._replace(refund=0), replay=[clear_case()])
        self.assertEqual((code, summary["cases_failed"]), (1, 1))
        self.assertTrue(json.loads(log)["failures"])


class Layout(unittest.TestCase):
    def test_structs_match_evm_c_api_zig(self):
        self.assertEqual(ctypes.sizeof(se.AccessListEntry), 40)
        self.assertEqual(se.AccessListEntry.storage_keys_len.offset, 32)
        self.assertEqual(ctypes.sizeof(se.AccountState), 104)
        self.assertEqual(se.AccountState.nonce.offset, 56)
        self.assertEqual(se.AccountState.storage_count.offset, 96)


if __name__ == "__main__":
    unittest.main()
