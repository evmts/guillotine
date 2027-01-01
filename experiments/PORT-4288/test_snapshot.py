import json
import os
import random
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from snapshot import MODES, fixture, render, snapshot


class SnapshotTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.path = Path(tmp.name) / "result.abi"

    def test_known_abi(self):
        self.path.write_bytes(bytes.fromhex("00"*31 + "20" + "00"*31 + "03"
                                           + "00"*32 + "ff"*32 + "01" + "00"*31))
        for mode in MODES:
            with self.subTest(mode=mode), snapshot(self.path, mode) as s:
                self.assertEqual(s.count, 3)
                self.assertEqual(s.page(0, 3), (0, 2**256-1, 2**248))
                self.assertNotEqual(s.page(2, 1), (1,))  # endian negative control
                self.assertEqual(s.page(3, 0), ())

    def test_random_windows(self):
        rng = random.Random(4288)
        for _ in range(48):
            n = rng.randrange(260)
            nums = tuple(rng.getrandbits(256) for _ in range(n))
            self.path.write_bytes(bytes(31) + bytes([32]) + n.to_bytes(32, "big")
                                  + b"".join(x.to_bytes(32, "big") for x in nums))
            for mode in MODES:
                with snapshot(self.path, mode) as s:
                    start_bytes = s.bytes_read
                    reads = 0
                    for _ in range(20):
                        first = rng.randrange(n + 1)
                        count = rng.randrange(min(n-first, 64) + 1)
                        self.assertEqual(s.page(first, count), nums[first:first+count])
                        reads += 32*count
                    self.assertEqual(s.bytes_read, 64 + reads if mode == "paged" else 64 + n*32)
                    self.assertEqual(start_bytes, 64 if mode == "paged" else 64 + n*32)

    def test_input_and_window_errors(self):
        w = lambda x: x.to_bytes(32, "big")
        empty = w(32) + w(0)
        for data in (b"", empty[:-1], empty+b"x", w(64)+w(0), w(32)+w(1), w(32)+w(2**256-1)):
            self.path.write_bytes(data)
            for mode in MODES:
                with self.assertRaises(ValueError), snapshot(self.path, mode):
                    self.fail("expected parse error")
        self.path.write_bytes(empty)
        with snapshot(self.path) as s:
            self.assertEqual(s.page(0, 0), ())
        self.path.unlink()
        fixture(self.path, 66)
        with snapshot(self.path) as s:
            for window in ((0, 65), (65, 2), (-1, 1), (1, -1), (67, 0)):
                with self.assertRaises(ValueError):
                    s.page(*window)

    def test_file_replaced_and_short_read(self):
        fixture(self.path, 4)
        with snapshot(self.path) as s:
            expected = s.page(3, 1)
            relocated = self.path.with_suffix(".old")
            os.replace(self.path, relocated)
            fixture(self.path, 1)
            self.assertEqual(s.page(3, 1), expected)
            os.truncate(relocated, 64)
            with self.assertRaisesRegex(ValueError, "short snapshot read"):
                s.page(3, 1)

    def test_cli(self):
        cmd = [sys.executable, "-B", str(Path(__file__).with_name("snapshot.py"))]
        subprocess.check_call(cmd + ["fixture", str(self.path), "3"])
        expected = {"total": 3, "pages": [{"start": 1, "balances": [str(2**256-1), str(2**128)]}]}
        for mode in MODES:
            out = subprocess.check_output(cmd + ["view", str(self.path), "1:2", "--mode", mode])
            self.assertEqual(json.loads(out), expected)
            with snapshot(self.path, mode) as s:
                self.assertEqual(json.loads(render(s, [(1, 2)])), expected)


if __name__ == "__main__":
    unittest.main()
