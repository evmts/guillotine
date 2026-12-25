from dataclasses import replace
import unittest

from audit import Case, Receipt, index, reduce_json, scan


class ReceiptTests(unittest.TestCase):
    def setUp(self):
        self.case = Case("a" * 40, "src/Cargo.toml#demo", "wasm32-demo",
                         "release-portable", "suite-v1")

    def check(self, rows, expected):
        self.assertEqual(scan([self.case], rows), [expected])
        self.assertEqual(index([self.case], iter(rows)), [expected])

    def test_missing_and_build_only(self):
        self.check([], "UNRECORDED")
        self.check([Receipt(self.case, "pass", "unrecorded")], "BUILT_ONLY")

    def test_fixture_verdicts(self):
        self.check([Receipt(self.case, "pass", "pass")], "FIXTURE_PASS_REPORTED")
        self.check([Receipt(self.case, "pass", "fail")], "FIXTURE_FAILED_REPORTED")
        self.check([Receipt(self.case, "fail", "unrecorded")], "BUILD_FAILED_REPORTED")

    def test_every_identity_field_is_required(self):
        for field, value in (
            ("revision", "b" * 40), ("entrypoint", "src/Cargo.toml#parent"),
            ("target", "native-demo"), ("config", "release-default"),
            ("fixture_set", "suite-v2"),
        ):
            with self.subTest(field=field):
                self.check([Receipt(replace(self.case, **{field: value}), "pass", "pass")],
                           "UNRECORDED")

    def test_conflicts_and_duplicates(self):
        r = Receipt(self.case, "pass", "pass")
        s = Receipt(self.case, "pass", "fail")
        self.check([r, r], "FIXTURE_PASS_REPORTED")
        self.check([r, s], "CONFLICT")
        self.check([s, r], "CONFLICT")

    def test_partial_reports_cannot_be_stitched_into_pass(self):
        with self.assertRaises(ValueError):
            Receipt(self.case, "unrecorded", "pass")
        with self.assertRaises(ValueError):
            Receipt(self.case, "fail", "pass")

    def test_disallow_floating_revision(self):
        with self.assertRaises(ValueError):
            replace(self.case, revision="main")

    def test_json_preserves_requested_order(self):
        other = replace(self.case, target="native-demo")
        row = {"case": vars(self.case), "build": "pass", "fixtures": "pass"}
        self.assertEqual(
            reduce_json({"cases": [vars(other), vars(self.case), vars(other)],
                         "receipts": [row]}),
            ["UNRECORDED", "FIXTURE_PASS_REPORTED", "UNRECORDED"],
        )


if __name__ == "__main__":
    unittest.main()
