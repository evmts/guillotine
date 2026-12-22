#!/usr/bin/env python3
"""Prove the compiled LOG data gas, BLOCKHASH distance and address mask with Z3.

The input is the normalized LLVM IR that `prove.py` writes, and `--pins` must
name the pins of that run. The proofs and mutation tests come from verify_w2.py
and verify_words.py. See W2B.md for the assumptions.
"""

from __future__ import annotations

import argparse
import contextlib
import hashlib
import json
import sys
from pathlib import Path

import verify_w2 as w2
import verify_words as words

v = w2.v
HERE = Path(__file__).resolve().parent
VERIFIERS = ("verify_ir.py", "verify_words.py", "verify_w2.py", "verify_w2b_ir.py")

SCALARS = {
    # LOG costs 8 gas per byte of data. VM_MEMORY_MAX bounds the size.
    "ctx_log_data_gas": v.Spec(0xFFFFFF, "(bvmul (_ bv8 64) arg)"),
    # The index of a block hash, newest first, or 256 if BLOCKHASH cannot see the block.
    "ctx_block_distance": v.Spec(
        2**64 - 1,
        "(ite (and (bvuge arg (_ bv1 64)) (bvule arg (_ bv256 64))) (bvsub arg (_ bv1 64)) (_ bv256 64))",
        (2, 255, 256, 257, 258),
    ),
}
WORDS = {"state_address": words.Spec(1, 256, f"(bvand a (_ bv{2**160 - 1} 256))")}


@contextlib.contextmanager
def using(module, specs: dict):
    """Points a verifier module at these specifications, then restores its own."""
    saved, module.SPECS = module.SPECS, specs
    try:
        yield
    finally:
        module.SPECS = saved


def check(ir: str, solver: v.Solver) -> dict:
    """Proves every function and requires its mutants to be refuted. Returns the report entries."""
    entries = {}
    with using(w2, SCALARS):
        for name in SCALARS:
            entries[name] = w2.check(ir, name, solver)
    with using(words, WORDS):
        module = words.load(ir)
        for name in WORDS:
            entries[name] = words.check(module, name, solver, mutants=True)
    return entries


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("ir", type=Path, help="normalized LLVM IR file")
    parser.add_argument("--pins", type=Path, required=True, help="ir_pins.json from prove.py for the same IR")
    parser.add_argument("--report", type=Path, required=True, help="write a JSON report")
    parser.add_argument("--z3", default="z3", help="Z3 binary")
    parser.add_argument("--timeout", type=int, default=120, help="seconds per solver query")
    args = parser.parse_args(argv)

    args.report.unlink(missing_ok=True)
    report: dict = {"passed": False, "functions": {}}
    try:
        data = args.ir.read_bytes()
        report["ir_sha256"] = hashlib.sha256(data).hexdigest()
        report["verifiers"] = v.digest([HERE / name for name in VERIFIERS], HERE)
        report["solver"] = v.version(v.tool(args.z3))
        if json.loads(args.pins.read_text())["verify_ir"]["ir_sha256"] != report["ir_sha256"]:
            raise v.Reject("the IR does not match the pins")
        report["functions"] = check(data.decode(), v.Solver(args.z3, args.timeout))
        report["passed"] = all(entry["passed"] for entry in report["functions"].values())
    except (v.Reject, OSError, KeyError, TypeError, ValueError, v.subprocess.CalledProcessError) as error:
        report["error"] = f"{type(error).__name__}: {error}"
        print(f"FAIL: {report['error']}", file=sys.stderr)
    args.report.write_text(json.dumps(report, indent=2) + "\n")
    return int(not report["passed"])


if __name__ == "__main__":
    sys.exit(main())
