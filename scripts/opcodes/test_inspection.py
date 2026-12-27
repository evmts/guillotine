"""Program position, memory growth, external accounts and calldata boundaries."""

import random
import unittest

from native import GAS, call, execute, library, machine
from test_calls import ADDRESS, CHILD, install
from test_create import RUNTIME
from test_state import required
from transactions import MASK, check, memory_cost, push


def intrinsic(data):
    return 21_000 + sum(16 if byte else 4 for byte in data)


def padded(offset, width):
    return bytes([0x5F+width]) + offset.to_bytes(width, "big")


def inspect(writes, read, index, data, limit):
    memory = bytearray(512)
    code = bytearray()
    end = read+32
    for offset, value, byte, width in writes:
        size = 1 if byte else 32
        memory[offset:offset+size] = value.to_bytes(32, "big")[-size:]
        end = max(end, offset+size)
        code.extend(push(value) + padded(offset, width) + (b"\x53" if byte else b"\x52"))
    code.extend(push(read) + b"\x51\x59")
    pc = len(code)
    code.extend(b"\x58\x5a\x38\x36" + push(index) + b"\x35")
    for slot in reversed(range(7)):
        code.extend(push(512+32*slot) + b"\x52")
    code.extend(push(736) + push(0) + b"\xf3")
    spent_at_gas = 9*len(writes) + 6 + 2*3 + memory_cost(end)
    cost = 9*len(writes) + 6 + 2*5 + 6 + 7*6 + 6 + memory_cost(736)
    result = bytes(memory) + bytes(memory[read:read+32])
    for value in (32*((end+31)//32), pc, limit-intrinsic(data)-spent_at_gas, len(code), len(data)):
        result += value.to_bytes(32, "big")
    return bytes(code), result + data[index:index+32].ljust(32, b"\0"), cost


# Fixed Keccak-256 values computed independently with cast keccak. None
# denotes a missing account, b"" an account with nonce 1 and no code.
CODES = [
    (None, 0),
    (b"", 0xC5D2460186F7233C927E7DB2DCC703C0E500B653CA82273B7BFAD8045D85A470),
    (b"\0", 0xBC36789E7A1E281436464229828F817D6612F7B477D66591FF96A9E064BCC98A),
    (RUNTIME, 0x98E3A357B0A9519E7773D42CF7912A620A18C8F53CD8E1525CE5344917D07E76),
    (bytes(32), 0x290DECD9548B62A8D60345A988386FC84BA6BC95484008F6362F93160EF3E563),
    (bytes(24576), 0x3238FA41F7739BE4A9C92693CEC674D2E38B1E6E7A89B251D3A44CB7A95AA9EB),
]


def external(case, address, start, count, repeat=1):
    contract, digest = case
    code = contract or b""
    # Start with dirty memory to distinguish correct zero padding from
    # merely leaving the out-of-code suffix unchanged.
    parent = push(MASK) + push(0) + b"\x52"
    parent += push(count) + push(start) + push(0 if count else MASK) + push(address) + b"\x3c"
    parent += push(address) + b"\x3b" + push(128) + b"\x52"
    parent += (push(address) + b"\x3f\x50") * (repeat-1)
    parent += push(address) + b"\x3f" + push(160) + b"\x52"
    parent += push(192) + push(0) + b"\xf3"
    expected = bytearray(b"\xff"*32 + bytes(96))
    expected[:count] = code[start:start+count].ljust(count, b"\0")
    expected.extend(len(code).to_bytes(32, "big") + digest.to_bytes(32, "big"))
    cost = 9 + 12 + 2600 + 3*((count+31)//32) + 2*109 + (repeat-1)*105 + 6 + memory_cost(192)
    return parent, bytes(expected), cost


class Inspection(unittest.TestCase):
    def test_generated_memory_views(self):
        rng = random.Random(0x59D02C53)
        for i in range(256):
            data = rng.randbytes(i % 97)
            index = rng.choice([0, 1, max(len(data)-32, 0), max(len(data)-1, 0), len(data), 1<<64, MASK])
            writes = [(rng.randrange(481), rng.getrandbits(256), bool(rng.getrandbits(1)), rng.randint(2, 32))
                      for _ in range(i % 19)]
            read = rng.choice([rng.randrange(481), writes[-1][0] if writes else 0])
            code, output, gas = inspect(writes, read, index, data, GAS)
            with self.subTest(i=i):
                self.assertEqual(execute(code, data), (True, intrinsic(data)+gas, output))

    def test_unrepresentable_memory_offsets(self):
        for offset in (2**32-1, 2**64-1, 2**128, MASK):
            for op in (0x51, 0x52, 0x53):
                code = (b"" if op == 0x51 else push(17)) + push(offset) + bytes([op])
                with self.subTest(offset=offset, op=op):
                    self.assertEqual(execute(code), (False, GAS, b""))

    def test_external_views(self):
        rng = random.Random(0x980272C0)
        for i in range(192):
            case = CODES[i % len(CODES)]
            child = case[0]
            start = rng.choice([0, 1, len(child or b""), 2**64, MASK])
            address = (rng.getrandbits(96) << 160) | ADDRESS
            parent, expected, cost = external(case, address, start, i % 129)
            with self.subTest(i=i), machine(parent) as handle:
                if child is not None:
                    required(library().guillotine_set_nonce(handle, CHILD, 1))
                    if child:
                        install(handle, child)
                self.assertEqual(call(handle), (True, 21_000 + cost, expected))

    def test_cli_external_hash_cost(self):
        for case in CODES:
            child = case[0]
            with self.subTest(size=len(child) if child is not None else None):
                parent, expected, cost = external(case, ADDRESS, 1, 33, repeat=128)
                contracts = [(CHILD, child)] if child is not None else []
                elapsed = check(self, parent, expected, cost, contracts=contracts, repeats=7)
                print("128 EXTCODEHASH", len(child or b""), "bytes", elapsed, "ns per batch")

    def test_cli_memory_views(self):
        data = bytes(range(64))
        writes = [(i%32, MASK-i, bool(i%2), 1+i%32) for i in range(256)]
        for index in (0, 32, 33, 63, 64, MASK):
            with self.subTest(index=index):
                check(self, *inspect(writes, 1, index, data, 0x1000000), data=data, repeats=5)


if __name__ == "__main__":
    unittest.main()
