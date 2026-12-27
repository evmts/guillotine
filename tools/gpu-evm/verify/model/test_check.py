"""Regression tests for the random differential campaign's work split."""
import contextlib
import io
import unittest

import check


class RandomJobs(unittest.TestCase):
    def test_exact_count_and_stable_seeds(self):
        for count in (*range(26), 60_000, 1_000_000):
            with self.subTest(count=count):
                jobs = check.random_jobs(901, count)
                self.assertEqual([seed for seed, _ in jobs], list(range(901, 913)))
                self.assertEqual(sum(n for _, n in jobs), count)
                self.assertTrue(all(count // 12 <= n <= (count + 11) // 12 for _, n in jobs))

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
