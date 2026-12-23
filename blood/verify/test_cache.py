"""Tests for verify_cache.py. Run: python3 -m unittest discover -s blood/verify -p test_cache.py

A missing z3 module fails them.
"""

import contextlib
import io
import json
import sys
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import verify_cache as c  # noqa: E402


def run_main():
    output = io.StringIO()
    with contextlib.redirect_stdout(output):
        code = c.main()
    return code, json.loads(output.getvalue())


class CacheTest(unittest.TestCase):
    def assert_proved(self, results):
        self.assertTrue(results)
        self.assertEqual({name: result for name, result in results.items() if result != "proved"}, {})

    def test_initial_state_satisfies_the_invariant(self):
        results = c.prove_initial()
        self.assertEqual(results.keys(), c.INVARIANT.keys())
        self.assert_proved(results)

    def test_every_step_keeps_the_invariant(self):
        for name, step in c.STEPS.items():
            with self.subTest(step=name):
                results = c.prove_step(name)
                self.assertEqual(results.keys(), {*c.INVARIANT, *c.EVERY_STEP, *step.claims})
                self.assert_proved(results)

    def test_undo_loop(self):
        self.assert_proved(c.loop_lemma())

    def test_reuse_after_truncation(self):
        self.assert_proved(c.reuse_lemma())

    def test_every_step_is_reachable(self):
        self.assertEqual(set(c.FULL_TRACE), set(c.STEPS))
        self.assertEqual(c.check_trace()["answer"], "sat")

    def test_mutants_have_counterexamples_from_the_initial_state(self):
        for name, mutant in c.MUTANTS.items():
            with self.subTest(mutant=name):
                self.assertIn(mutant.step, mutant.trace)
                entry = c.check_mutant(mutant)
                self.assertEqual((entry["mutant"], entry["control"]), ("sat", "unsat"))
                self.assertEqual([step["step"] for step in entry["counterexample"]["trace"]], list(mutant.trace))

    def test_the_induction_step_rejects_every_mutant(self):
        for name, mutant in c.MUTANTS.items():
            with self.subTest(mutant=name):
                self.assertNotEqual(set(c.prove_step(mutant.step, mutant.apply).values()), {"proved"})

    def test_an_old_map_is_mistaken_for_the_new_one_only_at_equal_size(self):
        entry = c.check_mutant(c.MUTANTS["revert keeps the old maps"])
        old, new = (step for step in entry["counterexample"]["trace"] if step["step"] == "set_code")
        self.assertEqual(old["code_size"], new["code_size"])
        self.assertNotEqual(old["code"], new["code"])

    def test_command_line_reports_json(self):
        code, report = run_main()
        self.assertEqual((code, report["passed"]), (0, True))
        self.assertEqual(report["proofs"].keys(), {"initial", *c.STEPS})
        self.assertEqual(report["mutants"].keys(), c.MUTANTS.keys())
        self.assertIn("not a proof of the compiled code", report["scope"])

    def test_command_line_fails_on_a_wrong_step(self):
        broken = c.STEPS["revert"]._replace(apply=c.MUTANTS["revert leaves the index"].apply)
        with mock.patch.dict(c.STEPS, {"revert": broken}):
            code, report = run_main()
        self.assertEqual((code, report["passed"]), (1, False))
        self.assertNotEqual(report["proofs"]["revert"]["lookups are in bounds"], "proved")

    def test_no_answer_is_a_failure(self):
        with mock.patch.object(c, "decide", return_value=("unknown", None)):
            code, report = run_main()
        self.assertEqual((code, report["passed"]), (1, False))
        self.assertEqual(set(report["lemmas"].values()), {"unknown"})


if __name__ == "__main__":
    unittest.main()
