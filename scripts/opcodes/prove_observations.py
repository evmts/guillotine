"""Fallthrough trace boundaries, prepaid gas, and nonzero slot export."""

import re

from prove_paths import required
from prove_words import prove, source


def traces():
    tracer = source("tracer/tracer.zig")
    required(tracer, "if (pc >= bytecode.len) { fc.prepaid = prepaid_before + block_gas; return; }")
    required(tracer, "while (k < covered and pc < bytecode.len) : (k += 1) { const op = bytecode[pc];")
    required(tracer, "var next_pc: usize = pc + 1 + width;")
    required(tracer, "fc.pc = @intCast(@min(next_pc, std.math.maxInt(u32)));")
    required(source("preprocessor/dispatch.zig"), """
        if (pc >= code.len) {
            items.appendAssumeCapacity(.{ .opcode_handler = opcode_handlers.*[@backingInt(Opcode.STOP)] });
            break :exit .{ .closed = pc };
        }""")
    # x PC of the instruction, y contract length, z immediate width.
    domain = "(and (<= 0 x) (< x y) (<= y 24576) (<= 0 z 32))"
    prove("straight-line capture stops after complete or short terminal immediate", """
        (let ((next (+ x 1 z)))
          (and (< x next 4294967296)
               (= (< next y) (> (- y x 1) z))))""", domain, integer=True)
    prove("capturing implicit STOP", "(= (<= (+ x 1 z) y) (> (- y x 1) z))",
          domain, integer=True, negative=True)
    required(tracer, "fc.prepaid = (prepaid_before + block_gas) -| static_total;")
    required(tracer, "gas -= @intCast(static); static_total += static;")
    # For a fully prepaid static span, x is the frame balance after
    # prepayment, y the prepaid sum, z charged by the captured prefix.
    prove("static trace prefix agrees with residual prepaid gas", """
        (let ((remaining (ite (> y z) (- y z) 0)))
          (= (- (+ x y) z) (+ x remaining)))""",
          "(and (<= 0 x 10000000) (<= 0 z y 4294967295))", integer=True)


def dumps():
    evm = source("evm.zig")
    api = source("evm_c_api.zig")
    if "std.debug.print(" in evm:
        raise ValueError("unexpected direct printing in the EVM")
    required(source("log.zig"), "pub fn debug(comptime format: []const u8, args: anytype) void { _ = format; _ = args; }")
    required(evm, "const value = try self.database.get_storage(addr.bytes, slot); "
                  "if (value != 0) try storage.put(slot, value);")
    # For one key of a touched non-empty account, x is its key, y
    # its stored value. Missing storage entries read back as zero.
    block = api.split("fn dumpState(instance:", 1)[1].split("export fn guillotine_dump_state", 1)[0]
    writes = re.findall(r"std\.mem\.writeInt\(u256, &(keys|values)\[s\], slot\.(key|value)_ptr\.\*, \.big\);", block)
    if len(writes) != 2:
        raise ValueError("unexpected slot serialization")
    fields = {name: {"key": "x", "value": "y"}[field] for name, field in writes}
    zero = "(_ bv0 256)"
    claim = f"""(let ((present (distinct y {zero})))
        (and (=> present (= {fields['keys']} x))
             (= (ite present {fields['values']} {zero}) y)))"""
    prove("nonzero slot export and zero elision", claim)
    prove("swapping exported keys and values", f"(=> (distinct y {zero}) (= x y))", negative=True)


if __name__ == "__main__":
    traces()
    dumps()
