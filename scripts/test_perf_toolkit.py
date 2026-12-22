#!/usr/bin/env python3
"""Tests for scripts/perf-toolkit.py — offline fixtures, negative cases, CLI
end-to-end, deterministic seeded invariants, and subprocess mocking."""
from __future__ import annotations

import argparse
import json
import os
import random
import statistics
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import importlib
pt = importlib.import_module("perf-toolkit")

SCRIPT = str(Path(__file__).resolve().parent / "perf-toolkit.py")
FIXTURES = Path(__file__).resolve().parent / "perf-samples"

# ── Inline Fixtures ───────────────────────────────────────────────────────

PERF_REPORT_FIXTURE = textwrap.dedent("""\
    # To display the perf.data header info, please use --header/--header-only options.
    #
    # Overhead  Command  Shared Object         Symbol
    # ........  .......  ....................  ..............................
    #
        75.42%  bench    guillotine            [.] dispatch
        12.03%  bench    guillotine            [.] alloc_buffer
         5.17%  bench    [kernel.kallsyms]     [k] native_write_msr
         3.88%  bench    libc.so.6             [.] __memmove_avx_unaligned
         1.50%  bench    guillotine            [.] sstore_handler
         0.71%  bench    guillotine            [.] memory_resize
""")

PERF_REPORT_MULTI_EVENT = textwrap.dedent("""\
    # Samples: 1K of event 'cycles:u'
    #
        50.00%  bench    guillotine            [.] dispatch
    # Samples: 500 of event 'cache-misses'
    #
        40.00%  bench    guillotine            [.] dispatch
""")

PERF_STAT_HW_FIXTURE = "250000;;cache-references;1234567;100.00;;\n12500;;cache-misses;1234567;100.00;;\n"
PERF_STAT_HW_UNSUPPORTED = "<not supported>;;cache-references;0;0.00;;\n<not supported>;;cache-misses;0;0.00;;\n"
PERF_STAT_HW_ZERO_REFS = "0;;cache-references;1234567;100.00;;\n0;;cache-misses;1234567;100.00;;\n"
PERF_STAT_HW_MISSES_GT_REFS = "100;;cache-references;1234567;100.00;;\n200;;cache-misses;1234567;100.00;;\n"
PERF_STAT_HW_MULTIPLEXED = "250000;;cache-references;1234567;72.50;;\n12500;;cache-misses;1234567;100.00;;\n"
PERF_STAT_HW_BOTH_MULTIPLEXED = "250000;;cache-references;1234567;72.50;;\n12500;;cache-misses;1234567;88.00;;\n"

SW_CACHE_FIXTURE = json.dumps([
    {"name": "dispatch", "definition": "one lookup per block", "hits": 8, "misses": 2},
    {"name": "allocator", "definition": "slab pool alloc", "hits": 0, "misses": 0},
])

SW_CACHE_SINGLE = json.dumps(
    {"name": "dispatch", "definition": "one lookup per block", "hits": 8, "misses": 2}
)

OBJDUMP_ELF64_FIXTURE = textwrap.dedent("""\
    zig-out/bin/guillotine:     file format elf64-x86-64

    Disassembly of section .text:

    0000000000401000 <dispatch>:
    /home/user/src/dispatch.zig:42
      401000:\tpushq\t%rbp
      401001:\tmovq\t%rsp, %rbp
      401003:\tsubq\t$0x20, %rsp
      401006:\tcallq\t*%rax
      40100a:\tcallq\t*%rcx
      40100e:\tpopq\t%rbp
      40100f:\tretq

    0000000000402000 <alloc_buffer>:
    /home/user/src/allocator.zig:10
      402000:\tpushq\t%rbx
      402001:\tmovq\t%rdi, %rsi
      402004:\tpopq\t%rbx
      402005:\tretq

    0000000000403000 <tiny_leaf>:
      403000:\tretq
""")

OBJDUMP_I386_CALLL = textwrap.dedent("""\
    test32:     file format elf32-i386

    Disassembly of section .text:

    00401000 <dispatch>:
    ; /tmp/smoke.c:1
      401000:\tpushl\t%ebp
      401001:\tcalll\t*%eax
      401005:\tjmpl\t*(%ecx)
      401008:\tpopl\t%ebp
      401009:\tret
""")

OBJDUMP_RELATIVE_SRC = textwrap.dedent("""\
    test:     file format elf64-x86-64

    Disassembly of section .text:

    0000000000401000 <handler>:
    src/file.zig:3
      401000:\tpushq\t%rbp
      401001:\tcallq\t*%rax
      401002:\tpopq\t%rbp
      401003:\tretq
""")

OBJDUMP_ARM_FIXTURE = textwrap.dedent("""\
    some-binary:     file format elf64-littleaarch64

    Disassembly of section .text:

    0000000000401000 <dispatch>:
      401000:\tstp\tx29, x30, [sp, #-16]!
""")

# Mock data for tracebench
MOCK_SIM_JSON = {
    "success": True, "reverted": False, "output": "0x",
    "logs": [], "gas_used": 21006, "chain": "ethereum", "hardfork": "OSAKA",
}
MOCK_TRACE_JSON = {
    "success": True, "reverted": False, "output": "0x",
    "logs": [], "gas_used": 21006, "chain": "ethereum", "hardfork": "OSAKA",
    "tracer": "struct", "total_steps": 3, "truncated": False,
    "struct_logs": [
        {"pc": 0, "op": "PUSH1", "depth": 1, "gas": 79000, "gas_cost": 3},
        {"pc": 2, "op": "PUSH1", "depth": 1, "gas": 78997, "gas_cost": 3},
        {"pc": 4, "op": "ADD",   "depth": 1, "gas": 78994, "gas_cost": 3},
    ],
}
MOCK_BENCH_JSON = {
    "success": True, "chain": "ethereum", "hardfork": "OSAKA",
    "gas_used": 21006, "deterministic_gas": True,
    "median_ns_per_op": 450, "mgas_per_s": 46.68,
    "iters": 3, "warmup": 1,
}


def _tmpwrite(content: str, suffix: str = ".txt") -> str:
    f = tempfile.NamedTemporaryFile(mode="w", suffix=suffix, delete=False)
    f.write(content)
    f.flush()
    f.close()
    return f.name


# ── hotpath tests ──────────────────────────────────────────────────────────

class TestHotpath(unittest.TestCase):
    def test_parse_report_all(self):
        rows = pt.parse_perf_report(PERF_REPORT_FIXTURE.splitlines())
        self.assertEqual(len(rows), 6)
        self.assertAlmostEqual(rows[0]["overhead_pct"], 75.42)
        self.assertEqual(rows[0]["symbol"], "dispatch")
        self.assertEqual(rows[0]["dso"], "guillotine")
        self.assertEqual(rows[0]["symbol_type"], ".")

    def test_kernel_symbol(self):
        rows = pt.parse_perf_report(PERF_REPORT_FIXTURE.splitlines())
        kernel = [r for r in rows if r["symbol_type"] == "k"]
        self.assertEqual(len(kernel), 1)
        self.assertEqual(kernel[0]["dso"], "[kernel.kallsyms]")

    def test_dso_exact_filter(self):
        rows = pt.parse_perf_report(PERF_REPORT_FIXTURE.splitlines(), dso_filter="guillotine")
        self.assertTrue(all(r["dso"] == "guillotine" for r in rows))
        self.assertEqual(len(rows), 4)

    def test_dso_filter_no_match(self):
        rows = pt.parse_perf_report(PERF_REPORT_FIXTURE.splitlines(), dso_filter="nonexistent")
        self.assertEqual(len(rows), 0)

    def test_empty_input_rejected(self):
        p = _tmpwrite("# empty report\n")
        try:
            with self.assertRaises(SystemExit):
                pt.cmd_hotpath(argparse.Namespace(input=p, dso=None, top=20, output=None))
        finally:
            os.unlink(p)

    def test_top_less_than_one_rejected(self):
        p = _tmpwrite(PERF_REPORT_FIXTURE)
        try:
            with self.assertRaises(SystemExit):
                pt.cmd_hotpath(argparse.Namespace(input=p, dso=None, top=0, output=None))
        finally:
            os.unlink(p)

    def test_multi_event_rejected(self):
        p = _tmpwrite(PERF_REPORT_MULTI_EVENT)
        try:
            with self.assertRaises(SystemExit):
                pt.cmd_hotpath(argparse.Namespace(input=p, dso=None, top=20, output=None))
        finally:
            os.unlink(p)

    def test_sorted_descending(self):
        rows = pt.parse_perf_report(PERF_REPORT_FIXTURE.splitlines())
        for i in range(len(rows) - 1):
            self.assertGreaterEqual(rows[i]["overhead_pct"], rows[i + 1]["overhead_pct"])


class TestHotpathCLI(unittest.TestCase):
    def test_cli_json_output(self):
        p = _tmpwrite(PERF_REPORT_FIXTURE)
        o = _tmpwrite("", suffix=".json")
        try:
            r = subprocess.run([sys.executable, SCRIPT, "hotpath", p, "-o", o],
                               capture_output=True, text=True, timeout=10)
            self.assertEqual(r.returncode, 0)
            data = json.loads(Path(o).read_text())
            self.assertEqual(data["format"], "perf-toolkit.v2")
            self.assertGreater(len(data["symbols"]), 0)
        finally:
            os.unlink(p)
            os.unlink(o)

    def test_cli_dso_filter(self):
        p = _tmpwrite(PERF_REPORT_FIXTURE)
        try:
            r = subprocess.run([sys.executable, SCRIPT, "hotpath", p, "--dso", "guillotine"],
                               capture_output=True, text=True, timeout=10)
            self.assertEqual(r.returncode, 0)
            data = json.loads(r.stdout)
            self.assertTrue(all(s["dso"] == "guillotine" for s in data["symbols"]))
        finally:
            os.unlink(p)

    def test_cli_missing_file(self):
        r = subprocess.run([sys.executable, SCRIPT, "hotpath", "/nonexistent"],
                           capture_output=True, text=True, timeout=10)
        self.assertNotEqual(r.returncode, 0)

    def test_committed_fixture(self):
        fixture = FIXTURES / "perf-report-sample.txt"
        self.assertTrue(fixture.is_file(), f"required fixture missing: {fixture}")
        r = subprocess.run([sys.executable, SCRIPT, "hotpath", str(fixture), "--dso", "guillotine"],
                           capture_output=True, text=True, timeout=10)
        self.assertEqual(r.returncode, 0)
        data = json.loads(r.stdout)
        self.assertGreater(len(data["symbols"]), 0)
        self.assertEqual(data["symbols"][0]["symbol"], "dispatch")


# ── cache hardware tests ──────────────────────────────────────────────────

class TestCacheHardware(unittest.TestCase):
    def _run_hw(self, text: str) -> dict:
        p = _tmpwrite(text)
        try:
            return pt.cmd_cache(argparse.Namespace(input=p, mode="hardware", output=None))
        finally:
            os.unlink(p)

    def test_normal_hw(self):
        counters = pt.parse_perf_stat_semicolon(PERF_STAT_HW_FIXTURE.splitlines())
        self.assertEqual(len(counters), 2)
        refs = [c for c in counters if c["event"] == "cache-references"]
        self.assertEqual(refs[0]["value"], 250000)

    def test_miss_rate(self):
        result = self._run_hw(PERF_STAT_HW_FIXTURE)
        self.assertAlmostEqual(result["analysis"]["miss_rate"], 12500 / 250000)
        self.assertEqual(len(result["warnings"]), 0)

    def test_unsupported_null_rate(self):
        result = self._run_hw(PERF_STAT_HW_UNSUPPORTED)
        self.assertIsNone(result["analysis"]["miss_rate"])
        self.assertTrue(any("not_supported" in w for w in result["warnings"]))

    def test_zero_refs_null_rate(self):
        result = self._run_hw(PERF_STAT_HW_ZERO_REFS)
        self.assertIsNone(result["analysis"]["miss_rate"])
        self.assertTrue(any("Zero" in w or "undefined" in w for w in result["warnings"]))

    def test_misses_gt_refs_null_rate(self):
        result = self._run_hw(PERF_STAT_HW_MISSES_GT_REFS)
        self.assertIsNone(result["analysis"]["miss_rate"])
        self.assertTrue(any("mispair" in w.lower() for w in result["warnings"]))

    def test_multiplexed_null_rate(self):
        result = self._run_hw(PERF_STAT_HW_MULTIPLEXED)
        self.assertIsNone(result["analysis"]["miss_rate"])
        self.assertTrue(any("multiplex" in w.lower() for w in result["warnings"]))

    def test_both_multiplexed_null_rate(self):
        result = self._run_hw(PERF_STAT_HW_BOTH_MULTIPLEXED)
        self.assertIsNone(result["analysis"]["miss_rate"])

    def test_negative_value_malformed(self):
        counters = pt.parse_perf_stat_semicolon(["-5;;cache-references;100;100.00;;"])
        self.assertEqual(counters[0]["status"], "malformed")

    def test_non_integer_malformed(self):
        counters = pt.parse_perf_stat_semicolon(["abc;;cache-references;100;100.00;;"])
        self.assertEqual(counters[0]["status"], "malformed")

    def test_blank_coverage_null_rate(self):
        result = self._run_hw("100;;cache-references;1234;;\n10;;cache-misses;1234;;\n")
        self.assertIsNone(result["analysis"]["miss_rate"])

    def test_nan_coverage_null_rate(self):
        result = self._run_hw("100;;cache-references;1234;nan;;\n10;;cache-misses;1234;100.00;;\n")
        self.assertIsNone(result["analysis"]["miss_rate"])


# ── cache software tests ─────────────────────────────────────────────────

class TestCacheSoftware(unittest.TestCase):
    def _run_sw(self, text: str) -> dict:
        p = _tmpwrite(text, suffix=".json")
        try:
            return pt.cmd_cache(argparse.Namespace(input=p, mode="software", output=None))
        finally:
            os.unlink(p)

    def test_array_input(self):
        result = self._run_sw(SW_CACHE_FIXTURE)
        self.assertEqual(result["mode"], "software")
        c = result["counters"]
        self.assertEqual(len(c), 2)
        self.assertEqual(c[0]["hits"], 8)
        self.assertEqual(c[0]["misses"], 2)
        self.assertEqual(c[0]["total"], 10)
        self.assertAlmostEqual(c[0]["hit_rate"], 0.8)
        self.assertAlmostEqual(c[0]["miss_rate"], 0.2)

    def test_single_object_input(self):
        result = self._run_sw(SW_CACHE_SINGLE)
        self.assertEqual(len(result["counters"]), 1)
        self.assertEqual(result["counters"][0]["name"], "dispatch")

    def test_zero_total_null_rates(self):
        result = self._run_sw(SW_CACHE_FIXTURE)
        alloc = result["counters"][1]
        self.assertEqual(alloc["total"], 0)
        self.assertIsNone(alloc["hit_rate"])
        self.assertIsNone(alloc["miss_rate"])

    def test_rejects_perf_text(self):
        p = _tmpwrite(PERF_STAT_HW_FIXTURE, suffix=".json")
        try:
            with self.assertRaises(SystemExit):
                pt.cmd_cache(argparse.Namespace(input=p, mode="software", output=None))
        finally:
            os.unlink(p)

    def test_rejects_blank_name(self):
        p = _tmpwrite(json.dumps({"name": "", "definition": "x", "hits": 1, "misses": 0}), suffix=".json")
        try:
            with self.assertRaises(SystemExit):
                pt.cmd_cache(argparse.Namespace(input=p, mode="software", output=None))
        finally:
            os.unlink(p)

    def test_rejects_bool_hits(self):
        p = _tmpwrite(json.dumps({"name": "x", "definition": "y", "hits": True, "misses": 0}), suffix=".json")
        try:
            with self.assertRaises(SystemExit):
                pt.cmd_cache(argparse.Namespace(input=p, mode="software", output=None))
        finally:
            os.unlink(p)

    def test_rejects_negative_misses(self):
        p = _tmpwrite(json.dumps({"name": "x", "definition": "y", "hits": 0, "misses": -1}), suffix=".json")
        try:
            with self.assertRaises(SystemExit):
                pt.cmd_cache(argparse.Namespace(input=p, mode="software", output=None))
        finally:
            os.unlink(p)

    def test_committed_fixture(self):
        fixture = FIXTURES / "sw-cache-sample.json"
        self.assertTrue(fixture.is_file(), f"required fixture missing: {fixture}")
        r = subprocess.run([sys.executable, SCRIPT, "cache", str(fixture), "--mode", "software"],
                           capture_output=True, text=True, timeout=10)
        self.assertEqual(r.returncode, 0)
        data = json.loads(r.stdout)
        self.assertEqual(data["counters"][0]["hits"], 8)


class TestCacheCLI(unittest.TestCase):
    def test_cli_requires_mode(self):
        r = subprocess.run([sys.executable, SCRIPT, "cache", "/dev/null"],
                           capture_output=True, text=True, timeout=10)
        self.assertNotEqual(r.returncode, 0)

    def test_cli_hw_json(self):
        p = _tmpwrite(PERF_STAT_HW_FIXTURE)
        try:
            r = subprocess.run([sys.executable, SCRIPT, "cache", p, "--mode", "hardware"],
                               capture_output=True, text=True, timeout=10)
            self.assertEqual(r.returncode, 0)
            data = json.loads(r.stdout)
            self.assertEqual(data["mode"], "hardware")
        finally:
            os.unlink(p)


# ── tracebench tests (mocked subprocess) ──────────────────────────────────

def _mock_run(cmd, **kwargs):
    subcmd = cmd[1] if len(cmd) > 1 else ""
    if subcmd == "sim":
        stdout = json.dumps(MOCK_SIM_JSON).encode()
    elif subcmd == "trace":
        stdout = json.dumps(MOCK_TRACE_JSON).encode()
    elif subcmd == "bench":
        stdout = json.dumps(MOCK_BENCH_JSON).encode()
    else:
        return subprocess.CompletedProcess(cmd, 1, b"", b"unknown subcmd")
    return subprocess.CompletedProcess(cmd, 0, stdout, b"")


def _tb_ns(**overrides):
    defaults = dict(executable="/fake/guillotine", code="0x600160020100",
                    gas=100000, rounds=2, timeout=10, op=None, pc=None, output=None)
    defaults.update(overrides)
    return argparse.Namespace(**defaults)


class TestTracebench(unittest.TestCase):
    @mock.patch("subprocess.run", side_effect=_mock_run)
    def test_parity_ok(self, _):
        result = pt.cmd_tracebench(_tb_ns())
        self.assertTrue(result["parity"])
        self.assertIn("paired_deltas_ns", result)
        self.assertEqual(len(result["paired_deltas_ns"]), 2)
        self.assertIn("overhead_ns", result)
        self.assertEqual(result["bench"]["gas_used"], 21006)
        self.assertTrue(result["bench"]["deterministic_gas"])
        self.assertNotIn("code", result)
        self.assertNotIn("output", json.dumps(result["trace"]))

    @mock.patch("subprocess.run", side_effect=_mock_run)
    def test_op_filter(self, _):
        result = pt.cmd_tracebench(_tb_ns(op="ADD"))
        steps = result["trace"]["filtered_steps"]
        self.assertEqual(len(steps), 1)
        self.assertEqual(steps[0]["op"], "ADD")

    @mock.patch("subprocess.run", side_effect=_mock_run)
    def test_pc_filter(self, _):
        result = pt.cmd_tracebench(_tb_ns(pc=0))
        steps = result["trace"]["filtered_steps"]
        self.assertEqual(len(steps), 1)
        self.assertEqual(steps[0]["pc"], 0)

    def test_parity_mismatch_exit(self):
        bad_trace = dict(MOCK_TRACE_JSON, gas_used=99999)

        def bad_run(cmd, **kw):
            if cmd[1] == "trace":
                return subprocess.CompletedProcess(cmd, 0, json.dumps(bad_trace).encode(), b"")
            return _mock_run(cmd, **kw)

        with mock.patch("subprocess.run", side_effect=bad_run):
            with self.assertRaises(SystemExit):
                pt.cmd_tracebench(_tb_ns(rounds=1))

    def test_bench_nondeterministic_exit(self):
        bad = dict(MOCK_BENCH_JSON, deterministic_gas=False)

        def bad_run(cmd, **kw):
            if cmd[1] == "bench":
                return subprocess.CompletedProcess(cmd, 0, json.dumps(bad).encode(), b"")
            return _mock_run(cmd, **kw)

        with mock.patch("subprocess.run", side_effect=bad_run):
            with self.assertRaises(SystemExit):
                pt.cmd_tracebench(_tb_ns(rounds=1))

    def test_subprocess_failure_exit(self):
        def fail(cmd, **kw):
            return subprocess.CompletedProcess(cmd, 1, b"", b"segfault")

        with mock.patch("subprocess.run", side_effect=fail):
            with self.assertRaises(SystemExit):
                pt.cmd_tracebench(_tb_ns(rounds=1))

    def test_missing_trace_field_exit(self):
        bad = dict(MOCK_TRACE_JSON)
        del bad["struct_logs"]

        def bad_run(cmd, **kw):
            if cmd[1] == "trace":
                return subprocess.CompletedProcess(cmd, 0, json.dumps(bad).encode(), b"")
            return _mock_run(cmd, **kw)

        with mock.patch("subprocess.run", side_effect=bad_run):
            with self.assertRaises(SystemExit):
                pt.cmd_tracebench(_tb_ns(rounds=1))

    def test_missing_bench_median_exit(self):
        bad = dict(MOCK_BENCH_JSON)
        del bad["median_ns_per_op"]

        def bad_run(cmd, **kw):
            if cmd[1] == "bench":
                return subprocess.CompletedProcess(cmd, 0, json.dumps(bad).encode(), b"")
            return _mock_run(cmd, **kw)

        with mock.patch("subprocess.run", side_effect=bad_run):
            with self.assertRaises(SystemExit):
                pt.cmd_tracebench(_tb_ns(rounds=1))

    def test_malformed_json_exit(self):
        def bad_run(cmd, **kw):
            return subprocess.CompletedProcess(cmd, 0, b"not json", b"")

        with mock.patch("subprocess.run", side_effect=bad_run):
            with self.assertRaises(SystemExit):
                pt.cmd_tracebench(_tb_ns(rounds=1))

    def test_timeout_exit(self):
        def timeout_run(cmd, **kw):
            raise subprocess.TimeoutExpired(cmd, 1)

        with mock.patch("subprocess.run", side_effect=timeout_run):
            with self.assertRaises(SystemExit):
                pt.cmd_tracebench(_tb_ns(rounds=1))

    @mock.patch("subprocess.run", side_effect=_mock_run)
    def test_cross_round_parity(self, _):
        result = pt.cmd_tracebench(_tb_ns(rounds=3))
        self.assertEqual(len(result["paired_deltas_ns"]), 3)

    @mock.patch("subprocess.run", side_effect=_mock_run)
    def test_no_raw_data_leaked(self, _):
        result = pt.cmd_tracebench(_tb_ns())
        s = json.dumps(result)
        self.assertNotIn('"output"', s.replace('"filter_output"', ''))
        self.assertNotIn('"logs"', s)
        self.assertNotIn("stderr", s)

    def test_parity_output_mismatch_exit(self):
        bad_trace = dict(MOCK_TRACE_JSON, output="0xdead")

        def bad_run(cmd, **kw):
            if cmd[1] == "trace":
                return subprocess.CompletedProcess(cmd, 0, json.dumps(bad_trace).encode(), b"")
            return _mock_run(cmd, **kw)

        with mock.patch("subprocess.run", side_effect=bad_run):
            with self.assertRaises(SystemExit):
                pt.cmd_tracebench(_tb_ns(rounds=1))

    def test_parity_logs_mismatch_exit(self):
        bad_trace = dict(MOCK_TRACE_JSON, logs=[{"x": 1}])

        def bad_run(cmd, **kw):
            if cmd[1] == "trace":
                return subprocess.CompletedProcess(cmd, 0, json.dumps(bad_trace).encode(), b"")
            return _mock_run(cmd, **kw)

        with mock.patch("subprocess.run", side_effect=bad_run):
            with self.assertRaises(SystemExit):
                pt.cmd_tracebench(_tb_ns(rounds=1))

    def test_parity_missing_output_both_sides_exit(self):
        no_out_sim = {k: v for k, v in MOCK_SIM_JSON.items() if k != "output"}
        no_out_trace = {k: v for k, v in MOCK_TRACE_JSON.items() if k != "output"}

        def bad_run(cmd, **kw):
            if cmd[1] == "sim":
                return subprocess.CompletedProcess(cmd, 0, json.dumps(no_out_sim).encode(), b"")
            if cmd[1] == "trace":
                return subprocess.CompletedProcess(cmd, 0, json.dumps(no_out_trace).encode(), b"")
            return _mock_run(cmd, **kw)

        with mock.patch("subprocess.run", side_effect=bad_run):
            with self.assertRaises(SystemExit):
                pt.cmd_tracebench(_tb_ns(rounds=1))

    def test_median_paired_vs_difference_of_medians(self):
        timestamps = iter([
            # Round 0 (sim first): sim_start, sim_end, trace_start, trace_end
            100, 200,   300, 500,
            # Round 1 (trace first): trace_start, trace_end, sim_start, sim_end
            600, 900,   1000, 1100,
            # Round 2 (sim first): sim_start, sim_end, trace_start, trace_end
            1200, 1350, 1400, 1700,
            # Bench: start, end
            1800, 2000,
        ])

        def fake_perf_counter_ns():
            return next(timestamps)

        with mock.patch("subprocess.run", side_effect=_mock_run), \
             mock.patch("time.perf_counter_ns", side_effect=fake_perf_counter_ns):
            result = pt.cmd_tracebench(_tb_ns(rounds=3))

        # Round 0: sim_ns = 200-100 = 100, trace_ns = 500-300 = 200, delta = 100
        # Round 1: trace_ns = 900-600 = 300, sim_ns = 1100-1000 = 100, delta = 200
        # Round 2: sim_ns = 1350-1200 = 150, trace_ns = 1700-1400 = 300, delta = 150
        self.assertEqual(result["paired_deltas_ns"], [100, 200, 150])
        # Median of paired deltas = median([100, 200, 150]) = 150
        self.assertEqual(result["overhead_ns"], 150)

        # Difference of medians would be: median([200, 300, 300]) - median([100, 100, 150])
        #   = 300 - 100 = 200, which differs from 150
        trace_times = [200, 300, 300]
        sim_times = [100, 100, 150]
        diff_of_medians = int(statistics.median(trace_times) - statistics.median(sim_times))
        self.assertEqual(diff_of_medians, 200)
        self.assertNotEqual(result["overhead_ns"], diff_of_medians)


# ── codegen tests ──────────────────────────────────────────────────────────

class TestCodegen(unittest.TestCase):
    def test_elf64_detection(self):
        self.assertEqual(pt.detect_elf_format(OBJDUMP_ELF64_FIXTURE.splitlines()), "elf64-x86-64")

    def test_elf32_detection(self):
        self.assertEqual(pt.detect_elf_format(OBJDUMP_I386_CALLL.splitlines()), "elf32-i386")

    def test_arm_rejected(self):
        self.assertIsNone(pt.detect_elf_format(OBJDUMP_ARM_FIXTURE.splitlines()))

    def test_parse_symbols(self):
        syms = pt.parse_objdump(OBJDUMP_ELF64_FIXTURE.splitlines())
        names = [s["symbol"] for s in syms]
        self.assertIn("dispatch", names)
        self.assertIn("alloc_buffer", names)
        self.assertIn("tiny_leaf", names)

    def test_stack_ops_counted(self):
        syms = pt.parse_objdump(OBJDUMP_ELF64_FIXTURE.splitlines())
        dispatch = [s for s in syms if s["symbol"] == "dispatch"][0]
        self.assertGreater(dispatch["stack_ops"], 0)
        self.assertEqual(dispatch["indirect_branches"], 2)

    def test_calll_jmpl_counted(self):
        syms = pt.parse_objdump(OBJDUMP_I386_CALLL.splitlines())
        d = [s for s in syms if s["symbol"] == "dispatch"][0]
        self.assertEqual(d["indirect_branches"], 2)

    def test_source_refs_absolute(self):
        syms = pt.parse_objdump(OBJDUMP_ELF64_FIXTURE.splitlines())
        dispatch = [s for s in syms if s["symbol"] == "dispatch"][0]
        self.assertTrue(any("dispatch.zig" in r.get("source", "") for r in dispatch["source_refs"]))

    def test_source_refs_relative(self):
        syms = pt.parse_objdump(OBJDUMP_RELATIVE_SRC.splitlines())
        h = [s for s in syms if s["symbol"] == "handler"][0]
        self.assertTrue(any("file.zig:3" in r.get("source", "") for r in h["source_refs"]))

    def test_source_refs_semicolon(self):
        syms = pt.parse_objdump(OBJDUMP_I386_CALLL.splitlines())
        d = [s for s in syms if s["symbol"] == "dispatch"][0]
        self.assertTrue(any("smoke.c:1" in r.get("source", "") for r in d["source_refs"]))

    def test_refs_always_present(self):
        syms = pt.parse_objdump(OBJDUMP_ELF64_FIXTURE.splitlines())
        for s in syms:
            self.assertIn("source_refs", s)

    def test_refs_include_address_insn(self):
        syms = pt.parse_objdump(OBJDUMP_ELF64_FIXTURE.splitlines())
        dispatch = [s for s in syms if s["symbol"] == "dispatch"][0]
        for r in dispatch["source_refs"]:
            self.assertIn("address", r)
            self.assertIn("insn", r)

    def test_tiny_leaf_no_ops(self):
        syms = pt.parse_objdump(OBJDUMP_ELF64_FIXTURE.splitlines())
        tiny = [s for s in syms if s["symbol"] == "tiny_leaf"][0]
        self.assertEqual(tiny["stack_ops"], 0)
        self.assertEqual(tiny["indirect_branches"], 0)

    def test_hotpath_cross_ref_require_dso(self):
        hotpath = {"symbols": [
            {"symbol": "dispatch", "overhead_pct": 75.42, "dso": "guillotine"},
        ]}
        hp_p = _tmpwrite(json.dumps(hotpath), ".json")
        obj_p = _tmpwrite(OBJDUMP_ELF64_FIXTURE)
        try:
            ns = argparse.Namespace(input=obj_p, hotpath=hp_p, require_dso="guillotine", output=None)
            result = pt.cmd_codegen(ns)
            hot = [c for c in result["candidates"] if c.get("hot")]
            self.assertGreater(len(hot), 0)
            self.assertEqual(hot[0]["symbol"], "dispatch")
        finally:
            os.unlink(hp_p)
            os.unlink(obj_p)

    def test_require_dso_filters_other(self):
        hotpath = {"symbols": [
            {"symbol": "dispatch", "overhead_pct": 75.42, "dso": "other_binary"},
        ]}
        hp_p = _tmpwrite(json.dumps(hotpath), ".json")
        obj_p = _tmpwrite(OBJDUMP_ELF64_FIXTURE)
        try:
            with self.assertRaises(SystemExit):
                pt.cmd_codegen(argparse.Namespace(
                    input=obj_p, hotpath=hp_p, require_dso="guillotine", output=None))
        finally:
            os.unlink(hp_p)
            os.unlink(obj_p)

    def test_duplicate_symbol_different_dso(self):
        hotpath = {"symbols": [
            {"symbol": "dispatch", "overhead_pct": 75.42, "dso": "guillotine"},
            {"symbol": "dispatch", "overhead_pct": 10.50, "dso": "other"},
        ]}
        hp_p = _tmpwrite(json.dumps(hotpath), ".json")
        obj_p = _tmpwrite(OBJDUMP_ELF64_FIXTURE)
        try:
            result = pt.cmd_codegen(argparse.Namespace(
                input=obj_p, hotpath=hp_p, require_dso="guillotine", output=None))
            hot = [c for c in result["candidates"] if c.get("hot")]
            self.assertEqual(len(hot), 1)
            self.assertAlmostEqual(hot[0]["overhead_pct"], 75.42)
        finally:
            os.unlink(hp_p)
            os.unlink(obj_p)

    def test_ambiguous_same_dso_rejected(self):
        hotpath = {"symbols": [
            {"symbol": "dispatch", "overhead_pct": 75.42, "dso": "guillotine"},
            {"symbol": "dispatch", "overhead_pct": 10.50, "dso": "guillotine"},
        ]}
        hp_p = _tmpwrite(json.dumps(hotpath), ".json")
        obj_p = _tmpwrite(OBJDUMP_ELF64_FIXTURE)
        try:
            with self.assertRaises(SystemExit):
                pt.cmd_codegen(argparse.Namespace(
                    input=obj_p, hotpath=hp_p, require_dso="guillotine", output=None))
        finally:
            os.unlink(hp_p)
            os.unlink(obj_p)

    def test_hotpath_without_require_dso_rejected(self):
        hp_p = _tmpwrite(json.dumps({"symbols": []}), ".json")
        obj_p = _tmpwrite(OBJDUMP_ELF64_FIXTURE)
        try:
            with self.assertRaises(SystemExit):
                pt.cmd_codegen(argparse.Namespace(
                    input=obj_p, hotpath=hp_p, require_dso=None, output=None))
        finally:
            os.unlink(hp_p)
            os.unlink(obj_p)

    def test_no_symbols_rejected(self):
        p = _tmpwrite("test:     file format elf64-x86-64\n\nDisassembly:\n")
        try:
            with self.assertRaises(SystemExit):
                pt.cmd_codegen(argparse.Namespace(input=p, hotpath=None, require_dso=None, output=None))
        finally:
            os.unlink(p)

    def test_indirect_gives_hypothesis(self):
        syms = pt.parse_objdump(OBJDUMP_ELF64_FIXTURE.splitlines())
        dispatch = [s for s in syms if s["symbol"] == "dispatch"][0]
        entry = pt._build_codegen_entry(dispatch, 75.0, True)
        self.assertTrue(entry["actionable"])
        self.assertTrue(any("benchmark" in h.lower() or "verify" in h.lower()
                            for h in entry["hypotheses"]))

    def test_observations_vs_hypotheses_distinct(self):
        obj_p = _tmpwrite(OBJDUMP_ELF64_FIXTURE)
        try:
            result = pt.cmd_codegen(argparse.Namespace(
                input=obj_p, hotpath=None, require_dso=None, output=None))
            for c in result["candidates"]:
                self.assertIn("observations", c)
                self.assertIn("hypotheses", c)
        finally:
            os.unlink(obj_p)


class TestCodegenCLI(unittest.TestCase):
    def test_cli_elf(self):
        p = _tmpwrite(OBJDUMP_ELF64_FIXTURE)
        try:
            r = subprocess.run([sys.executable, SCRIPT, "codegen", p],
                               capture_output=True, text=True, timeout=10)
            self.assertEqual(r.returncode, 0)
            data = json.loads(r.stdout)
            self.assertEqual(data["elf_format"], "elf64-x86-64")
        finally:
            os.unlink(p)

    def test_cli_reject_arm(self):
        p = _tmpwrite(OBJDUMP_ARM_FIXTURE)
        try:
            r = subprocess.run([sys.executable, SCRIPT, "codegen", p],
                               capture_output=True, text=True, timeout=10)
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("ELF x86", r.stderr)
        finally:
            os.unlink(p)

    def test_cli_hotpath_requires_dso(self):
        hp_p = _tmpwrite(json.dumps({"symbols": []}), ".json")
        obj_p = _tmpwrite(OBJDUMP_ELF64_FIXTURE)
        try:
            r = subprocess.run([sys.executable, SCRIPT, "codegen", obj_p,
                                "--hotpath", hp_p],
                               capture_output=True, text=True, timeout=10)
            self.assertNotEqual(r.returncode, 0)
        finally:
            os.unlink(hp_p)
            os.unlink(obj_p)


# ── Deterministic seeded invariant tests ───────────────────────────────────

class TestDeterministicInvariants(unittest.TestCase):
    def test_hotpath_sorted_property(self):
        rng = random.Random(42)
        for _ in range(50):
            n = rng.randint(1, 20)
            lines = []
            for _ in range(n):
                pct = round(rng.uniform(0.01, 99.99), 2)
                sym = "sym_" + "".join(rng.choices("abcdefghij", k=5))
                lines.append(f"    {pct:6.2f}%  bench    guillotine            [.] {sym}")
            rows = pt.parse_perf_report(lines)
            for i in range(len(rows) - 1):
                self.assertGreaterEqual(rows[i]["overhead_pct"], rows[i + 1]["overhead_pct"])

    def test_cache_hw_nonneg_property(self):
        rng = random.Random(99)
        for _ in range(50):
            refs = rng.randint(0, 10_000_000)
            misses = rng.randint(0, refs) if refs > 0 else 0
            fixture = f"{refs};;cache-references;100;100.00;;\n{misses};;cache-misses;100;100.00;;\n"
            p = _tmpwrite(fixture)
            try:
                result = pt.cmd_cache(argparse.Namespace(input=p, mode="hardware", output=None))
                rate = result["analysis"].get("miss_rate")
                if rate is not None:
                    self.assertGreaterEqual(rate, 0)
                    self.assertLessEqual(rate, 1.0)
            finally:
                os.unlink(p)

    def test_cache_sw_rates_property(self):
        rng = random.Random(77)
        for _ in range(50):
            h = rng.randint(0, 1000)
            m = rng.randint(0, 1000)
            obj = {"name": "x", "definition": "y", "hits": h, "misses": m}
            p = _tmpwrite(json.dumps(obj), ".json")
            try:
                result = pt.cmd_cache(argparse.Namespace(input=p, mode="software", output=None))
                c = result["counters"][0]
                self.assertEqual(c["total"], h + m)
                if c["total"] > 0:
                    self.assertAlmostEqual(c["hit_rate"] + c["miss_rate"], 1.0, places=5)
                else:
                    self.assertIsNone(c["hit_rate"])
                    self.assertIsNone(c["miss_rate"])
            finally:
                os.unlink(p)

    def test_codegen_no_false_actionable(self):
        rng = random.Random(7)
        header = "test:     file format elf64-x86-64\n\nDisassembly of section .text:\n\n"
        for _ in range(30):
            sym = "fn_" + "".join(rng.choices("abcdef", k=4))
            body = header + f"0000000000401000 <{sym}>:\n  401000:\tretq\n"
            p = _tmpwrite(body)
            try:
                result = pt.cmd_codegen(argparse.Namespace(
                    input=p, hotpath=None, require_dso=None, output=None))
                for c in result["candidates"]:
                    self.assertTrue(c.get("hot") or c.get("actionable"))
            finally:
                os.unlink(p)


if __name__ == "__main__":
    unittest.main()
