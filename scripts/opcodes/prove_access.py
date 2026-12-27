"""Access cost accounting, checkpoint prefix and memory range models."""

import re

from prove_paths import required
from prove_words import prove, source


def charges():
    prices = source("frame/fork_gas.zig")

    def price(name):
        return int(re.search("pub const " + name + r": u64 = (\d+);", prices)[1])

    warm = price("warm_access_cost")
    # x accesses, y distinct first accesses, z gas before warm precharge.
    for name, delta in [("cold_sload_cost", 2000), ("cold_account_access_cost", 2500)]:
        cold = price(name)
        prove(name + " with repeated reads", f"""
            (let ((cost (+ (* {cold} y) (* {warm} (- x y))))
                  (precharge (* 100 x)) (extra (* {delta} y)))
              (and (= cost (+ precharge extra))
                   (= (>= z cost) (and (>= z precharge) (>= (- z precharge) extra)))))""",
              "(and (<= 0 y) (<= y x) (<= 0 z))", integer=True)
    system = source("instructions/handlers_system.zig")
    required(system, "if (comptime kind == .call) { const charge_new_account =")
    required(system, "if (value == 0) break :blk false;")
    required(system, "extra_gas +|= fork_gas.new_account_gas;")
    # Calls with value, to a cold address, failing before child execution.
    # x is forwarded gas, y denotes CALL (0 for CALLCODE), z a dead account.
    prove("insufficient balance net debit", f"""
        (let ((new (ite (and (= y 1) (= z 1)) {price('new_account_gas')} 0)))
          (= (- (+ x {price('cold_account_access_cost')} 9000 new) (+ x 2300))
             (ite (= (+ y z) 2) 34300 9300)))""",
          "(and (<= 0 x) (<= 0 y) (<= y 1) (<= 0 z) (<= z 1))", integer=True)


def checkpoint():
    access = source("storage/access_list.zig")
    for field, inline in [("addresses", "len"), ("storage_slots", "slot_len")]:
        required(access, f"self.inline_state.{inline} = @intCast(mark.{field});")
        required(access, f"const drop = self.{field}.count() - mark.{field};")
        required(access, f"if (drop * 2 <= self.{field}.count()) {{ "
                         f"for (0..drop) |_| _ = self.{field}.pop(); "
                         f"}} else {{ self.{field}.shrinkRetainingCapacity(mark.{field}); }}")
    # x is the checkpoint count, y is the count at exit, z an arbitrary
    # position. Ordered pop and shrink leave the prefix unchanged.
    domain = "(and (<= 0 x) (<= x y) (< y 4294967296) (<= 0 z))"
    prove("access rollback prefix after spill", """
        (let ((drop (- y x)))
          (let ((count (ite (<= (* 2 drop) y) (- y drop) x)))
            (and (<= 0 drop) (< (* 2 drop) 18446744073709551616)
                 (= (< z count) (and (< z y) (< z x))))))""", domain, integer=True)
    prove("stale access after rollback", "(= (< z y) (< z x))",
          domain, negative=True, integer=True)


def ranges():
    system = source("instructions/handlers_system.zig")
    for fragment in ("if (size == 0) return 0;", "if (offset > limit or size > limit) return null;",
                     "const end: u64 = @as(u64, @intCast(offset)) + @as(u64, @intCast(size));",
                     "if (end > limit) return null;", "memoryEnd(input_offset, input_size) orelse",
                     "memoryEnd(output_offset, output_size) orelse"):
        required(system, fragment)
    # x and y are full-width offset and size. z is the configured byte
    # limit, and -1 models null. The intermediate sum must fit u64.
    domain = f"(and (<= 0 x) (< x {1<<256}) (<= 0 y) (< y {1<<256}) (<= 0 z) (< z {1<<32}))"
    prove("CALL memory exclusive end", """
        (let ((bounded (and (<= x z) (<= y z))) (end (+ x y)))
          (let ((actual (ite (= y 0) 0 (ite (and bounded (<= end z)) end (- 1)))))
            (and (=> bounded (< end 18446744073709551616))
                 (< actual 4294967296)
                 (= actual (ite (= y 0) 0 (ite (<= y (- z x)) end (- 1)))))))""",
          domain, integer=True)
    prove("checking offset before empty size", "(=> (= y 0) (<= x z))",
          domain, negative=True, integer=True)


if __name__ == "__main__":
    charges()
    checkpoint()
    ranges()
