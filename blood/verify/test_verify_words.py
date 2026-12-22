"""Tests for verify_words.py. Run: python3 -m unittest blood/verify/test_verify_words.py

The fixtures copy the shape of the compiler's IR but are handwritten, so they
test the verifier and prove nothing about Blood. `verify_words.py --mutants`
runs the negative tests on the real IR. A missing z3 fails these tests.
"""

import contextlib
import io
import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import verify_words as w  # noqa: E402

SOLVER = w.v.Solver("z3", 60)
SRET = "ptr noalias nonnull sret(%S_w) align 8 dereferenceable(32) %__sret"
INPUT = "ptr noalias nonnull readonly align 8 captures(none) dereferenceable(32)"
HASH = "0123456789abcdef" * 2


def loads(count):
    lines = []
    for arg, name in enumerate("ab"[:count]):
        lines.append(f"%{name}0 = load i64, ptr %arg_{arg}, align 8")
        for limb in (1, 2, 3):
            lines.append(f"%g{name}{limb} = getelementptr inbounds nuw i8, ptr %arg_{arg}, i64 {8 * limb}")
            lines.append(f"%{name}{limb} = load i64, ptr %g{name}{limb}, align 8")
    return lines


def stores():
    lines = ["store i64 %r0, ptr %__sret, align 8"]
    for limb in (1, 2, 3):
        lines.append(f"%o{limb} = getelementptr inbounds nuw i8, ptr %__sret, i64 {8 * limb}")
        lines.append(f"store i64 %r{limb}, ptr %o{limb}, align 8")
    return [*lines, "ret void"]


def carry(kind):
    """The carry chain Blood emits for `carrying_add` and `borrowing_sub`."""

    def call(result, left, right):
        return f"%{result} = call {{ i64, i1 }} @llvm.u{kind}.with.overflow.i64(i64 %{left}, i64 %{right})"

    lines = [call("p0", "a0", "b0"), "%r0 = extractvalue { i64, i1 } %p0, 0", "%c0 = extractvalue { i64, i1 } %p0, 1"]
    for i in (1, 2):
        lines += [
            call(f"p{i}", f"a{i}", f"b{i}"),
            f"%s{i} = extractvalue {{ i64, i1 }} %p{i}, 0",
            f"%x{i} = extractvalue {{ i64, i1 }} %p{i}, 1",
            f"%z{i} = zext i1 %c{i - 1} to i64",
            call(f"q{i}", f"s{i}", f"z{i}"),
            f"%r{i} = extractvalue {{ i64, i1 }} %q{i}, 0",
            f"%y{i} = extractvalue {{ i64, i1 }} %q{i}, 1",
            f"%c{i} = or i1 %x{i}, %y{i}",
        ]
    extend = "zext" if kind == "add" else "sext"
    return [*lines, f"%s3 = {kind} i64 %a3, %b3", f"%z3 = {extend} i1 %c2 to i64", "%r3 = add i64 %s3, %z3"]


def less():
    lines = ["%c0 = icmp ult i64 %a0, %b0"]
    for i in (1, 2, 3):
        lines += [
            f"%x{i} = icmp ult i64 %a{i}, %b{i}",
            f"%e{i} = icmp eq i64 %a{i}, %b{i}",
            f"%y{i} = and i1 %e{i}, %c{i - 1}",
            f"%c{i} = or i1 %x{i}, %y{i}",
        ]
    return [*lines, "ret i1 %c3"]


def limbs(template):
    return [f"%r{i} = " + template.format(i=i) for i in range(4)]


ZERO = ["%t0 = or i64 %a0, %a1", "%t1 = or i64 %t0, %a2", "%t2 = or i64 %t1, %a3", "%z = icmp eq i64 %t2, 0", "ret i1 %z"]
BODIES = {
    "word_add": loads(2) + carry("add") + stores(),
    "word_sub": loads(2) + carry("sub") + stores(),
    "word_lt": loads(2) + less(),
    "word_and": loads(2) + limbs("and i64 %a{i}, %b{i}") + stores(),
    "word_or": loads(2) + limbs("or i64 %a{i}, %b{i}") + stores(),
    "word_xor": loads(2) + limbs("xor i64 %a{i}, %b{i}") + stores(),
    "word_not": loads(1) + limbs("xor i64 %a{i}, -1") + stores(),
    "word_is_zero": loads(1) + ZERO,
    "word_is_negative": [
        "%g = getelementptr inbounds nuw i8, ptr %arg_0, i64 24",
        "%t = load i64, ptr %g, align 8",
        "%n = icmp slt i64 %t, 0",
        "ret i1 %n",
    ],
}


def ir(op, body=None):
    spec = w.SPECS[op]
    params = [SRET] if spec.width == 256 else []
    params += [f"{INPUT} %arg_{i}" for i in range(spec.inputs)]
    kind = "void" if spec.width == 256 else "noundef i1"
    lines = "\n  ".join(body or BODIES[op])
    return (
        "%S_w = type { i64, i64, i64, i64 }\n"
        f'define internal fastcc {kind} @"blood$guillotine_guillotine.{op}${HASH}"({", ".join(params)}) #8 {{\n'
        f"entry_alloca:\n  {lines}\n}}\n"
        'attributes #8 = { inlinehint nounwind "frame-pointer"="non-leaf" }\n'
    )


class WordsTest(unittest.TestCase):
    def check(self, op, text):
        return w.verify(w.load(text), op, SOLVER)

    def edit(self, op, old, new):
        text = ir(op)
        self.assertIn(old, text)
        return text.replace(old, new, 1)

    def refuted(self, op, text, reason="differs"):
        result = self.check(op, text)
        self.assertFalse(result.proved)
        self.assertRegex(" ".join(result.reasons), reason)
        return result

    def rejected(self, op, text, reason):
        with self.assertRaisesRegex(w.v.Reject, reason):
            self.check(op, text)

    def test_specifications_match_python_integers(self):
        top, sign = 2**256 - 1, 2**255
        points = [0, 1, 2**64 - 1, 2**64, 2**128 - 1, 2**192, sign - 1, sign, top - 1, top]
        want = {
            "word_add": lambda a, b: (a + b) & top,
            "word_sub": lambda a, b: (a - b) & top,
            "word_lt": lambda a, b: a < b,
            "word_and": lambda a, b: a & b,
            "word_or": lambda a, b: a | b,
            "word_xor": lambda a, b: a ^ b,
            "word_not": lambda a, b: a ^ top,
            "word_is_zero": lambda a, b: a == 0,
            "word_is_negative": lambda a, b: a >= sign,
        }
        self.assertEqual(want.keys(), w.SPECS.keys())
        for op, spec in w.SPECS.items():
            wrong = [
                f"(let ((a (_ bv{a} 256)) (b (_ bv{b} 256))) "
                f"(not (= {spec.result} (_ bv{int(want[op](a, b))} {spec.width}))))"
                for a in points
                for b in points
            ]
            with self.subTest(op=op):
                self.assertEqual(SOLVER.run(f"(assert {w.v.any_of(wrong)})(check-sat)"), "unsat")

    def test_proves_correct_functions_and_refutes_their_mutants(self):
        for op in w.SPECS:
            with self.subTest(op=op):
                result = self.check(op, ir(op))
                self.assertEqual((result.proved, result.reasons), (True, []))
                counts = w.mutate(w.load(ir(op)), op, SOLVER)
                self.assertGreater(counts["refuted"], 0)
                self.assertEqual(counts["survived"], [])

    def test_the_named_body_is_what_gets_proved(self):
        self.refuted("word_and", ir("word_and", BODIES["word_or"]))
        self.refuted("word_add", ir("word_add", BODIES["word_sub"]))
        # A correct function under another name does not help.
        self.refuted("word_and", ir("word_and", BODIES["word_or"]) + ir("word_or").split("\n", 1)[1])

    def test_operand_order_and_counterexample(self):
        text = ir("word_sub").replace("%arg_0,", "%tmp,").replace("%arg_1,", "%arg_0,").replace("%tmp,", "%arg_1,")
        # Undo the change in the header, which also mentions `%arg_0,`.
        text = text.replace(f"{INPUT} %arg_1, {INPUT} %arg_1)", f"{INPUT} %arg_0, {INPUT} %arg_1)")
        result = self.refuted("word_sub", text)
        a, b = (int(result.counterexample[name], 16) for name in "ab")
        self.assertNotEqual((a - b) % 2**256, (b - a) % 2**256)

    def test_dropped_carry_and_swapped_limbs(self):
        self.refuted("word_add", self.edit("word_add", "zext i1 %c1 to i64", "zext i1 false to i64"))
        self.refuted("word_xor", self.edit("word_xor", "store i64 %r1", "store i64 %r2"))

    def test_poison_is_refuted(self):
        self.refuted("word_add", self.edit("word_add", "%s3 = add i64", "%s3 = add nuw i64"), "poison")
        self.refuted("word_add", self.edit("word_add", "%s3 = add i64", "%s3 = add nsw i64"), "poison")
        self.refuted("word_or", self.edit("word_or", "store i64 %r1", "store i64 undef"), "poison")
        self.refuted("word_lt", self.edit("word_lt", "ret i1 %c3", "ret i1 poison"), "poison")

    def test_memory_errors_are_rejected(self):
        first = "store i64 %r0, ptr %__sret, align 8"
        cases = {
            "outside": ("ptr %arg_0, i64 24", "ptr %arg_0, i64 32"),
            "outside ": ("ptr %arg_0, i64 24", "ptr %arg_0, i64 20"),
            "leaves": ("ptr %arg_0, i64 24", "ptr %arg_0, i64 40"),
            "leaves ": ("ptr %arg_0, i64 24", "ptr %arg_0, i64 -8"),
            "alignment": ("%a0 = load i64, ptr %arg_0, align 8", "%a0 = load i64, ptr %arg_0, align 16"),
            "input a": (first, "store i64 %r0, ptr %arg_0, align 8"),
            "uninitialized": ("%a0 = load i64, ptr %arg_0", "%a0 = load i64, ptr %__sret"),
            "never written": (first + "\n", "\n"),
            "not a tracked pointer": ("%a0 = load i64, ptr %arg_0", "%a0 = load i64, ptr @global"),
        }
        for reason, (old, new) in cases.items():
            with self.subTest(reason=reason, new=new):
                self.rejected("word_and", self.edit("word_and", old, new), reason.strip())

    def test_unsupported_instructions_are_rejected(self):
        for line in (
            "%n = load volatile i64, ptr %arg_0, align 8",
            "%n = load i64, ptr %arg_0, align 8, !range !4",
            "%n = load i32, ptr %arg_0, align 4",
            "%n = load i64, ptr %arg_0",
            "%n = getelementptr i64, ptr %arg_0, i64 1",
            "%n = getelementptr inbounds i8, ptr %arg_0, i64 %a0",
            "%n = alloca i64, align 8",
            "%n = call i64 @unknown(i64 %a0)",
            "%n = phi i64 [ 0, %entry_alloca ]",
            "call void @__blood_trap_bounds_check(ptr null)",
            'call void asm sideeffect "nop", ""()',
            "fence seq_cst",
            "br label %next",
            "next:",
            "unreachable",
            "ret void",
        ):
            with self.subTest(line=line):
                text = self.edit("word_and", "%r0 = and", f"{line}\n  %r0 = and")
                self.rejected("word_and", text, "unsupported")

    def test_names_cannot_be_reused(self):
        for name in ("a0", "ga1", "arg_0"):
            text = self.edit("word_and", "%r0 = and", f"%{name} = add i64 1, 2\n  %r0 = and")
            self.rejected("word_and", text, "assigned twice")

    def test_signatures_are_checked(self):
        cases = [
            ("symbol", "word_and$", "word_andy$"),
            ("noalias", INPUT, INPUT.replace("noalias ", "")),
            ("dereferenceable", INPUT, INPUT.replace("(32)", "(16)")),
            ("parameter", INPUT, INPUT.replace("readonly", "readnone")),
            ("not a 4 x i64", "{ i64, i64, i64, i64 }", "{ i64, i64, i64, i32 }"),
            ("parameters", f", {INPUT} %arg_1)", ")"),
            ("header", "define internal", "define weak"),
            ("return type", "fastcc void", "fastcc i1"),
            ("attribute", "nounwind", "noreturn"),
            ("attribute", "nounwind", "memory(none)"),
            ("attribute", "nounwind", "memory(argmem: read)"),
            ("attribute", "#8 {", "#9 {"),
        ]
        for reason, old, new in cases:
            with self.subTest(reason=reason, new=new):
                self.rejected("word_and", self.edit("word_and", old, new), reason)

    def test_two_candidate_symbols_are_rejected(self):
        second = ir("word_and").split("\n", 1)[1].replace(HASH, HASH[::-1])
        self.rejected("word_and", ir("word_and") + second, "symbol")

    def test_solver_timeouts_do_not_count_as_refuted_mutants(self):
        class Unknown(w.v.Solver):
            def output(self, script):
                return "unknown"

        with self.assertRaisesRegex(w.v.Reject, "no answer"):
            w.mutate(w.load(ir("word_and")), "word_and", Unknown("z3", 1))

    def run_main(self, text):
        with tempfile.TemporaryDirectory() as folder:
            path, report = Path(folder) / "word.ll", Path(folder) / "report.json"
            report.write_text('{"passed": true}')
            if text is not None:
                path.write_text(text)
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                code = w.main([str(path), "--report", str(report)])
            return code, json.loads(report.read_text())

    def test_command_line_fails_closed(self):
        header, _ = ir("word_and").split("\n", 1)
        parts = {op: ir(op).split("\n", 1)[1] for op in w.SPECS}
        code, report = self.run_main("\n".join([header, *parts.values()]))
        self.assertEqual((code, report["passed"]), (0, True))
        self.assertTrue(all(entry["proved"] for entry in report["functions"].values()))

        del parts["word_lt"]
        code, report = self.run_main("\n".join([header, *parts.values()]))
        self.assertEqual((code, report["passed"]), (1, False))
        self.assertIn("symbol", report["functions"]["word_lt"]["error"])

        for text in (None, "", "define void @broken() {\n"):
            code, report = self.run_main(text)
            self.assertEqual((code, report["passed"]), (1, False))


if __name__ == "__main__":
    unittest.main()
