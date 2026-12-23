#!/usr/bin/env python3
"""Prove the compiled EIP-3529 refund cap and EIP-7623 calldata floor with Z3.

The input is the normalized LLVM IR that `prove.py` writes, and `--pins` must
name the pins of that run. The proofs and mutation tests come from verify_w2.py.
See W4.md for the assumptions.
"""

from __future__ import annotations

import argparse
import contextlib
import hashlib
import json
import re
import sys
from pathlib import Path

import verify_w2 as w2
from verify_w2b_ir import using

v = w2.v
HERE = Path(__file__).resolve().parent
# verify_w2b_ir.py supplies `using` and imports verify_words.py.
VERIFIERS = ("verify_ir.py", "verify_words.py", "verify_w2.py", "verify_w2b_ir.py", "verify_w4.py")

MAX = 2**64 - 1
LAST_SUM = (MAX - 21000) // 10
LAST_PRODUCT = MAX // 10
SPECS = {
    # EIP-3529: at most a fifth of the gas used, rounded down.
    "tx_refund_cap": v.Spec(MAX, "(bvudiv arg (_ bv5 64))", (4, 5, 6)),
    # EIP-7623: 21000 plus 10 per token, or 2 ** 64 - 1 if that does not fit. The 128-bit sum is exact.
    "tx_data_floor": v.Spec(
        MAX,
        "(let ((floor (bvadd (_ bv21000 128) (bvmul ((_ zero_extend 64) arg) (_ bv10 128))))) "
        f"(ite (bvugt floor (_ bv{MAX} 128)) (_ bv{MAX} 64) ((_ extract 63 0) floor)))",
        # Both sides of the inputs where the sum, and then the product, stop fitting.
        (LAST_SUM, LAST_SUM + 1, LAST_PRODUCT, LAST_PRODUCT + 1),
    ),
}

shared_mutants = v.mutants


def mutants(line: str) -> str | None:
    """Extends the shared mutations with division by a constant, all that `tx_refund_cap` does."""
    if match := re.search(rf"= udiv (?:exact )?(i\d+ {v.OPERAND}), (\d+)", line):
        return f"{line[: match.start()]}= udiv {match.group(1)}, {int(match.group(3)) + 1}{line[match.end() :]}"
    return shared_mutants(line)


@contextlib.contextmanager
def setup():
    """Points the shared verifiers at these specifications and mutations, then restores them."""
    v.mutants = mutants
    try:
        with using(w2, SPECS):
            yield
    finally:
        v.mutants = shared_mutants


def check(ir: str, solver: v.Solver) -> dict:
    """Proves every function and requires its mutants to be refuted. Returns the report entries."""
    with setup():
        return {name: w2.check(ir, name, solver) for name in SPECS}


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("ir", type=Path, help="normalized LLVM IR file")
    parser.add_argument("--pins", type=Path, required=True, help="ir_pins.json from prove.py for the same IR")
    parser.add_argument("--report", type=Path, required=True, help="write a JSON report")
    parser.add_argument("--z3", default="z3", help="Z3 binary")
    parser.add_argument("--timeout", type=int, default=120, help="seconds per solver query")
    args = parser.parse_args(argv)
    if args.report.resolve() in (args.ir.resolve(), args.pins.resolve()):
        parser.error("--report would overwrite an input")

    # Removed first, so that no failure can leave an earlier pass behind.
    args.report.unlink(missing_ok=True)
    report: dict = {"passed": False, "functions": {}}
    try:
        data = args.ir.read_bytes()
        report["ir_sha256"] = hashlib.sha256(data).hexdigest()
        report["verifiers"] = v.digest([HERE / name for name in VERIFIERS], HERE)
        report["solver"] = v.version(v.tool(args.z3))
        pins = json.loads(args.pins.read_text())
        if pins["verify_ir"]["ir_sha256"] != report["ir_sha256"]:
            raise v.Reject("the IR does not match the pins")
        # The capture compares inlinable copies with the linked definition only for these names,
        # so the names must also have been in the verify_ir.py that captured this IR.
        if missing := sorted(SPECS.keys() - set(v.PROOF_TARGETS)):
            raise v.Reject(f"PROOF_TARGETS in verify_ir.py lacks {', '.join(missing)}")
        if pins["verifiers"]["verify_ir.py"] != report["verifiers"]["verify_ir.py"]:
            raise v.Reject("verify_ir.py changed since the IR was captured; run prove.py again")
        report["functions"] = check(data.decode(), v.Solver(args.z3, args.timeout))
        report["passed"] = all(entry["passed"] for entry in report["functions"].values())
    except (v.Reject, OSError, KeyError, TypeError, ValueError, v.subprocess.CalledProcessError) as error:
        report["error"] = f"{type(error).__name__}: {error}"
        print(f"FAIL: {report['error']}", file=sys.stderr)
    args.report.write_text(json.dumps(report, indent=2) + "\n")
    return int(not report["passed"])


if __name__ == "__main__":
    sys.exit(main())
