"""Check a fixed-width model of the Metal quote kernel with Z3 and optional Bitwuzla."""
import argparse
import subprocess

from z3 import (And, BoolVal, BitVec, BitVecVal, BitVecs, Concat, Extract, If, LShR, Or,
                SolverFor, UGE, UGT, ULE, ULT, ZeroExt)


def check(name, conditions, failure, expected="unsat"):
    solver = SolverFor("QF_BV")
    solver.set(timeout=30000)
    solver.add(*conditions, failure)
    text = "(set-logic QF_BV)\n" + solver.sexpr() + "\n(check-sat)\n"
    result = str(solver.check())
    if result != expected:
        raise SystemExit(f"{name} Z3 returned {result}, expected {expected}")
    if options.bitwuzla:
        proc = subprocess.run([options.bitwuzla], input=text, capture_output=True, text=True,
                              timeout=40)
        if proc.returncode not in (0, 10, 20) or proc.stdout.strip() != expected:
            raise SystemExit(f"{name} Bitwuzla returned {proc.stdout} {proc.stderr}")
    print(name, expected, flush=True)


def limbs(value):
    return [Extract(i + 31, i, value) for i in range(0, 256, 32)]


def swap(word):
    return Concat(*(Extract(i + 7, i, word) for i in range(0, 32, 8)))


def packed(items):
    return Concat(*reversed(items))


def leaf():
    # 32 contiguous bytes of big-endian revert data, read as little-endian uints.
    wire = BitVec("quote", 256)
    raw = [Concat(*(Extract(255 - (i + j) * 8, 248 - (i + j) * 8, wire)
                    for j in (3, 2, 1, 0))) for i in range(0, 32, 4)]
    loaded = [swap(raw[7 - j]) for j in range(8)]
    check("load big-endian quote", [], packed(loaded) != wire)
    check("mutant reversed limbs", [], packed(list(reversed(loaded))) != wire, "sat")

    x, y = BitVecs("output cost", 256)
    greater = BoolVal(False)
    difference, total = [], []
    borrow = carry = BitVecVal(0, 64)
    for a, b in zip(limbs(x), limbs(y)):
        # More significant unequal words take priority.
        greater = If(a == b, greater, UGT(a, b))
        sub = ZeroExt(32, b) + borrow
        difference.append(Extract(31, 0, ZeroExt(32, a) - sub))
        borrow = If(ULT(ZeroExt(32, a), sub), BitVecVal(1, 64), BitVecVal(0, 64))
        wide = ZeroExt(32, a) + ZeroExt(32, b) + carry
        total.append(Extract(31, 0, wide))
        carry = LShR(wide, 32)
    check("strict profit, including ties", [], greater != UGT(x, y))
    check("net and final borrow", [], Or(packed(difference) != x - y, (borrow != 0) != ULT(x, y)))
    check("cost and final carry", [],
          Concat(Extract(0, 0, carry), packed(total)) != ZeroExt(1, x) + ZeroExt(1, y))
    check("mutant drops low-word borrow", [UGT(x, y)],
          Concat(Extract(255, 32, x) - Extract(255, 32, y), difference[0]) != x - y, "sat")


def bounds():
    off, used = BitVecs("offset used", 32)
    ok = And(ULE(off, used), UGE(used - off, 8))
    check("exact eight-word read", [], ok != ULE(ZeroExt(1, off) + 8, ZeroExt(1, used)))
    check("mutant adds before checking", [], And(ULE(off + 8, used), UGT(off, used)), "sat")

    n, group, lane = BitVecs("count group lane", 32)
    groups = LShR(n + 255, 8)
    valid = [UGT(n, 0), ULE(n, 65536)]
    check("group count and tail", valid,
          Or(UGT(groups, 256), ULT(groups * 256, n), UGE(groups * 256 - n, 256)))
    idx = group * 256 + lane
    check("no wrap within a dispatched group", valid + [ULT(group, groups), ULT(lane, 256)],
          Or(UGE(idx, 65536), LShR(idx, 8) != group, (idx & 255) != lane))
    check("all candidates have a dispatched lane", valid + [ULT(idx, n)],
          UGE(LShR(idx, 8), groups))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bitwuzla", help="also require this second solver to agree")
    options = parser.parse_args()
    leaf()
    bounds()
