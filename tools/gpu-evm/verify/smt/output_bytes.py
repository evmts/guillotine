"""Check the Metal output writer with Python Z3.

Models modexp_put given n little-endian words and a right shift.
The computation that produced those words is outside this proof.
"""
from z3 import (BitVecs, Concat, Extract, If, LShR, Or, SolverFor, UGT, ULE,
                ULT, ZeroExt, sat, unsat)


def check(name, guard, mismatch, expected=unsat):
    solver = SolverFor("QF_BV")
    solver.set(timeout=20000)
    solver.add(*guard, mismatch)
    result = solver.check()
    if result != expected:
        raise SystemExit(f"{name} expected {expected}, got {result}")
    print(name, result, flush=True)


# Vector and component indices preserve the input word position.
k, n = BitVecs("k n", 32)
live = [ULE(n, 256), ULT(k, n)]
vector = LShR(k, 2)
lane = k & 3
check("vector address", live, Or(UGT(vector, 63), vector * 4 + lane != k))
check("mutant reusing the first vector", live, lane != k, sat)

width, i, shift = BitVecs("width i shift", 32)
valid = [ULE(width, 1024), ULE(i, 255), ULT(i * 4, width), ULE(shift, 31), ULE(n, 256)]
left = width - i * 4
start = If(UGT(left, 4), LShR(left - 4, 2), 0)
bits = shift + If(UGT(left, 4), (left & 3) * 8, 0)
word = start + LShR(bits, 5)
s = bits & 31
check("location of the low bit", valid,
      Or(UGT(word, 255), 32 * word + s != shift + If(UGT(left, 4), left - 4, 0) * 8))

# At most two arbitrary consecutive words intersect any 32-bit window.
# Words above the supplied length are zero.
a, b = BitVecs("a b", 32)
lo = If(ULT(word, n), a, 0)
hi = If(ULT(word + 1, n), b, 0)
window = Concat(hi, lo)
v = LShR(lo, s) | If(s != 0, hi << (32 - s), 0)
v = If(ULT(left, 4), v << (32 - left * 8), v)
wire = Concat(*(Extract(j + 7, j, v) for j in range(0, 32, 8)))
for j in range(4):
    # The j-th byte in memory is byte left-j-1 from the right after shifting.
    offset = shift + (left - j - 1) * 8 - word * 32
    expected = Extract(7, 0, LShR(window, ZeroExt(32, offset)))
    actual = Extract(8 * j + 7, 8 * j, wire)
    check(f"byte {j}", [*valid, UGT(left, j)], Or(UGT(offset, 56), actual != expected))
zero_word, = BitVecs("zero_word", 32)
check("mutant repeating word zero", [*valid, n == 8, width == 32, i == 0, shift == 0],
      wire != Concat(*(Extract(j + 7, j, zero_word) for j in range(0, 32, 8))), sat)
