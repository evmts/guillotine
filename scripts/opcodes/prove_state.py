"""Cancun SSTORE and message context models. See README.md for assumptions."""

import re

from prove_paths import required
from prove_words import prove, source

DOMAIN = "(and " + " ".join(f"(<= 0 {w}) (< {w} {1 << 256})" for w in "xyz") + ")"


def storage():
    # x = transaction original, y = current, z = new. Split on the same
    # guards as the general handler, then compare against the change in
    # refund entitlement used by test_state.metered.
    text = source("frame/fork_gas.zig")
    prices = {k: int(v) for k, v in re.findall(r"pub const (\w+): u64 = (\d+);", text)}
    cold, warm = prices["cold_sload_cost"], prices["warm_access_cost"]
    initial, reset = prices["sstore_set_gas"], prices["sstore_reset_gas"] - cold
    clear = int(re.search(r"if \(hardfork.isAtLeast\(\.LONDON\)\) (\d+) else 15000", text)[1])
    required(text, "if (berlin and is_cold) gas += cold_cost;")
    required(text, "if (current == new) { gas += noop_gas; return .{ .gas = gas, .refund = 0 }; }")
    required(text, "if (current == 0) { refund -= clear_refund; } else if (new == 0) { refund += clear_refund; }")
    required(text, "if (original == current) return .{ .gas = reset_gas, .refund = 0 };")
    gas = f"(ite (= y z) {warm} (ite (= x y) (ite (= x 0) {initial} {reset}) {warm}))"
    refund = f"""(ite (= y z) 0
        (ite (= x y) (ite (= z 0) {clear} 0)
            (+ (ite (= x 0) 0 (ite (= y 0) (- {clear}) (ite (= z 0) {clear} 0)))
               (ite (= x z) (- (ite (= x 0) {initial} {reset}) {warm}) 0))))"""
    expected = "(ite (and (= x y) (distinct y z)) (ite (= x 0) 20000 2900) 100)"
    entitlement = """(+
        (ite (= x 0) 0 (- (ite (= z 0) 4800 0) (ite (= y 0) 4800 0)))
        (ite (and (= x z) (distinct x y)) (ite (= x 0) 19900 2800) 0))"""
    prove("SSTORE warm price and signed refund", f"(and (= {gas} {expected}) (= {refund} {entitlement}))",
          DOMAIN, integer=True)
    prove("SSTORE cold surcharge", f"(= (+ {cold} {gas}) (+ 2100 {expected}))", DOMAIN, integer=True)
    prove("SSTORE extra warm charge", f"(= (+ {cold} {warm} {gas}) (+ 2100 {expected}))",
          DOMAIN, negative=True, integer=True)
    required(source("instructions/handlers_storage.zig"), "(current_value == 0) == (value == 0)")
    fast = f"""(and
        (= {gas} (ite (= y z) {warm} (ite (= x y) {reset} {warm})))
        (= {refund} (ite (or (= y z) (= x y)) 0 (ite (= x z) (- {reset} {warm}) 0)))
        (>= {refund} 0))"""
    prove("SSTORE warm in-place equivalence", fast, f"(and {DOMAIN} (= (= y 0) (= z 0)))", integer=True)
    required(text, "return @min(refund, gas_spent / @as(u64, if (eip3529) 5 else 2));")
    prove("London refund is maximal within cap", """
        (let ((r (ite (<= y (div x 5)) y (div x 5))))
          (and (<= 0 r) (<= r y) (<= (* r 5) x)
               (=> (and (<= z y) (<= (* z 5) x)) (<= z r))))""", DOMAIN, integer=True)


def context():
    ffi = source("evm_c_api.zig")
    handlers = source("instructions/handlers_context.zig")
    required(ffi, "const chain_id = std.math.cast(ChainId, info.chain_id) orelse return error.ChainIdOutOfRange;")
    required(handlers, "@truncate(@as(u256, self.getEvm().get_chain_id()))")
    width = int(re.search(r"chain_id: u(\d+),", ffi)[1])
    scope = "(bvule x (_ bv18446744073709551615 256))"
    prove("CHAINID FFI width", f"(= ((_ zero_extend {256-width}) ((_ extract {width-1} 0) x)) x)", scope)
    prove("CHAINID truncated to u16", "(= ((_ zero_extend 240) ((_ extract 15 0) x)) x)",
          scope, negative=True)
    required(handlers, "std.mem.readInt(u256, &block_info.prev_randao, .big)")
    # Compare a bytewise big-endian read against the FFI word by its bit positions.
    read = "(_ bv0 256)"
    for i in range(31, -1, -1):
        byte = f"((_ zero_extend 248) ((_ extract {8*i+7} {8*i}) x))"
        read = f"(bvor (bvshl {read} (_ bv8 256)) {byte})"
    prove("PREVRANDAO big-endian round trip", f"(= {read} x)")
    # x and y are distinct account balances before the call, z is the
    # admitted transfer. Fees are zero and both post-balances fit a word.
    prove("CALL transfer conservation", f"""
        (let ((sender (- x z)) (recipient (+ y z)))
          (and (>= sender 0) (< recipient {1 << 256}) (= (+ sender recipient) (+ x y))))""",
          f"(and {DOMAIN} (<= z x) (< (+ y z) {1 << 256}))", integer=True)
    prove("self transfer on a single balance", "(= (+ (- x z) z) x)",
          f"(and {DOMAIN} (<= z x))", integer=True)
    prove("self transfer with stale recipient", "(= (+ x z) x)",
          f"(and {DOMAIN} (<= z x))", negative=True, integer=True)


if __name__ == "__main__":
    storage()
    context()
