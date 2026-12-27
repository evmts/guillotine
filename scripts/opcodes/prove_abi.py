"""Compare LP64 Zig extern and Rust repr(C) field layouts with Python ctypes."""

import ctypes as c
import re

from native import Call, cli
from prove_words import prove, source
from test_access import Destruction, StorageAccess
from test_receipts import Log
from transactions import RUNNER


def layout(fields):
    offset = 0
    alignment = 1
    slots = {}
    for name, raw in fields:
        kind = raw.strip()
        array = re.fullmatch(r"\[(\d+)\]u8|\[u8; (\d+)\]", kind)
        if array:
            width, align = int(array[1] or array[2]), 1
        elif kind in ("u8", "bool"):
            width = align = 1
        elif kind in ("usize", "u64") or kind.startswith(("[*", "?[*", "*const ")):
            width = align = 8
        else:
            raise ValueError((name, kind))
        alignment = max(alignment, align)
        offset = (offset+align-1)//align*align
        slots[name] = (offset, width)
        offset += width
    return slots, (offset+alignment-1)//alignment*alignment


def struct(text, pattern):
    body = text.split(pattern + " {", 1)[1].split("\n}", 1)[0]
    return layout(re.findall(r"^\s+(\w+): ([^,\n]+),", body, re.M))


def check(name, py, zig, rust):
    called, size = struct(zig, "pub const " + name + " = extern struct")
    python = {("from" if key == "from_addr" else key): (getattr(py, key).offset, c.sizeof(dtype))
              for key, dtype in py._fields_}
    bindings = {"Python": (python, c.sizeof(py))}
    if name not in ("CallParams", "LogEntry", "StorageAccessRecord", "SelfDestructRecord"):
        bindings["Rust"] = struct(rust, "#[repr(C)]\nstruct " + name)
    for binding, (actual, length) in bindings.items():
        if called.keys() != actual.keys():
            raise ValueError((name, binding, called.keys() ^ actual.keys()))
        # x is an arbitrary offset within any single field. Every byte the
        # callee reads must name the same field byte in the caller's object.
        checks = [f"(= {size} {length})"]
        for key, (start, width) in called.items():
            pos, span = actual[key]
            checks.append(f"""(and (= {width} {span})
                (=> (< x {width}) (and (= (+ x {pos}) (+ x {start}))
                                       (< (+ x {start}) {length}))))""")
        prove(name + " " + binding, "(and " + " ".join(checks) + ")", "(<= 0 x)", integer=True)
    if name == "TxParamsFFI":
        start, width = called["disable_balance_check"]
        prove("old 224-byte TxParamsFFI", f"(< (+ {start} x) 224)",
              f"(and (<= 0 x) (< x {width}))", negative=True, integer=True)


if __name__ == "__main__":
    zig = source("evm_c_api.zig")
    rust = (RUNNER.parents[1] / "guillotine-rs/src/main.rs").read_text()
    for key, record in [("BlockInfoFFI", cli.BlockInfoFFI), ("TxParamsFFI", cli.TxParamsFFI),
                        ("EvmResult", cli.EvmResult), ("CallParams", Call), ("LogEntry", Log),
                        ("StorageAccessRecord", StorageAccess), ("SelfDestructRecord", Destruction)]:
        check(key, record, zig, rust)
