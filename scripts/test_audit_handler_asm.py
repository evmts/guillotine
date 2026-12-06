#!/usr/bin/env python3
"""Unit tests for scripts/audit-handler-asm.py (x86_64, AArch64, and baseline gate)."""

from __future__ import annotations

import importlib.util
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT_PATH = Path(__file__).resolve().parent / "audit-handler-asm.py"
SPEC = importlib.util.spec_from_file_location("audit_handler_asm", SCRIPT_PATH)
assert SPEC is not None and SPEC.loader is not None
audit = importlib.util.module_from_spec(SPEC)
sys.modules["audit_handler_asm"] = audit
SPEC.loader.exec_module(audit)


SAMPLE_X86 = """\
zig-out/bin/guillotine: file format elf64-x86-64

0000000000401000 <instructions.handlers_arithmetic.Handlers(Frame(cfg)).add>:
  401000:\taddq   (%rdx), %r8
  401003:\tjmpq   *0x8(%rsi)

0000000000401100 <instructions.handlers_arithmetic.Handlers(Frame(cfg)).mulmod>:
  401100:\tpushq  %rbp
  401101:\tsubq   $0x20, %rsp
  401105:\tcallq  402000 <barrett_mulmod.mulmodFast>
  40110a:\tpopq   %rbp
  40110b:\tjmpq   *0x8(%rsi)
"""

SAMPLE_A64 = """\
zig-out/bin/guillotine: file format mach-o arm64

0000000100004000 <_instructions.handlers_arithmetic.Handlers(Frame(cfg)).add>:
100004000:\tadds\tx4, x4, x8
100004004:\tldr\tx16, [x1, #8]
100004008:\tbr\tx16

0000000100004100 <_instructions.handlers_memory.Handlers(Frame(cfg)).mstore>:
100004100:\tsub\tsp, sp, #0x40
100004104:\tstp\tx29, x30, [sp, #0x30]
100004108:\tbl\t0x100008000 <_memory_grow_slow>
10000410c:\tldp\tx29, x30, [sp, #0x30]
100004110:\tbr\tx16
"""


class AuditHandlerAsmTests(unittest.TestCase):
    def test_x86_64_clean_vs_dirty_detection(self) -> None:
        arch, rows = audit.parse_disassembly(SAMPLE_X86.splitlines(), arch="auto")
        self.assertEqual(arch, "x86_64")
        self.assertEqual(len(rows), 2)
        by_name = {r["name"]: r for r in rows}
        self.assertEqual(by_name["add"]["calls"], 0)
        self.assertEqual(by_name["add"]["push"], 0)
        self.assertEqual(by_name["mulmod"]["calls"], 1)
        self.assertEqual(by_name["mulmod"]["push"], 1)
        self.assertEqual(by_name["mulmod"]["pop"], 1)
        self.assertEqual(by_name["mulmod"]["sub"], 1)

    def test_aarch64_tail_br_is_clean_and_bl_spill_is_dirty(self) -> None:
        arch, rows = audit.parse_disassembly(SAMPLE_A64.splitlines(), arch="auto")
        self.assertEqual(arch, "aarch64")
        self.assertEqual(len(rows), 2)
        by_name = {r["name"]: r for r in rows}
        # Tail call `br x16` must NOT be counted as a call or spill!
        self.assertEqual(by_name["add"]["calls"], 0)
        self.assertEqual(by_name["add"]["push"], 0)
        self.assertEqual(by_name["add"]["pop"], 0)
        self.assertEqual(by_name["add"]["sub"], 0)
        # Non-tail `bl` + stack frame must be counted.
        self.assertEqual(by_name["mstore"]["calls"], 1)
        self.assertEqual(by_name["mstore"]["sub"], 1)
        self.assertEqual(by_name["mstore"]["push"], 1)
        self.assertEqual(by_name["mstore"]["pop"], 1)

    def test_baseline_regression_gate(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base_dis = Path(tmp) / "base.asm"
            reg_dis = Path(tmp) / "reg.asm"
            baseline_json = Path(tmp) / "baseline.json"
            base_dis.write_text(SAMPLE_A64, encoding="utf-8")
            # Regress clean `add` by adding a stack spill
            reg_dis.write_text(
                SAMPLE_A64.replace(
                    "100004000:\tadds\tx4, x4, x8",
                    "100004000:\tsub\tsp, sp, #0x10\n100004002:\tadds\tx4, x4, x8",
                ),
                encoding="utf-8",
            )
            self.assertEqual(audit.main([str(base_dis), "--write-baseline", str(baseline_json)]), 0)
            self.assertEqual(audit.main([str(base_dis), "--baseline", str(baseline_json), "--max-dirty", "1"]), 0)
            self.assertEqual(audit.main([str(reg_dis), "--baseline", str(baseline_json)]), 1)
            self.assertEqual(audit.main([str(base_dis), "--max-dirty", "0"]), 1)


if __name__ == "__main__":
    unittest.main()
