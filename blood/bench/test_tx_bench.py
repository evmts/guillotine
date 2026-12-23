#!/usr/bin/env python3
"""Checks of the transaction workloads, their pairing and their refusals. No native library is needed.

`interpret` runs each workload on Python integers, so the gas, output and poststate that the
benchmark demands of both engines are themselves checked by code that neither engine shares.
"""
import contextlib
import ctypes
import gc
import io
import json
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

import tx_bench as tb

MASK = (1 << 256) - 1
BINARY = {
    0x01: lambda a, b: (a + b) & MASK,
    0x03: lambda a, b: (a - b) & MASK,
    0x10: lambda a, b: int(a < b),
    0x14: lambda a, b: int(a == b),
    0x16: lambda a, b: a & b,
    0x1C: lambda a, b: b >> a if a < 256 else 0,
}
# Sizes at which each workload is interpreted: small ones, and one past any cold phase.
INTERPRETED = {
    "transfer": (1,), "erc20-transfer": (1,), "storage": (256, 700), "call-tiny": (1, 9), "call-24k": (1, 9),
    "create": (1, 7), "create-10k-slots": (1, 7), "keccak": (1, 6),
}


def interpret(sent):
    """Run a call transaction and return its Outcome. Opcodes the workloads lack raise."""
    tx, word, keccak = sent.tx, tb.ce.word, tb.sc.keccak256
    slots, accounts, logs = dict(sent.slots), dict(sent.accounts), []
    warm, warm_slots = {tx.sender, tx.to, sent.world.coinbase}, set()

    def run(address, caller, code, data):
        """(gas used, output) of one frame."""
        stack, memory, gas, pc = [], bytearray(), 0, 0
        pop = stack.pop

        def touch(at, size):
            old = len(memory) // 32
            new = max(old, (at + size + 31) // 32) if size else old
            memory.extend(bytes(32 * (new - old)))
            return 3 * (new - old) + new * new // 512 - old * old // 512

        def access(key):
            cold = (address, key) not in warm_slots
            warm_slots.add((address, key))
            return cold

        while pc < len(code):
            op, pc = code[pc], pc + 1
            if op == 0x00:
                break
            if op in BINARY:
                gas += 3
                stack.append(BINARY[op](pop(), pop()))
            elif 0x5F <= op <= 0x7F:
                size = op - 0x5F
                gas += 3 if size else 2
                stack.append(int.from_bytes(code[pc : pc + size], "big"))
                pc += size
            elif 0x80 <= op <= 0x8F:
                gas += 3
                stack.append(stack[0x7F - op])
            elif 0x90 <= op <= 0x9F:
                gas += 3
                other = 0x8E - op
                stack[-1], stack[other] = stack[other], stack[-1]
            elif op == 0x20:
                at, size = pop(), pop()
                gas += 30 + 6 * ((size + 31) // 32) + touch(at, size)
                stack.append(int.from_bytes(keccak(bytes(memory[at : at + size])), "big"))
            elif op == 0x33:
                gas += 2
                stack.append(int.from_bytes(caller, "big"))
            elif op == 0x35:
                gas += 3
                at = pop()
                stack.append(int.from_bytes(data[at : at + 32].ljust(32, b"\0"), "big"))
            elif op == 0x50:
                gas += 2
                pop()
            elif op == 0x52:
                at, value = pop(), pop()
                gas += 3 + touch(at, 32)
                memory[at : at + 32] = word(value)
            elif op == 0x54:
                key = pop()
                gas += 2_100 if access(key) else 100
                stack.append(slots.get((address, key), 0))
            elif op == 0x55:
                key, value = pop(), pop()
                before, now = (s.get((address, key), 0) for s in (sent.slots, slots))
                price, refund = tb.sc.sstore_price(before, now, value, access(key))
                if refund:
                    raise ValueError("a refund is not modelled")
                gas += price
                slots[address, key] = value
            elif op in (0x56, 0x57):
                target = pop()
                gas += 8 if op == 0x56 else 10
                if op == 0x56 or pop():
                    if code[target] != 0x5B:
                        raise ValueError(f"jump to {target}, which is not a JUMPDEST")
                    pc = target
            elif op == 0x5A:
                gas += 2
                stack.append(MASK)  # only ever a gas limit, which forwards all it may
            elif op == 0x5B:
                gas += 1
            elif 0xA0 <= op <= 0xA4:
                at, size = pop(), pop()
                topics = tuple(word(pop()) for _ in range(op - 0xA0))
                gas += 375 * (1 + len(topics)) + 8 * size + touch(at, size)
                logs.append(tb.ce.Log(address, topics, bytes(memory[at : at + size])))
            elif op == 0xF0:
                if (pop(), pop(), pop()) != (0, 0, 0):
                    raise ValueError("only an empty creation is modelled")
                creator = accounts[address]
                made = tb.cc.create_address(address, creator.nonce)
                if made in accounts or any(at[0] == made for at in slots):
                    raise ValueError("a creation collides")
                accounts[address] = creator._replace(nonce=creator.nonce + 1)
                accounts[made] = tb.Account(0, 1, b"")
                gas += 32_000
                stack.append(int.from_bytes(made, "big"))
            elif op == 0xF1:
                pop()
                to = pop().to_bytes(20, "big")
                if any(pop() for _ in range(5)):
                    raise ValueError("only a call without value or memory is modelled")
                gas += 100 if to in warm else 2_600
                warm.add(to)
                gas += run(to, address, accounts[to].code, b"")[0]
                stack.append(1)
            elif op == 0xF3:
                at, size = pop(), pop()
                gas += touch(at, size)
                return gas, bytes(memory[at : at + size])
            else:
                raise ValueError(f"opcode {op:#04x} is not in this interpreter")
        return gas, b""

    def pay(address, amount, nonce=0):
        old = accounts.get(address, tb.Account(0, 0, b""))
        accounts[address] = old._replace(balance=old.balance + amount, nonce=old.nonce + nonce)

    pay(tx.sender, -tx.value, 1)
    pay(tx.to, tx.value)
    gas, out = run(tx.to, tx.sender, accounts[tx.to].code, tx.data)
    tokens = sum(4 if b else 1 for b in tx.data)
    used = max(21_000 + 4 * tokens + gas, 21_000 + 10 * tokens)
    price = min(tx.max_fee, sent.world.base_fee + tx.max_priority)
    pay(tx.sender, -used * price)
    pay(sent.world.coinbase, used * (price - sent.world.base_fee))
    return tb.te.Outcome(
        0, used, tx.gas_limit - used, 0, out, tuple(logs), tb.ke.nonzero(slots), tb.ke.nonempty(accounts), None)


def fake(name, result=None, cost=lambda gas: gas, calls=1):
    """An engine that returns `result(want, run number)` and claims to take `cost(gas)` ns."""
    clock, log = tb.Clock(None), []

    def execute(sent, want):
        log.append(want.used)
        clock.ns.extend([cost(want.used)] * calls)
        return result(want, len(log)) if result else want

    engine = tb.Engine(name, clock, execute, lambda want: want)
    engine.log = log
    return engine


def sized(n):
    """A transaction said to use `n` gas."""
    sent, want = tb.transfer(1)
    return sent, want._replace(used=n)


def options(**changes):
    return types.SimpleNamespace(**{"rounds": 8, "warmup": 1, "budget": 1e9, **changes})


class Workloads(unittest.TestCase):
    def test_every_workload_is_interpreted(self):
        self.assertEqual(set(INTERPRETED), set(tb.WORKLOADS))

    def test_expected_results_match_the_interpreter(self):
        for name, sizes in INTERPRETED.items():
            for n in sizes:
                with self.subTest(name, n=n):
                    sent, want = tb.WORKLOADS[name].make(n)
                    tb.verify(name, "the interpreter", interpret(sent), want)

    def test_hand_computed_gas(self):
        # 21,000 + 584 calldata + 12,002 to run.
        self.assertEqual(tb.erc20(1)[1].used, 33_586)
        self.assertEqual(tb.transfer(1)[1].used, 21_000)
        self.assertEqual(tb.WORKLOADS["call-24k"].make(10)[1].used, 23_503 + 10 * 143)

    def test_the_engines_can_run_them(self):
        for name, work in tb.WORKLOADS.items():
            for n in work.sizes if name != "keccak" else (1,):
                sent, want = work.make(n)
                self.assertGreater(want.left, 0, name)
                self.assertLessEqual(sent.tx.gas_limit, tb.engines.TX_GAS_CAP, name)
                self.assertLessEqual(len(tb.ke.pack_slots(want.slots)), tb.te.SLOTS_CAP, name)
                self.assertLessEqual(len(tb.ce.pack_accounts(want.accounts)), tb.te.ACCOUNTS_CAP, name)

    def test_both_sizes_differ_only_in_the_loop_count(self):
        for name, work in tb.WORKLOADS.items():
            if len(work.sizes) == 1:
                continue
            self.assertEqual(work.sizes[1], 5 * work.sizes[0], name)
            small, large = (work.make(n)[0] for n in ((1, 5) if name == "keccak" else work.sizes))
            codes = [x.accounts[tb.TARGET].code for x in (small, large)]
            self.assertEqual(codes[0][4:], codes[1][4:], name)
            self.assertEqual(small.slots, large.slots, name)

    def test_the_two_call_loops_differ_only_in_the_callee(self):
        tiny, big = (tb.WORKLOADS[name] for name in ("call-tiny", "call-24k"))
        self.assertEqual(tiny.sizes, big.sizes)
        (a, want_a), (b, want_b) = (work.make(3) for work in (tiny, big))
        self.assertEqual((a.tx, want_a.used), (b.tx, want_b.used))
        self.assertEqual([len(x.accounts[tb.cc.A].code) for x in (a, b)], [1, 24_576])

    def test_the_probe_fills_a_transaction(self):
        want = tb.call_loop(tb.FULL_CALLS, tb.BIG)[1]
        self.assertLessEqual(want.used, 1 << 24)
        self.assertGreater(want.used + tb.CALL_PASS, 1 << 24)


class Verification(unittest.TestCase):
    def setUp(self):
        self.want = tb.erc20(1)[1]

    def test_every_field_is_checked(self):
        want, sender = self.want, tb.ORIGIN
        account = want.accounts[sender]
        wrong = {
            "status": 1, "used": want.used + 1, "left": want.left - 1, "refund": 1, "out": b"", "logs": (),
            "slots": {**want.slots, (tb.TARGET, 1): 1},
            "accounts": {**want.accounts, sender: account._replace(balance=account.balance + 1)},
            "created": tb.TARGET,
        }
        self.assertEqual(set(wrong), set(want._fields))
        for field, value in wrong.items():
            with self.assertRaisesRegex(SystemExit, f"Blood.*{field}"):
                tb.verify("erc20", "Blood", want._replace(**{field: value}), want)

    def test_a_missing_record_is_a_difference(self):
        with self.assertRaisesRegex(SystemExit, "slots"):
            tb.verify("erc20", "Blood", self.want._replace(slots={}), self.want)

    def test_messages_stay_short(self):
        with self.assertRaises(SystemExit) as stop:
            tb.verify("x", "Zig", self.want._replace(out=bytes(1 << 20)), self.want)
        self.assertLess(len(str(stop.exception)), 1_000)

    def test_the_zig_view_holds_the_same_result(self):
        zig = tb.zig_wanted(self.want)
        self.assertEqual((zig.error, zig.success), (None, True))
        for field in ("left", "out", "logs", "created", "slots", "accounts"):
            self.assertEqual(getattr(zig, field), getattr(self.want, field))


class Adapters(unittest.TestCase):
    """`Engine` around objects shaped like the bindings in tx_engines."""

    def test_blood_is_timed_through_its_binding(self):
        sent, want = tb.transfer(1)
        blood, native = types.SimpleNamespace(), mock.Mock(return_value=0)
        blood.exec_tx = native
        # Zero slots and empty accounts that Blood reports are the same as absent ones.
        ran = want._replace(
            slots={(tb.TARGET, 1): 0}, accounts={**want.accounts, tb.cc.ABSENT: tb.Account(0, 0, b"")})

        def execute(given, seed):
            self.assertIs(given, sent)
            blood.exec_tx(1, 2)
            return ran

        blood.execute = execute
        engine = tb.blood_engine("blood", blood)
        self.assertGreaterEqual(engine.run("transfer", sent, want), 0)
        native.assert_called_once_with(1, 2)

    def test_zig_is_timed_through_its_binding(self):
        sent, want = tb.transfer(1)
        native = mock.Mock(return_value=0)
        zig = types.SimpleNamespace(lib=types.SimpleNamespace(guillotine_execute_tx=native))

        def execute(given, reported):
            zig.lib.guillotine_execute_tx(3)
            return tb.zig_wanted(reported)

        zig.execute = execute
        self.assertGreaterEqual(tb.zig_engine(zig).run("transfer", sent, want), 0)
        native.assert_called_once_with(3)

    def test_a_binding_that_bypasses_the_clock_is_refused(self):
        for calls in (0, 2):
            with self.assertRaisesRegex(RuntimeError, "timed"):
                fake("blood", calls=calls).run("x", *sized(5))

    def test_the_same_library_twice_is_refused(self):
        one, other = ctypes.pythonapi.Py_IncRef, ctypes.pythonapi.Py_DecRef
        tb.require_distinct(one, other)
        with self.assertRaisesRegex(SystemExit, "same"):
            tb.require_distinct(one, one)


class Measure(unittest.TestCase):
    work = tb.Work(sized, (100, 500), 2)

    def test_marginal_cost_is_paired_and_divided_by_the_added_gas(self):
        zig, blood = fake("zig", cost=lambda gas: 9_000 + 2 * gas), fake("blood", cost=lambda gas: 10 + 3 * gas)
        got = tb.measure([zig, blood], "fake", self.work, options())
        marginal = got["marginal"]
        self.assertEqual(marginal["gas"], 400)
        self.assertEqual(marginal["engines"]["zig"]["ns_per_gas_p50"], 2)
        self.assertEqual(marginal["engines"]["blood"]["ns_per_gas_ci95"], [3, 3])
        self.assertEqual(marginal["engines"]["blood"]["ns_per_pass_p50"], 3)
        self.assertEqual(marginal["ratios"]["blood/zig"]["p50"], 1.5)
        self.assertEqual(marginal["ratios"]["blood/zig"]["verdict"], "blood costs more")
        self.assertEqual(got["runs"][0]["engines"]["zig"]["ns_per_call_p50"], 9_200)
        self.assertEqual(got["runs"][1]["ratios"]["blood/zig"]["p50"], 1_510 / 10_000)

    def test_one_size_has_no_marginal_cost(self):
        got = tb.measure([fake("zig"), fake("blood")], "fake", tb.Work(sized, (7,), 1), options())
        self.assertIsNone(got["marginal"])
        self.assertEqual(len(got["runs"]), 1)

    def test_a_second_blood_is_compared_in_the_same_rounds(self):
        engines = [fake("zig"), fake("blood"), fake("blood-base", cost=lambda gas: 2 * gas)]
        got = tb.measure(engines, "fake", self.work, options(rounds=6))
        self.assertEqual(set(got["marginal"]["ratios"]), {"blood/zig", "blood-base/zig", "blood/blood-base"})
        self.assertEqual(got["marginal"]["ratios"]["blood/blood-base"]["p50"], 0.5)
        self.assertEqual(got["marginal"]["ratios"]["blood/blood-base"]["verdict"], "blood costs less")

    def test_each_engine_goes_first_at_each_size_order(self):
        order, engines = [], []
        for name in ("zig", "blood", "blood-base"):
            def note(want, call, name=name):
                order.append((name, want.used))
                return want

            engines.append(fake(name, note))
        tb.measure(engines, "fake", tb.Work(sized, (100, 500), 1), options(rounds=6))
        timed = order[6:]  # after one untimed run per engine and size
        firsts = {timed[at] for at in range(0, 36, 6)}
        self.assertEqual(firsts, {(e.name, n) for e in engines for n in (100, 500)})

    def test_the_budget_ends_the_run_after_a_whole_block(self):
        got = tb.measure([fake("zig"), fake("blood")], "fake", self.work, options(rounds=400, budget=0))
        seen = got["instrumentation"]
        self.assertEqual((seen["rounds"], seen["stopped_early"]), (4, True))
        # Two sizes, two engines, two calls a batch, one warmup and four rounds.
        self.assertEqual(seen["calls"], 2 * 2 * 2 * 5)
        self.assertEqual(len(got["runs"][0]["engines"]["zig"]["batch_ns_per_call"]), 4)

    def test_an_unspent_budget_runs_every_round(self):
        got = tb.measure([fake("zig"), fake("blood")], "fake", self.work, options())
        self.assertEqual((got["instrumentation"]["rounds"], got["instrumentation"]["stopped_early"]), (8, False))

    def test_one_wrong_result_in_the_last_round_stops_the_run(self):
        # Warmup and eight rounds of two calls at two sizes: call 36 is the last.
        wrong = lambda want, call: want._replace(left=0) if call == 36 else want
        with self.assertRaisesRegex(SystemExit, "blood.*left"):
            tb.measure([fake("zig"), fake("blood", wrong)], "fake", self.work, options())

    def test_gas_must_grow(self):
        with self.assertRaisesRegex(SystemExit, "gas"):
            tb.measure([fake("zig"), fake("blood")], "fake", tb.Work(lambda n: sized(7), (1, 5), 1), options())


class Ratio(unittest.TestCase):
    def test_verdicts(self):
        for top, bottom, verdict in (
            ([5] * 6, [10] * 6, "a costs less"),
            ([10] * 6, [5] * 6, "a costs more"),
            ([9, 9, 9, 11, 11, 11], [10] * 6, "inconclusive: the interval includes 1"),
            ([5] * 4, [10] * 4, "inconclusive: fewer than 6 rounds"),
            ([5] * 5 + [0], [10] * 6, "inconclusive: a round did not take longer at 5N"),
        ):
            self.assertEqual(tb.ratio("a", top, bottom)["verdict"], verdict)

    def test_growth_lost_in_noise_has_no_ratio(self):
        self.assertIsNone(tb.ratio("a", [1] * 6, [1] * 5 + [-1])["p50"])


class Main(unittest.TestCase):
    def run_main(self, *extra, blood=None, jit=False):
        """(printed text, report or None, error or None)."""
        engines = [fake("zig"), blood or fake("blood", cost=lambda gas: 2 * gas)]
        zig, text, error = mock.Mock(), io.StringIO(), None
        zig.options.return_value = {"enable_jit": jit}
        self.addCleanup(gc.enable)
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "report.json"
            argv = ["tx_bench.py", "--blood-lib", "b", "--zig-lib", "z", "--blood-build", "b", "--zig-build", "z"]
            argv += ["--revision", "r", "--json", str(path), *extra]
            with (
                mock.patch.object(sys, "argv", argv),
                mock.patch.object(tb, "open_engines", return_value=(engines, zig)),
                mock.patch.object(tb.engines, "artifact", return_value={"sha256": "0" * 64}),
                contextlib.redirect_stdout(text),
                contextlib.redirect_stderr(text),
            ):
                try:
                    tb.main()
                except SystemExit as stop:
                    error = str(stop)
            report = json.loads(path.read_text()) if path.exists() else None
        self.engines = engines
        return text.getvalue(), report, error

    def test_the_probe_decides_the_order_of_the_next_work(self):
        for ns, choice in ((1_000_000_001, "P2 before P1"), (1_000_000_000, "P1 before P2")):
            text, report, error = self.run_main("--probe-only", blood=fake("blood", cost=lambda gas: ns))
            self.assertIsNone(error)
            self.assertEqual(report["probe"]["next"], choice)
            self.assertEqual(report["workloads"], {})
            self.assertIn(choice, text)

    def test_the_probe_runs_first_and_once(self):
        self.run_main("--workload", "transfer")
        self.assertEqual(self.engines[1].log[0], tb.call_loop(tb.FULL_CALLS, tb.BIG)[1].used)
        self.assertEqual(set(self.engines[1].log[1:]), {21_000})

    def test_a_report_holds_the_callee_size_ratio(self):
        text, report, error = self.run_main("--workload", "call-tiny", "--workload", "call-24k")
        self.assertIsNone(error)
        self.assertEqual(report["callee_size_ratio"], {"zig": 1, "blood": 1})
        self.assertIn("| call-24k |", text)
        self.assertIn("Limitations:", text)

    def test_a_wrong_result_leaves_no_report(self):
        for extra in (("--probe-only",), ("--workload", "transfer")):
            wrong = fake("blood", lambda want, call: want._replace(out=b"?"))
            _, report, error = self.run_main(*extra, blood=wrong)
            self.assertIn("out", error)
            self.assertIsNone(report)

    def test_a_jit_handle_is_refused_before_timing(self):
        _, report, error = self.run_main(jit=True)
        self.assertRegex(error, "JIT")
        self.assertIsNone(report)
        self.assertEqual(self.engines[1].log, [])

    def test_unbounded_or_unbalanced_runs_are_refused(self):
        for extra in (("--rounds", "6"), ("--rounds", "1004"), ("--warmup", "0"), ("--budget", "-1"),
                      ("--probe-rounds", "0"), ("--blood-base-lib", "x")):
            _, report, error = self.run_main(*extra)
            self.assertEqual(error, "2", extra)
            self.assertIsNone(report)

    def test_every_harness_file_is_hashed(self):
        names = {path.name for path in tb.HARNESS}
        self.assertLessEqual({"tx_bench.py", "scaling.py", "bench.py", "tx_engines.py", "call_engines.py",
                              "ctx_engines.py", "storage_engines.py", "engines.py", "call_cases.py"}, names)
        self.assertTrue(all(path.is_file() for path in tb.HARNESS))


if __name__ == "__main__":
    unittest.main()
