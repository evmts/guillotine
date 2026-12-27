"""Repeated storage charges and constructor byte placement for recovered tests."""

import re

from prove_paths import required
from prove_words import prove, source


def slots():
    text = source("frame/fork_gas.zig")
    prices = {k: int(v) for k, v in re.findall(r"pub const (\w+): u64 = (\d+);", text)}
    cold, warm = prices["cold_sload_cost"], prices["warm_access_cost"]
    initial = prices["sstore_set_gas"]
    required(text, "if (berlin and is_cold) gas += cold_cost;")
    required(text, "if (current == new) { gas += noop_gas; return .{ .gas = gas, .refund = 0 }; }")
    # x unique untouched slots read twice, then one new slot. The
    # corresponding precharged program pays a warm read on every access.
    prove("two SLOAD passes followed by an untouched slot", f"""
        (= (+ (* {cold+warm} x) {cold})
           (+ (* 100 (+ (* 2 x) 1)) (* 2000 (+ x 1))))""",
          "(<= 1 x 256)", integer=True)
    # x and y name different slots. The middle write is warm and
    # changes a nonzero dirty slot; both reads are warm after the writes.
    domain = f"(and (<= 0 x) (< x {1<<256}) (<= 0 y) (< y {1<<256}) (distinct x y))"
    charge = f"(+ (* 2 {initial}) {cold} {warm} (ite (= x y) 0 {cold}) (* 2 {warm}))"
    prove("cold warm cold writes then two warm reads", f"(= {charge} 44500)", domain, integer=True)
    prove("charging the middle write cold too", f"(= (+ {charge} {cold}) 44500)",
          domain, negative=True, integer=True)


def constructor():
    required(source("instructions/handlers_memory.zig"), "const byte_value = @as(u8, @truncate(value));")
    required(source("memory/memory.zig"), "const bytes = [_]u8{value}; try self.set_data_evm(allocator, offset, &bytes);")
    # The constructor header is twelve bytes. One immediate of width x
    # and nine more bytes form the runtime. For any runtime byte y, the
    # write at position 12+y reaches only the matching copied byte.
    domain = "(and (<= 1 x 32) (<= 0 y) (< y (+ x 9)) (<= 0 z) (< z (+ x 21)))"
    prove("constructor byte stores and CODECOPY ranges", """
        (let ((size (+ x 9)) (offset (+ 12 y)))
          (and (<= 12 offset) (< offset (+ 12 size))
               (= (= z offset) (= (- z 12) y))
               (<= (+ 12 size) (* 32 (div (+ 12 size 31) 32)))))""", domain, integer=True)
    # In the original test 0x52 wrote a whole word, placing the loaded
    # octet at the far end of that word, 31 bytes beyond the intended byte.
    prove("MSTORE substituted for MSTORE8", "(= (+ 12 y 31) (+ 12 y))",
          domain, negative=True, integer=True)


if __name__ == "__main__":
    slots()
    constructor()
