"""Z3 checks for the Cancun call family. Models and exclusions in README.md."""

import re

from prove_paths import required
from prove_words import prove, source


def frames(system, evm):
    # Recover owner and caller from the general handler's parameter builder
    # and the actual execute_frame sites. x = enclosing address, y = callee,
    # z = enclosing sender. All include coincident addresses.
    bindings = {"self.contract_address": "x", "addr": "y", "self.caller": "z"}
    for kind, owner, caller in [("Call", "y", "x"), ("Callcode", "x", "x"), ("Delegatecall", "x", "z")]:
        params = system.split("." + kind.lower() + " => .{ .", 1)[1].split("} },", 1)[0]
        fields = {"params." + name: bindings[value] for name, value in
                  re.findall(r"\.(to|caller|context_address) = ([\w.]+),", params)}
        site = evm.split("fn execute" + kind + "(", 1)[1].split("self.execute_frame(", 1)[1]
        args = [part.strip() for part in site.split(",", 5)]
        if args[:3] != ["code", "params.input", "params.gas"]:
            raise ValueError("review frame signature")
        actual_owner, actual_caller = (fields[arg] for arg in args[3:5])
        prove(kind.upper() + " frame and sender",
              f"(and (= {actual_owner} {owner}) (= {actual_caller} {caller}))")
        if kind == "Delegatecall":
            prove("DELEGATECALL using implementation storage", f"(= y {owner})", negative=True)
    required(evm, "if (result.success) { self.database.commit_to_depth(database_depth);")
    required(evm, "self.journal.revert_to_snapshot(journal_mark); self.database.revert_to_depth(database_depth);")
    # x, y are success flags for enclosing and nested calls. z is a prior
    # scalar value. Model snapshot restoration for an arbitrary write W,
    # encoded as z+1 to distinguish the selected version even at word max.
    prove("two-level snapshot selection", """
        (let ((w (+ z 1)))
          (let ((post (ite (= y 1) w z)))
            (= (ite (= x 1) post z) (ite (= (+ x y) 2) w z))))""",
          "(and (<= 0 x) (<= x 1) (<= 0 y) (<= y 1))", integer=True)


def charging(system):
    required(system, "return @min(requested, available - available / 64);")
    required(system, "if (gas_param > std.math.maxInt(u64)) std.math.maxInt(u64) else @intCast(gas_param);")
    # x available gas, y requested gas. Show that every admissible
    # alternative z is bounded by the forwarded amount.
    limit = (1 << 64) - 1
    domain = f"(and (<= 0 x) (<= x {limit}) (<= 0 y) (< y {1 << 256}) (<= 0 z))"
    prove("EIP-150 maximal forwarded gas", f"""
        (let ((c (- x (div x 64))) (r (ite (> y {limit}) {limit} y)))
          (let ((f (ite (< r c) r c)))
            (and (<= 0 f) (<= f y) (>= (- x f) (div x 64))
                 (=> (and (<= z y) (>= (- x z) (div x 64))) (<= z f)))))""", domain, integer=True)
    required(system, "const stipend: u64 = if (value != 0) GasConstants.CallStipend else 0;")
    required(system, ".gas = forwarded + stipend,")
    # The 9000 transfer charge was paid before x became available.
    prove("CALL value stipend fits gas budget", f"""
        (=> (and (<= x {limit-9000}) (<= z (- x (div x 64))))
            (and (>= (+ z 2300) 2300) (<= (+ z 2300) {limit}) (<= (+ z 2300) (+ x 9000))))""",
          domain, integer=True)
    prices = source("frame/fork_gas.zig")
    warm, cold = [int(re.search("pub const " + key + r": u64 = (\d+);", prices)[1])
                  for key in ("warm_access_cost", "cold_account_access_cost")]
    required(system, "access_cost -| fork_gas.warm_access_cost")
    prove("cold access after warm precharge",
          f"(= (>= (- x {warm}) {max(cold-warm, 0)}) (>= x 2600))", "(>= x 0)", integer=True)
    prove("retry as warm after cold OOG", f"(= (>= x {warm}) (>= x 2600))", "(>= x 0)",
          negative=True, integer=True)


def ranges(system):
    required(system, "const copy_len: usize = @min(@as(usize, @intCast(output_size)), result.output.len);")
    prove("CALL output writes intersection", """
        (= (< z (ite (< x y) x y)) (and (< z x) (< z y)))""",
          "(and (>= x 0) (>= y 0) (>= z 0))", integer=True)
    context = source("instructions/handlers_context.zig")
    required(context, "const read_end = std.math.add(u256, offset, length) catch {")
    required(context, "if (@as(u256, offset) > return_data.len or read_end > return_data.len)")
    required(context, "if (sp[1] <= ret_len)")
    # x offset, y length, z buffer length. Checked addition is modeled
    # without wrapping. The independent bound uses remaining capacity.
    limit = 1 << 256
    valid = "(and (<= x z) (<= y (- z x)))"
    domain = f"(and (<= 0 x) (< x {limit}) (<= 0 y) (< y {limit}) (<= 0 z) (< z {1 << 64}))"
    prove("EIP-211 checked range", f"(= (and (< (+ x y) {limit}) (<= x z) (<= (+ x y) z)) {valid})",
          domain, integer=True)
    prove("RETURNDATACOPY empty shortcut", f"(=> (= y 0) (= (<= x z) {valid}))", domain, integer=True)
    prove("unchecked zero-size offset", f"(=> (= y 0) {valid})", domain, negative=True, integer=True)


if __name__ == "__main__":
    handlers = source("instructions/handlers_system.zig")
    frames(handlers, source("evm.zig"))
    charging(handlers)
    ranges(handlers)
