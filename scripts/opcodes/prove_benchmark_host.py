"""Model empty-call refunds and the ContractCalls fixture's warm writes."""

import json
import re

from prove_paths import required
from prove_words import ROOT, prove, source


def empty():
    system = source("instructions/handlers_system.zig")
    branch = system.split("if (extra.target == .empty_non_precompile and value == 0 and", 1)[1]
    fragment = branch.split("return dispatch_next.nextInstruction", 1)[0]
    required(fragment, "const forwarded = try computeForwardedGas(self, opcode, gas_param);")
    required(fragment, "if (!chargeGas(self, forwarded))")
    required(fragment, "evm.clear_return_data(); const returned = std.math.cast(FrameType.GasType, forwarded)")
    required(fragment, "self.gas_remaining += returned;")
    required(fragment, "self.stack.push_unsafe(1);")
    required(source("evm.zig"), "pub fn clear_return_data(self: *Self) void { self.return_data = null;")
    required(system, "return @min(requested, available - available / 64);")
    # x is gas after setup and access charges, y the requested amount
    # and z a byte index within the output window. No value or stipend.
    domain = f"(and (<= 0 x) (< x {1<<64}) (<= 0 y) (< y {1<<256}) (<= 0 z))"
    claim = """
        (let ((cap (- x (div x 64))) (returned_length 0))
          (let ((sent (ite (> y cap) cap y)))
            (and (<= 0 (- x sent)) (= (+ (- x sent) sent) x)
                 (not (< z returned_length)))))"""
    prove("empty call returns gas and copies no bytes", claim, domain, integer=True)
    prove("empty call omits gas refund", claim.replace("(+ (- x sent) sent)", "(- x sent)"),
          domain, integer=True, negative=True)
    prove("old identity return data remains", claim.replace("(returned_length 0)", "(returned_length 32)"),
          domain, integer=True, negative=True)


def workload():
    manifest = json.loads((ROOT.parent / "bench/rust-suite/fixtures/manifest.json").read_text())
    baseline, = [row["expected_gas_used"] for row in manifest if row["name"] == "contractcalls"]
    prices = source("frame/fork_gas.zig")
    table = {key: int(value) for key, value in re.findall(r"pub const (\w+): u64 = (\d+);", prices)}
    reset = table["sstore_reset_gas"] - table["cold_sload_cost"]
    noop, create = table["warm_access_cost"], table["sstore_set_gas"]
    # x is the initial target slot, y the target address in caller storage,
    # z selects simulation or commit. A second successful call must see the
    # original value after simulation and 100 after a commit. The write is
    # warm because the first getter has read this same target slot.
    domain = f"(and (<= 0 x) (< x {1<<224}) (<= 0 y) (< y {1<<160}) (<= 0 z 1))"
    prove("ContractCalls warm-write deltas", f"""
        (let ((write (ite (= x 100) {noop} (ite (= x 0) {create} {reset}))))
          (= (+ {baseline-reset} write)
             (ite (= x 0) 51922 (ite (= x 100) 32022 34822))))""", domain, integer=True)
    claim = f"""
        (let ((next (ite (= z 1) 100 x)) (first (+ x 100 y)))
          (and (< first {1<<256})
               (= (+ next 100 y) (ite (= z 1) (+ y 200) first))))"""
    prove("ContractCalls repeated result after simulation or commit", claim, domain, integer=True)
    prove("simulation leaks the stored value", claim.replace("(ite (= z 1) 100 x)", "100"),
          domain, integer=True, negative=True)


if __name__ == "__main__":
    empty()
    workload()
