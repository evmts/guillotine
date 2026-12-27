"""Read EIP-4788 and EIP-2935 deployment bytecode at ring boundaries."""

import random
import unittest

from native import TARGET, call, cli, library, machine
from test_state import required, word
from transactions import MASK, check

WINDOW = 8191
HEIGHT = 0x1400000
# Canonical deployment bytecode from the EEST fixtures. The proof checks
# these bytes against the corresponding constants in the native helpers.
BEACON = bytes.fromhex(
    "3373fffffffffffffffffffffffffffffffffffffffe14604d57602036146024575f5ffd5b5f358015604957"
    "62001fff810690815414603c575f5ffd5b62001fff01545f5260205ff35b5f5ffd5b62001fff42064281555f359062001fff015500")
HISTORY = bytes.fromhex(
    "3373fffffffffffffffffffffffffffffffffffffffe14604657602036036042575f35600143038111604257"
    "611fff81430311604257611fff9006545f5260205ff35b5f5ffd5b5f35611fff60014303065500")


def encode(n):
    return n.to_bytes(32, "big")


def vectors(number, timestamp, payload):
    index = timestamp % WINDOW
    slots = [(index, timestamp), (index + WINDOW, payload)]
    yield BEACON, slots, encode(timestamp), encode(payload), 4320
    yield BEACON, slots, encode(timestamp - WINDOW), None, 2204
    yield BEACON, slots, encode(0), None, 72
    yield BEACON, slots, encode(timestamp)[1:], None, 46
    for age in (1, WINDOW, WINDOW+1, 0):
        n = number - age
        slots = [(n % WINDOW, payload)]
        result = encode(payload) if 1 <= age <= WINDOW else None
        yield HISTORY, slots, encode(n), result, 2225 if result else (79 if age == 0 else 106)
    yield HISTORY, [], encode(MASK), None, 79
    yield HISTORY, [], encode(number) + b"\0", None, 47


class BlockPrologue(unittest.TestCase):
    def test_generated_ring_reads(self):
        rng = random.Random(0x47882935)
        for i in range(48):
            number = rng.randrange(WINDOW+1, 1 << 50)
            timestamp = rng.randrange(WINDOW+1, 1 << 50)
            block = cli.BlockInfoFFI(number=number, timestamp=timestamp, chain_id=1, gas_limit=10_000_000)
            for case, (code, slots, data, expected, gas) in enumerate(vectors(number, timestamp, rng.getrandbits(256))):
                with self.subTest(i=i, case=case), machine(code, block=block) as handle:
                    for slot, value in slots:
                        required(library().guillotine_set_storage(handle, TARGET, word(slot), word(value)))
                    intrinsic = 21_000 + sum(16 if b else 4 for b in data)
                    self.assertEqual(call(handle, data), (expected is not None, intrinsic + gas, expected or b""))

    def test_cli_ring_boundaries(self):
        for case, (code, slots, data, expected, gas) in enumerate(vectors(HEIGHT, WINDOW*3, MASK)):
            # Osaka applies the EIP-7623 floor on short reverting paths.
            fork = "CANCUN" if code == BEACON else "OSAKA"
            if fork == "OSAKA":
                gas = max(gas, 6*sum(4 if b else 1 for b in data))
            elapsed = check(self, code, expected or b"", gas, data=data, storage=slots,
                            success=expected is not None, fork=fork, repeats=5)
            print(f"ring_read case={case} fork={fork} ns_per_tx={elapsed}")


if __name__ == "__main__":
    unittest.main()
