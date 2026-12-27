"""Top-level message context, chain information and value transfers."""

import json
import random
import unittest

from native import CALLER, GAS, TARGET, buffer, call, cli, library, machine
from test_state import observe, required, word
from transactions import FIXTURE, MASK, check, memory_cost, push

SEED = 0x1E65AC31
U64 = (1 << 64) - 1


def inspect_context(fields):
    code = bytearray()
    output = bytearray()
    cost = 0
    for op, value, gas in fields:
        code.extend(op + push(len(output)) + b"\x52")
        output.extend(value.to_bytes(32, "big"))
        cost += gas + 6
    code.extend(push(len(output)) + push(0) + b"\xf3")
    return bytes(code), bytes(output), cost + 6 + memory_cost(len(output))


def context(block, caller, recipient, value, price):
    caller_word, target_word = (int.from_bytes(address, "big") for address in (caller, recipient))
    coinbase = int.from_bytes(bytes(block.coinbase), "big")
    return [
        (b"\x30", target_word, 2), (b"\x32", caller_word, 2), (b"\x33", caller_word, 2),
        (b"\x34", value, 2), (b"\x3a", price, 2), (b"\x41", coinbase, 2),
        (b"\x42", block.timestamp, 2), (b"\x43", block.number, 2),
        (b"\x44", int.from_bytes(bytes(block.prev_randao), "big"), 2),
        (b"\x45", block.gas_limit, 2), (b"\x46", block.chain_id, 2),
        (b"\x47", value, 5), (b"\x48", block.base_fee, 2),
        # The recipient and coinbase should already be warm on Cancun.
        (push(target_word) + b"\x31", value, 103), (push(coinbase) + b"\x31", 0, 103),
    ]


class Context(unittest.TestCase):
    def test_generated_chain_and_call_context(self):
        rng = random.Random(SEED)
        edges = [1, 65535, 65536, 2**32, 2**63, U64]
        for i in range(128):
            chain = edges[i] if i < len(edges) else rng.getrandbits(64)
            block = cli.BlockInfoFFI(number=rng.getrandbits(48), timestamp=rng.getrandbits(36),
                                     chain_id=chain, difficulty=7, prev_randao=word(rng.getrandbits(256)),
                                     gas_limit=GAS, coinbase=buffer(rng.randbytes(20)))
            value = rng.getrandbits(64)
            code, output, gas = inspect_context(context(block, bytes(CALLER), bytes(TARGET), value, 0))
            with self.subTest(seed=SEED, index=i, chain=chain), machine(code, block=block) as handle:
                required(library().guillotine_set_balance(handle, CALLER, word(U64)))
                self.assertEqual(call(handle, value=value), (True, 21_000 + gas, output))
                self.assertEqual(observe(handle, 0), (0, U64 - value, value, 1))

    def test_cli_context(self):
        tx = json.loads(FIXTURE.read_text())
        fields = tx["block"]
        block = cli.BlockInfoFFI(number=int(fields["number"], 16), timestamp=int(fields["timestamp"], 16),
                                 chain_id=int(fields["chain_id"], 16), coinbase=cli.to_fixed(20, fields["coinbase"]),
                                 gas_limit=int(fields["gas_limit"], 16), base_fee=int(fields["basefee"], 16),
                                 prev_randao=cli.to_fixed(32, fields["prevrandao"]))
        caller = cli.to_bytes(tx["tx"]["caller"])
        target = cli.to_bytes(tx["tx"]["to"])
        for value in (0, 1025):
            with self.subTest(value=value):
                price = int(tx["tx"]["gas_price"], 16)
                data = inspect_context(context(block, caller, target, value, price))
                check(self, *data, value=value, repeats=3)

    def test_self_transfer_keeps_balance(self):
        rng = random.Random(0x33CD1BDA)
        for balance in [0, 1, U64, MASK] + [rng.getrandbits(256) for _ in range(64)]:
            with self.subTest(balance=balance), machine(b"\x00") as handle:
                required(library().guillotine_set_balance(handle, CALLER, word(balance)))
                for nonce, value in enumerate((0, balance // 2, balance), 1):
                    self.assertEqual(call(handle, value=value, target=CALLER), (True, 21_000, b""))
                    self.assertEqual(observe(handle, 0), (0, balance, 0, nonce))


if __name__ == "__main__":
    unittest.main()
