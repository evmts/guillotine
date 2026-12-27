"""Prove stack, copy and halt boundary models. See README.md for assumptions."""

import re

from prove_words import body, order, prove, source


def required(text, fragment):
    if " ".join(fragment.split()) not in " ".join(text.split()):
        raise ValueError("Review model after change to " + fragment)


def copy_ranges():
    memory = source("instructions/handlers_memory.zig")
    limit = int(re.search(r"const small_copy_max = (\d+);", memory)[1])
    required(memory, """
        const head_value: Chunk = src[0..width].*;
        const tail_value: Chunk = src[tail..][0..width].*;
        dest[0..width].* = head_value;
        dest[tail..][0..width].* = tail_value;
    """)
    required(memory, "const tail = count - width;")
    required(memory, "if (count == 1) dest[0] = src[0];")
    # x = count, y = arbitrary byte position relative to destination, z =
    # source relative to destination. Source addresses refer to pre-copy
    # memory, even if an earlier store would overwrite one of the windows.
    width = "x"  # zero or one
    choices = re.findall(r"if \(count >= (\d+)\) return copyEnds\((\d+), dest, src, count\);", memory)
    if not choices:
        raise ValueError("missing size classes")
    for minimum, size in reversed(choices):
        width = f"(ite (>= x {minimum}) {size} {width})"
    claim = f"""
        (let ((w {width}))
          (let ((tail (- x w)))
            (let ((head_write (and (<= 0 y) (< y w)))
                  (tail_write (and (<= tail y) (< y (+ tail w)))))
              (and (<= 0 tail) (<= tail w)
                   (= (or head_write tail_write) (and (<= 0 y) (< y x)))
                   (= (ite tail_write (+ z tail (- y tail)) (ite head_write (+ z y) y))
                      (ite (and (<= 0 y) (< y x)) (+ z y) y))))))
    """
    prove("MCOPY two-window memmove", claim, f"(and (<= 0 x) (<= x {limit}))", integer=True)
    required(memory, "const dest_word = s.peek_unsafe(); const src_word = s.sp[1]; const size_word = s.sp[2];")
    required(memory, "copySmall(bytes + @as(usize, @intCast(dest_word)), bytes + @as(usize, @intCast(src_word)), count);")
    # Fallthrough for size 0 and byte-to-word rounding of the copy charge.
    prove("copy charge", """
        (let ((words (div (+ x 31) 32)))
          (and (<= x (* 32 words)) (< (* 32 words) (+ x 32))
               (= (= words 0) (= x 0))))
    """, "(>= x 0)", integer=True)


def positions():
    context = source("instructions/handlers_context.zig")
    system = source("instructions/handlers_system.zig")
    jump = source("instructions/handlers_jump.zig")
    # For straight-line sequences of pops, each variable's position in
    # the source determines its value from the initial top-first stack.
    for text, name, roles in [
        (context, "calldatacopy_general", ["dest_offset", "offset", "length"]),
        (context, "codecopy", ["dest_offset", "offset", "length"]),
        (system, "captureHaltOutput", ["offset", "size"]),
        (jump, "jumpi", ["dest", "condition"]),
    ]:
        code = body(text, name)
        names = re.findall(r"const (\w+) = (?:self.stack|s)\.pop_unsafe\(\);", code)
        if len(names) != len(roles):
            raise ValueError(name)
        order(name, ["xyz"[names.index(role)] for role in roles])
    # An oversized calldata source offset is clamped to usize max. Prove
    # this cannot turn a padded read into an in-bounds read on a 64-bit host.
    maximum = (1 << 64) - 1
    required(context, "std.math.cast(usize, offset) orelse std.math.maxInt(usize)")
    prove("calldata clamp", f"(= (< (+ (ite (> x {maximum}) {maximum} x) y) z) (< (+ x y) z))",
          f"(and (<= 0 x) (<= 0 y) (<= 0 z {maximum}))", integer=True)
    required(jump, "if (condition == 0) return N.next(self, .JUMPI, cursor, s, gas);")
    required(jump, "const target = resolve(self, dest) orelse return N.exit(self, .JUMPI, s, gas, .invalid_jump);")
    required(system, "if (sz > mem_len - off) return null;")
    # haltFast admits an in-bounds slice, or the empty slice for any offset.
    # x = offset, y = size, z = memory length.
    prove("RETURN and REVERT window", """
        (= (or (= y 0) (and (<= x z) (<= y z) (<= y (- z x))))
           (or (= y 0) (<= (+ x y) z)))
    """, "(and (>= x 0) (>= y 0) (>= z 0))", integer=True)


def stack():
    guard = source("core/verified_ops.zig")
    required(guard, "if (size -% min_u <= stack_capacity - needed)")
    required(guard, "return if (size < min_u) 1 else 2;")
    # x is current depth, y required words, z maximal growth. Underflow
    # takes precedence even when no initial depth could satisfy both bounds.
    prove("first block guard", """
        (let ((delta (ite (< x y) (+ (- x y) 4294967296) (- x y))))
          (= (ite (and (<= (+ y z) 1024) (<= delta (- 1024 (+ y z))))
                  0 (ite (< x y) 1 2))
             (ite (< x y) 1 (ite (> (+ x z) 1024) 2 0))))
    """, "(and (<= 0 x 4294967295) (<= 0 y 65535) (<= 0 z 65535))", integer=True)
    abi = source("preprocessor/handler_abi.zig")
    required(abi, "const value = if (n == 1) self.tos else self.sp[n - 1];")
    required(abi, "const tmp = self.sp[n]; spill(Word, &self.sp[n], self.tos); self.tos = tmp;")
    # One-based DUPn, SWAPn counted below the top. Prove index safety
    # and that SWAP is its own inverse for every original index z.
    prove("DUP source and capacity", """
        (let ((idx (ite (= y 1) 0 (- y 1))))
          (and (<= 0 idx) (< idx x) (= idx (- y 1)) (<= (+ x 1) 1024)))
    """, "(and (<= 1 y 16) (<= y x 1023))", integer=True)
    prove("SWAP involution", """
        (let ((after (ite (= z 0) y (ite (= z y) 0 z))))
          (and (<= 0 after) (< after x) (= z (ite (= after 0) y (ite (= after y) 0 after)))))
    """, "(and (<= 1 y 16) (< y x) (<= x 1024) (<= 0 z) (< z x))", integer=True)
    pad = source("storage/code_pad.zig")
    length = int(re.search(r"const len: usize = (\d+);", pad)[1])
    required(pad, "@memset(padded[code.len..], 0);")
    # x = PC, y = logical code length, z = immediate width. The next byte
    # is guaranteed in the zero pad for any missing suffix, including size 32.
    domain = "(and (<= 0 x) (< x y) (<= 1 z 32) (>= (+ x 1 z) y))"
    prove("PUSH sentinel", f"(< (+ x 1 z) (+ y {length}))", domain, integer=True)
    prove("PUSH truncated pad control", "(< (+ x 1 z) (+ y 32))", domain, integer=True, negative=True)


if __name__ == "__main__":
    copy_ranges()
    positions()
    stack()
