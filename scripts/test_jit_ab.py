#!/usr/bin/env python3
"""Tests for scripts/jit-ab.py. Each test drives the real CLI against scripted fake benchmark binaries.

Run: python3 -m unittest scripts/test_jit_ab.py
"""

from __future__ import annotations

import importlib.util
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("jit_ab", HERE / "jit-ab.py")
jit_ab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(jit_ab)

REV = "0123456789abcdef0123456789abcdef01234567"
LONG_A = "0x" + "11" * 32 + "aa" * 8
LONG_B = "0x" + "11" * 32 + "bb" * 8  # differs only after byte 32

# A fake benchmark binary. Invocation N follows step N of `<binary>.plan` (the last step repeats).
FAKE = r"""#!/usr/bin/env python3
import json, pathlib, sys
me = pathlib.Path(__file__)
plan = json.loads(me.with_name(me.name + ".plan").read_text())
counter = me.with_name(me.name + ".count")
n = int(counter.read_text()) if counter.exists() else 0
counter.write_text(str(n + 1))
step = plan[min(n, len(plan) - 1)]
argv = sys.argv[1:]
arg = lambda flag: argv[argv.index(flag) + 1] if flag in argv else None
if step.get("kind") == "blocks":
    if step.get("write", True):
        pathlib.Path(arg("--json")).write_text(json.dumps(step["result"]))
    if "meta" in step:
        pathlib.Path(arg("--json") + ".meta").write_text(json.dumps(step["meta"]))
elif step.get("kind") == "compile":
    print(json.dumps(dict(step["result"], isa=arg("--isa"), arena="--arena" in argv, compiles=int(arg("--compiles")))))
else:
    workload = pathlib.Path(arg("--workload"))
    if not workload.is_file():
        sys.exit("FileNotFound")
    print(json.dumps({"engine": arg("--engine"), "workload": workload.stem, "mode": arg("--mode"),
        "status": step.get("status", "ok"), "success": step.get("status", "ok") == "ok", "gas_used": step.get("gas", 21000),
        "output_hex": step.get("output", "0x00"), "jit_compiled": step.get("native", True), "jit_interpreted_frames": 0,
        "compile_ns": step.get("compile_ns", 1000), "compile_cold_ns": 5000, "sample_count": 15,
        "median_ns": step.get("run_ns", 2000.0), "min_ns": 1900.0}))
sys.exit(step.get("rc", 0))
"""


def blocks_result(**over) -> dict:
    base = {"threads": 1, "jit": True, "start_block": 1, "end_block": 2, "blocks": 2, "transactions": 7, "exact_matches": 7}
    base.update({"status_matches": 7, "gas_matches": 7, "actual_gas_total": 900, "expected_gas_total": 900})
    base.update({"cold_ms": 10.0, "realistic_warm_ms": 5.0, "warm_median_ms": 9.0, "warm_min_ms": 8.5, "state_digest": "0xabc"})
    base.update(over)
    return base


class Harness(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        self.workloads = self.dir / "bench" / "compare" / "workloads"
        self.workloads.mkdir(parents=True)
        for name in ("alpha", "beta"):
            (self.workloads / f"{name}.json").write_text("{}")
        (self.workloads / "manifest.json").write_text("{}")
        self.bundle = self.dir / "bundle.json"
        self.bundle.write_text("{}")

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def fake(self, name: str, plan: list[dict], stamp: bool = True) -> str:
        path = self.dir / name
        path.write_text(FAKE)
        path.chmod(path.stat().st_mode | stat.S_IXUSR)
        (self.dir / f"{name}.plan").write_text(json.dumps(plan))
        if stamp:
            argv = ["stamp", "--bin", str(path), "--rev", REV, "--optimize", "ReleaseFast", "--root", str(self.workloads)]
            self.assertEqual(0, jit_ab.main([*argv, "--expect-tree-digest", jit_ab.tree_digest(self.workloads)]))
        return f"{name}={path}"

    def suite(self, base: str, cand: str, *extra: str) -> tuple[int, dict | None]:
        out = self.dir / "out"
        code = jit_ab.main(["suite", "--out-dir", str(out), "--base", base, "--cand", cand, "--workloads-dir", str(self.workloads), *extra])
        report = out / "ab.json"
        return code, json.loads(report.read_text()) if report.is_file() else None

    def blocks(self, base: str, cand: str, *extra: str) -> tuple[int, dict | None]:
        out = self.dir / "out"
        argv = ["blocks", "--out-dir", str(out), "--base", base, "--cand", cand, "--bundle", str(self.bundle), "--expect-txs", "7", *extra]
        code = jit_ab.main(argv)
        report = out / "ab.json"
        return code, json.loads(report.read_text()) if report.is_file() else None

    # ---- provenance ----

    def test_unstamped_binary_is_refused(self) -> None:
        code, report = self.suite(self.fake("a", [{}]), self.fake("b", [{}], stamp=False))
        self.assertEqual((jit_ab.EXIT_PROVENANCE, None), (code, report))

    def test_binary_changed_after_its_receipt_is_refused(self) -> None:
        base, cand = self.fake("a", [{}]), self.fake("b", [{}])
        with open(self.dir / "b", "a") as handle:
            handle.write("# rebuilt\n")
        self.assertEqual(jit_ab.EXIT_PROVENANCE, self.suite(base, cand)[0])

    def test_stamp_refuses_a_short_revision_and_a_wrong_tree(self) -> None:
        self.fake("a", [{}], stamp=False)
        argv = ["stamp", "--bin", str(self.dir / "a"), "--optimize", "ReleaseFast", "--root", str(self.workloads)]
        self.assertEqual(jit_ab.EXIT_USAGE, jit_ab.main([*argv, "--rev", "68bbe1dd"]))
        self.assertEqual(jit_ab.EXIT_PROVENANCE, jit_ab.main([*argv, "--rev", REV, "--expect-tree-digest", "sha256:" + "0" * 64]))
        good = jit_ab.tree_digest(self.workloads)
        self.assertEqual(0, jit_ab.main([*argv, "--rev", REV, "--expect-tree-digest", good]))
        self.assertEqual("tree-digest", json.loads((self.dir / "a.build.json").read_text())["revision_proof"])
        (self.dir / "a.build.json").unlink()
        self.assertEqual(jit_ab.EXIT_PROVENANCE, jit_ab.main([*argv, "--rev", REV]))
        self.assertFalse((self.dir / "a.build.json").exists())

    @unittest.skipUnless(shutil.which("jj"), "needs jj")
    def test_stamp_accepts_only_a_clean_jj_checkout_of_the_revision(self) -> None:
        repo = self.dir / "repo"
        jj = lambda *argv: subprocess.run(["jj", "--no-pager", *argv], cwd=repo, capture_output=True, text=True, check=True).stdout.strip()
        subprocess.run(["jj", "--no-pager", "git", "init", str(repo)], capture_output=True, check=True)
        (repo / "main.zig").write_text("// source\n")
        jj("commit", "-m", "source")
        rev = jj("log", "--no-graph", "-r", "@-", "-T", "commit_id")
        self.fake("a", [{}], stamp=False)
        argv = ["stamp", "--bin", str(self.dir / "a"), "--optimize", "ReleaseFast", "--root", str(repo)]
        self.assertEqual(0, jit_ab.main([*argv, "--rev", rev]))
        self.assertEqual("jj-checkout", json.loads((self.dir / "a.build.json").read_text())["revision_proof"])
        self.assertEqual(jit_ab.EXIT_PROVENANCE, jit_ab.main([*argv, "--rev", REV]))
        (repo / "main.zig").write_text("// edited after the build\n")
        self.assertEqual(jit_ab.EXIT_PROVENANCE, jit_ab.main([*argv, "--rev", rev]))

    def test_tree_digest_sees_content_and_ignores_build_output(self) -> None:
        before = jit_ab.tree_digest(self.workloads)
        (self.workloads / ".zig-cache").mkdir()
        (self.workloads / ".zig-cache" / "o").write_text("object")
        (self.workloads / "libblst.a").write_text("archive rebuilt in the source tree")
        self.assertEqual(before, jit_ab.tree_digest(self.workloads))
        (self.workloads / "alpha.json").write_text("{ }")
        self.assertNotEqual(before, jit_ab.tree_digest(self.workloads))

    def test_stale_output_directory_is_refused(self) -> None:
        (self.dir / "out").mkdir()
        (self.dir / "out" / "ab.json").write_text('{"valid": true}')
        self.assertEqual(jit_ab.EXIT_USAGE, self.suite(self.fake("a", [{}]), self.fake("b", [{}]))[0])

    # ---- suite ----

    def test_valid_suite_reports_paired_ratios_and_revisions(self) -> None:
        code, report = self.suite(self.fake("a", [{"run_ns": 2000.0}]), self.fake("b", [{"run_ns": 1000.0, "compile_ns": 500}]), "--rounds", "2")
        self.assertEqual(0, code)
        self.assertTrue(report["valid"])
        self.assertEqual({"run_ns": 0.5, "compile_ns": 0.5}, report["geomean"])
        self.assertEqual([REV, REV], [b["receipt"]["source_rev"] for b in report["binaries"]])
        self.assertEqual(2, len(report["pairs"]["alpha"]))
        self.assertEqual(4, len(list((self.dir / "out" / "raw").glob("*.alpha.*.json"))))

    def test_suite_runs_workloads_from_a_directory_outside_the_repository_layout(self) -> None:
        elsewhere = self.dir / "elsewhere"
        elsewhere.mkdir()
        (elsewhere / "gamma.json").write_text("{}")
        base, cand = self.fake("base", [{"run_ns": 2000.0}]), self.fake("cand", [{"run_ns": 1000.0}])
        out = self.dir / "out"
        argv = ["suite", "--out-dir", str(out), "--base", base, "--cand", cand, "--workloads-dir", str(elsewhere), "--rounds", "2"]
        self.assertEqual(0, jit_ab.main(argv))
        report = json.loads((out / "ab.json").read_text())
        self.assertEqual(["gamma"], sorted(report["pairs"]))
        self.assertEqual({"run_ns": 0.5, "compile_ns": 1.0}, report["geomean"])

    def test_failed_process_fails_the_report_and_yields_no_number(self) -> None:
        # Four invocations per round (2 workloads x ABBA). The candidate dies once, in round 1.
        cand = self.fake("b", [{}, {}, {"rc": 1}, {}])
        code, report = self.suite(self.fake("a", [{}]), cand, "--rounds", "2")
        self.assertEqual(jit_ab.EXIT_FAILED, code)
        self.assertFalse(report["valid"])
        self.assertEqual(1, len(report["failures"]))
        self.assertIn("exit status 1", report["failures"][0])
        self.assertEqual(1, report["units_compared"])
        self.assertEqual(2, report["units_total"])

    def test_status_failed_with_exit_zero_is_a_failed_run(self) -> None:
        code, report = self.suite(self.fake("a", [{}]), self.fake("b", [{"status": "failed"}]), "--rounds", "1")
        self.assertEqual(jit_ab.EXIT_FAILED, code)
        self.assertEqual({}, report["summary"])

    def test_interpreted_run_is_rejected_unless_allowed(self) -> None:
        self.assertEqual(jit_ab.EXIT_FAILED, self.suite(self.fake("a", [{}]), self.fake("b", [{"native": False}]), "--rounds", "1")[0])

    def test_output_difference_after_byte_32_is_a_mismatch(self) -> None:
        code, report = self.suite(self.fake("a", [{"output": LONG_A}]), self.fake("b", [{"output": LONG_B}]), "--rounds", "1")
        self.assertEqual(jit_ab.EXIT_MISMATCH, code)
        self.assertTrue(any("output_sha256" in line for line in report["mismatches"]))

    def test_gas_difference_in_a_middle_round_is_a_mismatch(self) -> None:
        # Rounds 0 and 2 agree; only round 1 of workload alpha differs. The last run looks clean.
        cand = self.fake("b", [{}, {}, {"gas": 21001}, {}, {}, {}])
        code, report = self.suite(self.fake("a", [{}]), cand, "--rounds", "3")
        self.assertEqual(jit_ab.EXIT_MISMATCH, code)
        self.assertFalse(report["valid"])
        self.assertTrue(any("round 1" in line and "gas_used" in line for line in report["mismatches"]))
        self.assertNotIn("beta" if "alpha" in report["summary"] else "alpha", report["summary"])

    def test_one_binary_changing_its_own_answer_is_a_mismatch(self) -> None:
        # Both binaries flip together in round 1, so every pair agrees; only the cross-round check sees it.
        plan = [{}, {"gas": 5}]
        code, report = self.suite(self.fake("a", plan), self.fake("b", plan), "--rounds", "2", "--only", "alpha")
        self.assertEqual(jit_ab.EXIT_MISMATCH, code)
        self.assertTrue(any("different answers across rounds" in line for line in report["mismatches"]))

    # ---- blocks ----

    def test_blocks_valid_run(self) -> None:
        step = {"kind": "blocks", "result": blocks_result()}
        code, report = self.blocks(self.fake("a", [step]), self.fake("b", [step]), "--rounds", "2", "--require-digest", "--", "--jit")
        self.assertEqual(0, code)
        self.assertEqual(["--jit"], report["config"]["extra"])
        self.assertEqual(1.0, report["geomean"]["cold_ms"])

    def test_blocks_failed_process_never_reads_an_older_result(self) -> None:
        good = {"kind": "blocks", "result": blocks_result()}
        dead = {"kind": "blocks", "rc": 1, "write": False}
        code, report = self.blocks(self.fake("a", [good]), self.fake("b", [good, dead]), "--rounds", "2")
        self.assertEqual(jit_ab.EXIT_FAILED, code)
        self.assertEqual({}, report["summary"])
        self.assertIn("exit status 1", report["failures"][0])

    def test_blocks_exit_zero_without_a_result_file_is_a_failed_run(self) -> None:
        good = {"kind": "blocks", "result": blocks_result()}
        code, report = self.blocks(self.fake("a", [good]), self.fake("b", [{"kind": "blocks", "write": False}]), "--rounds", "1")
        self.assertEqual(jit_ab.EXIT_FAILED, code)
        self.assertIn("wrote no result file", report["failures"][0])

    def test_blocks_parity_shortfall_is_a_failed_run(self) -> None:
        good = {"kind": "blocks", "result": blocks_result()}
        short = {"kind": "blocks", "result": blocks_result(exact_matches=6)}
        self.assertEqual(jit_ab.EXIT_FAILED, self.blocks(self.fake("a", [good]), self.fake("b", [short]), "--rounds", "1")[0])

    def test_blocks_state_digest_difference_is_a_mismatch(self) -> None:
        good = {"kind": "blocks", "result": blocks_result()}
        other = {"kind": "blocks", "result": blocks_result(state_digest="0xdef")}
        code, report = self.blocks(self.fake("a", [good]), self.fake("b", [good, other]), "--rounds", "2")
        self.assertEqual(jit_ab.EXIT_MISMATCH, code)
        self.assertTrue(any("round 1" in line and "state_digest" in line for line in report["mismatches"]))

    def test_blocks_pair_on_different_cores_is_a_failed_run(self) -> None:
        on = lambda core: {"kind": "blocks", "result": blocks_result(), "meta": {"cores": [core], "clean": True}}
        code, report = self.blocks(self.fake("a", [on(6)]), self.fake("b", [on(6), on(5)]), "--rounds", "2")
        self.assertEqual(jit_ab.EXIT_FAILED, code)
        self.assertEqual({}, report["summary"])
        self.assertTrue(all("round 1" in line and "different cores: a [6], b [5]" in line for line in report["failures"]))

    def test_blocks_pair_on_one_core_is_valid_and_records_it(self) -> None:
        step = {"kind": "blocks", "result": blocks_result(), "meta": {"cores": [3], "clean": True}}
        code, report = self.blocks(self.fake("a", [step]), self.fake("b", [step]), "--rounds", "1")
        self.assertEqual(0, code)
        pair = report["pairs"]["bundle.json"][0]["runs"]
        self.assertEqual([[3], [3]], [pair[name]["pinned"]["cores"] for name in ("a", "b")])

    def test_blocks_pinned_needs_pin_cores_and_reads_core_lists(self) -> None:
        step = {"kind": "blocks", "result": blocks_result()}
        code, report = self.blocks(self.fake("a", [step]), self.fake("b", [step]), "--pin-cores", "0-5")
        self.assertEqual((jit_ab.EXIT_USAGE, None), (code, report))
        self.assertEqual([0, 2, 4, 5], jit_ab.parse_core_list("0,2,4-5"))
        with self.assertRaises(jit_ab.Refusal):
            jit_ab.parse_core_list("a-b")

    def test_blocks_require_digest_rejects_a_result_without_one(self) -> None:
        bare = {"kind": "blocks", "result": blocks_result(state_digest=None)}
        self.assertEqual(jit_ab.EXIT_FAILED, self.blocks(self.fake("a", [bare]), self.fake("b", [bare]), "--rounds", "1", "--require-digest")[0])

    # ---- compile ----

    def test_instruction_counts_parse_from_both_counters(self) -> None:
        self.assertEqual(123456, jit_ab.read_instructions("   1.2 real\n      123456  instructions retired\n", None))
        self.assertIsNone(jit_ab.read_instructions("no counter here", None))
        perf = self.dir / "perf.txt"
        perf.write_text("# started\n\n987654,,instructions:u,1000,100.00,,\n")
        self.assertEqual(987654, jit_ab.read_instructions("", perf))

    def test_compile_without_a_counter_reports_latency_only_or_refuses(self) -> None:
        contract = self.dir / "weth.hex"
        contract.write_text("0x00")
        step = {"kind": "compile", "result": {"code_bytes": 1, "native_bytes": 64, "native_sha256": "ab" * 32, "median_ns": 100, "min_ns": 90}}
        target = "0x" + "cc" * 20
        workload = {"tx": {"to": target.upper().replace("0X", "0x")}, "accounts": [{"address": "0x" + "11" * 20, "code": "0x"}, {"address": target, "code": "0x6001"}]}
        (self.workloads / "alpha.json").write_text(json.dumps(workload))
        argv = ["compile", "--base", self.fake("a", [step]), "--cand", self.fake("b", [step]), "--code-hex", str(contract), "--rounds", "1"]
        argv += ["--workload", "alpha", "--workloads-dir", str(self.workloads)]
        original = jit_ab.instruction_counter
        jit_ab.instruction_counter = lambda: (None, "kernel.perf_event_paranoid is 4")
        try:
            self.assertEqual(jit_ab.EXIT_USAGE, jit_ab.main([*argv, "--require-instructions", "--out-dir", str(self.dir / "o1")]))
            self.assertEqual(0, jit_ab.main([*argv, "--same-code", "--out-dir", str(self.dir / "o2")]))
        finally:
            jit_ab.instruction_counter = original
        report = json.loads((self.dir / "o2" / "ab.json").read_text())
        self.assertEqual(["median_ns", "min_ns"], sorted(report["summary"]["weth"]))
        self.assertEqual(["alpha", "weth"], sorted(report["summary"]))
        self.assertEqual("0x6001\n", (self.dir / "o2" / "contracts" / "alpha.hex").read_text())
        self.assertEqual(jit_ab.EXIT_USAGE, jit_ab.main([*argv[:9], "--workload", "beta", "--workloads-dir", str(self.workloads), "--out-dir", str(self.dir / "o3")]))
        self.assertEqual("kernel.perf_event_paranoid is 4", report["config"]["no_instruction_counter_because"])

    def test_compile_result_needs_the_requested_configuration(self) -> None:
        line = {"isa": "x64", "arena": True, "compiles": 10, "code_bytes": 5, "native_bytes": 9, "native_sha256": "ab" * 32, "median_ns": 7, "min_ns": 6}
        want = {"isa": "x64", "arena": True, "compiles": 10}
        self.assertEqual(9, jit_ab.parse_compile(json.dumps(line).encode(), want)["native_bytes"])
        with self.assertRaises(ValueError):
            jit_ab.parse_compile(json.dumps(dict(line, isa="a64")).encode(), want)
        with self.assertRaises(ValueError):
            jit_ab.parse_compile(json.dumps(dict(line, native_sha256="short")).encode(), want)

    @unittest.skipUnless(sys.platform == "darwin" and os.access("/usr/bin/time", os.X_OK), "needs /usr/bin/time -l")
    def test_compile_same_code_gate(self) -> None:
        contract = self.dir / "weth.hex"
        contract.write_text("0x00")
        result = {"code_bytes": 1, "native_bytes": 64, "native_sha256": "ab" * 32, "median_ns": 100, "min_ns": 90}
        base = self.fake("a", [{"kind": "compile", "result": result}])
        cand = self.fake("b", [{"kind": "compile", "result": dict(result, native_sha256="cd" * 32)}])
        argv = ["compile", "--base", base, "--cand", cand, "--code-hex", str(contract), "--compiles", "3", "--rounds", "1"]
        self.assertEqual(0, jit_ab.main([*argv, "--out-dir", str(self.dir / "o1")]))
        report = json.loads((self.dir / "o1" / "ab.json").read_text())
        self.assertGreater(report["summary"]["weth"]["instructions_per_compile"]["a"], 0)
        self.assertEqual(jit_ab.EXIT_MISMATCH, jit_ab.main([*argv, "--same-code", "--out-dir", str(self.dir / "o2")]))


if __name__ == "__main__":
    unittest.main()
