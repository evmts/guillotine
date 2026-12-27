"""Comparison trace projections and signed order across the sign boundary."""

from prove_paths import required
from prove_words import body, prove, source


def comparisons():
    tracer = source("tracer/tracer.zig")
    handlers = source("instructions/handlers_comparison.zig")
    required(tracer, "0x01, 0x03, 0x10, 0x11, 0x14 => {")
    required(tracer, "else => @intFromBool(before[0] == before[1]),")
    required(tracer, "@memcpy(after[1..], before[2..]);")
    required(body(handlers, "eq"), "return @intFromBool(top == second);")
    # For equality, XOR against the other operand has no set bit.
    prove("EQ trace result and ISZERO of XOR", "(= (= x y) (= (bvxor x y) (_ bv0 256)))")
    sign = "(_ bv" + str(1 << 255) + " 256)"
    for name, symbol, opcode in [("lt", "<", "0x10"), ("gt", ">", "0x11")]:
        required(body(handlers, name), f"return @intFromBool(top {symbol} second);")
        required(tracer, f"{opcode} => @intFromBool(before[0] {symbol} before[1]),")
        signed = body(handlers, "s" + name)
        required(signed, "const a = s.pop_unsafe(); const b = s.peek_unsafe();")
        for variable in ("a", "b"):
            required(signed, f"const {variable}_signed = @as(@Int(.signed, @bitSizeOf(WordType)), @bitCast({variable}));")
        required(signed, f"const result: WordType = @intFromBool(a_signed {symbol} b_signed);")
        # Signed order equals unsigned order after rotating both words by
        # half the interval. Adjacent stack slots are x (top), then y.
        prove("signed " + name + " via sign-bit bias",
              f"(= (bvs{name} x y) (bvu{name} (bvxor x {sign}) (bvxor y {sign})))")
        prove(name + " reversed trace inputs", f"(= (bvu{name} x y) (bvu{name} y x))", negative=True)
        prove("unsigned " + name + " used for signed", f"(= (bvu{name} x y) (bvs{name} x y))", negative=True)


if __name__ == "__main__":
    comparisons()
