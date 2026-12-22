#!/usr/bin/env python3
"""Checks of the context harness itself. No native library is needed.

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

import cases
import ctx_cases as cc
import ctx_engines as ce
import ctx_fuzz as cf
import engines
import storage_cases as sc
import storage_engines as se

FIXED = list(cc.fixed())


def by_name(name):
    return next(case for case in FIXED if case["name"] == name)


def without_expectation(case):
    return {k: v for k, v in case.items() if k != "expect"}


class FakeBlood:
    """Returns `outcome` whatever it runs. `other` replaces it for the second seed."""

    def __init__(self, outcome, other=None):
        self.outcome, self.other = outcome, other or outcome

    def execute(self, frame, seed):
        return self.outcome if seed == cf.SEEDS[0] else self.other


class FakeZig:
    """Settles transactions whose frame really did `truth`."""

    def __init__(self, truth, extra=()):
        self.truth, self.extra, self.pads = truth, set(extra), []

    def nested(self, frame):
        t = self.truth
        return ce.Nested(t.status == 0, frame.gas - t.left, t.out, t.logs, t.slots, self.extra - set(frame.slots))

    def direct(self, frame, pads):
        self.pads.append(pads)
        t = self.truth
        total = se.base_gas(frame.data, pads) + frame.gas
        left = se.settle(total, t.left, t.refund, se.floor_gas(engines.OSAKA, frame.data))
        return ce.Direct(t.status == 0, left, t.out, t.logs, t.slots, self.extra - set(frame.slots))


GOOD = by_name("logs and a write")


class Encoding(unittest.TestCase):
    def test_config_offsets(self):
        world = {**cc.WORLD, "block_hashes": ["b", 2], "blob_hashes": ["v", 1]}
        case = cc.make(b"\x00", value=0x0102, world=world)
        frame, seed = cc.frame(case, False, {}), bytes(range(16))
        raw, w = ce.pack_config(frame, seed), frame.world
        self.assertEqual(len(raw), 16 + 1 + 5 * 32 + 4 * 8 + 4 * 32 + 2 + 64 + 2 + 32)
        self.assertEqual((raw[:16], raw[16]), (seed, 0))
        rows = {
            17: (32, cc.number(ce.TARGET)), 49: (32, cc.number(ce.ORIGIN)), 81: (32, cc.number(ce.ORIGIN)),
            113: (32, 0x0102), 145: (32, w.gas_price), 177: (8, w.number), 185: (8, w.timestamp),
            193: (8, w.gas_limit), 201: (8, w.chain_id), 209: (32, cc.number(cc.COINBASE)), 241: (32, w.base_fee),
            273: (32, w.prev_randao), 305: (32, w.blob_base_fee), 337: (2, 2), 339: (32, cc.number(w.block_hashes[0])),
            371: (32, cc.number(w.block_hashes[1])), 403: (2, 1), 405: (32, cc.number(w.blob_hashes[0])),
        }
        for at, (size, want) in rows.items():
            with self.subTest(at=at):
                self.assertEqual(int.from_bytes(raw[at : at + size], "big"), want)

    def test_accounts(self):
        raw = ce.pack_accounts({cc.CODED: ce.Account(7, 9, b"\x60\x01"), cc.EMPTY: ce.Account(0, 0, b"")})
        self.assertEqual(raw[:64], cc.CODED + ce.word(7) + (9).to_bytes(8, "big") + (2).to_bytes(4, "big"))
        self.assertEqual(raw[64:66], b"\x60\x01")
        self.assertEqual(raw[66:], cc.EMPTY + bytes(44))

    def test_logs_are_parsed_exactly(self):
        one = ce.TARGET + b"\x02" + ce.word(5) + ce.word(6) + (3).to_bytes(4, "big") + b"abc"
        two = ce.TARGET + b"\x00" + bytes(4)
        want = (ce.Log(ce.TARGET, (ce.word(5), ce.word(6)), b"abc"), ce.Log(ce.TARGET, (), b""))
        self.assertEqual(ce.unpack_logs(one + two, 2), want)
        self.assertEqual(ce.unpack_logs(b"", 0), ())
        five = ce.TARGET + b"\x05" + bytes(5 * 32 + 4)
        for raw, count in ((one + two, 1), (one + two, 3), (one[:-1], 1), (one + b"\x00", 1), (five, 1), (b"", 1)):
            with self.subTest(size=len(raw), count=count), self.assertRaises(RuntimeError):
                ce.unpack_logs(raw, count)


class Frames(unittest.TestCase):
    def test_the_target_has_received_the_value_and_lists_its_code(self):
        frame = cc.frame(cc.make(b"\x30\x00", value=5), False, {1: 2})
        target = frame.accounts[ce.TARGET]
        self.assertEqual(target, ce.Account(cc.ACCOUNTS[ce.TARGET].balance + 5, 1, b"\x30\x00"))
        self.assertEqual((frame.caller, frame.accounts[ce.WRAPPER].code, frame.slots), (ce.ORIGIN, b"", {1: 2}))
        self.assertIn(cc.COINBASE, frame.accounts)

    def test_the_wrapper_calls_the_nested_frame(self):
        frame = cc.frame(cc.make(b"\x00", gas=5_000, value=5), True, {})
        self.assertEqual((frame.caller, frame.value), (ce.WRAPPER, 5))
        self.assertEqual(frame.accounts[ce.WRAPPER].code, ce.wrapper(5_000, 5, 0))
        self.assertEqual(cc.frame(cc.make(b"\x00", gas=2_299, value=5), True, {}).value, 0)

    def test_undoing_the_transaction(self):
        for nested, sender in ((False, ce.ORIGIN), (True, ce.WRAPPER)):
            frame = cc.frame(cc.make(b"\x00", gas=5_000, value=5), nested, {})
            old, now = ce.before(frame, 1_000), frame.accounts
            self.assertEqual(old[ce.TARGET].balance, now[ce.TARGET].balance - 5)
            self.assertEqual(old[ce.ORIGIN].nonce, now[ce.ORIGIN].nonce - 1)
            paid = {ce.ORIGIN: 1_000, ce.WRAPPER: 0}
            paid[sender] += 5
            for address, amount in paid.items():
                self.assertEqual(old[address].balance, now[address].balance + amount)
            self.assertEqual(old[cc.RICH], now[cc.RICH])

    def test_impossible_prestates_are_refused(self):
        poor = {**cc.ACCOUNTS, ce.ORIGIN: ce.Account(0, 0, b"")}
        rich = {**cc.ACCOUNTS, ce.ORIGIN: ce.Account(cases.MASK, 1, b"")}
        for accounts in (poor, rich):
            frame = cc.frame(cc.make(b"\x00", accounts=accounts), False, {})
            with self.assertRaises(ValueError):
                ce.before(frame, 1)

    def test_addresses_differ_in_every_limb(self):
        addresses = [ce.ORIGIN, ce.TARGET, ce.WRAPPER, cc.CODED]
        for shift in (0, 64, 128):
            found = {cc.number(a) >> shift & (1 << 64) - 1 for a in addresses}
            self.assertEqual(len(found), len(addresses))
        self.assertEqual({len(a) for a in [*addresses, *cc.POOL, *cc.SMALL]}, {20})


class Wrapper(unittest.TestCase):
    tail = "5a905f5290036020523d5f60403e3d6040015ff3"

    def test_bytes(self):
        head, target = "365f5f375a5f5f365f", "73" + ce.TARGET.hex()
        self.assertEqual(ce.wrapper(5, 0, 1).hex(), head + target + "6300000005fa" + self.tail)
        amount = "7f" + ce.word(9).hex()
        self.assertEqual(ce.wrapper(2_305, 9, 0).hex(), head + amount + target + "6300000005f1" + self.tail)
        nothing = "7f" + "00" * 32
        self.assertEqual(ce.wrapper(5, 0, 0).hex(), head + nothing + target + "6300000005f1" + self.tail)

    def test_value_needs_a_frame_that_can_take_it(self):
        for gas, value, static in ((2_299, 1, 0), (5_000, 1, 1)):
            with self.assertRaises(ValueError):
                ce.wrapper(gas, value, static)

    def test_overhead(self):
        # PUSH0 x3, CALLDATASIZE, PUSH20, PUSH4 and GAS cost 16; PUSH32 three more.
        self.assertEqual(ce.wrapper_overhead(0, 1, False), 16 + 2_600)
        self.assertEqual(ce.wrapper_overhead(0, 0, True), 19 + 100)
        self.assertEqual(ce.wrapper_overhead(1, 0, False), 19 + 2_600 + 9_000 - 2_300)


class Detection(unittest.TestCase):
    def failures(self, blood, truth=None, case=GOOD, **zig):
        return cf.check(case, FakeBlood(blood), FakeZig(truth or cc.expected(case), **zig))

    def test_agreement_passes(self):
        for case in [c for c in FIXED if "expect" in c][::40]:
            with self.subTest(case=case["name"]):
                self.assertEqual(self.failures(cc.expected(case), case=case), [])

    def witness(self):
        logs = (
            ce.Log(ce.TARGET, (ce.word(5), ce.word(6)), ce.word(0x2A)), ce.Log(ce.TARGET, (ce.word(7),), bytes(3)),
        )
        return cf.witness(), ce.Outcome(0, 90_000, 4_800, ce.word(0x2A), logs, {1: 0})

    def test_every_wrong_field_is_reported_without_an_expectation(self):
        case, good = self.witness()
        self.assertEqual(self.failures(good, good, case), [])
        for name, bad in cf.mutants(good).items():
            with self.subTest(mutant=name):
                self.assertNotEqual(bad, good)
                self.assertTrue(self.failures(bad, good, case))

    def test_witness_requires_both_frame_and_settlement_measurements(self):
        case, good = self.witness()
        direct = cc.frame(case, False, {1: 7})
        nested = cc.frame(case, True, {1: 7})
        for name, bad in cf.mutants(good).items():
            with self.subTest(mutant=name):
                settled = cf.compare_direct(bad, direct, FakeZig(good))[0]
                frame = cf.compare_nested(bad, nested, FakeZig(good))[0]
                if bad.left != good.left and bad.left + bad.refund == good.left + good.refund:
                    self.assertFalse(settled)
                    self.assertTrue(frame)
                self.assertTrue(settled or frame)

    def test_an_expectation_catches_engines_that_agree_on_a_wrong_result(self):
        good = cc.expected(GOOD)
        for bad in (good._replace(left=good.left + 1), good._replace(logs=good.logs[:-1]), good._replace(refund=0)):
            self.assertTrue(self.failures(bad, bad))

    def test_a_failed_frame_may_keep_nothing(self):
        case, pre = without_expectation(GOOD), {1: 7}
        log = cc.expected(GOOD).logs[:1]
        for bad in (
            ce.Outcome(1, 5, 0, b"", log, pre), ce.Outcome(1, 5, 4_800, b"", (), pre),
            ce.Outcome(1, 5, 0, b"", (), {1: 0}), ce.Outcome(2, 5, 0, b"", (), pre),
            ce.Outcome(10, 0, 0, b"x", (), pre), ce.Outcome(6, 0, 0, b"", log, pre),
        ):
            with self.subTest(bad=bad):
                self.assertTrue(self.failures(bad, bad, case))

    def test_refusals_never_pass(self):
        for status in (8, 9, 11, 255):
            bad = ce.Outcome(status, 0, 0, b"", (), {1: 7})
            self.assertTrue(self.failures(bad, bad, without_expectation(GOOD)))

    def test_a_result_that_depends_on_the_seed_is_reported(self):
        good = cc.expected(GOOD)
        blood = FakeBlood(good, good._replace(left=good.left - 1))
        self.assertTrue(any("seed" in f for f in cf.check(GOOD, blood, FakeZig(good))))

    def test_a_storage_key_only_zig_writes_is_reported(self):
        case, good = self.witness()

        class Blood:
            def execute(self, frame, seed):
                return good._replace(slots={**frame.slots, 1: 0})

        class Zig(FakeZig):
            def post(self, got, frame):
                return got._replace(slots={**frame.slots, 1: 0, **({99: 5} if 99 in frame.slots else {})})

            def nested(self, frame):
                return self.post(super().nested(frame), frame)

            def direct(self, frame, pads):
                return self.post(super().direct(frame, pads), frame)

        self.assertTrue(cf.check(case, Blood(), Zig(good, extra={99})))
        self.assertEqual(cf.check(case, Blood(), Zig(good)), [])

    def test_a_transaction_below_the_calldata_floor_runs_only_with_padding(self):
        case = cc.make(b"\x00", data=b"\x01" * 50, gas=10)
        zig, good = FakeZig(None), ce.Outcome(0, 10, 0, b"", (), {})
        zig.truth = good
        self.assertEqual(cf.check(case, FakeBlood(good), zig), [])
        self.assertTrue(zig.pads and 0 not in zig.pads)

    def test_misreadings_each_change_one_input(self):
        frame = cc.frame(cf.observer(), False, {})
        wrong = cf.misreadings(frame)
        self.assertLessEqual(set(ce.World._fields), set(wrong))
        for name, other in wrong.items():
            with self.subTest(input=name):
                self.assertNotEqual(other, frame)
                same = (ce.pack_config(other, bytes(16)), ce.pack_accounts(other.accounts))
                self.assertNotEqual(same, (ce.pack_config(frame, bytes(16)), ce.pack_accounts(frame.accounts)))

    def test_calibration_rejects_an_engine_that_ignores_its_input(self):
        case, good = self.witness()
        with mock.patch.object(cf, "measurements", return_value=[]):
            problems = cf.calibrate(FakeBlood(good), FakeZig(good))
        self.assertTrue(any(p.startswith("observer: an injected fault went unnoticed") for p in problems))
        self.assertFalse(any(p.startswith("witness") for p in problems))


class BloodBinding(unittest.TestCase):
    def execute(self, status=0, meta=(0, 100, 0, 0, 0), trap=0, edit=None):
        library = mock.MagicMock()
        library.blood_cdylib_last_trap = lambda: trap

        def native(code, cl, data, dl, gas, cfg, cfg_len, accounts, al, slots, sl, logs, logs_cap, out, cap, words, wl):
            self.assertEqual((cl, dl, len(cfg), len(accounts), sl, wl), (1, 0, cfg_len, al, 64, 5))
            for i, x in enumerate(meta or ()):
                words[i] = x
            if edit:
                edit(slots, logs)
            return status

        library.blood_evm_exec_ctx = native
        with mock.patch.object(engines.ctypes, "CDLL", return_value=library):
            blood = ce.Blood("fake")
        return blood.execute(cc.frame(cc.make(b"\x00", gas=100), False, {1: 7}), bytes(16))

    def test_a_result_is_decoded(self):
        raw = ce.TARGET + b"\x01" + ce.word(5) + (2).to_bytes(4, "big") + b"hi"

        def edit(slots, logs):
            slots[63] = b"\x09"
            ctypes.memmove(logs, raw, len(raw))

        want = ce.Outcome(0, 60, 5, b"", (ce.Log(ce.TARGET, (ce.word(5),), b"hi"),), {1: 9})
        self.assertEqual(self.execute(meta=(0, 60, 5, len(raw), 1), edit=edit), want)

    def test_traps_and_impossible_results_are_refused(self):
        def key(slots, logs):
            slots[0] = b"\x01"

        def past_slots(slots, logs):
            slots[64] = b"\x00"

        def past_logs(slots, logs):
            logs[ce.LOGS_CAP] = b"\x00"

        for fault in (
            {"trap": 1}, {"meta": None}, {"meta": (0, 101, 0, 0, 0)}, {"meta": (engines.OUT_CAP + 1, 0, 0, 0, 0)},
            {"meta": (0, 0, 0, ce.LOGS_CAP + 1, 0)}, {"meta": (0, 0, 0, 0, 1)}, {"meta": (0, 0, 0, 25, 0)},
            {"status": 8, "meta": (0, 5, 0, 0, 0)}, {"status": 9, "meta": (0, 0, 0, 0, 1)},
            {"edit": key}, {"edit": past_slots}, {"edit": past_logs},
        ):
            with self.subTest(fault=fault), self.assertRaises(RuntimeError):
                self.execute(**fault)


class Cases(unittest.TestCase):
    def test_names_are_unique(self):
        names = [case["name"] for case in FIXED]
        self.assertEqual(len(names), len(set(names)))

    def test_fixed_cases_reach_every_opcode_and_status(self):
        found = {op for case in FIXED for op in cases.opcodes(bytes.fromhex(case["bytecode_hex"]))}
        self.assertEqual(len(cc.CONTEXT_OPS), 25)
        self.assertLessEqual(set(cc.CONTEXT_OPS), found)
        statuses = {case["expect"]["status"] for case in FIXED if "expect" in case}
        self.assertEqual(statuses, {0, 1, 2, 3, 4, 5, 6, 10})

    def test_hand_worked_expectations(self):
        rows = {
            "environment patterns 0x42": (0, 100_000 - 15, ce.word(0x1122334455667788), 0),
            "query 0x31 funded": (0, 100_000 - 2_616, b"\xff" * 32, 0),
            "query 0x3f precompile 0x1": (0, 100_000 - 116, bytes(32), 0),
            "query 0x3f nonce only": (0, 100_000 - 2_616, sc.keccak256(b""), 0),
            "query 0x3f absent": (0, 100_000 - 2_616, bytes(32), 0),
            "query 0x3b after 0x3c": (0, 100_000 - 2_609 - 103 - 13, ce.word(100), 0),
            # PUSH1 33, PUSH1 1, LOG0 375, 264 of data, two words of memory.
            "log0 exact gas": (0, 0, b"", 1),
            "log0 static": (10, 0, b"", 0),
            "logs then revert": (1, None, ce.word(0x2A), 0),
        }
        for name, (status, left, out, logs) in rows.items():
            with self.subTest(name=name):
                got = cc.expected(by_name(name))
                self.assertEqual((got.status, got.out, len(got.logs)), (status, out, logs))
                if left is not None:
                    self.assertEqual(got.left, left)
        self.assertEqual(by_name("log0 exact gas")["gas_limit"], 6 + 375 + 264 + 6)

    def test_extcodecopy_pads_past_the_code(self):
        out = cc.expected(by_name("extcodecopy contract 0x5 0x62 10")).out
        self.assertEqual(out, b"\xff" * 5 + cc.STORED[98:] + bytes(8) + b"\xff" * 17)

    def test_blockhash_window(self):
        def out(n):
            return cc.expected(by_name(f"blockhash {n:#x} at 1000000 of 256")).out

        self.assertEqual(out(999_999), cc.block_hash("n", 0))
        self.assertEqual(out(999_744), cc.block_hash("n", 255))
        for n in (999_743, 1_000_000, 1_000_001, (1 << 64) + 999_999):
            self.assertEqual(out(n), bytes(32))

    def test_hash_lists_do_not_bloat_cases(self):
        self.assertLess(max(len(json.dumps(case)) for case in FIXED), 8_000)
        self.assertLess(max(len(json.dumps(cc.generate(3, i))) for i in range(300)), 16_000)

    def test_seeded_cases_replay_alone_and_cover_the_context_opcodes(self):
        first = [cc.generate(7, i) for i in range(400)]
        self.assertEqual(first[123], cc.generate(7, 123))
        self.assertNotEqual(first, [cc.generate(8, i) for i in range(400)])
        self.assertEqual(first, json.loads(json.dumps(first)))
        found = {op for case in first for op in cases.opcodes(bytes.fromhex(case["bytecode_hex"]))}
        self.assertLessEqual(set(cc.CONTEXT_OPS), found)
        self.assertLessEqual(found, {*cases.SUPPORTED, *cc.UNDEFINED, *sc.STATE_OPS, *cc.CONTEXT_OPS})
        self.assertEqual({case["read_only"] for case in first}, {0, 1})
        self.assertTrue(any(int(case["value"], 16) for case in first))

    def test_every_seeded_frame_can_start(self):
        for i in range(400):
            case = cc.generate(9, i)
            self.assertFalse(case["read_only"] and int(case["value"], 16))
            for nested in (False, True):
                frame = cc.frame(case, nested, sc.slots_of(case["slots"]))
                ce.before(frame, engines.TX_GAS_CAP * frame.world.gas_price)
                ce.pack_config(frame, bytes(16))
                ce.pack_accounts(frame.accounts)


class CommandLine(unittest.TestCase):
    def main(self, truth, replay):
        with tempfile.TemporaryDirectory() as directory:
            library, log = Path(directory, "lib"), Path(directory, "failures.jsonl")
            library.write_bytes(b"fake")
            path = Path(directory, "replay.jsonl")
            path.write_text("".join(json.dumps(case) + "\n" for case in replay))
            argv = ["ctx_fuzz.py", "--blood-lib", str(library), "--zig-lib", str(library), "--out", str(log)]
            stdout, zig = io.StringIO(), FakeZig(truth)
            zig.close = lambda: None
            with (
                mock.patch("sys.argv", [*argv, "--replay", str(path)]),
                mock.patch.object(ce, "Blood", return_value=FakeBlood(cc.expected(GOOD))),
                mock.patch.object(ce, "Zig", return_value=zig),
                mock.patch.object(cf, "contract", return_value=[]),
                mock.patch.object(cf, "calibrate", return_value=[]),
                mock.patch("sys.stdout", stdout),
                redirect_stderr(io.StringIO()),
            ):
                code = cf.main()
            return code, json.loads(stdout.getvalue()), log.read_text()

    def test_replay_reports_agreement_and_mismatch(self):
        good = cc.expected(GOOD)
        code, summary, log = self.main(good, [GOOD])
        self.assertEqual((code, summary["cases_run"], log), (0, 1, ""))
        code, summary, log = self.main(good._replace(logs=()), [GOOD])
        self.assertEqual((code, summary["cases_failed"]), (1, 1))
        self.assertTrue(json.loads(log)["failures"])


class Layout(unittest.TestCase):
    def test_log_entry_matches_evm_c_api_zig(self):
        self.assertEqual(ctypes.sizeof(ce.LogEntry), 56)
        self.assertEqual(ce.LogEntry.topics.offset, 24)
        self.assertEqual(ce.LogEntry.data_len.offset, 48)


if __name__ == "__main__":
    unittest.main()
