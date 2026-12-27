"""Native receipt ownership, LOG emission, rollback and instruction traces."""

import ctypes as c
import json
import random
import unittest
from contextlib import ExitStack

from native import Address, Buffer, CALLER, GAS, TARGET, Word, Call, buffer, cli, library, machine
from test_calls import CHILD, CALL, STATIC, install, invoke
from test_create import account
from test_state import observe, required, word
from transactions import MASK, check, memory_cost, push


class Log(c.Structure):
    _fields_ = [("address", Address), ("topics", c.POINTER(Word)), ("topics_len", c.c_size_t),
                ("data", Buffer), ("data_len", c.c_size_t)]


def submit(stack, handle, tx=False):
    lib = library()
    if tx:
        params = cli.TxParamsFFI(from_addr=CALLER, to=TARGET, has_to=True, gas_limit=GAS)
        ptr = lib.guillotine_execute_tx(handle, c.byref(params))
    else:
        params = Call(caller=CALLER, to=TARGET, gas=GAS)
        ptr = lib.guillotine_call(handle, c.byref(params))
    if not ptr:
        raise RuntimeError(lib.guillotine_get_last_error())
    stack.callback(lib.guillotine_free_result, ptr)
    return ptr.contents


def events(row):
    logs = c.cast(row.logs, c.POINTER(Log))
    result = []
    for i in range(row.logs_len):
        log = logs[i]
        topics = [int.from_bytes(bytes(log.topics[j]), "big") for j in range(log.topics_len)]
        result.append((bytes(log.address), topics, bytes(log.data[:log.data_len]) if log.data_len else b""))
    return result


def program(entries, revert=False, emitter=TARGET):
    code, memory, expected = bytearray(), bytearray(320), []
    cost, end = 0, 32
    for payload, topics, offset, size in entries:
        code.extend(push(payload) + push(0) + b"\x52")
        memory[:32] = payload.to_bytes(32, "big")
        for topic in reversed(topics):
            code.extend(push(topic))
        code.extend(push(size) + push(offset) + bytes([0xA0 + len(topics)]))
        if size:
            end = max(end, offset + size)
        cost += 9 + 3*(len(topics)+2) + 375*(1+len(topics)) + 8*size
        expected.append((bytes(emitter), topics, bytes(memory[offset:offset+size])))
    code.extend(push(32) + push(0) + (b"\xfd" if revert else b"\xf3"))
    return bytes(code), cost + 6 + memory_cost(end), bytes(memory[:32]), [] if revert else expected


class Receipts(unittest.TestCase):
    def test_log_ownership(self):
        rng = random.Random(0x03BEDD00)
        for i in range(96):
            entries = []
            for k in range(5):
                size = rng.choice([0, 1, 31, 32, 33, 128, 224])
                offset = rng.randrange(64) if size else MASK
                entries.append((rng.getrandbits(256), [rng.getrandbits(256) for _ in range(k)], offset, size))
            with self.subTest(i=i), ExitStack() as owned, machine(b"\x00") as handle:
                rows = []
                for tx, revert in [(False, False), (True, False), (True, True), (False, True)]:
                    rng.shuffle(entries)
                    code, gas, out, logs = program(entries, revert)
                    required(library().guillotine_set_code(handle, TARGET, buffer(code), len(code)))
                    row = submit(owned, handle, tx)
                    rows.append((row, not revert, gas, out, logs))
                # Earlier results must survive later calls, code replacement
                # and frame teardown. Verify every embedded byte before free.
                for row, success, gas, out, logs in rows:
                    self.assertEqual((row.success, GAS-row.gas_left), (success, 21_000+gas))
                    self.assertEqual(bytes(row.output[:row.output_len]), out)
                    self.assertEqual(events(row), logs)

    def test_cli_log_batches(self):
        for size in (0, 32, 224):
            entries = [(i, list(range(i%5)), 0 if size else MASK, size) for i in range(100)]
            for revert in (True, False):
                with self.subTest(size=size, revert=revert):
                    code, gas, out, _ = program(entries, revert)
                    check(self, code, out, gas, success=not revert, repeats=5)

    def test_nested_log_rollback(self):
        for kind in (CALL, STATIC):
            for inner in (False, True):
                for outer in (False, True):
                    entries = [(MASK - 1, [MASK, 2], 0, 32), (42, [], MASK, 0)]
                    child, gas, _, logs = program(entries, inner, CHILD)
                    parent, setup = invoke(kind)
                    prefix = push(17) + push(32) + push(0) + b"\xa1"
                    suffix = push(29) + push(32) + push(0) + b"\xa1"
                    parent = prefix + parent + push(0) + b"\x52" + suffix
                    parent += push(32) + push(0) + (b"\xfd" if outer else b"\xf3")
                    success = kind == CALL and not inner
                    with self.subTest(kind=kind, inner=inner, outer=outer), machine(parent) as handle, ExitStack() as owned:
                        install(handle, child)
                        row = submit(owned, handle, True)
                        cost = 2*1015 + setup + 2600 + (gas if kind == CALL else 80_000) + 15
                        self.assertEqual((row.success, GAS-row.gas_left), (not outer, 21_000 + cost))
                        self.assertEqual(bytes(row.output[:row.output_len]), int(success).to_bytes(32, "big"))
                        expected = [(bytes(TARGET), [17], bytes(32))]
                        if success:
                            expected.extend(logs)
                        expected.append((bytes(TARGET), [29], int(success).to_bytes(32, "big")))
                        self.assertEqual(events(row), [] if outer else expected)
                        check(self, parent, int(success).to_bytes(32, "big"), cost,
                              success=not outer, contracts=[(CHILD, child)])

    def test_handles_and_state_isolation(self):
        rng = random.Random(0xA1FDF331)
        previous = 0
        for trial in range(24):
            key = rng.getrandbits(256)
            code = push(key) + b"\x54" + push(0) + b"\x52" + push(32) + push(0) + b"\xf3"
            with self.subTest(trial=trial), ExitStack() as handles, ExitStack() as owned:
                rows = []
                for _ in range(3):
                    handle = handles.enter_context(machine(code))
                    self.assertGreater(handle, previous)
                    previous = handle
                    self.assertEqual(observe(handle, key), (0, 0, 0, 0))
                    value = rng.getrandbits(256)
                    required(library().guillotine_set_storage(handle, TARGET, word(key), word(value)))
                    row = submit(owned, handle)
                    rows.append((handle, value, row))
                rng.shuffle(rows)
                for handle, value, row in rows:
                    self.assertEqual(observe(handle, key), (value, 0, 0, 1))
                    self.assertEqual((row.success, GAS-row.gas_left), (True, 23_118))
                    self.assertEqual(bytes(row.output[:row.output_len]), bytes(word(value)))

    def test_rejected_calls_leave_handle_usable(self):
        lib = library()
        with machine(b"\x00") as handle, ExitStack() as owned:
            for kind in range(6, 256):
                with self.subTest(kind=kind):
                    params = Call(caller=CALLER, to=TARGET, gas=GAS, call_type=kind)
                    ptr = lib.guillotine_call(handle, c.byref(params))
                    if ptr:
                        owned.callback(lib.guillotine_free_result, ptr)
                    self.assertFalse(ptr)
                    self.assertIn(str(kind).encode(), lib.guillotine_get_last_error())
                    self.assertEqual(observe(handle, 1), (0, 0, 0, 0))
            self.assertTrue(submit(owned, handle).success)
            self.assertEqual(account(handle, CALLER)[0], 1)

    def test_generated_instruction_traces(self):
        rng = random.Random(0x7CEC9954)
        for i in range(96):
            a, b = (rng.getrandbits(rng.randint(1, 256)) for _ in range(2))
            first, second = push(a), push(b)
            code = first + second + b"\x03" + push(0) + b"\x52" + push(32) + push(0) + b"\xf3"
            result = (b-a) & MASK
            steps = [(f"PUSH{len(first)-1}", len(first), [], 3), (f"PUSH{len(second)-1}", len(second), [a], 3),
                     ("SUB", 1, [b, a], 3), ("PUSH1", 2, [result], 3), ("MSTORE", 1, [0, result], 6),
                     ("PUSH1", 2, [], 3), ("PUSH1", 2, [32], 3), ("RETURN", 1, [0, 32], 0)]
            with self.subTest(i=i), machine(code, tracing=True) as handle, ExitStack() as owned:
                row = submit(owned, handle)
                self.assertTrue(row.success)
                self.assertEqual(bytes(row.output[:row.output_len]), result.to_bytes(32, "big"))
                trace = json.loads(c.string_at(row.trace_json, row.trace_json_len))["structLogs"]
                self.assertEqual(len(trace), len(steps))
                pc, gas = 0, GAS-21_000
                for step, (name, length, stack, cost) in zip(trace, steps):
                    self.assertEqual((step["pc"], step["op"], step["depth"]), (pc, name, 1))
                    self.assertEqual([int(v, 16) for v in step["stack"]], stack)
                    self.assertEqual((step["gas"], step["gasCost"]), (gas, cost))
                    pc, gas = pc+length, gas-cost
                self.assertEqual(row.gas_left, gas)


if __name__ == "__main__":
    unittest.main()
