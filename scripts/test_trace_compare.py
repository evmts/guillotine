"""Regression and differential tests for scripts/trace-compare.py."""

import copy
import itertools
import json
import os
import random
import runpy
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).with_name("trace-compare.py")
ADDRESS = "0x" + "ab" * 20


def sample():
    return dict(
        tracer="struct", truncated=False, total_steps=2, chain="ethereum", hardfork="OSAKA",
        success=True, reverted=False, gas_used=21003, gas_left=978997, output="0x", logs=[],
        struct_logs=[
            dict(pc=0, op="PUSH1", depth=1, gas=979000, gas_cost=3, stack=[]),
            dict(pc=2, op="STOP", depth=1, gas=978997, gas_cost=0, stack=["0x1"]),
        ],
    )


class TraceCompareTests(unittest.TestCase):
    def run_cli(self, *documents, code=1, text=False, limit=None):
        with tempfile.TemporaryDirectory() as directory:
            args = [sys.executable, str(SCRIPT)]
            if not text:
                args.append("--json")
            if limit is not None:
                args.extend(["--max-bytes", str(limit)])
            for index, document in enumerate(documents):
                path = Path(directory) / f"{index}.json"
                path.write_text(document if isinstance(document, str) else json.dumps(document))
                if index == 2:
                    args.append("--state")
                args.append(str(path))
            result = subprocess.run(args, capture_output=True, text=True)
        self.assertEqual(result.returncode, code, result.stderr + result.stdout)
        if code == 2:
            self.assertNotIn("Traceback", result.stderr)
            self.assertIn(".json", result.stderr)
            self.assertEqual(result.stdout, "")
            return result.stderr
        return result.stdout if text else json.loads(result.stdout)

    def test_hidden_stack_words_invalidate_either_side(self):
        clipped = dict(sample(), stack_truncated=True)
        clipped["struct_logs"][1]["stack"] = []
        for left, right in [(clipped, clipped), (clipped, sample()), (sample(), clipped)]:
            self.assertIn("--stack-items 1024", self.run_cli(left, right, code=2))
        self.run_cli(sample(), dict(sample(), stack_truncated=0), code=2)
        self.run_cli(sample(), dict(sample(), stack_truncated=False), code=0)

    def test_agreement_scope(self):
        self.assertIn("state not compared", self.run_cli(sample(), sample(), code=0, text=True))
        left = {ADDRESS: {"storage": {"0x1": "0x01"}, "nonce": "0x0"}}
        right = {ADDRESS.upper().replace("0X", "0x"): {"nonce": "0x00", "storage": {"0x01": "0x1"}}}
        self.assertEqual(self.run_cli(sample(), sample(), left, right, code=0)["status"], "match")

    def test_first_instruction_and_independent_outcome(self):
        other = sample()
        other["struct_logs"][0]["op"] = "PUSH2"
        other["struct_logs"][1]["pc"] += 1
        other["logs"] = [{"address": ADDRESS, "topics": ["0x" + "ab" * 32], "data": "0x"}]
        result = self.run_cli(sample(), other)
        self.assertEqual(result["instruction"]["index"], 0)
        self.assertEqual(result["instruction"]["field"], "op")
        self.assertIn("logs", result["outcome"])
        self.assertIn("PUSH2", self.run_cli(sample(), other, text=True))

    def test_end_of_trace_and_outcome_only(self):
        other = sample()
        other["struct_logs"].pop()
        other["total_steps"] = 1
        diff = self.run_cli(sample(), other)["instruction"]
        self.assertEqual((diff["index"], diff["right"]), (1, None))
        result = self.run_cli(sample(), dict(sample(), success=False, reverted=True, output="0x42"))
        self.assertIsNone(result["instruction"])
        self.assertEqual(set(result["outcome"]), {"success", "reverted", "output"})

    def test_storage_is_checked_even_when_steps_gas_and_output_are_equal(self):
        left = {ADDRESS: {"storage": {"0x0": "0x2a"}}}
        right = {ADDRESS: {"storage": {"0x0": "0x2b"}}}
        result = self.run_cli(sample(), sample(), left, right)
        self.assertEqual(result["outcome"], {})
        self.assertIsNone(result["instruction"])
        self.assertEqual(result["state"]["left"], "0x2a")
        text = self.run_cli(sample(), sample(), left, right, text=True)
        for value in [ADDRESS, "storage", "0x0", "0x2a", "0x2b"]:
            self.assertIn(value, text)

    def test_invalid_or_incomplete_input_never_reports_a_match_or_early_difference(self):
        step = sample()["struct_logs"][1]
        for invalid in [
            "{}", "[", '{"success":false,' + json.dumps(sample())[1:], "NaN", "[]" * 2,
            "[" * 2000 + "]" * 2000, " " * (8 * 1024 * 1024 + 1),
            dict(sample(), tracer="call"), dict(sample(), truncated=True),
            dict(sample(), total_steps=3), dict(sample(), total_steps=1, struct_logs=[]),
            dict(sample(), error="host failure"), dict(sample(), halt_reason="none"),
            dict(sample(), success=False, reverted=True, error="host failure"),
            dict(sample(), success=False, error="missing halt reason"),
            dict(sample(), gas_used=True), dict(sample(), gas_left=-1), dict(sample(), gas_used=1.5),
            dict(sample(), reverted=True), dict(sample(), output="0x1"), dict(sample(), logs=[{}]),
            dict(sample(), success=False), dict(sample(), unexpected=0),
            *[dict(sample(), struct_logs=[step, bad]) for bad in [
                {}, dict(step, pc=-1), dict(step, depth=True), dict(step, stack=None),
                dict(step, depth=0), dict(step, depth=1026),
                dict(step, gas_cost=2**64), dict(step, stack=["0x1" + "0" * 64]),
                dict(step, stack=["0x0"] * 1025), dict(step, op="STOP\n"),
            ]],
        ]:
            with self.subTest(invalid=str(invalid)[:60]):
                self.run_cli(sample(), invalid, code=2)

    def test_zero_steps_require_the_complete_envelope(self):
        empty = dict(sample(), total_steps=0, struct_logs=[])
        self.assertEqual(self.run_cli(empty, empty, code=0)["steps"], [0, 0])
        self.assertIn("left=0 right=0", self.run_cli(empty, empty, code=0, text=True))
        self.run_cli(empty, dict(empty, truncated=True), code=2)
        self.run_cli(empty, {k: v for k, v in empty.items() if k != "struct_logs"}, code=2)
        diff = self.run_cli(empty, sample())["instruction"]
        self.assertEqual((diff["index"], diff["left"], diff["field"]), (0, None, "end"))
        self.assertIsNone(self.run_cli(sample(), empty)["instruction"]["right"])
        other = dict(empty, success=False, halt_reason="none", error="invalid transaction")
        self.assertIn("error", self.run_cli(empty, other)["outcome"])

    def test_max_depth_is_number_of_active_frames(self):
        deepest = sample()
        deepest["struct_logs"][1]["depth"] = 1025
        diff = self.run_cli(sample(), deepest)["instruction"]
        self.assertEqual(diff["field"], "depth")

    def test_max_bytes_bounds_each_file(self):
        large = json.dumps(sample()) + " " * (8 * 1024 * 1024)
        self.run_cli(large, sample(), code=2)
        self.run_cli(large, sample(), code=0, limit=len(large))
        self.run_cli(large, sample(), code=2, limit=len(large) - 1)
        state = {ADDRESS: {"code": "0x" + "00" * 500}}
        self.run_cli(sample(), sample(), state, state, code=2, limit=1000)
        for limit in (0, -1, 256 * 1024 * 1024 + 1):
            result = subprocess.run([sys.executable, str(SCRIPT), "--max-bytes", str(limit), "a", "b"],
                                    capture_output=True, text=True)
            self.assertEqual(result.returncode, 2)
            self.assertIn("--max-bytes", result.stderr)

    def test_execution_context_and_account_fields(self):
        other = dict(sample(), hardfork="PRAGUE", gas_used=21004, gas_left=978996)
        self.assertEqual(self.run_cli(sample(), other)["context"]["hardfork"], ["OSAKA", "PRAGUE"])
        for key in ["balance", "nonce", "code"]:
            a, b = ({ADDRESS: {key: value}} for value in ("0x00", "0x01"))
            diff = self.run_cli(sample(), sample(), a, b)
            self.assertEqual(diff["state"]["path"], ADDRESS + "." + key)

    def test_incomplete_state_coverage_is_invalid(self):
        left = {ADDRESS: {"storage": {"0x0": "0x1"}}}
        for bad in [{}, {"0xab": {"balance": "0x1"}}, {ADDRESS: {}},
                    {ADDRESS: {"storage": {"0x1": "0x1"}}},
                    {ADDRESS: {"storage": {"0x0": "0x1", "0x00": "0x1"}}}]:
            self.run_cli(sample(), sample(), left, bad, code=2)

    def test_readable_location_and_unchanged_machine_fields(self):
        other = sample()
        other["struct_logs"][1]["stack"] = ["0x2"]
        text = self.run_cli(sample(), other, text=True)
        for part in ["0.json", "1.json", "struct_logs[1].stack[0]", "previous: PUSH1 pc=0",
                     "stack[0]=0x1", "stack[0]=0x2", "outcome matches (success, 21003 gas used)"]:
            self.assertIn(part, text)
        frame = {k: v for k, v in other["struct_logs"][1].items() if k != "stack"}
        self.assertEqual(self.run_cli(sample(), other), {
            "status": "different", "context": {}, "outcome": {}, "steps": [2, 2],
            "state": None, "state_compared": False,
            "instruction": {"index": 1, "left": frame, "right": frame,
                            "field": "stack[0]", "values": ["0x1", "0x2"]},
        })
        other["struct_logs"][0]["pc"] = 1
        first = self.run_cli(sample(), other, text=True)
        self.assertIn("struct_logs[0].pc", first)
        self.assertNotIn("previous:", first)
        ended = dict(sample(), total_steps=1, struct_logs=sample()["struct_logs"][:1])
        text = self.run_cli(sample(), ended, text=True)
        self.assertIn("struct_logs[1]", text)
        self.assertNotIn(".end", text)
        self.assertIn("right: end of trace", text)

    def test_locates_outcome_bytes_and_missing_log_entries(self):
        log = {"address": ADDRESS, "topics": ["0x" + "ab" * 32], "data": "0x0012"}
        left = dict(sample(), logs=[log], output="0x0011")
        for logs, expected in [
            ([], "logs[0]"),
            ([dict(log, topics=[])], "logs[0].topics[0]"),
            ([dict(log, data="0x001a")], "logs[0].data differs at byte 1"),
            ([dict(log, address="0x" + "00" * 20)], "logs[0].address"),
        ]:
            text = self.run_cli(left, dict(sample(), logs=logs, output="0x00"), text=True)
            self.assertIn(expected, text)
            self.assertIn("output differs at byte 1", text)
            self.assertIn("left=0x11 right=absent", text)
            self.assertIn("recorded instructions match", text)
        code = "0x" + "00" * 500
        text = self.run_cli(sample(), sample(), {ADDRESS: {"code": code}},
                            {ADDRESS: {"code": code + "ff"}}, text=True)
        self.assertIn("code differs at byte 500", text)
        self.assertIn("left=absent right=0xff", text)
        self.assertNotIn(code, text)

    def test_each_displayed_byte_offset_matches_decoded_bytes(self):
        report = runpy.run_path(str(SCRIPT))["byte_difference"]
        values = [bytes(v) for n in range(4) for v in itertools.product((0, 1, 16), repeat=n)]
        for a, b in itertools.permutations(values, 2):
            index = next(i for i, (x, y) in enumerate(itertools.zip_longest(a, b)) if x != y)
            x, y = (f"0x{value[index]:02x}" if index < len(value) else "absent" for value in (a, b))
            self.assertEqual(report("output", "0x" + a.hex(), "0x" + b.hex()),
                             f"output differs at byte {index} (left={x} right={y})")

    def test_recovery_messages(self):
        short = dict(sample(), truncated=True, total_steps=300)
        for document, hints in [
            ("bad JSON", ["--json", "line 1"]),
            ({"tracer": "call", "calls": []}, ["--tracer struct"]),
            (short, ["--max-steps 300"]),
            (dict(sample(), truncated=True), ["capture limit"]),
            (dict(sample(), total_steps=10), ["total_steps", "10", "2"]),
        ]:
            message = self.run_cli(sample(), document, code=2)
            for hint in hints:
                self.assertIn(hint, message)
        left = {ADDRESS: {"storage": {"0x0": "0x1"}}}
        right = {ADDRESS: {"balance": "0x0"}}
        message = self.run_cli(sample(), sample(), left, right, code=2)
        self.assertIn("2.json", message)
        self.assertIn(ADDRESS + ".balance", message)
        self.assertIn("missing", message)
        message = self.run_cli(sample(), sample(), code=2, limit=100)
        self.assertIn("--max-bytes", message)
        self.assertIn("raise", message)

    def test_exhaustive_prefix_and_seeded_mutations(self):
        compare = runpy.run_path(str(SCRIPT))["first_instruction"]
        step = sample()["struct_logs"][0]
        def check(left, right):
            expected = next((i for i, (a, b) in enumerate(itertools.zip_longest(left, right)) if a != b), None)
            result = compare(left, right)
            self.assertEqual(result["index"] if result else None, expected)

        words = [dict(step, pc=i) for i in (0, 1)]
        sequences = [seq for size in range(5) for seq in itertools.product(words, repeat=size)]
        for left, right in itertools.product(sequences, repeat=2):
            check(left, right)
        rng = random.Random(4344)
        for _ in range(500):
            left = [dict(step, pc=i, stack=[hex(rng.getrandbits(256))]) for i in range(rng.randrange(1, 40))]
            right = copy.deepcopy(left)
            for _ in range(rng.randrange(6)):
                rng.choice(right).update(rng.choice([{"op": "STOP"}, {"gas": 2}, {"stack": []}, {"depth": 2}]))
            check(left, right)

    @unittest.skipUnless(os.environ.get("GUILLOTINE_BIN"), "set GUILLOTINE_BIN for live traces")
    def test_live_storage_write_and_capture_limit(self):
        def trace(code, limit=256, items=1024):
            return json.loads(subprocess.check_output([
                os.environ["GUILLOTINE_BIN"], "trace", "--tracer", "struct", "--json",
                "--code", code, "--stack-items", str(items), "--max-steps", str(limit),
            ]))
        # Fused SHIFT/SUB must expose every original instruction and pre-stack.
        rng = random.Random(0x51F7)
        for shift in [0, 1, 8, 160, 255, 256, 257, 65535] + [rng.randrange(256) for _ in range(8)]:
            value = rng.getrandbits(256)
            for op, name in [(0x1b, "SHL"), (0x1c, "SHR")]:
                data = trace(f"0x60017f{value:064x}61{shift:04x}{op:02x}0300")
                steps = data["struct_logs"]
                self.assertFalse(data["truncated"])
                self.assertEqual([row["pc"] for row in steps], [0, 2, 35, 38, 39, 40])
                self.assertEqual([row["op"] for row in steps], ["PUSH1", "PUSH32", "PUSH2", name, "SUB", "STOP"])
                self.assertEqual([row["gas_cost"] for row in steps], [3, 3, 3, 3, 3, 0])
                self.assertEqual(data["gas_used"], 21015)
                shifted = (value << shift) % (1 << 256) if op == 0x1b else value >> shift
                self.assertEqual(steps[3]["stack"], [hex(shift), hex(value), "0x1"])
                self.assertEqual(steps[4]["stack"], [hex(shifted), "0x1"])
                self.assertEqual(steps[5]["stack"], [hex((shifted - 1) % (1 << 256))])
        mask = trace("0x602a6001600160a01b031600")["struct_logs"]
        self.assertEqual(mask[-2]["op"], "AND")
        self.assertEqual(mask[-2]["stack"], [hex((1 << 160) - 1), "0x2a"])
        self.assertEqual(mask[-1]["stack"], ["0x2a"])
        a, b = trace("0x602a60005500"), trace("0x602b60005500")
        for items in range(3):
            clipped = trace("0x602a60005500", items=items)
            self.assertFalse(clipped["truncated"])
            self.assertEqual(clipped.get("stack_truncated", False), items < 2)
            self.run_cli(a, clipped, code=2 if items < 2 else 0)
        self.assertEqual(a["gas_used"], b["gas_used"])
        diff = self.run_cli(a, b)
        self.assertEqual(diff["outcome"], {})
        self.assertEqual(diff["instruction"]["index"], 1)
        self.assertEqual(diff["instruction"]["field"], "stack[0]")
        # SSTORE, SLOAD, MSTORE and return slot zero, independent of the tracer stack.
        reads = [trace("0x60" + v + "60005560005460005260206000f3") for v in ("2a", "2b")]
        self.assertEqual(reads[0]["gas_used"], reads[1]["gas_used"])
        observations = [{"0xc0de" + "00" * 18: {"storage": {"0x0": r["output"]}}} for r in reads]
        diff = self.run_cli(*reads, *observations)
        self.assertEqual([diff["state"][side] for side in ("left", "right")], ["0x2a", "0x2b"])
        self.assertIn("output", diff["outcome"])
        self.assertIn("byte 31", self.run_cli(*reads, text=True))
        self.run_cli(a, trace("0x602a60005500", 1), code=2)
        empty = trace("0x01")
        self.assertEqual(empty["total_steps"], 0)
        self.assertEqual(empty["halt_reason"], "stack_underflow")
        self.run_cli(empty, empty, code=0)
        self.assertEqual(self.run_cli(empty, a)["instruction"]["index"], 0)
        refused = json.loads(subprocess.check_output([
            os.environ["GUILLOTINE_BIN"], "trace", "--tracer", "struct", "--json",
            "--code", "0x00", "--gas", "1",
        ]))
        self.assertIn("error", refused)
        self.assertIn("halt_reason", refused)
        self.assertIn("outcome matches (error,", self.run_cli(refused, refused, code=0, text=True))
        for code in ["0x60006000fd", "0xfe", "0x600160006000a100", "0x6001600201"]:
            data = trace(code)
            self.run_cli(data, data, code=0)


if __name__ == "__main__":
    unittest.main()
