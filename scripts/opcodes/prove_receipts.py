"""Checks for logs, receipt ownership boundaries and handle admission."""

import re

from prove_paths import required
from prove_words import prove, source


def handles():
    ffi = source("evm_c_api.zig")
    body = ffi.split("return switch (p.call_type) {", 1)[1].split("else =>", 1)[0]
    labels = re.findall(r"(\d+) => \.\{ \.(\w+) = ", body)
    kinds = ["call", "callcode", "delegatecall", "staticcall", "create", "create2"]
    parsed = "-1"
    for number, kind in labels:
        parsed = f"(ite (= x {number}) {kinds.index(kind)} {parsed})"
    prove("C call discriminator", f"(= {parsed} (ite (< x 6) x (- 1)))",
          "(and (<= 0 x) (<= x 255))", integer=True)
    required(ffi, "var next_handle_id: usize = 1;")
    required(ffi, "const id = next_handle_id; if (id == std.math.maxInt(usize))")
    required(ffi, "next_handle_id = id + 1; return @ptrFromInt(id);")
    # x current id, y a previously issued id. Assume serialized registry
    # updates and model one successful insertion as an induction step.
    limit = (1 << 64) - 1
    prove("LP64 handle induction", f"""
        (and (distinct x y) (< y (+ x 1)) (<= (+ x 1) {limit}) (distinct x 0))""",
          f"(and (<= 1 x) (< x {limit}) (<= 0 y) (< y x))", integer=True)
    prove("unguarded handle wrap", "(distinct (bvadd ((_ extract 63 0) x) (_ bv1 64)) (_ bv0 64))",
          f"(= x (_ bv{limit} 256))", negative=True)


def logs():
    code = source("instructions/handlers_log.zig")
    required(code, "const offset = self.stack.pop_unsafe(); const length = self.stack.pop_unsafe();")
    required(code, "for (0..topic_count) |j| { topics[j] = self.stack.pop_unsafe(); }")
    required(code, "sp[2 .. 2 + topic_count]")
    required(code, "s.sp = sp + (2 + topic_count);")
    required(source("opcodes/opcode_data.zig"), ".stack_inputs = @as(u8, 2 + i), .stack_outputs = 0,")
    # x stack height, y topic count, z index from stack top. The general
    # pop sequence consumes exactly the fast path slice after its two args.
    prove("LOG topic window", """
        (and (<= 0 (- x 2 y)) (= (- (- x 2) y) (- x (+ 2 y)))
             (= (and (<= 2 z) (< z (+ 2 y))) (and (<= 0 (- z 2)) (< (- z 2) y))))""",
          "(and (<= 0 y) (<= y 4) (<= (+ 2 y) x) (<= x 1024) (<= 0 z) (< z x))", integer=True)
    required(code, "const empty = length == 0; const in_bounds = empty or")
    required(code, "t0 + len_limbs[0] <= @as(u64, self.memory.flat.len)")
    # x offset, y length, z allocated memory. Compare limb tests to the
    # mathematical range, including empty ranges at huge offsets.
    domain = f"(and (<= 0 x) (< x {1<<256}) (<= 0 y) (< y {1<<256}) (<= 0 z) (< z {1<<32}))"
    prove("LOG empty and in-bounds region", f"""
        (= (or (= y 0) (and (< x {1<<32}) (< y {1<<32}) (<= (+ x y) z)))
           (or (= y 0) (and (<= x z) (<= y (- z x)))))""", domain, integer=True)
    prove("LOG empty with unconditional offset guard", "(=> (= y 0) (<= x z))",
          domain, negative=True, integer=True)
    evm = source("evm.zig")
    required(evm, "std.math.add(u32, topics_start, topics_len) catch return error.OutOfMemory")
    required(evm, "std.math.add(u32, data_start, data_len) catch return error.OutOfMemory")
    required(evm, "self.log_topics.shrinkRetainingCapacity(first.topics_start);")
    required(evm, "self.log_data.shrinkRetainingCapacity(first.data_start);")
    # x prefix size before the frame, y appended length, z element index.
    prove("LOG appended tails disjoint from retained prefix", f"""
        (and (= (and (<= x z) (< z (+ x y))) (and (<= 0 (- z x)) (< (- z x) y)))
             (= (< z x) (not (and (<= x z) (< z (+ x y))))) (< z {1<<32}))""",
          f"(and (<= 0 x) (<= 0 y) (< (+ x y) {1<<32}) (<= 0 z) (< z (+ x y)))", integer=True)


if __name__ == "__main__":
    handles()
    logs()
