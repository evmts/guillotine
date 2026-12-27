"""Shanghai to Osaka default fork models."""

import re

from prove_paths import required
from prove_words import prove, source


def gates(eips):
    # Check two separate tables for every supported fork and every opcode
    # added there. All entries below are C ABI ids, not Zig enum ordinals.
    data = source("opcodes/opcode_data.zig")
    ffi = source("evm_c_api.zig").split("switch (hardfork_id) {", 1)[1].split("else =>", 1)[0]
    abi = {name: int(n) for n, name in re.findall(r"(\d+) => createBoxOnLargeStack\(\.(\w+), info\)", ffi)}
    ids = {"shanghai": 15, "cancun": 16, "prague": 17, "osaka": 18}
    rules = {}
    codes = {}
    previous = "merge"
    for name in ids:
        entries = re.search("const " + name + " = " + previous + r" \+\+ \[_\]u16\{([^}]*)\}", eips)
        number = abi["mainnet" if name == "osaka" else name]
        for item in re.findall(r"\d+", entries[1]):
            rules.setdefault(int(item), number)
        opcodes = re.search("const " + name.upper() + r"_OPCODES = \[_\]u8\{([^}]*)\}", data)
        if opcodes:
            for item in re.findall(r"0x[\da-f]+", opcodes[1]):
                codes.setdefault(int(item, 16), number)
        previous = name
    for opcode, eip, activation in [(0x5F, 3855, 15), (0x49, 4844, 16), (0x4A, 7516, 16),
                                    (0x5C, 1153, 16), (0x5D, 1153, 16), (0x5E, 5656, 16),
                                    (0x1E, 7939, 18)]:
        claim = f"(= (>= x {rules[eip]}) (>= x {codes[opcode]}) (>= x {activation}))"
        prove(f"opcode {opcode:#x} and EIP-{eip}", claim, "(and (<= 0 x) (<= x 18))", integer=True)
    return rules


def clz():
    required(source("core/verified_ops.zig"), "pub inline fn clzFast(value: u256) u256 { return @as(u256, @clz(value)); }")
    # A high-to-low scan must leave a set bit in the most significant
    # position after normalization and no earlier bit may be set.
    count = "(_ bv256 256)"
    for bit in range(256):
        count = f"(ite (= ((_ extract {bit} {bit}) x) #b1) (_ bv{255-bit} 256) {count})"
    prove("CLZ normalization", f"""
        (let ((n {count}))
          (ite (= x (_ bv0 256)) (= n (_ bv256 256))
            (and (bvult n (_ bv256 256))
                 (= (bvlshr x (bvsub (_ bv255 256) n)) (_ bv1 256)))))""")


def floor(eips, evm, rules):
    required(eips, "return base +| (calldata_tokens *| GasConstants.TxDataFloorTokenGas);")
    required(evm, "if (gas_consumed < preflight.floor_gas_cost) { gas_consumed = preflight.floor_gas_cost;")
    # x tokens, y gas after refund, z fork. The admitted transaction's
    # limit bounds both terms. Exclude saturation beyond the u64 limit.
    scope = f"(and (<= 0 x) (< (+ 21000 (* 10 x)) {1 << 64}) (<= 21000 y) (< y {1 << 64}) (<= 15 z) (<= z 18))"
    prove("EIP-7623 floor after refund", f"""
        (let ((floor (ite (>= z {rules[7623]}) (+ 21000 (* 10 x)) 0)))
          (let ((paid (ite (< y floor) floor y)))
            (and (>= paid y) (< paid {1 << 64}) (= (- paid y)
              (ite (and (>= z 17) (> (* 10 x) (- y 21000))) (- (* 10 x) (- y 21000)) 0)))))""",
          scope, integer=True)
    prove("unconditional floor before Prague", "(>= y (+ 21000 (* 10 x)))",
          f"(and {scope} (< z 17))", negative=True, integer=True)


def destruction(eips, evm, rules):
    required(evm, "if (created_in_tx or (comptime !config.eips.is_eip_active(6780)))")
    required(eips, "if (account.balance > 0 and !contract_address.equals(recipient))")
    # x fork, y creation in this transaction, z own-beneficiary balance.
    scope = f"(and (<= 15 x) (<= x 18) (<= 0 y) (<= y 1) (<= 0 z) (< z {1 << 256}))"
    prove("SELFDESTRUCT retention and self balance", f"""
        (let ((erase (or (= y 1) (< x {rules[6780]}))))
          (and (= (not erase) (and (>= x 16) (= y 0)))
               (= (ite erase 0 z) (ite (and (>= x 16) (= y 0)) z 0))))""", scope, integer=True)
    prove("ignoring same-transaction creation", "(= (< x 16) (or (= y 1) (< x 16)))", scope,
          negative=True, integer=True)
    required(evm, "self.database.clear_transient_storage();")
    storage = source("instructions/handlers_storage.zig")
    required(storage, "const slot = s.tos; const value = s.sp[1];")
    required(storage, "database.set_transient_storage(self.contract_address.bytes, slot, value)")
    required(storage, "database.get_transient_storage(self.contract_address.bytes, s.tos)")
    # x previous value, y new value, z two flags packed as owner match
    # (bit 0) and child success (bit 1). Unrelated high bits are free.
    prove("transient visibility after frame exit", """
        (let ((staged (ite (= ((_ extract 0 0) z) #b1) y x)))
          (= (ite (= ((_ extract 1 1) z) #b1) staged x)
             (ite (= ((_ extract 1 0) z) #b11) y x)))""")


if __name__ == "__main__":
    eips = source("eips_and_hardforks/eips.zig")
    evm = source("evm.zig")
    rules = gates(eips)
    clz()
    floor(eips, evm, rules)
    destruction(eips, evm, rules)
