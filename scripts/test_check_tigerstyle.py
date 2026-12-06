#!/usr/bin/env python3
"""Regression tests (including negative proofs) for scripts/check-tigerstyle.py."""

import importlib.util
import pathlib
import sys
import unittest

SCRIPT_PATH = pathlib.Path(__file__).resolve().parent / "check-tigerstyle.py"
SPEC = importlib.util.spec_from_file_location("check_tigerstyle", SCRIPT_PATH)
MOD = importlib.util.module_from_spec(SPEC)
assert SPEC and SPEC.loader
sys.modules["check_tigerstyle"] = MOD
SPEC.loader.exec_module(MOD)


class TestCheckTigerstyle(unittest.TestCase):
    def test_catches_production_code_after_first_test_block(self):
        src = """
pub fn ok() u64 { return 1; }

test "early test block" {
    @panic("allowed inside test");
    unreachable;
}

pub fn hidden_after_test() void {
    @panic("boom in prod after test");
}
"""
        findings = MOD.scan_production_text("src/example.zig", src)
        self.assertEqual(len(findings), 1)
        self.assertEqual(findings[0].rule, "panic")
        self.assertEqual(findings[0].line, 10)

    def test_catches_multiline_empty_catch_and_swallowed_errors(self):
        src = """
pub fn bad(x: anyerror!u64) ?u64 {
    _ = x catch {
    };
    _ = x catch |_| { };
    _ = x catch &.{};
    _ = x catch undefined;
    return x catch null;
}
"""
        findings = MOD.scan_production_text("src/example.zig", src)
        rules = sorted(f.rule for f in findings)
        self.assertEqual(
            rules,
            ["catch_empty_slice", "catch_null", "catch_undefined", "empty_catch", "empty_catch"],
        )

    def test_catches_debug_assert_print_unreachable_and_not_implemented(self):
        src = """
const std = @import("std");
pub fn bad(cond: bool) !void {
    std.debug.assert(cond);
    std.debug.print("hi\\n", .{});
    if (!cond) return error.NotImplemented;
    unreachable;
}
"""
        findings = MOD.scan_production_text("src/example.zig", src)
        rules = sorted(f.rule for f in findings)
        self.assertEqual(
            rules,
            ["not_implemented", "std.debug.assert", "std.debug.print", "unreachable"],
        )

    def test_ignores_comments_and_strings(self):
        src = """
// @panic("not code") unreachable std.debug.print("x") catch {} error.NotImplemented
pub const msg = "@panic(1) catch null std.debug.assert(false)";
pub fn clean() void {}
"""
        self.assertEqual(MOD.scan_production_text("src/example.zig", src), [])

    def test_catches_missing_before_instruction_in_opcode_handler(self):
        src = """
pub fn Handlers(FrameType: type) type {
    return struct {
        pub fn bad_op(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64, t1: u64, t2: u64, t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            return N.next(self, .ADD, cursor, N.StackView.init(sp, t0, t1, t2, t3), gas);
        }
        pub fn bad_slow(self: *FrameType, cursor: [*]const Dispatch.Item) Error![*]const FrameType.Dispatch.Item {
            return cursor + 1;
        }
        pub fn good_op(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64, t1: u64, t2: u64, t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            const s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .ADD, cursor, s, gas);
            return N.next(self, .ADD, cursor, s, gas);
        }
    };
}
"""
        findings = MOD.scan_production_text("src/instructions/handlers_arithmetic.zig", src)
        self.assertEqual(len(findings), 2)
        self.assertTrue(all(f.rule == "missing_before_instruction" for f in findings))
        self.assertIn("bad_op", findings[0].message)
        self.assertIn("bad_slow", findings[1].message)

    def test_repo_passes(self):
        scanned, findings = MOD.scan_repo(MOD.REPO_ROOT)
        self.assertGreater(scanned, 150)
        self.assertEqual(findings, [])


if __name__ == "__main__":
    unittest.main()
