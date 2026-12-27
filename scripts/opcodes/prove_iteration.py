"""One-step correspondence for the PUSH validator, iterator and PC lookup."""

from prove_paths import required
from prove_words import prove, source


def cursor():
    text = source("bytecode/bytecode.zig")
    required(text, """
        const available: PcType = @intCast(@min(@as(usize, n), validate_up_to - @as(usize, i) - 1));
        const push_end: PcType = i + 1 + available;
    """)
    required(text, "if (available > 0) @memset(bitmap[i + 1 .. push_end], push_data_bits);")
    required(text, "i = push_end;")
    required(text, """
        const end_pc: usize = @min(@as(usize, iterator.pc) + 1 + push_size, iterator.bytecode.runtime_code.len);
        iterator.pc = @intCast(end_pc);
    """)
    required(text, "const push_size = opcode - 0x5F; return 1 + push_size;")
    required(text, "const next = pc + size; if (next >= self.len()) return null; return next;")
    # x is the opcode offset, y its declared width and z the extent of
    # the code. The caller already checked codeFitsPc. Use integers to
    # model index arithmetic under that no-overflow precondition.
    domain = "(and (<= 0 x) (< x z) (<= 1 y 32))"
    step = """
        (let ((remaining (- z x 1)) (next (+ x 1 y)))
          (let ((end (+ x 1 (ite (< y remaining) y remaining)))
                (iter (ite (< next z) next z)))
            (and (< x end) (<= end z) (= end iter)
                 (= (>= next z) (= end z))
                 (=> (< end z) (= end next)))))"""
    prove("PUSH analysis, iteration and lookup agree", step, domain, integer=True)
    prove("unbounded iterator on truncated PUSH", step.replace("(ite (< next z) next z)", "next"),
          domain, integer=True, negative=True)


def padding():
    text = source("bytecode/bytecode.zig")
    required(text, "var bytes: [32]u8 = @splat(0);")
    required(text, "if (available > 0) @memcpy(bytes[32 - size ..][0..available], code[first..][0..available]);")
    required(text, "return std.mem.readInt(u256, &bytes, .big);")
    # x is the declared width, y the number of available bytes and z
    # a byte within the declared immediate. Big-endian reads assign
    # byte z the power 256**(x-1-z), even if the suffix is absent.
    domain = "(and (<= 1 x 32) (<= 0 y x) (<= 0 z) (< z x))"
    placement = """
        (let ((slot (+ (- 32 x) z)))
          (and (<= 0 slot 31)
               (= (< slot (+ (- 32 x) y)) (< z y))
               (= (- 31 slot) (- x 1 z))))"""
    prove("PUSH slow path right padding", placement, domain, integer=True)
    prove("right-aligning only available bytes", placement.replace("(- 32 x)", "(- 32 y)"),
          domain, integer=True, negative=True)


if __name__ == "__main__":
    cursor()
    padding()
