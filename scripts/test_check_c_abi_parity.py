#!/usr/bin/env python3
"""Regression tests (including negative proofs) for scripts/check-c-abi-parity.py."""

import importlib.util
import pathlib
import sys
import unittest

SCRIPT_PATH = pathlib.Path(__file__).resolve().parent / "check-c-abi-parity.py"
SPEC = importlib.util.spec_from_file_location("check_c_abi_parity", SCRIPT_PATH)
MOD = importlib.util.module_from_spec(SPEC)
assert SPEC and SPEC.loader
sys.modules["check_c_abi_parity"] = MOD
SPEC.loader.exec_module(MOD)


class TestCheckCAbiParity(unittest.TestCase):
    def test_catches_missing_header_declaration(self):
        zig = {"src/evm_c_api.zig": "export fn guillotine_foo() void {}\nexport fn guillotine_bar() void {}\n"}
        hdr = "void guillotine_foo(void);\n"
        count, errors = MOD.check_pair(zig, "guillotine.h", hdr, ("guillotine_",))
        self.assertEqual(count, 2)
        self.assertEqual(len(errors), 1)
        self.assertIn("guillotine_bar", errors[0])

    def test_catches_dangling_header_declaration(self):
        zig = {"src/evm_c_api.zig": "export fn guillotine_foo() void {}\n"}
        hdr = "void guillotine_foo(void);\nvoid guillotine_removed(void);\n"
        _, errors = MOD.check_pair(zig, "guillotine.h", hdr, ("guillotine_",))
        self.assertEqual(len(errors), 1)
        self.assertIn("guillotine_removed", errors[0])

    def test_ignores_commented_out_header_declarations(self):
        zig = {"src/evm_c_api.zig": "export fn guillotine_foo() void {}\n"}
        hdr = "void guillotine_foo(void);\n// void guillotine_old(void);\n/* void guillotine_old2(void); */\n"
        _, errors = MOD.check_pair(zig, "guillotine.h", hdr, ("guillotine_",))
        self.assertEqual(errors, [])

    def test_repo_passes(self):
        counts, errors = MOD.check_repo(MOD.REPO_ROOT)
        self.assertGreaterEqual(counts["guillotine_ffi"], 66)
        self.assertGreaterEqual(counts["guillotine_evmc"], 2)
        self.assertEqual(errors, [])


if __name__ == "__main__":
    unittest.main()
