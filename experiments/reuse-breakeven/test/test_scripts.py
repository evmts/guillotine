import json, pathlib, sys, tempfile, unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import abi, analyze, corpus  # noqa: E402

NAMES = [f"c{i}" for i in range(100)]


def session(ratio, scale=1.0, names=NAMES):
    """Interpreter time n, jit time n / ratio(name, n), scaled."""
    cells = {}
    for c in names:
        for n in analyze.COUNTS:
            cells[c, "interp", n] = [n * 1000.0 * scale]
            cells[c, "jit", n] = [n * 1000.0 * scale / ratio(c, n)]
    return cells


def flipping(count):
    return lambda c, n: (0.5 if n < 32 else 2.0) if int(c[1:]) < count else 2.0


class Abi(unittest.TestCase):
    def test_keccak_known_answers(self):
        self.assertEqual(abi.keccak256(b"").hex(), "c5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470")
        # Empty-list RLP hash (Ethereum's EMPTY_OMMERS_HASH) and a two-block input's length rule.
        self.assertEqual(abi.keccak256(b"\xc0").hex(), "1dcc4de8dec75d7aab85b567b6ccd41ad312451b948a7413f0a142fd40d49347")
        self.assertEqual(len({abi.keccak256(b"a" * n) for n in (135, 136, 137, 272)}), 4)

    def test_calldata_layout(self):
        call = abi.calldata({"name": "transfer", "inputs": [{"type": "address"}, {"type": "uint256"}]})
        self.assertEqual(call.hex(), "a9059cbb" + "00" * 12 + "22" * 20 + "00" * 31 + "01")
        # f(uint256[],bool): offset 0x40, true, then length 2 and two items.
        words = abi.encode_all([{"type": "uint256[]"}, {"type": "bool"}])
        self.assertEqual([int.from_bytes(words[i : i + 32], "big") for i in range(0, len(words), 32)], [64, 1, 2, 1, 1])
        self.assertFalse(abi.dynamic({"type": "uint256[3]"}))
        self.assertTrue(abi.dynamic({"type": "tuple", "components": [{"type": "string"}]}))
        self.assertEqual(abi.canonical({"type": "tuple[2]", "components": [{"type": "bool"}]}), "(bool)[2]")


class Corpus(unittest.TestCase):
    def test_metadata_is_ignored_when_deduplicating(self):
        self.assertEqual(corpus.body("6001" + "a2646970" + "0004"), "6001")
        self.assertEqual(corpus.body("60016002"), "60016002")

    def test_selection_takes_median_gas_and_round_robins(self):
        def cand(name, package, count=3):
            return {"name": name, "category": "npm", "pin": {"source": f"npm:{package}:{name}", "sha256": ""},
                    "tx": {}, "functions": [f"f{i}" for i in range(count)], "inputs": [f"0x0{i}" for i in range(count)]}
        cands = [cand("a1", "a"), cand("a2", "a"), cand("b1", "b"), cand("dead", "b")]
        cands += [{**cand(n, "tree"), "category": "mainnet"} for n in ("slow", "fast")]
        probe = [{"name": n, "input": i, "gas": g, "success": True}
                 for n in ("a1", "a2", "b1", "slow", "fast") for i, g in enumerate((900, 100, 500))]
        probe += [{"name": "dead", "input": 0, "gas": 1, "success": False}]
        chosen = corpus.select(cands, probe, {"slow": 2_000_000, "fast": 900_000}, size=4)
        self.assertEqual([c["name"] for c in chosen], ["fast", "a1", "b1", "a2"])
        self.assertEqual((chosen[0]["function"], chosen[0]["tx"]["input"]), ("f2", "0x02"))
        with self.assertRaises(SystemExit):
            corpus.select(cands, probe, {"slow": 0, "fast": 0}, size=6)

    def test_fetch_refuses_a_changed_tarball(self):
        with tempfile.TemporaryDirectory() as d:
            (pathlib.Path(d) / "pkg-1.0.0.tgz").write_bytes(b"changed")
            with self.assertRaises(SystemExit):
                corpus.fetch("pkg", "1.0.0", "00" * 32, pathlib.Path(d))

    def test_committed_manifest_is_100_distinct_contracts(self):
        rows = json.loads((ROOT / "corpus.manifest.json").read_text())
        self.assertEqual(len(rows), 100)
        self.assertEqual(len({r["code_sha256"] for r in rows}), 100)
        self.assertEqual(len({r["name"] for r in rows}), 100)


class Analysis(unittest.TestCase):
    def run_all(self, ratio, scales=(1, 1, 1, 1, 1), failures=None, names=NAMES):
        return analyze.analyze([session(ratio, s, names) for s in scales], failures or {}, names)

    def test_crossover(self):
        self.assertEqual(analyze.crossover([2.0] * 11), 1.0)
        self.assertIsNone(analyze.crossover([0.9] * 11))
        # 1/2 at n=1, 2 at n=2: parity halfway in log space.
        self.assertAlmostEqual(analyze.crossover([0.5] + [2.0] * 10), 2**0.5)

    def test_flip_needs_the_gap_on_both_sides_and_the_right_order(self):
        self.assertTrue(analyze.flips([0.8, 1.0, 1.2]))
        self.assertFalse(analyze.flips([0.9, 1.0, 1.2]))
        self.assertFalse(analyze.flips([0.8, 1.0, 1.1]))
        self.assertFalse(analyze.flips([1.2, 1.0, 0.8]))
        self.assertTrue(analyze.flips([1 / 1.15, 1.15]))

    def test_go_boundary(self):
        self.assertEqual(self.run_all(flipping(20))["verdict"]["decision"], "GO")
        self.assertEqual(self.run_all(flipping(19))["verdict"]["decision"], "NO_GO")

    def test_a_flip_must_hold_in_every_session(self):
        sessions = [session(flipping(30)) for _ in range(4)] + [session(flipping(10))]
        result = analyze.analyze(sessions, {}, NAMES)
        self.assertEqual((result["summary"]["flips"], result["summary"]["flips_in_every_session"]), (30, 10))
        self.assertEqual(result["verdict"]["decision"], "NO_GO")

    def test_noise_kills(self):
        # Sample CV of these scales is 7.9%.
        self.assertEqual(self.run_all(flipping(50), (0.9, 0.95, 1, 1.05, 1.1))["verdict"]["decision"], "KILL")
        self.assertEqual(self.run_all(flipping(50), (0.98, 0.99, 1, 1.01, 1.02))["verdict"]["decision"], "GO")

    def test_shared_slowdown_is_noise_in_time_but_not_in_the_ratio(self):
        summary = self.run_all(flipping(50), (1, 1, 1, 1, 1.5))["summary"]
        self.assertGreater(summary["noise_median_cv"], 0.05)
        self.assertAlmostEqual(summary["ratio_noise_median_cv"], 0)

    def test_output_failures_kill_above_ten_and_never_count_as_flips(self):
        ten = {n: "x" for n in NAMES[:10]}
        result = self.run_all(flipping(25), failures=ten)
        self.assertEqual((result["verdict"]["decision"], result["summary"]["flips"]), ("NO_GO", 15))
        self.assertEqual(self.run_all(flipping(50), failures={**ten, "c10": "x"})["verdict"]["decision"], "KILL")

    def test_partial_runs_never_reach_a_verdict(self):
        self.assertEqual(self.run_all(flipping(50), (1, 1, 1, 1))["verdict"]["decision"], "INCOMPLETE")
        self.assertEqual(self.run_all(flipping(50), names=NAMES[:99])["verdict"]["decision"], "INCOMPLETE")
        with self.assertRaises(SystemExit):
            self.run_all(flipping(50), (1,))
        broken = [session(flipping(50)) for _ in range(5)]
        del broken[2]["c3", "jit", 64]
        with self.assertRaises(SystemExit):
            analyze.analyze(broken, {}, NAMES)

    def test_output_check_against_revm(self):
        good = {"name": "a", "success": True, "stable": True, "output": "0x01", "gas": 21000, "native": 1, "interpreted": 0}
        revm = [{"workload": "a", "status": "ok", "output_hex": "0x01", "gas_used": 21000}]
        pair = lambda **jit: [{**good, "engine": "interp", "native": 0}, {**good, "engine": "jit", **jit}]
        self.assertEqual(analyze.output_failures(pair(), revm), {})
        self.assertIn("a", analyze.output_failures(pair(output="0x02"), revm))
        self.assertIn("a", analyze.output_failures(pair(gas=21001), revm))
        self.assertIn("a", analyze.output_failures(pair(stable=False), revm))
        self.assertIn("a", analyze.output_failures(pair(interpreted=1), revm))
        self.assertIn("a", analyze.output_failures(pair(), []))

    def test_bad_samples_are_reported_per_contract(self):
        row = {"c": "a", "e": "jit", "n": 1, "r": 1, "ns": 5, "ok": True, "nat": 1, "int": 0}
        with tempfile.TemporaryDirectory() as d:
            lines = [row, {**row, "c": "b", "ok": False}, {**row, "c": "d", "int": 1}]
            (pathlib.Path(d) / "session-1.jsonl").write_text("\n".join(map(json.dumps, lines)))
            sessions, bad = analyze.load(pathlib.Path(d))
        self.assertEqual((len(sessions), set(bad)), (1, {"b", "d"}))


if __name__ == "__main__":
    unittest.main()
