#!/usr/bin/env python3
"""Prove the compiled code deposit price and EIP-150 gas cap with Z3.

The input is the normalized LLVM IR that `prove.py` writes, and `--pins` must
name the pins of that run. The proofs and mutation tests come from verify_w2.py.
See W3.md for the assumptions.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import sys
from pathlib import Path

import verify_w2 as w2
from verify_w2b_ir import using

v = w2.v
HERE = Path(__file__).resolve().parent
# verify_w2b_ir.py supplies `using` and imports verify_words.py.
VERIFIERS = ("verify_ir.py", "verify_words.py", "verify_w2.py", "verify_w2b_ir.py", "verify_w3.py")

MAX = 2**64 - 1
SPECS = {
    # 200 gas per byte of deployed code, or 2 ** 64 - 1 if that does not fit. The 128-bit product is exact.
    "call_deploy_gas": v.Spec(
        MAX,
        "(let ((cost (bvmul ((_ zero_extend 64) arg) (_ bv200 128)))) "
        f"(ite (bvugt cost (_ bv{MAX} 128)) (_ bv{MAX} 64) ((_ extract 63 0) cost)))",
        # The EIP-170 size limit, then the last price that fits and the first that saturates.
        (24576, MAX // 200, MAX // 200 + 1),
    ),
    # EIP-150: all but one 64th, where the 64th is rounded down.
    "call_gas_cap": v.Spec(MAX, "(bvsub arg (bvudiv arg (_ bv64 64)))", (63, 64, 65)),
}


def check(ir: str, solver: v.Solver) -> dict:
    """Proves every function and requires its mutants to be refuted. Returns the report entries."""
    with using(w2, SPECS):
        return {name: w2.check(ir, name, solver) for name in SPECS}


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
        # The capture compares inlinable copies with the linked definition only for these names.
        if missing := sorted(SPECS.keys() - set(v.PROOF_TARGETS)):
            raise v.Reject(f"PROOF_TARGETS in verify_ir.py lacks {', '.join(missing)}")
        report["functions"] = check(data.decode(), v.Solver(args.z3, args.timeout))
        report["passed"] = all(entry["passed"] for entry in report["functions"].values())
    except (v.Reject, OSError, KeyError, TypeError, ValueError, v.subprocess.CalledProcessError) as error:
        report["error"] = f"{type(error).__name__}: {error}"
        print(f"FAIL: {report['error']}", file=sys.stderr)
    args.report.write_text(json.dumps(report, indent=2) + "\n")
    return int(not report["passed"])


if __name__ == "__main__":
    sys.exit(main())
