"""Reused dispatch entries and concurrent callers of the C SDK."""

from concurrent.futures import ThreadPoolExecutor
import random
import subprocess
import sys
import threading
import unittest

from native import Address, TARGET, buffer, call, library, machine
from test_state import observe, required, word
from transactions import check, memory_cost, push


def constant(value):
    return push(value) + bytes.fromhex("60005260206000f3")


def schedule(size, seed):
    # Keep the parent active through many child executions. Reuse the
    # same output windows, in a different order each pass. Every child
    # has identical length and contributes a distinct complete word.
    rng = random.Random(seed)
    addresses = [0x44440000 + i for i in range(size)]
    values = [rng.getrandbits(255) | (1 << 255) for _ in addresses]
    children = [(a.to_bytes(20, "big"), constant(v)) for a, v in zip(addresses, values)]
    code = bytearray()
    output = bytearray(32*size)
    cost = 6 + memory_cost(len(output))
    ordering = list(range(size))
    for iteration in range(4):
        rng.shuffle(ordering)
        for i, child in enumerate(ordering):
            args = (32, 32*i, 0, 0, addresses[child], 30_000)
            code.extend(b"".join(map(push, args)) + b"\xfa\x50")
            output[32*i:32*i+32] = bytes(word(values[child]))
            cost += 18 + (2600 if iteration == 0 else 100) + 18 + 2
    code.extend(push(len(output)) + push(0) + b"\xf3")
    return bytes(code), bytes(output), cost, children


def concurrent_calls():
    # Increment slot zero, store its new value and return the increment.
    # 1,2,...,N in some order requires serialized handle access over the
    # entire call, including the write and result copy.
    code = bytes.fromhex("6000546001018060005560005260206000f3")
    workers = 4
    rounds = 64
    with machine(code) as shared:
        ready = threading.Barrier(workers)

        def worker(index):
            results = []
            # The other handles must make progress independently while
            # repeatedly replacing equally sized code at a fixed address.
            rng = random.Random(0x706 + index)
            with machine(b"\x00") as private:
                ready.wait(timeout=30)
                for i in range(rounds):
                    value = rng.getrandbits(255) | (1 << 255)
                    changed = constant(value)
                    required(library().guillotine_set_code(private, TARGET, buffer(changed), len(changed)))
                    if call(private, simulate=True) != (True, 21_018, bytes(word(value))):
                        raise AssertionError((index, i, "stale dispatch"))
                    ok, _, output = call(shared)
                    if not ok or len(output) != 32:
                        raise AssertionError((index, i, "lost result"))
                    results.append(int.from_bytes(output, "big"))
            return results

        with ThreadPoolExecutor(max_workers=workers) as pool:
            totals = sorted(n for values in pool.map(worker, range(workers)) for n in values)
        if totals != list(range(1, workers*rounds+1)):
            raise AssertionError(f"non-serializable results {totals}")
        if observe(shared, 0)[0] != len(totals):
            raise AssertionError("wrong final storage")


class Dispatch(unittest.TestCase):
    def test_concurrent_shared_and_private_handles(self):
        subprocess.run([sys.executable, "-B", __file__, "--concurrent"], timeout=90, check=True)

    def test_generated_code_replacement(self):
        rng = random.Random(0x2EDE1227)
        with machine(constant(1)) as handle:
            for i in range(384):
                width = i % 32 + 1
                value = (1 << (8*width-1)) | rng.getrandbits(8*width-1)
                code = constant(value)
                with self.subTest(i=i, width=width):
                    required(library().guillotine_set_code(handle, TARGET, buffer(code), len(code)))
                    for _ in range(3):
                        self.assertEqual(call(handle, simulate=True), (True, 21_018, bytes(word(value))))

    def test_pinned_parent(self):
        for size in (1, 8, 63, 64, 65, 255, 256, 257, 288):
            program, output, cost, children = schedule(size, 0x9A7447D1 + size)
            with self.subTest(size=size), machine(program) as handle:
                for address, child in children:
                    destination = Address.from_buffer_copy(address)
                    required(library().guillotine_set_code(handle, destination, buffer(child), len(child)))
                for _ in range(3):
                    self.assertEqual(call(handle, simulate=True), (True, 21_000+cost, output))

    def test_cli_schedule_cost(self):
        for size in (1, 64, 256, 288):
            program, output, cost, children = schedule(size, 0x1138255C + size)
            elapsed = check(self, program, output, cost, repeats=3, contracts=children)
            print(f"STATICCALL distinct_children={size} ns_per_tx={elapsed}")


if __name__ == "__main__":
    if sys.argv[1:] == ["--concurrent"]:
        concurrent_calls()
    else:
        unittest.main()
