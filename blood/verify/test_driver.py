"""Tests for verify_driver.py. Run: python3 -m unittest discover -s blood/verify -p test_driver.py

A missing z3 module fails them.
"""

import contextlib
import io
import json
import sys
import unittest
from pathlib import Path
from unittest import mock

import z3

sys.path.insert(0, str(Path(__file__).resolve().parent))
import verify_driver as d  # noqa: E402

SOURCE = Path(__file__).resolve().parent.parent / "src" / "call_vm.blood"

# The control flow that the model copies, in source order.
STRAIGHT = (
    "while status == VM_RUNNING {",
    "let op: u8 = if vm.pc < code.len() { code[vm.pc] } else { 0x00 }",
    "if call_is_create_op(op) || call_is_call_op(op) { return VM_RUNNING }",
    "if !mapped && call_is_jump(op) { return VM_RUNNING }",
    "if ctx_is_op(op) {",
    "status = ctx_step(",
    "} else if host_is_storage_op(op) {",
    "status = host_step_storage(",
    "status = vm_step(mut vm, code, input, dests)",
)
PLAIN = (
    "if at == 0 {",
    "f.code, f.input, f.dests, true,",
    "let mapped = j.codes.dests[at].len() == j.codes.codes[at].len()",
    "j.codes.codes[at], f.input, j.codes.dests[at], mapped,",
    "if mapped || status != VM_RUNNING || !call_is_jump(call_next_op(f, j)) { return status }",
    "if !ctx_map_code(mut j.codes, at) { return VM_INTERNAL_ERROR }",
    "j.codes.codes[at], f.input, j.codes.dests[at], true,",
)


def run_main():
    output = io.StringIO()
    with contextlib.redirect_stdout(output):
        code = d.main()
    return code, json.loads(output.getvalue())


class DriverTest(unittest.TestCase):
    def assert_proved(self, results):
        self.assertTrue(results)
        self.assertEqual({name: result for name, result in results.items() if result != "proved"}, {})

    def test_guards_hold_for_exactly_the_listed_opcodes(self):
        expected = {
            d.is_create: {0xF0, 0xF5, 0xFF},
            d.is_call: {0x3D, 0x3E, 0xF1, 0xF2, 0xF4, 0xFA},
            d.is_ctx: {*range(0x30, 0x35), *range(0x3A, 0x3D), *range(0x3F, 0x4B), *range(0xA0, 0xA5)},
            d.is_storage: {0x54, 0x55, 0x5C, 0x5D},
            d.is_jump: {0x56, 0x57},
        }
        for guard, opcodes in expected.items():
            with self.subTest(guard=guard.__name__):
                held = {op for op in range(256) if z3.is_true(z3.simplify(guard(z3.BitVecVal(op, 8))))}
                self.assertEqual(held, opcodes)

    def test_guards_partition_the_opcodes(self):
        self.assert_proved(d.prove_guards())

    def test_simulation(self):
        self.assert_proved(d.prove_simulation())

    def test_example_builds_a_map_between_two_runs(self):
        answer, example = d.search("example")
        self.assertEqual(answer, "sat")
        places = [row["at"] for row in example["new"]]
        self.assertEqual(places[:8], ["enter", "loop", "return", "loop", "loop", "return", "done", "acted"])
        before, after = example["new"][2], example["new"][3]
        self.assertEqual((before["pc"], before["gas"], before["op"]), (after["pc"], after["gas"], after["op"]))
        self.assertIn(before["op"], ("0x56", "0x57"))
        self.assertEqual(example["old"][-1]["action"], "call")

    def test_correct_driver_has_no_counterexample(self):
        for query in ("differs", "loops"):
            with self.subTest(query=query):
                self.assertEqual(d.search(query), ("unsat", None))

    def test_mutants_have_counterexamples_from_entry(self):
        for bug, query in d.MUTANTS.items():
            with self.subTest(mutant=bug):
                answer, witness = d.search(query, bug)
                self.assertEqual(answer, "sat")
                self.assertEqual(witness["new"][0]["at"], "enter")
                if query == "loops":
                    self.assertEqual(witness["new"][1], witness["new"][2])
                else:
                    self.assertNotEqual(witness["old"][-1]["action"], "none")
                    self.assertNotEqual(witness["new"][-1]["action"], "none")

    def test_the_simulation_rejects_every_mutant(self):
        for bug, query in d.MUTANTS.items():
            with self.subTest(mutant=bug):
                broken = "gas, then rank, decreases" if query == "loops" else "the relation is kept"
                self.assertEqual(d.prove_simulation(bug)[broken], "refuted")

    def test_source_still_has_the_modelled_control_flow(self):
        text = " ".join(SOURCE.read_text().split())
        for name, end, lines in (
            ("call_run_straight", "priv fn call_run_plain(", STRAIGHT),
            ("call_run_plain", "priv fn call_halt(", PLAIN),
        ):
            body = text.split(f"priv fn {name}(")[1].split(end)[0]
            at = 0
            for line in lines:
                with self.subTest(function=name, line=line):
                    self.assertIn(line, body[at:])
                    at = body.index(line, at) + len(line)

    def test_command_line_reports_json(self):
        code, report = run_main()
        self.assertEqual((code, report["passed"]), (0, True))
        self.assertEqual(report["mutants"].keys(), d.MUTANTS.keys())
        self.assertIn("not a proof of the compiled code", report["scope"])

    def test_no_answer_is_a_failure(self):
        with mock.patch.object(d, "decide", return_value=("unknown", None)):
            code, report = run_main()
        self.assertEqual((code, report["passed"]), (1, False))
        self.assertEqual(set(report["simulation"].values()), {"unknown"})


if __name__ == "__main__":
    unittest.main()
