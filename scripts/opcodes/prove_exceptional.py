"""Frame error classification through the EVMC v12 result boundary."""

import re

from prove_paths import required
from prove_words import prove, source


# EVMC v12 status corresponding to each Zig frame error. A read past the
# return-data buffer can surface under either of two internal errors.
EXPECTED = {
    "OutOfGas": 3, "InvalidOpcode": 4, "UndefinedOpcode": 5, "StackOverflow": 6,
    "StackUnderflow": 7, "InvalidJump": 8, "OutOfBounds": 9,
    "ReturnDataNotAvailable": 9, "WriteProtection": 11, "AllocationError": -3,
}


def table(values):
    expr = "(- 100)"
    for i, value in enumerate(values):
        number = str(value) if value >= 0 else f"(- {-value})"
        expr = f"(ite (= x {i}) {number} {expr})"
    return expr


def statuses():
    evm = source("evm.zig")
    api = source("evmc_c_api.zig")
    result = source("frame/call_result.zig")
    enums = source("evmc_types.zig").split("pub const EvmcStatusCode = enum(c_int) {", 1)[1].split("};", 1)[0]
    codes = {key: int(n) for key, n in re.findall(r"(\w+) = (-?\d+),", enums)}
    block = evm.split("fn handleFrameHalt(", 1)[1].split("else => .failure,", 1)[0]
    reasons = {}
    for group, reason in re.findall(r"((?:error\.\w+, )*error\.\w+) => \.(\w+),", block):
        for error in re.findall(r"error\.(\w+)", group):
            reasons[error] = reason
    if reasons.keys() != EXPECTED.keys():
        raise ValueError(("unreviewed halt classification", reasons))
    selector = api.split("fn statusFromCallResult(", 1)[1].split("};", 1)[0]
    selected = dict(re.findall(r"\.(\w+) => \.(\w+),", selector))
    actual = [codes[selected[reasons[error]]] for error in EXPECTED]
    required(evm, "var failure = CallResult.failedWithReason(0, reason);")
    required(result, "reverted: bool = false,")
    required(result, "return Self{ .success = false, .gas_left = gas_left, .output = &.{}, .halt_reason = reason };")
    required(selector, "if (call_res.success) return .success; if (call_res.reverted) return .revert;")
    required(api, ".gas_left = if (status == .success or status == .revert) @intCast(call_res.gas_left) else 0,")
    required(api, ".gas_refund = if (status == .success) gas_refund else 0,")
    required(result, "return Self{ .success = false, .gas_left = gas_left, .output = revert_data, .reverted = true };")
    domain = f"(and (<= 0 x) (< x {len(actual)}) (<= 0 y 9223372036854775807))"
    success, revert = codes["success"], codes["revert"]
    prove("EVMC exceptional status, gas and refund", f"""
        (let ((status {table(actual)}))
          (and (= status {table(EXPECTED.values())})
               (distinct status {success} {revert})
               (= (ite (or (= status {success}) (= status {revert})) y 0) 0)
               (= (ite (= status {success}) z 0) 0)))""", domain, integer=True)
    prove("zero gas cannot identify an exceptional halt",
          f"(= (ite (= y 0) {table(actual)} {revert}) {revert})", domain, negative=True, integer=True)
    # x caller gas after the call's overhead, y forwarded, z spent
    # before REVERT. Both branches return zero status and empty output.
    prove("exception burns exactly the gas a revert could return", """
        (let ((after_halt (- x y)) (after_revert (+ (- x y) (- y z))))
          (and (<= 0 after_halt after_revert x)
               (= (= after_halt after_revert) (= y z))
               (= (- after_revert after_halt) (- y z))))""",
          "(<= 0 z y x 9223372036854775807)", integer=True)


if __name__ == "__main__":
    statuses()
