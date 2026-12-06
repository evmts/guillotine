#!/usr/bin/env python3
"""Make a Zig-built ELF acceptable to llvm-bolt.

BOLT treats every symbol whose name contains ".cold" or ".warm" as a fragment
of a split function and aborts with "parent function not found" when no parent
exists. Zig puts comptime configuration into symbol names, for example
`Evm(.{ ... .cold_tier0_osr_gas = 50000 ... }).init`, so thousands of ordinary
functions match.

This tool rewrites `.strtab` in place: it replaces the dot of each ".cold" and
".warm" with "_" unless the match is a real fragment suffix (".cold", ".cold.3"
at the end of the name, as GCC and LLVM emit). The replacement keeps every
string the same length, so no offset, section, or relocation changes.
`.dynsym` names live in `.dynstr` and are not touched.

Usage: bolt-sanitize-symbols.py <elf>...
"""
import re
import struct
import sys

PATTERN = re.compile(rb"\.(cold|warm)(?!(?:\.[0-9]+)?\x00)")
SHT_STRTAB = 3


def sanitize(path):
    with open(path, "r+b") as f:
        data = bytearray(f.read())
        if data[:6] != b"\x7fELF\x02\x01":
            sys.exit(f"{path}: not a little-endian ELF64 file")
        shoff, = struct.unpack_from("<Q", data, 0x28)
        shentsize, shnum, shstrndx = struct.unpack_from("<HHH", data, 0x3A)

        def section(index):
            name, kind, _, _, offset, size = struct.unpack_from("<IIQQQQ", data, shoff + index * shentsize)
            return name, kind, offset, size

        _, _, names_offset, _ = section(shstrndx)
        renamed = 0
        for index in range(shnum):
            name, kind, offset, size = section(index)
            end = data.index(b"\x00", names_offset + name)
            if kind != SHT_STRTAB or bytes(data[names_offset + name:end]) != b".strtab":
                continue
            table = bytes(data[offset:offset + size])
            patched, count = PATTERN.subn(lambda m: b"_" + m.group(1), table)
            data[offset:offset + size] = patched
            renamed += count
        f.seek(0)
        f.write(data)
    print(f"{path}: rewrote {renamed} '.cold'/'.warm' occurrences in .strtab")


if __name__ == "__main__":
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    for elf in sys.argv[1:]:
        sanitize(elf)
