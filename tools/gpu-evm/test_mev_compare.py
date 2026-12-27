"""Regression tests for paired MEV output validation."""
import copy
import unittest

from mev_compare import compare, validate


def run():
    def record(scenario):
        return {
            "scenario": scenario, "fork": "osaka", "verified": True,
            "candidates": 2, "busy": True,
            "host": {"cpu": "M4", "revision": "a", "date": "then"},
            "config": {"seed": 10, "markets": 1, "sizes": 1,
                       "rounds": 2, "reuse_input": True, "blocking_wait": True},
            "samples": [
                {"seed": 10 + i, "profitable": 0, "winner": None,
                 "compiled": 2, "interpreted": 0, "reused_input": i == 1,
                 "gpu_ns": 100 - 50 * i, "device_ns": 10, "serial_ns": 200,
                 "encode_ns": 50 - 50 * i, "execute_ns": 30,
                 "submit_thread_ns": 10, "rank_ns": 10, "decode_ns": 10}
                for i in range(2)
            ],
        }
    return [record(s) for s in ("dislocated", "balanced")]


class Paired(unittest.TestCase):
    def test_reject_impossible_matched_runs(self):
        # Two identical bad runs must not corroborate each other.
        for bad in (dict(compiled=3, interpreted=-1), dict(compiled=2.0),
                    dict(seed=10.25), dict(device_ns=True), dict(serial_ns=float("inf")),
                    dict(submit_thread_ns=-1), dict(profitable=False),
                    dict(decode_ns=10.0), dict(reduction_groups=False)):
            records = run()
            records[0]["samples"][0].update(bad)
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                list(compare([(records, records)]))
        for bad in (dict(seed=-1), dict(markets=True), dict(sizes=1.0),
                    dict(reuse_input=1), dict(blocking_wait="false"),
                    dict(gpu_reduce=0), dict(warmup=21), dict(gas_gwei=10001)):
            records = run()
            for record in records:
                record["config"].update(bad)
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                validate(records)

    def test_winner_must_fit_the_grid_and_pay_for_gas(self):
        records = run()
        for r in records:
            r["config"]["gas_gwei"] = 20
        amount = 10**18 // 4
        gas = 21_000 * 20 * 10**9
        winner = dict(market=0, direction="B-A", input_wei=str(amount),
                      output_wei=str(amount + gas + 1), gas_wei=gas, net_wei=1)
        records[0]["samples"][0].update(profitable=1, winner=winner)
        validate(records)
        for bad in (dict(market=-1), dict(market=1), dict(direction="A-A"),
                    dict(net_wei=True), dict(net_wei=0), dict(net_wei=2),
                    dict(net_wei="1.0"), dict(net_wei="+1"),
                    dict(input_wei=amount + 1, output_wei=amount + gas + 2),
                    dict(input_wei=0, output_wei=gas + 1),
                    dict(input_wei=amount * 2, output_wei=amount * 2 + gas + 1),
                    dict(gas_wei=gas + 1, output_wei=amount + gas + 2),
                    dict(gas_wei=0, output_wei=amount + 1),
                    dict(output_wei=2**256, net_wei=2**256 - amount - gas)):
            records[0]["samples"][0]["winner"] = dict(winner, **bad)
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                validate(records)

    def test_zero_gas_positive_control(self):
        records = run()
        for record in records:
            record["config"]["gas_gwei"] = 0
        with self.assertRaisesRegex(ValueError, "missing profit"):
            validate(records)

    def test_generated_winners_and_single_field_mutations(self):
        from random import Random

        rng = Random(901260)
        for trial in range(512):
            r = run()
            sizes = rng.randint(1, 512)
            markets = rng.randint(1, min(1024, 32768 // sizes))
            price = rng.choice([0, 1, 10_000, rng.randint(1, 10_000)])
            for item in r:
                item["config"].update(markets=markets, sizes=sizes, gas_gwei=price)
                item["candidates"] = 2 * markets * sizes
                for sample in item["samples"]:
                    sample["compiled"] = item["candidates"]
            value = rng.randint(1, sizes) * 250_000_000_000_000_000
            gas = price * 10**9 * rng.randint(21_000, 100_000)
            net = rng.randint(1, 2**256 - 1 - value - gas)
            winner = dict(market=rng.randrange(markets), direction=rng.choice(["A-B", "B-A"]),
                          input_wei=value, gas_wei=gas, output_wei=str(value + gas + net),
                          net_wei=str(net))
            for sample in r[0]["samples"]:
                sample.update(profitable=1, winner=winner)
            validate(r)
            key = rng.choice(["market", "input_wei", "output_wei", "gas_wei", "net_wei"])
            winner[key] = markets if key == "market" else int(winner[key]) + 1
            with self.subTest(trial=trial, mutation=key), self.assertRaises(ValueError):
                validate(r)

    def test_summary_includes_the_first_encode_and_every_pair(self):
        a = run()
        b = copy.deepcopy(a)
        b[0]["host"].update(revision="b", date="now")
        for s in b[0]["samples"]:
            s["gpu_ns"] -= 5
            s["rank_ns"] -= 5
        rows = list(compare([(a, b), (a, b)]))
        self.assertEqual(len(rows), 4)
        self.assertEqual(rows[0]["base_gpu_ns"], 75)
        self.assertEqual(rows[0]["new_gpu_ns"], 70)
        self.assertEqual(rows[0]["new_total_ns"], 140)
        self.assertEqual(rows[0]["base_rank_ns"], 10)

    def test_reject_incomplete_or_unverified(self):
        for key, value in (("verified", False), ("candidates", 3),
                           ("samples", []), ("scenario", "balanced")):
            r = run()
            r[0][key] = value
            with self.subTest(key=key), self.assertRaises(ValueError):
                validate(r)

    def test_reject_missing_work_or_extra_time(self):
        for key, value in (("seed", 9), ("reused_input", True), ("compiled", 1),
                           ("gpu_ns", 101), ("device_ns", 0), ("profitable", 1)):
            r = run()
            r[0]["samples"][0][key] = value
            with self.subTest(key=key), self.assertRaises(ValueError):
                validate(r)

    def test_reduction_checks_eligibility_and_timing(self):
        candidate = run()
        for r in candidate:
            r["config"].update(gpu_reduce=True, fuse_reduce=True, compact_lanes=True)
            r.update(reduction_mode="fused", fused_samples=2, appended_samples=2)
            for s in r["samples"]:
                s.update(reduction_fused=True, reduction_appended=True,
                         reduction_device_ns=0, reduction_ns=5, launches=1, parts=1,
                         rounds=1, reduction_groups=1, gpu_ns=s["gpu_ns"] + 5,
                         reduced_search_ns=s["encode_ns"] + s["execute_ns"] + 5)
        with self.assertRaises(ValueError):
            list(compare([(run(), candidate)]))
        row = next(compare([(run(), candidate)], allow_strategy_change=True))
        self.assertEqual(row["new_search_ns"], 60)
        self.assertEqual(row["new_gpu_ns"], 80)
        self.assertEqual(row["base_search_ns"], 75)
        for k, v in (("reduction_groups", 0), ("reduced_search_ns", 1),
                     ("reduction_appended", False), ("launches", 2),
                     ("rounds", 2), ("parts", 2), ("reduction_device_ns", 4),
                     ("reduction_ns", -1), ("rank_ns", -1)):
            broken = copy.deepcopy(candidate)
            broken[0]["samples"][0][k] = v
            with self.subTest(k=k), self.assertRaises(ValueError):
                validate(broken)
        mixed = copy.deepcopy(candidate)
        for r in mixed:
            r.update(reduction_mode="mixed", fused_samples=1)
            r["samples"][0].update(reduction_fused=False, launches=2, reduction_device_ns=1)
        validate(mixed)
        with self.assertRaises(ValueError):
            list(compare([(run(), candidate), (run(), mixed)], allow_strategy_change=True))
        for r in candidate:
            r["config"]["blocking_wait"] = False
        with self.assertRaises(ValueError):
            list(compare([(run(), candidate)], allow_strategy_change=True))

    def test_wrapping_seed_uses_json_safe_strings(self):
        r = run()
        for item in r:
            item["config"]["seed"] = str(2**64 - 1)
            item["samples"][0]["seed"] = str(2**64 - 1)
            item["samples"][1]["seed"] = 0
        validate(r)
        r[0]["samples"][1]["seed"] = 2**64
        with self.assertRaises(ValueError):
            validate(r)

    def test_standalone_and_cpu_fallback(self):
        r = run()
        for item in r:
            item["config"].update(gpu_reduce=True, fuse_reduce=False)
            item.update(reduction_mode="cpu_unsupported_group", fused_samples=0, appended_samples=0)
        validate(r)
        for item in r:
            item["reduction_mode"] = "standalone"
            for s in item["samples"]:
                s.update(reduction_fused=False, reduction_appended=False,
                         reduction_device_ns=1, reduction_ns=5, reduction_groups=1,
                         gpu_ns=s["gpu_ns"] + 5, reduced_search_ns=s["encode_ns"] + 35)
        validate(r)
        r[0]["samples"][0]["reduction_device_ns"] = 0
        with self.assertRaises(ValueError):
            validate(r)

    def test_snapshot_time_is_optional_and_adds_per_round(self):
        candidate = run()
        for r in candidate:
            r["samples"][0]["state_load_ns"] = 10
            r["samples"][1]["state_load_ns"] = 20
        row = next(compare([(run(), candidate)]))
        self.assertIsNone(row["base_state_load_ns"])
        self.assertIsNone(row["base_loaded_search_ns"])
        self.assertEqual(row["new_state_load_ns"], 15)
        self.assertEqual(row["new_loaded_search_ns"], 90)
        self.assertEqual(row["new_loaded_search_total_ns"], 180)
        self.assertEqual(row["new_loaded_full_total_ns"], 180)
        self.assertIsNone(row["base_loaded_full_total_ns"])
        del candidate[0]["samples"][0]["state_load_ns"]
        with self.assertRaises(ValueError):
            validate(candidate)

    def test_reject_partial_or_nonnumeric_snapshot_timing(self):
        for value in (-1, None, True, 3.5, "10"):
            records = run()
            for r in records:
                for s in r["samples"]:
                    s["state_load_ns"] = 10
            records[1]["samples"][1]["state_load_ns"] = value
            with self.subTest(value=value), self.assertRaises(ValueError):
                validate(records)
        for sample in records[1]["samples"]:
            del sample["state_load_ns"]
        with self.assertRaises(ValueError):
            validate(records)

    def test_loaded_time_uses_per_snapshot_sums_and_separate_full_decode(self):
        records = run()
        for r in records:
            r["config"].update(rounds=3, gpu_reduce=True)
            r.update(reduction_mode="standalone")
            r["samples"].append(dict(r["samples"][1], seed=12))
            for s, load in zip(r["samples"], (1, 10, 100)):
                s.update(state_load_ns=load, reduction_groups=1, reduction_ns=5,
                         reduction_device_ns=1, gpu_ns=s["gpu_ns"] + 5,
                         reduced_search_ns=s["encode_ns"] + 35)
        row = next(compare([(records, records)]))
        self.assertEqual(row["new_loaded_search_ns"], 86)
        self.assertEqual(row["new_loaded_full_ns"], 106)
        self.assertEqual(row["new_loaded_search_total_ns"], 266)
        self.assertEqual(row["new_loaded_full_total_ns"], 326)

    def test_profile_must_account_for_all_device_time_and_stay_fixed(self):
        split = run()
        for record in split:
            record["config"]["profile"] = True
            for sample in record["samples"]:
                sample.update(device_exec_ns=8, device_settle_ns=2)
        row = next(compare([(split, split)]))
        self.assertEqual(row["base_device_exec_ns"], 8)
        self.assertEqual(row["new_device_settle_ns"], 2)
        with self.assertRaises(ValueError):
            list(compare([(run(), split)], allow_strategy_change=True))
        for k, v in [("device_exec_ns", 0), ("device_settle_ns", 3),
                     ("device_exec_ns", 8.0), ("device_settle_ns", None)]:
            invalid = copy.deepcopy(split)
            invalid[0]["samples"][0][k] = v
            with self.subTest(key=k, value=v), self.assertRaises(ValueError):
                validate(invalid)
        for record in split:
            record["config"]["profile"] = False
        with self.assertRaises(ValueError):
            validate(split)
        for record in split:
            for sample in record["samples"]:
                sample.update(device_exec_ns=0, device_settle_ns=0)
        self.assertIsNone(next(compare([(run(), split)]))["new_device_exec_ns"])

    def test_drift_between_pairs_is_an_error(self):
        for key, value in (("host", {"cpu": "M1"}), ("config", {"blocking_wait": False})):
            a, b = run(), run()
            for row in b:
                row[key].update(value)
            with self.subTest(key=key), self.assertRaises(ValueError):
                list(compare([(a, a), (b, b)]))
        a, b = run(), run()
        b[0]["samples"][0].update(profitable=1, winner={"market": 0})
        with self.assertRaises(ValueError):
            list(compare([(a, b)]))


if __name__ == "__main__":
    unittest.main()
