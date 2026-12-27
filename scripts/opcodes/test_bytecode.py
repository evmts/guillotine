"""Cross-check bytecode inspection, display and dispatch across PC boundaries."""

import ctypes as c
import random
import re
import unittest
from functools import lru_cache

from native import Buffer, GAS, buffer, call, execute, library, machine
from test_inspection import intrinsic, padded
from transactions import MASK, check, push


@lru_cache(maxsize=1)
def inspector():
    lib = library()
    handle = c.c_void_p
    size = c.c_size_t
    for name, result, args in [
        ("evm_bytecode_create", handle, [Buffer, size]),
        ("evm_bytecode_destroy", None, [handle]),
        ("evm_bytecode_get_length", size, [handle]),
        ("evm_bytecode_get_runtime_data", size, [handle, Buffer, size]),
        ("evm_bytecode_get_opcode_at", c.c_uint8, [handle, size]),
        ("evm_bytecode_pretty_print", size, [Buffer, size, Buffer, size]),
        ("evm_dispatch_pretty_print", size, [Buffer, size, Buffer, size]),
    ]:
        fn = getattr(lib, name)
        fn.argtypes, fn.restype = args, result
    return lib


def landing():
    return b"\x5b\x58" + push(0) + b"\x52" + push(32) + push(0) + b"\xf3"


def jumps(positions):
    # The destinations are fixed by construction. Everything in between
    # consists of unreachable PUSHes with fake destinations and STOPs.
    code = bytearray(push(0) + b"\x35\x56")
    fake = []
    for dest in positions:
        while len(code)+1 < dest:
            width = min(32, dest-len(code)-1)
            fake.extend(range(len(code)+1, len(code)+width+1))
            code.extend(bytes([0x5F + width]) + b"\x5b"*width)
        code.extend(bytes(dest-len(code)))
        code.extend(landing())
    return bytes(code), fake


def display(test, printer, code, truncate=True):
    data = buffer(code)
    required = printer(data, len(code), None, 0)
    test.assertGreater(required, 1)
    test.assertLess(required, 1 << 25)
    complete = None
    sizes = [required, 1, 2, 31, required-1, required+1] if truncate else [required]
    for size in sizes:
        out = (c.c_uint8 * (size+1))()
        c.memset(out, 0xA5, size+1)
        written = printer(data, len(code), out, size)
        test.assertEqual(written, min(size, required))
        test.assertEqual(out[written-1], 0)
        test.assertEqual(out[written], 0xA5)
        result = bytes(out[:written-1])
        if complete is None:
            complete = result
        test.assertEqual(result, complete[:written-1])
    return re.sub(r"\x1b\[[\d;]*m", "", complete.decode())


class Bytecode(unittest.TestCase):
    def test_owned_runtime_view(self):
        rng = random.Random(0x7FE23C15)
        lib = inspector()
        for i in range(192):
            size = [1, 31, 32, 33, 255, 256, 257, 4096, 24576][i % 9]
            code = b"\x00" + rng.randbytes(size-1)
            source = buffer(code)
            with self.subTest(i=i, size=size):
                handle = lib.evm_bytecode_create(source, size)
                self.assertTrue(handle)
                try:
                    c.memset(source, 0xA5, size)
                    self.assertEqual(lib.evm_bytecode_get_length(handle), size)
                    for pc in (0, size//2, size-1, size, 2**32, 2**64-1):
                        self.assertEqual(lib.evm_bytecode_get_opcode_at(handle, pc), code[pc] if pc < size else 0xFF)
                    for capacity in (0, size-1, size, size+1):
                        out = (c.c_uint8 * (capacity+1))()
                        c.memset(out, 0xA5, capacity+1)
                        n = lib.evm_bytecode_get_runtime_data(handle, out, capacity)
                        self.assertEqual(n, min(size, capacity))
                        self.assertEqual(bytes(out[:n]), code[:n])
                        self.assertEqual(out[n], 0xA5)
                finally:
                    lib.evm_bytecode_destroy(handle)

    def test_generated_destinations(self):
        rng = random.Random(0x27BB583A)
        for i in range(64):
            positions = sorted(rng.sample(range(32, 4096, 32), k=7))
            code, fake = jumps(positions)
            targets = positions + rng.sample(fake, 7) + [len(code), MASK, (1<<64)+positions[0]]
            rng.shuffle(targets)
            with self.subTest(i=i), machine(code) as handle:
                for address in targets:
                    data = address.to_bytes(32, "big")
                    expected = (False, GAS, b"")
                    if address in positions:
                        expected = (True, intrinsic(data)+32, (address+1).to_bytes(32, "big"))
                    self.assertEqual(call(handle, data), expected)

    def test_static_push_widths(self):
        target = 65
        for width in range(1, 33):
            for address in (target, 42):
                with self.subTest(width=width, address=address):
                    prefix = padded(address, width) + b"\x56"
                    code = prefix.ljust(40, b"\x00") + b"\x61\x5b\x5b"
                    code = code.ljust(target, b"\x00") + landing()
                    expected = (True, 21_029, (target+1).to_bytes(32, "big"))
                    self.assertEqual(execute(code), expected if address == target else (False, GAS, b""))

    def test_disassembly_and_truncation(self):
        lib = inspector()
        for width in (1, 2, 8, 9, 16, 31, 32):
            target = width+3
            code = padded(target, width) + b"\x56\x00" + landing()
            with self.subTest(width=width):
                printed = display(self, lib.evm_bytecode_pretty_print, code)
                self.assertRegex(printed, rf"\|\s*{target}\s*\|.*\|\s*JUMPDEST\s*\|")
                dispatch = display(self, lib.evm_dispatch_pretty_print, code)
                self.assertRegex(dispatch, rf"(?i)0x0*{target:x}:\s*5b\s+JUMPDEST")

    def test_wide_printable_pc(self):
        code = (b"\x7f" + b"\x5b"*32 + b"\x50")*1930
        self.assertGreater(len(code), 65535)
        output = display(self, inspector().evm_bytecode_pretty_print, code + b"\x5b\x00", truncate=False)
        self.assertRegex(output, rf"\|\s*{len(code)}\s*\|.*\|\s*JUMPDEST\s*\|")

    def test_cli_dispatch(self):
        positions = [31, 64, 255, 512, 4096, 24576-len(landing())]
        code, fake = jumps(positions)
        for address in positions:
            with self.subTest(address=address):
                data = address.to_bytes(32, "big")
                check(self, code, (address+1).to_bytes(32, "big"), 32, data=data, repeats=5)
        for address in (fake[0], fake[-1], MASK):
            with self.subTest(address=address):
                data = address.to_bytes(32, "big")
                check(self, code, b"", 0x1000000-intrinsic(data), success=False, data=data)


if __name__ == "__main__":
    unittest.main()
