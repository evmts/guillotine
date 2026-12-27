"""Compare fusion decoder boundaries and four-limb branch predicates."""

import re

from prove_paths import required
from prove_words import prove, source


def immediate():
    code = source("bytecode/bytecode.zig")
    required(code, """
        const jumpi_pc = push_pc + 1 + @as(usize, push_size);
        if (jumpi_pc >= code.len or code[jumpi_pc] != 0x57) return null;
        return .{ .target = pushValueIn(code, push_pc, push_size), .end_pc = jumpi_pc + 1 };
    """)
    # x is the PUSH location, y its immediate width, z code length.
    domain = "(and (<= 0 x) (< x z) (<= z 49152) (<= 0 y 32))"
    prove("static JUMPI fits after all immediate bytes", """
        (let ((jump (+ x 1 y)))
          (and (= (< jump z) (>= (- z x) (+ y 2)))
               (=> (< jump z) (and (<= (+ jump 1) z) (<= (+ y 4) 255)))))""",
          domain, integer=True)
    prove("accepting a missing JUMPI byte", "(=> (<= (+ x 1 y) z) (< (+ x 1 y) z))",
          domain, integer=True, negative=True)


def part(word, i):
    return f"((_ extract {64*i+63} {64*i}) {word})"


def predicate(fn, left, right):
    difference = "(_ bv0 64)"
    borrow = "false"
    for i in range(4):
        a, b = part(left, i), part(right, i)
        difference = f"(bvor {difference} (bvxor {a} {b}))"
        rest = f"(bvult (bvsub {a} {b}) (ite {borrow} (_ bv1 64) (_ bv0 64)))"
        borrow = f"(or (bvult {a} {b}) {rest})"
    return borrow if fn == "lt" else f"(= {difference} (_ bv0 64))"


def conditions():
    limbs = source("instructions/fused_limb_ops.zig")
    code = source("instructions/handlers_advanced_synthetic.zig")
    required(limbs, """
        var borrow: u1 = 0;
        inline for (0..4) |index| {
            const first = @subWithOverflow(top[index], second[index]);
            const rest = @subWithOverflow(first[0], @as(u64, borrow));
            borrow = first[1] | rest[1];
        }
        return borrow == 1;
    """)
    required(limbs, """
        const difference = (top[0] ^ second[0]) | (top[1] ^ second[1]) |
            (top[2] ^ second[2]) | (top[3] ^ second[3]);
        return difference == 0;
    """)
    required(code, "const top: fused_limb_ops.Limbs = .{ t0, t1, t2, t3 }; "
                   "const second: fused_limb_ops.Limbs = handler_abi.toLimbs(WordType, sp[1]);")
    required(code, "if (!taken) return Jump.fallThroughStaticJump(self, opcode, cursor, cursor[3].jump_dest, s, gas);")
    cases = {"EQ": "(= x y)", "LT": "(bvult x y)", "GT": "(bvugt x y)",
             "NOT_EQ": "(distinct x y)", "LT_ISZERO": "(bvuge x y)", "GT_ISZERO": "(bvule x y)"}
    words = {"top": "x", "second": "y"}
    for tag, expected in cases.items():
        pattern = rf"\.{tag}_JUMPI => (!?)fused_limb_ops\.(lt|eq)Limbs\((\w+), (\w+)\),"
        negate, fn, a, b = re.search(pattern, code).groups()
        branch = predicate(fn, words[a], words[b])
        if negate:
            branch = f"(not {branch})"
        prove(f"fused {tag} condition", f"(= {branch} {expected})")
    required(code, "if ((t0 | t1 | t2 | t3) != 0) return Jump.fallThroughStaticJump("
                   "self, .DUP1_ISZERO_JUMPI, cursor, cursor[3].jump_dest, s, gas);")
    disjunction = "(_ bv0 64)"
    for i in range(4):
        disjunction = f"(bvor {disjunction} {part('x', i)})"
    prove("DUP1 ISZERO all limbs", f"(= (= {disjunction} (_ bv0 64)) (= x (_ bv0 256)))")
    prove("DUP1 ISZERO low limb only", f"(= (= {part('x', 0)} (_ bv0 64)) (= x (_ bv0 256)))",
          negative=True)


if __name__ == "__main__":
    immediate()
    conditions()
