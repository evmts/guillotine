#!/usr/bin/env python3
"""Unit tests for scripts/arch-profile.py and scripts/bench-gen.py."""

from __future__ import annotations

import importlib.util
import json
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPTS_DIR = Path(__file__).resolve().parent


def load_mod(name: str, filename: str):
    spec = importlib.util.spec_from_file_location(name, SCRIPTS_DIR / filename)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


arch_profile = load_mod("arch_profile", "arch-profile.py")
bench_gen = load_mod("bench_gen", "bench-gen.py")


class ArchProfileTests(unittest.TestCase):
    def test_parse_aarch64_disassembly_counts_icache_branches_spills(self) -> None:
        disasm = [
            "0000000100001000 <instructions.handlers_arithmetic.Handlers(Frame).add>:",
            "100001000:\tstp\tx29, x30, [sp, #-16]!",
            "100001004:\tadd\tx0, x1, x2",
            "100001008:\tcbz\tx0, 0x100001014",
            "10000100c:\tldr\tx8, [x3, #8]",
            "100001010:\tbr\tx8",
            "100001014:\tldp\tx29, x30, [sp], #16",
            "100001018:\tret",
        ]
        arch, rows = arch_profile.parse_disassembly_metrics(disasm, arch="aarch64")
        self.assertEqual(arch, "aarch64")
        self.assertEqual(len(rows), 1)
        r = rows[0]
        self.assertEqual(r["insns"], 7)
        self.assertEqual(r["code_bytes"], 28)
        self.assertEqual(r["cond_branches"], 1)
        self.assertEqual(r["indirect_branches"], 1)
        self.assertEqual(r["spills"], 2)

    def test_parse_x86_64_disassembly_counts_indirect_and_spills(self) -> None:
        disasm = [
            "0000000000401000 <instructions.handlers_stack.Handlers(Frame).dup>:",
            "  401000:\tpushq\t%rbp",
            "  401001:\taddq\t%rsi, %rdi",
            "  401004:\tje\t401010",
            "  401006:\tjmpq\t*(%rax)",
            "  401010:\tpopq\t%rbp",
        ]
        arch, rows = arch_profile.parse_disassembly_metrics(disasm, arch="x86_64")
        self.assertEqual(arch, "x86_64")
        self.assertEqual(len(rows), 1)
        r = rows[0]
        self.assertEqual(r["cond_branches"], 1)
        self.assertEqual(r["indirect_branches"], 1)
        self.assertEqual(r["spills"], 2)

    def test_static_baseline_catches_icache_and_spill_regression(self) -> None:
        base = {
            "total_code_bytes": 1000,
            "symbols": [
                {"symbol": "handlers_arithmetic.add", "short_name": "add", "spills": 0, "indirect_branches": 1}
            ],
        }
        cand = {
            "total_code_bytes": 1200,
            "symbols": [
                {"symbol": "handlers_arithmetic.add", "short_name": "add", "spills": 4, "indirect_branches": 2}
            ],
        }
        regs = arch_profile.check_static_baseline(cand, base, max_icache_growth_pct=10.0)
        self.assertEqual(len(regs), 3)

    def test_compare_microarch_reports_detects_confirmed_regression(self) -> None:
        base = {
            "results": [
                {
                    "name": "cache/slot_store_l3_65536",
                    "ops_per_iter": 100,
                    "median_ns_per_op": 10.0,
                    "samples_ns": [1000, 1005, 995, 1002, 998, 1001, 999, 1003, 997, 1000],
                }
            ],
            "derived_pairs": [
                {"name": "knee/slot_store_l3_vs_l1", "kind": "cache_knee", "ratio": 2.0}
            ],
        }
        cand = {
            "results": [
                {
                    "name": "cache/slot_store_l3_65536",
                    "ops_per_iter": 100,
                    "median_ns_per_op": 14.0,
                    "samples_ns": [1400, 1410, 1390, 1405, 1395, 1402, 1398, 1404, 1396, 1400],
                }
            ],
            "derived_pairs": [
                {"name": "knee/slot_store_l3_vs_l1", "kind": "cache_knee", "ratio": 3.0}
            ],
        }
        rows, pairs, regs = arch_profile.compare_microarch_reports(base, cand)
        self.assertEqual(rows[0]["status"], "REGRESSED")
        self.assertEqual(pairs[0]["status"], "REGRESSED")
        self.assertEqual(len(regs), 2)


class BenchGenTests(unittest.TestCase):
    def test_seeded_generation_is_deterministic_across_all_families(self) -> None:
        a = bench_gen.generate_suite(12345, len(bench_gen.FAMILIES), list(bench_gen.FAMILIES), 32)
        b = bench_gen.generate_suite(12345, len(bench_gen.FAMILIES), list(bench_gen.FAMILIES), 32)
        self.assertEqual(a, b)
        self.assertEqual(a["count"], len(bench_gen.FAMILIES))
        for w in a["workloads"]:
            self.assertTrue(w["bytecode"].startswith("0x"))
            raw = bytes.fromhex(w["bytecode"][2:])
            self.assertEqual(len(raw), w["bytecode_bytes"])
            # Ends with RETURN (0xf3)
            self.assertEqual(raw[-1], 0xF3)

    def test_cli_writes_valid_json(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            out = Path(td) / "gen.json"
            rc = bench_gen.main(["--seed", "7", "--count", "6", "--steps", "16", "--out", str(out)])
            self.assertEqual(rc, 0)
            parsed = json.loads(out.read_text(encoding="utf-8"))
            self.assertEqual(parsed["schema_version"], "evm-procedural-bench.v1")
            self.assertEqual(len(parsed["workloads"]), 6)


if __name__ == "__main__":
    unittest.main()
