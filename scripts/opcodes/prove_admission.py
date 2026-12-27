"""Admission, refund and fee models for non-blob transactions."""

import re

from prove_paths import required
from prove_words import prove, source

U256 = 1 << 256
U64 = 1 << 64
WORDS = f"(and (<= 0 x) (< x {U256}) (<= 0 y) (< y {U256}) (<= 0 z) (< z {U256}))"


def upfront(tx):
    # x gas limit, y maximum price, z transferred value. Recover the
    # checked operations in the nonzero-value cap path. No blob charges.
    fields = {"@as(u256, tx.gas_limit)": "x", "max_price": "y", "tx.value": "z"}
    ops = {"mul": "*", "add": "+"}
    formula = []
    branch = tx.split("const max_price = tx.max_fee_per_gas orelse effective_price;", 1)[1]
    required(branch, "if (!tx.disable_balance_check and sender.balance < max_upfront) return error.InsufficientBalance;")
    branch = branch.split("if (!tx.disable_balance_check", 1)[0]
    required(branch, "const max_gas_cost = if (max_price == effective_price) actual_gas_cost")
    required(branch, "const max_gas_and_blob = if (max_blob_fee == 0) max_gas_cost")
    required(branch, "const max_upfront = if (tx.value == 0) max_gas_and_blob")
    for name in ("max_gas_cost", "max_upfront"):
        text = branch.split("const " + name + " =", 1)[1].split(";", 1)[0]
        op, lhs, rhs = re.search(r"std\.math\.(\w+)\(u256, (.*), (\S+)\) catch\s+return error.InsufficientBalance", text).groups()
        expr = f"({ops[op]} {fields[lhs]} {fields[rhs]})"
        formula.append(f"(< {expr} {U256})")
        if name == "max_gas_cost":
            fields["max_gas_and_blob"] = expr
    scope = f"(and {WORDS} (< x {U64}))"
    prove("upfront cap product plus value fits", f"(= (and {' '.join(formula)}) (< (+ (* x y) z) {U256}))",
          scope, nonlinear=True)
    # These are the exact two native cases, not unconstrained SMT inputs.
    for label, cap, value in [("product", U256-1, 0), ("sum", (U256-1)//21_000, 21_000)]:
        exact = f"(and (= x 21000) (= y {cap}) (= z {value}))"
        prove("reject overflowing " + label, f"(not (and {' '.join(formula)}))", exact, nonlinear=True)
        prove("old wrapping " + label, f"(= (mod (+ (* x y) z) {U256}) (+ (* x y) z))",
              exact, negative=True, nonlinear=True)
    prove("reserve covers actual price", """
        (=> (and (<= y z) (< x 18446744073709551616)) (<= (* x y) (* x z)))""",
          WORDS, nonlinear=True)


def pricing(tx):
    required(tx, "if (tx.max_fee_per_gas == null and tx.gas_price < base_fee) return error.MaxFeeBelowBaseFee;")
    required(tx, "if (tx.max_priority_fee_per_gas > max_fee) return error.PriorityFeeExceedsMaxFee;")
    required(tx, "if (max_fee < base_fee) return error.MaxFeeBelowBaseFee;")
    required(tx, "const cap = std.math.add(u256, base_fee, tx.max_priority_fee_per_gas) catch max_fee; return @min(max_fee, cap);")
    # x base fee, y maximum price, z maximum tip.
    scope = f"(and {WORDS} (<= x y) (<= z y))"
    prove("EIP-1559 capped price and tip", f"""
        (let ((cap (ite (< (+ x z) {U256}) (+ x z) y)))
          (let ((paid (ite (< y cap) y cap)))
            (and (<= x paid) (<= paid y) (= (- paid x) (ite (< z (- y x)) z (- y x))))))""",
          scope, integer=True)
    prove("legacy base fee and nonnegative tip", "(= (not (< y x)) (>= (- y x) 0))", WORDS, integer=True)
    prove("old legacy below floor", "(>= (- y x) 0)", "(and (= x 5) (= y 4))", negative=True, integer=True)


def settlement(tx):
    required(tx, "const refund_wei = @as(u256, tx.gas_limit - gas_used) * effective_price;")
    required(tx, "const fee = @as(u256, gas_used) * tip;")
    required(tx, "const next_nonce = std.math.add(u64, sender.nonce, 1) catch return error.NonceOverflow;")
    required(tx, "if (sender.nonce != expected) return error.NonceMismatch;")
    # x gas limit, y final gas used, z effective price. Amounts exclude
    # transferred value, which moves independently on success.
    prove("upfront less refund is final fee", f"""
        (let ((refund (* (- x y) z)) (upfront (* x z)))
          (and (<= 0 refund) (<= refund upfront) (= (- upfront refund) (* y z))))""",
          f"(and {WORDS} (< x {U64}) (<= y x) (< (* x z) {U256}))", nonlinear=True)
    prove("coinbase payment plus base burn", "(= (+ (* x (- y z)) (* x z)) (* x y))",
          f"(and {WORDS} (< x {U64}) (<= z y))", nonlinear=True)
    prove("exact nonce cannot replay after admission", f"(and (< (+ x 1) {U64}) (distinct (+ x 1) y))",
          f"(and (<= 0 x) (< x {U64-1}) (= x y))", integer=True)


if __name__ == "__main__":
    runner = source("tx_runner.zig")
    upfront(runner)
    pricing(runner)
    settlement(runner)
