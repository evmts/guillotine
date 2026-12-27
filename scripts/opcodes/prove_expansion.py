"""Word rounding and composition of incremental expansion charges."""

from prove_paths import required
from prove_words import prove, source


def cost(n):
    return f"(+ (* 3 {n}) (div (* {n} {n}) 512))"


def charges():
    memory = source("memory/memory.zig")
    required(memory, "if (new_size_u64 <= current_size) { @branchHint(.likely); return 0; }")
    required(memory, "const new_size_rounded, const round_overflow = @addWithOverflow(new_size_u64, 31);")
    required(memory, "const new_words = std.math.shr(u64, new_size_rounded, 5);")
    required(memory, "const current_words = std.math.shr(u64, current_size + 31, 5);")
    required(memory, "return 3 * words + std.math.shr(u64, words * words, 9);")
    required(memory, "const new_cost = calculate_memory_cost(new_words); "
                     "const current_cost = calculate_memory_cost(current_words); "
                     "return new_cost - current_cost;")
    size = "(and (<= 0 x) (<= x 16777184))"
    prove("minimum aligned memory size", """
        (let ((w (div (+ x 31) 32)))
          (and (<= x (* 32 w)) (< (* 32 w) (+ x 32))
               (<= w 524287) (= (div (+ (* 32 w) 31) 32) w)))""", size, integer=True)
    # x is the old word count, y and z the next two requests. A request
    # within capacity retains that capacity. Thus both orders must charge
    # exactly the cost of growing once to their maximum.
    domain = "(and (<= 0 x 524287) (<= 0 y 524287) (<= 0 z 524287))"
    prove("growth cost is monotone and fits in the gas counter",
          f"(and (<= {cost('x')} {cost('y')}) (< {cost('y')} 1073741824))",
          f"(and {domain} (<= x y))", nonlinear=True)
    prove("growth charges commute and telescope", f"""
        (let ((a (ite (< x y) y x)) (b (ite (< x z) z x)))
          (let ((last (ite (< a z) z a)))
            (let ((first (ite (<= y x) 0 (- {cost('y')} {cost('x')})))
                  (second (ite (<= z a) 0 (- {cost('z')} {cost('a')}))))
              (and (= last (ite (< b y) y b))
                   (= (+ first second) (- {cost('last')} {cost('x')}))))))""",
          domain, nonlinear=True)
    prove("fixed three gas for every growth", f"(= (- {cost('y')} {cost('x')}) 3)",
          f"(and {domain} (= y (+ x 1)))", negative=True, nonlinear=True)


if __name__ == "__main__":
    charges()
