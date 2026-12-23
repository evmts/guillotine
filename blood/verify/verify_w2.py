#!/usr/bin/env python3
"""Prove the compiled SSTORE price and KECCAK256 word gas with Z3.

The input is the normalized LLVM IR that `verify_ir.py --build` or `prove.py`
writes. The translator, solver and mutation runner come from verify_ir.py. Every
run also mutates the proved code. See W2.md for the assumptions.
"""

from __future__ import annotations

import argparse
import dataclasses
import hashlib
import json
import sys
from pathlib import Path

import verify_ir as v

HERE = Path(__file__).resolve().parent


def price(flags: int) -> int:
    """SSTORE price by the rules of EIP-2200, with the numbers of EIP-2929 and EIP-3529.

    Bits 0..6 of `flags`: original is zero, current is zero, value is zero,
    original == current, current == value, original == value, slot is cold.
    Returns gas | refund added << 16 | refund taken back << 32.
    """
    original_zero, current_zero, value_zero, clean, same, restores, cold = (flags >> bit & 1 for bit in range(7))
    gas, add, sub = 100, 0, 0
    if not same and clean:
        gas = 20000 if original_zero else 2900
        add = 4800 if value_zero and not original_zero else 0
    if not same and not clean:
        if not original_zero:
            sub = 4800 * current_zero
            add = 4800 * value_zero
        if restores:
            add += 20000 - 100 if original_zero else 5000 - 2100 - 100
    return (gas + 2100 * cold) | add << 16 | sub << 32


def table() -> str:
    """`price` as an SMT term over `arg`, one case for each of the 128 inputs."""
    term = v.const(0, 64)
    for flags in range(128):
        term = f"(ite (= arg {v.const(flags, 64)}) {v.const(price(flags), 64)} {term})"
    return term


SPECS = {
    "state_sstore_price": v.Spec(127, table()),
    # The word count is below 2 ** 59 + 1, so 64 bits hold six times it exactly.
    "vm_keccak_gas": v.Spec(2**64 - 1, f"(bvmul (_ bv6 64) {v.SPECS['blood_word_count'].result})"),
}


def verify(module: v.Module, name: str, solver: v.Solver) -> v.Result:
    return v.verify(module, v.production_symbol(module, name), solver, SPECS[name], "fastcc")


def mutate(ir: str, name: str, solver: v.Solver) -> tuple[int, list[str]]:
    return v.mutate(ir, v.production_symbol(v.Module(ir), name), solver, SPECS[name], "fastcc")


def check(ir: str, name: str, solver: v.Solver) -> dict:
    """Proves one function, then requires every mutant to be refuted. Returns the report entry."""
    entry: dict = {"proved": False, "passed": False, "limit": SPECS[name].limit}
    try:
        result = verify(v.Module(ir), name, solver)
        entry.update(dataclasses.asdict(result))
        print(f"{'PROVED' if result.proved else 'REFUTED'} {name} for 0..{SPECS[name].limit}")
        if not result.proved:
            print(f"  {'; '.join(result.reasons)} at input {result.counterexample}")
            return entry
        killed, survived = mutate(ir, name, solver)
        entry["mutants"] = {"killed": killed, "survived": survived}
        entry["passed"] = killed > 0 and not survived
        print(f"  mutants: {killed} refuted, {len(survived)} survived")
        for mutant in survived:
            print(f"  survived: {mutant}")
    except v.Reject as error:
        entry["error"] = str(error)
        print(f"FAIL {name}: {error}", file=sys.stderr)
    return entry


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("ir", type=Path, help="normalized LLVM IR file")
    parser.add_argument("--report", type=Path, required=True, help="write a JSON report")
    parser.add_argument("--pins", type=Path, help="ir_pins.json from prove.py; the IR must have its verify_ir hash")
    parser.add_argument("--z3", default="z3", help="Z3 binary")
    parser.add_argument("--timeout", type=int, default=120, help="seconds per solver query")
    args = parser.parse_args(argv)

    args.report.unlink(missing_ok=True)
    solver = v.Solver(args.z3, args.timeout)
    report: dict = {"passed": False, "functions": {}}
    try:
        data = args.ir.read_bytes()
        report["ir_sha256"] = hashlib.sha256(data).hexdigest()
        report["verifiers"] = v.digest([HERE / "verify_ir.py", HERE / "verify_w2.py"], HERE)
        report["solver"] = v.version(v.tool(args.z3))
        if args.pins:
            pins = json.loads(args.pins.read_text())
            if pins["verify_ir"]["ir_sha256"] != report["ir_sha256"]:
                raise v.Reject("the IR does not match the pins")
        ir = data.decode()
        for name in SPECS:
            report["functions"][name] = check(ir, name, solver)
        report["passed"] = all(entry["passed"] for entry in report["functions"].values())
    except (v.Reject, OSError, KeyError, TypeError, ValueError, v.subprocess.CalledProcessError) as error:
        report["error"] = f"{type(error).__name__}: {error}"
        print(f"FAIL: {report['error']}", file=sys.stderr)
    args.report.write_text(json.dumps(report, indent=2) + "\n")
    return int(not report["passed"])


if __name__ == "__main__":
    sys.exit(main())
