"""Slow integration check. Run the real process pool and all three exhaustive sweeps."""

import subprocess
import sys
import unittest
from pathlib import Path


class CampaignCLI(unittest.TestCase):
    def test_report_includes_the_thirteenth_case(self):
        script = Path(__file__).with_name("check.py")
        result = subprocess.run(
            [sys.executable, "-B", str(script), "--jobs", "2", "--random", "13", "--seed", "-22"],
            capture_output=True, text=True, timeout=600,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("random batches of 6 to 10, seed -22: 13 runs,", result.stdout)
        self.assertEqual(result.stdout.splitlines()[-1], "model: OK")


if __name__ == "__main__":
    unittest.main()
