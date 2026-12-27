"""Check handler operand order and selected arithmetic boundaries with the Z3 CLI.

The extraction handles the straight-line operand reads in the named handlers.
Wide arithmetic helpers, compiler correctness, valid StackView entry and dispatch
are assumed. Concrete transaction tests exercise those boundaries independently.
"""

import re
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2] / "src"
WORD = "(_ BitVec 256)"
ZERO = "(_ bv0 256)"
TOP = ["x", "y", "z"]


def prove(name, claim, domain="true", negative=False, integer=False, nonlinear=False):
    logic = "QF_NIA" if nonlinear else "QF_LIA"
    sort, logic = ("Int", logic) if integer or nonlinear else (WORD, "QF_BV")
    script = f"""
    (set-logic {logic})
    (declare-const x {sort})
    (declare-const y {sort})
    (declare-const z {sort})
    (assert {domain})
    (check-sat)
    (assert (not {claim}))
    (check-sat)
    """
    output = subprocess.run(["z3", "-in"], input=script, capture_output=True,
                            text=True, timeout=30, check=True).stdout.split()
    if output != ["sat", "sat" if negative else "unsat"]:
        raise AssertionError((name, output, script))
    print(name, "counterexample" if negative else "proved")


def source(path):
    return re.sub(r"//[^\n]*", "", (ROOT / path).read_text())


def body(text, function):
    match = re.search(r"\bfn " + function + r"\(.*?\{(.*?)\n        \}", text, re.S)
    if not match:
        raise ValueError("missing handler " + function)
    return match[1]


def operands(code, call):
    """Map the variables passed to the helper back to their input words."""
    reads = r"const (\w+) = s\.(tos|sp\[\d+\]|pop_unsafe\(\)|peek_unsafe\(\));"
    slots = {}
    cursor = 0
    for variable, access in re.findall(reads, code):
        if variable in slots:
            raise ValueError(variable)
        offset = int(access[3:-1]) if access.startswith("sp[") else 0
        slots[variable] = TOP[cursor + offset]
        cursor += int(access == "pop_unsafe()")
    match = re.search(call, code)
    if not match:
        raise ValueError("unrecognized helper call " + call)
    return [slots[name] for name in match.groups()]


def order(name, words):
    equal = [f"(= {actual} {expected})" for actual, expected in zip(words, TOP)]
    prove(name, "(and " + " ".join(equal) + ")")


def binary(abi, code, expected, negative=False):
    # Model the cached word and the backing stack at the physical ABI boundary.
    route = re.search(r"const second = self.sp\[(\d)\];\s*self.sp \+= 1;\s*"
                      r"self.tos = op\((self.tos|second), (self.tos|second)\);", abi)
    if not route:
        raise ValueError("unrecognized binary_op_unsafe")
    index, first, second = route.groups()
    stack = {"self.tos": "x", "second": TOP[int(index)]}
    args = {"top": stack[first], "second": stack[second]}
    match = re.search(r"return (?:@intFromBool\()?(top|second) (-%|<|>) (top|second)\)?;", code)
    if not match:
        raise ValueError("unrecognized binary expression")
    a, symbol, b = match.groups()
    op = {"-%": "bvsub", "<": "bvult", ">": "bvugt"}[symbol]
    prove(expected, f"(= ({op} {args[a]} {args[b]}) ({expected} x y))", negative=negative)


def handlers():
    abi = source("preprocessor/handler_abi.zig")
    arithmetic = source("instructions/handlers_arithmetic.zig")
    comparisons = source("instructions/handlers_comparison.zig")
    if not re.search(r"fn pop_unsafe\([^{}]+\{\s*const value = self.tos;\s*self.sp \+= 1;"
                     r"\s*self.tos = self.sp\[0\];\s*return value;\s*\}", abi):
        raise ValueError("pop_unsafe changed")
    if not re.search(r"fn peek_unsafe\([^{}]+\{\s*return self.tos;\s*\}", abi):
        raise ValueError("peek_unsafe changed")
    for name, op in [("sub", "bvsub"), ("lt", "bvult"), ("gt", "bvugt")]:
        code = body(arithmetic if name == "sub" else comparisons, name)
        binary(abi, code, op)
    # A swapped ABI must make SUB disagree for some stack.
    binary(abi.replace("op(self.tos, second)", "op(second, self.tos)"), body(arithmetic, "sub"),
           "bvsub", negative=True)
    for name, op in [("slt", "bvslt"), ("sgt", "bvsgt")]:
        code = body(comparisons, name)
        reads = operands(code, r"const a_signed = [^;]+@bitCast\((\w+)\)")
        other = operands(code, r"const b_signed = [^;]+@bitCast\((\w+)\)")
        compare = re.search(r"@intFromBool\((\w+) ([<>]) (\w+)\)", code)
        left, symbol, right = compare.groups()
        values = {"a_signed": reads[0], "b_signed": other[0]}
        operation = "bvslt" if symbol == "<" else "bvsgt"
        prove(name, f"(= ({operation} {values[left]} {values[right]}) ({op} x y))")
    for name, fn in [("div", "div"), ("sdiv", "div"), ("mod", "rem"), ("smod", "rem"),
                     ("addmod", "addmod"), ("mulmod", "mulmod")]:
        count = 3 if name in ("addmod", "mulmod") else 2
        args = ", ".join([r"@truncate\((\w+)\)"] * count)
        order(name + "64", operands(body(arithmetic, name), rf"wide_arith\.{fn}64\({args}\)"))
        wide = body(arithmetic, name + "_wide")
        if count == 3:
            order(name + "_wide", operands(wide, rf"wide_arith\.{fn}\((\w+), (\w+), (\w+)\)"))
        elif name.startswith("s"):
            absolute = r"verified_ops\.absTwoComp\((\w+)\)"
            order(name + "_wide", operands(wide, rf"wide_arith\.{fn}\({absolute}, {absolute}\)"))
        else:
            match = re.search(rf"wide_arith\.{fn}\((\w+), (\w+)\)", wide)
            order(name + "_wide", [{"top": "x", "second": "y"}[arg] for arg in match.groups()])
    order("EXP", operands(body(arithmetic, "exp"), r"expU64\((\w+), @truncate\((\w+)\)\)"))
    order("EXP gas", ["x", *operands(body(arithmetic, "exp"), r"expGasByteLenFast\((\w+)\)")])
    order("EXP wide", operands(body(arithmetic, "exp_wide"), r"expBySquaring, .\{ (\w+), (\w+) \}"))
    order("SIGNEXTEND", operands(body(arithmetic, "signextend"), r"signextendFast\((\w+), (\w+)\)"))


def boundaries():
    # Carry and borrow model of verified_ops.addmodReduced. On reduced
    # inputs x + y < 2*z, so the quotient is at most one. Use unbounded
    # SMT integers to keep both the overflow bit and the wrapped result.
    for width in (64, 256):
        limit = 1 << width
        domain = f"(and (<= 0 x) (<= 0 y) (< x z) (< y z) (< z {limit}))"
        claim = f"""
        (let ((sum (+ x y)))
          (let ((carry (>= sum {limit})))
            (let ((low (ite carry (- sum {limit}) sum)))
              (let ((diff (ite (< low z) (+ (- low z) {limit}) (- low z))))
                (let ((result (ite (or carry (>= low z)) diff low)))
                  (and (<= 0 result) (< result z) (or (= result sum) (= (+ result z) sum))))))))
        """
        prove(f"ADDMOD carry {width}", claim, domain, integer=True)
    # u256 shift entry in handlers_bitwise.zig, assuming the proved limb
    # operations implement shifts by a u8. High limbs must prevent truncation.
    for name in ["bvshl", "bvlshr", "bvashr"]:
        overshift = f"(bvashr y (_ bv255 256))" if name == "bvashr" else ZERO
        low = "((_ zero_extend 248) ((_ extract 7 0) x))"
        valid = "(and (= ((_ extract 255 64) x) (_ bv0 192)) (bvult ((_ extract 63 0) x) (_ bv256 64)))"
        prove(name, f"(= (ite {valid} ({name} y {low}) {overshift}) ({name} y x))")


if __name__ == "__main__":
    handlers()
    boundaries()
