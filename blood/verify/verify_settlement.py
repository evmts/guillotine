#!/usr/bin/env python3
"""Prove the compiled transaction gas settlement, `tx_settle_gas`, with Z3.

The input is the normalized LLVM IR that `prove.py` writes, with the pins and the
captured modules of the same run. verify_ir.py translates everything except the
three-field return value, which this file adds. See SETTLEMENT.md for the
assumptions.
"""

from __future__ import annotations

import argparse
import contextlib
import dataclasses
import hashlib
import json
import re
import sys
from pathlib import Path
from typing import NamedTuple

import verify_ir as v

HERE = Path(__file__).resolve().parent
VERIFIERS = ("verify_ir.py", "verify_settlement.py")
TARGET = "tx_settle_gas"
# The functions whose inlinable copies are compared with the linked definitions.
COMPARED = (TARGET, "tx_refund_cap")

TRIPLE = "{ i64, i64, i64 }"
TRIPLE_RE = re.escape(TRIPLE)

# In parameter order and in return field order.
INPUTS = ("in_limit", "in_left", "in_refund", "in_floor")
OUTPUTS = ("used", "left", "refund")

# The settlement rules as definitions. No subtraction here can wrap.
DEFINITIONS = """\
(define-fun spent () (_ BitVec 64) (ite (bvult in_left in_limit) (bvsub in_limit in_left) (_ bv0 64)))
(define-fun cap () (_ BitVec 64) (bvudiv spent (_ bv5 64)))
(define-fun want_refund () (_ BitVec 64) (ite (bvult in_refund cap) in_refund cap))
(define-fun net () (_ BitVec 64) (bvsub spent want_refund))
(define-fun charged () (_ BitVec 64) (ite (bvult net in_floor) in_floor net))
(define-fun want_used () (_ BitVec 64) (ite (bvult charged in_limit) charged in_limit))
(define-fun want_left () (_ BitVec 64) (bvsub in_limit want_used))"""


def wide(term: str) -> str:
    """Extends to 68 bits, where every sum and product below is exact."""
    return f"((_ zero_extend 4) {term})"


FIVE_REFUNDS = f"(bvmul (_ bv5 68) {wide('refund')})"
USED_AND_REFUND = f"(bvadd {wide('used')} {wide('refund')})"

PROPERTIES = {
    "gas_used is exact": "(= used want_used)",
    "gas_left is exact": "(= left want_left)",
    "refund_applied is exact": "(= refund want_refund)",
    # These use only `spent` from the definitions, and no division. Together they allow one result.
    "gas_used + gas_left is the gas limit": f"(= (bvadd {wide('used')} {wide('left')}) {wide('in_limit')})",
    "the refund is at most the counter": "(bvule refund in_refund)",
    "the refund is at most a fifth of the gas spent": f"(bvule {FIVE_REFUNDS} {wide('spent')})",
    "the refund is the largest allowed": (
        f"(or (= refund in_refund) (bvugt (bvadd {FIVE_REFUNDS} (_ bv5 68)) {wide('spent')}))"
    ),
    "gas_used is at least a floor within the limit": "(=> (bvule in_floor in_limit) (bvuge used in_floor))",
    "gas_used is the limit if the floor is above it": "(=> (bvugt in_floor in_limit) (= used in_limit))",
    "gas_used above the floor is the gas spent less the refund": (
        f"(=> (bvugt used in_floor) (= {USED_AND_REFUND} {wide('spent')}))"
    ),
    "gas_used is at least the gas spent less the refund": f"(bvuge {USED_AND_REFUND} {wide('spent')})",
}

# False claims. The encoding must refute each one, or `unsat` could be vacuous.
FALSE_CLAIMS = (
    "(= used (bvadd want_used (_ bv1 64)))",
    "(= left (bvadd want_left (_ bv1 64)))",
    "(= refund (bvadd want_refund (_ bv1 64)))",
    "(bvuge used in_floor)",
    "(= refund in_refund)",
    "(= refund cap)",
    "(= used net)",
    "(= used in_limit)",
)


class Triple(NamedTuple):
    """A three-field value. Its length is 1, so the shared encoder takes it for neither a scalar nor a pair."""

    values: tuple[v.Value, v.Value, v.Value]


class Module(v.Module):
    """Also parses functions that return three 64-bit fields."""

    def parse(self, header: str, body: list[str]) -> v.Function:
        if f" {TRIPLE} @" not in header:
            return super().parse(header, body)
        # The shared parser checks the rest of the header.
        fn = super().parse(header.replace(f" {TRIPLE} @", " i64 @", 1), body)
        if fn.ranges:
            raise v.Reject(f"unsupported header: {header}")
        return dataclasses.replace(fn, result=TRIPLE)


class Encoder(v.Encoder):
    """Also models `insertvalue` and `ret` of three 64-bit fields. Any other use of one is unmodelled."""

    def function(self, name, args, convention="ccc"):
        if self.stack and self.module.function(name).result == TRIPLE:
            raise v.Reject(f"call of @{name}, which returns three fields")
        return super().function(name, args, convention)

    def triple(self, env: dict, name: str) -> Triple:
        found = env.get(name)
        if not isinstance(found, Triple):
            raise v.Reject(f"%{name} is not a defined {TRIPLE}")
        return found

    def terminator(self, fn, block, line, env, edges, returns) -> None:
        match = re.fullmatch(rf"ret {TRIPLE_RE} %({v.NAME})", line)
        if not match:
            super().terminator(fn, block, line, env, edges, returns)
            return
        if fn.result != TRIPLE:
            raise v.Reject(f"return type does not match the header: {line}")
        values = self.triple(env, match.group(1)).values
        self.fail_if("returns poison", v.any_of([poison for _, _, poison in values]))
        returns.append((self.path, values))

    def expression(self, rhs, env, incoming, preds):
        match = re.fullmatch(rf"insertvalue {TRIPLE_RE} (?:poison|%({v.NAME})), i64 {v.OPERAND}, ([012])", rhs)
        if not match:
            return super().expression(rhs, env, incoming, preds)
        base = match.group(1)
        values = list(self.triple(env, base).values) if base else [(64, v.const(0, 64), "true")] * 3
        values[int(match.group(3))] = self.value(env, match.group(2), 64)
        return Triple(tuple(values))


class Problem:
    """The function with four free 64-bit inputs, and the conditions that would break it."""

    def __init__(self, module: Module, symbol: str):
        if module.function(symbol).result != TRIPLE:
            raise v.Reject(f"@{symbol} does not return {TRIPLE}")
        encoder = Encoder(module)
        returns = encoder.function(symbol, [(64, name, "false") for name in INPUTS], "fastcc")
        self.visited = sorted(encoder.visited)
        self.returned = encoder.path
        self.lines = [f"(declare-const {name} (_ BitVec 64))" for name in INPUTS]
        self.lines += [*encoder.lines, DEFINITIONS]
        for index, name in enumerate(OUTPUTS):
            term = v.const(0, 64)
            for path, values in returns:
                term = f"(ite {path} {values[index][1]} {term})"
            self.lines.append(f"(define-fun {name} () (_ BitVec 64) {term})")

        grouped: dict[str, list[str]] = {}
        for reason, term in encoder.failures:
            grouped.setdefault(f"never {reason}", []).append(term)
        self.breaks = {reason: v.any_of(terms) for reason, terms in grouped.items()}
        self.breaks["always returns"] = f"(not {self.returned})"
        for name, claim in PROPERTIES.items():
            self.breaks[name] = self.broken(claim)

    def broken(self, claim: str) -> str:
        return f"(and {self.returned} (not {claim}))"

    def query(self, term: str) -> str:
        return "\n".join([*self.lines, f"(assert {term})", "(check-sat)\n"])

    def counterexample(self, solver: v.Solver, term: str) -> dict[str, int] | None:
        """Returns inputs that make `term` true, or None if the solver proves there are none."""
        query = self.query(term)
        if solver.run(query) == "unsat":
            return None
        answer = solver.output(f"{query}(get-value ({' '.join(INPUTS)}))\n")
        found = dict(re.findall(r"\((\w+) #x([0-9a-f]{16})\)", answer))
        if found.keys() != set(INPUTS):
            raise v.Reject(f"cannot read the counterexample: {answer[:400]}")
        return {name: int(found[name], 16) for name in INPUTS}


def verify(module: Module, symbol: str, solver: v.Solver) -> tuple[Problem, dict[str, dict[str, int] | None]]:
    """Returns each check with its counterexample, or None where it is proved."""
    problem = Problem(module, symbol)
    checks = {name: problem.counterexample(solver, term) for name, term in problem.breaks.items()}
    if not any(checks.values()):
        refute_false_claims(problem, solver)
    return problem, checks


def refute_false_claims(problem: Problem, solver: v.Solver) -> None:
    for claim in FALSE_CLAIMS:
        if solver.run(problem.query(problem.broken(claim))) != "sat":
            raise v.Reject(f"the encoding also accepts a false claim: {claim}")


def mutants(line: str) -> str | None:
    """Extends the shared mutations with the other instructions that settlement uses."""
    if match := re.search(rf"= udiv (?:exact )?(i\d+ {v.OPERAND}), (\d+)", line):
        return f"{line[: match.start()]}= udiv {match.group(1)}, {int(match.group(3)) + 1}{line[match.end() :]}"
    if match := re.search(rf"= select (i1 {v.OPERAND}), (i\d+ {v.OPERAND}), (i\d+ {v.OPERAND})", line):
        swapped = f"= select {match.group(1)}, {match.group(5)}, {match.group(3)}"
        return f"{line[: match.start()]}{swapped}{line[match.end() :]}"
    if match := re.search(rf"^br (i1 {v.OPERAND}), {v.LABEL}, {v.LABEL}", line):
        return f"br {match.group(1)}, label %{match.group(4)}, label %{match.group(3)}{line[match.end() :]}"
    if match := re.search(rf"(= insertvalue {TRIPLE_RE} (?:poison|%{v.NAME}), i64 {v.OPERAND}, )([012])", line):
        return f"{line[: match.start(3)]}{(int(match.group(3)) + 1) % 3}{line[match.end(3) :]}"
    return v.mutants(line)


def mutate(ir: str, symbol: str, visited: list[str], solver: v.Solver) -> tuple[int, list[str]]:
    """Returns how many mutants the solver refuted, and the ones it still proved."""
    module = Module(ir)
    refuted, survived = 0, []
    for name in visited:
        body = module.raw[name][1]
        for index, line in enumerate(body):
            changed = mutants(line)
            if changed is None:
                continue
            body[index] = changed
            module.parsed.clear()
            problem = Problem(module, symbol)
            if solver.run(problem.query(v.any_of(list(problem.breaks.values())))) == "sat":
                refuted += 1
            else:
                survived.append(f"@{name}: {line} -> {changed}")
            body[index] = line
    return refuted, survived


def check(ir: str, solver: v.Solver) -> dict:
    """Proves the function and requires its mutants to be refuted. Returns the report entry."""
    module = Module(ir)
    symbol = v.production_symbol(module, TARGET)
    problem, checks = verify(module, symbol, solver)
    entry = {
        "passed": False,
        "proved": not any(checks.values()),
        "symbol": symbol,
        "visited": problem.visited,
        "checks": {name: "proved" if found is None else {"refuted_at": found} for name, found in checks.items()},
    }
    for name, found in checks.items():
        print(f"{'PROVED' if found is None else 'REFUTED'} {TARGET}: {name}{'' if found is None else f' at {found}'}")
    if entry["proved"]:
        refuted, survived = mutate(ir, symbol, problem.visited, solver)
        entry["mutants"] = {"refuted": refuted, "survived": survived}
        entry["passed"] = refuted > 0 and not survived
        print(f"  mutants: {refuted} refuted, {len(survived)} survived")
        for mutant in survived:
            print(f"  survived: {mutant}")
    return entry


@contextlib.contextmanager
def comparing(names: tuple[str, ...]):
    """Points the shared capture checks at `names`, then restores them."""
    before = v.PROOF_TARGETS
    v.PROOF_TARGETS = names
    try:
        yield
    finally:
        v.PROOF_TARGETS = before


def check_copies(captured: Path, inputs: list[str], symbols: set[str], visited: list[str]) -> dict:
    """Requires every copy that clang may inline to match its linked definition.

    `inputs` are the pinned hashes of the modules that were linked into the IR.
    """
    if extra := sorted(set(visited) - symbols):
        raise v.Reject(f"the proof uses functions whose copies are not compared: {', '.join(extra)}")
    hashes = {hashlib.sha256(path.read_bytes()).hexdigest() for path in captured.iterdir()}
    if not inputs or set(inputs) - hashes:
        raise v.Reject("the captured modules are not from the pinned run")
    with comparing(COMPARED):
        chosen = v.select_capture(captured)
        linked = {
            item.symbol
            for path in chosen
            for item in v.captured_definitions(path)
            if item.linkage != "available_externally"
        }
        copies = sum(
            item.linkage == "available_externally"
            for path in captured.iterdir()
            for item in v.captured_definitions(path)
        )
    if linked != symbols:
        raise v.Reject("the captured modules do not define the proved functions")
    if {hashlib.sha256(path.read_bytes()).hexdigest() for path in chosen} - set(inputs):
        raise v.Reject("a proved function comes from a module that was not linked into the IR")
    return {"passed": True, "files": len(hashes), "copies": copies}


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("ir", type=Path, help="normalized LLVM IR file")
    parser.add_argument("--pins", type=Path, required=True, help="ir_pins.json from prove.py for the same IR")
    parser.add_argument("--captured", type=Path, help="captured/ directory of the same run; without it the run fails")
    parser.add_argument("--report", type=Path, required=True, help="write a JSON report")
    parser.add_argument("--z3", default="z3", help="Z3 binary")
    parser.add_argument("--timeout", type=int, default=300, help="seconds per solver query")
    args = parser.parse_args(argv)
    if args.report.resolve() in (args.ir.resolve(), args.pins.resolve()):
        parser.error("--report would overwrite an input")
    if args.captured and args.report.resolve().parent == args.captured.resolve():
        parser.error("--report would be written into the captured modules")

    # Removed first, so that no failure can leave an earlier pass behind.
    args.report.unlink(missing_ok=True)
    report: dict = {"passed": False, "functions": {}, "copies": {"passed": False}}
    try:
        data = args.ir.read_bytes()
        report["ir_sha256"] = hashlib.sha256(data).hexdigest()
        report["verifiers"] = v.digest([HERE / name for name in VERIFIERS], HERE)
        report["solver"] = v.version(v.tool(args.z3))
        pins = json.loads(args.pins.read_text())
        if pins["verify_ir"]["ir_sha256"] != report["ir_sha256"]:
            raise v.Reject("the IR does not match the pins")
        if pins["verifiers"]["verify_ir.py"] != report["verifiers"]["verify_ir.py"]:
            raise v.Reject("verify_ir.py changed since the IR was captured; run prove.py again")
        ir = data.decode()
        entry = report["functions"][TARGET] = check(ir, v.Solver(args.z3, args.timeout))
        if args.captured is None:
            raise v.Reject("copies that clang may inline were not compared; pass --captured")
        module = Module(ir)
        symbols = {v.production_symbol(module, name) for name in COMPARED}
        report["copies"] = check_copies(args.captured, pins["raw_inputs_sha256"], symbols, entry["visited"])
        report["passed"] = entry["passed"] and report["copies"]["passed"]
    except (v.Reject, OSError, KeyError, TypeError, ValueError, v.subprocess.CalledProcessError) as error:
        report["error"] = f"{type(error).__name__}: {error}"
        print(f"FAIL: {report['error']}", file=sys.stderr)
    args.report.write_text(json.dumps(report, indent=2) + "\n")
    return int(not report["passed"])


if __name__ == "__main__":
    sys.exit(main())
