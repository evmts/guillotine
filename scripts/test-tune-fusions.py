"""Cross-check the offline mask objective and fork/operand decoding."""
from collections import Counter
from itertools import combinations
from pathlib import Path
import runpy
import unittest

tuner = runpy.run_path(str(Path(__file__).with_name("tune-fusions.py")))
forks = tuner["FORKS"]


class FusionTunerTests(unittest.TestCase):
    def test_fork_and_significant_width(self):
        code = bytes.fromhex("5f1b60031c68000000000000000001046801000000000000000004616001")
        scan = tuner["sites"]
        pre_shift = list(scan(code, forks.index("BYZANTIUM")))
        self.assertEqual(pre_shift, [(("PUSH_DIV_INLINE", 1),), (("PUSH_DIV_LIMBS2", 1),)])
        self.assertEqual(len(list(scan(code, forks.index("CONSTANTINOPLE")))), 3)
        self.assertEqual(len(list(scan(code, forks.index("SHANGHAI")))), 4)

    def test_selection_matches_exhaustive_oracle(self):
        code = bytes.fromhex("600301806003011460005710600057600157")
        counts = Counter(tuner["sites"](code, forks.index("OSAKA")))
        tags = sorted({tag for site in counts for tag, _ in site})
        for cost in range(4):
            def score(mask):
                saved = sum(n * max([0] + [v for t, v in site if t in mask]) for site, n in counts.items())
                return saved - cost * len(mask), -len(mask)

            option = tuner["build_option"](tuner["optimize"](counts, cost))
            selected = [] if option == "none" else option.split(",")
            best = max(score(m) for n in range(len(tags) + 1) for m in combinations(tags, n))
            self.assertEqual(score(selected), best)


if __name__ == "__main__":
    unittest.main()
