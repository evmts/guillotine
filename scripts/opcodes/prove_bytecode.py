"""Proofs for bounded bytecode reads, formatting and jump destinations."""

from prove_paths import required
from prove_words import prove, source


def buffers():
    api = source("bytecode/bytecode_c.zig")
    required(api, "const owned_data = try alloc.dupe(u8, data);")
    required(api, "const copy_len = @min(runtime.len, buffer_len); @memcpy(out[0..copy_len], runtime[0..copy_len]);")
    required(api, "if (position >= len) return 0xFF; const pc: BytecodeType.PcType = @intCast(position);")
    # x is length, y output capacity, z byte index. Any reported runtime
    # byte must be within both buffers, and all such bytes must be copied.
    bounds = f"(and (<= 0 x) (< x {1<<64}) (<= 0 y) (< y {1<<64}) (<= 0 z))"
    prove("bytecode bounded copy", "(= (< z (ite (< x y) x y)) (and (< z x) (< z y)))",
          bounds, integer=True)
    required(api, "if (buffer_len == 0) return output.len + 1;")
    required(api, "const copy_len = @min(output.len, buffer_len - 1);")
    required(api, "out[copy_len] = 0; return copy_len + 1;")
    # x is the allocated formatter output length, y is positive. Reserve
    # space for a NUL even when the capacity is exactly one byte.
    scope = f"(and {bounds} (< x {(1<<64)-1}) (> y 0))"
    prove("printable prefix plus terminator", """
        (let ((n (ite (< x (- y 1)) x (- y 1))))
          (and (<= 0 n) (< n y) (= (+ n 1) (ite (< x y) (+ x 1) y))
               (= (< z n) (and (< z x) (< (+ z 1) y)))))""", scope, integer=True)
    prove("missing terminator reserve", "(< (ite (< x y) x y) y)", scope, negative=True, integer=True)
    required(api, "const Printable = evm.Bytecode(.{ .max_initcode_size = std.math.maxInt(u32) });")
    prove("wide printable PC", "(= (mod x 4294967296) x)", "(and (<= 0 x) (< x 4294967296))", integer=True)
    prove("old 16-bit printable PC", "(= (mod x 65536) x)", "(and (<= 0 x) (< x 4294967296))",
          negative=True, integer=True)


def dispatch():
    jump = source("instructions/handlers_jump.zig")
    required(jump, "if (dest > std.math.maxInt(FrameType.PcType)) return null; const dest_pc: FrameType.PcType = @intCast(dest);")
    required(jump, "const target = self.jump_table.findJumpTarget(dest_pc) orelse return null;")
    # For any actual destination y, truncation cannot cause an unrelated
    # word x to match. Check both 16-bit runtime PCs and 32-bit wide PCs.
    for width in (16, 32):
        cap = 1 << width
        scope = f"(and (<= 0 x) (< x {1<<256}) (<= 0 y) (< y {cap}))"
        prove(f"JUMP u{width} destination identity",
              f"(= (and (< x {cap}) (= (mod x {cap}) y)) (= x y))", scope, integer=True)
    # Every byte consumed by a PUSH in a well-formed contract is distinct
    # from the subsequent opcode boundary. x PC, y immediate width, z end.
    scope = "(and (<= 0 x) (< x z) (<= 1 y) (<= y 32) (<= z 24576))"
    prove("PUSH boundary terminates", """
        (let ((remaining (- z x 1)))
          (let ((next (+ x 1 (ite (< y remaining) y remaining))))
            (and (< x next) (<= next z) (= (= next z) (>= y remaining))
                 (=> (< next z) (= next (+ x 1 y))))))""", scope, integer=True)


if __name__ == "__main__":
    buffers()
    dispatch()
