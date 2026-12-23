"""Tests for verify_w2.py. Run: python3 -m unittest blood/verify/test_w2.py

The IR fixtures are handwritten in the shape of normalized Blood output, so they
test the verifier and prove nothing about Blood. A missing z3 fails these tests.
"""

import contextlib
import hashlib
import io
import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import verify_w2 as w  # noqa: E402

SOLVER = w.v.Solver("z3", 60)
HASH = "0123456789abcdef" * 2

PRICE = f"""
define internal fastcc noundef i64 @"blood$guillotine_guillotine.state_sstore_price${HASH}"(i64 noundef %arg_0) #7 align 64 {{
entry_alloca:
  %cold = and i64 %arg_0, 64
  %is_warm = icmp eq i64 %cold, 0
  %access = select i1 %is_warm, i64 0, i64 2100
  %warm = add nuw nsw i64 %access, 100
  %cv = and i64 %arg_0, 16
  %changes = icmp eq i64 %cv, 0
  br i1 %changes, label %bb_2, label %common.ret

common.ret:                                       ; preds = %bb_6, %entry_alloca
  %common.ret.op = phi i64 [ %packed, %bb_6 ], [ %warm, %entry_alloca ]
  ret i64 %common.ret.op

bb_2:                                             ; preds = %entry_alloca
  %oz = and i64 %arg_0, 1
  %held = icmp eq i64 %oz, 0
  %paid = select i1 %held, i64 2900, i64 20000
  %oc = and i64 %arg_0, 8
  %dirty = icmp eq i64 %oc, 0
  br i1 %dirty, label %bb_3, label %bb_4

bb_3:                                             ; preds = %bb_2
  %ov = and i64 %arg_0, 32
  %differs = icmp eq i64 %ov, 0
  %back = add nsw i64 %paid, -100
  %restored = select i1 %differs, i64 0, i64 %back
  br label %bb_5

bb_4:                                             ; preds = %bb_2
  %first = add nuw nsw i64 %access, %paid
  br label %bb_5

bb_5:                                             ; preds = %bb_4, %bb_3
  %gas = phi i64 [ %warm, %bb_3 ], [ %first, %bb_4 ]
  %base = phi i64 [ %restored, %bb_3 ], [ 0, %bb_4 ]
  br i1 %held, label %bb_7, label %bb_6

bb_7:                                             ; preds = %bb_5
  %vz = and i64 %arg_0, 4
  %keeps = icmp eq i64 %vz, 0
  %clear = select i1 %keeps, i64 0, i64 4800
  %more = add nuw nsw i64 %base, %clear
  %cz = and i64 %arg_0, 2
  %live = icmp eq i64 %cz, 0
  %taken = select i1 %live, i64 0, i64 4800
  %back_out = select i1 %dirty, i64 %taken, i64 0
  br label %bb_6

bb_6:                                             ; preds = %bb_7, %bb_5
  %add = phi i64 [ %more, %bb_7 ], [ %base, %bb_5 ]
  %sub = phi i64 [ %back_out, %bb_7 ], [ 0, %bb_5 ]
  %middle = shl nuw nsw i64 %add, 16
  %high = shl nuw nsw i64 %sub, 32
  %low = or disjoint i64 %gas, %middle
  %packed = or disjoint i64 %low, %high
  br label %common.ret
}}
"""

KECCAK = f"""
define internal fastcc noundef i64 @"blood$guillotine_guillotine.vm_keccak_gas${HASH}"(i64 noundef %arg_0) #7 {{
entry_alloca:
  %r_1 = call fastcc i64 @"blood$guillotine_guillotine.word_count${HASH}"(i64 %arg_0)
  %ovp_0 = call {{ i64, i1 }} @llvm.umul.with.overflow.i64(i64 %r_1, i64 6)
  %ovb_0 = extractvalue {{ i64, i1 }} %ovp_0, 1
  br i1 %ovb_0, label %ov_trap_0, label %ov_ok_0, !prof !0

ov_trap_0:                                        ; preds = %entry_alloca
  call void @__blood_trap_integer_overflow(ptr nonnull @.lsite_0) #18
  unreachable

ov_ok_0:                                          ; preds = %entry_alloca
  %r_3 = extractvalue {{ i64, i1 }} %ovp_0, 0
  ret i64 %r_3
}}

define internal fastcc noundef i64 @"blood$guillotine_guillotine.word_count${HASH}"(i64 noundef %arg_0) #7 align 64 {{
entry_alloca:
  %r_2 = and i64 %arg_0, 31
  %r_4 = icmp eq i64 %r_2, 0
  %slot_2.0 = select i1 %r_4, i64 0, i64 1
  %r_10 = lshr i64 %arg_0, 5
  %r_12 = add nuw nsw i64 %r_10, %slot_2.0
  ret i64 %r_12
}}
"""

ATTRIBUTES = """
attributes #7 = { nounwind }
attributes #18 = { cold noreturn nounwind }
!0 = !{!"branch_weights", i32 1, i32 10000}
"""
IR = PRICE + KECCAK + ATTRIBUTES


def status(o, c, v):
    """(gas without the cold surcharge, refund added, refund taken back), by EVMC storage status."""
    if c == v:
        return 100, 0, 0  # Assigned the current value.
    if o == c:
        if o == 0:
            return 20000, 0, 0  # Added.
        return (2900, 4800, 0) if v == 0 else (2900, 0, 0)  # Deleted, or modified.
    if o == 0:
        return (100, 19900, 0) if v == 0 else (100, 0, 0)  # Added then deleted, or changed again.
    if c == 0:
        return (100, 2800, 4800) if v == o else (100, 0, 4800)  # Deleted then restored, or added back.
    if v == 0:
        return 100, 4800, 0  # Modified then deleted.
    return (100, 2800, 0) if v == o else (100, 0, 0)  # Modified then restored, or changed again.


class W2Test(unittest.TestCase):
    def check(self, ir, name):
        return w.verify(w.v.Module(ir), name, SOLVER)

    def refuted(self, name, old, new, reason="differs"):
        self.assertIn(old, IR)
        result = self.check(IR.replace(old, new, 1), name)
        self.assertFalse(result.proved)
        self.assertRegex(" ".join(result.reasons), reason)
        return result

    def test_price_matches_the_status_table_for_real_values(self):
        # Three values and zero reach every pattern of equalities between three words.
        seen = set()
        for o in range(4):
            for c in range(4):
                for v in range(4):
                    for cold in (0, 1):
                        facts = (o == 0, c == 0, v == 0, o == c, c == v, o == v, cold)
                        flags = sum(int(fact) << bit for bit, fact in enumerate(facts))
                        seen.add(flags)
                        gas, add, sub = status(o, c, v)
                        packed = w.price(flags)
                        fields = (packed & 0xFFFF, packed >> 16 & 0xFFFF, packed >> 32)
                        self.assertEqual(fields, (gas + 2100 * cold, add, sub), (o, c, v, cold))
        # All zero; one pair equal, times the zero that can sit in or out of it; none equal.
        self.assertEqual(len(seen), 2 * (2 + 3 * 3 + 4))

    def test_specifications_match_integers(self):
        top = 2**64 - 1
        points = {
            "state_sstore_price": [(flags, w.price(flags)) for flags in range(128)],
            "vm_keccak_gas": [(n, 6 * -(-n // 32)) for n in (0, 1, 31, 32, 33, 136, 2**24 - 1, top - 31, top - 30, top)],
        }
        self.assertEqual(points.keys(), w.SPECS.keys())
        for name, cases in points.items():
            wrong = [
                f"(let ((arg (_ bv{arg} 64))) (not (= {w.SPECS[name].result} (_ bv{want} 64))))" for arg, want in cases
            ]
            with self.subTest(name=name):
                self.assertEqual(SOLVER.run(f"(assert {w.v.any_of(wrong)})(check-sat)"), "unsat")

    def test_every_input_is_covered(self):
        self.assertEqual(w.SPECS["state_sstore_price"].limit, 127)
        self.assertEqual(w.SPECS["vm_keccak_gas"].limit, 2**64 - 1)

    def test_proves_correct_code_and_refutes_every_mutant(self):
        for name in w.SPECS:
            with self.subTest(name=name):
                self.assertEqual(self.check(IR, name).reasons, [])
                killed, survived = w.mutate(IR, name, SOLVER)
                self.assertGreater(killed, 3)
                self.assertEqual(survived, [])

    def test_wrong_prices_are_refuted(self):
        name = "state_sstore_price"
        for old, new in (
            ("i64 0, i64 2100", "i64 0, i64 2600"),
            ("i64 2900, i64 20000", "i64 2900, i64 20001"),
            ("i64 2900, i64 20000", "i64 5000, i64 20000"),
            ("%clear = select i1 %keeps, i64 0, i64 4800", "%clear = select i1 %keeps, i64 0, i64 15000"),
            ("%taken = select i1 %live, i64 0, i64 4800", "%taken = select i1 %live, i64 0, i64 4799"),
            ("i64 %paid, -100", "i64 %paid, 0"),
            ("[ %back_out, %bb_7 ]", "[ 0, %bb_7 ]"),
        ):
            with self.subTest(new=new):
                self.refuted(name, old, new)

    def test_wrong_flags_and_shifts_are_refuted(self):
        name = "state_sstore_price"
        for old, new in (
            ("%cz = and i64 %arg_0, 2", "%cz = and i64 %arg_0, 4"),
            ("%ov = and i64 %arg_0, 32", "%ov = and i64 %arg_0, 16"),
            ("shl nuw nsw i64 %add, 16", "shl nuw nsw i64 %add, 32"),
        ):
            with self.subTest(new=new):
                self.refuted(name, old, new)

    def test_one_wrong_input_is_found(self):
        # 74 is cold | original is current | current zero, which is not a probe.
        old = "  ret i64 %common.ret.op"
        new = (
            "  %odd = icmp eq i64 %arg_0, 74\n  %off = zext i1 %odd to i64\n"
            "  %bad = add i64 %common.ret.op, %off\n  ret i64 %bad"
        )
        self.assertEqual(self.refuted("state_sstore_price", old, new).counterexample, 74)

    def test_wrong_keccak_gas_is_refuted(self):
        self.refuted("vm_keccak_gas", "i64 %r_1, i64 6", "i64 %r_1, i64 3")
        self.refuted("vm_keccak_gas", "%arg_0, 31", "%arg_0, 15")
        self.refuted("vm_keccak_gas", "i64 %r_1, i64 6", "i64 %r_1, i64 99", "unmodelled.*trap")

    def test_production_symbols_must_be_unique_and_internal(self):
        for reason, ir in {
            "2 definitions": IR + PRICE.replace(HASH, HASH[::-1]),
            "0 definitions": KECCAK + ATTRIBUTES,
            "internal fastcc": IR.replace("define internal", "define available_externally"),
        }.items():
            with self.subTest(reason=reason), self.assertRaisesRegex(w.v.Reject, reason):
                self.check(ir, "state_sstore_price")

    def run_main(self, text, pin=None):
        with tempfile.TemporaryDirectory() as folder:
            path, report, pins = (Path(folder) / name for name in ("w2.ll", "report.json", "pins.json"))
            report.write_text('{"passed": true}')
            if text is not None:
                path.write_text(text)
            argv = [str(path), "--report", str(report)]
            if pin is not None:
                pins.write_text(pin)
                argv += ["--pins", str(pins)]
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                code = w.main(argv)
            return code, json.loads(report.read_text())

    def test_command_line_passes_only_on_a_complete_proof(self):
        digest = hashlib.sha256(IR.encode()).hexdigest()
        code, report = self.run_main(IR, json.dumps({"verify_ir": {"ir_sha256": digest}}))
        self.assertEqual((code, report["passed"], report["ir_sha256"]), (0, True, digest))
        self.assertEqual(report["functions"].keys(), w.SPECS.keys())
        self.assertTrue(all(entry["mutants"]["killed"] > 0 for entry in report["functions"].values()))

        for text in (None, "", "define void @broken() {\n", PRICE + ATTRIBUTES, IR.replace("i64 2900", "i64 2901")):
            code, report = self.run_main(text)
            self.assertEqual((code, report["passed"]), (1, False))

    def test_interrupted_proof_cannot_leave_an_old_pass(self):
        from unittest.mock import patch

        with tempfile.TemporaryDirectory() as folder:
            ir, report = (Path(folder) / name for name in ("w2.ll", "report.json"))
            ir.write_text(IR)
            report.write_text('{"passed": true}')
            with patch.object(w.v, "Solver", side_effect=KeyboardInterrupt), self.assertRaises(KeyboardInterrupt):
                w.main([str(ir), "--report", str(report)])
            self.assertFalse(report.exists())

    def test_ir_must_match_the_pins(self):
        for pin in ('{"verify_ir": {"ir_sha256": "00"}}', "{}", "[]", "not json"):
            with self.subTest(pin=pin):
                code, report = self.run_main(IR, pin)
                self.assertEqual((code, report["passed"], report["functions"]), (1, False, {}))


if __name__ == "__main__":
    unittest.main()
