"""Memory, calldata and account inspection models. No assumptions on digest content."""

from prove_paths import required
from prove_words import prove, source

WORD = 1 << 256
LIMIT = (1 << 64)-1


def memory():
    verified = source("core/verified_ops.zig")
    required(verified, "if (size > memory_limit) return false; return offset <= @as(u256, memory_limit - size);")
    scope = f"(and (<= 0 x) (< x {WORD}) (<= 0 y) (<= y {LIMIT}) (<= 0 z) (<= z {LIMIT}))"
    prove("memory checked add and fast bounds", f"""
        (= (and (<= x {LIMIT}) (<= (+ x y) {LIMIT}) (<= (+ x y) z))
           (and (<= y z) (<= x (- z y))))""", scope, integer=True)
    prove("unchecked 64-bit word offset", f"""
        (= (<= (+ (mod x {1<<64}) 32) z) (<= (+ x 32) z))""", scope, negative=True, integer=True)
    handlers = source("instructions/handlers_memory.zig")
    required(handlers, "byte.* = @truncate(s.pop_unsafe());")
    required(handlers, "memory_mod.storeWordBigEndian(word, s.pop_unsafe());")
    # x is the pre-existing big-endian memory word, y the value stored.
    # Check every byte position against an independent splice by extraction.
    claims = []
    for i in range(32):
        shift = 8*(31-i)
        patched = f"(bvor (bvand x (_ bv{WORD-1-(255<<shift)} 256)) (bvshl (bvand y (_ bv255 256)) (_ bv{shift} 256)))"
        splice = "((_ extract 7 0) y)"
        if i:
            splice = f"(concat ((_ extract 255 {shift+8}) x) {splice})"
        if shift:
            splice = f"(concat {splice} ((_ extract {shift-1} 0) x))"
        claims.append(f"(= {patched} {splice})")
    prove("MSTORE8 at every position in a word", "(and " + " ".join(claims) + ")")
    required(verified, "return (n + 31) & ~@as(u32, 31);")
    prove("MSIZE minimal aligned cover", """
        (let ((s (- (+ x 31) (mod (+ x 31) 32))))
          (and (>= s x) (< (- s x) 32) (= (mod s 32) 0)))""", "(and (>= x 0) (<= x 16777215))", integer=True)


def context():
    code = source("instructions/handlers_context.zig")
    required(code, "const full_words_end = calldata.len -| 32;")
    required(code, "if (calldata.len >= 32 and offset <= full_words_end)")
    required(code, "var padded: [32]u8 = @splat(0); @memcpy(padded[0..tail.len], tail);")
    scope = f"(and (<= 0 x) (< x {WORD}) (<= 0 y) (<= y {LIMIT}) (<= 0 z) (< z 32))"
    # x offset, y calldata length, z requested byte within the word.
    prove("CALLDATALOAD full word, tail and zero region", """
        (let ((full (and (>= y 32) (<= x (ite (>= y 32) (- y 32) 0)))))
          (and (= full (<= (+ x 32) y))
               (= (or full (and (< x y) (< z (- y x)))) (< (+ x z) y))
               (=> (and (not full) (< x y)) (and (> (- y x) 0) (< (- y x) 32)))))""",
          scope, integer=True)
    required(code, "const gas_u64: u64 = if (gas_left < 0) 0 else @intCast(gas_left);")
    prove("GAS signed clamp", f"""
        (let ((g (ite (< x 0) 0 x)))
          (and (<= 0 g) (<= g {LIMIT}) (=> (>= x 0) (= x g)) (=> (< x 0) (= g 0))))""",
          f"(and (<= (- {1<<63}) x) (< x {1<<63}))", integer=True)
    required(code, "const existing = account orelse break :blk 0;")
    required(code, "if (existing.nonce == 0 and existing.balance == 0) break :blk 0;")
    required(code, "break :blk std.mem.readInt(u256, &existing.code_hash, .big);")
    # Tag the returned value as 0 (zero), 1 (empty hash), 2 (stored hash).
    # x presence, y non-code account activity, z stored code present.
    scope = "(and (<= 0 x) (<= x 1) (<= 0 y) (<= y x) (<= 0 z) (<= z x))"
    reference = "(ite (= (+ y z) 0) 0 (ite (= z 1) 2 1))"
    prove("EXTCODEHASH ordinary account classification", f"""
        (= (ite (= x 0) 0 (ite (= z 0) (ite (= y 0) 0 1) 2)) {reference})""",
          scope, integer=True)
    prove("EXTCODEHASH confusing missing with empty code", f"(= (ite (= z 0) 1 2) {reference})",
          scope, negative=True, integer=True)


if __name__ == "__main__":
    memory()
    context()
