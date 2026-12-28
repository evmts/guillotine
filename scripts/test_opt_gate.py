#!/usr/bin/env python3
"""Unit tests for scripts/opt-gate.py."""

from __future__ import annotations

import importlib.util
import sys
import unittest
from pathlib import Path

SCRIPT_PATH = Path(__file__).resolve().parent / "opt-gate.py"
SPEC = importlib.util.spec_from_file_location("opt_gate", SCRIPT_PATH)
assert SPEC is not None and SPEC.loader is not None
opt_gate = importlib.util.module_from_spec(SPEC)
sys.modules["opt_gate"] = opt_gate
SPEC.loader.exec_module(opt_gate)


class OptGateTests(unittest.TestCase):
    def test_classify_paths_routes_subsystems(self) -> None:
        self.assertEqual(opt_gate.classify_paths(["src/jit/x86_64_fast.zig"]), {"jit"})
        self.assertEqual(opt_gate.classify_paths(["src/core/barrett_mulmod.zig"]), {"crypto"})
        self.assertEqual(opt_gate.classify_paths(["src/evmc_host_db.zig", "src/block/mv_memory.zig"]), {"storage"})
        self.assertEqual(opt_gate.classify_paths(["src/instructions/handlers_arithmetic.zig"]), {"tier0"})
        self.assertEqual(opt_gate.classify_paths(["src/layer2/op_stack.zig"]), {"l2"})
        self.assertEqual(opt_gate.classify_paths(["bench/micro_bench.zig"]), {"bench"})
        self.assertEqual(opt_gate.classify_paths(["verify/lean/GuillotineVerify/PerfOptimizations.lean"]), {"verify"})

    def test_ab_evidence_changes_run_both_sides_of_the_gate(self) -> None:
        for path in ("ab-perf-gate.py", "bench-pinned.py", "test_ab_perf_gate.py", "test_bench_pinned.py"):
            profiles = opt_gate.classify_paths(["scripts/" + path])
            self.assertEqual(profiles, {"bench"})
            steps = opt_gate.build_plan(profiles, tier="fast")
            cmd = next(step.cmd for step in steps if step.label == "bench-python-tests")
            self.assertIn("scripts/test_bench_pinned.py", cmd)
            self.assertIn("scripts/test_ab_perf_gate.py", cmd)

    def test_fast_tier_jit_plan_contains_filtered_smt_and_test_jit(self) -> None:
        steps = opt_gate.build_plan({"jit"}, tier="fast")
        labels = [s.label for s in steps]
        self.assertIn("static-hygiene-gate", labels)
        self.assertIn("smt-filtered", labels)
        self.assertIn("jit-tests", labels)
        self.assertNotIn("llvm-ir-alive2", labels)
        self.assertNotIn("lean4-kernel-proofs", labels)

    def test_standard_tier_adds_ir_and_targeted_fuzz(self) -> None:
        steps = opt_gate.build_plan({"jit", "crypto"}, tier="standard", fuzz_seconds=3, fuzz_threads=2)
        labels = [s.label for s in steps]
        self.assertIn("llvm-ir-alive2", labels)
        self.assertIn("fuzz-jit-dual-isa", labels)
        self.assertIn("fuzz-perf-kernels", labels)
        self.assertNotIn("lean4-kernel-proofs", labels)

    def test_full_tier_adds_lean_opcodes_and_full_smt(self) -> None:
        steps = opt_gate.build_plan({"tier0"}, tier="full")
        labels = [s.label for s in steps]
        self.assertIn("smt-full-strict", labels)
        self.assertIn("lean4-kernel-proofs", labels)
        self.assertIn("opcode-differential", labels)
        self.assertIn("fuzz-corpus-replay", labels)

    def test_dry_run_cli_succeeds(self) -> None:
        rc = opt_gate.main(["--files", "src/jit/codegen.zig", "--tier", "standard", "--dry-run"])
        self.assertEqual(rc, 0)


if __name__ == "__main__":
    unittest.main()
