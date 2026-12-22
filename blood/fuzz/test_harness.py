#!/usr/bin/env python3
"""Checks of the harness itself. No native library is needed.

Every test here asks one question: would the harness notice if an engine were wrong?
"""
import ctypes
import io
import json
import random
import tempfile
import types
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock

import cases
import engines
import fuzz

M = cases.MASK


class FakeBlood:
    def __init__(self, outcome=(0, 78, b"\x05"), op_status=0, op_delta=0):
        self.outcome, self.op_status, self.op_delta = outcome, op_status, op_delta

    def op(self, op, a, b, c):
        return self.op_status, ((cases.OPS[op][2](a, b, c) + self.op_delta) & M).to_bytes(32, "big")

    def run(self, code, data, gas):
        return self.outcome


class FakeZig:
    def __init__(self, outcome=(True, 78, b"\x05")):
        self.outcome = outcome

    def run(self, code, data, gas, osaka=False):
        self.osaka = osaka
        return self.outcome


class Library:
    """The exports of a Blood library. A trapped call returns 0 and sets the trap flag."""

    def __init__(self, status=0, meta=(0, 100), trap=0, reports_traps=True, clears_traps=True, delta=0):
        self.trap = trap

        def u256_op(op, a, a_len, b, b_len, c, c_len, out, out_len):
            if a is None:
                self.trap = int(reports_traps)
                return 0
            if clears_traps:
                self.trap = trap
            if (a_len, b_len, c_len, out_len) != (32, 32, 32, 32):
                return 8
            if op not in cases.OPS:
                return 6
            value = cases.OPS[op][2](*(int.from_bytes(x, "big") for x in (a, b, c)))
            out.raw = ((value + delta) & M).to_bytes(32, "big")
            return 0

        def exec_raw(code, code_len, data, data_len, gas, out, cap, words, words_len):
            if meta is not None:
                words[0], words[1] = meta
            return status

        self.blood_u256_op, self.blood_evm_exec_raw = u256_op, exec_raw
        self.blood_cdylib_last_trap = lambda: self.trap


def load(library):
    with mock.patch.object(engines.ctypes, "CDLL", return_value=library):
        return engines.Blood("fake")


class Binding(unittest.TestCase):
    def run_with(self, **library):
        return load(Library(**library)).run(b"\x00", b"", 100)

    def test_possible_results_are_returned(self):
        self.assertEqual(self.run_with(), (0, 100, b""))
        self.assertEqual(self.run_with(status=9, meta=(0, 0)), (9, 0, b""))

    def test_a_trap_is_never_a_result(self):
        # The status and metadata look like a clean STOP. Only the flag tells them apart.
        with self.assertRaisesRegex(RuntimeError, "trap"):
            self.run_with(trap=1)
        with self.assertRaisesRegex(RuntimeError, "trap"):
            load(Library(trap=1)).op(0x01, 1, 2, 0)

    def test_impossible_metadata_is_refused(self):
        for status in (0, 1, 8, 9):
            for meta in (None, (engines.OUT_CAP + 1, 0), (0, 101)):
                with self.subTest(status=status, meta=meta), self.assertRaises(RuntimeError):
                    self.run_with(status=status, meta=meta)

    def test_statuses_8_and_9_must_zero_the_metadata(self):
        for status in (8, 9):
            for meta in ((0, 5), (5, 0)):
                with self.subTest(status=status, meta=meta), self.assertRaises(RuntimeError):
                    self.run_with(status=status, meta=meta)


class Contract(unittest.TestCase):
    def test_a_conforming_library_passes(self):
        self.assertEqual(fuzz.word_contract(load(Library())), [])

    def test_a_trap_flag_that_stays_clear_or_stays_set_fails(self):
        self.assertTrue(fuzz.word_contract(load(Library(reports_traps=False))))
        self.assertTrue(fuzz.word_contract(load(Library(clears_traps=False))))

    def test_a_trap_that_returns_the_expected_status_fails(self):
        self.assertTrue(fuzz.word_contract(load(Library(trap=1))))

    def test_vm_contract_reports_nonzero_metadata_on_a_refusal(self):
        failures = fuzz.vm_contract(load(Library(status=9, meta=(0, 5))))
        self.assertTrue(any("ADDRESS" in f or "gas_left=5" in f for f in failures))

    def vm(self, checks_cap=True, empty_gas=0, writes=False):
        """vm_contract's verdict on a library that conforms, apart from the given faults."""
        programs = {  # code: (status, output length, gas used)
            "": (0, 0, 0),
            "00": (0, 0, 0),
            "5f5ff3": (0, 0, 4),
            "5f5ffd": (1, 0, 4),
            "60015f5260205ff3": (0, 32, 16),
            "30": (9, 0, None),
            "5f630100000052": (7, 0, None),
        }

        def exec_raw(code, code_len, data, data_len, gas, out, cap, words, words_len):
            if words_len != 2:
                return 8
            status, size, used = programs[(code or b"").hex()]
            if checks_cap and size > cap:
                status, size, used = 8, 0, None
            if writes and out is not None:
                out[0] = b"\x00"
            words[0], words[1] = size, 0 if used is None else gas - used - (0 if size else empty_gas)
            return status

        library = Library()
        library.blood_evm_exec_raw = exec_raw
        return fuzz.vm_contract(load(library))

    def test_a_conforming_vm_passes(self):
        self.assertEqual(self.vm(), [])

    def test_vm_contract_covers_zero_length_output(self):
        self.assertTrue(any("32 bytes into 0" in f for f in self.vm(checks_cap=False)))
        self.assertTrue(any("cap=0" in f and "outside" in f for f in self.vm(writes=True)))
        wrong_gas = self.vm(empty_gas=1)
        for code in ("", "00", "5f5ff3", "5f5ffd"):
            self.assertTrue(any(f"exec_raw({code}, cap=0" in f for f in wrong_gas), code)
        self.assertTrue(any("NULL" in f for f in wrong_gas))


class ZigFork(unittest.TestCase):
    clz = bytes.fromhex("5f351e")

    def run_with(self, left, data, osaka=True):
        """Run CLZ with 100 frame gas on a library that reports `left`: (result, fork)."""
        library = mock.MagicMock()
        with mock.patch.object(engines.ctypes, "CDLL", return_value=library):
            zig = engines.Zig("fake")
        with mock.patch.object(zig, "take", return_value=(True, left, b"")):
            result = zig.run(self.clz, data, 100, osaka)
        return result, library.guillotine_evm_create_with_fork.call_args.args[1]

    def test_calldata_with_clz_runs_on_osaka_only_when_asked(self):
        self.assertEqual(self.run_with(73, b"\x01"), ((True, 73, b""), engines.OSAKA))
        with self.assertRaises(ValueError):
            self.run_with(73, b"\x01", osaka=False)

    def test_gas_that_the_floor_may_hide_is_refused(self):
        # The floor adds 24 gas for a nonzero byte and 6 for a zero byte.
        for data, extra in ((b"\x01", 24), (b"\x00", 6), (b"\x00\x01", 30)):
            with self.subTest(data=data):
                self.assertEqual(self.run_with(99 - extra, data)[0][1], 99 - extra)
                with self.assertRaisesRegex(RuntimeError, "floor"):
                    self.run_with(100 - extra, data)


class Fixed(unittest.TestCase):
    def test_osaka_marks_exactly_the_clz_cases_with_calldata(self):
        marked = {}
        for case in cases.fixed():
            code, data = bytes.fromhex(case["bytecode_hex"]), bytes.fromhex(case["calldata_hex"])
            self.assertEqual(case.get("osaka", False), not cases.comparable(code, data))
            if "osaka" in case:
                want = case["expect"]
                marked[case["name"]] = (want["status"], want["gas_left"], want["output_hex"])
                self.assertGreater(case["gas_limit"] - want["gas_left"], engines.floor_extra(data))
        word = lambda x: x.to_bytes(32, "big").hex()
        self.assertEqual(marked, {
            "clz of a nonzero calldata byte": (0, 73, word(7)),
            "clz of a zero calldata byte": (0, 77, word(256)),
            "clz of calldata with exact gas": (0, 0, word(7)),
            "clz of calldata one gas short": (2, 0, ""),
        })

    def test_check_passes_the_fork_to_zig(self):
        for case in cases.fixed():
            zig = FakeZig()
            fuzz.check(case, FakeBlood(), zig)
            self.assertEqual(zig.osaka, "osaka" in case)


class ZigTier(unittest.TestCase):
    def zig(self, reported_tier0):
        library = mock.MagicMock()

        def report(handle, options):
            options._obj.enable_cold_tier0 = reported_tier0
            return True

        library.guillotine_get_execution_options.side_effect = report
        with mock.patch.object(engines.ctypes, "CDLL", return_value=library):
            return library, engines.Zig("fake", warm=True)

    def test_warm_handles_turn_tier_0_off(self):
        library, zig = self.zig(False)
        zig.handle(engines.OSAKA)
        options = library.guillotine_evm_create_with_options.call_args.args[1]._obj
        self.assertFalse(options.enable_cold_tier0)
        library.guillotine_evm_create_with_fork.assert_not_called()

    def test_a_library_that_ignores_the_tier_is_refused(self):
        with self.assertRaises(RuntimeError):
            self.zig(True)[1].handle(engines.OSAKA)

    def test_warm_handles_exist_only_for_osaka(self):
        with self.assertRaises(ValueError):
            self.zig(False)[1].handle(engines.CANCUN)


class CommandLine(unittest.TestCase):
    def main(self, library, *arguments):
        """Run main() in a temporary directory: (exit code, summary, failure log)."""
        with tempfile.TemporaryDirectory() as directory:
            path, log = Path(directory, "lib"), Path(directory, "failures.jsonl")
            path.write_bytes(b"fake")
            argv = ["fuzz.py", "--blood-lib", str(path), "--out", str(log), *arguments]
            stdout = io.StringIO()
            with (
                mock.patch("sys.argv", argv),
                mock.patch.object(engines.ctypes, "CDLL", return_value=library),
                redirect_stdout(stdout),
                redirect_stderr(io.StringIO()),
            ):
                code = fuzz.main()
            return code, json.loads(stdout.getvalue()), log.read_text()

    def test_u256_only_runs_without_zig_and_says_so(self):
        code, summary, log = self.main(Library(), "--u256-only", "--count", "50")
        self.assertEqual((code, log), (0, ""))
        self.assertEqual(summary["mode"], "u256-only")
        self.assertIsNone(summary["zig_lib"])
        self.assertEqual(summary["cases_run"], len(list(cases.boundaries())) + 50)

    def test_u256_only_reports_a_wrong_result(self):
        code, summary, log = self.main(Library(delta=1), "--u256-only", "--count", "1", "--max-failures", "2")
        self.assertEqual((code, summary["cases_failed"]), (1, 2))
        self.assertEqual(len(log.splitlines()), 2)

    def test_exactly_one_mode_must_be_chosen(self):
        for arguments in ((), ("--u256-only", "--zig-lib", "zig")):
            with self.subTest(arguments=arguments), self.assertRaises(SystemExit):
                self.main(Library(), *arguments)


class Oracle(unittest.TestCase):
    def test_known_values(self):
        low = 1 << 255
        for op, a, b, c, want in [
            (0x01, M, 1, 0, 0),
            (0x03, 0, 1, 0, M),
            (0x04, 7, 0, 0, 0),
            (0x05, low, M, 0, low),
            (0x05, M - 6, 2, 0, M - 2),
            (0x07, M - 6, 3, 0, M),
            (0x08, M, M, 0, 0),
            (0x08, M, 2, M, 2),
            (0x09, M, M, 12, 9),
            (0x0A, 2, 256, 0, 0),
            (0x0A, 0, 0, 0, 1),
            (0x0B, 0, 0xFF, 0, M),
            (0x0B, 31, 0xFF, 0, 0xFF),
            (0x0B, M, 0xFF, 0, 0xFF),
            (0x12, M, 0, 0, 1),
            (0x13, M, 0, 0, 0),
            (0x1A, 31, 0xAB, 0, 0xAB),
            (0x1A, 32, M, 0, 0),
            (0x1B, 256, 1, 0, 0),
            (0x1C, 255, M, 0, 1),
            (0x1D, 256, low, 0, M),
            (0x1D, 256, low - 1, 0, 0),
            (0x1E, 0, 0, 0, 256),
            (0x1E, 1, 0, 0, 255),
            (0x1E, M, 0, 0, 0),
        ]:
            with self.subTest(op=hex(op), a=hex(a), b=hex(b)):
                self.assertEqual(cases.OPS[op][2](a, b, c), want)


class Generator(unittest.TestCase):
    def test_same_seed_and_index_give_the_same_case(self):
        first = [cases.generate(7, i) for i in range(200)]
        self.assertEqual(first, [cases.generate(7, i) for i in range(200)])
        self.assertNotEqual(first, [cases.generate(8, i) for i in range(200)])

    def test_programs_use_only_opcodes_in_scope(self):
        allowed = set(cases.SUPPORTED) | set(cases.UNDEFINED)
        immediate = 0
        for i in range(2000):
            r = random.Random(i)
            code, data = cases.program(r)
            found = list(cases.opcodes(code))
            self.assertLessEqual(set(found), allowed)
            self.assertFalse(data and 0x1E in found)
            immediate += bool(data) and 0x1E in code
        self.assertTrue(immediate, "no calldata program carries 0x1e as push data")

    def test_push_data_is_not_an_opcode(self):
        for code, want in [("601e", [0x60]), ("611e1e1e", [0x61, 0x1E]), ("5f1e", [0x5F, 0x1E]), ("7f1e", [0x7F])]:
            self.assertEqual(list(cases.opcodes(bytes.fromhex(code))), want)
        self.assertTrue(cases.comparable(b"\x60\x1e", b"x"))
        self.assertFalse(cases.comparable(b"\x5f\x1e", b"x"))
        self.assertTrue(cases.comparable(b"\x5f\x1e", b""))

    def test_seeded_operations_match_the_differential_cases(self):
        for start in (4, 5):
            found = list(cases.operations(1, start, 3))
            self.assertEqual([c["index"] for c in found], [start + start % 2 + 2 * i for i in range(3)])
            self.assertEqual(found, [cases.generate(1, c["index"]) for c in found])
            self.assertEqual({c["kind"] for c in found}, {"op"})

    def test_boundary_set_covers_every_operation(self):
        self.assertEqual({c["op"] for c in cases.boundaries()}, set(cases.OPS))


class Comparison(unittest.TestCase):
    case = {"kind": "bytecode", "bytecode_hex": "00", "calldata_hex": "", "gas_limit": 100}

    def failures(self, blood, zig=(True, 78, b"\x05"), case=None):
        return fuzz.check(case or self.case, FakeBlood(blood), FakeZig(zig))

    def test_agreement_passes(self):
        self.assertEqual(self.failures((0, 78, b"\x05")), [])
        self.assertEqual(self.failures((1, 9, b"x"), (False, 9, b"x")), [])
        for status in range(2, 8):
            self.assertEqual(self.failures((status, 0, b""), (False, 0, b"")), [])

    def test_each_wrong_field_is_reported(self):
        for wrong in [(1, 78, b"\x05"), (0, 77, b"\x05"), (0, 78, b"\x06"), (0, 78, b"")]:
            with self.subTest(wrong=wrong):
                self.assertTrue(self.failures(wrong))

    def test_harness_statuses_never_pass(self):
        for status in (8, 9, 10, 255):
            for zig in ((True, 0, b""), (False, 0, b"")):
                self.assertTrue(self.failures((status, 0, b""), zig))

    def test_a_halt_that_keeps_gas_or_output_fails_even_if_zig_agrees(self):
        self.assertTrue(self.failures((4, 5, b""), (False, 5, b"")))
        self.assertTrue(self.failures((4, 0, b"x"), (False, 0, b"x")))

    def test_exact_expectation_separates_halt_reasons(self):
        case = dict(self.case, expect={"status": 3, "gas_left": 0, "output_hex": ""})
        self.assertEqual(self.failures((3, 0, b""), (False, 0, b""), case), [])
        self.assertTrue(self.failures((4, 0, b""), (False, 0, b""), case))

    def test_operation_faults_are_reported(self):
        case = cases.op_case(0x01, 2, 3, 0)
        word = (5).to_bytes(32, "big")
        gas = 100_000 - 22  # three gas each for two PUSH32 and ADD, 13 to return a word
        good = FakeBlood((0, gas, word))
        self.assertEqual(fuzz.check(case, good, FakeZig((True, gas, word))), [])
        for bad in (FakeBlood((0, gas, word), op_delta=1), FakeBlood((0, gas, word), op_status=6)):
            self.assertTrue(fuzz.check(case, bad, FakeZig((True, gas, word))))
        both = (6).to_bytes(32, "big")
        self.assertTrue(fuzz.check(case, FakeBlood((0, gas, both)), FakeZig((True, gas, both))))


class Failures(unittest.TestCase):
    def test_shrink_keeps_only_the_failing_byte(self):
        class Blood:
            def run(self, code, data, gas):
                return (0, 1 if 0x02 in code else 2, b"")

        case = {
            "kind": "bytecode",
            "bytecode_hex": "010101010201010101",
            "calldata_hex": "",
            "gas_limit": 9,
        }
        small = fuzz.shrink(case, Blood(), FakeZig((True, 2, b"")))
        self.assertEqual(small["bytecode_hex"], "02")

    def test_shrink_never_turns_push_data_into_clz_with_calldata(self):
        class Zig(FakeZig):
            def run(self, code, data, gas):
                if not cases.comparable(code, data):
                    raise ValueError("no fork")
                return self.outcome

        case = {"kind": "bytecode", "bytecode_hex": "601e", "calldata_hex": "01", "gas_limit": 9}
        small = fuzz.shrink(case, FakeBlood((0, 1, b"")), Zig((True, 2, b"")))
        self.assertNotIn(0x1E, cases.opcodes(bytes.fromhex(small["bytecode_hex"])))

    def test_reproducer_is_replayable_json(self):
        log = io.StringIO()
        case = dict(cases.generate(1, 1), kind="bytecode", bytecode_hex="00", calldata_hex="", gas_limit=5)
        blood, zig = FakeBlood((0, 1, b"")), FakeZig((True, 2, b""))
        with redirect_stderr(io.StringIO()):
            count = fuzz.campaign(
                [case], lambda c: fuzz.check(c, blood, zig), lambda c: fuzz.shrink(c, blood, zig), log, 10
            )
        self.assertEqual(count, (1, 1))
        saved = json.loads(log.getvalue())
        self.assertTrue(saved["failures"])
        self.assertTrue(fuzz.check(saved, FakeBlood((0, 1, b"")), FakeZig((True, 2, b""))))


class Layout(unittest.TestCase):
    def test_structs_match_the_pins_in_evm_c_api_zig(self):
        for struct, size, field, offset in [
            (engines.BlockInfo, 104, "prev_randao", 72),
            (engines.CallParams, 136, "salt", 97),
            (engines.EvmResult, 144, "trace_json_len", 136),
            (engines.ExecutionOptions, 24, "cold_tier0_osr_gas", 16),
        ]:
            self.assertEqual(ctypes.sizeof(struct), size)
            self.assertEqual(getattr(struct, field).offset, offset)


if __name__ == "__main__":
    unittest.main()
