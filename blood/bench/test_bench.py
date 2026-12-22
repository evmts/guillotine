#!/usr/bin/env python3
"""Checks that the benchmark refuses wrong results. No native library is needed."""
import ctypes
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

import bench

LEFT = 123


def interpret(code):
    """Run a workload on Python integers: (output, gas used, memory bytes). Shares no engine code."""
    ops, stack, memory, gas, pc = bench.cases.OPS, [], bytearray(), 0, 0

    def expand(end):
        words, old = max(-(-end // 32), len(memory) // 32), len(memory) // 32
        memory.extend(bytes(32 * (words - old)))
        return 3 * (words - old) + words * words // 512 - old * old // 512

    while pc < len(code):
        op, pc = code[pc], pc + 1
        if op in ops:
            arity, cost, function = ops[op]
            args = [stack.pop() for _ in range(arity)]
            if op == 0x0A:
                cost += 50 * ((args[1].bit_length() + 7) // 8)
            stack.append(function(*args, *[0] * (3 - arity)))
            gas += cost
        elif 0x5F <= op <= 0x7F:
            size = op - 0x5F
            stack.append(int.from_bytes(code[pc : pc + size], "big"))
            pc += size
            gas += 3 if size else 2
        elif 0x80 <= op <= 0x8F:
            stack.append(stack[0x7F - op])
            gas += 3
        elif 0x90 <= op <= 0x9F:
            other = 0x8E - op
            stack[-1], stack[other] = stack[other], stack[-1]
            gas += 3
        elif op == 0x00:
            return b"", gas, len(memory)
        elif op == 0x50:
            stack.pop()
            gas += 2
        elif op == 0x51:
            at = stack.pop()
            gas += 3 + expand(at + 32)
            stack.append(int.from_bytes(memory[at : at + 32], "big"))
        elif op == 0x52:
            at, value = stack.pop(), stack.pop()
            gas += 3 + expand(at + 32)
            memory[at : at + 32] = value.to_bytes(32, "big")
        elif op in (0x56, 0x57):
            target = stack.pop()
            taken = op == 0x56 or stack.pop() != 0
            gas += 8 if op == 0x56 else 10
            if taken:
                if code[target] != 0x5B:
                    raise ValueError(f"jump to {target}, which is not a JUMPDEST")
                pc = target
        elif op == 0x5B:
            gas += 1
        elif op == 0x5E:
            to, start, size = stack.pop(), stack.pop(), stack.pop()
            gas += 3 + 3 * (-(-size // 32)) + expand(max(to, start) + size)
            memory[to : to + size] = memory[start : start + size]
        elif op == 0xF3:
            at, size = stack.pop(), stack.pop()
            gas += expand(at + size)
            return bytes(memory[at : at + size]), gas, len(memory)
        else:
            raise ValueError(f"opcode {op:#04x} is not in this interpreter")
    return b"", gas, len(memory)


class FakeBlood:
    check_trap = bench.engines.Blood.check_trap

    def __init__(self, output, wrong_after=None, size=None, silent_call=None, trap=0):
        self.output, self.calls, self.wrong_after = output, 0, wrong_after
        self.size = len(output) if size is None else size
        self.silent_call, self.trap = silent_call, trap

    def last_trap(self):
        return self.trap

    def run(self, code, data, gas):
        return 0, LEFT, self.output

    def exec_raw(self, code, code_len, data, data_len, gas, out, cap, meta, meta_len):
        self.calls += 1
        out.raw = self.output.ljust(32, b"\0")
        if self.calls != self.silent_call:
            meta[0], meta[1] = self.size, LEFT - (self.calls == self.wrong_after)
        return 0


class FakeZig:
    def __init__(self, output, left=LEFT):
        self.result = (True, left, output)
        self.lib = types.SimpleNamespace(guillotine_call=lambda handle, params: self.result)

    def prepare(self, code, data, gas):
        return 1, ctypes.c_int(0)

    def take(self, result):
        return result

    def run(self, code, data, gas):
        return self.result


class Bench(unittest.TestCase):
    args = types.SimpleNamespace(rounds=2, batch=3, warmup=1)
    word = b"\x07" * 32

    def measure(self, blood, zig):
        return bench.measure(blood, zig, "fake", b"\x00", self.word, self.args)

    def test_matching_engines_are_measured(self):
        blood = FakeBlood(self.word)
        report = self.measure(blood, FakeZig(self.word))
        self.assertEqual(report["gas_used"], bench.GAS - LEFT)
        self.assertEqual(len(report["blood"]["batch_ns_per_call"]), 2)
        self.assertEqual(blood.calls, 9)

    def test_disagreement_stops_the_run(self):
        for blood, zig in [
            (FakeBlood(b"\x08" * 32), FakeZig(self.word)),
            (FakeBlood(self.word), FakeZig(b"\x08" * 32)),
            (FakeBlood(self.word), FakeZig(self.word, LEFT + 1)),
        ]:
            with self.assertRaises(SystemExit):
                self.measure(blood, zig)

    def test_one_wrong_result_in_the_last_batch_stops_the_run(self):
        with self.assertRaises(SystemExit):
            self.measure(FakeBlood(self.word, wrong_after=9), FakeZig(self.word))

    def test_an_output_length_past_the_buffer_stops_the_run(self):
        # All 32 bytes are right, so slicing the buffer to 33 would hide the bad length.
        with self.assertRaises(SystemExit):
            self.measure(FakeBlood(self.word, size=33), FakeZig(self.word))

    def test_a_timed_call_that_does_not_write_its_metadata_stops_the_run(self):
        with self.assertRaises(SystemExit):
            self.measure(FakeBlood(self.word, silent_call=8), FakeZig(self.word))

    def test_a_trap_stops_the_run(self):
        with self.assertRaisesRegex(RuntimeError, "trap"):
            self.measure(FakeBlood(self.word, trap=1), FakeZig(self.word))

    def test_a_workload_that_leaves_no_gas_is_refused(self):
        # A trapped call can report status 0 with zeroed metadata, which must not look right.
        blood, zig = FakeBlood(self.word), FakeZig(self.word, 0)
        blood.run = lambda code, data, gas: (0, 0, self.word)
        with self.assertRaises(SystemExit):
            self.measure(blood, zig)

    def test_spread_and_confidence(self):
        got = bench.summary(list(range(30, 0, -1)), 1)
        self.assertEqual(got["ns_per_call_iqr"], 14.5)
        self.assertEqual(got["ns_per_call_p50_ci95"], [10, 21])
        self.assertIsNone(bench.median_interval([1, 2, 3, 4, 5]))
        self.assertEqual(bench.median_interval([6, 5, 4, 3, 2, 1]), [1, 6])

    def test_every_harness_file_is_hashed(self):
        self.assertEqual([p.name for p in bench.HARNESS], ["bench.py", "engines.py", "cases.py"])

    def test_p95_uses_the_nearest_rank(self):
        self.assertEqual(bench.summary(list(range(1, 101)), 1)["ns_per_call_p95"], 95)
        self.assertEqual(bench.summary([1, 2], 1)["ns_per_call_p95"], 2)

    def test_workloads_return_the_expected_word(self):
        for name, (code, output) in bench.workloads().items():
            self.assertEqual(interpret(code)[0], output, name)

    def test_steady_memory_bytecode(self):
        offset = "8260ff1660051b"  # (i & 255) << 5
        want = "7f" + "00" * 31 + "01" + "6103e8" + "5b90"
        want += "80" + offset + "52" + "6020" + offset + "5f5e" + "5f5101" + "8101"
        want += "906001900380" + "61002457" + "505f5260205ff3"
        self.assertEqual(bench.memory_steady(1_000)[0].hex(), want)

    def test_steady_memory_gas_is_linear_and_expanding_memory_gas_is_not(self):
        # Steady: 18 outside the loop, 896 for 256 words of memory, 93 a pass.
        for n in (1_000, 5_000):
            code, output = bench.memory_steady(n)
            self.assertEqual(interpret(code), (output, 18 + 896 + 93 * n, 8_192))
        small, large = (interpret(bench.memory_expanding(n)[0]) for n in (1_000, 5_000))
        self.assertEqual((small[2], large[2]), (32 * 1_001, 32 * 5_001))
        self.assertGreater(large[1], 5 * small[1])

    def test_both_memory_workloads_are_labeled(self):
        names = set(bench.workloads())
        self.assertLessEqual({"memory-steady", "memory-expanding"}, names)
        self.assertNotIn("memory", names)

    def test_jit_is_refused(self):
        bench.require_no_jit("off", {"enable_jit": False})
        with self.assertRaisesRegex(SystemExit, "some-handle.*JIT"):
            bench.require_no_jit("some-handle", {"enable_jit": True})

    def test_main_refuses_a_jit_handle_before_timing(self):
        zig = mock.Mock()
        zig.options.return_value = {"enable_jit": True}
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "report.json"
            argv = ["bench.py", "--blood-lib", "b", "--zig-lib", "z", "--blood-build", "b", "--zig-build", "z"]
            argv += ["--revision", "r", "--rounds", "30", "--batch", "2", "--json", str(path)]
            with (
                mock.patch.object(sys, "argv", argv),
                mock.patch.object(bench.engines, "Blood"),
                mock.patch.object(bench.engines, "Zig", return_value=zig),
                mock.patch.object(bench.engines, "artifact", return_value={}),
                mock.patch.object(bench, "measure") as measure,
                self.assertRaisesRegex(SystemExit, "JIT"),
            ):
                bench.main()
            measure.assert_not_called()
            self.assertFalse(path.exists())

    def test_every_jump_lands_on_a_jumpdest(self):
        for name, (code, _) in bench.workloads().items():
            pc, starts, targets, last = 0, set(), set(), None
            while pc < len(code):
                op = code[pc]
                size = op - 0x5F if 0x60 <= op <= 0x7F else 0
                if op == 0x5B:
                    starts.add(pc)
                if op in (0x56, 0x57):
                    targets.add(last)
                last = int.from_bytes(code[pc + 1 : pc + 1 + size], "big") if size else None
                pc += 1 + size
            self.assertLessEqual(targets, starts, name)


if __name__ == "__main__":
    unittest.main()
