"""Historical BLOCKHASH window, transaction blob context and admission."""

import ctypes as c
import random
import unittest

from native import CALLER, Word, call, cli, library, machine
from test_admission import balances, block, submit, transaction
from test_context import U64, inspect_context
from test_state import required, word
from transactions import MASK, check, push


def extension(name, *types):
    func = getattr(library(), "guillotine_set_" + name)
    func.argtypes = [c.c_void_p, *types]
    func.restype = c.c_bool
    return func


def install(handle, name, words):
    setter = extension(name + "_hashes", c.POINTER(Word), c.c_size_t)
    payload = (Word * len(words))(*(word(value) for value in words))
    required(setter(handle, payload, len(words)))
    # The setter must retain its own copy, independent of this buffer.
    c.memset(payload, 0, c.sizeof(payload))
    return setter


def query(op, indices, values, price):
    return [(push(index) + bytes([op]), values.get(index, 0), price + 3) for index in indices]


def ancestor_program(indices, height, hashes):
    entries = {height-i-1: value for i, value in enumerate(hashes) if i < min(height, 256)}
    return inspect_context(query(0x40, indices, entries, 20))


def blob_program(hashes, base):
    indices = [0, 1, 5, 6, 8, 9, 1 << 64, MASK]
    return inspect_context(query(0x49, indices, dict(enumerate(hashes)), 3) + [(b"\x4a", base, 2)])


def execute(handle, program):
    _, output, cost = program
    return call(handle, simulate=True), (True, 21_000+cost, output)


class History(unittest.TestCase):
    def test_cli_no_history(self):
        for fork in ("CANCUN", "OSAKA"):
            check(self, *ancestor_program([0, 0x13fffff, 0x1400000, U64, MASK], 0x1400000, []), fork=fork)
            check(self, *blob_program([], 0), fork=fork)

    def test_empty_history_replacement(self):
        rng = random.Random(0x574)
        indices = [0, 1, 255, 256, 257, 1 << 64, MASK] + [rng.getrandbits(256) for _ in range(32)]
        current = block(0)
        program = ancestor_program(indices, current.number, [])
        with machine(program[0], block=current) as handle:
            replace = extension("block_info", c.POINTER(cli.BlockInfoFFI))
            for height in [0, 256, 257, U64] + [rng.getrandbits(64) for _ in range(64)]:
                current.number = height
                required(replace(handle, c.byref(current)))
                self.assertEqual(*execute(handle, program))

    def test_ancestor_boundaries_and_reset(self):
        rng = random.Random(0x40B10C)
        for i in range(72):
            height = [0, 1, 255, 256, 257, U64][i % 6] if i < 36 else rng.getrandbits(64)
            hashes = [rng.getrandbits(256) for _ in range([0, 1, 17, 255, 256][i % 5])]
            indices = [0, height, height+1, MASK, (1 << 64) + max(0, height-1)]
            indices += [height-age for age in [1, 2, 255, 256, 257, rng.randrange(1, 258)] if height >= age]
            current = block(0)
            current.number = height
            program = ancestor_program(indices, height, hashes)
            with self.subTest(i=i), machine(program[0], block=current) as handle:
                setter = install(handle, "block", hashes)
                self.assertFalse(setter(handle, None, 1))
                self.assertFalse(setter(handle, (Word*257)(), 257))
                self.assertEqual(*execute(handle, program))
                current.number = 400
                required(extension("block_info", c.POINTER(cli.BlockInfoFFI))(handle, c.byref(current)))
                self.assertEqual(*execute(handle, ancestor_program(indices, 400, [])))

    def test_sparse_history_growth(self):
        indices = [499, 498, 437, 245, 244, 243, 500, (1 << 64) + 499]
        current = block(0)
        current.number = 500
        code = ancestor_program(indices, 500, [])[0]
        with machine(code, block=current) as handle:
            hashes = [0]*256
            setter = extension("block_hash", c.c_uint64, c.POINTER(Word))
            for number in [499, 437, 244, 498, 499, 243, 500, 501]:
                value = MASK - number - hashes[499-number] if 244 <= number <= 499 else 1
                allowed = 244 <= number < 500
                self.assertEqual(setter(handle, number, word(value)), allowed)
                if allowed:
                    hashes[499-number] = value
                self.assertEqual(*execute(handle, ancestor_program(indices, 500, hashes)))
            install(handle, "block", [])
            self.assertEqual(*execute(handle, ancestor_program(indices, 500, [])))

    def test_blob_context_and_settlement(self):
        rng = random.Random(0x48447594)
        for i in range(54):
            fork = 16 + i % 3
            count = 1 + (i//3) % (9 if fork == 17 else 6)
            hashes = [(1 << 248) + rng.getrandbits(248) for _ in range(count)]
            base = rng.randint(1, 10000)
            cap = base + rng.randrange(1000)
            program = blob_program(hashes, base)
            code, output, cost = program
            funded = 100_000*10 + count*131_072*cap
            with self.subTest(i=i), machine(code, fork, block(0)) as handle:
                setter = install(handle, "blob", hashes)
                self.assertFalse(setter(handle, None, 1))
                required(extension("blob_base_fee", c.POINTER(Word))(handle, word(base)))
                required(extension("max_fee_per_blob_gas", c.POINTER(Word))(handle, word(cap)))
                required(library().guillotine_set_balance(handle, CALLER, word(funded)))
                self.assertEqual(*execute(handle, program))
                tx = transaction(0, 100_000, 0, 10, 2)
                tx.tx_type = 3
                self.assertEqual(submit(handle, tx), (True, 21_000+cost, output))
                debit = (21_000+cost)*2
                self.assertEqual(balances(handle), (funded-debit-count*131_072*base, 0, 1, debit))
                # A non-blob transaction must not inherit the saved versioned
                # hashes. Its handle's call context is restored afterwards.
                tx = transaction(1, 100_000, 0, 0, 0)
                self.assertEqual(submit(handle, tx), (True, 21_000+cost, blob_program([], base)[1]))
                self.assertEqual(*execute(handle, program))
                required(setter(handle, None, 0))
                self.assertEqual(*execute(handle, blob_program([], base)))

    def test_blob_rejections_are_atomic(self):
        valid = 1 << 248
        for fork, hashes, cap, funds, reason in [
            (15, [valid], 5, MASK, b"InvalidBlobTransaction"),
            (16, [], 5, MASK, b"InvalidBlobTransaction"),
            (16, [valid, 1], 5, MASK, b"InvalidBlobTransaction"),
            (16, [valid]*7, 5, MASK, b"InvalidBlobTransaction"),
            (17, [valid]*10, 5, MASK, b"InvalidBlobTransaction"),
            (18, [valid]*7, 5, MASK, b"InvalidBlobTransaction"),
            (16, [valid], 1, MASK, b"MaxFeePerBlobGasBelowBlobBaseFee"),
            (16, [valid], MASK, MASK, b"InsufficientBalance"),
            (16, [valid], 5, 210_000 + 5*131_072 - 1, b"InsufficientBalance"),
        ]:
            with self.subTest(fork=fork, count=len(hashes), cap=cap), machine(b"", fork, block(0)) as handle:
                install(handle, "blob", hashes)
                required(extension("blob_base_fee", c.POINTER(Word))(handle, word(2)))
                required(extension("max_fee_per_blob_gas", c.POINTER(Word))(handle, word(cap)))
                required(library().guillotine_set_balance(handle, CALLER, word(funds)))
                tx = transaction(0, 21_000, 0, 10, 2)
                tx.tx_type = 3
                self.assertIn(reason, submit(handle, tx))
                self.assertEqual(balances(handle), (funds, 0, 0, 0))


if __name__ == "__main__":
    unittest.main()
