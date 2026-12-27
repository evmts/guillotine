"""Regression tests for the random differential campaign's work split."""
import contextlib
import io
import random
import subprocess
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

import check


class RandomJobs(unittest.TestCase):
    def test_exact_count_and_stable_seeds(self):
        for count in (*range(26), 60_000, 1_000_000):
            with self.subTest(count=count):
                jobs = check.random_jobs(901, count)
                self.assertEqual([seed for seed, _ in jobs], list(range(901, 913)))
                self.assertEqual(sum(n for _, n in jobs), count)
                self.assertTrue(all(count // 12 <= n <= (count + 11) // 12 for _, n in jobs))

    def test_remainder_goes_to_the_first_streams(self):
        self.assertEqual(check.random_jobs(-1, 13), [(-1, 2)] + [(k, 1) for k in range(11)])

    def test_fuzz_against_round_robin(self):
        rng = random.Random(0xDD29FE74)
        for _ in range(512):
            count = rng.randrange(4097)
            seed = rng.randrange(-2**80, 2**80)
            with self.subTest(count=count, seed=seed):
                # Assign one case at a time, independently of quotient/remainder arithmetic.
                expected = {seed + k: 0 for k in range(12)}
                for case in range(count):
                    expected[seed + case % 12] += 1
                self.assertEqual(check.random_jobs(seed, count), list(expected.items()))

    def test_work_plan_stays_bounded_for_large_counts(self):
        # Constructing the plan must never require a per-case container.
        def bounded_range(*args):
            indices = range(*args)
            self.assertLessEqual(len(indices), 12)
            return indices

        count = 1_000_001
        with patch.object(check, "range", bounded_range, create=True):
            jobs = check.random_jobs(42, count)
        self.assertEqual(len(jobs), 12)
        self.assertEqual(sum(n for _, n in jobs), count)

    def test_cli_rejects_negative_campaign(self):
        result = subprocess.run(
            [sys.executable, str(Path(check.__file__)), "--random", "-1"],
            capture_output=True, text=True, timeout=10,
        )
        self.assertEqual(result.returncode, 2)
        self.assertIn("--random must be nonnegative", result.stderr)

    def test_runner_does_not_accept_short_campaigns(self):
        class ShortPool:
            def map(self, fn, jobs):
                return [(0, 0, [])]

        with contextlib.redirect_stdout(io.StringIO()):
            self.assertFalse(check.check(ShortPool(), 901, 1))

    def test_small_campaign_really_executes(self):
        for count in (0, 1, 11, 13):
            with self.subTest(count=count):
                results = [check.random_batches(job) for job in check.random_jobs(901, count)]
                self.assertEqual(sum(runs for runs, _, _ in results), count)
                self.assertFalse(any(bad for _, _, bad in results))

    def test_default_seed_streams_unchanged(self):
        self.assertEqual(check.random_jobs(901, 60_000), [(901 + k, 5000) for k in range(12)])


if __name__ == "__main__":
    unittest.main()
