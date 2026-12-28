"""Comparison and shift trace projections and signed order across the sign boundary."""

from prove_paths import required
from prove_words import body, prove, source


def comparisons():
    tracer = source("tracer/tracer.zig")
    handlers = source("instructions/handlers_comparison.zig")
    required(tracer, "0x01, 0x03, 0x10, 0x11, 0x14, 0x1b, 0x1c => {")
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


def shifts():
    tracer = source("tracer/tracer.zig")
    handlers = source("instructions/handlers_bitwise.zig")
    for name, symbol, opcode, helper, full in [
        ("shl", "<<", "0x1b", "shlLimbs", "bvshl"),
        ("shr", ">>", "0x1c", "shrLimbs", "bvlshr"),
    ]:
        required(tracer, f"{opcode} => if (before[0] >= 256) 0 else before[1] {symbol} @intCast(before[0]),")
        # The handler reads the count from the cached top word and the value
        # from the next slot. A set upper limb means the count is at least 256.
        required(body(handlers, name), f"""
            if ((t1 | t2 | t3) == 0 and t0 < 256)
                fused_limb_ops.{helper}(handler_abi.toLimbs(u256, sp[1]), @truncate(t0))
            else
                .{{ 0, 0, 0, 0 }};
        """)
        # x = count (top), y = value. The trace narrows the count to 8 bits.
        count = "((_ zero_extend 248) ((_ extract 7 0) x))"
        limit = "(_ bv256 256)"
        prove(name + " trace result at every count",
              f"(= (ite (bvuge x {limit}) (_ bv0 256) ({full} y {count})) ({full} y x))")
        prove(name + " trace without the 256 guard", f"(= ({full} y {count}) ({full} y x))", negative=True)
        prove(name + " reversed trace operands", f"(= ({full} x y) ({full} y x))", negative=True)


if __name__ == "__main__":
    comparisons()
    shifts()
