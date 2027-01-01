"""The generator's bytecode is checked against a small interpreter written for this test."""
import pathlib
import random
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import cases  # noqa: E402

MASK = (1 << 256) - 1


def run(code):
    """Executes the few opcodes the generator emits. Returns (output, touched jumps)."""
    stack, memory, pc, jumps = [], 0, 0, 0
    while True:
        op = code[pc]
        pc += 1
        if 0x5F <= op <= 0x7F:
            width = op - 0x5F
            stack.append(int.from_bytes(code[pc:pc + width], "big"))
            pc += width
        elif op == 0x01:
            stack.append((stack.pop() + stack.pop()) & MASK)
        elif op == 0x02:
            stack.append((stack.pop() * stack.pop()) & MASK)
        elif op == 0x03:
            top = stack.pop()
            stack.append((top - stack.pop()) & MASK)
        elif op == 0x18:
            stack.append(stack.pop() ^ stack.pop())
        elif op == 0x50:
            stack.pop()
        elif op == 0x52:
            assert stack.pop() == 0
            memory = stack.pop()
        elif op == 0x57:
            target, taken = stack.pop(), stack.pop()
            jumps += 1
            if taken:
                assert code[target] == 0x5B
                pc = target
        elif op == 0x5B:
            pass
        elif op in (0x80, 0x81):
            stack.append(stack[-1 - (op - 0x80)])
        elif op in (0x90, 0x91):
            depth = op - 0x90 + 2
            stack[-1], stack[-depth] = stack[-depth], stack[-1]
        elif op == 0xF3:
            assert (stack.pop(), stack.pop()) == (0, 32)
            assert not stack, "the program must leave a clean stack"
            return memory, jumps
        else:
            raise AssertionError(f"opcode {op:#x} at {pc - 1}")


def expected(loops):
    acc = 1
    for counter in range(loops, 0, -1):
        acc = ((acc * 31 + counter) & MASK) ^ counter
    return acc


class Generator(unittest.TestCase):
    def test_loop_and_unrolled_programs_compute_the_same_value(self):
        for loops in (1, 2, 24, 300):
            looped, jumps = run(cases.program(loops))
            flat, none = run(cases.program(loops, jumps=False))
            self.assertEqual(looped, expected(loops))
            self.assertEqual(flat, looped)
            self.assertEqual((jumps, none), (loops, 0))

    def test_unrolled_program_has_no_jump_opcode(self):
        code, pc = cases.program(24, jumps=False), 0
        while pc < len(code):
            self.assertNotIn(code[pc], (0x56, 0x57))
            pc += 1 + (code[pc] - 0x5F if 0x60 <= code[pc] <= 0x7F else 0)

    def test_sizes_are_exact_and_tails_are_unreachable(self):
        for item in cases.sweep(random.Random(1)):
            code = bytes.fromhex(item["accounts"][0]["code"][2:])
            if item["name"].startswith(("sweep", "nojump")):
                self.assertEqual(len(code), int(item["name"].rsplit("_", 1)[1]))
            run(code)

    def test_seed_fixes_the_field(self):
        first = list(cases.field(random.Random("field:1"), 6))
        self.assertEqual(first, list(cases.field(random.Random("field:1"), 6)))
        self.assertNotEqual(first, list(cases.field(random.Random("field:2"), 6)))

    def test_plan_calls_every_contract_and_most_only_once(self):
        made = cases.plan(["a", "b", "c"], 120, 40, 1.2, random.Random(1))
        counts = [made["order"].count(index) for index in range(120)]
        self.assertEqual(max(counts), 40)
        self.assertEqual(min(counts), 1)
        self.assertGreater(sum(c == 1 for c in counts), 60)
        self.assertEqual(len(made["contracts"]), 120)

    def test_oversized_program_is_refused(self):
        with self.assertRaises(ValueError):
            cases.build("x", 16, 24, "mixed", random.Random(1))


if __name__ == "__main__":
    unittest.main()
